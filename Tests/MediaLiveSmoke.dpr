program MediaLiveSmoke;

{$APPTYPE CONSOLE}

// Sends to receivers in this process, on 127.0.0.1 only.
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
  libavutil,
  libavutil_dict,
  libavformat_avio,
  TFFmpeg.Utils,
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Events,
  TFFmpeg.Media.Capabilities,
  TFFmpeg.Media.Convert,
  TFFmpeg.Media.Join,
  TFFmpeg.Media.Live,
  TFFmpeg.Media.Multiplexer,
  TFFmpeg.Media.Network,
  TFFmpeg.Media.Packets,
  TFFmpeg.Media.Reader,
  TFFmpeg.Media.Remux,
  TFFmpeg.Media.Writer,
  TFFmpeg.Media.Internal.Events,
  MediaTestSupport;

const
  // Longer than sending may wait for further destinations at the start.
  QUIET_MILLISECONDS = 3000;
  RECEIVE_TIMEOUT = 20000;

type
  TReceiver = class(TThread)
  private
    FURL: String;
    FListen: Boolean;
    FData: TMemoryStream;
    FOpened: UInt64;
    FLast: UInt64;
    FFirst: UInt64;
    FLimit: Integer;
    FAgain: Boolean;
    FCrawl: Boolean;
    FError: String;
    procedure Receive;
  protected
    procedure Execute; override;
  public
    constructor Create(const AURL: String; AListen: Boolean; ALimit: Integer = 0; AAgain: Boolean = False; ACrawl: Boolean = False);
    destructor Destroy; override;
    function Expired: Boolean;
    // Waits for the end and returns the received bytes.
    procedure Complete(const AFilename: String);
    function Milliseconds: Int64;
  end;

  TMessages = class
  private
    FText: String;
  public
    procedure Add(const AMessage: TMediaMessage);
  end;

  TTestProcedure = procedure;

  // Most tests only wait for playback, so they run side by side.
  TTestThread = class(TThread)
  private
    FTest: TTestProcedure;
    FError: String;
  protected
    procedure Execute; override;
  public
    constructor Create(ATest: TTestProcedure);
  end;

  TCanceller = class(TThread)
  private
    FSource: IMediaCancellationSource;
  protected
    procedure Execute; override;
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

function InterruptReceiver(AOpaque: Pointer): Integer; cdecl;
begin
  Result:=Ord(TReceiver(AOpaque).Expired);
end;

constructor TReceiver.Create(const AURL: String; AListen: Boolean; ALimit: Integer; AAgain, ACrawl: Boolean);
begin
  FURL:=AURL;
  FListen:=AListen;
  FLimit:=ALimit;
  FAgain:=AAgain;
  FCrawl:=ACrawl;
  FData:=TMemoryStream.Create;
  FOpened:=MediaClock;
  inherited Create(False);
end;

destructor TReceiver.Destroy;
begin
  Terminate;
  // Free Pascal cannot wait twice on Linux.
  if NOT Finished then
    WaitFor;
  FData.Free;
  inherited Destroy;
end;

function TReceiver.Expired: Boolean;
begin
  Result:=Terminated OR (MediaClock - FOpened > RECEIVE_TIMEOUT) OR ((FLast <> 0) AND (MediaClock - FLast > QUIET_MILLISECONDS));
end;

procedure TReceiver.Execute;
begin
  Receive;
  if NOT FAgain OR (FError <> '') then
    Exit;
  // Hung up at the limit; be away for a while, then take what comes.
  Sleep(1200);
  FData.Clear;
  FLimit:=0;
  FFirst:=0;
  FLast:=0;
  Receive;
end;

procedure TReceiver.Receive;
var
  Options: PAVDictionary;
  Context: PAVIOContext;
  Callback: TAVIOInterruptCB;
  Buffer: Array[0..65535] of Byte;
  Name: UTF8String;
  Count: Integer;
begin
  Callback.callback:=InterruptReceiver;
  Callback.opaque:=Self;
  Name:=StringToUTF8String(FURL);
  Context:=nil;
  repeat
    Options:=nil;
    if FListen then
      if Pos('srt', FURL) = 1 then
        av_dict_set(@Options, 'mode', 'listener', 0)
      else
        av_dict_set(@Options, 'listen', '1', 0);
    if FCrawl then
      av_dict_set(@Options, 'recv_buffer_size', '16384', 0);
    Count:=avio_open2(@Context, PAnsiChar(Name), AVIO_FLAG_READ, @Callback, @Options);
    av_dict_free(@Options);
    // As a caller, wait until the sender listens.
    if (Count < 0) AND NOT FListen then
      Sleep(100);
  until (Count >= 0) OR FListen OR Expired;
  if Count < 0 then
  begin
    FError:=FFmpegErrorText(Count);
    Exit;
  end;
  try
    repeat
      Count:=avio_read_partial(Context, @Buffer[0], SizeOf(Buffer));
      if Count > 0 then
      begin
        FLast:=MediaClock;
        if FFirst = 0 then
          FFirst:=FLast;
        FData.WriteBuffer(Buffer, Count);
        // Never stops, so that no timeout notices it.
        if FCrawl then
          Sleep(100);
      end;
    until (Count <= 0) OR ((FLimit > 0) AND (FData.Size >= FLimit));
  finally
    avio_closep(@Context);
  end;
