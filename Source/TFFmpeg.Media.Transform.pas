unit TFFmpeg.Media.Transform;

interface

uses
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Frames;

type
  // Area averages when making pictures smaller. The others are in order of speed.
  TMediaScaling = (mslArea, mslBilinear, mslBicubic, mslLanczos);

  // One idle software tone mapper, reusable by successive converters.
  // Active converters always have exclusive use of their own context.
  IMediaToneMapCache = interface
    ['{6653A47F-EFEC-4CAD-81C8-5658ABD5595D}']
    function HasIdleContext: Boolean;
    procedure Clear;
  end;

  TMediaVideoConverterSettings = record
  private
    FWidth: Integer;
    FHeight: Integer;
    FPixelFormat: TMediaPixelFormat;
    FScaling: TMediaScaling;
    FColor: TMediaColorInfo;
    FThreads: Integer;
    FDirectRows: Boolean;
    FToneMapToSDR: Boolean;
    FToneMapCache: IMediaToneMapCache;
  public
    // Zero keeps the size of each picture.
    class function Create(APixelFormat: TMediaPixelFormat; AWidth: Integer = 0; AHeight: Integer = 0): TMediaVideoConverterSettings; static;
    procedure Validate;
    property Width: Integer read FWidth write FWidth;
    property Height: Integer read FHeight write FHeight;
    // mpfNative keeps the layout of each picture.
    property PixelFormat: TMediaPixelFormat read FPixelFormat write FPixelFormat;
    property Scaling: TMediaScaling read FScaling write FScaling;
    // Matrix and range of YUV output. Empty names keep those of YUV pictures and
    // give BT.601 in limited range from RGB; gray becomes full range. Primaries and transfer are not
    // converted unless ToneMapToSDR applies. Otherwise they only label pictures without their own.
    property Color: TMediaColorInfo read FColor write FColor;
    // Threads that share the work on one picture. One, the default, stays on the
    // calling thread; zero uses all processors. Worth it for 4K, mostly not for
    // small pictures. A change of the matrix always takes one.
    property Threads: Integer read FThreads write FThreads;
    // ConvertInto may write the padding up to the next 64-byte row boundary,
    // including the last row. Supply that much writable storage in every stride.
    // Reject scaling into shorter rows instead of using a temporary picture.
    property DirectRows: Boolean read FDirectRows write FDirectRows;
    // Explicit display conversion for tagged BT.2020 non-constant luminance
    // YUV with PQ or HLG transfer. The output must be packed RGB. It uses
    // full range, BT.709 primaries and transfer. SDR pictures are unaffected.
    property ToneMapToSDR: Boolean read FToneMapToSDR write FToneMapToSDR;
    // Optional. Reuse setup across seeks or short clips. Does not enable conversion.
    property ToneMapCache: IMediaToneMapCache read FToneMapCache write FToneMapCache;
  end;

  // Changes size, layout and color matrix of any number of pictures. Pictures are
  // stretched to the size; PixelAspect tells the shape that results. Thread-confined.
  IMediaVideoConverter = interface
    ['{B2D97A41-6E0C-4C58-8F13-7A4E5B9D2C60}']
    // A picture that already fits is returned itself, without a copy.
    function Convert(const AFrame: IMediaVideoFrame): IMediaPicture;
    // Writes into memory of the caller, whose size and layout replace those of the
    // settings. By default padding remains untouched. FFmpeg
    // writes there directly when every row has a multiple of 64 bytes, such as
    // 1920 BGRA pixels. Other scaled pictures are copied once unless DirectRows
    // is enabled. Input and output must be disjoint.
    procedure ConvertInto(const AFrame: IMediaVideoFrame; const ATarget: TMediaPicturePlanes);
  end;

  // Fixed PCM layout for applications that own the sample clock and buffers.
  TMediaAudioFormat = record
  private
    FSampleFormat: TMediaSampleFormat;
    FSampleRate: Integer;
    FChannelLayout: TMediaChannelLayout;
    FPlanar: Boolean;
  public
    class function Create(ASampleFormat: TMediaSampleFormat; ASampleRate: Integer; const AChannelLayout: TMediaChannelLayout;
      APlanar: Boolean = False): TMediaAudioFormat; static;
    procedure Validate;
    // Describes one buffer. Supply the plane addresses after calling this.
    function Planes(ASampleCount: Integer): TMediaSoundPlanes;
    property SampleFormat: TMediaSampleFormat read FSampleFormat;
    property SampleRate: Integer read FSampleRate;
    property ChannelLayout: TMediaChannelLayout read FChannelLayout;
    property Planar: Boolean read FPlanar;
  end;

  // One continuous run, on one thread. Plane addresses are borrowed only during
  // the call. Counts and capacities are in samples per channel. No blocking or
  // timestamp correction. The caller advances its clock by the returned count.
  IMediaAudioResampler = interface
    ['{CC2AF957-70E6-498B-A67B-A42F5666AC61}']
    // Upper bound for the next call. Use zero for DrainInto.
    function RequiredSamples(AInputSamples: Integer): Integer;
    // Supply disjoint, sample-aligned planes. Target.SampleCount is capacity.
    // A short destination is rejected before any input is taken.
    function ConvertInto(const ASource, ATarget: TMediaSoundPlanes): Integer;
    // Ends input. Repeat until zero. An empty drain accepts an empty target.
    function DrainInto(const ATarget: TMediaSoundPlanes): Integer;
    // Discards any delay and starts a new run with the same formats.
    procedure Reset;
  end;

  TMediaAudioConverterSettings = record
  private
    FSampleFormat: TMediaSampleFormat;
    FPlanar: Boolean;
    FSampleRate: Integer;
    FChannels: Integer;
    FBlockSamples: Integer;
    FTolerance: TMediaTime;
  public
    // Zero keeps the rate and channels of the input.
    class function Create(ASampleFormat: TMediaSampleFormat; ASampleRate: Integer = 0; AChannels: Integer = 0): TMediaAudioConverterSettings; static;
    procedure Validate;
    property SampleFormat: TMediaSampleFormat read FSampleFormat write FSampleFormat;
    property Planar: Boolean read FPlanar write FPlanar;
    property SampleRate: Integer read FSampleRate write FSampleRate;
    // Mixes to the usual layout with so many channels when it differs. More than two
    // input channels must have known positions for that.
    property Channels: Integer read FChannels write FChannels;
    // Equal output buffers of so many samples, such as 1024 for AAC. Zero delivers
    // what each input gives.
    property BlockSamples: Integer read FBlockSamples write FBlockSamples;
    // Input times that deviate less from the sample count are taken for rounding
    // and ignored. 20 ms unless changed.
    property Tolerance: TMediaTime read FTolerance write FTolerance;
  end;

  // Changes rate, channels, sample format and buffer length. Output times count
  // samples from the first input time, in units of 1/rate, so they are exact and
  // without gaps. Where the input time jumps, or its format changes, everything
  // before is delivered first; the buffer after a jump has FollowsGap set. Only the
  // last buffer before such a place or the end may be shorter than BlockSamples.
  // Thread-confined.
  IMediaAudioConverter = interface
    ['{8F52C6D1-A03E-4B97-8C4D-E61B7F90A235}']
    // False when output must be received first; the buffer is then not taken.
    function Submit(const ABuffer: IMediaAudioBuffer): Boolean;
    function Receive(out ASound: IMediaSound): TMediaStepStatus;
    // The input ends: Receive delivers what is held back, and then mssEnd.
    procedure Finish;
    // Drops everything held back, after a seek or to go on after Finish.
    procedure Reset;
  end;

  TMediaTransform = class sealed
  public
    class function CreateResampler(const ASource, ATarget: TMediaAudioFormat): IMediaAudioResampler; static;
    class function CreateAudio(ASampleFormat: TMediaSampleFormat; ASampleRate: Integer = 0; AChannels: Integer = 0): IMediaAudioConverter; overload; static;
    class function CreateAudio(const ASettings: TMediaAudioConverterSettings): IMediaAudioConverter; overload; static;
    class function CreateToneMapCache: IMediaToneMapCache; static;
    class function CreateVideo(APixelFormat: TMediaPixelFormat; AWidth: Integer = 0; AHeight: Integer = 0): IMediaVideoConverter; overload; static;
    class function CreateVideo(const ASettings: TMediaVideoConverterSettings): IMediaVideoConverter; overload; static;
  end;

