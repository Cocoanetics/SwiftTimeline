import AVFoundation
import Foundation

/// Writes a Core Audio codec through `AVAudioFile`: Apple Lossless in CAF, or FLAC.
final class AVAudioFileSink: AudioSink {
	enum Codec {
		case appleLossless
		case flac
	}

	private var file: AVAudioFile?
	private let url: URL
	private let channelCount: Int

	init(url: URL, codec: Codec, sampleRate: Double, channelCount: Int, bitDepth: Int) throws {
		self.url = url
		self.channelCount = channelCount
		try? FileManager.default.removeItem(at: url)
		let settings: [String: Any] = [
			AVFormatIDKey: codec == .appleLossless ? kAudioFormatAppleLossless : kAudioFormatFLAC,
			AVSampleRateKey: sampleRate,
			AVNumberOfChannelsKey: channelCount,
			AVEncoderBitDepthHintKey: min(bitDepth, 24)
		]
		do {
			file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
		} catch {
			let name = codec == .appleLossless ? "Apple Lossless" : "FLAC"
			throw TimelineError.encoderUnavailable("Core Audio cannot write \(name) here: \(error.localizedDescription)")
		}
	}

	func write(_ chunk: AudioChunk) throws {
		guard let file else { return }
		let frames = chunk.frameCount
		guard frames > 0 else { return }
		guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(frames)),
		      let data = buffer.floatChannelData else {
			throw TimelineError.writeFailed(url, underlying: "cannot allocate a buffer")
		}
		buffer.frameLength = AVAudioFrameCount(frames)
		for channel in 0..<channelCount {
			chunk.channels[channel].withUnsafeBufferPointer { source in
				data[channel].update(from: source.baseAddress!, count: frames)
			}
		}
		do {
			try file.write(from: buffer)
		} catch {
			throw TimelineError.writeFailed(url, underlying: error.localizedDescription)
		}
	}

	func finish() async throws {
		close()
	}

	func cancel() async {
		guard file != nil else { return }
		close()
		try? FileManager.default.removeItem(at: url)
	}

	private func close() {
		if #available(macOS 15, iOS 18, *) {
			file?.close()
		}
		// Releasing the file also finalises it on older systems.
		file = nil
	}
}
