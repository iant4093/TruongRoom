import CryptoKit
import Darwin
import Foundation
import PhotoContracts
import PhotoDomain

/// Copy import transfer (S03 brief section 2.3):
/// reserved name (done by the caller) → own `.partial` created with `O_CREAT|O_EXCL`
/// (or an APFS `clonefile` on the same volume) → `F_FULLFSYNC` → close → **independent
/// re-open and re-hash** → exclusive rename (`RENAME_EXCL`) → folder flush.
/// Existing files are never overwritten or deleted. The only file ever removed is the
/// app's own `.truongroom-<command-id>.partial`.
extension FileImportAccess {
    public func occupancy(root: URL, relativePath: String) throws -> DestinationOccupancy {
        guard ImportPaths.isSafeRelativePath(relativePath) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "unsafe destination path")
        }
        guard let info = try lstatIfPresent(root.appending(path: relativePath, directoryHint: .notDirectory), operation: "stat destination") else {
            return .absent
        }
        return info.isRegularFile ? .regularFile : .other
    }

    public func transfer(
        source: URL, expectedHash: PhotoDomain.SHA256Digest?, destinationRoot: URL, relativePath: String,
        partialName: String, allowClone: Bool, isCancelled: @escaping @Sendable () -> Bool
    ) throws -> TransferResult {
        guard ImportPaths.isSafeRelativePath(relativePath), ImportPaths.isOwnPartialName(partialName) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "unsafe destination or partial name")
        }
        let finalURL = destinationRoot.appending(path: relativePath, directoryHint: .notDirectory)
        let folder = finalURL.deletingLastPathComponent()
        try Self.createFolders(for: relativePath, under: destinationRoot)
        let partialURL = folder.appending(path: partialName, directoryHint: .notDirectory)
        // A partial left by an interrupted attempt of this same command is ours: remove it.
        _ = try Self.removePartial(at: partialURL)

        let openedSource = try pathSyscall(source) { path in open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW) }
        guard openedSource.succeeded else {
            throw POSIXErrorMapping.error(errno: openedSource.errorNumber, operation: "open import source read-only")
        }
        let sourceFD = openedSource.value
        defer { close(sourceFD) }
        var sourceInfo = stat()
        guard fstat(sourceFD, &sourceInfo) == 0 else {
            throw POSIXErrorMapping.error(errno: errno, operation: "stat import source")
        }
        let folderDevice = try deviceNumber(of: folder)

        var created = false
        var renamed = false
        defer {
            if created && !renamed { _ = try? Self.removePartial(at: partialURL) }
        }

        var method = TransferMethod.copied
        var hashReadDuringTransfer: PhotoDomain.SHA256Digest
        if allowClone && sourceInfo.st_dev == folderDevice {
            let cloned = try pathSyscall(source, partialURL) { from, to in clonefile(from, to, UInt32(CLONE_NOFOLLOW)) }
            if cloned.succeeded {
                created = true
                method = .cloned
            } else if cloned.errorNumber != ENOTSUP && cloned.errorNumber != EXDEV {
                throw POSIXErrorMapping.error(errno: cloned.errorNumber, operation: "clone import file")
            }
        }
        if method == .cloned {
            // A clone shares blocks; the source is still read and hashed on its own.
            let hashed = try StreamingSHA256.digest(readingFrom: sourceFD, operation: "hash import source", isCancelled: isCancelled)
            hashReadDuringTransfer = hashed.digest
            try Self.flushFile(at: partialURL)
        } else {
            let openedPartial = try pathSyscall(partialURL) { path in
                open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o644)
            }
            guard openedPartial.succeeded else {
                throw POSIXErrorMapping.error(errno: openedPartial.errorNumber, operation: "create partial copy")
            }
            created = true
            let partialFD = openedPartial.value
            do {
                hashReadDuringTransfer = try Self.copyHashing(from: sourceFD, to: partialFD, isCancelled: isCancelled)
                try FileDurability.fullSync(fileDescriptor: partialFD, operation: "flush partial copy")
            } catch {
                close(partialFD)
                throw error
            }
            if close(partialFD) != 0 {
                throw POSIXErrorMapping.error(errno: errno, operation: "close partial copy")
            }
        }

        // Independent verification: a fresh read-only open of the written file.
        let verified = try readFacts(of: partialURL, hashContent: true, isCancelled: isCancelled)
        guard let verifiedHash = verified.contentHash, verifiedHash == hashReadDuringTransfer,
              verified.byteLength == Int64(sourceInfo.st_size), expectedHash.map({ $0 == verifiedHash }) ?? true
        else {
            throw PhotoError(
                .integrityFailure, detail: .transferVerificationFailed,
                safeDiagnostic: "the copy's independent re-read does not match the source hash"
            )
        }
        if isCancelled() { throw PhotoError(.cancelled, safeDiagnostic: "copy cancelled before rename") }

        let renameResult = try pathSyscall(partialURL, finalURL) { from, to in renamex_np(from, to, UInt32(RENAME_EXCL)) }
        guard renameResult.succeeded else {
            throw POSIXErrorMapping.error(errno: renameResult.errorNumber, operation: "rename verified copy")
        }
        renamed = true
        try FileDurability.syncDirectory(folder, operation: "flush destination folder")
        let finalFacts = try readFacts(of: finalURL, hashContent: false, isCancelled: { false })
        return TransferResult(
            relativePath: relativePath,
            facts: SourceReadFacts(
                byteLength: finalFacts.byteLength, modificationNanoseconds: finalFacts.modificationNanoseconds,
                volumeUUID: finalFacts.volumeUUID, locationKey: finalFacts.locationKey, contentHash: verifiedHash
            ),
            method: method
        )
    }

    public func adoptExisting(
        destinationRoot: URL, relativePath: String, expectedHash: PhotoDomain.SHA256Digest,
        isCancelled: @escaping @Sendable () -> Bool
    ) throws -> TransferResult? {
        guard ImportPaths.isSafeRelativePath(relativePath) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "unsafe destination path")
        }
        let url = destinationRoot.appending(path: relativePath, directoryHint: .notDirectory)
        guard try lstatIfPresent(url, operation: "stat reserved destination")?.isRegularFile == true else { return nil }
        let facts = try readFacts(of: url, hashContent: true, isCancelled: isCancelled)
        guard facts.contentHash == expectedHash else { return nil }
        return TransferResult(relativePath: relativePath, facts: facts, method: .adopted)
    }

    public func removeOwnPartial(destinationRoot: URL, relativePath: String, partialName: String) throws -> Bool {
        guard ImportPaths.isSafeRelativePath(relativePath), ImportPaths.isOwnPartialName(partialName) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "refusing to remove a file that is not the app's own partial copy")
        }
        let folder = destinationRoot.appending(path: relativePath, directoryHint: .notDirectory).deletingLastPathComponent()
        return try Self.removePartial(at: folder.appending(path: partialName, directoryHint: .notDirectory))
    }

    // MARK: Helpers

    /// Unlinks exactly one file whose name is the app's own `.partial` pattern. The only
    /// removal in import code (allowlisted by the no-source-deletion test).
    static func removePartial(at url: URL) throws -> Bool {
        guard ImportPaths.isOwnPartialName(url.lastPathComponent) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "refusing to remove a file that is not the app's own partial copy")
        }
        guard let info = try lstatIfPresent(url, operation: "stat partial copy") else { return false }
        guard info.isRegularFile else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "a non-file object has the partial copy's name")
        }
        let removed = try pathSyscall(url) { path in unlink(path) } // import-removal-allowlist: own .partial only
        guard removed.succeeded else {
            if removed.errorNumber == ENOENT { return false }
            throw POSIXErrorMapping.error(errno: removed.errorNumber, operation: "remove partial copy")
        }
        try FileDurability.syncDirectory(url.deletingLastPathComponent(), operation: "flush folder after removing partial")
        return true
    }

    /// Creates the destination's intermediate folders (never replacing anything) and
    /// flushes each parent whose entries changed.
    static func createFolders(for relativePath: String, under root: URL) throws {
        let components = relativePath.split(separator: "/").dropLast()
        var current = root
        for component in components {
            let next = current.appending(path: String(component), directoryHint: .isDirectory)
            if let info = try lstatIfPresent(next, operation: "stat destination folder") {
                guard info.isDirectory else {
                    throw PhotoError(.invalidInput, detail: .targetExists, safeDiagnostic: "a file blocks a destination folder name")
                }
            } else {
                let made = try pathSyscall(next) { path in mkdir(path, 0o755) }
                if !made.succeeded && made.errorNumber != EEXIST {
                    throw POSIXErrorMapping.error(errno: made.errorNumber, operation: "create destination folder")
                }
                try FileDurability.syncDirectory(current, operation: "flush destination parent folder")
            }
            current = next
        }
    }

    /// Reads the source in 1 MiB chunks, hashing and writing every byte.
    static func copyHashing(from source: Int32, to destination: Int32, isCancelled: () -> Bool) throws -> PhotoDomain.SHA256Digest {
        var hasher = SHA256()
        let size = StreamingSHA256.chunkSize
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: size, alignment: 16)
        defer { buffer.deallocate() }
        while true {
            if isCancelled() { throw PhotoError(.cancelled, safeDiagnostic: "copy cancelled") }
            let count = read(source, buffer.baseAddress, size)
            if count < 0 {
                if errno == EINTR { continue }
                throw POSIXErrorMapping.error(errno: errno, operation: "read import source")
            }
            if count == 0 { break }
            let chunk = UnsafeRawBufferPointer(rebasing: buffer[0..<count])
            hasher.update(bufferPointer: chunk)
            var offset = 0
            while offset < count {
                let written = write(destination, chunk.baseAddress!.advanced(by: offset), count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw POSIXErrorMapping.error(errno: errno, operation: "write partial copy")
                }
                offset += written
            }
        }
        return StreamingSHA256.makeDigest(hasher.finalize())
    }

    static func flushFile(at url: URL) throws {
        let opened = try pathSyscall(url) { path in open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW) }
        guard opened.succeeded else {
            throw POSIXErrorMapping.error(errno: opened.errorNumber, operation: "open clone for flush")
        }
        defer { close(opened.value) }
        try FileDurability.fullSync(fileDescriptor: opened.value, operation: "flush clone")
    }
}
