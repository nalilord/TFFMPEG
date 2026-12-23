unit TFFmpeg.Media.Internal.Multiplexer;

interface

uses
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Streams,
  TFFmpeg.Media.Multiplexer;

type
  TMediaOutputTarget = (motFile, motStream, motURL);

function OpenMultiplexer(ATarget: TMediaOutputTarget; const AName: String; const AStream: IMediaOutputStream;
  const ASettings: TMediaMultiplexerSettings; const AToken: IMediaCancellationToken): IMediaMultiplexer;

implementation

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  FFTypes,
  libavcodec_codec_id,
  libavcodec_codec_par,
  libavcodec_packet,
  libavformat,
  libavutil,
  libavutil_dict,
  libavutil_mathematics,
  libavutil_rational,
  TFFmpeg.Output,
  TFFmpeg.Utils,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Writer,
  TFFmpeg.Media.Packets,
  TFFmpeg.Media.Encoder,
  TFFmpeg.Media.Internal.Encoder,
  TFFmpeg.Media.Internal.Files,
  TFFmpeg.Media.Internal.Native,
  TFFmpeg.Media.Internal.Packets;

type
  TMuxTrackState = record
    Format: IMediaTrackFormat;
    TimeBase: TAVRational;
    Offset: Int64;
    LastDecode: Int64;
    Packets: Int64;
    FromEncoder: Boolean;
    Ended: Boolean;
    InProgram: Boolean;
    // Codec headers to repeat before keyframes, where the container stores none.
    Headers: TBytes;
  end;

  TMuxSession = class(TInterfacedObject, IMediaMultiplexer)
  private
    FSettings: TMediaMultiplexerSettings;
    FMuxer: String;
    FState: TMediaWriterState;
    FOperation: TMediaOperation;
    FFile: TMediaLocalOutput;
    FOutput: TFFmpegOutput;
    FTracks: Array of TMuxTrackState;
    FServiceIDs: Array of Integer;
    procedure Open(ATarget: TMediaOutputTarget; const AName: String; const AStream: IMediaOutputStream);
    procedure CheckNative(ACode: Integer; ACategory: TMediaErrorCategory; const AOperation: String);
    procedure RequireState(AStates: Integer; const AOperation: String);
    procedure Cleanup;
    procedure Fail;
    procedure SetText(var ADictionary: PAVDictionary; const AKey, AValue: String);
    procedure SetMetadata(var ADictionary: PAVDictionary; const AMetadata: TMediaMetadata);
    function MuxerOptions: TMediaOptions;
    function NewTrack(const AFormat: IMediaTrackFormat; const AEncoder: IMediaEncoder; const ASettings: TMediaTrackSettings;
      AProgram: Integer): IMediaTrack;
    procedure AddHeaders(var APacket: PAVPacket; const AHeaders: TBytes);
    procedure Submit(AIndex: Integer; const APacket: IMediaPacket);
  public
    constructor Create(const ASettings: TMediaMultiplexerSettings; const AToken: IMediaCancellationToken);
    destructor Destroy; override;
    function GetState: TMediaWriterState;
    function AddProgram(AServiceID: Integer; const AName: String = ''; const AProvider: String = ''): IMediaProgram;
    function AddTrack(const AEncoder: IMediaEncoder): IMediaTrack; overload;
    function AddTrack(const AEncoder: IMediaEncoder; const ASettings: TMediaTrackSettings): IMediaTrack; overload;
    function AddTrack(const AFormat: IMediaTrackFormat): IMediaTrack; overload;
    function AddTrack(const AFormat: IMediaTrackFormat; const ASettings: TMediaTrackSettings): IMediaTrack; overload;
    procedure Start;
    procedure Finish;
    procedure Abort;
  end;

  // Tracks and programs keep the session alive; the session only knows indexes,
  // so no reference cycle arises when an encoder holds its track as sink.
  TMuxTrack = class(TInterfacedObject, IMediaPacketSink, IMediaTrack)
  private
    FKeep: IMediaMultiplexer;
    FSession: TMuxSession;
    FIndex: Integer;
  public
    constructor Create(ASession: TMuxSession; AIndex: Integer);
    procedure SubmitPacket(const APacket: IMediaPacket);
    procedure EndPackets;
    function GetIndex: Integer;
    function GetFormat: IMediaTrackFormat;
    function GetPacketCount: Int64;
  end;

  TMuxProgram = class(TInterfacedObject, IMediaProgram)
  private
    FKeep: IMediaMultiplexer;
    FSession: TMuxSession;
    FServiceID: Integer;
  public
    constructor Create(ASession: TMuxSession; AServiceID: Integer);
    function GetServiceID: Integer;
    function AddTrack(const AEncoder: IMediaEncoder; APID: Integer = 0; const ALanguage: String = ''): IMediaTrack; overload;
    function AddTrack(const AEncoder: IMediaEncoder; const ASettings: TMediaTrackSettings): IMediaTrack; overload;
    function AddTrack(const AFormat: IMediaTrackFormat; APID: Integer = 0; const ALanguage: String = ''): IMediaTrack; overload;
    function AddTrack(const AFormat: IMediaTrackFormat; const ASettings: TMediaTrackSettings): IMediaTrack; overload;
  end;

