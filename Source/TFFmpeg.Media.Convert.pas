unit TFFmpeg.Media.Convert;

interface

uses
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Events,
  TFFmpeg.Media.Reader,
  TFFmpeg.Media.Filters,
  TFFmpeg.Media.Writer,
  TFFmpeg.Media.Images;

type
  TMediaMetadataPolicy = (mmpStripSource, mmpCopyContainerText);
  TMediaVideoTimingPolicy = (mvpPreserveTiming, mvpConstantRate);

  TMediaAudioConvertSettings = record
  private
    FInput: TMediaInputSettings;
    FAudioStreamIndex: Integer;
    FOutput: TMediaWriterSettings;
    FStart: TMediaTime;
    FDuration: TMediaTime;
    FFilters: TMediaAudioFilters;
    FSpeed: Double;
    FMetadataPolicy: TMediaMetadataPolicy;
    FProgressIntervalMilliseconds: Cardinal;
  public
    class function OggOpus(AChannels: Integer = 2; ABitRate: Int64 = 128000): TMediaAudioConvertSettings; static;
    class function MP3(AChannels: Integer = 2; ABitRate: Int64 = 192000): TMediaAudioConvertSettings; static;
    // Lossless 16-bit at the sample rate and mono/stereo layout of the source.
    class function FLAC: TMediaAudioConvertSettings; static;
    procedure Validate;
    property Input: TMediaInputSettings read FInput write FInput;
    property AudioStreamIndex: Integer read FAudioStreamIndex write FAudioStreamIndex;
    // A zero audio sample rate or channel count is taken from the source.
    property Output: TMediaWriterSettings read FOutput write FOutput;
    // Exact range relative to the presentation start; output begins at zero.
    // Unknown converts from the beginning or to the end. A source that ends
    // earlier yields a shorter output. A nonzero start needs a seekable source.
    property Start: TMediaTime read FStart write FStart;
    property Duration: TMediaTime read FDuration write FDuration;
    property Filters: TMediaAudioFilters read FFilters write FFilters;
    // Playback speed from 0.1 to 10 at the original pitch; zero means normal.
    // The range above is measured in the source, filter times in the output.
    property Speed: Double read FSpeed write FSpeed;
    property MetadataPolicy: TMediaMetadataPolicy read FMetadataPolicy write FMetadataPolicy;
    property ProgressIntervalMilliseconds: Cardinal read FProgressIntervalMilliseconds write FProgressIntervalMilliseconds;
  end;

  TMediaAVConvertSettings = record
  private
    FInput: TMediaInputSettings;
    FVideoStreamIndex: Integer;
    FAudioStreamIndex: Integer;
    FOutput: TMediaWriterSettings;
    FImage: TMediaImageSettings;
    FStart: TMediaTime;
    FDuration: TMediaTime;
    FDeinterlace: TMediaDeinterlace;
    FVideoFilters: TMediaVideoFilters;
    FAudioFilters: TMediaAudioFilters;
    FSpeed: Double;
    FVideoTiming: TMediaVideoTimingPolicy;
    FMetadataPolicy: TMediaMetadataPolicy;
    FProgressIntervalMilliseconds: Cardinal;
  public
    // Without arguments, the displayed size and frame rate follow the source and
    // encoding uses high constant quality. With arguments, H.264 instead targets
    // 2 Mbit/s; change Output.Video.Quality or BitRate to choose.
    class function H264OpusMatroska: TMediaAVConvertSettings; overload; static;
    class function H264OpusMatroska(AWidth, AHeight: Integer; const AFrameRate: TMediaRate): TMediaAVConvertSettings; overload; static;
    class function H264AACMP4: TMediaAVConvertSettings; overload; static;
    class function H264AACMP4(AWidth, AHeight: Integer; const AFrameRate: TMediaRate): TMediaAVConvertSettings; overload; static;
    // Usually smaller than H.264 at the same quality; need more encoding time.
    class function HEVCAACMP4: TMediaAVConvertSettings; overload; static;
    class function HEVCAACMP4(AWidth, AHeight: Integer; const AFrameRate: TMediaRate): TMediaAVConvertSettings; overload; static;
    class function AV1OpusWebM: TMediaAVConvertSettings; overload; static;
    class function AV1OpusWebM(AWidth, AHeight: Integer; const AFrameRate: TMediaRate): TMediaAVConvertSettings; overload; static;
    class function VP9OpusWebM: TMediaAVConvertSettings; overload; static;
    class function VP9OpusWebM(AWidth, AHeight: Integer; const AFrameRate: TMediaRate): TMediaAVConvertSettings; overload; static;
    procedure Validate;
    property Input: TMediaInputSettings read FInput write FInput;
    property VideoStreamIndex: Integer read FVideoStreamIndex write FVideoStreamIndex;
    property AudioStreamIndex: Integer read FAudioStreamIndex write FAudioStreamIndex;
    // A zero width, height, sample rate or channel count and an unknown frame
    // rate are taken from the source.
    property Output: TMediaWriterSettings read FOutput write FOutput;
    property Image: TMediaImageSettings read FImage write FImage;
    property VideoTiming: TMediaVideoTimingPolicy read FVideoTiming write FVideoTiming;
    // Exact range relative to the presentation start; output begins at zero.
    // Unknown converts from the beginning or to the end. A source that ends
    // earlier yields a shorter output. A nonzero start needs a seekable source.
    property Start: TMediaTime read FStart write FStart;
    property Duration: TMediaTime read FDuration write FDuration;
    property Deinterlace: TMediaDeinterlace read FDeinterlace write FDeinterlace;
    // Applied in order, before scaling to the output size.
    property VideoFilters: TMediaVideoFilters read FVideoFilters write FVideoFilters;
    property AudioFilters: TMediaAudioFilters read FAudioFilters write FAudioFilters;
    // Playback speed from 0.1 to 10 at the original pitch; zero means normal.
    // The range above is measured in the source, filter times in the output.
    property Speed: Double read FSpeed write FSpeed;
    property MetadataPolicy: TMediaMetadataPolicy read FMetadataPolicy write FMetadataPolicy;
    property ProgressIntervalMilliseconds: Cardinal read FProgressIntervalMilliseconds write FProgressIntervalMilliseconds;
  end;

  TMediaConversionResult = record
  private
    FAudioSamples: Int64;
    FAudioSampleRate: Integer;
    FDuration: TMediaTime;
    FElapsedMilliseconds: UInt64;
    FAudioEncoderName: String;
    FVideoFrames: Int64;
    FVideoEncoderName: String;
    FDuplicatedFrames: Int64;
    FDroppedFrames: Int64;
  public
    property AudioSamples: Int64 read FAudioSamples;
    property AudioSampleRate: Integer read FAudioSampleRate;
    property Duration: TMediaTime read FDuration;
    property ElapsedMilliseconds: UInt64 read FElapsedMilliseconds;
    property AudioEncoderName: String read FAudioEncoderName;
    property VideoFrames: Int64 read FVideoFrames;
    property VideoEncoderName: String read FVideoEncoderName;
    property DuplicatedFrames: Int64 read FDuplicatedFrames;
    property DroppedFrames: Int64 read FDroppedFrames;
  end;

  TMediaConvert = class sealed
  public
    class function MediaFile(const ASource, ADestination: String; const ASettings: TMediaAVConvertSettings;
      AProgress: TMediaProgressCallback = nil; const AToken: IMediaCancellationToken = nil;
      AEvents: TMediaEvents = nil): TMediaConversionResult; static;
    class function MediaURL(const AURL, ADestination: String; const ASettings: TMediaAVConvertSettings;
      AProgress: TMediaProgressCallback = nil; const AToken: IMediaCancellationToken = nil;
      AEvents: TMediaEvents = nil): TMediaConversionResult; static;
    class function AudioFile(const ASource, ADestination: String): TMediaConversionResult; overload; static;
    class function AudioFile(const ASource, ADestination: String; const ASettings: TMediaAudioConvertSettings;
      AProgress: TMediaProgressCallback = nil; const AToken: IMediaCancellationToken = nil;
      AEvents: TMediaEvents = nil): TMediaConversionResult; overload; static;
  end;

