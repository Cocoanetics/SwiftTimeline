#if ElevenLabs
import ElevenLabs
import Foundation
import Testing
import Timeline
import TimelineElevenLabs

@Suite("ElevenLabs take generation")
struct ElevenLabsResolverTests {
	private let audio = Data((0..<64).map { UInt8($0) })

	/// A `with-timestamps` response for "Hi" with `audio` as the take.
	private func server() throws -> StubServer {
		let alignment: [String: Any] = [
			"characters": ["H", "i"],
			"character_start_times_seconds": [0.0, 0.1],
			"character_end_times_seconds": [0.1, 0.2]
		]
		return try StubServer(json: ["audio_base64": audio.base64EncodedString(), "alignment": alignment, "normalized_alignment": alignment])
	}

	private func directory() throws -> URL {
		let url = FileManager.default.temporaryDirectory.appendingPathComponent("TimelineElevenLabsTests-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
		return url
	}

	private func project(_ clip: Clip, in directory: URL) -> Project {
		var project = Project(tracks: [Track(name: "Host", clips: [clip])])
		project.baseURL = directory
		return project
	}

	@Test("An existing take is used as is, without a request")
	func existingTake() async throws {
		let directory = try directory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let take = directory.appendingPathComponent("host.mp3")
		try Data("existing".utf8).write(to: take)
		let clip = Clip(file: "host.mp3", start: 0, text: "Hi", elevenLabs: ElevenLabsSource(voiceID: "voice"))
		let project = project(clip, in: directory)
		let server = try server()

		let url = try await ElevenLabsClipSourceResolver(client: server.client()).resolve(clip: clip, clipIndex: 0, track: project.tracks[0], project: project)

		#expect(url.standardizedFileURL == take.standardizedFileURL)
		#expect(server.requests.isEmpty)
		#expect(try Data(contentsOf: take) == Data("existing".utf8))
		#expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("host.mp3.alignment.json").path))
	}

	@Test("A missing take is generated into `file` with its timing next to it")
	func generatesMissingTake() async throws {
		let directory = try directory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let source = ElevenLabsSource(voiceID: "voice", modelID: "eleven_v3", settings: ["stability": .number(0.5), "use_speaker_boost": .bool(true)])
		let clip = Clip(file: "audio/host.mp3", start: 0, text: " Hi ", elevenLabs: source)
		let project = project(clip, in: directory)
		let server = try server()
		let resolver = ElevenLabsClipSourceResolver(client: server.client())

		let url = try await resolver.resolve(clip: clip, clipIndex: 0, track: project.tracks[0], project: project)

		#expect(url.lastPathComponent == "host.mp3")
		#expect(try Data(contentsOf: url) == audio)
		let request = try #require(server.requests.first)
		#expect(server.requests.count == 1)
		#expect(request.url.path == "/v1/text-to-speech/voice/with-timestamps")
		#expect(request.url.query == "output_format=mp3_44100_128")
		#expect(request.headers["xi-api-key"] == "test-key")
		#expect(request.jsonBody["text"] as? String == "Hi")
		#expect(request.jsonBody["model_id"] as? String == "eleven_v3")
		let settings = try #require(request.jsonBody["voice_settings"] as? [String: Any])
		#expect(settings["stability"] as? Double == 0.5)
		#expect(settings["use_speaker_boost"] as? Bool == true)

		// The sidecar decodes as Timeline's alignment, so subtitles follow the words.
		let sidecar = directory.appendingPathComponent("audio/host.mp3.alignment.json")
		let alignment = try JSONDecoder().decode(Timeline.Alignment.self, from: Data(contentsOf: sidecar))
		#expect(alignment.characters == ["H", "i"])
		#expect(alignment.characterEndTimes == [0.1, 0.2])
		let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: sidecar)) as? [String: Any])
		#expect(json["alignment"] != nil)

		// Resolving again uses the generated take.
		_ = try await resolver.resolve(clip: clip, clipIndex: 0, track: project.tracks[0], project: project)
		#expect(server.requests.count == 1)
	}

	@Test("A .wav take is PCM in a WAV, timing goes to the clip's own alignment file")
	func wavTake() async throws {
		let directory = try directory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let clip = Clip(file: "host.wav", start: 0, alignment: .file("timing/host.json"), elevenLabs: ElevenLabsSource(voiceID: "voice", text: "Hi"))
		let project = project(clip, in: directory)
		let server = try server()

		let url = try await ElevenLabsClipSourceResolver(client: server.client()).resolve(clip: clip, clipIndex: 0, track: project.tracks[0], project: project)

		let data = try Data(contentsOf: url)
		#expect(data.prefix(4) == Data("RIFF".utf8))
		#expect(data.suffix(audio.count) == audio)
		#expect(server.requests.first?.url.query == "output_format=pcm_24000")
		#expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("timing/host.json").path))
		#expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("host.wav.alignment.json").path))
	}

	@Test("Cancelling while a take is generated ends as cancelled, not as a failed request")
	func cancelled() async throws {
		let directory = try directory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let clip = Clip(file: "host.mp3", start: 0, text: "Hi", elevenLabs: ElevenLabsSource(voiceID: "voice"))
		let project = project(clip, in: directory)
		let server = try StubServer(json: nil)
		let take = Task {
			try await ElevenLabsClipSourceResolver(client: server.client()).resolve(clip: clip, clipIndex: 0, track: project.tracks[0], project: project)
		}
		_ = await server.arrivals.first { true }

		take.cancel()

		await #expect(throws: CancellationError.self) { try await take.value }
		#expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
	}

	@Test("Takes that cannot be generated fail before any request")
	func refusals() async throws {
		let directory = try directory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let server = try server()
		let resolver = ElevenLabsClipSourceResolver(client: server.client())
		for clip in [
			Clip(file: "host.m4a", start: 0, text: "Hi", elevenLabs: ElevenLabsSource(voiceID: "voice")),
			Clip(file: "host.mp3", start: 0, elevenLabs: ElevenLabsSource(voiceID: "voice")),
			Clip(start: 0, text: "Hi", elevenLabs: ElevenLabsSource(voiceID: "voice"))
		] {
			let project = project(clip, in: directory)
			await #expect(throws: TimelineError.self) {
				_ = try await resolver.resolve(clip: clip, clipIndex: 0, track: project.tracks[0], project: project)
			}
		}
		#expect(server.requests.isEmpty)
	}
}
#endif
