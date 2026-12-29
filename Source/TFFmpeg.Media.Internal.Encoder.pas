unit TFFmpeg.Media.Internal.Encoder;

interface

uses
  libavcodec,
  libavcodec_packet,
  libavformat,
  libavutil_audio_fifo,
  libavutil_dict,
  libavutil_frame,
  libavutil_pixfmt,
  libswresample,
  TFFmpeg.Encoder,
  TFFmpeg.VideoScaler,
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Transform,
  TFFmpeg.Media.Writer,
  TFFmpeg.Media.Internal.Pixels,
  TFFmpeg.Media.Internal.Native;

const
  MEDIA_MAX_PACKET_BYTES = 64 * 1024 * 1024;

type
  TVideoInterval = record
    PTS: Int64;
    Duration: Int64;
  end;

  TNativePacketEvent = procedure(APacket: PAVPacket) of object;
  TEncoderStartEvent = procedure of object;

  // One configured encoder with input conversion. Borrows the operation. Packets
  // are lent to the callback only for the call, in the codec context's time base.
  TMediaEncoderCore = class
  private
    FKind: TMediaKind;
    FVideo: TMediaVideoEncoding;
    FAudio: TMediaAudioEncoding;
    FTiming: TMediaWriterTiming;
    FGlobalHeader: Boolean;
    FOperation: TMediaOperation;
    FOnPacket: TNativePacketEvent;
    FOnStart: TEncoderStartEvent;
    FFailed: Boolean;
    FEncoder: TFFmpegEncoder;
    FEncoderName: String;
    FCodecName: String;
    FPixelFormat: TAVPixelFormat;
    FColor: TMediaNativeColor;
    FPacket: PAVPacket;
    FVideoFrames: Int64;
    FDirectVideo: Boolean;
    FLogLevelOffset: Integer;
    FWritingPicture: Boolean;
    FPicture: PAVFrame;
    FPictureLayout: TMediaPicturePlanes;
    FIntraFrames: TMediaFrameIndices;
    FNextIntraFrame: Integer;
    FKeyframeWanted: Boolean;
    FLastVideoPTS: Int64;
    // Pictures inside the encoder, bounded by its lookahead.
    FVideoIntervals: Array of TVideoInterval;
    FAudioSamples: Int64;
    FAudioInputSamples: Int64;
    FAudioAnchor: TMediaTime;
    FAudioStartTicks: Int64;
    FResampler: PSwrContext;
    FFifo: PAVAudioFifo;
    FDirectInput: TMediaAudioFormat;
    FPendingSound: PAVFrame;
    FPendingSamples: Integer;
    FNextSample: Int64;
    FScaler: TFFmpegScaleContext;
    FInputRate: Integer;
    FInputChannels: Integer;
    FInputFormat: TMediaSampleFormat;
    constructor CreateCore(AKind: TMediaKind; ATiming: TMediaWriterTiming; AGlobalHeader: Boolean; AOperation: TMediaOperation;
      AOnPacket: TNativePacketEvent);
    function PrepareVideo(ASource: PAVFrame): PAVFrame;
    procedure CheckNative(ACode: Integer; ACategory: TMediaErrorCategory; const AOperation: String);
    procedure ConfigureVideo;
    function VideoOptions: TMediaOptions;
    procedure RestoreDuration;
    procedure EncodePicture(AFrame: PAVFrame; APTS, ADuration: Int64);
    function CanChangeBitRate(ABitRate: Int64): Boolean;
    procedure ConfigureAudio;
    procedure OpenEncoder(const AOptions: TMediaOptions);
    function ReceivePackets(out ADone: Boolean): Integer;
    procedure SendFrame(AFrame: PAVFrame);
    procedure Drain;
    function AudioFrame(ASampleCount: Integer): PAVFrame;
    procedure ConvertAudio(AData: PByte; ASampleCount: Integer);
    procedure WriteAudioFrames(AFinal: Boolean);
    procedure SendPendingSound;
    function GetContext: PAVCodecContext;
    function GetHasInput: Boolean;
    function GetAudioStarted: Boolean;
  public
    constructor CreateVideo(const ASettings: TMediaVideoEncoding; ATiming: TMediaWriterTiming; AGlobalHeader: Boolean;
      AOperation: TMediaOperation; AOnPacket: TNativePacketEvent; ADirectVideo: Boolean = False; ALogLevelOffset: Integer = 0);
    constructor CreateAudio(const ASettings: TMediaAudioEncoding; ATiming: TMediaWriterTiming; AGlobalHeader: Boolean;
      AOperation: TMediaOperation; AOnPacket: TNativePacketEvent);
    destructor Destroy; override;
    // Generated timing: one frame of the nominal rate per call.
    procedure SubmitNextVideo(const AFrame: IMediaVideoFrame);
    procedure SubmitVideoAt(const AFrame: IMediaVideoFrame; const ATimestamp, ADuration: TMediaTime);
    procedure SubmitVideo(const AFrame: IMediaVideoFrame; APTS, ADuration: Int64);
    // In the encoder's time base.
    procedure SubmitVideoTicks(const AFrame: IMediaVideoFrame; ATicks, ADuration: Int64);
    function PictureFormat: TMediaPixelFormat;
    procedure SubmitPicture(AFill: TMediaFillPicture; AUserData: Pointer; ATicks, ADuration: Int64);
    function ChangeRateLimits(ABitRate, AMaxBitRate: Int64; ABufferBits: Integer): Boolean;
    procedure RequestKeyframe;
    function ChangeBitRate(ABitRate: Int64): Boolean;
    procedure SubmitAudio(const ABuffer: IMediaAudioBuffer);
    function DirectInput: TMediaAudioFormat;
    procedure SubmitAudioTicks(const APlanes: TMediaSoundPlanes; APresentationTicks: Int64);
    // Call before the first buffer: silence from zero up to it, for containers
    // that cannot begin sound later.
    procedure FillStart(const ABuffer: IMediaAudioBuffer);
    procedure RequireCompletePlan;
    procedure Finish;
    // Runs after input validation, before the first native work.
    property OnStart: TEncoderStartEvent read FOnStart write FOnStart;
    // False after a mere validation error; the encoder then remains usable.
    property Failed: Boolean read FFailed;
    property Context: PAVCodecContext read GetContext;
    property EncoderName: String read FEncoderName;
    property CodecName: String read FCodecName;
    property HasInput: Boolean read GetHasInput;
    property AudioStarted: Boolean read GetAudioStarted;
  end;

// Shared native helpers. The caller owns the dictionary.
procedure MakeOptions(const AOptions: TMediaOptions; var ADictionary: PAVDictionary);
procedure RequireConsumed(ADictionary: PAVDictionary; const AOperation: String);
function IsMovieMuxer(const AName: String): Boolean;
// The encoder's format closest to the source's; mpfUnknown if there is none.
function ClosestPixelFormat(const AEncoderName: String; ASource: TAVPixelFormat): TMediaPixelFormat;
// About 0.1 bits per pixel, twice that for the older codecs.
function DefaultVideoBitRate(const AEncoderName: String; AWidth, AHeight: Integer; const AFrameRate: TMediaRate): Int64;
function HasQualityLevels(const AEncoderName: String): Boolean;
// MPEG-1 and MPEG-2 cannot store other picture times than those of one of eight rates.
function NeedsFixedRate(const AEncoderName: String): Boolean;
// The one that shows every picture of the source; the highest is 60.
function StandardFrameRate(const ARate: TMediaRate): TMediaRate;
// Encodes a picture, since drivers are only involved from there on.
function EncoderWorks(const AVideo: TMediaVideoEncoding): Boolean;
// Gives MP4/MOV files with AAC a clock that represents every track exactly.
procedure SetMovieClock(const AMuxerName: String; AContext: PAVFormatContext; var AOptions: PAVDictionary);

implementation

uses
{$IFDEF FPC}
  SysUtils,
  Math,
{$ELSE}
  System.SysUtils,
  System.Math,
{$ENDIF}
  FFTypes,
  libavcodec_codec,
  libavcodec_codec_defs,
  libavcodec_codec_id,
  libavutil,
  libavutil_channel_layout,
  libavutil_error,
  libavutil_imgutils,
  libavutil_mathematics,
  libavutil_opt,
  libavutil_rational,
  libavutil_samplefmt,
  libswscale,
  TFFmpeg.Utils,
  TFFmpeg.Media.Internal.FloatGuard,
  TFFmpeg.Media.Internal.Frames,
  TFFmpeg.Media.Internal.Resampler,
  TFFmpeg.Media.Internal.Samples,
  TFFmpeg.Media.Internal.Packets;

const
  MAX_AUDIO_SAMPLES = 1048576;
  AUDIO_INPUT_CHUNK = 4096;

procedure MakeOptions(const AOptions: TMediaOptions; var ADictionary: PAVDictionary);
var
  I, Code: Integer;
  Key, Value: UTF8String;
