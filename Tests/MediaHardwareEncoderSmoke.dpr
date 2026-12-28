program MediaHardwareEncoderSmoke;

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
  TFFmpeg.Media.Convert,
  MediaTestSupport;

const
  NAMES: Array[TMediaEncoderBackend] of String = ('software', 'NVENC', 'Quick Sync', 'AMF', 'Media Foundation', 'hardware');

procedure Check(ACondition: Boolean; const AMessage: String);
begin
  if NOT ACondition then
    raise Exception.Create(AMessage);
end;

function Fixture(const AName: String): String;
begin
  Result:=IncludeTrailingPathDelimiter(ExtractFileDir(ParamStr(0))) + '..' + PathDelim + 'fixtures' + PathDelim + AName;
end;

function Convert(const AFilename: String; const AVideo: TMediaVideoEncoding): TMediaConversionResult;
var
  Settings: TMediaAVConvertSettings;
  Output: TMediaWriterSettings;
begin
  Settings:=TMediaAVConvertSettings.H264AACMP4;
  Output:=Settings.Output;
  Output.Video:=AVideo;
  Settings.Output:=Output;
  Result:=TMediaConvert.MediaFile(Fixture('film.mkv'), AFilename, Settings);
end;

function VideoInfo(const AFilename: String): TMediaStreamInfo;
var
  Info: TMediaInfo;
begin
  Info:=TMediaProbe.ProbeFile(AFilename, TMediaInputSettings.Default);
  Result:=Info.Streams[TMediaProbe.SelectStream(Info, mkVideo)];
end;

function FileBytes(const AFilename: String): Int64;
var
  Search: TSearchRec;
begin
  Result:=0;
  if FindFirst(AFilename, faAnyFile, Search) = 0 then
  begin
    Result:=Search.Size;
    FindClose(Search);
  end;
end;

// Mean brightness of the first picture; detects wrong colors or an empty output.
function Brightness(const AFilename: String): Double;
var
  Settings: TMediaReaderSettings;
  Reader: IMediaReader;
  Sample: IMediaSample;
  Bytes: TBytes;
  Sum: Int64;
  I: Integer;
begin
  Settings:=TMediaReaderSettings.Default;
  Settings.AudioStreamIndex:=-2;
  Reader:=TMediaReader.OpenFile(AFilename, Settings);
  Check(Reader.ReadSample(Sample) = mrsSample, 'Read encoded picture');
  Bytes:=(Sample AS IMediaVideoFrame).CopyBytes;
  Sum:=0;
  for I:=0 to Length(Bytes) DIV 4 - 1 do
    Inc(Sum, Bytes[I * 4] + 2 * Bytes[I * 4 + 1] + 4 * Bytes[I * 4 + 2]);
  Result:=Sum / (7 * (Length(Bytes) DIV 4));
end;

procedure TestBackend(ADirectory: TMediaTestDirectory; ACodec: TMediaVideoCodec; ABackend: TMediaEncoderBackend);
const
  LEVELS: Array[0..1] of TMediaVideoQuality = (mvqCompact, mvqVeryHigh);
var
  Video: TMediaVideoEncoding;
  Converted: TMediaConversionResult;
  Info: TMediaStreamInfo;
  Name: String;
  Sizes: Array[0..1] of Int64;
  I: Integer;
begin
  Video:=TMediaVideoEncoding.Create(ACodec, 0, 0, TMediaRate.Unknown, ABackend);
  Check(Video.Quality = mvqHigh, 'Hardware presets use a quality level');
  for I:=0 to 1 do
  begin
    Video.Quality:=LEVELS[I];
    Name:=ADirectory.FileName(Video.EncoderName + IntToStr(I) + '.mp4');
    Converted:=Convert(Name, Video);
    Check(Converted.VideoEncoderName = Video.EncoderName, 'The requested encoder is used');
    Sizes[I]:=FileBytes(Name);
    Info:=VideoInfo(Name);
    Check((Info.Width = 320) AND (Info.Height = 240), 'Hardware output keeps the size');
    Check(Info.Color.Matrix <> 'bt709', 'Small pictures are not tagged with HD colors: ' + Info.Color.Matrix);
    Check(Abs(Brightness(Name) - Brightness(Fixture('film.mkv'))) < 3, 'Hardware output keeps the colors');
  end;
  Check(Sizes[1] > Sizes[0], 'Higher levels spend more bits');
  Video.Quality:=mvqBitRate;
  Video.BitRate:=500000;
  Convert(ADirectory.FileName(Video.EncoderName + '-rate.mp4'), Video);
