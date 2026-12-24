import AVFoundation
import CoreMedia
import Foundation

/// Renders a project's picture over a soundtrack into an MPEG-4 movie (H.264 and AAC).
///
/// The picture is a podcast video as ClawdCast's `render.py` draws it: the
/// speakers of each `speaker_metadata` track with their avatars, name plates and
/// volume bars, plus the project's image, title and video clips, layered in track
/// order. The bars follow the ``TrackLevels`` recorded while the mix rendered,
/// counted only while one of the speaker's own clips plays.
///
/// Video clips go into an `AVMutableComposition`. An `AVVideoComposition` with a
/// custom compositor draws every frame with Core Graphics;
/// `AVAssetReaderVideoCompositionOutput` pulls the frames and `AVAssetWriter`
/// encodes them together with the soundtrack. Pulling a frame blocks its thread,
/// so that loop runs on a dispatch queue of the render's own, never on a thread
/// of Swift's cooperative pool.
public final class VideoRenderer {
	public let project: Project
	/// The mix plan: where every clip's sound plays.
	public let plan: MixPlan
	/// The tracks' levels, recorded while the mix rendered (``TrackLevelRecorder``).
	public let levels: TrackLevels
	public let resolver: any ClipSourceResolver

	public init(project: Project, plan: MixPlan, levels: TrackLevels, resolver: any ClipSourceResolver = FileClipSourceResolver()) {
		self.project = project
		self.plan = plan
		self.levels = levels
		self.resolver = resolver
	}

	/// The container for a movie file's extension.
	public static func fileType(for url: URL) throws -> AVFileType {
		switch url.pathExtension.lowercased() {
		case "mp4": return .mp4
		case "m4v": return .m4v
		case "mov": return .mov
		default:
			throw TimelineError.unsupportedOutput("Unknown video type \".\(url.pathExtension)\" (mp4, m4v, mov)")
		}
	}

	/// Renders the movie.
	///
	/// The movie is written to a temporary file and replaces `url` only once it is
	/// complete: a render that fails or is cancelled leaves an existing file as it
	/// was, and no partial movie behind. `url` must not be one of the render's
	/// inputs (the soundtrack, a clip's media, an avatar), not even through a link.
	///
	/// - Parameters:
	///   - url: The movie to write (`.mp4`, `.m4v` or `.mov`); an existing file is replaced.
	///   - soundtrack: The audio, typically the mastered mix, encoded as AAC. Without one the movie is silent.
	///     The picture runs at least as long as the soundtrack.
	///   - format: Frame size, rate and background.
	///   - audioBitrate: AAC bitrate in bits per second (default 160 kbps stereo, 96 kbps mono).
	///   - metadata: Tags and cover art for `.mp4` and `.m4v`.
	public func render(
		to url: URL,
		soundtrack: URL?,
		format: VideoFormat,
		audioBitrate: Int? = nil,
		metadata: OutputMetadata = OutputMetadata()
	) async throws -> VideoReport {
		try format.validate()
		let fileType = try Self.fileType(for: url)
		let audio = try soundtrack.map { try AudioFileReader(url: $0, chunkFrames: 4096) }

		let composition = AVMutableComposition()
		let (pictures, assets, placementWarnings) = try await placePictures(in: composition)
		defer { withExtendedLifetime(assets) {} }
		var warnings = placementWarnings
		let pictureTrackIDs = Array(Set(pictures.values.map(\.trackID))).sorted()
		// The reader needs a video track to drive the compositor; without video
		// clips an empty one does, as its range is set below.
		if pictureTrackIDs.isEmpty, composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) == nil {
			throw TimelineError.readFailed(underlying: "cannot add a composition track")
		}
		let scene = try await VideoScene.make(
			project: project,
			plan: plan,
			levels: levels,
			format: format,
			pictures: pictures,
			minimumDuration: audio?.duration ?? 0,
			resolver: resolver
		)
		warnings += scene.warnings
		try AudioOutput.checkNotOverwriting(
			url,
			inputs: [soundtrack].compactMap { $0 } + plan.placements.map(\.url) + assets.map(\.url) + scene.inputs
		)
		try Task.checkCancellation()