end;

procedure TReceiver.Complete(const AFilename: String);
begin
  WaitFor;
  Check(FError = '', 'Receiver: ' + FError);
  FData.SaveToFile(AFilename);
end;

function TReceiver.Milliseconds: Int64;
begin
  Result:=Int64(FLast - FFirst);
end;

procedure TMessages.Add(const AMessage: TMediaMessage);
begin
  FText:=FText + AMessage.Text + #10;
end;

constructor TTestThread.Create(ATest: TTestProcedure);
begin
  FTest:=ATest;
  inherited Create(False);
end;

procedure TTestThread.Execute;
begin
  try
    FTest;
  except
    on E: Exception do
      FError:=E.ClassName + ': ' + E.Message;
  end;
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

procedure TCanceller.Execute;
begin
  Sleep(1200);
  FSource.Cancel;
end;

function NextAddress(const AProtocol: String): String;
begin
  EnterCriticalSection(Lock);
  try
    // RTP takes the next port as well.
    Inc(Port, 3);
    Result:=AProtocol + '://127.0.0.1:' + IntToStr(Port);
  finally
    LeaveCriticalSection(Lock);
  end;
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

procedure CompareWithSource(const AFilename, AWhat: String);
begin
  Check(CountPackets(AFilename, mkVideo) = CountPackets(Fixture('remux.mp4'), mkVideo), AWhat + ': pictures are missing');
  Check(Abs(CountPackets(AFilename, mkAudio) - CountPackets(Fixture('remux.mp4'), mkAudio)) <= 1, AWhat + ': sound is missing');
end;

function WithNetwork(const ANetwork: TMediaNetworkSettings): TMediaJoinSettings;
var
  Convert: TMediaAVConvertSettings;
  Output: TMediaWriterSettings;
begin
  Result:=TMediaLive.DefaultSettings;
  Convert:=Result.Convert;
  Output:=Convert.Output;
  Output.Network:=ANetwork;
  Convert.Output:=Output;
  Result.Convert:=Convert;
end;

// Copies the four-second file and checks that all of it arrives in about its time.
procedure TestCopy(const AProtocol, APath: String; const ANetwork: TMediaNetworkSettings; const AReceiverQuery: String = '');
var
  Receiver: TReceiver;
  Sent: TMediaJoinResult;
  Address, Filename: String;
  Started, Elapsed: UInt64;
begin
  Address:=NextAddress(AProtocol) + APath;
  Filename:=Directory.FileName('received-' + AProtocol + StringReplace(Copy(Address, Length(AProtocol) + 14, 5), '/', '', []) + '.bin');
  Receiver:=TReceiver.Create(Address + AReceiverQuery, NOT ANetwork.Listen AND (AProtocol <> 'udp'));
  try
    if NOT ANetwork.Listen then
      Sleep(400);
    Started:=MediaClock;
    Sent:=TMediaLive.SendFile(Fixture('remux.mp4'), Address, WithNetwork(ANetwork));
    Elapsed:=MediaClock - Started;
    Check(Sent.Copied, AProtocol + ': should have been copied, ' + Sent.Reason);
    Receiver.Complete(Filename);
    CompareWithSource(Filename, AProtocol);
    Report(AProtocol + ': sent in ' + IntToStr(Elapsed) + ' ms, received over ' + IntToStr(Receiver.Milliseconds) + ' ms');
    if ANetwork.Realtime then
      Check((Elapsed >= 3500) AND (Elapsed < 7000) AND (Receiver.Milliseconds > 2800), AProtocol + ': not sent in real time')
    else
      Check(Elapsed < 2500, AProtocol + ': waited although not asked to');
  finally
    Receiver.Free;
  end;
end;

// RTP packets carry their own headers, so only their kind is checked here.
procedure TestRTP;
var
  Receiver: TReceiver;
  Bytes: TBytes;
  Address: String;
begin
  Address:=NextAddress('rtp');
  Receiver:=TReceiver.Create(StringReplace(Address, 'rtp', 'udp', []), False);
  try
    Sleep(400);
    TMediaLive.SendFile(Fixture('remux.mp4'), Address);
    Receiver.WaitFor;
    Check(Receiver.FError = '', 'RTP receiver: ' + Receiver.FError);
    Check(Receiver.FData.Size > 20000, 'RTP: data is missing');
    SetLength(Bytes, 13);
    Receiver.FData.Position:=0;
    Receiver.FData.ReadBuffer(Bytes[0], 13);
    Check((Bytes[0] = $80) AND ((Bytes[1] AND $7F) = 33) AND (Bytes[12] = $47), 'RTP must carry MPEG-TS');
    Report('rtp: ' + IntToStr(Receiver.FData.Size) + ' bytes over ' + IntToStr(Receiver.Milliseconds) + ' ms');
  finally
    Receiver.Free;
  end;
end;

procedure Send(const AURL: String; const ASettings: TMediaJoinSettings; ACategory: TMediaErrorCategory; const AWhat: String;
  const AToken: IMediaCancellationToken = nil; AEvents: TMediaEvents = nil);
