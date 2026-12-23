# SwiftTimeline

An AVFoundation timeline renderer and CLI. It mixes, masters and measures audio from a JSON timeline, and writes chapters and subtitles. The timeline format is ClawdCast's `project.json`, read as is.

- **`timeline mix`** renders a project offline to WAV, AIFF, ALAC, FLAC, AAC or MP3. The render is deterministic: the same inputs give byte-identical WAV/AIFF output.
- **`timeline measure`** reports integrated loudness, loudness range, true peak (4× oversampled) and duration, following EBU R128 / ITU-R BS.1770-4.
- **`timeline master`** applies one gain to a loudness target, then a true-peak limiter, in two passes. There is no dynamic normalisation.
- **`timeline chapters`** and **`timeline subtitles`** export chapters (Podcasting 2.0 JSON, text, FFmetadata) and subtitles (SRT, WebVTT) from the same project.

It replaces an ffmpeg-based mastering chain on macOS, and its loudness figures match ffmpeg's `ebur128` filter. The library is a general AV timeline: clips are typed (audio, video, image, title) and times are `CMTime`. Video rendering is planned (see the issues).

## Install

```sh
brew install cocoanetics/tap/timeline
brew install lame    # optional, for MP3 output
```

Or build from source (macOS 13+, Swift 6.2+):

```sh
swift build -c release --product timeline
.build/release/timeline --help
```

## Quick start

```sh
timeline mix project.json -o mix.wav                       # 24-bit PCM, 48 kHz stereo
timeline measure mix.wav                                   # add --json for machines
timeline master mix.wav --lufs -16 --true-peak -1 -o episode.m4a --project project.json
timeline master mix.wav --lufs -16 --true-peak -1 -o store.mp3 --project project.json --mp3 store
timeline master mix.wav --lufs -19 --true-peak -1.5 -o web.mp3 --project project.json --mp3 web
timeline chapters project.json --format json -o chapters.json
timeline subtitles project.json -o episode.srt
```

`master` takes tags, chapters and cover art from `--project` when it writes `.m4a` or `.mp3`. A mono output, such as the `web` MP3 preset, is mastered on the downmix, so the target holds for the file. BS.1770 counts a mono channel once, which is why podcast targets are usually −16 LUFS for stereo and −19 LUFS for mono.

## Output formats

The extension picks the format:

| Extension | Format | Notes |
| --- | --- | --- |
| `.wav` | PCM WAV | 24-bit by default; `--bit-depth 16` (TPDF dither with a fixed seed) or `32` (float) |
| `.aif`, `.aiff` | PCM AIFF | 16 or 24-bit |
| `.caf` | Apple Lossless | Core Audio |
| `.flac` | FLAC | Core Audio's encoder |
| `.m4a` | AAC | Chapters (`tx3g` chapter track), cover and iTunes tags; `--bitrate` in kbps |
| `.mp3` | MP3 (LAME) | CBR; `--mp3 store` (192 kbps stereo) or `--mp3 web` (96 kbps mono); ID3v2.3 with `CHAP`/`CTOC` chapters and cover |

### MP3 and LAME

Apple ships no MP3 encoder. The `TimelineMP3` module loads LAME (`libmp3lame`) with `dlopen` at run time. LAME is not linked, vendored or needed to build. Without it, everything except MP3 output works, and MP3 output fails with an error that says how to install it. Set `TIMELINE_LAME_LIBRARY` to use a specific `libmp3lame.dylib`.

LAME is licensed under the LGPL. SwiftTimeline only calls the copy the user installed and does not distribute it, so the LGPL's terms for dynamic use are met and the user can swap in any other build.

## The timeline format

A project is ClawdCast's `project.json`. The full schema is in [`Schema/project.schema.json`](Schema/project.schema.json). Times are in seconds, and paths are relative to the project file.

