program MediaEncoderSmoke;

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
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Transform,
  TFFmpeg.Media.Capabilities,
  TFFmpeg.Media.Reader,
  TFFmpeg.Media.Writer,
  TFFmpeg.Media.Packets,
  TFFmpeg.Media.Encoder,
  TFFmpeg.Media.Decoder,
  MediaTestSupport;

type
  TCollector = class(TInterfacedObject, IMediaPacketSink)
  private
    FCount: Integer;
    FEnded: Boolean;
  public
    procedure SubmitPacket(const APacket: IMediaPacket);
    procedure EndPackets;
    procedure Fill(const ADestination: TMediaPicturePlanes; AUserData: Pointer);
    property Ended: Boolean read FEnded;
    property Count: Integer read FCount;
  end;

procedure TCollector.SubmitPacket(const APacket: IMediaPacket);
begin
  Inc(FCount);
end;

procedure TCollector.EndPackets;
begin
  FEnded:=True;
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

function Picture(AWidth, AHeight, AIndex: Integer): IMediaVideoFrame;
var
  Bytes: TBytes;
  I: Integer;
begin
  SetLength(Bytes, AWidth * AHeight * 4);
  for I:=0 to AWidth * AHeight - 1 do
  begin
    Bytes[I * 4]:=(AIndex * 8) AND $FF;
    Bytes[I * 4 + 1]:=(255 - AIndex * 8) AND $FF;
    Bytes[I * 4 + 2]:=128;
    Bytes[I * 4 + 3]:=255;
  end;
  Result:=TMediaFrames.CopyVideo(Bytes, AWidth, AHeight, AWidth * 4, mpfBGRA32, TMediaTime.Unknown);
end;

function Tone(ASamples, ARate, AChannels: Integer): IMediaAudioBuffer;
var
  Bytes: TBytes;
  Value: SmallInt;
  I, J: Integer;
  Layout: TMediaChannelLayout;
begin
  SetLength(Bytes, ASamples * AChannels * 2);
  for I:=0 to ASamples - 1 do
  begin
    Value:=Round(8000 * Sin(I * 2 * Pi * 440 / ARate));
    for J:=0 to AChannels - 1 do
      Move(Value, Bytes[(I * AChannels + J) * 2], 2);
  end;
  Layout:=TMediaChannelLayout.Stereo;
  if AChannels = 1 then
    Layout:=TMediaChannelLayout.Mono;
  Result:=TMediaFrames.CopyAudio(Bytes, ASamples, ARate, msfS16, Layout, TMediaTime.Unknown);
end;

// Every picture yields one packet with its own time; decode times advance.
function EncodePictures(const AEncoder: IMediaEncoder; AWidth, AHeight, ACount: Integer; AStream: TStream): Integer;
var
  Packet: IMediaPacket;
  Seen: Array of Boolean;
  Bytes: TBytes;
  I: Integer;
  LastDecode: Int64;

  procedure Collect;
  begin
    while AEncoder.Receive(Packet) do
    begin
      if Packet.Size = 0 then
        Continue;
      Check(Packet.PresentationTicks.Known AND Packet.DecodeTicks.Known, AEncoder.EncoderName + ': packet times');
      if Result = 0 then
        Check(Packet.Keyframe, AEncoder.EncoderName + ': first packet is a keyframe')
      else
        Check(Packet.DecodeTicks.Value > LastDecode, AEncoder.EncoderName + ': decode order');
      LastDecode:=Packet.DecodeTicks.Value;
      I:=Integer(Packet.PresentationTicks.Value);
      Check((I >= 0) AND (I < ACount), AEncoder.EncoderName + ': presentation time ' + IntToStr(I));
      Check(NOT Seen[I], AEncoder.EncoderName + ': duplicate time ' + IntToStr(I));
      Seen[I]:=True;
      Bytes:=Packet.CopyBytes;
      if Assigned(AStream) then
        AStream.WriteBuffer(Bytes[0], Length(Bytes));
      Inc(Result);
    end;
  end;

var
  Index: Integer;
begin
  Result:=0;
  LastDecode:=0;
  SetLength(Seen, ACount);
  for Index:=0 to ACount - 1 do
  begin
    AEncoder.SubmitVideo(Picture(AWidth, AHeight, Index));
    Collect;
  end;
  AEncoder.Finish;
  Collect;
end;

