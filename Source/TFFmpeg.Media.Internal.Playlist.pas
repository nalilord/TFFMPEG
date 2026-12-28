unit TFFmpeg.Media.Internal.Playlist;

interface

uses
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Convert,
  TFFmpeg.Media.Playlist;

function CreatePlaylist: IMediaPlaylist;
function SendPlaylist(const APlaylist: IMediaPlaylist; const ADestination: String; const ASettings: TMediaPlaylistSettings;
  AProgress: TMediaProgressCallback; const AToken: IMediaCancellationToken): TMediaConversionResult;

implementation

uses
{$IFDEF FPC}
  SysUtils,
  Classes,
  SyncObjs,
{$ELSE}
  System.SysUtils,
  System.Classes,
  System.SyncObjs,
{$ENDIF}
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Events,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Network,
  TFFmpeg.Media.Reader,
  TFFmpeg.Media.Writer,
  TFFmpeg.Media.Internal.Destinations,
  TFFmpeg.Media.Internal.Events,
  TFFmpeg.Media.Internal.Frames,
  TFFmpeg.Media.Internal.Ranges;

const
  // How far pictures are made ahead of their time, for the encoder.
  LEAD_MILLISECONDS = 500;
  // Decoded ahead before an item starts, and after a live source stalled.
  BUFFER = 500000;
  // What one stream may be behind the other in a file.
  SKEW = 400000;
  // A file is not read further than this; a live source leaves out the rest.
  MAX_BUFFER = 1500000;
  MAX_BYTES = 134217728;
  // The last picture stays for this long before the filler replaces it.
  HOLD = 1000000;
  RETRY_MILLISECONDS = 1000;
  // A live source is opened this early before its turn.
  PRELOAD = 15000000;
  SKIP_MILLISECONDS = 3000;
  // Irregular timestamps of consecutive sound.
  SOUND_TOLERANCE = 20000;
  TOLERANCE = 50000;

type
  // The sending side of a list.
  IPlaylistControl = interface
    ['{B8D1C1B4-5B0A-4B0C-8E0F-6D1B54A0F2C7}']
    procedure Attach;
    procedure Detach;
    function Next(out AEntry: TMediaPlaylistEntry): Boolean;
    // False if another item is next by now.
    function Take(AID: Integer): Boolean;
    // The current item is over.
    procedure Settle(AState: TMediaPlaylistState);
    function DropFailed(AID: Integer): Boolean;
    function TakeSkip: Boolean;
    procedure SetTimes(const APosition, ARemaining: TMediaTime);
    function IsFinishing: Boolean;
    function IsStopped: Boolean;
  end;

  TPlaylist = class(TInterfacedObject, IMediaPlaylist, IPlaylistControl)
  private
    FLock: TCriticalSection;
    FEntries: TMediaPlaylistEntries;
    FCurrent: TMediaPlaylistEntry;
    FPosition: TMediaTime;
    FRemaining: TMediaTime;
    FLastID: Integer;
    FRepeats: Boolean;
    FAttached: Boolean;
    FSkip: Boolean;
    FFinishing: Boolean;
    FStopped: Boolean;
    function IndexOf(AID: Integer): Integer;
    procedure InsertAt(AIndex: Integer; const AEntry: TMediaPlaylistEntry);
    procedure DeleteAt(AIndex: Integer);
    function Move(AID, ABeforeID: Integer): Boolean;
  public
    constructor Create;
    destructor Destroy; override;
    function Add(const AItem: TMediaPlaylistItem): Integer;
    function InsertBefore(AID: Integer; const AItem: TMediaPlaylistItem): Integer;
    function MoveBefore(AID, ABeforeID: Integer): Boolean;
    function Remove(AID: Integer): Boolean;
    function PlayNow(AID: Integer): Boolean;
    procedure Clear;
    procedure Skip;
    procedure Finish;
    procedure Stop;
    function GetEntries: TMediaPlaylistEntries;
    function GetCurrent: TMediaPlaylistEntry;
    function GetPosition: TMediaTime;
    function GetRemaining: TMediaTime;
    function GetRepeats: Boolean;
    procedure SetRepeats(AValue: Boolean);
    procedure Attach;
    procedure Detach;
    function Next(out AEntry: TMediaPlaylistEntry): Boolean;
    function Take(AID: Integer): Boolean;
    procedure Settle(AState: TMediaPlaylistState);
    function DropFailed(AID: Integer): Boolean;
    function TakeSkip: Boolean;
    procedure SetTimes(const APosition, ARemaining: TMediaTime);
    function IsFinishing: Boolean;
    function IsStopped: Boolean;
  end;

  TSoundPiece = record
    Position: Int64;
    Count: Integer;
    Bytes: TBytes;
  end;

  // Decodes one item ahead in its own thread. Times are microseconds of the source.
  TPlaylistSource = class(TThread)
  private
    FLock: TCriticalSection;
    FEntry: TMediaPlaylistEntry;
    FSettings: TMediaReaderSettings;
    FRelay: TMediaMessageRelay;
    FPrefix: String;
    FCancel: IMediaCancellationSource;
    FLoop: Boolean;
    FFrom: Int64;
    FVideo: Array of IMediaVideoFrame;
    FVideoTimes: Array of Int64;
    FSound: Array of TSoundPiece;
    FStream: TMediaStreamInfo;
    FLength: TMediaTime;
    FHasVideo: Boolean;
    FHasSound: Boolean;
    FPictures: Int64;
    FFrameLength: Int64;
    FVideoEnd: Int64;
    FSoundEnd: Int64;
    FBytes: Int64;
    FFull: Boolean;
    FDone: Boolean;
    FErrorText: String;
    // Added to the times of a repeated file.
    FShift: Int64;
    procedure Play;
    procedure PushVideo(const AFrame: IMediaVideoFrame);
    procedure PushSound(const ABuffer: IMediaAudioBuffer);
    procedure DropVideo(ACount: Integer);
    procedure DropSound(ACount: Integer);
    // Both streams are known up to here.
    function Reached: Int64;
    function First: Int64;
    function Crowded: Boolean;
    procedure Trim;
    function ToSamples(ATime: Int64): Int64;
  protected
    procedure Execute; override;
  public
    constructor Create(const AEntry: TMediaPlaylistEntry; const ASettings: TMediaReaderSettings; ALoop: Boolean; ARelay: TMediaMessageRelay);
    destructor Destroy; override;
    procedure Cancel;
    function Ready: Boolean;
    function Done: Boolean;
    function Failed: Boolean;
    function Covers(ATime: Int64): Boolean;
    // Where to begin, and for live sources also where to go on.
    function Entrance: Int64;
    // How much waits behind this time.
    function Backlog(ATime: Int64): Int64;
    function Over(ATime: Int64): Boolean;
    function Still: Boolean;
    function EndTime: TMediaTime;
    // Forgets earlier pictures. Nil without any.
    function Picture(ATime: Int64; out AStream: TMediaStreamInfo): IMediaVideoFrame;
    // Missing sound is silence.
    function Sound(APosition: Int64; ACount, ABlock: Integer): TBytes;
    property Entry: TMediaPlaylistEntry read FEntry;
    property ErrorText: String read FErrorText;
  end;

  // A source that has begun, and how far it was played.
  TPlayer = record
    Source: TPlaylistSource;
    Origin: Int64;
    Ticks: Int64;
    SoundPosition: Int64;
    // Output frames since the item began, and those without new material.
    Played: Int64;
    Starved: Int64;
    Holding: Boolean;
    RetryAt: UInt64;
  end;

  TPlaylistReader = class(TInterfacedObject, IMediaReader)
  private
    FList: IPlaylistControl;
    FSettings: TMediaPlaylistSettings;
    FDestination: String;
    FToken: IMediaCancellationToken;
    FReaderSettings: TMediaReaderSettings;
    FRelay: TMediaMessageRelay;
    FInfo: TMediaInfo;
    FBlank: IMediaVideoFrame;
    FBlankStream: TMediaStreamInfo;
    FLayout: TMediaChannelLayout;
    FFrameRate: TMediaRate;
    FRate: Integer;
    FBlock: Integer;
    FCurrent: TPlayer;
    FFiller: TPlayer;
    FNext: TPlaylistSource;
    FOld: Array of TPlaylistSource;
    FSkipping: Boolean;
    FSkipAt: UInt64;
    FFrame: Int64;
    FSamples: Int64;
    FClock: UInt64;
    FStarted: Boolean;
    FShowsFiller: Boolean;
    FSound: IMediaAudioBuffer;
    FPicture: IMediaVideoFrame;
    FEnded: Boolean;
    function FrameTime(ACount: Int64): Int64;
    function CreateSource(const AEntry: TMediaPlaylistEntry; ALoop: Boolean): TPlaylistSource;
    procedure Discard(var ASource: TPlaylistSource);
    procedure Reap(AWait: Boolean);
    procedure Notify(const AEntry: TMediaPlaylistEntry; AState: TMediaPlaylistState; const AErrorText: String = '');
    function LocalTime(const APlayer: TPlayer): Int64;
    procedure Enter(var APlayer: TPlayer);
    procedure PrepareNext;
    procedure Settle(AState: TMediaPlaylistState; const AErrorText: String = '');
    procedure CheckCurrent;
    procedure Schedule;
    procedure ReportTimes;
    // False if the source has nothing for the next frame.
    function Advance(var APlayer: TPlayer; ACount: Integer; AMayWait: Boolean; out APicture: IMediaVideoFrame;
      out AStream: TMediaStreamInfo; out ASound: TBytes): Boolean;
    procedure MakeFrame;
    function Interrupted: Boolean;
  public
    constructor Create(const AList: IPlaylistControl; const ADestination: String; const ASettings: TMediaPlaylistSettings;
      const AToken: IMediaCancellationToken);
    destructor Destroy; override;
    function GetInfo: TMediaInfo;
    function GetPresentationOrigin: TMediaTime;
    function ReadSample(out ASample: IMediaSample): TMediaReadStatus;
    procedure Seek(const APosition: TMediaTime);
    procedure Close;
  end;

