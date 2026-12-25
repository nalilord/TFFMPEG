unit TFFmpeg.Media.Internal.Remux;

interface

uses
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Remux;

type
  // One source of a joined file. StreamIndexes lists its stream for every track,
  // -1 where it has none. Video and sound come first and must be complete.
  TRemuxPart = record
    Source: String;
    Start: TMediaTime;
    Duration: TMediaTime;
    StreamIndexes: TMediaStreamIndexes;
    // Set by the join: where the part begins in the output.
    Position: TMediaTime;
  end;
  TRemuxParts = Array of TRemuxPart;

function RemuxInput(const ASource, ADestination: String; AUseURL: Boolean; const ASettings: TMediaRemuxSettings;
  AProgress: TMediaProgressCallback; const AToken: IMediaCancellationToken): TMediaRemuxResult;
// Where copying from a start would begin: the keyframe of the stream before it.
function FindRemuxStart(const ASource: String; const AStart: TMediaTime; AStreamIndex: Integer; const AInput: TMediaInputSettings;
  const AToken: IMediaCancellationToken): TMediaTime;
// Writes the parts one after another into the tracks of the first one. The caller
// has checked that their codec parameters agree.
function RemuxParts(var AParts: TRemuxParts; const ADestination: String; const ASettings: TMediaRemuxSettings; const ATotal: TMediaTime;
  AProgress: TMediaProgressCallback; const AToken: IMediaCancellationToken): TMediaRemuxResult;

implementation

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  libavcodec,
  libavcodec_codec_par,
  libavcodec_codec_defs,
  libavcodec_codec_id,
  libavcodec_packet,
  libavformat,
  libavutil,
  libavutil_dict,
  libavutil_error,
  libavutil_mathematics,
  libavutil_mem,
  libavutil_rational,
  TFFmpeg.Input,
  TFFmpeg.Output,
  TFFmpeg.Utils,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Events,
  TFFmpeg.Media.Convert,
  TFFmpeg.Media.Internal.Chapters,
  TFFmpeg.Media.Internal.Destinations,
  TFFmpeg.Media.Internal.Events,
  TFFmpeg.Media.Internal.Files,
  TFFmpeg.Media.Internal.Native,
  TFFmpeg.Media.Internal.Network,
  TFFmpeg.Media.Internal.Reader,
  TFFmpeg.Media.Internal.Encoder;

const
  // Larger backward steps are timeline discontinuities, not timestamp jitter.
  MAX_REPAIRED_MICROSECONDS = 1000000;
  MAX_HELD_PACKETS = 64;
  // Sound that outlasts the pictures by less than this does not delay the next part.
  JOIN_TOLERANCE = 50000;

type
  TRemuxTrack = record
    Source: PAVStream;
    Info: TMediaRemuxStream;
    CoverArt: Boolean;
    Primary: Boolean;
    Started: Boolean;
    Done: Boolean;
    // Presentation times of the first and latest accepted video packets, in microseconds.
    FirstPTS: Int64;
    LastDisplay: Int64;
    LastDTS: Int64;
    // Whether the current source has supplied a decode time yet.
    Timed: Boolean;
    Offset: Int64;
    // Rebuild the sample clock when the source rounds audio times, as Matroska
    // does to milliseconds; copying that jitter would create gaps in MP4.
    SampleClock: Boolean;
    // Where the source continues, and its distance to the output, in samples.
    ClockState: Int64;
    ClockOffset: Int64;
    // The next packet follows the previous part without a gap.
    Align: Boolean;
    OutputBase: TAVRational;
    // Leading video packets whose decode time the demuxer could not provide.
    Held: Array of PAVPacket;
    HeldCount: Integer;
    // Video packets displayed at or after the end of the range.
    Tail: Array of PAVPacket;
    TailCount: Integer;
    // End of the latest packet in the output, in microseconds.
    OutputEnd: Int64;
  end;

  TRemuxSession = class
  private
    FSettings: TMediaRemuxSettings;
    FOperation: TMediaOperation;
    FInput: TFFmpegInput;
    FOutput: TFFmpegOutput;
    FPacer: TMediaPacer;
    FFile: TMediaLocalOutput;
    FPacket: PAVPacket;
    FProgress: TMediaProgressCallback;
    FInfo: TMediaInfo;
    FTracks: Array of TRemuxTrack;
    // Source stream index to FTracks index, or -1.
    FMap: Array of Integer;
    FReference: Integer;
    // Microseconds on the source timeline.
    FOrigin: Int64;
    FTarget: Int64;
    FCut: Int64;
    FFinish: Int64;
    FLastEnd: Int64;
    FUseCut: Boolean;
    FKeyframeCut: Boolean;
    FStarted: UInt64;
    FLastProgress: UInt64;
    FResult: TMediaRemuxResult;
    // Joining: output time where the current source begins.
    FBase: Int64;
    FJoined: Boolean;
    // Another source follows, so the sound must not be trimmed at the end.
    FContinues: Boolean;
    // Only looks for the cut.
    FPlanning: Boolean;
    FTotal: TMediaTime;
    // Descriptions of all tracks, standing in where a source lacks one.
    FBlank: PAVFormatContext;
    procedure DescribeTracks(const AParts: TRemuxParts);
    procedure AddMissingTracks(const AIndexes: TMediaStreamIndexes);
    procedure CheckNative(ACode: Integer; ACategory: TMediaErrorCategory; const AOperation: String);
    procedure OpenInput(const ASource: String; AUseURL: Boolean);
    procedure SelectStreams(AFormat: PAVOutputFormat);
    procedure ResolveRange;
    procedure SeekSource(APosition: Int64);
    function ReadPacket: Boolean;
    procedure FindCut;
    procedure CreateOutput(const ADestination: String);
    procedure CopyMetadata;
    procedure CopyChapters;
    procedure WriteCoverArt;
    procedure NextSource(const APart: TRemuxPart);
    procedure CopyPackets;
    procedure HoldTail(var ATrack: TRemuxTrack);
    procedure WriteTail(var ATrack: TRemuxTrack; AReferenced: Boolean);
    function AcceptPacket(var ATrack: TRemuxTrack): Boolean;
    procedure SubmitPacket(var ATrack: TRemuxTrack);
    procedure ReleaseHeld(var ATrack: TRemuxTrack; ANextDTS: Int64);
    function SampleBase(const ATrack: TRemuxTrack): TAVRational;
    function SampleSlack(const ATrack: TRemuxTrack): Int64;
    function SampleTime(var ATrack: TRemuxTrack; ATime: Int64; ASamples: Integer; AJoint: Int64): Int64;
    function PacketLength(const ATrack: TRemuxTrack; APacket: PAVPacket): Int64;
    procedure WriteTimedPacket(var ATrack: TRemuxTrack; APacket: PAVPacket);
    procedure Report(AStage: TMediaProgressStage; AForce: Boolean);
  public
    constructor Create(const ASettings: TMediaRemuxSettings; AProgress: TMediaProgressCallback; const AToken: IMediaCancellationToken);
    destructor Destroy; override;
    function LocateStart(const ASource: String; AStreamIndex: Integer): TMediaTime;
    procedure Run(const ASource, ADestination: String; AUseURL: Boolean; var AParts: TRemuxParts; const ATotal: TMediaTime);
    property Outcome: TMediaRemuxResult read FResult;
  end;

function MicroBase: TAVRational;
begin
  Result.num:=1;
  Result.den:=1000000;
end;

function ToMicroseconds(AValue: Int64; const ATimeBase: TAVRational): Int64;
begin
  Result:=av_rescale_q(AValue, ATimeBase, MicroBase);
end;

function SecondsText(AMicroseconds: Int64): String;
var
  Whole, Milliseconds: Int64;
