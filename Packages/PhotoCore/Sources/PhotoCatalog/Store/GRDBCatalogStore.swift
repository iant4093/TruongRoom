import Foundation
import GRDB
import os
import PhotoContracts
import PhotoDomain

/// An open catalog backed by one GRDB `DatabasePool` (document 26).
///
/// All database work runs on GRDB's own serial writer and reader queues, never on the
/// main actor. Writes are serialized by the pool's single writer connection.
public final class GRDBCatalogStore: CatalogStore {
    public let summary: CatalogSummary
    let paths: CatalogPackagePaths
    let pool: DatabasePool
    let lease: (any CatalogWriterLease)?
    /// Pause-only fault barriers (uitest-guarded launches only; nil in normal use).
    let barriers: (any FaultBarrierHook)?
    private let pools: CatalogPoolTracker
    private let isClosed = OSAllocatedUnfairLock(initialState: false)

    init(
        summary: CatalogSummary, paths: CatalogPackagePaths, pool: DatabasePool, lease: (any CatalogWriterLease)?,
        pools: CatalogPoolTracker, barriers: (any FaultBarrierHook)? = nil
    ) {
        self.pools = pools
        self.summary = summary
        self.paths = paths
        self.pool = pool
        self.lease = lease
        self.barriers = barriers
    }

    public func durabilityAudit() async throws -> CatalogDurabilityAudit {
        try requireOpen()
        return try await Self.audit(pool, writable: summary.mode.isWritable)
    }

    /// Writable sessions first checkpoint the whole WAL into `catalog.sqlite` and truncate
    /// it (`PRAGMA wal_checkpoint(TRUNCATE)` on the writer, while the caller still holds the
    /// writer lock), then close every connection. GRDB 7.11.1's `DatabasePool.close()`
    /// closes the writer before the readers, so the writer is never the last connection and
    /// SQLite's automatic checkpoint-on-close does not run: without this step a cleanly
    /// closed catalog would keep all of its content in `-wal` (observed in S02 review).
    ///
    /// If the checkpoint cannot complete (for example another process is still reading the
    /// WAL), nothing is closed and the error is thrown: the committed data stays durable in
    /// the WAL, the session stays open and the caller keeps the writer lock.
    public func close() async throws {
        guard !isClosed.withLock({ $0 }) else { return }
        if summary.mode.isWritable {
            // Q1 (S05 crash qualification): every command drained, before the closing checkpoint.
            barriers?.reach(.q1)
            let result = try await mappingDatabaseErrorsAsync("checkpoint catalog before close") {
                try await pool.writeWithoutTransaction { db in try db.checkpoint(.truncate) }
            }
            guard result.walFrameCount == result.checkpointedFrameCount else {
                throw PhotoError(
                    .resourceUnavailable, retryability: .transient,
                    safeDiagnostic: "WAL checkpoint incomplete (\(result.checkpointedFrameCount) of \(result.walFrameCount) frames); catalog left open"
                )
            }
        }
        try mappingDatabaseErrors("close catalog") {
            try pools.closeForStore(pool)
        }
        // Marked closed only after a successful close, so a failed close can be retried.
        isClosed.withLock { $0 = true }
    }

    // MARK: Internal primitives (used by later slices and by tests)

    /// Runs `updates` in one writer transaction. Read-only sessions are refused before
    /// the database is touched (`permissionDenied` / `readOnlyCatalog`).
    func write<T: Sendable>(
        _ operation: String, constraintCode: PhotoErrorCode = .invalidInput, _ updates: @escaping @Sendable (Database) throws -> T
    ) async throws -> T {
        try requireOpen()
        guard summary.mode.isWritable, let lease, lease.isHeld else {
            throw PhotoError(
                .permissionDenied, detail: .readOnlyCatalog,
                safeDiagnostic: "\(operation) refused: the catalog is open read-only"
            )
        }
        return try await mappingDatabaseErrorsAsync(operation, constraintCode: constraintCode) {
            // A cancelled request never starts a transaction (GRDB also checks cancellation
            // when it schedules the write).
            try Task.checkCancellation()
            return try await pool.write { db in
                try updates(db)
            }
        }
    }

    func read<T: Sendable>(_ operation: String, _ value: @escaping @Sendable (Database) throws -> T) async throws -> T {
        try requireOpen()
        return try await mappingDatabaseErrorsAsync(operation) {
            try await pool.read { db in try value(db) }
        }
    }

    private func requireOpen() throws {
        if isClosed.withLock({ $0 }) {
            throw PhotoError(.invalidInput, safeDiagnostic: "the catalog session is closed")
        }
    }

    // MARK: Settings audit

    /// Re-reads the writer's settings (writable sessions) and those of every reader while
    /// all readers are held at once, so each belongs to a distinct connection.
    static func audit(_ pool: DatabasePool, writable: Bool) async throws -> CatalogDurabilityAudit {
        try await mappingDatabaseErrorsAsync("audit catalog connection settings") {
            var connections: [ConnectionSettingsAudit] = []
            let identity = try await pool.read { db -> (String, [String]) in
                let version = try String.fetchOne(db, sql: "SELECT sqlite_version()") ?? "unknown"
                let options = try String.fetchAll(db, sql: "PRAGMA compile_options")
                return (version, options)
            }
            if writable {
                let writer = try await pool.writeWithoutTransaction { db in
                    try CatalogConnectionSettings.readSettings(db, role: .writer)
                }
                try CatalogConnectionSettings.requireBaseline(writer, includingJournalMode: true)
                connections.append(writer)
            }
            let readers = try await heldReaderAudits(pool, count: CatalogConnectionSettings.maximumReaderCount)
            for reader in readers {
                try CatalogConnectionSettings.requireBaseline(reader, includingJournalMode: true)
            }
            connections += readers
            return CatalogDurabilityAudit(
                connections: connections,
                maximumReaderCount: pool.configuration.maximumReaderCount,
                sqliteVersion: identity.0,
                compileOptions: identity.1
            )
        }
    }

    /// Opens `count` concurrent reads that wait for each other before returning, so the
    /// pool must provide `count` distinct connections. Gives up waiting after 10 s.
    private static func heldReaderAudits(_ pool: DatabasePool, count: Int) async throws -> [ConnectionSettingsAudit] {
        let rendezvous = DispatchGroup()
        for _ in 0..<count { rendezvous.enter() }
        let results = try await withThrowingTaskGroup(of: (ConnectionSettingsAudit, Int).self) { group in
            for _ in 0..<count {
                group.addTask {
                    try await pool.read { db in
                        let audit = try CatalogConnectionSettings.readSettings(db, role: .reader)
                        let connection = Int(bitPattern: db.sqliteConnection)
                        rendezvous.leave()
                        _ = rendezvous.wait(timeout: .now() + 10)
                        return (audit, connection)
                    }
                }
            }
            var collected: [(ConnectionSettingsAudit, Int)] = []
            for try await result in group { collected.append(result) }
            return collected
        }
        let distinct = Set(results.map(\.1)).count
        guard distinct == count else {
            throw PhotoError(
                .databaseFailure, detail: .durabilitySettingsUnavailable,
                safeDiagnostic: "reader audit reached \(distinct) distinct connections, expected \(count)"
            )
        }
        return results.map(\.0)
    }
}
