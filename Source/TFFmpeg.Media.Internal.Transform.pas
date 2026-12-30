unit TFFmpeg.Media.Internal.Transform;

interface

uses
  TFFmpeg.Media.Transform;

function CreateMediaToneMapCache: IMediaToneMapCache;
function OpenVideoConverter(const ASettings: TMediaVideoConverterSettings): IMediaVideoConverter;

implementation

uses
{$IFDEF FPC}
  SysUtils,
  SyncObjs,
{$ELSE}
  System.SysUtils,
  System.SyncObjs,
{$ENDIF}
  libavutil_error,
  libavutil_frame,
  libavutil_imgutils,
  libavutil_pixfmt,
  libavutil_rational,
  libswscale,
  TFFmpeg.Utils,
  TFFmpeg.VideoScaler,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Internal.FloatGuard,
  TFFmpeg.Media.Internal.Frames,
  TFFmpeg.Media.Internal.Pixels;

const
  // The most that FFmpeg's scaler writes at once.
  WRITE_BYTES = 64;

type
  IToneMapStorage = interface
    ['{C623EADD-EC44-437A-B919-4411934BA3AB}']
    function Take(AFlags, AThreads: Integer): PSwsContext;
    procedure Exchange(var AContext: PSwsContext);
  end;

  TToneMapCache = class(TInterfacedObject, IMediaToneMapCache, IToneMapStorage)
  private
    FLock: TCriticalSection;
    FIdle: PSwsContext;
  public
    constructor Create;
    destructor Destroy; override;
    function HasIdleContext: Boolean;
    procedure Clear;
    function Take(AFlags, AThreads: Integer): PSwsContext;
    procedure Exchange(var AContext: PSwsContext);
  end;

  TVideoConverterSession = class(TInterfacedObject, IMediaVideoConverter)
  private
    FSettings: TMediaVideoConverterSettings;
    FColor: TMediaNativeColor;
    FFlags: Integer;
    FScaler: TFFmpegScaleContext;
    FToneMapper: PSwsContext;
    FStorage: IToneMapStorage;
    // Holds pictures whose rows FFmpeg would write past.
    FScratch: PAVFrame;
    // Only the header. No destination addresses survive ConvertInto.
    FDestination: PAVFrame;
    function SourceFrame(const AFrame: IMediaVideoFrame; out AOwned: PAVFrame; out ABacking: TBytes): PAVFrame;
    function CreateTask(ASource: PAVFrame; AWidth, AHeight: Integer; AFormat: TAVPixelFormat): TFFmpegScaleTask;
    function MapToSDR(ASource, ATarget: PAVFrame): Integer;
    procedure PrepareScratch(AWidth, AHeight: Integer; AFormat: TAVPixelFormat);
    procedure Scale(ASource, ATarget: PAVFrame; const ATask: TFFmpegScaleTask);
  public
    constructor Create(const ASettings: TMediaVideoConverterSettings);
    destructor Destroy; override;
    function Convert(const AFrame: IMediaVideoFrame): IMediaPicture;
    procedure ConvertInto(const AFrame: IMediaVideoFrame; const ATarget: TMediaPicturePlanes);
  end;

function CreateMediaToneMapCache: IMediaToneMapCache;
begin
  Result:=TToneMapCache.Create;
end;

constructor TToneMapCache.Create;
begin
  inherited Create;
  FLock:=TCriticalSection.Create;
end;

destructor TToneMapCache.Destroy;
begin
  if Assigned(FIdle) then
    sws_free_context(@FIdle);
  FLock.Free;
  inherited Destroy;
end;

function TToneMapCache.HasIdleContext: Boolean;
begin
  FLock.Acquire;
  try
    Result:=Assigned(FIdle);
  finally
    FLock.Release;
  end;
end;

procedure TToneMapCache.Clear;
var
  Context: PSwsContext;
begin
  Context:=nil;
  Exchange(Context);
  if Assigned(Context) then
    sws_free_context(@Context);
end;

