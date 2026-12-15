import Accelerate
import AVFoundation
import Foundation

/// Loudness and peak figures for a programme.
public struct LoudnessMeasurement: Codable, Sendable, Equatable {
	/// Integrated loudness in LUFS (EBU R128 / ITU-R BS.1770-4, gated). `-inf` for silence.
	public var integratedLoudness: Double
	/// Loudness range in LU (EBU Tech 3342).
	public var loudnessRange: Double
	/// True peak in dBTP (4× oversampled).
	public var truePeak: Double
	/// Sample peak in dBFS.
	public var samplePeak: Double
	/// Highest momentary (400 ms) loudness in LUFS.
	public var maxMomentaryLoudness: Double
	/// Highest short-term (3 s) loudness in LUFS.
	public var maxShortTermLoudness: Double
	/// Duration in seconds.
	public var duration: Double
	/// Sample rate in Hz.
	public var sampleRate: Double
	/// Channel count.
	public var channels: Int

	enum CodingKeys: String, CodingKey {
		case integratedLoudness = "integrated_lufs"
		case loudnessRange = "loudness_range_lu"
		case truePeak = "true_peak_dbtp"
		case samplePeak = "sample_peak_dbfs"
		case maxMomentaryLoudness = "max_momentary_lufs"
		case maxShortTermLoudness = "max_short_term_lufs"
		case duration = "duration_s"
		case sampleRate = "sample_rate"
		case channels
	}

	public func encode(to encoder: any Encoder) throws {
		// JSON has no -inf: silence is written as null.
		var container = encoder.container(keyedBy: CodingKeys.self)
		func finite(_ value: Double, _ key: CodingKeys) throws {
			if value.isFinite {
				try container.encode((value * 100).rounded() / 100, forKey: key)
			} else {
				try container.encodeNil(forKey: key)
			}
		}
		try finite(integratedLoudness, .integratedLoudness)
		try finite(loudnessRange, .loudnessRange)
		try finite(truePeak, .truePeak)
		try finite(samplePeak, .samplePeak)
		try finite(maxMomentaryLoudness, .maxMomentaryLoudness)
		try finite(maxShortTermLoudness, .maxShortTermLoudness)
		try container.encode((duration * 1000).rounded() / 1000, forKey: .duration)
		try container.encode(sampleRate, forKey: .sampleRate)
		try container.encode(channels, forKey: .channels)
	}

	public init(from decoder: any Decoder) throws {
		let container = try decoder.container(keyedBy: CodingKeys.self)
		func value(_ key: CodingKeys) throws -> Double {
			try container.decodeIfPresent(Double.self, forKey: key) ?? -.infinity
		}
		integratedLoudness = try value(.integratedLoudness)
		loudnessRange = try container.decodeIfPresent(Double.self, forKey: .loudnessRange) ?? 0
		truePeak = try value(.truePeak)
		samplePeak = try value(.samplePeak)
		maxMomentaryLoudness = try value(.maxMomentaryLoudness)
		maxShortTermLoudness = try value(.maxShortTermLoudness)
		duration = try container.decode(Double.self, forKey: .duration)
		sampleRate = try container.decode(Double.self, forKey: .sampleRate)
		channels = try container.decode(Int.self, forKey: .channels)
	}

	public init(
		integratedLoudness: Double,
		loudnessRange: Double,
		truePeak: Double,
		samplePeak: Double,
		maxMomentaryLoudness: Double,
		maxShortTermLoudness: Double,
		duration: Double,
		sampleRate: Double,
		channels: Int
	) {
		self.integratedLoudness = integratedLoudness
		self.loudnessRange = loudnessRange
		self.truePeak = truePeak
		self.samplePeak = samplePeak
		self.maxMomentaryLoudness = maxMomentaryLoudness
		self.maxShortTermLoudness = maxShortTermLoudness
		self.duration = duration
		self.sampleRate = sampleRate
		self.channels = channels
	}
}

/// Measures loudness per ITU-R BS.1770-4 / EBU R128 and true peak, chunk by chunk.
///
/// - K-weighting: the BS.1770 pre-filter (high shelf) and RLB high-pass, with
///   coefficients derived for the actual sample rate.
/// - Integrated loudness: 400 ms blocks every 100 ms, absolute gate −70 LUFS,
///   relative gate −10 LU.
/// - Loudness range: 3 s blocks every 100 ms, absolute gate −70 LUFS, relative
///   gate −20 LU, 95th minus 10th percentile (EBU Tech 3342).
/// - True peak: ``TruePeakDetector``.
public final class LoudnessMeter {
	public let sampleRate: Double
	public let channelCount: Int

