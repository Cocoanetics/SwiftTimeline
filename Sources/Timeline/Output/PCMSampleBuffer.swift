import CoreMedia
import Foundation

/// Float PCM as Core Media sample buffers, the input of the AAC encoders.
enum PCMSampleBuffer {
	/// Interleaved 32-bit float at `sampleRate` with `channelCount` channels.
	static func formatDescription(sampleRate: Double, channelCount: Int, url: URL) throws -> CMAudioFormatDescription {
		var asbd = AudioStreamBasicDescription(
			mSampleRate: sampleRate,
			mFormatID: kAudioFormatLinearPCM,
			mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
			mBytesPerPacket: UInt32(4 * channelCount),
			mFramesPerPacket: 1,
			mBytesPerFrame: UInt32(4 * channelCount),
			mChannelsPerFrame: UInt32(channelCount),
			mBitsPerChannel: 32,
			mReserved: 0
		)
		var description: CMAudioFormatDescription?
		CMAudioFormatDescriptionCreate(
			allocator: nil,
			asbd: &asbd,
			layoutSize: 0,
			layout: nil,
			magicCookieSize: 0,
			magicCookie: nil,
			extensions: nil,
			formatDescriptionOut: &description
		)
		guard let description else {
			throw TimelineError.writeFailed(url, underlying: "cannot describe the PCM input")
		}
		return description
	}

	/// A chunk as a sample buffer that starts at `frame` (at the format's sample rate).
	static func make(_ chunk: AudioChunk, format: CMAudioFormatDescription, at frame: Int64, sampleRate: Double, url: URL) throws -> CMSampleBuffer {
		let interleaved = chunk.interleaved()
		let byteCount = interleaved.count * MemoryLayout<Float>.size
		var blockBuffer: CMBlockBuffer?
		var status = CMBlockBufferCreateWithMemoryBlock(
			allocator: kCFAllocatorDefault,
			memoryBlock: nil,
			blockLength: byteCount,
			blockAllocator: kCFAllocatorDefault,
			customBlockSource: nil,
			offsetToData: 0,
			dataLength: byteCount,
			flags: 0,
			blockBufferOut: &blockBuffer
		)
		guard status == noErr, let blockBuffer else {
			throw TimelineError.writeFailed(url, underlying: "cannot allocate a sample buffer (\(status))")
		}
		status = interleaved.withUnsafeBytes { bytes in
			CMBlockBufferReplaceDataBytes(with: bytes.baseAddress!, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: byteCount)
		}
		guard status == noErr else {
			throw TimelineError.writeFailed(url, underlying: "cannot fill a sample buffer (\(status))")
		}
		var sampleBuffer: CMSampleBuffer?
		status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
			allocator: kCFAllocatorDefault,
			dataBuffer: blockBuffer,
			formatDescription: format,
			sampleCount: chunk.frameCount,
			presentationTimeStamp: CMTime(value: frame, timescale: CMTimeScale(sampleRate)),
			packetDescriptions: nil,
			sampleBufferOut: &sampleBuffer
		)
		guard status == noErr, let sampleBuffer else {
			throw TimelineError.writeFailed(url, underlying: "cannot create a sample buffer (\(status))")
		}
		return sampleBuffer
	}
}
