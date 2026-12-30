program MediaPacketLifetimeSmoke;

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
  TFFmpeg.Media.Packets,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Decoder;

type
  TInput = (inputContainer, inputPayload, inputHeadersOnly, inputDetails);

  TOutput = record
    Bytes: TBytes;
    Base: TMediaRate;
    Ticks: TMediaOptionalInt64;
    Duration: Int64;
    Samples: Integer;
  end;

  TRun = record
    Output: Array of TOutput;
    Packets: Integer;
    FirstOutput: Integer;
    Refusals: Integer;
    Tail: Integer;
  end;

procedure Check(ACondition: Boolean; const AMessage: String);
begin
  if NOT ACondition then
    raise Exception.Create(AMessage);
end;

function Fixture(const AName: String = 'remux.mkv'): String;
begin
  Result:=ExpandFileName(ExtractFilePath(ParamStr(0)) + '..' + PathDelim + 'fixtures' + PathDelim + AName);
end;

procedure CheckTransfer;
var
  Tracks: IMediaPacketReader;
  Format: IMediaTrackFormat;
begin
  Tracks:=TMediaPacketReader.OpenFile(Fixture);
  Check(NOT TMediaTrackFormats.HasHDRTransfer(Tracks.Formats[0]), 'Mistook SDR track for HDR');
  Check(NOT TMediaTrackFormats.HasHDRTransfer(Tracks.Formats[1]), 'Audio has no transfer');
  Tracks:=TMediaPacketReader.OpenFile(Fixture('hdr-pq.mp4'));
  Format:=Tracks.Formats[0];
  Tracks:=nil;
  Check(TMediaTrackFormats.HasHDRTransfer(Format), 'Missing PQ transfer on retained format before decode');
end;

procedure CheckDecodeTimes;
var
  Reader: IMediaPacketReader;
  Packet: IMediaPacket;
  Settings: TMediaInputSettings;
begin
  Settings:=TMediaInputSettings.Default;
  Reader:=TMediaPacketReader.OpenFile(Fixture, Settings);
  Reader.SelectStreams([0]);
  Check((Reader.ReadPacket(Packet) = mrsSample) AND Packet.DecodeTicks.Known, 'Default lost the derived decode time');
  Reader.Close;

  Settings.KeepMissingDecodeTimes:=True;
  Reader:=TMediaPacketReader.OpenFile(Fixture, Settings);
  Reader.SelectStreams([0]);
  Check((Reader.ReadPacket(Packet) = mrsSample) AND NOT Packet.DecodeTicks.Known, 'Missing decode time was filled in');
  Reader.Close;
  Check(Packet.Size > 0, 'Closing a reader invalidated a packet');
end;

// Every pass opens its own reader. The retained control can never extend the
// lifetime of a packet in the run that releases immediately.
function Decode(AIndex, AThreads: Integer; AKeep, ABurst: Boolean; AInput: TInput = inputContainer): TRun;
var
  Reader: IMediaPacketReader;
  Input: TMediaInputSettings;
  Settings: TMediaDecoderSettings;
  Decoder: IMediaDecoder;
  Video: IMediaVideoDecoder;
  Audio: IMediaAudioDecoder;
  Packet: IMediaPacket;
  Format: IMediaTrackFormat;
  Headers: TBytes;
  Data: IMediaPacketData;
  Details: TMediaPacketDetails;
  Held: Array of IMediaPacket;
  Run: TRun;
  Status: TMediaReadStatus;

  procedure Receive(AExpected: TMediaStepStatus);
  var
    Picture: IMediaPicture;
    Sound: IMediaSound;
    Step: TMediaStepStatus;
    I: Integer;
  begin
    repeat
      if Assigned(Video) then
        Step:=Video.Receive(Picture)
      else
        Step:=Audio.Receive(Sound);
      if Step <> mssOutput then
        Break;

      I:=Length(Run.Output);
      if I = 0 then
        Run.FirstOutput:=Run.Packets;
      SetLength(Run.Output, I + 1);
      if Assigned(Picture) then
      begin
        Check(NOT Picture.Damaged, 'Damaged video');
        Run.Output[I].Bytes:=Picture.CopyBytes;
        Run.Output[I].Base:=Picture.TimeBase;
        Run.Output[I].Ticks:=Picture.PresentationTicks;
        Run.Output[I].Duration:=Picture.DurationTicks;
      end else
      begin
        Check(NOT Sound.Damaged, 'Damaged audio');
        Run.Output[I].Bytes:=Sound.CopyBytes;
        Run.Output[I].Base:=Sound.TimeBase;
        Run.Output[I].Ticks:=Sound.PresentationTicks;
        Run.Output[I].Duration:=TMediaFrames.ReportedDurationTicks(Sound);
        Run.Output[I].Samples:=Sound.SampleCount;
      end;
      Check(Run.Output[I].Ticks.Known AND (Length(Run.Output[I].Bytes) > 0), 'Missing time or payload');
      if AExpected = mssEnd then
        Inc(Run.Tail);
    until False;
    Check(Step = AExpected, 'Unexpected decoder state');
  end;

