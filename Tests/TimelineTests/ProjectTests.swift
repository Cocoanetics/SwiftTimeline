import Foundation
import Testing
@testable import Timeline

@Suite("Project format")
struct ProjectTests {
	private func decode(_ json: String) throws -> Project {
		try JSONDecoder().decode(Project.self, from: Data(json.utf8))
	}

	@Test("ClawdCast keys decode with their meaning")
	func clawdCastKeys() throws {
		let project = try decode("""
		{
		  "master": {"volume": 0.9},
		  "policy": {"whole_speech": true, "alignment_audio_edits": true, "silence_removal": false, "time_stretch": "off"},
		  "tracks": [
		    {"name": "Host", "volume": 1.1, "pan": -0.3, "reverb": 0.2, "offset": 1.5,
		     "clips": [{"file": "a.wav", "start": 2, "duration": 3.5, "volume": 0.8, "text": "Hi."}]},
		    {"name": "Speakers", "type": "speaker_metadata", "clips": []}
		  ],
		  "something_new": {"ignored": true}
		}
		""")
		#expect(project.master.volume.linear == 0.9)
		#expect(project.wholeSpeech)
		#expect(project.policy?.alignmentAudioEdits == true)
		#expect(project.policy?.silenceRemoval == false)
		#expect(project.policy?.timeStretch == false)
		let host = project.tracks[0]
		#expect(host.kind == .audio)
		#expect(host.pan == -0.3)
		#expect(host.reverb == 0.2)
		#expect(host.offset == 1.5)
		#expect(host.clips[0].duration == 3.5)
		#expect(host.clips[0].volume.linear == 0.8)
		#expect(host.clips[0].isNarration)
		#expect(project.tracks[1].kind == .speakerMetadata)
		#expect(!project.tracks[1].kind.carriesAudio)
	}

	@Test("Missing keys take defaults")
	func defaults() throws {
		let project = try decode(#"{"tracks": [{"name": "A", "clips": [{"file": "a.wav"}]}]}"#)
		#expect(project.master.volume == .unity)
		#expect(!project.wholeSpeech)
		#expect(project.tracks[0].pan == 0)
		#expect(project.tracks[0].clips[0].start == 0)
		#expect(project.tracks[0].clips[0].kind == .audio)
	}

	@Test("Gains read as linear numbers or dB strings")
	func gains() throws {
		let project = try decode(#"{"master": {"volume": "-6 dB"}, "tracks": [{"name": "Bed", "type": "music", "level_db": -18, "volume": "0.5", "clips": []}]}"#)
		#expect(abs(project.master.volume.linear - 0.501187) < 1e-6)
		#expect(project.tracks[0].volume.linear == 0.5)
		#expect(abs(project.tracks[0].linearGain - 0.5 * pow(10, -18.0 / 20)) < 1e-12)
		#expect(project.tracks[0].kind == .music)
		#expect(throws: DecodingError.self) { try decode(#"{"master": {"volume": "loud"}}"#) }
	}

	@Test("Extensions: chapters, cover, metadata, fades, alignment, ElevenLabs, visual clips")
	func extensions() throws {
		let project = try decode("""
		{
		  "metadata": {"title": "Episode 1", "artist": "Cocoanetics"},
		  "cover": "cover.jpg",
		  "chapters": [{"title": "Intro", "start": 0}],
		  "tracks": [
		    {"name": "Voice", "clips": [
		      {"file": "v.wav", "start": 0, "chapter": "Part 1", "fade_in": 0.5, "in": 1.25,
		       "alignment": "v.alignment.json",
		       "elevenlabs": {"voice_id": "xyz", "model_id": "eleven_multilingual_v2", "settings": {"stability": 0.5}}},
		      {"start": 4, "alignment": {"characters": ["H", "i"], "character_start_times_seconds": [0, 0.1], "character_end_times_seconds": [0.1, 0.2]}}
		    ]},
		    {"name": "Titles", "type": "title", "clips": [{"type": "title", "start": 0, "duration": 3, "text": "Welcome"}]},
		    {"name": "Camera", "type": "video", "clips": [{"type": "video", "file": "cam.mov", "start": 0}]}
		  ]
		}
		""")
		#expect(project.metadata?.title == "Episode 1")
		#expect(project.cover == "cover.jpg")
		let clip = project.tracks[0].clips[0]
		#expect(clip.chapter == "Part 1")
		#expect(clip.fadeIn == 0.5)
		#expect(clip.sourceStart == 1.25)
		#expect(clip.alignment == .file("v.alignment.json"))
		#expect(clip.elevenLabs?.voiceID == "xyz")
		#expect(clip.elevenLabs?.settings?["stability"] == .number(0.5))
		if case .inline(let alignment) = project.tracks[0].clips[1].alignment {
			#expect(alignment.characters == ["H", "i"])
		} else {
			Issue.record("inline alignment not decoded")
		}
		#expect(project.tracks[1].kind == .title)
		#expect(!project.tracks[1].clips[0].kind.carriesAudio)
		#expect(project.tracks[2].kind == .video)
		#expect(project.tracks[2].clips[0].kind.carriesAudio)
	}

	@Test("Encoding round-trips")
	func roundTrip() throws {
		let project = try decode("""
		{"master": {"volume": 1}, "policy": {"whole_speech": true},
		 "tracks": [{"name": "A", "type": "music", "level_db": -12, "clips": [{"file": "a.wav", "start": 1, "loop": true, "volume": "-3 dB"}]}]}
		""")
		let again = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(project))
		#expect(again == project)
	}

	@Test("Paths resolve against the project file")
	func paths() throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let url = directory.appendingPathComponent("project.json")
		try Data(#"{"tracks": []}"#.utf8).write(to: url)
		let project = try Project.load(contentsOf: url)
		#expect(project.resolve("audio/a.wav").path == directory.appendingPathComponent("audio/a.wav").standardizedFileURL.path)
		#expect(project.resolve("/tmp/x.wav").path == "/tmp/x.wav")
	}

	@Test("Invalid JSON reports the path of the bad value")
	func invalid() throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let url = directory.appendingPathComponent("project.json")
		try Data(#"{"tracks": [{"name": "A", "clips": [{"start": "soon"}]}]}"#.utf8).write(to: url)
		do {
			_ = try Project.load(contentsOf: url)
			Issue.record("expected an error")
		} catch let error as TimelineError {
			#expect(error.description.contains("tracks[0].clips[0].start"))
		}
	}

	@Test("The JSON Schema in the repository parses and names the ClawdCast keys")
	func schema() throws {
		let schemaURL = URL(fileURLWithPath: #filePath)
			.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
			.appendingPathComponent("Schema/project.schema.json")
		let object = try JSONSerialization.jsonObject(with: Data(contentsOf: schemaURL)) as? [String: Any]
		let text = try String(contentsOf: schemaURL, encoding: .utf8)
		#expect(object?["$schema"] != nil)
		for key in [
			"master", "tracks", "clips", "policy", "whole_speech", "alignment_audio_edits", "silence_removal", "time_stretch", "speaker_metadata",
			"level_db", "chapters", "cover", "elevenlabs", "video", "rect", "fit", "color", "style", "background"
		] {
			#expect(text.contains("\"\(key)\""), "schema lacks \(key)")
		}
	}
}
