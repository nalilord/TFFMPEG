unit TFFmpeg.Media.Log;

interface

uses
  TFFmpeg.Media.Events;

type
  // Collects what FFmpeg and this library report outside of jobs that have an
  // OnMessage handler of their own, from all threads including those of codecs.
  // Nothing is called from there: the application fetches messages when it likes,
  // from any thread.
  IMediaLogReceiver = interface
    ['{4D7E9B20-C5A1-4F38-B6D4-19E0A72C8F53}']
    // False when nothing is waiting.
    function Receive(out AMessage: TMediaMessage): Boolean;
    function GetDropped: Int64;
    // When too many wait, the oldest go.
    property Dropped: Int64 read GetDropped;
  end;

  TMediaConsoleLevel = (mclQuiet, mclPanic, mclFatal, mclError, mclWarning, mclInfo, mclVerbose, mclDebug, mclTrace);

  TMediaLog = class sealed
  public
    // Changes the process-wide threshold for FFmpeg's own console output.
    // Configure at startup. Leaves the callback and listener filters alone.
    class procedure SetConsoleLevel(ALevel: TMediaConsoleLevel); static;
    // Listens until the interface is released. TMediaMessage.Source names the
    // component, such as h264 or matroska. Addresses, option values and keys are
    // replaced by [hidden], and what network protocols report below mmlInfo is left
    // out because it contains whole requests. Names of local files stay.
    // Takes over FFmpeg's process-wide log callback, so messages no longer go to the
    // console; it gets FFmpeg's default back afterwards. mmlDebug costs time.
    class function Listen(AMinimumLevel: TMediaMessageLevel = mmlWarning; ACapacity: Integer = 1000): IMediaLogReceiver; static;
  end;

implementation

uses
  TFFmpeg.Media.Internal.Events;

class procedure TMediaLog.SetConsoleLevel(ALevel: TMediaConsoleLevel);
begin
  SetMediaConsoleLevel(ALevel);
end;

class function TMediaLog.Listen(AMinimumLevel: TMediaMessageLevel; ACapacity: Integer): IMediaLogReceiver;
begin
  Result:=OpenLogReceiver(AMinimumLevel, ACapacity);
end;

end.
