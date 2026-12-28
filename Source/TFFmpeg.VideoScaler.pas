unit TFFmpeg.VideoScaler;

interface

uses
  libavutil_buffer,
  libavutil_frame,
  libavutil_pixfmt,
  libswscale;

type
  // Everything a scaling context is prepared for.
  TFFmpegScaleTask = record
    SourceWidth: Integer;
    SourceHeight: Integer;
    SourceFormat: Integer;
    SourceMatrix: TAVColorSpace;
    SourceFullRange: Boolean;
    Width: Integer;
    Height: Integer;
    Format: TAVPixelFormat;
    // A YUV destination with a known matrix and range.
    Tagged: Boolean;
    Matrix: TAVColorSpace;
    ColorRange: TAVColorRange;
    Flags: Integer;
  end;

  // Scales many pictures. The native context is kept until the task changes, and
  // the memory of released pictures is used again.
  TFFmpegScaleContext = class sealed
  private
    FContext: PSwsContext;
    FTask: TFFmpegScaleTask;
    FPool: PAVBufferPool;
    FPoolBytes: Integer;
    FThreads: Integer;
    FThreaded: Boolean;
    function Allocate(AFrame: PAVFrame): Integer;
    function Open(const ATask: TFFmpegScaleTask): Integer;
    procedure SetThreads(AValue: Integer);
  public
    constructor Create;
    destructor Destroy; override;
    class function CreateTask(ASource: PAVFrame; AWidth, AHeight: Integer; AFormat: TAVPixelFormat; ATagged: Boolean;
      AMatrix: TAVColorSpace; ARange: TAVColorRange; AFlags: Integer): TFFmpegScaleTask; static;
    // Writes into the planes of ADestination, which has the size and format of the
    // task. FFmpeg may write up to 64 bytes at once and so past the end of a row.
    function ScaleInto(ASource, ADestination: PAVFrame; const ATask: TFFmpegScaleTask): Integer;
    // As TFFmpegVideoScaler.Scale and ScaleToYUV.
    function Scale(ASource: PAVFrame; const ATask: TFFmpegScaleTask; out ADestination: PAVFrame): Integer;
    // One, the default, scales on the calling thread. Zero uses all processors.
    // Between two YUV matrices FFmpeg gains nothing from more, so they are not used.
    property Threads: Integer read FThreads write SetThreads;
  end;

  TFFmpegVideoScaler = class sealed
  private
    class function Run(ASource: PAVFrame; AWidth, AHeight: Integer; AFormat: TAVPixelFormat; ATagged: Boolean;
      AMatrix: TAVColorSpace; ARange: TAVColorRange; out ADestination: PAVFrame; AFlags: Integer): Integer; static;
  public
    // Borrows ASource. On success caller owns ADestination; on failure it is nil.
    // The destination has independent storage, including when no resize is needed.
    class function Scale(ASource: PAVFrame; AWidth, AHeight: Integer; AFormat: TAVPixelFormat;
      out ADestination: PAVFrame; AFlags: Integer = SWS_AREA): Integer; static;
    // The same for a YUV destination with a known matrix and range, which are
    // converted when the source differs. The other color tags are copied.
    class function ScaleToYUV(ASource: PAVFrame; AWidth, AHeight: Integer; AFormat: TAVPixelFormat; AMatrix: TAVColorSpace;
      ARange: TAVColorRange; out ADestination: PAVFrame; AFlags: Integer = SWS_AREA): Integer; static;
  end;

implementation

uses
  libavutil_error,
  libavutil_imgutils,
  libavutil_opt,
  libavutil_pixdesc;

// Unspecified means BT.601, as FFmpeg's scaler assumes.
function Coefficients(AMatrix: TAVColorSpace): PInteger;
var
  Index: Integer;
begin
  Index:=SWS_CS_DEFAULT;
  case AMatrix of
    AVCOL_SPC_BT709: Index:=SWS_CS_ITU709;
    AVCOL_SPC_FCC: Index:=SWS_CS_FCC;
    AVCOL_SPC_SMPTE240M: Index:=SWS_CS_SMPTE240M;
    AVCOL_SPC_BT2020_NCL: Index:=SWS_CS_BT2020;
  end;
  Result:=sws_getCoefficients(Index);
end;

// Ranges must be known before the context is initialized: equal sizes and formats
// otherwise select a plain copy, which later range settings do not undo.
function OpenPrepared(const ATask: TFFmpegScaleTask; AThreads: Integer): PSwsContext;
var
  Code: Integer;

  procedure SetOption(const AName: AnsiString; AValue: Integer);
  begin
    if Code >= 0 then
      Code:=av_opt_set_int(Result, PAnsiChar(AName), AValue, 0);
  end;

