unit TFFmpeg.Media.Internal.Decoder;

interface

uses
  TFFmpeg.Media.Decoder,
  TFFmpeg.Media.Packets;

function OpenVideoDecoder(const AFormat: IMediaTrackFormat; const ASettings: TMediaDecoderSettings): IMediaVideoDecoder;
function OpenAudioDecoder(const AFormat: IMediaTrackFormat; const ASettings: TMediaDecoderSettings): IMediaAudioDecoder;

implementation

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  libavcodec,
  libavcodec_codec,
  libavcodec_codec_par,
  libavcodec_codec_defs,
  libavcodec_packet,
  libavutil,
  libavutil_channel_layout,
  libavutil_dict,
  libavutil_error,
  libavutil_frame,
  libavutil_pixfmt,
  TFFmpeg.Utils,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Internal.FloatGuard,
  TFFmpeg.Media.Internal.Frames,
  TFFmpeg.Media.Internal.Packets,
  TFFmpeg.Media.Internal.Pixels,
  TFFmpeg.Media.Internal.Samples;

type
  TDecoderSession = class(TInterfacedObject, IMediaDecoder)
  private
    FKind: TMediaKind;
    FSettings: TMediaDecoderSettings;
    FContext: PAVCodecContext;
    // What the decoder was opened with, and the equal format seen last.
    FFormat: IMediaTrackFormat;
    FSeen: IMediaTrackFormat;
    // Waits until the old decoder has delivered everything.
    FNext: IMediaTrackFormat;
    FFinished: Boolean;
    FStreamIndex: Integer;
    procedure Open(const AFormat: IMediaTrackFormat);
    procedure SendEnd;
    // Returns a frame, which the caller frees, only with mssOutput.
    function ReceiveFrame(out AFrame: PAVFrame): TMediaStepStatus;
    function FrameTicks(AFrame: PAVFrame): TMediaOptionalInt64;
  public
    constructor Create(AKind: TMediaKind; const AFormat: IMediaTrackFormat; const ASettings: TMediaDecoderSettings);
    destructor Destroy; override;
    function GetFormat: IMediaTrackFormat;
    function GetDecoderName: String;
    function Submit(const APacket: IMediaPacket): Boolean;
    procedure Finish;
    procedure Reset;
  end;

  TVideoDecoderSession = class(TDecoderSession, IMediaVideoDecoder)
  private
    FWidth: Integer;
    FHeight: Integer;
    FPixelFormat: Integer;
    FColor: TMediaNativeColor;
    function Deliver(var AFrame: PAVFrame): IMediaPicture;
  public
    function Receive(out APicture: IMediaPicture): TMediaStepStatus;
  end;

  TAudioDecoderSession = class(TDecoderSession, IMediaAudioDecoder)
  private
    FSampleRate: Integer;
    FSampleFormat: Integer;
    FNativeLayout: TAVChannelLayout;
    FLayout: TMediaChannelLayout;
  public
    destructor Destroy; override;
    function Receive(out ASound: IMediaSound): TMediaStepStatus;
  end;

function OpenVideoDecoder(const AFormat: IMediaTrackFormat; const ASettings: TMediaDecoderSettings): IMediaVideoDecoder;
begin
  Result:=TVideoDecoderSession.Create(mkVideo, AFormat, ASettings);
end;

function OpenAudioDecoder(const AFormat: IMediaTrackFormat; const ASettings: TMediaDecoderSettings): IMediaAudioDecoder;
begin
  if (ASettings.SkipFrames <> mskNothing) OR (ASettings.SkipLoopFilter <> mskNothing) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Open decoder', 'Only pictures can be skipped');
  Result:=TAudioDecoderSession.Create(mkAudio, AFormat, ASettings);
end;

procedure Fail(ACode: Integer; const AOperation: String);
begin
  raise EFFmpegMediaError.Create(mecDecode, AOperation, FFmpegErrorText(ACode), ACode);
