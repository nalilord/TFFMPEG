program MediaResamplerSmoke;

{$APPTYPE CONSOLE}

uses
{$IFDEF FPC}
  {$IFDEF UNIX}
  cthreads,
  {$ENDIF}
  SysUtils,
  Math,
{$ELSE}
  System.SysUtils,
  System.Math,
{$ENDIF}
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Transform;

procedure Check(ACondition: Boolean; const AMessage: String);
begin
  if NOT ACondition then
    raise Exception.Create(AMessage);
end;

procedure Reject(const AConverter: IMediaAudioResampler; const AInput, AOutput: TMediaSoundPlanes; AEnd: Boolean = False;
  ACategory: TMediaErrorCategory = mecInvalidSettings);
begin
  try
    if AEnd then
      AConverter.DrainInto(AOutput)
    else
      AConverter.ConvertInto(AInput, AOutput);
  except
    on E: EFFmpegMediaError do
    begin
      Check(E.Category = ACategory, E.Message);
      Exit;
    end;
  end;
  raise Exception.Create('Invalid planes or state accepted');
end;

procedure CheckPlanar;
var
  Left, Right: Array[0..63] of Single;
  PackedSamples: Array[0..129] of SmallInt;
  Source, Target: TMediaAudioFormat;
  Input, Output, Wrong: TMediaSoundPlanes;
  Converter: IMediaAudioResampler;
  I: Integer;
begin
  Source:=TMediaAudioFormat.Create(msfFloat32, 32000, TMediaChannelLayout.Stereo, True);
  Target:=TMediaAudioFormat.Create(msfS16, 32000, TMediaChannelLayout.Stereo);
  Check(Source.ChannelLayout.HasOrder(['FL', 'FR']) AND NOT Source.ChannelLayout.HasOrder(['FR', 'FL']), 'Channel order differs');
  Check(NOT TMediaChannelLayout.Discrete(2).HasOrder(['FL', 'FR']), 'Invented channel positions');
  Converter:=TMediaTransform.CreateResampler(Source, Target);
  for I:=0 to High(Left) do
  begin
    Left[I]:=I / 128;
    Right[I]:=-0.25;
  end;
  Input:=Source.Planes(Length(Left));
  Input.Planes[0]:=@Left[0];
  Input.Planes[1]:=@Right[0];
  Output:=Target.Planes(Converter.RequiredSamples(Input.SampleCount));
  Check((Input.Count = 2) AND (Input.PlaneBytes = SizeOf(Left)) AND (Output.Count = 1) AND (Output.PlaneBytes = 256), 'Unexpected sizes');
  FillChar(PackedSamples, SizeOf(PackedSamples), 71);
  Output.Planes[0]:=@PackedSamples[1];

  Wrong:=Output;
  Dec(Wrong.PlaneBytes);
  Reject(Converter, Input, Wrong);
  Wrong:=Output;
  Wrong.Planes[0]:=Pointer(NativeUInt(Output.Planes[0]) + 1);
  Reject(Converter, Input, Wrong);
  Wrong.Planes[0]:=@Right[2];
  Reject(Converter, Input, Wrong);
  Wrong.Planes[0]:=Pointer(High(NativeUInt) - 1);
  Reject(Converter, Input, Wrong);
  Wrong:=Input;
  Wrong.Planes[1]:=nil;
  Reject(Converter, Wrong, Output);
  Wrong.Planes[1]:=@Left[1];
  Reject(Converter, Wrong, Output);
  Wrong:=Input;
  Wrong.Count:=1;
  Reject(Converter, Wrong, Output);
  Wrong:=Input;
  Wrong.SampleFormat:=msfS32;
  Reject(Converter, Wrong, Output);
  Wrong:=Input;
  Wrong.SampleCount:=High(Integer);
  Reject(Converter, Wrong, Output);
  for I:=0 to High(PackedSamples) do
    Check(PackedSamples[I] = $4747, 'A refused call wrote to the target');

  Check(Converter.ConvertInto(Input, Output) = Length(Left), 'Short packed samples');
  for I:=0 to High(Left) do
  begin
    Check(PackedSamples[2 * I + 1] = I * 256, 'Left sample differs');
    Check(PackedSamples[2 * I + 2] = -8192, 'Right sample differs');
  end;
  Check((PackedSamples[0] = $4747) AND (PackedSamples[High(PackedSamples)] = $4747), 'Overwritten guard');
  Check(Converter.DrainInto(Default(TMediaSoundPlanes)) = 0, 'Unexpected delay');
  Reject(Converter, Input, Output, False, mecInvalidState);

  Converter:=TMediaTransform.CreateResampler(Target, Source);
  FillChar(Left, SizeOf(Left), 0);
  FillChar(Right, SizeOf(Right), 0);
  Wrong:=Input;
  Wrong.Planes[1]:=@Left[3];
  Reject(Converter, Output, Wrong);
  Check(Converter.ConvertInto(Output, Input) = Length(Left), 'Short planar samples');
  for I:=0 to High(Left) do
    Check((Left[I] = I / 128) AND (Right[I] = -0.25), 'Reversed planar samples differ');
