program MediaPixelFormatSmoke;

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

procedure Check(ACondition: Boolean; const AMessage: String);
begin
  if NOT ACondition then
    raise Exception.Create(AMessage);
end;

function Fixture(const AName: String): String;
begin
  Result:=ExpandFileName(ExtractFilePath(ParamStr(0)) + '..' + PathDelim + 'fixtures' + PathDelim + AName);
end;

function OpenPictures(const AFilename: String; AFormat: TMediaPixelFormat): IMediaReader;
var
  Settings: TMediaReaderSettings;
begin
  Settings:=TMediaReaderSettings.Default;
  Settings.PixelFormat:=AFormat;
  Settings.AudioStreamIndex:=-2;
  Result:=TMediaReader.OpenFile(AFilename, Settings);
end;

function FirstPicture(const AReader: IMediaReader): IMediaVideoFrame;
var
  Sample: IMediaSample;
begin
  Check(AReader.ReadSample(Sample) = mrsSample, 'A picture is expected');
  Result:=Sample AS IMediaVideoFrame;
end;

function VideoStream(const AReader: IMediaReader): TMediaStreamInfo;
var
  Streams: TMediaStreams;
  I: Integer;
begin
  Result:=Default(TMediaStreamInfo);
  Streams:=AReader.Info.Streams;
  for I:=0 to Length(Streams) - 1 do
    if Streams[I].Kind = mkVideo then
      Exit(Streams[I]);
end;

function SameBytes(const AFirst, ASecond: TBytes): Boolean;
begin
  Result:=(Length(AFirst) = Length(ASecond)) AND (Length(AFirst) > 0) AND CompareMem(@AFirst[0], @ASecond[0], Length(AFirst));
end;

// Lossless, so every remaining difference comes from this library.
function LosslessSettings(AFormat: TMediaPixelFormat): TMediaAVConvertSettings;
var
  Output: TMediaWriterSettings;
  Video: TMediaVideoEncoding;
  Audio: TMediaAudioEncoding;
begin
  Result:=TMediaAVConvertSettings.H264AACMP4;
  Output:=Result.Output;
  Output.MuxerName:='matroska';
  Output.Options:=nil;
  Video:=TMediaVideoEncoding.Create(mvcMPEG4, 0, 0, TMediaRate.Unknown);
  Video.EncoderName:='ffv1';
  Video.PixelFormat:=AFormat;
  Output.Video:=Video;
  Audio:=Output.Audio;
  Audio.Enabled:=False;
  Output.Audio:=Audio;
  Result.Output:=Output;
end;

procedure SetSize(var ASettings: TMediaAVConvertSettings; AWidth, AHeight: Integer);
var
  Output: TMediaWriterSettings;
  Video: TMediaVideoEncoding;
begin
  Output:=ASettings.Output;
  Video:=Output.Video;
  Video.Width:=AWidth;
  Video.Height:=AHeight;
  Output.Video:=Video;
  ASettings.Output:=Output;
end;

procedure CompareExact(const AFirst, ASecond: String; AExpected: Integer);
var
  First, Second: IMediaReader;
  One, Two: IMediaSample;
  Count: Integer;
begin
  First:=OpenPictures(AFirst, mpfNative);
  Second:=OpenPictures(ASecond, mpfNative);
  Count:=0;
  while First.ReadSample(One) = mrsSample do
  begin
    Check(Second.ReadSample(Two) = mrsSample, 'Missing converted picture');
    Check(SameBytes(One.CopyBytes, Two.CopyBytes), 'Picture ' + IntToStr(Count) + ' changed');
    Inc(Count);
  end;
  Check((Count = AExpected) AND (Second.ReadSample(Two) = mrsEndOfInput), 'Unchanged pictures: ' + IntToStr(Count));
end;

function Difference(const AFirst, ASecond: IMediaVideoFrame): Double;
var
  First, Second: TBytes;
  I: Integer;
  Sum: Int64;
begin
  Check((AFirst.Width = ASecond.Width) AND (AFirst.Height = ASecond.Height) AND (AFirst.PixelFormat = mpfBGRA32) AND
    (ASecond.PixelFormat = mpfBGRA32), 'Comparable pictures');
  First:=AFirst.CopyBytes;
  Second:=ASecond.CopyBytes;
  Sum:=0;
  for I:=0 to Length(First) - 1 do
    Inc(Sum, Abs(Integer(First[I]) - Second[I]));
  Result:=Sum / Length(First);
end;

