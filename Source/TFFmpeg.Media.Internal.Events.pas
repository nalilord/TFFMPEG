unit TFFmpeg.Media.Internal.Events;

interface

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Events;

type
  TPendingMessages = Array of TMediaMessage;

  // Bridges one operation to its application handlers. Create and destroy it on
  // the operation's thread. Messages are queued by native callbacks and are only
  // delivered from Pascal checkpoints, so handlers may raise or start operations.
  TMediaEventScope = class
  private
    FEvents: TMediaEvents;
    FProgress: TMediaProgressCallback;
    FOperation: String;
    FStatus: TMediaStatus;
    FPrevious: TMediaEventScope;
    FNative: Boolean;
    FMessages: TPendingMessages;
    FCount: Integer;
    FDropped: Int64;
    FPartial: String;
    procedure Append(ALevel: TMediaMessageLevel; const ASource, AText: String; ANative: Boolean);
    procedure AppendNative(ALevel: TMediaMessageLevel; const ASource, AText: String);
    procedure Deliver;
    procedure SetStatus(AStatus: TMediaStatus; const AErrorText: String = '');
    procedure HandleProgress(const AProgress: TMediaProgress);
    function GetCallback: TMediaProgressCallback;
  public
    // AEvents may be nil; the scope then only passes AProgress through.
    constructor Create(const AOperation: String; AEvents: TMediaEvents; AProgress: TMediaProgressCallback);
    destructor Destroy; override;
    procedure Complete;
    // Call from an except block. Never raises: a handler error must not replace the operation's own error.
    procedure Fail;
    property Callback: TMediaProgressCallback read GetCallback;
  end;

  // Carries messages of an operation's helper threads to its own thread.
  TMediaMessageRelay = class
  private
    FLock: TObject;
    FMessages: Array of TMediaMessage;
    procedure Add(ALevel: TMediaMessageLevel; const ASource, AText: String; ANative: Boolean);
  public
    constructor Create;
    destructor Destroy; override;
    // Collects what the calling thread posts from now on.
    procedure Attach(const APrefix: String);
    procedure Detach;
    // On the operation's thread.
    procedure Deliver;
  end;

// The next operation this thread starts is a part of the current one, whose handlers
// then get its messages.
procedure ContinueMediaScope;
// Adds a library message to the innermost operation on this thread, if any.
procedure PostMediaMessage(ALevel: TMediaMessageLevel; const AText: String);

function MediaClock: UInt64;
procedure ReportMediaProgress(AProgress: TMediaProgressCallback; AInterval: Cardinal; AStage: TMediaProgressStage;
  const ATotalDuration, AProcessedTime: TMediaTime; ABytes: Int64; AStarted: UInt64; var ALastProgress: UInt64; AForce: Boolean);

implementation

uses
{$IFDEF FPC}
  SyncObjs,
{$ELSE}
  System.SyncObjs,
  System.Diagnostics,
{$ENDIF}
  libavutil_log,
  TFFmpeg.Utils,
  TFFmpeg.Media.Errors;

const
  MAX_PENDING_MESSAGES = 1000;
  MAX_MESSAGE_CHARS = 16384;

threadvar
  GCurrentScope: TMediaEventScope;
  GCurrentRelay: TMediaMessageRelay;
  GRelayPrefix: String;
  GContinue: Boolean;

var
  GLogLock: TCriticalSection;
  GLogUsers: Integer;

function MediaClock: UInt64;
{$IFNDEF FPC}
var
  Ticks, Frequency: Int64;
{$ENDIF}
begin
{$IFDEF FPC}
  Result:=GetTickCount64;
{$ELSE}
  Ticks:=TStopwatch.GetTimeStamp;
  Frequency:=TStopwatch.Frequency;
  Result:=UInt64(Ticks DIV Frequency) * 1000 + UInt64((Ticks MOD Frequency) * 1000 DIV Frequency);
{$ENDIF}
end;

