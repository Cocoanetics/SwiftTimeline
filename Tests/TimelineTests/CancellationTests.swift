import Foundation
import os
import Testing
@testable import Timeline

/// Cancelling the task of a mix or a mastering run stops it before its next block,
/// and it takes its partial output file away.
///
/// The tests cancel at points they control, not after a time: in the middle of the
/// first write to the render's sink, or before the render starts. A render that
/// misses the cancellation runs on to its end, which its result and its sink show.
@Suite("Cancellation")
struct CancellationTests {
	/// A call a render made to its sink.
	enum SinkCall {
		case write, finish, cancel
	}

	/// Notes the calls, passes them on to a sink, and cancels the render in the
	/// middle of its first write.
	final class CancellingSink: AudioSink {
		private let target: any AudioSink
		private let calls: OSAllocatedUnfairLock<[SinkCall]>
		private let cancelRender: @Sendable () -> Void

		init(_ target: any AudioSink, calls: OSAllocatedUnfairLock<[SinkCall]>, cancelRender: @escaping @Sendable () -> Void) {
			self.target = target
			self.calls = calls
			self.cancelRender = cancelRender
		}

		func write(_ chunk: AudioChunk) throws {
			calls.withLock { $0.append(.write) }
			try target.write(chunk)
			cancelRender()
		}

		func finish() async throws {
			calls.withLock { $0.append(.finish) }
			try await target.finish()
		}

		func cancel() async {
			calls.withLock { $0.append(.cancel) }
			await target.cancel()
		}
	}

	/// How `render` ends in a task of its own. It is handed a closure that cancels this task.
	private func result<T: Sendable>(
		of render: @escaping @Sendable (_ cancel: @escaping @Sendable () -> Void) async throws -> T
	) async -> Result<T, any Error> {
		let running = OSAllocatedUnfairLock<Task<T, any Error>?>(initialState: nil)
		// Locked until the task is stored: `cancel` finds it however early it is called.
		let task = running.withLock { stored in
			let task = Task {
				try await render { running.withLock { $0 }?.cancel() }
			}
			stored = task
			return task
		}
		return await task.result
	}

	@Test("A cancelled mix stops before its next block and leaves no file", arguments: ["mix.wav", "mix.aiff", "mix.caf", "mix.flac", "mix.m4a"])
	func mix(name: String) async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		// Twelve blocks.
		try Signals.writeWAV(Signals.sine(level: -12, seconds: 1), to: directory.appendingPathComponent("a.wav"))
		let project = Project(tracks: [Track(name: "A", clips: [Clip(file: "a.wav", start: 0)])], baseURL: directory)
		let url = directory.appendingPathComponent(name)
		let chapters = [ChapterMarker(title: "One", start: 0, end: 0.5), ChapterMarker(title: "Two", start: 0.5, end: 1)]
		let calls = OSAllocatedUnfairLock<[SinkCall]>(initialState: [])
		let result = await result { cancel in
			try await MixRenderer(project: project).render { sampleRate, channels in
				let file = try AudioOutput.makeSink(url: url, sampleRate: sampleRate, channelCount: channels, metadata: OutputMetadata(chapters: chapters))
				return CancellingSink(file, calls: calls, cancelRender: cancel)
			}
		}
		#expect(throws: CancellationError.self) { try result.get() }
		#expect(calls.withLock { $0 } == [.write, .cancel])
		#expect(!FileManager.default.fileExists(atPath: url.path))
	}

	@Test("A cancelled mastering run stops before its next block and leaves no file")
	func mastering() async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		// Four blocks and the limiter's tail.
		let input = try Signals.writeWAV(Signals.programme(seconds: 5), to: directory.appendingPathComponent("in.wav"))
		let url = directory.appendingPathComponent("master.wav")
		let calls = OSAllocatedUnfairLock<[SinkCall]>(initialState: [])
		let result = await result { cancel in
			try await Mastering.master(input: input, settings: Mastering.Settings()) { sampleRate, channels in
				let file = try AudioOutput.makeSink(url: url, sampleRate: sampleRate, channelCount: channels)
				return CancellingSink(file, calls: calls, cancelRender: cancel)
			}
		}
		#expect(throws: CancellationError.self) { try result.get() }
		#expect(calls.withLock { $0 } == [.write, .cancel])
		#expect(!FileManager.default.fileExists(atPath: url.path))
	}

	@Test("Mastering stops while it measures, too")
	func measuring() async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		// Silence: measured to its end, it would be refused as nothing to master.
		let input = try Signals.writeWAV(Signals.silence(seconds: 5), to: directory.appendingPathComponent("in.wav"))
		let result = await result { cancel in
			cancel()
			return try await Mastering.master(input: input, settings: Mastering.Settings()) { _, channels in
				MemoryAudioSink(channelCount: channels)
			}
		}
		#expect(throws: CancellationError.self) { try result.get() }
	}

	@Test("A render cancelled before it has created its output leaves an existing file as it was")
	func existingFile() async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let input = try Signals.writeWAV(Signals.programme(seconds: 1), to: directory.appendingPathComponent("a.wav"))
		let project = Project(tracks: [Track(name: "A", clips: [Clip(file: "a.wav", start: 0)])], baseURL: directory)
		let url = directory.appendingPathComponent("previous.wav")
		let previous = Data("the previous episode".utf8)
		try previous.write(to: url)
		let mix = await result { cancel in
			cancel()
			return try await MixRenderer(project: project).render { sampleRate, channels in
				try AudioOutput.makeSink(url: url, sampleRate: sampleRate, channelCount: channels)
			}
		}
		#expect(throws: CancellationError.self) { try mix.get() }
		#expect(try Data(contentsOf: url) == previous)
		let master = await result { cancel in
			cancel()
			return try await Mastering.master(input: input, settings: Mastering.Settings()) { sampleRate, channels in
				try AudioOutput.makeSink(url: url, sampleRate: sampleRate, channelCount: channels)
			}
		}
		#expect(throws: CancellationError.self) { try master.get() }
		#expect(try Data(contentsOf: url) == previous)
	}
}
