unit TFFmpeg.Media.Internal.Subtitles;

interface

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  libavcodec,
  libavcodec_codec_id,
  libavcodec_codec_par,
  libavcodec_packet,
  libavformat,
  libavutil_rational,
  TFFmpeg.Input,
  TFFmpeg.Output,
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Tracks,
  TFFmpeg.Media.Internal.Native;

type
  // Source time to output time, in microseconds.
  TMediaTimeMap = record
    // Source time of the presentation start.
    Origin: Int64;
    // The range, from the presentation start.
    Start: Int64;
    Length: Int64;
    // Where the range begins in the output, before the speed applies.
    Base: Int64;
    Speed: Double;
    class function Create(AOrigin: Int64; const AStart, ADuration: TMediaTime; ASpeed: Double): TMediaTimeMap; static;
    function Time(ASource: Int64): Int64;
    function Finish: Int64;
    // Cuts to the range; False if nothing of it remains.
    function Cut(var AStart, AEnd: Int64): Boolean;
  end;

  TSubtitlePacketEvent = procedure(APacket: PAVPacket) of object;

  TSubtitleText = record
    EndTime: Int64;
    // An ASS event as decoders write it.
    Event: UTF8String;
  end;

  // Turns the packets of one subtitle stream into packets for a container:
  // copied, or decoded and encoded as another text format. Times in milliseconds.
  TMediaSubtitleTrack = class
  private
    FDecoder: PAVCodecContext;
    FEncoder: PAVCodecContext;
    FParameters: PAVCodecParameters;
    FSourceBase: TAVRational;
    FMap: TMediaTimeMap;
    FPacket: PAVPacket;
    FBuffer: TBytes;
    FLast: Int64;
    FWritten: Int64;
    FDamaged: Boolean;
    // MP4 shows one sample at a time. Texts on screen together become joint
    // samples, cut wherever one of them appears or ends.
    FSequential: Boolean;
    FShown: Array of TSubtitleText;
    FShownTime: Int64;
    FOnPacket: TSubtitlePacketEvent;
    procedure OpenDecoder(AStream: PAVStream);
    procedure OpenEncoder(ACodec: TAVCodecID; AFormat: PAVOutputFormat);
    procedure Deliver(AStart, AEnd: Int64);
    procedure EmitShown(AEnd: Int64);
    procedure EncodeEvent(const AEvent: UTF8String; AStart, AEnd: Int64);
    procedure Show(const ASubtitle: TAVSubtitle; AStart, AEnd: Int64);
    procedure Encode(var ASubtitle: TAVSubtitle; AStart, AEnd: Int64);
    procedure Decode(APacket: PAVPacket; out AGot: Boolean);
    function GetCopied: Boolean;
  public
    // Call TargetCodec first; the codec must not be NONE.
    constructor Create(AStream: PAVStream; ACodec: TAVCodecID; AFormat: PAVOutputFormat; const AMap: TMediaTimeMap;
      AOnPacket: TSubtitlePacketEvent);
    destructor Destroy; override;
    // The codec in which the container takes this stream, NONE with a reason.
    class function TargetCodec(AStream: PAVStream; AFormat: PAVOutputFormat; out AReason: String): TAVCodecID; static;
    // The container's usual text format, NONE without one.
    class function TextCodec(AFormat: PAVOutputFormat): TAVCodecID; static;
    class function TimeBase: TAVRational; static;
    procedure Submit(APacket: PAVPacket);
    // No further text begins before this output time.
    procedure Release(ATime: Int64);
    procedure Finish;
    property Parameters: PAVCodecParameters read FParameters;
    property Copied: Boolean read GetCopied;
    property Written: Int64 read FWritten;
    // In milliseconds; continues the times of a previous track.
    property LastTime: Int64 read FLast write FLast;
  end;

  // Drawable copy of a subtitle stream in the time of the output, with its
  // fonts. The files live as long as the object.
  TMediaBurnFiles = class
  private
    FFolder: String;
    FFiles: TMediaStrings;
    // Libass reads every file there; empty without fonts.
    FFontFolder: String;
    function NewFile(const AName: String): String;
    procedure SaveFonts(AContext: PAVFormatContext);
  public
    constructor Create(AInput: TFFmpegInput; AStreamIndex: Integer; const AMap: TMediaTimeMap; AOperation: TMediaOperation);
    destructor Destroy; override;
    function Expression(const AStyle: String): String;
  end;

