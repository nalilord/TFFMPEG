unit TFFmpeg.Media.Internal.Frames;

interface

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  libavutil_frame,
  libavutil_pixfmt,
  TFFmpeg.Media.Internal.Pixels,
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Frames;

function CreateVideoCopy(const ABytes: TBytes; AWidth, AHeight, AStride: Integer; APixelFormat: TMediaPixelFormat;
  const ATimestamp: TMediaTime; AStreamIndex: Integer; AFormatChanged: Boolean): IMediaVideoFrame;
function CreateAudioCopy(const ABytes: TBytes; ASampleCount, ASampleRate: Integer; ASampleFormat: TMediaSampleFormat;
  const AChannelLayout: TMediaChannelLayout; const ATimestamp: TMediaTime; AStreamIndex: Integer;
  AFormatChanged: Boolean): IMediaAudioBuffer;
// Transfers an already converted, independently owned native frame on success.
function TakeVideoFrame(var AFrame: PAVFrame; const ATimestamp, ADuration: TMediaTime; AStreamIndex: Integer;
  AFormatChanged: Boolean): IMediaVideoFrame;
// The same with exact times, of which Timestamp and Duration are the rounded values.
function TakePicture(var AFrame: PAVFrame; const ATicks: TMediaOptionalInt64; ADurationTicks: Int64; const ATimeBase: TMediaRate;
  AStreamIndex: Integer; AFormatChanged: Boolean): IMediaPicture;
function OpenPicture(const AFrame: IMediaVideoFrame): IMediaPicture;
function LayOutPlanes(APixelFormat: TMediaPixelFormat; AWidth, AHeight: Integer; AData: Pointer; ARowAlignment: Integer): TMediaPicturePlanes;
// Count, rows and bytes per row, without addresses and strides.
function DescribePlanes(AFormat: TAVPixelFormat; AWidth, AHeight: Integer): TMediaPicturePlanes;
function CreateColorCopy(const ABytes: TBytes; AWidth, AHeight, AStride: Integer; APixelFormat: TMediaPixelFormat;
  const AColor: TMediaNativeColor; const ATimestamp: TMediaTime; AStreamIndex: Integer; AFormatChanged: Boolean): IMediaVideoFrame;
// Caller owns the returned native header/reference. If backing bytes are returned,
// retain them until after freeing the frame; its data borrows those copied bytes.
function ReferenceVideo(const AFrame: IMediaVideoFrame; out ABackingBytes: TBytes): PAVFrame;
// The same picture with other times.
function RetimeVideo(const AFrame: IMediaVideoFrame; const ATime, ADuration: TMediaTime; AStreamIndex: Integer): IMediaVideoFrame;
// The same sample at another time.
function ShiftSample(const ASample: IMediaSample; const ATime: TMediaTime): IMediaSample;

implementation

uses
  libavutil_imgutils,
  libavutil_pixdesc,
  TFFmpeg.Utils,
  TFFmpeg.Media.Errors;