implementation

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  libavutil_pixdesc,
  libavutil_pixfmt,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Internal.Events,
  TFFmpeg.Media.Internal.Files,
  TFFmpeg.Media.Internal.Encoder,
  TFFmpeg.Media.Internal.Filters,
  TFFmpeg.Media.Internal.Pixels,
  TFFmpeg.Media.Internal.Images,
  TFFmpeg.Media.Internal.Reader;

procedure ValidateRange(const AStart, ADuration: TMediaTime; const AOperation: String);
begin
  if (AStart.Valid AND ((AStart.Microseconds < 0) OR (AStart.Microseconds > High(Int64) DIV 4))) OR
    (ADuration.Valid AND ((ADuration.Microseconds <= 0) OR (ADuration.Microseconds > High(Int64) DIV 4))) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, AOperation, 'A nonnegative start and positive duration are required');
end;

procedure ValidateSpeed(ASpeed: Double; const AOperation: String);
begin
  if (ASpeed <> 0) AND NOT ((ASpeed >= 0.1) AND (ASpeed <= 10)) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, AOperation, 'A speed from 0.1 to 10 is required');
end;

function EffectiveSpeed(ASpeed: Double): Double;
begin
  Result:=ASpeed;
  if Result = 0 then
    Result:=1;
end;

function AtSpeed(const ATime: TMediaTime; ASpeed: Double): TMediaTime;
begin
  Result:=ATime;
  if Result.Valid AND (EffectiveSpeed(ASpeed) <> 1) then
    Result:=TMediaTime.FromMicroseconds(Round(Result.Microseconds / ASpeed), Result.Estimated);
end;

procedure UseConstantQuality(var AOutput: TMediaWriterSettings);
var
  Video: TMediaVideoEncoding;
begin
  Video:=AOutput.Video;
  Video.Quality:=mvqHigh;
  Video.Threads:=MEDIA_AUTO_THREADS;
  AOutput.Video:=Video;
end;

class function TMediaAVConvertSettings.H264OpusMatroska: TMediaAVConvertSettings;
begin
  Result:=H264OpusMatroska(0, 0, TMediaRate.Unknown);
  UseConstantQuality(Result.FOutput);
end;

class function TMediaAVConvertSettings.H264AACMP4: TMediaAVConvertSettings;
begin
  Result:=H264AACMP4(0, 0, TMediaRate.Unknown);
  UseConstantQuality(Result.FOutput);
end;

class function TMediaAVConvertSettings.H264OpusMatroska(AWidth, AHeight: Integer; const AFrameRate: TMediaRate): TMediaAVConvertSettings;
begin
  Result:=Default(TMediaAVConvertSettings);
  Result.FInput:=TMediaInputSettings.Default;
  Result.FVideoStreamIndex:=-1;
  Result.FAudioStreamIndex:=-1;
  Result.FOutput:=TMediaWriterSettings.H264MP4(AWidth, AHeight, AFrameRate);
  Result.FOutput.MuxerName:='matroska';
  Result.FOutput.Audio:=TMediaAudioEncoding.Opus;
  Result.FOutput.Timing:=mwtPreserve;
  Result.FImage:=TMediaImageSettings.Default;
  Result.FProgressIntervalMilliseconds:=100;
end;

class function TMediaAVConvertSettings.H264AACMP4(AWidth, AHeight: Integer; const AFrameRate: TMediaRate): TMediaAVConvertSettings;
begin
  Result:=H264OpusMatroska(AWidth, AHeight, AFrameRate);
  Result.FOutput.MuxerName:='mp4';
  Result.FOutput.Audio:=TMediaAudioEncoding.AAC;
end;

class function TMediaAVConvertSettings.HEVCAACMP4: TMediaAVConvertSettings;
begin
  Result:=HEVCAACMP4(0, 0, TMediaRate.Unknown);
end;

class function TMediaAVConvertSettings.HEVCAACMP4(AWidth, AHeight: Integer; const AFrameRate: TMediaRate): TMediaAVConvertSettings;
begin
  Result:=H264AACMP4(AWidth, AHeight, AFrameRate);
  Result.FOutput.Video:=TMediaVideoEncoding.HEVC(AWidth, AHeight, AFrameRate);
end;

class function TMediaAVConvertSettings.AV1OpusWebM: TMediaAVConvertSettings;
begin
  Result:=AV1OpusWebM(0, 0, TMediaRate.Unknown);
end;

class function TMediaAVConvertSettings.AV1OpusWebM(AWidth, AHeight: Integer; const AFrameRate: TMediaRate): TMediaAVConvertSettings;
begin
  Result:=H264OpusMatroska(AWidth, AHeight, AFrameRate);
  Result.FOutput.MuxerName:='webm';
  Result.FOutput.Video:=TMediaVideoEncoding.AV1(AWidth, AHeight, AFrameRate);
end;

class function TMediaAVConvertSettings.VP9OpusWebM: TMediaAVConvertSettings;
begin
  Result:=VP9OpusWebM(0, 0, TMediaRate.Unknown);
end;

class function TMediaAVConvertSettings.VP9OpusWebM(AWidth, AHeight: Integer; const AFrameRate: TMediaRate): TMediaAVConvertSettings;
begin
  Result:=H264OpusMatroska(AWidth, AHeight, AFrameRate);
  Result.FOutput.MuxerName:='webm';
  Result.FOutput.Video:=TMediaVideoEncoding.VP9(AWidth, AHeight, AFrameRate);
