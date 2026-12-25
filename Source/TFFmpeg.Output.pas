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
  // Decides when packets are sent and what happens to a broken connection. Times
  // are decode times in microseconds. Methods may wait or raise.
  TOutputConnection = class
  public
    procedure Pace(ATime: Int64); virtual; abstract;
    // False fails the output; otherwise packets are dropped until it is restored.
    function Lost(ACode: Integer): Boolean; virtual; abstract;
    // Whether to try again now.
    function WantsAttempt: Boolean; virtual; abstract;
    // Receives the result of an attempt; False gives up.
    function Attempted(ACode: Integer): Boolean; virtual; abstract;
    // Whether a packet belongs to the time of the outage.
    function Outdated(ATime: Int64): Boolean; virtual; abstract;
  end;

  TFFmpegOutput = class;

  // Passes tracks and packets on to other outputs instead of writing. Methods may
  // wait or raise.
  TOutputSplitter = class
  public
    // Takes the options it uses out of AOptions.
    procedure Open(ATemplate: TFFmpegOutput; var AOptions: PAVDictionary); virtual; abstract;
    // Borrows the packet; timestamps are those given to WritePacket.
    procedure Write(APacket: PAVPacket; AStreamIndex: Integer); virtual; abstract;
    procedure Finish; virtual; abstract;
    function Online: Boolean; virtual; abstract;
  end;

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
    FConnection: TOutputConnection;
    FSplitter: TOutputSplitter;
    FGlobalHeader: Boolean;
    FLateStart: Boolean;
    // Unopened copy of the output to start over from, and the header's options.
    FTemplate: PAVFormatContext;
    FHeaderOptions: PAVDictionary;
    FOffline: Boolean;
    FLostCode: Integer;
    // Streams that have not sent anything since the connection was restored.
    FWaiting: Array of Boolean;
    FShift: Int64;
    FShiftKnown: Boolean;
    FCustomIO: PAVIOContext;
    FStreamError: String;
    function GetRequiresGlobalHeader: Boolean;
    procedure KeepTag(AStream: PAVStream; ASource: PAVCodecParameters);
    function AllocateNamed(const AMuxerName, AURL: String): Integer;
    function OpenIO(const AInterrupt: TAVIOInterruptCB): Integer;
    function CloseIO: Integer;
    function CloneContext(ASource: PAVFormatContext; out AClone: PAVFormatContext): Integer;
    function CopyStreams(ASource, ATarget: PAVFormatContext; AKeepTags: Boolean): Integer;
    function GetOffline: Boolean;
    procedure DropContext;
    function Reconnect: Integer;
    function Restore: Integer;
    function Resumes(APacket: PAVPacket; AStreamIndex: Integer; ATime: Int64): Boolean;
  public
    destructor Destroy; override;
    function Allocate(const AMuxerName, AFilename: String): Integer;
    // Writes to application code instead of a file. Retained until Close.
    function AllocateStream(const AMuxerName: String; const AStream: IMediaOutputStream): Integer;
    // Permits network protocols; the caller validates the address.
    function AllocateURL(const AMuxerName, AURL: String): Integer;
    // Only collects tracks for the splitter.
    function AllocateTemplate(const AMuxerName: String): Integer;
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
    // Takes over every track, program and tag of another output before its header.
    function CopyTracks(ASource: TFFmpegOutput): Integer;
    // Leaves out everything up to the next keyframe, for network output.
    procedure SkipToKeyframe;
    // Borrows APacket. Retains/rescales a private reference, preserving caller data,
    // PTS and DTS. Native interleaving consumes only the private packet reference.
    function WritePacket(APacket: PAVPacket; AStreamIndex: Integer): Integer;
    // Optional; Finish does it otherwise. Also hands buffered data to the protocol.
    function WriteTrailer: Integer;
    function Finish: Integer;
    procedure Close;
    // Borrowed; for network output. Survives Allocate.
    property Connection: TOutputConnection read FConnection write FConnection;
    // The connection is lost and packets are being dropped.
    property Offline: Boolean read GetOffline;
    // The header may fail to be sent; the connection is then lost from the start.
    property LateStart: Boolean read FLateStart write FLateStart;
    // Borrowed. Survives Allocate.
    property Splitter: TOutputSplitter read FSplitter write FSplitter;
    // Demands codec headers outside the packets whatever the container; until Close.
    property GlobalHeader: Boolean read FGlobalHeader write FGlobalHeader;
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
  libavutil_opt,
  TFFmpeg.Utils;