var
  Failed: Boolean;
begin
  Failed:=False;
  try
    TMediaLive.SendFile(Fixture('remux.mp4'), AURL, ASettings, nil, AToken, AEvents);
  except
    on E: EFFmpegMediaError do
    begin
      Failed:=True;
      WriteLn(AWhat, ': ', E.Message);
      Check(E.Category = ACategory, AWhat + ': wrong category, ' + E.Message);
      Check(Pos('secret', E.Message) = 0, AWhat + ': the message reveals the key');
    end;
  end;
  Check(Failed, AWhat + ': no error');
end;

procedure TestUDP;
begin
  TestCopy('udp', '', TMediaNetworkSettings.Live, '?fifo_size=100000');
end;

procedure TestRTMP;
begin
  TestCopy('rtmp', '/live/secret-key', TMediaNetworkSettings.Live);
end;

procedure TestFast;
var
  Network: TMediaNetworkSettings;
begin
  Network:=TMediaNetworkSettings.Live;
  Network.Realtime:=False;
  TestCopy('tcp', '', Network);
  TestCopy('http', '/live', Network);
  Network.Listen:=True;
  TestCopy('tcp', '', Network);
end;

procedure TestEncryptedSRT;
var
  Network: TMediaNetworkSettings;
begin
  Network:=TMediaNetworkSettings.Live;
  if NOT TMediaCapabilities.HasOutputProtocol('srt') then
  begin
    Report('SRT skipped: this runtime does not have it');
    Send(NextAddress('srt'), TMediaLive.DefaultSettings, mecUnsupported, 'Missing protocol');
    Exit;
  end;
  Network.LatencyMilliseconds:=200;
  Network.Passphrase:='correct horse battery';
  TestCopy('srt', '', Network, '?passphrase=correct%20horse%20battery');
end;

procedure TestListeningSRT;
var
  Network: TMediaNetworkSettings;
begin
  Network:=TMediaNetworkSettings.Live;
  if NOT TMediaCapabilities.HasOutputProtocol('srt') then
    Exit;
  Network.Listen:=True;
  TestCopy('srt', '', Network);
end;

// Two files, the second of another format, so that both are encoded.
procedure TestEncoded;
var
  Receiver: TReceiver;
  Settings: TMediaJoinSettings;
  Sent: TMediaJoinResult;
  Info: TMediaInfo;
  Address, Filename: String;
begin
  if NOT TMediaCapabilities.HasEncoder('libx264') then
  begin
    Report('Encoding skipped: this runtime has no libx264');
    Exit;
  end;
  Address:=NextAddress('rtmp') + '/live/key';
  Filename:=Directory.FileName('encoded.flv');
  Settings:=TMediaLive.DefaultSettings;
  Receiver:=TReceiver.Create(Address, True);
  try
    Sleep(400);
    Sent:=TMediaLive.SendParts([TMediaJoinPart.Create(Fixture('remux.mp4'), TMediaTime.Unknown, TMediaTime.FromSeconds(1)),
      TMediaJoinPart.Create(Fixture('film.mkv'), TMediaTime.Unknown, TMediaTime.FromSeconds(2))], Address, Settings);
    Check(NOT Sent.Copied, 'Different files cannot be copied');
    Receiver.Complete(Filename);
    Info:=TMediaProbe.ProbeFile(Filename, TMediaInputSettings.Default);
    Check(Info.FormatName = 'flv', 'RTMP needs FLV, not ' + Info.FormatName);
    Check(Length(Info.Streams) = 2, 'Pictures and sound expected');
    Report('encoded: ' + IntToStr(CountPackets(Filename, mkVideo)) + ' pictures, received over ' + IntToStr(Receiver.Milliseconds) + ' ms');
    Check((CountPackets(Filename, mkVideo) >= 73) AND (CountPackets(Filename, mkVideo) <= 77), 'Three seconds at 25 pictures expected');
  finally
    Receiver.Free;
  end;
end;

procedure TestMultiplexer;
var
  Receiver: TReceiver;
  Settings: TMediaMultiplexerSettings;
  Mux: IMediaMultiplexer;
  Reader: IMediaPacketReader;
  Packet: IMediaPacket;
  Tracks: Array of IMediaTrack;
  Address, Filename: String;
  Started: UInt64;
  I: Integer;
begin
  Address:=NextAddress('udp');
  Filename:=Directory.FileName('multiplexed.ts');
  Settings:=TMediaMultiplexerSettings.Create(mcfMPEGTS);
  Settings.Network:=TMediaNetworkSettings.Live;
  Receiver:=TReceiver.Create(Address, False);
  try
    Sleep(400);
    Mux:=TMediaMultiplexer.CreateURL(Address, Settings);
    Reader:=TMediaPacketReader.OpenFile(Fixture('remux.mp4'));
    SetLength(Tracks, Length(Reader.Info.Streams));
    for I:=0 to Length(Tracks) - 1 do
      Tracks[I]:=Mux.AddTrack(Reader.Formats[Reader.Info.Streams[I].Index]);
    Started:=MediaClock;
    while Reader.ReadPacket(Packet) = mrsSample do
      for I:=0 to Length(Tracks) - 1 do
        if Tracks[I].Format = Packet.Format then
          Tracks[I].SubmitPacket(Packet);
    Mux.Finish;
    Check(MediaClock - Started > 3500, 'Multiplexer did not pace');
    Receiver.Complete(Filename);
    CompareWithSource(Filename, 'multiplexer');
  finally
    Receiver.Free;
  end;
