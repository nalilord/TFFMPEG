unit TFFmpeg.VideoScaler;

interface

uses
  libavutil_frame,
  libavutil_pixfmt,
  libswscale;

type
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
function OpenTagged(ASource: PAVFrame; AWidth, AHeight: Integer; AFormat: TAVPixelFormat; ARange: TAVColorRange;
  AFlags: Integer): PSwsContext;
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
  SetOption('srcw', ASource.width);
  SetOption('srch', ASource.height);
  SetOption('src_format', ASource.format);
  SetOption('src_range', Ord(ASource.color_range = AVCOL_RANGE_JPEG));
  SetOption('dstw', AWidth);
  SetOption('dsth', AHeight);
  SetOption('dst_format', Ord(AFormat));
  SetOption('dst_range', Ord(ARange = AVCOL_RANGE_JPEG));
  SetOption('sws_flags', AFlags);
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
  Description: PAVPixFmtDescriptor;
  SourceTable, TargetTable: PInteger;
  Context: PSwsContext;
  Frame: PAVFrame;
  Rows: Integer;
  SourceRange: Integer;
  BufferSize: Integer;
begin
  Result:=AVERROR_EINVAL;
  ADestination:=nil;
  if NOT Assigned(ASource) OR (ASource.width <= 0) OR (ASource.height <= 0) OR (AWidth <= 0) OR (AHeight <= 0) OR NOT Assigned(ASource.data[0]) then
    Exit;

  // Bound this convenience allocator; callers requiring larger frames can use the raw API.
  if (Int64(ASource.width) * ASource.height > 67108864) OR (Int64(AWidth) * AHeight > 67108864) then
    Exit;
  if (sws_isSupportedInput(TAVPixelFormat(ASource.format)) <= 0) OR (sws_isSupportedOutput(AFormat) <= 0) then
    Exit;

  // av_frame_get_buffer can pad both dimensions, not just each row's byte
  // count. Include a conservative bound plus per-plane padding before allocation.
  BufferSize:=av_image_get_buffer_size(AFormat, (AWidth + 31) AND NOT 31, (AHeight + 31) AND NOT 31, 32);
  if BufferSize < 0 then
    Exit(BufferSize);
  if BufferSize > 256 * 1024 * 1024 - 4096 then
    Exit;

  if ATagged then
    Context:=OpenTagged(ASource, AWidth, AHeight, AFormat, ARange, AFlags)
  else
    Context:=sws_getContext(ASource.width, ASource.height, TAVPixelFormat(ASource.format), AWidth, AHeight, AFormat, AFlags, nil, nil, nil);
  if NOT Assigned(Context) then
    Exit(AVERROR_ENOMEM);

  Frame:=nil;

  try
    if AFormat IN [AV_PIX_FMT_RGB24, AV_PIX_FMT_BGR24, AV_PIX_FMT_BGRA, AV_PIX_FMT_RGBA] then
    begin
      SourceRange:=Ord(ASource.color_range = AVCOL_RANGE_JPEG);
      Result:=sws_setColorspaceDetails(Context, Coefficients(ASource.colorspace), SourceRange,
        Coefficients(ASource.colorspace), 1, 0, 1 SHL 16, 1 SHL 16);
      if Result < 0 then
        Exit;
    end else
    if ATagged then
    begin
      Description:=av_pix_fmt_desc_get(TAVPixelFormat(ASource.format));
      TargetTable:=Coefficients(AMatrix);
      SourceTable:=TargetTable;
      SourceRange:=1;
      if (Description.flags AND AV_PIX_FMT_FLAG_RGB) = 0 then
      begin
        SourceRange:=Ord(ASource.color_range = AVCOL_RANGE_JPEG);
        // Without a name on both sides there is nothing to convert between.
        if (ASource.colorspace <> AVCOL_SPC_UNSPECIFIED) AND (AMatrix <> AVCOL_SPC_UNSPECIFIED) then
          SourceTable:=Coefficients(ASource.colorspace);
      end;
      Result:=sws_setColorspaceDetails(Context, SourceTable, SourceRange, TargetTable, Ord(ARange = AVCOL_RANGE_JPEG), 0, 1 SHL 16, 1 SHL 16);
      if Result < 0 then
        Exit;
    end;

    Frame:=av_frame_alloc;
    if NOT Assigned(Frame) then
      Exit(AVERROR_ENOMEM);

    Frame.width:=AWidth;
    Frame.height:=AHeight;
    Frame.format:=Ord(AFormat);
    Result:=av_frame_get_buffer(Frame, 32);
    if Result < 0 then
      Exit;

    Rows:=sws_scale(Context, @ASource.data[0], @ASource.linesize[0], 0, ASource.height, @Frame.data[0], @Frame.linesize[0]);
    if Rows <> AHeight then
    begin
      Result:=AVERROR_EINVAL;
      if Rows < 0 then
        Result:=Rows;
      Exit;
    end;

    // Preserve timing, but not source color-space tags that may no longer describe RGB output.
    Frame.pts:=ASource.pts;
    Frame.duration:=ASource.duration;
    Frame.sample_aspect_ratio.num:=1;
    Frame.sample_aspect_ratio.den:=1;
    if AFormat IN [AV_PIX_FMT_RGB24, AV_PIX_FMT_BGR24, AV_PIX_FMT_BGRA, AV_PIX_FMT_RGBA] then
    begin
      Frame.colorspace:=AVCOL_SPC_RGB;
      Frame.color_range:=AVCOL_RANGE_JPEG;
      Frame.color_primaries:=ASource.color_primaries;
      Frame.color_trc:=ASource.color_trc;
    end;

    if ATagged then
    begin
      Frame.colorspace:=AMatrix;
      Frame.color_range:=ARange;
      Frame.color_primaries:=ASource.color_primaries;
      Frame.color_trc:=ASource.color_trc;
      Frame.chroma_location:=ASource.chroma_location;
    end;

    ADestination:=Frame;
    Frame:=nil;

    Result:=0;
  finally
    av_frame_free(@Frame);
    sws_freeContext(Context);
  end;
end;

end.
