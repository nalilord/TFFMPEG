unit TFFmpeg.Input;

interface

uses
{$IFDEF FPC}
  SysUtils,
  Classes,
{$ELSE}
  System.SysUtils,
  System.Classes,
{$ENDIF}
  libavcodec_codec,
  libavcodec_codec_par,
  libavcodec_packet,
  libavformat,
  libavformat_avio,
  libavutil,
  libavutil_dict,
  TFFmpeg.Media.Streams;

type
  // Decides from outside when an input ends early.
  TInputWatch = class
  private
    FKeepAllPackets: Boolean;
  public
    property KeepAllPackets: Boolean read FKeepAllPackets write FKeepAllPackets;
    // Called while the library waits; AWaited is the time since the last packet.
    function Ends(AWaited: UInt64): Boolean; virtual; abstract;
    function Clock: UInt64; virtual; abstract;
    // The input is over, with zero because of this watch or else by an error.
    procedure Closed(ACode: Integer); virtual; abstract;
  end;

  { Owns the format context; stream and codec pointers are borrowed.
    Options remain caller-owned (FFmpeg consumes recognized entries).
    One instance per worker; do not read/close it concurrently. }
  TFFmpegInput = class
  private
    FFormatContext: PAVFormatContext;
    FStreamIndex: Integer;
    FCodec: PAVCodec;
    FFileIO: PAVIOContext;
    FMemoryIO: PAVIOContext;
    FBytes: TBytes;
    FBytePosition: Int64;
    FMemoryInterrupt: TAVIOInterruptCB;
    FInputStream: IMediaInputStream;
    FWatch: TInputWatch;
    FInterrupt: TAVIOInterruptCB;
    FLastPacket: UInt64;
    FEnded: Boolean;
    FKeepWatch: Boolean;
    FOpening: Boolean;
    FLive: Boolean;
    FWaiting: Boolean;
    FAnnounced: Boolean;
    // Packets read ahead while looking for the first keyframe of a live source.
    FHeld: Array of PAVPacket;
    // Its time in microseconds, until every stream has reached it.
    FLiveStart: Int64;
    FReached: Array of Boolean;
    function Interrupted: Boolean;
    function PacketTime(APacket: PAVPacket; ATicks: Int64): Int64;
    function FindLiveStart: Integer;
    function ReadLive(APacket: PAVPacket): Integer;
    function EndLive(ACode: Integer): Integer;
    function OpenFileInput(const AFilename: String; var AOptions: PAVDictionary; const AInterrupt: TAVIOInterruptCB;
      AMediaType: TAVMediaType; ASelectStream: Boolean): Integer;
    function OpenBytesInput(const ABytes: TBytes; var AOptions: PAVDictionary; const AInterrupt: TAVIOInterruptCB;
      AMediaType: TAVMediaType; ASelectStream: Boolean): Integer;
    function OpenCapturedInput(var AOptions: PAVDictionary; const AInterrupt: TAVIOInterruptCB;
      AMediaType: TAVMediaType; ASelectStream: Boolean): Integer;
  public
    constructor Create;
    destructor Destroy; override;
    function Open(const URL: String; var Options: PAVDictionary; MediaType: TAVMediaType = AVMEDIA_TYPE_AUDIO): Integer;
    // Opens one literal local filename, avoiding URL/image-sequence inference.
    // The caller can restrict demuxers through format_whitelist in Options.
    function OpenFile(const AFilename: String; var AOptions: PAVDictionary;
      const AInterrupt: TAVIOInterruptCB; AMediaType: TAVMediaType = AVMEDIA_TYPE_AUDIO): Integer;
    // Copies bytes into owned, seekable input. Secondary protocol I/O is disabled.
    function OpenBytes(const ABytes: TBytes; var AOptions: PAVDictionary;
      const AInterrupt: TAVIOInterruptCB; AMediaType: TAVMediaType = AVMEDIA_TYPE_AUDIO): Integer;
    // Probe without selecting an application decoder; all stream pointers remain borrowed.
    function ProbeFile(const AFilename: String; var AOptions: PAVDictionary; const AInterrupt: TAVIOInterruptCB): Integer;
    function ProbeBytes(const ABytes: TBytes; var AOptions: PAVDictionary; const AInterrupt: TAVIOInterruptCB): Integer;
    function ProbeStream(const AStream: IMediaInputStream; var AOptions: PAVDictionary; const AInterrupt: TAVIOInterruptCB): Integer;
    // Explicit URL/protocol input, without application stream selection. TLS
    // verification defaults on; an explicit tls_verify option must be 0 or 1.
    function ProbeURL(const AURL: String; var AOptions: PAVDictionary; const AInterrupt: TAVIOInterruptCB;
      const AProtocols: String = 'http,https,tcp,tls'): Integer;
    // A source that is running already. Begins at the next keyframe and sets the
    // start times accordingly unless AWatch.KeepAllPackets asks to
    // preserve the original beginning. Takes ownership of AWatch.
    function ProbeLive(const AURL: String; var AOptions: PAVDictionary; const AInterrupt: TAVIOInterruptCB;
      const AProtocols: String; ALive: Boolean; AWatch: TInputWatch): Integer;
    // The caller registers its device backend and owns the COM apartment.
    // NONBLOCK avoids DirectShow's uninterruptible empty-packet wait; callers
    // must retry EAGAIN while checking their cancellation/deadline state.
    function ProbeDevice(const ADeviceName, AFormatName: String; var AOptions: PAVDictionary;
      const AInterrupt: TAVIOInterruptCB): Integer;
    procedure Close;
    function ReadPacket(Packet: PAVPacket): Integer;
    function SelectedStream: PAVStream;
    function CodecParameters: PAVCodecParameters;
    // The watch ended the input; reads then report the end of the file.
    property Ended: Boolean read FEnded;
    property FormatContext: PAVFormatContext read FFormatContext;
    property StreamIndex: Integer read FStreamIndex;
    property Codec: PAVCodec read FCodec;
  end;