begin
  Run:=Default(TRun);
  Held:=nil;
  Input:=TMediaInputSettings.Default;
  Input.KeepMissingDecodeTimes:=True;
  Reader:=TMediaPacketReader.OpenFile(Fixture, Input);
  Reader.SelectStreams([AIndex]);
  Settings:=TMediaDecoderSettings.Default;
  Settings.Threads:=AThreads;
  Format:=Reader.Formats[AIndex];
  if AInput IN [inputHeadersOnly, inputDetails] then
  begin
    Headers:=Format.CopyExtraData;
    Format:=TMediaTrackFormats.DecoderInput(Format.Kind, Format.CodecName, Format.TimeBase, Headers);
    FillChar(Headers[0], Length(Headers), 0);
    Check((Format.Width = 0) AND (Format.Height = 0) AND (Format.SampleRate = 0) AND (Format.Channels = 0),
      'Unexpected decoder input geometry');
  end;
  if AIndex = 0 then
  begin
    Check(Reader.Info.Streams[AIndex].Level.Known AND (Reader.Info.Streams[AIndex].Level.Value = 10), 'H.264 level');
    Video:=TMediaDecoder.CreateVideo(Format, Settings);
    Decoder:=Video;
  end else
  begin
    Audio:=TMediaDecoder.CreateAudio(Format, Settings);
    Decoder:=Audio;
  end;

  repeat
    Status:=Reader.ReadPacket(Packet);
    if Status <> mrsSample then
      Break;
    // A raw access unit does not contain Matroska's skip-samples side data.
    // Rebuild it on both sides of the comparison, preserving signed timestamps.
    if AInput = inputDetails then
    begin
      Details:=TMediaPackets.Details(Packet);
      Data:=TMediaPackets.Data(Packet);
      if (AIndex = 1) AND (Run.Packets = 0) then
        Check(Details.HasAudioTrim AND (Details.SkipStart = 1024), 'Missing initial audio trim');
      Packet:=TMediaPackets.Create(Format, Data.Data, Data.Size, Data.PresentationTicks, Data.DecodeTicks, Data.DurationTicks,
        Data.Keyframe, Details);
      Data:=nil;
    end else if AInput <> inputContainer then
      Packet:=TMediaPackets.Create(Format, Packet.CopyBytes, Packet.PresentationTicks, Packet.DecodeTicks, Packet.DurationTicks, Packet.Keyframe);
    if AKeep then
    begin
      SetLength(Held, Run.Packets + 1);
      Held[Run.Packets]:=Packet;
    end;
    if NOT Decoder.Submit(Packet) then
    begin
      Inc(Run.Refusals);
      Receive(mssNeedsInput);
      Check(Decoder.Submit(Packet), 'The refused packet could not be resubmitted');
    end;
    // In the tested run, release the last application reference before doing
    // anything else. The next read can reuse the released packet header.
    Packet:=nil;
    Inc(Run.Packets);
    if NOT ABurst then
      Receive(mssNeedsInput);
  until False;
  Check(Status = mrsEndOfInput, 'Unexpected end of packet input');
  Reader.Close;
  Reader:=nil;
  Receive(mssNeedsInput);
  Decoder.Finish;
  Receive(mssEnd);
  Receive(mssEnd);
  if AKeep then
    Check((Length(Held) = Run.Packets) AND (Held[0].Size > 0), 'Missing retained control');
  Result:=Run;
end;

procedure Compare(const AReference, AActual: TRun);
var
  I: Integer;
  Expected, Actual: TOutput;
begin
  Check((AReference.Packets = AActual.Packets) AND (Length(AReference.Output) = Length(AActual.Output)), 'Lost packets or decoder output');
  for I:=0 to High(AReference.Output) do
  begin
    Expected:=AReference.Output[I];
    Actual:=AActual.Output[I];
    Check((Expected.Base.Compare(Actual.Base) = 0) AND (Expected.Ticks.Value = Actual.Ticks.Value) AND
      (Expected.Duration = Actual.Duration) AND (Expected.Samples = Actual.Samples), 'Different timing at output ' + IntToStr(I));
    Check((Length(Expected.Bytes) = Length(Actual.Bytes)) AND CompareMem(@Expected.Bytes[0], @Actual.Bytes[0], Length(Expected.Bytes)),
      'Different bytes at output ' + IntToStr(I));
  end;
end;

procedure CheckPacketDetails;
var
  Track, Video: IMediaTrackFormat;
  Timing: TMediaAudioTiming;
  Details, Actual: TMediaPacketDetails;
  Packet: IMediaPacket;
  Stamp: TMediaOptionalInt64;
  Payload: Byte;
  I: Integer;