end;

function NativeSkip(ASkip: TMediaSkip): TAVDiscard;
begin
  case ASkip of
    mskNonReference: Result:=AVDISCARD_NONREF;
    mskBidirectional: Result:=AVDISCARD_BIDIR;
    mskNonKeyframes: Result:=AVDISCARD_NONKEY;
    else Result:=AVDISCARD_DEFAULT;
  end;
end;

// Whether packets of both formats can go through the same decoder.
function SameFormat(const ALeft, ARight: IMediaTrackFormat): Boolean;
var
  Left, Right: TBytes;
begin
  Result:=(ALeft.CodecName = ARight.CodecName) AND (ALeft.Width = ARight.Width) AND (ALeft.Height = ARight.Height) AND
    (ALeft.SampleRate = ARight.SampleRate) AND (ALeft.Channels = ARight.Channels) AND (ALeft.TimeBase.Compare(ARight.TimeBase) = 0);
  if NOT Result then
    Exit;
  Left:=ALeft.CopyExtraData;
  Right:=ARight.CopyExtraData;
  Result:=(Length(Left) = Length(Right)) AND ((Length(Left) = 0) OR CompareMem(@Left[0], @Right[0], Length(Left)));
end;

constructor TDecoderSession.Create(AKind: TMediaKind; const AFormat: IMediaTrackFormat; const ASettings: TMediaDecoderSettings);
begin
  inherited Create;
  ASettings.Validate;
  FKind:=AKind;
  FSettings:=ASettings;
  FStreamIndex:=-1;
  if NOT Assigned(AFormat) OR (AFormat.Kind <> FKind) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Open decoder', 'The format of a track of the decoder''s kind is required');
  Open(AFormat);
end;

destructor TDecoderSession.Destroy;
begin
  avcodec_free_context(@FContext);
  inherited Destroy;
end;

procedure TDecoderSession.Open(const AFormat: IMediaTrackFormat);
var
  Codec: PAVCodec;
  Context: PAVCodecContext;
  Parameters: PAVCodecParameters;
  Options: PAVDictionary;
  Entry: PAVDictionaryEntry;
  Raw: TMediaOptions;
  Guard: TMediaFloatGuard;
  Code, I: Integer;
begin
  Options:=nil;
  Context:=nil;
  Parameters:=CopyParameters(AFormat);
  try
    if FSettings.DecoderName <> '' then
      Codec:=avcodec_find_decoder_by_name(PAnsiChar(StringToUTF8String(FSettings.DecoderName)))
    else
      Codec:=avcodec_find_decoder(Parameters.codec_id);
    if NOT Assigned(Codec) OR (Codec.id <> Parameters.codec_id) then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Open decoder', 'This FFmpeg has no such decoder for ' + AFormat.CodecName);

    Context:=avcodec_alloc_context3(Codec);
    if NOT Assigned(Context) then
      Fail(AVERROR_ENOMEM, 'Open decoder');
    Code:=avcodec_parameters_to_context(Context, Parameters);
    if Code < 0 then
      Fail(Code, 'Open decoder');
    Context.pkt_timebase.num:=AFormat.TimeBase.Numerator;
    Context.pkt_timebase.den:=AFormat.TimeBase.Denominator;
    Context.max_pixels:=FSettings.MaxPixels;
    Context.max_samples:=MEDIA_MAX_BUFFER_BYTES DIV (MEDIA_MAX_CHANNELS * 8);
    Context.thread_count:=FSettings.Threads;
    Context.skip_frame:=NativeSkip(FSettings.SkipFrames);
    Context.skip_loop_filter:=NativeSkip(FSettings.SkipLoopFilter);
    Raw:=FSettings.Options;
    for I:=0 to Length(Raw) - 1 do
    begin
      Code:=av_dict_set(@Options, PAnsiChar(StringToUTF8String(Raw[I].Key)), PAnsiChar(StringToUTF8String(Raw[I].Value)), 0);
      if Code < 0 then
        Fail(Code, 'Set decoder option');
    end;
    Guard.Enter;
    try
      Code:=avcodec_open2(Context, Codec, @Options);
    finally
      Guard.Leave;
    end;
    if Code < 0 then
      Fail(Code, 'Open decoder');
    Entry:=av_dict_iterate(Options, nil);
    if Assigned(Entry) then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Open decoder', 'Unknown decoder option: ' + UTF8PtrToString(Entry.key));

    avcodec_free_context(@FContext);
    FContext:=Context;
    Context:=nil;
    FFormat:=AFormat;
    FSeen:=AFormat;
  finally
    av_dict_free(@Options);
    avcodec_free_context(@Context);
    avcodec_parameters_free(@Parameters);
  end;
