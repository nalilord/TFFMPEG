unit TFFmpeg.Media.Tracks;

interface

uses
  TFFmpeg.Media.Types;

type
  TMediaTrackIndexes = Array of Integer;
  TMediaTrackChoice = (mtcNone, mtcAll, mtcLanguages, mtcStreams);

  // Which tracks of one kind to keep. With All and Languages, a track that the
  // container cannot hold is left out with a warning; a listed stream fails.
  TMediaTrackSelection = record
  private
    FChoice: TMediaTrackChoice;
    FLanguages: TMediaStrings;
    FIndexes: TMediaTrackIndexes;
    function GetLanguages: TMediaStrings;
    function GetIndexes: TMediaTrackIndexes;
  public
    class function None: TMediaTrackSelection; static;
    class function All: TMediaTrackSelection; static;
    // Codes with two or three letters, such as de, deu, ger or pt-BR; und
    // selects tracks without a language.
    class function Languages(const ACodes: Array of String): TMediaTrackSelection; static;
    // Source stream indexes as in TMediaStreamInfo.Index, in output order.
    class function Streams(const AIndexes: Array of Integer): TMediaTrackSelection; static;
    procedure Validate;
    function Matches(const AStream: TMediaStreamInfo): Boolean;
    property Choice: TMediaTrackChoice read FChoice;
    property LanguageCodes: TMediaStrings read GetLanguages;
    property StreamIndexes: TMediaTrackIndexes read GetIndexes;
  end;

  // SRT, ASS, WebVTT or any other subtitle file that FFmpeg reads.
  TMediaSubtitleFile = record
  private
    FFilename: String;
    FLanguage: String;
    FTitle: String;
    FDefaultTrack: Boolean;
    FForced: Boolean;
    FOffset: TMediaTime;
    FCodePage: Integer;
  public
    class function Create(const AFilename: String; const ALanguage: String = ''; const ATitle: String = ''): TMediaSubtitleFile; static;
    procedure Validate;
    property Filename: String read FFilename write FFilename;
    property Language: String read FLanguage write FLanguage;
    property Title: String read FTitle write FTitle;
    property DefaultTrack: Boolean read FDefaultTrack write FDefaultTrack;
    property Forced: Boolean read FForced write FForced;
    // Added to every time in the file; negative shows the text earlier.
    property Offset: TMediaTime read FOffset write FOffset;
    // Zero reads Unicode, and Windows-1252 where the text is not valid UTF-8.
    property CodePage: Integer read FCodePage write FCodePage;
  end;
  TMediaSubtitleFiles = Array of TMediaSubtitleFile;

  // Text drawn into the picture. Needs FFmpeg's subtitles filter, see
  // TMediaCapabilities.HasFilter. Subtitles stored as pictures are not supported.
  TMediaBurnIn = record
  private
    FEnabled: Boolean;
    FStreamIndex: Integer;
    FSubtitleFile: TMediaSubtitleFile;
    FStyle: String;
  public
    class function None: TMediaBurnIn; static;
    // -1 selects the default subtitle track, otherwise the first one.
    class function Track(AStreamIndex: Integer = -1): TMediaBurnIn; static;
    class function FromFile(const AFile: TMediaSubtitleFile): TMediaBurnIn; overload; static;
    class function FromFile(const AFilename: String): TMediaBurnIn; overload; static;
    procedure Validate;
    property Enabled: Boolean read FEnabled;
    property StreamIndex: Integer read FStreamIndex;
    // Used instead of a track if its filename is not empty.
    property SubtitleFile: TMediaSubtitleFile read FSubtitleFile;
    // ASS fields that replace the ones in the subtitles, for example
    // FontName=Arial,FontSize=24,Outline=2.
    property Style: String read FStyle write FStyle;
  end;

  TMediaTrackAction = (mtaConverted, mtaCopied, mtaBurnedIn, mtaSkipped);

  // What a conversion did with a track.
  TMediaConvertedTrack = record
  private
    FKind: TMediaKind;
    FAction: TMediaTrackAction;
    FSourceIndex: Integer;
    FFilename: String;
    FOutputIndex: Integer;
    FCodecName: String;
    FLanguage: String;
    FReason: String;
  public
    property Kind: TMediaKind read FKind write FKind;
    property Action: TMediaTrackAction read FAction write FAction;
    // -1 for a track from a subtitle file.
    property SourceIndex: Integer read FSourceIndex write FSourceIndex;
    property Filename: String read FFilename write FFilename;
    // -1 unless converted or copied.
    property OutputIndex: Integer read FOutputIndex write FOutputIndex;
    // In the output; for skipped tracks in the source.
    property CodecName: String read FCodecName write FCodecName;
    property Language: String read FLanguage write FLanguage;
    // Why the track was skipped.
    property Reason: String read FReason write FReason;
  end;
  TMediaConvertedTracks = Array of TMediaConvertedTrack;