procedure ReportMediaProgress(AProgress: TMediaProgressCallback; AInterval: Cardinal; AStage: TMediaProgressStage;
  const ATotalDuration, AProcessedTime: TMediaTime; ABytes: Int64; AStarted: UInt64; var ALastProgress: UInt64; AForce: Boolean);
var
  Progress: TMediaProgress;
  NowMilliseconds: UInt64;
  Percent: Int64;
begin
  if NOT Assigned(AProgress) then
    Exit;
  NowMilliseconds:=MediaClock;
  if NOT AForce AND (NowMilliseconds - ALastProgress < AInterval) then
    Exit;
  ALastProgress:=NowMilliseconds;
  Progress:=Default(TMediaProgress);
  Progress.Stage:=AStage;
  Progress.ProcessedTime:=AProcessedTime;
  Progress.TotalTime:=ATotalDuration;
  Progress.Bytes:=ABytes;
  Progress.ElapsedMilliseconds:=NowMilliseconds - AStarted;
  if ATotalDuration.Valid AND (ATotalDuration.Microseconds > 0) then
  begin
    Percent:=99;
    if AProcessedTime.Compare(ATotalDuration) < 0 then
      Percent:=Trunc(AProcessedTime.Microseconds / ATotalDuration.Microseconds * 100);
    if Percent < 0 then
      Percent:=0;
    if Percent > 99 then
      Percent:=99;
    if AStage = mpsCompleted then
      Percent:=100;
    Progress.Percent:=TMediaOptionalInt64.Create(Percent, AStage <> mpsCompleted);
  end;
  AProgress(Progress);
end;

procedure ContinueMediaScope;
begin
  GContinue:=True;
end;

procedure PostMediaMessage(ALevel: TMediaMessageLevel; const AText: String);
begin
  if Assigned(GCurrentScope) then
    GCurrentScope.Append(ALevel, GCurrentScope.FOperation, AText, False)
  else
  if Assigned(GCurrentRelay) then
    GCurrentRelay.Add(ALevel, '', GRelayPrefix + AText, False);
end;

constructor TMediaMessageRelay.Create;
begin
  inherited Create;
  FLock:=TCriticalSection.Create;
end;

destructor TMediaMessageRelay.Destroy;
begin
  FLock.Free;
  inherited Destroy;
end;

procedure TMediaMessageRelay.Add(ALevel: TMediaMessageLevel; const ASource, AText: String; ANative: Boolean);
begin
  TCriticalSection(FLock).Acquire;
  try
    if Length(FMessages) >= MAX_PENDING_MESSAGES then
      Exit;
    SetLength(FMessages, Length(FMessages) + 1);
    FMessages[High(FMessages)]:=TMediaMessage.Create('', ALevel, ASource, AText, ANative);
  finally
    TCriticalSection(FLock).Release;
  end;
end;

procedure TMediaMessageRelay.Attach(const APrefix: String);
begin
  GCurrentRelay:=Self;
  GRelayPrefix:=APrefix;
end;

procedure TMediaMessageRelay.Detach;
begin
  GCurrentRelay:=nil;
  GRelayPrefix:='';
end;

procedure TMediaMessageRelay.Deliver;
var
  Pending: Array of TMediaMessage;
  Source: String;
  I: Integer;
begin
  TCriticalSection(FLock).Acquire;
  try
    SetLength(Pending, Length(FMessages));
    for I:=0 to Length(Pending) - 1 do
      Pending[I]:=FMessages[I];
    FMessages:=nil;
  finally
    TCriticalSection(FLock).Release;
  end;
  if NOT Assigned(GCurrentScope) then
    Exit;
  for I:=0 to Length(Pending) - 1 do
  begin
    Source:=Pending[I].Source;
    if Source = '' then
      Source:=GCurrentScope.FOperation;
    GCurrentScope.Append(Pending[I].Level, Source, Pending[I].Text, Pending[I].Native);
  end;
end;