type
  IMediaNativeVideo = interface
    ['{036DE766-2E62-44D7-A669-C4DA47FE3DBA}']
    function BorrowNativeFrame: PAVFrame;
  end;

  TMediaNativeVideo = class(TInterfacedObject, IMediaSample, IMediaVideoFrame, IMediaPicture, IMediaNativeVideo)
  private
    FFrame: PAVFrame;
    FTimestamp: TMediaTime;
    FDuration: TMediaTime;
    FStreamIndex: Integer;
    FFormatChanged: Boolean;
    FStride: Integer;
    FSize: Integer;
    FPixelFormat: TMediaPixelFormat;
    FTicks: TMediaOptionalInt64;
    FDurationTicks: Int64;
    FTimeBase: TMediaRate;
  public
    constructor Create(var AFrame: PAVFrame; const ATimestamp, ADuration: TMediaTime; AStreamIndex: Integer; AFormatChanged: Boolean);
    destructor Destroy; override;
    function GetKind: TMediaKind;
    function GetStreamIndex: Integer;
    function GetTimestamp: TMediaTime;
    function GetDuration: TMediaTime;
    function GetFormatChanged: Boolean;
    function CopyBytes: TBytes;
    function GetWidth: Integer;
    function GetHeight: Integer;
    function GetStride: Integer;
    function GetPixelFormat: TMediaPixelFormat;
    function GetPlanes: TMediaPicturePlanes;
    function GetFormatName: String;
    function GetColor: TMediaColorInfo;
    function GetPixelAspect: TMediaRate;
    function GetScan: TMediaScan;
    function GetKeyframe: Boolean;
    function GetDamaged: Boolean;
    function GetTimeBase: TMediaRate;
    function GetPresentationTicks: TMediaOptionalInt64;
    function GetDurationTicks: Int64;
    function BorrowNativeFrame: PAVFrame;
  end;

  TMediaOwnedSample = class(TInterfacedObject, IMediaSample)
  protected
    FBytes: TBytes;
    FKind: TMediaKind;
    FStreamIndex: Integer;
    FTimestamp: TMediaTime;
    FDuration: TMediaTime;
    FFormatChanged: Boolean;
  public
    constructor Create(const ABytes: TBytes; AKind: TMediaKind; AStreamIndex: Integer; const ATimestamp, ADuration: TMediaTime;
      AFormatChanged: Boolean);
    function GetKind: TMediaKind;
    function GetStreamIndex: Integer;
    function GetTimestamp: TMediaTime;
    function GetDuration: TMediaTime;
    function GetFormatChanged: Boolean;
    function CopyBytes: TBytes;
  end;

  // Packed RGB in managed memory.
  TMediaOwnedVideo = class(TMediaOwnedSample, IMediaVideoFrame, IMediaPicture)
  private
    FWidth: Integer;
    FHeight: Integer;
    FStride: Integer;
    FPixelFormat: TMediaPixelFormat;
  public
    constructor Create(const ABytes: TBytes; AWidth, AHeight, AStride: Integer; APixelFormat: TMediaPixelFormat;
      const ATimestamp: TMediaTime; AStreamIndex: Integer; AFormatChanged: Boolean);
    function GetWidth: Integer;
    function GetHeight: Integer;
    function GetStride: Integer;
    function GetPixelFormat: TMediaPixelFormat;
    function GetPlanes: TMediaPicturePlanes;
    function GetFormatName: String;
    function GetColor: TMediaColorInfo;
    function GetPixelAspect: TMediaRate;
    function GetScan: TMediaScan;
    function GetKeyframe: Boolean;
    function GetDamaged: Boolean;
    function GetTimeBase: TMediaRate;
    function GetPresentationTicks: TMediaOptionalInt64;
    function GetDurationTicks: Int64;
  end;

  TMediaOwnedAudio = class(TMediaOwnedSample, IMediaAudioBuffer)
  private
    FSampleCount: Integer;
    FSampleRate: Integer;
    FSampleFormat: TMediaSampleFormat;
    FChannelLayout: TMediaChannelLayout;
  public
    constructor Create(const ABytes: TBytes; ASampleCount, ASampleRate: Integer; ASampleFormat: TMediaSampleFormat;
      const AChannelLayout: TMediaChannelLayout; const ATimestamp: TMediaTime; AStreamIndex: Integer; AFormatChanged: Boolean);
    function GetSampleCount: Integer;
    function GetSampleRate: Integer;
    function GetSampleFormat: TMediaSampleFormat;
    function GetChannelLayout: TMediaChannelLayout;
  end;

// Pictures without a time base of their own count microseconds.
function MicrosecondBase: TMediaRate;
begin
  Result:=TMediaRate.Create(1, 1000000);
end;

function MicrosecondTicks(const ATime: TMediaTime): TMediaOptionalInt64;
begin
  Result:=TMediaOptionalInt64.Unknown;
  if ATime.Valid then
    Result:=TMediaOptionalInt64.Create(ATime.Microseconds, ATime.Estimated);
end;

function DescribePlanes(AFormat: TAVPixelFormat; AWidth, AHeight: Integer): TMediaPicturePlanes;
var
  I, WidthShift, HeightShift: Integer;
