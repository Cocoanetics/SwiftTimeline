import Foundation

/// One subtitle cue.
public struct SubtitleCue: Codable, Sendable, Equatable {
	/// Start in seconds.
	public var start: Double
	/// End in seconds.
	public var end: Double
	/// The text; may contain one line break.
	public var text: String
	/// Who speaks.
	public var speaker: String?

	public init(start: Double, end: Double, text: String, speaker: String? = nil) {
		self.start = start
		self.end = end
		self.text = text
		self.speaker = speaker
	}
}

/// Subtitles from clip `text`, timed by the clip's alignment when there is one.
///
/// With an alignment (ElevenLabs character timing) cues follow the words: a cue
/// ends at a sentence end once it is half full, at a pause, or when the next
/// word would overflow it. Without one, the clip's text is split into cues of
/// at most `maxCharacters` and the clip's duration is shared out by length.
public enum Subtitles {
	/// Layout limits.
	public struct Options: Sendable, Equatable {
		/// Characters per cue (two lines).
		public var maxCharacters: Int
		/// Characters per line; longer cues are broken into two lines.
		public var maxLineLength: Int
		/// Prefix each cue with `Speaker: `.
		public var includeSpeaker: Bool
		/// A silence between aligned words this long (seconds) starts a new cue.
		public var pauseThreshold: Double

		public init(maxCharacters: Int = 84, maxLineLength: Int = 42, includeSpeaker: Bool = false, pauseThreshold: Double = 0.7) {
			self.maxCharacters = maxCharacters
			self.maxLineLength = maxLineLength
			self.includeSpeaker = includeSpeaker
			self.pauseThreshold = pauseThreshold
		}
	}

	/// All cues of a project, in time order.
	public static func cues(project: Project, plan: MixPlan, options: Options = Options()) throws -> [SubtitleCue] {
		var cues: [SubtitleCue] = []
		for (trackIndex, track) in project.tracks.enumerated() {
			for (clipIndex, clip) in track.clips.enumerated() {
				guard let text = clip.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
				      let placement = plan.placement(track: trackIndex, clip: clipIndex) else { continue }
				let start = Double(placement.timelineStart) / plan.sampleRate
				let length = Double(placement.length) / plan.sampleRate
				let speaker = clip.speaker ?? (track.name.isEmpty ? nil : track.name)
				var clipCues: [SubtitleCue]
				if let source = clip.alignment ?? generatedAlignment(of: clip, project: project) {
					let alignment = try load(source, project: project)
					clipCues = alignedCues(alignment, offset: start - placement.sourceStart, from: start, until: start + length, options: options)
				} else {
					clipCues = []
				}
				if clipCues.isEmpty {
					clipCues = proportionalCues(text, start: start, length: length, options: options)
				}
				for index in clipCues.indices {
					clipCues[index].speaker = speaker
				}
				cues += clipCues
			}
		}
		cues.sort { $0.start < $1.start }
		// No overlaps: a cue ends where the next begins.
		for index in cues.indices.dropLast() where cues[index].end > cues[index + 1].start {
			cues[index].end = max(cues[index].start + 0.001, cues[index + 1].start)
		}
		return cues.map { cue in
			var cue = cue
			cue.text = wrap(cue.text, lineLength: options.maxLineLength)
			if options.includeSpeaker, let speaker = cue.speaker {
				cue.text = "\(speaker): \(cue.text)"
			}
			return cue
		}
	}

	/// SubRip text.
	public static func srt(_ cues: [SubtitleCue]) -> String {
		var lines: [String] = []
		for (index, cue) in cues.enumerated() {
			lines.append("\(index + 1)")
			lines.append("\(timestamp(cue.start, separator: ",")) --> \(timestamp(cue.end, separator: ","))")
			lines.append(cue.text)
			lines.append("")
		}
		return lines.joined(separator: "\n")
	}

	/// WebVTT text.
	public static func webVTT(_ cues: [SubtitleCue]) -> String {
		var lines = ["WEBVTT", ""]
		for cue in cues {
			lines.append("\(timestamp(cue.start, separator: ".")) --> \(timestamp(cue.end, separator: "."))")
			lines.append(cue.text)
			lines.append("")
		}
		return lines.joined(separator: "\n")
	}

	// MARK: - Timing

	/// The timing written next to a generated ElevenLabs take, when it is there.
	static func generatedAlignment(of clip: Clip, project: Project) -> AlignmentSource? {
		guard let path = clip.alignmentSidecarPath,
		      FileManager.default.fileExists(atPath: project.resolve(path).path) else { return nil }
		return .file(path)
	}

	static func load(_ source: AlignmentSource, project: Project) throws -> Alignment {
		switch source {
		case .inline(let alignment):
			return alignment
		case .file(let path):
			let url = project.resolve(path)
			do {
				return try JSONDecoder().decode(Alignment.self, from: Data(contentsOf: url))
			} catch {
				throw TimelineError.unreadableProject(url, underlying: "alignment: \(error.localizedDescription)")
			}
		}
	}

