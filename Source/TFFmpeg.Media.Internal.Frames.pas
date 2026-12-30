unit TFFmpeg.Media.Internal.Frames;

interface

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  libavutil_channel_layout,
  libavutil_frame,
  libavutil_pixfmt,
  libavutil_samplefmt,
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
function PictureHasHDRTransfer(const APicture: IMediaPicture): Boolean;
function BorrowPicture(const APlanes: TMediaPicturePlanes; const AColor: TMediaColorInfo; ARelease: TMediaReleaseProc; AUserData: Pointer;
  const ATimestamp, ADuration: TMediaTime; AStreamIndex: Integer): IMediaPicture;
function BorrowPictureTicks(const APlanes: TMediaPicturePlanes; const AColor: TMediaColorInfo; ARelease: TMediaReleaseProc; AUserData: Pointer;
  const ATimeBase: TMediaRate; ATicks, ADurationTicks: Int64; AStreamIndex: Integer): IMediaPicture;
function LayOutPlanes(APixelFormat: TMediaPixelFormat; AWidth, AHeight: Integer; AData: Pointer; ARowAlignment: Integer): TMediaPicturePlanes;
// Count, rows and bytes per row, without addresses and strides.
function DescribePlanes(AFormat: TAVPixelFormat; AWidth, AHeight: Integer): TMediaPicturePlanes;
function CreateColorCopy(const ABytes: TBytes; AWidth, AHeight, AStride: Integer; APixelFormat: TMediaPixelFormat;
  const AColor: TMediaNativeColor; const ATimestamp: TMediaTime; AStreamIndex: Integer; AFormatChanged: Boolean): IMediaVideoFrame;
function FullPicturePlanes(const APicture: IMediaPicture; out APlanes: TMediaPicturePlanes): Boolean;
// For synchronous reads only. Nil if a reference or copy is needed.
function BorrowVideoFrame(const AFrame: IMediaVideoFrame): PAVFrame;
// Caller owns the returned native header/reference. If backing bytes are returned,
// retain them until after freeing the frame; its data borrows those copied bytes.
function ReferenceVideo(const AFrame: IMediaVideoFrame; out ABackingBytes: TBytes): PAVFrame;
// Takes ownership of an audio frame on success; its length is its sample count.
function TakeSound(var AFrame: PAVFrame; const ALayout: TMediaChannelLayout; const ATicks: TMediaOptionalInt64; const ATimeBase: TMediaRate;
  AStreamIndex: Integer; AFormatChanged, AFollowsGap: Boolean; AReportedDuration: Int64 = 0): IMediaSound;
function SoundDurationTicks(const ASound: IMediaSound): Int64;
function OpenSound(const ABuffer: IMediaAudioBuffer): IMediaSound;
// Synchronous reads only, while the caller retains ASound.
function BorrowSoundFrame(const ASound: IMediaSound): PAVFrame;
// A new reference to the samples, which the caller frees.
function ReferenceSound(const ABuffer: IMediaAudioBuffer): PAVFrame;
function NewSoundFrame(AFormat: TAVSampleFormat; const ALayout: TAVChannelLayout; ASampleRate, ASampleCount: Integer): PAVFrame;
// The same picture with other times.
function RetimeVideo(const AFrame: IMediaVideoFrame; const ATime, ADuration: TMediaTime; AStreamIndex: Integer): IMediaVideoFrame;
// The same sample at another time.
function ShiftSample(const ASample: IMediaSample; const ATime: TMediaTime): IMediaSample;

implementation

uses
{$IFNDEF FPC}
  System.SyncObjs,
{$ENDIF}
  libavutil_buffer,
  libavutil_imgutils,
  libavutil_pixdesc,
  TFFmpeg.Utils,
  TFFmpeg.Media.Internal.Samples,
  TFFmpeg.Media.Errors;

