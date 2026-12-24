unit TFFmpeg.Media.Internal.JoinTracks;

interface

uses
  libavcodec_codec_id,
  libavcodec_codec_par,
  libavcodec_packet,
  libavformat,
  TFFmpeg.Input,
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Join,
  TFFmpeg.Media.Reader,
  TFFmpeg.Media.Tracks,
  TFFmpeg.Media.Writer,
  TFFmpeg.Media.Internal.Native,
  TFFmpeg.Media.Internal.Subtitles,
  TFFmpeg.Media.Internal.Tracks;

type
  TJoinSource = record
    Part: TMediaJoinPart;
    Info: TMediaInfo;
    // -1 without such a stream.
    Video: Integer;
    // The part's stream in the main sound track.
    Audio: Integer;
    // Where the part really begins in its source.
    Begins: TMediaTime;
    // Expected length in the output.
    Length: TMediaTime;
  end;
  TJoinSources = Array of TJoinSource;

  // One track of the output, made of matching tracks of the parts.
  TJoinSlot = class
  public
    Kind: TMediaKind;
    Language: String;
    // Tracks with another purpose are never mixed: commentary, forced and so on.
    Purpose: Integer;
    // The first track found, which supplies the title and flags.
    Stream: TMediaStreamInfo;
    Disposition: Integer;
    Parameters: PAVCodecParameters;
    // What every part contributes, -1 for nothing.
    Indexes: TMediaTrackIndexes;
    // Subtitles: the codec for this container.
    Target: TAVCodecID;
    // Why the parts cannot simply follow each other; empty if they can.
    Difference: String;
    DifferentPart: Integer;
    destructor Destroy; override;
  end;

  // Collects the selected tracks of all parts. The first sound slot is the main one.
  TJoinSlots = class
  private
    FFormat: PAVOutputFormat;
    FAudio: TMediaTrackSelection;
    FSubtitles: TMediaTrackSelection;
    FParts: Integer;
    FSlots: Array of TJoinSlot;
    FSkipped: TMediaConvertedTracks;
    function GetCount: Integer;
    function GetSlot(AIndex: Integer): TJoinSlot;
    procedure AddKind(AInput: TFFmpegInput; const AInfo: TMediaInfo; APart: Integer; AKind: TMediaKind; const ASelection: TMediaTrackSelection);
    procedure Place(AInput: TFFmpegInput; const AStream: TMediaStreamInfo; APart: Integer; ASlot: TJoinSlot);
    procedure Skip(const AStream: TMediaStreamInfo; const ASelection: TMediaTrackSelection; const AReason: String);
  public
    constructor Create(AFormat: PAVOutputFormat; const AAudio, ASubtitles: TMediaTrackSelection; AParts: Integer);
    destructor Destroy; override;
    procedure Add(AInput: TFFmpegInput; const AInfo: TMediaInfo; APart: Integer);
    procedure WarnMissing;
    function OfKind(AKind: TMediaKind; AIndex: Integer): TJoinSlot;
    function CountOf(AKind: TMediaKind): Integer;
    property Count: Integer read GetCount;
    property Slots[AIndex: Integer]: TJoinSlot read GetSlot; default;
    property Skipped: TMediaConvertedTracks read FSkipped;
  end;

  // How far the main tracks are. Microseconds; the joined file begins at zero.
  TJoinClock = class
  public
    Progress: Int64;
    // Parts that have begun, with their start in the output and the presentation
    // origin of their source, and parts whose end is known.
    Begun: Integer;
    Ended: Integer;
    Starts: Array of Int64;
    Origins: Array of Int64;
    Ends: Array of Int64;
    constructor Create(AParts: Integer);
    function EndKnown(APart: Integer): Boolean;
  end;

// Sound of a further slot as one source, silent where parts lack it. Returns
// mrsTimedOut for sound that the main tracks have not reached yet.
function OpenJoinedSound(const ASources: TJoinSources; ASlot: TJoinSlot; AClock: TJoinClock; const ASettings: TMediaReaderSettings;
  const AToken: IMediaCancellationToken): IMediaReader;
function OpenJoinedSubtitles(const ASources: TJoinSources; ASlot: TJoinSlot; AClock: TJoinClock; const AInput: TMediaInputSettings;
  const AWriter: IMediaWriter; ASpeed: Double; AOperation: TMediaOperation; out AIndex: Integer): TMediaExtraFeed;

// Why two streams cannot follow each other in one track; empty if they can.
function CodecDifference(AFirst, ASecond: PAVCodecParameters): String;

