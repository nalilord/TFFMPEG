program MediaMultiplexerSmoke;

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
  TFFmpeg.Media.Reader,
  TFFmpeg.Media.Streams,
  TFFmpeg.Media.Writer,
  TFFmpeg.Media.Packets,
  TFFmpeg.Media.Encoder,
  TFFmpeg.Media.Multiplexer,
  MediaTestSupport;

type
  // Application code may implement the interface directly.
  TFailingStream = class(TInterfacedObject, IMediaOutputStream)
  public
    procedure Write(const ABuffer; ACount: Integer);
    function Seek(AOffset: Int64; AOrigin: TSeekOrigin): Int64;
    function GetSize: Int64;
    function GetSeekable: Boolean;
  end;

procedure TFailingStream.Write(const ABuffer; ACount: Integer);
begin
  raise Exception.Create('disk is imaginary');
end;

function TFailingStream.Seek(AOffset: Int64; AOrigin: TSeekOrigin): Int64;
begin
  Result:=0;
end;

function TFailingStream.GetSize: Int64;
begin
  Result:=0;
end;

function TFailingStream.GetSeekable: Boolean;
begin
  Result:=True;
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

function Picture(AIndex, AShift: Integer): IMediaVideoFrame;
var
  Bytes: TBytes;
  I: Integer;
begin
  SetLength(Bytes, 128 * 96 * 4);
  for I:=0 to 128 * 96 - 1 do
  begin
    Bytes[I * 4]:=(AIndex * 4 + AShift) AND $FF;
    Bytes[I * 4 + 1]:=128;
    Bytes[I * 4 + 2]:=128;
    Bytes[I * 4 + 3]:=255;
  end;
  Result:=TMediaFrames.CopyVideo(Bytes, 128, 96, 512, mpfBGRA32, TMediaTime.Unknown);
end;

function Tone(ASamples: Integer): IMediaAudioBuffer;
var
  Bytes: TBytes;
  Value: SmallInt;
  I: Integer;
begin
  SetLength(Bytes, ASamples * 4);
  for I:=0 to ASamples - 1 do
  begin
    Value:=Round(8000 * Sin(I * 2 * Pi * 500 / 48000));
    Move(Value, Bytes[I * 4], 2);
    Move(Value, Bytes[I * 4 + 2], 2);
  end;
  Result:=TMediaFrames.CopyAudio(Bytes, ASamples, 48000, msfS16, TMediaChannelLayout.Stereo, TMediaTime.Unknown);
end;

// Two seconds of pictures and sound, submitted in parallel.
procedure Feed(const AVideo: Array of IMediaEncoder; const AAudio: Array of IMediaEncoder);
var
  I, J: Integer;
begin
  for I:=0 to 49 do
  begin
    for J:=0 to High(AVideo) do
      AVideo[J].SubmitVideo(Picture(I, J * 40));
    for J:=0 to High(AAudio) do
      AAudio[J].SubmitAudio(Tone(1920));
  end;
  for J:=0 to High(AVideo) do
    AVideo[J].Finish;
  for J:=0 to High(AAudio) do
    AAudio[J].Finish;
end;

procedure CheckDecoded(const AReader: IMediaReader; const AName: String; AExactAudio: Boolean);
var
  Sample: IMediaSample;
  Frames, Samples: Integer;
begin
  Frames:=0;
  Samples:=0;
  while AReader.ReadSample(Sample) = mrsSample do
    if Sample.Kind = mkVideo then
    begin
      Check(Abs(Integer(Sample.CopyBytes[0]) - Frames * 4) <= 8, AName + ': picture ' + IntToStr(Frames));
      Inc(Frames);
    end else
      Inc(Samples, (Sample AS IMediaAudioBuffer).SampleCount);
  AReader.Close;
  Check(Frames = 50, AName + ': pictures ' + IntToStr(Frames));
  if AExactAudio then
    Check(Samples = 96000, AName + ': samples ' + IntToStr(Samples))
  else
    Check((Samples >= 96000) AND (Samples < 100000), AName + ': samples ' + IntToStr(Samples));
end;

