import Foundation

/// How loud each track is over time: one RMS value per ``interval`` for every
/// mixed track, measured on the track's output (after its gain, pan and reverb).
///
/// ``MixRenderer`` records them while it renders (see ``TrackLevelRecorder``);
/// the video render drives its volume bars from them.
public struct TrackLevels: Sendable, Equatable {
	/// Seconds per value.
	public var interval: Double
	/// Linear RMS values by timeline track index. Tracks that were not mixed have none.
	public var rms: [Int: [Float]]

	public init(interval: Double, rms: [Int: [Float]] = [:]) {
		self.interval = interval
		self.rms = rms
	}

	/// The RMS of a track at a time; 0 before or after the recording, and for a
	/// track that was not mixed.
	public func level(track: Int, at time: Double) -> Float {
		guard interval > 0, time >= 0, let values = rms[track] else { return 0 }
		let index = Int(time / interval)
		return index < values.count ? values[index] : 0
	}
}

/// Collects ``TrackLevels`` while ``MixRenderer`` renders: pass one to
/// ``MixRenderer/render(plan:to:levels:)`` and read ``levels`` afterwards.
public final class TrackLevelRecorder {
	/// One track's values, and the sum of squares of the value being accumulated.
	private struct Accumulator {
		var values: [Float] = []
		var sum: Double = 0
		var frames = 0

		mutating func add(_ block: [[Float]], hop: Int) {
			let frameCount = block.first?.count ?? 0
			let scale = 1 / (Double(hop) * Double(block.count))
			for frame in 0..<frameCount {
				for channel in block {
					sum += Double(channel[frame]) * Double(channel[frame])
				}
				frames += 1
				if frames == hop {
					values.append(Float((sum * scale).squareRoot()))
					sum = 0
					frames = 0
				}
			}
		}

		mutating func close(channelCount: Int) {
			guard frames > 0 else { return }
			values.append(Float((sum / (Double(frames) * Double(channelCount))).squareRoot()))
			sum = 0
			frames = 0
		}
	}

	/// Requested seconds per value. The recorded interval is the nearest whole
	/// number of frames at the render rate.
	public let interval: Double

	private var hopFrames = 1
	private var sampleRate = 0.0
	private var accumulators: [Int: Accumulator] = [:]

	public init(interval: Double = 0.01) {
		self.interval = interval
	}

	/// What was recorded; complete once the render has finished.
	public var levels: TrackLevels {
		TrackLevels(interval: sampleRate > 0 ? Double(hopFrames) / sampleRate : interval, rms: accumulators.mapValues(\.values))
	}

	/// Starts a recording of `tracks` at `sampleRate`, dropping any earlier one.
	func begin(sampleRate: Double, tracks: [Int]) {
		self.sampleRate = sampleRate
		hopFrames = max(1, Int((interval * sampleRate).rounded()))
		accumulators = [:]
		for track in tracks {
			accumulators[track] = Accumulator()
		}
	}

	/// Adds the next block of a track's output (one array per channel).
	func record(track: Int, block: [[Float]]) {
		guard accumulators[track] != nil else { return }
		accumulators[track]?.add(block, hop: hopFrames)
	}

	/// Closes the last, partial value of every track.
	func finish(channelCount: Int) {
		for track in Array(accumulators.keys) {
			accumulators[track]?.close(channelCount: channelCount)
		}
	}
}
