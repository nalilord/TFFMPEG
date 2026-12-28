program MediaRemuxSmoke;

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
  TFFmpeg.Media,
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Events,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Reader,
  TFFmpeg.Media.Remux,
  TFFmpeg.Media.Convert,
  TFFmpeg.Media.Capabilities,
  MediaTestSupport;

type
  TFrame = record
    Time: Int64;
    Data: TBytes;
  end;
  TFrames = Array of TFrame;

  TObserver = class
  public
    Statuses: String;
    LastError: String;
    Messages: Integer;
    NativeMessages: Integer;
    Warnings: Integer;
    ProgressCalls: Integer;
    LastPercent: Int64;
    CompletedSeen: Boolean;
    CancelOnProcessing: IMediaCancellationSource;
    RaiseOnProcessing: Boolean;
    RaiseOnFailure: Boolean;
    procedure Progress(const AProgress: TMediaProgress);
    procedure Status(const AChange: TMediaStatusChange);
    procedure Message(const AMessage: TMediaMessage);
  end;

var
  Fixtures: String;

procedure Check(ACondition: Boolean; const AMessage: String);
begin
  if NOT ACondition then
    raise Exception.Create(AMessage);
end;

procedure TObserver.Progress(const AProgress: TMediaProgress);
begin
  Inc(ProgressCalls);
  if AProgress.Percent.Known then
    LastPercent:=AProgress.Percent.Value;
  if AProgress.Stage = mpsCompleted then
  begin
    CompletedSeen:=True;
    Check(AProgress.RemainingMilliseconds.Value = 0, 'Completed progress must have no remaining time');
    Check(AProgress.TotalTime.Valid, 'Completed progress must know its total time');
  end;
end;

procedure TObserver.Status(const AChange: TMediaStatusChange);
const
  NAMES: Array[TMediaStatus] of String = ('O', 'P', 'F', 'C', 'X', 'T', 'E');
begin
  Statuses:=Statuses + NAMES[AChange.Status];
  LastError:=AChange.ErrorText;
  if (AChange.Status = mstProcessing) AND Assigned(CancelOnProcessing) then
    CancelOnProcessing.Cancel;
  if (AChange.Status = mstProcessing) AND RaiseOnProcessing then
    raise Exception.Create('Deliberate handler failure');
  if (AChange.Status = mstFailed) AND RaiseOnFailure then
    raise Exception.Create('Must not replace the original error');
end;

procedure TObserver.Message(const AMessage: TMediaMessage);
begin
  Check(AMessage.Text = TrimRight(AMessage.Text), 'Messages must be complete lines');
  Check((AMessage.Text <> '') AND (AMessage.Source <> ''), 'Messages must have text and a source');
  Inc(Messages);
  if AMessage.Native then
    Inc(NativeMessages);
  if AMessage.Level = mmlWarning then
    Inc(Warnings);
end;

function Fixture(const AName: String): String;
begin
  Result:=IncludeTrailingPathDelimiter(Fixtures) + AName;
end;

function ReadFrames(const AFilename: String): TFrames;
var
  Settings: TMediaReaderSettings;
  Reader: IMediaReader;
  Sample: IMediaSample;
  Count: Integer;
begin
  Settings:=TMediaReaderSettings.Default;
  Settings.AudioStreamIndex:=-2;
  Reader:=TMediaReader.OpenFile(AFilename, Settings);
  Result:=nil;
  Count:=0;
  while Reader.ReadSample(Sample) = mrsSample do
  begin
    SetLength(Result, Count + 1);
    Result[Count].Time:=Sample.Timestamp.Microseconds;
    Result[Count].Data:=(Sample AS IMediaVideoFrame).CopyBytes;
    Inc(Count);
  end;
  Reader.Close;
end;

function AudioSampleCount(const AFilename: String): Int64;
var
  Settings: TMediaReaderSettings;
  Reader: IMediaReader;
  Sample: IMediaSample;
begin
  Result:=0;
  Settings:=TMediaReaderSettings.Default;
  Settings.VideoStreamIndex:=-2;
  Reader:=TMediaReader.OpenFile(AFilename, Settings);
  while Reader.ReadSample(Sample) = mrsSample do
    Inc(Result, (Sample AS IMediaAudioBuffer).SampleCount);
  Reader.Close;
end;

// Every output frame must be byte-identical to a consecutive source frame,
// located by content when AFirst is negative, with the same spacing within the coarser container clock.
procedure CheckIdentical(const ASource, AOutput: String; AFirst, AMinimum, AMaximum: Integer; const AName: String);
var
  Source, Output: TFrames;
  I: Integer;
  Difference: Int64;
