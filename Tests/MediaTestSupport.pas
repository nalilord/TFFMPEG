unit MediaTestSupport;

interface

const
  // A string has one byte per character on Unix with Free Pascal, in UTF-8.
{$IF Defined(FPC) AND Defined(UNIX)}
  A_UMLAUT = #$C3#$A4;
  O_UMLAUT = #$C3#$B6;
  U_UMLAUT = #$C3#$BC;
{$ELSE}
  A_UMLAUT = Char($E4);
  O_UMLAUT = Char($F6);
  U_UMLAUT = Char($FC);
{$ENDIF}

type
  TMediaTestDirectory = class
  private
    FPath: String;
  public
    constructor Create;
    destructor Destroy; override;
    function FileName(const AName: String): String;
    property Path: String read FPath;
  end;

// Use the full Unicode fixture on systems whose ANSI page cannot encode it.
procedure UseUTF8TestText;
function UnicodeTestText: String;

implementation

uses
{$IFDEF FPC}
  SysUtils;
{$ELSE}
  System.SysUtils;
{$ENDIF}

procedure UseUTF8TestText;
begin
{$IF Defined(FPC) AND Defined(MSWINDOWS)}
  SetMultiByteConversionCodePage(CP_UTF8);
  SetMultiByteFileSystemCodePage(CP_UTF8);
  SetMultiByteRTLFileSystemCodePage(CP_UTF8);
{$ENDIF}
end;

function UnicodeTestText: String;
begin
{$IFDEF FPC}
  Result:=String(UTF8Encode(UnicodeString(#$00E4 + #$4E2D)));
{$ELSE}
  Result:=#$00E4 + #$4E2D;
{$ENDIF}
end;

constructor TMediaTestDirectory.Create;
var
  Identifier: TGUID;
  TempPath: String;
  Candidate: String;
begin
  inherited Create;
  if CreateGUID(Identifier) <> 0 then
    raise Exception.Create('Cannot generate a unique test directory');
{$IFDEF FPC}
  TempPath:=GetTempDir;
{$ELSE}
  TempPath:=GetEnvironmentVariable('TEMP');
{$ENDIF}
  if TempPath = '' then
    raise Exception.Create('Temporary directory is unavailable');
  Candidate:=IncludeTrailingPathDelimiter(TempPath) + 'tffmpeg-' + GUIDToString(Identifier);
  if NOT CreateDir(Candidate) then
    raise Exception.Create('Cannot create test directory: ' + Candidate);
  FPath:=Candidate;
end;

destructor TMediaTestDirectory.Destroy;
var
  Search: TSearchRec;
begin
  // Tests keep files flat. Never recursively traverse links or unrelated paths.
  if FPath <> '' then
  begin
    if FindFirst(IncludeTrailingPathDelimiter(FPath) + '*', faAnyFile, Search) = 0 then
    try
      repeat
        if (Search.Attr AND faDirectory) = 0 then
          DeleteFile(IncludeTrailingPathDelimiter(FPath) + Search.Name);
      until FindNext(Search) <> 0;
    finally
      FindClose(Search);
    end;
    RemoveDir(FPath);
  end;
  inherited Destroy;
end;

function TMediaTestDirectory.FileName(const AName: String): String;
begin
  Result:='';
  if (AName = '') OR (ExtractFileName(AName) <> AName) OR (AName = '.') OR (AName = '..') then
    raise Exception.Create('Test filename must be a single path component');
  Result:=IncludeTrailingPathDelimiter(FPath) + AName;
end;

end.
