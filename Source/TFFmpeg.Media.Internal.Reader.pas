unit TFFmpeg.Media.Internal.Reader;

interface

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  libavformat,
  libavutil_dict,
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Streams,
  TFFmpeg.Media.Reader;

type
  // Lets a conversion ask for one picture per field once it knows the source.
  IMediaFieldReader = interface
    ['{5B1B0C0E-6C1D-4C55-9C2E-0D1A7E3F4B62}']
    // Both only before the first sample is read. The first decoded picture knows the
    // field order better than the container; everything read for it is kept.
    procedure DetectScan;
    procedure SeparateFields;
  end;

function ProbeLocalFile(const AFilename: String; const ASettings: TMediaInputSettings; const AToken: IMediaCancellationToken): TMediaInfo;
function ProbeOwnedBytes(const ABytes: TBytes; const ASettings: TMediaInputSettings; const AToken: IMediaCancellationToken): TMediaInfo;
function OpenMediaFile(const AFilename: String; const ASettings: TMediaReaderSettings; const AToken: IMediaCancellationToken): IMediaReader;
function OpenMediaStream(const AStream: IMediaInputStream; const ASettings: TMediaReaderSettings; const AToken: IMediaCancellationToken): IMediaReader;
function OpenMediaBytes(const ABytes: TBytes; const ASettings: TMediaReaderSettings; const AToken: IMediaCancellationToken): IMediaReader;
function OpenMediaURL(const AURL: String; const ASettings: TMediaReaderSettings; const AToken: IMediaCancellationToken): IMediaReader;
function ProbeRemoteURL(const AURL: String; const ASettings: TMediaInputSettings; const AToken: IMediaCancellationToken): TMediaInfo;
// Invoked only by a device worker that owns backend registration and COM.
function OpenMediaDevice(const ADeviceName, AFormatName: String; const ASettings: TMediaReaderSettings;
  const AToken: IMediaCancellationToken): IMediaReader;

// How a stream looks behind the deinterlacer.
function DeinterlacedStream(const AStream: TMediaStreamInfo; AMode: TMediaDeinterlace): TMediaStreamInfo;
// Shared native helpers. The caller owns the returned dictionary.
function Snapshot(AContext: PAVFormatContext): TMediaInfo;
function InputOptions(const ASettings: TMediaInputSettings): PAVDictionary;
// Replaces zero with the source's own rate or channel count, within output limits.
procedure ResolveAudioFormat(const AStream: TMediaStreamInfo; var ASampleRate, AChannels: Integer);

implementation

uses
{$IFDEF FPC}
  Math,
{$ELSE}
  System.Math,
{$ENDIF}
  libavcodec,
  libavcodec_codec,
  libavcodec_codec_defs,
  libavcodec_codec_id,
  libavcodec_codec_par,
  libavcodec_packet,
  libavformat_avio,
  libavutil,
  libavutil_channel_layout,
  libavutil_display,
  libavutil_error,
  libavutil_frame,
  libavutil_mathematics,
  libavutil_pixdesc,
  libavutil_pixfmt,
  libavutil_rational,
  libavutil_samplefmt,
  libswscale,
  TFFmpeg.Decoder,
  TFFmpeg.AudioResampler,
  TFFmpeg.VideoScaler,
  TFFmpeg.Media.Events,
  TFFmpeg.Media.Internal.Chapters,
  TFFmpeg.Media.Internal.Events,
  TFFmpeg.Media.Internal.FilterGraph,
  TFFmpeg.Media.Internal.Pixels,
  TFFmpeg.Input,
  TFFmpeg.Utils,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Internal.Frames,
  TFFmpeg.Media.Internal.Native,
  TFFmpeg.Media.Internal.Network;

const
  // Smaller deviations are inaudible, and coarse timestamps cause them all the time.
  GAP_TOLERANCE = 20000;
  // More is a broken clock, such as a wrapped MPEG-TS one.
  MAX_GAP = Int64(12) * 3600 * 1000000;

type
  TMediaSamples = Array of IMediaSample;

  TMediaReaderSession = class(TInterfacedObject, IMediaReader, IMediaFieldReader)
  private
    FInput: TFFmpegInput;
    FOperation: TMediaOperation;
    FDecoders: Array[0..1] of TFFmpegDecoder;
    FStreamIndexes: Array[0..1] of Integer;
    FTimeBases: Array[0..1] of TMediaRate;
    FDrainSent: Array[0..1] of Boolean;
    FDecoderDone: Array[0..1] of Boolean;
    FPacket: PAVPacket;
    FFrame: PAVFrame;
    FPendingDecoder: Integer;
    FDemuxDone: Boolean;
    FInfo: TMediaInfo;
    FSettings: TMediaReaderSettings;
    FOrigin: TMediaTime;
    FOpened: Boolean;
    FFailed: Boolean;
    FDeviceInput: Boolean;
    FLive: Boolean;
    FDamaged: Boolean;
    FTerminal: TMediaReadStatus;
    FResampler: TFFmpegAudioResampler;
    FScaler: TFFmpegScaleContext;
    FResamplerOpen: Boolean;
    FAudioDrained: Boolean;
    FAudioInputLayout: TAVChannelLayout;
    FAudioInputFormat: Integer;
    FAudioInputRate: Integer;
    FAudioAnchor: TMediaTime;
    // After seeking until the first picture or sound of each stream.
    FResuming: Array[0..1] of Boolean;
    FAudioOutputSamples: Int64;
    FAudioInputSamples: Int64;
    FAudioPacketDuration: Boolean;
    // Silence still to deliver, in input samples, before the frame behind the gap.
    FGapSamples: Int64;
    FGapFrame: PAVFrame;
    FGapReported: Boolean;
    FVideoWidth: Integer;
    FVideoHeight: Integer;
    FVideoFormat: Integer;
    // Runs on decoded fields, before their colors are mixed by conversion.
    FPeeking: Boolean;
    FPeeked: TMediaSamples;
    FHeldFrame: PAVFrame;
    FDeinterlacer: TMediaFilterGraph;
    FDeinterlacerFinished: Boolean;
    FDeinterlacerFormat: Array[0..2] of Integer;
    FVideoSourceBase: TMediaRate;
    // Where the next picture belongs, in the decoder's time base.
    FNextPicture: Int64;
    FProgramStream, FDeviates: Boolean;
    FDeviation: Int64;
    procedure CheckPictureTime;
    function ReceivePicture: Integer;
    function ReceiveVideo: Integer;
    procedure CheckColor;
    procedure OpenDeinterlacer;
    procedure DetectScan;
    procedure SeparateFields;
    procedure ReportScan(AScan: TMediaScan);
    procedure ReportDeinterlaced;
    procedure DropPeeked;
    function FrameTime(ADecoder: Integer; AValue: Int64): TMediaTime;
    function VideoSample: IMediaSample;
    function AudioSample(AFlush: Boolean): IMediaSample;
    procedure HoldGap(ALength: Int64; const APosition: TMediaTime);
    procedure NextGapFrame;
    procedure ResetPump;
    function SkipDamage(ACode: Integer): Boolean;
    function SkipRemainder(ADecoder, ACode: Integer): Boolean;
    function Pump(out ASample: IMediaSample): TMediaReadStatus;
  public
    constructor Create(const AFilename: String; const ABytes: TBytes; AUseBytes: Boolean;
      const ASettings: TMediaReaderSettings; const AToken: IMediaCancellationToken; AUseURL: Boolean = False;
      const ADeviceFormat: String = ''; const AStream: IMediaInputStream = nil);
    destructor Destroy; override;
    function GetInfo: TMediaInfo;
    function GetPresentationOrigin: TMediaTime;
    function ReadSample(out ASample: IMediaSample): TMediaReadStatus;
    procedure Seek(const APosition: TMediaTime);
    procedure Close;
  end;

procedure CheckNative(ACode: Integer; const AOperation: String);
begin
  if ACode < 0 then
    raise EFFmpegMediaError.Create(mecInputOutput, AOperation, FFmpegErrorText(ACode), ACode);
end;

function PublicRate(const AValue: TAVRational): TMediaRate;
begin
  Result:=TMediaRate.Unknown;
  if (AValue.num > 0) AND (AValue.den > 0) then
    Result:=TMediaRate.Create(AValue.num, AValue.den);
end;

function PublicTime(AValue: Int64; const ATimeBase: TMediaRate; AEstimated: Boolean = False): TMediaTime;
begin
  Result:=TMediaTime.Unknown;
  if (AValue <> AV_NOPTS_VALUE) AND ATimeBase.Known then
    Result:=TMediaTime.FromTicks(AValue, ATimeBase, AEstimated);