implementation

uses
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Internal.AudioTransform,
  TFFmpeg.Media.Internal.Resampler,
  TFFmpeg.Media.Internal.Transform;

class function TMediaVideoConverterSettings.Create(APixelFormat: TMediaPixelFormat; AWidth, AHeight: Integer): TMediaVideoConverterSettings;
begin
  Result.FWidth:=AWidth;
  Result.FHeight:=AHeight;
  Result.FPixelFormat:=APixelFormat;
  Result.FScaling:=mslArea;
  Result.FColor:=Default(TMediaColorInfo);
  Result.FThreads:=1;
  Result.FDirectRows:=False;
  Result.FToneMapToSDR:=False;
  Result.FToneMapCache:=nil;
end;

procedure TMediaVideoConverterSettings.Validate;
begin
  if (FWidth < 0) OR (FHeight < 0) OR ((FWidth = 0) <> (FHeight = 0)) OR (Int64(FWidth) * FHeight > MEDIA_MAX_PIXELS) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Validate converter', 'Width and height must both be given, within the pixel limit, or both be zero');
  if FPixelFormat = mpfUnknown then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Validate converter', 'A pixel format is required');
  if (FThreads < 0) OR (FThreads > 64) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Validate converter', '0 to 64 threads are supported');
end;

class function TMediaAudioFormat.Create(ASampleFormat: TMediaSampleFormat; ASampleRate: Integer; const AChannelLayout: TMediaChannelLayout;
  APlanar: Boolean): TMediaAudioFormat;
