program MediaTracksSmoke;

{$APPTYPE CONSOLE}

uses
{$IFDEF FPC}
  SysUtils,
  Classes,
{$ELSE}
  System.SysUtils,
  System.Classes,
{$ENDIF}
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Capabilities,
  TFFmpeg.Media.Events,
  TFFmpeg.Media.Filters,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Reader,
  TFFmpeg.Media.Writer,
  TFFmpeg.Media.Convert,
  TFFmpeg.Media.Tracks,
  TFFmpeg.Media.Subtitles,
  MediaTestSupport;

type
  TWarnings = class
  private
    FText: String;
  public
    procedure Take(const AMessage: TMediaMessage);
    property Text: String read FText;
  end;

procedure TWarnings.Take(const AMessage: TMediaMessage);
begin
  if AMessage.Level = mmlWarning then
    FText:=FText + AMessage.Text + #10;
end;

procedure Check(ACondition: Boolean; const AMessage: String);
begin
  if NOT ACondition then
    raise Exception.Create(AMessage);
end;

function Fixture(const AName: String): String;
begin
  Result:=ExpandFileName(ExtractFilePath(ParamStr(0)) + '..' + PathDelim + 'fixtures' + PathDelim + AName);
end;

function Milliseconds(AValue: Int64): TMediaTime;
begin
  Result:=TMediaTime.FromMicroseconds(AValue * 1000);
end;

// Encoders that every build has.
function Preset(AMatroska: Boolean = False): TMediaAVConvertSettings;
var
  Output: TMediaWriterSettings;
begin
  Result:=TMediaAVConvertSettings.H264AACMP4;
  Output:=Result.Output;
  Output.Video:=TMediaVideoEncoding.Create(mvcMPEG4, 0, 0, TMediaRate.Unknown);
  if AMatroska then
    Output.MuxerName:='matroska';
  Result.Output:=Output;
end;

function ReadText(const AFilename: String): String;
var
  Lines: TStringList;
