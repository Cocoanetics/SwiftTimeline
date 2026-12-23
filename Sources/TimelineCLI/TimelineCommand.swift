import ArgumentParser
import Foundation
import Timeline
import TimelineMP3

@main
struct TimelineCommand: AsyncParsableCommand {
	static let configuration = CommandConfiguration(
		commandName: "timeline",
		abstract: "Render, measure and master audio, and render video, from a JSON timeline (ClawdCast project.json).",
		version: timelineVersion,
		subcommands: [
			MixCommand.self,
			MeasureCommand.self,
			MasterCommand.self,
			RenderCommand.self,
			ChaptersCommand.self,
			SubtitlesCommand.self
		]
	)
}

/// Encoder options shared by `mix` and `master`.
struct EncodingOptions: ParsableArguments {
	@Option(name: .long, help: "PCM bit depth for WAV/AIFF: 16, 24 or 32 (float).")
	var bitDepth: Int = 24

	@Option(name: .long, help: "AAC bitrate in kbps for .m4a (default 160 stereo / 96 mono).")
	var bitrate: Int?

	@Option(name: .long, help: "MP3 preset: store (192 kbps CBR stereo) or web (96 kbps CBR mono).")
	var mp3: MP3PresetName = .store

	@Option(name: .long, help: "MP3 bitrate in kbps, overriding the preset's.")
	var mp3Bitrate: Int?

	enum MP3PresetName: String, ExpressibleByArgument, CaseIterable {
		case store
		case web
	}

	var mp3Preset: MP3FileWriter.Preset {
		let base: MP3FileWriter.Preset = mp3 == .store ? .store : .web
		if let mp3Bitrate {
			return .custom(bitrate: mp3Bitrate, mono: base.isMono)
		}
		return base
	}

	/// A sink for `url`, MP3 included.
	func makeSink(url: URL, sampleRate: Double, channelCount: Int, metadata: OutputMetadata) throws -> any AudioSink {
		if AudioOutputFormat(url: url) == .mp3 {
			return try MP3FileWriter(url: url, sampleRate: sampleRate, channelCount: channelCount, preset: mp3Preset, metadata: metadata)
		}
		let options = AudioOutputOptions(bitDepth: bitDepth, bitrate: bitrate.map { $0 * 1000 })
		return try AudioOutput.makeSink(url: url, sampleRate: sampleRate, channelCount: channelCount, options: options, metadata: metadata)
	}
}

/// Prints a value as pretty, key-sorted JSON.
func printJSON(_ value: some Encodable) throws {
	let encoder = JSONEncoder()
	encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
	let data = try encoder.encode(value)
	print(String(bytes: data, encoding: .utf8) ?? "")
}

/// Writes text to a file, or to standard output when no path is given.
func emit(_ text: String, to path: String?) throws {
	if let path {
		try text.write(to: URL(fileURLWithPath: path), atomically: true, encoding: .utf8)
	} else {
		FileHandle.standardOutput.write(Data(text.utf8))
	}
}

func warn(_ message: String) {
	FileHandle.standardError.write(Data("warning: \(message)\n".utf8))
}

func formatted(_ value: Double, _ unit: String) -> String {
	value.isFinite ? String(format: "%.1f %@", value, unit) : "-inf \(unit)"
}
