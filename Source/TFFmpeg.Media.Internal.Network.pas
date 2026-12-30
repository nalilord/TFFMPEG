unit TFFmpeg.Media.Internal.Network;

interface

uses
  libavutil_dict,
  TFFmpeg.Input,
  TFFmpeg.Output,
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Network,
  TFFmpeg.Media.Internal.Native;

type
  // Holds packets back until they are due and restores the connection. Borrows the operation.
  TMediaPacer = class(TOutputConnection)
  private
    FOperation: TMediaOperation;
    FStarted: Boolean;
    FClock: UInt64;
    FFirst: Int64;
    FLate: Boolean;
    FRealtime: Boolean;
    FLiveSource: Boolean;
    FLinger: Cardinal;
    FReconnect: Int64;
    FDelay: Int64;
    FOffline: Boolean;
    FLostAt: UInt64;
    FNextAttempt: UInt64;
    // How late the last packet was, and where sending continues after an outage.
    FLag: Int64;
    FResume: Int64;
    FAttachment: TObject;
    procedure Sleep(AMilliseconds: Int64);
  public
    constructor Create(AOperation: TMediaOperation; const AURL: String; const ASettings: TMediaNetworkSettings);
    destructor Destroy; override;
    procedure Pace(ATime: Int64); override;
    function Lost(ACode: Integer): Boolean; override;
    function WantsAttempt: Boolean; override;
    function Attempted(ACode: Integer): Boolean; override;
    function Outdated(ATime: Int64): Boolean; override;
    // SRT drops what it has not delivered when it closes.
    procedure Drain;
    // How long Drain takes, in milliseconds.
    property Linger: Cardinal read FLinger;
    // Freed with the pacer.
    property Attachment: TObject read FAttachment write FAttachment;
  end;

// Whether a source runs by itself, so that it cannot be opened again or searched.
function IsLiveAddress(const AURL: String): Boolean;
procedure ValidateSourceURL(const AURL: String);
// Further tracks are read by opening the source again.
procedure RequireRepeatable(const AURL: String);
// Opens an address or a literal local file.
function ProbeSource(AInput: TFFmpegInput; const ASource: String; AUseURL: Boolean; var AOptions: PAVDictionary;
  const ASettings: TMediaInputSettings; AOperation: TMediaOperation): Integer;

function IsNetworkAddress(const AName: String): Boolean;
// Whether the runtime can send, or else receive, with it.
function HasNetworkProtocol(const AName: String; AOutput: Boolean = True): Boolean;
// The container that receivers expect with this protocol.
function NetworkMuxer(const AURL: String): String;
// Prepares the output. Messages never contain the address, which may hold a key.
procedure AllocateNetwork(AOutput: TFFmpegOutput; const AMuxerName, AURL: String; const ASettings: TMediaNetworkSettings);
// Says what happened to a connection where FFmpeg only knows a number.
function OutputErrorText(ACode: Integer): String;
// Writes the trailer, gives the protocol time to deliver it and closes.
procedure FinishOutput(AOutput: TFFmpegOutput; APacer: TMediaPacer; AOperation: TMediaOperation);

implementation

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  libavformat_avio,
  libavutil_error,
  libavutil_opt,
  TFFmpeg.Utils,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Events,
  TFFmpeg.Media.Internal.Events;

const
  TS_PACKET_BYTES = 1316;
  TS_SEND_AHEAD = 700000;
  SLICE_MILLISECONDS = 10;
  LATE_MICROSECONDS = 2000000;
  DEFAULT_RETRY_DELAY = 1000;

function Scheme(const AURL: String): String;
begin
  Result:='';
  if Pos('://', AURL) > 1 then
    Result:=LowerCase(Copy(AURL, 1, Pos('://', AURL) - 1));
end;

function InputErrorText(ACode: Integer): String;
begin
  Result:=FFmpegErrorText(ACode);
{$IFDEF MSWINDOWS}
  case -ACode of
    10049, 10065, 10051: Result:='The address cannot be reached';
    10053, 10054, 10058: Result:='The sender closed the connection';
    10061: Result:='The sender refused the connection';
    138, 10060: Result:='The sender does not answer';
  end;
{$ELSE}
  case ACode of
    AVERROR_EADDRNOTAVAIL, AVERROR_EHOSTUNREACH, AVERROR_ENETUNREACH: Result:='The address cannot be reached';
    AVERROR_ECONNABORTED, AVERROR_ECONNRESET, AVERROR_EPIPE: Result:='The sender closed the connection';
    AVERROR_ECONNREFUSED: Result:='The sender refused the connection';
    AVERROR_ETIMEDOUT: Result:='The sender does not answer';
  end;
{$ENDIF}
end;

