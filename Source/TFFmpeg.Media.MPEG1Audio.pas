unit TFFmpeg.Media.MPEG1Audio;

{$IFDEF FPC}
{$mode delphi}
{$ENDIF}

interface

uses
{$IFDEF FPC}
  SysUtils,
  Classes,
{$ELSE}
  System.SysUtils,
  System.Classes,
{$ENDIF}
  TFFmpeg.Media.Control;

type
  TMediaMPEG1Layer2Info = record
    FSampleRate: Integer;
    FBitRate: Integer;
    FChannels: Integer;
    FHasCRC: Boolean;
    FFrames: Int64;
    FSamples: Int64;
    FBytes: Int64;
  end;

  TMediaMPEG1Audio = class sealed
  public
    // Structural inspection only; payload decoding remains the caller's job.
    // Borrows a stable seekable stream and restores its position on every exit.
    // Accepts complete constant-profile Layer-II frames with no container/tags.
    class function TryInspectLayer2(AStream: TStream; out AInfo: TMediaMPEG1Layer2Info;
      const AToken: IMediaCancellationToken = nil): Boolean; static;
  end;

implementation

class function TMediaMPEG1Audio.TryInspectLayer2(AStream: TStream; out AInfo: TMediaMPEG1Layer2Info;
  const AToken: IMediaCancellationToken): Boolean;
const
  BIT_RATES: Array[0..14] of Integer = (0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384);
  SAMPLE_RATES: Array[0..2] of Integer = (44100, 48000, 32000);
var
  Saved, Size, Offset: Int64;
  Header: Array[0..3] of Byte;
  Info: TMediaMPEG1Layer2Info;
  Filled, Count, RateIndex, BitIndex, FrameBytes, Channels: Integer;
  HasCRC: Boolean;
begin
  Result:=False;
  AInfo:=Default(TMediaMPEG1Layer2Info);
  if NOT Assigned(AStream) then
    raise EArgumentNilException.Create('MPEG-1 inspection requires a stream.');
  Saved:=AStream.Position;
  try
    if Assigned(AToken) then
      AToken.ThrowIfCancellationRequested('Inspect MPEG-1 Layer-II');
    Size:=AStream.Size;
    if Size < 4 then
      Exit;
    Offset:=0;
    Info:=Default(TMediaMPEG1Layer2Info);
    while Offset < Size do
    begin
      if Assigned(AToken) then
        AToken.ThrowIfCancellationRequested('Inspect MPEG-1 Layer-II');
      if Size - Offset < 4 then
        Exit;
      AStream.Position:=Offset;
      Filled:=0;
      while Filled < 4 do
      begin
        Count:=AStream.Read(Header[Filled], 4 - Filled);
        if (Count <= 0) OR (Count > 4 - Filled) then
          Exit;
        Inc(Filled, Count);
      end;
      if (Header[0] <> $FF) OR ((Header[1] AND $FE) <> $FC) OR ((Header[3] AND 3) = 2) then
        Exit;
      RateIndex:=(Header[2] SHR 2) AND 3;
      BitIndex:=Header[2] SHR 4;
      if (RateIndex > 2) OR (BitIndex < 1) OR (BitIndex > 14) then
        Exit;
      Channels:=2;
      if Header[3] SHR 6 = 3 then
        Channels:=1;
      HasCRC:=(Header[1] AND 1) = 0;
      if Info.FFrames = 0 then
      begin
        Info.FSampleRate:=SAMPLE_RATES[RateIndex];
        Info.FBitRate:=BIT_RATES[BitIndex] * 1000;
        Info.FChannels:=Channels;
        Info.FHasCRC:=HasCRC;
      end else
      if (Info.FSampleRate <> SAMPLE_RATES[RateIndex]) OR (Info.FBitRate <> BIT_RATES[BitIndex] * 1000) OR
        (Info.FChannels <> Channels) OR (Info.FHasCRC <> HasCRC) then
        Exit;
      FrameBytes:=144 * Info.FBitRate DIV Info.FSampleRate + ((Header[2] SHR 1) AND 1);
      if (FrameBytes < 4) OR (FrameBytes > Size - Offset) then
        Exit;
      Inc(Offset, FrameBytes);
      if Info.FFrames = High(Int64) DIV 1152 then
        Exit;
      Inc(Info.FFrames);
    end;
    if Assigned(AToken) then
      AToken.ThrowIfCancellationRequested('Inspect MPEG-1 Layer-II');
    Info.FSamples:=Info.FFrames * 1152;
    Info.FBytes:=Size;
    AInfo:=Info;
    Result:=True;
  finally
    AStream.Position:=Saved;
  end;
end;

end.