end;

procedure TestRemux;
var
  Receiver: TReceiver;
  Settings: TMediaRemuxSettings;
  Network: TMediaNetworkSettings;
  Address, Filename: String;
begin
  Address:=NextAddress('tcp');
  Filename:=Directory.FileName('remuxed.ts');
  Network:=TMediaNetworkSettings.Live;
  Network.Realtime:=False;
  Settings:=TMediaRemuxSettings.Default;
  Settings.Network:=Network;
  Receiver:=TReceiver.Create(Address, True);
  try
    Sleep(400);
    Check(TMediaRemux.CopyFile(Fixture('remux.mp4'), Address, Settings).MuxerName = 'mpegts', 'TCP uses MPEG-TS');
    Receiver.Complete(Filename);
    CompareWithSource(Filename, 'remux');
  finally
    Receiver.Free;
  end;
end;

procedure TestFailures;
var
  Receiver: TReceiver;
  Canceller: TCanceller;
  Messages: TMessages;
  Events: TMediaEvents;
  Source: IMediaCancellationSource;
  Network: TMediaNetworkSettings;
  Address: String;
  Started: UInt64;
begin
  // The receiver hangs up early.
  Network:=TMediaNetworkSettings.Live;
  Network.ReconnectMilliseconds:=0;
  Address:=NextAddress('tcp');
  Receiver:=TReceiver.Create(Address, True, 20000);
  try
    Sleep(400);
    Started:=MediaClock;
    Send(Address, WithNetwork(Network), mecInputOutput, 'Hang-up');
    Check(MediaClock - Started < 3900, 'A lost connection was noticed only at the end');
  finally
    Receiver.Free;
  end;

  // It never comes back.
  Address:=NextAddress('tcp');
  Network.ReconnectMilliseconds:=500;
  Network.Realtime:=False;
  Receiver:=TReceiver.Create(Address, True, 20000);
  try
    Sleep(400);
    Send(Address, WithNetwork(Network), mecInputOutput, 'Given up');
  finally
    Receiver.Free;
  end;

  Messages:=TMessages.Create;
  Events:=TMediaEvents.Create;
  try
    Events.OnMessage:=Messages.Add;
    Events.MinimumLevel:=mmlDebug;
    Send(NextAddress('rtmp') + '/live/secret-key', TMediaLive.DefaultSettings, mecInputOutput, 'Nobody there', nil, Events);
    Check(Pos('secret', Messages.FText) = 0, 'Messages reveal the key: ' + Messages.FText);
  finally
    Events.Free;
    Messages.Free;
  end;

  Source:=TMediaCancellation.CreateSource;
  Canceller:=TCanceller.Create(True);
  try
    Canceller.FSource:=Source;
    Canceller.Start;
    Started:=MediaClock;
    Send(NextAddress('udp'), TMediaLive.DefaultSettings, mecCancelled, 'Cancel', Source.Token);
    Check(MediaClock - Started < 2000, 'Cancelling took too long');
  finally
    Canceller.Free;
  end;

  Send('ftp://127.0.0.1/x', TMediaLive.DefaultSettings, mecInvalidSettings, 'Protocol');
  Network:=TMediaNetworkSettings.Live;
  Network.Passphrase:='long enough';
  Send(NextAddress('udp'), WithNetwork(Network), mecInvalidSettings, 'Passphrase for UDP');
  Network.Passphrase:='short';
  Send(NextAddress('srt'), WithNetwork(Network), mecInvalidSettings, 'Short passphrase');
  Network:=TMediaNetworkSettings.Live;
  Network.Options:=[TMediaOption.Create(mosProtocol, 'no_such_option', '1')];
  Send(NextAddress('udp'), WithNetwork(Network), mecInputOutput, 'Unknown option');
  Network.Options:=[TMediaOption.Create(mosMuxer, 'ttl', '1')];
  Send(NextAddress('udp'), WithNetwork(Network), mecInvalidSettings, 'Wrong scope');
end;

// The receiver hangs up early and is back after 1.2 seconds.
procedure TestReconnect(const AProtocol, APath: String);
var
  Receiver: TReceiver;
  Reader: IMediaPacketReader;
  Packet: IMediaPacket;
  Address, Filename: String;
  Started, Elapsed: UInt64;
  Pictures: Integer;
