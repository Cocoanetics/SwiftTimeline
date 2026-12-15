import AVFoundation
import Foundation

/// Reads any audio file Core Audio can decode (WAV, AIFF, CAF, M4A, MP3, FLAC …)
/// as de-interleaved float chunks.
public final class AudioFileReader {
	private let file: AVAudioFile
	private let buffer: AVAudioPCMBuffer
	private let url: URL

	/// The file's sample rate in Hz.
	public let sampleRate: Double
	/// The file's channel count.
	public let channelCount: Int
	/// The file's length in frames.
	public let frameCount: Int64
	/// The file's channel layout, when it declares one.
	public let channelLayout: AVAudioChannelLayout?

	/// Opens a file for reading.
	public init(url: URL, chunkFrames: Int = 65536) throws {
		self.url = url
		do {
			file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
		} catch {
			throw TimelineError.unreadableAudio(url, underlying: error.localizedDescription)
		}
		let format = file.processingFormat
		sampleRate = format.sampleRate
		channelCount = Int(format.channelCount)
		frameCount = file.length
		channelLayout = file.fileFormat.channelLayout
		guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunkFrames)) else {
			throw TimelineError.unreadableAudio(url, underlying: "cannot allocate a read buffer")
		}
		self.buffer = buffer
	}

	/// The duration in seconds.
	public var duration: Double { Double(frameCount) / sampleRate }

	/// Restarts reading at the first frame.
	public func rewind() {
		file.framePosition = 0
	}

	/// Reads the next chunk, or `nil` at the end of the file.
	public func read() throws -> AudioChunk? {
		// Reading at the end throws eofErr on current systems instead of returning nothing.
		guard file.framePosition < file.length else { return nil }
		do {
			try file.read(into: buffer)
		} catch let error as NSError where error.domain == NSOSStatusErrorDomain && error.code == -39 {
			return nil
		} catch {
			throw TimelineError.unreadableAudio(url, underlying: error.localizedDescription)
		}
		let frames = Int(buffer.frameLength)
		guard frames > 0, let data = buffer.floatChannelData else { return nil }
		var channels: [[Float]] = []
		channels.reserveCapacity(channelCount)
		for channel in 0..<channelCount {
			channels.append(Array(UnsafeBufferPointer(start: data[channel], count: frames)))
		}
		return AudioChunk(channels: channels)
	}

	/// Reads the whole file into one chunk.
	public func readAll() throws -> AudioChunk {
		rewind()
		var channels = Array(repeating: [Float](), count: channelCount)
		while let chunk = try read() {
			for index in channels.indices {
				channels[index].append(contentsOf: chunk.channels[index])
			}
		}
		return AudioChunk(channels: channels)
	}
}
