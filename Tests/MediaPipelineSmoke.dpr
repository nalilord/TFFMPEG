program MediaPipelineSmoke;

{$APPTYPE CONSOLE}

uses
{$IFDEF FPC}
  {$IFDEF UNIX}
  cthreads,
  {$ENDIF}
  SysUtils,
  Math,
{$ELSE}
  System.SysUtils,
  System.Math,
{$ENDIF}
  libavcodec_codec_par,
  libavcodec_packet,
  libavutil_frame,
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Decoder,
  TFFmpeg.Media.Frames,
  TFFmpeg.Media.Interop,
  TFFmpeg.Media.Packets,
  TFFmpeg.Media.Reader,
  TFFmpeg.Media.Transform,
  TFFmpeg.Media.Writer,
  MediaTestSupport;

const
  PICTURE_COUNT = 40;

type
  TPictures = Array of IMediaPicture;
  TPackets = Array of IMediaPacket;

  // An application's own frame class, which knows nothing of IMediaPicture.
  TOwnFrame = class(TInterfacedObject, IMediaSample, IMediaVideoFrame)
  public
    function GetKind: TMediaKind;
    function GetStreamIndex: Integer;
    function GetTimestamp: TMediaTime;
    function GetDuration: TMediaTime;
    function GetFormatChanged: Boolean;
    function CopyBytes: TBytes;
    function GetWidth: Integer;
    function GetHeight: Integer;
    function GetStride: Integer;
    function GetPixelFormat: TMediaPixelFormat;
  end;

var
  Directory: TMediaTestDirectory;

procedure Check(ACondition: Boolean; const AMessage: String);
begin
  if NOT ACondition then
    raise Exception.Create(AMessage);
end;

function TOwnFrame.GetKind: TMediaKind;
begin
  Result:=mkVideo;
end;

function TOwnFrame.GetStreamIndex: Integer;
begin
  Result:=3;
end;

function TOwnFrame.GetTimestamp: TMediaTime;
begin
  Result:=TMediaTime.FromMicroseconds(-5);
end;

function TOwnFrame.GetDuration: TMediaTime;
begin
  Result:=TMediaTime.Unknown;
end;

function TOwnFrame.GetFormatChanged: Boolean;
begin
  Result:=False;
end;

function TOwnFrame.CopyBytes: TBytes;
var
  I: Integer;
begin
  Result:=nil;
  SetLength(Result, 2 * 2 * 4);
  for I:=0 to High(Result) do
    Result[I]:=I;
end;

function TOwnFrame.GetWidth: Integer;
begin
  Result:=2;
end;

function TOwnFrame.GetHeight: Integer;
begin
  Result:=2;
end;

function TOwnFrame.GetStride: Integer;
begin
  Result:=8;
end;

function TOwnFrame.GetPixelFormat: TMediaPixelFormat;
begin
  Result:=mpfBGRA32;
end;

function SameBytes(const ALeft, ARight: TBytes): Boolean;
begin
  Result:=(Length(ALeft) = Length(ARight)) AND ((Length(ALeft) = 0) OR CompareMem(@ALeft[0], @ARight[0], Length(ALeft)));
end;

// Reads the picture through its planes, as CopyBytes lays it out.
function PlaneBytes(const APlanes: TMediaPicturePlanes): TBytes;
var
  I, Row, Offset, Total: Integer;
begin
  Total:=0;
  for I:=0 to APlanes.Count - 1 do
    Inc(Total, APlanes.Planes[I].RowBytes * APlanes.Planes[I].Rows);
  Result:=nil;
  SetLength(Result, Total);
  Offset:=0;
  for I:=0 to APlanes.Count - 1 do
    for Row:=0 to APlanes.Planes[I].Rows - 1 do
    begin
      Move((PByte(APlanes.Planes[I].Data) + NativeInt(Row) * APlanes.Planes[I].Stride)^, Result[Offset], APlanes.Planes[I].RowBytes);
      Inc(Offset, APlanes.Planes[I].RowBytes);
    end;
end;

function Moving(AIndex, AWidth, AHeight: Integer): IMediaVideoFrame;
var
  Bytes: TBytes;
  X, Y, At: Integer;
