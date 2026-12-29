program MediaSoundSmoke;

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
  libavcodec_packet,
  libavutil_frame,
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Decoder,
  TFFmpeg.Media.Encoder,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Interop,
  TFFmpeg.Media.Multiplexer,
  TFFmpeg.Media.Packets,
  TFFmpeg.Media.Reader,
  TFFmpeg.Media.Transform,
  TFFmpeg.Media.Writer,
  MediaTestSupport;

const
  FREQUENCY = 440;

type
  TSounds = Array of IMediaSound;

var
  Directory: TMediaTestDirectory;

procedure Check(ACondition: Boolean; const AMessage: String);
begin
  if NOT ACondition then
    raise Exception.Create(AMessage);
end;

function SameBytes(const ALeft, ARight: TBytes): Boolean;
begin
  Result:=(Length(ALeft) = Length(ARight)) AND ((Length(ALeft) = 0) OR CompareMem(@ALeft[0], @ARight[0], Length(ALeft)));
end;

// A sine that tells its own time; every channel has the same.
function Tone(AFirst, ACount, ARate, AChannels: Integer; const ATime: TMediaTime): IMediaAudioBuffer;
var
  Bytes: TBytes;
  Layout: TMediaChannelLayout;
  I, J: Integer;
begin
  Bytes:=nil;
  SetLength(Bytes, ACount * AChannels * 2);
  for I:=0 to ACount - 1 do
    for J:=0 to AChannels - 1 do
      PSmallInt(@Bytes[(I * AChannels + J) * 2])^:=Round(16000 * Sin(2 * Pi * FREQUENCY * (AFirst + I) / ARate));
  Layout:=TMediaChannelLayout.Stereo;
  if AChannels = 1 then
    Layout:=TMediaChannelLayout.Mono;
  Result:=TMediaFrames.CopyAudio(Bytes, ACount, ARate, msfS16, Layout, ATime, 4);
end;

function At(ASample, ARate: Int64): TMediaTime;
begin
  Result:=TMediaTime.FromTicks(ASample, TMediaRate.Create(1, ARate));
end;

procedure Take(const AConverter: IMediaAudioConverter; AExpected: TMediaStepStatus; var ASounds: TSounds);
var
  Sound: IMediaSound;
  Status: TMediaStepStatus;
begin
  repeat
    Status:=AConverter.Receive(Sound);
    Check(Assigned(Sound) = (Status = mssOutput), 'Sound and status disagree');
    if Status <> mssOutput then
      Break;
    SetLength(ASounds, Length(ASounds) + 1);
    ASounds[High(ASounds)]:=Sound;
  until False;
  Check(Status = AExpected, 'Unexpected step status');
end;

procedure Feed(const AConverter: IMediaAudioConverter; const ABuffer: IMediaAudioBuffer; var ASounds: TSounds);
begin
  if NOT AConverter.Submit(ABuffer) then
  begin
    Take(AConverter, mssNeedsInput, ASounds);
    Check(AConverter.Submit(ABuffer), 'An empty converter refused sound');
  end;
end;

function Total(const ASounds: TSounds): Int64;
var
  I: Integer;
begin
  Result:=0;
  for I:=0 to High(ASounds) do
    Inc(Result, ASounds[I].SampleCount);
end;

// Follows the ticks without a hole and compares the wave with the time they tell.
procedure CheckWave(const ASounds: TSounds; ARate, AFirst: Int64; const AName: String);
var
  Planes: TMediaSoundPlanes;
  Next: Int64;
  Value, Expected, Worst: Double;
  I, J, Step: Integer;
begin
  Next:=AFirst;
  Worst:=0;
  for I:=0 to High(ASounds) do
  begin
    Check((ASounds[I].TimeBase.Denominator = ARate) AND (ASounds[I].SampleRate = ARate), 'Wrong rate, ' + AName);
    Check(ASounds[I].PresentationTicks.Value = Next, Format('Time %d instead of %d at buffer %d, %s', [ASounds[I].PresentationTicks.Value, Next, I, AName]));
    Check(ASounds[I].Timestamp.Microseconds = At(Next, ARate).Microseconds, 'Ticks and time disagree, ' + AName);
    Planes:=ASounds[I].Planes;
    Check(Planes.SampleFormat = msfFloat32, 'Wrong samples, ' + AName);
    Step:=1;
    if NOT Planes.Planar then
      Step:=Planes.Channels;
    for J:=0 to Planes.SampleCount - 1 do
    begin
      // The resampler's filter has no neighbours at both ends.
      if ((I = 0) AND (J < 64)) OR ((I = High(ASounds)) AND (J >= Planes.SampleCount - 64)) then
        Continue;
      Value:=PSingle(PByte(Planes.Planes[Planes.Count - 1]) + J * Step * SizeOf(Single))^;
      Expected:=16000 / 32768 * Sin(2 * Pi * FREQUENCY * (Next + J) / ARate);
      Worst:=Max(Worst, Abs(Value - Expected));
    end;
    Inc(Next, Planes.SampleCount);
  end;
  // One sample beside at 48 kHz would be 0.028.
  Check(Worst < 0.004, Format('The wave is off by %.4f, %s', [Worst, AName]));