procedure TestVideoCodecs;
const
  NAMES: Array[TMediaVideoCodec] of String = ('h264', 'hevc', 'av1', 'vp9', 'vp8', 'mpeg2video', 'mpeg4');
var
  Codec: TMediaVideoCodec;
  Settings: TMediaVideoEncoding;
  Encoder: IMediaEncoder;
  Count: Integer;
begin
  for Codec:=Low(TMediaVideoCodec) to High(TMediaVideoCodec) do
  begin
    Settings:=TMediaVideoEncoding.Create(Codec, 128, 96, TMediaRate.Create(25, 1));
    if NOT TMediaCapabilities.HasEncoder(Settings.EncoderName) then
    begin
      WriteLn('SKIPPED: ', Settings.EncoderName, ' (not in this runtime)');
      Continue;
    end;
    Encoder:=TMediaEncoder.CreateVideo(Codec, 128, 96, TMediaRate.Create(25, 1));
    Check((Encoder.Format.CodecName = NAMES[Codec]) AND (Encoder.Format.Kind = mkVideo) AND (Encoder.Format.Width = 128) AND
      (Encoder.Format.Height = 96) AND (Encoder.Format.FrameRate.Compare(TMediaRate.Create(25, 1)) = 0), NAMES[Codec] + ': track format');
    Count:=EncodePictures(Encoder, 128, 96, 30, nil);
    Check(Count = 30, NAMES[Codec] + ': packets ' + IntToStr(Count));
  end;
end;

procedure TCollector.Fill(const ADestination: TMediaPicturePlanes; AUserData: Pointer);
var
  I, Row: Integer;
  Value: Byte;
  Data: PByte;
begin
  if NOT Assigned(AUserData) then
    raise EAbort.Create('Abandon picture');
  Check((ADestination.Width = 128) AND (ADestination.Height = 96), 'Destination dimensions');
  for I:=0 to ADestination.Count - 1 do
  begin
    Value:=128;
    if I = 0 then
      Value:=24 + 8 * PInteger(AUserData)^;
    Data:=ADestination.Planes[I].Data;
    for Row:=0 to ADestination.Planes[I].Rows - 1 do
    begin
      FillChar(Data^, ADestination.Planes[I].RowBytes, Value);
      Inc(Data, ADestination.Planes[I].Stride);
    end;
  end;
end;

procedure TestPictures(ACodec: TMediaVideoCodec);
var
  Video: TMediaVideoEncoding;
  Encoder: IMediaPictureEncoder;
  Decoder: IMediaVideoDecoder;
  Packet: IMediaPacket;
  Writer: TCollector;
  Options: TMediaOptions;
  I, Sent, Received, Failures: Integer;
  Key, Reordered: Boolean;
  LastDTS: Int64;

  procedure ReadBack(AExpected: TMediaStepStatus);
  var
    Picture: IMediaPicture;
    Step: TMediaStepStatus;
  begin
    repeat
      Step:=Decoder.Receive(Picture);
      if Step <> mssOutput then
        Break;
      Check(Picture.PresentationTicks.Value = Received * 40 - 80, 'Signed presentation order');
      Check(Abs(Integer(PByte(Picture.Planes.Planes[0].Data)^) - (24 + 8 * Received)) <= 4, 'Retained picture was overwritten');
      Inc(Received);
    until False;
    Check(Step = AExpected, 'Picture decoder progress');
  end;

  procedure Collect;
  begin
    while Encoder.Receive(Packet) do
    begin
      Check((Packet.Size > 0) AND (Packet.DurationTicks = 40), 'Picture bytes and duration');
      Check(Packet.DecodeTicks.Value > LastDTS, 'Strict decode order');
      LastDTS:=Packet.DecodeTicks.Value;
      Reordered:=Reordered OR (Packet.PresentationTicks.Value <> Sent * 40 - 80);
      if (Packet.PresentationTicks.Value = 400) AND Packet.Keyframe then
        Key:=True;
      Check(Decoder.Submit(Packet), 'Picture packet refused after draining');
      Packet:=nil;
      Inc(Sent);
      ReadBack(mssNeedsInput);
    end;
  end;

