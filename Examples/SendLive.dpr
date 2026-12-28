program SendLive;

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
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Events,
  TFFmpeg.Media.Join,
  TFFmpeg.Media.Live;

type
  TConsole = class
  public
    procedure Progress(const AProgress: TMediaProgress);
    procedure Message(const AMessage: TMediaMessage);
  end;

procedure TConsole.Progress(const AProgress: TMediaProgress);
begin
  if AProgress.ProcessedTime.Valid then
    Write(#13, AProgress.ProcessedTime.Seconds:0:1, ' s sent ');
end;

procedure TConsole.Message(const AMessage: TMediaMessage);
begin
  WriteLn(AMessage.Text);
end;

procedure Run;
var
  Sources: TMediaStrings;
  Events: TMediaEvents;
  Console: TConsole;
  I: Integer;
begin
  if ParamCount < 2 then
    raise Exception.Create('Usage: SendLive address input1 [more inputs]; sends the files in real time, for example to '
      + 'udp://239.1.1.1:5000, srt://host:9000 or rtmp://host/app/key');
  SetLength(Sources, ParamCount - 1);
  for I:=0 to Length(Sources) - 1 do
    Sources[I]:=ParamStr(I + 2);
  Console:=TConsole.Create;
  Events:=TMediaEvents.Create;
  try
    Events.NativeMessages:=False;
    Events.OnMessage:=Console.Message;
    TMediaLive.SendFiles(Sources, ParamStr(1), TMediaLive.DefaultSettings, Console.Progress, nil, Events);
    WriteLn;
  finally
    Events.Free;
    Console.Free;
  end;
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
