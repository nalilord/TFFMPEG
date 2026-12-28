program MediaAudioPaddingSmoke;

{$APPTYPE CONSOLE}

uses
{$IFDEF FPC}
  {$IFDEF UNIX}
  cthreads,
  {$ENDIF}
  SysUtils,
  Math,
{$ELSE}
  System.SysUtils,
  System.Math,
{$ENDIF}
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Writer,
  TFFmpeg.Media.Reader,
  MediaTestSupport;

procedure Check(ACondition: Boolean; const AMessage: String);
begin
  if NOT ACondition then raise Exception.Create(AMessage);
end;

function Audio(ACount, ARate, AChannels: Integer): IMediaAudioBuffer;
var
  Bytes: TBytes;
  I, Channel: Integer;
  Value: SmallInt;
  Layout: TMediaChannelLayout;
begin
  Result:=nil;
  SetLength(Bytes, ACount * AChannels * 2);
  for I:=0 to ACount - 1 do
    for Channel:=0 to AChannels - 1 do
    begin
      Value:=Round((10000 - Channel * 2000) * Sin(I * 2 * Pi * (440 + Channel * 220) / ARate));
      Move(Value, Bytes[(I * AChannels + Channel) * 2], 2);
    end;
  Layout:=TMediaChannelLayout.Mono;
  if AChannels = 2 then Layout:=TMediaChannelLayout.Stereo;
  Result:=TMediaFrames.CopyAudio(Bytes, ACount, ARate, msfS16, Layout, TMediaTime.Unknown);
end;

procedure RoundTrip(const AFilename, AMuxer: String; AInputCount, AInputRate, AEncodedRate, AOutputRate, AChannels: Integer);
var
  Settings: TMediaWriterSettings;
  ReaderSettings: TMediaReaderSettings;
  Writer: IMediaWriter;
  Reader: IMediaReader;
  Sample: IMediaSample;
  Buffer: IMediaAudioBuffer;
  Count, Blocks: Integer;
  Expected, Clock: Int64;
begin
  Settings:=Default(TMediaWriterSettings);
  Settings.MuxerName:=AMuxer;
  Settings.Audio:=TMediaAudioEncoding.AAC(AEncodedRate, AChannels);
  Writer:=TMediaWriter.OpenFile(AFilename, Settings);
  Writer.SubmitAudio(Audio(AInputCount, AInputRate, AChannels));
  Writer.Finish;
  Expected:=Int64(AInputCount) * AOutputRate DIV AInputRate;
  ReaderSettings:=TMediaReaderSettings.Default;
  ReaderSettings.VideoStreamIndex:=-2;
  ReaderSettings.SampleRate:=AOutputRate;
  ReaderSettings.Channels:=AChannels;
  Reader:=TMediaReader.OpenFile(AFilename, ReaderSettings);
  try
    Count:=0;
    Blocks:=0;
    while Reader.ReadSample(Sample) = mrsSample do
    begin
      Buffer:=Sample AS IMediaAudioBuffer;
      Check((Buffer.SampleRate = AOutputRate) AND (Buffer.ChannelLayout.Channels = AChannels) AND
        (Buffer.SampleCount > 0), 'AAC decoded output has the requested packed layout');
      Clock:=TMediaTime.FromTicks(Count, TMediaRate.Create(1, AOutputRate)).Microseconds;
      Check(Buffer.Timestamp.Valid AND (Abs(Buffer.Timestamp.Microseconds - Clock) <= 1), 'AAC output retains a continuous presentation clock');
      Inc(Count, Buffer.SampleCount);
      Inc(Blocks);
      Check((Count <= Expected) AND (Blocks <= 64), 'AAC padding does not leak beyond the valid presentation range');
      Buffer:=nil;
      Sample:=nil;
    end;
    Check(Count = Expected, Format('AAC valid sample count: input=%d/%d, encoded=%d, output=%d, actual=%d, expected=%d',
      [AInputCount, AInputRate, AEncodedRate, AOutputRate, Count, Expected]));
  finally
    Reader.Close;
  end;
  Reader:=TMediaReader.OpenFile(AFilename, ReaderSettings);
  try
    Count:=0;
    while Reader.ReadSample(Sample) = mrsSample do Inc(Count, (Sample AS IMediaAudioBuffer).SampleCount);
    Check(Count = Expected, 'AAC reopened output does not apply start/end trimming twice');
  finally
    Reader.Close;
  end;
  WriteLn('PASS AAC boundary: ', AMuxer, '; samples=', AInputCount, '; input=', AInputRate,
    '; encoded=', AEncodedRate, '; output=', AOutputRate, '; channels=', AChannels);
end;

procedure Run;
const
  Counts: Array[0..7] of Integer = (1, 31, 1023, 1024, 1025, 2049, 2400, 4800);
var
  Directory: TMediaTestDirectory;
  Count, Channels: Integer;
begin
  Directory:=TMediaTestDirectory.Create;
  try
    for Channels:=1 to 2 do
    begin
      for Count IN Counts do
        RoundTrip(Directory.FileName(Format('aac-%d-%d.mp4', [Channels, Count])), 'mp4', Count, 48000, 48000, 48000, Channels);
      RoundTrip(Directory.FileName(Format('aac-44100-%d.m4a', [Channels])), 'ipod', 1025, 44100, 44100, 44100, Channels);
      RoundTrip(Directory.FileName(Format('aac-resample-in-%d.mp4', [Channels])), 'mp4', 2400, 24000, 48000, 48000, Channels);
      RoundTrip(Directory.FileName(Format('aac-resample-out-%d.mp4', [Channels])), 'mp4', 4800, 48000, 48000, 24000, Channels);
    end;
    WriteLn('PASS: AAC fractional final blocks, sample-accurate movie clock, mono/stereo, resampling and reopened readers');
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
