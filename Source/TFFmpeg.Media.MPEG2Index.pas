unit TFFmpeg.Media.MPEG2Index;

{$IFDEF FPC}
{$mode delphi}
{$ENDIF}

interface

uses
{$IFDEF FPC}
  SysUtils,
  Classes,
  Generics.Collections,
{$ELSE}
  System.SysUtils,
  System.Classes,
  System.Generics.Collections,
{$ENDIF}
  TFFmpeg.Media.Streams,
  TFFmpeg.Media.Control;

type
  TMediaMPEG2Anchor = record
    FByteOffset: Int64;
    FFirstFrame: Int64;
  end;

  // Thread-confined, incremental header index for frame-picture elementary
  // MPEG-2. It borrows the cursor between reader closes; data must stay stable.
  TMediaMPEG2FrameIndex = class
  private
    FInput: IMediaInputStream;
    FAnchors: TList<TMediaMPEG2Anchor>;
    FSize: Int64;
    FPosition: Int64;
    FKnownFrames: Int64;
    FComplete: Boolean;
    FInvalid: Boolean;
    FShift: Cardinal;
    FCode: Integer;
    FCodeOffset: Int64;
    FHeader: Array[0..7] of Byte;
    FHeaderCount: Integer;
    FPendingSequence: Int64;
    FGroupSequence: Int64;
    FHaveGroup: Boolean;
    FClosedGroup: Boolean;
    FGroupCount: Integer;
    FFirstReference: Integer;
    FPictureKinds: Array[0..1023] of Byte;
    FNeedsPictureExtension: Boolean;
    FSequenceExtension: Boolean;
    FGroupSequenceExtension: Boolean;
    procedure Fail(const AReason: String);
    procedure FinishGroup;
    procedure FinishCode(ANextOffset: Int64);
    procedure ReadByte(AValue: Byte);
  public
    constructor Create(const AInput: IMediaInputStream);
    destructor Destroy; override;
    procedure ScanThrough(AFrame: Int64; const AToken: IMediaCancellationToken = nil);
    function AnchorFor(AFrame: Int64): TMediaMPEG2Anchor;
    property ScannedBytes: Int64 read FPosition;
    property KnownFrames: Int64 read FKnownFrames;
    property Complete: Boolean read FComplete;
  end;

implementation

uses
  TFFmpeg.Media.Errors;

constructor TMediaMPEG2FrameIndex.Create(const AInput: IMediaInputStream);
begin
  inherited Create;
  if NOT Assigned(AInput) OR (AInput.Size <= 0) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'MPEG-2 index', 'A nonempty seekable elementary stream is required');
  FInput:=AInput;
  FSize:=AInput.Size;
  FAnchors:=TList<TMediaMPEG2Anchor>.Create;
  FShift:=High(Cardinal);
  FCode:=-1;
  FPendingSequence:=-1;
  FGroupSequence:=-1;
end;

destructor TMediaMPEG2FrameIndex.Destroy;
begin
  FAnchors.Free;
  FInput:=nil;
  inherited;
end;

procedure TMediaMPEG2FrameIndex.Fail(const AReason: String);
begin
  raise EFFmpegMediaError.Create(mecUnsupported, 'MPEG-2 index', AReason);
end;

procedure TMediaMPEG2FrameIndex.FinishGroup;
var
  I: Integer;
  Anchor: TMediaMPEG2Anchor;
