unit TFFmpeg.Media.Internal.Writer;

interface

uses
  libavcodec,
  libavcodec_codec_par,
  libavcodec_packet,
  libavformat,
  libavutil_rational,
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Writer;

type
  // Further tracks of an open writer. Add them before it starts; it must have
  // started before the first packet. All pointers are borrowed.
  IMediaTrackOutput = interface
    ['{5A0C7E61-6B0D-4E0E-9A55-7C1D3E2B8F04}']
    function GetFormat: PAVOutputFormat;
    function GetStream(AIndex: Integer): PAVStream;
    // Index of the writer's own video or audio track, -1 without one.
    function MainTrack(AKind: TMediaKind): Integer;
    // The container cannot store a late start of AAC sound.
    function NeedsFilledStart: Boolean;
    function AddTrack(AParameters: PAVCodecParameters; const ATimeBase: TAVRational): Integer;
    function AddEncoder(AContext: PAVCodecContext): Integer;
    // Timestamps in the time base given above.
    procedure WriteTrack(APacket: PAVPacket; AIndex: Integer);
  end;

function OpenMediaOutput(const AFilename: String; const ASettings: TMediaWriterSettings;
  const AToken: IMediaCancellationToken): IMediaWriter;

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
  libavutil,
  libavutil_dict,
  libavutil_error,
  TFFmpeg.Output,
  TFFmpeg.Utils,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Transform,
  TFFmpeg.Media.Internal.Chapters,
  TFFmpeg.Media.Internal.Destinations,
  TFFmpeg.Media.Internal.Encoder,
  TFFmpeg.Media.Internal.Files,
  TFFmpeg.Media.Internal.Native,
  TFFmpeg.Media.Internal.Network;

type
  TMediaWriterSession = class(TInterfacedObject, IMediaWriter, IMediaFrameWriter, IMediaTrackOutput)
  private
    FSettings: TMediaWriterSettings;
    FState: TMediaWriterState;
    FOperation: TMediaOperation;
    FFile: TMediaLocalOutput;
    FOutput: TFFmpegOutput;
    FPacer: TMediaPacer;
    FEncoders: Array[0..1] of TMediaEncoderCore;
    FStreamIndexes: Array[0..1] of Integer;
    FEncoderNames: Array[0..1] of String;
    FSoundConverter: IMediaAudioConverter;
    FSoundSamples: Int64;
    FSoundStarted: Boolean;
    FCodecNames: Array[0..1] of String;
    procedure WriteSound(const ASound: IMediaSound);
    procedure ReceiveSound(AFinal: Boolean);
    procedure CheckNative(ACode: Integer; ACategory: TMediaErrorCategory; const AOperation: String);
    procedure ConfigureEncoder(AIndex: Integer);
    procedure WritePacket(AIndex: Integer; APacket: PAVPacket);
    procedure WriteVideoPacket(APacket: PAVPacket);
    procedure WriteAudioPacket(APacket: PAVPacket);
    procedure TagVideo;
    procedure RequireActive(const AOperation: String);
    procedure StartFromEncoder;
    procedure FailWith(AIndex: Integer);
    procedure Cleanup;
    procedure Fail;
  public
    constructor Create(const AFilename: String; const ASettings: TMediaWriterSettings; const AToken: IMediaCancellationToken);
    destructor Destroy; override;
    function GetState: TMediaWriterState;
    function GetVideoEncoderName: String;
    function GetAudioEncoderName: String;
    function GetVideoCodecName: String;
    function GetAudioCodecName: String;
    function GetFormat: PAVOutputFormat;
    function GetStream(AIndex: Integer): PAVStream;
    function MainTrack(AKind: TMediaKind): Integer;
    function NeedsFilledStart: Boolean;
    function AddTrack(AParameters: PAVCodecParameters; const ATimeBase: TAVRational): Integer;
    function AddEncoder(AContext: PAVCodecContext): Integer;
    procedure WriteTrack(APacket: PAVPacket; AIndex: Integer);
    procedure Start;
    procedure SubmitVideo(const AFrame: IMediaVideoFrame);
    procedure SubmitAudio(const ABuffer: IMediaAudioBuffer);
    procedure SubmitSound(const ASound: IMediaSound);
    procedure Finish;
    procedure Abort;
    procedure SubmitVideoAt(const AFrame: IMediaVideoFrame; const ATimestamp, ADuration: TMediaTime);
  end;