// Converts and compares with the same picture rendered through RGB.
procedure CompareRendered(ADirectory: TMediaTestDirectory; const AName, ASource: String; const ASettings: TMediaAVConvertSettings;
  ALimit: Double);
var
  Source, Output: IMediaReader;
  Expected: IMediaVideoFrame;
  Image: TMediaImageSettings;
  Result: Double;
begin
  TMediaConvert.MediaFile(ASource, ADirectory.FileName(AName + '.mkv'), ASettings);
  Source:=OpenPictures(ASource, mpfBGRA32);
  Output:=OpenPictures(ADirectory.FileName(AName + '.mkv'), mpfBGRA32);
  Expected:=FirstPicture(Source);
  Image:=ASettings.Image;
  Image.Width:=VideoStream(Output).Width;
  Image.Height:=VideoStream(Output).Height;
  Expected:=TMediaImages.Render(Expected, VideoStream(Source), Image);
  Result:=Difference(Expected, FirstPicture(Output));
  Check(Result < ALimit, AName + ' differs from RGB rendering by ' + FloatToStr(Result));
end;

// Smooth colors in 4:2:2 with 10 bits, using values that 8 bits cannot hold.
function DeepPicture(AWidth, AHeight, AIndex: Integer; const AColor: TMediaColorInfo): IMediaVideoFrame;
var
  Bytes: TBytes;
  X, Y, Plane, Width, Offset, Value: Integer;
begin
  SetLength(Bytes, AWidth * AHeight * 4);
  Offset:=0;
  for Plane:=0 to 2 do
  begin
    Width:=AWidth;
    if Plane > 0 then
      Width:=AWidth DIV 2;
    for Y:=0 to AHeight - 1 do
      for X:=0 to Width - 1 do
      begin
        case Plane of
          0: Value:=65 + (X * 3 + Y * 5 + AIndex * 7) MOD 870;
          1: Value:=401 + X * 2 + Y;
          else Value:=623 - X - Y * 2;
        end;
        Bytes[Offset]:=Value AND $FF;
        Bytes[Offset + 1]:=Value SHR 8;
        Inc(Offset, 2);
      end;
  end;
  Result:=TMediaFrames.CopyVideo(Bytes, AWidth, AHeight, AWidth * 2, mpfYUV422P10, AColor, TMediaTime.FromMicroseconds(Int64(AIndex) * 40000));
end;

procedure WriteDeep(const AFilename: String; const AColor: TMediaColorInfo);
var
  Settings: TMediaWriterSettings;
  Video: TMediaVideoEncoding;
  Convert: TMediaAVConvertSettings;
  Writer: IMediaWriter;
  I: Integer;
begin
  Convert:=LosslessSettings(mpfYUV422P10);
  Settings:=Convert.Output;
  Settings.Timing:=mwtGenerate;
  Video:=Settings.Video;
  Video.Width:=96;
  Video.Height:=64;
  Video.FrameRate:=TMediaRate.Create(25, 1);
  Video.Color:=AColor;
  Settings.Video:=Video;
  Writer:=TMediaWriter.OpenFile(AFilename, Settings);
  for I:=0 to 4 do
    Writer.SubmitVideo(DeepPicture(96, 64, I, AColor));
  Writer.Finish;
end;

procedure TestReader;
const
  FORMATS: Array[0..5] of TMediaPixelFormat = (mpfNative, mpfYUV420P, mpfYUV444P, mpfYUV422P10, mpfNV12, mpfP010);
  SIZES: Array[0..5] of Integer = (384, 384, 768, 1024, 384, 768);
  STRIDES: Array[0..5] of Integer = (16, 16, 16, 32, 16, 32);
var
  Reader: IMediaReader;
  Frame, Copied, Expected: IMediaVideoFrame;
  I: Integer;
