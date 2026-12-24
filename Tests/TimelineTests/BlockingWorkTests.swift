import Foundation
import os
import Testing
@testable import Timeline

/// Calls that block their thread run off Swift's cooperative pool: a read waiting
/// there for AVFoundation, which needs a pool thread to deliver, stalls every
/// render once as many of them wait as there are cores.
@Suite("Blocking work")
struct BlockingWorkTests {
	/// Counts the writes, and those that ran inside a task (on a thread of the cooperative pool).
	final class ThreadRecordingSink: AudioSink {
		private(set) var writes = 0
		private(set) var writesInTasks = 0
		private(set) var isFinished = false

		func write(_ chunk: AudioChunk) throws {
			writes += 1
			if withUnsafeCurrentTask(body: { $0 != nil }) {
				writesInTasks += 1
			}
		}

		func finish() async throws {
			isFinished = true
		}
	}

	/// Runs `body`, ending the test process if it has not finished after `seconds`.
	///
	/// A deadlocked cooperative pool cannot be timed out from inside: `.timeLimit`
	/// waits on the pool, and the global dispatch queues get no thread then either.
	/// A timer on a serial queue still fires, and a crash that names the cause beats
	/// a run that hangs until the CI job is killed.
	private func failingOnDeadlock<T>(after seconds: Double = 60, _ body: () async throws -> T) async throws -> T {
		let finished = OSAllocatedUnfairLock(initialState: false)
		defer { finished.withLock { $0 = true } }
		DispatchQueue(label: "com.cocoanetics.timeline.tests.watchdog").asyncAfter(deadline: .now() + seconds) {
			if !finished.withLock({ $0 }) {
				fatalError("Still rendering after \(Int(seconds)) s: blocking reads are holding the cooperative pool")
			}
		}
		return try await body()
	}

	@Test("Work runs on a queue of its own, outside any task, and hands back its result or error")
	func runsOutsideTasks() async throws {
		let inTestTask = withUnsafeCurrentTask { $0 != nil }
		#expect(inTestTask)
		let inTask = try await BlockingWork.run("test") { _ in
			withUnsafeCurrentTask { $0 != nil }
		}
		#expect(!inTask)
		await #expect(throws: TimelineError.invalidArgument("refused")) {
			try await BlockingWork.run("test") { _ in
				throw TimelineError.invalidArgument("refused")
			}
		}
	}

	@Test("Cancelling the task tells the work, which stops")
	func cancellation() async throws {
		let started = OSAllocatedUnfairLock(initialState: false)
		let work = Task {
			try await BlockingWork.run("test") { cancellation in
				started.withLock { $0 = true }
				// Bounded, so a lost cancellation fails the test instead of hanging it.
				let deadline = Date().addingTimeInterval(10)
				while Date() < deadline {
					try cancellation.check()
					Thread.sleep(forTimeInterval: 0.001)
				}
			}
		}
		while !started.withLock({ $0 }) {
			try await Task.sleep(nanoseconds: 1_000_000)
		}
		work.cancel()
		await #expect(throws: CancellationError.self) {
			try await work.value
		}
	}

	@Test("A mix reads and writes on a queue of its own, never on a thread of the cooperative pool")
	func mixOffPool() async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		try Signals.writeWAV(Signals.sine(level: -12, seconds: 1), to: directory.appendingPathComponent("a.wav"))
		let renderer = MixRenderer(project: Project(tracks: [Track(name: "A", clips: [Clip(file: "a.wav", start: 0)])], baseURL: directory))
		let sink = ThreadRecordingSink()
		_ = try await renderer.render(plan: try await renderer.plan(), to: sink)
		#expect(sink.writes == 12)
		#expect(sink.writesInTasks == 0)
		#expect(sink.isFinished)
	}

	@Test("Mastering reads and writes on a queue of its own too")
	func masteringOffPool() async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let input = try Signals.writeWAV(Signals.sine(level: -20, seconds: 2), to: directory.appendingPathComponent("in.wav"))
		let sink = ThreadRecordingSink()
		_ = try await Mastering.master(input: input, settings: Mastering.Settings()) { _, _ in sink }
		#expect(sink.writes > 0)
		#expect(sink.writesInTasks == 0)
		#expect(sink.isFinished)
	}

	@Test("More mixes at once than the cooperative pool has threads all finish, each as it would alone")
	func concurrentMixes() async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		try Signals.writeWAV(Signals.programme(seconds: 5), to: directory.appendingPathComponent("a.wav"))
		let project = Project(
			tracks: [
				Track(name: "A", clips: [Clip(file: "a.wav", start: 0)]),
				Track(name: "B", pan: 0.5, clips: [Clip(file: "a.wav", start: 1, fadeIn: 0.5)])
			],
			baseURL: directory
		)
		let plan = try await MixPlan.make(project: project)
		@Sendable func mix() async throws -> AudioChunk {
			let sink = MemoryAudioSink(channelCount: plan.channelCount)
			_ = try await MixRenderer(project: project).render(plan: plan, to: sink)
			return sink.chunk
		}
		let reference = try await mix()
		// One per core and two more: were the reads on the pool, they would wait on it for good.
		let count = ProcessInfo.processInfo.activeProcessorCount + 2
		let mixes = try await failingOnDeadlock {
			try await withThrowingTaskGroup(of: AudioChunk.self) { group in
				for _ in 0..<count {
					group.addTask { try await mix() }
				}
				return try await group.reduce(into: []) { $0.append($1) }
			}
		}
		#expect(mixes.count == count)
		#expect(mixes.allSatisfy { $0 == reference })
	}

	@Test("More video renders at once than the cooperative pool has threads all finish")
	func concurrentVideos() async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let soundtrack = try Signals.writeWAV(Signals.programme(seconds: 2), to: directory.appendingPathComponent("a.wav"))
		let project = Project(
			tracks: [
				Track(name: "Titles", kind: .title, clips: [Clip(kind: .title, start: 0, text: "Side by side")]),
				Track(name: "A", clips: [Clip(file: "a.wav", start: 0)])
			],
			baseURL: directory
		)
		let plan = try await MixPlan.make(project: project)
		// One per core and two more: were the frames pulled on the pool, they would wait there for good.
		let count = ProcessInfo.processInfo.activeProcessorCount + 2
		let reports = try await failingOnDeadlock {
			try await withThrowingTaskGroup(of: VideoReport.self) { group in
				for index in 0..<count {
					group.addTask {
						try await VideoRenderer(project: project, plan: plan, levels: TrackLevels(interval: 0.01)).render(
							to: directory.appendingPathComponent("\(index).mp4"),
							soundtrack: soundtrack,
							format: VideoFormat(width: 160, height: 90, fps: 10)
						)
					}
				}
				return try await group.reduce(into: []) { $0.append($1) }
			}
		}
		#expect(reports.count == count)
		#expect(reports.allSatisfy { $0.frames == 20 })
	}
}
