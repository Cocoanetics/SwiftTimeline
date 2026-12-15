import Foundation
import Testing
@testable import Timeline

@Suite("Mix rendering")
struct MixTests {
	/// A directory with sine sources: `a.wav` (440 Hz, 2 s), `b.wav` (660 Hz, 1 s),
	/// `mono.wav` (1 kHz, 1 s, mono), all at -12 dBFS.
	private func makeMedia() throws -> URL {
		let directory = try Signals.temporaryDirectory()
		try Signals.writeWAV(Signals.sine(frequency: 440, level: -12, seconds: 2), to: directory.appendingPathComponent("a.wav"))
		try Signals.writeWAV(Signals.sine(frequency: 660, level: -12, seconds: 1), to: directory.appendingPathComponent("b.wav"))
		try Signals.writeWAV(Signals.sine(frequency: 1000, level: -12, seconds: 1, channels: 1), to: directory.appendingPathComponent("mono.wav"))
		return directory
	}

	private func render(_ project: Project) async throws -> (AudioChunk, MixReport) {
		let renderer = MixRenderer(project: project)
		let plan = try await renderer.plan()
		let sink = MemoryAudioSink(channelCount: plan.channelCount)
		let report = try await renderer.render(plan: plan, to: sink)
		return (sink.chunk, report)
	}

	private func rms(_ samples: ArraySlice<Float>) -> Double {
		guard !samples.isEmpty else { return 0 }
		return sqrt(samples.reduce(0) { $0 + Double($1) * Double($1) } / Double(samples.count))
	}

	@Test("Clips land at start + track offset, sample-exact")
	func placement() async throws {
		let directory = try makeMedia()
		defer { try? FileManager.default.removeItem(at: directory) }
		let project = Project(
			tracks: [Track(name: "A", offset: 0.5, clips: [Clip(file: "a.wav", start: 0.25)])],
			baseURL: directory
		)
		let (mix, report) = try await render(project)
		#expect(mix.frameCount == Int(2.75 * 48000))
		#expect(abs(report.duration - 2.75) < 1e-9)
		let startFrame = Int(0.75 * 48000)
		#expect(mix.channels[0][..<startFrame].allSatisfy { $0 == 0 })
		// Second sample of the sine: amplitude × sin(2π·440/48000).
		let expected = Float(pow(10, -12.0 / 20) * sin(2 * Double.pi * 440 / 48000))
		#expect(abs(mix.channels[0][startFrame + 1] - expected) < 1e-4)
	}

	@Test("Same project, same bytes: the WAV render is deterministic")
	func deterministic() async throws {
		let directory = try makeMedia()
		defer { try? FileManager.default.removeItem(at: directory) }
		let project = Project(
			master: Master(volume: .decibels(-3)),
			tracks: [
				Track(name: "A", pan: -0.5, reverb: 0.3, clips: [Clip(file: "a.wav", start: 0, fadeIn: 0.2, fadeOut: 0.3)]),
				Track(name: "B", volume: .linear(0.8), pan: 0.4, clips: [Clip(file: "b.wav", start: 0.7), Clip(file: "mono.wav", start: 1.1)])
			],
			baseURL: directory
		)
		var outputs: [Data] = []
		for name in ["one.wav", "two.wav"] {
			let url = directory.appendingPathComponent(name)
			let renderer = MixRenderer(project: project)
			_ = try await renderer.render { sampleRate, channels in
				try AudioOutput.makeSink(url: url, sampleRate: sampleRate, channelCount: channels)
			}
			outputs.append(try Data(contentsOf: url))
		}
		#expect(outputs[0].count > 44)
		#expect(outputs[0] == outputs[1])
		// 24-bit PCM WAV header.
		#expect(outputs[0][34] == 24)
	}

	@Test("Hard-left pan silences the right channel; mono sources fill both channels")
	func panning() async throws {
		let directory = try makeMedia()
		defer { try? FileManager.default.removeItem(at: directory) }
		let left = Project(tracks: [Track(name: "L", pan: -1, clips: [Clip(file: "a.wav", start: 0)])], baseURL: directory)
		let (leftMix, _) = try await render(left)
		#expect(rms(leftMix.channels[0][...]) > 0.1)
		#expect(rms(leftMix.channels[1][...]) == 0)

		let mono = Project(tracks: [Track(name: "M", clips: [Clip(file: "mono.wav", start: 0)])], baseURL: directory)
		let (monoMix, _) = try await render(mono)
		#expect(abs(rms(monoMix.channels[0][...]) - rms(monoMix.channels[1][...])) < 1e-6)
		#expect(rms(monoMix.channels[0][...]) > 0.1)
	}

