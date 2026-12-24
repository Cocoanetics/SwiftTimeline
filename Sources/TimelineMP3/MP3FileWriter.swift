import Foundation
import Timeline

/// Writes MP3 (MPEG-1 Layer III, CBR) with LAME, preceded by an ID3v2.3 tag
/// carrying the tags, cover art and chapters.
public final class MP3FileWriter: AudioSink {
	/// Encoding presets.
	public enum Preset: Sendable, Equatable {
		/// 192 kbps CBR stereo — the archive/store master.
		case store
		/// 96 kbps CBR mono — the lightweight web/podcast feed copy.
		case web
		/// Any CBR bitrate (kbps), mono or stereo.
		case custom(bitrate: Int, mono: Bool)

		public var bitrate: Int {
			switch self {
			case .store: return 192
			case .web: return 96
			case .custom(let bitrate, _): return bitrate
			}
		}

		public var isMono: Bool {
			switch self {
			case .store: return false
			case .web: return true
			case .custom(_, let mono): return mono
			}
		}
	}

	private let lame: LAMELibrary
	private let encoder: LAMELibrary.Handle
	private let handle: FileHandle
	private let url: URL
	let pending: PendingFile
	private let inputChannels: Int
	private let mono: Bool
	private var finished = false

	/// Whether LAME can be loaded on this machine.
	public static var isAvailable: Bool {
		(try? LAMELibrary()) != nil
	}

	/// The loaded LAME's version, or `nil` when it is not installed.
	public static var lameVersion: String? {
		(try? LAMELibrary())?.versionString
	}

	/// Prepares the encoder and starts the file with the ID3 tag, in a temporary
	/// place. It comes to `url` when it is finished; a file that is there stays as it
	/// is until then.
	public init(url: URL, sampleRate: Double, channelCount: Int, preset: Preset = .store, metadata: OutputMetadata = OutputMetadata()) throws {
		// MP3 carries one or two channels. Dropping the rest would lose centre
		// dialogue and surrounds, so refuse before anything is written.
		guard (1...2).contains(channelCount) else {
			throw TimelineError.unsupportedOutput("MP3 holds mono or stereo; downmix the \(channelCount)-channel input to stereo first")
		}
		lame = try LAMELibrary()
		pending = try PendingFile(replacing: url)
		self.url = url
		inputChannels = channelCount
		mono = preset.isMono || channelCount == 1
		let validRates: Set<Int> = [32000, 44100, 48000]
		let inputRate = Int(sampleRate.rounded())
		guard let encoder = lame.initialize() else {
			throw TimelineError.encoderUnavailable("LAME could not create an encoder")
		}
		self.encoder = encoder
		_ = lame.setInSampleRate(encoder, Int32(inputRate))
		_ = lame.setOutSampleRate(encoder, Int32(validRates.contains(inputRate) ? inputRate : 44100))
		_ = lame.setChannelCount(encoder, mono ? 1 : 2)
		_ = lame.setMode(encoder, mono ? LAMELibrary.modeMono : LAMELibrary.modeJointStereo)
		_ = lame.setVBR(encoder, LAMELibrary.vbrOff)
		_ = lame.setBitrate(encoder, Int32(preset.bitrate))
		_ = lame.setQuality(encoder, 2)
		// No Xing/Info frame: CBR needs none, and leaving it out keeps the output reproducible.
		_ = lame.setWriteVBRTag(encoder, 0)
		guard lame.initParameters(encoder) >= 0 else {
			_ = lame.close(encoder)
			throw TimelineError.encoderUnavailable("LAME rejected \(preset.bitrate) kbps \(mono ? "mono" : "stereo") at \(inputRate) Hz")
		}
		guard FileManager.default.createFile(atPath: pending.url.path, contents: nil) else {
			_ = lame.close(encoder)
			throw TimelineError.writeFailed(url, underlying: "cannot create the file")
		}
		do {
			let output = try FileHandle(forWritingTo: pending.url)
			try output.write(contentsOf: ID3Tag.make(metadata))
			// Last: once every property is set, `deinit` runs too, and closes the encoder again.
			handle = output
		} catch {
			_ = lame.close(encoder)
			throw TimelineError.writeFailed(url, underlying: error.localizedDescription)
		}
	}

	deinit {
		if !finished {
			_ = lame.close(encoder)
			try? handle.close()
		}
	}

	public func write(_ chunk: AudioChunk) throws {
		let frames = chunk.frameCount
		guard frames > 0 else { return }
		var left = chunk.channels[0]
		var right = inputChannels > 1 ? chunk.channels[1] : left
		if mono, inputChannels > 1 {
			for index in 0..<frames {
				left[index] = (left[index] + right[index]) * 0.5
			}
			right = left
		}
		var output = [UInt8](repeating: 0, count: frames * 5 / 4 + 7200)
		let capacity = Int32(output.count)
		let written = left.withUnsafeBufferPointer { leftPointer in
			right.withUnsafeBufferPointer { rightPointer in
				output.withUnsafeMutableBufferPointer { outputPointer in
					lame.encodeFloat(encoder, leftPointer.baseAddress, rightPointer.baseAddress, Int32(frames), outputPointer.baseAddress, capacity)
				}
			}
		}
		guard written >= 0 else {
			throw TimelineError.writeFailed(url, underlying: "LAME encoding failed (\(written))")
		}
		try append(output, count: Int(written))
	}

	public func finish() async throws {
		guard !finished else { return }
		finished = true
		var output = [UInt8](repeating: 0, count: 7200)
		let capacity = Int32(output.count)
		let written = output.withUnsafeMutableBufferPointer { lame.flush(encoder, $0.baseAddress, capacity) }
		_ = lame.close(encoder)
		guard written >= 0 else {
			throw TimelineError.writeFailed(url, underlying: "LAME encoding failed (\(written))")
		}
		try append(output, count: Int(written))
		do {
			try handle.close()
		} catch {
			throw TimelineError.writeFailed(url, underlying: error.localizedDescription)
		}
		try pending.commit()
	}

	/// Removes what has been written, unless the file is finished. A file that was
	/// at the destination before stays.
	public func cancel() async {
		if !finished {
			finished = true
			_ = lame.close(encoder)
		}
		try? handle.close()
		pending.discard()
	}

	private func append(_ bytes: [UInt8], count: Int) throws {
		guard count > 0 else { return }
		do {
			try handle.write(contentsOf: bytes[0..<count])
		} catch {
			throw TimelineError.writeFailed(url, underlying: error.localizedDescription)
		}
	}
}
