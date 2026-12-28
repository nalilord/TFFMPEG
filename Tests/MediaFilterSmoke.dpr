program MediaFilterSmoke;

{$APPTYPE CONSOLE}

uses
{$IFDEF FPC}
  {$IFDEF UNIX}
  cthreads,
  {$ENDIF}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Capabilities,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Images,
  TFFmpeg.Media.Reader,
  TFFmpeg.Media.Writer,
  TFFmpeg.Media.Filters,
  TFFmpeg.Media.Convert,
  MediaTestSupport;

const
  RED = $FF0000;
  BLUE = $0000FF;
  WHITE = $FFFFFF;

procedure Check(ACondition: Boolean; const AMessage: String);
begin
  if NOT ACondition then
    raise Exception.Create(AMessage);
end;

function Fixture(const AName: String): String;
begin
  Result:=ExpandFileName(ExtractFilePath(ParamStr(0)) + '..' + PathDelim + 'fixtures' + PathDelim + AName);
end;

function HasFilters(const ANames: Array of String): Boolean;
var
  I: Integer;
begin
  Result:=True;
  for I:=0 to High(ANames) do
    if NOT TMediaCapabilities.HasFilter(ANames[I]) then
    begin
      WriteLn('SKIP: this FFmpeg build lacks filter ', ANames[I]);
      Exit(False);
    end;
end;

function Milliseconds(AValue: Int64): TMediaTime;
begin
  Result:=TMediaTime.FromMicroseconds(AValue * 1000);
end;

// Left and right half in two colors.
function Picture(ALeft, ARight: Cardinal; AWidth, AHeight, AIndex: Integer; AAlpha: Byte = 255): IMediaVideoFrame;
var
  Bytes: TBytes;
  Color: Cardinal;
  I: Integer;
begin
  SetLength(Bytes, AWidth * AHeight * 4);
  for I:=0 to AWidth * AHeight - 1 do
  begin
    Color:=ALeft;
    if I MOD AWidth >= AWidth DIV 2 then
      Color:=ARight;
    Bytes[I * 4]:=Color AND $FF;
    Bytes[I * 4 + 1]:=(Color SHR 8) AND $FF;
    Bytes[I * 4 + 2]:=(Color SHR 16) AND $FF;
    Bytes[I * 4 + 3]:=AAlpha;
  end;
  Result:=TMediaFrames.CopyVideo(Bytes, AWidth, AHeight, AWidth * 4, mpfBGRA32, Milliseconds(AIndex * 40));
end;

function Color(const AFrame: IMediaVideoFrame; AX, AY: Integer): Cardinal;
var
  Bytes: TBytes;
  Offset: Integer;
begin
  Bytes:=AFrame.CopyBytes;
  Offset:=AY * AFrame.Stride + AX * 4;
  Result:=Bytes[Offset] OR (Cardinal(Bytes[Offset + 1]) SHL 8) OR (Cardinal(Bytes[Offset + 2]) SHL 16);
end;

function Apply(const AFilters: TMediaVideoFilters; const AFrame: IMediaVideoFrame): IMediaVideoFrame;
var
  Pipe: IMediaVideoPipe;
begin
  Pipe:=TMediaFilters.CreateVideo(AFilters, AFrame.Width, AFrame.Height, TMediaRate.Create(25, 1));
  Pipe.Submit(AFrame);
  Pipe.Finish;
  Check(Pipe.Receive(Result) AND (Result.Width = Pipe.Width) AND (Result.Height = Pipe.Height), 'One filtered picture');
  Check(Result.Timestamp.Compare(AFrame.Timestamp) = 0, 'Picture time');
end;

procedure TestGeometry;
var
  Source, Frame: IMediaVideoFrame;
