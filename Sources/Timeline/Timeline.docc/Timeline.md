# ``Timeline``

Render, measure and master audio from a JSON timeline with AVFoundation.

## Overview

A ``Project`` is ClawdCast's `project.json`: ``Track``s of ``Clip``s on a timeline,
a ``Master`` bus and a ``Policy``. ``MixRenderer`` renders it offline and
deterministically through `AVMutableComposition` and `AVAudioMix`, into any
``AudioSink`` — a file from ``AudioOutput/makeSink(url:sampleRate:channelCount:options:metadata:)``
or memory.

``LoudnessMeter`` measures integrated loudness, loudness range and true peak per
ITU-R BS.1770-4 / EBU R128. ``Mastering`` brings a file to a loudness target with
one gain and a ``TruePeakLimiter``. ``ChapterMarkers`` and ``Subtitles`` export
chapters and SRT/WebVTT from the same project.

The model is not audio-only: ``TrackKind`` and ``ClipKind`` include video, image
and title kinds for the video renderer to come. The audio renderer mixes the
sound of video clips and skips the purely visual ones.

## Topics

### The timeline

- ``Project``
- ``Master``
- ``Track``
- ``TrackKind``
- ``Clip``
- ``ClipKind``
- ``Policy``
- ``Gain``
- ``Metadata``
- ``Chapter``
- ``Alignment``
- ``AlignmentSource``
- ``ElevenLabsSource``

### Rendering

- ``MixRenderer``
- ``MixPlan``
- ``MixReport``
- ``ClipSourceResolver``
- ``FileClipSourceResolver``

### Loudness and mastering

- ``LoudnessMeter``
- ``LoudnessMeasurement``
- ``TruePeakDetector``
- ``TruePeakLimiter``
- ``Mastering``

### Audio and files

- ``AudioChunk``
- ``AudioSink``
- ``MemoryAudioSink``
- ``AudioFileReader``
- ``AudioOutput``
- ``AudioOutputFormat``
- ``AudioOutputOptions``
- ``OutputMetadata``
- ``PCMFileWriter``

### Chapters and subtitles

- ``ChapterMarkers``
- ``ChapterMarker``
- ``Subtitles``
- ``SubtitleCue``

### Errors

- ``TimelineError``
