import CoreGraphics
import CoreMedia
import Foundation

/// When a visual clip is on screen, with its opacity fades.
struct ScreenTime: Sendable, Equatable {
	var start: Double
	var end: Double
	var fadeIn: Double
	var fadeOut: Double

	/// Fades longer than the clip are shortened in proportion, as for audio.
	init(start: Double, end: Double, fadeIn: Double = 0, fadeOut: Double = 0) {
		self.start = start
		self.end = end
		var fadeIn = max(0, fadeIn)
		var fadeOut = max(0, fadeOut)
		let length = end - start
		if fadeIn + fadeOut > length, length > 0 {
			let scale = length / (fadeIn + fadeOut)
			fadeIn *= scale
			fadeOut *= scale
		}
		self.fadeIn = fadeIn
		self.fadeOut = fadeOut
	}

	func contains(_ time: Double) -> Bool {
		time >= start && time < end
	}

	/// 0 off screen, 1 on screen, in between while fading.
	func opacity(at time: Double) -> Double {
		guard contains(time) else { return 0 }
		var value = 1.0
		if fadeIn > 0 {
			value = min(value, (time - start) / fadeIn)
		}
		if fadeOut > 0 {
			value = min(value, (end - time) / fadeOut)
		}
		return min(max(value, 0), 1)
	}
}

/// A clip by its position in the project.
struct ClipIndex: Hashable, Sendable {
	var track: Int
	var clip: Int
}

/// A video clip's picture, placed in the composition.
struct PictureSource: Sendable {
	/// The composition track holding the clip.
	var trackID: CMPersistentTrackID
	var time: ScreenTime
	/// The source track's preferred transform (rotation of phone footage).
	var transform: CGAffineTransform
}

/// Everything a frame needs, worked out before rendering: the layout, the
/// avatars, name plates, titles and images drawn once at their final size, and
/// every speaker's bar level for every frame. Drawing a frame is then a pure
/// function of its index, so the same project always gives the same pixels.
final class VideoScene: Sendable {
	/// An image or a title, pre-rendered to its rectangle.
	struct Still: Sendable {
		var image: CGImage
		/// Pixels, top-left origin.
		var rect: CGRect
		var time: ScreenTime
	}

	/// A video clip's picture, taken from the composition frame by frame.
	struct Picture: Sendable {
		var trackID: CMPersistentTrackID
		/// Pixels, top-left origin.
		var rect: CGRect
		var fit: ContentFit
		var transform: CGAffineTransform
		var time: ScreenTime
	}

	/// One speaker on screen: avatar, ring, name plate and volume bar (pixels, top-left origin).
	struct SpeakerCard: Sendable {
		/// Index into the panel's levels.
		var speaker: Int
		var time: ScreenTime
		var color: RGBAColor
		var avatar: CGImage
		var avatarRect: CGRect
		var ringRect: CGRect
		var ringWidth: CGFloat
		var plate: CGImage?
		var plateRect: CGRect
		var barRect: CGRect
	}

	/// A stretch of time with the same speakers on screen.
	struct SpeakerSegment: Sendable {
		var start: Double
		var end: Double
		var cards: [SpeakerCard]
	}

	/// The speakers of a `speaker_metadata` track.
	struct SpeakerPanel: Sendable {
		var segments: [SpeakerSegment]
		/// Bar level 0…1 per speaker, per frame.
		var levels: [[Float]]
	}

	enum Layer: Sendable {
		case still(Still)
		case picture(Picture)
		case speakers(SpeakerPanel)
	}

	let format: VideoFormat
	let frameCount: Int
	/// Drawn in order, later layers on top.
	let layers: [Layer]
	let speakerCount: Int
	let warnings: [String]
	/// The images and avatars the scene was drawn from.
	let inputs: [URL]

	init(format: VideoFormat, frameCount: Int, layers: [Layer], speakerCount: Int, warnings: [String], inputs: [URL] = []) {
		self.format = format
		self.frameCount = frameCount
		self.layers = layers
		self.speakerCount = speakerCount
		self.warnings = warnings
		self.inputs = inputs
	}

	/// Seconds covered by the frames.
	var duration: Double {
		Double(frameCount) / Double(format.fps)
	}

	/// The frame shown at a composition time.
	func frameIndex(at time: CMTime) -> Int {
		let index = Int((time.seconds * Double(format.fps)).rounded())
		return min(max(index, 0), frameCount - 1)
	}

