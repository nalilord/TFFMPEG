unit TFFmpeg.Media.Encoder;

interface

uses
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Transform,
  TFFmpeg.Media.Writer,
  TFFmpeg.Media.Packets;

type
  // Containers such as MP4 and Matroska need the codec headers in the track
  // format. Raw streams need them repeated in front of the pictures instead.
  TMediaCodecHeaders = (mchTrackFormat, mchInPackets);

  // One encoder without a file. Thread-confined. Packets go to Sink when one is
  // assigned; otherwise they wait for Receive. Encoders hold pictures back, so
  // output starts late and Finish delivers the rest.
  IMediaEncoder = interface
    ['{3A7D5E90-1C4B-4F28-9E60-7B5D2C8F1A77}']
    function GetFormat: IMediaTrackFormat;
    function GetEncoderName: String;
    function GetSink: IMediaPacketSink;
    procedure SetSink(const AValue: IMediaPacketSink);
    // Generated timing counts frames; preserved timing uses the frame's own times.
    procedure SubmitVideo(const AFrame: IMediaVideoFrame);
    // Preserved timing only.
    procedure SubmitVideoAt(const AFrame: IMediaVideoFrame; const ATimestamp, ADuration: TMediaTime);
    // Converts sample rate, format and channel count when needed.
    procedure SubmitAudio(const ABuffer: IMediaAudioBuffer);
    // False when no packet is ready.
    function Receive(out APacket: IMediaPacket): Boolean;
    procedure Finish;
    // Receive that also tells whether more input can bring more packets. A packet
    // that brings new codec headers has a new Format, as do those after it.
    function ReceiveStep(out APacket: IMediaPacket): TMediaStepStatus;
    property Format: IMediaTrackFormat read GetFormat;
    property EncoderName: String read GetEncoderName;
    property Sink: IMediaPacketSink read GetSink write SetSink;
  end;

  IMediaVideoEncoder = interface(IMediaEncoder)
    ['{0B6E4D27-95A1-4C38-BF70-E2D8135A9C64}']
    // The next submitted picture becomes a keyframe at which decoding can begin.
    procedure RequestKeyframe;
    // From the next picture on; limits given as maxrate and bufsize change in
    // proportion. False when the encoder must be opened anew for it: only libx264
    // with both limits, NVENC and Quick Sync can do this, and only in bitrate mode.
    function ChangeBitRate(ABitRate: Int64): Boolean;
    // Preserved or fixed timing; exact times in units of Format.TimeBase, which
    // preserved timing takes from TMediaVideoEncoding.TimeBase.
    procedure SubmitVideoTicks(const AFrame: IMediaVideoFrame; APresentationTicks, ADurationTicks: Int64);
  end;

  IMediaPictureEncoder = interface(IMediaVideoEncoder)
    ['{E8D47E19-EA30-4F86-88E5-4A77B5EC62AD}']
    function GetInputFormat: TMediaPixelFormat;
    function GetReorderDelay: Integer;
    // Fill one picture in encoder storage. Called once, synchronously. Do not
    // retain plane addresses or call the encoder again from the callback.
    // Use increasing signed ticks of Format.TimeBase. Zero duration is unknown.
    procedure SubmitPicture(AFill: TMediaFillPicture; AUserData: Pointer; APresentationTicks, ADurationTicks: Int64);
    // New rates in bits/s and buffer in bits. False if a reopen is needed.
    function ChangeRateLimits(ABitRate, AMaxBitRate: Int64; ABufferBits: Integer): Boolean;
    property InputFormat: TMediaPixelFormat read GetInputFormat;
    // Number of pictures the codec may reorder. Lookahead is separate.
    property ReorderDelay: Integer read GetReorderDelay;
  end;

  IMediaAudioEncoder = interface(IMediaEncoder)
    ['{3669B91B-5944-41BC-8AA3-3D8AE72CBA20}']
    function GetInputFormat: TMediaAudioFormat;
    function GetFrameSamples: Integer;
    function GetInitialPadding: Integer;
    // Exact sample ticks, including negative positions. Supply InputFormat
    // planes at the encoder rate. Reads only during this call, directly into
    // codec frames. A gap sends a partial frame before the new run. Finish
    // sends the last short frame. Do not mix with SubmitAudio.
    procedure SubmitAudioTicks(const APlanes: TMediaSoundPlanes; APresentationTicks: Int64);
    property InputFormat: TMediaAudioFormat read GetInputFormat;
    // Zero for an encoder with no fixed frame size.
    property FrameSamples: Integer read GetFrameSamples;
    property InitialPadding: Integer read GetInitialPadding;
  end;

  TMediaEncoder = class sealed
  public
    class function CreateVideo(ACodec: TMediaVideoCodec; AWidth, AHeight: Integer; const AFrameRate: TMediaRate): IMediaVideoEncoder; overload; static;
    class function CreateVideo(const ASettings: TMediaVideoEncoding; ATiming: TMediaWriterTiming = mwtGenerate;
      AHeaders: TMediaCodecHeaders = mchTrackFormat; const AToken: IMediaCancellationToken = nil): IMediaVideoEncoder; overload; static;
    // A standalone stream may combine explicit signed ticks with B-frames.
    // ALogLevelOffset changes the level of messages from this encoder only.
    class function CreateVideoFrames(const ASettings: TMediaVideoEncoding; AHeaders: TMediaCodecHeaders = mchTrackFormat;
      ALogLevelOffset: Integer = 0; const AToken: IMediaCancellationToken = nil): IMediaPictureEncoder; static;
    class function CreateAudio(ACodec: TMediaAudioCodec; ASampleRate: Integer = 48000; AChannels: Integer = 2;
      ABitRate: Int64 = 0): IMediaEncoder; overload; static;
    class function CreateAudio(const ASettings: TMediaAudioEncoding; ATiming: TMediaWriterTiming = mwtGenerate;
      AHeaders: TMediaCodecHeaders = mchTrackFormat; const AToken: IMediaCancellationToken = nil): IMediaEncoder; overload; static;
    class function CreateAudioFrames(const ASettings: TMediaAudioEncoding; AHeaders: TMediaCodecHeaders = mchTrackFormat;
      const AToken: IMediaCancellationToken = nil): IMediaAudioEncoder; static;
  end;