end;

function PublicMetadata(ADictionary: PAVDictionary): TMediaMetadata;
var
  Entry: PAVDictionaryEntry;
  I: Integer;
begin
  Result:=nil;
  SetLength(Result, av_dict_count(ADictionary));
  Entry:=nil;
  I:=0;
  Entry:=av_dict_iterate(ADictionary, Entry);
  while Assigned(Entry) do
  begin
    Result[I]:=TMediaMetadataEntry.Create(UTF8PtrToString(Entry.key), UTF8PtrToString(Entry.value));
    Inc(I);
    Entry:=av_dict_iterate(ADictionary, Entry);
  end;
end;

function PublicLayout(const ALayout: TAVChannelLayout): TMediaChannelLayout;
var
  Buffer: Array[0..2047] of AnsiChar;
  Names: TMediaStrings;
  I, Required: Integer;
  Description: UTF8String;
begin
  Result:=Default(TMediaChannelLayout);
  if ALayout.nb_channels <= 0 then
    Exit;
  if (ALayout.order <> AV_CHANNEL_ORDER_UNSPEC) AND (ALayout.nb_channels <= MEDIA_MAX_CHANNELS) then
  begin
    SetLength(Names, ALayout.nb_channels);
    for I:=0 to ALayout.nb_channels - 1 do
    begin
      FillChar(Buffer, SizeOf(Buffer), 0);
      CheckNative(av_channel_name(@Buffer[0], SizeOf(Buffer), av_channel_layout_channel_from_index(@ALayout, I)), 'Describe channel');
      Names[I]:=UTF8PtrToString(@Buffer[0]);
    end;
  end;
  FillChar(Buffer, SizeOf(Buffer), 0);
  Required:=av_channel_layout_describe(@ALayout, @Buffer[0], SizeOf(Buffer));
  CheckNative(Required, 'Describe channel layout');
  if Required < SizeOf(Buffer) then
    Description:=UTF8String(PAnsiChar(@Buffer[0]))
  else
  begin
    if Required > 1024 * 1024 then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Probe layout', 'Channel description exceeds the 1 MiB metadata limit');
    SetLength(Description, Required + 1);
    CheckNative(av_channel_layout_describe(@ALayout, PAnsiChar(Description), Length(Description)), 'Describe channel layout');
  end;
  Result:=TMediaChannelLayout.Described(ALayout.nb_channels, UTF8PtrToString(PAnsiChar(Description)), Names);
end;

function PublicKind(AKind: TAVMediaType): TMediaKind;
begin
  Result:=mkUnknown;
  case AKind of
    AVMEDIA_TYPE_VIDEO: Result:=mkVideo;
    AVMEDIA_TYPE_AUDIO: Result:=mkAudio;
    AVMEDIA_TYPE_SUBTITLE: Result:=mkSubtitle;
    AVMEDIA_TYPE_ATTACHMENT: Result:=mkAttachment;
    AVMEDIA_TYPE_DATA: Result:=mkData;
  end;
end;

function PublicDispositions(AFlags: Integer): TMediaStrings;
var
  I, Count: Integer;
  Flag: Cardinal;
  Name: String;
begin
  Result:=nil;
  Count:=0;
  for I:=0 to 30 do
  begin
    Flag:=Cardinal(1) SHL I;
    if (Cardinal(AFlags) AND Flag) <> 0 then
    begin
      Name:=UTF8PtrToString(av_disposition_to_string(Integer(Flag)));
      if Name = '' then
        Name:='unknown-bit-' + IntToStr(I);
      SetLength(Result, Count + 1);
      Result[Count]:=Name;
      Inc(Count);
    end;
  end;
end;

function DisplayAspect(AWidth, AHeight: Integer; const APixelAspect: TMediaRate): TMediaRate;
var
  Numerator, Denominator, LeftValue, RightValue, Remainder: Int64;
begin
  Result:=TMediaRate.Unknown;
  if (AWidth <= 0) OR (AHeight <= 0) OR NOT APixelAspect.Known then
    Exit;
  Numerator:=Int64(AWidth) * APixelAspect.Numerator;
  Denominator:=Int64(AHeight) * APixelAspect.Denominator;
  LeftValue:=Numerator;
  RightValue:=Denominator;
  while RightValue <> 0 do
  begin
    Remainder:=LeftValue MOD RightValue;
    LeftValue:=RightValue;
    RightValue:=Remainder;
  end;
  Numerator:=Numerator DIV LeftValue;
  Denominator:=Denominator DIV LeftValue;
  if (Numerator <= High(Integer)) AND (Denominator <= High(Integer)) then
    Result:=TMediaRate.Create(Integer(Numerator), Integer(Denominator));
end;

function StreamSnapshot(AStream: PAVStream; AEstimatedDuration: Boolean): TMediaStreamInfo;
var
  Parameters: PAVCodecParameters;
  Color: TMediaColorInfo;
  SideData: PAVPacketSideData;
  Matrix: Array[0..8] of Integer;
  Values: Array[0..8] of Double;
  Angle: Double;
  I: Integer;
begin
  Result:=Default(TMediaStreamInfo);
  Parameters:=AStream.codecpar;
  Result.Index:=AStream.index;
  Result.Metadata:=PublicMetadata(AStream.metadata);
  Result.Language:=DictValue(AStream.metadata, 'language');
  Result.TimeBase:=PublicRate(AStream.time_base);
  Result.Duration:=PublicTime(AStream.duration, Result.TimeBase, AEstimatedDuration);
  Result.StartTime:=PublicTime(AStream.start_time, Result.TimeBase);
  Result.AttachedArt:=(AStream.disposition AND AV_DISPOSITION_ATTACHED_PIC) <> 0;
  Result.DefaultTrack:=(AStream.disposition AND AV_DISPOSITION_DEFAULT) <> 0;
  Result.Dispositions:=PublicDispositions(AStream.disposition);
  if AStream.nb_frames > 0 then
    Result.FrameCount:=TMediaOptionalInt64.Create(AStream.nb_frames);
  if NOT Assigned(Parameters) then
    Exit;

  Result.Kind:=PublicKind(Parameters.codec_type);
  Result.CodecName:=UTF8PtrToString(avcodec_get_name(Parameters.codec_id));
  if (Parameters.codec_type = AVMEDIA_TYPE_VIDEO) AND (Parameters.format >= 0) AND (Parameters.format < Ord(AV_PIX_FMT_NB)) then
    Result.PixelFormatName:=UTF8PtrToString(av_get_pix_fmt_name(TAVPixelFormat(Parameters.format)));
  if (Parameters.codec_type = AVMEDIA_TYPE_AUDIO) AND (Parameters.format >= 0) AND (Parameters.format < Ord(AV_SAMPLE_FMT_NB)) then
    Result.SampleFormatName:=UTF8PtrToString(av_get_sample_fmt_name(TAVSampleFormat(Parameters.format)));
  Result.BitsPerSample:=Parameters.bits_per_coded_sample;
  if (Result.BitsPerSample <= 0) AND (Parameters.codec_type = AVMEDIA_TYPE_AUDIO) then
    Result.BitsPerSample:=av_get_bits_per_sample(Parameters.codec_id);
  Result.Profile:=UTF8PtrToString(avcodec_profile_name(Parameters.codec_id, Parameters.profile));
  Result.DecoderAvailable:=Assigned(avcodec_find_decoder(Parameters.codec_id));
  if Parameters.bit_rate > 0 then
    Result.BitRate:=TMediaOptionalInt64.Create(Parameters.bit_rate);
  Result.Width:=Parameters.width;
  Result.Height:=Parameters.height;
  Result.FrameRate:=PublicRate(AStream.avg_frame_rate);
  // The first letter is the field shown first, whatever FFmpeg's comments say.
  if Parameters.field_order IN [AV_FIELD_TT, AV_FIELD_TB] then
    Result.Scan:=mscTopFieldFirst;
  if Parameters.field_order IN [AV_FIELD_BB, AV_FIELD_BT] then
    Result.Scan:=mscBottomFieldFirst;
  Result.PixelAspect:=PublicRate(AStream.sample_aspect_ratio);
  if NOT Result.PixelAspect.Known then
    Result.PixelAspect:=PublicRate(Parameters.sample_aspect_ratio);
  Result.DisplayAspect:=DisplayAspect(Result.Width, Result.Height, Result.PixelAspect);
  Result.SampleRate:=Parameters.sample_rate;
  Result.ChannelLayout:=PublicLayout(Parameters.ch_layout);

  Color:=Default(TMediaColorInfo);
  Color.Matrix:=UTF8PtrToString(av_color_space_name(Parameters.color_space));
  Color.RangeName:=UTF8PtrToString(av_color_range_name(Parameters.color_range));
  Color.Primaries:=UTF8PtrToString(av_color_primaries_name(Parameters.color_primaries));
  Color.Transfer:=UTF8PtrToString(av_color_transfer_name(Parameters.color_trc));
  Color.ChromaLocation:=UTF8PtrToString(av_chroma_location_name(Parameters.chroma_location));
  Result.Color:=Color;

  SideData:=av_packet_side_data_get(Parameters.coded_side_data, Parameters.nb_coded_side_data, AV_PKT_DATA_DISPLAYMATRIX);
  if Assigned(SideData) AND (SideData.size >= SizeOf(Matrix)) then
  begin
    Move(SideData.data^, Matrix, SizeOf(Matrix));
    for I:=0 to 8 do
      if (I MOD 3) = 2 then
        Values[I]:=Matrix[I] / 1073741824.0
      else
        Values[I]:=Matrix[I] / 65536.0;
    Result.DisplayTransform:=TMediaDisplayTransform.Create(Values);
    Angle:=av_display_rotation_get(@Matrix[0]);
    Result.RotationKnown:=NOT IsNan(Angle) AND NOT IsInfinite(Angle);
    if Result.RotationKnown then
      Result.RotationDegrees:=Angle;
  end;
