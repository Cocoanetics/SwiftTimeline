import Foundation
import os
import Testing
@testable import Timeline

/// Cancelling the task of a mix or a mastering run stops it before its next block.
/// Its output is given up, like that of a render that fails: the file that was at
/// the destination stays, and nothing temporary is left.
///
/// The tests cancel at points they control, not after a time: in the middle of the
/// first write to the render's sink, when it is about to finish, or before the render
/// starts. A render that misses the cancellation runs on to its end, which its result
/// and its sink show.
@Suite("Cancellation")
struct CancellationTests {
	/// A call a render made to its sink.
	enum SinkCall {
		case write, finish, cancel
	}

	/// What a render did with its sinks.
	final class SinkLog: Sendable {
		private let state = OSAllocatedUnfairLock<(calls: [SinkCall], places: [URL])>(initialState: ([], []))

		var calls: [SinkCall] {
			state.withLock { $0.calls }
		}

		/// Whether the sinks have removed the temporary directories they wrote in.
		var isCleanedUp: Bool {
			let places = state.withLock { $0.places }
			return !places.isEmpty && places.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) }
		}

		func note(_ call: SinkCall) {
			state.withLock { $0.calls.append(call) }
		}

		func noteOpening(_ sink: any AudioSink) {
			let place = Signals.pendingDirectory(of: sink)
			state.withLock { $0.places += [place].compactMap { $0 } }
		}
	}

	/// Notes the calls, passes them on to a sink, and lets a test step in: in the
	/// middle of every write, and before the sink finishes.
	final class HookedSink: AudioSink {
		private let target: any AudioSink
		private let log: SinkLog
		private let whileWriting: @Sendable () throws -> Void
		private let beforeFinishing: @Sendable () -> Void

		init(
			_ target: any AudioSink,
			log: SinkLog,
			whileWriting: @escaping @Sendable () throws -> Void = {},
			beforeFinishing: @escaping @Sendable () -> Void = {}
		) {
			self.target = target
			self.log = log
			self.whileWriting = whileWriting
			self.beforeFinishing = beforeFinishing
			log.noteOpening(target)
		}

		func write(_ chunk: AudioChunk) throws {
			log.note(.write)
			try target.write(chunk)
			try whileWriting()
		}

		func finish() async throws {
			log.note(.finish)
			beforeFinishing()
			try await target.finish()
		}

		func cancel() async {
			log.note(.cancel)
			await target.cancel()
		}
	}

	/// Where a render writes to: a folder of its own, with the file of an earlier render.
	struct Destination {
		static let previous = Data("the previous episode".utf8)
		let folder: URL
		let url: URL

		init(_ name: String) throws {
			folder = try Signals.temporaryDirectory()
			url = folder.appendingPathComponent(name)
			try Self.previous.write(to: url)
		}

		/// Whether the earlier file is there as it was, and nothing else.
		func isUntouched() throws -> Bool {
			try Data(contentsOf: url) == Self.previous && FileManager.default.contentsOfDirectory(atPath: folder.path) == [url.lastPathComponent]
		}

		func remove() {
			try? FileManager.default.removeItem(at: folder)
		}
	}

	private struct Refusal: Error {}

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

	/// A project that plays a sine, by default a second of it: twelve blocks.
	private func project(seconds: Double = 1, in directory: URL) throws -> Project {
		let file = "\(seconds) s.wav"
		try Signals.writeWAV(Signals.sine(level: -12, seconds: seconds), to: directory.appendingPathComponent(file))
		return Project(tracks: [Track(name: "A", clips: [Clip(file: file, start: 0)])], baseURL: directory)
	}

	private let metadata = OutputMetadata(chapters: [ChapterMarker(title: "One", start: 0, end: 0.5), ChapterMarker(title: "Two", start: 0.5, end: 1)])

	@Test("A cancelled mix stops before its next block and leaves the file that was there", arguments: OutputTests.files)
	func mix(name: String) async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let destination = try Destination(name)
		defer { destination.remove() }
		let project = try project(in: directory)
		let log = SinkLog()
		let result = await result { [metadata] cancel in
			try await MixRenderer(project: project).render { sampleRate, channels in
				let file = try AudioOutput.makeSink(url: destination.url, sampleRate: sampleRate, channelCount: channels, metadata: metadata)
				return HookedSink(file, log: log, whileWriting: cancel)
			}
		}
		#expect(throws: CancellationError.self) { try result.get() }
		#expect(log.calls == [.write, .cancel])
		#expect(try destination.isUntouched())
		#expect(log.isCleanedUp)
	}

	@Test("A mix cancelled while it finishes does not replace the file that was there", arguments: OutputTests.files)
	func finishing(name: String) async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let destination = try Destination(name)
		defer { destination.remove() }
		let project = try project(in: directory)
		let log = SinkLog()
		let result = await result { [metadata] cancel in
			try await MixRenderer(project: project).render { sampleRate, channels in
				let file = try AudioOutput.makeSink(url: destination.url, sampleRate: sampleRate, channelCount: channels, metadata: metadata)
				return HookedSink(file, log: log, beforeFinishing: cancel)
			}
		}
		#expect(throws: CancellationError.self) { try result.get() }
		#expect(log.calls.suffix(3) == [.write, .finish, .cancel])
		#expect(try destination.isUntouched())
		#expect(log.isCleanedUp)
	}

	/// The memory sink finishes whether its task was cancelled or not, as a sink of an app's own may.
	@Test("A mix cancelled in its last block does not finish its sink")
	func lastBlock() async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		// Its only block.
		let project = try project(seconds: 0.05, in: directory)
		let log = SinkLog()
		let result = await result { cancel in
			try await MixRenderer(project: project).render { _, channels in
				HookedSink(MemoryAudioSink(channelCount: channels), log: log, whileWriting: cancel)
			}
		}
		#expect(throws: CancellationError.self) { try result.get() }
		#expect(log.calls == [.write, .cancel])
	}

	@Test("A mix that fails leaves the file that was there", arguments: OutputTests.files)
	func failure(name: String) async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let destination = try Destination(name)
		defer { destination.remove() }
		let log = SinkLog()
		await #expect(throws: Refusal.self) {
			try await MixRenderer(project: try project(in: directory)).render { sampleRate, channels in
				let file = try AudioOutput.makeSink(url: destination.url, sampleRate: sampleRate, channelCount: channels, metadata: metadata)
				return HookedSink(file, log: log, whileWriting: { throw Refusal() })
			}
		}
		#expect(log.calls == [.write, .cancel])
		#expect(try destination.isUntouched())
		#expect(log.isCleanedUp)
	}

	/// Cancel, and at once start over with the same file: the first render is still
	/// busy with its block when the second one has begun to write.
	@Test("A cancelled mix does no harm to the one started over in its place", arguments: ["mix.wav", "mix.m4a"])
	func startedOver(name: String) async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let destination = try Destination(name)
		defer { destination.remove() }
		let (one, two) = (try project(seconds: 1, in: directory), try project(seconds: 2, in: directory))
		let log = SinkLog()
		let (firstIsWriting, firstWrites) = AsyncStream<Void>.makeStream()
		let secondIsWriting = DispatchSemaphore(value: 0)
		let first = Task {
			// Also when the render ends without a write.
			defer { firstWrites.finish() }
			return try await MixRenderer(project: one).render { sampleRate, channels in
				let file = try AudioOutput.makeSink(url: destination.url, sampleRate: sampleRate, channelCount: channels)
				return HookedSink(file, log: log, whileWriting: {
					firstWrites.finish()
					// Bounded, so a second render that never writes fails the test instead of hanging it.
					_ = secondIsWriting.wait(timeout: .now() + 60)
				})
			}
		}
		for await _ in firstIsWriting {}
		first.cancel()
		let report = try await MixRenderer(project: two).render { sampleRate, channels in
			let file = try AudioOutput.makeSink(url: destination.url, sampleRate: sampleRate, channelCount: channels)
			return HookedSink(file, log: log, whileWriting: { secondIsWriting.signal() })
		}
		let stopped = await first.result
		#expect(throws: CancellationError.self) { try stopped.get() }
		#expect(report.duration == 2)
		#expect(try AudioFileReader(url: destination.url).readAll().frameCount >= 96_000)
		#expect(try FileManager.default.contentsOfDirectory(atPath: destination.folder.path) == [name])
		#expect(log.isCleanedUp)
	}

	@Test("A cancelled mastering run stops before its next block and leaves the file that was there")
	func mastering() async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let destination = try Destination("master.wav")
		defer { destination.remove() }
		// Four blocks and the limiter's tail.
		let input = try Signals.writeWAV(Signals.programme(seconds: 5), to: directory.appendingPathComponent("in.wav"))
		let log = SinkLog()
		let result = await result { cancel in
			try await Mastering.master(input: input, settings: Mastering.Settings()) { sampleRate, channels in
				let file = try AudioOutput.makeSink(url: destination.url, sampleRate: sampleRate, channelCount: channels)
				return HookedSink(file, log: log, whileWriting: cancel)
			}
		}
		#expect(throws: CancellationError.self) { try result.get() }
		#expect(log.calls == [.write, .cancel])
		#expect(try destination.isUntouched())
		#expect(log.isCleanedUp)
	}

	/// One block, then the limiter's tail.
	@Test("A mastering run cancelled in its last block, or in the tail, does not finish its sink", arguments: [1, 2])
	func lastMasteringBlock(write: Int) async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let input = try Signals.writeWAV(Signals.programme(seconds: 1), to: directory.appendingPathComponent("in.wav"))
		let log = SinkLog()
		let result = await result { cancel in
			try await Mastering.master(input: input, settings: Mastering.Settings()) { _, channels in
				HookedSink(MemoryAudioSink(channelCount: channels), log: log, whileWriting: {
					if log.calls.count == write {
						cancel()
					}
				})
			}
		}
		#expect(throws: CancellationError.self) { try result.get() }
		#expect(log.calls == Array(repeating: .write, count: write) + [.cancel])
	}

	@Test("A mastering run that fails leaves the file that was there")
	func failedMastering() async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let destination = try Destination("master.wav")
		defer { destination.remove() }
		let input = try Signals.writeWAV(Signals.programme(seconds: 5), to: directory.appendingPathComponent("in.wav"))
		let log = SinkLog()
		await #expect(throws: Refusal.self) {
			try await Mastering.master(input: input, settings: Mastering.Settings()) { sampleRate, channels in
				let file = try AudioOutput.makeSink(url: destination.url, sampleRate: sampleRate, channelCount: channels)
				return HookedSink(file, log: log, whileWriting: { throw Refusal() })
			}
		}
		#expect(log.calls == [.write, .cancel])
		#expect(try destination.isUntouched())
		#expect(log.isCleanedUp)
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

	@Test("A render cancelled before it writes does not create its output")
	func beforeWriting() async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let input = try Signals.writeWAV(Signals.programme(seconds: 1), to: directory.appendingPathComponent("a.wav"))
		let project = Project(tracks: [Track(name: "A", clips: [Clip(file: "a.wav", start: 0)])], baseURL: directory)
		let sinks = OSAllocatedUnfairLock(initialState: 0)
		let mix = await result { cancel in
			cancel()
			return try await MixRenderer(project: project).render { _, channels in
				sinks.withLock { $0 += 1 }
				return MemoryAudioSink(channelCount: channels)
			}
		}
		#expect(throws: CancellationError.self) { try mix.get() }
		let master = await result { cancel in
			cancel()
			return try await Mastering.master(input: input, settings: Mastering.Settings()) { _, channels in
				sinks.withLock { $0 += 1 }
				return MemoryAudioSink(channelCount: channels)
			}
		}
		#expect(throws: CancellationError.self) { try master.get() }
		#expect(sinks.withLock { $0 } == 0)
	}

	@Test("A wait for the AAC encoder ends when the task is cancelled")
	func stalledEncoder() async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let result = await result { cancel in
			let sink = try MPEG4AudioSink(
				url: directory.appendingPathComponent("mix.m4a"),
				sampleRate: 48000,
				channelCount: 2,
				bitrate: nil,
				metadata: OutputMetadata()
			)
			cancel()
			try await BlockingWork.run("test") { _ in
				// The input of a writer that has not started is never ready, like that of a stalled one.
				try sink.waitUntilReady(sink.audioInput)
			}
		}
		#expect(throws: CancellationError.self) { try result.get() }
	}
}
