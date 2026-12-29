unit TFFmpeg.Media.Filters;

interface

uses
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Reader;

type
  TMediaAnchor = (manTopLeft, manTop, manTopRight, manLeft, manCenter, manRight, manBottomLeft, manBottom, manBottomRight);
  TMediaRotation = (mroClockwise90, mro180, mroClockwise270);

  // All filter times count from the start of the filtered output.
  TMediaTextSettings = record
  private
    FFontFile: String;
    FFontSize: Integer;
    FColorRGB: Cardinal;
    FOpacity: Double;
    FBoxOpacity: Double;
    FBoxColorRGB: Cardinal;
    FBoxPadding: Integer;
    FAnchor: TMediaAnchor;
    FMarginX: Integer;
    FMarginY: Integer;
    FStart: TMediaTime;
    FDuration: TMediaTime;
  public
    class function Create(AFontSize: Integer; AAnchor: TMediaAnchor = manBottom): TMediaTextSettings; static;
    // A TrueType or OpenType file. Empty selects Arial on Windows and the system's
    // sans-serif font elsewhere, if FFmpeg was built with fontconfig.
    property FontFile: String read FFontFile write FFontFile;
    property FontSize: Integer read FFontSize write FFontSize;
    property ColorRGB: Cardinal read FColorRGB write FColorRGB;
    property Opacity: Double read FOpacity write FOpacity;
    // A filled box behind the text; zero opacity draws none.
    property BoxOpacity: Double read FBoxOpacity write FBoxOpacity;
    property BoxColorRGB: Cardinal read FBoxColorRGB write FBoxColorRGB;
    property BoxPadding: Integer read FBoxPadding write FBoxPadding;
    property Anchor: TMediaAnchor read FAnchor write FAnchor;
    property MarginX: Integer read FMarginX write FMarginX;
    property MarginY: Integer read FMarginY write FMarginY;
    // Unknown shows it from the beginning or to the end.
    property Start: TMediaTime read FStart write FStart;
    property Duration: TMediaTime read FDuration write FDuration;
  end;

  TMediaOverlaySettings = record
  private
    FWidth: Integer;
    FHeight: Integer;
    FOpacity: Double;
    FAnchor: TMediaAnchor;
    FMarginX: Integer;
    FMarginY: Integer;
    FStart: TMediaTime;
    FDuration: TMediaTime;
  public
    class function Create(AAnchor: TMediaAnchor = manTopRight; AMargin: Integer = 16): TMediaOverlaySettings; static;
    // Zero keeps the size of the picture, or its proportions if only one is set.
    property Width: Integer read FWidth write FWidth;
    property Height: Integer read FHeight write FHeight;
    property Opacity: Double read FOpacity write FOpacity;
    property Anchor: TMediaAnchor read FAnchor write FAnchor;
    property MarginX: Integer read FMarginX write FMarginX;
    property MarginY: Integer read FMarginY write FMarginY;
    property Start: TMediaTime read FStart write FStart;
    property Duration: TMediaTime read FDuration write FDuration;
  end;

  // One step for pictures. They arrive upright, with square pixels.
  TMediaVideoFilter = record
  private
    FExpression: String;
    FPicture: IMediaVideoFrame;
    FPictureExpression: String;
    FPlanarExpression: String;
    FFadeOut: TMediaTime;
  public
    class function Crop(ALeft, ATop, AWidth, AHeight: Integer): TMediaVideoFilter; static;
    class function Rotate(ARotation: TMediaRotation): TMediaVideoFilter; static;
    class function FlipHorizontal: TMediaVideoFilter; static;
    class function FlipVertical: TMediaVideoFilter; static;
    // From and to black.
    class function FadeIn(const ADuration: TMediaTime): TMediaVideoFilter; static;
    // Without a start it ends with the output, whose duration must be known.
    class function FadeOut(const ADuration: TMediaTime): TMediaVideoFilter; overload; static;
    class function FadeOut(const ADuration, AStart: TMediaTime): TMediaVideoFilter; overload; static;
    class function Text(const AText: String; const ASettings: TMediaTextSettings): TMediaVideoFilter; static;
    // A logo or any other picture; its transparency is respected.
    class function Overlay(const APicture: IMediaVideoFrame; const ASettings: TMediaOverlaySettings): TMediaVideoFilter; overload; static;
    // Loads the file with its transparency; TMediaImages.LoadFile by default fills
    // transparent parts with a background.
    class function Overlay(const AFilename: String; const ASettings: TMediaOverlaySettings): TMediaVideoFilter; overload; static;
    // Any FFmpeg video filter description with one input and one output. It is
    // passed on unchecked and can open files; never build it from untrusted text.
    class function Custom(const AExpression: String): TMediaVideoFilter; static;
    // The FFmpeg description; lacks the times of an open-ended FadeOut.
    property Expression: String read FExpression;
    property Picture: IMediaVideoFrame read FPicture;
    property PictureExpression: String read FPictureExpression;
    // Replaces Expression for YUV pictures if not empty.
    property PlanarExpression: String read FPlanarExpression;
    property OpenFadeOut: TMediaTime read FFadeOut;
  end;

  TMediaAudioFilter = record
  private
    FExpression: String;
    FFadeOut: TMediaTime;
  public
    class function Volume(ADecibels: Double): TMediaAudioFilter; static;
    // Evens out the level continuously towards an integrated loudness (EBU R 128).
    // -23 suits broadcasting, -14 to -16 the web.
    class function Loudness(ALUFS: Double = -23; ATruePeakDB: Double = -1.5): TMediaAudioFilter; static;
    class function FadeIn(const ADuration: TMediaTime): TMediaAudioFilter; static;
    class function FadeOut(const ADuration: TMediaTime): TMediaAudioFilter; overload; static;
    class function FadeOut(const ADuration, AStart: TMediaTime): TMediaAudioFilter; overload; static;
    class function Custom(const AExpression: String): TMediaAudioFilter; static;
    property Expression: String read FExpression;
    property OpenFadeOut: TMediaTime read FFadeOut;
  end;

  // Applied in order.
  TMediaVideoFilters = Array of TMediaVideoFilter;
  TMediaAudioFilters = Array of TMediaAudioFilter;

  TMediaVideoPipeSettings = record
  private
    FWidth: Integer;
    FHeight: Integer;
    FFrameRate: TMediaRate;
    FTotalDuration: TMediaTime;
    FTimeBase: TMediaRate;
    FThreads: Integer;
    FAutoConvert: Boolean;
    FMaxPending: Integer;
  public
    class function Create(AWidth, AHeight: Integer; const AFrameRate: TMediaRate): TMediaVideoPipeSettings; static;
    property Width: Integer read FWidth;
    property Height: Integer read FHeight;
    property FrameRate: TMediaRate read FFrameRate;
    property TotalDuration: TMediaTime read FTotalDuration write FTotalDuration;
    // Unknown uses microseconds. Otherwise submit IMediaPicture with this clock
    // and known ticks. Output pictures carry the filter's exact clock and ticks.
    property TimeBase: TMediaRate read FTimeBase write FTimeBase;
    // Zero lets the filters choose. One runs on the calling thread.
    property Threads: Integer read FThreads write FThreads;
    // Allow automatic format conversions between filters. True by default.
    property AutoConvert: Boolean read FAutoConvert write FAutoConvert;
    // Limit on pictures waiting for Receive. Zero has no limit. Exceeding a
    // nonzero limit raises and the pipe must be discarded.
    property MaxPending: Integer read FMaxPending write FMaxPending;
  end;

  // Thread-confined. Submit any number of frames, then receive until False.
  IMediaVideoPipe = interface
    ['{7B1D3C52-94E6-4A0F-8D27-3F5A6C9B1E01}']
    function GetWidth: Integer;
    function GetHeight: Integer;
    // Needs a timestamp.
    procedure Submit(const AFrame: IMediaVideoFrame);
    // Releases delayed pictures.
    procedure Finish;
    function Receive(out AFrame: IMediaVideoFrame): Boolean;
    // Size of the filtered pictures.
    property Width: Integer read GetWidth;
    property Height: Integer read GetHeight;
  end;

  // Buffers must follow each other without gaps.
  IMediaAudioPipe = interface
    ['{7B1D3C52-94E6-4A0F-8D27-3F5A6C9B1E02}']
    procedure Submit(const ABuffer: IMediaAudioBuffer);
    procedure Finish;
    function Receive(out ABuffer: IMediaAudioBuffer): Boolean;
  end;

  TMediaFilters = class sealed
  public
    // Filters pictures from any source, such as those for your own encoder. The
    // total duration is only needed for a FadeOut without a start.
    class function CreateVideo(const AFilters: TMediaVideoFilters; const ASettings: TMediaVideoPipeSettings): IMediaVideoPipe; overload; static;
    class function CreateVideo(const AFilters: TMediaVideoFilters; AWidth, AHeight: Integer; const AFrameRate: TMediaRate;
      const ATotalDuration: TMediaTime): IMediaVideoPipe; overload; static;
    class function CreateVideo(const AFilters: TMediaVideoFilters; AWidth, AHeight: Integer;
      const AFrameRate: TMediaRate): IMediaVideoPipe; overload; static;
    class function CreateAudio(const AFilters: TMediaAudioFilters; const ATotalDuration: TMediaTime): IMediaAudioPipe; overload; static;
    class function CreateAudio(const AFilters: TMediaAudioFilters): IMediaAudioPipe; overload; static;
    // A reader that delivers filtered samples. The original reader belongs to it.
    class function Apply(const AReader: IMediaReader; const AVideo: TMediaVideoFilters; const AAudio: TMediaAudioFilters): IMediaReader; static;
  end;

