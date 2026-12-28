unit TFFmpeg.Media.Live;

interface

uses
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Events,
  TFFmpeg.Media.Network,
  TFFmpeg.Media.Join,
  TFFmpeg.Media.Convert,
  TFFmpeg.Media.Playlist,
  TFFmpeg.Media.Remux;

type
  // Sends files to a udp, rtp, srt, tcp, rtmp, rtmps, http or https address in real
  // time, one after another without a gap. Files that suit the protocol are sent
  // as they are, others are encoded. The call returns when everything is sent;
  // use the token to stop earlier. A lost connection is restored, see
  // TMediaNetworkSettings.ReconnectMilliseconds.
  TMediaLive = class sealed
  public
    // H.264 and AAC at a bitrate for the picture size, with a keyframe at least every
    // 50 pictures, so that receivers can join. See TMediaJoinSettings for choosing
    // tracks and Convert.Output.Network for the connection.
    class function DefaultSettings: TMediaJoinSettings; static;
    class function SendFile(const ASource, AURL: String; const AToken: IMediaCancellationToken = nil): TMediaJoinResult; overload; static;
    class function SendFile(const ASource, AURL: String; const ASettings: TMediaJoinSettings; AProgress: TMediaProgressCallback = nil;
      const AToken: IMediaCancellationToken = nil; AEvents: TMediaEvents = nil): TMediaJoinResult; overload; static;
    class function SendFiles(const ASources: Array of String; const AURL: String; const ASettings: TMediaJoinSettings;
      AProgress: TMediaProgressCallback = nil; const AToken: IMediaCancellationToken = nil;
      AEvents: TMediaEvents = nil): TMediaJoinResult; static;
    class function SendParts(const AParts: Array of TMediaJoinPart; const AURL: String; const ASettings: TMediaJoinSettings;
      AProgress: TMediaProgressCallback = nil; const AToken: IMediaCancellationToken = nil;
      AEvents: TMediaEvents = nil): TMediaJoinResult; static;
    // Sends to several destinations at once, encoding only once. See IMediaDestinations.
    class function SendTo(const AParts: Array of TMediaJoinPart; const ADestinations: IMediaDestinations; const ASettings: TMediaJoinSettings;
      AProgress: TMediaProgressCallback = nil; const AToken: IMediaCancellationToken = nil;
      AEvents: TMediaEvents = nil): TMediaJoinResult; static;
    // Sends a list that can change meanwhile, always encoded and without gaps, until
    // it is finished or stopped. See IMediaPlaylist.
    class function SendPlaylist(const APlaylist: IMediaPlaylist; const AURL: String; const ASettings: TMediaPlaylistSettings;
      AProgress: TMediaProgressCallback = nil; const AToken: IMediaCancellationToken = nil;
      AEvents: TMediaEvents = nil): TMediaConversionResult; static;
    class function SendPlaylistTo(const APlaylist: IMediaPlaylist; const ADestinations: IMediaDestinations;
      const ASettings: TMediaPlaylistSettings; AProgress: TMediaProgressCallback = nil; const AToken: IMediaCancellationToken = nil;
      AEvents: TMediaEvents = nil): TMediaConversionResult; static;
    // Copies all tracks and waits up to 15 seconds for the source.
    class function RelaySettings: TMediaRemuxSettings; static;
    // Passes a received stream on without encoding, until it ends or the StopToken
    // in ASettings.Input.Network stops it. To encode, use TMediaConvert.MediaURL
    // with Output.Network, where LiveSource should be set.
    class function Relay(const ASourceURL: String; const ADestinations: IMediaDestinations; const ASettings: TMediaRemuxSettings;
      AProgress: TMediaProgressCallback = nil; const AToken: IMediaCancellationToken = nil;
      AEvents: TMediaEvents = nil): TMediaRemuxResult; static;
  end;

implementation

uses
  TFFmpeg.Media.Writer,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Internal.Events,
  TFFmpeg.Media.Internal.Playlist;

const
  TIMEOUT_MILLISECONDS = 10000;

class function TMediaLive.DefaultSettings: TMediaJoinSettings;
var
  Convert: TMediaAVConvertSettings;
  Output: TMediaWriterSettings;
  Video: TMediaVideoEncoding;
  Input: TMediaInputSettings;
begin
  Result:=TMediaJoinSettings.Default;
  Result.Chapters:=mjcNone;
  Convert:=Result.Convert;
  Output:=Convert.Output;
  Video:=Output.Video;
  Video.Quality:=mvqBitRate;
  Video.BitRate:=0;
  Video.KeyframeInterval:=50;
  Video.Threads:=MEDIA_AUTO_THREADS;
  Video.Options:=[TMediaOption.Create(mosEncoder, 'preset', 'veryfast')];
  Output.Video:=Video;
  Output.Network:=TMediaNetworkSettings.Live;
  Output.TimeoutMilliseconds:=TIMEOUT_MILLISECONDS;
  Convert.Output:=Output;
  Input:=Convert.Input;
  Input.TimeoutMilliseconds:=TIMEOUT_MILLISECONDS;
  Convert.Input:=Input;
  Result.Convert:=Convert;
end;

class function TMediaLive.SendFile(const ASource, AURL: String; const AToken: IMediaCancellationToken): TMediaJoinResult;
begin
  Result:=SendFile(ASource, AURL, DefaultSettings, nil, AToken);
end;

class function TMediaLive.SendFile(const ASource, AURL: String; const ASettings: TMediaJoinSettings; AProgress: TMediaProgressCallback;
  const AToken: IMediaCancellationToken; AEvents: TMediaEvents): TMediaJoinResult;