implementation

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  libavcodec,
  libavcodec_codec_par,
  libavcodec_packet,
  FFTypes,
  TFFmpeg.Utils,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Internal.Encoder,
  TFFmpeg.Media.Internal.Native,
  TFFmpeg.Media.Internal.Packets;

const
  // Unread packets are a caller mistake; stop before they exhaust memory.
  MAX_QUEUED_BYTES = 256 * 1024 * 1024;

type
  TMediaEncoderSession = class(TInterfacedObject, IMediaEncoder, IMediaVideoEncoder)
  private
    FOperation: TMediaOperation;
    FCore: TMediaEncoderCore;
    FFormat: IMediaTrackFormat;
    FSink: IMediaPacketSink;
    FFirstPacket: IMediaPacket;
    FQueue: Array of IMediaPacket;
    FQueueStart: Integer;
    FQueuedBytes: Int64;
    FFinished: Boolean;
    procedure AcceptPacket(APacket: PAVPacket);
    procedure DescribeFormat;
    procedure RequireActive(const AOperation: String);
  public
    constructor Create(const AToken: IMediaCancellationToken);
    destructor Destroy; override;
    function GetFormat: IMediaTrackFormat;
    function GetEncoderName: String;
    function GetSink: IMediaPacketSink;
    procedure SetSink(const AValue: IMediaPacketSink);
    procedure SubmitVideo(const AFrame: IMediaVideoFrame);
    procedure SubmitVideoAt(const AFrame: IMediaVideoFrame; const ATimestamp, ADuration: TMediaTime);
    procedure SubmitAudio(const ABuffer: IMediaAudioBuffer);
    function Receive(out APacket: IMediaPacket): Boolean;
    function ReceiveStep(out APacket: IMediaPacket): TMediaStepStatus;
    procedure Finish;
    procedure RequestKeyframe;
    function ChangeBitRate(ABitRate: Int64): Boolean;
    procedure SubmitVideoTicks(const AFrame: IMediaVideoFrame; APresentationTicks, ADurationTicks: Int64);
  end;

  TMediaPictureEncoderSession = class(TMediaEncoderSession, IMediaPictureEncoder)
  public
    function GetInputFormat: TMediaPixelFormat;
    function GetReorderDelay: Integer;
    procedure SubmitPicture(AFill: TMediaFillPicture; AUserData: Pointer; APresentationTicks, ADurationTicks: Int64);
    function ChangeRateLimits(ABitRate, AMaxBitRate: Int64; ABufferBits: Integer): Boolean;
  end;

  TMediaAudioEncoderSession = class(TMediaEncoderSession, IMediaAudioEncoder)
  public
    function GetInputFormat: TMediaAudioFormat;
    function GetFrameSamples: Integer;
    function GetInitialPadding: Integer;
    procedure SubmitAudioTicks(const APlanes: TMediaSoundPlanes; APresentationTicks: Int64);
  end;

