program MediaEncoderControlSmoke;

{$APPTYPE CONSOLE}

uses
{$IFDEF FPC}
  {$IFDEF UNIX}
  cthreads,
  {$ENDIF}
  SysUtils,
  Math,
{$IFDEF MSWINDOWS}
  Windows,
{$ENDIF}
{$ELSE}
  System.SysUtils,
  System.Math,
{$IFDEF MSWINDOWS}
  Winapi.Windows,
{$ENDIF}
{$ENDIF}
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Decoder,
  TFFmpeg.Media.Encoder,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Packets,
  TFFmpeg.Media.Transform,
  TFFmpeg.Media.Writer,
  MediaTestSupport;

const
  WIDTH = 320;
  HEIGHT = 240;
  PICTURE_COUNT = 40;

type
  TPackets = Array of IMediaPacket;

  PLoan = ^TLoan;
  TLoan = record
    Bytes: TBytes;
    Expected: TBytes;
    Released: Integer;
    Intact: Boolean;
  end;

procedure Check(ACondition: Boolean; const AMessage: String);
begin
  if NOT ACondition then
    raise Exception.Create(AMessage);
end;

function SameBytes(const ALeft, ARight: TBytes): Boolean;
begin
  Result:=(Length(ALeft) = Length(ARight)) AND ((Length(ALeft) = 0) OR CompareMem(@ALeft[0], @ARight[0], Length(ALeft)));
end;

procedure Collect(const AEncoder: IMediaEncoder; AExpected: TMediaStepStatus; var APackets: TPackets);
var
  Packet: IMediaPacket;
  Status: TMediaStepStatus;
begin
  repeat
    Status:=AEncoder.ReceiveStep(Packet);
    Check(Assigned(Packet) = (Status = mssOutput), 'Packet and status disagree');
    if Status <> mssOutput then
      Break;
    SetLength(APackets, Length(APackets) + 1);
    APackets[High(APackets)]:=Packet;
  until False;
  Check(Status = AExpected, 'Unexpected step status');
end;

// Moving detail, so that pictures differ and cost bits.
function Pixels(AIndex: Integer; AWidth: Integer = WIDTH; AHeight: Integer = HEIGHT): TBytes;
var
  X, Y: Integer;
begin
  Result:=nil;
  SetLength(Result, AWidth * AHeight * 3 DIV 2);
  FillChar(Result[0], Length(Result), 128);
  for Y:=0 to AHeight - 1 do
    for X:=0 to AWidth - 1 do
      Result[Y * AWidth + X]:=16 + (((X + AIndex * 3) XOR (Y + AIndex)) + (X * Y) SHR 7) MOD 200;
end;

procedure TakeBack(AUserData: Pointer);
var
  Loan: PLoan;
begin
  Loan:=AUserData;
  Loan.Intact:=SameBytes(Loan.Bytes, Loan.Expected);
  // Whoever still reads it would show in the result.
  FillChar(Loan.Bytes[0], Length(Loan.Bytes), 0);
{$IFDEF FPC}
  InterlockedIncrement(Loan.Released);
{$ELSE}
  AtomicIncrement(Loan.Released);
{$ENDIF}
end;

function Lend(var ALoan: TLoan; const ABytes: TBytes): IMediaPicture;
var
  Planes: TMediaPicturePlanes;
begin
  ALoan.Bytes:=Copy(ABytes);
  SetLength(ALoan.Bytes, Length(ABytes) + MEDIA_SPARE_BYTES);
  ALoan.Expected:=Copy(ALoan.Bytes);
  ALoan.Released:=0;
  ALoan.Intact:=False;
  Planes:=TMediaFrames.Layout(mpfYUV420P, WIDTH, HEIGHT, @ALoan.Bytes[0]);
  Planes.SpareBytes:=MEDIA_SPARE_BYTES;
  Result:=TMediaFrames.BorrowVideo(Planes, TakeBack, @ALoan, TMediaTime.Unknown, TMediaTime.Unknown);
  Check(Result.Planes.Planes[0].Data = @ALoan.Bytes[0], 'Lent pixels were copied');
end;

function Encoding(const AName: String): TMediaVideoEncoding;
begin
  Result:=TMediaVideoEncoding.Create(mvcMPEG2, WIDTH, HEIGHT, TMediaRate.Create(25, 1));
  Result.EncoderName:=AName;
  Result.Quality:=mvqBitRate;
  Result.BitRate:=1000000;