const
  STATE_CONFIGURING = 1;
  STATE_WRITING = 2;
  NO_PROGRAM = -1;
  DEFAULT_SEND_AHEAD_MS = 700;

constructor TMuxTrack.Create(ASession: TMuxSession; AIndex: Integer);
begin
  inherited Create;
  FKeep:=ASession;
  FSession:=ASession;
  FIndex:=AIndex;
end;

procedure TMuxTrack.SubmitPacket(const APacket: IMediaPacket);
begin
  FSession.Submit(FIndex, APacket);
end;

procedure TMuxTrack.EndPackets;
begin
  FSession.FTracks[FIndex].Ended:=True;
end;

function TMuxTrack.GetIndex: Integer;
begin
  Result:=FIndex;
end;

function TMuxTrack.GetFormat: IMediaTrackFormat;
begin
  Result:=FSession.FTracks[FIndex].Format;
end;

function TMuxTrack.GetPacketCount: Int64;
begin
  Result:=FSession.FTracks[FIndex].Packets;
end;

constructor TMuxProgram.Create(ASession: TMuxSession; AServiceID: Integer);
begin
  inherited Create;
  FKeep:=ASession;
  FSession:=ASession;
  FServiceID:=AServiceID;
end;

function TMuxProgram.GetServiceID: Integer;
begin
  Result:=FServiceID;
end;

function TMuxProgram.AddTrack(const AEncoder: IMediaEncoder; APID: Integer; const ALanguage: String): IMediaTrack;
begin
  Result:=AddTrack(AEncoder, TMediaTrackSettings.Create(ALanguage, '', APID));
end;

function TMuxProgram.AddTrack(const AEncoder: IMediaEncoder; const ASettings: TMediaTrackSettings): IMediaTrack;
begin
  Result:=FSession.NewTrack(nil, AEncoder, ASettings, FServiceID);
end;

function TMuxProgram.AddTrack(const AFormat: IMediaTrackFormat; APID: Integer; const ALanguage: String): IMediaTrack;
begin
  Result:=AddTrack(AFormat, TMediaTrackSettings.Create(ALanguage, '', APID));
end;

function TMuxProgram.AddTrack(const AFormat: IMediaTrackFormat; const ASettings: TMediaTrackSettings): IMediaTrack;
begin
  Result:=FSession.NewTrack(AFormat, nil, ASettings, FServiceID);
end;

constructor TMuxSession.Create(const ASettings: TMediaMultiplexerSettings; const AToken: IMediaCancellationToken);
begin
  inherited Create;
  ASettings.Validate;
  FSettings:=ASettings;
  FMuxer:=ASettings.EffectiveMuxerName;
  FOperation:=TMediaOperation.Create(AToken, ASettings.TimeoutMilliseconds);
end;

destructor TMuxSession.Destroy;
begin
  Cleanup;
  FOperation.Free;
  inherited Destroy;
end;

procedure TMuxSession.Cleanup;
begin
  // Close IO before deleting the temporary file.
  FreeAndNil(FOutput);
  FreeAndNil(FFile);
end;

procedure TMuxSession.Fail;
begin
  FState:=mwsFailed;
  Cleanup;
end;

