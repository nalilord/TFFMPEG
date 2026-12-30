program MediaDirectVideoSmoke;

{$APPTYPE CONSOLE}

uses
{$IFDEF FPC}
  {$IFDEF UNIX}
  cthreads,
  {$ENDIF}
  Classes,
  SysUtils,
{$ELSE}
  System.Classes,
  System.SysUtils,
{$ENDIF}
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Transform,
  TFFmpeg.Media.Filters;

procedure Check(ACondition: Boolean; const AMessage: String);
begin
  if NOT ACondition then
    raise Exception.Create(AMessage);
end;

procedure ReleasePicture(AUserData: Pointer);
begin
  Inc(PInteger(AUserData)^);
end;

type
  TDisplayThread = class(TThread)
  protected
    procedure Execute; override;
  public
    Settings: TMediaVideoConverterSettings;
    Source: IMediaPicture;
    Output: TBytes;
    ErrorText: String;
  end;

procedure TDisplayThread.Execute;
var
  Converter: IMediaVideoConverter;
begin
  try
    Converter:=TMediaTransform.CreateVideo(Settings);
    Output:=Converter.Convert(Source).CopyBytes;
    Check(NOT Settings.ToneMapCache.HasIdleContext, 'Expected exclusive reuse of the idle tone mapper');
  except
    on E: Exception do
      ErrorText:=E.Message;
  end;
end;

procedure CheckToneMapping;
const
  WIDTH = 64;
  HEIGHT = 24;
