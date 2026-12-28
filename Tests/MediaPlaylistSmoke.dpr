program MediaPlaylistSmoke;

{$APPTYPE CONSOLE}

// Plays lists of clips with known brightness and loudness and measures the recordings.
uses
{$IFDEF FPC}
{$IFDEF UNIX}
  cthreads,
{$ENDIF}
  SysUtils,
  Classes,
{$ELSE}
  System.SysUtils,
  System.Classes,
  Winapi.Windows,
{$ENDIF}
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Events,
  TFFmpeg.Media.Capabilities,
  TFFmpeg.Media.Convert,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Join,
  TFFmpeg.Media.Live,
  TFFmpeg.Media.Network,
  TFFmpeg.Media.Playlist,
  TFFmpeg.Media.Reader,
  TFFmpeg.Media.Remux,
  TFFmpeg.Media.Writer,
  TFFmpeg.Media.Internal.Events,
  MediaTestSupport;

const
  WIDTH = 160;
  HEIGHT = 90;
  RATE = 25;

type
  TTestProcedure = procedure;

  TTestThread = class(TThread)
  private
    FTest: TTestProcedure;
    FNumber: Integer;
    FError: String;
  protected
    procedure Execute; override;
  public
    constructor Create(ATest: TTestProcedure; ANumber: Integer);
  end;

  // Sends a list to a recording and keeps what is reported.
  TPlayout = class(TThread)
  private
    FList: IMediaPlaylist;
    FName: String;
    FFiller: String;
    FAddress: String;
    FSound: String;
    FLog: String;
    FText: String;
    FError: String;
    FCategory: TMediaErrorCategory;
    FSource: IMediaCancellationSource;
    FMilliseconds: Int64;
    FNumber: Integer;
    procedure Change(const AEntry: TMediaPlaylistEntry);
    procedure Message(const AMessage: TMediaMessage);
  protected
    procedure Execute; override;
  public
    constructor Create(const AList: IMediaPlaylist; const AName: String; const AFiller: String = '';
      const AAddress: String = '');
    destructor Destroy; override;
    // Waits for the end and measures; one digit per tenth of a second.
    procedure Complete;
  end;

  TSender = class(TThread)
  private
    FURL: String;
    FFiles: TMediaStrings;
    FPause: Cardinal;
    FError: String;
  protected
    procedure Execute; override;
  public
    constructor Create(const AURL: String; const AFiles: TMediaStrings; APause: Cardinal);
    destructor Destroy; override;
  end;

var
  Directory: TMediaTestDirectory;
  Lock: TRTLCriticalSection;
  Port: Integer;
  VideoEncoder, AudioEncoder: String;

procedure Check(ACondition: Boolean; const AMessage: String);
begin
  if NOT ACondition then
    raise Exception.Create(AMessage);
end;

procedure Report(const AText: String);
begin
  EnterCriticalSection(Lock);
  try
    WriteLn(AText);
  finally
    LeaveCriticalSection(Lock);
  end;
end;

function Fixture(const AName: String): String;
begin
  Result:=ExpandFileName(ExtractFilePath(ParamStr(0)) + '..' + PathDelim + 'fixtures' + PathDelim + AName);
end;

function Clip(const AName: String): String;
begin
  Result:=Directory.FileName(AName + '.mkv');
end;

constructor TTestThread.Create(ATest: TTestProcedure; ANumber: Integer);
begin
  FTest:=ATest;
  FNumber:=ANumber;
  inherited Create(False);
end;

procedure TTestThread.Execute;
begin
  try
    FTest;
    Report('Test ' + IntToStr(FNumber) + ' is done');
  except
    on E: Exception do
    begin
      FError:=E.ClassName + ': ' + E.Message;
      Report('FAILED test ' + IntToStr(FNumber) + ': ' + FError);
    end;
  end;
end;

procedure Encoders(var ASettings: TMediaWriterSettings);
var
  Video: TMediaVideoEncoding;
  Audio: TMediaAudioEncoding;
begin
  Video:=ASettings.Video;
  Video.EncoderName:=VideoEncoder;
  if VideoEncoder <> 'libx264' then
  begin
    Video.Options:=nil;
    Video.BitRate:=4000000;
  end;
  ASettings.Video:=Video;
  Audio:=ASettings.Audio;
  Audio.EncoderName:=AudioEncoder;
  ASettings.Audio:=Audio;