procedure TMuxSession.CheckNative(ACode: Integer; ACategory: TMediaErrorCategory; const AOperation: String);
begin
  FOperation.Check(AOperation);
  if ACode >= 0 then
    Exit;
  if FOutput.StreamError <> '' then
    raise EFFmpegMediaError.Create(mecInputOutput, AOperation, 'Output stream failed: ' + FOutput.StreamError, ACode);
  raise EFFmpegMediaError.Create(ACategory, AOperation, FFmpegErrorText(ACode), ACode);
end;

procedure TMuxSession.RequireState(AStates: Integer; const AOperation: String);
begin
  if ((FState = mwsConfiguring) AND ((AStates AND STATE_CONFIGURING) <> 0)) OR ((FState = mwsWriting) AND ((AStates AND STATE_WRITING) <> 0)) then
    Exit;
  if FState = mwsWriting then
    raise EFFmpegMediaError.Create(mecInvalidState, AOperation, 'Add programs and tracks before the first packet');
  raise EFFmpegMediaError.Create(mecInvalidState, AOperation, 'Multiplexer has finished, failed or been aborted');
end;

procedure TMuxSession.SetText(var ADictionary: PAVDictionary; const AKey, AValue: String);
var
  Key, Value: UTF8String;
begin
  if AValue = '' then
    Exit;
  if (AKey = '') OR (Pos(#0, AKey + AValue) > 0) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Set metadata', 'Metadata requires names and values without NUL');
  Key:=StringToUTF8String(AKey);
  Value:=StringToUTF8String(AValue);
  CheckNative(av_dict_set(@ADictionary, PAnsiChar(Key), PAnsiChar(Value), 0), mecEncode, 'Set metadata');
end;

procedure TMuxSession.SetMetadata(var ADictionary: PAVDictionary; const AMetadata: TMediaMetadata);
var
  I: Integer;
begin
  for I:=0 to Length(AMetadata) - 1 do
    SetText(ADictionary, AMetadata[I].Key, AMetadata[I].Value);
end;

function KnownProtocol(const AURL: String): Boolean;
const
  PROTOCOLS: Array[0..7] of String = ('udp', 'rtp', 'srt', 'tcp', 'rtmp', 'rtmps', 'http', 'https');
var
  I: Integer;
begin
  Result:=False;
  for I:=0 to High(PROTOCOLS) do
    Result:=Result OR (Pos(PROTOCOLS[I] + '://', LowerCase(AURL)) = 1);
end;

procedure TMuxSession.Open(ATarget: TMediaOutputTarget; const AName: String; const AStream: IMediaOutputStream);
var
  SendAhead: Integer;
begin
  FOperation.Check('Open multiplexer');
  FOutput:=TFFmpegOutput.Create;
  case ATarget of
    motFile:
      begin
        if (AName = '') OR (Pos(#0, AName) > 0) then
          raise EFFmpegMediaError.Create(mecInvalidSettings, 'Open multiplexer', 'A local destination filename without NUL is required');
        CheckNative(FOutput.Allocate(FMuxer, AName), mecUnsupported, 'Select muxer');
        FFile:=TMediaLocalOutput.Create(AName, FSettings.Overwrite);
        CheckNative(FOutput.Allocate(FMuxer, FFile.Temporary), mecUnsupported, 'Select muxer');
      end;
    motStream:
      begin
        if NOT Assigned(AStream) then
          raise EFFmpegMediaError.Create(mecInvalidSettings, 'Open multiplexer', 'An output stream is required');
        CheckNative(FOutput.AllocateStream(FMuxer, AStream), mecUnsupported, 'Select muxer');
      end;
    motURL:
      begin
        if (Pos(#0, AName) > 0) OR NOT KnownProtocol(AName) then
          raise EFFmpegMediaError.Create(mecInvalidSettings, 'Open multiplexer', 'A udp, rtp, srt, tcp, rtmp or http address is required');
        CheckNative(FOutput.AllocateURL(FMuxer, AName), mecUnsupported, 'Select muxer');
      end;
  end;
  SetMetadata(FOutput.FormatContext.metadata, FSettings.Metadata);
  if FMuxer <> 'mpegts' then
    Exit;
  // Without this the library, unlike its command line tool, sends data only when
  // it is due and so too late for any receiver.
  SendAhead:=FSettings.Broadcast.SendAheadMilliseconds;
  if SendAhead = 0 then
    SendAhead:=DEFAULT_SEND_AHEAD_MS;
  FOutput.FormatContext.max_delay:=SendAhead * 1000;
  // The muxer takes the network name from this global entry.
  SetText(FOutput.FormatContext.metadata, 'service_provider', FSettings.Broadcast.NetworkName);
end;

function TMuxSession.GetState: TMediaWriterState;
begin
  Result:=FState;
end;

function TMuxSession.AddProgram(AServiceID: Integer; const AName, AProvider: String): IMediaProgram;
var
  Added: PAVProgram;
  I: Integer;
begin
  RequireState(STATE_CONFIGURING, 'Add program');
  if FMuxer <> 'mpegts' then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Add program', 'Only MPEG-TS supports programs');
  if (AServiceID < 1) OR (AServiceID > $FFFF) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Add program', 'Service ID must be 1 to 65535');
  for I:=0 to Length(FServiceIDs) - 1 do
    if FServiceIDs[I] = AServiceID then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Add program', 'Duplicate service ID ' + IntToStr(AServiceID));
  Added:=av_new_program(FOutput.FormatContext, AServiceID);
  if NOT Assigned(Added) then
    raise EFFmpegMediaError.Create(mecEncode, 'Add program', 'Cannot allocate program');
  SetLength(FServiceIDs, Length(FServiceIDs) + 1);
  FServiceIDs[High(FServiceIDs)]:=AServiceID;
  SetText(Added.metadata, 'service_name', AName);
  SetText(Added.metadata, 'service_provider', AProvider);
  Result:=TMuxProgram.Create(Self, AServiceID);
end;

function TMuxSession.AddTrack(const AEncoder: IMediaEncoder): IMediaTrack;
begin
  Result:=AddTrack(AEncoder, TMediaTrackSettings.Create);
end;

function TMuxSession.AddTrack(const AEncoder: IMediaEncoder; const ASettings: TMediaTrackSettings): IMediaTrack;
begin
  Result:=NewTrack(nil, AEncoder, ASettings, NO_PROGRAM);
end;

function TMuxSession.AddTrack(const AFormat: IMediaTrackFormat): IMediaTrack;
begin
  Result:=AddTrack(AFormat, TMediaTrackSettings.Create);
end;

function TMuxSession.AddTrack(const AFormat: IMediaTrackFormat; const ASettings: TMediaTrackSettings): IMediaTrack;
begin
  Result:=NewTrack(AFormat, nil, ASettings, NO_PROGRAM);
end;

function NativeRate(const AValue: TMediaRate): TAVRational;
begin
  Result.num:=0;
  Result.den:=1;
  if AValue.Known then
  begin
    Result.num:=AValue.Numerator;
    Result.den:=AValue.Denominator;
  end;
end;

function TMuxSession.NewTrack(const AFormat: IMediaTrackFormat; const AEncoder: IMediaEncoder; const ASettings: TMediaTrackSettings;
  AProgram: Integer): IMediaTrack;
const
  HVC1_TAG = Ord('h') OR (Ord('v') SHL 8) OR (Ord('c') SHL 16) OR (Ord('1') SHL 24);
  FLAGS: Array[TMediaTrackFlag] of Integer = (AV_DISPOSITION_DEFAULT, AV_DISPOSITION_FORCED, AV_DISPOSITION_ORIGINAL, AV_DISPOSITION_DUB,
    AV_DISPOSITION_COMMENT, AV_DISPOSITION_HEARING_IMPAIRED, AV_DISPOSITION_VISUAL_IMPAIRED, AV_DISPOSITION_CLEAN_EFFECTS);
var
  Format: IMediaTrackFormat;
  Parameters: PAVCodecParameters;
  Stream: PAVStream;
  Track: TMuxTrackState;
  Flag: TMediaTrackFlag;
  Index, I: Integer;
begin
  RequireState(STATE_CONFIGURING, 'Add track');
  Format:=AFormat;
  if Assigned(AEncoder) then
    Format:=AEncoder.Format;
  if NOT Assigned(Format) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Add track', 'An encoder or track format is required');
  if (ASettings.PID <> 0) AND ((FMuxer <> 'mpegts') OR (ASettings.PID < 16) OR (ASettings.PID > $1FFA)) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Add track', 'A PID requires MPEG-TS and a value from 16 to 8186');
  if (ASettings.Language <> '') AND (Length(ASettings.Language) <> 3) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Add track', 'Language must be a three-letter ISO 639-2 code');
  for I:=0 to Length(FTracks) - 1 do
    if FTracks[I].InProgram <> (AProgram <> NO_PROGRAM) then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Add track', 'Either every track or no track must belong to a program');
  if Assigned(AEncoder) AND Assigned(AEncoder.Sink) then
    raise EFFmpegMediaError.Create(mecInvalidState, 'Add track', 'The encoder already has a sink');

  Track:=Default(TMuxTrackState);
  Parameters:=CopyParameters(Format);
  try
    // FFmpeg repeats the headers of H.264 and HEVC itself.
    if (FMuxer = 'mpegts') AND (Parameters.codec_id = AV_CODEC_ID_MPEG4) AND (Parameters.extradata_size > 0) then
    begin
      SetLength(Track.Headers, Parameters.extradata_size);
      Move(Parameters.extradata^, Track.Headers[0], Length(Track.Headers));
    end;
    if avformat_query_codec(FOutput.FormatContext.oformat, Parameters.codec_id, 0) = 0 then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Add track', 'The ' + FMuxer + ' container does not support ' + Format.CodecName);
    if FOutput.RequiresGlobalHeader AND (Parameters.extradata_size = 0) AND (Parameters.codec_id IN [AV_CODEC_ID_H264, AV_CODEC_ID_HEVC]) then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Add track', 'This container needs codec headers in the track format; create the encoder with mchTrackFormat');
    // Apple players require this tag. Only our own encoders guarantee that the
    // headers are complete in the track format, as it demands.
    if Assigned(AEncoder) AND (Parameters.codec_id = AV_CODEC_ID_HEVC) AND (Parameters.codec_tag.tag = 0) AND IsMovieMuxer(FMuxer) then
      Parameters.codec_tag.tag:=HVC1_TAG;
    CheckNative(FOutput.AddTrack(Parameters, NativeRate(Format.TimeBase), NativeRate(Format.FrameRate), Index), mecUnsupported, 'Add track');
  finally
    avcodec_parameters_free(@Parameters);
  end;

  try
    Stream:=PPtrIdx(FOutput.FormatContext.streams, Index);
    Stream.id:=ASettings.PID;
    SetMetadata(Stream.metadata, ASettings.Metadata);
    SetText(Stream.metadata, 'language', LowerCase(ASettings.Language));
    SetText(Stream.metadata, 'title', ASettings.Title);
    for Flag:=Low(TMediaTrackFlag) to High(TMediaTrackFlag) do
      if Flag IN ASettings.Flags then
        Stream.disposition:=Stream.disposition OR FLAGS[Flag];
    if AProgram <> NO_PROGRAM then
      CheckNative(av_program_add_stream_index2(FOutput.FormatContext, AProgram, Index), mecEncode, 'Add track to program');
    Track.Format:=Format;
    Track.TimeBase:=NativeRate(Format.TimeBase);
    Track.LastDecode:=AV_NOPTS_VALUE;
    Track.FromEncoder:=Assigned(AEncoder);
    Track.InProgram:=AProgram <> NO_PROGRAM;
    if ASettings.TimeOffset.Valid then
      Track.Offset:=ASettings.TimeOffset.ToTicks(Format.TimeBase);
    SetLength(FTracks, Index + 1);
    FTracks[Index]:=Track;
    Result:=TMuxTrack.Create(Self, Index);
    if Assigned(AEncoder) then
      AEncoder.Sink:=Result;
  except
    // The native track already exists and cannot be removed again.
    Fail;
    raise;
  end;
end;

function TMuxSession.MuxerOptions: TMediaOptions;
const
  SERVICES: Array[mstDigitalTV..mstHEVCHDTV] of String = ('digital_tv', 'digital_radio', 'teletext', 'advanced_codec_digital_radio',
    'mpeg2_digital_hdtv', 'advanced_codec_digital_sdtv', 'advanced_codec_digital_hdtv', 'hevc_digital_hdtv');
var
  Options: TMediaOptions;
  Broadcast: TMediaBroadcastSettings;
  Flags: String;

  procedure Add(const AKey, AValue: String);
  var
    I: Integer;
  begin
    // An explicit raw option wins over the typed setting.
    for I:=0 to Length(Options) - 1 do
      if Options[I].Key = AKey then
        Exit;
    SetLength(Options, Length(Options) + 1);
    Options[High(Options)]:=TMediaOption.Create(mosMuxer, AKey, AValue);
  end;

  procedure AddNumber(const AKey: String; AValue: Int64);
  begin
    if AValue <> 0 then
      Add(AKey, IntToStr(AValue));
  end;

  procedure AddFlag(const AName: String);
  begin
    Flags:=Flags + '+' + AName;
  end;

begin
  Options:=FSettings.Options;
  if FMuxer = 'mpegts' then
  begin
    Broadcast:=FSettings.Broadcast;
    AddNumber('mpegts_transport_stream_id', Broadcast.TransportStreamID);
    AddNumber('mpegts_original_network_id', Broadcast.NetworkID);
    if Broadcast.ServiceType <> mstDefault then
      Add('mpegts_service_type', SERVICES[Broadcast.ServiceType]);
    AddNumber('muxrate', Broadcast.MuxRate);
    AddNumber('pcr_period', Broadcast.PCRIntervalMilliseconds);
    // FFmpeg durations; the suffix keeps milliseconds exact.
    if Broadcast.PATIntervalMilliseconds <> 0 then
      Add('pat_period', IntToStr(Broadcast.PATIntervalMilliseconds) + 'ms');
    if Broadcast.SDTIntervalMilliseconds <> 0 then
      Add('sdt_period', IntToStr(Broadcast.SDTIntervalMilliseconds) + 'ms');
    if Broadcast.NITIntervalMilliseconds <> 0 then
      Add('nit_period', IntToStr(Broadcast.NITIntervalMilliseconds) + 'ms');
    AddNumber('mpegts_pmt_start_pid', Broadcast.FirstPMTPID);
    AddNumber('mpegts_start_pid', Broadcast.FirstTrackPID);
    AddNumber('tables_version', Broadcast.TablesVersion);
    Flags:='';
    if Broadcast.Standard = mbsDVB then
      AddFlag('system_b');
    if Broadcast.NetworkTable then
      AddFlag('nit');
    if Broadcast.TablesAtPictures then
      AddFlag('pat_pmt_at_frames');
    if Flags <> '' then
      Add('mpegts_flags', Flags);
  end;
  Result:=Options;
end;

procedure TMuxSession.Start;
var
  Options: PAVDictionary;
begin
  RequireState(STATE_CONFIGURING OR STATE_WRITING, 'Start multiplexer');
  if FState = mwsWriting then
    Exit;
  if Length(FTracks) = 0 then
    raise EFFmpegMediaError.Create(mecInvalidState, 'Start multiplexer', 'Add at least one track');
  FOperation.RestartTimeout;
  Options:=nil;
  try
    try
      FOperation.Check('Start multiplexer');
      MakeOptions(MuxerOptions, Options);
      SetMovieClock(FMuxer, FOutput.FormatContext, Options);
      CheckNative(FOutput.WriteHeader(Options, FOperation.Interrupt), mecInputOutput, 'Write header');
      RequireConsumed(Options, 'Write header');
      FState:=mwsWriting;
    except
      Fail;
      raise;
    end;
  finally
    av_dict_free(@Options);
  end;
end;

procedure TMuxSession.AddHeaders(var APacket: PAVPacket; const AHeaders: TBytes);
var
  Extended: PAVPacket;
begin
  if (Length(AHeaders) = 0) OR ((APacket.flags AND AV_PKT_FLAG_KEY) = 0) OR
    ((APacket.size >= Length(AHeaders)) AND CompareMem(APacket.data, @AHeaders[0], Length(AHeaders))) then
    Exit;
  Extended:=av_packet_alloc;
  if NOT Assigned(Extended) then
    raise EFFmpegMediaError.Create(mecEncode, 'Submit packet', 'Cannot allocate packet');
  try
    CheckNative(av_new_packet(Extended, Length(AHeaders) + APacket.size), mecEncode, 'Submit packet');
    CheckNative(av_packet_copy_props(Extended, APacket), mecEncode, 'Submit packet');
    Move(AHeaders[0], Extended.data^, Length(AHeaders));
    Move(APacket.data^, PByte(NativeUInt(Extended.data) + NativeUInt(Length(AHeaders)))^, APacket.size);
  except
    av_packet_free(@Extended);
    raise;
  end;
  av_packet_free(@APacket);
  APacket:=Extended;
end;

procedure TMuxSession.Submit(AIndex: Integer; const APacket: IMediaPacket);
var
  Packet: PAVPacket;
begin
  RequireState(STATE_CONFIGURING OR STATE_WRITING, 'Submit packet');
  if NOT Assigned(APacket) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Submit packet', 'A packet is required');
  if (APacket.Format <> FTracks[AIndex].Format) AND ((APacket.Format.Kind <> FTracks[AIndex].Format.Kind) OR
    (APacket.Format.CodecName <> FTracks[AIndex].Format.CodecName)) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Submit packet', 'Packet codec ' + APacket.Format.CodecName + ' does not match the track');
  Packet:=ReferencePacket(APacket);
  try
    if APacket.Format <> FTracks[AIndex].Format then
      av_packet_rescale_ts(Packet, NativeRate(APacket.Format.TimeBase), FTracks[AIndex].TimeBase);
    // Without reordering both times are equal; otherwise only the source knows.
    if (Packet.dts = AV_NOPTS_VALUE) AND (FTracks[AIndex].Format.Kind <> mkVideo) then
      Packet.dts:=Packet.pts;
    if (Packet.size > 0) AND ((Packet.pts = AV_NOPTS_VALUE) OR (Packet.dts = AV_NOPTS_VALUE)) then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Submit packet', 'Presentation time is required, and for video also the decode time');
    if Packet.pts <> AV_NOPTS_VALUE then
      Inc(Packet.pts, FTracks[AIndex].Offset);
    if Packet.dts <> AV_NOPTS_VALUE then
    begin
      Inc(Packet.dts, FTracks[AIndex].Offset);
      if (Packet.pts < Packet.dts) OR ((FTracks[AIndex].LastDecode <> AV_NOPTS_VALUE) AND (Packet.dts < FTracks[AIndex].LastDecode)) then
        raise EFFmpegMediaError.Create(mecInvalidSettings, 'Submit packet', 'Packets must arrive in decode order and be shown no earlier than decoded');
    end;
    AddHeaders(Packet, FTracks[AIndex].Headers);
    Start;
    FOperation.RestartTimeout;
    try
      CheckNative(FOutput.WritePacket(Packet, AIndex), mecInputOutput, 'Write packet');
    except
      Fail;
      raise;
    end;
    if Packet.dts <> AV_NOPTS_VALUE then
      FTracks[AIndex].LastDecode:=Packet.dts;
    Inc(FTracks[AIndex].Packets);
  finally
    av_packet_free(@Packet);
  end;
end;

procedure TMuxSession.Finish;
var
  I: Integer;
begin
  if FState = mwsFinished then
    Exit;
  RequireState(STATE_CONFIGURING OR STATE_WRITING, 'Finish multiplexer');
  for I:=0 to Length(FTracks) - 1 do
    if FTracks[I].FromEncoder AND NOT FTracks[I].Ended then
      raise EFFmpegMediaError.Create(mecInvalidState, 'Finish multiplexer', 'Finish the encoder of track ' + IntToStr(I) + ' first; it still holds pictures or sound');
  if FState = mwsConfiguring then
    raise EFFmpegMediaError.Create(mecInvalidState, 'Finish multiplexer', 'At least one packet is required');
  FOperation.RestartTimeout;
  try
    CheckNative(FOutput.Finish, mecInputOutput, 'Finalize output');
    if Assigned(FFile) then
      FFile.Publish;
    FState:=mwsFinished;
    Cleanup;
  except
    Fail;
    raise;
  end;
end;

procedure TMuxSession.Abort;
begin
  if FState IN [mwsFinished, mwsAborted, mwsFailed] then
    Exit;
  FState:=mwsAborted;
  Cleanup;
end;

function OpenMultiplexer(ATarget: TMediaOutputTarget; const AName: String; const AStream: IMediaOutputStream;
  const ASettings: TMediaMultiplexerSettings; const AToken: IMediaCancellationToken): IMediaMultiplexer;
var
  Session: TMuxSession;
begin
  Session:=TMuxSession.Create(ASettings, AToken);
  Result:=Session;
  Session.Open(ATarget, AName, AStream);
end;

end.