function OpenSubtitleSource(const AFilename: String; AUseURL: Boolean; const ASettings: TMediaInputSettings; AOperation: TMediaOperation): TFFmpegInput;
// Converts text files in other encodings to UTF-8.
function OpenSubtitleFile(const AFilename: String; ACodePage: Integer; const ASettings: TMediaInputSettings; AOperation: TMediaOperation): TFFmpegInput;
// -1 selects the default subtitle stream or else the first; fails without one.
function FindSubtitleStream(const AInfo: TMediaInfo; ARequested: Integer): Integer;
// Goes far enough before the time to meet texts that are still on screen there.
procedure SeekSubtitles(AInput: TFFmpegInput; const AMap: TMediaTimeMap);
// Reads all of the stream's range into a file. Returns the number of entries.
function WriteSubtitles(AInput: TFFmpegInput; AStreamIndex: Integer; const AFilename, AMuxerName: String; const AMap: TMediaTimeMap;
  AOperation: TMediaOperation): Int64;

implementation

uses
{$IFDEF FPC}
  Classes,
{$ELSE}
  System.Classes,
  System.IOUtils,
{$ENDIF}
  FFTypes,
  libavcodec_codec,
  libavcodec_codec_defs,
  libavcodec_codec_desc,
  libavutil,
  libavutil_dict,
  libavutil_error,
  libavutil_mathematics,
  libavutil_mem,
  TFFmpeg.Utils,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Events,
  TFFmpeg.Media.Internal.Events,
  TFFmpeg.Media.Internal.FilterGraph,
  TFFmpeg.Media.Internal.Network,
  TFFmpeg.Media.Internal.Reader;

const
  // Text without a known end stays this long.
  DEFAULT_DISPLAY = 5000000;
  SEEK_MARGIN = 60000000;
  MAX_TEXT_BYTES = 32 * 1024 * 1024;
  PACKET_BYTES = 1024 * 1024;

type
  TSubtitleFileSink = class
  private
    FOutput: TFFmpegOutput;
    FIndex: Integer;
    procedure Write(APacket: PAVPacket);
  end;

procedure CheckNative(ACode: Integer; ACategory: TMediaErrorCategory; const AOperation: String);
begin
  if ACode < 0 then
    raise EFFmpegMediaError.Create(ACategory, AOperation, FFmpegErrorText(ACode), ACode);
end;

procedure RequireMemory(APointer: Pointer);
begin
  if NOT Assigned(APointer) then
    raise EFFmpegMediaError.Create(mecEncode, 'Convert subtitles', 'Out of memory');
end;

class function TMediaTimeMap.Create(AOrigin: Int64; const AStart, ADuration: TMediaTime; ASpeed: Double): TMediaTimeMap;
begin
  Result:=Default(TMediaTimeMap);
  Result.Origin:=AOrigin;
  if AStart.Valid then
    Result.Start:=AStart.Microseconds;
  Result.Length:=High(Int64);
  if ADuration.Valid then
    Result.Length:=ADuration.Microseconds;
  Result.Speed:=ASpeed;
end;

function TMediaTimeMap.Time(ASource: Int64): Int64;
begin
  Result:=Base + ASource - Origin - Start;
  if Speed <> 1 then
    Result:=Round(Result / Speed);
end;

function TMediaTimeMap.Finish: Int64;
begin
  Result:=Length;
  if Result = High(Int64) then
    Exit;
  Result:=Base + Length;
  if Speed <> 1 then
    Result:=Round(Result / Speed);
end;

function TMediaTimeMap.Cut(var AStart, AEnd: Int64): Boolean;
var
  First, Limit: Int64;
begin
  First:=Time(Origin + Start);
  Limit:=Finish;
  AStart:=Time(AStart);
  AEnd:=Time(AEnd);
  if AStart < First then
  begin
    // Also drops entries without a duration.
    if AEnd <= First then
      Exit(False);
    AStart:=First;
  end;
  if AEnd > Limit then
    AEnd:=Limit;
  Result:=AStart < Limit;
end;

class function TMediaSubtitleTrack.TimeBase: TAVRational;
begin
  Result.num:=1;
  Result.den:=1000;
end;

function HoldsSubtitles(AFormat: PAVOutputFormat; ACodec: TAVCodecID): Boolean;
begin
  // Unlike for sound, an undeclared codec would only be stored as private data.
  Result:=avformat_query_codec(AFormat, ACodec, 0) > 0;
  if String(AFormat.name) = 'mpegts' then
    Result:=(ACodec = AV_CODEC_ID_DVB_SUBTITLE) OR (ACodec = AV_CODEC_ID_DVB_TELETEXT);
end;

class function TMediaSubtitleTrack.TextCodec(AFormat: PAVOutputFormat): TAVCodecID;
const
  TEXT_CODECS: Array[0..3] of TAVCodecID = (AV_CODEC_ID_SUBRIP, AV_CODEC_ID_ASS, AV_CODEC_ID_WEBVTT, AV_CODEC_ID_MOV_TEXT);
var
  I: Integer;
begin
  for I:=0 to High(TEXT_CODECS) do
    if HoldsSubtitles(AFormat, TEXT_CODECS[I]) AND Assigned(avcodec_find_encoder(TEXT_CODECS[I])) then
      Exit(TEXT_CODECS[I]);
  Result:=AV_CODEC_ID_NONE;
