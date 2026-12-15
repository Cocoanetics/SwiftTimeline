import Foundation

/// A gain, written in JSON either as a linear factor (`0.5`) or in decibels (`"-6 dB"`).
///
/// ClawdCast writes linear factors; the decibel form is an extension.
public enum Gain: Codable, Sendable, Equatable {
	case linear(Double)
	case decibels(Double)

	/// Unity gain.
	public static let unity = Gain.linear(1)

	/// The linear factor.
	public var linear: Double {
		switch self {
		case .linear(let value): return value
		case .decibels(let value): return pow(10, value / 20)
		}
	}

	/// The gain in decibels.
	public var decibels: Double {
		switch self {
		case .linear(let value): return 20 * log10(value)
		case .decibels(let value): return value
		}
	}

	public init(from decoder: any Decoder) throws {
		let container = try decoder.singleValueContainer()
		if let number = try? container.decode(Double.self) {
			self = .linear(number)
			return
		}
		let string = try container.decode(String.self)
		guard let gain = Gain(parsing: string) else {
			throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not a gain: \"\(string)\" (use a number or \"-6 dB\")")
		}
		self = gain
	}

	/// Parses `"0.5"`, `"-6dB"` or `"-6 dB"`.
	public init?(parsing string: String) {
		let trimmed = string.trimmingCharacters(in: .whitespaces)
		if trimmed.lowercased().hasSuffix("db") {
			let number = trimmed.dropLast(2).trimmingCharacters(in: .whitespaces)
			guard let value = Double(number) else { return nil }
			self = .decibels(value)
		} else if let value = Double(trimmed) {
			self = .linear(value)
		} else {
			return nil
		}
	}

	public func encode(to encoder: any Encoder) throws {
		var container = encoder.singleValueContainer()
		switch self {
		case .linear(let value): try container.encode(value)
		case .decibels(let value): try container.encode("\(value) dB")
		}
	}
}

/// Any JSON value, kept as written.
public enum JSONValue: Codable, Sendable, Equatable {
	case null
	case bool(Bool)
	case number(Double)
	case string(String)
	case array([JSONValue])
	case object([String: JSONValue])

	public init(from decoder: any Decoder) throws {
		let container = try decoder.singleValueContainer()
		if container.decodeNil() {
			self = .null
		} else if let value = try? container.decode(Bool.self) {
			self = .bool(value)
		} else if let value = try? container.decode(Double.self) {
			self = .number(value)
		} else if let value = try? container.decode(String.self) {
			self = .string(value)
		} else if let value = try? container.decode([JSONValue].self) {
			self = .array(value)
		} else {
			self = .object(try container.decode([String: JSONValue].self))
		}
	}

	public func encode(to encoder: any Encoder) throws {
		var container = encoder.singleValueContainer()
		switch self {
		case .null: try container.encodeNil()
		case .bool(let value): try container.encode(value)
		case .number(let value): try container.encode(value)
		case .string(let value): try container.encode(value)
		case .array(let value): try container.encode(value)
		case .object(let value): try container.encode(value)
		}
	}

	/// Reads a policy-style switch: `true`, a non-zero number, a string other than
	/// `false`/`off`/`no`/`none`, or an object (settings imply "on").
	public var isEnabled: Bool {
		switch self {
		case .null: return false
		case .bool(let value): return value
		case .number(let value): return value != 0
		case .string(let value): return !["false", "off", "no", "none", "0", ""].contains(value.lowercased())
		case .array(let value): return !value.isEmpty
		case .object(let value): return (value["enabled"]?.isEnabled) ?? true
		}
	}
}