	struct Word {
		var text: String
		var start: Double
		var end: Double
	}

	/// Words with their times, from character timing.
	static func words(_ alignment: Alignment) -> [Word] {
		var words: [Word] = []
		var current: Word?
		let count = min(alignment.characters.count, alignment.characterStartTimes.count, alignment.characterEndTimes.count)
		for index in 0..<count {
			let character = alignment.characters[index]
			if character.allSatisfy(\.isWhitespace) {
				if let word = current { words.append(word) }
				current = nil
				continue
			}
			if current == nil {
				current = Word(text: character, start: alignment.characterStartTimes[index], end: alignment.characterEndTimes[index])
			} else {
				current?.text += character
				current?.end = alignment.characterEndTimes[index]
			}
		}
		if let word = current { words.append(word) }
		return words
	}

	/// Cues from aligned words, shifted by `offset` onto the timeline. Only words
	/// inside the rendered part of the clip (`clipStart`…`clipEnd`) are kept: an
	/// in-point or a crop removes the words outside it.
	static func alignedCues(_ alignment: Alignment, offset: Double, from clipStart: Double, until clipEnd: Double, options: Options) -> [SubtitleCue] {
		var cues: [SubtitleCue] = []
		var pending: [Word] = []
		func flush() {
			guard let first = pending.first, let last = pending.last else { return }
			let text = pending.map(\.text).joined(separator: " ")
			let start = max(first.start + offset, clipStart)
			let end = min(last.end + offset, clipEnd)
			if end > start {
				cues.append(SubtitleCue(start: start, end: end, text: text))
			}
			pending.removeAll()
		}
		for word in words(alignment) where word.end + offset > clipStart && word.start + offset < clipEnd {
			if let last = pending.last {
				let length = pending.map(\.text.count).reduce(pending.count - 1, +)
				let paused = word.start - last.end >= options.pauseThreshold
				let overflow = length + 1 + word.text.count > options.maxCharacters
				let sentenceEnd = endsSentence(last.text) && length >= options.maxCharacters / 2
				if paused || overflow || sentenceEnd {
					flush()
				}
			}
			pending.append(word)
		}
		flush()
		return cues
	}

	static func proportionalCues(_ text: String, start: Double, length: Double, options: Options) -> [SubtitleCue] {
		let segments = segment(text, maxCharacters: options.maxCharacters)
		let total = Double(segments.map(\.count).reduce(0, +))
		guard total > 0 else { return [] }
		var cues: [SubtitleCue] = []
		var time = start
		for segment in segments {
			let duration = length * Double(segment.count) / total
			cues.append(SubtitleCue(start: time, end: time + duration, text: segment))
			time += duration
		}
		return cues
	}

	/// Splits text into cue-sized pieces: sentences first, long sentences at word boundaries.
	static func segment(_ text: String, maxCharacters: Int) -> [String] {
		let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
		var segments: [String] = []
		var current: [String] = []
		var length = 0
		for word in words {
			if !current.isEmpty, length + 1 + word.count > maxCharacters {
				segments.append(current.joined(separator: " "))
				current = []
				length = 0
			}
			current.append(word)
			length += (current.count > 1 ? 1 : 0) + word.count
			if endsSentence(word), length >= maxCharacters / 2 {
				segments.append(current.joined(separator: " "))
				current = []
				length = 0
			}
		}
		if !current.isEmpty {
			segments.append(current.joined(separator: " "))
		}
		return segments
	}

	static func endsSentence(_ word: String) -> Bool {
		guard let last = word.trimmingCharacters(in: CharacterSet(charactersIn: "\"'”’)»")).last else { return false }
		return ".!?…".contains(last)
	}

	/// Breaks a cue into two lines at the space nearest the middle when it is too long for one.
	static func wrap(_ text: String, lineLength: Int) -> String {
		guard text.count > lineLength else { return text }
		let characters = Array(text)
		let middle = characters.count / 2
		var best: Int?
		for (index, character) in characters.enumerated() where character == " " {
			if best == nil || abs(index - middle) < abs(best! - middle) {
				best = index
			}
		}
		guard let split = best else { return text }
		return String(characters[..<split]) + "\n" + String(characters[(split + 1)...])
	}

	/// `HH:MM:SS,mmm` (SRT) or `HH:MM:SS.mmm` (WebVTT).
	static func timestamp(_ seconds: Double, separator: String) -> String {
		let milliseconds = Int((max(0, seconds) * 1000).rounded())
		let hours = milliseconds / 3_600_000
		let minutes = (milliseconds / 60000) % 60
		let secs = (milliseconds / 1000) % 60
		return String(format: "%02d:%02d:%02d%@%03d", hours, minutes, secs, separator, milliseconds % 1000)
	}
}