implementation

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  FFTypes,
  libavcodec,
  libavcodec_codec,
  libavcodec_codec_defs,
  libavcodec_codec_desc,
  libavutil,
  libavutil_error,
  libavutil_mathematics,
  libavutil_rational,
  TFFmpeg.Utils,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Events,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Internal.Events,
  TFFmpeg.Media.Internal.Frames,
  TFFmpeg.Media.Internal.Ranges;

type
  TJoinedSound = class(TInterfacedObject, IMediaReader)
  private
    FSources: TJoinSources;
    FIndexes: TMediaTrackIndexes;
    FClock: TJoinClock;
    FSettings: TMediaReaderSettings;
    FToken: IMediaCancellationToken;
    FInfo: TMediaInfo;
    FPart: Integer;
    FOpened: Boolean;
    FReader: IMediaReader;
    FRange: TMediaAudioRange;
    FCount: Int64;
    // Sound of the part and its place in the output, in samples.
    FBuffer: IMediaAudioBuffer;
    FPlace: Int64;
    function Samples(ATime: Int64): Int64;
    procedure OpenPart;
    procedure ClosePart;
    procedure Fill;
    function Silence(ACount: Integer): IMediaSample;
    function Take(ALimit: Int64): IMediaSample;
  public
    constructor Create(const ASources: TJoinSources; ASlot: TJoinSlot; AClock: TJoinClock; const ASettings: TMediaReaderSettings;
      const AToken: IMediaCancellationToken);
    function GetInfo: TMediaInfo;
    function GetPresentationOrigin: TMediaTime;
    function ReadSample(out ASample: IMediaSample): TMediaReadStatus;
    procedure Seek(const APosition: TMediaTime);
    procedure Close;
  end;

  TJoinedSubtitles = class(TMediaExtraFeed)
  private
    FSources: TJoinSources;
    FSlot: TJoinSlot;
    FClock: TJoinClock;
    FSettings: TMediaInputSettings;
    FSpeed: Double;
    FOperation: TMediaOperation;
    FOutput: TMediaExtraOutput;
    FPart: Integer;
    FInput: TFFmpegInput;
    FTrack: TMediaSubtitleTrack;
    FMap: TMediaTimeMap;
    FPacket: PAVPacket;
    FHeld: Boolean;
    FEnded: Boolean;
    FLast: Int64;
    procedure OpenPart;
    procedure ClosePart;
    procedure ReadPacket;
    function PacketTime: Int64;
    function Ready: Boolean;
  public
    constructor Create(const ASources: TJoinSources; ASlot: TJoinSlot; AClock: TJoinClock; const AInput: TMediaInputSettings;
      const AWriter: IMediaWriter; ASpeed: Double; AOperation: TMediaOperation);
    destructor Destroy; override;
    procedure Advance(ATime: Int64); override;
    function NextTime: Int64; override;
    procedure Finish; override;
  end;

function CodecDifference(AFirst, ASecond: PAVCodecParameters): String;
begin
  Result:='';
  if AFirst.codec_id <> ASecond.codec_id then
    Exit('the codecs differ');
  if AFirst.codec_type = AVMEDIA_TYPE_VIDEO then
  begin
    if (AFirst.width <> ASecond.width) OR (AFirst.height <> ASecond.height) then
      Exit('the picture sizes differ');
    if AFirst.format <> ASecond.format then
      Exit('the pixel formats differ');
    if (av_cmp_q(AFirst.sample_aspect_ratio, ASecond.sample_aspect_ratio) <> 0) OR (AFirst.color_space <> ASecond.color_space) OR
      (AFirst.color_range <> ASecond.color_range) OR (AFirst.color_trc <> ASecond.color_trc) OR
      (AFirst.color_primaries <> ASecond.color_primaries) then
      Exit('the pixel shapes or colors differ');
  end;
  if (AFirst.codec_type = AVMEDIA_TYPE_AUDIO) AND ((AFirst.sample_rate <> ASecond.sample_rate) OR
    (AFirst.ch_layout.nb_channels <> ASecond.ch_layout.nb_channels)) then
    Exit('the sound formats differ');
  // MPEG-2 repeats its headers in the stream, so they may change there. MP4
  // subtitles have a default style, but every text states its own.
  if (AFirst.codec_id = AV_CODEC_ID_MPEG2VIDEO) OR (AFirst.codec_id = AV_CODEC_ID_MOV_TEXT) then
    Exit;
  if (AFirst.extradata_size <> ASecond.extradata_size) OR ((AFirst.extradata_size > 0) AND
    NOT CompareMem(AFirst.extradata, ASecond.extradata, AFirst.extradata_size)) then
    if AFirst.codec_type = AVMEDIA_TYPE_SUBTITLE then
      Exit('the subtitle styles differ')
    else
      Exit('the encoder settings differ');
