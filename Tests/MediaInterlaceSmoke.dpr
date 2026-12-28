program MediaInterlaceSmoke;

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
  TFFmpeg.Media.Convert,
  TFFmpeg.Media.Filters,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Images,
  TFFmpeg.Media.Join,
  TFFmpeg.Media.Live,
  TFFmpeg.Media.Network,
  TFFmpeg.Media.Playlist,
  TFFmpeg.Media.Reader,
  TFFmpeg.Media.Writer,
  MediaTestSupport;

const
  PICTURES = 96;

var
  Directory: TMediaTestDirectory;

procedure Check(ACondition: Boolean; const AMessage: String);
begin
  if NOT ACondition then
    raise Exception.Create(AMessage);
end;

// Every picture has one brightness, so each line tells which picture it is from.
function Level(APicture: Integer): Integer;
begin
  Result:=40 + (APicture * 3 MOD 8) * 24;
end;

procedure MakeSource(const AFilename: String; AWidth, AHeight: Integer; const ARate: TMediaRate);
var
  Settings: TMediaWriterSettings;
  Video: TMediaVideoEncoding;
  Writer: IMediaWriter;
  Bytes: TBytes;
  I: Integer;
begin
  Settings:=TMediaWriterSettings.H264MP4(AWidth, AHeight, ARate);
  Settings.MuxerName:='matroska';
  Video:=Settings.Video;
  Video.EncoderName:='ffv1';
  Video.Quality:=mvqBitRate;
  Video.BitRate:=0;
  Settings.Video:=Video;
  Writer:=TMediaWriter.OpenFile(AFilename, Settings);
  SetLength(Bytes, AWidth * AHeight * 3 DIV 2);
  for I:=0 to PICTURES - 1 do
  begin
    FillChar(Bytes[0], AWidth * AHeight, Level(I));
    FillChar(Bytes[AWidth * AHeight], AWidth * AHeight DIV 2, 128);
    Writer.SubmitVideo(TMediaFrames.CopyVideo(Bytes, AWidth, AHeight, AWidth, mpfYUV420P, TMediaTime.Unknown));
  end;
  Writer.Finish;
end;

function Settings(const AMuxer, AEncoder: String; AWidth, AHeight: Integer; AScan: TMediaScan): TMediaAVConvertSettings;
var
  Output: TMediaWriterSettings;
  Video: TMediaVideoEncoding;
begin
  Result:=TMediaAVConvertSettings.H264AACMP4;
  Output:=Result.Output;
  Output.MuxerName:=AMuxer;
  Video:=TMediaVideoEncoding.Create(mvcMPEG2, AWidth, AHeight, TMediaRate.Unknown);
  Video.EncoderName:=AEncoder;
  Video.BitRate:=4000000;
  Video.Scan:=AScan;
  if AEncoder = 'prores_ks' then
    Video.PixelFormat:=mpfYUV422P10;
  Output.Video:=Video;
  Output.Audio:=TMediaAudioEncoding.Create(macMP2);
  Result.Output:=Output;
end;

// Average brightness of the lines of one field, away from the edges.
function FieldLevel(const AFrame: IMediaVideoFrame; AField: Integer): Integer;
var
  Bytes: TBytes;
  Line, X, Count: Integer;
  Sum: Int64;
begin
  Bytes:=AFrame.CopyBytes;
  Sum:=0;
  Count:=0;
  Line:=AFrame.Height DIV 4 DIV 2 * 2 + AField;
  while Line < AFrame.Height * 3 DIV 4 do
  begin
    for X:=AFrame.Width DIV 4 to AFrame.Width * 3 DIV 4 do
    begin
      Inc(Sum, Bytes[Line * AFrame.Stride + X]);
      Inc(Count);
    end;
    Inc(Line, 2);
  end;
  Result:=Sum DIV Count;
end;

// Every field must show its own picture: AStep of the source per field.
procedure CheckFields(const AName: String; AScan: TMediaScan; AFrames, AStep: Integer; const ARate: TMediaRate; AFirst: Integer = 0);
var
  ReaderSettings: TMediaReaderSettings;
  Reader: IMediaReader;
  Sample: IMediaSample;
  Frame: IMediaVideoFrame;
  Stream: TMediaStreamInfo;
  Count, First, Wrong, Field, Expected: Integer;
  Worst: String;