function TToneMapCache.Take(AFlags, AThreads: Integer): PSwsContext;
begin
  Result:=nil;
  FLock.Acquire;
  try
    if Assigned(FIdle) AND (FIdle.flags = Cardinal(AFlags)) AND (FIdle.threads = AThreads) then
    begin
      Result:=FIdle;
      FIdle:=nil;
    end;
  finally
    FLock.Release;
  end;
end;

procedure TToneMapCache.Exchange(var AContext: PSwsContext);
var
  Old: PSwsContext;
begin
  // Return the previous entry to the caller for release outside the lock.
  FLock.Acquire;
  try
    Old:=FIdle;
    FIdle:=AContext;
    AContext:=Old;
  finally
    FLock.Release;
  end;
end;

function OpenVideoConverter(const ASettings: TMediaVideoConverterSettings): IMediaVideoConverter;
begin
  Result:=TVideoConverterSession.Create(ASettings);
end;

procedure CheckScaled(ACode: Integer);
begin
  if ACode = AVERROR_EINVAL then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Convert picture', 'FFmpeg cannot convert between these picture formats', ACode);
  if ACode < 0 then
    raise EFFmpegMediaError.Create(mecDecode, 'Convert picture', FFmpegErrorText(ACode), ACode);
end;

// Whether scaling would change nothing.
function Fits(const ATask: TFFmpegScaleTask): Boolean;
begin
  Result:=(ATask.SourceWidth = ATask.Width) AND (ATask.SourceHeight = ATask.Height) AND (ATask.SourceFormat = Ord(ATask.Format)) AND
    (NOT ATask.Tagged OR ((ATask.SourceMatrix = ATask.Matrix) AND (ATask.SourceFullRange = (ATask.ColorRange = AVCOL_RANGE_JPEG))));
end;

constructor TVideoConverterSession.Create(const ASettings: TMediaVideoConverterSettings);
begin
  inherited Create;
  ASettings.Validate;
  FSettings:=ASettings;
  if ASettings.ToneMapToSDR AND Assigned(ASettings.ToneMapCache) AND NOT Supports(ASettings.ToneMapCache, IToneMapStorage, FStorage) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Create converter', 'Use CreateToneMapCache for tone mapping');
  FColor:=NativeColor(ASettings.Color);
  case ASettings.Scaling of
    mslBilinear: FFlags:=SWS_BILINEAR;
    mslBicubic: FFlags:=SWS_BICUBIC;
    mslLanczos: FFlags:=SWS_LANCZOS;
    else FFlags:=SWS_AREA;
  end;
  FScaler:=TFFmpegScaleContext.Create;
  FScaler.Threads:=ASettings.Threads;
end;

destructor TVideoConverterSession.Destroy;
begin
  if Assigned(FToneMapper) AND Assigned(FStorage) then
    FStorage.Exchange(FToneMapper);
  if Assigned(FToneMapper) then
    sws_free_context(@FToneMapper);
  FScaler.Free;
  av_frame_free(@FDestination);
  av_frame_free(@FScratch);
  inherited Destroy;
end;

function TVideoConverterSession.SourceFrame(const AFrame: IMediaVideoFrame; out AOwned: PAVFrame; out ABacking: TBytes): PAVFrame;
var
  FullRange: Boolean;
begin
  AOwned:=nil;
  ABacking:=nil;
  Result:=BorrowVideoFrame(AFrame);
  if Assigned(Result) AND (Ord(ModernFormat(TAVPixelFormat(Result.format), FullRange)) = Result.format) AND NOT FullRange AND
    ((Result.format <> Ord(AV_PIX_FMT_GRAY8)) OR (Result.color_range <> AVCOL_RANGE_UNSPECIFIED)) then
    Exit;
  // A foreign picture needs wrapping. Adjusting legacy color tags needs a
  // private header even when its pixels can be shared.
  AOwned:=ReferenceVideo(AFrame, ABacking);
  Result:=AOwned;
  Result.format:=Ord(ModernFormat(TAVPixelFormat(Result.format), FullRange));
  if FullRange OR ((Result.format = Ord(AV_PIX_FMT_GRAY8)) AND (Result.color_range = AVCOL_RANGE_UNSPECIFIED)) then
    Result.color_range:=AVCOL_RANGE_JPEG;
