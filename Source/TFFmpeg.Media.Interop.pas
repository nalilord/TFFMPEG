unit TFFmpeg.Media.Interop;

// For applications that also call FFmpeg themselves. Unlike the other public
// units this one names native types and so depends on FFmpeg's binary interface.

interface

uses
  libavcodec_codec_par,
  libavcodec_packet,
  libavutil_frame,
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Packets;

type
  TMediaInterop = class sealed
  public
    // A new reference to the same pixels, with the picture's ticks and time base.
    // Free it with av_frame_free, and do not write to the pixels: call
    // av_frame_make_writable first.
    class function ReferenceFrame(const AFrame: IMediaVideoFrame): PAVFrame; static;
    // Takes its own reference to a video frame, which stays the caller's. Pixels
    // that are not reference-counted are copied. ATimeBase is the unit of its times.
    class function ShareFrame(AFrame: PAVFrame; const ATimeBase: TMediaRate; AStreamIndex: Integer = -1): IMediaPicture; static;
    // The same for sound. The time base of its times is the buffer's.
    class function ReferenceSound(const ABuffer: IMediaAudioBuffer): PAVFrame; static;
    class function ShareSound(AFrame: PAVFrame; const ATimeBase: TMediaRate; AStreamIndex: Integer = -1): IMediaSound; static;
    // Take a reference-counted audio frame with the caller's presentation ticks.
    // Success clears AFrame. On error the caller still owns it. The native
    // duration, when present, must already be in units of ATimeBase.
    class function AdoptSound(var AFrame: PAVFrame; const ATicks: TMediaOptionalInt64; const ATimeBase: TMediaRate;
      AStreamIndex: Integer = -1): IMediaSound; static;
    // A new reference; free it with av_packet_free. Times are in units of the
    // packet format's time base.
    class function ReferencePacket(const APacket: IMediaPacket): PAVPacket; static;
    // Takes its own reference; the packet stays the caller's.
    class function SharePacket(APacket: PAVPacket; const AFormat: IMediaTrackFormat): IMediaPacket; static;
    // A copy; free it with avcodec_parameters_free.
    class function CopyParameters(const AFormat: IMediaTrackFormat): PAVCodecParameters; static;
    // Copies the parameters, so that the format outlives their owner.
    class function TrackFormat(AParameters: PAVCodecParameters; const ATimeBase, AFrameRate: TMediaRate): IMediaTrackFormat; static;
  end;

implementation

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  libavutil,
  libavutil_rational,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Internal.Frames,
  TFFmpeg.Media.Internal.Packets,
  TFFmpeg.Media.Internal.Samples;

function FrameTicks(AFrame: PAVFrame): TMediaOptionalInt64;
begin
  Result:=TMediaOptionalInt64.Unknown;
  if AFrame.pts <> AV_NOPTS_VALUE then
    Result:=TMediaOptionalInt64.Create(AFrame.pts)
  else
  if AFrame.best_effort_timestamp <> AV_NOPTS_VALUE then
    Result:=TMediaOptionalInt64.Create(AFrame.best_effort_timestamp, True);
end;

class function TMediaInterop.ReferenceFrame(const AFrame: IMediaVideoFrame): PAVFrame;
var
  Picture: IMediaPicture;
  Borrowed: PAVFrame;
  Backing: TBytes;
begin
  Picture:=TMediaFrames.Picture(AFrame);
  Borrowed:=ReferenceVideo(Picture, Backing);
  try
    // Copies pixels that are only borrowed from Backing.
    Result:=av_frame_clone(Borrowed);
  finally
    av_frame_free(@Borrowed);
  end;
  if NOT Assigned(Result) then
    raise EFFmpegMediaError.Create(mecDecode, 'Reference frame', 'Cannot retain picture');
  Result.time_base:=NativeRate(Picture.TimeBase);
  Result.pts:=AV_NOPTS_VALUE;
  if Picture.PresentationTicks.Known then
    Result.pts:=Picture.PresentationTicks.Value;
  Result.best_effort_timestamp:=Result.pts;
  Result.duration:=Picture.DurationTicks;
