import Foundation

/// Two-pass mastering: one static gain to a loudness target, then a true-peak limiter.
///
/// Pass one measures the integrated loudness. Pass two applies the single gain
/// that moves it to the target and limits true peaks to the ceiling. There is
/// no dynamic normalisation: apart from the limiter catching peaks, the dynamics
/// of the input are kept. If the limited output still overshoots the ceiling
/// (inter-sample peaks the gain ramps create), pass two runs again with the
/// ceiling lowered by the overshoot.
///
/// Only the pass that keeps the ceiling, or the last one, finishes its sink. The
/// sink of a pass that is repeated gives up its output (``AudioSink/cancel()``), and
/// so does that of a run that is cancelled or fails: the library's file sinks remove
/// what they have written, and a file that was there before stays as it was.
/// Cancelling the task stops a run before its next block with `CancellationError`.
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

		/// Refuses targets that cannot be rendered: non-finite values (`nan`
		/// would turn every sample into NaN or switch the limiter off) and values
		/// outside the meaningful range.
		public func validate() throws {
			guard targetLoudness.isFinite, (-70...0).contains(targetLoudness) else {
				throw TimelineError.invalidArgument("Target loudness must be between -70 and 0 LUFS, not \(targetLoudness)")
			}
			guard truePeakCeiling.isFinite, (-60...0).contains(truePeakCeiling) else {
				throw TimelineError.invalidArgument("True-peak ceiling must be between -60 and 0 dBTP, not \(truePeakCeiling)")
			}
			guard lookahead.isFinite, (0.0005...0.1).contains(lookahead) else {
				throw TimelineError.invalidArgument("Limiter look-ahead must be between 0.5 and 100 ms, not \(lookahead) s")
			}
			guard release.isFinite, (0.001...10).contains(release) else {
				throw TimelineError.invalidArgument("Limiter release must be between 1 ms and 10 s, not \(release) s")
			}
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

	/// Masters a file. A silent file (no loudness above the −70 LUFS gate) is an error.
	///
	/// - Parameter makeSink: creates the output for the given sample rate and
	///   channel count. It is called again if a pass is repeated, after the sink of
	///   the pass before has given up its output.
	public static func master(
		input url: URL,
		settings: Settings,
		makeSink: (_ sampleRate: Double, _ channelCount: Int) throws -> any AudioSink
	) async throws -> Report {
		guard let report = try await masterIfAudible(input: url, settings: settings, makeSink: makeSink) else {
			throw TimelineError.invalidArgument("\(url.lastPathComponent) is silent (no loudness above the −70 LUFS gate); nothing to master")
		}
		return report
	}

	/// Masters a file like ``master(input:settings:makeSink:)``, but returns `nil`
	/// for a silent file (no loudness above the −70 LUFS gate, so no gain reaches a
	/// target) without calling `makeSink`.
	public static func masterIfAudible(
		input url: URL,
		settings: Settings,
		makeSink: (_ sampleRate: Double, _ channelCount: Int) throws -> any AudioSink
	) async throws -> Report? {
		try settings.validate()
		let reader = try AudioFileReader(url: url)
		if settings.downmixToMono, reader.channelCount > 2 {
			// Averaging would mix LFE and surrounds in at full level; a proper
			// downmix needs the layout and coefficients, which aren't implemented.
			throw TimelineError.invalidArgument("Cannot downmix \(reader.channelCount) channels to mono; give a mono or stereo input")
		}
		let channels = settings.downmixToMono ? 1 : reader.channelCount
		// Weights come from the input's layout; an unmeasurable layout fails here,
		// before any output exists.
		let weights = settings.downmixToMono
			? [1.0]
			: try LoudnessMeter.channelWeights(channelCount: reader.channelCount, layout: reader.channelLayout)
		// The passes read the whole file, and the sink's writes may block (an `.m4a`
		// sink waits for its encoder): they run on a queue of their own (``BlockingWork``).
		let inputMeasurement = try await BlockingWork.run("master") { cancellation in
			try Self.measure(reader, weights: weights, downmix: settings.downmixToMono, cancellation: cancellation)
		}
		guard inputMeasurement.integratedLoudness.isFinite else {
			return nil
		}
		let gain = settings.targetLoudness - inputMeasurement.integratedLoudness
		guard gain.isFinite, abs(gain) <= 120 else {
			throw TimelineError.invalidArgument("A gain of \(gain) dB is out of range")
		}
		var ceiling = settings.truePeakCeiling
		var passes = 0
		while true {
			passes += 1
			try Task.checkCancellation()
			let sink = try makeSink(reader.sampleRate, channels)
			do {
				let (output, reduction) = try await BlockingWork.run("master") { [ceiling] cancellation in
					try Self.limitPass(reader: reader, weights: weights, gain: gain, ceiling: ceiling, settings: settings, sink: sink, cancellation: cancellation)
				}
				let overshoot = output.truePeak - settings.truePeakCeiling
				if overshoot <= 0.02 || passes == 4 {
					// Cancelled in the last block. A sink of an app's own may not look for that.
					try Task.checkCancellation()
					try await sink.finish()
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
			} catch {
				await sink.cancel()
				throw error
			}
			// Too loud: this pass is never published.
			await sink.cancel()
		}
	}

	/// The loudness of the whole input. Stops with `CancellationError` once the task is cancelled.
	private static func measure(
		_ reader: AudioFileReader,
		weights: [Double],
		downmix: Bool,
		cancellation: BlockingWork.Cancellation
	) throws -> LoudnessMeasurement {
		reader.rewind()
		let meter = LoudnessMeter(sampleRate: reader.sampleRate, channelWeights: weights)
		while let chunk = try reader.read() {
			try cancellation.check()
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

	/// Writes the gained and limited input to `sink`, measuring what it writes.
	/// The caller finishes the sink. Stops with `CancellationError` once the task is cancelled.
	private static func limitPass(
		reader: AudioFileReader,
		weights: [Double],
		gain: Double,
		ceiling: Double,
		settings: Settings,
		sink: any AudioSink,
		cancellation: BlockingWork.Cancellation
	) throws -> (LoudnessMeasurement, Double) {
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
		let meter = LoudnessMeter(sampleRate: reader.sampleRate, channelWeights: weights)
		func emit(_ chunk: AudioChunk) throws {
			guard chunk.frameCount > 0 else { return }
			meter.process(chunk)
			try sink.write(chunk)
		}
		while let read = try reader.read() {
			try cancellation.check()
			var chunk = settings.downmixToMono ? mono(read) : read
			for channel in chunk.channels.indices {
				for index in chunk.channels[channel].indices {
					chunk.channels[channel][index] *= factor
				}
			}
			try emit(limiter.process(chunk))
		}
		try cancellation.check()
		try emit(limiter.flush())
		return (meter.result(), limiter.maximumGainReduction)
	}
}
