program JoinFiles;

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
  TFFmpeg.Media.Join;

procedure Run;
var
  Sources: TMediaStrings;
  Joined: TMediaJoinResult;
  I: Integer;
begin
  if ParamCount < 3 then
    raise Exception.Create('Usage: JoinFiles output input1 input2 [more inputs]; copies equal formats, otherwise converts, no overwrite');
  SetLength(Sources, ParamCount - 1);
  for I:=0 to Length(Sources) - 1 do
    Sources[I]:=ParamStr(I + 2);
  Joined:=TMediaJoin.Files(Sources, ParamStr(1));
  if Joined.Copied then
    WriteLn('Copied without encoding')
  else
    WriteLn('Converted, because ', Joined.Reason);
  for I:=0 to Length(Sources) - 1 do
    WriteLn(Joined.Positions[I].Seconds:0:3, '  ', Sources[I]);
  WriteLn('Duration ', Joined.Duration.Seconds:0:3, ' seconds');
end;

begin
  try
    Run;
  except
    on E: Exception do
    begin
      WriteLn(E.ClassName, ': ', E.Message);
      Halt(1);
    end;
  end;
end.
