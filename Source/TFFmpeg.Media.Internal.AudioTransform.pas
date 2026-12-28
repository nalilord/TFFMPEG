unit TFFmpeg.Media.Internal.AudioTransform;

interface

uses
  TFFmpeg.Media.Transform;

function OpenAudioConverter(const ASettings: TMediaAudioConverterSettings): IMediaAudioConverter;

implementation

uses
{$IFDEF FPC}
  SysUtils,
  Math,
{$ELSE}
  System.SysUtils,
  System.Math,
{$ENDIF}
  FFTypes,
  libavutil_audio_fifo,
  libavutil_channel_layout,
  libavutil_error,
  libavutil_frame,
  libavutil_mathematics,
  libavutil_rational,
  libavutil_samplefmt,
  libswresample,
  TFFmpeg.Utils,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Internal.FloatGuard,
  TFFmpeg.Media.Internal.Frames,
  TFFmpeg.Media.Internal.Samples;

type
  TAudioConverterSession = class(TInterfacedObject, IMediaAudioConverter)
  private
    FSettings: TMediaAudioConverterSettings;
    // Nil when the samples only need cutting into blocks.
    FResampler: PSwrContext;
    // Only with BlockSamples.
    FFifo: PAVAudioFifo;
    FFinished: Boolean;
    // The input that everything is prepared for; a rate of zero is none.
    FInputFormat: Integer;
    FInputRate: Integer;
    FInputLayout: TAVChannelLayout;
    FOutputFormat: TAVSampleFormat;
    FOutputRate: Integer;
    FOutputLayout: TAVChannelLayout;
    FPublicLayout: TMediaChannelLayout;
    // The time of input sample FInputSamples, counted from this one.
    FAnchor: TMediaTime;
    FInputSamples: Int64;
    // The next output sample, in units of the output rate.
    FNextTicks: TMediaOptionalInt64;
    FStreamIndex: Integer;
    FFormatChanged: Boolean;
    FFollowsGap: Boolean;
    FDelivered: Boolean;
    FReady: Array of IMediaSound;
    FTaken: Integer;
    procedure Prepare(AFrame: PAVFrame);
    procedure Unprepare;
    procedure Anchor(const ASound: IMediaSound);
    function Jumps(const ASound: IMediaSound): Boolean;
    procedure Queue(var AFrame: PAVFrame);
    procedure Take(var AFrame: PAVFrame);
    procedure Convert(ASource: PAVFrame);
    procedure CutBlocks(AAll: Boolean);
    function Held: Int64;
    procedure Drain;
  public
    constructor Create(const ASettings: TMediaAudioConverterSettings);
    destructor Destroy; override;
    function Submit(const ABuffer: IMediaAudioBuffer): Boolean;
    function Receive(out ASound: IMediaSound): TMediaStepStatus;
    procedure Finish;
    procedure Reset;
  end;

function OpenAudioConverter(const ASettings: TMediaAudioConverterSettings): IMediaAudioConverter;
begin
  Result:=TAudioConverterSession.Create(ASettings);
end;

procedure CheckNative(ACode: Integer);
begin
  if ACode = AVERROR_EINVAL then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Convert audio', 'FFmpeg cannot convert between these sample layouts', ACode);
  if ACode < 0 then
    raise EFFmpegMediaError.Create(mecDecode, 'Convert audio', FFmpegErrorText(ACode), ACode);
end;

constructor TAudioConverterSession.Create(const ASettings: TMediaAudioConverterSettings);
begin
  inherited Create;
  ASettings.Validate;
  FSettings:=ASettings;
  FStreamIndex:=-1;
end;

destructor TAudioConverterSession.Destroy;
begin
  Unprepare;
  av_channel_layout_uninit(@FOutputLayout);
  inherited Destroy;
end;

procedure TAudioConverterSession.Unprepare;
begin
  swr_free(@FResampler);
  if Assigned(FFifo) then
    av_audio_fifo_free(FFifo);
  FFifo:=nil;
  av_channel_layout_uninit(@FInputLayout);
  FInputRate:=0;
end;

procedure TAudioConverterSession.Prepare(AFrame: PAVFrame);
var
  Layout: TAVChannelLayout;
  Format: TAVSampleFormat;
  Rate: Integer;
  Guard: TMediaFloatGuard;
