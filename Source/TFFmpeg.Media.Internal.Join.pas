unit TFFmpeg.Media.Internal.Join;

interface

uses
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Join;

function JoinParts(const AParts: Array of TMediaJoinPart; const ADestination: String; const ASettings: TMediaJoinSettings;
  AProgress: TMediaProgressCallback; const AToken: IMediaCancellationToken): TMediaJoinResult;

implementation

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  FFTypes,
  libavcodec_codec,
  libavcodec_codec_id,
  libavcodec_codec_par,
  libavcodec_packet,
  libavformat,
  libavutil,
  libavutil_dict,
  libavutil_rational,
  TFFmpeg.Input,
  TFFmpeg.Utils,
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Events,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Reader,
  TFFmpeg.Media.Remux,
  TFFmpeg.Media.Tracks,
  TFFmpeg.Media.Writer,
  TFFmpeg.Media.Convert,
  TFFmpeg.Media.Internal.Chapters,
  TFFmpeg.Media.Internal.Events,
  TFFmpeg.Media.Internal.Files,
  TFFmpeg.Media.Internal.Native,
  TFFmpeg.Media.Internal.Ranges,
  TFFmpeg.Media.Internal.Reader,
  TFFmpeg.Media.Internal.Frames,
  TFFmpeg.Media.Internal.JoinTracks,
  TFFmpeg.Media.Internal.Destinations,
  TFFmpeg.Media.Internal.Remux,
  TFFmpeg.Media.Internal.Subtitles,
  TFFmpeg.Media.Internal.Tracks,
  TFFmpeg.Media.Internal.Writer;

const
  // As when copying: a little more sound than pictures does not delay the next part.
  TOLERANCE = 50000;

type
  // Delivers all parts as one source with stream 0 for video, 1 for audio, and
  // opens the further tracks beside it.
  TJoinedReader = class(TInterfacedObject, IMediaReader, IMediaExtraSource)
  private
    FSlots: TJoinSlots;
    FClock: TJoinClock;
    FSources: TJoinSources;
    FSettings: TMediaReaderSettings;
    FToken: IMediaCancellationToken;
    FInfo: TMediaInfo;
    FHasVideo: Boolean;
    FHasAudio: Boolean;
    FRate: Integer;
    FChannels: Integer;
    FPart: Integer;
    FReader: IMediaReader;
    FRange: TMediaAudioRange;
    FStart: Int64;
    FBase: Int64;
    // Output time up to which missing sound is replaced with silence.
    FSilence: Int64;
    FAudioCount: Int64;
    FPending: IMediaVideoFrame;
    FVideoEnd: Int64;
    FVideoDone: Boolean;
    FAudioDone: Boolean;
    FQueue: Array of IMediaSample;
    FPositions: TMediaTimes;
    procedure OpenPart;
    procedure ClosePart;
    procedure Queue(const ASample: IMediaSample);
    procedure ShowPending(AEnd: Int64);
    procedure TakeVideo(const AFrame: IMediaVideoFrame);
    procedure TakeAudio(const ABuffer: IMediaAudioBuffer);
    function AudioTime: Int64;
    procedure UpdateVideoInfo;
    function ReadNext(out ASample: IMediaSample): TMediaReadStatus;
  public
    // Borrows the slots.
    constructor Create(const ASources: TJoinSources; ASlots: TJoinSlots; const ASettings: TMediaReaderSettings; const ATotal: TMediaTime; ARate, AChannels: Integer;
      const AToken: IMediaCancellationToken);
    destructor Destroy; override;
    function GetInfo: TMediaInfo;
    function GetPresentationOrigin: TMediaTime;
    function ReadSample(out ASample: IMediaSample): TMediaReadStatus;
    procedure Seek(const APosition: TMediaTime);
    procedure Close;
    function ExtraSoundCount: Integer;
    function ExtraSubtitleCount: Integer;
    function ExtraSound(AIndex: Integer): TMediaExtraInfo;
    function ExtraSubtitle(AIndex: Integer): TMediaExtraInfo;
    function OpenExtraSound(AIndex, ARate, AChannels: Integer): IMediaReader;
    function OpenExtraSubtitle(AIndex: Integer; const AWriter: IMediaWriter; ASpeed: Double; AOperation: TMediaOperation;
      out AOutput: Integer; out ACopied: Boolean): TMediaExtraFeed;
    procedure AddExtraFonts(const AOutput: IMediaTrackOutput; AOperation: TMediaOperation);
    property Positions: TMediaTimes read FPositions;
  end;

// Windows accepts both separators, but its ExtractFileName knows only one.
function NameOf(const AFilename: String): String;
begin
  Result:=Copy(AFilename, LastDelimiter(PathDelim + '/:', AFilename) + 1, MaxInt);
end;

function FindStream(const AInfo: TMediaInfo; AIndex: Integer): TMediaStreamInfo;
var
  Streams: TMediaStreams;
  I: Integer;
begin
  Result:=Default(TMediaStreamInfo);
  Streams:=AInfo.Streams;
  for I:=0 to Length(Streams) - 1 do
    if Streams[I].Index = AIndex then
      Exit(Streams[I]);
end;

constructor TJoinedReader.Create(const ASources: TJoinSources; ASlots: TJoinSlots; const ASettings: TMediaReaderSettings; const ATotal: TMediaTime;
  ARate, AChannels: Integer; const AToken: IMediaCancellationToken);
var
  Streams: TMediaStreams;
  I, Count: Integer;
