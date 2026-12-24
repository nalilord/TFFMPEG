unit TFFmpeg.Media.Internal.Tracks;

interface

uses
  libavcodec_packet,
  libavformat,
  TFFmpeg.Input,
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Filters,
  TFFmpeg.Media.Reader,
  TFFmpeg.Media.Tracks,
  TFFmpeg.Media.Writer,
  TFFmpeg.Media.Internal.Native,
  TFFmpeg.Media.Internal.Subtitles,
  TFFmpeg.Media.Internal.Writer;

type
  TMediaExtraFeed = class;

  // One further track of the output.
  TMediaExtraOutput = class
  private
    FWriter: IMediaWriter;
    FTracks: IMediaTrackOutput;
    FIndex: Integer;
  public
    constructor Create(const AWriter: IMediaWriter);
    procedure Start;
    procedure Write(APacket: PAVPacket);
    property Tracks: IMediaTrackOutput read FTracks;
    property Index: Integer read FIndex write FIndex;
  end;

  TMediaExtraInfo = record
    Stream: TMediaStreamInfo;
    Language: String;
    Disposition: Integer;
  end;

  // Implemented by internal readers that bring their own further tracks.
  IMediaExtraSource = interface
    ['{0E7B4C5D-3F0A-4B62-8D43-92C1A6E5F718}']
    function ExtraSoundCount: Integer;
    function ExtraSubtitleCount: Integer;
    function ExtraSound(AIndex: Integer): TMediaExtraInfo;
    function ExtraSubtitle(AIndex: Integer): TMediaExtraInfo;
    // In the time of the main reader. It may return mrsTimedOut, meaning that
    // the main reader has to go on first.
    function OpenExtraSound(AIndex, ARate, AChannels: Integer): IMediaReader;
    // Adds the track and returns its source.
    function OpenExtraSubtitle(AIndex: Integer; const AWriter: IMediaWriter; ASpeed: Double; AOperation: TMediaOperation;
      out AOutput: Integer; out ACopied: Boolean): TMediaExtraFeed;
    procedure AddExtraFonts(const AOutput: IMediaTrackOutput; AOperation: TMediaOperation);
  end;

  // What the conversion asks for besides its main picture and sound.
  TMediaExtraPlan = record
    // Empty when the application supplied the reader.
    Source: String;
    UseURL: Boolean;
    Input: TMediaInputSettings;
    AudioTracks: TMediaTrackSelection;
    SubtitleTracks: TMediaTrackSelection;
    SubtitleFiles: TMediaSubtitleFiles;
    BurnIn: TMediaBurnIn;
    CopyAudio: Boolean;
    AudioFilters: TMediaAudioFilters;
    // The range is measured in the source.
    Start: TMediaTime;
    Duration: TMediaTime;
    Speed: Double;
    // Replaces the track selections; nil without.
    Joined: IMediaExtraSource;
    TimeoutMilliseconds: Cardinal;
    function NeedsSource: Boolean;
  end;

  TMediaExtraFeeds = Array of TMediaExtraFeed;

  // The additional tracks of one conversion. They are read independently of the
  // main tracks and kept slightly ahead of them.
  TMediaExtraTracks = class
  private
    FPlan: TMediaExtraPlan;
    FToken: IMediaCancellationToken;
    FOperation: TMediaOperation;
    FInput: TFFmpegInput;
    FInfo: TMediaInfo;
    FMainAudio: Integer;
    FAudio: TMediaTrackIndexes;
    FSubtitles: TMediaTrackIndexes;
    FBurn: TMediaBurnFiles;
    FFeeds: TMediaExtraFeeds;
    FTracks: TMediaConvertedTracks;
    FWriter: IMediaWriter;
    function Explicit(const ASelection: TMediaTrackSelection): Boolean;
    function Select(const ASelection: TMediaTrackSelection; AKind: TMediaKind): TMediaTrackIndexes;
    procedure Report(AKind: TMediaKind; AAction: TMediaTrackAction; ASource, AOutput: Integer;
      const AFilename, ACodec, ALanguage, AReason: String);
    procedure Skip(const AStream: TMediaStreamInfo; AExplicit: Boolean; const AReason: String);
    procedure AddFeed(AFeed: TMediaExtraFeed);
    procedure OpenAudio(AOrigin: Int64; const ATotal: TMediaTime; const AEncoding: TMediaAudioEncoding);
    procedure OpenSubtitles(AOrigin: Int64);
    procedure OpenSubtitleFiles;
    procedure OpenJoined(const ATotal: TMediaTime; const AEncoding: TMediaAudioEncoding);
    procedure AddFonts;
  public
    constructor Create(const APlan: TMediaExtraPlan; const AToken: IMediaCancellationToken);
    destructor Destroy; override;
    // The selected sound tracks begin with the main one, unless it is given.
    function ChooseMainAudio(ARequested: Integer): Integer;
    // Valid until this object is freed. The origin is the source's presentation start.
    function BurnFilter(const AOrigin: TMediaTime): TMediaVideoFilter;
    // Before the writer starts. The encoding serves tracks that cannot be copied.
    procedure Open(const AWriter: IMediaWriter; const AInfo: TMediaInfo; AVideo, AAudio: Integer; const AOrigin, ATotal: TMediaTime;
      const AEncoding: TMediaAudioEncoding; AKeepTitles: Boolean);
    // Output time that the main tracks have reached.
    procedure Advance(const ATime: TMediaTime);
    procedure Finish;
    property Tracks: TMediaConvertedTracks read FTracks;
  end;

  // Delivers one or several tracks in the order of their source.
  TMediaExtraFeed = class
  public
    // Microseconds in the output.
    procedure Advance(ATime: Int64); virtual; abstract;
    // Where it goes on; the highest value at the end.
    function NextTime: Int64; virtual; abstract;
    // The main tracks have ended.
    procedure Conclude; virtual;
    procedure Finish; virtual; abstract;
  end;