begin
  Whole:=AMicroseconds DIV 1000000;
  Milliseconds:=(AMicroseconds MOD 1000000) DIV 1000;
  Result:=Format('%d.%.3d s', [Whole, Milliseconds]);
end;

constructor TRemuxSession.Create(const ASettings: TMediaRemuxSettings; AProgress: TMediaProgressCallback;
  const AToken: IMediaCancellationToken);
begin
  inherited Create;
  FSettings:=ASettings;
  FProgress:=AProgress;
  FReference:=-1;
  FStarted:=MediaClock;
  FLastProgress:=FStarted;
  FOperation:=TMediaOperation.Create(AToken, ASettings.Input.TimeoutMilliseconds);
end;

destructor TRemuxSession.Destroy;
var
  I, J: Integer;
begin
  for I:=0 to Length(FTracks) - 1 do
    for J:=0 to FTracks[I].HeldCount - 1 do
      av_packet_free(@FTracks[I].Held[J]);
  for I:=0 to Length(FTracks) - 1 do
    for J:=0 to FTracks[I].TailCount - 1 do
      av_packet_free(@FTracks[I].Tail[J]);
  av_packet_free(@FPacket);
  // Close IO before releasing the interrupt bridge or deleting the sibling.
  FOutput.Free;
  FPacer.Free;
  FFile.Free;
  FInput.Free;
  avformat_free_context(FBlank);
  FOperation.Free;
  inherited Destroy;
end;

procedure TRemuxSession.CheckNative(ACode: Integer; ACategory: TMediaErrorCategory; const AOperation: String);
begin
  FOperation.Check(AOperation);
  if ACode < 0 then
    raise EFFmpegMediaError.Create(ACategory, AOperation, OutputErrorText(ACode), ACode);
end;

procedure TRemuxSession.Report(AStage: TMediaProgressStage; AForce: Boolean);
var
  Total, Processed: TMediaTime;
  EndTime: Int64;
begin
  Total:=TMediaTime.Unknown;
  EndTime:=FFinish;
  if FInfo.Duration.Valid AND ((EndTime = High(Int64)) OR (FOrigin + FInfo.Duration.Microseconds < EndTime)) then
    EndTime:=FOrigin + FInfo.Duration.Microseconds;
  if (AStage <> mpsOpening) AND (EndTime <> High(Int64)) AND (EndTime > FCut) then
    Total:=TMediaTime.FromMicroseconds(EndTime - FCut);
  if FTotal.Valid then
    Total:=FTotal;
  Processed:=TMediaTime.FromMicroseconds(FBase);
  if FLastEnd > FCut then
    Processed:=TMediaTime.FromMicroseconds(FBase + FLastEnd - FCut);
  ReportMediaProgress(FProgress, FSettings.ProgressIntervalMilliseconds, AStage, Total, Processed, FResult.Bytes,
    FStarted, FLastProgress, AForce);
end;

procedure TRemuxSession.OpenInput(const ASource: String; AUseURL: Boolean);
var
  Options: PAVDictionary;
  Entry: PAVDictionaryEntry;
  Code: Integer;
begin
  FOperation.RestartTimeout;
  FOperation.Check('Open source');
  FInput:=TFFmpegInput.Create;
  Options:=InputOptions(FSettings.Input);
  try
    if AUseURL then
      Code:=FInput.ProbeURL(ASource, Options, FOperation.Interrupt)
    else
      Code:=FInput.ProbeFile(ASource, Options, FOperation.Interrupt);
    CheckNative(Code, mecInputOutput, 'Open source');
    Entry:=av_dict_iterate(Options, nil);
    if Assigned(Entry) then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Open source', 'Unconsumed demuxer option: ' + UTF8PtrToString(Entry.key));
  finally
    av_dict_free(@Options);
  end;
  if Int64(FInput.FormatContext.nb_streams) > FSettings.Input.MaxStreams then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Open source', 'Stream limit exceeded');
  FInfo:=Snapshot(FInput.FormatContext);
  FPacket:=av_packet_alloc;
  if NOT Assigned(FPacket) then
    raise EFFmpegMediaError.Create(mecInputOutput, 'Open source', 'Cannot allocate packet');
end;

procedure TRemuxSession.SelectStreams(AFormat: PAVOutputFormat);
var
  Streams: TMediaStreams;
  Requested: TMediaStreamIndexes;
  Skipped: TMediaRemuxStreams;
  MuxerName: String;
  I, Count: Integer;
  Explicit: Boolean;

  function SkipReason(const AStream: TMediaStreamInfo): String;
  var
    Native: PAVStream;
  begin
    Result:='';
    Native:=PPtrIdx(FInput.FormatContext.streams, AStream.Index);
    if AStream.Kind = mkUnknown then
      Exit('unknown stream type');
    // Attachments are identified by their MIME type, not by a codec query.
    if AStream.Kind = mkAttachment then
    begin
      if FSettings.Network.Enabled then
        Result:='attachments cannot be sent'
      else
      if MuxerName <> 'matroska' then
        Result:='the ' + MuxerName + ' container does not store attachments';
      Exit;
    end;
    // Negative means undeclared; writing the header then gives the final answer.
    if avformat_query_codec(AFormat, Native.codecpar.codec_id, 0) = 0 then
      Result:='the ' + MuxerName + ' container does not support ' + AStream.CodecName;
    if (Result = '') AND (RefusingMuxer(FSettings.Network, Ord(Native.codecpar.codec_id)) <> '') then
      Result:='the ' + RefusingMuxer(FSettings.Network, Ord(Native.codecpar.codec_id)) + ' container does not support ' + AStream.CodecName;
  end;

  procedure Consider(const AStream: TMediaStreamInfo);
  var
    Info: TMediaRemuxStream;
    Auxiliary: Boolean;
  begin
    Info:=Default(TMediaRemuxStream);
    Info.SourceIndex:=AStream.Index;
    Info.OutputIndex:=-1;
    Info.Kind:=AStream.Kind;
    Info.CodecName:=AStream.CodecName;
    Info.SkipReason:=SkipReason(AStream);
    if Info.SkipReason <> '' then
    begin
      Auxiliary:=AStream.AttachedArt OR NOT (AStream.Kind IN [mkVideo, mkAudio]);
      if Explicit OR (FSettings.UnsupportedStreams = musFail) OR
        ((FSettings.UnsupportedStreams = musSkipAuxiliary) AND NOT Auxiliary) then
        raise EFFmpegMediaError.Create(mecUnsupported, 'Select streams',
          'Cannot copy stream ' + IntToStr(AStream.Index) + ': ' + Info.SkipReason);
      SetLength(Skipped, Length(Skipped) + 1);
      Skipped[High(Skipped)]:=Info;
      PostMediaMessage(mmlWarning, 'Skipped stream ' + IntToStr(AStream.Index) + ': ' + Info.SkipReason);
      Exit;
    end;
    FMap[AStream.Index]:=Count;
    SetLength(FTracks, Count + 1);
    FTracks[Count]:=Default(TRemuxTrack);
    FTracks[Count].Source:=PPtrIdx(FInput.FormatContext.streams, AStream.Index);
    FTracks[Count].Info:=Info;
    FTracks[Count].CoverArt:=AStream.AttachedArt;
    FTracks[Count].Primary:=(AStream.Kind IN [mkVideo, mkAudio]) AND NOT AStream.AttachedArt;
    FTracks[Count].FirstPTS:=AV_NOPTS_VALUE;
    FTracks[Count].LastDTS:=AV_NOPTS_VALUE;
    FTracks[Count].LastDisplay:=Low(Int64);
    Inc(Count);
  end;