	/// A frame as an image, without video clip pictures (tests, previews).
	func image(frame index: Int) -> CGImage? {
		guard let context = Drawing.context(width: format.width, height: format.height) else { return nil }
		draw(frame: index, in: context) { _ in nil }
		return context.makeImage()
	}

	/// Draws frame `index` into a context of the frame's size; `picture` gives a
	/// video clip's current frame by composition track.
	func draw(frame index: Int, in context: CGContext, picture: (CMPersistentTrackID) -> CGImage?) {
		let time = Double(index) / Double(format.fps)
		let bounds = CGRect(x: 0, y: 0, width: format.width, height: format.height)
		context.setFillColor(CGColor(gray: 0, alpha: 1))
		context.fill(bounds)
		context.setFillColor(format.background.cgColor)
		context.fill(bounds)
		for layer in layers {
			switch layer {
			case .still(let still):
				let opacity = still.time.opacity(at: time)
				guard opacity > 0 else { continue }
				context.saveGState()
				context.setAlpha(opacity)
				context.draw(still.image, in: flipped(still.rect))
				context.restoreGState()
			case .picture(let item):
				guard item.time.contains(time), let image = picture(item.trackID) else { continue }
				draw(item, image: image, time: time, in: context)
			case .speakers(let panel):
				draw(panel, frame: index, time: time, in: context)
			}
		}
	}

	/// A top-left rect in Core Graphics' bottom-left coordinates.
	private func flipped(_ rect: CGRect) -> CGRect {
		CGRect(x: rect.minX, y: CGFloat(format.height) - rect.maxY, width: rect.width, height: rect.height)
	}

	private func draw(_ item: Picture, image: CGImage, time: Double, in context: CGContext) {
		let natural = CGSize(width: image.width, height: image.height)
		// The upright picture: the source frame through the track's transform.
		let display = CGRect(origin: .zero, size: natural).applying(item.transform)
		guard display.width > 0, display.height > 0 else { return }
		let drawn = Drawing.fitted(display.size, in: item.rect, fit: item.fit)
		context.saveGState()
		context.setAlpha(item.time.opacity(at: time))
		context.clip(to: flipped(item.rect))
		context.interpolationQuality = .medium
		// Work top-left: frame space ← drawn rect ← upright picture ← source frame (rows top down).
		context.concatenate(CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: CGFloat(format.height)))
		context.concatenate(CGAffineTransform(translationX: drawn.minX, y: drawn.minY).scaledBy(x: drawn.width / display.width, y: drawn.height / display.height))
		context.concatenate(item.transform.concatenating(CGAffineTransform(translationX: -display.minX, y: -display.minY)))
		context.concatenate(CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: natural.height))
		context.draw(image, in: CGRect(origin: .zero, size: natural))
		context.restoreGState()
	}

	private func draw(_ panel: SpeakerPanel, frame index: Int, time: Double, in context: CGContext) {
		guard let segment = panel.segments.first(where: { time >= $0.start && time < $0.end }) else { return }
		for card in segment.cards {
			let opacity = card.time.opacity(at: time)
			guard opacity > 0 else { continue }
			let levels = panel.levels[card.speaker]
			let level = CGFloat(index < levels.count ? levels[index] : 0)
			context.saveGState()
			context.setAlpha(opacity)
			// The ring glows with the speaker's level; the bar fills with it.
			context.setStrokeColor(card.color.withAlpha(card.color.alpha * (0.25 + 0.75 * level)).cgColor)
			context.setLineWidth(card.ringWidth)
			context.strokeEllipse(in: flipped(card.ringRect))
			context.draw(card.avatar, in: flipped(card.avatarRect))
			if let plate = card.plate {
				context.draw(plate, in: flipped(card.plateRect))
			}
			let bar = flipped(card.barRect)
			context.setFillColor(card.color.withAlpha(card.color.alpha * 0.25).cgColor)
			context.addPath(Drawing.roundedRect(bar, radius: bar.height / 2))
			context.fillPath()
			if level > 0.005 {
				let filled = CGRect(x: bar.minX, y: bar.minY, width: max(bar.height, (bar.width * level).rounded()), height: bar.height)
				context.setFillColor(card.color.cgColor)
				context.addPath(Drawing.roundedRect(filled, radius: bar.height / 2))
				context.fillPath()
			}
			context.restoreGState()
		}
	}
}

// MARK: - Building a scene