begin
  Result:=sws_alloc_context;
  if NOT Assigned(Result) then
    Exit;
  Code:=0;
  SetOption('srcw', ATask.SourceWidth);
  SetOption('srch', ATask.SourceHeight);
  SetOption('src_format', ATask.SourceFormat);
  if ATask.Tagged then
    SetOption('src_range', Ord(ATask.SourceFullRange));
  SetOption('dstw', ATask.Width);
  SetOption('dsth', ATask.Height);
  SetOption('dst_format', Ord(ATask.Format));
  if ATask.Tagged then
    SetOption('dst_range', Ord(ATask.ColorRange = AVCOL_RANGE_JPEG));
  SetOption('sws_flags', ATask.Flags);
  SetOption('threads', AThreads);
  if Code >= 0 then
    Code:=sws_init_context(Result, nil, nil);
  if Code < 0 then
  begin
    sws_freeContext(Result);
    Result:=nil;
  end;
end;

class function TFFmpegVideoScaler.Scale(ASource: PAVFrame; AWidth, AHeight: Integer; AFormat: TAVPixelFormat;
  out ADestination: PAVFrame; AFlags: Integer): Integer;
begin
  Result:=Run(ASource, AWidth, AHeight, AFormat, False, AVCOL_SPC_UNSPECIFIED, AVCOL_RANGE_UNSPECIFIED, ADestination, AFlags);
end;

class function TFFmpegVideoScaler.ScaleToYUV(ASource: PAVFrame; AWidth, AHeight: Integer; AFormat: TAVPixelFormat;
  AMatrix: TAVColorSpace; ARange: TAVColorRange; out ADestination: PAVFrame; AFlags: Integer): Integer;
begin
  Result:=Run(ASource, AWidth, AHeight, AFormat, True, AMatrix, ARange, ADestination, AFlags);
end;

class function TFFmpegVideoScaler.Run(ASource: PAVFrame; AWidth, AHeight: Integer; AFormat: TAVPixelFormat; ATagged: Boolean;
  AMatrix: TAVColorSpace; ARange: TAVColorRange; out ADestination: PAVFrame; AFlags: Integer): Integer;
var
  Context: TFFmpegScaleContext;
begin
  ADestination:=nil;
  if NOT Assigned(ASource) then
    Exit(AVERROR_EINVAL);
  Context:=TFFmpegScaleContext.Create;
  try
    Result:=Context.Scale(ASource, TFFmpegScaleContext.CreateTask(ASource, AWidth, AHeight, AFormat, ATagged, AMatrix, ARange, AFlags), ADestination);
  finally
    Context.Free;
  end;
end;

function IsPackedRGB(AFormat: TAVPixelFormat): Boolean;
begin
  Result:=(AFormat = AV_PIX_FMT_RGB24) OR (AFormat = AV_PIX_FMT_BGR24) OR (AFormat = AV_PIX_FMT_BGRA) OR (AFormat = AV_PIX_FMT_RGBA) OR
    (AFormat = AV_PIX_FMT_ARGB) OR (AFormat = AV_PIX_FMT_ABGR);
end;

function SameTask(const ALeft, ARight: TFFmpegScaleTask): Boolean;
begin
  Result:=(ALeft.SourceWidth = ARight.SourceWidth) AND (ALeft.SourceHeight = ARight.SourceHeight) AND (ALeft.SourceFormat = ARight.SourceFormat) AND
    (ALeft.SourceMatrix = ARight.SourceMatrix) AND (ALeft.SourceFullRange = ARight.SourceFullRange) AND (ALeft.Width = ARight.Width) AND
    (ALeft.Height = ARight.Height) AND (ALeft.Format = ARight.Format) AND (ALeft.Tagged = ARight.Tagged) AND (ALeft.Matrix = ARight.Matrix) AND
    (ALeft.ColorRange = ARight.ColorRange) AND (ALeft.Flags = ARight.Flags);
end;

constructor TFFmpegScaleContext.Create;
begin
  inherited Create;
  FThreads:=1;
end;

procedure TFFmpegScaleContext.SetThreads(AValue: Integer);
begin
  if AValue = FThreads then
    Exit;
  FThreads:=AValue;
  sws_freeContext(FContext);
  FContext:=nil;
end;

destructor TFFmpegScaleContext.Destroy;
begin
  sws_freeContext(FContext);
  // Lives on until the last picture from it is released.
  av_buffer_pool_uninit(@FPool);
  inherited Destroy;
end;

class function TFFmpegScaleContext.CreateTask(ASource: PAVFrame; AWidth, AHeight: Integer; AFormat: TAVPixelFormat; ATagged: Boolean;
  AMatrix: TAVColorSpace; ARange: TAVColorRange; AFlags: Integer): TFFmpegScaleTask;
