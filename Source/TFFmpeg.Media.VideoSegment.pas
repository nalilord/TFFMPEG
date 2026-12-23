unit TFFmpeg.Media.VideoSegment;

{$IFDEF FPC}
{$mode delphi}
{$ENDIF}

interface

uses
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Events,
  TFFmpeg.Media.Writer,
  TFFmpeg.Media.Images;

type
  TMediaVideoSegmentSettings = record
    FInput: TMediaInputSettings;
    FVideoStreamIndex: Integer;
    FStart: TMediaTime;
    FDuration: TMediaTime;
    // Optional source cycle [first displayed timestamp, first + duration).
    // FStart remains elapsed time and is reduced modulo this verified cycle.
    FRepeatDuration: TMediaTime;
    FOutput: TMediaWriterSettings;
    FImage: TMediaImageSettings;
    procedure Validate;
  end;

  TMediaVideoSegmentResult = record
    FFrames: Int64;
    FOutputDuration: TMediaTime;
    FTailPadding: TMediaTime;
    FDecodedFrames: Int64;
    FEncoderName: String;
  end;

  TMediaVideoSegment = class sealed
  public
    // Relative to the first video presentation timestamp. Sample-and-hold CFR;
    // last output frame may pad less than one period, without inventing source coverage.
    class function ConvertFile(const ASource, ADestination: String; const ASettings: TMediaVideoSegmentSettings;
      AProgress: TMediaProgressCallback = nil; const AToken: IMediaCancellationToken = nil;
      AEvents: TMediaEvents = nil): TMediaVideoSegmentResult; static;
  end;

implementation

uses
{$IFDEF FPC}
  SysUtils,
  Classes,
{$ELSE}
  System.SysUtils,
  System.Classes,
{$ENDIF}
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Reader,
  TFFmpeg.Media.Internal.Events,
  TFFmpeg.Media.Internal.Files;

procedure TMediaVideoSegmentSettings.Validate;
begin
  FInput.Validate;
  FOutput.Validate;
  FImage.Validate;
  if NOT FOutput.Video.Enabled OR FOutput.Audio.Enabled OR (FOutput.Timing <> mwtGenerate) OR
    (FVideoStreamIndex < -1) OR NOT FStart.Valid OR NOT FDuration.Valid OR
    (FStart.Microseconds < 0) OR (FDuration.Microseconds <= 0) OR
    (FDuration.Microseconds > High(Int64) - FStart.Microseconds) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Video segment', 'A bounded video-only generated-rate range is required');
  if (FImage.Width <> FOutput.Video.Width) OR (FImage.Height <> FOutput.Video.Height) OR
    (FImage.AlphaMode <> mamComposite) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Video segment', 'Composite image dimensions must match the output');
  if FRepeatDuration.Valid AND ((FRepeatDuration.Microseconds <= 0) OR FRepeatDuration.Estimated) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Video segment', 'A repeat cycle requires a known positive duration');
end;

function ConvertSegment(const ASource, ADestination: String; const ASettings: TMediaVideoSegmentSettings;
  AProgress: TMediaProgressCallback; const AToken: IMediaCancellationToken): TMediaVideoSegmentResult;
