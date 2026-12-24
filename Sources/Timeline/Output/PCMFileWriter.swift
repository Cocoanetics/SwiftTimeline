import Foundation

/// Writes uncompressed PCM as WAV (RIFF, little-endian) or AIFF (big-endian).
///
/// The writer emits nothing but the sample data and the format header — no
/// timestamps, no encoder strings — so the same samples always produce the same
/// bytes. 16-bit output is dithered with TPDF noise from a fixed-seed generator,
/// which keeps it deterministic too.
public final class PCMFileWriter: AudioSink {
	/// The container.
	public enum Container: Sendable {
		case wav
		case aiff
	}

	/// The sample encoding.
	public enum SampleFormat: Sendable, Equatable {
		case int16
		case int24
		case float32

		/// Bits per sample.
		public var bits: Int {
			switch self {
			case .int16: return 16
			case .int24: return 24
			case .float32: return 32
			}
		}

		/// The format for a bit depth: 16, 24 or 32 (float).
		public init?(bitDepth: Int) {
			switch bitDepth {
			case 16: self = .int16
			case 24: self = .int24
			case 32: self = .float32
			default: return nil
			}
		}
	}

	private let url: URL
	let pending: PendingFile
	private let container: Container
	private let format: SampleFormat
	private let sampleRate: Double
	private let channelCount: Int
	private let handle: FileHandle
	private var dataBytes: UInt64 = 0
	private var frames: UInt64 = 0
	private var ditherState: UInt64 = 0x9E37_79B9_7F4A_7C15
	private var finished = false

	/// Starts the file with a provisional header, in a temporary place. It comes to
	/// `url` when it is finished; a file that is there stays as it is until then.
	public init(url: URL, container: Container, format: SampleFormat = .int24, sampleRate: Double, channelCount: Int) throws {
		if container == .aiff, format == .float32 {
			throw TimelineError.unsupportedOutput("AIFF output supports 16 or 24 bits; use WAV or CAF for 32-bit float")
		}
		self.url = url
		self.container = container
		self.format = format
		self.sampleRate = sampleRate
		self.channelCount = channelCount
		pending = try PendingFile(replacing: url)
		guard FileManager.default.createFile(atPath: pending.url.path, contents: nil) else {
			throw TimelineError.writeFailed(url, underlying: "cannot create the file")
		}
		do {
			handle = try FileHandle(forWritingTo: pending.url)
			try handle.write(contentsOf: header())
		} catch {
			throw TimelineError.writeFailed(url, underlying: error.localizedDescription)
		}
	}

	deinit {
		try? handle.close()
	}

	public func write(_ chunk: AudioChunk) throws {
		precondition(chunk.channelCount == channelCount, "chunk has \(chunk.channelCount) channels, writer \(channelCount)")
		let frameCount = chunk.frameCount
		guard frameCount > 0 else { return }
		let bytesPerSample = format.bits / 8
		var bytes = [UInt8](repeating: 0, count: frameCount * channelCount * bytesPerSample)
		let bigEndian = container == .aiff
		var offset = 0
		for frame in 0..<frameCount {
			for channel in 0..<channelCount {
				let sample = chunk.channels[channel][frame]
				switch format {
				case .int16:
					let value = UInt16(bitPattern: quantize16(sample))
					if bigEndian {
						bytes[offset] = UInt8(value >> 8)
						bytes[offset + 1] = UInt8(value & 0xFF)
					} else {
						bytes[offset] = UInt8(value & 0xFF)
						bytes[offset + 1] = UInt8(value >> 8)
					}
				case .int24:
					let value = UInt32(bitPattern: Self.quantize24(sample))
					if bigEndian {
						bytes[offset] = UInt8((value >> 16) & 0xFF)
						bytes[offset + 1] = UInt8((value >> 8) & 0xFF)
						bytes[offset + 2] = UInt8(value & 0xFF)
					} else {
						bytes[offset] = UInt8(value & 0xFF)
						bytes[offset + 1] = UInt8((value >> 8) & 0xFF)
						bytes[offset + 2] = UInt8((value >> 16) & 0xFF)
					}
				case .float32:
					let value = sample.bitPattern
					bytes[offset] = UInt8(value & 0xFF)
					bytes[offset + 1] = UInt8((value >> 8) & 0xFF)
					bytes[offset + 2] = UInt8((value >> 16) & 0xFF)
					bytes[offset + 3] = UInt8(value >> 24)
				}
				offset += bytesPerSample
			}
		}
		do {
			try handle.write(contentsOf: bytes)
		} catch {
			throw TimelineError.writeFailed(url, underlying: error.localizedDescription)
		}
		dataBytes += UInt64(bytes.count)
		frames += UInt64(frameCount)
	}

	public func finish() async throws {
		try finishSynchronously()
	}

	/// Completes the file, and puts it in place, without suspending.
	public func finishSynchronously() throws {
		guard !finished else { return }
		finished = true
		do {
			if container == .aiff, dataBytes % 2 == 1 {
				try handle.write(contentsOf: [UInt8(0)])
			}
			guard dataBytes + 64 < UInt64(UInt32.max) else {
				throw TimelineError.writeFailed(url, underlying: "longer than the 4 GB \(container == .wav ? "WAV" : "AIFF") limit; use CAF")
			}
			try handle.seek(toOffset: 0)
			try handle.write(contentsOf: header())
			try handle.close()
		} catch let error as TimelineError {
			throw error
		} catch {
			throw TimelineError.writeFailed(url, underlying: error.localizedDescription)
		}
		try pending.commit()
	}

