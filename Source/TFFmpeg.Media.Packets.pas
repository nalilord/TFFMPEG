unit TFFmpeg.Media.Packets;

interface

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Control,
  TFFmpeg.Media.Reader;

type
  // Immutable description of one encoded track: everything a decoder or
  // multiplexer must know besides the packets themselves.
  IMediaTrackFormat = interface
    ['{5B0C2A6E-7C1D-4C0B-9B0E-3F6B0E0C6A11}']
    function GetKind: TMediaKind;
    function GetCodecName: String;
    function GetTimeBase: TMediaRate;
    function GetWidth: Integer;
    function GetHeight: Integer;
    function GetFrameRate: TMediaRate;
    function GetPixelAspect: TMediaRate;
    function GetSampleRate: Integer;
    function GetChannels: Integer;
    function GetBitRate: Int64;
    // Codec headers, such as H.264 parameter sets. May be empty.
    function CopyExtraData: TBytes;
    property Kind: TMediaKind read GetKind;
    property CodecName: String read GetCodecName;
    // Unit of all tick values in this track's packets, in seconds.
    property TimeBase: TMediaRate read GetTimeBase;
    property Width: Integer read GetWidth;
    property Height: Integer read GetHeight;
    property FrameRate: TMediaRate read GetFrameRate;
    property PixelAspect: TMediaRate read GetPixelAspect;
    property SampleRate: Integer read GetSampleRate;
    property Channels: Integer read GetChannels;
    property BitRate: Int64 read GetBitRate;
  end;

  // Immutable encoded data. Ticks are exact; the time functions round them to
  // microseconds. Decode order differs from presentation order with B-frames.
  IMediaPacket = interface
    ['{E0C5C1B4-63B7-4E0A-8C3B-0A0F7B9C5D22}']
    function GetFormat: IMediaTrackFormat;
    function GetStreamIndex: Integer;
    function GetPresentationTicks: TMediaOptionalInt64;
    function GetDecodeTicks: TMediaOptionalInt64;
    function GetDurationTicks: Int64;
    function GetKeyframe: Boolean;
    function GetSize: Integer;
    function PresentationTime: TMediaTime;
    function DecodeTime: TMediaTime;
    function Duration: TMediaTime;
    function CopyBytes: TBytes;
    property Format: IMediaTrackFormat read GetFormat;
    // Source stream for packets from a reader, otherwise -1.
    property StreamIndex: Integer read GetStreamIndex;
    property PresentationTicks: TMediaOptionalInt64 read GetPresentationTicks;
    property DecodeTicks: TMediaOptionalInt64 read GetDecodeTicks;
    // Zero when unknown.
    property DurationTicks: Int64 read GetDurationTicks;
    property Keyframe: Boolean read GetKeyframe;
    // An encoder may end with an empty packet that only updates codec headers.
    property Size: Integer read GetSize;
  end;

  // Encoded data that can be read in place. Every packet of this library is one.
  IMediaPacketData = interface(IMediaPacket)
    ['{A5D30C8E-7F42-4B19-93E6-4C1B8F2D7A08}']
    function GetData: Pointer;
    // Valid as long as the packet is referenced; Size bytes. Only for reading. Nil
    // for an empty packet.
    property Data: Pointer read GetData;
  end;

  // Receives packets in decode order, for example from an encoder.
  IMediaPacketSink = interface
    ['{1D6F3E0A-2B0D-4B6C-A4B6-5C1B7E3D9F33}']
    procedure SubmitPacket(const APacket: IMediaPacket);
    // The encoder has finished and delivered everything.
    procedure EndPackets;
  end;

  // Per-channel samples from an audio track. Zero when not specified.
  TMediaAudioTiming = record
    FrameSamples: Integer;
    InitialPadding: Integer;
    TrailingPadding: Integer;
    SeekPreroll: Integer;
  end;

  // Flags and sample trimming travel with the packet, outside its payload.
  // Discard packets may still be needed to decode the following samples.
  TMediaPacketDetails = record
    Corrupt: Boolean;
    Discard: Boolean;
    Disposable: Boolean;
    HasAudioTrim: Boolean;
    SkipStart: Cardinal;
    SkipEnd: Cardinal;
    // Reasons 0 and 1 mean padding and decoder convergence respectively.
    StartReason: Byte;
    EndReason: Byte;
    // Keep the original packet when any of these are set.
    ConfigurationChanged: Boolean;
    ParametersChanged: Boolean;
    Encrypted: Boolean;
    HasOtherData: Boolean;
  end;

  // Describes tracks encoded elsewhere. Codec names are FFmpeg codec names,
  // such as h264, hevc, aac or dvb_subtitle, not encoder names.
  TMediaTrackFormats = class sealed
  public
    class function Video(const ACodecName: String; AWidth, AHeight: Integer; const AFrameRate, ATimeBase: TMediaRate;
      const AExtraData: TBytes = nil): IMediaTrackFormat; static;
    class function Audio(const ACodecName: String; ASampleRate, AChannels: Integer; const ATimeBase: TMediaRate;
      const AExtraData: TBytes = nil): IMediaTrackFormat; overload; static;
    // Fixed frame size and encoder delay in samples per channel, zero when unknown.
    class function Audio(const ACodecName: String; ASampleRate, AChannels: Integer; const ATimeBase: TMediaRate;
      const AExtraData: TBytes; AFrameSamples, AInitialPadding: Integer): IMediaTrackFormat; overload; static;
    // For decoding audio or video when the headers describe the picture or
    // sound. Pass the codec initialization bytes, without a container header.
    // Read dimensions, sample rate and channel layout from the decoded output.
    class function DecoderInput(AKind: TMediaKind; const ACodecName: String; const ATimeBase: TMediaRate;
      const AExtraData: TBytes): IMediaTrackFormat; static;
    class function AudioTiming(const AFormat: IMediaTrackFormat): TMediaAudioTiming; static;
    // The opening video parameters signal PQ or HLG. False also covers
    // formats without this information. Pictures can carry later changes.
    class function HasHDRTransfer(const AFormat: IMediaTrackFormat): Boolean; static;
    // Subtitles and data.
    class function Other(const ACodecName: String; const ATimeBase: TMediaRate;
      const AExtraData: TBytes = nil): IMediaTrackFormat; static;
  end;

  TMediaPackets = class sealed
  public
    // Copies the bytes. Times are ticks of the format's time base.
    class function Create(const AFormat: IMediaTrackFormat; const ABytes: TBytes; const APresentationTicks, ADecodeTicks: TMediaOptionalInt64;
      ADurationTicks: Int64; AKeyframe: Boolean): IMediaPacket; overload; static;
    class function Create(const AFormat: IMediaTrackFormat; AData: Pointer; ASize: Integer; const APresentationTicks, ADecodeTicks: TMediaOptionalInt64;
      ADurationTicks: Int64; AKeyframe: Boolean): IMediaPacket; overload; static;
    // Preserves the three flags and audio trimming. Rejects side data
    // that cannot be reconstructed from the public fields.
    class function Create(const AFormat: IMediaTrackFormat; AData: Pointer; ASize: Integer; const APresentationTicks, ADecodeTicks: TMediaOptionalInt64;
      ADurationTicks: Int64; AKeyframe: Boolean; const ADetails: TMediaPacketDetails): IMediaPacket; overload; static;
    class function Details(const APacket: IMediaPacket): TMediaPacketDetails; static;
    // Copies only packets of the application's own classes.
    class function Data(const APacket: IMediaPacket): IMediaPacketData; static;
  end;

  // Reads encoded packets of every stream in file order, without decoding.
  // Thread-confined. Times are those of the source; decode times it does not
  // store, as in Matroska, are derived unless KeepMissingDecodeTimes is set.
  IMediaPacketReader = interface
    ['{8E5B7F1C-94A2-4B0F-8D7E-6A2C4F0E1B44}']
    function GetInfo: TMediaInfo;
    function GetFormat(AStreamIndex: Integer): IMediaTrackFormat;
    function ReadPacket(out APacket: IMediaPacket): TMediaReadStatus;
    // Delivers only these streams from now on and leaves the others out while
    // reading, which saves time. An empty list delivers every stream again.
    procedure SelectStreams(const AStreams: Array of Integer);
    // The picture attached to a music file or film, the front cover if there are
    // several, or nil. Its bytes are a whole image file, such as JPEG. Does not
    // depend on the position or on the selected streams.
    function Cover: IMediaPacket;
    // Continues at the last video keyframe at or before a time counted from the
    // start, or at that time in sources without video. Only selected video counts.
    procedure Seek(const APosition: TMediaTime); overload;
    // The same by any one selected stream: continues with its last packet that
    // begins at or before the time and can be decoded on its own. Other streams go
    // on from there, video not always with a keyframe. Subtitles are searched up
    // to a minute back. Without such a packet, reading goes on at the time itself.
    procedure Seek(const APosition: TMediaTime; AStreamIndex: Integer); overload;
    procedure Close;
    property Info: TMediaInfo read GetInfo;
    property Formats[AStreamIndex: Integer]: IMediaTrackFormat read GetFormat;
  end;

  // Optional on a packet reader. Info remains the opening snapshot. For
  // changing tags such as radio titles, query between reads on the same thread.
  // -1 selects the container, otherwise give a stream index. A detached copy
  // stays valid across further reads and after Close.
  IMediaPacketMetadata = interface
    ['{80220A51-A943-47EA-86EE-80433D301E70}']
    function CurrentMetadata(AStreamIndex: Integer = -1): TMediaMetadata;
  end;

  TMediaPacketReader = class sealed
  public
    class function OpenFile(const AFilename: String; const AToken: IMediaCancellationToken = nil): IMediaPacketReader; overload; static;
    class function OpenFile(const AFilename: String; const ASettings: TMediaInputSettings;
      const AToken: IMediaCancellationToken = nil): IMediaPacketReader; overload; static;
    class function OpenURL(const AURL: String; const ASettings: TMediaInputSettings;
      const AToken: IMediaCancellationToken = nil): IMediaPacketReader; static;
  end;