end;

function TVideoConverterSession.CreateTask(ASource: PAVFrame; AWidth, AHeight: Integer; AFormat: TAVPixelFormat): TFFmpegScaleTask;
var
  Tagged: Boolean;
  Matrix: TAVColorSpace;
  ColorRange: TAVColorRange;
begin
  if FSettings.ToneMapToSDR AND IsHDR(ASource.color_trc) then
  begin
    if (ASource.color_primaries <> AVCOL_PRI_BT2020) OR (ASource.colorspace <> AVCOL_SPC_BT2020_NCL) OR
      NOT (ASource.color_range IN [AVCOL_RANGE_MPEG, AVCOL_RANGE_JPEG]) OR NOT IsYUVFormat(TAVPixelFormat(ASource.format)) OR
      (RGBPixelBytes(PublicPixelFormat(AFormat)) = 0) then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Convert picture', 'Tone mapping needs tagged BT.2020 YUV input and packed RGB output');
  end;
  Tagged:=IsYUVFormat(AFormat);
  Matrix:=ASource.colorspace;
  ColorRange:=ASource.color_range;
  if NOT IsYUVFormat(TAVPixelFormat(ASource.format)) then
  begin
    Matrix:=AVCOL_SPC_SMPTE170M;
    ColorRange:=AVCOL_RANGE_MPEG;
  end else
  if NOT Tagged then
  begin
    if IsHDR(ASource.color_trc) AND NOT FSettings.ToneMapToSDR then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Convert picture', 'HDR to SDR conversion requires tone mapping, which is unsupported');
    if NOT (ASource.colorspace IN [AVCOL_SPC_RGB, AVCOL_SPC_BT709, AVCOL_SPC_UNSPECIFIED, AVCOL_SPC_FCC, AVCOL_SPC_BT470BG,
      AVCOL_SPC_SMPTE170M, AVCOL_SPC_SMPTE240M, AVCOL_SPC_BT2020_NCL]) then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Convert picture', 'Unsupported source color matrix');
  end;
  if AFormat = AV_PIX_FMT_GRAY8 then
    ColorRange:=AVCOL_RANGE_JPEG;
  if FSettings.Color.Matrix <> '' then
    Matrix:=FColor.Matrix;
  if FSettings.Color.RangeName <> '' then
    ColorRange:=FColor.ColorRange;
  Result:=TFFmpegScaleContext.CreateTask(ASource, AWidth, AHeight, AFormat, Tagged, Matrix, ColorRange, FFlags);
end;

function TVideoConverterSession.MapToSDR(ASource, ATarget: PAVFrame): Integer;
begin
  // The frame API builds the color transform from the two descriptions.
  // A preinitialized scaler would only convert matrix and range.
  // Only the first HDR frame can take an idle context. The frame API
  // rechecks input and output formats, size and color on every call.
  if NOT Assigned(FToneMapper) AND Assigned(FStorage) then
    FToneMapper:=FStorage.Take(FFlags, FSettings.Threads);
  if NOT Assigned(FToneMapper) then
  begin
    FToneMapper:=sws_alloc_context;
    if NOT Assigned(FToneMapper) then
      Exit(AVERROR_ENOMEM);
    FToneMapper.flags:=FFlags;
    FToneMapper.threads:=FSettings.Threads;
    FToneMapper.intent:=Ord(SWS_INTENT_PERCEPTUAL);
  end;
  ATarget.colorspace:=AVCOL_SPC_RGB;
  ATarget.color_range:=AVCOL_RANGE_JPEG;
  ATarget.color_primaries:=AVCOL_PRI_BT709;
  ATarget.color_trc:=AVCOL_TRC_BT709;
  ATarget.flags:=ASource.flags AND (AV_FRAME_FLAG_INTERLACED OR AV_FRAME_FLAG_TOP_FIELD_FIRST);
  Result:=sws_scale_frame(FToneMapper, ATarget, ASource);
  if Result < 0 then
    sws_free_context(@FToneMapper);
  if (Result < 0) AND (Result <> AVERROR_ENOMEM) then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Tone mapping', FFmpegErrorText(Result), Result);