end;

// Brightness 0 to 9; the sound is a square wave of the same level.
procedure MakeClip(const AName: String; ALevel, AFrames: Integer; AWidth: Integer = WIDTH; AHeight: Integer = HEIGHT; AFrameRate: Integer = RATE);
var
  Settings: TMediaWriterSettings;
  Writer: IMediaWriter;
  Picture, Sound: TBytes;
  I, J, Count: Integer;
  Value: SmallInt;
begin
  Settings:=TMediaWriterSettings.H264MP4(AWidth, AHeight, TMediaRate.Create(AFrameRate, 1));
  Settings.MuxerName:='matroska';
  Settings.Audio:=TMediaAudioEncoding.PCM(48000, 2);
  Encoders(Settings);
  Settings.Audio:=TMediaAudioEncoding.PCM(48000, 2);
  Writer:=TMediaWriter.OpenFile(Clip(AName), Settings);
  SetLength(Picture, AWidth * AHeight * 4);
  FillChar(Picture[0], Length(Picture), ALevel * 25 + 12);
  Count:=48000 DIV AFrameRate;
  SetLength(Sound, Count * 4);
  for I:=0 to AFrames - 1 do
  begin
    Writer.SubmitVideo(TMediaFrames.CopyVideo(Picture, AWidth, AHeight, AWidth * 4, mpfBGRA32, TMediaTime.Unknown));
    for J:=0 to Count * 2 - 1 do
    begin
      Value:=ALevel * 1000;
      if (I * Count + J DIV 2) DIV 60 MOD 2 = 1 then
        Value:=-Value;
      Move(Value, Sound[J * 2], 2);
    end;
    Writer.SubmitAudio(TMediaFrames.CopyAudio(Sound, Count, 48000, msfS16, TMediaChannelLayout.Stereo, TMediaTime.Unknown));
  end;
  Writer.Finish;
end;

constructor TPlayout.Create(const AList: IMediaPlaylist; const AName, AFiller, AAddress: String);
begin
  FAddress:=AAddress;
  FList:=AList;
  FName:=AName;
  FFiller:=AFiller;
  FSource:=TMediaCancellation.CreateSource;
  inherited Create(False);
end;

destructor TPlayout.Destroy;
begin
  FSource.Cancel;
  WaitFor;
  inherited Destroy;
end;

procedure TPlayout.Change(const AEntry: TMediaPlaylistEntry);
const
  STATES: Array[TMediaPlaylistState] of Char = ('w', '>', '.', 's', '!');
begin
  FLog:=FLog + IntToStr(AEntry.ID) + STATES[AEntry.State] + ' ';
end;

procedure TPlayout.Message(const AMessage: TMediaMessage);
begin
  FText:=FText + AMessage.Text + ' | ';
end;

function OutputSettings(const AFiller: String): TMediaPlaylistSettings;
var
  Convert: TMediaAVConvertSettings;
  Output: TMediaWriterSettings;
begin
  Result:=TMediaPlaylistSettings.Create(WIDTH, HEIGHT, TMediaRate.Create(RATE, 1));
  Convert:=Result.Convert;
  Output:=Convert.Output;
  Encoders(Output);
  Convert.Output:=Output;
  Result.Convert:=Convert;
  Result.Filler:=AFiller;
end;

procedure TPlayout.Execute;
var
  Settings: TMediaPlaylistSettings;
  Events: TMediaEvents;
  Started: UInt64;
begin
  Events:=TMediaEvents.Create;
  Started:=MediaClock;
  try
    try
      Events.NativeMessages:=False;
      Events.OnMessage:=Message;
      Settings:=OutputSettings(FFiller);
      Settings.OnChange:=Change;
      if FAddress <> '' then
        TMediaLive.SendPlaylist(FList, FAddress, Settings, nil, FSource.Token, Events)
      else
        TMediaLive.SendPlaylistTo(FList, TMediaDestinations.Create([TMediaDestination.ToFile(Clip(FName))]), Settings, nil, FSource.Token, Events);
    except
      on E: EFFmpegMediaError do
      begin
        FError:=E.Message;
        FCategory:=E.Category;
      end;
      on E: Exception do
        FError:=E.ClassName + ' ' + E.Message;
    end;
  finally
    FMilliseconds:=MediaClock - Started;
    Events.Free;
  end;
