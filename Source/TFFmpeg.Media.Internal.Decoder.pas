unit TFFmpeg.Media.Internal.Decoder;

interface

uses
  TFFmpeg.Media.Decoder,
  TFFmpeg.Media.Packets,
  TFFmpeg.Media.Subtitles;

function OpenVideoDecoder(const AFormat: IMediaTrackFormat; const ASettings: TMediaDecoderSettings): IMediaVideoDecoder;
function OpenAudioDecoder(const AFormat: IMediaTrackFormat; const ASettings: TMediaDecoderSettings): IMediaAudioDecoder;
function OpenSubtitleDecoder(const AFormat: IMediaTrackFormat; const ASettings: TMediaDecoderSettings): IMediaSubtitleDecoder;

implementation

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  libavcodec,
  libavcodec_codec,
  libavcodec_codec_id,
  libavcodec_codec_par,
  libavcodec_codec_defs,
  libavcodec_packet,
  libavutil,
  libavutil_channel_layout,
  libavutil_dict,
  libavutil_error,
  libavutil_frame,
  libavutil_mathematics,
  libavutil_pixfmt,
  libavutil_rational,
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
    procedure SendEnd; virtual;
    function SendPacket(APacket: PAVPacket; AStreamIndex: Integer): Integer; virtual;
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
    procedure Reset; virtual;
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

  TMediaCue = class(TInterfacedObject, IMediaSubtitleCue)
  private
    FStreamIndex: Integer;
    FStartTime: TMediaTime;
    FEndTime: TMediaTime;
    FText: String;
    FEvents: Array of String;
    FRegions: Array of TMediaSubtitleRegion;
    FCanvasWidth: Integer;
    FCanvasHeight: Integer;
    FForced: Boolean;
    FClearsPrevious: Boolean;
    procedure AddText(const AEvent, AText: String);
    procedure AddRegion(const ARect: TAVSubtitleRect);
  public
    function GetStreamIndex: Integer;
    function GetStartTime: TMediaTime;
    function GetEndTime: TMediaTime;
    function GetText: String;
    function GetEventCount: Integer;
    function GetEvent(AIndex: Integer): String;
    function GetRegionCount: Integer;
    function GetRegion(AIndex: Integer): TMediaSubtitleRegion;
    function GetCanvasWidth: Integer;
    function GetCanvasHeight: Integer;
    function GetForced: Boolean;
    function GetClearsPrevious: Boolean;
  end;

  // FFmpeg decodes subtitles in one call per packet, unlike pictures and sound.
  TSubtitleDecoderSession = class(TDecoderSession, IMediaSubtitleDecoder)
  private
    FCue: IMediaSubtitleCue;
    function TakeCue(const ASubtitle: TAVSubtitle; AStreamIndex: Integer): IMediaSubtitleCue;
    procedure SendEnd; override;
    function SendPacket(APacket: PAVPacket; AStreamIndex: Integer): Integer; override;
  public
    function GetScriptHeader: String;
    function Receive(out ACue: IMediaSubtitleCue): TMediaStepStatus;
    procedure Reset; override;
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

function OpenSubtitleDecoder(const AFormat: IMediaTrackFormat; const ASettings: TMediaDecoderSettings): IMediaSubtitleDecoder;
begin
  if (ASettings.SkipFrames <> mskNothing) OR (ASettings.SkipLoopFilter <> mskNothing) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Open decoder', 'Only pictures can be skipped');
  Result:=TSubtitleDecoderSession.Create(mkSubtitle, AFormat, ASettings);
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

function Microseconds: TAVRational;
begin
  Result.num:=1;
  Result.den:=1000000;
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
    // Subtitle times come out in microseconds, and XSUB takes them so as well.
    if FKind = mkSubtitle then
      Context.pkt_timebase:=Microseconds;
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
    if Assigned(Entry) AND NOT FSettings.AllowUnusedOptions then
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

function TDecoderSession.SendPacket(APacket: PAVPacket; AStreamIndex: Integer): Integer;
var
  Guard: TMediaFloatGuard;