begin
  Unprepare;
  Format:=NativeSampleFormat(FSettings.SampleFormat, FSettings.Planar);
  Rate:=FSettings.SampleRate;
  if Rate = 0 then
    Rate:=AFrame.sample_rate;
  Layout:=Default(TAVChannelLayout);
  try
    if (FSettings.Channels = 0) OR (FSettings.Channels = AFrame.ch_layout.nb_channels) then
      CheckNative(av_channel_layout_copy(@Layout, @AFrame.ch_layout))
    else
    begin
      // FFmpeg would guess; one or two channels leave little doubt.
      if (AFrame.ch_layout.order = AV_CHANNEL_ORDER_UNSPEC) AND (AFrame.ch_layout.nb_channels > 2) then
        raise EFFmpegMediaError.Create(mecUnsupported, 'Convert audio', 'Channels without known positions cannot be mixed');
      av_channel_layout_default(@Layout, FSettings.Channels);
    end;
    FFormatChanged:=FFormatChanged OR (FDelivered AND ((Rate <> FOutputRate) OR (av_channel_layout_compare(@Layout, @FOutputLayout) <> 0)));
    CheckNative(av_channel_layout_copy(@FOutputLayout, @Layout));
  finally
    av_channel_layout_uninit(@Layout);
  end;
  FOutputFormat:=Format;
  FOutputRate:=Rate;
  FPublicLayout:=PublicLayout(FOutputLayout);

  if (AFrame.format <> Ord(Format)) OR (AFrame.sample_rate <> Rate) OR (av_channel_layout_compare(@AFrame.ch_layout, @FOutputLayout) <> 0) then
  begin
    CheckNative(swr_alloc_set_opts2(@FResampler, @FOutputLayout, Format, Rate, @AFrame.ch_layout, TAVSampleFormat(AFrame.format),
      AFrame.sample_rate, 0, nil));
    Guard.Enter;
    try
      CheckNative(swr_init(FResampler));
    finally
      Guard.Leave;
    end;
  end;
  if FSettings.BlockSamples > 0 then
  begin
    FFifo:=av_audio_fifo_alloc(Format, FOutputLayout.nb_channels, FSettings.BlockSamples * 2);
    if NOT Assigned(FFifo) then
      CheckNative(AVERROR_ENOMEM);
  end;
  CheckNative(av_channel_layout_copy(@FInputLayout, @AFrame.ch_layout));
  FInputFormat:=AFrame.format;
  FInputRate:=AFrame.sample_rate;
end;

// Counts from the time of this buffer from here on.
procedure TAudioConverterSession.Anchor(const ASound: IMediaSound);
var
  Source, Target: TAVRational;
begin
  FAnchor:=ASound.Timestamp;
  FInputSamples:=0;
  FNextTicks:=TMediaOptionalInt64.Unknown;
  if NOT ASound.PresentationTicks.Known then
    Exit;
  Source.num:=ASound.TimeBase.Numerator;
  Source.den:=ASound.TimeBase.Denominator;
  Target.num:=1;
  Target.den:=FOutputRate;
  FNextTicks:=TMediaOptionalInt64.Create(av_rescale_q(ASound.PresentationTicks.Value, Source, Target), ASound.PresentationTicks.Estimated);
end;

function TAudioConverterSession.Jumps(const ASound: IMediaSound): Boolean;
var
  Expected: TMediaTime;
begin
  Result:=False;
  if NOT FAnchor.Valid OR NOT ASound.Timestamp.Valid then
    Exit;
  Expected:=FAnchor.Add(TMediaTime.FromTicks(FInputSamples, TMediaRate.Create(1, FInputRate)));
  Result:=Abs(ASound.Timestamp.Subtract(Expected).Microseconds) > FSettings.Tolerance.Microseconds;
end;

procedure TAudioConverterSession.Queue(var AFrame: PAVFrame);
var
  Count: Integer;
begin
  Count:=AFrame.nb_samples;
  if FTaken = Length(FReady) then
  begin
    FReady:=nil;
    FTaken:=0;
  end;
  SetLength(FReady, Length(FReady) + 1);
  FReady[High(FReady)]:=TakeSound(AFrame, FPublicLayout, FNextTicks, TMediaRate.Create(1, FOutputRate), FStreamIndex, FFormatChanged, FFollowsGap);
  FFormatChanged:=False;
  FFollowsGap:=False;
  FDelivered:=True;
  if FNextTicks.Known then
    FNextTicks:=TMediaOptionalInt64.Create(FNextTicks.Value + Count, FNextTicks.Estimated);
end;

// Delivers a frame in the output format, or adds it to the blocks.
procedure TAudioConverterSession.Take(var AFrame: PAVFrame);
begin
  if AFrame.nb_samples < 1 then
    Exit;
  if NOT Assigned(FFifo) then
  begin
    Queue(AFrame);
    Exit;
  end;
  CheckNative(av_audio_fifo_write(FFifo, PPointer(AFrame.extended_data), AFrame.nb_samples));
  CutBlocks(False);
end;

procedure TAudioConverterSession.CutBlocks(AAll: Boolean);
var
  Frame: PAVFrame;
  Count: Integer;