end;

class function TMediaInterop.ShareFrame(AFrame: PAVFrame; const ATimeBase: TMediaRate; AStreamIndex: Integer): IMediaPicture;
var
  Frame: PAVFrame;
begin
  if NOT Assigned(AFrame) OR (AFrame.width < 1) OR (AFrame.height < 1) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Share frame', 'A video frame is required');
  Frame:=av_frame_clone(AFrame);
  if NOT Assigned(Frame) then
    raise EFFmpegMediaError.Create(mecDecode, 'Share frame', 'Cannot retain picture');
  try
    Result:=TakePicture(Frame, FrameTicks(AFrame), AFrame.duration, ATimeBase, AStreamIndex, False);
  finally
    av_frame_free(@Frame);
  end;
end;

class function TMediaInterop.ReferenceSound(const ABuffer: IMediaAudioBuffer): PAVFrame;
var
  Sound: IMediaSound;
begin
  Sound:=TMediaFrames.Sound(ABuffer);
  Result:=TFFmpeg.Media.Internal.Frames.ReferenceSound(Sound);
  Result.time_base:=NativeRate(Sound.TimeBase);
  Result.pts:=AV_NOPTS_VALUE;
  if Sound.PresentationTicks.Known then
    Result.pts:=Sound.PresentationTicks.Value;
  Result.best_effort_timestamp:=Result.pts;
end;

class function TMediaInterop.ShareSound(AFrame: PAVFrame; const ATimeBase: TMediaRate; AStreamIndex: Integer): IMediaSound;
var
  Frame: PAVFrame;
begin
  if NOT Assigned(AFrame) OR (AFrame.nb_samples < 1) OR (AFrame.sample_rate < 1) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Share sound', 'An audio frame is required');
  Frame:=av_frame_clone(AFrame);
  if NOT Assigned(Frame) then
    raise EFFmpegMediaError.Create(mecDecode, 'Share sound', 'Cannot retain samples');
  try
    Result:=TakeSound(Frame, PublicLayout(AFrame.ch_layout), FrameTicks(AFrame), ATimeBase, AStreamIndex, False, False);
  finally
    av_frame_free(@Frame);
  end;
end;

class function TMediaInterop.AdoptSound(var AFrame: PAVFrame; const ATicks: TMediaOptionalInt64; const ATimeBase: TMediaRate;
  AStreamIndex: Integer): IMediaSound;
begin
  if NOT Assigned(AFrame) OR (AFrame.nb_samples < 1) OR (AFrame.sample_rate < 1) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Adopt sound', 'An audio frame is required');
  Result:=TakeSound(AFrame, PublicLayout(AFrame.ch_layout), ATicks, ATimeBase, AStreamIndex, False, False, AFrame.duration);
end;

class function TMediaInterop.ReferencePacket(const APacket: IMediaPacket): PAVPacket;
begin
  Result:=TFFmpeg.Media.Internal.Packets.ReferencePacket(APacket);
  Result.time_base:=NativeRate(APacket.Format.TimeBase);
end;

class function TMediaInterop.SharePacket(APacket: PAVPacket; const AFormat: IMediaTrackFormat): IMediaPacket;
begin
  if NOT Assigned(APacket) OR NOT Assigned(AFormat) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Share packet', 'A packet and its format are required');
  Result:=WrapPacket(APacket, AFormat, APacket.stream_index);
end;

class function TMediaInterop.CopyParameters(const AFormat: IMediaTrackFormat): PAVCodecParameters;
begin
  Result:=TFFmpeg.Media.Internal.Packets.CopyParameters(AFormat);
end;

class function TMediaInterop.TrackFormat(AParameters: PAVCodecParameters; const ATimeBase, AFrameRate: TMediaRate): IMediaTrackFormat;
begin
  if NOT Assigned(AParameters) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Track format', 'Codec parameters are required');
  Result:=WrapTrackFormat(AParameters, NativeRate(ATimeBase), NativeRate(AFrameRate));
end;

end.