begin
  if NOT HasFilters(['crop', 'hflip', 'vflip', 'transpose', 'split', 'hstack']) then
    Exit;
  Source:=Picture(RED, BLUE, 64, 48, 5);
  Frame:=Apply([TMediaVideoFilter.Crop(31, 7, 33, 21)], Source);
  Check((Frame.Width = 33) AND (Frame.Height = 21) AND (Color(Frame, 0, 0) = RED) AND (Color(Frame, 1, 0) = BLUE), 'Exact crop');
  Frame:=Apply([TMediaVideoFilter.FlipHorizontal], Source);
  Check((Color(Frame, 0, 0) = BLUE) AND (Color(Frame, 63, 47) = RED), 'Horizontal flip');
  Frame:=Apply([TMediaVideoFilter.Rotate(mroClockwise90)], Source);
  Check((Frame.Width = 48) AND (Frame.Height = 64) AND (Color(Frame, 0, 0) = RED) AND (Color(Frame, 47, 63) = BLUE), 'Clockwise rotation');
  Frame:=Apply([TMediaVideoFilter.Rotate(mroClockwise270)], Source);
  Check((Color(Frame, 0, 0) = BLUE) AND (Color(Frame, 47, 63) = RED), 'Counterclockwise rotation');
  Frame:=Apply([TMediaVideoFilter.Rotate(mro180), TMediaVideoFilter.FlipVertical], Source);
  Check((Color(Frame, 0, 0) = BLUE) AND (Color(Frame, 63, 0) = RED), 'Combined filters');
  Frame:=Apply([TMediaVideoFilter.Custom('split[a][b];[a][b]hstack')], Source);
  Check((Frame.Width = 128) AND (Color(Frame, 64, 0) = RED), 'Custom graph');
end;

procedure TestFades;
var
  Pipe: IMediaVideoPipe;
  Frame: IMediaVideoFrame;
  I, Count, Level: Integer;
begin
  if NOT HasFilters(['fade']) then
    Exit;
  Pipe:=TMediaFilters.CreateVideo([TMediaVideoFilter.FadeIn(Milliseconds(1000)), TMediaVideoFilter.FadeOut(Milliseconds(1000))], 32, 32,
    TMediaRate.Create(25, 1), Milliseconds(4000));
  Count:=0;
  for I:=0 to 99 do
  begin
    Pipe.Submit(Picture(WHITE, WHITE, 32, 32, I));
    if I = 99 then
      Pipe.Finish;
    while Pipe.Receive(Frame) do
    begin
      Level:=Color(Frame, 16, 16) AND $FF;
      case Count of
        0: Check(Level < 5, 'Fade in starts black');
        12: Check(Abs(Level - 122) < 15, 'Fade in midpoint: ' + IntToStr(Level));
        26..74: Check(Level = 255, 'Full level at ' + IntToStr(Count) + ': ' + IntToStr(Level));
        88: Check(Abs(Level - 122) < 15, 'Fade out midpoint: ' + IntToStr(Level));
        99: Check(Level < 15, 'Fade out ends black: ' + IntToStr(Level));
      end;
      Inc(Count);
    end;
  end;
  Check(Count = 100, 'Faded pictures: ' + IntToStr(Count));
end;

// Pixels that differ from the background, in one corner of a 3 x 3 grid.
function Marked(const AFrame: IMediaVideoFrame; AColumn, ARow: Integer): Integer;
var
  Bytes: TBytes;
  X, Y: Integer;
begin
  Result:=0;
  Bytes:=AFrame.CopyBytes;
  for Y:=ARow * AFrame.Height DIV 3 to (ARow + 1) * AFrame.Height DIV 3 - 1 do
    for X:=AColumn * AFrame.Width DIV 3 to (AColumn + 1) * AFrame.Width DIV 3 - 1 do
      if Bytes[Y * AFrame.Stride + X * 4 + 1] > 40 then
        Inc(Result);
end;

procedure TestText;
var
  Settings: TMediaTextSettings;
  Pipe: IMediaVideoPipe;
  Frame: IMediaVideoFrame;
  I, Count, X, Y, Expected: Integer;