implementation

uses
  FFTypes,
  libavutil_error,
  libavutil_mathematics,
  libavutil_rational,
  libavutil_mem,
  TFFmpeg.Api,
  TFFmpeg.Utils;

constructor TFFmpegInput.Create;
begin
  inherited Create;
  FStreamIndex:=-1;
end;

destructor TFFmpegInput.Destroy;
begin
  Close;
  inherited Destroy;
end;

procedure TFFmpegInput.Close;
var
  I: Integer;
begin
  for I:=0 to Length(FHeld) - 1 do
    av_packet_free(@FHeld[I]);
  FHeld:=nil;
  FReached:=nil;
  FLive:=False;
  FWaiting:=False;
  FAnnounced:=False;
  FLiveStart:=AV_NOPTS_VALUE;
  if Assigned(FFormatContext) then
    TFFmpegApi.CloseInput(FFormatContext);
  avio_closep(@FFileIO);

  if Assigned(FMemoryIO) then
  begin
    av_freep(@FMemoryIO.buffer);
    avio_context_free(@FMemoryIO);
  end;

  if NOT FKeepWatch then
  begin
    FreeAndNil(FWatch);
    FEnded:=False;
  end;
  FBytes:=nil;
  FInputStream:=nil;
  FBytePosition:=0;
  FMemoryInterrupt:=Default(TAVIOInterruptCB);
  FStreamIndex:=-1;
  FCodec:=nil;
end;

function ReadMemory(AOpaque: Pointer; ABuffer: PByte; ASize: Integer): Integer; cdecl;
var
  Input: TFFmpegInput;
  Count: Int64;
begin
  Result:=AVERROR_EIO;

  try
    Input:=TFFmpegInput(AOpaque);
    if Assigned(Input.FMemoryInterrupt.callback) AND (Input.FMemoryInterrupt.callback(Input.FMemoryInterrupt.opaque) <> 0) then
      Exit(AVERROR_EXIT);
    if (ASize <= 0) OR NOT Assigned(ABuffer) then
      Exit(AVERROR_EINVAL);

    if Assigned(Input.FInputStream) then
    begin
      Count:=Input.FInputStream.Read(ABuffer^, ASize);
      if Count = 0 then Exit(AVERROR_EOF);
      if (Count < 0) OR (Count > ASize) then Exit(AVERROR_EIO);
      Exit(Integer(Count));
    end;
    Count:=Length(Input.FBytes) - Input.FBytePosition;
    if Count <= 0 then
      Exit(AVERROR_EOF);
    if Count > ASize then
      Count:=ASize;

    Move(Input.FBytes[Integer(Input.FBytePosition)], ABuffer^, Integer(Count));
    Inc(Input.FBytePosition, Count);

    Result:=Integer(Count);
  except
    // Exceptions must never cross FFmpeg's C callback boundary.
    Result:=AVERROR_EIO;
  end;