end;

// Levels of the picture and the sound per tenth of a second.
procedure Measure(const AFilename: String; out APicture, ASound: String; out AFrames: Integer);
var
  Reader: IMediaReader;
  Settings: TMediaReaderSettings;
  Sample: IMediaSample;
  Bytes: TBytes;
  Last, Length100, I, Level, Peak, Filled: Integer;
  Value: SmallInt;
begin
  APicture:='';
  ASound:='';
  AFrames:=0;
  Last:=-1;
  Peak:=0;
  Filled:=0;
  Settings:=TMediaReaderSettings.Default;
  Reader:=TMediaReader.OpenFile(AFilename, Settings);
  while Reader.ReadSample(Sample) = mrsSample do
  begin
    Bytes:=Sample.CopyBytes;
    if Sample.Kind = mkVideo then
    begin
      Inc(AFrames);
      Length100:=Sample.Timestamp.Microseconds DIV 100000;
      if Length100 = Last then
        Continue;
      Check(Length100 = Last + 1, AFilename + ': pictures are missing');
      Last:=Length100;
      Level:=Bytes[((HEIGHT DIV 2) * WIDTH + WIDTH DIV 2) * 4] DIV 25;
      if Level > 9 then
        Level:=9;
      APicture:=APicture + IntToStr(Level);
      Continue;
    end;
    for I:=0 to Length(Bytes) DIV 4 - 1 do
    begin
      Move(Bytes[I * 4], Value, 2);
      if Abs(Integer(Value)) > 400 then
        Inc(Peak, Abs(Integer(Value)));
      Inc(Filled);
      if Filled = 4800 then
      begin
        Level:=(Peak DIV 4800 + 500) DIV 1000;
        if Level > 9 then
          Level:=9;
        ASound:=ASound + IntToStr(Level);
        Filled:=0;
        Peak:=0;
      end;
    end;
  end;
end;

procedure TPlayout.Complete;
var
  Picture, Sound: String;