implementation

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  FFTypes,
  libavcodec,
  libavcodec_codec_defs,
  libavcodec_codec_id,
  libavfilter,
  libavutil,
  libavutil_dict,
  libavutil_error,
  libavutil_mathematics,
  libavutil_rational,
  TFFmpeg.Utils,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Events,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Internal.Encoder,
  TFFmpeg.Media.Internal.Events,
  TFFmpeg.Media.Internal.Files,
  TFFmpeg.Media.Internal.Filters,
  TFFmpeg.Media.Internal.Ranges,
  TFFmpeg.Media.Internal.Reader;

const
  // Keeps the tracks of the file interleaved.
  LEAD = 500000;

type
  TPacketRoute = record
    Output: TMediaExtraOutput;
    // Nil copies the packets with a shift.
    Subtitle: TMediaSubtitleTrack;
    Shift: Int64;
    LastDTS: Int64;
  end;

  // Copied sound and all subtitles of one file.
  TPacketFeed = class(TMediaExtraFeed)
  private
    FOwned: TFFmpegInput;
    FInput: TFFmpegInput;
    FOperation: TMediaOperation;
    FMap: TMediaTimeMap;
    FPacket: PAVPacket;
    FHeld: Boolean;
    FEnded: Boolean;
    FRoutes: Array of TPacketRoute;
    function PacketTime: Int64;
    procedure Fill;
    procedure Submit;
  public
    // AOwned may be the same input or nil.
    constructor Create(AInput, AOwned: TFFmpegInput; const AMap: TMediaTimeMap; AOperation: TMediaOperation);
    destructor Destroy; override;
    function AddSubtitle(AStreamIndex: Integer; ACodec: TAVCodecID; const AWriter: IMediaWriter): Integer;
    function AddCopy(AStreamIndex: Integer; const AWriter: IMediaWriter): Integer;
    procedure Prepare;
    procedure Advance(ATime: Int64); override;
    function NextTime: Int64; override;
    procedure Finish; override;
  end;

  // One converted sound track.
  TAudioFeed = class(TMediaExtraFeed)
  private
    FReader: IMediaReader;
    FSource: IMediaReader;
    FRange: TMediaAudioRange;
    FOperation: TMediaOperation;
    FCore: TMediaEncoderCore;
    FOutput: TMediaExtraOutput;
    FTime: Int64;
    FEnded: Boolean;
    FFillStart: Boolean;
    // The reader depends on the progress of the main tracks.
    FFollows: Boolean;
    FConcluded: Boolean;
    procedure Submit(const ABuffer: IMediaAudioBuffer);
  public
    constructor Create(const APlan: TMediaExtraPlan; const AStream: TMediaStreamInfo; AOrigin: Int64; const ATotal: TMediaTime;
      const AEncoding: TMediaAudioEncoding; const AWriter: IMediaWriter; AOperation: TMediaOperation; const AToken: IMediaCancellationToken;
      AJoined: Integer = -1);
    destructor Destroy; override;
    procedure Advance(ATime: Int64); override;
    function NextTime: Int64; override;
    procedure Conclude; override;
    procedure Finish; override;
  end;

procedure CheckNative(ACode: Integer; ACategory: TMediaErrorCategory; const AOperation: String);
begin
  if ACode < 0 then
    raise EFFmpegMediaError.Create(ACategory, AOperation, FFmpegErrorText(ACode), ACode);
end;

function Microseconds: TAVRational;
begin
  Result.num:=1;
  Result.den:=1000000;
end;

function StreamTag(const AStream: TMediaStreamInfo; const AKey: String): String;
var
  Metadata: TMediaMetadata;
  I: Integer;
begin
  Result:='';
  Metadata:=AStream.Metadata;
  for I:=0 to Length(Metadata) - 1 do
    if SameText(Metadata[I].Key, AKey) then
      Result:=Metadata[I].Value;
end;

procedure SetTag(AStream: PAVStream; const AKey: AnsiString; const AValue: String);
begin
  if AValue <> '' then
    CheckNative(av_dict_set(@AStream.metadata, PAnsiChar(AKey), PAnsiChar(StringToUTF8String(AValue)), 0), mecEncode, 'Set track metadata');
end;

function TMediaExtraPlan.NeedsSource: Boolean;
begin
  Result:=(AudioTracks.Choice <> mtcNone) OR (SubtitleTracks.Choice <> mtcNone) OR (BurnIn.Enabled AND (BurnIn.SubtitleFile.Filename = ''));
end;

constructor TMediaExtraOutput.Create(const AWriter: IMediaWriter);
begin
  inherited Create;
  FWriter:=AWriter;
  FTracks:=AWriter AS IMediaTrackOutput;
  FIndex:=-1;
end;

procedure TMediaExtraOutput.Start;
begin
  FWriter.Start;
end;

procedure TMediaExtraOutput.Write(APacket: PAVPacket);
begin
  Start;
  FTracks.WriteTrack(APacket, FIndex);
end;