function PublicLevel(ALevel: Integer): TMediaMessageLevel;
begin
  // The upper bits carry terminal colors, not severity.
  ALevel:=ALevel AND $FF;
  if ALevel <= AV_LOG_ERROR then
    Result:=mmlError
  else
  if ALevel <= AV_LOG_WARNING then
    Result:=mmlWarning
  else
  if ALevel <= AV_LOG_INFO then
    Result:=mmlInfo
  else
    Result:=mmlDebug;
end;

procedure MediaLog(AClass: Pointer; ALevel: Integer; const AFormat: PAnsiChar; AArguments: PAnsiChar); cdecl;
var
  Scope: TMediaEventScope;
  Relay: TMediaMessageRelay;
  Line: Array[0..4095] of AnsiChar;
  PrintPrefix: Integer;
  ClassInfo: PAVClass;
  Source: String;
begin
  // Codec worker threads have no scope and keep FFmpeg's default destination.
  Scope:=GCurrentScope;
  Relay:=GCurrentRelay;
  if (NOT Assigned(Scope) OR NOT Scope.FNative) AND NOT Assigned(Relay) then
  begin
    av_log_default_callback(AClass, ALevel, AFormat, AArguments);
    Exit;
  end;
  try
    if (ALevel < 0) OR (Assigned(Scope) AND (PublicLevel(ALevel) < Scope.FEvents.MinimumLevel)) OR
      (NOT Assigned(Scope) AND (PublicLevel(ALevel) = mmlDebug)) then
      Exit;
    PrintPrefix:=0;
    Line[0]:=#0;
    if av_log_format_line2(nil, ALevel, AFormat, AArguments, @Line[0], SizeOf(Line), @PrintPrefix) < 0 then
      Exit;
    Source:='ffmpeg';
    if Assigned(AClass) then
    begin
      ClassInfo:=PPAVClass(AClass)^;
      if Assigned(ClassInfo) then
        if Assigned(ClassInfo.item_name) then
          Source:=UTF8PtrToString(ClassInfo.item_name(AClass))
        else
          Source:=UTF8PtrToString(ClassInfo.class_name);
    end;
    if Assigned(Scope) then
      Scope.AppendNative(PublicLevel(ALevel), Source, UTF8PtrToString(@Line[0]))
    else
      Relay.Add(PublicLevel(ALevel), Source, GRelayPrefix + TrimRight(UTF8PtrToString(@Line[0])), True);
  except
    // Exceptions must never cross FFmpeg's C callback boundary.
  end;
end;

procedure AcquireNativeLog;
begin
  GLogLock.Acquire;
  try
    Inc(GLogUsers);
    if GLogUsers = 1 then
      av_log_set_callback(MediaLog);
  finally
    GLogLock.Release;
  end;
end;

procedure ReleaseNativeLog;
begin
  GLogLock.Acquire;
  try
    Dec(GLogUsers);
    if GLogUsers = 0 then
      av_log_set_callback(av_log_default_callback);
  finally
    GLogLock.Release;
  end;
end;

constructor TMediaEventScope.Create(const AOperation: String; AEvents: TMediaEvents; AProgress: TMediaProgressCallback);
begin
  inherited Create;
  FOperation:=AOperation;
  FEvents:=AEvents;
  FProgress:=AProgress;
  FPrevious:=GCurrentScope;
  // A scope without handlers still shadows an outer operation, so a nested call
  // made by a handler is not mistaken for the operation being observed.
  if NOT GContinue OR Assigned(AEvents) then
    GCurrentScope:=Self;
  GContinue:=False;
  if Assigned(FEvents) AND Assigned(FEvents.OnMessage) AND FEvents.NativeMessages then
  begin
    AcquireNativeLog;
    FNative:=True;
  end;
  SetStatus(mstOpening);
end;

destructor TMediaEventScope.Destroy;
begin
  if FNative then
    ReleaseNativeLog;
  if GCurrentScope = Self then
    GCurrentScope:=FPrevious;
  inherited Destroy;
end;