constructor TMediaWriterSession.Create(const AFilename: String; const ASettings: TMediaWriterSettings;
  const AToken: IMediaCancellationToken);
var
  Metadata: TMediaMetadata;
  I: Integer;
  Key, Value: UTF8String;
begin
  inherited Create;
  if ((AFilename = '') AND NOT Assigned(ASettings.Network.Destinations)) OR (Pos(#0, AFilename) > 0) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Open writer', 'A local destination filename without NUL is required');
  ASettings.Validate;
  FSettings:=ASettings;
  FOperation:=TMediaOperation.Create(AToken, ASettings.TimeoutMilliseconds);
  FOperation.Check('Open writer');
  FOutput:=TFFmpegOutput.Create;
  // Allocate creates no file. Preflight codecs before reserving the sibling.
  if ASettings.Network.Enabled then
    AllocateDestination(FOutput, ASettings.MuxerName, AFilename, ASettings.Network)
  else
    CheckNative(FOutput.Allocate(ASettings.MuxerName, AFilename), mecUnsupported, 'Select muxer');
  if ASettings.Video.Enabled then
    ConfigureEncoder(0);
  if ASettings.Audio.Enabled then
    ConfigureEncoder(1);
  if Assigned(FEncoders[0]) AND NOT MuxerHoldsCodec(FOutput.FormatContext.oformat, FEncoders[0].Context.codec_id) then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Preflight video container', 'Muxer does not declare support for the selected video codec');
  if Assigned(FEncoders[1]) AND NOT MuxerHoldsCodec(FOutput.FormatContext.oformat, FEncoders[1].Context.codec_id) then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Preflight audio container', 'Muxer does not declare support for the selected audio codec');
  if Assigned(FEncoders[0]) then
    CheckNative(FOutput.AddStream(FEncoders[0].Context, FStreamIndexes[0]), mecUnsupported, 'Preflight video container');
  if Assigned(FEncoders[1]) then
    CheckNative(FOutput.AddStream(FEncoders[1].Context, FStreamIndexes[1]), mecUnsupported, 'Preflight audio container');
  FOperation.Check('Open writer');
  // Reallocate with the reserved sibling, retaining the opened encoders.
  if ASettings.Network.Enabled then
  begin
    AllocateDestination(FOutput, ASettings.MuxerName, AFilename, ASettings.Network);
    FPacer:=ConnectDestination(FOutput, FOperation, AFilename, ASettings.TimeoutMilliseconds, ASettings.Network);
  end else
  begin
    FFile:=TMediaLocalOutput.Create(AFilename, ASettings.Overwrite);
    CheckNative(FOutput.Allocate(ASettings.MuxerName, FFile.Temporary), mecUnsupported, 'Allocate output');
  end;
  if ASettings.Timing = mwtPreserve then
    FOutput.FormatContext.avoid_negative_ts:=AVFMT_AVOID_NEG_TS_DISABLED;
  // The first packets decide how far times are moved to avoid negative ones, so wait
  // for a picture that needs longer than the sound. Live output cannot wait as long.
  FOutput.FormatContext.max_interleave_delta:=10000000;
  if ASettings.Network.Enabled then
    FOutput.FormatContext.max_interleave_delta:=3000000;
  Metadata:=ASettings.Metadata;
  for I:=0 to Length(Metadata) - 1 do
  begin
    Key:=StringToUTF8String(Metadata[I].Key);
    Value:=StringToUTF8String(Metadata[I].Value);
    CheckNative(av_dict_set(@FOutput.FormatContext.metadata, PAnsiChar(Key), PAnsiChar(Value), 0), mecEncode, 'Set output metadata');
  end;
  if Assigned(FEncoders[0]) then
  begin
    CheckNative(FOutput.AddStream(FEncoders[0].Context, FStreamIndexes[0]), mecUnsupported, 'Add video stream');
    TagVideo;
    PPtrIdx(FOutput.FormatContext.streams, FStreamIndexes[0]).disposition:=AV_DISPOSITION_DEFAULT;
  end;
  if Assigned(FEncoders[1]) then
  begin
    CheckNative(FOutput.AddStream(FEncoders[1].Context, FStreamIndexes[1]), mecUnsupported, 'Add audio stream');
    PPtrIdx(FOutput.FormatContext.streams, FStreamIndexes[1]).disposition:=AV_DISPOSITION_DEFAULT;
  end;
  FOperation.Check('Open writer');
end;

destructor TMediaWriterSession.Destroy;
begin
  Cleanup;
  FOperation.Free;
  inherited Destroy;
end;

procedure TMediaWriterSession.Cleanup;
begin
  // Close IO before releasing the interrupt bridge or deleting its sibling.
  FSoundConverter:=nil;
  FreeAndNil(FOutput);
  FreeAndNil(FPacer);
  FreeAndNil(FEncoders[0]);
  FreeAndNil(FEncoders[1]);
  FreeAndNil(FFile);
end;

procedure TMediaWriterSession.Fail;
begin
  FState:=mwsFailed;
  Cleanup;
end;

procedure TMediaWriterSession.CheckNative(ACode: Integer; ACategory: TMediaErrorCategory; const AOperation: String);
begin
  FOperation.Check(AOperation);
  if ACode < 0 then
    raise EFFmpegMediaError.Create(ACategory, AOperation, OutputErrorText(ACode), ACode);
end;

procedure TMediaWriterSession.ConfigureEncoder(AIndex: Integer);
begin
  if AIndex = 0 then
    FEncoders[0]:=TMediaEncoderCore.CreateVideo(FSettings.Video, FSettings.Timing, FOutput.RequiresGlobalHeader, FOperation, WriteVideoPacket)
  else
    FEncoders[1]:=TMediaEncoderCore.CreateAudio(FSettings.Audio, FSettings.Timing, FOutput.RequiresGlobalHeader, FOperation, WriteAudioPacket);
  FEncoders[AIndex].OnStart:=StartFromEncoder;
  FEncoderNames[AIndex]:=FEncoders[AIndex].EncoderName;
  FCodecNames[AIndex]:=FEncoders[AIndex].CodecName;
end;

procedure TMediaWriterSession.WritePacket(AIndex: Integer; APacket: PAVPacket);
begin
  CheckNative(FOutput.WritePacket(APacket, FStreamIndexes[AIndex]), mecInputOutput, 'Write packet');
end;

procedure TMediaWriterSession.WriteVideoPacket(APacket: PAVPacket);
begin
  WritePacket(0, APacket);
end;

procedure TMediaWriterSession.WriteAudioPacket(APacket: PAVPacket);
begin
  WritePacket(1, APacket);
end;

procedure TMediaWriterSession.TagVideo;
const
  HVC1_TAG = Ord('h') OR (Ord('v') SHL 8) OR (Ord('c') SHL 16) OR (Ord('1') SHL 24);
begin
  // Apple players only accept HEVC in MP4/MOV under this sample entry. The
  // global header already keeps parameter sets out of band, as it requires.
  if IsMovieMuxer(FSettings.MuxerName) AND (FEncoders[0].Context.codec_id = AV_CODEC_ID_HEVC) then
    PPtrIdx(FOutput.FormatContext.streams, FStreamIndexes[0]).codecpar.codec_tag.tag:=HVC1_TAG;
end;

procedure TMediaWriterSession.RequireActive(const AOperation: String);
begin
  if NOT (FState IN [mwsConfiguring, mwsWriting]) then
    raise EFFmpegMediaError.Create(mecInvalidState, AOperation, 'Writer has finished, failed or been aborted');
end;

procedure TMediaWriterSession.Start;
begin
  RequireActive('Start writer');
  try
    StartFromEncoder;
  except
    Fail;
    raise;
  end;
end;

// When the first submission starts the writer, the calling encoder still
// has to record a failure. Let SubmitAudio or SubmitVideo release it after
// the call has unwound, just as on a failure while writing a packet.
procedure TMediaWriterSession.StartFromEncoder;
var
  Options: PAVDictionary;
begin
  if FState = mwsWriting then
    Exit;
  FOperation.RestartTimeout;
  Options:=nil;
  try
    FOperation.Check('Start writer');
    MakeOptions(FSettings.Options, Options);
    AddChapters(FOutput.FormatContext, FSettings.Chapters);
    SetMovieClock(FSettings.MuxerName, FOutput.FormatContext, Options);
    CheckNative(FOutput.WriteHeader(Options, FOperation.Interrupt), mecInputOutput, 'Write header');
    RequireConsumed(Options, 'Write header');
    FState:=mwsWriting;
  finally
    av_dict_free(@Options);
  end;
end;

// A validation error leaves the writer usable; anything later ends it.
procedure TMediaWriterSession.FailWith(AIndex: Integer);
begin
  if Assigned(FEncoders[AIndex]) AND FEncoders[AIndex].Failed then
    Fail;
end;

procedure TMediaWriterSession.SubmitVideo(const AFrame: IMediaVideoFrame);
begin
  RequireActive('Submit video');
  if NOT Assigned(FEncoders[0]) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Submit video', 'Video stream and frame are required');
  try
    FEncoders[0].SubmitNextVideo(AFrame);
  except
    FailWith(0);
    raise;
  end;
end;

procedure TMediaWriterSession.SubmitVideoAt(const AFrame: IMediaVideoFrame; const ATimestamp, ADuration: TMediaTime);
begin
  RequireActive('Submit timed video');
  if NOT Assigned(FEncoders[0]) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Submit video', 'Video stream and frame are required');
  try
    FEncoders[0].SubmitVideoAt(AFrame, ATimestamp, ADuration);
  except
    FailWith(0);
    raise;
  end;
end;

procedure TMediaWriterSession.SubmitAudio(const ABuffer: IMediaAudioBuffer);
begin
  RequireActive('Submit audio');
  if FSoundStarted then
    raise EFFmpegMediaError.Create(mecInvalidState, 'Submit audio', 'Cannot mix SubmitSound with SubmitAudio');
  if NOT Assigned(FEncoders[1]) OR NOT Assigned(ABuffer) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Submit audio', 'Audio stream and buffer are required');
  try
    // AAC in MP4 uses its only edit to trim the encoder's delay, so a late start
    // cannot be stored and becomes silence.
    if (FEncoders[1].Context.codec_id = AV_CODEC_ID_AAC) AND NeedsFilledStart then
      FEncoders[1].FillStart(ABuffer);
    FEncoders[1].SubmitAudio(ABuffer);
  except
    FailWith(1);
    raise;
  end;
end;

procedure TMediaWriterSession.WriteSound(const ASound: IMediaSound);
var
  Planes: TMediaSoundPlanes;
begin
  Planes:=ASound.Planes;
  FEncoders[1].SubmitAudioTicks(Planes, FSoundSamples);
  Inc(FSoundSamples, Planes.SampleCount);
end;

procedure TMediaWriterSession.ReceiveSound(AFinal: Boolean);
var
  Sound: IMediaSound;
  Status: TMediaStepStatus;
begin
  repeat
    Status:=FSoundConverter.Receive(Sound);
    if Status = mssOutput then
      WriteSound(Sound);
  until Status <> mssOutput;
  if (Status = mssEnd) <> AFinal then
    raise EFFmpegMediaError.Create(mecEncode, 'Convert sound', 'Unexpected end of sound conversion');
end;

procedure TMediaWriterSession.SubmitSound(const ASound: IMediaSound);
var
  Target: TMediaAudioFormat;
  Settings: TMediaAudioConverterSettings;
begin
  RequireActive('Submit sound');
  if NOT Assigned(FEncoders[1]) OR NOT Assigned(ASound) OR (FSettings.Timing <> mwtGenerate) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Submit sound', 'Sound, audio stream and generated timing are required');
  if NOT FSoundStarted AND FEncoders[1].HasInput then
    raise EFFmpegMediaError.Create(mecInvalidState, 'Submit sound', 'Cannot mix SubmitAudio with SubmitSound');
  Target:=FEncoders[1].DirectInput;
  FSoundStarted:=True;
  try
    if NOT Assigned(FSoundConverter) AND (ASound.SampleRate = Target.SampleRate) AND (ASound.SampleFormat = Target.SampleFormat) AND
      (ASound.Planar = Target.Planar) AND (ASound.ChannelLayout.Channels = Target.ChannelLayout.Channels) AND
      (ASound.ChannelLayout.Name = Target.ChannelLayout.Name) then
    begin
      WriteSound(ASound);
      Exit;
    end;
    // Keep using the converter once started. Even a matching input may be
    // preceded by a delayed tail from the previous format.
    if NOT Assigned(FSoundConverter) then
    begin
      Settings:=TMediaAudioConverterSettings.Create(Target.SampleFormat, Target.SampleRate, Target.ChannelLayout.Channels);
      Settings.Planar:=Target.Planar;
      FSoundConverter:=TMediaTransform.CreateAudio(Settings);
    end;
    if NOT FSoundConverter.Submit(ASound) then
      raise EFFmpegMediaError.Create(mecEncode, 'Submit sound', 'Converter refused input after drain');
    ReceiveSound(False);
  except
    Fail;
    raise;
  end;
end;

procedure TMediaWriterSession.Finish;
begin
  if FState = mwsFinished then
    Exit;
  RequireActive('Finish writer');
  FOperation.RestartTimeout;
  try
    FOperation.Check('Finish writer');
    if Assigned(FSoundConverter) then
    begin
      FSoundConverter.Finish;
      ReceiveSound(True);
    end;
    if (Assigned(FEncoders[0]) AND NOT FEncoders[0].HasInput) OR (Assigned(FEncoders[1]) AND NOT FEncoders[1].HasInput) then
      raise EFFmpegMediaError.Create(mecInvalidState, 'Finish writer', 'Each enabled stream requires at least one submitted sample');
    if Assigned(FEncoders[0]) then
      FEncoders[0].RequireCompletePlan;
    if Assigned(FEncoders[1]) then
      FEncoders[1].Finish;
    if Assigned(FEncoders[0]) then
      FEncoders[0].Finish;
    FinishOutput(FOutput, FPacer, FOperation);
    FOperation.Check('Publish output');
    if Assigned(FFile) then
      FFile.Publish;
    FState:=mwsFinished;
    Cleanup;
  except
    Fail;
    raise;
  end;
end;

procedure TMediaWriterSession.Abort;
begin
  if FState IN [mwsFinished, mwsAborted, mwsFailed] then
    Exit;
  FState:=mwsAborted;
  Cleanup;
end;

function TMediaWriterSession.GetState: TMediaWriterState;
begin
  Result:=FState;
end;

function TMediaWriterSession.GetVideoEncoderName: String;
begin
  Result:=FEncoderNames[0];
end;

function TMediaWriterSession.GetAudioEncoderName: String;
begin
  Result:=FEncoderNames[1];
end;

function TMediaWriterSession.GetVideoCodecName: String;
begin
  Result:=FCodecNames[0];
end;

function TMediaWriterSession.GetAudioCodecName: String;
begin
  Result:=FCodecNames[1];
end;

function TMediaWriterSession.GetFormat: PAVOutputFormat;
begin
  RequireActive('Add track');
  Result:=FOutput.FormatContext.oformat;
end;

function TMediaWriterSession.GetStream(AIndex: Integer): PAVStream;
begin
  RequireActive('Add track');
  Result:=PPtrIdx(FOutput.FormatContext.streams, AIndex);
end;

function TMediaWriterSession.MainTrack(AKind: TMediaKind): Integer;
begin
  Result:=-1;
  if (AKind = mkVideo) AND Assigned(FEncoders[0]) then
    Result:=FStreamIndexes[0];
  if (AKind = mkAudio) AND Assigned(FEncoders[1]) then
    Result:=FStreamIndexes[1];
end;

function TMediaWriterSession.NeedsFilledStart: Boolean;
begin
  Result:=IsMovieMuxer(FSettings.MuxerName) OR HasMovieDestination(FSettings.Network);
end;

function TMediaWriterSession.AddTrack(AParameters: PAVCodecParameters; const ATimeBase: TAVRational): Integer;
var
  NoRate: TAVRational;
begin
  RequireActive('Add track');
  NoRate.num:=0;
  NoRate.den:=1;
  CheckNative(FOutput.AddTrack(AParameters, ATimeBase, NoRate, Result), mecUnsupported, 'Add track');
end;

function TMediaWriterSession.AddEncoder(AContext: PAVCodecContext): Integer;
begin
  RequireActive('Add track');
  CheckNative(FOutput.AddStream(AContext, Result), mecUnsupported, 'Add track');
end;

procedure TMediaWriterSession.WriteTrack(APacket: PAVPacket; AIndex: Integer);
begin
  RequireActive('Write track');
  FOperation.RestartTimeout;
  CheckNative(FOutput.WritePacket(APacket, AIndex), mecInputOutput, 'Write packet');
end;

function OpenMediaOutput(const AFilename: String; const ASettings: TMediaWriterSettings;
  const AToken: IMediaCancellationToken): IMediaWriter;
begin
  Result:=TMediaWriterSession.Create(AFilename, ASettings, AToken);
end;

end.