function CreatePlaylist: IMediaPlaylist;
begin
  Result:=TPlaylist.Create;
end;

procedure Pause(AMilliseconds: Cardinal);
begin
  {$IFDEF FPC}SysUtils{$ELSE}System.SysUtils{$ENDIF}.Sleep(AMilliseconds);
end;

constructor TPlaylist.Create;
begin
  inherited Create;
  FLock:=TCriticalSection.Create;
end;

destructor TPlaylist.Destroy;
begin
  FLock.Free;
  inherited Destroy;
end;

function TPlaylist.IndexOf(AID: Integer): Integer;
begin
  Result:=High(FEntries);
  while (Result >= 0) AND (FEntries[Result].ID <> AID) do
    Dec(Result);
end;

procedure TPlaylist.InsertAt(AIndex: Integer; const AEntry: TMediaPlaylistEntry);
var
  I: Integer;
begin
  SetLength(FEntries, Length(FEntries) + 1);
  for I:=High(FEntries) downto AIndex + 1 do
    FEntries[I]:=FEntries[I - 1];
  FEntries[AIndex]:=AEntry;
end;

procedure TPlaylist.DeleteAt(AIndex: Integer);
var
  I: Integer;
begin
  for I:=AIndex to High(FEntries) - 1 do
    FEntries[I]:=FEntries[I + 1];
  SetLength(FEntries, Length(FEntries) - 1);
end;

function TPlaylist.Add(const AItem: TMediaPlaylistItem): Integer;
begin
  Result:=InsertBefore(0, AItem);
end;

function TPlaylist.InsertBefore(AID: Integer; const AItem: TMediaPlaylistItem): Integer;
var
  Entry: TMediaPlaylistEntry;
  Index: Integer;
begin
  AItem.Validate;
  Entry:=Default(TMediaPlaylistEntry);
  Entry.Item:=AItem;
  FLock.Acquire;
  try
    Inc(FLastID);
    Result:=FLastID;
    Entry.ID:=Result;
    Index:=IndexOf(AID);
    if Index < 0 then
      Index:=Length(FEntries);
    InsertAt(Index, Entry);
  finally
    FLock.Release;
  end;
end;

function TPlaylist.Move(AID, ABeforeID: Integer): Boolean;
var
  Entry: TMediaPlaylistEntry;
  Index: Integer;
begin
  Index:=IndexOf(AID);
  Result:=(Index >= 0) AND (AID <> ABeforeID) AND ((ABeforeID = 0) OR (IndexOf(ABeforeID) >= 0));
  if NOT Result then
    Exit;
  Entry:=FEntries[Index];
  DeleteAt(Index);
  Index:=Length(FEntries);
  if ABeforeID <> 0 then
    Index:=IndexOf(ABeforeID);
  InsertAt(Index, Entry);
end;

function TPlaylist.MoveBefore(AID, ABeforeID: Integer): Boolean;
begin
  FLock.Acquire;
  try
    Result:=Move(AID, ABeforeID);
  finally
    FLock.Release;
  end;
end;

function TPlaylist.Remove(AID: Integer): Boolean;
var
  Index: Integer;
begin
  FLock.Acquire;
  try
    Index:=IndexOf(AID);
    Result:=Index >= 0;
    if Result then
      DeleteAt(Index);
  finally
    FLock.Release;
  end;
end;

