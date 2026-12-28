unit TFFmpeg.Media.Subtitles;

interface

uses
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Decoder,
  TFFmpeg.Media.Events,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Packets,
  TFFmpeg.Media.Tracks;

type
  TMediaSubtitleSaveSettings = record
  private
    FInput: TMediaInputSettings;
    FStreamIndex: Integer;
    FStart: TMediaTime;
    FDuration: TMediaTime;
    FOffset: TMediaTime;
    FCodePage: Integer;
    FOverwrite: Boolean;
  public
    class function Default: TMediaSubtitleSaveSettings; static;
    procedure Validate;
    property Input: TMediaInputSettings read FInput write FInput;
    // -1 selects the default subtitle track, otherwise the first one.
    property StreamIndex: Integer read FStreamIndex write FStreamIndex;
    // Range from the presentation start; the saved times begin at zero.
    property Start: TMediaTime read FStart write FStart;
    property Duration: TMediaTime read FDuration write FDuration;
    // Added to every time before cutting; negative shows the text earlier.
    property Offset: TMediaTime read FOffset write FOffset;
    // For text files, as in TMediaSubtitleFile.
    property CodePage: Integer read FCodePage write FCodePage;
    property Overwrite: Boolean read FOverwrite write FOverwrite;
  end;

  // A part of a subtitle stored as pictures, from DVD, Blu-ray or DVB.
  TMediaSubtitleRegion = record
    // Top left corner on the canvas.
    X: Integer;
    Y: Integer;
    // BGRA with straight alpha.
    Picture: IMediaPicture;
    Forced: Boolean;
  end;

  // Text or pictures to show from one time to another. Immutable. Times are those
  // of the packets, not moved to a start of zero.
  IMediaSubtitleCue = interface
    ['{3C9E51F4-A07B-4D62-8E15-B6F2D084C97A}']
    function GetStreamIndex: Integer;
    function GetStartTime: TMediaTime;
    function GetEndTime: TMediaTime;
    function GetText: String;
    function GetEventCount: Integer;
    function GetEvent(AIndex: Integer): String;
    function GetRegionCount: Integer;
    function GetRegion(AIndex: Integer): TMediaSubtitleRegion;
    function GetCanvasWidth: Integer;
    function GetCanvasHeight: Integer;
    function GetForced: Boolean;
    function GetClearsPrevious: Boolean;
    property StreamIndex: Integer read GetStreamIndex;
    property StartTime: TMediaTime read GetStartTime;
    // Unknown when the source does not say, as with Blu-ray, where the next cue
    // ends this one.
    property EndTime: TMediaTime read GetEndTime;
    // Without markup and drawings; lines are separated by #10.
    property Text: String read GetText;
    // The same with styles: ASS events as Matroska stores them, without times, for
    // renderers such as libass. Text of every format becomes one. ReadOrder, the
    // first field, starts again after Reset unless the script itself has it.
    property EventCount: Integer read GetEventCount;
    property Events[AIndex: Integer]: String read GetEvent;
    property RegionCount: Integer read GetRegionCount;
    property Regions[AIndex: Integer]: TMediaSubtitleRegion read GetRegion;
    // The area that regions are placed on, to be scaled to the picture. Zero for
    // text, and for DVD tracks that do not store it.
    property CanvasWidth: Integer read GetCanvasWidth;
    property CanvasHeight: Integer read GetCanvasHeight;
    // To be shown even when subtitles are off. A whole track can be forced too; see
    // the dispositions of its stream.
    property Forced: Boolean read GetForced;
    // Replaces everything shown before it. Without regions and text it only clears.
    // Cues without this mark may be on screen together.
    property ClearsPrevious: Boolean read GetClearsPrevious;
  end;

  IMediaSubtitleDecoder = interface(IMediaDecoder)
    ['{A86D2F17-4BC3-49E0-92D5-7E13C0F8B45A}']
    function GetScriptHeader: String;
    // A packet without anything to show gives no cue.
    function Receive(out ACue: IMediaSubtitleCue): TMediaStepStatus;
    // Styles and size of the ASS script that the events belong to. Every text format
    // has one; empty for pictures. A new track format may change it.
    property ScriptHeader: String read GetScriptHeader;
  end;

  TMediaSubtitles = class sealed
  public
    // Decodes packets step by step, for example from OpenFile or a film.
    class function CreateDecoder(const AFormat: IMediaTrackFormat): IMediaSubtitleDecoder; overload; static;
    // Settings for pictures must keep their defaults.
    class function CreateDecoder(const AFormat: IMediaTrackFormat; const ASettings: TMediaDecoderSettings): IMediaSubtitleDecoder; overload; static;
    // The packets of a subtitle file. Unlike TMediaPacketReader this converts other
    // encodings to UTF-8, with the code page as in TMediaSubtitleFile.
    class function OpenFile(const AFilename: String; ACodePage: Integer = 0): IMediaPacketReader; overload; static;
    class function OpenFile(const AFilename: String; ACodePage: Integer; const ASettings: TMediaInputSettings;
      const AToken: IMediaCancellationToken = nil): IMediaPacketReader; overload; static;
    // Saves a track of a film, or converts a subtitle file. The extension of the
    // destination selects the format, such as .srt, .ass or .vtt; .sup takes
    // Blu-ray pictures. Returns the number of entries.
    class function SaveFile(const ASource, ADestination: String): Int64; overload; static;
    class function SaveFile(const ASource, ADestination: String; const ASettings: TMediaSubtitleSaveSettings;
      const AToken: IMediaCancellationToken = nil; AEvents: TMediaEvents = nil): Int64; overload; static;
  end;

