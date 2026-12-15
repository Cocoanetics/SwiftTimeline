import Accelerate
import Foundation

/// True-peak detection by 4× oversampling (ITU-R BS.1770-4, Annex 2).
///
/// Each channel is interpolated with the 48-tap polyphase FIR given in the
/// recommendation (four phases of 12 taps); the true peak is the largest
/// absolute value among the original and the interpolated samples.
public final class TruePeakDetector {
	/// The four 12-tap phases of the BS.1770-4 Annex 2 interpolation filter.
	static let phases: [[Double]] = [
		[0.0017089843750, 0.0109863281250, -0.0196533203125, 0.0332031250000, -0.0594482421875, 0.1373291015625,
		 0.9721679687500, -0.1022949218750, 0.0476074218750, -0.0266113281250, 0.0148925781250, -0.0083007812500],
		[-0.0291748046875, 0.0292968750000, -0.0517578125000, 0.0891113281250, -0.1665039062500, 0.4650878906250,
		 0.7797851562500, -0.2003173828125, 0.1015625000000, -0.0582275390625, 0.0330810546875, -0.0189208984375],
		[-0.0189208984375, 0.0330810546875, -0.0582275390625, 0.1015625000000, -0.2003173828125, 0.7797851562500,
		 0.4650878906250, -0.1665039062500, 0.0891113281250, -0.0517578125000, 0.0292968750000, -0.0291748046875],
		[-0.0083007812500, 0.0148925781250, -0.0266113281250, 0.0476074218750, -0.1022949218750, 0.9721679687500,
		 0.1373291015625, -0.0594482421875, 0.0332031250000, -0.0196533203125, 0.0109863281250, 0.0017089843750]
	]

	static let taps = 12

	/// `vDSP_conv` correlates, so each phase is stored reversed to convolve.
	private static let reversedPhases: [[Float]] = phases.map { $0.reversed().map(Float.init) }

	private var history: [[Float]]
	/// The largest absolute true-peak value seen per channel (linear).
	public private(set) var channelPeaks: [Float]

	public init(channelCount: Int) {
		history = Array(repeating: [Float](repeating: 0, count: Self.taps - 1), count: channelCount)
		channelPeaks = Array(repeating: 0, count: channelCount)
	}

	/// The largest true peak over all channels so far (linear), without the
	/// interpolator's last few output points, which need samples that may follow.
	public var peak: Float { channelPeaks.max() ?? 0 }

	/// The largest true peak over all channels as if the signal ended here: the
	/// interpolator's delayed tail is drained with silence, on copies, so the
	/// detector can keep streaming afterwards.
	public var finalPeak: Float {
		var result = peak
		for channelHistory in history {
			var copy = channelHistory
			let tail = Self.envelope([Float](repeating: 0, count: Self.taps), history: &copy)
			result = max(result, tail.max() ?? 0)
		}
		return result
	}

	/// Feeds a chunk.
	public func process(_ chunk: AudioChunk) {
		for (channel, samples) in chunk.channels.enumerated() {
			let envelope = Self.envelope(samples, history: &history[channel])
			var maximum: Float = 0
			vDSP_maxv(envelope, 1, &maximum, vDSP_Length(envelope.count))
			channelPeaks[channel] = max(channelPeaks[channel], maximum)
		}
	}

	/// Per input sample, the largest absolute value of the sample and the three
	/// interpolated points before it, continuing from (and updating) `history`.
	static func envelope(_ samples: [Float], history: inout [Float]) -> [Float] {
		let count = samples.count
		guard count > 0 else { return [] }
		let padded = history + samples
		var result = [Float](repeating: 0, count: count)
		vDSP_vabs(samples, 1, &result, 1, vDSP_Length(count))
		var phaseOutput = [Float](repeating: 0, count: count)
		for phase in reversedPhases {
			vDSP_conv(padded, 1, phase, 1, &phaseOutput, 1, vDSP_Length(count), vDSP_Length(taps))
			phaseOutput.withUnsafeMutableBufferPointer { output in
				vDSP_vabs(output.baseAddress!, 1, output.baseAddress!, 1, vDSP_Length(count))
			}
			result.withUnsafeMutableBufferPointer { maximum in
				vDSP_vmax(maximum.baseAddress!, 1, phaseOutput, 1, maximum.baseAddress!, 1, vDSP_Length(count))
			}
		}
		history = Array(padded.suffix(taps - 1))
		return result
	}
}