begin
  Guard.Enter;
  try
    Result:=avcodec_send_packet(FContext, APacket);
  finally
    Guard.Leave;
  end;
end;

function TDecoderSession.Submit(const APacket: IMediaPacket): Boolean;
var
  Packet: PAVPacket;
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

  // Audio and video submission only reads the packet synchronously. Subtitles
  // rescale timestamps in place and therefore need their own header.
  Packet:=nil;
  if FKind IN [mkVideo, mkAudio] then
    Packet:=BorrowPacket(APacket);
  if Assigned(Packet) then
    Code:=SendPacket(Packet, APacket.StreamIndex)
  else
  begin
    Packet:=ReferencePacket(APacket);
    try
      Code:=SendPacket(Packet, APacket.StreamIndex);
    finally
      av_packet_free(@Packet);
    end;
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
      ASound:=TakeSound(Frame, FLayout, FrameTicks(Frame), FFormat.TimeBase, FStreamIndex, Known AND Changed, False, Frame.duration);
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

procedure CheckIndex(AIndex, ACount: Integer);
begin
  if (AIndex < 0) OR (AIndex >= ACount) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Read cue', 'The cue has no part with this index');
end;

function TMediaCue.GetStreamIndex: Integer;
begin
  Result:=FStreamIndex;
end;

function TMediaCue.GetStartTime: TMediaTime;
begin
  Result:=FStartTime;
end;

function TMediaCue.GetEndTime: TMediaTime;
begin
  Result:=FEndTime;
end;

function TMediaCue.GetText: String;
begin
  Result:=FText;
end;

function TMediaCue.GetEventCount: Integer;
begin
  Result:=Length(FEvents);
end;

function TMediaCue.GetEvent(AIndex: Integer): String;
begin
  CheckIndex(AIndex, Length(FEvents));
  Result:=FEvents[AIndex];
end;

function TMediaCue.GetRegionCount: Integer;
begin
  Result:=Length(FRegions);
end;

function TMediaCue.GetRegion(AIndex: Integer): TMediaSubtitleRegion;
begin
  CheckIndex(AIndex, Length(FRegions));
  Result:=FRegions[AIndex];
end;

function TMediaCue.GetCanvasWidth: Integer;
begin
  Result:=FCanvasWidth;
end;

function TMediaCue.GetCanvasHeight: Integer;
begin
  Result:=FCanvasHeight;
end;

function TMediaCue.GetForced: Boolean;
begin
  Result:=FForced;
end;

function TMediaCue.GetClearsPrevious: Boolean;
begin
  Result:=FClearsPrevious;
end;

procedure TMediaCue.AddText(const AEvent, AText: String);
begin
  if AEvent <> '' then
  begin
    SetLength(FEvents, Length(FEvents) + 1);
    FEvents[High(FEvents)]:=AEvent;
  end;
  if AText = '' then
    Exit;
  if FText <> '' then
    FText:=FText + #10;
  FText:=FText + AText;
end;

procedure TMediaCue.AddRegion(const ARect: TAVSubtitleRect);
var
  Region: TMediaSubtitleRegion;
  Colors: Array[0..255] of Cardinal;
  Pixels: TBytes;
  Source: PByte;
  Target: PCardinal;
  X, Y: Integer;
begin
  // FFmpeg leaves damaged parts empty.
  if (ARect.w < 1) OR (ARect.h < 1) OR NOT Assigned(ARect.data[0]) OR NOT Assigned(ARect.data[1]) then
    Exit;
  if Int64(ARect.w) * ARect.h > MEDIA_MAX_PIXELS then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Submit packet', 'A subtitle exceeds the pixel limit');
  FillChar(Colors, SizeOf(Colors), 0);
  if ARect.nb_colors > 0 then
    if ARect.nb_colors < Length(Colors) then
      Move(ARect.data[1]^, Colors, ARect.nb_colors * SizeOf(Cardinal))
    else
      Move(ARect.data[1]^, Colors, SizeOf(Colors));
  Pixels:=nil;
  SetLength(Pixels, ARect.w * ARect.h * SizeOf(Cardinal));
  Target:=PCardinal(@Pixels[0]);
  for Y:=0 to ARect.h - 1 do
  begin
    Source:=ARect.data[0] + NativeInt(Y) * ARect.linesize[0];
    for X:=1 to ARect.w do
    begin
      Target^:=Colors[Source^];
      Inc(Target);
      Inc(Source);
    end;
  end;
  Region.X:=ARect.x;
  Region.Y:=ARect.y;
  Region.Picture:=TMediaFrames.Picture(TMediaFrames.CopyVideo(Pixels, ARect.w, ARect.h, ARect.w * SizeOf(Cardinal), mpfBGRA32,
    FStartTime, FStreamIndex));
  Region.Forced:=(ARect.flags AND AV_SUBTITLE_FLAG_FORCED) <> 0;
  FForced:=FForced OR Region.Forced;
  SetLength(FRegions, Length(FRegions) + 1);
  FRegions[High(FRegions)]:=Region;