procedure TestImagesAndSound(ADirectory: TMediaTestDirectory);
var
  Video, Audio: IMediaEncoder;
  Mux: IMediaMultiplexer;
  Track: IMediaTrack;
  Filename: String;
begin
  Filename:=ADirectory.FileName('own.mp4');
  Video:=TMediaEncoder.CreateVideo(mvcMPEG4, 128, 96, TMediaRate.Create(25, 1));
  Audio:=TMediaEncoder.CreateAudio(macAAC);
  Mux:=TMediaMultiplexer.CreateFile(Filename, mcfMP4);
  Track:=Mux.AddTrack(Video);
  Mux.AddTrack(Audio);
  Feed([Video], [Audio]);
  Check(NOT FileExists(Filename), 'Nothing is published before Finish');
  Mux.Finish;
  Check((Mux.State = mwsFinished) AND (Track.PacketCount = 50), 'Finished multiplexer');
  CheckDecoded(TMediaReader.OpenFile(Filename, TMediaReaderSettings.Default), 'own.mp4', True);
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

// Reads the stream byte by byte, independently of FFmpeg's demuxer.
procedure CheckTransportStream(const ABytes: TBytes);
const
  RATE = 6000000;
var
  I, J, Start, Section, Entry, PID, Service, Payload, Stamps: Integer;
  Counts: Array[0..8191] of Integer;
  PMTs: Array[1..2] of Integer;
  PCR: Array[256..301] of Int64;
  LastPCR: Array[256..301] of Integer;
  LastPAT: Integer;
  Clock, Decode: Int64;

  function Stamp(AOffset: Integer): Int64;
  begin
    Result:=(Int64((ABytes[AOffset] SHR 1) AND 7) SHL 30) OR (Int64(ABytes[AOffset + 1]) SHL 22) OR
      (Int64(ABytes[AOffset + 2] SHR 1) SHL 15) OR (Int64(ABytes[AOffset + 3]) SHL 7) OR (ABytes[AOffset + 4] SHR 1);
  end;

  function Milliseconds(AFrom, ATo: Integer): Double;
  begin
    Result:=(ATo - AFrom) * 8000.0 / RATE;
  end;

