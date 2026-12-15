import Foundation
import Timeline

/// Builds an ID3v2.3 tag: text frames, cover art (`APIC`), and chapters
/// (`CTOC` + `CHAP`, per the ID3v2 Chapter Frame Addendum) as podcast apps read them.
public enum ID3Tag {
	/// The complete tag, header included.
	public static func make(_ metadata: OutputMetadata) -> [UInt8] {
		var frames: [UInt8] = []
		let tags = metadata.metadata
		frames += textFrame("TIT2", tags?.title)
		frames += textFrame("TPE1", tags?.artist)
		frames += textFrame("TALB", tags?.album)
		frames += textFrame("TCON", tags?.genre)
		frames += textFrame("TYER", tags?.year)
		if let comment = tags?.comment, !comment.isEmpty {
			frames += commentFrame(comment)
		}
		if let cover = metadata.cover {
			frames += pictureFrame(cover)
		}
		let chapters = Array(metadata.chapters.prefix(255))
		if !chapters.isEmpty {
			let ids = chapters.indices.map { "chp\($0)" }
			frames += tableOfContentsFrame(childIDs: ids)
			for (index, chapter) in chapters.enumerated() {
				frames += chapterFrame(id: ids[index], chapter: chapter)
			}
		}
		var tag: [UInt8] = Array("ID3".utf8) + [3, 0, 0]
		tag += syncsafe(UInt32(frames.count))
		return tag + frames
	}

	// MARK: - Frames

	static func frame(_ id: String, _ body: [UInt8]) -> [UInt8] {
		var result = Array(id.utf8)
		result += bigEndian(UInt32(body.count))
		result += [0, 0]
		return result + body
	}

	/// Encoding byte plus text: ISO-8859-1 when it fits, otherwise UTF-16 with BOM.
	static func encodedText(_ text: String, terminated: Bool) -> (encoding: UInt8, bytes: [UInt8]) {
		if text.unicodeScalars.allSatisfy({ $0.value < 0x100 }) {
			var bytes = text.unicodeScalars.map { UInt8($0.value) }
			if terminated { bytes.append(0) }
			return (0, bytes)
		}
		var bytes: [UInt8] = [0xFF, 0xFE]
		for unit in text.utf16 {
			bytes += [UInt8(unit & 0xFF), UInt8(unit >> 8)]
		}
		if terminated { bytes += [0, 0] }
		return (1, bytes)
	}

	static func textFrame(_ id: String, _ value: String?) -> [UInt8] {
		guard let value, !value.isEmpty else { return [] }
		let (encoding, bytes) = encodedText(value, terminated: false)
		return frame(id, [encoding] + bytes)
	}

	static func commentFrame(_ comment: String) -> [UInt8] {
		let (encoding, text) = encodedText(comment, terminated: false)
		let description: [UInt8] = encoding == 0 ? [0] : [0xFF, 0xFE, 0, 0]
		return frame("COMM", [encoding] + Array("eng".utf8) + description + text)
	}

	static func pictureFrame(_ data: Data) -> [UInt8] {
		let mime = Array(OutputMetadata.imageMIMEType(data).utf8) + [0]
		// Encoding ISO-8859-1, MIME type, picture type 3 (front cover), empty description.
		return frame("APIC", [0] + mime + [3, 0] + [UInt8](data))
	}

	static func urlFrame(_ url: String) -> [UInt8] {
		frame("WXXX", [0, 0] + Array(url.utf8))
	}

	static func tableOfContentsFrame(childIDs: [String]) -> [UInt8] {
		var body = Array("toc".utf8) + [0]
		// Flags: top-level (0x02) and ordered (0x01).
		body += [0x03, UInt8(childIDs.count)]
		for id in childIDs {
			body += Array(id.utf8) + [0]
		}
		return frame("CTOC", body)
	}

	static func chapterFrame(id: String, chapter: ChapterMarker) -> [UInt8] {
		var body = Array(id.utf8) + [0]
		body += bigEndian(UInt32(clamping: Int((chapter.start * 1000).rounded())))
		body += bigEndian(UInt32(clamping: Int((chapter.end * 1000).rounded())))
		// Byte offsets unused.
		body += [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]
		body += textFrame("TIT2", chapter.title)
		if let url = chapter.url, !url.isEmpty {
			body += urlFrame(url)
		}
		if let path = chapter.imagePath, let image = try? Data(contentsOf: URL(fileURLWithPath: path)) {
			body += pictureFrame(image)
		}
		return frame("CHAP", body)
	}

	// MARK: - Integers

	static func bigEndian(_ value: UInt32) -> [UInt8] {
		[UInt8(value >> 24), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]
	}

	/// The tag header's 28-bit size, seven bits per byte.
	static func syncsafe(_ value: UInt32) -> [UInt8] {
		[UInt8((value >> 21) & 0x7F), UInt8((value >> 14) & 0x7F), UInt8((value >> 7) & 0x7F), UInt8(value & 0x7F)]
	}
}