type
  IMediaNativeVideo = interface
    ['{036DE766-2E62-44D7-A669-C4DA47FE3DBA}']
    function BorrowNativeFrame: PAVFrame;
  end;

  IMediaNativeSound = interface
    ['{4E0D8B17-C63A-4A95-B1F2-7D6A90E5C348}']
    function BorrowNativeFrame: PAVFrame;
  end;

  IReportedSoundDuration = interface
    ['{2069B373-6F73-4BB3-B608-038276425147}']
    function GetReportedDuration: Int64;
  end;

  IFullPicturePlanes = interface
    ['{8E330789-0881-4682-B70C-63710F137918}']
    function TryFullPlanes(out APlanes: TMediaPicturePlanes): Boolean;
  end;

  TMediaNativeVideo = class(TInterfacedObject, IMediaSample, IMediaVideoFrame, IMediaPicture, IMediaNativeVideo, IFullPicturePlanes)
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
    function TryFullPlanes(out APlanes: TMediaPicturePlanes): Boolean;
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
  TMediaOwnedVideo = class(TMediaOwnedSample, IMediaVideoFrame, IMediaPicture, IFullPicturePlanes)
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
    function TryFullPlanes(out APlanes: TMediaPicturePlanes): Boolean;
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

  TMediaNativeSound = class(TInterfacedObject, IMediaSample, IMediaAudioBuffer, IMediaSound, IMediaNativeSound, IReportedSoundDuration)
  private
    FFrame: PAVFrame;
    FSampleFormat: TMediaSampleFormat;
    FPlanar: Boolean;
    FLayout: TMediaChannelLayout;
    FStreamIndex: Integer;
    FTimestamp: TMediaTime;
    FTicks: TMediaOptionalInt64;
    FTimeBase: TMediaRate;
    FFormatChanged: Boolean;
    FFollowsGap: Boolean;
    FReportedDuration: Int64;
  public
    // Takes ownership of the frame.
    constructor Create(var AFrame: PAVFrame; const ALayout: TMediaChannelLayout; const ATimestamp: TMediaTime; AStreamIndex: Integer;
      AFormatChanged: Boolean);
    destructor Destroy; override;
    function GetKind: TMediaKind;
    function GetStreamIndex: Integer;
    function GetTimestamp: TMediaTime;
    function GetDuration: TMediaTime;
    function GetFormatChanged: Boolean;
    function CopyBytes: TBytes;
    function GetSampleCount: Integer;
    function GetSampleRate: Integer;
    function GetSampleFormat: TMediaSampleFormat;
    function GetChannelLayout: TMediaChannelLayout;
    function GetPlanes: TMediaSoundPlanes;
    function GetReportedDuration: Int64;
    function GetPlanar: Boolean;
    function GetFollowsGap: Boolean;
    function GetDamaged: Boolean;
    function GetTimeBase: TMediaRate;
    function GetPresentationTicks: TMediaOptionalInt64;
    function BorrowNativeFrame: PAVFrame;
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

type
  // Shared by the planes of a lent picture; the last one gives it back.
  PLentMemory = ^TLentMemory;
  TLentMemory = record
    Holders: Integer;
    Release: TMediaReleaseProc;
    UserData: Pointer;
  end;

procedure DropLentMemory(ALent: PLentMemory);
begin
{$IFDEF FPC}
  if InterlockedDecrement(ALent.Holders) > 0 then
{$ELSE}
  if TInterlocked.Decrement(ALent.Holders) > 0 then
{$ENDIF}
    Exit;
  try
    if Assigned(ALent.Release) then
      ALent.Release(ALent.UserData);
  except
    // Nothing may pass through FFmpeg, which called this.
  end;
  Dispose(ALent);
end;

procedure ReleaseLentPlane(AOpaque: Pointer; AData: PByte); cdecl;
begin
  DropLentMemory(AOpaque);
end;

// The lowest address of a plane, whose rows may run upwards.
function PlaneStart(const APlane: TMediaPlane; ARows: Integer): NativeUInt;
begin
  Result:=NativeUInt(APlane.Data);
  if APlane.Stride < 0 then
    Dec(Result, NativeUInt(Abs(NativeInt(APlane.Stride))) * NativeUInt(ARows - 1));
end;

