unit TFFmpeg.Media.Internal.Destinations;

interface

uses
  TFFmpeg.Output,
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Network,
  TFFmpeg.Media.Internal.Native,
  TFFmpeg.Media.Internal.Network;

type
  // The sending side of a public destination list.
  IMediaDestinationReport = interface
    ['{0D8E0A52-3C0F-4C6A-8B0B-6B1D0B7C4F11}']
    // A list serves one output at a time.
    procedure Claim;
    procedure Release;
    procedure SetState(AIndex: Integer; AState: TMediaDestinationState; const AErrorText: String = '');
  end;

function CreateDestinations(const AItems: Array of TMediaDestination): IMediaDestinations;

// The container that decides which tracks and codecs suit the output.
function OutputMuxer(const AAddress: String; const ASettings: TMediaNetworkSettings): String;
// The first container among several destinations that cannot hold a codec.
function RefusingMuxer(const ASettings: TMediaNetworkSettings; ACodec: Integer): String;
// Whether a destination is an MP4 or MOV file.
function HasMovieDestination(const ASettings: TMediaNetworkSettings): Boolean;
procedure RequireOtherDestinations(const ASource, ADestination: String; const ASettings: TMediaNetworkSettings);

// Prepare the output for one address or for all destinations, then connect it.
procedure AllocateDestination(AOutput: TFFmpegOutput; const AMuxerName, AAddress: String; const ASettings: TMediaNetworkSettings);
// Caller frees the result after the output.
function ConnectDestination(AOutput: TFFmpegOutput; AOperation: TMediaOperation; const AAddress: String; ATimeoutMilliseconds: Cardinal;
  const ASettings: TMediaNetworkSettings): TMediaPacer;

implementation

uses
{$IFDEF FPC}
  SysUtils,
  Classes,
  SyncObjs,
{$ELSE}
  System.SysUtils,
  System.Classes,
  System.SyncObjs,
{$ENDIF}
  FFTypes,
  libavcodec_codec_id,
  libavcodec_packet,
  libavformat,
  libavutil,
  libavutil_dict,
  libavutil_error,
  TFFmpeg.Utils,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Events,
  TFFmpeg.Media.Internal.Encoder,
  TFFmpeg.Media.Internal.Events,
  TFFmpeg.Media.Internal.Files,
  TFFmpeg.Media.Internal.Packets;

const
  QUEUE_BYTES = 33554432;
  QUEUE_MILLISECONDS = 15000;
  POLL_MILLISECONDS = 5;
  // Once the first address answers, the others get this long to answer as well.
  START_MILLISECONDS = 2000;
  FINISH_MILLISECONDS = 15000;

