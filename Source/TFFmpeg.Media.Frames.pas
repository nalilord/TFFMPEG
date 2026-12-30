unit TFFmpeg.Media.Frames;

interface

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  TFFmpeg.Media.Types;

const
  MEDIA_SPARE_BYTES = 64;

type
  IMediaSample = interface
    ['{F2BCC3E5-A62A-4B53-9755-A678FC756864}']
    function GetKind: TMediaKind;
    function GetStreamIndex: Integer;
    function GetTimestamp: TMediaTime;
    function GetDuration: TMediaTime;
    function GetFormatChanged: Boolean;
    function CopyBytes: TBytes;
    property Kind: TMediaKind read GetKind;
    property StreamIndex: Integer read GetStreamIndex;
    property Timestamp: TMediaTime read GetTimestamp;
    property Duration: TMediaTime read GetDuration;
    property FormatChanged: Boolean read GetFormatChanged;
  end;

  IMediaVideoFrame = interface(IMediaSample)
    ['{2F769B62-645F-4970-A51A-150747353916}']
    function GetWidth: Integer;
    function GetHeight: Integer;
    function GetStride: Integer;
    function GetPixelFormat: TMediaPixelFormat;
    property Width: Integer read GetWidth;
    property Height: Integer read GetHeight;
    property Stride: Integer read GetStride;
    property PixelFormat: TMediaPixelFormat read GetPixelFormat;
  end;

  IMediaAudioBuffer = interface(IMediaSample)
    ['{9D85B12C-AD52-4A84-BB44-F5E9F7620538}']
    function GetSampleCount: Integer;
    function GetSampleRate: Integer;
    function GetSampleFormat: TMediaSampleFormat;
    function GetChannelLayout: TMediaChannelLayout;
    property SampleCount: Integer read GetSampleCount;
    property SampleRate: Integer read GetSampleRate;
    property SampleFormat: TMediaSampleFormat read GetSampleFormat;
    property ChannelLayout: TMediaChannelLayout read GetChannelLayout;
  end;

  TMediaPlane = record
    Data: Pointer;
    // Bytes from one row to the next. Negative when the rows are stored bottom up;
    // Data is the top row in any case.
    Stride: Integer;
    // Bytes of a row that belong to the picture.
    RowBytes: Integer;
    Rows: Integer;
  end;

  // Where the pixels of a picture are. Describes memory without owning it.
  TMediaPicturePlanes = record
    PixelFormat: TMediaPixelFormat;
    Width: Integer;
    Height: Integer;
    Count: Integer;
    Planes: Array[0..3] of TMediaPlane;
    // For BorrowVideo: bytes after the end of every plane that may be read as well.
    SpareBytes: Integer;
    // Bytes of all rows including their padding.
    function Size: Int64;
  end;

  // Fill the active rows during this call. The destination owns all planes.
  TMediaFillPicture = procedure(const ADestination: TMediaPicturePlanes; AUserData: Pointer) of object;

  // A picture that can be read in place. Every frame of this library is one.
  IMediaPicture = interface(IMediaVideoFrame)
    ['{5E1C7A94-3B62-4D0F-A8E7-2C9D6F14B083}']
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
    // Valid as long as the picture is referenced, also after its reader or decoder
    // is gone. Only for reading: others may use the same memory.
    property Planes: TMediaPicturePlanes read GetPlanes;
    // FFmpeg's name, also for layouts that are mpfNative.
    property FormatName: String read GetFormatName;
    property Color: TMediaColorInfo read GetColor;
    property PixelAspect: TMediaRate read GetPixelAspect;
    property Scan: TMediaScan read GetScan;
    property Keyframe: Boolean read GetKeyframe;
    // Decoded from incomplete data.
    property Damaged: Boolean read GetDamaged;
    // Exact times in units of TimeBase. Pictures without ticks of their own count
    // microseconds, as Timestamp and Duration do.
    property TimeBase: TMediaRate read GetTimeBase;
    property PresentationTicks: TMediaOptionalInt64 read GetPresentationTicks;
    // Zero when unknown.
    property DurationTicks: Int64 read GetDurationTicks;
  end;

  // Where the samples of a buffer are. Packed samples are in one plane with the
  // channels taking turns, planar samples in one plane per channel.
  TMediaSoundPlanes = record
    SampleFormat: TMediaSampleFormat;
    Planar: Boolean;
    Channels: Integer;
    // Per channel.
    SampleCount: Integer;
    Count: Integer;
    // Bytes of samples in each plane.
    PlaneBytes: Integer;
    Planes: Array[0..MEDIA_MAX_CHANNELS - 1] of Pointer;
  end;

  // Sound that can be read in place. Every buffer of this library is one.
  // CopyBytes packs planar samples.
  IMediaSound = interface(IMediaAudioBuffer)
    ['{C7A0E3D4-51B8-4F29-96DE-08B3F47A2C15}']
    function GetPlanes: TMediaSoundPlanes;
    function GetPlanar: Boolean;
    function GetFollowsGap: Boolean;
    function GetDamaged: Boolean;
    function GetTimeBase: TMediaRate;
    function GetPresentationTicks: TMediaOptionalInt64;
    // Valid as long as the buffer is referenced. Only for reading.
    property Planes: TMediaSoundPlanes read GetPlanes;
    property Planar: Boolean read GetPlanar;
    // A converter found that the time jumps before this buffer.
    property FollowsGap: Boolean read GetFollowsGap;
    property Damaged: Boolean read GetDamaged;
    // Exact time in units of TimeBase; the length is SampleCount. Buffers without
    // ticks of their own count microseconds.
    property TimeBase: TMediaRate read GetTimeBase;
    property PresentationTicks: TMediaOptionalInt64 read GetPresentationTicks;
  end;

  // Gives lent memory back. May run on any thread, also one of a codec, and must
  // neither raise nor wait for the encoder or converter that held the picture.
  TMediaReleaseProc = procedure(AUserData: Pointer);

  TMediaFrames = class sealed
  public
    // Lends memory of the application without copying it. ARelease is called exactly
    // once, when nothing uses the picture any more; encoders hold pictures back, so
    // that is often later than the submission. Until then the pixels must not
    // change. Nothing is lent and ARelease not called when this raises. Rows may be
    // stored bottom up with negative strides. ADuration may be unknown; an unnamed
    // color is taken as CopyVideo does.
    // FFmpeg reads up to MEDIA_SPARE_BYTES past the end of a plane. Where that would
    // touch another memory page, the picture is copied after all and given back at
    // once, unless SpareBytes promises that reading there is safe.
    class function BorrowVideo(const APlanes: TMediaPicturePlanes; ARelease: TMediaReleaseProc; AUserData: Pointer;
      const ATimestamp, ADuration: TMediaTime; AStreamIndex: Integer = -1): IMediaPicture; overload; static;
    class function BorrowVideo(const APlanes: TMediaPicturePlanes; const AColor: TMediaColorInfo; ARelease: TMediaReleaseProc;
      AUserData: Pointer; const ATimestamp, ADuration: TMediaTime; AStreamIndex: Integer = -1): IMediaPicture; overload; static;
    // Same loan with the original clock and exact signed picture time. Zero duration means unknown.
    class function BorrowVideoTicks(const APlanes: TMediaPicturePlanes; const AColor: TMediaColorInfo; ARelease: TMediaReleaseProc;
      AUserData: Pointer; const ATimeBase: TMediaRate; ATicks, ADurationTicks: Int64; AStreamIndex: Integer = -1): IMediaPicture; static;
    // Copies only buffers of the application's own classes.
    class function Sound(const ABuffer: IMediaAudioBuffer): IMediaSound; static;
    // Duration given by the decoder in ASound.TimeBase, zero if absent. Compare
    // with SampleCount only on a 1/SampleRate clock. Does not change Duration.
    class function ReportedDurationTicks(const ASound: IMediaSound): Int64; static;
    // Copies only frames of the application's own classes.
    class function Picture(const AFrame: IMediaVideoFrame): IMediaPicture; static;
    // True for a PQ or HLG transfer on this picture. Reads only the tag.
    class function HasHDRTransfer(const APicture: IMediaPicture): Boolean; static;
    // True only when the backing storage also covers the last row's padding in
    // every plane. Cropped and foreign pictures can have only the visible bytes.
    // Read only. Hold APicture for the entire time the planes are in use.
    class function TryFullPlanes(const APicture: IMediaPicture; out APlanes: TMediaPicturePlanes): Boolean; static;
    // The planes of a picture in one block of memory, one after another. AData may
    // be nil to learn Size. Every row starts at a multiple of ARowAlignment bytes,
    // counted from the start; 1 packs the rows as CopyBytes does.
    class function Layout(APixelFormat: TMediaPixelFormat; AWidth, AHeight: Integer; AData: Pointer;
      ARowAlignment: Integer = 1): TMediaPicturePlanes; static;
    // Top-down packed RGB in any byte order, straight alpha; positive stride.
    // YUV formats take whole planes without padding, the stride of the first plane
    // and BT.601 color in limited range.
    class function CopyVideo(const ABytes: TBytes; AWidth, AHeight, AStride: Integer; APixelFormat: TMediaPixelFormat;
      const ATimestamp: TMediaTime; AStreamIndex: Integer = -1; AFormatChanged: Boolean = False): IMediaVideoFrame; overload; static;
    // YUV planes with their own color.
    class function CopyVideo(const ABytes: TBytes; AWidth, AHeight, AStride: Integer; APixelFormat: TMediaPixelFormat;
      const AColor: TMediaColorInfo; const ATimestamp: TMediaTime; AStreamIndex: Integer = -1;
      AFormatChanged: Boolean = False): IMediaVideoFrame; overload; static;
    // Packed native-endian PCM of any sample format, SampleCount is per channel, not byte count.
    class function CopyAudio(const ABytes: TBytes; ASampleCount, ASampleRate: Integer; ASampleFormat: TMediaSampleFormat;
      const AChannelLayout: TMediaChannelLayout; const ATimestamp: TMediaTime; AStreamIndex: Integer = -1;
      AFormatChanged: Boolean = False): IMediaAudioBuffer; static;
  end;

