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
	let pending: PendingFile
	private let channelCount: Int
	private var framesWritten: Int64 = 0

	init(url: URL, codec: Codec, sampleRate: Double, channelCount: Int, bitDepth: Int) throws {
		self.url = url
		self.channelCount = channelCount
		pending = try PendingFile(replacing: url)
		let settings: [String: Any] = [
			AVFormatIDKey: codec == .appleLossless ? kAudioFormatAppleLossless : kAudioFormatFLAC,
			AVSampleRateKey: sampleRate,
			AVNumberOfChannelsKey: channelCount,
			AVEncoderBitDepthHintKey: min(bitDepth, 24)
		]
		do {
			file = try AVAudioFile(forWriting: pending.url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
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
		framesWritten += Int64(frames)
	}

	func finish() async throws {
		guard file != nil else { return }
		// Core Audio reports no error on closing, neither when the disk is full nor
		// for a FLAC shorter than one of its blocks (4608 frames), which comes out as
		// zeros. Whether the audio is there only shows when the file is read. To find
		// the end of a long FLAC, Core Audio reads all of it, which takes seconds: on a
		// queue of its own (``BlockingWork``).
		let isComplete = try await BlockingWork.run("file") { cancellation in
			self.close()
			try cancellation.check()
			return Self.holds(self.framesWritten, at: self.pending.url)
		}
		guard isComplete else {
			throw TimelineError.writeFailed(url, underlying: "Core Audio did not store all \(framesWritten) frames: the disk is full, or a FLAC has less than 4608")
		}
		try pending.commit()
	}

	/// Whether the closed file has as many frames as were written, and its audio
	/// reaches to the last one. The length alone can be right when the end is missing:
	/// closing writes the last packets, for which the disk may have no room, and then
	/// the length, for which there is room at the start of the file.
	static func holds(_ frames: Int64, at url: URL) -> Bool {
		guard let file = try? AVAudioFile(forReading: url), file.length == frames else { return false }
		guard frames > 0 else { return true }
		guard let last = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 1) else { return false }
		file.framePosition = frames - 1
		return (try? file.read(into: last)) != nil && last.frameLength == 1
	}

	func cancel() async {
		close()
		pending.discard()
	}

	private func close() {
		if #available(macOS 15, iOS 18, *) {
			file?.close()
		}
		// Releasing the file also finalises it on older systems.
		file = nil
	}
}
