unit TFFmpeg.Media.Internal.Images;

interface

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  libavutil_pixfmt,
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Images,
  TFFmpeg.Media.Internal.Pixels,
  TFFmpeg.Media.Internal.Native;

function LoadImageFile(const AFilename: String; const ASettings: TMediaImageSettings; const AToken: IMediaCancellationToken): IMediaVideoFrame;
function RenderImage(const AFrame: IMediaVideoFrame; const AStream: TMediaStreamInfo; const ASettings: TMediaImageSettings;
  const AToken: IMediaCancellationToken): IMediaVideoFrame;
function RenderImageControlled(const AFrame: IMediaVideoFrame; const AStream: TMediaStreamInfo;
  const ASettings: TMediaImageSettings; AOperation: TMediaOperation): IMediaVideoFrame;
// Renders for YUV output without a detour through RGB. The result can have another
// layout than AFormat after rotation or blending, or be the given picture itself.
function RenderNative(const AFrame: IMediaVideoFrame; const AStream: TMediaStreamInfo; const ASettings: TMediaImageSettings;
  AFormat: TAVPixelFormat; const AColor: TMediaNativeColor; const AToken: IMediaCancellationToken): IMediaVideoFrame;
// One picture with the even lines of the first and the odd lines of the second.
function WeaveFields(const ATop, ABottom: IMediaVideoFrame): IMediaVideoFrame;
function EncodeImage(const AFrame: IMediaVideoFrame; const ASettings: TMediaImageWriteSettings;
  const AToken: IMediaCancellationToken): TBytes;
procedure SaveImageFile(const AFrame: IMediaVideoFrame; const AFilename: String; const ASettings: TMediaImageWriteSettings;
  const AToken: IMediaCancellationToken);

// Even output dimensions for a stream as displayed. Zero in either argument
// derives it from the other one, or from the source when both are zero.
procedure ResolveOutputSize(const AStream: TMediaStreamInfo; AGeometry: TMediaImageGeometry; var AWidth, AHeight: Integer);
// Whether pictures need neither rotation nor stretching for display.
function IsUpright(const AStream: TMediaStreamInfo): Boolean;
// The size RenderImage gives a picture by default.
procedure DisplayedSize(const AStream: TMediaStreamInfo; out AWidth, AHeight: Integer);

implementation

uses
{$IFDEF FPC}
  Classes,
  Math,
{$ELSE}
  System.Classes,
  System.Math,
{$ENDIF}
  libavcodec,
  libavcodec_codec_id,
  libavcodec_packet,
  libavutil,
  libavutil_error,
  libavutil_frame,
  libavutil_imgutils,
  libavutil_rational,
  TFFmpeg.Encoder,
  TFFmpeg.StillImage,
  TFFmpeg.VideoScaler,
  TFFmpeg.Utils,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Internal.Frames,
  TFFmpeg.Media.Internal.Files;

procedure CheckCode(ACode: Integer; ACategory: TMediaErrorCategory; const AOperation: String);
begin
  if ACode < 0 then
    raise EFFmpegMediaError.Create(ACategory, AOperation, FFmpegErrorText(ACode), ACode);
end;

procedure CheckSDRMatrix(AFrame: PAVFrame);
begin
  if NOT (AFrame.colorspace IN [AVCOL_SPC_RGB, AVCOL_SPC_BT709, AVCOL_SPC_UNSPECIFIED, AVCOL_SPC_FCC,
    AVCOL_SPC_BT470BG, AVCOL_SPC_SMPTE170M, AVCOL_SPC_SMPTE240M, AVCOL_SPC_BT2020_NCL]) then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Render image', 'Unsupported source color matrix');
end;

procedure CheckSDR(AFrame: PAVFrame);
begin
  if AFrame.color_trc IN [AVCOL_TRC_SMPTE2084, AVCOL_TRC_ARIB_STD_B67] then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Render image', 'HDR to SDR requires unsupported tone mapping');
  CheckSDRMatrix(AFrame);
end;

procedure CheckDimensions(AWidth, AHeight: Integer);
begin
  if (AWidth < 1) OR (AHeight < 1) OR (Int64(AWidth) * AHeight > MEDIA_MAX_PIXELS) OR
    (Int64(AWidth) * AHeight * 4 > MEDIA_MAX_BUFFER_BYTES) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Render image', 'Image dimensions exceed the configured pixel/storage limit');
end;

function Dimension(AValue: Double): Integer;
begin
  Result:=0;
  if IsNan(AValue) OR IsInfinite(AValue) OR (AValue < 0) OR (AValue > MEDIA_MAX_PIXELS) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Render image', 'Display dimensions are not representable within the pixel limit');
  Result:=Max(1, Integer(Round(AValue)));
end;

procedure Orientation(const ATransform: TMediaDisplayTransform; out A, B, C, D: Integer);
var
  I: Integer;
  Values: Array[0..8] of Double;
begin
  A:=1;
  B:=0;
  C:=0;
  D:=1;
  if NOT ATransform.Known then
    Exit;
  for I:=0 to 8 do
    Values[I]:=ATransform.Values[I];
  if (Abs(Values[2]) > 0.00001) OR (Abs(Values[5]) > 0.00001) OR (Abs(Values[8] - 1) > 0.00001) then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Render image', 'Perspective display transforms are unsupported');
  if (Abs(Values[0]) > 1.00001) OR (Abs(Values[1]) > 1.00001) OR (Abs(Values[3]) > 1.00001) OR (Abs(Values[4]) > 1.00001) then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Render image', 'Only quarter-turn rotations and mirroring are supported');
  A:=Round(Values[0]);
  B:=Round(Values[1]);
  C:=Round(Values[3]);
  D:=Round(Values[4]);
  if (Abs(Values[0] - A) > 0.00001) OR (Abs(Values[1] - B) > 0.00001) OR (Abs(Values[3] - C) > 0.00001) OR
    (Abs(Values[4] - D) > 0.00001) OR (A * A + C * C <> 1) OR (B * B + D * D <> 1) OR (A * B + C * D <> 0) then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Render image', 'Only orthogonal quarter-turn rotations and mirroring are supported');