		let fps = CMTimeScale(format.fps)
		let videoDuration = CMTime(value: Int64(scene.frameCount), timescale: fps)
		let videoComposition = AVMutableVideoComposition()
		videoComposition.customVideoCompositorClass = SceneCompositor.self
		videoComposition.renderSize = CGSize(width: format.width, height: format.height)
		videoComposition.frameDuration = CMTime(value: 1, timescale: fps)
		videoComposition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
		videoComposition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
		videoComposition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
		videoComposition.instructions = [SceneInstruction(
			timeRange: CMTimeRange(start: .zero, duration: CMTimeMaximum(videoDuration, composition.duration)),
			scene: scene,
			pictureTrackIDs: pictureTrackIDs
		)]

		let reader: AVAssetReader
		do {
			reader = try AVAssetReader(asset: composition)
		} catch {
			throw TimelineError.readFailed(underlying: error.localizedDescription)
		}
		let videoOutput = AVAssetReaderVideoCompositionOutput(
			videoTracks: composition.tracks.filter { $0.mediaType == .video },
			videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
		)
		videoOutput.videoComposition = videoComposition
		videoOutput.alwaysCopiesSampleData = false
		guard reader.canAdd(videoOutput) else {
			throw TimelineError.readFailed(underlying: "cannot read the video composition")
		}
		reader.add(videoOutput)
		// The composition may be empty or shorter than the programme; the reader's
		// range sets how many frames the compositor draws.
		reader.timeRange = CMTimeRange(start: .zero, duration: videoDuration)

		let partial = Self.temporaryLocation(for: url)
		defer {
			try? FileManager.default.removeItem(at: partial.file)
			if let directory = partial.directory {
				try? FileManager.default.removeItem(at: directory)
			}
		}
		let writer: AVAssetWriter
		do {
			writer = try AVAssetWriter(outputURL: partial.file, fileType: fileType)
		} catch {
			throw TimelineError.writeFailed(url, underlying: error.localizedDescription)
		}
		writer.shouldOptimizeForNetworkUse = true
		let videoSettings: [String: Any] = [
			AVVideoCodecKey: AVVideoCodecType.h264,
			AVVideoWidthKey: format.width,
			AVVideoHeightKey: format.height,
			AVVideoColorPropertiesKey: [
				AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
				AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
				AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
			],
			AVVideoCompressionPropertiesKey: [
				AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
				AVVideoExpectedSourceFrameRateKey: format.fps,
				AVVideoMaxKeyFrameIntervalKey: format.fps * 2
			]
		]
		guard writer.canApply(outputSettings: videoSettings, forMediaType: .video) else {
			throw TimelineError.encoderUnavailable("H.264 cannot encode \(format.width)×\(format.height) at \(format.fps) fps")
		}
		let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
		videoInput.expectsMediaDataInRealTime = false
		writer.add(videoInput)

		var soundtrackInput: (input: AVAssetWriterInput, format: CMAudioFormatDescription, reader: AudioFileReader)?
		if let audio {
			let settings: [String: Any] = [
				AVFormatIDKey: kAudioFormatMPEG4AAC,
				AVSampleRateKey: audio.sampleRate,
				AVNumberOfChannelsKey: audio.channelCount,
				AVEncoderBitRateKey: audioBitrate ?? (audio.channelCount == 1 ? 96000 : 160_000)
			]
			guard writer.canApply(outputSettings: settings, forMediaType: .audio) else {
				throw TimelineError.encoderUnavailable("AAC cannot encode \(audio.channelCount) channel(s) at \(Int(audio.sampleRate)) Hz and this bitrate")
			}
			let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
			input.expectsMediaDataInRealTime = false
			MPEG4AudioSink.tagLanguage(input, metadata.metadata?.language)
			writer.add(input)
			let description = try PCMSampleBuffer.formatDescription(sampleRate: audio.sampleRate, channelCount: audio.channelCount, url: url)
			soundtrackInput = (input, description, audio)
		}
		if fileType != .mov {
			writer.metadata = MPEG4AudioSink.metadataItems(metadata)
		}