begin
  if NOT FHaveGroup then Exit;
  if FNeedsPictureExtension OR (FGroupCount = 0) then Fail('An incomplete picture or empty GOP cannot be indexed');
  if (FKnownFrames = 0) AND (FFirstReference <> 0) then Fail('The initial GOP must begin at displayed frame zero');
  if (FKnownFrames = 0) AND ((FGroupSequence < 0) OR NOT FGroupSequenceExtension) then
    Fail('The initial GOP needs an independent MPEG-2 sequence header');
  for I:=0 to FGroupCount - 1 do
  begin
    if FPictureKinds[I] = 0 then Fail('GOP temporal references must be dense and unique');
    if (I < FFirstReference) AND (FPictureKinds[I] <> 3) then Fail('Pictures preceding the first I picture must be B pictures');
  end;
  if FFirstReference >= FGroupCount then Fail('The initial I picture lies outside its GOP');

  if FGroupSequence >= 0 then
  begin
    if NOT FGroupSequenceExtension then Fail('A restart needs its own MPEG-2 sequence extension');
    if FAnchors.Count >= 1048576 then Fail('Restart index exceeds one million entries');
    Anchor.FByteOffset:=FGroupSequence;
    Anchor.FFirstFrame:=FKnownFrames;
    // A fresh FFmpeg decoder skips leading B pictures in an open GOP when
    // their previous reference is unavailable. Its first output is this I.
    if NOT FClosedGroup then Inc(Anchor.FFirstFrame, FFirstReference);
    FAnchors.Add(Anchor);
  end;
  if FKnownFrames > High(Int64) - FGroupCount then Fail('Displayed-frame count overflow');
  Inc(FKnownFrames, FGroupCount);
  FHaveGroup:=False;
end;

procedure TMediaMPEG2FrameIndex.FinishCode(ANextOffset: Int64);
var
  Payload: Int64;
  Reference, Kind: Integer;
begin
  if FCode < 0 then Exit;
  Payload:=ANextOffset - FCodeOffset - 4;
  case FCode of
    $B3:
    begin
      if Payload < 8 then Fail('Truncated sequence header');
      FPendingSequence:=FCodeOffset;
      FSequenceExtension:=False;
      if FHaveGroup AND (FGroupCount = 0) then
      begin
        FGroupSequence:=FCodeOffset;
        FGroupSequenceExtension:=False;
        FPendingSequence:=-1;
      end;
    end;

    $B8:
    begin
      if Payload < 4 then Fail('Truncated GOP header');
      FinishGroup;
      FHaveGroup:=True;
      FClosedGroup:=(FHeader[3] AND $40) <> 0;
      FGroupCount:=0;
      FFirstReference:=0;
      FGroupSequence:=FPendingSequence;
      FGroupSequenceExtension:=FSequenceExtension;
      FPendingSequence:=-1;
      FillChar(FPictureKinds, SizeOf(FPictureKinds), 0);
    end;

    $00:
    begin
      if Payload < 4 then Fail('Truncated picture header');
      if NOT FHaveGroup OR FNeedsPictureExtension then Fail('Picture needs a GOP and a complete preceding picture extension');
      Reference:=(Integer(FHeader[0]) SHL 2) OR (FHeader[1] SHR 6);
      Kind:=(FHeader[1] SHR 3) AND 7;
      if (Kind < 1) OR (Kind > 3) OR (FPictureKinds[Reference] <> 0) then Fail('Invalid picture type or duplicate temporal reference');
      if FGroupCount = 0 then
      begin
        if Kind <> 1 then Fail('Each GOP must begin with an I picture');
        FFirstReference:=Reference;
      end else if Kind = 1 then Fail('An additional I picture requires its own GOP');
      if FGroupCount >= Length(FPictureKinds) then Fail('GOP exceeds temporal-reference range');
      FPictureKinds[Reference]:=Byte(Kind);
      Inc(FGroupCount);
      FNeedsPictureExtension:=True;
    end;

    $B5:
    begin
      if Payload < 1 then Fail('Truncated extension header');
      case FHeader[0] SHR 4 of
        1:
        begin
          if Payload < 6 then Fail('Truncated sequence extension');
          FSequenceExtension:=True;
          if FHaveGroup AND (FGroupCount = 0) AND (FGroupSequence >= 0) then FGroupSequenceExtension:=True;
        end;

        8:
        begin
          if (Payload < 5) OR NOT FNeedsPictureExtension then Fail('Truncated or misplaced picture extension');
          if ((FHeader[2] AND 3) <> 3) OR ((FHeader[3] AND 2) <> 0) then
            Fail('Indexed input requires frame pictures without repeat-first-field');
          FNeedsPictureExtension:=False;
        end;
      end;
    end;
  end;