end;

// False when this runtime or computer has no such encoder.
function TryOpen(const ASettings: TMediaVideoEncoding; ATiming: TMediaWriterTiming; out AEncoder: IMediaVideoEncoder;
  AHeaders: TMediaCodecHeaders = mchTrackFormat): Boolean;
begin
  AEncoder:=nil;
  try
    AEncoder:=TMediaEncoder.CreateVideo(ASettings, ATiming, AHeaders);
  except
    on E: EFFmpegMediaError do
      if NOT (E.Category IN [mecUnsupported, mecEncode]) then
        raise;
  end;
  Result:=Assigned(AEncoder);
end;

procedure CheckLending(const AName: String; AThreads: Integer; AMustHold: Boolean);
var
  Settings: TMediaVideoEncoding;
  Lent, Copied: IMediaVideoEncoder;
  Loans: Array of TLoan;
  LentPackets, CopiedPackets: TPackets;
  Picture: IMediaPicture;
  I, Held: Integer;
begin
  Settings:=Encoding(AName);
  Settings.BFrames:=2;
  Settings.Threads:=AThreads;
  if NOT TryOpen(Settings, mwtGenerate, Lent) then
    Exit;
  Copied:=TMediaEncoder.CreateVideo(Settings);
  SetLength(Loans, PICTURE_COUNT);
  LentPackets:=nil;
  CopiedPackets:=nil;
  Held:=0;
  for I:=0 to PICTURE_COUNT - 1 do
  begin
    Picture:=Lend(Loans[I], Pixels(I));
    Check(Loans[I].Released = 0, 'Memory in use was given back');
    Lent.SubmitVideo(Picture);
    Check(Loans[I].Released = 0, 'Memory of a referenced picture was given back');
    Picture:=nil;
    Inc(Held, Ord(Loans[I].Released = 0));
    Copied.SubmitVideo(TMediaFrames.CopyVideo(Pixels(I), WIDTH, HEIGHT, WIDTH, mpfYUV420P, TMediaTime.Unknown));
    Collect(Lent, mssNeedsInput, LentPackets);
    Collect(Copied, mssNeedsInput, CopiedPackets);
  end;
  Lent.Finish;
  Copied.Finish;
  Collect(Lent, mssEnd, LentPackets);
  Collect(Copied, mssEnd, CopiedPackets);
  Check(Length(LentPackets) = Length(CopiedPackets), 'Lending changed the number of packets, ' + AName);
  for I:=0 to High(LentPackets) do
    Check(SameBytes(LentPackets[I].CopyBytes, CopiedPackets[I].CopyBytes), 'Lending changed the picture, ' + AName);
  Lent:=nil;
  for I:=0 to High(Loans) do
    Check((Loans[I].Released = 1) AND Loans[I].Intact, Format('Picture %d was released %d times, %s', [I, Loans[I].Released, AName]));
  if AMustHold then
    Check(Held > 0, 'The test expects an encoder that holds pictures back');
end;

procedure CheckLoanRules;
var
  Loan: TLoan;
  Planes: TMediaPicturePlanes;
  Picture, Upright, Flipped: IMediaPicture;
  Bytes, Reversed: TBytes;
  I, J, Refused: Integer;