end;

// Stands in for audio values that only the opened source can supply.
function WithAudioFormat(const AOutput: TMediaWriterSettings): TMediaWriterSettings;
var
  Audio: TMediaAudioEncoding;
begin
  Result:=AOutput;
  Audio:=Result.Audio;
  if Audio.SampleRate = 0 then
    Audio.SampleRate:=48000;
  if Audio.Channels = 0 then
    Audio.Channels:=2;
  Result.Audio:=Audio;
end;

procedure ResolveAudio(const AInfo: TMediaInfo; AStreamIndex: Integer; var AOutput: TMediaWriterSettings);
var
  Audio: TMediaAudioEncoding;
  Streams: TMediaStreams;
  I, SampleRate, Channels: Integer;
begin
  Audio:=AOutput.Audio;
  SampleRate:=Audio.SampleRate;
  Channels:=Audio.Channels;
  Streams:=AInfo.Streams;
  for I:=0 to Length(Streams) - 1 do
    if Streams[I].Index = AStreamIndex then
      ResolveAudioFormat(Streams[I], SampleRate, Channels);
  Audio.SampleRate:=SampleRate;
  Audio.Channels:=Channels;
  AOutput.Audio:=Audio;
end;

procedure TMediaAVConvertSettings.Validate;
var
  Output: TMediaWriterSettings;
  Video: TMediaVideoEncoding;
begin
  FInput.Validate;
  // Stand in for values that only the opened source can supply. The writer
  // validates the resolved settings again.
  Output:=WithAudioFormat(FOutput);
  Video:=Output.Video;
  if Video.Width = 0 then
    Video.Width:=2;
  if Video.Height = 0 then
    Video.Height:=2;
  if NOT Video.FrameRate.Known then
    Video.FrameRate:=TMediaRate.Create(25, 1);
  Output.Video:=Video;
  Output.Validate;
  ValidateRange(FStart, FDuration, 'AV conversion');
  ValidateSpeed(FSpeed, 'AV conversion');
  FImage.Validate;
  if (FVideoStreamIndex < -2) OR (FAudioStreamIndex < -2) OR
    ((NOT FOutput.Video.Enabled OR (FVideoStreamIndex = -2)) AND (NOT FOutput.Audio.Enabled OR (FAudioStreamIndex = -2))) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'AV conversion', 'Select at least one enabled audio/video stream');
  if ((FVideoStreamIndex >= 0) AND NOT FOutput.Video.Enabled) OR ((FAudioStreamIndex >= 0) AND NOT FOutput.Audio.Enabled) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'AV conversion', 'An explicit input mapping requires its output stream enabled');
  if (FOutput.Timing <> mwtPreserve) OR NOT (FVideoTiming IN [mvpPreserveTiming, mvpConstantRate]) OR
    NOT (FMetadataPolicy IN [mmpStripSource, mmpCopyContainerText]) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'AV conversion', 'An explicit supported AV timestamp/metadata policy is required');
  if (FImage.AlphaMode <> mamComposite) OR
    (FOutput.Video.Enabled AND (((FImage.Width <> 0) AND (FImage.Width <> FOutput.Video.Width)) OR
    ((FImage.Height <> 0) AND (FImage.Height <> FOutput.Video.Height)))) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'AV conversion', 'Image settings require composite alpha and dimensions matching the video output');
end;

class function TMediaAudioConvertSettings.OggOpus(AChannels: Integer; ABitRate: Int64): TMediaAudioConvertSettings;
begin
  Result:=Default(TMediaAudioConvertSettings);
  Result.FInput:=TMediaInputSettings.Default;
  Result.FAudioStreamIndex:=-1;
  Result.FOutput:=TMediaWriterSettings.OggOpus(AChannels, ABitRate);
  Result.FProgressIntervalMilliseconds:=100;
end;

class function TMediaAudioConvertSettings.MP3(AChannels: Integer; ABitRate: Int64): TMediaAudioConvertSettings;
begin
  Result:=OggOpus;
  Result.FOutput:=TMediaWriterSettings.MP3(48000, AChannels, ABitRate);
end;

class function TMediaAudioConvertSettings.FLAC: TMediaAudioConvertSettings;
begin
  Result:=OggOpus;
  Result.FOutput:=TMediaWriterSettings.FLAC(0, 0);
end;

procedure TMediaAudioConvertSettings.Validate;
begin
  FInput.Validate;
  WithAudioFormat(FOutput).Validate;
  ValidateRange(FStart, FDuration, 'Audio conversion');
  ValidateSpeed(FSpeed, 'Audio conversion');
  if (FAudioStreamIndex < -1) OR NOT FOutput.Audio.Enabled OR FOutput.Video.Enabled then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Audio conversion', 'Select one audio stream and an audio-only writer');
  if FOutput.Timing <> mwtGenerate then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Audio conversion', 'AudioFile generates a zero-based sample-count timeline');
  if NOT (FMetadataPolicy IN [mmpStripSource, mmpCopyContainerText]) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Audio conversion', 'Unsupported metadata policy');
end;

function MergeMetadata(const ASource, AOverrides: TMediaMetadata): TMediaMetadata;
var
  I, J: Integer;
  Found: Boolean;
begin
  Result:=Copy(AOverrides);
  for I:=0 to Length(ASource) - 1 do
  begin
    Found:=False;
    for J:=0 to Length(AOverrides) - 1 do
      Found:=Found OR SameText(ASource[I].Key, AOverrides[J].Key);
    if NOT Found then
    begin
      SetLength(Result, Length(Result) + 1);
      Result[High(Result)]:=ASource[I];
    end;
  end;
end;

type
  // Cuts decoded audio to a sample-exact range and restarts its clock at zero.
  TAudioRange = record
  private
    FActive: Boolean;
    FStart: TMediaTime;
    FDuration: TMediaTime;
    FRate: Integer;
    FBegan: Boolean;
    FDone: Boolean;
    FOrigin: TMediaTime;
    FCount: Int64;
    FLimit: Int64;
    function Ticks(const ATime: TMediaTime): Int64;
  public
    procedure Open(const AStart, ADuration: TMediaTime; ARate: Integer);
    // Returns nil for a buffer outside the range.
    function Clip(const ABuffer: IMediaAudioBuffer): IMediaAudioBuffer;
    property Done: Boolean read FDone;
  end;

function TAudioRange.Ticks(const ATime: TMediaTime): Int64;
begin
  Result:=ATime.Microseconds DIV 1000000 * FRate + (ATime.Microseconds MOD 1000000 * FRate + 500000) DIV 1000000;
end;

