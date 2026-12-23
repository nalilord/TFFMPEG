unit TFFmpeg.Media.Thumbnails;

interface

uses
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Images;

type
  TMediaThumbnailSettings = record
  private
    FInput: TMediaInputSettings;
    FVideoStreamIndex: Integer;
    FColumns: Integer;
    FRows: Integer;
    FWidth: Integer;
    FHeight: Integer;
    FSpacing: Integer;
    FBackgroundRGB: Cardinal;
    FShowTimes: Boolean;
    FExact: Boolean;
    FStart: TMediaTime;
    FDuration: TMediaTime;
  public
    // 4 x 4 pictures of 320 pixels width.
    class function Default: TMediaThumbnailSettings; static;
    procedure Validate;
    property Input: TMediaInputSettings read FInput write FInput;
    property VideoStreamIndex: Integer read FVideoStreamIndex write FVideoStreamIndex;
    property Columns: Integer read FColumns write FColumns;
    property Rows: Integer read FRows write FRows;
    // Size of one picture; zero follows the shape of the video.
    property Width: Integer read FWidth write FWidth;
    property Height: Integer read FHeight write FHeight;
    property Spacing: Integer read FSpacing write FSpacing;
    property BackgroundRGB: Cardinal read FBackgroundRGB write FBackgroundRGB;
    // Writes the time into every picture; needs FFmpeg's drawtext filter.
    property ShowTimes: Boolean read FShowTimes write FShowTimes;
    // False takes the keyframe before each position. That is much faster in long
    // files, but can show a picture twice if keyframes are rare.
    property Exact: Boolean read FExact write FExact;
    // Part of the video to cover; unknown covers all of it.
    property Start: TMediaTime read FStart write FStart;
    property Duration: TMediaTime read FDuration write FDuration;
  end;

  TMediaThumbnail = record
  private
    FTime: TMediaTime;
    FPicture: IMediaVideoFrame;
    FLeft: Integer;
    FTop: Integer;
  public
    // The time of the picture itself, which can be before the wanted position.
    property Time: TMediaTime read FTime;
    property Picture: IMediaVideoFrame read FPicture;
    // Position in the sheet.
    property Left: Integer read FLeft;
    property Top: Integer read FTop;
  end;
  TMediaThumbnailArray = Array of TMediaThumbnail;

  TMediaThumbnailSheet = record
  private
    FPicture: IMediaVideoFrame;
    FThumbnails: TMediaThumbnailArray;
  public
    property Picture: IMediaVideoFrame read FPicture;
    property Thumbnails: TMediaThumbnailArray read FThumbnails;
  end;

  TMediaThumbnails = class sealed
  public
    // Columns x Rows pictures from the middle of equally long sections.
    class function Pictures(const AFilename: String; const ASettings: TMediaThumbnailSettings;
      const AToken: IMediaCancellationToken = nil): TMediaThumbnailArray; static;
    class function Sheet(const AFilename: String; const ASettings: TMediaThumbnailSettings;
      const AToken: IMediaCancellationToken = nil): TMediaThumbnailSheet; static;
    // The image format follows the extension.
    class procedure SheetFile(const AFilename, ADestination: String); overload; static;
    class procedure SheetFile(const AFilename, ADestination: String; const ASettings: TMediaThumbnailSettings;
      const AToken: IMediaCancellationToken = nil); overload; static;
  end;

implementation

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Filters,
  TFFmpeg.Media.Reader;

class function TMediaThumbnailSettings.Default: TMediaThumbnailSettings;
begin
  Result:=System.Default(TMediaThumbnailSettings);
  Result.FInput:=TMediaInputSettings.Default;
  Result.FVideoStreamIndex:=-1;
  Result.FColumns:=4;
  Result.FRows:=4;
  Result.FWidth:=320;
  Result.FSpacing:=8;
  Result.FExact:=True;
end;

procedure TMediaThumbnailSettings.Validate;
begin
  FInput.Validate;
  if (FColumns < 1) OR (FRows < 1) OR (FColumns > 1000) OR (FRows > 1000) OR (FColumns * FRows > 10000) OR (FVideoStreamIndex < -1) OR
    (FWidth < 0) OR (FHeight < 0) OR (FWidth > 16384) OR (FHeight > 16384) OR (FSpacing < 0) OR (FSpacing > 1000) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Thumbnails', 'Up to 10000 pictures, sizes up to 16384 and a spacing up to 1000 are supported');
  if (FStart.Valid AND (FStart.Microseconds < 0)) OR (FDuration.Valid AND (FDuration.Microseconds <= 0)) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Thumbnails', 'A nonnegative start and positive duration are required');
