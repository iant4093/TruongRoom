import Darwin
import Foundation
import os
import PhotoContracts
import PhotoDomain

/// The catalog writer lock: `flock(LOCK_EX | LOCK_NB)` on the package's permanent,
/// zero-length `catalog.lock` (orchestrator decision C-2).
///
/// - `flock` locks belong to the open file description, so the OS releases them when the
///   process dies (including SIGKILL), and two opens conflict even inside one process.
///   SQLite's own POSIX `fcntl` locks on the database are on other files and unaffected.
/// - There is no PID file and no stale-lock stealing (document 26). The lock file is never
///   unlinked or replaced; unlinking would let a second process lock a new inode.
/// - Held from before any database open until after the database is closed.
public final class FlockWriterLease: CatalogWriterLease {
    public let packageURL: URL
    /// The locked descriptor, or -1 once released.
    private let descriptor: OSAllocatedUnfairLock<Int32>

    private init(packageURL: URL, fd: Int32) {
        self.packageURL = packageURL
        self.descriptor = OSAllocatedUnfairLock(initialState: fd)
    }

    deinit {
        release()
    }

    /// Opens the lock file read-only (enough for `flock`) and takes the exclusive lock
    /// without blocking. Only a new package's creation may create the lock file
    /// (`creatingLockFile`); opening an existing package never creates or writes anything
    /// before the version gates pass — a missing lock file there is an incomplete package.
    /// Held elsewhere → `resourceUnavailable` / `catalogInUse` (transient).
    public static func acquire(for paths: CatalogPackagePaths, creatingLockFile: Bool = false) throws -> FlockWriterLease {
        let flags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW | (creatingLockFile ? O_CREAT : 0)
        let opened = try pathSyscall(paths.lockURL) { path in open(path, flags, 0o644) }
        guard opened.succeeded else {
            if opened.errorNumber == ENOENT && !creatingLockFile {
                throw PhotoError(
                    .unsupportedFormat, detail: .incompleteCatalog,
                    safeDiagnostic: "catalog package has no catalog.lock"
                )
            }
            throw POSIXErrorMapping.error(errno: opened.errorNumber, operation: "open catalog lock")
        }
        let fd = opened.value
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            let code = errno
            close(fd)
            throw POSIXErrorMapping.error(errno: code, operation: "stat catalog lock")
        }
        guard info.isRegularFile else {
            close(fd)
            throw PhotoError(.unsupportedFormat, detail: .notACatalog, safeDiagnostic: "catalog lock is not a regular file")
        }
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            if code == EINTR { continue }
            close(fd)
            if code == EWOULDBLOCK {
                throw PhotoError(
                    .resourceUnavailable, detail: .catalogInUse, retryability: .transient,
                    safeDiagnostic: "catalog writer lock is held by another process or session"
                )
            }
            throw POSIXErrorMapping.error(errno: code, operation: "lock catalog")
        }
        return FlockWriterLease(packageURL: paths.packageURL, fd: fd)
    }

    public var isHeld: Bool {
        descriptor.withLock { $0 >= 0 }
    }

    public func release() {
        descriptor.withLock { fd in
            guard fd >= 0 else { return }
            _ = flock(fd, LOCK_UN)
            _ = close(fd)
            fd = -1
        }
    }
}