begin
  Check((Length(ABytes) > 0) AND (Length(ABytes) MOD 188 = 0), 'Whole TS packets');
  for I:=0 to High(Counts) do
    Counts[I]:=0;
  for I:=Low(PCR) to High(PCR) do
  begin
    PCR[I]:=-1;
    LastPCR[I]:=0;
  end;
  PMTs[1]:=0;
  PMTs[2]:=0;
  LastPAT:=0;
  Stamps:=0;
  for I:=0 to Length(ABytes) DIV 188 - 1 do
  begin
    Start:=I * 188;
    Check(ABytes[Start] = $47, 'TS sync byte');
    PID:=((ABytes[Start + 1] AND $1F) SHL 8) OR ABytes[Start + 2];
    Inc(Counts[PID]);
    if PID = 0 then
    begin
      Check(Milliseconds(LastPAT, Start) < 210, 'PAT gap: ' + IntToStr(Round(Milliseconds(LastPAT, Start))) + ' ms');
      LastPAT:=Start;
      Section:=Start + 5 + ABytes[Start + 4];
      Check(((ABytes[Section + 3] SHL 8) OR ABytes[Section + 4]) = 77, 'Transport stream ID');
      for Entry:=0 to 2 do
      begin
        Service:=(ABytes[Section + 8 + Entry * 4] SHL 8) OR ABytes[Section + 9 + Entry * 4];
        J:=((ABytes[Section + 10 + Entry * 4] AND $1F) SHL 8) OR ABytes[Section + 11 + Entry * 4];
        if Service = 101 then
          PMTs[1]:=J;
        if Service = 102 then
          PMTs[2]:=J;
      end;
    end;
    if (PID < 256) OR (PID > 301) then
      Continue;
    Payload:=Start + 4;
    if (ABytes[Start + 3] AND $20) <> 0 then
    begin
      if (ABytes[Payload] > 0) AND ((ABytes[Payload + 1] AND $10) <> 0) then
      begin
        Clock:=((Int64(ABytes[Payload + 2]) SHL 25) OR (Int64(ABytes[Payload + 3]) SHL 17) OR (Int64(ABytes[Payload + 4]) SHL 9) OR
          (Int64(ABytes[Payload + 5]) SHL 1) OR (ABytes[Payload + 6] SHR 7)) * 300 + ((ABytes[Payload + 6] AND 1) SHL 8) + ABytes[Payload + 7];
        if PCR[PID] >= 0 then
        begin
          Check(Milliseconds(LastPCR[PID], Start) < 40, 'PCR gap: ' + IntToStr(Round(Milliseconds(LastPCR[PID], Start))) + ' ms');
          // The clock must advance exactly as fast as the bytes: 27 MHz, 500 ns.
          Check(Abs((Clock - PCR[PID]) - (Start - LastPCR[PID]) * 8.0 * 27000000 / RATE) <= 14, 'PCR accuracy');
        end;
        PCR[PID]:=Clock;
        LastPCR[PID]:=Start;
      end;
      Payload:=Payload + 1 + ABytes[Payload];
    end;
    if (ABytes[Start + 1] AND $40) = 0 then
      Continue;
    // Start of a picture or sound frame: it must arrive before it is decoded.
    if (ABytes[Payload + 7] AND $C0) = $C0 then
      Decode:=Stamp(Payload + 14)
    else
      Decode:=Stamp(Payload + 9);
    J:=256;
    if PID >= 300 then
      J:=300;
    if PCR[J] < 0 then
      Continue;
    Inc(Stamps);
    Clock:=(PCR[J] + Round((Start - LastPCR[J]) * 8.0 * 27000000 / RATE)) DIV 300;
    Check((Decode > Clock) AND (Decode - Clock < 2 * 90000), 'Sent ahead on PID ' + IntToStr(PID) + ': ' + IntToStr((Decode - Clock) DIV 90) + ' ms');
  end;
  Check((PMTs[1] = 512) AND (PMTs[2] = 513), 'PMT PIDs: ' + IntToStr(PMTs[1]) + ', ' + IntToStr(PMTs[2]));
  Check((Counts[256] > 0) AND (Counts[257] > 0) AND (Counts[258] > 0) AND (Counts[300] > 0) AND (Counts[301] > 0), 'Track PIDs');
  Check(Counts[16] > 0, 'Network table');
  Check(Counts[17] > 0, 'Service table');
  Check(Counts[8191] > 0, 'Null packets of a constant rate');
  Check(Stamps > 100, 'Timed frames: ' + IntToStr(Stamps));
end;

procedure TestBroadcast(ADirectory: TMediaTestDirectory);
var
  Settings: TMediaMultiplexerSettings;
  Broadcast: TMediaBroadcastSettings;
  TrackSettings: TMediaTrackSettings;
  Mux: IMediaMultiplexer;
  Service: IMediaProgram;
  Video1, Video2, Audio1, Audio2, Audio3: IMediaEncoder;
  Bytes: TBytes;
  Info: TMediaInfo;
  Streams: TMediaStreams;
  Languages: String;
  Rate: Double;
  I: Integer;