begin
  Bytes:=nil;
  SetLength(Bytes, AWidth * AHeight * 3 DIV 2);
  for Y:=0 to AHeight - 1 do
    for X:=0 to AWidth - 1 do
      Bytes[Y * AWidth + X]:=16 + (X * 2 + Y + AIndex * 5) MOD 200;
  At:=AWidth * AHeight;
  for Y:=0 to AHeight DIV 2 - 1 do
    for X:=0 to AWidth DIV 2 - 1 do
    begin
      Bytes[At + Y * (AWidth DIV 2) + X]:=64 + (X + AIndex) MOD 128;
      Bytes[At + At DIV 4 + Y * (AWidth DIV 2) + X]:=64 + (Y * 2) MOD 128;
    end;
  Result:=TMediaFrames.CopyVideo(Bytes, AWidth, AHeight, AWidth, mpfYUV420P, TMediaTime.FromMicroseconds(Int64(AIndex) * 40000));
end;

procedure MakeSource(const AFilename: String; AWidth, AHeight: Integer);
var
  Settings: TMediaWriterSettings;
  Video: TMediaVideoEncoding;
  Writer: IMediaWriter;
  I: Integer;
begin
  Settings:=TMediaWriterSettings.H264MP4(AWidth, AHeight, TMediaRate.Create(25, 1));
  Settings.MuxerName:='matroska';
  Video:=TMediaVideoEncoding.Create(mvcMPEG2, AWidth, AHeight, TMediaRate.Create(25, 1));
  Video.BitRate:=3000000;
  Video.PixelAspect:=TMediaRate.Create(16, 11);
  Video.Options:=[TMediaOption.Create(mosEncoder, 'bf', '2'), TMediaOption.Create(mosEncoder, 'g', '12')];
  Settings.Video:=Video;
  Writer:=TMediaWriter.OpenFile(AFilename, Settings);
  for I:=0 to PICTURE_COUNT - 1 do
    Writer.SubmitVideo(Moving(I, AWidth, AHeight));
  Writer.Finish;
end;

function ReadPackets(const AFilename: String): TPackets;
var
  Reader: IMediaPacketReader;
  Packet: IMediaPacket;
begin
  Result:=nil;
  Reader:=TMediaPacketReader.OpenFile(AFilename);
  while Reader.ReadPacket(Packet) = mrsSample do
  begin
    SetLength(Result, Length(Result) + 1);
    Result[High(Result)]:=Packet;
  end;
  Reader.Close;
end;

procedure Take(const ADecoder: IMediaVideoDecoder; AExpected: TMediaStepStatus; var APictures: TPictures);
var
  Picture: IMediaPicture;
  Status: TMediaStepStatus;
begin
  repeat
    Status:=ADecoder.Receive(Picture);
    Check(Assigned(Picture) = (Status = mssOutput), 'Picture and status disagree');
    if Status <> mssOutput then
      Break;
    SetLength(APictures, Length(APictures) + 1);
    APictures[High(APictures)]:=Picture;
  until False;
  Check(Status = AExpected, 'Unexpected step status');
end;

procedure Feed(const ADecoder: IMediaVideoDecoder; const APackets: TPackets; var APictures: TPictures);
var
  I: Integer;
begin
  for I:=0 to High(APackets) do
    if NOT ADecoder.Submit(APackets[I]) then
    begin
      Take(ADecoder, mssNeedsInput, APictures);
      Check(ADecoder.Submit(APackets[I]), 'A drained decoder refused a packet');
    end;
end;

function DecodeAll(const APackets: TPackets; const ASettings: TMediaDecoderSettings): TPictures;
var
  Decoder: IMediaVideoDecoder;
begin
  Result:=nil;
  Decoder:=TMediaDecoder.CreateVideo(APackets[0].Format, ASettings);
  Feed(Decoder, APackets, Result);
  Decoder.Finish;
  Take(Decoder, mssEnd, Result);
  Take(Decoder, mssEnd, Result);
end;

// Everything the decoder came from is gone here; the pictures must still be right.
procedure CheckDecoding(const AFilename: String; const APictures: TPictures);
var
  Reader: IMediaReader;
  Settings: TMediaReaderSettings;
  Sample: IMediaSample;
  Frame: IMediaVideoFrame;
  Reference: TBytes;
  I: Integer;
