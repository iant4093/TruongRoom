import Darwin
import Foundation
import os
import PhotoContracts
import PhotoDomain

/// File-system implementation of ``CatalogPackageAccess``.
///
/// Creation order (brief section 5, accepted): assess → target must not exist → `mkdir`
/// → writer lock → subdirectories → directory flushes. The database and manifest are
/// written by later steps (PhotoCatalog, then ``writeManifest(_:to:lease:)`` last).
///
/// **Declared durability limitation (S02, sandbox).** The new package's own entry lives in
/// its parent folder, and flushing it needs `open()` of that parent. In the App Sandbox the
/// save panel grants only the package path: opening the parent is not permitted, and for a
/// parent under ~/Desktop or ~/Documents macOS blocks the call on a privacy prompt (observed
/// in S02 real use). Sandboxed processes therefore skip only that one parent-folder flush and
/// log a `durability` event; the package folder, database, WAL and manifest are still flushed
/// with `fsync` + `F_FULLFSYNC`. Unsandboxed processes flush the parent and propagate every error.
public struct CatalogPackageFileAccess: CatalogPackageAccess {
    private let policy: CatalogLocationPolicy
    private let flushesParentFolder: Bool
    private static let log = Logger(subsystem: "app.truongroom.TruongRoom", category: "durability")

    /// True inside the App Sandbox (the container ID is set for every sandboxed process).
    public static var runsInAppSandbox: Bool {
        ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
    }

    public init(policy: CatalogLocationPolicy = CatalogLocationPolicy()) {
        self.policy = policy
        self.flushesParentFolder = !Self.runsInAppSandbox
    }

    private func flushParentFolder(of paths: CatalogPackagePaths) throws {
        guard flushesParentFolder else {
            Self.log.notice("parent folder flush skipped in the App Sandbox (declared limitation; package contents are flushed)")
            return
        }
        try FileDurability.syncDirectory(paths.packageURL.deletingLastPathComponent(), operation: "flush catalog parent folder")
    }

    public func assessLocation(of packageURL: URL, intent: CatalogLocationIntent) throws -> LocationAssessment {
        try policy.assess(packageURL, intent: intent)
    }

    public func createPackage(at packageURL: URL) throws -> CreatedCatalogPackage {
        let paths = try CatalogPackagePaths(packageURL: packageURL)
        // The parent folder is not inspected: in the sandbox only the save panel's target
        // path is granted. mkdir reports a missing parent (ENOENT → sourceUnavailable).
        // mkdir is the exclusive "target must not exist" check: anything already at the
        // path (file, folder, package or symlink) fails with EEXIST and is left untouched.
        let made = try pathSyscall(paths.packageURL) { path in mkdir(path, 0o755) }
        guard made.succeeded else {
            if made.errorNumber == EEXIST {
                throw PhotoError(
                    .invalidInput, detail: .targetExists,
                    safeDiagnostic: "something already exists at the new catalog location; it was not replaced"
                )
            }
            throw POSIXErrorMapping.error(errno: made.errorNumber, operation: "create catalog folder")
        }
        let lease: FlockWriterLease
        do {
            lease = try FlockWriterLease.acquire(for: paths, creatingLockFile: true)
        } catch {
            _ = removeKnownEntries(of: paths)
            _ = try? pathSyscall(paths.packageURL) { path in rmdir(path) }
            throw error
        }
        let created = CreatedCatalogPackage(paths: paths, lease: lease)
        do {
            for directory in [paths.artifactsURL, paths.stagingURL, paths.recoveryURL] {
                let result = try pathSyscall(directory) { path in mkdir(path, 0o755) }
                guard result.succeeded else {
                    throw POSIXErrorMapping.error(errno: result.errorNumber, operation: "create catalog subfolder")
                }
            }
            try FileDurability.syncDirectory(paths.packageURL, operation: "flush catalog folder")
            try flushParentFolder(of: paths)
        } catch {
            try? discardFailedCreation(created)
            throw error
        }
        return created
    }

    public func discardFailedCreation(_ created: CreatedCatalogPackage) throws {
        let paths = created.paths
        guard created.lease.isHeld else {
            created.lease.release()
            throw PhotoError(
                .unsupportedFormat, detail: .incompleteCatalog,
                safeDiagnostic: "writer lock no longer held; incomplete catalog left in place"
            )
        }
        let removedAll = removeKnownEntries(of: paths)
        // The lock file goes last, while still locked, then the lock is released and the
        // (now empty) package folder removed. rmdir never removes unknown content.
        let lockRemoved = (try? pathSyscall(paths.lockURL) { path in unlink(path) })?.succeeded ?? false
        created.lease.release()
        let folderRemoved = (try? pathSyscall(paths.packageURL) { path in rmdir(path) })?.succeeded ?? false
        if folderRemoved {
            try flushParentFolder(of: paths)
        }
        guard removedAll, lockRemoved, folderRemoved else {
            throw PhotoError(
                .unsupportedFormat, detail: .incompleteCatalog,
                safeDiagnostic: "an incomplete catalog could not be fully removed"
            )
        }
    }

    /// Removes the database files, manifest and empty subdirectories this layout defines.
    /// Returns false if any known entry remains.
    private func removeKnownEntries(of paths: CatalogPackagePaths) -> Bool {
        var complete = true
        let files = [
            paths.databaseURL,
            URL(fileURLWithPath: paths.databaseURL.path(percentEncoded: false) + "-wal"),
            URL(fileURLWithPath: paths.databaseURL.path(percentEncoded: false) + "-shm"),
            URL(fileURLWithPath: paths.databaseURL.path(percentEncoded: false) + "-journal"),
            paths.manifestURL,
        ]
        for file in files {
            guard let result = try? pathSyscall(file, { path in unlink(path) }) else { complete = false; continue }
            if !result.succeeded && result.errorNumber != ENOENT { complete = false }
        }
        for directory in [paths.artifactsURL, paths.stagingURL, paths.recoveryURL] {
            guard let result = try? pathSyscall(directory, { path in rmdir(path) }) else { complete = false; continue }
            if !result.succeeded && result.errorNumber != ENOENT { complete = false }
        }
        return complete
    }