begin
  Video:=TMediaVideoEncoding.Create(ACodec, 128, 96, TMediaRate.Create(25, 1));
  if NOT TMediaCapabilities.HasEncoder(Video.EncoderName) then
    Exit;
  Video.FrameRate:=TMediaRate.Create(300, 1);
  Video.ValidatePictureInput;
  try
    TMediaEncoder.CreateVideo(Video);
    Check(False, 'File-oriented validation allowed a rate above 240');
  except
    on E: EFFmpegMediaError do
      Check(E.Category = mecInvalidSettings, 'Expected rate validation');
  end;
  Video.FrameRate:=TMediaRate.Create(25, 1);
  Video.TimeBase:=TMediaRate.Create(1, 1000);
  Video.PixelFormat:=mpfYUV420P;
  Video.BFrames:=2;
  Video.Threads:=2;
  Video.KeyframeInterval:=60;
  if ACodec = mvcH264 then
  begin
    Video.Quality:=mvqBitRate;
    Video.BitRate:=300000;
    Video.PixelFormat:=mpfNV12;
    SetLength(Options, 3);
    Options[0]:=TMediaOption.Create(mosEncoder, 'maxrate', '450000');
    Options[1]:=TMediaOption.Create(mosEncoder, 'bufsize', '500000');
    Options[2]:=TMediaOption.Create(mosEncoder, 'x264-params', 'scenecut=0:b-adapt=0');
    Video.Options:=Options;
  end;
  Encoder:=TMediaEncoder.CreateVideoFrames(Video, mchInPackets, 8);
  Check((Encoder.InputFormat = Video.PixelFormat) AND (Encoder.ReorderDelay > 0), 'Picture layout and delay');
  Decoder:=TMediaDecoder.CreateVideo(Encoder.Format);
  Failures:=0;
  Received:=0;
  Sent:=0;
  LastDTS:=Low(Int64);
  Key:=False;
  Reordered:=False;
  Writer:=TCollector.Create;
  try
    try
      Encoder.SubmitPicture(Writer.Fill, nil, -80, 40);
    except
      on E: EAbort do
        Inc(Failures);
    end;
    for I:=0 to 23 do
    begin
      if I = 12 then
      begin
        Check(Encoder.ChangeRateLimits(350000, 490000, 570000) = (ACodec = mvcH264), 'Live rate limits');
        Encoder.RequestKeyframe;
      end;
      Encoder.SubmitPicture(Writer.Fill, @I, I * 40 - 80, 40);
      if I = 0 then
        try
          Encoder.SubmitPicture(Writer.Fill, @I, -80, 40);
        except
          on E: EFFmpegMediaError do
            Inc(Failures);
        end;
      // Exercise more than one queued packet as well as pull per picture.
      if I >= 16 then
        Collect;
    end;
    Encoder.Finish;
    Collect;
  finally
    Writer.Free;
  end;
  Decoder.Finish;
  ReadBack(mssEnd);
  Check((Sent = 24) AND (Received = 24) AND Reordered AND Key AND (Failures = 2), 'Direct picture order, keyframe, errors and drain');
end;

procedure TestAudioCodecs;
const
  NAMES: Array[TMediaAudioCodec] of String = ('aac', 'mp3', 'opus', 'vorbis', 'flac', 'pcm_s16le', 'ac3', 'eac3', 'mp2');
var
  Codec: TMediaAudioCodec;
  Settings: TMediaAudioEncoding;
  Encoder: IMediaEncoder;
  Packet: IMediaPacket;
  Ticks: Int64;
  Channels, I: Integer;
begin
  for Codec:=Low(TMediaAudioCodec) to High(TMediaAudioCodec) do
  begin
    Settings:=TMediaAudioEncoding.Create(Codec);
    if NOT TMediaCapabilities.HasEncoder(Settings.EncoderName) then
    begin
      WriteLn('SKIPPED: ', Settings.EncoderName, ' (not in this runtime)');
      Continue;
    end;
    for Channels:=1 to 2 do
    begin
      Encoder:=TMediaEncoder.CreateAudio(Codec, 48000, Channels);
      Check((Encoder.Format.CodecName = NAMES[Codec]) AND (Encoder.Format.SampleRate = 48000) AND (Encoder.Format.Channels = Channels),
        NAMES[Codec] + ': track format');
      // Input at another rate and channel count is converted.
      for I:=1 to 10 do
        Encoder.SubmitAudio(Tone(4410, 44100, 2));
      Encoder.Finish;
      Ticks:=0;
      while Encoder.Receive(Packet) do
        Inc(Ticks, Packet.DurationTicks);
      // Codecs add priming or fill up their last block.
      Check((Packet = nil) AND (Ticks >= 47900) AND (Ticks <= 48000 + 4096), NAMES[Codec] + ': encoded samples ' + IntToStr(Ticks));
    end;
  end;