function PlaneBytes(const APlane: TMediaPlane; const AKnown: TMediaPlane): NativeUInt;
begin
  Result:=NativeUInt(Abs(NativeInt(APlane.Stride))) * NativeUInt(AKnown.Rows - 1) + NativeUInt(AKnown.RowBytes);
end;

// Whether reading a little further stays in a memory page that belongs to a plane.
function SafeToReadOn(const APlanes, AKnown: TMediaPicturePlanes): Boolean;
const
  PAGE = 4096;
var
  I, J: Integer;
  Last, Beyond, Start: NativeUInt;
  Safe: Boolean;
begin
  Result:=True;
  if APlanes.SpareBytes >= MEDIA_SPARE_BYTES then
    Exit;
  for I:=0 to AKnown.Count - 1 do
  begin
    Last:=PlaneStart(APlanes.Planes[I], AKnown.Planes[I].Rows) + PlaneBytes(APlanes.Planes[I], AKnown.Planes[I]) - 1;
    Beyond:=Last + MEDIA_SPARE_BYTES;
    Safe:=Last DIV PAGE = Beyond DIV PAGE;
    for J:=0 to AKnown.Count - 1 do
    begin
      Start:=PlaneStart(APlanes.Planes[J], AKnown.Planes[J].Rows);
      Safe:=Safe OR ((Start DIV PAGE <= Beyond DIV PAGE) AND ((Start + PlaneBytes(APlanes.Planes[J], AKnown.Planes[J]) - 1) DIV PAGE >= Beyond DIV PAGE));
    end;
    Result:=Result AND Safe;
  end;
end;

// Owns its pixels; the description of the source is kept.
procedure DetachFrame(var AFrame: PAVFrame);
var
  Copied: PAVFrame;
begin
  Copied:=av_frame_alloc;
  try
    if Assigned(Copied) then
    begin
      Copied.width:=AFrame.width;
      Copied.height:=AFrame.height;
      Copied.format:=AFrame.format;
    end;
    if NOT Assigned(Copied) OR (av_frame_get_buffer(Copied, 0) < 0) OR (av_frame_copy(Copied, AFrame) < 0) OR (av_frame_copy_props(Copied, AFrame) < 0) then
      raise EFFmpegMediaError.Create(mecDecode, 'Borrow video', 'Cannot allocate picture');
    av_frame_free(@AFrame);
    AFrame:=Copied;
    Copied:=nil;
  finally
    av_frame_free(@Copied);
  end;
end;

function LendPicture(const APlanes: TMediaPicturePlanes; const AColor: TMediaColorInfo; ARelease: TMediaReleaseProc; AUserData: Pointer;
  const ATimestamp, ADuration: TMediaTime; AStreamIndex: Integer; const ATimeBase: TMediaRate; ATicks, ADurationTicks: Int64): IMediaPicture;
var
  Format: TAVPixelFormat;
  Known: TMediaPicturePlanes;
  Lent: PLentMemory;
  Frame: PAVFrame;
  I: Integer;
