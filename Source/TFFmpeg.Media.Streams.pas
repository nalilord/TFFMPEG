unit TFFmpeg.Media.Streams;

{$IFDEF FPC}
{$mode delphi}
{$ENDIF}

interface

uses
{$IFDEF FPC}
  Classes,
{$ELSE}
  System.Classes,
{$ENDIF}
  TFFmpeg.Media.Errors;

type
  // One seekable cursor per reader. The caller keeps its contents stable while
  // reading; separate readers need independent cursors over shared immutable data.
  IMediaInputStream = interface
    ['{6B957183-D8C4-4ACB-A84B-59ED796488C9}']
    function Read(var ABuffer; ACount: Integer): Integer;
    function Seek(AOffset: Int64; AOrigin: TSeekOrigin): Int64;
    function GetSize: Int64;
    property Size: Int64 read GetSize;
  end;

  // Destination for multiplexed data. MP4 and most file formats return to earlier
  // positions; MPEG-TS and other live formats do not need seeking.
  IMediaOutputStream = interface
    ['{F4D0B6A7-52C9-4E3B-8B0F-7A1C6D9E2F88}']
    procedure Write(const ABuffer; ACount: Integer);
    function Seek(AOffset: Int64; AOrigin: TSeekOrigin): Int64;
    function GetSize: Int64;
    function GetSeekable: Boolean;
    property Size: Int64 read GetSize;
    property Seekable: Boolean read GetSeekable;
  end;

  TMediaOutputStreams = class sealed
  public
    // The caller keeps ownership and must keep the stream alive until output ends.
    class function Borrow(AStream: TStream; ASeekable: Boolean = True): IMediaOutputStream; static;
  end;

  TMediaInputStreams = class sealed
  public
    // Transfers stream ownership to the returned interface. No bytes are copied.
    class function Take(AStream: TStream): IMediaInputStream; static;
    // Serial, independently positioned view from AOffset to the captured end.
    // Views share the supplied cursor and must not be used concurrently.
    class function Window(const AStream: IMediaInputStream; AOffset: Int64): IMediaInputStream; static;
  end;

implementation

type
  TOwnedInputStream = class(TInterfacedObject, IMediaInputStream)
  private
    FStream: TStream;
  public
    constructor Create(AStream: TStream);
    destructor Destroy; override;
    function Read(var ABuffer; ACount: Integer): Integer;
    function Seek(AOffset: Int64; AOrigin: TSeekOrigin): Int64;
    function GetSize: Int64;
  end;

  TBorrowedOutputStream = class(TInterfacedObject, IMediaOutputStream)
  private
    FStream: TStream;
    FSeekable: Boolean;
  public
    constructor Create(AStream: TStream; ASeekable: Boolean);
    procedure Write(const ABuffer; ACount: Integer);
    function Seek(AOffset: Int64; AOrigin: TSeekOrigin): Int64;
    function GetSize: Int64;
    function GetSeekable: Boolean;
  end;

  TInputWindow = class(TInterfacedObject, IMediaInputStream)
  private
    FInput: IMediaInputStream;
    FOffset: Int64;
    FSize: Int64;
    FPosition: Int64;
  public
    constructor Create(const AInput: IMediaInputStream; AOffset: Int64);
    function Read(var ABuffer; ACount: Integer): Integer;
    function Seek(AOffset: Int64; AOrigin: TSeekOrigin): Int64;
    function GetSize: Int64;
  end;

constructor TBorrowedOutputStream.Create(AStream: TStream; ASeekable: Boolean);
begin
  inherited Create;
  if NOT Assigned(AStream) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Output stream', 'A writable stream is required');
  FStream:=AStream;
  FSeekable:=ASeekable;
end;

procedure TBorrowedOutputStream.Write(const ABuffer; ACount: Integer);
begin
  FStream.WriteBuffer(ABuffer, ACount);
end;

function TBorrowedOutputStream.Seek(AOffset: Int64; AOrigin: TSeekOrigin): Int64;
begin
  Result:=FStream.Seek(AOffset, AOrigin);
end;

function TBorrowedOutputStream.GetSize: Int64;
begin
  Result:=FStream.Size;
end;

function TBorrowedOutputStream.GetSeekable: Boolean;
begin
  Result:=FSeekable;
end;

class function TMediaOutputStreams.Borrow(AStream: TStream; ASeekable: Boolean): IMediaOutputStream;
begin
  Result:=TBorrowedOutputStream.Create(AStream, ASeekable);
end;

constructor TInputWindow.Create(const AInput: IMediaInputStream; AOffset: Int64);
begin
  inherited Create;
  if NOT Assigned(AInput) OR (AOffset < 0) OR (AOffset >= AInput.Size) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Input window', 'A nonempty captured byte range is required');
  FInput:=AInput;
  FOffset:=AOffset;
  FSize:=AInput.Size - AOffset;
end;

function TInputWindow.Read(var ABuffer; ACount: Integer): Integer;
begin
  Result:=0;
  if ACount < 0 then raise EStreamError.Create('Invalid input window read count.');
  if ACount > FSize - FPosition then ACount:=Integer(FSize - FPosition);
  if ACount = 0 then Exit;
  if FInput.Seek(FOffset + FPosition, soBeginning) <> FOffset + FPosition then
    raise EStreamError.Create('Cannot position captured input window.');
  Result:=FInput.Read(ABuffer, ACount);
  if (Result < 0) OR (Result > ACount) then raise EStreamError.Create('Invalid captured input read result.');
  Inc(FPosition, Result);
end;

function TInputWindow.Seek(AOffset: Int64; AOrigin: TSeekOrigin): Int64;
var
  Base: Int64;
begin
  Base:=0;
  case AOrigin of
    soBeginning: Base:=0;
    soCurrent: Base:=FPosition;
    soEnd: Base:=FSize;
    else raise EStreamError.Create('Invalid input window seek origin.');
  end;
  if (AOffset < -Base) OR (AOffset > FSize - Base) then raise EStreamError.Create('Input window seek is out of range.');
  FPosition:=Base + AOffset;
  Result:=FPosition;
end;

function TInputWindow.GetSize: Int64;
begin
  Result:=FSize;
end;

constructor TOwnedInputStream.Create(AStream: TStream);
begin
  inherited Create;
  if NOT Assigned(AStream) then raise EFFmpegMediaError.Create(mecInvalidSettings, 'Input stream', 'An owned seekable stream is required');
  FStream:=AStream;
end;

destructor TOwnedInputStream.Destroy;
begin
  FStream.Free;
  inherited;
end;

function TOwnedInputStream.Read(var ABuffer; ACount: Integer): Integer;
begin
  Result:=FStream.Read(ABuffer, ACount);
end;

function TOwnedInputStream.Seek(AOffset: Int64; AOrigin: TSeekOrigin): Int64;
begin
  Result:=FStream.Seek(AOffset, AOrigin);
end;

function TOwnedInputStream.GetSize: Int64;
begin
  Result:=FStream.Size;
end;

class function TMediaInputStreams.Take(AStream: TStream): IMediaInputStream;
begin
  Result:=TOwnedInputStream.Create(AStream);
end;

class function TMediaInputStreams.Window(const AStream: IMediaInputStream; AOffset: Int64): IMediaInputStream;
begin
  Result:=TInputWindow.Create(AStream, AOffset);
end;

end.