end;

procedure DisplaySize(AWidth, AHeight: Integer; const AStream: TMediaStreamInfo; AGeometry: TMediaImageGeometry;
  out ADisplayWidth, ADisplayHeight: Double; out A, B, C, D: Integer);
var
  SwapValue: Double;
begin
  ADisplayWidth:=AWidth;
  ADisplayHeight:=AHeight;
  A:=1;
  B:=0;
  C:=0;
  D:=1;
  if AGeometry = migDisplay then
  begin
    if AStream.PixelAspect.Known then
      ADisplayWidth:=ADisplayWidth * AStream.PixelAspect.Numerator / AStream.PixelAspect.Denominator;
    Orientation(AStream.DisplayTransform, A, B, C, D);
  end;
  if A = 0 then
  begin
    SwapValue:=ADisplayWidth;
    ADisplayWidth:=ADisplayHeight;
    ADisplayHeight:=SwapValue;
  end;
end;

procedure ResolveOutputSize(const AStream: TMediaStreamInfo; AGeometry: TMediaImageGeometry; var AWidth, AHeight: Integer);
var
  DisplayWidth, DisplayHeight: Double;
  A, B, C, D: Integer;
begin
  if (AWidth > 0) AND (AHeight > 0) then
    Exit;
  CheckDimensions(AStream.Width, AStream.Height);
  DisplaySize(AStream.Width, AStream.Height, AStream, AGeometry, DisplayWidth, DisplayHeight, A, B, C, D);
  if AHeight > 0 then
    AWidth:=2 * Dimension(AHeight * DisplayWidth / DisplayHeight / 2)
  else
  if AWidth > 0 then
    AHeight:=2 * Dimension(AWidth * DisplayHeight / DisplayWidth / 2)
  else
  begin
    AWidth:=2 * Dimension(DisplayWidth / 2);
    AHeight:=2 * Dimension(DisplayHeight / 2);
  end;
  CheckDimensions(AWidth, AHeight);
end;

function IsUpright(const AStream: TMediaStreamInfo): Boolean;
var
  DisplayWidth, DisplayHeight: Double;
  A, B, C, D: Integer;
begin
  DisplaySize(AStream.Width, AStream.Height, AStream, migDisplay, DisplayWidth, DisplayHeight, A, B, C, D);
  Result:=(A = 1) AND (D = 1) AND (DisplayWidth = AStream.Width);
end;

procedure DisplayedSize(const AStream: TMediaStreamInfo; out AWidth, AHeight: Integer);
var
  DisplayWidth, DisplayHeight: Double;
  A, B, C, D: Integer;
begin
  CheckDimensions(AStream.Width, AStream.Height);
  DisplaySize(AStream.Width, AStream.Height, AStream, migDisplay, DisplayWidth, DisplayHeight, A, B, C, D);
  AWidth:=Dimension(DisplayWidth);
  AHeight:=Dimension(DisplayHeight);
  CheckDimensions(AWidth, AHeight);
end;

function AllocateImage(AWidth, AHeight: Integer): PAVFrame;
var
  Required, Code: Integer;
begin
  Result:=nil;
  CheckDimensions(AWidth, AHeight);
  Required:=av_image_get_buffer_size(AV_PIX_FMT_BGRA, (AWidth + 31) AND NOT 31, (AHeight + 31) AND NOT 31, 32);
  CheckCode(Required, mecDecode, 'Allocate image');
  if Required > MEDIA_MAX_BUFFER_BYTES - 4096 then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Allocate image', 'Aligned native image storage exceeds 256 MiB');
  Result:=av_frame_alloc;
  if NOT Assigned(Result) then
    raise EFFmpegMediaError.Create(mecDecode, 'Allocate image', 'Cannot allocate image header');
  Result.width:=AWidth;
  Result.height:=AHeight;
  Result.format:=Ord(AV_PIX_FMT_BGRA);
  Code:=av_frame_get_buffer(Result, 32);
  if Code < 0 then
  begin
    av_frame_free(@Result);
    CheckCode(Code, mecDecode, 'Allocate image');
  end;
end;

// The size of the result and of the picture in it, before rounding to chroma.
procedure Arrange(ASource: PAVFrame; const AStream: TMediaStreamInfo; const ASettings: TMediaImageSettings;
  out Width, Height, ContentWidth, ContentHeight, A, B, C, D: Integer);
var
  DisplayWidth, DisplayHeight, ScaleFactor: Double;
