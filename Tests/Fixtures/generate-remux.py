#!/usr/bin/env python3
"""Generate reordered, subtitled and chaptered remux fixtures with a local FFmpeg CLI."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import tempfile

SUBTITLES = """1
00:00:00,500 --> 00:00:01,000
First

2
00:00:02,500 --> 00:00:03,000
Second
"""
CHAPTERS = """;FFMETADATA1
title=Original synthetic remux
[CHAPTER]
TIMEBASE=1/1000
START=0
END=2000
title=Opening
[CHAPTER]
TIMEBASE=1/1000
START=2000
END=4000
title=Ending
"""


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

    with tempfile.TemporaryDirectory(prefix="tffmpeg-fixtures-") as directory:
        temporary = Path(directory)
        (temporary / "subtitles.srt").write_text(SUBTITLES)
        (temporary / "chapters.txt").write_text(CHAPTERS)
        inputs = ["-f", "lavfi", "-i", "testsrc=size=64x48:rate=25:duration=4",
                  "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=4"]
        exact = ["-threads", "1", "-flags:v", "+bitexact", "-flags:a", "+bitexact", "-fflags", "+bitexact"]

        def video(gop):
            # One-second GOPs with two B-frames; open GOPs add leading pictures.
            return ["-c:v", "libx264", "-preset", "veryfast", "-pix_fmt", "yuv420p", "-x264-params",
                    f"keyint=25:min-keyint=25:scenecut=0:bframes=2:b-adapt=0:open-gop={gop}:threads=1"]

        audio = ["-c:a", "aac", "-b:a", "64k", "-ac", "2"]
        run([*inputs, "-i", temporary / "subtitles.srt", "-i", temporary / "chapters.txt",
             "-map", "0:v", "-map", "1:a", "-map", "2:s", "-map_metadata", "3", "-map_chapters", "3",
             *video(0), *audio, "-c:s", "srt", "-metadata:s:a:0", "language=deu", *exact, output / "remux.mkv"])
        run([*inputs, "-map", "0:v", "-map", "1:a", *video(1), *audio, *exact, output / "remux-open.ts"])
        run([*inputs, "-map", "0:v", "-map", "1:a", *video(0), *audio, *exact, output / "remux.mp4"])

    names = ("remux.mkv", "remux-open.ts", "remux.mp4")
    hashes = {name: hashlib.sha256((output / name).read_bytes()).hexdigest() for name in names}
    (output / "remux-generation.json").write_text(json.dumps({"generator": version, "sha256": hashes}, indent=2) + "\n")
    expected_path = Path(__file__).with_name("remux-hashes.json")
    expected = json.loads(expected_path.read_text()) if expected_path.exists() else None
    if expected is not None and (expected["generator"] != version or expected["sha256"] != hashes):
        raise SystemExit("Fixture generator version/hash mismatch; review Bin/fixtures/remux-generation.json before qualification")
    print(f"PASS: {len(hashes)} remux fixtures generated using {version}")


if __name__ == "__main__":
    main()
