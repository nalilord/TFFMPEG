program MediaFileCheck;

{$APPTYPE CONSOLE}

// Runs files of the caller's choice through the step-by-step blocks and through the
// reader, and compares every picture and sample of both. The files are only read.
// Usage: MediaFileCheck <seconds to compare> <file>...
// Zero seconds follow the times of the sound through the whole file instead.

uses
  Winapi.Windows,
  Winapi.PsAPI,
  System.SysUtils,
  System.Math,
  System.Diagnostics,
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Decoder,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Packets,
  TFFmpeg.Media.Reader,
  TFFmpeg.Media.Transform;

type
  TPictureMark = record
    Hash: UInt64;
    Time: Int64;
  end;

  TOutcome = record
    Pictures: Array of TPictureMark;
    Sound: TBytes;
    SoundSize: Integer;
    SoundStart: Int64;
    PictureCount: Integer;
    Jumps: Integer;
    Milliseconds: Double;
    Description: String;
  end;

function HashPicture(const APicture: IMediaPicture): UInt64;
var
  Planes: TMediaPicturePlanes;
  I, Y, X: Integer;
  Row: PByte;
begin
  Planes:=APicture.Planes;
  Result:=UInt64($CBF29CE484222325);
{$OVERFLOWCHECKS OFF}
  for I:=0 to Planes.Count - 1 do
    for Y:=0 to Planes.Planes[I].Rows - 1 do
    begin
      Row:=PByte(Planes.Planes[I].Data) + NativeInt(Y) * Planes.Planes[I].Stride;
      for X:=0 to Planes.Planes[I].RowBytes DIV 8 - 1 do
        Result:=((Result XOR PUInt64(Row + X * 8)^) * UInt64($100000001B3)) XOR (Result SHR 29);
      for X:=Planes.Planes[I].RowBytes DIV 8 * 8 to Planes.Planes[I].RowBytes - 1 do
        Result:=(Result XOR Row[X]) * UInt64($100000001B3);
    end;
end;

procedure AddPicture(var AOutcome: TOutcome; const APicture: IMediaPicture; ACompare: Boolean);
begin
  if AOutcome.PictureCount = 0 then
    AOutcome.Description:=Format('%dx%d %s', [APicture.Width, APicture.Height, APicture.FormatName]);
  if ACompare then
  begin
    SetLength(AOutcome.Pictures, AOutcome.PictureCount + 1);
    AOutcome.Pictures[AOutcome.PictureCount].Hash:=HashPicture(APicture);
    AOutcome.Pictures[AOutcome.PictureCount].Time:=APicture.Timestamp.Microseconds;
  end;
  Inc(AOutcome.PictureCount);
end;

procedure AddSound(var AOutcome: TOutcome; const ABuffer: IMediaSound; ACompare: Boolean);
var
  Planes: TMediaSoundPlanes;
begin
  if AOutcome.SoundSize = 0 then
    AOutcome.SoundStart:=ABuffer.Timestamp.Microseconds;
  if ABuffer.FollowsGap then
    Inc(AOutcome.Jumps);
  Planes:=ABuffer.Planes;
  if ACompare then
  begin
    if AOutcome.SoundSize + Planes.PlaneBytes > Length(AOutcome.Sound) then
      SetLength(AOutcome.Sound, (AOutcome.SoundSize + Planes.PlaneBytes) * 2);
    Move(Planes.Planes[0]^, AOutcome.Sound[AOutcome.SoundSize], Planes.PlaneBytes);
  end;
  Inc(AOutcome.SoundSize, Planes.PlaneBytes);
end;

function FirstTrack(const AInfo: TMediaInfo; AKind: TMediaKind): Integer;
var
  I: Integer;
begin
  for I:=0 to High(AInfo.Streams) do
    if (AInfo.Streams[I].Kind = AKind) AND NOT AInfo.Streams[I].AttachedArt then
      Exit(AInfo.Streams[I].Index);
  Result:=-1;
end;

function RunBlocks(const AFilename: String; ASeconds: Double; ACompare: Boolean): TOutcome;
var
  Packets: IMediaPacketReader;
  Packet: IMediaPacket;
  Video: IMediaVideoDecoder;
  Audio: IMediaAudioDecoder;
  Converter: IMediaAudioConverter;
  VideoTrack, AudioTrack: Integer;
  Watch: TStopwatch;
  First, Time: TMediaTime;

  procedure DrainVideo;
  var
    Picture: IMediaPicture;
  begin
    while Video.Receive(Picture) = mssOutput do
      AddPicture(Result, Picture, ACompare);
  end;

  procedure DrainAudio;
  var
    Sound, Converted: IMediaSound;
  begin
    while Audio.Receive(Sound) = mssOutput do
    begin
      if NOT Converter.Submit(Sound) then
        raise Exception.Create('The converter was not empty');
      while Converter.Receive(Converted) = mssOutput do
        AddSound(Result, Converted, ACompare);
    end;
  end;