begin
  DisplaySize(ASource.width, ASource.height, AStream, ASettings.Geometry, DisplayWidth, DisplayHeight, A, B, C, D);
  Width:=ASettings.Width;
  Height:=ASettings.Height;
  if (Width = 0) AND (Height = 0) then
  begin
    Width:=Dimension(DisplayWidth);
    Height:=Dimension(DisplayHeight);
  end else
  if Width = 0 then
    Width:=Dimension(Height * DisplayWidth / DisplayHeight)
  else
  if Height = 0 then
    Height:=Dimension(Width * DisplayHeight / DisplayWidth);
  CheckDimensions(Width, Height);
  ContentWidth:=Width;
  ContentHeight:=Height;
  if ASettings.Fit <> mfStretch then
  begin
    ScaleFactor:=Min(Width / DisplayWidth, Height / DisplayHeight);
    if ASettings.Fit = mfFill then
      ScaleFactor:=Max(Width / DisplayWidth, Height / DisplayHeight);
    ContentWidth:=Dimension(DisplayWidth * ScaleFactor);
    ContentHeight:=Dimension(DisplayHeight * ScaleFactor);
    if ASettings.Fit = mfFit then
    begin
      ContentWidth:=Min(Width, ContentWidth);
      ContentHeight:=Min(Height, ContentHeight);
    end else
    begin
      ContentWidth:=Max(Width, ContentWidth);
      ContentHeight:=Max(Height, ContentHeight);
    end;
  end;
  CheckDimensions(ContentWidth, ContentHeight);
end;

function RenderImageControlled(const AFrame: IMediaVideoFrame; const AStream: TMediaStreamInfo;
  const ASettings: TMediaImageSettings; AOperation: TMediaOperation): IMediaVideoFrame;
var
  Source, Scaled, Destination: PAVFrame;
  Backing: TBytes;
  Width, Height, ContentWidth, ContentHeight, ScaleWidth, ScaleHeight: Integer;
  A, B, C, D, MinX, MinY, OffsetX, OffsetY: Integer;
  X, Y, U, V, SourceX, SourceY, Channel, Alpha: Integer;
  Pixel, Target: PByte;
  Background: Array[0..2] of Byte;
begin
  Result:=nil;
  ASettings.Validate;
  AOperation.Check('Render image');
  Source:=ReferenceVideo(AFrame, Backing);
  Scaled:=nil;
  Destination:=nil;
  try
    CheckSDR(Source);
    if SameText(AStream.Color.Transfer, 'smpte2084') OR SameText(AStream.Color.Transfer, 'arib-std-b67') then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Render image', 'HDR to SDR requires unsupported tone mapping');
    Arrange(Source, AStream, ASettings, Width, Height, ContentWidth, ContentHeight, A, B, C, D);
    ScaleWidth:=ContentWidth;
    ScaleHeight:=ContentHeight;
    if A = 0 then
    begin
      ScaleWidth:=ContentHeight;
      ScaleHeight:=ContentWidth;
    end;
    CheckCode(TFFmpegVideoScaler.Scale(Source, ScaleWidth, ScaleHeight, AV_PIX_FMT_BGRA, Scaled), mecDecode, 'Resize image');
    AOperation.Check('Render image');
    Destination:=AllocateImage(Width, Height);
    OffsetX:=(Width - ContentWidth) DIV 2;
    OffsetY:=(Height - ContentHeight) DIV 2;
    MinX:=Min(0, A * (ScaleWidth - 1)) + Min(0, C * (ScaleHeight - 1));
    MinY:=Min(0, B * (ScaleWidth - 1)) + Min(0, D * (ScaleHeight - 1));
    Background[0]:=ASettings.BackgroundRGB AND $FF;
    Background[1]:=(ASettings.BackgroundRGB SHR 8) AND $FF;
    Background[2]:=(ASettings.BackgroundRGB SHR 16) AND $FF;
    for Y:=0 to Height - 1 do
    begin
      AOperation.Check('Render image');
      Target:=PByte(NativeUInt(Destination.data[0]) + NativeUInt(Y) * NativeUInt(Destination.linesize[0]));
      for X:=0 to Width - 1 do
      begin
        U:=X - OffsetX;
        V:=Y - OffsetY;
        if (U < 0) OR (V < 0) OR (U >= ContentWidth) OR (V >= ContentHeight) then
        begin
          for Channel:=0 to 2 do
            Target[Channel]:=Background[Channel];
          Target[3]:=255;
        end else
        begin
          SourceX:=A * (U + MinX) + B * (V + MinY);
          SourceY:=C * (U + MinX) + D * (V + MinY);
          Pixel:=PByte(NativeUInt(Scaled.data[0]) + NativeUInt(SourceY) * NativeUInt(Scaled.linesize[0]) + NativeUInt(SourceX) * 4);
          Alpha:=Pixel[3];
          if ASettings.AlphaMode = mamPreserve then
            Move(Pixel^, Target^, 4)
          else
          begin
            for Channel:=0 to 2 do
              Target[Channel]:=(Integer(Pixel[Channel]) * Alpha + Integer(Background[Channel]) * (255 - Alpha) + 127) DIV 255;
            Target[3]:=255;
          end;
        end;
        Inc(Target, 4);
      end;
    end;
    Destination.colorspace:=AVCOL_SPC_RGB;
    Destination.color_range:=AVCOL_RANGE_JPEG;
    Destination.color_primaries:=Source.color_primaries;
    Destination.color_trc:=Source.color_trc;
    Destination.sample_aspect_ratio.num:=1;
    Destination.sample_aspect_ratio.den:=1;
    // Display transforms are already applied. Do not copy their native side data.
    Result:=TakeVideoFrame(Destination, AFrame.Timestamp, AFrame.Duration, AFrame.StreamIndex, AFrame.FormatChanged);
  finally
    av_frame_free(@Destination);
    av_frame_free(@Scaled);
    av_frame_free(@Source);
  end;
end;

