import Foundation
import GRDB
import os
import PhotoContracts
import PhotoDomain

/// The database half of a backup (S05b brief section 2.3 step 3): the SQLite backup API from a
/// connection already inside the snapshot's read transaction into the existing empty file of the
/// set, `pagesPerStep` pages per step; then `journal_mode=DELETE` so the copy is one
/// self-contained file. `sqlite3_backup_finish` runs on every path (GRDB). The destination uses
/// synchronous FULL and fullfsync; PhotoFiles hashes and flushes the file afterwards.
///
/// Unverified until T8/V53 measure it: that a multi-step backup inside one read transaction
/// never restarts or tears under concurrent commits, and that the DELETE conversion leaves header
/// bytes 18/19 = 1.
enum SnapshotCopy {
    /// The `catalog_info` facts the snapshot holds.
    struct SequenceFacts: Sendable {
        let catalogID: CatalogID
        let schemaVersion: Int64
        let minimumReader: Int64
        let minimumWriter: Int64
        let committedSequence: CatalogSequence
    }

    static func sequenceFacts(_ db: Database) throws -> SequenceFacts {
        guard let row = try Row.fetchOne(
            db, sql: "SELECT catalog_id, schema_version, min_reader, min_writer, committed_sequence FROM catalog_info WHERE singleton = 1"
        ) else { throw PhotoError(.integrityFailure, safeDiagnostic: "catalog_info row is missing") }
        return SequenceFacts(
            catalogID: try StoredValues.entityID(row["catalog_id"], column: "catalog_id"),
            schemaVersion: try StoredValues.integer(row["schema_version"], column: "schema_version"),
            minimumReader: try StoredValues.integer(row["min_reader"], column: "min_reader"),
            minimumWriter: try StoredValues.integer(row["min_writer"], column: "min_writer"),
            committedSequence: try CatalogSequence(try StoredValues.integer(row["committed_sequence"], column: "committed_sequence"))
        )
    }

    /// Thrown from the progress closure to stop a copy; mapped to `cancelled` by the caller.
    struct Stopped: Error {}

    /// Copies `source` (inside its read transaction) into the empty file at `path`; returns the
    /// page count copied.
    static func copy(
        from source: Database, toPath path: String, pagesPerStep: Int32, shouldContinue: @escaping @Sendable (BackupCopyProgress) -> Bool,
        atFirstStep: @escaping @Sendable () -> Void
    ) throws -> Int {
        var configuration = Configuration()
        configuration.label = "TruongRoom.backupCopy"
        configuration.prepareDatabase { db in
            try db.execute(sql: "PRAGMA synchronous = FULL; PRAGMA fullfsync = ON;")
        }
        let destination = try DatabaseQueue(path: path, configuration: configuration)
        var pages = 0
        do {
            try destination.writeWithoutTransaction { destinationDB in
                var first = true
                try source.backup(to: destinationDB, pagesPerStep: pagesPerStep) { progress in
                    pages = progress.totalPageCount
                    if first {
                        first = false
                        atFirstStep()
                    }
                    let fraction = BackupCopyProgress(copiedPages: progress.completedPageCount, totalPages: progress.totalPageCount)
                    if !progress.isCompleted, !shouldContinue(fraction) { throw Stopped() }
                }
                let mode = try String.fetchOne(destinationDB, sql: "PRAGMA journal_mode = DELETE")?.lowercased()
                guard mode == "delete" else {
                    throw PhotoError(.databaseFailure, safeDiagnostic: "backup copy could not switch to the rollback journal (\(mode ?? "none"))")
                }
            }
        } catch {
            try? destination.close()
            throw error
        }
        try destination.close()
        try removeStaleSidecars(path)
        return pages
    }

    /// The backup API copies the live catalog's WAL header, so the copy is briefly in WAL mode
    /// before the switch to DELETE; SQLite then leaves an unused `-shm` (and possibly an empty
    /// `-wal`) beside the closed file (observed in the S05b DurabilityHost run). With the header
    /// confirmed as rollback-journal (bytes 18/19 = 1) neither sidecar is ever read, so they are
    /// removed and the set holds one self-contained file. A non-empty `-wal` is refused instead.
    static func removeStaleSidecars(_ path: String) throws {
        guard try headerVersions(path) == [1, 1] else {
            throw PhotoError(.databaseFailure, safeDiagnostic: "the backup copy is not in rollback-journal mode after closing")
        }
        let manager = FileManager.default
        let wal = path + "-wal"
        if manager.fileExists(atPath: wal) {
            let size = (try manager.attributesOfItem(atPath: wal)[.size] as? NSNumber)?.int64Value ?? -1
            guard size == 0 else {
                throw PhotoError(.databaseFailure, safeDiagnostic: "the backup copy left a non-empty write-ahead log")
            }
            try manager.removeItem(atPath: wal)
        }
        if manager.fileExists(atPath: path + "-shm") { try manager.removeItem(atPath: path + "-shm") }
    }

