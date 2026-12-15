import CoreMedia
import Foundation

/// A track: an ordered lane of clips with its own gain, pan and reverb.
public struct Track: Codable, Sendable, Equatable {
	/// Display name (also the speaker name for subtitles and video).
	public var name: String
	/// What the track carries. ClawdCast tracks without `type` are audio tracks.
	public var kind: TrackKind
	/// Track gain.
	public var volume: Gain
	/// Stereo position, -1 (left) … 0 (centre) … 1 (right).
	public var pan: Double
	/// Reverb send, 0 (dry) … 1 (fully wet).
	public var reverb: Double
	/// Seconds added to the start of every clip on the track.
	public var offset: Double
	/// Extension: a fixed level in dB applied on top of `volume`, e.g. `-18` for a music bed.
	public var levelDB: Double?
	/// The clips on this track.
	public var clips: [Clip]

	enum CodingKeys: String, CodingKey {
		case name
		case kind = "type"
		case volume
		case pan
		case reverb
		case offset
		case levelDB = "level_db"
		case clips
	}

	public init(
		name: String,
		kind: TrackKind = .audio,
		volume: Gain = .unity,
		pan: Double = 0,
		reverb: Double = 0,
		offset: Double = 0,
		levelDB: Double? = nil,
		clips: [Clip] = []
	) {
		self.name = name
		self.kind = kind
		self.volume = volume
		self.pan = pan
		self.reverb = reverb
		self.offset = offset
		self.levelDB = levelDB
		self.clips = clips
	}

	public init(from decoder: any Decoder) throws {
		let container = try decoder.container(keyedBy: CodingKeys.self)
		name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
		kind = try container.decodeIfPresent(TrackKind.self, forKey: .kind) ?? .audio
		volume = try container.decodeIfPresent(Gain.self, forKey: .volume) ?? .unity
		pan = try container.decodeIfPresent(Double.self, forKey: .pan) ?? 0
		reverb = try container.decodeIfPresent(Double.self, forKey: .reverb) ?? 0
		offset = try container.decodeIfPresent(Double.self, forKey: .offset) ?? 0
		levelDB = try container.decodeIfPresent(Double.self, forKey: .levelDB)
		clips = try container.decodeIfPresent([Clip].self, forKey: .clips) ?? []
	}

	public func encode(to encoder: any Encoder) throws {
		var container = encoder.container(keyedBy: CodingKeys.self)
		try container.encode(name, forKey: .name)
		if kind != .audio {
			try container.encode(kind, forKey: .kind)
		}
		try container.encode(volume, forKey: .volume)
		try container.encode(pan, forKey: .pan)
		try container.encode(reverb, forKey: .reverb)
		try container.encode(offset, forKey: .offset)
		try container.encodeIfPresent(levelDB, forKey: .levelDB)
		try container.encode(clips, forKey: .clips)
	}

	/// The linear gain of the track: `volume` times `level_db`.
	public var linearGain: Double {
		volume.linear * Gain.decibels(levelDB ?? 0).linear
	}

	/// The track offset as a `CMTime`.
	public var offsetTime: CMTime { CMTime(seconds: offset, preferredTimescale: 48000) }
}

/// What a track carries.
///
/// Audio tracks are mixed. `speaker_metadata` describes speakers for the video
/// render and is never mixed. Visual kinds are part of the model now so the video
/// renderer can be added without changing it; the audio renderer mixes the
/// sound of `video` tracks and skips `image` and `title` tracks.
public enum TrackKind: Codable, Sendable, Hashable, RawRepresentable {
	case audio
	case speech
	case music
	case effects
	case speakerMetadata
	case video
	case image
	case title
	case other(String)

	public init(rawValue: String) {
		switch rawValue.lowercased() {
		case "audio", "": self = .audio
		case "speech", "voice", "narration", "dialogue": self = .speech
		case "music", "bed", "music_bed": self = .music
		case "effects", "sfx", "fx": self = .effects
		case "speaker_metadata": self = .speakerMetadata
		case "video": self = .video
		case "image": self = .image
		case "title", "text": self = .title
		default: self = .other(rawValue)
		}
	}

	public var rawValue: String {
		switch self {
		case .audio: return "audio"
		case .speech: return "speech"
		case .music: return "music"
		case .effects: return "effects"
		case .speakerMetadata: return "speaker_metadata"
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

	/// Whether the audio renderer mixes this track's sound.
	public var carriesAudio: Bool {
		switch self {
		case .audio, .speech, .music, .effects, .video, .other: return true
		case .speakerMetadata, .image, .title: return false
		}
	}
}
