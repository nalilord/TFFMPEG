unit TFFmpeg.Media.Internal.Pixels;

interface

uses
  libavutil_frame,
  libavutil_pixfmt,
  TFFmpeg.Media.Types;

type
  TMediaNativeColor = record
    Matrix: TAVColorSpace;
    ColorRange: TAVColorRange;
    Primaries: TAVColorPrimaries;
    Transfer: TAVColorTransferCharacteristic;
    ChromaLocation: TAVChromaLocation;
  end;

// AV_PIX_FMT_NONE without a fixed equivalent.
function NativePixelFormat(AFormat: TMediaPixelFormat): TAVPixelFormat;
// mpfNative for every layout without a public name.
function PublicPixelFormat(AFormat: TAVPixelFormat): TMediaPixelFormat;
// Of one packed RGB plane; zero for all other formats.
function RGBPixelBytes(AFormat: TMediaPixelFormat): Integer;
// A named format that is not RGB.
function IsNamedYUV(AFormat: TMediaPixelFormat): Boolean;
// NativeColor with the format's own default: gray is full range.
function PictureColor(AFormat: TMediaPixelFormat; const AColor: TMediaColorInfo): TMediaNativeColor;
// The format without FFmpeg's obsolete way of marking full range.
function ModernFormat(AFormat: TAVPixelFormat; out AFullRange: Boolean): TAVPixelFormat;
function IsYUVFormat(AFormat: TAVPixelFormat): Boolean;
// Whether pictures can have transparent parts, including palettes.
function HasTransparency(AFormat: TAVPixelFormat): Boolean;
function PixelDepth(AFormat: TAVPixelFormat): Integer;
// The nearest format with one 8 or 10 bit plane per component. Symmetric formats
// have the same chroma resolution in both directions, so that they can be rotated.
function PlanarFormat(AFormat: TAVPixelFormat; ASymmetric: Boolean): TAVPixelFormat;
procedure ChromaShifts(AFormat: TAVPixelFormat; out AWidthShift, AHeightShift: Integer);
function IsHDR(ATransfer: TAVColorTransferCharacteristic): Boolean;
// Empty names select BT.601 in limited range; "unknown" stays unspecified.
function NativeColor(const AColor: TMediaColorInfo): TMediaNativeColor;
procedure TagFrame(AFrame: PAVFrame; const AColor: TMediaNativeColor);
function PublicColor(AFrame: PAVFrame): TMediaColorInfo;

implementation

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  libavutil_pixdesc,
  TFFmpeg.Utils,
  TFFmpeg.Media.Errors;

function NativePixelFormat(AFormat: TMediaPixelFormat): TAVPixelFormat;
begin
  case AFormat of
    mpfRGB24: Result:=AV_PIX_FMT_RGB24;
    mpfBGRA32: Result:=AV_PIX_FMT_BGRA;
    mpfYUV420P: Result:=AV_PIX_FMT_YUV420P;
    mpfYUV422P: Result:=AV_PIX_FMT_YUV422P;
    mpfYUV444P: Result:=AV_PIX_FMT_YUV444P;
    mpfYUV420P10: Result:=AV_PIX_FMT_YUV420P10LE;
    mpfYUV422P10: Result:=AV_PIX_FMT_YUV422P10LE;
    mpfYUV444P10: Result:=AV_PIX_FMT_YUV444P10LE;
    mpfNV12: Result:=AV_PIX_FMT_NV12;
    mpfP010: Result:=AV_PIX_FMT_P010LE;
    mpfRGBA32: Result:=AV_PIX_FMT_RGBA;
    mpfBGR24: Result:=AV_PIX_FMT_BGR24;
    mpfARGB32: Result:=AV_PIX_FMT_ARGB;
    mpfABGR32: Result:=AV_PIX_FMT_ABGR;
    mpfNV21: Result:=AV_PIX_FMT_NV21;
    mpfYUYV422: Result:=AV_PIX_FMT_YUYV422;
    mpfUYVY422: Result:=AV_PIX_FMT_UYVY422;
    mpfGray8: Result:=AV_PIX_FMT_GRAY8;
    else Result:=AV_PIX_FMT_NONE;
  end;
end;