implementation

uses
  TFFmpeg.Media.Internal.Packets;

class function TMediaTrackFormats.Video(const ACodecName: String; AWidth, AHeight: Integer; const AFrameRate, ATimeBase: TMediaRate;
  const AExtraData: TBytes): IMediaTrackFormat;
begin
  Result:=CreateTrackFormat(mkVideo, ACodecName, AWidth, AHeight, 0, 0, AFrameRate, ATimeBase, AExtraData);
end;

class function TMediaTrackFormats.Audio(const ACodecName: String; ASampleRate, AChannels: Integer; const ATimeBase: TMediaRate;
  const AExtraData: TBytes): IMediaTrackFormat;
begin
  Result:=Audio(ACodecName, ASampleRate, AChannels, ATimeBase, AExtraData, 0, 0);
end;

class function TMediaTrackFormats.Audio(const ACodecName: String; ASampleRate, AChannels: Integer; const ATimeBase: TMediaRate;
  const AExtraData: TBytes; AFrameSamples, AInitialPadding: Integer): IMediaTrackFormat;
begin
  Result:=CreateTrackFormat(mkAudio, ACodecName, 0, 0, ASampleRate, AChannels, TMediaRate.Unknown, ATimeBase,
    AExtraData, AFrameSamples, AInitialPadding);