```json
{
  "master": { "volume": 1.0 },
  "policy": { "whole_speech": true, "alignment_audio_edits": false, "silence_removal": false, "time_stretch": false },
  "tracks": [
    { "name": "Speakers", "type": "speaker_metadata", "clips": [ { "file": "avatars/host.png", "start": 0, "text": "Host" } ] },
    { "name": "Host", "volume": 1.0, "pan": -0.2, "reverb": 0.0, "offset": 0.5,
      "clips": [ { "file": "audio/host_001.wav", "start": 0.0, "duration": 9.2, "volume": 1.0, "text": "Welcome to the show." } ] },
    { "name": "Music", "type": "music", "level_db": -20,
      "clips": [ { "file": "audio/theme.wav", "start": 0, "duration": 60, "loop": true, "fade_in": 1, "fade_out": 4 } ] }
  ]
}
```

### ClawdCast keys

| Key | Meaning in SwiftTimeline |
| --- | --- |
| `master.volume` | Master gain after summing the tracks (linear factor). |
| `tracks[].name` | Track name; also the speaker name in subtitles. |
| `tracks[].type` | Omitted means audio. `speaker_metadata` is never mixed. |
| `tracks[].volume` | Track gain (linear). |
| `tracks[].pan` | −1 left … 1 right. Balance law: the far side is attenuated and never boosted, so centre is unity. |
| `tracks[].reverb` | Reverb send, 0 … 1, through a deterministic Freeverb. Reverb adds 2 s of tail to the render. |
| `tracks[].offset` | Seconds added to every clip start on the track. |
| `clips[].file` | Media file. Anything AVFoundation reads; the sound of a video file is mixed. |
| `clips[].start` | Timeline position (before the track offset). |
| `clips[].duration` | Length on the timeline; crops the media. Narration under `whole_speech` ignores it. |
| `clips[].volume` | Clip gain (linear; values above 1 are fine). |
| `clips[].text` | Spoken text. It drives subtitles, and a clip with text counts as narration. |
| `policy.whole_speech` | Narration is never cropped, split, faded or stretched: `duration`, `in` and fades are ignored for it, and the renderer reports each case it overrides. |
| `policy.alignment_audio_edits`, `silence_removal`, `time_stretch` | Read and kept. The renderer never removes silence or stretches time. |

Gains are linear factors, as in ClawdCast. As an extension, they can also be written as decibel strings: `"volume": "-6 dB"`.

### Extensions (all optional)

| Key | Meaning |
| --- | --- |
| `tracks[].level_db` | Fixed level in dB on top of `volume`, for example `-20` for a music bed. |
| `tracks[].type` | Also `speech`, `music`, `effects`, and for the coming video render `video`, `image`, `title`. |
| `clips[].type` | `audio` (default), `video` (its sound is mixed), `image`, `title` (visual only). |
| `clips[].in` | Seconds into the source where playback starts. |
| `clips[].fade_in`, `fade_out` | Fades in seconds (`AVAudioMix` volume ramps). |
| `clips[].loop` | Repeat the source to fill `duration`. |
| `clips[].chapter` | A chapter that starts with this clip. |
| `clips[].speaker` | Speaker name for subtitles (default: the track name). |
| `clips[].alignment` | Character timing in ElevenLabs' with-timestamps format, as a file path or inline. Subtitles then follow the words. |
| `clips[].elevenlabs` | `{voice_id, model_id, text, settings}`: the take this clip is generated from. See below. |
| `chapters` | `[{title, start, end?, url?, image?}]`, merged with the clip chapters. |
| `cover` | Cover art (JPEG/PNG) for `.m4a` and `.mp3`. |
| `metadata` | `{title, artist, album, genre, year, comment, language}`. |
| `master.sample_rate`, `master.channels` | Render format (default 48 kHz, stereo). |

### ElevenLabs takes

A clip can carry an `elevenlabs` source. The `Timeline` library does not call ElevenLabs. A `ClipSourceResolver` turns a clip into a file: the default one uses `file` and reports a missing take clearly.