begin
  Source:=ReadFrames(ASource);
  Output:=ReadFrames(AOutput);
  Check((Length(Output) >= AMinimum) AND (Length(Output) <= AMaximum), AName + ': frame count ' + IntToStr(Length(Output)));
  if AFirst < 0 then
    for I:=0 to Length(Source) - 1 do
      if (AFirst < 0) AND CompareMem(@Output[0].Data[0], @Source[I].Data[0], Length(Source[I].Data)) then
        AFirst:=I;
  Check(AFirst >= 0, AName + ': first frame is not a source frame');
  Check(AFirst + Length(Output) <= Length(Source), AName + ': more frames than the source');
  for I:=0 to Length(Output) - 1 do
  begin
    Check((Length(Output[I].Data) = Length(Source[AFirst + I].Data)) AND
      CompareMem(@Output[I].Data[0], @Source[AFirst + I].Data[0], Length(Output[I].Data)), AName + ': changed frame ' + IntToStr(I));
    Difference:=(Output[I].Time - Output[0].Time) - (Source[AFirst + I].Time - Source[AFirst].Time);
    Check(Abs(Difference) <= 1001, AName + ': changed timing at frame ' + IntToStr(I) + ' by ' + IntToStr(Difference));
  end;
end;

procedure ExpectError(const ASource, ADestination: String; const ASettings: TMediaRemuxSettings;
  ACategory: TMediaErrorCategory; const AName: String; const AToken: IMediaCancellationToken = nil; AEvents: TMediaEvents = nil);
var
  Failed: Boolean;
  Existed: Boolean;
begin
  Failed:=False;
  Existed:=FileExists(ADestination);
  try
    TFFmpegMedia.RemuxFile(ASource, ADestination, ASettings, nil, AToken, AEvents);
  except
    on E: EFFmpegMediaError do
    begin
      Check(E.Category = ACategory, AName + ': wrong category: ' + E.Message);
      Failed:=True;
    end;
  end;
  Check(Failed, AName + ': must fail');
  Check(FileExists(ADestination) = Existed, AName + ': must not publish output');
end;

procedure TestContainers(ADirectory: TMediaTestDirectory);
var
  Output: String;
  Remuxed: TMediaRemuxResult;
  Info: TMediaInfo;
  Settings: TMediaRemuxSettings;
  Indexes: TMediaStreamIndexes;
