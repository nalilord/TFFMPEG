program MediaEndurance;

{$APPTYPE CONSOLE}

// Runs one kind of work for a given number of minutes and watches memory, handles
// and timing. Everything stays in this process and on 127.0.0.1.
//
//   MediaEndurance <live|playlist|receive|blocks|jobs> <minutes> [seed] [destinations]
//
//   live      one clip after another to several destinations: a steady receiver, some
//             that hang up and return, a slow one, one that never answers, a recording;
//             the letters t, s, r, l and n select tcp, srt, rtmp, slow and never
//   playlist  a list that is changed at random while it is sent, with a live item
//   receive   a sender that comes and goes, passed on and converted; MPEG-TS time
//             passes its 26-hour limit in every session
//   blocks    decode, convert, encode and multiplex step by step, again and again
//   jobs      conversions, copies, joins, screenshots, failures and cancellations
//
// Prints one line of measurements per interval and ends with PASS or FAIL.

uses
  Winapi.Windows,
  System.SysUtils,
  System.Classes,
  System.Math,
  System.StrUtils,
  System.Generics.Collections,
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Convert,
  TFFmpeg.Media.Decoder,
  TFFmpeg.Media.Encoder,
  TFFmpeg.Media.Events,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Images,
  TFFmpeg.Media.Join,
  TFFmpeg.Media.Live,
  TFFmpeg.Media.Log,
  TFFmpeg.Media.Multiplexer,
  TFFmpeg.Media.Network,
  TFFmpeg.Media.Packets,
  TFFmpeg.Media.Playlist,
  TFFmpeg.Media.Reader,
  TFFmpeg.Media.Remux,
  TFFmpeg.Media.Transform,
  TFFmpeg.Media.Writer,
  MediaResourceSupport,
  MediaTestSupport;

const
  RATE = 25;
  WIDTH = 640;
  HEIGHT = 360;
  CLIP_SECONDS = 30;
  VIDEO_BITRATE = 2000000;
  // Samples until this part of the run count as warming up.
  WARMUP = 0.25;
  MEMORY_ALLOWANCE = 24 * 1024 * 1024;
  // A connected receiver takes about 75, and not all are there at any time.
  HANDLE_ALLOWANCE = 100;
  // Where the 33-bit clock of MPEG-TS starts again.
  WRAP_SECONDS = 95443;

type
  TWatchKind = (wkSteady, wkLeaving, wkSlow);

  // Receives packets and keeps account of them.
  TWatcher = class(TThread)
  private
    FName: String;
    FURL: String;
    FKind: TWatchKind;
    FListen: Boolean;
    FStop: IMediaCancellationSource;
    FSeed: Cardinal;
    FPictures: Integer;
    FSessions: Integer;
    FFailures: Integer;
    FBackwards: Integer;
    FGaps: Integer;
    FMaxGap: Double;
    FMaxLate: Double;
    FMinLate: Double;
    FMaxSilence: Double;
    FLastError: String;
    function Next(ALimit: Integer): Integer;
    procedure Pause(AMilliseconds: Integer);
    procedure Receive;
  protected
    procedure Execute; override;
  public
    constructor Create(const AName, AURL: String; AKind: TWatchKind; AListen: Boolean = True);
    destructor Destroy; override;
    procedure Halt;
    function Text: String;
  end;

  TWork = class(TThread)
  private
    FError: String;
    FNote: String;
    FCount: Integer;
    FFailures: Integer;
    FCancel: IMediaCancellationSource;
    FDeadline: UInt64;
    FDone: Boolean;
    function Expired: Boolean;
    procedure Rest(AMilliseconds: Integer);
    procedure Note(const AMessage: TMediaMessage);
  protected
    procedure Work; virtual; abstract;
    procedure Execute; override;
  public
    constructor Create(AMinutes: Double);
    destructor Destroy; override;
  end;

  TLiveWork = class(TWork)
  private
    FTargets: IMediaDestinations;
    FSkips: Integer;
    FReturns: Integer;
    FSentSeconds: Double;
    FBegan: UInt64;
    FProcessed: TMediaTime;
    procedure Progress(const AProgress: TMediaProgress);
    procedure Message(const AMessage: TMediaMessage);
  protected
    procedure Work; override;
  end;

  TPlaylistWork = class(TWork)
  private
    FList: IMediaPlaylist;
    FBegan: Integer;
    FEnded: Integer;
    FFailed: Integer;
    FSkipped: Integer;
    procedure Change(const AEntry: TMediaPlaylistEntry);
  protected
    procedure Work; override;
  end;

  TEditor = class(TWork)
  private
    FList: IMediaPlaylist;
    FLiveURL: String;
  protected
    procedure Work; override;
  end;

  // Sends the clip in sessions with pauses between them.
  TSender = class(TWork)
  private
    FURLs: TMediaStrings;
    FWrap: Boolean;
    FSent: Double;
    FProcessed: Double;
    procedure Progress(const AProgress: TMediaProgress);
  protected
    procedure Work; override;
  end;

  TRelayWork = class(TWork)
  private
    FFrom: String;
    FTo: String;
  protected
    procedure Work; override;
  end;

  TReceiveWork = class(TWork)
  private
    FFrom: String;
    FFrames: Int64;
  protected
    procedure Work; override;
  end;

  TBlocksWork = class(TWork)
  private
    FMilliseconds: TList<Integer>;
    function Pass(ABreak: Integer): Integer;
  protected
    procedure Work; override;
  end;

  TJobsWork = class(TWork)
  private
    FMilliseconds: TList<Integer>;
  protected
    procedure Work; override;
  end;

var
  Directory: TMediaTestDirectory;
  Port: Integer;
  Memory: TList<UInt64>;
  Handles: TList<UInt64>;
  Watchers: TObjectList<TWatcher>;
  Failures: TStringList;
  Log: IMediaLogReceiver;
  LogTexts: TDictionary<String, Integer>;

function NtQueryInformationProcess(AProcess: THandle; AClass: Cardinal; ABuffer: Pointer; ASize: Cardinal; AReturned: PCardinal): Integer; stdcall;
  external 'ntdll.dll';
function NtQueryObject(AObject: THandle; AClass: Cardinal; ABuffer: Pointer; ASize: Cardinal; AReturned: PCardinal): Integer; stdcall;
  external 'ntdll.dll';

