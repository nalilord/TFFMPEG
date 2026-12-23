unit TFFmpeg.Media.Waveform;

interface

uses
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Events,
  TFFmpeg.Media.Frames;

type
  // Levels relative to full scale: extremes from -1 to 1, RMS from 0 to 1. Lossy
  // sound can go slightly beyond.
  TMediaWaveformPoint = record
    Minimum: Single;
    Maximum: Single;
    RMS: Single;
  end;

  TMediaWaveformSettings = record
  private
    FInput: TMediaInputSettings;
    FAudioStreamIndex: Integer;
    FChannels: Integer;
    FPointsPerSecond: Integer;
    FStart: TMediaTime;
    FDuration: TMediaTime;
    FProgressIntervalMilliseconds: Cardinal;
  public
    class function Default: TMediaWaveformSettings; static;
    procedure Validate;
    property Input: TMediaInputSettings read FInput write FInput;
    property AudioStreamIndex: Integer read FAudioStreamIndex write FAudioStreamIndex;
    // 1 or 2; zero follows the source, with more channels mixed to stereo.
    property Channels: Integer read FChannels write FChannels;
    property PointsPerSecond: Integer read FPointsPerSecond write FPointsPerSecond;
    property Start: TMediaTime read FStart write FStart;
    property Duration: TMediaTime read FDuration write FDuration;
    property ProgressIntervalMilliseconds: Cardinal read FProgressIntervalMilliseconds write FProgressIntervalMilliseconds;
  end;

  TMediaWaveform = record
  private
    FChannels: Integer;
    FCount: Integer;
    FDuration: TMediaTime;
    FPoints: Array of TMediaWaveformPoint;
    function GetPoint(AChannel, AIndex: Integer): TMediaWaveformPoint;
  public
    class function AnalyzeFile(const AFilename: String): TMediaWaveform; overload; static;
    class function AnalyzeFile(const AFilename: String; const ASettings: TMediaWaveformSettings; AProgress: TMediaProgressCallback = nil;
      const AToken: IMediaCancellationToken = nil; AEvents: TMediaEvents = nil): TMediaWaveform; overload; static;
    // The same sound in another number of points, for example one per pixel.
    function Resample(ACount: Integer): TMediaWaveform;
    // Channels from top to bottom: extremes in the color, RMS in the inner color.
    function Render(AWidth, AHeight: Integer; AColorRGB: Cardinal = $3B82F6; AInnerRGB: Cardinal = $93C5FD;
      ABackgroundRGB: Cardinal = $FFFFFF): IMediaVideoFrame;
    property Channels: Integer read FChannels;
    property Count: Integer read FCount;
    property Duration: TMediaTime read FDuration;
    property Points[AChannel, AIndex: Integer]: TMediaWaveformPoint read GetPoint;
  end;

implementation

uses
{$IFDEF FPC}
  SysUtils,
  Math,
{$ELSE}
  System.SysUtils,
  System.Math,
{$ENDIF}
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Reader,
  TFFmpeg.Media.Internal.Events,
  TFFmpeg.Media.Internal.Native,
  TFFmpeg.Media.Internal.Ranges,
  TFFmpeg.Media.Internal.Reader;

class function TMediaWaveformSettings.Default: TMediaWaveformSettings;
begin
  Result:=System.Default(TMediaWaveformSettings);
  Result.FInput:=TMediaInputSettings.Default;
  Result.FAudioStreamIndex:=-1;
  Result.FPointsPerSecond:=100;
  Result.FProgressIntervalMilliseconds:=100;
end;

procedure TMediaWaveformSettings.Validate;
begin
  FInput.Validate;
  if (FAudioStreamIndex < -1) OR (FChannels < 0) OR (FChannels > 2) OR (FPointsPerSecond < 1) OR (FPointsPerSecond > 8000) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Waveform', 'One or two channels and 1-8000 points per second are supported');
  if (FStart.Valid AND (FStart.Microseconds < 0)) OR (FDuration.Valid AND (FDuration.Microseconds <= 0)) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Waveform', 'A nonnegative start and positive duration are required');