extension VideoScene {
	/// Speaker colours, in order, for speakers without a `color`.
	static let palette: [RGBAColor] = ["#E8553D", "#2F7DF6", "#23A55A", "#9B5DE5", "#F4A62A", "#17A2B8", "#EC4899", "#8B9DAF"]
		.compactMap(RGBAColor.init(hex:))
	/// Where a title sits without a `rect`: the lower band of the frame.
	static let titleArea = FrameRect(x: 0.05, y: 0.8, width: 0.9, height: 0.13)
	/// Default title size, as a fraction of the frame height.
	static let titleSize = 0.055
	/// The bars show this many dB below the loudest moment of any speaker.
	static let meterRange = 30.0
	/// How fast a bar falls, in dB per second; it rises at once.
	static let meterRelease = 60.0

	/// Lays out a project's frames.
	///
	/// - Parameters:
	///   - levels: the tracks' levels, recorded while the mix rendered.
	///   - pictures: video clips already placed in the composition.
	///   - minimumDuration: the soundtrack's length, which the picture covers.
	static func make(
		project: Project,
		plan: MixPlan,
		levels: TrackLevels,
		format: VideoFormat,
		pictures: [ClipIndex: PictureSource] = [:],
		minimumDuration: Double = 0,
		resolver: any ClipSourceResolver = FileClipSourceResolver()
	) async throws -> VideoScene {
		try format.validate()
		var duration = max(plan.duration, minimumDuration)
		for track in project.tracks where track.kind != .speakerMetadata {
			for clip in track.clips where clip.kind == .image || clip.kind == .title {
				if let length = clip.duration {
					duration = max(duration, track.offset + clip.start + length)
				}
			}
		}
		for picture in pictures.values {
			duration = max(duration, picture.time.end)
		}
		guard duration > 0 else {
			throw TimelineError.invalidArgument("Nothing to render: the project has no audio and no image, title or video clip with a duration")
		}
		let frameCount = format.frameCount(for: duration)
		let end = Double(frameCount) / Double(format.fps)

		var layers: [Layer] = []
		var warnings: [String] = []
		var inputs: [URL] = []
		var speakerCount = 0
		func warn(_ message: String) {
			if !warnings.contains(message) {
				warnings.append(message)
			}
		}
		func read(_ url: URL) {
			inputs.append(url)
		}
		for (trackIndex, track) in project.tracks.enumerated() {
			if track.kind == .speakerMetadata {
				guard !track.clips.isEmpty else { continue }
				let panel = try await speakerPanel(
					track: track,
					project: project,
					plan: plan,
					levels: levels,
					format: format,
					frameCount: frameCount,
					end: end,
					resolver: resolver,
					warn: warn,
					read: read
				)
				speakerCount += track.clips.count
				layers.append(.speakers(panel))
				continue
			}
			for (clipIndex, clip) in track.clips.enumerated() {
				let label = "track \"\(track.name)\" clip \(clipIndex)"
				let start = track.offset + clip.start
				let time = ScreenTime(
					start: max(0, start),
					end: clip.duration.map { start + $0 } ?? end,
					fadeIn: clip.fadeIn ?? 0,
					fadeOut: clip.fadeOut ?? 0
				)
				switch clip.kind {
				case .image:
					guard time.end > time.start else { continue }
					let url = try await resolver.resolve(clip: clip, clipIndex: clipIndex, track: track, project: project)
					read(url)
					let rect = (clip.rect ?? .full).pixels(width: format.width, height: format.height)
					guard let image = Drawing.render(try Drawing.loadImage(at: url), size: rect.size, fit: clip.fit ?? .cover) else {
						throw TimelineError.readFailed(underlying: "cannot draw the image of \(label)")
					}
					layers.append(.still(Still(image: image, rect: rect, time: time)))
				case .title:
					guard time.end > time.start, let text = clip.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { continue }
					let rect = (clip.rect ?? titleArea).pixels(width: format.width, height: format.height)
					let style = clip.style ?? TextStyle()
					let (font, problem) = Drawing.font(named: style.font, size: (CGFloat(style.size ?? titleSize) * CGFloat(format.height)).rounded())
					if let problem {
						warn("\(label): \(problem)")
					}
					let color = style.color ?? Drawing.readableText(on: style.background.flatMap { $0.alpha >= 0.5 ? $0 : nil } ?? format.background)
					guard let image = Drawing.title(text, size: rect.size, font: font, color: color, background: style.background, align: style.align ?? .center) else {
						throw TimelineError.readFailed(underlying: "cannot draw the title of \(label)")
					}
					layers.append(.still(Still(image: image, rect: rect, time: time)))
				case .video:
					guard let source = pictures[ClipIndex(track: trackIndex, clip: clipIndex)] else { continue }
					layers.append(.picture(Picture(
						trackID: source.trackID,
						rect: (clip.rect ?? .full).pixels(width: format.width, height: format.height),
						fit: clip.fit ?? .cover,
						transform: source.transform,
						time: source.time
					)))
				case .audio, .other:
					continue
				}
			}
		}
		return VideoScene(format: format, frameCount: frameCount, layers: layers, speakerCount: speakerCount, warnings: warnings, inputs: inputs)
	}

