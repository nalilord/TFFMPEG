#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT="${1:-Examples/DecodeAudio.dpr}"
shift || true
EXTRA_FLAGS=()
# Some distributions keep the native startup objects outside FPC's search path.
if CRT_BEGIN="$(gcc -print-file-name=crtbegin.o 2>/dev/null)" && [[ -f "$CRT_BEGIN" ]]; then
  EXTRA_FLAGS+=("-Fl$(dirname "$CRT_BEGIN")")
fi
# A folder with FFmpeg's shared libraries, searched before those of the system.
if [[ -n "${FFMPEG_LIB_DIR:-}" ]]; then
  EXTRA_FLAGS+=("-k-L$FFMPEG_LIB_DIR")
fi
for arg in "$@"; do
  case "$arg" in
    --no-link) EXTRA_FLAGS+=(-Cn) ;;
    *) EXTRA_FLAGS+=("$arg") ;;
  esac
done
mkdir -p "$ROOT/Bin/linux" "$ROOT/Bin/linux/Units"
fpc -B -Mdelphi -Fu"$ROOT/Source" -Fu"$ROOT/Headers" -Fi"$ROOT/Headers" \
  -FE"$ROOT/Bin/linux" -FU"$ROOT/Bin/linux/Units" \
  "${EXTRA_FLAGS[@]}" "$ROOT/$PROJECT"
