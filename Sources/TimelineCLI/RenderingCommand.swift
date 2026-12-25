import ArgumentParser
import Darwin
import Dispatch

/// A command that renders to a file. Ctrl-C (SIGINT) and `kill` (SIGTERM) cancel the
/// render, which removes its temporary files, and the tool then exits with 130 or 143.
/// A second signal ends it at once.
///
/// The other commands leave nothing behind, so a signal ends them as it does any process.
protocol RenderingCommand: AsyncParsableCommand, Sendable {
	func render() async throws
}

extension RenderingCommand {
	@MainActor
	func run() async throws {
		let render = Task { try await self.render() }
		var received: Int32?
		let sources = [SIGINT, SIGTERM].compactMap { number -> (any DispatchSourceSignal)? in
			// The default action would end the process before the source reports the signal.
			guard !isIgnore(signal(number, SIG_IGN)) else {
				// It was ignored from the start, as Ctrl-C is for a script's background jobs.
				return nil
			}
			let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
			source.setEventHandler {
				MainActor.assumeIsolated {
					// Signals in quick succession arrive as one event.
					if received != nil || source.data > 1 {
						_exit(128 + number)
					}
					received = number
					render.cancel()
				}
			}
			source.resume()
			return source
		}
		let result = await render.result
		for source in sources {
			source.cancel()
		}
		if let received {
			throw ExitCode(128 + received)
		}
		try result.get()
	}
}

/// Whether a signal's action is to ignore it. Swift can't compare C function pointers.
private func isIgnore(_ action: sig_t?) -> Bool {
	unsafeBitCast(action, to: Int.self) == unsafeBitCast(SIG_IGN, to: Int.self)
}