begin
  for I:=0 to Length(AOptions) - 1 do
  begin
    Key:=StringToUTF8String(AOptions[I].Key);
    Value:=StringToUTF8String(AOptions[I].Value);
    Code:=av_dict_set(@ADictionary, PAnsiChar(Key), PAnsiChar(Value), 0);
    if Code < 0 then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Writer options', FFmpegErrorText(Code), Code);
  end;
end;

procedure RequireConsumed(ADictionary: PAVDictionary; const AOperation: String);
var
  Entry: PAVDictionaryEntry;
begin
  Entry:=av_dict_get(ADictionary, '', nil, AV_DICT_IGNORE_SUFFIX);
  if Assigned(Entry) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, AOperation, 'Unrecognized option: ' + UTF8PtrToString(Entry.key));
end;

function IsMovieMuxer(const AName: String): Boolean;
begin
  Result:=(AName = 'mp4') OR (AName = 'mov') OR (AName = 'ipod') OR (AName = '3gp') OR (AName = '3g2') OR (AName = 'ismv');
end;

function CommonDivisor(AFirst, ASecond: Int64): Int64;
var
  Remainder: Int64;
begin
  while ASecond <> 0 do
  begin
    Remainder:=AFirst MOD ASecond;
    AFirst:=ASecond;
    ASecond:=Remainder;
  end;
  Result:=AFirst;
end;

procedure SetMovieClock(const AMuxerName: String; AContext: PAVFormatContext; var AOptions: PAVDictionary);
var
  Stream: PAVStream;
  Clock, Value: Int64;
  Text: UTF8String;
  I, Code: Integer;
  HasAAC: Boolean;
begin
  if NOT IsMovieMuxer(AMuxerName) OR Assigned(av_dict_get(AOptions, 'movie_timescale', nil, 0)) then
    Exit;
  // The MOV edit list uses the movie clock, whose millisecond default can
  // discard a valid one-sample final AAC packet. Represent the track clocks
  // exactly instead of rounding the presentation boundary to milliseconds.
  Clock:=1;
  HasAAC:=False;
  for I:=0 to Integer(AContext.nb_streams) - 1 do
  begin
    Stream:=PPtrIdx(AContext.streams, I);
    HasAAC:=HasAAC OR (Stream.codecpar.codec_id = AV_CODEC_ID_AAC);
    Value:=0;
    if Stream.codecpar.codec_type = AVMEDIA_TYPE_AUDIO then
      Value:=Stream.codecpar.sample_rate
    else
    if Stream.codecpar.codec_type = AVMEDIA_TYPE_VIDEO then
      Value:=Stream.time_base.den DIV CommonDivisor(Stream.time_base.den, Stream.time_base.num);
    if (Value > 0) AND (Clock <= High(Integer)) then
      Clock:=Clock DIV CommonDivisor(Clock, Value) * Value;
  end;
  if NOT HasAAC then
    Exit;
  if Clock > High(Integer) then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Configure movie clock', 'The audio/video clocks require an explicit compatible MOV timescale');
  Text:=StringToUTF8String(IntToStr(Clock));
  Code:=av_dict_set(@AOptions, 'movie_timescale', PAnsiChar(Text), 0);
  if Code < 0 then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Configure movie clock', FFmpegErrorText(Code), Code);
end;

constructor TMediaEncoderCore.CreateCore(AKind: TMediaKind; ATiming: TMediaWriterTiming; AGlobalHeader: Boolean;
  AOperation: TMediaOperation; AOnPacket: TNativePacketEvent);
begin
  inherited Create;
  FKind:=AKind;
  FTiming:=ATiming;
  FGlobalHeader:=AGlobalHeader;
  FOperation:=AOperation;
  FOnPacket:=AOnPacket;
  FPacket:=av_packet_alloc;
  if NOT Assigned(FPacket) then
    raise EFFmpegMediaError.Create(mecEncode, 'Open encoder', 'Cannot allocate packet');
end;

constructor TMediaEncoderCore.CreateVideo(const ASettings: TMediaVideoEncoding; ATiming: TMediaWriterTiming; AGlobalHeader: Boolean;
  AOperation: TMediaOperation; AOnPacket: TNativePacketEvent; ADirectVideo: Boolean; ALogLevelOffset: Integer);
begin
  CreateCore(mkVideo, ATiming, AGlobalHeader, AOperation, AOnPacket);
  FDirectVideo:=ADirectVideo;
  FLogLevelOffset:=ALogLevelOffset;
  FVideo:=ASettings;
  FIntraFrames:=ASettings.IntraFrames;
  ConfigureVideo;
end;

constructor TMediaEncoderCore.CreateAudio(const ASettings: TMediaAudioEncoding; ATiming: TMediaWriterTiming; AGlobalHeader: Boolean;
  AOperation: TMediaOperation; AOnPacket: TNativePacketEvent);
begin
  CreateCore(mkAudio, ATiming, AGlobalHeader, AOperation, AOnPacket);
  FAudio:=ASettings;
  ConfigureAudio;
end;

destructor TMediaEncoderCore.Destroy;
var
  Guard: TMediaFloatGuard;
begin
  Guard.Enter;
  try
    FreeAndNil(FEncoder);
  finally
    Guard.Leave;
  end;
  av_packet_free(@FPacket);
  av_frame_free(@FPicture);
  av_frame_free(@FPendingSound);
  FScaler.Free;
  swr_free(@FResampler);
  if Assigned(FFifo) then
    av_audio_fifo_free(FFifo);
  inherited Destroy;
end;

function TMediaEncoderCore.GetContext: PAVCodecContext;
begin
  Result:=FEncoder.CodecContext;
end;

function TMediaEncoderCore.GetHasInput: Boolean;
begin
  Result:=(FVideoFrames > 0) OR (FAudioInputSamples > 0);
end;

function TMediaEncoderCore.GetAudioStarted: Boolean;
begin
  Result:=Assigned(FResampler);
end;

procedure TMediaEncoderCore.CheckNative(ACode: Integer; ACategory: TMediaErrorCategory; const AOperation: String);
begin
  FOperation.Check(AOperation);
  if ACode < 0 then
    raise EFFmpegMediaError.Create(ACategory, AOperation, FFmpegErrorText(ACode), ACode);
end;

procedure TMediaEncoderCore.OpenEncoder(const AOptions: TMediaOptions);
var
  Options: PAVDictionary;
  Guard: TMediaFloatGuard;
  Code: Integer;
begin
  Options:=nil;
  try
    MakeOptions(AOptions, Options);
    if FGlobalHeader then
      FEncoder.CodecContext.flags:=FEncoder.CodecContext.flags OR AV_CODEC_FLAG_GLOBAL_HEADER;
    Guard.Enter;
    try
      Code:=FEncoder.Open(@Options);
    finally
      Guard.Leave;
    end;
    CheckNative(Code, mecUnsupported, 'Open encoder ' + FEncoderName);
    RequireConsumed(Options, 'Open encoder');
    FCodecName:=UTF8PtrToString(avcodec_get_name(FEncoder.CodecContext.codec_id));
  finally
    av_dict_free(@Options);
  end;
end;

function HasOption(const AOptions: TMediaOptions; const AKey: String): Boolean;
var
  I: Integer;
begin
  Result:=False;
  for I:=0 to Length(AOptions) - 1 do
    Result:=Result OR (AOptions[I].Key = AKey);
end;

procedure AddOption(var AOptions: TMediaOptions; const AKey, AValue: String);
begin
  SetLength(AOptions, Length(AOptions) + 1);
  AOptions[High(AOptions)]:=TMediaOption.Create(mosEncoder, AKey, AValue);
end;

function StartsWith(const AText, AStart: String): Boolean;
begin
  Result:=Copy(AText, 1, Length(AStart)) = AStart;
end;

function EndsWith(const AText, AEnd: String): Boolean;
begin
  Result:=Copy(AText, Length(AText) - Length(AEnd) + 1, Length(AEnd)) = AEnd;
end;

function HasQualityLevels(const AEncoderName: String): Boolean;
begin
  Result:=(AEncoderName = 'libx264') OR (AEncoderName = 'libx265') OR (AEncoderName = 'libsvtav1') OR (AEncoderName = 'libaom-av1') OR
    (AEncoderName = 'libvpx-vp9');
  if StartsWith(AEncoderName, 'h264_') OR StartsWith(AEncoderName, 'hevc_') then
    Result:=EndsWith(AEncoderName, '_nvenc') OR EndsWith(AEncoderName, '_qsv') OR EndsWith(AEncoderName, '_amf');
end;

function NeedsFixedRate(const AEncoderName: String): Boolean;
var
  Codec: PAVCodec;