end;

function TMediaWaveform.GetPoint(AChannel, AIndex: Integer): TMediaWaveformPoint;
begin
  if (AChannel < 0) OR (AChannel >= FChannels) OR (AIndex < 0) OR (AIndex >= FCount) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Waveform', 'Point is outside the waveform');
  Result:=FPoints[AIndex * FChannels + AChannel];
end;

class function TMediaWaveform.AnalyzeFile(const AFilename: String): TMediaWaveform;
begin
  Result:=AnalyzeFile(AFilename, TMediaWaveformSettings.Default);
end;

function Analyze(const AFilename: String; const ASettings: TMediaWaveformSettings; AProgress: TMediaProgressCallback;
  const AToken: IMediaCancellationToken): TMediaWaveform;
var
  Settings: TMediaReaderSettings;
  Reader: IMediaReader;
  Info: TMediaInfo;
  Streams: TMediaStreams;
  Sample: IMediaSample;
  Buffer: IMediaAudioBuffer;
  Range: TMediaAudioRange;
  Total, Processed: TMediaTime;
  Bytes: TBytes;
  Value: PSingle;
  Sums: Array[0..1] of Double;
  Low, High: Array[0..1] of Single;
  Position, Read: Int64;
  Started, LastProgress: UInt64;
  Rate, Channels, Stream, Filled, Limit, Index, I, C, Last: Integer;

  // Point N covers samples from N * rate / points on, without drifting.
  function PointEnd(AIndex: Integer): Int64;
  begin
    Result:=(Int64(AIndex) + 1) * Rate DIV ASettings.PointsPerSecond;
  end;

  procedure Flush;
  var
    J: Integer;
  begin
    if Filled = 0 then
      Exit;
    if (Index + 1) * Channels > Length(Result.FPoints) then
    begin
      if Int64(Index) * 2 * Channels > 100000000 then
        raise EFFmpegMediaError.Create(mecInvalidSettings, 'Waveform', 'Too many points; lower PointsPerSecond');
      SetLength(Result.FPoints, (Index + 512) * 2 * Channels);
    end;
    for J:=0 to Channels - 1 do
    begin
      Result.FPoints[Index * Channels + J].Minimum:=Low[J];
      Result.FPoints[Index * Channels + J].Maximum:=High[J];
      Result.FPoints[Index * Channels + J].RMS:=Sqrt(Sums[J] / Filled);
      Sums[J]:=0;
      Low[J]:=0;
      High[J]:=0;
    end;
    Filled:=0;
    Inc(Index);
    Last:=Index;
  end;