end;

function TimeText(const ATime: TMediaTime): String;
var
  Seconds: Int64;
begin
  Seconds:=ATime.Microseconds DIV 1000000;
  Result:=Format('%d:%.2d', [Seconds DIV 60 MOD 60, Seconds MOD 60]);
  if Seconds >= 3600 then
    Result:=Format('%d:%.2d:%.2d', [Seconds DIV 3600, Seconds DIV 60 MOD 60, Seconds MOD 60]);
end;

function WithTime(const APicture: IMediaVideoFrame; const ATime: TMediaTime): IMediaVideoFrame;
var
  Text: TMediaTextSettings;
  Pipe: IMediaVideoPipe;
  Size: Integer;
begin
  Size:=APicture.Height DIV 10;
  if Size < 10 then
    Size:=10;
  Text:=TMediaTextSettings.Create(Size, manBottomRight);
  Text.BoxOpacity:=0.6;
  Pipe:=TMediaFilters.CreateVideo([TMediaVideoFilter.Text(TimeText(ATime), Text)], APicture.Width, APicture.Height, TMediaRate.Unknown);
  Pipe.Submit(APicture);
  Pipe.Finish;
  if NOT Pipe.Receive(Result) then
    raise EFFmpegMediaError.Create(mecDecode, 'Thumbnails', 'No picture with the time');
end;

function FindStream(const AInfo: TMediaInfo; AIndex: Integer): TMediaStreamInfo;
var
  Streams: TMediaStreams;
  I: Integer;
begin
  Result:=Default(TMediaStreamInfo);
  Streams:=AInfo.Streams;
  for I:=0 to Length(Streams) - 1 do
    if Streams[I].Index = AIndex then
      Exit(Streams[I]);
end;

class function TMediaThumbnails.Pictures(const AFilename: String; const ASettings: TMediaThumbnailSettings;
  const AToken: IMediaCancellationToken): TMediaThumbnailArray;
var
  Settings: TMediaReaderSettings;
  Image: TMediaImageSettings;
  Reader: IMediaReader;
  Status: TMediaReadStatus;
  Sample: IMediaSample;
  Video: IMediaVideoFrame;
  First, Span: Int64;
  Position: TMediaTime;
  I: Integer;
begin
  Result:=nil;
  ASettings.Validate;
  Settings:=TMediaReaderSettings.Default;
  Settings.Input:=ASettings.Input;
  Settings.VideoStreamIndex:=ASettings.VideoStreamIndex;
  Settings.AudioStreamIndex:=-2;
  // Only rendered pictures need conversion to RGB.
  Settings.PixelFormat:=mpfNative;
  Image:=TMediaImageSettings.Default;
  Image.Width:=ASettings.Width;
  Image.Height:=ASettings.Height;
  Image.BackgroundRGB:=ASettings.BackgroundRGB;
  Reader:=TMediaReader.OpenFile(AFilename, Settings, AToken);
  try
    if NOT Reader.Info.Duration.Valid then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Thumbnails', 'The duration of the source is unknown');
    First:=0;
    if ASettings.Start.Valid then
      First:=ASettings.Start.Microseconds;
    Span:=Reader.Info.Duration.Microseconds - First;
    if ASettings.Duration.Valid AND (ASettings.Duration.Microseconds < Span) then
      Span:=ASettings.Duration.Microseconds;
    if Span <= 0 then
      raise EFFmpegMediaError.Create(mecPositionUnavailable, 'Thumbnails', 'Start is beyond the end of the source');
    SetLength(Result, ASettings.Columns * ASettings.Rows);
    for I:=0 to Length(Result) - 1 do
    begin
      Position:=TMediaTime.FromMicroseconds(First + Round((I + 0.5) * Span / Length(Result)));
      Reader.Seek(Position);
      Video:=nil;
      repeat
        Status:=Reader.ReadSample(Sample);
        case Status of
          mrsCancelled: raise EMediaCancelled.Create('Thumbnails');
          mrsTimedOut: raise EMediaTimedOut.Create('Thumbnails');
          mrsEndOfInput: Break;
        end;
        // Keep the picture that is on screen at this position.
        if Assigned(Video) AND Sample.Timestamp.Valid AND (Sample.Timestamp.Compare(Position) > 0) then
          Break;
        Video:=Sample AS IMediaVideoFrame;
      until NOT ASettings.Exact OR NOT Video.Timestamp.Valid;
      if NOT Assigned(Video) then
        raise EFFmpegMediaError.Create(mecPositionUnavailable, 'Thumbnails', 'No picture at ' + TimeText(Position));
      Result[I].FPicture:=TMediaImages.Render(Video, FindStream(Reader.Info, Video.StreamIndex), Image, AToken);
      Result[I].FTime:=Video.Timestamp;
      if ASettings.ShowTimes then
        if Result[I].FTime.Valid then
          Result[I].FPicture:=WithTime(Result[I].FPicture, Result[I].FTime)
        else
          Result[I].FPicture:=WithTime(Result[I].FPicture, Position);
    end;
  finally
    Reader.Close;
  end;
