program MediaStreamSmoke;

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
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Reader,
  TFFmpeg.Media.Streams,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Errors;

type
  // A 512 MiB PCM source without a matching allocation or fixture file.
  TVirtualWave = class(TStream)
  private
    FHeader: Array[0..43] of Byte;
    FPosition: Int64;
    FReadBytes: PInt64;
    FDestroyed: PBoolean;
    FFailRead: Boolean;
  protected
    function GetSize: Int64; override;
  public
    constructor Create(AReadBytes: PInt64; ADestroyed: PBoolean; AFailRead: Boolean = False);
    destructor Destroy; override;
    function Read(var ABuffer; ACount: LongInt): LongInt; override;
    function Write(const ABuffer; ACount: LongInt): LongInt; override;
    function Seek(const AOffset: Int64; AOrigin: TSeekOrigin): Int64; override;
  end;

procedure Check(ACondition: Boolean; const AMessage: String);
begin
  if NOT ACondition then raise Exception.Create(AMessage);
  WriteLn('PASS ', AMessage);
end;

constructor TVirtualWave.Create(AReadBytes: PInt64; ADestroyed: PBoolean; AFailRead: Boolean);
const
  Tags: Array[0..3] of AnsiString = ('RIFF', 'WAVE', 'fmt ', 'data');
begin
  inherited Create;
  FReadBytes:=AReadBytes;
  FDestroyed:=ADestroyed;
  FFailRead:=AFailRead;
  Move(Tags[0][1], FHeader[0], 4);
  PCardinal(@FHeader[4])^:=Cardinal(GetSize - 8);
  Move(Tags[1][1], FHeader[8], 4);
  Move(Tags[2][1], FHeader[12], 4);
  PCardinal(@FHeader[16])^:=16;
  PWord(@FHeader[20])^:=1;
  PWord(@FHeader[22])^:=1;
  PCardinal(@FHeader[24])^:=48000;
  PCardinal(@FHeader[28])^:=96000;
  PWord(@FHeader[32])^:=2;
  PWord(@FHeader[34])^:=16;
  Move(Tags[3][1], FHeader[36], 4);
  PCardinal(@FHeader[40])^:=Cardinal(GetSize - 44);
end;

destructor TVirtualWave.Destroy;
begin
  FDestroyed^:=True;
  inherited;
end;

function TVirtualWave.GetSize: Int64;
begin
  Result:=44 + Int64(512) * 1024 * 1024;
end;

function TVirtualWave.Read(var ABuffer; ACount: LongInt): LongInt;
var
  I: Integer;
  Position: Int64;
  Bytes: PByte;
begin
  Result:=0;
  if FFailRead then raise EStreamError.Create('Injected stream read failure.');
  if ACount > GetSize - FPosition then ACount:=Integer(GetSize - FPosition);
  if ACount < 0 then raise EStreamError.Create('Invalid read count.');
  if FReadBytes^ + ACount > 10 * 1024 * 1024 then raise EStreamError.Create('Reader exceeded the fixture read budget.');
  Bytes:=@ABuffer;
  for I:=0 to ACount - 1 do
  begin
    Position:=FPosition + I;
    if Position < Length(FHeader) then Bytes[I]:=FHeader[Integer(Position)]
    else if (Position MOD 2) = 0 then Bytes[I]:=$D2
    else Bytes[I]:=$04;
  end;
  Inc(FPosition, ACount);
  Inc(FReadBytes^, ACount);
  Result:=ACount;
end;

function TVirtualWave.Write(const ABuffer; ACount: LongInt): LongInt;
begin
  Result:=0;
  raise EStreamError.Create('Read-only fixture.');
end;

function TVirtualWave.Seek(const AOffset: Int64; AOrigin: TSeekOrigin): Int64;
var
  Base: Int64;
begin
  Base:=0;
  case AOrigin of
    soBeginning: Base:=0;
    soCurrent: Base:=FPosition;
    soEnd: Base:=GetSize;
    else raise EStreamError.Create('Invalid fixture seek origin.');
  end;
  if (AOffset < -Base) OR (AOffset > GetSize - Base) then raise EStreamError.Create('Invalid fixture seek.');
  FPosition:=Base + AOffset;
  Result:=FPosition;
end;

procedure CheckSample(const AReader: IMediaReader);
var
  Sample: IMediaSample;
  Audio: IMediaAudioBuffer;
  Bytes: TBytes;
begin
  Check(AReader.ReadSample(Sample) = mrsSample, 'stream input returns a decoded sample');
  Audio:=Sample AS IMediaAudioBuffer;
  Bytes:=Audio.CopyBytes;
  Check((Audio.SampleRate = 48000) AND (Audio.ChannelLayout.Channels = 1) AND
    (Length(Bytes) > 1) AND (PSmallInt(@Bytes[0])^ = 1234), 'large virtual WAV retains PCM identity');
end;

procedure Run;
var
  Input: IMediaInputStream;
  Reader: IMediaReader;
  Sample: IMediaSample;
  Settings: TMediaReaderSettings;
  InputSettings: TMediaInputSettings;
  Cancellation: IMediaCancellationSource;
  ReadBytes: Int64;
  Destroyed, Failed: Boolean;
begin
  ReadBytes:=0;
  Destroyed:=False;
  Settings:=TMediaReaderSettings.Default;
  Settings.VideoStreamIndex:=-2;
  Settings.Channels:=1;
  InputSettings:=Settings.Input;
  InputSettings.MaxProbeBytes:=65536;
  InputSettings.TimeoutMilliseconds:=10000;
  InputSettings.Options:=[TMediaOption.Create(mosDemuxer, 'format_whitelist', 'wav')];
  Settings.Input:=InputSettings;
  Input:=TMediaInputStreams.Take(TVirtualWave.Create(@ReadBytes, @Destroyed));
  Input.Seek(100, soBeginning);
  Cancellation:=TMediaCancellation.CreateSource;
  Reader:=TMediaReader.OpenStream(Input, Settings, Cancellation.Token);
  Input:=nil;
  try
    Check(NOT Destroyed, 'reader retains its stream after caller releases ownership');
    CheckSample(Reader);
    Reader.Seek(TMediaTime.FromSeconds(600));
    CheckSample(Reader);
    Reader.Seek(TMediaTime.FromSeconds(0));
    CheckSample(Reader);
    Check(ReadBytes < 10 * 1024 * 1024, '512 MiB input is consumed incrementally within the fixture read budget');
    Cancellation.Cancel;
    Check(Reader.ReadSample(Sample) = mrsCancelled, 'stream reader observes cancellation');
  finally
    Reader.Close;
    Reader:=nil;
  end;
  Check(Destroyed, 'closing the reader releases its owned stream');

  ReadBytes:=0;
  Destroyed:=False;
  Input:=TMediaInputStreams.Take(TVirtualWave.Create(@ReadBytes, @Destroyed, True));
  Failed:=False;
  try
    Reader:=TMediaReader.OpenStream(Input, Settings);
  except
    on EFFmpegMediaError do Failed:=True;
  end;
  Reader:=nil;
  Input:=nil;
  Check(Failed AND Destroyed, 'stream read exceptions become media errors and failed open releases ownership');
end;

begin
  try
    Run;
  except
    on E: Exception do
    begin
      WriteLn(E.ClassName, ': ', E.Message);
      ExitCode:=1;
    end;
  end;
end.