end;

procedure TMediaMPEG2FrameIndex.ReadByte(AValue: Byte);
begin
  // Explicit masking avoids checked-build overflow on the rolling start code.
  FShift:=((FShift AND $00FFFFFF) SHL 8) OR AValue;
  if (FShift AND $FFFFFF00) = $00000100 then
  begin
    FinishCode(FPosition - 3);
    FCode:=AValue;
    FCodeOffset:=FPosition - 3;
    FHeaderCount:=0;
  end else if (FCode >= 0) AND (FHeaderCount < Length(FHeader)) then
  begin
    FHeader[FHeaderCount]:=AValue;
    Inc(FHeaderCount);
  end;
  Inc(FPosition);
end;

procedure TMediaMPEG2FrameIndex.ScanThrough(AFrame: Int64; const AToken: IMediaCancellationToken);
var
  Buffer: Array[0..65535] of Byte;
  Count, I: Integer;
begin
  if FInvalid then raise EFFmpegMediaError.Create(mecInvalidState, 'MPEG-2 index', 'Index input has failed validation');
  if AFrame < 0 then raise EFFmpegMediaError.Create(mecInvalidSettings, 'MPEG-2 index', 'Displayed-frame ordinal must be nonnegative');
  while NOT FComplete AND (FKnownFrames <= AFrame) do
  begin
    // Cancellation stays outside the invalidation guard so a later request
    // can resume the validated scan at the next chunk, without rescanning.
    if Assigned(AToken) then AToken.ThrowIfCancellationRequested('Index MPEG-2 pictures');
    try
      if FInput.Size <> FSize then Fail('Input size changed while indexing');
      if FPosition = FSize then
      begin
        FinishCode(FSize);
        FinishGroup;
        if (FAnchors.Count = 0) OR (FAnchors[0].FFirstFrame <> 0) then Fail('No independently decodable initial sequence');
        FComplete:=True;
      end else
      begin
        if FInput.Seek(FPosition, soBeginning) <> FPosition then Fail('Input seek did not reach the requested byte');
        Count:=SizeOf(Buffer);
        if Count > FSize - FPosition then Count:=Integer(FSize - FPosition);
        Count:=FInput.Read(Buffer, Count);
        if (Count <= 0) OR (Count > SizeOf(Buffer)) OR (Count > FSize - FPosition) then
          raise EFFmpegMediaError.Create(mecInputOutput, 'MPEG-2 index', 'Input returned an invalid or premature read');
        for I:=0 to Count - 1 do ReadByte(Buffer[I]);
      end;
    except
      FInvalid:=True;
      raise;
    end;
  end;
end;

function TMediaMPEG2FrameIndex.AnchorFor(AFrame: Int64): TMediaMPEG2Anchor;
var
  First, Last, Middle, Best: Integer;
begin
  Result:=Default(TMediaMPEG2Anchor);
  if FInvalid OR (AFrame < 0) OR (AFrame >= FKnownFrames) OR (FAnchors.Count = 0) then
    raise EFFmpegMediaError.Create(mecInvalidState, 'MPEG-2 index', 'Scan through the requested displayed frame before choosing a restart');
  First:=0;
  Last:=FAnchors.Count - 1;
  Best:=-1;
  while First <= Last do
  begin
    Middle:=First + (Last - First) DIV 2;
    if FAnchors[Middle].FFirstFrame <= AFrame then
    begin
      Best:=Middle;
      First:=Middle + 1;
    end else Last:=Middle - 1;
  end;
  if Best < 0 then raise EFFmpegMediaError.Create(mecDecode, 'MPEG-2 index', 'No restart precedes the requested displayed frame');
  Result:=FAnchors[Best];
end;

end.