type
  TDestinationList = class(TInterfacedObject, IMediaDestinations, IMediaDestinationReport)
  private
    FLock: TCriticalSection;
    FItems: Array of TMediaDestination;
    FStates: Array of TMediaDestinationState;
    FErrors: TMediaStrings;
    FClaimed: Boolean;
    procedure CheckIndex(AIndex: Integer);
  public
    constructor Create(const AItems: Array of TMediaDestination);
    destructor Destroy; override;
    function GetCount: Integer;
    function GetItem(AIndex: Integer): TMediaDestination;
    function GetState(AIndex: Integer): TMediaDestinationState;
    function GetErrorText(AIndex: Integer): String;
    procedure Claim;
    procedure Release;
    procedure SetState(AIndex: Integer; AState: TMediaDestinationState; const AErrorText: String = '');
  end;

  PQueuedPacket = ^TQueuedPacket;
  TQueuedPacket = record
    Next: PQueuedPacket;
    Packet: PAVPacket;
    StreamIndex: Integer;
    Clock: UInt64;
  end;

  TDestinationSplitter = class;

  // Writes one destination on its own thread, so that none can hold up another.
  TDestinationBranch = class(TThread)
  private
    FOwner: TDestinationSplitter;
    FIndex: Integer;
    FItem: TMediaDestination;
    FMuxer: String;
    FSource: IMediaCancellationSource;
    FOperation: TMediaOperation;
    FOutput: TFFmpegOutput;
    FPacer: TMediaPacer;
    FFile: TMediaLocalOutput;
    FOptions: PAVDictionary;
    FHeaders: Array of TBytes;
    FLock: TCriticalSection;
    FFilled: TEvent;
    FFirst: PQueuedPacket;
    FLast: PQueuedPacket;
    FBytes: Int64;
    FSkipped: Boolean;
    FFinishing: Boolean;
    FAbandoned: Boolean;
    FGivenUp: Boolean;
    FAttempted: Boolean;
    FOnline: Boolean;
    FOver: Boolean;
    FSucceeded: Boolean;
    FCategory: TMediaErrorCategory;
    FErrorText: String;
    procedure CheckCode(ACode: Integer; const AOperation: String);
    procedure Clear;
    procedure WriteHeader;
    function Take(out AItem: TQueuedPacket): Boolean;
    procedure Send(var AItem: TQueuedPacket);
    procedure ReportConnection;
    procedure Complete;
  protected
    procedure Execute; override;
  public
    constructor Create(AOwner: TDestinationSplitter; AIndex: Integer; const AItem: TMediaDestination);
    destructor Destroy; override;
    procedure Prepare(ATemplate: TFFmpegOutput; AOptions: PAVDictionary);
    // False if there is no room and the packet must wait.
    function Put(APacket: PAVPacket; AStreamIndex: Integer): Boolean;
    procedure Finish;
    procedure Abandon;
    // Ends an address that takes too long to finish.
    procedure LimitFinish(AStarted: UInt64);
  end;

  TDestinationSplitter = class(TOutputSplitter)
  private
    FList: IMediaDestinations;
    FReport: IMediaDestinationReport;
    FOperation: TMediaOperation;
    FTimeout: Cardinal;
    FRealtime: Boolean;
    FLiveSource: Boolean;
    FBranches: Array of TDestinationBranch;
    FRelay: TMediaMessageRelay;
    FStarted: Boolean;
    FWritten: Boolean;
    procedure RaiseFailure(const AOperation: String);
    procedure Wait;
  public
    constructor Create(AOperation: TMediaOperation; ATimeoutMilliseconds: Cardinal; const ASettings: TMediaNetworkSettings);
    destructor Destroy; override;
    procedure Open(ATemplate: TFFmpegOutput; var AOptions: PAVDictionary); override;
    procedure Write(APacket: PAVPacket; AStreamIndex: Integer); override;
    procedure Finish; override;
    function Online: Boolean; override;
  end;

function DestinationMuxer(const AItem: TMediaDestination): String;
var
  Format: PAVOutputFormat;
begin
  Result:=AItem.MuxerName;
  if Result <> '' then
    Exit;
  if NOT AItem.IsFile then
    Exit(NetworkMuxer(AItem.Address));
  Format:=av_guess_format(nil, PAnsiChar(StringToUTF8String(ExtractFileName(AItem.Address))), nil);
  if NOT Assigned(Format) OR ((Format.flags AND AVFMT_NOFILE) <> 0) then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Open destination', 'No container matches the extension of ' + ExtractFileName(AItem.Address));
  Result:=UTF8PtrToString(Format.name);
  if Pos(',', Result) > 0 then
    Result:=Copy(Result, 1, Pos(',', Result) - 1);
end;

function FindMuxer(const AName: String): PAVOutputFormat;
begin
  Result:=av_guess_format(PAnsiChar(StringToUTF8String(AName)), nil, nil);
  if NOT Assigned(Result) then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Open destination', 'Unknown container ' + AName);
end;

function OutputMuxer(const AAddress: String; const ASettings: TMediaNetworkSettings): String;
var
  Name: String;
  I: Integer;