begin
  Streams:=FInfo.Streams;
  Requested:=FSettings.StreamIndexes;
  Explicit:=Length(Requested) > 0;
  MuxerName:=UTF8PtrToString(AFormat.name);
  Skipped:=nil;
  Count:=0;
  SetLength(FMap, Length(Streams));
  for I:=0 to Length(FMap) - 1 do
    FMap[I]:=-1;
  if Explicit then
  begin
    for I:=0 to Length(Requested) - 1 do
    begin
      if Requested[I] >= Length(Streams) then
        raise EFFmpegMediaError.Create(mecInvalidSettings, 'Select streams', 'Source has no stream ' + IntToStr(Requested[I]));
      Consider(Streams[Requested[I]]);
    end;
  end else
    for I:=0 to Length(Streams) - 1 do
      if Streams[I].Kind IN FSettings.Kinds then
        Consider(Streams[I]);
  if Count = 0 then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Select streams', 'No selected stream can be copied to this container');
  FResult.SkippedStreams:=Skipped;

  for I:=0 to Length(Streams) - 1 do
    if FMap[I] < 0 then
      PPtrIdx(FInput.FormatContext.streams, I).discard:=AVDISCARD_ALL;
  // Cuts align to the first video track; audio is the fallback.
  for I:=0 to Count - 1 do
    if FTracks[I].Primary AND ((FReference < 0) OR
      ((FTracks[I].Info.Kind = mkVideo) AND (FTracks[FReference].Info.Kind <> mkVideo))) then
      FReference:=I;
end;

procedure TRemuxSession.ResolveRange;
var
  I: Integer;
  StartTime: Int64;
begin
  FOrigin:=High(Int64);
  for I:=0 to Length(FTracks) - 1 do
    if FTracks[I].Primary AND (FTracks[I].Source.start_time <> AV_NOPTS_VALUE) then
    begin
      StartTime:=ToMicroseconds(FTracks[I].Source.start_time, FTracks[I].Source.time_base);
      if StartTime < FOrigin then
        FOrigin:=StartTime;
    end;
  if FOrigin = High(Int64) then
  begin
    FOrigin:=0;
    if FInfo.StartTime.Valid then
      FOrigin:=FInfo.StartTime.Microseconds;
  end;
  // A negative start is encoder priming, which the target container represents.
  if FOrigin < 0 then
    FOrigin:=0;
  FTarget:=FOrigin;
  FCut:=FOrigin;
  FFinish:=High(Int64);
  if FSettings.Start.Valid then
  begin
    FTarget:=FOrigin + FSettings.Start.Microseconds;
    FUseCut:=FSettings.Start.Microseconds > 0;
  end;
  if FSettings.Duration.Valid then
    FFinish:=FTarget + FSettings.Duration.Microseconds;
  if NOT FUseCut then
    Exit;
  if FInfo.Duration.Valid AND NOT FInfo.Duration.Estimated AND (FSettings.Start.Compare(FInfo.Duration) >= 0) then
    raise EFFmpegMediaError.Create(mecPositionUnavailable, 'Select range', 'Start is beyond the end of the source');
  if FReference < 0 then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Select range', 'Cutting requires an audio or video stream');
  if NOT FInfo.Seekable then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Select range', 'Cutting requires a seekable source');
end;

procedure TRemuxSession.SeekSource(APosition: Int64);
var
  Code: Integer;
  Stream: PAVStream;
begin
  FOperation.RestartTimeout;
  Stream:=FTracks[FReference].Source;
  Code:=av_seek_frame(FInput.FormatContext, Stream.index, av_rescale_q(APosition, MicroBase, Stream.time_base), AVSEEK_FLAG_BACKWARD);
  if Code < 0 then
    // No entry at or before the position: accept the first one instead.
    Code:=avformat_seek_file(FInput.FormatContext, Stream.index, Low(Int64), av_rescale_q(APosition, MicroBase, Stream.time_base), High(Int64), 0);
  CheckNative(Code, mecInputOutput, 'Seek source');
end;

function TRemuxSession.ReadPacket: Boolean;
var
  Code: Integer;
begin
  av_packet_unref(FPacket);
  FOperation.RestartTimeout;
  repeat
    Code:=FInput.ReadPacket(FPacket);
    FOperation.Check('Read source');
  until Code <> AVERROR_EAGAIN;
  Result:=Code <> AVERROR_EOF;
  if Result then
    CheckNative(Code, mecInputOutput, 'Read source');
end;

procedure TRemuxSession.FindCut;
var
  Position, Back, Best, Time, Order: Int64;
  AtBeginning: Boolean;
  TimeBase: TAVRational;
begin
  // Demuxers may land after the requested keyframe or on a non-keyframe. Prove
  // the cut by scanning, stepping further back until a keyframe precedes it.
  TimeBase:=FTracks[FReference].Source.time_base;
  Back:=0;
  repeat
    Position:=FTarget - Back;
    AtBeginning:=Position <= FOrigin;
    if AtBeginning then
      Position:=FOrigin;
    SeekSource(Position);
    Best:=Low(Int64);
    while ReadPacket do
    begin
      if FPacket.stream_index <> FTracks[FReference].Source.index then
        Continue;
      Order:=FPacket.dts;
      if Order = AV_NOPTS_VALUE then
        Order:=FPacket.pts;
      Time:=FPacket.pts;
      if Time = AV_NOPTS_VALUE then
        Time:=FPacket.dts;
      if Time = AV_NOPTS_VALUE then
        raise EFFmpegMediaError.Create(mecUnsupported, 'Select range', 'Source packets carry no timestamps; convert instead of remuxing');
      Time:=ToMicroseconds(Time, TimeBase);
      if ((FPacket.flags AND AV_PKT_FLAG_KEY) <> 0) AND (Time <= FTarget) AND (Time > Best) then
        Best:=Time;
      if ToMicroseconds(Order, TimeBase) > FTarget then
        Break;
      Report(mpsOpening, False);
    end;
    if Back = 0 then
      Back:=1000000
    else
      Back:=Back * 4;
  until (Best > Low(Int64)) OR AtBeginning;
  FKeyframeCut:=Best > Low(Int64);
  FCut:=FTarget;
  if FKeyframeCut then
    FCut:=Best;
  if FPlanning then
    Exit;
  SeekSource(Position);
  if FTracks[FReference].Info.Kind = mkVideo then
    if NOT FKeyframeCut then
      PostMediaMessage(mmlWarning, 'No keyframe precedes the requested start; video begins at the next one')
    else
    if FCut < FTarget then
      PostMediaMessage(mmlInfo, 'Output starts at the keyframe at ' + SecondsText(FCut - FOrigin) + ', ' +
        SecondsText(FTarget - FCut) + ' before the requested start');
end;

procedure TRemuxSession.CopyMetadata;
const
  // Describe the source container itself and would be wrong in the output.
  CONTAINER_KEYS: Array[0..5] of PAnsiChar = ('major_brand', 'minor_version', 'compatible_brands', 'encoder', 'duration', 'creation_time');
  // Matroska statistics tags describe the uncut source stream.
  STATISTIC_KEYS: Array[0..5] of PAnsiChar = ('DURATION', 'BPS', 'NUMBER_OF_FRAMES', 'NUMBER_OF_BYTES', '_STATISTICS_TAGS', '_STATISTICS_WRITING_DATE_UTC');
var
  Overrides: TMediaMetadata;
  Output: PAVStream;
  I, J: Integer;
  Entry: PAVDictionaryEntry;
  Key, Value: UTF8String;
