import CoreMedia
import Foundation

/// A timeline document: ClawdCast's `project.json`, read as is.
///
/// The ClawdCast keys (`master`, `tracks`, `clips`, `policy`) keep their meaning.
/// Everything SwiftTimeline adds — music-bed levels, fades, chapters, cover art,
/// metadata, typed visual clips and the video layout — is an optional key, so an
/// existing ClawdCast project decodes and renders unchanged. Unknown keys are ignored.
///
/// The JSON Schema is `Schema/project.schema.json` in the repository.
public struct Project: Codable, Sendable, Equatable {
	/// Master bus settings.
	public var master: Master
	/// Tracks, mixed in order. Each track holds clips placed on the timeline.
	public var tracks: [Track]
	/// ClawdCast's production policy. The renderer honours `whole_speech`.
	public var policy: Policy?
	/// Extension: descriptive metadata written into encoded outputs.
	public var metadata: Metadata?
	/// Extension: explicit chapter markers. Clips can also start a chapter with `chapter`.
	public var chapters: [Chapter]?
	/// Extension: cover art image path (JPEG or PNG), relative to the project file.
	public var cover: String?
	/// Extension: the video frame — size, frame rate, background.
	public var video: VideoSettings?

	/// The directory relative paths are resolved against. Not part of the JSON.
	public var baseURL: URL?

	enum CodingKeys: String, CodingKey {
		case master
		case tracks
		case policy
		case metadata
		case chapters
		case cover
		case video
	}

	public init(
		master: Master = Master(),
		tracks: [Track] = [],
		policy: Policy? = nil,
		metadata: Metadata? = nil,
		chapters: [Chapter]? = nil,
		cover: String? = nil,
		video: VideoSettings? = nil,
		baseURL: URL? = nil
	) {
		self.master = master
		self.tracks = tracks
		self.policy = policy
		self.metadata = metadata
		self.chapters = chapters
		self.cover = cover
		self.video = video
		self.baseURL = baseURL
	}

	public init(from decoder: any Decoder) throws {
		let container = try decoder.container(keyedBy: CodingKeys.self)
		master = try container.decodeIfPresent(Master.self, forKey: .master) ?? Master()
		tracks = try container.decodeIfPresent([Track].self, forKey: .tracks) ?? []
		policy = try container.decodeIfPresent(Policy.self, forKey: .policy)
		metadata = try container.decodeIfPresent(Metadata.self, forKey: .metadata)
		chapters = try container.decodeIfPresent([Chapter].self, forKey: .chapters)
		cover = try container.decodeIfPresent(String.self, forKey: .cover)
		video = try container.decodeIfPresent(VideoSettings.self, forKey: .video)
		baseURL = nil
	}

	/// Reads a project file; relative paths in it resolve against its directory.
	public static func load(contentsOf url: URL) throws -> Project {
		let data: Data
		do {
			data = try Data(contentsOf: url)
		} catch {
			throw TimelineError.unreadableProject(url, underlying: error.localizedDescription)
		}
		var project: Project
		do {
			project = try JSONDecoder().decode(Project.self, from: data)
		} catch let error as DecodingError {
			throw TimelineError.invalidProject(url, reason: error.readableDescription)
		}
		project.baseURL = url.deletingLastPathComponent()
		return project
	}

	/// Resolves a path from the project: absolute, `~`-prefixed, or relative to ``baseURL``.
	public func resolve(_ path: String) -> URL {
		let expanded = (path as NSString).expandingTildeInPath
		if expanded.hasPrefix("/") {
			return URL(fileURLWithPath: expanded)
		}
		let base = baseURL ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
		return base.appendingPathComponent(expanded).standardizedFileURL
	}

	/// Whether narration is protected: never cropped, split, faded or stretched.
	public var wholeSpeech: Bool {
		policy?.wholeSpeech ?? false
	}
}

/// The master bus.
public struct Master: Codable, Sendable, Equatable {
	/// Master gain applied after summing the tracks.
	public var volume: Gain
	/// Extension: render sample rate in Hz. Defaults to 48 000.
	public var sampleRate: Int?
	/// Extension: render channel count, 1 or 2. Defaults to 2.
	public var channels: Int?