end;

function TDecoderSession.GetFormat: IMediaTrackFormat;
begin
  Result:=FSeen;
end;

function TDecoderSession.GetDecoderName: String;
begin
  Result:=UTF8PtrToString(FContext.codec.name);
end;

procedure TDecoderSession.SendEnd;
var
  Guard: TMediaFloatGuard;
  Code: Integer;
begin
  Guard.Enter;
  try
    Code:=avcodec_send_packet(FContext, nil);
  finally
    Guard.Leave;
  end;
  if (Code < 0) AND (Code <> AVERROR_EOF) then
    Fail(Code, 'Finish decoder');
end;

function TDecoderSession.Submit(const APacket: IMediaPacket): Boolean;
var
  Packet: PAVPacket;
  Guard: TMediaFloatGuard;
  Code: Integer;
begin
  if NOT Assigned(APacket) OR NOT Assigned(APacket.Format) OR (APacket.Format.Kind <> FKind) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Submit packet', 'A packet of the decoder''s kind is required');
  if FFinished then
    raise EFFmpegMediaError.Create(mecInvalidState, 'Submit packet', 'The decoder is finished; Reset starts again');
  if Assigned(FNext) then
    Exit(False);
  // To FFmpeg an empty packet is the end of the input.
  if APacket.Size = 0 then
    Exit(True);
  if APacket.Format <> FSeen then
  begin
    if NOT SameFormat(APacket.Format, FFormat) then
    begin
      SendEnd;
      FNext:=APacket.Format;
      Exit(False);
    end;
    FSeen:=APacket.Format;
  end;

  Packet:=ReferencePacket(APacket);
  try
    Guard.Enter;
    try
      Code:=avcodec_send_packet(FContext, Packet);
    finally
      Guard.Leave;
    end;
  finally
    av_packet_free(@Packet);
  end;
  if Code = AVERROR_EAGAIN then
    Exit(False);
  FStreamIndex:=APacket.StreamIndex;
  if Code < 0 then
    Fail(Code, 'Submit packet');
  Result:=True;
end;

function TVideoDecoderSession.Deliver(var AFrame: PAVFrame): IMediaPicture;
var
  Changed, FullRange: Boolean;
begin
  // Old formats that mean full range become today's formats with a tag.
  AFrame.format:=Ord(ModernFormat(TAVPixelFormat(AFrame.format), FullRange));
  if FullRange then
    AFrame.color_range:=AVCOL_RANGE_JPEG;
  Changed:=(FWidth <> 0) AND ((FWidth <> AFrame.width) OR (FHeight <> AFrame.height) OR (FPixelFormat <> AFrame.format) OR
    (FColor.Matrix <> AFrame.colorspace) OR (FColor.ColorRange <> AFrame.color_range) OR (FColor.Primaries <> AFrame.color_primaries) OR
    (FColor.Transfer <> AFrame.color_trc));
  FWidth:=AFrame.width;
  FHeight:=AFrame.height;
  FPixelFormat:=AFrame.format;
  FColor.Matrix:=AFrame.colorspace;
  FColor.ColorRange:=AFrame.color_range;
  FColor.Primaries:=AFrame.color_primaries;
  FColor.Transfer:=AFrame.color_trc;
  Result:=TakePicture(AFrame, FrameTicks(AFrame), AFrame.duration, FFormat.TimeBase, FStreamIndex, Changed);
