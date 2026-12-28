program MediaHelpersSmoke;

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
  TFFmpeg.Media.Reader,
  TFFmpeg.Media.Writer,
  TFFmpeg.Media.Remux,
  TFFmpeg.Media.Convert,
  TFFmpeg.Media.Join,
  TFFmpeg.Media.Thumbnails,
  TFFmpeg.Media.Waveform,
  MediaTestSupport;

procedure Check(ACondition: Boolean; const AMessage: String);
begin
  if NOT ACondition then
    raise Exception.Create(AMessage);
end;

function Fixture(const AName: String): String;
begin
  Result:=ExpandFileName(ExtractFilePath(ParamStr(0)) + '..' + PathDelim + 'fixtures' + PathDelim + AName);
end;

function Milliseconds(AValue: Int64): TMediaTime;
begin
  Result:=TMediaTime.FromMicroseconds(AValue * 1000);
end;

function Probe(const AFilename: String): TMediaInfo;
begin
  Result:=TMediaProbe.ProbeFile(AFilename, TMediaInputSettings.Default);
end;

procedure CheckChapters(const AFilename: String; const ATitles: Array of String; const AStarts: Array of Integer; ATolerance: Integer = 1);
var
  Chapters: TMediaChapters;
  I: Integer;
begin
  Chapters:=Probe(AFilename).Chapters;
  Check(Length(Chapters) = Length(ATitles), ExtractFileName(AFilename) + ' has ' + IntToStr(Length(Chapters)) + ' chapters');
  for I:=0 to High(ATitles) do
    Check((Chapters[I].Title = ATitles[I]) AND (Abs(Chapters[I].StartTime.Microseconds - Int64(AStarts[I]) * 1000) <= ATolerance * 1000),
      ExtractFileName(AFilename) + ' chapter ' + IntToStr(I) + ': ' + Chapters[I].Title + ' at ' + FloatToStr(Chapters[I].StartTime.Seconds));
end;

// Available in every build.
function ConvertSettings: TMediaAVConvertSettings;
var
  Output: TMediaWriterSettings;
begin
  Result:=TMediaAVConvertSettings.H264AACMP4;
  Output:=Result.Output;
  Output.Video:=TMediaVideoEncoding.Create(mvcMPEG4, 0, 0, TMediaRate.Unknown);
  Result.Output:=Output;
end;

procedure TestChapters(ADirectory: TMediaTestDirectory);
var
  Settings: TMediaAVConvertSettings;
  Remux: TMediaRemuxSettings;
  Failed: Boolean;
begin
  CheckChapters(Fixture('remux.mkv'), ['Opening', 'Ending'], [0, 2000]);
  Settings:=ConvertSettings;
  Settings.Start:=Milliseconds(1000);
  Settings.Duration:=Milliseconds(2000);
  Settings.Speed:=2;
  TMediaConvert.MediaFile(Fixture('remux.mkv'), ADirectory.FileName('range.mp4'), Settings);
  CheckChapters(ADirectory.FileName('range.mp4'), ['Opening', 'Ending'], [0, 500]);
  Check(Abs(Probe(ADirectory.FileName('range.mp4')).Duration.Seconds - 1) < 0.05, 'Chapters do not prolong the file');
  Settings:=ConvertSettings;
  Settings.CopyChapters:=False;
  TMediaConvert.MediaFile(Fixture('remux.mkv'), ADirectory.FileName('none.mp4'), Settings);
  CheckChapters(ADirectory.FileName('none.mp4'), [], []);
  // Other chapters without encoding again.
  Remux:=TMediaRemuxSettings.Default;
  Remux.Chapters:=[TMediaChapter.Create('Eins', Milliseconds(0)), TMediaChapter.Create('Zw' + O_UMLAUT + 'lf', Milliseconds(1500)),
    TMediaChapter.Create('Drei', Milliseconds(3000))];
  TMediaRemux.CopyFile(Fixture('remux.mkv'), ADirectory.FileName('edited.mp4'), Remux);
  CheckChapters(ADirectory.FileName('edited.mp4'), ['Eins', 'Zw' + O_UMLAUT + 'lf', 'Drei'], [0, 1500, 3000]);
  Failed:=False;
  Remux.Chapters:=[TMediaChapter.Create('B', Milliseconds(1000)), TMediaChapter.Create('A', Milliseconds(0))];
  try
    Remux.Validate;
  except
    on E: EFFmpegMediaError do
      Failed:=E.Category = mecInvalidSettings;
  end;
  Check(Failed, 'Unsorted chapters are rejected');
end;

