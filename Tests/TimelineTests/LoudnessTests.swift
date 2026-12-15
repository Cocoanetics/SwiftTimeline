import AVFoundation
import Foundation
import Testing
@testable import Timeline

/// Reference signals from EBU Tech 3341 / 3342 and ITU-R BS.2217, generated in memory.
@Suite("Loudness (EBU R128 / BS.1770-4)")
struct LoudnessTests {
	@Test("1 kHz stereo sine at -23 dBFS measures -23.0 LUFS (EBU Tech 3341 case 1)")
	func sineMinus23() throws {
		let result = try LoudnessMeter.measure(Signals.sine(level: -23, seconds: 20), sampleRate: 48000)
		#expect(abs(result.integratedLoudness - -23) <= 0.1)
	}

	@Test("1 kHz stereo sine at -33 dBFS measures -33.0 LUFS (EBU Tech 3341 case 2)")
	func sineMinus33() throws {
		let result = try LoudnessMeter.measure(Signals.sine(level: -33, seconds: 20), sampleRate: 48000)
		#expect(abs(result.integratedLoudness - -33) <= 0.1)
	}

	@Test("44.1 kHz is K-weighted for its own rate")
	func otherSampleRate() throws {
		let result = try LoudnessMeter.measure(Signals.sine(level: -23, seconds: 20, sampleRate: 44100), sampleRate: 44100)
		#expect(abs(result.integratedLoudness - -23) <= 0.1)
	}

	@Test("Mono sine counts one channel: -20 dBFS peak is -23 LUFS")
	func mono() throws {
		let result = try LoudnessMeter.measure(Signals.sine(level: -20, seconds: 20, channels: 1), sampleRate: 48000)
		#expect(abs(result.integratedLoudness - -23.01) <= 0.1)
	}

	@Test("Relative gate: -36/-23/-36 dBFS for 10/60/10 s measures -23.0 LUFS (EBU Tech 3341 case 3)")
	func relativeGate() throws {
		let signal = Signals.concatenate([
			Signals.sine(level: -36, seconds: 10),
			Signals.sine(level: -23, seconds: 60),
			Signals.sine(level: -36, seconds: 10)
		])
		let result = try LoudnessMeter.measure(signal, sampleRate: 48000)
		#expect(abs(result.integratedLoudness - -23) <= 0.1)
	}

	@Test("Absolute gate: silence does not lower the integrated loudness (EBU Tech 3341 case 5 style)")
	func absoluteGate() throws {
		let signal = Signals.concatenate([
			Signals.sine(level: -23, seconds: 20),
			Signals.silence(seconds: 20),
			Signals.sine(level: -23, seconds: 20)
		])
		let result = try LoudnessMeter.measure(signal, sampleRate: 48000)
		#expect(abs(result.integratedLoudness - -23) <= 0.1)
	}

	@Test("Silence is -inf LUFS, 0 LU")
	func silence() throws {
		let result = try LoudnessMeter.measure(Signals.silence(seconds: 5), sampleRate: 48000)
		#expect(result.integratedLoudness == -.infinity)
		#expect(result.loudnessRange == 0)
	}

	@Test("Loudness range: -20 then -30 dBFS, 20 s each, is 10 LU (EBU Tech 3342 case 1)")
	func loudnessRange() throws {
		let signal = Signals.concatenate([
			Signals.sine(level: -20, seconds: 20),
			Signals.sine(level: -30, seconds: 20)
		])
		let result = try LoudnessMeter.measure(signal, sampleRate: 48000)
		#expect(abs(result.loudnessRange - 10) <= 1)
	}

	@Test("True peak of a 1 kHz sine at -6 dBFS is -6.0 dBTP")
	func truePeakSine() throws {
		let result = try LoudnessMeter.measure(Signals.sine(level: -6, seconds: 2), sampleRate: 48000)
		#expect(abs(result.truePeak - -6) <= 0.1)
		#expect(abs(result.samplePeak - -6) <= 0.1)
	}

