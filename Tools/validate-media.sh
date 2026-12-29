#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGET="${1:-Win64}"
cd "$ROOT"
SUFFIX=.exe
case "$TARGET" in
  Win64) OUTPUT=win64 ;;
  Win32) OUTPUT=win32 ;;
  fpc) OUTPUT=linux ;;
  fpc-linux)
    OUTPUT=linux
    SUFFIX=
    if [[ -n "${FFMPEG_LIB_DIR:-}" ]]; then
      export LD_LIBRARY_PATH="$FFMPEG_LIB_DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
    fi
    ;;
  fpc-win64) OUTPUT=fpc-win64 ;;
  *) printf 'Use Win64, Win32, fpc (no-link), fpc-linux or fpc-win64.\n' >&2; exit 1 ;;
esac
# Targets share generated fixtures. Hold one workspace lock through generation
# and runtime reads, so another validation cannot truncate an active fixture.
mkdir -p "$ROOT/Bin"
exec 9>"$ROOT/Bin/.media-validation.lock"
flock 9
python3 Tools/test_media_tools.py
./Tools/check-code-style.sh
python3 Tools/check-media-boundary.py Tests/MediaContractCompile.dpr \
  Tests/MediaDirectVideoSmoke.dpr Tests/MediaPacketLifetimeSmoke.dpr Tests/MediaResamplerSmoke.dpr
python3 Tests/Fixtures/generate-media.py
python3 Tests/Fixtures/generate-reader.py
python3 Tests/Fixtures/generate-remux.py
python3 Tests/Fixtures/generate-tracks.py
python3 Tests/Fixtures/generate-filter.py
FAILED=0
BUILD_FLAGS=()
if [[ "$TARGET" == fpc-win64 ]]; then
  # A separate output folder keeps Delphi builds and their DLLs untouched.
  mkdir -p "Bin/$OUTPUT"
  for dll in avcodec-63 avformat-63 avutil-61 swresample-7 avfilter-12 avdevice-63 swscale-10; do
    if ! cmp -s "Runtime/Win64/$dll.dll" "Bin/$OUTPUT/$dll.dll"; then
      cp -p "Runtime/Win64/$dll.dll" "Bin/$OUTPUT/$dll.dll"
    fi
  done
  FPC_UNITS="$(mktemp -d "$ROOT/Bin/$OUTPUT/Units-XXXXXX")"
  trap 'rm -rf -- "$FPC_UNITS"' EXIT
  BUILD_FLAGS=(-Mdelphi -O2 "-Fu$(wslpath -w "$ROOT/Source")" "-Fu$(wslpath -w "$ROOT/Headers")"
    "-Fi$(wslpath -w "$ROOT/Headers")" "-FE$(wslpath -w "$ROOT/Bin/$OUTPUT")" "-FU$(wslpath -w "$FPC_UNITS")")
fi

build_project() {
  case "$TARGET" in
    fpc) ./build-fpc.sh "$1" --no-link ;;
    fpc-linux) ./build-fpc.sh "$1" -O2 ;;
    fpc-win64) "${FPC_WIN64:-fpc.exe}" "${BUILD_FLAGS[@]}" "$(wslpath -w "$ROOT/$1")" ;;
    *)
      ./build.sh "$1" "$TARGET" "${BUILD_FLAGS[@]}" || return 1
      # Stage and compare the seven DLLs once per locked validation run.
      BUILD_FLAGS=(--skip-runtime)
      ;;
  esac
}
for project in Tests/Media*Smoke.dpr Tests/MediaContractCompile.dpr; do
  if ! build_project "$project"; then
    FAILED=1
    continue
  fi
  [[ "$TARGET" == fpc ]] && continue
  if [[ "$TARGET" == fpc-* && "$project" == Tests/MediaResourceSmoke.dpr ]]; then
    printf 'Compiled %s. Resource counters require Delphi Windows.\n' "$project"
    continue
  fi
  executable="./Bin/$OUTPUT/$(basename "${project%.dpr}")$SUFFIX"
  if [[ "$project" == Tests/MediaURLSmoke.dpr ]]; then
    python3 Tools/run-media-url-tests.py "$executable" || FAILED=1
  else
    "$executable" || FAILED=1
  fi
done
for project in Examples/*.dpr; do
  [[ "$(basename "$project")" == DecodeAudio.dpr ]] && continue
  build_project "$project" || FAILED=1
done
exit "$FAILED"
