program MediaLogSmoke;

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
  libavutil_log,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Events,
  TFFmpeg.Media.Log,
  TFFmpeg.Media.Reader,
  TFFmpeg.Media.Internal.LogText,
  MediaTestSupport;

type
  TWriter = class(TThread)
  protected
    procedure Execute; override;
  end;

const
  LINES = 2000;

procedure Check(ACondition: Boolean; const AMessage: String);
begin
  if NOT ACondition then
    raise Exception.Create(AMessage);
end;

procedure CheckConsole;
var
  Original: Integer;
begin
  Original:=av_log_get_level;
  try
    TMediaLog.SetConsoleLevel(mclFatal);
    Check(av_log_get_level = AV_LOG_FATAL, 'Fatal console threshold');
    TMediaLog.SetConsoleLevel(mclQuiet);
    Check(av_log_get_level = AV_LOG_QUIET, 'Quiet console');
    TMediaLog.SetConsoleLevel(mclInfo);
    Check(av_log_get_level = AV_LOG_INFO, 'Info console threshold');
  finally
    av_log_set_level(Original);
  end;
end;

procedure Log(ALevel: Integer; const AText: AnsiString);
begin
  av_log(nil, ALevel, '%s', PAnsiChar(AText));
end;

procedure TWriter.Execute;
var
  I: Integer;
