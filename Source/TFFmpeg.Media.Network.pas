unit TFFmpeg.Media.Network;

interface

uses
  TFFmpeg.Media.Types;

const
  // For ReconnectMilliseconds.
  MEDIA_RECONNECT_FOREVER = -1;
  // For FinishMilliseconds.
  MEDIA_FINISH_FOREVER = -1;

type
  IMediaDestinations = interface;

  // How to send to a udp, rtp, srt, tcp, rtmp, rtmps, http or https address.
  // Settings that the protocol does not know are refused.
  TMediaNetworkSettings = record
  private
    FEnabled: Boolean;
    FRealtime: Boolean;
    FLiveSource: Boolean;
    FListen: Boolean;
    FPacketBytes: Integer;
    FLatencyMilliseconds: Integer;
    FPassphrase: String;
    FStreamID: String;
    FTimeToLive: Integer;
    FLocalAddress: String;
    FReconnectMilliseconds: Integer;
    FRetryDelayMilliseconds: Integer;
    FFinishMilliseconds: Integer;
    FOptions: TMediaOptions;
    FDestinations: IMediaDestinations;
    function GetOptions: TMediaOptions;
    procedure SetOptions(const AValue: TMediaOptions);
  public
    // Sends at playback speed and tries for a minute to restore a lost connection.
    class function Live: TMediaNetworkSettings; static;
    procedure Validate;
    // The destination is an address instead of a filename.
    property Enabled: Boolean read FEnabled write FEnabled;
    // Waits until packets are due. Otherwise they are sent as fast as they come.
    property Realtime: Boolean read FRealtime write FRealtime;
    // With Realtime: the source delivers at playback speed itself, as cameras and
    // received streams do. Nothing is held back, but an outage is still skipped.
    property LiveSource: Boolean read FLiveSource write FLiveSource;
    // Waits for one receiver instead of calling one: srt, tcp, rtmp and http.
    property Listen: Boolean read FListen write FListen;
    // For udp, rtp and srt. Zero means 1316, seven MPEG-TS packets; rtp chooses itself.
    property PacketBytes: Integer read FPacketBytes write FPacketBytes;
    // SRT: time to repeat lost packets. Zero keeps the default of 120 ms; four
    // round trips are usual.
    property LatencyMilliseconds: Integer read FLatencyMilliseconds write FLatencyMilliseconds;
    // SRT: encrypts the stream; 10 to 79 characters.
    property Passphrase: String read FPassphrase write FPassphrase;
    // SRT: names the stream for servers that need it.
    property StreamID: String read FStreamID write FStreamID;
    // Multicast hops, for udp and rtp. Zero keeps FFmpeg's default of 16.
    property TimeToLive: Integer read FTimeToLive write FTimeToLive;
    // Network interface to use with udp.
    property LocalAddress: String read FLocalAddress write FLocalAddress;
    // How long to try to restore a lost connection. Zero fails at once and
    // MEDIA_RECONNECT_FOREVER tries until cancelled. The first connection must
    // succeed. In real time the media runs on meanwhile and continues at a
    // keyframe; otherwise the sender waits. Times start at zero again.
    property ReconnectMilliseconds: Integer read FReconnectMilliseconds write FReconnectMilliseconds;
    // Between two attempts; zero means one second. The operation timeout limits
    // each attempt.
    property RetryDelayMilliseconds: Integer read FRetryDelayMilliseconds write FRetryDelayMilliseconds;
    // For an address among several destinations, in real time: how long it may take
    // at the end to send what is still waiting. Then it is given up and counts as
    // failed. Zero means 15 seconds and MEDIA_FINISH_FOREVER waits until cancelled;
    // the SRT latency is added.
    property FinishMilliseconds: Integer read FFinishMilliseconds write FFinishMilliseconds;
    // Raw protocol options with the scope mosProtocol, for everything else.
    property Options: TMediaOptions read GetOptions write SetOptions;
    // Sends to all of these instead of the destination given elsewhere. Of the
    // settings here only Enabled, Realtime and LiveSource then apply; use Realtime unless
    // the slowest destination shall set the pace.
    property Destinations: IMediaDestinations read FDestinations write FDestinations;
  end;

  // An address or a file.
  TMediaDestination = record
  private
    FAddress: String;
    FIsFile: Boolean;
    FNetwork: TMediaNetworkSettings;
    FOverwrite: Boolean;
    FMuxerName: String;
    FOptions: TMediaOptions;
    function GetOptions: TMediaOptions;
    procedure SetOptions(const AValue: TMediaOptions);
  public
    class function ToAddress(const AURL: String): TMediaDestination; overload; static;
    class function ToAddress(const AURL: String; const ANetwork: TMediaNetworkSettings): TMediaDestination; overload; static;
    // Records what is sent. Matroska and MPEG-TS survive a crash, MP4 does not.
    class function ToFile(const AFilename: String; AOverwrite: Boolean = False): TMediaDestination; static;
    procedure Validate;
    property Address: String read FAddress;
    property IsFile: Boolean read FIsFile;
    property Overwrite: Boolean read FOverwrite;
    property Network: TMediaNetworkSettings read FNetwork write FNetwork;
    // Empty chooses by protocol or extension.
    property MuxerName: String read FMuxerName write FMuxerName;
    // Muxer options for this destination.
    property Options: TMediaOptions read GetOptions write SetOptions;
  end;

  TMediaDestinationState = (mdsIdle, mdsConnecting, mdsSending, mdsOffline, mdsFinished, mdsFailed);

  // Every destination has its own thread and does not disturb the others. One
  // that cannot be reached or fails is tried again as its Network settings say and
  // then left out; the operation only fails if none is left. At least one address
  // must answer at the start. Files are kept even if sending is cancelled or
  // fails later. States may be read from any thread and remain afterwards.
  IMediaDestinations = interface
    ['{6E1C6B0A-5A52-4C84-9C5F-0B7D0A5E2D37}']
    function GetCount: Integer;
    function GetItem(AIndex: Integer): TMediaDestination;
    function GetState(AIndex: Integer): TMediaDestinationState;
    function GetErrorText(AIndex: Integer): String;
    property Count: Integer read GetCount;
    property Items[AIndex: Integer]: TMediaDestination read GetItem; default;
    property States[AIndex: Integer]: TMediaDestinationState read GetState;
    property ErrorTexts[AIndex: Integer]: String read GetErrorText;
  end;

  TMediaDestinations = class sealed
  public
    class function Create(const AItems: Array of TMediaDestination): IMediaDestinations; static;
  end;