end;

procedure CheckResampling;
const
  RATES: Array[0..4] of Integer = (44100, 48000, 32000, 96000, 8000);
var
  Settings: TMediaAudioConverterSettings;
  Converter: IMediaAudioConverter;
  Sounds: TSounds;
  Rate, Pass, Position, Count, I: Integer;
  Name: String;
  Time: TMediaTime;
begin
  for Rate:=0 to High(RATES) do
    for Pass:=0 to 3 do
    begin
      Name:=Format('%d Hz, pass %d', [RATES[Rate], Pass]);
      Settings:=TMediaAudioConverterSettings.Create(msfFloat32, 48000);
      Settings.Planar:=Odd(Pass);
      if Pass >= 2 then
        Settings.BlockSamples:=1024;
      Converter:=TMediaTransform.CreateAudio(Settings);
      Sounds:=nil;
      Position:=0;
      while Position < RATES[Rate] * 2 do
      begin
        Count:=Min(1152, RATES[Rate] * 2 - Position);
        // Rounded to milliseconds, as Matroska does.
        Time:=TMediaTime.FromMicroseconds((At(Position, RATES[Rate]).Microseconds + 500) DIV 1000 * 1000);
        Feed(Converter, Tone(Position, Count, RATES[Rate], 2, Time), Sounds);
        Inc(Position, Count);
      end;
      Converter.Finish;
      Take(Converter, mssEnd, Sounds);
      Check(Abs(Total(Sounds) - 96000) <= 1, Format('%d instead of 96000 samples, %s', [Total(Sounds), Name]));
      CheckWave(Sounds, 48000, 0, Name);
      for I:=0 to High(Sounds) do
      begin
        Check((Sounds[I].Planar = Odd(Pass)) AND NOT Sounds[I].FollowsGap AND NOT Sounds[I].FormatChanged AND (Sounds[I].StreamIndex = 4), 'Wrong marks, ' + Name);
        if Pass >= 2 then
          Check((Sounds[I].SampleCount = 1024) OR (I = High(Sounds)), 'Unequal blocks, ' + Name);
      end;
    end;
end;

procedure CheckJumps;
var
  Settings: TMediaAudioConverterSettings;
  Converter: IMediaAudioConverter;
  Sounds, Before, After: TSounds;
  I, Gap: Integer;
  Refused: Boolean;
