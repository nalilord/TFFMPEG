unit TFFmpeg.Media.VideoCursor;

{$IFDEF FPC}
{$mode delphi}
{$ENDIF}

interface

uses
{$IFDEF FPC}
  SysUtils,
  Classes,
{$ELSE}
  System.SysUtils,
  System.Classes,
{$ENDIF}
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Streams,
  TFFmpeg.Media.MPEG2Index,
  TFFmpeg.Media.Reader;

type
  // Thread-confined displayed-frame ordinals, independent of missing/estimated PTS.
  // Forward access retains the decoder. Optional MPEG-2 indexing scans picture
  // order and reopens an independent sequence for larger jumps/backward access.
  TMediaVideoCursor = class
  private
    FBytes: TBytes;
    FInputStream: IMediaInputStream;
    FSettings: TMediaReaderSettings;
    FReader: IMediaReader;
    FToken: IMediaCancellationToken;
    FFrame: IMediaVideoFrame;
    FStream: TMediaStreamInfo;
    FIndex: Int64;
    FMPEG2Index: TMediaMPEG2FrameIndex;
    FDecodedFrames: Int64;
    procedure ResetReader;
    procedure Initialize(const ASettings: TMediaReaderSettings);
  public
    constructor Create(const ABytes: TBytes; const ASettings: TMediaReaderSettings; AIndexMPEG2: Boolean = False);
    constructor CreateStream(const AStream: IMediaInputStream; const ASettings: TMediaReaderSettings; AIndexMPEG2: Boolean = False);
    destructor Destroy; override;
    // Optional index warm-up under a separate cancellation/deadline policy.
    // Call before a frame-specific deadline so a large first scan can finish.
    procedure PrepareSeek(AIndex: Int64; const AToken: IMediaCancellationToken = nil);
    function FrameAt(AIndex: Int64; const AToken: IMediaCancellationToken = nil): IMediaVideoFrame;
    property Index: Int64 read FIndex;
    property Stream: TMediaStreamInfo read FStream;
    // Cumulative successful decoder samples, useful for measuring seek work.
    property DecodedFrames: Int64 read FDecodedFrames;
  end;

implementation

uses
  TFFmpeg.Media.Errors;

type
  TCursorToken = class(TInterfacedObject, IMediaCancellationToken)
  public
    FCurrent: IMediaCancellationToken;
    function IsCancellationRequested: Boolean;
    procedure ThrowIfCancellationRequested(const AOperation: String);
  end;

function TCursorToken.IsCancellationRequested: Boolean;
begin
  Result:=Assigned(FCurrent) AND FCurrent.IsCancellationRequested;
end;

procedure TCursorToken.ThrowIfCancellationRequested(const AOperation: String);
begin
  if Assigned(FCurrent) then FCurrent.ThrowIfCancellationRequested(AOperation);
end;

constructor TMediaVideoCursor.Create(const ABytes: TBytes; const ASettings: TMediaReaderSettings; AIndexMPEG2: Boolean);
begin
  inherited Create;
  Initialize(ASettings);
  if (Length(ABytes) = 0) OR (Length(ABytes) > MEDIA_MAX_BUFFER_BYTES) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Video cursor', 'Use bounded owned bytes');
  FBytes:=Copy(ABytes);
  if AIndexMPEG2 then
  begin
    FInputStream:=TMediaInputStreams.Take(TBytesStream.Create(FBytes));
    FMPEG2Index:=TMediaMPEG2FrameIndex.Create(FInputStream);
  end;
end;

constructor TMediaVideoCursor.CreateStream(const AStream: IMediaInputStream; const ASettings: TMediaReaderSettings; AIndexMPEG2: Boolean);
begin
  inherited Create;
  Initialize(ASettings);
  if NOT Assigned(AStream) OR (AStream.Size <= 0) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Video cursor', 'Use a nonempty seekable stream');
  FInputStream:=AStream;
  if AIndexMPEG2 then FMPEG2Index:=TMediaMPEG2FrameIndex.Create(FInputStream);
end;

procedure TMediaVideoCursor.Initialize(const ASettings: TMediaReaderSettings);
begin
  ASettings.Validate;
  if (ASettings.AudioStreamIndex <> -2) OR (ASettings.VideoStreamIndex = -2) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Video cursor', 'Use a video-only reader');
  FSettings:=ASettings;
  FToken:=TCursorToken.Create;
  FIndex:=-1;
end;

procedure TMediaVideoCursor.ResetReader;
begin
  if Assigned(FReader) then FReader.Close;
  FReader:=nil;
  FFrame:=nil;
  FIndex:=-1;
  FStream:=Default(TMediaStreamInfo);