end;

function Snapshot(AContext: PAVFormatContext): TMediaInfo;
var
  Streams: TMediaStreams;
  I: Integer;
  Estimated: Boolean;
begin
  Result:=Default(TMediaInfo);
  if Assigned(AContext.iformat) then
  begin
    Result.FormatName:=UTF8PtrToString(AContext.iformat.name);
    Result.FormatDescription:=UTF8PtrToString(AContext.iformat.long_name);
  end;
  Estimated:=AContext.duration_estimation_method = AVFMT_DURATION_FROM_BITRATE;
  Result.Duration:=PublicTime(AContext.duration, TMediaRate.Create(1, 1000000), Estimated);
  Result.StartTime:=PublicTime(AContext.start_time, TMediaRate.Create(1, 1000000));
  if AContext.bit_rate > 0 then
    Result.BitRate:=TMediaOptionalInt64.Create(AContext.bit_rate, True);
  Result.Seekable:=Assigned(AContext.pb) AND ((AContext.pb.seekable AND AVIO_SEEKABLE_NORMAL) <> 0);
  if Assigned(AContext.iformat) AND ((AContext.iformat.flags AND AVFMT_NOTIMESTAMPS) <> 0) then
    Result.Seekable:=False;
  Result.Metadata:=PublicMetadata(AContext.metadata);
  SetLength(Streams, AContext.nb_streams);
  for I:=0 to Length(Streams) - 1 do
    Streams[I]:=StreamSnapshot(PPtrIdx(AContext.streams, I), Estimated);
  Result.Streams:=Streams;
  Result.Chapters:=ReadChapters(AContext);
end;

function InputOptions(const ASettings: TMediaInputSettings): PAVDictionary;
var
  Options: TMediaOptions;
  I: Integer;
begin
  Result:=nil;
  try
    // Some demuxers return success after refusing additional streams. Reserve
    // one sentinel slot so an overflow cannot masquerade as a complete snapshot.
    CheckNative(av_dict_set(@Result, 'max_streams', PAnsiChar(AnsiString(IntToStr(ASettings.MaxStreams + 1))), 0), 'Set stream limit');
    CheckNative(av_dict_set(@Result, 'probesize', PAnsiChar(AnsiString(IntToStr(ASettings.MaxProbeBytes))), 0), 'Set probe limit');
    Options:=ASettings.Options;
    for I:=0 to Length(Options) - 1 do
      CheckNative(av_dict_set(@Result, PAnsiChar(StringToUTF8String(Options[I].Key)),
        PAnsiChar(StringToUTF8String(Options[I].Value)), 0), 'Set demuxer option');
  except
    av_dict_free(@Result);
    raise;
  end;
end;

function ProbeInput(const AFilename: String; const ABytes: TBytes; AUseBytes: Boolean;
  const ASettings: TMediaInputSettings; const AToken: IMediaCancellationToken; AUseURL: Boolean = False): TMediaInfo;
var
  Input: TFFmpegInput;
  Operation: TMediaOperation;
  Options: PAVDictionary;
  Entry: PAVDictionaryEntry;
  Code: Integer;
  OperationName: String;
