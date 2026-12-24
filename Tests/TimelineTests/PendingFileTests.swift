import Foundation
import Testing
@testable import Timeline

/// A file that is written in a temporary place and moved to its destination in one step.
@Suite("Pending file")
struct PendingFileTests {
	/// Why a destination cannot be replaced.
	enum Obstacle: CaseIterable {
		case missingFolder, readOnlyFolder, lockedFolder, folderOfThatName, readOnlyFile, lockedFile
	}

	private let previous = Data("the previous episode".utf8)
	private let new = Data("the new episode".utf8)

	/// Hands `body` the `master.wav` of an earlier render, in a folder of its own.
	private func withPreviousFile(_ body: (URL) throws -> Void) throws {
		let folder = try Signals.temporaryDirectory()
		let url = folder.appendingPathComponent("master.wav")
		defer {
			// Some tests protect the file or its folder.
			for path in [folder.path, url.path] {
				chflags(path, 0)
				chmod(path, 0o755)
			}
			try? FileManager.default.removeItem(at: folder)
		}
		try previous.write(to: url)
		try body(url)
	}

	/// Whether nothing is left of what a pending file wrote, neither in its own
	/// place nor next to its destination.
	private func isGone(_ pendingURL: URL, besides url: URL) throws -> Bool {
		let folder = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
		return folder == [url.lastPathComponent] && !FileManager.default.fileExists(atPath: pendingURL.deletingLastPathComponent().path)
	}

	@Test("Committing replaces the destination; until then it stays as it was")
	func commit() throws {
		try withPreviousFile { url in
			let pending = try PendingFile(replacing: url)
			#expect(pending.url.pathExtension == "wav")
			try new.write(to: pending.url)
			#expect(try Data(contentsOf: url) == previous)
			try pending.commit()
			pending.discard()
			#expect(try Data(contentsOf: url) == new)
			#expect(try isGone(pending.url, besides: url))
		}
	}

	@Test("Discarding or releasing it leaves the destination as it was", arguments: [true, false])
	func discard(explicitly: Bool) throws {
		try withPreviousFile { url in
			var pending: PendingFile? = try PendingFile(replacing: url)
			let pendingURL = try #require(pending?.url)
			try new.write(to: pendingURL)
			if explicitly {
				pending?.discard()
			}
			pending = nil
			#expect(try Data(contentsOf: url) == previous)
			#expect(try isGone(pendingURL, besides: url))
		}
	}

	@Test("Of two files for one destination, the one committed last stays")
	func sameDestination() throws {
		try withPreviousFile { url in
			let first = try PendingFile(replacing: url)
			let second = try PendingFile(replacing: url)
			try new.write(to: second.url)
			try Data("another episode".utf8).write(to: first.url)
			try second.commit()
			#expect(try Data(contentsOf: url) == new)
			try first.commit()
			#expect(try Data(contentsOf: url) == Data("another episode".utf8))
			#expect(try isGone(first.url, besides: url))
			#expect(try isGone(second.url, besides: url))
		}
	}

	@Test("A cancelled task does not commit")
	func cancelled() async throws {
		let folder = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: folder) }
		let url = folder.appendingPathComponent("master.wav")
		try previous.write(to: url)
		let commit = Task { [new] in
			let pending = try PendingFile(replacing: url)
			try new.write(to: pending.url)
			withUnsafeCurrentTask { $0?.cancel() }
			#expect(throws: CancellationError.self) { try pending.commit() }
			return pending.url
		}
		let pendingURL = try await commit.value
		#expect(try Data(contentsOf: url) == previous)
		#expect(try isGone(pendingURL, besides: url))
	}

	@Test("A destination that cannot be replaced is refused at once", arguments: Obstacle.allCases)
	func refused(obstacle: Obstacle) throws {
		try withPreviousFile { url in
			let folder = url.deletingLastPathComponent()
			var destination = url
			switch obstacle {
			case .missingFolder:
				destination = folder.appendingPathComponent("missing/master.wav")
			case .readOnlyFolder:
				try #require(chmod(folder.path, 0o555) == 0)
			case .lockedFolder:
				try #require(chflags(folder.path, UInt32(UF_IMMUTABLE)) == 0)
			case .folderOfThatName:
				destination = folder
			case .readOnlyFile:
				try #require(chmod(url.path, 0o444) == 0)
			case .lockedFile:
				try #require(chflags(url.path, UInt32(UF_IMMUTABLE)) == 0)
			}
			#expect {
				_ = try PendingFile(replacing: destination)
			} throws: { error in
				guard case TimelineError.writeFailed(destination, _) = error else { return false }
				return true
			}
			#expect(try Data(contentsOf: url) == previous)
		}
	}

	@Test("When the move fails, the destination stays as it was")
	func failedMove() throws {
		try withPreviousFile { url in
			let pending = try PendingFile(replacing: url)
			try new.write(to: pending.url)
			// Locked while the file was written.
			try #require(chflags(url.path, UInt32(UF_IMMUTABLE)) == 0)
			#expect(throws: TimelineError.self) { try pending.commit() }
			#expect(try Data(contentsOf: url) == previous)
			#expect(try isGone(pending.url, besides: url))
		}
	}
}
