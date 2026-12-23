import Foundation
import Testing
@testable import Timeline

@Suite("Chapters and subtitles")
struct ChaptersAndSubtitlesTests {
	private let project = Project(
		tracks: [
			Track(name: "Host", offset: 1, clips: [
				Clip(file: "a.wav", start: 0, chapter: "Welcome"),
				Clip(file: "b.wav", start: 59, chapter: "Main topic")
			])
		],
		chapters: [Chapter(title: "Cold open", start: 0, url: "https://example.com")]
	)

	@Test("Explicit and clip chapters merge in time order")
	func markers() {
		let markers = ChapterMarkers.markers(for: project, duration: 120)
		#expect(markers.map(\.title) == ["Cold open", "Welcome", "Main topic"])
		#expect(markers.map(\.start) == [0, 1, 60])
		#expect(markers.map(\.end) == [1, 60, 120])
		#expect(markers[0].url == "https://example.com")
	}

	@Test("Text formats")
	func formats() throws {
		let markers = ChapterMarkers.markers(for: project, duration: 3725)
		#expect(ChapterMarkers.plainText(markers) == "00:00:00 Cold open\n00:00:01 Welcome\n00:01:00 Main topic\n")
		let metadata = ChapterMarkers.ffmetadata(markers, metadata: Metadata(title: "A=B"))
		#expect(metadata.hasPrefix(";FFMETADATA1\ntitle=A\\=B\n"))
		#expect(metadata.contains("[CHAPTER]\nTIMEBASE=1/1000\nSTART=60000\nEND=3725000\ntitle=Main topic"))
		let json = try JSONSerialization.jsonObject(with: ChapterMarkers.podcastJSON(markers)) as? [String: Any]
		#expect(json?["version"] as? String == "1.2.0")
		#expect((json?["chapters"] as? [[String: Any]])?.count == 3)
	}

	private func plan(start: Double, length: Double, sourceStart: Double = 0) -> MixPlan {
		MixPlan(
			sampleRate: 48000,
			channelCount: 2,
			placements: [MixPlan.Placement(
				trackIndex: 0,
				clipIndex: 0,
				url: URL(fileURLWithPath: "/a.wav"),
				timelineStart: Int64(start * 48000),
				length: Int64(length * 48000),
				mediaStart: 0,
				sourceStart: sourceStart,
				sourceAvailable: length,
				loopStart: sourceStart,
				loopLength: length,
				gain: 1,
				fadeIn: 0,
				fadeOut: 0,
				loops: false,
				isProtectedNarration: true
			)],
			contentFrames: Int64((start + length) * 48000),
			tailFrames: 0,
			warnings: []
		)
	}

	@Test("Without alignment the clip's time is shared out by text length")
	func proportional() throws {
		let text = "This is the first sentence of the clip and it is quite long. Short one."
		let project = Project(tracks: [Track(name: "Host", clips: [Clip(file: "a.wav", start: 10, text: text)])])
		let cues = try Subtitles.cues(project: project, plan: plan(start: 10, length: 6), options: .init(maxCharacters: 60))
		#expect(cues.count == 2)
		#expect(cues[0].start == 10)
		#expect(abs(cues[1].end - 16) < 1e-9)
		#expect(cues[0].end > 13)
		#expect(cues[0].speaker == "Host")
	}

	@Test("With alignment cues follow the words and break at pauses")
	func aligned() throws {
		// "Hi there. Bye" — "Bye" comes after a 1 s pause.
		let characters = Array("Hi there. Bye").map(String.init)
		var starts: [Double] = []
		var ends: [Double] = []
		for index in characters.indices {
			let time = index < 10 ? Double(index) * 0.1 : 2 + Double(index - 10) * 0.1
			starts.append(time)
			ends.append(time + 0.1)
		}
		let alignment = Alignment(characters: characters, characterStartTimes: starts, characterEndTimes: ends)
		let project = Project(tracks: [Track(name: "Host", clips: [Clip(file: "a.wav", start: 5, text: "Hi there. Bye", alignment: .inline(alignment))])])
		let cues = try Subtitles.cues(project: project, plan: plan(start: 5, length: 3))
		#expect(cues.map(\.text) == ["Hi there.", "Bye"])
		#expect(abs(cues[0].start - 5) < 1e-9)
		#expect(abs(cues[0].end - 5.9) < 1e-9)
		#expect(abs(cues[1].start - 7) < 1e-9)
	}

