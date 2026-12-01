import Foundation
import GRDB
import os
import PhotoContracts
import PhotoDomain

/// Creates and opens catalog databases (the only GRDB entry point for the rest of the app).
///
/// Open order (brief section 5, accepted): the caller has assessed the location, checked
/// the package shape and, for writable access, taken the writer lock. Then:
/// 1. inspect the database on a short-lived **read-only** connection (application ID,
///    `grdb_migrations`, `catalog_info`) and apply the version gates before anything can
///    write — so a refused catalog's bytes are never changed;
/// 2. open the pool (writable or read-only);
/// 3. audit the settings of every connection; a failure closes the pool and refuses the
///    session.
public struct GRDBCatalogStoreFactory: CatalogStoreFactory {
    let schema: CatalogSchema
    let testHook: CatalogConnectionSettings.TestHook?
    /// Test-only step on the writer after the pool opened and before the post-open audit.
    let afterOpenTestHook: (@Sendable (Database) throws -> Void)?
    /// Pause-only fault barriers for the S05 crash qualification, passed by the composition
    /// root only under the UI-test guard with explicitly named barriers (brief C5-6).
    let barriers: (any FaultBarrierHook)?
    let pools = CatalogPoolTracker()

    public init(barriers: (any FaultBarrierHook)? = nil) {
        self.schema = .production
        self.testHook = nil
        self.afterOpenTestHook = nil
        self.barriers = barriers
    }

    #if DEBUG
    /// Test-only: a different migration list and/or connection hooks (compiled out of Release).
    /// `testHook` runs in every connection's preparation with its role (writer/reader);
    /// `afterOpenTestHook` runs on the writer just before the post-open settings audit.
    init(
        schema: CatalogSchema, testHook: CatalogConnectionSettings.TestHook? = nil,
        afterOpenTestHook: (@Sendable (Database) throws -> Void)? = nil
    ) {
        self.schema = schema
        self.testHook = testHook
        self.afterOpenTestHook = afterOpenTestHook
        self.barriers = nil
    }

    #endif

    /// Number of catalog pools this factory (and its copies) currently has open.
    var openPoolCount: Int { pools.count }

    public func createCatalog(
        in paths: CatalogPackagePaths, catalogID: CatalogID, lease: any CatalogWriterLease
    ) async throws -> any CatalogStore {
        try Self.requireLease(lease, for: paths)
        try Self.createEmptyDatabaseFile(at: paths.databaseURL)
        let pool = try Self.diskFullAware(paths) { try mappingDatabaseErrors("create catalog database") {
            try pools.open(
                path: paths.databaseURL.path(percentEncoded: false),
                configuration: CatalogConnectionSettings.configuration(readonly: false, testHook: testHook)
            )
        } }
        do {
            try await mappingDatabaseErrorsAsync("create catalog schema") {
                try await pool.writeWithoutTransaction { db in
                    try CatalogConnectionSettings.reassertWriterDurability(db)
                }
                try Task.checkCancellation()
                let migrator = schema.makeMigrator(bootstrap: CatalogBootstrap(catalogID: catalogID))
                // Each migration runs in its own transaction; v1 creates the schema and the
                // catalog_info row atomically. (Synchronous GRDB call; a few milliseconds.)
                try migrator.migrate(pool)
            }
            return try await finishOpening(pool: pool, paths: paths, lease: lease, mode: .writable)
        } catch {
            pools.close(pool)
            throw Self.reclassifyIfVolumeFull(SQLiteErrorMapping.map(error, operation: "create catalog"), paths)
        }
    }