end;

procedure TestAudioPlanes;
var
  Encoder: IMediaAudioEncoder;
  Input: TMediaAudioFormat;
  Planes: TMediaSoundPlanes;
  Track: IMediaTrackFormat;
  Packet: IMediaPacket;
  L, R: Array[0..1343] of Single;
  PCM: Array[0..35] of SmallInt;
  Data: TBytes;
  I, Count, Rejected: Integer;

  procedure Submit(ASamples: Integer; ATicks: Int64);
  begin
    Planes:=Input.Planes(ASamples);
    Planes.Planes[0]:=@L[0];
    Planes.Planes[1]:=@R[0];
    Encoder.SubmitAudioTicks(Planes, ATicks);
  end;

begin
  Encoder:=TMediaEncoder.CreateAudioFrames(TMediaAudioEncoding.Create(macPCM, 44100, 2));
  Input:=Encoder.InputFormat;
  Check((Input.SampleFormat = msfS16) AND NOT Input.Planar, 'Packed PCM input');
  Planes:=Input.Planes(18);
  Planes.Planes[0]:=@PCM[0];
  for I:=0 to High(PCM) do
    PCM[I]:=100 - I;
  Encoder.SubmitAudioTicks(Planes, -34);
  FillChar(PCM, SizeOf(PCM), 0);
  Encoder.SubmitAudioTicks(Planes, 128);
  Encoder.Finish;
  Check(Encoder.Receive(Packet) AND (Packet.PresentationTicks.Value = -34) AND (Packet.DurationTicks = 18), 'Negative PCM clock');
  Data:=Packet.CopyBytes;
  Check((Length(Data) = SizeOf(PCM)) AND (Data[0] = 100) AND (Data[70] = 65), 'PCM input released after submission');
  Check(Encoder.Receive(Packet) AND (Packet.PresentationTicks.Value = 128) AND NOT Encoder.Receive(Packet), 'PCM gap');

  if NOT TMediaCapabilities.HasEncoder('aac') then
    Exit;
  Encoder:=TMediaEncoder.CreateAudioFrames(TMediaAudioEncoding.Create(macAAC, 48000, 2));
  Input:=Encoder.InputFormat;
  Check((Input.SampleFormat = msfFloat32) AND Input.Planar AND (Encoder.FrameSamples = 1024) AND
    (Encoder.InitialPadding = 1024), 'Planar AAC input and priming');
  Track:=TMediaTrackFormats.Audio('aac', 48000, 2, Encoder.Format.TimeBase, Encoder.Format.CopyExtraData,
    Encoder.FrameSamples, Encoder.InitialPadding);
  Check(Track.CodecName = 'aac', 'External frame size and encoder delay');
  FillChar(L, SizeOf(L), 0);
  FillChar(R, SizeOf(R), 0);
  Submit(777, -96);
  Rejected:=0;
  for I:=0 to 6 do
    try
      case I of
        0: Submit(1, High(Int64));
        1: Submit(1, Low(Int64));
        2: Encoder.SubmitAudio(Tone(10, 48000, 2));
        3: TMediaTrackFormats.Audio('aac', 48000, 2, Track.TimeBase, nil, -1, 0);
        4: TMediaTrackFormats.Audio('aac', 48000, 2, Track.TimeBase, nil, 1024, -1);
        5: begin
          Planes.PlaneBytes:=0;
          Encoder.SubmitAudioTicks(Planes, 681);
        end;
        6: begin
          Planes:=Input.Planes(1);
          Planes.Planes[0]:=@L[0];
          Encoder.SubmitAudioTicks(Planes, 681);
        end;
      end;
    except
      on E: EFFmpegMediaError do
        Inc(Rejected);
    end;
  Check(Rejected = 7, 'Invalid audio descriptors and clock refused');
  Submit(1344, 681);
  Encoder.Finish;
  Count:=0;
  while Encoder.Receive(Packet) do
  begin
    Check((Packet.PresentationTicks.Value = -1120 + Count * 1024) AND
      (Packet.PresentationTicks.Value = Packet.DecodeTicks.Value), 'Exact AAC packet clock');
    if Count < 3 then
      Check(Packet.DurationTicks = 1024, 'Whole audio frame')
    else
      Check(Packet.DurationTicks = 73, 'Short final frame');
    Inc(Count);
  end;
  Check(Count = 4, 'Priming, two whole frames and a short frame');