begin
  Result:=Default(TMediaPicturePlanes);
  Result.PixelFormat:=PublicPixelFormat(AFormat);
  Result.Width:=AWidth;
  Result.Height:=AHeight;
  Result.Count:=av_pix_fmt_count_planes(AFormat);
  ChromaShifts(AFormat, WidthShift, HeightShift);
  if (Result.Count < 1) OR (Result.Count > 4) OR (av_image_get_linesize(AFormat, AWidth, 0) <= 0) then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Picture planes', 'The pixels of this format are not in main memory');
  for I:=0 to Result.Count - 1 do
  begin
    Result.Planes[I].RowBytes:=av_image_get_linesize(AFormat, AWidth, I);
    Result.Planes[I].Rows:=AHeight;
    if I IN [1, 2] then
      Result.Planes[I].Rows:=(AHeight + (1 SHL HeightShift) - 1) SHR HeightShift;
  end;
end;

function LayOutPlanes(APixelFormat: TMediaPixelFormat; AWidth, AHeight: Integer; AData: Pointer; ARowAlignment: Integer): TMediaPicturePlanes;
var
  I: Integer;
  Offset: Int64;
begin
  if (NativePixelFormat(APixelFormat) = AV_PIX_FMT_NONE) OR (AWidth < 1) OR (AHeight < 1) OR (Int64(AWidth) * AHeight > MEDIA_MAX_PIXELS) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Picture layout', 'Valid dimensions and a named pixel format are required');
  if (ARowAlignment < 1) OR (ARowAlignment > 4096) OR ((ARowAlignment AND (ARowAlignment - 1)) <> 0) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Picture layout', 'The row alignment must be a power of two up to 4096');
  Result:=DescribePlanes(NativePixelFormat(APixelFormat), AWidth, AHeight);
  Offset:=0;
  for I:=0 to Result.Count - 1 do
  begin
    Result.Planes[I].Stride:=(Result.Planes[I].RowBytes + ARowAlignment - 1) AND NOT (ARowAlignment - 1);
    if Assigned(AData) then
      Result.Planes[I].Data:=PByte(AData) + Offset;
    Inc(Offset, Int64(Result.Planes[I].Stride) * Result.Planes[I].Rows);
  end;
end;

function OpenPicture(const AFrame: IMediaVideoFrame): IMediaPicture;
begin
  if NOT Assigned(AFrame) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Open picture', 'A video frame is required');
  if NOT Supports(AFrame, IMediaPicture, Result) then
    Result:=RetimeVideo(AFrame, AFrame.Timestamp, AFrame.Duration, AFrame.StreamIndex) AS IMediaPicture;
end;

constructor TMediaNativeVideo.Create(var AFrame: PAVFrame; const ATimestamp, ADuration: TMediaTime;
  AStreamIndex: Integer; AFormatChanged: Boolean);
begin
  inherited Create;
  if NOT Assigned(AFrame) then
    raise EFFmpegMediaError.Create(mecInvalidState, 'Take video', 'Missing converted frame');
  FPixelFormat:=PublicPixelFormat(TAVPixelFormat(AFrame.format));
  FStride:=0;
  FSize:=-1;
  if (AFrame.width > 0) AND (AFrame.height > 0) AND (Int64(AFrame.width) * AFrame.height <= MEDIA_MAX_PIXELS) then
  begin
    FStride:=av_image_get_linesize(TAVPixelFormat(AFrame.format), AFrame.width, 0);
    FSize:=av_image_get_buffer_size(TAVPixelFormat(AFrame.format), AFrame.width, AFrame.height, 1);
  end;
  if (FStride <= 0) OR (FSize <= 0) OR (FSize > MEDIA_MAX_BUFFER_BYTES) OR (Abs(AFrame.linesize[0]) < FStride) OR NOT Assigned(AFrame.data[0]) then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Take video', 'Invalid picture geometry or allocation limit exceeded');

  FTimestamp:=ATimestamp;
  FDuration:=ADuration;
  FStreamIndex:=AStreamIndex;
  FFormatChanged:=AFormatChanged;
  FTimeBase:=MicrosecondBase;
  FTicks:=MicrosecondTicks(ATimestamp);
  if ADuration.Valid then
    FDurationTicks:=ADuration.Microseconds;
  FFrame:=AFrame;
  AFrame:=nil;
end;

destructor TMediaNativeVideo.Destroy;
begin
  av_frame_free(@FFrame);
  inherited Destroy;
end;