begin
  for I:=1 to LINES do
  begin
    // One line in two parts, while other threads do the same.
    Log(AV_LOG_WARNING, AnsiString('begin ' + IntToStr(NativeInt(Self)) + ' '));
    Log(AV_LOG_WARNING, AnsiString('end ' + IntToStr(NativeInt(Self)) + #10));
  end;
end;

procedure Expect(const ALog: IMediaLogReceiver; ALevel: TMediaMessageLevel; const AText: String);
var
  Item: TMediaMessage;
begin
  Check(ALog.Receive(Item), 'Missing message: ' + AText);
  Check((Item.Level = ALevel) AND (Item.Text = AText) AND Item.Native, 'Unexpected message: ' + Item.Text);
end;

procedure CheckReceiving;
var
  Log1, Log2, Small: IMediaLogReceiver;
  Item: TMediaMessage;
  I: Integer;
  Refused: Boolean;
begin
  Log1:=TMediaLog.Listen;
  Log2:=TMediaLog.Listen(mmlDebug);
  Small:=TMediaLog.Listen(mmlError, 3);
  Check(NOT Log1.Receive(Item), 'A message from nowhere');
  Log(AV_LOG_INFO, 'only for the second'#10);
  Log(AV_LOG_WARNING, 'for ');
  Log(AV_LOG_WARNING, 'both'#10);
  Log(AV_LOG_DEBUG, 'details'#10);
  Expect(Log1, mmlWarning, 'for both');
  Check(NOT Log1.Receive(Item), 'The level was ignored');
  Expect(Log2, mmlInfo, 'only for the second');
  Expect(Log2, mmlWarning, 'for both');
  Expect(Log2, mmlDebug, 'details');
  for I:=1 to 5 do
    Log(AV_LOG_ERROR, AnsiString('error ' + IntToStr(I) + #10));
  Check(Small.Dropped = 2, 'Wrong number of dropped messages');
  for I:=3 to 5 do
    Expect(Small, mmlError, 'error ' + IntToStr(I));
  Log2:=nil;
  Small:=nil;
  Log(AV_LOG_ERROR, 'still here'#10);
  for I:=1 to 5 do
    Expect(Log1, mmlError, 'error ' + IntToStr(I));
  Expect(Log1, mmlError, 'still here');
  Refused:=False;
  try
    TMediaLog.Listen(mmlInfo, 0);
  except
    on E: EFFmpegMediaError do
      Refused:=E.Category = mecInvalidSettings;
  end;
  Check(Refused, 'A receiver without room was accepted');
  Log(AV_LOG_ERROR, 'after a refusal'#10);
  Expect(Log1, mmlError, 'after a refusal');
end;

// Receivers come and go while four threads write.
procedure CheckThreads;
var
  Listener, Other: IMediaLogReceiver;
  Writers: Array[0..3] of TWriter;
  Item: TMediaMessage;
  Count, I, Space: Integer;
  Identity: String;
begin
  Listener:=TMediaLog.Listen(mmlWarning, 100000);
  for I:=0 to 3 do
    Writers[I]:=TWriter.Create(False);
  for I:=1 to 500 do
  begin
    Other:=TMediaLog.Listen(mmlWarning, 10);
    Other.Receive(Item);
    Other:=nil;
  end;
  for I:=0 to 3 do
  begin
    Writers[I].WaitFor;
    Writers[I].Free;
  end;
  Count:=0;
  while Listener.Receive(Item) do
  begin
    Inc(Count);
    Space:=Pos(' end ', Item.Text);
    Identity:=Copy(Item.Text, 7, Space - 7);
    Check((Space > 0) AND (Item.Text = 'begin ' + Identity + ' end ' + Identity), 'Threads mixed their lines: ' + Item.Text);
  end;
  Check((Count = 4 * LINES) AND (Listener.Dropped = 0), 'Lines were lost: ' + IntToStr(Count));
end;

procedure CheckOne(const ASource, AText, AExpected: String);
var
  Text: String;
begin
  Text:=AText;
  Check(CleanLogText(ASource, False, Text), 'Refused: ' + AText);
  Check(Text = AExpected, 'Cleaned to: ' + Text);
end;

procedure CheckSecrets;
var
  Text: String;
begin
  CheckOne('h264', 'error while decoding MB 12 34, bytestream -5', 'error while decoding MB 12 34, bytestream -5');
  CheckOne('mov,mp4', 'Opening ''film.mp4'' at 0:12.', 'Opening ''film.mp4'' at 0:12.');
  CheckOne('hls', 'Opening ''https://user:pw@host/live/key.ts'' for reading', 'Opening ''[hidden]'' for reading');
  CheckOne('https', 'Opening ''https://a.b/my key'' for reading', 'Opening ''[hidden]'' for reading');
  CheckOne('tcp', 'Connection to tcp://10.0.0.1:80?x=1 failed: Connection refused', 'Connection to [hidden] failed: Connection refused');
  CheckOne('tcp', 'Connection attempt to server port 80 failed', 'Connection attempt to [hidden] port 80 failed');
  CheckOne('udp', 'Address 192.168.1.20 port 5000', 'Address [hidden] port 5000');
  CheckOne('', 'bind to fe80::1:2:3', 'bind to [hidden]');
  CheckOne('rtmps', 'Server at live.example.org refused key=abc', 'Server at [hidden] refused [hidden]');
  CheckOne('srt', 'Unable to parse "passphrase" option value "very secret"', 'Unable to parse "passphrase" option value [hidden]');
  CheckOne('matroska', 'segment.ts?token=abc not found', '[hidden] not found');
  CheckOne('http', 'HTTP error 404 Not Found', 'HTTP error 404 Not Found');
  Text:='request: GET /secret';
  Check(NOT CleanLogText('http', True, Text), 'A request was shown');
end;

// What a real component reports about a real, damaged file.
procedure CheckComponent;
var
  Directory: TMediaTestDirectory;
  Listener: IMediaLogReceiver;
  Item: TMediaMessage;
  Content: TBytes;
  Failed, Named: Boolean;
  Stream: TFileStream;
begin
  Directory:=TMediaTestDirectory.Create;
  try
    Content:=nil;
    SetLength(Content, 4096);
    Content[3]:=24;
    Content[4]:=Ord('f');
    Content[5]:=Ord('t');
    Content[6]:=Ord('y');
    Content[7]:=Ord('p');
    Content[8]:=Ord('i');
    Content[9]:=Ord('s');
    Content[10]:=Ord('o');
    Content[11]:=Ord('m');
    Stream:=TFileStream.Create(Directory.FileName('broken.mp4'), fmCreate);
    try
      Stream.WriteBuffer(Content[0], Length(Content));
    finally
      Stream.Free;
    end;
    Listener:=TMediaLog.Listen(mmlInfo);
    Failed:=False;
    try
      TMediaReader.OpenFile(Directory.FileName('broken.mp4'), TMediaReaderSettings.Default);
    except
      on EFFmpegMediaError do
        Failed:=True;
    end;
    Named:=False;
    while Listener.Receive(Item) do
      Named:=Named OR (Pos('mov', Item.Source) = 1);
    Check(Failed AND Named, 'The component is missing');
  finally
    Directory.Free;
  end;
end;

begin
  try
    CheckConsole;
    CheckReceiving;
    CheckThreads;
    CheckSecrets;
    CheckComponent;
    WriteLn('PASS: log messages of all threads arrive whole and without addresses');
  except
    on E: Exception do
    begin
      WriteLn('FAIL: ', E.ClassName, ': ', E.Message);
      ExitCode:=1;
    end;
  end;
end.
