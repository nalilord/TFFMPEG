unit TFFmpeg.Media.Internal.Resampler;

interface

uses
  FFTypes,
  libavutil_channel_layout,
  libavutil_samplefmt,
  libswresample,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Transform;

function DescribeSamples(const AFormat: TMediaAudioFormat; ASampleCount: Integer): TMediaSoundPlanes;
procedure CheckPlanes(const APlanes: TMediaSoundPlanes; const AFormat: TMediaAudioFormat; AMinimum: Integer);
function OpenResampler(const ASource, ATarget: TMediaAudioFormat): IMediaAudioResampler;

// Shared by the clocked converter and the caller-buffer API.
function NewResampler(const ASourceLayout, ATargetLayout: TAVChannelLayout; ASourceFormat, ATargetFormat: TAVSampleFormat;
  ASourceRate, ATargetRate: Integer): PSwrContext;
function Resample(AContext: PSwrContext; ASource: PPByte; AInputCount: Integer; ATarget: PPByte; ACapacity: Integer): Integer;
procedure CheckAudioResult(ACode: Integer);

implementation

uses
  libavutil_error,
  TFFmpeg.Utils,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Internal.FloatGuard,
  TFFmpeg.Media.Internal.Samples;

type
  TAudioResampler = class(TInterfacedObject, IMediaAudioResampler)
  private
    FSource: TMediaAudioFormat;
    FTarget: TMediaAudioFormat;
    FContext: PSwrContext;
    FStarted: Boolean;
    FDraining: Boolean;
    FEnded: Boolean;
    FFailed: Boolean;
    function Write(ASource: PPByte; ACount: Integer; const ATarget: TMediaSoundPlanes): Integer;
  public
    constructor Create(const ASource, ATarget: TMediaAudioFormat);
    destructor Destroy; override;
    function RequiredSamples(AInputSamples: Integer): Integer;
    function ConvertInto(const ASource, ATarget: TMediaSoundPlanes): Integer;
    function DrainInto(const ATarget: TMediaSoundPlanes): Integer;
    procedure Reset;
  end;

procedure CheckAudioResult(ACode: Integer);
begin
  if ACode = AVERROR_EINVAL then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Convert audio', 'FFmpeg cannot convert between these sample layouts', ACode);
  if ACode < 0 then
    raise EFFmpegMediaError.Create(mecDecode, 'Convert audio', FFmpegErrorText(ACode), ACode);
end;

function NewResampler(const ASourceLayout, ATargetLayout: TAVChannelLayout; ASourceFormat, ATargetFormat: TAVSampleFormat;
  ASourceRate, ATargetRate: Integer): PSwrContext;
var
  Guard: TMediaFloatGuard;
begin
  Result:=nil;
  try
    CheckAudioResult(swr_alloc_set_opts2(@Result, @ATargetLayout, ATargetFormat, ATargetRate, @ASourceLayout, ASourceFormat, ASourceRate, 0, nil));
    Guard.Enter;
    try
      CheckAudioResult(swr_init(Result));
    finally
      Guard.Leave;
    end;
  except
    swr_free(@Result);
    raise;
  end;
end;

function Resample(AContext: PSwrContext; ASource: PPByte; AInputCount: Integer; ATarget: PPByte; ACapacity: Integer): Integer;
var
  Guard: TMediaFloatGuard;
begin
  Guard.Enter;
  try
    Result:=swr_convert(AContext, ATarget, ACapacity, ASource, AInputCount);
  finally
    Guard.Leave;
  end;
  CheckAudioResult(Result);
end;

function OpenResampler(const ASource, ATarget: TMediaAudioFormat): IMediaAudioResampler;
begin
  Result:=TAudioResampler.Create(ASource, ATarget);
end;

function SampleBytes(const AFormat: TMediaAudioFormat): Integer;
begin
  Result:=av_get_bytes_per_sample(NativeSampleFormat(AFormat.SampleFormat, False));
  if Result < 1 then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Describe audio', 'Unknown sample format');
end;

function DescribeSamples(const AFormat: TMediaAudioFormat; ASampleCount: Integer): TMediaSoundPlanes;
var
  Bytes: Int64;
begin
  Result:=Default(TMediaSoundPlanes);
  Result.SampleFormat:=AFormat.SampleFormat;
  Result.Planar:=AFormat.Planar;
  Result.Channels:=AFormat.ChannelLayout.Channels;
  Result.SampleCount:=ASampleCount;
  Result.Count:=1;
  if Result.Planar then
    Result.Count:=Result.Channels;

  Bytes:=Int64(ASampleCount) * SampleBytes(AFormat) * Result.Channels;
  if (ASampleCount < 0) OR (Bytes > MEDIA_MAX_BUFFER_BYTES) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Describe audio', 'Invalid sample count or buffer limit exceeded');
  Result.PlaneBytes:=Integer(Bytes DIV Result.Count);
end;

function Overlap(AFirst: Pointer; AFirstSize: Integer; ASecond: Pointer; ASecondSize: Integer): Boolean;
begin
  Result:=(NativeUInt(AFirst) < NativeUInt(ASecond) + NativeUInt(ASecondSize)) AND
    (NativeUInt(ASecond) < NativeUInt(AFirst) + NativeUInt(AFirstSize));
end;