begin
  Address:=NextAddress(AProtocol) + APath;
  Filename:=Directory.FileName('reconnected-' + AProtocol + '.bin');
  Receiver:=TReceiver.Create(Address, True, 15000, True);
  try
    Sleep(400);
    Started:=MediaClock;
    TMediaLive.SendFiles([Fixture('remux.mp4'), Fixture('remux.mp4')], Address, TMediaLive.DefaultSettings);
    Elapsed:=MediaClock - Started;
    Receiver.Complete(Filename);
    Report('reconnected ' + AProtocol + ': sent in ' + IntToStr(Elapsed) + ' ms, received over ' + IntToStr(Receiver.Milliseconds) + ' ms again');
    Check((Elapsed > 7500) AND (Elapsed < 11000), 'An outage must not shift the schedule');
    Check(Receiver.Milliseconds > 2500, 'Too little arrived after the outage');
    Reader:=TMediaPacketReader.OpenFile(Filename);
    Pictures:=0;
    while Reader.ReadPacket(Packet) = mrsSample do
      if Packet.Format.Kind = mkVideo then
      begin
        if Pictures = 0 then
        begin
          Check(Packet.Keyframe, 'Sending must continue with a keyframe');
          Check(Packet.PresentationTime.Seconds < 3, 'Time must start again');
        end;
        Inc(Pictures);
      end;
    Check((Pictures > 60) AND (Pictures < 180), 'Wrong number of pictures after the outage: ' + IntToStr(Pictures));
  finally
    Receiver.Free;
  end;
end;

procedure TestReconnectTCP;
begin
  TestReconnect('tcp', '');
end;

procedure TestReconnectRTMP;
begin
  TestReconnect('rtmp', '/live/key');
end;

procedure TestReconnectSRT;
begin
  if TMediaCapabilities.HasOutputProtocol('srt') then
    TestReconnect('srt', '');
end;

// Constant rate fills time with null packets, which must not make up for the time
// before the outage. Programs, names and PIDs must survive.
procedure TestReconnectConstant;
const
  RATE = 1000000;
var
  Receiver: TReceiver;
  Settings: TMediaMultiplexerSettings;
  Broadcast: TMediaBroadcastSettings;
  Mux: IMediaMultiplexer;
  Service: IMediaProgram;
  Reader: IMediaPacketReader;
  Packet: IMediaPacket;
  Track: IMediaTrack;
  Info: TMediaInfo;
  Address, Filename: String;
  Index: Integer;
  WasOffline: Boolean;
begin
  Address:=NextAddress('tcp');
  Filename:=Directory.FileName('constant.ts');
  Settings:=TMediaMultiplexerSettings.Create(mcfMPEGTS);
  Broadcast:=TMediaBroadcastSettings.DVB(77, 1234, 'Network');
  Broadcast.MuxRate:=RATE;
  Settings.Broadcast:=Broadcast;
  Settings.Network:=TMediaNetworkSettings.Live;
  Receiver:=TReceiver.Create(Address, True, 80000, True);
  try
    Sleep(400);
    Mux:=TMediaMultiplexer.CreateURL(Address, Settings);
    Service:=Mux.AddProgram(4711, 'Service');
    Reader:=TMediaPacketReader.OpenFile(Fixture('remux.mp4'));
    Index:=TMediaProbe.SelectStream(Reader.Info, mkVideo);
    Track:=Service.AddTrack(Reader.Formats[Index], 300);
    WasOffline:=False;
    while Reader.ReadPacket(Packet) = mrsSample do
      if Packet.StreamIndex = Index then
      begin
        Track.SubmitPacket(Packet);
        WasOffline:=WasOffline OR NOT Mux.Connected;
      end;
    Check(WasOffline AND Mux.Connected, 'The multiplexer must tell its connection');
    Mux.Finish;
    Receiver.Complete(Filename);
    Report('reconnected constant rate: ' + IntToStr(Receiver.FData.Size) + ' bytes over ' + IntToStr(Receiver.Milliseconds) + ' ms');
    Check(Receiver.FData.Size < (Receiver.Milliseconds + 1500) * RATE DIV 8000, 'Null packets made up for lost time');
    Info:=TMediaProbe.ProbeFile(Filename, TMediaInputSettings.Default);
    Check((Length(Info.Streams) = 1) AND (Info.Streams[0].Kind = mkVideo), 'The track must survive');
  finally
    Receiver.Free;
  end;
end;

// Without a schedule the sender waits and loses only what was under way.
procedure TestReconnectWaiting;
var
  Receiver: TReceiver;
  Network: TMediaNetworkSettings;
  Sources: TMediaStrings;
  Address, Filename: String;
  Started: UInt64;
  I: Integer;
begin
  Address:=NextAddress('tcp');
  Filename:=Directory.FileName('waited.ts');
  Network:=TMediaNetworkSettings.Live;
  Network.Realtime:=False;
  // More than the buffers of the connection hold.
  SetLength(Sources, 100);
  for I:=0 to High(Sources) do
    Sources[I]:=Fixture('remux.mp4');
  Receiver:=TReceiver.Create(Address, True, 15000, True);
  try
    Sleep(400);
    Started:=MediaClock;
    TMediaLive.SendFiles(Sources, Address, WithNetwork(Network));
    Report('reconnected without schedule: ' + IntToStr(MediaClock - Started) + ' ms');
    Check(MediaClock - Started > 900, 'The sender must wait for the receiver');
    Receiver.Complete(Filename);
    I:=CountPackets(Filename, mkVideo);
    Report('  pictures: ' + IntToStr(I) + ' of ' + IntToStr(100 * CountPackets(Fixture('remux.mp4'), mkVideo)));
    Check(I > 2000, 'Too much was lost');
  finally
    Receiver.Free;
  end;