implementation

uses
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Internal.Pixels,
  TFFmpeg.Media.Internal.Frames;

function TMediaPicturePlanes.Size: Int64;
var
  I: Integer;
begin
  Result:=0;
  for I:=0 to Count - 1 do
    Inc(Result, Abs(Int64(Planes[I].Stride)) * Planes[I].Rows);
end;

class function TMediaFrames.HasHDRTransfer(const APicture: IMediaPicture): Boolean;
begin
  Result:=PictureHasHDRTransfer(APicture);
end;

class function TMediaFrames.TryFullPlanes(const APicture: IMediaPicture; out APlanes: TMediaPicturePlanes): Boolean;
begin
  Result:=FullPicturePlanes(APicture, APlanes);
end;

class function TMediaFrames.Picture(const AFrame: IMediaVideoFrame): IMediaPicture;
begin
  Result:=OpenPicture(AFrame);
end;

class function TMediaFrames.BorrowVideo(const APlanes: TMediaPicturePlanes; ARelease: TMediaReleaseProc; AUserData: Pointer;
  const ATimestamp, ADuration: TMediaTime; AStreamIndex: Integer): IMediaPicture;
begin
  Result:=BorrowPicture(APlanes, Default(TMediaColorInfo), ARelease, AUserData, ATimestamp, ADuration, AStreamIndex);