constructor TMediaEncoderSession.Create(const AToken: IMediaCancellationToken);
begin
  inherited Create;
  FOperation:=TMediaOperation.Create(AToken, 0);
end;

destructor TMediaEncoderSession.Destroy;
begin
  FCore.Free;
  FOperation.Free;
  inherited Destroy;
end;

procedure TMediaEncoderSession.DescribeFormat;
var
  Parameters: PAVCodecParameters;
  Code: Integer;
begin
  Parameters:=avcodec_parameters_alloc;
  try
    if NOT Assigned(Parameters) then
      raise EFFmpegMediaError.Create(mecEncode, 'Describe encoder', 'Cannot allocate codec parameters');
    Code:=avcodec_parameters_from_context(Parameters, FCore.Context);
    if Code < 0 then
      raise EFFmpegMediaError.Create(mecEncode, 'Describe encoder', FFmpegErrorText(Code), Code);
    FFormat:=WrapTrackFormat(Parameters, FCore.Context.time_base, FCore.Context.framerate);
  finally
    avcodec_parameters_free(@Parameters);
  end;
end;

procedure TMediaEncoderSession.RequireActive(const AOperation: String);
begin
  if FFinished OR FCore.Failed then
    raise EFFmpegMediaError.Create(mecInvalidState, AOperation, 'Encoder has finished or failed');
end;

procedure TMediaEncoderSession.AcceptPacket(APacket: PAVPacket);
var
  Packet: IMediaPacket;
  Headers: Pointer;
  Size: Size_t;
begin
  Size:=0;
  Headers:=av_packet_get_side_data(APacket, AV_PKT_DATA_NEW_EXTRADATA, @Size);
  if Assigned(Headers) AND (Size > 0) AND (Size <= 1024 * 1024) then
    FFormat:=ReplaceHeaders(FFormat, Headers, Size);
  Packet:=WrapPacket(APacket, FFormat, -1);
  if Assigned(FSink) then
  begin
    FSink.SubmitPacket(Packet);
    Exit;
  end;
  if FQueuedBytes + Packet.Size > MAX_QUEUED_BYTES then
    raise EFFmpegMediaError.Create(mecInvalidState, 'Queue packet', 'Unread packets exceed 256 MiB; call Receive after each submission');
  Inc(FQueuedBytes, Packet.Size);
  // A pull after every input normally needs just this slot.
  if NOT Assigned(FFirstPacket) AND (Length(FQueue) = 0) then
  begin
    FFirstPacket:=Packet;
    Exit;
  end;
  SetLength(FQueue, Length(FQueue) + 1);
  FQueue[High(FQueue)]:=Packet;
end;

function TMediaEncoderSession.GetFormat: IMediaTrackFormat;
begin
  Result:=FFormat;
end;

function TMediaEncoderSession.GetEncoderName: String;
begin
  Result:=FCore.EncoderName;
end;

function TMediaEncoderSession.GetSink: IMediaPacketSink;
begin
  Result:=FSink;
end;

procedure TMediaEncoderSession.SetSink(const AValue: IMediaPacketSink);
begin
  // Changing the target midway would tear one track apart.
  if FCore.HasInput then
    raise EFFmpegMediaError.Create(mecInvalidState, 'Assign packet sink', 'Assign the sink before the first submission');
  FSink:=AValue;
end;

procedure TMediaEncoderSession.SubmitVideo(const AFrame: IMediaVideoFrame);
begin
  RequireActive('Submit video');
  FCore.SubmitNextVideo(AFrame);