begin
  Result:=Default(TOutcome);
  Packets:=TMediaPacketReader.OpenFile(AFilename);
  VideoTrack:=FirstTrack(Packets.Info, mkVideo);
  AudioTrack:=FirstTrack(Packets.Info, mkAudio);
  if VideoTrack >= 0 then
    Video:=TMediaDecoder.CreateVideo(Packets.Formats[VideoTrack]);
  if AudioTrack >= 0 then
    Audio:=TMediaDecoder.CreateAudio(Packets.Formats[AudioTrack]);
  Converter:=TMediaTransform.CreateAudio(msfFloat32, 48000, 2);
  First:=TMediaTime.Unknown;
  Watch:=TStopwatch.StartNew;
  while Packets.ReadPacket(Packet) = mrsSample do
  begin
    Time:=Packet.DecodeTime;
    if NOT First.Valid then
      First:=Time;
    if Time.Valid AND (Time.Subtract(First).Microseconds > ASeconds * 1E6) then
      Break;
    if Packet.StreamIndex = VideoTrack then
    begin
      while NOT Video.Submit(Packet) do
        DrainVideo;
      DrainVideo;
    end else
    if Packet.StreamIndex = AudioTrack then
    begin
      while NOT Audio.Submit(Packet) do
        DrainAudio;
      DrainAudio;
    end;
  end;
  if Assigned(Video) then
  begin
    Video.Finish;
    DrainVideo;
  end;
  if Assigned(Audio) then
  begin
    Audio.Finish;
    DrainAudio;
  end;
  Result.Milliseconds:=Watch.Elapsed.TotalMilliseconds;
end;

function RunReader(const AFilename: String; ASeconds: Double; ACompare: Boolean; AFormat: TMediaPixelFormat): TOutcome;
var
  Settings: TMediaReaderSettings;
  Reader: IMediaReader;
  Sample: IMediaSample;
  Watch: TStopwatch;
begin
  Result:=Default(TOutcome);
  Settings:=TMediaReaderSettings.Default;
  Settings.PixelFormat:=AFormat;
  Settings.SampleFormat:=msfFloat32;
  Settings.SampleRate:=48000;
  Settings.Channels:=2;
  Reader:=TMediaReader.OpenFile(AFilename, Settings);
  Watch:=TStopwatch.StartNew;
  while Reader.ReadSample(Sample) = mrsSample do
  begin
    if Sample.Timestamp.Valid AND (Sample.Timestamp.Microseconds > ASeconds * 1E6) then
      Break;
    if Sample.Kind = mkVideo then
      AddPicture(Result, TMediaFrames.Picture(Sample AS IMediaVideoFrame), ACompare)
    else
      AddSound(Result, TMediaFrames.Sound(Sample AS IMediaAudioBuffer), ACompare);
  end;
  Result.Milliseconds:=Watch.Elapsed.TotalMilliseconds;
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

procedure CheckFile(const AFilename: String; ASeconds: Double);
var
  Blocks, Reader, Timed: TOutcome;
  I, Count, Different, Late: Integer;
  Offset: Int64;
begin
  WriteLn('== ', ExtractFileName(AFilename));
  Blocks:=RunBlocks(AFilename, ASeconds, True);
  WriteLn(Format('   blocks: %d pictures %s, %.2f s of sound, %d jumps', [Blocks.PictureCount, Blocks.Description, Blocks.SoundSize / 384000, Blocks.Jumps]));
  Reader:=RunReader(AFilename, ASeconds, True, mpfNative);
  WriteLn(Format('   reader: %d pictures %s, %.2f s of sound', [Reader.PictureCount, Reader.Description, Reader.SoundSize / 384000]));
  Count:=Min(Blocks.PictureCount, Reader.PictureCount);
  Different:=0;
  Late:=0;
  Offset:=0;
  if Count > 0 then
    Offset:=Blocks.Pictures[0].Time - Reader.Pictures[0].Time;
  for I:=0 to Count - 1 do
  begin
    Inc(Different, Ord(Blocks.Pictures[I].Hash <> Reader.Pictures[I].Hash));
    Inc(Late, Ord(Abs(Blocks.Pictures[I].Time - Reader.Pictures[I].Time - Offset) > 2));
  end;
  WriteLn(Format('   %d pictures compared: %d differ, %d have another time', [Count, Different, Late]));
  if (Different > 0) OR (Late > 0) then
    ExitCode:=1;
  Count:=Min(Blocks.SoundSize, Reader.SoundSize);
  if Count > 0 then
  begin
    I:=0;
    while (I < Count) AND (Blocks.Sound[I] = Reader.Sound[I]) do
      Inc(I);
    if I = Count then
      WriteLn(Format('   %.2f s of sound compared: equal', [Count / 384000]))
    else
    begin
      WriteLn(Format('   sound differs from %.4f s on', [I / 384000]));
      ExitCode:=1;
    end;
    if Blocks.PictureCount > 0 then
      WriteLn(Format('   sound starts %.3f ms after the picture; reader: %.3f ms', [(Blocks.SoundStart - Blocks.Pictures[0].Time) / 1000,
        (Reader.SoundStart - Reader.Pictures[0].Time) / 1000]));
  end;
  Blocks:=Default(TOutcome);
  Reader:=Default(TOutcome);
  Timed:=RunBlocks(AFilename, ASeconds, False);
  if Timed.PictureCount > 0 then
  begin
    Write(Format('   ms per picture: blocks %.2f', [Timed.Milliseconds / Timed.PictureCount]));
    Timed:=RunReader(AFilename, ASeconds, False, mpfNative);
    Write(Format(', reader %.2f', [Timed.Milliseconds / Timed.PictureCount]));
    Timed:=RunReader(AFilename, ASeconds, False, mpfBGRA32);
    Write(Format(', reader BGRA %.2f', [Timed.Milliseconds / Timed.PictureCount]));
    WriteLn(Format('; %.0f MB private', [PrivateMegabytes]));
  end;