begin
  if FSettings.MetadataPolicy = mmpCopyContainerText then
  begin
    CheckNative(av_dict_copy(@FOutput.FormatContext.metadata, FInput.FormatContext.metadata, 0), mecEncode, 'Copy metadata');
    for I:=0 to High(CONTAINER_KEYS) do
      av_dict_set(@FOutput.FormatContext.metadata, CONTAINER_KEYS[I], nil, 0);
  end;
  Overrides:=FSettings.Metadata;
  for I:=0 to Length(Overrides) - 1 do
  begin
    Key:=StringToUTF8String(Overrides[I].Key);
    Value:=StringToUTF8String(Overrides[I].Value);
    CheckNative(av_dict_set(@FOutput.FormatContext.metadata, PAnsiChar(Key), PAnsiChar(Value), 0), mecEncode, 'Set metadata');
  end;
  for I:=0 to Length(FTracks) - 1 do
  begin
    Output:=PPtrIdx(FOutput.FormatContext.streams, FTracks[I].Info.OutputIndex);
    CheckNative(av_dict_copy(@Output.metadata, FTracks[I].Source.metadata, 0), mecEncode, 'Copy stream metadata');
    for J:=0 to High(STATISTIC_KEYS) do
    begin
      // mkvmerge adds a language suffix such as BPS-eng.
      Entry:=av_dict_get(Output.metadata, STATISTIC_KEYS[J], nil, AV_DICT_IGNORE_SUFFIX);
      while Assigned(Entry) do
      begin
        Key:=UTF8String(Entry.key);
        av_dict_set(@Output.metadata, PAnsiChar(Key), nil, AV_DICT_MATCH_CASE);
        Entry:=av_dict_get(Output.metadata, STATISTIC_KEYS[J], nil, AV_DICT_IGNORE_SUFFIX);
      end;
    end;
  end;
end;

procedure TRemuxSession.CopyChapters;
var
  Context: PAVFormatContext;
  Source, Chapter: PAVChapter;
  Chapters: PPAVChapter;
  I: Integer;
  StartTime, EndTime: Int64;
begin
  if Length(FSettings.Chapters) > 0 then
  begin
    AddChapters(FOutput.FormatContext, FSettings.Chapters);
    Exit;
  end;
  if NOT FSettings.CopyChapters OR (FInput.FormatContext.nb_chapters <= 0) then
    Exit;
  Context:=FOutput.FormatContext;
  // The output context owns this array and frees it with av_free.
  Context.chapters:=av_calloc(FInput.FormatContext.nb_chapters, SizeOf(Pointer));
  if NOT Assigned(Context.chapters) then
    raise EFFmpegMediaError.Create(mecEncode, 'Copy chapters', 'Cannot allocate chapters');
  for I:=0 to FInput.FormatContext.nb_chapters - 1 do
  begin
    Source:=PPAVChapter(NativeUInt(FInput.FormatContext.chapters) + NativeUInt(I) * SizeOf(Pointer))^;
    StartTime:=ToMicroseconds(Source.start, Source.time_base);
    EndTime:=StartTime;
    if Source.eend <> AV_NOPTS_VALUE then
      EndTime:=ToMicroseconds(Source.eend, Source.time_base);
    if (StartTime >= FFinish) OR ((EndTime <= FCut) AND (StartTime < FCut)) then
      Continue;
    if StartTime < FCut then
      StartTime:=FCut;
    if EndTime > FFinish then
      EndTime:=FFinish;
    Chapter:=av_mallocz(SizeOf(TAVChapter));
    if NOT Assigned(Chapter) then
      raise EFFmpegMediaError.Create(mecEncode, 'Copy chapters', 'Cannot allocate chapter');
    Chapters:=PPAVChapter(NativeUInt(Context.chapters) + NativeUInt(Context.nb_chapters) * SizeOf(Pointer));
    Chapters^:=Chapter;
    Inc(Context.nb_chapters);
    Chapter.id:=Source.id;
    Chapter.time_base:=MicroBase;
    Chapter.start:=StartTime - FCut;
    Chapter.eend:=EndTime - FCut;
    CheckNative(av_dict_copy(@Chapter.metadata, Source.metadata, 0), mecEncode, 'Copy chapter metadata');
  end;
end;

procedure TRemuxSession.CreateOutput(const ADestination: String);
var
  Options: PAVDictionary;
  I, OutputIndex, SampleRate: Integer;
begin
  FOutput:=TFFmpegOutput.Create;
  if FSettings.Network.Enabled then
  begin
    AllocateDestination(FOutput, FResult.MuxerName, ADestination, FSettings.Network);
    FPacer:=ConnectDestination(FOutput, FOperation, ADestination, FSettings.Input.TimeoutMilliseconds, FSettings.Network);
  end else
  begin
    FFile:=TMediaLocalOutput.Create(ADestination, FSettings.Overwrite, True);
    CheckNative(FOutput.Allocate(FResult.MuxerName, FFile.Temporary), mecUnsupported, 'Allocate output');
    // Source interleaving may be coarser than encoder output; use FFmpeg's default.
    FOutput.FormatContext.max_interleave_delta:=10000000;
  end;
  for I:=0 to Length(FTracks) - 1 do
  begin
    FTracks[I].OutputBase:=FTracks[I].Source.time_base;
    FTracks[I].ClockState:=AV_NOPTS_VALUE;
    SampleRate:=FTracks[I].Source.codecpar.sample_rate;
    if (FTracks[I].Info.Kind = mkAudio) AND (SampleRate > 0) AND
      (Int64(FTracks[I].OutputBase.num) * SampleRate > FTracks[I].OutputBase.den) then
    begin
      FTracks[I].SampleClock:=True;
      FTracks[I].OutputBase.num:=1;
      FTracks[I].OutputBase.den:=SampleRate;
    end;
    CheckNative(FOutput.AddCopyStream(FTracks[I].Source, FTracks[I].OutputBase, OutputIndex), mecUnsupported, 'Add stream');
    FTracks[I].Info.OutputIndex:=OutputIndex;
    FTracks[I].Offset:=av_rescale_q(FCut, MicroBase, FTracks[I].Source.time_base);
    PostMediaMessage(mmlInfo, 'Copying stream ' + IntToStr(FTracks[I].Info.SourceIndex) + ' (' + FTracks[I].Info.CodecName +
      ') to output stream ' + IntToStr(OutputIndex));
  end;
  CopyMetadata;
  CopyChapters;
  Options:=nil;
  try
    MakeOptions(FSettings.Options, Options);
    FOperation.RestartTimeout;
    CheckNative(FOutput.WriteHeader(Options, FOperation.Interrupt), mecInputOutput, 'Write header');
    RequireConsumed(Options, 'Write header');
  finally
    av_dict_free(@Options);
  end;
end;

procedure TRemuxSession.WriteCoverArt;
var
  I: Integer;
begin
  // Demuxers queue attached pictures only once, before any seek.
  for I:=0 to Length(FTracks) - 1 do
    if FTracks[I].CoverArt AND (FTracks[I].Source.attached_pic.size > 0) then
    begin
      av_packet_unref(FPacket);
      CheckNative(av_packet_ref(FPacket, @FTracks[I].Source.attached_pic), mecInputOutput, 'Copy cover art');
      FPacket.pts:=0;
      FPacket.dts:=0;
      FTracks[I].Offset:=0;
      WriteTimedPacket(FTracks[I], FPacket);
    end;
end;

// The sound a packet decodes to, even if its container shortens the last one.
function TRemuxSession.PacketLength(const ATrack: TRemuxTrack; APacket: PAVPacket): Int64;
var
  Samples: Integer;
