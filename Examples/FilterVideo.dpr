program FilterVideo;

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
  TFFmpeg.Media.Reader,
  TFFmpeg.Media.Filters,
  TFFmpeg.Media.Convert;

procedure Run;
var
  Settings: TMediaAVConvertSettings;
  Video: TMediaVideoFilters;
  Text: TMediaTextSettings;
  Converted: TMediaConversionResult;
  Format: TFormatSettings;
  Fade: TMediaTime;
  I: Integer;

  procedure Add(const AFilter: TMediaVideoFilter);
  begin
    SetLength(Video, Length(Video) + 1);
    Video[High(Video)]:=AFilter;
  end;

begin
  if ParamCount < 2 then
    raise Exception.Create('Usage: FilterVideo input output.mp4 [--deinterlace] [--speed factor] [--text words] [--logo picture] [--loudness LUFS] '
      + '[--fade seconds] [--video ffmpeg-filter]; filters apply in the given order, no overwrite');
{$IFDEF FPC}
  Format:=DefaultFormatSettings;
{$ELSE}
  Format:=TFormatSettings.Create;
{$ENDIF}
  Format.DecimalSeparator:='.';
  Settings:=TMediaAVConvertSettings.H264AACMP4;
  I:=3;
  while I <= ParamCount do
  begin
    if ParamStr(I) = '--deinterlace' then
      Settings.Deinterlace:=mdiFields
    else
    if I = ParamCount then
      raise Exception.Create('Unknown option or missing value: ' + ParamStr(I))
    else
    begin
      if ParamStr(I) = '--speed' then
        Settings.Speed:=StrToFloat(ParamStr(I + 1), Format)
      else
      if ParamStr(I) = '--text' then
      begin
        Text:=TMediaTextSettings.Create(32, manBottom);
        Text.BoxOpacity:=0.6;
        Add(TMediaVideoFilter.Text(ParamStr(I + 1), Text));
      end else
      if ParamStr(I) = '--logo' then
        Add(TMediaVideoFilter.Overlay(ParamStr(I + 1), TMediaOverlaySettings.Create(manTopRight)))
      else
      if ParamStr(I) = '--loudness' then
        Settings.AudioFilters:=[TMediaAudioFilter.Loudness(StrToFloat(ParamStr(I + 1), Format))]
      else
      if ParamStr(I) = '--fade' then
      begin
        Fade:=TMediaTime.FromSeconds(StrToFloat(ParamStr(I + 1), Format));
        Add(TMediaVideoFilter.FadeIn(Fade));
        Add(TMediaVideoFilter.FadeOut(Fade));
      end else
      if ParamStr(I) = '--video' then
        Add(TMediaVideoFilter.Custom(ParamStr(I + 1)))
      else
        raise Exception.Create('Unknown option: ' + ParamStr(I));
      Inc(I);
    end;
    Inc(I);
  end;
  Settings.VideoFilters:=Video;
  Converted:=TMediaConvert.MediaFile(ParamStr(1), ParamStr(2), Settings);
  WriteLn('Published ', Converted.VideoFrames, ' pictures, ', Converted.Duration.Seconds:0:3, ' seconds');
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
