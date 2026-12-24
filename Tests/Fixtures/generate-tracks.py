#!/usr/bin/env python3
"""Generate a film with several sound and subtitle tracks with a local FFmpeg CLI."""
import argparse
import hashlib
import json
from pathlib import Path
import struct
import subprocess
import tempfile

GERMAN = """1
00:00:00,500 --> 00:00:01,500
Guten Tag

2
00:00:02,000 --> 00:00:04,000
Zw\u00f6lf <i>Boxk\u00e4mpfer</i>
jagen

3
00:00:05,000 --> 00:00:05,600
Ende
"""
ENGLISH = """[Script Info]
ScriptType: v4.00+
PlayResX: 320
PlayResY: 240

[V4+ Styles]
Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
Style: Default,Arial,40,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,-1,0,0,0,100,100,0,0,1,1,0,2,10,10,10,1

[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
Dialogue: 0,0:00:01.00,0:00:03.00,Default,,0,0,0,,Hello, World
Dialogue: 1,0:00:01.00,0:00:02.00,Default,,0,0,0,,{\\an8}Above
"""


def pgs():
    """A Blu-ray subtitle: a white 32x8 box from 1 s to 2 s."""
    def segment(time, kind, data):
        return b"PG" + struct.pack(">IIBH", time * 90, 0, kind, len(data)) + data

    def composition(number, state, objects):
        return struct.pack(">HHBHBBBB", 320, 240, 0x10, number, state, 0, 0, len(objects)) + b"".join(objects)

    window = struct.pack(">BBHHHH", 1, 0, 144, 200, 32, 8)
    rle = (bytes([0x00, 0x80 | 32, 1]) + bytes([0, 0])) * 8
    data = struct.pack(">HBB", 0, 0, 0xC0) + (len(rle) + 4).to_bytes(3, "big") + struct.pack(">HH", 32, 8) + rle
    return b"".join([
        segment(1000, 0x16, composition(0, 0x80, [struct.pack(">HBBHH", 0, 0, 0, 144, 200)])),
        segment(1000, 0x17, window), segment(1000, 0x14, bytes([0, 0, 1, 235, 128, 128, 255])),
        segment(1000, 0x15, data), segment(1000, 0x80, b""),
        segment(2000, 0x16, composition(1, 0, [])), segment(2000, 0x17, window), segment(2000, 0x80, b"")])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ffmpeg", default="ffmpeg")
    parser.add_argument("--output", type=Path, default=Path(__file__).resolve().parents[2] / "Bin/fixtures")
    args = parser.parse_args()
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    version = subprocess.check_output([args.ffmpeg, "-version"], text=True).splitlines()[0]
    with tempfile.TemporaryDirectory(prefix="tffmpeg-fixtures-") as directory:
        temporary = Path(directory)
        (temporary / "german.srt").write_text(GERMAN, encoding="utf-8")
        (temporary / "english.ass").write_text(ENGLISH, encoding="utf-8")
        (temporary / "pictures.sup").write_bytes(pgs())
        (temporary / "original.ttf").write_bytes(b"original test data, not a font")

        def tone(frequency, seconds, offset=0):
            return ["-itsoffset", offset, "-f", "lavfi", "-i", f"sine=frequency={frequency}:sample_rate=48000:duration={seconds}"]

        command = ["-f", "lavfi", "-i", "color=black:size=320x240:rate=25:duration=6",
                   *tone(440, 6), *tone(880, 6), *tone(1320, 4, 1),
                   "-i", temporary / "german.srt", "-i", temporary / "english.ass", "-itsoffset", 1, "-i", temporary / "pictures.sup",
                   "-map", "0:v", "-map", "1:a", "-map", "2:a", "-map", "3:a", "-map", "4:s", "-map", "5:s", "-map", "6:s",
                   "-c:v", "libx264", "-preset", "veryfast", "-pix_fmt", "yuv420p", "-x264-params", "threads=1",
                   "-c:a:0", "aac", "-c:a:1", "ac3", "-c:a:2", "pcm_s16le", "-c:s", "copy",
                   "-metadata:s:a:0", "language=eng", "-metadata:s:a:0", "title=Main",
                   "-metadata:s:a:1", "language=ger", "-metadata:s:a:1", "title=Kommentar",
                   "-metadata:s:a:2", "language=fre",
                   "-metadata:s:s:0", "language=ger", "-metadata:s:s:0", "title=Deutsch",
                   "-metadata:s:s:1", "language=eng", "-metadata:s:s:2", "language=eng",
                   "-disposition:a:0", "default", "-disposition:a:1", "comment", "-disposition:a:2", "0",
                   "-disposition:s:0", "default+forced", "-disposition:s:1", "0", "-disposition:s:2", "0",
                   "-attach", temporary / "original.ttf", "-metadata:s:t:0", "mimetype=application/x-truetype-font",
                   "-threads", "1", "-flags:v", "+bitexact", "-flags:a", "+bitexact", "-fflags", "+bitexact", output / "film.mkv"]
        subprocess.run([args.ffmpeg, "-hide_banner", "-loglevel", "error", "-nostdin", "-y", *map(str, command)], check=True)
        # Every time differs from zero, as in recordings.
        subprocess.run([args.ffmpeg, "-hide_banner", "-loglevel", "error", "-nostdin", "-y", "-itsoffset", "10", "-i", output / "film.mkv",
                        "-map", "0:0", "-map", "0:1", "-map", "0:2", "-map", "0:4", "-c", "copy", "-copyts", "-avoid_negative_ts", "disabled",
                        "-fflags", "+bitexact", output / "film-late.mkv"], check=True)

    names = ("film.mkv", "film-late.mkv")
    hashes = {name: hashlib.sha256((output / name).read_bytes()).hexdigest() for name in names}
    (output / "tracks-generation.json").write_text(json.dumps({"generator": version, "sha256": hashes}, indent=2) + "\n")
    expected_path = Path(__file__).with_name("tracks-hashes.json")
    expected = json.loads(expected_path.read_text()) if expected_path.exists() else None
    if expected is not None and (expected["generator"] != version or expected["sha256"] != hashes):
        raise SystemExit("Fixture generator version/hash mismatch; review Bin/fixtures/tracks-generation.json before qualification")
    print(f"PASS: {len(hashes)} track fixtures generated using {version}")


if __name__ == "__main__":
    main()