begin
  Result:=ToMicroseconds(APacket.duration, ATrack.Source.time_base);
  if (ATrack.Info.Kind <> mkAudio) OR (ATrack.Source.codecpar.sample_rate <= 0) then
    Exit;
  Samples:=av_get_audio_frame_duration2(ATrack.Source.codecpar, APacket.size);
  if Samples > 0 then
    Result:=Int64(Samples) * 1000000 DIV ATrack.Source.codecpar.sample_rate;
end;

function TRemuxSession.SampleBase(const ATrack: TRemuxTrack): TAVRational;
begin
  Result.num:=1;
  Result.den:=ATrack.Source.codecpar.sample_rate;
end;

// One tick of the source clock: both the first and the current time are rounded.
function TRemuxSession.SampleSlack(const ATrack: TRemuxTrack): Int64;
begin
  Result:=av_rescale_q(1, ATrack.Source.time_base, SampleBase(ATrack)) + 1;
end;

// Output time in samples for a source time from a coarse clock. Counting samples
// avoids the jitter of that clock, which players and decoders take for gaps.
function TRemuxSession.SampleTime(var ATrack: TRemuxTrack; ATime: Int64; ASamples: Integer; AJoint: Int64): Int64;
var
  Slack: Int64;
begin
  Result:=av_rescale_q(ATime, ATrack.Source.time_base, SampleBase(ATrack));
  Slack:=SampleSlack(ATrack);
  if ATrack.ClockState = AV_NOPTS_VALUE then
  begin
    ATrack.ClockOffset:=av_rescale_q(ATrack.Offset, ATrack.Source.time_base, SampleBase(ATrack));
    if ATrack.Align then
      ATrack.ClockOffset:=Result - av_rescale_q(AJoint, MicroBase, SampleBase(ATrack));
    ATrack.Align:=False;
  end else
  if Abs(Result - ATrack.ClockState) <= Slack then
    Result:=ATrack.ClockState
  else
  // A slightly different rate is followed in small steps, a real gap is kept.
  if Abs(Result - ATrack.ClockState) <= 2 * Slack then
    if Result > ATrack.ClockState then
      Dec(Result, Slack)
    else
      Inc(Result, Slack);
  ATrack.ClockState:=Result + ASamples;
  Dec(Result, ATrack.ClockOffset);
end;

procedure TRemuxSession.WriteTimedPacket(var ATrack: TRemuxTrack; APacket: PAVPacket);
var
  Minimum, EndTime, Length, Joint: Int64;
  Samples: Integer;
  Untimed: Boolean;
begin
  Joint:=ATrack.OutputEnd;
  Untimed:=(FOutput.FormatContext.oformat.flags AND AVFMT_NOTIMESTAMPS) <> 0;
  if (ATrack.Info.Kind = mkAudio) AND FContinues AND (ATrack.OutputEnd > 0) then
  begin
    Length:=av_rescale_q(PacketLength(ATrack, APacket), MicroBase, ATrack.Source.time_base);
    if Length > APacket.duration then
      APacket.duration:=Length;
    av_packet_side_data_remove(APacket.side_data, @APacket.side_data_elems, AV_PKT_DATA_SKIP_SAMPLES);
  end;
  if APacket.dts <> AV_NOPTS_VALUE then
  begin
    if NOT ATrack.CoverArt AND (APacket.pts <> AV_NOPTS_VALUE) then
    begin
      EndTime:=ToMicroseconds(APacket.pts + APacket.duration, ATrack.Source.time_base);
      if EndTime > FLastEnd then
        FLastEnd:=EndTime;
    end;
    if (ATrack.LastDTS <> AV_NOPTS_VALUE) AND NOT Untimed then
    begin
      Minimum:=ATrack.LastDTS + 1;
      if (FOutput.FormatContext.oformat.flags AND AVFMT_TS_NONSTRICT) <> 0 then
        Minimum:=ATrack.LastDTS;
      if APacket.dts < Minimum then
      begin
        if ToMicroseconds(Minimum - APacket.dts, ATrack.Source.time_base) > MAX_REPAIRED_MICROSECONDS then
          raise EFFmpegMediaError.Create(mecUnsupported, 'Write packet', 'Stream ' + IntToStr(ATrack.Info.SourceIndex) +
            ' has a timeline discontinuity; convert instead of remuxing');
        if FResult.AdjustedTimestamps = 0 then
          PostMediaMessage(mmlWarning, 'Source decode timestamps are not increasing and are moved forward');
        APacket.dts:=Minimum;
        if (APacket.pts <> AV_NOPTS_VALUE) AND (APacket.pts < Minimum) then
          APacket.pts:=Minimum;
        FResult.AdjustedTimestamps:=FResult.AdjustedTimestamps + 1;
      end;
    end;
    ATrack.LastDTS:=APacket.dts;
    ATrack.Timed:=True;
    Dec(APacket.dts, ATrack.Offset);
  end;
  if APacket.pts <> AV_NOPTS_VALUE then
  begin
    Dec(APacket.pts, ATrack.Offset);
    EndTime:=ToMicroseconds(APacket.pts, ATrack.Source.time_base) + PacketLength(ATrack, APacket);
    if EndTime > ATrack.OutputEnd then
      ATrack.OutputEnd:=EndTime;
  end;
  if ATrack.SampleClock AND (APacket.dts <> AV_NOPTS_VALUE) then
  begin
    Samples:=av_get_audio_frame_duration2(ATrack.Source.codecpar, APacket.size);
    if Samples > 0 then
    begin
      APacket.dts:=SampleTime(ATrack, APacket.dts + ATrack.Offset, Samples, Joint);
      if APacket.dts + Samples > av_rescale_q(ATrack.OutputEnd, MicroBase, SampleBase(ATrack)) - SampleSlack(ATrack) then
        ATrack.OutputEnd:=ToMicroseconds(APacket.dts + Samples, SampleBase(ATrack));
      APacket.dts:=av_rescale_q(APacket.dts, SampleBase(ATrack), ATrack.OutputBase);
      APacket.duration:=av_rescale_q(Samples, SampleBase(ATrack), ATrack.OutputBase);
    end else
    begin
      APacket.dts:=av_rescale_q(APacket.dts, ATrack.Source.time_base, ATrack.OutputBase);
      APacket.duration:=av_rescale_q(APacket.duration, ATrack.Source.time_base, ATrack.OutputBase);
    end;
    APacket.pts:=APacket.dts;
  end else
  if av_cmp_q(ATrack.Source.time_base, ATrack.OutputBase) <> 0 then
    av_packet_rescale_ts(APacket, ATrack.Source.time_base, ATrack.OutputBase);
  FOperation.RestartTimeout;
  CheckNative(FOutput.WritePacket(APacket, ATrack.Info.OutputIndex), mecInputOutput, 'Write packet');
  ATrack.Info.Packets:=ATrack.Info.Packets + 1;
  ATrack.Info.Bytes:=ATrack.Info.Bytes + APacket.size;
  FResult.Packets:=FResult.Packets + 1;
  FResult.Bytes:=FResult.Bytes + APacket.size;
end;

procedure TRemuxSession.ReleaseHeld(var ATrack: TRemuxTrack; ANextDTS: Int64);
var
  Step, Value, Swap: Int64;
  Times: Array of Int64;
  I, J: Integer;