begin
  Format:=NativePixelFormat(APlanes.PixelFormat);
  if (Format = AV_PIX_FMT_NONE) OR (APlanes.Width < 1) OR (APlanes.Height < 1) OR (Int64(APlanes.Width) * APlanes.Height > MEDIA_MAX_PIXELS) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Borrow video', 'Valid dimensions and a named pixel format are required');
  if NOT Assigned(ARelease) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Borrow video', 'A procedure that takes the memory back is required');
  Known:=DescribePlanes(Format, APlanes.Width, APlanes.Height);
  if APlanes.Count <> Known.Count then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Borrow video', 'The number of planes does not fit the pixel format');
  for I:=0 to Known.Count - 1 do
    if NOT Assigned(APlanes.Planes[I].Data) OR (Abs(Int64(APlanes.Planes[I].Stride)) < Known.Planes[I].RowBytes) OR
      (Abs(Int64(APlanes.Planes[I].Stride)) * Known.Planes[I].Rows > MEDIA_MAX_BUFFER_BYTES) then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Borrow video', 'Every plane needs an address and a stride of at least one row');

  // The last reference may go on a thread that this program did not start.
  IsMultiThread:=True;
  New(Lent);
  Lent.Holders:=1;
  Lent.Release:=nil;
  Lent.UserData:=AUserData;
  Frame:=av_frame_alloc;
  try
    if NOT Assigned(Frame) then
      raise EFFmpegMediaError.Create(mecDecode, 'Borrow video', 'Cannot allocate picture');
    Frame.width:=APlanes.Width;
    Frame.height:=APlanes.Height;
    Frame.format:=Ord(Format);
    for I:=0 to Known.Count - 1 do
    begin
      Frame.data[I]:=APlanes.Planes[I].Data;
      Frame.linesize[I]:=APlanes.Planes[I].Stride;
      Frame.buf[I]:=av_buffer_create(PByte(PlaneStart(APlanes.Planes[I], Known.Planes[I].Rows)), PlaneBytes(APlanes.Planes[I], Known.Planes[I]),
        ReleaseLentPlane, Lent, AV_BUFFER_FLAG_READONLY);
      if NOT Assigned(Frame.buf[I]) then
        raise EFFmpegMediaError.Create(mecDecode, 'Borrow video', 'Cannot allocate picture');
{$IFDEF FPC}
      InterlockedIncrement(Lent.Holders);
{$ELSE}
      TInterlocked.Increment(Lent.Holders);
{$ENDIF}
    end;
    if RGBPixelBytes(APlanes.PixelFormat) > 0 then
    begin
      Frame.colorspace:=AVCOL_SPC_RGB;
      Frame.color_range:=AVCOL_RANGE_JPEG;
      Frame.color_primaries:=AVCOL_PRI_BT709;
      Frame.color_trc:=AVCOL_TRC_IEC61966_2_1;
    end else
      TagFrame(Frame, PictureColor(APlanes.PixelFormat, AColor));
    if NOT SafeToReadOn(APlanes, Known) then
      DetachFrame(Frame);
    if ATimeBase.Known then
      Result:=TakePicture(Frame, TMediaOptionalInt64.Create(ATicks), ADurationTicks, ATimeBase, AStreamIndex, False)
    else
      Result:=TMediaNativeVideo.Create(Frame, ATimestamp, ADuration, AStreamIndex, False);
    // From here on nothing fails any more.
    Lent.Release:=ARelease;
  finally
    av_frame_free(@Frame);
    DropLentMemory(Lent);
  end;
end;

function BorrowPicture(const APlanes: TMediaPicturePlanes; const AColor: TMediaColorInfo; ARelease: TMediaReleaseProc; AUserData: Pointer;
  const ATimestamp, ADuration: TMediaTime; AStreamIndex: Integer): IMediaPicture;
begin
  Result:=LendPicture(APlanes, AColor, ARelease, AUserData, ATimestamp, ADuration, AStreamIndex, TMediaRate.Unknown, 0, 0);
end;

function BorrowPictureTicks(const APlanes: TMediaPicturePlanes; const AColor: TMediaColorInfo; ARelease: TMediaReleaseProc; AUserData: Pointer;
  const ATimeBase: TMediaRate; ATicks, ADurationTicks: Int64; AStreamIndex: Integer): IMediaPicture;
begin
  if NOT ATimeBase.Known OR (ADurationTicks < 0) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Borrow video', 'A time base and nonnegative duration are required');
  Result:=LendPicture(APlanes, AColor, ARelease, AUserData, TMediaTime.Unknown, TMediaTime.Unknown, AStreamIndex, ATimeBase, ATicks, ADurationTicks);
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

function TMediaNativeVideo.TryFullPlanes(out APlanes: TMediaPicturePlanes): Boolean;
var
  I: Integer;
  Ref: PAVBufferRef;
  Bytes, Start, Skip, Offset: UInt64;