begin
  Codec:=avcodec_find_encoder_by_name(PAnsiChar(StringToUTF8String(AEncoderName)));
  Result:=Assigned(Codec);
  if Result then
    Result:=(Codec.id = AV_CODEC_ID_MPEG1VIDEO) OR (Codec.id = AV_CODEC_ID_MPEG2VIDEO);
end;

function StandardFrameRate(const ARate: TMediaRate): TMediaRate;
const
  NUMERATORS: Array[0..7] of Integer = (24000, 24, 25, 30000, 30, 50, 60000, 60);
  DENOMINATORS: Array[0..7] of Integer = (1001, 1, 1, 1001, 1, 1, 1001, 1);
var
  Rate: TMediaRate;
  I: Integer;
begin
  Result:=TMediaRate.Create(60, 1);
  // Containers with coarse clocks only give an approximate rate.
  for I:=High(NUMERATORS) downto 0 do
  begin
    Rate:=TMediaRate.Create(NUMERATORS[I], DENOMINATORS[I]);
    if Rate.Value >= ARate.Value * 0.9995 then
      Result:=Rate;
  end;
end;

function DefaultVideoBitRate(const AEncoderName: String; AWidth, AHeight: Integer; const AFrameRate: TMediaRate): Int64;
var
  Rate: Double;
begin
  Rate:=25;
  if AFrameRate.Known then
    Rate:=AFrameRate.Value;
  Rate:=Rate * AWidth * AHeight * 0.1;
  if StartsWith(AEncoderName, 'mpeg') OR StartsWith(AEncoderName, 'vp8') OR (AEncoderName = 'libvpx') then
    Rate:=Rate * 2;
  if Rate < 200000 then
    Rate:=200000;
  if Rate > 200000000 then
    Rate:=200000000;
  Result:=Round(Rate);
end;

type
  TPacketCounter = class
  public
    Count: Integer;
    procedure Add(APacket: PAVPacket);
  end;

procedure TPacketCounter.Add(APacket: PAVPacket);
begin
  Inc(Count);
end;

function EncoderWorks(const AVideo: TMediaVideoEncoding): Boolean;
var
  Core: TMediaEncoderCore;
  Operation: TMediaOperation;
  Counter: TPacketCounter;
  Bytes: TBytes;
begin
  Core:=nil;
  Operation:=nil;
  Counter:=TPacketCounter.Create;
  try
    try
      Operation:=TMediaOperation.Create(nil, 0);
      Core:=TMediaEncoderCore.CreateVideo(AVideo, mwtGenerate, False, Operation, Counter.Add);
      Bytes:=nil;
      SetLength(Bytes, AVideo.Width * AVideo.Height * 4);
      Core.SubmitNextVideo(TMediaFrames.CopyVideo(Bytes, AVideo.Width, AVideo.Height, AVideo.Width * 4, mpfBGRA32, TMediaTime.Unknown));
      Core.Finish;
    except
      // Any failure means that it cannot be used here.
      on E: EFFmpegMediaError do
        Exit(False);
    end;
    Result:=Counter.Count > 0;
  finally
    Core.Free;
    Operation.Free;
    Counter.Free;
  end;
end;

function TMediaEncoderCore.VideoOptions: TMediaOptions;
const
  // CRF values with similar measured SSIM; the encoders use different scales.
  X264_QUALITY: Array[mvqCompact..mvqVeryHigh] of Integer = (28, 23, 20, 16);
  X265_QUALITY: Array[mvqCompact..mvqVeryHigh] of Integer = (29, 24, 21, 17);
  WIDE_QUALITY: Array[mvqCompact..mvqVeryHigh] of Integer = (43, 34, 28, 19);
  // Quantizers for the same SSIM, measured with H.264 and HEVC on a Radeon RX 6950 XT.
  AMF_QUALITY: Array[mvqCompact..mvqVeryHigh] of Integer = (32, 28, 24, 19);
  // Their scales resemble x264's CRF. Not measured.
  HARDWARE_QUALITY: Array[mvqCompact..mvqVeryHigh] of Integer = (30, 25, 22, 18);
var
  Name: String;
  Quality: TMediaVideoQuality;
  Value: Integer;

  procedure AddHardwareQuality(var AOptions: TMediaOptions);
  var
    Level: String;
  begin
    // Explicit rate control takes precedence as a whole.
    if HasOption(AOptions, 'rc') OR HasOption(AOptions, 'qp') OR HasOption(AOptions, 'cq') OR HasOption(AOptions, 'qp_i') OR
      HasOption(AOptions, 'global_quality') then
      Exit;
    Level:=IntToStr(HARDWARE_QUALITY[Quality]);
    if EndsWith(Name, '_amf') then
    begin
      Level:=IntToStr(AMF_QUALITY[Quality]);
      AddOption(AOptions, 'rc', 'cqp');
      AddOption(AOptions, 'qp_i', Level);
      AddOption(AOptions, 'qp_p', Level);
      if StartsWith(Name, 'h264') then
        AddOption(AOptions, 'qp_b', Level);
    end else
    if EndsWith(Name, '_nvenc') then
    begin
      AddOption(AOptions, 'rc', 'vbr');
      AddOption(AOptions, 'cq', Level);
    end else
      AddOption(AOptions, 'global_quality', Level);
  end;

begin
  Result:=FVideo.Options;
  Name:=FEncoderName;
  Quality:=FVideo.Quality;
  if Quality <> mvqBitRate then
  begin
    if Name = 'libx264' then
      Value:=X264_QUALITY[Quality]
    else
    if Name = 'libx265' then
      Value:=X265_QUALITY[Quality]
    else
    if (Name = 'libsvtav1') OR (Name = 'libaom-av1') OR (Name = 'libvpx-vp9') then
      Value:=WIDE_QUALITY[Quality]
    else
    if HasQualityLevels(Name) then
    begin
      AddHardwareQuality(Result);
      Exit;
    end else
      raise EFFmpegMediaError.Create(mecUnsupported, 'Configure video',
        'No quality levels are defined for encoder ' + Name + '; use mvqBitRate with a bitrate or encoder options');
    if NOT HasOption(Result, 'crf') AND NOT HasOption(Result, 'qp') then
      AddOption(Result, 'crf', IntToStr(Value));
  end;
  // x265 writes its banner straight to stderr, bypassing FFmpeg's log callback.
  if (Name = 'libx265') AND NOT HasOption(Result, 'x265-params') then
    AddOption(Result, 'x265-params', 'log-level=error');
end;

function ListsFormat(AList: Pointer; ACount: Integer; AFormat: TAVPixelFormat): Boolean;
var
  I: Integer;
begin
  Result:=False;
  for I:=0 to ACount - 1 do
    Result:=Result OR (PInteger(NativeUInt(AList) + NativeUInt(I) * SizeOf(Integer))^ = Ord(AFormat));
end;

function ClosestPixelFormat(const AEncoderName: String; ASource: TAVPixelFormat): TMediaPixelFormat;
var
  Codec: PAVCodec;
  Configs: Pointer;
  List: Array[0..8] of TAVPixelFormat;
  Format: TMediaPixelFormat;
  Count, Used: Integer;
begin
  Result:=mpfUnknown;
  Codec:=avcodec_find_encoder_by_name(PAnsiChar(StringToUTF8String(AEncoderName)));
  Configs:=nil;
  Count:=0;
  if NOT Assigned(Codec) OR (ASource = AV_PIX_FMT_NONE) OR
    (avcodec_get_supported_config(nil, Codec, AV_CODEC_CONFIG_PIX_FORMAT, 0, @Configs, @Count) < 0) then
    Exit;
  Used:=0;
  for Format:=mpfYUV420P to mpfP010 do
    if NOT Assigned(Configs) OR ListsFormat(Configs, Count, NativePixelFormat(Format)) then
    begin
      List[Used]:=NativePixelFormat(Format);
      Inc(Used);
    end;
  List[Used]:=AV_PIX_FMT_NONE;
  if Used > 0 then
    Result:=PublicPixelFormat(avcodec_find_best_pix_fmt_of_list(@List[0], ASource, 0, nil));
end;

procedure TMediaEncoderCore.ConfigureVideo;
var
  Context: PAVCodecContext;
  Configs: Pointer;
  Count, I, Size: Integer;
  Supported: Boolean;
  Rate: PAVRational;