constructor TPacketFeed.Create(AInput, AOwned: TFFmpegInput; const AMap: TMediaTimeMap; AOperation: TMediaOperation);
begin
  inherited Create;
  FInput:=AInput;
  FOwned:=AOwned;
  FMap:=AMap;
  FOperation:=AOperation;
  SetLength(FRoutes, AInput.FormatContext.nb_streams);
  FPacket:=av_packet_alloc;
  if NOT Assigned(FPacket) then
    raise EFFmpegMediaError.Create(mecInputOutput, 'Read tracks', 'Cannot allocate packet');
end;

destructor TPacketFeed.Destroy;
var
  I: Integer;
begin
  for I:=0 to Length(FRoutes) - 1 do
  begin
    FRoutes[I].Subtitle.Free;
    FRoutes[I].Output.Free;
  end;
  av_packet_free(@FPacket);
  FOwned.Free;
  inherited Destroy;
end;

function TPacketFeed.AddSubtitle(AStreamIndex: Integer; ACodec: TAVCodecID; const AWriter: IMediaWriter): Integer;
var
  Output: TMediaExtraOutput;
begin
  Output:=TMediaExtraOutput.Create(AWriter);
  FRoutes[AStreamIndex].Output:=Output;
  FRoutes[AStreamIndex].Subtitle:=TMediaSubtitleTrack.Create(PPtrIdx(FInput.FormatContext.streams, AStreamIndex), ACodec,
    Output.Tracks.GetFormat, FMap, Output.Write);
  Output.Index:=Output.Tracks.AddTrack(FRoutes[AStreamIndex].Subtitle.Parameters, TMediaSubtitleTrack.TimeBase);
  Result:=Output.Index;
end;

function TPacketFeed.AddCopy(AStreamIndex: Integer; const AWriter: IMediaWriter): Integer;
var
  Output: TMediaExtraOutput;
  Stream: PAVStream;
begin
  Stream:=PPtrIdx(FInput.FormatContext.streams, AStreamIndex);
  Output:=TMediaExtraOutput.Create(AWriter);
  FRoutes[AStreamIndex].Output:=Output;
  FRoutes[AStreamIndex].Shift:=av_rescale_q(FMap.Origin, Microseconds, Stream.time_base);
  FRoutes[AStreamIndex].LastDTS:=AV_NOPTS_VALUE;
  Output.Index:=Output.Tracks.AddTrack(Stream.codecpar, Stream.time_base);
  Result:=Output.Index;
end;

procedure TPacketFeed.Prepare;
var
  I: Integer;
begin
  for I:=0 to Length(FRoutes) - 1 do
    if NOT Assigned(FRoutes[I].Output) then
      PPtrIdx(FInput.FormatContext.streams, I).discard:=AVDISCARD_ALL;
  SeekSubtitles(FInput, FMap);
end;

function TPacketFeed.PacketTime: Int64;
begin
  Result:=FPacket.dts;
  if Result = AV_NOPTS_VALUE then
    Result:=FPacket.pts;
  if Result = AV_NOPTS_VALUE then
    Exit(Low(Int64));
  Result:=FMap.Time(av_rescale_q(Result, PPtrIdx(FInput.FormatContext.streams, FPacket.stream_index).time_base, Microseconds));
end;

procedure TPacketFeed.Fill;
var
  Code: Integer;
begin
  while NOT FHeld AND NOT FEnded do
  begin
    FOperation.RestartTimeout;
    Code:=FInput.ReadPacket(FPacket);
    FOperation.Check('Read tracks');
    if Code = AVERROR_EAGAIN then
      Continue;
    if Code = AVERROR_EOF then
    begin
      FEnded:=True;
      Exit;
    end;
    CheckNative(Code, mecInputOutput, 'Read tracks');
    FHeld:=(FPacket.stream_index < Length(FRoutes)) AND Assigned(FRoutes[FPacket.stream_index].Output);
    if NOT FHeld then
      av_packet_unref(FPacket)
    else
    if PacketTime >= FMap.Finish then
    begin
      FEnded:=True;
      FHeld:=False;
      av_packet_unref(FPacket);
    end;
  end;
end;

procedure TPacketFeed.Submit;
var
  Index: Integer;
begin
  Index:=FPacket.stream_index;
  try
    if Assigned(FRoutes[Index].Subtitle) then
    begin
      FRoutes[Index].Subtitle.Submit(FPacket);
      Exit;
    end;
    if FPacket.dts = AV_NOPTS_VALUE then
      FPacket.dts:=FPacket.pts;
    if FPacket.dts = AV_NOPTS_VALUE then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Copy sound', 'Stream ' + IntToStr(Index) + ' has packets without a timestamp');
    if FPacket.pts = AV_NOPTS_VALUE then
      FPacket.pts:=FPacket.dts;
    FPacket.dts:=FPacket.dts - FRoutes[Index].Shift;
    FPacket.pts:=FPacket.pts - FRoutes[Index].Shift;
    // Containers with coarse clocks can repeat a time.
    if (FRoutes[Index].LastDTS <> AV_NOPTS_VALUE) AND (FPacket.dts <= FRoutes[Index].LastDTS) then
      FPacket.dts:=FRoutes[Index].LastDTS + 1;
    if FPacket.pts < FPacket.dts then
      FPacket.pts:=FPacket.dts;
    FRoutes[Index].LastDTS:=FPacket.dts;
    FRoutes[Index].Output.Write(FPacket);
  finally
    av_packet_unref(FPacket);
    FHeld:=False;
  end;
end;

procedure TPacketFeed.Advance(ATime: Int64);
var
  I: Integer;
begin
  Fill;
  while FHeld AND (PacketTime <= ATime) do
  begin
    Submit;
    Fill;
  end;
  if FHeld then
    ATime:=PacketTime
  else
    ATime:=High(Int64);
  for I:=0 to Length(FRoutes) - 1 do
    if Assigned(FRoutes[I].Subtitle) then
      FRoutes[I].Subtitle.Release(ATime);