end;

procedure TVideoConverterSession.Scale(ASource, ATarget: PAVFrame; const ATask: TFFmpegScaleTask);
var
  Guard: TMediaFloatGuard;
  Code: Integer;
begin
  Guard.Enter;
  try
    if FSettings.ToneMapToSDR AND IsHDR(ASource.color_trc) then
      Code:=MapToSDR(ASource, ATarget)
    else
      Code:=FScaler.ScaleInto(ASource, ATarget, ATask);
  finally
    Guard.Leave;
  end;
  CheckScaled(Code);
end;

function TVideoConverterSession.Convert(const AFrame: IMediaVideoFrame): IMediaPicture;
var
  Source, Owned, Target: PAVFrame;
  Backing: TBytes;
  Picture: IMediaPicture;
  Task: TFFmpegScaleTask;
  Guard: TMediaFloatGuard;
  Format: TAVPixelFormat;
  Width, Height, Code: Integer;
begin
  Picture:=OpenPicture(AFrame);
  Target:=nil;
  Source:=SourceFrame(Picture, Owned, Backing);
  try
    Format:=NativePixelFormat(FSettings.PixelFormat);
    if FSettings.PixelFormat = mpfNative then
      Format:=TAVPixelFormat(Source.format);
    Width:=FSettings.Width;
    Height:=FSettings.Height;
    if Width = 0 then
    begin
      Width:=Source.width;
      Height:=Source.height;
    end;
    Task:=CreateTask(Source, Width, Height, Format);
    if Fits(Task) then
      Exit(Picture);

    Guard.Enter;
    try
      if FSettings.ToneMapToSDR AND IsHDR(Source.color_trc) then
      begin
        Target:=av_frame_alloc;
        if NOT Assigned(Target) then
          raise EFFmpegMediaError.Create(mecDecode, 'Tone mapping', 'Cannot allocate picture');
        Target.width:=Width;
        Target.height:=Height;
        Target.format:=Ord(Format);
        Code:=MapToSDR(Source, Target);
      end else
        Code:=FScaler.Scale(Source, Task, Target);
    finally
      Guard.Leave;
    end;
    CheckScaled(Code);
    Target.sample_aspect_ratio:=Default(TAVRational);
    if (Source.sample_aspect_ratio.num > 0) AND (Source.sample_aspect_ratio.den > 0) then
      av_reduce(@Target.sample_aspect_ratio.num, @Target.sample_aspect_ratio.den,
        Int64(Source.sample_aspect_ratio.num) * Source.width * Height, Int64(Source.sample_aspect_ratio.den) * Source.height * Width, 1 SHL 30);
    Target.flags:=Source.flags;
    // Fields do not survive a change of the height.
    if Height <> Source.height then
      Target.flags:=Target.flags AND NOT (AV_FRAME_FLAG_INTERLACED OR AV_FRAME_FLAG_TOP_FIELD_FIRST);
    Target.decode_error_flags:=Source.decode_error_flags;
    if Task.Tagged then
    begin
      if Target.color_primaries = AVCOL_PRI_UNSPECIFIED then
        Target.color_primaries:=FColor.Primaries;
      if Target.color_trc = AVCOL_TRC_UNSPECIFIED then
        Target.color_trc:=FColor.Transfer;
    end;
    Result:=TakePicture(Target, Picture.PresentationTicks, Picture.DurationTicks, Picture.TimeBase, Picture.StreamIndex, Picture.FormatChanged);
  finally
    av_frame_free(@Target);
    av_frame_free(@Owned);
  end;
