import Foundation

/// An output file format, chosen by file extension.
public enum AudioOutputFormat: String, Sendable, CaseIterable {
	/// RIFF WAVE, PCM 16/24-bit or 32-bit float.
	case wav
	/// AIFF, PCM 16/24-bit.
	case aiff
	/// Apple Lossless in a CAF container.
	case caf
	/// FLAC (Core Audio's encoder).
	case flac
	/// AAC in MPEG-4 (`.m4a`), with chapters and cover art.
	case m4a
	/// MP3 via LAME — provided by the `TimelineMP3` module.
	case mp3

	/// The format for a file's extension.
	public init?(url: URL) {
		switch url.pathExtension.lowercased() {
		case "wav", "wave": self = .wav
		case "aif", "aiff": self = .aiff
		case "caf": self = .caf
		case "flac": self = .flac
		case "m4a", "m4b", "mp4", "aac": self = .m4a
		case "mp3": self = .mp3
		default: return nil
		}
	}

	/// Whether the format keeps chapters and cover art.
	public var carriesMetadata: Bool {
		self == .m4a || self == .mp3
	}
}

/// Encoder options.
public struct AudioOutputOptions: Sendable, Equatable {
	/// PCM bit depth for WAV/AIFF (16, 24 or 32 = float) and the ALAC/FLAC depth hint.
	public var bitDepth: Int
	/// Lossy bitrate in bits per second; `nil` picks the format's default.
	public var bitrate: Int?

	public init(bitDepth: Int = 24, bitrate: Int? = nil) {
		self.bitDepth = bitDepth
		self.bitrate = bitrate
	}
}

/// Metadata for encoded outputs: tags, chapters, cover art.
public struct OutputMetadata: Sendable, Equatable {
	public var metadata: Metadata?
	public var chapters: [ChapterMarker]
	/// Cover image bytes (JPEG or PNG).
	public var cover: Data?

	public init(metadata: Metadata? = nil, chapters: [ChapterMarker] = [], cover: Data? = nil) {
		self.metadata = metadata
		self.chapters = chapters
		self.cover = cover
	}

	/// The project's metadata, chapters and cover.
	public init(project: Project, duration: Double) throws {
		metadata = project.metadata
		chapters = ChapterMarkers.markers(for: project, duration: duration)
		if let cover = project.cover {
			let url = project.resolve(cover)
			do {
				self.cover = try Data(contentsOf: url)
			} catch {
				throw TimelineError.unreadableProject(url, underlying: "cover art: \(error.localizedDescription)")
			}
		} else {
			cover = nil
		}
	}

	/// Whether there is nothing to write.
	public var isEmpty: Bool {
		metadata == nil && chapters.isEmpty && cover == nil
	}

	/// `image/png` or `image/jpeg`, sniffed from the cover bytes.
	public static func imageMIMEType(_ data: Data) -> String {
		data.starts(with: [0x89, 0x50, 0x4E, 0x47]) ? "image/png" : "image/jpeg"
	}
}

/// Creates file sinks for the formats the library writes itself.
public enum AudioOutput {
	/// A sink writing `url` in the format its extension names.
	///
	/// A file at `url` is always a complete one. The sink writes in a temporary place
	/// on the same volume and replaces what is at `url` in one step when it is
	/// finished. If the render is cancelled or fails (``AudioSink/cancel()``), or the
	/// sink is released unfinished, `url` stays as it was. A `url` that cannot be
	/// written is refused here, before any audio is rendered.
	///
	/// MP3 is not handled here: Apple has no MP3 encoder. Use `MP3FileWriter`
	/// from the `TimelineMP3` module.
	public static func makeSink(
		url: URL,
		sampleRate: Double,
		channelCount: Int,
		options: AudioOutputOptions = AudioOutputOptions(),
		metadata: OutputMetadata = OutputMetadata()
	) throws -> any AudioSink {
		guard let format = AudioOutputFormat(url: url) else {
			let known = "wav, aif/aiff, caf, flac, m4a, mp3"
			throw TimelineError.unsupportedOutput("Unknown output type \".\(url.pathExtension)\" (\(known))")
		}
		switch format {
		case .wav, .aiff:
			guard let sampleFormat = PCMFileWriter.SampleFormat(bitDepth: options.bitDepth) else {
				throw TimelineError.invalidArgument("Bit depth must be 16, 24 or 32 (float), not \(options.bitDepth)")
			}
			return try PCMFileWriter(
				url: url,
				container: format == .wav ? .wav : .aiff,
				format: sampleFormat,
				sampleRate: sampleRate,
				channelCount: channelCount
			)
		case .caf:
			return try AVAudioFileSink(url: url, codec: .appleLossless, sampleRate: sampleRate, channelCount: channelCount, bitDepth: options.bitDepth)
		case .flac:
			return try AVAudioFileSink(url: url, codec: .flac, sampleRate: sampleRate, channelCount: channelCount, bitDepth: options.bitDepth)
		case .m4a:
			return try MPEG4AudioSink(url: url, sampleRate: sampleRate, channelCount: channelCount, bitrate: options.bitrate, metadata: metadata)
		case .mp3:
			throw TimelineError.unsupportedOutput("MP3 is written by the TimelineMP3 module (LAME); Core Audio has no MP3 encoder")
		}
	}
}

extension AudioOutput {
	/// Refuses to write `output` when it is the same file as any of `inputs`,
	/// including through a symbolic or hard link. The library's sinks would replace
	/// the input when they finish, and a recording is often the only copy. A sink that
	/// writes in place would truncate it before it is read again (mastering reads its
	/// input twice; a mix reads its sources while writing).
	public static func checkNotOverwriting(_ output: URL, inputs: [URL]) throws {
		guard let target = fileIdentity(output) else { return }
		for input in inputs where fileIdentity(input) == target {
			throw TimelineError.invalidArgument("The output \(output.path) is the input \(input.path); write to a different file")
		}
	}

	/// Device and inode of the file a path leads to (following symbolic links), or
	/// `nil` when it does not exist.
	static func fileIdentity(_ url: URL) -> [UInt64]? {
		var info = stat()
		guard stat(url.path, &info) == 0 else { return nil }
		return [UInt64(UInt32(bitPattern: info.st_dev)), UInt64(info.st_ino)]
	}
}