// Compares codes with two or three letters, without the region. An empty code
// is the undetermined language, und.
function SameLanguage(const ALeft, ARight: String): Boolean;

implementation

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  TFFmpeg.Media.Errors;

const
  // ISO 639: containers store three letters, some the bibliographic variant.
  LANGUAGE_CODES: Array[0..73] of String = (
    'de,deu,ger', 'en,eng', 'fr,fra,fre', 'es,spa', 'it,ita', 'pt,por', 'nl,nld,dut', 'da,dan', 'sv,swe', 'no,nor',
    'nb,nob', 'nn,nno', 'fi,fin', 'is,isl,ice', 'et,est', 'lv,lav', 'lt,lit', 'pl,pol', 'cs,ces,cze', 'sk,slk,slo',
    'sl,slv', 'hr,hrv', 'sr,srp', 'bs,bos', 'mk,mkd,mac', 'sq,sqi,alb', 'bg,bul', 'ro,ron,rum', 'hu,hun', 'el,ell,gre',
    'tr,tur', 'ru,rus', 'uk,ukr', 'be,bel', 'ka,kat,geo', 'hy,hye,arm', 'az,aze', 'kk,kaz', 'uz,uzb', 'mn,mon',
    'he,heb,iw', 'ar,ara', 'fa,fas,per', 'ur,urd', 'hi,hin', 'bn,ben', 'pa,pan', 'gu,guj', 'ta,tam', 'te,tel',
    'kn,kan', 'ml,mal', 'mr,mar', 'ne,nep', 'si,sin', 'th,tha', 'lo,lao', 'km,khm', 'my,mya,bur', 'vi,vie',
    'id,ind', 'ms,msa,may', 'tl,tgl', 'zh,zho,chi', 'ja,jpn', 'ko,kor', 'sw,swa', 'af,afr', 'ga,gle', 'cy,cym,wel',
    'eu,eus,baq', 'ca,cat', 'gl,glg', 'lb,ltz');

function SameLanguage(const ALeft, ARight: String): Boolean;

  function Normalized(const ACode: String): String;
  var
    I: Integer;
  begin
    Result:=LowerCase(Trim(ACode));
    for I:=1 to Length(Result) do
      if (Result[I] = '-') OR (Result[I] = '_') then
      begin
        Result:=Copy(Result, 1, I - 1);
        Break;
      end;
    if Result = '' then
      Result:='und';
    for I:=0 to High(LANGUAGE_CODES) do
      if Pos(',' + Result + ',', ',' + LANGUAGE_CODES[I] + ',') > 0 then
        Exit(Copy(LANGUAGE_CODES[I], 1, 2));
  end;

begin
  Result:=Normalized(ALeft) = Normalized(ARight);
end;

class function TMediaTrackSelection.None: TMediaTrackSelection;
begin
  Result:=Default(TMediaTrackSelection);
end;

class function TMediaTrackSelection.All: TMediaTrackSelection;
begin
  Result:=Default(TMediaTrackSelection);
  Result.FChoice:=mtcAll;
end;

class function TMediaTrackSelection.Languages(const ACodes: Array of String): TMediaTrackSelection;
var
  I: Integer;
begin
  Result:=Default(TMediaTrackSelection);
  Result.FChoice:=mtcLanguages;
  SetLength(Result.FLanguages, Length(ACodes));
  for I:=0 to High(ACodes) do
    Result.FLanguages[I]:=ACodes[I];
end;

