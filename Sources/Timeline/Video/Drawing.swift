import CoreGraphics
import CoreText
import Foundation
import ImageIO

/// Core Graphics helpers for the video frames: one bitmap format (8-bit BGRA,
/// premultiplied, sRGB) for everything pre-rendered into them. A movie's frames
/// are Rec. 709; ``SceneCompositor`` has Core Graphics convert as it draws.
enum Drawing {
	static let colorSpace: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
	static let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

	/// A transparent bitmap context of the frame format.
	static func context(width: Int, height: Int) -> CGContext? {
		CGContext(
			data: nil,
			width: max(1, width),
			height: max(1, height),
			bitsPerComponent: 8,
			bytesPerRow: 0,
			space: colorSpace,
			bitmapInfo: bitmapInfo
		)
	}

	/// Reads an image with ImageIO, upright (its EXIF orientation applied).
	static func loadImage(at url: URL) throws -> CGImage {
		guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0 else {
			throw TimelineError.unreadableImage(url, underlying: "not an image ImageIO can read")
		}
		let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
		let width = properties?[kCGImagePropertyPixelWidth] as? Int ?? 0
		let height = properties?[kCGImagePropertyPixelHeight] as? Int ?? 0
		let options: [CFString: Any] = [
			kCGImageSourceCreateThumbnailFromImageAlways: true,
			kCGImageSourceCreateThumbnailWithTransform: true,
			kCGImageSourceShouldCacheImmediately: true,
			kCGImageSourceThumbnailMaxPixelSize: max(width, height, 1)
		]
		guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
			throw TimelineError.unreadableImage(url, underlying: "cannot decode it")
		}
		return image
	}

	/// Where content of `size` lands in `rect` (both top-left based) for a fit; a
	/// covering rect extends past `rect` and is clipped by the caller.
	static func fitted(_ size: CGSize, in rect: CGRect, fit: ContentFit) -> CGRect {
		guard size.width > 0, size.height > 0, fit != .stretch else { return rect }
		let scaleX = rect.width / size.width
		let scaleY = rect.height / size.height
		let scale = fit == .cover ? max(scaleX, scaleY) : min(scaleX, scaleY)
		let width = size.width * scale
		let height = size.height * scale
		return CGRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height)
	}

	/// An image scaled into a bitmap of `size` with a fit.
	static func render(_ image: CGImage, size: CGSize, fit: ContentFit) -> CGImage? {
		guard let context = context(width: Int(size.width), height: Int(size.height)) else { return nil }
		context.interpolationQuality = .high
		let bounds = CGRect(origin: .zero, size: size)
		// Centred, so the same rect serves Core Graphics' bottom-left origin.
		context.draw(image, in: fitted(CGSize(width: image.width, height: image.height), in: bounds, fit: fit))
		return context.makeImage()
	}

	/// A round avatar: the image covering a circle, or the initials on the speaker's colour.
	static func avatar(_ image: CGImage?, diameter: Int, color: RGBAColor, name: String) -> CGImage? {
		guard let context = context(width: diameter, height: diameter) else { return nil }
		let bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
		context.addEllipse(in: bounds)
		context.clip()
		if let image {
			context.interpolationQuality = .high
			context.draw(image, in: fitted(CGSize(width: image.width, height: image.height), in: bounds, fit: .cover))
		} else {
			context.setFillColor(color.cgColor)
			context.fill(bounds)
			let font = systemFont(size: CGFloat(diameter) * 0.38)
			let line = textLine(initials(of: name), font: font, color: readableText(on: color))
			let width = lineWidth(line)
			let (ascent, descent) = lineHeight(line)
			context.textPosition = CGPoint(x: (CGFloat(diameter) - width) / 2, y: (CGFloat(diameter) - ascent - descent) / 2 + descent)
			CTLineDraw(line, context)
		}
		return context.makeImage()
	}

	/// A name plate: the text on a pill `height` high, at most `maxWidth` wide (the text is truncated to fit).
	static func plate(_ text: String, font: CTFont, textColor: RGBAColor, background: RGBAColor?, height: CGFloat, maxWidth: CGFloat) -> CGImage? {
		let padding = (height * 0.5).rounded()
		var line = textLine(text, font: font, color: textColor)
		let available = max(1, maxWidth - 2 * padding)
		if lineWidth(line) > available {
			let ellipsis = textLine("…", font: font, color: textColor)
			line = CTLineCreateTruncatedLine(line, Double(available), .end, ellipsis) ?? line
		}
		let width = min(maxWidth, (lineWidth(line) + 2 * padding).rounded(.up))
		guard let context = context(width: Int(width), height: Int(height)) else { return nil }
		if let background {
			context.setFillColor(background.cgColor)
			context.addPath(roundedRect(CGRect(x: 0, y: 0, width: width, height: height), radius: height / 2))
			context.fillPath()
		}
		let (ascent, descent) = lineHeight(line)
		context.textPosition = CGPoint(x: (width - lineWidth(line)) / 2, y: (height - ascent - descent) / 2 + descent)
		CTLineDraw(line, context)
		return context.makeImage()
	}

	/// A title: wrapped text centred vertically in a bitmap of `size`, on an optional plate.
	static func title(_ text: String, size: CGSize, font: CTFont, color: RGBAColor, background: RGBAColor?, align: TextStyle.Alignment) -> CGImage? {
		guard let context = context(width: Int(size.width), height: Int(size.height)) else { return nil }
		let fontSize = CTFontGetSize(font)
		if let background {
			context.setFillColor(background.cgColor)
			context.addPath(roundedRect(CGRect(origin: .zero, size: size), radius: min(fontSize * 0.3, size.height / 2)))
			context.fillPath()
		}
		let alignment: CTTextAlignment
		switch align {
		case .left: alignment = .left
		case .center: alignment = .center
		case .right: alignment = .right
		}
		let paragraph = withUnsafePointer(to: alignment) { pointer in
			var setting = CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: pointer)
			return CTParagraphStyleCreate(&setting, 1)
		}
		let attributed = NSAttributedString(string: text, attributes: [
			NSAttributedString.Key(kCTFontAttributeName as String): font,
			NSAttributedString.Key(kCTForegroundColorAttributeName as String): color.cgColor,
			NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paragraph
		])
		let insetX = (fontSize * 0.5).rounded()
		let insetY = (fontSize * 0.2).rounded()
		let width = max(1, size.width - 2 * insetX)
		let framesetter = CTFramesetterCreateWithAttributedString(attributed)
		let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
			framesetter,
			CFRange(location: 0, length: 0),
			nil,
			CGSize(width: width, height: .greatestFiniteMagnitude),
			nil
		)
		let height = min(suggested.height.rounded(.up) + 1, max(1, size.height - 2 * insetY))
		let path = CGPath(rect: CGRect(x: insetX, y: ((size.height - height) / 2).rounded(), width: width, height: height), transform: nil)
		CTFrameDraw(CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil), context)
		return context.makeImage()
	}

	// MARK: - Text

	/// The named font, or the bold system font (with a warning) when `name` is not installed.
	static func font(named name: String?, size: CGFloat) -> (font: CTFont, warning: String?) {
		guard let name, !name.isEmpty else { return (systemFont(size: size), nil) }
		let font = CTFontCreateWithName(name as CFString, size, nil)
		// Core Text substitutes a fallback for an unknown name; accept the font only if it answers to the name.
		let names = [CTFontCopyPostScriptName(font), CTFontCopyFamilyName(font), CTFontCopyFullName(font)].map { $0 as String }
		if names.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
			return (font, nil)
		}
		return (systemFont(size: size), "font \"\(name)\" is not installed; using the system font")
	}

	/// The bold system font.
	static func systemFont(size: CGFloat) -> CTFont {
		CTFontCreateUIFontForLanguage(.emphasizedSystem, size, nil) ?? CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil)
	}

	static func textLine(_ text: String, font: CTFont, color: RGBAColor) -> CTLine {
		let attributed = NSAttributedString(string: text, attributes: [
			NSAttributedString.Key(kCTFontAttributeName as String): font,
			NSAttributedString.Key(kCTForegroundColorAttributeName as String): color.cgColor
		])
		return CTLineCreateWithAttributedString(attributed)
	}

	static func lineWidth(_ line: CTLine) -> CGFloat {
		CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
	}

	static func lineHeight(_ line: CTLine) -> (ascent: CGFloat, descent: CGFloat) {
		var ascent: CGFloat = 0
		var descent: CGFloat = 0
		CTLineGetTypographicBounds(line, &ascent, &descent, nil)
		return (ascent, descent)
	}

	/// Black or white, whichever reads better on `background`.
	static func readableText(on background: RGBAColor) -> RGBAColor {
		background.luminance > 0.45 ? RGBAColor(red: 0.07, green: 0.07, blue: 0.07) : RGBAColor(red: 1, green: 1, blue: 1)
	}

	/// Up to two initials: "Ada Lovelace" → "AL".
	static func initials(of name: String) -> String {
		let words = name.split(whereSeparator: \.isWhitespace)
		let letters = [words.first, words.count > 1 ? words.last : nil].compactMap { $0?.first.map(String.init) }
		return letters.isEmpty ? "?" : letters.joined().uppercased()
	}

	static func roundedRect(_ rect: CGRect, radius: CGFloat) -> CGPath {
		let radius = max(0, min(radius, rect.width / 2, rect.height / 2))
		return CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
	}
}