begin
  if NOT Assigned(ASettings.Destinations) then
    Exit(NetworkMuxer(AAddress));
  // The pickiest container decides; every destination is checked later.
  Result:='';
  for I:=0 to ASettings.Destinations.Count - 1 do
  begin
    Name:=DestinationMuxer(ASettings.Destinations[I]);
    if Name = 'rtp_mpegts' then
      Name:='mpegts';
    if (Result = '') OR (Name = 'flv') OR ((Name = 'mpegts') AND (Result <> 'flv')) then
      Result:=Name;
  end;
end;

function RefusingMuxer(const ASettings: TMediaNetworkSettings; ACodec: Integer): String;
var
  Name: String;
  I: Integer;
begin
  Result:='';
  if NOT Assigned(ASettings.Destinations) then
    Exit;
  for I:=0 to ASettings.Destinations.Count - 1 do
  begin
    Name:=DestinationMuxer(ASettings.Destinations[I]);
    if (Result = '') AND NOT MuxerHoldsCodec(FindMuxer(Name), TAVCodecID(ACodec)) then
      Result:=Name;
  end;
end;

function HasMovieDestination(const ASettings: TMediaNetworkSettings): Boolean;
var
  I: Integer;
begin
  Result:=False;
  if Assigned(ASettings.Destinations) then
    for I:=0 to ASettings.Destinations.Count - 1 do
      Result:=Result OR IsMovieMuxer(DestinationMuxer(ASettings.Destinations[I]));
end;

procedure RequireOtherDestinations(const ASource, ADestination: String; const ASettings: TMediaNetworkSettings);
var
  I: Integer;
begin
  if NOT ASettings.Enabled OR NOT Assigned(ASettings.Destinations) then
  begin
    RequireDifferentFiles(ASource, ADestination);
    Exit;
  end;
  for I:=0 to ASettings.Destinations.Count - 1 do
    if ASettings.Destinations[I].IsFile then
      RequireDifferentFiles(ASource, ASettings.Destinations[I].Address);
end;

procedure AllocateDestination(AOutput: TFFmpegOutput; const AMuxerName, AAddress: String; const ASettings: TMediaNetworkSettings);
var
  Code, I: Integer;
  GlobalHeader: Boolean;
begin
  if NOT Assigned(ASettings.Destinations) then
  begin
    AllocateNetwork(AOutput, AMuxerName, AAddress, ASettings);
    Exit;
  end;
  ASettings.Validate;
  Code:=AOutput.AllocateTemplate(AMuxerName);
  if Code < 0 then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Select muxer', FFmpegErrorText(Code), Code);
  GlobalHeader:=False;
  for I:=0 to ASettings.Destinations.Count - 1 do
    GlobalHeader:=GlobalHeader OR ((FindMuxer(DestinationMuxer(ASettings.Destinations[I])).flags AND AVFMT_GLOBALHEADER) <> 0);
  AOutput.GlobalHeader:=GlobalHeader;
end;

function ConnectDestination(AOutput: TFFmpegOutput; AOperation: TMediaOperation; const AAddress: String; ATimeoutMilliseconds: Cardinal;
  const ASettings: TMediaNetworkSettings): TMediaPacer;
begin
  if NOT Assigned(ASettings.Destinations) then
  begin
    Result:=TMediaPacer.Create(AOperation, AAddress, ASettings);
    AOutput.Connection:=Result;
    Exit;
  end;
  Result:=TMediaPacer.Create(AOperation, '', ASettings);
  try
    Result.Attachment:=TDestinationSplitter.Create(AOperation, ATimeoutMilliseconds, ASettings);
  except
    Result.Free;
    raise;
  end;
  AOutput.Connection:=Result;
  AOutput.Splitter:=TOutputSplitter(Result.Attachment);
end;

function CreateDestinations(const AItems: Array of TMediaDestination): IMediaDestinations;
begin
  Result:=TDestinationList.Create(AItems);
end;

constructor TDestinationList.Create(const AItems: Array of TMediaDestination);
var
  I: Integer;
