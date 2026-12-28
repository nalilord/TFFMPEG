program MediaMPEG2CursorSmoke;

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
  MediaTestSupport,
  MediaVideoFixtures,
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Streams,
  TFFmpeg.Media.Reader,
  TFFmpeg.Media.Writer,
  TFFmpeg.Media.MPEG2Index,
  TFFmpeg.Media.VideoCursor;

type
  TStopScanToken = class(TInterfacedObject, IMediaCancellationToken)
  private
    FChecks: Integer;
  public
    function IsCancellationRequested: Boolean;
    procedure ThrowIfCancellationRequested(const AOperation: String);
  end;

function TStopScanToken.IsCancellationRequested: Boolean;
begin
  Result:=FChecks >= 2;
end;

procedure TStopScanToken.ThrowIfCancellationRequested(const AOperation: String);
begin
  Inc(FChecks);
  if IsCancellationRequested then raise EMediaCancelled.Create(AOperation);
end;

procedure Check(ACondition: Boolean; const AMessage: String);
begin
  if NOT ACondition then raise Exception.Create(AMessage);
  WriteLn('PASS ', AMessage);
end;

procedure Code(AStream: TStream; ACode: Byte; const AHeader: Array of Byte);
const
  Prefix: Array[0..2] of Byte = (0, 0, 1);
begin
  AStream.WriteBuffer(Prefix, SizeOf(Prefix));
  AStream.WriteBuffer(ACode, 1);
  if Length(AHeader) > 0 then AStream.WriteBuffer(AHeader[0], Length(AHeader));
end;

procedure Group(AStream: TStream; AClosed: Boolean);
var
  Flag: Byte;
begin
  Flag:=0;
  if AClosed then Flag:=$40;
  Code(AStream, $B3, [$11, $22, $33, $44, $55, $66, $77, $88]);
  Code(AStream, $B5, [$10, $11, $22, $33, $44, $55]);
  Code(AStream, $B8, [0, 0, $08, Flag]);
end;

procedure Picture(AStream: TStream; AReference, AKind: Integer; AStructure: Byte = 3);
begin
  Code(AStream, 0, [Byte(AReference SHR 2), Byte(((AReference AND 3) SHL 6) OR (AKind SHL 3)), $FF, $FF]);
  Code(AStream, $B5, [$80, $11, AStructure, $40, $80]);
  Code(AStream, 1, [$7F, $FF, $FF]);
end;

function HeaderFixture(APadding: Boolean; out ASecond, AThird: Int64): IMediaInputStream;
var
  Stream: TMemoryStream;
  Padding: TBytes;
begin
  Stream:=TMemoryStream.Create;
  try
    Group(Stream, True);
    Picture(Stream, 0, 1);
    Picture(Stream, 3, 2);
    Picture(Stream, 1, 3);
    Picture(Stream, 2, 3);
    if APadding then
    begin
      SetLength(Padding, 65534 - Integer(Stream.Position));
      FillChar(Padding[0], Length(Padding), $FF);
      Stream.WriteBuffer(Padding[0], Length(Padding));
    end;
    ASecond:=Stream.Position;
    Group(Stream, False);
    Picture(Stream, 2, 1);
    Picture(Stream, 0, 3);
    Picture(Stream, 1, 3);
    Picture(Stream, 5, 2);
    Picture(Stream, 3, 3);
    Picture(Stream, 4, 3);
    AThird:=Stream.Position;
    Group(Stream, True);
    Picture(Stream, 0, 1);
    Picture(Stream, 3, 2);
    Picture(Stream, 1, 3);
    Picture(Stream, 2, 3);
    Code(Stream, $B7, []);
    Result:=TMediaInputStreams.Take(Stream);
    Stream:=nil;
  finally
    Stream.Free;
  end;
end;

procedure HeaderCases;
var
  Input, Window: IMediaInputStream;
  Index: TMediaMPEG2FrameIndex;
  Anchor: TMediaMPEG2Anchor;
  Second, Third, Scanned: Int64;
  Failed: Boolean;
  Value: Byte;
