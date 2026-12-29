program MediaPresetSmoke;

{$APPTYPE CONSOLE}

uses
{$IFDEF FPC}
  {$IFDEF UNIX}
  cthreads,
  {$ENDIF}
  SysUtils,
  Classes,
{$ELSE}
  System.SysUtils,
  System.Classes,
{$ENDIF}
  TFFmpeg.Media,
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Capabilities,
  TFFmpeg.Media.Reader,
  TFFmpeg.Media.Writer,
  TFFmpeg.Media.Convert,
  MediaTestSupport;

type
  TDecoded = record
    Times: Array of Int64;
    Pixels: Array of TBytes;
    Audio: TBytes;
    SampleRate: Integer;
    Channels: Integer;
    VideoCodec: String;
    AudioCodec: String;
    Duration: Int64;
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

function Available(const AEncoders: Array of String; const AWhat: String): Boolean;
var
  I: Integer;
begin
  Result:=True;
  for I:=0 to High(AEncoders) do
    if NOT TMediaCapabilities.HasEncoder(AEncoders[I]) then
    begin
      WriteLn('SKIPPED: ', AWhat, ' (runtime has no ', AEncoders[I], ')');
      Exit(False);
    end;
end;

// Audio keeps the source rate and channel count.
function Decode(const AFilename: String): TDecoded;
var
  Settings: TMediaReaderSettings;
  Reader: IMediaReader;
  Sample: IMediaSample;
  Streams: TMediaStreams;
  Bytes: TBytes;
  Count, I: Integer;
begin
  Result:=Default(TDecoded);
  Settings:=TMediaReaderSettings.Default;
  Settings.SampleRate:=0;
  Settings.Channels:=0;
  Reader:=TMediaReader.OpenFile(AFilename, Settings);
  Streams:=Reader.Info.Streams;
  for I:=0 to Length(Streams) - 1 do
    if Streams[I].Kind = mkVideo then
      Result.VideoCodec:=Streams[I].CodecName
    else
    if Streams[I].Kind = mkAudio then
      Result.AudioCodec:=Streams[I].CodecName;
  Result.Duration:=Reader.Info.Duration.Microseconds;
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
    end else
    begin
      Result.SampleRate:=(Sample AS IMediaAudioBuffer).SampleRate;
      Result.Channels:=(Sample AS IMediaAudioBuffer).ChannelLayout.Channels;
      Count:=Length(Result.Audio);
      SetLength(Result.Audio, Count + Length(Bytes));
      Move(Bytes[0], Result.Audio[Count], Length(Bytes));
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

function LoadBytes(const AFilename: String): TBytes;
var
  Stream: TFileStream;
begin
  Stream:=TFileStream.Create(AFilename, fmOpenRead);
  try
    SetLength(Result, Stream.Size);
    Stream.ReadBuffer(Result[0], Length(Result));
  finally
    Stream.Free;
  end;
end;

function Contains(const ABytes: TBytes; const AText: AnsiString): Boolean;
var
  I, J: Integer;
begin
  Result:=False;
  for I:=0 to Length(ABytes) - Length(AText) do
  begin
    J:=1;
    while (J <= Length(AText)) AND (ABytes[I + J - 1] = Ord(AText[J])) do
      Inc(J);
    if J > Length(AText) then
      Exit(True);
  end;
end;

procedure TestVideo(ADirectory: TMediaTestDirectory; const ASettings: TMediaAVConvertSettings; const ACodec, AExtension: String);
var
  Settings: TMediaAVConvertSettings;
  Output: TMediaWriterSettings;
  Video: TMediaVideoEncoding;
  Converted: TMediaConversionResult;
  Source, Decoded: TDecoded;
  Quality: TMediaVideoQuality;
  Filename: String;
  I: Integer;
  Size, LastSize: Int64;
  Error, WorstError: Double;