begin
  Settings:=TMediaAudioConverterSettings.Create(msfFloat32, 48000);
  Settings.BlockSamples:=1000;
  Converter:=TMediaTransform.CreateAudio(Settings);
  Sounds:=nil;
  for I:=0 to 9 do
    Feed(Converter, Tone(I * 4410, 4410, 44100, 1, At(I * 4410, 44100)), Sounds);
  // Half a second is missing.
  for I:=15 to 24 do
    Feed(Converter, Tone(I * 4410, 4410, 44100, 1, At(I * 4410, 44100)), Sounds);
  Converter.Finish;
  Take(Converter, mssEnd, Sounds);
  Gap:=-1;
  for I:=0 to High(Sounds) do
    if Sounds[I].FollowsGap then
    begin
      Check(Gap < 0, 'A second jump appeared');
      Gap:=I;
    end;
  Check(Gap > 0, 'The jump was not marked');
  Before:=Copy(Sounds, 0, Gap);
  After:=Copy(Sounds, Gap, Length(Sounds));
  Check((Abs(Total(Before) - 48000) <= 1) AND (Abs(Total(After) - 48000) <= 1), Format('%d and %d samples around a jump', [Total(Before), Total(After)]));
  CheckWave(Before, 48000, 0, 'before a jump');
  CheckWave(After, 48000, 72000, 'after a jump');

  // Another input rate continues the same timeline.
  Converter.Reset;
  Sounds:=nil;
  for I:=0 to 9 do
    Feed(Converter, Tone(I * 4410, 4410, 44100, 1, At(I * 4410, 44100)), Sounds);
  for I:=0 to 9 do
    Feed(Converter, Tone(32000 + I * 3200, 3200, 32000, 2, At(32000 + I * 3200, 32000)), Sounds);
  Converter.Finish;
  Take(Converter, mssEnd, Sounds);
  Check(Abs(Total(Sounds) - 96000) <= 2, 'Samples were lost at a format change');
  for I:=0 to High(Sounds) do
    Check(NOT Sounds[I].FollowsGap, 'A format change is no jump');

  // Times that start late count back to what is already held.
  Converter.Reset;
  Sounds:=nil;
  Feed(Converter, Tone(0, 700, 48000, 1, TMediaTime.Unknown), Sounds);
  Feed(Converter, Tone(700, 700, 48000, 1, At(700, 48000)), Sounds);
  Converter.Finish;
  Take(Converter, mssEnd, Sounds);
  Check((Length(Sounds) = 2) AND (Sounds[0].PresentationTicks.Value = 0) AND (Sounds[1].PresentationTicks.Value = 1000), 'Late times are wrong');

  Refused:=False;
  try
    Converter.Submit(Tone(0, 10, 48000, 1, TMediaTime.Unknown));
  except
    on E: EFFmpegMediaError do
      Refused:=E.Category = mecInvalidState;
  end;
  Check(Refused, 'A finished converter took sound');
end;

function ConvertOne(const ABuffer: IMediaAudioBuffer; const ASettings: TMediaAudioConverterSettings): IMediaSound;
var
  Converter: IMediaAudioConverter;
begin
  Converter:=TMediaTransform.CreateAudio(ASettings);
  Check(Converter.Submit(ABuffer), 'A new converter refused sound');
  Check(Converter.Receive(Result) = mssOutput, 'No sound');
end;

procedure CheckFormats;
var
  Settings: TMediaAudioConverterSettings;
  Source, Other: IMediaSound;
  Format: TMediaSampleFormat;
  Planar, Refused: Boolean;
  Planes: TMediaSoundPlanes;
  Bytes: TBytes;
  Native: PAVFrame;
  I: Integer;
