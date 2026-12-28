program ConvertVideo;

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
  TFFmpeg.Media.Convert;

procedure Run;
var
  Settings: TMediaAVConvertSettings;
  Input: TMediaInputSettings;
  Output: TMediaWriterSettings;
  Converted: TMediaConversionResult;
  Video: TMediaVideoEncoding;
  Codec: TMediaVideoCodec;
  Format: TFormatSettings;
  I: Integer;
  UseURL: Boolean;
begin
  if ParamCount < 2 then
    raise Exception.Create('Usage: ConvertVideo input output [--codec h264|hevc|av1|vp9] [--start seconds] [--duration seconds] [--width pixels] [--hardware] [--cfr] [--native] [--url]; '
      + 'writes H264/Opus Matroska, HEVC/AAC MP4, AV1/Opus WebM or VP9/Opus WebM; source size and rate, no overwrite');
  Settings:=TMediaAVConvertSettings.H264OpusMatroska;
  Codec:=mvcH264;
  // The codec selects a whole preset, so it must be known before other options.
  for I:=3 to ParamCount - 1 do
    if ParamStr(I) = '--codec' then
    begin
      if ParamStr(I + 1) = 'hevc' then
      begin
        Settings:=TMediaAVConvertSettings.HEVCAACMP4;
        Codec:=mvcHEVC;
      end else
      if ParamStr(I + 1) = 'av1' then
      begin
        Settings:=TMediaAVConvertSettings.AV1OpusWebM;
        Codec:=mvcAV1;
      end else
      if ParamStr(I + 1) = 'vp9' then
      begin
        Settings:=TMediaAVConvertSettings.VP9OpusWebM;
        Codec:=mvcVP9;
      end else
      if ParamStr(I + 1) <> 'h264' then
        raise Exception.Create('Unknown codec: ' + ParamStr(I + 1));
    end;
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
    if (ParamStr(I) = '--codec') AND (I < ParamCount) then
      Inc(I)
    else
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
    if ParamStr(I) = '--hardware' then
    begin
      // Uses the GPU if it can encode the codec, otherwise software.
      Video:=TMediaVideoEncoding.Create(Codec, Output.Video.Width, 0, TMediaRate.Unknown, mebHardware);
      Output.Video:=Video;
    end else
    if ParamStr(I) = '--cfr' then
      Settings.VideoTiming:=mvpConstantRate
    else
    if ParamStr(I) = '--native' then
    begin
      // Keep 10 bits, HDR and the chroma resolution where the encoder can.
      Video:=Output.Video;
      Video.PixelFormat:=mpfNative;
      Output.Video:=Video;
    end else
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