// Decodes a whole file and checks that nothing is missing or doubled.
procedure CheckContinuous(const AFilename: String; AFrames: Integer; ASeconds: Double; ASamples: Integer; ASampleTolerance: Integer);
var
  Reader: IMediaReader;
  Sample: IMediaSample;
  Frames, Samples: Integer;
  Last, Step: Int64;
begin
  Reader:=TMediaReader.OpenFile(AFilename, TMediaReaderSettings.Default);
  Frames:=0;
  Samples:=0;
  Last:=-1;
  while Reader.ReadSample(Sample) = mrsSample do
    if Sample.Kind = mkVideo then
    begin
      if Last >= 0 then
      begin
        Step:=Sample.Timestamp.Microseconds - Last;
        Check((Step > 19000) AND (Step < 95000), 'Picture ' + IntToStr(Frames) + ' follows after ' + IntToStr(Step) + ' us');
      end;
      Last:=Sample.Timestamp.Microseconds;
      Inc(Frames);
    end else
      Inc(Samples, (Sample AS IMediaAudioBuffer).SampleCount);
  Check(Frames = AFrames, ExtractFileName(AFilename) + ' pictures: ' + IntToStr(Frames));
  Check((AFrames = 0) OR (Abs(Last / 1000000 + 0.04 - ASeconds) < 0.03), ExtractFileName(AFilename) + ' ends at ' + FloatToStr(Last / 1000000));
  Check(Abs(Samples - ASamples) <= ASampleTolerance, ExtractFileName(AFilename) + ' samples: ' + IntToStr(Samples));
end;

procedure TestJoin(ADirectory: TMediaTestDirectory);
var
  Settings: TMediaJoinSettings;
  Convert: TMediaAVConvertSettings;
  Joined: TMediaJoinResult;
  Parts: TMediaJoinParts;
  Info: TMediaInfo;
  Name: String;
  Failed: Boolean;
begin
  for Name IN TMediaStrings.Create('joined.mp4', 'joined.mkv', 'joined.ts') do
  begin
    Joined:=TMediaJoin.Files([Fixture('remux.mp4'), Fixture('remux.mp4'), Fixture('remux.mp4')], ADirectory.FileName(Name));
    Check(Joined.Copied AND (Joined.Reason = '') AND (Length(Joined.Positions) = 3), 'Equal files are copied: ' + Joined.Reason);
    Check((Abs(Joined.Positions[1].Seconds - 4) < 0.002) AND (Abs(Joined.Positions[2].Seconds - 8) < 0.002), 'Positions of copied files');
    CheckContinuous(ADirectory.FileName(Name), 300, 12, 576000, 3100);
  end;
  CheckChapters(ADirectory.FileName('joined.mp4'), ['remux', 'remux', 'remux'], [0, 4000, 8000], 2);
  // The same encoding in containers with different clocks.
  Joined:=TMediaJoin.Files([Fixture('remux.mp4'), ADirectory.FileName('joined.mkv')], ADirectory.FileName('mixed.mp4'));
  Check(Joined.Copied, 'Containers may differ: ' + Joined.Reason);
  CheckContinuous(ADirectory.FileName('mixed.mp4'), 400, 16, 768000, 4100);

  // Different sizes, codecs and rates, and a file without sound.
  Settings:=TMediaJoinSettings.Default;
  Settings.Convert:=ConvertSettings;
  Parts:=[TMediaJoinPart.Create(Fixture('remux.mp4'), Milliseconds(500), Milliseconds(1000)), TMediaJoinPart.Create(Fixture('interlaced.mkv')),
    TMediaJoinPart.Create(Fixture('remux.mkv'), Milliseconds(1500), Milliseconds(1000))];
  Parts[1].Title:='Silent';
  Joined:=TMediaJoin.Parts(Parts, ADirectory.FileName('converted.mp4'), Settings);
  Check(NOT Joined.Copied AND (Joined.Reason <> '') AND (Joined.Positions[1].Microseconds = 1000000) AND
    (Joined.Positions[2].Microseconds = 3000000), 'Unequal files are converted');
  // Both ranges begin and end within a picture, which adds one to each.
  CheckContinuous(ADirectory.FileName('converted.mp4'), 102, 4, 192000, 0);
  CheckChapters(ADirectory.FileName('converted.mp4'), ['remux', 'Silent', 'remux'], [0, 1000, 3000]);
  Info:=Probe(ADirectory.FileName('converted.mp4'));
  Check((Info.Streams[0].Width = 64) AND (Info.Streams[0].Height = 48), 'The size follows the first file');

  Settings.Chapters:=mjcSource;
  Joined:=TMediaJoin.Files([Fixture('remux.mkv'), Fixture('remux.mkv')], ADirectory.FileName('own.mkv'), Settings);
  Check(Joined.Copied, 'Files with chapters are copied');
  CheckChapters(ADirectory.FileName('own.mkv'), ['Opening', 'Ending', 'Opening', 'Ending'], [0, 2000, 4000, 6000], 3);

  // Copied ranges begin at the keyframe before the start, here every second, and
  // the chapters take that into account.
  Settings.Mode:=mjmCopy;
  Settings.Chapters:=mjcFiles;
  Parts:=[TMediaJoinPart.Create(Fixture('remux.mp4'), Milliseconds(1500), Milliseconds(1500)), TMediaJoinPart.Create(Fixture('remux.mp4'))];
  Joined:=TMediaJoin.Parts(Parts, ADirectory.FileName('ranges.mp4'), Settings);
  Check(Abs(Joined.Positions[1].Seconds - 2) < 0.05, 'Copied range: ' + FloatToStr(Joined.Positions[1].Seconds));
  CheckChapters(ADirectory.FileName('ranges.mp4'), ['remux', 'remux'], [0, 2000]);

  // Sound only; the picture of later files is ignored.
  Convert:=Settings.Convert;
  Settings.Convert:=Convert;
  Settings.Mode:=mjmConvert;
  Settings.Chapters:=mjcNone;
  Joined:=TMediaJoin.Files([Fixture('markers.wav'), Fixture('remux.mp4')], ADirectory.FileName('sound.m4a'), Settings);
  Check(Abs(Joined.Duration.Seconds - Probe(Fixture('markers.wav')).Duration.Seconds - 4) < 0.05, 'Joined sound: ' + FloatToStr(Joined.Duration.Seconds));
  // Containers that cannot hold the configured AAC get their own codec.
  TMediaJoin.Files([Fixture('markers.wav'), Fixture('remux.mp4')], ADirectory.FileName('sound.flac'), Settings);
  Check(Probe(ADirectory.FileName('sound.flac')).Streams[0].CodecName = 'flac', 'Codec of a FLAC file');
  Failed:=False;
  Settings.Mode:=mjmCopy;
  try
    TMediaJoin.Files([Fixture('remux.mp4'), Fixture('interlaced.mkv')], ADirectory.FileName('failed.mp4'), Settings);
  except
    on E: EFFmpegMediaError do
      Failed:=E.Category = mecUnsupported;
  end;
  Check(Failed AND NOT FileExists(ADirectory.FileName('failed.mp4')), 'Unequal files cannot be copied');