end;

function SeekMemory(AOpaque: Pointer; AOffset: Int64; AWhence: Integer): Int64; cdecl;
var
  Input: TFFmpegInput;
  Base, Target, Size, Position: Int64;
begin
  Result:=AVERROR_EINVAL;

  try
    Input:=TFFmpegInput(AOpaque);
    Size:=Length(Input.FBytes);
    Position:=Input.FBytePosition;
    if Assigned(Input.FInputStream) then
    begin
      Size:=Input.FInputStream.Size;
      Position:=Input.FInputStream.Seek(0, soCurrent);
    end;
    if (AWhence AND NOT AVSEEK_FORCE) = AVSEEK_SIZE then Exit(Size);

    case AWhence AND NOT AVSEEK_FORCE of
      0: Base:=0;
      1: Base:=Position;
      2: Base:=Size;
      else Exit;
    end;

    if (Base < 0) OR (Base > Size) OR (AOffset < -Base) OR (AOffset > Size - Base) then
      Exit;

    Target:=Base + AOffset;
    if Assigned(Input.FInputStream) then Target:=Input.FInputStream.Seek(Target, soBeginning)
    else Input.FBytePosition:=Target;

    Result:=Target;
  except
    Result:=AVERROR_EIO;
  end;
end;

function TFFmpegInput.OpenBytes(const ABytes: TBytes; var AOptions: PAVDictionary; const AInterrupt: TAVIOInterruptCB; AMediaType: TAVMediaType): Integer;
begin
  Result:=OpenBytesInput(ABytes, AOptions, AInterrupt, AMediaType, True);
end;

function TFFmpegInput.ProbeBytes(const ABytes: TBytes; var AOptions: PAVDictionary; const AInterrupt: TAVIOInterruptCB): Integer;
begin
  Result:=OpenBytesInput(ABytes, AOptions, AInterrupt, AVMEDIA_TYPE_UNKNOWN, False);
end;

function TFFmpegInput.OpenBytesInput(const ABytes: TBytes; var AOptions: PAVDictionary; const AInterrupt: TAVIOInterruptCB;
  AMediaType: TAVMediaType; ASelectStream: Boolean): Integer;
begin
  Close;
  Result:=AVERROR_EINVAL;
  if Length(ABytes) = 0 then
    Exit;
{$IF SizeOf(NativeInt) > SizeOf(Integer)}
  if Length(ABytes) > High(Integer) then
    Exit;
{$ENDIF}

  FBytes:=Copy(ABytes);
  Result:=OpenCapturedInput(AOptions, AInterrupt, AMediaType, ASelectStream);
end;

function TFFmpegInput.ProbeStream(const AStream: IMediaInputStream; var AOptions: PAVDictionary; const AInterrupt: TAVIOInterruptCB): Integer;
begin
  Close;
  Result:=AVERROR_EINVAL;
  if NOT Assigned(AStream) OR (AStream.Size <= 0) then Exit;
  if AStream.Seek(0, soBeginning) <> 0 then Exit;
  FInputStream:=AStream;
  Result:=OpenCapturedInput(AOptions, AInterrupt, AVMEDIA_TYPE_UNKNOWN, False);
end;

function TFFmpegInput.OpenCapturedInput(var AOptions: PAVDictionary; const AInterrupt: TAVIOInterruptCB;
  AMediaType: TAVMediaType; ASelectStream: Boolean): Integer;
var
  Buffer: PByte;