begin
  Broadcast:=TMediaBroadcastSettings.DVB(77, 1234, 'Test Network');
  Broadcast.ServiceType:=mstDigitalTV;
  Broadcast.MuxRate:=6000000;
  Broadcast.PCRIntervalMilliseconds:=30;
  Broadcast.PATIntervalMilliseconds:=200;
  Broadcast.FirstPMTPID:=512;
  Settings:=TMediaMultiplexerSettings.Create(mcfMPEGTS);
  Settings.Broadcast:=Broadcast;
  Video1:=TMediaEncoder.CreateVideo(mvcMPEG2, 128, 96, TMediaRate.Create(25, 1));
  Video2:=TMediaEncoder.CreateVideo(mvcMPEG2, 128, 96, TMediaRate.Create(25, 1));
  Audio1:=TMediaEncoder.CreateAudio(macMP2);
  Audio2:=TMediaEncoder.CreateAudio(macAC3);
  Audio3:=TMediaEncoder.CreateAudio(macAAC);
  Mux:=TMediaMultiplexer.CreateFile(ADirectory.FileName('broadcast.ts'), Settings);
  Service:=Mux.AddProgram(101, 'First Channel', 'My Provider');
  Service.AddTrack(Video1, 256);
  Service.AddTrack(Audio1, 257, 'eng');
  TrackSettings:=TMediaTrackSettings.Create('deu', '', 258);
  TrackSettings.Flags:=[mtfVisualImpaired];
  Service.AddTrack(Audio2, TrackSettings);
  Service:=Mux.AddProgram(102, 'Second Channel', 'My Provider');
  Service.AddTrack(Video2, 300);
  Service.AddTrack(Audio3, 301, 'fra');
  Feed([Video1, Video2], [Audio1, Audio2, Audio3]);
  Mux.Finish;

  Bytes:=LoadBytes(ADirectory.FileName('broadcast.ts'));
  CheckTransportStream(Bytes);
  Check(Contains(Bytes, 'First Channel') AND Contains(Bytes, 'Second Channel') AND Contains(Bytes, 'My Provider') AND
    Contains(Bytes, 'Test Network'), 'Service, provider and network names');
  Info:=TMediaProbe.ProbeFile(ADirectory.FileName('broadcast.ts'), TMediaInputSettings.Default);
  Streams:=Info.Streams;
  Languages:='';
  for I:=0 to Length(Streams) - 1 do
    Languages:=Languages + Streams[I].CodecName + ':' + Streams[I].Language + ' ';
  Check((Length(Streams) = 5) AND (Pos('mp2:eng', Languages) > 0) AND (Pos('ac3:deu', Languages) > 0) AND (Pos('aac:fra', Languages) > 0),
    'Languages: ' + Languages);
  Rate:=Length(Bytes) * 8 / Info.Duration.Seconds;
  Check(Abs(Rate - 6000000) < 600000, 'Constant mux rate: ' + IntToStr(Round(Rate)));
end;

// Copying packets must preserve every byte of every packet.
procedure TestCopy(ADirectory: TMediaTestDirectory; const ASource, ATarget: String; AContainer: TMediaContainerFormat; ACompareBytes: Boolean);
var
  Reader: IMediaPacketReader;
  Mux: IMediaMultiplexer;
  Tracks: Array of IMediaTrack;
  Settings: TMediaTrackSettings;
  Packet, Copied: IMediaPacket;
  Second: IMediaPacketReader;
  FirstSound, SourceSound: TMediaTime;
  Bytes, CopiedBytes: TBytes;
  Streams: TMediaStreams;
  Filename: String;
  I, Count, Sounds: Integer;
  Origin: TMediaTime;