end;

procedure TMediaEncoderSession.SubmitVideoAt(const AFrame: IMediaVideoFrame; const ATimestamp, ADuration: TMediaTime);
begin
  RequireActive('Submit timed video');
  FCore.SubmitVideoAt(AFrame, ATimestamp, ADuration);
end;

procedure TMediaEncoderSession.SubmitAudio(const ABuffer: IMediaAudioBuffer);
begin
  RequireActive('Submit audio');
  FCore.SubmitAudio(ABuffer);
end;

function TMediaPictureEncoderSession.GetInputFormat: TMediaPixelFormat;
begin
  Result:=FCore.PictureFormat;
end;

function TMediaPictureEncoderSession.GetReorderDelay: Integer;
begin
  Result:=FCore.Context.has_b_frames;
end;

procedure TMediaPictureEncoderSession.SubmitPicture(AFill: TMediaFillPicture; AUserData: Pointer; APresentationTicks, ADurationTicks: Int64);
begin
  RequireActive('Submit picture');
  FCore.SubmitPicture(AFill, AUserData, APresentationTicks, ADurationTicks);
end;

function TMediaPictureEncoderSession.ChangeRateLimits(ABitRate, AMaxBitRate: Int64; ABufferBits: Integer): Boolean;
begin
  RequireActive('Change rate limits');
  Result:=FCore.ChangeRateLimits(ABitRate, AMaxBitRate, ABufferBits);
end;

function TMediaAudioEncoderSession.GetInputFormat: TMediaAudioFormat;
begin
  Result:=FCore.DirectInput;
end;

function TMediaAudioEncoderSession.GetFrameSamples: Integer;
begin
  Result:=FCore.Context.frame_size;
end;

function TMediaAudioEncoderSession.GetInitialPadding: Integer;
begin
  Result:=FCore.Context.initial_padding;
end;

procedure TMediaAudioEncoderSession.SubmitAudioTicks(const APlanes: TMediaSoundPlanes; APresentationTicks: Int64);
begin
  RequireActive('Submit audio');
  FCore.SubmitAudioTicks(APlanes, APresentationTicks);
end;

function TMediaEncoderSession.Receive(out APacket: IMediaPacket): Boolean;
begin
  APacket:=nil;
  if Assigned(FFirstPacket) then
  begin
    APacket:=FFirstPacket;
    FFirstPacket:=nil;
    Dec(FQueuedBytes, APacket.Size);
    Exit(True);
  end;
  Result:=FQueueStart < Length(FQueue);
  if NOT Result then
    Exit;
  APacket:=FQueue[FQueueStart];
  FQueue[FQueueStart]:=nil;
  Inc(FQueueStart);
  Dec(FQueuedBytes, APacket.Size);
  if FQueueStart = Length(FQueue) then
  begin
    FQueue:=nil;
    FQueueStart:=0;
  end;
end;

function TMediaEncoderSession.ReceiveStep(out APacket: IMediaPacket): TMediaStepStatus;
begin
  if Assigned(FSink) then
    raise EFFmpegMediaError.Create(mecInvalidState, 'Receive packet', 'The packets go to the assigned sink');
  if Receive(APacket) then
    Exit(mssOutput);
  if FFinished then
    Exit(mssEnd);
  RequireActive('Receive packet');
  Result:=mssNeedsInput;
end;

procedure TMediaEncoderSession.RequestKeyframe;
begin
  RequireActive('Request keyframe');
  FCore.RequestKeyframe;
end;

function TMediaEncoderSession.ChangeBitRate(ABitRate: Int64): Boolean;
begin
  RequireActive('Change bit rate');
  Result:=FCore.ChangeBitRate(ABitRate);
end;

procedure TMediaEncoderSession.SubmitVideoTicks(const AFrame: IMediaVideoFrame; APresentationTicks, ADurationTicks: Int64);
begin
  RequireActive('Submit timed video');
  FCore.SubmitVideoTicks(AFrame, APresentationTicks, ADurationTicks);
end;