procedure CopyRotated(ASource: PByte; ASourceStride: NativeInt; ATarget: PByte; ATargetStride: NativeInt; ABytes, AWidth, AHeight,
  A, B, C, D, ASourceWidth, ASourceHeight: Integer);
var
  Source, Target: PByte;
  Step, Line, Start: NativeInt;
  X, Y: Integer;
begin
  Step:=A * ABytes + C * ASourceStride;
  Line:=B * ABytes + D * ASourceStride;
  Start:=NativeInt(Min(0, A * (ASourceWidth - 1)) + Min(0, C * (ASourceHeight - 1))) * Step +
    NativeInt(Min(0, B * (ASourceWidth - 1)) + Min(0, D * (ASourceHeight - 1))) * Line;
  for Y:=0 to AHeight - 1 do
  begin
    Source:=ASource;
    Inc(Source, Start + Y * Line);
    Target:=ATarget;
    Inc(Target, Y * ATargetStride);
    if Step = ABytes then
      Move(Source^, Target^, AWidth * ABytes)
    else
    if ABytes = 1 then
      for X:=0 to AWidth - 1 do
      begin
        Target^:=Source^;
        Inc(Source, Step);
        Inc(Target);
      end
    else
      for X:=0 to AWidth - 1 do
      begin
        PWord(Target)^:=PWord(Source)^;
        Inc(Source, Step);
        Inc(Target, 2);
      end;
  end;
end;

procedure FillPlane(ATarget: PByte; AStride: NativeInt; ABytes, AWidth, AHeight, AValue: Integer);
var
  Target: PByte;
  X, Y: Integer;
begin
  for Y:=0 to AHeight - 1 do
  begin
    Target:=ATarget;
    Inc(Target, Y * AStride);
    if ABytes = 1 then
      FillChar(Target^, AWidth, AValue)
    else
      for X:=0 to AWidth - 1 do
      begin
        PWord(Target)^:=AValue;
        Inc(Target, 2);
      end;
  end;
end;

procedure BackgroundLevels(ARGB: Cardinal; const AColor: TMediaNativeColor; ADepth: Integer; out ALevels: Array of Integer);
var
  Red, Green, Blue, KR, KB, Luma, Scale: Double;
begin
  KR:=0.299;
  KB:=0.114;
  case AColor.Matrix of
    AVCOL_SPC_BT709:
    begin
      KR:=0.2126;
      KB:=0.0722;
    end;

    AVCOL_SPC_FCC:
    begin
      KR:=0.30;
      KB:=0.11;
    end;

    AVCOL_SPC_SMPTE240M:
    begin
      KR:=0.212;
      KB:=0.087;
    end;

    AVCOL_SPC_BT2020_NCL:
    begin
      KR:=0.2627;
      KB:=0.0593;
    end;
  end;
  Red:=((ARGB SHR 16) AND $FF) / 255;
  Green:=((ARGB SHR 8) AND $FF) / 255;
  Blue:=(ARGB AND $FF) / 255;
  Luma:=KR * Red + (1 - KR - KB) * Green + KB * Blue;
  Scale:=1 SHL (ADepth - 8);
  if AColor.ColorRange = AVCOL_RANGE_JPEG then
  begin
    ALevels[0]:=Round(Luma * ((1 SHL ADepth) - 1));
    ALevels[1]:=Round(128 * Scale + (Blue - Luma) / (2 * (1 - KB)) * ((1 SHL ADepth) - 1));
    ALevels[2]:=Round(128 * Scale + (Red - Luma) / (2 * (1 - KR)) * ((1 SHL ADepth) - 1));
    ALevels[1]:=Min(ALevels[1], (1 SHL ADepth) - 1);
    ALevels[2]:=Min(ALevels[2], (1 SHL ADepth) - 1);
  end else
  begin
    ALevels[0]:=Round((16 + 219 * Luma) * Scale);
    ALevels[1]:=Round((128 + 224 * (Blue - Luma) / (2 * (1 - KB))) * Scale);
    ALevels[2]:=Round((128 + 224 * (Red - Luma) / (2 * (1 - KR))) * Scale);
  end;
end;

// Rounds a picture size and its border to whole chroma samples.
procedure AlignContent(ASize, AShift: Integer; var AContent: Integer; out AOffset: Integer);
var
  Mask: Integer;
begin
  AOffset:=0;
  if AContent = ASize then
    Exit;
  Mask:=(1 SHL AShift) - 1;
  if AContent > ASize then
    AContent:=(AContent + Mask) AND NOT Mask
  else
    AContent:=Max(Mask + 1, AContent AND NOT Mask);
  if AContent = ASize then
    Exit;
  AOffset:=(ASize - AContent) DIV 2;
  if AOffset < 0 then
    AOffset:=-((-AOffset + Mask) AND NOT Mask)
  else
    AOffset:=AOffset AND NOT Mask;
end;

function WeaveFields(const ATop, ABottom: IMediaVideoFrame): IMediaVideoFrame;
var
  Top, Bottom, Woven, Source: PAVFrame;
  TopBytes, BottomBytes: TBytes;
  Plane, Line, Lines, LineBytes, ShiftX, ShiftY: Integer;
  Input, Output: PByte;