function TPlaylist.PlayNow(AID: Integer): Boolean;
begin
  FLock.Acquire;
  try
    Result:=IndexOf(AID) >= 0;
    if NOT Result then
      Exit;
    if FEntries[0].ID <> AID then
      Move(AID, FEntries[0].ID);
    FSkip:=FCurrent.ID <> 0;
  finally
    FLock.Release;
  end;
end;

procedure TPlaylist.Clear;
begin
  FLock.Acquire;
  FEntries:=nil;
  FLock.Release;
end;

procedure TPlaylist.Skip;
begin
  FLock.Acquire;
  FSkip:=FCurrent.ID <> 0;
  FLock.Release;
end;

procedure TPlaylist.Finish;
begin
  FLock.Acquire;
  FFinishing:=True;
  FLock.Release;
end;

procedure TPlaylist.Stop;
begin
  FLock.Acquire;
  FStopped:=True;
  FLock.Release;
end;

function TPlaylist.GetEntries: TMediaPlaylistEntries;
begin
  FLock.Acquire;
  try
    Result:=Copy(FEntries);
  finally
    FLock.Release;
  end;
end;

function TPlaylist.GetCurrent: TMediaPlaylistEntry;
begin
  FLock.Acquire;
  try
    Result:=FCurrent;
  finally
    FLock.Release;
  end;
end;

function TPlaylist.GetPosition: TMediaTime;
begin
  FLock.Acquire;
  Result:=FPosition;
  FLock.Release;
end;

function TPlaylist.GetRemaining: TMediaTime;
begin
  FLock.Acquire;
  Result:=FRemaining;
  FLock.Release;
end;

function TPlaylist.GetRepeats: Boolean;
begin
  Result:=FRepeats;
end;

procedure TPlaylist.SetRepeats(AValue: Boolean);
begin
  FRepeats:=AValue;
end;

procedure TPlaylist.Attach;
begin
  FLock.Acquire;
  try
    if FAttached then
      raise EFFmpegMediaError.Create(mecInvalidState, 'Playlist', 'This playlist is being sent already');
    FAttached:=True;
    FSkip:=False;
  finally
    FLock.Release;
  end;
end;

procedure TPlaylist.Detach;
begin
  FLock.Acquire;
  FAttached:=False;
  FStopped:=False;
  FFinishing:=False;
  FCurrent:=Default(TMediaPlaylistEntry);
  FPosition:=TMediaTime.Unknown;
  FRemaining:=TMediaTime.Unknown;
  FLock.Release;
end;

function TPlaylist.Next(out AEntry: TMediaPlaylistEntry): Boolean;
begin
  FLock.Acquire;
  try
    Result:=Length(FEntries) > 0;
    if Result then
      AEntry:=FEntries[0];
  finally
    FLock.Release;
  end;
end;

function TPlaylist.Take(AID: Integer): Boolean;
begin
  FLock.Acquire;
  try
    Result:=(Length(FEntries) > 0) AND (FEntries[0].ID = AID);
    if NOT Result then
      Exit;
    FCurrent:=FEntries[0];
    FCurrent.State:=mpiPlaying;
    DeleteAt(0);
  finally
    FLock.Release;
  end;
end;

procedure TPlaylist.Settle(AState: TMediaPlaylistState);
begin
  FLock.Acquire;
  try
    if FRepeats AND (AState <> mpiFailed) then
    begin
      FCurrent.State:=mpiWaiting;
      InsertAt(Length(FEntries), FCurrent);
    end;
    FCurrent:=Default(TMediaPlaylistEntry);
    FPosition:=TMediaTime.Unknown;
    FRemaining:=TMediaTime.Unknown;
    // It was meant for the item that is over.
    FSkip:=False;
  finally
    FLock.Release;
  end;
end;

function TPlaylist.DropFailed(AID: Integer): Boolean;
begin
  Result:=Remove(AID);
end;

function TPlaylist.TakeSkip: Boolean;
begin
  FLock.Acquire;
  Result:=FSkip;
  FSkip:=False;
  FLock.Release;
end;

procedure TPlaylist.SetTimes(const APosition, ARemaining: TMediaTime);
begin
  FLock.Acquire;
  FPosition:=APosition;
  FRemaining:=ARemaining;
  FLock.Release;
end;

function TPlaylist.IsFinishing: Boolean;
begin
  FLock.Acquire;
  Result:=FFinishing AND (Length(FEntries) = 0);
  FLock.Release;
end;

function TPlaylist.IsStopped: Boolean;
begin
  FLock.Acquire;
  Result:=FStopped;
  FLock.Release;
end;

constructor TPlaylistSource.Create(const AEntry: TMediaPlaylistEntry; const ASettings: TMediaReaderSettings; ALoop: Boolean;
  ARelay: TMediaMessageRelay);
begin
  FEntry:=AEntry;
  FSettings:=ASettings;
  FSettings.Input:=AEntry.Item.Input;
  FLoop:=ALoop;
  FRelay:=ARelay;
  FLock:=TCriticalSection.Create;
  FCancel:=TMediaCancellation.CreateSource;
  FLength:=TMediaTime.Unknown;
  FFrom:=0;
  if AEntry.Item.Start.Valid then
    FFrom:=AEntry.Item.Start.Microseconds;
  FVideoEnd:=FFrom;
  FSoundEnd:=FFrom;
  FFrameLength:=40000;
  FPrefix:='Filler: ';
  if AEntry.ID <> 0 then
    FPrefix:='Item ' + IntToStr(AEntry.ID) + ': ';
  inherited Create(False);
end;

destructor TPlaylistSource.Destroy;
begin
  Cancel;
  WaitFor;
  FLock.Free;
  inherited Destroy;
end;

procedure TPlaylistSource.Cancel;
begin
  FCancel.Cancel;
end;

procedure TPlaylistSource.Execute;
begin
  FRelay.Attach(FPrefix);
  try
    try
      repeat
        Play;
        FShift:=FVideoEnd;
        if FSoundEnd > FShift then
          FShift:=FSoundEnd;
        // A single picture simply stays.
      until NOT FLoop OR FCancel.Token.IsCancellationRequested OR ((FPictures <= 1) AND NOT FHasSound) OR (FShift = 0);
    except
      on E: EMediaCancelled do;
      on E: Exception do
      begin
        FLock.Acquire;
        FErrorText:=E.Message;
        FLock.Release;
      end;
    end;
  finally
    FRelay.Detach;
    FLock.Acquire;
    FDone:=True;
    FLock.Release;
  end;
end;

procedure TPlaylistSource.Play;
var
  Reader: IMediaReader;
  Sample: IMediaSample;
  Streams: TMediaStreams;
  Video, Audio, I: Integer;