begin
  Result.FSampleFormat:=ASampleFormat;
  Result.FSampleRate:=ASampleRate;
  Result.FChannelLayout:=AChannelLayout;
  Result.FPlanar:=APlanar;
  Result.Validate;
end;

procedure TMediaAudioFormat.Validate;
begin
  FChannelLayout.Validate;
  if (FSampleFormat = msfUnknown) OR (FSampleRate < 1000) OR (FSampleRate > 768000) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Describe audio', 'A sample format and a rate between 1 and 768 kHz are required');
end;

function TMediaAudioFormat.Planes(ASampleCount: Integer): TMediaSoundPlanes;
begin
  Validate;
  Result:=DescribeSamples(Self, ASampleCount);
end;

class function TMediaTransform.CreateResampler(const ASource, ATarget: TMediaAudioFormat): IMediaAudioResampler;
begin
  Result:=OpenResampler(ASource, ATarget);
end;

class function TMediaAudioConverterSettings.Create(ASampleFormat: TMediaSampleFormat; ASampleRate, AChannels: Integer): TMediaAudioConverterSettings;
begin
  Result.FSampleFormat:=ASampleFormat;
  Result.FPlanar:=False;
  Result.FSampleRate:=ASampleRate;
  Result.FChannels:=AChannels;
  Result.FBlockSamples:=0;
  Result.FTolerance:=TMediaTime.FromMicroseconds(20000);
end;

procedure TMediaAudioConverterSettings.Validate;
begin
  if FSampleFormat = msfUnknown then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Validate converter', 'A sample format is required');
  if ((FSampleRate <> 0) AND ((FSampleRate < 1000) OR (FSampleRate > 768000))) OR (FChannels < 0) OR (FChannels > MEDIA_MAX_CHANNELS) OR
    (FBlockSamples < 0) OR (FBlockSamples > 1048576) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Validate converter', '1 to 768 kHz, up to 32 channels and blocks up to 1048576 samples are supported');
  if NOT FTolerance.Valid OR (FTolerance.Microseconds < 0) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Validate converter', 'The tolerance must be a time from zero');
end;

class function TMediaTransform.CreateAudio(ASampleFormat: TMediaSampleFormat; ASampleRate, AChannels: Integer): IMediaAudioConverter;
begin
  Result:=CreateAudio(TMediaAudioConverterSettings.Create(ASampleFormat, ASampleRate, AChannels));
end;

class function TMediaTransform.CreateAudio(const ASettings: TMediaAudioConverterSettings): IMediaAudioConverter;
begin
  Result:=OpenAudioConverter(ASettings);
end;

class function TMediaTransform.CreateToneMapCache: IMediaToneMapCache;
begin
  Result:=CreateMediaToneMapCache;
end;

class function TMediaTransform.CreateVideo(APixelFormat: TMediaPixelFormat; AWidth, AHeight: Integer): IMediaVideoConverter;
begin
  Result:=CreateVideo(TMediaVideoConverterSettings.Create(APixelFormat, AWidth, AHeight));
end;

class function TMediaTransform.CreateVideo(const ASettings: TMediaVideoConverterSettings): IMediaVideoConverter;
begin
  Result:=OpenVideoConverter(ASettings);
end;

end.