begin
  Output:=ADirectory.FileName('whole.mp4');
  Remuxed:=TFFmpegMedia.RemuxFile(Fixture('remux.mkv'), Output);
  Check((Remuxed.MuxerName = 'mp4') AND (Length(Remuxed.Streams) = 2) AND (Remuxed.AdjustedTimestamps = 0), 'MKV to MP4 result');
  Check((Length(Remuxed.SkippedStreams) = 1) AND (Remuxed.SkippedStreams[0].Kind = mkSubtitle), 'Skipped subtitle must be reported');
  Check(Abs(Remuxed.Duration.Seconds - 4) < 0.05, 'Whole duration');
  CheckIdentical(Fixture('remux.mkv'), Output, 0, 100, 100, 'MKV to MP4');
  Check(Abs(AudioSampleCount(Output) - AudioSampleCount(Fixture('remux.mkv'))) <= 2048, 'Copied audio length');

  Output:=ADirectory.FileName('whole.mkv');
  Remuxed:=TFFmpegMedia.RemuxFile(Fixture('remux.mkv'), Output);
  Check((Length(Remuxed.Streams) = 3) AND (Length(Remuxed.SkippedStreams) = 0), 'MKV keeps subtitles');
  Info:=TFFmpegMedia.ProbeFile(Output);
  Check((Length(Info.Streams) = 3) AND (Info.Streams[2].Kind = mkSubtitle), 'Subtitle stream');
  Check(Info.Streams[1].Language = 'deu', 'Stream language');
  CheckIdentical(Fixture('remux.mkv'), Output, 0, 100, 100, 'MKV to MKV');

  // The transport stream starts at a nonzero time and uses Annex B/ADTS packing.
  Output:=ADirectory.FileName('transport.mp4');
  TFFmpegMedia.RemuxFile(Fixture('remux-open.ts'), Output);
  Check(Abs(TFFmpegMedia.ProbeFile(Output).StartTime.Seconds) < 0.05, 'Output must start near zero');
  CheckIdentical(Fixture('remux-open.ts'), Output, 0, 100, 100, 'TS to MP4');
  Output:=ADirectory.FileName('transport.mkv');
  TFFmpegMedia.RemuxFile(Fixture('remux-open.ts'), Output);
  CheckIdentical(Fixture('remux-open.ts'), Output, 0, 100, 100, 'TS to MKV');
  Output:=ADirectory.FileName('stream.ts');
  TFFmpegMedia.RemuxFile(Fixture('remux.mp4'), Output);
  CheckIdentical(Fixture('remux.mp4'), Output, 0, 100, 100, 'MP4 to TS');

  // Track extraction, by kind and by explicit index.
  Output:=ADirectory.FileName('audio.m4a');
  Remuxed:=TFFmpegMedia.RemuxFile(Fixture('remux.mkv'), Output, TMediaRemuxSettings.AudioOnly);
  Info:=TFFmpegMedia.ProbeFile(Output);
  // MP4 stores chapter titles in an additional data track.
  Check((Length(Info.Streams) = 2) AND (Info.Streams[0].CodecName = 'aac') AND (Info.Streams[1].Kind = mkData), 'Audio extraction with chapters');
  Settings:=TMediaRemuxSettings.AudioOnly;
  Settings.CopyChapters:=False;
  Settings.Overwrite:=True;
  TFFmpegMedia.RemuxFile(Fixture('remux.mkv'), Output, Settings);
  Check(Length(TFFmpegMedia.ProbeFile(Output).Streams) = 1, 'Audio extraction without chapters');
  Settings:=TMediaRemuxSettings.Default;
  SetLength(Indexes, 2);
  Indexes[0]:=2;
  Indexes[1]:=0;
  Settings.StreamIndexes:=Indexes;
  Output:=ADirectory.FileName('ordered.mkv');
  Remuxed:=TFFmpegMedia.RemuxFile(Fixture('multi.mkv'), Output, Settings);
  Info:=TFFmpegMedia.ProbeFile(Output);
  Check((Length(Info.Streams) = 2) AND (Info.Streams[0].Kind = mkAudio) AND (Info.Streams[0].Language = 'deu') AND
    (Info.Streams[1].Kind = mkVideo), 'Explicit stream order');

  // Attachments, cover art and display rotation are part of a lossless copy.
  Output:=ADirectory.FileName('attachment.mkv');
  TFFmpegMedia.RemuxFile(Fixture('multi.mkv'), Output);
  Info:=TFFmpegMedia.ProbeFile(Output);
  Check((Length(Info.Streams) = 4) AND (Info.Streams[3].Kind = mkAttachment), 'Attachment');
  Output:=ADirectory.FileName('cover.mp3');
  TFFmpegMedia.RemuxFile(Fixture('cover.mp3'), Output);
  Info:=TFFmpegMedia.ProbeFile(Output);
  Check((Length(Info.Streams) = 2) AND Info.Streams[1].AttachedArt, 'Cover art');
  Output:=ADirectory.FileName('rotated.mkv');
  TFFmpegMedia.RemuxFile(Fixture('rotated.mp4'), Output);
  Info:=TFFmpegMedia.ProbeFile(Output);
  Check(Info.Streams[0].RotationKnown AND (Abs(Abs(Info.Streams[0].RotationDegrees) - 90) < 0.01), 'Rotation');
end;

procedure TestRange(ADirectory: TMediaTestDirectory; const ASource, AExtension: String);
var
  Output, Name: String;
  Remuxed: TMediaRemuxResult;
begin
  Name:=ASource + ' to ' + AExtension;
  Output:=ADirectory.FileName('range-' + ASource + AExtension);
  // 1.5 s falls inside the GOP displayed from frame 25; it runs to 2.5 s.
  Remuxed:=TFFmpegMedia.RemuxFile(Fixture(ASource), Output,
    TMediaRemuxSettings.Range(TMediaTime.FromSeconds(1.5), TMediaTime.FromSeconds(1)));
  Check(Abs(Remuxed.RequestedStart.Seconds - 1.5) < 0.001, Name + ': requested start');
  Check((Remuxed.ActualStart.Seconds > 0.9) AND (Remuxed.ActualStart.Seconds < 1.1), Name + ': actual start ' +
    FloatToStr(Remuxed.ActualStart.Seconds));
  CheckIdentical(Fixture(ASource), Output, -1, 38, 42, Name);
  Check(AudioSampleCount(Output) > 48000, Name + ': audio in range');
