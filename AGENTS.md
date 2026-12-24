# Agent Guidelines

- **Platform Target**: macOS 13 / iOS 16, declared package-wide in `Package.swift`. Everything renders through AVFoundation, so there are no Linux/Windows targets. The `timeline` CLI is macOS-only in practice; the `Timeline` and `TimelineMP3` libraries also build for iOS (CI checks it).
- **Format compatibility**: `project.json` is ClawdCast's format. ClawdCast keys (`master.volume`; `tracks[]` `name`/`type`/`volume`/`pan`/`reverb`/`offset`; `clips[]` `file`/`start`/`duration`/`volume`/`text`; `policy`) keep their meaning. New keys are optional extensions, documented in `Schema/project.schema.json` and the README table. Never make an existing ClawdCast project fail to decode.
- **whole_speech**: narration (clips with `text`, or an ElevenLabs take) is never cropped, split, faded or stretched when `policy.whole_speech` is on. `MixPlan.make` enforces this and records a warning for each override.
- **Determinism**: the mix and the PCM writers must give byte-identical output for the same inputs. No timestamps, unseeded randomness or encoder strings in WAV/AIFF.
- **General AV model**: track and clip kinds include `video`, `image` and `title`, drawn by the video render (`VideoRenderer`). Don't add API that assumes every clip is audio.
- **Dependencies**: no hard non-Apple dependencies apart from swift-argument-parser (CLI only). LAME is `dlopen`ed by `TimelineMP3`. SwiftElevenLabs integration goes in its own optional target.
- **Concurrency**: prefer `async`/`await`. AVFoundation objects stay inside one task; don't send them across isolation boundaries. Calls that block their thread (`copyNextSampleBuffer()`, waits for `isReadyForMoreMediaData`, starting and cancelling readers and writers, `AudioSink.write`) run through `BlockingWork`, never on a thread of Swift's cooperative pool: with one blocked per core, AVFoundation cannot deliver and every render hangs. There is no task on that queue, so `Task.checkCancellation()` never throws there: loops call `check()` on the `Cancellation` they are given, once per block or frame. A wait inside a sink, which isn't given one, calls `BlockingWork.current?.check()`.
- **Output files**: a file at the destination is always a complete one. Whatever writes audio or video does so through `PendingFile`: it writes to the pending `url`, calls `commit()` as the last step of finishing, and `discard()` when the render is cancelled or fails.
- **Unit Testing**: use Swift Testing only. Tests generate their own signals; don't commit binary audio fixtures.

## Testing

- Pure SwiftPM package: `swift build`, `swift test --no-parallel`. Use `swift test --filter LoudnessTests` (or any suite name) to iterate.
- The MP3 encode test runs only when LAME is installed (`brew install lame`, or `TIMELINE_LAME_LIBRARY=/path/libmp3lame.dylib`).
- After touching the meter, limiter or mixer, compare `timeline measure --json` with `ffmpeg -af ebur128=peak=true` on a real file. Integrated loudness and true peak must agree within ±0.2 LU / ±0.2 dB.
- Lint: `swiftlint lint --strict` (CI runs SwiftLint 0.65.1).
