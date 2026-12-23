#!/usr/bin/env python3
"""Generate interlaced filter fixtures with a local FFmpeg CLI."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ffmpeg", default="ffmpeg")
    parser.add_argument("--output", type=Path, default=Path(__file__).resolve().parents[2] / "Bin/fixtures")
    args = parser.parse_args()
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    version = subprocess.check_output([args.ffmpeg, "-version"], text=True).splitlines()[0]

    def run(arguments):
        subprocess.run([args.ffmpeg, "-hide_banner", "-loglevel", "error", "-nostdin", "-y", *map(str, arguments)], check=True)

    # A white box that moves 4 pixels per field, woven into 25 interlaced frames per second.
    graph = ("color=black:size=128x96:rate=50:duration=2[back];color=white:size=32x48:rate=50:duration=2[box];"
             "[back][box]overlay=x='mod(n*4,96)':y=24,tinterlace=interleave_top,format=yuv420p")
    run(["-f", "lavfi", "-i", graph, "-c:v", "mpeg2video", "-flags:v", "+ilme+ildct+bitexact", "-q:v", "2", "-g", "12", "-threads", "1",
         "-fflags", "+bitexact", output / "interlaced.mkv"])

    names = ("interlaced.mkv",)
    hashes = {name: hashlib.sha256((output / name).read_bytes()).hexdigest() for name in names}
    (output / "filter-generation.json").write_text(json.dumps({"generator": version, "sha256": hashes}, indent=2) + "\n")
    expected_path = Path(__file__).with_name("filter-hashes.json")
    expected = json.loads(expected_path.read_text()) if expected_path.exists() else None
    if expected is not None and (expected["generator"] != version or expected["sha256"] != hashes):
        raise SystemExit("Fixture generator version/hash mismatch; review Bin/fixtures/filter-generation.json before qualification")
    print(f"PASS: {len(hashes)} filter fixtures generated using {version}")


if __name__ == "__main__":
    main()