begin
  FirstSound:=TMediaTime.Unknown;
  SourceSound:=TMediaTime.Unknown;
  Filename:=ADirectory.FileName(ATarget);
  Reader:=TMediaPacketReader.OpenFile(Fixture(ASource));
  Mux:=TMediaMultiplexer.CreateFile(Filename, AContainer);
  Streams:=Reader.Info.Streams;
  SetLength(Tracks, Length(Streams));
  Settings:=TMediaTrackSettings.Create;
  // Move the source's start to zero.
  Settings.TimeOffset:=TMediaTime.FromMicroseconds(-Reader.Info.StartTime.Microseconds);
  for I:=0 to Length(Streams) - 1 do
    if Streams[I].Kind IN [mkVideo, mkAudio] then
      Tracks[I]:=Mux.AddTrack(Reader.Formats[I], Settings);
  while Reader.ReadPacket(Packet) = mrsSample do
    if Assigned(Tracks[Packet.StreamIndex]) then
      Tracks[Packet.StreamIndex].SubmitPacket(Packet);
  Mux.Finish;
  Check(Tracks[0].PacketCount = 100, ATarget + ': copied pictures');

  Reader.Seek(TMediaTime.FromSeconds(0));
  Second:=TMediaPacketReader.OpenFile(Filename);
  Count:=0;
  Sounds:=0;
  Origin:=TMediaTime.Unknown;
  while Reader.ReadPacket(Packet) = mrsSample do
    if Packet.Format.Kind = mkVideo then
    begin
      repeat
        Check(Second.ReadPacket(Copied) = mrsSample, ATarget + ': missing packet');
        if (Copied.Format.Kind = mkAudio) AND (Sounds = 0) then
        begin
          FirstSound:=Copied.PresentationTime;
          Inc(Sounds);
        end;
      until Copied.Format.Kind = mkVideo;
      // Containers may start at another time, but by the same shift for everything.
      if NOT Origin.Valid then
        Origin:=Copied.PresentationTime.Subtract(Packet.PresentationTime);
      Check((Copied.Keyframe = Packet.Keyframe) AND
        (Abs(Copied.PresentationTime.Subtract(Packet.PresentationTime).Subtract(Origin).Microseconds) <= 1100), ATarget + ': packet time ' + IntToStr(Count));
      if ACompareBytes then
      begin
        Bytes:=Packet.CopyBytes;
        CopiedBytes:=Copied.CopyBytes;
        Check((Length(Bytes) = Length(CopiedBytes)) AND CompareMem(@Bytes[0], @CopiedBytes[0], Length(Bytes)), ATarget + ': packet bytes ' +
          IntToStr(Count));
      end;
      Inc(Count);
    end else
    if (Packet.Format.Kind = mkAudio) AND NOT SourceSound.Valid then
      SourceSound:=Packet.PresentationTime;
  Check((Sounds = 1) AND (Abs(FirstSound.Subtract(SourceSound).Subtract(Origin).Microseconds) <= 1100), ATarget + ': sound stays with the picture');
  Check(Count = 100, ATarget + ': compared pictures ' + IntToStr(Count));
end;

procedure TestStreams;
var
  Memory: TMemoryStream;
  Video, Audio: IMediaEncoder;
  Mux: IMediaMultiplexer;
  Bytes: TBytes;
  Container: TMediaContainerFormat;
  Failed: Boolean;
begin
  for Container:=mcfMP4 to mcfMPEGTS do
    if Container IN [mcfMP4, mcfMatroska, mcfMPEGTS] then
    begin
      Memory:=TMemoryStream.Create;
      try
        Video:=TMediaEncoder.CreateVideo(mvcMPEG4, 128, 96, TMediaRate.Create(25, 1));
        Audio:=TMediaEncoder.CreateAudio(macAAC);
        // Only MP4 needs to seek.
        Mux:=TMediaMultiplexer.CreateStream(TMediaOutputStreams.Borrow(Memory, Container = mcfMP4), TMediaMultiplexerSettings.Create(Container));
        Mux.AddTrack(Video);
        Mux.AddTrack(Audio);
        Feed([Video], [Audio]);
        Mux.Finish;
        SetLength(Bytes, Memory.Size);
        Move(Memory.Memory^, Bytes[0], Length(Bytes));
      finally
        Memory.Free;
      end;
      CheckDecoded(TMediaReader.OpenBytes(Bytes, TMediaReaderSettings.Default), 'Stream output ' + IntToStr(Ord(Container)), Container = mcfMP4);
    end;

  Failed:=False;
  Video:=TMediaEncoder.CreateVideo(mvcMPEG4, 128, 96, TMediaRate.Create(25, 1));
  Mux:=TMediaMultiplexer.CreateStream(TFailingStream.Create, TMediaMultiplexerSettings.Create(mcfMP4));
  Mux.AddTrack(Video);
  try
    Feed([Video], []);
    Mux.Finish;
  except
    on E: EFFmpegMediaError do
      Failed:=(E.Category = mecInputOutput) AND (Pos('disk is imaginary', E.Message) > 0);
  end;
  Check(Failed AND (Mux.State = mwsFailed), 'A failing output stream reports its own error');
end;

