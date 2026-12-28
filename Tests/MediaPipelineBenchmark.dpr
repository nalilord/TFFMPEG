program MediaPipelineBenchmark;

{$APPTYPE CONSOLE}

// Compares the step-by-step blocks with the same work through FFmpeg's own calls.
// Every way decodes the same packets, held in memory. Rounds alternate the ways.

uses
  Winapi.Windows,
  Winapi.PsAPI,
  System.SysUtils,
  System.Diagnostics,
  libavcodec,
  libavcodec_codec,
  libavcodec_codec_par,
  libavcodec_packet,
  libavutil_frame,
  libavutil_pixfmt,
  libswscale,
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
  WIDTH = 1920;
  HEIGHT = 1080;
  PICTURE_COUNT = 300;
  ROUNDS = 5;
  WAYS: Array[0..6] of String = ('native decode', 'blocks decode', 'native decode + scale into', 'blocks ConvertInto', 'blocks Convert',
    'TMediaReader native', 'TMediaReader BGRA');

var
  Filename: String;
  Packets: Array of IMediaPacket;
  Surface: TBytes;

procedure MakeSource;
var
  Writer: IMediaWriter;
  Bytes: TBytes;
  I, X, Y: Integer;
begin
  Writer:=TMediaWriter.OpenFile(Filename, TMediaWriterSettings.H264MP4(WIDTH, HEIGHT, TMediaRate.Create(50, 1)));
  SetLength(Bytes, WIDTH * HEIGHT * 3 DIV 2);
  FillChar(Bytes[0], Length(Bytes), 128);
  for I:=0 to PICTURE_COUNT - 1 do
  begin
    for Y:=0 to HEIGHT - 1 do
      for X:=0 to WIDTH - 1 do
        Bytes[Y * WIDTH + X]:=16 + (((X + I * 3) XOR (Y + I)) + (X * Y) SHR 9) MOD 200;
    Writer.SubmitVideo(TMediaFrames.CopyVideo(Bytes, WIDTH, HEIGHT, WIDTH, mpfYUV420P, TMediaTime.Unknown));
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

function RunNative(AScale: Boolean): Integer;
var
  Context: PAVCodecContext;
  Codec: PAVCodec;
  Parameters: PAVCodecParameters;
  Packet: PAVPacket;
  Frame: PAVFrame;
  Scaler: PSwsContext;
  Target: Array[0..3] of PByte;
  Strides: Array[0..3] of Integer;
  I: Integer;

  procedure Drain;
  begin
    while avcodec_receive_frame(Context, Frame) >= 0 do
    begin
      Inc(Result);
      if AScale then
      begin
        if NOT Assigned(Scaler) then
          Scaler:=sws_getContext(WIDTH, HEIGHT, TAVPixelFormat(Frame.format), WIDTH, HEIGHT, AV_PIX_FMT_BGRA, SWS_AREA, nil, nil, nil);
        sws_scale(Scaler, @Frame.data[0], @Frame.linesize[0], 0, HEIGHT, @Target[0], @Strides[0]);
      end;
      av_frame_unref(Frame);
    end;
  end;

begin
  Result:=0;
  Scaler:=nil;
  FillChar(Target, SizeOf(Target), 0);
  FillChar(Strides, SizeOf(Strides), 0);
  Target[0]:=@Surface[0];
  Strides[0]:=WIDTH * 4;
  Parameters:=TMediaInterop.CopyParameters(Packets[0].Format);
  Codec:=avcodec_find_decoder(Parameters.codec_id);
  Context:=avcodec_alloc_context3(Codec);
  avcodec_parameters_to_context(Context, Parameters);
  Context.thread_count:=0;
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
  sws_freeContext(Scaler);
  av_frame_free(@Frame);
  avcodec_free_context(@Context);
  avcodec_parameters_free(@Parameters);
end;

function RunBlocks(AWay: Integer): Integer;
var
  Decoder: IMediaVideoDecoder;
  Converter: IMediaVideoConverter;
  Picture: IMediaPicture;
  Target: TMediaPicturePlanes;
  Next: Integer;
begin
  Result:=0;
  Decoder:=TMediaDecoder.CreateVideo(Packets[0].Format);
  Converter:=TMediaTransform.CreateVideo(mpfBGRA32);
  Target:=TMediaFrames.Layout(mpfBGRA32, WIDTH, HEIGHT, @Surface[0]);
  Next:=0;
  repeat
    case Decoder.Receive(Picture) of
      mssOutput:
        begin
          Inc(Result);
          if AWay = 3 then
            Converter.ConvertInto(Picture, Target);
          if AWay = 4 then
            Picture:=Converter.Convert(Picture);
        end;
      mssNeedsInput:
        if Next > High(Packets) then
          Decoder.Finish
        else
        if Decoder.Submit(Packets[Next]) then
          Inc(Next);
      mssEnd: Break;
    end;
  until False;
end;

function RunReader(AFormat: TMediaPixelFormat): Integer;
var
  Reader: IMediaReader;
  Settings: TMediaReaderSettings;
  Sample: IMediaSample;