procedure TAudioRange.Open(const AStart, ADuration: TMediaTime; ARate: Integer);
begin
  Self:=Default(TAudioRange);
  FActive:=AStart.Valid OR ADuration.Valid;
  FStart:=TMediaTime.FromMicroseconds(0);
  if AStart.Valid then
    FStart:=AStart;
  FDuration:=ADuration;
  FRate:=ARate;
  FLimit:=High(Int64);
end;

function TAudioRange.Clip(const ABuffer: IMediaAudioBuffer): IMediaAudioBuffer;
var
  Skip, Take: Int64;
  Bytes: TBytes;
  BlockSize: Integer;
  Remaining: TMediaTime;
begin
  if NOT FActive then
    Exit(ABuffer);
  Result:=nil;
  if FDone then
    Exit;
  Skip:=0;
  if NOT FBegan then
  begin
    if NOT ABuffer.Timestamp.Valid then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Select range', 'A range requires known audio timestamps');
    FOrigin:=TMediaTime.FromMicroseconds(0);
    if ABuffer.Timestamp.Compare(FStart) < 0 then
    begin
      Skip:=Ticks(FStart.Subtract(ABuffer.Timestamp));
      if Skip >= ABuffer.SampleCount then
        Exit;
    end else
      FOrigin:=ABuffer.Timestamp.Subtract(FStart);
    if FDuration.Valid then
    begin
      Remaining:=FDuration.Subtract(FOrigin);
      FLimit:=0;
      if Remaining.Microseconds > 0 then
        FLimit:=Ticks(Remaining);
    end;
    FBegan:=True;
  end;
  // The reader guarantees a contiguous sample clock after the first buffer.
  Take:=ABuffer.SampleCount - Skip;
  if Take > FLimit - FCount then
    Take:=FLimit - FCount;
  FDone:=FCount + Take >= FLimit;
  if Take <= 0 then
    Exit;
  BlockSize:=ABuffer.ChannelLayout.Channels * 2;
  if ABuffer.SampleFormat = msfFloat32 then
    BlockSize:=BlockSize * 2;
  Bytes:=ABuffer.CopyBytes;
  if Take < ABuffer.SampleCount then
    Bytes:=Copy(Bytes, Integer(Skip) * BlockSize, Integer(Take) * BlockSize);
  Result:=TMediaFrames.CopyAudio(Bytes, Integer(Take), ABuffer.SampleRate, ABuffer.SampleFormat, ABuffer.ChannelLayout,
    FOrigin.Add(TMediaTime.FromTicks(FCount, TMediaRate.Create(1, FRate))), ABuffer.StreamIndex);
  Inc(FCount, Take);
end;

// Positions the reader so that every selected stream delivers a sample at or
// before the start, unless the source itself has none. Decoders also need this
// run-up: the first samples after a seek may be incomplete.
procedure SeekRange(const AReader: IMediaReader; const AStart: TMediaTime; AVideo, AAudio: Boolean; const AOperation: String);
var
  Back, Position: Int64;
  Sample: IMediaSample;
  VideoSeen, AudioSeen, Late: Boolean;
begin
  if NOT AStart.Valid OR (AStart.Microseconds = 0) then
    Exit;
  if AReader.Info.Duration.Valid AND NOT AReader.Info.Duration.Estimated AND (AStart.Compare(AReader.Info.Duration) >= 0) then
    raise EFFmpegMediaError.Create(mecPositionUnavailable, AOperation, 'Start is beyond the end of the source');
  Back:=1000000;
  while True do
  begin
    Position:=AStart.Microseconds - Back;
    if Position <= 0 then
      Break;
    AReader.Seek(TMediaTime.FromMicroseconds(Position));
    VideoSeen:=NOT AVideo;
    AudioSeen:=NOT AAudio;
    Late:=False;
    while NOT Late AND NOT (VideoSeen AND AudioSeen) do
    begin
      case AReader.ReadSample(Sample) of
        mrsEndOfInput:
          begin
            Late:=True;
            Break;
          end;
        mrsCancelled: raise EMediaCancelled.Create(AOperation);
        mrsTimedOut: raise EMediaTimedOut.Create(AOperation);
      end;
      if NOT Sample.Timestamp.Valid then
        raise EFFmpegMediaError.Create(mecUnsupported, AOperation, 'A range requires known presentation timestamps');
      Late:=Sample.Timestamp.Compare(AStart) > 0;
      if Sample.Kind = mkVideo then
        VideoSeen:=True
      else
        AudioSeen:=True;
    end;
    if NOT Late then
    begin
      AReader.Seek(TMediaTime.FromMicroseconds(Position));
      Exit;
    end;
    Back:=Back * 8;
  end;
  AReader.Seek(TMediaTime.FromMicroseconds(0));
end;

function RangeTotal(const ATotal, AStart, ADuration: TMediaTime): TMediaTime;
begin
  Result:=ATotal;
  if Result.Valid AND AStart.Valid then
    Result:=Result.Subtract(AStart);
  if ADuration.Valid AND (NOT Result.Valid OR (Result.Compare(ADuration) > 0)) then
    Result:=ADuration;
end;

class function TMediaConvert.AudioFile(const ASource, ADestination: String): TMediaConversionResult;
begin
  Result:=AudioFile(ASource, ADestination, TMediaAudioConvertSettings.OggOpus);
end;

function ConvertAudioInput(const ASource, ADestination: String; const ASettings: TMediaAudioConvertSettings;
  AProgress: TMediaProgressCallback; const AToken: IMediaCancellationToken): TMediaConversionResult;
var
  Reader, Source: IMediaReader;
  Stage: TMediaFilterStage;
  Limit: TMediaTime;
  Writer: IMediaWriter;
  ReaderSettings: TMediaReaderSettings;
  WriterSettings: TMediaWriterSettings;
  Sample: IMediaSample;
  Buffer: IMediaAudioBuffer;
  Status: TMediaReadStatus;
  Streams: TMediaStreams;
  TotalDuration: TMediaTime;
  ProcessedTime: TMediaTime;
  Started, LastProgress: UInt64;
  ProcessedBytes, Samples, AddedBytes: Int64;
  Selected, I: Integer;
  Range: TAudioRange;

  procedure Report(AStage: TMediaProgressStage; AForce: Boolean);
  begin
    ReportMediaProgress(AProgress, ASettings.ProgressIntervalMilliseconds, AStage, TotalDuration, ProcessedTime,
      ProcessedBytes, Started, LastProgress, AForce);
  end;

