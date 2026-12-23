unit TFFmpeg.Media.Internal.Ranges;

interface

uses
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Reader;

type
  // Cuts decoded audio to a sample-exact range and restarts its clock at zero.
  TMediaAudioRange = record
  private
    FActive: Boolean;
    FStart: TMediaTime;
    FDuration: TMediaTime;
    FRate: Integer;
    FBegan: Boolean;
    FDone: Boolean;
    FOrigin: TMediaTime;
    FCount: Int64;
    FLimit: Int64;
    function Ticks(const ATime: TMediaTime): Int64;
  public
    procedure Open(const AStart, ADuration: TMediaTime; ARate: Integer);
    // Returns nil for a buffer outside the range.
    function Clip(const ABuffer: IMediaAudioBuffer): IMediaAudioBuffer;
    property Done: Boolean read FDone;
  end;

// Positions the reader so that every selected stream delivers a sample at or
// before the start, unless the source itself has none. Decoders also need this
// run-up: the first samples after a seek may be incomplete.
procedure SeekRange(const AReader: IMediaReader; const AStart: TMediaTime; AVideo, AAudio: Boolean; const AOperation: String);

implementation

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  TFFmpeg.Media.Errors;

function TMediaAudioRange.Ticks(const ATime: TMediaTime): Int64;
begin
  Result:=ATime.Microseconds DIV 1000000 * FRate + (ATime.Microseconds MOD 1000000 * FRate + 500000) DIV 1000000;
end;

procedure TMediaAudioRange.Open(const AStart, ADuration: TMediaTime; ARate: Integer);
begin
  Self:=Default(TMediaAudioRange);
  FActive:=AStart.Valid OR ADuration.Valid;
  FStart:=TMediaTime.FromMicroseconds(0);
  if AStart.Valid then
    FStart:=AStart;
  FDuration:=ADuration;
  FRate:=ARate;
  FLimit:=High(Int64);
end;

function TMediaAudioRange.Clip(const ABuffer: IMediaAudioBuffer): IMediaAudioBuffer;
var
  Skip, Take: Int64;
  Bytes: TBytes;
  BlockSize: Integer;
  Remaining: TMediaTime;
begin
  if NOT FActive then
    Exit(ABuffer);
  Result:=nil;
  if FDone then
    Exit;
  Skip:=0;
  if NOT FBegan then
  begin
    FRate:=ABuffer.SampleRate;
    if NOT ABuffer.Timestamp.Valid then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Select range', 'A range requires known audio timestamps');
    FOrigin:=TMediaTime.FromMicroseconds(0);
    if ABuffer.Timestamp.Compare(FStart) < 0 then
    begin
      Skip:=Ticks(FStart.Subtract(ABuffer.Timestamp));
      if Skip >= ABuffer.SampleCount then
        Exit;
    end else
      FOrigin:=ABuffer.Timestamp.Subtract(FStart);
    if FDuration.Valid then
    begin
      Remaining:=FDuration.Subtract(FOrigin);
      FLimit:=0;
      if Remaining.Microseconds > 0 then
        FLimit:=Ticks(Remaining);
    end;
    FBegan:=True;
  end;
  // The reader guarantees a contiguous sample clock after the first buffer.
  Take:=ABuffer.SampleCount - Skip;
  if Take > FLimit - FCount then
    Take:=FLimit - FCount;
  FDone:=FCount + Take >= FLimit;
  if Take <= 0 then
    Exit;
  BlockSize:=ABuffer.ChannelLayout.Channels * 2;
  if ABuffer.SampleFormat = msfFloat32 then
    BlockSize:=BlockSize * 2;
  Bytes:=ABuffer.CopyBytes;
  if Take < ABuffer.SampleCount then
    Bytes:=Copy(Bytes, Integer(Skip) * BlockSize, Integer(Take) * BlockSize);
  Result:=TMediaFrames.CopyAudio(Bytes, Integer(Take), ABuffer.SampleRate, ABuffer.SampleFormat, ABuffer.ChannelLayout,
    FOrigin.Add(TMediaTime.FromTicks(FCount, TMediaRate.Create(1, FRate))), ABuffer.StreamIndex);
  Inc(FCount, Take);
end;

procedure SeekRange(const AReader: IMediaReader; const AStart: TMediaTime; AVideo, AAudio: Boolean; const AOperation: String);
var
  Back, Position: Int64;
  Sample: IMediaSample;
  VideoSeen, AudioSeen, Late: Boolean;
begin
  if NOT AStart.Valid OR (AStart.Microseconds = 0) then
    Exit;
  if AReader.Info.Duration.Valid AND NOT AReader.Info.Duration.Estimated AND (AStart.Compare(AReader.Info.Duration) >= 0) then
    raise EFFmpegMediaError.Create(mecPositionUnavailable, AOperation, 'Start is beyond the end of the source');
  Back:=1000000;
  while True do
  begin
    Position:=AStart.Microseconds - Back;
    if Position <= 0 then
      Break;
    AReader.Seek(TMediaTime.FromMicroseconds(Position));
    VideoSeen:=NOT AVideo;
    AudioSeen:=NOT AAudio;
    Late:=False;
    while NOT Late AND NOT (VideoSeen AND AudioSeen) do
    begin
      case AReader.ReadSample(Sample) of
        mrsEndOfInput:
          begin
            Late:=True;
            Break;
          end;
        mrsCancelled: raise EMediaCancelled.Create(AOperation);
        mrsTimedOut: raise EMediaTimedOut.Create(AOperation);
      end;
      if NOT Sample.Timestamp.Valid then
        raise EFFmpegMediaError.Create(mecUnsupported, AOperation, 'A range requires known presentation timestamps');
      Late:=Sample.Timestamp.Compare(AStart) > 0;
      if Sample.Kind = mkVideo then
        VideoSeen:=True
      else
        AudioSeen:=True;
    end;
    if NOT Late then
    begin
      AReader.Seek(TMediaTime.FromMicroseconds(Position));
      Exit;
    end;
    Back:=Back * 8;
  end;
  AReader.Seek(TMediaTime.FromMicroseconds(0));
end;

end.