// The open handles by their type, to find out what a growing number consists of.
function HandleTypes: String;
const
  PROCESS_HANDLE_INFORMATION = 51;
  OBJECT_TYPE_INFORMATION = 2;
type
  TEntry = record
    Handle: THandle;
    Count: NativeUInt;
    Pointers: NativeUInt;
    Access: Cardinal;
    Kind: Cardinal;
    Attributes: Cardinal;
    Reserved: Cardinal;
  end;
  PEntry = ^TEntry;
  TName = record
    Length: Word;
    Capacity: Word;
    Text: PWideChar;
  end;
  PName = ^TName;
var
  Bytes, Name: TBytes;
  Counts: Array[0..255] of Integer;
  Names: Array[0..255] of String;
  Entry: PEntry;
  I, Kind: Integer;
begin
  Result:='';
  SetLength(Bytes, 4000000);
  SetLength(Name, 4096);
  FillChar(Counts, SizeOf(Counts), 0);
  if NtQueryInformationProcess(GetCurrentProcess, PROCESS_HANDLE_INFORMATION, @Bytes[0], Length(Bytes), nil) <> 0 then
    Exit;
  // The entries follow their number and a reserved field.
  for I:=0 to Integer(PNativeUInt(@Bytes[0])^) - 1 do
  begin
    Entry:=PEntry(@Bytes[2 * SizeOf(NativeUInt) + I * SizeOf(TEntry)]);
    Kind:=Entry.Kind AND 255;
    Inc(Counts[Kind]);
    if (Names[Kind] = '') AND (NtQueryObject(Entry.Handle, OBJECT_TYPE_INFORMATION, @Name[0], Length(Name), nil) = 0) then
      SetString(Names[Kind], PName(@Name[0]).Text, PName(@Name[0]).Length DIV 2);
  end;
  for I:=0 to High(Counts) do
    if Counts[I] > 0 then
      Result:=Result + Format(' %s=%d', [Names[I], Counts[I]]);
end;

function Clock: UInt64;
begin
  Result:=GetTickCount64;
end;

function NextAddress(const AProtocol: String): String;
begin
  Inc(Port, 3);
  Result:=AProtocol + '://127.0.0.1:' + IntToStr(Port);
end;

