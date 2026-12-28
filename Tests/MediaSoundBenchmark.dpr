program MediaSoundBenchmark;

{$APPTYPE CONSOLE}

// Compares the step-by-step sound blocks with the same work through FFmpeg's own
// calls. Every way decodes the same packets, held in memory. Rounds alternate.

uses
  Winapi.Windows,
  Winapi.PsAPI,
  System.SysUtils,
  System.Diagnostics,
  FFTypes,
  libavcodec,
  libavcodec_codec,
  libavcodec_codec_par,
  libavcodec_packet,
  libavutil_channel_layout,
  libavutil_frame,
  libavutil_samplefmt,
  libswresample,
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Decoder,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Interop,
  TFFmpeg.Media.Packets,
  TFFmpeg.Media.Reader,
  TFFmpeg.Media.Transform,
  TFFmpeg.Media.Writer,
  MediaTestSupport;

const
  SECONDS_OF_SOUND = 600;
  RATE = 44100;
  ROUNDS = 5;
  WAYS: Array[0..5] of String = ('native decode', 'blocks decode', 'native decode + swr 48k', 'blocks decode + convert 48k',
    'the same in blocks of 1024', 'TMediaReader S16 48k');

var
  Filename: String;
  Packets: Array of IMediaPacket;

procedure MakeSource;
var
  Writer: IMediaWriter;
  Bytes: TBytes;
  I, J: Integer;
begin
  Writer:=TMediaWriter.OpenFile(Filename, TMediaWriterSettings.MP3(RATE, 2));
  SetLength(Bytes, RATE * 4);
  for I:=0 to SECONDS_OF_SOUND - 1 do
  begin
    for J:=0 to RATE * 2 - 1 do
      PSmallInt(@Bytes[J * 2])^:=Round(9000 * Sin(J * (200 + I) / 20000) + Random(4000));
    Writer.SubmitAudio(TMediaFrames.CopyAudio(Bytes, RATE, RATE, msfS16, TMediaChannelLayout.Stereo, TMediaTime.Unknown));
  end;
  Writer.Finish;
end;

procedure ReadPackets;
var
  Reader: IMediaPacketReader;
  Packet: IMediaPacket;
begin
  Reader:=TMediaPacketReader.OpenFile(Filename);
  while Reader.ReadPacket(Packet) = mrsSample do
    Packets:=Packets + [Packet];
end;

function RunNative(AConvert: Boolean): Int64;
var
  Context: PAVCodecContext;
  Codec: PAVCodec;
  Parameters: PAVCodecParameters;
  Packet: PAVPacket;
  Frame: PAVFrame;
  Resampler: PSwrContext;
  Layout: TAVChannelLayout;
  Target: TBytes;
  Output: PByte;
  I: Integer;

  procedure Drain;
  begin
    while avcodec_receive_frame(Context, Frame) >= 0 do
    begin
      if AConvert then
      begin
        if NOT Assigned(Resampler) then
        begin
          swr_alloc_set_opts2(@Resampler, @Layout, AV_SAMPLE_FMT_S16, 48000, @Frame.ch_layout, TAVSampleFormat(Frame.format), Frame.sample_rate, 0, nil);
          swr_init(Resampler);
        end;
        Inc(Result, swr_convert(Resampler, @Output, 65536, PPByte(Frame.extended_data), Frame.nb_samples));
      end else
        Inc(Result, Frame.nb_samples);
      av_frame_unref(Frame);
    end;
  end;

begin
  Result:=0;
  Resampler:=nil;
  av_channel_layout_default(@Layout, 2);
  SetLength(Target, 65536 * 4);
  Output:=@Target[0];
  Parameters:=TMediaInterop.CopyParameters(Packets[0].Format);
  Codec:=avcodec_find_decoder(Parameters.codec_id);
  Context:=avcodec_alloc_context3(Codec);
  avcodec_parameters_to_context(Context, Parameters);
  avcodec_open2(Context, Codec, nil);
  Frame:=av_frame_alloc;
  for I:=0 to High(Packets) do
  begin
    Packet:=TMediaInterop.ReferencePacket(Packets[I]);
    avcodec_send_packet(Context, Packet);
    av_packet_free(@Packet);
    Drain;
  end;
  avcodec_send_packet(Context, nil);
  Drain;
  if AConvert then
    Inc(Result, swr_convert(Resampler, @Output, 65536, nil, 0));
  swr_free(@Resampler);
  av_frame_free(@Frame);
  avcodec_free_context(@Context);
  avcodec_parameters_free(@Parameters);
