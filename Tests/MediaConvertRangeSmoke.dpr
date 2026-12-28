program MediaConvertRangeSmoke;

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
  TFFmpeg.Media,
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Reader,
  TFFmpeg.Media.Writer,
  TFFmpeg.Media.Convert,
  MediaTestSupport;

type
  TDecoded = record
    Times: Array of Int64;
    Pixels: Array of TBytes;
    Audio: Array of SmallInt;
    AudioStart: Int64;
    Width: Integer;
    Height: Integer;
  end;

procedure Check(ACondition: Boolean; const AMessage: String);
begin
  if NOT ACondition then
    raise Exception.Create(AMessage);
end;

function Fixture(const AName: String): String;
begin
  Result:=ExpandFileName(ExtractFilePath(ParamStr(0)) + '..' + PathDelim + 'fixtures' + PathDelim + AName);
end;

function Decode(const AFilename: String): TDecoded;
var
  Settings: TMediaReaderSettings;
  Reader: IMediaReader;
  Sample: IMediaSample;
  Bytes: TBytes;
  Count, Base, I: Integer;
begin
  Result:=Default(TDecoded);
  Result.AudioStart:=-1;
  Settings:=TMediaReaderSettings.Default;
  Settings.Channels:=1;
  Reader:=TMediaReader.OpenFile(AFilename, Settings);
  while Reader.ReadSample(Sample) = mrsSample do
  begin
    Bytes:=Sample.CopyBytes;
    if Sample.Kind = mkVideo then
    begin
      Count:=Length(Result.Times);
      SetLength(Result.Times, Count + 1);
      SetLength(Result.Pixels, Count + 1);
      Result.Times[Count]:=Sample.Timestamp.Microseconds;
      Result.Pixels[Count]:=Bytes;
      Result.Width:=(Sample AS IMediaVideoFrame).Width;
      Result.Height:=(Sample AS IMediaVideoFrame).Height;
    end else
    begin
      if Result.AudioStart < 0 then
        Result.AudioStart:=Sample.Timestamp.Microseconds;
      Base:=Length(Result.Audio);
      SetLength(Result.Audio, Base + Length(Bytes) DIV 2);
      for I:=0 to Length(Bytes) DIV 2 - 1 do
        Result.Audio[Base + I]:=SmallInt(Bytes[I * 2] OR (Bytes[I * 2 + 1] SHL 8));
    end;
  end;
  Reader.Close;
end;

function Distance(const AFirst, ASecond: TBytes): Double;
var
  I: Integer;
  Sum: Int64;
begin
  Check(Length(AFirst) = Length(ASecond), 'Comparable frame sizes');
  Sum:=0;
  for I:=0 to Length(AFirst) - 1 do
    Inc(Sum, Abs(Integer(AFirst[I]) - Integer(ASecond[I])));
  Result:=Sum / Length(AFirst);
end;

// The test pattern changes every frame, so the nearest source frame identifies
// the output frame even after lossy encoding.
function Nearest(const ASource: TDecoded; const APixels: TBytes): Integer;
var
  I: Integer;
  Best, Value: Double;
begin
  Result:=-1;
  Best:=1E9;
  for I:=0 to Length(ASource.Pixels) - 1 do
  begin
    Value:=Distance(ASource.Pixels[I], APixels);
    if Value < Best then
    begin
      Best:=Value;
      Result:=I;
    end;
  end;
end;

procedure TestRange(ADirectory: TMediaTestDirectory; const ASource, AExtension: String; AStart, ADuration: Double;
  AFirst, ACount: Integer);
var
  Settings: TMediaAVConvertSettings;
  Converted: TMediaConversionResult;
  Source, Output: TDecoded;
  Options: TMediaOptions;
  Writer: TMediaWriterSettings;
  Video: TMediaVideoEncoding;
  Name, Filename: String;
  I, Expected: Integer;
