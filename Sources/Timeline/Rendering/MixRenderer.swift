import AVFoundation
import CoreMedia
import Foundation

/// What a mix render produced.
public struct MixReport: Codable, Sendable, Equatable {
	/// Duration in seconds.
	public var duration: Double
	public var sampleRate: Double
	public var channels: Int
	/// Clips rendered.
	public var clips: Int
	/// Sample peak of the mix in dBFS (above 0 means the fixed-point output clipped).
	public var samplePeak: Double
	/// Adjustments the planner made (narration kept whole, shortened clips …).
	public var warnings: [String]

	enum CodingKeys: String, CodingKey {
		case duration = "duration_s"
		case sampleRate = "sample_rate"
		case channels
		case clips
		case samplePeak = "sample_peak_dbfs"
		case warnings
	}

	public init(duration: Double, sampleRate: Double, channels: Int, clips: Int, samplePeak: Double, warnings: [String]) {
		self.duration = duration
		self.sampleRate = sampleRate
		self.channels = channels
		self.clips = clips
		self.samplePeak = samplePeak
		self.warnings = warnings
	}

	public init(from decoder: any Decoder) throws {
		let container = try decoder.container(keyedBy: CodingKeys.self)
		duration = try container.decode(Double.self, forKey: .duration)
		sampleRate = try container.decode(Double.self, forKey: .sampleRate)
		channels = try container.decode(Int.self, forKey: .channels)
		clips = try container.decode(Int.self, forKey: .clips)
		samplePeak = try container.decodeIfPresent(Double.self, forKey: .samplePeak) ?? -.infinity
		warnings = try container.decode([String].self, forKey: .warnings)
	}

	public func encode(to encoder: any Encoder) throws {
		// JSON has no -inf: a silent mix's peak is written as null.
		var container = encoder.container(keyedBy: CodingKeys.self)
		try container.encode(duration, forKey: .duration)
		try container.encode(sampleRate, forKey: .sampleRate)
		try container.encode(channels, forKey: .channels)
		try container.encode(clips, forKey: .clips)
		if samplePeak.isFinite {
			try container.encode((samplePeak * 100).rounded() / 100, forKey: .samplePeak)
		} else {
			try container.encodeNil(forKey: .samplePeak)
		}
		try container.encode(warnings, forKey: .warnings)
	}
}

/// Renders a project's audio offline.
///
/// Each timeline track becomes one or more `AVMutableCompositionTrack` lanes
/// (overlapping clips go to separate lanes); clip gains and fades are
/// `AVAudioMix` volume ramps. One `AVAssetReaderAudioMixOutput` per timeline
/// track decodes, resamples and sums its lanes to float PCM at the render
/// rate; the track gain, pan and reverb send are applied here, the tracks are
/// summed, and the master gain is applied.
///
/// The render is offline and deterministic: the same project and media produce
/// the same samples (and, through ``PCMFileWriter``, the same bytes). Reading
/// blocks its thread, so the reading and the sink's writes run on a dispatch
/// queue of the render's own, never on a thread of Swift's cooperative pool.
/// Renders can therefore run side by side without stalling each other, but each
/// one holds a thread until it ends: start a bounded number of them at once.
///
/// Cancelling the task stops a render before its next block with
/// `CancellationError`, and its sink gives up the output (``AudioSink/cancel()``):
/// the library's file sinks remove their partial file. A file that was there
/// before is gone as well, because they replace it as soon as they are created.
public final class MixRenderer {
	public let project: Project
	public let resolver: any ClipSourceResolver

	/// Frames per processing block.
	static let blockFrames = 4096

	public init(project: Project, resolver: any ClipSourceResolver = FileClipSourceResolver()) {
		self.project = project
		self.resolver = resolver
	}

	/// Plans the render (resolves media and placements) without rendering.
	public func plan(sampleRate: Double? = nil, channelCount: Int? = nil) async throws -> MixPlan {
		try await MixPlan.make(project: project, resolver: resolver, sampleRate: sampleRate, channelCount: channelCount)
	}

	/// Renders the mix into a sink created for the plan's format, and finishes it.
	/// A render cancelled while it is still planning does not create the sink.
	///
	/// - Parameter levels: records each track's level while it renders (for the video's volume bars).
	public func render(
		plan existingPlan: MixPlan? = nil,
		levels: TrackLevelRecorder? = nil,
		makeSink: (_ sampleRate: Double, _ channelCount: Int) throws -> any AudioSink
	) async throws -> MixReport {
		let plan: MixPlan
		if let existingPlan {
			plan = existingPlan
		} else {
			plan = try await self.plan()
		}
		// A file sink replaces an existing file, which a cancelled render need not lose.
		try Task.checkCancellation()
		let sink = try makeSink(plan.sampleRate, plan.channelCount)
		return try await render(plan: plan, to: sink, levels: levels)
	}