end;

class function TMediaThumbnails.Sheet(const AFilename: String; const ASettings: TMediaThumbnailSettings;
  const AToken: IMediaCancellationToken): TMediaThumbnailSheet;
var
  Settings: TMediaThumbnailSettings;
  Pixels, Bytes: TBytes;
  Picture: IMediaVideoFrame;
  Width, Height, CellWidth, CellHeight, I, X, Y, Row: Integer;
begin
  Result:=Default(TMediaThumbnailSheet);
  Settings:=ASettings;
  Result.FThumbnails:=Pictures(AFilename, Settings, AToken);
  CellWidth:=Result.FThumbnails[0].Picture.Width;
  CellHeight:=Result.FThumbnails[0].Picture.Height;
  if (Int64(Settings.Columns) * (CellWidth + Settings.Spacing) > 65535) OR (Int64(Settings.Rows) * (CellHeight + Settings.Spacing) > 65535) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Thumbnails', 'The sheet is too large');
  Width:=Settings.Columns * (CellWidth + Settings.Spacing) + Settings.Spacing;
  Height:=Settings.Rows * (CellHeight + Settings.Spacing) + Settings.Spacing;
  if (Int64(Width) * Height > MEDIA_MAX_PIXELS) OR (Int64(Width) * Height * 4 > MEDIA_MAX_BUFFER_BYTES) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Thumbnails', 'The sheet is too large');
  SetLength(Pixels, Width * Height * 4);
  for I:=0 to Width * Height - 1 do
  begin
    Pixels[I * 4]:=Settings.BackgroundRGB AND $FF;
    Pixels[I * 4 + 1]:=(Settings.BackgroundRGB SHR 8) AND $FF;
    Pixels[I * 4 + 2]:=(Settings.BackgroundRGB SHR 16) AND $FF;
    Pixels[I * 4 + 3]:=255;
  end;
  for I:=0 to Length(Result.FThumbnails) - 1 do
  begin
    X:=Settings.Spacing + I MOD Settings.Columns * (CellWidth + Settings.Spacing);
    Y:=Settings.Spacing + I DIV Settings.Columns * (CellHeight + Settings.Spacing);
    Result.FThumbnails[I].FLeft:=X;
    Result.FThumbnails[I].FTop:=Y;
    Picture:=Result.FThumbnails[I].Picture;
    // Pictures can only differ in size if the video itself changes shape.
    if (Picture.Width > CellWidth) OR (Picture.Height > CellHeight) then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Thumbnails', 'The picture shape changes; set both width and height');
    Bytes:=Picture.CopyBytes;
    for Row:=0 to Picture.Height - 1 do
      Move(Bytes[Row * Picture.Stride], Pixels[((Y + Row) * Width + X) * 4], Picture.Width * 4);
  end;
  Result.FPicture:=TMediaFrames.CopyVideo(Pixels, Width, Height, Width * 4, mpfBGRA32, TMediaTime.Unknown);
end;

class procedure TMediaThumbnails.SheetFile(const AFilename, ADestination: String);
begin
  SheetFile(AFilename, ADestination, TMediaThumbnailSettings.Default);
end;

class procedure TMediaThumbnails.SheetFile(const AFilename, ADestination: String; const ASettings: TMediaThumbnailSettings;
  const AToken: IMediaCancellationToken);
begin
  TMediaImages.SaveFile(Sheet(AFilename, ASettings, AToken).Picture, ADestination, TMediaImageWriteSettings.Default, AToken);
end;

end.