begin
  // Different channels, so that a mistake in their order shows.
  SetLength(Bytes, 500 * 4);
  for I:=0 to 499 do
  begin
    PSmallInt(@Bytes[I * 4])^:=I * 37;
    PSmallInt(@Bytes[I * 4 + 2])^:=-I * 11;
  end;
  Source:=TMediaFrames.Sound(TMediaFrames.CopyAudio(Bytes, 500, 48000, msfS16, TMediaChannelLayout.Stereo, At(5, 48000)));
  Check(SameBytes(Source.CopyBytes, Bytes) AND (Source.Duration.Microseconds = At(500, 48000).Microseconds), 'A copy changed');
  for Format:=msfS16 to High(TMediaSampleFormat) do
    for Planar:=False to True do
    begin
      if Format = msfU8 then
        Continue;
      Settings:=TMediaAudioConverterSettings.Create(Format);
      Settings.Planar:=Planar;
      Other:=ConvertOne(Source, Settings);
      Planes:=Other.Planes;
      Check((Other.SampleFormat = Format) AND (Planes.Planar = Planar) AND (Planes.Count = 1 + Ord(Planar)) AND (Other.ChannelLayout.Name = 'stereo'), 'Wrong layout');
      Check(Length(Other.CopyBytes) = Planes.PlaneBytes * Planes.Count, 'Wrong plane size');
      if Planar AND (Format = msfS16) then
        Check((PSmallInt(PByte(Planes.Planes[0]) + 200)^ = 3700) AND (PSmallInt(PByte(Planes.Planes[1]) + 200)^ = -1100), 'Channels are mixed up');
      Check(SameBytes(ConvertOne(Other, TMediaAudioConverterSettings.Create(msfS16)).CopyBytes, Bytes), 'Samples changed on the way there and back');
      if Format = msfS16 then
        Check(SameBytes(Other.CopyBytes, Bytes), 'CopyBytes does not pack planar samples');
    end;

  // Nothing to do means no copy.
  Other:=ConvertOne(Source, TMediaAudioConverterSettings.Create(msfS16));
  Check((Other.Planes.Planes[0] = Source.Planes.Planes[0]) AND (Other.PresentationTicks.Value = 5), 'Fitting sound was copied');

  Other:=ConvertOne(Tone(0, 1000, 48000, 1, TMediaTime.Unknown), TMediaAudioConverterSettings.Create(msfS16, 0, 2));
  Check((Other.ChannelLayout.Name = 'stereo') AND (Length(Other.CopyBytes) = 4000) AND NOT Other.PresentationTicks.Known, 'Mono did not become stereo');
  SetLength(Bytes, 100 * 6);
  Refused:=False;
  try
    ConvertOne(TMediaFrames.CopyAudio(Bytes, 100, 48000, msfS16, TMediaChannelLayout.Discrete(3), TMediaTime.Unknown), TMediaAudioConverterSettings.Create(msfS16, 0, 2));
  except
    on E: EFFmpegMediaError do
      Refused:=E.Category = mecUnsupported;
  end;
  Check(Refused, 'Channels without positions were mixed');

  Native:=TMediaInterop.ReferenceSound(Source);
  Check((Pointer(Native.data[0]) = Source.Planes.Planes[0]) AND (Native.nb_samples = 500), 'A native reference copied the samples');
  Other:=TMediaInterop.ShareSound(Native, Source.TimeBase, 2);
  av_frame_free(@Native);
  Check(SameBytes(Other.CopyBytes, Source.CopyBytes) AND (Other.Timestamp.Microseconds = Source.Timestamp.Microseconds) AND (Other.StreamIndex = 2), 'Shared sound changed');

  Native:=TMediaInterop.ReferenceSound(Source);
  try
    Refused:=False;
    try
      Other:=TMediaInterop.AdoptSound(Native, TMediaOptionalInt64.Unknown, TMediaRate.Unknown);
    except
      on E: EFFmpegMediaError do
        Refused:=E.Category = mecInvalidSettings;
    end;
    Check(Refused AND Assigned(Native), 'Invalid time base took the frame');
    Native.duration:=Native.nb_samples;
    Other:=TMediaInterop.AdoptSound(Native, TMediaOptionalInt64.Create(-37), TMediaRate.Create(1, Source.SampleRate), 3);
    Check(NOT Assigned(Native) AND (Other.Planes.Planes[0] = Source.Planes.Planes[0]), 'Adoption did not transfer the frame');
    Check((Other.StreamIndex = 3) AND (Other.PresentationTicks.Value = -37) AND (TMediaFrames.ReportedDurationTicks(Other) = 500),
      'Adopted sound lost its timing');
  finally
    av_frame_free(@Native);
  end;
end;

// Encodes, stores, decodes from packets and compares with the reader.
procedure CheckDecoder(const AEncoder: String; ALossless: Boolean);
var
  Encoding: TMediaAudioEncoding;
  Encoder: IMediaEncoder;
  Mux: IMediaMultiplexer;
  Settings: TMediaMultiplexerSettings;
  Filename: String;
  Planar: TMediaAudioConverterSettings;
  Packets: IMediaPacketReader;
  Packet: IMediaPacket;
  Decoder: IMediaAudioDecoder;
  Sound: IMediaSound;
  Reader: IMediaReader;
  ReaderSettings: TMediaReaderSettings;
  Sample: IMediaSample;
  Source, Decoded, Reference: TBytes;
  Buffer: IMediaAudioBuffer;
  I: Integer;
  Status: TMediaStepStatus;

  procedure Append(var ABytes: TBytes; const AMore: TBytes);
  var
    Size: Integer;
  begin
    Size:=Length(ABytes);
    SetLength(ABytes, Size + Length(AMore));
    Move(AMore[0], ABytes[Size], Length(AMore));
  end;