begin
  Result:=False;
  APlanes:=GetPlanes;
  for I:=0 to APlanes.Count - 1 do
  begin
    Ref:=av_frame_get_plane_buffer(FFrame, I);
    if NOT Assigned(Ref) OR NOT Assigned(Ref.data) OR (Abs(Int64(APlanes.Planes[I].Stride)) < APlanes.Planes[I].RowBytes) then
      Exit;
    Bytes:=UInt64(Abs(Int64(APlanes.Planes[I].Stride))) * UInt64(APlanes.Planes[I].Rows);
    Start:=NativeUInt(APlanes.Planes[I].Data);
    if APlanes.Planes[I].Stride < 0 then
    begin
      Skip:=Bytes - UInt64(Abs(Int64(APlanes.Planes[I].Stride)));
      if Start < Skip then
        Exit;
      Dec(Start, Skip);
    end;
    if Start < NativeUInt(Ref.data) then
      Exit;
    Offset:=Start - NativeUInt(Ref.data);
    if (Offset > Ref.size) OR (Bytes > Ref.size - Offset) then
      Exit;
  end;
  Result:=True;
end;

function FullPicturePlanes(const APicture: IMediaPicture; out APlanes: TMediaPicturePlanes): Boolean;
var
  Storage: IFullPicturePlanes;
begin
  Result:=Supports(APicture, IFullPicturePlanes, Storage) AND Storage.TryFullPlanes(APlanes);
  if NOT Result then
    APlanes:=Default(TMediaPicturePlanes);
end;

function PictureHasHDRTransfer(const APicture: IMediaPicture): Boolean;
var
  Frame: PAVFrame;
  Transfer: String;
begin
  if NOT Assigned(APicture) then
    Exit(False);
  // Avoid allocating the full set of color names on every native picture.
  Frame:=BorrowVideoFrame(APicture);
  if Assigned(Frame) then
    Exit(IsHDR(Frame.color_trc));
  Transfer:=APicture.Color.Transfer;
  Result:=SameText(Transfer, 'smpte2084') OR SameText(Transfer, 'arib-std-b67');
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
  BytesPerPixel:=RGBPixelBytes(APixelFormat);
  if BytesPerPixel = 0 then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Copy video', 'An explicit supported pixel format is required');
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

function TMediaOwnedVideo.TryFullPlanes(out APlanes: TMediaPicturePlanes): Boolean;
begin
  APlanes:=GetPlanes;
  Result:=Length(FBytes) = APlanes.Size;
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

// A cropped frame can start inside a shared buffer. Check the remaining span
// of every plane, including channels beyond the fixed data array.
procedure CheckSoundStorage(AFrame: PAVFrame; APlanar: Boolean);
var
  Ref: PAVBufferRef;
  Bytes, Address, Offset: NativeUInt;
  I, Count: Integer;
begin
  Count:=1;
  Bytes:=NativeUInt(AFrame.nb_samples) * NativeUInt(av_get_bytes_per_sample(TAVSampleFormat(AFrame.format)));
  if APlanar then
    Count:=AFrame.ch_layout.nb_channels
  else
    Bytes:=Bytes * NativeUInt(AFrame.ch_layout.nb_channels);
  if (AFrame.linesize[0] <= 0) OR (NativeUInt(AFrame.linesize[0]) < Bytes) then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Take audio', 'Short sample line');

  for I:=0 to Count - 1 do
  begin
    Address:=NativeUInt(PPointer(NativeUInt(AFrame.extended_data) + NativeUInt(I) * SizeOf(Pointer))^);
    Ref:=av_frame_get_plane_buffer(AFrame, I);
    if NOT Assigned(Ref) OR NOT Assigned(Ref.data) OR (Address < NativeUInt(Ref.data)) then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Take audio', 'Missing sample storage');
    Offset:=Address - NativeUInt(Ref.data);
    if (Offset > Ref.size) OR (Bytes > Ref.size - Offset) then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Take audio', 'Short sample plane');
  end;
end;

constructor TMediaNativeSound.Create(var AFrame: PAVFrame; const ALayout: TMediaChannelLayout; const ATimestamp: TMediaTime;
  AStreamIndex: Integer; AFormatChanged: Boolean);