begin
  Result:=Default(TMediaConversionResult);
  ASettings.Validate;
  RequireDifferentFiles(ASource, ADestination);
  Started:=MediaClock;
  LastProgress:=Started;
  Samples:=0;
  ProcessedBytes:=0;
  ProcessedTime:=TMediaTime.FromMicroseconds(0);
  TotalDuration:=TMediaTime.Unknown;
  Report(mpsOpening, True);
  ReaderSettings:=TMediaReaderSettings.Default;
  ReaderSettings.Input:=ASettings.Input;
  ReaderSettings.VideoStreamIndex:=-2;
  ReaderSettings.AudioStreamIndex:=ASettings.AudioStreamIndex;
  ReaderSettings.SampleRate:=ASettings.Output.Audio.SampleRate;
  ReaderSettings.Channels:=ASettings.Output.Audio.Channels;
  Reader:=TMediaReader.OpenFile(ASource, ReaderSettings, AToken);
  try
    Selected:=TMediaProbe.SelectStream(Reader.Info, mkAudio, ASettings.AudioStreamIndex);
    Streams:=Reader.Info.Streams;
    for I:=0 to Length(Streams) - 1 do
      if Streams[I].Index = Selected then
        TotalDuration:=Streams[I].Duration;
    // Matroska commonly records only the container duration.
    if NOT TotalDuration.Valid then
      TotalDuration:=Reader.Info.Duration;
    TotalDuration:=AtSpeed(RangeTotal(TotalDuration, ASettings.Start, ASettings.Duration), ASettings.Speed);
    WriterSettings:=ASettings.Output;
    ResolveAudio(Reader.Info, Selected, WriterSettings);
    SeekRange(Reader, ASettings.Start, False, True, 'Convert audio');
    Source:=Reader;
    if (Length(ASettings.Filters) > 0) OR (EffectiveSpeed(ASettings.Speed) <> 1) then
    begin
      Stage:=Default(TMediaFilterStage);
      Stage.Audio:=ASettings.Filters;
      Stage.Speed:=EffectiveSpeed(ASettings.Speed);
      Stage.VideoIndex:=-1;
      Stage.Origin:=TMediaTime.FromMicroseconds(0);
      if ASettings.Start.Valid then
        Stage.Origin:=ASettings.Start;
      Stage.Total:=TotalDuration;
      Source:=OpenFilteredReader(Reader, Stage, AToken);
      // From here on time runs from the start of the output.
      Limit:=TMediaTime.Unknown;
      if ASettings.Start.Valid then
        Limit:=TMediaTime.FromMicroseconds(0);
      Range.Open(Limit, AtSpeed(ASettings.Duration, ASettings.Speed), WriterSettings.Audio.SampleRate);
    end else
      Range.Open(ASettings.Start, ASettings.Duration, WriterSettings.Audio.SampleRate);
    if ASettings.MetadataPolicy = mmpCopyContainerText then
      WriterSettings.Metadata:=MergeMetadata(Reader.Info.Metadata, WriterSettings.Metadata);
    Writer:=TMediaWriter.OpenFile(ADestination, WriterSettings, AToken);
    try
      Result.FAudioEncoderName:=Writer.AudioEncoderName;
      Result.FAudioSampleRate:=WriterSettings.Audio.SampleRate;
      PostMediaMessage(mmlInfo, 'Encoding audio stream ' + IntToStr(Selected) + ' with ' + Result.FAudioEncoderName);
      Report(mpsProcessing, True);
      while NOT Range.Done do
      begin
        Status:=Source.ReadSample(Sample);
        case Status of
          mrsEndOfInput: Break;
          mrsCancelled: raise EMediaCancelled.Create('Convert audio');
          mrsTimedOut: raise EMediaTimedOut.Create('Convert audio');
        end;
        Buffer:=Range.Clip(Sample AS IMediaAudioBuffer);
        if NOT Assigned(Buffer) then
          Continue;
        if Samples > High(Int64) - Buffer.SampleCount then
          raise EFFmpegMediaError.Create(mecEncode, 'Convert audio', 'Sample count overflow');
        AddedBytes:=Int64(Buffer.SampleCount) * Buffer.ChannelLayout.Channels * 2;
        if ProcessedBytes > High(Int64) - AddedBytes then
          raise EFFmpegMediaError.Create(mecEncode, 'Convert audio', 'Processed byte count overflow');
        Writer.SubmitAudio(Buffer);
        Inc(Samples, Buffer.SampleCount);
        Inc(ProcessedBytes, AddedBytes);
        ProcessedTime:=TMediaTime.FromTicks(Samples, TMediaRate.Create(1, Result.FAudioSampleRate));
        Buffer:=nil;
        Sample:=nil;
        Report(mpsProcessing, False);
      end;
      if ASettings.Start.Valid AND (Samples = 0) then
        raise EFFmpegMediaError.Create(mecPositionUnavailable, 'Convert audio', 'The selected range contains no audio');
      Report(mpsFinalizing, True);
      Writer.Finish;
      Result.FAudioSamples:=Samples;
      Result.FDuration:=ProcessedTime;
      Result.FElapsedMilliseconds:=MediaClock - Started;
      // Completion is observable only after Finish has closed and published.
      Report(mpsCompleted, True);
    finally
      Writer.Abort;
    end;
  finally
    Reader.Close;
  end;
end;

function HasRequestedKind(const AInfo: TMediaInfo; AKind: TMediaKind): Boolean;
var
  Streams: TMediaStreams;
  I: Integer;
begin
  Result:=False;
  Streams:=AInfo.Streams;
  for I:=0 to Length(Streams) - 1 do
    if (Streams[I].Kind = AKind) AND NOT Streams[I].AttachedArt then
      Exit(True);
end;

function SelectedDuration(const AInfo: TMediaInfo; AVideo, AAudio: Integer; const AOrigin: TMediaTime): TMediaTime;
var
  Streams: TMediaStreams;
  I: Integer;
  EndTime: TMediaTime;
begin
  Result:=TMediaTime.FromMicroseconds(0);
  Streams:=AInfo.Streams;
  for I:=0 to Length(Streams) - 1 do
    if (Streams[I].Index = AVideo) OR (Streams[I].Index = AAudio) then
    begin
      if NOT Streams[I].Duration.Valid OR NOT Streams[I].StartTime.Valid then
        Exit(TMediaTime.Unknown);
      EndTime:=Streams[I].StartTime.Add(Streams[I].Duration).Subtract(AOrigin);
      if EndTime.Compare(Result) > 0 then
        Result:=EndTime;
    end;
end;

function ConvertAVInput(const ASource, ADestination: String; AUseURL: Boolean; const ASettings: TMediaAVConvertSettings;
  AProgress: TMediaProgressCallback; const AToken: IMediaCancellationToken): TMediaConversionResult;
