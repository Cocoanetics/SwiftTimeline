# ``Timeline``

Render, measure and master audio, and render video, from a JSON timeline with AVFoundation.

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
and title kinds. The audio renderer mixes the sound of video clips and skips the
purely visual ones. ``VideoRenderer`` draws the picture — each speaker of a
`speaker_metadata` track with avatar, name plate and volume bar, plus image,
title and video clips — over a soundtrack into an MP4, through an
`AVVideoComposition` with a custom compositor. The bars follow the
``TrackLevels`` that a ``TrackLevelRecorder`` records while the mix renders.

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
- ``TrackLevelRecorder``
- ``TrackLevels``
- ``ClipSourceResolver``
- ``FileClipSourceResolver``

### Video

- ``VideoRenderer``
- ``VideoFormat``
- ``VideoReport``
- ``VideoSettings``
- ``FrameRect``
- ``ContentFit``
- ``TextStyle``
- ``RGBAColor``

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
