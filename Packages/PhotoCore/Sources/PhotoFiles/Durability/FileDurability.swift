import Darwin
import Foundation
import PhotoDomain

/// Flush and atomic-replace primitives (EXP-003 ordering: write → `fsync` + `F_FULLFSYNC`
/// → same-volume `rename` → directory flush).
public enum FileDurability {
    /// Flushes a file descriptor to stable storage: `fsync`, then `F_FULLFSYNC` so the
    /// drive's write cache is flushed as well. `F_FULLFSYNC` is required on APFS; a file
    /// system that does not support it (`ENOTSUP`/`EINVAL`) keeps the `fsync` result.
    public static func fullSync(fileDescriptor fd: Int32, operation: String) throws {
        if fsync(fd) != 0 {
            throw POSIXErrorMapping.error(errno: errno, operation: "\(operation) fsync")
        }
        if fcntl(fd, F_FULLFSYNC) != 0 {
            let code = errno
            if code != ENOTSUP && code != EINVAL {
                throw POSIXErrorMapping.error(errno: code, operation: "\(operation) F_FULLFSYNC")
            }
        }
    }

    /// Flushes a directory so that entries created, renamed or removed in it are durable.
    public static func syncDirectory(_ url: URL, operation: String) throws {
        let opened = try pathSyscall(url) { path in open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        guard opened.succeeded else {
            throw POSIXErrorMapping.error(errno: opened.errorNumber, operation: "\(operation) open directory")
        }
        let fd = opened.value
        defer { close(fd) }
        try fullSync(fileDescriptor: fd, operation: "\(operation) directory")
    }

    /// Writes `data` to a new temporary file in `temporaryDirectory`, flushes it, renames it
    /// over `destination` and flushes both directories. Both must be on the same volume.
    /// On failure the temporary file is removed and `destination` is unchanged.
    public static func replaceAtomically(
        _ data: Data, at destination: URL, temporaryDirectory: URL, operation: String
    ) throws {
        let temporary = temporaryDirectory.appending(
            path: ".\(destination.lastPathComponent).\(UUID().uuidString.lowercased()).tmp",
            directoryHint: .notDirectory
        )
        let opened = try pathSyscall(temporary) { path in
            open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o644)
        }
        guard opened.succeeded else {
            throw POSIXErrorMapping.error(errno: opened.errorNumber, operation: "\(operation) create temporary file")
        }
        let fd = opened.value
        var renamed = false
        defer {
            if !renamed {
                _ = try? pathSyscall(temporary) { path in unlink(path) }
            }
        }
        do {
            try writeAll(data, to: fd, operation: operation)
            try fullSync(fileDescriptor: fd, operation: operation)
        } catch {
            close(fd)
            throw error
        }
        if close(fd) != 0 {
            throw POSIXErrorMapping.error(errno: errno, operation: "\(operation) close")
        }
        let renameResult = try pathSyscall(temporary, destination) { from, to in rename(from, to) }
        guard renameResult.succeeded else {
            throw POSIXErrorMapping.error(errno: renameResult.errorNumber, operation: "\(operation) rename")
        }
        renamed = true
        try syncDirectory(destination.deletingLastPathComponent(), operation: operation)
        let temporaryParent = temporaryDirectory.standardizedFileURL
        if temporaryParent != destination.deletingLastPathComponent().standardizedFileURL {
            try syncDirectory(temporaryParent, operation: operation)
        }
    }

    /// Writes every byte, retrying short writes and `EINTR`.
    static func writeAll(_ data: Data, to fd: Int32, operation: String) throws {
        try data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            guard var pointer = buffer.baseAddress else { return }
            var remaining = buffer.count
            while remaining > 0 {
                let written = write(fd, pointer, remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw POSIXErrorMapping.error(errno: errno, operation: "\(operation) write")
                }
                remaining -= written
                pointer = pointer.advanced(by: written)
            }
        }
    }
}