begin
  if FEntry.Item.Live then
    Reader:=TMediaReader.OpenURL(FEntry.Item.Address, FSettings, FCancel.Token)
  else
    Reader:=TMediaReader.OpenFile(FEntry.Item.Address, FSettings, FCancel.Token);
  try
    Video:=TMediaProbe.SelectStream(Reader.Info, mkVideo);
    Audio:=TMediaProbe.SelectStream(Reader.Info, mkAudio);
    Streams:=Reader.Info.Streams;
    FLock.Acquire;
    try
      FHasVideo:=Video >= 0;
      FHasSound:=Audio >= 0;
      FLength:=Reader.Info.Duration;
      for I:=0 to Length(Streams) - 1 do
        if Streams[I].Index = Video then
          FStream:=Streams[I];
      if FStream.FrameRate.Known AND (FStream.FrameRate.Value >= 1) then
        FFrameLength:=Round(1000000 / FStream.FrameRate.Value);
    finally
      FLock.Release;
    end;
    SeekRange(Reader, FEntry.Item.Start, FHasVideo, FHasSound, 'Play');
    while NOT FCancel.Token.IsCancellationRequested do
    begin
      case Reader.ReadSample(Sample) of
        mrsEndOfInput, mrsCancelled: Break;
        mrsTimedOut: raise EMediaTimedOut.Create('Play');
      end;
      if NOT Sample.Timestamp.Valid then
        Continue;
      FLock.Acquire;
      try
        if Sample.Kind = mkVideo then
          PushVideo(Sample AS IMediaVideoFrame)
        else
          PushSound(Sample AS IMediaAudioBuffer);
        if FEntry.Item.Live then
          Trim;
      finally
        FLock.Release;
      end;
      Sample:=nil;
      // A live source would lose data if it had to wait.
      while NOT FEntry.Item.Live AND Crowded AND NOT FCancel.Token.IsCancellationRequested do
        Pause(3);
    end;
  finally
    Reader.Close;
  end;
end;

function TPlaylistSource.ToSamples(ATime: Int64): Int64;
begin
  Result:=ATime DIV 1000000 * FSettings.SampleRate + (ATime MOD 1000000 * FSettings.SampleRate + 500000) DIV 1000000;
end;

procedure TPlaylistSource.PushVideo(const AFrame: IMediaVideoFrame);
var
  Time: Int64;
begin
  Time:=AFrame.Timestamp.Microseconds + FShift;
  // Pictures before the start are only decoded for the first one shown.
  if (Time <= FFrom) AND NOT FEntry.Item.Live then
    DropVideo(Length(FVideo));
  SetLength(FVideo, Length(FVideo) + 1);
  SetLength(FVideoTimes, Length(FVideo));
  FVideo[High(FVideo)]:=AFrame;
  FVideoTimes[High(FVideo)]:=Time;
  Inc(FPictures);
  Inc(FBytes, Int64(AFrame.Stride) * AFrame.Height * 3 DIV 2);
  Inc(Time, FFrameLength);
  if Time > FVideoEnd then
    FVideoEnd:=Time;
end;

procedure TPlaylistSource.PushSound(const ABuffer: IMediaAudioBuffer);
var
  Piece: TSoundPiece;
  Previous: Int64;
begin
  Piece.Position:=ToSamples(ABuffer.Timestamp.Microseconds + FShift);
  Piece.Count:=ABuffer.SampleCount;
  if Length(FSound) > 0 then
  begin
    Previous:=FSound[High(FSound)].Position + FSound[High(FSound)].Count;
    if Abs(Piece.Position - Previous) < Int64(FSettings.SampleRate) * SOUND_TOLERANCE DIV 1000000 then
      Piece.Position:=Previous;
  end;
  if Piece.Position + Piece.Count <= ToSamples(FFrom) then
    Exit;
  Piece.Bytes:=ABuffer.CopyBytes;
  SetLength(FSound, Length(FSound) + 1);
  FSound[High(FSound)]:=Piece;
  Previous:=(Piece.Position + Piece.Count) * 1000000 DIV FSettings.SampleRate;
  if Previous > FSoundEnd then
    FSoundEnd:=Previous;
end;

procedure TPlaylistSource.DropVideo(ACount: Integer);
var
  I: Integer;
begin
  if ACount <= 0 then
    Exit;
  for I:=0 to ACount - 1 do
    Dec(FBytes, Int64(FVideo[I].Stride) * FVideo[I].Height * 3 DIV 2);
  for I:=ACount to High(FVideo) do
  begin
    FVideo[I - ACount]:=FVideo[I];
    FVideoTimes[I - ACount]:=FVideoTimes[I];
  end;
  SetLength(FVideo, Length(FVideo) - ACount);
  SetLength(FVideoTimes, Length(FVideo));
end;

procedure TPlaylistSource.DropSound(ACount: Integer);
var
  I: Integer;
begin
  if ACount <= 0 then
    Exit;
  for I:=ACount to High(FSound) do
    FSound[I - ACount]:=FSound[I];
  SetLength(FSound, Length(FSound) - ACount);
end;

function TPlaylistSource.Reached: Int64;
var
  Newest: Int64;
begin
  if NOT FHasSound then
    Exit(FVideoEnd);
  if NOT FHasVideo then
    Exit(FSoundEnd);
  Result:=FVideoEnd;
  Newest:=FSoundEnd;
  if FSoundEnd < FVideoEnd then
  begin
    Result:=FSoundEnd;
    Newest:=FVideoEnd;
  end;
  // One of them may pause or end early.
  if Newest - SKEW > Result then
    Result:=Newest - SKEW;
end;

function TPlaylistSource.First: Int64;
var
  Sound: Int64;
begin
  Result:=Reached;
  if Length(FVideo) > 0 then
    Result:=FVideoTimes[0];
  if Length(FSound) > 0 then
  begin
    Sound:=FSound[0].Position * 1000000 DIV FSettings.SampleRate;
    if Sound < Result then
      Result:=Sound;
  end;
  if (Result < FFrom) AND NOT FEntry.Item.Live then
    Result:=FFrom;
end;

function TPlaylistSource.Crowded: Boolean;
var
  Newest: Int64;
begin
  FLock.Acquire;
  try
    Newest:=FVideoEnd;
    if FSoundEnd > Newest then
      Newest:=FSoundEnd;
    FFull:=((Reached - First >= BUFFER) AND (Reached > FFrom)) OR (Newest - First >= MAX_BUFFER) OR (FBytes >= MAX_BYTES);
    Result:=FFull;
  finally
    FLock.Release;
  end;
end;

procedure TPlaylistSource.Trim;
var
  Limit: Int64;
  Count: Integer;