    /// Facts of a backup set's database, read-only (brief section 2.3 step 7).
    static func inspectBackup(at url: URL, schema: CatalogSchema) throws -> BackupDatabaseFacts {
        let path = url.path(percentEncoded: false)
        let header = try Self.headerVersions(path)
        var configuration = Configuration()
        configuration.readonly = true
        configuration.label = "TruongRoom.backupVerify"
        BackupSchemaGuard.harden(&configuration)
        configuration.prepareDatabase { db in try db.execute(sql: "PRAGMA query_only = ON") }
        let queue = try DatabaseQueue(path: path, configuration: configuration)
        defer { try? queue.close() }
        return try queue.read { db in
            // Review F4: the schema is checked against this build's own before any table is read.
            try BackupSchemaGuard.requireKnownSchema(db)
            let inspection = try schema.inspect(db)
            // A backup this build did not make from a catalog it can write is refused for
            // verification and restore alike (brief section 3 step 2).
            if case .newer = inspection.state {
                throw PhotoError(
                    .unsupportedFormat, detail: .newerCatalog(readOnlyAvailable: false),
                    safeDiagnostic: "the backup was made by a newer TruongRoom (schema \(inspection.schemaVersion))"
                )
            }
            let integrity = try String.fetchAll(db, sql: "PRAGMA integrity_check")
            let foreignKeys = try Row.fetchAll(db, sql: "PRAGMA foreign_key_check")
            var rows: [BackupArtifactRow] = []
            for row in try Row.fetchAll(db, sql: "SELECT artifact_hash, byte_length, format_id, format_version FROM artifacts") {
                let version = try StoredValues.integer(row["format_version"], column: "format_version")
                guard (0...Int64(UInt32.max)).contains(version) else {
                    throw PhotoError(.integrityFailure, safeDiagnostic: "artifact format_version out of range")
                }
                rows.append(BackupArtifactRow(
                    hash: try StoredValues.digest(row["artifact_hash"], column: "artifact_hash"),
                    byteLength: try StoredValues.integer(row["byte_length"], column: "byte_length"),
                    formatID: row["format_id"], formatVersion: UInt32(version)
                ))
            }
            let assets = try Int.fetchOne(db, sql: "SELECT count(*) FROM assets") ?? 0
            return BackupDatabaseFacts(
                catalogID: inspection.catalogID, schemaVersion: inspection.schemaVersion, minimumReader: inspection.minimumReader,
                minimumWriter: inspection.minimumWriter, committedSequence: inspection.committedSequence.rawValue,
                artifacts: rows.sorted(), assetCount: assets, headerVersions: header, integrityOK: integrity == ["ok"],
                foreignKeysOK: foreignKeys.isEmpty
            )
        }
    }

    /// File header bytes 18/19 (write/read format versions: 1 rollback journal, 2 WAL).
    static func headerVersions(_ path: String) throws -> [UInt8] {
        guard let handle = FileHandle(forReadingAtPath: path) else {
            throw PhotoError(.sourceUnavailable, safeDiagnostic: "backup database could not be opened")
        }
        defer { try? handle.close() }
        let header = try handle.read(upToCount: 100) ?? Data()
        guard header.count == 100, header.prefix(16) == Data("SQLite format 3\u{0}".utf8) else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "backup database has no SQLite header")
        }
        return [header[18], header[19]]
    }
}

/// Joins the two halves of a pinned snapshot copy: the copy runs on the snapshot's reader
/// connection while the writer commits the pins. The copy waits until the pins committed or
/// failed (a failure stops it at the next step) and the caller awaits the copy's outcome.
final class PinnedCopyOutcome: Sendable {
    private struct State {
        var pins: Result<Void, any Error>?
        var copy: Result<Int, any Error>?
        var waiter: CheckedContinuation<Int, any Error>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let pinsSettled = DispatchSemaphore(value: 0)

    var pinsFailed: Bool {
        state.withLock { state in
            if case .failure? = state.pins { return true }
            return false
        }
    }

    func settlePins(_ result: Result<Void, any Error>) {
        state.withLock { $0.pins = result }
        pinsSettled.signal()
    }

    /// Called on the reader after the copy ended: waits for the pins (bounded), then hands the
    /// result to the waiting caller (or keeps it until the caller asks).
    func finishCopy(_ result: Result<Int, any Error>) {
        _ = pinsSettled.wait(timeout: .now() + 120)
        let (waiter, outcome) = state.withLock { state -> (CheckedContinuation<Int, any Error>?, Result<Int, any Error>) in
            var outcome = result
            if case .failure(let error)? = state.pins { outcome = .failure(error) }
            if let waiter = state.waiter {
                state.waiter = nil
                return (waiter, outcome)
            }
            state.copy = outcome
            return (nil, outcome)
        }
        waiter?.resume(with: outcome)
    }

    func waitForCopy() async throws -> Int {
        try await withCheckedThrowingContinuation { continuation in
            let ready = state.withLock { state -> Result<Int, any Error>? in
                if let copy = state.copy { return copy }
                state.waiter = continuation
                return nil
            }
            if let ready { continuation.resume(with: ready) }
        }
    }
}
