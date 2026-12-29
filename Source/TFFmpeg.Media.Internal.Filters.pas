unit TFFmpeg.Media.Internal.Filters;

interface

uses
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Reader,
  TFFmpeg.Media.Filters;

type
  TMediaFilterStage = record
    Video: TMediaVideoFilters;
    Audio: TMediaAudioFilters;
    // Playback speed; the pitch is kept.
    Speed: Double;
    // -1 without video.
    VideoIndex: Integer;
    // Source time that becomes zero.
    Origin: TMediaTime;
    // Duration of the output, if known.
    Total: TMediaTime;
    // The reader delivers the decoder's own pictures.
    Native: Boolean;
    // Apply the source's rotation and pixel shape before filtering.
    Upright: Boolean;
  end;

function OpenVideoPipe(const AFilters: TMediaVideoFilters; const ASettings: TMediaVideoPipeSettings): IMediaVideoPipe;
function OpenAudioPipe(const AFilters: TMediaAudioFilters; ASpeed: Double; const ATotal: TMediaTime): IMediaAudioPipe;
function OpenFilteredReader(const AReader: IMediaReader; const AStage: TMediaFilterStage; const AToken: IMediaCancellationToken): IMediaReader;

implementation

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  FFTypes,
  libavutil,
  libavutil_channel_layout,
  libavutil_frame,
  libavutil_mathematics,
  libavutil_pixdesc,
  libavutil_pixfmt,
  libavutil_rational,
  libavutil_samplefmt,
  TFFmpeg.Utils,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Images,
  TFFmpeg.Media.Internal.FilterGraph,
  TFFmpeg.Media.Internal.Frames,
  TFFmpeg.Media.Internal.Images,
  TFFmpeg.Media.Internal.Pixels;

type
  TVideoPipe = class(TInterfacedObject, IMediaVideoPipe)
  private
    FFilters: TMediaVideoFilters;
    FSettings: TMediaVideoPipeSettings;
    FGraph: TMediaFilterGraph;
    FFrame: PAVFrame;
    FFormat: PAVFrame;
    FReady: Array of IMediaVideoFrame;
    FReadyCount: Integer;
    FStreamIndex: Integer;
    FUsed: Boolean;
    FFinished: Boolean;
    procedure Open(AWidth, AHeight: Integer; AFormat: TAVPixelFormat; AMatrix: TAVColorSpace; ARange: TAVColorRange);
    procedure Collect;
  public
    constructor Create(const AFilters: TMediaVideoFilters; const ASettings: TMediaVideoPipeSettings;
      AFormat: TAVPixelFormat; AMatrix: TAVColorSpace; ARange: TAVColorRange);
    destructor Destroy; override;
    function PixelFormatName: String;
    function GetWidth: Integer;
    function GetHeight: Integer;
    function OutputRate: TMediaRate;
    procedure Submit(const AFrame: IMediaVideoFrame);
    procedure Finish;
    function Receive(out AFrame: IMediaVideoFrame): Boolean;
  end;

  TAudioPipe = class(TInterfacedObject, IMediaAudioPipe)
  private
    FFilters: TMediaAudioFilters;
    FSpeed: Double;
    FTotal: TMediaTime;
    FGraph: TMediaFilterGraph;
    FFrame: PAVFrame;
    FRate: Integer;
    FFormat: TMediaSampleFormat;
    FLayout: TMediaChannelLayout;
    FStreamIndex: Integer;
    FAnchor: Int64;
    FSubmitted: Int64;
    FFirst: Int64;
    FReceived: Int64;
    FFinished: Boolean;
    procedure Open(const ABuffer: IMediaAudioBuffer);
  public
    constructor Create(const AFilters: TMediaAudioFilters; ASpeed: Double; const ATotal: TMediaTime);
    destructor Destroy; override;
    procedure Submit(const ABuffer: IMediaAudioBuffer);
    procedure Finish;
    function Receive(out ABuffer: IMediaAudioBuffer): Boolean;
  end;

  TFilteredReader = class(TInterfacedObject, IMediaReader)
  private
    FReader: IMediaReader;
    FStage: TMediaFilterStage;
    FToken: IMediaCancellationToken;
    FVideo: IMediaVideoPipe;
    FAudio: IMediaAudioPipe;
    FEnded: Boolean;
    FWidth: Integer;
    FHeight: Integer;
    FRate: TMediaRate;
    FFormatName: String;
    function FindStream(AIndex: Integer): TMediaStreamInfo;
    function Upright(const AFrame: IMediaVideoFrame): IMediaVideoFrame;
    procedure OpenVideo;
    procedure Reset;
    function Shifted(const ATime: TMediaTime): TMediaTime;
    procedure SubmitVideo(const AFrame: IMediaVideoFrame);
    procedure SubmitAudio(const ABuffer: IMediaAudioBuffer);
  public
    constructor Create(const AReader: IMediaReader; const AStage: TMediaFilterStage; const AToken: IMediaCancellationToken);
    function GetInfo: TMediaInfo;
    function GetPresentationOrigin: TMediaTime;
    function ReadSample(out ASample: IMediaSample): TMediaReadStatus;
    procedure Seek(const APosition: TMediaTime);
    procedure Close;
  end;

