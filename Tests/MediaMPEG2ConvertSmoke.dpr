program MediaMPEG2ConvertSmoke;

{$APPTYPE CONSOLE}

uses
{$IFDEF FPC}
  {$IFDEF UNIX}
  cthreads,
  {$ENDIF}
  Classes,
  SysUtils,
{$ELSE}
  System.Classes,
  System.SysUtils,
{$ENDIF}
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Capabilities,
  TFFmpeg.Media.Convert,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Join,
  TFFmpeg.Media.Packets,
  TFFmpeg.Media.Reader,
  TFFmpeg.Media.Writer,
  MediaTestSupport;

var
  Directory: TMediaTestDirectory;

procedure Check(ACondition: Boolean; const AMessage: String);
begin
  if NOT ACondition then
    raise Exception.Create(AMessage);
end;

function Fixture(const AName: String): String;
begin
  Result:=ExpandFileName(ExtractFilePath(ParamStr(0)) + '..' + PathDelim + 'fixtures' + PathDelim + AName);
end;

function Settings(const AMuxer: String; ACodec: TMediaVideoCodec; const ARate: TMediaRate; ABFrames: Integer): TMediaAVConvertSettings;
var
  Output: TMediaWriterSettings;
  Video: TMediaVideoEncoding;
begin
  Result:=TMediaAVConvertSettings.H264AACMP4;
  Output:=Result.Output;
  Output.MuxerName:=AMuxer;
  Video:=TMediaVideoEncoding.Create(ACodec, 0, 0, ARate);
  Video.BFrames:=ABFrames;
  Output.Video:=Video;
  Output.Audio:=TMediaAudioEncoding.Create(macMP2);
  Result.Output:=Output;
end;

// Pictures that are stored behind a later one.
function Reordered(const AFilename: String): Integer;
var
  Reader: IMediaPacketReader;
  Packet: IMediaPacket;
  Latest: Int64;
begin
  Result:=0;
  Latest:=Low(Int64);
  Reader:=TMediaPacketReader.OpenFile(AFilename);
  while Reader.ReadPacket(Packet) = mrsSample do
  begin
    if Packet.DecodeTicks.Known AND Packet.PresentationTicks.Known then
      Check(Packet.DecodeTicks.Value <= Packet.PresentationTicks.Value, AFilename + ': decoded after its presentation');
    if (Packet.Format.Kind = mkVideo) AND Packet.PresentationTicks.Known then
      if Packet.PresentationTicks.Value < Latest then
        Inc(Result)
      else
        Latest:=Packet.PresentationTicks.Value;
  end;
end;

// A negative decode time wraps around in a transport stream. The library replaces such
// times on reading, so this looks at the file itself.
procedure CheckDecodeTimes(const AFilename: String);
var
  Stream: TFileStream;
  Bytes: TBytes;
  I, Found: Integer;
begin
  Stream:=TFileStream.Create(AFilename, fmOpenRead OR fmShareDenyNone);
  try
    SetLength(Bytes, Stream.Size);
    Stream.ReadBuffer(Bytes[0], Length(Bytes));
  finally
    Stream.Free;
  end;
  Found:=0;
  for I:=0 to Length(Bytes) - 20 do
    // A video packet that has both times; the top bit of the second is bit 32.
    if (Bytes[I] = 0) AND (Bytes[I + 1] = 0) AND (Bytes[I + 2] = 1) AND (Bytes[I + 3] = $E0) AND ((Bytes[I + 7] AND $C0) = $C0) then
    begin
      Inc(Found);
      Check((Bytes[I + 14] AND $08) = 0, AFilename + ': negative decode time');
    end;
  Check(Found > 0, AFilename + ': no decode times');
end;

// Pictures lie on the grid of the rate without gaps; sound begins with them.
function CheckGrid(const AFilename: String; const ARate: TMediaRate): Integer;
var
  Reader: IMediaReader;
  Sample: IMediaSample;
  First, Sound, Expected: Int64;
  Info: TMediaInfo;