begin
  if ATrack.HeldCount = 0 then
    Exit;
  Step:=ATrack.Held[0].duration;
  if (Step <= 0) AND (ATrack.Source.avg_frame_rate.num > 0) AND (ATrack.Source.avg_frame_rate.den > 0) then
    Step:=av_rescale_q(1, av_inv_q(ATrack.Source.avg_frame_rate), ATrack.Source.time_base);
  if Step <= 0 then
    Step:=1;
  if ANextDTS = AV_NOPTS_VALUE then
  begin
    // No packet had a decode time. Decode order follows display order, shifted
    // by the reorder depth so that no packet decodes after it is displayed.
    SetLength(Times, ATrack.HeldCount);
    for I:=0 to ATrack.HeldCount - 1 do
      Times[I]:=ATrack.Held[I].pts;
    for I:=1 to ATrack.HeldCount - 1 do
      for J:=I downto 1 do
        if Times[J] < Times[J - 1] then
        begin
          Swap:=Times[J];
          Times[J]:=Times[J - 1];
          Times[J - 1]:=Swap;
        end;
    for I:=0 to ATrack.HeldCount - 1 do
      ATrack.Held[I].dts:=Times[I] - Int64(ATrack.Source.codecpar.video_delay) * Step;
  end else
  begin
    // Extrapolate backward from the first decode time the demuxer supplied.
    Value:=ANextDTS;
    for I:=ATrack.HeldCount - 1 downto 0 do
    begin
      Dec(Value, Step);
      if Value > ATrack.Held[I].pts then
        Value:=ATrack.Held[I].pts;
      ATrack.Held[I].dts:=Value;
    end;
  end;
  J:=ATrack.HeldCount;
  for I:=0 to J - 1 do
  begin
    WriteTimedPacket(ATrack, ATrack.Held[I]);
    av_packet_unref(ATrack.Held[I]);
  end;
  for I:=0 to J - 1 do
    av_packet_free(@ATrack.Held[I]);
  ATrack.HeldCount:=0;
end;

procedure TRemuxSession.SubmitPacket(var ATrack: TRemuxTrack);
var
  Reordered: Boolean;
  Held: PAVPacket;
begin
  if (FOutput.FormatContext.oformat.flags AND AVFMT_NOTIMESTAMPS) <> 0 then
  begin
    WriteTimedPacket(ATrack, FPacket);
    Exit;
  end;
  Reordered:=(ATrack.Info.Kind = mkVideo) AND (ATrack.Source.codecpar.video_delay > 0);
  if (FPacket.pts = AV_NOPTS_VALUE) AND ((FPacket.dts = AV_NOPTS_VALUE) OR Reordered) then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Read source', 'Stream ' + IntToStr(ATrack.Info.SourceIndex) +
      ' carries incomplete timestamps; convert instead of remuxing');
  if FPacket.pts = AV_NOPTS_VALUE then
    FPacket.pts:=FPacket.dts;
  if FPacket.dts = AV_NOPTS_VALUE then
  begin
    if NOT Reordered then
      FPacket.dts:=FPacket.pts
    else
    if ATrack.Timed then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Read source', 'Stream ' + IntToStr(ATrack.Info.SourceIndex) +
        ' loses decode timestamps; convert instead of remuxing')
    else
    begin
      if ATrack.HeldCount >= MAX_HELD_PACKETS then
        raise EFFmpegMediaError.Create(mecUnsupported, 'Read source', 'Too many leading packets without decode timestamps');
      Held:=av_packet_clone(FPacket);
      if NOT Assigned(Held) then
        raise EFFmpegMediaError.Create(mecInputOutput, 'Read source', 'Cannot retain packet');
      if ATrack.HeldCount = Length(ATrack.Held) then
        SetLength(ATrack.Held, ATrack.HeldCount + 8);
      ATrack.Held[ATrack.HeldCount]:=Held;
      Inc(ATrack.HeldCount);
      Exit;
    end;
  end;
  ReleaseHeld(ATrack, FPacket.dts);
  WriteTimedPacket(ATrack, FPacket);
end;

procedure TRemuxSession.HoldTail(var ATrack: TRemuxTrack);
var
  Packet: PAVPacket;
begin
  Packet:=av_packet_clone(FPacket);
  if NOT Assigned(Packet) then
    raise EFFmpegMediaError.Create(mecInputOutput, 'Read source', 'Cannot retain packet');
  if ATrack.TailCount = Length(ATrack.Tail) then
    SetLength(ATrack.Tail, ATrack.TailCount + 8);
  ATrack.Tail[ATrack.TailCount]:=Packet;
  Inc(ATrack.TailCount);
end;

procedure TRemuxSession.WriteTail(var ATrack: TRemuxTrack; AReferenced: Boolean);
var
  I: Integer;
  Time: Int64;
begin
  // Unreferenced packets are dropped, except pictures displayed before an
  // already written reference: omitting those would leave a playback hole.
  for I:=0 to ATrack.TailCount - 1 do
  begin
    Time:=ATrack.Tail[I].pts;
    if Time = AV_NOPTS_VALUE then
      Time:=ATrack.Tail[I].dts;
    Time:=ToMicroseconds(Time, ATrack.Source.time_base);
    if AReferenced OR (Time < ATrack.LastDisplay) then
    begin
      av_packet_unref(FPacket);
      av_packet_move_ref(FPacket, ATrack.Tail[I]);
      SubmitPacket(ATrack);
      if Time > ATrack.LastDisplay then
        ATrack.LastDisplay:=Time;
    end;
  end;
  for I:=0 to ATrack.TailCount - 1 do
    av_packet_free(@ATrack.Tail[I]);
  ATrack.TailCount:=0;
end;

function TRemuxSession.AcceptPacket(var ATrack: TRemuxTrack): Boolean;
var
  Length: Int64;
  Time, Order: Int64;
  Key: Boolean;
begin
  Result:=False;
  if ATrack.CoverArt OR ATrack.Done then
    Exit;
  Time:=FPacket.pts;
  if Time = AV_NOPTS_VALUE then
    Time:=FPacket.dts;
  if Time = AV_NOPTS_VALUE then
  begin
    if FUseCut OR (FFinish <> High(Int64)) then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Select range', 'Source packets carry no timestamps; convert instead of remuxing');
    Exit(True);
  end;
  Order:=FPacket.dts;
  if Order = AV_NOPTS_VALUE then
    Order:=Time;
  Time:=ToMicroseconds(Time, ATrack.Source.time_base);
  Order:=ToMicroseconds(Order, ATrack.Source.time_base);
  if FJoined AND (ATrack.Info.Kind = mkAudio) AND NOT ATrack.Started then
  begin
    // Skip encoder priming and whatever the previous part's sound still covers.
    Length:=PacketLength(ATrack, FPacket);
    if FBase + Time - FCut < ATrack.OutputEnd - Length DIV 2 then
      Exit;
    ATrack.Started:=True;
    if FBase + Time - FCut <= ATrack.OutputEnd + Length then
    begin
      // Continue exactly where the last packet ended. The sound moves by less than
      // a packet, and the next part starts from its true position again.
      Length:=FPacket.pts - av_rescale_q(ATrack.OutputEnd, MicroBase, ATrack.Source.time_base);
      if ATrack.LastDTS <> AV_NOPTS_VALUE then
        ATrack.LastDTS:=ATrack.LastDTS + Length - ATrack.Offset;
      ATrack.Offset:=Length;
      ATrack.Align:=True;
    end;
  end;
  if FUseCut then
  begin
    if ATrack.Info.Kind = mkVideo then
    begin
      if NOT ATrack.Started then
      begin
        Key:=(FPacket.flags AND AV_PKT_FLAG_KEY) <> 0;
        if NOT Key OR (Time < FCut) then
          Exit;
        ATrack.Started:=True;
        ATrack.FirstPTS:=Time;
      end;
      // Leading pictures of an open GOP reference frames before the cut.
      if Time < ATrack.FirstPTS then
        Exit;
    end else
    if Time < FCut then
      Exit;
  end;
  if (ATrack.Info.Kind = mkVideo) AND (FFinish <> High(Int64)) then
  begin
    // A picture displayed past the end may still be a reference for wanted
    // pictures that follow it in decode order. Defer the decision until then.
    if (Time >= FFinish) OR (ATrack.TailCount > 0) then
    begin
      HoldTail(ATrack);
      if Time < FFinish then
        WriteTail(ATrack, True)
      else
      if (Order >= FFinish) AND (Order >= ATrack.LastDisplay) then
      begin
        WriteTail(ATrack, False);
        ATrack.Done:=True;
      end;
      Exit;
    end;
    if Time > ATrack.LastDisplay then
      ATrack.LastDisplay:=Time;
  end else
  if Time >= FFinish then
  begin
    ATrack.Done:=True;
    Exit;
  end;
  Result:=True;