begin
  Limit:=Reached - MAX_BUFFER;
  Count:=0;
  while (Count < High(FVideo)) AND (FVideoTimes[Count] < Limit) do
    Inc(Count);
  DropVideo(Count);
  while (FBytes > MAX_BYTES) AND (Length(FVideo) > 1) do
    DropVideo(1);
  Count:=0;
  while (Count < High(FSound)) AND (FSound[Count].Position < ToSamples(Limit)) do
    Inc(Count);
  DropSound(Count);
end;

function TPlaylistSource.Ready: Boolean;
begin
  FLock.Acquire;
  Result:=FDone OR FFull OR ((Length(FVideo) + Length(FSound) > 0) AND (Reached - First >= BUFFER));
  FLock.Release;
end;

function TPlaylistSource.Done: Boolean;
begin
  FLock.Acquire;
  Result:=FDone;
  FLock.Release;
end;

function TPlaylistSource.Failed: Boolean;
begin
  FLock.Acquire;
  Result:=FDone AND (Length(FVideo) + Length(FSound) = 0);
  FLock.Release;
end;

function TPlaylistSource.Covers(ATime: Int64): Boolean;
begin
  FLock.Acquire;
  Result:=FDone OR FFull OR (Reached >= ATime - 1000);
  FLock.Release;
end;

function TPlaylistSource.Entrance: Int64;
begin
  FLock.Acquire;
  Result:=FFrom;
  if FEntry.Item.Live then
  begin
    Result:=Reached - BUFFER;
    if Result < First then
      Result:=First;
  end;
  FLock.Release;
end;

function TPlaylistSource.Backlog(ATime: Int64): Int64;
begin
  FLock.Acquire;
  Result:=Reached - ATime;
  FLock.Release;
end;

function TPlaylistSource.Still: Boolean;
begin
  FLock.Acquire;
  Result:=FDone AND (FPictures = 1) AND NOT FHasSound;
  FLock.Release;
end;

function TPlaylistSource.Over(ATime: Int64): Boolean;
var
  Finish: Int64;
begin
  FLock.Acquire;
  Finish:=FVideoEnd;
  // A little more sound than pictures does not count.
  if NOT FHasVideo OR (FSoundEnd > FVideoEnd + TOLERANCE) then
    Finish:=FSoundEnd;
  Result:=FDone AND (ATime >= Finish);
  FLock.Release;
end;

function TPlaylistSource.EndTime: TMediaTime;
begin
  FLock.Acquire;
  Result:=FLength;
  FLock.Release;
end;

function TPlaylistSource.Picture(ATime: Int64; out AStream: TMediaStreamInfo): IMediaVideoFrame;
var
  Count: Integer;
begin
  Result:=nil;
  FLock.Acquire;
  try
    Count:=0;
    while (Count < High(FVideo)) AND (FVideoTimes[Count + 1] <= ATime + 1000) do
      Inc(Count);
    DropVideo(Count);
    AStream:=FStream;
    if Length(FVideo) > 0 then
      Result:=FVideo[0];
  finally
    FLock.Release;
  end;
end;

function TPlaylistSource.Sound(APosition: Int64; ACount, ABlock: Integer): TBytes;
var
  Begins, Ends: Int64;
  I, Used: Integer;
begin
  Result:=nil;
  SetLength(Result, ACount * ABlock);
  FLock.Acquire;
  try
    Used:=0;
    for I:=0 to High(FSound) do
    begin
      Begins:=FSound[I].Position;
      Ends:=Begins + FSound[I].Count;
      if Ends <= APosition + ACount then
        Used:=I + 1;
      if Begins < APosition then
        Begins:=APosition;
      if Ends > APosition + ACount then
        Ends:=APosition + ACount;
      if Ends > Begins then
        Move(FSound[I].Bytes[(Begins - FSound[I].Position) * ABlock], Result[(Begins - APosition) * ABlock], (Ends - Begins) * ABlock);
    end;
    DropSound(Used);
  finally
    FLock.Release;
  end;
end;

constructor TPlaylistReader.Create(const AList: IPlaylistControl; const ADestination: String; const ASettings: TMediaPlaylistSettings;
  const AToken: IMediaCancellationToken);
var
  Video: TMediaVideoEncoding;
  Entry: TMediaPlaylistEntry;
  Streams: TMediaStreams;
  Bytes: TBytes;
  Color: TMediaColorInfo;
  Size, I: Integer;
begin
  inherited Create;
  FList:=AList;
  FSettings:=ASettings;
  FDestination:=ADestination;
  FToken:=AToken;
  FRelay:=TMediaMessageRelay.Create;
  FReaderSettings:=TMediaReaderSettings.Default;
  FReaderSettings.PixelFormat:=mpfNative;
  FReaderSettings.Deinterlace:=ASettings.Convert.Deinterlace;
  FRate:=ASettings.Convert.Output.Audio.SampleRate;
  FReaderSettings.SampleRate:=FRate;
  FReaderSettings.Channels:=ASettings.Convert.Output.Audio.Channels;
  FBlock:=FReaderSettings.Channels * 2;
  FLayout:=TMediaChannelLayout.Stereo;
  if FReaderSettings.Channels = 1 then
    FLayout:=TMediaChannelLayout.Mono;
  Video:=ASettings.Convert.Output.Video;
  FFrameRate:=Video.FrameRate;
  // Interlaced output is built from one picture per field.
  if Video.Scan IN [mscTopFieldFirst, mscBottomFieldFirst] then
  begin
    FFrameRate:=TMediaRate.Create(Int64(Video.FrameRate.Numerator) * 2, Video.FrameRate.Denominator);
    if FReaderSettings.Deinterlace = mdiOff then
      FReaderSettings.Deinterlace:=mdiFields;
  end;

  // Black in the size of the output, or the nearest that 4:2:0 allows.
  Video.Width:=(Video.Width + 1) DIV 2 * 2;
  Video.Height:=(Video.Height + 1) DIV 2 * 2;
  Size:=Video.Width * Video.Height;
  SetLength(Bytes, Size * 3 DIV 2);
  FillChar(Bytes[0], Size, 16);
  FillChar(Bytes[Size], Size DIV 2, 128);
  Color:=TMediaColorInfo.Rec601;
  if Video.Height >= 720 then
    Color:=TMediaColorInfo.Rec709;
  FBlank:=TMediaFrames.CopyVideo(Bytes, Video.Width, Video.Height, Video.Width, mpfYUV420P, Color, TMediaTime.FromMicroseconds(0), 0);
  FBlankStream:=Default(TMediaStreamInfo);
  FBlankStream.Kind:=mkVideo;
  FBlankStream.CodecName:='playlist';
  FBlankStream.DecoderAvailable:=True;
  FBlankStream.Width:=Video.Width;
  FBlankStream.Height:=Video.Height;
  FBlankStream.PixelAspect:=TMediaRate.Create(1, 1);
  if Video.PixelAspect.Known then
    FBlankStream.PixelAspect:=Video.PixelAspect;
  FBlankStream.FrameRate:=FFrameRate;
  FBlankStream.PixelFormatName:='yuv420p';
  FBlankStream.Color:=Color;
  SetLength(Streams, 2);
  Streams[0]:=FBlankStream;
  Streams[1].Kind:=mkAudio;
  Streams[1].Index:=1;
  Streams[1].CodecName:='playlist';
  Streams[1].DecoderAvailable:=True;
  Streams[1].SampleRate:=FRate;
  Streams[1].ChannelLayout:=FLayout;
  for I:=0 to 1 do
  begin
    Streams[I].StartTime:=TMediaTime.FromMicroseconds(0);
    Streams[I].Duration:=TMediaTime.Unknown;
  end;
  FInfo.StartTime:=TMediaTime.FromMicroseconds(0);
  FInfo.Duration:=TMediaTime.Unknown;
  FInfo.Streams:=Streams;

  if ASettings.Filler <> '' then
  begin
    Entry:=Default(TMediaPlaylistEntry);
    Entry.Item:=TMediaPlaylistItem.FromFile(ASettings.Filler);
    RequireOtherDestinations(ASettings.Filler, ADestination, ASettings.Convert.Output.Network);
    if NOT FileExists(ASettings.Filler) then
      raise EFFmpegMediaError.Create(mecInputOutput, 'Playlist', 'The filler does not exist: ' + ASettings.Filler);
    FFiller.Source:=CreateSource(Entry, True);
    FFiller.Holding:=True;
  end;
  PrepareNext;