end;

function IsText(ACodec: TAVCodecID): Boolean;
var
  Descriptor: PAVCodecDescriptor;
begin
  Descriptor:=avcodec_descriptor_get(ACodec);
  Result:=Assigned(Descriptor) AND ((Descriptor.props AND AV_CODEC_PROP_TEXT_SUB) <> 0);
end;

function KnownLanguage(const ALanguage: String): Boolean;
begin
  Result:=NOT SameLanguage(ALanguage, 'und');
end;

destructor TJoinSlot.Destroy;
begin
  avcodec_parameters_free(@Parameters);
  inherited Destroy;
end;

constructor TJoinSlots.Create(AFormat: PAVOutputFormat; const AAudio, ASubtitles: TMediaTrackSelection; AParts: Integer);
begin
  inherited Create;
  FFormat:=AFormat;
  FAudio:=AAudio;
  FSubtitles:=ASubtitles;
  FParts:=AParts;
end;

destructor TJoinSlots.Destroy;
var
  I: Integer;
begin
  for I:=0 to Length(FSlots) - 1 do
    FSlots[I].Free;
  inherited Destroy;
end;

function TJoinSlots.GetCount: Integer;
begin
  Result:=Length(FSlots);
end;

function TJoinSlots.GetSlot(AIndex: Integer): TJoinSlot;
begin
  Result:=FSlots[AIndex];
end;

function TJoinSlots.CountOf(AKind: TMediaKind): Integer;
var
  I: Integer;
begin
  Result:=0;
  for I:=0 to Length(FSlots) - 1 do
    Inc(Result, Ord(FSlots[I].Kind = AKind));
end;

function TJoinSlots.OfKind(AKind: TMediaKind; AIndex: Integer): TJoinSlot;
var
  I: Integer;
begin
  Result:=nil;
  for I:=0 to Length(FSlots) - 1 do
    if FSlots[I].Kind = AKind then
    begin
      if AIndex = 0 then
        Exit(FSlots[I]);
      Dec(AIndex);
    end;
end;

procedure TJoinSlots.Skip(const AStream: TMediaStreamInfo; const ASelection: TMediaTrackSelection; const AReason: String);
var
  Track: TMediaConvertedTrack;
begin
  if ASelection.Choice = mtcStreams then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Select tracks', 'Cannot keep stream ' + IntToStr(AStream.Index) + ': ' + AReason);
  PostMediaMessage(mmlWarning, 'Left out stream ' + IntToStr(AStream.Index) + ': ' + AReason);
  Track:=Default(TMediaConvertedTrack);
  Track.Kind:=AStream.Kind;
  Track.Action:=mtaSkipped;
  Track.SourceIndex:=-1;
  Track.OutputIndex:=-1;
  Track.CodecName:=AStream.CodecName;
  Track.Language:=AStream.Language;
  Track.Reason:=AReason;
  SetLength(FSkipped, Length(FSkipped) + 1);
  FSkipped[High(FSkipped)]:=Track;
end;

procedure TJoinSlots.Place(AInput: TFFmpegInput; const AStream: TMediaStreamInfo; APart: Integer; ASlot: TJoinSlot);
var
  Native: PAVStream;
  Reason, Difference: String;
  Text: TAVCodecID;
  I: Integer;