var
  Reader: IMediaReader;
  Writer: IMediaWriter;
  SourceGuard: TFileStream;
  ReaderSettings: TMediaReaderSettings;
  Current, Next, Rendered: IMediaVideoFrame;
  Sample: IMediaSample;
  Status: TMediaReadStatus;
  Stream, NextStream: TMediaStreamInfo;
  FrameBase: TMediaRate;
  Origin, Start, Finish, Target, EndTarget, Coverage, Grid, NextGrid, LastTime: TMediaTime;
  RepeatFinish: TMediaTime;
  Progress: TMediaProgress;
  FrameIndex, DecodedFrames: Int64;
  Started: UInt64;
  Selected: Integer;

  procedure Check;
  begin
    if Assigned(AToken) then AToken.ThrowIfCancellationRequested('Convert video segment');
  end;

  function ReadVideo(out AStream: TMediaStreamInfo): IMediaVideoFrame;
  var
    Candidate: TMediaStreamInfo;
    Found: Boolean;
  begin
    Result:=nil;
    AStream:=Default(TMediaStreamInfo);
    Check;
    Status:=Reader.ReadSample(Sample);
    case Status of
      mrsEndOfInput: Exit;
      mrsCancelled: raise EMediaCancelled.Create('Convert video segment');
      mrsTimedOut: raise EMediaTimedOut.Create('Convert video segment');
    end;
    if Sample.Kind <> mkVideo then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Video segment', 'Unexpected non-video sample');
    Result:=Sample AS IMediaVideoFrame;
    Sample:=nil;
    if NOT Result.Timestamp.Valid OR Result.Timestamp.Estimated then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Video segment', 'Known presentation timestamps are required');
    if LastTime.Valid AND (Result.Timestamp.Compare(LastTime) <= 0) then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Video segment', 'Presentation timestamps must increase strictly');
    LastTime:=Result.Timestamp;
    Found:=False;
    for Candidate IN Reader.Info.Streams do
      if Candidate.Index = Result.StreamIndex then
      begin
        AStream:=Candidate;
        Found:=True;
        Break;
      end;
    if NOT Found then raise EFFmpegMediaError.Create(mecUnsupported, 'Video segment', 'Decoded frame has no stream metadata');
    Inc(DecodedFrames);
  end;

  procedure Report(AStage: TMediaProgressStage; const ATime: TMediaTime);
  begin
    Check;
    if Assigned(AProgress) then
    begin
      Progress:=Default(TMediaProgress);
      Progress.Stage:=AStage;
      Progress.ProcessedTime:=ATime;
      Progress.TotalTime:=ASettings.FDuration;
      Progress.ElapsedMilliseconds:=MediaClock - Started;
      AProgress(Progress);
    end;
    Check;
  end;

  function SourceCoverageEnd: TMediaTime;
  begin
    if Assigned(Next) then Result:=Next.Timestamp
    else if Current.Duration.Valid AND (Current.Duration.Microseconds > 0) then Result:=Current.Timestamp.Add(Current.Duration)
    else if Stream.FrameRate.Known then
      Result:=Current.Timestamp.Add(TMediaTime.FromTicks(1, TMediaRate.Create(Stream.FrameRate.Denominator, Stream.FrameRate.Numerator)))
    else raise EFFmpegMediaError.Create(mecUnsupported, 'Video segment', 'Final source frame has no known duration');
  end;

  procedure RestartCycle;
  begin
    Check;
    Sample:=nil;
    Current:=nil;
    Next:=nil;
    Rendered:=nil;
    Reader.Close;
    Reader:=TMediaReader.OpenFile(ASource, ReaderSettings, AToken);
    LastTime:=TMediaTime.Unknown;
    Current:=ReadVideo(Stream);
    if NOT Assigned(Current) OR (Current.Timestamp.Compare(Origin) <> 0) OR (Current.StreamIndex <> Selected) then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Video segment', 'Repeated source origin or stream changed');
    Next:=ReadVideo(NextStream);
  end;

