import Foundation

/// Turns a clip into the media file to render.
///
/// The default ``FileClipSourceResolver`` uses the clip's `file`. A resolver
/// that generates ElevenLabs takes (for example on top of SwiftElevenLabs) can
/// wrap it: generate the take when the file is missing, then return its URL.
public protocol ClipSourceResolver: Sendable {
	func resolve(clip: Clip, clipIndex: Int, track: Track, project: Project) async throws -> URL
}

/// Resolves a clip to its `file`, relative to the project, which must exist.
public struct FileClipSourceResolver: ClipSourceResolver {
	public init() {}

	public func resolve(clip: Clip, clipIndex: Int, track: Track, project: Project) async throws -> URL {
		guard let file = clip.file, !file.isEmpty else {
			if clip.elevenLabs != nil {
				throw TimelineError.unresolvedElevenLabsTake(track: track.name, clip: clipIndex)
			}
			throw TimelineError.missingFile(track: track.name, clip: clipIndex)
		}
		let url = project.resolve(file)
		guard FileManager.default.fileExists(atPath: url.path) else {
			if clip.elevenLabs != nil {
				throw TimelineError.unresolvedElevenLabsTake(track: track.name, clip: clipIndex)
			}
			throw TimelineError.missingMedia(track: track.name, clip: clipIndex, path: url.path)
		}
		return url
	}
}