begin
  Result:=0;
  First:=0;
  Sound:=-1;
  Reader:=TMediaReader.OpenFile(AFilename, TMediaReaderSettings.Default);
  Info:=Reader.Info;
  Check(Info.Streams[TMediaProbe.SelectStream(Info, mkVideo)].FrameRate.Known AND
    (Abs(Info.Streams[TMediaProbe.SelectStream(Info, mkVideo)].FrameRate.Value - ARate.Value) < 0.05), AFilename + ': wrong frame rate');
  while Reader.ReadSample(Sample) = mrsSample do
    if Sample.Kind = mkAudio then
    begin
      if Sound < 0 then
        Sound:=Sample.Timestamp.Microseconds;
    end else
    begin
      if Result = 0 then
        First:=Sample.Timestamp.Microseconds;
      Expected:=TMediaTime.FromTicks(Result, TMediaRate.Create(ARate.Denominator, ARate.Numerator)).Microseconds;
      // Matroska stores milliseconds, MPEG-TS 90 kHz.
      Check(Abs(Sample.Timestamp.Microseconds - First - Expected) <= 1100, AFilename + ': picture ' + IntToStr(Result) + ' is not on the grid');
      Inc(Result);
    end;
  if (ExtractFileExt(AFilename) = '.ts') OR (Pos('mpegts', AFilename) > 0) then
    CheckDecodeTimes(AFilename);
  Check((Sound >= 0) AND (Abs(Sound - First) < 45000), AFilename + ': sound and picture begin apart, ' + IntToStr(Sound - First));
end;

procedure TestContainers;
const
  MUXERS: Array[0..3] of String = ('mpegts', 'mpeg', 'matroska', 'vob');
var
  Converted: TMediaConversionResult;
  Filename: String;
  Count, I: Integer;
begin
  for I:=0 to High(MUXERS) do
  begin
    Filename:=Directory.FileName('plain-' + MUXERS[I]);
    Converted:=TMediaConvert.MediaFile(Fixture('remux.mp4'), Filename, Settings(MUXERS[I], mvcMPEG2, TMediaRate.Unknown, 2));
    Check(Converted.VideoFrames = 100, MUXERS[I] + ': wrong number of pictures');
    Count:=CheckGrid(Filename, TMediaRate.Create(25, 1));
    WriteLn(MUXERS[I], ': ', Count, ' pictures, ', Reordered(Filename), ' reordered');
    Check(Count = 100, MUXERS[I] + ': pictures were lost');
    // Program streams leave most packets without a time to compare.
    Check(Reordered(Filename) >= 1 + 49 * (1 - I MOD 2), MUXERS[I] + ': no B-frames');
  end;
  Filename:=Directory.FileName('without.ts');
  TMediaConvert.MediaFile(Fixture('remux.mp4'), Filename, Settings('mpegts', mvcMPEG2, TMediaRate.Unknown, MEDIA_NO_BFRAMES));
  CheckGrid(Filename, TMediaRate.Create(25, 1));
  Check(Reordered(Filename) = 0, 'B-frames were switched off');
end;

procedure TestRates;
var
  Filename: String;
  Rate: TMediaRate;
  Info: TMediaInfo;
  Converted: TMediaConversionResult;
begin
  // A source with changing distances gets a standard rate.
  Filename:=Directory.FileName('changing.mkv');
  TMediaConvert.MediaFile(Fixture('vfr.mp4'), Filename, Settings('matroska', mvcMPEG2, TMediaRate.Unknown, 2));
  Info:=TMediaProbe.ProbeFile(Filename, TMediaInputSettings.Default);
  Rate:=Info.Streams[TMediaProbe.SelectStream(Info, mkVideo)].FrameRate;
  WriteLn('Changing distances become ', Rate.Value:0:3);
  Check(Rate.Known AND (Rate.Value > 23.9) AND (Rate.Value < 60.1), 'No standard rate');

  Rate:=TMediaRate.Create(30000, 1001);
  Filename:=Directory.FileName('ntsc.ts');
  TMediaConvert.MediaFile(Fixture('remux.mp4'), Filename, Settings('mpegts', mvcMPEG2, Rate, 2));
  Check(Abs(CheckGrid(Filename, Rate) - 120) <= 1, 'Wrong number of pictures at 29.97');

  // Its microseconds are as coarse as those of a file.
  Filename:=Directory.FileName('again.mpg');
  TMediaConvert.MediaFile(Directory.FileName('ntsc.ts'), Filename, Settings('mpeg', mvcMPEG2, TMediaRate.Unknown, 2));
  Check(Abs(CheckGrid(Filename, Rate) - 120) <= 1, 'The source rate was not kept');

  // Matroska rounds to milliseconds, which must not double and lose pictures.
  Filename:=Directory.FileName('ntsc.mkv');
  TMediaConvert.MediaFile(Fixture('remux.mp4'), Filename, Settings('matroska', mvcMPEG2, Rate, 2));
  Converted:=TMediaConvert.MediaFile(Filename, Directory.FileName('rounded.ts'), Settings('mpegts', mvcMPEG2, TMediaRate.Unknown, 2));
  CheckGrid(Directory.FileName('rounded.ts'), Rate);
  Check((Converted.DuplicatedFrames = 0) AND (Converted.DroppedFrames = 0), 'Rounded times doubled ' + IntToStr(Converted.DuplicatedFrames) +
    ' and lost ' + IntToStr(Converted.DroppedFrames));

  try
    TMediaConvert.MediaFile(Fixture('remux.mp4'), Directory.FileName('odd.ts'), Settings('mpegts', mvcMPEG2, TMediaRate.Create(47, 3), 0));
    raise Exception.Create('MPEG-2 cannot have this rate');
  except
    on E: EFFmpegMediaError do
      Check(E.Category = mecUnsupported, E.Message);
  end;
