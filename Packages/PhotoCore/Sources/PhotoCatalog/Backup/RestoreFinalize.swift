import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import PhotoParsers

/// Package-level database operations of S05b (brief sections 3 and 4): the read-only
/// inspection, the pre-migration snapshot, the verified-backup migration, the inspection of a
/// backup set's database and the finalization of a restored copy. None needs an open session;
/// the migration and the restore run under the caller's held writer lease.
public struct GRDBCatalogMaintenance: CatalogMaintenance {
    let schema: CatalogSchema
    let barriers: (any FaultBarrierHook)?

    /// `barriers`: the pause-only MG1 barrier inside the v5 step (UI-test launches only).
    public init(barriers: (any FaultBarrierHook)? = nil) {
        schema = CatalogSchema.production(barriers: barriers)
        self.barriers = barriers
    }

    #if DEBUG
    /// Test-only: another migration list (an injected v5 failure).
    init(schema: CatalogSchema) {
        self.schema = schema
        barriers = nil
    }
    #endif

    public func inspect(_ paths: CatalogPackagePaths) async throws -> CatalogInspectionFacts {
        let inspection = try GRDBCatalogStoreFactory.inspectReadOnly(paths, schema: schema)
        let state: CatalogInspectionFacts.State = switch inspection.state {
        case .current: .current
        case .pendingMigration: .pendingMigration
        case .newer(let readable): .newer(readable: readable)
        }
        return CatalogInspectionFacts(
            catalogID: inspection.catalogID, schemaVersion: inspection.schemaVersion, minimumReader: inspection.minimumReader,
            minimumWriter: inspection.minimumWriter, committedSequence: inspection.committedSequence, state: state,
            currentVersion: Int64(schema.newest.version.rawValue)
        )
    }

    public func copyReadOnlySnapshot(
        of paths: CatalogPackagePaths, into databaseURL: URL, pagesPerStep: Int32,
        shouldContinue: @escaping @Sendable (BackupCopyProgress) -> Bool, atFirstStep: @escaping @Sendable () -> Void
    ) async throws -> SnapshotCopyResult {
        let schema = self.schema
        let path = databaseURL.path(percentEncoded: false)
        return try await Self.onDedicatedThread {
            do {
                let queue = try DatabaseQueue(
                    path: paths.databaseURL.path(percentEncoded: false), configuration: CatalogConnectionSettings.configuration(readonly: true)
                )
                defer { try? queue.close() }
                return try queue.read { db -> SnapshotCopyResult in
                    let inspection = try schema.inspect(db)
                    let facts = try SnapshotCopy.sequenceFacts(db)
                    let pages = try SnapshotCopy.copy(
                        from: db, toPath: path, pagesPerStep: pagesPerStep, shouldContinue: shouldContinue, atFirstStep: atFirstStep
                    )
                    return SnapshotCopyResult(
                        catalogID: inspection.catalogID, sourceSequence: facts.committedSequence, schemaVersion: facts.schemaVersion,
                        minimumReader: facts.minimumReader, minimumWriter: facts.minimumWriter, pinnedArtifacts: 0, pages: pages
                    )
                }
            } catch is SnapshotCopy.Stopped {
                throw PhotoError(.cancelled, safeDiagnostic: "backup cancelled during the database copy")
            } catch {
                throw SQLiteErrorMapping.map(error, operation: "copy catalog database (pre-migration)")
            }
        }
    }