end;

function TPacketFeed.NextTime: Int64;
begin
  Fill;
  Result:=High(Int64);
  if FHeld then
    Result:=PacketTime;
end;

procedure TPacketFeed.Finish;
var
  I: Integer;
begin
  for I:=0 to Length(FRoutes) - 1 do
    if Assigned(FRoutes[I].Subtitle) then
      FRoutes[I].Subtitle.Finish;
end;

constructor TAudioFeed.Create(const APlan: TMediaExtraPlan; const AStream: TMediaStreamInfo; AOrigin: Int64; const ATotal: TMediaTime;
  const AEncoding: TMediaAudioEncoding; const AWriter: IMediaWriter; AOperation: TMediaOperation; const AToken: IMediaCancellationToken;
  AJoined: Integer);
var
  Settings: TMediaReaderSettings;
  Encoding: TMediaAudioEncoding;
  Stage: TMediaFilterStage;
  Start, Limit: TMediaTime;
  Rate, Channels: Integer;
begin
  inherited Create;
  FOperation:=AOperation;
  Rate:=AEncoding.SampleRate;
  Channels:=AEncoding.Channels;
  ResolveAudioFormat(AStream, Rate, Channels);
  Encoding:=AEncoding;
  Encoding.SampleRate:=Rate;
  Encoding.Channels:=Channels;
  Settings:=TMediaReaderSettings.Default;
  Settings.Input:=APlan.Input;
  Settings.VideoStreamIndex:=-2;
  Settings.AudioStreamIndex:=AStream.Index;
  Settings.SampleRate:=Rate;
  Settings.Channels:=Channels;
  FFollows:=AJoined >= 0;
  if FFollows then
    FReader:=APlan.Joined.OpenExtraSound(AJoined, Rate, Channels)
  else
  if APlan.UseURL then
    FReader:=TMediaReader.OpenURL(APlan.Source, Settings, AToken)
  else
    FReader:=TMediaReader.OpenFile(APlan.Source, Settings, AToken);
  // This reader's time starts with its own track. A track that begins after the
  // others gets a negative start, one that begins earlier is cut.
  Start:=TMediaTime.FromMicroseconds(AOrigin).Subtract(FReader.PresentationOrigin);
  if APlan.Start.Valid then
    Start:=Start.Add(APlan.Start);
  if APlan.Start.Valid AND (APlan.Start.Microseconds > 0) then
    if FReader.Info.Duration.Valid AND (Start.Compare(FReader.Info.Duration) >= 0) then
      FEnded:=True
    else
      SeekRange(FReader, Start, False, True, 'Convert sound track');
  Limit:=APlan.Duration;
  FSource:=FReader;
  if (Length(APlan.AudioFilters) > 0) OR (APlan.Speed <> 1) then
  begin
    Stage:=Default(TMediaFilterStage);
    Stage.Audio:=APlan.AudioFilters;
    Stage.Speed:=APlan.Speed;
    Stage.VideoIndex:=-1;
    Stage.Origin:=Start;
    Stage.Total:=ATotal;
    FSource:=OpenFilteredReader(FReader, Stage, AToken);
    Start:=TMediaTime.FromMicroseconds(0);
    if Limit.Valid then
      Limit:=TMediaTime.FromMicroseconds(Round(Limit.Microseconds / APlan.Speed));
  end;
  FRange.Open(Start, Limit, Rate);
  FOutput:=TMediaExtraOutput.Create(AWriter);
  FCore:=TMediaEncoderCore.CreateAudio(Encoding, mwtPreserve,
    (FOutput.Tracks.GetFormat.flags AND AVFMT_GLOBALHEADER) <> 0, FOperation, FOutput.Write);
  FCore.OnStart:=FOutput.Start;
  FOutput.Index:=FOutput.Tracks.AddEncoder(FCore.Context);
  // MP4 cannot store both a late start and AAC's trimmed priming.
  FFillStart:=(FCore.Context.codec_id = AV_CODEC_ID_AAC) AND IsMovieMuxer(UTF8PtrToString(FOutput.Tracks.GetFormat.name));
end;

destructor TAudioFeed.Destroy;
begin
  FCore.Free;
  FOutput.Free;
  FSource:=nil;
  if Assigned(FReader) then
    FReader.Close;
  inherited Destroy;
end;

procedure TAudioFeed.Submit(const ABuffer: IMediaAudioBuffer);
var
  Silence: TBytes;
  Missing, Done: Int64;
  Count, SampleBytes: Integer;
begin
  if FFillStart AND ABuffer.Timestamp.Valid then
  begin
    SampleBytes:=ABuffer.ChannelLayout.Channels * 2;
    if ABuffer.SampleFormat = msfFloat32 then
      SampleBytes:=SampleBytes * 2;
    Missing:=ABuffer.Timestamp.ToTicks(TMediaRate.Create(1, ABuffer.SampleRate));
    Done:=0;
    while Done < Missing do
    begin
      Count:=ABuffer.SampleRate;
      if Count > Missing - Done then
        Count:=Integer(Missing - Done);
      Silence:=nil;
      SetLength(Silence, Count * SampleBytes);
      FCore.SubmitAudio(TMediaFrames.CopyAudio(Silence, Count, ABuffer.SampleRate, ABuffer.SampleFormat, ABuffer.ChannelLayout,
        TMediaTime.FromTicks(Done, TMediaRate.Create(1, ABuffer.SampleRate)), ABuffer.StreamIndex));
      Inc(Done, Count);
    end;
  end;
  FFillStart:=False;
  FCore.SubmitAudio(ABuffer);
  FTime:=ABuffer.Timestamp.Microseconds + Int64(ABuffer.SampleCount) * 1000000 DIV ABuffer.SampleRate;