	private let weights: [Double]
	private let subblockLength: Int
	private var setup: vDSP_biquad_SetupD?
	private var delays: [[Double]]
	private var subblockEnergies: [Double] = []
	private var pendingEnergy: Double = 0
	private var pendingFrames = 0
	private var totalFrames = 0
	private var samplePeak: Float = 0
	private let truePeak: TruePeakDetector

	/// A meter for mono, stereo, or 5.0/5.1 in the BS.1770 / WAV order
	/// (L R C [LFE] Ls Rs). Other channel counts need a layout: use
	/// ``init(sampleRate:channelWeights:)`` with ``channelWeights(channelCount:layout:)``.
	public convenience init(sampleRate: Double, channelCount: Int) throws {
		try self.init(sampleRate: sampleRate, channelWeights: Self.channelWeights(channelCount: channelCount, layout: nil))
	}

	/// A meter with explicit BS.1770 channel weights (1 front, 1.41 surround, 0 LFE).
	public init(sampleRate: Double, channelWeights: [Double]) {
		self.sampleRate = sampleRate
		channelCount = channelWeights.count
		weights = channelWeights
		subblockLength = max(1, Int((sampleRate / 10).rounded()))
		setup = vDSP_biquad_CreateSetupD(Self.kWeightingCoefficients(sampleRate: sampleRate), 2)
		delays = Array(repeating: [Double](repeating: 0, count: 2 * 2 + 2), count: channelCount)
		truePeak = TruePeakDetector(channelCount: channelCount)
	}

	deinit {
		if let setup {
			vDSP_biquad_DestroySetupD(setup)
		}
	}

	/// Measures a whole file.
	public static func measure(url: URL) throws -> LoudnessMeasurement {
		let reader = try AudioFileReader(url: url)
		let weights = try channelWeights(channelCount: reader.channelCount, layout: reader.channelLayout)
		let meter = LoudnessMeter(sampleRate: reader.sampleRate, channelWeights: weights)
		while let chunk = try reader.read() {
			meter.process(chunk)
		}
		return meter.result()
	}

	/// Measures samples in memory.
	public static func measure(_ chunk: AudioChunk, sampleRate: Double) throws -> LoudnessMeasurement {
		let meter = try LoudnessMeter(sampleRate: sampleRate, channelCount: chunk.channelCount)
		meter.process(chunk)
		return meter.result()
	}

	/// Feeds a chunk.
	public func process(_ chunk: AudioChunk) {
		precondition(chunk.channelCount == channelCount, "chunk has \(chunk.channelCount) channels, meter \(channelCount)")
		let frames = chunk.frameCount
		guard frames > 0, let setup else { return }
		truePeak.process(chunk)
		samplePeak = max(samplePeak, chunk.peak)

		// K-weight every channel, then square and weight.
		var weightedSquares = [Double](repeating: 0, count: frames)
		var input = [Double](repeating: 0, count: frames)
		var filtered = [Double](repeating: 0, count: frames)
		for channel in 0..<channelCount where weights[channel] > 0 {
			vDSP_vspdp(chunk.channels[channel], 1, &input, 1, vDSP_Length(frames))
			vDSP_biquadD(setup, &delays[channel], input, 1, &filtered, 1, vDSP_Length(frames))
			var weight = weights[channel]
			filtered.withUnsafeMutableBufferPointer { values in
				vDSP_vsqD(values.baseAddress!, 1, values.baseAddress!, 1, vDSP_Length(frames))
			}
			weightedSquares.withUnsafeMutableBufferPointer { sums in
				vDSP_vsmaD(filtered, 1, &weight, sums.baseAddress!, 1, sums.baseAddress!, 1, vDSP_Length(frames))
			}
		}

		// Sum into 100 ms sub-blocks.
		var index = 0
		while index < frames {
			let take = min(subblockLength - pendingFrames, frames - index)
			var sum: Double = 0
			weightedSquares.withUnsafeBufferPointer { buffer in
				vDSP_sveD(buffer.baseAddress! + index, 1, &sum, vDSP_Length(take))
			}
			pendingEnergy += sum
			pendingFrames += take
			index += take
			if pendingFrames == subblockLength {
				subblockEnergies.append(pendingEnergy / Double(subblockLength))
				pendingEnergy = 0
				pendingFrames = 0
			}
		}
		totalFrames += frames
	}

