program FFmpegAPISmoke;

{$APPTYPE CONSOLE}

uses
{$IFDEF FPC}
  SysUtils,
{$ELSE}
  System.SysUtils,
{$ENDIF}
  libavcodec, libavcodec_bsf, libavcodec_codec, libavcodec_codec_id,
  libavcodec_codec_par, libavcodec_packet,
  libavformat, libavutil, libavutil_channel_layout, libavutil_pixfmt, libavutil_rational,
  libavfilter, libavdevice, libswscale, libswresample;

procedure Require(Value: Boolean; const MessageText: String);
begin
  if NOT Value then
    raise Exception.Create(MessageText);
end;

procedure CheckStreamGroups;
var
  Format: PAVFormatContext;
  Stream: PAVStream;
  Parent, Child: PAVStreamGroup;
  Entry: PAVStreamGroupEntry;
begin
  Format:=avformat_alloc_context;
  Require(Format <> nil, 'Group format allocation');

  try
    Stream:=avformat_new_stream(Format, nil);
    Child:=avformat_stream_group_create(Format, AV_STREAM_GROUP_PARAMS_GAIN_MAP, nil);
    Parent:=avformat_stream_group_create(Format, AV_STREAM_GROUP_PARAMS_TREF, nil);
    Require((Stream <> nil) AND (Child <> nil) AND (Parent <> nil), 'Create stream groups');
    Require(avformat_stream_group_add_stream(Child, Stream) >= 0, 'Add stream to group');
    Require(avformat_stream_group_add_stream_group(Parent, Child) >= 0, 'Add child group');

    Require((Child.nb_entries = 1) AND (Child.nb_streams = 1), 'Stream entry counts');
    Entry:=Child.entries^;
    Require((Entry.type_ = AV_STREAM_GROUP_ENTRY_STREAM) AND (Entry.stream = Stream), 'Stream entry');
    Require(Parent.nb_entries = 1, 'Child group entry count');
    Entry:=Parent.entries^;
    Require((Entry.type_ = AV_STREAM_GROUP_ENTRY_STREAM_GROUP) AND (Entry.stream_group = Child), 'Child group entry');
  finally
    avformat_free_context(Format);
  end;
end;

procedure CheckBitstreamGraph;
var
  Graph: PAVBitStreamFilterGraph;
  Source, Sink: PAVBitStreamFilterContext;
  Parameters: PAVCodecParameters;
  Packet: PAVPacket;
  TimeBase: TAVRational;
begin
  Graph:=av_bsf_graph_alloc;
  Parameters:=avcodec_parameters_alloc;
  Packet:=av_packet_alloc;

  try
    Require((Graph <> nil) AND (Parameters <> nil) AND (Packet <> nil), 'Bitstream graph allocation');
    Parameters.codec_type:=AVMEDIA_TYPE_VIDEO;
    Parameters.codec_id:=AV_CODEC_ID_H264;

    Require(av_bsf_graph_alloc_filter(@Source, av_bsf_get_by_name('source'), 'in', Graph) >= 0, 'Allocate packet source');
    Require(av_bsf_source_parameters_set(Source, Parameters) >= 0, 'Set source parameters');
    Require(av_bsf_init_str(Source, 'time_base=1/25') >= 0, 'Initialize packet source');
    Require(av_bsf_graph_create_filter(@Sink, av_bsf_get_by_name('sink'), 'out', nil, Graph) >= 0, 'Create packet sink');
    // FFmpeg 9.1 graphs reject classic single-stream filters such as null.
    Require(av_bsf_link(Source, 0, Sink, 0) = 0, 'Link source to sink');
    Require(av_bsf_graph_config(Graph, nil) >= 0, 'Configure bitstream graph');
    Require((Graph.nb_filters = 2) AND (av_bsf_graph_get_filter(Graph, 'in') = Source), 'Bitstream graph records');

    TimeBase:=av_bsf_sink_get_time_base(Sink);
    Require((TimeBase.num = 1) AND (TimeBase.den = 25), 'Sink time base');
    Require(av_bsf_sink_get_parameters(Sink).codec_id = AV_CODEC_ID_H264, 'Sink parameters');

    Require(av_new_packet(Packet, 16) = 0, 'Allocate packet');
    Packet.pts:=7;
    Packet.dts:=7;
    Require(av_bsf_source_add_packet(Source, Packet, AV_BSF_SOURCE_FLAG_PUSH) >= 0, 'Send packet');
    Require(Packet.data = nil, 'Packet ownership transferred');
    Require(av_bsf_sink_get_packet(Sink, Packet, 0) >= 0, 'Receive packet');
    Require((Packet.size = 16) AND (Packet.pts = 7), 'Filtered packet');
  finally
    av_packet_free(@Packet);
    avcodec_parameters_free(@Parameters);
    av_bsf_graph_free(@Graph);
  end;
end;

procedure CheckChannelLayouts;
var
  Layout: TAVChannelLayout;

  procedure CheckMask(const Name: PAnsiChar; Mask: Int64);
  begin
    FillChar(Layout, SizeOf(Layout), 0);
    Require(av_channel_layout_from_string(@Layout, Name) = 0, 'Parse channel layout');

    try
      Require(Int64(Layout.u.mask) = Mask, 'Channel layout mask ' + String(AnsiString(Name)));
    finally
      av_channel_layout_uninit(@Layout);
    end;
  end;

