unit TFFmpeg.Media.Events;

interface

uses
  TFFmpeg.Media.Control;

type
  TMediaStatus = (mstOpening, mstProcessing, mstFinalizing, mstCompleted, mstCancelled, mstTimedOut, mstFailed);
  TMediaMessageLevel = (mmlDebug, mmlInfo, mmlWarning, mmlError);

  TMediaStatusChange = record
  private
    FOperation: String;
    FStatus: TMediaStatus;
    FErrorText: String;
    function GetFinished: Boolean;
  public
    class function Create(const AOperation: String; AStatus: TMediaStatus; const AErrorText: String = ''): TMediaStatusChange; static;
    property Operation: String read FOperation;
    property Status: TMediaStatus read FStatus;
    // Empty unless Status is cancelled, timed out or failed.
    property ErrorText: String read FErrorText;
    property Finished: Boolean read GetFinished;
  end;

  TMediaMessage = record
  private
    FOperation: String;
    FLevel: TMediaMessageLevel;
    FSource: String;
    FText: String;
    FNative: Boolean;
  public
    class function Create(const AOperation: String; ALevel: TMediaMessageLevel; const ASource, AText: String;
      ANative: Boolean): TMediaMessage; static;
    property Operation: String read FOperation;
    property Level: TMediaMessageLevel read FLevel;
    // FFmpeg component such as libx264 or matroska; the operation name otherwise.
    property Source: String read FSource;
    property Text: String read FText;
    // True for lines logged by the FFmpeg libraries themselves.
    property Native: Boolean read FNative;
  end;

  TMediaStatusEvent = procedure(const AChange: TMediaStatusChange) of object;
  TMediaMessageEvent = procedure(const AMessage: TMediaMessage) of object;

  // Assignable handlers for long-running operations. The caller owns this object
  // and keeps it alive until the operation returns. Handlers run on the thread
  // that called the operation, never inside a native callback; when that is a
  // worker thread, forward to the UI with TThread.Queue. An exception from
  // a handler stops the operation. Sharing one object between concurrent
  // operations is allowed when its handlers are thread-safe.
  TMediaEvents = class
  private
    FOnProgress: TMediaProgressCallback;
    FOnStatus: TMediaStatusEvent;
    FOnMessage: TMediaMessageEvent;
    FMinimumLevel: TMediaMessageLevel;
    FNativeMessages: Boolean;
  public
    constructor Create;
    property OnProgress: TMediaProgressCallback read FOnProgress write FOnProgress;
    property OnStatus: TMediaStatusEvent read FOnStatus write FOnStatus;
    property OnMessage: TMediaMessageEvent read FOnMessage write FOnMessage;
    // Defaults to mmlInfo.
    property MinimumLevel: TMediaMessageLevel read FMinimumLevel write FMinimumLevel;
    // Defaults to True. While an operation with OnMessage runs, the library owns
    // FFmpeg's process-wide log callback, then restores FFmpeg's default one.
    // Set False if the application installs its own av_log callback.
    property NativeMessages: Boolean read FNativeMessages write FNativeMessages;
  end;

implementation

class function TMediaStatusChange.Create(const AOperation: String; AStatus: TMediaStatus; const AErrorText: String): TMediaStatusChange;
begin
  Result:=Default(TMediaStatusChange);
  Result.FOperation:=AOperation;
  Result.FStatus:=AStatus;
  Result.FErrorText:=AErrorText;
end;

function TMediaStatusChange.GetFinished: Boolean;
begin
  Result:=FStatus >= mstCompleted;
end;

class function TMediaMessage.Create(const AOperation: String; ALevel: TMediaMessageLevel; const ASource, AText: String;
  ANative: Boolean): TMediaMessage;
begin
  Result:=Default(TMediaMessage);
  Result.FOperation:=AOperation;
  Result.FLevel:=ALevel;
  Result.FSource:=ASource;
  Result.FText:=AText;
  Result.FNative:=ANative;
end;

constructor TMediaEvents.Create;
begin
  inherited Create;
  FMinimumLevel:=mmlInfo;
  FNativeMessages:=True;
end;

end.
