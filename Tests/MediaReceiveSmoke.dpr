program MediaReceiveSmoke;

{$APPTYPE CONSOLE}

// Receives from senders in this process, on 127.0.0.1 only.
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
  FFTypes,
  libavcodec_codec_par,
  libavcodec_packet,
  libavformat,
  libavformat_avio,
  libavutil_dict,
  libavutil_mathematics,
  libavutil_rational,
  TFFmpeg.Input,
  TFFmpeg.Utils,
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
  TFFmpeg.Media.Packets,
  TFFmpeg.Media.Reader,
  TFFmpeg.Media.Remux,
  TFFmpeg.Media.Tracks,
  TFFmpeg.Media.Writer,
  TFFmpeg.Media.Internal.Events,
  MediaTestSupport;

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

  // Sends remux.mp4 as often as asked, after a delay.
  TSender = class(TThread)
  private
    FURL: String;
    FCount: Integer;
    FDelay: Cardinal;
    FNetwork: TMediaNetworkSettings;
    FSource: IMediaCancellationSource;
    FError: String;
  protected
    procedure Execute; override;
  public
    constructor Create(const AURL: String; ACount: Integer; ADelay: Cardinal; const ANetwork: TMediaNetworkSettings);
    destructor Destroy; override;
  end;

  // Sends an MPEG-TS file as it is and leaves out some datagrams.
  TLossySender = class(TThread)
  private
    FURL: String;
    FFilename: String;
    FMilliseconds: Integer;
  protected
    procedure Execute; override;
  public
    constructor Create(const AURL, AFilename: String; AMilliseconds: Integer);
    destructor Destroy; override;
  end;

  // A camera, seen from the receiver.
  TRTSPSender = class(TThread)
  private
    FURL: String;
    FCode: Integer;
    FHold: Boolean;
    FStarted: UInt64;
  protected
    procedure Execute; override;
  public
    constructor Create(const AURL: String; AHold: Boolean = False);
    destructor Destroy; override;
  end;

  // The far end of a relay.
  TRecorder = class(TThread)
  private
    FURL: String;
    FFilename: String;
    FError: String;
  protected
    procedure Execute; override;
  public
    constructor Create(const AURL, AFilename: String);
    destructor Destroy; override;
  end;

  TCanceller = class(TThread)
  private
    FSource: IMediaCancellationSource;
    FDelay: Cardinal;
  protected
    procedure Execute; override;
  public
    constructor Create(ADelay: Cardinal);
    destructor Destroy; override;
  end;

  TMessages = class
  private
    FText: String;
  public
    procedure Add(const AMessage: TMediaMessage);
  end;

var
  Directory: TMediaTestDirectory;
  Port: Integer;
  Lock: TRTLCriticalSection;

procedure Check(ACondition: Boolean; const AMessage: String);
begin
  if NOT ACondition then
    raise Exception.Create(AMessage);
end;

function Fixture(const AName: String): String;
begin
  Result:=ExpandFileName(ExtractFilePath(ParamStr(0)) + '..' + PathDelim + 'fixtures' + PathDelim + AName);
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

function NextAddress(const AProtocol: String): String;
begin
  EnterCriticalSection(Lock);
  try
    Inc(Port, 3);
    Result:=AProtocol + '://127.0.0.1:' + IntToStr(Port);
  finally
    LeaveCriticalSection(Lock);
  end;
end;

constructor TTestThread.Create(ATest: TTestProcedure; ANumber: Integer);
begin
  FNumber:=ANumber;
  FTest:=ATest;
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

constructor TSender.Create(const AURL: String; ACount: Integer; ADelay: Cardinal; const ANetwork: TMediaNetworkSettings);
begin
  FURL:=AURL;
  FCount:=ACount;
  FDelay:=ADelay;
  FNetwork:=ANetwork;
  FSource:=TMediaCancellation.CreateSource;
  inherited Create(False);
end;

destructor TSender.Destroy;
begin
  FSource.Cancel;
  // Free Pascal cannot wait twice on Linux.
  if NOT Finished then
    WaitFor;
  if FError <> '' then
    Report('Sender: ' + FError);
  inherited Destroy;
end;

