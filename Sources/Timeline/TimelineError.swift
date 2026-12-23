import Foundation

/// Errors thrown by SwiftTimeline.
public enum TimelineError: Error, LocalizedError, Equatable {
	case unreadableProject(URL, underlying: String)
	case invalidProject(URL, reason: String)
	case missingMedia(track: String, clip: Int, path: String)
	case missingFile(track: String, clip: Int)
	case unresolvedElevenLabsTake(track: String, clip: Int)
	case noAudio(URL)
	case unreadableAudio(URL, underlying: String)
	case unreadableImage(URL, underlying: String)
	case readFailed(underlying: String)
	case unsupportedOutput(String)
	case writeFailed(URL, underlying: String)
	case encoderUnavailable(String)
	case invalidArgument(String)

	public var errorDescription: String? {
		switch self {
		case .unreadableProject(let url, let underlying):
			return "Cannot read project \(url.path): \(underlying)"
		case .invalidProject(let url, let reason):
			return "Invalid project \(url.path): \(reason)"
		case .missingMedia(let track, let clip, let path):
			return "Track \"\(track)\" clip \(clip): media file not found: \(path)"
		case .missingFile(let track, let clip):
			return "Track \"\(track)\" clip \(clip): no `file` to render"
		case .unresolvedElevenLabsTake(let track, let clip):
			return "Track \"\(track)\" clip \(clip): the ElevenLabs take has not been generated yet (no `file` on disk); generate it first, e.g. with `timeline mix --generate`"
		case .noAudio(let url):
			return "No audio track in \(url.path)"
		case .unreadableAudio(let url, let underlying):
			return "Cannot read audio \(url.path): \(underlying)"
		case .unreadableImage(let url, let underlying):
			return "Cannot read image \(url.path): \(underlying)"
		case .readFailed(let underlying):
			return "Rendering failed: \(underlying)"
		case .unsupportedOutput(let message):
			return message
		case .writeFailed(let url, let underlying):
			return "Cannot write \(url.path): \(underlying)"
		case .encoderUnavailable(let message):
			return message
		case .invalidArgument(let message):
			return message
		}
	}
}

extension DecodingError {
	/// A one-line description with the JSON path, e.g. `tracks[1].clips[0].start: expected Double`.
	var readableDescription: String {
		func path(_ codingPath: [any CodingKey]) -> String {
			var result = ""
			for key in codingPath {
				if let index = key.intValue {
					result += "[\(index)]"
				} else {
					result += result.isEmpty ? key.stringValue : ".\(key.stringValue)"
				}
			}
			return result.isEmpty ? "(root)" : result
		}
		switch self {
		case .typeMismatch(let type, let context):
			return "\(path(context.codingPath)): expected \(type). \(context.debugDescription)"
		case .valueNotFound(let type, let context):
			return "\(path(context.codingPath)): missing \(type). \(context.debugDescription)"
		case .keyNotFound(let key, let context):
			return "\(path(context.codingPath + [key])): required key missing"
		case .dataCorrupted(let context):
			return "\(path(context.codingPath)): \(context.debugDescription)"
		@unknown default:
			return localizedDescription
		}
	}
}

extension TimelineError: CustomStringConvertible {
	public var description: String {
		errorDescription ?? "Timeline error"
	}
}

extension TimelineError {
	/// An error's description with its domain, code and underlying error, since
	/// AVFoundation's own messages are often just "The operation could not be completed".
	static func describe(_ error: (any Error)?) -> String {
		guard let error else { return "unknown error" }
		let nsError = error as NSError
		var text = "\(nsError.localizedDescription) (\(nsError.domain) \(nsError.code))"
		if let reason = nsError.localizedFailureReason {
			text += ": \(reason)"
		}
		if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
			text += "; underlying \(underlying.domain) \(underlying.code)"
		}
		return text
	}
}