	@Test("Gains multiply: clip × track × level_db × master")
	func gains() async throws {
		let directory = try makeMedia()
		defer { try? FileManager.default.removeItem(at: directory) }
		let reference = Project(tracks: [Track(name: "A", clips: [Clip(file: "a.wav", start: 0)])], baseURL: directory)
		let scaled = Project(
			master: Master(volume: .linear(0.5)),
			tracks: [Track(name: "A", volume: .linear(2), levelDB: -6.0206, clips: [Clip(file: "a.wav", start: 0, volume: .linear(1.5))])],
			baseURL: directory
		)
		let (referenceMix, _) = try await render(reference)
		let (scaledMix, _) = try await render(scaled)
		// 1.5 × 2 × 0.5 × 0.5 = 0.75
		let ratio = rms(scaledMix.channels[0][...]) / rms(referenceMix.channels[0][...])
		#expect(abs(ratio - 0.75) < 0.001)
	}

	@Test("Overlapping clips on one track both play")
	func overlap() async throws {
		let directory = try makeMedia()
		defer { try? FileManager.default.removeItem(at: directory) }
		let single = Project(tracks: [Track(name: "A", clips: [Clip(file: "a.wav", start: 0)])], baseURL: directory)
		let overlapping = Project(tracks: [Track(name: "A", clips: [Clip(file: "a.wav", start: 0), Clip(file: "b.wav", start: 0.5)])], baseURL: directory)
		let (singleMix, _) = try await render(single)
		let (overlapMix, _) = try await render(overlapping)
		let window = 30000..<60000
		#expect(rms(overlapMix.channels[0][window]) > rms(singleMix.channels[0][window]) * 1.2)
	}

	@Test("whole_speech: narration plays whole, music is cropped to its duration")
	func wholeSpeech() async throws {
		let directory = try makeMedia()
		defer { try? FileManager.default.removeItem(at: directory) }
		var project = Project(
			tracks: [
				Track(name: "Voice", clips: [Clip(file: "a.wav", start: 0, duration: 1, text: "Hello there.", fadeOut: 0.5)]),
				Track(name: "Music", clips: [Clip(file: "a.wav", start: 0, duration: 0.5)])
			],
			policy: Policy(wholeSpeech: true),
			baseURL: directory
		)
		let plan = try await MixPlan.make(project: project)
		let voice = try #require(plan.placement(track: 0, clip: 0))
		let music = try #require(plan.placement(track: 1, clip: 0))
		#expect(voice.length == 2 * 48000)
		#expect(voice.isProtectedNarration)
		#expect(voice.fadeOut == 0)
		#expect(music.length == 24000)
		#expect(plan.warnings.contains { $0.contains("kept whole") })

		project.policy = Policy(wholeSpeech: false)
		let cropped = try await MixPlan.make(project: project)
		#expect(cropped.placement(track: 0, clip: 0)?.length == 48000)
	}

	@Test("A looped bed trimmed before zero enters the loop at the right phase and repeats the whole source",
	      arguments: [(-0.5, 0.5), (-2.3, 0.3)])
	func loopTrimmedBeforeZero(start: Double, phase: Double) async throws {
		let directory = try makeMedia()
		defer { try? FileManager.default.removeItem(at: directory) }
		let duration = 3 - start - 0.5
		let project = Project(
			tracks: [Track(name: "Bed", kind: .music, clips: [Clip(file: "b.wav", start: start, duration: duration, loop: true)])],
			baseURL: directory
		)
		let plan = try await MixPlan.make(project: project)
		let placement = try #require(plan.placement(track: 0, clip: 0))
		#expect(abs(placement.sourceStart - phase) < 1e-9)
		#expect(abs(placement.sourceAvailable - (1 - phase)) < 1e-9)
		#expect(placement.loopStart == 0)
		#expect(placement.loopLength == 1)
		let (mix, _) = try await render(project)
		#expect(mix.frameCount == 120_000)
		// Output frame n plays source frame (n + phase) modulo the one-second source.
		let amplitude = pow(10, -12.0 / 20)
		let offset = Int((phase * 48000).rounded())
		for frame in [6000, 30000, 80000, 110_000] {
			let source = (frame + offset) % 48000
			let expected = Float(amplitude * sin(2 * Double.pi * 660 * Double(source) / 48000))
			#expect(abs(mix.channels[0][frame] - expected) < 1e-3, "frame \(frame)")
		}
	}

	@Test("whole_speech protects the speech in video clips too")
	func spokenVideo() async throws {
		let directory = try makeMedia()
		defer { try? FileManager.default.removeItem(at: directory) }
		let project = Project(
			tracks: [Track(name: "Camera", kind: .video, clips: [
				Clip(kind: .video, file: "a.wav", start: 0, duration: 1, text: "Hello from the interview.", sourceStart: 0.5, fadeIn: 0.2)
			])],
			policy: Policy(wholeSpeech: true),
			baseURL: directory
		)
		let placement = try #require(try await MixPlan.make(project: project).placement(track: 0, clip: 0))
		#expect(placement.isProtectedNarration)
		#expect(placement.length == 2 * 48000)
		#expect(placement.sourceStart == 0)
		#expect(placement.fadeIn == 0)
		#expect(Clip(kind: .video, start: 0, text: "Hi").isNarration)
		#expect(!Clip(kind: .title, start: 0, text: "Hi").isNarration)
	}

