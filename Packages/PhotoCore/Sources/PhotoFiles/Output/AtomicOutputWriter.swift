import Darwin
import Foundation
import os
import PhotoContracts
import PhotoDomain

/// Atomic export writes (S06 brief section 4.1; patterns of FileDurability and VerifiedCopy):
///
/// 1. the destination folder is opened `O_DIRECTORY` (inside the caller's security scope);
/// 2. the item attempt's temporary `.truongroom-export-<token>-a<attempt>.partial` is created
///    with `openat(…, O_WRONLY|O_CREAT|O_EXCL|O_CLOEXEC|O_NOFOLLOW, 0644)`: dot-prefixed, no image
///    extension, so Finder, Photos and Quick Look never treat it as a photo;
/// 3. the encoder streams into it (`write` retried on `EINTR`, the first errno kept: a real
///    `ENOSPC`/`EDQUOT` is `diskFull`);
/// 4. verification reopens it read-only and streams SHA-256;
/// 5. lane F: `fsync` + `F_FULLFSYNC`, `close` (both checked), the catalog accept point, then
///    `renameatx_np(dirfd, temp, dirfd, final, RENAME_EXCL)` (never an overwrite: `EEXIST` means
///    the name was taken after preflight) and a folder flush.
///
/// The only removal in export code is `unlinkat` of the job's own temporaries (lines marked
/// `export-removal-allowlist`; an allowlist test enforces it).
public struct AtomicOutputWriter: OutputFileAccess {
    /// `RENAME_EXCL` of `<stdio.h>` (`renameatx_np` flags).
    static let renameExclusive: UInt32 = 0x0000_0004
    /// Upper bound of one destination listing (S06 brief 4.2: one bounded listing).
    public static let defaultListingLimit = 200_000

    public init() {}

    // MARK: Destination facts

    public func destinationFacts(_ folder: URL) throws -> OutputDestinationFacts {
        var info = statfs()
        let status = try pathSyscall(folder) { path in statfs(path, &info) }
        guard status.succeeded else {
            throw POSIXErrorMapping.error(errno: status.errorNumber, operation: "statfs export destination")
        }
        let fileSystem = withUnsafeBytes(of: info.f_fstypename) { raw -> String in
            let bytes = raw.prefix { $0 != 0 }
            return String(decoding: bytes, as: UTF8.self)
        }
        let volume = try? folder.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        let blockSize = Int64(info.f_bsize)
        return OutputDestinationFacts(
            displayName: folder.lastPathComponent.isEmpty ? "Folder" : folder.lastPathComponent,
            volumeUUID: volume ?? nil,
            fileSystem: fileSystem,
            isLocal: (info.f_flags & UInt32(MNT_LOCAL)) != 0,
            isReadOnly: (info.f_flags & UInt32(MNT_RDONLY)) != 0,
            availableBytes: Int64(info.f_bavail) * blockSize,
            capacityBytes: Int64(info.f_blocks) * blockSize
        )
    }