var
  Settings: TMediaVideoConverterSettings;
  Converter: IMediaVideoConverter;
  Planes, Target: TMediaPicturePlanes;
  Input, Output, First: TBytes;
  I, X, Y, Released: Integer;

  function Borrow(const AColor: TMediaColorInfo): IMediaPicture;
  begin
    Result:=TMediaFrames.BorrowVideoTicks(Planes, AColor, ReleasePicture, @Released, TMediaRate.Create(1, 90000), -900, 1500, 7);
  end;

  procedure Refuse(const AColor: TMediaColorInfo; AFormat: TMediaPixelFormat);
  var
    Options: TMediaVideoConverterSettings;
  begin
    Options:=Settings;
    Options.PixelFormat:=AFormat;
    try
      TMediaTransform.CreateVideo(Options).Convert(Borrow(AColor));
    except
      on E: EFFmpegMediaError do
      begin
        Check(E.Category = mecUnsupported, 'Unexpected tone mapping error');
        Exit;
      end;
    end;
    Check(False, 'Unrequested or ambiguous HDR conversion');
  end;

  procedure Convert(const AColor: TMediaColorInfo; AFirst: Boolean);
  var
    Source, Picture: IMediaPicture;
    Expected: TBytes;
    Index: Integer;
  begin
    Source:=Borrow(AColor);
    Check(TMediaFrames.HasHDRTransfer(Source), 'Missing HDR transfer');
    Picture:=Converter.Convert(Source);
    Check(NOT TMediaFrames.HasHDRTransfer(Picture), 'Converted display picture still tagged as HDR');
    Check((Picture.PresentationTicks.Value = -900) AND (Picture.TimeBase.Denominator = 90000) AND (Picture.DurationTicks = 1500) AND
      (Picture.StreamIndex = 7), 'Changed picture time');
    Check((Picture.Color.Primaries = 'bt709') AND (Picture.Color.Transfer = 'bt709') AND (Picture.Color.RangeName = 'pc'),
      'Missing display color tags');
    Expected:=Picture.CopyBytes;
    Converter.ConvertInto(Source, Target);
    Check((Length(Expected) = Target.Size) AND CompareMem(@Expected[0], @Output[0], Length(Expected)), 'Direct tone mapping differs');
    Check((Output[0] < 8) AND (Output[128] > 15) AND (Output[224] > 210) AND (Output[3] = 255), 'Invalid tone mapped range');
    for Index:=1 to 7 do
      Check(Output[Index * 32] > Output[(Index - 1) * 32], 'Lost gradient steps');
    Check(Output[Target.Size] = $AB, 'Wrote past the last scanline');
    if AFirst then
    begin
      // The midpoint of the PQ ramp lies above the untreated gray code.
      Check(Output[128] > 135, 'Transfer was only relabeled');
      First:=Expected;
    end else
      Check(NOT CompareMem(@First[0], @Expected[0], Length(First)), 'Reused the PQ curve for HLG');
  end;

  procedure CheckReuse;
  var
    Worker: TDisplayThread;
  begin
    Check(NOT Settings.ToneMapCache.HasIdleContext, 'Active mapper published to the cache');
    Converter:=nil;
    Check(Settings.ToneMapCache.HasIdleContext, 'Missing reusable mapper');
    Worker:=TDisplayThread.Create(True);
    try
      Worker.Settings:=Settings;
      Worker.Source:=Borrow(TMediaColorInfo.Rec2020PQ);
      Worker.Start;
      Worker.WaitFor;
      Check(Worker.ErrorText = '', 'Worker failed: ' + Worker.ErrorText);
      Check((Length(Worker.Output) = Length(First)) AND CompareMem(@Worker.Output[0], @First[0], Length(First)), 'Reopened conversion differs');
    finally
      Worker.Free;
    end;
    Check(Settings.ToneMapCache.HasIdleContext, 'Worker did not return the mapper');
    Converter:=TMediaTransform.CreateVideo(Settings);
  end;

  procedure CheckResize;
  var
    Options: TMediaVideoConverterSettings;
    Source: IMediaPicture;
    Expected, Pixels: TBytes;
    Rows: TMediaPicturePlanes;
    Y: Integer;
  begin
    Options:=TMediaVideoConverterSettings.Create(mpfBGRA32, 17, 9);
    Options.ToneMapToSDR:=True;
    Options.ToneMapCache:=Settings.ToneMapCache;
    Options.Scaling:=mslBilinear;
    Source:=Borrow(TMediaColorInfo.Rec2020PQ);
    Expected:=TMediaTransform.CreateVideo(Options).Convert(Source).CopyBytes;
    Rows:=TMediaFrames.Layout(mpfBGRA32, 17, 9, nil, 64);
    SetLength(Pixels, Rows.Size + 64);
    FillChar(Pixels[0], Length(Pixels), $AC);
    Rows.Planes[0].Data:=@Pixels[0];
    Converter.ConvertInto(Source, Rows);
    for Y:=0 to 8 do
      Check(CompareMem(@Expected[Y * 68], @Pixels[Y * Rows.Planes[0].Stride], 68), 'Scaled display pixels differ');
    Check(Pixels[Rows.Size] = $AC, 'Wrote past a padded picture');
  end;

  procedure CheckSDR;
  var
    Source: IMediaPicture;
    Ordinary, Enabled: TBytes;
  begin
    Source:=Borrow(TMediaColorInfo.Rec709);
    Check(NOT TMediaFrames.HasHDRTransfer(Source), 'Mistook SDR for HDR');
    Settings.ToneMapToSDR:=False;
    Ordinary:=TMediaTransform.CreateVideo(Settings).Convert(Source).CopyBytes;
    Enabled:=Converter.Convert(Source).CopyBytes;
    Check((Length(Ordinary) = Length(Enabled)) AND CompareMem(@Ordinary[0], @Enabled[0], Length(Enabled)), 'Changed an SDR picture');
  end;