begin
  Expected:=TMediaImages.Render(FirstPicture(OpenPictures(Fixture('full709.mkv'), mpfBGRA32)), Default(TMediaStreamInfo), TMediaImageSettings.Default);
  for I:=0 to High(FORMATS) do
  begin
    Reader:=OpenPictures(Fixture('full709.mkv'), FORMATS[I]);
    Frame:=FirstPicture(Reader);
    Check((Length(Frame.CopyBytes) = SIZES[I]) AND (Frame.Stride = STRIDES[I]), 'Plane layout ' + IntToStr(I));
    if I = 0 then
      Check(Frame.PixelFormat = mpfYUV420P, 'The native format is named')
    else
      Check(Frame.PixelFormat = FORMATS[I], 'Requested format ' + IntToStr(I));
    Check(VideoStream(Reader).Color.Matrix = 'bt709', 'Source color');
    Check(Difference(Expected, TMediaImages.Render(Frame, VideoStream(Reader), TMediaImageSettings.Default)) < 2, 'Colors of format ' + IntToStr(I));
    Copied:=TMediaFrames.CopyVideo(Frame.CopyBytes, 16, 16, Frame.Stride, Frame.PixelFormat, VideoStream(Reader).Color, Frame.Timestamp);
    Check(SameBytes(Copied.CopyBytes, Frame.CopyBytes) AND
      (Difference(Expected, TMediaImages.Render(Copied, VideoStream(Reader), TMediaImageSettings.Default)) < 2), 'Own copy of format ' + IntToStr(I));
  end;
end;

procedure TestExact(ADirectory: TMediaTestDirectory);
var
  Info: TMediaStreamInfo;
  Settings: TMediaAVConvertSettings;
  Failed: Boolean;
begin
  TMediaConvert.MediaFile(Fixture('remux.mp4'), ADirectory.FileName('exact.mkv'), LosslessSettings(mpfUnknown));
  CompareExact(Fixture('remux.mp4'), ADirectory.FileName('exact.mkv'), 100);
  // The clock changes, the pictures do not.
  Settings:=LosslessSettings(mpfUnknown);
  Settings.Speed:=2;
  TMediaConvert.MediaFile(Fixture('remux.mp4'), ADirectory.FileName('fast.mkv'), Settings);
  CompareExact(Fixture('remux.mp4'), ADirectory.FileName('fast.mkv'), 100);
  TMediaConvert.MediaFile(Fixture('sdr709.mkv'), ADirectory.FileName('709.mkv'), LosslessSettings(mpfUnknown));
  Info:=VideoStream(OpenPictures(ADirectory.FileName('709.mkv'), mpfNative));
  Check((Info.Color.Matrix = 'bt709') AND (Info.Color.RangeName = 'tv') AND (Info.Color.Primaries = 'bt709'), 'Color labels are kept');

  WriteDeep(ADirectory.FileName('deep.mkv'), TMediaColorInfo.Rec709);
  Check(SameBytes(FirstPicture(OpenPictures(ADirectory.FileName('deep.mkv'), mpfNative)).CopyBytes,
    DeepPicture(96, 64, 0, TMediaColorInfo.Rec709).CopyBytes), 'Own 10 bit pictures are stored exactly');
  TMediaConvert.MediaFile(ADirectory.FileName('deep.mkv'), ADirectory.FileName('native.mkv'), LosslessSettings(mpfNative));
  CompareExact(ADirectory.FileName('deep.mkv'), ADirectory.FileName('native.mkv'), 5);
  TMediaConvert.MediaFile(ADirectory.FileName('deep.mkv'), ADirectory.FileName('shallow.mkv'), LosslessSettings(mpfUnknown));
  Check(FirstPicture(OpenPictures(ADirectory.FileName('shallow.mkv'), mpfNative)).PixelFormat = mpfYUV420P, 'The default stays 8 bit 4:2:0');

  WriteDeep(ADirectory.FileName('hdr.mkv'), TMediaColorInfo.Rec2020PQ);
  Failed:=False;
  try
    TMediaConvert.MediaFile(ADirectory.FileName('hdr.mkv'), ADirectory.FileName('sdr.mkv'), LosslessSettings(mpfUnknown));
  except
    on E: EFFmpegMediaError do
      Failed:=E.Category = mecUnsupported;
  end;
  Check(Failed AND NOT FileExists(ADirectory.FileName('sdr.mkv')), 'HDR is not squeezed into 8 bits');
  TMediaConvert.MediaFile(ADirectory.FileName('hdr.mkv'), ADirectory.FileName('kept.mkv'), LosslessSettings(mpfNative));
  CompareExact(ADirectory.FileName('hdr.mkv'), ADirectory.FileName('kept.mkv'), 5);
  Info:=VideoStream(OpenPictures(ADirectory.FileName('kept.mkv'), mpfNative));
  Check((Info.Color.Transfer = 'smpte2084') AND (Info.Color.Matrix = 'bt2020nc') AND (Info.Color.Primaries = 'bt2020'), 'HDR labels are kept');
end;

