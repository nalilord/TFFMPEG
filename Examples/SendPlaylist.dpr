program SendPlaylist;

{$APPTYPE CONSOLE}

uses
{$IFDEF FPC}
{$IFDEF UNIX}
  cthreads,
{$ENDIF}
  SysUtils,
  Classes,
{$ELSE}
  System.SysUtils,
  System.Classes,
{$ENDIF}
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Events,
  TFFmpeg.Media.Playlist,
  TFFmpeg.Media.Live;

type
  // Sends in the background while the main thread reads commands.
  TPlayout = class(TThread)
  private
    FList: IMediaPlaylist;
    FAddress: String;
    FFiller: String;
    procedure Message(const AMessage: TMediaMessage);
  protected
    procedure Execute; override;
  public
    constructor Create(const AList: IMediaPlaylist; const AAddress, AFiller: String);
  end;

constructor TPlayout.Create(const AList: IMediaPlaylist; const AAddress, AFiller: String);
begin
  FList:=AList;
  FAddress:=AAddress;
  FFiller:=AFiller;
  inherited Create(False);
end;

procedure TPlayout.Message(const AMessage: TMediaMessage);
begin
  WriteLn(AMessage.Text);
end;

procedure TPlayout.Execute;
var
  Settings: TMediaPlaylistSettings;
  Events: TMediaEvents;
begin
  Events:=TMediaEvents.Create;
  try
    Events.NativeMessages:=False;
    Events.OnMessage:=Message;
    Settings:=TMediaPlaylistSettings.Create(1280, 720, TMediaRate.Create(25, 1));
    Settings.Filler:=FFiller;
    try
      TMediaLive.SendPlaylist(FList, FAddress, Settings, nil, nil, Events);
      WriteLn('The playlist has ended');
    except
      on E: Exception do
        WriteLn(E.ClassName, ': ', E.Message);
    end;
  finally
    Events.Free;
  end;
end;

procedure Show(const AList: IMediaPlaylist);
var
  Entries: TMediaPlaylistEntries;
  I: Integer;
begin
  if AList.Current.ID > 0 then
  begin
    Write('Playing ', AList.Current.ID);
    if AList.Remaining.Valid then
      Write(', ', AList.Remaining.Seconds:0:1, ' s left');
    WriteLn;
  end;
  Entries:=AList.Entries;
  for I:=0 to Length(Entries) - 1 do
    WriteLn('Waiting ', Entries[I].ID, ' ', Entries[I].Item.Address);
end;

procedure Run;
var
  List: IMediaPlaylist;
  Playout: TPlayout;
  Line, Command, Value: String;
  I: Integer;
begin
  if ParamCount < 1 then
    raise Exception.Create('Usage: SendPlaylist address [filler]; then add files or live addresses by typing: '
      + 'add name, now number, remove number, skip, list, finish or stop');
  List:=TMediaPlaylists.Create;
  Playout:=TPlayout.Create(List, ParamStr(1), ParamStr(2));
  try
    while NOT Playout.Finished do
    begin
      ReadLn(Line);
      Line:=Trim(Line);
      I:=Pos(' ', Line + ' ');
      Command:=LowerCase(Copy(Line, 1, I - 1));
      Value:=Trim(Copy(Line, I, MaxInt));
      if (Command = 'add') AND (Pos('://', Value) > 0) then
        WriteLn('Number ', List.Add(TMediaPlaylistItem.FromAddress(Value)))
      else
      if (Command = 'add') AND (Value <> '') then
        WriteLn('Number ', List.Add(TMediaPlaylistItem.FromFile(Value)))
      else
      if (Command = 'now') AND NOT List.PlayNow(StrToIntDef(Value, 0)) then
        WriteLn('No such item is waiting')
      else
      if (Command = 'remove') AND NOT List.Remove(StrToIntDef(Value, 0)) then
        WriteLn('No such item is waiting')
      else
      if Command = 'skip' then
        List.Skip
      else
      if Command = 'list' then
        Show(List)
      else
      if Command = 'finish' then
      begin
        List.Finish;
        Break;
      end else
      if (Command = 'stop') OR Eof then
      begin
        List.Stop;
        Break;
      end;
    end;
    Playout.WaitFor;
  finally
    Playout.Free;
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