begin
  Native:=PPtrIdx(AInput.FormatContext.streams, AStream.Index);
  if NOT Assigned(ASlot) then
  begin
    ASlot:=TJoinSlot.Create;
    SetLength(FSlots, Length(FSlots) + 1);
    FSlots[High(FSlots)]:=ASlot;
    ASlot.Kind:=AStream.Kind;
    ASlot.Stream:=AStream;
    ASlot.Disposition:=Native.disposition;
    ASlot.Parameters:=avcodec_parameters_alloc;
    if NOT Assigned(ASlot.Parameters) OR (avcodec_parameters_copy(ASlot.Parameters, Native.codecpar) < 0) then
      raise EFFmpegMediaError.Create(mecInputOutput, 'Join', 'Cannot keep stream parameters');
    SetLength(ASlot.Indexes, FParts);
    for I:=0 to FParts - 1 do
      ASlot.Indexes[I]:=-1;
    if AStream.Kind = mkSubtitle then
      ASlot.Target:=TMediaSubtitleTrack.TargetCodec(Native, FFormat, Reason);
    if (AStream.Kind = mkSubtitle) AND (ASlot.Target <> Native.codecpar.codec_id) then
    begin
      ASlot.Difference:='the container needs other subtitles';
      ASlot.DifferentPart:=APart;
    end;
  end else
  begin
    Difference:=CodecDifference(ASlot.Parameters, Native.codecpar);
    if (ASlot.Difference = '') AND (Difference <> '') then
    begin
      ASlot.Difference:=Difference;
      ASlot.DifferentPart:=APart;
    end;
    // Different texts meet in a common format. This also gives up ASS styles,
    // of which a track can only hold one set.
    if (AStream.Kind = mkSubtitle) AND (Difference <> '') then
    begin
      Text:=TMediaSubtitleTrack.TextCodec(FFormat);
      if (ASlot.Target <> Text) AND (ASlot.Target = AV_CODEC_ID_ASS) then
        PostMediaMessage(mmlWarning, 'Subtitles with different styles are joined as plain text');
      ASlot.Target:=Text;
    end;
  end;
  if NOT KnownLanguage(ASlot.Language) then
    ASlot.Language:=AStream.Language;
  ASlot.Indexes[APart]:=AStream.Index;
end;

procedure TJoinSlots.AddKind(AInput: TFFmpegInput; const AInfo: TMediaInfo; APart: Integer; AKind: TMediaKind; const ASelection: TMediaTrackSelection);
const
  PURPOSES = AV_DISPOSITION_COMMENT OR AV_DISPOSITION_VISUAL_IMPAIRED OR AV_DISPOSITION_FORCED;
var
  Streams: TMediaStreams;
  Tracks: Array of TMediaStreamInfo;
  Listed: TMediaTrackIndexes;
  Reason: String;
  Main, I, Pass: Integer;
  Slot: TJoinSlot;

  function Native(AIndex: Integer): PAVStream;
  begin
    Result:=PPtrIdx(AInput.FormatContext.streams, AIndex);
  end;

  procedure Consider(const AStream: TMediaStreamInfo);
  begin
    if (AKind = mkAudio) AND NOT AStream.DecoderAvailable then
      Skip(AStream, ASelection, 'there is no decoder for ' + AStream.CodecName)
    else
    if (AKind = mkSubtitle) AND (TMediaSubtitleTrack.TargetCodec(Native(AStream.Index), FFormat, Reason) = AV_CODEC_ID_NONE) then
      Skip(AStream, ASelection, Reason)
    else
    begin
      SetLength(Tracks, Length(Tracks) + 1);
      Tracks[High(Tracks)]:=AStream;
    end;
  end;

  // Picture subtitles only continue the same kind with the same palette.
  function SameForm(const AStream: TMediaStreamInfo; ASlot: TJoinSlot): Boolean;
  begin
    Result:=(AKind <> mkSubtitle) OR (IsText(Native(AStream.Index).codecpar.codec_id) AND IsText(ASlot.Parameters.codec_id)) OR
      (CodecDifference(ASlot.Parameters, Native(AStream.Index).codecpar) = '');
  end;

  function Find(const AStream: TMediaStreamInfo; AExact: Boolean): TJoinSlot;
  var
    J: Integer;
    Fits: Boolean;
  begin
    Result:=nil;
    for J:=0 to Length(FSlots) - 1 do
      if (FSlots[J].Kind = AKind) AND (FSlots[J].Indexes[APart] < 0) AND
        (FSlots[J].Purpose = (Native(AStream.Index).disposition AND PURPOSES)) AND SameForm(AStream, FSlots[J]) then
      begin
        Fits:=SameLanguage(AStream.Language, FSlots[J].Language);
        // A missing language may be any.
        if NOT AExact then
          Fits:=NOT KnownLanguage(AStream.Language) OR NOT KnownLanguage(FSlots[J].Language);
        if Fits then
          Exit(FSlots[J]);
      end;
  end;

  procedure PlaceNew(const AStream: TMediaStreamInfo; ASlot: TJoinSlot);
  begin
    Place(AInput, AStream, APart, ASlot);
    if NOT Assigned(ASlot) then
      FSlots[High(FSlots)].Purpose:=Native(AStream.Index).disposition AND PURPOSES;
  end;