begin
  if NOT Assigned(FFifo) then
    Exit;
  repeat
    Count:=Min(av_audio_fifo_size(FFifo), FSettings.BlockSamples);
    if (Count = 0) OR ((Count < FSettings.BlockSamples) AND NOT AAll) then
      Exit;
    Frame:=NewSoundFrame(FOutputFormat, FOutputLayout, FOutputRate, Count);
    try
      CheckNative(av_audio_fifo_read(FFifo, PPointer(Frame.extended_data), Count));
      Queue(Frame);
    finally
      av_frame_free(@Frame);
    end;
  until False;
end;

// No source takes what the resampler holds back.
procedure TAudioConverterSession.Convert(ASource: PAVFrame);
var
  Frame: PAVFrame;
  Input: PPByte;
  Guard: TMediaFloatGuard;
  Room, Count, InputCount: Integer;
begin
  Input:=nil;
  InputCount:=0;
  if Assigned(ASource) then
  begin
    Input:=PPByte(ASource.extended_data);
    InputCount:=ASource.nb_samples;
  end;
  Room:=swr_get_out_samples(FResampler, InputCount);
  CheckNative(Room);
  if Room = 0 then
    Exit;
  Frame:=NewSoundFrame(FOutputFormat, FOutputLayout, FOutputRate, Room);
  try
    Guard.Enter;
    try
      Count:=swr_convert(FResampler, PPByte(Frame.extended_data), Room, Input, InputCount);
    finally
      Guard.Leave;
    end;
    CheckNative(Count);
    Frame.nb_samples:=Count;
    Take(Frame);
  finally
    av_frame_free(@Frame);
  end;
end;

// Output samples that are taken but not delivered.
function TAudioConverterSession.Held: Int64;
begin
  Result:=0;
  if Assigned(FResampler) then
    Inc(Result, swr_get_delay(FResampler, FOutputRate));
  if Assigned(FFifo) then
    Inc(Result, av_audio_fifo_size(FFifo));
end;

// Everything taken so far becomes output.
procedure TAudioConverterSession.Drain;
begin
  if Assigned(FResampler) then
    Convert(nil);
  CutBlocks(True);
end;

function TAudioConverterSession.Submit(const ABuffer: IMediaAudioBuffer): Boolean;
var
  Sound: IMediaSound;
  Frame: PAVFrame;
  Count: Integer;
  Changed, Jumped: Boolean;
begin
  if NOT Assigned(ABuffer) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Convert audio', 'An audio buffer is required');
  if FFinished then
    raise EFFmpegMediaError.Create(mecInvalidState, 'Convert audio', 'The converter is finished; Reset starts again');
  if FTaken < Length(FReady) then
    Exit(False);

  Sound:=OpenSound(ABuffer);
  Frame:=ReferenceSound(Sound);
  try
    Count:=Frame.nb_samples;
    Changed:=(FInputRate <> Frame.sample_rate) OR (FInputFormat <> Frame.format) OR (av_channel_layout_compare(@FInputLayout, @Frame.ch_layout) <> 0);
    Jumped:=(FInputRate <> 0) AND Jumps(Sound);
    if (FInputRate <> 0) AND (Changed OR Jumped) then
    begin
      Drain;
      if NOT Changed AND Assigned(FResampler) then
        Changed:=True;
    end;
    FStreamIndex:=Sound.StreamIndex;
    FFollowsGap:=FFollowsGap OR Jumped;
    if Changed then
      Prepare(Frame);
    if Changed OR Jumped then
      Anchor(Sound)
    else
    if NOT FAnchor.Valid AND Sound.Timestamp.Valid then
    begin
      // The first time comes after sound without one, some of which is still here.
      Anchor(Sound);
      FNextTicks:=TMediaOptionalInt64.Create(FNextTicks.Value - Held, FNextTicks.Estimated);
    end;
    if Assigned(FResampler) then
      Convert(Frame)
    else
      Take(Frame);
    Inc(FInputSamples, Count);
  finally
    av_frame_free(@Frame);
  end;
  Result:=True;
end;

function TAudioConverterSession.Receive(out ASound: IMediaSound): TMediaStepStatus;
begin
  ASound:=nil;
  if FTaken < Length(FReady) then
  begin
    ASound:=FReady[FTaken];
    FReady[FTaken]:=nil;
    Inc(FTaken);
    Exit(mssOutput);
  end;
  Result:=mssNeedsInput;
  if FFinished then
    Result:=mssEnd;
end;

procedure TAudioConverterSession.Finish;
begin
  if FFinished then
    Exit;
  Drain;
  FFinished:=True;
end;

procedure TAudioConverterSession.Reset;
begin
  Unprepare;
  FReady:=nil;
  FTaken:=0;
  FAnchor:=TMediaTime.Unknown;
  FInputSamples:=0;
  FNextTicks:=TMediaOptionalInt64.Unknown;
  FFollowsGap:=False;
  FFinished:=False;
end;

end.