begin
  if NOT HasFilters(['drawtext']) then
    Exit;
  Settings:=TMediaTextSettings.Create(20, manBottomRight);
  Frame:=Apply([TMediaVideoFilter.Text('OK', Settings)], Picture(0, 0, 300, 150, 0));
  for Y:=0 to 2 do
    for X:=0 to 2 do
      Check((Marked(Frame, X, Y) > 20) = ((X = 2) AND (Y = 2)), 'Text at the bottom right');
  // Every character with a meaning in filter descriptions, taken literally.
  Settings:=TMediaTextSettings.Create(16, manCenter);
  Expected:=Marked(Apply([TMediaVideoFilter.Text('  %{n}: it''s "a\b"; [x], 100% = ' + A_UMLAUT, Settings)], Picture(0, 0, 900, 150, 0)), 1, 1);
  Check(Expected > 400, 'Special characters: ' + IntToStr(Expected));
  Settings.Start:=Milliseconds(400);
  Settings.Duration:=Milliseconds(200);
  Settings.BoxOpacity:=0.5;
  Settings.BoxColorRGB:=WHITE;
  Pipe:=TMediaFilters.CreateVideo([TMediaVideoFilter.Text('Now', Settings)], 300, 150, TMediaRate.Create(25, 1));
  for I:=0 to 24 do
    Pipe.Submit(Picture(0, 0, 300, 150, I));
  Pipe.Finish;
  Count:=0;
  while Pipe.Receive(Frame) do
  begin
    Check((Marked(Frame, 1, 1) > 100) = (Count IN [10..14]), 'Text only from 400 to 600 ms, picture ' + IntToStr(Count));
    Inc(Count);
  end;
  Check(Count = 25, 'Pictures with text');
end;

procedure TestOverlay(ADirectory: TMediaTestDirectory);
var
  Logo: String;
  Settings: TMediaOverlaySettings;
  Pipe: IMediaVideoPipe;
  Frame: IMediaVideoFrame;
  I, Count: Integer;
begin
  if NOT HasFilters(['overlay', 'colorchannelmixer', 'scale']) then
    Exit;
  Settings:=TMediaOverlaySettings.Create(manTopRight, 4);
  Pipe:=TMediaFilters.CreateVideo([TMediaVideoFilter.Overlay(Picture(WHITE, WHITE, 8, 8, 0), Settings)], 64, 48, TMediaRate.Create(25, 1));
  for I:=0 to 49 do
    Pipe.Submit(Picture(0, 0, 64, 48, I));
  Pipe.Finish;
  Count:=0;
  while Pipe.Receive(Frame) do
  begin
    Check((Color(Frame, 52, 4) = WHITE) AND (Color(Frame, 59, 11) = WHITE) AND (Color(Frame, 51, 4) = 0) AND (Color(Frame, 60, 4) = 0) AND
      (Color(Frame, 52, 12) = 0), 'Logo position in picture ' + IntToStr(Count));
    Inc(Count);
  end;
  Check(Count = 50, 'The logo stays for all pictures: ' + IntToStr(Count));
  Settings.Opacity:=0.5;
  Settings.Width:=16;
  Frame:=Apply([TMediaVideoFilter.Overlay(Picture(WHITE, WHITE, 8, 8, 0), Settings)], Picture(0, 0, 64, 48, 0));
  Check(Abs(Integer(Color(Frame, 52, 12) AND $FF) - 128) < 4, 'Half opacity and enlarged size');
  Settings:=TMediaOverlaySettings.Create(manCenter);
  Frame:=Apply([TMediaVideoFilter.Overlay(Picture(WHITE, WHITE, 8, 8, 0, 64), Settings)], Picture(0, 0, 64, 48, 0));
  Check(Abs(Integer(Color(Frame, 32, 24) AND $FF) - 64) < 4, 'Transparency of the picture itself');
  if TMediaCapabilities.HasEncoder('png') AND TMediaCapabilities.HasDecoder('png') then
  begin
    Logo:=ADirectory.FileName('logo.png');
    TMediaImages.SaveFile(Picture(WHITE, WHITE, 8, 8, 0, 64), Logo, TMediaImageWriteSettings.Default(mifPNG));
    Frame:=Apply([TMediaVideoFilter.Overlay(Logo, Settings)], Picture(0, 0, 64, 48, 0));
    Check(Abs(Integer(Color(Frame, 32, 24) AND $FF) - 64) < 4, 'Transparency of a picture file');
  end;
