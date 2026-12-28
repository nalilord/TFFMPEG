# FFmpeg 9.1 migration

The bindings target FFmpeg 9.1. Native binaries, older source snapshots and local
build artifacts are not included in this repository. Applications migrating from
9.0.2 or 8.1 must rebuild all Pascal units and deploy matching native libraries.

## Changes from 9.0.2

Library major versions and DLL names are unchanged. That does not make the two
releases interchangeable: these bindings use fields and imports that 9.0.2 lacks.
Replace all seven DLLs together.

- Added the experimental bitstream-filter graph API, encoder reconfiguration,
  nested stream groups (`AVStreamGroup.entries`), `avio_open_dir2`, shared file
  mappings and `av_hwframe_get_transfer_buffer`.
- Added chroma location to filter links, buffer sources and buffer sinks, plus the
  previously missing `av_buffersink_get_alpha_mode`.
- Added new codec IDs, profiles, pixel/sample formats, side-data types and the
  5.1.4, 5.1.6, 7.1.4, 7.1.6 and 9.1.4 channel layouts. The numeric values of
  `AV_PIX_FMT_NB`, `AV_SAMPLE_FMT_NB` and `AV_PKT_DATA_NB` changed.
- Corrected `AV_CH_LAYOUT_5POINT1POINT4_BACK`. It was built from back channels;
  FFmpeg defines it with side channels. Its value changes, so check stored masks.
- Upstream deprecated `AVStreamGroup.streams`/`nb_streams`, the tile-grid
  `coded_side_data` fields and the `*POINT4_BACK` layout names. They still work.

FFmpeg 9.1 also changes behavior without changing declarations:

- ID3v2 comments with a descriptor are exported only as
  `comment-<descriptor>-<lang>`. Set `AVFMT_FLAG_LEGACY_ID3V2_COMM_KEYS` to also
  get the old bare descriptor key.
- `avcodec_parameters_to_context` no longer derives `AVCodecContext.delay` from
  `initial_padding`, and a decoder may raise `seek_preroll` (AAC does).

`gain_map.h`, `downmix_info.h` and the hardware-specific `hwcontext_*.h` headers
are not translated.

## Changes from 8.1

- Updated all seven library versions, library names and deprecation guards.
- Removed obsolete codec capability fields and filter/parser internals. Use
  `avcodec_get_supported_config` instead of old `AVCodec` capability arrays.
- Synchronized codec IDs and packet/frame side-data enums. Removed codec IDs
  change subsequent numeric values; do not reuse units compiled against 8.1.
- Added layered-video/TREF stream groups, program-copy APIs and new swscale
  settings, retaining the upstream LCEVC compatibility alias.
- Corrected alpha-mode fields, tile-grid side data, filter-format configuration,
  format-context name, color enums and the pointer return of `sws_getCoefficients`.
- Removed unavailable native imports. Declarations under disabled `FF_API_*`
  guards are not available to callers.

## Validation tools

The Windows ABI probe compares Delphi declarations with matching C development
headers using LLVM-MinGW and a Delphi installation. Run from WSL:

```bash
python3 Tools/check_abi.py --arch Win64 \
  --toolchain /path/to/llvm-mingw --include /path/to/ffmpeg/include \
  --bds-dir /path/to/rad-studio
python3 Tools/check_abi.py --arch Win32 \
  --toolchain /path/to/llvm-mingw --include /path/to/win32-ffmpeg/include \
  --bds-dir /path/to/rad-studio
python3 Tools/check_abi.py --arch Linux64 --include /path/to/linux-ffmpeg/include
python3 Tools/check_exports.py Win64
python3 Tools/check_exports.py Win32
```

`BDS_DIR` can replace `--bds-dir`. Each target requires the matching architecture's
C headers/configuration. Generated probes and results go under ignored `Bin/`.
The export audit reads DLLs installed under `Runtime/Win32` and `Runtime/Win64`.

The reference comparison covers 42 core record sizes, 646 named field offsets
and 1,247 enum values on each Windows architecture and on 64-bit Linux, where clang
and Free Pascal build the probes. The export audit checks 820
public native imports after resolving `FF_API_*` guards. These checks cover the
selected public declarations, not every translated record or feature. Internal
`libavfilter_formats` and `libavformat_url` declarations are excluded from the
public export audit and are unsupported by standard shared runtimes.

Smoke-test commands and their coverage are in [README.md](README.md). Hardware acceleration and older Windows releases require separate
qualification for each application's supported platforms.

## Version isolation

Keep an older binding and its matching native binaries together when maintaining
an older application. Select one version's source/include paths and deployment
files, then rebuild all units. Never combine 8.1 or 9.0.2
units with 9.1 DLLs, or the reverse.