function Rational(ANumerator, ADenominator: Integer): TAVRational;
begin
  Result.num:=ANumerator;
  Result.den:=ADenominator;
end;

function NewFrame: PAVFrame;
begin
  Result:=av_frame_alloc;
  if NOT Assigned(Result) then
    raise EFFmpegMediaError.Create(mecDecode, 'Open filters', 'Cannot allocate frame');
end;

function FadeOutTimes(const ADuration, ATotal: TMediaTime): String;
var
  Start: Double;
begin
  Result:='';
  if NOT ADuration.Valid then
    Exit;
  if NOT ATotal.Valid then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Open filters', 'The output duration is unknown; give FadeOut a start');
  Start:=ATotal.Seconds - ADuration.Seconds;
  if Start < 0 then
    Start:=0;
  Result:=':st=' + FilterNumber(Start) + ':d=' + FilterNumber(ADuration.Seconds);
end;

constructor TVideoPipe.Create(const AFilters: TMediaVideoFilters; const ASettings: TMediaVideoPipeSettings;
  AFormat: TAVPixelFormat; AMatrix: TAVColorSpace; ARange: TAVColorRange);
begin
  inherited Create;
  if (ASettings.Width < 1) OR (ASettings.Height < 1) OR (Int64(ASettings.Width) * ASettings.Height > MEDIA_MAX_PIXELS) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Open filters', 'A valid picture size is required');
  if (ASettings.Threads < 0) OR (ASettings.Threads > 64) OR (ASettings.MaxPending < 0) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Open filters', 'Expected 0 to 64 threads and a nonnegative pending limit');
  FFilters:=Copy(AFilters);
  FSettings:=ASettings;
  FStreamIndex:=-1;
  FFrame:=NewFrame;
  // Opened before the first picture, so that mistakes show up early.
  Open(FSettings.Width, FSettings.Height, AFormat, AMatrix, ARange);
end;

destructor TVideoPipe.Destroy;
begin
  FGraph.Free;
  av_frame_free(@FFormat);
  av_frame_free(@FFrame);
  inherited Destroy;
end;

function OverlayFormat(AFormat: TAVPixelFormat): String;
var
  WidthShift, HeightShift: Integer;
begin
  ChromaShifts(PlanarFormat(AFormat, False), WidthShift, HeightShift);
  Result:='yuv444';
  if WidthShift > 0 then
    Result:='yuv422';
  if HeightShift > 0 then
    Result:='yuv420';
  if PixelDepth(AFormat) > 8 then
    Result:=Result + 'p10';
end;

procedure TVideoPipe.Open(AWidth, AHeight: Integer; AFormat: TAVPixelFormat; AMatrix: TAVColorSpace; ARange: TAVColorRange);
var
  Expression: String;
  Text, Current, Next: String;
  Stills: Array of PAVFrame;
  Backing: Array of TBytes;
  Rate, Base: TAVRational;
  I, Count: Integer;