end;

// The text of an ASS event is its ninth field. Works on UTF-8, because not every
// String of Free Pascal can hold all characters.
function EventText(const AEvent: UTF8String): String;
var
  Text: UTF8String;
  I, J, Count, Commas, Closing: Integer;
  Drawing: Boolean;
  Next: AnsiChar;

  procedure Add(AValue: AnsiChar);
  begin
    Inc(Count);
    Text[Count]:=AValue;
  end;

begin
  // The text only gets shorter.
  SetLength(Text, Length(AEvent));
  Count:=0;
  I:=1;
  Commas:=0;
  while (I <= Length(AEvent)) AND (Commas < 8) do
  begin
    if AEvent[I] = ',' then
      Inc(Commas);
    Inc(I);
  end;
  Drawing:=False;
  while I <= Length(AEvent) do
  begin
    if AEvent[I] = '{' then
    begin
      Closing:=I + 1;
      while (Closing <= Length(AEvent)) AND (AEvent[Closing] <> '}') do
        Inc(Closing);
      if Closing <= Length(AEvent) then
      begin
        // \p1 to \p9 turn text into drawing commands, \p0 ends that.
        for J:=I + 1 to Closing - 3 do
          if (AEvent[J] = '\') AND (AEvent[J + 1] = 'p') AND (AEvent[J + 2] >= '0') AND (AEvent[J + 2] <= '9') then
            Drawing:=AEvent[J + 2] <> '0';
        I:=Closing + 1;
        Continue;
      end;
    end;
    Next:=#0;
    if (AEvent[I] = '\') AND (I < Length(AEvent)) then
      Next:=AEvent[I + 1];
    if NOT Drawing then
      case Next of
        'N', 'n': Add(#10);
        'h': Add(' ');
        '{', '}': Add(Next);
        else Add(AEvent[I]);
      end;
    if Next IN ['N', 'n', 'h', '{', '}'] then
      Inc(I)
    else
    // FFmpeg protects a backslash with a word joiner, U+2060.
    if (Ord(Next) = $E2) AND (I + 3 <= Length(AEvent)) AND (Ord(AEvent[I + 2]) = $81) AND (Ord(AEvent[I + 3]) = $A0) then
      Inc(I, 3);
    Inc(I);
  end;
  SetLength(Text, Count);
  Result:=TrimRight(UTF8PtrToString(PAnsiChar(Text)));
end;

function TSubtitleDecoderSession.TakeCue(const ASubtitle: TAVSubtitle; AStreamIndex: Integer): IMediaSubtitleCue;
var
  Cue: TMediaCue;
  Rects: PPAVSubtitleRect;
  Raw: UTF8String;
  Bitmap: Boolean;
  I: Integer;
begin
  Cue:=TMediaCue.Create;
  Result:=Cue;
  Cue.FStreamIndex:=AStreamIndex;
  Cue.FStartTime:=TMediaTime.Unknown;
  Cue.FEndTime:=TMediaTime.Unknown;
  if ASubtitle.pts <> AV_NOPTS_VALUE then
  begin
    Cue.FStartTime:=TMediaTime.FromMicroseconds(ASubtitle.pts + Int64(ASubtitle.start_display_time) * 1000);
    if (ASubtitle.num_rects > 0) AND (ASubtitle.end_display_time > ASubtitle.start_display_time) AND
      (ASubtitle.end_display_time <> High(Cardinal)) then
      Cue.FEndTime:=TMediaTime.FromMicroseconds(ASubtitle.pts + Int64(ASubtitle.end_display_time) * 1000);
  end;
  Bitmap:=ASubtitle.format = 0;
  if Bitmap then
  begin
    Cue.FCanvasWidth:=FContext.width;
    Cue.FCanvasHeight:=FContext.height;
  end;
  // Television sends whole screens as text too.
  Cue.FClearsPrevious:=Bitmap OR (FContext.codec_id = AV_CODEC_ID_EIA_608) OR (FContext.codec_id = AV_CODEC_ID_DVB_TELETEXT);

  Rects:=ASubtitle.rects;
  for I:=0 to Integer(ASubtitle.num_rects) - 1 do
  begin
    case Rects^.type_ of
      SUBTITLE_BITMAP: Cue.AddRegion(Rects^^);
      SUBTITLE_TEXT: Cue.AddText('', TrimRight(UTF8PtrToString(Rects^.text)));
      SUBTITLE_ASS:
        begin
          Raw:=UTF8String(Rects^.ass);
          Cue.AddText(UTF8PtrToString(Rects^.ass), EventText(Raw));
        end;
      else ;
    end;
    if (Rects^.flags AND AV_SUBTITLE_FLAG_FORCED) <> 0 then
      Cue.FForced:=True;
    Inc(Rects);
  end;
end;

function TSubtitleDecoderSession.SendPacket(APacket: PAVPacket; AStreamIndex: Integer): Integer;
var
  Subtitle: TAVSubtitle;
  Guard: TMediaFloatGuard;
  Got: Integer;
begin
  if Assigned(FCue) then
    Exit(AVERROR_EAGAIN);
  av_packet_rescale_ts(APacket, NativeRate(FFormat.TimeBase), Microseconds);
  Subtitle:=Default(TAVSubtitle);
  Got:=0;
  Guard.Enter;
  try
    Result:=avcodec_decode_subtitle2(FContext, @Subtitle, @Got, APacket);
  finally
    Guard.Leave;
  end;
  if (Result < 0) OR (Got = 0) then
    Exit;
  try
    FCue:=TakeCue(Subtitle, AStreamIndex);
  finally
    avsubtitle_free(@Subtitle);
  end;
end;

// Receive asks for the rest itself.
procedure TSubtitleDecoderSession.SendEnd;
begin
end;

function TSubtitleDecoderSession.GetScriptHeader: String;
begin
  Result:='';
  if Assigned(FContext.subtitle_header) AND (FContext.subtitle_header_size > 0) then
    Result:=UTF8PtrToString(PAnsiChar(FContext.subtitle_header));
end;

function TSubtitleDecoderSession.Receive(out ACue: IMediaSubtitleCue): TMediaStepStatus;
var
  Empty: PAVPacket;
  Next: IMediaTrackFormat;
  Code: Integer;
begin
  ACue:=nil;
  Result:=mssEnd;
  while NOT Assigned(FCue) do
  begin
    if NOT FFinished AND NOT Assigned(FNext) then
      Exit(mssNeedsInput);
    if (FContext.codec.capabilities AND AV_CODEC_CAP_DELAY) <> 0 then
    begin
      Empty:=av_packet_alloc;
      if NOT Assigned(Empty) then
        Fail(AVERROR_ENOMEM, 'Receive');
      try
        Code:=SendPacket(Empty, FStreamIndex);
      finally
        av_packet_free(@Empty);
      end;
      if Code < 0 then
        Fail(Code, 'Receive');
      if Assigned(FCue) then
        Break;
    end;
    if NOT Assigned(FNext) then
      Exit;
    Next:=FNext;
    Open(Next);
    FNext:=nil;
  end;
  ACue:=FCue;
  FCue:=nil;
  Result:=mssOutput;
end;

procedure TSubtitleDecoderSession.Reset;
begin
  inherited Reset;
  FCue:=nil;
end;

end.
