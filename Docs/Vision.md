# Vision

SwiftTimeline renders media from a plain JSON timeline with AVFoundation: a dependency-free, deterministic replacement for ffmpeg in production pipelines on Apple platforms. It starts with audio and grows into video.

## What it is for

- **Assembling:** tracks of clips (speech, music, sound effects, later video, images and titles) placed in time, as in ClawdCast's `project.json`.
- **Mastering to broadcast and store specifications:** integrated loudness and true peak to EBU R128 / ITU-R BS.1770, one-gain normalisation plus a true-peak limiter, verified numbers in every report.
- **Delivering:** lossless masters, AAC and (optionally) MP3 with chapters and cover art, SRT subtitles, and later MP4 video.
- **Serving agents:** a `timeline` CLI with `--json`, a documented schema and a SKILL.md.

## Principles

- The timeline is the source of truth; renders are reproducible byte for byte.
- Speech is sacred: with `whole_speech` a voice clip is never cut, faded or stretched.
- Measurements match the standards and are tested against reference signals.
- No required third-party dependencies; LAME for MP3 is optional and dynamically linked.
- One general AV model: nothing in the API assumes audio only.

## Out of scope

Interactive editing UI, real-time playback engines, effects beyond what production pipelines need (no plug-in hosting).

## Users

bookforge (audiobook masters and web episodes), ClawdCast (podcasts and videos), and anyone replacing ffmpeg scripts with Swift.