begin
  Check(Length(APictures) = PICTURE_COUNT, Format('%d instead of %d pictures', [Length(APictures), PICTURE_COUNT]));
  Settings:=TMediaReaderSettings.Default;
  Settings.PixelFormat:=mpfNative;
  Reader:=TMediaReader.OpenFile(AFilename, Settings);
  for I:=0 to High(APictures) do
  begin
    Check(Reader.ReadSample(Sample) = mrsSample, 'The reader ended early');
    Frame:=Sample AS IMediaVideoFrame;
    Reference:=Frame.CopyBytes;
    Check(SameBytes(APictures[I].CopyBytes, Reference), Format('Picture %d differs from the reader''s', [I]));
    Check(SameBytes(PlaneBytes(APictures[I].Planes), Reference), Format('The planes of picture %d differ', [I]));
    Check(APictures[I].Timestamp.Microseconds = I * 40000, Format('Picture %d has the wrong time', [I]));
    Check(TMediaTime.FromTicks(APictures[I].PresentationTicks.Value, APictures[I].TimeBase).Microseconds = I * 40000, 'Ticks and time disagree');
    Check((APictures[I].PixelAspect.Numerator = 16) AND (APictures[I].PixelAspect.Denominator = 11), 'Wrong pixel aspect');
    Check((APictures[I].FormatName = 'yuv420p') AND (APictures[I].Planes.Count = 3), 'Wrong layout');
    Check(NOT APictures[I].Damaged AND (APictures[I].Scan = mscProgressive), 'Wrong picture flags');
  end;
  Check(APictures[0].Keyframe AND NOT APictures[1].Keyframe, 'Wrong keyframe marks');
end;

procedure CheckSteps(const APackets, AOther: TPackets);
var
  Decoder: IMediaVideoDecoder;
  Settings: TMediaDecoderSettings;
  Pictures, Again: TPictures;
  I: Integer;
  Refused: Boolean;
begin
  // One thread, and continuing after the end.
  Settings:=TMediaDecoderSettings.Default;
  Settings.Threads:=1;
  Decoder:=TMediaDecoder.CreateVideo(APackets[0].Format, Settings);
  Pictures:=nil;
  Take(Decoder, mssNeedsInput, Pictures);
  Feed(Decoder, APackets, Pictures);
  Decoder.Finish;
  Refused:=False;
  try
    Decoder.Submit(APackets[0]);
  except
    on E: EFFmpegMediaError do
      Refused:=E.Category = mecInvalidState;
  end;
  Check(Refused, 'A finished decoder took a packet');
  Take(Decoder, mssEnd, Pictures);
  Check(Length(Pictures) = PICTURE_COUNT, 'One thread lost pictures');
  Decoder.Reset;
  Again:=nil;
  Feed(Decoder, APackets, Again);
  Decoder.Finish;
  Take(Decoder, mssEnd, Again);
  Check(Length(Again) = PICTURE_COUNT, 'Lost pictures after a reset');
  for I:=0 to PICTURE_COUNT - 1 do
    Check(SameBytes(Pictures[I].CopyBytes, Again[I].CopyBytes), 'A reset changed the pictures');

  // Only keyframes: 0, 12, 24, 36.
  Settings.SkipFrames:=mskNonKeyframes;
  Pictures:=DecodeAll(APackets, Settings);
  Check(Length(Pictures) = 4, Format('%d instead of 4 keyframes', [Length(Pictures)]));
  for I:=0 to High(Pictures) do
    Check(Pictures[I].Keyframe, 'Skipping let another picture through');

  // Another format in the middle loses nothing of either.
  Decoder:=TMediaDecoder.CreateVideo(APackets[0].Format);
  Pictures:=nil;
  Feed(Decoder, APackets, Pictures);
  Feed(Decoder, AOther, Pictures);
  Decoder.Finish;
  Take(Decoder, mssEnd, Pictures);
  Check(Length(Pictures) = 2 * PICTURE_COUNT, Format('%d pictures with a format change', [Length(Pictures)]));
  for I:=0 to High(Pictures) do
  begin
    Check((Pictures[I].Width = AOther[0].Format.Width) = (I >= PICTURE_COUNT), 'Wrong size around a format change');
    Check(Pictures[I].FormatChanged = (I = PICTURE_COUNT), 'The format change is not marked');
  end;

  // Unknown options and decoders are refused.
  Settings:=TMediaDecoderSettings.Default;
  Settings.Options:=[TMediaOption.Create(mosDecoder, 'no_such_option', '1')];
  Refused:=False;
  try
    TMediaDecoder.CreateVideo(APackets[0].Format, Settings);
  except
    on E: EFFmpegMediaError do
      Refused:=E.Category = mecInvalidSettings;
  end;
  Check(Refused, 'An unknown option was accepted');
  Settings:=TMediaDecoderSettings.Default;
  Settings.DecoderName:='mjpeg';
  Refused:=False;
  try
    TMediaDecoder.CreateVideo(APackets[0].Format, Settings);
  except
    on E: EFFmpegMediaError do
      Refused:=E.Category = mecUnsupported;
  end;
  Check(Refused, 'A decoder for another codec was accepted');
