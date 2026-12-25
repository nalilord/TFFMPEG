unit TFFmpeg.Media.Internal.Network;

interface

uses
  TFFmpeg.Output,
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
    // Freed with the pacer.
    property Attachment: TObject read FAttachment write FAttachment;
  end;

function IsNetworkAddress(const AName: String): Boolean;
// Whether the runtime can send with it.
function HasNetworkProtocol(const AName: String): Boolean;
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

function HasNetworkProtocol(const AName: String): Boolean;
var
  State: Pointer;
  Found: PAnsiChar;
begin
  Result:=False;
  State:=nil;
  repeat
    Found:=avio_enum_protocols(@State, 1);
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
    if Early < 0 then
      FLag:=-Early;
  end;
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