begin
  Result:=Default(TMediaWaveform);
  ASettings.Validate;
  Started:=MediaClock;
  LastProgress:=Started;
  Info:=TMediaProbe.ProbeFile(AFilename, ASettings.Input, AToken);
  Stream:=TMediaProbe.SelectStream(Info, mkAudio, ASettings.AudioStreamIndex);
  if Stream < 0 then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Waveform', 'The source has no usable sound');
  Rate:=0;
  Channels:=ASettings.Channels;
  Streams:=Info.Streams;
  for I:=0 to Length(Streams) - 1 do
    if Streams[I].Index = Stream then
      ResolveAudioFormat(Streams[I], Rate, Channels);
  if ASettings.PointsPerSecond > Rate then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Waveform', 'More points than samples per second');
  Settings:=TMediaReaderSettings.Default;
  Settings.Input:=ASettings.Input;
  Settings.VideoStreamIndex:=-2;
  Settings.AudioStreamIndex:=Stream;
  Settings.SampleFormat:=msfFloat32;
  Settings.SampleRate:=Rate;
  Settings.Channels:=Channels;
  Result.FChannels:=Channels;
  Total:=Info.Duration;
  if Total.Valid AND ASettings.Start.Valid then
    Total:=Total.Subtract(ASettings.Start);
  if ASettings.Duration.Valid AND (NOT Total.Valid OR (Total.Compare(ASettings.Duration) > 0)) then
    Total:=ASettings.Duration;
  Processed:=TMediaTime.FromMicroseconds(0);
  Position:=0;
  Read:=0;
  Index:=0;
  Last:=0;
  Filled:=0;
  for C:=0 to 1 do
  begin
    Sums[C]:=0;
    Low[C]:=0;
    High[C]:=0;
  end;
  Reader:=TMediaReader.OpenFile(AFilename, Settings, AToken);
  try
    SeekRange(Reader, ASettings.Start, False, True, 'Waveform');
    if ASettings.Start.Valid then
      Range.Open(ASettings.Start, ASettings.Duration, Rate)
    else
      Range.Open(TMediaTime.FromMicroseconds(0), ASettings.Duration, Rate);
    while NOT Range.Done do
    begin
      case Reader.ReadSample(Sample) of
        mrsEndOfInput: Break;
        mrsCancelled: raise EMediaCancelled.Create('Waveform');
        mrsTimedOut: raise EMediaTimedOut.Create('Waveform');
      end;
      Buffer:=Range.Clip(Sample AS IMediaAudioBuffer);
      if NOT Assigned(Buffer) then
        Continue;
      if (Position = 0) AND (Buffer.Timestamp.Microseconds > 0) then
      begin
        // Sound that begins later leaves silent points at the start.
        Position:=Buffer.Timestamp.ToTicks(TMediaRate.Create(1, Rate));
        while PointEnd(Index) <= Position do
        begin
          Filled:=1;
          Flush;
        end;
        Filled:=Position - (Int64(Index) * Rate DIV ASettings.PointsPerSecond);
      end;
      Bytes:=Buffer.CopyBytes;
      Value:=PSingle(@Bytes[0]);
      Limit:=PointEnd(Index) - Position;
      for I:=0 to Buffer.SampleCount - 1 do
      begin
        for C:=0 to Channels - 1 do
        begin
          if Filled = 0 then
          begin
            Low[C]:=Value^;
            High[C]:=Value^;
          end else
          if Value^ < Low[C] then
            Low[C]:=Value^
          else
          if Value^ > High[C] then
            High[C]:=Value^;
          Sums[C]:=Sums[C] + Value^ * Value^;
          Inc(Value);
        end;
        Inc(Filled);
        Dec(Limit);
        if Limit = 0 then
        begin
          Flush;
          Limit:=PointEnd(Index) - PointEnd(Index - 1);
        end;
      end;
      Inc(Position, Buffer.SampleCount);
      Inc(Read, Length(Bytes));
      Processed:=TMediaTime.FromTicks(Position, TMediaRate.Create(1, Rate));
      ReportMediaProgress(AProgress, ASettings.ProgressIntervalMilliseconds, mpsProcessing, Total, Processed, Read, Started, LastProgress, False);
    end;
  finally
    Reader.Close;
  end;
  Flush;
  if Last = 0 then
    raise EFFmpegMediaError.Create(mecPositionUnavailable, 'Waveform', 'The selected range has no sound');
  Result.FCount:=Last;
  SetLength(Result.FPoints, Last * Channels);
  Result.FDuration:=Processed;
  ReportMediaProgress(AProgress, ASettings.ProgressIntervalMilliseconds, mpsCompleted, Total, Processed, Read, Started, LastProgress, True);
end;

class function TMediaWaveform.AnalyzeFile(const AFilename: String; const ASettings: TMediaWaveformSettings; AProgress: TMediaProgressCallback;
  const AToken: IMediaCancellationToken; AEvents: TMediaEvents): TMediaWaveform;
var
  Scope: TMediaEventScope;
begin
  Scope:=TMediaEventScope.Create('Analyze sound', AEvents, AProgress);
  try
    try
      Result:=Analyze(AFilename, ASettings, Scope.Callback, AToken);
    except
      Scope.Fail;
      raise;
    end;
    Scope.Complete;
  finally
    Scope.Free;
  end;
