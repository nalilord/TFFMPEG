program MediaVideoSegmentSmoke;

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
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Writer,
  TFFmpeg.Media.Reader,
  TFFmpeg.Media.Images,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.VideoSegment;

procedure Check(ACondition: Boolean; const AMessage: String);
begin
  if NOT ACondition then raise Exception.Create(AMessage);
  WriteLn('PASS ', AMessage);
end;

type
  TCancelProgress = class
    FSource: IMediaCancellationSource;
    procedure Progress(const AValue: TMediaProgress);
  end;

procedure TCancelProgress.Progress(const AValue: TMediaProgress);
begin
  if AValue.Stage = mpsProcessing then FSource.Cancel;
end;

function CountFiles(const ARoot: String): Integer;
var
  Search: TSearchRec;
begin
  Result:=0;
  if FindFirst(IncludeTrailingPathDelimiter(ARoot) + '*', faAnyFile, Search) <> 0 then
    raise Exception.Create('Cannot enumerate test files');
  try
    repeat
      if (Search.Attr AND faDirectory) = 0 then Inc(Result);
    until FindNext(Search) <> 0;
  finally
    FindClose(Search);
  end;
end;

procedure Run(const ARoot: String);
var
  Root, Source, Target: String;
  Writer: IMediaWriter;
  WriterSettings: TMediaWriterSettings;
  Video: TMediaVideoEncoding;
  Settings: TMediaVideoSegmentSettings;
  Converted: TMediaVideoSegmentResult;
  Reader: IMediaReader;
  ReaderSettings: TMediaReaderSettings;
  Sample: IMediaSample;
  Frame: IMediaVideoFrame;
  Stream: TMediaStreamInfo;
  Status: TMediaReadStatus;
  Bytes, Existing: TBytes;
  I, Count, BeforeFiles: Integer;
  Failed: Boolean;
  Cancel: TCancelProgress;
  Guard: TFileStream;