function TMediaNativeVideo.GetKind: TMediaKind;
begin
  Result:=mkVideo;
end;

function TMediaNativeVideo.GetStreamIndex: Integer;
begin
  Result:=FStreamIndex;
end;

function TMediaNativeVideo.GetTimestamp: TMediaTime;
begin
  Result:=FTimestamp;
end;

function TMediaNativeVideo.GetDuration: TMediaTime;
begin
  Result:=FDuration;
end;

function TMediaNativeVideo.GetFormatChanged: Boolean;
begin
  Result:=FFormatChanged;
end;

function TMediaNativeVideo.CopyBytes: TBytes;
begin
  Result:=nil;
  SetLength(Result, FSize);
  // Return only initialized pixels. Native row padding is private storage.
  if av_image_copy_to_buffer(@Result[0], FSize, @FFrame.data[0], @FFrame.linesize[0], TAVPixelFormat(FFrame.format), FFrame.width,
    FFrame.height, 1) < 0 then
    raise EFFmpegMediaError.Create(mecDecode, 'Copy video', 'Cannot copy picture');
end;

function TMediaNativeVideo.GetWidth: Integer;
begin
  Result:=FFrame.width;
end;

function TMediaNativeVideo.GetHeight: Integer;
begin
  Result:=FFrame.height;
end;

function TMediaNativeVideo.GetStride: Integer;
begin
  Result:=FStride;
end;

function TMediaNativeVideo.GetPixelFormat: TMediaPixelFormat;
begin
  Result:=FPixelFormat;
end;

function TMediaNativeVideo.GetPlanes: TMediaPicturePlanes;
var
  I: Integer;
begin
  Result:=DescribePlanes(TAVPixelFormat(FFrame.format), FFrame.width, FFrame.height);
  for I:=0 to Result.Count - 1 do
  begin
    Result.Planes[I].Data:=FFrame.data[I];
    Result.Planes[I].Stride:=FFrame.linesize[I];
  end;
end;

function TMediaNativeVideo.GetFormatName: String;
begin
  Result:=UTF8PtrToString(av_get_pix_fmt_name(TAVPixelFormat(FFrame.format)));
end;

function TMediaNativeVideo.GetColor: TMediaColorInfo;
begin
  Result:=PublicColor(FFrame);
end;

function TMediaNativeVideo.GetPixelAspect: TMediaRate;
begin
  Result:=TMediaRate.Unknown;
  if (FFrame.sample_aspect_ratio.num > 0) AND (FFrame.sample_aspect_ratio.den > 0) then
    Result:=TMediaRate.Create(FFrame.sample_aspect_ratio.num, FFrame.sample_aspect_ratio.den);
end;

function TMediaNativeVideo.GetScan: TMediaScan;
begin
  Result:=mscProgressive;
  if (FFrame.flags AND AV_FRAME_FLAG_INTERLACED) = 0 then
    Exit;
  Result:=mscBottomFieldFirst;
  if (FFrame.flags AND AV_FRAME_FLAG_TOP_FIELD_FIRST) <> 0 then
    Result:=mscTopFieldFirst;
end;

function TMediaNativeVideo.GetKeyframe: Boolean;
begin
  Result:=(FFrame.flags AND AV_FRAME_FLAG_KEY) <> 0;
end;

function TMediaNativeVideo.GetDamaged: Boolean;
begin
  Result:=(FFrame.decode_error_flags <> 0) OR ((FFrame.flags AND AV_FRAME_FLAG_CORRUPT) <> 0);
end;

function TMediaNativeVideo.GetTimeBase: TMediaRate;
begin
  Result:=FTimeBase;
end;

function TMediaNativeVideo.GetPresentationTicks: TMediaOptionalInt64;
begin
  Result:=FTicks;
end;

function TMediaNativeVideo.GetDurationTicks: Int64;
begin
  Result:=FDurationTicks;
end;

function TakePicture(var AFrame: PAVFrame; const ATicks: TMediaOptionalInt64; ADurationTicks: Int64; const ATimeBase: TMediaRate;
  AStreamIndex: Integer; AFormatChanged: Boolean): IMediaPicture;
var
  Picture: TMediaNativeVideo;
  Time, Duration: TMediaTime;