end;

procedure TAudioFeed.Advance(ATime: Int64);
var
  Sample: IMediaSample;
  Buffer: IMediaAudioBuffer;
begin
  while NOT FEnded AND (FTime <= ATime) do
  begin
    FOperation.RestartTimeout;
    case FSource.ReadSample(Sample) of
      mrsEndOfInput:
        begin
          FEnded:=True;
          Exit;
        end;
      mrsCancelled: raise EMediaCancelled.Create('Convert sound track');
      mrsTimedOut:
        begin
          if NOT FFollows then
            raise EMediaTimedOut.Create('Convert sound track');
          FEnded:=FConcluded;
          Exit;
        end;
    end;
    Buffer:=FRange.Clip(Sample AS IMediaAudioBuffer);
    if Assigned(Buffer) then
      Submit(Buffer);
    FEnded:=FRange.Done;
  end;
end;

function TAudioFeed.NextTime: Int64;
begin
  Result:=FTime;
  if FEnded then
    Result:=High(Int64);
end;

procedure TAudioFeed.Conclude;
begin
  FConcluded:=True;
end;

procedure TAudioFeed.Finish;
begin
  if FCore.HasInput then
    FCore.Finish
  else
    PostMediaMessage(mmlWarning, 'Sound track ' + IntToStr(FOutput.Index) + ' is empty in this range');
end;

procedure TMediaExtraFeed.Conclude;
begin
end;

constructor TMediaExtraTracks.Create(const APlan: TMediaExtraPlan; const AToken: IMediaCancellationToken);
begin
  inherited Create;
  FPlan:=APlan;
  FToken:=AToken;
  FMainAudio:=-1;
  FOperation:=TMediaOperation.Create(AToken, APlan.TimeoutMilliseconds);
  if NOT APlan.NeedsSource then
    Exit;
  if APlan.Source = '' then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Select tracks', 'More tracks can only be read from a file or URL, not from an open reader');
  FInput:=OpenSubtitleSource(APlan.Source, APlan.UseURL, APlan.Input, FOperation);
  FInfo:=Snapshot(FInput.FormatContext);
  FAudio:=Select(APlan.AudioTracks, mkAudio);
  FSubtitles:=Select(APlan.SubtitleTracks, mkSubtitle);
end;

destructor TMediaExtraTracks.Destroy;
var
  I: Integer;
begin
  for I:=0 to Length(FFeeds) - 1 do
    FFeeds[I].Free;
  FBurn.Free;
  FInput.Free;
  FWriter:=nil;
  FOperation.Free;
  inherited Destroy;
end;

function TMediaExtraTracks.Explicit(const ASelection: TMediaTrackSelection): Boolean;
begin
  Result:=ASelection.Choice = mtcStreams;
end;

function TMediaExtraTracks.Select(const ASelection: TMediaTrackSelection; AKind: TMediaKind): TMediaTrackIndexes;
const
  NAMES: Array[Boolean] of String = ('sound', 'subtitle');
var
  Streams: TMediaStreams;
  I: Integer;
begin
  Result:=nil;
  if ASelection.Choice = mtcNone then
    Exit;
  Streams:=FInfo.Streams;
  if Explicit(ASelection) then
  begin
    Result:=ASelection.StreamIndexes;
    for I:=0 to Length(Result) - 1 do
      if (Result[I] >= Length(Streams)) OR (Streams[Result[I]].Kind <> AKind) then
        raise EFFmpegMediaError.Create(mecInvalidSettings, 'Select tracks', 'Stream ' + IntToStr(Result[I]) + ' is not a ' +
          NAMES[AKind = mkSubtitle] + ' track');
    Exit;
  end;
  for I:=0 to Length(Streams) - 1 do
    if (Streams[I].Kind = AKind) AND ASelection.Matches(Streams[I]) then
    begin
      SetLength(Result, Length(Result) + 1);
      Result[High(Result)]:=Streams[I].Index;
    end;
  if (Length(Result) = 0) AND (ASelection.Choice = mtcLanguages) then
    PostMediaMessage(mmlWarning, 'No ' + NAMES[AKind = mkSubtitle] + ' track has a requested language');
end;

function TMediaExtraTracks.ChooseMainAudio(ARequested: Integer): Integer;
var
  Streams: TMediaStreams;
  I: Integer;
begin
  Result:=ARequested;
  if (ARequested <> -1) OR (Length(FAudio) = 0) then
    Exit;
  Streams:=FInfo.Streams;
  // A list states the order; otherwise the source's default track leads.
  if NOT Explicit(FPlan.AudioTracks) then
    for I:=0 to Length(FAudio) - 1 do
      if Streams[FAudio[I]].DecoderAvailable AND Streams[FAudio[I]].DefaultTrack then
        Exit(FAudio[I]);
  for I:=0 to Length(FAudio) - 1 do
    if Streams[FAudio[I]].DecoderAvailable OR Explicit(FPlan.AudioTracks) then
      Exit(FAudio[I]);
end;

procedure TMediaExtraTracks.Report(AKind: TMediaKind; AAction: TMediaTrackAction; ASource, AOutput: Integer;
  const AFilename, ACodec, ALanguage, AReason: String);
var
  Track: TMediaConvertedTrack;
