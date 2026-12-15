import Foundation

/// Two-pass mastering: one static gain to a loudness target, then a true-peak limiter.
///
/// Pass one measures the integrated loudness. Pass two applies the single gain
/// that moves it to the target and limits true peaks to the ceiling. There is
/// no dynamic normalisation: apart from the limiter catching peaks, the dynamics
/// of the input are kept. If the limited output still overshoots the ceiling
/// (inter-sample peaks the gain ramps create), pass two runs again with the
/// ceiling lowered by the overshoot.
public enum Mastering {
	/// Mastering targets.
	public struct Settings: Sendable, Equatable {
		/// Target integrated loudness in LUFS.
		public var targetLoudness: Double
		/// True-peak ceiling in dBTP.
		public var truePeakCeiling: Double
		/// Limiter look-ahead in seconds.
		public var lookahead: Double
		/// Limiter release in seconds.
		public var release: Double
		/// Downmix to mono before measuring, so the target applies to the mono
		/// output (BS.1770 counts a mono channel once: the same audio reads 3 LU
		/// lower in mono than on two channels).
		public var downmixToMono: Bool

		public init(
			targetLoudness: Double = -16,
			truePeakCeiling: Double = -1,
			lookahead: Double = 0.005,
			release: Double = 0.1,
			downmixToMono: Bool = false
		) {
			self.targetLoudness = targetLoudness
			self.truePeakCeiling = truePeakCeiling
			self.lookahead = lookahead
			self.release = release
			self.downmixToMono = downmixToMono
		}
	}

	/// What mastering did.
	public struct Report: Codable, Sendable, Equatable {
		/// The input, measured in pass one.
		public var input: LoudnessMeasurement
		/// The output, measured while it was written.
		public var output: LoudnessMeasurement
		/// The static gain applied, in dB.
		public var gain: Double
		/// The largest limiter gain reduction, in dB.
		public var maximumGainReduction: Double
		/// The ceiling the limiter ran at in the final pass, in dBTP.
		public var limiterCeiling: Double
		/// Number of limiting passes (1 unless an overshoot forced a retry).
		public var passes: Int

		enum CodingKeys: String, CodingKey {
			case input
			case output
			case gain = "gain_db"
			case maximumGainReduction = "max_gain_reduction_db"
			case limiterCeiling = "limiter_ceiling_dbtp"
			case passes
		}
	}

	/// Masters a file.
	///
	/// - Parameter makeSink: creates the output for the given sample rate and
	///   channel count. It is called again (and must replace the file) if a pass
	///   is repeated.
	public static func master(
		input url: URL,
		settings: Settings,
		makeSink: (_ sampleRate: Double, _ channelCount: Int) throws -> any AudioSink
	) async throws -> Report {
		let reader = try AudioFileReader(url: url)
		let channels = settings.downmixToMono ? 1 : reader.channelCount
		let inputMeasurement = try measure(reader, downmix: settings.downmixToMono)
		guard inputMeasurement.integratedLoudness.isFinite else {
			throw TimelineError.invalidArgument("\(url.lastPathComponent) is silent (no loudness above the −70 LUFS gate); nothing to master")
		}
		let gain = settings.targetLoudness - inputMeasurement.integratedLoudness
		var ceiling = settings.truePeakCeiling
		var passes = 0
		while true {
			passes += 1
			let sink = try makeSink(reader.sampleRate, channels)
			let (output, reduction) = try await limitPass(reader: reader, gain: gain, ceiling: ceiling, settings: settings, sink: sink)
			let overshoot = output.truePeak - settings.truePeakCeiling
			if overshoot <= 0.02 || passes == 4 {
				return Report(
					input: inputMeasurement,
					output: output,
					gain: gain,
					maximumGainReduction: reduction,
					limiterCeiling: ceiling,
					passes: passes
				)
			}
			ceiling -= overshoot + 0.02
		}
	}

	private static func measure(_ reader: AudioFileReader, downmix: Bool) throws -> LoudnessMeasurement {
		reader.rewind()
		let meter = LoudnessMeter(sampleRate: reader.sampleRate, channelCount: downmix ? 1 : reader.channelCount)
		while let chunk = try reader.read() {
			meter.process(downmix ? mono(chunk) : chunk)
		}
		return meter.result()
	}

	/// The average of all channels.
	static func mono(_ chunk: AudioChunk) -> AudioChunk {
		guard chunk.channelCount > 1 else { return chunk }
		var sum = chunk.channels[0]
		for channel in chunk.channels.dropFirst() {
			for index in sum.indices {
				sum[index] += channel[index]
			}
		}
		let scale = 1 / Float(chunk.channelCount)
		for index in sum.indices {
			sum[index] *= scale
		}
		return AudioChunk(channels: [sum])
	}

	private static func limitPass(
		reader: AudioFileReader,
		gain: Double,
		ceiling: Double,
		settings: Settings,
		sink: any AudioSink
	) async throws -> (LoudnessMeasurement, Double) {
		reader.rewind()
		let factor = Float(pow(10, gain / 20))
		let channels = settings.downmixToMono ? 1 : reader.channelCount
		let limiter = TruePeakLimiter(
			sampleRate: reader.sampleRate,
			channelCount: channels,
			ceilingDBTP: ceiling,
			lookahead: settings.lookahead,
			release: settings.release
		)
		let meter = LoudnessMeter(sampleRate: reader.sampleRate, channelCount: channels)
		func emit(_ chunk: AudioChunk) throws {
			guard chunk.frameCount > 0 else { return }
			meter.process(chunk)
			try sink.write(chunk)
		}
		while let read = try reader.read() {
			var chunk = settings.downmixToMono ? mono(read) : read
			for channel in chunk.channels.indices {
				for index in chunk.channels[channel].indices {
					chunk.channels[channel][index] *= factor
				}
			}
			try emit(limiter.process(chunk))
		}
		try emit(limiter.flush())
		try await sink.finish()
		return (meter.result(), limiter.maximumGainReduction)
	}
}