end;

procedure CheckState(const ATargets: IMediaDestinations; AIndex: Integer; AState: TMediaDestinationState);
begin
  Check(ATargets.States[AIndex] = AState, 'Destination ' + IntToStr(AIndex + 1) + ' has state ' + IntToStr(Ord(ATargets.States[AIndex])) + ': ' +
    ATargets.ErrorTexts[AIndex]);
end;

// Four good destinations beside one that nobody answers and one nobody calls.
procedure TestDestinations;
var
  First, Second: TReceiver;
  Targets: IMediaDestinations;
  Network: TMediaNetworkSettings;
  FirstAddress, SecondAddress: String;
  Sent: TMediaJoinResult;
  Started: UInt64;
begin
  FirstAddress:=NextAddress('rtmp') + '/live/key';
  SecondAddress:=NextAddress('tcp');
  First:=TReceiver.Create(FirstAddress, True);
  Second:=TReceiver.Create(SecondAddress, True);
  try
    Sleep(400);
    Network:=TMediaNetworkSettings.Live;
    Network.Listen:=True;
    Targets:=TMediaDestinations.Create([TMediaDestination.ToAddress(FirstAddress), TMediaDestination.ToAddress(SecondAddress),
      TMediaDestination.ToFile(Directory.FileName('sent.mkv')), TMediaDestination.ToFile(Directory.FileName('sent.mp4')),
      TMediaDestination.ToAddress(NextAddress('tcp')), TMediaDestination.ToAddress(NextAddress('tcp'), Network)]);
    Started:=MediaClock;
    Sent:=TMediaLive.SendTo([TMediaJoinPart.Create(Fixture('remux.mp4'))], Targets, TMediaLive.DefaultSettings);
    Report('destinations: ' + IntToStr(MediaClock - Started) + ' ms');
    Check(Sent.Copied, 'Every container holds H.264 and AAC: ' + Sent.Reason);
    // The start waits two seconds for the silent address.
    Check((MediaClock - Started > 3500) AND (MediaClock - Started < 8000), 'Destinations disturb each other');
    CheckState(Targets, 0, mdsFinished);
    CheckState(Targets, 1, mdsFinished);
    CheckState(Targets, 2, mdsFinished);
    CheckState(Targets, 3, mdsFinished);
    CheckState(Targets, 4, mdsFailed);
    CheckState(Targets, 5, mdsFailed);
    First.Complete(Directory.FileName('first.flv'));
    Second.Complete(Directory.FileName('second.ts'));
    CompareWithSource(Directory.FileName('first.flv'), 'first destination');
    CompareWithSource(Directory.FileName('second.ts'), 'second destination');
    CompareWithSource(Directory.FileName('sent.mkv'), 'Matroska recording');
    CompareWithSource(Directory.FileName('sent.mp4'), 'MP4 recording');
  finally
    First.Free;
    Second.Free;
  end;
end;

// One receiver hangs up and returns; the recording must not notice.
procedure TestDestinationReconnect;
var
  Receiver: TReceiver;
  Targets: IMediaDestinations;
  Address: String;
begin
  Address:=NextAddress('tcp');
  Receiver:=TReceiver.Create(Address, True, 8000, True);
  try
    Sleep(400);
    Targets:=TMediaDestinations.Create([TMediaDestination.ToAddress(Address), TMediaDestination.ToFile(Directory.FileName('whole.ts'))]);
    TMediaLive.SendTo([TMediaJoinPart.Create(Fixture('remux.mp4')), TMediaJoinPart.Create(Fixture('remux.mp4'))], Targets,
      TMediaLive.DefaultSettings);
    CheckState(Targets, 0, mdsFinished);
    CheckState(Targets, 1, mdsFinished);
    Check(CountPackets(Directory.FileName('whole.ts'), mkVideo) = 2 * CountPackets(Fixture('remux.mp4'), mkVideo),
      'The outage of one destination damaged another');
    Receiver.Complete(Directory.FileName('half.ts'));
    Check(CountPackets(Directory.FileName('half.ts'), mkVideo) > 10, 'The receiver must get the rest');
  finally
    Receiver.Free;
  end;
end;

// Own tracks to files only, as fast as possible.
procedure TestMultiplexerDestinations;
var
  Settings: TMediaMultiplexerSettings;
  Network: TMediaNetworkSettings;
  Mux: IMediaMultiplexer;
  Reader: IMediaPacketReader;
  Packet: IMediaPacket;
  Tracks: Array of IMediaTrack;
  Started: UInt64;
  I: Integer;