destructor TFFmpegOutput.Destroy;
begin
  Close;
  inherited Destroy;
end;

procedure TFFmpegOutput.Close;
begin
  DropContext;
  avformat_free_context(FTemplate);
  FTemplate:=nil;
  av_dict_free(@FHeaderOptions);
  FOffline:=False;
  FGlobalHeader:=False;
  FShiftKnown:=False;
  FWaiting:=nil;
  FShift:=0;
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

procedure TFFmpegOutput.DropContext;
begin
  if NOT Assigned(FFormatContext) then
    Exit;
  CloseIO;
  avformat_free_context(FFormatContext);
  FFormatContext:=nil;
end;

function TFFmpegOutput.GetRequiresGlobalHeader: Boolean;
begin
  Result:=FGlobalHeader;
  if Assigned(FFormatContext) AND Assigned(FFormatContext.oformat) then
    Result:=Result OR ((FFormatContext.oformat.flags AND AVFMT_GLOBALHEADER) <> 0);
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

function TFFmpegOutput.AllocateTemplate(const AMuxerName: String): Integer;
begin
  Close;
  Result:=AllocateNamed(AMuxerName, 'destinations');
end;

function TFFmpegOutput.GetOffline: Boolean;
begin
  if Assigned(FSplitter) then
    Exit(NOT FSplitter.Online);
  Result:=FOffline;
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
  if Assigned(FSplitter) then
  begin
    FFailed:=True;
    FFormatContext.interrupt_callback:=AInterrupt;
    FSplitter.Open(Self, AOptions);
    FFailed:=False;
    FHeaderWritten:=True;
    Exit(0);
  end;
  if Assigned(FConnection) then
  begin
    // Writing the header may change the streams, so copy them before.
    Result:=CloneContext(FFormatContext, FTemplate);
    if Result >= 0 then
      Result:=av_dict_copy(@FHeaderOptions, AOptions, 0);
    if Result < 0 then
    begin
      FFailed:=True;
      Exit;
    end;
  end;
  Result:=OpenIO(AInterrupt);
  if Result >= 0 then
    Result:=avformat_write_header(FFormatContext, @AOptions);
  if (Result >= 0) AND Assigned(FFormatContext.pb) AND (FFormatContext.pb.error < 0) then
    Result:=FFormatContext.pb.error;
  if (Result < 0) AND (Result <> AVERROR_OPTION_NOT_FOUND) AND FLateStart AND Assigned(FConnection) then
  begin
    FLostCode:=Result;
    if FConnection.Lost(Result) then
    begin
      CloseIO;
      FOffline:=True;
      Result:=0;
    end;
  end;
  FHeaderWritten:=Result >= 0;
  FFailed:=Result < 0;
end;

function TFFmpegOutput.CloneContext(ASource: PAVFormatContext; out AClone: PAVFormatContext): Integer;
begin
  AClone:=nil;
  Result:=avformat_alloc_output_context2(@AClone, ASource.oformat, nil, PAnsiChar(FFilename));
  if Result < 0 then
    Exit;
  try
    AClone.max_delay:=ASource.max_delay;
    AClone.max_interleave_delta:=ASource.max_interleave_delta;
    AClone.avoid_negative_ts:=ASource.avoid_negative_ts;
    AClone.flags:=ASource.flags;
    if Assigned(ASource.priv_data) then
      Result:=av_opt_copy(AClone.priv_data, ASource.priv_data);
    if Result >= 0 then
      Result:=CopyStreams(ASource, AClone, True);
  finally
    if Result < 0 then
    begin
      avformat_free_context(AClone);
      AClone:=nil;
    end;
  end;
end;

function TFFmpegOutput.CopyStreams(ASource, ATarget: PAVFormatContext; AKeepTags: Boolean): Integer;
var
  Source, Stream: PAVStream;
  FromProgram, ToProgram: PAVProgram;
  I, J: Integer;