begin
  Streams:=AInfo.Streams;
  Tracks:=nil;
  Main:=-1;
  if AKind = mkAudio then
    Main:=TMediaProbe.SelectStream(AInfo, mkAudio);
  if ASelection.Choice = mtcNone then
  begin
    // Only the default sound, whatever it is.
    if Main >= 0 then
      Place(AInput, Streams[Main], APart, OfKind(mkAudio, 0));
    Exit;
  end;
  if ASelection.Choice = mtcStreams then
  begin
    // Every position of the list is a track.
    Listed:=ASelection.StreamIndexes;
    for I:=0 to Length(Listed) - 1 do
    begin
      Slot:=OfKind(AKind, I);
      Tracks:=nil;
      if Listed[I] < Length(Streams) then
        if Streams[Listed[I]].Kind = AKind then
          Consider(Streams[Listed[I]]);
      if Length(Tracks) = 0 then
      begin
        if NOT Assigned(Slot) then
          raise EFFmpegMediaError.Create(mecInvalidSettings, 'Select tracks', 'The first file has no such track: ' + IntToStr(Listed[I]));
        Continue;
      end;
      if Assigned(Slot) AND NOT SameForm(Tracks[0], Slot) then
        raise EFFmpegMediaError.Create(mecUnsupported, 'Select tracks', 'Subtitles stored as pictures and text cannot share track ' + IntToStr(Listed[I]));
      Place(AInput, Tracks[0], APart, Slot);
    end;
    Exit;
  end;
  // The default sound leads, so that it becomes the main track.
  if Main >= 0 then
    if ASelection.Matches(Streams[Main]) then
      Consider(Streams[Main]);
  for I:=0 to Length(Streams) - 1 do
    if (Streams[I].Kind = AKind) AND (I <> Main) AND ASelection.Matches(Streams[I]) then
      Consider(Streams[I]);
  // Rather the default sound in another language than none.
  if (AKind = mkAudio) AND (Length(Tracks) = 0) AND (Main >= 0) AND (CountOf(mkAudio) = 0) then
  begin
    PostMediaMessage(mmlWarning, 'No sound track has a requested language');
    Consider(Streams[Main]);
  end;
  for Pass:=0 to 2 do
    for I:=0 to Length(Tracks) - 1 do
      if Tracks[I].Index >= 0 then
      begin
        Slot:=nil;
        if Pass < 2 then
          Slot:=Find(Tracks[I], Pass = 0);
        if NOT Assigned(Slot) AND (Pass < 2) then
          Continue;
        PlaceNew(Tracks[I], Slot);
        Tracks[I].Index:=-1;
      end;
end;

procedure TJoinSlots.Add(AInput: TFFmpegInput; const AInfo: TMediaInfo; APart: Integer);
begin
  AddKind(AInput, AInfo, APart, mkAudio, FAudio);
  if FSubtitles.Choice <> mtcNone then
    AddKind(AInput, AInfo, APart, mkSubtitle, FSubtitles);
end;

procedure TJoinSlots.WarnMissing;
begin
  if (FSubtitles.Choice = mtcLanguages) AND (CountOf(mkSubtitle) = 0) then
    PostMediaMessage(mmlWarning, 'No subtitle track has a requested language');
end;

constructor TJoinClock.Create(AParts: Integer);
begin
  inherited Create;
  SetLength(Starts, AParts);
  SetLength(Origins, AParts);
  SetLength(Ends, AParts);
end;

function TJoinClock.EndKnown(APart: Integer): Boolean;
begin
  Result:=APart < Ended;
end;

constructor TJoinedSound.Create(const ASources: TJoinSources; ASlot: TJoinSlot; AClock: TJoinClock; const ASettings: TMediaReaderSettings;
  const AToken: IMediaCancellationToken);
var
  Streams: TMediaStreams;
begin
  inherited Create;
  FSources:=ASources;
  FIndexes:=ASlot.Indexes;
  FClock:=AClock;
  FSettings:=ASettings;
  FToken:=AToken;
  FInfo:=Default(TMediaInfo);
  FInfo.StartTime:=TMediaTime.FromMicroseconds(0);
  SetLength(Streams, 1);
  Streams[0]:=ASlot.Stream;
  Streams[0].StartTime:=TMediaTime.FromMicroseconds(0);
  Streams[0].Duration:=TMediaTime.Unknown;
  FInfo.Streams:=Streams;
end;

function TJoinedSound.GetInfo: TMediaInfo;
begin
  Result:=FInfo;
end;

function TJoinedSound.GetPresentationOrigin: TMediaTime;
begin
  Result:=TMediaTime.FromMicroseconds(0);
end;

procedure TJoinedSound.Seek(const APosition: TMediaTime);
begin
  raise EFFmpegMediaError.Create(mecUnsupported, 'Seek reader', 'Joined files are read once from the beginning');