begin
  inherited Create;
  FLock:=TCriticalSection.Create;
  if Length(AItems) = 0 then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Destinations', 'At least one destination is required');
  SetLength(FItems, Length(AItems));
  SetLength(FStates, Length(AItems));
  SetLength(FErrors, Length(AItems));
  for I:=0 to High(AItems) do
  begin
    AItems[I].Validate;
    FItems[I]:=AItems[I];
  end;
end;

destructor TDestinationList.Destroy;
begin
  FLock.Free;
  inherited Destroy;
end;

procedure TDestinationList.CheckIndex(AIndex: Integer);
begin
  if (AIndex < 0) OR (AIndex >= Length(FItems)) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Destinations', 'Destination index is out of range');
end;

function TDestinationList.GetCount: Integer;
begin
  Result:=Length(FItems);
end;

function TDestinationList.GetItem(AIndex: Integer): TMediaDestination;
begin
  CheckIndex(AIndex);
  Result:=FItems[AIndex];
end;

function TDestinationList.GetState(AIndex: Integer): TMediaDestinationState;
begin
  CheckIndex(AIndex);
  FLock.Acquire;
  try
    Result:=FStates[AIndex];
  finally
    FLock.Release;
  end;
end;

function TDestinationList.GetErrorText(AIndex: Integer): String;
begin
  CheckIndex(AIndex);
  FLock.Acquire;
  try
    Result:=FErrors[AIndex];
    UniqueString(Result);
  finally
    FLock.Release;
  end;
end;

procedure TDestinationList.Claim;
var
  I: Integer;
begin
  FLock.Acquire;
  try
    if FClaimed then
      raise EFFmpegMediaError.Create(mecInvalidState, 'Open destinations', 'These destinations are already in use');
    FClaimed:=True;
    for I:=0 to Length(FStates) - 1 do
    begin
      FStates[I]:=mdsIdle;
      FErrors[I]:='';
    end;
  finally
    FLock.Release;
  end;
end;

procedure TDestinationList.Release;
begin
  FLock.Acquire;
  FClaimed:=False;
  FLock.Release;
end;

procedure TDestinationList.SetState(AIndex: Integer; AState: TMediaDestinationState; const AErrorText: String);
begin
  FLock.Acquire;
  try
    FStates[AIndex]:=AState;
    FErrors[AIndex]:=AErrorText;
  finally
    FLock.Release;
  end;
end;

constructor TDestinationBranch.Create(AOwner: TDestinationSplitter; AIndex: Integer; const AItem: TMediaDestination);
begin
  inherited Create(True);
  FOwner:=AOwner;
  FIndex:=AIndex;
  FItem:=AItem;
  FLock:=TCriticalSection.Create;
  FFilled:=TEvent.Create(nil, False, False, '');
  // Stopping the whole output must not discard a recording, hence an own source.
  FSource:=TMediaCancellation.CreateSource;
  FOperation:=TMediaOperation.Create(FSource.Token, AOwner.FTimeout);
end;

destructor TDestinationBranch.Destroy;
begin
  Clear;
  FreeAndNil(FOutput);
  FreeAndNil(FPacer);
  FreeAndNil(FFile);
  av_dict_free(@FOptions);
  FOperation.Free;
  FFilled.Free;
  FLock.Free;
  inherited Destroy;
end;

procedure TDestinationBranch.CheckCode(ACode: Integer; const AOperation: String);
begin
  FOperation.Check(AOperation);
  if ACode < 0 then
    raise EFFmpegMediaError.Create(mecInputOutput, AOperation, OutputErrorText(ACode), ACode);
end;

procedure TDestinationBranch.Prepare(ATemplate: TFFmpegOutput; AOptions: PAVDictionary);
const
  HVC1_TAG = Ord('h') OR (Ord('v') SHL 8) OR (Ord('c') SHL 16) OR (Ord('1') SHL 24);
var
  Network: TMediaNetworkSettings;
  Stream: PAVStream;
  I: Integer;