begin
  Input:=HeaderFixture(False, Second, Third);
  Index:=TMediaMPEG2FrameIndex.Create(Input);
  try
    Index.ScanThrough(20);
    Check(Index.Complete AND (Index.KnownFrames = 14), 'header index counts displayed frame pictures across three GOPs');
    Anchor:=Index.AnchorFor(4);
    Check((Anchor.FByteOffset = 0) AND (Anchor.FFirstFrame = 0), 'leading open-GOP B pictures retain the preceding restart');
    Anchor:=Index.AnchorFor(6);
    Check((Anchor.FByteOffset = Second) AND (Anchor.FFirstFrame = 6), 'open-GOP restart begins at its I picture after omitted leading B pictures');
    Anchor:=Index.AnchorFor(10);
    Check((Anchor.FByteOffset = Third) AND (Anchor.FFirstFrame = 10), 'closed-GOP restart uses the complete displayed group');
    Window:=TMediaInputStreams.Window(Input, Third);
    Window.Seek(3, soBeginning);
    Window.Read(Value, 1);
    Check((Value = $B3) AND (Window.Size = Input.Size - Third), 'input window has independent byte-zero origin and exact remaining size');
    Failed:=False;
    try
      Window.Seek(-1, soBeginning);
    except
      on EStreamError do Failed:=True;
    end;
    Check(Failed, 'input window refuses a seek before its captured range');
  finally
    Index.Free;
  end;
  Window:=nil;
  Input:=HeaderFixture(True, Second, Third);
  Index:=TMediaMPEG2FrameIndex.Create(Input);
  try
    Failed:=False;
    try
      Index.ScanThrough(12, TStopScanToken.Create);
    except
      on EMediaCancelled do Failed:=True;
    end;
    Scanned:=Index.ScannedBytes;
    Check(Failed AND (Scanned = 65536), 'cancellation retains one completed scan chunk across a split start code');
    Index.ScanThrough(12);
    Anchor:=Index.AnchorFor(12);
    Check((Index.ScannedBytes > Scanned) AND (Anchor.FByteOffset = Third) AND (Anchor.FFirstFrame = 10),
      'a fresh request resumes cancelled indexing and finds the same closed-GOP restart');
  finally
    Index.Free;
  end;
end;

procedure InvalidCase(ADuplicate, AField: Boolean);
var
  Stream: TMemoryStream;
  Input: IMediaInputStream;
  Index: TMediaMPEG2FrameIndex;
  Failed: Boolean;
begin
  Stream:=TMemoryStream.Create;
  try
    Group(Stream, True);
    if AField then Picture(Stream, 0, 1, 1) else Picture(Stream, 0, 1);
    if ADuplicate then Picture(Stream, 0, 2) else Picture(Stream, 2, 2);
    Code(Stream, $B7, []);
    Input:=TMediaInputStreams.Take(Stream);
    Stream:=nil;
  finally
    Stream.Free;
  end;
  Index:=TMediaMPEG2FrameIndex.Create(Input);
  try
    Failed:=False;
    try
      Index.ScanThrough(20);
    except
      on EFFmpegMediaError do Failed:=True;
    end;
    Check(Failed, 'ambiguous temporal references or field pictures are refused by indexed mode');
  finally
    Index.Free;
  end;
end;

procedure NativeCases(const ADirectory: String);
const
  FRAME_COUNT = 128;
var
  Filename: String;
  Settings: TMediaWriterSettings;
  Video: TMediaVideoEncoding;
  Writer: IMediaWriter;
  ReaderSettings: TMediaReaderSettings;
  Sequential, Indexed: TMediaVideoCursor;
  Reference: Array of TBytes;
  Bytes, Expected: TBytes;
  I, J, Pass: Integer;
  Before: Int64;
  Failed: Boolean;