end;

class function TMediaSubtitleTrack.TargetCodec(AStream: PAVStream; AFormat: PAVOutputFormat; out AReason: String): TAVCodecID;
var
  Source: TAVCodecID;
  Descriptor: PAVCodecDescriptor;
  CodecName: String;
begin
  AReason:='';
  Source:=AStream.codecpar.codec_id;
  if HoldsSubtitles(AFormat, Source) then
    Exit(Source);
  Result:=AV_CODEC_ID_NONE;
  CodecName:=UTF8PtrToString(avcodec_get_name(Source));
  Descriptor:=avcodec_descriptor_get(Source);
  if NOT Assigned(Descriptor) OR ((Descriptor.props AND AV_CODEC_PROP_TEXT_SUB) = 0) then
  begin
    AReason:='the ' + UTF8PtrToString(AFormat.name) + ' container does not support ' + CodecName + ', which cannot be converted to text';
    Exit;
  end;
  if NOT Assigned(avcodec_find_decoder(Source)) then
  begin
    AReason:='there is no decoder for ' + CodecName;
    Exit;
  end;
  Result:=TextCodec(AFormat);
  if Result = AV_CODEC_ID_NONE then
    AReason:='the ' + UTF8PtrToString(AFormat.name) + ' container does not support text subtitles';
end;

constructor TMediaSubtitleTrack.Create(AStream: PAVStream; ACodec: TAVCodecID; AFormat: PAVOutputFormat; const AMap: TMediaTimeMap;
  AOnPacket: TSubtitlePacketEvent);
begin
  inherited Create;
  FMap:=AMap;
  FOnPacket:=AOnPacket;
  FSourceBase:=AStream.time_base;
  FPacket:=av_packet_alloc;
  RequireMemory(FPacket);
  FParameters:=avcodec_parameters_alloc;
  RequireMemory(FParameters);
  if ACodec = AStream.codecpar.codec_id then
  begin
    CheckNative(avcodec_parameters_copy(FParameters, AStream.codecpar), mecUnsupported, 'Copy subtitles');
    Exit;
  end;
  OpenDecoder(AStream);
  OpenEncoder(ACodec, AFormat);
  CheckNative(avcodec_parameters_from_context(FParameters, FEncoder), mecEncode, 'Open subtitle encoder');
  SetLength(FBuffer, PACKET_BYTES);
  FSequential:=ACodec = AV_CODEC_ID_MOV_TEXT;
end;

destructor TMediaSubtitleTrack.Destroy;
begin
  avcodec_free_context(@FDecoder);
  avcodec_free_context(@FEncoder);
  avcodec_parameters_free(@FParameters);
  av_packet_free(@FPacket);
  inherited Destroy;
end;

procedure TMediaSubtitleTrack.OpenDecoder(AStream: PAVStream);
var
  Codec: PAVCodec;
begin
  Codec:=avcodec_find_decoder(AStream.codecpar.codec_id);
  FDecoder:=avcodec_alloc_context3(Codec);
  RequireMemory(FDecoder);
  CheckNative(avcodec_parameters_to_context(FDecoder, AStream.codecpar), mecUnsupported, 'Open subtitle decoder');
  FDecoder.pkt_timebase:=AStream.time_base;
  CheckNative(avcodec_open2(FDecoder, Codec, nil), mecUnsupported, 'Open subtitle decoder');
end;

procedure TMediaSubtitleTrack.OpenEncoder(ACodec: TAVCodecID; AFormat: PAVOutputFormat);
var
  Codec: PAVCodec;
begin
  Codec:=avcodec_find_encoder(ACodec);
  FEncoder:=avcodec_alloc_context3(Codec);
  RequireMemory(FEncoder);
  FEncoder.time_base:=TimeBase;
  if (AFormat.flags AND AVFMT_GLOBALHEADER) <> 0 then
    FEncoder.flags:=FEncoder.flags OR AV_CODEC_FLAG_GLOBAL_HEADER;
  // Decoders describe their styles as an ASS header, which encoders need.
  if Assigned(FDecoder.subtitle_header) AND (FDecoder.subtitle_header_size > 0) then
  begin
    FEncoder.subtitle_header:=av_mallocz(FDecoder.subtitle_header_size + 1);
    RequireMemory(FEncoder.subtitle_header);
    Move(FDecoder.subtitle_header^, FEncoder.subtitle_header^, FDecoder.subtitle_header_size);
    FEncoder.subtitle_header_size:=FDecoder.subtitle_header_size;
  end;
  CheckNative(avcodec_open2(FEncoder, Codec, nil), mecUnsupported, 'Open subtitle encoder');
end;

function TMediaSubtitleTrack.GetCopied: Boolean;
begin
  Result:=NOT Assigned(FEncoder);
