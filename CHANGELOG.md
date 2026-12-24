# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/).

## [Unreleased]

### Added
- Video render (`VideoRenderer`, `timeline render project.json -o episode.mp4 [--size 1920x1080 --fps 30]`): the speakers of each `speaker_metadata` track with their avatars, name plates and volume bars, plus image, title and video clips, over the mastered mix, as H.264 + AAC in `.mp4`, `.m4v` or `.mov`. Frames are drawn by a custom `AVVideoCompositing` compositor with Core Graphics; the same project gives the same frames.
- Per-track RMS levels recorded while the mix renders (`TrackLevelRecorder`, `TrackLevels`, `MixRenderer.render(plan:to:levels:)`); the volume bars follow them, counted only while one of the speaker's own clips plays.
- Optional project keys for the video: `video` (`width`, `height`, `fps`, `background`) and, on clips, `rect`, `fit`, `color` and `style` (font, size, colour, plate, alignment). `speaker_metadata` clips are speakers: avatar `file`, name in `text`, optional `speaker` to match the audio.
- `Mastering.masterIfAudible`: masters like `master`, but returns `nil` for a silent input instead of failing. `timeline render` uses it, so a silent mix becomes the soundtrack as it is.
- Cancelling the task of a mix or a mastering run stops it before its next block with `CancellationError`; it used to run to its end. The partial output file is removed. The file sinks still replace an existing file as soon as they are created, so it is gone after a cancelled render, too; only one cancelled before that leaves it as it was.
- `AudioSink.cancel()`: called instead of `finish()` when the render is cancelled, so a sink can clean up. It does nothing by default; the file sinks remove their unfinished file.

### Changed
- The `.m4a` writer and the movie writer share the PCM-to-`CMSampleBuffer` code.
- `AudioSink.write` is called on a dispatch queue of the render's own, outside its task, so `try Task.checkCancellation()` in a sink of your own no longer stops a render. The mix and mastering check for the cancellation themselves.
- An `.m4a` sink starts writing with its first audio rather than when it is created, so an output that cannot be written is reported then.

### Fixed
- Renders no longer hang when many run at once (such as `swift test` in parallel). AVFoundation's blocking reads, the sink writes and the `.m4a` writer's waits held threads of Swift's cooperative pool; with one blocked read per core, AVFoundation could not deliver and every render waited forever. The mix, mastering and the video render now do that work, and start and stop their readers and writers, on a dispatch queue of their own.

## [1.0.0] - 2026-12-15

### Added
- `Timeline` library: ClawdCast `project.json` model (read as is) with optional extensions, and a JSON Schema in `Schema/project.schema.json`.
- Offline, deterministic mix renderer on `AVMutableComposition` + `AVAudioMix`: per-track gain, `level_db`, pan, reverb send and offset; clip gain, fades, source in-point and looping; narration kept whole under `whole_speech`.
- EBU R128 / ITU-R BS.1770-4 meter: integrated loudness, loudness range, 4× oversampled true peak, sample peak.
- Two-pass mastering: one gain to a loudness target, then a look-ahead true-peak limiter.
- Output formats: WAV and AIFF (16/24-bit, 32-bit float WAV), Apple Lossless (CAF), FLAC, AAC `.m4a` with chapters, cover and tags.
- `TimelineMP3`: MP3 through LAME, loaded at run time, with an ID3v2.3 tag carrying chapters (`CHAP`/`CTOC`), cover and tags. Presets: store (192 kbps CBR stereo) and web (96 kbps CBR mono).
- Chapter export (Podcasting 2.0 JSON, plain text, FFmetadata) and subtitles (SRT, WebVTT) from clip text and alignment.
- `timeline` CLI: `mix`, `measure`, `master`, `chapters`, `subtitles`.
- Agent skill in `Skills/timeline/SKILL.md`.
- `TimelineElevenLabs` behind the `ElevenLabs` package trait (off by default): `ElevenLabsClipSourceResolver` generates missing ElevenLabs takes with SwiftElevenLabs' `with-timestamps` endpoint and writes the character timing next to each take; `timeline mix --generate` uses it with `ELEVENLABS_API_KEY`. Existing takes are never regenerated.
- Subtitles use a generated take's timing sidecar (`<take file>.alignment.json`, e.g. `host.mp3.alignment.json`) when the clip has no `alignment`.