end;

// Packets written one after another form a playable raw stream.
procedure TestRawStream(ADirectory: TMediaTestDirectory);
var
  Settings: TMediaVideoEncoding;
  Stream: TFileStream;
  Reader: IMediaReader;
  Sample: IMediaSample;
  Count: Integer;
begin
  Settings:=TMediaVideoEncoding.Create(mvcMPEG2, 128, 96, TMediaRate.Create(25, 1));
  if TMediaCapabilities.HasEncoder('libx264') then
    Settings:=TMediaVideoEncoding.Create(mvcH264, 128, 96, TMediaRate.Create(25, 1));
  Settings.KeyframeInterval:=10;
  Settings.BFrames:=2;
  Stream:=TFileStream.Create(ADirectory.FileName('raw.video'), fmCreate);
  try
    EncodePictures(TMediaEncoder.CreateVideo(Settings, mwtGenerate, mchInPackets), 128, 96, 30, Stream);
  finally
    Stream.Free;
  end;
  Reader:=TMediaReader.OpenFile(ADirectory.FileName('raw.video'), TMediaReaderSettings.Default);
  Count:=0;
  while Reader.ReadSample(Sample) = mrsSample do
  begin
    Check(Abs(Integer(Sample.CopyBytes[0]) - Count * 8) <= 8, 'Raw stream picture ' + IntToStr(Count));
    Inc(Count);
  end;
  Reader.Close;
  Check(Count = 30, 'Raw stream decodes completely: ' + IntToStr(Count));
end;

procedure TestStructure;
var
  Settings: TMediaVideoEncoding;
  Options: TMediaOptions;
  Encoder: IMediaEncoder;
  Packet: IMediaPacket;
  Reordered: Boolean;
  BFrames, I, Index: Integer;
  Last: Int64;
begin
  for BFrames:=0 to 1 do
  begin
    Settings:=TMediaVideoEncoding.Create(mvcMPEG2, 128, 96, TMediaRate.Create(25, 1));
    Settings.KeyframeInterval:=5;
    // Scene detection would add keyframes, because every pixel changes here.
    SetLength(Options, 1);
    Options[0]:=TMediaOption.Create(mosEncoder, 'sc_threshold', '1000000000');
    Settings.Options:=Options;
    Settings.BFrames:=MEDIA_NO_BFRAMES;
    if BFrames = 1 then
      Settings.BFrames:=2;
    Encoder:=TMediaEncoder.CreateVideo(Settings);
    for I:=0 to 19 do
      Encoder.SubmitVideo(Picture(128, 96, I));
    Encoder.Finish;
    Reordered:=False;
    Last:=0;
    Index:=0;
    while Encoder.Receive(Packet) do
    begin
      Reordered:=Reordered OR (Packet.PresentationTicks.Value < Last);
      Last:=Packet.PresentationTicks.Value;
      if BFrames = 0 then
        Check(Packet.Keyframe = (Index MOD 5 = 0), 'Keyframe interval at ' + IntToStr(Index));
      Inc(Index);
    end;
    Check(Reordered = (BFrames = 1), 'B-frame setting');
  end;
end;

procedure TestReader(const ASource: String);
var
  Reader: IMediaPacketReader;
  Packet: IMediaPacket;
  Copy: IMediaPacket;
  First, Second: TBytes;
  Video, Audio, Keyframes, Step: Integer;
  Origin: Double;
  LastDecode: Int64;