end;

procedure TMediaSubtitleTrack.Deliver(AStart, AEnd: Int64);
var
  Time: Int64;
begin
  Time:=(AStart + 500) DIV 1000;
  FPacket.duration:=0;
  if AEnd > AStart then
    FPacket.duration:=(AEnd + 500) DIV 1000 - Time;
  // Muxers require ascending times.
  if Time < FLast then
    Time:=FLast;
  FLast:=Time;
  FPacket.pts:=Time;
  FPacket.dts:=Time;
  FPacket.time_base:=TimeBase;
  FOnPacket(FPacket);
  Inc(FWritten);
end;

procedure TMediaSubtitleTrack.Encode(var ASubtitle: TAVSubtitle; AStart, AEnd: Int64);
var
  Size: Integer;
begin
  ASubtitle.pts:=AStart;
  ASubtitle.start_display_time:=0;
  ASubtitle.end_display_time:=Cardinal((AEnd - AStart + 500) DIV 1000);
  Size:=avcodec_encode_subtitle(FEncoder, @FBuffer[0], Length(FBuffer), @ASubtitle);
  CheckNative(Size, mecEncode, 'Encode subtitles');
  if Size = 0 then
    Exit;
  CheckNative(av_new_packet(FPacket, Size), mecEncode, 'Encode subtitles');
  try
    Move(FBuffer[0], FPacket.data^, Size);
    Deliver(AStart, AEnd);
  finally
    av_packet_unref(FPacket);
  end;
end;

procedure TMediaSubtitleTrack.EncodeEvent(const AEvent: UTF8String; AStart, AEnd: Int64);
var
  Subtitle: TAVSubtitle;
  Rect: TAVSubtitleRect;
  Rects: Array[0..0] of PAVSubtitleRect;
begin
  Subtitle:=Default(TAVSubtitle);
  Rect:=Default(TAVSubtitleRect);
  Rect.type_:=SUBTITLE_ASS;
  Rect.ass:=PAnsiChar(AEvent);
  Rects[0]:=@Rect;
  Subtitle.format:=1;
  Subtitle.num_rects:=1;
  Subtitle.rects:=@Rects[0];
  Encode(Subtitle, AStart, AEnd);
end;

// The text is the ninth field of an event.
function EventText(const AEvent: UTF8String): UTF8String;
var
  I, Commas: Integer;
begin
  Commas:=0;
  for I:=1 to Length(AEvent) do
    if AEvent[I] = ',' then
    begin
      Inc(Commas);
      if Commas = 8 then
        Exit(Copy(AEvent, I + 1, MaxInt));
    end;
  Result:='';
end;

procedure TMediaSubtitleTrack.EmitShown(AEnd: Int64);
var
  Event: UTF8String;
  I, Count: Integer;
begin
  Event:=FShown[0].Event;
  for I:=1 to Length(FShown) - 1 do
    Event:=Event + UTF8String('\N{\r}') + EventText(FShown[I].Event);
  EncodeEvent(Event, FShownTime, AEnd);
  FShownTime:=AEnd;
  Count:=0;
  for I:=0 to Length(FShown) - 1 do
    if FShown[I].EndTime > AEnd then
    begin
      FShown[Count]:=FShown[I];
      Inc(Count);
    end;
  SetLength(FShown, Count);
end;

procedure TMediaSubtitleTrack.Release(ATime: Int64);
var
  EndTime: Int64;
  I: Integer;
begin
  while Length(FShown) > 0 do
  begin
    EndTime:=High(Int64);
    for I:=0 to Length(FShown) - 1 do
      if FShown[I].EndTime < EndTime then
        EndTime:=FShown[I].EndTime;
    // Another text may still join before this one ends.
    if EndTime > ATime then
      Exit;
    EmitShown(EndTime);
  end;
end;

procedure TMediaSubtitleTrack.Show(const ASubtitle: TAVSubtitle; AStart, AEnd: Int64);
var
  Rects: PPAVSubtitleRect;
  I: Integer;
begin
  Release(AStart);
  if (Length(FShown) > 0) AND (AStart > FShownTime) then
    EmitShown(AStart);
  if (Length(FShown) = 0) OR (AStart > FShownTime) then
    FShownTime:=AStart;
  Rects:=ASubtitle.rects;
  for I:=0 to Integer(ASubtitle.num_rects) - 1 do
  begin
    if Assigned(Rects^.ass) AND (AEnd > FShownTime) then
    begin
      SetLength(FShown, Length(FShown) + 1);
      FShown[High(FShown)].EndTime:=AEnd;
      FShown[High(FShown)].Event:=UTF8String(Rects^.ass);
    end;
    Inc(Rects);
  end;
end;