	/// The figures for everything fed so far.
	public func result() -> LoudnessMeasurement {
		let momentary = blockEnergies(subblocks: 4)
		let shortTerm = blockEnergies(subblocks: 30)
		return LoudnessMeasurement(
			integratedLoudness: Self.gatedLoudness(momentary, relativeGate: -10),
			loudnessRange: Self.loudnessRange(shortTerm),
			truePeak: Self.decibels(Double(max(truePeak.finalPeak, samplePeak))),
			samplePeak: Self.decibels(Double(samplePeak)),
			maxMomentaryLoudness: momentary.map(Self.loudness).max() ?? -.infinity,
			maxShortTermLoudness: shortTerm.map(Self.loudness).max() ?? -.infinity,
			duration: Double(totalFrames) / sampleRate,
			sampleRate: sampleRate,
			channels: channelCount
		)
	}

	/// Mean energy of every complete window of `subblocks` sub-blocks, stepping one sub-block.
	private func blockEnergies(subblocks: Int) -> [Double] {
		guard subblockEnergies.count >= subblocks else { return [] }
		var result: [Double] = []
		result.reserveCapacity(subblockEnergies.count - subblocks + 1)
		var running = subblockEnergies[0..<subblocks].reduce(0, +)
		result.append(running / Double(subblocks))
		for end in subblocks..<subblockEnergies.count {
			running += subblockEnergies[end] - subblockEnergies[end - subblocks]
			result.append(max(running, 0) / Double(subblocks))
		}
		return result
	}

	// MARK: - BS.1770 arithmetic

	static let absoluteGate = -70.0

	static func loudness(_ energy: Double) -> Double {
		energy > 0 ? -0.691 + 10 * log10(energy) : -.infinity
	}

	static func energy(_ loudness: Double) -> Double {
		pow(10, (loudness + 0.691) / 10)
	}

	static func decibels(_ linear: Double) -> Double {
		linear > 0 ? 20 * log10(linear) : -.infinity
	}

	/// Two-stage gated loudness of block energies.
	static func gatedLoudness(_ blocks: [Double], relativeGate: Double) -> Double {
		let absoluteThreshold = energy(absoluteGate)
		let aboveAbsolute = blocks.filter { $0 > absoluteThreshold }
		guard !aboveAbsolute.isEmpty else { return -.infinity }
		let relativeThreshold = aboveAbsolute.reduce(0, +) / Double(aboveAbsolute.count) * pow(10, relativeGate / 10)
		let gated = aboveAbsolute.filter { $0 > relativeThreshold }
		guard !gated.isEmpty else { return -.infinity }
		return loudness(gated.reduce(0, +) / Double(gated.count))
	}

	/// EBU Tech 3342 loudness range from short-term block energies.
	static func loudnessRange(_ blocks: [Double]) -> Double {
		let absoluteThreshold = energy(absoluteGate)
		let aboveAbsolute = blocks.filter { $0 > absoluteThreshold }
		guard !aboveAbsolute.isEmpty else { return 0 }
		let relativeThreshold = aboveAbsolute.reduce(0, +) / Double(aboveAbsolute.count) * pow(10, -20.0 / 10)
		let gated = aboveAbsolute.filter { $0 > relativeThreshold }.map(loudness).sorted()
		guard gated.count > 1 else { return 0 }
		func percentile(_ fraction: Double) -> Double {
			gated[Int((Double(gated.count - 1) * fraction).rounded())]
		}
		return percentile(0.95) - percentile(0.10)
	}

	/// BS.1770 channel weights: 1.0 for front channels, 1.41 for surrounds, 0 for LFE.
	///
	/// Mono and stereo are all 1.0. Otherwise the channel labels of `layout`
	/// decide; without a usable layout, 5 and 6 channels are taken in the
	/// BS.1770 / WAV order (L R C [LFE] Ls Rs), and any other count is refused
	/// rather than measured with guessed weights.
	public static func channelWeights(channelCount count: Int, layout: AVAudioChannelLayout?) throws -> [Double] {
		guard count > 2 else { return Array(repeating: 1, count: max(count, 0)) }
		if let layout, let labels = channelLabels(layout), labels.count == count {
			let weights = labels.map(weight(for:))
			if !weights.contains(nil) {
				return weights.compactMap { $0 }
			}
		}
		switch count {
		case 5: return [1, 1, 1, 1.41, 1.41]
		case 6: return [1, 1, 1, 0, 1.41, 1.41]
		default:
			throw TimelineError.invalidArgument(
				"Cannot measure \(count) channels without a channel layout that names them (LFE and surround channels are weighted differently)"
			)
		}
	}