	/// Proportions of a speaker card, from the avatar diameter.
	private struct CardMetrics {
		var diameter: CGFloat
		var fontSize: CGFloat

		/// Card width and height per unit of avatar diameter, with the default name size.
		static let widthRatio: CGFloat = 1.13
		static let heightRatio: CGFloat = 1.52

		static func defaultFontSize(diameter: CGFloat) -> CGFloat {
			(diameter * 0.11).rounded()
		}

		var ringGap: CGFloat { (diameter * 0.03).rounded() }
		var ringWidth: CGFloat { max(2, (diameter * 0.035).rounded()) }
		var outerRadius: CGFloat { diameter / 2 + ringGap + ringWidth }
		var plateGap: CGFloat { (diameter * 0.08).rounded() }
		var plateHeight: CGFloat { (fontSize * 1.7).rounded() }
		var barGap: CGFloat { (diameter * 0.07).rounded() }
		var barHeight: CGFloat { max(4, (diameter * 0.05).rounded()) }
		var height: CGFloat { 2 * outerRadius + plateGap + plateHeight + barGap + barHeight }
	}

	/// The speakers of a `speaker_metadata` track: in a row across the frame
	/// (re-spaced whenever one comes or goes), or each in its own `rect`.
	private static func speakerPanel(
		track: Track,
		project: Project,
		plan: MixPlan,
		levels: TrackLevels,
		format: VideoFormat,
		frameCount: Int,
		end: Double,
		resolver: any ClipSourceResolver,
		warn: (String) -> Void,
		read: (URL) -> Void
	) async throws -> SpeakerPanel {
		struct Speaker {
			var clip: Clip
			var name: String
			var time: ScreenTime
			var color: RGBAColor
			var image: CGImage?
		}
		var speakers: [Speaker] = []
		for (clipIndex, clip) in track.clips.enumerated() {
			var image: CGImage?
			if let file = clip.file, !file.isEmpty {
				let url = try await resolver.resolve(clip: clip, clipIndex: clipIndex, track: track, project: project)
				read(url)
				image = try Drawing.loadImage(at: url)
			}
			let start = track.offset + clip.start
			speakers.append(Speaker(
				clip: clip,
				name: (clip.text ?? clip.speaker ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
				time: ScreenTime(start: max(0, start), end: clip.duration.map { start + $0 } ?? end, fadeIn: clip.fadeIn ?? 0, fadeOut: clip.fadeOut ?? 0),
				color: clip.color ?? palette[clipIndex % palette.count],
				image: image
			))
		}

		// Whose audio drives each bar: the clip's `speaker`, else its name.
		let keys = track.clips.map { clip -> String? in
			let key = (clip.speaker ?? clip.text)?.trimmingCharacters(in: .whitespacesAndNewlines)
			return key?.isEmpty == false ? key : nil
		}
		for (index, key) in keys.enumerated() {
			let heard = key.map { key in plan.placements.contains { sameSpeaker(audioSpeaker(of: $0, in: project), key) } } ?? false
			if !heard {
				let name = speakers[index].name.isEmpty ? "clip \(index)" : "\"\(speakers[index].name)\""
				warn("speaker \(name) on track \"\(track.name)\": no audio track or clip `speaker` has this name; its bar stays empty")
			}
		}
		let speakerLevels = levelsPerFrame(keys: keys, project: project, plan: plan, levels: levels, fps: format.fps, frameCount: frameCount)

		let width = CGFloat(format.width)
		let height = CGFloat(format.height)
		var avatars: [String: CGImage] = [:]
		func card(_ index: Int, centerX: CGFloat, top: CGFloat, diameter: CGFloat, maxWidth: CGFloat) throws -> SpeakerCard {
			let speaker = speakers[index]
			let style = speaker.clip.style ?? TextStyle()
			let metrics = CardMetrics(
				diameter: diameter,
				fontSize: style.size.map { (CGFloat($0) * height).rounded() } ?? CardMetrics.defaultFontSize(diameter: diameter)
			)
			let avatarKey = "\(index)@\(Int(diameter))"
			let avatar: CGImage
			if let cached = avatars[avatarKey] {
				avatar = cached
			} else {
				guard let image = Drawing.avatar(speaker.image, diameter: Int(diameter), color: speaker.color, name: speaker.name) else {
					throw TimelineError.readFailed(underlying: "cannot draw the avatar of speaker \(index)")
				}
				avatars[avatarKey] = image
				avatar = image
			}
			let radius = metrics.outerRadius
			let avatarRect = CGRect(x: (centerX - diameter / 2).rounded(), y: (top + radius - diameter / 2).rounded(), width: diameter, height: diameter)
			let ringRadius = diameter / 2 + metrics.ringGap + metrics.ringWidth / 2
			let ringRect = CGRect(x: avatarRect.midX - ringRadius, y: avatarRect.midY - ringRadius, width: 2 * ringRadius, height: 2 * ringRadius)
			let plateTop = (top + 2 * radius + metrics.plateGap).rounded()
			var plate: CGImage?
			var plateRect = CGRect(x: centerX, y: plateTop, width: 0, height: metrics.plateHeight)
			if !speaker.name.isEmpty {
				let (font, problem) = Drawing.font(named: style.font, size: metrics.fontSize)
				if let problem {
					warn("speaker \"\(speaker.name)\": \(problem)")
				}
				let background = style.background ?? speaker.color
				let textColor = style.color ?? Drawing.readableText(on: background.alpha >= 0.5 ? background : format.background)
				plate = Drawing.plate(speaker.name, font: font, textColor: textColor, background: background, height: metrics.plateHeight, maxWidth: maxWidth)
				if let plate {
					plateRect = CGRect(x: (centerX - CGFloat(plate.width) / 2).rounded(), y: plateTop, width: CGFloat(plate.width), height: CGFloat(plate.height))
				}
			}
			let barWidth = (2 * radius).rounded()
			let barRect = CGRect(
				x: (centerX - barWidth / 2).rounded(),
				y: plateTop + metrics.plateHeight + metrics.barGap,
				width: barWidth,
				height: metrics.barHeight
			)
			return SpeakerCard(
				speaker: index,
				time: speaker.time,
				color: speaker.color,
				avatar: avatar,
				avatarRect: avatarRect,
				ringRect: ringRect,
				ringWidth: metrics.ringWidth,
				plate: plate,
				plateRect: plateRect,
				barRect: barRect
			)
		}
		func evenFloor(_ value: CGFloat) -> CGFloat {
			max(8, (value / 2).rounded(.down) * 2)
		}

		// One layout per stretch of time in which the same speakers are on screen.
		var boundaries: Set<Double> = [0, end]
		for speaker in speakers {
			boundaries.insert(min(max(speaker.time.start, 0), end))
			boundaries.insert(min(max(speaker.time.end, 0), end))
		}
		let times = boundaries.sorted()
		var segments: [SpeakerSegment] = []
		for (start, stop) in zip(times, times.dropFirst()) where stop > start {
			let middle = (start + stop) / 2
			let visible = speakers.indices.filter { speakers[$0].time.contains(middle) }
			guard !visible.isEmpty else { continue }
			var cards: [SpeakerCard] = []
			let row = visible.filter { speakers[$0].clip.rect == nil }
			if !row.isEmpty {
				let slot = width * 0.9 / CGFloat(row.count)
				let diameter = evenFloor(min(slot * 0.78 / CardMetrics.widthRatio, height * 0.6 / CardMetrics.heightRatio, height * 0.36))
				let defaultHeight = CardMetrics(diameter: diameter, fontSize: CardMetrics.defaultFontSize(diameter: diameter)).height
				let top = (height * 0.45 - defaultHeight / 2).rounded()
				for (position, index) in row.enumerated() {
					let centerX = (width * 0.05 + slot * (CGFloat(position) + 0.5)).rounded()
					cards.append(try card(index, centerX: centerX, top: top, diameter: diameter, maxWidth: (slot * 0.96).rounded()))
				}
			}
			for index in visible {
				guard let frameRect = speakers[index].clip.rect else { continue }
				let rect = frameRect.pixels(width: format.width, height: format.height)
				let diameter = evenFloor(min(rect.width / CardMetrics.widthRatio, rect.height / CardMetrics.heightRatio))
				let defaultHeight = CardMetrics(diameter: diameter, fontSize: CardMetrics.defaultFontSize(diameter: diameter)).height
				cards.append(try card(index, centerX: rect.midX.rounded(), top: (rect.midY - defaultHeight / 2).rounded(), diameter: diameter, maxWidth: rect.width))
			}
			cards.sort { $0.speaker < $1.speaker }
			segments.append(SpeakerSegment(start: start, end: stop, cards: cards))
		}
		return SpeakerPanel(segments: segments, levels: speakerLevels)
	}

	/// The speaker an audio placement belongs to: its clip's `speaker`, else its track's name.
	static func audioSpeaker(of placement: MixPlan.Placement, in project: Project) -> String {
		let track = project.tracks[placement.trackIndex]
		return track.clips[placement.clipIndex].speaker ?? track.name
	}

	/// Speaker names match ignoring case and surrounding space.
	static func sameSpeaker(_ name: String, _ other: String) -> Bool {
		name.trimmingCharacters(in: .whitespacesAndNewlines)
			.caseInsensitiveCompare(other.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
	}

	/// Bar levels 0…1 per speaker and frame.
	///
	/// A speaker's power is the sum of their tracks' levels while one of their
	/// clips plays (so another speaker's clip on the same track does not count).
	/// Each frame takes the RMS over its own span, in dB below the loudest frame
	/// of any speaker, shown over ``meterRange``; a bar rises at once and falls
	/// by ``meterRelease`` dB per second.
	static func levelsPerFrame(keys: [String?], project: Project, plan: MixPlan, levels: TrackLevels, fps: Int, frameCount: Int) -> [[Float]] {
		let interval = levels.interval
		/// The recorded value a time falls in. A time a rounding error away from a
		/// boundary (0.3 / 0.01 is 29.999…) counts as on it.
		func value(at seconds: Double, rounding rule: FloatingPointRoundingRule) -> Int {
			let position = seconds / interval
			let nearest = position.rounded()
			return Int(abs(position - nearest) < 1e-6 ? nearest : position.rounded(rule))
		}
		var decibels: [[Double]] = []
		for key in keys {
			var frames = [Double](repeating: -.infinity, count: frameCount)
			defer { decibels.append(frames) }
			guard let key, interval > 0 else { continue }
			// When each of the speaker's tracks carries them, in recorded values.
			var spans: [Int: [Range<Int>]] = [:]
			for placement in plan.placements where sameSpeaker(audioSpeaker(of: placement, in: project), key) {
				let first = value(at: Double(placement.timelineStart) / plan.sampleRate, rounding: .down)
				let last = value(at: Double(placement.timelineEnd) / plan.sampleRate, rounding: .up)
				spans[placement.trackIndex, default: []].append(first..<max(first, last))
			}
			var power: [Double] = []
			for track in spans.keys.sorted() {
				guard let rms = levels.rms[track] else { continue }
				if power.count < rms.count {
					power += [Double](repeating: 0, count: rms.count - power.count)
				}
				var active = [Bool](repeating: false, count: rms.count)
				for span in spans[track] ?? [] {
					for index in span.clamped(to: 0..<rms.count) {
						active[index] = true
					}
				}
				for index in rms.indices where active[index] {
					power[index] += Double(rms[index]) * Double(rms[index])
				}
			}
			guard !power.isEmpty else { continue }
			for frame in 0..<frameCount {
				let first = value(at: Double(frame) / Double(fps), rounding: .down)
				guard first < power.count else { break }
				let last = min(power.count, max(first + 1, value(at: Double(frame + 1) / Double(fps), rounding: .up)))
				let mean = power[first..<last].reduce(0, +) / Double(last - first)
				if mean > 0 {
					frames[frame] = 10 * log10(mean)
				}
			}
		}
		guard let loudest = decibels.joined().filter(\.isFinite).max() else {
			return decibels.map { [Float](repeating: 0, count: $0.count) }
		}
		let floor = loudest - meterRange
		let release = meterRelease / Double(fps)
		return decibels.map { frames in
			var held = -Double.infinity
			return frames.map { value in
				held = max(value, held - release)
				return Float(min(max((held - floor) / meterRange, 0), 1))
			}
		}
	}
}
