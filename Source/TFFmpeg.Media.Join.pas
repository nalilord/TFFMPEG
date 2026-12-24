unit TFFmpeg.Media.Join;

interface

uses
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Events,
  TFFmpeg.Media.Tracks,
  TFFmpeg.Media.Convert;

type
  // Copying is lossless and fast, but needs files with the same formats.
  // mjmAutomatic copies where that gives exactly what was asked for, and otherwise
  // converts; the result tells which and why.
  TMediaJoinMode = (mjmAutomatic, mjmCopy, mjmConvert);
  // mjcFiles makes a chapter of every part, mjcSource keeps the parts' own ones.
  TMediaJoinChapters = (mjcFiles, mjcSource, mjcNone);

  TMediaJoinPart = record
  private
    FFilename: String;
    FTitle: String;
    FStart: TMediaTime;
    FDuration: TMediaTime;
  public
    class function Create(const AFilename: String): TMediaJoinPart; overload; static;
    class function Create(const AFilename: String; const AStart, ADuration: TMediaTime): TMediaJoinPart; overload; static;
    property Filename: String read FFilename write FFilename;
    // Chapter title; empty uses the file name without its extension.
    property Title: String read FTitle write FTitle;
    // Exact when converting. mjmCopy begins at the keyframe before Start.
    property Start: TMediaTime read FStart write FStart;
    property Duration: TMediaTime read FDuration write FDuration;
  end;
  TMediaJoinParts = Array of TMediaJoinPart;

  TMediaJoinSettings = record
  private
    FMode: TMediaJoinMode;
    FChapters: TMediaJoinChapters;
    FOverwrite: Boolean;
    FConvert: TMediaAVConvertSettings;
  public
    // Converts, if necessary, to H.264 and AAC.
    class function Default: TMediaJoinSettings; static;
    procedure Validate;
    property Mode: TMediaJoinMode read FMode write FMode;
    property Chapters: TMediaJoinChapters read FChapters write FChapters;
    property Overwrite: Boolean read FOverwrite write FOverwrite;
    // Used when converting. The size, rate and color follow the first file unless
    // set here. The container always follows the destination extension; if it cannot
    // hold a codec, its usual one is used, such as FLAC in a .flac file. Input,
    // Output.Metadata, MetadataPolicy and the progress interval also apply when copying.
    //
    // AudioTracks and SubtitleTracks select tracks in every file, also when copying.
    // Tracks with the same language and purpose, such as commentary or forced,
    // continue each other; a Streams list means the same numbers in every file.
    // Sound that a file lacks becomes silence, which needs conversion, and missing
    // subtitles stay empty. SubtitleFiles and BurnIn.FromFile count from the
    // beginning of the joined file and need conversion.
    property Convert: TMediaAVConvertSettings read FConvert write FConvert;
  end;

  TMediaJoinResult = record
  private
    FCopied: Boolean;
    FReason: String;
    FDuration: TMediaTime;
    FPositions: TMediaTimes;
    FTracks: TMediaConvertedTracks;
    FElapsedMilliseconds: UInt64;
  public
    property Copied: Boolean read FCopied write FCopied;
    // Why the files could not be copied; empty if they were or none was tried.
    property Reason: String read FReason write FReason;
    property Duration: TMediaTime read FDuration write FDuration;
    // Where every part begins in the output.
    property Positions: TMediaTimes read FPositions write FPositions;
    // Tracks of the output and those left out. SourceIndex is always -1, since
    // every file may number them differently.
    property Tracks: TMediaConvertedTracks read FTracks write FTracks;
    property ElapsedMilliseconds: UInt64 read FElapsedMilliseconds write FElapsedMilliseconds;
  end;

  // Joins the default video and audio stream of every file, and further tracks if
  // selected. If the first file has no video, only the sound is joined. Files
  // without sound become silent parts.
  TMediaJoin = class sealed
  public
    class function Files(const ASources: Array of String; const ADestination: String): TMediaJoinResult; overload; static;
    class function Files(const ASources: Array of String; const ADestination: String; const ASettings: TMediaJoinSettings;
      AProgress: TMediaProgressCallback = nil; const AToken: IMediaCancellationToken = nil;
      AEvents: TMediaEvents = nil): TMediaJoinResult; overload; static;
    class function Parts(const AParts: Array of TMediaJoinPart; const ADestination: String; const ASettings: TMediaJoinSettings;
      AProgress: TMediaProgressCallback = nil; const AToken: IMediaCancellationToken = nil;
      AEvents: TMediaEvents = nil): TMediaJoinResult; static;
  end;

implementation

uses
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Internal.Events,
  TFFmpeg.Media.Internal.Join;

class function TMediaJoinPart.Create(const AFilename: String): TMediaJoinPart;
begin
  Result:=Create(AFilename, TMediaTime.Unknown, TMediaTime.Unknown);
end;

class function TMediaJoinPart.Create(const AFilename: String; const AStart, ADuration: TMediaTime): TMediaJoinPart;
begin
  Result:=Default(TMediaJoinPart);
  Result.FFilename:=AFilename;
  Result.FStart:=AStart;
  Result.FDuration:=ADuration;
end;

class function TMediaJoinSettings.Default: TMediaJoinSettings;
begin
  Result:=System.Default(TMediaJoinSettings);
  Result.FConvert:=TMediaAVConvertSettings.H264AACMP4;
end;

procedure TMediaJoinSettings.Validate;
begin
  FConvert.Validate;
  if NOT (FMode IN [mjmAutomatic, mjmCopy, mjmConvert]) OR NOT (FChapters IN [mjcFiles, mjcSource, mjcNone]) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Join', 'Unsupported mode or chapter policy');
  if FConvert.Start.Valid OR FConvert.Duration.Valid then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Join', 'Set ranges on the parts, not on the conversion');
end;

class function TMediaJoin.Files(const ASources: Array of String; const ADestination: String): TMediaJoinResult;
begin
  Result:=Files(ASources, ADestination, TMediaJoinSettings.Default);
end;

class function TMediaJoin.Files(const ASources: Array of String; const ADestination: String; const ASettings: TMediaJoinSettings;
  AProgress: TMediaProgressCallback; const AToken: IMediaCancellationToken; AEvents: TMediaEvents): TMediaJoinResult;
var
  Items: TMediaJoinParts;
  I: Integer;
begin
  SetLength(Items, Length(ASources));
  for I:=0 to High(ASources) do
    Items[I]:=TMediaJoinPart.Create(ASources[I]);
  Result:=Parts(Items, ADestination, ASettings, AProgress, AToken, AEvents);
end;

class function TMediaJoin.Parts(const AParts: Array of TMediaJoinPart; const ADestination: String; const ASettings: TMediaJoinSettings;
  AProgress: TMediaProgressCallback; const AToken: IMediaCancellationToken; AEvents: TMediaEvents): TMediaJoinResult;
var
  Scope: TMediaEventScope;
begin
  Scope:=TMediaEventScope.Create('Join files', AEvents, AProgress);
  try
    try
      Result:=JoinParts(AParts, ADestination, ASettings, Scope.Callback, AToken);
    except
      Scope.Fail;
      raise;
    end;
    Scope.Complete;
  finally
    Scope.Free;
  end;
end;

end.
