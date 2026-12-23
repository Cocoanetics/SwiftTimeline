import CoreMedia
import Foundation

/// A clip: a piece of media placed on a track.
///
/// ClawdCast clips carry `file`, `start`, `duration`, `volume` and `text`. The
/// other keys are SwiftTimeline extensions.
public struct Clip: Codable, Sendable, Equatable {
	/// What the clip is. Defaults to ``ClipKind/audio``.
	public var kind: ClipKind
	/// Media file path, relative to the project file. On a `speaker_metadata`
	/// track, the speaker's avatar image.
	public var file: String?
	/// Position on the timeline in seconds (before the track `offset`).
	public var start: Double
	/// Length on the timeline in seconds. Narration under `whole_speech` ignores it and plays whole.
	public var duration: Double?
	/// Clip gain.
	public var volume: Gain
	/// The spoken text (subtitles); for a title clip, the text shown; on a
	/// `speaker_metadata` track, the speaker's name.
	public var text: String?
	/// Extension: seconds into the source where the clip begins (source in-point).
	public var sourceStart: Double?
	/// Extension: fade-in length in seconds. Never applied to protected narration.
	public var fadeIn: Double?
	/// Extension: fade-out length in seconds. Never applied to protected narration.
	public var fadeOut: Double?
	/// Extension: repeat the source to fill `duration` (music beds).
	public var loop: Bool?
	/// Extension: a chapter that starts with this clip.
	public var chapter: String?
	/// Extension: speaker name for subtitles and the video's volume bars; defaults
	/// to the track name. On a `speaker_metadata` clip, the speaker whose audio
	/// drives the bar, when it differs from the name in `text`.
	public var speaker: String?
	/// Extension: word timing for subtitles, a path to a JSON file or the alignment inline.
	public var alignment: AlignmentSource?
	/// Extension: an ElevenLabs take this clip's audio is generated from.
	public var elevenLabs: ElevenLabsSource?
	/// Extension (video): where an image, title or video clip — or a speaker's
	/// card on a `speaker_metadata` track — sits in the frame.
	public var rect: FrameRect?
	/// Extension (video): how an image or video fills its `rect`. Default: `cover`.
	public var fit: ContentFit?
	/// Extension (video): a speaker's colour, for the volume bar, the ring around
	/// the avatar and the name plate.
	public var color: RGBAColor?
	/// Extension (video): the text style of a title, or of a speaker's name plate.
	public var style: TextStyle?

	enum CodingKeys: String, CodingKey {
		case kind = "type"
		case file
		case start
		case duration
		case volume
		case text
		case sourceStart = "in"
		case fadeIn = "fade_in"
		case fadeOut = "fade_out"
		case loop
		case chapter
		case speaker
		case alignment
		case elevenLabs = "elevenlabs"
		case rect
		case fit
		case color
		case style
	}

	public init(
		kind: ClipKind = .audio,
		file: String? = nil,
		start: Double,
		duration: Double? = nil,
		volume: Gain = .unity,
		text: String? = nil,
		sourceStart: Double? = nil,
		fadeIn: Double? = nil,
		fadeOut: Double? = nil,
		loop: Bool? = nil,
		chapter: String? = nil,
		speaker: String? = nil,
		alignment: AlignmentSource? = nil,
		elevenLabs: ElevenLabsSource? = nil,
		rect: FrameRect? = nil,
		fit: ContentFit? = nil,
		color: RGBAColor? = nil,
		style: TextStyle? = nil
	) {
		self.kind = kind
		self.file = file
		self.start = start
		self.duration = duration
		self.volume = volume
		self.text = text
		self.sourceStart = sourceStart
		self.fadeIn = fadeIn
		self.fadeOut = fadeOut
		self.loop = loop
		self.chapter = chapter
		self.speaker = speaker
		self.alignment = alignment
		self.elevenLabs = elevenLabs
		self.rect = rect
		self.fit = fit
		self.color = color
		self.style = style
	}

