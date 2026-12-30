# TFFMPEG

**Inspect, decode, convert and record media in Delphi — powered by FFmpeg.**

[![FFmpeg](https://img.shields.io/badge/FFmpeg-9.1-007808)](Runtime/README.md)
[![Delphi](https://img.shields.io/badge/Delphi-Win32%20%7C%20Win64-CC0000)](#compatibility)
[![License](https://img.shields.io/badge/Wrapper_license-BSD--2--Clause-blue)](LICENSE)

TFFMPEG brings FFmpeg to Pascal applications through a high-level media API,
reusable native wrappers and translated headers. Read files, extract frames,
write audio/video, convert formats and capture cameras or microphones using
ordinary Pascal records and interfaces. The media API owns the native packets,
frames, codecs and processing loops for you.

Use the source units directly in console, desktop or service applications.
No VCL or FMX dependency is required.

[Get started](#get-started) · [Examples](#examples) · [Runtime setup](Runtime/README.md) · [Build and test](#build-and-test)

## What you can build

| Task | Included capabilities |
| --- | --- |
| **Inspect media** | Container and stream metadata, codecs, duration, dimensions, channel layouts and decoder availability |
| **Read audio and video** | Files, byte arrays, [seekable streams](Source/TFFmpeg.Media.Streams.pas) and HTTP/HTTPS input, with seeking, timestamps and retained buffers |
| **Work with individual frames** | [Displayed-frame access](Source/TFFmpeg.Media.VideoCursor.pas), optional MPEG-2 indexing and [video segments](Source/TFFmpeg.Media.VideoSegment.pas) with repeat support |
| **Extract and transform images** | Screenshots, BMP/PNG/JPEG, fit/fill/stretch, alpha compositing, pixel aspect and supported orientation transforms |
| **Create media** | Raw audio/video encoding, still-image sequences, H.264 MP4, PCM WAV and Ogg/Opus |
| **Remux and trim losslessly** | Change containers, cut ranges at keyframes, extract, drop or reorder tracks; keeps chapters, tags, cover art and attachments |
| **Encode and multiplex yourself** | [Encoders](Source/TFFmpeg.Media.Encoder.pas) chosen by codec, encoded [packets](Source/TFFmpeg.Media.Packets.pas) from any source, and a [multiplexer](Source/TFFmpeg.Media.Multiplexer.pas) for files, streams and network output |
| **Broadcast transport streams** | Several services with names, PIDs and languages; DVB or ATSC signalling, constant rate, PCR and table intervals |
| **Convert files** | Opus, MP3 and FLAC audio; H.264, HEVC, AV1 and VP9 video presets with quality levels; exact ranges |
| **Filter** | [Crop, rotate, flip, fade, text, logos, volume, loudness](Source/TFFmpeg.Media.Filters.pas), speed and deinterlacing, or any FFmpeg filter description; in conversion, on a reader or before your own encoder |
| **Join** | [Files one after another](Source/TFFmpeg.Media.Join.pas), copied without quality loss if their formats match and converted otherwise, with chapters |
| **Send live** | [Files in real time](Source/TFFmpeg.Media.Live.pas) over UDP, RTP, SRT, TCP, RTMP or HTTP, one after another, to several destinations and recordings at once; encoded only if needed |
| **Preview** | [Thumbnail sheets](Source/TFFmpeg.Media.Thumbnails.pas) and [waveforms](Source/TFFmpeg.Media.Waveform.pas) as data or pictures |
| **Capture and record** | Windows DirectShow discovery, mode queries, camera/microphone capture, bounded preview queues and timed or gracefully stopped recording |

Progress, status and message events, cancellation, operation timeouts and explicit memory bounds
are part of the API. Writers publish completed output only after successful
finalization; existing destinations are protected by default.

## Get started

### 1. Install matching native libraries

This repository contains source code. Download or build **FFmpeg 9.1 shared
libraries** for your application's architecture and deploy them beside the
executable. The [runtime guide](Runtime/README.md) lists the exact DLL versions,
downloads and optional Win32 build recipes.

The H.264 presets require `libx264`; Opus presets require `libopus`. Other presets
name their encoders under [Convert audio or video](#convert-audio-or-video). PNG support
requires a runtime built with zlib. Presets report missing capabilities explicitly.

### 2. Add the Pascal units

Add these directories to your project's unit search path:

```text
Source
Headers
```

Also add `Headers` to the include path. Rebuild all units when changing the
FFmpeg binding or ABI version.

### 3. Inspect a file and save a screenshot

```pascal
program MediaQuickStart;

{$APPTYPE CONSOLE}

uses
  TFFmpeg.Media,
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Images;

var
  Info: TMediaInfo;
  Screenshot: TMediaScreenshot;
begin
  Info:=TFFmpegMedia.ProbeFile('movie.mp4');
  WriteLn('Container: ', Info.FormatName);
  WriteLn('Streams: ', Length(Info.Streams));

  Screenshot:=TFFmpegMedia.SaveScreenshot(
    'movie.mp4', TMediaTime.FromSeconds(1.5), 'screenshot.png');
  WriteLn('Selected frame: ', Screenshot.ActualTime.Seconds:0:3, ' s');
end.
```

Screenshot extraction selects the first displayed frame at or after the requested
time and reports the actual timestamp. Returned metadata and image buffers remain
valid after the input closes.

For exact stream timing, read `TMediaStreamInfo.StartTicks` and
`DurationTicks` in the stream's `TimeBase`. Check `Known` before using
`Value`. These values retain fractions lost in a round trip through
microseconds. The existing `StartTime` and `Duration` keep their original
precision. Replacing either invalidates its ticks. Changing the time base
invalidates both. Use `SetStartTicks` or `SetDurationTicks` to supply a new
value in stream units. `FrameRate` is the average picture rate. The
optional `BaseFrameRate` describes the estimated rate used to represent
timestamps and can differ from the average on variable-rate input.

### Change the container, trim or extract without re-encoding

```pascal
uses
  TFFmpeg.Media,
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Remux;

var
  Remuxed: TMediaRemuxResult;
begin
  TFFmpegMedia.RemuxFile('movie.mkv', 'movie.mp4');
  TFFmpegMedia.RemuxFile('movie.mkv', 'audio.m4a', TMediaRemuxSettings.AudioOnly);
  Remuxed:=TFFmpegMedia.RemuxFile('movie.mkv', 'clip.mp4',
    TMediaRemuxSettings.Range(TMediaTime.FromSeconds(60), TMediaTime.FromSeconds(30)));
  WriteLn('Clip starts at ', Remuxed.ActualStart.Seconds:0:3, ' s');
end;
```

Copied video can only start at a keyframe. A clip therefore begins at the last
keyframe at or before the requested start and reports it as `ActualStart`; its
end stays at the requested position. Use `ConvertFile` when the
start must be exact.

Subtitles, attachments, data and cover art that the target container cannot hold
are skipped and listed in `SkippedStreams`; unsupported audio or video fails. Set
`UnsupportedStreams` to change this, or `StreamIndexes` to choose and order tracks.
Sources without usable timestamps, such as raw H.264, must be converted instead.

### Follow progress, status and messages

Assign handlers to a `TMediaEvents` object and pass it as the last argument of a
remux, conversion, video segment or recording:

```pascal
Events:=TMediaEvents.Create;
try
  Events.OnProgress:=HandleProgress; // Percent, Speed, RemainingMilliseconds, ...
  Events.OnStatus:=HandleStatus;     // Opening ... completed, cancelled or failed
  Events.OnMessage:=HandleMessage;   // Library notes and FFmpeg's own log lines
  TFFmpegMedia.RemuxFile('movie.mkv', 'movie.mp4', TMediaRemuxSettings.Default,
    nil, nil, Events);
finally
  Events.Free;
end;
```

Handlers run on the thread that called the operation. From a worker thread, forward
to VCL/FMX controls with `TThread.Queue`. An exception in a handler stops the
operation. While `OnMessage` is assigned, the library uses FFmpeg's process-wide log
callback and restores FFmpeg's default afterwards; set `NativeMessages:=False` if the
application installs its own. Network addresses, option values and keys are replaced by
`[hidden]`.

Everything else, such as messages from the pipeline blocks and from FFmpeg's worker
threads, reaches a log receiver from which you fetch it whenever you like:

```pascal
Log:=TMediaLog.Listen(mmlWarning);                     // until Log is released
while Log.Receive(Item) do
  WriteLn(Item.Source, ': ', Item.Text);               // for example "h264: ..."
```

To limit FFmpeg's own console output, call `TMediaLog.SetConsoleLevel(mclFatal)`
at startup. This sets the process-wide threshold and leaves the callback
and listener filters alone. Omitting the call keeps the runtime's setting.

### Convert audio or video

For MP3 to Ogg/Opus, the default preset produces 48 kHz stereo at 128 kbit/s:

```pascal
uses
  TFFmpeg.Media,
  TFFmpeg.Media.Convert;

var
  Converted: TMediaConversionResult;
begin
  Converted:=TFFmpegMedia.ConvertAudio('music.mp3', 'music.opus');
  WriteLn('Audio samples per channel: ', Converted.AudioSamples);
end;
```

`TMediaAudioConvertSettings.MP3` (192 kbit/s by default) and `.FLAC` select other
formats. FLAC keeps the sample rate and mono/stereo layout of the source and is
lossless for sources up to 16 bits and two channels.

For audio/video, the presets keep the displayed size and frame rate of the source
and encode at constant quality. Set `Start` and `Duration` for an exact clip:

```pascal
uses
  TFFmpeg.Media,
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Convert;

var
  Settings: TMediaAVConvertSettings;
  Converted: TMediaConversionResult;
begin
  Settings:=TMediaAVConvertSettings.H264OpusMatroska;
  Settings.Start:=TMediaTime.FromSeconds(12.5);
  Settings.Duration:=TMediaTime.FromSeconds(10);
  Converted:=TFFmpegMedia.ConvertFile('input.mp4', 'output.mkv', Settings);
  WriteLn('Video frames: ', Converted.VideoFrames);
end;
```

The clip starts with the picture displayed at `Start`, and audio is cut to the
sample, as precisely as the source timestamps allow (0.5 ms in Matroska); both begin
at zero. `ConvertAudio` settings accept the same range.

To choose the format yourself, use
`H264OpusMatroska(1280, 720, TMediaRate.Create(30000, 1001))`. The H.264 presets with
explicit sizes encode at 2 Mbit/s unless changed. Setting only a width or height
keeps the aspect ratio.

| Preset | Encoders | Use |
| --- | --- | --- |
| `H264AACMP4` | `libx264`, `aac` | Plays almost everywhere |
| `H264OpusMatroska` | `libx264`, `libopus` | Fast; keeps a late audio start |
| `HEVCAACMP4` | `libx265`, `aac` | Usually smaller files; tagged `hvc1` for Apple players |
| `AV1OpusWebM` | `libsvtav1`, `libopus` | Usually smaller files; current browsers |
| `VP9OpusWebM` | `libvpx-vp9`, `libopus` | Browsers without AV1; slowest |

`Output.Video.Quality` selects `mvqCompact`, `mvqBalanced`, `mvqHigh` (the default) or
`mvqVeryHigh`. A level aims for similar quality in every codec;
the file size depends on the material, and synthetic or noisy pictures may not shrink. Use `mvqBitRate` to
target `BitRate` instead:

```pascal
Settings:=TMediaAVConvertSettings.HEVCAACMP4;
Output:=Settings.Output;            // TMediaWriterSettings
Video:=Output.Video;                // TMediaVideoEncoding
Video.Quality:=mvqBalanced;
Output.Video:=Video;
Settings.Output:=Output;
```

Encoders depend on the FFmpeg build. Check `TMediaCapabilities.HasEncoder` before
offering a preset; a missing encoder raises `mecUnsupported`.

`mebHardware` encodes on the graphics card if it can, otherwise in software:

```pascal
Output.Video:=TMediaVideoEncoding.Create(mvcHEVC, 0, 0, TMediaRate.Unknown, mebHardware);
```

It tries NVENC, AMF and Quick Sync with a test picture, once per codec and process;
`TMediaCapabilities.EncoderWorks` and `HardwareBackend` tell the result, and
`VideoEncoderName` what a conversion used. Hardware is much faster for HEVC, less so
for H.264, and usually needs more bits for the same picture. The quality levels for
H.264 and HEVC are measured for AMF on a Radeon RX 6950 XT only; NVENC and Quick
Sync use common values and are untested. Other hardware codecs target a bitrate.
`mebMediaFoundation` normally runs Windows' software encoder.

Video conversion preserves source timing by default. Set
`Settings.VideoTiming:=mvpConstantRate` for constant-rate output, which repeats or
drops pictures as needed and allows B-frames. MPEG-1 and MPEG-2 always use it, at
the nearest standard rate (23.976 to 60) that shows every picture unless you set one.
Use `ConvertURL` for HTTP/HTTPS input or a [live source](#receive-from-the-network).

Pictures stay in the decoder's YUV format from source to encoder and keep the
source's color. Output is 8 bit 4:2:0 unless you ask for more:

```pascal
Video:=Output.Video;
Video.PixelFormat:=mpfNative;                 // the source's depth and chroma, also HDR
Video.Color:=TMediaColorInfo.Rec709;          // optional: convert to another YUV matrix
Output.Video:=Video;
```

Set `TMediaReaderSettings.PixelFormat` to `mpfNative` or a YUV format to read such
pictures yourself, and pass your own planes to `TMediaFrames.CopyVideo`.
Keep 10-bit output when preserving HDR. For an SDR display, use the
[explicit converter](#displaying-pq-and-hlg-pictures)
on native PQ or HLG pictures.

### Encode interlaced video

Set `Scan` for interlaced output with `libx264`, `mpeg2video` or `prores_ks`:

```pascal
Settings:=TMediaAVConvertSettings.H264AACMP4;
Output:=Settings.Output;
Output.MuxerName:='mpegts';
Video:=TMediaVideoEncoding.Create(mvcMPEG2, 720, 576, TMediaRate.Create(25, 1));
Video.Scan:=mscTopFieldFirst;                 // 25 frames, 50 fields: 576i
Video.PixelAspect:=TMediaRate.Create(64, 45); // 16:9 in 720x576
Video.BitRate:=8000000;
Output.Video:=Video;
Output.Audio:=TMediaAudioEncoding.Create(macMP2);
Settings.Output:=Output;
TMediaConvert.MediaFile('input.mxf', 'output.ts', Settings);
```

`FrameRate` counts frames. The conversion takes a new picture for every field, so a
source of 50 pictures per second keeps its motion, and one of 25 shows each picture in
both fields. Interlaced sources of the same size, rate and field order keep their own
fields; others are separated into pictures first, so scaling and filters never mix two
fields. `mscSource` follows the source. Joining and playlists work the same way.
Fine horizontal lines of progressive sources may flicker on interlaced screens.

`TMediaStreamInfo.Scan` reports what a file claims. Pictures given to a writer or an
encoder directly must already contain both fields.

### Apply filters

Add [typed filters](Source/TFFmpeg.Media.Filters.pas) to a conversion. They run in
order on upright pictures, before scaling to the output size:

```pascal
Settings:=TMediaAVConvertSettings.H264AACMP4;
Settings.Deinterlace:=mdiFields;              // 50 fields become 50 pictures
Settings.Speed:=1.25;                         // keeps the pitch
Settings.VideoFilters:=[
  TMediaVideoFilter.Crop(0, 60, 1920, 960),
  TMediaVideoFilter.Overlay('logo.png', TMediaOverlaySettings.Create(manTopRight)),
  TMediaVideoFilter.Text('Live', TMediaTextSettings.Create(48, manBottomLeft)),
  TMediaVideoFilter.Custom('eq=saturation=1.2'),
  TMediaVideoFilter.FadeOut(TMediaTime.FromSeconds(1))];
Settings.AudioFilters:=[
  TMediaAudioFilter.Loudness(-23),            // EBU R 128
  TMediaAudioFilter.FadeOut(TMediaTime.FromSeconds(1))];
TMediaConvert.MediaFile('input.mxf', 'output.mp4', Settings);
```

Filter times count from the start of the output; `Start` and `Duration` select the
range in the source. `TMediaFilters.Apply` wraps any reader the same way, and
`CreateVideo` and `CreateAudio` filter your own pictures and sound before an
encoder. `Custom` accepts any FFmpeg filter description; never build one from
untrusted text. Filters depend on the FFmpeg build, so check
`TMediaCapabilities.HasFilter`; text needs `drawtext`.

### Keep several sound tracks and subtitles

A conversion keeps one video and one sound track unless you select more:

```pascal
uses
  TFFmpeg.Media.Convert,
  TFFmpeg.Media.Tracks,
  TFFmpeg.Media.Subtitles;

Settings:=TMediaAVConvertSettings.H264AACMP4;
Settings.AudioTracks:=TMediaTrackSelection.Languages(['de', 'en']);  // or All, or Streams([2, 1])
Settings.SubtitleTracks:=TMediaTrackSelection.All;
Settings.SubtitleFiles:=[TMediaSubtitleFile.Create('film.fr.srt', 'fra', 'French')];
Converted:=TMediaConvert.MediaFile('film.mkv', 'film.mp4', Settings);
// Converted.Tracks tells what happened to each track.

Settings.BurnIn:=TMediaBurnIn.Track;         // or FromFile('film.srt'): draws into the picture
TMediaSubtitles.SaveFile('film.mkv', 'film.srt');
```

The main sound track is `AudioStreamIndex`, or else the default one of the
selection; a `Streams` list starts with it. Further sound tracks are copied if the
container takes them and range, speed and filters leave them unchanged. Otherwise,
or with `CopyAudioTracks:=False`, `Output.Audio` converts them. Tracks keep their
language, title and flags. FFmpeg does not read track titles back from MP4.

Text subtitles become `mov_text` in MP4 and WebVTT in WebM, and follow the range and
speed. Subtitles stored as pictures, from DVD, Blu-ray or DVB, can only be copied.
`All` and `Languages` leave out what the container cannot hold, with a warning
message; a stream listed by number fails instead. MP4 cannot overlap texts, so
simultaneous ones are joined. Subtitle files may use an old code page: text that is
not valid UTF-8 is read as Windows-1252, or as `CodePage` says. Burning in needs
FFmpeg's `subtitles` filter.

### Read sound with gaps

Recordings with lost packets, and some copied joins, have holes in their sound. By
default reading fails there, so that nothing is lost unnoticed; only up to 10 ms
pass for rounded times, as Matroska files often have them. `FillAudioGaps`
replaces them with silence and keeps sound and picture together:

```pascal
Input:=Settings.Input;
Input.FillAudioGaps:=True;
Settings.Input:=Input;
```

It belongs to the input settings and so works for reading, converting, joining and
waveforms. The first gap is reported as a warning message. Deviations up to 20 ms
are left alone. A late start of the sound is only filled where the container needs
it, as in MP4, and an early end is kept. Sound whose timestamps jump back still fails.

### Send to the network

```pascal
uses
  TFFmpeg.Media.Join,
  TFFmpeg.Media.Live,
  TFFmpeg.Media.Network;

begin
  TMediaLive.SendFile('talk.mp4', 'rtmp://example.com/live/stream-key');
  TMediaLive.SendFiles(['intro.mp4', 'talk.mp4'], 'udp://239.1.1.1:5000', TMediaLive.DefaultSettings);
end;
```

Files are sent at playback speed without a gap between them. RTMP carries FLV, the
other protocols MPEG-TS. Files that suit this are copied, even if a server does not
accept their codec, such as HEVC over RTMP; `Mode:=mjmConvert` always encodes, to
H.264 and AAC by default. The connection is set in the output settings:

```pascal
Network:=TMediaNetworkSettings.Live;
Network.Passphrase:='at least ten characters';   // SRT encryption
Network.LatencyMilliseconds:=400;                // SRT, about four round trips
Network.Listen:=True;                            // wait for the receiver to call

Settings:=TMediaLive.DefaultSettings;
Convert:=Settings.Convert;
Output:=Convert.Output;
Output.Network:=Network;
Convert.Output:=Output;
Settings.Convert:=Convert;
```

`PacketBytes`, `TimeToLive` and `LocalAddress` serve UDP and multicast, and `Options`
passes anything else to the protocol. `Output.TimeoutMilliseconds` limits every
connection step and stalled write, also the wait for a caller; zero waits until
cancelled. With UDP and RTP
nobody notices whether anyone receives. `TMediaCapabilities.HasOutputProtocol('srt')`
tells whether the installed runtime has a protocol; small builds often lack SRT.

The SRT library inside the Windows build of FFmpeg that was tested loses two
handles with every SRT connection that sent pictures, however FFmpeg is called. That
only matters for a program that reconnects many thousand times.

The first connection must succeed. If it is lost later, it is restored for up to a
minute, or as long as you like:

```pascal
Network.ReconnectMilliseconds:=MEDIA_RECONNECT_FOREVER;   // zero fails at once
Network.RetryDelayMilliseconds:=2000;
```

The files run on meanwhile, so that the schedule holds, and sending continues at the
next keyframe with times from zero. A warning message reports the loss and the return.
Without `Realtime` the sender waits instead and loses only what was under way. If the
files end while the connection is lost, an error is raised.

Several destinations share one encoding, and recordings may be among them:

```pascal
var
  Targets: IMediaDestinations;
...
Targets:=TMediaDestinations.Create([
  TMediaDestination.ToAddress('rtmp://example.com/live/stream-key'),
  TMediaDestination.ToAddress('srt://backup.example.com:9000', Network),
  TMediaDestination.ToFile('recording.mkv')]);
TMediaLive.SendTo([TMediaJoinPart.Create('talk.mp4')], Targets, TMediaLive.DefaultSettings);
```

Each has its own thread, connection settings and container and does not disturb the
others. One that is lost for good is left out; the call only fails if none is left or
no address answers at the start. `Targets.States` and `Targets.ErrorTexts` tell how each
one is doing, also from other threads and afterwards. Recordings are kept if you cancel.
Every container must hold the codecs, otherwise the files are encoded.

A receiver that is too slow misses pictures, and at the end it has 15 seconds to take
what is still waiting. After that it is left out as well; `Network.FinishMilliseconds`
sets another time per address, and `MEDIA_FINISH_FOREVER` waits until you cancel.

All files are examined before the first one is sent, which takes some seconds with
hundreds of them. A playlist opens them as it goes.

`TMediaMultiplexerSettings.Network` does the same for your own tracks with
`CreateURL`, where `Connected` tells the current state, and the `Network` property of the remux and writer settings makes their
destination an address; `Network.Destinations` sends to several there too. Set `Network.LiveSource` for sources that are live
already, such as a camera: nothing is held back then, but an outage is still skipped.

### Send a playlist

A playlist can be changed while it is sent, from any thread:

```pascal
uses
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Playlist,
  TFFmpeg.Media.Live;

var
  List: IMediaPlaylist;
  Settings: TMediaPlaylistSettings;
...
List:=TMediaPlaylists.Create;
List.Add(TMediaPlaylistItem.FromFile('opening.mp4'));
List.Add(TMediaPlaylistItem.FromAddress('srt://studio.example.com:9000', TMediaTime.FromSeconds(1800)));
List.Add(TMediaPlaylistItem.FromFile('logo.png', TMediaTime.Unknown, TMediaTime.FromSeconds(10)));

Settings:=TMediaPlaylistSettings.Create(1280, 720, TMediaRate.Create(25, 1));
Settings.Filler:='please-wait.mp4';
TMediaLive.SendPlaylist(List, 'rtmp://example.com/live/stream-key', Settings);   // returns at the end
```

Meanwhile use `Add`, `InsertBefore`, `MoveBefore`, `Remove`, `PlayNow`, `Skip` and
`Clear`; `Entries`, `Current`, `Position` and `Remaining` tell what is going on, and
`Settings.OnChange` reports every item that begins, ends or fails. `Repeats` plays the
list again and again. `Finish` ends after the last item and `Stop` at once.

Everything is encoded in one size and rate, so items of any format follow each other
without a gap; they change at a full picture. The filler, a repeated video or a
picture, is shown while the list is empty and accompanies items without video; without
one the output is black and silent. An item that cannot be played is left out with a
warning.

A live item with a duration takes exactly that long. If its sender is away, the filler
steps in and the connection is tried again; without a duration the item ends instead.
Live sources run about a second late, to bridge short interruptions.

`TMediaLive.SendPlaylistTo` sends to several destinations, and recordings among them.
Only the main sound track of each item is used, and no subtitle tracks.

### Receive from the network

```pascal
uses
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Network,
  TFFmpeg.Media.Remux,
  TFFmpeg.Media.Live;

var
  Settings: TMediaRemuxSettings;
...
// Record ten minutes without encoding
Settings:=TMediaRemuxSettings.Default;
Settings.Input:=TMediaInputSettings.Live;
Settings.Duration:=TMediaTime.FromSeconds(600);
TMediaRemux.CopyURL('udp://239.1.1.1:5000', 'recording.mkv', Settings);

// Pass a stream on to two servers and record it
TMediaLive.Relay('srt://source.example.com:9000', TMediaDestinations.Create([
  TMediaDestination.ToAddress('rtmp://example.com/live/stream-key'),
  TMediaDestination.ToAddress('srt://backup.example.com:9000'),
  TMediaDestination.ToFile('relay.mkv')]), TMediaLive.RelaySettings);
```

`udp`, `rtp` with MPEG-TS, `srt`, `tcp`, `rtmp`, `rtmps` and `rtsp` addresses work wherever
`http` and `https` do: `TMediaReader.OpenURL` for decoded pictures and sound,
`TMediaPacketReader.OpenURL` for packets, `TMediaProbe.ProbeURL`, and `TMediaConvert.MediaURL`
to encode. The time begins at zero with the first keyframe, so joining a running
stream may take as long as the distance between two keyframes, plus about a second
to recognize the tracks. There is no seeking, and converting is limited to one sound
track without the source's subtitles; copying keeps all tracks.

For packet applications that manage their own startup and clock, set
`Network.KeepAllPackets:=True` before assigning `Input.Network`.
This keeps earlier sound, partial groups of pictures and untimed keyframes
as the demuxer delivers them. A stop token or silence limit allows a last
complete packet from the interrupted read. Cancellation of the operation
still aborts the read. A receiver must then decide what it can
decode and how to handle missing times. The default still waits for a
timed keyframe on live streams.

`Input.Network` holds the connection settings:

```pascal
Input:=TMediaInputSettings.Live;
Network:=Input.Network;
Network.Listen:=True;                   // wait for the sender to call
Network.Passphrase:='at least ten characters';
Network.StopToken:=Stop.Token;          // Stop:=TMediaCancellation.CreateSource
Network.EndAfterMilliseconds:=5000;
Input.Network:=Network;
Settings.Input:=Input;
```

Cancelling the `StopToken` ends the input, and the recording is completed as usual.
Cancelling the operation's own token discards it. The input also ends when the sender
hangs up or, with `TMediaInputSettings.Live`, when nothing has arrived for ten
seconds; a warning message tells which. `TimeoutMilliseconds` is an error instead. A lost
connection to a sender is not restored; call again and record to a new file.

Lost data does not stop a conversion: damaged pictures are left out and missing sound
becomes silence, with a warning each. Copying passes the damage on.
`TMediaCapabilities.HasInputProtocol` tells what the runtime can receive.

### Join files, edit chapters and draw previews

```pascal
uses
  TFFmpeg.Media.Types,
  TFFmpeg.Media.Images,
  TFFmpeg.Media.Join,
  TFFmpeg.Media.Remux,
  TFFmpeg.Media.Thumbnails,
  TFFmpeg.Media.Waveform;

var
  Joined: TMediaJoinResult;
  Chapters: TMediaRemuxSettings;
begin
  Joined:=TMediaJoin.Files(['intro.mp4', 'talk.mp4', 'credits.mp4'], 'all.mp4');
  if NOT Joined.Copied then
    WriteLn('Converted, because ', Joined.Reason);

  Chapters:=TMediaRemuxSettings.Default;
  Chapters.Chapters:=[TMediaChapter.Create('Welcome', TMediaTime.FromSeconds(0)),
    TMediaChapter.Create('Questions', TMediaTime.FromSeconds(1800))];
  TMediaRemux.CopyFile('talk.mp4', 'talk-chapters.mp4', Chapters);

  TMediaThumbnails.SheetFile('talk.mp4', 'sheet.jpg');
  TMediaImages.SaveFile(TMediaWaveform.AnalyzeFile('talk.mp4').Render(1200, 200), 'wave.png', TMediaImageWriteSettings.Default);
end;
```

Joining uses the default video and audio stream of every file, and further tracks if
you select them. By default it
copies when codec, size, pixel and sound format and encoder settings match, and
otherwise converts everything to the format of the first file; `Joined.Reason`
tells why. `Mode` forces either way. `TMediaJoin.Parts` joins ranges: an exact
start needs conversion, while copying begins at the keyframe before it. Each file
becomes a chapter; `Chapters` can keep the sources' own ones instead. A file without
sound becomes a silent part.

`Convert.AudioTracks` and `Convert.SubtitleTracks` select tracks as in a conversion,
also when copying:

```pascal
Join:=TMediaJoinSettings.Default;
Convert:=TMediaAVConvertSettings.H264AACMP4;
Convert.AudioTracks:=TMediaTrackSelection.All;
Convert.SubtitleTracks:=TMediaTrackSelection.Languages(['de', 'en']);
Join.Convert:=Convert;
Joined:=TMediaJoin.Files(['part1.mkv', 'part2.mkv'], 'all.mkv', Join);
```

Tracks with the same language and purpose, such as commentary or forced subtitles,
continue each other, in whatever order the files have them. A `Streams` list means
the same numbers in every file. Sound that a file lacks becomes silence, which needs
conversion; missing subtitles stay empty. When copying, a sound track that is shorter
than its file leaves a gap, which players skip but `TMediaReader` refuses to read
across unless `FillAudioGaps` is on; `mjmConvert` fills it. `SubtitleFiles` and `BurnIn.FromFile` count from the
beginning of the joined file. `Joined.Tracks` lists what was kept or left out.

`TMediaInfo.Chapters` reads chapters. Conversions keep them, cut to the converted
range and adjusted to its speed, unless `CopyChapters` is off or
`Output.Chapters` supplies others.

Thumbnails decode from the keyframe before each position. In long files,
`Exact:=False` shows those keyframes themselves and is many times faster.
A waveform holds minimum, maximum and RMS per channel; `Resample` fits it to
the pixels you have without reading the file again.

### Encode and multiplex your own media

Choose a codec, feed the encoder pictures or sound from any source and connect it
to a multiplexer track:

```pascal
Video:=TMediaEncoder.CreateVideo(mvcH264, 1920, 1080, TMediaRate.Create(25, 1));
Audio:=TMediaEncoder.CreateAudio(macAAC);
Mux:=TMediaMultiplexer.CreateFile('movie.mp4', mcfMP4);
Mux.AddTrack(Video);
Mux.AddTrack(Audio);

for I:=0 to PictureCount - 1 do
begin
  Video.SubmitVideo(Picture(I));     // IMediaVideoFrame, 40 ms each
  Audio.SubmitAudio(Sound(I));       // IMediaAudioBuffer
end;

Video.Finish;
Audio.Finish;
Mux.Finish;                          // publishes the file
```

To produce pixels in the final encoder storage, use
`TMediaEncoder.CreateVideoFrames(Settings)`. Check `InputFormat` for the
actual layout. `SubmitPicture(Fill, UserData, FirstTick, DurationTicks)`
calls `Fill` once with writable `TMediaPicturePlanes`. Write every active
row, respect each stride and let go of the pointers on return. A failed
fill does not consume the timestamp. Never call back into the encoder
from `Fill`. The encoder reuses memory only after the codec releases it.

This standalone mode permits B-frames with signed, strictly increasing
presentation ticks in `Format.TimeBase`. A duration of zero means unknown.
`ReorderDelay` describes picture reordering, independently of lookahead.
Receive packets in decode order and call `Finish` to drain. To update the
peak rate and buffer along with the target, use `ChangeRateLimits`. Reopen
when the implementation declines. Set `maxrate` and `bufsize` at open for
libx264 and avoid fixed HRD signalling for a changing rate.

For a file built from decoded frames, find the container name with
`TMediaCapabilities.FileMuxerName(Filename)` and set `Settings.MuxerName`.
`TMediaWriter.OpenFrames` returns an `IMediaFrameWriter`. With generated
timing, `SubmitSound` takes decoded `IMediaSound`, including planar samples.
Matching input goes directly into codec frames. When the format differs,
one converter processes the stream and drains before the audio encoder.
Choose `SubmitSound` or `SubmitAudio` for the entire file.

For PCM already in the encoder layout, `TMediaEncoder.CreateAudioFrames`
returns an `IMediaAudioEncoder`. Call `InputFormat.Planes(SampleCount)`,
supply the plane addresses and call `SubmitAudioTicks(Planes, FirstSample)`.
The encoder reads the planes during submission and fills codec frames directly.
Sample positions can be negative. Keep blocks consecutive for a continuous run.
A jump sends the previous partial frame and starts at the new position. Choose
either this input or `SubmitAudio` for the session. `Finish` drains a short
last frame. When describing an external track, `TMediaTrackFormats.Audio`
also accepts the frame size and the initial encoder padding in samples.

Submit tracks roughly in parallel. `TMediaMultiplexer.CreateStream` writes to
application code and `CreateURL` to the network, as [shown below](#send-to-the-network).
To copy existing media,
add a track with a format from `TMediaPacketReader` and submit its packets. Without
a sink, an encoder keeps its packets for `Receive`.

An MPEG-TS output can carry several services. Zero keeps the default of a value:

```pascal
Broadcast:=TMediaBroadcastSettings.DVB(77, 1234, 'My Network');
Broadcast.MuxRate:=8000000;                 // constant, filled with null packets
Broadcast.SendAheadMilliseconds:=700;       // receiver buffering
Broadcast.FirstPMTPID:=512;
Settings:=TMediaMultiplexerSettings.Create(mcfMPEGTS);
Settings.Broadcast:=Broadcast;
Mux:=TMediaMultiplexer.CreateFile('services.ts', Settings);

Service:=Mux.AddProgram(101, 'First Channel', 'My Provider');
Service.AddTrack(Video, 256);
Service.AddTrack(Audio, 257, 'eng');
```

FFmpeg writes the tables. It assigns PMT PIDs in program order, uses one service type
for all services, and offers no EIT or custom descriptors.

### Decode and convert inside your own player or graph

Programs with their own threads, clock and queues can drive each step themselves.
Nothing here starts a thread of its own, except the codec threads you allow:

```pascal
Packets:=TMediaPacketReader.OpenFile('movie.mp4');
Decoder:=TMediaDecoder.CreateVideo(Packets.Formats[VideoIndex]);
Converter:=TMediaTransform.CreateVideo(mpfBGRA32, 1280, 720);

repeat
  case Decoder.Receive(Picture) of
    mssOutput:
      if WorthShowing(Picture.Timestamp) then          // before the costly part
        Converter.ConvertInto(Picture, TMediaFrames.Layout(mpfBGRA32, 1280, 720, Surface));
    mssNeedsInput:
      if NOT NextVideoPacket(Packet) then
        Decoder.Finish
      else
        while NOT Decoder.Submit(Packet) do
          Drain(Decoder);                              // take the pictures first
    mssEnd: Break;
  end;
until False;
```

`Convert` returns a new picture instead, or the same one when it already fits.
Every frame is an `IMediaPicture` through `TMediaFrames.Picture`: `Planes` gives the
addresses and strides, valid for as long as you hold the picture. Pictures come in
planar YUV with 8 or 10 bits, packed 4:2:2, NV12, NV21, P010, gray and RGB in every
byte order. `TMediaVideoConverterSettings.Threads` lets several threads share one
picture. A 4K picture from 10-bit to BGRA took 3 ms on eight threads instead of 15 on
one in our test; small pictures gain nothing.
`PresentationTicks` with `TimeBase` gives the exact time. Settings choose the decoder,
its threads and pictures to skip.

A decoder normally rejects options it does not recognize. To share the
same list across several decoders, set `TMediaDecoderSettings.AllowUnusedOptions`
to `True`. The decoder still checks option names, scope and values it
consumes. The default is `False`.

For a live stream that supplies codec headers before the decoded format
is known, call `TMediaTrackFormats.DecoderInput` with the media kind,
codec name, packet time base and initialization bytes. For example, pass
the AVC configuration record for H.264 or AudioSpecificConfig for AAC.
Use that format with `TMediaPackets.Create` and the decoder. The first
decoded picture or sound gives the actual dimensions or sample layout.
The `Video` and `Audio` track factories still require complete settings
for writers.

Keep the original reader packet whenever possible. Its payload alone
cannot tell you how many decoded samples to drop. `TMediaPackets.Details`
reads the packet flags and sample trimming instructions without copying
the payload. `TMediaTrackFormats.AudioTiming` reads frame size, start and
end padding and seek preroll from a sound track. These are sample counts
per channel. Packet trimming may already account for track padding.

When sending access units across a boundary that requires a copy, carry
the details with the ticks and bytes. For example, to rebuild one packet

```pascal
Bytes:=TMediaPackets.Data(Packet);
Details:=TMediaPackets.Details(Packet);
Rebuilt:=TMediaPackets.Create(Bytes.Format, Bytes.Data, Bytes.Size,
  Bytes.PresentationTicks, Bytes.DecodeTicks, Bytes.DurationTicks,
  Bytes.Keyframe, Details);
```

Creation copies the bytes and restores the flags and both trim counts.
It rejects changes to codec headers or parameters, encryption and any
unrepresented side data. Use the original packet for those cases.
Application-defined packets and tracks have no extra details or timing
through the standard interfaces. The queries return zeroed records.

After `Submit` succeeds you can release your packet immediately, including
with frame threading. If submission returns false, receive output and retry
that same packet. The [packet lifetime test](Tests/MediaPacketLifetimeSmoke.dpr)
checks both cases through drain. Set `KeepMissingDecodeTimes` on the input
only when the application can leave missing DTS unknown. The default still
looks ahead to recover those times.

`TMediaFrames.TryFullPlanes` checks whether the entire padded stride of
each plane is backed by storage. Hold the picture while reading it. For
writable destinations, `DirectRows` permits a scaler to use padding through
the next 64-byte row boundary, including the final row. Short scaled rows
are rejected in that mode. With the default settings the padding is preserved.
The [direct video test](Tests/MediaDirectVideoSmoke.dpr) also shows how to
choose exact filter ticks, bound pending output and disable automatic conversions.

To mix this with your own FFmpeg calls, `TFFmpeg.Media.Interop` turns pictures,
sound, packets and track formats into `PAVFrame`, `PAVPacket` and
`PAVCodecParameters` and back without copying the data.
`ShareSound` keeps the caller's frame. If you already own a reference-counted
audio frame, `AdoptSound` moves it into a sound with the presentation ticks
you supply. On success the frame variable becomes nil. On failure it still
belongs to you.

Sound works the same way, with `TMediaDecoder.CreateAudio` and a converter that you
feed and empty step by step:

```pascal
Settings:=TMediaAudioConverterSettings.Create(msfFloat32, 48000, 2);
Settings.BlockSamples:=1024;                           // equal blocks, only the last is shorter
Converter:=TMediaTransform.CreateAudio(Settings);

while Decoder.Receive(Sound) = mssOutput do            // often planar: Sound.Planes
begin
  Converter.Submit(Sound);
  while Converter.Receive(Block) = mssOutput do
    Play(Block.Planes.Planes[0], Block.Planes.PlaneBytes, Block.PresentationTicks);
end;
```

`Finish` brings out the rest at the end, `Reset` drops it after a seek. Block times
count samples, so they are exact even where the container rounds its own; where the
sound really jumps, the next block says so with `FollowsGap`. 8-bit, 16-bit, 32-bit
and 64-bit samples, whole or float, are supported, packed or planar.
Applications with their own clock and fixed PCM layout can instead use
`TMediaTransform.CreateResampler`. Supply disjoint source and destination
planes, check `RequiredSamples` before each conversion and drain until zero.
The resampler keeps no caller pointers. See the [caller storage test](Tests/MediaResamplerSmoke.dpr).

[MediaFileCheck](Tests/MediaFileCheck.dpr) runs your own files through these blocks
and the reader and compares every picture and sample.
[MediaEndurance](Tests/MediaEndurance.dpr) sends, receives, plays lists and converts
for as many minutes as you like and watches memory, handles and missing pictures.

Encoders take your own memory without a copy, and can be steered while they run:

```pascal
Planes:=TMediaFrames.Layout(mpfBGRA32, 1920, 1080, Surface);
Picture:=TMediaFrames.BorrowVideo(Planes, GiveBack, MySurface, TMediaTime.Unknown, TMediaTime.Unknown);
Encoder.SubmitVideo(Picture);                          // GiveBack runs once, when nobody reads it any more

Encoder.RequestKeyframe;                               // for the next picture
if NOT Encoder.ChangeBitRate(3000000) then
  ReopenEncoder;
```

`GiveBack` is a plain procedure and may run on another thread. FFmpeg reads up to
`MEDIA_SPARE_BYTES` past the end of a picture; allocate that much more and say so in
`Planes.SpareBytes`, or a picture that ends at a memory page is copied. A new bit
rate works with NVENC, Quick Sync, and libx264 opened with `maxrate` and `bufsize`.
`SubmitVideoTicks` takes exact times in the encoder's time base, which
`TMediaVideoEncoding.TimeBase` sets for preserved timing. `ReceiveStep` tells "needs
input" from "end", and `TMediaPackets.Data` reads encoded data in place.

`IMediaPacketReader.Info` is the opening snapshot. For changing radio titles,
query `IMediaPacketMetadata` with `Supports` on the same thread between reads.
`CurrentMetadata` returns a detached copy of the current container tags.
Pass a stream index for that stream's tags. Copies survive the next read
and closing the reader. For HTTP or HTTPS playlists with encrypted segments,
set `Network.AllowEncryptedSegments` before assigning the network settings
to the input. This permits the crypto wrapper only for those transports
and leaves local files blocked.

The packet reader delivers only what you want, and subtitles are decoded the same way:

```pascal
Packets.SelectStreams([VideoIndex, SubtitleIndex]);    // the rest is left out while reading
Packets.Seek(Position, SubtitleIndex);                 // the last subtitle that began before
Cover:=Packets.Cover;                                  // an image file as a packet, or nil

Decoder:=TMediaSubtitles.CreateDecoder(Packets.Formats[SubtitleIndex]);
if Decoder.Receive(Cue) = mssOutput then
begin
  Show(Cue.Text, Cue.StartTime, Cue.EndTime);          // plain text of any format
  for I:=0 to Cue.RegionCount - 1 do                   // or pictures, on a canvas of
    Draw(Cue.Regions[I]);                              // CanvasWidth x CanvasHeight
end;
```

`Cue.Events` with `Decoder.ScriptHeader` holds the styled ASS text for a renderer such
as libass. The end may be unknown: a Blu-ray subtitle stays until the next cue, which
says so with `ClearsPrevious`. `TMediaSubtitles.OpenFile` reads subtitle files, also in
old encodings.

#### Displaying PQ and HLG pictures

Read `mpfNative` pictures to retain the original color information.
Use `TMediaTrackFormats.HasHDRTransfer(Format)` to inspect a track before
decoding, and `TMediaFrames.HasHDRTransfer(Picture)` to check each decoded
picture. Both return true for PQ or HLG, and false for absent input or an
unknown transfer. A transfer tag alone does not guarantee that the rest of
the color description is complete.

For an SDR display, enable tone mapping on a packed RGB converter.

```pascal
Options:=TMediaVideoConverterSettings.Create(mpfBGRA32);
Options.ToneMapToSDR:=True;
Converter:=TMediaTransform.CreateVideo(Options);
DisplayPicture:=Converter.Convert(DecodedPicture);
```

PQ and HLG YUV pictures need BT.2020 primaries, a BT.2020 non-constant
luminance matrix and a known limited or full range. The result uses
full-range BT.709 RGB. `ConvertInto` performs the same perceptual
transform into caller-owned RGB storage. Unsupported HDR descriptions
and destinations raise `mecUnsupported`. SDR pictures take their ordinary
path. The default RGB conversion and the direct RGB reader still reject
HDR YUV.

For repeated seeks or short clips, set
`Options.ToneMapCache:=TMediaTransform.CreateToneMapCache` once and reuse
the settings. The cache keeps one idle software context. Active converters
stay on their own threads. A second converter can run independently
while the first is busy. Releasing a converter returns its setup for
the next one, even across a worker restart. The next picture determines
the dimensions, layout and color transform. The cache does not retain
the caller's pictures or destination rows. Call `Clear` to drop idle
storage or release the settings and converters. Supplying a cache alone
does not enable tone mapping.

### Read streams and select frames

Use `TMediaInputStreams.Take` to wrap a seekable `TStream` in an owning interface.
Pass it to [TMediaReader.OpenStream](Source/TFFmpeg.Media.Reader.pas) to read
incrementally from byte zero. Give each reader its own cursor and keep the
content stable until the reader closes.

To select a frame by its zero-based position in display order, set
`Settings.AudioStreamIndex:=-2` and use `TMediaVideoCursor.CreateStream`.
`FrameAt(12)` returns the thirteenth displayed frame. Backward requests normally
restart decoding from the beginning. For compatible MPEG-2 elementary streams,
enable the [optional index](Source/TFFmpeg.Media.MPEG2Index.pas) to restart near
the requested frame. See the [cursor test](Tests/MediaVideoCursorSmoke.dpr)
for byte-array and stream examples.

### Encode video segments

[TMediaVideoSegment.ConvertFile](Tests/MediaVideoSegmentSmoke.dpr) writes a
finite video-only range at a constant frame rate. Set `FStart` and `FDuration`
to select the range. To repeat a source interval starting at the first displayed
frame, set `FRepeatDuration` to the cycle length. The converter verifies source
coverage and reports the extra duration of the last frame as `FTailPadding`.

Two [video encoding settings](Source/TFFmpeg.Media.Writer.pas) control picture
placement and groups of pictures (GOPs).

- `IntraFrames` requests intra pictures at sorted, distinct, zero-based frame
  indices. `Finish` rejects indices beyond the submitted frames.
- `ClosedGOP` requests independently decodable groups. It defaults to false.
  MPEG-2 also needs a compatible scene-change policy, such as
  `sc_threshold=1000000000`.

Encoder behavior varies. Verify the output when you need specific random-access
boundaries. The [MPEG-2 regression test](Tests/MediaIntraFramesSmoke.dpr) checks
the requested pictures, GOP headers and decoded frame count with zero and
three B-frames.

### Inspect MPEG-1 Layer II audio

[`TMediaMPEG1Audio.TryInspectLayer2`](Source/TFFmpeg.Media.MPEG1Audio.pas)
checks the structure of a complete, constant-profile raw stream without decoding
it. It reports sample rate, bitrate, channel count, CRC presence and exact frame,
sample and byte counts. The [inspection test](Tests/MediaMPEG1AudioSmoke.dpr)
shows how the borrowed stream position is restored, including on cancellation.

## Examples

Every high-level example is a complete console program using public units.

| Example | What it demonstrates |
| --- | --- |
| [MediaInfo](Examples/MediaInfo.dpr) | Inspect container and stream information |
| [ReadMedia](Examples/ReadMedia.dpr) | Read decoded audio/video with end, timeout and cancellation handling |
| [ReadURL](Examples/ReadURL.dpr) | Read HTTP/HTTPS input with an operation timeout |
| [GrabFrame](Examples/GrabFrame.dpr) | Save a screenshot as BMP, PNG or JPEG |
| [WriteSamples](Examples/WriteSamples.dpr) | Generate and write raw PCM audio |
| [ImagesToMP4](Examples/ImagesToMP4.dpr) | Turn still images into H.264 video with rational timing |
| [RemuxMedia](Examples/RemuxMedia.dpr) | Remux, trim or extract audio without re-encoding, printing events |
| [FilterVideo](Examples/FilterVideo.dpr) | Deinterlace, change speed, add text, a logo, fades and loudness |
| [JoinFiles](Examples/JoinFiles.dpr) | Join files, copying if their formats match |
| [SendLive](Examples/SendLive.dpr) | Send files in real time over UDP, SRT or RTMP |
| [SendPlaylist](Examples/SendPlaylist.dpr) | Change a playlist by typing commands while it is sent |
| [ReceiveLive](Examples/ReceiveLive.dpr) | Record a live stream or pass it on to several destinations |
| [ConvertTracks](Examples/ConvertTracks.dpr) | Keep all sound and subtitle tracks, add or burn in a subtitle file |
| [BroadcastMux](Examples/BroadcastMux.dpr) | Combine files into one DVB transport stream, one service each, without re-encoding |
| [ConvertAudio](Examples/ConvertAudio.dpr) | Convert audio with progress and cancellation |
| [ConvertVideo](Examples/ConvertVideo.dpr) | Convert AV tracks with preserved timing or explicit CFR |
| [ListDevices](Examples/ListDevices.dpr) | Enumerate cameras, microphones and their modes |
| [CaptureDevice](Examples/CaptureDevice.dpr) | Consume live samples through bounded queues |
| [RecordDevice](Examples/RecordDevice.dpr) | Record video, audio or both; finish gracefully or cancel |

[DecodeAudio](Examples/DecodeAudio.dpr) demonstrates the lower-level wrappers
when you need direct control over native decoding and resampling.

### Camera and microphone recording

Build the device examples, then inspect the current device list:

```bash
./build.sh Examples/ListDevices.dpr Win64
./build.sh Examples/RecordDevice.dpr Win64
./Bin/win64/ListDevices.exe --modes
```

Pass the listed video and audio indexes to `RecordDevice`. For example, **if** your
camera is index `0` and microphone is index `2`:

```bash
./Bin/win64/RecordDevice.exe 0 2 10 recording.mkv
```

Use `-1` to disable a source: video-only recordings use H.264 MP4; audio-only
recordings use Ogg/Opus. Optional `--stop-after-ms 5000` finalizes queued media;
`--cancel-after-ms 5000` aborts without publishing output.

Application code uses `TFFmpeg.Media.Devices` and `TFFmpeg.Media.Recording`.
Importing the file-only facade does not add an `avdevice` dependency.

## API essentials

- **Start with defaults or a preset.** Use constructors such as
  `TMediaReaderSettings.Default` and `TMediaWriterSettings.H264MP4`; a zeroed
  settings record is not necessarily valid.
- **Samples own their data.** Audio/video samples are immutable, reference-counted
  interfaces. Retained samples survive subsequent reads, seeks and session closure.
- **Time is explicit.** `TMediaTime` distinguishes known, unknown and estimated
  timestamps; `TMediaRate` represents rational rates. Reader audio defaults to
  interleaved S16 at 48 kHz stereo, and video to BGRA32.
- **Finish output deliberately.** `IMediaWriter.Finish` drains encoders and publishes
  the file. `Abort` or destruction discards unfinished output. Overwriting is opt-in.
- **Handle read outcomes.** Readers distinguish samples, EOF, cancellation and
  timeout. Other failures use `EFFmpegMediaError` with an operation, category and
  optional native error code.
- **Stop capture before releasing it.** `Stop` cancels native reads and joins the
  worker. Preview can drop old video frames; recording reports queue overruns.
  Recording presets use explicitly estimated audio sample-clock timing with
  bounded native jitter and drift, while preserving variable video cadence.

The public entry points live in [TFFmpeg.Media](Source/TFFmpeg.Media.pas).
Reader, writer, image, conversion and device settings are declared in the
corresponding `TFFmpeg.Media.*` units. `TFFmpeg.Media.Internal.*` units are
implementation details.

For native integration, the `TFFmpeg.Input`, `.Decoder`, `.Encoder`, `.Output`,
`.AudioResampler`, `.VideoScaler` and `.StillImage` wrappers remain available.
Their native pointers and ownership rules differ from the high-level interfaces;
see the lower-level example before mixing APIs.

## Compatibility

| Target | Validation |
| --- | --- |
| **Delphi Win64** | Native tests and examples with compiler 36.0 (RAD Studio 23.0) and FFmpeg 9.1 |
| **Delphi Win32** | Native tests and examples with compiler 36.0 (RAD Studio 23.0) and the matching Win32 runtime |
| **FPC 3.2.2 / Win64** | Media tests including threaded decoding, subtitle rendering and Unicode paths. Resource counters and physical capture require Delphi Windows. |
| **FPC 3.2.2 / Linux x86-64** | All media tests except the Windows-only resource test, with FFmpeg 9.1 built from source; no device capture |
| **DirectShow devices** | With FFmpeg 9.0.2: physical Logitech C922 camera/microphone tested on both Windows targets, including recording, busy access, USB disconnect and repeated stop/reopen |

The high-level capture backend requires Delphi on Windows. Device stop latency
and timestamp behavior depend on the driver. There is no automatic reconnect or
long-term clock-rate correction. AAC in MP4 cannot begin later than the picture, so
silence fills a late start. H.264/Opus Matroska keeps relative AV offsets.
Hardware-accelerated decoding is outside the high-level API's current scope.

## Build and test

The build scripts run from **WSL** with a licensed Delphi installation. Place all
seven matching DLLs in `Runtime/Win64/` or `Runtime/Win32/`; `build.sh` stages them
beside the executable in `Bin/`.

```bash
./build.sh Examples/MediaInfo.dpr Win64
./Bin/win64/MediaInfo.exe 'C:\Media\movie.mp4'

./build.sh Examples/MediaInfo.dpr Win32
./Bin/win32/MediaInfo.exe 'C:\Media\movie.mp4'
```

Arguments passed to Windows executables must use Windows-compatible paths.
`BDS_DIR` selects the RAD Studio installation using a WSL path; `BDS_VERSION`
selects a version under the standard installation directory. The script prefers
`23.0` and falls back to `37.0` when available. Individual overrides are `DCC32`, `DCC64`,
`DELPHI_LIB_WIN32` and `DELPHI_LIB_WIN64`. You can also build the `.dpr` examples
in the Delphi IDE using the search paths above.

Run the media test suite and compile the examples:

```bash
./Tools/validate-media.sh Win64
./Tools/validate-media.sh Win32
./Tools/validate-media.sh fpc
FFMPEG_LIB_DIR=/opt/ffmpeg/lib ./Tools/validate-media.sh fpc-linux
FPC_WIN64=/path/to/fpc.exe ./Tools/validate-media.sh fpc-win64
```

`fpc` keeps the compile-only check. `fpc-linux` and `fpc-win64` also link
and run the tests. Both build the resource test without executing it
because its counters require Delphi Windows. For these runs use a 9.1
build with libx264, libopus, zlib and TLS. For Win64 the script stages the
matching DLLs from `Runtime/Win64` in `Bin/fpc-win64`. Set `FPC_WIN64`
to a WSL path or make `fpc.exe` available on the search path.

Windows Free Pascal applications that use UTF-8 byte strings for arbitrary
Unicode names should configure both text and file system code pages at
startup, as in [the Unicode tests](Tests/MediaTestSupport.pas). The library
leaves the process code pages alone.

The full suite needs Python 3, `flock`, OpenSSL and an FFmpeg CLI with the encoders
used by the [synthetic fixtures](Tests/Fixtures/README.md). Fixture hashes are
pinned to FFmpeg CLI 8.1.3, independently of the 9.1 library runtime under test.
Runs serialize access to shared fixtures. Tests cover timing, ownership, decoding,
encoding, publication, cancellation, HTTP/HTTPS and resource growth; physical
capture tests are opt-in and require selected devices.

For a standalone FPC compilation check without generating fixtures:

```bash
./build-fpc.sh Examples/MediaInfo.dpr --no-link
```

To run programs on Linux, name the folder with FFmpeg's 9.1 libraries when it is not
the system's own:

```bash
FFMPEG_LIB_DIR=/opt/ffmpeg/lib ./build-fpc.sh Examples/MediaInfo.dpr
LD_LIBRARY_PATH=/opt/ffmpeg/lib ./Bin/linux/MediaInfo movie.mp4
```

Free Pascal programs on Linux need `cthreads` as their first unit, because FFmpeg
calls back from its own threads. Subtitle files in code pages other than
Windows-1252 also need `cwstring`.

For a quick source check:

```bash
python3 Tools/test_media_tools.py
./Tools/check-code-style.sh
python3 Tools/check-media-boundary.py Tests/MediaContractCompile.dpr
```

See [migration and ABI validation](MIGRATION-9.1.md) for native header/export
checks and guidance when moving from FFmpeg 9.0.2 or 8.1.

## Repository layout

```text
Headers/     FFmpeg Pascal declarations
Source/      High-level media API and native wrappers
Examples/    Console programs for common workflows
Tests/       Smoke tests, hardware tests and synthetic fixture generators
Tools/       Validation tools and native runtime build scripts
Runtime/     Native library setup instructions
```

Native binaries, generated fixtures, build outputs and local development notes
are excluded from Git.

## License

The wrapper code is licensed under [BSD 2-Clause](LICENSE). Translated headers
retain their original notices. FFmpeg and optional codec libraries have separate
licenses determined by the runtime build; see [third-party notices](THIRD_PARTY_NOTICES.md)
and the [runtime guide](Runtime/README.md).