end;

procedure TRemuxSession.CopyPackets;
var
  I, Track: Integer;

  function RangeFinished: Boolean;
  var
    J: Integer;
  begin
    // Sparse subtitle/data streams may never deliver a packet past the end.
    Result:=FReference >= 0;
    for J:=0 to Length(FTracks) - 1 do
      if FTracks[J].Primary AND NOT FTracks[J].Done then
        Result:=False;
  end;

begin
  if NOT FJoined then
    WriteCoverArt;
  while NOT RangeFinished AND ReadPacket do
  begin
    // Demuxers may announce additional streams while reading.
    if (FPacket.stream_index < 0) OR (FPacket.stream_index >= Length(FMap)) then
      Continue;
    Track:=FMap[FPacket.stream_index];
    if Track < 0 then
      Continue;
    if AcceptPacket(FTracks[Track]) then
      SubmitPacket(FTracks[Track]);
    Report(mpsProcessing, False);
  end;
  for I:=0 to Length(FTracks) - 1 do
  begin
    WriteTail(FTracks[I], False);
    ReleaseHeld(FTracks[I], AV_NOPTS_VALUE);
  end;
  if (FReference >= 0) AND (FTracks[FReference].Info.Packets = 0) then
    raise EFFmpegMediaError.Create(mecPositionUnavailable, 'Copy packets', 'The selected range contains no packets');
end;

function TRemuxSession.LocateStart(const ASource: String; AStreamIndex: Integer): TMediaTime;
begin
  FPlanning:=True;
  OpenInput(ASource, False);
  if AStreamIndex >= Integer(FInput.FormatContext.nb_streams) then
    raise EFFmpegMediaError.Create(mecInputOutput, 'Join', 'Source changed while joining: ' + ASource);
  SetLength(FTracks, 1);
  FReference:=0;
  FTracks[0].Source:=PPtrIdx(FInput.FormatContext.streams, AStreamIndex);
  FTracks[0].Info.Kind:=mkVideo;
  ResolveRange;
  if FUseCut then
    FindCut;
  Result:=TMediaTime.FromMicroseconds(FCut - FOrigin);
end;

procedure TRemuxSession.DescribeTracks(const AParts: TRemuxParts);
var
  Source, Copied: PAVStream;
  I, Part, Opened: Integer;
begin
  FBlank:=avformat_alloc_context();
  if NOT Assigned(FBlank) then
    raise EFFmpegMediaError.Create(mecInputOutput, 'Join', 'Cannot allocate track descriptions');
  Opened:=-1;
  for I:=0 to Length(AParts[0].StreamIndexes) - 1 do
  begin
    Part:=0;
    while AParts[Part].StreamIndexes[I] < 0 do
      Inc(Part);
    if Part <> Opened then
    begin
      av_packet_free(@FPacket);
      FreeAndNil(FInput);
      OpenInput(AParts[Part].Source, False);
      Opened:=Part;
    end;
    if AParts[Part].StreamIndexes[I] >= Integer(FInput.FormatContext.nb_streams) then
      raise EFFmpegMediaError.Create(mecInputOutput, 'Join', 'Source changed while joining: ' + AParts[Part].Source);
    Source:=PPtrIdx(FInput.FormatContext.streams, AParts[Part].StreamIndexes[I]);
    Copied:=avformat_new_stream(FBlank, nil);
    if NOT Assigned(Copied) then
      raise EFFmpegMediaError.Create(mecInputOutput, 'Join', 'Cannot allocate track descriptions');
    CheckNative(avcodec_parameters_copy(Copied.codecpar, Source.codecpar), mecInputOutput, 'Describe tracks');
    CheckNative(av_dict_copy(@Copied.metadata, Source.metadata, 0), mecInputOutput, 'Describe tracks');
    Copied.time_base:=Source.time_base;
    Copied.disposition:=Source.disposition;
  end;
  av_packet_free(@FPacket);
  FreeAndNil(FInput);
end;

// Tracks that begin with a later source. SelectStreams has added the others.
procedure TRemuxSession.AddMissingTracks(const AIndexes: TMediaStreamIndexes);
var
  I, J: Integer;
begin
  for I:=0 to Length(AIndexes) - 1 do
    if AIndexes[I] < 0 then
    begin
      SetLength(FTracks, Length(FTracks) + 1);
      for J:=High(FTracks) downto I + 1 do
        FTracks[J]:=FTracks[J - 1];
      for J:=0 to Length(FMap) - 1 do
        if FMap[J] >= I then
          Inc(FMap[J]);
      FTracks[I]:=Default(TRemuxTrack);
      FTracks[I].Source:=PPtrIdx(FBlank.streams, I);
      FTracks[I].Info.SourceIndex:=-1;
      FTracks[I].Info.OutputIndex:=-1;
      FTracks[I].Info.Kind:=mkSubtitle;
      FTracks[I].Info.CodecName:=UTF8PtrToString(avcodec_get_name(FTracks[I].Source.codecpar.codec_id));
      FTracks[I].FirstPTS:=AV_NOPTS_VALUE;
      FTracks[I].LastDTS:=AV_NOPTS_VALUE;
      FTracks[I].LastDisplay:=Low(Int64);
    end;
end;

procedure TRemuxSession.NextSource(const APart: TRemuxPart);
var
  VideoEnd, AudioEnd, Output: Int64;
  OldBases: Array of TAVRational;
  I: Integer;