    /// Free bytes the volume reports for the catalog's folder, or nil if unknown (evidence
    /// only: APFS keeps a reserve, so a full volume can still report about 1 MiB free).
    static func availableBytes(_ paths: CatalogPackagePaths) -> Int64? {
        var info = statfs()
        let status = paths.packageURL.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return statfs(path, &info)
        }
        guard status == 0 else { return nil }
        return Int64(info.f_bavail) * Int64(info.f_bsize)
    }

    /// Writes and flushes a 1 MiB probe file in the package's staging folder (then removes
    /// it) and reports whether the volume refused it with ENOSPC/EDQUOT: a volume that cannot
    /// take 1 MiB cannot hold a new catalog's database, WAL and shared-memory files.
    static func volumeIsOutOfSpace(_ paths: CatalogPackagePaths) -> Bool {
        let probe = paths.stagingURL.appending(path: ".space-probe-\(UUID().uuidString)", directoryHint: .notDirectory)
        return probe.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return false }
            let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            if fd < 0 { return errno == ENOSPC || errno == EDQUOT }
            defer { close(fd); unlink(path) }
            let block = [UInt8](repeating: 0, count: 64 * 1024)
            for _ in 0..<16 {
                let written = write(fd, block, block.count)
                if written < block.count { return written < 0 ? (errno == ENOSPC || errno == EDQUOT) : true }
            }
            return fsync(fd) != 0 && (errno == ENOSPC || errno == EDQUOT)
        }
    }

    /// SQLite reports running out of space while creating its files or pages as
    /// SQLITE_CANTOPEN or SQLITE_IOERR as well as SQLITE_FULL, and loses the errno. When such
    /// a failure happens and a real probe write on the same volume fails with ENOSPC, the
    /// failure is `diskFull`.
    static func reclassifyIfVolumeFull(_ error: PhotoError, _ paths: CatalogPackagePaths) -> PhotoError {
        let candidates: Set<PhotoErrorCode> = [.ioFailure, .sourceUnavailable, .databaseFailure]
        guard candidates.contains(error.code), error.detail == nil, volumeIsOutOfSpace(paths) else { return error }
        let free = availableBytes(paths).map { "\($0)" } ?? "unknown"
        return PhotoError(
            .diskFull, operationID: error.operationID,
            safeDiagnostic: error.safeDiagnostic + "; a probe write on the volume failed with ENOSPC (reported free \(free) bytes)"
        )
    }

    static func diskFullAware<T>(_ paths: CatalogPackagePaths, _ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as PhotoError {
            throw reclassifyIfVolumeFull(error, paths)
        }
    }

    public func openCatalog(
        in paths: CatalogPackagePaths, request: CatalogOpenRequest, lease: (any CatalogWriterLease)?
    ) async throws -> any CatalogStore {
        let inspection = try inspect(paths)
        switch request {
        case .writable:
            guard let lease else {
                throw PhotoError(.invalidInput, safeDiagnostic: "writable open requires the catalog writer lock")
            }
            try Self.requireLease(lease, for: paths)
            switch inspection.state {
            case .current:
                break
            case .newer(let readable):
                throw PhotoError(
                    .unsupportedFormat, detail: .newerCatalog(readOnlyAvailable: readable),
                    safeDiagnostic: "catalog schema \(inspection.schemaVersion) (min writer \(inspection.minimumWriter)) is newer than this build supports"
                )
            case .pendingMigration:
                // Migrating needs a verified backup first (documents 05/25/30); no backup
                // facility exists yet (orchestrator decision C-8), so refuse writable open.
                throw PhotoError(
                    .unsupportedOperation, detail: .migrationRequiresBackup,
                    safeDiagnostic: "catalog schema \(inspection.schemaVersion) needs a migration that requires a verified backup"
                )
            }
            let pool = try mappingDatabaseErrors("open catalog") {
                try pools.open(
                    path: paths.databaseURL.path(percentEncoded: false),
                    configuration: CatalogConnectionSettings.configuration(readonly: false, testHook: testHook)
                )
            }
            do {
                try await mappingDatabaseErrorsAsync("open catalog") {
                    try await pool.writeWithoutTransaction { db in
                        try CatalogConnectionSettings.reassertWriterDurability(db)
                    }
                }
                return try await finishOpening(pool: pool, paths: paths, lease: lease, mode: .writable)
            } catch {
                pools.close(pool)
                throw SQLiteErrorMapping.map(error, operation: "open catalog")
            }

        case .readOnly(let reason):
            var mode = CatalogAccessMode.readOnly(reason)
            if case .newer(let readable) = inspection.state {
                guard readable else {
                    throw PhotoError(
                        .unsupportedFormat, detail: .newerCatalog(readOnlyAvailable: false),
                        safeDiagnostic: "catalog minimum reader \(inspection.minimumReader) is newer than this build"
                    )
                }
                mode = .readOnly(.newerCatalog)
            }
            let pool = try mappingDatabaseErrors("open catalog read-only") {
                try pools.open(
                    path: paths.databaseURL.path(percentEncoded: false),
                    configuration: CatalogConnectionSettings.configuration(readonly: true, testHook: testHook)
                )
            }
            do {
                return try await finishOpening(pool: pool, paths: paths, lease: nil, mode: mode)
            } catch {
                pools.close(pool)
                throw SQLiteErrorMapping.map(error, operation: "open catalog read-only")
            }
        }
    }

    /// Reads version and identity on a read-only connection that is closed before return.
    func inspect(_ paths: CatalogPackagePaths) throws -> CatalogSchema.Inspection {
        try mappingDatabaseErrors("inspect catalog") {
            let queue = try DatabaseQueue(
                path: paths.databaseURL.path(percentEncoded: false),
                configuration: CatalogConnectionSettings.configuration(readonly: true, testHook: testHook)
            )
            defer { try? queue.close() }
            return try queue.read { db in try schema.inspect(db) }
        }
    }

    /// Audits every connection, then reads the summary. Throws on any failure.
    private func finishOpening(
        pool: DatabasePool, paths: CatalogPackagePaths, lease: (any CatalogWriterLease)?, mode: CatalogAccessMode
    ) async throws -> GRDBCatalogStore {
        #if DEBUG
        if let afterOpenTestHook, mode.isWritable {
            try await pool.writeWithoutTransaction { db in try afterOpenTestHook(db) }
        }
        #endif
        let audit = try await GRDBCatalogStore.audit(pool, writable: mode.isWritable)
        guard audit.allConnectionsMeetBaseline else {
            throw PhotoError(
                .databaseFailure, detail: .durabilitySettingsUnavailable,
                safeDiagnostic: "connection settings audit failed"
            )
        }
        let inspection = try await mappingDatabaseErrorsAsync("read catalog identity") {
            try await pool.read { db in try schema.inspect(db) }
        }
        if mode.isWritable && inspection.state != .current {
            throw PhotoError(.integrityFailure, safeDiagnostic: "catalog version changed while opening")
        }
        let summary = CatalogSummary(
            catalogID: inspection.catalogID,
            displayName: paths.displayName,
            schemaVersion: try CatalogSchemaVersion(stored: inspection.schemaVersion),
            committedSequence: inspection.committedSequence,
            mode: mode
        )
        return GRDBCatalogStore(summary: summary, paths: paths, pool: pool, lease: lease, pools: pools, barriers: barriers)
    }

    /// Creates the database file exclusively (`O_CREAT | O_EXCL`) before SQLite opens it.
    /// SQLite reports a failed create only as SQLITE_CANTOPEN and loses the errno, so
    /// creating it here keeps a full disk (`ENOSPC` → `diskFull`) or a permission problem
    /// distinguishable, and never touches an existing database.
    static func createEmptyDatabaseFile(at url: URL) throws {
        let (fd, code) = url.withUnsafeFileSystemRepresentation { path -> (Int32, Int32) in
            guard let path else { return (-1, EINVAL) }
            let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o644)
            return (fd, fd < 0 ? errno : 0)
        }
        guard fd >= 0 else {
            let diagnostic = "create catalog database file failed: errno \(code)"
            switch code {
            case EEXIST:
                throw PhotoError(.invalidInput, detail: .targetExists, safeDiagnostic: "the package already contains a catalog database")
            case ENOSPC, EDQUOT:
                throw PhotoError(.diskFull, safeDiagnostic: diagnostic)
            case EACCES, EPERM, EROFS:
                throw PhotoError(.permissionDenied, safeDiagnostic: diagnostic)
            case ENOENT, ENOTDIR:
                throw PhotoError(.sourceUnavailable, safeDiagnostic: diagnostic)
            default:
                throw PhotoError(.ioFailure, safeDiagnostic: diagnostic)
            }
        }
        close(fd)
    }

    private static func requireLease(_ lease: any CatalogWriterLease, for paths: CatalogPackagePaths) throws {
        guard lease.isHeld, paths.isSamePackage(as: lease.packageURL) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the writer lock does not belong to this catalog")
        }
    }
}

/// Opens and closes catalog pools and counts the pools each factory has open, so tests can
/// prove a refused open closed every connection.
final class CatalogPoolTracker: Sendable {
    private let openPools = OSAllocatedUnfairLock(initialState: 0)
    var count: Int { openPools.withLock { $0 } }

    func open(path: String, configuration: Configuration) throws -> DatabasePool {
        let pool = try DatabasePool(path: path, configuration: configuration)
        openPools.withLock { $0 += 1 }
        return pool
    }

    /// Closes a pool on a failure path; the failure being reported is the original one.
    func close(_ pool: DatabasePool) {
        do {
            try pool.close()
        } catch {
            // The pool is released when deallocated; the original error is what is reported.
        }
        openPools.withLock { $0 -= 1 }
    }

    /// Closes a pool for a store that is closing normally; propagates close failures.
    func closeForStore(_ pool: DatabasePool) throws {
        try pool.close()
        openPools.withLock { $0 -= 1 }
    }
}