type
  TSourceWatch = class(TInputWatch)
  private
    FToken: IMediaCancellationToken;
    FEndAfter: Cardinal;
  public
    function Ends(AWaited: UInt64): Boolean; override;
    function Clock: UInt64; override;
    procedure Closed(ACode: Integer); override;
  end;

function TSourceWatch.Ends(AWaited: UInt64): Boolean;
begin
  Result:=(Assigned(FToken) AND FToken.IsCancellationRequested) OR ((FEndAfter > 0) AND (AWaited >= FEndAfter));
end;

function TSourceWatch.Clock: UInt64;
begin
  Result:=MediaClock;
end;

procedure TSourceWatch.Closed(ACode: Integer);
begin
  if ACode <> 0 then
    PostMediaMessage(mmlWarning, 'The input ended: ' + InputErrorText(ACode))
  else
  if NOT Assigned(FToken) OR NOT FToken.IsCancellationRequested then
    PostMediaMessage(mmlWarning, 'The input ended because nothing arrives any more');
end;

function IsLiveAddress(const AURL: String): Boolean;
begin
  Result:=(Scheme(AURL) <> 'http') AND (Scheme(AURL) <> 'https');
end;

procedure RequireRepeatable(const AURL: String);
begin
  if IsLiveAddress(AURL) then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Open URL', 'A live source can only be converted with one sound track and without its subtitles; copying keeps all');
end;