	public init(from decoder: any Decoder) throws {
		let container = try decoder.container(keyedBy: CodingKeys.self)
		kind = try container.decodeIfPresent(ClipKind.self, forKey: .kind) ?? .audio
		file = try container.decodeIfPresent(String.self, forKey: .file)
		start = try container.decodeIfPresent(Double.self, forKey: .start) ?? 0
		duration = try container.decodeIfPresent(Double.self, forKey: .duration)
		volume = try container.decodeIfPresent(Gain.self, forKey: .volume) ?? .unity
		text = try container.decodeIfPresent(String.self, forKey: .text)
		sourceStart = try container.decodeIfPresent(Double.self, forKey: .sourceStart)
		fadeIn = try container.decodeIfPresent(Double.self, forKey: .fadeIn)
		fadeOut = try container.decodeIfPresent(Double.self, forKey: .fadeOut)
		loop = try container.decodeIfPresent(Bool.self, forKey: .loop)
		chapter = try container.decodeIfPresent(String.self, forKey: .chapter)
		speaker = try container.decodeIfPresent(String.self, forKey: .speaker)
		alignment = try container.decodeIfPresent(AlignmentSource.self, forKey: .alignment)
		elevenLabs = try container.decodeIfPresent(ElevenLabsSource.self, forKey: .elevenLabs)
		rect = try container.decodeIfPresent(FrameRect.self, forKey: .rect)
		fit = try container.decodeIfPresent(ContentFit.self, forKey: .fit)
		color = try container.decodeIfPresent(RGBAColor.self, forKey: .color)
		style = try container.decodeIfPresent(TextStyle.self, forKey: .style)
	}

	public func encode(to encoder: any Encoder) throws {
		var container = encoder.container(keyedBy: CodingKeys.self)
		if kind != .audio {
			try container.encode(kind, forKey: .kind)
		}
		try container.encodeIfPresent(file, forKey: .file)
		try container.encode(start, forKey: .start)
		try container.encodeIfPresent(duration, forKey: .duration)
		try container.encode(volume, forKey: .volume)
		try container.encodeIfPresent(text, forKey: .text)
		try container.encodeIfPresent(sourceStart, forKey: .sourceStart)
		try container.encodeIfPresent(fadeIn, forKey: .fadeIn)
		try container.encodeIfPresent(fadeOut, forKey: .fadeOut)
		try container.encodeIfPresent(loop, forKey: .loop)
		try container.encodeIfPresent(chapter, forKey: .chapter)
		try container.encodeIfPresent(speaker, forKey: .speaker)
		try container.encodeIfPresent(alignment, forKey: .alignment)
		try container.encodeIfPresent(elevenLabs, forKey: .elevenLabs)
		try container.encodeIfPresent(rect, forKey: .rect)
		try container.encodeIfPresent(fit, forKey: .fit)
		try container.encodeIfPresent(color, forKey: .color)
		try container.encodeIfPresent(style, forKey: .style)
	}

	/// Whether this clip is narration: it carries sound (audio, or a video's
	/// soundtrack) with spoken `text`, or an ElevenLabs take.
	///
	/// Under `whole_speech`, narration is never cropped, split, faded or stretched.
	public var isNarration: Bool {
		guard kind.carriesAudio else { return false }
		if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
			return true
		}
		return elevenLabs != nil
	}

	/// Where a generated ElevenLabs take's timing is kept: `file` with
	/// `.alignment.json` appended (`audio/host_003.mp3.alignment.json`), so takes
	/// that differ only in extension keep their own timing.
	///
	/// `nil` unless the clip has an ElevenLabs source and a `file`. Subtitles use
	/// this file when the clip has no `alignment` of its own and the file exists.
	public var alignmentSidecarPath: String? {
		guard elevenLabs != nil, let file, !file.isEmpty else { return nil }
		return file + ".alignment.json"
	}

	/// The clip start as a `CMTime` (without the track offset).
	public var startTime: CMTime { CMTime(seconds: start, preferredTimescale: 48000) }
}

/// What a clip is.
///
/// The audio renderer mixes audio clips and the sound of video clips, and skips
/// image and title clips. The video renderer draws image, title and video clips.
public enum ClipKind: Codable, Sendable, Hashable, RawRepresentable {
	case audio
	case video
	case image
	case title
	case other(String)

	public init(rawValue: String) {
		switch rawValue.lowercased() {
		case "audio", "": self = .audio
		case "video": self = .video
		case "image": self = .image
		case "title", "text": self = .title
		default: self = .other(rawValue)
		}
	}

	public var rawValue: String {
		switch self {
		case .audio: return "audio"
		case .video: return "video"
		case .image: return "image"
		case .title: return "title"
		case .other(let value): return value
		}
	}