var
  Reader, Source: IMediaReader;
  Stage: TMediaFilterStage;
  Limit: TMediaTime;
  Writer: IMediaWriter;
  ReaderSettings: TMediaReaderSettings;
  WriterSettings: TMediaWriterSettings;
  ImageSettings: TMediaImageSettings;
  VideoEncoding: TMediaVideoEncoding;
  AudioEncoding: TMediaAudioEncoding;
  Sample: IMediaSample;
  Video, Pending, Rendered: IMediaVideoFrame;
  Audio: IMediaAudioBuffer;
  Status: TMediaReadStatus;
  Streams: TMediaStreams;
  Stream: TMediaStreamInfo;
  TotalDuration, ProcessedTime, EndTime, FramePeriod: TMediaTime;
  FrameBase: TMediaRate;
  SelectedVideo, SelectedAudio, I: Integer;
  NextFrameIndex, ProcessedBytes: Int64;
  Started, LastProgress: UInt64;
  PendingStream: TMediaStreamInfo;
  Range: TAudioRange;
  RangeStart, RangeOrigin: TMediaTime;
  VideoDone, AutomaticSize, SkipsEarly: Boolean;
  SourceWidth, SourceHeight: Integer;
  TargetFormat: TAVPixelFormat;
  TargetColor: TMediaNativeColor;

  procedure Report(AStage: TMediaProgressStage; AForce: Boolean);
  begin
    ReportMediaProgress(AProgress, ASettings.ProgressIntervalMilliseconds, AStage, TotalDuration, ProcessedTime,
      ProcessedBytes, Started, LastProgress, AForce);
  end;

  procedure ResolvePixels(const AStream: TMediaStreamInfo);
  var
    Color: TMediaColorInfo;
    SourceFormat: TAVPixelFormat;
  begin
    SourceFormat:=av_get_pix_fmt(PAnsiChar(AnsiString(AStream.PixelFormatName)));
    if VideoEncoding.PixelFormat = mpfNative then
      VideoEncoding.PixelFormat:=ClosestPixelFormat(VideoEncoding.EncoderName, SourceFormat);
    // Every part that the application left empty follows the source. RGB sources
    // have no YUV matrix to follow.
    Color:=VideoEncoding.Color;
    if (Color.Matrix = '') AND IsYUVFormat(SourceFormat) AND (AStream.Color.Matrix <> 'gbr') then
      Color.Matrix:=AStream.Color.Matrix;
    if Color.Primaries = '' then
      Color.Primaries:=AStream.Color.Primaries;
    if Color.Transfer = '' then
      Color.Transfer:=AStream.Color.Transfer;
    VideoEncoding.Color:=Color;
    TargetColor:=NativeColor(Color);
    TargetFormat:=NativePixelFormat(VideoEncoding.PixelFormat);
    if TargetFormat = AV_PIX_FMT_NONE then
      TargetFormat:=AV_PIX_FMT_YUV420P;
  end;

  procedure ResolveVideo;
  var
    Streams: TMediaStreams;
    Rate: TMediaRate;
    Width, Height, I: Integer;
  begin
    Streams:=Source.Info.Streams;
    for I:=0 to Length(Streams) - 1 do
      if Streams[I].Index = SelectedVideo then
      begin
        Width:=VideoEncoding.Width;
        Height:=VideoEncoding.Height;
        AutomaticSize:=(Width = 0) OR (Height = 0);
        ResolveOutputSize(Streams[I], ASettings.Image.Geometry, Width, Height);
        VideoEncoding.Width:=Width;
        VideoEncoding.Height:=Height;
        if NOT VideoEncoding.FrameRate.Known then
        begin
          Rate:=Streams[I].FrameRate;
          if NOT Rate.Known OR (Rate.Value > 240) then
          begin
            if ASettings.VideoTiming = mvpConstantRate then
              raise EFFmpegMediaError.Create(mecUnsupported, 'AV conversion', 'The source has no usable frame rate; set one for constant-rate output');
            // Only an encoder hint here: every frame keeps its own timestamp.
            Rate:=TMediaRate.Create(25, 1);
          end;
          VideoEncoding.FrameRate:=Rate;
        end;
        ResolvePixels(Streams[I]);
      end;
  end;

  procedure MarkProcessed(ABytes: Int64; const AEnd: TMediaTime);
  begin
    if (ABytes < 0) OR (ProcessedBytes > High(Int64) - ABytes) then
      raise EFFmpegMediaError.Create(mecEncode, 'AV conversion', 'Processed byte count overflow');
    Inc(ProcessedBytes, ABytes);
    if AEnd.Compare(ProcessedTime) > 0 then
      ProcessedTime:=AEnd;
    Report(mpsProcessing, False);
  end;

  procedure EmitFrame(const ATimestamp, ADuration: TMediaTime);
  begin
    if NOT Assigned(Rendered) then
    begin
      ImageSettings.Fit:=ASettings.Image.Fit;
      if AutomaticSize then
      begin
        // Rounding to even dimensions must not add one-pixel borders.
        SourceWidth:=ASettings.Output.Video.Width;
        SourceHeight:=ASettings.Output.Video.Height;
        ResolveOutputSize(PendingStream, ImageSettings.Geometry, SourceWidth, SourceHeight);
        if (SourceWidth = ImageSettings.Width) AND (SourceHeight = ImageSettings.Height) then
          ImageSettings.Fit:=mfStretch;
      end;
      Rendered:=RenderNative(Pending, PendingStream, ImageSettings, TargetFormat, TargetColor, AToken);
    end;
    if Result.FVideoFrames = High(Int64) then
      raise EFFmpegMediaError.Create(mecEncode, 'AV conversion', 'Output frame count overflow');
    Writer.SubmitVideoAt(Rendered, ATimestamp, ADuration);
    Inc(Result.FVideoFrames);
    MarkProcessed(Int64(Rendered.Stride) * Rendered.Height, ATimestamp.Add(ADuration));
  end;

  procedure EmitPending(const AEnd: TMediaTime);
  var
    StartTime, EndTime, GridTime, NextGridTime: TMediaTime;
    Emitted: Int64;
  begin
    if NOT Assigned(Pending) then
      Exit;
    if AEnd.Compare(Pending.Timestamp) <= 0 then
      raise EFFmpegMediaError.Create(mecUnsupported, 'AV conversion', 'Video timestamps/durations must advance strictly');
    // Show the part of this picture's display interval that is in the range.
    StartTime:=Pending.Timestamp;
    if StartTime.Compare(RangeStart) < 0 then
      StartTime:=RangeStart;
    StartTime:=StartTime.Subtract(RangeStart);
    EndTime:=AEnd.Subtract(RangeStart);
    if Limit.Valid AND (EndTime.Compare(Limit) > 0) then
      EndTime:=Limit;
    if EndTime.Compare(StartTime) <= 0 then
    begin
      Pending:=nil;
      Exit;
    end;
    if (Result.FVideoFrames = 0) AND (Result.FDroppedFrames = 0) then
    begin
      NextFrameIndex:=StartTime.ToTicks(FrameBase);
      if TMediaTime.FromTicks(NextFrameIndex, FrameBase).Compare(StartTime) < 0 then
        Inc(NextFrameIndex);
    end;
    Rendered:=nil;
    if ASettings.VideoTiming = mvpPreserveTiming then
      EmitFrame(StartTime, EndTime.Subtract(StartTime))
    else
    begin
      Emitted:=0;
      GridTime:=TMediaTime.FromTicks(NextFrameIndex, FrameBase);
      while GridTime.Compare(EndTime) < 0 do
      begin
        if NextFrameIndex = High(Int64) then
          raise EFFmpegMediaError.Create(mecEncode, 'AV conversion', 'Constant-rate frame grid overflow');
        NextGridTime:=TMediaTime.FromTicks(NextFrameIndex + 1, FrameBase);
        EmitFrame(GridTime, NextGridTime.Subtract(GridTime));
        Inc(Emitted);
        Inc(NextFrameIndex);
        GridTime:=NextGridTime;
      end;
      if Emitted = 0 then
        Inc(Result.FDroppedFrames)
      else
        Inc(Result.FDuplicatedFrames, Emitted - 1);
    end;
    Pending:=nil;
  end;