begin
  FreeAndNil(FGraph);
  av_frame_free(@FFormat);
  FFormat:=NewFrame;
  FFormat.width:=AWidth;
  FFormat.height:=AHeight;
  FFormat.format:=Ord(AFormat);
  FFormat.sample_aspect_ratio:=Rational(1, 1);
  FFormat.colorspace:=AMatrix;
  FFormat.color_range:=ARange;
  Rate:=Rational(0, 1);
  if FSettings.FrameRate.Known then
    Rate:=Rational(FSettings.FrameRate.Numerator, FSettings.FrameRate.Denominator);
  Base:=Rational(1, 1000000);
  if FSettings.TimeBase.Known then
    Base:=Rational(FSettings.TimeBase.Numerator, FSettings.TimeBase.Denominator);
  Text:='';
  Current:='[in]';
  Count:=0;
  try
    for I:=0 to Length(FFilters) - 1 do
    begin
      Next:='[tffm_v' + IntToStr(I) + ']';
      if Assigned(FFilters[I].Picture) then
      begin
        SetLength(Stills, Count + 1);
        SetLength(Backing, Count + 1);
        Stills[Count]:=ReferenceVideo(FFilters[I].Picture, Backing[Count]);
        Stills[Count].pts:=0;
        Stills[Count].sample_aspect_ratio:=Rational(1, 1);
        Text:=Text + '[still' + IntToStr(Count) + ']' + FFilters[I].PictureExpression + '[tffm_p' + IntToStr(Count) + '];';
        Current:=Current + '[tffm_p' + IntToStr(Count) + ']';
        Inc(Count);
      end;
      Expression:=FFilters[I].Expression;
      if IsYUVFormat(AFormat) AND (FFilters[I].PlanarExpression <> '') then
        Expression:=FFilters[I].PlanarExpression
      else
      if IsYUVFormat(AFormat) AND Assigned(FFilters[I].Picture) then
        // Stay in YUV. FFmpeg's automatic choice would reduce 10 bits to 8.
        Expression:=StringReplace(Expression, 'overlay=format=rgb', 'overlay=format=' + OverlayFormat(AFormat), []);
      Text:=Text + Current + Expression + FadeOutTimes(FFilters[I].OpenFadeOut, FSettings.TotalDuration) + Next + ';';
      Current:=Next;
    end;
    if NOT FSettings.AutoConvert then
      Text:=Text + Current + 'null[out]'
    else
    if AFormat = AV_PIX_FMT_RGB24 then
      Text:=Text + Current + 'format=pix_fmts=rgb24[out]'
    else
    if AFormat = AV_PIX_FMT_BGRA then
      Text:=Text + Current + 'format=pix_fmts=bgra[out]'
    else
      Text:=Text + Current + 'null[out]';
    FGraph:=TMediaFilterGraph.Create(True, FFormat, Base, Rate, StringToUTF8String(Text), Stills, FSettings.Threads, FSettings.AutoConvert);
  finally
    for I:=0 to Length(Stills) - 1 do
      av_frame_free(@Stills[I]);
  end;
  if (FGraph.Width < 1) OR (FGraph.Height < 1) OR (Int64(FGraph.Width) * FGraph.Height > MEDIA_MAX_PIXELS) then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Open filters', 'The filtered picture is too large');
end;

function TVideoPipe.GetWidth: Integer;
begin
  Result:=FGraph.Width;
end;

function TVideoPipe.GetHeight: Integer;
begin
  Result:=FGraph.Height;
end;

function TVideoPipe.PixelFormatName: String;
begin
  Result:=UTF8PtrToString(av_get_pix_fmt_name(FGraph.Format));
end;

function TVideoPipe.OutputRate: TMediaRate;
var
  Rate: TAVRational;
begin
  Rate:=FGraph.FrameRate;
  Result:=TMediaRate.Unknown;
  if (Rate.num > 0) AND (Rate.den > 0) then
    Result:=TMediaRate.Create(Rate.num, Rate.den);
end;

procedure TVideoPipe.Collect;
var
  Base: TAVRational;
  Time, Duration: TMediaTime;
  Ticks: TMediaOptionalInt64;
  Taken: PAVFrame;
  Ended: Boolean;
