import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// S05b backup rows, live pins, settings and the storage-GC mark on schema-5 catalogs (brief
/// sections 2.3, 5 and 6). Reads work on read-only sessions; writes go through
/// ``GRDBCatalogStore/write(_:constraintCode:_:)`` (read-only sessions are refused before the
/// database is touched). Backup rows and pins are not commands: they never advance
/// `committed_sequence`, so a backup never makes the catalog "changed".
extension GRDBCatalogStore: BackupCatalogStore {
    public var backupStore: (any BackupCatalogStore)? {
        summary.schemaVersion.rawValue >= 5 ? self : nil
    }

    // MARK: Settings

    public func backupSettings() async throws -> BackupSettings {
        try await read("read backup settings") { db in try BackupRows.settings(db) }
    }

    public func saveBackupSettings(_ settings: BackupSettings, commandID: CommandID) async throws {
        try await write("save backup settings") { db in try BackupRows.saveSettings(db, settings, commandID: commandID) }
    }

    // MARK: Runs

    public func backupRuns(limit: Int) async throws -> [BackupRunRecord] {
        let catalogID = summary.catalogID
        return try await read("read backup runs") { db in try BackupRows.runs(db, catalog: catalogID, limit: limit) }
    }

    public func newestCompleteBackup() async throws -> BackupRunRecord? {
        let catalogID = summary.catalogID
        return try await read("read the newest backup") { db in try BackupRows.newestComplete(db, catalog: catalogID) }
    }

    public func runningBackup() async throws -> BackupRunRecord? {
        let catalogID = summary.catalogID
        return try await read("read the running backup") { db in try BackupRows.running(db, catalog: catalogID) }
    }

    public func committedSequence() async throws -> CatalogSequence {
        try await read("read committed sequence") { db in try SnapshotCopy.sequenceFacts(db).committedSequence }
    }

    public func backupPreflight() async throws -> BackupPreflightFacts {
        try await read("backup preflight") { db in
            let pages = try Int64.fetchOne(db, sql: "PRAGMA page_count") ?? 0
            let size = try Int64.fetchOne(db, sql: "PRAGMA page_size") ?? 0
            let rows = try BackupRows.artifactRows(db)
            return BackupPreflightFacts(
                databaseBytes: pages * size, artifacts: rows, committedSequence: try SnapshotCopy.sequenceFacts(db).committedSequence
            )
        }
    }

    public func pinAndCopySnapshot(
        _ start: BackupStart, into databaseURL: URL, pagesPerStep: Int32,
        shouldContinue: @escaping @Sendable (BackupCopyProgress) -> Bool, atFirstStep: @escaping @Sendable () -> Void
    ) async throws -> SnapshotCopyResult {
        guard summary.mode.isWritable, let lease, lease.isHeld else {
            throw PhotoError(.permissionDenied, detail: .readOnlyCatalog, safeDiagnostic: "a backup needs a writable catalog session")
        }
        let pool = self.pool
        let path = databaseURL.path(percentEncoded: false)
        let outcome = PinnedCopyOutcome()
        let facts: (SnapshotCopy.SequenceFacts, Int)
        do {
            facts = try await mappingDatabaseErrorsAsync("pin backup artifacts", constraintCode: .resourceUnavailable) {
                try Task.checkCancellation()
                return try await pool.writeWithoutTransaction { db -> (SnapshotCopy.SequenceFacts, Int) in
                    // One writer hold (C-2): the snapshot S is established first, then the pins
                    // commit, so no edit or GC interleaves and S excludes its own pin rows.
                    let sequence = try SnapshotCopy.sequenceFacts(db)
                    pool.spawnConcurrentRead { readResult in
                        let copied = Result<Int, any Error> {
                            let source = try readResult.get()
                            return try SnapshotCopy.copy(
                                from: source, toPath: path, pagesPerStep: pagesPerStep,
                                shouldContinue: { progress in !outcome.pinsFailed && shouldContinue(progress) },
                                atFirstStep: atFirstStep
                            )
                        }
                        outcome.finishCopy(copied)
                    }
                    do {
                        try db.inTransaction(.immediate) {
                            try BackupRows.insertRunning(db, start, catalog: sequence.catalogID, sequence: sequence.committedSequence.rawValue,
                                                         schema: sequence.schemaVersion)
                            try db.execute(
                                sql: "INSERT INTO backup_artifacts(backup_id, artifact_hash) SELECT ?, artifact_hash FROM artifacts",
                                arguments: [StoredValues.blob(start.backupID)]
                            )
                            return .commit
                        }
                        outcome.settlePins(.success(()))
                    } catch {
                        outcome.settlePins(.failure(error))
                        throw error
                    }
                    let pins = try Int.fetchOne(
                        db, sql: "SELECT count(*) FROM backup_artifacts WHERE backup_id = ?", arguments: [StoredValues.blob(start.backupID)]
                    ) ?? 0
                    return (sequence, pins)
                }
            }
        } catch {
            // The copy stops at its next step; wait so its read (and the WAL it holds) ends.
            _ = try? await outcome.waitForCopy()
            throw error
        }
        let pages: Int
        do {
            pages = try await outcome.waitForCopy()
        } catch is SnapshotCopy.Stopped {
            throw PhotoError(.cancelled, safeDiagnostic: "backup cancelled during the database copy")
        } catch {
            throw GRDBCatalogStoreFactory.reclassifyIfVolumeFull(SQLiteErrorMapping.map(error, operation: "copy catalog database"), paths)
        }
        let (sequence, pins) = facts
        return SnapshotCopyResult(
            catalogID: sequence.catalogID, sourceSequence: sequence.committedSequence, schemaVersion: sequence.schemaVersion,
            minimumReader: sequence.minimumReader, minimumWriter: sequence.minimumWriter, pinnedArtifacts: pins, pages: pages
        )
    }