end;

procedure TJoinedSound.Close;
begin
  FBuffer:=nil;
  if Assigned(FReader) then
    FReader.Close;
  FReader:=nil;
  FPart:=Length(FSources);
end;

function TJoinedSound.Samples(ATime: Int64): Int64;
begin
  Result:=ATime DIV 1000000 * FSettings.SampleRate + (ATime MOD 1000000 * FSettings.SampleRate + 500000) DIV 1000000;
end;

procedure TJoinedSound.OpenPart;
var
  Settings: TMediaReaderSettings;
  Start: TMediaTime;
begin
  FOpened:=True;
  if FIndexes[FPart] < 0 then
    Exit;
  Settings:=FSettings;
  Settings.VideoStreamIndex:=-2;
  Settings.AudioStreamIndex:=FIndexes[FPart];
  FReader:=TMediaReader.OpenFile(FSources[FPart].Part.Filename, Settings, FToken);
  // From the common beginning of the main tracks, not of this one.
  Start:=TMediaTime.FromMicroseconds(FClock.Origins[FPart]).Subtract(FReader.PresentationOrigin);
  if FSources[FPart].Part.Start.Valid AND (FSources[FPart].Part.Start.Microseconds > 0) then
  begin
    Start:=Start.Add(FSources[FPart].Part.Start);
    if FReader.Info.Duration.Valid AND (Start.Compare(FReader.Info.Duration) >= 0) then
    begin
      FReader.Close;
      FReader:=nil;
      Exit;
    end;
    SeekRange(FReader, Start, False, True, 'Join');
  end;
  FRange.Open(Start, FSources[FPart].Part.Duration, FSettings.SampleRate);
end;

procedure TJoinedSound.ClosePart;
begin
  FBuffer:=nil;
  if Assigned(FReader) then
    FReader.Close;
  FReader:=nil;
  FOpened:=False;
  Inc(FPart);
end;

procedure TJoinedSound.Fill;
var
  Sample: IMediaSample;
begin
  while NOT Assigned(FBuffer) AND Assigned(FReader) do
  begin
    case FReader.ReadSample(Sample) of
      mrsSample:
        FBuffer:=FRange.Clip(Sample AS IMediaAudioBuffer);
      mrsCancelled: raise EMediaCancelled.Create('Join');
      mrsTimedOut: raise EMediaTimedOut.Create('Join');
    else
      FReader.Close;
      FReader:=nil;
      Exit;
    end;
    if Assigned(FBuffer) then
    begin
      FPlace:=Samples(FClock.Starts[FPart] + FBuffer.Timestamp.Microseconds);
      // Joints are rounded twice; do not repair a sample with silence.
      if Abs(FPlace - FCount) <= 1 then
        FPlace:=FCount;
      if FPlace + FBuffer.SampleCount <= FCount then
        FBuffer:=nil;
    end else
    if FRange.Done then
    begin
      FReader.Close;
      FReader:=nil;
    end;
  end;
end;

function TJoinedSound.Silence(ACount: Integer): IMediaSample;
var
  Bytes: TBytes;
  Layout: TMediaChannelLayout;
begin
  Layout:=TMediaChannelLayout.Stereo;
  if FSettings.Channels = 1 then
    Layout:=TMediaChannelLayout.Mono;
  SetLength(Bytes, ACount * FSettings.Channels * 2);
  Result:=CreateAudioCopy(Bytes, ACount, FSettings.SampleRate, msfS16, Layout,
    TMediaTime.FromTicks(FCount, TMediaRate.Create(1, FSettings.SampleRate)), 0, False);
  Inc(FCount, ACount);
end;

function TJoinedSound.Take(ALimit: Int64): IMediaSample;
var
  Bytes: TBytes;
  Block, Skip, Count: Integer;
begin
  Skip:=FCount - FPlace;
  Count:=FBuffer.SampleCount - Skip;
  if Count > ALimit - FCount then
    Count:=ALimit - FCount;
  Bytes:=FBuffer.CopyBytes;
  Block:=Length(Bytes) DIV FBuffer.SampleCount;
  Result:=CreateAudioCopy(Copy(Bytes, Skip * Block, Count * Block), Count, FSettings.SampleRate, FBuffer.SampleFormat, FBuffer.ChannelLayout,
    TMediaTime.FromTicks(FCount, TMediaRate.Create(1, FSettings.SampleRate)), 0, False);
  Inc(FCount, Count);
  if FCount >= FPlace + FBuffer.SampleCount then
    FBuffer:=nil;
