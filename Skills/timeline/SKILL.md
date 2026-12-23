---
name: timeline
description: >
  Mix, master and measure podcast or narration audio with the `timeline` CLI
  (SwiftTimeline). Use when you need to render a ClawdCast project.json (tracks
  of clips) into one audio file; bring audio to a loudness target such as
  -16 LUFS with a true-peak ceiling; measure integrated loudness, loudness range
  or true peak (EBU R128); export AAC .m4a or MP3 with chapters and cover art;
  or write chapters or SRT subtitles from a project. Use it instead of ffmpeg's
  loudnorm/ebur128 or amix on macOS.
homepage: https://github.com/Cocoanetics/SwiftTimeline
metadata:
  openclaw:
    emoji: "🎚️"
    os: ["darwin"]
    requires:
      bins: ["timeline"]
    install:
      - id: brew
        kind: brew
        formula: cocoanetics/tap/timeline
        bins: ["timeline"]
        label: "Install timeline via Homebrew"
---

# timeline

One CLI, `timeline`, that turns a JSON timeline into finished audio. It renders
offline with AVFoundation, so it needs no ffmpeg and gives identical output for
identical input.

## Commands

| You want | Command |
| --- | --- |
| Render a project to one file | `timeline mix project.json -o mix.wav` |
| Loudness, LRA, true peak, duration | `timeline measure file.wav [--json]` |
| Master to a target | `timeline master mix.wav --lufs -16 --true-peak -1 -o out.wav` |
| Podcast AAC with chapters + cover | `timeline master mix.wav --lufs -16 --true-peak -1 -o episode.m4a --project project.json` |
| MP3 for stores (192k stereo) | `timeline master mix.wav --lufs -16 --true-peak -1.5 -o store.mp3 --project project.json --mp3 store` |
| MP3 for the web (96k mono) | `timeline master mix.wav --lufs -19 --true-peak -1.5 -o web.mp3 --project project.json --mp3 web` |
| Chapters | `timeline chapters project.json --format json\|txt\|ffmetadata [-o file]` |
| Subtitles | `timeline subtitles project.json -o episode.srt [--speakers]` |

The output extension picks the format: `.wav`, `.aiff`, `.caf` (Apple Lossless),
`.flac`, `.m4a` (AAC) or `.mp3`. MP3 needs LAME: `brew install lame`.

## Core rules

- Mix first, then master the mix. `mix` keeps the project's own levels; `master`
  applies one gain to the target and a true-peak limiter. It does not compress
  or normalise dynamically.
- Targets: −16 LUFS / −1 dBTP for stereo podcasts, −19 LUFS for mono. A mono
  output (the `web` MP3 preset) is mastered on the downmix, so the target holds.
- For lossy outputs (`.m4a`, `.mp3`) leave true-peak headroom (−1.5 dBTP) and
  check the encoded file with `timeline measure`. The `master` report shows
  the signal before encoding.
- Pass negative values directly: `--lufs -20 --true-peak -3`.
- Never edit narration timing to "fit". With `"policy": {"whole_speech": true}`,
  clips with `text` always play whole. `mix` prints a warning for each
  `duration`, `in` or fade it ignores; fix the timeline (move the next clip)
  instead.
- Use `--json` on `measure`, `mix` and `master` whenever you process the result.

## project.json in brief

```json
{
  "master": { "volume": 1.0 },
  "policy": { "whole_speech": true },
  "metadata": { "title": "Episode 12", "artist": "Show", "language": "en" },
  "cover": "cover.jpg",
  "tracks": [
    { "name": "Host", "volume": 1.0, "pan": -0.2, "reverb": 0.0, "offset": 0.5,
      "clips": [ { "file": "audio/host_001.wav", "start": 0, "text": "Welcome…", "chapter": "Intro" } ] },
    { "name": "Music", "type": "music", "level_db": -20,
      "clips": [ { "file": "audio/bed.wav", "start": 0, "duration": 60, "loop": true, "fade_out": 4 } ] }
  ]
}
```

- Times are seconds; paths are relative to the project file.
- `volume` is a linear factor (or `"-6 dB"`); `pan` is −1…1; `reverb` is a 0…1 send.
- `type: "speaker_metadata"` tracks are not mixed.
- The full schema is `Schema/project.schema.json` in the repository.

## Troubleshooting

- "MP3 needs LAME": run `brew install lame`, or set `TIMELINE_LAME_LIBRARY`.
- "media file not found": paths resolve against the project file's folder.
- "the ElevenLabs take has not been generated yet": the clip has an
  `elevenlabs` source but no `file` on disk. Generate it with
  `ELEVENLABS_API_KEY=… timeline mix project.json -o mix.wav --generate`
  (needs a `timeline` built with `--traits ElevenLabs`). Existing takes are
  kept; only missing ones are generated, with their timing next to them.
- Mix peaks above 0 dBFS: lower `master.volume`, or write `.wav` with
  `--bit-depth 32` and master it.