begin
  Bytes:=Pixels(1);
  Refused:=0;
  Loan.Released:=0;
  Loan.Bytes:=Bytes;
  for I:=0 to 3 do
  begin
    Planes:=TMediaFrames.Layout(mpfYUV420P, WIDTH, HEIGHT, @Bytes[0]);
    case I of
      0: Planes.Planes[1].Data:=nil;
      1: Planes.Planes[0].Stride:=WIDTH - 1;
      2: Planes.Count:=2;
      3: Planes.PixelFormat:=mpfNative;
    end;
    try
      Picture:=TMediaFrames.BorrowVideo(Planes, TakeBack, @Loan, TMediaTime.Unknown, TMediaTime.Unknown);
    except
      on E: EFFmpegMediaError do
        Inc(Refused);
    end;
  end;
  Check((Refused = 4) AND (Loan.Released = 0), 'Unusable memory was taken or given back');

  // The same picture stored bottom up.
  Bytes:=nil;
  SetLength(Bytes, WIDTH * HEIGHT * 4);
  Reversed:=nil;
  SetLength(Reversed, Length(Bytes));
  for I:=0 to High(Bytes) do
    Bytes[I]:=(I * 7 + I DIV 1280) AND 255;
  for J:=0 to HEIGHT - 1 do
    Move(Bytes[J * WIDTH * 4], Reversed[(HEIGHT - 1 - J) * WIDTH * 4], WIDTH * 4);
  Upright:=TMediaFrames.Picture(TMediaFrames.CopyVideo(Bytes, WIDTH, HEIGHT, WIDTH * 4, mpfBGRA32, TMediaTime.Unknown));
  Loan.Bytes:=Reversed;
  Loan.Expected:=Copy(Reversed);
  Planes:=TMediaFrames.Layout(mpfBGRA32, WIDTH, HEIGHT, @Reversed[0]);
  Planes.Planes[0].Data:=@Reversed[(HEIGHT - 1) * WIDTH * 4];
  Planes.Planes[0].Stride:=-WIDTH * 4;
  Flipped:=TMediaFrames.BorrowVideo(Planes, TakeBack, @Loan, TMediaTime.FromMicroseconds(40), TMediaTime.FromMicroseconds(20));
  Check((Flipped.PresentationTicks.Value = 40) AND (Flipped.DurationTicks = 20) AND SameBytes(Flipped.CopyBytes, Bytes), 'A bottom-up picture is upside down');
  Check(SameBytes(TMediaTransform.CreateVideo(mpfYUV420P).Convert(Flipped).CopyBytes, TMediaTransform.CreateVideo(mpfYUV420P).Convert(Upright).CopyBytes),
    'A bottom-up picture converts differently');
  Flipped:=nil;
  Check((Loan.Released = 1) AND Loan.Intact, 'A picture that was only read was not given back once');
end;

{$IFDEF MSWINDOWS}
procedure KeepGuarded(AUserData: Pointer);
begin
end;

// The pixels end where the next page must not be touched, and start likewise.
procedure CheckLimits;
const
  FORMATS: Array[0..5] of TMediaPixelFormat = (mpfBGRA32, mpfRGB24, mpfYUV420P, mpfNV12, mpfYUV422P10, mpfP010);
  SIZES: Array[0..4] of Integer = (320, 322, 350, 638, 1918);
  ENCODERS: Array[0..2] of String = ('mpeg2video', 'mpeg4', 'libx264');
var
  Memory, Data: PByte;
  Planes: TMediaPicturePlanes;
  Picture: IMediaPicture;
  Encoder: IMediaVideoEncoder;
  Settings: TMediaVideoEncoding;
  Bytes: TBytes;
  Total: NativeUInt;
  Old: DWORD;
  I, J, K, Place: Integer;
  Stage: String;
begin
  for I:=0 to High(FORMATS) do
    for J:=0 to High(SIZES) do
      // At the end, at the start, and with just as many bytes left as needed.
      for Place:=0 to 2 do
      begin
        Planes:=TMediaFrames.Layout(FORMATS[I], SIZES[J], 98, nil);
        Total:=(NativeUInt(Planes.Size) + 4095) AND NOT NativeUInt(4095);
        Memory:=VirtualAlloc(nil, Total + 8192, MEM_COMMIT OR MEM_RESERVE, PAGE_READWRITE);
        Check(Assigned(Memory), 'No memory');
        FillChar(Memory^, Total + 8192, 90);
        VirtualProtect(Memory, 4096, PAGE_NOACCESS, Old);
        VirtualProtect(Memory + 4096 + Total, 4096, PAGE_NOACCESS, Old);
        Data:=Memory + 4096;
        if Place = 0 then
          Data:=Memory + 4096 + Total - NativeUInt(Planes.Size);
        if Place = 2 then
        begin
          if Total < NativeUInt(Planes.Size) + MEDIA_SPARE_BYTES then
          begin
            VirtualFree(Memory, 0, MEM_RELEASE);
            Continue;
          end;
          Data:=Memory + 4096 + Total - NativeUInt(Planes.Size) - MEDIA_SPARE_BYTES;
        end;
        Planes:=TMediaFrames.Layout(FORMATS[I], SIZES[J], 98, Data);
        if Place = 2 then
          Planes.SpareBytes:=MEDIA_SPARE_BYTES;
        Picture:=TMediaFrames.BorrowVideo(Planes, KeepGuarded, nil, TMediaTime.Unknown, TMediaTime.Unknown);
        Check((Place <> 2) OR (Picture.Planes.Planes[0].Data = Data), 'Safe memory was copied');
        Stage:='convert';
        try
          TMediaTransform.CreateVideo(mpfYUV420P).Convert(Picture);
          Stage:='convert to BGRA';
          TMediaTransform.CreateVideo(mpfBGRA32).Convert(Picture);
          Stage:='scale';
          TMediaTransform.CreateVideo(mpfNV12, 640, 360).Convert(Picture);
          Stage:='copy';
          Bytes:=Picture.CopyBytes;
          for K:=0 to High(ENCODERS) do
          begin
            Stage:='encode with ' + ENCODERS[K];
            Settings:=Encoding(ENCODERS[K]);
            Settings.Width:=SIZES[J];
            Settings.Height:=98;
            if FORMATS[I] = mpfNV12 then
              if ENCODERS[K] = 'libx264' then
                Settings.PixelFormat:=mpfNV12;
            if NOT TryOpen(Settings, mwtGenerate, Encoder) then
              Continue;
            Encoder.SubmitVideo(Picture);
            Encoder.Finish;
            Encoder:=nil;
          end;
        except
          on E: Exception do
            raise Exception.CreateFmt('%s, format %d, width %d, place %d: %s', [Stage, Ord(FORMATS[I]), SIZES[J], Place, E.Message]);
        end;
        Picture:=nil;
        VirtualFree(Memory, 0, MEM_RELEASE);
      end;