	@Test("A silent mix report encodes its peak as null")
	func silentReportJSON() throws {
		let report = MixReport(duration: 1, sampleRate: 48000, channels: 2, clips: 0, samplePeak: -.infinity, warnings: [])
		let json = String(bytes: try JSONEncoder().encode(report), encoding: .utf8) ?? ""
		#expect(json.contains("\"sample_peak_dbfs\":null"))
		let decoded = try JSONDecoder().decode(MixReport.self, from: Data(json.utf8))
		#expect(decoded.samplePeak == -.infinity)
	}

	@Test("Looped beds repeat to fill their duration")
	func looping() async throws {
		let directory = try makeMedia()
		defer { try? FileManager.default.removeItem(at: directory) }
		let project = Project(tracks: [Track(name: "Bed", kind: .music, clips: [Clip(file: "b.wav", start: 0, duration: 2.5, loop: true)])], baseURL: directory)
		let (mix, _) = try await render(project)
		#expect(mix.frameCount == 120_000)
		#expect(rms(mix.channels[0][100_000..<110_000]) > 0.1)
	}

	@Test("Missing media is a clear error; non-audio tracks are never resolved")
	func missingMedia() async throws {
		let directory = try makeMedia()
		defer { try? FileManager.default.removeItem(at: directory) }
		let project = Project(
			tracks: [
				Track(name: "Speakers", kind: .speakerMetadata, clips: [Clip(file: "nope.png", start: 0)]),
				Track(name: "A", clips: [Clip(file: "missing.wav", start: 0)])
			],
			baseURL: directory
		)
		await #expect(throws: TimelineError.missingMedia(track: "A", clip: 0, path: directory.appendingPathComponent("missing.wav").path)) {
			_ = try await MixPlan.make(project: project)
		}
		let metadataOnly = Project(tracks: [project.tracks[0]], baseURL: directory)
		let plan = try await MixPlan.make(project: metadataOnly)
		#expect(plan.placements.isEmpty)
	}

	@Test("An ElevenLabs clip without a generated take says so")
	func unresolvedElevenLabs() async throws {
		let project = Project(tracks: [Track(name: "V", clips: [Clip(start: 0, text: "Hi", elevenLabs: ElevenLabsSource(voiceID: "abc"))])])
		await #expect(throws: TimelineError.unresolvedElevenLabsTake(track: "V", clip: 0)) {
			_ = try await MixPlan.make(project: project)
		}
	}

	@Test("A ClawdCast project.json renders as is")
	func clawdCastProject() async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let fixture = try #require(Bundle.module.url(forResource: "project", withExtension: "json", subdirectory: "Fixtures/clawdcast"))
		let projectURL = directory.appendingPathComponent("project.json")
		try FileManager.default.copyItem(at: fixture, to: projectURL)
		let audio = directory.appendingPathComponent("audio")
		try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
		// Takes are longer than the `duration` the project lists; whole_speech keeps them whole.
		try Signals.writeWAV(Signals.programme(seconds: 2.4, channels: 1), to: audio.appendingPathComponent("host_001.wav"))
		try Signals.writeWAV(Signals.programme(seconds: 1.5, channels: 1), to: audio.appendingPathComponent("host_002.wav"))
		try Signals.writeWAV(Signals.programme(seconds: 2.2, channels: 1), to: audio.appendingPathComponent("guest_001.wav"))
		try Signals.writeWAV(Signals.sine(frequency: 220, level: -20, seconds: 10), to: audio.appendingPathComponent("theme.wav"))

		let project = try Project.load(contentsOf: projectURL)
		#expect(project.wholeSpeech)
		#expect(project.tracks[0].kind == .speakerMetadata)
		let renderer = MixRenderer(project: project)
		let plan = try await renderer.plan()
		#expect(plan.placements.count == 4)
		// Guest track has reverb: two seconds of tail after the 8 s music bed.
		#expect(abs(plan.duration - 10) < 1e-9)
		#expect(plan.warnings.contains { $0.contains("\"Host\" clip 0") && $0.contains("kept whole") })
		let output = directory.appendingPathComponent("mix.wav")
		let report = try await renderer.render(plan: plan) { sampleRate, channels in
			try AudioOutput.makeSink(url: output, sampleRate: sampleRate, channelCount: channels)
		}
		#expect(report.clips == 4)
		let measured = try LoudnessMeter.measure(url: output)
		#expect(abs(measured.duration - 10) < 0.001)
		#expect(measured.integratedLoudness.isFinite)
	}
}
