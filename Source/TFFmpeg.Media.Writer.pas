unit TFFmpeg.Media.Writer;

interface

uses
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Network,
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Images;

const
  MEDIA_AUTO_THREADS = -1;
  MEDIA_NO_BFRAMES = -1;

type
  TMediaWriterState = (mwsConfiguring, mwsWriting, mwsFinished, mwsAborted, mwsFailed);
  // Generated times count the pictures and sound samples. Preserved ones are kept to
  // the microsecond, without B-frames. A fixed rate keeps them too, but moves every
  // picture to the nearest tick of FrameRate; this suits B-frames and MPEG-2.
  TMediaWriterTiming = (mwtGenerate, mwtPreserve, mwtFixedRate);
  TMediaFrameIndices = Array of Int64;
  TMediaVideoCodec = (mvcH264, mvcHEVC, mvcAV1, mvcVP9, mvcVP8, mvcMPEG2, mvcMPEG4);
  TMediaAudioCodec = (macAAC, macMP3, macOpus, macVorbis, macFLAC, macPCM, macAC3, macEAC3, macMP2);
  // Automatic uses the software encoder. Hardware encoders are faster, need a
  // matching GPU and driver, and report mecUnsupported without them. mebHardware
  // tries them and falls back to software. Media Foundation is Windows' own
  // encoder, which FFmpeg by default runs in software.
  TMediaEncoderBackend = (mebAutomatic, mebNVENC, mebQuickSync, mebAMF, mebMediaFoundation, mebHardware);
  // Constant quality gives each picture the bits it needs. Equal levels look
  // similar across codecs; newer codecs usually need fewer bits for them.
  // mvqBitRate targets BitRate instead.
  TMediaVideoQuality = (mvqBitRate, mvqCompact, mvqBalanced, mvqHigh, mvqVeryHigh);

  TMediaVideoEncoding = record
  private
    FEnabled: Boolean;
    FEncoderName: String;
    FWidth: Integer;
    FHeight: Integer;
    FFrameRate: TMediaRate;
    FTimeBase: TMediaRate;
    FScan: TMediaScan;
    FPixelAspect: TMediaRate;
    FBitRate: Int64;
    FQuality: TMediaVideoQuality;
    FThreads: Integer;
    FKeyframeInterval: Integer;
    FBFrames: Integer;
    FOptions: TMediaOptions;
    FIntraFrames: TMediaFrameIndices;
    FClosedGOP: Boolean;
    FPixelFormat: TMediaPixelFormat;
    FColor: TMediaColorInfo;
    function GetOptions: TMediaOptions;
    procedure SetOptions(const AValue: TMediaOptions);
    function GetIntraFrames: TMediaFrameIndices;
    procedure SetIntraFrames(const AValue: TMediaFrameIndices);
  public
    // High constant quality where the encoder has quality levels, otherwise a
    // bitrate derived from the picture size and rate. mebHardware encodes a test
    // picture the first time it is used for a codec.
    class function Create(ACodec: TMediaVideoCodec; AWidth, AHeight: Integer; const AFrameRate: TMediaRate;
      ABackend: TMediaEncoderBackend = mebAutomatic): TMediaVideoEncoding; static;
    class function H264(AWidth, AHeight: Integer; const AFrameRate: TMediaRate): TMediaVideoEncoding; static;
    // High constant quality with automatic threading: libx265, libsvtav1, libvpx-vp9.
    class function HEVC(AWidth, AHeight: Integer; const AFrameRate: TMediaRate): TMediaVideoEncoding; static;
    class function AV1(AWidth, AHeight: Integer; const AFrameRate: TMediaRate): TMediaVideoEncoding; static;
    class function VP9(AWidth, AHeight: Integer; const AFrameRate: TMediaRate): TMediaVideoEncoding; static;
    // A standalone encoder takes its cadence from the codec and the caller.
    procedure ValidatePictureInput;
    property Enabled: Boolean read FEnabled write FEnabled;
    property EncoderName: String read FEncoderName write FEncoderName;
    property Width: Integer read FWidth write FWidth;
    property Height: Integer read FHeight write FHeight;
    property FrameRate: TMediaRate read FFrameRate write FFrameRate;
    // Unit of the encoded picture times with preserved timing, such as 1/90000.
    // Pictures with ticks of their own then keep them exactly. Unknown is one
    // microsecond, or 1/60000 for MPEG-4 Part 2.
    property TimeBase: TMediaRate read FTimeBase write FTimeBase;
    // Interlaced video for broadcast: libx264, mpeg2video and prores_ks, in heights
    // that are multiples of 4. FrameRate counts frames of two fields. A conversion
    // builds the fields itself and shows motion at twice FrameRate where the source
    // has it; pictures given to a writer or an encoder must contain both fields.
    property Scan: TMediaScan read FScan write FScan;
    // Unknown retains square pixels, preserving existing writer behavior.
    property PixelAspect: TMediaRate read FPixelAspect write FPixelAspect;
    // Zero derives it from the picture size and rate.
    property BitRate: Int64 read FBitRate write FBitRate;
    // Supported by libx264, libx265, libsvtav1, libaom-av1, libvpx-vp9 and, for
    // H.264 and HEVC, by NVENC, Quick Sync and AMF. Explicit encoder options for
    // the rate control, such as crf or qp, take precedence over the level.
    property Quality: TMediaVideoQuality read FQuality write FQuality;
    // Zero uses one encoder thread, MEDIA_AUTO_THREADS lets the encoder choose.
    property Threads: Integer read FThreads write FThreads;
    // Longest distance between keyframes in frames; zero keeps the encoder
    // default. Encoders may add keyframes at scene changes.
    property KeyframeInterval: Integer read FKeyframeInterval write FKeyframeInterval;
    // Longest run of B-frames; zero keeps the default, MEDIA_NO_BFRAMES disables
    // them. Preserved timestamps never use B-frames.
    property BFrames: Integer read FBFrames write FBFrames;
    property Options: TMediaOptions read GetOptions write SetOptions;
    // Sorted, distinct zero-based submission indices requesting intra pictures.
    // The encoder determines random-access semantics; inspect output when required.
    // Finish refuses a plan containing indices that were never submitted.
    property IntraFrames: TMediaFrameIndices read GetIntraFrames write SetIntraFrames;
    // Request independent groups through AV_CODEC_FLAG_CLOSED_GOP. False retains
    // encoder defaults; callers must inspect codec-specific output semantics.
    property ClosedGOP: Boolean read FClosedGOP write FClosedGOP;
    // Chroma resolution and bit depth of the encoded video. mpfUnknown is 8 bit
    // 4:2:0, which every player supports; mpfNative follows a converted source.
    property PixelFormat: TMediaPixelFormat read FPixelFormat write FPixelFormat;
    // Pictures are converted to this matrix and range. Primaries and transfer are
    // only written as labels. Empty means the source's color in a conversion and
    // BT.601 in limited range otherwise.
    property Color: TMediaColorInfo read FColor write FColor;
  end;

  TMediaAudioEncoding = record
  private
    FEnabled: Boolean;
    FEncoderName: String;
    FSampleRate: Integer;
    FChannels: Integer;
    FBitRate: Int64;
    FOptions: TMediaOptions;
    function GetOptions: TMediaOptions;
    procedure SetOptions(const AValue: TMediaOptions);
  public
    // Zero bitrate selects a common value for the codec and channel count.
    class function Create(ACodec: TMediaAudioCodec; ASampleRate: Integer = 48000; AChannels: Integer = 2;
      ABitRate: Int64 = 0): TMediaAudioEncoding; static;
    class function PCM(ASampleRate, AChannels: Integer): TMediaAudioEncoding; static;
    class function Opus(AChannels: Integer = 2; ABitRate: Int64 = 128000): TMediaAudioEncoding; static;
    class function AAC(ASampleRate: Integer = 48000; AChannels: Integer = 2; ABitRate: Int64 = 128000): TMediaAudioEncoding; static;
    class function MP3(ASampleRate: Integer = 48000; AChannels: Integer = 2; ABitRate: Int64 = 192000): TMediaAudioEncoding; static;
    // Lossless 16-bit.
    class function FLAC(ASampleRate, AChannels: Integer): TMediaAudioEncoding; static;
    property Enabled: Boolean read FEnabled write FEnabled;
    property EncoderName: String read FEncoderName write FEncoderName;
    property SampleRate: Integer read FSampleRate write FSampleRate;
    property Channels: Integer read FChannels write FChannels;
    property BitRate: Int64 read FBitRate write FBitRate;
    property Options: TMediaOptions read GetOptions write SetOptions;
  end;

  TMediaWriterSettings = record
  private
    FMuxerName: String;
    FVideo: TMediaVideoEncoding;
    FAudio: TMediaAudioEncoding;
    FOverwrite: Boolean;
    FTimeoutMilliseconds: Cardinal;
    FOptions: TMediaOptions;
    FMetadata: TMediaMetadata;
    FChapters: TMediaChapters;
    FTiming: TMediaWriterTiming;
    FNetwork: TMediaNetworkSettings;
    function GetChapters: TMediaChapters;
    procedure SetChapters(const AValue: TMediaChapters);
    function GetOptions: TMediaOptions;
    procedure SetOptions(const AValue: TMediaOptions);
    function GetMetadata: TMediaMetadata;
    procedure SetMetadata(const AValue: TMediaMetadata);
  public
    class function H264MP4(AWidth, AHeight: Integer; const AFrameRate: TMediaRate): TMediaWriterSettings; static;
    class function PCMWave(ASampleRate, AChannels: Integer): TMediaWriterSettings; static;
    class function OggOpus(AChannels: Integer = 2; ABitRate: Int64 = 128000): TMediaWriterSettings; static;
    class function MP3(ASampleRate: Integer = 48000; AChannels: Integer = 2; ABitRate: Int64 = 192000): TMediaWriterSettings; static;
    class function FLAC(ASampleRate, AChannels: Integer): TMediaWriterSettings; static;
    procedure Validate;
    property MuxerName: String read FMuxerName write FMuxerName;
    property Video: TMediaVideoEncoding read FVideo write FVideo;
    property Audio: TMediaAudioEncoding read FAudio write FAudio;
    property Overwrite: Boolean read FOverwrite write FOverwrite;
    property TimeoutMilliseconds: Cardinal read FTimeoutMilliseconds write FTimeoutMilliseconds;
    property Options: TMediaOptions read GetOptions write SetOptions;
    property Metadata: TMediaMetadata read GetMetadata write SetMetadata;
    // In MP4, MOV, Matroska, WebM, Ogg and MP3; other containers ignore them.
    property Chapters: TMediaChapters read GetChapters write SetChapters;
    property Timing: TMediaWriterTiming read FTiming write FTiming;
    // Once enabled, the destination is an address. Needs a container that can be
    // sent, usually MuxerName mpegts, or flv for rtmp; joining chooses it itself.
    property Network: TMediaNetworkSettings read FNetwork write FNetwork;
  end;

  // Thread-confined. Submission borrows immutable samples only for the call.
  // Generated timing starts at zero; the others require explicit presentation times.
  IMediaWriter = interface
    ['{96D8C656-057A-4999-B4DE-6E6B803C3777}']
    function GetState: TMediaWriterState;
    function GetVideoEncoderName: String;
    function GetAudioEncoderName: String;
    function GetVideoCodecName: String;
    function GetAudioCodecName: String;
    procedure Start;
    procedure SubmitVideo(const AFrame: IMediaVideoFrame);
    procedure SubmitAudio(const ABuffer: IMediaAudioBuffer);
    procedure Finish;
    procedure Abort;
    procedure SubmitVideoAt(const AFrame: IMediaVideoFrame; const ATimestamp, ADuration: TMediaTime);
    property State: TMediaWriterState read GetState;
    property VideoEncoderName: String read GetVideoEncoderName;
    property AudioEncoderName: String read GetAudioEncoderName;
    property VideoCodecName: String read GetVideoCodecName;
    property AudioCodecName: String read GetAudioCodecName;
  end;

  IMediaFrameWriter = interface(IMediaWriter)
    ['{9043CC0E-E764-4565-9713-87AF37674467}']
    // Generated timing. Accept packed or planar decoded sound, convert when
    // needed and count the output samples. Choose this input or SubmitAudio.
    procedure SubmitSound(const ASound: IMediaSound);
  end;

  TMediaWriter = class sealed
  public
    class function OpenFrames(const AFilename: String; const ASettings: TMediaWriterSettings;
      const AToken: IMediaCancellationToken = nil): IMediaFrameWriter; static;
    // Preflights all enabled encoders and reserves a sibling; header waits for Start/submission.
    class function OpenFile(const AFilename: String; const ASettings: TMediaWriterSettings;
      const AToken: IMediaCancellationToken = nil): IMediaWriter; static;
  end;

  TMediaSequenceImage = record
  private
    FFrame: IMediaVideoFrame;
    FFilename: String;
    FDuration: TMediaTime;
  public
    class function FromFrame(const AFrame: IMediaVideoFrame; const ADuration: TMediaTime): TMediaSequenceImage; static;
    class function FromFile(const AFilename: String; const ADuration: TMediaTime): TMediaSequenceImage; static;
    property Frame: IMediaVideoFrame read FFrame;
    property Filename: String read FFilename;
    property Duration: TMediaTime read FDuration;
  end;

  TMediaImageSequenceSettings = record
  private
    FWriter: TMediaWriterSettings;
    FFit: TMediaFit;
    FBackgroundRGB: Cardinal;
  public
    class function H264MP4(AWidth, AHeight: Integer; const AFrameRate: TMediaRate): TMediaImageSequenceSettings; static;
    property Writer: TMediaWriterSettings read FWriter write FWriter;
    property Fit: TMediaFit read FFit write FFit;
    property BackgroundRGB: Cardinal read FBackgroundRGB write FBackgroundRGB;
  end;

  TMediaImageSequenceResult = record
  private
    FFrameCount: Int64;
    FRequestedDuration: TMediaTime;
    FEncodedDuration: TMediaTime;
    FEncoderName: String;
  public
    property FrameCount: Int64 read FFrameCount;
    property RequestedDuration: TMediaTime read FRequestedDuration;
    property EncodedDuration: TMediaTime read FEncodedDuration;
    property EncoderName: String read FEncoderName;
  end;

  TMediaImageSequence = class sealed
  public
    // Floor cumulative duration to rational frame boundaries. A short item may
    // receive zero frames; total error stays below one frame, without item drift.
    class function WriteFile(const AFilename: String; const AImages: Array of TMediaSequenceImage;
      const ASettings: TMediaImageSequenceSettings; const AToken: IMediaCancellationToken = nil): TMediaImageSequenceResult; static;
  end;

