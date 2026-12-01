import CryptoKit
import Darwin
import Foundation
import PhotoContracts
import PhotoDomain

/// Source checks and staging for the Lightroom catalog import (S23a; S23 brief section 2;
/// document 05: "Refuse if a `.lock` file exists next to the catalog. Always read a copy").
///
/// The Lightroom catalog and its siblings are only ever opened `O_RDONLY | O_NOFOLLOW`; SQLite
/// never opens them. This type creates and removes only its own files:
///
///     <staging root>/<uuid>/lr/catalog.lrcat        the private copy
///     <staging root>/<uuid>/lr/catalog.lrcat-wal    its write-ahead log, when the source had a non-empty one
///     <staging root>/<uuid>/lr/catalog.lrcat-shm    created by SQLite next to the copy in that case
///
/// Order of ``stage(catalog:stagingRoot:isCancelled:)``:
/// 1. the catalog's folder must be readable (the user's folder grant); otherwise
///    `folderAccessRequired`, because the lock check cannot run without it;
/// 2. a `<name>.lrcat.lock` sibling refuses (`lockPresent`); a non-empty `<name>.lrcat-journal`
///    refuses (`rollbackJournalPresent`);
/// 3. the file must be a regular file starting with the SQLite header (`notADatabase`);
/// 4. free space: staged size + 2 × write-ahead log + 1 GiB, else `diskFull`;
/// 5. each source file is hashed, copied while hashed, and hashed again; all three must agree,
///    and the written copy is re-read and must agree too. A difference is retried once, then
///    refused (`changedWhileCopying`). The lock is checked again after the copy.
public struct LightroomStaging: LightroomSourceStaging {
    public static let stagedCatalogName = "catalog.lrcat"
    /// The only file names this type ever removes (inside a staging folder).
    /// S23c: the staged `previews.db` (and the siblings SQLite may make next to it) lives in the same
    /// folder for the import's job, so the folder's removal removes it too.
    static let ownFileNames = [stagedCatalogName, stagedCatalogName + "-wal", stagedCatalogName + "-shm", stagedCatalogName + "-journal",
                               "previews.db", "previews.db-wal", "previews.db-shm"]
    static let stagedFolderName = "lr"
    /// 1 GiB kept free beyond the copy (S23 brief section 2.5).
    public static let freeSpaceMargin: Int64 = 1 << 30
    static let sqliteHeader = Array("SQLite format 3".utf8) + [0]
    static let chunkSize = 1 << 20

    /// Test seam: runs after the copy and before the source is hashed again (to change a
    /// source copy mid-staging). Only settable through the internal initializer.
    let afterCopy: (@Sendable (_ attempt: Int) -> Void)?
    /// Test seam: the bytes reported free on the staging volume.
    let freeBytes: (@Sendable (URL) throws -> Int64)?

    /// ADR-129 item 6(g): which recorded paths may be looked at without a consent prompt.
    let access: RecordedPathAccess

    /// `entitledFolders`: folders the app's entitlements cover without a prompt (the app reads its entitlements; the
    /// default is none). The account's home and the app's own container (when sandboxed) are filled in here.
    public init(entitledFolders: [String] = []) {
        afterCopy = nil
        freeBytes = nil
        access = Self.currentAccess(entitledFolders: entitledFolders)
    }

    init(afterCopy: (@Sendable (Int) -> Void)?, freeBytes: (@Sendable (URL) throws -> Int64)? = nil) {
        self.afterCopy = afterCopy
        self.access = Self.currentAccess(entitledFolders: [])
        self.freeBytes = freeBytes
    }

    static func refusal(_ code: PhotoErrorCode, _ refusal: LightroomSourceRefusal, _ diagnostic: String) -> PhotoError {
        PhotoError(code, detail: .lightroomSource(refusal), safeDiagnostic: diagnostic)
    }

    static func sibling(_ catalog: URL, suffix: String) -> URL {
        catalog.deletingLastPathComponent().appending(path: catalog.lastPathComponent + suffix, directoryHint: .notDirectory)
    }

    // MARK: Staging