begin
  Network:=TMediaNetworkSettings.Live;
  Network.Realtime:=False;
  Network.Destinations:=TMediaDestinations.Create([TMediaDestination.ToFile(Directory.FileName('muxed.ts')),
    TMediaDestination.ToFile(Directory.FileName('muxed.mov'))]);
  Settings:=TMediaMultiplexerSettings.Create(mcfMPEGTS);
  Settings.Network:=Network;
  Mux:=TMediaMultiplexer.CreateURL('', Settings);
  Reader:=TMediaPacketReader.OpenFile(Fixture('remux.mp4'));
  SetLength(Tracks, Length(Reader.Info.Streams));
  for I:=0 to Length(Tracks) - 1 do
    Tracks[I]:=Mux.AddTrack(Reader.Formats[Reader.Info.Streams[I].Index]);
  Started:=MediaClock;
  while Reader.ReadPacket(Packet) = mrsSample do
    for I:=0 to Length(Tracks) - 1 do
      if Tracks[I].Format = Packet.Format then
        Tracks[I].SubmitPacket(Packet);
  Mux.Finish;
  Check(MediaClock - Started < 2500, 'Files alone must not wait');
  CompareWithSource(Directory.FileName('muxed.ts'), 'multiplexed MPEG-TS');
  CompareWithSource(Directory.FileName('muxed.mov'), 'multiplexed MOV');
end;

procedure TestDestinationFailures;
var
  Receiver: TReceiver;
  Canceller: TCanceller;
  Targets: IMediaDestinations;
  Source: IMediaCancellationSource;
  Parts: TMediaJoinParts;
  Address, Text: String;

  procedure SendAll(ACategory: TMediaErrorCategory; const AWhat: String; const AToken: IMediaCancellationToken = nil);
  begin
    Text:='';
    try
      TMediaLive.SendTo(Parts, Targets, TMediaLive.DefaultSettings, nil, AToken);
    except
      on E: EFFmpegMediaError do
      begin
        Text:=E.Message;
        Check(E.Category = ACategory, AWhat + ': wrong category, ' + E.Message);
      end;
    end;
    Check(Text <> '', AWhat + ': no error');
    Report(AWhat + ': ' + Text);
  end;

begin
  SetLength(Parts, 1);
  Parts[0]:=TMediaJoinPart.Create(Fixture('remux.mp4'));

  // A cancelled playout keeps its recording.
  Address:=NextAddress('udp');
  Receiver:=TReceiver.Create(Address, False);
  Source:=TMediaCancellation.CreateSource;
  Canceller:=TCanceller.Create(True);
  try
    Targets:=TMediaDestinations.Create([TMediaDestination.ToAddress(Address), TMediaDestination.ToFile(Directory.FileName('stopped.mp4'))]);
    Canceller.FSource:=Source;
    Canceller.Start;
    SendAll(mecCancelled, 'Cancelled destinations', Source.Token);
    CheckState(Targets, 1, mdsFinished);
    Check(CountPackets(Directory.FileName('stopped.mp4'), mkVideo) > 15, 'The recording must be kept');
  finally
    Canceller.Free;
    Receiver.Free;
  end;

  // The file exists now and must stay as it is.
  SendAll(mecInputOutput, 'Existing file');
  Check(CountPackets(Directory.FileName('stopped.mp4'), mkVideo) > 15, 'The existing file was damaged');

  Targets:=TMediaDestinations.Create([TMediaDestination.ToAddress(NextAddress('tcp')), TMediaDestination.ToFile(Directory.FileName('never.mkv'))]);
  SendAll(mecInputOutput, 'Nobody answers');
  Check(NOT FileExists(Directory.FileName('never.mkv')), 'Nothing was sent, so nothing must be recorded');

  Targets:=TMediaDestinations.Create([TMediaDestination.ToFile(Directory.FileName('right.mp4')), TMediaDestination.ToFile(Directory.FileName('wrong.webm'))]);
  SendAll(mecUnsupported, 'Unsuitable container');
end;

// A receiver that takes next to nothing must not hold up the end for long.
procedure TestCrawlingDestination;
const
  PICTURES = 50;
  PICTURE_BYTES = 200000;
  LIMIT = 1500;
var
  Crawler, Receiver: TReceiver;
  Targets: IMediaDestinations;
  Address, Text: String;
  Took: Int64;

  procedure SendBulk;
  var
    Settings: TMediaMultiplexerSettings;
    Network: TMediaNetworkSettings;
    Format: IMediaTrackFormat;
    Mux: IMediaMultiplexer;
    Track: IMediaTrack;
    Data: TBytes;
    Finishing: UInt64;
    I: Integer;
  begin
    Network:=TMediaNetworkSettings.Live;
    Network.Destinations:=Targets;
    Settings:=TMediaMultiplexerSettings.Create(mcfMPEGTS);
    Settings.Network:=Network;
    Format:=TMediaTrackFormats.Video('mpeg2video', 320, 240, TMediaRate.Create(25, 1), TMediaRate.Create(1, 25));
    // Only the amount matters, nobody decodes this.
    SetLength(Data, PICTURE_BYTES);
    FillChar(Data[0], Length(Data), $55);
    Mux:=TMediaMultiplexer.CreateURL('', Settings);
    Track:=Mux.AddTrack(Format);
    for I:=0 to PICTURES - 1 do
      Track.SubmitPacket(TMediaPackets.Create(Format, Data, TMediaOptionalInt64.Create(I), TMediaOptionalInt64.Create(I), 1, True));
    Finishing:=MediaClock;
    Text:='';
    try
      Mux.Finish;
    except
      on E: EFFmpegMediaError do
      begin
        Text:=E.Message;
        Check(E.Category = mecInputOutput, 'Crawling receiver: wrong category, ' + E.Message);
      end;
    end;
    Took:=MediaClock - Finishing;
    Report('crawling receiver: finished after ' + IntToStr(Took) + ' ms ' + Text);
    Check((Took >= LIMIT - 200) AND (Took < LIMIT + 1500), 'The time to finish is not kept');
    CheckState(Targets, 0, mdsFailed);
    Check(Pos('too slow', Targets.ErrorTexts[0]) > 0, 'Crawling receiver: ' + Targets.ErrorTexts[0]);
  end;

  function Crawling: TMediaDestination;
  var
    Network: TMediaNetworkSettings;
  begin
    Address:=NextAddress('tcp');
    Crawler:=TReceiver.Create(Address, True, 0, False, True);
    Network:=TMediaNetworkSettings.Live;
    Network.ReconnectMilliseconds:=MEDIA_RECONNECT_FOREVER;
    Network.FinishMilliseconds:=LIMIT;
    Result:=TMediaDestination.ToAddress(Address, Network);
  end;

