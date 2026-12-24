import AVFoundation
import Foundation
import Testing
import Timeline
@testable import TimelineMP3

@Suite("MP3 and ID3")
struct MP3Tests {
	private let metadata = OutputMetadata(
		metadata: Metadata(title: "Folge 1 – Café", artist: "Host", comment: "Notes"),
		chapters: [
			ChapterMarker(title: "Intro", start: 0, end: 1.5, url: "https://example.com/intro"),
			ChapterMarker(title: "Main", start: 1.5, end: 3)
		],
		cover: Data([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3])
	)

	/// Finds a frame by ID in a tag body (top level only).
	private func frames(in tag: [UInt8]) -> [(id: String, body: [UInt8])] {
		var result: [(String, [UInt8])] = []
		var offset = 10
		while offset + 10 <= tag.count {
			let id = String(bytes: tag[offset..<offset + 4], encoding: .utf8) ?? ""
			let size = Int(tag[offset + 4]) << 24 | Int(tag[offset + 5]) << 16 | Int(tag[offset + 6]) << 8 | Int(tag[offset + 7])
			result.append((id, Array(tag[offset + 10..<offset + 10 + size])))
			offset += 10 + size
		}
		return result
	}

	@Test("ID3v2.3 header, text frames and cover")
	func header() {
		let tag = ID3Tag.make(metadata)
		#expect(Array(tag[0..<5]) == Array("ID3".utf8) + [3, 0])
		let size = Int(tag[6]) << 21 | Int(tag[7]) << 14 | Int(tag[8]) << 7 | Int(tag[9])
		#expect(size == tag.count - 10)
		let found = frames(in: tag)
		#expect(found.map(\.id) == ["TIT2", "TPE1", "COMM", "APIC", "CTOC", "CHAP", "CHAP"])
		// Non-Latin-1 title ("–") is UTF-16 with BOM; plain ASCII stays ISO-8859-1.
		#expect(Array(found[0].body.prefix(3)) == [1, 0xFF, 0xFE])
		#expect(found[1].body == [0] + Array("Host".utf8))
		#expect(Array(found[3].body.prefix(12)) == [0] + Array("image/jpeg".utf8) + [0])
	}

	@Test("Chapters as CTOC + CHAP with millisecond times")
	func chapters() {
		let found = frames(in: ID3Tag.make(metadata))
		let toc = found[4].body
		#expect(Array(toc.prefix(6)) == Array("toc".utf8) + [0, 0x03, 2])
		let chapter = found[6].body
		#expect(Array(chapter.prefix(5)) == Array("chp1".utf8) + [0])
		#expect(Array(chapter[5..<13]) == [0, 0, 0x05, 0xDC, 0, 0, 0x0B, 0xB8])
		#expect(String(bytes: chapter[21..<25], encoding: .utf8) == "TIT2")
		let intro = found[5].body
		#expect(String(bytes: intro, encoding: .isoLatin1)?.contains("WXXX") == true)
	}

	@Test("More than two channels are refused before a file is created")
	func surroundRefused() {
		let url = FileManager.default.temporaryDirectory.appendingPathComponent("SwiftTimelineMP3-\(UUID().uuidString).mp3")
		#expect(throws: TimelineError.self) {
			_ = try MP3FileWriter(url: url, sampleRate: 48000, channelCount: 6)
		}
		#expect(!FileManager.default.fileExists(atPath: url.path))
	}

	@Test("Syncsafe sizes use seven bits per byte")
	func syncsafe() {
		#expect(ID3Tag.syncsafe(0x0FFF_FFFF) == [0x7F, 0x7F, 0x7F, 0x7F])
		#expect(ID3Tag.syncsafe(257) == [0, 0, 2, 1])
	}

	@Test("Encodes store (192k stereo) and web (96k mono) MP3s when LAME is installed",
	      .enabled(if: MP3FileWriter.isAvailable, "LAME (libmp3lame) is not installed"),
	      arguments: [MP3FileWriter.Preset.store, MP3FileWriter.Preset.web])
	func encode(preset: MP3FileWriter.Preset) async throws {
		let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SwiftTimelineMP3-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: directory) }
		let url = directory.appendingPathComponent("out.mp3")
		let writer = try MP3FileWriter(url: url, sampleRate: 48000, channelCount: 2, preset: preset, metadata: metadata)
		var samples = [Float](repeating: 0, count: 3 * 48000)
		for index in samples.indices {
			samples[index] = Float(0.25 * sin(2 * Double.pi * 440 * Double(index) / 48000))
		}
		try writer.write(AudioChunk(channels: [samples, samples]))
		try await writer.finish()

		let bytes = try Data(contentsOf: url)
		#expect(bytes.starts(with: Array("ID3".utf8)))
		let file = try AVAudioFile(forReading: url)
		#expect(Int(file.fileFormat.channelCount) == (preset.isMono ? 1 : 2))
		#expect(abs(Double(file.length) / file.fileFormat.sampleRate - 3) < 0.1)
		// CBR: the audio payload is close to bitrate × duration.
		let expectedBytes = Double(preset.bitrate) * 1000 / 8 * 3
		#expect(abs(Double(bytes.count - ID3Tag.make(metadata).count) - expectedBytes) < expectedBytes * 0.1)
	}

	/// How a writer ends without finishing its file.
	enum Ending: CaseIterable {
		case cancelled, released, finishedInCancelledTask
	}

	@Test("An unfinished MP3 leaves the file that is there and nothing else",
	      .enabled(if: MP3FileWriter.isAvailable, "LAME (libmp3lame) is not installed"),
	      arguments: Ending.allCases)
	func unfinished(ending: Ending) async throws {
		let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SwiftTimelineMP3-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: directory) }
		let url = directory.appendingPathComponent("out.mp3")
		let previous = Data("the previous episode".utf8)
		try previous.write(to: url)
		let render = Task {
			let writer = try MP3FileWriter(url: url, sampleRate: 48000, channelCount: 2)
			try writer.write(AudioChunk(channelCount: 2, frameCount: 48000))
			let pending = writer.pending.url
			#expect(FileManager.default.fileExists(atPath: pending.path))
			switch ending {
			case .cancelled:
				await writer.cancel()
			case .released:
				break
			case .finishedInCancelledTask:
				withUnsafeCurrentTask { $0?.cancel() }
				await #expect(throws: CancellationError.self) { try await writer.finish() }
			}
			return pending
		}
		let pending = try await render.value
		#expect(try Data(contentsOf: url) == previous)
		#expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["out.mp3"])
		#expect(!FileManager.default.fileExists(atPath: pending.deletingLastPathComponent().path))
	}

	@Test("A finished MP3 replaces the file that is there, and stays if the writer is cancelled then",
	      .enabled(if: MP3FileWriter.isAvailable, "LAME (libmp3lame) is not installed"))
	func finished() async throws {
		let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SwiftTimelineMP3-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: directory) }
		let url = directory.appendingPathComponent("out.mp3")
		let previous = Data("the previous episode".utf8)
		try previous.write(to: url)
		let writer = try MP3FileWriter(url: url, sampleRate: 48000, channelCount: 2)
		try writer.write(AudioChunk(channelCount: 2, frameCount: 48000))
		#expect(try Data(contentsOf: url) == previous)
		try await writer.finish()
		await writer.cancel()
		#expect(try AVAudioFile(forReading: url).length >= 48000)
		#expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["out.mp3"])
	}
}
