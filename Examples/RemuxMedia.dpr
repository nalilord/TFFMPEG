program RemuxMedia;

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
  TFFmpeg.Media,
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Events,
  TFFmpeg.Media.Remux;

type
  TConsoleEvents = class
  public
    procedure Progress(const AProgress: TMediaProgress);
    procedure Status(const AChange: TMediaStatusChange);
    procedure Message(const AMessage: TMediaMessage);
  end;

procedure TConsoleEvents.Progress(const AProgress: TMediaProgress);
begin
  if AProgress.Percent.Known AND AProgress.RemainingMilliseconds.Known then
    WriteLn(AProgress.Percent.Value, '%, ', AProgress.Speed:0:1, 'x, ',
      AProgress.RemainingMilliseconds.Value DIV 1000, ' s remaining');
end;

procedure TConsoleEvents.Status(const AChange: TMediaStatusChange);
const
  NAMES: Array[TMediaStatus] of String = ('opening', 'processing', 'finalizing', 'completed', 'cancelled', 'timed out', 'failed');
begin
  WriteLn(AChange.Operation, ': ', NAMES[AChange.Status]);
end;

procedure TConsoleEvents.Message(const AMessage: TMediaMessage);
const
  LEVELS: Array[TMediaMessageLevel] of String = ('debug', 'info', 'warning', 'error');
begin
  WriteLn('[', LEVELS[AMessage.Level], '] ', AMessage.Source, ': ', AMessage.Text);
end;

procedure Run;
var
  Settings: TMediaRemuxSettings;
  Events: TMediaEvents;
  Handlers: TConsoleEvents;
  Remuxed: TMediaRemuxResult;
  Format: TFormatSettings;
  I: Integer;
begin
  if ParamCount < 2 then
    raise Exception.Create('Usage: RemuxMedia input output [--start seconds] [--duration seconds] [--audio]; no re-encoding, no overwrite');
{$IFDEF FPC}
  Format:=DefaultFormatSettings;
{$ELSE}
  Format:=TFormatSettings.Create;
{$ENDIF}
  Format.DecimalSeparator:='.';
  Settings:=TMediaRemuxSettings.Default;
  I:=3;
  while I <= ParamCount do
  begin
    if ParamStr(I) = '--audio' then
      Settings.Kinds:=[mkAudio]
    else
    if (ParamStr(I) = '--start') AND (I < ParamCount) then
    begin
      Inc(I);
      Settings.Start:=TMediaTime.FromSeconds(StrToFloat(ParamStr(I), Format));
    end else
    if (ParamStr(I) = '--duration') AND (I < ParamCount) then
    begin
      Inc(I);
      Settings.Duration:=TMediaTime.FromSeconds(StrToFloat(ParamStr(I), Format));
    end else
      raise Exception.Create('Unknown option: ' + ParamStr(I));
    Inc(I);
  end;

  Handlers:=TConsoleEvents.Create;
  Events:=TMediaEvents.Create;
  try
    Events.OnProgress:=Handlers.Progress;
    Events.OnStatus:=Handlers.Status;
    Events.OnMessage:=Handlers.Message;
    Remuxed:=TFFmpegMedia.RemuxFile(ParamStr(1), ParamStr(2), Settings, nil, nil, Events);
    WriteLn('Copied ', Remuxed.Packets, ' packets (', Remuxed.Bytes, ' bytes) from ', Remuxed.ActualStart.Seconds:0:3,
      ' s, duration ', Remuxed.Duration.Seconds:0:3, ' s, to ', Remuxed.MuxerName);
  finally
    Events.Free;
    Handlers.Free;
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