begin
  LastDecode:=0;
  Reader:=TMediaPacketReader.OpenFile(Fixture(ASource));
  Video:=0;
  Audio:=0;
  Keyframes:=0;
  while Reader.ReadPacket(Packet) = mrsSample do
  begin
    Check(Packet.Format = Reader.Formats[Packet.StreamIndex], 'Packets share their track format');
    if Packet.Format.Kind = mkAudio then
      Inc(Audio);
    if Packet.Format.Kind = mkVideo then
    begin
      Check(Packet.DecodeTicks.Known AND ((Video = 0) OR (Packet.DecodeTicks.Value > LastDecode)) AND
        (Packet.DecodeTicks.Value <= Packet.PresentationTicks.Value), ASource + ': decode time of picture ' + IntToStr(Video));
      LastDecode:=Packet.DecodeTicks.Value;
      Inc(Video);
      Inc(Keyframes, Ord(Packet.Keyframe));
      Copy:=TMediaPackets.Create(Packet.Format, Packet.CopyBytes, Packet.PresentationTicks, Packet.DecodeTicks, Packet.DurationTicks,
        Packet.Keyframe);
      First:=Packet.CopyBytes;
      Second:=Copy.CopyBytes;
      Check((Length(First) = Length(Second)) AND CompareMem(@First[0], @Second[0], Length(First)) AND
        (Copy.PresentationTime.Compare(Packet.PresentationTime) = 0) AND (Copy.Keyframe = Packet.Keyframe), 'Custom packet copy');
    end;
  end;
  Check((Video = 100) AND (Audio > 100) AND (Keyframes >= 2) AND (Keyframes < 100), ASource + ': packets');
  // Keyframes are one second apart.
  Origin:=Reader.Info.StartTime.Seconds;
  for Step:=0 to 7 do
  begin
    Reader.Seek(TMediaTime.FromSeconds(Step * 0.5 + 0.2));
    repeat
      Check(Reader.ReadPacket(Packet) = mrsSample, ASource + ': packet after seek');
    until Packet.Format.Kind = mkVideo;
    Check(Packet.Keyframe AND (Abs(Packet.PresentationTime.Seconds - Origin - Step DIV 2) < 0.1), ASource + ': seek to keyframe ' +
      IntToStr(Step) + ' landed at ' + IntToStr(Packet.PresentationTime.Microseconds));
  end;
  Reader.Close;
end;

procedure TestContract;
var
  Encoder: IMediaEncoder;
  Collector: TCollector;
  Sink: IMediaPacketSink;
  Packet: IMediaPacket;
  Format: IMediaTrackFormat;
  Stage, Failures: Integer;
begin
  Collector:=TCollector.Create;
  Sink:=Collector;
  Encoder:=TMediaEncoder.CreateVideo(mvcMPEG2, 128, 96, TMediaRate.Create(25, 1));
  Encoder.Sink:=Sink;
  Encoder.SubmitVideo(Picture(128, 96, 0));
  Encoder.SubmitVideo(Picture(128, 96, 1));
  Failures:=0;
  for Stage:=0 to 7 do
    try
      case Stage of
        // A rejected picture leaves the encoder usable.
        0: Encoder.SubmitVideo(Picture(64, 96, 2));
        1: Encoder.SubmitAudio(Tone(10, 48000, 1));
        2: Encoder.SubmitVideoAt(Picture(128, 96, 2), TMediaTime.FromSeconds(1), TMediaTime.FromSeconds(1));
        3: Encoder.Sink:=nil;
        4: TMediaEncoder.CreateVideo(TMediaVideoEncoding.Create(mvcVP8, 128, 96, TMediaRate.Create(25, 1), mebNVENC));
        5: TMediaEncoder.CreateAudio(macAAC).Finish;
        6: TMediaTrackFormats.Audio('h264', 48000, 2, TMediaRate.Create(1, 48000));
        7: TMediaTrackFormats.Video('no_such_codec', 16, 16, TMediaRate.Unknown, TMediaRate.Create(1, 90000));
      end;
    except
      on E: EFFmpegMediaError do
        Inc(Failures);
    end;
  Check(Failures = 8, 'Invalid use is rejected: ' + IntToStr(Failures));
  Encoder.SubmitVideo(Picture(128, 96, 2));
  Encoder.Finish;
  Check((Collector.Count = 3) AND Collector.Ended AND NOT Encoder.Receive(Packet), 'A sink receives every packet instead of the queue');
  Format:=TMediaTrackFormats.Other('dvb_subtitle', TMediaRate.Create(1, 90000));
  Check((Format.Kind = mkSubtitle) AND (Format.CodecName = 'dvb_subtitle'), 'Subtitle track format');
end;

procedure Run;
var
  Directory: TMediaTestDirectory;
begin
  Directory:=TMediaTestDirectory.Create;
  try
    TestVideoCodecs;
    TestPictures(mvcMPEG4);
    TestPictures(mvcH264);
    TestAudioCodecs;
    TestAudioPlanes;
    TestRawStream(Directory);
    TestStructure;
    TestReader('remux.mp4');
    TestReader('remux.mkv');
    TestReader('remux-open.ts');
    TestContract;
  finally
    Directory.Free;
  end;
  WriteLn('PASS: standalone encoders, packets, track formats and packet reader');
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