		// Starting the reader and writer may block, reading a frame blocks until the
		// compositor has drawn it, and cancelling until both have stopped: on a queue
		// of the render's own (``BlockingWork``).
		let written = try await BlockingWork.run("video") { [soundtrackInput] cancellation in
			do {
				guard reader.startReading() else {
					throw TimelineError.readFailed(underlying: reader.error.map { TimelineError.describe($0) } ?? "cannot start the video composition")
				}
				guard writer.startWriting() else {
					throw TimelineError.writeFailed(url, underlying: writer.error.map { TimelineError.describe($0) } ?? "cannot start writing")
				}
				writer.startSession(atSourceTime: .zero)
				return try Self.interleave(reader: reader, video: videoOutput, videoInput: videoInput, soundtrack: soundtrackInput, writer: writer, url: url, cancellation: cancellation)
			} catch {
				reader.cancelReading()
				writer.cancelWriting()
				throw error
			}
		}
		writer.endSession(atSourceTime: CMTimeMaximum(videoDuration, written.audioEnd))
		await writer.finishWriting()
		guard writer.status == .completed else {
			throw TimelineError.writeFailed(url, underlying: writer.error.map { TimelineError.describe($0) } ?? "the writer did not complete")
		}
		// The finished movie replaces the destination in one step.
		guard rename(partial.file.path, url.path) == 0 else {
			throw TimelineError.writeFailed(url, underlying: String(cString: strerror(errno)))
		}
		return VideoReport(
			duration: max(videoDuration.seconds, written.audioEnd.seconds),
			width: format.width,
			height: format.height,
			fps: format.fps,
			frames: written.frames,
			speakers: scene.speakerCount,
			warnings: warnings
		)
	}

	/// Where a video clip's picture plays: from timeline `start`, showing the file
	/// from `source` (seconds in the file's own time) for `length` seconds.
	struct PictureSpan: Equatable {
		var start: Double
		var source: Double
		var length: Double
	}

	/// The picture of a clip that plays from timeline `start` for `length` seconds
	/// and shows the file from `fileStart` on: for a clip with sound, the file time
	/// the mix plays its sound from, so picture and sound show the same moment.
	///
	/// The picture is limited to the part of the file its video track covers
	/// (`videoStart`…`videoEnd`, file time). Where the video starts later than the
	/// sound, the picture starts later on the timeline too, rather than early.
	static func pictureSpan(start: Double, length: Double, fileStart: Double, videoStart: Double, videoEnd: Double) -> PictureSpan? {
		var span = PictureSpan(start: start, source: fileStart, length: length)
		if span.source < videoStart {
			let gap = videoStart - span.source
			span.start += gap
			span.length -= gap
			span.source = videoStart
		}
		span.length = min(span.length, videoEnd - span.source)
		return span.length > 0 ? span : nil
	}

	/// A file to write the movie to before it replaces `url`: in a temporary
	/// directory on the same volume (so the final rename is atomic), or hidden next
	/// to `url` where the volume has none.
	private static func temporaryLocation(for url: URL) -> (file: URL, directory: URL?) {
		let name = "\(url.deletingPathExtension().lastPathComponent)-\(UUID().uuidString).\(url.pathExtension)"
		if let directory = try? FileManager.default.url(
			for: .itemReplacementDirectory,
			in: .userDomainMask,
			appropriateFor: url.deletingLastPathComponent(),
			create: true
		) {
			return (directory.appendingPathComponent(name), directory)
		}
		return (url.deletingLastPathComponent().appendingPathComponent("." + name), nil)
	}

	/// Puts every video clip's picture on a composition track (overlapping clips on
	/// separate tracks). A clip with sound plays its picture where and as long as
	/// the mix plays its sound, from the same moment of the file, so `whole_speech`
	/// keeps both whole and in step; a silent one follows its own keys.
	private func placePictures(in composition: AVMutableComposition) async throws -> ([ClipIndex: PictureSource], [AVURLAsset], [String]) {
		var pictures: [ClipIndex: PictureSource] = [:]
		var assets: [AVURLAsset] = []
		var warnings: [String] = []
		var lanes: [(track: AVMutableCompositionTrack, end: Double)] = []
		let rate = plan.sampleRate
		let timescale = CMTimeScale(rate.rounded())
		func time(_ seconds: Double) -> CMTime {
			CMTime(value: Int64((seconds * rate).rounded()), timescale: timescale)
		}
		for (trackIndex, track) in project.tracks.enumerated() where track.kind != .speakerMetadata {
			for (clipIndex, clip) in track.clips.enumerated() where clip.kind == .video {
				let label = "track \"\(track.name)\" clip \(clipIndex)"
				let url = try await resolver.resolve(clip: clip, clipIndex: clipIndex, track: track, project: project)
				let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
				guard let source = try await asset.loadTracks(withMediaType: .video).first else {
					warnings.append("\(label): \(url.lastPathComponent) has no picture; only its sound is used")
					continue
				}
				assets.append(asset)
				let (range, transform) = try await source.load(.timeRange, .preferredTransform)
				let videoStart = range.start.isNumeric ? range.start.seconds : 0
				let videoEnd = videoStart + range.duration.seconds
				let start: Double
				let length: Double
				let fileStart: Double
				let fadeIn: Double
				let fadeOut: Double
				if let placement = plan.placement(track: trackIndex, clip: clipIndex) {
					start = Double(placement.timelineStart) / rate
					length = Double(placement.length) / rate
					// The mix's in-point counts from the file's audio track, which may
					// start before or after its video: show the moment the sound plays.
					fileStart = placement.mediaStart + placement.sourceStart
					fadeIn = placement.fadeIn
					fadeOut = placement.fadeOut
					if placement.loops {
						warnings.append("\(label): `loop` repeats the sound only; the picture plays once")
					}
				} else {
					let clipStart = track.offset + clip.start
					// A picture cut before zero enters later into the file.
					let inPoint = max(0, clip.sourceStart ?? 0) + max(0, -clipStart)
					start = max(0, clipStart)
					length = (clip.duration ?? (videoEnd - videoStart)) - max(0, -clipStart)
					fileStart = videoStart + inPoint
					fadeIn = clip.fadeIn ?? 0
					fadeOut = clip.fadeOut ?? 0
				}
				guard let span = Self.pictureSpan(start: start, length: length, fileStart: fileStart, videoStart: videoStart, videoEnd: videoEnd) else {
					warnings.append("\(label): the picture has nothing to show from \(String(format: "%.3f", fileStart)) s into \(url.lastPathComponent); skipped")
					continue
				}
				let lane: AVMutableCompositionTrack
				if let free = lanes.firstIndex(where: { $0.end <= span.start }) {
					lane = lanes[free].track
					lanes[free].end = span.start + span.length
				} else {
					guard let added = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
						throw TimelineError.readFailed(underlying: "cannot add a composition track")
					}
					lane = added
					lanes.append((added, span.start + span.length))
				}
				let duration = time(span.length)
				do {
					try lane.insertTimeRange(CMTimeRange(start: time(span.source), duration: duration), of: source, at: time(span.start))
				} catch {
					throw TimelineError.readFailed(underlying: "cannot place \(url.lastPathComponent): \(TimelineError.describe(error))")
				}
				pictures[ClipIndex(track: trackIndex, clip: clipIndex)] = PictureSource(
					trackID: lane.trackID,
					time: ScreenTime(start: span.start, end: span.start + duration.seconds, fadeIn: fadeIn, fadeOut: fadeOut),
					transform: transform
				)
			}
		}
		return (pictures, assets, warnings)
	}

	/// Feeds the writer frames and soundtrack in time order, whichever input is
	/// ready (the writer interleaves the tracks and holds back one that runs ahead).
	///
	/// It blocks its thread: reading a frame waits for the compositor, and while
	/// the writer is busy it sleeps. ``render(to:soundtrack:format:audioBitrate:metadata:)``
	/// runs it off the cooperative pool. Stops with `CancellationError` once the
	/// task is cancelled.
	private static func interleave(
		reader: AVAssetReader,
		video: AVAssetReaderVideoCompositionOutput,
		videoInput: AVAssetWriterInput,
		soundtrack: (input: AVAssetWriterInput, format: CMAudioFormatDescription, reader: AudioFileReader)?,
		writer: AVAssetWriter,
		url: URL,
		cancellation: BlockingWork.Cancellation
	) throws -> (frames: Int, audioEnd: CMTime) {
		func nextFrame() throws -> CMSampleBuffer? {
			if let frame = video.copyNextSampleBuffer() {
				return frame
			}
			if reader.status == .failed {
				throw TimelineError.readFailed(underlying: reader.error.map { TimelineError.describe($0) } ?? "drawing a frame failed")
			}
			videoInput.markAsFinished()
			return nil
		}
		func nextChunk() throws -> AudioChunk? {
			guard let soundtrack else { return nil }
			if let chunk = try soundtrack.reader.read(), chunk.frameCount > 0 {
				return chunk
			}
			soundtrack.input.markAsFinished()
			return nil
		}
		var frame = try nextFrame()
		var chunk = try nextChunk()
		var frames = 0
		var audioFrames: Int64 = 0
		let sampleRate = soundtrack?.reader.sampleRate ?? 48000
		var lastProgress = Date()
		while frame != nil || chunk != nil {
			try cancellation.check()
			let frameTime = frame.map { CMSampleBufferGetPresentationTimeStamp($0).seconds } ?? .infinity
			let audioTime = chunk == nil ? .infinity : Double(audioFrames) / sampleRate
			var appended = false
			for takeVideo in frameTime <= audioTime ? [true, false] : [false, true] where !appended {
				if takeVideo, let current = frame, videoInput.isReadyForMoreMediaData {
					guard videoInput.append(current) else {
						throw TimelineError.writeFailed(url, underlying: writer.error.map { TimelineError.describe($0) } ?? "the H.264 encoder rejected a frame")
					}
					frames += 1
					frame = try nextFrame()
					appended = true
				} else if !takeVideo, let current = chunk, let soundtrack, soundtrack.input.isReadyForMoreMediaData {
					let sample = try PCMSampleBuffer.make(current, format: soundtrack.format, at: audioFrames, sampleRate: sampleRate, url: url)
					guard soundtrack.input.append(sample) else {
						throw TimelineError.writeFailed(url, underlying: writer.error.map { TimelineError.describe($0) } ?? "the AAC encoder rejected audio")
					}
					audioFrames += Int64(current.frameCount)
					chunk = try nextChunk()
					appended = true
				}
			}
			if appended {
				lastProgress = Date()
				continue
			}
			if writer.status == .failed || writer.status == .cancelled {
				throw TimelineError.writeFailed(url, underlying: writer.error.map { TimelineError.describe($0) } ?? "the writer stopped")
			}
			if Date().timeIntervalSince(lastProgress) > 60 {
				throw TimelineError.writeFailed(url, underlying: "the writer stopped accepting data")
			}
			Thread.sleep(forTimeInterval: 0.001)
		}
		return (frames, CMTime(value: audioFrames, timescale: CMTimeScale(sampleRate.rounded())))
	}
}