begin
  inherited Create;
  FSampleFormat:=PublicSampleFormat(TAVSampleFormat(AFrame.format), FPlanar);
  if (FSampleFormat = msfUnknown) OR (AFrame.nb_samples < 1) OR (AFrame.sample_rate < 1) OR (ALayout.Channels < 1) OR
    (ALayout.Channels > MEDIA_MAX_CHANNELS) OR (ALayout.Channels <> AFrame.ch_layout.nb_channels) OR NOT Assigned(AFrame.extended_data) OR
    (Int64(AFrame.nb_samples) * ALayout.Channels * av_get_bytes_per_sample(TAVSampleFormat(AFrame.format)) > MEDIA_MAX_BUFFER_BYTES) then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Take audio', 'Invalid samples or allocation limit exceeded');
  CheckSoundStorage(AFrame, FPlanar);
  FLayout:=ALayout;
  FTimestamp:=ATimestamp;
  FTimeBase:=MicrosecondBase;
  FTicks:=MicrosecondTicks(ATimestamp);
  FStreamIndex:=AStreamIndex;
  FFormatChanged:=AFormatChanged;
  FFrame:=AFrame;
  AFrame:=nil;
end;

destructor TMediaNativeSound.Destroy;
begin
  av_frame_free(@FFrame);
  inherited Destroy;
end;

function TMediaNativeSound.GetKind: TMediaKind;
begin
  Result:=mkAudio;
end;

function TMediaNativeSound.GetStreamIndex: Integer;
begin
  Result:=FStreamIndex;
end;

function TMediaNativeSound.GetTimestamp: TMediaTime;
begin
  Result:=FTimestamp;
end;

function TMediaNativeSound.GetDuration: TMediaTime;
begin
  Result:=TMediaTime.FromTicks(FFrame.nb_samples, TMediaRate.Create(1, FFrame.sample_rate));
end;

function TMediaNativeSound.GetFormatChanged: Boolean;
begin
  Result:=FFormatChanged;
end;

function TMediaNativeSound.GetSampleCount: Integer;
begin
  Result:=FFrame.nb_samples;
end;

function TMediaNativeSound.GetSampleRate: Integer;
begin
  Result:=FFrame.sample_rate;
end;

function TMediaNativeSound.GetSampleFormat: TMediaSampleFormat;
begin
  Result:=FSampleFormat;
end;

function TMediaNativeSound.GetChannelLayout: TMediaChannelLayout;
begin
  Result:=FLayout;
end;

function TMediaNativeSound.GetPlanar: Boolean;
begin
  Result:=FPlanar;
end;

function TMediaNativeSound.GetFollowsGap: Boolean;
begin
  Result:=FFollowsGap;
end;

function TMediaNativeSound.GetDamaged: Boolean;
begin
  Result:=(FFrame.decode_error_flags <> 0) OR ((FFrame.flags AND AV_FRAME_FLAG_CORRUPT) <> 0);
end;

function TMediaNativeSound.GetTimeBase: TMediaRate;
begin
  Result:=FTimeBase;
end;

function TMediaNativeSound.GetPresentationTicks: TMediaOptionalInt64;
begin
  Result:=FTicks;
end;

function TMediaNativeSound.BorrowNativeFrame: PAVFrame;
begin
  Result:=FFrame;
end;

function TMediaNativeSound.GetPlanes: TMediaSoundPlanes;
var
  I: Integer;
begin
  Result:=Default(TMediaSoundPlanes);
  Result.SampleFormat:=FSampleFormat;
  Result.Planar:=FPlanar;
  Result.Channels:=FLayout.Channels;
  Result.SampleCount:=FFrame.nb_samples;
  Result.PlaneBytes:=FFrame.nb_samples * av_get_bytes_per_sample(TAVSampleFormat(FFrame.format));
  Result.Count:=FLayout.Channels;
  if NOT FPlanar then
  begin
    Result.Count:=1;
    Result.PlaneBytes:=Result.PlaneBytes * FLayout.Channels;
  end;
  for I:=0 to Result.Count - 1 do
    Result.Planes[I]:=PPointer(NativeUInt(FFrame.extended_data) + NativeUInt(I) * SizeOf(Pointer))^;
end;