end;

procedure FollowSound(const AFilename: String);
var
  Settings: TMediaReaderSettings;
  Reader: IMediaReader;
  Sample: IMediaSample;
  Packets: IMediaPacketReader;
  Packet: IMediaPacket;
  Decoder: IMediaAudioDecoder;
  Converter: IMediaAudioConverter;
  Sound: IMediaSound;
  Track, Jumps: Integer;
  Samples: Int64;
  First, Last: TMediaTime;
  Watch: TStopwatch;

  procedure Drain;
  begin
    while Decoder.Receive(Sound) = mssOutput do
    begin
      Converter.Submit(Sound);
      while Converter.Receive(Sound) = mssOutput do
      begin
        Inc(Samples, Sound.SampleCount);
        Inc(Jumps, Ord(Sound.FollowsGap));
        if NOT First.Valid then
          First:=Sound.Timestamp;
        Last:=Sound.Timestamp.Add(Sound.Duration);
      end;
    end;
  end;

begin
  WriteLn('== ', ExtractFileName(AFilename));
  Packets:=TMediaPacketReader.OpenFile(AFilename);
  Track:=FirstTrack(Packets.Info, mkAudio);
  Decoder:=TMediaDecoder.CreateAudio(Packets.Formats[Track]);
  Converter:=TMediaTransform.CreateAudio(msfS16, 48000, 2);
  First:=TMediaTime.Unknown;
  Samples:=0;
  Jumps:=0;
  Watch:=TStopwatch.StartNew;
  while Packets.ReadPacket(Packet) = mrsSample do
    if Packet.StreamIndex = Track then
    begin
      Decoder.Submit(Packet);
      Drain;
    end;
  Decoder.Finish;
  Drain;
  WriteLn(Format('   blocks: %.3f s of samples over %.3f s, %d jumps, took %.1f s', [Samples / 48000, Last.Subtract(First).Seconds, Jumps, Watch.Elapsed.TotalSeconds]));

  Settings:=TMediaReaderSettings.Default;
  Settings.VideoStreamIndex:=-2;
  Settings.SampleRate:=48000;
  Settings.Channels:=2;
  Samples:=0;
  Watch:=TStopwatch.StartNew;
  Reader:=TMediaReader.OpenFile(AFilename, Settings);
  try
    while Reader.ReadSample(Sample) = mrsSample do
      Inc(Samples, (Sample AS IMediaAudioBuffer).SampleCount);
  finally
    WriteLn(Format('   reader: %.3f s of samples, took %.1f s; %.0f MB private', [Samples / 48000, Watch.Elapsed.TotalSeconds, PrivateMegabytes]));
  end;
end;

var
  I: Integer;
  Seconds: Double;

begin
  if (ParamCount < 2) OR NOT TryStrToFloat(ParamStr(1), Seconds, TFormatSettings.Invariant) then
  begin
    WriteLn('Usage: MediaFileCheck <seconds to compare> <file>...');
    Halt(2);
  end;
  for I:=2 to ParamCount do
    try
      if Seconds > 0 then
        CheckFile(ParamStr(I), Seconds)
      else
        FollowSound(ParamStr(I));
    except
      on E: Exception do
      begin
        WriteLn('   FAIL: ', E.ClassName, ': ', E.Message);
        ExitCode:=1;
      end;
    end;
end.