begin
  Base:=FGraph.TimeBase;
  while FGraph.Receive(FFrame, Ended) do
  begin
    if (FSettings.MaxPending > 0) AND (FReadyCount >= FSettings.MaxPending) then
    begin
      av_frame_unref(FFrame);
      raise EFFmpegMediaError.Create(mecUnsupported, 'Receive from filters', 'Too many filtered pictures waiting for delivery');
    end;

    Taken:=NewFrame;
    try
      av_frame_move_ref(Taken, FFrame);
      if FReadyCount = Length(FReady) then
        SetLength(FReady, FReadyCount + 1);
      if FSettings.TimeBase.Known then
      begin
        Ticks:=TMediaOptionalInt64.Unknown;
        if Taken.pts <> AV_NOPTS_VALUE then
          Ticks:=TMediaOptionalInt64.Create(Taken.pts);
        FReady[FReadyCount]:=TakePicture(Taken, Ticks, Taken.duration, TMediaRate.Create(Base.num, Base.den), FStreamIndex, False);
      end else
      begin
        Time:=TMediaTime.Unknown;
        if Taken.pts <> AV_NOPTS_VALUE then
          Time:=TMediaTime.FromMicroseconds(av_rescale_q(Taken.pts, Base, Rational(1, 1000000)));
        Duration:=TMediaTime.Unknown;
        if Taken.duration > 0 then
          Duration:=TMediaTime.FromMicroseconds(av_rescale_q(Taken.duration, Base, Rational(1, 1000000)));
        FReady[FReadyCount]:=TakeVideoFrame(Taken, Time, Duration, FStreamIndex, False);
      end;
      Inc(FReadyCount);
    finally
      av_frame_free(@Taken);
    end;
  end;
end;

procedure TVideoPipe.Submit(const AFrame: IMediaVideoFrame);
var
  Picture: IMediaPicture;
  Frame: PAVFrame;
  Backing: TBytes;
begin
  if FFinished then
    raise EFFmpegMediaError.Create(mecInvalidState, 'Filter picture', 'The filters have been finished');
  if NOT Assigned(AFrame) OR NOT AFrame.Timestamp.Valid then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Filter picture', 'A picture with a timestamp is required');
  if FSettings.TimeBase.Known AND (NOT Supports(AFrame, IMediaPicture, Picture) OR NOT Picture.PresentationTicks.Known OR
    NOT Picture.TimeBase.Known OR (Picture.TimeBase.Compare(FSettings.TimeBase) <> 0)) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Filter picture', 'A picture with ticks in the configured time base is required');
  Frame:=ReferenceVideo(AFrame, Backing);
  try
    if NOT IsYUVFormat(TAVPixelFormat(Frame.format)) then
    begin
      Frame.colorspace:=AVCOL_SPC_RGB;
      Frame.color_range:=AVCOL_RANGE_JPEG;
    end;
    if (Frame.width <> FFormat.width) OR (Frame.height <> FFormat.height) OR (Frame.format <> FFormat.format) OR
      (Frame.colorspace <> FFormat.colorspace) OR (Frame.color_range <> FFormat.color_range) then
    begin
      // The source changed its format: finish the old pictures, then start again.
      if FUsed then
      begin
        FGraph.Finish;
        Collect;
      end;
      Open(Frame.width, Frame.height, TAVPixelFormat(Frame.format), Frame.colorspace, Frame.color_range);
    end;
    FUsed:=True;
    FStreamIndex:=AFrame.StreamIndex;
    Frame.sample_aspect_ratio:=Rational(1, 1);
    // Filters do not depend on it, but would complain about a change.
    Frame.chroma_location:=FFormat.chroma_location;
    if FSettings.TimeBase.Known then
    begin
      Frame.pts:=Picture.PresentationTicks.Value;
      Frame.duration:=Picture.DurationTicks;
    end else
    begin
      Frame.pts:=AFrame.Timestamp.Microseconds;
      Frame.duration:=0;
      if AFrame.Duration.Valid then
        Frame.duration:=AFrame.Duration.Microseconds;
    end;
    FGraph.Send(Frame);
  finally
    av_frame_free(@Frame);
  end;
  Collect;
end;

procedure TVideoPipe.Finish;
begin
  if FFinished then
    Exit;
  FFinished:=True;
  FGraph.Finish;
  Collect;
end;

function TVideoPipe.Receive(out AFrame: IMediaVideoFrame): Boolean;
var
  I: Integer;