begin
  Track:=Default(TMediaConvertedTrack);
  Track.Kind:=AKind;
  Track.Action:=AAction;
  Track.SourceIndex:=ASource;
  Track.OutputIndex:=AOutput;
  Track.Filename:=AFilename;
  Track.CodecName:=ACodec;
  Track.Language:=ALanguage;
  Track.Reason:=AReason;
  SetLength(FTracks, Length(FTracks) + 1);
  FTracks[High(FTracks)]:=Track;
end;

procedure TMediaExtraTracks.Skip(const AStream: TMediaStreamInfo; AExplicit: Boolean; const AReason: String);
begin
  if AExplicit then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Select tracks', 'Cannot keep stream ' + IntToStr(AStream.Index) + ': ' + AReason);
  PostMediaMessage(mmlWarning, 'Left out stream ' + IntToStr(AStream.Index) + ': ' + AReason);
  Report(AStream.Kind, mtaSkipped, AStream.Index, -1, '', AStream.CodecName, AStream.Language, AReason);
end;

procedure TMediaExtraTracks.AddFeed(AFeed: TMediaExtraFeed);
begin
  SetLength(FFeeds, Length(FFeeds) + 1);
  FFeeds[High(FFeeds)]:=AFeed;
end;

function TMediaExtraTracks.BurnFilter(const AOrigin: TMediaTime): TMediaVideoFilter;
var
  Input: TFFmpegInput;
  SubtitleFile: TMediaSubtitleFile;
  Map: TMediaTimeMap;
  Info: TMediaInfo;
  Index, Source: Integer;
begin
  SubtitleFile:=FPlan.BurnIn.SubtitleFile;
  Source:=-1;
  if NOT Assigned(avfilter_get_by_name('subtitles')) then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Burn in subtitles', 'This FFmpeg build has no subtitles filter');
  if SubtitleFile.Filename <> '' then
  begin
    Input:=OpenSubtitleFile(SubtitleFile.Filename, SubtitleFile.CodePage, TMediaInputSettings.Default, FOperation);
    Map:=TMediaTimeMap.Create(-SubtitleFile.Offset.Microseconds, FPlan.Start, FPlan.Duration, FPlan.Speed);
  end else
  begin
    Input:=OpenSubtitleSource(FPlan.Source, FPlan.UseURL, FPlan.Input, FOperation);
    Map:=TMediaTimeMap.Create(AOrigin.Microseconds, FPlan.Start, FPlan.Duration, FPlan.Speed);
  end;
  try
    Info:=Snapshot(Input.FormatContext);
    Index:=FindSubtitleStream(Info, FPlan.BurnIn.StreamIndex);
    FBurn:=TMediaBurnFiles.Create(Input, Index, Map, FOperation);
  finally
    Input.Free;
  end;
  if SubtitleFile.Filename = '' then
    Source:=Index;
  Report(mkSubtitle, mtaBurnedIn, Source, -1, SubtitleFile.Filename, Info.Streams[Index].CodecName, Info.Streams[Index].Language, '');
  Result:=TMediaVideoFilter.Custom(FBurn.Expression(FPlan.BurnIn.Style));
end;

procedure TMediaExtraTracks.Open(const AWriter: IMediaWriter; const AInfo: TMediaInfo; AVideo, AAudio: Integer;
  const AOrigin, ATotal: TMediaTime; const AEncoding: TMediaAudioEncoding; AKeepTitles: Boolean);
var
  Output: IMediaTrackOutput;
  Streams: TMediaStreams;
  I: Integer;

  procedure TagMain(AKind: TMediaKind; const AStream: TMediaStreamInfo; const ACodec: String);
  var
    Target: PAVStream;
  begin
    Target:=Output.GetStream(Output.MainTrack(AKind));
    SetTag(Target, 'language', AStream.Language);
    if AKeepTitles OR ((AKind = mkAudio) AND ((FPlan.AudioTracks.Choice <> mtcNone) OR Assigned(FPlan.Joined))) then
      SetTag(Target, 'title', StreamTag(AStream, 'title'));
    Report(AKind, mtaConverted, AStream.Index, Target.index, '', ACodec, AStream.Language, '');
  end;

begin
  FWriter:=AWriter;
  FMainAudio:=AAudio;
  Output:=AWriter AS IMediaTrackOutput;
  Streams:=AInfo.Streams;
  for I:=0 to Length(Streams) - 1 do
  begin
    if Streams[I].Index = AVideo then
      TagMain(mkVideo, Streams[I], AWriter.VideoCodecName);
    if Streams[I].Index = AAudio then
      TagMain(mkAudio, Streams[I], AWriter.AudioCodecName);
  end;
  OpenAudio(AOrigin.Microseconds, ATotal, AEncoding);
  OpenSubtitles(AOrigin.Microseconds);
  if Assigned(FPlan.Joined) then
    OpenJoined(ATotal, AEncoding);
  OpenSubtitleFiles;
end;

procedure TMediaExtraTracks.OpenJoined(const ATotal: TMediaTime; const AEncoding: TMediaAudioEncoding);
const
  ACTIONS: Array[Boolean] of TMediaTrackAction = (mtaConverted, mtaCopied);
var
  Output: IMediaTrackOutput;
  Info: TMediaExtraInfo;
  Feed: TMediaExtraFeed;
  Target: PAVStream;
  I, Index: Integer;
  Copied, Styled: Boolean;