begin
  if ATop = ABottom then
    Exit(ATop);
  Top:=nil;
  Bottom:=nil;
  Woven:=nil;
  try
    Top:=ReferenceVideo(ATop, TopBytes);
    Bottom:=ReferenceVideo(ABottom, BottomBytes);
    if (Top.width <> Bottom.width) OR (Top.height <> Bottom.height) OR (Top.format <> Bottom.format) then
      raise EFFmpegMediaError.Create(mecDecode, 'Interlace', 'Both fields need the same size and format');
    Woven:=av_frame_alloc;
    if NOT Assigned(Woven) then
      raise EFFmpegMediaError.Create(mecDecode, 'Interlace', 'Cannot allocate picture');
    Woven.width:=Top.width;
    Woven.height:=Top.height;
    Woven.format:=Top.format;
    CheckCode(av_frame_get_buffer(Woven, 0), mecDecode, 'Interlace');
    CheckCode(av_frame_copy_props(Woven, Top), mecDecode, 'Interlace');
    ChromaShifts(TAVPixelFormat(Top.format), ShiftX, ShiftY);
    for Plane:=0 to 3 do
    begin
      if NOT Assigned(Woven.data[Plane]) then
        Break;
      LineBytes:=av_image_get_linesize(TAVPixelFormat(Top.format), Top.width, Plane);
      CheckCode(LineBytes, mecDecode, 'Interlace');
      Lines:=Top.height;
      if Plane IN [1, 2] then
        Lines:=(Lines + (1 SHL ShiftY) - 1) SHR ShiftY;
      for Line:=0 to Lines - 1 do
      begin
        Source:=Top;
        if Odd(Line) then
          Source:=Bottom;
        Input:=Source.data[Plane];
        Inc(Input, NativeInt(Line) * Source.linesize[Plane]);
        Output:=Woven.data[Plane];
        Inc(Output, NativeInt(Line) * Woven.linesize[Plane]);
        Move(Input^, Output^, LineBytes);
      end;
    end;
    Result:=TakeVideoFrame(Woven, ATop.Timestamp, ATop.Duration, ATop.StreamIndex, False);
  finally
    av_frame_free(@Woven);
    av_frame_free(@Bottom);
    av_frame_free(@Top);
  end;
end;

function RenderNative(const AFrame: IMediaVideoFrame; const AStream: TMediaStreamInfo; const ASettings: TMediaImageSettings;
  AFormat: TAVPixelFormat; const AColor: TMediaNativeColor; const AToken: IMediaCancellationToken): IMediaVideoFrame;
var
  Operation: TMediaOperation;
  Source, Scaled, Destination: PAVFrame;
  Backing: TBytes;
  Color: TMediaNativeColor;
  Format: TAVPixelFormat;
  Levels: Array[0..2] of Integer;
  Width, Height, ContentWidth, ContentHeight, ScaleWidth, ScaleHeight, OffsetX, OffsetY: Integer;
  A, B, C, D, Plane, Bytes, ShiftX, ShiftY, Left, Top, SkipX, SkipY, PlaneWidth, PlaneHeight, Code: Integer;
  SourceWidth, SourceHeight: Integer;
  Placed: Boolean;
  Pixel, Target: PByte;

  function Shifted(AValue, AShift: Integer): Integer;
  begin
    Result:=(AValue + (1 SHL AShift) - 1) SHR AShift;
  end;