begin
  FMemoryInterrupt:=AInterrupt;

  FFormatContext:=avformat_alloc_context;
  if NOT Assigned(FFormatContext) then
  begin
    Close;
    Exit(AVERROR_ENOMEM);
  end;

  Buffer:=av_malloc(32768);
  if Assigned(Buffer) then
  begin
    FMemoryIO:=avio_alloc_context(Buffer, 32768, 0, Self, ReadMemory, nil, SeekMemory);
    if NOT Assigned(FMemoryIO) then
      av_free(Buffer);
  end;
  if NOT Assigned(FMemoryIO) then
  begin
    Close;
    Exit(AVERROR_ENOMEM);
  end;

  FFormatContext.pb:=FMemoryIO;
  FFormatContext.flags:=FFormatContext.flags OR AVFMT_FLAG_CUSTOM_IO;
  FFormatContext.interrupt_callback:=AInterrupt;
  FFormatContext.max_streams:=256;

  // A demuxer must not resolve references outside the captured input.
  Result:=av_dict_set(@AOptions, 'protocol_whitelist', '', 0);
  if Result >= 0 then
    Result:=avformat_open_input(@FFormatContext, nil, nil, @AOptions);

  if Result >= 0 then
    Result:=TFFmpegApi.FindStreamInfo(FFormatContext);

  if (Result >= 0) AND ASelectStream then
  begin
    Result:=av_find_best_stream(FFormatContext, AMediaType, -1, -1, @FCodec, 0);
    if Result >= 0 then
      FStreamIndex:=Result;
  end;

  if Result < 0 then
    Close
  else
    Result:=0;
end;

function TFFmpegInput.OpenFile(const AFilename: String; var AOptions: PAVDictionary; const AInterrupt: TAVIOInterruptCB; AMediaType: TAVMediaType): Integer;
begin
  Result:=OpenFileInput(AFilename, AOptions, AInterrupt, AMediaType, True);
end;

function TFFmpegInput.ProbeFile(const AFilename: String; var AOptions: PAVDictionary; const AInterrupt: TAVIOInterruptCB): Integer;
begin
  Result:=OpenFileInput(AFilename, AOptions, AInterrupt, AVMEDIA_TYPE_UNKNOWN, False);
end;

function TFFmpegInput.OpenFileInput(const AFilename: String; var AOptions: PAVDictionary; const AInterrupt: TAVIOInterruptCB;
  AMediaType: TAVMediaType; ASelectStream: Boolean): Integer;
var
  Filename: UTF8String;
begin
  Close;
  Result:=AVERROR_ENOENT;
  if NOT FileExists(AFilename) then
    Exit;

  Filename:=StringToUTF8String(ExpandFileName(AFilename));

  FFormatContext:=avformat_alloc_context;
  if NOT Assigned(FFormatContext) then
    Exit(AVERROR_ENOMEM);

  FFormatContext.interrupt_callback:=AInterrupt;
  FFormatContext.max_streams:=256;

  Result:=av_dict_set(@AOptions, 'protocol_whitelist', 'file', 0);
  if Result >= 0 then
    Result:=avio_open2(@FFileIO, PAnsiChar(Filename), AVIO_FLAG_READ, @FFormatContext.interrupt_callback, @AOptions);
  if Result >= 0 then
  begin
    FFormatContext.pb:=FFileIO;
    FFormatContext.flags:=FFormatContext.flags OR AVFMT_FLAG_CUSTOM_IO;

    // avio_open2 may consume its options; retain the same protocol restriction
    // at the demuxer boundary for any secondary I/O it attempts.
    Result:=av_dict_set(@AOptions, 'protocol_whitelist', 'file', 0);
    if Result >= 0 then
      Result:=avformat_open_input(@FFormatContext, nil, nil, @AOptions);
  end;

  if Result >= 0 then
    Result:=TFFmpegApi.FindStreamInfo(FFormatContext);

  if (Result >= 0) AND ASelectStream then
  begin
    Result:=av_find_best_stream(FFormatContext, AMediaType, -1, -1, @FCodec, 0);
    if Result >= 0 then
      FStreamIndex:=Result;
  end;

  if Result < 0 then
    Close
  else
    Result:=0;
end;

function TFFmpegInput.Open(const URL: String; var Options: PAVDictionary; MediaType: TAVMediaType): Integer;
begin
  Close;

  Result:=TFFmpegApi.OpenInput(FFormatContext, StringToUTF8String(URL), Options);
  if Result >= 0 then
    Result:=TFFmpegApi.FindStreamInfo(FFormatContext);

  if Result >= 0 then
  begin
    Result:=av_find_best_stream(FFormatContext, MediaType, -1, -1, @FCodec, 0);
    if Result >= 0 then
      FStreamIndex:=Result;
  end;

  if Result < 0 then
    Close
  else
    Result:=0;
