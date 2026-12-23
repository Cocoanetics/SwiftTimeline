import Foundation

/// The frame a video renders to: size, frame rate and background.
public struct VideoFormat: Sendable, Equatable {
	/// Width in pixels (even).
	public var width: Int
	/// Height in pixels (even).
	public var height: Int
	/// Frames per second.
	public var fps: Int
	/// Background colour behind everything else.
	public var background: RGBAColor

	/// A dark blue-grey.
	public static let defaultBackground = RGBAColor(red: 0x12 / 255, green: 0x15 / 255, blue: 0x1C / 255)
	/// The most 16×16 macroblocks an H.264 frame may have (level 6.2's MaxFS).
	static let maximumMacroblocks = 139_264

	public init(width: Int = 1920, height: Int = 1080, fps: Int = 30, background: RGBAColor = VideoFormat.defaultBackground) {
		self.width = width
		self.height = height
		self.fps = fps
		self.background = background
	}

	/// The project's `video` settings over the defaults (1920×1080, 30 fps).
	public init(project: Project) {
		let settings = project.video
		self.init(
			width: settings?.width ?? 1920,
			height: settings?.height ?? 1080,
			fps: settings?.fps ?? 30,
			background: settings?.background ?? VideoFormat.defaultBackground
		)
	}

	/// Refuses sizes and rates the H.264 encoder cannot take: odd or tiny sizes,
	/// more than 8192 pixels a side, frames larger than H.264 allows (8192×4320),
	/// and rates outside 1…120 fps.
	public func validate() throws {
		guard (16...8192).contains(width), (16...8192).contains(height), width % 2 == 0, height % 2 == 0 else {
			throw TimelineError.invalidArgument("The video size must be even and 16…8192 pixels a side, not \(width)×\(height)")
		}
		// H.264's largest level (6.2) takes 139,264 macroblocks of 16×16 a frame. The
		// encoder does not refuse a larger frame up front; it stops responding.
		guard ((width + 15) / 16) * ((height + 15) / 16) <= Self.maximumMacroblocks else {
			throw TimelineError.invalidArgument("A \(width)×\(height) frame is larger than H.264 allows (139,264 macroblocks, such as 8192×4320)")
		}
		guard (1...120).contains(fps) else {
			throw TimelineError.invalidArgument("The frame rate must be 1…120 fps, not \(fps)")
		}
	}

	/// The number of frames that cover `duration` seconds.
	func frameCount(for duration: Double) -> Int {
		max(1, Int((duration * Double(fps) - 1e-6).rounded(.up)))
	}
}

/// What a video render produced.
public struct VideoReport: Codable, Sendable, Equatable {
	/// Duration in seconds.
	public var duration: Double
	public var width: Int
	public var height: Int
	public var fps: Int
	/// Frames rendered.
	public var frames: Int
	/// Speakers shown (clips on `speaker_metadata` tracks).
	public var speakers: Int
	/// Things the renderer could not do as asked (a speaker without audio, a missing font …).
	public var warnings: [String]

	enum CodingKeys: String, CodingKey {
		case duration = "duration_s"
		case width
		case height
		case fps
		case frames
		case speakers
		case warnings
	}

	public init(duration: Double, width: Int, height: Int, fps: Int, frames: Int, speakers: Int, warnings: [String]) {
		self.duration = duration
		self.width = width
		self.height = height
		self.fps = fps
		self.frames = frames
		self.speakers = speakers
		self.warnings = warnings
	}
}