procedure TSender.Execute;
var
  Sources: Array of String;
  Settings: TMediaJoinSettings;
  Convert: TMediaAVConvertSettings;
  Output: TMediaWriterSettings;
  I: Integer;
begin
  Sleep(FDelay);
  SetLength(Sources, FCount);
  for I:=0 to FCount - 1 do
    Sources[I]:=Fixture('remux.mp4');
  Settings:=TMediaLive.DefaultSettings;
  Convert:=Settings.Convert;
  Output:=Convert.Output;
  Output.Network:=FNetwork;
  Convert.Output:=Output;
  Settings.Convert:=Convert;
  try
    TMediaLive.SendFiles(Sources, FURL, Settings, nil, FSource.Token);
  except
    on E: EMediaCancelled do;
    on E: Exception do
      FError:=E.Message;
  end;
end;

constructor TLossySender.Create(const AURL, AFilename: String; AMilliseconds: Integer);
begin
  FURL:=AURL;
  FFilename:=AFilename;
  FMilliseconds:=AMilliseconds;
  inherited Create(False);
end;

destructor TLossySender.Destroy;
begin
  if NOT Finished then
    WaitFor;
  inherited Destroy;
end;

procedure TLossySender.Execute;
const
  DATAGRAM = 1316;
var
  Context: PAVIOContext;
  Data: TMemoryStream;
  Name: UTF8String;
  Started: UInt64;
  Position, Number, Size: Integer;
begin
  Name:=StringToUTF8String(FURL + '?pkt_size=1316');
  Data:=TMemoryStream.Create;
  try
    Data.LoadFromFile(FFilename);
    if avio_open2(@Context, PAnsiChar(Name), AVIO_FLAG_WRITE, nil, nil) < 0 then
      Exit;
    try
      Started:=MediaClock;
      Position:=0;
      Number:=0;
      while Position < Data.Size do
      begin
        Size:=DATAGRAM;
        if Size > Data.Size - Position then
          Size:=Data.Size - Position;
        Inc(Number);
        if Number MOD 9 <> 0 then
        begin
          avio_write(Context, PByte(NativeUInt(Data.Memory) + NativeUInt(Position)), Size);
          avio_flush(Context);
        end;
        Inc(Position, Size);
        while Int64(MediaClock - Started) < Int64(Position) * FMilliseconds DIV Data.Size do
          Sleep(2);
      end;
    finally
      avio_closep(@Context);
    end;
  finally
    Data.Free;
  end;
end;

constructor TRTSPSender.Create(const AURL: String; AHold: Boolean);
begin
  FHold:=AHold;
  FURL:=AURL;
  inherited Create(False);
end;

destructor TRTSPSender.Destroy;
begin
  if NOT Finished then
    WaitFor;
  inherited Destroy;
end;

// Without a limit, FFmpeg waits forever when nobody listens.
function InterruptRTSP(AOpaque: Pointer): Integer; cdecl;
begin
  Result:=Ord(MediaClock - TRTSPSender(AOpaque).FStarted > 15000);
end;

procedure TRTSPSender.Execute;
var
  Input: TFFmpegInput;
  Output: PAVFormatContext;
  Options: PAVDictionary;
  Packet: PAVPacket;
  Stream: PAVStream;
  Name: UTF8String;
  Started: UInt64;
  Milliseconds: TAVRational;