begin
  Result:=Default(TMediaConversionResult);
  ASettings.Validate;
  if NOT AUseURL then
    RequireDifferentFiles(ASource, ADestination);
  Started:=MediaClock;
  LastProgress:=Started;
  ProcessedBytes:=0;
  ProcessedTime:=TMediaTime.FromMicroseconds(0);
  TotalDuration:=TMediaTime.Unknown;
  Report(mpsOpening, True);
  ReaderSettings:=TMediaReaderSettings.Default;
  ReaderSettings.Input:=ASettings.Input;
  ReaderSettings.VideoStreamIndex:=ASettings.VideoStreamIndex;
  ReaderSettings.AudioStreamIndex:=ASettings.AudioStreamIndex;
  ReaderSettings.Deinterlace:=ASettings.Deinterlace;
  ReaderSettings.PixelFormat:=mpfNative;
  if NOT ASettings.Output.Video.Enabled then
    ReaderSettings.VideoStreamIndex:=-2;
  if ASettings.Output.Audio.Enabled then
  begin
    ReaderSettings.SampleRate:=ASettings.Output.Audio.SampleRate;
    ReaderSettings.Channels:=ASettings.Output.Audio.Channels;
  end else
    ReaderSettings.AudioStreamIndex:=-2;
  if AUseURL then
    Reader:=TMediaReader.OpenURL(ASource, ReaderSettings, AToken)
  else
    Reader:=TMediaReader.OpenFile(ASource, ReaderSettings, AToken);
  try
    SelectedVideo:=TMediaProbe.SelectStream(Reader.Info, mkVideo, ReaderSettings.VideoStreamIndex);
    SelectedAudio:=TMediaProbe.SelectStream(Reader.Info, mkAudio, ReaderSettings.AudioStreamIndex);
    if ((ReaderSettings.VideoStreamIndex = -1) AND (SelectedVideo < 0) AND HasRequestedKind(Reader.Info, mkVideo)) OR
      ((ReaderSettings.AudioStreamIndex = -1) AND (SelectedAudio < 0) AND HasRequestedKind(Reader.Info, mkAudio)) then
      raise EFFmpegMediaError.Create(mecUnsupported, 'AV conversion', 'A requested media kind is present but has no available decoder');
    TotalDuration:=SelectedDuration(Reader.Info, SelectedVideo, SelectedAudio, Reader.PresentationOrigin);
    if NOT TotalDuration.Valid then
      TotalDuration:=Reader.Info.Duration;
    TotalDuration:=AtSpeed(RangeTotal(TotalDuration, ASettings.Start, ASettings.Duration), ASettings.Speed);
    RangeStart:=TMediaTime.FromMicroseconds(0);
    if ASettings.Start.Valid then
      RangeStart:=ASettings.Start;
    SkipsEarly:=RangeStart.Microseconds > 0;
    RangeOrigin:=ASettings.Start;
    Limit:=ASettings.Duration;
    Source:=Reader;
    if (Length(ASettings.VideoFilters) > 0) OR (Length(ASettings.AudioFilters) > 0) OR (EffectiveSpeed(ASettings.Speed) <> 1) then
    begin
      Stage:=Default(TMediaFilterStage);
      Stage.Video:=ASettings.VideoFilters;
      Stage.Audio:=ASettings.AudioFilters;
      Stage.Speed:=EffectiveSpeed(ASettings.Speed);
      Stage.VideoIndex:=SelectedVideo;
      Stage.Native:=True;
      Stage.Origin:=RangeStart;
      Stage.Total:=TotalDuration;
      Stage.Upright:=ASettings.Image.Geometry = migDisplay;
      Source:=OpenFilteredReader(Reader, Stage, AToken);
      // From here on time runs from the start of the output.
      RangeStart:=TMediaTime.FromMicroseconds(0);
      if RangeOrigin.Valid then
        RangeOrigin:=RangeStart;
      Limit:=AtSpeed(Limit, ASettings.Speed);
    end;
    WriterSettings:=ASettings.Output;
    VideoEncoding:=WriterSettings.Video;
    VideoEncoding.Enabled:=SelectedVideo >= 0;
    AutomaticSize:=False;
    if VideoEncoding.Enabled then
      ResolveVideo;
    WriterSettings.Video:=VideoEncoding;
    if SelectedAudio >= 0 then
      ResolveAudio(Reader.Info, SelectedAudio, WriterSettings);
    AudioEncoding:=WriterSettings.Audio;
    AudioEncoding.Enabled:=SelectedAudio >= 0;
    WriterSettings.Audio:=AudioEncoding;
    if ASettings.MetadataPolicy = mmpCopyContainerText then
      WriterSettings.Metadata:=MergeMetadata(Reader.Info.Metadata, WriterSettings.Metadata);
    ImageSettings:=ASettings.Image;
    ImageSettings.Width:=VideoEncoding.Width;
    ImageSettings.Height:=VideoEncoding.Height;
    if ImageSettings.TimeoutMilliseconds = 0 then
      ImageSettings.TimeoutMilliseconds:=WriterSettings.TimeoutMilliseconds;
    Range.Open(RangeOrigin, Limit, WriterSettings.Audio.SampleRate);
    SeekRange(Reader, ASettings.Start, SelectedVideo >= 0, SelectedAudio >= 0, 'Convert AV');
    VideoDone:=SelectedVideo < 0;
    FrameBase:=TMediaRate.Unknown;
    FramePeriod:=TMediaTime.Unknown;
    if VideoEncoding.Enabled then
    begin
      FrameBase:=TMediaRate.Create(VideoEncoding.FrameRate.Denominator, VideoEncoding.FrameRate.Numerator);
      FramePeriod:=TMediaTime.FromTicks(1, FrameBase);
    end;
    NextFrameIndex:=0;
    Writer:=TMediaWriter.OpenFile(ADestination, WriterSettings, AToken);
    try
      Result.FVideoEncoderName:=Writer.VideoEncoderName;
      Result.FAudioEncoderName:=Writer.AudioEncoderName;
      if AudioEncoding.Enabled then
        Result.FAudioSampleRate:=AudioEncoding.SampleRate;
      if VideoEncoding.Enabled then
        PostMediaMessage(mmlInfo, 'Encoding video stream ' + IntToStr(SelectedVideo) + ' with ' + Result.FVideoEncoderName +
          ' at ' + IntToStr(VideoEncoding.Width) + 'x' + IntToStr(VideoEncoding.Height));
      if AudioEncoding.Enabled then
        PostMediaMessage(mmlInfo, 'Encoding audio stream ' + IntToStr(SelectedAudio) + ' with ' + Result.FAudioEncoderName);
      Report(mpsProcessing, True);
      while NOT VideoDone OR NOT ((SelectedAudio < 0) OR Range.Done) do
      begin
        Status:=Source.ReadSample(Sample);
        case Status of
          mrsEndOfInput: Break;
          mrsCancelled: raise EMediaCancelled.Create('Convert AV');
          mrsTimedOut: raise EMediaTimedOut.Create('Convert AV');
        end;
        // One stream may end before the range does; do not decode the remaining
        // source just to prove it.
        if Limit.Valid AND Sample.Timestamp.Valid AND
          (Sample.Timestamp.Subtract(RangeStart).Subtract(Limit).Microseconds > 10000000) then
          Break;
        if Sample.Kind = mkVideo then
        begin
          if VideoDone then
            Continue;
          Video:=Sample AS IMediaVideoFrame;
          // Media before a later range start is discarded, including priming.
          if NOT Video.Timestamp.Valid OR ((Video.Timestamp.Microseconds < 0) AND NOT SkipsEarly) then
            raise EFFmpegMediaError.Create(mecUnsupported, 'AV conversion', 'Video conversion requires known nonnegative presentation timestamps');
          EmitPending(Video.Timestamp);
          Streams:=Source.Info.Streams;
          Stream:=Default(TMediaStreamInfo);
          for I:=0 to Length(Streams) - 1 do
            if Streams[I].Index = Video.StreamIndex then
              Stream:=Streams[I];
          if Limit.Valid AND (Video.Timestamp.Subtract(RangeStart).Compare(Limit) >= 0) then
            VideoDone:=True
          else
          begin
            // Rendering waits until the display interval proves to be needed.
            Pending:=Video;
            PendingStream:=Stream;
          end;
          Video:=nil;
        end else
        if Sample.Kind = mkAudio then
        begin
          Audio:=Range.Clip(Sample AS IMediaAudioBuffer);
          if NOT Assigned(Audio) then
            Continue;
          if NOT Audio.Timestamp.Valid OR (Audio.Timestamp.Microseconds < 0) then
            raise EFFmpegMediaError.Create(mecUnsupported, 'AV conversion', 'Audio conversion requires known nonnegative presentation timestamps');
          if Result.FAudioSamples > High(Int64) - Audio.SampleCount then
            raise EFFmpegMediaError.Create(mecEncode, 'AV conversion', 'Audio sample count overflow');
          Writer.SubmitAudio(Audio);
          Inc(Result.FAudioSamples, Audio.SampleCount);
          EndTime:=Audio.Timestamp.Add(TMediaTime.FromTicks(Audio.SampleCount, TMediaRate.Create(1, Audio.SampleRate)));
          MarkProcessed(Int64(Audio.SampleCount) * Audio.ChannelLayout.Channels * 2, EndTime);
          Audio:=nil;
        end else
          raise EFFmpegMediaError.Create(mecUnsupported, 'AV conversion', 'Only selected audio/video samples are supported');
        Sample:=nil;
      end;
      if Assigned(Pending) then
      begin
        EndTime:=FramePeriod;
        if Pending.Duration.Valid AND (Pending.Duration.Microseconds > 0) then
          EndTime:=Pending.Duration;
        EmitPending(Pending.Timestamp.Add(EndTime));
      end;
      if (ASettings.Start.Valid OR ASettings.Duration.Valid) AND
        ((VideoEncoding.Enabled AND (Result.FVideoFrames = 0)) OR (AudioEncoding.Enabled AND (Result.FAudioSamples = 0))) then
        raise EFFmpegMediaError.Create(mecPositionUnavailable, 'AV conversion', 'A selected stream has no media in the range; disable it or change the range');
      Report(mpsFinalizing, True);
      Writer.Finish;
      Result.FDuration:=ProcessedTime;
      Result.FElapsedMilliseconds:=MediaClock - Started;
      Report(mpsCompleted, True);
    finally
      Writer.Abort;
    end;
  finally
    Reader.Close;
  end;
