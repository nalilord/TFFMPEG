unit TFFmpeg.Media.Remux;

interface

uses
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Network,
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Events,
  TFFmpeg.Media.Convert;

type
  TMediaKinds = set of TMediaKind;
  TMediaStreamIndexes = Array of Integer;

  // What to do with automatically selected streams the container cannot hold.
  // Explicitly listed streams always fail. The result lists every skipped stream.
  TMediaUnsupportedStreams = (
    musSkipAuxiliary, // Skip subtitles, attachments, data and cover art; fail for audio/video.
    musSkipAll,
    musFail);

  TMediaRemuxSettings = record
  private
    FInput: TMediaInputSettings;
    FMuxerName: String;
    FKinds: TMediaKinds;
    FStreamIndexes: TMediaStreamIndexes;
    FUnsupportedStreams: TMediaUnsupportedStreams;
    FStart: TMediaTime;
    FDuration: TMediaTime;
    FMetadataPolicy: TMediaMetadataPolicy;
    FMetadata: TMediaMetadata;
    FCopyChapters: Boolean;
    FChapters: TMediaChapters;
    FOverwrite: Boolean;
    FOptions: TMediaOptions;
    FProgressIntervalMilliseconds: Cardinal;
    FNetwork: TMediaNetworkSettings;
    function GetChapters: TMediaChapters;
    procedure SetChapters(const AValue: TMediaChapters);
    function GetStreamIndexes: TMediaStreamIndexes;
    procedure SetStreamIndexes(const AValue: TMediaStreamIndexes);
    function GetMetadata: TMediaMetadata;
    procedure SetMetadata(const AValue: TMediaMetadata);
    function GetOptions: TMediaOptions;
    procedure SetOptions(const AValue: TMediaOptions);
  public
    // Whole file, every stream, container chosen by the destination extension.
    class function Default: TMediaRemuxSettings; static;
    class function Range(const AStart, ADuration: TMediaTime): TMediaRemuxSettings; static;
    class function AudioOnly: TMediaRemuxSettings; static;
    procedure Validate;
    // The timeout applies to each open, read, write and finalize step.
    property Input: TMediaInputSettings read FInput write FInput;
    // Empty selects a muxer from the destination extension.
    property MuxerName: String read FMuxerName write FMuxerName;
    // Kinds is ignored when StreamIndexes lists explicit source streams, which
    // are then written in the given order.
    property Kinds: TMediaKinds read FKinds write FKinds;
    property StreamIndexes: TMediaStreamIndexes read GetStreamIndexes write SetStreamIndexes;
    property UnsupportedStreams: TMediaUnsupportedStreams read FUnsupportedStreams write FUnsupportedStreams;
    // Relative to the presentation start; unknown copies from the beginning.
    // Copied video can only start at a keyframe: output begins at the last one at
    // or before Start and reports it as ActualStart.
    property Start: TMediaTime read FStart write FStart;
    // Measured from Start, not ActualStart; unknown copies to the end. Trailing
    // video frames needed to decode the final ones may extend slightly past it.
    property Duration: TMediaTime read FDuration write FDuration;
    // Stream tags such as the language are always kept.
    property MetadataPolicy: TMediaMetadataPolicy read FMetadataPolicy write FMetadataPolicy;
    property Metadata: TMediaMetadata read GetMetadata write SetMetadata;
    // Once enabled, the destination is an address; an empty MuxerName then selects
    // the container that suits the protocol.
    property Network: TMediaNetworkSettings read FNetwork write FNetwork;
    property CopyChapters: Boolean read FCopyChapters write FCopyChapters;
    // Written instead of the source's chapters unless empty; output times.
    property Chapters: TMediaChapters read GetChapters write SetChapters;
    property Overwrite: Boolean read FOverwrite write FOverwrite;
    // Muxer options, for example movflags=+faststart.
    property Options: TMediaOptions read GetOptions write SetOptions;
    property ProgressIntervalMilliseconds: Cardinal read FProgressIntervalMilliseconds write FProgressIntervalMilliseconds;
  end;

  TMediaRemuxStream = record
  private
    FSourceIndex: Integer;
    FOutputIndex: Integer;
    FKind: TMediaKind;
    FCodecName: String;
    FPackets: Int64;
    FBytes: Int64;
    FSkipReason: String;
  public
    property SourceIndex: Integer read FSourceIndex write FSourceIndex;
    // -1 for a skipped stream.
    property OutputIndex: Integer read FOutputIndex write FOutputIndex;
    property Kind: TMediaKind read FKind write FKind;
    property CodecName: String read FCodecName write FCodecName;
    property Packets: Int64 read FPackets write FPackets;
    property Bytes: Int64 read FBytes write FBytes;
    property SkipReason: String read FSkipReason write FSkipReason;
  end;
  TMediaRemuxStreams = Array of TMediaRemuxStream;

  TMediaRemuxResult = record
  private
    FMuxerName: String;
    FRequestedStart: TMediaTime;
    FActualStart: TMediaTime;
    FDuration: TMediaTime;
    FStreams: TMediaRemuxStreams;
    FSkippedStreams: TMediaRemuxStreams;
    FPackets: Int64;
    FBytes: Int64;
    FAdjustedTimestamps: Int64;
    FElapsedMilliseconds: UInt64;
  public
    property MuxerName: String read FMuxerName write FMuxerName;
    property RequestedStart: TMediaTime read FRequestedStart write FRequestedStart;
    property ActualStart: TMediaTime read FActualStart write FActualStart;
    property Duration: TMediaTime read FDuration write FDuration;
    property Streams: TMediaRemuxStreams read FStreams write FStreams;
    property SkippedStreams: TMediaRemuxStreams read FSkippedStreams write FSkippedStreams;
    property Packets: Int64 read FPackets write FPackets;
    property Bytes: Int64 read FBytes write FBytes;
    // Packets whose non-increasing source decode time was moved forward.
    property AdjustedTimestamps: Int64 read FAdjustedTimestamps write FAdjustedTimestamps;
    property ElapsedMilliseconds: UInt64 read FElapsedMilliseconds write FElapsedMilliseconds;
  end;

  TMediaRemux = class sealed
  public
    class function CopyFile(const ASource, ADestination: String; const ASettings: TMediaRemuxSettings;
      AProgress: TMediaProgressCallback = nil; const AToken: IMediaCancellationToken = nil;
      AEvents: TMediaEvents = nil): TMediaRemuxResult; static;
    // From any address that TMediaReader.OpenURL takes. A live source is recorded
    // until it ends, Duration is reached or Input.Network.StopToken stops it.
    class function CopyURL(const AURL, ADestination: String; const ASettings: TMediaRemuxSettings;
      AProgress: TMediaProgressCallback = nil; const AToken: IMediaCancellationToken = nil;
      AEvents: TMediaEvents = nil): TMediaRemuxResult; static;
  end;