end;

// Converts into the middle of a larger block and looks at every byte around it.
procedure CheckInto(const AConverter: IMediaVideoConverter; const ASource: IMediaPicture; AFormat: TMediaPixelFormat; AWidth, AHeight, AShift,
  APadding: Integer; ABottomUp: Boolean; AScaling: TMediaScaling);
var
  Settings: TMediaVideoConverterSettings;
  Expected, Block: TBytes;
  Inside: Array of Boolean;
  Planes: TMediaPicturePlanes;
  Name: String;
  I, J, Row, Offset: Integer;
begin
  Name:=Format('format %d %dx%d shift %d padding %d bottom-up %d scaling %d', [Ord(AFormat), AWidth, AHeight, AShift, APadding, Ord(ABottomUp), Ord(AScaling)]);
  Settings:=TMediaVideoConverterSettings.Create(AFormat, AWidth, AHeight);
  Settings.Scaling:=AScaling;
  Expected:=TMediaTransform.CreateVideo(Settings).Convert(ASource).CopyBytes;

  Planes:=TMediaFrames.Layout(AFormat, AWidth, AHeight, nil);
  Check(Planes.Size = Length(Expected), 'Layout and CopyBytes disagree, ' + Name);
  Offset:=256 + AShift;
  Block:=nil;
  SetLength(Block, Planes.Size + Int64(APadding + 256) * AHeight * 4 + 2048);
  FillChar(Block[0], Length(Block), $A5);
  Inside:=nil;
  SetLength(Inside, Length(Block));
  for I:=0 to Planes.Count - 1 do
  begin
    Planes.Planes[I].Stride:=Planes.Planes[I].RowBytes + APadding;
    for Row:=0 to Planes.Planes[I].Rows - 1 do
      for J:=0 to Planes.Planes[I].RowBytes - 1 do
        Inside[Offset + Row * Planes.Planes[I].Stride + J]:=True;
    Planes.Planes[I].Data:=@Block[Offset];
    Inc(Offset, Planes.Planes[I].Stride * Planes.Planes[I].Rows + 192);
    if ABottomUp then
    begin
      Planes.Planes[I].Data:=PByte(Planes.Planes[I].Data) + NativeInt(Planes.Planes[I].Stride) * (Planes.Planes[I].Rows - 1);
      Planes.Planes[I].Stride:=-Planes.Planes[I].Stride;
    end;
  end;
  if AScaling = mslArea then
    AConverter.ConvertInto(ASource, Planes)
  else
    TMediaTransform.CreateVideo(Settings).ConvertInto(ASource, Planes);
  Check(SameBytes(PlaneBytes(Planes), Expected), 'Wrong pixels in the caller''s memory, ' + Name);
  for I:=0 to High(Block) do
    if NOT Inside[I] AND (Block[I] <> $A5) then
      raise Exception.Create('Wrote outside the picture, ' + Name);
end;

procedure CheckConversion(const AFilename: String; const APictures: TPictures);
const
  FORMATS: Array[0..15] of TMediaPixelFormat = (mpfBGRA32, mpfRGB24, mpfYUV420P, mpfYUV422P, mpfYUV444P, mpfNV12, mpfP010, mpfYUV420P10,
    mpfRGBA32, mpfBGR24, mpfARGB32, mpfABGR32, mpfNV21, mpfYUYV422, mpfUYVY422, mpfGray8);
  WIDTHS: Array[0..8] of Integer = (128, 64, 192, 176, 129, 63, 34, 7, 256);