begin
  // Every picture, its time and the end of the last one survive.
  Filename:=ADirectory.FileName(ACodec + AExtension);
  Converted:=TFFmpegMedia.ConvertFile(Fixture('remux.mp4'), Filename, ASettings);
  Check((Converted.VideoFrames = 100) AND (Converted.VideoEncoderName = ASettings.Output.Video.EncoderName), ACodec + ': result');
  Source:=Decode(Fixture('remux.mp4'));
  Decoded:=Decode(Filename);
  Check((Decoded.VideoCodec = ACodec) AND (Decoded.AudioCodec = ASettings.Output.Audio.EncoderName.Replace('lib', '')), ACodec + ': codecs ' +
    Decoded.VideoCodec + '/' + Decoded.AudioCodec);
  Check(Length(Decoded.Pixels) = 100, ACodec + ': decoded frames ' + IntToStr(Length(Decoded.Pixels)));
  WorstError:=0;
  for I:=0 to 99 do
  begin
    Check(Abs(Decoded.Times[I] - Source.Times[I]) <= 1000, ACodec + ': time of picture ' + IntToStr(I));
    Error:=Distance(Decoded.Pixels[I], Source.Pixels[I]);
    if Error > WorstError then
      WorstError:=Error;
  end;
  Check(WorstError < 6, ACodec + ': picture error ' + FloatToStr(WorstError));
  Check(Abs(Decoded.Duration - 4000000) <= 10000, ACodec + ': duration ' + IntToStr(Decoded.Duration));

  // Variable intervals, including the length of the final picture.
  Filename:=ADirectory.FileName(ACodec + '-vfr' + AExtension);
  Converted:=TFFmpegMedia.ConvertFile(Fixture('vfr.mp4'), Filename, ASettings);
  Source:=Decode(Fixture('vfr.mp4'));
  Decoded:=Decode(Filename);
  Check(Length(Decoded.Times) = Length(Source.Times), ACodec + ': VFR frames');
  for I:=0 to Length(Source.Times) - 1 do
    Check(Abs(Decoded.Times[I] - Source.Times[I]) <= 1000, ACodec + ': VFR time ' + IntToStr(I));
  Check(Abs(Decoded.Duration - Converted.Duration.Microseconds) <= 1000, ACodec + ': VFR duration ' + IntToStr(Decoded.Duration) + ', expected ' +
    IntToStr(Converted.Duration.Microseconds));

  // Each better quality level must cost more; a bitrate must still work.
  LastSize:=0;
  Settings:=ASettings;
  for Quality:=Low(TMediaVideoQuality) to High(TMediaVideoQuality) do
  begin
    Output:=ASettings.Output;
    Video:=Output.Video;
    Video.Quality:=Quality;
    Video.BitRate:=100000;
    // SVT-AV1 cannot target a bitrate below 64 pixels in either direction.
    Video.Width:=128;
    Video.Height:=96;
    Output.Video:=Video;
    Settings.Output:=Output;
    Settings.AudioStreamIndex:=-2;
    Filename:=ADirectory.FileName(ACodec + '-quality' + IntToStr(Ord(Quality)) + AExtension);
    TFFmpegMedia.ConvertFile(Fixture('remux.mp4'), Filename, Settings);
    Size:=Length(LoadBytes(Filename));
    if Quality <> mvqBitRate then
    begin
      Check(Size > LastSize, ACodec + ': size order of quality ' + IntToStr(Ord(Quality)));
      LastSize:=Size;
    end;
  end;
end;

procedure TestHEVCTag(ADirectory: TMediaTestDirectory);
begin
  Check(Contains(LoadBytes(ADirectory.FileName('hevc.mp4')), 'hvc1'), 'HEVC in MP4 carries the hvc1 tag');
end;

procedure TestUnknownQuality(ADirectory: TMediaTestDirectory);
var
  Settings: TMediaAVConvertSettings;
  Output: TMediaWriterSettings;
  Video: TMediaVideoEncoding;
  Failed: Boolean;
