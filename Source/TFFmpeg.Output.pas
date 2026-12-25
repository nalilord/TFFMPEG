unit TFFmpeg.Output;

interface

uses
{$IFDEF FPC}
  SysUtils,
  Classes,
{$ELSE}
  System.SysUtils,
  System.Classes,
{$ENDIF}
  libavcodec,
  libavcodec_codec_par,
  libavcodec_packet,
  libavformat,
  libavformat_avio,
  libavutil_dict,
  libavutil_rational,
  TFFmpeg.Media.Streams;

type
  TOutputPaceEvent = procedure(ATime: Int64) of object;

  // Thread-confined file muxer. Owns format/IO and a reusable packet reference.
  // Context/stream pointers are borrowed. Close/destruction abort without trailer.
  // Callers configure global headers before encoder open, then add opened codecs.
  TFFmpegOutput = class
  private
    FFormatContext: PAVFormatContext;
    FFilename: UTF8String;
    FEncoderTimeBases: Array of TAVRational;
    FPacket: PAVPacket;
    FHeaderWritten: Boolean;
    FFinished: Boolean;
    FTrailerWritten: Boolean;
    FFailed: Boolean;
    FStream: IMediaOutputStream;
    FNetwork: Boolean;
    FProtocolOptions: PAVDictionary;
    FOnPace: TOutputPaceEvent;
    FCustomIO: PAVIOContext;
    FStreamError: String;
    function GetRequiresGlobalHeader: Boolean;
    procedure KeepTag(AStream: PAVStream; ASource: PAVCodecParameters);
    function AllocateNamed(const AMuxerName, AURL: String): Integer;
    function OpenIO(const AInterrupt: TAVIOInterruptCB): Integer;
    function CloseIO: Integer;
  public
    destructor Destroy; override;
    function Allocate(const AMuxerName, AFilename: String): Integer;
    // Writes to application code instead of a file. Retained until Close.
    function AllocateStream(const AMuxerName: String; const AStream: IMediaOutputStream): Integer;
    // Permits network protocols; the caller validates the address.
    function AllocateURL(const AMuxerName, AURL: String): Integer;
    // For the protocol of the address, after AllocateURL. WriteHeader fails if the
    // protocol does not know it.
    function SetProtocolOption(const AKey, AValue: String): Integer;
    function AddStream(ACodecContext: PAVCodecContext; out AStreamIndex: Integer): Integer;
    // Copies codec parameters without an encoder. WritePacket then expects
    // timestamps in ATimeBase, usually ASource.time_base. Borrows the source.
    function AddCopyStream(ASource: PAVStream; const ATimeBase: TAVRational; out AStreamIndex: Integer): Integer;
    // Copies the parameters; the codec tag is kept only where the container knows it.
    function AddTrack(AParameters: PAVCodecParameters; const ATimeBase, AFrameRate: TAVRational; out AStreamIndex: Integer): Integer;
    // AOptions remains caller-owned; native code consumes recognized entries.
    // Interrupt state is borrowed until Close or successful Finish closes IO.
    function WriteHeader(var AOptions: PAVDictionary; const AInterrupt: TAVIOInterruptCB): Integer;
    // Borrows APacket. Retains/rescales a private reference, preserving caller data,
    // PTS and DTS. Native interleaving consumes only the private packet reference.
    function WritePacket(APacket: PAVPacket; AStreamIndex: Integer): Integer;
    // Optional; Finish does it otherwise. Also hands buffered data to the protocol.
    function WriteTrailer: Integer;
    function Finish: Integer;
    procedure Close;
    // Called with every packet's decode time in microseconds before it is written,
    // and may wait or raise. Survives Allocate.
    property OnPace: TOutputPaceEvent read FOnPace write FOnPace;
    property FormatContext: PAVFormatContext read FFormatContext;
    property RequiresGlobalHeader: Boolean read GetRequiresGlobalHeader;
    property HeaderWritten: Boolean read FHeaderWritten;
    property Finished: Boolean read FFinished;
    property Failed: Boolean read FFailed;
    // Text of an exception raised by the application's output stream.
    property StreamError: String read FStreamError;
  end;

implementation

uses
  FFTypes,
  libavutil,
  libavutil_error,
  libavutil_mathematics,
  libavutil_mem,
  TFFmpeg.Utils;