begin
  FEncoder:=TFFmpegEncoder.Create;
  FEncoderName:=FVideo.EncoderName;
  CheckNative(FEncoder.AllocateByName(FEncoderName), mecUnsupported, 'Select video encoder');
  FEncoderName:=UTF8PtrToString(FEncoder.Codec.name);
  Context:=FEncoder.CodecContext;
  if Context.codec_type <> AVMEDIA_TYPE_VIDEO then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Select video encoder', 'Encoder is not a video encoder');
  Configs:=nil;
  Count:=0;
  CheckNative(avcodec_get_supported_config(Context, nil, AV_CODEC_CONFIG_PIX_FORMAT, 0, @Configs, @Count), mecUnsupported, 'Query video formats');
  if FVideo.PixelFormat = mpfNative then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Select video encoder', 'Without a source, a certain pixel format is required');
  FPixelFormat:=AV_PIX_FMT_YUV420P;
  if FVideo.PixelFormat <> mpfUnknown then
    FPixelFormat:=NativePixelFormat(FVideo.PixelFormat);
  Supported:=NOT Assigned(Configs) OR ListsFormat(Configs, Count, FPixelFormat);
  // Many hardware encoders only accept the interleaved 4:2:0 layouts, others only
  // the planar ones. The pictures are the same.
  if NOT Supported then
  begin
    case FPixelFormat of
      AV_PIX_FMT_YUV420P: FPixelFormat:=AV_PIX_FMT_NV12;
      AV_PIX_FMT_YUV420P10LE: FPixelFormat:=AV_PIX_FMT_P010LE;
      AV_PIX_FMT_NV12: FPixelFormat:=AV_PIX_FMT_YUV420P;
      AV_PIX_FMT_P010LE: FPixelFormat:=AV_PIX_FMT_YUV420P10LE;
    end;
    Supported:=ListsFormat(Configs, Count, FPixelFormat);
  end;
  if NOT Supported then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Select video encoder', 'Encoder ' + FEncoderName + ' does not support the pixel format');
  FColor:=NativeColor(FVideo.Color);
  CheckNative(avcodec_get_supported_config(Context, nil, AV_CODEC_CONFIG_FRAME_RATE, 0, @Configs, @Count), mecUnsupported, 'Query video rates');
  Supported:=NOT Assigned(Configs);
  for I:=0 to Count - 1 do
  begin
    Rate:=PAVRational(NativeUInt(Configs) + NativeUInt(I) * SizeOf(TAVRational));
    Supported:=Supported OR (Int64(Rate.num) * FVideo.FrameRate.Denominator = Int64(Rate.den) * FVideo.FrameRate.Numerator);
  end;
  if NOT Supported then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Select video encoder', 'Encoder does not support the requested rational frame rate');
  Size:=av_image_get_buffer_size(FPixelFormat, (FVideo.Width + 31) AND NOT 31,
    (FVideo.Height + 31) AND NOT 31, 32);
  if (Size < 0) OR (Size > MEDIA_MAX_BUFFER_BYTES - 4096) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Configure video', 'Aligned frame exceeds buffer limit');
  Context.width:=FVideo.Width;
  Context.height:=FVideo.Height;
  Context.pix_fmt:=FPixelFormat;
  Context.time_base.num:=FVideo.FrameRate.Denominator;
  Context.time_base.den:=FVideo.FrameRate.Numerator;
  if FTiming = mwtPreserve then
  begin
    Context.time_base.num:=1;
    Context.time_base.den:=1000000;
    // MPEG-4 stores the clock in 16 bits. This one fits all common rates.
    if Context.codec_id = AV_CODEC_ID_MPEG4 then
      Context.time_base.den:=60000;
    if FVideo.TimeBase.Known then
      Context.time_base:=NativeRate(FVideo.TimeBase);
  end;
  Context.framerate.num:=FVideo.FrameRate.Numerator;
  Context.framerate.den:=FVideo.FrameRate.Denominator;
  Context.log_level_offset:=FLogLevelOffset;
  // A raw stream may leave the aspect ratio unspecified.
  if NOT FDirectVideo then
    Context.sample_aspect_ratio.num:=1;
  Context.sample_aspect_ratio.den:=1;
  if FVideo.PixelAspect.Known then
  begin
    Context.sample_aspect_ratio.num:=FVideo.PixelAspect.Numerator;
    Context.sample_aspect_ratio.den:=FVideo.PixelAspect.Denominator;
  end;
  Context.bit_rate:=FVideo.BitRate;
  if (FVideo.BitRate = 0) AND NOT (FDirectVideo AND HasOption(FVideo.Options, 'qp')) then
    Context.bit_rate:=DefaultVideoBitRate(FEncoderName, FVideo.Width, FVideo.Height, FVideo.FrameRate);
  if FVideo.Quality <> mvqBitRate then
    // A remaining bitrate would cap or override constant quality.
    Context.bit_rate:=0;
  // Frame.duration is expressed in this encoder's time base. Without this flag
  // native send discards it and muxing falls back to the nominal frame-rate hint.
  Context.flags:=Context.flags OR AV_CODEC_FLAG_FRAME_DURATION;
  if FVideo.Scan IN [mscTopFieldFirst, mscBottomFieldFirst] then
  begin
    if (FEncoderName <> 'libx264') AND (FEncoderName <> 'mpeg2video') AND (FEncoderName <> 'prores_ks') then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Configure video', 'Encoder ' + FEncoderName +
        ' cannot encode interlaced video; use libx264, mpeg2video or prores_ks, or deinterlace the source');
    Context.flags:=Context.flags OR AV_CODEC_FLAG_INTERLACED_DCT OR AV_CODEC_FLAG_INTERLACED_ME;
    // Both fields are coded in one frame; the first letter is the one shown first.
    Context.field_order:=AV_FIELD_TB;
    if FVideo.Scan = mscBottomFieldFirst then
      Context.field_order:=AV_FIELD_BT;
  end;
  if FVideo.ClosedGOP then
    Context.flags:=Context.flags OR AV_CODEC_FLAG_CLOSED_GOP;
  Context.thread_count:=FVideo.Threads;
  if FVideo.Threads = 0 then
    Context.thread_count:=1
  else
  if FVideo.Threads = MEDIA_AUTO_THREADS then
    Context.thread_count:=0;
  Context.colorspace:=FColor.Matrix;
  // AMF writes BT.709 for an unknown matrix. Name the one that players assume.
  if EndsWith(FEncoderName, '_amf') AND (FColor.Matrix = AVCOL_SPC_UNSPECIFIED) then
    if (FVideo.Height > 576) OR (FVideo.Width > 1024) then
      Context.colorspace:=AVCOL_SPC_BT709
    else
      Context.colorspace:=AVCOL_SPC_SMPTE170M;
  Context.color_range:=FColor.ColorRange;
  Context.color_primaries:=FColor.Primaries;
  Context.color_trc:=FColor.Transfer;
  Context.chroma_sample_location:=FColor.ChromaLocation;
  if Context.codec_id = AV_CODEC_ID_H264 then
    Context.max_b_frames:=2;
  if FVideo.BFrames = MEDIA_NO_BFRAMES then
    Context.max_b_frames:=0
  else
  if FVideo.BFrames > 0 then
    Context.max_b_frames:=FVideo.BFrames;
  if FVideo.KeyframeInterval > 0 then
    Context.gop_size:=FVideo.KeyframeInterval;
  if (FTiming = mwtPreserve) AND NOT FDirectVideo then
    // Arbitrary VFR intervals plus reorder delay can shorten MP4's decode-time
    // duration even when its composition end is correct. Use the encoder's
    // no-reorder mode; never repair this by manufacturing packet DTS.
    Context.max_b_frames:=0;
  OpenEncoder(VideoOptions);
  if (Context.width <> FVideo.Width) OR (Context.height <> FVideo.Height) OR (Context.pix_fmt <> FPixelFormat) then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Configure video', 'Encoder changed the fixed video dimensions/pixel format');
  if (FTiming = mwtPreserve) AND NOT FDirectVideo AND ((Context.max_b_frames > 0) OR (Context.has_b_frames > 0)) then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Configure timed video', 'Timestamp-preserving video requires an encoder configured without B-frame reordering');
end;

procedure TMediaEncoderCore.ConfigureAudio;
var
  Context: PAVCodecContext;
  Configs: Pointer;
  Count, I: Integer;
  Supported: Boolean;
  Format: TAVSampleFormat;