end;

// Half a second of a tone from AStart, otherwise silence, in 2 s of sound.
procedure FilterTone(const AFilters: TMediaAudioFilters; ALevel: Integer; out ASamples: TBytes; const ATotal: TMediaTime);
var
  Pipe: IMediaAudioPipe;
  Buffer: IMediaAudioBuffer;
  Bytes, Received: TBytes;
  Value: SmallInt;
  I, J, Index, Used: Integer;
begin
  Pipe:=TMediaFilters.CreateAudio(AFilters, ATotal);
  SetLength(ASamples, 0);
  Used:=0;
  for I:=0 to 99 do
  begin
    SetLength(Bytes, 960 * 4);
    for J:=0 to 959 do
    begin
      Index:=I * 960 + J;
      Value:=0;
      if (Index >= 48000) AND (Index < 72000) then
        Value:=Round(ALevel * Sin(Index * 2 * Pi * 1000 / 48000));
      Move(Value, Bytes[J * 4], 2);
      Move(Value, Bytes[J * 4 + 2], 2);
    end;
    Pipe.Submit(TMediaFrames.CopyAudio(Bytes, 960, 48000, msfS16, TMediaChannelLayout.Stereo, Milliseconds(I * 20)));
    if I = 99 then
      Pipe.Finish;
    while Pipe.Receive(Buffer) do
    begin
      Check((Buffer.SampleRate = 48000) AND (Buffer.SampleFormat = msfS16) AND (Buffer.ChannelLayout.Channels = 2) AND
        (Abs(Buffer.Timestamp.Microseconds - Int64(Used DIV 4) * 1000000 DIV 48000) <= 1), 'Sound format and clock');
      Received:=Buffer.CopyBytes;
      SetLength(ASamples, Used + Length(Received));
      Move(Received[0], ASamples[Used], Length(Received));
      Inc(Used, Length(Received));
    end;
  end;
end;

function Peak(const ASamples: TBytes; AFrom, ACount: Integer): Integer;
var
  Value: SmallInt;
  I: Integer;
begin
  Result:=0;
  for I:=AFrom to AFrom + ACount - 1 do
  begin
    Move(ASamples[I * 4], Value, 2);
    if Abs(Integer(Value)) > Result then
      Result:=Abs(Integer(Value));
  end;
end;

function Onset(const ASamples: TBytes): Integer;
begin
  Result:=0;
  while (Result < Length(ASamples) DIV 4 - 48) AND (Peak(ASamples, Result, 48) < 100) do
    Inc(Result, 48);
end;

procedure TestAudio;
var
  Samples: TBytes;
begin
  if HasFilters(['volume']) then
  begin
    FilterTone([TMediaAudioFilter.Volume(-6.0206)], 10000, Samples, TMediaTime.Unknown);
    Check((Length(Samples) = 96000 * 4) AND (Abs(Peak(Samples, 50000, 10000) - 5000) <= 2) AND (Abs(Onset(Samples) - 48000) <= 48), 'Volume');
  end;
  if HasFilters(['afade']) then
  begin
    FilterTone([TMediaAudioFilter.FadeOut(Milliseconds(800))], 10000, Samples, Milliseconds(2000));
    Check((Peak(Samples, 48000, 4800) > 9900) AND (Abs(Peak(Samples, 71900, 96) - 6250) < 300), 'Sound fades out towards the end: ' +
      IntToStr(Peak(Samples, 71900, 96)));
  end;
  if HasFilters(['loudnorm']) then
  begin
    FilterTone([TMediaAudioFilter.Loudness(-16)], 400, Samples, TMediaTime.Unknown);
    Check(Peak(Samples, 50000, 10000) > 1200, 'Loudness raises quiet sound: ' + IntToStr(Peak(Samples, 50000, 10000)));
    Check(Abs(Onset(Samples) - 48000) <= 480, 'Loudness keeps sound in time: ' + IntToStr(Onset(Samples)));
    Check(Abs(Length(Samples) DIV 4 - 96000) <= 480, 'Loudness keeps the duration: ' + IntToStr(Length(Samples) DIV 4));
  end;