implementation

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  TFFmpeg.Media.Capabilities,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Internal.Chapters,
  TFFmpeg.Media.Internal.Encoder,
  TFFmpeg.Media.Internal.Pixels,
  TFFmpeg.Media.Internal.Writer;

procedure ValidateName(const AName, ADescription: String);
begin
  if (AName = '') OR (Pos(#0, AName) > 0) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Writer settings', ADescription + ' requires an explicit name without NUL');
end;

procedure ValidateOptions(const AOptions: TMediaOptions; AScope: TMediaOptionScope);
var
  I, J: Integer;
begin
  for I:=0 to Length(AOptions) - 1 do
  begin
    ValidateName(AOptions[I].Key, 'Option');
    if (AOptions[I].Scope <> AScope) OR (Pos(#0, AOptions[I].Value) > 0) then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Writer settings', 'Invalid option scope or embedded NUL');
    for J:=0 to I - 1 do
      if AOptions[J].Key = AOptions[I].Key then
        raise EFFmpegMediaError.Create(mecInvalidSettings, 'Writer settings', 'Duplicate option: ' + AOptions[I].Key);
    if (AScope = mosEncoder) AND ((AOptions[I].Key = 'b') OR (AOptions[I].Key = 'ab') OR (AOptions[I].Key = 'ar') OR (AOptions[I].Key = 'ac') OR
      (AOptions[I].Key = 'r') OR (AOptions[I].Key = 's') OR (AOptions[I].Key = 'pix_fmt') OR (AOptions[I].Key = 'sample_fmt') OR
      (AOptions[I].Key = 'time_base') OR (AOptions[I].Key = 'channel_layout') OR (AOptions[I].Key = 'ch_layout') OR
      (AOptions[I].Key = 'pixel_format') OR (AOptions[I].Key = 'video_size') OR (AOptions[I].Key = 'flags')) then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Writer settings', 'Option conflicts with typed settings: ' + AOptions[I].Key);
  end;
end;

class function TMediaVideoEncoding.Create(ACodec: TMediaVideoCodec; AWidth, AHeight: Integer; const AFrameRate: TMediaRate;
  ABackend: TMediaEncoderBackend): TMediaVideoEncoding;
const
  SOFTWARE: Array[TMediaVideoCodec] of String = ('libx264', 'libx265', 'libsvtav1', 'libvpx-vp9', 'libvpx', 'mpeg2video', 'mpeg4');
  FAMILY: Array[TMediaVideoCodec] of String = ('h264', 'hevc', 'av1', 'vp9', 'vp8', 'mpeg2', 'mpeg4');
  SUFFIX: Array[TMediaEncoderBackend] of String = ('', '_nvenc', '_qsv', '_amf', '_mf', '');
begin
  if ABackend = mebHardware then
    ABackend:=TMediaCapabilities.HardwareBackend(ACodec);
  if ABackend = mebAutomatic then
    case ACodec of
      mvcAV1: Exit(AV1(AWidth, AHeight, AFrameRate));
      mvcVP9: Exit(VP9(AWidth, AHeight, AFrameRate));
    end;
  Result:=HEVC(AWidth, AHeight, AFrameRate);
  Result.FEncoderName:=SOFTWARE[ACodec];
  if ABackend <> mebAutomatic then
    Result.FEncoderName:=FAMILY[ACodec] + SUFFIX[ABackend];
  if HasQualityLevels(Result.FEncoderName) then
    Exit;
  // These old encoders thread by cutting pictures into slices, at a quality cost.
  if ACodec IN [mvcMPEG2, mvcMPEG4] then
    Result.FThreads:=0;
  Result.FQuality:=mvqBitRate;
  Result.FBitRate:=0;
  if (AWidth > 0) AND (AHeight > 0) then
    Result.FBitRate:=DefaultVideoBitRate(Result.FEncoderName, AWidth, AHeight, AFrameRate);
end;

class function TMediaVideoEncoding.H264(AWidth, AHeight: Integer; const AFrameRate: TMediaRate): TMediaVideoEncoding;
begin
  Result:=Default(TMediaVideoEncoding);
  Result.FEnabled:=True;
  Result.FEncoderName:='libx264';
  Result.FWidth:=AWidth;
  Result.FHeight:=AHeight;
  Result.FFrameRate:=AFrameRate;
  Result.FBitRate:=2000000;
end;

class function TMediaVideoEncoding.HEVC(AWidth, AHeight: Integer; const AFrameRate: TMediaRate): TMediaVideoEncoding;
begin
  Result:=H264(AWidth, AHeight, AFrameRate);
  Result.FEncoderName:='libx265';
  Result.FQuality:=mvqHigh;
  Result.FThreads:=MEDIA_AUTO_THREADS;
end;

class function TMediaVideoEncoding.AV1(AWidth, AHeight: Integer; const AFrameRate: TMediaRate): TMediaVideoEncoding;
begin
  Result:=HEVC(AWidth, AHeight, AFrameRate);
  Result.FEncoderName:='libsvtav1';
end;

class function TMediaVideoEncoding.VP9(AWidth, AHeight: Integer; const AFrameRate: TMediaRate): TMediaVideoEncoding;
begin
  Result:=HEVC(AWidth, AHeight, AFrameRate);
  Result.FEncoderName:='libvpx-vp9';
  // libvpx defaults to a very slow mode that hardly uses more than one core.
  SetLength(Result.FOptions, 2);
  Result.FOptions[0]:=TMediaOption.Create(mosEncoder, 'cpu-used', '3');
  Result.FOptions[1]:=TMediaOption.Create(mosEncoder, 'row-mt', '1');
end;

function TMediaVideoEncoding.GetOptions: TMediaOptions;
begin
  Result:=Copy(FOptions);
end;

procedure TMediaVideoEncoding.SetOptions(const AValue: TMediaOptions);
begin
  FOptions:=Copy(AValue);
end;

function TMediaVideoEncoding.GetIntraFrames: TMediaFrameIndices;
begin
  Result:=Copy(FIntraFrames);
end;

procedure TMediaVideoEncoding.SetIntraFrames(const AValue: TMediaFrameIndices);
begin
  FIntraFrames:=Copy(AValue);
end;

class function TMediaAudioEncoding.Create(ACodec: TMediaAudioCodec; ASampleRate, AChannels: Integer; ABitRate: Int64): TMediaAudioEncoding;
const
  NAMES: Array[TMediaAudioCodec] of String = ('aac', 'libmp3lame', 'libopus', 'libvorbis', 'flac', 'pcm_s16le', 'ac3', 'eac3', 'mp2');
  STEREO_RATES: Array[TMediaAudioCodec] of Integer = (128000, 192000, 128000, 128000, 0, 0, 192000, 192000, 192000);
begin
  Result:=PCM(ASampleRate, AChannels);
  Result.FEncoderName:=NAMES[ACodec];
  Result.FBitRate:=ABitRate;
  if ABitRate = 0 then
    Result.FBitRate:=STEREO_RATES[ACodec];
  if (ABitRate = 0) AND (AChannels = 1) then
    Result.FBitRate:=STEREO_RATES[ACodec] DIV 2;
end;

class function TMediaAudioEncoding.PCM(ASampleRate, AChannels: Integer): TMediaAudioEncoding;
begin
  Result:=Default(TMediaAudioEncoding);
  Result.FEnabled:=True;
  Result.FEncoderName:='pcm_s16le';
  Result.FSampleRate:=ASampleRate;
  Result.FChannels:=AChannels;
end;

class function TMediaAudioEncoding.Opus(AChannels: Integer; ABitRate: Int64): TMediaAudioEncoding;
begin
  Result:=PCM(48000, AChannels);
  Result.FEncoderName:='libopus';
  Result.FBitRate:=ABitRate;
end;

class function TMediaAudioEncoding.AAC(ASampleRate, AChannels: Integer; ABitRate: Int64): TMediaAudioEncoding;
begin
  Result:=PCM(ASampleRate, AChannels);
  Result.FEncoderName:='aac';
  Result.FBitRate:=ABitRate;
end;

class function TMediaAudioEncoding.MP3(ASampleRate, AChannels: Integer; ABitRate: Int64): TMediaAudioEncoding;
begin
  Result:=PCM(ASampleRate, AChannels);
  Result.FEncoderName:='libmp3lame';
  Result.FBitRate:=ABitRate;
end;

class function TMediaAudioEncoding.FLAC(ASampleRate, AChannels: Integer): TMediaAudioEncoding;
begin
  Result:=PCM(ASampleRate, AChannels);
  Result.FEncoderName:='flac';
end;

function TMediaAudioEncoding.GetOptions: TMediaOptions;
begin
  Result:=Copy(FOptions);
end;

procedure TMediaAudioEncoding.SetOptions(const AValue: TMediaOptions);
begin
  FOptions:=Copy(AValue);
end;

class function TMediaWriterSettings.H264MP4(AWidth, AHeight: Integer; const AFrameRate: TMediaRate): TMediaWriterSettings;
begin
  Result:=Default(TMediaWriterSettings);
  Result.FMuxerName:='mp4';
  Result.FVideo:=TMediaVideoEncoding.H264(AWidth, AHeight, AFrameRate);
end;

class function TMediaWriterSettings.PCMWave(ASampleRate, AChannels: Integer): TMediaWriterSettings;
begin
  Result:=Default(TMediaWriterSettings);
  Result.FMuxerName:='wav';
  Result.FAudio:=TMediaAudioEncoding.PCM(ASampleRate, AChannels);
end;

class function TMediaWriterSettings.OggOpus(AChannels: Integer; ABitRate: Int64): TMediaWriterSettings;
begin
  Result:=Default(TMediaWriterSettings);
  // FFmpeg's opus muxer is the dedicated Ogg/Opus container writer. Its codec
  // support is queryable before IO, unlike the generic ogg muxer's extra codecs.
  Result.FMuxerName:='opus';
  Result.FAudio:=TMediaAudioEncoding.Opus(AChannels, ABitRate);
end;

class function TMediaWriterSettings.MP3(ASampleRate, AChannels: Integer; ABitRate: Int64): TMediaWriterSettings;
begin
  Result:=Default(TMediaWriterSettings);
  Result.FMuxerName:='mp3';
  Result.FAudio:=TMediaAudioEncoding.MP3(ASampleRate, AChannels, ABitRate);
end;

class function TMediaWriterSettings.FLAC(ASampleRate, AChannels: Integer): TMediaWriterSettings;
begin
  Result:=Default(TMediaWriterSettings);
  Result.FMuxerName:='flac';
  Result.FAudio:=TMediaAudioEncoding.FLAC(ASampleRate, AChannels);
end;

function TMediaWriterSettings.GetOptions: TMediaOptions;
begin
  Result:=Copy(FOptions);
end;

procedure TMediaWriterSettings.SetOptions(const AValue: TMediaOptions);
begin
  FOptions:=Copy(AValue);
end;

function TMediaWriterSettings.GetChapters: TMediaChapters;
begin
  Result:=Copy(FChapters);
end;

procedure TMediaWriterSettings.SetChapters(const AValue: TMediaChapters);
begin
  FChapters:=Copy(AValue);
end;

function TMediaWriterSettings.GetMetadata: TMediaMetadata;
begin
  Result:=Copy(FMetadata);
end;

procedure TMediaWriterSettings.SetMetadata(const AValue: TMediaMetadata);
begin
  FMetadata:=Copy(AValue);
end;

procedure ValidateVideoSettings(const FVideo: TMediaVideoEncoding; FTiming: TMediaWriterTiming; AForWriter: Boolean);
var
  I: Integer;
begin
  ValidateName(FVideo.EncoderName, 'Video encoder');
  if (FVideo.Width < 2) OR (FVideo.Height < 2) OR (Int64(FVideo.Width) * FVideo.Height > MEDIA_MAX_PIXELS) OR
    ((FVideo.Width MOD 2) <> 0) OR ((FVideo.Height MOD 2) <> 0) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Writer settings', 'YUV420 output requires positive even dimensions within 64 million pixels');
  if NOT FVideo.FrameRate.Known OR (AForWriter AND (FVideo.FrameRate.Value > 240)) OR
    ((FVideo.Quality = mvqBitRate) AND ((FVideo.BitRate < 0) OR (FVideo.BitRate > 1000000000))) then
  begin
    if AForWriter then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Writer settings', 'Video requires a known rate up to 240 fps and bitrate up to 1000000000 bits/s');
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Picture settings', 'A known rate and bitrate up to 1000000000 bits/s are required');
  end;
  if (FVideo.Quality < Low(TMediaVideoQuality)) OR (FVideo.Quality > High(TMediaVideoQuality)) OR
    (FVideo.Threads < MEDIA_AUTO_THREADS) OR (FVideo.Threads > 64) OR
    (FVideo.KeyframeInterval < 0) OR (FVideo.BFrames < MEDIA_NO_BFRAMES) OR (FVideo.BFrames > 16) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Writer settings', 'Video requires a known quality level, at most 64 threads, a nonnegative keyframe interval and at most 16 B-frames');
  if (FVideo.Scan < Low(TMediaScan)) OR (FVideo.Scan > High(TMediaScan)) OR
    ((FVideo.Scan IN [mscTopFieldFirst, mscBottomFieldFirst]) AND ((FVideo.Height MOD 4) <> 0)) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Writer settings', 'Interlaced video requires a height that is a multiple of 4');
  if FVideo.TimeBase.Known AND ((FTiming <> mwtPreserve) OR (FVideo.TimeBase.Numerator < 1) OR (AForWriter AND (FVideo.TimeBase.Value > 1))) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Writer settings', 'A time base of at most one second belongs to preserved timing');
  if RGBPixelBytes(FVideo.PixelFormat) > 0 then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Writer settings', 'Video is encoded in a YUV pixel format');
  NativeColor(FVideo.Color);
  ValidateOptions(FVideo.Options, mosEncoder);
  for I:=0 to Length(FVideo.FIntraFrames) - 1 do
  begin
    if FVideo.FIntraFrames[I] < 0 then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Writer settings', 'Intra-frame indices must be nonnegative');
    if I > 0 then
      if FVideo.FIntraFrames[I] <= FVideo.FIntraFrames[I - 1] then
        raise EFFmpegMediaError.Create(mecInvalidSettings, 'Writer settings', 'Intra-frame indices must be sorted and distinct');
  end;
end;

procedure TMediaVideoEncoding.ValidatePictureInput;
begin
  if NOT Enabled then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Picture settings', 'Enable the video stream');
  ValidateVideoSettings(Self, mwtPreserve, False);
end;

procedure TMediaWriterSettings.Validate;
var
  I, J: Integer;
begin
  ValidateChapters(FChapters);
  ValidateName(FMuxerName, 'Muxer');
  if NOT (FTiming IN [mwtGenerate, mwtPreserve, mwtFixedRate]) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Writer settings', 'Unsupported timestamp policy');
  if NOT FVideo.Enabled AND NOT FAudio.Enabled then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Writer settings', 'Enable at least one stream');
  if FVideo.Enabled then
    ValidateVideoSettings(FVideo, FTiming, True);
  if NOT FVideo.Enabled AND (Length(FVideo.FIntraFrames) <> 0) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Writer settings', 'Intra-frame indices require an enabled video stream');
  if FAudio.Enabled then
  begin
    ValidateName(FAudio.EncoderName, 'Audio encoder');
    if (FAudio.SampleRate < 8000) OR (FAudio.SampleRate > 192000) OR (FAudio.Channels < 1) OR (FAudio.Channels > 2) OR
      (FAudio.BitRate < 0) OR (FAudio.BitRate > 1000000000) then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Writer settings', 'Audio requires 8-192 kHz, mono/stereo and bitrate in bits/s (zero selects encoder default)');
    ValidateOptions(FAudio.Options, mosEncoder);
  end;
  FNetwork.Validate;
  ValidateOptions(FOptions, mosMuxer);
  if FTiming = mwtPreserve then
    for I:=0 to Length(FOptions) - 1 do
      if SameText(FOptions[I].Key, 'avoid_negative_ts') then
        raise EFFmpegMediaError.Create(mecInvalidSettings, 'Writer settings', 'avoid_negative_ts conflicts with timestamp preservation');
  for I:=0 to Length(FMetadata) - 1 do
  begin
    ValidateName(FMetadata[I].Key, 'Metadata');
    if Pos(#0, FMetadata[I].Value) > 0 then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Writer settings', 'Metadata value contains NUL');
    for J:=0 to I - 1 do
      if SameText(FMetadata[J].Key, FMetadata[I].Key) then
        raise EFFmpegMediaError.Create(mecInvalidSettings, 'Writer settings', 'Duplicate metadata key: ' + FMetadata[I].Key);
  end;
end;

class function TMediaWriter.OpenFrames(const AFilename: String; const ASettings: TMediaWriterSettings;
  const AToken: IMediaCancellationToken): IMediaFrameWriter;
begin
  Result:=OpenMediaOutput(AFilename, ASettings, AToken) AS IMediaFrameWriter;
end;

class function TMediaWriter.OpenFile(const AFilename: String; const ASettings: TMediaWriterSettings;
  const AToken: IMediaCancellationToken): IMediaWriter;
begin
  Result:=OpenMediaOutput(AFilename, ASettings, AToken);
end;

class function TMediaSequenceImage.FromFrame(const AFrame: IMediaVideoFrame; const ADuration: TMediaTime): TMediaSequenceImage;
begin
  Result:=Default(TMediaSequenceImage);
  Result.FFrame:=AFrame;
  Result.FDuration:=ADuration;
end;

class function TMediaSequenceImage.FromFile(const AFilename: String; const ADuration: TMediaTime): TMediaSequenceImage;
begin
  Result:=Default(TMediaSequenceImage);
  Result.FFilename:=AFilename;
  Result.FDuration:=ADuration;
end;

class function TMediaImageSequenceSettings.H264MP4(AWidth, AHeight: Integer; const AFrameRate: TMediaRate): TMediaImageSequenceSettings;
begin
  Result:=Default(TMediaImageSequenceSettings);
  Result.FWriter:=TMediaWriterSettings.H264MP4(AWidth, AHeight, AFrameRate);
  Result.FFit:=mfFit;
end;

class function TMediaImageSequence.WriteFile(const AFilename: String; const AImages: Array of TMediaSequenceImage;
  const ASettings: TMediaImageSequenceSettings; const AToken: IMediaCancellationToken): TMediaImageSequenceResult;
var
  Writer: IMediaWriter;
  Frame: IMediaVideoFrame;
  Settings: TMediaImageSettings;
  Total: TMediaTime;
  TimeBase: TMediaRate;
  Boundary, Submitted: Int64;
  I: Integer;
begin
  Result:=Default(TMediaImageSequenceResult);
  ASettings.Writer.Validate;
  if NOT ASettings.Writer.Video.Enabled OR ASettings.Writer.Audio.Enabled OR (Length(AImages) = 0) OR
    (ASettings.Writer.Timing <> mwtGenerate) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Image sequence', 'A generated video-only writer and at least one image are required');
  Settings:=TMediaImageSettings.Default;
  Settings.Width:=ASettings.Writer.Video.Width;
  Settings.Height:=ASettings.Writer.Video.Height;
  Settings.Fit:=ASettings.Fit;
  Settings.BackgroundRGB:=ASettings.BackgroundRGB;
  Settings.TimeoutMilliseconds:=ASettings.Writer.TimeoutMilliseconds;
  Settings.Validate;
  TimeBase:=TMediaRate.Create(ASettings.Writer.Video.FrameRate.Denominator, ASettings.Writer.Video.FrameRate.Numerator);
  Total:=TMediaTime.FromMicroseconds(0);
  for I:=0 to Length(AImages) - 1 do
  begin
    if NOT AImages[I].Duration.Valid OR (AImages[I].Duration.Microseconds <= 0) OR
      (NOT Assigned(AImages[I].Frame) AND (AImages[I].Filename = '')) then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Image sequence', 'Every image requires a source and positive known duration');
    Total:=Total.Add(AImages[I].Duration);
  end;
  Result.FRequestedDuration:=Total;
  Result.FFrameCount:=Total.ToTicks(TimeBase);
  if Result.FFrameCount < 1 then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Image sequence', 'Total duration is shorter than one output frame');
  // Validate conversion/overflow before creating any output.
  Result.FEncodedDuration:=TMediaTime.FromTicks(Result.FFrameCount, TimeBase);
  Writer:=TMediaWriter.OpenFile(AFilename, ASettings.Writer, AToken);
  try
    Result.FEncoderName:=Writer.VideoEncoderName;
    Total:=TMediaTime.FromMicroseconds(0);
    Submitted:=0;
    for I:=0 to Length(AImages) - 1 do
    begin
      if Assigned(AToken) then
        AToken.ThrowIfCancellationRequested('Image sequence');
      Total:=Total.Add(AImages[I].Duration);
      Boundary:=Total.ToTicks(TimeBase);
      if Boundary = Submitted then
        Continue;
      if Assigned(AImages[I].Frame) then
        Frame:=TMediaImages.Render(AImages[I].Frame, Settings, AToken)
      else
        Frame:=TMediaImages.LoadFile(AImages[I].Filename, Settings, AToken);
      while Submitted < Boundary do
      begin
        Writer.SubmitVideo(Frame);
        Inc(Submitted);
      end;
      Frame:=nil;
    end;
    Writer.Finish;
  finally
    Writer.Abort;
  end;
end;

end.