begin
  Result:=nil;
  ASettings.Validate;
  Scaled:=nil;
  Destination:=nil;
  Source:=nil;
  Operation:=TMediaOperation.Create(AToken, ASettings.TimeoutMilliseconds);
  try
    Operation.Check('Render image');
    Source:=ReferenceVideo(AFrame, Backing);
    if HasTransparency(TAVPixelFormat(Source.format)) then
      // Transparent parts must be blended with the background.
      Exit(RenderImageControlled(AFrame, AStream, ASettings, Operation));
    if IsHDR(Source.color_trc) AND ((PixelDepth(AFormat) < 10) OR (AColor.Transfer <> Source.color_trc)) then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Render image',
        'HDR to SDR requires unsupported tone mapping; 10 bit output with the source''s color keeps HDR');
    Color:=AColor;
    if Color.Matrix = AVCOL_SPC_UNSPECIFIED then
      Color.Matrix:=Source.colorspace;
    if Color.Matrix = AVCOL_SPC_RGB then
      Color.Matrix:=AVCOL_SPC_SMPTE170M;
    if (Color.Matrix <> Source.colorspace) then
      CheckSDRMatrix(Source);
    Arrange(Source, AStream, ASettings, Width, Height, ContentWidth, ContentHeight, A, B, C, D);
    Placed:=(A <> 1) OR (D <> 1) OR (ContentWidth <> Width) OR (ContentHeight <> Height);
    Format:=AFormat;
    if Placed then
      Format:=PlanarFormat(AFormat, A = 0);
    ChromaShifts(Format, ShiftX, ShiftY);
    AlignContent(Width, ShiftX, ContentWidth, OffsetX);
    AlignContent(Height, ShiftY, ContentHeight, OffsetY);
    ScaleWidth:=ContentWidth;
    ScaleHeight:=ContentHeight;
    if A = 0 then
    begin
      ScaleWidth:=ContentHeight;
      ScaleHeight:=ContentWidth;
    end;
    if (Source.format = Ord(Format)) AND (Source.width = ScaleWidth) AND (Source.height = ScaleHeight) AND (Source.colorspace = Color.Matrix) AND
      ((Source.color_range = AVCOL_RANGE_JPEG) = (Color.ColorRange = AVCOL_RANGE_JPEG)) then
    begin
      if NOT Placed then
        Exit(AFrame);
      Scaled:=av_frame_clone(Source);
      if NOT Assigned(Scaled) then
        raise EFFmpegMediaError.Create(mecDecode, 'Render image', 'Cannot retain picture');
    end else
      CheckCode(TFFmpegVideoScaler.ScaleToYUV(Source, ScaleWidth, ScaleHeight, Format, Color.Matrix, Color.ColorRange, Scaled), mecDecode, 'Resize image');
    Operation.Check('Render image');
    if NOT Placed then
      Exit(TakeVideoFrame(Scaled, AFrame.Timestamp, AFrame.Duration, AFrame.StreamIndex, AFrame.FormatChanged));
    CheckDimensions(Width, Height);
    Destination:=av_frame_alloc;
    if NOT Assigned(Destination) then
      raise EFFmpegMediaError.Create(mecDecode, 'Render image', 'Cannot allocate picture');
    Destination.width:=Width;
    Destination.height:=Height;
    Destination.format:=Ord(Format);
    Code:=av_frame_get_buffer(Destination, 0);
    CheckCode(Code, mecDecode, 'Allocate image');
    Destination.colorspace:=Color.Matrix;
    Destination.color_range:=Color.ColorRange;
    Destination.color_primaries:=Source.color_primaries;
    Destination.color_trc:=Source.color_trc;
    Destination.sample_aspect_ratio.num:=1;
    Destination.sample_aspect_ratio.den:=1;
    Bytes:=1 + Ord(PixelDepth(Format) > 8);
    BackgroundLevels(ASettings.BackgroundRGB, Color, PixelDepth(Format), Levels);
    for Plane:=0 to 2 do
    begin
      if Plane = 0 then
      begin
        ShiftX:=0;
        ShiftY:=0;
      end else
        ChromaShifts(Format, ShiftX, ShiftY);
      if (ContentWidth < Width) OR (ContentHeight < Height) then
        FillPlane(Destination.data[Plane], Destination.linesize[Plane], Bytes, Shifted(Width, ShiftX), Shifted(Height, ShiftY), Levels[Plane]);
      Left:=Max(0, OffsetX) SHR ShiftX;
      Top:=Max(0, OffsetY) SHR ShiftY;
      SkipX:=Max(0, -OffsetX) SHR ShiftX;
      SkipY:=Max(0, -OffsetY) SHR ShiftY;
      PlaneWidth:=Min(Shifted(Width, ShiftX) - Left, Shifted(ContentWidth, ShiftX) - SkipX);
      PlaneHeight:=Min(Shifted(Height, ShiftY) - Top, Shifted(ContentHeight, ShiftY) - SkipY);
      // Rotated formats have equal shifts, so either order fits.
      SourceWidth:=Shifted(ScaleWidth, ShiftX);
      SourceHeight:=Shifted(ScaleHeight, ShiftY);
      Pixel:=Scaled.data[Plane];
      Inc(Pixel, SkipX * (A * Bytes + C * NativeInt(Scaled.linesize[Plane])) + SkipY * (B * Bytes + D * NativeInt(Scaled.linesize[Plane])));
      Target:=Destination.data[Plane];
      Inc(Target, Top * NativeInt(Destination.linesize[Plane]) + Left * Bytes);
      CopyRotated(Pixel, Scaled.linesize[Plane], Target, Destination.linesize[Plane], Bytes, PlaneWidth, PlaneHeight, A, B, C, D,
        SourceWidth, SourceHeight);
      Operation.Check('Render image');
    end;
    Result:=TakeVideoFrame(Destination, AFrame.Timestamp, AFrame.Duration, AFrame.StreamIndex, AFrame.FormatChanged);
  finally
    av_frame_free(@Destination);
    av_frame_free(@Scaled);
    av_frame_free(@Source);
    Operation.Free;
  end;
end;

function RenderImage(const AFrame: IMediaVideoFrame; const AStream: TMediaStreamInfo; const ASettings: TMediaImageSettings;
  const AToken: IMediaCancellationToken): IMediaVideoFrame;
var
  Operation: TMediaOperation;
begin
  Result:=nil;
  Operation:=TMediaOperation.Create(AToken, ASettings.TimeoutMilliseconds);
  try
    Result:=RenderImageControlled(AFrame, AStream, ASettings, Operation);
  finally
    Operation.Free;
  end;
end;

function LoadImageFile(const AFilename: String; const ASettings: TMediaImageSettings; const AToken: IMediaCancellationToken): IMediaVideoFrame;
var
  Operation: TMediaOperation;
  Source, Converted: PAVFrame;
  Frame: IMediaVideoFrame;
  Stream: TMediaStreamInfo;
  Code: Integer;