end;
{$ENDIF}

procedure CheckKeyframes;
const
  NAMES: Array[0..9] of String = ('mpeg2video', 'mpeg4', 'libx264', 'libx265', 'libsvtav1', 'libvpx-vp9', 'h264_amf', 'hevc_amf', 'h264_nvenc', 'h264_qsv');
  ASKED = 17;
var
  Settings: TMediaVideoEncoding;
  Encoder: IMediaVideoEncoder;
  Packets: TPackets;
  Decoder: IMediaVideoDecoder;
  Picture: IMediaPicture;
  I, J, First, Shown: Integer;
  Tested: String;
begin
  Tested:='';
  for I:=0 to High(NAMES) do
  begin
    Settings:=Encoding(NAMES[I]);
    Settings.KeyframeInterval:=200;
    if NOT TryOpen(Settings, mwtGenerate, Encoder) then
      Continue;
    Packets:=nil;
    for J:=0 to PICTURE_COUNT - 1 do
    begin
      if J = ASKED then
        Encoder.RequestKeyframe;
      Encoder.SubmitVideo(TMediaFrames.CopyVideo(Pixels(J), WIDTH, HEIGHT, WIDTH, mpfYUV420P, TMediaTime.Unknown));
    end;
    Encoder.Finish;
    Collect(Encoder, mssEnd, Packets);
    First:=-1;
    for J:=0 to High(Packets) do
      if Packets[J].Keyframe AND (Packets[J].PresentationTicks.Value = ASKED) then
        First:=J;
    Check(First > 0, 'No keyframe at the requested picture, ' + NAMES[I]);
    // Decoding can begin there.
    Decoder:=TMediaDecoder.CreateVideo(Encoder.Format);
    Shown:=0;
    J:=First;
    repeat
      case Decoder.Receive(Picture) of
        mssOutput:
          begin
            Check(NOT Picture.Damaged, 'The start is damaged, ' + NAMES[I]);
            if Picture.PresentationTicks.Value >= ASKED then
              Inc(Shown);
          end;
        mssNeedsInput:
          if J <= High(Packets) then
          begin
            Check(Decoder.Submit(Packets[J]), 'A hungry decoder refused');
            Inc(J);
          end else
            Decoder.Finish;
        else Break;
      end;
    until False;
    Check(Shown = PICTURE_COUNT - ASKED, Format('%d instead of %d pictures from the keyframe, %s', [Shown, PICTURE_COUNT - ASKED, NAMES[I]]));
    Tested:=Tested + ' ' + NAMES[I];
  end;
  WriteLn('Keyframes on request:', Tested);
end;

procedure CheckBitRate(ALimits: Boolean);
var
  Settings: TMediaVideoEncoding;
  Options: TMediaOptions;
  Encoder: IMediaVideoEncoder;
  Packets: TPackets;
  I: Integer;
  Before, After: Int64;
  Changed: Boolean;