    public func stage(catalog: URL, stagingRoot: URL, isCancelled: @escaping @Sendable () -> Bool) throws -> LightroomStagedCatalog {
        try Self.requireFolderAccess(catalog.deletingLastPathComponent())
        try Self.requireNotBusy(catalog)
        let catalogSize = try Self.requireDatabaseHeader(catalog)
        let walURL = Self.sibling(catalog, suffix: "-wal")
        let walSize = try Self.nonEmptyRegularFileSize(walURL, operation: "stat Lightroom write-ahead log")

        try Self.createFolder(stagingRoot, intermediate: true)
        let free = try freeBytes?(stagingRoot) ?? Self.availableBytes(at: stagingRoot)
        let needed = catalogSize + 2 * (walSize ?? 0) + Self.freeSpaceMargin
        guard free >= needed else {
            throw PhotoError(.diskFull, safeDiagnostic: "staging a Lightroom catalog needs \(needed) bytes free; \(free) available")
        }

        let run = stagingRoot.appending(path: UUID().uuidString.lowercased(), directoryHint: .isDirectory)
        let folder = run.appending(path: Self.stagedFolderName, directoryHint: .isDirectory)
        try Self.createFolder(run, intermediate: false)
        try Self.createFolder(folder, intermediate: false)
        let stagedCatalog = folder.appending(path: Self.stagedCatalogName, directoryHint: .notDirectory)
        let stagedWAL = folder.appending(path: Self.stagedCatalogName + "-wal", directoryHint: .notDirectory)
        var finished = false
        defer {
            if !finished { Self.removeOwnFiles(in: folder, run: run) }
        }

        for attempt in 1...2 {
            var files: [LightroomSourceFile] = []
            var consistent = try copyVerified(catalog, to: stagedCatalog, role: .catalog, attempt: attempt, isCancelled: isCancelled, into: &files)
            if consistent, walSize != nil {
                consistent = try copyVerified(walURL, to: stagedWAL, role: .writeAheadLog, attempt: attempt, isCancelled: isCancelled, into: &files)
            }
            // The pair must still be the pair that was copied: Lightroom did not open the
            // catalog meanwhile, and no write-ahead log appeared or went away.
            try Self.requireNotBusy(catalog)
            let walNow = try Self.nonEmptyRegularFileSize(walURL, operation: "stat Lightroom write-ahead log")
            guard (walNow != nil) == (walSize != nil) else { break }
            if consistent {
                finished = true
                return LightroomStagedCatalog(
                    folder: folder, catalogURL: stagedCatalog, openMode: walSize == nil ? .immutable : .withWriteAheadLog,
                    catalogFileName: catalog.lastPathComponent, sourceFiles: files
                )
            }
            Self.removeOwnFiles(in: folder, run: nil)
        }
        throw Self.refusal(.resourceUnavailable, .changedWhileCopying, "the Lightroom catalog changed while it was copied")
    }

    /// Hash, copy while hashing, hash again, then re-read the copy. Returns false when the
    /// source did not hash the same three times (the caller retries); throws on I/O failures.
    private func copyVerified(
        _ source: URL, to destination: URL, role: LightroomSourceFile.Role, attempt: Int, isCancelled: @escaping @Sendable () -> Bool,
        into files: inout [LightroomSourceFile]
    ) throws -> Bool {
        let before = try Self.hash(source, operation: "hash Lightroom source", isCancelled: isCancelled)
        let copied = try Self.copyHashing(from: source, to: destination, isCancelled: isCancelled)
        afterCopy?(attempt)
        let after = try Self.hash(source, operation: "hash Lightroom source again", isCancelled: isCancelled)
        let written = try Self.hash(destination, operation: "hash staged copy", isCancelled: isCancelled)
        guard written == copied else {
            throw PhotoError(.integrityFailure, detail: .transferVerificationFailed, safeDiagnostic: "the staged copy does not re-read as it was written")
        }
        guard before == copied, copied == after else { return false }
        files.append(LightroomSourceFile(role: role, byteLength: copied.byteLength, sha256: copied.sha256))
        return true
    }

    public func currentSourceFiles(
        catalog: URL, like staged: LightroomStagedCatalog, isCancelled: @escaping @Sendable () -> Bool
    ) throws -> [LightroomSourceFile] {
        var files: [LightroomSourceFile] = []
        let main = try Self.hash(catalog, operation: "hash Lightroom source after reading", isCancelled: isCancelled)
        files.append(LightroomSourceFile(role: .catalog, byteLength: main.byteLength, sha256: main.sha256))
        let walURL = Self.sibling(catalog, suffix: "-wal")
        if try Self.nonEmptyRegularFileSize(walURL, operation: "stat Lightroom write-ahead log") != nil {
            let wal = try Self.hash(walURL, operation: "hash Lightroom write-ahead log after reading", isCancelled: isCancelled)
            files.append(LightroomSourceFile(role: .writeAheadLog, byteLength: wal.byteLength, sha256: wal.sha256))
        }
        return files
    }

    // MARK: Checks