end;

destructor TPlaylistReader.Destroy;
begin
  Close;
  FRelay.Free;
  inherited Destroy;
end;

procedure TPlaylistReader.Close;
begin
  FEnded:=True;
  Discard(FNext);
  Discard(FCurrent.Source);
  Discard(FFiller.Source);
  Reap(True);
  FPicture:=nil;
  FSound:=nil;
end;

function TPlaylistReader.GetInfo: TMediaInfo;
begin
  Result:=FInfo;
end;

function TPlaylistReader.GetPresentationOrigin: TMediaTime;
begin
  Result:=TMediaTime.FromMicroseconds(0);
end;

procedure TPlaylistReader.Seek(const APosition: TMediaTime);
begin
  raise EFFmpegMediaError.Create(mecUnsupported, 'Seek reader', 'A playlist is played once');
end;

function TPlaylistReader.Interrupted: Boolean;
begin
  Result:=Assigned(FToken) AND FToken.IsCancellationRequested;
end;

function TPlaylistReader.FrameTime(ACount: Int64): Int64;
begin
  Result:=TMediaTime.FromTicks(ACount, TMediaRate.Create(FFrameRate.Denominator, FFrameRate.Numerator)).Microseconds;
end;

function TPlaylistReader.CreateSource(const AEntry: TMediaPlaylistEntry; ALoop: Boolean): TPlaylistSource;
begin
  Result:=TPlaylistSource.Create(AEntry, FReaderSettings, ALoop, FRelay);
end;

// Its thread may still be busy, which must not hold up the output.
procedure TPlaylistReader.Discard(var ASource: TPlaylistSource);
begin
  if NOT Assigned(ASource) then
    Exit;
  ASource.Cancel;
  SetLength(FOld, Length(FOld) + 1);
  FOld[High(FOld)]:=ASource;
  ASource:=nil;
end;

procedure TPlaylistReader.Reap(AWait: Boolean);
var
  I, Kept: Integer;
begin
  Kept:=0;
  for I:=0 to High(FOld) do
    if AWait OR FOld[I].Finished then
      FOld[I].Free
    else
    begin
      FOld[Kept]:=FOld[I];
      Inc(Kept);
    end;
  SetLength(FOld, Kept);
end;

function NameOf(const AEntry: TMediaPlaylistEntry): String;
begin
  Result:=AEntry.Item.Title;
  // Addresses may contain keys.
  if (Result = '') AND NOT AEntry.Item.Live then
    Result:=Copy(AEntry.Item.Address, LastDelimiter(PathDelim + '/:', AEntry.Item.Address) + 1, MaxInt);
  Result:=Trim('item ' + IntToStr(AEntry.ID) + ' ' + Result);
end;

procedure TPlaylistReader.Notify(const AEntry: TMediaPlaylistEntry; AState: TMediaPlaylistState; const AErrorText: String);
var
  Entry: TMediaPlaylistEntry;
begin
  Entry:=AEntry;
  Entry.State:=AState;
  Entry.ErrorText:=AErrorText;
  if AState = mpiFailed then
    PostMediaMessage(mmlWarning, 'Leaving out ' + NameOf(AEntry) + ': ' + AErrorText)
  else
  if AState = mpiPlaying then
    if AEntry.ID = 0 then
      PostMediaMessage(mmlInfo, 'Showing the filler')
    else
      PostMediaMessage(mmlInfo, 'Playing ' + NameOf(AEntry));
  if Assigned(FSettings.OnChange) then
    FSettings.OnChange(Entry);
end;

function TPlaylistReader.LocalTime(const APlayer: TPlayer): Int64;
begin
  Result:=APlayer.Origin + FrameTime(APlayer.Ticks);
end;

procedure TPlaylistReader.Enter(var APlayer: TPlayer);
begin
  APlayer.Origin:=APlayer.Source.Entrance;
  APlayer.Ticks:=0;
  APlayer.SoundPosition:=APlayer.Source.ToSamples(APlayer.Origin);
  APlayer.Holding:=False;
end;

procedure TPlaylistReader.PrepareNext;
var
  Entry: TMediaPlaylistEntry;
  Remaining: TMediaTime;
  Found: Boolean;
begin
  while True do
  begin
    Found:=FList.Next(Entry);
    if Assigned(FNext) AND (NOT Found OR (FNext.Entry.ID <> Entry.ID)) then
      Discard(FNext);
    if NOT Found then
      Exit;
    if NOT Assigned(FNext) then
    begin
      // No connection for hours before the turn of a live source.
      if Entry.Item.Live AND Assigned(FCurrent.Source) AND NOT FSkipping then
      begin
        Remaining:=(FList AS IMediaPlaylist).Remaining;
        if Remaining.Valid AND (Remaining.Microseconds > PRELOAD) then
          Exit;
      end;
      try
        RequireOtherDestinations(Entry.Item.Address, FDestination, FSettings.Convert.Output.Network);
        FNext:=CreateSource(Entry, False);
      except
        on E: EFFmpegMediaError do
        begin
          if FList.DropFailed(Entry.ID) then
            Notify(Entry, mpiFailed, E.Message);
          Continue;
        end;
      end;
      Exit;
    end;
    // A live source with a duration may still come.
    if NOT FNext.Failed OR (Entry.Item.Live AND Entry.Item.Duration.Valid) then
      Exit;
    if FList.DropFailed(Entry.ID) then
      if FNext.ErrorText <> '' then
        Notify(Entry, mpiFailed, FNext.ErrorText)
      else
        Notify(Entry, mpiFailed, 'It contains nothing to play');
    Discard(FNext);
  end;