end;

function TJoinedSound.ReadSample(out ASample: IMediaSample): TMediaReadStatus;
var
  Limit, Quiet: Int64;
begin
  ASample:=nil;
  Result:=mrsSample;
  while True do
  begin
    if FPart >= Length(FSources) then
      Exit(mrsEndOfInput);
    if FClock.Begun <= FPart then
      if FClock.Ended >= Length(FSources) then
        Exit(mrsEndOfInput)
      else
        Exit(mrsTimedOut);
    if NOT FOpened then
      OpenPart;
    if FClock.EndKnown(FPart) then
      Limit:=Samples(FClock.Ends[FPart])
    else
      Limit:=Samples(FClock.Progress);
    if FCount >= Limit then
    begin
      if NOT FClock.EndKnown(FPart) then
        Exit(mrsTimedOut);
      ClosePart;
      Continue;
    end;
    Fill;
    Quiet:=Limit - FCount;
    if Assigned(FBuffer) then
    begin
      if FPlace <= FCount then
      begin
        ASample:=Take(Limit);
        Exit;
      end;
      if FPlace - FCount < Quiet then
        Quiet:=FPlace - FCount;
    end;
    if Quiet > FSettings.SampleRate then
      Quiet:=FSettings.SampleRate;
    ASample:=Silence(Quiet);
    Exit;
  end;
end;

function OpenJoinedSound(const ASources: TJoinSources; ASlot: TJoinSlot; AClock: TJoinClock; const ASettings: TMediaReaderSettings;
  const AToken: IMediaCancellationToken): IMediaReader;
begin
  Result:=TJoinedSound.Create(ASources, ASlot, AClock, ASettings, AToken);
end;

constructor TJoinedSubtitles.Create(const ASources: TJoinSources; ASlot: TJoinSlot; AClock: TJoinClock; const AInput: TMediaInputSettings;
  const AWriter: IMediaWriter; ASpeed: Double; AOperation: TMediaOperation);
var
  Input: TFFmpegInput;
  Track: TMediaSubtitleTrack;
  First: Integer;
begin
  inherited Create;
  FSources:=ASources;
  FSlot:=ASlot;
  FClock:=AClock;
  FSettings:=AInput;
  FSpeed:=ASpeed;
  FOperation:=AOperation;
  FLast:=0;
  FPacket:=av_packet_alloc;
  if NOT Assigned(FPacket) then
    raise EFFmpegMediaError.Create(mecInputOutput, 'Join subtitles', 'Cannot allocate packet');
  FOutput:=TMediaExtraOutput.Create(AWriter);
  // The container wants the format before the first part is reached.
  First:=0;
  while FSlot.Indexes[First] < 0 do
    Inc(First);
  Track:=nil;
  Input:=OpenSubtitleSource(FSources[First].Part.Filename, False, FSettings, FOperation);
  try
    if FSlot.Indexes[First] >= Integer(Input.FormatContext.nb_streams) then
      raise EFFmpegMediaError.Create(mecInputOutput, 'Join subtitles', 'Source changed while joining: ' + FSources[First].Part.Filename);
    Track:=TMediaSubtitleTrack.Create(PPtrIdx(Input.FormatContext.streams, FSlot.Indexes[First]), FSlot.Target, FOutput.Tracks.GetFormat,
      Default(TMediaTimeMap), FOutput.Write);
    FOutput.Index:=FOutput.Tracks.AddTrack(Track.Parameters, TMediaSubtitleTrack.TimeBase);
  finally
    Track.Free;
    Input.Free;
  end;
end;

destructor TJoinedSubtitles.Destroy;
begin
  FTrack.Free;
  FInput.Free;
  FOutput.Free;
  av_packet_free(@FPacket);
  inherited Destroy;
end;

procedure TJoinedSubtitles.OpenPart;
var
  I, Index: Integer;