begin
  AFrame:=nil;
  Result:=FReadyCount > 0;
  if NOT Result then
    Exit;
  AFrame:=FReady[0];
  Dec(FReadyCount);
  for I:=1 to FReadyCount do
    FReady[I - 1]:=FReady[I];
  FReady[FReadyCount]:=nil;
end;

constructor TAudioPipe.Create(const AFilters: TMediaAudioFilters; ASpeed: Double; const ATotal: TMediaTime);
begin
  inherited Create;
  FFilters:=Copy(AFilters);
  FSpeed:=ASpeed;
  FTotal:=ATotal;
  FFirst:=AV_NOPTS_VALUE;
  FFrame:=NewFrame;
end;

destructor TAudioPipe.Destroy;
begin
  FGraph.Free;
  av_frame_free(@FFrame);
  inherited Destroy;
end;

procedure TAudioPipe.Open(const ABuffer: IMediaAudioBuffer);
var
  Text, SampleFormat: String;
  Remaining, Step: Double;
  Format: PAVFrame;
  I: Integer;
begin
  FRate:=ABuffer.SampleRate;
  FFormat:=ABuffer.SampleFormat;
  FLayout:=ABuffer.ChannelLayout;
  if (FRate < 1) OR NOT (FFormat IN [msfS16, msfFloat32]) OR (FLayout.Channels < 1) OR (FLayout.Channels > 2) then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Open filters', 'Filters need mono or stereo S16 or float sound');
  SampleFormat:='s16';
  if FFormat = msfFloat32 then
    SampleFormat:='flt';
  Text:='[in]';
  Remaining:=FSpeed;
  while Abs(Remaining - 1) > 0.000001 do
  begin
    // One stage handles 0.5 to 2 without skipping samples.
    Step:=Remaining;
    if Step > 2 then
      Step:=2;
    if Step < 0.5 then
      Step:=0.5;
    Text:=Text + 'atempo=' + FilterNumber(Step) + ',';
    Remaining:=Remaining / Step;
  end;
  for I:=0 to Length(FFilters) - 1 do
    Text:=Text + FFilters[I].Expression + FadeOutTimes(FFilters[I].OpenFadeOut, FTotal) + '[tffm_a' + IntToStr(I) + '];[tffm_a' + IntToStr(I) + ']';
  Text:=Text + 'aformat=sample_fmts=' + SampleFormat + ':sample_rates=' + IntToStr(FRate) + ':channel_layouts=';
  if FLayout.Channels = 1 then
    Text:=Text + 'mono[out]'
  else
    Text:=Text + 'stereo[out]';
  Format:=NewFrame;
  try
    Format.sample_rate:=FRate;
    Format.format:=Ord(AV_SAMPLE_FMT_S16);
    if FFormat = msfFloat32 then
      Format.format:=Ord(AV_SAMPLE_FMT_FLT);
    av_channel_layout_default(@Format.ch_layout, FLayout.Channels);
    FGraph:=TMediaFilterGraph.Create(False, Format, Rational(1, FRate), Rational(0, 1), StringToUTF8String(Text), []);
  finally
    av_frame_free(@Format);
  end;
end;

procedure TAudioPipe.Submit(const ABuffer: IMediaAudioBuffer);
var
  Frame: PAVFrame;
  Bytes: TBytes;
  Code: Integer;