end;

// Program streams do not store the time of every picture.
procedure TestProgramSource;
var
  Convert: TMediaAVConvertSettings;
  Source, Filename: String;
  Deinterlace: TMediaDeinterlace;
begin
  Source:=Directory.FileName('plain-mpeg');
  for Deinterlace:=mdiOff to mdiFrames do
  begin
    Filename:=Directory.FileName('from-mpg-' + IntToStr(Ord(Deinterlace)) + '.ts');
    Convert:=Settings('mpegts', mvcMPEG2, TMediaRate.Unknown, 2);
    Convert.Deinterlace:=Deinterlace;
    TMediaConvert.MediaFile(Source, Filename, Convert);
    Check(CheckGrid(Filename, TMediaRate.Create(25, 1)) = 100, 'Converting a program stream lost pictures');
    Check(Reordered(Filename) >= 50, 'Converting a program stream lost B-frames');
  end;
  Convert:=Settings('mpegts', mvcMPEG2, TMediaRate.Unknown, 2);
  Convert.Start:=TMediaTime.FromSeconds(2);
  Convert.Duration:=TMediaTime.FromSeconds(1);
  Filename:=Directory.FileName('part.ts');
  TMediaConvert.MediaFile(Source, Filename, Convert);
  Check(CheckGrid(Filename, TMediaRate.Create(25, 1)) = 25, 'Wrong part of a program stream');
  Check(Reordered(Filename) > 10, 'The part has no B-frames');
end;

procedure TestJoin;
var
  Join: TMediaJoinSettings;
  Convert: TMediaAVConvertSettings;
  Filename: String;
begin
  Join:=TMediaJoinSettings.Default;
  Join.Mode:=mjmConvert;
  Convert:=Settings('mpegts', mvcMPEG2, TMediaRate.Unknown, 2);
  Join.Convert:=Convert;
  Filename:=Directory.FileName('joined.ts');
  TMediaJoin.Files([Fixture('remux.mp4'), Fixture('remux.mp4')], Filename, Join);
  Check(CheckGrid(Filename, TMediaRate.Create(25, 1)) = 200, 'Joining lost pictures');
  Check(Reordered(Filename) >= 100, 'Joining lost B-frames');
end;

procedure TestOthers;
const
  NAMES: Array[0..1] of String = ('mp4', 'mpegts');
var
  Convert: TMediaAVConvertSettings;
  Filename: String;
  I: Integer;
begin
  if NOT TMediaCapabilities.HasEncoder('libx264') then
    Exit;
  // Constant rate allows B-frames, preserved times do not.
  for I:=0 to High(NAMES) do
  begin
    Convert:=Settings(NAMES[I], mvcH264, TMediaRate.Unknown, 0);
    Convert.VideoTiming:=mvpConstantRate;
    Filename:=Directory.FileName('constant.' + NAMES[I]);
    TMediaConvert.MediaFile(Fixture('remux.mp4'), Filename, Convert);
    Check(CheckGrid(Filename, TMediaRate.Create(25, 1)) = 100, 'Constant H.264 lost pictures');
    WriteLn('H.264 in ', NAMES[I], ': ', Reordered(Filename), ' reordered');
    Check(Reordered(Filename) > 10, 'Constant H.264 has no B-frames');
  end;
  Convert.VideoTiming:=mvpPreserveTiming;
  Filename:=Directory.FileName('preserved.ts');
  TMediaConvert.MediaFile(Fixture('remux.mp4'), Filename, Convert);
  Check(Reordered(Filename) = 0, 'Preserved times must have no B-frames');
end;

begin
  try
    Directory:=TMediaTestDirectory.Create;
    try
      TestContainers;
      TestRates;
      TestProgramSource;
      TestJoin;
      TestOthers;
    finally
      Directory.Free;
    end;
    WriteLn('PASS: MPEG-2 conversion, standard rates, B-frames at a constant rate and joining');
  except
    on E: Exception do
    begin
      WriteLn(E.ClassName, ': ', E.Message);
      Halt(1);
    end;
  end;
end.