end;

procedure TestThumbnails(ADirectory: TMediaTestDirectory);
var
  Settings: TMediaThumbnailSettings;
  Sheet: TMediaThumbnailSheet;
  I: Integer;
begin
  Settings:=TMediaThumbnailSettings.Default;
  Settings.Columns:=4;
  Settings.Rows:=2;
  Settings.Width:=32;
  Settings.Spacing:=2;
  Settings.BackgroundRGB:=$112233;
  Sheet:=TMediaThumbnails.Sheet(Fixture('remux.mp4'), Settings);
  Check((Length(Sheet.Thumbnails) = 8) AND (Sheet.Picture.Width = 4 * 34 + 2) AND (Sheet.Picture.Height = 2 * 26 + 2), 'Sheet size');
  for I:=0 to 7 do
    Check(Abs(Sheet.Thumbnails[I].Time.Seconds - (I + 0.5) / 2) < 0.041, 'Time of thumbnail ' + IntToStr(I) + ': ' + FloatToStr(Sheet.Thumbnails[I].Time.Seconds));
  Check((Sheet.Thumbnails[5].Left = 36) AND (Sheet.Thumbnails[5].Top = 28) AND (Sheet.Picture.CopyBytes[0] = $33), 'Sheet layout');
  Settings.Exact:=False;
  Settings.Start:=Milliseconds(2000);
  Sheet:=TMediaThumbnails.Sheet(Fixture('remux.mp4'), Settings);
  Check((Sheet.Thumbnails[0].Time.Microseconds = 2000000) AND (Sheet.Thumbnails[7].Time.Microseconds = 3000000), 'Fast thumbnails are keyframes');
  if TMediaCapabilities.HasFilter('drawtext') then
  begin
    Settings:=TMediaThumbnailSettings.Default;
    Settings.ShowTimes:=True;
    TMediaThumbnails.SheetFile(Fixture('rotated.mp4'), ADirectory.FileName('sheet.jpg'), Settings);
    Check(FileExists(ADirectory.FileName('sheet.jpg')), 'Sheet file');
  end;