begin
  Root:=IncludeTrailingPathDelimiter(ARoot);
  ForceDirectories(Root);
  Source:=Root + 'source.mp4';
  WriteTwoColorVideo(Source);
  Settings:=Default(TMediaVideoSegmentSettings);
  Settings.FInput:=TMediaInputSettings.Default;
  Settings.FVideoStreamIndex:=-1;
  Settings.FStart:=TMediaTime.FromMicroseconds(700000);
  Settings.FDuration:=TMediaTime.FromMicroseconds(300000);
  Settings.FImage:=TMediaImageSettings.Default;
  Settings.FImage.Width:=32;
  Settings.FImage.Height:=32;
  Settings.FOutput:=Default(TMediaWriterSettings);
  Settings.FOutput.MuxerName:='mpeg2video';
  Settings.FOutput.TimeoutMilliseconds:=10000;
  Video:=TMediaVideoEncoding.H264(32, 32, TMediaRate.Create(25, 1));
  Video.EncoderName:='mpeg2video';
  Video.BitRate:=400000;
  Video.PixelAspect:=TMediaRate.Create(16, 9);
  Video.Options:=[TMediaOption.Create(mosEncoder, 'g', '15'), TMediaOption.Create(mosEncoder, 'bf', '3'),
    TMediaOption.Create(mosEncoder, 'minrate', '400000'), TMediaOption.Create(mosEncoder, 'maxrate', '400000'),
    TMediaOption.Create(mosEncoder, 'bufsize', '1835008')];
  Settings.FOutput.Video:=Video;
  Target:=Root + 'segment.m2v';
  Converted:=TMediaVideoSegment.ConvertFile(Source, Target, Settings);
  Check((Converted.FFrames = 8) AND (Converted.FTailPadding.Microseconds = 20000), 'segment produces exact CFR count and explicit tail padding');
  ReaderSettings:=TMediaReaderSettings.Default;
  ReaderSettings.AudioStreamIndex:=-2;
  Reader:=TMediaReader.OpenFile(Target, ReaderSettings);
  try
    for Stream IN Reader.Info.Streams do
      Check((Stream.Kind = mkVideo) AND (Stream.CodecName = 'mpeg2video'), 'output contains only MPEG-2 video');
    Count:=0;
    while True do
    begin
      Status:=Reader.ReadSample(Sample);
      if Status = mrsEndOfInput then Break;
      Check(Status = mrsSample, 'output frame decodes');
      Frame:=Sample AS IMediaVideoFrame;
      Bytes:=Frame.CopyBytes;
      if Count < 3 then Check(Bytes[2] > Bytes[0] + 100, 'trim starts on the held red source frame')
      else Check(Bytes[0] > Bytes[2] + 100, 'CFR transition selects the blue source frame');
      Inc(Count);
    end;
    Check(Count = 8, 'encoder draining retains every reordered MPEG-2 picture');
    for Stream IN Reader.Info.Streams do
      Check(Stream.DisplayAspect.Known AND (Stream.DisplayAspect.Compare(TMediaRate.Create(16, 9)) = 0), 'pixel aspect survives elementary-stream output');
  finally
    Reader.Close;
  end;
  Settings.FRepeatDuration:=TMediaTime.FromMicroseconds(1600000);
  Settings.FStart:=TMediaTime.FromMicroseconds(3100000);
  Settings.FDuration:=TMediaTime.FromMicroseconds(3250000);
  Target:=Root + 'repeated.m2v';
  Converted:=TMediaVideoSegment.ConvertFile(Source, Target, Settings);
  Check((Converted.FFrames = 82) AND (Converted.FTailPadding.Microseconds = 30000),
    'repeat source supports elapsed offsets beyond one cycle and an exact partial output tail');
  Reader:=TMediaReader.OpenFile(Target, ReaderSettings);
  try
    Count:=0;
    while True do
    begin
      Status:=Reader.ReadSample(Sample);
      if Status = mrsEndOfInput then Break;
      Check(Status = mrsSample, 'repeated output frame decodes');
      Frame:=Sample AS IMediaVideoFrame;
      Bytes:=Frame.CopyBytes;
      if (3100000 + Int64(Count) * 40000) MOD 1600000 < 800000 then
        Check(Bytes[2] > Bytes[0] + 100, 'independent repeated timeline selects the red source frame')
      else
        Check(Bytes[0] > Bytes[2] + 100, 'independent repeated timeline selects the blue source frame');
      Inc(Count);
    end;
    Check(Count = 82, 'repeated output drains all complete and partial-cycle pictures');
  finally
    Reader.Close;
  end;
  Settings.FRepeatDuration:=TMediaTime.FromMicroseconds(2000000);
  Target:=Root + 'invalid-repeat.m2v';
  Failed:=False;
  try
    TMediaVideoSegment.ConvertFile(Source, Target, Settings);
  except
    on EFFmpegMediaError do Failed:=True;
  end;
  Check(Failed AND NOT FileExists(Target), 'repeat refuses a declared cycle extending beyond actual source coverage');
  Settings.FRepeatDuration:=TMediaTime.FromMicroseconds(1600000);
  Cancel:=TCancelProgress.Create;
  try
    Cancel.FSource:=TMediaCancellation.CreateSource;
    Target:=Root + 'cancelled-repeat.m2v';
    BeforeFiles:=CountFiles(Root);
    Failed:=False;
    try
      TMediaVideoSegment.ConvertFile(Source, Target, Settings, Cancel.Progress, Cancel.FSource.Token);
    except
      on EMediaCancelled do Failed:=True;
    end;
    Check(Failed AND NOT FileExists(Target) AND (CountFiles(Root) = BeforeFiles),
      'active repeat cancellation removes only its owned output stage');
    Guard:=TFileStream.Create(Source, fmOpenReadWrite OR fmShareExclusive);
    Guard.Free;
    Check(True, 'repeat cancellation releases every source reader and protection handle');
  finally
    Cancel.Free;
  end;
  Settings.FRepeatDuration:=TMediaTime.Unknown;
  Settings.FStart:=TMediaTime.FromMicroseconds(700000);
  Target:=Root + 'too-long.m2v';
  Settings.FDuration:=TMediaTime.FromSeconds(10);
  Failed:=False;
  try
    TMediaVideoSegment.ConvertFile(Source, Target, Settings);
  except
    on EFFmpegMediaError do Failed:=True;
  end;
  Check(Failed AND NOT FileExists(Target), 'insufficient source coverage leaves no committed output');
  Settings.FDuration:=TMediaTime.FromMicroseconds(300000);
  Target:=Root + 'foreign.m2v';
  Guard:=TFileStream.Create(Target, fmCreate);
  try
    Guard.WriteBuffer(Bytes[0], Length(Bytes));
  finally
    Guard.Free;
  end;
  Failed:=False;
  try
    TMediaVideoSegment.ConvertFile(Source, Target, Settings);
  except
    on EFFmpegMediaError do Failed:=True;
  end;
  Existing:=ReadVideoBytes(Target);
  Check(Failed AND (Length(Existing) = Length(Bytes)) AND CompareMem(@Existing[0], @Bytes[0], Length(Bytes)),
    'existing output is preserved');
  Cancel:=TCancelProgress.Create;
  try
    Cancel.FSource:=TMediaCancellation.CreateSource;
    Target:=Root + 'cancelled.m2v';
    BeforeFiles:=CountFiles(Root);
    Failed:=False;
    try
      TMediaVideoSegment.ConvertFile(Source, Target, Settings, Cancel.Progress, Cancel.FSource.Token);
    except
      on EMediaCancelled do Failed:=True;
    end;
    Check(Failed AND NOT FileExists(Target), 'active cancellation aborts the owned writer stage');
    Check(CountFiles(Root) = BeforeFiles, 'cancelled segment leaves no owned staging file');
  finally
    Cancel.Free;
  end;
  Source:=Root + 'short-fast.mp4';
  WriterSettings:=TMediaWriterSettings.H264MP4(32, 32, TMediaRate.Create(100, 1));
  Writer:=TMediaWriter.OpenFile(Source, WriterSettings);
  try
    SetLength(Bytes, 32 * 32 * 3);
    FillChar(Bytes[0], Length(Bytes), 0);
    for I:=0 to 2 do
      Writer.SubmitVideo(TMediaFrames.CopyVideo(Bytes, 32, 32, 96, mpfRGB24, TMediaTime.FromMicroseconds(I * 10000)));
    Writer.Finish;
  except
    Writer.Abort;
    raise;
  end;
  Writer:=nil;
  Settings.FStart:=TMediaTime.FromMicroseconds(0);
  Settings.FDuration:=TMediaTime.FromMicroseconds(25000);
  Target:=Root + StringOfChar('x', 128) + '-valid-subframe.m2v';
  Converted:=TMediaVideoSegment.ConvertFile(Source, Target, Settings);
  Check((Converted.FFrames = 1) AND (Converted.FTailPadding.Microseconds = 15000),
    'sample-and-hold permits faster source transitions inside a valid sub-frame range');
  Settings.FDuration:=TMediaTime.FromMicroseconds(39000);
  Target:=Root + 'short-subframe.m2v';
  Failed:=False;
  try
    TMediaVideoSegment.ConvertFile(Source, Target, Settings);
  except
    on EFFmpegMediaError do Failed:=True;
  end;
  Check(Failed AND NOT FileExists(Target), 'sub-frame tail beyond actual source EOF cannot commit an extrapolated movie');
end;

var
  Directory: TMediaTestDirectory;
begin
  try
    if ParamCount > 1 then raise Exception.Create('Supply an optional owned temporary directory.');
    if ParamCount = 1 then
      Run(ParamStr(1))
    else
    begin
      Directory:=TMediaTestDirectory.Create;
      try
        Run(Directory.Path);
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