procedure TMediaEventScope.Append(ALevel: TMediaMessageLevel; const ASource, AText: String; ANative: Boolean);
begin
  if NOT Assigned(FEvents) OR NOT Assigned(FEvents.OnMessage) OR (ALevel < FEvents.MinimumLevel) then
    Exit;
  if FCount >= MAX_PENDING_MESSAGES then
  begin
    Inc(FDropped);
    Exit;
  end;
  if FCount = Length(FMessages) then
    SetLength(FMessages, FCount * 2 + 16);
  FMessages[FCount]:=TMediaMessage.Create(FOperation, ALevel, ASource, AText, ANative);
  Inc(FCount);
end;

procedure TMediaEventScope.AppendNative(ALevel: TMediaMessageLevel; const ASource, AText: String);
var
  Text: String;
begin
  // FFmpeg may build one line from several log calls. Publish complete lines.
  FPartial:=FPartial + AText;
  if (AText <> '') AND (AText[Length(AText)] <> #10) AND (Length(FPartial) < MAX_MESSAGE_CHARS) then
    Exit;
  Text:=TrimRight(FPartial);
  FPartial:='';
  if Text <> '' then
    Append(ALevel, ASource, Text, True);
end;

procedure TMediaEventScope.Deliver;
var
  Pending: TPendingMessages;
  I, Count: Integer;
  Dropped: Int64;
begin
  if NOT Assigned(FEvents) then
    Exit;
  Count:=FCount;
  Dropped:=FDropped;
  if Count = 0 then
    Exit;
  Pending:=FMessages;
  FMessages:=nil;
  FCount:=0;
  FDropped:=0;
  for I:=0 to Count - 1 do
    if Assigned(FEvents.OnMessage) then
      FEvents.OnMessage(Pending[I]);
  if (Dropped > 0) AND Assigned(FEvents.OnMessage) then
    FEvents.OnMessage(TMediaMessage.Create(FOperation, mmlWarning, FOperation,
      IntToStr(Dropped) + ' further messages were discarded', False));
end;

procedure TMediaEventScope.SetStatus(AStatus: TMediaStatus; const AErrorText: String);
begin
  FStatus:=AStatus;
  if Assigned(FEvents) AND Assigned(FEvents.OnStatus) then
    FEvents.OnStatus(TMediaStatusChange.Create(FOperation, AStatus, AErrorText));
end;

procedure TMediaEventScope.HandleProgress(const AProgress: TMediaProgress);
begin
  Deliver;
  case AProgress.Stage of
    mpsProcessing:
      if FStatus <> mstProcessing then
        SetStatus(mstProcessing);
    mpsFinalizing:
      if FStatus <> mstFinalizing then
        SetStatus(mstFinalizing);
    // Creation reports opening. Completion is reported by Complete, after the operation has returned.
  end;
  if Assigned(FProgress) then
    FProgress(AProgress);
  if Assigned(FEvents.OnProgress) then
    FEvents.OnProgress(AProgress);
end;

function TMediaEventScope.GetCallback: TMediaProgressCallback;
begin
  Result:=FProgress;
  if Assigned(FEvents) then
    Result:=HandleProgress;
end;

procedure TMediaEventScope.Complete;
begin
  Deliver;
  SetStatus(mstCompleted);
end;

procedure TMediaEventScope.Fail;
var
  Error: TObject;
  Status: TMediaStatus;
  Text: String;
begin
  Error:=ExceptObject;
  Status:=mstFailed;
  if Error IS EMediaCancelled then
    Status:=mstCancelled
  else
  if Error IS EMediaTimedOut then
    Status:=mstTimedOut;
  Text:='Unknown error';
  if Error IS Exception then
    Text:=Exception(Error).Message;
  try
    Deliver;
  except
    // The original failure is already propagating.
  end;
  try
    SetStatus(Status, Text);
  except
    // The original failure is already propagating.
  end;
end;

initialization
  GLogLock:=TCriticalSection.Create;

finalization
  GLogLock.Free;

end.