end;

// One second of silence, then a second with 0.5 left and 0.25 right.
procedure WriteTone(const AFilename: String);
var
  Writer: IMediaWriter;
  Bytes: TBytes;
  Value: SmallInt;
  I: Integer;
begin
  SetLength(Bytes, 88200 * 4);
  for I:=44100 to 88199 do
  begin
    Value:=Round(16384 * Sin((I - 44100) * 2 * Pi * 441 / 44100));
    Move(Value, Bytes[I * 4], 2);
    Value:=Value DIV 2;
    Move(Value, Bytes[I * 4 + 2], 2);
  end;
  Writer:=TMediaWriter.OpenFile(AFilename, TMediaWriterSettings.PCMWave(44100, 2));
  Writer.SubmitAudio(TMediaFrames.CopyAudio(Bytes, 88200, 44100, msfS16, TMediaChannelLayout.Stereo, Milliseconds(0)));
  Writer.Finish;
end;

procedure TestWaveform(ADirectory: TMediaTestDirectory);
var
  Settings: TMediaWaveformSettings;
  Waveform, Small: TMediaWaveform;
  Picture: IMediaVideoFrame;
  Bytes: TBytes;
  Point: TMediaWaveformPoint;
  I: Integer;
begin
  WriteTone(ADirectory.FileName('tone.wav'));
  Waveform:=TMediaWaveform.AnalyzeFile(ADirectory.FileName('tone.wav'));
  Check((Waveform.Channels = 2) AND (Waveform.Count = 200) AND (Waveform.Duration.Microseconds = 2000000), 'Points: ' + IntToStr(Waveform.Count));
  for I:=0 to 199 do
  begin
    Point:=Waveform.Points[0, I];
    if I < 100 then
      Check((Point.Maximum = 0) AND (Point.Minimum = 0) AND (Point.RMS = 0), 'Silence at ' + IntToStr(I))
    else
    begin
      Check((Abs(Point.Maximum - 0.5) < 0.001) AND (Abs(Point.Minimum + 0.5) < 0.001) AND (Abs(Point.RMS - 0.35355) < 0.015),
        'Left level at ' + IntToStr(I) + ': ' + FloatToStr(Point.Maximum) + ', RMS ' + FloatToStr(Point.RMS));
      Check(Abs(Waveform.Points[1, I].Maximum - 0.25) < 0.001, 'Right level at ' + IntToStr(I));
    end;
  end;
  Small:=Waveform.Resample(2);
  Check((Small.Count = 2) AND (Small.Points[0, 0].RMS = 0) AND (Abs(Small.Points[0, 1].RMS - 0.35355) < 0.001), 'Fewer points');
  Check(Waveform.Resample(1000).Count = 1000, 'More points');
  Picture:=Waveform.Render(100, 80, $FF0000, $00FF00, $0000FF);
  Bytes:=Picture.CopyBytes;
  // Left channel: rows 0-39 around 19.5, the extremes reach half of that.
  Check((Bytes[(5 * 100 + 75) * 4] = $FF) AND (Bytes[(11 * 100 + 75) * 4 + 2] = $FF) AND (Bytes[(18 * 100 + 75) * 4 + 1] = $FF) AND
    (Bytes[(11 * 100 + 25) * 4] = $FF), 'Rendered waveform');
  Settings:=TMediaWaveformSettings.Default;
  Settings.Start:=Milliseconds(900);
  Settings.Duration:=Milliseconds(200);
  Settings.Channels:=1;
  Settings.PointsPerSecond:=30;
  Waveform:=TMediaWaveform.AnalyzeFile(ADirectory.FileName('tone.wav'), Settings);
  Check((Waveform.Channels = 1) AND (Waveform.Count = 6) AND (Waveform.Points[0, 2].Maximum < 0.01) AND (Waveform.Points[0, 3].Maximum > 0.3),
    'Range of the sound: ' + IntToStr(Waveform.Count));
end;

var
  Directory: TMediaTestDirectory;
begin
  try
    Directory:=TMediaTestDirectory.Create;
    try
      TestChapters(Directory);
      TestThumbnails(Directory);
      TestWaveform(Directory);
      TestJoin(Directory);
    finally
      Directory.Free;
    end;
    WriteLn('PASS: chapters, thumbnails, waveforms and joined files');
  except
    on E: Exception do
    begin
      WriteLn(E.ClassName, ': ', E.Message);
      Halt(1);
    end;
  end;
end.