begin
  if NOT ATimeBase.Known then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Take video', 'A time base is required');
  Time:=TMediaTime.Unknown;
  if ATicks.Known then
    Time:=TMediaTime.FromTicks(ATicks.Value, ATimeBase, ATicks.Estimated);
  Duration:=TMediaTime.Unknown;
  if ADurationTicks > 0 then
    Duration:=TMediaTime.FromTicks(ADurationTicks, ATimeBase);
  Picture:=TMediaNativeVideo.Create(AFrame, Time, Duration, AStreamIndex, AFormatChanged);
  Result:=Picture;
  Picture.FTimeBase:=ATimeBase;
  Picture.FTicks:=ATicks;
  Picture.FDurationTicks:=0;
  if ADurationTicks > 0 then
    Picture.FDurationTicks:=ADurationTicks;
end;

function TakeVideoFrame(var AFrame: PAVFrame; const ATimestamp, ADuration: TMediaTime; AStreamIndex: Integer;
  AFormatChanged: Boolean): IMediaVideoFrame;
begin
  Result:=TMediaNativeVideo.Create(AFrame, ATimestamp, ADuration, AStreamIndex, AFormatChanged);
end;

constructor TMediaOwnedSample.Create(const ABytes: TBytes; AKind: TMediaKind; AStreamIndex: Integer;
  const ATimestamp, ADuration: TMediaTime; AFormatChanged: Boolean);
begin
  inherited Create;
  if AStreamIndex < -1 then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Copy sample', 'Stream index must be -1 or nonnegative');
  FBytes:=Copy(ABytes);
  FKind:=AKind;
  FStreamIndex:=AStreamIndex;
  FTimestamp:=ATimestamp;
  FDuration:=ADuration;
  FFormatChanged:=AFormatChanged;
end;

function TMediaOwnedSample.GetKind: TMediaKind;
begin
  Result:=FKind;
end;

function TMediaOwnedSample.GetStreamIndex: Integer;
begin
  Result:=FStreamIndex;
end;

function TMediaOwnedSample.GetTimestamp: TMediaTime;
begin
  Result:=FTimestamp;
end;

function TMediaOwnedSample.GetDuration: TMediaTime;
begin
  Result:=FDuration;
end;

function TMediaOwnedSample.GetFormatChanged: Boolean;
begin
  Result:=FFormatChanged;
end;

function TMediaOwnedSample.CopyBytes: TBytes;
begin
  Result:=Copy(FBytes);
end;

constructor TMediaOwnedVideo.Create(const ABytes: TBytes; AWidth, AHeight, AStride: Integer; APixelFormat: TMediaPixelFormat;
  const ATimestamp: TMediaTime; AStreamIndex: Integer; AFormatChanged: Boolean);
var
  BytesPerPixel: Integer;
  Required: Int64;
begin
  if (AWidth <= 0) OR (AHeight <= 0) OR (Int64(AWidth) * AHeight > MEDIA_MAX_PIXELS) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Copy video', 'Invalid dimensions or pixel limit exceeded');
  case APixelFormat of
    mpfRGB24: BytesPerPixel:=3;
    mpfBGRA32: BytesPerPixel:=4;
    else raise EFFmpegMediaError.Create(mecInvalidSettings, 'Copy video', 'An explicit supported pixel format is required');
  end;
  Required:=Int64(AStride) * AHeight;
  if (AStride < Int64(AWidth) * BytesPerPixel) OR (Required > MEDIA_MAX_BUFFER_BYTES) OR (Required <> Length(ABytes)) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Copy video', 'Buffer size/positive stride mismatch or allocation limit exceeded');

  inherited Create(ABytes, mkVideo, AStreamIndex, ATimestamp, TMediaTime.Unknown, AFormatChanged);
  FWidth:=AWidth;
  FHeight:=AHeight;
  FStride:=AStride;
  FPixelFormat:=APixelFormat;
end;

function TMediaOwnedVideo.GetWidth: Integer;
begin
  Result:=FWidth;
end;

function TMediaOwnedVideo.GetHeight: Integer;
begin
  Result:=FHeight;
end;

function TMediaOwnedVideo.GetStride: Integer;
begin
  Result:=FStride;
end;

