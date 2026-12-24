import Foundation

/// A file that is written in a temporary place and moved to its destination in one
/// step once it is complete, so what is at the destination is never half a file.
///
/// Until ``commit()`` the destination stays as it was. ``discard()`` removes what
/// has been written, and so does releasing the object. Files pending for the same
/// destination keep out of each other's way: each has a directory of its own, and
/// the one committed last stays.
package final class PendingFile {
	/// Where to write. The name, and with it the extension, is the destination's.
	package let url: URL
	private let destination: URL
	private let directory: URL
	private var isPending = true

	/// Throws when `destination` cannot be replaced, as far as that shows before
	/// the move: a render should not find out at its end.
	package init(replacing destination: URL) throws {
		if let reason = Self.obstacle(at: destination) {
			throw TimelineError.writeFailed(destination, underlying: reason)
		}
		self.destination = destination
		do {
			directory = try Self.makeDirectory(near: destination.deletingLastPathComponent())
		} catch {
			throw TimelineError.writeFailed(destination, underlying: "no place for a temporary file: \(error.localizedDescription)")
		}
		url = directory.appendingPathComponent(destination.lastPathComponent)
	}

	deinit {
		discard()
	}

	/// Moves the finished, closed file to the destination. If the task has been
	/// cancelled, throws `CancellationError` instead. When it throws, the
	/// destination is as it was, and the written file is gone.
	package func commit() throws {
		defer { discard() }
		try Task.checkCancellation()
		guard rename(url.path, destination.path) == 0 else {
			throw TimelineError.writeFailed(destination, underlying: String(cString: strerror(errno)))
		}
	}

	/// Removes what has been written. Does nothing once the file is committed.
	package func discard() {
		guard isPending else { return }
		isPending = false
		// The whole directory: `AVAssetWriter` keeps a file of its own next to its output.
		try? FileManager.default.removeItem(at: directory)
	}

	/// Why `destination` cannot be replaced, or `nil`.
	private static func obstacle(at destination: URL) -> String? {
		let folder = destination.deletingLastPathComponent()
		// A sandboxed app gets EPERM for the folder of a file its user chose, but may
		// replace that file: only the move can tell.
		if access(folder.path, W_OK | X_OK) != 0, errno != EPERM {
			return "\(folder.path): \(String(cString: strerror(errno)))"
		}
		let locked = UInt32(UF_IMMUTABLE | SF_IMMUTABLE)
		var info = stat()
		if stat(folder.path, &info) == 0, info.st_flags & locked != 0 {
			return "its folder is locked"
		}
		guard lstat(destination.path, &info) == 0 else { return nil }
		if info.st_mode & S_IFMT == S_IFDIR {
			return "a folder has that name"
		}
		// The move would fail on a locked file, but replace one without write permission.
		if info.st_flags & locked != 0 || info.st_mode & (S_IWUSR | S_IWGRP | S_IWOTH) == 0 {
			return "the file there is write-protected"
		}
		return nil
	}

	/// A new directory on the volume of `folder`, which makes the move a single step:
	/// where the system keeps files that are about to replace others, or hidden in
	/// `folder` when it has no such place on that volume.
	private static func makeDirectory(near folder: URL) throws -> URL {
		let manager = FileManager.default
		// For a symbolic link the system goes by the volume of the link, not of the folder it leads to.
		let target = folder.resolvingSymlinksInPath()
		if let directory = try? manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: target, create: true) {
			let volumes = Set([directory, folder].compactMap { AudioOutput.fileIdentity($0)?.first })
			if volumes.count < 2 {
				return directory
			}
			try? manager.removeItem(at: directory)
		}
		let directory = folder.appendingPathComponent(".timeline-\(UUID().uuidString)", isDirectory: true)
		try manager.createDirectory(at: directory, withIntermediateDirectories: false)
		return directory
	}
}