begin
  ReaderSettings:=TMediaReaderSettings.Default;
  ReaderSettings.PixelFormat:=mpfYUV420P;
  ReaderSettings.AudioStreamIndex:=-2;
  Reader:=TMediaReader.OpenFile(Directory.FileName(AName), ReaderSettings);
  Stream:=Reader.Info.Streams[TMediaProbe.SelectStream(Reader.Info, mkVideo)];
  // H.264 always claims the top field in these containers.
  if (Stream.CodecName <> 'h264') OR (AScan <> mscBottomFieldFirst) then
    Check(Stream.Scan = AScan, AName + ': the field order is not reported, ' + IntToStr(Ord(Stream.Scan)));
  Check(Stream.FrameRate.Known AND (Abs(Stream.FrameRate.Value - ARate.Value) < 0.02), AName + ': wrong frame rate');
  First:=Ord(AScan = mscBottomFieldFirst);
  Count:=0;
  Wrong:=0;
  Worst:='';
  while Reader.ReadSample(Sample) = mrsSample do
  begin
    Frame:=Sample AS IMediaVideoFrame;
    for Field:=0 to 1 do
    begin
      Expected:=Level(AFirst + (Count * 2 + Field) * AStep DIV 2);
      if Abs(FieldLevel(Frame, (First + Field) MOD 2) - Expected) > 8 then
      begin
        Inc(Wrong);
        if Worst = '' then
          Worst:=Format('frame %d field %d is %d instead of %d', [Count, Field, FieldLevel(Frame, (First + Field) MOD 2), Expected]);
      end;
    end;
    Inc(Count);
  end;
  WriteLn(AName, ': ', Count, ' frames, ', Wrong, ' wrong fields');
  Check(Count = AFrames, AName + ': ' + IntToStr(Count) + ' frames');
  Check(Wrong <= 1, AName + ': wrong fields, ' + Worst);
end;

procedure TestFromProgressive;
const
  SCANS: Array[0..1] of TMediaScan = (mscTopFieldFirst, mscBottomFieldFirst);
  NAMES: Array[0..1] of String = ('top', 'bottom');
  ENCODERS: Array[0..2] of String = ('mpeg2video', 'libx264', 'prores_ks');
  MUXERS: Array[0..2] of String = ('mpegts', 'mp4', 'mov');
var
  Converted: TMediaConversionResult;
  Rate: TMediaRate;
  Name: String;
  I, J: Integer;
begin
  Rate:=TMediaRate.Create(25, 1);
  MakeSource(Directory.FileName('fast.mkv'), 192, 160, TMediaRate.Create(50, 1));
  MakeSource(Directory.FileName('slow.mkv'), 192, 160, Rate);
  for I:=0 to High(ENCODERS) do
    if TMediaCapabilities.HasEncoder(ENCODERS[I]) then
      for J:=0 to 1 do
      begin
        Name:=NAMES[J] + '-' + ENCODERS[I] + '.' + MUXERS[I];
        Converted:=TMediaConvert.MediaFile(Directory.FileName('fast.mkv'), Directory.FileName(Name), Settings(MUXERS[I], ENCODERS[I], 0, 0, SCANS[J]));
        Check((Converted.DroppedFrames = 0) AND (Converted.DuplicatedFrames = 0), Name + ': pictures were dropped or repeated');
        CheckFields(Name, SCANS[J], 48, 2, Rate);
      end;
  TMediaConvert.MediaFile(Directory.FileName('slow.mkv'), Directory.FileName('slow.ts'), Settings('mpegts', 'mpeg2video', 0, 0, mscTopFieldFirst));
  CheckFields('slow.ts', mscTopFieldFirst, 96, 1, Rate);
end;

// Separated fields are full pictures at twice the rate.
procedure CheckSmooth;
var
  ReaderSettings: TMediaReaderSettings;
  Reader: IMediaReader;
  Sample: IMediaSample;
  Count: Integer;
begin
  ReaderSettings:=TMediaReaderSettings.Default;
  ReaderSettings.PixelFormat:=mpfYUV420P;
  Reader:=TMediaReader.OpenFile(Directory.FileName('smooth.ts'), ReaderSettings);
  Count:=0;
  while Reader.ReadSample(Sample) = mrsSample do
    Inc(Count);
  WriteLn('smooth.ts: ', Count, ' pictures at ', Reader.Info.Streams[0].FrameRate.Value:0:2);
  Check(Count = 96, 'Separated fields must become pictures at twice the rate');