begin
  Result:=Default(TMediaVideoSegmentResult);
  DecodedFrames:=0;
  Started:=MediaClock;
  ASettings.Validate;
  RequireDifferentFiles(ASource, ADestination);
  Check;
  ReaderSettings:=TMediaReaderSettings.Default;
  ReaderSettings.Input:=ASettings.FInput;
  ReaderSettings.VideoStreamIndex:=ASettings.FVideoStreamIndex;
  ReaderSettings.AudioStreamIndex:=-2;
  Reader:=nil;
  SourceGuard:=nil;
  try
    if ASettings.FRepeatDuration.Valid then SourceGuard:=TFileStream.Create(ASource, fmOpenRead OR fmShareDenyWrite);
    Reader:=TMediaReader.OpenFile(ASource, ReaderSettings, AToken);
    Selected:=TMediaProbe.SelectStream(Reader.Info, mkVideo, ASettings.FVideoStreamIndex);
    if Selected < 0 then raise EFFmpegMediaError.Create(mecUnsupported, 'Video segment', 'No decodable video stream');
    LastTime:=TMediaTime.Unknown;
    Current:=ReadVideo(Stream);
    if NOT Assigned(Current) then raise EFFmpegMediaError.Create(mecUnsupported, 'Video segment', 'Video contains no frame');
    Origin:=Current.Timestamp;
    Start:=Origin.Add(ASettings.FStart);
    Finish:=Start.Add(ASettings.FDuration);
    if NOT ASettings.FRepeatDuration.Valid AND (ASettings.FStart.Microseconds > 0) then
    begin
      Reader.Seek(Start);
      LastTime:=TMediaTime.Unknown;
      Current:=ReadVideo(Stream);
      if NOT Assigned(Current) OR (Current.Timestamp.Compare(Start) > 0) then
      begin
        Reader.Seek(Origin);
        LastTime:=TMediaTime.Unknown;
        Current:=ReadVideo(Stream);
      end;
    end;
    if NOT Assigned(Current) OR (Current.Timestamp.Compare(Start) > 0) then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Video segment', 'Requested start has no source coverage');
    Next:=ReadVideo(NextStream);
    if ASettings.FRepeatDuration.Valid then
    begin
      RepeatFinish:=Origin.Add(ASettings.FRepeatDuration);
      // Prove the complete declared cycle before creating an output. Repetition
      // must never turn truncated input or an unknown final duration into EOF padding.
      while Assigned(Next) AND (Next.Timestamp.Compare(RepeatFinish) < 0) do
      begin
        Current:=Next;
        Stream:=NextStream;
        Next:=ReadVideo(NextStream);
        if DecodedFrames MOD 64 = 0 then Report(mpsProcessing, TMediaTime.FromMicroseconds(0));
      end;
      Coverage:=SourceCoverageEnd;
      if Coverage.Compare(RepeatFinish) < 0 then
        raise EFFmpegMediaError.Create(mecUnsupported, 'Video segment', 'Source video does not cover its declared repeat cycle');
      RestartCycle;
    end;
    FrameBase:=TMediaRate.Create(ASettings.FOutput.Video.FrameRate.Denominator, ASettings.FOutput.Video.FrameRate.Numerator);
    FrameIndex:=0;
    Grid:=TMediaTime.FromMicroseconds(0);
    Writer:=TMediaWriter.OpenFile(ADestination, ASettings.FOutput, AToken);
    try
      Result.FEncoderName:=Writer.VideoEncoderName;
      while Grid.Compare(ASettings.FDuration) < 0 do
      begin
        Check;
        if ASettings.FRepeatDuration.Valid then
        begin
          Target:=Origin.Add(TMediaTime.FromMicroseconds(
            (ASettings.FStart.Microseconds + Grid.Microseconds) MOD ASettings.FRepeatDuration.Microseconds));
          if Current.Timestamp.Compare(Target) > 0 then RestartCycle;
        end else Target:=Start.Add(Grid);
        while Assigned(Next) AND (Next.Timestamp.Compare(Target) <= 0) do
        begin
          Current:=Next;
          Stream:=NextStream;
          Next:=ReadVideo(NextStream);
          Rendered:=nil;
        end;
        Coverage:=SourceCoverageEnd;
        NextGrid:=TMediaTime.FromTicks(FrameIndex + 1, FrameBase);
        if NextGrid.Compare(Grid) <= 0 then raise EFFmpegMediaError.Create(mecUnsupported, 'Video segment', 'Output frame grid collapsed');
        if ASettings.FRepeatDuration.Valid then
        begin
          if NextGrid.Compare(ASettings.FDuration) > 0 then EndTarget:=Target.Add(ASettings.FDuration.Subtract(Grid))
          else EndTarget:=Target.Add(NextGrid.Subtract(Grid));
          if EndTarget.Compare(RepeatFinish) > 0 then EndTarget:=RepeatFinish;
        end else
        begin
          EndTarget:=Start.Add(NextGrid);
          if EndTarget.Compare(Finish) > 0 then EndTarget:=Finish;
        end;
        // A displayed source transition may fall inside the output period;
        // sample-and-hold selects at Target. Only EOF limits that held period.
        if (Current.Timestamp.Compare(Target) > 0) OR (NOT Assigned(Next) AND (Coverage.Compare(EndTarget) < 0)) then
          raise EFFmpegMediaError.Create(mecUnsupported, 'Video segment', 'Source video is shorter than the requested range');
        if NOT Assigned(Rendered) then Rendered:=TMediaImages.Render(Current, Stream, ASettings.FImage, AToken);
        Writer.SubmitVideo(Rendered);
        Inc(FrameIndex);
        Grid:=NextGrid;
        Report(mpsProcessing, Grid);
      end;
      // A short output tail can span several faster source pictures. Verify its
      // entire requested range before commit, without emitting extra pictures.
      while NOT ASettings.FRepeatDuration.Valid AND Assigned(Next) AND (Next.Timestamp.Compare(Finish) < 0) do
      begin
        Current:=Next;
        Stream:=NextStream;
        Next:=ReadVideo(NextStream);
      end;
      Coverage:=SourceCoverageEnd;
      if NOT ASettings.FRepeatDuration.Valid AND (Coverage.Compare(Finish) < 0) then
        raise EFFmpegMediaError.Create(mecUnsupported, 'Video segment', 'Source video is shorter than the requested range');
      Result.FFrames:=FrameIndex;
      Result.FDecodedFrames:=DecodedFrames;
      Result.FOutputDuration:=Grid;
      Result.FTailPadding:=Grid.Subtract(ASettings.FDuration);
      Report(mpsFinalizing, Grid);
      Writer.Finish;
      // Commit won. Do not turn a late cancellation/progress exception into a false failure.
    except
      Writer.Abort;
      raise;
    end;
  finally
    try
      if Assigned(Reader) then Reader.Close;
    finally
      SourceGuard.Free;
    end;
  end;
end;

class function TMediaVideoSegment.ConvertFile(const ASource, ADestination: String; const ASettings: TMediaVideoSegmentSettings;
  AProgress: TMediaProgressCallback; const AToken: IMediaCancellationToken; AEvents: TMediaEvents): TMediaVideoSegmentResult;
var
  Scope: TMediaEventScope;
begin
  Scope:=TMediaEventScope.Create('Convert video segment', AEvents, AProgress);
  try
    try
      Result:=ConvertSegment(ASource, ADestination, ASettings, Scope.Callback, AToken);
    except
      Scope.Fail;
      raise;
    end;
    Scope.Complete;
  finally
    Scope.Free;
  end;
end;

end.