begin
  Crawler:=nil;
  Receiver:=nil;
  try
    Targets:=TMediaDestinations.Create([Crawling]);
    Sleep(400);
    SendBulk;
    Check(Pos('too slow', Text) > 0, 'Without another destination this is an error');
    FreeAndNil(Crawler);

    Address:=NextAddress('tcp');
    Receiver:=TReceiver.Create(Address, True);
    Targets:=TMediaDestinations.Create([Crawling, TMediaDestination.ToAddress(Receiver.FURL), TMediaDestination.ToFile(Directory.FileName('bulk.ts'))]);
    Sleep(400);
    SendBulk;
    Check(Text = '', 'The others were sent: ' + Text);
    CheckState(Targets, 1, mdsFinished);
    CheckState(Targets, 2, mdsFinished);
    Receiver.Complete(Directory.FileName('received.ts'));
    Check(Receiver.FData.Size > Int64(PICTURES) * PICTURE_BYTES, 'The fast receiver lacks data');
    Check(CountPackets(Directory.FileName('bulk.ts'), mkVideo) > 0, 'The recording is damaged');
  finally
    Crawler.Free;
    Receiver.Free;
  end;
end;

procedure TestEncodedDestinations;
var
  Receiver: TReceiver;
  Targets: IMediaDestinations;
  Address: String;
  Info: TMediaInfo;
begin
  if NOT TMediaCapabilities.HasEncoder('libx264') then
    Exit;
  Address:=NextAddress('tcp');
  Receiver:=TReceiver.Create(Address, True);
  try
    Sleep(400);
    Targets:=TMediaDestinations.Create([TMediaDestination.ToAddress(Address), TMediaDestination.ToFile(Directory.FileName('both.mp4'))]);
    TMediaLive.SendTo([TMediaJoinPart.Create(Fixture('remux.mp4'), TMediaTime.Unknown, TMediaTime.FromSeconds(1)),
      TMediaJoinPart.Create(Fixture('film.mkv'), TMediaTime.Unknown, TMediaTime.FromSeconds(1))], Targets, TMediaLive.DefaultSettings);
    Receiver.Complete(Directory.FileName('both.ts'));
    Check(CountPackets(Directory.FileName('both.ts'), mkVideo) = CountPackets(Directory.FileName('both.mp4'), mkVideo), 'Both must hold the same');
    // Known only if the stream repeats the codec headers.
    Info:=TMediaProbe.ProbeFile(Directory.FileName('both.ts'), TMediaInputSettings.Default);
    Check(Info.Streams[TMediaProbe.SelectStream(Info, mkVideo)].Width > 0, 'MPEG-TS lacks codec headers');
  finally
    Receiver.Free;
  end;
end;

procedure RunTogether;
const
  TESTS: Array[0..19] of TTestProcedure = (TestUDP, TestRTMP, TestFast, TestEncryptedSRT, TestListeningSRT, TestRTP, TestRemux,
    TestMultiplexer, TestEncoded, TestReconnectTCP, TestReconnectRTMP,
    TestReconnectSRT, TestReconnectConstant, TestReconnectWaiting, TestDestinations, TestDestinationReconnect,
    TestDestinationFailures, TestEncodedDestinations, TestMultiplexerDestinations, TestCrawlingDestination);
var
  Threads: Array[0..19] of TTestThread;
  Error: String;
  I: Integer;
begin
  for I:=0 to High(TESTS) do
    Threads[I]:=TTestThread.Create(TESTS[I]);
  Error:='';
  for I:=0 to High(TESTS) do
  begin
    Threads[I].WaitFor;
    if Error = '' then
      Error:=Threads[I].FError;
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
      TestFailures;
      RunTogether;
    finally
      Directory.Free;
    end;
    WriteLn('PASS: live sending over UDP, RTP, TCP, HTTP, SRT and RTMP, real time, listening, encryption, reconnecting, several destinations, errors and cancellation');
  except
    on E: Exception do
    begin
      WriteLn(E.ClassName, ': ', E.Message);
      Halt(1);
    end;
  end;
end.