begin
  WaitFor;
  Check(FError = '', FName + ': ' + FError);
  Measure(Clip(FName), Picture, Sound, FNumber);
  FError:=Picture;
  Report(FName + ' ' + IntToStr(FMilliseconds) + ' ms, ' + IntToStr(FNumber) + ' pictures, ' + FLog + #10 + '  ' + Picture + #10 + '  ' + Sound +
    #10 + '  ' + FText);
  // Sound within a tenth of a second of its picture.
  Check(Abs(Length(Picture) - Length(Sound)) <= 2, FName + ': picture and sound differ in length');
  FSound:=Sound;
end;

// How often a level occurs in a row at most.
function Run(const ALevels: String; ALevel: Char): Integer;
var
  I, Count: Integer;
begin
  Result:=0;
  Count:=0;
  for I:=1 to Length(ALevels) do
  begin
    if ALevels[I] = ALevel then
      Inc(Count)
    else
      Count:=0;
    if Count > Result then
      Result:=Count;
  end;
end;

procedure CheckRun(const ALevels: String; ALevel: Char; ALength, ATolerance: Integer; const AWhat: String);
begin
  Check(Abs(Run(ALevels, ALevel) - ALength) <= ATolerance, AWhat + ': level ' + ALevel + ' lasted ' + IntToStr(Run(ALevels, ALevel)) + ' instead of ' +
    IntToStr(ALength));
end;

procedure TestOrder;
var
  List: IMediaPlaylist;
  Playout: TPlayout;
begin
  List:=TMediaPlaylists.Create;
  List.Add(TMediaPlaylistItem.FromFile(Clip('three')));
  // Another size and rate, and only a part of it.
  List.Add(TMediaPlaylistItem.FromFile(Clip('large'), TMediaTime.FromSeconds(0.5), TMediaTime.FromSeconds(1)));
  List.Add(TMediaPlaylistItem.FromFile(Clip('five')));
  List.Finish;
  Playout:=TPlayout.Create(List, 'order');
  try
    Playout.Complete;
    Check(Playout.FLog = '1> 1. 2> 2. 3> 3. ', 'Wrong order: ' + Playout.FLog);
    Check(Playout.FNumber = 125, 'Wrong number of pictures');
    CheckRun(Playout.FError, '3', 20, 1, 'Pictures');
    CheckRun(Playout.FError, '7', 10, 1, 'Pictures');
    CheckRun(Playout.FError, '5', 20, 1, 'Pictures');
    CheckRun(Playout.FSound, '3', 20, 1, 'Sound');
    CheckRun(Playout.FSound, '7', 10, 1, 'Sound');
    CheckRun(Playout.FSound, '5', 20, 1, 'Sound');
    Check(Run(Playout.FSound, '0') <= 1, 'There is a gap in the sound');
    Check((Playout.FMilliseconds > 3800) AND (Playout.FMilliseconds < 6500), 'Not in real time');
  finally
    Playout.Free;
  end;
  Check(Length(List.Entries) = 0, 'Played items must leave the list');
end;

procedure TestEditing;
var
  List: IMediaPlaylist;
  Playout: TPlayout;
  First, Second, Third, Fourth: Integer;
begin
  List:=TMediaPlaylists.Create;
  First:=List.Add(TMediaPlaylistItem.FromFile(Clip('long')));
  Second:=List.Add(TMediaPlaylistItem.FromFile(Clip('three')));
  Playout:=TPlayout.Create(List, 'editing');
  try
    Sleep(1000);
    Check(List.Current.ID = First, 'The first item should play');
    Check(List.Position.Valid AND List.Remaining.Valid AND (Abs(List.Position.Seconds + List.Remaining.Seconds - 6) < 0.3), 'Wrong times');
    Check(NOT List.Remove(First), 'The current item cannot be removed');
    Third:=List.InsertBefore(Second, TMediaPlaylistItem.FromFile(Clip('five')));
    Fourth:=List.Add(TMediaPlaylistItem.FromFile(Clip('nine')));
    Check(List.Remove(Second) AND NOT List.Remove(Second), 'Removing');
    Check(List.MoveBefore(Fourth, Third) AND List.MoveBefore(Fourth, 0), 'Moving');
    Check((Length(List.Entries) = 2) AND (List.Entries[0].ID = Third), 'Wrong order after editing');
    List.Skip;
    Sleep(1000);
    Check(List.Current.ID = Third, 'Skipping did not reach the next item');
    Check(List.PlayNow(Fourth), 'Play now');
    Check(NOT List.PlayNow(Second), 'Playing a removed item');
    List.Finish;
    Playout.Complete;
    Check(Playout.FLog = '1> 1s 3> 3s 4> 4. ', 'Wrong events: ' + Playout.FLog);
    Check((Run(Playout.FError, '1') >= 8) AND (Run(Playout.FError, '1') <= 22), 'The skipped item lasted too long');
    CheckRun(Playout.FError, '9', 20, 1, 'After skipping');
    Check(Run(Playout.FError, '0') = 0, 'Black between the items');
  finally
    Playout.Free;
  end;
end;

procedure TestFiller;
var
  List: IMediaPlaylist;
  Playout: TPlayout;
begin
  List:=TMediaPlaylists.Create;
  Playout:=TPlayout.Create(List, 'filled', Clip('short'));
  try
    // Longer than the filler, which must repeat.
    Sleep(2500);
    Check(List.Current.ID = 0, 'Nothing should play');
    List.Add(TMediaPlaylistItem.FromFile(Clip('five')));
    List.Finish;
    Playout.Complete;
    Check(Playout.FLog = '0> 1> 1. ', 'Wrong events: ' + Playout.FLog);
    Check(Run(Playout.FError, '8') >= 17, 'The filler did not repeat');
    Check(Run(Playout.FSound, '8') >= 17, 'The filler lost its sound');
    CheckRun(Playout.FError, '5', 20, 1, 'After the filler');
  finally
    Playout.Free;
  end;

  // Black without one.
  List:=TMediaPlaylists.Create;
  Playout:=TPlayout.Create(List, 'black');
  try
    Sleep(1200);
    List.Add(TMediaPlaylistItem.FromFile(Clip('five')));
    Sleep(3200);
    List.Stop;
    Playout.Complete;
    Check(Playout.FLog = '0> 1> 1. 0> ', 'Wrong events: ' + Playout.FLog);
    Check((Run(Playout.FError, '0') >= 5) AND (Run(Playout.FSound, '0') >= 5), 'Black is missing');
  finally
    Playout.Free;
  end;
end;

procedure TestFailures;
var
  List: IMediaPlaylist;
  Playout, Second: TPlayout;
  I: Integer;
begin
  List:=TMediaPlaylists.Create;
  List.Add(TMediaPlaylistItem.FromFile(Clip('missing')));
  List.Add(TMediaPlaylistItem.FromFile(Clip('three')));
  List.Add(TMediaPlaylistItem.FromFile(Fixture('media-generation.json')));
  List.Add(TMediaPlaylistItem.FromFile(Clip('three'), TMediaTime.FromSeconds(60), TMediaTime.Unknown));
  List.Add(TMediaPlaylistItem.FromFile(Clip('five')));
  // The list itself must not be overwritten by its recording.
  List.Add(TMediaPlaylistItem.FromFile(Clip('failures')));
  List.Finish;
  Playout:=TPlayout.Create(List, 'failures');
  Second:=nil;
  try
    Sleep(700);
    Second:=TPlayout.Create(List, 'twice');
    Second.WaitFor;
    Check((Second.FError <> '') AND (Second.FCategory = mecInvalidState), 'A list can only be sent once at a time');
    Playout.Complete;
    Check(Playout.FLog = '1! 2> 3! 4! 2. 5> 6! 5. ', 'Wrong events: ' + Playout.FLog);
    Check((Pos('Leaving out item 1', Playout.FText) > 0) AND (Pos('Playing item 2', Playout.FText) > 0), 'Messages are missing: ' + Playout.FText);
    Check(Playout.FNumber = 100, 'Wrong number of pictures');
  finally
    Second.Free;
    Playout.Free;
  end;

  for I:=0 to 3 do
  try
    case I of
      0: List.Add(TMediaPlaylistItem.FromFile(''));
      1: List.Add(TMediaPlaylistItem.FromFile('x', TMediaTime.FromSeconds(-1), TMediaTime.Unknown));
      2: List.Add(TMediaPlaylistItem.FromAddress('udp://127.0.0.1:1', TMediaTime.FromSeconds(0)));
      3: TMediaLive.SendPlaylist(List, 'udp://127.0.0.1:1', TMediaPlaylistSettings.Create(0, 0, TMediaRate.Unknown));
    end;
    raise Exception.Create('Invalid settings were accepted: ' + IntToStr(I));
  except
    on E: EFFmpegMediaError do
      Check(E.Category = mecInvalidSettings, E.Message);
  end;
end;

procedure TestPictures;
var
  List: IMediaPlaylist;
  Playout: TPlayout;
begin
  List:=TMediaPlaylists.Create;
  // A picture needs a duration, sound comes with the filler's picture.
  List.Add(TMediaPlaylistItem.FromFile(Fixture('colors.bmp'), TMediaTime.Unknown, TMediaTime.FromSeconds(1)));
  List.Add(TMediaPlaylistItem.FromFile(Fixture('tone.flac')));
  List.Add(TMediaPlaylistItem.FromFile(Clip('three')));
  List.Finish;
  Playout:=TPlayout.Create(List, 'pictures', Clip('short'));
  try
    Playout.Complete;
    Check(Playout.FLog = '1> 1. 2> 2. 3> 3. ', 'Wrong events: ' + Playout.FLog);
    Check(Playout.FNumber >= 25 + 50, 'The picture was too short');
  finally
    Playout.Free;
  end;
end;

procedure TestRepeats;
var
  List: IMediaPlaylist;
  Playout: TPlayout;
begin
  List:=TMediaPlaylists.Create;
  List.Repeats:=True;
  List.Add(TMediaPlaylistItem.FromFile(Clip('three'), TMediaTime.Unknown, TMediaTime.FromSeconds(0.6)));
  List.Add(TMediaPlaylistItem.FromFile(Clip('five'), TMediaTime.Unknown, TMediaTime.FromSeconds(0.6)));
  Playout:=TPlayout.Create(List, 'repeats');
  try
    Sleep(3500);
    List.Stop;
    Playout.Complete;
    Check(Pos('1> 1. 2> 2. 1> 1. 2> 2. 1>', Playout.FLog) = 1, 'Wrong events: ' + Playout.FLog);
    Check(Run(Playout.FError, '0') = 0, 'Black between the items');
    Check(Length(List.Entries) >= 1, 'The items must stay in the list');
  finally
    Playout.Free;
  end;

  // Cancelling keeps the recording, too.
  Playout:=TPlayout.Create(List, 'cancelled');
  try
    Sleep(1500);
    Playout.FSource.Cancel;
    Playout.WaitFor;
    Check(Playout.FCategory = mecCancelled, 'Cancelling: ' + Playout.FError);
  finally
    Playout.Free;
  end;
end;

constructor TSender.Create(const AURL: String; const AFiles: TMediaStrings; APause: Cardinal);
begin
  FURL:=AURL;
  FFiles:=AFiles;
  FPause:=APause;
  inherited Create(False);
end;

destructor TSender.Destroy;
begin
  WaitFor;
  if FError <> '' then
    Report('Sender: ' + FError);
  inherited Destroy;
end;

procedure TSender.Execute;
var
  Settings: TMediaJoinSettings;
  Convert: TMediaAVConvertSettings;
  Output: TMediaWriterSettings;
  I: Integer;
begin
  Settings:=TMediaLive.DefaultSettings;
  // The clip has a single keyframe and uncompressed sound.
  Settings.Mode:=mjmConvert;
  Convert:=Settings.Convert;
  Output:=Convert.Output;
  Encoders(Output);
  Convert.Output:=Output;
  Convert.VideoTiming:=mvpConstantRate;
  Settings.Convert:=Convert;
  for I:=0 to High(FFiles) do
  try
    if I > 0 then
      Sleep(FPause);
    TMediaLive.SendFile(FFiles[I], FURL, Settings);
  except
    on E: Exception do
      FError:=E.Message;
  end;
end;

// FFV1 cannot be sent.
function CanSend: Boolean;
begin
  Result:=VideoEncoder = 'libx264';
end;

procedure TestLive;
var
  List: IMediaPlaylist;
  Playout: TPlayout;
  Sender: TSender;
  Item: TMediaPlaylistItem;
  Input: TMediaInputSettings;
  Network: TMediaReceiveSettings;
  Address: String;
begin
  if NOT CanSend then
    Exit;
  EnterCriticalSection(Lock);
  Inc(Port, 3);
  Address:='udp://127.0.0.1:' + IntToStr(Port);
  LeaveCriticalSection(Lock);
  List:=TMediaPlaylists.Create;
  List.Add(TMediaPlaylistItem.FromFile(Clip('three')));
  Item:=TMediaPlaylistItem.FromAddress(Address, TMediaTime.FromSeconds(12));
  Input:=Item.Input;
  Network:=Input.Network;
  Network.EndAfterMilliseconds:=1000;
  Input.Network:=Network;
  Item.Input:=Input;
  List.Add(Item);
  List.Add(TMediaPlaylistItem.FromFile(Clip('nine')));
  List.Finish;
  // Is away for a while and comes back.
  Sender:=TSender.Create(Address, [Clip('long'), Clip('long')], 3000);
  Playout:=TPlayout.Create(List, 'live', Clip('short'));
  try
    Playout.Complete;
    // The clips are 6 s long, and the first one began before its turn.
    Check(Pos('1> 1. 2> ', Playout.FLog) = 1, 'Wrong events: ' + Playout.FLog);
    Check(Pos('0> 2. 3> 3. ', StringReplace(Playout.FLog, '0> 0> ', '0> ', [])) + Pos('2. 3> 3. ', Playout.FLog) > 0, 'Wrong end: ' + Playout.FLog);
    Check(Abs(Playout.FNumber - 16 * RATE) <= 2, 'The live item must last exactly its duration');
    Check(Run(Playout.FError, '1') >= 15, 'The live source was not shown');
    Check(Run(Playout.FError, '8') >= 10, 'The filler was not shown');
    // The last picture of the source stays for a second only.
    Check(Length(Playout.FError) = Length(Playout.FSound), 'Lengths differ');
    Check(Run(Playout.FSound, '0') <= 15, 'The frozen picture stayed too long');
    Check(Pos('1', Copy(Playout.FError, Pos('88888', Playout.FError), MaxInt)) > 0, 'The live source did not return');
  finally
    Playout.Free;
    Sender.Free;
  end;
end;

procedure TestAddress;
var
  List: IMediaPlaylist;
  Playout: TPlayout;
  Settings: TMediaRemuxSettings;
  Address, Picture, Sound: String;
  Count: Integer;
begin
  if NOT CanSend then
    Exit;
  EnterCriticalSection(Lock);
  Inc(Port, 3);
  Address:='udp://127.0.0.1:' + IntToStr(Port);
  LeaveCriticalSection(Lock);
  List:=TMediaPlaylists.Create;
  List.Add(TMediaPlaylistItem.FromFile(Clip('three')));
  List.Add(TMediaPlaylistItem.FromFile(Clip('five')));
  List.Finish;
  Playout:=TPlayout.Create(List, 'sent', '', Address);
  try
    Settings:=TMediaRemuxSettings.Default;
    Settings.Input:=TMediaInputSettings.Live;
    TMediaRemux.CopyURL(Address, Clip('sent'), Settings);
    Playout.WaitFor;
    Check(Playout.FError = '', Playout.FError);
  finally
    Playout.Free;
  end;
  Measure(Clip('sent'), Picture, Sound, Count);
  Report('Received ' + IntToStr(Count) + ' pictures' + #10 + '  ' + Picture + #10 + '  ' + Sound);
  Check(Count >= 90, 'Pictures are missing');
  CheckRun(Picture, '5', 20, 1, 'Received pictures');
end;

procedure RunTogether;
const
  TESTS: Array[0..7] of TTestProcedure = (TestOrder, TestEditing, TestFiller, TestFailures, TestPictures, TestRepeats, TestLive, TestAddress);
var
  Threads: Array[0..7] of TTestThread;
  Error: String;
  I: Integer;
begin
  // One test alone, by its number.
  if ParamCount = 1 then
  begin
    TESTS[StrToInt(ParamStr(1))];
    Exit;
  end;
  for I:=0 to High(TESTS) do
    Threads[I]:=TTestThread.Create(TESTS[I], I);
  Error:='';
  for I:=0 to High(TESTS) do
  begin
    Threads[I].WaitFor;
    if Threads[I].FError <> '' then
      Error:=Error + #10 + IntToStr(I) + ' ' + Threads[I].FError;
    Threads[I].Free;
  end;
  Check(Error = '', Error);
end;

function Available(const AFirst, ASecond: String): String;
begin
  Result:=AFirst;
  if NOT TMediaCapabilities.HasEncoder(AFirst) then
    Result:=ASecond;
  if NOT TMediaCapabilities.HasEncoder(Result) then
    Result:='';
end;

begin
  try
{$IFDEF FPC}
    InitCriticalSection(Lock);
{$ELSE}
    InitializeCriticalSection(Lock);
{$ENDIF}
    Randomize;
    Port:=21000 + Random(20000);
    VideoEncoder:=Available('libx264', 'ffv1');
    AudioEncoder:=Available('aac', 'mp2');
    if (VideoEncoder = '') OR (AudioEncoder = '') then
    begin
      WriteLn('PASS: skipped, this runtime has no suitable encoders');
      Exit;
    end;
    Directory:=TMediaTestDirectory.Create;
    try
      MakeClip('three', 3, 50);
      MakeClip('five', 5, 50);
      MakeClip('nine', 9, 50);
      MakeClip('short', 8, 20);
      MakeClip('long', 1, 150);
      MakeClip('large', 7, 100, 320, 240, 50);
      RunTogether;
    finally
      Directory.Free;
    end;
    WriteLn('PASS: playlists, editing while sending, filler, failing items, pictures, repeating and live items');
  except
    on E: Exception do
    begin
      WriteLn(E.ClassName, ': ', E.Message);
      Halt(1);
    end;
  end;
end.