procedure ValidateSourceURL(const AURL: String);
begin
  if (AURL = '') OR (Pos(#0, AURL) > 0) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Open URL', 'A URL without NUL is required');
  if NOT IsNetworkAddress(AURL) AND (Scheme(AURL) <> 'rtsp') then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Open URL', 'Only http, https, udp, rtp, srt, tcp, rtmp, rtmps and rtsp addresses can be read');
end;

function ProbeSource(AInput: TFFmpegInput; const ASource: String; AUseURL: Boolean; var AOptions: PAVDictionary;
  const ASettings: TMediaInputSettings; AOperation: TMediaOperation): Integer;
const
  DEFAULT_BUFFER = 8388608;
  TS_BYTES = 188;
var
  Network: TMediaReceiveSettings;
  Watch: TSourceWatch;
  Name, Protocols: String;
  Bytes, I: Integer;

  procedure Add(const AKey, AValue: String);
  var
    Code: Integer;
  begin
    Code:=av_dict_set(@AOptions, PAnsiChar(StringToUTF8String(AKey)), PAnsiChar(StringToUTF8String(AValue)), 0);
    if Code < 0 then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Open URL', FFmpegErrorText(Code), Code);
  end;

  procedure Require(AUsed, AKnown: Boolean; const ASetting: String);
  begin
    if AUsed AND NOT AKnown then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Open URL', ASetting + ' does not apply to ' + Name);
  end;

begin
  if NOT AUseURL then
    Exit(AInput.ProbeFile(ASource, AOptions, AOperation.Interrupt));
  ValidateSourceURL(ASource);
  Network:=ASettings.Network;
  Name:=Scheme(ASource);
  if (Name <> 'rtsp') AND NOT HasNetworkProtocol(Name, False) then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Open URL', 'This FFmpeg runtime cannot receive with ' + Name);
  Require(Network.Listen, (Name <> 'udp') AND (Name <> 'rtp') AND (Name <> 'rtmps') AND (Name <> 'https'), 'Listen');
  Require(Network.LatencyMilliseconds > 0, Name = 'srt', 'LatencyMilliseconds');
  Require(Network.Passphrase <> '', Name = 'srt', 'Passphrase');
  Require(Network.StreamID <> '', Name = 'srt', 'StreamID');
  Require(Network.LocalAddress <> '', Name = 'udp', 'LocalAddress');
  Require(Network.BufferBytes > 0, Name = 'udp', 'BufferBytes');
  Require(Network.AllowEncryptedSegments, (Name = 'http') OR (Name = 'https'), 'AllowEncryptedSegments');
  // A source must not lead to protocols other than its own.
  Protocols:=Name;
  if (Name = 'http') OR (Name = 'https') then
    Protocols:='http,https,tcp,tls';
  if Network.AllowEncryptedSegments then
    Protocols:=Protocols + ',crypto';
  if Name = 'rtmp' then
    Protocols:='rtmp,tcp';
  if Name = 'rtmps' then
    Protocols:='rtmps,tls,tcp';
  if Name = 'rtp' then
    Protocols:='rtp,udp';
  if Name = 'rtsp' then
    Protocols:='rtsp,rtp,udp,tcp';
  if Name = 'udp' then
  begin
    Bytes:=Network.BufferBytes;
    if Bytes = 0 then
      Bytes:=DEFAULT_BUFFER;
    Add('fifo_size', IntToStr(Bytes DIV TS_BYTES + 1));
    Add('overrun_nonfatal', '1');
    Add('buffer_size', IntToStr(Bytes));
    if Network.LocalAddress <> '' then
      Add('localaddr', Network.LocalAddress);
  end;
  if Network.Listen then
    if Name = 'srt' then
      Add('mode', 'listener')
    else
    if Name = 'rtsp' then
    begin
      Add('rtsp_flags', 'listen');
      // FFmpeg refuses its own default; the operation's timeout ends the wait.
      Add('listen_timeout', '2000000');
    end else
      Add('listen', '1');
  if Network.LatencyMilliseconds > 0 then
    Add('latency', IntToStr(Int64(Network.LatencyMilliseconds) * 1000));
  if Network.Passphrase <> '' then
    Add('passphrase', Network.Passphrase);
  if Network.StreamID <> '' then
    Add('streamid', Network.StreamID);
  for I:=0 to Length(Network.Options) - 1 do
    Add(Network.Options[I].Key, Network.Options[I].Value);
  Watch:=TSourceWatch.Create;
  Watch.FToken:=Network.StopToken;
  Watch.KeepAllPackets:=Network.KeepAllPackets;
  Watch.FEndAfter:=Network.EndAfterMilliseconds;
  Result:=AInput.ProbeLive(ASource, AOptions, AOperation.Interrupt, Protocols, IsLiveAddress(ASource), Watch);
  AOperation.Check('Open URL');
  if AInput.Ended then
    raise EMediaCancelled.Create('Open URL');
  if (Result < 0) AND (InputErrorText(Result) <> FFmpegErrorText(Result)) then
    raise EFFmpegMediaError.Create(mecInputOutput, 'Open URL', InputErrorText(Result), Result);
end;

function IsNetworkAddress(const AName: String): Boolean;
const
  PROTOCOLS: Array[0..7] of String = ('udp', 'rtp', 'srt', 'tcp', 'rtmp', 'rtmps', 'http', 'https');
var
  Name: String;
  I: Integer;
begin
  Name:=Scheme(AName);
  Result:=False;
  for I:=0 to High(PROTOCOLS) do
    Result:=Result OR (Name = PROTOCOLS[I]);
end;

function HasNetworkProtocol(const AName: String; AOutput: Boolean): Boolean;
var
  State: Pointer;
  Found: PAnsiChar;
begin
  Result:=False;
  State:=nil;
  repeat
    Found:=avio_enum_protocols(@State, Ord(AOutput));
    Result:=Result OR (Assigned(Found) AND (UTF8PtrToString(Found) = AName));
  until NOT Assigned(Found);
end;

function NetworkMuxer(const AURL: String): String;
var
  Name: String;
begin
  Name:=Scheme(AURL);
  Result:='mpegts';
  if (Name = 'rtmp') OR (Name = 'rtmps') then
    Result:='flv';
  if Name = 'rtp' then
    Result:='rtp_mpegts';
end;

procedure AllocateNetwork(AOutput: TFFmpegOutput; const AMuxerName, AURL: String; const ASettings: TMediaNetworkSettings);
var
  Name: String;
  I, Bytes: Integer;

  procedure Check(ACode: Integer);
  begin
    if ACode < 0 then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Open network output', FFmpegErrorText(ACode), ACode);
  end;

  // Raw options win over the typed setting.
  procedure Add(const AKey, AValue: String);
  var
    Options: Integer;
  begin
    for Options:=0 to Length(ASettings.Options) - 1 do
      if ASettings.Options[Options].Key = AKey then
        Exit;
    Check(AOutput.SetProtocolOption(AKey, AValue));
  end;

  procedure Require(AUsed, AKnown: Boolean; const ASetting: String);
  begin
    if AUsed AND NOT AKnown then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Open network output', ASetting + ' does not apply to ' + Name);
  end;

begin
  ASettings.Validate;
  if (Pos(#0, AURL) > 0) OR NOT IsNetworkAddress(AURL) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Open network output', 'A udp, rtp, srt, tcp, rtmp or http address is required');
  Name:=Scheme(AURL);
  if NOT HasNetworkProtocol(Name) then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Open network output', 'This FFmpeg runtime cannot send with ' + Name);
  Require(ASettings.Listen, (Name = 'srt') OR (Name = 'tcp') OR (Name = 'rtmp') OR (Name = 'http'), 'Listen');
  Require(ASettings.PacketBytes > 0, (Name = 'udp') OR (Name = 'rtp') OR (Name = 'srt'), 'PacketBytes');
  Require(ASettings.LatencyMilliseconds > 0, Name = 'srt', 'LatencyMilliseconds');
  Require(ASettings.Passphrase <> '', Name = 'srt', 'Passphrase');
  Require(ASettings.StreamID <> '', Name = 'srt', 'StreamID');
  Require(ASettings.TimeToLive > 0, (Name = 'udp') OR (Name = 'rtp'), 'TimeToLive');
  Require(ASettings.LocalAddress <> '', Name = 'udp', 'LocalAddress');
  Check(AOutput.AllocateURL(AMuxerName, AURL));
  Bytes:=ASettings.PacketBytes;
  if (Bytes = 0) AND (Name <> 'rtp') then
    Bytes:=TS_PACKET_BYTES;
  // An address may carry its own values, which FFmpeg reads later.
  if ((Name = 'udp') OR (Name = 'srt') OR (Name = 'rtp')) AND (Bytes > 0) then
    Add('pkt_size', IntToStr(Bytes));
  if ASettings.Listen then
    if Name = 'srt' then
      Add('mode', 'listener')
    else
      Add('listen', '1');
  if ASettings.LatencyMilliseconds > 0 then
    Add('latency', IntToStr(Int64(ASettings.LatencyMilliseconds) * 1000));
  if ASettings.Passphrase <> '' then
    Add('passphrase', ASettings.Passphrase);
  if ASettings.StreamID <> '' then
    Add('streamid', ASettings.StreamID);
  if ASettings.TimeToLive > 0 then
    Add('ttl', IntToStr(ASettings.TimeToLive));
  if ASettings.LocalAddress <> '' then
    Add('localaddr', ASettings.LocalAddress);
  for I:=0 to Length(ASettings.Options) - 1 do
    Check(AOutput.SetProtocolOption(ASettings.Options[I].Key, ASettings.Options[I].Value));
  // Nothing sent can be corrected afterwards.
  if AMuxerName = 'flv' then
    Check(av_opt_set(AOutput.FormatContext.priv_data, 'flvflags', '+no_duration_filesize', 0));
  // Without this the library, unlike its command line tool, sends data only when
  // it is due and so too late for any receiver.
  if (AMuxerName = 'mpegts') OR (AMuxerName = 'rtp_mpegts') then
    AOutput.FormatContext.max_delay:=TS_SEND_AHEAD;
end;

function OutputErrorText(ACode: Integer): String;
begin
  Result:=FFmpegErrorText(ACode);
{$IFDEF MSWINDOWS}
  // Winsock's codes, and the runtime's own for a timeout.
  case -ACode of
    10049, 10065, 10051: Result:='The address cannot be reached';
    10053, 10054, 10058: Result:='The receiver closed the connection';
    10061: Result:='The receiver refused the connection';
    138, 10060: Result:='The receiver does not answer';
  end;
{$ELSE}
  case ACode of
    AVERROR_EADDRNOTAVAIL, AVERROR_EHOSTUNREACH, AVERROR_ENETUNREACH: Result:='The address cannot be reached';
    AVERROR_ECONNABORTED, AVERROR_ECONNRESET, AVERROR_EPIPE: Result:='The receiver closed the connection';
    AVERROR_ECONNREFUSED: Result:='The receiver refused the connection';
    AVERROR_ETIMEDOUT: Result:='The receiver does not answer';
  end;
{$ENDIF}
end;

procedure FinishOutput(AOutput: TFFmpegOutput; APacer: TMediaPacer; AOperation: TMediaOperation);
var
  Code: Integer;
begin
  Code:=AOutput.WriteTrailer;
  if (Code >= 0) AND Assigned(APacer) then
    APacer.Drain;
  if Code >= 0 then
    Code:=AOutput.Finish;
  AOperation.Check('Finalize output');
  if AOutput.StreamError <> '' then
    raise EFFmpegMediaError.Create(mecInputOutput, 'Finalize output', 'Output stream failed: ' + AOutput.StreamError, Code);
  if Code < 0 then
    raise EFFmpegMediaError.Create(mecInputOutput, 'Finalize output', OutputErrorText(Code), Code);
end;

constructor TMediaPacer.Create(AOperation: TMediaOperation; const AURL: String; const ASettings: TMediaNetworkSettings);
begin
  inherited Create;
  FOperation:=AOperation;
  FRealtime:=ASettings.Realtime;
  FLiveSource:=ASettings.LiveSource;
  FResume:=Low(Int64);
  FReconnect:=ASettings.ReconnectMilliseconds;
  FDelay:=ASettings.RetryDelayMilliseconds;
  if FDelay = 0 then
    FDelay:=DEFAULT_RETRY_DELAY;
  if Scheme(AURL) = 'srt' then
    FLinger:=ASettings.LatencyMilliseconds + 500;
end;

destructor TMediaPacer.Destroy;
begin
  FAttachment.Free;
  inherited Destroy;
end;

procedure TMediaPacer.Sleep(AMilliseconds: Int64);
var
  Finish: UInt64;
begin
  Finish:=MediaClock + UInt64(AMilliseconds);
  while MediaClock < Finish do
  begin
    // Waiting is intended and must not count as a stalled connection.
    FOperation.RestartTimeout;
    FOperation.Check('Send in real time');
    if Finish - MediaClock > SLICE_MILLISECONDS then
      {$IFDEF FPC}SysUtils{$ELSE}System.SysUtils{$ENDIF}.Sleep(SLICE_MILLISECONDS)
    else
      {$IFDEF FPC}SysUtils{$ELSE}System.SysUtils{$ENDIF}.Sleep(1);
  end;
  FOperation.RestartTimeout;
end;

procedure TMediaPacer.Pace(ATime: Int64);
var
  Early: Int64;
begin
  if NOT FRealtime then
    Exit;
  if NOT FStarted then
  begin
    FStarted:=True;
    FClock:=MediaClock;
    FFirst:=ATime;
  end;
  Early:=ATime - FFirst - Int64(MediaClock - FClock) * 1000;
  if NOT FOffline AND (ATime >= FResume) then
  begin
    FLag:=0;
    if (Early < 0) OR FLiveSource then
      FLag:=-Early;
  end;
  // The source sets the pace, and its clock may run a little faster.
  if FLiveSource then
    Exit;
  // An outage has its own message and is no lack of speed.
  if (FLag > LATE_MICROSECONDS) AND NOT FLate then
  begin
    FLate:=True;
    PostMediaMessage(mmlWarning, 'Sending is more than 2 s behind; encoding or the connection is too slow for real time');
  end;
  if Early >= 1000 then
    Sleep(Early DIV 1000);
end;

function TMediaPacer.Lost(ACode: Integer): Boolean;
begin
  if FReconnect = 0 then
    Exit(False);
  // A stalled write is a lost connection too; only cancelling ends the operation.
  FOperation.RestartTimeout;
  FOperation.Check('Send');
  FOffline:=True;
  FLostAt:=MediaClock;
  FNextAttempt:=FLostAt;
  PostMediaMessage(mmlWarning, 'Connection lost, trying to restore it: ' + OutputErrorText(ACode));
  Result:=True;
end;

function TMediaPacer.WantsAttempt: Boolean;
begin
  // Without a schedule nothing may be left out, so the sender waits.
  if NOT FRealtime AND (MediaClock < FNextAttempt) then
    Sleep(Int64(FNextAttempt - MediaClock));
  Result:=MediaClock >= FNextAttempt;
  FOperation.RestartTimeout;
end;

function TMediaPacer.Attempted(ACode: Integer): Boolean;
begin
  FOperation.RestartTimeout;
  FOperation.Check('Restore connection');
  FNextAttempt:=MediaClock + UInt64(FDelay);
  if ACode < 0 then
    Exit((FReconnect < 0) OR (Int64(MediaClock - FLostAt) < FReconnect));
  FOffline:=False;
  if FRealtime AND FStarted then
    FResume:=FFirst + Int64(MediaClock - FClock) * 1000 - FLag;
  PostMediaMessage(mmlWarning, 'Connection restored after ' + IntToStr((MediaClock - FLostAt) DIV 1000) + ' s');
  Result:=True;
end;

function TMediaPacer.Outdated(ATime: Int64): Boolean;
begin
  Result:=ATime < FResume;
end;

procedure TMediaPacer.Drain;
begin
  if FLinger > 0 then
    Sleep(FLinger);
end;

end.
