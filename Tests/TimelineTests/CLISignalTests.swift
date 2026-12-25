#if os(macOS)
import Darwin
import Foundation
import Testing
@testable import Timeline

/// Ctrl-C and `kill` sent to the `timeline` tool, which the test target builds along.
@Suite("CLI signals", .serialized)
struct CLISignalTests {
	@Test("A signal cancels the render: old output kept, temporary file removed", arguments: [SIGINT, SIGTERM], ["wav", "m4a"])
	func cancelledRender(number: Int32, format: String) async throws {
		let folder = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: folder) }
		let input = folder.appendingPathComponent("input.wav")
		try Signals.writeWAV(Signals.silence(seconds: 1), to: input)
		// An hour of leading silence keeps the render busy without a large fixture.
		let project = Project(tracks: [Track(name: "Source", clips: [Clip(file: "input.wav", start: 3600)])])
		let projectURL = folder.appendingPathComponent("project.json")
		try JSONEncoder().encode(project).write(to: projectURL)
		let output = folder.appendingPathComponent("\(UUID().uuidString).\(format)")
		let previous = Data("the previous episode".utf8)
		try previous.write(to: output)

		var pending: URL?
		let tool = try start(["mix", projectURL.path, "-o", output.path])
		defer {
			end(tool)
			if let pending {
				try? FileManager.default.removeItem(at: pending.deletingLastPathComponent())
			}
		}
		try await wait(for: tool) {
			pending = try openFile(of: tool, named: output.lastPathComponent)
			return pending != nil
		}
		let directory = try #require(pending).deletingLastPathComponent()
		#expect(try Data(contentsOf: output) == previous)

		kill(tool.processIdentifier, number)
		try await waitForExit(of: tool)
		#expect(tool.terminationReason == .exit)
		#expect(tool.terminationStatus == 128 + number)
		#expect(try Data(contentsOf: output) == previous)
		#expect(!FileManager.default.fileExists(atPath: directory.path))
		let left = try FileManager.default.contentsOfDirectory(atPath: folder.path)
		#expect(Set(left) == Set([input, projectURL, output].map(\.lastPathComponent)))
	}

	@Test("A second signal ends a render that doesn't react to the first")
	func secondSignal() async throws {
		let folder = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: folder) }
		let input = try makePipe(in: folder)
		let tool = try start(["master", input.path, "-o", folder.appendingPathComponent("master.wav").path])
		defer { end(tool) }
		let writer = try await openPipe(input, readBy: tool)
		defer { try? writer.close() }

		kill(tool.processIdentifier, SIGINT)
		try await Task.sleep(for: .milliseconds(200))
		#expect(tool.isRunning, "the render is stuck reading, so only a second signal can end it")
		kill(tool.processIdentifier, SIGINT)
		try await waitForExit(of: tool)
		#expect(tool.terminationReason == .exit)
		#expect(tool.terminationStatus == 128 + SIGINT)
	}

	@Test("Ctrl-C that was ignored from the start, as in a background job, stays ignored")
	func ignoredSignal() async throws {
		let folder = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: folder) }
		let input = try makePipe(in: folder)
		let tool = try start(["master", input.path, "-o", folder.appendingPathComponent("master.wav").path], ignoringInterrupt: true)
		defer { end(tool) }
		let writer = try await openPipe(input, readBy: tool)
		defer { try? writer.close() }

		kill(tool.processIdentifier, SIGINT)
		kill(tool.processIdentifier, SIGINT)
		try await Task.sleep(for: .milliseconds(200))
		#expect(tool.isRunning)
		kill(tool.processIdentifier, SIGTERM)
		kill(tool.processIdentifier, SIGTERM)
		try await waitForExit(of: tool)
		#expect(tool.terminationStatus == 128 + SIGTERM)
	}

	/// Measuring can't be cancelled and has nothing to remove.
	@Test("One signal ends a command that doesn't render", arguments: [SIGINT, SIGTERM])
	func signalWithoutRender(number: Int32) async throws {
		let folder = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: folder) }
		let input = try makePipe(in: folder)
		let tool = try start(["measure", input.path])
		defer { end(tool) }
		let writer = try await openPipe(input, readBy: tool)
		defer { try? writer.close() }

		kill(tool.processIdentifier, number)
		try await waitForExit(of: tool)
		#expect(tool.terminationReason == .uncaughtSignal)
		#expect(tool.terminationStatus == number)
	}

	// MARK: - The tool

	private func start(_ arguments: [String], ignoringInterrupt: Bool = false) throws -> Process {
		let process = Process()
		process.executableURL = try builtTool()
		process.arguments = arguments
		if ignoringInterrupt, let tool = process.executableURL?.path {
			process.executableURL = URL(fileURLWithPath: "/bin/sh")
			process.arguments = ["-c", #"trap '' INT; exec "$@""#, "sh", tool] + arguments
		}
		process.standardOutput = FileHandle.nullDevice
		process.standardError = FileHandle.nullDevice
		try process.run()
		return process
	}

	private func end(_ tool: Process) {
		if tool.isRunning {
			kill(tool.processIdentifier, SIGKILL)
		}
	}

	/// The tool is in the folder of the build products, as the test bundle is. The running
	/// executable is no guide to it: that can be Xcode's own `xctest`.
	private func builtTool() throws -> URL {
		var directory = Bundle.module.bundleURL.deletingLastPathComponent()
		while directory.path != "/" {
			let candidate = directory.appendingPathComponent("timeline")
			if FileManager.default.isExecutableFile(atPath: candidate.path) {
				return candidate
			}
			directory.deleteLastPathComponent()
		}
		throw TimelineError.invalidArgument("cannot find the built timeline tool")
	}

	/// The file with that name that the tool has open. The pending file is in a folder only the
	/// system knows, together with those of other programs.
	private func openFile(of tool: Process, named name: String) throws -> URL? {
		let listing = Process()
		listing.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
		listing.arguments = ["-a", "-p", String(tool.processIdentifier), "-Fn"]
		let pipe = Pipe()
		listing.standardOutput = pipe
		listing.standardError = FileHandle.nullDevice
		try listing.run()
		let data = pipe.fileHandleForReading.readDataToEndOfFile()
		return String(bytes: data, encoding: .utf8)?.split(separator: "\n")
			.filter { $0.hasPrefix("n/") }
			.map { URL(fileURLWithPath: String($0.dropFirst())) }
			.first { $0.lastPathComponent == name }
	}

	// MARK: - An input that never ends

	/// A named pipe in place of an audio file: whoever reads it waits for as long as its other end is open.
	private func makePipe(in folder: URL) throws -> URL {
		let url = folder.appendingPathComponent("input.wav")
		try #require(mkfifo(url.path, 0o600) == 0)
		return url
	}

	/// Opens the other end once the tool reads the pipe.
	private func openPipe(_ pipe: URL, readBy tool: Process) async throws -> FileHandle {
		var descriptor: Int32 = -1
		try await wait(for: tool) {
			descriptor = open(pipe.path, O_WRONLY | O_NONBLOCK)
			return descriptor >= 0
		}
		return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
	}

	// MARK: - Waiting

	/// Waits until the running tool has got somewhere.
	private func wait(for tool: Process, until condition: () throws -> Bool) async throws {
		try await wait {
			try #require(tool.isRunning, "the tool ended before the signal")
			return try condition()
		}
	}

	/// `waitUntilExit()` can hang in an async test, even for a process that has ended.
	private func waitForExit(of tool: Process) async throws {
		try await wait { !tool.isRunning }
	}

	private func wait(until condition: () throws -> Bool) async throws {
		let deadline = ContinuousClock.now + .seconds(60)
		while try !condition() {
			try #require(ContinuousClock.now < deadline, "timed out waiting for the tool")
			try await Task.sleep(for: .milliseconds(10))
		}
	}
}
#endif