begin
  Result:=nil;
  ASettings.Validate;
  if (AFilename = '') OR (Pos(#0, AFilename) > 0) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Load image', 'A literal local filename without NUL is required');
  Operation:=TMediaOperation.Create(AToken, ASettings.TimeoutMilliseconds);
  Source:=nil;
  Converted:=nil;
  try
    Operation.Check('Load image');
    Code:=TFFmpegStillImage.DecodeFile(AFilename, Operation.Interrupt, Source);
    Operation.Check('Load image');
    if Code = AVERROR_DECODER_NOT_FOUND then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Load image', 'Required image decoder is unavailable', Code);
    if (Code = AVERROR_ENOENT) OR (Code = AVERROR_EIO) then
      CheckCode(Code, mecInputOutput, 'Load image');
    CheckCode(Code, mecDecode, 'Load image');
    CheckSDR(Source);
    Stream:=Default(TMediaStreamInfo);
    if (Source.sample_aspect_ratio.num > 0) AND (Source.sample_aspect_ratio.den > 0) then
      Stream.PixelAspect:=TMediaRate.Create(Source.sample_aspect_ratio.num, Source.sample_aspect_ratio.den);
    Stream.DisplayTransform:=FrameDisplayMatrix(Source);
    CheckCode(TFFmpegVideoScaler.Scale(Source, Source.width, Source.height, AV_PIX_FMT_BGRA, Converted), mecDecode, 'Decode image pixels');
    Frame:=TakeVideoFrame(Converted, TMediaTime.Unknown, TMediaTime.Unknown, -1, False);
    Result:=RenderImageControlled(Frame, Stream, ASettings, Operation);
    Operation.Check('Load image');
  finally
    av_frame_free(@Converted);
    av_frame_free(@Source);
    Operation.Free;
  end;
end;

function ResolveFormat(AFormat: TMediaImageFormat; const AFilename: String): TMediaImageFormat;
var
  Extension: String;
begin
  Result:=AFormat;
  if AFormat <> mifAutomatic then
    Exit;
  Extension:=LowerCase(ExtractFileExt(AFilename));
  if Extension = '.bmp' then
    Result:=mifBMP
  else
  if Extension = '.png' then
    Result:=mifPNG
  else
  if (Extension = '.jpg') OR (Extension = '.jpeg') then
    Result:=mifJPEG
  else
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Save image', 'Choose BMP/PNG/JPEG explicitly or use a recognized image extension');
end;

function EncodeControlled(const AFrame: IMediaVideoFrame; const ASettings: TMediaImageWriteSettings; AOperation: TMediaOperation): TBytes;
var
  Encoder: TFFmpegEncoder;
  Source, Converted: PAVFrame;
  Packet: PAVPacket;
  Backing: TBytes;
  Encoded: TBytes;
  CodecID: TAVCodecID;
  PixelFormat: TAVPixelFormat;
  Code, X, Y, LengthBefore: Integer;
  AlphaNeeded: Boolean;
  Row: PByte;
  RenderSettings: TMediaImageSettings;
  OpaqueFrame: IMediaVideoFrame;

  function Receive: Integer;
  var
    NextLength: Int64;
  begin
    Result:=AVERROR_EAGAIN;
    while True do
    begin
      AOperation.Check('Encode image');
      Result:=Encoder.ReceivePacket(Packet);
      if (Result = AVERROR_EAGAIN) OR (Result = AVERROR_EOF) then
        Exit;
      CheckCode(Result, mecEncode, 'Receive image packet');
      try
        NextLength:=Int64(Length(Encoded)) + Packet.size;
        if (Packet.size < 0) OR (NextLength > MEDIA_MAX_BUFFER_BYTES) then
          raise EFFmpegMediaError.Create(mecEncode, 'Encode image', 'Encoded image storage limit exceeded');
        LengthBefore:=Length(Encoded);
        SetLength(Encoded, Integer(NextLength));
        if Packet.size > 0 then
          Move(Packet.data^, Encoded[LengthBefore], Packet.size);
      finally
        av_packet_unref(Packet);
      end;
    end;
  end;

begin
  Result:=nil;
  ASettings.Validate;
  CodecID:=AV_CODEC_ID_NONE;
  PixelFormat:=AV_PIX_FMT_NONE;
  case ASettings.ImageFormat of
    mifBMP:
    begin
      CodecID:=AV_CODEC_ID_BMP;
      PixelFormat:=AV_PIX_FMT_BGR24;
    end;

    mifPNG:
    begin
      CodecID:=AV_CODEC_ID_PNG;
      PixelFormat:=AV_PIX_FMT_RGBA;
    end;

    mifJPEG:
    begin
      CodecID:=AV_CODEC_ID_MJPEG;
      PixelFormat:=AV_PIX_FMT_YUVJ420P;
    end;

    else raise EFFmpegMediaError.Create(mecInvalidSettings, 'Encode image', 'Encoding requires an explicit BMP/PNG/JPEG format');
  end;
  AOperation.Check('Encode image');
  Encoder:=TFFmpegEncoder.Create;
  Source:=nil;
  Converted:=nil;
  Packet:=nil;
  try
    Code:=Encoder.Allocate(CodecID);
    if Code = AVERROR_ENCODER_NOT_FOUND then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Encode image', 'Required image encoder is unavailable', Code);
    CheckCode(Code, mecEncode, 'Allocate image encoder');
    Source:=ReferenceVideo(AFrame, Backing);
    CheckSDR(Source);
    AlphaNeeded:=False;
    if (ASettings.ImageFormat <> mifPNG) AND (Source.format = Ord(AV_PIX_FMT_BGRA)) then
      for Y:=0 to Source.height - 1 do
      begin
        AOperation.Check('Encode image');
        Row:=PByte(NativeUInt(Source.data[0]) + NativeUInt(Y) * NativeUInt(Source.linesize[0]));
        for X:=0 to Source.width - 1 do
          if Row[X * 4 + 3] <> 255 then
            AlphaNeeded:=True;
      end;
    if (ASettings.ImageFormat <> mifPNG) AND (Source.format <> Ord(AV_PIX_FMT_BGRA)) then
      AlphaNeeded:=HasTransparency(TAVPixelFormat(Source.format));
    if AlphaNeeded then
    begin
      RenderSettings:=TMediaImageSettings.Default;
      RenderSettings.Geometry:=migCoded;
      RenderSettings.BackgroundRGB:=ASettings.BackgroundRGB;
      OpaqueFrame:=RenderImageControlled(AFrame, Default(TMediaStreamInfo), RenderSettings, AOperation);
      av_frame_free(@Source);
      Source:=ReferenceVideo(OpaqueFrame, Backing);
    end;
    if (ASettings.ImageFormat = mifJPEG) AND IsYUVFormat(TAVPixelFormat(Source.format)) then
      Code:=TFFmpegVideoScaler.ScaleToYUV(Source, Source.width, Source.height, PixelFormat, AVCOL_SPC_BT470BG, AVCOL_RANGE_JPEG, Converted)
    else
      Code:=TFFmpegVideoScaler.Scale(Source, Source.width, Source.height, PixelFormat, Converted);
    CheckCode(Code, mecEncode, 'Prepare image pixels');
    Encoder.CodecContext.width:=Converted.width;
    Encoder.CodecContext.height:=Converted.height;
    Encoder.CodecContext.pix_fmt:=PixelFormat;
    Encoder.CodecContext.time_base.num:=1;
    Encoder.CodecContext.time_base.den:=25;
    Encoder.CodecContext.color_range:=AVCOL_RANGE_JPEG;
    Encoder.CodecContext.colorspace:=AVCOL_SPC_RGB;
    if ASettings.ImageFormat = mifJPEG then
    begin
      Encoder.CodecContext.colorspace:=AVCOL_SPC_BT470BG;
      Encoder.CodecContext.flags:=Encoder.CodecContext.flags OR AV_CODEC_FLAG_QSCALE;
      Encoder.CodecContext.global_quality:=(2 + (100 - ASettings.Quality) * 29 DIV 99) * FF_QP2LAMBDA;
      Converted.quality:=Encoder.CodecContext.global_quality;
    end;
    Encoder.CodecContext.color_primaries:=Source.color_primaries;
    Encoder.CodecContext.color_trc:=Source.color_trc;
    Converted.pts:=0;
    Converted.duration:=1;
    CheckCode(Encoder.Open, mecEncode, 'Open image encoder');
    Packet:=av_packet_alloc;
    if NOT Assigned(Packet) then
      raise EFFmpegMediaError.Create(mecEncode, 'Encode image', 'Cannot allocate an encoded packet');
    repeat
      Code:=Encoder.SendFrame(Converted);
      if Code = AVERROR_EAGAIN then
        if Receive = AVERROR_EAGAIN then
          raise EFFmpegMediaError.Create(mecEncode, 'Encode image', 'Encoder send/receive made no progress');
    until Code <> AVERROR_EAGAIN;
    CheckCode(Code, mecEncode, 'Send image frame');
    if Receive <> AVERROR_EOF then
    begin
      repeat
        Code:=Encoder.SendFrame(nil);
        if Code = AVERROR_EAGAIN then
          if Receive = AVERROR_EAGAIN then
            raise EFFmpegMediaError.Create(mecEncode, 'Drain image encoder', 'Encoder send/receive made no progress');
      until Code <> AVERROR_EAGAIN;
      CheckCode(Code, mecEncode, 'Drain image encoder');
      if Receive <> AVERROR_EOF then
        raise EFFmpegMediaError.Create(mecEncode, 'Drain image encoder', 'Encoder failed to complete image drain');
    end;
    if Length(Encoded) = 0 then
      raise EFFmpegMediaError.Create(mecEncode, 'Encode image', 'Encoder produced no image data');
    AOperation.Check('Encode image');
    Result:=Encoded;
  finally
    av_packet_free(@Packet);
    av_frame_free(@Converted);
    av_frame_free(@Source);
    Encoder.Free;
  end;
end;

function EncodeImage(const AFrame: IMediaVideoFrame; const ASettings: TMediaImageWriteSettings;
  const AToken: IMediaCancellationToken): TBytes;
var
  Operation: TMediaOperation;
begin
  Result:=nil;
  Operation:=TMediaOperation.Create(AToken, ASettings.TimeoutMilliseconds);
  try
    Result:=EncodeControlled(AFrame, ASettings, Operation);
  finally
    Operation.Free;
  end;
end;

procedure SaveImageFile(const AFrame: IMediaVideoFrame; const AFilename: String; const ASettings: TMediaImageWriteSettings;
  const AToken: IMediaCancellationToken);
var
  Operation: TMediaOperation;
  Output: TMediaLocalOutput;
  Settings: TMediaImageWriteSettings;
  Bytes: TBytes;
  Stream: TFileStream;
  Position, Count: Integer;
begin
  ASettings.Validate;
  Settings:=ASettings;
  Settings.ImageFormat:=ResolveFormat(Settings.ImageFormat, AFilename);
  Operation:=TMediaOperation.Create(AToken, Settings.TimeoutMilliseconds);
  try
    Operation.Check('Save image');
    Output:=TMediaLocalOutput.Create(AFilename, Settings.Overwrite);
    try
      Bytes:=EncodeControlled(AFrame, Settings, Operation);
      try
        Stream:=TFileStream.Create(Output.Temporary, fmOpenWrite OR fmShareExclusive);
        try
          Position:=0;
          while Position < Length(Bytes) do
          begin
            Operation.Check('Save image');
            Count:=Min(65536, Length(Bytes) - Position);
            Stream.WriteBuffer(Bytes[Position], Count);
            Inc(Position, Count);
          end;
        finally
          Stream.Free;
        end;
      except
        on E: EFFmpegMediaError do
          raise;
        on E: Exception do
          raise EFFmpegMediaError.Create(mecInputOutput, 'Save image', E.Message);
      end;
      Operation.Check('Save image');
      Output.Publish;
    finally
      Output.Free;
    end;
  finally
    Operation.Free;
  end;
end;

end.
