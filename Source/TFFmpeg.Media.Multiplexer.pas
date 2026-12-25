unit TFFmpeg.Media.Multiplexer;

interface

uses
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Streams,
  TFFmpeg.Media.Network,
  TFFmpeg.Media.Writer,
  TFFmpeg.Media.Packets,
  TFFmpeg.Media.Encoder;

type
  TMediaContainerFormat = (mcfMP4, mcfMOV, mcfMatroska, mcfWebM, mcfMPEGTS, mcfAVI, mcfFLV, mcfMXF, mcfOgg);

  TMediaTrackFlag = (mtfDefault, mtfForced, mtfOriginal, mtfDub, mtfCommentary, mtfHearingImpaired, mtfVisualImpaired, mtfCleanEffects);
  TMediaTrackFlags = set of TMediaTrackFlag;

  TMediaServiceType = (mstDefault, mstDigitalTV, mstDigitalRadio, mstTeletext, mstAdvancedRadio, mstMPEG2HDTV, mstAdvancedSDTV,
    mstAdvancedHDTV, mstHEVCHDTV);
  // DVB is System B, ATSC is System A; they signal AC-3 audio differently.
  TMediaBroadcastStandard = (mbsATSC, mbsDVB);

  // MPEG-TS only. Zero keeps the FFmpeg default of a value.
  TMediaBroadcastSettings = record
  private
    FTransportStreamID: Integer;
    FNetworkID: Integer;
    FNetworkName: String;
    FServiceType: TMediaServiceType;
    FStandard: TMediaBroadcastStandard;
    FMuxRate: Int64;
    FSendAheadMilliseconds: Integer;
    FPCRIntervalMilliseconds: Integer;
    FPATIntervalMilliseconds: Integer;
    FSDTIntervalMilliseconds: Integer;
    FNITIntervalMilliseconds: Integer;
    FNetworkTable: Boolean;
    FFirstPMTPID: Integer;
    FFirstTrackPID: Integer;
    FTablesVersion: Integer;
    FTablesAtPictures: Boolean;
  public
    // DVB signalling with a network table.
    class function DVB(ATransportStreamID, ANetworkID: Integer; const ANetworkName: String): TMediaBroadcastSettings; static;
    property TransportStreamID: Integer read FTransportStreamID write FTransportStreamID;
    // The original network ID.
    property NetworkID: Integer read FNetworkID write FNetworkID;
    property NetworkName: String read FNetworkName write FNetworkName;
    // Applies to every program.
    property ServiceType: TMediaServiceType read FServiceType write FServiceType;
    property Standard: TMediaBroadcastStandard read FStandard write FStandard;
    // Constant total bits per second, filled up with null packets. Must exceed the
    // peak of all tracks together. Zero writes a variable rate.
    property MuxRate: Int64 read FMuxRate write FMuxRate;
    // How long before its decode time data is sent, and so how much a receiver
    // buffers. A constant rate needs enough to carry the largest pictures. Zero
    // means 700 ms.
    property SendAheadMilliseconds: Integer read FSendAheadMilliseconds write FSendAheadMilliseconds;
    property PCRIntervalMilliseconds: Integer read FPCRIntervalMilliseconds write FPCRIntervalMilliseconds;
    // Longest gap between program association and program map tables; they are also
    // sent at keyframes.
    property PATIntervalMilliseconds: Integer read FPATIntervalMilliseconds write FPATIntervalMilliseconds;
    property SDTIntervalMilliseconds: Integer read FSDTIntervalMilliseconds write FSDTIntervalMilliseconds;
    property NITIntervalMilliseconds: Integer read FNITIntervalMilliseconds write FNITIntervalMilliseconds;
    property NetworkTable: Boolean read FNetworkTable write FNetworkTable;
    // Program map tables use consecutive PIDs from here, in program order.
    property FirstPMTPID: Integer read FFirstPMTPID write FFirstPMTPID;
    // Tracks without their own PID use this value plus their index.
    property FirstTrackPID: Integer read FFirstTrackPID write FFirstTrackPID;
    property TablesVersion: Integer read FTablesVersion write FTablesVersion;
    // Repeats PAT and PMT before every video picture, for the fastest tuning.
    property TablesAtPictures: Boolean read FTablesAtPictures write FTablesAtPictures;
  end;

  TMediaMultiplexerSettings = record
  private
    FContainer: TMediaContainerFormat;
    FMuxerName: String;
    FOverwrite: Boolean;
    FTimeoutMilliseconds: Cardinal;
    FMetadata: TMediaMetadata;
    FOptions: TMediaOptions;
    FBroadcast: TMediaBroadcastSettings;
    FNetwork: TMediaNetworkSettings;
    function GetMetadata: TMediaMetadata;
    procedure SetMetadata(const AValue: TMediaMetadata);
    function GetOptions: TMediaOptions;
    procedure SetOptions(const AValue: TMediaOptions);
  public
    class function Create(AContainer: TMediaContainerFormat): TMediaMultiplexerSettings; static;
    procedure Validate;
    // FFmpeg name actually used: the override, or the container's own.
    function EffectiveMuxerName: String;
    property Container: TMediaContainerFormat read FContainer write FContainer;
    // Any other FFmpeg muxer by name; replaces Container.
    property MuxerName: String read FMuxerName write FMuxerName;
    property Overwrite: Boolean read FOverwrite write FOverwrite;
    property TimeoutMilliseconds: Cardinal read FTimeoutMilliseconds write FTimeoutMilliseconds;
    property Metadata: TMediaMetadata read GetMetadata write SetMetadata;
    // Raw muxer options, for everything without a property.
    property Options: TMediaOptions read GetOptions write SetOptions;
    property Broadcast: TMediaBroadcastSettings read FBroadcast write FBroadcast;
    // Only for CreateURL.
    property Network: TMediaNetworkSettings read FNetwork write FNetwork;
  end;

  TMediaTrackSettings = record
  private
    FPID: Integer;
    FLanguage: String;
    FTitle: String;
    FFlags: TMediaTrackFlags;
    FTimeOffset: TMediaTime;
    FMetadata: TMediaMetadata;
    function GetMetadata: TMediaMetadata;
    procedure SetMetadata(const AValue: TMediaMetadata);
  public
    class function Create(const ALanguage: String = ''; const ATitle: String = ''; APID: Integer = 0): TMediaTrackSettings; static;
    // Packet identifier in MPEG-TS, 16 to 8186. Zero assigns one.
    property PID: Integer read FPID write FPID;
    // Three-letter ISO 639-2 code, such as eng or deu.
    property Language: String read FLanguage write FLanguage;
    property Title: String read FTitle write FTitle;
    property Flags: TMediaTrackFlags read FFlags write FFlags;
    // Added to all packet times, to align tracks from different sources.
    property TimeOffset: TMediaTime read FTimeOffset write FTimeOffset;
    property Metadata: TMediaMetadata read GetMetadata write SetMetadata;
  end;

  // Accepts packets in decode order. Usable as an encoder's sink.
  IMediaTrack = interface(IMediaPacketSink)
    ['{2C7E9A15-6D3B-4F0E-9B8A-5E4D1C0F7A99}']
    function GetIndex: Integer;
    function GetFormat: IMediaTrackFormat;
    function GetPacketCount: Int64;
    property Index: Integer read GetIndex;
    property Format: IMediaTrackFormat read GetFormat;
    property PacketCount: Int64 read GetPacketCount;
  end;

  // A group of tracks: one television or radio service in MPEG-TS.
  IMediaProgram = interface
    ['{9E1B4D70-8F2A-4C6D-A3E5-0B7C6F5D4EAA}']
    function GetServiceID: Integer;
    // Connects the encoder to the new track.
    function AddTrack(const AEncoder: IMediaEncoder; APID: Integer = 0; const ALanguage: String = ''): IMediaTrack; overload;
    function AddTrack(const AEncoder: IMediaEncoder; const ASettings: TMediaTrackSettings): IMediaTrack; overload;
    function AddTrack(const AFormat: IMediaTrackFormat; APID: Integer = 0; const ALanguage: String = ''): IMediaTrack; overload;
    function AddTrack(const AFormat: IMediaTrackFormat; const ASettings: TMediaTrackSettings): IMediaTrack; overload;
    property ServiceID: Integer read GetServiceID;
  end;

  // Thread-confined. Add all programs and tracks, then submit packets; tracks are
  // interleaved by time, so submit them roughly in parallel. Finish the encoders
  // first and the multiplexer last. Without Finish no file is published.
  IMediaMultiplexer = interface
    ['{4F8D2B6C-0A5E-4917-8C3D-6E9F1A7B5CBB}']
    function GetState: TMediaWriterState;
    function GetConnected: Boolean;
    // MPEG-TS only. Once a program exists, every track must belong to one.
    function AddProgram(AServiceID: Integer; const AName: String = ''; const AProvider: String = ''): IMediaProgram;
    // Connects the encoder to the new track.
    function AddTrack(const AEncoder: IMediaEncoder): IMediaTrack; overload;
    function AddTrack(const AEncoder: IMediaEncoder; const ASettings: TMediaTrackSettings): IMediaTrack; overload;
    function AddTrack(const AFormat: IMediaTrackFormat): IMediaTrack; overload;
    function AddTrack(const AFormat: IMediaTrackFormat; const ASettings: TMediaTrackSettings): IMediaTrack; overload;
    // Optional; the first packet starts the output as well.
    procedure Start;
    procedure Finish;
    procedure Abort;
    property State: TMediaWriterState read GetState;
    // False before the start, after the end and while a lost connection is being
    // restored; packets are then dropped or, unless sent in real time, wait.
    property Connected: Boolean read GetConnected;
  end;

  TMediaMultiplexer = class sealed
  public
    class function CreateFile(const AFilename: String; AContainer: TMediaContainerFormat): IMediaMultiplexer; overload; static;
    class function CreateFile(const AFilename: String; const ASettings: TMediaMultiplexerSettings;
      const AToken: IMediaCancellationToken = nil): IMediaMultiplexer; overload; static;
    class function CreateStream(const AStream: IMediaOutputStream; const ASettings: TMediaMultiplexerSettings;
      const AToken: IMediaCancellationToken = nil): IMediaMultiplexer; static;
    // udp, rtp, srt, tcp, rtmp, rtmps, http or https. Packets are sent as fast as
    // they are submitted unless ASettings.Network is set to real time.
    class function CreateURL(const AURL: String; const ASettings: TMediaMultiplexerSettings;
      const AToken: IMediaCancellationToken = nil): IMediaMultiplexer; static;
  end;

