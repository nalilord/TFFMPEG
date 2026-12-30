unit TFFmpeg.Media.Decoder;

interface

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Packets;

type
  // Work a decoder leaves out to keep up; each value includes the ones before it.
  // Skipped pictures are not delivered.
  TMediaSkip = (mskNothing, mskNonReference, mskBidirectional, mskNonKeyframes);

  TMediaDecoderSettings = record
  private
    FDecoderName: String;
    FThreads: Integer;
    FSkipFrames: TMediaSkip;
    FSkipLoopFilter: TMediaSkip;
    FAllowUnusedOptions: Boolean;
    FMaxPixels: Int64;
    FOptions: TMediaOptions;
    function GetOptions: TMediaOptions;
    procedure SetOptions(const AValue: TMediaOptions);
  public
    class function Default: TMediaDecoderSettings; static;
    procedure Validate;
    // A certain FFmpeg decoder, such as libdav1d. Empty takes the codec's default.
    property DecoderName: String read FDecoderName write FDecoderName;
    // Zero uses all processors. More threads hold more pictures back; one delivers
    // each picture as early as the codec allows.
    property Threads: Integer read FThreads write FThreads;
    property SkipFrames: TMediaSkip read FSkipFrames write FSkipFrames;
    // Faster, but errors add up until the next keyframe.
    property SkipLoopFilter: TMediaSkip read FSkipLoopFilter write FSkipLoopFilter;
    property MaxPixels: Int64 read FMaxPixels write FMaxPixels;
    // Raw decoder options with the scope mosDecoder.
    property Options: TMediaOptions read GetOptions write SetOptions;
    // Keep a shared option list across decoders. By default an option that
    // the selected decoder does not consume is an error. Bad values still fail.
    property AllowUnusedOptions: Boolean read FAllowUnusedOptions write FAllowUnusedOptions;
  end;

  // Decodes packets step by step; see its descendants for the output. Thread-confined, though codec threads may work
  // behind it. An error from Submit or Receive concerns the packet at fault:
  // decoding can go on with the next one.
  IMediaDecoder = interface
    ['{0C4B8E52-7F1D-4E36-9A2B-D85C3E7F6A10}']
    function GetFormat: IMediaTrackFormat;
    function GetDecoderName: String;
    // On success the caller can release its packet immediately, even when codec
    // threads still need the payload. The codec keeps its own data references.
    // False when output must be received first. The packet is then not taken and
    // must be submitted again. Packets with a different format, such as new codec
    // headers, continue after the pictures before them.
    function Submit(const APacket: IMediaPacket): Boolean;
    // The input ends: Receive then delivers what is held back, and then mssEnd.
    procedure Finish;
    // Drops everything held back, after a seek or to go on after Finish.
    procedure Reset;
    // Of the packet submitted last.
    property Format: IMediaTrackFormat read GetFormat;
    property DecoderName: String read GetDecoderName;
  end;

  IMediaVideoDecoder = interface(IMediaDecoder)
    ['{61E3F0B9-28C4-4D7A-B85F-9A1D0C7E4F26}']
    // Pictures in the decoder's own layout, in presentation order and with the
    // times of the packets. Unlike a reader's, they are not moved to a start of zero.
    function Receive(out APicture: IMediaPicture): TMediaStepStatus;
  end;

  IMediaAudioDecoder = interface(IMediaDecoder)
    ['{D94B27A6-0E5F-43C1-A7D8-51F6B3C08E72}']
    // Sound as the codec makes it, often planar and in small buffers. Times are
    // those of the packets, so coarse containers such as Matroska round them;
    // IMediaAudioConverter evens that out.
    function Receive(out ASound: IMediaSound): TMediaStepStatus;
  end;

  TMediaDecoder = class sealed
  public
    class function CreateVideo(const AFormat: IMediaTrackFormat): IMediaVideoDecoder; overload; static;
    class function CreateVideo(const AFormat: IMediaTrackFormat; const ASettings: TMediaDecoderSettings): IMediaVideoDecoder; overload; static;
    class function CreateAudio(const AFormat: IMediaTrackFormat): IMediaAudioDecoder; overload; static;
    // Settings for pictures must keep their defaults.
    class function CreateAudio(const AFormat: IMediaTrackFormat; const ASettings: TMediaDecoderSettings): IMediaAudioDecoder; overload; static;
  end;

implementation

uses
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Internal.Decoder;

class function TMediaDecoderSettings.Default: TMediaDecoderSettings;
begin
  Result.FDecoderName:='';
  Result.FThreads:=0;
  Result.FSkipFrames:=mskNothing;
  Result.FSkipLoopFilter:=mskNothing;
  Result.FMaxPixels:=MEDIA_MAX_PIXELS;
  Result.FOptions:=nil;
  Result.FAllowUnusedOptions:=False;
end;

function TMediaDecoderSettings.GetOptions: TMediaOptions;
begin
  Result:=Copy(FOptions);
end;

procedure TMediaDecoderSettings.SetOptions(const AValue: TMediaOptions);
begin
  FOptions:=Copy(AValue);
end;

procedure TMediaDecoderSettings.Validate;
var
  I: Integer;
begin
  if (FThreads < 0) OR (FThreads > 256) OR (FMaxPixels < 1) OR (FMaxPixels > MEDIA_MAX_PIXELS) OR (Pos(#0, FDecoderName) > 0) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Validate decoder', '0 to 256 threads and a pixel limit up to the library''s are required');
  for I:=0 to Length(FOptions) - 1 do
    if (FOptions[I].Scope <> mosDecoder) OR (FOptions[I].Key = '') OR (Pos(#0, FOptions[I].Key + FOptions[I].Value) > 0) then
      raise EFFmpegMediaError.Create(mecInvalidSettings, 'Validate decoder', 'Options need a name and the scope mosDecoder');
end;

class function TMediaDecoder.CreateVideo(const AFormat: IMediaTrackFormat): IMediaVideoDecoder;
begin
  Result:=CreateVideo(AFormat, TMediaDecoderSettings.Default);
end;

class function TMediaDecoder.CreateVideo(const AFormat: IMediaTrackFormat; const ASettings: TMediaDecoderSettings): IMediaVideoDecoder;
begin
  Result:=OpenVideoDecoder(AFormat, ASettings);
end;

class function TMediaDecoder.CreateAudio(const AFormat: IMediaTrackFormat): IMediaAudioDecoder;
begin
  Result:=CreateAudio(AFormat, TMediaDecoderSettings.Default);
end;

class function TMediaDecoder.CreateAudio(const AFormat: IMediaTrackFormat; const ASettings: TMediaDecoderSettings): IMediaAudioDecoder;
begin
  Result:=OpenAudioDecoder(AFormat, ASettings);
end;

end.