end;

procedure TPlaylistReader.Settle(AState: TMediaPlaylistState; const AErrorText: String);
var
  Entry: TMediaPlaylistEntry;
begin
  Entry:=FCurrent.Source.Entry;
  Discard(FCurrent.Source);
  FSkipping:=False;
  FList.Settle(AState);
  Notify(Entry, AState, AErrorText);
end;

procedure TPlaylistReader.CheckCurrent;
var
  Item: TMediaPlaylistItem;
  Entry: TMediaPlaylistEntry;
  Half: Int64;
  Over: Boolean;
begin
  if NOT Assigned(FCurrent.Source) then
    Exit;
  if FList.TakeSkip AND NOT FSkipping then
  begin
    FSkipping:=True;
    FSkipAt:=MediaClock;
    PrepareNext;
  end;
  if FSkipping then
    if NOT Assigned(FNext) OR FNext.Ready OR (MediaClock - FSkipAt > SKIP_MILLISECONDS) then
    begin
      Settle(mpiSkipped);
      Exit;
    end;
  Entry:=FCurrent.Source.Entry;
  Item:=Entry.Item;
  Half:=FrameTime(1) DIV 2;
  if Item.Duration.Valid then
    if FrameTime(FCurrent.Played) + Half >= Item.Duration.Microseconds then
    begin
      Settle(mpiFinished);
      Exit;
    end;
  // A live source that stalled has shown everything it had.
  Over:=FCurrent.Source.Over(LocalTime(FCurrent) + Half) OR (Item.Live AND FCurrent.Holding AND FCurrent.Source.Done);
  if NOT Over OR (Item.Duration.Valid AND FCurrent.Source.Still AND NOT Item.Live) then
    Exit;
  if NOT Item.Live OR NOT Item.Duration.Valid then
  begin
    if FCurrent.Source.ErrorText <> '' then
      Settle(mpiFailed, FCurrent.Source.ErrorText)
    else
      Settle(mpiFinished);
    Exit;
  end;
  // Its time is not over, so the sender may come back.
  if FCurrent.RetryAt = 0 then
  begin
    FCurrent.RetryAt:=MediaClock + RETRY_MILLISECONDS;
    if FCurrent.Source.ErrorText <> '' then
      PostMediaMessage(mmlWarning, 'Trying again to receive ' + NameOf(Entry) + ': ' + FCurrent.Source.ErrorText)
    else
      PostMediaMessage(mmlWarning, 'Trying again to receive ' + NameOf(Entry));
  end;
  FCurrent.Holding:=True;
  if (MediaClock < FCurrent.RetryAt) OR NOT FCurrent.Source.Finished then
    Exit;
  Discard(FCurrent.Source);
  FCurrent.Source:=CreateSource(Entry, False);
  FCurrent.RetryAt:=0;
end;

procedure TPlaylistReader.Schedule;
var
  Entry: TMediaPlaylistEntry;
begin
  Reap(False);
  FRelay.Deliver;
  CheckCurrent;
  PrepareNext;
  if NOT Assigned(FCurrent.Source) AND Assigned(FNext) then
  begin
    Entry:=FNext.Entry;
    if (FNext.Ready OR (Entry.Item.Live AND Entry.Item.Duration.Valid)) AND FList.Take(Entry.ID) then
    begin
      FCurrent:=Default(TPlayer);
      FCurrent.Source:=FNext;
      FNext:=nil;
      FCurrent.Holding:=NOT FCurrent.Source.Ready;
      // Nothing was shown yet that could stay.
      if FCurrent.Holding then
        FCurrent.Starved:=MaxInt;
      if NOT FCurrent.Holding then
        Enter(FCurrent);
      FShowsFiller:=False;
      Notify(Entry, mpiPlaying);
      PrepareNext;
    end;
  end;
  ReportTimes;
  if NOT Assigned(FCurrent.Source) AND FList.IsFinishing then
    FEnded:=True;
end;

procedure TPlaylistReader.ReportTimes;
var
  Played, Remaining: TMediaTime;
  Item: TMediaPlaylistItem;
begin
  if NOT Assigned(FCurrent.Source) then
    Exit;
  Item:=FCurrent.Source.Entry.Item;
  Played:=TMediaTime.FromMicroseconds(FrameTime(FCurrent.Played));
  Remaining:=TMediaTime.Unknown;
  if NOT Item.Live then
  begin
    Remaining:=FCurrent.Source.EndTime;
    if Remaining.Valid then
      Remaining:=TMediaTime.FromMicroseconds(Remaining.Microseconds - LocalTime(FCurrent));
  end;
  if Item.Duration.Valid then
    if NOT Remaining.Valid OR FCurrent.Source.Still OR (Item.Duration.Subtract(Played).Compare(Remaining) < 0) then
      Remaining:=Item.Duration.Subtract(Played);
  if Remaining.Valid AND (Remaining.Microseconds < 0) then
    Remaining:=TMediaTime.FromMicroseconds(0);
  FList.SetTimes(Played, Remaining);
end;

function TPlaylistReader.Advance(var APlayer: TPlayer; ACount: Integer; AMayWait: Boolean; out APicture: IMediaVideoFrame;
  out AStream: TMediaStreamInfo; out ASound: TBytes): Boolean;
var
  Live: Boolean;
  Limit: UInt64;
  Finish: Int64;
begin
  Live:=APlayer.Source.Entry.Item.Live;
  if APlayer.Holding then
  begin
    if NOT APlayer.Source.Ready OR APlayer.Source.Failed OR (Live AND APlayer.Source.Done) then
      Exit(False);
    Enter(APlayer);
  end;
  // The application, the encoder or the connection stood still, or the sender's clock is faster.
  if Live AND (APlayer.Source.Backlog(LocalTime(APlayer)) > MAX_BUFFER - BUFFER DIV 4) then
    Enter(APlayer);
  Finish:=APlayer.Origin + FrameTime(APlayer.Ticks + 1);
  // There is a little time left until this frame is due.
  Limit:=FClock + UInt64(FrameTime(FFrame) DIV 1000);
  while AMayWait AND NOT APlayer.Source.Covers(Finish) AND (MediaClock + 100 < Limit) AND NOT Interrupted do
    Pause(3);
  Result:=APlayer.Source.Covers(Finish);
  if NOT Result then
  begin
    // Collect some reserve before going on.
    APlayer.Holding:=Live;
    Exit;
  end;
  APicture:=APlayer.Source.Picture(LocalTime(APlayer), AStream);
  ASound:=APlayer.Source.Sound(APlayer.SoundPosition, ACount, FBlock);
  Inc(APlayer.SoundPosition, ACount);
  Inc(APlayer.Ticks);