begin
  Result:=av_dict_copy(@ATarget.metadata, ASource.metadata, 0);
  for I:=0 to Integer(ASource.nb_streams) - 1 do
  begin
    if Result < 0 then
      Exit;
    Source:=PPtrIdx(ASource.streams, I);
    Stream:=avformat_new_stream(ATarget, nil);
    if NOT Assigned(Stream) then
      Exit(AVERROR_ENOMEM);
    Stream.id:=Source.id;
    Stream.time_base:=Source.time_base;
    Stream.avg_frame_rate:=Source.avg_frame_rate;
    Stream.r_frame_rate:=Source.r_frame_rate;
    Stream.sample_aspect_ratio:=Source.sample_aspect_ratio;
    Stream.disposition:=Source.disposition;
    Result:=avcodec_parameters_copy(Stream.codecpar, Source.codecpar);
    if (Result >= 0) AND NOT AKeepTags then
      KeepTag(Stream, Source.codecpar);
    if Result >= 0 then
      Result:=av_dict_copy(@Stream.metadata, Source.metadata, 0);
  end;
  for I:=0 to Integer(ASource.nb_programs) - 1 do
  begin
    if Result < 0 then
      Exit;
    FromProgram:=PPAVProgram(NativeUInt(ASource.programs) + NativeUInt(I) * SizeOf(Pointer))^;
    ToProgram:=av_new_program(ATarget, FromProgram.id);
    if NOT Assigned(ToProgram) then
      Exit(AVERROR_ENOMEM);
    ToProgram.program_num:=FromProgram.program_num;
    ToProgram.pmt_pid:=FromProgram.pmt_pid;
    ToProgram.pcr_pid:=FromProgram.pcr_pid;
    ToProgram.pmt_version:=FromProgram.pmt_version;
    Result:=av_dict_copy(@ToProgram.metadata, FromProgram.metadata, 0);
    for J:=0 to FromProgram.nb_stream_indexes - 1 do
      if Result >= 0 then
        Result:=av_program_add_stream_index2(ATarget, FromProgram.id,
          PCardinal(NativeUInt(FromProgram.stream_index) + NativeUInt(J) * SizeOf(Cardinal))^);
  end;
end;

function TFFmpegOutput.CopyTracks(ASource: TFFmpegOutput): Integer;
begin
  Result:=AVERROR_EINVAL;
  if NOT Assigned(FFormatContext) OR (FFormatContext.nb_streams > 0) OR FHeaderWritten OR FFailed then
    Exit;
  FFormatContext.avoid_negative_ts:=ASource.FFormatContext.avoid_negative_ts;
  FEncoderTimeBases:=Copy(ASource.FEncoderTimeBases);
  Result:=CopyStreams(ASource.FFormatContext, FFormatContext, False);
  FFailed:=Result < 0;
end;

procedure TFFmpegOutput.SkipToKeyframe;
var
  I: Integer;
begin
  // Nothing was sent yet on this connection.
  if (Length(FWaiting) > 0) AND NOT FShiftKnown then
    Exit;
  FShiftKnown:=True;
  SetLength(FWaiting, Length(FEncoderTimeBases));
  for I:=0 to Length(FWaiting) - 1 do
    FWaiting[I]:=True;
end;

function TFFmpegOutput.Reconnect: Integer;
var
  Fresh: PAVFormatContext;
  Interrupt: TAVIOInterruptCB;
  Options: PAVDictionary;
  I: Integer;
begin
  Interrupt:=FFormatContext.interrupt_callback;
  // Callers rely on a context at any time.
  Result:=CloneContext(FTemplate, Fresh);
  if Result < 0 then
    Exit;
  DropContext;
  FFormatContext:=Fresh;
  Options:=nil;
  try
    Result:=av_dict_copy(@Options, FHeaderOptions, 0);
    if Result >= 0 then
      Result:=OpenIO(Interrupt);
    if Result >= 0 then
      Result:=avformat_write_header(FFormatContext, @Options);
    if (Result >= 0) AND (FFormatContext.pb.error < 0) then
      Result:=FFormatContext.pb.error;
  finally
    av_dict_free(@Options);
  end;
  if Result < 0 then
  begin
    CloseIO;
    Exit;
  end;
  FOffline:=False;
  FShiftKnown:=False;
  SetLength(FWaiting, Length(FEncoderTimeBases));
  for I:=0 to Length(FWaiting) - 1 do
    FWaiting[I]:=True;