begin
  Result:=SendFiles([ASource], AURL, ASettings, AProgress, AToken, AEvents);
end;

class function TMediaLive.SendFiles(const ASources: Array of String; const AURL: String; const ASettings: TMediaJoinSettings;
  AProgress: TMediaProgressCallback; const AToken: IMediaCancellationToken; AEvents: TMediaEvents): TMediaJoinResult;
var
  Parts: TMediaJoinParts;
  I: Integer;
begin
  SetLength(Parts, Length(ASources));
  for I:=0 to High(ASources) do
    Parts[I]:=TMediaJoinPart.Create(ASources[I]);
  Result:=SendParts(Parts, AURL, ASettings, AProgress, AToken, AEvents);
end;

class function TMediaLive.SendParts(const AParts: Array of TMediaJoinPart; const AURL: String; const ASettings: TMediaJoinSettings;
  AProgress: TMediaProgressCallback; const AToken: IMediaCancellationToken; AEvents: TMediaEvents): TMediaJoinResult;
var
  Settings: TMediaJoinSettings;
  Convert: TMediaAVConvertSettings;
  Output: TMediaWriterSettings;
begin
  Settings:=ASettings;
  if NOT Settings.Convert.Output.Network.Enabled then
  begin
    Convert:=Settings.Convert;
    Output:=Convert.Output;
    Output.Network:=TMediaNetworkSettings.Live;
    Convert.Output:=Output;
    Settings.Convert:=Convert;
  end;
  Result:=TMediaJoin.Parts(AParts, AURL, Settings, AProgress, AToken, AEvents);
end;

class function TMediaLive.SendTo(const AParts: Array of TMediaJoinPart; const ADestinations: IMediaDestinations;
  const ASettings: TMediaJoinSettings; AProgress: TMediaProgressCallback; const AToken: IMediaCancellationToken;
  AEvents: TMediaEvents): TMediaJoinResult;
var
  Settings: TMediaJoinSettings;
  Convert: TMediaAVConvertSettings;
  Output: TMediaWriterSettings;
  Network: TMediaNetworkSettings;
begin
  if NOT Assigned(ADestinations) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Send', 'Destinations are required');
  Settings:=ASettings;
  Convert:=Settings.Convert;
  Output:=Convert.Output;
  Network:=Output.Network;
  if NOT Network.Enabled then
    Network:=TMediaNetworkSettings.Live;
  Network.Destinations:=ADestinations;
  Output.Network:=Network;
  Convert.Output:=Output;
  Settings.Convert:=Convert;
  Result:=TMediaJoin.Parts(AParts, '', Settings, AProgress, AToken, AEvents);
end;

class function TMediaLive.SendPlaylist(const APlaylist: IMediaPlaylist; const AURL: String; const ASettings: TMediaPlaylistSettings;
  AProgress: TMediaProgressCallback; const AToken: IMediaCancellationToken; AEvents: TMediaEvents): TMediaConversionResult;
var
  Scope: TMediaEventScope;
begin
  Scope:=TMediaEventScope.Create('Send playlist', AEvents, AProgress);
  try
    try
      Result:=TFFmpeg.Media.Internal.Playlist.SendPlaylist(APlaylist, AURL, ASettings, Scope.Callback, AToken);
    except
      Scope.Fail;
      raise;
    end;
    Scope.Complete;
  finally
    Scope.Free;
  end;
end;

class function TMediaLive.SendPlaylistTo(const APlaylist: IMediaPlaylist; const ADestinations: IMediaDestinations;
  const ASettings: TMediaPlaylistSettings; AProgress: TMediaProgressCallback; const AToken: IMediaCancellationToken;
  AEvents: TMediaEvents): TMediaConversionResult;
var
  Settings: TMediaPlaylistSettings;
  Convert: TMediaAVConvertSettings;
  Output: TMediaWriterSettings;
  Network: TMediaNetworkSettings;
begin
  if NOT Assigned(ADestinations) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Send playlist', 'Destinations are required');
  Settings:=ASettings;
  Convert:=Settings.Convert;
  Output:=Convert.Output;
  Network:=Output.Network;
  if NOT Network.Enabled then
    Network:=TMediaNetworkSettings.Live;
  Network.Destinations:=ADestinations;
  Output.Network:=Network;
  Convert.Output:=Output;
  Settings.Convert:=Convert;
  Result:=SendPlaylist(APlaylist, '', Settings, AProgress, AToken, AEvents);
end;

class function TMediaLive.RelaySettings: TMediaRemuxSettings;
var
  Network: TMediaNetworkSettings;
begin
  Result:=TMediaRemuxSettings.Default;
  Result.Input:=TMediaInputSettings.Live;
  Network:=TMediaNetworkSettings.Live;
  Network.LiveSource:=True;
  Result.Network:=Network;
end;

class function TMediaLive.Relay(const ASourceURL: String; const ADestinations: IMediaDestinations; const ASettings: TMediaRemuxSettings;
  AProgress: TMediaProgressCallback; const AToken: IMediaCancellationToken; AEvents: TMediaEvents): TMediaRemuxResult;
var
  Settings: TMediaRemuxSettings;
  Network: TMediaNetworkSettings;
begin
  if NOT Assigned(ADestinations) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Relay', 'Destinations are required');
  Settings:=ASettings;
  Network:=Settings.Network;
  if NOT Network.Enabled then
    Network:=RelaySettings.Network;
  Network.Destinations:=ADestinations;
  Settings.Network:=Network;
  Result:=TMediaRemux.CopyURL(ASourceURL, '', Settings, AProgress, AToken, AEvents);
end;

end.
