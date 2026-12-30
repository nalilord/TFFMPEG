program MediaDirectVideoSmoke;

{$APPTYPE CONSOLE}

uses
{$IFDEF FPC}
  {$IFDEF UNIX}
  cthreads,
  {$ENDIF}
  SysUtils,
{$ELSE}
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
    CheckTicks;
    WriteLn('PASS: padded direct writes, verified storage, exact filter ticks and pending limit');
  except
    on E: Exception do
    begin
      WriteLn('FAIL: ', E.ClassName, ': ', E.Message);
      ExitCode:=1;
    end;
  end;
end.