end;

// Size of a file with pictures that need every bit they get.
function NoiseBytes(const AFilename: String; ABitRate: Int64): Int64;
var
  Settings: TMediaWriterSettings;
  Video: TMediaVideoEncoding;
  Writer: IMediaWriter;
  Bytes: TBytes;
  I, J: Integer;
begin
  Settings:=TMediaWriterSettings.H264MP4(640, 480, TMediaRate.Create(25, 1));
  Video:=TMediaVideoEncoding.Create(mvcMPEG4, 0, 0, TMediaRate.Create(25, 1));
  Video.Width:=640;
  Video.Height:=480;
  Video.BitRate:=ABitRate;
  Settings.Video:=Video;
  Writer:=TMediaWriter.OpenFile(AFilename, Settings);
  RandSeed:=1;
  for I:=0 to 24 do
  begin
    Bytes:=nil;
    SetLength(Bytes, 640 * 480 * 4);
    for J:=0 to Length(Bytes) - 1 do
      Bytes[J]:=96 + Random(20);
    Writer.SubmitVideo(TMediaFrames.CopyVideo(Bytes, 640, 480, 640 * 4, mpfBGRA32, TMediaTime.Unknown));
  end;
  Writer.Finish;
  Result:=FileBytes(AFilename);
end;

procedure TestFallback(ADirectory: TMediaTestDirectory);
var
  Video: TMediaVideoEncoding;
  Backend: TMediaEncoderBackend;
  Derived, Least: Int64;
begin
  // No GPU encodes this, so it is certain to fall back.
  Check(TMediaCapabilities.HardwareBackend(mvcMPEG4) = mebAutomatic, 'MPEG-4 has no hardware encoder');
  Video:=TMediaVideoEncoding.Create(mvcMPEG4, 0, 0, TMediaRate.Unknown, mebHardware);
  Check((Video.EncoderName = 'mpeg4') AND (Video.BitRate = 0), 'Software fallback: ' + Video.EncoderName);
  Convert(ADirectory.FileName('fallback.mp4'), Video);
  // Without a size the bitrate follows the picture instead of the minimum.
  Derived:=NoiseBytes(ADirectory.FileName('derived.mp4'), 0);
  Least:=NoiseBytes(ADirectory.FileName('least.mp4'), 200000);
  Check((Derived > Least) AND (Derived = NoiseBytes(ADirectory.FileName('explicit.mp4'), 640 * 480 * 25 DIV 5)), 'Derived bitrate: ' + IntToStr(Derived) + ' bytes, least ' + IntToStr(Least));
  Backend:=TMediaCapabilities.HardwareBackend(mvcH264);
  Video:=TMediaVideoEncoding.Create(mvcH264, 0, 0, TMediaRate.Unknown, mebHardware);
  if Backend = mebAutomatic then
    Check(Video.EncoderName = 'libx264', 'H.264 falls back to software')
  else
    Check(Video.EncoderName = TMediaVideoEncoding.Create(mvcH264, 0, 0, TMediaRate.Unknown, Backend).EncoderName, 'H.264 uses the hardware');
end;

procedure Run;
var
  Directory: TMediaTestDirectory;
  Codec: TMediaVideoCodec;
  Backend: TMediaEncoderBackend;
  Tested: String;
begin
  Directory:=TMediaTestDirectory.Create;
  try
    TestFallback(Directory);
    Tested:='';
    for Codec:=mvcH264 to mvcHEVC do
      for Backend:=mebNVENC to mebAMF do
        if TMediaCapabilities.EncoderWorks(Codec, Backend) then
        begin
          TestBackend(Directory, Codec, Backend);
          Tested:=Tested + ' ' + NAMES[Backend] + '/' + TMediaVideoEncoding.Create(Codec, 0, 0, TMediaRate.Unknown, Backend).EncoderName;
        end;
    if Tested = '' then
      Tested:=' none on this computer';
    WriteLn('PASS: hardware fallback; encoders tested:', Tested);
  finally
    Directory.Free;
  end;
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