begin
  Name:=ASource + AExtension + '@' + IntToStr(Round(AStart * 1000));
  Filename:=ADirectory.FileName('range' + IntToStr(Round(AStart * 1000)) + '-' + ASource + AExtension);
  Settings:=TMediaAVConvertSettings.H264OpusMatroska;
  if AExtension = '.mp4' then
    Settings:=TMediaAVConvertSettings.H264AACMP4;
  // Neighboring pictures differ less than ordinary encoding noise. Compare two
  // lossless conversions so that every picture is identified reliably.
  SetLength(Options, 1);
  Options[0]:=TMediaOption.Create(mosEncoder, 'crf', '0');
  Writer:=Settings.Output;
  Video:=Writer.Video;
  Video.Options:=Options;
  Writer.Video:=Video;
  Writer.Overwrite:=True;
  Settings.Output:=Writer;
  TFFmpegMedia.ConvertFile(Fixture(ASource), ADirectory.FileName('full' + AExtension), Settings);
  Settings.Start:=TMediaTime.FromSeconds(AStart);
  Settings.Duration:=TMediaTime.FromSeconds(ADuration);
  Converted:=TFFmpegMedia.ConvertFile(Fixture(ASource), Filename, Settings);
  Check(Converted.VideoFrames = ACount, Name + ': frame count ' + IntToStr(Converted.VideoFrames));
  Check(Converted.AudioSamples = Round(ADuration * 48000), Name + ': audio samples ' + IntToStr(Converted.AudioSamples));
  Check(Abs(Converted.Duration.Seconds - ADuration) < 0.0001, Name + ': duration');
  Source:=Decode(ADirectory.FileName('full' + AExtension));
  Output:=Decode(Filename);
  Check(Length(Output.Pixels) = ACount, Name + ': decoded frame count');
  Check(Length(Output.Audio) = Round(ADuration * 48000), Name + ': decoded audio samples ' + IntToStr(Length(Output.Audio)));
  Check((Abs(Output.Times[0]) <= 1000) AND (Abs(Output.AudioStart) <= 1000), Name + ': both streams start together');
  for I:=0 to ACount - 1 do
  begin
    Expected:=AFirst + I;
    Check(Nearest(Source, Output.Pixels[I]) = Expected, Name + ': wrong picture ' + IntToStr(I));
    Check(Distance(Source.Pixels[Expected], Output.Pixels[I]) = 0, Name + ': picture differs from the full conversion');
    if I > 0 then
      Check(Abs(Source.Times[Expected] - Round(AStart * 1000000) - Output.Times[I]) <= 1100,
        Name + ': wrong time at ' + IntToStr(I) + ': source ' + IntToStr(Source.Times[Expected]) + ', output ' + IntToStr(Output.Times[I]));
  end;
end;

procedure TestAudio(ADirectory: TMediaTestDirectory; const ASource: String; AMaximumLag: Integer);
var
  Settings: TMediaAudioConvertSettings;
  Converted: TMediaConversionResult;
  Source, Output: TDecoded;
  Filename: String;
  I, First, Lag: Integer;
  Matched: Boolean;
begin
  Filename:=ADirectory.FileName(ASource + '.wav');
  // PCM output makes the cut verifiable sample by sample.
  Settings:=TMediaAudioConvertSettings.OggOpus;
  Settings.Output:=TMediaWriterSettings.PCMWave(48000, 1);
  Settings.Start:=TMediaTime.FromSeconds(1.2345);
  Settings.Duration:=TMediaTime.FromSeconds(0.75);
  Converted:=TFFmpegMedia.ConvertAudio(Fixture(ASource), Filename, Settings);
  Check(Converted.AudioSamples = 36000, 'Audio-only sample count');
  Source:=Decode(Fixture(ASource));
  Output:=Decode(Filename);
  First:=59256 - Integer(Source.AudioStart * 48 DIV 1000);
  Check(Length(Output.Audio) = 36000, 'Audio-only output length');
  // After a seek, Matroska's millisecond times locate a sample only to +/-0.5 ms.
  // The content must still match exactly at one lag within that precision.
  Matched:=False;
  for Lag:=-AMaximumLag to AMaximumLag do
    if NOT Matched then
    begin
      Matched:=True;
      for I:=0 to 35999 do
        if Abs(Integer(Output.Audio[I]) - Integer(Source.Audio[First + Lag + I])) > 2 then
        begin
          Matched:=False;
          Break;
        end;
    end;
  Check(Matched, ASource + ': audio-only samples');
end;

procedure TestSourceDefaults(ADirectory: TMediaTestDirectory);
var
  Settings: TMediaAVConvertSettings;
  Output: TMediaWriterSettings;
  Video: TMediaVideoEncoding;
  Decoded: TDecoded;
begin
  // 16x12 coded, SAR 2:1 and rotated by 90 degrees displays as 12x32.
  TFFmpegMedia.ConvertFile(Fixture('rotated.mp4'), ADirectory.FileName('rotated.mkv'), TMediaAVConvertSettings.H264OpusMatroska);
  Decoded:=Decode(ADirectory.FileName('rotated.mkv'));
  Check((Decoded.Width = 12) AND (Decoded.Height = 32), 'Displayed source size');
  // One given dimension keeps the aspect ratio; the source rate drives CFR.
  Settings:=TMediaAVConvertSettings.H264AACMP4;
  Output:=Settings.Output;
  Video:=Output.Video;
  Video.Width:=32;
  Output.Video:=Video;
  Settings.Output:=Output;
  Settings.VideoTiming:=mvpConstantRate;
  Check(TFFmpegMedia.ConvertFile(Fixture('remux.mp4'), ADirectory.FileName('narrow.mp4'), Settings).VideoFrames = 100, 'Source frame rate');
  Decoded:=Decode(ADirectory.FileName('narrow.mp4'));
  Check((Decoded.Width = 32) AND (Decoded.Height = 24), 'Derived height');
