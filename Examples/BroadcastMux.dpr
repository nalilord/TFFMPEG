program BroadcastMux;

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
  TFFmpeg.Media.Multiplexer;

type
  // One input file becomes one service.
  TService = record
    Reader: IMediaPacketReader;
    Tracks: Array of IMediaTrack;
    Next: IMediaPacket;
    Time: Double;
  end;

procedure ReadNext(var AService: TService);
begin
  repeat
    if AService.Reader.ReadPacket(AService.Next) <> mrsSample then
    begin
      AService.Next:=nil;
      Exit;
    end;
  until Assigned(AService.Tracks[AService.Next.StreamIndex]) AND AService.Next.DecodeTime.Valid;
  AService.Time:=AService.Next.DecodeTime.Seconds - AService.Reader.Info.StartTime.Seconds;
end;

procedure Run;
const
  FIRST_SERVICE = 101;
  FIRST_PMT_PID = $100;
var
  Settings: TMediaMultiplexerSettings;
  Broadcast: TMediaBroadcastSettings;
  Track: TMediaTrackSettings;
  Mux: IMediaMultiplexer;
  Service: IMediaProgram;
  Services: Array of TService;
  Streams: TMediaStreams;
  I, J, Earliest: Integer;
begin
  if ParamCount < 3 then
    raise Exception.Create('Usage: BroadcastMux output.ts bits-per-second input [input ...]; copies without re-encoding, no overwrite');
  Broadcast:=TMediaBroadcastSettings.DVB(1, 1, 'TFFMPEG');
  Broadcast.ServiceType:=mstDigitalTV;
  Broadcast.MuxRate:=StrToInt64(ParamStr(2));
  Broadcast.PCRIntervalMilliseconds:=30;
  Broadcast.FirstPMTPID:=FIRST_PMT_PID;
  Settings:=TMediaMultiplexerSettings.Create(mcfMPEGTS);
  Settings.Broadcast:=Broadcast;
  Mux:=TMediaMultiplexer.CreateFile(ParamStr(1), Settings);

  SetLength(Services, ParamCount - 2);
  for I:=0 to High(Services) do
  begin
    Services[I].Reader:=TMediaPacketReader.OpenFile(ParamStr(I + 3));
    Service:=Mux.AddProgram(FIRST_SERVICE + I, ChangeFileExt(ExtractFileName(ParamStr(I + 3)), ''), 'TFFMPEG');
    Streams:=Services[I].Reader.Info.Streams;
    SetLength(Services[I].Tracks, Length(Streams));
    for J:=0 to High(Streams) do
      if (Streams[J].Kind IN [mkVideo, mkAudio]) AND NOT Streams[J].AttachedArt then
      begin
        // Service 1 uses PIDs $200, $201, ..., service 2 $210, $211, ...
        Track:=TMediaTrackSettings.Create('', '', $200 + I * 16 + J);
        if Length(Streams[J].Language) = 3 then
          Track.Language:=Streams[J].Language;
        // All services start together at zero.
        Track.TimeOffset:=TMediaTime.FromMicroseconds(-Services[I].Reader.Info.StartTime.Microseconds);
        Services[I].Tracks[J]:=Service.AddTrack(Services[I].Reader.Formats[J], Track);
      end;
    ReadNext(Services[I]);
  end;

  repeat
    Earliest:=-1;
    for I:=0 to High(Services) do
      if Assigned(Services[I].Next) AND ((Earliest < 0) OR (Services[I].Time < Services[Earliest].Time)) then
        Earliest:=I;
    if Earliest < 0 then
      Break;
    Services[Earliest].Tracks[Services[Earliest].Next.StreamIndex].SubmitPacket(Services[Earliest].Next);
    ReadNext(Services[Earliest]);
  until False;
  Mux.Finish;
  WriteLn('Created ', ExpandFileName(ParamStr(1)), ' with ', Length(Services), ' services');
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