function Fixture(const AName: String): String;
begin
  Result:=ExpandFileName(ExtractFilePath(ParamStr(0)) + '..\fixtures\' + AName);
end;

procedure Expect(ACondition: Boolean; const AText: String);
begin
  if NOT ACondition then
    Failures.Add(AText);
end;

function LiveInput(AListen: Boolean; AEndAfter: Cardinal; const AStop: IMediaCancellationToken): TMediaInputSettings;
var
  Network: TMediaReceiveSettings;
begin
  Result:=TMediaInputSettings.Live;
  Network:=Result.Network;
  Network.Listen:=AListen;
  Network.EndAfterMilliseconds:=AEndAfter;
  Network.StopToken:=AStop;
  Result.Network:=Network;
end;

function ConvertSettings: TMediaAVConvertSettings;
var
  Output: TMediaWriterSettings;
begin
  Result:=TMediaAVConvertSettings.H264AACMP4;
  Output:=Result.Output;
  Output.Overwrite:=True;
  Result.Output:=Output;
end;

// A moving pattern with some noise, so that the bitrate is really used.
procedure MakeClip(const AName: String; ASeconds, AWidth, AHeight, ARate: Integer);
var
  Settings: TMediaWriterSettings;
  Video: TMediaVideoEncoding;
  Writer: IMediaWriter;
  Picture, Sound: TBytes;
  I, X, Y, Count, Random: Integer;
  Value: SmallInt;
begin
  Settings:=TMediaWriterSettings.H264MP4(AWidth, AHeight, TMediaRate.Create(ARate, 1));
  Video:=Settings.Video;
  Video.Quality:=mvqBitRate;
  Video.BitRate:=VIDEO_BITRATE;
  Video.KeyframeInterval:=ARate * 2;
  Settings.Video:=Video;
  Settings.Audio:=TMediaAudioEncoding.AAC;
  Writer:=TMediaWriter.OpenFile(Directory.FileName(AName), Settings);
  SetLength(Picture, AWidth * AHeight * 3 DIV 2);
  FillChar(Picture[0], Length(Picture), 128);
  Count:=48000 DIV ARate;
  SetLength(Sound, Count * 4);
  Random:=1;
  for I:=0 to ASeconds * ARate - 1 do
  begin
    for Y:=0 to AHeight - 1 do
      for X:=0 to AWidth - 1 do
      begin
        Random:=(Random * 1103 + 12345) AND $FFFFFF;
        Picture[Y * AWidth + X]:=40 + ((X + I * 2) XOR Y) MOD 128 + (Random SHR 12) AND 15;
      end;
    Writer.SubmitVideo(TMediaFrames.CopyVideo(Picture, AWidth, AHeight, AWidth, mpfYUV420P, TMediaTime.Unknown));
    for X:=0 to Count - 1 do
    begin
      Value:=Round(Sin((I * Count + X) * 2 * Pi * 440 / 48000) * 8000);
      Move(Value, Sound[X * 4], 2);
      Move(Value, Sound[X * 4 + 2], 2);
    end;
    Writer.SubmitAudio(TMediaFrames.CopyAudio(Sound, Count, 48000, msfS16, TMediaChannelLayout.Stereo, TMediaTime.Unknown));
  end;
  Writer.Finish;
end;

constructor TWatcher.Create(const AName, AURL: String; AKind: TWatchKind; AListen: Boolean);
begin
  FName:=AName;
  FURL:=AURL;
  FKind:=AKind;
  FListen:=AListen;
  FSeed:=Cardinal(Port) * 7919;
  FMinLate:=MaxDouble;
  FStop:=TMediaCancellation.CreateSource;
  inherited Create(False);
end;

destructor TWatcher.Destroy;
begin
  Halt;
  inherited Destroy;
end;

procedure TWatcher.Halt;
begin
  Terminate;
  FStop.Cancel;
  WaitFor;
end;

function TWatcher.Next(ALimit: Integer): Integer;
begin
  FSeed:=Cardinal((UInt64(FSeed) * 48271 + 11) MOD 2147483647);
  Result:=FSeed MOD Cardinal(ALimit);
end;

procedure TWatcher.Pause(AMilliseconds: Integer);
var
  Finish: UInt64;
begin
  Finish:=Clock + UInt64(AMilliseconds);
  while NOT Terminated AND (Clock < Finish) do
    Sleep(20);
end;

procedure TWatcher.Receive;
var
  Reader: IMediaPacketReader;
  Packet: IMediaPacket;
  Started, Previous, Now, Leave: UInt64;
  First, Last, Time, Late: Double;
  Bytes: Int64;
begin
  // The packet reader ends after ten quiet seconds.
  Reader:=TMediaPacketReader.OpenURL(FURL, LiveInput(FListen, 10000, FStop.Token));
  Inc(FSessions);
  Started:=0;
  Previous:=Clock;
  First:=0;
  Last:=0;
  Bytes:=0;
  Leave:=High(UInt64);
  if FKind = wkLeaving then
    Leave:=Clock + 15000 + UInt64(Next(60000));
  while NOT Terminated AND (Clock < Leave) AND (Reader.ReadPacket(Packet) = mrsSample) do
  begin
    Inc(Bytes, Packet.Size);
    if Packet.Format.Kind <> mkVideo then
      Continue;
    Now:=Clock;
    Time:=Packet.DecodeTime.Seconds;
    if Started = 0 then
    begin
      Started:=Now;
      First:=Time;
      Last:=Time - 1 / RATE;
      Bytes:=0;
    end;
    Inc(FPictures);
    if Time <= Last then
      Inc(FBackwards);
    if Time - Last > 1.5 / RATE then
      Inc(FGaps);
    FMaxGap:=Max(FMaxGap, Time - Last);
    Last:=Time;
    FMaxSilence:=Max(FMaxSilence, (Now - Previous) / 1000);
    Previous:=Now;
    Late:=(Now - Started) / 1000 - (Time - First);
    FMaxLate:=Max(FMaxLate, Late);
    FMinLate:=Min(FMinLate, Late);
    // Takes only half of what is sent.
    if FKind = wkSlow then
      while NOT Terminated AND ((Clock - Started) * (VIDEO_BITRATE DIV 16000) < UInt64(Bytes)) do
        Sleep(10);
  end;
  Reader.Close;
end;

procedure TWatcher.Execute;
begin
  while NOT Terminated do
  begin
    try
      Receive;
    except
      on E: Exception do
      begin
        if Terminated then
          Break;
        Inc(FFailures);
        FLastError:=E.Message;
        Pause(200);
      end;
    end;
    if FKind = wkLeaving then
      Pause(500 + Next(20000));
  end;
end;

function TWatcher.Text: String;
begin
  Result:=Format('%s: %d pictures, %d sessions, %d failures, %d gaps (longest %.2f s), %d backwards, late %.2f to %.2f s, silence %.2f s', [FName, FPictures, FSessions, FFailures, FGaps, FMaxGap, FBackwards, FMinLate, FMaxLate, FMaxSilence]);
  if FLastError <> '' then
    Result:=Result + ' [' + FLastError + ']';
end;

constructor TWork.Create(AMinutes: Double);
begin
  FDeadline:=Clock + UInt64(Round(AMinutes * 60000));
  FCancel:=TMediaCancellation.CreateSource;
  inherited Create(True);
end;

destructor TWork.Destroy;
begin
  FCancel.Cancel;
  inherited Destroy;
end;

function TWork.Expired: Boolean;
begin
  Result:=Terminated OR (Clock >= FDeadline);
end;

procedure TWork.Rest(AMilliseconds: Integer);
var
  Finish: UInt64;
begin
  Finish:=Clock + UInt64(AMilliseconds);
  while NOT Expired AND (Clock < Finish) do
    Sleep(20);
end;

procedure TWork.Note(const AMessage: TMediaMessage);
begin
  FNote:=AMessage.Text;
end;

procedure TWork.Execute;
begin
  try
    Work;
  except
    on E: Exception do
      FError:=E.ClassName + ': ' + E.Message;
  end;
  FDone:=True;
end;

procedure TLiveWork.Progress(const AProgress: TMediaProgress);
begin
  if (FBegan = 0) AND AProgress.ProcessedTime.Valid AND (AProgress.ProcessedTime.Microseconds > 0) then
    FBegan:=Clock - UInt64(AProgress.ProcessedTime.Microseconds DIV 1000);
  FProcessed:=AProgress.ProcessedTime;
end;

procedure TLiveWork.Message(const AMessage: TMediaMessage);
begin
  FNote:=AMessage.Text;
  if Pos('too slow', AMessage.Text) > 0 then
    Inc(FSkips);
  if Pos('restored', AMessage.Text) + Pos('again', AMessage.Text) > 0 then
    Inc(FReturns);
end;

procedure TLiveWork.Work;
var
  Parts: TArray<TMediaJoinPart>;
  Events: TMediaEvents;
  I: Integer;
  Started: UInt64;
  Before, Sending: Double;
begin
  SetLength(Parts, Max(1, Round((FDeadline - Clock) / 1000 / CLIP_SECONDS)));
  for I:=0 to High(Parts) do
    Parts[I]:=TMediaJoinPart.Create(Directory.FileName('clip.mp4'));
  FSentSeconds:=Length(Parts) * CLIP_SECONDS;
  Events:=TMediaEvents.Create;
  try
    Events.OnMessage:=Message;
    Events.NativeMessages:=False;
    Started:=Clock;
    TMediaLive.SendTo(Parts, FTargets, TMediaLive.DefaultSettings, Progress, FCancel.Token, Events);
    Before:=(FBegan - Started) / 1000;
    Sending:=(Clock - FBegan) / 1000;
    WriteLn(Format('began after %.1f s, took %.1f s for %.1f s', [Before, Sending, FSentSeconds]));
    // Every file is examined first.
    Expect(Before < 10 + Length(Parts) * 0.05, Format('Sending began only after %.1f s', [Before]));
    // The slow receiver gets 15 seconds for the rest.
    Expect((Sending > FSentSeconds - 2) AND (Sending < FSentSeconds + 18), Format('Sending took %.1f s instead of %.1f s', [Sending, FSentSeconds]));
  finally
    Events.Free;
  end;
end;

procedure TPlaylistWork.Change(const AEntry: TMediaPlaylistEntry);
begin
  case AEntry.State of
    mpiPlaying: Inc(FBegan);
    mpiFinished: Inc(FEnded);
    mpiFailed: Inc(FFailed);
    mpiSkipped: Inc(FSkipped);
  end;
end;

procedure TPlaylistWork.Work;
var
  Settings: TMediaPlaylistSettings;
  Convert: TMediaAVConvertSettings;
  Output: TMediaWriterSettings;
  Video: TMediaVideoEncoding;
begin
  Settings:=TMediaPlaylistSettings.Create(WIDTH, HEIGHT, TMediaRate.Create(RATE, 1));
  Convert:=Settings.Convert;
  Output:=Convert.Output;
  Video:=Output.Video;
  Video.Threads:=2;
  Output.Video:=Video;
  Convert.Output:=Output;
  Settings.Convert:=Convert;
  Settings.Filler:=Directory.FileName('short.mp4');
  Settings.OnChange:=Change;
  TMediaLive.SendPlaylistTo(FList, TMediaDestinations.Create([TMediaDestination.ToAddress(Watchers[0].FURL),
    TMediaDestination.ToFile(Directory.FileName('playlist.ts'), True)]), Settings, nil, FCancel.Token);
end;

procedure TEditor.Work;
var
  Entries: TMediaPlaylistEntries;
  Item: TMediaPlaylistItem;
  Input: TMediaInputSettings;
  Network: TMediaReceiveSettings;
begin
  while NOT Expired do
  begin
    Entries:=FList.Entries;
    case Random(12) of
      0..2: Item:=TMediaPlaylistItem.FromFile(Directory.FileName('clip.mp4'), TMediaTime.FromSeconds(Random(20)), TMediaTime.FromSeconds(2 + Random(8)));
      3..4: Item:=TMediaPlaylistItem.FromFile(Directory.FileName('other.mp4'));
      5: Item:=TMediaPlaylistItem.FromFile(Directory.FileName('short.mp4'));
      6: Item:=TMediaPlaylistItem.FromFile(Fixture('colors.bmp'), TMediaTime.Unknown, TMediaTime.FromSeconds(3));
      7: Item:=TMediaPlaylistItem.FromFile(Directory.FileName('missing.mp4'));
      8: Item:=TMediaPlaylistItem.FromFile(Fixture('interlaced.mkv'));
      9: Item:=TMediaPlaylistItem.FromFile(Fixture('markers-44.flac'));
      else
        begin
          Item:=TMediaPlaylistItem.FromAddress(FLiveURL, TMediaTime.FromSeconds(8 + Random(20)));
          Input:=Item.Input;
          Network:=Input.Network;
          Network.EndAfterMilliseconds:=1000;
          Input.Network:=Network;
          Item.Input:=Input;
        end;
    end;
    if Length(Entries) < 12 then
      FList.Add(Item);
    if Length(Entries) > 2 then
      case Random(16) of
        0: FList.Skip;
        1: FList.PlayNow(Entries[Random(Length(Entries))].ID);
        2: FList.Remove(Entries[Random(Length(Entries))].ID);
        3: FList.MoveBefore(Entries[Random(Length(Entries))].ID, Entries[Random(Length(Entries))].ID);
        4: FList.InsertBefore(Entries[0].ID, Item);
      end;
    // Sometimes the list runs empty and the filler is shown.
    if Random(150) = 0 then
    begin
      FList.Clear;
      FList.Skip;
      Rest(6000);
    end;
    Inc(FCount);
    Rest(1000 + Random(5000));
  end;
  FList.Stop;
end;

procedure TSender.Progress(const AProgress: TMediaProgress);
begin
  if AProgress.ProcessedTime.Valid then
    FProcessed:=AProgress.ProcessedTime.Seconds;
  // Does not play the rest of the session.
  if Expired then
    FCancel.Cancel;
end;

procedure TSender.Work;
var
  Targets: TArray<TMediaDestination>;
  Parts: TArray<TMediaJoinPart>;
  I: Integer;
begin
  while NOT Expired do
  begin
    SetLength(Targets, Length(FURLs));
    for I:=0 to High(Targets) do
    begin
      Targets[I]:=TMediaDestination.ToAddress(FURLs[I]);
      if FWrap then
        Targets[I].Options:=[TMediaOption.Create(mosMuxer, 'output_ts_offset', IntToStr(WRAP_SECONDS - 10))];
    end;
    SetLength(Parts, 1 + Random(5));
    for I:=0 to High(Parts) do
      Parts[I]:=TMediaJoinPart.Create(Directory.FileName('clip.mp4'));
    FProcessed:=0;
    try
      TMediaLive.SendTo(Parts, TMediaDestinations.Create(Targets), TMediaLive.DefaultSettings, Progress, FCancel.Token);
    except
      on E: EMediaCancelled do;
      on E: Exception do
      begin
        Inc(FFailures);
        FNote:=E.Message;
      end;
    end;
    Inc(FCount);
    FSent:=FSent + FProcessed;
    Rest(1500 + Random(9000));
  end;
end;

procedure TRelayWork.Work;
var
  Settings: TMediaRemuxSettings;
begin
  while NOT Expired do
  begin
    Settings:=TMediaLive.RelaySettings;
    Settings.Input:=LiveInput(False, 1000, FCancel.Token);
    try
      TMediaLive.Relay(FFrom, TMediaDestinations.Create([TMediaDestination.ToAddress(FTo),
        TMediaDestination.ToFile(Directory.FileName('relay.mkv'), True)]), Settings);
      Inc(FCount);
    except
      on E: Exception do
      begin
        FNote:=FNote + Format(' [%d ms before the end: %s: %s]', [Int64(FDeadline) - Int64(Clock), E.ClassName, E.Message]);
        if Expired then
          Break;
        Inc(FFailures);
      end;
    end;
  end;
end;

procedure TReceiveWork.Work;
var
  Settings: TMediaAVConvertSettings;
  Reader: IMediaPacketReader;
  Packet: IMediaPacket;
  Last: Double;
begin
  while NOT Expired do
  begin
    Settings:=ConvertSettings;
    Settings.Input:=LiveInput(False, 1000, FCancel.Token);
    try
      TMediaConvert.MediaURL(FFrom, Directory.FileName('received.mp4'), Settings);
      Reader:=TMediaPacketReader.OpenFile(Directory.FileName('received.mp4'));
      Last:=0;
      while Reader.ReadPacket(Packet) = mrsSample do
        if Packet.Format.Kind = mkVideo then
        begin
          Inc(FFrames);
          Last:=Max(Last, Packet.PresentationTime.Seconds);
        end;
      // An open file could not be replaced by the next recording.
      Reader:=nil;
      Packet:=nil;
      if Last > 200 then
        Expect(False, Format('A received recording of at most 150 s lasts %.1f s', [Last]));
      Inc(FCount);
    except
      on E: Exception do
      begin
        FNote:=FNote + Format(' [%d ms before the end: %s: %s]', [Int64(FDeadline) - Int64(Clock), E.ClassName, E.Message]);
        if Expired then
          Break;
        Inc(FFailures);
      end;
    end;
  end;
end;

// Returns the number of pictures. ABreak drops everything halfway.
function TBlocksWork.Pass(ABreak: Integer): Integer;
var
  Reader: IMediaPacketReader;
  Packet: IMediaPacket;
  Video: IMediaVideoDecoder;
  Audio: IMediaAudioDecoder;
  Converter, Back: IMediaVideoConverter;
  Resampler: IMediaAudioConverter;
  VideoEncoder: IMediaVideoEncoder;
  SoundEncoder: IMediaEncoder;
  Encoding: TMediaVideoEncoding;
  Mux: IMediaMultiplexer;
  Info: TMediaInfo;
  VideoIndex, AudioIndex: Integer;
  Finished: Boolean;

  procedure DrainVideo;
  var
    Picture: IMediaPicture;
  begin
    while Video.Receive(Picture) = mssOutput do
    begin
      Inc(Result);
      Picture:=Back.Convert(Converter.Convert(Picture));
      if Result MOD 77 = 0 then
        VideoEncoder.RequestKeyframe;
      VideoEncoder.SubmitVideo(Picture);
    end;
  end;

  procedure DrainAudio;
  var
    Sound: IMediaSound;
  begin
    while Audio.Receive(Sound) = mssOutput do
    begin
      while NOT Resampler.Submit(Sound) do
        ;
      while Resampler.Receive(Sound) = mssOutput do
        SoundEncoder.SubmitAudio(Sound);
    end;
  end;

begin
  Result:=0;
  Reader:=TMediaPacketReader.OpenFile(Directory.FileName('short.mp4'));
  Info:=Reader.Info;
  VideoIndex:=TMediaProbe.SelectStream(Info, mkVideo);
  AudioIndex:=TMediaProbe.SelectStream(Info, mkAudio);
  Video:=TMediaDecoder.CreateVideo(Reader.Formats[VideoIndex]);
  Audio:=TMediaDecoder.CreateAudio(Reader.Formats[AudioIndex]);
  Converter:=TMediaTransform.CreateVideo(mpfBGRA32, 960, 540);
  Back:=TMediaTransform.CreateVideo(mpfYUV420P, WIDTH, HEIGHT);
  Resampler:=TMediaTransform.CreateAudio(msfS16, 44100, 2);
  Encoding:=TMediaVideoEncoding.H264(WIDTH, HEIGHT, TMediaRate.Create(RATE, 1));
  Encoding.Threads:=2;
  VideoEncoder:=TMediaEncoder.CreateVideo(Encoding);
  SoundEncoder:=TMediaEncoder.CreateAudio(TMediaAudioEncoding.AAC(44100));
  Mux:=TMediaMultiplexer.CreateFile(Directory.FileName('blocks-' + IntToStr(FCount) + '.mkv'), mcfMatroska);
  VideoEncoder.Sink:=Mux.AddTrack(VideoEncoder.Format);
  SoundEncoder.Sink:=Mux.AddTrack(SoundEncoder.Format);
  Finished:=False;
  while Reader.ReadPacket(Packet) = mrsSample do
  begin
    if Packet.StreamIndex = VideoIndex then
    begin
      while NOT Video.Submit(Packet) do
        DrainVideo;
      DrainVideo;
    end else
    if Packet.StreamIndex = AudioIndex then
    begin
      while NOT Audio.Submit(Packet) do
        DrainAudio;
      DrainAudio;
    end;
    if (ABreak > 0) AND (Result >= ABreak) then
    begin
      Finished:=True;
      Break;
    end;
  end;
  if Finished then
    Exit;
  Video.Finish;
  DrainVideo;
  Audio.Finish;
  DrainAudio;
  VideoEncoder.Finish;
  SoundEncoder.Finish;
  Mux.Finish;
end;

procedure TBlocksWork.Work;
var
  Started: UInt64;
  Pictures: Integer;
begin
  while NOT Expired do
  begin
    Started:=Clock;
    if FCount MOD 10 = 9 then
      Pass(20 + Random(60))
    else
    begin
      Pictures:=Pass(0);
      FMilliseconds.Add(Integer(Clock - Started));
      Expect(Pictures = 5 * RATE, Format('Pass %d has %d pictures', [FCount, Pictures]));
    end;
    System.SysUtils.DeleteFile(Directory.FileName('blocks-' + IntToStr(FCount) + '.mkv'));
    Inc(FCount);
    if Failures.Count > 20 then
      Break;
  end;
end;

type
  // Cancels from the progress of the job itself.
  TBreaker = class
  private
    FSource: IMediaCancellationSource;
    FAfter: Integer;
  public
    constructor Create;
    procedure Progress(const AProgress: TMediaProgress);
  end;

constructor TBreaker.Create;
begin
  FSource:=TMediaCancellation.CreateSource;
  FAfter:=1 + Random(20);
end;

procedure TBreaker.Progress(const AProgress: TMediaProgress);
begin
  Dec(FAfter);
  if FAfter <= 0 then
    FSource.Cancel;
end;

procedure TJobsWork.Work;
var
  Settings: TMediaAVConvertSettings;
  Remux: TMediaRemuxSettings;
  Join: TMediaJoinSettings;
  Breaker: TBreaker;
  Source, Target: String;
  Started: UInt64;
  Shot: TMediaScreenshot;
begin
  Source:=Directory.FileName('short.mp4');
  Target:=Directory.FileName('job.mp4');
  while NOT Expired do
  begin
    Started:=Clock;
    Settings:=ConvertSettings;
    TMediaConvert.MediaFile(Source, Target, Settings);
    Remux:=TMediaRemuxSettings.Default;
    Remux.Overwrite:=True;
    TMediaRemux.CopyFile(Target, Directory.FileName('job.mkv'), Remux);
    Join:=TMediaJoinSettings.Default;
    Join.Overwrite:=True;
    TMediaJoin.Files([Source, Source], Directory.FileName('joined.mp4'), Join);
    Shot:=TMediaImages.ScreenshotFile(Source, TMediaTime.FromSeconds(Random(4)));
    FMilliseconds.Add(Integer(Clock - Started));
    TMediaProbe.ProbeFile(Fixture('tracks.mkv'), TMediaInputSettings.Default);

    try
      TMediaConvert.MediaFile(Directory.FileName('missing.mp4'), Target, Settings);
      Expect(False, 'A missing file was converted');
    except
      on E: EFFmpegMediaError do;
    end;
    try
      TMediaConvert.MediaFile(ParamStr(0), Target, Settings);
      Expect(False, 'A program was converted');
    except
      on E: EFFmpegMediaError do;
    end;
    Breaker:=TBreaker.Create;
    try
      TMediaConvert.MediaFile(Source, Directory.FileName('broken.mp4'), Settings, Breaker.Progress, Breaker.FSource.Token);
    except
      on E: EMediaCancelled do
        Expect(NOT FileExists(Directory.FileName('broken.mp4')), 'A cancelled conversion left a file');
    end;
    Breaker.Free;
    System.SysUtils.DeleteFile(Directory.FileName('broken.mp4'));
    Inc(FCount);
    if Failures.Count > 20 then
      Break;
  end;
end;

procedure DrainLog;
var
  Message: TMediaMessage;
  Count: Integer;
begin
  while Log.Receive(Message) do
    if LogTexts.TryGetValue(Message.Text, Count) then
      LogTexts[Message.Text]:=Count + 1
    else
    if LogTexts.Count < 500 then
      LogTexts.Add(Message.Text, 1);
end;

function Median(AList: TList<UInt64>; AFrom, ATo: Double): UInt64;
var
  Part: TList<UInt64>;
  I: Integer;
begin
  Part:=TList<UInt64>.Create;
  try
    for I:=Trunc(AList.Count * AFrom) to Min(AList.Count - 1, Trunc(AList.Count * ATo)) do
      Part.Add(AList[I]);
    Part.Sort;
    Result:=0;
    if Part.Count > 0 then
      Result:=Part[Part.Count DIV 2];
  finally
    Part.Free;
  end;
end;

// Connections come and go, so only the quietest moments can be compared.
function Lowest(AList: TList<UInt64>; AFrom, ATo: Double): UInt64;
var
  I: Integer;
begin
  Result:=High(UInt64);
  for I:=Trunc(AList.Count * AFrom) to Min(AList.Count - 1, Trunc(AList.Count * ATo)) do
    Result:=Min(Result, AList[I]);
end;

function Average(AList: TList<Integer>; AFrom, ATo: Double): Double;
var
  I, Count: Integer;
begin
  Result:=0;
  Count:=0;
  for I:=Trunc(AList.Count * AFrom) to Min(AList.Count - 1, Trunc(AList.Count * ATo)) do
  begin
    Result:=Result + AList[I];
    Inc(Count);
  end;
  if Count > 0 then
    Result:=Result / Count;
end;

procedure Watch(AWork: TWork; const AExtra: TFunc<String>);
var
  Snapshot: TMediaResourceSnapshot;
  Started, NextLine: UInt64;
  Interval: Integer;
begin
  Started:=Clock;
  NextLine:=Started;
  Interval:=Max(5, Min(60, Integer((AWork.FDeadline - Started) DIV 120000)));
  WriteLn('second;private MB;handles;count;failures;extra;handle types');
  repeat
    DrainLog;
    if Clock >= NextLine then
    begin
      Snapshot:=TMediaResourceSnapshot.Capture;
      Memory.Add(Snapshot.PrivateBytes);
      Handles.Add(Snapshot.Handles);
      WriteLn(Format('%d;%.1f;%d;%d;%d;%s', [(Clock - Started) DIV 1000, Snapshot.PrivateBytes / 1048576, Snapshot.Handles, AWork.FCount, AWork.FFailures, AExtra()]) + ';' + HandleTypes);
      Flush(Output);
      Inc(NextLine, UInt64(Interval) * 1000);
    end;
    Sleep(100);
    if Clock > AWork.FDeadline + 90000 then
    begin
      Expect(False, 'The work did not end in time');
      AWork.FCancel.Cancel;
      AWork.FDeadline:=High(UInt64) DIV 2;
    end;
  until AWork.FDone;
  DrainLog;
  Expect(AWork.FError = '', 'The work failed: ' + AWork.FError);
end;

function CountPictures(const AFilename: String; out AGaps: Integer): Integer;
var
  Reader: IMediaPacketReader;
  Packet: IMediaPacket;
  Last, Time: Double;
begin
  Result:=0;
  AGaps:=0;
  Last:=-1;
  Reader:=TMediaPacketReader.OpenFile(AFilename);
  while Reader.ReadPacket(Packet) = mrsSample do
    if Packet.Format.Kind = mkVideo then
    begin
      Inc(Result);
      Time:=Packet.DecodeTime.Seconds;
      if (Last >= 0) AND (Abs(Time - Last - 1 / RATE) > 0.01) then
        Inc(AGaps);
      Last:=Time;
    end;
end;

procedure RunLive(AMinutes: Double);
var
  Work: TLiveWork;
  Targets: TArray<TMediaDestination>;
  Network: TMediaNetworkSettings;
  Watcher, Slow: TWatcher;
  Selected: String;
  Expected, Recorded, Gaps, I: Integer;
begin
  Watchers.Add(TWatcher.Create('steady tcp', NextAddress('tcp'), wkSteady));
  Slow:=nil;
  Selected:=ParamStr(4);
  if Selected = '' then
    Selected:='tsrln';
  if Pos('t', Selected) > 0 then
    Watchers.Add(TWatcher.Create('leaving tcp', NextAddress('tcp'), wkLeaving));
  if Pos('s', Selected) > 0 then
    Watchers.Add(TWatcher.Create('leaving srt', NextAddress('srt'), wkLeaving));
  if Pos('r', Selected) > 0 then
    Watchers.Add(TWatcher.Create('leaving rtmp', NextAddress('rtmp') + '/live/key', wkLeaving));
  if Pos('l', Selected) > 0 then
  begin
    Slow:=TWatcher.Create('slow tcp', NextAddress('tcp'), wkSlow);
    Watchers.Add(Slow);
  end;
  Sleep(1000);
  Network:=TMediaNetworkSettings.Live;
  Network.ReconnectMilliseconds:=MEDIA_RECONNECT_FOREVER;
  for Watcher IN Watchers do
    Targets:=Targets + [TMediaDestination.ToAddress(Watcher.FURL, Network)];
  if Pos('n', Selected) > 0 then
    Targets:=Targets + [TMediaDestination.ToAddress(NextAddress('tcp'), Network)];
  Targets:=Targets + [TMediaDestination.ToFile(Directory.FileName('live.ts'))];
  Work:=TLiveWork.Create(AMinutes);
  try
    Work.FTargets:=TMediaDestinations.Create(Targets);
    Work.Start;
    Watch(Work,
      function: String
      var
        I: Integer;
      begin
        Result:=Format('skips %d, states ', [Work.FSkips]);
        for I:=0 to Work.FTargets.Count - 1 do
          Result:=Result + IntToStr(Ord(Work.FTargets.States[I]));
        Result:=Result + Format(', steady %d late %.2f', [Watchers[0].FPictures, Watchers[0].FMaxLate]);
      end);
    for I:=0 to Work.FTargets.Count - 1 do
      WriteLn(Format('destination %d ended as %d %s', [I + 1, Ord(Work.FTargets.States[I]), Work.FTargets.ErrorTexts[I]]));
    Sleep(1500);
    for Watcher IN Watchers do
      Watcher.Halt;
    Expected:=Round(Work.FSentSeconds) * RATE;
    Recorded:=CountPictures(Directory.FileName('live.ts'), Gaps);
    WriteLn(Format('recording: %d of %d pictures, %d gaps', [Recorded, Expected, Gaps]));
    Expect(Recorded = Expected, 'The recording is not complete');
    Expect(Gaps = 0, 'The recording has gaps');
    Expect(Watchers[0].FPictures = Expected, Format('The steady receiver got %d of %d pictures', [Watchers[0].FPictures, Expected]));
    Expect(Watchers[0].FSessions = 1, 'The steady receiver was cut off');
    Expect(Watchers[0].FMaxLate < 1.5, 'The steady receiver was held up');
    Expect((AMinutes < 5) OR NOT Assigned(Slow) OR (Slow.FPictures > Expected DIV 5), 'The slow receiver got too little');
    Expect((AMinutes < 5) OR NOT Assigned(Slow) OR (Work.FSkips > 0), 'Nothing was left out for the slow receiver');
    for Watcher IN Watchers do
      Expect((AMinutes < 5) OR (Watcher.FKind <> wkLeaving) OR (Watcher.FSessions > AMinutes / 4), Watcher.FName + ' did not return');
  finally
    Work.Free;
  end;
end;

procedure RunPlaylist(AMinutes: Double);
var
  Work: TPlaylistWork;
  Editor: TEditor;
  Sender: TSender;
  Expected, Recorded, Gaps: Integer;
  Started: UInt64;
begin
  Watchers.Add(TWatcher.Create('steady tcp', NextAddress('tcp'), wkSteady));
  Sleep(1000);
  Work:=TPlaylistWork.Create(AMinutes);
  Editor:=TEditor.Create(AMinutes);
  Sender:=TSender.Create(AMinutes);
  try
    Work.FList:=TMediaPlaylists.Create;
    Editor.FList:=Work.FList;
    Editor.FLiveURL:=NextAddress('udp');
    Sender.FURLs:=[Editor.FLiveURL];
    Sender.Start;
    Editor.Start;
    Work.Start;
    Started:=Clock;
    Watch(Work,
      function: String
      begin
        Result:=Format('edits %d, began %d, ended %d, skipped %d, failed %d, pictures %d, late %.2f', [Editor.FCount, Work.FBegan, Work.FEnded,
          Work.FSkipped, Work.FFailed, Watchers[0].FPictures, Watchers[0].FMaxLate]);
      end);
    Expected:=Round((Clock - Started) / 1000 * RATE);
    Sender.FCancel.Cancel;
    Sender.Terminate;
    Sender.WaitFor;
    Editor.WaitFor;
    Expect(Editor.FError = '', 'Editing failed: ' + Editor.FError);
    Sleep(1500);
    Watchers[0].Halt;
    Recorded:=CountPictures(Directory.FileName('playlist.ts'), Gaps);
    WriteLn(Format('recording: %d of about %d pictures, %d gaps', [Recorded, Expected, Gaps]));
    Expect(Abs(Recorded - Expected) < 5 * RATE, 'The recording has the wrong length');
    Expect(Gaps = 0, 'The recording has gaps');
    Expect(Watchers[0].FPictures = Recorded, 'The receiver got other pictures than the recording');
    Expect(Watchers[0].FGaps + Watchers[0].FBackwards = 0, 'The receiver saw gaps');
    Expect(Watchers[0].FMaxLate < 3, 'The programme was held up');
  finally
    Sender.Free;
    Editor.Free;
    Work.Free;
  end;
end;

procedure RunReceive(AMinutes: Double);
var
  Sender: TSender;
  Relay: TRelayWork;
  Receiver: TReceiveWork;
  First, Second, Far: String;
begin
  First:=NextAddress('udp');
  Second:=NextAddress('udp');
  Far:=NextAddress('tcp');
  Watchers.Add(TWatcher.Create('behind the relay', Far, wkSteady));
  Sleep(1000);
  Relay:=TRelayWork.Create(AMinutes);
  Receiver:=TReceiveWork.Create(AMinutes);
  Sender:=TSender.Create(AMinutes);
  try
    Relay.FFrom:=First;
    Relay.FTo:=Far;
    Receiver.FFrom:=Second;
    Sender.FURLs:=[First, Second];
    Sender.FWrap:=True;
    Relay.Start;
    Receiver.Start;
    Sleep(500);
    Sender.Start;
    Watch(Sender,
      function: String
      begin
        Result:=Format('sent %.0f s, relayed %d (%d failed), converted %d (%d failed), far pictures %d, gaps %d, backwards %d', [Sender.FSent,
          Relay.FCount, Relay.FFailures, Receiver.FCount, Receiver.FFailures, Watchers[0].FPictures, Watchers[0].FGaps, Watchers[0].FBackwards]);
      end);
    Sleep(3000);
    Relay.FCancel.Cancel;
    Receiver.FCancel.Cancel;
    Relay.WaitFor;
    Receiver.WaitFor;
    Watchers[0].Halt;
    WriteLn(Format('relay: %s; converter: %d pictures %s', [Relay.FNote, Receiver.FFrames, Receiver.FNote]));
    Expect(Relay.FError + Receiver.FError = '', Relay.FError + Receiver.FError);
    Expect(Sender.FFailures = 0, 'The sender failed: ' + Sender.FNote);
    // Every session loses the start until the first keyframe is recognized.
    Expect(Watchers[0].FPictures > (Sender.FSent - Sender.FCount * 5) * RATE, 'Too little arrived behind the relay');
    Expect(Receiver.FFrames > (Sender.FSent - Sender.FCount * 5) * RATE, 'Too little was converted');
    Expect(Watchers[0].FBackwards = 0, 'Time went back behind the relay');
    Expect(Watchers[0].FMaxGap < 5, 'Time jumped behind the relay');
  finally
    Sender.Free;
    Receiver.Free;
    Relay.Free;
  end;
end;

procedure RunTimed(AWork: TWork; ATimes: TList<Integer>);
var
  Early, Late: Double;
begin
  AWork.Start;
  Watch(AWork,
    function: String
    begin
      Result:=Format('%.0f ms', [Average(ATimes, 0.9, 1)]);
    end);
  Early:=Average(ATimes, WARMUP, 0.45);
  Late:=Average(ATimes, 0.8, 1);
  WriteLn(Format('average %.0f ms early, %.0f ms late', [Early, Late]));
  // Only reported: other programs on the computer change it as well.
  if Late > Early * 1.25 then
    WriteLn('NOTE: the work became slower');
end;

procedure Run;
var
  Kind: String;
  Minutes: Double;
  Blocks: TBlocksWork;
  Jobs: TJobsWork;
  Watcher: TWatcher;
  Early, Late, Known: UInt64;
  Pair: TPair<String, Integer>;
  I: Integer;
begin
  Kind:=ParamStr(1);
  Minutes:=StrToFloat(ParamStr(2), TFormatSettings.Invariant);
  RandSeed:=StrToIntDef(ParamStr(3), 1);
  Port:=42000 + IndexText(Kind, ['live', 'playlist', 'receive', 'blocks', 'jobs']) * 100 + RandSeed MOD 20 * 500;
  WriteLn(Format('%s for %.1f minutes, seed %d', [Kind, Minutes, RandSeed]));
  MakeClip('clip.mp4', CLIP_SECONDS, WIDTH, HEIGHT, RATE);
  MakeClip('short.mp4', 5, WIDTH, HEIGHT, RATE);
  MakeClip('other.mp4', 7, 480, 480, 30);
  if Kind = 'live' then
    RunLive(Minutes)
  else
  if Kind = 'playlist' then
    RunPlaylist(Minutes)
  else
  if Kind = 'receive' then
    RunReceive(Minutes)
  else
  if Kind = 'blocks' then
  begin
    Blocks:=TBlocksWork.Create(Minutes);
    Blocks.FMilliseconds:=TList<Integer>.Create;
    RunTimed(Blocks, Blocks.FMilliseconds);
    Blocks.FMilliseconds.Free;
    Blocks.Free;
  end else
  begin
    Jobs:=TJobsWork.Create(Minutes);
    Jobs.FMilliseconds:=TList<Integer>.Create;
    RunTimed(Jobs, Jobs.FMilliseconds);
    Jobs.FMilliseconds.Free;
    Jobs.Free;
  end;

  for Watcher IN Watchers do
    WriteLn(Watcher.Text);
  Early:=Median(Memory, WARMUP, 0.45);
  Late:=Median(Memory, 0.85, 1);
  WriteLn(Format('memory: %.1f MB after warming up, %.1f MB at the end', [Early / 1048576, Late / 1048576]));
  Expect(Late < Early + MEMORY_ALLOWANCE, 'Memory grew');
  Early:=Lowest(Handles, WARMUP, 0.5);
  Late:=Lowest(Handles, 0.75, 1);
  // The SRT library in FFmpeg loses two semaphores with every connection that sent
  // pictures; the same happens without this library.
  Known:=0;
  for Watcher IN Watchers do
    if Pos('srt', Watcher.FName) > 0 then
      Inc(Known, 2 * Watcher.FSessions);
  WriteLn(Format('handles: %d after warming up, %d at the end', [Early, Late]));
  Expect(Late < Early + HANDLE_ALLOWANCE + Known, 'Handles grew');
  WriteLn(Format('log: %d different messages, %d dropped', [LogTexts.Count, Log.Dropped]));
  I:=0;
  for Pair IN LogTexts do
  begin
    Inc(I);
    if I <= 25 then
      WriteLn(Format('  %dx %s', [Pair.Value, Pair.Key]));
  end;
end;

var
  Text: String;
begin
  if ParamCount < 2 then
  begin
    WriteLn('MediaEndurance <live|playlist|receive|blocks|jobs> <minutes> [seed] [destinations]');
    Halt(2);
  end;
  Directory:=TMediaTestDirectory.Create;
  Memory:=TList<UInt64>.Create;
  Handles:=TList<UInt64>.Create;
  Watchers:=TObjectList<TWatcher>.Create;
  Failures:=TStringList.Create;
  LogTexts:=TDictionary<String, Integer>.Create;
  Log:=TMediaLog.Listen;
  try
    Run;
  except
    on E: Exception do
      Failures.Add(E.ClassName + ': ' + E.Message);
  end;
  Watchers.Free;
  Directory.Free;
  for Text IN Failures do
    WriteLn('FAIL: ' + Text);
  if Failures.Count > 0 then
    Halt(1);
  WriteLn('PASS');
end.