function TMediaOwnedVideo.GetPixelFormat: TMediaPixelFormat;
begin
  Result:=FPixelFormat;
end;

function TMediaOwnedVideo.GetPlanes: TMediaPicturePlanes;
begin
  Result:=DescribePlanes(NativePixelFormat(FPixelFormat), FWidth, FHeight);
  Result.Planes[0].Data:=@FBytes[0];
  Result.Planes[0].Stride:=FStride;
end;

function TMediaOwnedVideo.GetFormatName: String;
begin
  Result:=UTF8PtrToString(av_get_pix_fmt_name(NativePixelFormat(FPixelFormat)));
end;

function TMediaOwnedVideo.GetColor: TMediaColorInfo;
begin
  Result:=TMediaColorInfo.Create('gbr', 'bt709', 'iec61966-2-1', 'pc');
end;

function TMediaOwnedVideo.GetPixelAspect: TMediaRate;
begin
  Result:=TMediaRate.Unknown;
end;

function TMediaOwnedVideo.GetScan: TMediaScan;
begin
  Result:=mscProgressive;
end;

function TMediaOwnedVideo.GetKeyframe: Boolean;
begin
  Result:=False;
end;

function TMediaOwnedVideo.GetDamaged: Boolean;
begin
  Result:=False;
end;

function TMediaOwnedVideo.GetTimeBase: TMediaRate;
begin
  Result:=MicrosecondBase;
end;

function TMediaOwnedVideo.GetPresentationTicks: TMediaOptionalInt64;
begin
  Result:=MicrosecondTicks(FTimestamp);
end;

function TMediaOwnedVideo.GetDurationTicks: Int64;
begin
  Result:=0;
end;

constructor TMediaOwnedAudio.Create(const ABytes: TBytes; ASampleCount, ASampleRate: Integer; ASampleFormat: TMediaSampleFormat;
  const AChannelLayout: TMediaChannelLayout; const ATimestamp: TMediaTime; AStreamIndex: Integer; AFormatChanged: Boolean);
var
  BytesPerSample: Integer;
  Required: Int64;
begin
  AChannelLayout.Validate;
  if (ASampleCount <= 0) OR (ASampleRate < 8000) OR (ASampleRate > 384000) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Copy audio', 'Positive sample count and 8-384 kHz sample rate required');
  case ASampleFormat of
    msfS16: BytesPerSample:=2;
    msfFloat32: BytesPerSample:=4;
    else raise EFFmpegMediaError.Create(mecInvalidSettings, 'Copy audio', 'An explicit supported sample format is required');
  end;
  Required:=Int64(ASampleCount) * AChannelLayout.Channels * BytesPerSample;
  if (Required > MEDIA_MAX_BUFFER_BYTES) OR (Required <> Length(ABytes)) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Copy audio', 'Buffer size mismatch or allocation limit exceeded');

  inherited Create(ABytes, mkAudio, AStreamIndex, ATimestamp,
    TMediaTime.FromTicks(ASampleCount, TMediaRate.Create(1, ASampleRate)), AFormatChanged);
  FSampleCount:=ASampleCount;
  FSampleRate:=ASampleRate;
  FSampleFormat:=ASampleFormat;
  FChannelLayout:=AChannelLayout;
end;

function TMediaOwnedAudio.GetSampleCount: Integer;
begin
  Result:=FSampleCount;
end;

function TMediaOwnedAudio.GetSampleRate: Integer;
begin
  Result:=FSampleRate;
end;

function TMediaOwnedAudio.GetSampleFormat: TMediaSampleFormat;
begin
  Result:=FSampleFormat;
end;

function TMediaOwnedAudio.GetChannelLayout: TMediaChannelLayout;
begin
  Result:=FChannelLayout;
end;

function CopyYUV(const ABytes: TBytes; AWidth, AHeight, AStride: Integer; APixelFormat: TMediaPixelFormat;
  const AColor: TMediaNativeColor): PAVFrame;
var
  Format: TAVPixelFormat;
  Planes: Array[0..3] of PByte;
  Strides: Array[0..3] of Integer;
  Copied: Boolean;