end;

function RunBlocks(AConvert: Boolean; ABlock: Integer): Int64;
var
  Decoder: IMediaAudioDecoder;
  Converter: IMediaAudioConverter;
  Settings: TMediaAudioConverterSettings;
  Sound: IMediaSound;
  I: Integer;

  procedure Collect;
  var
    Converted: IMediaSound;
  begin
    while Converter.Receive(Converted) = mssOutput do
      Inc(Result, Converted.SampleCount);
  end;

  procedure Drain;
  begin
    while Decoder.Receive(Sound) = mssOutput do
      if AConvert then
      begin
        Converter.Submit(Sound);
        Collect;
      end else
        Inc(Result, Sound.SampleCount);
  end;

begin
  Result:=0;
  Decoder:=TMediaDecoder.CreateAudio(Packets[0].Format);
  Settings:=TMediaAudioConverterSettings.Create(msfS16, 48000, 2);
  Settings.BlockSamples:=ABlock;
  Converter:=TMediaTransform.CreateAudio(Settings);
  for I:=0 to High(Packets) do
  begin
    Decoder.Submit(Packets[I]);
    Drain;
  end;
  Decoder.Finish;
  Drain;
  Converter.Finish;
  Collect;
end;

function RunReader: Int64;
var
  Settings: TMediaReaderSettings;
  Reader: IMediaReader;
  Sample: IMediaSample;
begin
  Result:=0;
  Settings:=TMediaReaderSettings.Default;
  Settings.SampleRate:=48000;
  Reader:=TMediaReader.OpenFile(Filename, Settings);
  while Reader.ReadSample(Sample) = mrsSample do
    Inc(Result, (Sample AS IMediaAudioBuffer).SampleCount);
end;

function RunWay(AWay: Integer): Int64;
begin
  case AWay of
    0, 2: Result:=RunNative(AWay = 2);
    1: Result:=RunBlocks(False, 0);
    3: Result:=RunBlocks(True, 0);
    4: Result:=RunBlocks(True, 1024);
    else Result:=RunReader;
  end;
end;

function PrivateMegabytes: Double;
var
  Counters: TProcessMemoryCountersEx;
begin
  FillChar(Counters, SizeOf(Counters), 0);
  Counters.cb:=SizeOf(Counters);
  GetProcessMemoryInfo(GetCurrentProcess, @Counters, SizeOf(Counters));
  Result:=Counters.PrivateUsage / 1048576;
end;

procedure Run;
var
  Times: Array[0..High(WAYS), 0..ROUNDS - 1] of Double;
  Samples: Array[0..High(WAYS)] of Int64;
  Way, Round, I, J: Integer;
  Swap: Double;
  Watch: TStopwatch;
begin
  MakeSource;
  ReadPackets;
  for Round:=0 to ROUNDS - 1 do
  begin
    for Way:=0 to High(WAYS) do
    begin
      Watch:=TStopwatch.StartNew;
      Samples[Way]:=RunWay(Way);
      Times[Way, Round]:=Watch.Elapsed.TotalMilliseconds / SECONDS_OF_SOUND * 1000;
    end;
    WriteLn(Format('round %d: %.1f MB private', [Round + 1, PrivateMegabytes]));
  end;
  for Way:=0 to High(WAYS) do
  begin
    for I:=0 to ROUNDS - 2 do
      for J:=I + 1 to ROUNDS - 1 do
        if Times[Way, J] < Times[Way, I] then
        begin
          Swap:=Times[Way, I];
          Times[Way, I]:=Times[Way, J];
          Times[Way, J]:=Swap;
        end;
    WriteLn(Format('%-28s median %.0f us per second of sound (%.0f to %.0f), %d samples', [WAYS[Way], Times[Way, ROUNDS DIV 2], Times[Way, 0],
      Times[Way, ROUNDS - 1], Samples[Way]]));
  end;
end;

var
  Directory: TMediaTestDirectory;

begin
  try
    Directory:=TMediaTestDirectory.Create;
    try
      Filename:=Directory.FileName('source.mp3');
      Run;
    finally
      Packets:=nil;
      Directory.Free;
    end;
  except
    on E: Exception do
    begin
      WriteLn('FAIL: ', E.ClassName, ': ', E.Message);
      ExitCode:=1;
    end;
  end;
end.