var
  Reader: IMediaReader;
  Sample: IMediaSample;
  Converter, Native: IMediaVideoConverter;
  Settings: TMediaVideoConverterSettings;
  Color: TMediaColorInfo;
  Picture: IMediaPicture;
  Owned, Target: TBytes;
  Planes: TMediaPicturePlanes;
  Scaling: TMediaScaling;
  I, J, K: Integer;
  Refused: Boolean;
begin
  // The same pixels three ways, and as the reader makes them.
  Reader:=TMediaReader.OpenFile(AFilename, TMediaReaderSettings.Default);
  Converter:=TMediaTransform.CreateVideo(mpfBGRA32);
  for I:=0 to High(APictures) do
  begin
    Check(Reader.ReadSample(Sample) = mrsSample, 'The reader ended early');
    Picture:=Converter.Convert(APictures[I]);
    Owned:=Picture.CopyBytes;
    if Picture.PixelFormat = (Sample AS IMediaVideoFrame).PixelFormat then
      Check(SameBytes(Owned, Sample.CopyBytes), 'Converter and reader differ');
    Target:=nil;
    SetLength(Target, Length(Owned));
    Planes:=TMediaFrames.Layout(mpfBGRA32, Picture.Width, Picture.Height, @Target[0]);
    Converter.ConvertInto(APictures[I], Planes);
    Check(SameBytes(Target, Owned) AND SameBytes(PlaneBytes(Picture.Planes), Owned), 'The three ways differ');
    Check((Picture.PresentationTicks.Value = APictures[I].PresentationTicks.Value) AND (Picture.TimeBase.Compare(APictures[I].TimeBase) = 0) AND
      (Picture.DurationTicks = APictures[I].DurationTicks) AND (Picture.Timestamp.Microseconds = I * 40000), 'Conversion changed the time');
  end;

  // Nothing to do means no copy.
  Native:=TMediaTransform.CreateVideo(mpfNative);
  Check(Native.Convert(APictures[0]).Planes.Planes[0].Data = APictures[0].Planes.Planes[0].Data, 'An unchanged picture was copied');
  Picture:=TMediaTransform.CreateVideo(mpfYUV420P, APictures[0].Width, APictures[0].Height).Convert(APictures[0]);
  Check(Picture.Planes.Planes[0].Data = APictures[0].Planes.Planes[0].Data, 'A fitting picture was copied');

  // 16:11 pixels in half the width are twice as wide.
  Picture:=TMediaTransform.CreateVideo(mpfNative, APictures[0].Width DIV 2, APictures[0].Height).Convert(APictures[0]);
  Check((Picture.PixelAspect.Numerator = 32) AND (Picture.PixelAspect.Denominator = 11) AND (Picture.FormatName = 'yuv420p'), 'Wrong shape after scaling');

  // A new matrix changes the pixels and the label.
  Settings:=TMediaVideoConverterSettings.Create(mpfYUV420P);
  Color:=TMediaColorInfo.Rec709;
  Settings.Color:=Color;
  Picture:=TMediaTransform.CreateVideo(mpfYUV420P).Convert(TMediaTransform.CreateVideo(mpfBGRA32).Convert(APictures[3]));
  Check(Picture.Color.Matrix = 'smpte170m', 'RGB did not become BT.601: ' + Picture.Color.Matrix);
  Owned:=Picture.CopyBytes;
  Picture:=TMediaTransform.CreateVideo(Settings).Convert(Picture);
  Check((Picture.Color.Matrix = 'bt709') AND (Picture.Color.RangeName = 'tv') AND NOT SameBytes(Picture.CopyBytes, Owned), 'The matrix was not converted');

  // One converter for all targets, whose memory around the picture stays untouched.
  for I:=0 to High(FORMATS) do
    for J:=0 to High(WIDTHS) do
      for K:=0 to 3 do
        CheckInto(Converter, APictures[J], FORMATS[I], WIDTHS[J], 40 + J, K * 5, K * 7, K = 2, mslArea);
  for Scaling:=mslBilinear to mslLanczos do
    for I:=0 to High(FORMATS) do
      for K:=0 to 1 do
      begin
        CheckInto(Converter, APictures[I], FORMATS[I], 128 + K * 64, 90, K, K * 64, False, Scaling);
        CheckInto(Converter, APictures[I], FORMATS[I], 176 + K, 144, K, K, False, Scaling);
      end;

  // A target that is too small must be refused before anything is written.
  Planes:=TMediaFrames.Layout(mpfNV12, 64, 48, @Target[0]);
  Planes.Planes[1].Stride:=60;
  Refused:=False;
  try
    Converter.ConvertInto(APictures[0], Planes);
  except
    on E: EFFmpegMediaError do
      Refused:=E.Category = mecInvalidSettings;
  end;
  Check(Refused, 'A target with overlapping rows was accepted');