end;

procedure TestDeinterlace;
var
  Settings: TMediaReaderSettings;
  Reader: IMediaReader;
  Sample: IMediaSample;
  Frame: IMediaVideoFrame;
  Mode: TMediaDeinterlace;
  Pass, Count, X, Expected, Combed: Integer;
  Last: Int64;
begin
  for Mode:=mdiOff to mdiFields do
  begin
    if (Mode <> mdiOff) AND NOT HasFilters(['bwdif']) then
      Exit;
    Settings:=TMediaReaderSettings.Default;
    Settings.Deinterlace:=Mode;
    Reader:=TMediaReader.OpenFile(Fixture('interlaced.mkv'), Settings);
    // The second pass checks that seeking starts the filter again.
    for Pass:=0 to 1 do
    begin
      Count:=0;
      Combed:=0;
      Last:=-1;
      while Reader.ReadSample(Sample) = mrsSample do
      begin
        Frame:=Sample AS IMediaVideoFrame;
        Check(Frame.Timestamp.Microseconds > Last, 'Deinterlaced times advance');
        Last:=Frame.Timestamp.Microseconds;
        // Left edge of the box in one line of each field.
        X:=0;
        while (X < 127) AND ((Color(Frame, X, 48) AND $FF) < 128) do
          Inc(X);
        if (Color(Frame, X, 49) AND $FF) < 128 then
          Inc(Combed);
        if Mode = mdiFields then
        begin
          // FFmpeg's overlay counts the pictures of the fixture from one.
          Expected:=((Count + 1) * 4) MOD 96;
          Check(Abs(X - Expected) <= 2, 'Box position in field ' + IntToStr(Count) + ': ' + IntToStr(X));
          Check(Abs(Last - Int64(Count) * 20000) <= 1000, 'Field time ' + IntToStr(Count));
        end;
        Inc(Count);
      end;
      case Mode of
        mdiOff: Check((Count = 50) AND (Combed > 40), 'The fixture is interlaced: ' + IntToStr(Combed));
        mdiFrames: Check((Count = 50) AND (Combed = 0), 'One clean picture per frame: ' + IntToStr(Count) + ', ' + IntToStr(Combed));
        mdiFields: Check((Count = 100) AND (Combed = 0), 'One clean picture per field: ' + IntToStr(Count) + ', ' + IntToStr(Combed));
      end;
      Reader.Seek(Milliseconds(0));
    end;
  end;
end;

// Reads a converted file: pictures, samples, end times and the last brightness.
procedure Measure(const AFilename: String; out AFrames, ASamples, ALastLevel: Integer; out AEnd: Double; out AInfo: TMediaInfo);
var
  Reader: IMediaReader;
  Sample: IMediaSample;
  Video: IMediaVideoFrame;
begin
  AFrames:=0;
  ASamples:=0;
  AEnd:=0;
  Reader:=TMediaReader.OpenFile(AFilename, TMediaReaderSettings.Default);
  while Reader.ReadSample(Sample) = mrsSample do
    if Sample.Kind = mkVideo then
    begin
      Video:=Sample AS IMediaVideoFrame;
      if AFrames = 0 then
        Check(Video.Timestamp.Microseconds < 1000, 'Output starts at zero');
      AEnd:=Video.Timestamp.Seconds;
      Inc(AFrames);
    end else
      Inc(ASamples, (Sample AS IMediaAudioBuffer).SampleCount);
  ALastLevel:=Peak(Video.CopyBytes, 0, 0) + Integer(Color(Video, Video.Width DIV 2, Video.Height DIV 2) AND $FF);
  AInfo:=Reader.Info;