procedure CheckPlanes(const APlanes: TMediaSoundPlanes; const AFormat: TMediaAudioFormat; AMinimum: Integer);
var
  Expected: TMediaSoundPlanes;
  I, J, Alignment: Integer;
begin
  Expected:=DescribeSamples(AFormat, APlanes.SampleCount);
  if (APlanes.SampleCount < AMinimum) OR (APlanes.Channels <> Expected.Channels) OR (APlanes.Planar <> Expected.Planar) OR
    (APlanes.SampleFormat <> Expected.SampleFormat) OR (APlanes.Count <> Expected.Count) OR (APlanes.PlaneBytes < Expected.PlaneBytes) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Convert audio', 'Wrong sample layout or insufficient capacity');

  Alignment:=SampleBytes(AFormat);
  for I:=0 to APlanes.Count - 1 do
  begin
    if NOT Assigned(APlanes.Planes[I]) OR (NativeUInt(APlanes.Planes[I]) MOD NativeUInt(Alignment) <> 0) OR
      (NativeUInt(APlanes.Planes[I]) > High(NativeUInt) - NativeUInt(APlanes.PlaneBytes)) then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Convert audio', 'Invalid sample plane address');
    for J:=0 to I - 1 do
      if Overlap(APlanes.Planes[I], APlanes.PlaneBytes, APlanes.Planes[J], APlanes.PlaneBytes) then
        raise EFFmpegMediaError.Create(mecInvalidSettings, 'Convert audio', 'Overlapping channel planes');
  end;
end;

constructor TAudioResampler.Create(const ASource, ATarget: TMediaAudioFormat);
begin
  inherited Create;
  ASource.Validate;
  ATarget.Validate;
  FSource:=ASource;
  FTarget:=ATarget;
  Reset;
end;

destructor TAudioResampler.Destroy;
begin
  swr_free(@FContext);
  inherited Destroy;
end;

procedure TAudioResampler.Reset;
var
  Source, Target: TAVChannelLayout;
  Context: PSwrContext;
begin
  Source:=Default(TAVChannelLayout);
  Target:=Default(TAVChannelLayout);
  try
    Source:=NativeLayout(FSource.ChannelLayout);
    Target:=NativeLayout(FTarget.ChannelLayout);
    if ((Source.order = AV_CHANNEL_ORDER_UNSPEC) OR (Target.order = AV_CHANNEL_ORDER_UNSPEC)) AND
      (av_channel_layout_compare(@Source, @Target) <> 0) then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Convert audio', 'Mixing needs explicit channel positions');

    Context:=NewResampler(Source, Target, NativeSampleFormat(FSource.SampleFormat, FSource.Planar),
      NativeSampleFormat(FTarget.SampleFormat, FTarget.Planar), FSource.SampleRate, FTarget.SampleRate);
  finally
    av_channel_layout_uninit(@Target);
    av_channel_layout_uninit(@Source);
  end;

  swr_free(@FContext);
  FContext:=Context;
  FStarted:=False;
  FDraining:=False;
  FEnded:=False;
  FFailed:=False;
end;

function TAudioResampler.RequiredSamples(AInputSamples: Integer): Integer;
begin
  if FFailed OR (FDraining AND (AInputSamples > 0)) then
    raise EFFmpegMediaError.Create(mecInvalidState, 'Convert audio', 'Reset the resampler before continuing');
  if (AInputSamples = 0) AND (FEnded OR NOT FStarted) then
    Exit(0);
  DescribeSamples(FSource, AInputSamples);
  if Int64(AInputSamples) * FTarget.SampleRate > Int64(MEDIA_MAX_BUFFER_BYTES) * FSource.SampleRate then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Convert audio', 'Output exceeds the buffer limit');
  Result:=swr_get_out_samples(FContext, AInputSamples);
  CheckAudioResult(Result);
  DescribeSamples(FTarget, Result);
end;

function TAudioResampler.Write(ASource: PPByte; ACount: Integer; const ATarget: TMediaSoundPlanes): Integer;
begin
  try
    Result:=Resample(FContext, ASource, ACount, PPByte(@ATarget.Planes[0]), ATarget.SampleCount);
  except
    FFailed:=True;
    raise;
  end;
end;

function TAudioResampler.ConvertInto(const ASource, ATarget: TMediaSoundPlanes): Integer;
var
  I, J, Required: Integer;
begin
  CheckPlanes(ASource, FSource, 1);
  Required:=RequiredSamples(ASource.SampleCount);
  CheckPlanes(ATarget, FTarget, Required);
  for I:=0 to ASource.Count - 1 do
    for J:=0 to ATarget.Count - 1 do
      if Overlap(ASource.Planes[I], ASource.PlaneBytes, ATarget.Planes[J], ATarget.PlaneBytes) then
        raise EFFmpegMediaError.Create(mecInvalidSettings, 'Convert audio', 'Source and target overlap');

  Result:=Write(PPByte(@ASource.Planes[0]), ASource.SampleCount, ATarget);
  FStarted:=True;
end;

function TAudioResampler.DrainInto(const ATarget: TMediaSoundPlanes): Integer;
var
  Required: Integer;
begin
  Required:=RequiredSamples(0);
  Result:=0;
  if Required > 0 then
  begin
    CheckPlanes(ATarget, FTarget, Required);
    Result:=Write(nil, 0, ATarget);
  end;
  FDraining:=True;
  FEnded:=Result = 0;
end;

end.
