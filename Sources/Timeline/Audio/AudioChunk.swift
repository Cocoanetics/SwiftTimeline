import Foundation

/// A block of de-interleaved 32-bit float samples, one array per channel.
public struct AudioChunk: Sendable, Equatable {
	/// Samples per channel; every array has ``frameCount`` elements.
	public var channels: [[Float]]

	public init(channels: [[Float]]) {
		self.channels = channels
	}

	/// A silent chunk.
	public init(channelCount: Int, frameCount: Int) {
		channels = Array(repeating: [Float](repeating: 0, count: frameCount), count: channelCount)
	}

	public var channelCount: Int { channels.count }
	public var frameCount: Int { channels.first?.count ?? 0 }

	/// The samples interleaved frame by frame (`L R L R …`).
	public func interleaved() -> [Float] {
		let count = channelCount
		let frames = frameCount
		if count == 1 { return channels[0] }
		var result = [Float](repeating: 0, count: frames * count)
		for (channelIndex, samples) in channels.enumerated() {
			var index = channelIndex
			for sample in samples {
				result[index] = sample
				index += count
			}
		}
		return result
	}

	/// Builds a chunk from interleaved samples.
	public init(interleaved samples: [Float], channelCount: Int) {
		let frames = samples.count / channelCount
		var channels = Array(repeating: [Float](repeating: 0, count: frames), count: channelCount)
		for channel in 0..<channelCount {
			var index = channel
			for frame in 0..<frames {
				channels[channel][frame] = samples[index]
				index += channelCount
			}
		}
		self.channels = channels
	}

	/// The largest absolute sample value.
	public var peak: Float {
		var result: Float = 0
		for samples in channels {
			for sample in samples {
				result = max(result, abs(sample))
			}
		}
		return result
	}
}

/// Somewhere audio is written to, chunk by chunk.
///
/// Every chunk has the channel count and sample rate the sink was created with.
public protocol AudioSink: AnyObject {
	/// Appends a chunk.
	///
	/// A write may block its thread until the encoder takes more data (the `.m4a`
	/// writer does), so ``MixRenderer`` and ``Mastering`` write from a dispatch
	/// queue of their own, outside any task, rather than from Swift's cooperative
	/// thread pool. `Task.checkCancellation()` therefore never throws in here; the
	/// render itself checks before every block, and before it finishes the sink,
	/// whether its task was cancelled.
	func write(_ chunk: AudioChunk) throws
	/// Completes the file. No writes may follow.
	///
	/// The library's file sinks put it at its destination here, in one step, unless
	/// their task has been cancelled: then they throw `CancellationError`.
	func finish() async throws
	/// Gives up the output. Nothing may follow.
	///
	/// ``MixRenderer`` and ``Mastering`` call this when a render is cancelled or
	/// fails, still in its task and also when it was ``finish()`` that failed.
	/// ``Mastering`` calls it, too, for a pass it is about to repeat. The library's
	/// file sinks remove what they have written; the file at their destination stays
	/// as it was. The default does nothing.
	func cancel() async
}

extension AudioSink {
	public func cancel() async {}
}

/// Collects everything written into memory (tests, small renders).
public final class MemoryAudioSink: AudioSink {
	public private(set) var channels: [[Float]]
	public private(set) var isFinished = false

	public init(channelCount: Int) {
		channels = Array(repeating: [], count: channelCount)
	}

	public func write(_ chunk: AudioChunk) throws {
		for index in channels.indices {
			channels[index].append(contentsOf: chunk.channels[index])
		}
	}

	public func finish() async throws {
		isFinished = true
	}

	/// Everything written, as one chunk.
	public var chunk: AudioChunk { AudioChunk(channels: channels) }
}
