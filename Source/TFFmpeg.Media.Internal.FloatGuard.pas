unit TFFmpeg.Media.Internal.FloatGuard;

interface

uses
{$IFDEF FPC}
  Math;
{$ELSE}
  System.Math;
{$ENDIF}

type
  // FFmpeg expects floating-point operations never to trap. Free Pascal and older
  // Delphi versions let them raise. Belongs around native calls that calculate.
  TMediaFloatGuard = record
  private
    FMask: TFPUExceptionMask;
    FChanged: Boolean;
  public
    procedure Enter;
    procedure Leave;
  end;

implementation

const
  EVERYTHING = [exInvalidOp, exDenormalized, exZeroDivide, exOverflow, exUnderflow, exPrecision];

procedure TMediaFloatGuard.Enter;
begin
  FMask:=GetExceptionMask;
  FChanged:=(EVERYTHING - FMask) <> [];
  if FChanged then
    SetExceptionMask(FMask + EVERYTHING);
end;

procedure TMediaFloatGuard.Leave;
begin
  if FChanged then
    SetExceptionMask(FMask);
  FChanged:=False;
end;

end.
