program MediaIntraFramesSmoke;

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
  TFFmpeg.Media.Writer,
  MediaTestSupport;

const
  FRAME_COUNT = 61;

procedure Check(ACondition: Boolean; const AMessage: String);
begin
  if NOT ACondition then raise Exception.Create(AMessage);
  WriteLn('PASS ', AMessage);
end;

function Settings(ABFrames: Integer; AClosedGOP: Boolean = False): TMediaWriterSettings;
var
  Video: TMediaVideoEncoding;
begin
  Result:=Default(TMediaWriterSettings);
  Result.MuxerName:='mpeg2video';
  Result.TimeoutMilliseconds:=30000;
  Video:=TMediaVideoEncoding.H264(64, 48, TMediaRate.Create(25, 1));
  Check(NOT Video.ClosedGOP, 'default encoding retains the encoder GOP policy');
  Video.EncoderName:='mpeg2video';
  Video.ClosedGOP:=AClosedGOP;
  if AClosedGOP then
    Video.Options:=[TMediaOption.Create(mosEncoder, 'sc_threshold', '1000000000')];
  Video.BitRate:=300000;
  Video.Options:=Video.Options + [TMediaOption.Create(mosEncoder, 'g', '15'), TMediaOption.Create(mosEncoder, 'bf', IntToStr(ABFrames))];
  Video.IntraFrames:=[17, 18, 42, 43];
  Result.Video:=Video;
end;

function Frame(AIndex: Integer): IMediaVideoFrame;
var
  Bytes: TBytes;
  X, Y, P: Integer;
begin
  SetLength(Bytes, 64 * 48 * 3);
  for Y:=0 to 47 do
    for X:=0 to 63 do
    begin
      P:=(Y * 64 + X) * 3;
      Bytes[P]:=(X * 2 + AIndex) MOD 240;
      Bytes[P + 1]:=(Y * 3 + AIndex) MOD 240;
      Bytes[P + 2]:=(X + Y + AIndex * 2) MOD 240;
    end;
  Result:=TMediaFrames.CopyVideo(Bytes, 64, 48, 64 * 3, mpfRGB24, TMediaTime.Unknown);
end;

procedure NoSibling(const AFilename: String);
var
  Search: TSearchRec;
begin
  if FindFirst(AFilename + '.tffmpeg-*', faAnyFile, Search) = 0 then
  begin
    FindClose(Search);
    raise Exception.Create('Unfinished writer sibling remains.');
  end;
end;

procedure Inspect(const AFilename: String; ABFrames: Integer; AClosedGOP: Boolean);
var
  Bytes: TBytes;
  Types: Array[0..1023] of Integer;
  Ordinal, MaxReference, Reference, Kind, I, PCount, BCount, ICount, Decoded, OpenGOPs: Integer;
  Reader: IMediaReader;
  ReaderSettings: TMediaReaderSettings;
  Sample: IMediaSample;
  Input: TFileStream;

  procedure FlushGOP;
  var
    J: Integer;
  begin
    for J:=0 to MaxReference do
    begin
      Check(Types[J] <> 0, 'GOP display references contain no holes');
      if (Ordinal = 17) OR (Ordinal = 18) OR (Ordinal = 42) OR (Ordinal = 43) then
        Check(Types[J] = 1, 'requested display picture is intra at ' + IntToStr(Ordinal));
      Inc(Ordinal);
    end;
    FillChar(Types, SizeOf(Types), 0);
    MaxReference:=-1;
  end;

begin
  Input:=TFileStream.Create(AFilename, fmOpenRead OR fmShareDenyWrite);
  try
    Check((Input.Size > 0) AND (Input.Size <= 1048576), 'smoke bitstream stays within its inspection bound');
    SetLength(Bytes, Integer(Input.Size));
    Input.ReadBuffer(Bytes[0], Length(Bytes));
  finally
    Input.Free;
  end;
  Ordinal:=0;
  MaxReference:=-1;
  ICount:=0;
  OpenGOPs:=0;
  PCount:=0;
  BCount:=0;
  FillChar(Types, SizeOf(Types), 0);
  for I:=0 to Length(Bytes) - 8 do
    if (Bytes[I] = 0) AND (Bytes[I + 1] = 0) AND (Bytes[I + 2] = 1) then
    begin
      if Bytes[I + 3] = $B8 then
      begin
        FlushGOP;
        if (Bytes[I + 7] AND $40) = 0 then
          Inc(OpenGOPs);
      end;
      if Bytes[I + 3] = 0 then
      begin
        Reference:=Bytes[I + 4] * 4 + (Bytes[I + 5] SHR 6);
        Kind:=(Bytes[I + 5] SHR 3) AND 7;
        Check((Kind >= 1) AND (Kind <= 3) AND (Types[Reference] = 0), 'coded picture type and display reference are valid');
        Types[Reference]:=Kind;
        if Reference > MaxReference then MaxReference:=Reference;
        case Kind of
          1: Inc(ICount);
          2: Inc(PCount);
          3: Inc(BCount);
        end;
      end;
    end;
  FlushGOP;
  Check((Ordinal = FRAME_COUNT) AND (ICount < FRAME_COUNT DIV 2) AND (PCount > 0), 'intra requests preserve count and inter-picture compression');
  Check((ABFrames = 0) = (BCount = 0), 'configured B-picture policy survives selected intra requests');
  if AClosedGOP then
    Check(OpenGOPs = 0, 'closed GOP requests produce independent MPEG-2 groups')
  else if ABFrames > 0 then
    Check(OpenGOPs > 0, 'default B-picture encoding retains open groups');
  ReaderSettings:=TMediaReaderSettings.Default;
  ReaderSettings.AudioStreamIndex:=-2;
  Reader:=TMediaReader.OpenFile(AFilename, ReaderSettings);
  try
    Decoded:=0;
    while Reader.ReadSample(Sample) = mrsSample do
    begin
      Inc(Decoded);
      Sample:=nil;
    end;
    Check(Decoded = FRAME_COUNT, 'all requested and surrounding pictures decode and drain');
  finally
    Reader.Close;
  end;
