# Contributing to SwiftTimeline

Thanks for helping. Issues and pull requests are welcome.

## Building and testing

SwiftTimeline is a pure SwiftPM package for Apple platforms (it renders with AVFoundation).

```sh
swift build
swift test --no-parallel
swift run timeline --help
```

The tests make their own signals, so they need no fixtures from outside the repository. The MP3 encode test runs only when LAME is installed (`brew install lame`); everything else runs without it.

## House rules

- **Format compatibility.** `project.json` is ClawdCast's format. ClawdCast keys keep their meaning. Anything new is an optional key, documented in `Schema/project.schema.json` and in the README.
- **Narration is sacred.** With `policy.whole_speech`, clips that carry `text` are never cropped, split, faded or stretched. Don't add a code path that changes that.
- **Deterministic output.** The same project and media must produce the same samples, and the same bytes for WAV/AIFF. No timestamps, random seeds or encoder strings in the PCM writers.
- **Not audio-only.** The model has visual track and clip kinds for the coming video render. Don't add API that assumes every clip is audio.
- **No hard dependencies.** LAME is loaded at run time; SwiftElevenLabs will sit behind its own target. The default build has no non-Apple dependencies apart from swift-argument-parser for the CLI.
- **Style.** Tabs (see `.editorconfig`), `swiftlint lint --strict` clean, Swift Testing only (no XCTest).

## Loudness changes

If you touch the meter, the limiter or the mixer, compare against ffmpeg on a real file and put the numbers in the pull request:

```sh
timeline measure --json file.wav
ffmpeg -i file.wav -af ebur128=peak=true -f null -
ffmpeg -i file.wav -af loudnorm=print_format=json -f null -
```

Integrated loudness and true peak should agree within ±0.2 LU / ±0.2 dB.

## Releasing

Releases are tagged `x.y.z` (no `v`). The CLI reads its version from the tag. `Scripts/release-homebrew.sh` then points the `cocoanetics/tap/timeline` formula at the tag's tarball.