begin
  Result.SourceWidth:=ASource.width;
  Result.SourceHeight:=ASource.height;
  Result.SourceFormat:=ASource.format;
  Result.SourceMatrix:=ASource.colorspace;
  Result.SourceFullRange:=ASource.color_range = AVCOL_RANGE_JPEG;
  Result.Width:=AWidth;
  Result.Height:=AHeight;
  Result.Format:=AFormat;
  Result.Tagged:=ATagged;
  Result.Matrix:=AMatrix;
  Result.ColorRange:=ARange;
  Result.Flags:=AFlags;
end;

function TFFmpegScaleContext.Open(const ATask: TFFmpegScaleTask): Integer;
var
  Description: PAVPixFmtDescriptor;
  SourceTable, TargetTable: PInteger;
  SourceRange: Integer;
  Threads: Integer;
begin
  Result:=0;
  if Assigned(FContext) AND SameTask(FTask, ATask) then
    Exit;
  sws_freeContext(FContext);
  FContext:=nil;

  // Bound this convenience scaler; callers requiring larger frames can use the raw API.
  if (ATask.SourceWidth <= 0) OR (ATask.SourceHeight <= 0) OR (ATask.Width <= 0) OR (ATask.Height <= 0) OR
    (Int64(ATask.SourceWidth) * ATask.SourceHeight > 67108864) OR (Int64(ATask.Width) * ATask.Height > 67108864) then
    Exit(AVERROR_EINVAL);
  if (sws_isSupportedInput(TAVPixelFormat(ATask.SourceFormat)) <= 0) OR (sws_isSupportedOutput(ATask.Format) <= 0) then
    Exit(AVERROR_EINVAL);

  Threads:=FThreads;
  if ATask.Tagged AND (ATask.SourceMatrix <> ATask.Matrix) then
    Threads:=1;
  FThreaded:=Threads <> 1;
  if ATask.Tagged OR FThreaded then
    FContext:=OpenPrepared(ATask, Threads)
  else
    FContext:=sws_getContext(ATask.SourceWidth, ATask.SourceHeight, TAVPixelFormat(ATask.SourceFormat), ATask.Width, ATask.Height, ATask.Format,
      ATask.Flags, nil, nil, nil);
  if NOT Assigned(FContext) then
    Exit(AVERROR_ENOMEM);
  FTask:=ATask;

  SourceRange:=Ord(ATask.SourceFullRange);
  if IsPackedRGB(ATask.Format) then
    Result:=sws_setColorspaceDetails(FContext, Coefficients(ATask.SourceMatrix), SourceRange, Coefficients(ATask.SourceMatrix), 1,
      0, 1 SHL 16, 1 SHL 16)
  else
  if ATask.Tagged then
  begin
    Description:=av_pix_fmt_desc_get(TAVPixelFormat(ATask.SourceFormat));
    TargetTable:=Coefficients(ATask.Matrix);
    SourceTable:=TargetTable;
    if (Description.flags AND AV_PIX_FMT_FLAG_RGB) <> 0 then
      SourceRange:=1
    else
    // Without a name on both sides there is nothing to convert between.
    if (ATask.SourceMatrix <> AVCOL_SPC_UNSPECIFIED) AND (ATask.Matrix <> AVCOL_SPC_UNSPECIFIED) then
      SourceTable:=Coefficients(ATask.SourceMatrix);
    Result:=sws_setColorspaceDetails(FContext, SourceTable, SourceRange, TargetTable, Ord(ATask.ColorRange = AVCOL_RANGE_JPEG), 0, 1 SHL 16, 1 SHL 16);
  end;
  if Result < 0 then
  begin
    sws_freeContext(FContext);
    FContext:=nil;
  end;
end;

procedure KeepMemory(AOpaque: Pointer; AData: PByte); cdecl;
begin
end;

// Describes the same pixels. FFmpeg would copy a frame without a buffer or give it
// new memory, so it gets one that owns nothing.
function Describe(AFrame: PAVFrame): PAVFrame;
var
  I: Integer;
begin
  Result:=av_frame_alloc;
  if NOT Assigned(Result) then
    Exit;
  Result.width:=AFrame.width;
  Result.height:=AFrame.height;
  Result.format:=AFrame.format;
  for I:=0 to 3 do
  begin
    Result.data[I]:=AFrame.data[I];
    Result.linesize[I]:=AFrame.linesize[I];
  end;
  Result.buf[0]:=av_buffer_create(AFrame.data[0], 1, KeepMemory, nil, 0);
  if NOT Assigned(Result.buf[0]) then
    av_frame_free(@Result);
end;

function ScaleThreaded(AContext: PSwsContext; ASource, ADestination: PAVFrame): Integer;
var
  Source, Destination: PAVFrame;
