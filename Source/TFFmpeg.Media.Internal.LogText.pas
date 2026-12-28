unit TFFmpeg.Media.Internal.LogText;

interface

// Takes addresses and secrets out of a message of FFmpeg. False when nothing of it
// may be shown.
function CleanLogText(const ASource: String; ADetailed: Boolean; var AText: String): Boolean;

implementation

uses
{$IFDEF FPC}
  SysUtils;
{$ELSE}
  System.SysUtils;
{$ENDIF}

const
  HIDDEN = '[hidden]';

function IsNetwork(const ASource: String): Boolean;
const
  NAMES: Array[0..13] of String = ('http', 'https', 'httpproxy', 'tcp', 'tls', 'udp', 'udplite', 'rtp', 'srtp', 'srt', 'libsrt', 'rtsp', 'crypto', 'rist');
var
  I: Integer;
begin
  Result:=(Pos('rtmp', LowerCase(ASource)) = 1) OR (Pos('librist', LowerCase(ASource)) = 1);
  for I:=0 to High(NAMES) do
    Result:=Result OR SameText(ASource, NAMES[I]);
end;

function IsNumericAddress(const AWord: String): Boolean;
var
  I, Dots, Colons: Integer;
begin
  Dots:=0;
  Colons:=0;
  for I:=1 to Length(AWord) do
    case AWord[I] of
      '0'..'9', 'a'..'f', 'A'..'F', '%': ;
      '.': Inc(Dots);
      ':': Inc(Colons);
      else Exit(False);
    end;
  Result:=(Dots = 3) OR (Colons >= 3);
end;

// A separator between other characters, unlike the colon at the end of a clause.
function HasInside(const AWord: String; ASeparator: Char): Boolean;
var
  Position: Integer;
begin
  Position:=Pos(ASeparator, AWord);
  Result:=(Position > 0) AND (Position < Length(AWord));
end;

function CleanLogText(const ASource: String; ADetailed: Boolean; var AText: String): Boolean;
var
  Clean, Part, Before, Previous, Bare: String;
  Network: Boolean;
  I, First, Value: Integer;

  procedure AddWord;
  var
    Secret: Boolean;
  begin
    Part:=Copy(AText, First, I - First);
    if Part = '' then
      Exit;
    Bare:=Part;
    while (Bare <> '') AND ((Bare[Length(Bare)] = ':') OR (Bare[Length(Bare)] = '.') OR (Bare[Length(Bare)] = '!')) do
      SetLength(Bare, Length(Bare) - 1);
    Secret:=(Pos('://', Bare) > 0) OR IsNumericAddress(Bare) OR ((Pos('?', Bare) > 0) AND (Pos('=', Bare) > 0));
    if Network then
      Secret:=Secret OR HasInside(Bare, '.') OR HasInside(Bare, ':') OR HasInside(Bare, '/') OR HasInside(Bare, '=') OR
        ((Previous = 'to') AND ((Pos('connect', Before) = 1) OR (Before = 'attempt'))) OR (Previous = 'host') OR (Previous = 'hostname') OR (Previous = 'domain') OR (Previous = 'by');
    if Secret AND (Bare <> '') then
      Clean:=Clean + HIDDEN + Copy(Part, Length(Bare) + 1, MaxInt)
    else
      Clean:=Clean + Part;
    Before:=Previous;
    Previous:=LowerCase(Bare);
  end;

begin
  Network:=IsNetwork(ASource);
  Result:=NOT (Network AND ADetailed);
  if NOT Result then
    Exit;
  // "Unable to parse option value" and the like quote what may be a password.
  if Pos('option', LowerCase(AText)) > 0 then
  begin
    Value:=Pos('value ', LowerCase(AText));
    if Value > 0 then
      AText:=Copy(AText, 1, Value + 5) + HIDDEN;
  end;
  if Network then
  begin
    // Anything in quotes comes from outside.
    First:=Pos('''', AText);
    if First > 0 then
    begin
      I:=Length(AText);
      while AText[I] <> '''' do
        Dec(I);
      if I > First then
        AText:=Copy(AText, 1, First) + HIDDEN + Copy(AText, I, MaxInt);
    end;
  end;

  Clean:='';
  Before:='';
  Previous:='';
  First:=1;
  I:=1;
  while I <= Length(AText) do
  begin
    case AText[I] of
      #0..' ', '''', '"', '(', ')', '[', ']', '<', '>', ',', ';':
        begin
          AddWord;
          Clean:=Clean + AText[I];
          First:=I + 1;
        end;
    end;
    Inc(I);
  end;
  AddWord;
  AText:=Clean;
end;

end.