end;

class function TMediaTrackFormats.DecoderInput(AKind: TMediaKind; const ACodecName: String; const ATimeBase: TMediaRate;
  const AExtraData: TBytes): IMediaTrackFormat;
begin
  Result:=CreateDecoderInput(AKind, ACodecName, ATimeBase, AExtraData);
end;

class function TMediaTrackFormats.HasHDRTransfer(const AFormat: IMediaTrackFormat): Boolean;
begin
  Result:=TrackHasHDRTransfer(AFormat);
end;

class function TMediaTrackFormats.AudioTiming(const AFormat: IMediaTrackFormat): TMediaAudioTiming;
begin
  Result:=ReadAudioTiming(AFormat);
end;

class function TMediaTrackFormats.Other(const ACodecName: String; const ATimeBase: TMediaRate;
  const AExtraData: TBytes): IMediaTrackFormat;
begin
  Result:=CreateTrackFormat(mkUnknown, ACodecName, 0, 0, 0, 0, TMediaRate.Unknown, ATimeBase, AExtraData);
end;

class function TMediaPackets.Create(const AFormat: IMediaTrackFormat; const ABytes: TBytes;
  const APresentationTicks, ADecodeTicks: TMediaOptionalInt64; ADurationTicks: Int64; AKeyframe: Boolean): IMediaPacket;
begin
  Result:=CreatePacketCopy(AFormat, ABytes, APresentationTicks, ADecodeTicks, ADurationTicks, AKeyframe);
end;

class function TMediaPackets.Create(const AFormat: IMediaTrackFormat; AData: Pointer; ASize: Integer;
  const APresentationTicks, ADecodeTicks: TMediaOptionalInt64; ADurationTicks: Int64; AKeyframe: Boolean): IMediaPacket;
begin
  Result:=CreatePacketMemory(AFormat, AData, ASize, APresentationTicks, ADecodeTicks, ADurationTicks, AKeyframe);
end;

class function TMediaPackets.Create(const AFormat: IMediaTrackFormat; AData: Pointer; ASize: Integer;
  const APresentationTicks, ADecodeTicks: TMediaOptionalInt64; ADurationTicks: Int64; AKeyframe: Boolean;
  const ADetails: TMediaPacketDetails): IMediaPacket;
begin
  Result:=CreatePacketWithDetails(AFormat, AData, ASize, APresentationTicks, ADecodeTicks, ADurationTicks, AKeyframe, ADetails);
end;

class function TMediaPackets.Details(const APacket: IMediaPacket): TMediaPacketDetails;
begin
  Result:=ReadPacketDetails(APacket);
end;

class function TMediaPackets.Data(const APacket: IMediaPacket): IMediaPacketData;
begin
  Result:=OpenPacketData(APacket);
end;

class function TMediaPacketReader.OpenFile(const AFilename: String; const AToken: IMediaCancellationToken): IMediaPacketReader;
begin
  Result:=OpenFile(AFilename, TMediaInputSettings.Default, AToken);
end;

class function TMediaPacketReader.OpenFile(const AFilename: String; const ASettings: TMediaInputSettings;
  const AToken: IMediaCancellationToken): IMediaPacketReader;
begin
  Result:=OpenPacketReader(AFilename, False, ASettings, AToken);
end;

class function TMediaPacketReader.OpenURL(const AURL: String; const ASettings: TMediaInputSettings;
  const AToken: IMediaCancellationToken): IMediaPacketReader;
begin
  Result:=OpenPacketReader(AURL, True, ASettings, AToken);
end;

end.