begin
  if FFinished then
    raise EFFmpegMediaError.Create(mecInvalidState, 'Filter sound', 'The filters have been finished');
  if NOT Assigned(ABuffer) OR (ABuffer.SampleCount < 1) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Filter sound', 'A nonempty sound buffer is required');
  if NOT Assigned(FGraph) then
  begin
    Open(ABuffer);
    FAnchor:=0;
    if ABuffer.Timestamp.Valid then
      FAnchor:=av_rescale(ABuffer.Timestamp.Microseconds, FRate, 1000000);
    FStreamIndex:=ABuffer.StreamIndex;
  end else
  if (ABuffer.SampleRate <> FRate) OR (ABuffer.SampleFormat <> FFormat) OR (ABuffer.ChannelLayout.Channels <> FLayout.Channels) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Filter sound', 'The sound format must not change');
  Bytes:=ABuffer.CopyBytes;
  Frame:=NewFrame;
  try
    Frame.format:=Ord(AV_SAMPLE_FMT_S16);
    if FFormat = msfFloat32 then
      Frame.format:=Ord(AV_SAMPLE_FMT_FLT);
    Frame.sample_rate:=FRate;
    Frame.nb_samples:=ABuffer.SampleCount;
    av_channel_layout_default(@Frame.ch_layout, FLayout.Channels);
    Code:=av_frame_get_buffer(Frame, 0);
    if Code < 0 then
      raise EFFmpegMediaError.Create(mecDecode, 'Filter sound', FFmpegErrorText(Code), Code);
    if Length(Bytes) <> ABuffer.SampleCount * FLayout.Channels * av_get_bytes_per_sample(TAVSampleFormat(Frame.format)) then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Filter sound', 'Buffer length does not match its sample count');
    Move(Bytes[0], Frame.data[0]^, Length(Bytes));
    Frame.pts:=FAnchor + FSubmitted;
    Frame.duration:=Frame.nb_samples;
    Inc(FSubmitted, Frame.nb_samples);
    FGraph.Send(Frame);
  finally
    av_frame_free(@Frame);
  end;
end;

procedure TAudioPipe.Finish;
begin
  if FFinished then
    Exit;
  FFinished:=True;
  if Assigned(FGraph) then
    FGraph.Finish;
end;

function TAudioPipe.Receive(out ABuffer: IMediaAudioBuffer): Boolean;
var
  Bytes: TBytes;
  Ended: Boolean;
begin
  ABuffer:=nil;
  if NOT Assigned(FGraph) then
    Exit(False);
  Result:=FGraph.Receive(FFrame, Ended);
  if NOT Result then
    Exit;
  try
    if FFirst = AV_NOPTS_VALUE then
    begin
      FFirst:=FAnchor;
      if FFrame.pts <> AV_NOPTS_VALUE then
        FFirst:=av_rescale_q(FFrame.pts, FGraph.TimeBase, Rational(1, FRate));
    end;
    SetLength(Bytes, FFrame.nb_samples * FLayout.Channels * av_get_bytes_per_sample(TAVSampleFormat(FFrame.format)));
    Move(FFrame.data[0]^, Bytes[0], Length(Bytes));
    // Counted rather than taken from the frame, so that rounding never adds up.
    ABuffer:=TMediaFrames.CopyAudio(Bytes, FFrame.nb_samples, FRate, FFormat, FLayout,
      TMediaTime.FromTicks(FFirst + FReceived, TMediaRate.Create(1, FRate)), FStreamIndex);
    Inc(FReceived, FFrame.nb_samples);
  finally
    av_frame_unref(FFrame);
  end;
end;

constructor TFilteredReader.Create(const AReader: IMediaReader; const AStage: TMediaFilterStage; const AToken: IMediaCancellationToken);
begin
  inherited Create;
  FReader:=AReader;
  FStage:=AStage;
  FStage.Video:=Copy(AStage.Video);
  FStage.Audio:=Copy(AStage.Audio);
  FToken:=AToken;
  Reset;
end;

function TFilteredReader.FindStream(AIndex: Integer): TMediaStreamInfo;
var
  Streams: TMediaStreams;
  I: Integer;
begin
  Result:=Default(TMediaStreamInfo);
  Streams:=FReader.Info.Streams;
  for I:=0 to Length(Streams) - 1 do
    if Streams[I].Index = AIndex then
      Exit(Streams[I]);
end;

procedure TFilteredReader.OpenVideo;
var
  Stream: TMediaStreamInfo;
  Pipe: TVideoPipe;
  Settings: TMediaVideoPipeSettings;
  Format: TAVPixelFormat;
  Color: TMediaNativeColor;
  FullRange: Boolean;
  Width, Height: Integer;
  Rate: TMediaRate;
