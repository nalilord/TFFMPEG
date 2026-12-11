unit MediaVideoFixtures;

interface

uses
{$IFDEF FPC}
  SysUtils;
{$ELSE}
  System.SysUtils;
{$ENDIF}

function ReadVideoBytes(const AFilename: String): TBytes;
procedure WriteTwoColorVideo(const AFilename: String);

implementation

uses
{$IFDEF FPC}
  Classes,
{$ELSE}
  System.Classes,
{$ENDIF}
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Writer;

function ReadVideoBytes(const AFilename: String): TBytes;
var
  Stream: TFileStream;
begin
  Result:=nil;
  Stream:=TFileStream.Create(AFilename, fmOpenRead OR fmShareDenyWrite);
  try
    SetLength(Result, Stream.Size);
    if Length(Result) > 0 then
      Stream.ReadBuffer(Result[0], Length(Result));
  finally
    Stream.Free;
  end;
end;

// Sixteen frames at 10 fps, red for the first eight and blue for the rest.
procedure WriteTwoColorVideo(const AFilename: String);
var
  Writer: IMediaWriter;
  WriterSettings: TMediaWriterSettings;
  Bytes: TBytes;
  I, J: Integer;
begin
  WriterSettings:=TMediaWriterSettings.H264MP4(32, 32, TMediaRate.Create(10, 1));
  Writer:=TMediaWriter.OpenFile(AFilename, WriterSettings);
  try
    SetLength(Bytes, 32 * 32 * 3);
    for I:=0 to 15 do
    begin
      for J:=0 to 32 * 32 - 1 do
      begin
        Bytes[J * 3]:=0;
        Bytes[J * 3 + 1]:=0;
        Bytes[J * 3 + 2]:=0;
        if I < 8 then Bytes[J * 3]:=255 else Bytes[J * 3 + 2]:=255;
      end;
      Writer.SubmitVideo(TMediaFrames.CopyVideo(Bytes, 32, 32, 96, mpfRGB24,
        TMediaTime.FromMicroseconds(I * 100000)));
    end;
    Writer.Finish;
  except
    Writer.Abort;
    raise;
  end;
end;

end.