begin
  ForceDirectories(ADirectory);
  Filename:=IncludeTrailingPathDelimiter(ADirectory) + 'indexed.m2v';
  Settings:=Default(TMediaWriterSettings);
  Settings.MuxerName:='mpeg2video';
  Settings.TimeoutMilliseconds:=10000;
  Settings.Timing:=mwtGenerate;
  Video:=TMediaVideoEncoding.H264(32, 32, TMediaRate.Create(25, 1));
  Video.EncoderName:='mpeg2video';
  Video.BitRate:=400000;
  Video.Options:=[TMediaOption.Create(mosEncoder, 'g', '15'), TMediaOption.Create(mosEncoder, 'bf', '3'),
    TMediaOption.Create(mosEncoder, 'minrate', '400000'), TMediaOption.Create(mosEncoder, 'maxrate', '400000'),
    TMediaOption.Create(mosEncoder, 'bufsize', '1835008')];
  Settings.Video:=Video;
  Writer:=TMediaWriter.OpenFile(Filename, Settings);
  try
    SetLength(Bytes, 32 * 32 * 3);
    for I:=0 to FRAME_COUNT - 1 do
    begin
      for J:=0 to 32 * 32 - 1 do
      begin
        Bytes[J * 3]:=Byte((I * 7 + J MOD 32) MOD 256);
        Bytes[J * 3 + 1]:=Byte((I * 11 + (J DIV 32) * 2) MOD 256);
        Bytes[J * 3 + 2]:=Byte((I * 13 + J MOD 17) MOD 256);
      end;
      Writer.SubmitVideo(TMediaFrames.CopyVideo(Bytes, 32, 32, 96, mpfRGB24, TMediaTime.FromMicroseconds(Int64(I) * 40000)));
    end;
    Writer.Finish;
  except
    Writer.Abort;
    raise;
  end;
  Writer:=nil;
  ReaderSettings:=TMediaReaderSettings.Default;
  ReaderSettings.AudioStreamIndex:=-2;
  ReaderSettings.PixelFormat:=mpfRGB24;
  SetLength(Reference, FRAME_COUNT);
  Sequential:=TMediaVideoCursor.CreateStream(TMediaInputStreams.Take(TFileStream.Create(Filename, fmOpenRead OR fmShareDenyWrite)), ReaderSettings);
  try
    for I:=0 to FRAME_COUNT - 1 do Reference[I]:=Sequential.FrameAt(I).CopyBytes;
  finally
    Sequential.Free;
  end;
  for Pass:=0 to 1 do
  begin
    if Pass = 0 then Indexed:=TMediaVideoCursor.Create(ReadVideoBytes(Filename), ReaderSettings, True)
    else Indexed:=TMediaVideoCursor.CreateStream(TMediaInputStreams.Take(TFileStream.Create(Filename, fmOpenRead OR fmShareDenyWrite)), ReaderSettings, True);
    try
      Before:=Indexed.DecodedFrames;
      if Pass = 1 then Indexed.PrepareSeek(117);
      Bytes:=Indexed.FrameAt(117).CopyBytes;
      Expected:=Reference[117];
      Check((Length(Bytes) = Length(Expected)) AND CompareMem(@Bytes[0], @Expected[0], Length(Expected)), 'indexed forward jump equals sequential pixels');
      Check(Indexed.DecodedFrames - Before < 40, 'distant jump decodes a nearby GOP rather than every preceding picture');
      for I:=FRAME_COUNT - 1 downto 0 do
      begin
        Bytes:=Indexed.FrameAt(I).CopyBytes;
        Expected:=Reference[I];
        if (Length(Bytes) <> Length(Expected)) OR NOT CompareMem(@Bytes[0], @Expected[0], Length(Expected)) then
          raise Exception.CreateFmt('Indexed pixels differ at displayed frame %d, source pass %d.', [I, Pass]);
      end;
      Check(True, 'every backward frame, including leading B pictures and the final GOP, equals sequential decoding');
      Failed:=False;
      try
        Indexed.FrameAt(FRAME_COUNT);
      except
        on EFFmpegMediaError do Failed:=True;
      end;
      Check(Failed, 'indexed cursor refuses a frame beyond complete EOF');
      Bytes:=Indexed.FrameAt(64).CopyBytes;
      Expected:=Reference[64];
      Check(CompareMem(@Bytes[0], @Expected[0], Length(Expected)), 'indexed cursor recovers after EOF refusal');
    finally
      Indexed.Free;
    end;
  end;
end;

var
  Directory: TMediaTestDirectory;
begin
  try
    HeaderCases;
    InvalidCase(True, False);
    InvalidCase(False, False);
    InvalidCase(False, True);
    if ParamCount > 1 then raise Exception.Create('Supply an optional fresh owned fixture directory.');
    if ParamCount = 1 then
      NativeCases(ParamStr(1))
    else
    begin
      Directory:=TMediaTestDirectory.Create;
      try
        NativeCases(Directory.Path);
      finally
        Directory.Free;
      end;
    end;
  except
    on E: Exception do
    begin
      WriteLn(E.ClassName, ': ', E.Message);
      ExitCode:=1;
    end;
  end;
end.
