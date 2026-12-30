program MediaSubtitleSmoke;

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
  TFFmpeg.Media.Decoder,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Packets,
  TFFmpeg.Media.Reader,
  TFFmpeg.Media.Subtitles,
  MediaTestSupport;

type
  TCues = Array of IMediaSubtitleCue;

const
  // A white box of 8x2 pixels at 16, 32 for up to 5 seconds, in 2-bit pixels.
  DVB_BOX: Array[0..66] of Byte = (
    $0F, $10, $00, $01, $00, $08, $05, $08, $00, $FF, $00, $10, $00, $20,
    $0F, $11, $00, $01, $00, $10, $00, $07, $00, $08, $00, $02, $24, $00, $00, $03, $00, $00, $00, $00, $F0, $00,
    $0F, $12, $00, $01, $00, $08, $00, $0F, $01, $9F, $EB, $80, $80, $00,
    $0F, $13, $00, $01, $00, $0B, $00, $00, $01, $00, $04, $00, $00, $10, $35, $00, $F0);
  DVB_END: Array[0..5] of Byte = ($0F, $80, $00, $01, $00, $00);
  DVB_CLEAR: Array[0..13] of Byte = ($0F, $10, $00, $01, $00, $02, $05, $18, $0F, $80, $00, $01, $00, $00);
  // 32x8 at 144, 200 for a second; shown by the command for forced pictures.
  DVD_BOX: Array[0..49] of Byte = (
    $00, $32, $00, $14, $08, $10, $08, $10, $08, $10, $08, $10, $08, $10, $08, $10, $08, $10, $08, $10, $00, $00, $00, $2C, $03,
    $00, $70, $04, $00, $F0, $05, $09, $00, $AF, $0C, $80, $CF, $06, $00, $04, $00, $0C, $00, $FF, $00, $58, $00, $2C, $02, $FF);
  DVD_HEADER = 'size: 320x240'#10'palette: 000000, 0000ff, 00ff00, ff0000, ffff00, ff00ff, 00ffff, ffffff, 808000, 8080ff, 800080, 80ff80, ' +
    '008080, ff8080, 555555, aaaaaa'#10;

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

function Rate(ANumerator, ADenominator: Integer): TMediaRate;
begin
  Result:=TMediaRate.Create(ANumerator, ADenominator);
end;

function Bytes(const AValues: Array of Byte): TBytes;
begin
  Result:=nil;
  SetLength(Result, Length(AValues));
  Move(AValues[0], Result[0], Length(AValues));
end;

function Packet(const AFormat: IMediaTrackFormat; const ABytes: TBytes; ATicks: Int64; ADuration: Int64 = 0): IMediaPacket;
begin
  Result:=TMediaPackets.Create(AFormat, ABytes, TMediaOptionalInt64.Create(ATicks), TMediaOptionalInt64.Unknown, ADuration, True);
end;

procedure SaveBytes(const AFilename: String; const AData: TBytes);
var
  Stream: TFileStream;
begin
  Stream:=TFileStream.Create(AFilename, fmCreate);
  try
    Stream.WriteBuffer(AData[0], Length(AData));
  finally
    Stream.Free;
  end;
end;

procedure SaveText(const AFilename, AText: String; AEncoding: TEncoding);
begin
  SaveBytes(AFilename, AEncoding.GetBytes(AText));
end;

procedure Take(const ADecoder: IMediaSubtitleDecoder; AExpected: TMediaStepStatus; var ACues: TCues);
var
  Cue: IMediaSubtitleCue;
  Status: TMediaStepStatus;
begin
  repeat
    Status:=ADecoder.Receive(Cue);
    Check(Assigned(Cue) = (Status = mssOutput), 'Cue and status disagree');
    if Status <> mssOutput then
      Break;
    SetLength(ACues, Length(ACues) + 1);
    ACues[High(ACues)]:=Cue;
  until False;
  Check(Status = AExpected, 'Unexpected step status');
