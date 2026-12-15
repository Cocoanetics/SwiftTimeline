import Foundation

/// A chapter with its end resolved.
public struct ChapterMarker: Codable, Sendable, Equatable {
	public var title: String
	/// Start in seconds.
	public var start: Double
	/// End in seconds.
	public var end: Double
	public var url: String?
	/// Absolute path of the chapter image, if any.
	public var imagePath: String?

	public init(title: String, start: Double, end: Double, url: String? = nil, imagePath: String? = nil) {
		self.title = title
		self.start = start
		self.end = end
		self.url = url
		self.imagePath = imagePath
	}
}

/// Chapter lists from a project, and their text formats.
public enum ChapterMarkers {
	/// The chapters of a project: explicit `chapters` plus every clip with a
	/// `chapter` title (at the clip's start including the track offset), sorted by
	/// start. Each chapter ends where the next begins; the last at `duration`.
	public static func markers(for project: Project, duration: Double) -> [ChapterMarker] {
		var entries: [(Chapter, Int)] = []
		for (index, chapter) in (project.chapters ?? []).enumerated() {
			entries.append((chapter, index))
		}
		var order = entries.count
		for track in project.tracks {
			for clip in track.clips {
				guard let title = clip.chapter, !title.isEmpty else { continue }
				entries.append((Chapter(title: title, start: track.offset + clip.start), order))
				order += 1
			}
		}
		// Stable: same start keeps document order. Drop exact duplicates.
		entries.sort { $0.0.start == $1.0.start ? $0.1 < $1.1 : $0.0.start < $1.0.start }
		var chapters: [Chapter] = []
		for (chapter, _) in entries where !chapters.contains(where: { $0.start == chapter.start && $0.title == chapter.title }) {
			chapters.append(chapter)
		}
		var markers: [ChapterMarker] = []
		for (index, chapter) in chapters.enumerated() {
			let nextStart = index + 1 < chapters.count ? chapters[index + 1].start : duration
			let end = min(chapter.end ?? nextStart, max(duration, chapter.start))
			markers.append(ChapterMarker(
				title: chapter.title,
				start: max(0, chapter.start),
				end: max(end, chapter.start),
				url: chapter.url,
				imagePath: chapter.image.map { project.resolve($0).path }
			))
		}
		return markers
	}

	/// Podcasting 2.0 JSON chapters (`application/json+chapters`, version 1.2.0).
	public static func podcastJSON(_ markers: [ChapterMarker]) throws -> Data {
		struct Entry: Encodable {
			var startTime: Double
			var endTime: Double
			var title: String
			var url: String?
			var img: String?
		}
		struct Document: Encodable {
			var version = "1.2.0"
			var chapters: [Entry]
		}
		let document = Document(chapters: markers.map {
			Entry(
				startTime: rounded($0.start),
				endTime: rounded($0.end),
				title: $0.title,
				url: $0.url,
				img: $0.imagePath.map { URL(fileURLWithPath: $0).lastPathComponent }
			)
		})
		let encoder = JSONEncoder()
		encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
		return try encoder.encode(document)
	}

	/// One line per chapter, `HH:MM:SS Title` (YouTube description style).
	public static func plainText(_ markers: [ChapterMarker]) -> String {
		markers.map { "\(timestamp($0.start)) \($0.title)" }.joined(separator: "\n") + (markers.isEmpty ? "" : "\n")
	}

	/// An FFmpeg metadata file with `[CHAPTER]` sections (millisecond timebase).
	public static func ffmetadata(_ markers: [ChapterMarker], metadata: Metadata? = nil) -> String {
		func escape(_ value: String) -> String {
			var result = ""
			for character in value {
				if "=;#\\\n".contains(character) {
					result.append("\\")
				}
				result.append(character)
			}
			return result
		}
		var lines = [";FFMETADATA1"]
		if let title = metadata?.title { lines.append("title=\(escape(title))") }
		if let artist = metadata?.artist { lines.append("artist=\(escape(artist))") }
		if let album = metadata?.album { lines.append("album=\(escape(album))") }
		for marker in markers {
			lines.append("")
			lines.append("[CHAPTER]")
			lines.append("TIMEBASE=1/1000")
			lines.append("START=\(Int((marker.start * 1000).rounded()))")
			lines.append("END=\(Int((marker.end * 1000).rounded()))")
			lines.append("title=\(escape(marker.title))")
		}
		return lines.joined(separator: "\n") + "\n"
	}

	/// `H:MM:SS` below ten hours, never with fractions.
	static func timestamp(_ seconds: Double) -> String {
		let total = Int(seconds.rounded(.down))
		return String(format: "%02d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
	}

	private static func rounded(_ value: Double) -> Double {
		(value * 1000).rounded() / 1000
	}
}