begin
  Index:=FSlot.Indexes[FPart];
  FEnded:=Index < 0;
  if FEnded then
    Exit;
  FInput:=OpenSubtitleSource(FSources[FPart].Part.Filename, False, FSettings, FOperation);
  if Index >= Integer(FInput.FormatContext.nb_streams) then
    raise EFFmpegMediaError.Create(mecInputOutput, 'Join subtitles', 'Source changed while joining: ' + FSources[FPart].Part.Filename);
  // The expected length cuts texts that outlast their part.
  FMap:=TMediaTimeMap.Create(FClock.Origins[FPart], FSources[FPart].Part.Start, FSources[FPart].Length, FSpeed);
  FMap.Base:=FClock.Starts[FPart];
  if FClock.EndKnown(FPart) then
    FMap.Length:=FClock.Ends[FPart] - FMap.Base;
  FTrack:=TMediaSubtitleTrack.Create(PPtrIdx(FInput.FormatContext.streams, Index), FSlot.Target, FOutput.Tracks.GetFormat, FMap, FOutput.Write);
  FTrack.LastTime:=FLast;
  for I:=0 to Integer(FInput.FormatContext.nb_streams) - 1 do
    if I <> Index then
      PPtrIdx(FInput.FormatContext.streams, I).discard:=AVDISCARD_ALL;
  SeekSubtitles(FInput, FMap);
end;

procedure TJoinedSubtitles.ClosePart;
begin
  if FHeld then
    av_packet_unref(FPacket);
  FHeld:=False;
  if Assigned(FTrack) then
  begin
    FTrack.Finish;
    FLast:=FTrack.LastTime;
  end;
  FreeAndNil(FTrack);
  FreeAndNil(FInput);
  FEnded:=False;
  Inc(FPart);
end;

procedure TJoinedSubtitles.ReadPacket;
var
  Code: Integer;
begin
  while NOT FHeld AND NOT FEnded do
  begin
    FOperation.RestartTimeout;
    Code:=FInput.ReadPacket(FPacket);
    FOperation.Check('Join subtitles');
    if Code = AVERROR_EAGAIN then
      Continue;
    if Code = AVERROR_EOF then
      FEnded:=True
    else
    if Code < 0 then
      raise EFFmpegMediaError.Create(mecInputOutput, 'Join subtitles', FFmpegErrorText(Code), Code)
    else
      FHeld:=FPacket.stream_index = FSlot.Indexes[FPart];
    if NOT FHeld then
      av_packet_unref(FPacket)
    else
    if PacketTime >= FMap.Finish then
    begin
      FEnded:=True;
      FHeld:=False;
      av_packet_unref(FPacket);
    end;
  end;
end;

// In the output.
function TJoinedSubtitles.PacketTime: Int64;
var
  Microseconds: TAVRational;
begin
  if FPacket.pts = AV_NOPTS_VALUE then
    Exit(0);
  Microseconds.num:=1;
  Microseconds.den:=1000000;
  Result:=FMap.Time(av_rescale_q(FPacket.pts, PPtrIdx(FInput.FormatContext.streams, FPacket.stream_index).time_base, Microseconds));
end;

// Holds the next packet if there is one that the main tracks have reached.
function TJoinedSubtitles.Ready: Boolean;
begin
  Result:=False;
  while FPart < Length(FSources) do
  begin
    if FClock.Begun <= FPart then
      Exit;
    if NOT Assigned(FInput) AND NOT FEnded then
      OpenPart;
    ReadPacket;
    if FHeld then
    begin
      if NOT FClock.EndKnown(FPart) then
        Exit(PacketTime <= Round(FClock.Progress / FSpeed));
      if PacketTime < Round(FClock.Ends[FPart] / FSpeed) then
        Exit(True);
    end else
    if NOT FClock.EndKnown(FPart) then
      Exit;
    ClosePart;
  end;
end;

procedure TJoinedSubtitles.Advance(ATime: Int64);
begin
  while Ready AND (PacketTime <= ATime) do
  begin
    FTrack.Submit(FPacket);
    av_packet_unref(FPacket);
    FHeld:=False;
  end;
  if Assigned(FTrack) then
    if FHeld then
      FTrack.Release(PacketTime)
    else
    if FEnded then
      FTrack.Release(High(Int64));
end;

function TJoinedSubtitles.NextTime: Int64;
begin
  Result:=High(Int64);
  if Ready then
    Result:=PacketTime;
end;

procedure TJoinedSubtitles.Finish;
begin
  if Assigned(FTrack) then
    FTrack.Finish;
end;

function OpenJoinedSubtitles(const ASources: TJoinSources; ASlot: TJoinSlot; AClock: TJoinClock; const AInput: TMediaInputSettings;
  const AWriter: IMediaWriter; ASpeed: Double; AOperation: TMediaOperation; out AIndex: Integer): TMediaExtraFeed;
var
  Feed: TJoinedSubtitles;
begin
  Feed:=TJoinedSubtitles.Create(ASources, ASlot, AClock, AInput, AWriter, ASpeed, AOperation);
  AIndex:=Feed.FOutput.Index;
  Result:=Feed;
end;

end.