end;

destructor TMediaVideoCursor.Destroy;
begin
  ResetReader;
  FMPEG2Index.Free;
  FToken:=nil;
  inherited;
end;

procedure TMediaVideoCursor.PrepareSeek(AIndex: Int64; const AToken: IMediaCancellationToken);
begin
  if AIndex < 0 then raise EFFmpegMediaError.Create(mecInvalidSettings, 'Video cursor', 'Frame ordinal must be nonnegative');
  if Assigned(AToken) then AToken.ThrowIfCancellationRequested('Prepare video seek');
  if Assigned(FMPEG2Index) AND ((AIndex < FIndex) OR (AIndex - 64 > FIndex)) then
  begin
    ResetReader;
    FMPEG2Index.ScanThrough(AIndex, AToken);
    if AIndex >= FMPEG2Index.KnownFrames then
      raise EFFmpegMediaError.Create(mecDecode, 'Video cursor', 'Requested displayed frame is beyond indexed EOF');
  end;
end;

function TMediaVideoCursor.FrameAt(AIndex: Int64; const AToken: IMediaCancellationToken): IMediaVideoFrame;
var
  Control: TCursorToken;
  Sample: IMediaSample;
  Status: TMediaReadStatus;
  StreamInfo: TMediaStreamInfo;
  Found: Boolean;
  Anchor: TMediaMPEG2Anchor;
  Input: IMediaInputStream;
begin
  Result:=nil;
  if AIndex < 0 then raise EFFmpegMediaError.Create(mecInvalidSettings, 'Video cursor', 'Frame ordinal must be nonnegative');
  Control:=FToken AS TCursorToken;
  Control.FCurrent:=AToken;
  try
    Control.ThrowIfCancellationRequested('Read video frame');
    Anchor:=Default(TMediaMPEG2Anchor);
    if Assigned(FMPEG2Index) AND ((AIndex < FIndex) OR (AIndex - 64 > FIndex)) then
    begin
      ResetReader;
      FMPEG2Index.ScanThrough(AIndex, FToken);
      Control.ThrowIfCancellationRequested('Read video frame');
      if AIndex >= FMPEG2Index.KnownFrames then
        raise EFFmpegMediaError.Create(mecDecode, 'Video cursor', 'Requested displayed frame is beyond indexed EOF');
      Anchor:=FMPEG2Index.AnchorFor(AIndex);
    end;
    if AIndex < FIndex then ResetReader;
    if Assigned(FMPEG2Index) AND NOT Assigned(FReader) AND (FMPEG2Index.KnownFrames > AIndex) then
      Anchor:=FMPEG2Index.AnchorFor(AIndex);
    if NOT Assigned(FReader) then
    begin
      if Assigned(FInputStream) then
      begin
        Input:=TMediaInputStreams.Window(FInputStream, Anchor.FByteOffset);
        FReader:=TMediaReader.OpenStream(Input, FSettings, FToken);
      end
      else FReader:=TMediaReader.OpenBytes(FBytes, FSettings, FToken);
      FIndex:=Anchor.FFirstFrame - 1;
    end;
    while FIndex < AIndex do
    begin
      Control.ThrowIfCancellationRequested('Read video frame');
      Status:=FReader.ReadSample(Sample);
      case Status of
        mrsEndOfInput: raise EFFmpegMediaError.Create(mecDecode, 'Video cursor', 'Requested displayed frame is beyond decoded EOF');
        mrsCancelled: raise EMediaCancelled.Create('Read video frame');
        mrsTimedOut: raise EMediaTimedOut.Create('Read video frame');
      end;
      if NOT Assigned(Sample) OR (Sample.Kind <> mkVideo) then
        raise EFFmpegMediaError.Create(mecDecode, 'Video cursor', 'Expected a decoded video sample');
      FFrame:=Sample AS IMediaVideoFrame;
      Inc(FDecodedFrames);
      Sample:=nil;
      Found:=False;
      for StreamInfo IN FReader.Info.Streams do
        if StreamInfo.Index = FFrame.StreamIndex then
        begin
          FStream:=StreamInfo;
          Found:=True;
          Break;
        end;
      if NOT Found then raise EFFmpegMediaError.Create(mecDecode, 'Video cursor', 'Decoded stream metadata is missing');
      Inc(FIndex);
    end;
    Control.ThrowIfCancellationRequested('Read video frame');
    Result:=FFrame;
  except
    Control.FCurrent:=nil;
    ResetReader;
    raise;
  end;
  Control.FCurrent:=nil;
end;

end.