implementation

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  libavformat,
  TFFmpeg.Input,
  TFFmpeg.Utils,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Reader,
  TFFmpeg.Media.Internal.Decoder,
  TFFmpeg.Media.Internal.Events,
  TFFmpeg.Media.Internal.Files,
  TFFmpeg.Media.Internal.Native,
  TFFmpeg.Media.Internal.Packets,
  TFFmpeg.Media.Internal.Reader,
  TFFmpeg.Media.Internal.Subtitles;

class function TMediaSubtitleSaveSettings.Default: TMediaSubtitleSaveSettings;
begin
  Result:=System.Default(TMediaSubtitleSaveSettings);
  Result.FInput:=TMediaInputSettings.Default;
  Result.FStreamIndex:=-1;
  Result.FOffset:=TMediaTime.FromMicroseconds(0);
end;

procedure TMediaSubtitleSaveSettings.Validate;
begin
  FInput.Validate;
  if (FStreamIndex < -1) OR (FCodePage < 0) OR (FCodePage > 65535) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Save subtitles', 'Invalid stream index or code page');
  if (FStart.Valid AND ((FStart.Microseconds < 0) OR (FStart.Microseconds > High(Int64) DIV 8))) OR
    (FDuration.Valid AND ((FDuration.Microseconds <= 0) OR (FDuration.Microseconds > High(Int64) DIV 8))) OR
    (FOffset.Valid AND (Abs(FOffset.Microseconds) > High(Int64) DIV 8)) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Save subtitles', 'A nonnegative start and positive duration are required');
end;

// The time that readers and conversions call zero.
function PresentationStart(const AInfo: TMediaInfo): Int64;
var
  Streams: TMediaStreams;
  Video, Audio, I: Integer;
begin
  Result:=High(Int64);
  Video:=TMediaProbe.SelectStream(AInfo, mkVideo);
  Audio:=TMediaProbe.SelectStream(AInfo, mkAudio);
  Streams:=AInfo.Streams;
  for I:=0 to Length(Streams) - 1 do
    if ((Streams[I].Index = Video) OR (Streams[I].Index = Audio)) AND Streams[I].StartTime.Valid AND
      (Streams[I].StartTime.Microseconds < Result) then
      Result:=Streams[I].StartTime.Microseconds;
  if Result = High(Int64) then
    Result:=0;
end;

function MuxerFor(const ADestination: String): String;
var
  Format: PAVOutputFormat;
begin
  Format:=av_guess_format(nil, PAnsiChar(StringToUTF8String(ExtractFileName(ADestination))), nil);
  if NOT Assigned(Format) OR ((Format.flags AND AVFMT_NOFILE) <> 0) then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Save subtitles', 'No subtitle format matches the destination extension');
  Result:=UTF8PtrToString(Format.name);
end;

function Save(const ASource, ADestination: String; const ASettings: TMediaSubtitleSaveSettings; const AToken: IMediaCancellationToken): Int64;
var
  Operation: TMediaOperation;
  Input: TFFmpegInput;
  Output: TMediaLocalOutput;
  Info: TMediaInfo;
  Origin: Int64;
  Muxer: String;
begin
  ASettings.Validate;
  RequireDifferentFiles(ASource, ADestination);
  Muxer:=MuxerFor(ADestination);
  Input:=nil;
  Output:=nil;
  Operation:=TMediaOperation.Create(AToken, ASettings.Input.TimeoutMilliseconds);
  try
    Operation.Check('Save subtitles');
    Input:=OpenSubtitleFile(ASource, ASettings.CodePage, ASettings.Input, Operation);
    Info:=Snapshot(Input.FormatContext);
    Origin:=PresentationStart(Info);
    if ASettings.Offset.Valid then
      Dec(Origin, ASettings.Offset.Microseconds);
    Output:=TMediaLocalOutput.Create(ADestination, ASettings.Overwrite);
    Result:=WriteSubtitles(Input, FindSubtitleStream(Info, ASettings.StreamIndex), Output.Temporary, Muxer,
      TMediaTimeMap.Create(Origin, ASettings.Start, ASettings.Duration, 1), Operation);
    Operation.Check('Publish subtitles');
    Output.Publish;
  finally
    Input.Free;
    Output.Free;
    Operation.Free;
  end;
end;

class function TMediaSubtitles.CreateDecoder(const AFormat: IMediaTrackFormat): IMediaSubtitleDecoder;
begin
  Result:=CreateDecoder(AFormat, TMediaDecoderSettings.Default);
end;

class function TMediaSubtitles.CreateDecoder(const AFormat: IMediaTrackFormat; const ASettings: TMediaDecoderSettings): IMediaSubtitleDecoder;
begin
  Result:=OpenSubtitleDecoder(AFormat, ASettings);
end;

class function TMediaSubtitles.OpenFile(const AFilename: String; ACodePage: Integer): IMediaPacketReader;
begin
  Result:=OpenFile(AFilename, ACodePage, TMediaInputSettings.Default);
end;

class function TMediaSubtitles.OpenFile(const AFilename: String; ACodePage: Integer; const ASettings: TMediaInputSettings;
  const AToken: IMediaCancellationToken): IMediaPacketReader;
begin
  Result:=OpenSubtitleReader(AFilename, ACodePage, ASettings, AToken);
end;

class function TMediaSubtitles.SaveFile(const ASource, ADestination: String): Int64;
begin
  Result:=SaveFile(ASource, ADestination, TMediaSubtitleSaveSettings.Default);
end;

class function TMediaSubtitles.SaveFile(const ASource, ADestination: String; const ASettings: TMediaSubtitleSaveSettings;
  const AToken: IMediaCancellationToken; AEvents: TMediaEvents): Int64;
var
  Scope: TMediaEventScope;
begin
  Scope:=TMediaEventScope.Create('Save subtitles', AEvents, nil);
  try
    try
      Result:=Save(ASource, ADestination, ASettings, AToken);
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