    public func migrate(_ paths: CatalogPackagePaths, lease: any CatalogWriterLease, backup: PreMigrationRecord) async throws
        -> CatalogMigrationResult {
        guard lease.isHeld, paths.isSamePackage(as: lease.packageURL) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "a migration requires this catalog's writer lock")
        }
        let schema = self.schema
        let before = try GRDBCatalogStoreFactory.inspectReadOnly(paths, schema: schema)
        guard before.state == .pendingMigration else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the catalog does not need a migration (schema \(before.schemaVersion))")
        }
        guard backup.sourceSequence == before.committedSequence.rawValue, backup.sourceSchemaVersion == before.schemaVersion else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "the pre-migration backup does not hold the catalog's current state")
        }
        return try await Self.onDedicatedThread {
            let pool: DatabasePool
            do {
                pool = try DatabasePool(
                    path: paths.databaseURL.path(percentEncoded: false), configuration: CatalogConnectionSettings.configuration(readonly: false)
                )
            } catch {
                throw SQLiteErrorMapping.map(error, operation: "open catalog for migration")
            }
            do {
                try pool.writeWithoutTransaction { db in try CatalogConnectionSettings.reassertWriterDurability(db) }
                // GRDB runs each registered version in its own immediate transaction (C-5); a
                // failed step rolls back to the previous version, which stays pendingMigration.
                try schema.makeMigrator(bootstrap: nil).migrate(pool)
                let after = try pool.read { db in try schema.inspect(db) }
                if after.schemaVersion >= 5 {
                    try pool.write { db in
                        try BackupRows.recordMigration(db, catalog: before.catalogID, from: before.schemaVersion, to: after.schemaVersion, backup: backup)
                    }
                }
                let checkpoint = try pool.writeWithoutTransaction { db in try db.checkpoint(.truncate) }
                guard checkpoint.walFrameCount == checkpoint.checkpointedFrameCount else {
                    throw PhotoError(.resourceUnavailable, retryability: .transient, safeDiagnostic: "WAL checkpoint after migration incomplete")
                }
                try pool.close()
                return CatalogMigrationResult(fromVersion: before.schemaVersion, toVersion: after.schemaVersion)
            } catch {
                try? pool.close()
                throw GRDBCatalogStoreFactory.reclassifyIfVolumeFull(SQLiteErrorMapping.map(error, operation: "migrate catalog"), paths)
            }
        }
    }

    public func inspectBackupDatabase(at url: URL) async throws -> BackupDatabaseFacts {
        let schema = self.schema
        return try await Self.onDedicatedThread {
            do {
                return try SnapshotCopy.inspectBackup(at: url, schema: schema)
            } catch {
                let mapped = SQLiteErrorMapping.map(error, operation: "inspect backup database")
                // A backup whose database is unreadable or inconsistent is an integrity failure of
                // that set (never "missing"); a newer schema keeps its own refusal.
                if mapped.code == .unsupportedFormat { throw mapped }
                throw PhotoError(.integrityFailure, safeDiagnostic: mapped.safeDiagnostic)
            }
        }
    }

    public func finalizeRestoredDatabase(at url: URL, _ finalization: RestoreFinalization) async throws -> RestoreFinalizationResult {
        try await Self.onDedicatedThread {
            // Review F4: before the copy is opened writable, a hardened read-only open checks that its
            // schema is one this build creates, so no unknown trigger or view exists that could act on
            // the checks and updates below.
            do {
                var guardConfiguration = Configuration()
                guardConfiguration.readonly = true
                guardConfiguration.label = "TruongRoom.restoreGuard"
                BackupSchemaGuard.harden(&guardConfiguration)
                let reader = try DatabaseQueue(path: url.path(percentEncoded: false), configuration: guardConfiguration)
                defer { try? reader.close() }
                _ = try reader.read { db in try BackupSchemaGuard.requireKnownSchema(db) }
            } catch let error as PhotoError {
                throw error
            } catch {
                throw SQLiteErrorMapping.map(error, operation: "check restored database")
            }
            var configuration = Configuration()
            configuration.foreignKeysEnabled = true
            configuration.label = "TruongRoom.restoreFinalize"
            BackupSchemaGuard.harden(&configuration)
            configuration.prepareDatabase { db in
                try db.execute(sql: "PRAGMA synchronous = FULL; PRAGMA fullfsync = ON; PRAGMA checkpoint_fullfsync = ON;")
            }
            let queue: DatabaseQueue
            do {
                queue = try DatabaseQueue(path: url.path(percentEncoded: false), configuration: configuration)
            } catch {
                throw SQLiteErrorMapping.map(error, operation: "open restored database")
            }
            let result: RestoreFinalizationResult
            do {
                // SQLite checks CHECK and NOT NULL constraints in integrity_check only on a read-write
                // connection (measured: a read-only open reports "ok" for a 2 MiB value that breaks a
                // CHECK); this private copy's schema is already known to be ours, so no trigger exists
                // that this check could fire, and nothing has been written yet.
                try queue.writeWithoutTransaction { db in
                    guard try String.fetchAll(db, sql: "PRAGMA integrity_check") == ["ok"] else {
                        throw PhotoError(.integrityFailure, safeDiagnostic: "the restored database fails integrity_check (a value breaks a constraint)")
                    }
                }
                result = try queue.write { db -> RestoreFinalizationResult in
                    let schemaVersion = try SnapshotCopy.sequenceFacts(db).schemaVersion
                    try db.execute(
                        sql: "UPDATE catalog_info SET catalog_id = ? WHERE singleton = 1", arguments: [StoredValues.blob(finalization.newCatalogID)]
                    )
                    guard db.changesCount == 1 else { throw PhotoError(.integrityFailure, safeDiagnostic: "catalog_info row is missing") }
                    guard schemaVersion >= 5 else {
                        return RestoreFinalizationResult(schemaVersion: schemaVersion, abandonedRuns: 0, lineageRecorded: false)
                    }
                    let running = try DatabaseValue.fetchAll(db, sql: "SELECT backup_id FROM backup_manifests WHERE state = 'running'")
                    for id in running {
                        try db.execute(sql: "DELETE FROM backup_artifacts WHERE backup_id = ?", arguments: [id])
                    }
                    try db.execute(
                        sql: "UPDATE backup_manifests SET state = 'abandoned', finished_at_ms = ? WHERE state = 'running'",
                        arguments: [BackupRows.milliseconds(finalization.recordedAt)]
                    )
                    try db.execute(
                        sql: """
                            INSERT INTO catalog_events(event_id, kind, from_schema, to_schema, source_catalog_id, backup_id, source_sequence,
                             recorded_at_ms) VALUES(?, 'restored', ?, ?, ?, ?, ?, ?)
                            """,
                        arguments: [
                            StoredValues.blob(CatalogEventID(uuid: finalization.restoreID.uuid)), schemaVersion, schemaVersion,
                            StoredValues.blob(finalization.sourceCatalogID), StoredValues.blob(finalization.sourceBackupID),
                            finalization.sourceSequence, BackupRows.milliseconds(finalization.recordedAt),
                        ]
                    )
                    return RestoreFinalizationResult(schemaVersion: schemaVersion, abandonedRuns: running.count, lineageRecorded: true)
                }
                try queue.writeWithoutTransaction { db in
                    guard try String.fetchAll(db, sql: "PRAGMA integrity_check") == ["ok"] else {
                        throw PhotoError(.integrityFailure, safeDiagnostic: "the restored database fails integrity_check")
                    }
                    guard try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty else {
                        throw PhotoError(.integrityFailure, safeDiagnostic: "the restored database fails foreign_key_check")
                    }
                    let mode = try String.fetchOne(db, sql: "PRAGMA journal_mode = WAL")?.lowercased()
                    guard mode == "wal" else { throw PhotoError(.databaseFailure, safeDiagnostic: "the restored database could not use WAL") }
                    _ = try db.checkpoint(.truncate)
                }
                try queue.close()
            } catch {
                try? queue.close()
                throw SQLiteErrorMapping.map(error, operation: "finalize restored database")
            }
            return result
        }
    }

    public func settleInstalledDatabase(at url: URL) async throws {
        try await Self.onDedicatedThread {
            // A closed catalog keeps its `-wal`/`-shm` pair (the pool's close leaves them); without
            // it a read-only open fails with SQLITE_CANTOPEN (observed in the S05b DurabilityHost
            // I1 run: the restored file was installed with neither).
            do {
                let pool = try DatabasePool(
                    path: url.path(percentEncoded: false), configuration: CatalogConnectionSettings.configuration(readonly: false)
                )
                do {
                    let checkpoint = try pool.writeWithoutTransaction { db in try db.checkpoint(.truncate) }
                    guard checkpoint.walFrameCount == checkpoint.checkpointedFrameCount else {
                        throw PhotoError(.resourceUnavailable, retryability: .transient, safeDiagnostic: "WAL checkpoint after restore incomplete")
                    }
                    try pool.close()
                } catch {
                    try? pool.close()
                    throw error
                }
            } catch {
                throw SQLiteErrorMapping.map(error, operation: "settle restored database")
            }
        }
    }

    /// Runs blocking GRDB work on its own thread, never on the cooperative pool.
    static func onDedicatedThread<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try body() })
            }
        }
    }
}