    public func completeBackup(_ completion: BackupCompletion) async throws {
        try await write("complete backup", constraintCode: .integrityFailure) { db in
            try db.execute(sql: "DELETE FROM backup_artifacts WHERE backup_id = ?", arguments: [StoredValues.blob(completion.backupID)])
            try db.execute(
                sql: """
                    UPDATE backup_manifests SET state = 'complete', database_bytes = ?, database_sha256 = ?, manifest_sha256 = ?,
                     artifact_count = ?, artifact_bytes = ?, finished_at_ms = ?
                    WHERE backup_id = ? AND state = 'running'
                    """,
                arguments: [
                    completion.databaseBytes, StoredValues.blob(completion.databaseSHA256), StoredValues.blob(completion.manifestSHA256),
                    completion.artifactCount, completion.artifactBytes, BackupRows.milliseconds(completion.finishedAt),
                    StoredValues.blob(completion.backupID),
                ]
            )
            guard db.changesCount == 1 else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "the backup row is not running")
            }
        }
    }

    public func endBackup(_ backupID: BackupID, as state: BackupRunState, errorCode: PhotoErrorCode?, at time: Date) async throws {
        guard state == .failed || state == .cancelled || state == .abandoned else {
            throw PhotoError(.invalidInput, safeDiagnostic: "a backup ends as failed, cancelled or abandoned")
        }
        let code = state == .failed ? (errorCode ?? .ioFailure).rawValue : nil
        try await write("end backup", constraintCode: .integrityFailure) { db in
            try db.execute(sql: "DELETE FROM backup_artifacts WHERE backup_id = ?", arguments: [StoredValues.blob(backupID)])
            try db.execute(
                sql: "UPDATE backup_manifests SET state = ?, error_code = ?, finished_at_ms = ? WHERE backup_id = ? AND state = 'running'",
                arguments: [state.rawValue, code, BackupRows.milliseconds(time), StoredValues.blob(backupID)]
            )
        }
    }

    // MARK: Storage GC (brief section 5)

    public func storageMark() async throws -> StorageMarkFacts {
        guard summary.mode.isWritable, let lease, lease.isHeld else {
            throw PhotoError(.permissionDenied, detail: .readOnlyCatalog, safeDiagnostic: "storage cleanup needs a writable catalog session")
        }
        return try await mappingDatabaseErrorsAsync("mark referenced artifacts") {
            try await pool.writeWithoutTransaction { db in try StorageGC.mark(db) }
        }
    }

    public func sweepUnreferenced(
        _ candidates: [SHA256Digest], active: Set<SHA256Digest>, remove: @escaping @Sendable (SHA256Digest) throws -> Bool
    ) async throws -> StorageSweepOutcome {
        var removed: [SHA256Digest] = []
        var kept: [SHA256Digest] = []
        var failures = 0
        var start = 0
        while start < candidates.count {
            let batch = Array(candidates[start..<min(start + StorageGC.batchSize, candidates.count)])
            start += batch.count
            let result = try await write("sweep unreferenced artifacts") { db in
                try StorageGC.sweep(db, batch, active: active, remove: remove)
            }
            removed += result.removed
            kept += result.keptOnRecheck
            failures += result.failures
        }
        return StorageSweepOutcome(removed: removed, keptOnRecheck: kept, failures: failures)
    }
}

/// SQL of the backup tables (schema 5).
enum BackupRows {
    static func milliseconds(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }

    static func settings(_ db: Database) throws -> BackupSettings {
        guard let row = try Row.fetchOne(
            db,
            sql: """
                SELECT destination_bookmark, destination_display, trigger_mode, overdue_after_hours, keep_daily, keep_weekly, keep_monthly
                FROM backup_settings WHERE singleton = 1
                """
        ) else { throw PhotoError(.integrityFailure, safeDiagnostic: "backup_settings row is missing") }
        let bookmark: DatabaseValue = row["destination_bookmark"]
        var bookmarkData: Data?
        if case .blob(let data) = bookmark.storage { bookmarkData = data }
        guard let mode = BackupTriggerMode(rawValue: row["trigger_mode"]) else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "unknown backup trigger mode")
        }
        do {
            return try BackupSettings(
                destinationBookmark: bookmarkData, destinationDisplay: row["destination_display"], triggerMode: mode,
                overdueAfterHours: row["overdue_after_hours"],
                retention: try BackupRetentionPolicy(keepDaily: row["keep_daily"], keepWeekly: row["keep_weekly"], keepMonthly: row["keep_monthly"])
            )
        } catch {
            throw PhotoError(.integrityFailure, safeDiagnostic: "stored backup settings are out of range")
        }
    }

    /// One `backup.configure` command; the intent names the folder and a hash of the bookmark,
    /// never the bookmark bytes (they embed a path).
    static func saveSettings(_ db: Database, _ settings: BackupSettings, commandID: CommandID) throws {
        struct Intent: Encodable {
            let action: String
            let bookmarkSHA256: String?
            let destination: String?
            let keepDaily: Int
            let keepMonthly: Int
            let keepWeekly: Int
            let overdueAfterHours: Int
            let triggerMode: String
        }
        let bookmarkHash = settings.destinationBookmark.map { StorageGC.sha256Hex($0) }
        let intent = try CanonicalJSON.encode(Intent(
            action: "backup.configure", bookmarkSHA256: bookmarkHash, destination: settings.destinationDisplay,
            keepDaily: settings.retention.keepDaily, keepMonthly: settings.retention.keepMonthly, keepWeekly: settings.retention.keepWeekly,
            overdueAfterHours: settings.overdueAfterHours, triggerMode: settings.triggerMode.rawValue
        ))
        if try CommandLedger.replay(db, id: commandID, kind: "backup.configure", intent: intent) != nil { return }
        _ = try CommandLedger.insert(db, id: commandID, kind: "backup.configure", intent: intent) { sequence in
            try CanonicalJSON.encode(["sequence": sequence.rawValue])
        }
        try db.execute(
            sql: """
                UPDATE backup_settings SET destination_bookmark = ?, destination_display = ?, trigger_mode = ?, overdue_after_hours = ?,
                 keep_daily = ?, keep_weekly = ?, keep_monthly = ? WHERE singleton = 1
                """,
            arguments: [
                settings.destinationBookmark, settings.destinationDisplay, settings.triggerMode.rawValue, settings.overdueAfterHours,
                settings.retention.keepDaily, settings.retention.keepWeekly, settings.retention.keepMonthly,
            ]
        )
        guard db.changesCount == 1 else { throw PhotoError(.integrityFailure, safeDiagnostic: "backup_settings row is missing") }
    }

    static let runColumns = """
        backup_id, source_catalog_id, source_sequence, source_schema_version, reason, state, set_name, destination_display,
        database_bytes, database_sha256, manifest_sha256, artifact_count, artifact_bytes, error_code, started_at_ms, finished_at_ms
        """

    static func record(_ row: Row) throws -> BackupRunRecord {
        guard let reason = BackupReason(rawValue: row["reason"]), let state = BackupRunState(rawValue: row["state"]) else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "unknown backup reason or state")
        }
        let finished: Int64? = row["finished_at_ms"]
        return BackupRunRecord(
            backupID: try StoredValues.entityID(row["backup_id"], column: "backup_id"),
            sourceCatalogID: try StoredValues.entityID(row["source_catalog_id"], column: "source_catalog_id"),
            sourceSequence: try StoredValues.integer(row["source_sequence"], column: "source_sequence"),
            sourceSchemaVersion: try StoredValues.integer(row["source_schema_version"], column: "source_schema_version"),
            reason: reason, state: state, setName: row["set_name"], destinationDisplay: row["destination_display"],
            databaseBytes: row["database_bytes"], databaseSHA256: try StoredValues.optionalDigest(row["database_sha256"], column: "database_sha256"),
            manifestSHA256: try StoredValues.optionalDigest(row["manifest_sha256"], column: "manifest_sha256"),
            artifactCount: row["artifact_count"], artifactBytes: row["artifact_bytes"], errorCode: row["error_code"],
            startedAt: Date(timeIntervalSince1970: Double(try StoredValues.integer(row["started_at_ms"], column: "started_at_ms")) / 1000),
            finishedAt: finished.map { Date(timeIntervalSince1970: Double($0) / 1000) }
        )
    }

    static func runs(_ db: Database, catalog: CatalogID, limit: Int) throws -> [BackupRunRecord] {
        try Row.fetchAll(
            db,
            sql: "SELECT \(runColumns) FROM backup_manifests WHERE source_catalog_id = ? ORDER BY started_at_ms DESC, backup_id LIMIT ?",
            arguments: [StoredValues.blob(catalog), max(0, limit)]
        ).map(record)
    }

    static func newestComplete(_ db: Database, catalog: CatalogID) throws -> BackupRunRecord? {
        try Row.fetchOne(
            db,
            sql: """
                SELECT \(runColumns) FROM backup_manifests WHERE source_catalog_id = ? AND state = 'complete'
                ORDER BY source_sequence DESC, finished_at_ms DESC LIMIT 1
                """,
            arguments: [StoredValues.blob(catalog)]
        ).map(record)
    }

    static func running(_ db: Database, catalog: CatalogID) throws -> BackupRunRecord? {
        try Row.fetchOne(
            db, sql: "SELECT \(runColumns) FROM backup_manifests WHERE source_catalog_id = ? AND state = 'running'",
            arguments: [StoredValues.blob(catalog)]
        ).map(record)
    }

    static func insertRunning(_ db: Database, _ start: BackupStart, catalog: CatalogID, sequence: Int64, schema: Int64) throws {
        try db.execute(
            sql: """
                INSERT INTO backup_manifests(backup_id, source_catalog_id, source_sequence, source_schema_version, reason, state, set_name,
                 destination_display, started_at_ms) VALUES(?, ?, ?, ?, ?, 'running', ?, ?, ?)
                """,
            arguments: [
                StoredValues.blob(start.backupID), StoredValues.blob(catalog), sequence, schema, start.reason.rawValue,
                start.setName.rawValue, start.destinationDisplay, milliseconds(start.startedAt),
            ]
        )
    }

    /// Every `artifacts` row, sorted by hash.
    static func artifactRows(_ db: Database) throws -> [BackupArtifactRow] {
        try Row.fetchAll(db, sql: "SELECT artifact_hash, byte_length, format_id, format_version FROM artifacts ORDER BY artifact_hash").map { row in
            let version = try StoredValues.integer(row["format_version"], column: "format_version")
            guard (0...Int64(UInt32.max)).contains(version) else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "artifact format_version out of range")
            }
            return BackupArtifactRow(
                hash: try StoredValues.digest(row["artifact_hash"], column: "artifact_hash"),
                byteLength: try StoredValues.integer(row["byte_length"], column: "byte_length"),
                formatID: row["format_id"], formatVersion: UInt32(version)
            )
        }.sorted()
    }

    /// A verified pre-migration set recorded after a migration reached schema 5 (a `complete`
    /// row of this catalog's chain) together with the `migrated` event.
    static func recordMigration(_ db: Database, catalog: CatalogID, from: Int64, to: Int64, backup: PreMigrationRecord) throws {
        try db.execute(
            sql: """
                INSERT INTO backup_manifests(backup_id, source_catalog_id, source_sequence, source_schema_version, reason, state, set_name,
                 destination_display, database_bytes, database_sha256, manifest_sha256, artifact_count, artifact_bytes, started_at_ms,
                 finished_at_ms) VALUES(?, ?, ?, ?, 'preMigration', 'complete', ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                StoredValues.blob(backup.backupID), StoredValues.blob(catalog), backup.sourceSequence, backup.sourceSchemaVersion,
                backup.setName.rawValue, backup.destinationDisplay, backup.databaseBytes, StoredValues.blob(backup.databaseSHA256),
                StoredValues.blob(backup.manifestSHA256), backup.artifactCount, backup.artifactBytes, milliseconds(backup.startedAt),
                milliseconds(backup.finishedAt),
            ]
        )
        try db.execute(
            sql: """
                INSERT INTO catalog_events(event_id, kind, from_schema, to_schema, source_catalog_id, backup_id, source_sequence, recorded_at_ms)
                VALUES(?, 'migrated', ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                StoredValues.blob(CatalogEventID()), from, to, StoredValues.blob(catalog), StoredValues.blob(backup.backupID),
                backup.sourceSequence, milliseconds(backup.finishedAt),
            ]
        )
    }
}