end;

procedure TestFromInterlaced;
var
  Convert: TMediaAVConvertSettings;
  Reader: IMediaReader;
  Sample: IMediaSample;
  Rate: TMediaRate;
  Source: String;
  I: Integer;
begin
  Rate:=TMediaRate.Create(25, 1);
  for I:=0 to 1 do
  begin
    Source:=Directory.FileName('top-mpeg2video.mpegts');
    if I = 1 then
      Source:=Directory.FileName('bottom-mpeg2video.mpegts');
    TMediaConvert.MediaFile(Source, Directory.FileName('same' + IntToStr(I) + '.ts'), Settings('mpegts', 'mpeg2video', 0, 0, mscSource));
    CheckFields('same' + IntToStr(I) + '.ts', TMediaScan(Ord(mscTopFieldFirst) + I), 48, 2, Rate);
    // Fields must not be mixed by scaling.
    TMediaConvert.MediaFile(Source, Directory.FileName('small' + IntToStr(I) + '.ts'), Settings('mpegts', 'mpeg2video', 128, 112, mscTopFieldFirst));
    CheckFields('small' + IntToStr(I) + '.ts', mscTopFieldFirst, 48, 2, Rate);
  end;
  if TMediaCapabilities.HasEncoder('libx264') then
  begin
    // Its container claims the wrong order.
    TMediaConvert.MediaFile(Directory.FileName('bottom-libx264.mp4'), Directory.FileName('claimed.ts'), Settings('mpegts', 'mpeg2video', 0, 0, mscSource));
    CheckFields('claimed.ts', mscBottomFieldFirst, 48, 2, Rate);
  end;
  Convert:=Settings('mpegts', 'mpeg2video', 0, 0, mscTopFieldFirst);
  Convert.VideoFilters:=[TMediaVideoFilter.Crop(16, 16, 160, 128)];
  TMediaConvert.MediaFile(Directory.FileName('top-mpeg2video.mpegts'), Directory.FileName('cropped.ts'), Convert);
  CheckFields('cropped.ts', mscTopFieldFirst, 48, 2, Rate);
  Convert:=Settings('mpegts', 'mpeg2video', 128, 112, mscTopFieldFirst);
  Convert.Start:=TMediaTime.FromMicroseconds(400000);
  Convert.Duration:=TMediaTime.FromSeconds(1);
  TMediaConvert.MediaFile(Directory.FileName('top-mpeg2video.mpegts'), Directory.FileName('part.ts'), Convert);
  CheckFields('part.ts', mscTopFieldFirst, 25, 2, Rate, 20);
  Reader:=TMediaReader.OpenFile(Directory.FileName('top-mpeg2video.mpegts'), TMediaReaderSettings.Default);
  Reader.Seek(TMediaTime.FromMicroseconds(0));
  Check((Reader.ReadSample(Sample) = mrsSample) AND (Sample.Timestamp.Microseconds = 0), 'Seeking to the start must find the first picture');
  Reader.Close;
  Convert:=Settings('mpegts', 'mpeg2video', 0, 0, mscProgressive);
  Convert.Deinterlace:=mdiFields;
  TMediaConvert.MediaFile(Directory.FileName('top-mpeg2video.mpegts'), Directory.FileName('smooth.ts'), Convert);
  CheckSmooth;
end;

procedure TestJoin;
var
  Join: TMediaJoinSettings;
begin
  Join:=TMediaJoinSettings.Default;
  Join.Mode:=mjmConvert;
  Join.Convert:=Settings('mpegts', 'mpeg2video', 0, 0, mscSource);
  TMediaJoin.Files([Directory.FileName('top-mpeg2video.mpegts'), Directory.FileName('fast.mkv')], Directory.FileName('joined.ts'), Join);
end;

// Fast pictures and separated fields follow each other field by field.
procedure TestPlaylist;
var
  List: IMediaPlaylist;
  Playlist: TMediaPlaylistSettings;
  Convert: TMediaAVConvertSettings;
  Output: TMediaWriterSettings;
  Video: TMediaVideoEncoding;
