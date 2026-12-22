(*
 * Bitstream filters public API
 *
 * This file is part of FFmpeg.
 *
 * FFmpeg is free software; you can redistribute it and/or
 * modify it under the terms of the GNU Lesser General Public
 * License as published by the Free Software Foundation; either
 * version 2.1 of the License, or (at your option) any later version.
 *
 * FFmpeg is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
 * Lesser General Public License for more details.
 *
 * You should have received a copy of the GNU Lesser General Public
 * License along with FFmpeg; if not, write to the Free Software
 * Foundation, Inc., 51 Franklin Street, Fifth Floor, Boston, MA 02110-1301 USA
 *)

(*
 * FFVCL - Delphi FFmpeg VCL Components
 * http://www.DelphiFFmpeg.com
 *
 * Original file: libavcodec/bsf.h
 * Ported by CodeCoolie@CNSW 2020/11/11 -> $Date:: 2023-04-18 #$
 *)

(*
FFmpeg Delphi/Pascal Headers and Examples License Agreement

A modified part of FFVCL - Delphi FFmpeg VCL Components.
Copyright (c) 2008-2024 DelphiFFmpeg.com
All rights reserved.
http://www.DelphiFFmpeg.com

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions
are met:
1. Redistributions of source code must retain the above copyright
   notice, this list of conditions and the following disclaimer.
2. Redistributions in binary form must reproduce the above copyright
   notice, this list of conditions and the following disclaimer in the
   documentation and/or other materials provided with the distribution.

This source code is provided "as is" by DelphiFFmpeg.com without
warranty of any kind, either expressed or implied, including but not
limited to the implied warranties of merchantability and/or fitness
for a particular purpose.

Please also notice the License agreement of FFmpeg libraries.
*)

unit libavcodec_bsf;

interface

{$I CompilerDefines.inc}

uses
  libavcodec_codec_id,
  libavcodec_codec_par,
  libavcodec_packet,
  libavutil_dict,
  libavutil_log,
  libavutil_rational;

{$I libversion.inc}