end;

procedure TPlaylistReader.MakeFrame;
var
  Picture, FillerPicture: IMediaVideoFrame;
  Stream, FillerStream: TMediaStreamInfo;
  Sound, FillerSound: TBytes;
  Entry: TMediaPlaylistEntry;
  Streams: TMediaStreams;
  Time, Finish: Int64;
  Count: Integer;
  Plays, HasSound: Boolean;
begin
  Time:=FrameTime(FFrame);
  Finish:=FrameTime(FFrame + 1);
  Count:=TMediaTime.FromMicroseconds(Finish).ToTicks(TMediaRate.Create(1, FRate)) - FSamples;
  Picture:=nil;
  Plays:=False;
  HasSound:=False;
  if Assigned(FCurrent.Source) then
  begin
    Plays:=Advance(FCurrent, Count, FCurrent.Starved = 0, Picture, Stream, Sound);
    HasSound:=Plays;
    if Plays then
      FCurrent.Starved:=0
    else
    begin
      if FCurrent.Starved < MaxInt then
        Inc(FCurrent.Starved);
      // The last picture stays for a moment.
      if FrameTime(FCurrent.Starved) < HOLD then
      begin
        Picture:=FPicture;
        Stream:=FInfo.Streams[0];
        Plays:=True;
      end;
    end;
    Inc(FCurrent.Played);
  end;
  if NOT Plays AND NOT FShowsFiller then
  begin
    FShowsFiller:=True;
    Entry:=Default(TMediaPlaylistEntry);
    if Assigned(FFiller.Source) then
      Entry:=FFiller.Source.Entry;
    Notify(Entry, mpiPlaying);
  end;
  if Plays then
    FShowsFiller:=False;
  // The filler also accompanies items that are sound only.
  if NOT Assigned(Picture) then
  begin
    Picture:=FBlank;
    Stream:=FBlankStream;
    if Assigned(FFiller.Source) then
    begin
      if FFiller.Source.Done AND (FFiller.Source.ErrorText <> '') then
      begin
        PostMediaMessage(mmlWarning, 'The filler cannot be played, showing black: ' + FFiller.Source.ErrorText);
        Discard(FFiller.Source);
      end else
      if Advance(FFiller, Count, False, FillerPicture, FillerStream, FillerSound) then
      begin
        if Assigned(FillerPicture) then
        begin
          Picture:=FillerPicture;
          Stream:=FillerStream;
        end;
        if NOT HasSound then
          Sound:=FillerSound;
        HasSound:=True;
      end;
    end;
  end;
  if NOT HasSound then
  begin
    Sound:=nil;
    SetLength(Sound, Count * FBlock);
  end;
  Stream.Index:=0;
  Stream.FrameRate:=FFrameRate;
  Stream.StartTime:=TMediaTime.FromMicroseconds(0);
  Stream.Duration:=TMediaTime.Unknown;
  Streams:=FInfo.Streams;
  Streams[0]:=Stream;
  FInfo.Streams:=Streams;
  FPicture:=RetimeVideo(Picture, TMediaTime.FromMicroseconds(Time), TMediaTime.FromMicroseconds(Finish - Time), 0);
  FSound:=nil;
  if Count > 0 then
    FSound:=CreateAudioCopy(Sound, Count, FRate, msfS16, FLayout, TMediaTime.FromTicks(FSamples, TMediaRate.Create(1, FRate)), 1, False);
  Inc(FSamples, Count);
  Inc(FFrame);
end;

function TPlaylistReader.ReadSample(out ASample: IMediaSample): TMediaReadStatus;
var
  Due: Int64;
begin
  ASample:=nil;
  if Assigned(FSound) then
  begin
    ASample:=FSound;
    FSound:=nil;
    Exit(mrsSample);
  end;
  if NOT FStarted then
  begin
    // Give the first item a chance to begin at once.
    FClock:=MediaClock;
    while NOT Interrupted AND (MediaClock - FClock < 1000) do
    begin
      PrepareNext;
      if NOT Assigned(FNext) OR FNext.Ready then
        Break;
      Pause(3);
    end;
    FClock:=MediaClock;
    FStarted:=True;
  end;
  Due:=Int64(FClock) + FrameTime(FFrame) DIV 1000 - LEAD_MILLISECONDS;
  while (Int64(MediaClock) < Due) AND NOT Interrupted AND NOT FList.IsStopped do
    Pause(5);
  if Interrupted then
    Exit(mrsCancelled);
  if NOT FEnded AND NOT FList.IsStopped then
    Schedule;
  if FEnded OR FList.IsStopped then
    Exit(mrsEndOfInput);
  MakeFrame;
  ASample:=FPicture;
  Result:=mrsSample;
end;

function SendPlaylist(const APlaylist: IMediaPlaylist; const ADestination: String; const ASettings: TMediaPlaylistSettings;
  AProgress: TMediaProgressCallback; const AToken: IMediaCancellationToken): TMediaConversionResult;
var
  Control: IPlaylistControl;
  Settings: TMediaPlaylistSettings;
  Convert: TMediaAVConvertSettings;
  Output: TMediaWriterSettings;
  Network: TMediaNetworkSettings;
  Reader: IMediaReader;
begin
  if NOT Supports(APlaylist, IPlaylistControl, Control) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Send playlist', 'Create the list with TMediaPlaylists');
  Settings:=ASettings;
  Convert:=Settings.Convert;
  Output:=Convert.Output;
  Network:=Output.Network;
  if NOT Network.Enabled then
    Network:=TMediaNetworkSettings.Live;
  Network.Realtime:=True;
  Output.Network:=Network;
  if Output.MuxerName = 'mp4' then
    Output.MuxerName:='';
  if Output.MuxerName = '' then
    Output.MuxerName:=OutputMuxer(ADestination, Network);
  Convert.Output:=Output;
  Convert.CopyChapters:=False;
  // The pictures come at exactly this rate.
  Convert.VideoTiming:=mvpConstantRate;
  Settings.Convert:=Convert;
  Settings.Validate;
  Control.Attach;
  try
    Reader:=TPlaylistReader.Create(Control, ADestination, Settings, AToken);
    try
      ContinueMediaScope;
      Result:=TMediaConvert.FromReader(Reader, ADestination, Convert, AProgress, AToken);
    finally
      Reader.Close;
    end;
  finally
    Control.Detach;
  end;
end;

end.