procedure TMediaSubtitleTrack.Decode(APacket: PAVPacket; out AGot: Boolean);
var
  Subtitle, Part: TAVSubtitle;
  Got, I: Integer;
  StartTime, EndTime: Int64;
begin
  AGot:=False;
  Subtitle:=Default(TAVSubtitle);
  Got:=0;
  if avcodec_decode_subtitle2(FDecoder, @Subtitle, @Got, APacket) < 0 then
  begin
    // One damaged text is no reason to lose the film.
    if NOT FDamaged then
      PostMediaMessage(mmlWarning, 'Left out damaged subtitles');
    FDamaged:=True;
    Exit;
  end;
  if Got = 0 then
    Exit;
  AGot:=True;
  try
    if (Subtitle.num_rects = 0) OR (Subtitle.pts = AV_NOPTS_VALUE) then
      Exit;
    StartTime:=Subtitle.pts + Int64(Subtitle.start_display_time) * 1000;
    EndTime:=StartTime + DEFAULT_DISPLAY;
    if (Subtitle.end_display_time > Subtitle.start_display_time) AND (Subtitle.end_display_time <> High(Cardinal)) then
      EndTime:=Subtitle.pts + Int64(Subtitle.end_display_time) * 1000;
    if NOT FMap.Cut(StartTime, EndTime) then
      Exit;
    if FSequential then
    begin
      Show(Subtitle, StartTime, EndTime);
      Exit;
    end;
    Part:=Subtitle;
    if FEncoder.codec_id <> AV_CODEC_ID_ASS then
      Encode(Part, StartTime, EndTime)
    else
    begin
      // An ASS packet holds one event.
      Part.num_rects:=1;
      for I:=0 to Integer(Subtitle.num_rects) - 1 do
      begin
        Encode(Part, StartTime, EndTime);
        Inc(Part.rects);
      end;
    end;
  finally
    avsubtitle_free(@Subtitle);
  end;
end;

procedure TMediaSubtitleTrack.Submit(APacket: PAVPacket);
var
  StartTime, EndTime: Int64;
  Microseconds: TAVRational;
  Got: Boolean;
begin
  if APacket.size <= 0 then
    Exit;
  if Assigned(FDecoder) then
  begin
    Decode(APacket, Got);
    Exit;
  end;
  // MP4 fills pauses with empty samples, which the muxer writes itself.
  if (APacket.pts = AV_NOPTS_VALUE) OR ((FParameters.codec_id = AV_CODEC_ID_MOV_TEXT) AND (APacket.size <= 2)) then
    Exit;
  Microseconds.num:=1;
  Microseconds.den:=1000000;
  StartTime:=av_rescale_q(APacket.pts, FSourceBase, Microseconds);
  EndTime:=StartTime;
  if APacket.duration > 0 then
    EndTime:=av_rescale_q(APacket.pts + APacket.duration, FSourceBase, Microseconds);
  if NOT FMap.Cut(StartTime, EndTime) then
    Exit;
  CheckNative(av_packet_ref(FPacket, APacket), mecEncode, 'Copy subtitles');
  try
    Deliver(StartTime, EndTime);
  finally
    av_packet_unref(FPacket);
  end;
end;

procedure TMediaSubtitleTrack.Finish;
var
  Empty: PAVPacket;
  Got: Boolean;
begin
  if NOT Assigned(FDecoder) then
    Exit;
  if (FDecoder.codec.capabilities AND AV_CODEC_CAP_DELAY) = 0 then
  begin
    Release(High(Int64));
    Exit;
  end;
  Empty:=av_packet_alloc;
  RequireMemory(Empty);
  try
    repeat
      Decode(Empty, Got);
    until NOT Got;
  finally
    av_packet_free(@Empty);
  end;
  Release(High(Int64));
end;

procedure RequireProbed(AInput: TFFmpegInput; ACode: Integer; AOptions: PAVDictionary; const ASettings: TMediaInputSettings;
  AOperation: TMediaOperation);
var
  Entry: PAVDictionaryEntry;
begin
  AOperation.Check('Open subtitles');
  CheckNative(ACode, mecInputOutput, 'Open subtitles');
  Entry:=av_dict_iterate(AOptions, nil);
  if Assigned(Entry) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Open subtitles', 'Unconsumed demuxer option: ' + UTF8PtrToString(Entry.key));
  if Int64(AInput.FormatContext.nb_streams) > ASettings.MaxStreams then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Open subtitles', 'Stream limit exceeded');
end;

function OpenSubtitleSource(const AFilename: String; AUseURL: Boolean; const ASettings: TMediaInputSettings; AOperation: TMediaOperation): TFFmpegInput;
var
  Options: PAVDictionary;
  Code: Integer;