begin
  Lines:=TStringList.Create;
  try
    Lines.LoadFromFile(AFilename, TEncoding.UTF8);
    Result:=StringReplace(Lines.Text, #13#10, #10, [rfReplaceAll]);
  finally
    Lines.Free;
  end;
end;

procedure WriteBytes(const AFilename: String; const ABytes: TBytes);
var
  Stream: TFileStream;
begin
  Stream:=TFileStream.Create(AFilename, fmCreate);
  try
    Stream.WriteBuffer(ABytes[0], Length(ABytes));
  finally
    Stream.Free;
  end;
end;

// The subtitles of a file as SRT.
function Subtitles(ADirectory: TMediaTestDirectory; const AFilename: String; AStream: Integer = -1): String;
var
  Settings: TMediaSubtitleSaveSettings;
begin
  Settings:=TMediaSubtitleSaveSettings.Default;
  Settings.StreamIndex:=AStream;
  Settings.Overwrite:=True;
  TMediaSubtitles.SaveFile(AFilename, ADirectory.FileName('check.srt'), Settings);
  Result:=ReadText(ADirectory.FileName('check.srt'));
end;

procedure CheckHas(const AText, APart, AMessage: String);
begin
  Check(Pos(APart, AText) > 0, AMessage + ' lacks "' + APart + '":' + #10 + AText);
end;

function Tracks(const AFilename: String): String;
var
  Streams: TMediaStreams;
  I: Integer;
begin
  Result:='';
  Streams:=TMediaProbe.ProbeFile(AFilename, TMediaInputSettings.Default).Streams;
  for I:=0 to Length(Streams) - 1 do
    Result:=Result + Streams[I].CodecName + ':' + Streams[I].Language + ' ';
  // MP4 always stores a language.
  Result:=Trim(StringReplace(Result, ':und', ':', [rfReplaceAll]));
end;

procedure CheckTracks(const AFilename, AExpected: String);
begin
  Check(Tracks(AFilename) = AExpected, ExtractFileName(AFilename) + ' has ' + Tracks(AFilename) + ' instead of ' + AExpected);
end;

// Pitch and place of the sound in one track.
procedure CheckSound(const AFilename: String; AStream, AFrequency: Integer; AStart, AFinish: Double);
var
  Settings: TMediaReaderSettings;
  Reader: IMediaReader;
  Sample: IMediaSample;
  Buffer: IMediaAudioBuffer;
  Bytes: TBytes;
  Value, Last: SmallInt;
  Position, FirstLoud, LastLoud, Offset: Int64;
  I, Crossings: Integer;
  Frequency: Double;
begin
  Settings:=TMediaReaderSettings.Default;
  Settings.VideoStreamIndex:=-2;
  Settings.AudioStreamIndex:=AStream;
  Settings.SampleRate:=48000;
  Settings.Channels:=1;
  Reader:=TMediaReader.OpenFile(AFilename, Settings);
  FirstLoud:=-1;
  LastLoud:=0;
  Position:=0;
  Crossings:=0;
  Last:=0;
  Offset:=-1;
  while Reader.ReadSample(Sample) = mrsSample do
  begin
    Buffer:=Sample AS IMediaAudioBuffer;
    if Offset < 0 then
      Offset:=Round((Buffer.Timestamp.Seconds + Reader.PresentationOrigin.Seconds) * 48000);
    Bytes:=Buffer.CopyBytes;
    for I:=0 to Buffer.SampleCount - 1 do
    begin
      Value:=SmallInt(Bytes[I * 2] OR (Word(Bytes[I * 2 + 1]) SHL 8));
      if Abs(Value) > 1000 then
      begin
        if FirstLoud < 0 then
          FirstLoud:=Position;
        LastLoud:=Position;
      end;
      if (Last < 0) AND (Value >= 0) then
        Inc(Crossings);
      Last:=Value;
      Inc(Position);
    end;
  end;
  Check(FirstLoud >= 0, ExtractFileName(AFilename) + ' track ' + IntToStr(AStream) + ' is silent');
  Frequency:=Crossings * 48000 / (LastLoud - FirstLoud);
  Check(Abs(Frequency - AFrequency) < AFrequency * 0.02, ExtractFileName(AFilename) + ' track ' + IntToStr(AStream) + ' has ' + FloatToStr(Frequency) + ' Hz');
  Check((Abs((FirstLoud + Offset) / 48000 - AStart) < 0.015) AND (Abs((LastLoud + Offset) / 48000 - AFinish) < 0.045),
    ExtractFileName(AFilename) + ' track ' + IntToStr(AStream) + ' sounds from ' + FloatToStr((FirstLoud + Offset) / 48000) + ' to ' + FloatToStr((LastLoud + Offset) / 48000));
end;

procedure TestSelections;
var
  Stream: TMediaStreamInfo;
  Failed: Integer;
  Settings: TMediaAVConvertSettings;
begin
  Stream:=Default(TMediaStreamInfo);
  Stream.Language:='ger';
  Check(TMediaTrackSelection.Languages(['en', 'de-AT']).Matches(Stream), 'Two-letter code with region');
  Check(TMediaTrackSelection.Languages(['deu']).Matches(Stream), 'Terminological code');
  Check(NOT TMediaTrackSelection.Languages(['en', 'fr']).Matches(Stream), 'Other languages');
  Check(NOT TMediaTrackSelection.None.Matches(Stream) AND TMediaTrackSelection.All.Matches(Stream), 'None and all');
  Stream.Language:='';
  Check(TMediaTrackSelection.Languages(['und']).Matches(Stream), 'Undetermined language');
  Failed:=0;
  try
    TMediaTrackSelection.Streams([1, 1]).Validate;
  except
    on E: EFFmpegMediaError do
      Inc(Failed);
  end;
  Settings:=Preset;
  Settings.AudioStreamIndex:=-2;
  Settings.AudioTracks:=TMediaTrackSelection.All;
  try
    Settings.Validate;
  except
    on E: EFFmpegMediaError do
      Inc(Failed);
  end;
  Check(Failed = 2, 'Contradicting selections are rejected');
end;

procedure TestDefaults(ADirectory: TMediaTestDirectory);
var
  Converted: TMediaConversionResult;
begin
  Converted:=TMediaConvert.MediaFile(Fixture('film.mkv'), ADirectory.FileName('default.mp4'), Preset);
  CheckTracks(ADirectory.FileName('default.mp4'), 'mpeg4: aac:eng');
  Check(Length(Converted.Tracks) = 2, 'Only the main tracks by default');
end;

procedure TestAllTracks(ADirectory: TMediaTestDirectory);
var
  Settings: TMediaAVConvertSettings;
  Converted: TMediaConversionResult;
  Streams: TMediaStreams;
  Events: TMediaEvents;
  Warnings: TWarnings;
  Name, Text: String;
  I, Skipped: Integer;
begin
  Settings:=Preset;
  Settings.AudioTracks:=TMediaTrackSelection.All;
  Settings.SubtitleTracks:=TMediaTrackSelection.All;
  Name:=ADirectory.FileName('all.mp4');
  Warnings:=TWarnings.Create;
  Events:=TMediaEvents.Create;
  try
    Events.OnMessage:=Warnings.Take;
    Converted:=TMediaConvert.MediaFile(Fixture('film.mkv'), Name, Settings, nil, nil, Events);
    CheckHas(Warnings.Text, 'hdmv_pgs_subtitle', 'Warning');
  finally
    Events.Free;
    Warnings.Free;
  end;
  Streams:=TMediaProbe.ProbeFile(Name, TMediaInputSettings.Default).Streams;
  Check(Length(Streams) = 6, 'MP4 tracks: ' + Tracks(Name));
  Check((Streams[2].CodecName = 'ac3') AND (Streams[2].Language = 'ger'), 'Copied commentary: ' + Tracks(Name));
  Check(Streams[1].DefaultTrack AND NOT Streams[2].DefaultTrack, 'The main sound stays default');
  Check((Streams[4].CodecName = 'mov_text') AND (Streams[4].Language = 'ger') AND (Streams[5].CodecName = 'mov_text'), 'Subtitles: ' + Tracks(Name));
  CheckSound(Name, 1, 440, 0, 6);
  CheckSound(Name, 2, 880, 0, 6);
  CheckSound(Name, 3, 1320, 1, 5);
  Text:=Subtitles(ADirectory, Name, 4);
  CheckHas(Text, '00:00:00,500 --> 00:00:01,500'#10'Guten Tag', 'MP4');
  CheckHas(Text, '00:00:02,000 --> 00:00:04,000'#10'Zw' + Char($F6) + 'lf <i>Boxk' + Char($E4) + 'mpfer</i>'#10'jagen', 'MP4');
  CheckHas(Text, '00:00:05,000 --> 00:00:05,600'#10'Ende', 'MP4');
  // MP4 cannot overlap texts, so both share the first second.
  Text:=Subtitles(ADirectory, Name, 5);
  CheckHas(Text, '00:00:01,000 --> 00:00:02,000'#10'<font size="40"><b>Hello, World'#10'Above</b>', 'Overlap');
  CheckHas(Text, '00:00:02,000 --> 00:00:03,000'#10'<font size="40"><b>Hello, World</b>', 'Overlap');
  Skipped:=0;
  for I:=0 to Length(Converted.Tracks) - 1 do
    if Converted.Tracks[I].Action = mtaSkipped then
    begin
      Inc(Skipped);
      Check((Converted.Tracks[I].SourceIndex = 6) AND (Converted.Tracks[I].Reason <> ''), 'Skipped track');
    end;
  Check((Skipped = 1) AND (Length(Converted.Tracks) = 7), 'Result lists every track');

  // Matroska keeps everything, also Blu-ray pictures and fonts.
  Settings:=Preset(True);
  Settings.AudioTracks:=TMediaTrackSelection.All;
  Settings.SubtitleTracks:=TMediaTrackSelection.All;
  Name:=ADirectory.FileName('all.mkv');
  Converted:=TMediaConvert.MediaFile(Fixture('film.mkv'), Name, Settings);
  CheckTracks(Name, 'mpeg4: aac:eng ac3:ger pcm_s16le:fre subrip:ger ass:eng hdmv_pgs_subtitle:eng ttf:');
  CheckSound(Name, 2, 880, 0, 6);
  CheckSound(Name, 3, 1320, 1, 5);
  Check(Subtitles(ADirectory, Name, 4) = Subtitles(ADirectory, Fixture('film.mkv'), 4), 'Copied SRT');
  Check(Subtitles(ADirectory, Name, 5) = Subtitles(ADirectory, Fixture('film.mkv'), 5), 'Copied ASS');
end;

procedure TestLanguages(ADirectory: TMediaTestDirectory);
var
  Settings: TMediaAVConvertSettings;
  Name: String;
  Failed: Boolean;
begin
  Settings:=Preset(True);
  Settings.AudioTracks:=TMediaTrackSelection.Languages(['de', 'fr']);
  Settings.CopyAudioTracks:=False;
  Settings.SubtitleTracks:=TMediaTrackSelection.Languages(['de']);
  Name:=ADirectory.FileName('languages.mkv');
  TMediaConvert.MediaFile(Fixture('film.mkv'), Name, Settings);
  CheckTracks(Name, 'mpeg4: aac:ger aac:fre subrip:ger');
  CheckSound(Name, 1, 880, 0, 6);
  CheckSound(Name, 2, 1320, 1, 5);
  // A list also sets the order, and its first sound track is the main one.
  Settings.AudioTracks:=TMediaTrackSelection.Streams([3, 1]);
  Settings.CopyAudioTracks:=True;
  Settings.SubtitleTracks:=TMediaTrackSelection.Streams([5, 4]);
  Name:=ADirectory.FileName('list.mkv');
  TMediaConvert.MediaFile(Fixture('film.mkv'), Name, Settings);
  CheckTracks(Name, 'mpeg4: aac:fre aac:eng ass:eng subrip:ger ttf:');
  CheckSound(Name, 2, 440, 0, 6);
  // What was asked for by number is never left out silently.
  Settings:=Preset;
  Settings.SubtitleTracks:=TMediaTrackSelection.Streams([6]);
  Failed:=False;
  try
    TMediaConvert.MediaFile(Fixture('film.mkv'), ADirectory.FileName('refused.mp4'), Settings);
  except
    on E: EFFmpegMediaError do
      Failed:=E.Category = mecUnsupported;
  end;
  Check(Failed AND NOT FileExists(ADirectory.FileName('refused.mp4')), 'Listed picture subtitles fail in MP4');
end;

procedure TestRange(ADirectory: TMediaTestDirectory);
var
  Settings: TMediaAVConvertSettings;
  Name, Text: String;
  Pass: Integer;
begin
  // From 1 s to 5 s at double speed, into both kinds of container.
  for Pass:=0 to 1 do
  begin
    Settings:=Preset(Pass = 1);
    Settings.Start:=Milliseconds(1000);
    Settings.Duration:=Milliseconds(4000);
    Settings.Speed:=2;
    Settings.AudioTracks:=TMediaTrackSelection.All;
    Settings.SubtitleTracks:=TMediaTrackSelection.Streams([4]);
    Name:=ADirectory.FileName('range' + IntToStr(Pass) + '.' + Copy('mp4mkv', Pass * 3 + 1, 3));
    TMediaConvert.MediaFile(Fixture('film.mkv'), Name, Settings);
    CheckSound(Name, 2, 880, 0, 2);
    CheckSound(Name, 3, 1320, 0, 2);
    Text:=Subtitles(ADirectory, Name);
    CheckHas(Text, '00:00:00,000 --> 00:00:00,250'#10'Guten Tag', 'Range');
    CheckHas(Text, '00:00:00,500 --> 00:00:01,500'#10'Zw', 'Range');
    Check(Pos('Ende', Text) = 0, 'Text after the range is left out');
  end;
  // The French sound begins 0.5 s into this range.
  Settings:=Preset;
  Settings.Start:=Milliseconds(500);
  Settings.AudioTracks:=TMediaTrackSelection.All;
  Name:=ADirectory.FileName('late.mp4');
  TMediaConvert.MediaFile(Fixture('film.mkv'), Name, Settings);
  CheckSound(Name, 2, 880, 0, 5.5);
  CheckSound(Name, 3, 1320, 0.5, 4.5);
  // A source whose clock starts at ten seconds.
  Settings:=Preset;
  Settings.AudioTracks:=TMediaTrackSelection.All;
  Settings.SubtitleTracks:=TMediaTrackSelection.All;
  Name:=ADirectory.FileName('clock.mp4');
  TMediaConvert.MediaFile(Fixture('film-late.mkv'), Name, Settings);
  CheckSound(Name, 2, 880, 0, 6);
  CheckHas(Subtitles(ADirectory, Name), '00:00:00,500 --> 00:00:01,500'#10'Guten Tag', 'Clock');
end;

procedure TestFiles(ADirectory: TMediaTestDirectory);
var
  Settings: TMediaAVConvertSettings;
  Save: TMediaSubtitleSaveSettings;
  Early, Legacy: TMediaSubtitleFile;
  Streams: TMediaStreams;
  Reader: IMediaReader;
  Name, Text: String;
  Bytes: TBytes;
begin
  Check(TMediaSubtitles.SaveFile(Fixture('film.mkv'), ADirectory.FileName('german.srt')) = 3, 'Saved entries');
  CheckHas(ReadText(ADirectory.FileName('german.srt')), 'Guten Tag', 'SRT');
  TMediaSubtitles.SaveFile(ADirectory.FileName('german.srt'), ADirectory.FileName('german.vtt'));
  Text:=ReadText(ADirectory.FileName('german.vtt'));
  CheckHas(Text, 'WEBVTT', 'VTT');
  CheckHas(Text, '00:02.000 --> 00:04.000', 'VTT');
  Save:=TMediaSubtitleSaveSettings.Default;
  Save.StreamIndex:=5;
  Save.Start:=Milliseconds(1500);
  Save.Offset:=Milliseconds(-500);
  TMediaSubtitles.SaveFile(Fixture('film.mkv'), ADirectory.FileName('english.ass'), Save);
  Text:=ReadText(ADirectory.FileName('english.ass'));
  CheckHas(Text, 'Style: Default,Arial,40', 'ASS');
  CheckHas(Text, '0:00:00.00,0:00:01.00', 'ASS');
  Check(Pos('Above', Text) = 0, 'Text before the range is left out');
  Save:=TMediaSubtitleSaveSettings.Default;
  Save.StreamIndex:=6;
  Check(TMediaSubtitles.SaveFile(Fixture('film.mkv'), ADirectory.FileName('pictures.sup'), Save) = 2, 'Blu-ray pictures');

  // Windows-1252, as most old files are.
  Bytes:=TEncoding.ASCII.GetBytes('1'#13#10'00:00:01,000 --> 00:00:02,000'#13#10'Gr');
  SetLength(Bytes, Length(Bytes) + 1);
  Bytes[High(Bytes)]:=$FC;
  Bytes:=Concat(Bytes, TEncoding.ASCII.GetBytes('n'#13#10#13#10));
  WriteBytes(ADirectory.FileName('legacy.srt'), Bytes);
  Early:=TMediaSubtitleFile.Create(ADirectory.FileName('german.srt'), 'deu', 'Untertitel');
  Early.Offset:=Milliseconds(-1000);
  Early.DefaultTrack:=True;
  Legacy:=TMediaSubtitleFile.Create(ADirectory.FileName('legacy.srt'), 'deu');
  Legacy.Forced:=True;
  Settings:=Preset(True);
  Settings.SubtitleFiles:=[Early, Legacy];
  Name:=ADirectory.FileName('files.mkv');
  // Works with an open reader too.
  Reader:=TMediaReader.OpenFile(Fixture('film.mkv'), TMediaReaderSettings.Default);
  TMediaConvert.FromReader(Reader, Name, Settings);
  Reader.Close;
  Streams:=TMediaProbe.ProbeFile(Name, TMediaInputSettings.Default).Streams;
  Check((Length(Streams) = 4) AND Streams[2].DefaultTrack AND NOT Streams[3].DefaultTrack AND (Streams[3].Language = 'deu'), 'Added files: ' + Tracks(Name));
  CheckHas(Subtitles(ADirectory, Name, 2), '00:00:00,000 --> 00:00:00,500'#10'Guten Tag', 'Offset');
  CheckHas(Subtitles(ADirectory, Name, 3), 'Gr' + Char($FC) + 'n', 'Code page');
end;

// Bright pixels in the lower half at a time.
function Bright(const AFilename: String; ATime: Integer): Integer;
var
  Reader: IMediaReader;
  Settings: TMediaReaderSettings;
  Sample: IMediaSample;
  Frame: IMediaVideoFrame;
  Bytes: TBytes;
  X, Y: Integer;
begin
  Settings:=TMediaReaderSettings.Default;
  Settings.AudioStreamIndex:=-2;
  Reader:=TMediaReader.OpenFile(AFilename, Settings);
  Result:=0;
  while Reader.ReadSample(Sample) = mrsSample do
    if Sample.Timestamp.Microseconds >= Int64(ATime) * 1000 then
    begin
      Frame:=Sample AS IMediaVideoFrame;
      Bytes:=Frame.CopyBytes;
      for Y:=Frame.Height DIV 2 to Frame.Height - 1 do
        for X:=0 to Frame.Width - 1 do
          if Bytes[Y * Frame.Stride + X * 4 + 1] > 180 then
            Inc(Result);
      Exit;
    end;
end;

procedure TestBurnIn(ADirectory: TMediaTestDirectory);
var
  Settings: TMediaAVConvertSettings;
  Burn: TMediaBurnIn;
  Converted: TMediaConversionResult;
  Name: String;
  Failed: Boolean;
begin
  Settings:=Preset;
  Settings.Start:=Milliseconds(1000);
  Settings.Duration:=Milliseconds(4000);
  Settings.Speed:=2;
  Settings.BurnIn:=TMediaBurnIn.Track;
  Name:=ADirectory.FileName('burned.mp4');
  if NOT TMediaCapabilities.HasFilter('subtitles') then
  begin
    Failed:=False;
    try
      TMediaConvert.MediaFile(Fixture('film.mkv'), Name, Settings);
    except
      on E: EFFmpegMediaError do
        Failed:=E.Category = mecUnsupported;
    end;
    Check(Failed, 'Burning in without the filter is refused');
    WriteLn('This build cannot draw subtitles');
    Exit;
  end;
  Converted:=TMediaConvert.MediaFile(Fixture('film.mkv'), Name, Settings);
  Check((Length(Converted.Tracks) = 3) AND (Converted.Tracks[0].Action = mtaBurnedIn), 'Burned track is reported');
  CheckTracks(Name, 'mpeg4: aac:eng');
  Check(Bright(Name, 100) > 50, 'Text at the start');
  Check(Bright(Name, 360) = 0, 'No text in the pause');
  Check(Bright(Name, 1000) > 100, 'Text in the middle');
  Check(Bright(Name, 1700) = 0, 'No text at the end');
  // From a file with its own style, and with a filter before it.
  TMediaSubtitles.SaveFile(Fixture('film.mkv'), ADirectory.FileName('burn it, [now]''s.srt'));
  Settings:=Preset;
  Burn:=TMediaBurnIn.FromFile(ADirectory.FileName('burn it, [now]''s.srt'));
  Burn.Style:='FontSize=60,Outline=0';
  Settings.BurnIn:=Burn;
  Settings.VideoFilters:=[TMediaVideoFilter.FlipVertical];
  TMediaConvert.MediaFile(Fixture('film.mkv'), ADirectory.FileName('styled.mp4'), Settings);
  Check(Bright(ADirectory.FileName('styled.mp4'), 1000) > Bright(Name, 100) * 2, 'The style applies');
  // Pictures cannot be drawn.
  Settings.BurnIn:=TMediaBurnIn.Track(6);
  Failed:=False;
  try
    TMediaConvert.MediaFile(Fixture('film.mkv'), ADirectory.FileName('pictures.mp4'), Settings);
  except
    on E: EFFmpegMediaError do
      Failed:=E.Category = mecUnsupported;
  end;
  Check(Failed, 'Burning in pictures is refused');
end;

var
  Directory: TMediaTestDirectory;
begin
  try
    Directory:=TMediaTestDirectory.Create;
    try
      TestSelections;
      TestDefaults(Directory);
      TestAllTracks(Directory);
      TestLanguages(Directory);
      TestRange(Directory);
      TestFiles(Directory);
      TestBurnIn(Directory);
    finally
      Directory.Free;
    end;
    WriteLn('PASS: extra sound and subtitle tracks');
  except
    on E: Exception do
    begin
      WriteLn(E.ClassName, ': ', E.Message);
      Halt(1);
    end;
  end;
end.