end;

// Compare the same samples through both public converters, including the tail.
procedure CheckRate;
const
  BLOCK_COUNT = 4;
var
  Source, Target: TMediaAudioFormat;
  Input, Output, Short: TMediaSoundPlanes;
  Converter: IMediaAudioResampler;
  Reference: IMediaAudioConverter;
  Sound: IMediaSound;
  Buffer: IMediaAudioBuffer;
  Samples, Expected: TBytes;
  Storage: Array[0..1023] of SmallInt;
  I, Run, BlockIndex, Produced, Count, Capacity: Integer;
  Mask: TFPUExceptionMask;
begin
  Source:=TMediaAudioFormat.Create(msfS16, 32000, TMediaChannelLayout.Mono);
  Target:=TMediaAudioFormat.Create(msfS16, 48000, TMediaChannelLayout.Mono);
  Converter:=TMediaTransform.CreateResampler(Source, Target);
  Reference:=TMediaTransform.CreateAudio(msfS16, Target.SampleRate, 1);
  Check(Converter.DrainInto(Default(TMediaSoundPlanes)) = 0, 'Empty drain failed');

  Input:=Source.Planes(512);
  SetLength(Samples, Input.PlaneBytes);
  for I:=0 to High(Samples) do
    Samples[I]:=Byte((I * 71 + I DIV 5) MOD 256);
  Input.Planes[0]:=@Samples[0];
  Buffer:=TMediaFrames.CopyAudio(Samples, Input.SampleCount, Source.SampleRate, Source.SampleFormat, Source.ChannelLayout, TMediaTime.Unknown);
  Mask:=GetExceptionMask;
  for Run:=1 to 2 do
  begin
    Reference.Reset;
    Converter.Reset;
    Produced:=0;
    for BlockIndex:=1 to BLOCK_COUNT + 1 do
    begin
      Count:=Input.SampleCount;
      if BlockIndex > BLOCK_COUNT then
        Count:=0;
      Capacity:=Converter.RequiredSamples(Count);
      Check((Capacity > 1) AND (Capacity < Length(Storage)), 'Capacity out of bounds');
      Output:=Target.Planes(Capacity);
      Output.Planes[0]:=@Storage[0];
      Short:=Output;
      Dec(Short.SampleCount);
      Reject(Converter, Input, Short, Count = 0);
      Check(Converter.RequiredSamples(Count) = Capacity, 'Refusal consumed samples');

      if Count = 0 then
      begin
        Reference.Finish;
        Count:=Converter.DrainInto(Output);
        Check(Count > 0, 'Missing delayed samples');
        Reject(Converter, Input, Output, False, mecInvalidState);
      end else
      begin
        Check(Reference.Submit(Buffer), 'Reference converter stalled');
        Count:=Converter.ConvertInto(Input, Output);
      end;
      Check(Reference.Receive(Sound) = mssOutput, 'No reference samples');
      Expected:=Sound.CopyBytes;
      Check((Count = Sound.SampleCount) AND (Count <= Capacity) AND CompareMem(@Storage[0], @Expected[0], Length(Expected)), 'Different samples');
      Inc(Produced, Count);
    end;
    Check(Produced = BLOCK_COUNT * 768, 'Incorrect number of samples');
    Check(Reference.Receive(Sound) = mssEnd, 'Extra reference samples');
    Output:=Target.Planes(Converter.RequiredSamples(0));
    Output.Planes[0]:=@Storage[0];
    Check(Converter.DrainInto(Output) = 0, 'Did not finish');
    Check((Converter.RequiredSamples(0) = 0) AND (Converter.DrainInto(Default(TMediaSoundPlanes)) = 0), 'Repeated drain');
  end;
  Check(GetExceptionMask = Mask, 'Floating point mask changed');
end;

begin
  try
    CheckPlanar;
    CheckRate;
    WriteLn('PASS: caller-owned audio, rejection before consumption, rate conversion, drain and reset');
  except
    on E: Exception do
    begin
      WriteLn('FAIL: ', E.ClassName, ': ', E.Message);
      ExitCode:=1;
    end;
  end;
end.