begin
  FEncoder:=TFFmpegEncoder.Create;
  FEncoderName:=FAudio.EncoderName;
  CheckNative(FEncoder.AllocateByName(FEncoderName), mecUnsupported, 'Select audio encoder');
  FEncoderName:=UTF8PtrToString(FEncoder.Codec.name);
  Context:=FEncoder.CodecContext;
  if Context.codec_type <> AVMEDIA_TYPE_AUDIO then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Select audio encoder', 'Encoder is not an audio encoder');
  Configs:=nil;
  Count:=0;
  CheckNative(avcodec_get_supported_config(Context, nil, AV_CODEC_CONFIG_SAMPLE_FORMAT, 0, @Configs, @Count), mecUnsupported, 'Query audio formats');
  Format:=AV_SAMPLE_FMT_S16;
  if Assigned(Configs) then
  begin
    if Count < 1 then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Configure audio', 'Encoder has no supported sample format');
    Format:=TAVSampleFormat(PInteger(Configs)^);
    for I:=0 to Count - 1 do
      if PInteger(NativeUInt(Configs) + NativeUInt(I) * SizeOf(Integer))^ = Ord(AV_SAMPLE_FMT_S16) then
        Format:=AV_SAMPLE_FMT_S16;
  end;
  if NOT (Format IN [AV_SAMPLE_FMT_U8, AV_SAMPLE_FMT_S16, AV_SAMPLE_FMT_S32, AV_SAMPLE_FMT_FLT, AV_SAMPLE_FMT_DBL,
    AV_SAMPLE_FMT_U8P, AV_SAMPLE_FMT_S16P, AV_SAMPLE_FMT_S32P, AV_SAMPLE_FMT_FLTP, AV_SAMPLE_FMT_DBLP, AV_SAMPLE_FMT_S64, AV_SAMPLE_FMT_S64P]) then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Configure audio', 'Unsupported encoder sample format');
  CheckNative(avcodec_get_supported_config(Context, nil, AV_CODEC_CONFIG_SAMPLE_RATE, 0, @Configs, @Count), mecUnsupported, 'Query audio rates');
  Supported:=NOT Assigned(Configs);
  for I:=0 to Count - 1 do
    Supported:=Supported OR (PInteger(NativeUInt(Configs) + NativeUInt(I) * SizeOf(Integer))^ = FAudio.SampleRate);
  if NOT Supported then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Configure audio', 'Encoder does not support the requested sample rate');
  Context.sample_fmt:=Format;
  Context.sample_rate:=FAudio.SampleRate;
  av_channel_layout_default(@Context.ch_layout, FAudio.Channels);
  CheckNative(avcodec_get_supported_config(Context, nil, AV_CODEC_CONFIG_CHANNEL_LAYOUT, 0, @Configs, @Count), mecUnsupported, 'Query audio layouts');
  Supported:=NOT Assigned(Configs);
  for I:=0 to Count - 1 do
    Supported:=Supported OR (av_channel_layout_compare(@Context.ch_layout,
      PAVChannelLayout(NativeUInt(Configs) + NativeUInt(I) * SizeOf(TAVChannelLayout))) = 0);
  if NOT Supported then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Configure audio', 'Encoder does not support the requested channel layout');
  Context.time_base.num:=1;
  Context.time_base.den:=Context.sample_rate;
  Context.bit_rate:=FAudio.BitRate;
  Context.thread_count:=1;
  OpenEncoder(FAudio.Options);
  if (Context.sample_rate <> FAudio.SampleRate) OR (Context.ch_layout.nb_channels <> FAudio.Channels) then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Configure audio', 'Encoder changed the fixed audio rate/channel count');
  if (Context.frame_size < 0) OR (Context.frame_size > MAX_AUDIO_SAMPLES) then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Configure audio', 'Encoder frame size exceeds the bounded FIFO');
  FFifo:=av_audio_fifo_alloc(Context.sample_fmt, Context.ch_layout.nb_channels, Max(Context.frame_size, 1024));
  if NOT Assigned(FFifo) then
    raise EFFmpegMediaError.Create(mecEncode, 'Configure audio', 'Cannot allocate audio FIFO');
end;

// Some encoders, such as SVT-AV1, drop frame durations. The muxer would then end
// a variable-rate stream after a nominal frame instead of its real last interval.
procedure TMediaEncoderCore.RestoreDuration;
var
  I, J: Integer;
begin
  for I:=0 to Length(FVideoIntervals) - 1 do
    if FVideoIntervals[I].PTS = FPacket.pts then
    begin
      FPacket.duration:=FVideoIntervals[I].Duration;
      for J:=I to Length(FVideoIntervals) - 2 do
        FVideoIntervals[J]:=FVideoIntervals[J + 1];
      SetLength(FVideoIntervals, Length(FVideoIntervals) - 1);
      Exit;
    end;
end;

function TMediaEncoderCore.ReceivePackets(out ADone: Boolean): Integer;
var
  Guard: TMediaFloatGuard;
  Code: Integer;
begin
  Result:=0;
  ADone:=False;
  while True do
  begin
    FOperation.Check('Receive encoded packet');
    Guard.Enter;
    try
      Code:=FEncoder.ReceivePacket(FPacket);
    finally
      Guard.Leave;
    end;
    if Code = AVERROR_EAGAIN then
      Exit;
    if Code = AVERROR_EOF then
    begin
      ADone:=True;
      Exit;
    end;
    CheckNative(Code, mecEncode, 'Receive encoded packet');
    try
      if (FPacket.size < 0) OR (FPacket.size > MEDIA_MAX_PACKET_BYTES) then
        raise EFFmpegMediaError.Create(mecEncode, 'Write packet', 'Encoded packet exceeds 64 MiB');
      if FKind = mkVideo then
        RestoreDuration;
      FOnPacket(FPacket);
      Inc(Result);
    finally
      av_packet_unref(FPacket);
    end;
  end;
end;

procedure TMediaEncoderCore.SendFrame(AFrame: PAVFrame);
var
  Guard: TMediaFloatGuard;
  Code, Count: Integer;
  Done: Boolean;
begin
  while True do
  begin
    FOperation.Check('Send encoder frame');
    Guard.Enter;
    try
      Code:=FEncoder.SendFrame(AFrame);
    finally
      Guard.Leave;
    end;
    if Code <> AVERROR_EAGAIN then
      Break;
    // Retain this exact frame until send accepts it. Receive must make progress.
    Count:=ReceivePackets(Done);
    if (Count = 0) OR Done then
      raise EFFmpegMediaError.Create(mecEncode, 'Send encoder frame', 'Encoder made no progress after EAGAIN');
  end;
  CheckNative(Code, mecEncode, 'Send encoder frame');
  ReceivePackets(Done);
end;

procedure TMediaEncoderCore.Drain;
var
  Guard: TMediaFloatGuard;
  Code, Count: Integer;
  Done: Boolean;
begin
  while True do
  begin
    FOperation.Check('Drain encoder');
    Guard.Enter;
    try
      Code:=FEncoder.SendFrame(nil);
    finally
      Guard.Leave;
    end;
    if Code <> AVERROR_EAGAIN then
      Break;
    Count:=ReceivePackets(Done);
    if Done then
      Exit;
    if Count = 0 then
      raise EFFmpegMediaError.Create(mecEncode, 'Drain encoder', 'Encoder made no progress after EAGAIN');
  end;
  if Code <> AVERROR_EOF then
    CheckNative(Code, mecEncode, 'Drain encoder');
  ReceivePackets(Done);
  if NOT Done then
    raise EFFmpegMediaError.Create(mecEncode, 'Drain encoder', 'Encoder did not reach EOF after draining');
end;

procedure TMediaEncoderCore.SubmitVideoTicks(const AFrame: IMediaVideoFrame; ATicks, ADuration: Int64);
begin
  if FTiming = mwtGenerate then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Submit timed video', 'Explicit timing requires the preserve or fixed rate policy');
  if (ATicks < 0) OR (ADuration < 1) OR (ATicks > High(Int64) - ADuration) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Submit timed video', 'Known nonnegative timestamp and positive duration are required');
  if (FVideoFrames > 0) AND (ATicks <= FLastVideoPTS) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Submit timed video', 'Video timestamps must increase strictly');
  SubmitVideo(AFrame, ATicks, ADuration);
end;

procedure TMediaEncoderCore.RequestKeyframe;
const
  // The options have two spellings.
  NAMES: Array[0..1] of PAnsiChar = ('forced-idr', 'forced_idr');
var
  I: Integer;
begin
  if EndsWith(FEncoderName, '_mf') then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Request keyframe', 'Encoder ' + FEncoderName + ' cannot place keyframes');
  // Without this, several encoders only make an intra picture that later pictures
  // may refer across.
  for I:=0 to 1 do
    if Assigned(FEncoder.CodecContext.priv_data) then
      av_opt_set_int(FEncoder.CodecContext.priv_data, NAMES[I], 1, 0);
  FKeyframeWanted:=True;
end;

function TMediaEncoderCore.CanChangeBitRate(ABitRate: Int64): Boolean;
var
  Context: PAVCodecContext;
begin
  if (ABitRate < 1000) OR (ABitRate > 1000000000) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Change bit rate', 'A bit rate from 1000 to 1000000000 bits/s is required');
  Context:=FEncoder.CodecContext;
  Result:=(FEncoderName = 'libx264') OR EndsWith(FEncoderName, '_nvenc') OR EndsWith(FEncoderName, '_qsv');
  // x264 ignores a new rate without saying so unless it began with both limits.
  if (FEncoderName = 'libx264') AND ((Context.rc_max_rate <= 0) OR (Context.rc_buffer_size <= 0)) then
    Exit(False);
  // Constant quality has no rate to change.
  if NOT Result OR (Context.bit_rate <= 0) OR (FVideo.Quality <> mvqBitRate) OR HasOption(FVideo.Options, 'crf') OR
    HasOption(FVideo.Options, 'qp') OR HasOption(FVideo.Options, 'cq') then
    Exit(False);