end;

// Known colors in, known bytes out, for every order of the bytes.
procedure CheckFormats(const APictures: TPictures);
const
  RGB: Array[0..5] of TMediaPixelFormat = (mpfRGB24, mpfBGRA32, mpfRGBA32, mpfBGR24, mpfARGB32, mpfABGR32);
  // Where red, green, blue and alpha are; no alpha is -1.
  ORDERS: Array[0..5, 0..3] of Integer = ((0, 1, 2, -1), (2, 1, 0, 3), (0, 1, 2, 3), (2, 1, 0, -1), (1, 2, 3, 0), (3, 2, 1, 0));
  COLOR: Array[0..3] of Byte = (200, 100, 50, 255);
var
  Source, Back: TBytes;
  Picture, Other: IMediaPicture;
  Planar, Packed422, Swapped: TBytes;
  Frame: IMediaVideoFrame;
  I, J, K, Bytes: Integer;
begin
  for I:=0 to 5 do
  begin
    Bytes:=4;
    if ORDERS[I, 3] < 0 then
      Bytes:=3;
    Source:=nil;
    SetLength(Source, 32 * 8 * Bytes);
    for J:=0 to 32 * 8 - 1 do
      for K:=0 to 3 do
        if ORDERS[I, K] >= 0 then
          Source[J * Bytes + ORDERS[I, K]]:=COLOR[K];
    Frame:=TMediaFrames.CopyVideo(Source, 32, 8, 32 * Bytes, RGB[I], TMediaTime.FromMicroseconds(0));
    Check((Frame.PixelFormat = RGB[I]) AND SameBytes(Frame.CopyBytes, Source), 'An RGB picture changed on the way in');
    for J:=0 to 5 do
    begin
      Back:=TMediaTransform.CreateVideo(RGB[J]).Convert(Frame).CopyBytes;
      Bytes:=Length(Back) DIV (32 * 8);
      for K:=0 to 3 do
        if ORDERS[J, K] >= 0 then
          Check(Back[Bytes * 77 + ORDERS[J, K]] = COLOR[K], Format('Channel %d is wrong from format %d to %d', [K, Ord(RGB[I]), Ord(RGB[J])]));
    end;
    // 0.299 * 200 + 0.587 * 100 + 0.114 * 50 = 124
    Picture:=TMediaTransform.CreateVideo(mpfGray8).Convert(Frame);
    Back:=Picture.CopyBytes;
    Check((Abs(Integer(Back[99]) - 124) <= 1) AND (Length(Back) = 32 * 8), Format('Gray is %d', [Back[99]]));
    Check(Picture.Color.RangeName = 'pc', 'Gray is not full range: ' + Picture.Color.RangeName);
  end;

  // Gray from the caller is full range, black to white.
  Source:=nil;
  SetLength(Source, 32 * 8);
  FillChar(Source[128], 128, 255);
  Frame:=TMediaFrames.CopyVideo(Source, 32, 8, 32, mpfGray8, TMediaTime.FromMicroseconds(0));
  Back:=TMediaTransform.CreateVideo(mpfBGRA32).Convert(Frame).CopyBytes;
  Check((Back[0] = 0) AND (Back[32 * 7 * 4] = 255), Format('Gray became %d to %d', [Back[0], Back[32 * 7 * 4]]));

  // The same samples in another order.
  Planar:=TMediaTransform.CreateVideo(mpfNV12).Convert(APictures[2]).CopyBytes;
  Swapped:=TMediaTransform.CreateVideo(mpfNV21).Convert(APictures[2]).CopyBytes;
  J:=APictures[2].Width * APictures[2].Height;
  Check((Length(Planar) = Length(Swapped)) AND (Planar[J] = Swapped[J + 1]) AND (Planar[J + 1] = Swapped[J]) AND (Planar[99] = Swapped[99]),
    'NV21 is not NV12 with its colors swapped');
  // From 4:2:2, because FFmpeg makes the missing colors of 4:2:0 in different ways.
  Other:=TMediaTransform.CreateVideo(mpfYUV422P).Convert(APictures[2]);
  Planar:=Other.CopyBytes;
  Packed422:=TMediaTransform.CreateVideo(mpfYUYV422).Convert(Other).CopyBytes;
  Swapped:=TMediaTransform.CreateVideo(mpfUYVY422).Convert(Other).CopyBytes;
  for I:=0 to J DIV 2 - 1 do
    Check((Packed422[I * 4] = Planar[I * 2]) AND (Packed422[I * 4 + 2] = Planar[I * 2 + 1]) AND (Swapped[I * 4 + 1] = Planar[I * 2]) AND
      (Swapped[I * 4 + 3] = Planar[I * 2 + 1]) AND (Packed422[I * 4 + 1] = Planar[J + I]) AND (Swapped[I * 4] = Planar[J + I]) AND
      (Packed422[I * 4 + 3] = Planar[J + J DIV 2 + I]) AND (Swapped[I * 4 + 2] = Planar[J + J DIV 2 + I]),
      'The two packed formats differ in more than their order');
  Other:=TMediaTransform.CreateVideo(mpfUYVY422).Convert(APictures[2]);
  Check((Other.Planes.Count = 1) AND (Other.FormatName = 'uyvy422') AND (Other.PixelFormat = mpfUYVY422), 'A packed picture is described wrongly');