end;

function ConvertSettings: TMediaAVConvertSettings;
var
  Output: TMediaWriterSettings;
begin
  Result:=TMediaAVConvertSettings.H264AACMP4;
  Output:=Result.Output;
  // Available in every build.
  Output.Video:=TMediaVideoEncoding.Create(mvcMPEG4, 0, 0, TMediaRate.Unknown);
  Result.Output:=Output;
end;

procedure TestConversion(ADirectory: TMediaTestDirectory);
var
  Settings: TMediaAVConvertSettings;
  Sound: TMediaAudioConvertSettings;
  Converted: TMediaConversionResult;
  Info: TMediaInfo;
  Frames, Samples, Level: Integer;
  Finish: Double;
begin
  if NOT HasFilters(['atempo', 'fade', 'afade', 'crop']) then
    Exit;
  Settings:=ConvertSettings;
  Settings.Speed:=2;
  Settings.VideoFilters:=[TMediaVideoFilter.FadeOut(Milliseconds(500))];
  Settings.AudioFilters:=[TMediaAudioFilter.FadeOut(Milliseconds(500))];
  TMediaConvert.MediaFile(Fixture('remux.mp4'), ADirectory.FileName('fast.mp4'), Settings);
  Measure(ADirectory.FileName('fast.mp4'), Frames, Samples, Level, Finish, Info);
  Check((Frames = 100) AND (Abs(Finish - 1.98) < 0.002) AND (Abs(Samples - 96000) < 2500) AND (Level < 40), 'Double speed with fade out: ' +
    IntToStr(Frames) + ' pictures, ' + IntToStr(Samples) + ' samples, last level ' + IntToStr(Level));

  Settings:=ConvertSettings;
  Settings.Start:=Milliseconds(1000);
  Settings.Duration:=Milliseconds(1000);
  Settings.Speed:=0.5;
  Settings.VideoFilters:=[TMediaVideoFilter.Crop(0, 0, 32, 48)];
  Converted:=TMediaConvert.MediaFile(Fixture('remux.mp4'), ADirectory.FileName('slow.mp4'), Settings);
  Measure(ADirectory.FileName('slow.mp4'), Frames, Samples, Level, Finish, Info);
  Check((Frames = 25) AND (Abs(Finish - 1.92) < 0.002) AND (Samples = 96000) AND (Abs(Converted.Duration.Seconds - 2) < 0.001),
    'Half speed of a range: ' + IntToStr(Frames) + ' pictures, ' + IntToStr(Samples) + ' samples');
  Check((Info.Streams[0].Width = 32) AND (Info.Streams[0].Height = 48), 'The output size follows the crop');

  // Only one kind filtered: the other one must keep in step with the range.
  Settings:=ConvertSettings;
  Settings.Start:=Milliseconds(1000);
  Settings.Duration:=Milliseconds(1000);
  Settings.AudioFilters:=[TMediaAudioFilter.Volume(-3)];
  TMediaConvert.MediaFile(Fixture('remux.mp4'), ADirectory.FileName('sound.mp4'), Settings);
  Measure(ADirectory.FileName('sound.mp4'), Frames, Samples, Level, Finish, Info);
  Check((Frames = 25) AND (Samples = 48000), 'Sound filter in a range: ' + IntToStr(Frames) + ', ' + IntToStr(Samples));

  Settings:=ConvertSettings;
  Settings.VideoFilters:=[TMediaVideoFilter.FadeIn(Milliseconds(100))];
  TMediaConvert.MediaFile(Fixture('rotated.mp4'), ADirectory.FileName('upright.mp4'), Settings);
  Info:=TMediaProbe.ProbeFile(ADirectory.FileName('upright.mp4'), TMediaInputSettings.Default);
  TMediaConvert.MediaFile(Fixture('rotated.mp4'), ADirectory.FileName('plain.mp4'), ConvertSettings);
  Check((Info.Streams[0].Width = TMediaProbe.ProbeFile(ADirectory.FileName('plain.mp4'), TMediaInputSettings.Default).Streams[0].Width) AND
    (Info.Streams[0].Height > 0), 'Rotated source stays upright');

  if HasFilters(['bwdif']) then
  begin
    Settings:=ConvertSettings;
    Settings.Deinterlace:=mdiFields;
    Converted:=TMediaConvert.MediaFile(Fixture('interlaced.mkv'), ADirectory.FileName('smooth.mp4'), Settings);
    Check(Converted.VideoFrames = 100, 'Converted fields: ' + IntToStr(Converted.VideoFrames));
  end;

  Sound:=TMediaAudioConvertSettings.FLAC;
  Sound.Start:=Milliseconds(1000);
  Sound.Duration:=Milliseconds(2000);
  Sound.Speed:=1.25;
  Sound.Filters:=[TMediaAudioFilter.FadeIn(Milliseconds(200)), TMediaAudioFilter.FadeOut(Milliseconds(200))];
  Converted:=TMediaConvert.AudioFile(Fixture('remux.mp4'), ADirectory.FileName('sound.flac'), Sound);
  Check(Converted.AudioSamples = 76800, 'Faster sound range: ' + IntToStr(Converted.AudioSamples));
