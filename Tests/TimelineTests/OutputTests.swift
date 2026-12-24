import AVFoundation
import Foundation
import Testing
@testable import Timeline

@Suite("Output formats")
struct OutputTests {
	private let signal = Signals.sine(frequency: 440, level: -6, seconds: 3)

	private func write(_ name: String, in directory: URL, metadata: OutputMetadata = OutputMetadata(), options: AudioOutputOptions = AudioOutputOptions()) async throws -> URL {
		let url = directory.appendingPathComponent(name)
		let sink = try AudioOutput.makeSink(url: url, sampleRate: 48000, channelCount: 2, options: options, metadata: metadata)
		try sink.write(signal)
		try await sink.finish()
		return url
	}

	@Test("WAV and AIFF 24-bit round-trip within one LSB", arguments: ["out.wav", "out.aiff"])
	func pcmRoundTrip(name: String) async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let url = try await write(name, in: directory)
		let read = try AudioFileReader(url: url).readAll()
		#expect(read.frameCount == signal.frameCount)
		let lsb: Float = 1 / 8_388_608
		for index in stride(from: 0, to: signal.frameCount, by: 997) {
			#expect(abs(read.channels[1][index] - signal.channels[1][index]) <= lsb)
		}
	}

	@Test("16-bit output is dithered, deterministically")
	func dither16() async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let one = try await write("a.wav", in: directory, options: AudioOutputOptions(bitDepth: 16))
		let two = try await write("b.wav", in: directory, options: AudioOutputOptions(bitDepth: 16))
		#expect(try Data(contentsOf: one) == Data(contentsOf: two))
		#expect(try AudioFileReader(url: one).frameCount == Int64(signal.frameCount))
	}

	@Test("AIFF sample rate is an 80-bit extended float")
	func extended() {
		#expect(PCMFileWriter.extended80(48000) == [0x40, 0x0E, 0xBB, 0x80, 0, 0, 0, 0, 0, 0])
		#expect(PCMFileWriter.extended80(44100) == [0x40, 0x0E, 0xAC, 0x44, 0, 0, 0, 0, 0, 0])
	}

	@Test("Apple Lossless in CAF is lossless at 24 bits")
	func alac() async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let url = try await write("out.caf", in: directory)
		let file = try AVAudioFile(forReading: url)
		#expect(file.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatAppleLossless)
		let read = try AudioFileReader(url: url).readAll()
		#expect(read.frameCount == signal.frameCount)
		#expect(abs(read.channels[0][12345] - signal.channels[0][12345]) <= 1 / 8_388_608)
	}

	@Test("FLAC through Core Audio")
	func flac() async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let url = try await write("out.flac", in: directory)
		let read = try AudioFileReader(url: url).readAll()
		#expect(read.frameCount == signal.frameCount)
		#expect(abs(read.channels[0][12345] - signal.channels[0][12345]) <= 1 / 8_388_608)
	}

	@Test("AAC .m4a carries chapters, cover and tags")
	func m4a() async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		// A 1×1 PNG.
		let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")!
		let metadata = OutputMetadata(
			metadata: Metadata(title: "Episode", artist: "Host", language: "en"),
			chapters: [
				ChapterMarker(title: "One", start: 0, end: 1),
				ChapterMarker(title: "Zwei – zwo", start: 1, end: 3)
			],
			cover: png
		)
		let url = try await write("out.m4a", in: directory, metadata: metadata)
		let asset = AVURLAsset(url: url)
		let duration = try await asset.load(.duration).seconds
		#expect(abs(duration - 3) < 0.1)
		let groups = try await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: ["en"])
		#expect(groups.count == 2)
		if groups.count == 2 {
			let title = try await groups[1].items.first?.load(.stringValue)
			#expect(title == "Zwei – zwo")
			#expect(abs(groups[1].timeRange.start.seconds - 1) < 0.01)
		}
		let items = try await asset.load(.metadata)
		var identifiers: [AVMetadataIdentifier] = []
		for item in items {
			if let identifier = item.identifier { identifiers.append(identifier) }
		}
		#expect(identifiers.contains(.iTunesMetadataCoverArt))
		#expect(identifiers.contains(.iTunesMetadataSongName))
	}

	@Test("Chapters far apart do not stall the AAC writer")
	func sparseChapters() async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let url = directory.appendingPathComponent("long.m4a")
		let metadata = OutputMetadata(chapters: [
			ChapterMarker(title: "A", start: 1, end: 12),
			ChapterMarker(title: "B", start: 12, end: 23),
			ChapterMarker(title: "C", start: 23, end: 30)
		])
		let sink = try AudioOutput.makeSink(url: url, sampleRate: 48000, channelCount: 2, metadata: metadata)
		// Chunks of the size the mastering pass writes.
		let audio = Signals.sine(frequency: 440, level: -12, seconds: 30)
		var start = 0
		while start < audio.frameCount {
			let end = min(start + 65536, audio.frameCount)
			try sink.write(AudioChunk(channels: audio.channels.map { Array($0[start..<end]) }))
			start = end
		}
		try await sink.finish()
		let asset = AVURLAsset(url: url)
		let locales = try await asset.load(.availableChapterLocales)
		let locale = try #require(locales.first)
		let groups = try await asset.loadChapterMetadataGroups(withTitleLocale: locale, containingItemsWithCommonKeys: [])
		#expect(groups.count == 3)
		#expect(abs(try await asset.load(.duration).seconds - 30) < 0.1)
	}

	@Test("Cancelling a sink removes its unfinished file; a finished one stays", arguments: ["out.wav", "out.aiff", "out.caf", "out.flac", "out.m4a"])
	func cancelled(name: String) async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let url = directory.appendingPathComponent(name)
		let unfinished = try AudioOutput.makeSink(url: url, sampleRate: 48000, channelCount: 2)
		try unfinished.write(signal)
		#expect(FileManager.default.fileExists(atPath: url.path))
		await unfinished.cancel()
		#expect(!FileManager.default.fileExists(atPath: url.path))

		let finished = try AudioOutput.makeSink(url: url, sampleRate: 48000, channelCount: 2)
		try finished.write(signal)
		try await finished.finish()
		await finished.cancel()
		#expect(try AudioFileReader(url: url).readAll().frameCount >= signal.frameCount)
	}

	@Test("An .m4a that cannot be created fails with the reason, with or without audio")
	func m4aRefused() async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let url = directory.appendingPathComponent("missing/out.m4a")
		let written = try AudioOutput.makeSink(url: url, sampleRate: 48000, channelCount: 2)
		#expect(throws: TimelineError.self) { try written.write(signal) }
		let empty = try AudioOutput.makeSink(url: url, sampleRate: 48000, channelCount: 2)
		await #expect(throws: TimelineError.self) { try await empty.finish() }
	}

	@Test("An output that is the input — directly, by symlink or by hard link — is refused")
	func aliasing() throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let input = try Signals.writeWAV(Signals.sine(level: -20, seconds: 0.1), to: directory.appendingPathComponent("in.wav"))
		let symlink = directory.appendingPathComponent("link.wav")
		let hardLink = directory.appendingPathComponent("hard.wav")
		try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: input)
		try FileManager.default.linkItem(at: input, to: hardLink)
		for output in [input, symlink, hardLink, directory.appendingPathComponent("./in.wav")] {
			#expect(throws: TimelineError.self) { try AudioOutput.checkNotOverwriting(output, inputs: [input]) }
		}
		try AudioOutput.checkNotOverwriting(directory.appendingPathComponent("new.wav"), inputs: [input])
		let other = try Signals.writeWAV(Signals.sine(level: -20, seconds: 0.1), to: directory.appendingPathComponent("other.wav"))
		try AudioOutput.checkNotOverwriting(other, inputs: [input])
	}

	@Test("Unknown extensions and MP3 without TimelineMP3 are refused")
	func refused() {
		#expect(throws: TimelineError.self) {
			_ = try AudioOutput.makeSink(url: URL(fileURLWithPath: "/tmp/x.ogg"), sampleRate: 48000, channelCount: 2)
		}
		#expect(throws: TimelineError.self) {
			_ = try AudioOutput.makeSink(url: URL(fileURLWithPath: "/tmp/x.mp3"), sampleRate: 48000, channelCount: 2)
		}
	}
}
