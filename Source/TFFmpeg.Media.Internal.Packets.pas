unit TFFmpeg.Media.Internal.Packets;

interface

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  libavcodec_codec_par,
  libavcodec_packet,
  libavutil_rational,
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Packets;

// Unknown rates become 0/1.
function NativeRate(const ARate: TMediaRate): TAVRational;
function CreateTrackFormat(AKind: TMediaKind; const ACodecName: String; AWidth, AHeight, ASampleRate, AChannels: Integer;
  const AFrameRate, ATimeBase: TMediaRate; const AExtraData: TBytes; AFrameSamples: Integer = 0; AInitialPadding: Integer = 0): IMediaTrackFormat;
function CreateDecoderInput(AKind: TMediaKind; const ACodecName: String; const ATimeBase: TMediaRate;
  const AExtraData: TBytes): IMediaTrackFormat;
// Copies the native parameters.
function WrapTrackFormat(AParameters: PAVCodecParameters; const ATimeBase, AFrameRate: TAVRational): IMediaTrackFormat;
// Caller frees the result with avcodec_parameters_free.
function CopyParameters(const AFormat: IMediaTrackFormat): PAVCodecParameters;

function CreatePacketCopy(const AFormat: IMediaTrackFormat; const ABytes: TBytes; const APresentationTicks, ADecodeTicks: TMediaOptionalInt64;
  ADurationTicks: Int64; AKeyframe: Boolean): IMediaPacket;
function CreatePacketMemory(const AFormat: IMediaTrackFormat; AData: Pointer; ASize: Integer; const APresentationTicks, ADecodeTicks: TMediaOptionalInt64;
  ADurationTicks: Int64; AKeyframe: Boolean): IMediaPacket;
function OpenPacketData(const APacket: IMediaPacket): IMediaPacketData;
function TrackHasHDRTransfer(const AFormat: IMediaTrackFormat): Boolean;
function ReadAudioTiming(const AFormat: IMediaTrackFormat): TMediaAudioTiming;
function ReadPacketDetails(const APacket: IMediaPacket): TMediaPacketDetails;
function CreatePacketWithDetails(const AFormat: IMediaTrackFormat; AData: Pointer; ASize: Integer;
  const APresentationTicks, ADecodeTicks: TMediaOptionalInt64; ADurationTicks: Int64; AKeyframe: Boolean;
  const ADetails: TMediaPacketDetails): IMediaPacket;
// The same track with other codec headers.
function ReplaceHeaders(const AFormat: IMediaTrackFormat; AData: Pointer; ASize: Integer): IMediaTrackFormat;
// Shares the reference-counted payload; the caller keeps its own reference.
function WrapPacket(APacket: PAVPacket; const AFormat: IMediaTrackFormat; AStreamIndex: Integer): IMediaPacket;
// Read only, valid while APacket is held. Nil for application-defined packets.
function BorrowPacket(const APacket: IMediaPacket): PAVPacket;
// Caller frees the result with av_packet_free.
function ReferencePacket(const APacket: IMediaPacket): PAVPacket;

// Puts codec headers before a keyframe that lacks them; replaces the packet.
function PrependHeaders(var APacket: PAVPacket; const AHeaders: TBytes): Integer;

function OpenPacketReader(const ASource: String; AUseURL: Boolean; const ASettings: TMediaInputSettings;
  const AToken: IMediaCancellationToken): IMediaPacketReader;
// Text files in other encodings are converted to UTF-8.
function OpenSubtitleReader(const AFilename: String; ACodePage: Integer; const ASettings: TMediaInputSettings;
  const AToken: IMediaCancellationToken): IMediaPacketReader;

implementation

uses
{$IFDEF FPC}
  Math,
{$ELSE}
  System.Math,
{$ENDIF}
  FFTypes,
  libavcodec_codec_defs,
  libavcodec_codec_desc,
  libavcodec_codec_id,
  libavformat,
  libavutil,
  libavutil_channel_layout,
  libavutil_dict,
  libavutil_error,
  libavutil_mathematics,
  libavutil_mem,
  TFFmpeg.Input,
  TFFmpeg.Utils,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Reader,
  TFFmpeg.Media.Internal.Encoder,
  TFFmpeg.Media.Internal.Native,
  TFFmpeg.Media.Internal.Network,
  TFFmpeg.Media.Internal.Pixels,
  TFFmpeg.Media.Internal.Reader,
  TFFmpeg.Media.Internal.Subtitles;

type
  IMediaNativeFormat = interface
    ['{7B1F0D52-3E6A-4B57-8E1C-9D2A5C7F0E55}']
    function BorrowParameters: PAVCodecParameters;
  end;

  IMediaNativePacket = interface
    ['{C2A94E63-0F7B-4D18-B5C6-1E8D3A6B2F66}']
    function BorrowPacket: PAVPacket;
  end;

  TMediaTrackFormat = class(TInterfacedObject, IMediaTrackFormat, IMediaNativeFormat)
  private
    FParameters: PAVCodecParameters;
    FTimeBase: TMediaRate;
    FFrameRate: TMediaRate;
  public
    constructor Create(const ATimeBase, AFrameRate: TMediaRate);
    destructor Destroy; override;
    function GetKind: TMediaKind;
    function GetCodecName: String;
    function GetTimeBase: TMediaRate;
    function GetWidth: Integer;
    function GetHeight: Integer;
    function GetFrameRate: TMediaRate;
    function GetPixelAspect: TMediaRate;
    function GetSampleRate: Integer;
    function GetChannels: Integer;
    function GetBitRate: Int64;
    function CopyExtraData: TBytes;
    function BorrowParameters: PAVCodecParameters;
  end;

  TMediaPacketData = class(TInterfacedObject, IMediaPacket, IMediaPacketData, IMediaNativePacket)
  private
    FPacket: PAVPacket;
    FFormat: IMediaTrackFormat;
    FStreamIndex: Integer;
    function TicksToTime(ATicks: Int64): TMediaTime;
  public
    // Takes ownership of the packet.
    constructor Create(var APacket: PAVPacket; const AFormat: IMediaTrackFormat; AStreamIndex: Integer);
    destructor Destroy; override;
    function GetFormat: IMediaTrackFormat;
    function GetStreamIndex: Integer;
    function GetPresentationTicks: TMediaOptionalInt64;
    function GetDecodeTicks: TMediaOptionalInt64;
    function GetDurationTicks: Int64;
    function GetKeyframe: Boolean;
    function GetSize: Integer;
    function PresentationTime: TMediaTime;
    function DecodeTime: TMediaTime;
    function Duration: TMediaTime;
    function CopyBytes: TBytes;
    function GetData: Pointer;
    function BorrowPacket: PAVPacket;
  end;

  TPacketReaderSession = class(TInterfacedObject, IMediaPacketReader, IMediaPacketMetadata)
  private
    FOperation: TMediaOperation;
    FInput: TFFmpegInput;
    FInfo: TMediaInfo;
    FKeepMissingDecodeTimes: Boolean;
    FFormats: Array of IMediaTrackFormat;
    FStatus: TMediaReadStatus;
    // Packets already read but not yet delivered.
    FQueue: Array of IMediaPacket;
    // Empty delivers every stream.
    FSelected: Array of Integer;
    // What the demuxer itself leaves out.
    FDiscard: Array of TAVDiscard;
    constructor CreateOpened(const ASettings: TMediaInputSettings; const AToken: IMediaCancellationToken);
    procedure Open(const ASource: String; AUseURL: Boolean; const ASettings: TMediaInputSettings);
    procedure Prepare;
    procedure CheckNative(ACode: Integer; const AOperation: String);
    function Selected(AStreamIndex: Integer): Boolean;
    procedure ApplySelection;
    function BeginSeek(const APosition: TMediaTime): Int64;
    procedure SeekNative(AStreamIndex: Integer; APosition: Int64; AByteStart: Boolean);
    procedure SeekVideo(AStreamIndex: Integer; ATarget: Int64);
    procedure SeekOther(AStreamIndex: Integer; ATarget: Int64);
    function Origin: Int64;
    function FormatName: String;
    function Read(out APacket: IMediaPacket): TMediaReadStatus;
    procedure Append(const APacket: IMediaPacket);
    procedure RestoreDecodeTimes;
    function FindKeyframe(AStreamIndex: Integer; APosition, ATarget: Int64; AIndexed, AFromStart: Boolean): Boolean;
    function FindPacket(AStreamIndex: Integer; APosition, ATarget, ALimit: Int64; AFromStart: Boolean): Boolean;
  public
    constructor Create(const ASource: String; AUseURL: Boolean; const ASettings: TMediaInputSettings; const AToken: IMediaCancellationToken);
    constructor CreateSubtitles(const AFilename: String; ACodePage: Integer; const ASettings: TMediaInputSettings;
      const AToken: IMediaCancellationToken);
    destructor Destroy; override;
    function GetInfo: TMediaInfo;
    function GetFormat(AStreamIndex: Integer): IMediaTrackFormat;
    function ReadPacket(out APacket: IMediaPacket): TMediaReadStatus;
    procedure SelectStreams(const AStreams: Array of Integer);
    function Cover: IMediaPacket;
    function CurrentMetadata(AStreamIndex: Integer): TMediaMetadata;
    procedure Seek(const APosition: TMediaTime); overload;
    procedure Seek(const APosition: TMediaTime; AStreamIndex: Integer); overload;
    procedure Close;
  end;