function PublicPixelFormat(AFormat: TAVPixelFormat): TMediaPixelFormat;
begin
  Result:=mpfNative;
  if AFormat <> AV_PIX_FMT_NONE then
    for Result:=mpfRGB24 to High(TMediaPixelFormat) do
      if NativePixelFormat(Result) = AFormat then
        Exit;
  Result:=mpfNative;
end;

function RGBPixelBytes(AFormat: TMediaPixelFormat): Integer;
begin
  case AFormat of
    mpfRGB24, mpfBGR24: Result:=3;
    mpfBGRA32, mpfRGBA32, mpfARGB32, mpfABGR32: Result:=4;
    else Result:=0;
  end;
end;

function IsNamedYUV(AFormat: TMediaPixelFormat): Boolean;
begin
  Result:=(NativePixelFormat(AFormat) <> AV_PIX_FMT_NONE) AND (RGBPixelBytes(AFormat) = 0);
end;

function ModernFormat(AFormat: TAVPixelFormat; out AFullRange: Boolean): TAVPixelFormat;
begin
  AFullRange:=True;
  case AFormat of
    AV_PIX_FMT_YUVJ420P: Exit(AV_PIX_FMT_YUV420P);
    AV_PIX_FMT_YUVJ422P: Exit(AV_PIX_FMT_YUV422P);
    AV_PIX_FMT_YUVJ444P: Exit(AV_PIX_FMT_YUV444P);
    AV_PIX_FMT_YUVJ440P: Exit(AV_PIX_FMT_YUV440P);
    AV_PIX_FMT_YUVJ411P: Exit(AV_PIX_FMT_YUV411P);
  end;
  AFullRange:=False;
  Result:=AFormat;
end;

function HasFlag(AFormat: TAVPixelFormat; AFlags: Integer): Boolean;
var
  Description: PAVPixFmtDescriptor;
begin
  Description:=av_pix_fmt_desc_get(AFormat);
  Result:=Assigned(Description) AND ((Description.flags AND AFlags) <> 0);
end;

function IsYUVFormat(AFormat: TAVPixelFormat): Boolean;
begin
  Result:=Assigned(av_pix_fmt_desc_get(AFormat)) AND NOT HasFlag(AFormat, AV_PIX_FMT_FLAG_RGB OR AV_PIX_FMT_FLAG_PAL OR
    AV_PIX_FMT_FLAG_BAYER OR AV_PIX_FMT_FLAG_XYZ OR AV_PIX_FMT_FLAG_HWACCEL) AND
    (AFormat <> AV_PIX_FMT_MONOWHITE) AND (AFormat <> AV_PIX_FMT_MONOBLACK);
end;

function HasTransparency(AFormat: TAVPixelFormat): Boolean;
begin
  Result:=HasFlag(AFormat, AV_PIX_FMT_FLAG_ALPHA OR AV_PIX_FMT_FLAG_PAL);
end;

function PixelDepth(AFormat: TAVPixelFormat): Integer;
var
  Description: PAVPixFmtDescriptor;
begin
  Result:=0;
  Description:=av_pix_fmt_desc_get(AFormat);
  if Assigned(Description) then
    Result:=Description.comp[0].depth;
end;

procedure ChromaShifts(AFormat: TAVPixelFormat; out AWidthShift, AHeightShift: Integer);
var
  Description: PAVPixFmtDescriptor;
begin
  AWidthShift:=0;
  AHeightShift:=0;
  Description:=av_pix_fmt_desc_get(AFormat);
  if NOT Assigned(Description) then
    Exit;
  AWidthShift:=Description.log2_chroma_w;
  AHeightShift:=Description.log2_chroma_h;
end;

function PlanarFormat(AFormat: TAVPixelFormat; ASymmetric: Boolean): TAVPixelFormat;
var
  Deep: Boolean;
  WidthShift, HeightShift: Integer;
begin
  ChromaShifts(AFormat, WidthShift, HeightShift);
  Deep:=PixelDepth(AFormat) > 8;
  if (WidthShift > 0) AND (HeightShift > 0) then
  begin
    Result:=AV_PIX_FMT_YUV420P;
    if Deep then
      Result:=AV_PIX_FMT_YUV420P10LE;
  end else
  if (WidthShift > 0) AND NOT ASymmetric then
  begin
    Result:=AV_PIX_FMT_YUV422P;
    if Deep then
      Result:=AV_PIX_FMT_YUV422P10LE;
  end else
  begin
    Result:=AV_PIX_FMT_YUV444P;
    if Deep then
      Result:=AV_PIX_FMT_YUV444P10LE;
  end;