end;

// More threads must not change a pixel nor write anywhere else.
procedure CheckThreads(const APictures: TPictures);
const
  FORMATS: Array[0..5] of TMediaPixelFormat = (mpfBGRA32, mpfRGB24, mpfNV12, mpfYUV420P10, mpfGray8, mpfUYVY422);
  THREADS: Array[0..2] of Integer = (2, 5, 0);
var
  Settings: TMediaVideoConverterSettings;
  Single, Several: IMediaVideoConverter;
  Colors: TMediaColorInfo;
  I, J, K: Integer;
  Refused: Boolean;
begin
  for I:=0 to High(FORMATS) do
    for J:=0 to High(THREADS) do
      for K:=0 to 2 do
      begin
        Settings:=TMediaVideoConverterSettings.Create(FORMATS[I], 176 + K * 81, 144 + K * 33);
        Single:=TMediaTransform.CreateVideo(Settings);
        Settings.Threads:=THREADS[J];
        Several:=TMediaTransform.CreateVideo(Settings);
        Check(SameBytes(Single.Convert(APictures[K]).CopyBytes, Several.Convert(APictures[K]).CopyBytes),
          Format('%d threads change format %d in size %d', [THREADS[J], Ord(FORMATS[I]), K]));
        CheckInto(Several, APictures[K], FORMATS[I], 176 + K * 81, 144 + K * 33, K * 5, K * 7, K = 2, mslArea);
      end;
  Settings:=TMediaVideoConverterSettings.Create(mpfNV12);
  Colors:=TMediaColorInfo.Rec709;
  Settings.Color:=Colors;
  Single:=TMediaTransform.CreateVideo(Settings);
  Settings.Threads:=4;
  Check(SameBytes(Single.Convert(APictures[1]).CopyBytes, TMediaTransform.CreateVideo(Settings).Convert(APictures[1]).CopyBytes),
    'Threads change the matrix conversion');
  Settings.Threads:=65;
  Refused:=False;
  try
    TMediaTransform.CreateVideo(Settings);
  except
    on E: EFFmpegMediaError do
      Refused:=E.Category = mecInvalidSettings;
  end;
  Check(Refused, '65 threads were accepted');
end;

procedure CheckInterop(const APictures: TPictures; const APackets: TPackets);
var
  Frame: PAVFrame;
  Packet: PAVPacket;
  Parameters: PAVCodecParameters;
  Picture: IMediaPicture;
  ForeignFrame: IMediaVideoFrame;
  Shared: TPackets;
  Track: IMediaTrackFormat;
  Pictures: TPictures;
  I: Integer;
