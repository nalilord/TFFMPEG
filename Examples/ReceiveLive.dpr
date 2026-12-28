program ReceiveLive;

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
  TFFmpeg.Media.Network,
  TFFmpeg.Media.Remux,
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
    Write(#13, AProgress.ProcessedTime.Seconds:0:1, ' s received ');
end;

procedure TConsole.Message(const AMessage: TMediaMessage);
begin
  WriteLn(AMessage.Text);
end;

procedure Run;
var
  Settings: TMediaRemuxSettings;
  Targets: Array of TMediaDestination;
  Events: TMediaEvents;
  Console: TConsole;
  I: Integer;
begin
  if ParamCount < 3 then
    raise Exception.Create('Usage: ReceiveLive address seconds destination1 [more destinations]; records a live stream or '
      + 'passes it on, for example ReceiveLive udp://239.1.1.1:5000 60 recording.mkv srt://host:9000');
  Settings:=TMediaLive.RelaySettings;
  Settings.Duration:=TMediaTime.FromSeconds(StrToInt(ParamStr(2)));
  SetLength(Targets, ParamCount - 2);
  for I:=0 to Length(Targets) - 1 do
    if Pos('://', ParamStr(I + 3)) > 0 then
      Targets[I]:=TMediaDestination.ToAddress(ParamStr(I + 3))
    else
      Targets[I]:=TMediaDestination.ToFile(ParamStr(I + 3));
  Console:=TConsole.Create;
  Events:=TMediaEvents.Create;
  try
    Events.NativeMessages:=False;
    Events.OnMessage:=Console.Message;
    TMediaLive.Relay(ParamStr(1), TMediaDestinations.Create(Targets), Settings, Console.Progress, nil, Events);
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