begin
  Track:=TMediaTrackFormats.Audio('aac', 48000, 2, TMediaRate.Create(1, 48000), nil, 1024, 2112);
  Timing:=TMediaTrackFormats.AudioTiming(Track);
  Check((Timing.FrameSamples = 1024) AND (Timing.InitialPadding = 2112) AND (Timing.TrailingPadding = 0) AND
    (Timing.SeekPreroll = 0), 'Different audio track timing');
  Video:=TMediaTrackFormats.Video('h264', 320, 192, TMediaRate.Create(25, 1), TMediaRate.Create(1, 1000));
  Stamp:=TMediaOptionalInt64.Create(-2112);
  Payload:=42;
  Details:=Default(TMediaPacketDetails);
  Details.Discard:=True;
  Details.Disposable:=True;
  Details.Corrupt:=True;
  Details.HasAudioTrim:=True;
  Details.SkipStart:=$11223344;
  Details.SkipEnd:=High(Cardinal);
  Details.EndReason:=1;
  Packet:=TMediaPackets.Create(Track, @Payload, 1, Stamp, Stamp, 1024, True, Details);
  Actual:=TMediaPackets.Details(Packet);
  Check(Actual.Discard AND Actual.Disposable AND Actual.Corrupt AND Actual.HasAudioTrim AND
    (Actual.SkipStart = Details.SkipStart) AND (Actual.SkipEnd = Details.SkipEnd) AND (Actual.StartReason = 0) AND
    (Actual.EndReason = 1) AND Packet.Keyframe AND (Packet.PresentationTicks.Value = -2112), 'Lost packet details');

  for I:=1 to 8 do
    try
      case I of
        1: TMediaPackets.Details(nil);
        2: TMediaTrackFormats.AudioTiming(Video);
        3: TMediaPackets.Create(Video, @Payload, 1, Stamp, Stamp, 1, True, Details);
      else
        Details:=Default(TMediaPacketDetails);
        case I of
          4: Details.ConfigurationChanged:=True;
          5: Details.ParametersChanged:=True;
          6: Details.HasOtherData:=True;
          7: Details.Encrypted:=True;
          8: Details.SkipEnd:=1;
        end;
        TMediaPackets.Create(Track, @Payload, 1, Stamp, Stamp, 1024, True, Details);
      end;
      raise Exception.Create('Invalid or incomplete packet details accepted');
    except
      on E: EFFmpegMediaError do
        if I IN [4..7] then
          Check(E.Category = mecUnsupported, 'Expected unsupported packet details')
        else
          Check(E.Category = mecInvalidSettings, 'Expected invalid packet details');
    end;
end;

procedure CheckBadHeaders;
var
  Base: TMediaRate;
  I: Integer;
begin
  Base:=TMediaRate.Create(1, 1000);
  for I:=1 to 5 do
  begin
    try
      case I of
        1: TMediaTrackFormats.DecoderInput(mkAudio, 'h264', Base, TBytes.Create(1));
        2: TMediaTrackFormats.DecoderInput(mkVideo, 'h264', Base, nil);
        3: TMediaTrackFormats.DecoderInput(mkSubtitle, 'subrip', Base, TBytes.Create(1));
        4: TMediaTrackFormats.Video('h264', 0, 0, TMediaRate.Unknown, Base);
        5: TMediaTrackFormats.Audio('aac', 0, 0, Base);
      end;
    except
      on E: EFFmpegMediaError do
      begin
        Check(E.Category = mecInvalidSettings, 'Unexpected format error');
        Continue;
      end;
    end;
    raise Exception.Create('Invalid input format accepted');
  end;
end;

procedure CheckStream(AIndex: Integer);
var
  Reference, Threaded, Burst, Payload: TRun;
begin
  Reference:=Decode(AIndex, 1, True, False);
  Threaded:=Decode(AIndex, 4, False, False);
  Burst:=Decode(AIndex, 4, False, True);
  Compare(Reference, Threaded);
  Compare(Reference, Burst);
  Compare(Reference, Decode(AIndex, 4, False, True, inputDetails));
  Payload:=Decode(AIndex, 1, True, False, inputPayload);
  Compare(Payload, Decode(AIndex, 4, False, True, inputHeadersOnly));
  if AIndex = 1 then
    Check((Length(Payload.Output) = Length(Reference.Output) + 1) AND (Payload.Output[0].Ticks.Value = -21),
      'Raw AAC must retain the priming block');
  Check((Length(Reference.Output) >= 100) AND (Burst.Refusals > 0), 'Missing output or backpressure');
  if AIndex = 0 then
    Check((Threaded.FirstOutput > Reference.FirstOutput) AND (Threaded.Tail > Reference.Tail), 'No frame threading delay observed');
  WriteLn('stream=', AIndex, ' packets=', Threaded.Packets, ' output=', Length(Threaded.Output), ' first=', Reference.FirstOutput, '/',
    Threaded.FirstOutput, ' tail=', Threaded.Tail, ' retries=', Burst.Refusals);
end;

begin
  try
    CheckTransfer;
    CheckDecodeTimes;
    CheckBadHeaders;
    CheckPacketDetails;
    CheckStream(0);
    CheckStream(1);
    WriteLn('PASS: packet lifetime, threaded decode, backpressure and drain');
  except
    on E: Exception do
    begin
      WriteLn('FAIL: ', E.ClassName, ': ', E.Message);
      ExitCode:=1;
    end;
  end;
end.