end;

class function TMediaConvert.AudioFile(const ASource, ADestination: String; const ASettings: TMediaAudioConvertSettings;
  AProgress: TMediaProgressCallback; const AToken: IMediaCancellationToken; AEvents: TMediaEvents): TMediaConversionResult;
var
  Scope: TMediaEventScope;
begin
  Scope:=TMediaEventScope.Create('Convert audio', AEvents, AProgress);
  try
    try
      Result:=ConvertAudioInput(ASource, ADestination, ASettings, Scope.Callback, AToken);
    except
      Scope.Fail;
      raise;
    end;
    Scope.Complete;
  finally
    Scope.Free;
  end;
end;

class function TMediaConvert.MediaFile(const ASource, ADestination: String; const ASettings: TMediaAVConvertSettings;
  AProgress: TMediaProgressCallback; const AToken: IMediaCancellationToken; AEvents: TMediaEvents): TMediaConversionResult;
var
  Scope: TMediaEventScope;
begin
  Scope:=TMediaEventScope.Create('Convert file', AEvents, AProgress);
  try
    try
      Result:=ConvertAVInput(ASource, ADestination, False, ASettings, Scope.Callback, AToken);
    except
      Scope.Fail;
      raise;
    end;
    Scope.Complete;
  finally
    Scope.Free;
  end;
end;

class function TMediaConvert.MediaURL(const AURL, ADestination: String; const ASettings: TMediaAVConvertSettings;
  AProgress: TMediaProgressCallback; const AToken: IMediaCancellationToken; AEvents: TMediaEvents): TMediaConversionResult;
var
  Scope: TMediaEventScope;
begin
  Scope:=TMediaEventScope.Create('Convert URL', AEvents, AProgress);
  try
    try
      Result:=ConvertAVInput(AURL, ADestination, True, ASettings, Scope.Callback, AToken);
    except
      Scope.Fail;
      raise;
    end;
    Scope.Complete;
  finally
    Scope.Free;
  end;
end;

end.