begin
  Output:=FWriter AS IMediaTrackOutput;
  for I:=0 to FPlan.Joined.ExtraSoundCount - 1 do
  begin
    Info:=FPlan.Joined.ExtraSound(I);
    Feed:=TAudioFeed.Create(FPlan, Info.Stream, 0, ATotal, AEncoding, FWriter, FOperation, FToken, I);
    AddFeed(Feed);
    Target:=Output.GetStream(TAudioFeed(Feed).FOutput.Index);
    Target.disposition:=Info.Disposition AND NOT AV_DISPOSITION_DEFAULT;
    SetTag(Target, 'language', Info.Language);
    SetTag(Target, 'title', StreamTag(Info.Stream, 'title'));
    Report(mkAudio, mtaConverted, -1, Target.index, '', TAudioFeed(Feed).FCore.CodecName, Info.Language, '');
  end;
  Styled:=False;
  for I:=0 to FPlan.Joined.ExtraSubtitleCount - 1 do
  begin
    Info:=FPlan.Joined.ExtraSubtitle(I);
    AddFeed(FPlan.Joined.OpenExtraSubtitle(I, FWriter, FPlan.Speed, FOperation, Index, Copied));
    Target:=Output.GetStream(Index);
    Target.disposition:=Info.Disposition;
    SetTag(Target, 'language', Info.Language);
    SetTag(Target, 'title', StreamTag(Info.Stream, 'title'));
    Styled:=Styled OR (Target.codecpar.codec_id = AV_CODEC_ID_ASS) OR (Target.codecpar.codec_id = AV_CODEC_ID_SSA);
    Report(mkSubtitle, ACTIONS[Copied], -1, Index, '', UTF8PtrToString(avcodec_get_name(Target.codecpar.codec_id)), Info.Language, '');
  end;
  if Styled then
    FPlan.Joined.AddExtraFonts(Output, FOperation);
end;

procedure TMediaExtraTracks.OpenAudio(AOrigin: Int64; const ATotal: TMediaTime; const AEncoding: TMediaAudioEncoding);
var
  Streams: TMediaStreams;
  Stream: TMediaStreamInfo;
  Native, Target: PAVStream;
  Copies: TPacketFeed;
  Feed: TAudioFeed;
  Output: IMediaTrackOutput;
  Map: TMediaTimeMap;
  Input: TFFmpegInput;
  I, Index: Integer;
  Whole: Boolean;
begin
  Streams:=FInfo.Streams;
  Output:=FWriter AS IMediaTrackOutput;
  Copies:=nil;
  Whole:=FPlan.CopyAudio AND (NOT FPlan.Start.Valid OR (FPlan.Start.Microseconds = 0)) AND NOT FPlan.Duration.Valid AND
    (FPlan.Speed = 1) AND (Length(FPlan.AudioFilters) = 0);
  for I:=0 to Length(FAudio) - 1 do
  begin
    Stream:=Streams[FAudio[I]];
    if Stream.Index = FMainAudio then
      Continue;
    Native:=PPtrIdx(FInput.FormatContext.streams, Stream.Index);
    // Sound before the main tracks would need a cut.
    if Whole AND Stream.StartTime.Valid AND (Stream.StartTime.Microseconds >= AOrigin) AND
      (avformat_query_codec(Output.GetFormat, Native.codecpar.codec_id, 0) > 0) then
    begin
      if NOT Assigned(Copies) then
      begin
        Map:=TMediaTimeMap.Create(AOrigin, FPlan.Start, FPlan.Duration, FPlan.Speed);
        Input:=OpenSubtitleSource(FPlan.Source, FPlan.UseURL, FPlan.Input, FOperation);
        try
          Copies:=TPacketFeed.Create(Input, Input, Map, FOperation);
        except
          Input.Free;
          raise;
        end;
        AddFeed(Copies);
      end;
      Index:=Copies.AddCopy(Stream.Index, FWriter);
      Report(mkAudio, mtaCopied, Stream.Index, Index, '', Stream.CodecName, Stream.Language, '');
    end else
    begin
      if NOT Stream.DecoderAvailable then
      begin
        Skip(Stream, Explicit(FPlan.AudioTracks), 'there is no decoder for ' + Stream.CodecName);
        Continue;
      end;
      Feed:=TAudioFeed.Create(FPlan, Stream, AOrigin, ATotal, AEncoding, FWriter, FOperation, FToken);
      AddFeed(Feed);
      Index:=Feed.FOutput.Index;
      Report(mkAudio, mtaConverted, Stream.Index, Index, '', Feed.FCore.CodecName, Stream.Language, '');
    end;
    Target:=Output.GetStream(Index);
    // The main sound track is the default one.
    Target.disposition:=Native.disposition AND NOT AV_DISPOSITION_DEFAULT;
    SetTag(Target, 'language', Stream.Language);
    SetTag(Target, 'title', StreamTag(Stream, 'title'));
  end;
  if Assigned(Copies) then
    Copies.Prepare;
end;

procedure TMediaExtraTracks.OpenSubtitles(AOrigin: Int64);
const
  ACTIONS: Array[Boolean] of TMediaTrackAction = (mtaConverted, mtaCopied);
var
  Streams: TMediaStreams;
  Stream: TMediaStreamInfo;
  Native, Target: PAVStream;
  Feed: TPacketFeed;
  Output: IMediaTrackOutput;
  Codec: TAVCodecID;
  Reason: String;
  I, Index: Integer;
  Styled: Boolean;
