program ConvertVideo;

{$APPTYPE CONSOLE}

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Writer,
  TFFmpeg.Media.Convert;

procedure Run;
var
  Settings: TMediaAVConvertSettings;
  Input: TMediaInputSettings;
  Output: TMediaWriterSettings;
  Converted: TMediaConversionResult;
  Video: TMediaVideoEncoding;
  Format: TFormatSettings;
  I: Integer;
  UseURL: Boolean;
begin
  if ParamCount < 2 then
    raise Exception.Create('Usage: ConvertVideo input output.mkv [--start seconds] [--duration seconds] [--width pixels] [--cfr] [--url]; '
      + 'H264/Opus, source size and rate, no overwrite');
  Settings:=TMediaAVConvertSettings.H264OpusMatroska;
  Output:=Settings.Output;
  UseURL:=False;
{$IFDEF FPC}
  Format:=DefaultFormatSettings;
{$ELSE}
  Format:=TFormatSettings.Create;
{$ENDIF}
  Format.DecimalSeparator:='.';
  I:=3;
  while I <= ParamCount do
  begin
    if (ParamStr(I) = '--start') AND (I < ParamCount) then
    begin
      Inc(I);
      Settings.Start:=TMediaTime.FromSeconds(StrToFloat(ParamStr(I), Format));
    end else
    if (ParamStr(I) = '--duration') AND (I < ParamCount) then
    begin
      Inc(I);
      Settings.Duration:=TMediaTime.FromSeconds(StrToFloat(ParamStr(I), Format));
    end else
    if (ParamStr(I) = '--width') AND (I < ParamCount) then
    begin
      Inc(I);
      Video:=Output.Video;
      Video.Width:=StrToInt(ParamStr(I));
      Output.Video:=Video;
    end else
    if ParamStr(I) = '--cfr' then
      Settings.VideoTiming:=mvpConstantRate
    else
    if ParamStr(I) = '--url' then
      UseURL:=True
    else
      raise Exception.Create('Unknown option: ' + ParamStr(I));
    Inc(I);
  end;
  Input:=Settings.Input;
  Input.TimeoutMilliseconds:=5000;
  Settings.Input:=Input;
  Output.TimeoutMilliseconds:=5000;
  Settings.Output:=Output;
  if UseURL then
    Converted:=TMediaConvert.MediaURL(ParamStr(1), ParamStr(2), Settings)
  else
    Converted:=TMediaConvert.MediaFile(ParamStr(1), ParamStr(2), Settings);
  WriteLn('Published ', Converted.VideoFrames, ' video frames and ', Converted.AudioSamples, ' audio samples/channel');
  WriteLn('Encoders: ', Converted.VideoEncoderName, ' / ', Converted.AudioEncoderName);
  WriteLn('Duplicated ', Converted.DuplicatedFrames, '; dropped ', Converted.DroppedFrames,
    '; duration ', Converted.Duration.Seconds:0:3, ' seconds');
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
