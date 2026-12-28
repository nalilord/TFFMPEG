unit TFFmpeg.Media.Internal.Samples;

interface

uses
  libavutil_channel_layout,
  libavutil_samplefmt,
  TFFmpeg.Media.Types;

// AV_SAMPLE_FMT_NONE without an equivalent.
function NativeSampleFormat(AFormat: TMediaSampleFormat; APlanar: Boolean): TAVSampleFormat;
function PublicSampleFormat(AFormat: TAVSampleFormat; out APlanar: Boolean): TMediaSampleFormat;
function PublicLayout(const ALayout: TAVChannelLayout): TMediaChannelLayout;
// Free the result with av_channel_layout_uninit.
function NativeLayout(const ALayout: TMediaChannelLayout): TAVChannelLayout;

implementation

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  TFFmpeg.Utils,
  TFFmpeg.Media.Errors;

procedure CheckLayout(ACode: Integer; const AOperation: String);
begin
  if ACode < 0 then
    raise EFFmpegMediaError.Create(mecInputOutput, AOperation, FFmpegErrorText(ACode), ACode);
end;

function NativeSampleFormat(AFormat: TMediaSampleFormat; APlanar: Boolean): TAVSampleFormat;
begin
  case AFormat of
    msfU8: Result:=AV_SAMPLE_FMT_U8;
    msfS16: Result:=AV_SAMPLE_FMT_S16;
    msfS32: Result:=AV_SAMPLE_FMT_S32;
    msfS64: Result:=AV_SAMPLE_FMT_S64;
    msfFloat32: Result:=AV_SAMPLE_FMT_FLT;
    msfFloat64: Result:=AV_SAMPLE_FMT_DBL;
    else Exit(AV_SAMPLE_FMT_NONE);
  end;
  if APlanar then
    Result:=av_get_planar_sample_fmt(Result);
end;

function PublicSampleFormat(AFormat: TAVSampleFormat; out APlanar: Boolean): TMediaSampleFormat;
begin
  APlanar:=av_sample_fmt_is_planar(AFormat) <> 0;
  case av_get_packed_sample_fmt(AFormat) of
    AV_SAMPLE_FMT_U8: Result:=msfU8;
    AV_SAMPLE_FMT_S16: Result:=msfS16;
    AV_SAMPLE_FMT_S32: Result:=msfS32;
    AV_SAMPLE_FMT_S64: Result:=msfS64;
    AV_SAMPLE_FMT_FLT: Result:=msfFloat32;
    AV_SAMPLE_FMT_DBL: Result:=msfFloat64;
    else Result:=msfUnknown;
  end;
end;

function PublicLayout(const ALayout: TAVChannelLayout): TMediaChannelLayout;
var
  Buffer: Array[0..2047] of AnsiChar;
  Names: TMediaStrings;
  I, Required: Integer;
  Description: UTF8String;
begin
  Result:=Default(TMediaChannelLayout);
  if ALayout.nb_channels <= 0 then
    Exit;
  if (ALayout.order <> AV_CHANNEL_ORDER_UNSPEC) AND (ALayout.nb_channels <= MEDIA_MAX_CHANNELS) then
  begin
    SetLength(Names, ALayout.nb_channels);
    for I:=0 to ALayout.nb_channels - 1 do
    begin
      FillChar(Buffer, SizeOf(Buffer), 0);
      CheckLayout(av_channel_name(@Buffer[0], SizeOf(Buffer), av_channel_layout_channel_from_index(@ALayout, I)), 'Describe channel');
      Names[I]:=UTF8PtrToString(@Buffer[0]);
    end;
  end;
  FillChar(Buffer, SizeOf(Buffer), 0);
  Required:=av_channel_layout_describe(@ALayout, @Buffer[0], SizeOf(Buffer));
  CheckLayout(Required, 'Describe channel layout');
  if Required < SizeOf(Buffer) then
    Description:=UTF8String(PAnsiChar(@Buffer[0]))
  else
  begin
    if Required > 1024 * 1024 then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Probe layout', 'Channel description exceeds the 1 MiB metadata limit');
    SetLength(Description, Required + 1);
    CheckLayout(av_channel_layout_describe(@ALayout, PAnsiChar(Description), Length(Description)), 'Describe channel layout');
  end;
  Result:=TMediaChannelLayout.Described(ALayout.nb_channels, UTF8PtrToString(PAnsiChar(Description)), Names);
end;

function NativeLayout(const ALayout: TMediaChannelLayout): TAVChannelLayout;
begin
  ALayout.Validate;
  Result:=Default(TAVChannelLayout);
  // Names of the application's own describe nothing FFmpeg could mix.
  if (ALayout.Name <> '') AND (Pos(#0, ALayout.Name) = 0) AND
    (av_channel_layout_from_string(@Result, PAnsiChar(StringToUTF8String(ALayout.Name))) >= 0) then
  begin
    if Result.nb_channels = ALayout.Channels then
      Exit;
    av_channel_layout_uninit(@Result);
  end;
  Result:=Default(TAVChannelLayout);
  Result.order:=AV_CHANNEL_ORDER_UNSPEC;
  Result.nb_channels:=ALayout.Channels;
end;

end.