begin
  Format:=NativePixelFormat(APixelFormat);
  if (Format = AV_PIX_FMT_NONE) OR (AWidth < 1) OR (AHeight < 1) OR (Int64(AWidth) * AHeight > MEDIA_MAX_PIXELS) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Copy video', 'Valid dimensions and an explicit supported pixel format are required');
  if (AStride <> av_image_get_linesize(Format, AWidth, 0)) OR (Length(ABytes) > MEDIA_MAX_BUFFER_BYTES) OR
    (Length(ABytes) <> av_image_get_buffer_size(Format, AWidth, AHeight, 1)) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Copy video', 'YUV pictures need whole planes without padding');
  Result:=av_frame_alloc;
  if NOT Assigned(Result) then
    raise EFFmpegMediaError.Create(mecDecode, 'Copy video', 'Cannot allocate picture');
  Result.width:=AWidth;
  Result.height:=AHeight;
  Result.format:=Ord(Format);
  TagFrame(Result, AColor);
  Copied:=(av_frame_get_buffer(Result, 0) >= 0) AND
    (av_image_fill_arrays(@Planes[0], @Strides[0], @ABytes[0], Format, AWidth, AHeight, 1) >= 0);
  if Copied then
    av_image_copy(@Result.data[0], @Result.linesize[0], @Planes[0], @Strides[0], Format, AWidth, AHeight)
  else
  begin
    av_frame_free(@Result);
    raise EFFmpegMediaError.Create(mecDecode, 'Copy video', 'Cannot allocate picture');
  end;
end;

function CreateColorCopy(const ABytes: TBytes; AWidth, AHeight, AStride: Integer; APixelFormat: TMediaPixelFormat;
  const AColor: TMediaNativeColor; const ATimestamp: TMediaTime; AStreamIndex: Integer; AFormatChanged: Boolean): IMediaVideoFrame;
var
  Frame: PAVFrame;
begin
  Frame:=CopyYUV(ABytes, AWidth, AHeight, AStride, APixelFormat, AColor);
  try
    Result:=TakeVideoFrame(Frame, ATimestamp, TMediaTime.Unknown, AStreamIndex, AFormatChanged);
  finally
    av_frame_free(@Frame);
  end;
end;

function CreateVideoCopy(const ABytes: TBytes; AWidth, AHeight, AStride: Integer; APixelFormat: TMediaPixelFormat;
  const ATimestamp: TMediaTime; AStreamIndex: Integer; AFormatChanged: Boolean): IMediaVideoFrame;
begin
  if APixelFormat IN [mpfYUV420P..mpfP010] then
    Exit(CreateColorCopy(ABytes, AWidth, AHeight, AStride, APixelFormat, NativeColor(Default(TMediaColorInfo)), ATimestamp, AStreamIndex,
      AFormatChanged));
  Result:=TMediaOwnedVideo.Create(ABytes, AWidth, AHeight, AStride, APixelFormat, ATimestamp, AStreamIndex, AFormatChanged);
end;

function CreateAudioCopy(const ABytes: TBytes; ASampleCount, ASampleRate: Integer; ASampleFormat: TMediaSampleFormat;
  const AChannelLayout: TMediaChannelLayout; const ATimestamp: TMediaTime; AStreamIndex: Integer;
  AFormatChanged: Boolean): IMediaAudioBuffer;
begin
  Result:=TMediaOwnedAudio.Create(ABytes, ASampleCount, ASampleRate, ASampleFormat, AChannelLayout,
    ATimestamp, AStreamIndex, AFormatChanged);
end;

function TMediaNativeVideo.BorrowNativeFrame: PAVFrame;
begin
  Result:=FFrame;
end;

function ReferenceVideo(const AFrame: IMediaVideoFrame; out ABackingBytes: TBytes): PAVFrame;
var
  Native: IMediaNativeVideo;
  BytesPerPixel: Integer;