implementation

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Internal.Multiplexer;

class function TMediaBroadcastSettings.DVB(ATransportStreamID, ANetworkID: Integer; const ANetworkName: String): TMediaBroadcastSettings;
begin
  Result:=Default(TMediaBroadcastSettings);
  Result.FStandard:=mbsDVB;
  Result.FTransportStreamID:=ATransportStreamID;
  Result.FNetworkID:=ANetworkID;
  Result.FNetworkName:=ANetworkName;
  Result.FNetworkTable:=True;
end;

class function TMediaMultiplexerSettings.Create(AContainer: TMediaContainerFormat): TMediaMultiplexerSettings;
begin
  Result:=Default(TMediaMultiplexerSettings);
  Result.FContainer:=AContainer;
end;

function TMediaMultiplexerSettings.EffectiveMuxerName: String;
const
  NAMES: Array[TMediaContainerFormat] of String = ('mp4', 'mov', 'matroska', 'webm', 'mpegts', 'avi', 'flv', 'mxf', 'ogg');
begin
  Result:=FMuxerName;
  if Result = '' then
    Result:=NAMES[FContainer];
end;

function TMediaMultiplexerSettings.GetMetadata: TMediaMetadata;
begin
  Result:=Copy(FMetadata);
end;

procedure TMediaMultiplexerSettings.SetMetadata(const AValue: TMediaMetadata);
begin
  FMetadata:=Copy(AValue);