end;

function TFFmpegInput.ProbeURL(const AURL: String; var AOptions: PAVDictionary; const AInterrupt: TAVIOInterruptCB;
  const AProtocols: String): Integer;
var
  URL, Protocols, Verify: UTF8String;
  Entry: PAVDictionaryEntry;
begin
  Result:=AVERROR_EINVAL;
  Close;
  if (AURL = '') OR (AProtocols = '') OR (Pos(#0, AURL) > 0) OR (Pos(#0, AProtocols) > 0) then
    Exit;
  Entry:=av_dict_get(AOptions, 'tls_verify', nil, 0);
  if Assigned(Entry) AND (String(Entry.value) <> '0') AND (String(Entry.value) <> '1') then
    Exit;
  Verify:='1';
  if Assigned(Entry) then
    Verify:=UTF8String(Entry.value);
  URL:=StringToUTF8String(AURL);
  Protocols:=StringToUTF8String(AProtocols);
  FFormatContext:=avformat_alloc_context;
  if NOT Assigned(FFormatContext) then
    Exit(AVERROR_ENOMEM);
  FFormatContext.interrupt_callback:=AInterrupt;
  FFormatContext.max_streams:=256;
  Result:=av_dict_set(@AOptions, 'protocol_whitelist', PAnsiChar(Protocols), 0);
  if Result >= 0 then
  begin
    // Canonicalize the policy key before native AVOption matching (case-sensitive).
    av_dict_set(@AOptions, 'tls_verify', nil, 0);
    Result:=av_dict_set(@AOptions, 'tls_verify', PAnsiChar(Verify), 0);
  end;
  if Result >= 0 then
    Result:=avformat_open_input(@FFormatContext, PAnsiChar(URL), nil, @AOptions);
  // HTTP retains options for a possible HTTPS redirect. Plain HTTP may leave
  // this validated policy option unconsumed; it is owned/consumed by this wrapper.
  av_dict_set(@AOptions, 'tls_verify', nil, 0);
  if Result >= 0 then
    Result:=TFFmpegApi.FindStreamInfo(FFormatContext);
  if Result < 0 then
    Close
  else
    Result:=0;
end;

function InterruptInput(AOpaque: Pointer): Integer; cdecl;
begin
  Result:=1;
  try
    Result:=Ord(TFFmpegInput(AOpaque).Interrupted);
  except
    // Exceptions must never cross FFmpeg's C callback boundary.
  end;
end;

function TFFmpegInput.Interrupted: Boolean;
begin
  // Silence only counts once something has arrived.
  if Assigned(FWatch) AND NOT FEnded then
    if FOpening then
      FEnded:=FWatch.Ends(0)
    else
      FEnded:=FWatch.Ends(FWatch.Clock - FLastPacket);
  Result:=FEnded OR (Assigned(FInterrupt.callback) AND (FInterrupt.callback(FInterrupt.opaque) <> 0));
end;

function TFFmpegInput.ProbeLive(const AURL: String; var AOptions: PAVDictionary; const AInterrupt: TAVIOInterruptCB;
  const AProtocols: String; ALive: Boolean; AWatch: TInputWatch): Integer;
var
  Bridge: TAVIOInterruptCB;
begin
  Close;
  FInterrupt:=AInterrupt;
  FWatch:=AWatch;
  FLastPacket:=AWatch.Clock;
  FOpening:=True;
  Bridge.callback:=InterruptInput;
  Bridge.opaque:=Self;
  // Closing keeps the watch meanwhile; it can also stop the opening.
  FKeepWatch:=True;
  Result:=ProbeURL(AURL, AOptions, Bridge, AProtocols);
  FKeepWatch:=False;
  av_dict_set(@AOptions, 'protocol_whitelist', nil, 0);
  FLastPacket:=FWatch.Clock;
  FLive:=ALive;
  if (Result >= 0) AND ALive AND NOT FWatch.KeepAllPackets then
    Result:=FindLiveStart;
  FOpening:=False;
end;

function TFFmpegInput.PacketTime(APacket: PAVPacket; ATicks: Int64): Int64;
var
  Microseconds: TAVRational;
begin
  Result:=ATicks;
  if ATicks = AV_NOPTS_VALUE then
    Exit;
  Microseconds.num:=1;
  Microseconds.den:=1000000;
  Result:=av_rescale_q(ATicks, PPtrIdx(FFormatContext.streams, APacket.stream_index).time_base, Microseconds);
end;

// Nothing before the first keyframe can be decoded, and sound alone would only
// make the output begin with a hole in the picture.
function TFFmpegInput.FindLiveStart: Integer;
const
  MAX_HELD = 4096;
var
  Packet: PAVPacket;
  Stream: PAVStream;
  Microseconds: TAVRational;
  I, Kept: Integer;
  HasVideo: Boolean;
  Time: Int64;
begin
  HasVideo:=False;
  for I:=0 to Integer(FFormatContext.nb_streams) - 1 do
  begin
    Stream:=PPtrIdx(FFormatContext.streams, I);
    HasVideo:=HasVideo OR ((Stream.codecpar.codec_type = AVMEDIA_TYPE_VIDEO) AND
      ((Stream.disposition AND AV_DISPOSITION_ATTACHED_PIC) = 0));
  end;
  Result:=0;
  if NOT HasVideo then
    Exit;
  repeat
    Packet:=av_packet_alloc;
    if NOT Assigned(Packet) then
      Exit(AVERROR_ENOMEM);
    repeat
      Result:=TFFmpegApi.ReadFrame(FFormatContext, Packet);
    until Result <> AVERROR_EAGAIN;
    if Result < 0 then
    begin
      av_packet_free(@Packet);
      Exit;
    end;
    Stream:=PPtrIdx(FFormatContext.streams, Packet.stream_index);
    if (Stream.codecpar.codec_type = AVMEDIA_TYPE_VIDEO) AND
      (((Packet.flags AND AV_PKT_FLAG_KEY) = 0) OR (Packet.pts = AV_NOPTS_VALUE)) then
    begin
      av_packet_free(@Packet);
      Continue;
    end;
    if Length(FHeld) = MAX_HELD then
    begin
      av_packet_free(@FHeld[0]);
      for I:=1 to MAX_HELD - 1 do
        FHeld[I - 1]:=FHeld[I];
    end else
      SetLength(FHeld, Length(FHeld) + 1);
    FHeld[High(FHeld)]:=Packet;
    if Stream.codecpar.codec_type = AVMEDIA_TYPE_VIDEO then
      FLiveStart:=PacketTime(Packet, Packet.pts);
  until FLiveStart <> AV_NOPTS_VALUE;
  // Sound may precede its picture in the stream.
  Kept:=0;
  for I:=0 to Length(FHeld) - 1 do
  begin
    Time:=PacketTime(FHeld[I], FHeld[I].pts);
    if (Time <> AV_NOPTS_VALUE) AND (Time < FLiveStart) then
      av_packet_free(@FHeld[I])
    else
    begin
      FHeld[Kept]:=FHeld[I];
      Inc(Kept);
    end;
  end;
  SetLength(FHeld, Kept);
  SetLength(FReached, FFormatContext.nb_streams);
  FFormatContext.start_time:=FLiveStart;
  Microseconds.num:=1;
  Microseconds.den:=1000000;
  for I:=0 to Integer(FFormatContext.nb_streams) - 1 do
  begin
    Stream:=PPtrIdx(FFormatContext.streams, I);
    if Stream.start_time <> AV_NOPTS_VALUE then
      Stream.start_time:=av_rescale_q(FLiveStart, Microseconds, Stream.time_base);
  end;
  Result:=0;
end;

function TFFmpegInput.EndLive(ACode: Integer): Integer;
begin
  FEnded:=True;
  if NOT FAnnounced then
    FWatch.Closed(ACode);
  FAnnounced:=True;
  Result:=AVERROR_EOF;
end;

function TFFmpegInput.ReadLive(APacket: PAVPacket): Integer;
var
  I: Integer;
  Time: Int64;
begin
  if Length(FHeld) > 0 then
  begin
    av_packet_move_ref(APacket, FHeld[0]);
    av_packet_free(@FHeld[0]);
    for I:=1 to Length(FHeld) - 1 do
      FHeld[I - 1]:=FHeld[I];
    SetLength(FHeld, Length(FHeld) - 1);
    Exit(0);
  end;
  // Time that the application spent elsewhere is no silence.
  if NOT FWaiting then
    FLastPacket:=FWatch.Clock;
  FWaiting:=False;
  while True do
  begin
    if FEnded OR (Interrupted AND FEnded) then
      Exit(EndLive(0));
    Result:=TFFmpegApi.ReadFrame(FFormatContext, APacket);
    if FEnded then
    begin
      // An interrupted read can still release one complete parser packet.
      // Let the next read announce the end after that packet is delivered.
      if FWatch.KeepAllPackets AND (Result >= 0) then
        Exit;
      if Result >= 0 then
        av_packet_unref(APacket);
      Exit(EndLive(0));
    end;
    if Result < 0 then
    begin
      FWaiting:=Result = AVERROR_EAGAIN;
      // Hanging up is how a sender finishes; what arrived so far is complete.
      if FLive AND NOT FWaiting AND (Result <> AVERROR_EOF) AND (Result <> AVERROR_INVALIDDATA) AND NOT Interrupted then
        Result:=EndLive(Result);
      Exit;
    end;
    FLastPacket:=FWatch.Clock;
    I:=APacket.stream_index;
    if (I >= Length(FReached)) OR FReached[I] then
      Exit;
    // Pictures displayed before the first keyframe need earlier ones.
    Time:=PacketTime(APacket, APacket.dts);
    FReached[I]:=(Time <> AV_NOPTS_VALUE) AND (Time >= FLiveStart);
    Time:=PacketTime(APacket, APacket.pts);
    if (Time = AV_NOPTS_VALUE) OR (Time >= FLiveStart) then
      Exit;
    av_packet_unref(APacket);
  end;
end;

function TFFmpegInput.ProbeDevice(const ADeviceName, AFormatName: String; var AOptions: PAVDictionary;
  const AInterrupt: TAVIOInterruptCB): Integer;
var
  DeviceName, FormatName: UTF8String;
  InputFormat: PAVInputFormat;
begin
  Result:=AVERROR_EINVAL;
  Close;
  if (ADeviceName = '') OR (AFormatName = '') OR (Pos(#0, ADeviceName) > 0) OR (Pos(#0, AFormatName) > 0) then
    Exit;
  DeviceName:=StringToUTF8String(ADeviceName);
  FormatName:=StringToUTF8String(AFormatName);
  InputFormat:=av_find_input_format(PAnsiChar(FormatName));
  if NOT Assigned(InputFormat) then
    Exit(AVERROR_ENOSYS);
  FFormatContext:=avformat_alloc_context;
  if NOT Assigned(FFormatContext) then
    Exit(AVERROR_ENOMEM);
  FFormatContext.interrupt_callback:=AInterrupt;
  FFormatContext.max_streams:=2;
  FFormatContext.flags:=FFormatContext.flags OR AVFMT_FLAG_NONBLOCK;
  Result:=avformat_open_input(@FFormatContext, PAnsiChar(DeviceName), InputFormat, @AOptions);
  if Result >= 0 then
  begin
    FFormatContext.flags:=FFormatContext.flags OR AVFMT_FLAG_NONBLOCK;
    Result:=TFFmpegApi.FindStreamInfo(FFormatContext);
  end;
  if Result < 0 then
    Close
  else
    Result:=0;
end;

function TFFmpegInput.ReadPacket(Packet: PAVPacket): Integer;
begin
  if NOT Assigned(FFormatContext) then
    Exit(AVERROR_EINVAL);

  if Assigned(FWatch) then
    Exit(ReadLive(Packet));
  Result:=TFFmpegApi.ReadFrame(FFormatContext, Packet);
end;

function TFFmpegInput.SelectedStream: PAVStream;
begin
  if Assigned(FFormatContext) AND (FStreamIndex >= 0) then
    Result:=PPtrIdx(FFormatContext^.streams, FStreamIndex)
  else
    Result:=nil;
end;

function TFFmpegInput.CodecParameters: PAVCodecParameters;
var
  Stream: PAVStream;
begin
  Stream:=SelectedStream;
  if Assigned(Stream) then
    Result:=Stream^.codecpar
  else
    Result:=nil;
end;

end.