begin
  VideoEnd:=0;
  AudioEnd:=0;
  SetLength(OldBases, Length(FTracks));
  for I:=0 to Length(FTracks) - 1 do
  begin
    OldBases[I]:=FTracks[I].Source.time_base;
    if FTracks[I].Info.Kind = mkVideo then
      VideoEnd:=FTracks[I].OutputEnd
    else
    if (FTracks[I].Info.Kind = mkAudio) AND (FTracks[I].OutputEnd > AudioEnd) then
      AudioEnd:=FTracks[I].OutputEnd;
  end;
  FBase:=VideoEnd;
  if AudioEnd > VideoEnd + JOIN_TOLERANCE then
    FBase:=AudioEnd;
  FJoined:=True;
  av_packet_free(@FPacket);
  FreeAndNil(FInput);
  FSettings.Start:=APart.Start;
  FSettings.Duration:=APart.Duration;
  FUseCut:=False;
  FKeyframeCut:=False;
  OpenInput(APart.Source, False);
  SetLength(FMap, FInput.FormatContext.nb_streams);
  for I:=0 to Length(FMap) - 1 do
  begin
    FMap[I]:=-1;
    PPtrIdx(FInput.FormatContext.streams, I).discard:=AVDISCARD_ALL;
  end;
  for I:=0 to Length(FTracks) - 1 do
  begin
    if APart.StreamIndexes[I] >= Length(FMap) then
      raise EFFmpegMediaError.Create(mecInputOutput, 'Join', 'Source changed while joining: ' + APart.Source);
    if APart.StreamIndexes[I] < 0 then
      FTracks[I].Source:=PPtrIdx(FBlank.streams, I)
    else
    begin
      FMap[APart.StreamIndexes[I]]:=I;
      FTracks[I].Source:=PPtrIdx(FInput.FormatContext.streams, APart.StreamIndexes[I]);
      FTracks[I].Source.discard:=AVDISCARD_DEFAULT;
    end;
    FTracks[I].Started:=False;
    FTracks[I].Timed:=False;
    FTracks[I].Done:=False;
    FTracks[I].FirstPTS:=AV_NOPTS_VALUE;
    FTracks[I].LastDisplay:=Low(Int64);
    FTracks[I].ClockState:=AV_NOPTS_VALUE;
    FTracks[I].Align:=False;
    FTracks[I].SampleClock:=(FTracks[I].Info.Kind = mkAudio) AND (FTracks[I].Source.codecpar.sample_rate > 0) AND
      (Int64(FTracks[I].Source.time_base.num) * FTracks[I].Source.codecpar.sample_rate > FTracks[I].Source.time_base.den);
  end;
  ResolveRange;
  if FUseCut then
    FindCut;
  FLastEnd:=FCut;
  for I:=0 to Length(FTracks) - 1 do
  begin
    Output:=FTracks[I].LastDTS;
    if Output <> AV_NOPTS_VALUE then
      Output:=av_rescale_q_rnd(Output - FTracks[I].Offset, OldBases[I], FTracks[I].Source.time_base, Ord(AV_ROUND_UP));
    FTracks[I].Offset:=av_rescale_q(FCut - FBase, MicroBase, FTracks[I].Source.time_base);
    if Output <> AV_NOPTS_VALUE then
      Output:=Output + FTracks[I].Offset;
    FTracks[I].LastDTS:=Output;
  end;
  PostMediaMessage(mmlInfo, 'Appending ' + ExtractFileName(APart.Source) + ' at ' + SecondsText(FBase));
end;

procedure TRemuxSession.Run(const ASource, ADestination: String; AUseURL: Boolean; var AParts: TRemuxParts; const ATotal: TMediaTime);
var
  Packets: Int64;
  OutputFormat: PAVOutputFormat;
  Name: UTF8String;
  Streams: TMediaRemuxStreams;
  I: Integer;
begin
  FTotal:=ATotal;
  FContinues:=Length(AParts) > 1;
  Report(mpsOpening, True);
  if FSettings.Network.Enabled AND (FSettings.MuxerName = '') then
    FSettings.MuxerName:=OutputMuxer(ADestination, FSettings.Network);
  Name:=StringToUTF8String(FSettings.MuxerName);
  if FSettings.MuxerName <> '' then
    OutputFormat:=av_guess_format(PAnsiChar(Name), nil, nil)
  else
  begin
    Name:=StringToUTF8String(ExtractFileName(ADestination));
    OutputFormat:=av_guess_format(nil, PAnsiChar(Name), nil);
  end;
  if NOT Assigned(OutputFormat) OR ((OutputFormat.flags AND AVFMT_NOFILE) <> 0) then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Select muxer', 'No file muxer matches the requested name or destination extension');
  FResult.MuxerName:=UTF8PtrToString(OutputFormat.name);
  // Muxers registered under several names accept their first alias.
  if Pos(',', FResult.MuxerName) > 0 then
    FResult.MuxerName:=Copy(FResult.MuxerName, 1, Pos(',', FResult.MuxerName) - 1);

  if Length(AParts) > 0 then
    DescribeTracks(AParts);
  OpenInput(ASource, AUseURL);
  SelectStreams(OutputFormat);
  if Length(AParts) > 0 then
    AddMissingTracks(AParts[0].StreamIndexes);
  ResolveRange;
  if FUseCut then
    FindCut;
  FLastEnd:=FCut;
  CreateOutput(ADestination);
  Report(mpsProcessing, True);
  CopyPackets;
  FResult.ActualStart:=TMediaTime.FromMicroseconds(FCut - FOrigin);
  FResult.RequestedStart:=TMediaTime.FromMicroseconds(FTarget - FOrigin);
  for I:=0 to Length(AParts) - 1 do
  begin
    if I > 0 then
    begin
      Packets:=FTracks[FReference].Info.Packets;
      FContinues:=I < High(AParts);
      NextSource(AParts[I]);
      CopyPackets;
      if FTracks[FReference].Info.Packets = Packets then
        raise EFFmpegMediaError.Create(mecPositionUnavailable, 'Join', 'The selected range contains no packets: ' + AParts[I].Source);
    end;
    AParts[I].Position:=TMediaTime.FromMicroseconds(FBase);
  end;
  Report(mpsFinalizing, True);
  FOperation.RestartTimeout;
  FinishOutput(FOutput, FPacer, FOperation);
  FreeAndNil(FOutput);
  if Assigned(FFile) then
    FFile.Publish;

  FResult.Duration:=TMediaTime.FromMicroseconds(FBase + FLastEnd - FCut);
  FResult.ElapsedMilliseconds:=MediaClock - FStarted;
  SetLength(Streams, Length(FTracks));
  for I:=0 to Length(FTracks) - 1 do
    Streams[I]:=FTracks[I].Info;
  FResult.Streams:=Streams;
  Report(mpsCompleted, True);
end;

function RemuxInput(const ASource, ADestination: String; AUseURL: Boolean; const ASettings: TMediaRemuxSettings;
  AProgress: TMediaProgressCallback; const AToken: IMediaCancellationToken): TMediaRemuxResult;
var
  Parts: TRemuxParts;
  Session: TRemuxSession;
begin
  ASettings.Validate;
  if AUseURL then
    ValidateHTTPURL(ASource)
  else
    RequireOtherDestinations(ASource, ADestination, ASettings.Network);
  Session:=TRemuxSession.Create(ASettings, AProgress, AToken);
  try
    Parts:=nil;
    Session.Run(ASource, ADestination, AUseURL, Parts, TMediaTime.Unknown);
    Result:=Session.Outcome;
  finally
    Session.Free;
  end;
end;

function FindRemuxStart(const ASource: String; const AStart: TMediaTime; AStreamIndex: Integer; const AInput: TMediaInputSettings;
  const AToken: IMediaCancellationToken): TMediaTime;
var
  Session: TRemuxSession;
  Settings: TMediaRemuxSettings;
begin
  Settings:=TMediaRemuxSettings.Default;
  Settings.Input:=AInput;
  Settings.Start:=AStart;
  Session:=TRemuxSession.Create(Settings, nil, AToken);
  try
    Result:=Session.LocateStart(ASource, AStreamIndex);
  finally
    Session.Free;
  end;
end;

function RemuxParts(var AParts: TRemuxParts; const ADestination: String; const ASettings: TMediaRemuxSettings; const ATotal: TMediaTime;
  AProgress: TMediaProgressCallback; const AToken: IMediaCancellationToken): TMediaRemuxResult;
var
  Session: TRemuxSession;
  Settings: TMediaRemuxSettings;
  Present: TMediaStreamIndexes;
  I: Integer;
begin
  Settings:=ASettings;
  Present:=nil;
  for I:=0 to Length(AParts[0].StreamIndexes) - 1 do
    if AParts[0].StreamIndexes[I] >= 0 then
    begin
      SetLength(Present, Length(Present) + 1);
      Present[High(Present)]:=AParts[0].StreamIndexes[I];
    end;
  Settings.StreamIndexes:=Present;
  Settings.Start:=AParts[0].Start;
  Settings.Duration:=AParts[0].Duration;
  Settings.Validate;
  Session:=TRemuxSession.Create(Settings, AProgress, AToken);
  try
    Session.Run(AParts[0].Source, ADestination, False, AParts, ATotal);
    Result:=Session.Outcome;
  finally
    Session.Free;
  end;
end;

end.