function NativeRate(const ARate: TMediaRate): TAVRational;
begin
  Result.num:=0;
  Result.den:=1;
  if ARate.Known then
  begin
    Result.num:=ARate.Numerator;
    Result.den:=ARate.Denominator;
  end;
end;

function PublicRational(const AValue: TAVRational): TMediaRate;
begin
  Result:=TMediaRate.Unknown;
  if (AValue.num > 0) AND (AValue.den > 0) then
    Result:=TMediaRate.Create(AValue.num, AValue.den);
end;

procedure SetExtraData(AParameters: PAVCodecParameters; const ABytes: TBytes);
begin
  if Length(ABytes) = 0 then
    Exit;
  if Length(ABytes) > 1024 * 1024 then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Track format', 'Codec headers exceed 1 MiB');
  AParameters.extradata:=av_mallocz(Length(ABytes) + AV_INPUT_BUFFER_PADDING_SIZE);
  if NOT Assigned(AParameters.extradata) then
    raise EFFmpegMediaError.Create(mecEncode, 'Track format', 'Cannot allocate codec headers');
  Move(ABytes[0], AParameters.extradata^, Length(ABytes));
  AParameters.extradata_size:=Length(ABytes);
end;

constructor TMediaTrackFormat.Create(const ATimeBase, AFrameRate: TMediaRate);
begin
  inherited Create;
  if NOT ATimeBase.Known OR (ATimeBase.Numerator < 1) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Track format', 'A positive time base is required');
  FTimeBase:=ATimeBase;
  FFrameRate:=AFrameRate;
  FParameters:=avcodec_parameters_alloc;
  if NOT Assigned(FParameters) then
    raise EFFmpegMediaError.Create(mecEncode, 'Track format', 'Cannot allocate codec parameters');
end;

destructor TMediaTrackFormat.Destroy;
begin
  avcodec_parameters_free(@FParameters);
  inherited Destroy;
end;

function TMediaTrackFormat.BorrowParameters: PAVCodecParameters;
begin
  Result:=FParameters;
end;

function TMediaTrackFormat.GetKind: TMediaKind;
begin
  case FParameters.codec_type of
    AVMEDIA_TYPE_VIDEO: Result:=mkVideo;
    AVMEDIA_TYPE_AUDIO: Result:=mkAudio;
    AVMEDIA_TYPE_SUBTITLE: Result:=mkSubtitle;
    AVMEDIA_TYPE_ATTACHMENT: Result:=mkAttachment;
    AVMEDIA_TYPE_DATA: Result:=mkData;
    else Result:=mkUnknown;
  end;
end;

function TMediaTrackFormat.GetCodecName: String;
var
  Descriptor: PAVCodecDescriptor;
begin
  Result:='';
  Descriptor:=avcodec_descriptor_get(FParameters.codec_id);
  if Assigned(Descriptor) then
    Result:=UTF8PtrToString(Descriptor.name);
end;

function TMediaTrackFormat.GetTimeBase: TMediaRate;
begin
  Result:=FTimeBase;
end;

function TMediaTrackFormat.GetWidth: Integer;
begin
  Result:=FParameters.width;
end;

function TMediaTrackFormat.GetHeight: Integer;
begin
  Result:=FParameters.height;
end;

function TMediaTrackFormat.GetFrameRate: TMediaRate;
begin
  Result:=FFrameRate;
end;

function TMediaTrackFormat.GetPixelAspect: TMediaRate;
begin
  Result:=PublicRational(FParameters.sample_aspect_ratio);
end;

function TMediaTrackFormat.GetSampleRate: Integer;
begin
  Result:=FParameters.sample_rate;
end;

function TMediaTrackFormat.GetChannels: Integer;
begin
  Result:=FParameters.ch_layout.nb_channels;
end;

function TMediaTrackFormat.GetBitRate: Int64;
begin
  Result:=FParameters.bit_rate;
end;

function TMediaTrackFormat.CopyExtraData: TBytes;
begin
  Result:=nil;
  if Assigned(FParameters.extradata) AND (FParameters.extradata_size > 0) then
  begin
    SetLength(Result, FParameters.extradata_size);
    Move(FParameters.extradata^, Result[0], Length(Result));
  end;
end;

function NewTrackFormat(AKind: TMediaKind; const ACodecName: String; const AFrameRate, ATimeBase: TMediaRate;
  out Format: TMediaTrackFormat): IMediaTrackFormat;
var
  Descriptor: PAVCodecDescriptor;
  Name: UTF8String;