end;

procedure Feed(const ADecoder: IMediaSubtitleDecoder; const APacket: IMediaPacket; var ACues: TCues);
begin
  while NOT ADecoder.Submit(APacket) do
    Take(ADecoder, mssNeedsInput, ACues);
end;

function DecodeAll(const APackets: IMediaPacketReader; const ADecoder: IMediaSubtitleDecoder): TCues;
var
  Item: IMediaPacket;
begin
  Result:=nil;
  while APackets.ReadPacket(Item) = mrsSample do
    Feed(ADecoder, Item, Result);
  ADecoder.Finish;
  Take(ADecoder, mssEnd, Result);
end;

function DecodeFile(const AFilename: String; ACodePage: Integer = 0): TCues;
var
  Packets: IMediaPacketReader;
begin
  Packets:=TMediaSubtitles.OpenFile(AFilename, ACodePage);
  Result:=DecodeAll(Packets, TMediaSubtitles.CreateDecoder(Packets.Formats[0]));
end;

procedure CheckTimes(const ACue: IMediaSubtitleCue; AStart, AEnd: Int64; const AName: String);
begin
  Check(ACue.StartTime.Microseconds = AStart * 1000, Format('%s begins at %d us', [AName, ACue.StartTime.Microseconds]));
  Check(ACue.EndTime.Valid = (AEnd >= 0), AName + ': known end');
  if AEnd >= 0 then
    Check(ACue.EndTime.Microseconds = AEnd * 1000, Format('%s ends at %d us', [AName, ACue.EndTime.Microseconds]));
end;

// A white box on a transparent ground; returns the count of opaque pixels.
function CheckBox(const ARegion: TMediaSubtitleRegion; AX, AY, AWidth, AHeight: Integer; const AName: String): Integer;
var
  Pixels: TBytes;
  I: Integer;
begin
  Check((ARegion.X = AX) AND (ARegion.Y = AY) AND (ARegion.Picture.Width = AWidth) AND (ARegion.Picture.Height = AHeight),
    Format('%s region is %dx%d at %d, %d', [AName, ARegion.Picture.Width, ARegion.Picture.Height, ARegion.X, ARegion.Y]));
  Check(ARegion.Picture.PixelFormat = mpfBGRA32, AName + ' pixel format');
  Pixels:=ARegion.Picture.CopyBytes;
  Result:=0;
  for I:=0 to AWidth * AHeight - 1 do
    if Pixels[I * 4 + 3] = 255 then
    begin
      Check((Pixels[I * 4] > 250) AND (Pixels[I * 4 + 1] > 250) AND (Pixels[I * 4 + 2] > 250), AName + ' is not white');
      Inc(Result);
    end;
end;

procedure TestFilm;
var
  Packets: IMediaPacketReader;
  Decoder: IMediaSubtitleDecoder;
  Cues: TCues;