begin
  FMuxer:=DestinationMuxer(FItem);
  FOutput:=TFFmpegOutput.Create;
  if FItem.IsFile then
  begin
    FFile:=TMediaLocalOutput.Create(FItem.Address, FItem.Overwrite, True);
    CheckCode(FOutput.Allocate(FMuxer, FFile.Temporary), 'Open destination');
  end else
  begin
    Network:=FItem.Network;
    Network.Realtime:=FOwner.FRealtime;
    Network.LiveSource:=FOwner.FLiveSource;
    AllocateNetwork(FOutput, FMuxer, FItem.Address, Network);
    FPacer:=TMediaPacer.Create(FOperation, FItem.Address, Network);
    FOutput.Connection:=FPacer;
    FOutput.LateStart:=True;
  end;
  for I:=0 to Integer(ATemplate.FormatContext.nb_streams) - 1 do
  begin
    Stream:=PPtrIdx(ATemplate.FormatContext.streams, I);
    if NOT MuxerHoldsCodec(FOutput.FormatContext.oformat, Stream.codecpar.codec_id) then
      raise EFFmpegMediaError.Create(mecUnsupported, 'Open destination', 'The ' + FMuxer + ' container of destination ' + IntToStr(FIndex + 1) +
        ' does not support ' + UTF8PtrToString(avcodec_get_name(Stream.codecpar.codec_id)));
  end;
  CheckCode(FOutput.CopyTracks(ATemplate), 'Open destination');
  SetLength(FHeaders, FOutput.FormatContext.nb_streams);
  for I:=0 to Length(FHeaders) - 1 do
  begin
    Stream:=PPtrIdx(FOutput.FormatContext.streams, I);
    // Apple players require this tag.
    if IsMovieMuxer(FMuxer) AND (Stream.codecpar.codec_id = AV_CODEC_ID_HEVC) AND (Stream.codecpar.extradata_size > 0) then
      Stream.codecpar.codec_tag.tag:=HVC1_TAG;
    // FFmpeg repeats only the headers of H.264 and HEVC itself.
    if ((FMuxer = 'mpegts') OR (FMuxer = 'rtp_mpegts')) AND (Stream.codecpar.codec_id = AV_CODEC_ID_MPEG4) AND
      (Stream.codecpar.extradata_size > 0) then
    begin
      SetLength(FHeaders[I], Stream.codecpar.extradata_size);
      Move(Stream.codecpar.extradata^, FHeaders[I][0], Length(FHeaders[I]));
    end;
  end;
  // Options of the output belong to the container they were made for.
  if String(ATemplate.FormatContext.oformat.name) = String(FOutput.FormatContext.oformat.name) then
  begin
    CheckCode(av_dict_copy(@FOptions, AOptions, 0), 'Open destination');
    FOutput.FormatContext.max_delay:=ATemplate.FormatContext.max_delay;
  end;
  MakeOptions(FItem.Options, FOptions);
  SetMovieClock(FMuxer, FOutput.FormatContext, FOptions);
  // Files fail here and at once, addresses are called on the own thread.
  if FItem.IsFile then
    WriteHeader;
end;

procedure TDestinationBranch.WriteHeader;
begin
  FOwner.FReport.SetState(FIndex, mdsConnecting);
  FOperation.RestartTimeout;
  CheckCode(FOutput.WriteHeader(FOptions, FOperation.Interrupt), 'Open destination');
  if NOT FOutput.Offline then
    RequireConsumed(FOptions, 'Open destination');
  ReportConnection;
  FAttempted:=True;
end;

procedure TDestinationBranch.ReportConnection;
begin
  FOnline:=NOT FOutput.Offline;
  if FOnline then
    FOwner.FReport.SetState(FIndex, mdsSending)
  else
    FOwner.FReport.SetState(FIndex, mdsOffline);
end;

procedure TDestinationBranch.Clear;
var
  Item: PQueuedPacket;