class function TMediaTrackSelection.Streams(const AIndexes: Array of Integer): TMediaTrackSelection;
var
  I: Integer;
begin
  Result:=Default(TMediaTrackSelection);
  Result.FChoice:=mtcStreams;
  SetLength(Result.FIndexes, Length(AIndexes));
  for I:=0 to High(AIndexes) do
    Result.FIndexes[I]:=AIndexes[I];
end;

procedure TMediaTrackSelection.Validate;
var
  I, J: Integer;
begin
  if (FChoice = mtcLanguages) AND (Length(FLanguages) = 0) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Select tracks', 'At least one language is required');
  for I:=0 to Length(FLanguages) - 1 do
    if Length(Trim(FLanguages[I])) < 2 then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Select tracks', 'Invalid language code: ' + FLanguages[I]);
  if (FChoice = mtcStreams) AND (Length(FIndexes) = 0) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Select tracks', 'At least one stream is required');
  for I:=0 to Length(FIndexes) - 1 do
  begin
    if FIndexes[I] < 0 then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Select tracks', 'Stream indexes cannot be negative');
    for J:=0 to I - 1 do
      if FIndexes[I] = FIndexes[J] then
        raise EFFmpegMediaError.Create(mecInvalidSettings, 'Select tracks', 'Stream ' + IntToStr(FIndexes[I]) + ' is listed twice');
  end;
end;

function TMediaTrackSelection.Matches(const AStream: TMediaStreamInfo): Boolean;
var
  I: Integer;
begin
  Result:=FChoice = mtcAll;
  if FChoice = mtcLanguages then
    for I:=0 to Length(FLanguages) - 1 do
      Result:=Result OR SameLanguage(FLanguages[I], AStream.Language);
  if FChoice = mtcStreams then
    for I:=0 to Length(FIndexes) - 1 do
      Result:=Result OR (FIndexes[I] = AStream.Index);
end;

function TMediaTrackSelection.GetLanguages: TMediaStrings;
begin
  Result:=Copy(FLanguages);
end;

function TMediaTrackSelection.GetIndexes: TMediaTrackIndexes;
begin
  Result:=Copy(FIndexes);
end;

class function TMediaSubtitleFile.Create(const AFilename, ALanguage, ATitle: String): TMediaSubtitleFile;
begin
  Result:=Default(TMediaSubtitleFile);
  Result.FFilename:=AFilename;
  Result.FLanguage:=ALanguage;
  Result.FTitle:=ATitle;
  Result.FOffset:=TMediaTime.FromMicroseconds(0);
end;

procedure TMediaSubtitleFile.Validate;
begin
  if (FFilename = '') OR (Pos(#0, FFilename + FLanguage + FTitle) > 0) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Subtitle file', 'A filename and text without NUL are required');
  if (FCodePage < 0) OR (FCodePage > 65535) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Subtitle file', 'Invalid code page');
  if FOffset.Valid AND (Abs(FOffset.Microseconds) > High(Int64) DIV 8) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Subtitle file', 'The offset is too large');
end;

class function TMediaBurnIn.None: TMediaBurnIn;
begin
  Result:=Default(TMediaBurnIn);
end;

class function TMediaBurnIn.Track(AStreamIndex: Integer): TMediaBurnIn;
begin
  Result:=Default(TMediaBurnIn);
  Result.FEnabled:=True;
  Result.FStreamIndex:=AStreamIndex;
end;

class function TMediaBurnIn.FromFile(const AFile: TMediaSubtitleFile): TMediaBurnIn;
begin
  Result:=Track(-1);
  Result.FSubtitleFile:=AFile;
  // An empty filename must not silently mean a track.
  AFile.Validate;
end;

class function TMediaBurnIn.FromFile(const AFilename: String): TMediaBurnIn;
begin
  Result:=FromFile(TMediaSubtitleFile.Create(AFilename));
end;

procedure TMediaBurnIn.Validate;
begin
  if NOT FEnabled then
    Exit;
  if FStreamIndex < -1 then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Burn in subtitles', 'Invalid stream index');
  if Pos(#0, FStyle) > 0 then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Burn in subtitles', 'The style cannot contain NUL');
  if FSubtitleFile.Filename <> '' then
    FSubtitleFile.Validate;
end;

end.