end;

function TMediaEncoderCore.ChangeRateLimits(ABitRate, AMaxBitRate: Int64; ABufferBits: Integer): Boolean;
var
  Context: PAVCodecContext;
begin
  if (AMaxBitRate < ABitRate) OR (AMaxBitRate > 1000000000) OR (ABufferBits < 1) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Change rate limits', 'Peak rate and positive buffer size are required');
  Result:=CanChangeBitRate(ABitRate);
  // With HRD the buffer model has already been signalled in the stream.
  if NOT Result OR ((FEncoderName = 'libx264') AND HasOption(FVideo.Options, 'nal-hrd')) then
    Exit(False);
  Context:=FEncoder.CodecContext;
  Context.rc_max_rate:=AMaxBitRate;
  Context.rc_buffer_size:=ABufferBits;
  Context.bit_rate:=ABitRate;
end;

function TMediaEncoderCore.ChangeBitRate(ABitRate: Int64): Boolean;
var
  Context: PAVCodecContext;
begin
  Result:=CanChangeBitRate(ABitRate);
  if NOT Result then
    Exit;
  Context:=FEncoder.CodecContext;
  Context.rc_max_rate:=av_rescale(Context.rc_max_rate, ABitRate, Context.bit_rate);
  Context.rc_buffer_size:=Min(av_rescale(Context.rc_buffer_size, ABitRate, Context.bit_rate), High(Integer));
  Context.bit_rate:=ABitRate;
end;

procedure TMediaEncoderCore.SubmitNextVideo(const AFrame: IMediaVideoFrame);
var
  Picture: IMediaPicture;
  Base: TAVRational;
  First, Next: Int64;
begin
  if NOT Assigned(AFrame) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Submit video', 'A video frame is required');
  if FVideo.TimeBase.Known AND Supports(AFrame, IMediaPicture, Picture) AND Picture.PresentationTicks.Known AND (Picture.DurationTicks > 0) then
  begin
    // Both ends are rounded, so that neighbours stay neighbours.
    Base:=NativeRate(Picture.TimeBase);
    First:=av_rescale_q(Picture.PresentationTicks.Value, Base, FEncoder.CodecContext.time_base);
    Next:=av_rescale_q(Picture.PresentationTicks.Value + Picture.DurationTicks, Base, FEncoder.CodecContext.time_base);
    SubmitVideoTicks(AFrame, First, Max(Next - First, 1));
  end else
  if FTiming <> mwtGenerate then
    SubmitVideoAt(AFrame, AFrame.Timestamp, AFrame.Duration)
  else
    SubmitVideo(AFrame, FVideoFrames, 1);
end;

procedure TMediaEncoderCore.SubmitVideoAt(const AFrame: IMediaVideoFrame; const ATimestamp, ADuration: TMediaTime);
var
  EndTime: TMediaTime;
  Clock: TMediaRate;
  First, Next: Int64;

  // Conversion to ticks rounds down, and microseconds are a little too small already.
  function Nearest(const ATime: TMediaTime): Int64;
  begin
    Result:=(ATime.ToTicks(TMediaRate.Create(Clock.Numerator, Clock.Denominator * 2)) + 1) DIV 2;
  end;

begin
  if FTiming = mwtGenerate then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Submit timed video', 'Explicit timing requires the preserve or fixed rate policy');
  if NOT ATimestamp.Valid OR (ATimestamp.Microseconds < 0) OR NOT ADuration.Valid OR (ADuration.Microseconds < 1) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Submit timed video', 'Known nonnegative timestamp and positive duration are required');
  EndTime:=ATimestamp.Add(ADuration);
  if EndTime.Compare(ATimestamp) <= 0 then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Submit timed video', 'Video interval must advance');
  Clock:=TMediaRate.Create(FEncoder.CodecContext.time_base.num, FEncoder.CodecContext.time_base.den);
  First:=ATimestamp.ToTicks(Clock);
  Next:=EndTime.ToTicks(Clock);
  if FTiming = mwtFixedRate then
  begin
    First:=Nearest(ATimestamp);
    Next:=Nearest(EndTime);
  end;
  if Next <= First then
    Next:=First + 1;
  if (FVideoFrames > 0) AND (First <= FLastVideoPTS) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Submit timed video', 'Video timestamps must increase strictly');
  SubmitVideo(AFrame, First, Next - First);
end;

// A picture in the encoder's format: the source's own memory where possible.
function TMediaEncoderCore.PrepareVideo(ASource: PAVFrame): PAVFrame;
var
  Guard: TMediaFloatGuard;
  Code: Integer;
  FullRange: Boolean;
begin
  if IsHDR(ASource.color_trc) AND (FColor.Transfer <> ASource.color_trc) then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Convert video', 'HDR to SDR requires unsupported tone mapping');
  FullRange:=ASource.color_range = AVCOL_RANGE_JPEG;
  if (ASource.format = Ord(FPixelFormat)) AND Assigned(ASource.buf[0]) AND (FullRange = (FColor.ColorRange = AVCOL_RANGE_JPEG)) AND
    ((ASource.colorspace = FColor.Matrix) OR (ASource.colorspace = AVCOL_SPC_UNSPECIFIED) OR (FColor.Matrix = AVCOL_SPC_UNSPECIFIED)) then
  begin
    Result:=av_frame_clone(ASource);
    if NOT Assigned(Result) then
      raise EFFmpegMediaError.Create(mecEncode, 'Convert video', 'Cannot retain picture');
    // The picture was decoded from another stream; its extras describe that one.
    while Result.nb_side_data > 0 do
      av_frame_remove_side_data(Result, Result.side_data^.type_);
    Result.flags:=0;
    Result.sample_aspect_ratio.num:=1;
    Result.sample_aspect_ratio.den:=1;
    Exit;
  end;
  if NOT Assigned(FScaler) then
    FScaler:=TFFmpegScaleContext.Create;
  Guard.Enter;
  try
    Code:=FScaler.Scale(ASource, TFFmpegScaleContext.CreateTask(ASource, ASource.width, ASource.height, FPixelFormat, True, FColor.Matrix,
      FColor.ColorRange, SWS_AREA), Result);
  finally
    Guard.Leave;
  end;
  CheckNative(Code, mecEncode, 'Convert video');
end;

function TMediaEncoderCore.PictureFormat: TMediaPixelFormat;
begin
  Result:=PublicPixelFormat(FPixelFormat);
end;

procedure TMediaEncoderCore.SubmitPicture(AFill: TMediaFillPicture; AUserData: Pointer; ATicks, ADuration: Int64);
var
  I: Integer;
  Layout: TMediaPicturePlanes;
begin
  if FWritingPicture then
    raise EFFmpegMediaError.Create(mecInvalidState, 'Submit picture', 'A picture is being written');
  if NOT Assigned(AFill) OR (ATicks = Low(Int64)) OR (ADuration < 0) OR (ATicks > High(Int64) - ADuration) OR
    ((FVideoFrames > 0) AND (ATicks <= FLastVideoPTS)) OR (FVideoFrames = High(Int64)) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Submit picture', 'A writer, increasing timestamps and a nonnegative duration are required');
  FOperation.RestartTimeout;
  FOperation.Check('Submit picture');
  if NOT Assigned(FPicture) then
  begin
    FPictureLayout:=DescribePlanes(FPixelFormat, FVideo.Width, FVideo.Height);
    FPicture:=av_frame_alloc;
    if NOT Assigned(FPicture) then
      raise EFFmpegMediaError.Create(mecEncode, 'Submit picture', 'Cannot allocate frame');
  end;
  // Reuse storage when the codec has finished reading it. Otherwise obtain
  // fresh planes without copying the previous contents.
  if av_frame_is_writable(FPicture) <= 0 then
  begin
    av_frame_unref(FPicture);
    FPicture.format:=Ord(FPixelFormat);
    FPicture.width:=FVideo.Width;
    FPicture.height:=FVideo.Height;
    CheckNative(av_frame_get_buffer(FPicture, 0), mecEncode, 'Allocate picture');
  end;
  Layout:=FPictureLayout;
  for I:=0 to Layout.Count - 1 do
  begin
    Layout.Planes[I].Data:=FPicture.data[I];
    Layout.Planes[I].Stride:=FPicture.linesize[I];
  end;
  FWritingPicture:=True;
  try
    AFill(Layout, AUserData);
  finally
    FWritingPicture:=False;
  end;
  try
    EncodePicture(FPicture, ATicks, ADuration);
  except
    FFailed:=True;
    raise;
  end;
end;

procedure TMediaEncoderCore.EncodePicture(AFrame: PAVFrame; APTS, ADuration: Int64);
var
  ForceIntra: Boolean;