begin
  Settings:=TMediaAVConvertSettings.H264OpusMatroska;
  Output:=Settings.Output;
  Video:=Output.Video;
  Video.EncoderName:='mpeg4';
  Output.Video:=Video;
  Settings.Output:=Output;
  Failed:=False;
  try
    TFFmpegMedia.ConvertFile(Fixture('remux.mp4'), ADirectory.FileName('unknown.mkv'), Settings);
  except
    on E: EFFmpegMediaError do
    begin
      Check((E.Category = mecUnsupported) AND (Pos('mpeg4', E.Message) > 0), 'Unknown quality scale error: ' + E.Message);
      Failed:=True;
    end;
  end;
  Check(Failed AND NOT FileExists(ADirectory.FileName('unknown.mkv')), 'Unknown quality scale must fail without output');
end;

procedure TestFLAC(ADirectory: TMediaTestDirectory; const ASource: String; ARate, AChannels: Integer);
var
  Converted: TMediaConversionResult;
  Source, Decoded: TDecoded;
  Filename: String;
begin
  Filename:=ADirectory.FileName(ASource + '.flac');
  Converted:=TFFmpegMedia.ConvertAudio(Fixture(ASource), Filename, TMediaAudioConvertSettings.FLAC);
  Check(Converted.AudioSampleRate = ARate, ASource + ': FLAC keeps the source rate');
  Source:=Decode(Fixture(ASource));
  Decoded:=Decode(Filename);
  Check((Decoded.AudioCodec = 'flac') AND (Decoded.SampleRate = ARate) AND (Decoded.Channels = AChannels), ASource + ': FLAC format');
  Check((Length(Source.Audio) > 0) AND (Length(Decoded.Audio) = Length(Source.Audio)) AND
    CompareMem(@Source.Audio[0], @Decoded.Audio[0], Length(Source.Audio)), ASource + ': FLAC must be bit exact');
  // The muxer learns the total only from the encoder's final header.
  Check(Abs(Decoded.Duration - Converted.Duration.Microseconds) <= 100, ASource + ': FLAC header duration');
end;

procedure TestMP3(ADirectory: TMediaTestDirectory);
var
  Converted: TMediaConversionResult;
  Decoded: TDecoded;
begin
  Converted:=TFFmpegMedia.ConvertAudio(Fixture('remux.mp4'), ADirectory.FileName('tone.mp3'), TMediaAudioConvertSettings.MP3);
  Decoded:=Decode(ADirectory.FileName('tone.mp3'));
  Check((Decoded.AudioCodec = 'mp3') AND (Decoded.SampleRate = 48000) AND (Decoded.Channels = 2), 'MP3 format');
  Check(Length(Decoded.Audio) DIV 4 = Converted.AudioSamples, 'MP3 gapless length ' + IntToStr(Length(Decoded.Audio) DIV 4) +
    ', submitted ' + IntToStr(Converted.AudioSamples));
end;

procedure Run;
var
  Directory: TMediaTestDirectory;
begin
  Directory:=TMediaTestDirectory.Create;
  try
    TestFLAC(Directory, 'markers.wav', 24000, 1);
    TestFLAC(Directory, 'markers-44.flac', Decode(Fixture('markers-44.flac')).SampleRate, Decode(Fixture('markers-44.flac')).Channels);
    if Available(['libmp3lame'], 'MP3') then
      TestMP3(Directory);
    if Available(['libx264', 'aac'], 'H.264/AAC MP4') then
      TestVideo(Directory, TMediaAVConvertSettings.H264AACMP4, 'h264', '.mp4');
    if Available(['libx265', 'aac'], 'HEVC/AAC MP4') then
    begin
      TestVideo(Directory, TMediaAVConvertSettings.HEVCAACMP4, 'hevc', '.mp4');
      TestHEVCTag(Directory);
    end;
    if Available(['libsvtav1', 'libopus'], 'AV1/Opus WebM') then
      TestVideo(Directory, TMediaAVConvertSettings.AV1OpusWebM, 'av1', '.webm');
    if Available(['libvpx-vp9', 'libopus'], 'VP9/Opus WebM') then
      TestVideo(Directory, TMediaAVConvertSettings.VP9OpusWebM, 'vp9', '.webm');
    if Available(['mpeg4', 'libopus'], 'Unknown quality scale') then
      TestUnknownQuality(Directory);
  finally
    Directory.Free;
  end;
  WriteLn('PASS: video and audio presets, quality levels, source audio format');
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