begin
  if Length(FSubtitles) = 0 then
    Exit;
  Streams:=FInfo.Streams;
  Output:=FWriter AS IMediaTrackOutput;
  Styled:=False;
  Feed:=TPacketFeed.Create(FInput, nil, TMediaTimeMap.Create(AOrigin, FPlan.Start, FPlan.Duration, FPlan.Speed), FOperation);
  AddFeed(Feed);
  for I:=0 to Length(FSubtitles) - 1 do
  begin
    Stream:=Streams[FSubtitles[I]];
    Native:=PPtrIdx(FInput.FormatContext.streams, Stream.Index);
    Codec:=TMediaSubtitleTrack.TargetCodec(Native, Output.GetFormat, Reason);
    if Codec = AV_CODEC_ID_NONE then
    begin
      Skip(Stream, Explicit(FPlan.SubtitleTracks), Reason);
      Continue;
    end;
    Index:=Feed.AddSubtitle(Stream.Index, Codec, FWriter);
    Target:=Output.GetStream(Index);
    Target.disposition:=Native.disposition;
    SetTag(Target, 'language', Stream.Language);
    SetTag(Target, 'title', StreamTag(Stream, 'title'));
    Styled:=Styled OR (Codec = AV_CODEC_ID_ASS) OR (Codec = AV_CODEC_ID_SSA);
    Report(mkSubtitle, ACTIONS[Codec = Native.codecpar.codec_id], Stream.Index, Index, '',
      UTF8PtrToString(avcodec_get_name(Codec)), Stream.Language, '');
  end;
  if Styled then
    AddFonts;
  Feed.Prepare;
end;

// ASS subtitles look wrong without the fonts that came with them.
procedure TMediaExtraTracks.AddFonts;
var
  Output: IMediaTrackOutput;
  Native, Target: PAVStream;
  Time: TAVRational;
  I, Index: Integer;
begin
  Output:=FWriter AS IMediaTrackOutput;
  if String(Output.GetFormat.name) <> 'matroska' then
    Exit;
  Time.num:=1;
  Time.den:=1000;
  for I:=0 to Integer(FInput.FormatContext.nb_streams) - 1 do
  begin
    Native:=PPtrIdx(FInput.FormatContext.streams, I);
    if (Native.codecpar.codec_id <> AV_CODEC_ID_TTF) AND (Native.codecpar.codec_id <> AV_CODEC_ID_OTF) then
      Continue;
    Index:=Output.AddTrack(Native.codecpar, Time);
    Target:=Output.GetStream(Index);
    CheckNative(av_dict_copy(@Target.metadata, Native.metadata, 0), mecEncode, 'Copy fonts');
    Report(mkAttachment, mtaCopied, I, Index, '', UTF8PtrToString(avcodec_get_name(Native.codecpar.codec_id)), '', '');
  end;
end;

procedure TMediaExtraTracks.OpenSubtitleFiles;
var
  Settings: TMediaSubtitleFile;
  Input: TFFmpegInput;
  Feed: TPacketFeed;
  Output: IMediaTrackOutput;
  Native, Target: PAVStream;
  Codec: TAVCodecID;
  Reason: String;
  I, Source, Index: Integer;
begin
  Output:=FWriter AS IMediaTrackOutput;
  for I:=0 to Length(FPlan.SubtitleFiles) - 1 do
  begin
    Settings:=FPlan.SubtitleFiles[I];
    Input:=OpenSubtitleFile(Settings.Filename, Settings.CodePage, TMediaInputSettings.Default, FOperation);
    try
      Source:=FindSubtitleStream(Snapshot(Input.FormatContext), -1);
      Native:=PPtrIdx(Input.FormatContext.streams, Source);
      Codec:=TMediaSubtitleTrack.TargetCodec(Native, Output.GetFormat, Reason);
      if Codec = AV_CODEC_ID_NONE then
        raise EFFmpegMediaError.Create(mecUnsupported, 'Add subtitles', 'Cannot add ' + Settings.Filename + ': ' + Reason);
      Feed:=TPacketFeed.Create(Input, Input, TMediaTimeMap.Create(-Settings.Offset.Microseconds, FPlan.Start, FPlan.Duration, FPlan.Speed), FOperation);
    except
      Input.Free;
      raise;
    end;
    AddFeed(Feed);
    Index:=Feed.AddSubtitle(Source, Codec, FWriter);
    Target:=Output.GetStream(Index);
    if Settings.DefaultTrack then
      Target.disposition:=Target.disposition OR AV_DISPOSITION_DEFAULT;
    if Settings.Forced then
      Target.disposition:=Target.disposition OR AV_DISPOSITION_FORCED;
    SetTag(Target, 'language', Settings.Language);
    SetTag(Target, 'title', Settings.Title);
    Report(mkSubtitle, mtaConverted, -1, Index, Settings.Filename, UTF8PtrToString(avcodec_get_name(Codec)), Settings.Language, '');
    Feed.Prepare;
  end;
end;

procedure TMediaExtraTracks.Advance(const ATime: TMediaTime);
var
  I: Integer;
begin
  for I:=0 to Length(FFeeds) - 1 do
    FFeeds[I].Advance(ATime.Microseconds + LEAD);
end;

procedure TMediaExtraTracks.Finish;
var
  Time: Int64;
  I: Integer;
begin
  for I:=0 to Length(FFeeds) - 1 do
    FFeeds[I].Conclude;
  // The rest may be longer than the main tracks; stay interleaved.
  repeat
    Time:=High(Int64);
    for I:=0 to Length(FFeeds) - 1 do
      if FFeeds[I].NextTime < Time then
        Time:=FFeeds[I].NextTime;
    if Time < High(Int64) then
      for I:=0 to Length(FFeeds) - 1 do
        FFeeds[I].Advance(Time);
  until Time = High(Int64);
  for I:=0 to Length(FFeeds) - 1 do
    FFeeds[I].Finish;
end;

end.