begin
  if AUseURL then
    RequireRepeatable(AFilename);
  AOperation.RestartTimeout;
  Options:=InputOptions(ASettings);
  try
    Result:=TFFmpegInput.Create;
    try
      Code:=ProbeSource(Result, AFilename, AUseURL, Options, ASettings, AOperation);
      RequireProbed(Result, Code, Options, ASettings, AOperation);
    except
      Result.Free;
      raise;
    end;
  finally
    av_dict_free(@Options);
  end;
end;

function ValidUTF8(const ABytes: TBytes): Boolean;
var
  I, Follow: Integer;
begin
  Follow:=0;
  for I:=0 to Length(ABytes) - 1 do
    if Follow > 0 then
    begin
      if (ABytes[I] AND $C0) <> $80 then
        Exit(False);
      Dec(Follow);
    end else
    if ABytes[I] >= $80 then
      case ABytes[I] of
        $C2..$DF: Follow:=1;
        $E0..$EF: Follow:=2;
        $F0..$F4: Follow:=3;
      else
        Exit(False);
      end;
  Result:=Follow = 0;
end;

// Built in, because Free Pascal on Unix converts code pages only with cwstring.
function Windows1252ToUTF8(const ABytes: TBytes): TBytes;
const
  // $80 to $9F. The five that are not assigned stay control characters.
  SPECIAL: Array[$80..$9F] of Word = ($20AC, $81, $201A, $0192, $201E, $2026, $2020, $2021, $02C6, $2030, $0160, $2039, $0152, $8D, $017D, $8F,
    $90, $2018, $2019, $201C, $201D, $2022, $2013, $2014, $02DC, $2122, $0161, $203A, $0153, $9D, $017E, $0178);
var
  I, Count, Code: Integer;
begin
  Result:=nil;
  SetLength(Result, Length(ABytes) * 3);
  Count:=0;
  for I:=0 to Length(ABytes) - 1 do
  begin
    Code:=ABytes[I];
    if (Code >= $80) AND (Code <= $9F) then
      Code:=SPECIAL[Code];
    if Code < $80 then
      Result[Count]:=Code
    else
    begin
      if Code < $800 then
        Result[Count]:=$C0 OR (Code SHR 6)
      else
      begin
        Result[Count]:=$E0 OR (Code SHR 12);
        Inc(Count);
        Result[Count]:=$80 OR ((Code SHR 6) AND $3F);
      end;
      Inc(Count);
      Result[Count]:=$80 OR (Code AND $3F);
    end;
    Inc(Count);
  end;
  SetLength(Result, Count);
end;

{$IF Defined(FPC) AND Defined(UNIX)}
// Without cwstring, bytes would silently become the characters of the same number.
procedure CheckConversion(AEncoding: TEncoding);
var
  Bytes: TBytes;
  Text: UnicodeString;
  I: Integer;
begin
  Bytes:=nil;
  SetLength(Bytes, 1);
  for I:=$80 to $FF do
  begin
    Bytes[0]:=I;
    Text:=AEncoding.GetString(Bytes);
    if (Length(Text) <> 1) OR (Ord(Text[1]) <> I) then
      Exit;
  end;
  raise EConvertError.Create('the program needs the unit cwstring for it');
end;
{$ENDIF}

// Text in a code page becomes UTF-8. Empty leaves the file to FFmpeg: binary
// formats, large files and Unicode, for which it reads the byte order mark.
function ReadLegacyText(const AFilename: String; ACodePage: Integer): TBytes;
var
  Stream: TFileStream;
  Encoding: TEncoding;
  I: Integer;
begin
  Result:=nil;
  try
    Stream:=TFileStream.Create(AFilename, fmOpenRead OR fmShareDenyWrite);
  except
    on E: Exception do
      raise EFFmpegMediaError.Create(mecInputOutput, 'Open subtitles', E.Message);
  end;
  try
    if (Stream.Size = 0) OR (Stream.Size > MAX_TEXT_BYTES) then
      Exit;
    SetLength(Result, Stream.Size);
    Stream.ReadBuffer(Result[0], Length(Result));
  finally
    Stream.Free;
  end;
  for I:=0 to Length(Result) - 1 do
    if Result[I] = 0 then
      Exit(nil);
  if (Length(Result) >= 2) AND (((Result[0] = $FF) AND (Result[1] = $FE)) OR ((Result[0] = $FE) AND (Result[1] = $FF))) then
    Exit(nil);
  if (ACodePage = 0) AND ValidUTF8(Result) then
    Exit(nil);
  if ACodePage = 0 then
    ACodePage:=1252;
  if ACodePage = 1252 then
    Exit(Windows1252ToUTF8(Result));
  try
    Encoding:=TEncoding.GetEncoding(ACodePage);
    try
{$IF Defined(FPC) AND Defined(UNIX)}
      CheckConversion(Encoding);
{$ENDIF}
      Result:=TEncoding.UTF8.GetBytes(Encoding.GetString(Result));
    finally
      Encoding.Free;
    end;
  except
    on E: Exception do
      raise EFFmpegMediaError.Create(mecUnsupported, 'Open subtitles', 'Cannot read code page ' + IntToStr(ACodePage) + ': ' + E.Message);
  end;