end;

function TVideoDecoderSession.Receive(out APicture: IMediaPicture): TMediaStepStatus;
var
  Frame: PAVFrame;
begin
  APicture:=nil;
  Result:=ReceiveFrame(Frame);
  if Result = mssOutput then
    try
      APicture:=Deliver(Frame);
    finally
      av_frame_free(@Frame);
    end;
end;

destructor TAudioDecoderSession.Destroy;
begin
  av_channel_layout_uninit(@FNativeLayout);
  inherited Destroy;
end;

function TAudioDecoderSession.Receive(out ASound: IMediaSound): TMediaStepStatus;
var
  Frame: PAVFrame;
  Changed, Known: Boolean;
begin
  ASound:=nil;
  repeat
    Result:=ReceiveFrame(Frame);
    if Result <> mssOutput then
      Exit;
    try
      // Nothing is left of a buffer that the container wants trimmed.
      if Frame.nb_samples < 1 then
        Continue;
      Known:=FSampleRate <> 0;
      Changed:=(FSampleRate <> Frame.sample_rate) OR (FSampleFormat <> Frame.format) OR
        (av_channel_layout_compare(@FNativeLayout, @Frame.ch_layout) <> 0);
      if Changed then
      begin
        FLayout:=PublicLayout(Frame.ch_layout);
        if av_channel_layout_copy(@FNativeLayout, @Frame.ch_layout) < 0 then
          Fail(AVERROR_ENOMEM, 'Receive sound');
        FSampleRate:=Frame.sample_rate;
        FSampleFormat:=Frame.format;
      end;
      ASound:=TakeSound(Frame, FLayout, FrameTicks(Frame), FFormat.TimeBase, FStreamIndex, Known AND Changed, False);
    finally
      av_frame_free(@Frame);
    end;
  until Assigned(ASound);
end;

function TDecoderSession.FrameTicks(AFrame: PAVFrame): TMediaOptionalInt64;
begin
  Result:=TMediaOptionalInt64.Unknown;
  if AFrame.best_effort_timestamp <> AV_NOPTS_VALUE then
    Result:=TMediaOptionalInt64.Create(AFrame.best_effort_timestamp, AFrame.pts = AV_NOPTS_VALUE);
end;

function TDecoderSession.ReceiveFrame(out AFrame: PAVFrame): TMediaStepStatus;
var
  Guard: TMediaFloatGuard;
  Next: IMediaTrackFormat;
  Code: Integer;
begin
  AFrame:=av_frame_alloc;
  if NOT Assigned(AFrame) then
    Fail(AVERROR_ENOMEM, 'Receive');
  Guard.Enter;
  try
    Code:=avcodec_receive_frame(FContext, AFrame);
  finally
    Guard.Leave;
  end;
  if Code >= 0 then
    Exit(mssOutput);
  av_frame_free(@AFrame);
  if Code = AVERROR_EAGAIN then
    Exit(mssNeedsInput);
  if Code <> AVERROR_EOF then
    Fail(Code, 'Receive');
  if Assigned(FNext) then
  begin
    Next:=FNext;
    Open(Next);
    FNext:=nil;
    if NOT FFinished then
      Exit(mssNeedsInput);
  end;
  Result:=mssEnd;
end;

procedure TDecoderSession.Finish;
begin
  if FFinished then
    Exit;
  if NOT Assigned(FNext) then
    SendEnd;
  FFinished:=True;
end;

procedure TDecoderSession.Reset;
begin
  avcodec_flush_buffers(FContext);
  FNext:=nil;
  FFinished:=False;
end;

end.