begin
  Playlist:=TMediaPlaylistSettings.Create(192, 160, TMediaRate.Create(25, 1));
  Convert:=Playlist.Convert;
  Output:=Convert.Output;
  Video:=TMediaVideoEncoding.Create(mvcMPEG2, 192, 160, TMediaRate.Create(25, 1));
  Video.BitRate:=4000000;
  Video.Scan:=mscTopFieldFirst;
  Output.Video:=Video;
  Output.Audio:=TMediaAudioEncoding.Create(macMP2);
  Convert.Output:=Output;
  Playlist.Convert:=Convert;
  List:=TMediaPlaylists.Create;
  List.Add(TMediaPlaylistItem.FromFile(Directory.FileName('fast.mkv')));
  List.Add(TMediaPlaylistItem.FromFile(Directory.FileName('top-mpeg2video.mpegts')));
  List.Finish;
  TMediaLive.SendPlaylistTo(List, TMediaDestinations.Create([TMediaDestination.ToFile(Directory.FileName('played.ts'))]), Playlist);
  CheckFields('played.ts', mscTopFieldFirst, 96, 2, TMediaRate.Create(25, 1));
end;

procedure TestRefusals;
var
  Convert: TMediaAVConvertSettings;
  Category: TMediaErrorCategory;
  I: Integer;
begin
  for I:=0 to 1 do
  begin
    Convert:=Settings('matroska', 'ffv1', 0, 0, mscTopFieldFirst);
    Category:=mecUnsupported;
    if I = 1 then
    begin
      Convert:=Settings('mpegts', 'mpeg2video', 128, 98, mscTopFieldFirst);
      Category:=mecInvalidSettings;
    end;
    try
      TMediaConvert.MediaFile(Directory.FileName('fast.mkv'), Directory.FileName('refused'), Convert);
      raise Exception.Create('Unsuitable interlaced settings must be refused');
    except
      on E: EFFmpegMediaError do
        Check(E.Category = Category, E.Message);
    end;
  end;
end;

// 16:9 fills a 720x576 picture whose pixels are 64:45.
procedure TestAspect;
var
  Convert: TMediaAVConvertSettings;
  Output: TMediaWriterSettings;
  Video: TMediaVideoEncoding;
  Settings2: TMediaReaderSettings;
  Reader: IMediaReader;
  Sample: IMediaSample;
  Frame: IMediaVideoFrame;
  Bytes: TBytes;
begin
  MakeSource(Directory.FileName('wide.mkv'), 256, 144, TMediaRate.Create(50, 1));
  Convert:=Settings('mpegts', 'mpeg2video', 720, 576, mscTopFieldFirst);
  Output:=Convert.Output;
  Video:=Output.Video;
  Video.PixelAspect:=TMediaRate.Create(64, 45);
  Output.Video:=Video;
  Convert.Output:=Output;
  TMediaConvert.MediaFile(Directory.FileName('wide.mkv'), Directory.FileName('pal.ts'), Convert);
  Settings2:=TMediaReaderSettings.Default;
  Settings2.PixelFormat:=mpfYUV420P;
  Reader:=TMediaReader.OpenFile(Directory.FileName('pal.ts'), Settings2);
  Check(Reader.Info.Streams[0].PixelAspect.Compare(TMediaRate.Create(64, 45)) = 0, 'The pixel aspect is lost');
  Check(Reader.ReadSample(Sample) = mrsSample, 'No picture');
  Frame:=Sample AS IMediaVideoFrame;
  Bytes:=Frame.CopyBytes;
  Check((Bytes[Frame.Stride * 4 + 360] > 30) AND (Bytes[Frame.Stride * 288 + 4] > 30), 'Bars around a picture that fits');
end;

begin
  try
    Directory:=TMediaTestDirectory.Create;
    try
      TestFromProgressive;
      TestFromInterlaced;
      TestJoin;
      CheckFields('joined.ts', mscTopFieldFirst, 96, 2, TMediaRate.Create(25, 1));
      TestPlaylist;
      TestAspect;
      TestRefusals;
    finally
      Directory.Free;
    end;
    WriteLn('PASS: interlaced encoding, kept and rebuilt fields, field order, joining, playlists and pixel aspect');
  except
    on E: Exception do
    begin
      WriteLn(E.ClassName, ': ', E.Message);
      Halt(1);
    end;
  end;
end.