begin
  Check(NOT TMediaEncoder.CreateVideo(Encoding('mpeg2video')).ChangeBitRate(500000), 'MPEG-2 cannot change its rate');
  Settings:=Encoding('libx264');
  Settings.BitRate:=2000000;
  Settings.BFrames:=MEDIA_NO_BFRAMES;
  if ALimits then
  begin
    SetLength(Options, 2);
    Options[0]:=TMediaOption.Create(mosEncoder, 'maxrate', '2000000');
    Options[1]:=TMediaOption.Create(mosEncoder, 'bufsize', '1000000');
    Settings.Options:=Options;
  end;
  if NOT TryOpen(Settings, mwtGenerate, Encoder) then
    Exit;
  Changed:=False;
  for I:=0 to 299 do
  begin
    if I = 100 then
      Changed:=Encoder.ChangeBitRate(400000);
    Encoder.SubmitVideo(TMediaFrames.CopyVideo(Pixels(I), WIDTH, HEIGHT, WIDTH, mpfYUV420P, TMediaTime.Unknown));
  end;
  Encoder.Finish;
  Packets:=nil;
  Collect(Encoder, mssEnd, Packets);
  Before:=0;
  After:=0;
  for I:=0 to High(Packets) do
    if Packets[I].PresentationTicks.Value IN [25..99] then
      Inc(Before, Packets[I].Size)
    else
    if Packets[I].PresentationTicks.Value >= 200 then
      Inc(After, Packets[I].Size);
  WriteLn(Format('x264 limits=%s: %d then %d kbit/s, change accepted=%s', [BoolToStr(ALimits, True), Before * 8 DIV 3000, After * 8 DIV 4000, BoolToStr(Changed, True)]));
  Check(Changed = ALimits, 'Unexpected answer to a new bit rate');
  if Changed then
    Check((Before * 8 DIV 3000 > 900) AND (After * 8 DIV 4000 < 520), 'The bit rate did not follow');
end;

procedure CheckTicks;
var
  Settings: TMediaVideoEncoding;
  Encoder: IMediaVideoEncoder;
  Packets: TPackets;
  Picture: IMediaPicture;
  Seen: Array of Boolean;
  I: Integer;
  Refused: Boolean;
begin
  // Exact times of a 59.94 clock with a hole.
  Settings:=Encoding('mpeg4');
  Settings.FrameRate:=TMediaRate.Create(60000, 1001);
  Settings.TimeBase:=TMediaRate.Create(1, 60000);
  Check(TryOpen(Settings, mwtPreserve, Encoder), 'No MPEG-4 encoder');
  Check(Encoder.Format.TimeBase.Denominator = 60000, 'The time base was not taken');
  for I:=0 to 9 do
    Encoder.SubmitVideoTicks(TMediaFrames.CopyVideo(Pixels(I), WIDTH, HEIGHT, WIDTH, mpfYUV420P, TMediaTime.Unknown), 7 + (I + I DIV 5) * 1001, 1001);
  Refused:=False;
  try
    Encoder.SubmitVideoTicks(TMediaFrames.CopyVideo(Pixels(0), WIDTH, HEIGHT, WIDTH, mpfYUV420P, TMediaTime.Unknown), 7, 1001);
  except
    on E: EFFmpegMediaError do
      Refused:=E.Category = mecInvalidSettings;
  end;
  Check(Refused, 'A time that does not rise was taken');
  Encoder.Finish;
  Packets:=nil;
  Collect(Encoder, mssEnd, Packets);
  Check(Length(Packets) = 10, 'Pictures were lost');
  for I:=0 to 9 do
    Check((Packets[I].PresentationTicks.Value = 7 + (I + I DIV 5) * 1001) AND (Packets[I].DurationTicks = 1001), 'A time changed');

  // Decoded pictures bring their ticks along.
  Settings.EncoderName:='mpeg4';
  Settings.TimeBase:=TMediaRate.Create(1, 30000);
  Encoder:=TMediaEncoder.CreateVideo(Settings, mwtPreserve);
  with TMediaDecoder.CreateVideo(Packets[0].Format) do
  begin
    Submit(Packets[0]);
    Finish;
    Check(Receive(Picture) = mssOutput, 'No picture');
  end;
  Encoder.SubmitVideo(Picture);
  Encoder.Finish;
  Packets:=nil;
  Collect(Encoder, mssEnd, Packets);
  Check((Packets[0].PresentationTicks.Value = 4) AND (Packets[0].DurationTicks = 500), Format('Ticks %d + %d', [Packets[0].PresentationTicks.Value, Packets[0].DurationTicks]));

  // Fixed rate with reordering: ticks count pictures.
  Settings:=Encoding('mpeg2video');
  Settings.BFrames:=2;
  Encoder:=TMediaEncoder.CreateVideo(Settings, mwtFixedRate);
  for I:=0 to 19 do
    Encoder.SubmitVideoTicks(TMediaFrames.CopyVideo(Pixels(I), WIDTH, HEIGHT, WIDTH, mpfYUV420P, TMediaTime.Unknown), 100 + I, 1);
  Encoder.Finish;
  Packets:=nil;
  Collect(Encoder, mssEnd, Packets);
  Seen:=nil;
  SetLength(Seen, 20);
  for I:=0 to High(Packets) do
    Seen[Packets[I].PresentationTicks.Value - 100]:=True;
  for I:=0 to 19 do
    Check(Seen[I] AND (Length(Packets) = 20), 'A picture number is missing');

  Refused:=False;
  try
    TMediaEncoder.CreateVideo(Settings).SubmitVideoTicks(Picture, 0, 1);
  except
    on E: EFFmpegMediaError do
      Refused:=E.Category = mecInvalidSettings;
  end;
  Check(Refused, 'Generated timing took ticks');
