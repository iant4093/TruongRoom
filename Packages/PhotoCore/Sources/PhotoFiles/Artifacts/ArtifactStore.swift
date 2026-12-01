import Darwin
import Foundation
import PhotoContracts
import PhotoDomain

/// The content-addressed artifact store of one catalog package (documents 21/26/30; S05 brief
/// section 4.3). It only moves, flushes and hashes bytes; a format codec validates them.
///
/// ```text
/// staging/<command-uuid>/<ordinal>.partial   written O_CREAT|O_EXCL|O_NOFOLLOW, flushed, verified
/// artifacts/<hex[0..2]>/<hex64>              renamex_np(RENAME_EXCL), 0444, directories flushed
/// ```
///
/// Ordering per artifact: write → `fsync` + `F_FULLFSYNC` → flush the staging folder → re-read:
/// length, SHA-256 and a full decode → `chmod 0444` → exclusive rename → flush the shard folder
/// (and `artifacts/` when the shard folder is new) and the staging folder. Only then may a
/// catalog transaction reference the hash. A crash before the transaction leaves the old head
/// and possibly an orphan, which the verifier reports and the backup slice will sweep (C5-15).
public final class PackageArtifactStore: ArtifactStoring, Sendable {
    /// One step that touches the file system, for DEBUG fault injection (T16).
    public enum Step: String, Sendable, CaseIterable {
        case createStagingFolder, createFile, write, flushFile, flushStagingFolder, reread, setReadOnly
        case createShardFolder, flushArtifactsFolder, rename, flushShardFolder, readPromoted
    }

    public let paths: CatalogPackagePaths
    private let boundaryObserver: (@Sendable (ArtifactBoundary, SHA256Digest) -> Void)?
    #if DEBUG
    private let faultInjection: (@Sendable (Step) throws -> Void)?
    #endif

    /// `boundaryObserver` is used only by the test-only DurabilityHost (A1–A4 markers); the
    /// app passes none.
    public init(paths: CatalogPackagePaths, boundaryObserver: (@Sendable (ArtifactBoundary, SHA256Digest) -> Void)? = nil) {
        self.paths = paths
        self.boundaryObserver = boundaryObserver
        #if DEBUG
        faultInjection = nil
        #endif
    }

    #if DEBUG
    /// Test-only: throws the injected error before a step (compiled out of Release).
    public init(paths: CatalogPackagePaths, faultInjection: @escaping @Sendable (Step) throws -> Void) {
        self.paths = paths
        boundaryObserver = nil
        self.faultInjection = faultInjection
    }
    #endif

    private func inject(_ step: Step) throws {
        #if DEBUG
        try faultInjection?(step)
        #endif
    }

    // MARK: Layout

    public static func stagingFolder(_ paths: CatalogPackagePaths, commandID: CommandID) -> URL {
        paths.stagingURL.appending(path: commandID.description, directoryHint: .isDirectory)
    }

    public static func promotedURL(_ paths: CatalogPackagePaths, hash: SHA256Digest) -> URL {
        paths.promotedArtifactURL(hash)
    }

    // MARK: Stage