	/// The BS.1770 weight of a speaker position, or `nil` when it is unknown.
	static func weight(for label: AudioChannelLabel) -> Double? {
		switch label {
		case kAudioChannelLabel_LFEScreen, kAudioChannelLabel_LFE2:
			return 0
		case kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround,
		     kAudioChannelLabel_LeftSurroundDirect, kAudioChannelLabel_RightSurroundDirect,
		     kAudioChannelLabel_RearSurroundLeft, kAudioChannelLabel_RearSurroundRight,
		     kAudioChannelLabel_CenterSurround, kAudioChannelLabel_CenterSurroundDirect:
			return 1.41
		case kAudioChannelLabel_Unknown, kAudioChannelLabel_Unused:
			return nil
		default:
			// Discrete (unlabelled) channels say nothing about their position.
			return label >= kAudioChannelLabel_Discrete_0 ? nil : 1
		}
	}

	/// The speaker label of every channel in a layout, expanding layout tags and bitmaps.
	static func channelLabels(_ layout: AVAudioChannelLayout) -> [AudioChannelLabel]? {
		let pointer = layout.layout
		let tag = pointer.pointee.mChannelLayoutTag
		guard let descriptionsOffset = MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions) else { return nil }
		func labels(in raw: UnsafeRawPointer) -> [AudioChannelLabel] {
			let count = Int(raw.assumingMemoryBound(to: AudioChannelLayout.self).pointee.mNumberChannelDescriptions)
			let descriptions = raw.advanced(by: descriptionsOffset).assumingMemoryBound(to: AudioChannelDescription.self)
			return (0..<count).map { descriptions[$0].mChannelLabel }
		}
		if tag == kAudioChannelLayoutTag_UseChannelDescriptions {
			return labels(in: UnsafeRawPointer(pointer))
		}
		var bitmap = pointer.pointee.mChannelBitmap
		var layoutTag = tag
		let property = tag == kAudioChannelLayoutTag_UseChannelBitmap ? kAudioFormatProperty_ChannelLayoutForBitmap : kAudioFormatProperty_ChannelLayoutForTag
		return withUnsafeMutableBytes(of: &bitmap) { bitmapBytes in
			withUnsafeMutableBytes(of: &layoutTag) { tagBytes in
				let specifier = property == kAudioFormatProperty_ChannelLayoutForBitmap ? bitmapBytes : tagBytes
				var size: UInt32 = 0
				guard AudioFormatGetPropertyInfo(property, UInt32(specifier.count), specifier.baseAddress, &size) == noErr, size > 0 else {
					return nil
				}
				let expanded = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioChannelLayout>.alignment)
				defer { expanded.deallocate() }
				guard AudioFormatGetProperty(property, UInt32(specifier.count), specifier.baseAddress, &size, expanded) == noErr else {
					return nil
				}
				return labels(in: expanded)
			}
		}
	}

	/// The two K-weighting biquads for a sample rate, as `vDSP_biquad` sections
	/// `[b0, b1, b2, a1, a2]`.
	static func kWeightingCoefficients(sampleRate rate: Double) -> [Double] {
		// Stage 1: high shelf (head acoustics).
		var f0 = 1681.974450955533
		let gain = 3.999843853973347
		var q = 0.7071752369554196
		var k = tan(Double.pi * f0 / rate)
		let vh = pow(10, gain / 20)
		let vb = pow(vh, 0.4996667741545416)
		var a0 = 1 + k / q + k * k
		let shelf = [
			(vh + vb * k / q + k * k) / a0,
			2 * (k * k - vh) / a0,
			(vh - vb * k / q + k * k) / a0,
			2 * (k * k - 1) / a0,
			(1 - k / q + k * k) / a0
		]
		// Stage 2: RLB high-pass.
		f0 = 38.13547087602444
		q = 0.5003270373238773
		k = tan(Double.pi * f0 / rate)
		a0 = 1 + k / q + k * k
		let highPass = [
			1.0,
			-2.0,
			1.0,
			2 * (k * k - 1) / a0,
			(1 - k / q + k * k) / a0
		]
		return shelf + highPass
	}
}