(**
 * @defgroup lavc_bsf Bitstream filters
 * @ingroup libavc
 *
 * Bitstream filters transform encoded media data without decoding it. This
 * allows e.g. manipulating various header values. Bitstream filters operate on
 * @ref AVPacket "AVPackets".
 *
 * The bitstream filtering API is centered around two structures:
 * AVBitStreamFilter and AVBSFContext. The former represents a bitstream filter
 * in abstract, the latter a specific filtering process. Obtain an
 * AVBitStreamFilter using av_bsf_get_by_name() or av_bsf_iterate(), then pass
 * it to av_bsf_alloc() to create an AVBSFContext. Fill in the user-settable
 * AVBSFContext fields, as described in its documentation, then call
 * av_bsf_init() to prepare the filter context for use.
 *
 * Submit packets for filtering using av_bsf_send_packet(), obtain filtered
 * results with av_bsf_receive_packet(). When no more input packets will be
 * sent, submit a NULL AVPacket to signal the end of the stream to the filter.
 * av_bsf_receive_packet() will then return trailing packets, if any are
 * produced by the filter.
 *
 * Finally, free the filter context with av_bsf_free().
 * @{
 *)

type
(**
 * The bitstream filter state.
 *
 * This struct must be allocated with av_bsf_alloc() and freed with
 * av_bsf_free().
 *
 * The fields in the struct will only be changed (by the caller or by the
 * filter) as described in their documentation, and are to be considered
 * immutable otherwise.
 *)
  PAVBitStreamFilter = ^TAVBitStreamFilter;
  PPAVBSFContext = ^PAVBSFContext;
  PAVBSFContext = ^TAVBSFContext;
  TAVBSFContext = record
    (**
     * A class for logging and AVOptions
     *)
    av_class: PAVClass;

    (**
     * The bitstream filter this context is an instance of.
     *)
    filter: PAVBitStreamFilter;

    (**
     * Opaque filter-specific private data. If filter->priv_class is non-NULL,
     * this is an AVOptions-enabled struct.
     *)
    priv_data: Pointer;

    (**
     * Parameters of the input stream. This field is allocated in
     * av_bsf_alloc(), it needs to be filled by the caller before
     * av_bsf_init().
     *)
    par_in: PAVCodecParameters;

    (**
     * Parameters of the output stream. This field is allocated in
     * av_bsf_alloc(), it is set by the filter in av_bsf_init().
     *)
    par_out: PAVCodecParameters;

    (**
     * The timebase used for the timestamps of the input packets. Set by the
     * caller before av_bsf_init().
     *)
    time_base_in: TAVRational;

    (**
     * The timebase used for the timestamps of the output packets. Set by the
     * filter in av_bsf_init().
     *)
    time_base_out: TAVRational;
  end;

  TAVBitStreamFilter = record
    name: PAnsiChar;

    (**
     * A list of codec ids supported by the filter, terminated by
     * AV_CODEC_ID_NONE.
     * May be NULL, in that case the bitstream filter works with any codec id.
     *)
    codec_ids: PAVCodecID;

    (**
     * A class for the private data, used to declare bitstream filter private
     * AVOptions. This field is NULL for bitstream filters that do not declare
     * any options.
     *
     * If this field is non-NULL, the first member of the filter private data
     * must be a pointer to AVClass, which will be set by libavcodec generic
     * code to this class.
     *)
    priv_class: PAVClass;
  end;

(**
 * @return a bitstream filter with the specified name or NULL if no such
 *         bitstream filter exists.
 *)
function av_bsf_get_by_name(const name: PAnsiChar): PAVBitStreamFilter; cdecl; external AVCODEC_LIBNAME name _PU + 'av_bsf_get_by_name';

(**
 * Iterate over all registered bitstream filters.
 *
 * @param opaque a pointer where libavcodec will store the iteration state. Must
 *               point to NULL to start the iteration.
 *
 * @return the next registered bitstream filter or NULL when the iteration is
 *         finished
 *)
function av_bsf_iterate(opaque: PPointer): PAVBitStreamFilter; cdecl; external AVCODEC_LIBNAME name _PU + 'av_bsf_iterate';

(**
 * Allocate a context for a given bitstream filter. The caller must fill in the
 * context parameters as described in the documentation and then call
 * av_bsf_init() before sending any data to the filter.
 *
 * @param filter the filter for which to allocate an instance.
 * @param[out] ctx a pointer into which the pointer to the newly-allocated context
 *                 will be written. It must be freed with av_bsf_free() after the
 *                 filtering is done.
 *
 * @return 0 on success, a negative AVERROR code on failure
 *)
function av_bsf_alloc(const filter: PAVBitStreamFilter; ctx: PPAVBSFContext): Integer; cdecl; external AVCODEC_LIBNAME name _PU + 'av_bsf_alloc';

(**
 * Prepare the filter for use, after all the parameters and options have been
 * set.
 *
 * @param ctx a AVBSFContext previously allocated with av_bsf_alloc()
 *)
function av_bsf_init(ctx: PAVBSFContext): Integer; cdecl; external AVCODEC_LIBNAME name _PU + 'av_bsf_init';

(**
 * Submit a packet for filtering.
 *
 * After sending each packet, the filter must be completely drained by calling
 * av_bsf_receive_packet() repeatedly until it returns AVERROR(EAGAIN) or
 * AVERROR_EOF.
 *
 * @param ctx an initialized AVBSFContext
 * @param pkt the packet to filter. The bitstream filter will take ownership of
 * the packet and reset the contents of pkt. pkt is not touched if an error occurs.
 * If pkt is empty (i.e. NULL, or pkt->data is NULL and pkt->side_data_elems zero),
 * it signals the end of the stream (i.e. no more non-empty packets will be sent;
 * sending more empty packets does nothing) and will cause the filter to output
 * any packets it may have buffered internally.
 *
 * @return
 *  - 0 on success.
 *  - AVERROR(EAGAIN) if packets need to be retrieved from the filter (using
 *    av_bsf_receive_packet()) before new input can be consumed.
 *  - Another negative AVERROR value if an error occurs.
 *)
function av_bsf_send_packet(ctx: PAVBSFContext; pkt: PAVPacket): Integer; cdecl; external AVCODEC_LIBNAME name _PU + 'av_bsf_send_packet';

(**
 * Retrieve a filtered packet.
 *
 * @param ctx an initialized AVBSFContext
 * @param[out] pkt this struct will be filled with the contents of the filtered
 *                 packet. It is owned by the caller and must be freed using
 *                 av_packet_unref() when it is no longer needed.
 *                 This parameter should be "clean" (i.e. freshly allocated
 *                 with av_packet_alloc() or unreffed with av_packet_unref())
 *                 when this function is called. If this function returns
 *                 successfully, the contents of pkt will be completely
 *                 overwritten by the returned data. On failure, pkt is not
 *                 touched.
 *
 * @return
 *  - 0 on success.
 *  - AVERROR(EAGAIN) if more packets need to be sent to the filter (using
 *    av_bsf_send_packet()) to get more output.
 *  - AVERROR_EOF if there will be no further output from the filter.
 *  - Another negative AVERROR value if an error occurs.
 *
 * @note one input packet may result in several output packets, so after sending
 * a packet with av_bsf_send_packet(), this function needs to be called
 * repeatedly until it stops returning 0. It is also possible for a filter to
 * output fewer packets than were sent to it, so this function may return
 * AVERROR(EAGAIN) immediately after a successful av_bsf_send_packet() call.
 *)
function av_bsf_receive_packet(ctx: PAVBSFContext; pkt: PAVPacket): Integer; cdecl; external AVCODEC_LIBNAME name _PU + 'av_bsf_receive_packet';

(**
 * Reset the internal bitstream filter state. Should be called e.g. when seeking.
 *)
procedure av_bsf_flush(ctx: PAVBSFContext); cdecl; external AVCODEC_LIBNAME name _PU + 'av_bsf_flush';

(**
 * Free a bitstream filter context and everything associated with it; write NULL
 * into the supplied pointer.
 *)
procedure av_bsf_free(ctx: PPAVBSFContext); cdecl; external AVCODEC_LIBNAME name _PU + 'av_bsf_free';

(**
 * Get the AVClass for AVBSFContext. It can be used in combination with
 * AV_OPT_SEARCH_FAKE_OBJ for examining options.
 *
 * @see av_opt_find().
 *)
function av_bsf_get_class: PAVClass; cdecl; external AVCODEC_LIBNAME name _PU + 'av_bsf_get_class';

type
(**
 * Structure for chain/list of bitstream filters.
 * Empty list can be allocated by av_bsf_list_alloc().
 *)
  PPAVBSFList = ^PAVBSFList;
  PAVBSFList = ^TAVBSFList;
  TAVBSFList = record
    // need {$ALIGN 8}
    // defined in libavcodec/bsf.c
  end;

(**
 * Allocate empty list of bitstream filters.
 * The list must be later freed by av_bsf_list_free()
 * or finalized by av_bsf_list_finalize().
 *
 * @return Pointer to @ref AVBSFList on success, NULL in case of failure
 *)
function av_bsf_list_alloc: PAVBSFList; cdecl; external AVCODEC_LIBNAME name _PU + 'av_bsf_list_alloc';

(**
 * Free list of bitstream filters.
 *
 * @param lst Pointer to pointer returned by av_bsf_list_alloc()
 *)
procedure av_bsf_list_free(lst: PPAVBSFList); cdecl; external AVCODEC_LIBNAME name _PU + 'av_bsf_list_free';

(**
 * Append bitstream filter to the list of bitstream filters.
 *
 * @param lst List to append to
 * @param bsf Filter context to be appended
 *
 * @return >=0 on success, negative AVERROR in case of failure
 *)
function av_bsf_list_append(lst: PAVBSFList; bsf: PAVBSFContext): Integer; cdecl; external AVCODEC_LIBNAME name _PU + 'av_bsf_list_append';

(**
 * Construct new bitstream filter context given it's name and options
 * and append it to the list of bitstream filters.
 *
 * @param lst      List to append to
 * @param bsf_name Name of the bitstream filter
 * @param options  Options for the bitstream filter, can be set to NULL
 *
 * @return >=0 on success, negative AVERROR in case of failure
 *)
function av_bsf_list_append2(lst: PAVBSFList; const bsf_name: PAnsiChar; options: PPAVDictionary): Integer; cdecl; external AVCODEC_LIBNAME name _PU + 'av_bsf_list_append2';

(**
 * Finalize list of bitstream filters.
 *
 * This function will transform @ref AVBSFList to single @ref AVBSFContext,
 * so the whole chain of bitstream filters can be treated as single filter
 * freshly allocated by av_bsf_alloc().
 * If the call is successful, @ref AVBSFList structure is freed and lst
 * will be set to NULL. In case of failure, caller is responsible for
 * freeing the structure by av_bsf_list_free()
 *
 * @param      lst Filter list structure to be transformed
 * @param[out] bsf Pointer to be set to newly created @ref AVBSFContext structure
 *                 representing the chain of bitstream filters
 *
 * @return >=0 on success, negative AVERROR in case of failure
 *)
function av_bsf_list_finalize(lst: PPAVBSFList; bsf: PPAVBSFContext): Integer; cdecl; external AVCODEC_LIBNAME name _PU + 'av_bsf_list_finalize';

(**
 * Parse string describing list of bitstream filters and create single
 * @ref AVBSFContext describing the whole chain of bitstream filters.
 * Resulting @ref AVBSFContext can be treated as any other @ref AVBSFContext freshly
 * allocated by av_bsf_alloc().
 *
 * @param      str String describing chain of bitstream filters in format
 *                 `bsf1[=opt1=val1:opt2=val2][,bsf2]`
 * @param[out] bsf Pointer to be set to newly created @ref AVBSFContext structure
 *                 representing the chain of bitstream filters
 *
 * @return >=0 on success, negative AVERROR in case of failure
 *)
function av_bsf_list_parse_str(const str: PAnsiChar; bsf: PPAVBSFContext): Integer; cdecl; external AVCODEC_LIBNAME name _PU + 'av_bsf_list_parse_str';

(**
 * Get null/pass-through bitstream filter.
 *
 * @param[out] bsf Pointer to be set to new instance of pass-through bitstream filter
 *
 * @return
 *)
function av_bsf_get_null_filter(bsf: PPAVBSFContext): Integer; cdecl; external AVCODEC_LIBNAME name _PU + 'av_bsf_get_null_filter';

(**
 * @defgroup lavc_bsfgraph Bitstream filter graph
 * Experimental graph-based API for bitstream filters.
 * @{
 *)

const
(**
 * The number of the filter inputs is not determined just by the filter's static
 * inputs. The filter might add additional inputs during initialization depending
 * on the options supplied to it.
 *)
  AV_BSF_FLAG_DYNAMIC_INPUTS  = (1 shl 0);
(**
 * The number of the filter outputs is not determined just by the filter's static
 * outputs. The filter might add additional outputs during initialization depending
 * on the options supplied to it.
 *)
  AV_BSF_FLAG_DYNAMIC_OUTPUTS = (1 shl 1);
(**
 * The filter is a "metadata" filter - it does not modify the packet data in any
 * way. It may only affect the metadata (i.e. those fields copied by
 * av_packet_copy_props()).
 *
 * More precisely, this means that the data of any packet output by the filter
 * must be exactly equal to some packet that is received on one of its inputs.
 * Furthermore, all packets produced on a given output must correspond to packet
 * received on the same input and their order must be unchanged.
 * Note that the filter may still drop or duplicate the frames.
 *)
  AV_BSF_FLAG_METADATA_ONLY   = (1 shl 2);

  // av_bsf_source_add_packet() flags
  AV_BSF_SOURCE_FLAG_PUSH     = (1 shl 0); ///< Immediately push the packet to the output.
  AV_BSF_SOURCE_FLAG_KEEP_REF = (1 shl 1); ///< Keep a reference to the packet.

  // av_bsf_sink_get_packet() flags
  AV_BSF_SINK_FLAG_PEEK       = (1 shl 0); ///< Read the packet without removing it from the buffer.
  AV_BSF_SINK_FLAG_NO_REQUEST = (1 shl 1); ///< Do not request input; return AVERROR(EAGAIN) if nothing is buffered.

type
(**
 * A link between two filters. This contains pointers to the source and
 * destination filters between which this link exists, and the indexes of
 * the pads involved.
 *)
  PPAVBitStreamFilterLink = ^PAVBitStreamFilterLink;
  PAVBitStreamFilterLink = ^TAVBitStreamFilterLink;
  TAVBitStreamFilterLink = record
    // opaque
  end;

(**
 * A filter pad used for either input or output.
 *)
  PAVBitStreamFilterPad = ^TAVBitStreamFilterPad;
  TAVBitStreamFilterPad = record
    // opaque
  end;

  PAVBitStreamFilterGraph = ^TAVBitStreamFilterGraph;
  PPAVBitStreamFilterGraph = ^PAVBitStreamFilterGraph;

(** An instance of a filter *)
  PPAVBitStreamFilterContext = ^PAVBitStreamFilterContext;
  PAVBitStreamFilterContext = ^TAVBitStreamFilterContext;
  TAVBitStreamFilterContext = record
    (**
     * A class for logging and AVOptions
     *)
    av_class: PAVClass;

    (**
     * The bitstream filter this context is an instance of.
     *)
    filter: PAVBitStreamFilter;

    (**
     * name of this filter instance
     *)
    name: PAnsiChar;

    input_pads: PAVBitStreamFilterPad;  ///< array of input pads
    inputs: PPAVBitStreamFilterLink;    ///< array of pointers to input links
    nb_inputs: Cardinal;                ///< number of input pads

    output_pads: PAVBitStreamFilterPad; ///< array of output pads
    outputs: PPAVBitStreamFilterLink;   ///< array of pointers to output links
    nb_outputs: Cardinal;               ///< number of output pads

    (**
     * Opaque filter-specific private data. If filter->priv_class is non-NULL,
     * this is an AVOptions-enabled struct.
     *)
    priv_data: Pointer;

    (**
     * filtergraph this filter belongs to
     *)
    graph: PAVBitStreamFilterGraph;
  end;

  TAVBitStreamFilterGraph = record
    av_class: PAVClass;

    filters: PPAVBitStreamFilterContext;

    nb_filters: Cardinal;

    (**
     * Sets the maximum number of buffered packets in the filtergraph combined.
     *
     * Zero means no limit. This field must be set before calling
     * av_bsf_graph_config().
     *)
    max_buffered_packets: Cardinal;
  end;

(**
 * Get the name of an AVBitStreamFilterPad.
 *
 * @param pads an array of AVBitStreamFilterPads
 * @param pad_idx index of the pad in the array; it is the caller's
 *                responsibility to ensure the index is valid
 *
 * @return name of the pad_idx'th pad in pads
 *)
function av_bsf_pad_get_name(const pads: PAVBitStreamFilterPad; pad_idx: Integer): PAnsiChar; cdecl; external AVCODEC_LIBNAME name _PU + 'av_bsf_pad_get_name';

(**
 * Get the codec ids supported by an AVBitStreamFilterPad.
 *
 * @param pads an array of AVBitStreamFilterPads
 * @param pad_idx index of the pad in the array; it is the caller's
 *                responsibility to ensure the index is valid
 *
 * @return an array of AVCodecID terminated by AV_CODEC_ID_NONE, or NULL
 *         if the pad has no codec id constrains.
 *)
function av_bsf_pad_get_codec_ids(const pads: PAVBitStreamFilterPad; pad_idx: Integer): PAVCodecID; cdecl; external AVCODEC_LIBNAME name _PU + 'av_bsf_pad_get_codec_ids';

(**
 * Link two filters together.
 *
 * @param src    the source filter
 * @param srcpad index of the output pad on the source filter
 * @param dst    the destination filter
 * @param dstpad index of the input pad on the destination filter
 * @return       zero on success
 *)
function av_bsf_link(src: PAVBitStreamFilterContext; srcpad: Cardinal;
                     dst: PAVBitStreamFilterContext; dstpad: Cardinal): Integer; cdecl; external AVCODEC_LIBNAME name _PU + 'av_bsf_link';

(**
 * Initialize a filter with the supplied parameters.
 *
 * @param ctx  uninitialized filter context to initialize
 * @param args Options to initialize the filter with. This must be a
 *             ':'-separated list of options in the 'key=value' form.
 *             May be NULL if the options have been set directly using the
 *             AVOptions API or there are no options that need to be set.
 * @return 0 on success, a negative AVERROR on failure
 *)
function av_bsf_init_str(ctx: PAVBitStreamFilterContext; const args: PAnsiChar): Integer; cdecl; external AVCODEC_LIBNAME name _PU + 'av_bsf_init_str';

(**
 * Initialize a filter with the supplied dictionary of options.
 *
 * @param ctx     uninitialized filter context to initialize
 * @param options An AVDictionary filled with options for this filter. On
 *                return this parameter will be destroyed and replaced with
 *                a dict containing options that were not found. This dictionary
 *                must be freed by the caller.
 *                May be NULL, then this function is equivalent to
 *                av_bsf_init_str() with the second parameter set to NULL.
 * @return 0 on success, a negative AVERROR on failure
 *
 * @note This function and av_bsf_init_str() do essentially the same thing,
 * the difference is in manner in which the options are passed. It is up to the
 * calling code to choose whichever is more preferable. The two functions also
 * behave differently when some of the provided options are not declared as
 * supported by the filter. In such a case, av_bsf_init_str() will fail, but
 * this function will leave those extra options in the options AVDictionary and
 * continue as usual.
 *)
function av_bsf_init_dict(ctx: PAVBitStreamFilterContext; options: PPAVDictionary): Integer; cdecl; external AVCODEC_LIBNAME name _PU + 'av_bsf_init_dict';

(**
 * Allocate a filter graph.
 *
 * @return the allocated filter graph on success or NULL.
 *)
function av_bsf_graph_alloc: PAVBitStreamFilterGraph; cdecl; external AVCODEC_LIBNAME name _PU + 'av_bsf_graph_alloc';

(**
 * Create a new filter instance in a filter graph.
 *
 * @param[out] filt_ctx A pointer into which the pointer to the newly-allocated context
 *                      will be written on success. May be NULL. Note that it is also
 *                      retrievable directly through AVBitStreamFilterGraph.filters or
 *                      with @ref av_bsf_graph_get_filter().
 * @param[in] filter the filter to create an instance of
 * @param[in] name Name to give to the new instance (will be copied to
 *                 AVBitStreamFilterContext.name). This may be used by the caller to
 *                 identify different filters, libavcodec itself assigns no semantics
 *                 to this parameter. May be NULL.
 * @param[in] graph graph in which the new filter will be used
 *
 * @note On failure and if filt_ctx is not NULL, *filt_ctx will be set to NULL.
 * @return a negative AVERROR error code in case of failure, a non negative value otherwise
 *)
function av_bsf_graph_alloc_filter(filt_ctx: PPAVBitStreamFilterContext;
                                   const filter: PAVBitStreamFilter;
                                   const name: PAnsiChar;
                                   graph: PAVBitStreamFilterGraph): Integer; cdecl; external AVCODEC_LIBNAME name _PU + 'av_bsf_graph_alloc_filter';

(**
 * A convenience wrapper that allocates and initializes a filter in a single
 * step. The filter instance is created from the filter filt and inited with the
 * parameter args.
 *
 * @param[out] filt_ctx A pointer into which the pointer to the newly-allocated context
 *                      will be written on success. May be NULL. Note that it is also
 *                      retrievable directly through AVBitStreamFilterGraph.filters or
 *                      with @ref av_bsf_graph_get_filter().
 * @param[in] name the instance name to give to the created filter instance
 * @param[in] graph_ctx the filter graph
 * @return a negative AVERROR error code in case of failure, a non negative value otherwise
 *
 * @note On failure and if filt_ctx is not NULL, *filt_ctx will be set to NULL.
 * @warning Since the filter is initialized after this function successfully
 *          returns, you MUST NOT set any further options on it. If you need to
 *          do that, call ::av_bsf_graph_alloc_filter(), followed by setting
 *          the options, followed by ::av_bsf_init_dict() instead of this
 *          function.
 *)
function av_bsf_graph_create_filter(filt_ctx: PPAVBitStreamFilterContext;
                                    const filt: PAVBitStreamFilter;
                                    const name: PAnsiChar; options: PPAVDictionary;
                                    graph_ctx: PAVBitStreamFilterGraph): Integer; cdecl; external AVCODEC_LIBNAME name _PU + 'av_bsf_graph_create_filter';

(**
 * Get a filter instance identified by instance name from graph.
 *
 * @param graph filter graph to search through.
 * @param name filter instance name (should be unique in the graph).
 * @return the pointer to the found filter instance or NULL if it
 * cannot be found.
 *)
function av_bsf_graph_get_filter(graph: PAVBitStreamFilterGraph; const name: PAnsiChar): PAVBitStreamFilterContext; cdecl; external AVCODEC_LIBNAME name _PU + 'av_bsf_graph_get_filter';

(**
 * Check validity and configure all the links and formats in the graph.
 *
 * @param graphctx the filter graph
 * @param log_ctx context used for logging
 * @return >= 0 in case of success, a negative AVERROR code otherwise
 *)
function av_bsf_graph_config(graphctx: PAVBitStreamFilterGraph; log_ctx: Pointer): Integer; cdecl; external AVCODEC_LIBNAME name _PU + 'av_bsf_graph_config';

(**
 * Get the index of the source filter in the filtergraph that reported needing
 * input more urgently.
 *
 * @return the index value of a source filter in the filtergraph, or AVERROR(EOF)
 *         if no source is accepting more packets.
 *)
function av_bsf_graph_source_needs_input(const graph: PAVBitStreamFilterGraph): Integer; cdecl; external AVCODEC_LIBNAME name _PU + 'av_bsf_graph_source_needs_input';

(**
 * Free a graph, destroy its links, and set *graph to NULL.
 * If *graph is NULL, do nothing.
 *)
procedure av_bsf_graph_free(graph: PPAVBitStreamFilterGraph); cdecl; external AVCODEC_LIBNAME name _PU + 'av_bsf_graph_free';

(**
 * Initialize the source filter with the provided parameters.
 * This function may be called multiple times, the later calls override the
 * previous ones. Some of the parameters may also be set through AVOptions, then
 * whatever method is used last takes precedence.
 *
 * @param ctx an instance of the source filter
 * @param param the stream parameters. The packet later passed to this filter
 *              must conform to those parameters. All the allocated fields in
 *              param remain owned by the caller, libavcodec will make internal
 *              copies or references when necessary.
 * @return 0 on success, a negative AVERROR code on failure.
 *)
function av_bsf_source_parameters_set(ctx: PAVBitStreamFilterContext; const par: PAVCodecParameters): Integer; cdecl; external AVCODEC_LIBNAME name _PU + 'av_bsf_source_parameters_set';

(**
 * Add a packet to the buffer source.
 *
 * By default, this function will take ownership of the reference(s) and reset
 * the packet. This can be controlled using the flags.
 *
 * If this function returns an error, the input packet is not touched.
 *
 * @param buffer_src  pointer to a source filter context
 * @param packet      a packet, or NULL to mark EOF
 * @param flags       a combination of AV_BSF_FLAG_*
 * @return            >= 0 in case of success, a negative AVERROR code
 *                    in case of failure
 *)
function av_bsf_source_add_packet(ctx: PAVBitStreamFilterContext; pkt: PAVPacket; flags: Integer): Integer; cdecl; external AVCODEC_LIBNAME name _PU + 'av_bsf_source_add_packet';

(**
 * Returns 0 or a negative AVERROR code. Currently, this will only ever
 * return AVERROR(EOF), to indicate that the buffer source has been closed,
 * either as a result of av_bsf_source_close(), or because the downstream
 * filter is no longer accepting new data.
 *)
function av_bsf_source_get_status(ctx: PAVBitStreamFilterContext): Integer; cdecl; external AVCODEC_LIBNAME name _PU + 'av_bsf_source_get_status';

(**
 * Close the source after EOF.
 *
 * This is similar to passing NULL to av_bsf_source_add_packet()
 * except it takes the timestamp of the EOF, i.e. the timestamp of the end
 * of the last packet.
 *)
function av_bsf_source_close(ctx: PAVBitStreamFilterContext; pts: Int64; flags: Cardinal): Integer; cdecl; external AVCODEC_LIBNAME name _PU + 'av_bsf_source_close';

(**
 * Get a packet with filtered data from sink and put it in packet.
 *
 * @param ctx    pointer to a sink filter context.
 * @param packet pointer to an allocated packet that will be filled with data.
 *               The data must be freed using av_packet_unref() / av_packet_free()
 * @param flags  a combination of AV_BSF_SINK_FLAG_* flags
 *
 * @retval AVERROR(EAGAIN) output could not be produced.
 *                         if AV_BSF_SINK_FLAG_NO_REQUEST was not set,
 *                         @ref av_bsf_graph_needs_input can be called to
 *                         know which source needs input more urgently.
 * @retval >= 0            success
 * @retval "another negative error code" legitimate error
 *)
function av_bsf_sink_get_packet(ctx: PAVBitStreamFilterContext; pkt: PAVPacket; flags: Integer): Integer; cdecl; external AVCODEC_LIBNAME name _PU + 'av_bsf_sink_get_packet';

function av_bsf_sink_get_time_base(const ctx: PAVBitStreamFilterContext): TAVRational;
function av_bsf_sink_get_parameters(const ctx: PAVBitStreamFilterContext): PAVCodecParameters; cdecl; external AVCODEC_LIBNAME name _PU + 'av_bsf_sink_get_parameters';

(**
 * @}
 * @}
 *)

implementation

// C returns the 8-byte AVRational in registers. Delphi Win32 uses a hidden
// pointer for such records, so import the register pair as Int64 instead.
function av_bsf_sink_get_time_base_raw(const ctx: PAVBitStreamFilterContext): Int64; cdecl; external AVCODEC_LIBNAME name _PU + 'av_bsf_sink_get_time_base';

function av_bsf_sink_get_time_base(const ctx: PAVBitStreamFilterContext): TAVRational;
var
  Raw: Int64;
begin
  Raw := av_bsf_sink_get_time_base_raw(ctx);
  Move(Raw, Result, SizeOf(Result));
end;

end.