destructor TFFmpegOutput.Destroy;
begin
  Close;
  inherited Destroy;
end;

procedure TFFmpegOutput.Close;
begin
  if Assigned(FFormatContext) then
  begin
    CloseIO;
    avformat_free_context(FFormatContext);
    FFormatContext:=nil;
  end;
  av_packet_free(@FPacket);
  av_dict_free(@FProtocolOptions);
  FStream:=nil;
  FNetwork:=False;
  FStreamError:='';
  FEncoderTimeBases:=nil;
  FFilename:='';
  FHeaderWritten:=False;
  FFinished:=False;
  FTrailerWritten:=False;
  FFailed:=False;
end;

function TFFmpegOutput.GetRequiresGlobalHeader: Boolean;
begin
  Result:=False;
  if Assigned(FFormatContext) AND Assigned(FFormatContext.oformat) then
    Result:=(FFormatContext.oformat.flags AND AVFMT_GLOBALHEADER) <> 0;
end;

function WriteStreamIO(AOpaque: Pointer; const ABuffer: PByte; ASize: Integer): Integer; cdecl;
var
  Output: TFFmpegOutput;
begin
  Result:=AVERROR_EIO;
  // Application code must not raise through native frames.
  try
    Output:=TFFmpegOutput(AOpaque);
    if (ASize > 0) AND Assigned(ABuffer) then
      Output.FStream.Write(ABuffer^, ASize);
    Result:=ASize;
  except
    on E: Exception do
      TFFmpegOutput(AOpaque).FStreamError:=E.Message;
  end;
end;

function SeekStreamIO(AOpaque: Pointer; AOffset: Int64; AWhence: Integer): Int64; cdecl;
var
  Output: TFFmpegOutput;
begin
  Result:=AVERROR_EINVAL;
  try
    Output:=TFFmpegOutput(AOpaque);
    case AWhence AND NOT AVSEEK_FORCE of
      AVSEEK_SIZE: Result:=Output.FStream.Size;
      0: Result:=Output.FStream.Seek(AOffset, soBeginning);
      1: Result:=Output.FStream.Seek(AOffset, soCurrent);
      2: Result:=Output.FStream.Seek(AOffset, soEnd);
    end;
  except
    on E: Exception do
      TFFmpegOutput(AOpaque).FStreamError:=E.Message;
  end;
end;