end;

function TMediaMultiplexerSettings.GetOptions: TMediaOptions;
begin
  Result:=Copy(FOptions);
end;

procedure TMediaMultiplexerSettings.SetOptions(const AValue: TMediaOptions);
begin
  FOptions:=Copy(AValue);
end;

procedure RequireRange(AValue, AMinimum, AMaximum: Int64; const AName: String);
begin
  if (AValue <> 0) AND ((AValue < AMinimum) OR (AValue > AMaximum)) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Multiplexer settings', AName + ' must be zero or ' + IntToStr(AMinimum) + ' to ' +
      IntToStr(AMaximum));
end;

procedure TMediaMultiplexerSettings.Validate;
var
  I: Integer;
begin
  FNetwork.Validate;
  for I:=0 to Length(FOptions) - 1 do
    if (FOptions[I].Scope <> mosMuxer) OR (FOptions[I].Key = '') OR (Pos(#0, FOptions[I].Key + FOptions[I].Value) > 0) then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Multiplexer settings', 'Options require muxer scope and names without NUL');
  for I:=0 to Length(FMetadata) - 1 do
    if (FMetadata[I].Key = '') OR (Pos(#0, FMetadata[I].Key + FMetadata[I].Value) > 0) then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Multiplexer settings', 'Metadata requires names and values without NUL');
  RequireRange(FBroadcast.TransportStreamID, 1, $FFFF, 'Transport stream ID');
  RequireRange(FBroadcast.NetworkID, 1, $FFFF, 'Network ID');
  RequireRange(FBroadcast.MuxRate, 10000, High(Integer), 'Mux rate');
  RequireRange(FBroadcast.SendAheadMilliseconds, 1, 10000, 'Send-ahead time');
  RequireRange(FBroadcast.PCRIntervalMilliseconds, 1, 1000, 'PCR interval');
  RequireRange(FBroadcast.PATIntervalMilliseconds, 1, 60000, 'PAT interval');
  RequireRange(FBroadcast.SDTIntervalMilliseconds, 1, 60000, 'SDT interval');
  RequireRange(FBroadcast.NITIntervalMilliseconds, 1, 60000, 'NIT interval');
  RequireRange(FBroadcast.FirstPMTPID, $20, $1FFA, 'First PMT PID');
  RequireRange(FBroadcast.FirstTrackPID, $20, $1FFA, 'First track PID');
  RequireRange(FBroadcast.TablesVersion, 1, 31, 'Tables version');
end;

class function TMediaTrackSettings.Create(const ALanguage, ATitle: String; APID: Integer): TMediaTrackSettings;
begin
  Result:=Default(TMediaTrackSettings);
  Result.FLanguage:=ALanguage;
  Result.FTitle:=ATitle;
  Result.FPID:=APID;
end;

function TMediaTrackSettings.GetMetadata: TMediaMetadata;
begin
  Result:=Copy(FMetadata);
end;

procedure TMediaTrackSettings.SetMetadata(const AValue: TMediaMetadata);
begin
  FMetadata:=Copy(AValue);
end;

class function TMediaMultiplexer.CreateFile(const AFilename: String; AContainer: TMediaContainerFormat): IMediaMultiplexer;
begin
  Result:=CreateFile(AFilename, TMediaMultiplexerSettings.Create(AContainer));
end;

class function TMediaMultiplexer.CreateFile(const AFilename: String; const ASettings: TMediaMultiplexerSettings;
  const AToken: IMediaCancellationToken): IMediaMultiplexer;
begin
  Result:=OpenMultiplexer(motFile, AFilename, nil, ASettings, AToken);
end;

class function TMediaMultiplexer.CreateStream(const AStream: IMediaOutputStream; const ASettings: TMediaMultiplexerSettings;
  const AToken: IMediaCancellationToken): IMediaMultiplexer;
begin
  Result:=OpenMultiplexer(motStream, '', AStream, ASettings, AToken);
end;

class function TMediaMultiplexer.CreateURL(const AURL: String; const ASettings: TMediaMultiplexerSettings;
  const AToken: IMediaCancellationToken): IMediaMultiplexer;
begin
  Result:=OpenMultiplexer(motURL, AURL, nil, ASettings, AToken);
end;

end.