begin
  while Assigned(FFirst) do
  begin
    Item:=FFirst;
    FFirst:=Item.Next;
    av_packet_free(@Item.Packet);
    Dispose(Item);
  end;
  FLast:=nil;
  FBytes:=0;
end;

function TDestinationBranch.Put(APacket: PAVPacket; AStreamIndex: Integer): Boolean;
var
  Item: PQueuedPacket;
  Full: Boolean;
begin
  Result:=True;
  FLock.Acquire;
  try
    if FOver then
      Exit;
    Full:=FBytes > QUEUE_BYTES;
    if FOwner.FRealtime AND NOT FItem.IsFile then
    begin
      // Late pictures are worthless, so make room and go on with new ones.
      if Full OR (Assigned(FFirst) AND (MediaClock - FFirst.Clock > QUEUE_MILLISECONDS)) then
      begin
        Clear;
        FSkipped:=True;
      end;
    end else
    if Full then
      Exit(False);
    New(Item);
    Item.Next:=nil;
    Item.StreamIndex:=AStreamIndex;
    Item.Clock:=MediaClock;
    Item.Packet:=av_packet_alloc;
    if NOT Assigned(Item.Packet) OR (av_packet_ref(Item.Packet, APacket) < 0) then
    begin
      av_packet_free(@Item.Packet);
      Dispose(Item);
      raise EFFmpegMediaError.Create(mecInputOutput, 'Write packet', 'Cannot allocate packet');
    end;
    if Assigned(FLast) then
      FLast.Next:=Item
    else
      FFirst:=Item;
    FLast:=Item;
    Inc(FBytes, APacket.size + SizeOf(TQueuedPacket));
  finally
    FLock.Release;
  end;
  FFilled.SetEvent;
end;

function TDestinationBranch.Take(out AItem: TQueuedPacket): Boolean;
var
  Item: PQueuedPacket;
begin
  Result:=False;
  repeat
    FLock.Acquire;
    try
      if FAbandoned then
        Exit;
      Item:=FFirst;
      if Assigned(Item) then
      begin
        FFirst:=Item.Next;
        if NOT Assigned(FFirst) then
          FLast:=nil;
        AItem:=Item^;
        Dispose(Item);
        Dec(FBytes, AItem.Packet.size + SizeOf(TQueuedPacket));
        if FSkipped then
          FOutput.SkipToKeyframe;
        if FSkipped then
          PostMediaMessage(mmlWarning, 'The connection is too slow; pictures were left out');
        FSkipped:=False;
        Exit(True);
      end;
      if FFinishing then
        Exit;
    finally
      FLock.Release;
    end;
    FFilled.WaitFor(100);
  until False;
end;

procedure TDestinationBranch.Send(var AItem: TQueuedPacket);
var
  Code: Integer;
begin
  try
    Code:=PrependHeaders(AItem.Packet, FHeaders[AItem.StreamIndex]);
    CheckCode(Code, 'Write packet');
    FOperation.RestartTimeout;
    Code:=FOutput.WritePacket(AItem.Packet, AItem.StreamIndex);
    CheckCode(Code, 'Write packet');
  finally
    av_packet_free(@AItem.Packet);
  end;
  if FOutput.Offline = FOnline then
    ReportConnection;
end;

procedure TDestinationBranch.Complete;
begin
  FOperation.RestartTimeout;
  FinishOutput(FOutput, FPacer, FOperation);
  FreeAndNil(FOutput);
  if Assigned(FFile) then
    FFile.Publish;
  FSucceeded:=True;
  FOwner.FReport.SetState(FIndex, mdsFinished);
end;

procedure TDestinationBranch.Execute;
var
  Item: TQueuedPacket;