procedure TMediaEncoderSession.Finish;
begin
  if FFinished then
    Exit;
  RequireActive('Finish encoder');
  if NOT FCore.HasInput then
    raise EFFmpegMediaError.Create(mecInvalidState, 'Finish encoder', 'At least one submitted sample is required');
  FCore.RequireCompletePlan;
  FCore.Finish;
  FFinished:=True;
  if Assigned(FSink) then
    FSink.EndPackets;
end;

procedure RequireSettings(const AVideo: TMediaVideoEncoding; const AAudio: TMediaAudioEncoding; ATiming: TMediaWriterTiming);
var
  Settings: TMediaWriterSettings;
begin
  // The writer owns the rules for encoder settings; the muxer name is unused.
  Settings:=Default(TMediaWriterSettings);
  Settings.MuxerName:='none';
  Settings.Video:=AVideo;
  Settings.Audio:=AAudio;
  Settings.Timing:=ATiming;
  Settings.Validate;
end;

class function TMediaEncoder.CreateVideo(ACodec: TMediaVideoCodec; AWidth, AHeight: Integer; const AFrameRate: TMediaRate): IMediaVideoEncoder;
begin
  Result:=CreateVideo(TMediaVideoEncoding.Create(ACodec, AWidth, AHeight, AFrameRate));
end;

class function TMediaEncoder.CreateVideo(const ASettings: TMediaVideoEncoding; ATiming: TMediaWriterTiming;
  AHeaders: TMediaCodecHeaders; const AToken: IMediaCancellationToken): IMediaVideoEncoder;
var
  Session: TMediaEncoderSession;
begin
  RequireSettings(ASettings, Default(TMediaAudioEncoding), ATiming);
  Session:=TMediaEncoderSession.Create(AToken);
  Result:=Session;
  Session.FCore:=TMediaEncoderCore.CreateVideo(ASettings, ATiming, AHeaders = mchTrackFormat, Session.FOperation, Session.AcceptPacket);
  Session.DescribeFormat;
end;

class function TMediaEncoder.CreateVideoFrames(const ASettings: TMediaVideoEncoding; AHeaders: TMediaCodecHeaders;
  ALogLevelOffset: Integer; const AToken: IMediaCancellationToken): IMediaPictureEncoder;
var
  Session: TMediaPictureEncoderSession;
begin
  ASettings.ValidatePictureInput;
  Session:=TMediaPictureEncoderSession.Create(AToken);
  Result:=Session;
  Session.FCore:=TMediaEncoderCore.CreateVideo(ASettings, mwtPreserve, AHeaders = mchTrackFormat, Session.FOperation, Session.AcceptPacket,
    True, ALogLevelOffset);
  Session.DescribeFormat;
end;

class function TMediaEncoder.CreateAudio(ACodec: TMediaAudioCodec; ASampleRate, AChannels: Integer; ABitRate: Int64): IMediaEncoder;
begin
  Result:=CreateAudio(TMediaAudioEncoding.Create(ACodec, ASampleRate, AChannels, ABitRate));
end;

class function TMediaEncoder.CreateAudio(const ASettings: TMediaAudioEncoding; ATiming: TMediaWriterTiming;
  AHeaders: TMediaCodecHeaders; const AToken: IMediaCancellationToken): IMediaEncoder;
var
  Session: TMediaEncoderSession;
begin
  RequireSettings(Default(TMediaVideoEncoding), ASettings, ATiming);
  Session:=TMediaEncoderSession.Create(AToken);
  Result:=Session;
  Session.FCore:=TMediaEncoderCore.CreateAudio(ASettings, ATiming, AHeaders = mchTrackFormat, Session.FOperation, Session.AcceptPacket);
  Session.DescribeFormat;
end;

class function TMediaEncoder.CreateAudioFrames(const ASettings: TMediaAudioEncoding; AHeaders: TMediaCodecHeaders;
  const AToken: IMediaCancellationToken): IMediaAudioEncoder;
var
  Session: TMediaAudioEncoderSession;
begin
  RequireSettings(Default(TMediaVideoEncoding), ASettings, mwtPreserve);
  Session:=TMediaAudioEncoderSession.Create(AToken);
  Result:=Session;
  Session.FCore:=TMediaEncoderCore.CreateAudio(ASettings, mwtPreserve, AHeaders = mchTrackFormat, Session.FOperation, Session.AcceptPacket);
  Session.DescribeFormat;
end;

end.
