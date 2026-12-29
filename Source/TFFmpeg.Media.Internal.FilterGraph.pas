unit TFFmpeg.Media.Internal.FilterGraph;

interface

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  libavfilter,
  libavfilter_buffersink,
  libavfilter_buffersrc,
  libavutil_frame,
  libavutil_pixfmt,
  libavutil_rational;

type
  // One audio or video input, any number of still pictures, one output.
  TMediaFilterGraph = class
  private
    FGraph: PAVFilterGraph;
    FSource: PAVFilterContext;
    FSink: PAVFilterContext;
    FVideo: Boolean;
    FStills: Array of PAVFilterContext;
    function NewContext(const AFilter, AName: AnsiString): PAVFilterContext;
    procedure Check(ACode: Integer; const AOperation: String);
    procedure CheckConfiguration(ACode: Integer; const AFilters: UTF8String);
    procedure OpenBuffer(AContext: PAVFilterContext; AFrame: PAVFrame; const ATimeBase, ARate: TAVRational);
  public
    // AFormat describes the frames to come: geometry and format, or samples,
    // rate and layout. The input is labelled "in", pictures "still0", "still1"
    // and so on, the output "out".
    constructor Create(AVideo: Boolean; AFormat: PAVFrame; const ATimeBase, ARate: TAVRational; const AFilters: UTF8String;
      const AStills: Array of PAVFrame; AThreads: Integer = 0; AAutoConvert: Boolean = True);
    destructor Destroy; override;
    procedure Send(AFrame: PAVFrame);
    procedure Finish;
    // False when more input is needed or, after Finish, at the end.
    function Receive(AFrame: PAVFrame; out AEnded: Boolean): Boolean;
    function TimeBase: TAVRational;
    function FrameRate: TAVRational;
    function Format: TAVPixelFormat;
    function Width: Integer;
    function Height: Integer;
  end;

// Protects a value inside a filter description, for both parsing levels.
function FilterValue(const AText: String): String;
function FilterNumber(AValue: Double): String;

implementation

uses
  FFTypes,
  libavutil,
  libavutil_channel_layout,
  libavutil_error,
  libavutil_mem,
  libavutil_samplefmt,
  TFFmpeg.Utils,
  TFFmpeg.Media.Errors,
  TFFmpeg.Media.Internal.FloatGuard;

function Escaped(const AText, ASpecial: String): String;
var
  I: Integer;
begin
  Result:='';
  for I:=1 to Length(AText) do
  begin
    if (Pos(AText[I], ASpecial) > 0) OR (AText[I] <= ' ') then
      Result:=Result + '\';
    Result:=Result + AText[I];
  end;
end;