begin
  Stream:=FindStream(FStage.VideoIndex);
  Width:=Stream.Width;
  Height:=Stream.Height;
  if FStage.Upright then
    DisplayedSize(Stream, Width, Height);
  Rate:=Stream.FrameRate;
  if Rate.Known AND (FStage.Speed <> 1) then
    Rate:=TMediaRate.Create(Round(Rate.Value * FStage.Speed * 1000), 1000);
  Format:=AV_PIX_FMT_NONE;
  Settings:=TMediaVideoPipeSettings.Create(Width, Height, Rate);
  Settings.TotalDuration:=FStage.Total;
  if FStage.Native then
    Format:=ModernFormat(av_get_pix_fmt(PAnsiChar(AnsiString(Stream.PixelFormatName))), FullRange);
  if IsYUVFormat(Format) then
  begin
    Color:=NativeColor(Stream.Color);
    if FullRange then
      Color.ColorRange:=AVCOL_RANGE_JPEG;
    Pipe:=TVideoPipe.Create(FStage.Video, Settings, Format, Color.Matrix, Color.ColorRange);
  end else
    Pipe:=TVideoPipe.Create(FStage.Video, Settings, AV_PIX_FMT_BGRA, AVCOL_SPC_RGB, AVCOL_RANGE_JPEG);
  FVideo:=Pipe;
  FFormatName:=Pipe.PixelFormatName;
  FWidth:=Pipe.GetWidth;
  FHeight:=Pipe.GetHeight;
  FRate:=Pipe.OutputRate;
end;

procedure TFilteredReader.Reset;
begin
  FVideo:=nil;
  FAudio:=nil;
  FEnded:=False;
  if (FStage.VideoIndex >= 0) AND ((Length(FStage.Video) > 0) OR (FStage.Speed <> 1)) then
    OpenVideo;
  if (Length(FStage.Audio) > 0) OR (FStage.Speed <> 1) then
    FAudio:=OpenAudioPipe(FStage.Audio, FStage.Speed, FStage.Total);
end;

function TFilteredReader.Shifted(const ATime: TMediaTime): TMediaTime;
begin
  Result:=ATime;
  if NOT Result.Valid then
    Exit;
  Result:=Result.Subtract(FStage.Origin);
  if FStage.Speed <> 1 then
    Result:=TMediaTime.FromMicroseconds(Round(Result.Microseconds / FStage.Speed), Result.Estimated);
end;

function TFilteredReader.Upright(const AFrame: IMediaVideoFrame): IMediaVideoFrame;
var
  Frame: PAVFrame;
  Backing: TBytes;
  Color: TMediaNativeColor;
  Stream: TMediaStreamInfo;
begin
  Result:=AFrame;
  if NOT FStage.Upright then
    Exit;
  Stream:=FindStream(AFrame.StreamIndex);
  if IsUpright(Stream) then
    Exit;
  Frame:=ReferenceVideo(AFrame, Backing);
  try
    if IsYUVFormat(TAVPixelFormat(Frame.format)) then
    begin
      Color:=Default(TMediaNativeColor);
      Color.Matrix:=Frame.colorspace;
      Color.ColorRange:=Frame.color_range;
      Color.Transfer:=Frame.color_trc;
      Result:=RenderNative(AFrame, Stream, TMediaImageSettings.Default, PlanarFormat(TAVPixelFormat(Frame.format), False), Color, FToken);
    end else
      Result:=RenderImage(AFrame, Stream, TMediaImageSettings.Default, FToken);
  finally
    av_frame_free(@Frame);
  end;
end;

procedure TFilteredReader.SubmitVideo(const AFrame: IMediaVideoFrame);
var
  Frame: PAVFrame;
  Backing: TBytes;
  Source: IMediaVideoFrame;
  Duration: TMediaTime;
begin
  if NOT AFrame.Timestamp.Valid then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Filter picture', 'Filters require known presentation timestamps');
  Source:=Upright(AFrame);
  Duration:=AFrame.Duration;
  if Duration.Valid AND (FStage.Speed <> 1) then
    Duration:=TMediaTime.FromMicroseconds(Round(Duration.Microseconds / FStage.Speed));
  Frame:=ReferenceVideo(Source, Backing);
  try
    // Submit takes its own copy or reference, so borrowed pixels are safe here.
    FVideo.Submit(TakeVideoFrame(Frame, Shifted(AFrame.Timestamp), Duration, AFrame.StreamIndex, AFrame.FormatChanged));
  finally
    av_frame_free(@Frame);
  end;
end;

