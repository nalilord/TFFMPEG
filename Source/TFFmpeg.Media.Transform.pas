unit TFFmpeg.Media.Transform;

interface

uses
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Frames;

type
  // Area averages when making pictures smaller. The others are in order of speed.
  TMediaScaling = (mslArea, mslBilinear, mslBicubic, mslLanczos);

  TMediaVideoConverterSettings = record
  private
    FWidth: Integer;
    FHeight: Integer;
    FPixelFormat: TMediaPixelFormat;
    FScaling: TMediaScaling;
    FColor: TMediaColorInfo;
  public
    // Zero keeps the size of each picture.
    class function Create(APixelFormat: TMediaPixelFormat; AWidth: Integer = 0; AHeight: Integer = 0): TMediaVideoConverterSettings; static;
    procedure Validate;
    property Width: Integer read FWidth write FWidth;
    property Height: Integer read FHeight write FHeight;
    // mpfNative keeps the layout of each picture.
    property PixelFormat: TMediaPixelFormat read FPixelFormat write FPixelFormat;
    property Scaling: TMediaScaling read FScaling write FScaling;
    // Matrix and range of YUV output. Empty names keep those of YUV pictures and
    // give BT.601 in limited range from RGB. Primaries and transfer are not
    // converted; they only label pictures without their own.
    property Color: TMediaColorInfo read FColor write FColor;
  end;

  // Changes size, layout and color matrix of any number of pictures. Pictures are
  // stretched to the size; PixelAspect tells the shape that results. Thread-confined.
  IMediaVideoConverter = interface
    ['{B2D97A41-6E0C-4C58-8F13-7A4E5B9D2C60}']
    // A picture that already fits is returned itself, without a copy.
    function Convert(const AFrame: IMediaVideoFrame): IMediaPicture;
    // Writes into memory of the caller, whose size and layout replace those of the
    // settings. Only the rows' own bytes are written, never their padding. FFmpeg
    // writes there directly when every row has a multiple of 64 bytes, such as
    // 1920 BGRA pixels; other pictures are copied once.
    procedure ConvertInto(const AFrame: IMediaVideoFrame; const ATarget: TMediaPicturePlanes);
  end;

  TMediaTransform = class sealed
  public
    class function CreateVideo(APixelFormat: TMediaPixelFormat; AWidth: Integer = 0; AHeight: Integer = 0): IMediaVideoConverter; overload; static;
    class function CreateVideo(const ASettings: TMediaVideoConverterSettings): IMediaVideoConverter; overload; static;
  end;

implementation

uses
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Internal.Transform;

class function TMediaVideoConverterSettings.Create(APixelFormat: TMediaPixelFormat; AWidth, AHeight: Integer): TMediaVideoConverterSettings;
begin
  Result.FWidth:=AWidth;
  Result.FHeight:=AHeight;
  Result.FPixelFormat:=APixelFormat;
  Result.FScaling:=mslArea;
  Result.FColor:=Default(TMediaColorInfo);
end;

procedure TMediaVideoConverterSettings.Validate;
begin
  if (FWidth < 0) OR (FHeight < 0) OR ((FWidth = 0) <> (FHeight = 0)) OR (Int64(FWidth) * FHeight > MEDIA_MAX_PIXELS) then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Validate converter', 'Width and height must both be given, within the pixel limit, or both be zero');
  if FPixelFormat = mpfUnknown then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Validate converter', 'A pixel format is required');
end;

class function TMediaTransform.CreateVideo(APixelFormat: TMediaPixelFormat; AWidth, AHeight: Integer): IMediaVideoConverter;
begin
  Result:=CreateVideo(TMediaVideoConverterSettings.Create(APixelFormat, AWidth, AHeight));
end;

class function TMediaTransform.CreateVideo(const ASettings: TMediaVideoConverterSettings): IMediaVideoConverter;
begin
  Result:=OpenVideoConverter(ASettings);
end;

end.