begin
  Frame:=TMediaInterop.ReferenceFrame(APictures[7]);
  Check(Pointer(Frame.data[0]) = APictures[7].Planes.Planes[0].Data, 'A native reference copied the pixels');
  Check((Frame.pts = APictures[7].PresentationTicks.Value) AND (Frame.time_base.den = APictures[7].TimeBase.Denominator), 'A native reference has other times');
  Picture:=TMediaInterop.ShareFrame(Frame, APictures[7].TimeBase, 5);
  av_frame_free(@Frame);
  Check(SameBytes(Picture.CopyBytes, APictures[7].CopyBytes) AND (Picture.Timestamp.Microseconds = 7 * 40000) AND (Picture.StreamIndex = 5), 'A shared frame changed');

  // Pixels in managed memory become independent.
  // Passing a newly constructed object straight to a const interface
  // parameter leaves no owner for it on Free Pascal.
  ForeignFrame:=TOwnFrame.Create;
  Picture:=TMediaFrames.Picture(ForeignFrame);
  ForeignFrame:=nil;
  Check((Picture.PresentationTicks.Value = -5) AND (Picture.StreamIndex = 3) AND SameBytes(PlaneBytes(Picture.Planes), Picture.CopyBytes), 'A foreign frame changed');
  Frame:=TMediaInterop.ReferenceFrame(TMediaFrames.CopyVideo(Picture.CopyBytes, 2, 2, 8, mpfBGRA32, TMediaTime.Unknown));
  Picture:=TMediaInterop.ShareFrame(Frame, TMediaRate.Create(1, 25));
  av_frame_free(@Frame);
  Check((Picture.CopyBytes[15] = 15) AND NOT Picture.PresentationTicks.Known, 'Managed pixels did not survive');

  // Packets and their format through native types and back.
  Parameters:=TMediaInterop.CopyParameters(APackets[0].Format);
  Track:=TMediaInterop.TrackFormat(Parameters, APackets[0].Format.TimeBase, APackets[0].Format.FrameRate);
  avcodec_parameters_free(@Parameters);
  Shared:=nil;
  SetLength(Shared, Length(APackets));
  for I:=0 to High(APackets) do
  begin
    Packet:=TMediaInterop.ReferencePacket(APackets[I]);
    Shared[I]:=TMediaInterop.SharePacket(Packet, Track);
    av_packet_free(@Packet);
  end;
  Pictures:=DecodeAll(Shared, TMediaDecoderSettings.Default);
  Check(Length(Pictures) = PICTURE_COUNT, 'Shared packets lost pictures');
  for I:=0 to High(Pictures) do
    Check(SameBytes(Pictures[I].CopyBytes, APictures[I].CopyBytes), 'Shared packets decode differently');
end;

procedure Run;
var
  Packets, Other: TPackets;
  Pictures: TPictures;
  Mask: TFPUExceptionMask;
begin
  MakeSource(Directory.FileName('first.mkv'), 176, 144);
  MakeSource(Directory.FileName('second.mkv'), 320, 180);
  Packets:=ReadPackets(Directory.FileName('first.mkv'));
  Other:=ReadPackets(Directory.FileName('second.mkv'));

  // Traps as Free Pascal has them must neither fire nor change.
  Mask:=GetExceptionMask;
  SetExceptionMask([exDenormalized, exUnderflow, exPrecision]);
  try
    Pictures:=DecodeAll(Packets, TMediaDecoderSettings.Default);
    TMediaTransform.CreateVideo(mpfBGRA32, 99, 77).Convert(Pictures[5]);
    Check(GetExceptionMask = [exDenormalized, exUnderflow, exPrecision], 'The floating-point traps changed');
  finally
    SetExceptionMask(Mask);
  end;

  CheckDecoding(Directory.FileName('first.mkv'), Pictures);
  CheckSteps(Packets, Other);
  CheckConversion(Directory.FileName('first.mkv'), Pictures);
  CheckFormats(Pictures);
  CheckThreads(Pictures);
  CheckInterop(Pictures, Packets);
end;

begin
  try
    Directory:=TMediaTestDirectory.Create;
    try
      Run;
    finally
      Directory.Free;
    end;
    WriteLn('PASS: packets decode step by step into pictures that can be read, kept and converted in place');
  except
    on E: Exception do
    begin
      WriteLn('FAIL: ', E.ClassName, ': ', E.Message);
      ExitCode:=1;
    end;
  end;
end.