extension GRDBCatalogStoreFactory {
    /// The read-only inspection used by the factory's open path, for package-level callers.
    static func inspectReadOnly(_ paths: CatalogPackagePaths, schema: CatalogSchema) throws -> CatalogSchema.Inspection {
        try mappingDatabaseErrors("inspect catalog") {
            let queue = try DatabaseQueue(
                path: paths.databaseURL.path(percentEncoded: false), configuration: CatalogConnectionSettings.configuration(readonly: true)
            )
            defer { try? queue.close() }
            return try queue.read { db in try schema.inspect(db) }
        }
    }
}

/// The strict `backup-manifest.json` codec (PhotoParsers) behind the PhotoContracts protocol,
/// like ``StrictRecipeCodec``: a rejected manifest is `integrityFailure` (malformed, limits,
/// inconsistent) or `unsupportedFormat` (another format or a newer version).
public struct StrictBackupManifestCodec: BackupManifestCodec {
    public init() {}

    public func encode(_ manifest: BackupManifestRecord) throws -> Data {
        let parsed = ParsedBackupManifest(
            backupID: manifest.backupID.description, sourceCatalogID: manifest.sourceCatalogID.description,
            sourceCatalogName: manifest.sourceCatalogName, sourceSchemaVersion: manifest.sourceSchemaVersion,
            sourceMinReader: manifest.sourceMinReader, sourceMinWriter: manifest.sourceMinWriter,
            sourceCommittedSequence: manifest.sourceCommittedSequence, reason: manifest.reason.rawValue,
            createdAtUTC: CivilTime(secondsSince1970: manifest.createdAtSeconds).iso8601, appVersion: manifest.appVersion,
            appBuild: manifest.appBuild, databaseByteLength: manifest.databaseByteLength, databaseSHA256: manifest.databaseSHA256.hex,
            artifactCount: manifest.artifactCount, artifactTotalBytes: manifest.artifactTotalBytes,
            artifactListSHA256: manifest.artifactListSHA256.hex, artifactsLinked: manifest.artifactsLinked,
            artifactsCopied: manifest.artifactsCopied,
            volume: ParsedBackupVolume(
                format: manifest.volume.format, exclusiveRename: manifest.volume.exclusiveRename, fullFsync: manifest.volume.fullFsync,
                hardLinks: manifest.volume.hardLinks, journaled: manifest.volume.journaled, lockedFileModes: manifest.volume.lockedFileModes
            )
        )
        let bytes = BackupManifestWriter.encode(parsed)
        // The writer's output must parse back to the same value (never write what restore rejects).
        guard (try? BackupManifestParser.parse(bytes)) == parsed else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the backup manifest does not round-trip (a field is out of range)")
        }
        return Data(bytes)
    }

    public func decode(_ bytes: Data) throws -> BackupManifestRecord {
        let parsed: ParsedBackupManifest
        do {
            parsed = try BackupManifestParser.parse([UInt8](bytes))
        } catch {
            // `parse` throws only ParseFailure (typed throws).
            switch error.kind {
            case .unsupported: throw PhotoError(.unsupportedFormat, safeDiagnostic: "backup manifest rejected: \(error)")
            default: throw PhotoError(.integrityFailure, safeDiagnostic: "backup manifest rejected: \(error)")
            }
        }
        guard let reason = BackupReason(rawValue: parsed.reason),
              let created = Self.seconds(parsed.createdAtUTC)
        else { throw PhotoError(.integrityFailure, safeDiagnostic: "backup manifest rejected: reason or time") }
        do {
            return BackupManifestRecord(
                backupID: try BackupID(string: parsed.backupID), sourceCatalogID: try CatalogID(string: parsed.sourceCatalogID),
                sourceCatalogName: parsed.sourceCatalogName, sourceSchemaVersion: parsed.sourceSchemaVersion,
                sourceMinReader: parsed.sourceMinReader, sourceMinWriter: parsed.sourceMinWriter,
                sourceCommittedSequence: parsed.sourceCommittedSequence, reason: reason, createdAtSeconds: created,
                appVersion: parsed.appVersion, appBuild: parsed.appBuild, databaseByteLength: parsed.databaseByteLength,
                databaseSHA256: try SHA256Digest(hex: parsed.databaseSHA256), artifactCount: parsed.artifactCount,
                artifactTotalBytes: parsed.artifactTotalBytes, artifactListSHA256: try SHA256Digest(hex: parsed.artifactListSHA256),
                artifactsLinked: parsed.artifactsLinked, artifactsCopied: parsed.artifactsCopied,
                volume: BackupVolumeCapabilities(
                    format: parsed.volume.format, exclusiveRename: parsed.volume.exclusiveRename, hardLinks: parsed.volume.hardLinks,
                    lockedFileModes: parsed.volume.lockedFileModes, fullFsync: parsed.volume.fullFsync, journaled: parsed.volume.journaled
                )
            )
        } catch {
            throw PhotoError(.integrityFailure, safeDiagnostic: "backup manifest rejected: identifiers")
        }
    }

    static func seconds(_ text: String) -> Int64? {
        let b = Array(text.utf8)
        guard b.count == 20 else { return nil }
        func number(_ range: Range<Int>) -> Int {
            range.reduce(0) { $0 * 10 + Int(b[$1]) - 48 }
        }
        return CivilTime(
            year: number(0..<4), month: number(5..<7), day: number(8..<10), hour: number(11..<13), minute: number(14..<16),
            second: number(17..<19)
        )?.secondsSince1970
    }
}