begin
  Result:=0;
  Settings:=TMediaReaderSettings.Default;
  Settings.PixelFormat:=AFormat;
  Reader:=TMediaReader.OpenFile(Filename, Settings);
  while Reader.ReadSample(Sample) = mrsSample do
    Inc(Result);
end;

function RunWay(AWay: Integer): Integer;
begin
  case AWay of
    0: Result:=RunNative(False);
    1, 3, 4: Result:=RunBlocks(AWay);
    2: Result:=RunNative(True);
    5: Result:=RunReader(mpfNative);
    else Result:=RunReader(mpfBGRA32);
  end;
end;

procedure KeepMemory(AUserData: Pointer);
begin
end;

// Hands the application's own BGRA pictures over and converts them for an encoder.
procedure CompareLending;
var
  Converter: IMediaVideoConverter;
  Planes: TMediaPicturePlanes;
  Bytes: TBytes;
  Source: IMediaVideoFrame;
  Watch: TStopwatch;
  Best: Array[0..3] of Double;
  Round, Way, I: Integer;
  Time: Double;
begin
  SetLength(Bytes, WIDTH * HEIGHT * 4 + MEDIA_SPARE_BYTES);
  Planes:=TMediaFrames.Layout(mpfBGRA32, WIDTH, HEIGHT, @Bytes[0]);
  Planes.SpareBytes:=MEDIA_SPARE_BYTES;
  Converter:=TMediaTransform.CreateVideo(mpfNV12);
  for Way:=0 to 3 do
    Best[Way]:=1E9;
  for Round:=0 to ROUNDS - 1 do
    for Way:=0 to 3 do
    begin
      Watch:=TStopwatch.StartNew;
      for I:=1 to 100 do
      begin
        if Odd(Way) then
          Source:=TMediaFrames.BorrowVideo(Planes, KeepMemory, nil, TMediaTime.Unknown, TMediaTime.Unknown)
        else
          Source:=TMediaFrames.CopyVideo(Copy(Bytes, 0, WIDTH * HEIGHT * 4), WIDTH, HEIGHT, WIDTH * 4, mpfBGRA32, TMediaTime.Unknown);
        if Way > 1 then
          Converter.Convert(Source);
      end;
      Time:=Watch.Elapsed.TotalMilliseconds / 100;
      if Time < Best[Way] then
        Best[Way]:=Time;
    end;
  WriteLn(Format('own BGRA picture: copied %.3f ms, lent %.3f ms; with conversion to NV12 %.2f and %.2f ms', [Best[0], Best[1], Best[2], Best[3]]));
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

function CPUSeconds: Double;
var
  Created, Exited, Kernel, User: TFileTime;
begin
  GetProcessTimes(GetCurrentProcess, Created, Exited, Kernel, User);
  Result:=(Int64(Kernel) + Int64(User)) / 1E7;
end;

procedure Run;
var
  Times, CPU: Array[0..High(WAYS), 0..ROUNDS - 1] of Double;
  Watch: TStopwatch;
  Swap, Before: Double;
  Way, Round, I, J: Integer;
begin
  MakeSource;
  ReadPackets;
  SetLength(Surface, WIDTH * HEIGHT * 4);
  RunWay(0);
  for Round:=0 to ROUNDS - 1 do
  begin
    for I:=0 to High(WAYS) do
    begin
      Way:=I;
      if Odd(Round) then
        Way:=High(WAYS) - I;
      Before:=CPUSeconds;
      Watch:=TStopwatch.StartNew;
      if RunWay(Way) <> PICTURE_COUNT then
        raise Exception.Create('Lost pictures: ' + WAYS[Way]);
      Times[Way, Round]:=Watch.Elapsed.TotalMilliseconds / PICTURE_COUNT;
      CPU[Way, Round]:=(CPUSeconds - Before) * 1000 / PICTURE_COUNT;
    end;
    WriteLn(Format('round %d: %.0f MB private', [Round + 1, PrivateMegabytes]));
  end;
  for Way:=0 to High(WAYS) do
  begin
    for I:=0 to ROUNDS - 2 do
      for J:=I + 1 to ROUNDS - 1 do
      begin
        if Times[Way, J] < Times[Way, I] then
        begin
          Swap:=Times[Way, I];
          Times[Way, I]:=Times[Way, J];
          Times[Way, J]:=Swap;
        end;
        if CPU[Way, J] < CPU[Way, I] then
        begin
          Swap:=CPU[Way, I];
          CPU[Way, I]:=CPU[Way, J];
          CPU[Way, J]:=Swap;
        end;
      end;
    WriteLn(Format('%-28s median %.2f ms (%.2f to %.2f), CPU %.2f ms per picture', [WAYS[Way], Times[Way, ROUNDS DIV 2], Times[Way, 0],
      Times[Way, ROUNDS - 1], CPU[Way, ROUNDS DIV 2]]));
  end;
end;

var
  Directory: TMediaTestDirectory;

begin
  try
    Directory:=TMediaTestDirectory.Create;
    try
      Filename:=Directory.FileName('source.mp4');
      CompareLending;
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