	/// Renders a planned mix into `sink` (which must match the plan's rate and channels) and finishes it,
	/// or has it give up its output when the render is cancelled.
	///
	/// - Parameter levels: records each track's level while it renders (for the video's volume bars).
	public func render(plan: MixPlan, to sink: any AudioSink, levels: TrackLevelRecorder? = nil) async throws -> MixReport {
		let peak: Float
		do {
			peak = try await writeMix(plan, to: sink, levels: levels)
			try await sink.finish()
		} catch let error as CancellationError {
			await sink.cancel()
			throw error
		}
		return MixReport(
			duration: plan.duration,
			sampleRate: plan.sampleRate,
			channels: plan.channelCount,
			clips: plan.placements.count,
			samplePeak: peak > 0 ? 20 * log10(Double(peak)) : -.infinity,
			warnings: plan.warnings
		)
	}

	/// Loads the sources and writes the mix to `sink`; returns its sample peak.
	private func writeMix(_ plan: MixPlan, to sink: any AudioSink, levels: TrackLevelRecorder?) async throws -> Float {
		// Source tracks, loaded once per file. The assets are kept alive for the
		// whole render: a track only holds its asset weakly.
		var assets: [AVURLAsset] = []
		var sources: [URL: AVAssetTrack] = [:]
		for url in Set(plan.placements.map(\.url)).sorted(by: { $0.path < $1.path }) {
			let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
			guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
				throw TimelineError.noAudio(url)
			}
			assets.append(asset)
			sources[url] = track
		}
		defer { withExtendedLifetime(assets) {} }

