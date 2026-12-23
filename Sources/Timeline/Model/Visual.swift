import CoreGraphics
import Foundation

/// Extension: the frame of the video render (`timeline render`), project key `video`.
///
/// Every value is optional; the renderer's defaults (1920×1080, 30 fps, a dark
/// background) fill in what is missing, and `timeline render --size/--fps`
/// override it.
public struct VideoSettings: Codable, Sendable, Equatable {
	/// Frame width in pixels.
	public var width: Int?
	/// Frame height in pixels.
	public var height: Int?
	/// Frames per second.
	public var fps: Int?
	/// Background colour behind everything else.
	public var background: RGBAColor?

	public init(width: Int? = nil, height: Int? = nil, fps: Int? = nil, background: RGBAColor? = nil) {
		self.width = width
		self.height = height
		self.fps = fps
		self.background = background
	}
}

/// A colour, written in JSON as an sRGB hex string: `"#RRGGBB"`, `"#RRGGBBAA"`,
/// or the short forms `"#RGB"` and `"#RGBA"`.
public struct RGBAColor: Codable, Sendable, Hashable {
	/// Components, 0…1.
	public var red: Double
	public var green: Double
	public var blue: Double
	public var alpha: Double

	public init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
		self.red = red
		self.green = green
		self.blue = blue
		self.alpha = alpha
	}

	/// Parses `#RGB`, `#RGBA`, `#RRGGBB` or `#RRGGBBAA`; the `#` is optional.
	public init?(hex: String) {
		var digits = Substring(hex.trimmingCharacters(in: .whitespaces))
		if digits.hasPrefix("#") {
			digits = digits.dropFirst()
		}
		guard [3, 4, 6, 8].contains(digits.count), digits.allSatisfy(\.isHexDigit),
		      let value = UInt32(digits, radix: 16) else { return nil }
		let components: [UInt32]
		switch digits.count {
		case 3, 4:
			// Each digit doubles: #F80 is #FF8800.
			components = (0..<digits.count).reversed().map { (value >> UInt32($0 * 4) & 0xF) * 17 }
		default:
			components = (0..<digits.count / 2).reversed().map { value >> UInt32($0 * 8) & 0xFF }
		}
		red = Double(components[0]) / 255
		green = Double(components[1]) / 255
		blue = Double(components[2]) / 255
		alpha = components.count == 4 ? Double(components[3]) / 255 : 1
	}

	/// `#RRGGBB`, or `#RRGGBBAA` when the colour is not opaque.
	public var hex: String {
		func byte(_ value: Double) -> String {
			String(format: "%02X", Int((min(max(value, 0), 1) * 255).rounded()))
		}
		return "#" + byte(red) + byte(green) + byte(blue) + (alpha < 1 ? byte(alpha) : "")
	}

	/// The same colour with another opacity.
	public func withAlpha(_ alpha: Double) -> RGBAColor {
		RGBAColor(red: red, green: green, blue: blue, alpha: alpha)
	}

	public init(from decoder: any Decoder) throws {
		let container = try decoder.singleValueContainer()
		let string = try container.decode(String.self)
		guard let color = RGBAColor(hex: string) else {
			throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not a colour: \"\(string)\" (use \"#RRGGBB\" or \"#RRGGBBAA\")")
		}
		self = color
	}

	public func encode(to encoder: any Encoder) throws {
		var container = encoder.singleValueContainer()
		try container.encode(hex)
	}

	/// The colour in the sRGB colour space.
	var cgColor: CGColor {
		let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
		let components = [red, green, blue, alpha].map { CGFloat(min(max($0, 0), 1)) }
		return CGColor(colorSpace: space, components: components) ?? CGColor(gray: 0, alpha: 1)
	}

	/// Relative luminance (WCAG), for picking readable text on a plate.
	var luminance: Double {
		func linear(_ value: Double) -> Double {
			value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
		}
		return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
	}
}

/// A rectangle in the video frame, written as `[x, y, width, height]` in
/// fractions of the frame, measured from the top-left corner:
/// `[0, 0, 1, 1]` is the whole frame, `[0.75, 0.05, 0.2, 0.2]` a box in the top-right.
public struct FrameRect: Codable, Sendable, Equatable {
	public var x: Double
	public var y: Double
	public var width: Double
	public var height: Double

	/// The whole frame.
	public static let full = FrameRect(x: 0, y: 0, width: 1, height: 1)

	public init(x: Double, y: Double, width: Double, height: Double) {
		self.x = x
		self.y = y
		self.width = width
		self.height = height
	}

	public init(from decoder: any Decoder) throws {
		let container = try decoder.singleValueContainer()
		let values = try container.decode([Double].self)
		guard values.count == 4, values.allSatisfy(\.isFinite), values[2] > 0, values[3] > 0 else {
			throw DecodingError.dataCorruptedError(
				in: container,
				debugDescription: "A rect is [x, y, width, height] in fractions of the frame, with a positive width and height"
			)
		}
		self.init(x: values[0], y: values[1], width: values[2], height: values[3])
	}

	public func encode(to encoder: any Encoder) throws {
		var container = encoder.singleValueContainer()
		try container.encode([x, y, width, height])
	}

	/// The rectangle in pixels of a `width` × `height` frame, origin top-left, on whole pixels.
	func pixels(width frameWidth: Int, height frameHeight: Int) -> CGRect {
		let left = (x * Double(frameWidth)).rounded()
		let top = (y * Double(frameHeight)).rounded()
		let right = ((x + width) * Double(frameWidth)).rounded()
		let bottom = ((y + height) * Double(frameHeight)).rounded()
		return CGRect(x: left, y: top, width: max(1, right - left), height: max(1, bottom - top))
	}
}

/// How an image or a video picture fills its rectangle.
public enum ContentFit: String, Codable, Sendable, CaseIterable {
	/// Scaled to cover the rectangle, keeping its aspect ratio; the overflow is cropped.
	case cover
	/// Scaled to fit inside the rectangle, keeping its aspect ratio.
	case contain
	/// Stretched to the rectangle.
	case stretch
}

/// How text is drawn: a title clip's text, or a speaker's name plate.
public struct TextStyle: Codable, Sendable, Equatable {
	/// Horizontal alignment of the text.
	public enum Alignment: String, Codable, Sendable, CaseIterable {
		case left
		case center
		case right
	}

	/// Font name (PostScript or family name). Default: the bold system font.
	public var font: String?
	/// Font size as a fraction of the frame height: 0.05 is 54 px at 1080p.
	public var size: Double?
	/// Text colour. Default: white, or black on a light plate.
	public var color: RGBAColor?
	/// Plate colour behind the text. Default: none for titles, the speaker colour for name plates.
	public var background: RGBAColor?
	/// Default: `center`.
	public var align: Alignment?

	public init(font: String? = nil, size: Double? = nil, color: RGBAColor? = nil, background: RGBAColor? = nil, align: Alignment? = nil) {
		self.font = font
		self.size = size
		self.color = color
		self.background = background
		self.align = align
	}
}
