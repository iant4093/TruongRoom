import Darwin
import Foundation
import PhotoContracts
import PhotoDomain

/// The file side of restoring a set to a **new** package (S05b brief section 3; ADR-043 item 5).
/// The package folder, its writer lock and layout come from ``CatalogPackageFileAccess`` (the S02
/// creation order); artifacts go through the production ``PackageArtifactStore`` (stage with
/// staging ID = the restore ID, codec-validate, promote); the database is copied to
/// `staging/<restore-id>/catalog.sqlite.partial`, re-hashed, finalized by PhotoCatalog and
/// renamed exclusively to `catalog.sqlite`. Until that rename the package has no database: it
/// is "incomplete", and its `staging/<restore-id>/RESTORE-IN-PROGRESS` marker lets the app offer
/// to remove that package only.
public struct PackageRestoreFiles: RestoreFileAccess {
    public static let markerName = "RESTORE-IN-PROGRESS"
    public static let partialDatabaseName = "catalog.sqlite.partial"

    public init() {}

    static func stagingFolder(_ paths: CatalogPackagePaths, _ restoreID: RestoreID) -> URL {
        PackageArtifactStore.stagingFolder(paths, commandID: CommandID(uuid: restoreID.uuid))
    }

    public func markRestoreInProgress(_ paths: CatalogPackagePaths, restoreID: RestoreID) throws {
        let folder = Self.stagingFolder(paths, restoreID)
        let made = try pathSyscall(folder) { path in mkdir(path, 0o755) }
        guard made.succeeded else { throw POSIXErrorMapping.error(errno: made.errorNumber, operation: "create restore staging folder") }
        try FileDurability.syncDirectory(paths.stagingURL, operation: "flush staging folder")
        let marker = folder.appending(path: Self.markerName, directoryHint: .notDirectory)
        let opened = try pathSyscall(marker) { path in open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644) }
        guard opened.succeeded else { throw POSIXErrorMapping.error(errno: opened.errorNumber, operation: "create restore marker") }
        defer { close(opened.value) }
        try FileDurability.writeAll(Data(restoreID.description.utf8), to: opened.value, operation: "write restore marker")
        try FileDurability.fullSync(fileDescriptor: opened.value, operation: "flush restore marker")
        try FileDurability.syncDirectory(folder, operation: "flush restore staging folder")
    }

    public func incompleteRestore(at packageURL: URL) throws -> RestoreID? {
        let paths = try CatalogPackagePaths(packageURL: packageURL)
        guard try lstatIfPresent(paths.databaseURL, operation: "inspect catalog database") == nil else { return nil }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: paths.stagingURL.path(percentEncoded: false))) ?? []
        for name in names.sorted() {
            guard let id = try? RestoreID(string: name), id.description == name else { continue }
            let marker = paths.stagingURL.appending(path: name, directoryHint: .isDirectory)
                .appending(path: Self.markerName, directoryHint: .notDirectory)
            guard let info = try lstatIfPresent(marker, operation: "inspect restore marker"), info.isRegularFile else { continue }
            let text = try PackageArtifactStore.readWhole(marker, operation: "read restore marker", limit: 64)
            if String(decoding: text, as: UTF8.self) == name { return id }
        }
        return nil
    }

    public func restoreArtifacts(
        _ rows: [BackupArtifactRow], from setFolder: URL, into paths: CatalogPackagePaths, restoreID: RestoreID,
        codecs: [String: any ArtifactFormatCodec], isCancelled: @escaping @Sendable () -> Bool,
        progress: @escaping @Sendable (Int, Int) -> Void
    ) throws -> (count: Int, bytes: Int64) {
        let store = PackageArtifactStore(paths: paths)
        let commandID = CommandID(uuid: restoreID.uuid)
        var bytes: Int64 = 0
        for (index, row) in rows.sorted().enumerated() {
            if isCancelled() { throw PhotoError(.cancelled, safeDiagnostic: "restore cancelled") }
            guard let codec = codecs[row.formatID], codec.formatVersion == row.formatVersion else {
                throw PhotoError(.unsupportedFormat, safeDiagnostic: "the backup holds an artifact format this build cannot read")
            }
            let source = BackupSetFiles.artifactURL(in: setFolder, hash: row.hash)
            let data: Data
            do {
                data = try PackageArtifactStore.readWhole(source, operation: "read backup artifact", limit: row.byteLength)
            } catch let error as PhotoError where error.code == .sourceUnavailable {
                throw PhotoError(.integrityFailure, safeDiagnostic: "a backup artifact is missing")
            }
            guard Int64(data.count) == row.byteLength else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "a backup artifact has the wrong length")
            }
            let staged = try store.stage(data, commandID: commandID, ordinal: index, codec: codec)
            guard staged.hash == row.hash else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "a backup artifact's bytes differ from its content address")
            }
            _ = try store.promote(staged)
            bytes += row.byteLength
            progress(index + 1, rows.count)
        }
        return (rows.count, bytes)
    }

    public func copyDatabase(from setFolder: URL, into paths: CatalogPackagePaths, restoreID: RestoreID, expected: SHA256Digest) throws -> URL {
        let source = setFolder.appending(path: BackupSetFiles.databaseName, directoryHint: .notDirectory)
        let partial = Self.stagingFolder(paths, restoreID).appending(path: Self.partialDatabaseName, directoryHint: .notDirectory)
        let input = try pathSyscall(source) { path in open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard input.succeeded else { throw POSIXErrorMapping.error(errno: input.errorNumber, operation: "open backup database") }
        defer { close(input.value) }
        let output = try pathSyscall(partial) { path in open(path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644) }
        guard output.succeeded else { throw POSIXErrorMapping.error(errno: output.errorNumber, operation: "create restored database") }
        var ok = false
        defer {
            close(output.value)
            if !ok { _ = try? pathSyscall(partial) { path in unlink(path) } }
        }
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: BackupSetFiles.chunkSize, alignment: 16)
        defer { buffer.deallocate() }
        while true {
            let count = read(input.value, buffer.baseAddress, BackupSetFiles.chunkSize)
            if count < 0 {
                if errno == EINTR { continue }
                throw POSIXErrorMapping.error(errno: errno, operation: "read backup database")
            }
            if count == 0 { break }
            var offset = 0
            while offset < count {
                let written = write(output.value, buffer.baseAddress!.advanced(by: offset), count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw POSIXErrorMapping.error(errno: errno, operation: "write restored database")
                }
                offset += written
            }
        }
        try FileDurability.fullSync(fileDescriptor: output.value, operation: "flush restored database")
        // Re-hash what is on disk (a fresh read from the start), never the bytes written.
        guard lseek(output.value, 0, SEEK_SET) == 0 else { throw POSIXErrorMapping.error(errno: errno, operation: "rewind restored database") }
        let hashed = try StreamingSHA256.digest(readingFrom: output.value, operation: "re-hash restored database")
        guard hashed.digest == expected else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "the restored database copy does not match the backup's hash")
        }
        try FileDurability.syncDirectory(partial.deletingLastPathComponent(), operation: "flush restore staging folder")
        ok = true
        return partial
    }

    public func installDatabase(_ partial: URL, into paths: CatalogPackagePaths) throws {
        let renamed = try pathSyscall(partial, paths.databaseURL) { from, to in renamex_np(from, to, UInt32(RENAME_EXCL)) }
        guard renamed.succeeded else { throw POSIXErrorMapping.error(errno: renamed.errorNumber, operation: "install restored database") }
        try FileDurability.syncDirectory(paths.packageURL, operation: "flush restored catalog")
        try FileDurability.syncDirectory(partial.deletingLastPathComponent(), operation: "flush restore staging folder")
    }

    public func finishRestore(_ paths: CatalogPackagePaths, restoreID: RestoreID) throws {
        try PackageArtifactStore.removeStagingFolder(Self.stagingFolder(paths, restoreID))
        try FileDurability.syncDirectory(paths.stagingURL, operation: "flush staging folder")
    }

    public func discardIncompleteRestore(_ paths: CatalogPackagePaths, restoreID: RestoreID) throws -> BackupCleanupReport {
        var report = BackupCleanupReport()
        let manager = FileManager.default
        // The restore's own staging folder: its marker, staged artifacts and partial database.
        let staging = Self.stagingFolder(paths, restoreID)
        if try lstatIfPresent(paths.stagingURL, operation: "inspect restore staging") != nil,
           try !BackupSetFiles.isRealFolder(paths.stagingURL) || lstatIfPresent(staging, operation: "inspect restore staging") != nil
           && !(BackupSetFiles.isRealFolder(paths.stagingURL) && BackupSetFiles.isRealFolder(staging)) {
            report.leftInPlace.append("staging/" + restoreID.description)  // a link: nothing behind it is ours
        }
        for name in (report.leftInPlace.isEmpty ? (try? manager.contentsOfDirectory(atPath: staging.path(percentEncoded: false))) ?? [] : []).sorted() {
            let url = staging.appending(path: name, directoryHint: .notDirectory)
            let known = name == Self.markerName || name == Self.partialDatabaseName || name.hasPrefix(Self.partialDatabaseName + "-")
                || (name.hasSuffix(".partial") && Int(name.dropLast(".partial".count)) != nil)
            guard known, let info = try lstatIfPresent(url, operation: "inspect restore entry"), info.isRegularFile else {
                report.leftInPlace.append("staging/" + restoreID.description + "/" + name)
                continue
            }
            try BackupSetFiles.unlinkOwned(url)
            report.removedFiles += 1
        }
        if report.leftInPlace.isEmpty, try BackupSetFiles.removeEmptyFolder(staging) { report.removedFolders += 1 }
        // Promoted artifacts (content-addressed files only) and their empty shards.
        let linked = try lstatIfPresent(paths.artifactsURL, operation: "inspect artifacts") != nil && !BackupSetFiles.isRealFolder(paths.artifactsURL)
        if linked { report.leftInPlace.append("artifacts") }
        for shard in (linked ? [] : (try? manager.contentsOfDirectory(atPath: paths.artifactsURL.path(percentEncoded: false))) ?? []).sorted() {
            let shardURL = paths.artifactsURL.appending(path: shard, directoryHint: .isDirectory)
            guard BackupSetFiles.isShardName(shard), let info = try lstatIfPresent(shardURL, operation: "inspect shard"), info.isDirectory else {
                report.leftInPlace.append("artifacts/" + shard)
                continue
            }
            var clean = true
            for name in ((try? manager.contentsOfDirectory(atPath: shardURL.path(percentEncoded: false))) ?? []).sorted() {
                let url = shardURL.appending(path: name, directoryHint: .notDirectory)
                guard BackupSetFiles.isHex64(name), name.hasPrefix(shard),
                      let fileInfo = try lstatIfPresent(url, operation: "inspect artifact"), fileInfo.isRegularFile
                else {
                    report.leftInPlace.append("artifacts/" + shard + "/" + name)
                    clean = false
                    continue
                }
                try BackupSetFiles.unlinkOwned(url)
                report.removedFiles += 1
            }
            if clean, try BackupSetFiles.removeEmptyFolder(shardURL) { report.removedFolders += 1 }
        }
        if try BackupSetFiles.isRealFolder(paths.artifactsURL) {
            try FileDurability.syncDirectory(paths.artifactsURL, operation: "flush artifacts folder")
        }
        try FileDurability.syncDirectory(paths.stagingURL, operation: "flush staging folder")
        return report
    }
}