begin
  Milliseconds.num:=1;
  Milliseconds.den:=1000;
  Name:=StringToUTF8String(FURL);
  Options:=nil;
  Output:=nil;
  Packet:=av_packet_alloc;
  Input:=TFFmpegInput.Create;
  try
    Sleep(700);
    FCode:=Input.ProbeFile(Fixture('remux.mp4'), Options, Default(TAVIOInterruptCB));
    if FCode >= 0 then
      FCode:=avformat_alloc_output_context2(@Output, nil, 'rtsp', PAnsiChar(Name));
    if FCode < 0 then
      Exit;
    FStarted:=MediaClock;
    Output.interrupt_callback.callback:=InterruptRTSP;
    Output.interrupt_callback.opaque:=Self;
    // Only the picture.
    Stream:=avformat_new_stream(Output, nil);
    avcodec_parameters_copy(Stream.codecpar, PPtrIdx(Input.FormatContext.streams, 0).codecpar);
    Stream.codecpar.codec_tag.tag:=0;
    av_dict_set(@Options, 'rtsp_transport', 'tcp', 0);
    FCode:=avformat_write_header(Output, @Options);
    if FCode < 0 then
      Exit;
    Started:=MediaClock;
    while (Input.ReadPacket(Packet) >= 0) AND (FCode >= 0) do
    begin
      if Packet.stream_index = 0 then
      begin
        while Int64(MediaClock - Started) < av_rescale_q(Packet.dts, PPtrIdx(Input.FormatContext.streams, 0).time_base, Milliseconds) do
          Sleep(2);
        av_packet_rescale_ts(Packet, PPtrIdx(Input.FormatContext.streams, 0).time_base, Stream.time_base);
        FCode:=av_interleaved_write_frame(Output, Packet);
      end;
      av_packet_unref(Packet);
    end;
    if FHold then
      Sleep(1500);
    av_write_trailer(Output);
  finally
    av_dict_free(@Options);
    avformat_free_context(Output);
    av_packet_free(@Packet);
    Input.Free;
  end;
end;

constructor TCanceller.Create(ADelay: Cardinal);
begin
  FDelay:=ADelay;
  FSource:=TMediaCancellation.CreateSource;
  inherited Create(False);
end;

destructor TCanceller.Destroy;
begin
  if NOT Finished then
    WaitFor;
  inherited Destroy;
end;

procedure TCanceller.Execute;
begin
  Sleep(FDelay);
  FSource.Cancel;
end;

procedure TMessages.Add(const AMessage: TMediaMessage);
begin
  FText:=FText + AMessage.Text + #10;
end;

function Input(AListen: Boolean; AEndAfter: Cardinal = 1500; const APassphrase: String = ''): TMediaInputSettings;
var
  Network: TMediaReceiveSettings;
begin
  Result:=TMediaInputSettings.Live;
  Network:=Result.Network;
  Network.Listen:=AListen;
  Network.EndAfterMilliseconds:=AEndAfter;
  Network.Passphrase:=APassphrase;
  Result.Network:=Network;
end;

function CountPackets(const AFilename: String; AKind: TMediaKind): Integer;
var
  Reader: IMediaPacketReader;
  Packet: IMediaPacket;
begin
  Result:=0;
  Reader:=TMediaPacketReader.OpenFile(AFilename);
  while Reader.ReadPacket(Packet) = mrsSample do
    if Packet.Format.Kind = AKind then
      Inc(Result);
end;

// Every picture must decode, beginning with the first and near time zero.
function DecodePictures(const AFilename: String; out ALast: Double): Integer;
var
  Reader: IMediaReader;
  Settings: TMediaReaderSettings;
  Sample: IMediaSample;
  First: Double;
begin
  Result:=0;
  First:=-1;
  ALast:=0;
  Settings:=TMediaReaderSettings.Default;
  Settings.AudioStreamIndex:=-2;
  Reader:=TMediaReader.OpenFile(AFilename, Settings);
  while Reader.ReadSample(Sample) = mrsSample do
  begin
    ALast:=Sample.Timestamp.Seconds;
    if First < 0 then
      First:=ALast;
    Inc(Result);
  end;
  Check((First >= 0) AND (First < 0.1), AFilename + ': begins at ' + FloatToStr(First));
end;

function Remux(AListen: Boolean; const APassphrase: String = ''): TMediaRemuxSettings;
begin
  Result:=TMediaRemuxSettings.Default;
  Result.Input:=Input(AListen, 1500, APassphrase);
end;

constructor TRecorder.Create(const AURL, AFilename: String);
begin
  FURL:=AURL;
  FFilename:=AFilename;
  inherited Create(False);
end;

destructor TRecorder.Destroy;
begin
  if NOT Finished then
    WaitFor;
  inherited Destroy;
end;

procedure TRecorder.Execute;
begin
  try
    TMediaRemux.CopyURL(FURL, FFilename, Remux(False));
  except
    on E: Exception do
      FError:=E.Message;
  end;
end;

// Receives the whole file, so that nothing may be missing.
procedure TestWhole(const AProtocol, APath, AContainer: String; ANetwork: TMediaNetworkSettings; const APassphrase: String = '');
var
  Sender: TSender;
  Address, Filename: String;
  Last: Double;
  Pictures: Integer;