end;

procedure CheckPackets;
var
  Encoder: IMediaEncoder;
  Settings: TMediaAudioEncoding;
  Packets: TPackets;
  First: IMediaTrackFormat;
  Packet: IMediaPacket;
  Data: IMediaPacketData;
  Bytes: TBytes;
  I: Integer;
begin
  // FLAC only knows its final headers at the end.
  Settings:=TMediaAudioEncoding.FLAC(48000, 2);
  Encoder:=TMediaEncoder.CreateAudio(Settings);
  First:=Encoder.Format;
  SetLength(Bytes, 48000 * 4);
  for I:=0 to High(Bytes) do
    Bytes[I]:=(I * I) SHR 9;
  Encoder.SubmitAudio(TMediaFrames.CopyAudio(Bytes, 48000, 48000, msfS16, TMediaChannelLayout.Stereo, TMediaTime.Unknown));
  Encoder.Finish;
  Packets:=nil;
  Collect(Encoder, mssEnd, Packets);
  Check((Packets[0].Format = First) AND (Packets[High(Packets)].Format <> First) AND (Encoder.Format = Packets[High(Packets)].Format), 'New headers brought no new format');
  Check(NOT SameBytes(First.CopyExtraData, Encoder.Format.CopyExtraData) AND (Length(Encoder.Format.CopyExtraData) = Length(First.CopyExtraData)) AND
    (Encoder.Format.SampleRate = 48000), 'The new headers are wrong');

  Data:=TMediaPackets.Data(Packets[0]);
  Bytes:=Packets[0].CopyBytes;
  Check((Length(Bytes) = Data.Size) AND CompareMem(Data.Data, @Bytes[0], Data.Size), 'Packet data is elsewhere');
  Packet:=TMediaPackets.Create(First, Data.Data, Data.Size, TMediaOptionalInt64.Create(5), TMediaOptionalInt64.Create(4), 3, True);
  Check(SameBytes(Packet.CopyBytes, Bytes) AND (Packet.PresentationTicks.Value = 5) AND (Packet.DecodeTicks.Value = 4) AND (Packet.DurationTicks = 3) AND
    Packet.Keyframe, 'A packet from memory is wrong');
  Check(TMediaPackets.Data(Packet).Data <> Data.Data, 'A packet from memory was not copied');
end;

begin
  try
    CheckLoanRules;
    CheckLending('mpeg2video', 1, False);
    // Encodes whole pictures on several threads and releases them there.
    CheckLending('ffvhuff', 4, True);
    CheckLending('libx264', 1, False);
    CheckTicks;
    CheckPackets;
    CheckBitRate(True);
    CheckBitRate(False);
    CheckKeyframes;
{$IFDEF MSWINDOWS}
    CheckLimits;
{$ENDIF}
    WriteLn('PASS: lent memory, keyframes, bit rate, ticks and packet data');
  except
    on E: Exception do
    begin
      WriteLn('FAIL: ', E.ClassName, ': ', E.Message);
      ExitCode:=1;
    end;
  end;
end.