begin
  if AFrame = FPicture then
    AFrame.flags:=0;
  AFrame.pts:=APTS;
  AFrame.duration:=ADuration;
  TagFrame(AFrame, FColor);
  AFrame.flags:=AFrame.flags AND NOT (AV_FRAME_FLAG_INTERLACED OR AV_FRAME_FLAG_TOP_FIELD_FIRST);
  if FVideo.Scan IN [mscTopFieldFirst, mscBottomFieldFirst] then
    AFrame.flags:=AFrame.flags OR AV_FRAME_FLAG_INTERLACED;
  if FVideo.Scan = mscTopFieldFirst then
    AFrame.flags:=AFrame.flags OR AV_FRAME_FLAG_TOP_FIELD_FIRST;
  ForceIntra:=False;
  if FNextIntraFrame < Length(FIntraFrames) then
    ForceIntra:=FIntraFrames[FNextIntraFrame] = FVideoFrames;
  AFrame.pict_type:=AV_PICTURE_TYPE_NONE;
  if ForceIntra OR FKeyframeWanted then
    AFrame.pict_type:=AV_PICTURE_TYPE_I;
  if FKeyframeWanted then
    AFrame.flags:=AFrame.flags OR AV_FRAME_FLAG_KEY;
  if ADuration > 0 then
  begin
    SetLength(FVideoIntervals, Length(FVideoIntervals) + 1);
    FVideoIntervals[High(FVideoIntervals)].PTS:=APTS;
    FVideoIntervals[High(FVideoIntervals)].Duration:=ADuration;
  end;
  SendFrame(AFrame);
  FKeyframeWanted:=False;
  if ForceIntra then
    Inc(FNextIntraFrame);
  FLastVideoPTS:=APTS;
  Inc(FVideoFrames);
end;

procedure TMediaEncoderCore.SubmitVideo(const AFrame: IMediaVideoFrame; APTS, ADuration: Int64);
var
  Source, Converted: PAVFrame;
  Backing: TBytes;
begin
  if (FKind <> mkVideo) OR NOT Assigned(AFrame) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Submit video', 'Video stream and frame are required');
  if (AFrame.Width <> FVideo.Width) OR (AFrame.Height <> FVideo.Height) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Submit video', 'Frame must match configured dimensions');
  if FVideoFrames = High(Int64) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Submit video', 'Frame index overflow');
  FOperation.RestartTimeout;
  Source:=nil;
  Converted:=nil;
  try
    try
      FOperation.Check('Submit video');
      if Assigned(FOnStart) then
        FOnStart;
      Source:=ReferenceVideo(AFrame, Backing);
      Converted:=PrepareVideo(Source);
      EncodePicture(Converted, APTS, ADuration);
    except
      FFailed:=True;
      raise;
    end;
  finally
    av_frame_free(@Converted);
    av_frame_free(@Source);
  end;
end;

function TMediaEncoderCore.AudioFrame(ASampleCount: Integer): PAVFrame;
var
  Frame: PAVFrame;
  Context: PAVCodecContext;
begin
  Result:=nil;
  if (ASampleCount < 1) OR (ASampleCount > MAX_AUDIO_SAMPLES) then
    raise EFFmpegMediaError.Create(mecEncode, 'Allocate audio', 'Audio block exceeds sample bound');
  Context:=FEncoder.CodecContext;
  Frame:=av_frame_alloc;
  if NOT Assigned(Frame) then
    raise EFFmpegMediaError.Create(mecEncode, 'Allocate audio', 'Cannot allocate audio frame');
  try
    Frame.format:=Ord(Context.sample_fmt);
    Frame.sample_rate:=Context.sample_rate;
    Frame.nb_samples:=ASampleCount;
    CheckNative(av_channel_layout_copy(@Frame.ch_layout, @Context.ch_layout), mecEncode, 'Copy audio layout');
    CheckNative(av_frame_get_buffer(Frame, 0), mecEncode, 'Allocate audio samples');
    Result:=Frame;
    Frame:=nil;
  finally
    av_frame_free(@Frame);
  end;
end;

procedure TMediaEncoderCore.WriteAudioFrames(AFinal: Boolean);
var
  Frame: PAVFrame;
  Available, FrameSize, Count: Integer;
begin
  FrameSize:=FEncoder.CodecContext.frame_size;
  if FrameSize = 0 then
    FrameSize:=1024;
  while True do
  begin
    Available:=av_audio_fifo_size(FFifo);
    if (Available = 0) OR ((Available < FrameSize) AND NOT AFinal) then
      Exit;
    Count:=Min(Available, FrameSize);
    Frame:=AudioFrame(Count);
    try
      if av_audio_fifo_read(FFifo, PPointer(Frame.extended_data), Count) <> Count then
        raise EFFmpegMediaError.Create(mecEncode, 'Read audio FIFO', 'FIFO read did not return the requested sample count');
      if FAudioStartTicks > High(Int64) - FAudioSamples then
        raise EFFmpegMediaError.Create(mecEncode, 'Submit audio', 'Audio timestamp overflow');
      Frame.pts:=FAudioStartTicks + FAudioSamples;
      Frame.duration:=Count;
      if FAudioSamples > High(Int64) - Count then
        raise EFFmpegMediaError.Create(mecEncode, 'Submit audio', 'Sample index overflow');
      // Native send handles short final frames and their discard-padding metadata.
      // Feeding a padded application frame here would lose the true duration.
      SendFrame(Frame);
      Inc(FAudioSamples, Count);
    finally
      av_frame_free(@Frame);
    end;
  end;
end;

procedure TMediaEncoderCore.ConvertAudio(AData: PByte; ASampleCount: Integer);
var
  Guard: TMediaFloatGuard;
  Frame: PAVFrame;
  Capacity, Count: Integer;
  Input: PPByte;
begin
  Input:=nil;
  if Assigned(AData) then
    Input:=@AData;
  repeat
    Capacity:=swr_get_out_samples(FResampler, ASampleCount);
    CheckNative(Capacity, mecEncode, 'Bound audio conversion');
    Capacity:=Max(Capacity, 1);
    Frame:=AudioFrame(Capacity);
    try
      Guard.Enter;
      try
        Count:=swr_convert(FResampler, Frame.extended_data, Capacity, Input, ASampleCount);
      finally
        Guard.Leave;
      end;
      CheckNative(Count, mecEncode, 'Convert audio');
      if av_audio_fifo_size(FFifo) > MAX_AUDIO_SAMPLES - Count then
        raise EFFmpegMediaError.Create(mecEncode, 'Convert audio', 'Pending audio exceeds FIFO bound');
      if (Count > 0) AND (av_audio_fifo_write(FFifo, PPointer(Frame.extended_data), Count) <> Count) then
        raise EFFmpegMediaError.Create(mecEncode, 'Convert audio', 'Cannot write converted samples to FIFO');
      WriteAudioFrames(False);
    finally
      av_frame_free(@Frame);
    end;
    // A non-nil input is consumed once. Nil input drains until no tail remains.
    if Assigned(AData) then
      Exit;
  until Count = 0;
end;

function TMediaEncoderCore.DirectInput: TMediaAudioFormat;
var
  SampleFormat: TMediaSampleFormat;
  Planar: Boolean;
begin
  if FKind <> mkAudio then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Describe audio', 'Audio encoder required');
  if FDirectInput.SampleRate = 0 then
  begin
    SampleFormat:=PublicSampleFormat(Context.sample_fmt, Planar);
    FDirectInput:=TMediaAudioFormat.Create(SampleFormat, Context.sample_rate, PublicLayout(Context.ch_layout), Planar);
  end;
  Result:=FDirectInput;
end;

procedure TMediaEncoderCore.SendPendingSound;
begin
  if NOT Assigned(FPendingSound) then
    Exit;
  try
    FPendingSound.nb_samples:=FPendingSamples;
    FPendingSound.duration:=FPendingSamples;
    SendFrame(FPendingSound);
  finally
    av_frame_free(@FPendingSound);
    FPendingSamples:=0;
  end;
end;

procedure TMediaEncoderCore.SubmitAudioTicks(const APlanes: TMediaSoundPlanes; APresentationTicks: Int64);
var
  Format: TMediaAudioFormat;
  I, Bytes, Capacity, Count, Offset: Integer;
