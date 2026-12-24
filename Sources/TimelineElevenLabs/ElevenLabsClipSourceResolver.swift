#if ElevenLabs
import ElevenLabs
import Foundation
import Timeline

/// Generates missing ElevenLabs takes with SwiftElevenLabs, then resolves clips like ``FileClipSourceResolver``.
///
/// A clip with an `elevenlabs` source whose `file` does not exist yet is spoken
/// through the `with-timestamps` endpoint. The audio is written to `file` and
/// the character timing next to it (``Clip/alignmentSidecarPath``, or the
/// clip's own `alignment` file), as `{"alignment": …}`, so subtitles follow the
/// words.
///
/// A take that already exists is used as is and never regenerated, so a render
/// with every take in place makes no request and stays deterministic. Clips
/// without an ElevenLabs source resolve exactly as with ``FileClipSourceResolver``.
public struct ElevenLabsClipSourceResolver: ClipSourceResolver {
	/// The client takes are generated with.
	public let client: ElevenLabsClient

	public init(client: ElevenLabsClient) {
		self.client = client
	}

	public func resolve(clip: Clip, clipIndex: Int, track: Track, project: Project) async throws -> URL {
		guard let source = clip.elevenLabs, let file = clip.file, !file.isEmpty else {
			return try await FileClipSourceResolver().resolve(clip: clip, clipIndex: clipIndex, track: track, project: project)
		}
		let url = project.resolve(file)
		if FileManager.default.fileExists(atPath: url.path) {
			return url
		}
		try await generate(source, clip: clip, clipIndex: clipIndex, track: track, project: project, to: url)
		return url
	}

	/// The `output_format` for a take file: MP3 for `.mp3`, 24 kHz PCM in a WAV for `.wav`.
	///
	/// 24 kHz is the highest PCM rate every subscription tier gets (`pcm_44100` needs Pro).
	static func outputFormat(for url: URL) -> OutputFormat? {
		switch url.pathExtension.lowercased() {
		case "mp3": return .mp3_44100_128
		case "wav", "wave": return .pcm_24000
		default: return nil
		}
	}

	/// The request for a clip's take; the text defaults to the clip's `text`.
	static func request(for source: ElevenLabsSource, clip: Clip, format: OutputFormat) throws -> TextToSpeechRequest {
		let text = (source.text ?? clip.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
		guard !text.isEmpty else {
			throw TimelineError.invalidArgument("the ElevenLabs take has no text to speak (set `text` on the clip or its `elevenlabs` source)")
		}
		return TextToSpeechRequest(
			text: text,
			voiceID: source.voiceID,
			model: source.modelID.map(ModelID.init(rawValue:)) ?? .multilingualV2,
			outputFormat: format,
			voiceSettings: try voiceSettings(source.settings)
		)
	}

	/// Maps the clip's `settings` to ElevenLabs voice settings.
	static func voiceSettings(_ settings: [String: JSONValue]?) throws -> VoiceSettings? {
		guard let settings, !settings.isEmpty else { return nil }
		do {
			let data = try JSONEncoder().encode(settings)
			return try JSONDecoder().decode(VoiceSettings.self, from: data)
		} catch {
			throw TimelineError.invalidArgument("elevenlabs.settings: \(error.localizedDescription)")
		}
	}

	private func generate(_ source: ElevenLabsSource, clip: Clip, clipIndex: Int, track: Track, project: Project, to url: URL) async throws {
		let location = "Track \"\(track.name)\" clip \(clipIndex)"
		guard let format = Self.outputFormat(for: url) else {
			throw TimelineError.unsupportedOutput("\(location): ElevenLabs takes are generated as .mp3 or .wav, not .\(url.pathExtension)")
		}
		let request: TextToSpeechRequest
		do {
			request = try Self.request(for: source, clip: clip, format: format)
		} catch let error as TimelineError {
			throw TimelineError.invalidArgument("\(location): \(error.description)")
		}
		let speech: SpeechAudio
		do {
			speech = try await client.textToSpeechWithTimestamps(request)
		} catch {
			// The client has an error of its own for a cancelled request.
			try Task.checkCancellation()
			throw TimelineError.readFailed(underlying: "\(location): ElevenLabs: \(error.localizedDescription)")
		}
		let audio = format.isPCM ? WAV.data(pcm: speech.audio, sampleRate: format.sampleRate ?? 24000) : speech.audio

		// The timing first and the take last: a take on disk always has its timing next to it.
		if let alignment = speech.alignment, let alignmentURL = alignmentURL(for: clip, project: project) {
			try write(Self.alignmentData(alignment, normalized: speech.normalizedAlignment), to: alignmentURL)
		}
		try write(audio, to: url)
	}

	/// Where the timing goes: the clip's `alignment` file, else the sidecar. Inline alignments stay as they are.
	private func alignmentURL(for clip: Clip, project: Project) -> URL? {
		switch clip.alignment {
		case .file(let path): return project.resolve(path)
		case .inline: return nil
		case nil: return clip.alignmentSidecarPath.map(project.resolve)
		}
	}

	/// The timing as ElevenLabs returns it, `{"alignment": …, "normalized_alignment": …}`, with sorted keys.
	static func alignmentData(_ alignment: ElevenLabs.Alignment, normalized: ElevenLabs.Alignment?) throws -> Data {
		struct Response: Encodable {
			let alignment: ElevenLabs.Alignment
			let normalizedAlignment: ElevenLabs.Alignment?

			enum CodingKeys: String, CodingKey {
				case alignment
				case normalizedAlignment = "normalized_alignment"
			}
		}
		let encoder = JSONEncoder()
		encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
		return try encoder.encode(Response(alignment: alignment, normalizedAlignment: normalized))
	}

	private func write(_ data: Data, to url: URL) throws {
		do {
			try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
			try data.write(to: url, options: .atomic)
		} catch {
			throw TimelineError.writeFailed(url, underlying: error.localizedDescription)
		}
	}
}
#endif