procedure TestRendering(ADirectory: TMediaTestDirectory);
const
  FITS: Array[0..2] of TMediaFit = (mfFit, mfFill, mfStretch);
  WIDTHS: Array[0..3] of Integer = (128, 64, 46, 102);
  HEIGHTS: Array[0..3] of Integer = (96, 130, 90, 38);
var
  Settings: TMediaAVConvertSettings;
  Image: TMediaImageSettings;
  Output: TMediaWriterSettings;
  Video: TMediaVideoEncoding;
  Format: TMediaPixelFormat;
  Deep: String;
  I, J: Integer;
begin
  CompareRendered(ADirectory, 'full', Fixture('full709.mkv'), LosslessSettings(mpfUnknown), 2);
  CompareRendered(ADirectory, 'rotated', Fixture('rotated.mp4'), LosslessSettings(mpfUnknown), 3);
  CompareRendered(ADirectory, 'rotated422', Fixture('rotated.mp4'), LosslessSettings(mpfYUV422P10), 3);
  Deep:=ADirectory.FileName('deep.mkv');
  for I:=0 to High(FITS) do
    for J:=0 to High(WIDTHS) do
    begin
      Format:=mpfYUV420P;
      if Odd(J) then
        Format:=mpfYUV422P10;
      Settings:=LosslessSettings(Format);
      SetSize(Settings, WIDTHS[J], HEIGHTS[J]);
      Image:=Settings.Image;
      Image.Fit:=FITS[I];
      Image.BackgroundRGB:=$30A060;
      Settings.Image:=Image;
      CompareRendered(ADirectory, 'fit' + IntToStr(I) + IntToStr(J), Deep, Settings, 5);
      SetSize(Settings, HEIGHTS[J], WIDTHS[J]);
      CompareRendered(ADirectory, 'turned' + IntToStr(I) + IntToStr(J), Fixture('rotated.mp4'), Settings, 6);
    end;
  // Another matrix and full range on request.
  Settings:=LosslessSettings(mpfYUV444P);
  Output:=Settings.Output;
  Video:=Output.Video;
  Video.Color:=TMediaColorInfo.Create('smpte170m', 'smpte170m', 'smpte170m', 'pc');
  Output.Video:=Video;
  Settings.Output:=Output;
  CompareRendered(ADirectory, 'matrix', Deep, Settings, 3);
  Check(VideoStream(OpenPictures(ADirectory.FileName('matrix.mkv'), mpfNative)).Color.RangeName = 'pc', 'Requested range');
end;

function Pixel(const AFrame: IMediaVideoFrame; AX, AY, AChannel: Integer): Integer;
begin
  Result:=AFrame.CopyBytes[AY * AFrame.Stride + AX * 4 + AChannel];
end;

function Solid(ARGB: Cardinal; AWidth, AHeight: Integer): IMediaVideoFrame;
var
  Bytes: TBytes;
  I: Integer;
begin
  SetLength(Bytes, AWidth * AHeight * 4);
  for I:=0 to AWidth * AHeight - 1 do
  begin
    Bytes[I * 4]:=ARGB AND $FF;
    Bytes[I * 4 + 1]:=(ARGB SHR 8) AND $FF;
    Bytes[I * 4 + 2]:=(ARGB SHR 16) AND $FF;
    Bytes[I * 4 + 3]:=255;
  end;
  Result:=TMediaFrames.CopyVideo(Bytes, AWidth, AHeight, AWidth * 4, mpfBGRA32, TMediaTime.FromMicroseconds(0));
end;

procedure TestFilters(ADirectory: TMediaTestDirectory);
var
  Settings: TMediaAVConvertSettings;
  Frame, Source: IMediaVideoFrame;
  Reader: IMediaReader;
  X, Y, Channel: Integer;
