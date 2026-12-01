import Darwin
import Foundation
import PhotoDomain

/// Maps POSIX and Foundation file errors to the typed codes of document 26.
///
/// Diagnostics name the operation and the errno symbol only, never a path.
public enum POSIXErrorMapping {
    /// The typed error for a failed system call.
    public static func error(errno code: Int32, operation: String) -> PhotoError {
        let diagnostic = "\(operation) failed: \(symbol(for: code)) (\(code))"
        switch code {
        case ENOENT, ENOTDIR:
            return PhotoError(.sourceUnavailable, safeDiagnostic: diagnostic)
        case EACCES, EPERM:
            return PhotoError(.permissionDenied, safeDiagnostic: diagnostic)
        case EROFS:
            return PhotoError(.permissionDenied, safeDiagnostic: diagnostic)
        case ENOSPC, EDQUOT:
            return PhotoError(.diskFull, safeDiagnostic: diagnostic)
        case EWOULDBLOCK, EBUSY:
            return PhotoError(.resourceUnavailable, safeDiagnostic: diagnostic)
        case EEXIST:
            return PhotoError(.invalidInput, detail: .targetExists, safeDiagnostic: diagnostic)
        case ELOOP, ENAMETOOLONG, EISDIR, EINVAL:
            return PhotoError(.invalidInput, safeDiagnostic: diagnostic)
        case EINTR, EIO, ETIMEDOUT:
            return PhotoError(.ioFailure, retryability: .transient, safeDiagnostic: diagnostic)
        case ENXIO, ENODEV, ESTALE:
            return PhotoError(.sourceUnavailable, safeDiagnostic: diagnostic)
        default:
            return PhotoError(.ioFailure, safeDiagnostic: diagnostic)
        }
    }

    /// Maps any error thrown by Foundation file APIs. A ``PhotoError`` passes through.
    public static func error(from error: any Error, operation: String) -> PhotoError {
        if let photoError = error as? PhotoError { return photoError }
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain {
            return self.error(errno: Int32(nsError.code), operation: operation)
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == NSPOSIXErrorDomain {
            return self.error(errno: Int32(underlying.code), operation: operation)
        }
        if nsError.domain == NSCocoaErrorDomain {
            let diagnostic = "\(operation) failed: Cocoa error \(nsError.code)"
            switch CocoaError.Code(rawValue: nsError.code) {
            case .fileNoSuchFile, .fileReadNoSuchFile:
                return PhotoError(.sourceUnavailable, safeDiagnostic: diagnostic)
            case .fileReadNoPermission, .fileWriteNoPermission:
                return PhotoError(.permissionDenied, safeDiagnostic: diagnostic)
            case .fileWriteOutOfSpace:
                return PhotoError(.diskFull, safeDiagnostic: diagnostic)
            case .fileWriteFileExists:
                return PhotoError(.invalidInput, detail: .targetExists, safeDiagnostic: diagnostic)
            case .fileWriteVolumeReadOnly:
                return PhotoError(.permissionDenied, safeDiagnostic: diagnostic)
            default:
                return PhotoError(.ioFailure, safeDiagnostic: diagnostic)
            }
        }
        return PhotoError(.ioFailure, safeDiagnostic: "\(operation) failed: \(nsError.domain) \(nsError.code)")
    }

    /// The errno symbol (for example `ENOSPC`), never a message that could embed a path.
    public static func symbol(for code: Int32) -> String {
        switch code {
        case ENOENT: "ENOENT"
        case ENOTDIR: "ENOTDIR"
        case EACCES: "EACCES"
        case EPERM: "EPERM"
        case EROFS: "EROFS"
        case ENOSPC: "ENOSPC"
        case EDQUOT: "EDQUOT"
        case EWOULDBLOCK: "EWOULDBLOCK"
        case EBUSY: "EBUSY"
        case EEXIST: "EEXIST"
        case ELOOP: "ELOOP"
        case ENAMETOOLONG: "ENAMETOOLONG"
        case EISDIR: "EISDIR"
        case EINVAL: "EINVAL"
        case EINTR: "EINTR"
        case EIO: "EIO"
        case ETIMEDOUT: "ETIMEDOUT"
        case ENXIO: "ENXIO"
        case ENODEV: "ENODEV"
        case ESTALE: "ESTALE"
        case ENOTEMPTY: "ENOTEMPTY"
        case ENOTSUP: "ENOTSUP"
        default: "errno"
        }
    }
}

/// Runs `body` with the file-system representation of `url`. Throws only ``PhotoError``.
func withFileSystemPath<T>(_ url: URL, _ body: (UnsafePointer<CChar>) throws -> T) throws -> T {
    try url.withUnsafeFileSystemRepresentation { pointer in
        guard let pointer else {
            throw PhotoError(.invalidInput, safeDiagnostic: "path has no file system representation")
        }
        return try body(pointer)
    }
}

/// The result of a path-based system call and the `errno` captured immediately after it,
/// before any other code can overwrite `errno`.
struct SyscallResult {
    let value: Int32
    let errorNumber: Int32
    var succeeded: Bool { value >= 0 }
}

/// Runs one path-based system call and captures its `errno` inside the closure.
func pathSyscall(_ url: URL, _ call: (UnsafePointer<CChar>) -> Int32) throws -> SyscallResult {
    try withFileSystemPath(url) { path in
        let value = call(path)
        return SyscallResult(value: value, errorNumber: value < 0 ? errno : 0)
    }
}

/// Runs one two-path system call (for example `rename`) and captures its `errno`.
func pathSyscall(_ first: URL, _ second: URL, _ call: (UnsafePointer<CChar>, UnsafePointer<CChar>) -> Int32) throws -> SyscallResult {
    try withFileSystemPath(first) { a in
        try withFileSystemPath(second) { b in
            let value = call(a, b)
            return SyscallResult(value: value, errorNumber: value < 0 ? errno : 0)
        }
    }
}

/// `lstat` of a URL. Returns nil for ENOENT; other failures throw.
func lstatIfPresent(_ url: URL, operation: String) throws -> stat? {
    try withFileSystemPath(url) { path -> stat? in
        var info = stat()
        if lstat(path, &info) == 0 { return info }
        let code = errno
        if code == ENOENT { return nil }
        throw POSIXErrorMapping.error(errno: code, operation: operation)
    }
}

extension stat {
    var isRegularFile: Bool { (st_mode & S_IFMT) == S_IFREG }
    var isDirectory: Bool { (st_mode & S_IFMT) == S_IFDIR }
}
