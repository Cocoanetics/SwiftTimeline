import Foundation

/// A look-ahead limiter that keeps the true peak (4× oversampled) under a ceiling.
///
/// Detection runs on the same BS.1770 interpolator as the meter. For every
/// sample the gain needed to bring its true peak to the ceiling is computed; a
/// sliding minimum over twice the look-ahead holds it, an exponential release
/// lets it recover, and a moving average over the look-ahead turns the steps
/// into smooth ramps. The audio is delayed so each ramp is complete before the
/// peak it was made for arrives. Nothing here is level-dependent below the
/// ceiling: audio that never reaches it passes through unchanged (only delayed,
/// and the delay is removed again on output).
public final class TruePeakLimiter {
	public let sampleRate: Double
	public let channelCount: Int
	/// The ceiling as a linear amplitude.
	public let ceiling: Float

	private let window: Int
	private let delay: Int
	private let releaseCoefficient: Double
	private var histories: [[Float]]

	// Sliding minimum (monotonic queue) over 2 × window detection values.
	private var queueIndices: [Int] = []
	private var queueValues: [Double] = []
	private var queueHead = 0

	private var released: Double = 1
	private var box: [Double]
	private var boxSum: Double
	private var boxPosition = 0

	private var delayLines: [[Float]]
	private var delayPosition = 0
	private var position = 0
	private var latencyRemaining: Int

	/// The smallest gain applied so far (linear).
	public private(set) var minimumGain: Double = 1

	/// - Parameters:
	///   - ceilingDBTP: the true-peak ceiling in dBTP.
	///   - lookahead: look-ahead (and attack) time in seconds.
	///   - release: release time constant in seconds.
	public init(sampleRate: Double, channelCount: Int, ceilingDBTP: Double, lookahead: Double = 0.005, release: Double = 0.1) {
		self.sampleRate = sampleRate
		self.channelCount = channelCount
		ceiling = Float(pow(10, ceilingDBTP / 20))
		window = max(5, Int((lookahead * sampleRate).rounded()))
		// The interpolator's centre tap sits six samples back, so detection runs
		// about six samples late; eight more samples of delay cover it.
		delay = window + 8
		releaseCoefficient = 1 - exp(-1 / (release * sampleRate))
		histories = Array(repeating: [Float](repeating: 0, count: TruePeakDetector.taps - 1), count: channelCount)
		box = [Double](repeating: 1, count: window)
		boxSum = Double(window)
		delayLines = Array(repeating: [Float](repeating: 0, count: delay), count: channelCount)
		latencyRemaining = delay
	}

	/// The largest gain reduction so far, in dB (positive).
	public var maximumGainReduction: Double { minimumGain >= 1 ? 0 : -20 * log10(minimumGain) }

	/// Limits a chunk. The output is shorter by the remaining latency at the start;
	/// call ``flush()`` at the end to get the tail.
	public func process(_ chunk: AudioChunk) -> AudioChunk {
		let frames = chunk.frameCount
		guard frames > 0 else { return AudioChunk(channelCount: channelCount, frameCount: 0) }
		var envelope = [Float](repeating: 0, count: frames)
		for channel in 0..<channelCount {
			let channelEnvelope = TruePeakDetector.envelope(chunk.channels[channel], history: &histories[channel])
			for index in 0..<frames where channelEnvelope[index] > envelope[index] {
				envelope[index] = channelEnvelope[index]
			}
		}
		var output = Array(repeating: [Float](repeating: 0, count: frames), count: channelCount)
		let span = 2 * window
		let ceilingValue = Double(ceiling)
		for frame in 0..<frames {
			let level = Double(envelope[frame])
			let required = level > ceilingValue ? ceilingValue / level : 1

			while queueValues.count > queueHead, queueValues[queueValues.count - 1] >= required {
				queueValues.removeLast()
				queueIndices.removeLast()
			}
			queueValues.append(required)
			queueIndices.append(position)
			while queueIndices[queueHead] <= position - span {
				queueHead += 1
			}
			if queueHead > 4096 {
				queueValues.removeFirst(queueHead)
				queueIndices.removeFirst(queueHead)
				queueHead = 0
			}
			let held = queueValues[queueHead]

			released = min(held, released + (1 - released) * releaseCoefficient)
			boxSum += released - box[boxPosition]
			box[boxPosition] = released
			boxPosition = boxPosition == window - 1 ? 0 : boxPosition + 1
			let gain = min(1, boxSum / Double(window))
			minimumGain = min(minimumGain, gain)

			for channel in 0..<channelCount {
				let delayed = delayLines[channel][delayPosition]
				delayLines[channel][delayPosition] = chunk.channels[channel][frame]
				output[channel][frame] = Float(Double(delayed) * gain)
			}
			delayPosition = delayPosition == delay - 1 ? 0 : delayPosition + 1
			position += 1
		}
		if latencyRemaining > 0 {
			let drop = min(latencyRemaining, frames)
			latencyRemaining -= drop
			for channel in 0..<channelCount {
				output[channel].removeFirst(drop)
			}
		}
		return AudioChunk(channels: output)
	}

	/// Pushes the delayed tail out.
	public func flush() -> AudioChunk {
		process(AudioChunk(channelCount: channelCount, frameCount: delay))
	}
}
