program MediaVideoCursorSmoke;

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
  MediaTestSupport,
  MediaVideoFixtures,
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Reader,
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Streams,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.VideoCursor;

procedure Check(ACondition: Boolean; const AMessage: String);
begin
  if NOT ACondition then raise Exception.Create(AMessage);
  WriteLn('PASS ', AMessage);
end;

procedure Run(const AFilename: String);
var
  Bytes, Pixels: TBytes;
  Settings: TMediaReaderSettings;
  Cursor: TMediaVideoCursor;
  Frame: IMediaVideoFrame;
  Cancellation: IMediaCancellationSource;
  Failed: Boolean;
  Input: IMediaInputStream;
begin
  Bytes:=ReadVideoBytes(AFilename);
  Settings:=TMediaReaderSettings.Default;
  Settings.AudioStreamIndex:=-2;
  Settings.PixelFormat:=mpfRGB24;
  Cursor:=TMediaVideoCursor.Create(Bytes, Settings);
  try
    FillChar(Bytes[0], Length(Bytes), 0);
    Frame:=Cursor.FrameAt(12);
    Pixels:=Frame.CopyBytes;
    Check((Pixels[2] > 200) AND (Pixels[0] < 40), 'forward ordinal reads blue from independently owned source bytes');
    Frame:=Cursor.FrameAt(5);
    Pixels:=Frame.CopyBytes;
    Check((Pixels[0] > 200) AND (Pixels[2] < 40), 'backward ordinal restarts exactly and reads red');
    Check(Cursor.FrameAt(5) = Frame, 'repeating a frame retains the immutable decoded sample');
    Failed:=False;
    try
      Cursor.FrameAt(16);
    except
      on EFFmpegMediaError do Failed:=True;
    end;
    Check(Failed, 'ordinal beyond decoded EOF is refused');
    Cancellation:=TMediaCancellation.CreateSource;
    Cancellation.Cancel;
    Failed:=False;
    try
      Cursor.FrameAt(0, Cancellation.Token);
    except
      on EMediaCancelled do Failed:=True;
    end;
    Check(Failed, 'pre-cancelled positioning returns no frame');
    Frame:=Cursor.FrameAt(0);
    Pixels:=Frame.CopyBytes;
    Check((Cursor.Index = 0) AND (Pixels[0] > 200), 'cursor reopens after EOF failure and a cancelled request');
  finally
    Cursor.Free;
  end;
  Input:=TMediaInputStreams.Take(TBytesStream.Create(ReadVideoBytes(AFilename)));
  Cursor:=TMediaVideoCursor.CreateStream(Input, Settings);
  Input:=nil;
  try
    Pixels:=Cursor.FrameAt(12).CopyBytes;
    Check((Pixels[2] > 200) AND (Pixels[0] < 40), 'stream cursor retains input and reads the forward blue frame');
    Pixels:=Cursor.FrameAt(5).CopyBytes;
    Check((Pixels[0] > 200) AND (Pixels[2] < 40), 'stream cursor rewinds to the exact backward red frame');
  finally
    Cursor.Free;
  end;
end;

var
  Directory: TMediaTestDirectory;
begin
  try
    if ParamCount > 1 then raise Exception.Create('Supply an optional source.mp4 from MediaVideoSegmentSmoke.');
    if ParamCount = 1 then
      Run(ParamStr(1))
    else
    begin
      Directory:=TMediaTestDirectory.Create;
      try
        WriteTwoColorVideo(Directory.FileName('source.mp4'));
        Run(Directory.FileName('source.mp4'));
      finally
        Directory.Free;
      end;
    end;
  except
    on E: Exception do
    begin
      WriteLn(E.ClassName, ': ', E.Message);
      ExitCode:=1;
    end;
  end;
end.