function FilterValue(const AText: String): String;
begin
  Result:=Escaped(Escaped(AText, '\'':'), '\''[],;');
end;

function FilterNumber(AValue: Double): String;
var
  Format: TFormatSettings;
begin
{$IFDEF FPC}
  Format:=DefaultFormatSettings;
{$ELSE}
  Format:=TFormatSettings.Create;
{$ENDIF}
  Format.DecimalSeparator:='.';
  Result:=FormatFloat('0.#######', AValue, Format);
end;

constructor TMediaFilterGraph.Create(AVideo: Boolean; AFormat: PAVFrame; const ATimeBase, ARate: TAVRational;
  const AFilters: UTF8String; const AStills: Array of PAVFrame; AThreads: Integer; AAutoConvert: Boolean);
var
  Inputs, Outputs, Last: PAVFilterInOut;
  Still, None: TAVRational;
  I: Integer;

  procedure AddOutput(const AName: AnsiString; AContext: PAVFilterContext);
  var
    Item: PAVFilterInOut;
  begin
    Item:=avfilter_inout_alloc;
    if NOT Assigned(Item) then
      raise EFFmpegMediaError.Create(mecDecode, 'Open filters', 'Cannot allocate filter link');
    Item.name:=av_strdup(PAnsiChar(AName));
    Item.filter_ctx:=AContext;
    Item.pad_idx:=0;
    Item.next:=nil;
    if Assigned(Last) then
      Last.next:=Item
    else
      Outputs:=Item;
    Last:=Item;
  end;

begin
  inherited Create;
  FVideo:=AVideo;
  FGraph:=avfilter_graph_alloc;
  if NOT Assigned(FGraph) then
    raise EFFmpegMediaError.Create(mecDecode, 'Open filters', 'Cannot allocate filter graph');
  if AThreads > 0 then
    FGraph.nb_threads:=AThreads;
  if NOT AAutoConvert then
    avfilter_graph_set_auto_convert(FGraph, AVFILTER_AUTO_CONVERT_NONE);
  Inputs:=nil;
  Outputs:=nil;
  Last:=nil;
  Still.num:=1;
  Still.den:=1;
  None.num:=0;
  None.den:=1;
  try
    if AVideo then
      FSource:=NewContext('buffer', 'in')
    else
      FSource:=NewContext('abuffer', 'in');
    OpenBuffer(FSource, AFormat, ATimeBase, ARate);
    AddOutput('in', FSource);
    SetLength(FStills, Length(AStills));
    for I:=0 to High(AStills) do
    begin
      FStills[I]:=NewContext('buffer', AnsiString('still' + IntToStr(I)));
      OpenBuffer(FStills[I], AStills[I], Still, None);
      AddOutput(AnsiString('still' + IntToStr(I)), FStills[I]);
    end;
    if AVideo then
      FSink:=NewContext('buffersink', 'out')
    else
      FSink:=NewContext('abuffersink', 'out');
    Check(avfilter_init_str(FSink, nil), 'Open filters');
    Inputs:=avfilter_inout_alloc;
    if NOT Assigned(Inputs) then
      raise EFFmpegMediaError.Create(mecDecode, 'Open filters', 'Cannot allocate filter link');
    Inputs.name:=av_strdup('out');
    Inputs.filter_ctx:=FSink;
    Inputs.pad_idx:=0;
    Inputs.next:=nil;
    CheckConfiguration(avfilter_graph_parse_ptr(FGraph, PAnsiChar(AFilters), @Inputs, @Outputs, nil), AFilters);
    CheckConfiguration(avfilter_graph_config(FGraph, nil), AFilters);
    for I:=0 to High(AStills) do
    begin
      Check(av_buffersrc_add_frame_flags(FStills[I], AStills[I], AV_BUFFERSRC_FLAG_KEEP_REF), 'Send overlay');
      Check(av_buffersrc_add_frame_flags(FStills[I], nil, 0), 'Send overlay');
    end;
  finally
    avfilter_inout_free(@Inputs);
    avfilter_inout_free(@Outputs);
  end;
end;

destructor TMediaFilterGraph.Destroy;
begin
  avfilter_graph_free(@FGraph);
  inherited Destroy;
end;

procedure TMediaFilterGraph.Check(ACode: Integer; const AOperation: String);
begin
  if ACode < 0 then
    raise EFFmpegMediaError.Create(mecDecode, AOperation, FFmpegErrorText(ACode), ACode);
end;

procedure TMediaFilterGraph.CheckConfiguration(ACode: Integer; const AFilters: UTF8String);
begin
  if ACode = AVERROR_FILTER_NOT_FOUND then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Open filters', 'This FFmpeg build lacks a filter used in: ' +
      UTF8PtrToString(PAnsiChar(AFilters)), ACode);
  if ACode < 0 then
    raise EFFmpegMediaError.Create(mecInvalidSettings, 'Open filters', FFmpegErrorText(ACode) + ' in: ' +
      UTF8PtrToString(PAnsiChar(AFilters)), ACode);
end;

function TMediaFilterGraph.NewContext(const AFilter, AName: AnsiString): PAVFilterContext;
var
  Filter: PAVFilter;
begin
  Filter:=avfilter_get_by_name(PAnsiChar(AFilter));
  if NOT Assigned(Filter) then
    raise EFFmpegMediaError.Create(mecUnsupported, 'Open filters', 'This FFmpeg build lacks filter ' + String(AFilter));
  Result:=avfilter_graph_alloc_filter(FGraph, Filter, PAnsiChar(AName));
  if NOT Assigned(Result) then
    raise EFFmpegMediaError.Create(mecDecode, 'Open filters', 'Cannot allocate filter ' + String(AFilter));
end;

procedure TMediaFilterGraph.OpenBuffer(AContext: PAVFilterContext; AFrame: PAVFrame; const ATimeBase, ARate: TAVRational);
var
  Parameters: PAVBufferSrcParameters;
begin
  Parameters:=av_buffersrc_parameters_alloc;
  if NOT Assigned(Parameters) then
    raise EFFmpegMediaError.Create(mecDecode, 'Open filters', 'Cannot allocate filter parameters');
  try
    Parameters.format:=AFrame.format;
    Parameters.time_base:=ATimeBase;
    if AFrame.width > 0 then
    begin
      Parameters.width:=AFrame.width;
      Parameters.height:=AFrame.height;
      Parameters.sample_aspect_ratio:=AFrame.sample_aspect_ratio;
      Parameters.frame_rate:=ARate;
      Parameters.color_space:=AFrame.colorspace;
      Parameters.color_range:=AFrame.color_range;
      Parameters.chroma_location:=AFrame.chroma_location;
      Parameters.alpha_mode:=AFrame.alpha_mode;
    end else
    begin
      Parameters.sample_rate:=AFrame.sample_rate;
      Check(av_channel_layout_copy(@Parameters.ch_layout, @AFrame.ch_layout), 'Open filters');
    end;
    Check(av_buffersrc_parameters_set(AContext, Parameters), 'Open filters');
  finally
    av_channel_layout_uninit(@Parameters.ch_layout);
    av_free(Parameters);
  end;
  Check(avfilter_init_str(AContext, nil), 'Open filters');
end;

procedure TMediaFilterGraph.Send(AFrame: PAVFrame);
begin
  Check(av_buffersrc_add_frame_flags(FSource, AFrame, AV_BUFFERSRC_FLAG_KEEP_REF), 'Send to filters');
end;

procedure TMediaFilterGraph.Finish;
begin
  Check(av_buffersrc_add_frame_flags(FSource, nil, 0), 'Finish filters');
end;

function TMediaFilterGraph.Receive(AFrame: PAVFrame; out AEnded: Boolean): Boolean;
var
  Code: Integer;
  Guard: TMediaFloatGuard;
begin
  // Pulling a frame executes the filters, including subtitle rendering.
  Guard.Enter;
  try
    Code:=av_buffersink_get_frame(FSink, AFrame);
  finally
    Guard.Leave;
  end;
  AEnded:=Code = AVERROR_EOF;
  if AEnded OR (Code = AVERROR_EAGAIN) then
    Exit(False);
  Check(Code, 'Receive from filters');
  Result:=True;
end;

function TMediaFilterGraph.TimeBase: TAVRational;
begin
  Result:=av_buffersink_get_time_base(FSink);
end;

function TMediaFilterGraph.FrameRate: TAVRational;
begin
  Result:=av_buffersink_get_frame_rate(FSink);
end;

function TMediaFilterGraph.Format: TAVPixelFormat;
begin
  Result:=TAVPixelFormat(av_buffersink_get_format(FSink));
end;

function TMediaFilterGraph.Width: Integer;
begin
  Result:=av_buffersink_get_w(FSink);
end;

function TMediaFilterGraph.Height: Integer;
begin
  Result:=av_buffersink_get_h(FSink);
end;

end.