	@Test("Inter-sample peak: fs/4 sine at 45° has sample peak -9.03 dBFS but true peak -6.02 dBTP")
	func truePeakIntersample() throws {
		let signal = Signals.sine(frequency: 12000, level: -6.0206, seconds: 2, channels: 1, phase: Double.pi / 4)
		let result = try LoudnessMeter.measure(signal, sampleRate: 48000)
		#expect(abs(result.samplePeak - -9.03) <= 0.05)
		// EBU Tech 3341 tolerance for true peak: +0.2 / -0.4 dB.
		#expect(result.truePeak - -6.02 <= 0.2)
		#expect(result.truePeak - -6.02 >= -0.4)
	}

	@Test("Chunked metering equals one-shot metering")
	func chunked() throws {
		let signal = Signals.programme(seconds: 12)
		let whole = try LoudnessMeter.measure(signal, sampleRate: 48000)
		let meter = try LoudnessMeter(sampleRate: 48000, channelCount: 2)
		var start = 0
		var size = 1000
		while start < signal.frameCount {
			let end = min(start + size, signal.frameCount)
			meter.process(AudioChunk(channels: signal.channels.map { Array($0[start..<end]) }))
			start = end
			size = size * 3 % 17_389 + 517
		}
		let chunked = meter.result()
		#expect(abs(chunked.integratedLoudness - whole.integratedLoudness) < 1e-9)
		#expect(abs(chunked.truePeak - whole.truePeak) < 1e-6)
		#expect(abs(chunked.loudnessRange - whole.loudnessRange) < 1e-9)
	}

	@Test("Measuring a file matches measuring its samples")
	func fileMeasurement() throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let signal = Signals.sine(level: -23, seconds: 10)
		let url = try Signals.writeWAV(signal, to: directory.appendingPathComponent("sine.wav"))
		let result = try LoudnessMeter.measure(url: url)
		#expect(abs(result.integratedLoudness - -23) <= 0.1)
		#expect(abs(result.duration - 10) < 0.001)
	}

	@Test("JSON writes silence as null")
	func jsonSilence() throws {
		let result = try LoudnessMeter.measure(Signals.silence(seconds: 1), sampleRate: 48000)
		let json = String(bytes: try JSONEncoder().encode(result), encoding: .utf8) ?? ""
		#expect(json.contains("\"integrated_lufs\":null"))
	}

	@Test("A peak in the last samples counts: the interpolator's tail is drained at the end")
	func truePeakAtEnd() throws {
		var samples = [Float](repeating: 0, count: 48000)
		samples[47998] = 0.7
		samples[47999] = 0.7
		let ending = try LoudnessMeter.measure(AudioChunk(channels: [samples]), sampleRate: 48000)
		let padded = try LoudnessMeter.measure(AudioChunk(channels: [samples + [Float](repeating: 0, count: 100)]), sampleRate: 48000)
		// 0.7 × (0.77978515625 + 0.465087890625) between the last two samples.
		#expect(ending.truePeak >= 20 * log10(0.87))
		#expect(abs(ending.truePeak - padded.truePeak) < 0.001)
		#expect(abs(ending.duration - 1) < 1e-9)
	}

	@Test("Channel weights follow the layout; unknown layouts are refused")
	func channelWeights() throws {
		#expect(try LoudnessMeter.channelWeights(channelCount: 2, layout: nil) == [1, 1])
		#expect(try LoudnessMeter.channelWeights(channelCount: 6, layout: nil) == [1, 1, 1, 0, 1.41, 1.41])
		// AAC 5.1 order: C L R Ls Rs LFE.
		let aac = try #require(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_MPEG_5_1_D))
		#expect(try LoudnessMeter.channelWeights(channelCount: 6, layout: aac) == [1, 1, 1, 1.41, 1.41, 0])
		// 7.1: L R C LFE Ls Rs Lc Rc.
		let surround = try #require(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_MPEG_7_1_C))
		let weights = try LoudnessMeter.channelWeights(channelCount: 8, layout: surround)
		#expect(weights.filter { $0 == 0 }.count == 1)
		#expect(weights.filter { $0 == 1.41 }.count >= 2)
		#expect(throws: TimelineError.self) { try LoudnessMeter.channelWeights(channelCount: 8, layout: nil) }
		#expect(throws: TimelineError.self) { try LoudnessMeter(sampleRate: 48000, channelCount: 4) }
	}
}
