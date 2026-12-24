import Foundation
import Testing
@testable import Timeline

@Suite("Mastering")
struct MasteringTests {
	@Test("Gain to target and true-peak limiting")
	func masterProgramme() async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let input = try Signals.writeWAV(Signals.programme(seconds: 15), to: directory.appendingPathComponent("in.wav"))
		var sink: MemoryAudioSink?
		let report = try await Mastering.master(input: input, settings: Mastering.Settings(targetLoudness: -9, truePeakCeiling: -1)) { _, channels in
			let memory = MemoryAudioSink(channelCount: channels)
			sink = memory
			return memory
		}
		let output = try #require(sink)
		#expect(output.isFinished)
		#expect(output.chunk.frameCount == 15 * 48000)
		#expect(report.output.truePeak <= -1 + 0.02)
		#expect(report.maximumGainReduction > 0)
		// One static gain; the limiter only shaves peaks, so loudness lands close to the target.
		#expect(abs(report.output.integratedLoudness - -9) < 1)
		#expect(abs(report.gain - (-9 - report.input.integratedLoudness)) < 1e-9)
	}

	@Test("A pass that overshoots the ceiling is repeated and never reaches the output")
	func repeatedPass() async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		// At this rate the shortest look-ahead is shorter than the true-peak filter, so
		// the limiter's own ramps create inter-sample peaks 0.1 dB and more over the ceiling.
		let input = try Signals.writeWAV(Signals.programme(seconds: 2, sampleRate: 8000), to: directory.appendingPathComponent("in.wav"), sampleRate: 8000)
		let url = directory.appendingPathComponent("master.wav")
		let previous = Data("the previous episode".utf8)
		try previous.write(to: url)
		let log = CancellationTests.SinkLog()
		var beforeEachPass: [Data] = []
		let settings = Mastering.Settings(targetLoudness: -3, truePeakCeiling: -1, lookahead: 0.0005, release: 0.001)
		let report = try await Mastering.master(input: input, settings: settings) { sampleRate, channels in
			beforeEachPass.append(try Data(contentsOf: url))
			return CancellationTests.HookedSink(try AudioOutput.makeSink(url: url, sampleRate: sampleRate, channelCount: channels), log: log)
		}
		#expect(report.passes > 1)
		#expect(report.output.truePeak <= -1 + 0.02)
		#expect(beforeEachPass == Array(repeating: previous, count: report.passes))
		#expect(log.calls.filter { $0 != .write } == Array(repeating: .cancel, count: report.passes - 1) + [.finish])
		#expect(try AudioFileReader(url: url).readAll().frameCount == 16000)
		#expect(log.isCleanedUp)
	}

	@Test("Below the ceiling the signal only gets the static gain")
	func noLimiting() async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let input = try Signals.writeWAV(Signals.sine(level: -30, seconds: 10), to: directory.appendingPathComponent("in.wav"))
		var sink: MemoryAudioSink?
		let report = try await Mastering.master(input: input, settings: Mastering.Settings(targetLoudness: -23, truePeakCeiling: -1)) { _, channels in
			let memory = MemoryAudioSink(channelCount: channels)
			sink = memory
			return memory
		}
		#expect(abs(report.output.integratedLoudness - -23) <= 0.05)
		#expect(report.maximumGainReduction < 0.001)
		#expect(report.passes == 1)
		// The limiter's delay is removed: output sample n is input sample n × gain.
		let output = try #require(sink).chunk
		let original = Signals.sine(level: -30, seconds: 10)
		let factor = Float(pow(10, report.gain / 20))
		for index in [0, 1, 1000, 47_999, 479_999] {
			#expect(abs(output.channels[0][index] - original.channels[0][index] * factor) < 1e-5)
		}
	}

	@Test("Mono output is mastered on the downmix, so it meets the target")
	func monoDownmix() async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let input = try Signals.writeWAV(Signals.sine(level: -20, seconds: 10), to: directory.appendingPathComponent("in.wav"))
		var sink: MemoryAudioSink?
		let settings = Mastering.Settings(targetLoudness: -19, truePeakCeiling: -1, downmixToMono: true)
		let report = try await Mastering.master(input: input, settings: settings) { _, channels in
			let memory = MemoryAudioSink(channelCount: channels)
			sink = memory
			return memory
		}
		let output = try #require(sink).chunk
		#expect(output.channelCount == 1)
		#expect(abs(try LoudnessMeter.measure(output, sampleRate: 48000).integratedLoudness - -19) <= 0.05)
		#expect(abs(report.output.integratedLoudness - -19) <= 0.05)
	}

	@Test("Non-finite or out-of-range targets are refused before any output exists",
	      arguments: [(Double.nan, -1.0), (-16.0, Double.nan), (Double.infinity, -1.0), (-16.0, 3.0)] as [(Double, Double)])
	func invalidTargets(target: Double, ceiling: Double) async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let input = try Signals.writeWAV(Signals.sine(level: -20, seconds: 1), to: directory.appendingPathComponent("in.wav"))
		var sinks = 0
		await #expect(throws: TimelineError.self) {
			_ = try await Mastering.master(input: input, settings: Mastering.Settings(targetLoudness: target, truePeakCeiling: ceiling)) { _, channels in
				sinks += 1
				return MemoryAudioSink(channelCount: channels)
			}
		}
		#expect(sinks == 0)
	}

	@Test("Silent input is refused")
	func silentInput() async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let input = try Signals.writeWAV(Signals.silence(seconds: 2), to: directory.appendingPathComponent("in.wav"))
		await #expect(throws: TimelineError.self) {
			_ = try await Mastering.master(input: input, settings: Mastering.Settings()) { _, channels in
				MemoryAudioSink(channelCount: channels)
			}
		}
	}

	@Test("The limiter holds a hot signal under the ceiling")
	func limiterCeiling() throws {
		let limiter = TruePeakLimiter(sampleRate: 48000, channelCount: 2, ceilingDBTP: -3)
		let hot = Signals.sine(frequency: 997, level: 0, seconds: 3)
		var output = limiter.process(hot)
		let tail = limiter.flush()
		for channel in output.channels.indices {
			output.channels[channel] += tail.channels[channel]
		}
		#expect(output.frameCount == hot.frameCount)
		// Skip the first look-ahead window, where the gain ramps down.
		let settled = AudioChunk(channels: output.channels.map { Array($0[2400...]) })
		let measured = try LoudnessMeter.measure(settled, sampleRate: 48000)
		#expect(measured.truePeak <= -3 + 0.1)
	}
}