end;

procedure TestRanges(ADirectory: TMediaTestDirectory);
var
  Output: String;
  Settings: TMediaRemuxSettings;
  Remuxed: TMediaRemuxResult;
begin
  TestRange(ADirectory, 'remux.mkv', '.mp4');
  TestRange(ADirectory, 'remux.mkv', '.mkv');
  TestRange(ADirectory, 'remux.mp4', '.mp4');
  TestRange(ADirectory, 'remux.mp4', '.mkv');
  TestRange(ADirectory, 'remux-open.ts', '.mp4');
  TestRange(ADirectory, 'remux-open.ts', '.mkv');

  // Open end, with a start before the second keyframe: nothing is lost.
  Output:=ADirectory.FileName('tail.mp4');
  Remuxed:=TFFmpegMedia.RemuxFile(Fixture('remux.mkv'), Output, TMediaRemuxSettings.Range(TMediaTime.FromSeconds(3.2), TMediaTime.Unknown));
  CheckIdentical(Fixture('remux.mkv'), Output, 75, 25, 25, 'Open-ended tail');
  Output:=ADirectory.FileName('early.mp4');
  Remuxed:=TFFmpegMedia.RemuxFile(Fixture('remux.mkv'), Output, TMediaRemuxSettings.Range(TMediaTime.FromSeconds(0.5), TMediaTime.FromSeconds(0.5)));
  Check(Remuxed.ActualStart.Microseconds = 0, 'First GOP starts at zero');
  CheckIdentical(Fixture('remux.mkv'), Output, 0, 25, 25, 'First GOP');
  Output:=ADirectory.FileName('head.mp4');
  TFFmpegMedia.RemuxFile(Fixture('remux.mkv'), Output, TMediaRemuxSettings.Range(TMediaTime.Unknown, TMediaTime.FromSeconds(1)));
  CheckIdentical(Fixture('remux.mkv'), Output, 0, 25, 25, 'Head only');

  // Audio-only cuts are accurate to one codec frame.
  Settings:=TMediaRemuxSettings.AudioOnly;
  Settings.Start:=TMediaTime.FromSeconds(1.5);
  Settings.Duration:=TMediaTime.FromSeconds(1);
  Output:=ADirectory.FileName('range.m4a');
  Remuxed:=TFFmpegMedia.RemuxFile(Fixture('remux.mkv'), Output, Settings);
  Check((Remuxed.ActualStart.Seconds > 1.47) AND (Remuxed.ActualStart.Seconds <= 1.5), 'Audio cut position');
  Check(Abs(Remuxed.Duration.Seconds - 1) < 0.05, 'Audio cut duration ' + FloatToStr(Remuxed.Duration.Seconds));

  ExpectError(Fixture('remux.mkv'), ADirectory.FileName('beyond.mp4'),
    TMediaRemuxSettings.Range(TMediaTime.FromSeconds(60), TMediaTime.Unknown), mecPositionUnavailable, 'Start beyond end');
end;

procedure TestFailures(ADirectory: TMediaTestDirectory);
var
  Settings: TMediaRemuxSettings;
  Options: TMediaOptions;
  Output: String;
  Indexes: TMediaStreamIndexes;
begin
  Output:=ADirectory.FileName('failure.mp4');
  Settings:=TMediaRemuxSettings.Default;
  Settings.UnsupportedStreams:=musFail;
  ExpectError(Fixture('remux.mkv'), Output, Settings, mecUnsupported, 'Strict stream policy');
  Settings:=TMediaRemuxSettings.Default;
  SetLength(Indexes, 1);
  Indexes[0]:=2;
  Settings.StreamIndexes:=Indexes;
  ExpectError(Fixture('remux.mkv'), Output, Settings, mecUnsupported, 'Explicit unsupported stream');
  Indexes[0]:=9;
  Settings.StreamIndexes:=Indexes;
  ExpectError(Fixture('remux.mkv'), Output, Settings, mecInvalidSettings, 'Missing stream');
  Settings:=TMediaRemuxSettings.Default;
  SetLength(Options, 1);
  Options[0]:=TMediaOption.Create(mosMuxer, 'no_such_option', '1');
  Settings.Options:=Options;
  ExpectError(Fixture('remux.mkv'), Output, Settings, mecInvalidSettings, 'Unknown muxer option');
  ExpectError(Fixture('remux.mkv'), ADirectory.FileName('failure.unknown'), TMediaRemuxSettings.Default, mecUnsupported, 'Unknown extension');
  ExpectError(Fixture('unclocked.h264'), Output, TMediaRemuxSettings.Default, mecUnsupported, 'Untimed source');
  ExpectError(Fixture('remux.mkv'), ADirectory.FileName('whole.mp4'), TMediaRemuxSettings.Default, mecInputOutput, 'Overwrite protection');
