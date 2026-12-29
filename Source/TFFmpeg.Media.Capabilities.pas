unit TFFmpeg.Media.Capabilities;

interface

uses
  TFFmpeg.Media.Writer;

type
  TMediaCapabilities = class sealed
  public
    // Names are concrete FFmpeg codec implementations, not filename extensions.
    class function HasEncoder(const AName: String): Boolean; static;
    // Encodes a test picture, because an encoder in the build still needs its GPU
    // and driver. Takes a moment once; the answer is kept for the process.
    class function EncoderWorks(ACodec: TMediaVideoCodec; ABackend: TMediaEncoderBackend): Boolean; static;
    // The first of NVENC, AMF and Quick Sync that works, otherwise mebAutomatic.
    class function HardwareBackend(ACodec: TMediaVideoCodec): TMediaEncoderBackend; static;
    class function HasDecoder(const AName: String): Boolean; static;
    // Choose the same file container as a recording destination. Does no I/O.
    class function FileMuxerName(const AFilename: String): String; static;
    class function HasMuxer(const AName: String): Boolean; static;
    class function HasDemuxer(const AName: String): Boolean; static;
    class function HasFilter(const AName: String): Boolean; static;
    // Whether the runtime can send to such addresses, for example srt.
    class function HasOutputProtocol(const AName: String): Boolean; static;
    // Whether the runtime can receive from such addresses.
    class function HasInputProtocol(const AName: String): Boolean; static;
    class function RuntimeVersion: String; static;
  end;

implementation

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  libavcodec_codec,
  libavfilter,
  libavformat,
  libavutil,
  TFFmpeg.Utils,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Internal.Encoder,
  TFFmpeg.Media.Internal.Network;

type
  TEncoderAnswer = (eaUnknown, eaWorks, eaFails);

var
  // Threads may at worst ask twice.
  GAnswers: Array[TMediaVideoCodec, TMediaEncoderBackend] of TEncoderAnswer;

function CapabilityName(const AName: String): UTF8String;
begin
  Result:='';
  if (AName = '') OR (Pos(#0, AName) > 0) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Capability query', 'A nonempty name without NUL is required');
  Result:=StringToUTF8String(AName);
end;

class function TMediaCapabilities.HasEncoder(const AName: String): Boolean;
begin
  Result:=Assigned(avcodec_find_encoder_by_name(PAnsiChar(CapabilityName(AName))));
end;

class function TMediaCapabilities.EncoderWorks(ACodec: TMediaVideoCodec; ABackend: TMediaEncoderBackend): Boolean;
var
  Video: TMediaVideoEncoding;
begin
  if ABackend = mebHardware then
    Exit(HardwareBackend(ACodec) <> mebAutomatic);
  if GAnswers[ACodec, ABackend] = eaUnknown then
  begin
    Video:=TMediaVideoEncoding.Create(ACodec, 640, 480, TMediaRate.Create(25, 1), ABackend);
    if HasEncoder(Video.EncoderName) AND TFFmpeg.Media.Internal.Encoder.EncoderWorks(Video) then
      GAnswers[ACodec, ABackend]:=eaWorks
    else
      GAnswers[ACodec, ABackend]:=eaFails;
  end;
  Result:=GAnswers[ACodec, ABackend] = eaWorks;
end;

class function TMediaCapabilities.HardwareBackend(ACodec: TMediaVideoCodec): TMediaEncoderBackend;
const
  ORDER: Array[0..2] of TMediaEncoderBackend = (mebNVENC, mebAMF, mebQuickSync);
var
  I: Integer;
begin
  for I:=0 to High(ORDER) do
    if EncoderWorks(ACodec, ORDER[I]) then
      Exit(ORDER[I]);
  Result:=mebAutomatic;
end;

class function TMediaCapabilities.HasDecoder(const AName: String): Boolean;
begin
  Result:=Assigned(avcodec_find_decoder_by_name(PAnsiChar(CapabilityName(AName))));
end;

class function TMediaCapabilities.FileMuxerName(const AFilename: String): String;
var
  Format: PAVOutputFormat;
begin
  if (AFilename = '') OR (Pos(#0, AFilename) > 0) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Select file container', 'A filename without NUL is required');
  Format:=av_guess_format(nil, PAnsiChar(StringToUTF8String(ExtractFileName(AFilename))), nil);
  if NOT Assigned(Format) OR ((Format.flags AND AVFMT_NOFILE) <> 0) then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Open destination', 'No container matches the extension of ' + ExtractFileName(AFilename));
  Result:=UTF8PtrToString(Format.name);
  if Pos(',', Result) > 0 then
    Result:=Copy(Result, 1, Pos(',', Result) - 1);
end;

class function TMediaCapabilities.HasMuxer(const AName: String): Boolean;
var
  Name: UTF8String;
  Opaque: Pointer;
  Muxer: PAVOutputFormat;
begin
  Result:=False;
  Name:=CapabilityName(AName);
  Opaque:=nil;
  Muxer:=av_muxer_iterate(@Opaque);
  while Assigned(Muxer) do
  begin
    if String(Muxer.name) = String(Name) then
      Exit(True);
    Muxer:=av_muxer_iterate(@Opaque);
  end;
end;

class function TMediaCapabilities.HasDemuxer(const AName: String): Boolean;
begin
  Result:=Assigned(av_find_input_format(PAnsiChar(CapabilityName(AName))));
end;

class function TMediaCapabilities.HasFilter(const AName: String): Boolean;
begin
  Result:=Assigned(avfilter_get_by_name(PAnsiChar(CapabilityName(AName))));
end;

class function TMediaCapabilities.HasOutputProtocol(const AName: String): Boolean;
begin
  Result:=HasNetworkProtocol(UTF8PtrToString(PAnsiChar(CapabilityName(AName))));
end;

class function TMediaCapabilities.HasInputProtocol(const AName: String): Boolean;
begin
  Result:=HasNetworkProtocol(UTF8PtrToString(PAnsiChar(CapabilityName(AName))), False);
end;

class function TMediaCapabilities.RuntimeVersion: String;
begin
  Result:=String(AnsiString(av_version_info));
end;

end.