implementation

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Images,
  TFFmpeg.Media.Internal.FilterGraph,
  TFFmpeg.Media.Internal.Filters;

procedure Require(ACondition: Boolean; const AMessage: String);
begin
  if NOT ACondition then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Filter settings', AMessage);
end;

procedure RequireDuration(const ADuration: TMediaTime);
begin
  Require(ADuration.Valid AND (ADuration.Microseconds > 0), 'A positive duration is required');
end;

// Position along one axis: 0 near, 1 center, 2 far.
function AnchorPosition(AIndex, AMargin: Integer; const AOuter, AInner: String): String;
begin
  case AIndex of
    0: Result:=IntToStr(AMargin);
    1: Result:='(' + AOuter + '-' + AInner + ')/2';
    else Result:=AOuter + '-' + AInner + '-' + IntToStr(AMargin);
  end;
end;

function TimeWindow(const AStart, ADuration: TMediaTime): String;
const
  // FFmpeg compares binary fractions: 400 ms may arrive as 0.39999999999999997.
  TOLERANCE = 0.0000005;
var
  First: Double;
begin
  Result:='';
  if NOT AStart.Valid AND NOT ADuration.Valid then
    Exit;
  Require(NOT AStart.Valid OR (AStart.Microseconds >= 0), 'A start must not be negative');
  First:=0;
  if AStart.Valid then
    First:=AStart.Seconds;
  First:=First - TOLERANCE;
  Result:='gte(t,' + FilterNumber(First) + ')';
  if ADuration.Valid then
  begin
    RequireDuration(ADuration);
    Result:=Result + '*lt(t,' + FilterNumber(First + ADuration.Seconds) + ')';
  end;
  Result:=':enable=' + FilterValue(Result);
