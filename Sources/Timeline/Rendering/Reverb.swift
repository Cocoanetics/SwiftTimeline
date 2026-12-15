import Foundation

/// A deterministic stereo reverb (Jezar's Freeverb: eight parallel combs and four
/// series all-passes per side), used for the track `reverb` send.
///
/// The input is summed to mono; the output is the wet signal only. Delay
/// lengths are the classic 44.1 kHz tunings scaled to the sample rate.
final class Reverb {
	private final class Comb {
		var buffer: [Float]
		var index = 0
		var store: Float = 0
		let feedback: Float
		let damp: Float

		init(length: Int, feedback: Float, damp: Float) {
			buffer = [Float](repeating: 0, count: max(1, length))
			self.feedback = feedback
			self.damp = damp
		}

		func process(_ input: Float) -> Float {
			let output = buffer[index]
			store = output * (1 - damp) + store * damp
			buffer[index] = input + store * feedback
			index = index + 1 == buffer.count ? 0 : index + 1
			return output
		}
	}

	private final class AllPass {
		var buffer: [Float]
		var index = 0

		init(length: Int) {
			buffer = [Float](repeating: 0, count: max(1, length))
		}

		func process(_ input: Float) -> Float {
			let buffered = buffer[index]
			buffer[index] = input + buffered * 0.5
			index = index + 1 == buffer.count ? 0 : index + 1
			return buffered - input
		}
	}

	private static let combTunings = [1116, 1188, 1277, 1356, 1422, 1491, 1557, 1617]
	private static let allPassTunings = [556, 441, 341, 225]
	private static let stereoSpread = 23
	private static let inputGain: Float = 0.015
	private static let wetScale: Float = 3

	private let leftCombs: [Comb]
	private let rightCombs: [Comb]
	private let leftAllPasses: [AllPass]
	private let rightAllPasses: [AllPass]

	/// - Parameters:
	///   - roomSize: 0…1, the comb feedback.
	///   - damping: 0…1, high-frequency damping in the combs.
	init(sampleRate: Double, roomSize: Float = 0.5, damping: Float = 0.5) {
		let scale = sampleRate / 44100
		let feedback = roomSize * 0.28 + 0.7
		let damp = damping * 0.4
		func length(_ tuning: Int) -> Int { Int((Double(tuning) * scale).rounded()) }
		leftCombs = Self.combTunings.map { Comb(length: length($0), feedback: feedback, damp: damp) }
		rightCombs = Self.combTunings.map { Comb(length: length($0 + Self.stereoSpread), feedback: feedback, damp: damp) }
		leftAllPasses = Self.allPassTunings.map { AllPass(length: length($0)) }
		rightAllPasses = Self.allPassTunings.map { AllPass(length: length($0 + Self.stereoSpread)) }
	}

	/// Adds `send` × the wet reverb of `channels` to `channels` in place.
	func process(_ channels: inout [[Float]], send: Float) {
		let frames = channels.first?.count ?? 0
		let stereo = channels.count > 1
		for frame in 0..<frames {
			let input = (stereo ? channels[0][frame] + channels[1][frame] : channels[0][frame] * 2) * Self.inputGain
			var left: Float = 0
			var right: Float = 0
			for comb in leftCombs {
				left += comb.process(input)
			}
			for comb in rightCombs {
				right += comb.process(input)
			}
			for allPass in leftAllPasses {
				left = allPass.process(left)
			}
			for allPass in rightAllPasses {
				right = allPass.process(right)
			}
			if stereo {
				channels[0][frame] += left * Self.wetScale * send
				channels[1][frame] += right * Self.wetScale * send
			} else {
				channels[0][frame] += (left + right) * 0.5 * Self.wetScale * send
			}
		}
	}
}