function TFFmpegOutput.Allocate(const AMuxerName, AFilename: String): Integer;
begin
  Close;
  Result:=AVERROR_EINVAL;
  if (AFilename = '') OR (Pos(#0, AFilename) > 0) then
    Exit;
  Result:=AllocateNamed(AMuxerName, ExpandFileName(AFilename));
end;

function TFFmpegOutput.AllocateStream(const AMuxerName: String; const AStream: IMediaOutputStream): Integer;
begin
  Close;
  Result:=AVERROR_EINVAL;
  if NOT Assigned(AStream) then
    Exit;
  Result:=AllocateNamed(AMuxerName, 'stream');
  if Result >= 0 then
    FStream:=AStream;
end;

function TFFmpegOutput.AllocateURL(const AMuxerName, AURL: String): Integer;
begin
  Close;
  Result:=AVERROR_EINVAL;
  if (AURL = '') OR (Pos(#0, AURL) > 0) then
    Exit;
  Result:=AllocateNamed(AMuxerName, AURL);
  FNetwork:=Result >= 0;
end;

function TFFmpegOutput.SetProtocolOption(const AKey, AValue: String): Integer;
var
  Key, Value: UTF8String;
begin
  Result:=AVERROR_EINVAL;
  if NOT FNetwork OR FHeaderWritten OR (AKey = '') OR (Pos(#0, AKey + AValue) > 0) then
    Exit;
  Key:=StringToUTF8String(AKey);
  Value:=StringToUTF8String(AValue);
  Result:=av_dict_set(@FProtocolOptions, PAnsiChar(Key), PAnsiChar(Value), 0);
end;

function TFFmpegOutput.AllocateNamed(const AMuxerName, AURL: String): Integer;
var
  Name: UTF8String;
begin
  Result:=AVERROR_EINVAL;
  if (AMuxerName = '') OR (Pos(#0, AMuxerName) > 0) then
    Exit;
  Name:=StringToUTF8String(AMuxerName);
  FFilename:=StringToUTF8String(AURL);
  Result:=avformat_alloc_output_context2(@FFormatContext, nil, PAnsiChar(Name), PAnsiChar(FFilename));
  if (Result >= 0) AND NOT Assigned(FFormatContext) then
    Result:=AVERROR_ENOMEM;
  if Result >= 0 then
    if NOT Assigned(FFormatContext.oformat) OR ((FFormatContext.oformat.flags AND AVFMT_NOFILE) <> 0) then
      Result:=AVERROR_EINVAL;
  if Result >= 0 then
  begin
    // Bound interleaving by media time instead of waiting indefinitely for a
    // shorter stream. High-level writers separately bound samples and packets.
    FFormatContext.max_interleave_delta:=1000000;
    FPacket:=av_packet_alloc;
    if NOT Assigned(FPacket) then
      Result:=AVERROR_ENOMEM;
  end;
  if Result < 0 then
    Close;
end;

function TFFmpegOutput.AddStream(ACodecContext: PAVCodecContext; out AStreamIndex: Integer): Integer;
var
  Stream: PAVStream;
begin
  Result:=AVERROR_EINVAL;
  AStreamIndex:=-1;
  if NOT Assigned(FFormatContext) OR NOT Assigned(ACodecContext) OR FHeaderWritten OR FFinished OR FFailed OR
    (ACodecContext.time_base.num <= 0) OR (ACodecContext.time_base.den <= 0) OR (FFormatContext.nb_streams >= 256) then
    Exit;
  if avformat_query_codec(FFormatContext.oformat, ACodecContext.codec_id, 0) = 0 then
    Exit;
  Stream:=avformat_new_stream(FFormatContext, nil);
  if NOT Assigned(Stream) then
    Exit(AVERROR_ENOMEM);
  Result:=avcodec_parameters_from_context(Stream.codecpar, ACodecContext);
  if Result < 0 then
  begin
    FFailed:=True;
    Exit;
  end;
  Stream.time_base:=ACodecContext.time_base;
  Stream.avg_frame_rate:=ACodecContext.framerate;
  SetLength(FEncoderTimeBases, FFormatContext.nb_streams);
  FEncoderTimeBases[Stream.index]:=ACodecContext.time_base;
  AStreamIndex:=Stream.index;
  Result:=0;
end;

procedure TFFmpegOutput.KeepTag(AStream: PAVStream; ASource: PAVCodecParameters);
var
  Tag, OtherTag: Cardinal;
begin
  // Keep the sample-entry tag only where the target container knows it. This
  // distinguishes hvc1 from hev1 in MP4; foreign tags would be rejected.
  Tag:=ASource.codec_tag.tag;
  AStream.codecpar.codec_tag.tag:=0;
  OtherTag:=0;
  if NOT Assigned(FFormatContext.oformat.codec_tag) OR
    (av_codec_get_id(FFormatContext.oformat.codec_tag, Tag) = ASource.codec_id) OR
    (av_codec_get_tag2(FFormatContext.oformat.codec_tag, ASource.codec_id, @OtherTag) = 0) then
    AStream.codecpar.codec_tag.tag:=Tag;
end;

function TFFmpegOutput.AddTrack(AParameters: PAVCodecParameters; const ATimeBase, AFrameRate: TAVRational;
  out AStreamIndex: Integer): Integer;
var
  Stream: PAVStream;
begin
  Result:=AVERROR_EINVAL;
  AStreamIndex:=-1;
  if NOT Assigned(FFormatContext) OR NOT Assigned(AParameters) OR FHeaderWritten OR FFinished OR FFailed OR
    (ATimeBase.num <= 0) OR (ATimeBase.den <= 0) OR (FFormatContext.nb_streams >= 256) then
    Exit;
  Stream:=avformat_new_stream(FFormatContext, nil);
  if NOT Assigned(Stream) then
    Exit(AVERROR_ENOMEM);
  Result:=avcodec_parameters_copy(Stream.codecpar, AParameters);
  if Result < 0 then
  begin
    FFailed:=True;
    Exit;
  end;
  KeepTag(Stream, AParameters);
  Stream.time_base:=ATimeBase;
  Stream.avg_frame_rate:=AFrameRate;
  Stream.sample_aspect_ratio:=AParameters.sample_aspect_ratio;
  SetLength(FEncoderTimeBases, FFormatContext.nb_streams);
  FEncoderTimeBases[Stream.index]:=ATimeBase;
  AStreamIndex:=Stream.index;
  Result:=0;
end;

function TFFmpegOutput.AddCopyStream(ASource: PAVStream; const ATimeBase: TAVRational; out AStreamIndex: Integer): Integer;
var
  Stream: PAVStream;
begin
  Result:=AVERROR_EINVAL;
  AStreamIndex:=-1;
  if NOT Assigned(FFormatContext) OR NOT Assigned(ASource) OR FHeaderWritten OR FFinished OR FFailed OR
    (ATimeBase.num <= 0) OR (ATimeBase.den <= 0) OR (FFormatContext.nb_streams >= 256) then
    Exit;
  Stream:=avformat_new_stream(FFormatContext, nil);
  if NOT Assigned(Stream) then
    Exit(AVERROR_ENOMEM);
  Result:=avcodec_parameters_copy(Stream.codecpar, ASource.codecpar);
  if Result < 0 then
  begin
    FFailed:=True;
    Exit;
  end;
  KeepTag(Stream, ASource.codecpar);
  Stream.time_base:=ATimeBase;
  Stream.avg_frame_rate:=ASource.avg_frame_rate;
  Stream.r_frame_rate:=ASource.r_frame_rate;
  Stream.sample_aspect_ratio:=ASource.sample_aspect_ratio;
  Stream.disposition:=ASource.disposition;
  SetLength(FEncoderTimeBases, FFormatContext.nb_streams);
  FEncoderTimeBases[Stream.index]:=ATimeBase;
  AStreamIndex:=Stream.index;
  Result:=0;
end;

function TFFmpegOutput.OpenIO(const AInterrupt: TAVIOInterruptCB): Integer;
const
  BUFFER_BYTES = 65536;
var
  Options: PAVDictionary;
  Protocols: AnsiString;
  Buffer: PByte;
begin
  FFormatContext.interrupt_callback:=AInterrupt;
  if Assigned(FStream) then
  begin
    Buffer:=av_malloc(BUFFER_BYTES);
    if NOT Assigned(Buffer) then
      Exit(AVERROR_ENOMEM);
    if FStream.Seekable then
      FCustomIO:=avio_alloc_context(Buffer, BUFFER_BYTES, 1, Self, nil, WriteStreamIO, SeekStreamIO)
    else
      FCustomIO:=avio_alloc_context(Buffer, BUFFER_BYTES, 1, Self, nil, WriteStreamIO, nil);
    if NOT Assigned(FCustomIO) then
    begin
      av_free(Buffer);
      Exit(AVERROR_ENOMEM);
    end;
    FFormatContext.pb:=FCustomIO;
    FFormatContext.flags:=FFormatContext.flags OR AVFMT_FLAG_CUSTOM_IO;
    Exit(0);
  end;
  Options:=nil;
  try
    Result:=av_dict_copy(@Options, FProtocolOptions, 0);
    if Result < 0 then
      Exit;
    Protocols:='file';
    if FNetwork then
      Protocols:='udp,rtp,tcp,srt,rtmp,rtmps,http,https,tls,crypto';
    Result:=av_dict_set(@Options, 'protocol_whitelist', PAnsiChar(Protocols), 0);
    if Result >= 0 then
      Result:=avio_open2(@FFormatContext.pb, PAnsiChar(FFilename), AVIO_FLAG_WRITE, @FFormatContext.interrupt_callback, @Options);
    // Some protocols leave the list of permitted ones behind.
    if (Result >= 0) AND (av_dict_set(@Options, 'protocol_whitelist', nil, 0) >= 0) AND (av_dict_count(Options) > 0) then
      Result:=AVERROR_OPTION_NOT_FOUND;
  finally
    av_dict_free(@Options);
  end;
end;

function TFFmpegOutput.CloseIO: Integer;
begin
  Result:=0;
  if Assigned(FCustomIO) then
  begin
    avio_flush(FCustomIO);
    Result:=FCustomIO.error;
    av_freep(@FCustomIO.buffer);
    avio_context_free(@FCustomIO);
    FFormatContext.pb:=nil;
  end else
  if Assigned(FFormatContext) AND Assigned(FFormatContext.pb) then
    Result:=avio_closep(@FFormatContext.pb);
end;

function TFFmpegOutput.WriteHeader(var AOptions: PAVDictionary; const AInterrupt: TAVIOInterruptCB): Integer;
begin
  Result:=AVERROR_EINVAL;
  if NOT Assigned(FFormatContext) OR FHeaderWritten OR FFinished OR FFailed OR (FFormatContext.nb_streams = 0) then
    Exit;
  Result:=OpenIO(AInterrupt);
  if Result >= 0 then
    Result:=avformat_write_header(FFormatContext, @AOptions);
  if (Result >= 0) AND Assigned(FFormatContext.pb) AND (FFormatContext.pb.error < 0) then
    Result:=FFormatContext.pb.error;
  FHeaderWritten:=Result >= 0;
  FFailed:=Result < 0;
end;

function TFFmpegOutput.WritePacket(APacket: PAVPacket; AStreamIndex: Integer): Integer;
var
  Microseconds: TAVRational;
  Stream: PAVStream;
begin
  Result:=AVERROR_EINVAL;
  if NOT FHeaderWritten OR FFinished OR FFailed OR NOT Assigned(FFormatContext) OR NOT Assigned(APacket) OR
    (AStreamIndex < 0) OR (AStreamIndex >= Length(FEncoderTimeBases)) then
    Exit;
  if Assigned(FOnPace) AND (APacket.dts <> AV_NOPTS_VALUE) then
  begin
    Microseconds.num:=1;
    Microseconds.den:=1000000;
    FOnPace(av_rescale_q(APacket.dts, FEncoderTimeBases[AStreamIndex], Microseconds));
  end;
  Stream:=PPtrIdx(FFormatContext.streams, AStreamIndex);
  av_packet_unref(FPacket);
  Result:=av_packet_ref(FPacket, APacket);
  if Result < 0 then
  begin
    FFailed:=True;
    Exit;
  end;
  try
    FPacket.stream_index:=AStreamIndex;
    FPacket.pos:=-1;
    // Header creation may renegotiate stream.time_base. Always read it here;
    // never manufacture DTS from PTS or discard valid encoder delay/reordering.
    av_packet_rescale_ts(FPacket, FEncoderTimeBases[AStreamIndex], Stream.time_base);
    Result:=av_interleaved_write_frame(FFormatContext, FPacket);
    if (Result >= 0) AND Assigned(FFormatContext.pb) AND (FFormatContext.pb.error < 0) then
      Result:=FFormatContext.pb.error;
    if Result < 0 then
      FFailed:=True;
  finally
    av_packet_unref(FPacket);
  end;
end;

function TFFmpegOutput.WriteTrailer: Integer;
begin
  Result:=AVERROR_EINVAL;
  if FTrailerWritten then
    Exit(0);
  if NOT Assigned(FFormatContext) OR NOT FHeaderWritten OR FFailed then
    Exit;
  Result:=av_write_trailer(FFormatContext);
  // It frees the muxer's state even if it fails.
  FTrailerWritten:=True;
  FFailed:=Result < 0;
  if (Result >= 0) AND Assigned(FFormatContext.pb) then
    avio_flush(FFormatContext.pb);
end;

function TFFmpegOutput.Finish: Integer;
var
  IOCode, CloseCode: Integer;
begin
  Result:=AVERROR_EINVAL;
  if FFinished then
    Exit(0);
  if NOT Assigned(FFormatContext) OR NOT FHeaderWritten OR FFailed then
    Exit;
  Result:=WriteTrailer;
  IOCode:=0;
  if Assigned(FFormatContext.pb) then
    IOCode:=FFormatContext.pb.error;
  CloseCode:=CloseIO;
  if (Result >= 0) AND (IOCode < 0) then
    Result:=IOCode;
  if (Result >= 0) AND (CloseCode < 0) then
    Result:=CloseCode;
  FFinished:=Result >= 0;
  FFailed:=Result < 0;
end;

end.