begin
  Address:=NextAddress(AProtocol) + APath;
  Filename:=Directory.FileName('whole-' + AProtocol + AContainer);
  Sender:=TSender.Create(Address, 1, 700, ANetwork);
  try
    TMediaRemux.CopyURL(Address, Filename, Remux(True, APassphrase));
  finally
    Sender.Free;
  end;
  Pictures:=DecodePictures(Filename, Last);
  Report(AProtocol + ': ' + IntToStr(Pictures) + ' pictures, ' + IntToStr(CountPackets(Filename, mkAudio)) + ' sound packets');
  Check(Pictures = CountPackets(Fixture('remux.mp4'), mkVideo), AProtocol + ': pictures are missing');
  Check(Abs(CountPackets(Filename, mkAudio) - CountPackets(Fixture('remux.mp4'), mkAudio)) <= 3, AProtocol + ': sound is missing');
end;

procedure TestSRT;
var
  Network: TMediaNetworkSettings;
begin
  if NOT TMediaCapabilities.HasInputProtocol('srt') then
    Exit;
  Network:=TMediaNetworkSettings.Live;
  Network.Passphrase:='correct horse battery';
  TestWhole('srt', '', '.mp4', Network, Network.Passphrase);
end;

procedure TestRTMP;
begin
  TestWhole('rtmp', '/live/test', '.mkv', TMediaNetworkSettings.Live);
end;

procedure TestTCP;
begin
  TestWhole('tcp', '', '.ts', TMediaNetworkSettings.Live);
end;

procedure TestHTTP;
begin
  TestWhole('http', '/feed', '.mkv', TMediaNetworkSettings.Live);
end;

procedure TestLateJoin(const AProtocol: String);
var
  Sender: TSender;
  Address, Filename: String;
  Last: Double;
  Pictures: Integer;
begin
  Address:=NextAddress(AProtocol);
  Filename:=Directory.FileName('late-' + AProtocol + '.mp4');
  Sender:=TSender.Create(Address, 2, 0, TMediaNetworkSettings.Live);
  try
    // Between two keyframes.
    Sleep(1500);
    TMediaRemux.CopyURL(Address, Filename, Remux(False));
  finally
    Sender.Free;
  end;
  Pictures:=DecodePictures(Filename, Last);
  Report('Joined ' + AProtocol + ' late: ' + IntToStr(Pictures) + ' pictures up to ' + FloatToStrF(Last, ffFixed, 8, 2) + ' s');
  Check((Last > 4) AND (Last < 7) AND (Abs(Last * 25 - Pictures) < 4), AProtocol + ': wrong length after joining late');
end;

procedure TestLateUDP;
begin
  TestLateJoin('udp');
end;

procedure TestLateRTP;
begin
  TestLateJoin('rtp');
end;

procedure TestStop;
var
  Sender: TSender;
  Canceller: TCanceller;
  Settings: TMediaRemuxSettings;
  Source: TMediaInputSettings;
  Network: TMediaReceiveSettings;
  Address: String;
  Last: Double;
begin
  Address:=NextAddress('udp');
  Settings:=Remux(False);
  Sender:=TSender.Create(Address, 3, 0, TMediaNetworkSettings.Live);
  Canceller:=TCanceller.Create(3500);
  try
    Source:=Settings.Input;
    Network:=Source.Network;
    Network.StopToken:=Canceller.FSource.Token;
    Source.Network:=Network;
    Settings.Input:=Source;
    TMediaRemux.CopyURL(Address, Directory.FileName('stopped.mp4'), Settings);
  finally
    Canceller.Free;
    Sender.Free;
  end;
  DecodePictures(Directory.FileName('stopped.mp4'), Last);
  Check((Last > 1) AND (Last < 4), 'Stopping did not end the recording in time: ' + FloatToStr(Last));

  // A limited duration ends by itself.
  Address:=NextAddress('udp');
  Sender:=TSender.Create(Address, 3, 0, TMediaNetworkSettings.Live);
  try
    Settings:=Remux(False);
    Settings.Duration:=TMediaTime.FromSeconds(2);
    TMediaRemux.CopyURL(Address, Directory.FileName('limited.mp4'), Settings);
  finally
    Sender.Free;
  end;
  DecodePictures(Directory.FileName('limited.mp4'), Last);
  Check(Abs(Last - 2) < 0.2, 'The duration was not kept: ' + FloatToStr(Last));