    public func stage(_ bytes: Data, commandID: CommandID, ordinal: Int, codec: any ArtifactFormatCodec) throws -> StagedArtifact {
        guard !bytes.isEmpty, ordinal >= 0 else {
            throw PhotoError(.invalidInput, commandID: commandID, safeDiagnostic: "an artifact must have bytes and a non-negative ordinal")
        }
        // Validate before writing: a codec rejection never leaves a file behind.
        do {
            try codec.validate(bytes)
        } catch {
            throw Self.integrity(error, commandID: commandID, "artifact bytes do not decode as \(codec.formatID)")
        }
        let hash = StreamingSHA256.digest(of: bytes)
        let folder = Self.stagingFolder(paths, commandID: commandID)
        try inject(.createStagingFolder)
        let made = try pathSyscall(folder) { path in mkdir(path, 0o755) }
        if !made.succeeded && made.errorNumber != EEXIST {
            throw POSIXErrorMapping.error(errno: made.errorNumber, operation: "create artifact staging folder")
        }
        if made.succeeded {
            try FileDurability.syncDirectory(paths.stagingURL, operation: "flush staging folder")
        }
        let file = folder.appending(path: "\(ordinal).partial", directoryHint: .notDirectory)
        try inject(.createFile)
        let opened = try pathSyscall(file) { path in open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600) }
        guard opened.succeeded else {
            throw POSIXErrorMapping.error(errno: opened.errorNumber, operation: "create staged artifact")
        }
        let fd = opened.value
        do {
            try inject(.write)
            try FileDurability.writeAll(bytes, to: fd, operation: "write staged artifact")
            boundaryObserver?(.stagedUnflushed, hash)
            try inject(.flushFile)
            try FileDurability.fullSync(fileDescriptor: fd, operation: "flush staged artifact")
        } catch {
            close(fd)
            _ = try? pathSyscall(file) { path in unlink(path) }
            throw error
        }
        guard close(fd) == 0 else {
            throw POSIXErrorMapping.error(errno: errno, operation: "close staged artifact")
        }
        try inject(.flushStagingFolder)
        try FileDurability.syncDirectory(folder, operation: "flush artifact staging folder")
        // Independent re-read of what is on disk: length, SHA-256 and a full decode.
        try inject(.reread)
        let reread = try Self.readWhole(file, operation: "re-read staged artifact")
        guard reread.count == bytes.count, StreamingSHA256.digest(of: reread) == hash else {
            throw PhotoError(.integrityFailure, commandID: commandID, safeDiagnostic: "staged artifact re-read differs from the bytes written")
        }
        do {
            try codec.validate(reread)
        } catch {
            throw Self.integrity(error, commandID: commandID, "staged artifact does not decode after the re-read")
        }
        boundaryObserver?(.stagedFlushed, hash)
        return StagedArtifact(
            commandID: commandID, ordinal: ordinal, stagingURL: file, hash: hash, byteLength: Int64(bytes.count),
            formatID: codec.formatID, formatVersion: codec.formatVersion
        )
    }

    // MARK: Promote

    public func promote(_ staged: StagedArtifact) throws -> PromotedArtifact {
        let destination = Self.promotedURL(paths, hash: staged.hash)
        let shard = destination.deletingLastPathComponent()
        try inject(.setReadOnly)
        let mode = try pathSyscall(staged.stagingURL) { path in chmod(path, 0o444) }
        guard mode.succeeded else { throw POSIXErrorMapping.error(errno: mode.errorNumber, operation: "make staged artifact read-only") }
        try inject(.createShardFolder)
        let made = try pathSyscall(shard) { path in mkdir(path, 0o755) }
        if !made.succeeded && made.errorNumber != EEXIST {
            throw POSIXErrorMapping.error(errno: made.errorNumber, operation: "create artifact shard folder")
        }
        if made.succeeded {
            try inject(.flushArtifactsFolder)
            try FileDurability.syncDirectory(paths.artifactsURL, operation: "flush artifacts folder")
        }
        try inject(.rename)
        var renamed = try pathSyscall(staged.stagingURL, destination) { from, to in renamex_np(from, to, UInt32(RENAME_EXCL)) }
        if !renamed.succeeded, renamed.errorNumber == EEXIST {
            // S05b review F2: refresh the existing file's time first; if the storage cleanup removed
            // it in between (ENOENT), promote the staged bytes after all instead of deduplicating
            // onto a file that is gone.
            let touched = try pathSyscall(destination) { path in utimes(path, nil) }
            if !touched.succeeded, touched.errorNumber == ENOENT {
                renamed = try pathSyscall(staged.stagingURL, destination) { from, to in renamex_np(from, to, UInt32(RENAME_EXCL)) }
            }
        }
        if !renamed.succeeded {
            guard renamed.errorNumber == EEXIST else {
                throw POSIXErrorMapping.error(errno: renamed.errorNumber, operation: "promote artifact")
            }
            // Content addressing: equal bytes are the same artifact; anything else at this
            // name is an integrity failure and both files are kept for diagnosis.
            let existing = try Self.readWhole(destination, operation: "read existing artifact")
            guard Int64(existing.count) == staged.byteLength, StreamingSHA256.digest(of: existing) == staged.hash else {
                throw PhotoError(
                    .integrityFailure, commandID: staged.commandID,
                    safeDiagnostic: "a different file already has this artifact's content address; both kept"
                )
            }
            // S05b: a deduplicated file is about to be referenced again; its modification time was
            // refreshed above, which keeps it inside the storage cleanup's 24 h grace (and its
            // re-check before unlinking) until the commit lands.
            let removed = try pathSyscall(staged.stagingURL) { path in unlink(path) }
            guard removed.succeeded else { throw POSIXErrorMapping.error(errno: removed.errorNumber, operation: "remove deduplicated staged artifact") }
            try FileDurability.syncDirectory(staged.stagingURL.deletingLastPathComponent(), operation: "flush artifact staging folder")
            return PromotedArtifact(
                hash: staged.hash, byteLength: staged.byteLength, formatID: staged.formatID, formatVersion: staged.formatVersion,
                outcome: .deduplicated
            )
        }
        boundaryObserver?(.renamedBeforeDirectoryFlush, staged.hash)
        try inject(.flushShardFolder)
        try FileDurability.syncDirectory(shard, operation: "flush artifact shard folder")
        try FileDurability.syncDirectory(staged.stagingURL.deletingLastPathComponent(), operation: "flush artifact staging folder")
        boundaryObserver?(.promoted, staged.hash)
        return PromotedArtifact(
            hash: staged.hash, byteLength: staged.byteLength, formatID: staged.formatID, formatVersion: staged.formatVersion,
            outcome: .promoted
        )
    }

    // MARK: Read

    public func read(hash: SHA256Digest, byteLength: Int64, codec: any ArtifactFormatCodec) throws -> Data {
        try inject(.readPromoted)
        let url = Self.promotedURL(paths, hash: hash)
        let bytes: Data
        do {
            bytes = try Self.readWhole(url, operation: "read artifact", limit: byteLength)
        } catch let error as PhotoError where error.code == .sourceUnavailable {
            throw PhotoError(.integrityFailure, safeDiagnostic: "a referenced artifact is missing")
        }
        // The whole file is hashed before any decode is exposed (document 21).
        guard Int64(bytes.count) == byteLength, StreamingSHA256.digest(of: bytes) == hash else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "a referenced artifact's bytes differ from its content address")
        }
        do {
            try codec.validate(bytes)
        } catch {
            throw Self.integrity(error, commandID: nil, "a referenced artifact does not decode as \(codec.formatID)")
        }
        return bytes
    }

    // MARK: Cleanup, sweep, inventory

    public func discardStaging(commandID: CommandID) throws {
        try Self.removeStagingFolder(Self.stagingFolder(paths, commandID: commandID))
        try FileDurability.syncDirectory(paths.stagingURL, operation: "flush staging folder")
    }

    public func sweepStaging(olderThan grace: TimeInterval, now: Date) throws -> StagingSweepReport {
        try Self.sweepStaging(paths, olderThan: grace, now: now)
    }

    /// The folder a Lightroom import stages its catalog copy in, inside its run folder (`LightroomStaging.stagedFolderName`).
    static let lightroomStagedFolderName = "lr"

    /// Removes only `staging/<lowercase-uuid>/` folders whose modification time is older than
    /// `grace`; every other entry (the manifest's `.catalog-manifest.json.*.tmp`, space probes)
    /// is counted and left alone.
    public static func sweepStaging(_ paths: CatalogPackagePaths, olderThan grace: TimeInterval, now: Date) throws -> StagingSweepReport {
        var report = StagingSweepReport()
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: paths.stagingURL.path(percentEncoded: false))
        } catch {
            throw POSIXErrorMapping.error(from: error, operation: "list staging folder")
        }
        for name in names.sorted() {
            let url = paths.stagingURL.appending(path: name, directoryHint: .isDirectory)
            guard let info = try lstatIfPresent(url, operation: "inspect staging entry") else { continue }
            guard info.isDirectory, Self.isCommandFolderName(name) else {
                report.otherEntries += 1
                continue
            }
            // Batch B1-I: `<uuid>/lr` is a staged copy of a Lightroom catalog (`LightroomStaging`). An unfinished
            // Lightroom import resumes from it at any age; its own sweep and Discard remove it. Never removed here
            // and never a failure (this sweep removes folders of plain files only): counted with the other entries.
            if let lightroom = try lstatIfPresent(url.appending(path: Self.lightroomStagedFolderName, directoryHint: .isDirectory),
                                                  operation: "inspect staging entry"), lightroom.isDirectory {
                report.otherEntries += 1
                continue
            }
            let modified = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
            guard now.timeIntervalSince1970 - modified > grace else {
                report.keptYoungFolders += 1
                continue
            }
            do {
                try removeStagingFolder(url)
                report.removedFolders += 1
            } catch {
                report.failures += 1
            }
        }
        if report.removedFolders > 0 {
            try FileDurability.syncDirectory(paths.stagingURL, operation: "flush staging folder after sweep")
        }
        return report
    }

    public func inventory() throws -> ArtifactInventory {
        var promoted: [ArtifactInventory.Entry] = []
        var unexpected = 0
        let manager = FileManager.default
        let shards = (try? manager.contentsOfDirectory(atPath: paths.artifactsURL.path(percentEncoded: false))) ?? []
        for shard in shards.sorted() {
            let shardURL = paths.artifactsURL.appending(path: shard, directoryHint: .isDirectory)
            guard let info = try lstatIfPresent(shardURL, operation: "inspect artifact shard"), info.isDirectory, shard.utf8.count == 2 else {
                unexpected += 1
                continue
            }
            for name in ((try? manager.contentsOfDirectory(atPath: shardURL.path(percentEncoded: false))) ?? []).sorted() {
                let fileURL = shardURL.appending(path: name, directoryHint: .notDirectory)
                guard name.hasPrefix(shard), let hash = try? SHA256Digest(hex: name), hash.hex == name,
                      let fileInfo = try lstatIfPresent(fileURL, operation: "inspect artifact"), fileInfo.isRegularFile
                else {
                    unexpected += 1
                    continue
                }
                promoted.append(ArtifactInventory.Entry(hash: hash, byteLength: Int64(fileInfo.st_size)))
            }
        }
        let staging = ((try? manager.contentsOfDirectory(atPath: paths.stagingURL.path(percentEncoded: false))) ?? [])
            .filter(Self.isCommandFolderName).count
        return ArtifactInventory(promoted: promoted, unexpectedEntries: unexpected, stagingFolders: staging)
    }

    // MARK: Helpers

    static func isCommandFolderName(_ name: String) -> Bool {
        guard name.utf8.count == 36, name == name.lowercased() else { return false }
        return UUID(uuidString: name) != nil
    }

    /// Removes a staging folder that holds only regular files (never recurses further).
    static func removeStagingFolder(_ folder: URL) throws {
        guard let info = try lstatIfPresent(folder, operation: "inspect staging folder") else { return }
        guard info.isDirectory else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "a staging entry is not a folder")
        }
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
        } catch {
            throw POSIXErrorMapping.error(from: error, operation: "list staging folder")
        }
        for name in names {
            let file = folder.appending(path: name, directoryHint: .notDirectory)
            guard let entry = try lstatIfPresent(file, operation: "inspect staged file"), entry.isRegularFile else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "a staging folder holds something other than files")
            }
            let removed = try pathSyscall(file) { path in unlink(path) }
            guard removed.succeeded || removed.errorNumber == ENOENT else {
                throw POSIXErrorMapping.error(errno: removed.errorNumber, operation: "remove staged file")
            }
        }
        let gone = try pathSyscall(folder) { path in rmdir(path) }
        guard gone.succeeded || gone.errorNumber == ENOENT else {
            throw POSIXErrorMapping.error(errno: gone.errorNumber, operation: "remove staging folder")
        }
    }

    /// Reads a regular file without following symlinks, refusing more than `limit` bytes.
    static func readWhole(_ url: URL, operation: String, limit: Int64 = 1 << 30) throws -> Data {
        let opened = try pathSyscall(url) { path in open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard opened.succeeded else { throw POSIXErrorMapping.error(errno: opened.errorNumber, operation: operation) }
        let fd = opened.value
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw POSIXErrorMapping.error(errno: errno, operation: "\(operation) stat") }
        guard info.isRegularFile else { throw PhotoError(.integrityFailure, safeDiagnostic: "\(operation): not a regular file") }
        guard info.st_size <= limit else { throw PhotoError(.integrityFailure, safeDiagnostic: "\(operation): larger than expected") }
        guard info.st_size > 0 else { return Data() }
        var data = Data(count: Int(info.st_size))
        var offset = 0
        while offset < data.count {
            let count = data.withUnsafeMutableBytes { buffer in
                Darwin.read(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw POSIXErrorMapping.error(errno: errno, operation: operation)
            }
            if count == 0 { break }
            offset += count
        }
        guard offset == data.count else { throw PhotoError(.ioFailure, safeDiagnostic: "\(operation): short read") }
        return data
    }

    static func integrity(_ error: any Error, commandID: CommandID?, _ diagnostic: String) -> PhotoError {
        if let typed = error as? PhotoError, typed.code == .integrityFailure { return typed }
        return PhotoError(.integrityFailure, commandID: commandID, safeDiagnostic: diagnostic)
    }
}