begin
  Packets:=TMediaPacketReader.OpenFile(Fixture('film.mkv'));
  Packets.SelectStreams([4]);
  Decoder:=TMediaSubtitles.CreateDecoder(Packets.Formats[4]);
  Cues:=DecodeAll(Packets, Decoder);
  Check(Length(Cues) = 3, 'SRT cues');
  CheckTimes(Cues[1], 2000, 4000, 'SRT');
  Check(Cues[1].Text = 'Zw' + O_UMLAUT + 'lf Boxk' + A_UMLAUT + 'mpfer'#10'jagen', 'SRT text: ' + Cues[1].Text);
  Check((Cues[1].EventCount = 1) AND (Pos('1,0,Default,,0,0,0,,Zw', Cues[1].Events[0]) = 1) AND (Pos('{\i1}', Cues[1].Events[0]) > 0), 'SRT event');
  Check(Pos('[V4+ Styles]', Decoder.ScriptHeader) > 0, 'SRT header');
  Check((Cues[1].StreamIndex = 4) AND (Cues[1].RegionCount = 0) AND NOT Cues[1].ClearsPrevious AND NOT Cues[1].Forced, 'SRT marks');

  Packets:=TMediaPacketReader.OpenFile(Fixture('film.mkv'));
  Packets.SelectStreams([5]);
  Decoder:=TMediaSubtitles.CreateDecoder(Packets.Formats[5]);
  Check(Pos('PlayResX: 320', Decoder.ScriptHeader) > 0, 'ASS header');
  Cues:=DecodeAll(Packets, Decoder);
  Check(Length(Cues) = 2, 'ASS cues');
  // Commas belong to the text, and both are on screen together.
  Check((Cues[0].Text = 'Hello, World') AND (Cues[1].Text = 'Above'), 'ASS text');
  Check(Pos(',1,Default,,0,0,0,,{\an8}Above', Cues[1].Events[0]) = 2, 'ASS event: ' + Cues[1].Events[0]);
  CheckTimes(Cues[1], 1000, 2000, 'ASS');

  Packets:=TMediaPacketReader.OpenFile(Fixture('film.mkv'));
  Packets.SelectStreams([6]);
  Decoder:=TMediaSubtitles.CreateDecoder(Packets.Formats[6]);
  Cues:=DecodeAll(Packets, Decoder);
  Check((Length(Cues) = 2) AND (Cues[0].RegionCount = 1) AND (Cues[1].RegionCount = 0), 'Blu-ray cues');
  Check(Cues[0].ClearsPrevious AND Cues[1].ClearsPrevious AND (Decoder.ScriptHeader = ''), 'Blu-ray marks');
  Check((Cues[0].CanvasWidth = 320) AND (Cues[0].CanvasHeight = 240), 'Blu-ray canvas');
  Check(CheckBox(Cues[0].Regions[0], 144, 200, 32, 8, 'Blu-ray') = 256, 'Blu-ray pixels');
  CheckTimes(Cues[1], Cues[0].StartTime.Microseconds DIV 1000 + 1000, -1, 'Blu-ray');
end;

procedure TestFiles(ADirectory: TMediaTestDirectory);
var
  Track: IMediaTrackFormat;
  Decoder: IMediaSubtitleDecoder;
  Cues: TCues;
  Name: String;
  Data: TBytes;
  Encoding: TEncoding;
begin
  Name:=ADirectory.FileName('legacy.srt');
  Encoding:=TEncoding.GetEncoding(1252);
  try
    SaveText(Name, '1'#13#10'00:00:01,000 --> 00:00:02,500'#13#10'Gr' + U_UMLAUT + 'n'#13#10#13#10, Encoding);
  finally
    Encoding.Free;
  end;
  Cues:=DecodeFile(Name);
  Check((Length(Cues) = 1) AND (Cues[0].Text = 'Gr' + U_UMLAUT + 'n'), 'Legacy text: ' + Cues[0].Text);
  CheckTimes(Cues[0], 1000, 2500, 'Legacy');

  // The euro sign and Y with two dots, where this code page differs from Latin-1.
  Data:=TEncoding.ASCII.GetBytes('1'#10'00:00:01,000 --> 00:00:02,500'#10'E-Y'#10#10);
  Data[32]:=$80;
  Data[34]:=$9F;
  SaveBytes(Name, Data);
  Cues:=DecodeFile(Name);
  Data:=TEncoding.UTF8.GetBytes(Cues[0].Text);
{$IF Defined(FPC) AND Defined(UNIX)}
  Data:=BytesOf(Cues[0].Text);
{$ENDIF}
  Check((Length(Data) = 6) AND (Data[0] = $E2) AND (Data[1] = $82) AND (Data[2] = $AC) AND (Data[3] = Ord('-')) AND (Data[4] = $C5) AND
    (Data[5] = $B8), 'Windows-1252: ' + Cues[0].Text);

  Name:=ADirectory.FileName('markup.ass');
  SaveText(Name, '[Script Info]'#10'ScriptType: v4.00+'#10#10'[Events]'#10 +
    'Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text'#10 +
    'Dialogue: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,{\pos(5,5)\b1}One\Ntwo\hthree{\p1}m 0 0 l 9 9{\p0} four {open'#10 +
    'Dialogue: 0,0:00:03.00,0:00:04.00,Default,,0,0,0,,{\p2}m 0 0 l 9 9'#10, TEncoding.UTF8);
  Cues:=DecodeFile(Name);
  Check(Length(Cues) = 2, 'Markup cues');
  Check(Cues[0].Text = 'One'#10'two three four {open', 'Markup: ' + Cues[0].Text);
  // A drawing has no text but is still there for renderers.
  Check((Cues[1].Text = '') AND (Cues[1].EventCount = 1), 'Drawing: ' + Cues[1].Text);

  // Braces and backslashes in plain text are no markup.
  Track:=TMediaTrackFormats.Other('text', Rate(1, 1000));
  Decoder:=TMediaSubtitles.CreateDecoder(Track);
  Cues:=nil;
  Feed(Decoder, Packet(Track, TEncoding.ASCII.GetBytes('A{b}\Nc'#10'd'), 0, 500), Cues);
  Take(Decoder, mssNeedsInput, Cues);
  Check((Length(Cues) = 1) AND (Cues[0].Text = 'A{b}\Nc'#10'd'), 'Plain text: ' + Cues[0].Text);
end;

procedure TestTelevision;
var
  Track: IMediaTrackFormat;
  Decoder: IMediaSubtitleDecoder;
  Cues: TCues;
begin
  Track:=TMediaTrackFormats.Other('dvb_subtitle', Rate(1, 90000));
  Decoder:=TMediaSubtitles.CreateDecoder(Track);
  Cues:=nil;
  Feed(Decoder, Packet(Track, Concat(Bytes(DVB_BOX), Bytes(DVB_END)), 90000), Cues);
  Feed(Decoder, Packet(Track, Bytes(DVB_CLEAR), 270000), Cues);
  Decoder.Finish;
  Take(Decoder, mssEnd, Cues);
  Check((Length(Cues) = 2) AND (Cues[0].RegionCount = 1) AND (Cues[1].RegionCount = 0), 'DVB cues');
  CheckTimes(Cues[0], 1000, 6000, 'DVB');
  CheckTimes(Cues[1], 3000, -1, 'DVB clear');
  Check(Cues[1].ClearsPrevious AND (Cues[0].StreamIndex = -1), 'DVB marks');
  Check((Cues[0].CanvasWidth = 720) AND (Cues[0].CanvasHeight = 576), 'DVB canvas');
  Check(CheckBox(Cues[0].Regions[0], 16, 32, 8, 2, 'DVB') = 16, 'DVB pixels');

  Track:=TMediaTrackFormats.Other('dvd_subtitle', Rate(1, 1000), TEncoding.ASCII.GetBytes(DVD_HEADER));
  Decoder:=TMediaSubtitles.CreateDecoder(Track);
  Cues:=nil;
  Feed(Decoder, Packet(Track, Bytes(DVD_BOX), 7000), Cues);
  Take(Decoder, mssNeedsInput, Cues);
  Check((Length(Cues) = 1) AND Cues[0].Forced AND Cues[0].ClearsPrevious, 'DVD cues');
  CheckTimes(Cues[0], 7000, 8001, 'DVD');
  Check((Cues[0].CanvasWidth = 320) AND (Cues[0].CanvasHeight = 240), 'DVD canvas');
  Check(CheckBox(Cues[0].Regions[0], 144, 200, 32, 8, 'DVD') = 256, 'DVD pixels');
end;

procedure TestSteps;
var
  Track, Other: IMediaTrackFormat;
  Decoder: IMediaSubtitleDecoder;
  Settings: TMediaDecoderSettings;
  Cue: IMediaSubtitleCue;
  Cues: TCues;
  First, Second: IMediaPacket;
  Failed: Boolean;
begin
  Track:=TMediaTrackFormats.Other('mov_text', Rate(1, 1000));
  Other:=TMediaTrackFormats.Other('subrip', Rate(1, 1000));
  Decoder:=TMediaSubtitles.CreateDecoder(Track);
  First:=Packet(Track, Bytes([0, 2, Ord('A'), Ord('b')]), 500, 1500);
  Second:=Packet(Other, Bytes([Ord('C')]), 3000);
  Check(Decoder.Receive(Cue) = mssNeedsInput, 'Input first');
  // MP4 fills pauses with empty text.
  Check(Decoder.Submit(Packet(Track, Bytes([0, 0]), 0, 500)) AND (Decoder.Receive(Cue) = mssNeedsInput), 'Empty text gives no cue');
  Check(Decoder.Submit(First) AND NOT Decoder.Submit(First), 'One cue waits at a time');
  // Another format waits for the cues before it.
  Check(NOT Decoder.Submit(Second), 'New format');
  Cues:=nil;
  Take(Decoder, mssNeedsInput, Cues);
  Check((Length(Cues) = 1) AND (Cues[0].Text = 'Ab') AND (Cues[0].Events[0][1] = '0'), 'First format');
  CheckTimes(Cues[0], 500, 2000, 'MP4');
  Check(Decoder.Submit(Second), 'New format after its predecessor');
  Decoder.Finish;
  Take(Decoder, mssEnd, Cues);
  Check((Length(Cues) = 2) AND (Cues[1].Text = 'C') AND (Decoder.Format = Other), 'Second format');
  CheckTimes(Cues[1], 3000, -1, 'No duration');
  Failed:=False;
  try
    Decoder.Submit(Second);
  except
    on E: EFFmpegMediaError do
      Failed:=E.Category = mecInvalidState;
  end;
  Check(Failed, 'Submitting after Finish');
  Decoder.Reset;
  Check(Decoder.Submit(Second), 'Reset starts again');
  Decoder.Reset;
  Check(Decoder.Receive(Cue) = mssNeedsInput, 'Reset drops the waiting cue');

  // An error concerns one packet only.
  Failed:=False;
  try
    Decoder.Submit(Packet(Other, Bytes([Ord('a'), $FF, $FE]), 4000));
  except
    on E: EFFmpegMediaError do
      Failed:=E.Category = mecDecode;
  end;
  Check(Failed AND Decoder.Submit(Second) AND (Decoder.Receive(Cue) = mssOutput) AND (Cue.Text = 'C'), 'Damaged text');
  Failed:=False;
  try
    Cue.Events[1];
  except
    on E: EFFmpegMediaError do
      Failed:=True;
  end;
  Check(Failed, 'Event index');

  Settings:=TMediaDecoderSettings.Default;
  Settings.SkipFrames:=mskNonReference;
  Failed:=False;
  try
    TMediaSubtitles.CreateDecoder(Track, Settings);
  except
    on E: EFFmpegMediaError do
      Failed:=E.Category = mecInvalidSettings;
  end;
  Check(Failed, 'Settings for pictures');

  Settings:=TMediaDecoderSettings.Default;
  Settings.Options:=[TMediaOption.Create(mosDecoder, 'unused_decoder_option', '1')];
  Failed:=False;
  try
    TMediaSubtitles.CreateDecoder(Track, Settings);
  except
    on E: EFFmpegMediaError do
      Failed:=E.Category = mecInvalidSettings;
  end;
  Check(Failed, 'Unknown decoder option is an error by default');
  Settings.AllowUnusedOptions:=True;
  Decoder:=TMediaSubtitles.CreateDecoder(Track, Settings);
  Check(Decoder.Submit(First) AND (Decoder.Receive(Cue) = mssOutput) AND (Cue.Text = 'Ab'), 'Shared decoder options');
  Settings.Options:=[TMediaOption.Create(mosDemuxer, 'skip_initial_bytes', '1')];
  Failed:=False;
  try
    TMediaSubtitles.CreateDecoder(Track, Settings);
  except
    on E: EFFmpegMediaError do
      Failed:=E.Category = mecInvalidSettings;
  end;
  Check(Failed, 'Wrong decoder option scope still fails');
  Settings.Options:=[TMediaOption.Create(mosDecoder, 'threads', 'bad_value')];
  Failed:=False;
  try
    TMediaSubtitles.CreateDecoder(Track, Settings);
  except
    on E: EFFmpegMediaError do
      Failed:=True;
  end;
  Check(Failed, 'Invalid decoder option value still fails');
end;

type
  TEntry = record
    Stream: Integer;
    Time: Int64;
    Size: Integer;
    Keyframe: Boolean;
  end;
  TEntries = Array of TEntry;

function Describe(const APacket: IMediaPacket): TEntry;
begin
  Result.Stream:=APacket.StreamIndex;
  Result.Time:=Low(Int64);
  if APacket.PresentationTicks.Known then
    Result.Time:=APacket.PresentationTime.Microseconds;
  Result.Size:=APacket.Size;
  Result.Keyframe:=APacket.Keyframe;
end;

function ReadAll(const AReader: IMediaPacketReader): TEntries;
var
  Item: IMediaPacket;
begin
  Result:=nil;
  while AReader.ReadPacket(Item) = mrsSample do
  begin
    SetLength(Result, Length(Result) + 1);
    Result[High(Result)]:=Describe(Item);
  end;
end;

function Only(const AEntries: TEntries; AStream: Integer): TEntries;
var
  I: Integer;
begin
  Result:=nil;
  for I:=0 to High(AEntries) do
    if AEntries[I].Stream = AStream then
    begin
      SetLength(Result, Length(Result) + 1);
      Result[High(Result)]:=AEntries[I];
    end;
end;

procedure CheckSame(const AFound, AExpected: TEntries; AFrom: Integer; const AName: String);
var
  I: Integer;
begin
  Check(Length(AFound) = Length(AExpected) - AFrom, Format('%s: %d packets instead of %d', [AName, Length(AFound), Length(AExpected) - AFrom]));
  for I:=0 to High(AFound) do
    Check((AFound[I].Time = AExpected[AFrom + I].Time) AND (AFound[I].Size = AExpected[AFrom + I].Size), Format('%s: packet %d differs', [AName, I]));
end;

// Compares with a plain search through all packets.
procedure TestSelection(const AName: String);
var
  Reader: IMediaPacketReader;
  Every, Expected, Found: TEntries;
  Streams: TMediaStreams;
  Item: IMediaPacket;
  Text: String;
  Origin, Target: Int64;
  Stream, Step, Best, I: Integer;
  Alone: Boolean;
begin
  Reader:=TMediaPacketReader.OpenFile(Fixture(AName));
  Every:=ReadAll(Reader);
  Streams:=Reader.Info.Streams;
  Origin:=0;
  if Reader.Info.StartTime.Valid then
    Origin:=Reader.Info.StartTime.Microseconds;
  for Stream:=0 to High(Streams) do
  begin
    Expected:=Only(Every, Stream);
    if Length(Expected) = 0 then
      Continue;
    Text:=Format('%s, stream %d', [AName, Stream]);
    Reader:=TMediaPacketReader.OpenFile(Fixture(AName));
    Reader.SelectStreams([Stream]);
    CheckSame(ReadAll(Reader), Expected, 0, Text);
    for Step:=0 to 13 do
      for Alone:=False to True do
      begin
        Target:=Step * 470000;
        Reader:=TMediaPacketReader.OpenFile(Fixture(AName));
        // From somewhere in the middle.
        for I:=0 to 20 do
          Reader.ReadPacket(Item);
        if Alone then
          Reader.SelectStreams([Stream]);
        Reader.Seek(TMediaTime.FromMicroseconds(Target), Stream);
        Best:=-1;
        for I:=0 to High(Expected) do
          if Expected[I].Keyframe AND (Expected[I].Time <= Target + Origin) AND ((Best < 0) OR (Expected[I].Time > Expected[Best].Time)) then
            Best:=I;
        Found:=ReadAll(Reader);
        if Best >= 0 then
        begin
          Check((Length(Found) > 0) AND (Found[0].Stream = Stream), Format('%s, %d ms: another stream comes first', [Text, Target DIV 1000]));
          CheckSame(Only(Found, Stream), Expected, Best, Format('%s, %d ms', [Text, Target DIV 1000]));
        end;
      end;
  end;
  WriteLn('  ', AName, ': ', Length(Every), ' packets in ', Length(Streams), ' streams');
end;

procedure TestReader;
var
  Reader: IMediaPacketReader;
  Item, Cover: IMediaPacket;
  Decoder: IMediaVideoDecoder;
  Picture: IMediaPicture;
  Data: TBytes;
  Failures: Integer;
  I: Integer;
begin
  Reader:=TMediaPacketReader.OpenFile(Fixture('cover.mp3'));
  Reader.SelectStreams([0]);
  while Reader.ReadPacket(Item) = mrsSample do
    Check(Item.StreamIndex = 0, 'The cover was not selected');
  Cover:=Reader.Cover;
  Check(Assigned(Cover) AND (Cover.Format.Kind = mkVideo) AND (Cover.StreamIndex = 1), 'Cover');
  Data:=Cover.CopyBytes;
  Check(Length(Data) > 8, 'Cover bytes');
  Reader.Close;
  Decoder:=TMediaDecoder.CreateVideo(Cover.Format);
  Check(Decoder.Submit(Cover), 'Cover packet');
  Decoder.Finish;
  Check((Decoder.Receive(Picture) = mssOutput) AND (Picture.Width = Cover.Format.Width), 'Cover picture');

  Reader:=TMediaPacketReader.OpenFile(Fixture('film.mkv'));
  Check(NOT Assigned(Reader.Cover), 'No cover');
  Reader.SelectStreams([4]);
  Check((Reader.ReadPacket(Item) = mrsSample) AND (Item.StreamIndex = 4), 'Selected');
  Reader.SelectStreams([]);
  Check((Reader.ReadPacket(Item) = mrsSample) AND (Item.StreamIndex <> 4), 'Everything again');
  // By time when the video is left out.
  Reader.SelectStreams([1, 2]);
  Reader.Seek(Milliseconds(3000));
  Check((Reader.ReadPacket(Item) = mrsSample) AND (Item.StreamIndex IN [1, 2]), 'Without video');

  Failures:=0;
  for I:=0 to 4 do
    try
      case I of
        0: Reader.SelectStreams([99]);
        1: Reader.SelectStreams([-1]);
        2: Reader.Seek(Milliseconds(0), 0);
        3: Reader.Seek(Milliseconds(0), 99);
        4: Reader.Seek(Milliseconds(-1), 1);
      end;
    except
      on E: EFFmpegMediaError do
        if E.Category = mecInvalidSettings then
          Inc(Failures);
    end;
  Check(Failures = 5, 'Wrong streams are refused');
end;

var
  Directory: TMediaTestDirectory;
begin
  try
    Directory:=TMediaTestDirectory.Create;
    try
      TestFilm;
      TestFiles(Directory);
      TestTelevision;
      TestSteps;
      TestReader;
      TestSelection('film.mkv');
      TestSelection('film-late.mkv');
      TestSelection('remux.mp4');
      TestSelection('remux.mkv');
      TestSelection('remux-open.ts');
    finally
      Directory.Free;
    end;
    WriteLn('PASS: subtitles, stream selection, covers and seeking by stream');
  except
    on E: Exception do
    begin
      WriteLn('FAIL: ', E.ClassName, ': ', E.Message);
      ExitCode:=1;
    end;
  end;
end.