begin
  Format:=TMediaTrackFormat.Create(ATimeBase, AFrameRate);
  Result:=Format;
  if (ACodecName = '') OR (Pos(#0, ACodecName) > 0) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Track format', 'A codec name is required');
  Name:=StringToUTF8String(ACodecName);
  Descriptor:=avcodec_descriptor_get_by_name(PAnsiChar(Name));
  if NOT Assigned(Descriptor) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Track format', 'Unknown codec name: ' + ACodecName);
  Format.FParameters.codec_type:=Descriptor.type_;
  Format.FParameters.codec_id:=Descriptor.id;
  if ((AKind = mkVideo) <> (Result.Kind = mkVideo)) OR ((AKind = mkAudio) <> (Result.Kind = mkAudio)) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Track format', 'The codec belongs to a different media kind: ' + ACodecName);
end;

function CreateDecoderInput(AKind: TMediaKind; const ACodecName: String; const ATimeBase: TMediaRate;
  const AExtraData: TBytes): IMediaTrackFormat;
var
  Format: TMediaTrackFormat;
begin
  if NOT (AKind IN [mkVideo, mkAudio]) OR (Length(AExtraData) = 0) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Decoder input', 'Audio or video codec headers are required');
  Result:=NewTrackFormat(AKind, ACodecName, TMediaRate.Unknown, ATimeBase, Format);
  SetExtraData(Format.FParameters, AExtraData);
end;

function CreateTrackFormat(AKind: TMediaKind; const ACodecName: String; AWidth, AHeight, ASampleRate, AChannels: Integer;
  const AFrameRate, ATimeBase: TMediaRate; const AExtraData: TBytes; AFrameSamples, AInitialPadding: Integer): IMediaTrackFormat;
var
  Format: TMediaTrackFormat;
begin
  Result:=NewTrackFormat(AKind, ACodecName, AFrameRate, ATimeBase, Format);
  if AKind = mkVideo then
  begin
    if (AWidth < 1) OR (AHeight < 1) OR (Int64(AWidth) * AHeight > MEDIA_MAX_PIXELS) then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Track format', 'Video requires dimensions within the pixel limit');
    Format.FParameters.width:=AWidth;
    Format.FParameters.height:=AHeight;
    if AFrameRate.Known then
    begin
      Format.FParameters.framerate.num:=AFrameRate.Numerator;
      Format.FParameters.framerate.den:=AFrameRate.Denominator;
    end;
  end;
  if AKind = mkAudio then
  begin
    if (ASampleRate < 1) OR (ASampleRate > 768000) OR (AChannels < 1) OR (AChannels > MEDIA_MAX_CHANNELS) then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Track format', 'Audio requires a sample rate and 1 to 32 channels');
    if (AFrameSamples < 0) OR (AInitialPadding < 0) then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Track format', 'Negative frame size or encoder delay');
    Format.FParameters.sample_rate:=ASampleRate;
    Format.FParameters.frame_size:=AFrameSamples;
    Format.FParameters.initial_padding:=AInitialPadding;
    av_channel_layout_default(@Format.FParameters.ch_layout, AChannels);
  end;
  SetExtraData(Format.FParameters, AExtraData);
end;

function WrapTrackFormat(AParameters: PAVCodecParameters; const ATimeBase, AFrameRate: TAVRational): IMediaTrackFormat;
var
  Format: TMediaTrackFormat;
  Code: Integer;
begin
  Format:=TMediaTrackFormat.Create(PublicRational(ATimeBase), PublicRational(AFrameRate));
  Result:=Format;
  Code:=avcodec_parameters_copy(Format.FParameters, AParameters);
  if Code < 0 then
    raise EFFmpegMediaError.Create(mecEncode, 'Track format', FFmpegErrorText(Code), Code);
end;

function CopyParameters(const AFormat: IMediaTrackFormat): PAVCodecParameters;
var
  Native: IMediaNativeFormat;
  Known: IMediaTrackFormat;
  Code: Integer;
begin
  if NOT Assigned(AFormat) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Track format', 'A track format is required');
  Known:=AFormat;
  if NOT Supports(Known, IMediaNativeFormat, Native) then
  begin
    // An application's own implementation: rebuild it from the public contract.
    Known:=CreateTrackFormat(AFormat.Kind, AFormat.CodecName, AFormat.Width, AFormat.Height, AFormat.SampleRate, AFormat.Channels,
      AFormat.FrameRate, AFormat.TimeBase, AFormat.CopyExtraData);
    Native:=Known AS IMediaNativeFormat;
  end;
  Result:=avcodec_parameters_alloc;
  if NOT Assigned(Result) then
    raise EFFmpegMediaError.Create(mecEncode, 'Track format', 'Cannot allocate codec parameters');
  Code:=avcodec_parameters_copy(Result, Native.BorrowParameters);
  if Code < 0 then
  begin
    avcodec_parameters_free(@Result);
    raise EFFmpegMediaError.Create(mecEncode, 'Track format', FFmpegErrorText(Code), Code);
  end;
end;

constructor TMediaPacketData.Create(var APacket: PAVPacket; const AFormat: IMediaTrackFormat; AStreamIndex: Integer);
begin
  inherited Create;
  FPacket:=APacket;
  APacket:=nil;
  FFormat:=AFormat;
  FStreamIndex:=AStreamIndex;
end;

destructor TMediaPacketData.Destroy;
begin
  av_packet_free(@FPacket);
  inherited Destroy;
end;

function TMediaPacketData.BorrowPacket: PAVPacket;
begin
  Result:=FPacket;
end;

function TMediaPacketData.GetFormat: IMediaTrackFormat;
begin
  Result:=FFormat;
end;

function TMediaPacketData.GetStreamIndex: Integer;
begin
  Result:=FStreamIndex;
end;

function OptionalTicks(AValue: Int64): TMediaOptionalInt64;
begin
  Result:=TMediaOptionalInt64.Unknown;
  if AValue <> AV_NOPTS_VALUE then
    Result:=TMediaOptionalInt64.Create(AValue);
end;

function TMediaPacketData.GetPresentationTicks: TMediaOptionalInt64;
begin
  Result:=OptionalTicks(FPacket.pts);
end;

function TMediaPacketData.GetDecodeTicks: TMediaOptionalInt64;
begin
  Result:=OptionalTicks(FPacket.dts);
end;

function TMediaPacketData.GetDurationTicks: Int64;
begin
  Result:=FPacket.duration;
end;

function TMediaPacketData.GetKeyframe: Boolean;
begin
  Result:=(FPacket.flags AND AV_PKT_FLAG_KEY) <> 0;
end;

function TMediaPacketData.GetSize: Integer;
begin
  Result:=FPacket.size;
end;

function TMediaPacketData.GetData: Pointer;
begin
  Result:=nil;
  if FPacket.size > 0 then
    Result:=FPacket.data;
end;

function TMediaPacketData.TicksToTime(ATicks: Int64): TMediaTime;
begin
  Result:=TMediaTime.Unknown;
  if ATicks <> AV_NOPTS_VALUE then
    Result:=TMediaTime.FromTicks(ATicks, FFormat.TimeBase);
end;

function TMediaPacketData.PresentationTime: TMediaTime;
begin
  Result:=TicksToTime(FPacket.pts);
end;

function TMediaPacketData.DecodeTime: TMediaTime;
begin
  Result:=TicksToTime(FPacket.dts);
end;

function TMediaPacketData.Duration: TMediaTime;
begin
  Result:=TMediaTime.Unknown;
  if FPacket.duration > 0 then
    Result:=TicksToTime(FPacket.duration);
end;

function TMediaPacketData.CopyBytes: TBytes;
begin
  Result:=nil;
  if FPacket.size > 0 then
  begin
    SetLength(Result, FPacket.size);
    Move(FPacket.data^, Result[0], FPacket.size);
  end;
end;

function CreatePacketCopy(const AFormat: IMediaTrackFormat; const ABytes: TBytes; const APresentationTicks, ADecodeTicks: TMediaOptionalInt64;
  ADurationTicks: Int64; AKeyframe: Boolean): IMediaPacket;
begin
  Result:=CreatePacketMemory(AFormat, Pointer(ABytes), Length(ABytes), APresentationTicks, ADecodeTicks, ADurationTicks, AKeyframe);
end;

function OpenPacketData(const APacket: IMediaPacket): IMediaPacketData;
begin
  if NOT Assigned(APacket) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Open packet', 'A packet is required');
  if NOT Supports(APacket, IMediaPacketData, Result) then
    Result:=CreatePacketCopy(APacket.Format, APacket.CopyBytes, APacket.PresentationTicks, APacket.DecodeTicks, APacket.DurationTicks,
      APacket.Keyframe) AS IMediaPacketData;
end;

function TrackHasHDRTransfer(const AFormat: IMediaTrackFormat): Boolean;
var
  Native: IMediaNativeFormat;
begin
  Result:=Assigned(AFormat) AND (AFormat.Kind = mkVideo) AND Supports(AFormat, IMediaNativeFormat, Native) AND
    IsHDR(Native.BorrowParameters.color_trc);
end;

function ReadAudioTiming(const AFormat: IMediaTrackFormat): TMediaAudioTiming;
var
  Native: IMediaNativeFormat;
  Parameters: PAVCodecParameters;
begin
  if NOT Assigned(AFormat) OR (AFormat.Kind <> mkAudio) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Audio timing', 'An audio track is required');
  Result:=Default(TMediaAudioTiming);
  if NOT Supports(AFormat, IMediaNativeFormat, Native) then
    Exit;
  Parameters:=Native.BorrowParameters;
  Result.FrameSamples:=Parameters.frame_size;
  Result.InitialPadding:=Parameters.initial_padding;
  Result.TrailingPadding:=Parameters.trailing_padding;
  Result.SeekPreroll:=Parameters.seek_preroll;
end;

function ReadSampleCount(AData: PByte): Cardinal;
begin
  Result:=Cardinal(AData[0]) OR (Cardinal(AData[1]) SHL 8) OR (Cardinal(AData[2]) SHL 16) OR (Cardinal(AData[3]) SHL 24);
end;

procedure WriteSampleCount(AData: PByte; AValue: Cardinal);
begin
  AData[0]:=Byte(AValue);
  AData[1]:=Byte(AValue SHR 8);
  AData[2]:=Byte(AValue SHR 16);
  AData[3]:=Byte(AValue SHR 24);
end;

function ReadPacketDetails(const APacket: IMediaPacket): TMediaPacketDetails;
var
  Packet: PAVPacket;
  Side: PAVPacketSideData;
  I: Integer;
begin
  if NOT Assigned(APacket) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Packet details', 'A packet is required');
  Result:=Default(TMediaPacketDetails);
  Packet:=BorrowPacket(APacket);
  if NOT Assigned(Packet) then
    Exit;
  Result.Corrupt:=Packet.flags AND AV_PKT_FLAG_CORRUPT <> 0;
  Result.Discard:=Packet.flags AND AV_PKT_FLAG_DISCARD <> 0;
  Result.Disposable:=Packet.flags AND AV_PKT_FLAG_DISPOSABLE <> 0;
  Side:=Packet.side_data;
  for I:=1 to Packet.side_data_elems do
  begin
    case Side.type_ of
      AV_PKT_DATA_NEW_EXTRADATA: Result.ConfigurationChanged:=True;
      AV_PKT_DATA_PARAM_CHANGE: Result.ParametersChanged:=True;
      AV_PKT_DATA_ENCRYPTION_INIT_INFO, AV_PKT_DATA_ENCRYPTION_INFO: Result.Encrypted:=True;
      AV_PKT_DATA_SKIP_SAMPLES:
        begin
          if (Side.size <> 10) OR NOT Assigned(Side.data) OR Result.HasAudioTrim then
            raise EFFmpegMediaError.Create(mecInputOutput, 'Packet details', 'Invalid audio trimming information');
          Result.HasAudioTrim:=True;
          Result.SkipStart:=ReadSampleCount(@Side.data[0]);
          Result.SkipEnd:=ReadSampleCount(@Side.data[4]);
          Result.StartReason:=Side.data[8];
          Result.EndReason:=Side.data[9];
        end;
    else
      Result.HasOtherData:=True;
    end;
    Inc(Side);
  end;
end;

function CreatePacketWithDetails(const AFormat: IMediaTrackFormat; AData: Pointer; ASize: Integer;
  const APresentationTicks, ADecodeTicks: TMediaOptionalInt64; ADurationTicks: Int64; AKeyframe: Boolean;
  const ADetails: TMediaPacketDetails): IMediaPacket;
var
  Packet: PAVPacket;
  Data: PByte;
begin
  if ADetails.ConfigurationChanged OR ADetails.ParametersChanged OR ADetails.Encrypted OR ADetails.HasOtherData then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Create packet', 'This side data requires the original packet');
  if ADetails.HasAudioTrim then
  begin
    if NOT Assigned(AFormat) OR (AFormat.Kind <> mkAudio) then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Create packet', 'Only audio packets can trim samples');
  end else if (ADetails.SkipStart <> 0) OR (ADetails.SkipEnd <> 0) OR (ADetails.StartReason <> 0) OR (ADetails.EndReason <> 0) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Create packet', 'Set HasAudioTrim to supply trimming information');
  Result:=CreatePacketMemory(AFormat, AData, ASize, APresentationTicks, ADecodeTicks, ADurationTicks, AKeyframe);
  Packet:=BorrowPacket(Result);
  if ADetails.Corrupt then
    Packet.flags:=Packet.flags OR AV_PKT_FLAG_CORRUPT;
  if ADetails.Discard then
    Packet.flags:=Packet.flags OR AV_PKT_FLAG_DISCARD;
  if ADetails.Disposable then
    Packet.flags:=Packet.flags OR AV_PKT_FLAG_DISPOSABLE;
  if ADetails.HasAudioTrim then
  begin
    Data:=av_packet_new_side_data(Packet, AV_PKT_DATA_SKIP_SAMPLES, 10);
    if NOT Assigned(Data) then
      raise EFFmpegMediaError.Create(mecEncode, 'Create packet', 'Cannot allocate audio trimming information');
    WriteSampleCount(@Data[0], ADetails.SkipStart);
    WriteSampleCount(@Data[4], ADetails.SkipEnd);
    Data[8]:=ADetails.StartReason;
    Data[9]:=ADetails.EndReason;
  end;
end;

function ReplaceHeaders(const AFormat: IMediaTrackFormat; AData: Pointer; ASize: Integer): IMediaTrackFormat;
var
  Parameters: PAVCodecParameters;
  Bytes: TBytes;
begin
  Bytes:=nil;
  SetLength(Bytes, ASize);
  if ASize > 0 then
    Move(AData^, Bytes[0], ASize);
  Parameters:=CopyParameters(AFormat);
  try
    av_freep(@Parameters.extradata);
    Parameters.extradata_size:=0;
    SetExtraData(Parameters, Bytes);
    Result:=WrapTrackFormat(Parameters, NativeRate(AFormat.TimeBase), NativeRate(AFormat.FrameRate));
  finally
    avcodec_parameters_free(@Parameters);
  end;
end;

function CreatePacketMemory(const AFormat: IMediaTrackFormat; AData: Pointer; ASize: Integer; const APresentationTicks, ADecodeTicks: TMediaOptionalInt64;
  ADurationTicks: Int64; AKeyframe: Boolean): IMediaPacket;
var
  Packet: PAVPacket;
begin
  if NOT Assigned(AFormat) OR NOT Assigned(AData) OR (ASize < 1) OR (ASize > MEDIA_MAX_PACKET_BYTES) OR (ADurationTicks < 0) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Create packet', 'A format, 1 byte to 64 MiB and a nonnegative duration are required');
  Packet:=av_packet_alloc;
  try
    if NOT Assigned(Packet) OR (av_new_packet(Packet, ASize) < 0) then
      raise EFFmpegMediaError.Create(mecEncode, 'Create packet', 'Cannot allocate packet');
    Move(AData^, Packet.data^, ASize);
    Packet.pts:=AV_NOPTS_VALUE;
    Packet.dts:=AV_NOPTS_VALUE;
    if APresentationTicks.Known then
      Packet.pts:=APresentationTicks.Value;
    if ADecodeTicks.Known then
      Packet.dts:=ADecodeTicks.Value;
    Packet.duration:=ADurationTicks;
    if AKeyframe then
      Packet.flags:=Packet.flags OR AV_PKT_FLAG_KEY;
    Result:=TMediaPacketData.Create(Packet, AFormat, -1);
  finally
    av_packet_free(@Packet);
  end;
end;

function WrapPacket(APacket: PAVPacket; const AFormat: IMediaTrackFormat; AStreamIndex: Integer): IMediaPacket;
var
  Packet: PAVPacket;
begin
  Packet:=av_packet_clone(APacket);
  if NOT Assigned(Packet) then
    raise EFFmpegMediaError.Create(mecEncode, 'Retain packet', 'Cannot retain packet');
  Result:=TMediaPacketData.Create(Packet, AFormat, AStreamIndex);
end;

function BorrowPacket(const APacket: IMediaPacket): PAVPacket;
var
  Native: IMediaNativePacket;
begin
  Result:=nil;
  if Supports(APacket, IMediaNativePacket, Native) then
    Result:=Native.BorrowPacket;
end;

function ReferencePacket(const APacket: IMediaPacket): PAVPacket;
var
  Native: IMediaNativePacket;
  Known: IMediaPacket;
begin
  if NOT Assigned(APacket) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Reference packet', 'A packet is required');
  Known:=APacket;
  if NOT Supports(Known, IMediaNativePacket, Native) then
  begin
    Known:=CreatePacketCopy(APacket.Format, APacket.CopyBytes, APacket.PresentationTicks, APacket.DecodeTicks, APacket.DurationTicks, APacket.Keyframe);
    Native:=Known AS IMediaNativePacket;
  end;
  Result:=av_packet_clone(Native.BorrowPacket);
  if NOT Assigned(Result) then
    raise EFFmpegMediaError.Create(mecEncode, 'Reference packet', 'Cannot retain packet');
end;

constructor TPacketReaderSession.CreateOpened(const ASettings: TMediaInputSettings; const AToken: IMediaCancellationToken);
begin
  inherited Create;
  FStatus:=mrsSample;
  FKeepMissingDecodeTimes:=ASettings.KeepMissingDecodeTimes;
  ASettings.Validate;
  FOperation:=TMediaOperation.Create(AToken, ASettings.TimeoutMilliseconds);
end;

constructor TPacketReaderSession.Create(const ASource: String; AUseURL: Boolean; const ASettings: TMediaInputSettings;
  const AToken: IMediaCancellationToken);
begin
  CreateOpened(ASettings, AToken);
  if AUseURL then
    ValidateSourceURL(ASource)
  else
  if (ASource = '') OR (Pos(#0, ASource) > 0) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Open packets', 'A literal local filename without NUL is required');
  Open(ASource, AUseURL, ASettings);
  Prepare;
end;

constructor TPacketReaderSession.CreateSubtitles(const AFilename: String; ACodePage: Integer; const ASettings: TMediaInputSettings;
  const AToken: IMediaCancellationToken);
begin
  CreateOpened(ASettings, AToken);
  if (AFilename = '') OR (Pos(#0, AFilename) > 0) OR (ACodePage < 0) OR (ACodePage > 65535) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Open subtitles', 'A literal local filename without NUL and a valid code page are required');
  FOperation.Check('Open subtitles');
  FInput:=OpenSubtitleFile(AFilename, ACodePage, ASettings, FOperation);
  Prepare;
end;

destructor TPacketReaderSession.Destroy;
begin
  Close;
  inherited Destroy;
end;

procedure TPacketReaderSession.Close;
begin
  FQueue:=nil;
  FreeAndNil(FInput);
  // The input's native callbacks borrow the operation until input close completes.
  FreeAndNil(FOperation);
end;

procedure TPacketReaderSession.CheckNative(ACode: Integer; const AOperation: String);
begin
  FOperation.Check(AOperation);
  if ACode < 0 then
    raise EFFmpegMediaError.Create(mecInputOutput, AOperation, FFmpegErrorText(ACode), ACode);
end;

procedure TPacketReaderSession.Open(const ASource: String; AUseURL: Boolean; const ASettings: TMediaInputSettings);
var
  Options: PAVDictionary;
  Entry: PAVDictionaryEntry;
  Code: Integer;
begin
  FOperation.Check('Open packets');
  FInput:=TFFmpegInput.Create;
  Options:=InputOptions(ASettings);
  try
    Code:=ProbeSource(FInput, ASource, AUseURL, Options, ASettings, FOperation);
    CheckNative(Code, 'Open packets');
    Entry:=av_dict_iterate(Options, nil);
    if Assigned(Entry) then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Open packets', 'Unconsumed demuxer option: ' + UTF8PtrToString(Entry.key));
  finally
    av_dict_free(@Options);
  end;
  if Int64(FInput.FormatContext.nb_streams) > ASettings.MaxStreams then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Open packets', 'Stream limit exceeded');
end;

procedure TPacketReaderSession.Prepare;
begin
  FInfo:=Snapshot(FInput.FormatContext);
end;

function TPacketReaderSession.Selected(AStreamIndex: Integer): Boolean;
var
  I: Integer;
begin
  Result:=Length(FSelected) = 0;
  for I:=0 to High(FSelected) do
    if FSelected[I] = AStreamIndex then
      Exit(True);
end;

procedure TPacketReaderSession.ApplySelection;
var
  Stream: PAVStream;
  I: Integer;
begin
  for I:=0 to Integer(FInput.FormatContext.nb_streams) - 1 do
  begin
    Stream:=PPtrIdx(FInput.FormatContext.streams, I);
    if I >= Length(FDiscard) then
    begin
      SetLength(FDiscard, I + 1);
      FDiscard[I]:=Stream.discard;
    end;
    if Length(FSelected) = 0 then
      Stream.discard:=FDiscard[I]
    else
    if Selected(I) then
      Stream.discard:=AVDISCARD_DEFAULT
    else
      Stream.discard:=AVDISCARD_ALL;
  end;
end;

procedure TPacketReaderSession.SelectStreams(const AStreams: Array of Integer);
var
  I, Count: Integer;
begin
  if NOT Assigned(FInput) then
    raise EFFmpegMediaError.Create(mecInvalidState, 'Select streams', 'Packet reader is closed');
  for I:=0 to High(AStreams) do
    if (AStreams[I] < 0) OR (Int64(AStreams[I]) >= FInput.FormatContext.nb_streams) then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Select streams', 'No stream has the index ' + IntToStr(AStreams[I]));
  SetLength(FSelected, Length(AStreams));
  for I:=0 to High(AStreams) do
    FSelected[I]:=AStreams[I];
  ApplySelection;
  Count:=0;
  for I:=0 to High(FQueue) do
    if Selected(FQueue[I].StreamIndex) then
    begin
      FQueue[Count]:=FQueue[I];
      Inc(Count);
    end;
  SetLength(FQueue, Count);
end;

function TPacketReaderSession.Cover: IMediaPacket;
var
  Streams: TMediaStreams;
  Metadata: TMediaMetadata;
  Stream: PAVStream;
  I, J: Integer;
  Front: Boolean;
begin
  Result:=nil;
  if NOT Assigned(FInput) then
    raise EFFmpegMediaError.Create(mecInvalidState, 'Read cover', 'Packet reader is closed');
  Streams:=FInfo.Streams;
  for I:=0 to High(Streams) do
  begin
    if NOT Streams[I].AttachedArt then
      Continue;
    Stream:=PPtrIdx(FInput.FormatContext.streams, Streams[I].Index);
    if (Stream.attached_pic.size < 1) OR (Stream.attached_pic.size > MEDIA_MAX_PACKET_BYTES) then
      Continue;
    Front:=False;
    Metadata:=Streams[I].Metadata;
    for J:=0 to High(Metadata) do
      if SameText(Metadata[J].Key, 'comment') AND SameText(Metadata[J].Value, 'Cover (front)') then
        Front:=True;
    if Front OR NOT Assigned(Result) then
      Result:=WrapPacket(@Stream.attached_pic, GetFormat(Streams[I].Index), Streams[I].Index);
    if Front then
      Exit;
  end;
end;

function TPacketReaderSession.CurrentMetadata(AStreamIndex: Integer): TMediaMetadata;
begin
  if NOT Assigned(FInput) then
    raise EFFmpegMediaError.Create(mecInvalidState, 'Read metadata', 'Packet reader is closed');
  if AStreamIndex = -1 then
    Exit(PublicMetadata(FInput.FormatContext.metadata));
  if (AStreamIndex < 0) OR (Int64(AStreamIndex) >= FInput.FormatContext.nb_streams) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Read metadata', 'No stream has this index');
  Result:=PublicMetadata(PPtrIdx(FInput.FormatContext.streams, AStreamIndex).metadata);
end;

function TPacketReaderSession.GetInfo: TMediaInfo;
begin
  Result:=FInfo;
end;

function TPacketReaderSession.GetFormat(AStreamIndex: Integer): IMediaTrackFormat;
var
  Stream: PAVStream;
begin
  if NOT Assigned(FInput) then
    raise EFFmpegMediaError.Create(mecInvalidState, 'Track format', 'Packet reader is closed');
  if (AStreamIndex < 0) OR (Int64(AStreamIndex) >= FInput.FormatContext.nb_streams) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Track format', 'No stream has this index');
  // MPEG streams can gain streams while reading, so formats are built on demand.
  if AStreamIndex >= Length(FFormats) then
    SetLength(FFormats, AStreamIndex + 1);
  if NOT Assigned(FFormats[AStreamIndex]) then
  begin
    Stream:=PPtrIdx(FInput.FormatContext.streams, AStreamIndex);
    FFormats[AStreamIndex]:=WrapTrackFormat(Stream.codecpar, Stream.time_base, Stream.avg_frame_rate);
  end;
  Result:=FFormats[AStreamIndex];
end;

function TPacketReaderSession.Read(out APacket: IMediaPacket): TMediaReadStatus;
var
  Packet: PAVPacket;
  Code: Integer;
begin
  Packet:=av_packet_alloc;
  if NOT Assigned(Packet) then
    raise EFFmpegMediaError.Create(mecInputOutput, 'Read packet', 'Cannot allocate packet');
  try
    while True do
    begin
      FOperation.Check('Read packet');
      Code:=FInput.ReadPacket(Packet);
      FOperation.Check('Read packet');
      if Code = AVERROR_EOF then
        Exit(mrsEndOfInput);
      if Code = AVERROR_EAGAIN then
      begin
        Sleep(1);
        Continue;
      end;
      if (Code < 0) OR Selected(Packet.stream_index) then
        Break;
      // A stream that appeared after the selection.
      av_packet_unref(Packet);
      ApplySelection;
    end;
    CheckNative(Code, 'Read packet');
    if (Packet.size < 0) OR (Packet.size > MEDIA_MAX_PACKET_BYTES) then
      raise EFFmpegMediaError.Create(mecInputOutput, 'Read packet', 'Packet exceeds 64 MiB');
    // The packet already owns its data and side data. Hand over that reference.
    APacket:=TMediaPacketData.Create(Packet, GetFormat(Packet.stream_index), Packet.stream_index);
    Result:=mrsSample;
  finally
    av_packet_free(@Packet);
  end;
end;

procedure TPacketReaderSession.Append(const APacket: IMediaPacket);
begin
  SetLength(FQueue, Length(FQueue) + 1);
  FQueue[High(FQueue)]:=APacket;
end;

// Matroska stores no decode times, and FFmpeg cannot derive those of the first
// reordered pictures. Looks ahead to the first known one and counts back.
procedure TPacketReaderSession.RestoreDecodeTimes;
const
  MAX_LOOKAHEAD = 512;
var
  Head, Native: PAVPacket;
  Packet: IMediaPacket;
  Stream: PAVStream;
  Indexes: Array of Integer;
  Times: Array of Int64;
  Step, Next, Swap: Int64;
  I, J: Integer;
  Ended: Boolean;
begin
  Head:=(FQueue[0] AS IMediaNativePacket).BorrowPacket;
  if (Head.dts <> AV_NOPTS_VALUE) OR (Head.pts = AV_NOPTS_VALUE) then
    Exit;
  Stream:=PPtrIdx(FInput.FormatContext.streams, Head.stream_index);
  if (Stream.codecpar.codec_type <> AVMEDIA_TYPE_VIDEO) OR (Stream.codecpar.video_delay = 0) then
  begin
    Head.dts:=Head.pts;
    Exit;
  end;
  Next:=AV_NOPTS_VALUE;
  I:=0;
  Ended:=False;
  while NOT Ended AND (Next = AV_NOPTS_VALUE) do
  begin
    if I = Length(FQueue) then
    begin
      Ended:=(I >= MAX_LOOKAHEAD) OR (Read(Packet) <> mrsSample);
      if Ended then
        Break;
      Append(Packet);
    end;
    Native:=(FQueue[I] AS IMediaNativePacket).BorrowPacket;
    if Native.stream_index = Head.stream_index then
      if Native.dts <> AV_NOPTS_VALUE then
        Next:=Native.dts
      else
      if Native.pts <> AV_NOPTS_VALUE then
      begin
        SetLength(Indexes, Length(Indexes) + 1);
        Indexes[High(Indexes)]:=I;
      end;
    Inc(I);
  end;
  Step:=Head.duration;
  if (Step <= 0) AND (Stream.avg_frame_rate.num > 0) AND (Stream.avg_frame_rate.den > 0) then
    Step:=av_rescale_q(1, av_inv_q(Stream.avg_frame_rate), Stream.time_base);
  if Step <= 0 then
    Step:=1;
  if Next <> AV_NOPTS_VALUE then
  begin
    for I:=High(Indexes) downto 0 do
    begin
      Native:=(FQueue[Indexes[I]] AS IMediaNativePacket).BorrowPacket;
      Dec(Next, Step);
      if Next > Native.pts then
        Next:=Native.pts;
      Native.dts:=Next;
    end;
    Exit;
  end;
  // No decode time at all: display order, shifted by the reorder depth.
  SetLength(Times, Length(Indexes));
  for I:=0 to High(Indexes) do
    Times[I]:=(FQueue[Indexes[I]] AS IMediaNativePacket).BorrowPacket.pts;
  for I:=1 to High(Times) do
    for J:=I downto 1 do
      if Times[J] < Times[J - 1] then
      begin
        Swap:=Times[J];
        Times[J]:=Times[J - 1];
        Times[J - 1]:=Swap;
      end;
  for I:=0 to High(Indexes) do
    (FQueue[Indexes[I]] AS IMediaNativePacket).BorrowPacket.dts:=Times[I] - Int64(Stream.codecpar.video_delay) * Step;
end;

function TPacketReaderSession.ReadPacket(out APacket: IMediaPacket): TMediaReadStatus;
var
  Packet: IMediaPacket;
  I: Integer;
begin
  APacket:=nil;
  if NOT Assigned(FInput) then
    raise EFFmpegMediaError.Create(mecInvalidState, 'Read packet', 'Packet reader is closed');
  if FStatus IN [mrsCancelled, mrsTimedOut] then
    Exit(FStatus);
  FOperation.RestartTimeout;
  try
    if Length(FQueue) = 0 then
    begin
      FStatus:=Read(Packet);
      if FStatus <> mrsSample then
        Exit(FStatus);
      if FKeepMissingDecodeTimes OR Packet.DecodeTicks.Known then
      begin
        APacket:=Packet;
        Exit(mrsSample);
      end;
      Append(Packet);
    end;
    if Length(FQueue) > 0 then
    begin
      if NOT FKeepMissingDecodeTimes then
        RestoreDecodeTimes;
      APacket:=FQueue[0];
      for I:=1 to High(FQueue) do
        FQueue[I - 1]:=FQueue[I];
      SetLength(FQueue, Length(FQueue) - 1);
      FStatus:=mrsSample;
    end;
  except
    on EMediaCancelled do
      FStatus:=mrsCancelled;
    on EMediaTimedOut do
      FStatus:=mrsTimedOut;
  end;
  Result:=FStatus;
end;

function TPacketReaderSession.FormatName: String;
begin
  Result:=UTF8PtrToString(FInput.FormatContext.iformat.name);
end;

function TPacketReaderSession.Origin: Int64;
begin
  Result:=0;
  if FInfo.StartTime.Valid then
    Result:=FInfo.StartTime.Microseconds;
end;

// Timestamp seeks in formats without an index can miss the first packets.
procedure TPacketReaderSession.SeekNative(AStreamIndex: Integer; APosition: Int64; AByteStart: Boolean);
var
  Microseconds: TAVRational;
  Position: Int64;
  Name: String;
begin
  Name:=FormatName;
  // These index every stream. Matroska often has no index for sound and would
  // then read on to the end.
  if (AStreamIndex >= 0) AND NOT AByteStart AND ((Pos('mov,', Name) = 1) OR (Name = 'avi')) then
  begin
    Microseconds.num:=1;
    Microseconds.den:=1000000;
    Position:=av_rescale_q(APosition, Microseconds, PPtrIdx(FInput.FormatContext.streams, AStreamIndex).time_base);
    if avformat_seek_file(FInput.FormatContext, AStreamIndex, Low(Int64), Position, Position, 0) >= 0 then
      Exit;
    FOperation.Check('Seek packets');
  end;
  if AByteStart then
    CheckNative(avformat_seek_file(FInput.FormatContext, -1, 0, 0, 0, AVSEEK_FLAG_BYTE), 'Seek packets')
  else
    CheckNative(avformat_seek_file(FInput.FormatContext, -1, Low(Int64), APosition, APosition, 0), 'Seek packets');
end;

// Formats without an index, such as MPEG-TS, seek by time only and land between
// keyframes. Reads ahead to find the last keyframe at or before the target. Until
// the first codec header after such a seek, FFmpeg flags every picture as a
// keyframe; in that leading run only the last one, followed by an ordinary
// picture, is genuine.
function TPacketReaderSession.FindKeyframe(AStreamIndex: Integer; APosition, ATarget: Int64; AIndexed, AFromStart: Boolean): Boolean;
var
  Packet: IMediaPacket;
  Found, Time: Int64;
  Pass: Integer;
  Trusted: Boolean;
begin
  Result:=False;
  Found:=Low(Int64);
  Trusted:=AFromStart;
  for Pass:=0 to 1 do
  begin
    SeekNative(AStreamIndex, APosition, AFromStart AND NOT AIndexed);
    while Read(Packet) = mrsSample do
      if (Packet.StreamIndex = AStreamIndex) AND Packet.PresentationTicks.Known then
      begin
        Time:=Packet.PresentationTime.Microseconds;
        if Packet.Keyframe AND ((AIndexed AND (Time <= ATarget)) OR ((Pass = 1) AND (Time = Found))) then
        begin
          Append(Packet);
          Exit(True);
        end;
        // The second pass must not forget what the first one found.
        if Pass = 0 then
          if NOT Packet.Keyframe then
            Trusted:=True
          else
          if Time <= ATarget then
            Found:=Time
          else
          if NOT Trusted then
            Found:=Low(Int64);
        if Packet.DecodeTicks.Known AND (Packet.DecodeTime.Microseconds > ATarget) then
          Break;
      end;
    if NOT Trusted OR (Found = Low(Int64)) then
      Exit;
  end;
end;

// The same for streams whose packets are nearly all independent. They may pause for
// long, so the time of the other streams also ends the search, soon after ALimit.
function TPacketReaderSession.FindPacket(AStreamIndex: Integer; APosition, ATarget, ALimit: Int64; AFromStart: Boolean): Boolean;
const
  INTERLEAVING = 2000000;
var
  Packet: IMediaPacket;
  Found, Time: Int64;
  Pass: Integer;
  Name: String;
begin
  Result:=False;
  Found:=Low(Int64);
  Name:=FormatName;
  for Pass:=0 to 1 do
  begin
    SeekNative(AStreamIndex, APosition, AFromStart AND ((Name = 'mpegts') OR (Name = 'mpeg')));
    while Read(Packet) = mrsSample do
      if Packet.StreamIndex <> AStreamIndex then
      begin
        if Packet.DecodeTicks.Known AND (Packet.DecodeTime.Microseconds > ALimit + INTERLEAVING) then
          Break;
      end else
      if Packet.PresentationTicks.Known then
      begin
        Time:=Packet.PresentationTime.Microseconds;
        if Time > ATarget then
          Break;
        if NOT Packet.Keyframe then
          Continue;
        if (Pass = 1) AND (Time = Found) then
        begin
          Append(Packet);
          Exit(True);
        end;
        Found:=Max(Found, Time);
      end;
    if Found = Low(Int64) then
      Exit;
  end;
end;

procedure TPacketReaderSession.SeekOther(AStreamIndex: Integer; ATarget: Int64);
const
  LONGEST_TEXT = 60000000;
var
  Back, Limit, Position: Int64;
  Last: Boolean;
begin
  Back:=0;
  Limit:=ATarget;
  repeat
    Position:=Max(ATarget - Back, Origin);
    if FindPacket(AStreamIndex, Position, ATarget, Limit, Position = Origin) then
      Exit;
    Last:=(Position = Origin) OR ((Back >= LONGEST_TEXT) AND (GetFormat(AStreamIndex).Kind <> mkAudio));
    // Nothing begins between there and the target.
    Limit:=Position;
    Back:=Back * 4 + 1000000;
    if (Back > LONGEST_TEXT) AND (Limit > ATarget - LONGEST_TEXT) then
      Back:=LONGEST_TEXT;
  until Last;
  SeekNative(-1, ATarget, False);
end;

// The target in the source's own time.
function TPacketReaderSession.BeginSeek(const APosition: TMediaTime): Int64;
begin
  if NOT Assigned(FInput) OR (FStatus IN [mrsCancelled, mrsTimedOut]) then
    raise EFFmpegMediaError.Create(mecInvalidState, 'Seek packets', 'Packet reader is closed or interrupted');
  if NOT FInfo.Seekable then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Seek packets', 'Input is not seekable');
  if NOT APosition.Valid OR (APosition.Microseconds < 0) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Seek packets', 'A known nonnegative position is required');
  Result:=APosition.Microseconds + Origin;
  FOperation.RestartTimeout;
  FQueue:=nil;
  FStatus:=mrsSample;
end;

procedure TPacketReaderSession.SeekVideo(AStreamIndex: Integer; ATarget: Int64);
var
  Back: Int64;
  Name: String;
  Indexed: Boolean;
begin
  Name:=FormatName;
  Indexed:=(Pos('mov,', Name) = 1) OR (Pos('matroska', Name) = 1) OR (Name = 'avi') OR (Name = 'flv');
  Back:=0;
  if NOT Indexed then
    Back:=1000000;
  while ATarget - Back > Origin do
  begin
    if FindKeyframe(AStreamIndex, ATarget - Back, ATarget, Indexed, False) then
      Exit;
    Back:=Back * 4 + 1000000;
  end;
  if FindKeyframe(AStreamIndex, Origin, ATarget, Indexed, True) then
    Exit;
  // No picture that early, as when sound starts first: deliver everything.
  SeekNative(-1, Origin, NOT Indexed);
end;

procedure TPacketReaderSession.Seek(const APosition: TMediaTime);
var
  Streams: TMediaStreams;
  Target: Int64;
  Video, I: Integer;
begin
  Target:=BeginSeek(APosition);
  Video:=TMediaProbe.SelectStream(FInfo, mkVideo);
  if (Video >= 0) AND NOT Selected(Video) then
  begin
    Video:=-1;
    Streams:=FInfo.Streams;
    for I:=High(Streams) downto 0 do
      if (Streams[I].Kind = mkVideo) AND NOT Streams[I].AttachedArt AND Selected(Streams[I].Index) then
        Video:=Streams[I].Index;
  end;
  if Video >= 0 then
    SeekVideo(Video, Target)
  else
    SeekNative(-1, Target, False);
end;

procedure TPacketReaderSession.Seek(const APosition: TMediaTime; AStreamIndex: Integer);
var
  Target: Int64;
begin
  if Assigned(FInput) AND ((AStreamIndex < 0) OR (Int64(AStreamIndex) >= FInput.FormatContext.nb_streams) OR NOT Selected(AStreamIndex) OR
    ((PPtrIdx(FInput.FormatContext.streams, AStreamIndex).disposition AND AV_DISPOSITION_ATTACHED_PIC) <> 0)) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Seek packets', 'A selected stream that runs in time is required');
  Target:=BeginSeek(APosition);
  if GetFormat(AStreamIndex).Kind = mkVideo then
    SeekVideo(AStreamIndex, Target)
  else
    SeekOther(AStreamIndex, Target);
end;

function PrependHeaders(var APacket: PAVPacket; const AHeaders: TBytes): Integer;
var
  Extended: PAVPacket;
begin
  Result:=0;
  if (Length(AHeaders) = 0) OR ((APacket.flags AND AV_PKT_FLAG_KEY) = 0) OR
    ((APacket.size >= Length(AHeaders)) AND CompareMem(APacket.data, @AHeaders[0], Length(AHeaders))) then
    Exit;
  Extended:=av_packet_alloc;
  if NOT Assigned(Extended) then
    Exit(AVERROR_ENOMEM);
  Result:=av_new_packet(Extended, Length(AHeaders) + APacket.size);
  if Result >= 0 then
    Result:=av_packet_copy_props(Extended, APacket);
  if Result < 0 then
  begin
    av_packet_free(@Extended);
    Exit;
  end;
  Move(AHeaders[0], Extended.data^, Length(AHeaders));
  Move(APacket.data^, PByte(NativeUInt(Extended.data) + NativeUInt(Length(AHeaders)))^, APacket.size);
  av_packet_free(@APacket);
  APacket:=Extended;
end;

function OpenPacketReader(const ASource: String; AUseURL: Boolean; const ASettings: TMediaInputSettings;
  const AToken: IMediaCancellationToken): IMediaPacketReader;
begin
  Result:=TPacketReaderSession.Create(ASource, AUseURL, ASettings, AToken);
end;

function OpenSubtitleReader(const AFilename: String; ACodePage: Integer; const ASettings: TMediaInputSettings;
  const AToken: IMediaCancellationToken): IMediaPacketReader;
begin
  Result:=TPacketReaderSession.CreateSubtitles(AFilename, ACodePage, ASettings, AToken);
end;

end.