    public func isInside(_ folder: URL, package: URL) -> Bool {
        let a = folder.standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false)
        let b = package.standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false)
        let trimmedA = a.hasSuffix("/") ? String(a.dropLast()) : a
        let trimmedB = b.hasSuffix("/") ? String(b.dropLast()) : b
        return trimmedA == trimmedB || trimmedA.hasPrefix(trimmedB + "/")
    }

    public func existingNames(in folder: URL, limit: Int = AtomicOutputWriter.defaultListingLimit) throws -> [String] {
        let fd = try openFolder(folder, operation: "list export destination")
        guard let directory = fdopendir(fd) else {
            let code = errno
            close(fd)
            throw POSIXErrorMapping.error(errno: code, operation: "list export destination")
        }
        defer { closedir(directory) }
        var names: [String] = []
        while let entry = readdir(directory) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { raw -> String in
                String(decoding: raw.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if name == "." || name == ".." { continue }
            names.append(name)
            if names.count > limit {
                throw PhotoError(.resourceUnavailable, safeDiagnostic: "the export destination holds more than \(limit) entries")
            }
        }
        return names
    }

    // MARK: Temporaries

    public func createTemporary(in folder: URL, name: String) throws -> any OutputTemporaryFile {
        guard OutputNaming.isOwnPartialName(name) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "not an export temporary name")
        }
        let directory = try openFolder(folder, operation: "open export destination")
        let fd = name.withCString { openat(directory, $0, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o644) }
        if fd < 0 {
            let code = errno
            close(directory)
            throw POSIXErrorMapping.error(errno: code, operation: "create export temporary")
        }
        return OutputTemporary(folder: folder, name: name, directory: directory, fd: fd)
    }

    public func digestTemporary(_ temporary: any OutputTemporaryFile) throws -> (digest: SHA256Digest, bytes: Int64) {
        guard let own = temporary as? OutputTemporary else {
            throw PhotoError(.invalidInput, safeDiagnostic: "not an export temporary of this writer")
        }
        if let error = own.firstError { throw error }
        let fd = own.name.withCString { openat(own.directory, $0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW) }
        guard fd >= 0 else { throw POSIXErrorMapping.error(errno: errno, operation: "reopen export temporary") }
        defer { close(fd) }
        let result = try StreamingSHA256.digest(readingFrom: fd, operation: "hash export temporary")
        return (result.digest, result.byteCount)
    }

    public func flushAndClose(_ temporary: any OutputTemporaryFile) throws {
        guard let own = temporary as? OutputTemporary else {
            throw PhotoError(.invalidInput, safeDiagnostic: "not an export temporary of this writer")
        }
        try own.flushAndClose()
    }

    public func promote(_ temporary: any OutputTemporaryFile, to finalName: String) throws -> OutputPromotion {
        guard let own = temporary as? OutputTemporary else {
            throw PhotoError(.invalidInput, safeDiagnostic: "not an export temporary of this writer")
        }
        return try Self.renameExclusive(directory: own.directory, from: own.name, to: finalName)
    }

    public func promoteLeftover(temporaryName: String, to finalName: String, in folder: URL) throws -> OutputPromotion {
        guard OutputNaming.isOwnPartialName(temporaryName) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "not an export temporary name")
        }
        let directory = try openFolder(folder, operation: "open export destination")
        defer { close(directory) }
        return try Self.renameExclusive(directory: directory, from: temporaryName, to: finalName)
    }

    static func renameExclusive(directory: Int32, from: String, to finalName: String) throws -> OutputPromotion {
        guard !OutputNaming.isRefusedFinalName(finalName) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "refused export file name")
        }
        let result = from.withCString { source in
            finalName.withCString { target in renameatx_np(directory, source, directory, target, renameExclusive) }
        }
        if result == 0 { return .promoted }
        let code = errno
        switch code {
        case EEXIST: return .nameTaken
        case ENOTSUP, EINVAL: return .unsupported
        default: throw POSIXErrorMapping.error(errno: code, operation: "rename export output")
        }
    }

    public func syncFolder(_ folder: URL) throws {
        let fd = try openFolder(folder, operation: "flush export destination")
        defer { close(fd) }
        try FileDurability.fullSync(fileDescriptor: fd, operation: "flush export destination")
    }

    public func discard(_ temporary: any OutputTemporaryFile) {
        guard let own = temporary as? OutputTemporary else { return }
        own.discard()
    }

    public func removeOwnTemporaries(in folder: URL, tokens: Set<UUID>) throws -> Int {
        guard !tokens.isEmpty else { return 0 }
        let names = try existingNames(in: folder)
        let directory = try openFolder(folder, operation: "open export destination")
        defer { close(directory) }
        var removed = 0
        for name in names {
            guard let parsed = OutputNaming.partialToken(name), tokens.contains(parsed.token) else { continue }
            if name.withCString({ unlinkat(directory, $0, 0) }) == 0 { removed += 1 } // export-removal-allowlist
        }
        return removed
    }

    public func fileFacts(name: String, in folder: URL) throws -> (digest: SHA256Digest, bytes: Int64)? {
        let directory = try openFolder(folder, operation: "open export destination")
        defer { close(directory) }
        let fd = name.withCString { openat(directory, $0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW) }
        if fd < 0 {
            let code = errno
            if code == ENOENT { return nil }
            throw POSIXErrorMapping.error(errno: code, operation: "open export output")
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw POSIXErrorMapping.error(errno: errno, operation: "stat export output") }
        guard info.isRegularFile else { return nil }
        let result = try StreamingSHA256.digest(readingFrom: fd, operation: "hash export output")
        return (result.digest, result.byteCount)
    }

    private func openFolder(_ folder: URL, operation: String) throws -> Int32 {
        let opened = try pathSyscall(folder) { path in open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        guard opened.succeeded else { throw POSIXErrorMapping.error(errno: opened.errorNumber, operation: operation) }
        return opened.value
    }
}