procedure TFilteredReader.SubmitAudio(const ABuffer: IMediaAudioBuffer);
begin
  FAudio.Submit(TMediaFrames.CopyAudio(ABuffer.CopyBytes, ABuffer.SampleCount, ABuffer.SampleRate, ABuffer.SampleFormat,
    ABuffer.ChannelLayout, Shifted(ABuffer.Timestamp), ABuffer.StreamIndex));
end;

function TFilteredReader.ReadSample(out ASample: IMediaSample): TMediaReadStatus;
var
  Sample: IMediaSample;
  Frame: IMediaVideoFrame;
  Buffer: IMediaAudioBuffer;
begin
  ASample:=nil;
  Result:=mrsSample;
  while True do
  begin
    if Assigned(FVideo) AND FVideo.Receive(Frame) then
    begin
      ASample:=Frame;
      Exit;
    end;
    if Assigned(FAudio) AND FAudio.Receive(Buffer) then
    begin
      ASample:=Buffer;
      Exit;
    end;
    if FEnded then
      Exit(mrsEndOfInput);
    Result:=FReader.ReadSample(Sample);
    if Result = mrsEndOfInput then
    begin
      FEnded:=True;
      if Assigned(FVideo) then
        FVideo.Finish;
      if Assigned(FAudio) then
        FAudio.Finish;
      Result:=mrsSample;
      Continue;
    end;
    if Result <> mrsSample then
      Exit;
    if (Sample.Kind = mkVideo) AND Assigned(FVideo) then
      SubmitVideo(Sample AS IMediaVideoFrame)
    else
    if (Sample.Kind = mkAudio) AND Assigned(FAudio) then
      SubmitAudio(Sample AS IMediaAudioBuffer)
    else
    begin
      // Without filters only the clock changes.
      if Sample.Timestamp.Valid AND (FStage.Origin.Microseconds <> 0) then
        Sample:=ShiftSample(Sample, Shifted(Sample.Timestamp));
      ASample:=Sample;
      Exit;
    end;
  end;
end;

function TFilteredReader.GetInfo: TMediaInfo;
var
  Streams: TMediaStreams;
  I: Integer;
begin
  Result:=FReader.Info;
  if NOT Assigned(FVideo) then
    Exit;
  Streams:=Result.Streams;
  for I:=0 to Length(Streams) - 1 do
    if Streams[I].Index = FStage.VideoIndex then
    begin
      Streams[I].Width:=FWidth;
      Streams[I].Height:=FHeight;
      if FStage.Native then
        Streams[I].PixelFormatName:=FFormatName;
      if FRate.Known then
        Streams[I].FrameRate:=FRate;
      if FStage.Upright then
      begin
        Streams[I].PixelAspect:=TMediaRate.Create(1, 1);
        Streams[I].DisplayAspect:=TMediaRate.Create(FWidth, FHeight);
        Streams[I].DisplayTransform:=Default(TMediaDisplayTransform);
        Streams[I].RotationKnown:=False;
        Streams[I].RotationDegrees:=0;
      end;
    end;
  Result.Streams:=Streams;
end;

function TFilteredReader.GetPresentationOrigin: TMediaTime;
begin
  Result:=FReader.PresentationOrigin;
end;

procedure TFilteredReader.Seek(const APosition: TMediaTime);
begin
  FReader.Seek(APosition);
  Reset;
end;

procedure TFilteredReader.Close;
begin
  FVideo:=nil;
  FAudio:=nil;
  FReader.Close;
end;

function OpenVideoPipe(const AFilters: TMediaVideoFilters; const ASettings: TMediaVideoPipeSettings): IMediaVideoPipe;
begin
  Result:=TVideoPipe.Create(AFilters, ASettings, AV_PIX_FMT_BGRA, AVCOL_SPC_RGB, AVCOL_RANGE_JPEG);
end;

function OpenAudioPipe(const AFilters: TMediaAudioFilters; ASpeed: Double; const ATotal: TMediaTime): IMediaAudioPipe;
begin
  Result:=TAudioPipe.Create(AFilters, ASpeed, ATotal);
end;

function OpenFilteredReader(const AReader: IMediaReader; const AStage: TMediaFilterStage; const AToken: IMediaCancellationToken): IMediaReader;
begin
  Result:=TFilteredReader.Create(AReader, AStage, AToken);
end;

end.
