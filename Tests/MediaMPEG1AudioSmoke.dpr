program MediaMPEG1AudioSmoke;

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
  TFFmpeg.Media.MPEG1Audio,
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Errors;

type
  TShortStream = class(TBytesStream)
  public
    FCancel: IMediaCancellationSource;
    function Read(var ABuffer; ACount: Longint): Longint; override;
  end;

function TShortStream.Read(var ABuffer; ACount: Longint): Longint;
begin
  if ACount > 1 then ACount:=1;
  Result:=inherited Read(ABuffer, ACount);
  if Assigned(FCancel) then FCancel.Cancel;
end;

procedure Check(AValue: Boolean; const AMessage: String);
begin
  if NOT AValue then raise Exception.Create(AMessage);
end;

function Frames(ARateIndex, ABitIndex: Integer; APadding, ACRC, AStereo: Boolean): TBytes;
const
  RATES: Array[0..2] of Integer = (44100, 48000, 32000);
  BITS: Array[1..14] of Integer = (32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384);
var
  Size, I, At: Integer;
begin
  Result:=nil;
  Size:=144000 * BITS[ABitIndex] DIV RATES[ARateIndex] + Ord(APadding);
  SetLength(Result, Size * 3);
  FillChar(Result[0], Length(Result), 0);
  for I:=0 to 2 do
  begin
    At:=I * Size;
    Result[At]:=$FF;
    Result[At + 1]:=$FD - Ord(ACRC);
    Result[At + 2]:=(ABitIndex SHL 4) OR (ARateIndex SHL 2) OR (Ord(APadding) SHL 1);
    Result[At + 3]:=$C0;
    if AStereo then Result[At + 3]:=0;
  end;
end;

procedure Run;
const
  EXPECTED_RATES: Array[0..2] of Integer = (44100, 48000, 32000);
  EXPECTED_BITS: Array[1..14] of Integer = (32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384);
var
  Rate, Bit, Padding, CRC, Stereo, Cases, Size: Integer;
  Bytes, Changed: TBytes;
  Stream: TBytesStream;
  Short: TShortStream;
  Info: TMediaMPEG1Layer2Info;
  Cancellation: IMediaCancellationSource;
  Failed: Boolean;
begin
  Cases:=0;
  for Rate:=0 to 2 do
    for Bit:=1 to 14 do
      for Padding:=0 to 1 do
        for CRC:=0 to 1 do
          for Stereo:=0 to 1 do
          begin
            Bytes:=Frames(Rate, Bit, Padding <> 0, CRC <> 0, Stereo <> 0);
            Stream:=TBytesStream.Create(Bytes);
            try
              Stream.Position:=7;
              Check(TMediaMPEG1Audio.TryInspectLayer2(Stream, Info), 'Complete structural profile was rejected.');
              Check((Info.FFrames = 3) AND (Info.FSamples = 3456) AND (Info.FBytes = Length(Bytes)), 'Wrong structural sample/byte accounting.');
              Check((Info.FHasCRC = (CRC <> 0)) AND (Info.FChannels = 1 + Stereo), 'Wrong CRC/channel metadata.');
              Check((Info.FSampleRate = EXPECTED_RATES[Rate]) AND (Info.FBitRate = EXPECTED_BITS[Bit] * 1000), 'Wrong sample rate or bitrate.');
              Check(Stream.Position = 7, 'Successful scan changed the borrowed cursor.');
              Inc(Cases);
            finally
              Stream.Free;
            end;
          end;
  Bytes:=Frames(1, 4, False, False, False);
  for Size:=1 to 7 do
  begin
    Changed:=Copy(Bytes, 0, Length(Bytes) - Size);
    Stream:=TBytesStream.Create(Changed);
    try
      Stream.Position:=7;
      Check(NOT TMediaMPEG1Audio.TryInspectLayer2(Stream, Info), 'Truncated final frame accepted.');
      Check((Info.FSamples = 0) AND (Stream.Position = 7), 'Rejected scan leaked metadata or changed its cursor.');
    finally
      Stream.Free;
    end;
  end;
  Changed:=Copy(Bytes);
  Changed[Length(Bytes) DIV 3 + 2]:=$54;
  Stream:=TBytesStream.Create(Changed);
  try
    Check(NOT TMediaMPEG1Audio.TryInspectLayer2(Stream, Info), 'Changing bitrate accepted as a constant profile.');
  finally
    Stream.Free;
  end;
  Changed:=[Ord('I'), Ord('D'), Ord('3')] + Bytes;
  Stream:=TBytesStream.Create(Changed);
  try
    Check(NOT TMediaMPEG1Audio.TryInspectLayer2(Stream, Info), 'Tagged input accepted as a bare frame stream.');
  finally
    Stream.Free;
  end;
  Short:=TShortStream.Create(Bytes);
  try
    Short.Position:=7;
    Check(TMediaMPEG1Audio.TryInspectLayer2(Short, Info) AND (Short.Position = 7), 'Short header reads are not handled.');
    Cancellation:=TMediaCancellation.CreateSource;
    Short.FCancel:=Cancellation;
    Failed:=False;
    try
      TMediaMPEG1Audio.TryInspectLayer2(Short, Info, Cancellation.Token);
    except
      on EMediaCancelled do Failed:=True;
    end;
    Check(Failed AND (Short.Position = 7), 'Cancelled scan did not restore its borrowed cursor.');
  finally
    Short.Free;
  end;
  WriteLn('PASS MPEG-1 Layer-II structural inspection: ', Cases, ' profiles, truncation, changing profile, tags, short reads and cancellation');
end;

begin
  try
    Run;
  except
    on E: Exception do
    begin
      WriteLn('FAIL ', E.ClassName, ': ', E.Message);
      Halt(1);
    end;
  end;
end.