begin
  Result:=nil;
  ABackingBytes:=nil;
  if NOT Assigned(AFrame) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Reference video', 'A video frame is required');
  if Supports(AFrame, IMediaNativeVideo, Native) then
  begin
    Result:=av_frame_clone(Native.BorrowNativeFrame);
    if NOT Assigned(Result) then
      raise EFFmpegMediaError.Create(mecDecode, 'Reference video', 'Cannot retain native frame');
    Exit;
  end;

  // Pictures of the application's own classes; YUV planes are taken as a copy.
  if AFrame.PixelFormat IN [mpfYUV420P..mpfP010] then
    Exit(CopyYUV(AFrame.CopyBytes, AFrame.Width, AFrame.Height, AFrame.Stride, AFrame.PixelFormat, NativeColor(Default(TMediaColorInfo))));

  case AFrame.PixelFormat of
    mpfRGB24: BytesPerPixel:=3;
    mpfBGRA32: BytesPerPixel:=4;
    else raise EFFmpegMediaError.Create(mecInvalidSettings, 'Reference video', 'A frame with a named pixel format is required');
  end;
  if (AFrame.Width < 1) OR (AFrame.Height < 1) OR (Int64(AFrame.Width) * AFrame.Height > MEDIA_MAX_PIXELS) OR
    (AFrame.Stride < Int64(AFrame.Width) * BytesPerPixel) OR (Int64(AFrame.Stride) * AFrame.Height > MEDIA_MAX_BUFFER_BYTES) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Reference video', 'Invalid frame geometry/stride or buffer limit exceeded');
  ABackingBytes:=AFrame.CopyBytes;
  if Length(ABackingBytes) <> Int64(AFrame.Stride) * AFrame.Height then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Reference video', 'Frame copy length does not match its geometry');
  Result:=av_frame_alloc;
  if NOT Assigned(Result) then
    raise EFFmpegMediaError.Create(mecDecode, 'Reference video', 'Cannot allocate a native frame header');
  Result.width:=AFrame.Width;
  Result.height:=AFrame.Height;
  Result.linesize[0]:=AFrame.Stride;
  Result.data[0]:=@ABackingBytes[0];
  Result.format:=Ord(AV_PIX_FMT_BGRA);
  if AFrame.PixelFormat = mpfRGB24 then
    Result.format:=Ord(AV_PIX_FMT_RGB24);
  Result.colorspace:=AVCOL_SPC_RGB;
  Result.color_range:=AVCOL_RANGE_JPEG;
  Result.color_primaries:=AVCOL_PRI_BT709;
  Result.color_trc:=AVCOL_TRC_IEC61966_2_1;
end;

function ShiftSample(const ASample: IMediaSample; const ATime: TMediaTime): IMediaSample;
var
  Frame: PAVFrame;
  Backing: TBytes;
  Video: IMediaVideoFrame;
  Audio: IMediaAudioBuffer;
begin
  if ASample.Kind = mkAudio then
  begin
    Audio:=ASample AS IMediaAudioBuffer;
    Exit(CreateAudioCopy(Audio.CopyBytes, Audio.SampleCount, Audio.SampleRate, Audio.SampleFormat, Audio.ChannelLayout, ATime,
      Audio.StreamIndex, Audio.FormatChanged));
  end;
  Video:=ASample AS IMediaVideoFrame;
  Frame:=ReferenceVideo(Video, Backing);
  try
    if Length(Backing) > 0 then
      Result:=CreateVideoCopy(Backing, Video.Width, Video.Height, Video.Stride, Video.PixelFormat, ATime, Video.StreamIndex,
        Video.FormatChanged)
    else
      Result:=TakeVideoFrame(Frame, ATime, Video.Duration, Video.StreamIndex, Video.FormatChanged);
  finally
    av_frame_free(@Frame);
  end;
end;

function RetimeVideo(const AFrame: IMediaVideoFrame; const ATime, ADuration: TMediaTime; AStreamIndex: Integer): IMediaVideoFrame;
var
  Frame, Owned: PAVFrame;
  Backing: TBytes;
begin
  Owned:=nil;
  Frame:=ReferenceVideo(AFrame, Backing);
  try
    // A clone copies pixels that are only borrowed from Backing.
    Owned:=av_frame_clone(Frame);
    if NOT Assigned(Owned) then
      raise EFFmpegMediaError.Create(mecDecode, 'Retime video', 'Cannot retain picture');
    Result:=TakeVideoFrame(Owned, ATime, ADuration, AStreamIndex, AFrame.FormatChanged);
  finally
    av_frame_free(@Owned);
    av_frame_free(@Frame);
  end;
end;

end.