end;

procedure TestEvents(ADirectory: TMediaTestDirectory);
var
  Observer: TObserver;
  Events: TMediaEvents;
  Raised: Boolean;
  Output: String;

  procedure Reset;
  begin
    Observer.Free;
    Observer:=nil;
    Observer:=TObserver.Create;
    Events.OnProgress:=Observer.Progress;
    Events.OnStatus:=Observer.Status;
    Events.OnMessage:=Observer.Message;
  end;

begin
  Observer:=nil;
  Events:=TMediaEvents.Create;
  try
    Reset;
    TFFmpegMedia.RemuxFile(Fixture('remux.mkv'), ADirectory.FileName('events.mp4'), TMediaRemuxSettings.Default, nil, nil, Events);
    Check(Observer.Statuses = 'OPFC', 'Remux status order ' + Observer.Statuses);
    Check(Observer.CompletedSeen AND (Observer.LastPercent = 100), 'Remux progress completion');
    Check((Observer.Messages >= 3) AND (Observer.Warnings >= 1), 'Remux messages');

    Reset;
    Observer.CancelOnProcessing:=TMediaCancellation.CreateSource;
    ExpectError(Fixture('remux.mkv'), ADirectory.FileName('cancelled.mp4'), TMediaRemuxSettings.Default, mecCancelled, 'Cancellation',
      Observer.CancelOnProcessing.Token, Events);
    Check((Observer.Statuses = 'OPX') AND (Observer.LastError <> ''), 'Cancelled status ' + Observer.Statuses);

    Reset;
    Observer.RaiseOnFailure:=True;
    ExpectError(Fixture('missing.mkv'), ADirectory.FileName('missing.mp4'), TMediaRemuxSettings.Default, mecInputOutput, 'Missing source', nil, Events);
    Check(Observer.Statuses = 'OE', 'Failed status ' + Observer.Statuses);

    Reset;
    Observer.RaiseOnProcessing:=True;
    Raised:=False;
    Output:=ADirectory.FileName('handler.mp4');
    try
      TFFmpegMedia.RemuxFile(Fixture('remux.mkv'), Output, TMediaRemuxSettings.Default, nil, nil, Events);
    except
      on E: Exception do
        Raised:=E.Message = 'Deliberate handler failure';
    end;
    Check(Raised AND NOT FileExists(Output), 'A handler exception must stop the operation without publishing');

    // Existing operations accept the same object; encoders log natively.
    if NOT TMediaCapabilities.HasEncoder('libx264') OR NOT TMediaCapabilities.HasEncoder('libopus') then
    begin
      WriteLn('SKIPPED: conversion events; this runtime has no libx264/libopus encoder');
      Exit;
    end;
    Reset;
    TFFmpegMedia.ConvertFile(Fixture('remux.mkv'), ADirectory.FileName('converted.mkv'),
      TMediaAVConvertSettings.H264OpusMatroska(64, 48, TMediaRate.Create(25, 1)), nil, nil, Events);
    Check(Observer.Statuses = 'OPFC', 'Convert status order ' + Observer.Statuses);
    Check(Observer.NativeMessages > 0, 'Native encoder messages');
    Reset;
    Events.MinimumLevel:=mmlError;
    TFFmpegMedia.ConvertAudio(Fixture('remux.mkv'), ADirectory.FileName('converted.opus'),
      TMediaAudioConvertSettings.OggOpus, nil, nil, Events);
    Check((Observer.Statuses = 'OPFC') AND (Observer.Messages = 0), 'Message level filter');
  finally
    Events.Free;
    Observer.Free;
  end;
end;

procedure Run;
var
  Directory: TMediaTestDirectory;
begin
  Fixtures:=ExpandFileName(IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0))) + '..' + PathDelim + 'fixtures');
  Directory:=TMediaTestDirectory.Create;
  try
    TestContainers(Directory);
    TestRanges(Directory);
    TestFailures(Directory);
    TestEvents(Directory);
  finally
    Directory.Free;
  end;
  WriteLn('PASS: lossless containers, stream selection, keyframe ranges, failures and operation events');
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