begin
  Result:=Default(TMediaInfo);
  ASettings.Validate;
  if AUseURL then
  begin
    OperationName:='Probe URL';
    ValidateSourceURL(AFilename);
  end else
  if AUseBytes then
  begin
    OperationName:='Probe bytes';
    if (Length(ABytes) = 0) OR (Length(ABytes) > MEDIA_MAX_BUFFER_BYTES) then
      raise EFFmpegMediaError.Create(mecInvalidSettings, OperationName, 'Encoded input must contain 1 byte to 256 MiB');
  end else
  begin
    OperationName:='Probe file';
    if (AFilename = '') OR (Pos(#0, AFilename) > 0) then
      raise EFFmpegMediaError.Create(mecInvalidSettings, OperationName, 'A literal local filename without NUL is required');
  end;

  Operation:=TMediaOperation.Create(AToken, ASettings.TimeoutMilliseconds);
  try
    Operation.Check(OperationName);
    Input:=TFFmpegInput.Create;
    try
      Options:=InputOptions(ASettings);
      try
        if AUseURL then
          Code:=ProbeSource(Input, AFilename, True, Options, ASettings, Operation)
        else
        if AUseBytes then
          Code:=Input.ProbeBytes(ABytes, Options, Operation.Interrupt)
        else
          Code:=Input.ProbeFile(AFilename, Options, Operation.Interrupt);
        Operation.Check(OperationName);
        CheckNative(Code, OperationName);
        Entry:=av_dict_iterate(Options, nil);
        if Assigned(Entry) then
          raise EFFmpegMediaError.Create(mecInvalidSettings, OperationName, 'Unconsumed demuxer option: ' + UTF8PtrToString(Entry.key));
        if Int64(Input.FormatContext.nb_streams) > ASettings.MaxStreams then
          raise EFFmpegMediaError.Create(mecUnsupported, OperationName, 'Stream limit exceeded');
        Result:=Snapshot(Input.FormatContext);
        Operation.Check(OperationName);
      finally
        av_dict_free(@Options);
      end;
    finally
      // Contexts borrow the interrupt state and must close before its release.
      Input.Free;
    end;
  finally
    Operation.Free;
  end;
end;

function ProbeLocalFile(const AFilename: String; const ASettings: TMediaInputSettings; const AToken: IMediaCancellationToken): TMediaInfo;
begin
  Result:=ProbeInput(AFilename, nil, False, ASettings, AToken);
end;

function ProbeOwnedBytes(const ABytes: TBytes; const ASettings: TMediaInputSettings; const AToken: IMediaCancellationToken): TMediaInfo;
begin
  Result:=ProbeInput('', ABytes, True, ASettings, AToken);
end;

procedure ResolveAudioFormat(const AStream: TMediaStreamInfo; var ASampleRate, AChannels: Integer);
begin
  if ASampleRate = 0 then
  begin
    ASampleRate:=48000;
    if AStream.SampleRate > 0 then
      ASampleRate:=Max(8000, Min(192000, AStream.SampleRate));
  end;
  if AChannels = 0 then
  begin
    AChannels:=2;
    if AStream.ChannelLayout.Channels = 1 then
      AChannels:=1;
  end;
end;

constructor TMediaReaderSession.Create(const AFilename: String; const ABytes: TBytes; AUseBytes: Boolean;
  const ASettings: TMediaReaderSettings; const AToken: IMediaCancellationToken; AUseURL: Boolean; const ADeviceFormat: String;
  const AStream: IMediaInputStream);
var
  Options: PAVDictionary;
  Entry: PAVDictionaryEntry;
  Stream: PAVStream;
  Streams: TMediaStreams;
  I, Code, Threads, ThreadType: Integer;
  PresentationStart: TMediaTime;
  SampleRate, Channels: Integer;
begin
  inherited Create;
  FPendingDecoder:=-1;
  FStreamIndexes[0]:=-1;
  FStreamIndexes[1]:=-1;
  ASettings.Validate;
  if Assigned(AStream) then
  begin
    if AStream.Size <= 0 then raise EFFmpegMediaError.Create(mecInvalidSettings, 'Open reader', 'A nonempty seekable stream is required');
  end else if AUseURL then
    ValidateSourceURL(AFilename)
  else
  if AUseBytes then
  begin
    if (Length(ABytes) = 0) OR (Length(ABytes) > MEDIA_MAX_BUFFER_BYTES) then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Open reader', 'Encoded input must contain 1 byte to 256 MiB');
  end else
  if (AFilename = '') OR (Pos(#0, AFilename) > 0) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Open reader', 'A literal local filename without NUL is required');

  FSettings:=ASettings;
  FDeviceInput:=ADeviceFormat <> '';
  FLive:=AUseURL AND IsLiveAddress(AFilename);
  FOperation:=TMediaOperation.Create(AToken, ASettings.Input.TimeoutMilliseconds);
  FOperation.Check('Open reader');
  FInput:=TFFmpegInput.Create;
  Options:=InputOptions(ASettings.Input);
  try
    if Assigned(AStream) then
      Code:=FInput.ProbeStream(AStream, Options, FOperation.Interrupt)
    else if ADeviceFormat <> '' then
      Code:=FInput.ProbeDevice(AFilename, ADeviceFormat, Options, FOperation.Interrupt)
    else
    if AUseURL then
      Code:=ProbeSource(FInput, AFilename, True, Options, ASettings.Input, FOperation)
    else
    if AUseBytes then
      Code:=FInput.ProbeBytes(ABytes, Options, FOperation.Interrupt)
    else
      Code:=FInput.ProbeFile(AFilename, Options, FOperation.Interrupt);
    FOperation.Check('Open reader');
    CheckNative(Code, 'Open reader');
    Entry:=av_dict_iterate(Options, nil);
    if Assigned(Entry) then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Open reader', 'Unconsumed demuxer option: ' + UTF8PtrToString(Entry.key));
    if Int64(FInput.FormatContext.nb_streams) > ASettings.Input.MaxStreams then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Open reader', 'Stream limit exceeded');
    FInfo:=Snapshot(FInput.FormatContext);
  finally
    av_dict_free(@Options);
  end;

  FStreamIndexes[0]:=TMediaProbe.SelectStream(FInfo, mkVideo, ASettings.VideoStreamIndex);
  FStreamIndexes[1]:=TMediaProbe.SelectStream(FInfo, mkAudio, ASettings.AudioStreamIndex);
  if (FStreamIndexes[0] < 0) AND (FStreamIndexes[1] < 0) then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Open reader', 'No selected decodable audio/video stream');
  FOrigin:=TMediaTime.Unknown;
  if ASettings.Deinterlace <> mdiOff then
    ReportDeinterlaced;
  Streams:=FInfo.Streams;
  for I:=0 to Length(Streams) - 1 do
    if ((Streams[I].Index = FStreamIndexes[0]) OR (Streams[I].Index = FStreamIndexes[1])) AND Streams[I].StartTime.Valid then
    begin
      PresentationStart:=Streams[I].StartTime;
      // libavformat already advances the start time past encoder priming that the
      // decoder trims. Adding the codec delay here would shift every timestamp.
      if NOT FOrigin.Valid OR (PresentationStart.Compare(FOrigin) < 0) then
        FOrigin:=PresentationStart;
    end;
  for I:=0 to Length(Streams) - 1 do
    if Streams[I].Index = FStreamIndexes[1] then
    begin
      SampleRate:=FSettings.SampleRate;
      Channels:=FSettings.Channels;
      ResolveAudioFormat(Streams[I], SampleRate, Channels);
      FSettings.SampleRate:=SampleRate;
      FSettings.Channels:=Channels;
    end;
  if NOT FOrigin.Valid then
    FOrigin:=FInfo.StartTime;
  if NOT FOrigin.Valid then
    FOrigin:=TMediaTime.FromMicroseconds(0);

  for I:=0 to 1 do
    if FStreamIndexes[I] >= 0 then
    begin
      Stream:=PPtrIdx(FInput.FormatContext.streams, FStreamIndexes[I]);
      if (I = 1) AND (Stream.codecpar.ch_layout.nb_channels > MEDIA_MAX_CHANNELS) then
        raise EFFmpegMediaError.Create(mecUnsupported, 'Open reader', 'Selected audio exceeds the 32-channel input limit');
      FTimeBases[I]:=PublicRate(Stream.time_base);
      if I = 0 then
      begin
        FVideoSourceBase:=FTimeBases[0];
        FProgramStream:=UTF8PtrToString(FInput.FormatContext.iformat.name) = 'mpeg';
      end;
      if I = 1 then
        FAudioPacketDuration:=(Stream.codecpar.codec_id = AV_CODEC_ID_AAC) AND
          (Pos(',mov,', ',' + UTF8PtrToString(FInput.FormatContext.iformat.name) + ',') > 0);
      FDecoders[I]:=TFFmpegDecoder.Create;
      Threads:=1;
      ThreadType:=FF_THREAD_FRAME OR FF_THREAD_SLICE;
      if I = 0 then
        Threads:=0;
      // Pictures decoded side by side come later, which matters while they arrive,
      // and report damage later, which the start inside a program stream causes.
      if FLive OR (ADeviceFormat <> '') OR FProgramStream then
        ThreadType:=FF_THREAD_SLICE;
      Code:=FDecoders[I].OpenLimited(avcodec_find_decoder(Stream.codecpar.codec_id), Stream.codecpar,
        MEDIA_MAX_PIXELS, MEDIA_MAX_BUFFER_BYTES DIV (MEDIA_MAX_CHANNELS * 8), Stream.time_base, Threads, ThreadType);
      if Code < 0 then
        raise EFFmpegMediaError.Create(mecDecode, 'Open decoder', FFmpegErrorText(Code), Code);
    end;

  FResampler:=TFFmpegAudioResampler.Create;
  FScaler:=TFFmpegScaleContext.Create;
  FPacket:=av_packet_alloc;
  FFrame:=av_frame_alloc;
  FGapFrame:=av_frame_alloc;
  FHeldFrame:=av_frame_alloc;
  if NOT Assigned(FPacket) OR NOT Assigned(FFrame) OR NOT Assigned(FGapFrame) OR NOT Assigned(FHeldFrame) then
    raise EFFmpegMediaError.Create(mecDecode, 'Open reader', 'Cannot allocate decode buffers');
  ResetPump;
  FOperation.Check('Open reader');
  FOpened:=True;
end;

destructor TMediaReaderSession.Destroy;
begin
  Close;
  inherited Destroy;
end;

function OpenMediaDevice(const ADeviceName, AFormatName: String; const ASettings: TMediaReaderSettings;
  const AToken: IMediaCancellationToken): IMediaReader;
begin
  Result:=TMediaReaderSession.Create(ADeviceName, nil, False, ASettings, AToken, False, AFormatName);
end;

procedure TMediaReaderSession.Close;
var
  I: Integer;
begin
  FOpened:=False;
  av_packet_free(@FPacket);
  av_frame_free(@FFrame);
  av_frame_free(@FGapFrame);
  av_frame_free(@FHeldFrame);
  FResampler.Free;
  FResampler:=nil;
  FreeAndNil(FScaler);
  FreeAndNil(FDeinterlacer);
  av_channel_layout_uninit(@FAudioInputLayout);
  for I:=0 to 1 do
  begin
    FDecoders[I].Free;
    FDecoders[I]:=nil;
  end;
  FInput.Free;
  FInput:=nil;
  // The input's native callbacks borrow this state until input close completes.
  FOperation.Free;
  FOperation:=nil;
end;

function TMediaReaderSession.GetInfo: TMediaInfo;
begin
  Result:=FInfo;
end;

function TMediaReaderSession.GetPresentationOrigin: TMediaTime;
begin
  Result:=FOrigin;
end;

procedure TMediaReaderSession.ResetPump;
var
  I: Integer;
begin
  av_packet_unref(FPacket);
  av_frame_unref(FFrame);
  av_frame_unref(FGapFrame);
  FGapSamples:=0;
  FPendingDecoder:=-1;
  FDemuxDone:=False;
  for I:=0 to 1 do
  begin
    FDecoderDone[I]:=FStreamIndexes[I] < 0;
    FDrainSent[I]:=False;
  end;
  FResampler.Close;
  FResamplerOpen:=False;
  FAudioDrained:=FStreamIndexes[1] < 0;
  av_channel_layout_uninit(@FAudioInputLayout);
  FNextPicture:=AV_NOPTS_VALUE;
  FDeviates:=False;
  FAudioAnchor:=TMediaTime.Unknown;
  FAudioOutputSamples:=0;
  FAudioInputSamples:=0;
  FVideoWidth:=0;
  FVideoHeight:=0;
  FVideoFormat:=-1;
  FreeAndNil(FDeinterlacer);
  FDeinterlacerFinished:=False;
  FTimeBases[0]:=FVideoSourceBase;
end;

function TMediaReaderSession.FrameTime(ADecoder: Integer; AValue: Int64): TMediaTime;
begin
  Result:=PublicTime(AValue, FTimeBases[ADecoder]);
  if Result.Valid then
    Result:=Result.Subtract(FOrigin);
end;

function DeinterlacedStream(const AStream: TMediaStreamInfo; AMode: TMediaDeinterlace): TMediaStreamInfo;
begin
  Result:=AStream;
  if AMode = mdiOff then
    Exit;
  if (AMode = mdiFields) AND (AStream.Scan <> mscProgressive) AND AStream.FrameRate.Known then
    Result.FrameRate:=TMediaRate.Create(Int64(AStream.FrameRate.Numerator) * 2, AStream.FrameRate.Denominator);
  Result.Scan:=mscProgressive;
end;

procedure TMediaReaderSession.ReportScan(AScan: TMediaScan);
var
  Streams: TMediaStreams;
  I: Integer;
begin
  Streams:=FInfo.Streams;
  for I:=0 to Length(Streams) - 1 do
    if Streams[I].Index = FStreamIndexes[0] then
      Streams[I].Scan:=AScan;
  FInfo.Streams:=Streams;
end;

procedure TMediaReaderSession.ReportDeinterlaced;
var
  Streams: TMediaStreams;
  I: Integer;
begin
  Streams:=FInfo.Streams;
  for I:=0 to Length(Streams) - 1 do
    if Streams[I].Index = FStreamIndexes[0] then
      Streams[I]:=DeinterlacedStream(Streams[I], FSettings.Deinterlace);
  FInfo.Streams:=Streams;
end;

procedure TMediaReaderSession.DropPeeked;
begin
  FPeeked:=nil;
  av_frame_unref(FHeldFrame);
end;

procedure TMediaReaderSession.DetectScan;
const
  MAX_PEEKED = 1000;
var
  Samples: TMediaSamples;
  Sample: IMediaSample;
begin
  if (FStreamIndexes[0] < 0) OR (FSettings.Deinterlace <> mdiOff) OR Assigned(FPeeked) then
    Exit;
  Samples:=nil;
  FPeeking:=True;
  try
    while (Length(Samples) < MAX_PEEKED) AND (ReadSample(Sample) = mrsSample) do
    begin
      SetLength(Samples, Length(Samples) + 1);
      Samples[High(Samples)]:=Sample;
      if Sample.Kind = mkVideo then
        Break;
    end;
  finally
    FPeeking:=False;
  end;
  FPeeked:=Samples;
  if Assigned(FHeldFrame.buf[0]) AND ((FHeldFrame.flags AND AV_FRAME_FLAG_INTERLACED) <> 0) then
    if (FHeldFrame.flags AND AV_FRAME_FLAG_TOP_FIELD_FIRST) <> 0 then
      ReportScan(mscTopFieldFirst)
    else
      ReportScan(mscBottomFieldFirst);
end;

procedure TMediaReaderSession.SeparateFields;
begin
  FSettings.Deinterlace:=mdiFields;
  ReportDeinterlaced;
  if NOT Assigned(FHeldFrame.buf[0]) then
    Exit;
  // The picture that was looked at goes through the deinterlacer after all.
  SetLength(FPeeked, Length(FPeeked) - 1);
  FDecoderDone[0]:=False;
end;

procedure TMediaReaderSession.OpenDeinterlacer;
const
  MODES: Array[TMediaDeinterlace] of UTF8String = ('', 'send_frame', 'send_field');
var
  Base, Rate: TAVRational;
begin
  FreeAndNil(FDeinterlacer);
  Base.num:=FVideoSourceBase.Numerator;
  Base.den:=FVideoSourceBase.Denominator;
  Rate:=PPtrIdx(FInput.FormatContext.streams, FStreamIndexes[0]).avg_frame_rate;
  FDeinterlacer:=TMediaFilterGraph.Create(True, FFrame, Base, Rate, '[in]bwdif=mode=' + MODES[FSettings.Deinterlace] +
    ':deint=interlaced[out]', []);
  Base:=FDeinterlacer.TimeBase;
  FTimeBases[0]:=TMediaRate.Create(Base.num, Base.den);
  FDeinterlacerFormat[0]:=FFrame.width;
  FDeinterlacerFormat[1]:=FFrame.height;
  FDeinterlacerFormat[2]:=FFrame.format;
end;

// A packet may begin between the headers of a picture and the picture itself. FFmpeg
// then gives it the time of the next one, so a single deviating time is not believed.
procedure TMediaReaderSession.CheckPictureTime;
var
  Deviation: Int64;
begin
  if NOT FProgramStream OR (FNextPicture = AV_NOPTS_VALUE) OR (FFrame.best_effort_timestamp = AV_NOPTS_VALUE) then
    Exit;
  Deviation:=FFrame.best_effort_timestamp - FNextPicture;
  if Abs(Deviation) <= FFrame.duration DIV 2 then
  begin
    FDeviates:=False;
    Exit;
  end;
  if FDeviates AND (Abs(Deviation - FDeviation) <= FFrame.duration DIV 2) then
  begin
    FDeviates:=False;
    Exit;
  end;
  FDeviates:=True;
  FDeviation:=Deviation;
  FFrame.best_effort_timestamp:=FNextPicture;
end;

// Program streams only store a time now and then; the pictures between follow on.
function TMediaReaderSession.ReceivePicture: Integer;
begin
  if Assigned(FHeldFrame.buf[0]) AND (FSettings.Deinterlace <> mdiOff) then
  begin
    av_frame_move_ref(FFrame, FHeldFrame);
    Exit(0);
  end;
  Result:=FDecoders[0].ReceiveFrame(FFrame);
  if Result < 0 then
    Exit;
  CheckPictureTime;
  if FFrame.best_effort_timestamp = AV_NOPTS_VALUE then
    FFrame.best_effort_timestamp:=FNextPicture;
  FNextPicture:=AV_NOPTS_VALUE;
  if (FFrame.best_effort_timestamp <> AV_NOPTS_VALUE) AND (FFrame.duration > 0) AND
    (FFrame.best_effort_timestamp <= High(Int64) - FFrame.duration) then
    FNextPicture:=FFrame.best_effort_timestamp + FFrame.duration;
end;

// Returns decoder codes: a deinterlaced picture in FFrame, EAGAIN or EOF.
function TMediaReaderSession.ReceiveVideo: Integer;
var
  Ended: Boolean;
begin
  while True do
  begin
    if Assigned(FDeinterlacer) then
    begin
      if FDeinterlacer.Receive(FFrame, Ended) then
      begin
        FFrame.best_effort_timestamp:=FFrame.pts;
        Exit(0);
      end;
      if Ended then
        Exit(AVERROR_EOF);
    end;
    Result:=ReceivePicture;
    if (Result = AVERROR_EOF) AND Assigned(FDeinterlacer) AND NOT FDeinterlacerFinished then
    begin
      FDeinterlacerFinished:=True;
      FDeinterlacer.Finish;
      Continue;
    end;
    if Result < 0 then
      Exit;
    if FFrame.decode_error_flags <> 0 then
      Exit;
    if NOT Assigned(FDeinterlacer) then
      OpenDeinterlacer
    else
    if (FDeinterlacerFormat[0] <> FFrame.width) OR (FDeinterlacerFormat[1] <> FFrame.height) OR (FDeinterlacerFormat[2] <> FFrame.format) then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Deinterlace', 'The picture format changes within the source');
    FFrame.pts:=FFrame.best_effort_timestamp;
    FDeinterlacer.Send(FFrame);
    av_frame_unref(FFrame);
  end;
end;

procedure TMediaReaderSession.CheckColor;
begin
  if (FFrame.color_trc = AVCOL_TRC_SMPTE2084) OR (FFrame.color_trc = AVCOL_TRC_ARIB_STD_B67) then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Read video', 'HDR to SDR conversion requires tone mapping, which is unsupported; mpfNative delivers HDR pictures');
  if NOT (FFrame.colorspace IN [AVCOL_SPC_RGB, AVCOL_SPC_BT709, AVCOL_SPC_UNSPECIFIED, AVCOL_SPC_FCC,
    AVCOL_SPC_BT470BG, AVCOL_SPC_SMPTE170M, AVCOL_SPC_SMPTE240M, AVCOL_SPC_BT2020_NCL]) then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Read video', 'Unsupported source color matrix');
end;

function TMediaReaderSession.VideoSample: IMediaSample;
var
  Converted: PAVFrame;
  Task: TFFmpegScaleTask;
  PixelFormat: TAVPixelFormat;
  Changed, FullRange: Boolean;
  Duration: TMediaTime;
  Code, I: Integer;
  Streams: TMediaStreams;
  Stream: TMediaStreamInfo;
  Transform: TMediaDisplayTransform;
  Aspect: TMediaRate;
  Color: TMediaColorInfo;
  SideData: PAVFrameSideData;
  Angle: Double;
  J: Integer;
begin
  Result:=nil;
  if FSettings.PixelFormat <> mpfNative then
    CheckColor;
  if FPeeking then
    CheckNative(av_frame_ref(FHeldFrame, FFrame), 'Read video');

  Changed:=(FVideoWidth <> 0) AND ((FVideoWidth <> FFrame.width) OR (FVideoHeight <> FFrame.height) OR (FVideoFormat <> FFrame.format));
  Aspect:=PublicRate(FFrame.sample_aspect_ratio);
  Transform:=FrameDisplayMatrix(FFrame);
  Streams:=FInfo.Streams;
  for I:=0 to Length(Streams) - 1 do
    if Streams[I].Index = FStreamIndexes[0] then
    begin
      Stream:=Streams[I];
      Stream.PixelFormatName:=UTF8PtrToString(av_get_pix_fmt_name(TAVPixelFormat(FFrame.format)));
      if Aspect.Known then
      begin
        if (FVideoWidth <> 0) AND Stream.PixelAspect.Known AND (Aspect.Compare(Stream.PixelAspect) <> 0) then
          Changed:=True;
        Stream.PixelAspect:=Aspect;
      end;
      if Transform.Known then
      begin
        if (FVideoWidth <> 0) AND NOT Stream.DisplayTransform.Known then
          Changed:=True;
        if (FVideoWidth <> 0) AND Stream.DisplayTransform.Known then
          for J:=0 to 8 do
            if Transform.Values[J] <> Stream.DisplayTransform.Values[J] then
              Changed:=True;
        Stream.DisplayTransform:=Transform;
        SideData:=av_frame_get_side_data(FFrame, AV_FRAME_DATA_DISPLAYMATRIX);
        Angle:=av_display_rotation_get(PInteger(SideData.data));
        Stream.RotationKnown:=NOT IsNan(Angle) AND NOT IsInfinite(Angle);
        if Stream.RotationKnown then
          Stream.RotationDegrees:=Angle;
      end;
      Stream.Width:=FFrame.width;
      Stream.Height:=FFrame.height;
      Stream.DisplayAspect:=DisplayAspect(Stream.Width, Stream.Height, Stream.PixelAspect);
      Color:=PublicColor(FFrame);
      if (FVideoWidth <> 0) AND ((Color.Matrix <> Stream.Color.Matrix) OR (Color.RangeName <> Stream.Color.RangeName) OR
        (Color.Primaries <> Stream.Color.Primaries) OR (Color.Transfer <> Stream.Color.Transfer) OR
        (Color.ChromaLocation <> Stream.Color.ChromaLocation)) then
        Changed:=True;
      Stream.Color:=Color;
      Streams[I]:=Stream;
    end;
  FInfo.Streams:=Streams;
  FVideoWidth:=FFrame.width;
  FVideoHeight:=FFrame.height;
  FVideoFormat:=FFrame.format;
  // Old formats that mean full range become today's formats with a tag.
  FFrame.format:=Ord(ModernFormat(TAVPixelFormat(FFrame.format), FullRange));
  if FullRange then
    FFrame.color_range:=AVCOL_RANGE_JPEG;
  PixelFormat:=NativePixelFormat(FSettings.PixelFormat);
  if FSettings.PixelFormat = mpfNative then
    PixelFormat:=TAVPixelFormat(FFrame.format);
  Converted:=nil;
  try
    if FFrame.format = Ord(PixelFormat) then
    begin
      // Decoder buffers are reference-counted. Retaining a reference prevents
      // reuse while this immutable public sample is alive, without a pixel copy.
      Converted:=av_frame_clone(FFrame);
      if NOT Assigned(Converted) then
        raise EFFmpegMediaError.Create(mecDecode, 'Retain video', 'Cannot retain decoded frame');
    end else
    begin
      if NOT IsYUVFormat(PixelFormat) then
        Task:=TFFmpegScaleContext.CreateTask(FFrame, FFrame.width, FFrame.height, PixelFormat, False, AVCOL_SPC_UNSPECIFIED,
          AVCOL_RANGE_UNSPECIFIED, SWS_AREA)
      else
      if IsYUVFormat(TAVPixelFormat(FFrame.format)) then
        Task:=TFFmpegScaleContext.CreateTask(FFrame, FFrame.width, FFrame.height, PixelFormat, True, FFrame.colorspace, FFrame.color_range, SWS_AREA)
      else
        Task:=TFFmpegScaleContext.CreateTask(FFrame, FFrame.width, FFrame.height, PixelFormat, True, AVCOL_SPC_SMPTE170M, AVCOL_RANGE_MPEG, SWS_AREA);
      Code:=FScaler.Scale(FFrame, Task, Converted);
      if Code < 0 then
        raise EFFmpegMediaError.Create(mecDecode, 'Convert video', FFmpegErrorText(Code), Code);
      Converted.sample_aspect_ratio:=FFrame.sample_aspect_ratio;
      Converted.flags:=FFrame.flags;
      Converted.decode_error_flags:=FFrame.decode_error_flags;
    end;
    Duration:=TMediaTime.Unknown;
    if FFrame.duration > 0 then
      Duration:=PublicTime(FFrame.duration, FTimeBases[0]);
    Result:=TakeVideoFrame(Converted, FrameTime(0, FFrame.best_effort_timestamp), Duration, FStreamIndexes[0], Changed);
  finally
    av_frame_free(@Converted);
  end;
end;

// Keeps the current frame until the silence before it is delivered.
procedure TMediaReaderSession.HoldGap(ALength: Int64; const APosition: TMediaTime);
begin
  if ALength > MAX_GAP then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Read audio', 'Audio timestamp discontinuity of more than 12 hours');
  FGapSamples:=av_rescale(ALength, FAudioInputRate, 1000000);
  av_frame_move_ref(FGapFrame, FFrame);
  if NOT FGapReported then
    PostMediaMessage(mmlWarning, 'Sound is missing at ' + FormatFloat('0.000', APosition.Seconds) + ' s; gaps are filled with silence');
  FGapReported:=True;
end;

// Up to a second of silence, or the frame behind it.
procedure TMediaReaderSession.NextGapFrame;
begin
  if FGapSamples = 0 then
  begin
    av_frame_move_ref(FFrame, FGapFrame);
    Exit;
  end;
  FFrame.format:=FAudioInputFormat;
  FFrame.sample_rate:=FAudioInputRate;
  FFrame.nb_samples:=Integer(Min(FGapSamples, FAudioInputRate));
  FFrame.pts:=AV_NOPTS_VALUE;
  FFrame.best_effort_timestamp:=AV_NOPTS_VALUE;
  CheckNative(av_channel_layout_copy(@FFrame.ch_layout, @FAudioInputLayout), 'Fill audio gap');
  CheckNative(av_frame_get_buffer(FFrame, 0), 'Fill audio gap');
  CheckNative(av_samples_set_silence(FFrame.extended_data, 0, FFrame.nb_samples, FFrame.ch_layout.nb_channels,
    TAVSampleFormat(FAudioInputFormat)), 'Fill audio gap');
  Dec(FGapSamples, FFrame.nb_samples);
end;

function TMediaReaderSession.AudioSample(AFlush: Boolean): IMediaSample;
var
  Buffer: PByte;
  ByteCount, Code, Count, BytesPerSample: Integer;
  SampleFormat: TAVSampleFormat;
  Layout: TMediaChannelLayout;
  Bytes: TBytes;
  Timestamp: TMediaTime;
  InputTimestamp, ExpectedTimestamp: TMediaTime;
  Tolerance: Int64;
  Difference, DurationSamples: Int64;
  SampleBase: TAVRational;
begin
  Result:=nil;
  if AFlush AND NOT FResamplerOpen then
  begin
    FAudioDrained:=True;
    Exit;
  end;
  if NOT AFlush then
  begin
    if (FFrame.ch_layout.nb_channels < 1) OR (FFrame.ch_layout.nb_channels > MEDIA_MAX_CHANNELS) OR
      (FFrame.sample_rate < 8000) OR (FFrame.sample_rate > 384000) OR
      (FFrame.nb_samples < 0) OR (Int64(FFrame.nb_samples) * FFrame.ch_layout.nb_channels * 8 > MEDIA_MAX_BUFFER_BYTES) then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Read audio', 'Input rate/channel/sample allocation limit exceeded');
    if FAudioPacketDuration AND (FFrame.duration > 0) then
    begin
      // MOV/AAC can carry a short final packet duration without discard side
      // data. Native decoding still returns a whole transform block. Trim in
      // input samples before resampling; already-discarded samples stay intact.
      // Other containers can have coarse duration hints and must not use this.
      SampleBase.num:=1;
      SampleBase.den:=FFrame.sample_rate;
      DurationSamples:=av_rescale_q(FFrame.duration, FDecoders[1].CodecContext.pkt_timebase, SampleBase);
      if (DurationSamples > 0) AND (DurationSamples < FFrame.nb_samples) then
        FFrame.nb_samples:=Integer(DurationSamples);
    end;
    if NOT FResamplerOpen then
    begin
      FAudioInputRate:=FFrame.sample_rate;
      FAudioInputFormat:=FFrame.format;
      CheckNative(av_channel_layout_copy(@FAudioInputLayout, @FFrame.ch_layout), 'Retain audio layout');
      SampleFormat:=AV_SAMPLE_FMT_S16;
      if FSettings.SampleFormat = msfFloat32 then
        SampleFormat:=AV_SAMPLE_FMT_FLT;
      Code:=FResampler.OpenFromCodec(FDecoders[1].CodecContext, FSettings.SampleRate, FSettings.Channels, SampleFormat);
      if Code < 0 then
        raise EFFmpegMediaError.Create(mecDecode, 'Convert audio', FFmpegErrorText(Code), Code);
      FResamplerOpen:=True;
      FAudioAnchor:=FrameTime(1, FFrame.best_effort_timestamp);
    end;
    if (FAudioInputRate <> FFrame.sample_rate) OR (FAudioInputFormat <> FFrame.format) OR
      (av_channel_layout_compare(@FAudioInputLayout, @FFrame.ch_layout) <> 0) then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Read audio', 'Midstream audio format/layout changes are unsupported');
    InputTimestamp:=FrameTime(1, FFrame.best_effort_timestamp);
    if FAudioAnchor.Valid AND InputTimestamp.Valid then
    begin
      ExpectedTimestamp:=FAudioAnchor.Add(TMediaTime.FromTicks(FAudioInputSamples, TMediaRate.Create(1, FAudioInputRate)));
      Tolerance:=TMediaTime.FromTicks(1, FTimeBases[1]).Microseconds + 2 * (1000000 DIV FAudioInputRate + 1);
      Difference:=InputTimestamp.Subtract(ExpectedTimestamp).Microseconds;
      if FDeviceInput then
      begin
        // A live driver's timestamps may jitter or jump. Keep every converted
        // PCM sample and preserve that clock change in the output timeline;
        // the capture queue reports it and strict recording rejects the gap.
        // File readers retain their contiguous, sample-count clock contract.
        FAudioAnchor:=FAudioAnchor.Add(TMediaTime.FromMicroseconds(Difference));
      end else
      if FSettings.Input.FillAudioGaps AND (Abs(Difference) <= Max(Tolerance, GAP_TOLERANCE)) then
        Difference:=0
      else
      if FSettings.Input.FillAudioGaps AND (Difference > 0) then
      begin
        HoldGap(Difference, ExpectedTimestamp);
        Exit;
      end;
      if NOT FDeviceInput AND ((Difference > Tolerance) OR (Difference < -Tolerance)) then
        raise EFFmpegMediaError.Create(mecUnsupported, 'Read audio', 'Audio timestamp discontinuity requires an explicit gap policy');
    end;
    if FAudioInputSamples > High(Int64) - FFrame.nb_samples then
      raise EFFmpegMediaError.Create(mecDecode, 'Read audio', 'Input audio sample counter overflow');
    Inc(FAudioInputSamples, FFrame.nb_samples);
  end;

  if AFlush then
    Code:=FResampler.Flush(Buffer, ByteCount)
  else
    Code:=FResampler.ConvertFrame(FFrame, Buffer, ByteCount);
  if Code < 0 then
    raise EFFmpegMediaError.Create(mecDecode, 'Convert audio', FFmpegErrorText(Code), Code);
  if AFlush AND (ByteCount = 0) then
    FAudioDrained:=True;
  if ByteCount = 0 then
    Exit;
  BytesPerSample:=2;
  if FSettings.SampleFormat = msfFloat32 then
    BytesPerSample:=4;
  if (ByteCount < 0) OR (ByteCount > MEDIA_MAX_BUFFER_BYTES) OR NOT Assigned(Buffer) OR
    (ByteCount MOD (FSettings.Channels * BytesPerSample) <> 0) then
    raise EFFmpegMediaError.Create(mecDecode, 'Convert audio', 'Invalid packed audio output size');
  Count:=ByteCount DIV (FSettings.Channels * BytesPerSample);
  Timestamp:=FAudioAnchor;
  if Timestamp.Valid then
    Timestamp:=Timestamp.Add(TMediaTime.FromTicks(FAudioOutputSamples, TMediaRate.Create(1, FSettings.SampleRate)));
  if FAudioOutputSamples > High(Int64) - Count then
    raise EFFmpegMediaError.Create(mecDecode, 'Read audio', 'Audio sample counter overflow');
  Inc(FAudioOutputSamples, Count);
  SetLength(Bytes, ByteCount);
  Move(Buffer^, Bytes[0], ByteCount);
  Layout:=TMediaChannelLayout.Mono;
  if FSettings.Channels = 2 then
    Layout:=TMediaChannelLayout.Stereo;
  Result:=CreateAudioCopy(Bytes, Count, FSettings.SampleRate, FSettings.SampleFormat, Layout, Timestamp, FStreamIndexes[1], False);
end;

// Live sources lose data on their way, which must not end the reception.
function TMediaReaderSession.SkipDamage(ACode: Integer): Boolean;
begin
  Result:=FLive AND (ACode = AVERROR_INVALIDDATA);
  if Result AND NOT FDamaged then
    PostMediaMessage(mmlWarning, 'Damaged pictures or sound were received and are left out');
  FDamaged:=FDamaged OR Result;
end;

// Seeking may land within a packet, whose remainder cannot be decoded.
function TMediaReaderSession.SkipRemainder(ADecoder, ACode: Integer): Boolean;
begin
  Result:=FResuming[ADecoder] AND (ACode = AVERROR_INVALIDDATA);
end;

function TMediaReaderSession.Pump(out ASample: IMediaSample): TMediaReadStatus;
var
  I, Code: Integer;
  SentDrain, ReceivedFrame: Boolean;
  Backpressure: Integer;
begin
  Result:=mrsEndOfInput;
  ASample:=nil;
  Backpressure:=0;
  while True do
  begin
    FOperation.Check('Read sample');
    if Assigned(FGapFrame.buf[0]) then
    begin
      NextGapFrame;
      try
        ASample:=AudioSample(False);
      finally
        av_frame_unref(FFrame);
      end;
      if Assigned(ASample) then
        Exit(mrsSample);
      Continue;
    end;
    ReceivedFrame:=False;
    for I:=0 to 1 do
      if NOT FDecoderDone[I] then
      begin
        if (I = 0) AND (FSettings.Deinterlace <> mdiOff) then
          Code:=ReceiveVideo
        else
        if I = 0 then
          Code:=ReceivePicture
        else
          Code:=FDecoders[I].ReceiveFrame(FFrame);
        if Code = AVERROR_EOF then
          FDecoderDone[I]:=True
        else
        if Code <> AVERROR_EAGAIN then
        begin
          if SkipRemainder(I, Code) OR SkipDamage(Code) then
          begin
            ReceivedFrame:=True;
            Continue;
          end;
          if Code < 0 then
            raise EFFmpegMediaError.Create(mecDecode, 'Receive sample', FFmpegErrorText(Code), Code);
          if (FFrame.decode_error_flags <> 0) AND SkipDamage(AVERROR_INVALIDDATA) then
          begin
            av_frame_unref(FFrame);
            ReceivedFrame:=True;
            Continue;
          end;
          if FFrame.decode_error_flags <> 0 then
            raise EFFmpegMediaError.Create(mecDecode, 'Receive sample', 'Decoder reported damaged frame data');
          FResuming[I]:=False;
          ReceivedFrame:=True;
          Backpressure:=0;
          try
            if I = 0 then
              ASample:=VideoSample
            else
              ASample:=AudioSample(False);
            if Assigned(ASample) then
              Exit(mrsSample);
          finally
            av_frame_unref(FFrame);
          end;
        end;
      end;

    if ReceivedFrame then
      Continue;

    if FDecoderDone[1] AND NOT FAudioDrained then
    begin
      ASample:=AudioSample(True);
      if Assigned(ASample) then
        Exit(mrsSample);
    end;
    if FDecoderDone[0] AND FDecoderDone[1] AND FAudioDrained then
      Exit;

    if FPendingDecoder >= 0 then
    begin
      Code:=FDecoders[FPendingDecoder].SendPacket(FPacket);
      if Code = AVERROR_EAGAIN then
      begin
        Inc(Backpressure);
        if Backpressure > 1 then
          raise EFFmpegMediaError.Create(mecDecode, 'Send sample packet', 'Decoder send/receive made no progress');
        Continue;
      end;
      if (Code < 0) AND NOT SkipRemainder(FPendingDecoder, Code) AND NOT SkipDamage(Code) then
        raise EFFmpegMediaError.Create(mecDecode, 'Send sample packet', FFmpegErrorText(Code), Code);
      av_packet_unref(FPacket);
      FPendingDecoder:=-1;
      Continue;
    end;

    if FDemuxDone then
    begin
      SentDrain:=False;
      for I:=0 to 1 do
        if NOT FDecoderDone[I] AND NOT FDrainSent[I] then
        begin
          Code:=FDecoders[I].SendPacket(nil);
          if Code = AVERROR_EAGAIN then
          begin
            Inc(Backpressure);
            if Backpressure > 2 then
              raise EFFmpegMediaError.Create(mecDecode, 'Drain decoder', 'Decoder send/receive made no progress');
            SentDrain:=True;
            Continue;
          end;
          if Code < 0 then
            raise EFFmpegMediaError.Create(mecDecode, 'Drain decoder', FFmpegErrorText(Code), Code);
          FDrainSent[I]:=True;
          SentDrain:=True;
        end;
      if NOT SentDrain then
        raise EFFmpegMediaError.Create(mecDecode, 'Drain decoder', 'Decoder returned EAGAIN after accepting end of input');
      Continue;
    end;

    Code:=FInput.ReadPacket(FPacket);
    FOperation.Check('Read sample');
    if Code = AVERROR_EOF then
    begin
      FDemuxDone:=True;
      Continue;
    end;
    if Code = AVERROR_EAGAIN then
    begin
      Sleep(1);
      Continue;
    end;
    CheckNative(Code, 'Read packet');
    if (FPacket.size < 0) OR (FPacket.size > FSettings.MaxPacketBytes) then
      raise EFFmpegMediaError.Create(mecDecode, 'Read packet', 'Packet allocation limit exceeded');
    for I:=0 to 1 do
      if (FStreamIndexes[I] >= 0) AND (FPacket.stream_index = FStreamIndexes[I]) then
        FPendingDecoder:=I;
    if FPendingDecoder < 0 then
      av_packet_unref(FPacket);
  end;
end;

function TMediaReaderSession.ReadSample(out ASample: IMediaSample): TMediaReadStatus;
var
  I: Integer;
begin
  Result:=mrsEndOfInput;
  ASample:=nil;
  if NOT FOpened OR FFailed then
    raise EFFmpegMediaError.Create(mecInvalidState, 'Read sample', 'Reader is closed or failed');
  if FTerminal IN [mrsCancelled, mrsTimedOut] then
    Exit(FTerminal);
  if Assigned(FPeeked) then
  begin
    ASample:=FPeeked[0];
    for I:=1 to High(FPeeked) do
      FPeeked[I - 1]:=FPeeked[I];
    SetLength(FPeeked, Length(FPeeked) - 1);
    if (FSettings.Deinterlace = mdiOff) AND NOT Assigned(FPeeked) then
      av_frame_unref(FHeldFrame);
    Exit(mrsSample);
  end;
  FOperation.RestartTimeout;
  try
    Result:=Pump(ASample);
  except
    on E: EMediaCancelled do
    begin
      FTerminal:=mrsCancelled;
      ASample:=nil;
      Result:=FTerminal;
    end;

    on E: EMediaTimedOut do
    begin
      FTerminal:=mrsTimedOut;
      ASample:=nil;
      Result:=FTerminal;
    end;

    else
    begin
      FFailed:=True;
      ASample:=nil;
      raise;
    end;
  end;
end;

procedure TMediaReaderSession.Seek(const APosition: TMediaTime);
var
  I, Code: Integer;
  Target: TMediaTime;
  Name: String;
begin
  if NOT FOpened OR FFailed OR (FTerminal IN [mrsCancelled, mrsTimedOut]) then
    raise EFFmpegMediaError.Create(mecInvalidState, 'Seek reader', 'Reader is closed, failed or interrupted');
  if NOT FInfo.Seekable then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Seek reader', 'Input is not seekable');
  if NOT APosition.Valid OR (APosition.Microseconds < 0) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Seek reader', 'A known nonnegative position is required');
  if FInfo.Duration.Valid AND (APosition.Compare(FInfo.Duration) > 0) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Seek reader', 'Position exceeds known duration');
  Target:=APosition.Add(FOrigin);
  FOperation.RestartTimeout;
  try
    FOperation.Check('Seek reader');
    Name:=UTF8PtrToString(FInput.FormatContext.iformat.name);
    if (APosition.Microseconds = 0) AND ((Name = 'mpegts') OR (Name = 'mpeg')) then
      // Searching for the first time may find the second keyframe instead.
      Code:=avformat_seek_file(FInput.FormatContext, -1, 0, 0, 0, AVSEEK_FLAG_BYTE)
    else
      Code:=avformat_seek_file(FInput.FormatContext, -1, Low(Int64), Target.Microseconds, Target.Microseconds, 0);
    FOperation.Check('Seek reader');
    if Code < 0 then
      raise EFFmpegMediaError.Create(mecInputOutput, 'Seek reader', FFmpegErrorText(Code), Code);
    for I:=0 to 1 do
      if Assigned(FDecoders[I]) then
        FDecoders[I].Reset;
    DropPeeked;
    ResetPump;
    for I:=0 to 1 do
      FResuming[I]:=True;
  except
    on E: EMediaCancelled do
    begin
      FTerminal:=mrsCancelled;
      raise;
    end;

    on E: EMediaTimedOut do
    begin
      FTerminal:=mrsTimedOut;
      raise;
    end;

    else
    begin
      FFailed:=True;
      raise;
    end;
  end;
end;

function OpenMediaFile(const AFilename: String; const ASettings: TMediaReaderSettings; const AToken: IMediaCancellationToken): IMediaReader;
begin
  Result:=TMediaReaderSession.Create(AFilename, nil, False, ASettings, AToken);
end;

function OpenMediaBytes(const ABytes: TBytes; const ASettings: TMediaReaderSettings; const AToken: IMediaCancellationToken): IMediaReader;
begin
  Result:=TMediaReaderSession.Create('', ABytes, True, ASettings, AToken);
end;

function OpenMediaStream(const AStream: IMediaInputStream; const ASettings: TMediaReaderSettings; const AToken: IMediaCancellationToken): IMediaReader;
begin
  if NOT Assigned(AStream) then raise EFFmpegMediaError.Create(mecInvalidSettings, 'Open reader', 'A seekable stream is required');
  Result:=TMediaReaderSession.Create('', nil, False, ASettings, AToken, False, '', AStream);
end;

function OpenMediaURL(const AURL: String; const ASettings: TMediaReaderSettings; const AToken: IMediaCancellationToken): IMediaReader;
begin
  Result:=TMediaReaderSession.Create(AURL, nil, False, ASettings, AToken, True);
end;

function ProbeRemoteURL(const AURL: String; const ASettings: TMediaInputSettings; const AToken: IMediaCancellationToken): TMediaInfo;
begin
  Result:=ProbeInput(AURL, nil, False, ASettings, AToken, True);
end;

end.