implementation

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Internal.Destinations;

class function TMediaNetworkSettings.Live: TMediaNetworkSettings;
begin
  Result:=Default(TMediaNetworkSettings);
  Result.FEnabled:=True;
  Result.FRealtime:=True;
  Result.FReconnectMilliseconds:=60000;
end;

function TMediaNetworkSettings.GetOptions: TMediaOptions;
begin
  Result:=Copy(FOptions);
end;

procedure TMediaNetworkSettings.SetOptions(const AValue: TMediaOptions);
begin
  FOptions:=Copy(AValue);
end;

procedure TMediaNetworkSettings.Validate;
var
  I: Integer;
begin
  if (FPacketBytes < 0) OR (FPacketBytes > 65507) OR (FLatencyMilliseconds < 0) OR (FLatencyMilliseconds > 60000) OR (FTimeToLive < 0) OR
    (FTimeToLive > 255) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Network settings', 'Packets hold up to 65507 bytes, latency is up to 60 s and hops up to 255');
  if (FReconnectMilliseconds < MEDIA_RECONNECT_FOREVER) OR (FRetryDelayMilliseconds < 0) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Network settings', 'Reconnect times must not be negative');
  if FFinishMilliseconds < MEDIA_FINISH_FOREVER then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Network settings', 'The time to finish must not be negative');
  if (FPassphrase <> '') AND ((Length(FPassphrase) < 10) OR (Length(FPassphrase) > 79)) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Network settings', 'An SRT passphrase needs 10 to 79 characters');
  if Pos(#0, FPassphrase + FStreamID + FLocalAddress) > 0 then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Network settings', 'Texts must not contain NUL');
  for I:=0 to Length(FOptions) - 1 do
    if (FOptions[I].Scope <> mosProtocol) OR (FOptions[I].Key = '') OR (Pos(#0, FOptions[I].Key + FOptions[I].Value) > 0) OR
      SameText(FOptions[I].Key, 'protocol_whitelist') then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Network settings', 'Options require protocol scope and names without NUL');
end;

class function TMediaDestination.ToAddress(const AURL: String): TMediaDestination;
begin
  Result:=ToAddress(AURL, TMediaNetworkSettings.Live);
end;

class function TMediaDestination.ToAddress(const AURL: String; const ANetwork: TMediaNetworkSettings): TMediaDestination;
begin
  Result:=Default(TMediaDestination);
  Result.FAddress:=AURL;
  Result.FNetwork:=ANetwork;
end;

class function TMediaDestination.ToFile(const AFilename: String; AOverwrite: Boolean): TMediaDestination;
begin
  Result:=Default(TMediaDestination);
  Result.FAddress:=AFilename;
  Result.FIsFile:=True;
  Result.FOverwrite:=AOverwrite;
end;

function TMediaDestination.GetOptions: TMediaOptions;
begin
  Result:=Copy(FOptions);
end;

procedure TMediaDestination.SetOptions(const AValue: TMediaOptions);
begin
  FOptions:=Copy(AValue);
end;

procedure TMediaDestination.Validate;
var
  I: Integer;
begin
  if (FAddress = '') OR (Pos(#0, FAddress + FMuxerName) > 0) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Destinations', 'An address or filename without NUL is required');
  if Assigned(FNetwork.Destinations) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Destinations', 'A destination cannot contain others');
  FNetwork.Validate;
  for I:=0 to Length(FOptions) - 1 do
    if (FOptions[I].Scope <> mosMuxer) OR (FOptions[I].Key = '') then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Destinations', 'Options require muxer scope and a name');
end;

class function TMediaDestinations.Create(const AItems: Array of TMediaDestination): IMediaDestinations;
begin
  Result:=CreateDestinations(AItems);
end;

end.