end;

function IsHDR(ATransfer: TAVColorTransferCharacteristic): Boolean;
begin
  Result:=(ATransfer = AVCOL_TRC_SMPTE2084) OR (ATransfer = AVCOL_TRC_ARIB_STD_B67);
end;

function CheckedName(ACode: Integer; const AName: String): Integer;
begin
  Result:=ACode;
  if ACode < 0 then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Video color', 'Unknown color name: ' + AName);
end;

function NativeColor(const AColor: TMediaColorInfo): TMediaNativeColor;

  function Given(const AName: String): Boolean;
  begin
    Result:=(AName <> '') AND NOT SameText(AName, 'unknown') AND NOT SameText(AName, 'unspecified');
  end;

begin
  Result.Matrix:=AVCOL_SPC_SMPTE170M;
  Result.ColorRange:=AVCOL_RANGE_MPEG;
  Result.Primaries:=AVCOL_PRI_UNSPECIFIED;
  Result.Transfer:=AVCOL_TRC_UNSPECIFIED;
  Result.ChromaLocation:=AVCHROMA_LOC_UNSPECIFIED;
  if Given(AColor.Matrix) then
    Result.Matrix:=TAVColorSpace(CheckedName(av_color_space_from_name(PAnsiChar(AnsiString(AColor.Matrix))), AColor.Matrix))
  else
  if AColor.Matrix <> '' then
    Result.Matrix:=AVCOL_SPC_UNSPECIFIED;
  if Given(AColor.RangeName) then
    Result.ColorRange:=TAVColorRange(CheckedName(av_color_range_from_name(PAnsiChar(AnsiString(AColor.RangeName))), AColor.RangeName));
  if Given(AColor.Primaries) then
    Result.Primaries:=TAVColorPrimaries(CheckedName(av_color_primaries_from_name(PAnsiChar(AnsiString(AColor.Primaries))), AColor.Primaries));
  if Given(AColor.Transfer) then
    Result.Transfer:=TAVColorTransferCharacteristic(CheckedName(av_color_transfer_from_name(PAnsiChar(AnsiString(AColor.Transfer))), AColor.Transfer));
  if Given(AColor.ChromaLocation) then
    Result.ChromaLocation:=TAVChromaLocation(CheckedName(av_chroma_location_from_name(PAnsiChar(AnsiString(AColor.ChromaLocation))), AColor.ChromaLocation));
  if Result.Matrix = AVCOL_SPC_RGB then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Video color', 'YUV video needs a YUV matrix');
end;

function PictureColor(AFormat: TMediaPixelFormat; const AColor: TMediaColorInfo): TMediaNativeColor;
begin
  Result:=NativeColor(AColor);
  if (AFormat = mpfGray8) AND (AColor.RangeName = '') then
    Result.ColorRange:=AVCOL_RANGE_JPEG;
end;

procedure TagFrame(AFrame: PAVFrame; const AColor: TMediaNativeColor);
begin
  AFrame.colorspace:=AColor.Matrix;
  AFrame.color_range:=AColor.ColorRange;
  AFrame.color_primaries:=AColor.Primaries;
  AFrame.color_trc:=AColor.Transfer;
  AFrame.chroma_location:=AColor.ChromaLocation;
end;

function PublicColor(AFrame: PAVFrame): TMediaColorInfo;
begin
  Result:=Default(TMediaColorInfo);
  Result.Matrix:=UTF8PtrToString(av_color_space_name(AFrame.colorspace));
  Result.RangeName:=UTF8PtrToString(av_color_range_name(AFrame.color_range));
  Result.Primaries:=UTF8PtrToString(av_color_primaries_name(AFrame.color_primaries));
  Result.Transfer:=UTF8PtrToString(av_color_transfer_name(AFrame.color_trc));
  Result.ChromaLocation:=UTF8PtrToString(av_chroma_location_name(AFrame.chroma_location));
end;

end.
