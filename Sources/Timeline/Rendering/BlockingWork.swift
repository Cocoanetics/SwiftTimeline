import Foundation
import os

/// Runs work that blocks its thread on a dispatch queue of its own, off Swift's
/// cooperative thread pool.
///
/// `AVAssetReaderOutput.copyNextSampleBuffer()` holds its thread until
/// AVFoundation has delivered the next buffer, and the delivery needs a free
/// thread. The cooperative pool has one thread per core: once as many reads wait
/// on it as there are cores, the global dispatch queues get no new thread either,
/// nothing is delivered, and every render waits forever. The writers' waits for
/// `isReadyForMoreMediaData` hold their thread the same way. A serial dispatch
/// queue gets a thread of its own, however many others are blocked.
enum BlockingWork {
	/// The ``Cancellation`` of the work running on this thread, for a wait inside a
	/// sink's `write(_:)`, which isn't handed it.
	@TaskLocal static var current: Cancellation?

	/// Runs `work` on a new serial queue and waits for it without holding a thread.
	///
	/// The task stays suspended while `work` runs, as if it had moved to another
	/// thread: what `work` captures (a sink, a level recorder, AVFoundation objects)
	/// is the task's own, and nothing else uses it until `work` has returned.
	///
	/// - Parameters:
	///   - name: Names the queue, `com.cocoanetics.timeline.<name>`, for samples and crash logs.
	///   - work: Gets the task's ``Cancellation``; long work checks it.
	static func run<T: Sendable>(_ name: String, _ work: @escaping (_ cancellation: Cancellation) throws -> T) async throws -> T {
		let cancellation = Cancellation()
		let handoff = Handoff(work: work)
		return try await withTaskCancellationHandler {
			try await withCheckedThrowingContinuation { continuation in
				DispatchQueue(label: "com.cocoanetics.timeline.\(name)").async {
					continuation.resume(with: Result {
						try $current.withValue(cancellation) { try handoff.work(cancellation) }
					})
				}
			}
		} onCancel: {
			cancellation.cancel()
		}
	}

	/// Whether the task that started some work has been cancelled. On the work's
	/// queue there is no task for `Task.isCancelled` to ask.
	final class Cancellation: Sendable {
		private let cancelled = OSAllocatedUnfairLock(initialState: false)

		var isCancelled: Bool {
			cancelled.withLock { $0 }
		}

		/// Throws `CancellationError` once the task is cancelled.
		func check() throws {
			if isCancelled {
				throw CancellationError()
			}
		}

		fileprivate func cancel() {
			cancelled.withLock { $0 = true }
		}
	}

	/// Carries `work` to its queue. What it captures belongs to the waiting task
	/// and is not `Sendable`; the task resumes only after `work` has returned, so
	/// nothing is used on two threads at once. The compiler cannot see that wait,
	/// hence the unchecked conformance.
	private struct Handoff<T>: @unchecked Sendable {
		let work: (Cancellation) throws -> T
	}
}