implementation

uses
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Internal.Chapters,
  TFFmpeg.Media.Internal.Events,
  TFFmpeg.Media.Internal.Remux;

class function TMediaRemuxSettings.Default: TMediaRemuxSettings;
begin
  Result:=System.Default(TMediaRemuxSettings);
  Result.FInput:=TMediaInputSettings.Default;
  Result.FKinds:=[Low(TMediaKind)..High(TMediaKind)];
  Result.FMetadataPolicy:=mmpCopyContainerText;
  Result.FCopyChapters:=True;
  Result.FProgressIntervalMilliseconds:=100;
end;

class function TMediaRemuxSettings.Range(const AStart, ADuration: TMediaTime): TMediaRemuxSettings;
begin
  Result:=TMediaRemuxSettings.Default;
  Result.FStart:=AStart;
  Result.FDuration:=ADuration;
end;

class function TMediaRemuxSettings.AudioOnly: TMediaRemuxSettings;
begin
  Result:=TMediaRemuxSettings.Default;
  Result.FKinds:=[mkAudio];
end;

procedure TMediaRemuxSettings.Validate;
var
  I, J: Integer;
begin
  ValidateChapters(FChapters);
  FInput.Validate;
  FNetwork.Validate;
  if Pos(#0, FMuxerName) > 0 then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Remux', 'Muxer name must not contain NUL');
  if (Length(FStreamIndexes) = 0) AND (FKinds = []) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Remux', 'Select at least one stream kind or index');
  for I:=0 to Length(FStreamIndexes) - 1 do
  begin
    if FStreamIndexes[I] < 0 then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Remux', 'Stream indexes must be nonnegative');
    for J:=0 to I - 1 do
      if FStreamIndexes[J] = FStreamIndexes[I] then
        raise EFFmpegMediaError.Create(mecInvalidSettings, 'Remux', 'Stream indexes must be distinct');
  end;
  if (FStart.Valid AND (FStart.Microseconds < 0)) OR (FDuration.Valid AND (FDuration.Microseconds <= 0)) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Remux', 'A nonnegative start and positive duration are required');
  if FStart.Valid AND FDuration.Valid AND (FDuration.Microseconds > High(Int64) DIV 4 - FStart.Microseconds) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Remux', 'Requested range overflows');
  if NOT (FMetadataPolicy IN [mmpStripSource, mmpCopyContainerText]) OR
    NOT (FUnsupportedStreams IN [musSkipAuxiliary, musSkipAll, musFail]) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Remux', 'Unsupported metadata or stream policy');
  for I:=0 to Length(FOptions) - 1 do
    if FOptions[I].Scope <> mosMuxer then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Remux', 'Only muxer options apply; set demuxer options on Input');
end;

function TMediaRemuxSettings.GetChapters: TMediaChapters;
begin
  Result:=Copy(FChapters);
end;

procedure TMediaRemuxSettings.SetChapters(const AValue: TMediaChapters);
begin
  FChapters:=Copy(AValue);
end;

function TMediaRemuxSettings.GetStreamIndexes: TMediaStreamIndexes;
begin
  Result:=Copy(FStreamIndexes);
end;

procedure TMediaRemuxSettings.SetStreamIndexes(const AValue: TMediaStreamIndexes);
begin
  FStreamIndexes:=Copy(AValue);
end;

function TMediaRemuxSettings.GetMetadata: TMediaMetadata;
begin
  Result:=Copy(FMetadata);
end;

procedure TMediaRemuxSettings.SetMetadata(const AValue: TMediaMetadata);
begin
  FMetadata:=Copy(AValue);
end;

function TMediaRemuxSettings.GetOptions: TMediaOptions;
begin
  Result:=Copy(FOptions);
end;

procedure TMediaRemuxSettings.SetOptions(const AValue: TMediaOptions);
begin
  FOptions:=Copy(AValue);
end;

function Run(const AOperation, ASource, ADestination: String; AUseURL: Boolean; const ASettings: TMediaRemuxSettings;
  AProgress: TMediaProgressCallback; const AToken: IMediaCancellationToken; AEvents: TMediaEvents): TMediaRemuxResult;
var
  Scope: TMediaEventScope;
begin
  Scope:=TMediaEventScope.Create(AOperation, AEvents, AProgress);
  try
    try
      Result:=RemuxInput(ASource, ADestination, AUseURL, ASettings, Scope.Callback, AToken);
    except
      Scope.Fail;
      raise;
    end;
    Scope.Complete;
  finally
    Scope.Free;
  end;
end;

class function TMediaRemux.CopyFile(const ASource, ADestination: String; const ASettings: TMediaRemuxSettings;
  AProgress: TMediaProgressCallback; const AToken: IMediaCancellationToken; AEvents: TMediaEvents): TMediaRemuxResult;
begin
  Result:=Run('Remux file', ASource, ADestination, False, ASettings, AProgress, AToken, AEvents);
end;

class function TMediaRemux.CopyURL(const AURL, ADestination: String; const ASettings: TMediaRemuxSettings;
  AProgress: TMediaProgressCallback; const AToken: IMediaCancellationToken; AEvents: TMediaEvents): TMediaRemuxResult;
begin
  Result:=Run('Remux URL', AURL, ADestination, True, ASettings, AProgress, AToken, AEvents);
end;

end.
