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

		public init(targetLoudness: Double = -16, truePeakCeiling: Double = -1, lookahead: Double = 0.005, release: Double = 0.1) {
			self.targetLoudness = targetLoudness
			self.truePeakCeiling = truePeakCeiling
			self.lookahead = lookahead
			self.release = release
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
		let inputMeasurement = try measure(reader)
		guard inputMeasurement.integratedLoudness.isFinite else {
			throw TimelineError.invalidArgument("\(url.lastPathComponent) is silent (no loudness above the −70 LUFS gate); nothing to master")
		}
		let gain = settings.targetLoudness - inputMeasurement.integratedLoudness
		var ceiling = settings.truePeakCeiling
		var passes = 0
		while true {
			passes += 1
			let sink = try makeSink(reader.sampleRate, reader.channelCount)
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

	private static func measure(_ reader: AudioFileReader) throws -> LoudnessMeasurement {
		reader.rewind()
		let meter = LoudnessMeter(sampleRate: reader.sampleRate, channelCount: reader.channelCount)
		while let chunk = try reader.read() {
			meter.process(chunk)
		}
		return meter.result()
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
		let limiter = TruePeakLimiter(
			sampleRate: reader.sampleRate,
			channelCount: reader.channelCount,
			ceilingDBTP: ceiling,
			lookahead: settings.lookahead,
			release: settings.release
		)
		let meter = LoudnessMeter(sampleRate: reader.sampleRate, channelCount: reader.channelCount)
		func emit(_ chunk: AudioChunk) throws {
			guard chunk.frameCount > 0 else { return }
			meter.process(chunk)
			try sink.write(chunk)
		}
		while var chunk = try reader.read() {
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