begin
  Result:=AVERROR_ENOMEM;
  Source:=Describe(ASource);
  Destination:=Describe(ADestination);
  try
    if Assigned(Source) AND Assigned(Destination) then
      Result:=sws_scale_frame(AContext, Destination, Source);
    if Result > 0 then
      Result:=0;
  finally
    av_frame_free(@Destination);
    av_frame_free(@Source);
  end;
end;

function TFFmpegScaleContext.ScaleInto(ASource, ADestination: PAVFrame; const ATask: TFFmpegScaleTask): Integer;
begin
  if NOT Assigned(ASource) OR NOT Assigned(ASource.data[0]) OR NOT Assigned(ADestination) OR NOT Assigned(ADestination.data[0]) then
    Exit(AVERROR_EINVAL);
  Result:=Open(ATask);
  if Result < 0 then
    Exit;
  if FThreaded then
    Exit(ScaleThreaded(FContext, ASource, ADestination));
  Result:=sws_scale(FContext, @ASource.data[0], @ASource.linesize[0], 0, ASource.height, @ADestination.data[0], @ADestination.linesize[0]);
  if Result = ATask.Height then
    Result:=0
  else
  if Result >= 0 then
    Result:=AVERROR_EINVAL;
end;

// New memory costs more than scaling into it, because the system clears it first.
function TFFmpegScaleContext.Allocate(AFrame: PAVFrame): Integer;
var
  Width, Height, Bytes: Integer;
begin
  // Leaves room for what FFmpeg writes past the rows and below the last one.
  Width:=(AFrame.width + 63) AND NOT 63;
  Height:=(AFrame.height + 31) AND NOT 31;
  Bytes:=av_image_get_buffer_size(TAVPixelFormat(AFrame.format), Width, Height, 64);
  if Bytes < 0 then
    Exit(Bytes);
  Inc(Bytes, 256);
  if NOT Assigned(FPool) OR (FPoolBytes <> Bytes) then
  begin
    av_buffer_pool_uninit(@FPool);
    FPool:=av_buffer_pool_init(Bytes, nil);
    if NOT Assigned(FPool) then
      Exit(AVERROR_ENOMEM);
    FPoolBytes:=Bytes;
  end;
  AFrame.buf[0]:=av_buffer_pool_get(FPool);
  if NOT Assigned(AFrame.buf[0]) then
    Exit(AVERROR_ENOMEM);
  Result:=av_image_fill_arrays(@AFrame.data[0], @AFrame.linesize[0], AFrame.buf[0].data, TAVPixelFormat(AFrame.format), Width, Height, 64);
  AFrame.extended_data:=@AFrame.data[0];
end;

function TFFmpegScaleContext.Scale(ASource: PAVFrame; const ATask: TFFmpegScaleTask; out ADestination: PAVFrame): Integer;
var
  Frame: PAVFrame;
  BufferSize: Integer;
begin
  ADestination:=nil;
  Result:=Open(ATask);
  if Result < 0 then
    Exit;

  // Bound the allocation with its padding in both dimensions.
  BufferSize:=av_image_get_buffer_size(ATask.Format, (ATask.Width + 63) AND NOT 63, (ATask.Height + 31) AND NOT 31, 64);
  if BufferSize < 0 then
    Exit(BufferSize);
  if BufferSize > 256 * 1024 * 1024 - 4096 then
    Exit(AVERROR_EINVAL);

  Frame:=av_frame_alloc;
  if NOT Assigned(Frame) then
    Exit(AVERROR_ENOMEM);
  try
    Frame.width:=ATask.Width;
    Frame.height:=ATask.Height;
    Frame.format:=Ord(ATask.Format);
    Result:=Allocate(Frame);
    if Result < 0 then
      Exit;
    Result:=ScaleInto(ASource, Frame, ATask);
    if Result < 0 then
      Exit;

    // Preserve timing, but not source color-space tags that may no longer describe RGB output.
    Frame.pts:=ASource.pts;
    Frame.duration:=ASource.duration;
    Frame.sample_aspect_ratio.num:=1;
    Frame.sample_aspect_ratio.den:=1;
    if IsPackedRGB(ATask.Format) then
    begin
      Frame.colorspace:=AVCOL_SPC_RGB;
      Frame.color_range:=AVCOL_RANGE_JPEG;
      Frame.color_primaries:=ASource.color_primaries;
      Frame.color_trc:=ASource.color_trc;
    end;

    if ATask.Tagged then
    begin
      Frame.colorspace:=ATask.Matrix;
      Frame.color_range:=ATask.ColorRange;
      Frame.color_primaries:=ASource.color_primaries;
      Frame.color_trc:=ASource.color_trc;
      Frame.chroma_location:=ASource.chroma_location;
    end;

    ADestination:=Frame;
    Frame:=nil;
  finally
    av_frame_free(@Frame);
  end;
end;

end.