end;

procedure TVideoConverterSession.PrepareScratch(AWidth, AHeight: Integer; AFormat: TAVPixelFormat);
begin
  if Assigned(FScratch) AND (FScratch.width = AWidth) AND (FScratch.height = AHeight) AND (FScratch.format = Ord(AFormat)) then
    Exit;
  av_frame_free(@FScratch);
  FScratch:=av_frame_alloc;
  if Assigned(FScratch) then
  begin
    FScratch.width:=AWidth;
    FScratch.height:=AHeight;
    FScratch.format:=Ord(AFormat);
    if av_frame_get_buffer(FScratch, 0) >= 0 then
      Exit;
    av_frame_free(@FScratch);
  end;
  raise EFFmpegMediaError.Create(mecDecode, 'Convert picture', 'Cannot allocate picture');
end;

procedure TVideoConverterSession.ConvertInto(const AFrame: IMediaVideoFrame; const ATarget: TMediaPicturePlanes);
var
  Source, Owned, Target: PAVFrame;
  Backing: TBytes;
  Task: TFFmpegScaleTask;
  Expected: TMediaPicturePlanes;
  Format: TAVPixelFormat;
  Direct: Boolean;
  I: Integer;
begin
  Expected:=LayOutPlanes(ATarget.PixelFormat, ATarget.Width, ATarget.Height, nil, 1);
  Direct:=ATarget.Count = Expected.Count;
  for I:=0 to Expected.Count - 1 do
    if (ATarget.Count <> Expected.Count) OR NOT Assigned(ATarget.Planes[I].Data) OR (ATarget.Planes[I].Rows < Expected.Planes[I].Rows) OR
      (ATarget.Planes[I].RowBytes < Expected.Planes[I].RowBytes) OR (Abs(Int64(ATarget.Planes[I].Stride)) < Expected.Planes[I].RowBytes) then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Convert picture', 'The target planes do not hold a picture of this size and format')
    else
      Direct:=Direct AND ((Expected.Planes[I].RowBytes MOD WRITE_BYTES = 0) OR (FSettings.DirectRows AND
        (Abs(Int64(ATarget.Planes[I].Stride)) >= ((Expected.Planes[I].RowBytes + WRITE_BYTES - 1) AND NOT (WRITE_BYTES - 1)))));
  Format:=NativePixelFormat(ATarget.PixelFormat);

  if NOT Assigned(FDestination) then
  begin
    FDestination:=av_frame_alloc;
    if NOT Assigned(FDestination) then
      raise EFFmpegMediaError.Create(mecDecode, 'Convert picture', 'Cannot allocate picture');
  end;
  Target:=FDestination;
  Source:=SourceFrame(AFrame, Owned, Backing);
  try
    Target.width:=ATarget.Width;
    Target.height:=ATarget.Height;
    Target.format:=Ord(Format);
    for I:=0 to Expected.Count - 1 do
    begin
      Target.data[I]:=ATarget.Planes[I].Data;
      Target.linesize[I]:=ATarget.Planes[I].Stride;
    end;

    Task:=CreateTask(Source, ATarget.Width, ATarget.Height, Format);
    if Fits(Task) then
      av_image_copy(@Target.data[0], @Target.linesize[0], @Source.data[0], @Source.linesize[0], Format, Target.width, Target.height)
    else
    if Direct then
      Scale(Source, Target, Task)
    else
    begin
      if FSettings.DirectRows then
        raise EFFmpegMediaError.Create(mecInvalidSettings, 'Convert picture', 'Direct scaling needs writable rows rounded up to 64 bytes');
      PrepareScratch(Target.width, Target.height, Format);
      Scale(Source, FScratch, Task);
      av_image_copy(@Target.data[0], @Target.linesize[0], @FScratch.data[0], @FScratch.linesize[0], Format, Target.width, Target.height);
    end;
  finally
    av_frame_unref(Target);
    av_frame_free(@Owned);
  end;
end;

end.