begin
  inherited Create;
  FSources:=ASources;
  FSlots:=ASlots;
  FClock:=TJoinClock.Create(Length(ASources));
  FSettings:=ASettings;
  FSettings.SampleRate:=ARate;
  FSettings.Channels:=AChannels;
  FRate:=ARate;
  FChannels:=AChannels;
  FToken:=AToken;
  FHasVideo:=ASources[0].Video >= 0;
  FHasAudio:=ARate > 0;
  SetLength(FPositions, Length(ASources));
  FInfo:=ASources[0].Info;
  FInfo.StartTime:=TMediaTime.FromMicroseconds(0);
  FInfo.Duration:=ATotal;
  FInfo.Seekable:=False;
  Streams:=nil;
  Count:=0;
  SetLength(Streams, Ord(FHasVideo) + Ord(FHasAudio));
  if FHasVideo then
  begin
    Streams[0]:=DeinterlacedStream(FindStream(ASources[0].Info, ASources[0].Video), ASettings.Deinterlace);
    Streams[0].Index:=0;
    Inc(Count);
  end;
  if FHasAudio then
  begin
    for I:=Length(ASources) - 1 downto 0 do
      if ASources[I].Audio >= 0 then
        Streams[Count]:=FindStream(ASources[I].Info, ASources[I].Audio);
    Streams[Count].Index:=1;
    Streams[Count].SampleRate:=ARate;
    Streams[Count].Language:=ASlots.OfKind(mkAudio, 0).Language;
    Inc(Count);
  end;
  for I:=0 to Count - 1 do
  begin
    Streams[I].StartTime:=TMediaTime.FromMicroseconds(0);
    Streams[I].Duration:=ATotal;
  end;
  FInfo.Streams:=Streams;
end;

destructor TJoinedReader.Destroy;
begin
  FClock.Free;
  inherited Destroy;
end;

// Sound beside the main track; none if the output has no sound at all.
function TJoinedReader.ExtraSoundCount: Integer;
begin
  Result:=0;
  if FHasAudio then
    Result:=FSlots.CountOf(mkAudio) - 1;
end;

function TJoinedReader.ExtraSubtitleCount: Integer;
begin
  Result:=FSlots.CountOf(mkSubtitle);
end;

function SlotInfo(ASlot: TJoinSlot): TMediaExtraInfo;
begin
  Result:=Default(TMediaExtraInfo);
  Result.Stream:=ASlot.Stream;
  Result.Language:=ASlot.Language;
  Result.Disposition:=ASlot.Disposition;
end;

function TJoinedReader.ExtraSound(AIndex: Integer): TMediaExtraInfo;
begin
  Result:=SlotInfo(FSlots.OfKind(mkAudio, AIndex + 1));
end;

function TJoinedReader.ExtraSubtitle(AIndex: Integer): TMediaExtraInfo;
begin
  Result:=SlotInfo(FSlots.OfKind(mkSubtitle, AIndex));
end;

function TJoinedReader.OpenExtraSound(AIndex, ARate, AChannels: Integer): IMediaReader;
var
  Settings: TMediaReaderSettings;
begin
  Settings:=FSettings;
  Settings.SampleRate:=ARate;
  Settings.Channels:=AChannels;
  Result:=OpenJoinedSound(FSources, FSlots.OfKind(mkAudio, AIndex + 1), FClock, Settings, FToken);
end;

function TJoinedReader.OpenExtraSubtitle(AIndex: Integer; const AWriter: IMediaWriter; ASpeed: Double; AOperation: TMediaOperation;
  out AOutput: Integer; out ACopied: Boolean): TMediaExtraFeed;
var
  Slot: TJoinSlot;
begin
  Slot:=FSlots.OfKind(mkSubtitle, AIndex);
  ACopied:=Slot.Difference = '';
  Result:=OpenJoinedSubtitles(FSources, Slot, FClock, FSettings.Input, AWriter, ASpeed, AOperation, AOutput);
end;

function FontName(AStream: PAVStream): String;
var
  Entry: PAVDictionaryEntry;
begin
  Result:='';
  if (AStream.codecpar.codec_id <> AV_CODEC_ID_TTF) AND (AStream.codecpar.codec_id <> AV_CODEC_ID_OTF) then
    Exit;
  Entry:=av_dict_get(AStream.metadata, 'filename', nil, 0);
  if Assigned(Entry) then
    Result:=UTF8PtrToString(Entry.value);
end;

procedure TJoinedReader.AddExtraFonts(const AOutput: IMediaTrackOutput; AOperation: TMediaOperation);
var
  Input: TFFmpegInput;
  Stream: PAVStream;
  Time: TAVRational;
  Known, Name: String;
  I, J, Code: Integer;