end;

function OpenSubtitleFile(const AFilename: String; ACodePage: Integer; const ASettings: TMediaInputSettings; AOperation: TMediaOperation): TFFmpegInput;
var
  Options: PAVDictionary;
  Text: TBytes;
begin
  Text:=ReadLegacyText(AFilename, ACodePage);
  if Length(Text) = 0 then
    Exit(OpenSubtitleSource(AFilename, False, ASettings, AOperation));
  AOperation.RestartTimeout;
  Options:=InputOptions(ASettings);
  try
    Result:=TFFmpegInput.Create;
    try
      RequireProbed(Result, Result.ProbeBytes(Text, Options, AOperation.Interrupt), Options, ASettings, AOperation);
    except
      Result.Free;
      raise;
    end;
  finally
    av_dict_free(@Options);
  end;
end;

function FindSubtitleStream(const AInfo: TMediaInfo; ARequested: Integer): Integer;
var
  Streams: TMediaStreams;
  I: Integer;
begin
  Result:=-1;
  Streams:=AInfo.Streams;
  for I:=0 to Length(Streams) - 1 do
    if Streams[I].Kind = mkSubtitle then
    begin
      if (Streams[I].Index = ARequested) OR ((ARequested < 0) AND Streams[I].DefaultTrack) then
        Exit(Streams[I].Index);
      if (ARequested < 0) AND (Result < 0) then
        Result:=Streams[I].Index;
    end;
  if Result >= 0 then
    Exit;
  if ARequested >= 0 then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Select subtitles', 'Stream ' + IntToStr(ARequested) + ' is not a subtitle track');
  raise EFFmpegMediaError.Create(mecUnsupported, 'Select subtitles', 'The source has no subtitle track');
end;

procedure SeekSubtitles(AInput: TFFmpegInput; const AMap: TMediaTimeMap);
var
  Position: Int64;
begin
  if AMap.Start <= SEEK_MARGIN then
    Exit;
  Position:=AMap.Origin + AMap.Start - SEEK_MARGIN;
  CheckNative(avformat_seek_file(AInput.FormatContext, -1, Low(Int64), Position, Position, 0), mecPositionUnavailable, 'Seek subtitles');
end;

procedure TSubtitleFileSink.Write(APacket: PAVPacket);
begin
  CheckNative(FOutput.WritePacket(APacket, FIndex), mecInputOutput, 'Write subtitles');
end;

function WriteSubtitles(AInput: TFFmpegInput; AStreamIndex: Integer; const AFilename, AMuxerName: String; const AMap: TMediaTimeMap;
  AOperation: TMediaOperation): Int64;
var
  Sink: TSubtitleFileSink;
  Track: TMediaSubtitleTrack;
  Stream: PAVStream;
  Packet: PAVPacket;
  Codec: TAVCodecID;
  Options: PAVDictionary;
  Reason: String;
  NoRate, Microseconds: TAVRational;
  Code, I: Integer;
begin
  Track:=nil;
  Packet:=nil;
  Options:=nil;
  NoRate.num:=0;
  NoRate.den:=1;
  Microseconds.num:=1;
  Microseconds.den:=1000000;
  Sink:=TSubtitleFileSink.Create;
  try
    Sink.FOutput:=TFFmpegOutput.Create;
    CheckNative(Sink.FOutput.Allocate(AMuxerName, AFilename), mecUnsupported, 'Select subtitle format');
    Stream:=PPtrIdx(AInput.FormatContext.streams, AStreamIndex);
    Codec:=TMediaSubtitleTrack.TargetCodec(Stream, Sink.FOutput.FormatContext.oformat, Reason);
    if Codec = AV_CODEC_ID_NONE then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Convert subtitles', 'Cannot use stream ' + IntToStr(AStreamIndex) + ': ' + Reason);
    Track:=TMediaSubtitleTrack.Create(Stream, Codec, Sink.FOutput.FormatContext.oformat, AMap, Sink.Write);
    CheckNative(Sink.FOutput.AddTrack(Track.Parameters, TMediaSubtitleTrack.TimeBase, NoRate, Sink.FIndex), mecUnsupported, 'Add subtitles');
    for I:=0 to Integer(AInput.FormatContext.nb_streams) - 1 do
      if I <> AStreamIndex then
        PPtrIdx(AInput.FormatContext.streams, I).discard:=AVDISCARD_ALL;
    SeekSubtitles(AInput, AMap);
    CheckNative(Sink.FOutput.WriteHeader(Options, AOperation.Interrupt), mecInputOutput, 'Write subtitles');
    Packet:=av_packet_alloc;
    RequireMemory(Packet);
    while True do
    begin
      AOperation.RestartTimeout;
      Code:=AInput.ReadPacket(Packet);
      AOperation.Check('Read subtitles');
      if Code = AVERROR_EOF then
        Break;
      if Code = AVERROR_EAGAIN then
        Continue;
      CheckNative(Code, mecInputOutput, 'Read subtitles');
      try
        if Packet.stream_index = AStreamIndex then
        begin
          if (Packet.pts <> AV_NOPTS_VALUE) AND (AMap.Length <> High(Int64)) AND
            (AMap.Time(av_rescale_q(Packet.pts, Stream.time_base, Microseconds)) >= AMap.Finish) then
            Break;
          Track.Submit(Packet);
        end;
      finally
        av_packet_unref(Packet);
      end;
    end;
    Track.Finish;
    Result:=Track.Written;
    CheckNative(Sink.FOutput.Finish, mecInputOutput, 'Write subtitles');
  finally
    av_packet_free(@Packet);
    av_dict_free(@Options);
    Track.Free;
    Sink.FOutput.Free;
    Sink.Free;
  end;