end;

// Result is negative once the connection is given up.
function TFFmpegOutput.Restore: Integer;
begin
  while FOffline AND FConnection.WantsAttempt do
    if NOT FConnection.Attempted(Reconnect) then
    begin
      FFailed:=True;
      Exit(FLostCode);
    end;
  Result:=0;
end;

// A receiver can only begin with a keyframe, and its time starts at zero again.
function TFFmpegOutput.Resumes(APacket: PAVPacket; AStreamIndex: Integer; ATime: Int64): Boolean;
var
  I: Integer;
  HasVideo: Boolean;
begin
  Result:=(Length(FWaiting) = 0) OR NOT FWaiting[AStreamIndex];
  if Result OR (ATime = AV_NOPTS_VALUE) OR FConnection.Outdated(ATime) then
    Exit;
  if PPtrIdx(FFormatContext.streams, AStreamIndex).codecpar.codec_type = AVMEDIA_TYPE_VIDEO then
  begin
    if (APacket.flags AND AV_PKT_FLAG_KEY) = 0 then
      Exit;
  end else
  if NOT FShiftKnown then
  begin
    HasVideo:=False;
    for I:=0 to Length(FWaiting) - 1 do
      HasVideo:=HasVideo OR (PPtrIdx(FFormatContext.streams, I).codecpar.codec_type = AVMEDIA_TYPE_VIDEO);
    if HasVideo then
      Exit;
  end;
  if NOT FShiftKnown then
  begin
    FShift:=ATime;
    FShiftKnown:=True;
  end;
  Result:=ATime >= FShift;
  FWaiting[AStreamIndex]:=NOT Result;
end;

function TFFmpegOutput.WritePacket(APacket: PAVPacket; AStreamIndex: Integer): Integer;
var
  Microseconds: TAVRational;
  Time, Shift: Int64;
  Stream: PAVStream;
begin
  Result:=AVERROR_EINVAL;
  if NOT FHeaderWritten OR FFinished OR FFailed OR NOT Assigned(FFormatContext) OR NOT Assigned(APacket) OR
    (AStreamIndex < 0) OR (AStreamIndex >= Length(FEncoderTimeBases)) then
    Exit;
  Microseconds.num:=1;
  Microseconds.den:=1000000;
  if Assigned(FConnection) then
  begin
    Time:=AV_NOPTS_VALUE;
    if APacket.dts <> AV_NOPTS_VALUE then
    begin
      Time:=av_rescale_q(APacket.dts, FEncoderTimeBases[AStreamIndex], Microseconds);
      FConnection.Pace(Time);
    end;
    if Assigned(FSplitter) then
    begin
      FSplitter.Write(APacket, AStreamIndex);
      Exit(0);
    end;
    Result:=Restore;
    if (Result < 0) OR FOffline OR NOT Resumes(APacket, AStreamIndex, Time) then
      Exit;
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
    if FShift <> 0 then
    begin
      Shift:=av_rescale_q(FShift, Microseconds, FEncoderTimeBases[AStreamIndex]);
      if FPacket.pts <> AV_NOPTS_VALUE then
        Dec(FPacket.pts, Shift);
      if FPacket.dts <> AV_NOPTS_VALUE then
        Dec(FPacket.dts, Shift);
    end;
    av_packet_rescale_ts(FPacket, FEncoderTimeBases[AStreamIndex], Stream.time_base);
    Result:=av_interleaved_write_frame(FFormatContext, FPacket);
    if (Result >= 0) AND Assigned(FFormatContext.pb) AND (FFormatContext.pb.error < 0) then
      Result:=FFormatContext.pb.error;
    if Result < 0 then
    begin
      // Without an error of its own the connection is fine and the packet is not.
      FLostCode:=Result;
      if Assigned(FConnection) AND Assigned(FFormatContext.pb) AND (FFormatContext.pb.error < 0) AND FConnection.Lost(Result) then
      begin
        CloseIO;
        FOffline:=True;
        Result:=0;
      end else
        FFailed:=True;
    end;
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
  if Assigned(FSplitter) then
  begin
    FSplitter.Finish;
    FTrailerWritten:=True;
    Exit(0);
  end;
  if FOffline then
  begin
    FFailed:=True;
    Exit(FLostCode);
  end;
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