function TMediaNativeSound.CopyBytes: TBytes;
var
  Planes: TMediaSoundPlanes;
  Channel, I, SampleBytes, Step: Integer;
  Source, Target: PByte;
begin
  Planes:=GetPlanes;
  Result:=nil;
  SetLength(Result, Planes.PlaneBytes * Planes.Count);
  if Planes.Count = 1 then
  begin
    Move(Planes.Planes[0]^, Result[0], Length(Result));
    Exit;
  end;
  SampleBytes:=Planes.PlaneBytes DIV Planes.SampleCount;
  Step:=SampleBytes * Planes.Count;
  for Channel:=0 to Planes.Count - 1 do
  begin
    Source:=Planes.Planes[Channel];
    Target:=@Result[Channel * SampleBytes];
    for I:=0 to Planes.SampleCount - 1 do
    begin
      case SampleBytes of
        1: Target^:=Source^;
        2: PWord(Target)^:=PWord(Source)^;
        4: PCardinal(Target)^:=PCardinal(Source)^;
        else PInt64(Target)^:=PInt64(Source)^;
      end;
      Inc(Source, SampleBytes);
      Inc(Target, Step);
    end;
  end;
end;

function TakeSound(var AFrame: PAVFrame; const ALayout: TMediaChannelLayout; const ATicks: TMediaOptionalInt64; const ATimeBase: TMediaRate;
  AStreamIndex: Integer; AFormatChanged, AFollowsGap: Boolean; AReportedDuration: Int64): IMediaSound;
var
  Sound: TMediaNativeSound;
  Time: TMediaTime;
begin
  if NOT ATimeBase.Known then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Take audio', 'A time base is required');
  Time:=TMediaTime.Unknown;
  if ATicks.Known then
    Time:=TMediaTime.FromTicks(ATicks.Value, ATimeBase, ATicks.Estimated);
  Sound:=TMediaNativeSound.Create(AFrame, ALayout, Time, AStreamIndex, AFormatChanged);
  Result:=Sound;
  Sound.FTimeBase:=ATimeBase;
  Sound.FTicks:=ATicks;
  Sound.FFollowsGap:=AFollowsGap;
  Sound.FReportedDuration:=AReportedDuration;
end;

function TMediaNativeSound.GetReportedDuration: Int64;
begin
  Result:=FReportedDuration;
end;

function SoundDurationTicks(const ASound: IMediaSound): Int64;
var
  Native: IReportedSoundDuration;
begin
  Result:=0;
  if Supports(ASound, IReportedSoundDuration, Native) then
    Result:=Native.GetReportedDuration;
end;

function OpenSound(const ABuffer: IMediaAudioBuffer): IMediaSound;
begin
  if NOT Assigned(ABuffer) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Open sound', 'An audio buffer is required');
  if NOT Supports(ABuffer, IMediaSound, Result) then
    Result:=CreateAudioCopy(ABuffer.CopyBytes, ABuffer.SampleCount, ABuffer.SampleRate, ABuffer.SampleFormat, ABuffer.ChannelLayout,
      ABuffer.Timestamp, ABuffer.StreamIndex, ABuffer.FormatChanged) AS IMediaSound;
end;

function BorrowSoundFrame(const ASound: IMediaSound): PAVFrame;
var
  Native: IMediaNativeSound;
begin
  Result:=nil;
  if Supports(ASound, IMediaNativeSound, Native) then
    Result:=Native.BorrowNativeFrame;
end;

function ReferenceSound(const ABuffer: IMediaAudioBuffer): PAVFrame;
var
  Sound: IMediaSound;
  Native: IMediaNativeSound;
begin
  Sound:=OpenSound(ABuffer);
  if NOT Supports(Sound, IMediaNativeSound, Native) then
    // An application's own IMediaSound.
    Native:=CreateAudioCopy(Sound.CopyBytes, Sound.SampleCount, Sound.SampleRate, Sound.SampleFormat, Sound.ChannelLayout, Sound.Timestamp,
      Sound.StreamIndex, False) AS IMediaNativeSound;
  Result:=av_frame_clone(Native.BorrowNativeFrame);
  if NOT Assigned(Result) then
    raise EFFmpegMediaError.Create(mecDecode, 'Reference audio', 'Cannot retain samples');
