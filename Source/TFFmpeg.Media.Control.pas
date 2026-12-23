unit TFFmpeg.Media.Control;

interface

uses
  TFFmpeg.Media.Types;

type
  IMediaCancellationToken = interface
    ['{E86DDA1C-1A94-4F35-BCF1-2B91E2D610B7}']
    function IsCancellationRequested: Boolean;
    procedure ThrowIfCancellationRequested(const AOperation: String);
  end;

  IMediaCancellationSource = interface
    ['{7EA14A2E-421A-45CB-81F0-DBBCB7151DA8}']
    function GetToken: IMediaCancellationToken;
    procedure Cancel;
    property Token: IMediaCancellationToken read GetToken;
  end;

  TMediaProgressStage = (mpsOpening, mpsProcessing, mpsFinalizing, mpsCompleted);
  TMediaProgress = record
  private
    FStage: TMediaProgressStage;
    FProcessedTime: TMediaTime;
    FBytes: Int64;
    FElapsedMilliseconds: UInt64;
    FPercent: TMediaOptionalInt64;
    FTotalTime: TMediaTime;
  public
    // Media seconds processed per elapsed second; zero until measurable.
    function Speed: Double;
    // Estimated from the average speed; unknown without a known total time.
    function RemainingMilliseconds: TMediaOptionalInt64;
    property Stage: TMediaProgressStage read FStage write FStage;
    property ProcessedTime: TMediaTime read FProcessedTime write FProcessedTime;
    property Bytes: Int64 read FBytes write FBytes;
    property ElapsedMilliseconds: UInt64 read FElapsedMilliseconds write FElapsedMilliseconds;
    property Percent: TMediaOptionalInt64 read FPercent write FPercent;
    property TotalTime: TMediaTime read FTotalTime write FTotalTime;
  end;
  TMediaProgressCallback = procedure(const AProgress: TMediaProgress) of object;

  TMediaCancellation = class sealed
  public
    class function CreateSource: IMediaCancellationSource; static;
  end;

implementation

uses
{$IFDEF FPC}
  SyncObjs,
{$ELSE}
  System.SyncObjs,
{$ENDIF}
  TFFmpeg.Media.Errors;

type
  TMediaCancellationState = class(TInterfacedObject, IMediaCancellationSource, IMediaCancellationToken)
  private
    FLock: TCriticalSection;
    FCancelled: Boolean;
  public
    constructor Create;
    destructor Destroy; override;
    function GetToken: IMediaCancellationToken;
    procedure Cancel;
    function IsCancellationRequested: Boolean;
    procedure ThrowIfCancellationRequested(const AOperation: String);
  end;

function TMediaProgress.Speed: Double;
begin
  Result:=0;
  if FProcessedTime.Valid AND (FElapsedMilliseconds > 0) then
    Result:=FProcessedTime.Microseconds / 1000 / FElapsedMilliseconds;
end;

function TMediaProgress.RemainingMilliseconds: TMediaOptionalInt64;
var
  Remaining: Int64;
begin
  Result:=TMediaOptionalInt64.Unknown;
  if FStage = mpsCompleted then
    Exit(TMediaOptionalInt64.Create(0));
  if NOT FTotalTime.Valid OR (Speed <= 0) then
    Exit;
  Remaining:=FTotalTime.Microseconds - FProcessedTime.Microseconds;
  if Remaining < 0 then
    Remaining:=0;
  Result:=TMediaOptionalInt64.Create(Round(Remaining / 1000 / Speed), True);
end;

constructor TMediaCancellationState.Create;
begin
  inherited Create;
  FLock:=TCriticalSection.Create;
end;

destructor TMediaCancellationState.Destroy;
begin
  FLock.Free;
  inherited Destroy;
end;

function TMediaCancellationState.GetToken: IMediaCancellationToken;
begin
  Result:=Self;
end;

procedure TMediaCancellationState.Cancel;
begin
  FLock.Acquire;
  try
    FCancelled:=True;
  finally
    FLock.Release;
  end;
end;

function TMediaCancellationState.IsCancellationRequested: Boolean;
begin
  Result:=False;
  FLock.Acquire;
  try
    Result:=FCancelled;
  finally
    FLock.Release;
  end;
end;

procedure TMediaCancellationState.ThrowIfCancellationRequested(const AOperation: String);
begin
  if IsCancellationRequested then
    raise EMediaCancelled.Create(AOperation);
end;

class function TMediaCancellation.CreateSource: IMediaCancellationSource;
begin
  Result:=TMediaCancellationState.Create;
end;

end.