begin
  FOwner.FRelay.Attach('Destination ' + IntToStr(FIndex + 1) + ': ');
  try
    try
      if NOT FAttempted then
        WriteHeader;
      while Take(Item) do
        Send(Item);
      if NOT FAbandoned then
        Complete;
    except
      on E: Exception do
      begin
        FErrorText:=E.Message;
        FCategory:=mecInputOutput;
        if FFinishing AND NOT FAbandoned AND (E IS EMediaCancelled) then
        begin
          FErrorText:='The connection was not established before the end';
          if FGivenUp AND FOnline then
            FErrorText:='The receiver was too slow to take the rest at the end';
        end else
        if E IS EFFmpegMediaError then
          FCategory:=EFFmpegMediaError(E).Category;
        if (E IS EFFmpegMediaError) AND (EFFmpegMediaError(E).NativeCode = AVERROR_OPTION_NOT_FOUND) then
          FCategory:=mecInvalidSettings;
        FOwner.FReport.SetState(FIndex, mdsFailed, FErrorText);
        if NOT FAbandoned then
          PostMediaMessage(mmlError, FErrorText);
      end;
    end;
  finally
    FOwner.FRelay.Detach;
    FLock.Acquire;
    FOnline:=False;
    FOver:=True;
    FLock.Release;
  end;
end;

procedure TDestinationBranch.Finish;
begin
  FLock.Acquire;
  FFinishing:=True;
  FLock.Release;
  // Nothing is left to send, so do not wait for a receiver any longer.
  if FOwner.FRealtime AND NOT FItem.IsFile AND NOT FOnline then
    FSource.Cancel;
  FFilled.SetEvent;
end;

procedure TDestinationBranch.Abandon;
begin
  FLock.Acquire;
  FAbandoned:=True;
  FLock.Release;
  FSource.Cancel;
  FFilled.SetEvent;
end;

procedure TDestinationBranch.LimitFinish(AStarted: UInt64);
var
  Limit: Int64;
begin
  Limit:=FItem.Network.FinishMilliseconds;
  // Without a schedule nothing may be left out, so the sender waits.
  if FGivenUp OR FOver OR FItem.IsFile OR (Limit < 0) OR NOT FOwner.FRealtime then
    Exit;
  if Limit = 0 then
    Limit:=FINISH_MILLISECONDS;
  if Int64(MediaClock - AStarted) < Limit + FPacer.Linger then
    Exit;
  FGivenUp:=True;
  FSource.Cancel;
end;

constructor TDestinationSplitter.Create(AOperation: TMediaOperation; ATimeoutMilliseconds: Cardinal; const ASettings: TMediaNetworkSettings);
var
  Report: IMediaDestinationReport;
begin
  inherited Create;
  FOperation:=AOperation;
  FTimeout:=ATimeoutMilliseconds;
  FRealtime:=ASettings.Realtime;
  FLiveSource:=ASettings.LiveSource;
  FList:=ASettings.Destinations;
  FRelay:=TMediaMessageRelay.Create;
  if NOT Supports(FList, IMediaDestinationReport, Report) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Open destinations', 'Create the list with TMediaDestinations');
  Report.Claim;
  FReport:=Report;
end;

destructor TDestinationSplitter.Destroy;
var
  I: Integer;
begin
  for I:=0 to Length(FBranches) - 1 do
    if Assigned(FBranches[I]) AND FStarted then
      // What was sent cannot be taken back, so its recording is kept as well.
      if FWritten AND FBranches[I].FItem.IsFile then
        FBranches[I].Finish
      else
        FBranches[I].Abandon;
  for I:=0 to Length(FBranches) - 1 do
    if Assigned(FBranches[I]) then
    begin
      if FStarted then
        FBranches[I].WaitFor;
      FBranches[I].Free;
    end;
  if Assigned(FReport) then
    FReport.Release;
  FRelay.Free;
  inherited Destroy;
end;

procedure TDestinationSplitter.Wait;
begin
  FRelay.Deliver;
  FOperation.RestartTimeout;
  FOperation.Check('Send');
  {$IFDEF FPC}SysUtils{$ELSE}System.SysUtils{$ENDIF}.Sleep(POLL_MILLISECONDS);
end;

procedure TDestinationSplitter.RaiseFailure(const AOperation: String);
var
  I: Integer;