/// One item attempt's temporary: the folder descriptor and the write descriptor.
///
/// `@unchecked Sendable`: its mutable state (descriptors, counters, first error) is guarded by
/// an unfair lock; ImageIO calls `write` from the heavy lane thread only.
final class OutputTemporary: OutputTemporaryFile, @unchecked Sendable {
    let folder: URL
    let name: String
    let directory: Int32
    private struct State {
        var fd: Int32
        var bytes: Int64 = 0
        var error: PhotoError?
        var discarded = false
    }

    private let state: OSAllocatedUnfairLock<State>

    init(folder: URL, name: String, directory: Int32, fd: Int32) {
        self.folder = folder
        self.name = name
        self.directory = directory
        state = OSAllocatedUnfairLock(initialState: State(fd: fd))
    }

    deinit {
        let fd = state.withLock { $0.fd }
        if fd >= 0 { close(fd) }
        close(directory)
    }

    var url: URL { folder.appending(path: name, directoryHint: .notDirectory) }
    var firstError: PhotoError? { state.withLock { $0.error } }
    var bytesWritten: Int64 { state.withLock { $0.bytes } }

    func write(_ bytes: UnsafeRawBufferPointer) -> Bool {
        state.withLockUnchecked { state -> Bool in
            guard state.error == nil, state.fd >= 0 else { return false }
            guard var pointer = bytes.baseAddress else { return true }
            var remaining = bytes.count
            while remaining > 0 {
                let written = Darwin.write(state.fd, pointer, remaining)
                if written < 0 {
                    let code = errno
                    if code == EINTR { continue }
                    state.error = POSIXErrorMapping.error(errno: code, operation: "write export temporary")
                    return false
                }
                remaining -= written
                state.bytes += Int64(written)
                pointer = pointer.advanced(by: written)
            }
            return true
        }
    }

    func flushAndClose() throws {
        try state.withLockUnchecked { state in
            if let error = state.error { throw error }
            guard state.fd >= 0 else { return }
            do {
                try FileDurability.fullSync(fileDescriptor: state.fd, operation: "flush export temporary")
            } catch {
                let typed = error as? PhotoError ?? PhotoError(.ioFailure, safeDiagnostic: "flush export temporary failed")
                state.error = typed
                throw typed
            }
            let closed = close(state.fd)
            let code = errno
            state.fd = -1
            if closed != 0 {
                let typed = POSIXErrorMapping.error(errno: code, operation: "close export temporary")
                state.error = typed
                throw typed
            }
        }
    }

    func discard() {
        state.withLock { state in
            if state.fd >= 0 {
                close(state.fd)
                state.fd = -1
            }
            guard !state.discarded, OutputNaming.isOwnPartialName(name) else { return }
            state.discarded = true
            _ = name.withCString { unlinkat(directory, $0, 0) } // export-removal-allowlist
        }
    }
}