	/// Removes what has been written, unless the file is finished. A file that was
	/// at the destination before stays.
	public func cancel() async {
		finished = true
		try? handle.close()
		pending.discard()
	}

	// MARK: - Quantisation

	/// Rounds to 24-bit, clipping at full scale.
	static func quantize24(_ sample: Float) -> Int32 {
		let scaled = (Double(sample) * 8_388_608).rounded()
		return Int32(min(max(scaled, -8_388_608), 8_388_607))
	}

	/// Uniform noise in -0.5…0.5 from xorshift64* with a fixed seed: deterministic dither.
	private func nextDither() -> Double {
		ditherState ^= ditherState >> 12
		ditherState ^= ditherState << 25
		ditherState ^= ditherState >> 27
		let value = ditherState &* 0x2545_F491_4F6C_DD1D
		return Double(value >> 11) / Double(UInt64(1) << 53) - 0.5
	}

	private func quantize16(_ sample: Float) -> Int16 {
		let dither = nextDither() - nextDither()
		let scaled = (Double(sample) * 32768 + dither).rounded()
		return Int16(min(max(scaled, -32768), 32767))
	}

	// MARK: - Headers

	private func header() -> [UInt8] {
		switch container {
		case .wav: return wavHeader()
		case .aiff: return aiffHeader()
		}
	}

	private func wavHeader() -> [UInt8] {
		let bytesPerSample = format.bits / 8
		let blockAlign = channelCount * bytesPerSample
		let extensible = channelCount > 2
		let isFloat = format == .float32
		var fmt = ByteWriter(bigEndian: false)
		fmt.uint16(extensible ? 0xFFFE : (isFloat ? 3 : 1))
		fmt.uint16(UInt16(channelCount))
		fmt.uint32(UInt32(sampleRate))
		fmt.uint32(UInt32(sampleRate) * UInt32(blockAlign))
		fmt.uint16(UInt16(blockAlign))
		fmt.uint16(UInt16(format.bits))
		if extensible {
			fmt.uint16(22)
			fmt.uint16(UInt16(format.bits))
			fmt.uint32(Self.channelMask(channelCount))
			// KSDATAFORMAT_SUBTYPE_PCM / _IEEE_FLOAT GUID.
			fmt.bytes([isFloat ? 0x03 : 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00, 0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71])
		}
		var out = ByteWriter(bigEndian: false)
		let factSize = isFloat ? 12 : 0
		out.ascii("RIFF")
		out.uint32(UInt32(truncatingIfNeeded: 4 + 8 + fmt.data.count + factSize + 8 + Int(dataBytes)))
		out.ascii("WAVE")
		out.ascii("fmt ")
		out.uint32(UInt32(fmt.data.count))
		out.bytes(fmt.data)
		if isFloat {
			out.ascii("fact")
			out.uint32(4)
			out.uint32(UInt32(truncatingIfNeeded: frames))
		}
		out.ascii("data")
		out.uint32(UInt32(truncatingIfNeeded: dataBytes))
		return out.data
	}

	private func aiffHeader() -> [UInt8] {
		var out = ByteWriter(bigEndian: true)
		let padded = dataBytes + dataBytes % 2
		out.ascii("FORM")
		out.uint32(UInt32(truncatingIfNeeded: 4 + 8 + 18 + 8 + 8 + Int(padded)))
		out.ascii("AIFF")
		out.ascii("COMM")
		out.uint32(18)
		out.uint16(UInt16(channelCount))
		out.uint32(UInt32(truncatingIfNeeded: frames))
		out.uint16(UInt16(format.bits))
		out.bytes(Self.extended80(sampleRate))
		out.ascii("SSND")
		out.uint32(UInt32(truncatingIfNeeded: 8 + Int(dataBytes)))
		out.uint32(0)
		out.uint32(0)
		return out.data
	}

	static func channelMask(_ channels: Int) -> UInt32 {
		switch channels {
		case 1: return 0x4
		case 2: return 0x3
		case 6: return 0x3F
		default: return 0
		}
	}

	/// An IEEE 754 80-bit extended float (AIFF's sample-rate field).
	static func extended80(_ value: Double) -> [UInt8] {
		guard value > 0 else { return [UInt8](repeating: 0, count: 10) }
		let exponent = Int(floor(log2(value)))
		let mantissa = UInt64(value * pow(2, Double(63 - exponent)))
		let biased = UInt16(16383 + exponent)
		var bytes = [UInt8(biased >> 8), UInt8(biased & 0xFF)]
		for shift in stride(from: 56, through: 0, by: -8) {
			bytes.append(UInt8((mantissa >> UInt64(shift)) & 0xFF))
		}
		return bytes
	}
}

/// Appends integers in a fixed byte order.
struct ByteWriter {
	var data: [UInt8] = []
	let bigEndian: Bool

	init(bigEndian: Bool) {
		self.bigEndian = bigEndian
	}

	mutating func uint8(_ value: UInt8) {
		data.append(value)
	}

	mutating func uint16(_ value: UInt16) {
		if bigEndian {
			data += [UInt8(value >> 8), UInt8(value & 0xFF)]
		} else {
			data += [UInt8(value & 0xFF), UInt8(value >> 8)]
		}
	}

	mutating func uint32(_ value: UInt32) {
		let bytes = [UInt8(value >> 24), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]
		data += bigEndian ? bytes : bytes.reversed()
	}

	mutating func bytes(_ values: [UInt8]) {
		data += values
	}

	mutating func ascii(_ string: String) {
		data += Array(string.utf8)
	}
}