end;

function TMediaWaveform.Resample(ACount: Integer): TMediaWaveform;
var
  First, Next, I, J, C: Integer;
  Point, Source: TMediaWaveformPoint;
  Sum: Double;
begin
  if (ACount < 1) OR (ACount > 10000000) OR (FCount = 0) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Waveform', 'An analyzed waveform and a positive number of points are required');
  Result:=Default(TMediaWaveform);
  Result.FChannels:=FChannels;
  Result.FCount:=ACount;
  Result.FDuration:=FDuration;
  SetLength(Result.FPoints, ACount * FChannels);
  for I:=0 to ACount - 1 do
  begin
    First:=Int64(I) * FCount DIV ACount;
    Next:=(Int64(I) + 1) * FCount DIV ACount;
    if Next <= First then
      Next:=First + 1;
    for C:=0 to FChannels - 1 do
    begin
      Point:=FPoints[First * FChannels + C];
      Sum:=0;
      for J:=First to Next - 1 do
      begin
        Source:=FPoints[J * FChannels + C];
        Point.Minimum:=Min(Point.Minimum, Source.Minimum);
        Point.Maximum:=Max(Point.Maximum, Source.Maximum);
        Sum:=Sum + Source.RMS * Source.RMS;
      end;
      Point.RMS:=Sqrt(Sum / (Next - First));
      Result.FPoints[I * FChannels + C]:=Point;
    end;
  end;
end;

function TMediaWaveform.Render(AWidth, AHeight: Integer; AColorRGB, AInnerRGB, ABackgroundRGB: Cardinal): IMediaVideoFrame;
var
  Columns: TMediaWaveform;
  Pixels: TBytes;
  X, Y, C, Top, Height, Middle, First, Last, Inner: Integer;
  Point: TMediaWaveformPoint;
  Color: Cardinal;

  function Line(ALevel: Double): Integer;
  begin
    Result:=Top + Round((1 - ALevel) * (Height - 1) / 2);
    Result:=Max(Top, Min(Top + Height - 1, Result));
  end;

begin
  if (AWidth < 1) OR (AHeight < Max(1, FChannels)) OR (Int64(AWidth) * AHeight > MEDIA_MAX_PIXELS) OR
    (Int64(AWidth) * AHeight * 4 > MEDIA_MAX_BUFFER_BYTES) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Waveform', 'Unsupported picture size');
  Columns:=Resample(AWidth);
  SetLength(Pixels, AWidth * AHeight * 4);
  for Y:=0 to AHeight - 1 do
  begin
    C:=Min(FChannels - 1, Y * FChannels DIV AHeight);
    // The first row of channel C is the smallest one mapped to it above.
    Top:=(C * AHeight + FChannels - 1) DIV FChannels;
    Height:=((C + 1) * AHeight + FChannels - 1) DIV FChannels - Top;
    for X:=0 to AWidth - 1 do
    begin
      Point:=Columns.FPoints[X * FChannels + C];
      First:=Line(Point.Maximum);
      Last:=Line(Point.Minimum);
      Middle:=Line(0);
      Inner:=Middle - Line(Point.RMS);
      Color:=ABackgroundRGB;
      if (Y >= First) AND (Y <= Last) then
      begin
        Color:=AColorRGB;
        if Abs(Y - Middle) < Inner then
          Color:=AInnerRGB;
      end;
      Pixels[(Y * AWidth + X) * 4]:=Color AND $FF;
      Pixels[(Y * AWidth + X) * 4 + 1]:=(Color SHR 8) AND $FF;
      Pixels[(Y * AWidth + X) * 4 + 2]:=(Color SHR 16) AND $FF;
      Pixels[(Y * AWidth + X) * 4 + 3]:=255;
    end;
  end;
  Result:=TMediaFrames.CopyVideo(Pixels, AWidth, AHeight, AWidth * 4, mpfBGRA32, TMediaTime.Unknown);
end;

end.