end;

class function TMediaFrames.BorrowVideo(const APlanes: TMediaPicturePlanes; const AColor: TMediaColorInfo; ARelease: TMediaReleaseProc;
  AUserData: Pointer; const ATimestamp, ADuration: TMediaTime; AStreamIndex: Integer): IMediaPicture;
begin
  Result:=BorrowPicture(APlanes, AColor, ARelease, AUserData, ATimestamp, ADuration, AStreamIndex);
end;

class function TMediaFrames.BorrowVideoTicks(const APlanes: TMediaPicturePlanes; const AColor: TMediaColorInfo; ARelease: TMediaReleaseProc;
  AUserData: Pointer; const ATimeBase: TMediaRate; ATicks, ADurationTicks: Int64; AStreamIndex: Integer): IMediaPicture;
begin
  Result:=BorrowPictureTicks(APlanes, AColor, ARelease, AUserData, ATimeBase, ATicks, ADurationTicks, AStreamIndex);
end;

class function TMediaFrames.ReportedDurationTicks(const ASound: IMediaSound): Int64;
begin
  Result:=SoundDurationTicks(ASound);
end;

class function TMediaFrames.Sound(const ABuffer: IMediaAudioBuffer): IMediaSound;
begin
  Result:=OpenSound(ABuffer);
end;

class function TMediaFrames.Layout(APixelFormat: TMediaPixelFormat; AWidth, AHeight: Integer; AData: Pointer;
  ARowAlignment: Integer): TMediaPicturePlanes;
begin
  Result:=LayOutPlanes(APixelFormat, AWidth, AHeight, AData, ARowAlignment);
end;

class function TMediaFrames.CopyVideo(const ABytes: TBytes; AWidth, AHeight, AStride: Integer; APixelFormat: TMediaPixelFormat;
  const ATimestamp: TMediaTime; AStreamIndex: Integer; AFormatChanged: Boolean): IMediaVideoFrame;
begin
  Result:=CreateVideoCopy(ABytes, AWidth, AHeight, AStride, APixelFormat, ATimestamp, AStreamIndex, AFormatChanged);
end;

class function TMediaFrames.CopyVideo(const ABytes: TBytes; AWidth, AHeight, AStride: Integer; APixelFormat: TMediaPixelFormat;
  const AColor: TMediaColorInfo; const ATimestamp: TMediaTime; AStreamIndex: Integer; AFormatChanged: Boolean): IMediaVideoFrame;
begin
  if NOT IsNamedYUV(APixelFormat) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Copy video', 'Color information requires a YUV format');
  Result:=CreateColorCopy(ABytes, AWidth, AHeight, AStride, APixelFormat, PictureColor(APixelFormat, AColor), ATimestamp, AStreamIndex, AFormatChanged);
end;

class function TMediaFrames.CopyAudio(const ABytes: TBytes; ASampleCount, ASampleRate: Integer; ASampleFormat: TMediaSampleFormat;
  const AChannelLayout: TMediaChannelLayout; const ATimestamp: TMediaTime; AStreamIndex: Integer;
  AFormatChanged: Boolean): IMediaAudioBuffer;
begin
  Result:=CreateAudioCopy(ABytes, ASampleCount, ASampleRate, ASampleFormat, AChannelLayout, ATimestamp, AStreamIndex, AFormatChanged);
end;

end.