The optional `TimelineElevenLabs` module generates missing takes with [SwiftElevenLabs](https://github.com/Cocoanetics/SwiftElevenLabs). It sits behind the `ElevenLabs` package trait, which is off by default, so neither a default build of this package nor a package that depends on it without the trait fetches or compiles SwiftElevenLabs (it is not pinned in `Package.resolved` for that reason):

```sh
swift build -c release --product timeline --traits ElevenLabs
ELEVENLABS_API_KEY=… timeline mix project.json -o mix.wav --generate
```

- Only takes whose `file` is missing are generated; an existing take is never touched, so later renders make no requests and stay byte-identical.
- The take is spoken through the `with-timestamps` endpoint: `.mp3` files as `mp3_44100_128`, `.wav` files as 24 kHz PCM (`pcm_24000`, available on every subscription tier). The text is `elevenlabs.text`, else the clip's `text`; `settings` are ElevenLabs voice settings (`stability`, `similarity_boost`, `style`, `use_speaker_boost`, `speed`).
- The character timing is written as `{"alignment": …}` to the clip's `alignment` file if it names one, else next to the take (`audio/host_003.mp3` → `audio/host_003.mp3.alignment.json`). Subtitles use that file for ElevenLabs clips without an `alignment`.

In code, pass the resolver to the renderer (with `traits: ["ElevenLabs"]` on the package dependency):

```swift
import ElevenLabs
import TimelineElevenLabs

let resolver = ElevenLabsClipSourceResolver(client: ElevenLabsClient(apiKey: key))
let renderer = MixRenderer(project: project, resolver: resolver)
```

## Library

```swift
import Timeline

let project = try Project.load(contentsOf: URL(fileURLWithPath: "project.json"))
let renderer = MixRenderer(project: project)
let plan = try await renderer.plan()             // placements, duration, warnings
let report = try await renderer.render(plan: plan) { rate, channels in
	try AudioOutput.makeSink(url: URL(fileURLWithPath: "mix.wav"), sampleRate: rate, channelCount: channels)
}

let loudness = try LoudnessMeter.measure(url: URL(fileURLWithPath: "mix.wav"))
print(loudness.integratedLoudness, loudness.truePeak)

let mastering = try await Mastering.master(
	input: URL(fileURLWithPath: "mix.wav"),
	settings: .init(targetLoudness: -16, truePeakCeiling: -1)
) { rate, channels in
	try AudioOutput.makeSink(url: URL(fileURLWithPath: "master.wav"), sampleRate: rate, channelCount: channels)
}
```

### How the mix is rendered

Each timeline track becomes one or more `AVMutableCompositionTrack` lanes; overlapping clips go to separate lanes. Clip gains and fades are `AVAudioMix` volume ramps. One `AVAssetReaderAudioMixOutput` per track decodes, resamples and sums its lanes to 32-bit float at the render rate. Track gain, pan and reverb are applied to that output, the tracks are summed, master gain is applied, and the result streams into the output file. A one-hour episode does not need to fit in memory.

### How loudness is measured

- **K-weighting:** the BS.1770 shelf and RLB high-pass, with coefficients computed for the file's sample rate.
- **Integrated loudness:** 400 ms blocks every 100 ms, an absolute gate at −70 LUFS and a relative gate at −10 LU.
- **Loudness range:** 3 s blocks every 100 ms, gated at −70 LUFS and −20 LU, then the 95th minus the 10th percentile (EBU Tech 3342).
- **True peak:** 4× oversampling with the 48-tap interpolator from BS.1770-4 Annex 2.

The tests check the EBU Tech 3341/3342 reference cases on generated signals. For example, a 1 kHz sine at −23 dBFS must read −23.0 LUFS ± 0.1.

### How mastering works

Pass one measures the input. Pass two applies `target − measured` as a single gain, then runs a look-ahead limiter that keeps the 4× oversampled peak under the ceiling (5 ms look-ahead, 100 ms release). If the output still overshoots, pass two runs again with a lower ceiling. Lossy encoders can add a little true peak of their own, so measure the encoded file (`timeline measure`) and leave a margin, such as −1.5 dBTP for MP3.

## Agent skill

[`Skills/timeline/SKILL.md`](Skills/timeline/SKILL.md) teaches coding agents to use the CLI.

## License

MIT; see [LICENSE](LICENSE). LAME, used for MP3 when installed, is LGPL and is not part of this package.