	@Test("A generated ElevenLabs take's timing sidecar times its cues")
	func generatedAlignmentSidecar() throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let clip = Clip(file: "audio/host.mp3", start: 5, text: "Hi there. Bye", elevenLabs: ElevenLabsSource(voiceID: "voice"))
		#expect(clip.alignmentSidecarPath == "audio/host.mp3.alignment.json")
		#expect(Clip(file: "audio/host.mp3", start: 0, text: "Hi").alignmentSidecarPath == nil)
		var project = Project(tracks: [Track(name: "Host", clips: [clip])])
		project.baseURL = directory

		// Without the sidecar the text is shared out by length.
		#expect(try Subtitles.cues(project: project, plan: plan(start: 5, length: 3)).count == 1)

		let characters = Array("Hi there. Bye").map(String.init)
		let starts = characters.indices.map { $0 < 10 ? Double($0) * 0.1 : 2 + Double($0 - 10) * 0.1 }
		let alignment = Alignment(characters: characters, characterStartTimes: starts, characterEndTimes: starts.map { $0 + 0.1 })
		let encoder = JSONEncoder()
		let json = try JSONSerialization.jsonObject(with: encoder.encode(alignment))
		let sidecar = directory.appendingPathComponent("audio/host.mp3.alignment.json")
		try FileManager.default.createDirectory(at: sidecar.deletingLastPathComponent(), withIntermediateDirectories: true)
		try JSONSerialization.data(withJSONObject: ["alignment": json]).write(to: sidecar)

		let cues = try Subtitles.cues(project: project, plan: plan(start: 5, length: 3))
		#expect(cues.map(\.text) == ["Hi there.", "Bye"])
		#expect(abs(cues[1].start - 7) < 1e-9)
	}

	@Test("Aligned words cut by the in-point never become cues before the clip")
	func alignedInPoint() throws {
		// "Cut" at 0–0.3 s of the take, then "Kept words." from 5.2 s; the clip plays from in=5.
		var characters: [String] = []
		var starts: [Double] = []
		var ends: [Double] = []
		func add(_ text: String, at time: Double) {
			for (index, character) in text.enumerated() {
				characters.append(String(character))
				starts.append(time + Double(index) * 0.1)
				ends.append(time + Double(index) * 0.1 + 0.1)
			}
		}
		add("Cut", at: 0)
		add(" ", at: 0.3)
		add("Kept words.", at: 5.2)
		let alignment = Alignment(characters: characters, characterStartTimes: starts, characterEndTimes: ends)
		let project = Project(tracks: [Track(name: "Host", clips: [
			Clip(file: "a.wav", start: 10, text: "Cut Kept words.", sourceStart: 5, alignment: .inline(alignment))
		])])
		let cues = try Subtitles.cues(project: project, plan: plan(start: 10, length: 3, sourceStart: 5))
		#expect(cues.map(\.text) == ["Kept words."])
		#expect(cues.allSatisfy { $0.start >= 10 })
		#expect(abs(cues[0].start - 10.2) < 1e-9)
	}

	@Test("SRT and WebVTT text")
	func srt() {
		let cues = [
			SubtitleCue(start: 0, end: 1.5, text: "One"),
			SubtitleCue(start: 3661.25, end: 3662, text: "Two\nlines")
		]
		#expect(Subtitles.srt(cues) == "1\n00:00:00,000 --> 00:00:01,500\nOne\n\n2\n01:01:01,250 --> 01:01:02,000\nTwo\nlines\n")
		#expect(Subtitles.webVTT(cues).hasPrefix("WEBVTT\n\n00:00:00.000 --> 00:00:01.500\nOne\n"))
	}

	@Test("Long cues break into two lines near the middle")
	func wrapping() {
		let wrapped = Subtitles.wrap("The quick brown fox jumps over the lazy dog again and again", lineLength: 42)
		let lines = wrapped.split(separator: "\n")
		#expect(lines.count == 2)
		#expect(lines.allSatisfy { $0.count <= 42 })
	}
}