	enum CodingKeys: String, CodingKey {
		case volume
		case sampleRate = "sample_rate"
		case channels
	}

	public init(volume: Gain = .unity, sampleRate: Int? = nil, channels: Int? = nil) {
		self.volume = volume
		self.sampleRate = sampleRate
		self.channels = channels
	}

	public init(from decoder: any Decoder) throws {
		let container = try decoder.container(keyedBy: CodingKeys.self)
		volume = try container.decodeIfPresent(Gain.self, forKey: .volume) ?? .unity
		sampleRate = try container.decodeIfPresent(Int.self, forKey: .sampleRate)
		channels = try container.decodeIfPresent(Int.self, forKey: .channels)
	}
}

/// Descriptive metadata for encoded outputs (ID3, MP4 `ilst`).
public struct Metadata: Codable, Sendable, Equatable {
	public var title: String?
	public var artist: String?
	public var album: String?
	public var genre: String?
	public var year: String?
	public var comment: String?
	/// BCP 47 language of the programme (`en`, `de-AT`); tags the tracks, so
	/// players match the chapter titles to the user's language.
	public var language: String?

	public init(
		title: String? = nil,
		artist: String? = nil,
		album: String? = nil,
		genre: String? = nil,
		year: String? = nil,
		comment: String? = nil,
		language: String? = nil
	) {
		self.title = title
		self.artist = artist
		self.album = album
		self.genre = genre
		self.year = year
		self.comment = comment
		self.language = language
	}
}

/// ClawdCast's `policy` block.
///
/// Values are kept as written (ClawdCast uses booleans, but strings or objects
/// are accepted too) and read through the `Bool` accessors.
public struct Policy: Codable, Sendable, Equatable {
	public var wholeSpeechValue: JSONValue?
	public var alignmentAudioEditsValue: JSONValue?
	public var silenceRemovalValue: JSONValue?
	public var timeStretchValue: JSONValue?

	enum CodingKeys: String, CodingKey {
		case wholeSpeechValue = "whole_speech"
		case alignmentAudioEditsValue = "alignment_audio_edits"
		case silenceRemovalValue = "silence_removal"
		case timeStretchValue = "time_stretch"
	}

	public init(wholeSpeech: Bool = true, alignmentAudioEdits: Bool = false, silenceRemoval: Bool = false, timeStretch: Bool = false) {
		wholeSpeechValue = .bool(wholeSpeech)
		alignmentAudioEditsValue = .bool(alignmentAudioEdits)
		silenceRemovalValue = .bool(silenceRemoval)
		timeStretchValue = .bool(timeStretch)
	}

	/// Narration clips are rendered whole: never cropped, split, faded or stretched.
	public var wholeSpeech: Bool { wholeSpeechValue?.isEnabled ?? false }
	/// Whether alignment-driven audio edits were allowed upstream (informational).
	public var alignmentAudioEdits: Bool { alignmentAudioEditsValue?.isEnabled ?? false }
	/// Whether silence removal was allowed upstream (informational; the renderer never removes silence).
	public var silenceRemoval: Bool { silenceRemovalValue?.isEnabled ?? false }
	/// Whether time stretching was allowed upstream (informational; the renderer never stretches).
	public var timeStretch: Bool { timeStretchValue?.isEnabled ?? false }
}

/// An explicit chapter marker.
public struct Chapter: Codable, Sendable, Equatable {
	/// Chapter title.
	public var title: String
	/// Start time in seconds.
	public var start: Double
	/// Optional end time in seconds; defaults to the next chapter's start or the end of the programme.
	public var end: Double?
	/// Optional link (MP3 `WXXX`, podcast chapters `url`).
	public var url: String?
	/// Optional chapter image path.
	public var image: String?

	public init(title: String, start: Double, end: Double? = nil, url: String? = nil, image: String? = nil) {
		self.title = title
		self.start = start
		self.end = end
		self.url = url
		self.image = image
	}

	/// The start as a `CMTime`.
	public var startTime: CMTime { CMTime(seconds: start, preferredTimescale: 1000) }
}