end;

procedure TestErrors(ADirectory: TMediaTestDirectory);
var
  Settings: TMediaAVConvertSettings;
  Stage, Failures: Integer;
  Failed: String;
begin
  Failures:=0;
  Failed:='';
  for Stage:=0 to 5 do
    try
      case Stage of
        0: Apply([TMediaVideoFilter.Custom('nosuchfilter')], Picture(0, 0, 8, 8, 0));
        1: Apply([TMediaVideoFilter.Custom('fade=nosuchoption=1')], Picture(0, 0, 8, 8, 0));
        2: Apply([TMediaVideoFilter.FadeOut(Milliseconds(100))], Picture(0, 0, 8, 8, 0));
        3: TMediaVideoFilter.Crop(-1, 0, 4, 4);
        4:
          begin
            Settings:=ConvertSettings;
            Settings.Speed:=20;
            Settings.Validate;
          end;
        5:
          begin
            Settings:=ConvertSettings;
            Settings.VideoFilters:=[TMediaVideoFilter.Custom('nosuchfilter')];
            TMediaConvert.MediaFile(Fixture('remux.mp4'), ADirectory.FileName('failed.mp4'), Settings);
          end;
      end;
      Failed:=Failed + ' ' + IntToStr(Stage);
    except
      on E: EFFmpegMediaError do
      begin
        Inc(Failures);
        if Stage IN [0, 5] then
          Check((E.Category = mecUnsupported) AND (Pos('nosuchfilter', E.Message) > 0), 'Missing filters are named: ' + E.Message);
      end;
    end;
  Check((Failures = 6) AND NOT FileExists(ADirectory.FileName('failed.mp4')), 'Mistakes are rejected, except' + Failed);
end;

var
  Directory: TMediaTestDirectory;
begin
  try
    Directory:=TMediaTestDirectory.Create;
    try
      TestGeometry;
      TestFades;
      TestText;
      TestOverlay(Directory);
      TestAudio;
      TestDeinterlace;
      TestConversion(Directory);
      TestErrors(Directory);
    finally
      Directory.Free;
    end;
    WriteLn('PASS: picture and sound filters, deinterlacing, speed and filtered conversion');
  except
    on E: Exception do
    begin
      WriteLn(E.ClassName, ': ', E.Message);
      Halt(1);
    end;
  end;
end.