end;

// Audio that starts before video defines the origin. Its codec delay is already
// part of the native start time and must not shift either stream.
procedure TestOpusOrigin(ADirectory: TMediaTestDirectory);
var
  Decoded: TDecoded;
begin
  TFFmpegMedia.ConvertFile(Fixture('remux-open.ts'), ADirectory.FileName('origin.mkv'), TMediaAVConvertSettings.H264OpusMatroska);
  Decoded:=Decode(ADirectory.FileName('origin.mkv'));
  Check(Decoded.AudioStart = 0, 'Opus audio starts at the origin: ' + IntToStr(Decoded.AudioStart));
  Check(Abs(Decoded.Times[0] - 21333) <= 1000, 'Later video keeps its offset: ' + IntToStr(Decoded.Times[0]));
  Check(TFFmpegMedia.ConvertFile(ADirectory.FileName('origin.mkv'), ADirectory.FileName('again.mkv'),
    TMediaAVConvertSettings.H264OpusMatroska).VideoFrames = 100, 'Converted output can be converted again');
end;

procedure ExpectError(ADirectory: TMediaTestDirectory; const ASource: String; AStart, ADuration: Double; ACategory: TMediaErrorCategory);
var
  Settings: TMediaAVConvertSettings;
  Failed: Boolean;
begin
  Failed:=False;
  Settings:=TMediaAVConvertSettings.H264OpusMatroska;
  Settings.Start:=TMediaTime.FromSeconds(AStart);
  Settings.Duration:=TMediaTime.FromSeconds(ADuration);
  try
    TFFmpegMedia.ConvertFile(Fixture(ASource), ADirectory.FileName('failure.mkv'), Settings);
  except
    on E: EFFmpegMediaError do
    begin
      Check(E.Category = ACategory, 'Range error category: ' + E.Message);
      Failed:=True;
    end;
  end;
  Check(Failed AND NOT FileExists(ADirectory.FileName('failure.mkv')), 'Invalid range must fail without output');
end;

procedure Run;
var
  Directory: TMediaTestDirectory;
begin
  Directory:=TMediaTestDirectory.Create;
  try
    // Frame 38 is displayed from 1.52 s, inside a GOP that starts at frame 25.
    TestRange(Directory, 'remux.mp4', '.mp4', 1.52, 1, 38, 25);
    TestRange(Directory, 'remux.mp4', '.mkv', 1.52, 1, 38, 25);
    TestRange(Directory, 'remux.mp4', '.mp4', 0.2, 0.4, 5, 10);
    // A start between two pictures shows the earlier one until the next is due.
    TestRange(Directory, 'remux.mp4', '.mp4', 2.02, 0.5, 50, 13);
    // The end of the source limits nothing here but exercises the final frame.
    TestRange(Directory, 'remux.mp4', '.mkv', 3.6, 0.4, 90, 10);
    TestRange(Directory, 'remux.mkv', '.mp4', 1.52, 1, 38, 25);
    // Transport streams do not mark audio priming: sound starts 21 ms before the
    // first picture, so frame 37 is still displayed at 1.52 s. GOPs are open.
    TestRange(Directory, 'remux-open.ts', '.mkv', 1.52, 1, 37, 26);
    TestAudio(Directory, 'remux.mp4', 0);
    TestAudio(Directory, 'remux.mkv', 25);
    TestAudio(Directory, 'remux-open.ts', 1);
    TestSourceDefaults(Directory);
    TestOpusOrigin(Directory);
    ExpectError(Directory, 'remux.mp4', 60, 1, mecPositionUnavailable);
    ExpectError(Directory, 'remux.mp4', 1, 0, mecInvalidSettings);
    ExpectError(Directory, 'unclocked.h264', 0, 1, mecUnsupported);
  finally
    Directory.Free;
  end;
  WriteLn('PASS: exact AV and audio conversion ranges, source-derived size and rate');
end;

begin
  try
    Run;
  except
    on E: Exception do
    begin
      WriteLn(E.ClassName, ': ', E.Message);
      Halt(1);
    end;
  end;
end.
