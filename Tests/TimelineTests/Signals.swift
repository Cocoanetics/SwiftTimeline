import CoreGraphics
import Foundation
import ImageIO
@testable import Timeline

/// Generated test signals and scratch files.
enum Signals {
	/// A sine wave; `level` is the peak amplitude in dBFS.
	static func sine(
		frequency: Double = 1000,
		level: Double,
		seconds: Double,
		sampleRate: Double = 48000,
		channels: Int = 2,
		phase: Double = 0
	) -> AudioChunk {
		let amplitude = pow(10, level / 20)
		let frames = Int((seconds * sampleRate).rounded())
		var samples = [Float](repeating: 0, count: frames)
		let step = 2 * Double.pi * frequency / sampleRate
		for index in 0..<frames {
			samples[index] = Float(amplitude * sin(step * Double(index) + phase))
		}
		return AudioChunk(channels: Array(repeating: samples, count: channels))
	}

	/// Silence.
	static func silence(seconds: Double, sampleRate: Double = 48000, channels: Int = 2) -> AudioChunk {
		AudioChunk(channelCount: channels, frameCount: Int((seconds * sampleRate).rounded()))
	}

	/// Deterministic noise-like programme material: a few detuned partials with a
	/// slow level envelope and occasional transients.
	static func programme(seconds: Double, sampleRate: Double = 48000, channels: Int = 2) -> AudioChunk {
		let frames = Int(seconds * sampleRate)
		var result = Array(repeating: [Float](repeating: 0, count: frames), count: channels)
		var state: UInt64 = 12345
		for index in 0..<frames {
			let time = Double(index) / sampleRate
			let envelope = 0.5 + 0.4 * sin(2 * Double.pi * 0.3 * time)
			var value = 0.3 * sin(2 * Double.pi * 220 * time) + 0.2 * sin(2 * Double.pi * 331 * time) + 0.1 * sin(2 * Double.pi * 4410 * time)
			state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
			value += Double(Int64(bitPattern: state >> 1) % 1000) / 1000 * 0.05
			if index % Int(sampleRate * 0.75) < 40 {
				value += 0.9
			}
			for channel in 0..<channels {
				result[channel][index] = Float(value * envelope * (channel == 0 ? 1 : 0.9))
			}
		}
		return AudioChunk(channels: result)
	}

	/// Joins chunks end to end.
	static func concatenate(_ chunks: [AudioChunk]) -> AudioChunk {
		var channels = Array(repeating: [Float](), count: chunks[0].channelCount)
		for chunk in chunks {
			for index in channels.indices {
				channels[index] += chunk.channels[index]
			}
		}
		return AudioChunk(channels: channels)
	}

	/// Writes a float WAV (lossless for these signals).
	@discardableResult
	static func writeWAV(_ chunk: AudioChunk, to url: URL, sampleRate: Double = 48000, format: PCMFileWriter.SampleFormat = .float32) throws -> URL {
		let writer = try PCMFileWriter(url: url, container: .wav, format: format, sampleRate: sampleRate, channelCount: chunk.channelCount)
		try writer.write(chunk)
		try writer.finishSynchronously()
		return url
	}

	/// Writes a PNG of one colour (sRGB).
	@discardableResult
	static func writePNG(red: Int, green: Int, blue: Int, width: Int = 64, height: Int = 64, to url: URL) throws -> URL {
		let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
		guard let context = CGContext(
			data: nil,
			width: width,
			height: height,
			bitsPerComponent: 8,
			bytesPerRow: 0,
			space: space,
			bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
		) else {
			throw TimelineError.writeFailed(url, underlying: "no bitmap context")
		}
		context.setFillColor(CGColor(srgbRed: CGFloat(red) / 255, green: CGFloat(green) / 255, blue: CGFloat(blue) / 255, alpha: 1))
		context.fill(CGRect(x: 0, y: 0, width: width, height: height))
		guard let image = context.makeImage(),
		      let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
			throw TimelineError.writeFailed(url, underlying: "cannot create a PNG")
		}
		CGImageDestinationAddImage(destination, image, nil)
		guard CGImageDestinationFinalize(destination) else {
			throw TimelineError.writeFailed(url, underlying: "cannot write the PNG")
		}
		return url
	}

	/// The temporary directory a file sink writes in until it is finished.
	static func pendingDirectory(of sink: any AudioSink) -> URL? {
		let pending = (sink as? PCMFileWriter)?.pending ?? (sink as? AVAudioFileSink)?.pending ?? (sink as? MPEG4AudioSink)?.pending
		return pending?.url.deletingLastPathComponent()
	}

	/// A fresh scratch directory.
	static func temporaryDirectory() throws -> URL {
		let url = FileManager.default.temporaryDirectory.appendingPathComponent("SwiftTimelineTests-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
		return url
	}
}