begin
  Planes:=TMediaFrames.Layout(mpfYUV420P10, WIDTH, HEIGHT, nil, 64);
  SetLength(Input, Planes.Size);
  Planes:=TMediaFrames.Layout(mpfYUV420P10, WIDTH, HEIGHT, @Input[0], 64);
  for I:=0 to 2 do
    for Y:=0 to Planes.Planes[I].Rows - 1 do
      for X:=0 to Planes.Planes[I].RowBytes DIV 2 - 1 do
        if I = 0 then
          PWord(PByte(Planes.Planes[I].Data) + Y * Planes.Planes[I].Stride + 2 * X)^:=64 + (X DIV 8) * 125
        else
          PWord(PByte(Planes.Planes[I].Data) + Y * Planes.Planes[I].Stride + 2 * X)^:=512;
  Released:=0;
  Settings:=TMediaVideoConverterSettings.Create(mpfBGRA32);
  Check(NOT Settings.ToneMapToSDR AND NOT Assigned(Settings.ToneMapCache), 'Unexpected tone mapping by default');
  Settings.ToneMapCache:=TMediaTransform.CreateToneMapCache;
  Refuse(TMediaColorInfo.Rec2020PQ, mpfBGRA32);
  Settings.ToneMapToSDR:=True;
  Settings.Scaling:=mslBilinear;
  Settings.DirectRows:=True;
  Refuse(TMediaColorInfo.Create('bt709', 'bt709', 'smpte2084'), mpfBGRA32);
  Refuse(TMediaColorInfo.Rec2020PQ, mpfYUV420P);
  Check(Released = 3, 'Rejected input retained');
  Converter:=TMediaTransform.CreateVideo(Settings);
  Target:=TMediaFrames.Layout(mpfBGRA32, WIDTH, HEIGHT, nil, 64);
  SetLength(Output, Target.Size + 64);
  FillChar(Output[0], Length(Output), $AB);
  Target.Planes[0].Data:=@Output[0];
  Convert(TMediaColorInfo.Rec2020PQ, True);
  Check(Released = 4, 'PQ picture retained');
  CheckReuse;
  Convert(TMediaColorInfo.Rec2020HLG, False);
  Check(NOT Settings.ToneMapCache.HasIdleContext, 'Mapper was left in the cache while in use');
  CheckResize;
  CheckSDR;
  Converter:=nil;
  Check(Settings.ToneMapCache.HasIdleContext, 'Expected cached setup after release');
  Settings.ToneMapCache.Clear;
  Check(NOT Settings.ToneMapCache.HasIdleContext, 'Idle context survived Clear');
  Check(Released = 8, 'Input retained after conversion');
end;

procedure CheckRows;
const
  WIDTH = 17;
  HEIGHT = 9;
  GUARD = 64;
var
  Source, Picture: IMediaPicture;
  Settings: TMediaVideoConverterSettings;
  Converter: IMediaVideoConverter;
  Target, Actual, Short: TMediaPicturePlanes;
  Input, Expected, Storage: TBytes;
  I, Released: Integer;
  Refused: Boolean;
begin
  SetLength(Input, 32 * 24 * 3 DIV 2);
  for I:=0 to High(Input) do
    Input[I]:=Byte((I * 3 + I DIV 5) MOD 256);
  Source:=TMediaFrames.Picture(TMediaFrames.CopyVideo(Input, 32, 24, 32, mpfYUV420P, TMediaTime.FromMicroseconds(17)));
  Settings:=TMediaVideoConverterSettings.Create(mpfBGRA32, WIDTH, HEIGHT);
  Settings.Scaling:=mslBilinear;
  Check(NOT Settings.DirectRows, 'Changed default for row padding');
  Picture:=TMediaTransform.CreateVideo(Settings).Convert(Source);
  Check(TMediaFrames.TryFullPlanes(Picture, Actual), 'Missing storage for a converted picture');
  Expected:=Picture.CopyBytes;
  Settings.DirectRows:=True;
  Converter:=TMediaTransform.CreateVideo(Settings);

  Target:=TMediaFrames.Layout(mpfBGRA32, WIDTH, HEIGHT, nil, 64);
  SetLength(Storage, Target.Size + 2 * GUARD);
  FillChar(Storage[0], Length(Storage), $AB);
  Target.Planes[0].Data:=@Storage[GUARD];
  Short:=Target;
  Dec(Short.Planes[0].Stride);
  Refused:=False;
  try
    Converter.ConvertInto(Source, Short);
  except
    on E: EFFmpegMediaError do
      Refused:=E.Category = mecInvalidSettings;
  end;
  Check(Refused, 'Insufficient row padding was accepted');
  for I:=0 to High(Storage) do
    Check(Storage[I] = $AB, 'Refusal wrote to the target');

  Converter.ConvertInto(Source, Target);
  for I:=0 to HEIGHT - 1 do
    Check(CompareMem(@Expected[I * WIDTH * 4], @Storage[GUARD + I * Target.Planes[0].Stride], WIDTH * 4), 'Direct pixels differ');
  for I:=0 to GUARD - 1 do
    Check((Storage[I] = $AB) AND (Storage[High(Storage) - I] = $AB), 'Direct write crossed a guard');

  // SpareBytes allows reading ahead. It does not lend the last row's padding.
  Target.SpareBytes:=GUARD;
  Released:=0;
  Picture:=TMediaFrames.BorrowVideo(Target, ReleasePicture, @Released, TMediaTime.FromMicroseconds(0), TMediaTime.Unknown);
  Check((Released = 0) AND NOT TMediaFrames.TryFullPlanes(Picture, Actual) AND (Actual.Count = 0), 'Exposed unowned row padding');
  Picture:=nil;
  Check(Released = 1, 'Picture was not returned once');

  Refused:=False;
  try
    Picture:=TMediaFrames.BorrowVideoTicks(Target, TMediaColorInfo.Rec709, ReleasePicture, @Released, TMediaRate.Unknown, 0, 0);
  except
    on E: EFFmpegMediaError do
      Refused:=E.Category = mecInvalidSettings;
  end;
  Check(Refused AND (Released = 1), 'Invalid clock took ownership');
  Picture:=TMediaFrames.BorrowVideoTicks(Target, TMediaColorInfo.Rec709, ReleasePicture, @Released, TMediaRate.Create(1, 10000000), -131, 301, 7);
  Check((Picture.TimeBase.Denominator = 10000000) AND (Picture.PresentationTicks.Value = -131) AND (Picture.DurationTicks = 301) AND
    (Picture.StreamIndex = 7) AND (Picture.Timestamp.Microseconds = -13) AND (Picture.Duration.Microseconds = 30), 'Lost the picture clock');
  Check((Picture.Planes.Planes[0].Data = Target.Planes[0].Data) AND (Released = 1), 'Timed picture was copied');
  Picture:=nil;
  Check(Released = 2, 'Timed picture was not returned once');