begin
  Format:=DirectInput;
  if Assigned(FResampler) then
    raise EFFmpegMediaError.Create(mecInvalidState, 'Submit audio', 'Cannot mix direct and converted input');
  if (APlanes.SampleCount < 1) OR (APlanes.SampleCount > MAX_AUDIO_SAMPLES) OR
    (FAudioInputSamples > High(Int64) - APlanes.SampleCount) OR (APresentationTicks <= Low(Int64) + MAX_AUDIO_SAMPLES) OR
    (APresentationTicks > High(Int64) - APlanes.SampleCount) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Submit audio', 'Invalid sample count or timestamp');
  CheckPlanes(APlanes, Format, 1);
  Bytes:=av_get_bytes_per_sample(Context.sample_fmt);
  if NOT Format.Planar then
    Bytes:=Bytes * APlanes.Channels;
  Capacity:=Context.frame_size;
  if Capacity = 0 then
    Capacity:=Min(APlanes.SampleCount, AUDIO_INPUT_CHUNK);
  FOperation.RestartTimeout;
  try
    FOperation.Check('Submit audio');
    if Assigned(FOnStart) then
      FOnStart;
    // Keep distinct runs separate, even when the previous block was short.
    if FNextSample <> APresentationTicks then
      SendPendingSound;
    Offset:=0;
    while Offset < APlanes.SampleCount do
    begin
      if NOT Assigned(FPendingSound) then
      begin
        FPendingSound:=AudioFrame(Capacity);
        FPendingSound.pts:=APresentationTicks + Offset;
      end;
      Count:=Min(Capacity - FPendingSamples, APlanes.SampleCount - Offset);
      for I:=0 to APlanes.Count - 1 do
        Move(PByte(NativeUInt(APlanes.Planes[I]) + NativeUInt(Offset * Bytes))^,
          PByte(NativeUInt(FPendingSound.data[I]) + NativeUInt(FPendingSamples * Bytes))^, Count * Bytes);
      Inc(Offset, Count);
      Inc(FPendingSamples, Count);
      if (FPendingSamples = Capacity) OR (Context.frame_size = 0) then
        SendPendingSound;
    end;
    FNextSample:=APresentationTicks + APlanes.SampleCount;
    Inc(FAudioInputSamples, APlanes.SampleCount);
  except
    FFailed:=True;
    raise;
  end;
end;

procedure TMediaEncoderCore.FillStart(const ABuffer: IMediaAudioBuffer);
var
  Silence: TBytes;
  Rate: TMediaRate;
  Missing, Done: Int64;
  Count, SampleBytes: Integer;
begin
  if NOT Assigned(ABuffer) OR AudioStarted OR (FTiming = mwtGenerate) OR NOT ABuffer.Timestamp.Valid OR (ABuffer.SampleRate < 8000) then
    Exit;
  Rate:=TMediaRate.Create(1, ABuffer.SampleRate);
  SampleBytes:=ABuffer.ChannelLayout.Channels * 2;
  if ABuffer.SampleFormat = msfFloat32 then
    SampleBytes:=SampleBytes * 2;
  Missing:=ABuffer.Timestamp.ToTicks(Rate);
  Done:=0;
  while Done < Missing do
  begin
    Count:=ABuffer.SampleRate;
    if Count > Missing - Done then
      Count:=Integer(Missing - Done);
    Silence:=nil;
    SetLength(Silence, Count * SampleBytes);
    SubmitAudio(CreateAudioCopy(Silence, Count, ABuffer.SampleRate, ABuffer.SampleFormat, ABuffer.ChannelLayout,
      TMediaTime.FromTicks(Done, Rate), ABuffer.StreamIndex, False));
    Inc(Done, Count);
  end;
  // The sound may begin between two samples; continue on its own clock.
  if Missing > 0 then
    FAudioAnchor:=ABuffer.Timestamp.Subtract(TMediaTime.FromTicks(Missing, Rate));
end;

procedure TMediaEncoderCore.SubmitAudio(const ABuffer: IMediaAudioBuffer);
var
  Guard: TMediaFloatGuard;
  Bytes: TBytes;
  Layout: TMediaChannelLayout;
  NativeLayout: TAVChannelLayout;
  Format: TAVSampleFormat;
  Context: PAVCodecContext;
  SampleBytes, Offset, Count: Integer;
  Required: Int64;
  Expected: TMediaTime;
  Difference: Int64;
begin
  if (FKind <> mkAudio) OR NOT Assigned(ABuffer) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Submit audio', 'Audio stream and buffer are required');
  if (FAudioInputSamples > 0) AND NOT Assigned(FResampler) then
    raise EFFmpegMediaError.Create(mecInvalidState, 'Submit audio', 'Cannot mix direct and converted input');
  Layout:=ABuffer.ChannelLayout;
  Layout.Validate;
  if (ABuffer.SampleCount < 1) OR (ABuffer.SampleCount > MAX_AUDIO_SAMPLES) OR (ABuffer.SampleRate < 8000) OR
    (ABuffer.SampleRate > 192000) OR NOT (ABuffer.SampleFormat IN [msfS16, msfFloat32]) OR
    NOT (((Layout.Channels = 1) AND (Layout.Name = 'mono')) OR ((Layout.Channels = 2) AND (Layout.Name = 'stereo'))) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Submit audio', 'Input requires bounded packed S16/float, 8-192 kHz and named mono/stereo');
  if Assigned(FResampler) AND ((ABuffer.SampleRate <> FInputRate) OR (Layout.Channels <> FInputChannels) OR (ABuffer.SampleFormat <> FInputFormat)) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Submit audio', 'Input audio format changes require a new writer');
  SampleBytes:=2;
  Format:=AV_SAMPLE_FMT_S16;
  if ABuffer.SampleFormat = msfFloat32 then
  begin
    SampleBytes:=4;
    Format:=AV_SAMPLE_FMT_FLT;
  end;
  SampleBytes:=SampleBytes * Layout.Channels;
  Required:=Int64(ABuffer.SampleCount) * SampleBytes;
  Bytes:=ABuffer.CopyBytes;
  if (Required > MEDIA_MAX_BUFFER_BYTES) OR (Length(Bytes) <> Required) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Submit audio', 'PCM byte count does not match its descriptor');
  if FAudioInputSamples > High(Int64) - ABuffer.SampleCount then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Submit audio', 'Input sample count overflow');
  if FTiming <> mwtGenerate then
  begin
    if NOT ABuffer.Timestamp.Valid OR (ABuffer.Timestamp.Microseconds < 0) then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Submit audio', 'Timestamp preservation requires known nonnegative audio timestamps');
    if Assigned(FResampler) then
    begin
      Expected:=FAudioAnchor.Add(TMediaTime.FromTicks(FAudioInputSamples, TMediaRate.Create(1, FInputRate)));
      Difference:=ABuffer.Timestamp.Subtract(Expected).Microseconds;
      if (Difference < -2) OR (Difference > 2) then
        raise EFFmpegMediaError.Create(mecUnsupported, 'Submit audio', 'Audio timestamp discontinuity is unsupported; submit a continuous sample-count timeline');
    end;
  end;
  FOperation.RestartTimeout;
  try
    FOperation.Check('Submit audio');
    if Assigned(FOnStart) then
      FOnStart;
    if NOT Assigned(FResampler) then
    begin
      Context:=FEncoder.CodecContext;
      NativeLayout:=Default(TAVChannelLayout);
      av_channel_layout_default(@NativeLayout, Layout.Channels);
      try
        CheckNative(swr_alloc_set_opts2(@FResampler, @Context.ch_layout, Context.sample_fmt, Context.sample_rate,
          @NativeLayout, Format, ABuffer.SampleRate, 0, nil), mecUnsupported, 'Allocate encoder resampler');
        Guard.Enter;
        try
          Count:=swr_init(FResampler);
        finally
          Guard.Leave;
        end;
        CheckNative(Count, mecUnsupported, 'Initialize encoder resampler');
      finally
        av_channel_layout_uninit(@NativeLayout);
      end;
      FInputRate:=ABuffer.SampleRate;
      FInputChannels:=Layout.Channels;
      FInputFormat:=ABuffer.SampleFormat;
      if FTiming <> mwtGenerate then
      begin
        FAudioAnchor:=ABuffer.Timestamp;
        FAudioStartTicks:=FAudioAnchor.ToTicks(TMediaRate.Create(1, FAudio.SampleRate));
      end;
    end;
    Offset:=0;
    while Offset < ABuffer.SampleCount do
    begin
      Count:=Min(AUDIO_INPUT_CHUNK, ABuffer.SampleCount - Offset);
      ConvertAudio(@Bytes[Offset * SampleBytes], Count);
      Inc(Offset, Count);
    end;
    Inc(FAudioInputSamples, ABuffer.SampleCount);
  except
    FFailed:=True;
    raise;
  end;
end;

procedure TMediaEncoderCore.RequireCompletePlan;
begin
  if FNextIntraFrame <> Length(FIntraFrames) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Finish writer', 'Intra-frame plan contains an index beyond the submitted video');
end;

procedure TMediaEncoderCore.Finish;
begin
  try
    if (FKind = mkAudio) AND NOT Assigned(FResampler) then
      SendPendingSound
    else if FKind = mkAudio then
    begin
      ConvertAudio(nil, 0);
      WriteAudioFrames(True);
    end;
    Drain;
  except
    FFailed:=True;
    raise;
  end;
end;

end.