	public init(from decoder: any Decoder) throws {
		self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
	}

	public func encode(to encoder: any Encoder) throws {
		var container = encoder.singleValueContainer()
		try container.encode(rawValue)
	}

	/// Whether the audio renderer mixes this clip's sound.
	public var carriesAudio: Bool {
		switch self {
		case .audio, .video: return true
		case .image, .title, .other: return false
		}
	}
}

/// Where a clip's word timing comes from.
public enum AlignmentSource: Codable, Sendable, Equatable {
	/// A JSON file with an ElevenLabs-style alignment, relative to the project.
	case file(String)
	/// The alignment inline.
	case inline(Alignment)

	public init(from decoder: any Decoder) throws {
		let container = try decoder.singleValueContainer()
		if let path = try? container.decode(String.self) {
			self = .file(path)
		} else {
			self = .inline(try container.decode(Alignment.self))
		}
	}

	public func encode(to encoder: any Encoder) throws {
		var container = encoder.singleValueContainer()
		switch self {
		case .file(let path): try container.encode(path)
		case .inline(let alignment): try container.encode(alignment)
		}
	}
}

/// Character timing in ElevenLabs' `with-timestamps` format.
///
/// Accepted both bare and wrapped in `{"alignment": …}` (or `normalized_alignment`),
/// as ElevenLabs returns it.
public struct Alignment: Codable, Sendable, Equatable {
	public var characters: [String]
	public var characterStartTimes: [Double]
	public var characterEndTimes: [Double]

	enum CodingKeys: String, CodingKey {
		case characters
		case characterStartTimes = "character_start_times_seconds"
		case characterEndTimes = "character_end_times_seconds"
	}

	enum WrapperKeys: String, CodingKey {
		case alignment
		case normalizedAlignment = "normalized_alignment"
	}

	public init(characters: [String], characterStartTimes: [Double], characterEndTimes: [Double]) {
		self.characters = characters
		self.characterStartTimes = characterStartTimes
		self.characterEndTimes = characterEndTimes
	}

	public init(from decoder: any Decoder) throws {
		let wrapper = try decoder.container(keyedBy: WrapperKeys.self)
		let container: KeyedDecodingContainer<CodingKeys>
		if wrapper.contains(.alignment) {
			container = try wrapper.nestedContainer(keyedBy: CodingKeys.self, forKey: .alignment)
		} else if wrapper.contains(.normalizedAlignment) {
			container = try wrapper.nestedContainer(keyedBy: CodingKeys.self, forKey: .normalizedAlignment)
		} else {
			container = try decoder.container(keyedBy: CodingKeys.self)
		}
		characters = try container.decode([String].self, forKey: .characters)
		characterStartTimes = try container.decode([Double].self, forKey: .characterStartTimes)
		characterEndTimes = try container.decode([Double].self, forKey: .characterEndTimes)
	}

	public func encode(to encoder: any Encoder) throws {
		var container = encoder.container(keyedBy: CodingKeys.self)
		try container.encode(characters, forKey: .characters)
		try container.encode(characterStartTimes, forKey: .characterStartTimes)
		try container.encode(characterEndTimes, forKey: .characterEndTimes)
	}
}

/// An ElevenLabs take a clip's audio is generated from.
///
/// The library does not call ElevenLabs itself: a ``ClipSourceResolver`` (for
/// example `ElevenLabsClipSourceResolver` in TimelineElevenLabs) turns this into
/// a file. When `file` is set and exists, the cached take is used as is.
public struct ElevenLabsSource: Codable, Sendable, Equatable {
	/// The ElevenLabs voice ID.
	public var voiceID: String
	/// The model, for example `eleven_multilingual_v2`.
	public var modelID: String?
	/// The text to speak; defaults to the clip's `text`.
	public var text: String?
	/// Voice settings passed through to ElevenLabs as is.
	public var settings: [String: JSONValue]?

	enum CodingKeys: String, CodingKey {
		case voiceID = "voice_id"
		case modelID = "model_id"
		case text
		case settings
	}

	public init(voiceID: String, modelID: String? = nil, text: String? = nil, settings: [String: JSONValue]? = nil) {
		self.voiceID = voiceID
		self.modelID = modelID
		self.text = text
		self.settings = settings
	}
}