end;

procedure CheckTicks;
var
  Settings: TMediaVideoPipeSettings;
  Steps: TMediaVideoFilters;
  Pipe: IMediaVideoPipe;
  Frame, Output: IMediaVideoFrame;
  Picture: IMediaPicture;
  Bytes: TBytes;
  Refused: Boolean;
begin
  SetLength(Bytes, 16 * 16 * 4);
  Frame:=TMediaFrames.CopyVideo(Bytes, 16, 16, 64, mpfBGRA32, TMediaTime.FromMicroseconds(13));
  Settings:=TMediaVideoPipeSettings.Create(16, 16, TMediaRate.Create(25, 1));
  Settings.Threads:=1;
  Settings.AutoConvert:=False;
  Settings.MaxPending:=1;
  Settings.TimeBase:=TMediaRate.Create(1, 1000000);
  SetLength(Steps, 1);
  Steps[0]:=TMediaVideoFilter.Custom('settb=expr=1/10000000,setpts=PTS+1');
  Pipe:=TMediaFilters.CreateVideo(Steps, Settings);
  Pipe.Submit(Frame);
  Check(Pipe.Receive(Output), 'No filtered picture');
  Picture:=TMediaFrames.Picture(Output);
  Check((Picture.TimeBase.Denominator = 10000000) AND (Picture.TimeBase.Numerator = 1) AND (Picture.PresentationTicks.Value = 131) AND
    (Picture.Timestamp.Microseconds = 13), 'A tick smaller than one microsecond was lost');
  Refused:=False;
  try
    Pipe.Submit(Picture);
  except
    on E: EFFmpegMediaError do
      Refused:=E.Category = mecInvalidSettings;
  end;
  Check(Refused, 'Wrong input clock accepted');

  Settings.TimeBase:=Picture.TimeBase;
  Steps[0]:=TMediaVideoFilter.FlipHorizontal;
  Pipe:=TMediaFilters.CreateVideo(Steps, Settings);
  Pipe.Submit(Picture);
  Check(Pipe.Receive(Output) AND (TMediaFrames.Picture(Output).PresentationTicks.Value = 131), 'Input ticks rounded');
  Pipe.Finish;
  Check(NOT Pipe.Receive(Output), 'Unexpected delayed output');

  Pipe:=TMediaFilters.CreateVideo(Steps, Settings);
  Pipe.Submit(Picture);
  Refused:=False;
  try
    Pipe.Submit(Picture);
  except
    on E: EFFmpegMediaError do
      Refused:=E.Category = mecUnsupported;
  end;
  Check(Refused, 'Pending output limit ignored');
end;

begin
  try
    CheckRows;
    CheckToneMapping;
    CheckTicks;
    WriteLn('PASS: padded direct writes, PQ and HLG, verified storage, exact filter ticks and pending limit');
  except
    on E: Exception do
    begin
      WriteLn('FAIL: ', E.ClassName, ': ', E.Message);
      ExitCode:=1;
    end;
  end;
end.