begin
  Filename:=Directory.FileName(AEncoder + '.mkv');
  Encoding:=TMediaAudioEncoding.Create(macAAC, 48000, 2);
  Encoding.EncoderName:=AEncoder;
  Encoder:=TMediaEncoder.CreateAudio(Encoding);
  Settings:=TMediaMultiplexerSettings.Create(mcfMatroska);
  Mux:=TMediaMultiplexer.CreateFile(Filename, Settings);
  Mux.AddTrack(Encoder);
  Planar:=TMediaAudioConverterSettings.Create(msfS16);
  Planar.Planar:=True;
  Source:=nil;
  for I:=0 to 49 do
  begin
    Buffer:=Tone(I * 1000, 1000, 48000, 2, At(I * 1000, 48000));
    Append(Source, Buffer.CopyBytes);
    // The encoder takes planar sound as well.
    if Odd(I) then
      Buffer:=ConvertOne(Buffer, Planar);
    Encoder.SubmitAudio(Buffer);
  end;
  Encoder.Finish;
  Mux.Finish;

  Packets:=TMediaPacketReader.OpenFile(Filename);
  Decoder:=TMediaDecoder.CreateAudio(Packets.Formats[0]);
  Decoded:=nil;
  repeat
    Status:=Decoder.Receive(Sound);
    if Status = mssOutput then
    begin
      if Length(Decoded) = 0 then
        Check(Sound.Timestamp.Valid, 'The first sound has no time');
      if Sound.SampleFormat <> msfS16 then
        Sound:=ConvertOne(Sound, TMediaAudioConverterSettings.Create(msfS16));
      Append(Decoded, Sound.CopyBytes);
    end;
    if Status = mssNeedsInput then
      if Packets.ReadPacket(Packet) = mrsSample then
        Check(Decoder.Submit(Packet), 'A decoder that needs input refused it')
      else
        Decoder.Finish;
  until Status = mssEnd;
  if ALossless then
    Check(SameBytes(Decoded, Source), AEncoder + ' changed the samples');

  ReaderSettings:=TMediaReaderSettings.Default;
  Reader:=TMediaReader.OpenFile(Filename, ReaderSettings);
  Reference:=nil;
  while Reader.ReadSample(Sample) = mrsSample do
    Append(Reference, Sample.CopyBytes);
  Check((Length(Decoded) > 180000) AND SameBytes(Decoded, Reference), AEncoder + ' decodes differently from the reader');
end;

// Matroska files with several frames to a block count them in rounded steps, so that
// the times fall behind and catch up again. Losing a frame remains an error.
procedure CheckRoundedTimes(AShift: Integer; AAccepted: Boolean);
var
  Mux: IMediaMultiplexer;
  Track: IMediaTrack;
  Packets: IMediaPacketReader;
  Packet: IMediaPacket;
  Native: PAVPacket;
  Reader: IMediaReader;
  Sample: IMediaSample;
  Filename: String;
  Count: Int64;
  I: Integer;
  Accepted: Boolean;
begin
  Filename:=Directory.FileName('rounded' + IntToStr(AShift) + '.mkv');
  Packets:=TMediaPacketReader.OpenFile(Directory.FileName('mp2.mkv'));
  Mux:=TMediaMultiplexer.CreateFile(Filename, TMediaMultiplexerSettings.Create(mcfMatroska));
  Track:=Mux.AddTrack(Packets.Formats[0]);
  I:=0;
  while Packets.ReadPacket(Packet) = mrsSample do
  begin
    Native:=TMediaInterop.ReferencePacket(Packet);
    Dec(Native.pts, I MOD 8 * AShift);
    Native.dts:=Native.pts;
    Track.SubmitPacket(TMediaInterop.SharePacket(Native, Packet.Format));
    av_packet_free(@Native);
    Inc(I);
  end;
  Mux.Finish;
  Reader:=TMediaReader.OpenFile(Filename, TMediaReaderSettings.Default);
  Count:=0;
  Accepted:=True;
  try
    while Reader.ReadSample(Sample) = mrsSample do
      Inc(Count, (Sample AS IMediaAudioBuffer).SampleCount);
  except
    on E: EFFmpegMediaError do
    begin
      Check(E.Category = mecUnsupported, 'Wrong error for a gap');
      Accepted:=False;
    end;
  end;
  Check(Accepted = AAccepted, Format('Times that are off by %d ms: accepted %s', [AShift * 7, BoolToStr(Accepted, True)]));
  if AAccepted then
    Check((Count = Int64(I) * 1152) OR (Count = Int64(I) * 1152 - 481), Format('%d samples of %d packets', [Count, I]));
end;

begin
  try
    Directory:=TMediaTestDirectory.Create;
    try
      CheckResampling;
      CheckJumps;
      CheckFormats;
      CheckDecoder('pcm_s16le', True);
      CheckDecoder('mp2', False);
      CheckRoundedTimes(1, True);
      CheckRoundedTimes(2, False);
    finally
      Directory.Free;
    end;
    WriteLn('PASS: sound decodes, converts and keeps its time step by step');
  except
    on E: Exception do
    begin
      WriteLn('FAIL: ', E.ClassName, ': ', E.Message);
      ExitCode:=1;
    end;
  end;
end.
