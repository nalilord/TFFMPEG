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
  TFFmpeg.Media.Packets,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Decoder;

type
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

function Fixture: String;
begin
  Result:=ExpandFileName(ExtractFilePath(ParamStr(0)) + '..' + PathDelim + 'fixtures' + PathDelim + 'remux.mkv');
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
function Decode(AIndex, AThreads: Integer; AKeep, ABurst: Boolean): TRun;
var
  Reader: IMediaPacketReader;
  Input: TMediaInputSettings;
  Settings: TMediaDecoderSettings;
  Decoder: IMediaDecoder;
  Video: IMediaVideoDecoder;
  Audio: IMediaAudioDecoder;
  Packet: IMediaPacket;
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
  if AIndex = 0 then
  begin
    Check(Reader.Info.Streams[AIndex].Level.Known AND (Reader.Info.Streams[AIndex].Level.Value = 10), 'H.264 level');
    Video:=TMediaDecoder.CreateVideo(Reader.Formats[AIndex], Settings);
    Decoder:=Video;
  end else
  begin
    Audio:=TMediaDecoder.CreateAudio(Reader.Formats[AIndex], Settings);
    Decoder:=Audio;
  end;

  repeat
    Status:=Reader.ReadPacket(Packet);
    if Status <> mrsSample then
      Break;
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

procedure CheckStream(AIndex: Integer);
var
  Reference, Threaded, Burst: TRun;
begin
  Reference:=Decode(AIndex, 1, True, False);
  Threaded:=Decode(AIndex, 4, False, False);
  Burst:=Decode(AIndex, 4, False, True);
  Compare(Reference, Threaded);
  Compare(Reference, Burst);
  Check((Length(Reference.Output) >= 100) AND (Burst.Refusals > 0), 'Missing output or backpressure');
  if AIndex = 0 then
    Check((Threaded.FirstOutput > Reference.FirstOutput) AND (Threaded.Tail > Reference.Tail), 'No frame threading delay observed');
  WriteLn('stream=', AIndex, ' packets=', Threaded.Packets, ' output=', Length(Threaded.Output), ' first=', Reference.FirstOutput, '/',
    Threaded.FirstOutput, ' tail=', Threaded.Tail, ' retries=', Burst.Refusals);
end;

begin
  try
    CheckDecodeTimes;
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