    public func existingPackage(at packageURL: URL) throws -> CatalogPackagePaths {
        let paths = try CatalogPackagePaths(packageURL: packageURL)
        guard let packageInfo = try lstatIfPresent(paths.packageURL, operation: "inspect catalog") else {
            throw PhotoError(.sourceUnavailable, safeDiagnostic: "the catalog is missing or its volume is not connected")
        }
        guard packageInfo.isDirectory else {
            throw PhotoError(.unsupportedFormat, detail: .notACatalog, safeDiagnostic: "the selected item is not a catalog package")
        }
        guard let databaseInfo = try lstatIfPresent(paths.databaseURL, operation: "inspect catalog database") else {
            throw PhotoError(
                .unsupportedFormat, detail: .incompleteCatalog,
                safeDiagnostic: "the catalog package has no database"
            )
        }
        guard databaseInfo.isRegularFile else {
            throw PhotoError(.unsupportedFormat, detail: .notACatalog, safeDiagnostic: "the catalog database is not a regular file")
        }
        let readable = try pathSyscall(paths.databaseURL) { path in open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW) }
        guard readable.succeeded else {
            throw POSIXErrorMapping.error(errno: readable.errorNumber, operation: "open catalog database")
        }
        close(readable.value)
        return paths
    }

    public func acquireWriterLease(for paths: CatalogPackagePaths) throws -> any CatalogWriterLease {
        try FlockWriterLease.acquire(for: paths)
    }

    public func readManifest(of paths: CatalogPackagePaths) throws -> CatalogManifest? {
        let opened = try pathSyscall(paths.manifestURL) { path in open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW) }
        guard opened.succeeded else {
            if opened.errorNumber == ENOENT { return nil }
            throw POSIXErrorMapping.error(errno: opened.errorNumber, operation: "open catalog manifest")
        }
        let fd = opened.value
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            throw POSIXErrorMapping.error(errno: errno, operation: "stat catalog manifest")
        }
        guard info.isRegularFile, info.st_size <= Int64(CatalogManifest.maximumByteCount) else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "catalog manifest is not a regular file of at most 64 KiB")
        }
        var data = Data(count: Int(info.st_size))
        let count = data.withUnsafeMutableBytes { buffer in
            read(fd, buffer.baseAddress, buffer.count)
        }
        guard count == Int(info.st_size) else {
            throw PhotoError(.ioFailure, safeDiagnostic: "catalog manifest read was short")
        }
        let manifest: CatalogManifest
        do {
            manifest = try JSONDecoder().decode(CatalogManifest.self, from: data)
        } catch {
            throw PhotoError(.integrityFailure, safeDiagnostic: "catalog manifest is not valid JSON of the expected shape")
        }
        guard manifest.format == CatalogManifest.formatIdentifier else {
            throw PhotoError(.unsupportedFormat, detail: .notACatalog, safeDiagnostic: "catalog manifest has an unknown format identifier")
        }
        guard manifest.layoutVersion == CatalogManifest.currentLayoutVersion else {
            throw PhotoError(
                .unsupportedFormat, detail: .newerCatalog(readOnlyAvailable: false),
                safeDiagnostic: "catalog package layout version \(manifest.layoutVersion) is not supported"
            )
        }
        return manifest
    }

    public func writeManifest(_ manifest: CatalogManifest, to paths: CatalogPackagePaths, lease: any CatalogWriterLease) throws {
        guard lease.isHeld, paths.isSamePackage(as: lease.packageURL) else {
            throw PhotoError(.permissionDenied, detail: .readOnlyCatalog, safeDiagnostic: "writing the manifest requires the catalog writer lock")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        let data: Data
        do {
            data = try encoder.encode(manifest)
        } catch {
            throw PhotoError(.invalidInput, safeDiagnostic: "catalog manifest could not be encoded")
        }
        if try lstatIfPresent(paths.stagingURL, operation: "inspect staging folder") == nil {
            let made = try pathSyscall(paths.stagingURL) { path in mkdir(path, 0o755) }
            guard made.succeeded || made.errorNumber == EEXIST else {
                throw POSIXErrorMapping.error(errno: made.errorNumber, operation: "create staging folder")
            }
        }
        try FileDurability.replaceAtomically(
            data, at: paths.manifestURL, temporaryDirectory: paths.stagingURL, operation: "write catalog manifest"
        )
    }

    /// S05 (brief section 4.3): removes only `staging/<command-uuid>/` folders older than
    /// `grace`, under the held writer lock; the manifest's temporary files are reported only.
    public func sweepStaging(of paths: CatalogPackagePaths, lease: any CatalogWriterLease, olderThan grace: TimeInterval, now: Date) throws
        -> StagingSweepReport {
        guard lease.isHeld, paths.isSamePackage(as: lease.packageURL) else {
            throw PhotoError(.permissionDenied, detail: .readOnlyCatalog, safeDiagnostic: "the staging sweep requires the catalog writer lock")
        }
        guard try lstatIfPresent(paths.stagingURL, operation: "inspect staging folder") != nil else { return StagingSweepReport() }
        return try PackageArtifactStore.sweepStaging(paths, olderThan: grace, now: now)
    }
}