		// Reading blocks until AVFoundation delivers, and the sink's writes may block
		// too: they run on a queue of the render's own (``BlockingWork``).
		return try await BlockingWork.run("mix") { [sources] cancellation in
			try self.mixDown(plan, sources: sources, into: sink, levels: levels, cancellation: cancellation)
		}
	}

	/// Builds the composition, reads its tracks and writes their sum to `sink`
	/// block by block; returns the mix's sample peak. It blocks its thread while
	/// it reads, so ``render(plan:to:levels:)`` runs it off the cooperative pool.
	/// Stops with `CancellationError` once the task is cancelled.
	private func mixDown(
		_ plan: MixPlan,
		sources: [URL: AVAssetTrack],
		into sink: any AudioSink,
		levels: TrackLevelRecorder?,
		cancellation: BlockingWork.Cancellation
	) throws -> Float {
		let rate = plan.sampleRate
		let timescale = CMTimeScale(rate.rounded())
		let channels = plan.channelCount
		let composition = AVMutableComposition()

		// Lanes per timeline track, plus their volume automation.
		var lanesByTrack: [Int: [(lane: AVMutableCompositionTrack, end: Int64, parameters: AVMutableAudioMixInputParameters)]] = [:]
		var trackHeadroom: [Int: Double] = [:]
		for placement in plan.placements {
			trackHeadroom[placement.trackIndex] = max(trackHeadroom[placement.trackIndex] ?? 1, placement.gain)
		}
		let ordered = plan.placements.sorted {
			($0.trackIndex, $0.timelineStart, $0.clipIndex) < ($1.trackIndex, $1.timelineStart, $1.clipIndex)
		}
		for placement in ordered {
			guard let source = sources[placement.url] else { continue }
			var lanes = lanesByTrack[placement.trackIndex] ?? []
			let laneIndex: Int
			if let free = lanes.firstIndex(where: { $0.end <= placement.timelineStart }) {
				laneIndex = free
			} else {
				guard let lane = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
					throw TimelineError.readFailed(underlying: "cannot add a composition track")
				}
				lanes.append((lane, 0, AVMutableAudioMixInputParameters(track: lane)))
				laneIndex = lanes.count - 1
			}
			let lane = lanes[laneIndex].lane
			let parameters = lanes[laneIndex].parameters

			// Insert the source; a looping clip plays on from `sourceStart` to the end
			// of its loop region, then repeats the region until the length is filled.
			// Source times count from the audio track's own start in the file.
			var inserted: Int64 = 0
			// Source times in frames at the render rate, rounded, so a start such as
			// 0.29999… s lands on its sample instead of a microsecond early.
			func frames(_ seconds: Double) -> CMTime {
				CMTime(value: Int64((seconds * rate).rounded()), timescale: timescale)
			}
			var sourceStart = frames(placement.mediaStart + placement.sourceStart)
			var availableFrames = max(1, Int64((placement.sourceAvailable * rate + 1e-6).rounded(.down)))
			let loopStart = frames(placement.mediaStart + placement.loopStart)
			let loopFrames = max(1, Int64((placement.loopLength * rate + 1e-6).rounded(.down)))
			while inserted < placement.length {
				if inserted > 0 {
					sourceStart = loopStart
					availableFrames = loopFrames
				}
				let segment = min(placement.length - inserted, availableFrames)
				let range = CMTimeRange(start: sourceStart, duration: CMTime(value: segment, timescale: timescale))
				do {
					try lane.insertTimeRange(range, of: source, at: CMTime(value: placement.timelineStart + inserted, timescale: timescale))
				} catch {
					throw TimelineError.readFailed(underlying: "cannot place \(placement.url.lastPathComponent): \(TimelineError.describe(error))")
				}
				inserted += segment
				if !placement.loops { break }
			}

			// Clip gain, normalised by the track's loudest clip (AVAudioMix volumes
			// stay within 0…1; the headroom is restored as track gain below).
			let volume = Float(placement.gain / (trackHeadroom[placement.trackIndex] ?? 1))
			let start = CMTime(value: placement.timelineStart, timescale: timescale)
			let end = CMTime(value: placement.timelineEnd, timescale: timescale)
			if placement.fadeIn > 0 {
				let fadeEnd = CMTimeAdd(start, CMTime(seconds: placement.fadeIn, preferredTimescale: timescale))
				parameters.setVolumeRamp(fromStartVolume: 0, toEndVolume: volume, timeRange: CMTimeRange(start: start, end: fadeEnd))
			} else {
				parameters.setVolume(volume, at: start)
			}
			if placement.fadeOut > 0 {
				let fadeStart = CMTimeSubtract(end, CMTime(seconds: placement.fadeOut, preferredTimescale: timescale))
				parameters.setVolumeRamp(fromStartVolume: volume, toEndVolume: 0, timeRange: CMTimeRange(start: fadeStart, end: end))
			}
			lanes[laneIndex].end = placement.timelineStart + inserted
			lanesByTrack[placement.trackIndex] = lanes
		}

		var trackStreams: [TrackStream] = []
		let reader: AVAssetReader
		do {
			reader = try AVAssetReader(asset: composition)
		} catch {
			throw TimelineError.readFailed(underlying: error.localizedDescription)
		}
		let outputSettings: [String: Any] = [
			AVFormatIDKey: kAudioFormatLinearPCM,
			AVSampleRateKey: rate,
			AVNumberOfChannelsKey: channels,
			AVLinearPCMBitDepthKey: 32,
			AVLinearPCMIsFloatKey: true,
			AVLinearPCMIsNonInterleaved: false,
			AVLinearPCMIsBigEndianKey: false
		]
		for trackIndex in lanesByTrack.keys.sorted() {
			guard let lanes = lanesByTrack[trackIndex] else { continue }
			let track = project.tracks[trackIndex]
			let output = AVAssetReaderAudioMixOutput(audioTracks: lanes.map(\.lane), audioSettings: outputSettings)
			let mix = AVMutableAudioMix()
			mix.inputParameters = lanes.map(\.parameters)
			output.audioMix = mix
			output.alwaysCopiesSampleData = false
			guard reader.canAdd(output) else {
				throw TimelineError.readFailed(underlying: "cannot read track \"\(track.name)\"")
			}
			reader.add(output)
			trackStreams.append(TrackStream(
				trackIndex: trackIndex,
				output: output,
				channelCount: channels,
				sampleRate: rate,
				gain: Float(track.linearGain * (trackHeadroom[trackIndex] ?? 1)),
				pan: Float(min(max(track.pan, -1), 1)),
				reverbSend: Float(min(max(track.reverb, 0), 1))
			))
		}

		let total = plan.totalFrames
		if !trackStreams.isEmpty {
			reader.timeRange = CMTimeRange(start: .zero, duration: CMTime(value: max(plan.contentFrames, 1), timescale: timescale))
			guard reader.startReading() else {
				throw TimelineError.readFailed(underlying: reader.error?.localizedDescription ?? "cannot start reading")
			}
		}
		// Also when a block fails or the render is cancelled: the reader reads ahead.
		defer {
			if reader.status == .reading {
				reader.cancelReading()
			}
		}

		let masterGain = Float(project.master.volume.linear)
		var position: Int64 = 0
		var peak: Float = 0
		levels?.begin(sampleRate: rate, tracks: trackStreams.map(\.trackIndex))
		while position < total {
			try cancellation.check()
			let frames = Int(min(Int64(Self.blockFrames), total - position))
			var mix = Array(repeating: [Float](repeating: 0, count: frames), count: channels)
			for stream in trackStreams {
				var block = try stream.take(frames: frames, reader: reader)
				stream.applyChain(&block)
				levels?.record(track: stream.trackIndex, block: block)
				for channel in 0..<channels {
					for index in 0..<frames {
						mix[channel][index] += block[channel][index]
					}
				}
			}
			for channel in 0..<channels {
				for index in 0..<frames {
					mix[channel][index] *= masterGain
					peak = max(peak, abs(mix[channel][index]))
				}
			}
			try sink.write(AudioChunk(channels: mix))
			position += Int64(frames)
		}
		levels?.finish(channelCount: channels)
		return peak
	}
}