begin
  if NOT TMediaCapabilities.HasFilter('crop') OR NOT TMediaCapabilities.HasFilter('overlay') then
    Exit;
  Settings:=LosslessSettings(mpfNative);
  Settings.VideoFilters:=[TMediaVideoFilter.Overlay(Solid($FF2010, 16, 16), TMediaOverlaySettings.Create(manTopLeft, 8))];
  TMediaConvert.MediaFile(ADirectory.FileName('deep.mkv'), ADirectory.FileName('logo.mkv'), Settings);
  Frame:=FirstPicture(OpenPictures(ADirectory.FileName('logo.mkv'), mpfNative));
  Check(Frame.PixelFormat IN [mpfYUV422P10, mpfYUV444P10], 'Overlays keep 10 bits');
  Frame:=FirstPicture(OpenPictures(ADirectory.FileName('logo.mkv'), mpfBGRA32));
  Check((Abs(Pixel(Frame, 16, 16, 2) - 255) < 5) AND (Abs(Pixel(Frame, 16, 16, 1) - $20) < 5) AND (Abs(Pixel(Frame, 16, 16, 0) - $10) < 5),
    'Logo color on BT.709 video: ' + IntToStr(Pixel(Frame, 16, 16, 2)) + ' ' + IntToStr(Pixel(Frame, 16, 16, 1)) + ' ' + IntToStr(Pixel(Frame, 16, 16, 0)));
  Settings.VideoFilters:=[TMediaVideoFilter.Crop(3, 5, 40, 30)];
  TMediaConvert.MediaFile(ADirectory.FileName('deep.mkv'), ADirectory.FileName('crop.mkv'), Settings);
  Reader:=OpenPictures(ADirectory.FileName('crop.mkv'), mpfBGRA32);
  Frame:=FirstPicture(Reader);
  Source:=FirstPicture(OpenPictures(ADirectory.FileName('deep.mkv'), mpfBGRA32));
  Check((Frame.Width = 40) AND (Frame.Height = 30), 'Cropped size');
  for Y:=0 to 29 do
    for X:=0 to 39 do
      for Channel:=0 to 2 do
        Check(Abs(Pixel(Frame, X, Y, Channel) - Pixel(Source, X + 3, Y + 5, Channel)) < 8, 'Odd crop position');
end;

procedure TestImages(ADirectory: TMediaTestDirectory);
var
  Settings: TMediaImageWriteSettings;
  Native, Loaded, Expected: IMediaVideoFrame;
begin
  if NOT TMediaCapabilities.HasEncoder('mjpeg') then
    Exit;
  Native:=FirstPicture(OpenPictures(ADirectory.FileName('deep.mkv'), mpfNative));
  Expected:=FirstPicture(OpenPictures(ADirectory.FileName('deep.mkv'), mpfBGRA32));
  Settings:=TMediaImageWriteSettings.Default(mifJPEG);
  Settings.Quality:=100;
  TMediaImages.SaveFile(Native, ADirectory.FileName('native.jpg'), Settings);
  Loaded:=TMediaImages.LoadFile(ADirectory.FileName('native.jpg'));
  Check(Difference(Expected, Loaded) < 3, 'JPEG colors of a native picture: ' + FloatToStr(Difference(Expected, Loaded)));
end;

procedure TestErrors;
var
  Settings: TMediaAVConvertSettings;
  Writer: TMediaWriterSettings;
  Video: TMediaVideoEncoding;
  Stage, Failures: Integer;
begin
  Failures:=0;
  for Stage:=0 to 4 do
    try
      Settings:=LosslessSettings(mpfUnknown);
      Writer:=Settings.Output;
      Video:=Writer.Video;
      case Stage of
        0: Video.PixelFormat:=mpfBGRA32;
        1: Video.Color:=TMediaColorInfo.Create('nonsense', '', '');
        2: Video.Color:=TMediaColorInfo.Create('gbr', '', '');
        3: TMediaFrames.CopyVideo(TBytes.Create(1, 2, 3), 16, 16, 16, mpfYUV420P, TMediaTime.FromMicroseconds(0));
        4: TMediaFrames.CopyVideo(TBytes.Create(1, 2, 3), 1, 1, 3, mpfRGB24, TMediaColorInfo.Rec709, TMediaTime.FromMicroseconds(0));
      end;
      Video.Width:=16;
      Video.Height:=16;
      Video.FrameRate:=TMediaRate.Create(25, 1);
      Writer.Video:=Video;
      Writer.Validate;
    except
      on E: EFFmpegMediaError do
      begin
        Check(E.Category = mecInvalidSettings, 'Error category: ' + E.Message);
        Inc(Failures);
      end;
    end;
  Check(Failures = 5, 'Invalid pixel settings are rejected: ' + IntToStr(Failures));
end;

var
  Directory: TMediaTestDirectory;
begin
  try
    Directory:=TMediaTestDirectory.Create;
    try
      TestReader;
      TestExact(Directory);
      TestRendering(Directory);
      TestFilters(Directory);
      TestImages(Directory);
      TestErrors;
    finally
      Directory.Free;
    end;
    WriteLn('PASS: native and 10 bit pictures, exact conversion, color, HDR labels, rotation, borders and filters');
  except
    on E: Exception do
    begin
      WriteLn(E.ClassName, ': ', E.Message);
      Halt(1);
    end;
  end;
end.
