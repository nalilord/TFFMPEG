unit TFFmpeg.Media.Network;

interface

uses
  TFFmpeg.Media.Types;

const
  // For ReconnectMilliseconds.
  MEDIA_RECONNECT_FOREVER = -1;

type
  // How to send to a udp, rtp, srt, tcp, rtmp, rtmps, http or https address.
  // Settings that the protocol does not know are refused.
  TMediaNetworkSettings = record
  private
    FEnabled: Boolean;
    FRealtime: Boolean;
    FListen: Boolean;
    FPacketBytes: Integer;
    FLatencyMilliseconds: Integer;
    FPassphrase: String;
    FStreamID: String;
    FTimeToLive: Integer;
    FLocalAddress: String;
    FReconnectMilliseconds: Integer;
    FRetryDelayMilliseconds: Integer;
    FOptions: TMediaOptions;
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
    // Raw protocol options with the scope mosProtocol, for everything else.
    property Options: TMediaOptions read GetOptions write SetOptions;
  end;

implementation

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  TFFmpeg.Media.Errors;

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
  if (FPassphrase <> '') AND ((Length(FPassphrase) < 10) OR (Length(FPassphrase) > 79)) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Network settings', 'An SRT passphrase needs 10 to 79 characters');
  if Pos(#0, FPassphrase + FStreamID + FLocalAddress) > 0 then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Network settings', 'Texts must not contain NUL');
  for I:=0 to Length(FOptions) - 1 do
    if (FOptions[I].Scope <> mosProtocol) OR (FOptions[I].Key = '') OR (Pos(#0, FOptions[I].Key + FOptions[I].Value) > 0) OR
      SameText(FOptions[I].Key, 'protocol_whitelist') then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Network settings', 'Options require protocol scope and names without NUL');
end;

end.