/// One timeline track's decoded audio, positioned by presentation time, with its
/// gain/pan/reverb chain.
private final class TrackStream {
	/// The timeline track this stream renders.
	let trackIndex: Int
	let output: AVAssetReaderAudioMixOutput
	let channelCount: Int
	let sampleRate: Double
	let gain: Float
	let pan: Float
	let reverbSend: Float
	let reverb: Reverb?

	/// Interleaved samples starting at frame `bufferStart` (from `readIndex`).
	private var buffer: [Float] = []
	private var readIndex = 0
	private var bufferStart: Int64 = 0
	private var finished = false

	init(trackIndex: Int, output: AVAssetReaderAudioMixOutput, channelCount: Int, sampleRate: Double, gain: Float, pan: Float, reverbSend: Float) {
		self.trackIndex = trackIndex
		self.output = output
		self.channelCount = channelCount
		self.sampleRate = sampleRate
		self.gain = gain
		self.pan = pan
		self.reverbSend = reverbSend
		reverb = reverbSend > 0 ? Reverb(sampleRate: sampleRate) : nil
	}

	private var bufferedFrames: Int { (buffer.count - readIndex) / channelCount }

	/// The next `frames` frames, de-interleaved; silence where the track has none.
	func take(frames: Int, reader: AVAssetReader) throws -> [[Float]] {
		while !finished, bufferedFrames < frames {
			guard let sampleBuffer = output.copyNextSampleBuffer() else {
				if reader.status == .failed {
					throw TimelineError.readFailed(underlying: reader.error?.localizedDescription ?? "decoding failed")
				}
				finished = true
				break
			}
			try append(sampleBuffer)
		}
		var result = Array(repeating: [Float](repeating: 0, count: frames), count: channelCount)
		let available = min(frames, bufferedFrames)
		for frame in 0..<available {
			let base = readIndex + frame * channelCount
			for channel in 0..<channelCount {
				result[channel][frame] = buffer[base + channel]
			}
		}
		readIndex += available * channelCount
		bufferStart += Int64(frames)
		if available < frames {
			// Ran out: the track is silent from here on.
			buffer.removeAll(keepingCapacity: true)
			readIndex = 0
		} else if readIndex > 1 << 20 {
			buffer.removeFirst(readIndex)
			readIndex = 0
		}
		return result
	}

	private func append(_ sampleBuffer: CMSampleBuffer) throws {
		let frames = CMSampleBufferGetNumSamples(sampleBuffer)
		guard frames > 0, let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
		let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
		let startFrame = pts.isNumeric
			? CMTimeConvertScale(pts, timescale: CMTimeScale(sampleRate.rounded()), method: .roundHalfAwayFromZero).value
			: bufferStart + Int64(bufferedFrames)
		let expected = bufferStart + Int64(bufferedFrames)
		if startFrame > expected {
			buffer.append(contentsOf: [Float](repeating: 0, count: Int(startFrame - expected) * channelCount))
		}
		let sampleCount = frames * channelCount
		var samples = [Float](repeating: 0, count: sampleCount)
		let status = samples.withUnsafeMutableBytes { bytes in
			CMBlockBufferCopyDataBytes(dataBuffer, atOffset: 0, dataLength: min(bytes.count, CMBlockBufferGetDataLength(dataBuffer)), destination: bytes.baseAddress!)
		}
		guard status == noErr else {
			throw TimelineError.readFailed(underlying: "cannot copy decoded audio (\(status))")
		}
		// Overlap with what is already buffered (should not happen) is dropped.
		let skip = startFrame < expected ? Int(min(Int64(frames), expected - startFrame)) * channelCount : 0
		buffer.append(contentsOf: samples[skip...])
	}

	/// Track gain, pan (balance law: the far side is attenuated, never boosted) and reverb send.
	func applyChain(_ block: inout [[Float]]) {
		let frames = block.first?.count ?? 0
		if channelCount == 2 {
			let left = gain * min(1, 1 - pan)
			let right = gain * min(1, 1 + pan)
			for index in 0..<frames {
				block[0][index] *= left
				block[1][index] *= right
			}
		} else {
			for channel in 0..<channelCount {
				for index in 0..<frames {
					block[channel][index] *= gain
				}
			}
		}
		reverb?.process(&block, send: reverbSend)
	}
}