end;

procedure Encode(const AFilename: String; ABFrames: Integer; AClosedGOP: Boolean = False);
var
  Config: TMediaWriterSettings;
  Video: TMediaVideoEncoding;
  Indices: TMediaFrameIndices;
  Writer: IMediaWriter;
  I: Integer;
begin
  Config:=Settings(ABFrames, AClosedGOP);
  Video:=Config.Video;
  Indices:=Video.IntraFrames;
  Indices[0]:=1;
  Check(Video.IntraFrames[0] = 17, 'intra-frame getter returns an independent array');
  Video.IntraFrames:=Indices;
  Indices[0]:=0;
  Check(Video.IntraFrames[0] = 1, 'intra-frame setter captures its input');
  Writer:=TMediaWriter.OpenFile(AFilename, Config);
  try
    Video.IntraFrames:=[0];
    Config.Video:=Video;
    for I:=0 to FRAME_COUNT - 1 do Writer.SubmitVideo(Frame(I));
    Writer.Finish;
  finally
    Writer.Abort;
  end;
  NoSibling(AFilename);
  Inspect(AFilename, ABFrames, AClosedGOP);
end;

procedure RejectPlans(const ARoot: String);
var
  Config: TMediaWriterSettings;
  Video: TMediaVideoEncoding;
  Writer: IMediaWriter;
  Target: String;
  I: Integer;
  Rejected: Boolean;
begin
  Target:=IncludeTrailingPathDelimiter(ARoot) + 'invalid.m2v';
  for I:=0 to 4 do
  begin
    Config:=Settings(0);
    Video:=Config.Video;
    case I of
      0: Video.IntraFrames:=[-1];
      1: Video.IntraFrames:=[2, 2];
      2: Video.IntraFrames:=[2, 1];
      3: Video.Enabled:=False;
      4: Video.Options:=[TMediaOption.Create(mosEncoder, 'flags', '+cgop')];
    end;
    Config.Video:=Video;
    Rejected:=False;
    try
      Writer:=TMediaWriter.OpenFile(Target, Config);
    except
      on E: EFFmpegMediaError do Rejected:=E.Category = mecInvalidSettings;
    end;
    Check(Rejected AND NOT Assigned(Writer) AND NOT FileExists(Target), 'invalid intra plan fails before creating an output');
    NoSibling(Target);
  end;
  Config:=Settings(0);
  Writer:=TMediaWriter.OpenFile(Target, Config);
  try
    Writer.SubmitVideo(Frame(0));
    Rejected:=False;
    try
      Writer.Finish;
    except
      on E: EFFmpegMediaError do Rejected:=(E.Category = mecInvalidSettings) AND (Writer.State = mwsFailed);
    end;
    Check(Rejected AND NOT FileExists(Target), 'unsubmitted intra request prevents atomic output publication');
    NoSibling(Target);
  finally
    Writer.Abort;
  end;
end;

var
  Root: String;
  Directory: TMediaTestDirectory;
  Marker: TStringList;
begin
  try
    if ParamCount > 1 then raise Exception.Create('Supply an optional fresh owned test directory.');
    Directory:=nil;
    try
      if ParamCount = 0 then
      begin
        Directory:=TMediaTestDirectory.Create;
        Root:=Directory.Path;
      end else
      begin
        Root:=ExpandFileName(ParamStr(1));
        Check(NOT DirectoryExists(Root) AND NOT FileExists(Root), 'intra-frame smoke requires a fresh directory');
        ForceDirectories(Root);
      end;
      Marker:=TStringList.Create;
      try
        Marker.Add('Owned encoder regression outputs.');
        Marker.SaveToFile(IncludeTrailingPathDelimiter(Root) + 'tffmpeg-intra-frame-smoke.txt');
      finally
        Marker.Free;
      end;
      RejectPlans(Root);
      Encode(IncludeTrailingPathDelimiter(Root) + 'bf0.m2v', 0);
      Encode(IncludeTrailingPathDelimiter(Root) + 'bf3.m2v', 3);
      Encode(IncludeTrailingPathDelimiter(Root) + 'closed-bf0.m2v', 0, True);
      Encode(IncludeTrailingPathDelimiter(Root) + 'closed-bf3.m2v', 3, True);
    finally
      Directory.Free;
    end;
  except
    on E: Exception do
    begin
      WriteLn(E.ClassName, ': ', E.Message);
      Halt(1);
    end;
  end;
end.