procedure TestContract(ADirectory: TMediaTestDirectory);
var
  Mux, Other: IMediaMultiplexer;
  Settings: TMediaMultiplexerSettings;
  TrackSettings: TMediaTrackSettings;
  Broadcast: TMediaBroadcastSettings;
  Video: IMediaEncoder;
  Track: IMediaTrack;
  Format: IMediaTrackFormat;
  Bytes: TBytes;
  Stage, Failures: Integer;
  Text: String;

  function At(ATicks: Int64): IMediaPacket;
  begin
    Result:=TMediaPackets.Create(Format, Bytes, TMediaOptionalInt64.Create(ATicks), TMediaOptionalInt64.Create(ATicks), 40, True);
  end;

begin
  SetLength(Bytes, 100);
  Format:=TMediaTrackFormats.Video('mpeg2video', 128, 96, TMediaRate.Create(25, 1), TMediaRate.Create(1, 1000));
  Mux:=TMediaMultiplexer.CreateFile(ADirectory.FileName('contract.ts'), mcfMPEGTS);
  Track:=Mux.AddTrack(Format);
  Track.SubmitPacket(At(1000));
  Other:=TMediaMultiplexer.CreateFile(ADirectory.FileName('contract.mp4'), mcfMP4);
  Video:=TMediaEncoder.CreateVideo(mvcMPEG4, 128, 96, TMediaRate.Create(25, 1));
  Other.AddTrack(Video);
  Failures:=0;
  Text:='';
  for Stage:=0 to 10 do
    try
      case Stage of
        0: Track.SubmitPacket(At(500));
        1: Mux.AddTrack(Format);
        2: Other.AddProgram(1);
        3: Other.AddTrack(Video);
        4:
          begin
            Video.SubmitVideo(Picture(0, 0));
            Other.Finish;
          end;
        5:
          begin
            Settings:=TMediaMultiplexerSettings.Create(mcfMPEGTS);
            Broadcast:=Settings.Broadcast;
            Broadcast.FirstPMTPID:=9000;
            Settings.Broadcast:=Broadcast;
            TMediaMultiplexer.CreateFile(ADirectory.FileName('invalid.ts'), Settings);
          end;
        6: TMediaMultiplexer.CreateURL('ftp://example.invalid/x', TMediaMultiplexerSettings.Create(mcfMPEGTS));
        7: TMediaMultiplexer.CreateFile(ADirectory.FileName('invalid.webm'), mcfWebM).AddTrack(Format);
        8:
          begin
            TrackSettings:=TMediaTrackSettings.Create('english');
            Other.AddTrack(Format, TrackSettings);
          end;
        9: Other.AddTrack(Format, TMediaTrackSettings.Create('', '', 256));
        10: TMediaMultiplexer.CreateFile(ADirectory.FileName('empty.ts'), mcfMPEGTS).Start;
      end;
      Text:=Text + ' ' + IntToStr(Stage);
    except
      on E: EFFmpegMediaError do
        Inc(Failures);
    end;
  Check(Failures = 11, 'Invalid use is rejected, except stage' + Text);
  // Rejected calls leave both usable.
  Track.SubmitPacket(At(1040));
  Mux.Finish;
  Video.Finish;
  Other.Finish;
  Check((Mux.State = mwsFinished) AND (Other.State = mwsFinished) AND NOT FileExists(ADirectory.FileName('invalid.webm')), 'Recovery');
end;

procedure Run;
var
  Directory: TMediaTestDirectory;
begin
  Directory:=TMediaTestDirectory.Create;
  try
    TestImagesAndSound(Directory);
    TestBroadcast(Directory);
    TestCopy(Directory, 'remux.mkv', 'copy.mp4', mcfMP4, True);
    TestCopy(Directory, 'remux.mp4', 'copy.mkv', mcfMatroska, True);
    // MPEG-TS stores H.264 in another form, so only times are comparable.
    TestCopy(Directory, 'remux.mp4', 'copy.ts', mcfMPEGTS, False);
    TestCopy(Directory, 'remux-open.ts', 'open.mkv', mcfMatroska, False);
    TestStreams;
    TestContract(Directory);
  finally
    Directory.Free;
  end;
  WriteLn('PASS: multiplexer tracks, programs, broadcast tables, packet copy, streams and lifecycle');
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