begin
  FRelay.Deliver;
  for I:=0 to Length(FBranches) - 1 do
    if FBranches[I].FErrorText <> '' then
      raise EFFmpegMediaError.Create(FBranches[I].FCategory, AOperation, 'Every destination failed; the first with: ' + FBranches[I].FErrorText);
  raise EFFmpegMediaError.Create(mecInputOutput, AOperation, 'No destination can be reached');
end;

procedure TDestinationSplitter.Open(ATemplate: TFFmpegOutput; var AOptions: PAVDictionary);
var
  I: Integer;
  Ready, HasNetwork, Connected, Trying: Boolean;
  FirstConnected: UInt64;
  Branch: TDestinationBranch;
begin
  SetLength(FBranches, FList.Count);
  for I:=0 to Length(FBranches) - 1 do
  begin
    FBranches[I]:=TDestinationBranch.Create(Self, I, FList[I]);
    FBranches[I].Prepare(ATemplate, AOptions);
  end;
  av_dict_free(@AOptions);
  FStarted:=True;
  FirstConnected:=0;
  for I:=0 to Length(FBranches) - 1 do
    FBranches[I].Start;
  repeat
    Ready:=True;
    HasNetwork:=False;
    Connected:=False;
    Trying:=False;
    for I:=0 to Length(FBranches) - 1 do
    begin
      Branch:=FBranches[I];
      if Branch.FItem.IsFile then
        Continue;
      HasNetwork:=True;
      Connected:=Connected OR Branch.FOnline;
      if Branch.FOver AND (Branch.FCategory IN [mecInvalidSettings, mecUnsupported]) then
        raise EFFmpegMediaError.Create(Branch.FCategory, 'Open destination', 'Destination ' + IntToStr(I + 1) + ': ' + Branch.FErrorText);
      if Branch.FAttempted OR Branch.FOver then
        Continue;
      Trying:=True;
      // Nobody waits for a caller as long as others are there.
      if NOT Branch.FItem.Network.Listen then
        Ready:=False;
    end;
    if HasNetwork AND NOT Connected then
    begin
      Ready:=False;
      if NOT Trying then
        RaiseFailure('Open destinations');
    end;
    if Connected AND (FirstConnected = 0) then
      FirstConnected:=MediaClock;
    if Connected AND (MediaClock - FirstConnected > START_MILLISECONDS) then
      Ready:=True;
    if NOT Ready then
      Wait;
  until Ready;
end;

procedure TDestinationSplitter.Write(APacket: PAVPacket; AStreamIndex: Integer);
var
  I: Integer;
  Alive: Boolean;
begin
  Alive:=False;
  FWritten:=True;
  for I:=0 to Length(FBranches) - 1 do
  begin
    while NOT FBranches[I].Put(APacket, AStreamIndex) do
      Wait;
    Alive:=Alive OR NOT FBranches[I].FOver;
  end;
  if NOT Alive then
    RaiseFailure('Send');
  FRelay.Deliver;
end;

procedure TDestinationSplitter.Finish;
var
  I: Integer;
  Done, Succeeded: Boolean;
  Started: UInt64;
begin
  Started:=MediaClock;
  for I:=0 to Length(FBranches) - 1 do
    FBranches[I].Finish;
  repeat
    Done:=True;
    Succeeded:=False;
    for I:=0 to Length(FBranches) - 1 do
    begin
      FBranches[I].LimitFinish(Started);
      Done:=Done AND FBranches[I].FOver;
      Succeeded:=Succeeded OR FBranches[I].FSucceeded;
    end;
    if NOT Done then
      Wait;
  until Done;
  if NOT Succeeded then
    RaiseFailure('Finalize output');
  FRelay.Deliver;
end;

function TDestinationSplitter.Online: Boolean;
var
  I: Integer;
begin
  Result:=False;
  for I:=0 to Length(FBranches) - 1 do
    Result:=Result OR FBranches[I].FOnline;
end;

end.