end;

function NewSoundFrame(AFormat: TAVSampleFormat; const ALayout: TAVChannelLayout; ASampleRate, ASampleCount: Integer): PAVFrame;
begin
  Result:=av_frame_alloc;
  if Assigned(Result) then
  begin
    Result.format:=Ord(AFormat);
    Result.sample_rate:=ASampleRate;
    Result.nb_samples:=ASampleCount;
    if (av_channel_layout_copy(@Result.ch_layout, @ALayout) >= 0) AND (av_frame_get_buffer(Result, 0) >= 0) then
      Exit;
    av_frame_free(@Result);
  end;
  raise EFFmpegMediaError.Create(mecDecode, 'Allocate audio', 'Cannot allocate samples');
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
  if IsNamedYUV(APixelFormat) then
    Exit(CreateColorCopy(ABytes, AWidth, AHeight, AStride, APixelFormat, PictureColor(APixelFormat, Default(TMediaColorInfo)), ATimestamp, AStreamIndex,
      AFormatChanged));
  Result:=TMediaOwnedVideo.Create(ABytes, AWidth, AHeight, AStride, APixelFormat, ATimestamp, AStreamIndex, AFormatChanged);
end;

function CreateAudioCopy(const ABytes: TBytes; ASampleCount, ASampleRate: Integer; ASampleFormat: TMediaSampleFormat;
  const AChannelLayout: TMediaChannelLayout; const ATimestamp: TMediaTime; AStreamIndex: Integer;
  AFormatChanged: Boolean): IMediaAudioBuffer;
var
  Format: TAVSampleFormat;
  Layout: TAVChannelLayout;
  Frame: PAVFrame;
  Required: Int64;
begin
  AChannelLayout.Validate;
  if AStreamIndex < -1 then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Copy sample', 'Stream index must be -1 or nonnegative');
  if (ASampleCount <= 0) OR (ASampleRate < 8000) OR (ASampleRate > 384000) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Copy audio', 'Positive sample count and 8-384 kHz sample rate required');
  Format:=NativeSampleFormat(ASampleFormat, False);
  if Format = AV_SAMPLE_FMT_NONE then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Copy audio', 'An explicit supported sample format is required');
  Required:=Int64(ASampleCount) * AChannelLayout.Channels * av_get_bytes_per_sample(Format);
  if (Required > MEDIA_MAX_BUFFER_BYTES) OR (Required <> Length(ABytes)) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Copy audio', 'Buffer size mismatch or allocation limit exceeded');
  Layout:=NativeLayout(AChannelLayout);
  Frame:=nil;
  try
    Frame:=NewSoundFrame(Format, Layout, ASampleRate, ASampleCount);
    Move(ABytes[0], Frame.data[0]^, Length(ABytes));
    Result:=TMediaNativeSound.Create(Frame, AChannelLayout, ATimestamp, AStreamIndex, AFormatChanged);
  finally
    av_frame_free(@Frame);
    av_channel_layout_uninit(@Layout);
  end;
end;

function TMediaNativeVideo.BorrowNativeFrame: PAVFrame;
begin
  Result:=FFrame;
end;

function BorrowVideoFrame(const AFrame: IMediaVideoFrame): PAVFrame;
var
  Native: IMediaNativeVideo;
begin
  Result:=nil;
  if Supports(AFrame, IMediaNativeVideo, Native) then
    Result:=Native.BorrowNativeFrame;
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
  if IsNamedYUV(AFrame.PixelFormat) then
    Exit(CopyYUV(AFrame.CopyBytes, AFrame.Width, AFrame.Height, AFrame.Stride, AFrame.PixelFormat,
      PictureColor(AFrame.PixelFormat, Default(TMediaColorInfo))));

  BytesPerPixel:=RGBPixelBytes(AFrame.PixelFormat);
  if BytesPerPixel = 0 then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Reference video', 'A frame with a named pixel format is required');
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
  Result.format:=Ord(NativePixelFormat(AFrame.PixelFormat));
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