begin
  if String(AOutput.GetFormat.name) <> 'matroska' then
    Exit;
  Time.num:=1;
  Time.den:=1000;
  Known:=#10;
  for I:=0 to Length(FSources) - 1 do
  begin
    Input:=OpenSubtitleSource(FSources[I].Part.Filename, False, FSettings.Input, AOperation);
    try
      for J:=0 to Integer(Input.FormatContext.nb_streams) - 1 do
      begin
        Stream:=PPtrIdx(Input.FormatContext.streams, J);
        Name:=FontName(Stream);
        // Parts of one production usually carry the same fonts.
        if (Name = '') OR (Pos(#10 + Name + #10, Known) > 0) then
          Continue;
        Known:=Known + Name + #10;
        Code:=av_dict_copy(@AOutput.GetStream(AOutput.AddTrack(Stream.codecpar, Time)).metadata, Stream.metadata, 0);
        if Code < 0 then
          raise EFFmpegMediaError.Create(mecEncode, 'Copy fonts', FFmpegErrorText(Code), Code);
      end;
    finally
      Input.Free;
    end;
  end;
end;

function TJoinedReader.GetInfo: TMediaInfo;
begin
  Result:=FInfo;
end;

function TJoinedReader.GetPresentationOrigin: TMediaTime;
begin
  Result:=TMediaTime.FromMicroseconds(0);
end;

procedure TJoinedReader.Seek(const APosition: TMediaTime);
begin
  raise EFFmpegMediaError.Create(mecUnsupported, 'Seek reader', 'Joined files are read once from the beginning');
end;

procedure TJoinedReader.Close;
begin
  if Assigned(FReader) then
    FReader.Close;
  FReader:=nil;
  FPending:=nil;
  FQueue:=nil;
  FPart:=Length(FSources);
end;

procedure TJoinedReader.Queue(const ASample: IMediaSample);
begin
  SetLength(FQueue, Length(FQueue) + 1);
  FQueue[High(FQueue)]:=ASample;
end;

function TJoinedReader.AudioTime: Int64;
begin
  Result:=0;
  if FRate > 0 then
    Result:=FAudioCount DIV FRate * 1000000 + FAudioCount MOD FRate * 1000000 DIV FRate;
end;

procedure TJoinedReader.OpenPart;
var
  Settings: TMediaReaderSettings;
begin
  Settings:=FSettings;
  Settings.VideoStreamIndex:=-2;
  if FHasVideo then
    Settings.VideoStreamIndex:=FSources[FPart].Video;
  Settings.AudioStreamIndex:=-2;
  if FHasAudio AND (FSources[FPart].Audio >= 0) then
    Settings.AudioStreamIndex:=FSources[FPart].Audio;
  FReader:=TMediaReader.OpenFile(FSources[FPart].Part.Filename, Settings, FToken);
  FStart:=0;
  if FSources[FPart].Part.Start.Valid then
    FStart:=FSources[FPart].Part.Start.Microseconds;
  SeekRange(FReader, FSources[FPart].Part.Start, Settings.VideoStreamIndex >= 0, Settings.AudioStreamIndex >= 0, 'Join');
  // A start of zero removes encoder priming.
  FRange.Open(TMediaTime.FromMicroseconds(FStart), FSources[FPart].Part.Duration, FRate);
  FVideoDone:=NOT FHasVideo;
  FAudioDone:=Settings.AudioStreamIndex < 0;
  FVideoEnd:=FBase;
  FPositions[FPart]:=TMediaTime.FromMicroseconds(FBase);
  FClock.Starts[FPart]:=FBase;
  FClock.Origins[FPart]:=FReader.PresentationOrigin.Microseconds;
  FClock.Begun:=FPart + 1;
  PostMediaMessage(mmlInfo, 'Joining ' + NameOf(FSources[FPart].Part.Filename) + ' at ' + FloatToStr(FBase / 1000000) + ' s');
end;

procedure TJoinedReader.ShowPending(AEnd: Int64);
var
  Shown, Finish: Int64;
begin
  if NOT Assigned(FPending) then
    Exit;
  Shown:=FPending.Timestamp.Microseconds;
  if Shown < FStart then
    Shown:=FStart;
  Finish:=AEnd;
  if FSources[FPart].Part.Duration.Valid AND (Finish > FStart + FSources[FPart].Part.Duration.Microseconds) then
    Finish:=FStart + FSources[FPart].Part.Duration.Microseconds;
  if Finish > Shown then
  begin
    FVideoEnd:=FBase + Finish - FStart;
    // The converter asks for the stream after it received a picture.
    UpdateVideoInfo;
    Queue(RetimeVideo(FPending, TMediaTime.FromMicroseconds(FBase + Shown - FStart), TMediaTime.FromMicroseconds(Finish - Shown), 0));
    // Silent files get their silence along with the pictures.
    if FHasAudio AND (FSources[FPart].Audio < 0) then
      FSilence:=FVideoEnd;
  end;
  FPending:=nil;
end;

// The geometry and color of the current part, for the conversion's rendering.
procedure TJoinedReader.UpdateVideoInfo;
var
  Streams: TMediaStreams;
  Rate: TMediaRate;
  Index: Integer;
begin
  Streams:=FInfo.Streams;
  Index:=Streams[0].Index;
  Rate:=Streams[0].FrameRate;
  Streams[0]:=FindStream(FReader.Info, FSources[FPart].Video);
  Streams[0].Index:=Index;
  Streams[0].FrameRate:=Rate;
  FInfo.Streams:=Streams;
end;

procedure TJoinedReader.TakeVideo(const AFrame: IMediaVideoFrame);
begin
  if FVideoDone then
    Exit;
  if NOT AFrame.Timestamp.Valid then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Join', 'Joining requires known presentation timestamps');
  ShowPending(AFrame.Timestamp.Microseconds);
  if FSources[FPart].Part.Duration.Valid AND
    (AFrame.Timestamp.Microseconds >= FStart + FSources[FPart].Part.Duration.Microseconds) then
    FVideoDone:=True
  else
    FPending:=AFrame;
end;

procedure TJoinedReader.TakeAudio(const ABuffer: IMediaAudioBuffer);
var
  Buffer: IMediaAudioBuffer;
  Position: Int64;
  Bytes: TBytes;
  Skip, Block: Integer;
begin
  Buffer:=FRange.Clip(ABuffer);
  FAudioDone:=FRange.Done;
  if NOT Assigned(Buffer) then
    Exit;
  // Clip restarts at zero, so this is where the sound belongs in the output.
  Position:=FBase + Buffer.Timestamp.Microseconds;
  Position:=Position DIV 1000000 * FRate + (Position MOD 1000000 * FRate + 500000) DIV 1000000;
  Bytes:=Buffer.CopyBytes;
  Block:=Length(Bytes) DIV Buffer.SampleCount;
  if Position > FAudioCount + 1 then
  begin
    // Only before the first sound of a part, and short enough to do at once.
    if Position - FAudioCount > Int64(FRate) * 60 then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Join', 'Sound begins more than a minute late: ' + FSources[FPart].Part.Filename);
    Skip:=Position - FAudioCount;
    SetLength(Bytes, 0);
    SetLength(Bytes, Skip * Block);
    Queue(CreateAudioCopy(Bytes, Skip, FRate, Buffer.SampleFormat, Buffer.ChannelLayout, TMediaTime.FromTicks(FAudioCount, TMediaRate.Create(1, FRate)), 1, False));
    Inc(FAudioCount, Skip);
    Bytes:=Buffer.CopyBytes;
  end;
  Skip:=0;
  if Position < FAudioCount - 1 then
  begin
    if FAudioCount - Position >= Buffer.SampleCount then
      Exit;
    Skip:=FAudioCount - Position;
    Bytes:=Copy(Bytes, Skip * Block, Length(Bytes));
  end;
  Queue(CreateAudioCopy(Bytes, Buffer.SampleCount - Skip, FRate, Buffer.SampleFormat, Buffer.ChannelLayout,
    TMediaTime.FromTicks(FAudioCount, TMediaRate.Create(1, FRate)), 1, False));
  Inc(FAudioCount, Buffer.SampleCount - Skip);
end;

procedure TJoinedReader.ClosePart;
var
  Finish, Before: Int64;
  Rate: TMediaRate;
begin
  Before:=FBase;
  if Assigned(FPending) then
  begin
    Finish:=40000;
    Rate:=FindStream(FReader.Info, FSources[FPart].Video).FrameRate;
    if FPending.Duration.Valid AND (FPending.Duration.Microseconds > 0) then
      Finish:=FPending.Duration.Microseconds
    else
    if Rate.Known then
      Finish:=Round(1000000 / Rate.Value);
    ShowPending(FPending.Timestamp.Microseconds + Finish);
  end;
  FReader.Close;
  FReader:=nil;
  if FHasVideo then
    FBase:=FVideoEnd;
  if FHasAudio then
  begin
    if NOT FHasVideo OR (AudioTime > FBase + TOLERANCE) then
      FBase:=AudioTime;
    FSilence:=FBase;
  end;
  if FBase <= Before then
    raise EFFmpegMediaError.Create(mecPositionUnavailable, 'Join', 'The selected range is empty: ' + FSources[FPart].Part.Filename);
  FClock.Ends[FPart]:=FBase;
  FClock.Ended:=FPart + 1;
  Inc(FPart);
end;

function TJoinedReader.ReadSample(out ASample: IMediaSample): TMediaReadStatus;
var
  Buffer: IMediaAudioBuffer;
  Reached: Int64;
begin
  Result:=ReadNext(ASample);
  if Result <> mrsSample then
    Exit;
  Reached:=ASample.Timestamp.Microseconds;
  if ASample.Kind = mkAudio then
  begin
    Buffer:=ASample AS IMediaAudioBuffer;
    Inc(Reached, Int64(Buffer.SampleCount) * 1000000 DIV Buffer.SampleRate);
  end else
  if ASample.Duration.Valid then
    Inc(Reached, ASample.Duration.Microseconds);
  if Reached > FClock.Progress then
    FClock.Progress:=Reached;
end;

function TJoinedReader.ReadNext(out ASample: IMediaSample): TMediaReadStatus;
var
  Sample: IMediaSample;
  Bytes: TBytes;
  Layout: TMediaChannelLayout;
  Limit: TMediaTime;
  Missing: Int64;
  I, Count: Integer;
begin
  ASample:=nil;
  Result:=mrsSample;
  while True do
  begin
    if Length(FQueue) > 0 then
    begin
      ASample:=FQueue[0];
      for I:=1 to High(FQueue) do
        FQueue[I - 1]:=FQueue[I];
      SetLength(FQueue, Length(FQueue) - 1);
      Exit;
    end;
    if FHasAudio AND (FSilence > AudioTime) then
    begin
      Missing:=FSilence DIV 1000000 * FRate + (FSilence MOD 1000000 * FRate + 500000) DIV 1000000 - FAudioCount;
      Count:=FRate;
      if Missing < Count then
        Count:=Missing;
      if Count > 0 then
      begin
        Layout:=TMediaChannelLayout.Stereo;
        if FChannels = 1 then
          Layout:=TMediaChannelLayout.Mono;
        SetLength(Bytes, 0);
        SetLength(Bytes, Count * FChannels * 2);
        Queue(CreateAudioCopy(Bytes, Count, FRate, msfS16, Layout, TMediaTime.FromTicks(FAudioCount, TMediaRate.Create(1, FRate)), 1, False));
        Inc(FAudioCount, Count);
        Continue;
      end;
      FSilence:=0;
    end;
    if NOT Assigned(FReader) then
    begin
      if FPart >= Length(FSources) then
        Exit(mrsEndOfInput);
      OpenPart;
    end;
    if FVideoDone AND FAudioDone then
    begin
      ClosePart;
      Continue;
    end;
    Result:=FReader.ReadSample(Sample);
    if Result = mrsEndOfInput then
    begin
      Result:=mrsSample;
      ClosePart;
      Continue;
    end;
    if Result <> mrsSample then
      Exit;
    // One stream may end before the range does.
    Limit:=FSources[FPart].Part.Duration;
    if Limit.Valid AND Sample.Timestamp.Valid AND (Sample.Timestamp.Microseconds > FStart + Limit.Microseconds + 10000000) then
    begin
      ClosePart;
      Continue;
    end;
    if Sample.Kind = mkVideo then
      TakeVideo(Sample AS IMediaVideoFrame)
    else
    if NOT FAudioDone then
      TakeAudio(Sample AS IMediaAudioBuffer);
  end;
end;

procedure CheckInterrupted(const AToken: IMediaCancellationToken);
begin
  if Assigned(AToken) AND AToken.IsCancellationRequested then
    raise EMediaCancelled.Create('Join');
end;

function SameDisplay(const AFirst, ASecond: TMediaStreamInfo): Boolean;
var
  I: Integer;
begin
  Result:=AFirst.DisplayTransform.Known = ASecond.DisplayTransform.Known;
  if Result AND AFirst.DisplayTransform.Known then
    for I:=0 to 8 do
      Result:=Result AND (AFirst.DisplayTransform.Values[I] = ASecond.DisplayTransform.Values[I]);
end;

function OpenSource(const AFilename: String; const ASettings: TMediaInputSettings; AOperation: TMediaOperation): TFFmpegInput;
var
  Options: PAVDictionary;
  Code: Integer;
begin
  AOperation.RestartTimeout;
  AOperation.Check('Open source');
  Result:=TFFmpegInput.Create;
  try
    Options:=InputOptions(ASettings);
    try
      Code:=Result.ProbeFile(AFilename, Options, AOperation.Interrupt);
      AOperation.Check('Open source');
      if Code < 0 then
        raise EFFmpegMediaError.Create(mecInputOutput, 'Open source', FFmpegErrorText(Code) + ': ' + AFilename, Code);
    finally
      av_dict_free(@Options);
    end;
  except
    Result.Free;
    raise;
  end;
end;

// Matroska stores where a stream ends only as a tag such as 00:00:04.000000000.
function TaggedEnd(const AMetadata: TMediaMetadata): TMediaTime;
var
  Text: String;
  Hours, Minutes, Seconds, Fraction, I: Integer;
begin
  Result:=TMediaTime.Unknown;
  for I:=0 to Length(AMetadata) - 1 do
  begin
    Text:=AMetadata[I].Value;
    if (Pos('DURATION', AMetadata[I].Key) = 1) AND (Length(Text) >= 15) then
      if (Text[3] = ':') AND (Text[6] = ':') AND (Text[9] = '.') AND TryStrToInt(Copy(Text, 1, 2), Hours) AND
        TryStrToInt(Copy(Text, 4, 2), Minutes) AND TryStrToInt(Copy(Text, 7, 2), Seconds) AND TryStrToInt(Copy(Text, 10, 6), Fraction) then
        Exit(TMediaTime.FromMicroseconds((Int64(Hours) * 3600 + Minutes * 60 + Seconds) * 1000000 + Fraction));
  end;
end;

// The length of a part by the rules that also place the next one.
function ExpectedLength(const ASource: TJoinSource; ASlots: TJoinSlots; APart: Integer; ACopying: Boolean): TMediaTime;
var
  Origin: Int64;
  Video, Audio, Other, Finish: TMediaTime;
  I: Integer;

  function StreamEnd(AIndex: Integer): TMediaTime;
  var
    Stream: TMediaStreamInfo;
  begin
    Result:=TMediaTime.Unknown;
    if AIndex < 0 then
      Exit;
    Stream:=FindStream(ASource.Info, AIndex);
    if Stream.Duration.Valid AND Stream.StartTime.Valid then
      Result:=TMediaTime.FromMicroseconds(Stream.StartTime.Microseconds + Stream.Duration.Microseconds - Origin)
    else
    begin
      Result:=TaggedEnd(Stream.Metadata);
      if Result.Valid then
        Result:=TMediaTime.FromMicroseconds(Result.Microseconds - Origin);
    end;
  end;

begin
  Origin:=0;
  if ASource.Info.StartTime.Valid AND (ASource.Info.StartTime.Microseconds > 0) then
    Origin:=ASource.Info.StartTime.Microseconds;
  Video:=StreamEnd(ASource.Video);
  Audio:=StreamEnd(ASource.Audio);
  // Converting cuts further sound to the main tracks, copying cannot.
  if ACopying then
    for I:=1 to ASlots.CountOf(mkAudio) - 1 do
    begin
      Other:=StreamEnd(ASlots.OfKind(mkAudio, I).Indexes[APart]);
      if Audio.Valid AND Other.Valid AND (Other.Compare(Audio) > 0) then
        Audio:=Other;
    end;
  Finish:=ASource.Info.Duration;
  if (ASource.Video >= 0) AND Video.Valid then
  begin
    Finish:=Video;
    if Audio.Valid AND (Audio.Microseconds > Video.Microseconds + TOLERANCE) then
      Finish:=Audio;
  end else
  if (ASource.Video < 0) AND Audio.Valid then
    Finish:=Audio;
  Result:=Finish;
  if Result.Valid AND ASource.Part.Start.Valid then
    Result:=Result.Subtract(ASource.Part.Start);
  if ASource.Part.Duration.Valid AND (NOT Result.Valid OR (Result.Compare(ASource.Part.Duration) > 0)) then
    Result:=ASource.Part.Duration;
end;

function PlanChapters(const ASources: TJoinSources; APolicy: TMediaJoinChapters): TMediaChapters;
var
  Own: TMediaChapters;
  Position: Int64;
  Title: String;
  I, J: Integer;

  procedure Add(const ATitle: String; AStart: Int64; const AEnd: TMediaTime);
  begin
    if Length(Result) > 0 then
      if Result[High(Result)].StartTime.Microseconds >= AStart then
        Exit;
    SetLength(Result, Length(Result) + 1);
    Result[High(Result)]:=TMediaChapter.Create(ATitle, TMediaTime.FromMicroseconds(AStart), AEnd);
  end;

begin
  Result:=nil;
  if APolicy = mjcNone then
    Exit;
  Position:=0;
  for I:=0 to Length(ASources) - 1 do
  begin
    // Containers want chapters first. Without the lengths they cannot be placed.
    if NOT ASources[I].Length.Valid then
    begin
      PostMediaMessage(mmlWarning, 'No chapters: the length is unknown: ' + ASources[I].Part.Filename);
      Exit(nil);
    end;
    if APolicy = mjcFiles then
    begin
      Title:=ASources[I].Part.Title;
      if Title = '' then
        Title:=ChangeFileExt(NameOf(ASources[I].Part.Filename), '');
      Add(Title, Position, TMediaTime.FromMicroseconds(Position + ASources[I].Length.Microseconds));
    end else
    begin
      Own:=CutChapters(ASources[I].Info.Chapters, ASources[I].Begins, ASources[I].Length, 1);
      for J:=0 to Length(Own) - 1 do
        Add(Own[J].Title, Position + Own[J].StartTime.Microseconds, Own[J].EndTime.Add(TMediaTime.FromMicroseconds(Position)));
    end;
    Inc(Position, ASources[I].Length.Microseconds);
  end;
end;

function ContainerName(const ADestination: String): String;
var
  Format: PAVOutputFormat;
begin
  Format:=av_guess_format(nil, PAnsiChar(StringToUTF8String(ExtractFileName(ADestination))), nil);
  if NOT Assigned(Format) OR ((Format.flags AND AVFMT_NOFILE) <> 0) then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Join', 'No container matches the destination extension');
  Result:=UTF8PtrToString(Format.name);
  if Pos(',', Result) > 0 then
    Result:=Copy(Result, 1, Pos(',', Result) - 1);
end;

function CopyTo(const ASources: TJoinSources; ASlots: TJoinSlots; const AFonts: TMediaTrackIndexes; const ADestination, AMuxer: String; const ASettings: TMediaJoinSettings;
  const AChapters: TMediaChapters; const ATotal: TMediaTime; AProgress: TMediaProgressCallback;
  const AToken: IMediaCancellationToken): TMediaJoinResult;
var
  Settings: TMediaRemuxSettings;
  Parts: TRemuxParts;
  Positions: TMediaTimes;
  Indexes: TMediaStreamIndexes;
  Copied: TMediaRemuxResult;
  Tracks: TMediaConvertedTracks;
  I: Integer;

  procedure AddIndex(AValue: Integer);
  begin
    SetLength(Indexes, Length(Indexes) + 1);
    Indexes[High(Indexes)]:=AValue;
  end;

  procedure AddKind(AKind: TMediaKind);
  var
    J: Integer;
  begin
    for J:=0 to ASlots.CountOf(AKind) - 1 do
      AddIndex(ASlots.OfKind(AKind, J).Indexes[I]);
  end;

  procedure AddFonts;
  var
    J: Integer;
  begin
    for J:=0 to Length(AFonts) - 1 do
      if I = 0 then
        AddIndex(AFonts[J])
      else
        AddIndex(-1);
  end;

  function LanguageOf(AOutput: Integer): String;
  begin
    if ASources[0].Video >= 0 then
      Dec(AOutput);
    Result:='';
    if (AOutput >= 0) AND (AOutput < ASlots.CountOf(mkAudio)) then
      Result:=ASlots.OfKind(mkAudio, AOutput).Language;
    Dec(AOutput, ASlots.CountOf(mkAudio));
    if (AOutput >= 0) AND (AOutput < ASlots.CountOf(mkSubtitle)) then
      Result:=ASlots.OfKind(mkSubtitle, AOutput).Language;
  end;

begin
  Settings:=TMediaRemuxSettings.Default;
  Settings.Input:=ASettings.Convert.Input;
  Settings.MuxerName:=AMuxer;
  Settings.Overwrite:=ASettings.Overwrite;
  Settings.Network:=ASettings.Convert.Output.Network;
  Settings.CopyChapters:=False;
  Settings.Chapters:=AChapters;
  Settings.Metadata:=ASettings.Convert.Output.Metadata;
  Settings.MetadataPolicy:=ASettings.Convert.MetadataPolicy;
  Settings.ProgressIntervalMilliseconds:=ASettings.Convert.ProgressIntervalMilliseconds;
  SetLength(Parts, Length(ASources));
  for I:=0 to Length(ASources) - 1 do
  begin
    Parts[I].Source:=ASources[I].Part.Filename;
    Parts[I].Start:=ASources[I].Part.Start;
    Parts[I].Duration:=ASources[I].Part.Duration;
    Indexes:=nil;
    if ASources[I].Video >= 0 then
      AddIndex(ASources[I].Video);
    AddKind(mkAudio);
    AddKind(mkSubtitle);
    AddFonts;
    Parts[I].StreamIndexes:=Indexes;
  end;
  Result:=Default(TMediaJoinResult);
  Copied:=RemuxParts(Parts, ADestination, Settings, ATotal, AProgress, AToken);
  Result.Duration:=Copied.Duration;
  SetLength(Tracks, Length(Copied.Streams));
  for I:=0 to Length(Tracks) - 1 do
  begin
    Tracks[I].Kind:=Copied.Streams[I].Kind;
    Tracks[I].Action:=mtaCopied;
    Tracks[I].SourceIndex:=-1;
    Tracks[I].OutputIndex:=Copied.Streams[I].OutputIndex;
    Tracks[I].CodecName:=Copied.Streams[I].CodecName;
    Tracks[I].Language:=LanguageOf(I);
  end;
  Result.Tracks:=Tracks;
  Result.Copied:=True;
  SetLength(Positions, Length(Parts));
  for I:=0 to Length(Parts) - 1 do
    Positions[I]:=Parts[I].Position;
  Result.Positions:=Positions;
end;

// Replaces encodings that the container cannot hold with its usual ones, so that
// for example a FLAC or WebM destination works with the default settings.
procedure SuitContainer(const AMuxer: String; var AVideo: TMediaVideoEncoding; var AAudio: TMediaAudioEncoding);
var
  Format: PAVOutputFormat;

  // Unknown encoders are left for the writer to report.
  function Holds(const AEncoder: String): Boolean;
  var
    Codec: PAVCodec;
  begin
    Codec:=avcodec_find_encoder_by_name(PAnsiChar(StringToUTF8String(AEncoder)));
    Result:=NOT Assigned(Codec);
    if NOT Result then
      Result:=MuxerHoldsCodec(Format, Codec.id);
  end;

begin
  Format:=av_guess_format(PAnsiChar(StringToUTF8String(AMuxer)), nil, nil);
  if AVideo.Enabled AND NOT Holds(AVideo.EncoderName) AND
    MuxerHoldsCodec(Format, AV_CODEC_ID_VP9) then
  begin
    AVideo:=TMediaVideoEncoding.VP9(AVideo.Width, AVideo.Height, AVideo.FrameRate);
    PostMediaMessage(mmlInfo, 'The container does not hold the selected video codec; using VP9');
  end;
  // WAV can hold AAC in theory, but nobody expects that.
  if AAudio.Enabled AND (NOT Holds(AAudio.EncoderName) OR
    ((AAudio.EncoderName = 'aac') AND (Format.audio_codec = AV_CODEC_ID_PCM_S16LE))) then
  begin
    if Format.audio_codec = AV_CODEC_ID_PCM_S16LE then
      // Lossless formats keep the rate and channels of the source.
      AAudio:=TMediaAudioEncoding.PCM(0, 0)
    else
    if Format.audio_codec = AV_CODEC_ID_FLAC then
      AAudio:=TMediaAudioEncoding.FLAC(0, 0)
    else
    if Format.audio_codec = AV_CODEC_ID_MP3 then
      AAudio:=TMediaAudioEncoding.MP3(AAudio.SampleRate, AAudio.Channels)
    else
    if MuxerHoldsCodec(Format, AV_CODEC_ID_OPUS) then
      AAudio:=TMediaAudioEncoding.Opus(AAudio.Channels)
    else
      Exit;
    PostMediaMessage(mmlInfo, 'The container does not hold the selected sound codec; using its usual one');
  end;
end;

function ConvertTo(const ASources: TJoinSources; ASlots: TJoinSlots; const ADestination, AMuxer: String; const ASettings: TMediaJoinSettings;
  const AChapters: TMediaChapters; const ATotal: TMediaTime; AProgress: TMediaProgressCallback;
  const AToken: IMediaCancellationToken): TMediaJoinResult;
var
  Settings: TMediaAVConvertSettings;
  Output: TMediaWriterSettings;
  Audio: TMediaAudioEncoding;
  Video: TMediaVideoEncoding;
  Input: TMediaReaderSettings;
  Joined: TJoinedReader;
  Reader: IMediaReader;
  Converted: TMediaConversionResult;
  Tracks: TMediaConvertedTracks;
  Rate, Channels, I: Integer;
begin
  Settings:=ASettings.Convert;
  // The joined reader brings the selected tracks along.
  Settings.AudioTracks:=TMediaTrackSelection.None;
  Settings.SubtitleTracks:=TMediaTrackSelection.None;
  Output:=Settings.Output;
  Output.MuxerName:=AMuxer;
  Output.Overwrite:=ASettings.Overwrite;
  Output.Chapters:=CutChapters(AChapters, TMediaTime.Unknown, TMediaTime.Unknown, 1 + Ord(Settings.Speed <> 0) * (Settings.Speed - 1));
  Settings.CopyChapters:=False;
  Audio:=Output.Audio;
  Video:=Output.Video;
  Video.Enabled:=Video.Enabled AND (ASources[0].Video >= 0);
  SuitContainer(AMuxer, Video, Audio);
  Rate:=Audio.SampleRate;
  Channels:=Audio.Channels;
  I:=0;
  while (I < Length(ASources)) AND (ASources[I].Audio < 0) do
    Inc(I);
  if NOT Audio.Enabled OR (I = Length(ASources)) then
  begin
    Rate:=0;
    Channels:=0;
    Audio.Enabled:=False;
  end else
  begin
    ResolveAudioFormat(FindStream(ASources[I].Info, ASources[I].Audio), Rate, Channels);
    Audio.SampleRate:=Rate;
    Audio.Channels:=Channels;
  end;
  Output.Audio:=Audio;
  if Video.Enabled AND (Video.Scan = mscSource) then
    Video.Scan:=FindStream(ASources[0].Info, ASources[0].Video).Scan;
  // Interlaced output is built from one picture per field.
  if (Video.Scan IN [mscTopFieldFirst, mscBottomFieldFirst]) AND (Settings.Deinterlace = mdiOff) then
    Settings.Deinterlace:=mdiFields;
  Output.Video:=Video;
  Settings.Output:=Output;
  Settings.VideoStreamIndex:=-1;
  Settings.AudioStreamIndex:=-1;
  Input:=TMediaReaderSettings.Default;
  Input.Input:=Settings.Input;
  Input.Deinterlace:=Settings.Deinterlace;
  Input.PixelFormat:=mpfNative;
  Joined:=TJoinedReader.Create(ASources, ASlots, Input, ATotal, Rate, Channels, AToken);
  Reader:=Joined;
  try
    Result:=Default(TMediaJoinResult);
    ContinueMediaScope;
    Converted:=TMediaConvert.FromReader(Reader, ADestination, Settings, AProgress, AToken);
    Result.Duration:=Converted.Duration;
    Tracks:=Copy(Converted.Tracks);
    for I:=0 to Length(Tracks) - 1 do
      Tracks[I].SourceIndex:=-1;
    Result.Tracks:=Tracks;
    Result.Positions:=Joined.Positions;
  finally
    Reader.Close;
  end;
end;

function JoinParts(const AParts: Array of TMediaJoinPart; const ADestination: String; const ASettings: TMediaJoinSettings;
  AProgress: TMediaProgressCallback; const AToken: IMediaCancellationToken): TMediaJoinResult;
var
  Sources: TJoinSources;
  Slots: TJoinSlots;
  Inputs: Array of TFFmpegInput;
  Operation: TMediaOperation;
  Chapters: TMediaChapters;
  Fonts, AllFonts: TMediaTrackIndexes;
  Tracks: TMediaConvertedTracks;
  Total: TMediaTime;
  Muxer, Reason: String;
  Started: UInt64;
  Copying: Boolean;
  I, J: Integer;

  function OutputFormat: PAVOutputFormat;
  begin
    Result:=av_guess_format(PAnsiChar(StringToUTF8String(Muxer)), nil, nil);
  end;

  procedure Refuse(const AText: String; APart: Integer);
  begin
    if (Reason = '') AND (AText <> '') then
      Reason:=AText + ': ' + NameOf(Sources[APart].Part.Filename);
  end;

  // Settings that copying would silently ignore.
  procedure RefuseSettings;
  var
    Convert: TMediaAVConvertSettings;
  begin
    Convert:=ASettings.Convert;
    if (Length(Convert.SubtitleFiles) > 0) OR Convert.BurnIn.Enabled then
      Reason:='subtitle files need conversion'
    else
    if (ASettings.Mode = mjmAutomatic) AND ((Length(Convert.VideoFilters) > 0) OR (Length(Convert.AudioFilters) > 0) OR
      ((Convert.Speed <> 0) AND (Convert.Speed <> 1)) OR (Convert.Deinterlace <> mdiOff)) then
      Reason:='filters and speed need conversion';
  end;

  procedure ScanPart(APart: Integer);
  var
    Input: TFFmpegInput;
    Part: TMediaJoinPart;
    Main: PAVStream;
    J: Integer;
  begin
    CheckInterrupted(AToken);
    Part:=AParts[APart];
    RequireOtherDestinations(Part.Filename, ADestination, ASettings.Convert.Output.Network);
    if (Part.Start.Valid AND (Part.Start.Microseconds < 0)) OR (Part.Duration.Valid AND (Part.Duration.Microseconds <= 0)) then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Join', 'A nonnegative start and positive duration are required');
    Sources[APart].Part:=Part;
    // Keep the first file open for comparison, the others one at a time.
    FreeAndNil(Inputs[Ord(APart > 0)]);
    Input:=OpenSource(Part.Filename, ASettings.Convert.Input, Operation);
    Inputs[Ord(APart > 0)]:=Input;
    Sources[APart].Info:=Snapshot(Input.FormatContext);
    Sources[APart].Video:=-1;
    if (APart = 0) OR (Sources[0].Video >= 0) then
      Sources[APart].Video:=TMediaProbe.SelectStream(Sources[APart].Info, mkVideo);
    if (Sources[APart].Video < 0) AND (Sources[0].Video >= 0) then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Join', 'No usable video in ' + Part.Filename);
    Slots.Add(Input, Sources[APart].Info, APart);
    if APart = 0 then
      for J:=0 to Integer(Input.FormatContext.nb_streams) - 1 do
        if FontName(PPtrIdx(Input.FormatContext.streams, J)) <> '' then
        begin
          SetLength(AllFonts, Length(AllFonts) + 1);
          AllFonts[High(AllFonts)]:=J;
        end;
    if (ASettings.Mode = mjmAutomatic) AND Part.Start.Valid AND (Part.Start.Microseconds > 0) AND (Sources[0].Video >= 0) then
      Refuse('an exact start needs conversion', APart);
    if Sources[APart].Video < 0 then
      Exit;
    Main:=PPtrIdx(Input.FormatContext.streams, Sources[APart].Video);
    if APart = 0 then
    begin
      if NOT MuxerHoldsCodec(OutputFormat, Main.codecpar.codec_id) then
        Refuse('the ' + Muxer + ' container does not support the codecs', 0);
      if RefusingMuxer(ASettings.Convert.Output.Network, Ord(Main.codecpar.codec_id)) <> '' then
        Refuse('not every destination supports the codecs', 0);
      Exit;
    end;
    if NOT SameDisplay(FindStream(Sources[0].Info, Sources[0].Video), FindStream(Sources[APart].Info, Sources[APart].Video)) then
      Refuse('the orientations differ', APart);
    Refuse(CodecDifference(PPtrIdx(Inputs[0].FormatContext.streams, Sources[0].Video).codecpar, Main.codecpar), APart);
  end;

  procedure CompareSlots;
  var
    Slot: TJoinSlot;
    I, K: Integer;
  begin
    for I:=0 to Slots.Count - 1 do
    begin
      Slot:=Slots[I];
      if Slot.Kind = mkAudio then
      begin
        // Subtitles may be missing, silence would have to be encoded.
        for K:=0 to Length(Slot.Indexes) - 1 do
          if Slot.Indexes[K] < 0 then
            if I = 0 then
              Refuse('only some files have sound', K)
            else
              Refuse('not every file has every sound track', K);
        if NOT MuxerHoldsCodec(OutputFormat, Slot.Parameters.codec_id) then
          Refuse('the ' + Muxer + ' container does not support the codecs', 0);
        if RefusingMuxer(ASettings.Convert.Output.Network, Ord(Slot.Parameters.codec_id)) <> '' then
          Refuse('not every destination supports the codecs', 0);
      end;
      Refuse(Slot.Difference, Slot.DifferentPart);
      if (Slot.Kind = mkSubtitle) AND ((Slot.Target = AV_CODEC_ID_ASS) OR (Slot.Target = AV_CODEC_ID_SSA)) AND (Muxer = 'matroska') then
        Fonts:=AllFonts;
    end;
  end;

begin
  ASettings.Validate;
  if Length(AParts) = 0 then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Join', 'At least one file is required');
  if ASettings.Convert.BurnIn.Enabled AND (ASettings.Convert.BurnIn.SubtitleFile.Filename = '') then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Join', 'Joining can only burn in a subtitle file, not a track');
  Started:=MediaClock;
  if ASettings.Convert.Output.Network.Enabled then
    Muxer:=OutputMuxer(ADestination, ASettings.Convert.Output.Network)
  else
    Muxer:=ContainerName(ADestination);
  Reason:='';
  RefuseSettings;
  Fonts:=nil;
  AllFonts:=nil;
  Total:=TMediaTime.FromMicroseconds(0);
  SetLength(Sources, Length(AParts));
  SetLength(Inputs, 2);
  Operation:=nil;
  Slots:=TJoinSlots.Create(OutputFormat, ASettings.Convert.AudioTracks, ASettings.Convert.SubtitleTracks, Length(AParts));
  try
    Operation:=TMediaOperation.Create(AToken, ASettings.Convert.Input.TimeoutMilliseconds);
    for I:=0 to High(AParts) do
      ScanPart(I);
    for I:=0 to High(Inputs) do
      FreeAndNil(Inputs[I]);
    Slots.WarnMissing;
    CompareSlots;
    if (ASettings.Mode = mjmCopy) AND (Reason <> '') then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Join', 'Cannot copy, ' + Reason);
    Copying:=(ASettings.Mode <> mjmConvert) AND (Reason = '');
    for I:=0 to High(AParts) do
    begin
      Sources[I].Audio:=-1;
      if Slots.CountOf(mkAudio) > 0 then
        Sources[I].Audio:=Slots.OfKind(mkAudio, 0).Indexes[I];
      if (Sources[I].Video < 0) AND (Sources[I].Audio < 0) then
        raise EFFmpegMediaError.Create(mecUnsupported, 'Join', 'No usable sound for the main track in ' + AParts[I].Filename);
      Sources[I].Length:=ExpectedLength(Sources[I], Slots, I, Copying);
      Sources[I].Begins:=AParts[I].Start;
      // Copying begins at the keyframe before the start, so the part gets longer.
      if (ASettings.Mode = mjmCopy) AND (Sources[I].Video >= 0) AND AParts[I].Start.Valid AND (AParts[I].Start.Microseconds > 0) then
      begin
        Sources[I].Begins:=FindRemuxStart(AParts[I].Filename, AParts[I].Start, Sources[I].Video, ASettings.Convert.Input, AToken);
        if Sources[I].Length.Valid then
          Sources[I].Length:=Sources[I].Length.Add(AParts[I].Start.Subtract(Sources[I].Begins));
      end;
      if Total.Valid then
        if Sources[I].Length.Valid then
          Total:=Total.Add(Sources[I].Length)
        else
          Total:=TMediaTime.Unknown;
    end;
    Chapters:=PlanChapters(Sources, ASettings.Chapters);
    if Copying then
      Result:=CopyTo(Sources, Slots, Fonts, ADestination, Muxer, ASettings, Chapters, Total, AProgress, AToken)
    else
    begin
      if Reason <> '' then
        PostMediaMessage(mmlInfo, 'Converting: ' + Reason);
      Result:=ConvertTo(Sources, Slots, ADestination, Muxer, ASettings, Chapters, Total, AProgress, AToken);
      Result.Reason:=Reason;
    end;
    Tracks:=Copy(Result.Tracks);
    for J:=0 to Length(Slots.Skipped) - 1 do
    begin
      SetLength(Tracks, Length(Tracks) + 1);
      Tracks[High(Tracks)]:=Slots.Skipped[J];
    end;
    Result.Tracks:=Tracks;
  finally
    for I:=0 to High(Inputs) do
      Inputs[I].Free;
    Slots.Free;
    Operation.Free;
  end;
  Result.ElapsedMilliseconds:=MediaClock - Started;
end;

end.