end;

procedure TestLoss;
var
  Sender: TLossySender;
  Settings: TMediaAVConvertSettings;
  Events: TMediaEvents;
  Messages: TMessages;
  Address, Encoder: String;
  Last: Double;
  Pictures: Integer;
  Output: TMediaWriterSettings;
begin
  TMediaRemux.CopyFile(Fixture('remux.mp4'), Directory.FileName('lossy.ts'), TMediaRemuxSettings.Default);
  Address:=NextAddress('udp');
  Settings:=TMediaAVConvertSettings.H264AACMP4;
  Settings.Input:=Input(False);
  Encoder:='libx264';
  if NOT TMediaCapabilities.HasEncoder(Encoder) then
    Exit;
  Output:=Settings.Output;
  Output.TimeoutMilliseconds:=10000;
  Settings.Output:=Output;
  Messages:=TMessages.Create;
  Events:=TMediaEvents.Create;
  Sender:=TLossySender.Create(Address, Directory.FileName('lossy.ts'), 4000);
  try
    Events.OnMessage:=Messages.Add;
    Events.NativeMessages:=False;
    TMediaConvert.MediaURL(Address, Directory.FileName('lossy.mp4'), Settings, nil, nil, Events);
    Report('With loss: ' + StringReplace(Trim(Messages.FText), #10, ' | ', [rfReplaceAll]));
    Check(Pos(Address, Messages.FText) = 0, 'Messages must not contain the address');
  finally
    Sender.Free;
    Events.Free;
    Messages.Free;
  end;
  Pictures:=DecodePictures(Directory.FileName('lossy.mp4'), Last);
  Report('With loss: ' + IntToStr(Pictures) + ' pictures up to ' + FloatToStrF(Last, ffFixed, 8, 2) + ' s');
  Check((Pictures > 20) AND (Last > 2), 'Too little survived the loss');
end;

procedure TestRelay;
var
  Sender: TSender;
  Recorder: TRecorder;
  Relay: TMediaRemuxSettings;
  Targets: IMediaDestinations;
  Address, Second: String;
  Last: Double;
  Started: UInt64;
begin
  Address:=NextAddress('udp');
  Second:=NextAddress('udp');
  Recorder:=TRecorder.Create(Second, Directory.FileName('far.mkv'));
  Sender:=TSender.Create(Address, 2, 300, TMediaNetworkSettings.Live);
  try
    Targets:=TMediaDestinations.Create([TMediaDestination.ToAddress(Second), TMediaDestination.ToFile(Directory.FileName('relay.mkv')),
      TMediaDestination.ToFile(Directory.FileName('relay.mp4'))]);
    Relay:=TMediaLive.RelaySettings;
    Relay.Input:=Input(False);
    Started:=MediaClock;
    TMediaLive.Relay(Address, Targets, Relay);
    Report('Relay: ' + IntToStr(MediaClock - Started) + ' ms');
    Recorder.WaitFor;
    Check(Recorder.FError = '', 'Behind the relay: ' + Recorder.FError);
  finally
    Recorder.Free;
    Sender.Free;
  end;
  Check(DecodePictures(Directory.FileName('far.mkv'), Last) >= 170, 'Pictures are missing behind the relay');
  Check(DecodePictures(Directory.FileName('relay.mkv'), Last) >= 195, 'The relay lost pictures');
  Check(DecodePictures(Directory.FileName('relay.mp4'), Last) >= 195, 'The relay lost pictures of the second recording');
end;

procedure TestReaders;
var
  Sender: TSender;
  Reader: IMediaReader;
  Packets: IMediaPacketReader;
  Settings: TMediaReaderSettings;
  Sample: IMediaSample;
  Packet: IMediaPacket;
  Info: TMediaInfo;
  Address: String;
  Pictures, Sounds: Integer;
  Started: UInt64;
begin
  Address:=NextAddress('udp');
  Sender:=TSender.Create(Address, 4, 0, TMediaNetworkSettings.Live);
  try
    Started:=MediaClock;
    Info:=TMediaProbe.ProbeURL(Address, Input(False));
    Check((Info.FormatName = 'mpegts') AND NOT Info.Seekable AND (Info.Streams[TMediaProbe.SelectStream(Info, mkVideo)].Width > 0), 'Wrong description');
    Report('Probed after ' + IntToStr(MediaClock - Started) + ' ms');
    Settings:=TMediaReaderSettings.Default;
    Settings.Input:=Input(False);
    Reader:=TMediaReader.OpenURL(Address, Settings);
    Report('Opened after ' + IntToStr(MediaClock - Started) + ' ms');
    try
      Reader.Seek(TMediaTime.FromSeconds(1));
      raise Exception.Create('Live sources cannot be searched');
    except
      on E: EFFmpegMediaError do
        Check(E.Category = mecUnsupported, E.Message);
    end;
    Pictures:=0;
    Sounds:=0;
    while (Pictures < 25) AND (Reader.ReadSample(Sample) = mrsSample) do
    begin
      if Pictures + Sounds = 0 then
        Check(Sample.Timestamp.Seconds < 0.2, 'Live time must begin at zero');
      if Sample.Kind = mkVideo then
        Inc(Pictures)
      else
        Inc(Sounds);
    end;
    // Longer than the silence that ends the input.
    Sleep(2000);
    while (Pictures < 100) AND (Reader.ReadSample(Sample) = mrsSample) do
      if Sample.Kind = mkVideo then
        Inc(Pictures);
    Reader.Close;
    Check((Pictures = 100) AND (Sounds > 10), 'Reading must go on after a pause of the application');
    Packets:=TMediaPacketReader.OpenURL(Address, Input(False));
    Check(Packets.ReadPacket(Packet) = mrsSample, 'No packets');
    while (Packet.Format.Kind <> mkVideo) AND (Packets.ReadPacket(Packet) = mrsSample) do;
    Check(Packet.Keyframe, 'The first picture must be a keyframe');
    while Packets.ReadPacket(Packet) = mrsSample do;
  finally
    Sender.Free;
  end;
end;

procedure TestRTSP;
var
  Settings: TMediaInputSettings;
  Network: TMediaReceiveSettings;
  Packets: IMediaPacketReader;
  Packet: IMediaPacket;
  Sender: TRTSPSender;
  Address: String;
  Last: Double;
  Pictures: Integer;
begin
  Address:=NextAddress('rtsp') + '/camera';
  Sender:=TRTSPSender.Create(Address);
  try
    TMediaRemux.CopyURL(Address, Directory.FileName('camera.mp4'), Remux(True));
    Sender.WaitFor;
    Report('RTSP sender: ' + IntToStr(Sender.FCode));
  finally
    Sender.Free;
  end;
  Pictures:=DecodePictures(Directory.FileName('camera.mp4'), Last);
  Report('RTSP: ' + IntToStr(Pictures) + ' pictures up to ' + FloatToStrF(Last, ffFixed, 8, 2) + ' s');
  // The first picture carries no time yet, so everything starts at the second keyframe.
  Check(Pictures >= 75, 'RTSP: pictures are missing');

  // A packet reader can use that first keyframe without assigning a time.
  Settings:=Input(True, 600);
  Network:=Settings.Network;
  Check(NOT Network.KeepAllPackets, 'Live startup changed by default');
  Network.KeepAllPackets:=True;
  Settings.Network:=Network;
  Address:=NextAddress('rtsp') + '/original';
  // Keep the connection open until the reader ends on silence. A parser
  // can release its final complete picture on that interrupted read.
  Sender:=TRTSPSender.Create(Address, True);
  try
    Packets:=TMediaPacketReader.OpenURL(Address, Settings);
    Check((Packets.ReadPacket(Packet) = mrsSample) AND Packet.Keyframe, 'Missing leading RTSP keyframe');
    Check(NOT Packet.PresentationTicks.Known, 'The leading keyframe acquired a timestamp');
    Pictures:=1;
    while Packets.ReadPacket(Packet) = mrsSample do
      Inc(Pictures);
    Packets.Close;
    Sender.WaitFor;
    Check(Pictures = 100, 'Missing RTSP packets before the second keyframe');
    Report('RTSP: all 100 packets including the untimed keyframe');
  finally
    Sender.Free;
  end;
end;

procedure TestFailures;
var
  Settings: TMediaRemuxSettings;
  Source: TMediaInputSettings;
  Text: String;

  procedure Fail(const AAddress: String; ACategory: TMediaErrorCategory; const APart: String; const AToken: IMediaCancellationToken = nil);
  begin
    Text:='';
    try
      TMediaRemux.CopyURL(AAddress, Directory.FileName('failure.mkv'), Settings, nil, AToken);
    except
      on E: EFFmpegMediaError do
      begin
        Text:=E.Message;
        Check(E.Category = ACategory, AAddress + ': wrong category, ' + E.Message);
      end;
    end;
    Check((Text <> '') AND ((APart = '') OR (Pos(APart, Text) > 0)) AND (Pos('127.0.0.1', Text) = 0), AAddress + ': wrong error ' + Text);
    Check(NOT FileExists(Directory.FileName('failure.mkv')), AAddress + ': left a file');
    Report(Text);
  end;

  procedure Stop(AOperation: Boolean);
  var
    Canceller: TCanceller;
    Network: TMediaReceiveSettings;
    Token: IMediaCancellationToken;
    Started: UInt64;
  begin
    Canceller:=TCanceller.Create(400);
    try
      Settings:=Remux(False);
      Token:=nil;
      if AOperation then
        Token:=Canceller.FSource.Token
      else
      begin
        Source:=Settings.Input;
        Network:=Source.Network;
        Network.StopToken:=Canceller.FSource.Token;
        Source.Network:=Network;
        Settings.Input:=Source;
      end;
      Started:=MediaClock;
      Fail(NextAddress('udp'), mecCancelled, '', Token);
      Check(MediaClock - Started < 1500, 'Stopping took too long');
    finally
      Canceller.Free;
    end;
  end;

begin
  Settings:=Remux(True);
  Fail(NextAddress('udp'), mecInvalidSettings, 'Listen');
  Fail('ftp://127.0.0.1/x', mecUnsupported, 'addresses');
  Settings:=Remux(False, 'correct horse battery');
  Fail(NextAddress('tcp'), mecInvalidSettings, 'Passphrase');
  Settings:=Remux(False);
  Fail(NextAddress('tcp'), mecInputOutput, 'sender');
  Source:=Settings.Input;
  Source.TimeoutMilliseconds:=1600;
  Settings.Input:=Source;
  Fail(NextAddress('udp'), mecTimedOut, '');
  Stop(True);
  Stop(False);
end;

procedure TestLiveTracks;
var
  Settings: TMediaAVConvertSettings;
begin
  Settings:=TMediaAVConvertSettings.H264AACMP4;
  Settings.AudioTracks:=TMediaTrackSelection.All;
  try
    TMediaConvert.MediaURL(NextAddress('udp'), Directory.FileName('tracks.mkv'), Settings);
    raise Exception.Create('Further tracks of a live source must be refused');
  except
    on E: EFFmpegMediaError do
    begin
      Check(E.Category = mecUnsupported, E.Message);
      Report(E.Message);
    end;
  end;
end;

procedure RunTogether;
const
  TESTS: Array[0..12] of TTestProcedure = (TestSRT, TestRTMP, TestTCP, TestHTTP, TestLateUDP, TestLateRTP, TestStop, TestLoss,
    TestRelay, TestReaders, TestRTSP, TestFailures, TestLiveTracks);
var
  Threads: Array[0..12] of TTestThread;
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

begin
  try
{$IFDEF FPC}
    InitCriticalSection(Lock);
{$ELSE}
    InitializeCriticalSection(Lock);
{$ENDIF}
    Randomize;
    Port:=21000 + Random(20000);
    Directory:=TMediaTestDirectory.Create;
    try
      RunTogether;
    finally
      Directory.Free;
    end;
    WriteLn('PASS: receiving over UDP, RTP, TCP, HTTP, SRT, RTMP and RTSP, joining late, loss, stopping, relaying, errors and cancellation');
  except
    on E: Exception do
    begin
      WriteLn(E.ClassName, ': ', E.Message);
      Halt(1);
    end;
  end;
end.