end;

constructor TMediaBurnFiles.Create(AInput: TFFmpegInput; AStreamIndex: Integer; const AMap: TMediaTimeMap; AOperation: TMediaOperation);
var
  Name: String;
  ID: TGUID;
begin
  inherited Create;
  if CreateGUID(ID) <> 0 then
    raise EFFmpegMediaError.Create(mecInputOutput, 'Burn in subtitles', 'Cannot name a temporary folder');
  Name:='tffmpeg-' + Copy(GUIDToString(ID), 2, 36);
{$IFDEF FPC}
  FFolder:=IncludeTrailingPathDelimiter(GetTempDir) + Name;
{$ELSE}
  FFolder:=IncludeTrailingPathDelimiter(TPath.GetTempPath) + Name;
{$ENDIF}
  if NOT CreateDir(FFolder) then
    raise EFFmpegMediaError.Create(mecInputOutput, 'Burn in subtitles', 'Cannot create a temporary folder: ' + FFolder);
  SaveFonts(AInput.FormatContext);
  if WriteSubtitles(AInput, AStreamIndex, NewFile('subtitles.ass'), 'ass', AMap, AOperation) = 0 then
    PostMediaMessage(mmlWarning, 'The subtitles have no text in this range');
end;

destructor TMediaBurnFiles.Destroy;
var
  I: Integer;
begin
  // Only what was created here.
  for I:=0 to Length(FFiles) - 1 do
    DeleteFile(FFiles[I]);
  if FFontFolder <> '' then
    RemoveDir(FFontFolder);
  if FFolder <> '' then
    RemoveDir(FFolder);
  inherited Destroy;
end;

function TMediaBurnFiles.NewFile(const AName: String): String;
begin
  Result:=FFolder + PathDelim + AName;
  SetLength(FFiles, Length(FFiles) + 1);
  FFiles[High(FFiles)]:=Result;
end;

procedure TMediaBurnFiles.SaveFonts(AContext: PAVFormatContext);
var
  Stream: PAVStream;
  Output: TFileStream;
  Extension: String;
  I: Integer;
begin
  for I:=0 to Integer(AContext.nb_streams) - 1 do
  begin
    Stream:=PPtrIdx(AContext.streams, I);
    Extension:='';
    if Stream.codecpar.codec_id = AV_CODEC_ID_TTF then
      Extension:='.ttf';
    if Stream.codecpar.codec_id = AV_CODEC_ID_OTF then
      Extension:='.otf';
    if (Extension = '') OR (Stream.codecpar.extradata_size <= 0) then
      Continue;
    // Names from the source are never used as filenames.
    if FFontFolder = '' then
    begin
      FFontFolder:=FFolder + PathDelim + 'fonts';
      if NOT CreateDir(FFontFolder) then
        raise EFFmpegMediaError.Create(mecInputOutput, 'Burn in subtitles', 'Cannot create a temporary folder: ' + FFontFolder);
    end;
    Output:=TFileStream.Create(NewFile('fonts' + PathDelim + 'font' + IntToStr(I) + Extension), fmCreate);
    try
      Output.WriteBuffer(Stream.codecpar.extradata^, Stream.codecpar.extradata_size);
    finally
      Output.Free;
    end;
  end;
end;

function TMediaBurnFiles.Expression(const AStyle: String): String;

  function Path(const AName: String): String;
  begin
    Result:=FilterValue(StringReplace(AName, '\', '/', [rfReplaceAll]));
  end;

begin
  Result:='subtitles=filename=' + Path(FFiles[High(FFiles)]);
  if FFontFolder <> '' then
    Result:=Result + ':fontsdir=' + Path(FFontFolder);
  if AStyle <> '' then
    Result:=Result + ':force_style=' + FilterValue(AStyle);
end;

end.