    /// The catalog's folder must be openable for reading: without it the sibling checks would
    /// silently see nothing in the sandbox.
    static func requireFolderAccess(_ folder: URL) throws {
        let opened = try pathSyscall(folder) { path in open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        if opened.succeeded {
            close(opened.value)
            return
        }
        if opened.errorNumber == EPERM || opened.errorNumber == EACCES {
            throw refusal(.permissionDenied, .folderAccessRequired, "the Lightroom catalog's folder is not readable (EPERM/EACCES)")
        }
        throw POSIXErrorMapping.error(errno: opened.errorNumber, operation: "open the Lightroom catalog's folder")
    }

    /// Refuses on a `.lock` sibling (of any kind) and on a non-empty rollback journal.
    static func requireNotBusy(_ catalog: URL) throws {
        if try siblingInfo(sibling(catalog, suffix: ".lock"), operation: "stat Lightroom lock file") != nil {
            throw refusal(.resourceUnavailable, .lockPresent, "a Lightroom lock file is next to the catalog")
        }
        if let journal = try siblingInfo(sibling(catalog, suffix: "-journal"), operation: "stat Lightroom rollback journal"), journal.st_size > 0 {
            throw refusal(.resourceUnavailable, .rollbackJournalPresent, "a non-empty rollback journal is next to the catalog")
        }
    }

    /// `lstat` of a sibling; a permission failure means the folder grant is missing.
    static func siblingInfo(_ url: URL, operation: String) throws -> stat? {
        do {
            return try lstatIfPresent(url, operation: operation)
        } catch let error as PhotoError where error.code == .permissionDenied {
            throw refusal(.permissionDenied, .folderAccessRequired, "a file next to the Lightroom catalog cannot be checked (permission)")
        }
    }

    /// The size of a sibling that is a non-empty regular file, nil when it is absent or empty.
    /// A sibling of another kind (a symlink, a folder) is refused: it is never followed.
    static func nonEmptyRegularFileSize(_ url: URL, operation: String) throws -> Int64? {
        guard let info = try siblingInfo(url, operation: operation) else { return nil }
        guard info.isRegularFile else {
            throw refusal(.unsupportedFormat, .notADatabase, "a write-ahead log sibling is not a regular file")
        }
        return info.st_size > 0 ? Int64(info.st_size) : nil
    }

    /// The catalog must be a regular file of at least one SQLite page that starts with the
    /// SQLite header string. Returns its size.
    static func requireDatabaseHeader(_ catalog: URL) throws -> Int64 {
        let fd = try openReadOnly(catalog, operation: "open Lightroom catalog read-only")
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw POSIXErrorMapping.error(errno: errno, operation: "stat Lightroom catalog") }
        guard info.isRegularFile, info.st_size >= 512 else {
            throw refusal(.unsupportedFormat, .notADatabase, "not a regular file of at least one database page")
        }
        var header = [UInt8](repeating: 0, count: sqliteHeader.count)
        let count = header.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, 0) }
        guard count == sqliteHeader.count, header == sqliteHeader else {
            throw refusal(.unsupportedFormat, .notADatabase, "the file does not start with the SQLite header")
        }
        return Int64(info.st_size)
    }

    /// `O_RDONLY | O_NOFOLLOW`: a symbolic link is refused, never followed.
    static func openReadOnly(_ url: URL, operation: String) throws -> Int32 {
        let opened = try pathSyscall(url) { path in open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW) }
        guard opened.succeeded else {
            if opened.errorNumber == ELOOP {
                throw refusal(.unsupportedFormat, .notADatabase, "the chosen item is a symbolic link")
            }
            throw POSIXErrorMapping.error(errno: opened.errorNumber, operation: operation)
        }
        return opened.value
    }

    static func availableBytes(at folder: URL) throws -> Int64 {
        var info = statfs()
        let status = try pathSyscall(folder) { path in statfs(path, &info) }
        guard status.succeeded else { throw POSIXErrorMapping.error(errno: status.errorNumber, operation: "statfs staging volume") }
        return Int64(info.f_bavail) * Int64(info.f_bsize)
    }

    // MARK: Bytes

    struct Hashed: Equatable {
        let byteLength: Int64
        let sha256: PhotoDomain.SHA256Digest
    }

    static func hash(_ url: URL, operation: String, isCancelled: @escaping @Sendable () -> Bool) throws -> Hashed {
        let fd = try openReadOnly(url, operation: operation)
        defer { close(fd) }
        let hashed = try StreamingSHA256.digest(readingFrom: fd, operation: operation, isCancelled: isCancelled)
        return Hashed(byteLength: hashed.byteCount, sha256: hashed.digest)
    }

    /// Copies `source` into a new file (`O_CREAT | O_EXCL`, mode 0600) and returns the size and
    /// SHA-256 of the bytes that were read.
    static func copyHashing(from source: URL, to destination: URL, isCancelled: @escaping @Sendable () -> Bool) throws -> Hashed {
        let sourceFD = try openReadOnly(source, operation: "open Lightroom source read-only")
        defer { close(sourceFD) }
        let opened = try pathSyscall(destination) { path in open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600) }
        guard opened.succeeded else { throw POSIXErrorMapping.error(errno: opened.errorNumber, operation: "create staged copy") }
        let destinationFD = opened.value
        var closed = false
        defer {
            if !closed { close(destinationFD) }
        }
        var hasher = SHA256()
        var total: Int64 = 0
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: chunkSize, alignment: 16)
        defer { buffer.deallocate() }
        while true {
            if isCancelled() { throw PhotoError(.cancelled, safeDiagnostic: "staging a Lightroom catalog cancelled") }
            let count = read(sourceFD, buffer.baseAddress, chunkSize)
            if count < 0 {
                if errno == EINTR { continue }
                throw POSIXErrorMapping.error(errno: errno, operation: "read Lightroom source")
            }
            if count == 0 { break }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buffer[0..<count]))
            var written = 0
            while written < count {
                let result = write(destinationFD, buffer.baseAddress! + written, count - written)
                if result < 0 {
                    if errno == EINTR { continue }
                    throw POSIXErrorMapping.error(errno: errno, operation: "write staged copy")
                }
                written += result
            }
            total += Int64(count)
        }
        closed = true
        guard close(destinationFD) == 0 else { throw POSIXErrorMapping.error(errno: errno, operation: "close staged copy") }
        return Hashed(byteLength: total, sha256: StreamingSHA256.makeDigest(hasher.finalize()))
    }

    // MARK: Staging folders

    static func createFolder(_ url: URL, intermediate: Bool) throws {
        if intermediate {
            do {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) // lightroom-staging-create-allowlist
            } catch {
                throw POSIXErrorMapping.error(from: error, operation: "create Lightroom staging root")
            }
            return
        }
        let made = try pathSyscall(url) { path in mkdir(path, 0o700) } // lightroom-staging-create-allowlist
        guard made.succeeded else { throw POSIXErrorMapping.error(errno: made.errorNumber, operation: "create Lightroom staging folder") }
    }

    /// Unlinks this type's own file names in `folder`, then removes `folder` and `run` if they
    /// are empty. Nothing else is ever removed; errors are ignored (a later sweep retries).
    ///
    /// Never through a symbolic link (pre-build review, batch B1-I): `unlink` and `rmdir` do not
    /// follow a link in the last component, but they follow one in the middle of a path. A run
    /// folder or an `lr` entry that is a link (or anything but a real folder) is therefore left
    /// exactly as it is, so these fixed names can never be removed in a folder the link points at.
    static func removeOwnFiles(in folder: URL, run: URL?) {
        if let run, (try? lstatIfPresent(run, operation: "stat staging run folder"))?.isDirectory != true { return }
        guard let entry = try? lstatIfPresent(folder, operation: "stat staging folder") else {
            // No `lr` entry (a kill between the two folder creations): only the empty run folder goes.
            if let run { _ = try? pathSyscall(run) { path in rmdir(path) } } // lightroom-staging-removal-allowlist
            return
        }
        guard entry.isDirectory else { return }
        for name in ownFileNames {
            _ = try? pathSyscall(folder.appending(path: name, directoryHint: .notDirectory)) { path in unlink(path) } // lightroom-staging-removal-allowlist
        }
        guard let run else { return }
        _ = try? pathSyscall(folder) { path in rmdir(path) } // lightroom-staging-removal-allowlist
        _ = try? pathSyscall(run) { path in rmdir(path) } // lightroom-staging-removal-allowlist
    }

    public func removeStaging(_ staged: LightroomStagedCatalog) {
        guard staged.folder.lastPathComponent == Self.stagedFolderName else { return }
        Self.removeOwnFiles(in: staged.folder, run: staged.folder.deletingLastPathComponent())
    }

    public func removeAbandonedStaging(in stagingRoot: URL) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: stagingRoot.path(percentEncoded: false))) ?? []
        for name in names where UUID(uuidString: name) != nil {
            let run = stagingRoot.appending(path: name, directoryHint: .isDirectory)
            guard (try? lstatIfPresent(run, operation: "stat staging folder"))?.isDirectory == true else { continue }
            Self.removeOwnFiles(in: run.appending(path: Self.stagedFolderName, directoryHint: .isDirectory), run: run)
        }
    }

    public func removeAbandonedStaging(in stagingRoot: URL, keeping runFolderNames: Set<String>, olderThan grace: TimeInterval) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: stagingRoot.path(percentEncoded: false))) ?? []
        let now = Date().timeIntervalSince1970
        for name in names where UUID(uuidString: name) != nil && !runFolderNames.contains(name) {
            let run = stagingRoot.appending(path: name, directoryHint: .isDirectory)
            let folder = run.appending(path: Self.stagedFolderName, directoryHint: .isDirectory)
            // Only a run folder that holds this type's `lr` folder: another command's staging folder
            // (S05 artifacts; plain files in `<uuid>/`) is never touched, empty or not.
            guard let info = try? lstatIfPresent(folder, operation: "stat staging folder"), info.isDirectory else { continue }
            let modified = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
            guard now - modified > grace else { continue }
            Self.removeOwnFiles(in: folder, run: run)
        }
    }

    /// Batch B1-I (Discard): the staged copy of one discarded import, at once (no grace: the import
    /// that staged it has ended). The same limits as the sweep: a UUID-named run folder that holds
    /// this type's `lr` folder, and only this app's own file names inside it.
    public func removeDiscardedStaging(in stagingRoot: URL, runFolderName: String) {
        guard UUID(uuidString: runFolderName) != nil else { return }
        let run = stagingRoot.appending(path: runFolderName, directoryHint: .isDirectory)
        let folder = run.appending(path: Self.stagedFolderName, directoryHint: .isDirectory)
        guard let info = try? lstatIfPresent(folder, operation: "stat staging folder"), info.isDirectory else { return }
        Self.removeOwnFiles(in: folder, run: run)
    }

    // MARK: Originals (stat only)

    /// ADR-129 item 6(g): the account's real home (`getpwuid`, not the sandbox container's `NSHomeDirectory()`), the
    /// app's own container granted when it differs (a sandboxed app owns it), plus the entitled folders.
    static func currentAccess(entitledFolders: [String]) -> RecordedPathAccess {
        var home: String?
        if let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir { home = String(cString: directory) }
        let container = NSHomeDirectory()
        let granted = home.map { $0 == container ? [] : [container] } ?? [container]
        return RecordedPathAccess(homeDirectory: home, entitledFolders: entitledFolders, grantedFolders: granted)
    }

    public func recordedPathAccess() -> RecordedPathAccess { access }

    /// ADR-129 item 6(e): the mounted-volume list (`getfsstat`, `MNT_NOWAIT`: the kernel's cached list, which never
    /// waits for or triggers a mount). An empty snapshot when the list cannot be read.
    public func mountedVolumes() -> MountedVolumeSnapshot {
        let capacity = Int(getfsstat(nil, 0, MNT_NOWAIT))
        guard capacity > 0 else { return MountedVolumeSnapshot(volumes: []) }
        let slots = capacity + 8
        let stride = MemoryLayout<statfs>.stride
        let buffer = UnsafeMutablePointer<statfs>.allocate(capacity: slots)
        UnsafeMutableRawPointer(buffer).initializeMemory(as: UInt8.self, repeating: 0, count: slots * stride)
        defer { buffer.deallocate() }
        let count = Int(getfsstat(buffer, Int32(slots * stride), MNT_NOWAIT))
        guard count > 0 else { return MountedVolumeSnapshot(volumes: []) }
        var volumes: [MountedVolume] = []
        for index in 0..<min(count, slots) {
            var entry = buffer[index]
            let mountPoint = withUnsafeBytes(of: &entry.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            let type = withUnsafeBytes(of: &entry.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            volumes.append(MountedVolume(mountPoint: mountPoint, fileSystemType: type, isLocal: entry.f_flags & UInt32(MNT_LOCAL) != 0))
        }
        return MountedVolumeSnapshot(volumes: volumes)
    }

    public func folderExists(at url: URL) -> Bool {
        guard let opened = try? pathSyscall(url, { path in open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }), opened.succeeded else {
            return false
        }
        close(opened.value)
        return true
    }

    public func existingFileCount(in folder: URL, relativePaths: [String]) -> Int {
        var found = 0
        for relativePath in relativePaths where ImportPaths.isSafeRelativePath(relativePath) {
            let url = folder.appending(path: relativePath, directoryHint: .notDirectory)
            if (try? lstatIfPresent(url, operation: "stat original"))?.isRegularFile == true { found += 1 }
        }
        return found
    }
}
