program MediaPresentationDurationSmoke;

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
  TFFmpeg.Media.Types;

procedure Check(ACondition: Boolean; const AMessage: String);
begin
  if NOT ACondition then raise Exception.Create(AMessage);
  WriteLn('PASS ', AMessage);
end;

procedure Known(const AFormat: String; AStart, ADuration, AExpected: Int64);
var
  Info: TMediaInfo;
  Value: TMediaTime;
begin
  Info:=Default(TMediaInfo);
  Info.FormatName:=AFormat;
  Info.StartTime:=TMediaTime.FromMicroseconds(AStart);
  Info.Duration:=TMediaTime.FromMicroseconds(ADuration);
  Value:=Info.PresentationDuration;
  Check(Value.Valid AND (Value.Microseconds = AExpected), AFormat + ' has its explicit presentation span');
  Check((Info.StartTime.Microseconds = AStart) AND (Info.Duration.Microseconds = ADuration), 'raw source clock fields stay unchanged');
end;

procedure Run;
var
  Info: TMediaInfo;
begin
  Known('matroska,webm', 3000000, 11000000, 8000000);
  Known('webm', 3000000, 11000000, 8000000);
  Known('MATROSKA', 1, 40001, 40000);
  Known('matroska', 0, 8000000, 8000000);
  Known('mov,mp4,m4a,3gp,3g2,mj2', 3000000, 8000000, 8000000);
  Known('mpegts', 1400000, 8000000, 8000000);
  Known('wav', 3000000, 8000000, 8000000);
  Known('notmatroska', 3000000, 8000000, 8000000);
  Known('matroska', -1000000, 8000000, 8000000);
  Info:=Default(TMediaInfo);
  Info.FormatName:='matroska';
  Check(NOT Info.PresentationDuration.Valid, 'unknown source duration stays unknown');
  Info.Duration:=TMediaTime.FromMicroseconds(8000000);
  Check(Info.PresentationDuration.Valid AND (Info.PresentationDuration.Microseconds = 8000000), 'unknown source origin retains raw duration');
  Info.StartTime:=TMediaTime.FromMicroseconds(8000000);
  Check(NOT Info.PresentationDuration.Valid, 'empty source-coordinate span is unknown');
  Info.StartTime:=TMediaTime.FromMicroseconds(9000000);
  Check(NOT Info.PresentationDuration.Valid, 'reversed source-coordinate span is unknown');
end;

begin
  try
    Run;
  except
    on E: Exception do
    begin
      WriteLn(ErrOutput, E.ClassName, ': ', E.Message);
      Halt(1);
    end;
  end;
end.