begin
  CheckMask('5.1.4', AV_CH_LAYOUT_5POINT1POINT4);
  CheckMask('5.1.6', AV_CH_LAYOUT_5POINT1POINT6);
  CheckMask('7.1.4', AV_CH_LAYOUT_7POINT1POINT4);
  CheckMask('7.1.6', AV_CH_LAYOUT_7POINT1POINT6);
  CheckMask('9.1.4', AV_CH_LAYOUT_9POINT1POINT4);
end;

procedure Run;
var
  Graph: PAVFilterGraph;
  Filter: PAVFilterContext;
  Format, CopyFormat: PAVFormatContext;
  ProgramInfo: PAVProgram;
  Scaler: PSwsContext;
  SourcePixels, DestPixels: Array[0..63] of Byte;
  SourcePlanes, DestPlanes: Array[0..3] of PByte;
  SourceStrides, DestStrides: Array[0..3] of Integer;
  I: Integer;
begin
  Require(avcodec_version = LIBAVCODEC_VERSION_INT, 'avcodec version');
  Require(avformat_version = LIBAVFORMAT_VERSION_INT, 'avformat version');
  Require(avutil_version = LIBAVUTIL_VERSION_INT, 'avutil version');
  Require(avfilter_version = LIBAVFILTER_VERSION_INT, 'avfilter version');
  Require(avdevice_version = LIBAVDEVICE_VERSION_INT, 'avdevice version');
  Require(swscale_version = LIBSWSCALE_VERSION_INT, 'swscale version');
  Require(swresample_version = LIBSWRESAMPLE_VERSION_INT, 'swresample version');

  Require(avcodec_find_decoder(AV_CODEC_ID_WEBP_ANIM) <> nil, 'New codec ID lookup');
  Require(String(AnsiString(avcodec_find_decoder(AV_CODEC_ID_HEVC).name)) = 'hevc', 'Shifted codec ID lookup');

  CheckStreamGroups;
  CheckBitstreamGraph;
  CheckChannelLayouts;

  Graph:=avfilter_graph_alloc;
  Require(Graph <> nil, 'Filter graph allocation');

  try
    Filter:=nil;
    Require(avfilter_graph_create_filter(@Filter, avfilter_get_by_name('anull'), 'pass', nil, nil, Graph) >= 0, 'Create audio filter');
    Require((Graph.nb_filters = 1) AND (Filter.filter <> nil), 'Filter graph records');
  finally
    avfilter_graph_free(@Graph);
  end;

  Format:=avformat_alloc_context;
  CopyFormat:=avformat_alloc_context;

  try
    Require((Format <> nil) AND (CopyFormat <> nil), 'Format allocation');
    Require(avformat_new_stream(Format, nil) <> nil, 'Source stream');
    Require(avformat_new_stream(CopyFormat, nil) <> nil, 'Target stream');

    ProgramInfo:=av_new_program(Format, 42);
    Require(ProgramInfo <> nil, 'Program allocation');
    Require(av_program_add_stream_index2(Format, 42, 0) = 0, 'Add program stream');
    Require(ProgramInfo.nb_stream_indexes = 1, 'Program stream count');
    Require(av_program_copy(CopyFormat, Format, 42, AVFMT_PROGCOPY_MATCH_BY_INDEX) >= 0, 'Copy program');
    Require(CopyFormat.nb_programs = 1, 'Copied program count');
  finally
    avformat_free_context(CopyFormat);
    avformat_free_context(Format);
  end;

  Require(sws_getCoefficients(SWS_CS_ITU709) <> nil, 'Coefficient pointer');

  FillChar(SourcePlanes, SizeOf(SourcePlanes), 0);
  FillChar(DestPlanes, SizeOf(DestPlanes), 0);
  FillChar(SourceStrides, SizeOf(SourceStrides), 0);
  FillChar(DestStrides, SizeOf(DestStrides), 0);
  FillChar(SourcePixels, SizeOf(SourcePixels), 0);
  FillChar(DestPixels, SizeOf(DestPixels), 0);

  for I:=0 to 3 do
    SourcePixels[I * 3]:=255;
  SourcePlanes[0]:=@SourcePixels[0];
  DestPlanes[0]:=@DestPixels[0];
  SourceStrides[0]:=6;
  DestStrides[0]:=6;

  Scaler:=sws_getContext(2, 2, AV_PIX_FMT_RGB24, 2, 2, AV_PIX_FMT_BGR24, SWS_POINT, nil, nil, nil);
  Require(Scaler <> nil, 'Scaler allocation');

  try
    Require(sws_scale(Scaler, @SourcePlanes[0], @SourceStrides[0], 0, 2, @DestPlanes[0], @DestStrides[0]) = 2, 'RGB to BGR conversion');
    for I:=0 to 3 do
      Require((DestPixels[I * 3] = 0) AND (DestPixels[I * 3 + 1] = 0) AND (DestPixels[I * 3 + 2] = 255), 'Converted pixel');
  finally
    sws_freeContext(Scaler);
  end;

  WriteLn('PASS: seven runtime versions, codec IDs, filters, bitstream graphs, stream groups, channel layouts, program APIs, RGB conversion');
end;

begin
  try
    Run;
  except
    on E: Exception do
    begin
      WriteLn(E.ClassName, ': ', E.Message);
      ExitCode:=1;
    end;
  end;
end.