end;

function FadeRange(const ADuration, AStart: TMediaTime): String;
begin
  RequireDuration(ADuration);
  Require(AStart.Valid AND (AStart.Microseconds >= 0), 'A nonnegative start is required');
  Result:=':st=' + FilterNumber(AStart.Seconds) + ':d=' + FilterNumber(ADuration.Seconds);
end;

procedure CheckExpression(const AExpression: String);
begin
  Require((Trim(AExpression) <> '') AND (Pos(#0, AExpression) = 0), 'A filter description without NUL is required');
end;

class function TMediaTextSettings.Create(AFontSize: Integer; AAnchor: TMediaAnchor): TMediaTextSettings;
begin
  Result:=Default(TMediaTextSettings);
  Result.FFontSize:=AFontSize;
  Result.FAnchor:=AAnchor;
  Result.FColorRGB:=$FFFFFF;
  Result.FOpacity:=1;
  Result.FBoxPadding:=AFontSize DIV 4;
  Result.FMarginX:=AFontSize;
  Result.FMarginY:=AFontSize;
end;

class function TMediaOverlaySettings.Create(AAnchor: TMediaAnchor; AMargin: Integer): TMediaOverlaySettings;
begin
  Result:=Default(TMediaOverlaySettings);
  Result.FAnchor:=AAnchor;
  Result.FOpacity:=1;
  Result.FMarginX:=AMargin;
  Result.FMarginY:=AMargin;
end;

class function TMediaVideoFilter.Custom(const AExpression: String): TMediaVideoFilter;
begin
  CheckExpression(AExpression);
  Result:=Default(TMediaVideoFilter);
  Result.FExpression:=AExpression;
end;

class function TMediaVideoFilter.Crop(ALeft, ATop, AWidth, AHeight: Integer): TMediaVideoFilter;
begin
  Require((ALeft >= 0) AND (ATop >= 0) AND (AWidth > 0) AND (AHeight > 0), 'A crop needs a nonnegative position and a positive size');
  Result:=Custom('crop=x=' + IntToStr(ALeft) + ':y=' + IntToStr(ATop) + ':w=' + IntToStr(AWidth) + ':h=' + IntToStr(AHeight) + ':exact=1');
  // Chroma shared by two pixels cannot be cut in between.
  if ((ALeft OR ATop OR AWidth OR AHeight) AND 1) <> 0 then
    Result.FPlanarExpression:='format=pix_fmts=yuv444p|yuv444p10le,' + Result.FExpression;
end;

class function TMediaVideoFilter.Rotate(ARotation: TMediaRotation): TMediaVideoFilter;
const
  EXPRESSIONS: Array[TMediaRotation] of String = ('transpose=clock', 'hflip,vflip', 'transpose=cclock');
begin
  Result:=Custom(EXPRESSIONS[ARotation]);
end;

class function TMediaVideoFilter.FlipHorizontal: TMediaVideoFilter;
begin
  Result:=Custom('hflip');
end;

class function TMediaVideoFilter.FlipVertical: TMediaVideoFilter;
begin
  Result:=Custom('vflip');
end;

class function TMediaVideoFilter.FadeIn(const ADuration: TMediaTime): TMediaVideoFilter;
begin
  Result:=Custom('fade=t=in' + FadeRange(ADuration, TMediaTime.FromMicroseconds(0)));
end;

class function TMediaVideoFilter.FadeOut(const ADuration: TMediaTime): TMediaVideoFilter;
begin
  RequireDuration(ADuration);
  Result:=Custom('fade=t=out');
  Result.FFadeOut:=ADuration;
end;

class function TMediaVideoFilter.FadeOut(const ADuration, AStart: TMediaTime): TMediaVideoFilter;
begin
  Result:=Custom('fade=t=out' + FadeRange(ADuration, AStart));
end;

class function TMediaVideoFilter.Text(const AText: String; const ASettings: TMediaTextSettings): TMediaVideoFilter;
var
  Font: String;

  function Color(ARGB: Cardinal; AOpacity: Double): String;
  begin
    Require((ARGB <= $FFFFFF) AND (AOpacity >= 0) AND (AOpacity <= 1), 'Colors are $RRGGBB with an opacity from 0 to 1');
    Result:='0x' + IntToHex(ARGB, 6) + '@' + FilterNumber(AOpacity);
  end;

begin
  Require((AText <> '') AND (Pos(#0, AText) = 0), 'A text without NUL is required');
  Require((ASettings.FontSize > 0) AND (ASettings.FontSize <= 4096), 'A font size from 1 to 4096 is required');
  Font:=ASettings.FontFile;
{$IFDEF MSWINDOWS}
  if Font = '' then
    Font:=IncludeTrailingPathDelimiter(GetEnvironmentVariable('WINDIR')) + 'Fonts\arial.ttf';
{$ENDIF}
  // Elsewhere the system chooses, if FFmpeg was built with fontconfig.
  if Font = '' then
    Font:='font=Sans'
  else
  begin
    Require(FileExists(Font), 'Font file not found: ' + Font);
    Font:='fontfile=' + FilterValue(Font);
  end;
  Result:=Default(TMediaVideoFilter);
  Result.FExpression:='drawtext=expansion=none:' + Font + ':text=' + FilterValue(AText) +
    ':fontsize=' + IntToStr(ASettings.FontSize) + ':fontcolor=' + Color(ASettings.ColorRGB, ASettings.Opacity) +
    ':x=' + AnchorPosition(Ord(ASettings.Anchor) MOD 3, ASettings.MarginX, 'w', 'text_w') +
    ':y=' + AnchorPosition(Ord(ASettings.Anchor) DIV 3, ASettings.MarginY, 'h', 'text_h') +
    TimeWindow(ASettings.Start, ASettings.Duration);
  if ASettings.BoxOpacity > 0 then
  begin
    Require(ASettings.BoxPadding >= 0, 'A box padding must not be negative');
    Result.FExpression:=Result.FExpression + ':box=1:boxborderw=' + IntToStr(ASettings.BoxPadding) + ':boxcolor=' +
      Color(ASettings.BoxColorRGB, ASettings.BoxOpacity);
  end;
end;

class function TMediaVideoFilter.Overlay(const APicture: IMediaVideoFrame; const ASettings: TMediaOverlaySettings): TMediaVideoFilter;

  function Dimension(AValue: Integer): String;
  begin
    Require((AValue >= 0) AND (AValue <= 32768), 'An overlay size must be 0 to 32768');
    Result:='-1';
    if AValue > 0 then
      Result:=IntToStr(AValue);
  end;

begin
  Require(Assigned(APicture), 'An overlay picture is required');
  Require((ASettings.Opacity >= 0) AND (ASettings.Opacity <= 1), 'An opacity from 0 to 1 is required');
  Result:=Default(TMediaVideoFilter);
  Result.FPicture:=APicture;
  Result.FPictureExpression:='format=bgra';
  if (ASettings.Width <> 0) OR (ASettings.Height <> 0) then
    Result.FPictureExpression:=Result.FPictureExpression + ',scale=w=' + Dimension(ASettings.Width) + ':h=' + Dimension(ASettings.Height);
  if ASettings.Opacity < 1 then
    Result.FPictureExpression:=Result.FPictureExpression + ',colorchannelmixer=aa=' + FilterNumber(ASettings.Opacity);
  Result.FExpression:='overlay=format=rgb:x=' + AnchorPosition(Ord(ASettings.Anchor) MOD 3, ASettings.MarginX, 'W', 'w') +
    ':y=' + AnchorPosition(Ord(ASettings.Anchor) DIV 3, ASettings.MarginY, 'H', 'h') +
    TimeWindow(ASettings.Start, ASettings.Duration);
end;

class function TMediaVideoFilter.Overlay(const AFilename: String; const ASettings: TMediaOverlaySettings): TMediaVideoFilter;
var
  Image: TMediaImageSettings;
begin
  Image:=TMediaImageSettings.Default;
  Image.AlphaMode:=mamPreserve;
  Result:=Overlay(TMediaImages.LoadFile(AFilename, Image), ASettings);
end;

class function TMediaAudioFilter.Custom(const AExpression: String): TMediaAudioFilter;
begin
  CheckExpression(AExpression);
  Result:=Default(TMediaAudioFilter);
  Result.FExpression:=AExpression;
end;

class function TMediaAudioFilter.Volume(ADecibels: Double): TMediaAudioFilter;
begin
  Require((ADecibels >= -200) AND (ADecibels <= 60), 'A volume change from -200 to 60 dB is required');
  Result:=Custom('volume=' + FilterNumber(ADecibels) + 'dB');
end;

class function TMediaAudioFilter.Loudness(ALUFS, ATruePeakDB: Double): TMediaAudioFilter;
begin
  Require((ALUFS >= -70) AND (ALUFS <= -5) AND (ATruePeakDB >= -9) AND (ATruePeakDB <= 0),
    'A loudness from -70 to -5 LUFS and a true peak from -9 to 0 dB are required');
  Result:=Custom('loudnorm=I=' + FilterNumber(ALUFS) + ':TP=' + FilterNumber(ATruePeakDB));
end;

class function TMediaAudioFilter.FadeIn(const ADuration: TMediaTime): TMediaAudioFilter;
begin
  Result:=Custom('afade=t=in' + FadeRange(ADuration, TMediaTime.FromMicroseconds(0)));
end;

class function TMediaAudioFilter.FadeOut(const ADuration: TMediaTime): TMediaAudioFilter;
begin
  RequireDuration(ADuration);
  Result:=Custom('afade=t=out');
  Result.FFadeOut:=ADuration;
end;

class function TMediaAudioFilter.FadeOut(const ADuration, AStart: TMediaTime): TMediaAudioFilter;
begin
  Result:=Custom('afade=t=out' + FadeRange(ADuration, AStart));
end;

class function TMediaVideoPipeSettings.Create(AWidth, AHeight: Integer; const AFrameRate: TMediaRate): TMediaVideoPipeSettings;
begin
  Result:=Default(TMediaVideoPipeSettings);
  Result.FWidth:=AWidth;
  Result.FHeight:=AHeight;
  Result.FFrameRate:=AFrameRate;
  Result.FAutoConvert:=True;
end;

class function TMediaFilters.CreateVideo(const AFilters: TMediaVideoFilters; const ASettings: TMediaVideoPipeSettings): IMediaVideoPipe;
begin
  Result:=OpenVideoPipe(AFilters, ASettings);
end;

class function TMediaFilters.CreateVideo(const AFilters: TMediaVideoFilters; AWidth, AHeight: Integer;
  const AFrameRate: TMediaRate; const ATotalDuration: TMediaTime): IMediaVideoPipe;
var
  Settings: TMediaVideoPipeSettings;
begin
  Settings:=TMediaVideoPipeSettings.Create(AWidth, AHeight, AFrameRate);
  Settings.TotalDuration:=ATotalDuration;
  Result:=OpenVideoPipe(AFilters, Settings);
end;

class function TMediaFilters.CreateVideo(const AFilters: TMediaVideoFilters; AWidth, AHeight: Integer;
  const AFrameRate: TMediaRate): IMediaVideoPipe;
begin
  Result:=OpenVideoPipe(AFilters, TMediaVideoPipeSettings.Create(AWidth, AHeight, AFrameRate));
end;

class function TMediaFilters.CreateAudio(const AFilters: TMediaAudioFilters; const ATotalDuration: TMediaTime): IMediaAudioPipe;
begin
  Result:=OpenAudioPipe(AFilters, 1, ATotalDuration);
end;

class function TMediaFilters.CreateAudio(const AFilters: TMediaAudioFilters): IMediaAudioPipe;
begin
  Result:=OpenAudioPipe(AFilters, 1, TMediaTime.Unknown);
end;

class function TMediaFilters.Apply(const AReader: IMediaReader; const AVideo: TMediaVideoFilters;
  const AAudio: TMediaAudioFilters): IMediaReader;
var
  Settings: TMediaFilterStage;
begin
  Require(Assigned(AReader), 'A reader is required');
  Settings:=Default(TMediaFilterStage);
  Settings.Video:=AVideo;
  Settings.Audio:=AAudio;
  Settings.Speed:=1;
  Settings.VideoIndex:=TMediaProbe.SelectStream(AReader.Info, mkVideo);
  Settings.Origin:=TMediaTime.FromMicroseconds(0);
  Settings.Total:=AReader.Info.Duration;
  Settings.Upright:=True;
  Result:=OpenFilteredReader(AReader, Settings, nil);
end;

end.
