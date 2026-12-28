program ConvertTracks;

{$APPTYPE CONSOLE}

uses
{$IFDEF FPC}
  {$IFDEF UNIX}
  cthreads,
  {$ENDIF}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Writer,
  TFFmpeg.Media.Tracks,
  TFFmpeg.Media.Convert;

procedure Run;
const
  ACTIONS: Array[TMediaTrackAction] of String = ('converted', 'copied', 'burned in', 'left out');
var
  Settings: TMediaAVConvertSettings;
  Output: TMediaWriterSettings;
  Converted: TMediaConversionResult;
  Track: TMediaConvertedTrack;
  I: Integer;
begin
  if (ParamCount < 2) OR (ParamCount > 4) then
    raise Exception.Create('Usage: ConvertTracks input output.(mp4|mkv) [subtitles.srt|-] [subtitles to burn in]; keeps all sound and subtitle tracks, no overwrite');
  Settings:=TMediaAVConvertSettings.H264AACMP4;
  if SameText(ExtractFileExt(ParamStr(2)), '.mkv') then
  begin
    Output:=Settings.Output;
    Output.MuxerName:='matroska';
    Settings.Output:=Output;
  end;
  Settings.AudioTracks:=TMediaTrackSelection.All;
  Settings.SubtitleTracks:=TMediaTrackSelection.All;
  if (ParamCount >= 3) AND (ParamStr(3) <> '-') then
    Settings.SubtitleFiles:=[TMediaSubtitleFile.Create(ParamStr(3))];
  if ParamCount = 4 then
    Settings.BurnIn:=TMediaBurnIn.FromFile(ParamStr(4));
  Converted:=TMediaConvert.MediaFile(ParamStr(1), ParamStr(2), Settings);
  for I:=0 to Length(Converted.Tracks) - 1 do
  begin
    Track:=Converted.Tracks[I];
    Write(ACTIONS[Track.Action], ' ', Track.CodecName);
    if Track.Language <> '' then
      Write(' (', Track.Language, ')');
    if Track.Reason <> '' then
      Write(': ', Track.Reason);
    WriteLn;
  end;
  WriteLn('Duration ', Converted.Duration.Seconds:0:3, ' seconds');
end;

begin
  try
    Run;
  except
    on E: Exception do
    begin
      WriteLn(E.ClassName, ': ', E.Message);
      Halt(1);
    end;
  end;
end.
