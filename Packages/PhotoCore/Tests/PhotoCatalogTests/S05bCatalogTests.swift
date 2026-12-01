import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// S05b catalog-side tests (brief sections 2–6 and 8.1): T1 migration v5 and the migrators from
/// every older fixture on copies; the verified-backup migration through ``GRDBCatalogMaintenance``;
/// T2 constraints and triggers of the backup tables; T8 snapshot consistency of the pinned copy
/// under concurrent commits; the pre-migration copy, the backup database inspection, restore
/// finalization, settings commands and the storage-GC mark and re-checked sweep.
@Suite("S05b catalog: migration v5, pins, snapshot copy, restore finalize, storage GC", .serialized)
struct S05bCatalogTests {
    // MARK: Helpers

    static func manifest(_ paths: CatalogPackagePaths, id: String = "00112233-4455-6677-8899-aabbccddeeff") throws {
        try JSONSerialization.data(withJSONObject: ["catalogID": id, "format": "app.truongroom.catalog", "layoutVersion": 1])
            .write(to: paths.manifestURL)
    }

    static func digest(_ seed: Int) throws -> SHA256Digest {
        try SHA256Digest(bytes: (0..<32).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ seed &* 13 &+ 1) })
    }

    @discardableResult
    static func insertArtifacts(_ store: GRDBCatalogStore, _ seeds: Range<Int>) async throws -> [SHA256Digest] {
        let hashes = try seeds.map { try digest($0) }
        try await store.pool.write { db in
            for hash in hashes {
                try db.execute(sql: "INSERT INTO artifacts VALUES(?, 10, 'test.f32', 1, 0)", arguments: [Data(hash.bytes)])
            }
        }
        return hashes
    }

    static func start(_ id: BackupID = BackupID(), reason: BackupReason = .manual) -> BackupStart {
        BackupStart(backupID: id, reason: reason, setName: BackupSetName(createdAt: Date(), backupID: id), destinationDisplay: "Test Disk",
                    startedAt: Date())
    }

    static func emptyFile(_ url: URL) throws {
        #expect(FileManager.default.createFile(atPath: url.path(percentEncoded: false), contents: nil))
    }

    static func rowCounts(_ queue: some DatabaseReader, _ tables: [String]) throws -> [String: Int] {
        try queue.read { db in
            var counts: [String: Int] = [:]
            for table in tables { counts[table] = try Int.fetchOne(db, sql: "SELECT count(*) FROM \(table)") ?? -1 }
            return counts
        }
    }

    static func header(_ url: URL) throws -> [UInt8] {
        let data = try Data(contentsOf: url)
        return [data[18], data[19]]
    }

    // MARK: T1 migration v5

    @Test("T1: the migrator brings v1, v2, v3 and v4 fixtures to the current schema (v7) on copies; every row kept; golden v7; v5 defaults present",
          arguments: [("v1-populated.sql", 1), ("v2-populated.sql", 2), ("v3-populated.sql", 3), ("v4-populated.sql", 4)])
    func migratesEveryFixture(fixture: String, version: Int) async throws {
        let workspace = try TestWorkspace("s05b-t1-\(version)")
        defer { workspace.remove() }
        let (paths, _) = try workspace.makePackage("V\(version)")
        try loadFixture(fixture, into: paths)
        let queue = try DatabaseQueue(path: paths.databaseURL.path(percentEncoded: false))
        let tables = try await queue.read { db in
            try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT IN ('catalog_info', 'grdb_migrations')")
        }
        let before = try Self.rowCounts(queue, tables)
        let committed = try await queue.read { db in try Int64.fetchOne(db, sql: "SELECT committed_sequence FROM catalog_info") ?? -1 }
        try CatalogSchema.production.makeMigrator(bootstrap: nil).migrate(queue)
        let after = try Self.rowCounts(queue, tables)
        let facts = try await queue.read { db -> ([Int64], [String], String, Int, Int64) in
            let info = try Row.fetchOne(db, sql: "SELECT schema_version, min_reader, min_writer FROM catalog_info")!
            let applied = try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier")
            let settings = try Int.fetchOne(db, sql: "SELECT count(*) FROM backup_settings WHERE keep_daily = 7 AND keep_weekly = 4 AND keep_monthly = 3 "
                                                     + "AND overdue_after_hours = 24 AND trigger_mode = 'overdueIdle'") ?? -1
            let sequence = try Int64.fetchOne(db, sql: "SELECT committed_sequence FROM catalog_info") ?? -1
            return ([info[0], info[1], info[2]], applied, try SchemaSnapshot.render(db), settings, sequence)
        }
        try queue.close()
        #expect(after == before, "every v\(version) row is intact")
        #expect(facts.0 == CurrentSchema.versionRecord && facts.1 == CurrentSchema.identifiers)
        #expect(facts.2 == (try String(contentsOf: fixturesFolder.appending(path: CurrentSchema.goldenName), encoding: .utf8)))
        #expect(facts.3 == 1, "one default backup_settings row")
        #expect(facts.4 == committed, "a migration commits no command")
    }

    @Test("T1: an injected failure inside the v5 step leaves the v4 catalog intact (schema 4, no v5 tables)")
    func failedV5LeavesV4() async throws {
        let workspace = try TestWorkspace("s05b-t1-fail")
        defer { workspace.remove() }
        let (paths, _) = try workspace.makePackage("Fail")
        try loadFixture("v4-populated.sql", into: paths)
        let queue = try DatabaseQueue(path: paths.databaseURL.path(percentEncoded: false))
        struct InjectedFailure: Error {}
        let failing = CatalogSchema(migrations: [
            CatalogSchema.v1Migration(), CatalogSchema.v2Migration(), CatalogSchema.v3Migration(), CatalogSchema.v4Migration(),
            CatalogSchema.v5Migration(failureInjection: { _ in throw InjectedFailure() }),
        ])
        #expect(throws: (any Error).self) { try failing.makeMigrator(bootstrap: nil).migrate(queue) }
        let state = try await queue.read { db -> (Int64, [String], Int) in
            (try Int64.fetchOne(db, sql: "SELECT schema_version FROM catalog_info") ?? -1,
             try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier"),
             try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master WHERE name LIKE 'backup_%' OR name = 'catalog_events'") ?? -1)
        }
        try queue.close()
        #expect(state.0 == 4 && state.1 == ["v1", "v2", "v3", "v4"] && state.2 == 0)
    }

    @Test("T1: the verified-backup migration (maintenance) reaches v5, records the migrated event and the complete preMigration run; verifier passes")
    func maintenanceMigration() async throws {
        let workspace = try TestWorkspace("s05b-maintenance-migrate")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage("V4 Populated")
        try loadFixture("v4-populated.sql", into: paths)
        try Self.manifest(paths)
        let maintenance = GRDBCatalogMaintenance()
        let facts = try await maintenance.inspect(paths)
        #expect(facts.state == .pendingMigration && facts.schemaVersion == 4 && facts.currentVersion == Int64(CurrentSchema.version) && facts.committedSequence.rawValue == 9)
        let backupID = BackupID()
        let record = PreMigrationRecord(
            backupID: backupID, setName: BackupSetName(createdAt: Date(), backupID: backupID), destinationDisplay: "Backup Disk",
            sourceSequence: 9, sourceSchemaVersion: 4, databaseBytes: 4096, databaseSHA256: try Self.digest(1), manifestSHA256: try Self.digest(2),
            artifactCount: 0, artifactBytes: 0, startedAt: Date(timeIntervalSince1970: 1_759_300_000), finishedAt: Date(timeIntervalSince1970: 1_759_300_010)
        )
        // A record of another state is refused before anything changes.
        let before = try databaseHashes(paths)
        let wrong = PreMigrationRecord(
            backupID: backupID, setName: record.setName, destinationDisplay: "Backup Disk", sourceSequence: 8, sourceSchemaVersion: 4,
            databaseBytes: 4096, databaseSHA256: try Self.digest(1), manifestSHA256: try Self.digest(2), artifactCount: 0, artifactBytes: 0,
            startedAt: record.startedAt, finishedAt: record.finishedAt
        )
        let refused = await caughtPhotoErrorAsync { _ = try await maintenance.migrate(paths, lease: lease, backup: wrong) }
        #expect(refused?.code == .integrityFailure)
        #expect(try databaseHashes(paths)["catalog.sqlite"] == before["catalog.sqlite"])

        let result = try await maintenance.migrate(paths, lease: lease, backup: record)
        #expect(result.fromVersion == 4 && result.toVersion == Int64(CurrentSchema.version))
        let rows = try independentQuery(
            paths.databaseURL, "SELECT kind, from_schema, to_schema, hex(backup_id), source_sequence FROM catalog_events"
        )
        #expect(rows.rows == [["migrated", "4", String(CurrentSchema.version), backupID.networkOrderBytes.map { String(format: "%02X", $0) }.joined(), "9"]])
        let run = try independentQuery(paths.databaseURL, "SELECT reason, state, source_sequence, source_schema_version FROM backup_manifests")
        #expect(run.rows == [["preMigration", "complete", "9", "4"]])
        let walPath = paths.databaseURL.path(percentEncoded: false) + "-wal"
        let walBytes = FileManager.default.fileExists(atPath: walPath)
            ? (try FileManager.default.attributesOfItem(atPath: walPath)[.size] as? Int) ?? -1 : 0
        #expect(walBytes == 0, "checkpointed and closed")
        let verification = try S05.verify(paths, extra: CurrentSchema.verifierArguments)
        #expect(verification.passed, "verifier: \(verification.failed) \(verification.output.prefix(800))")
        // Writable now opens, and the next migrate is refused (nothing pending).
        let store = try await GRDBCatalogStoreFactory().openCatalog(in: paths, request: .writable, lease: lease)
        #expect(store.summary.schemaVersion.rawValue == CurrentSchema.version)
        let history = try await (store as! GRDBCatalogStore).backupRuns(limit: 10)
        #expect(history.map(\.reason) == [.preMigration] && history.first?.state == .complete)
        // The migrated catalog shows its grid, keeps the generic S05a undo entry, and the storage
        // cleanup touches no catalog rows: batches/batch_items are permanent (v4 triggers), so the
        // GC only ever removes unreferenced artifact files.
        let migrated = try #require(store as? GRDBCatalogStore)
        #expect(migrated.librarySupport == .supported)
        let undo = try independentQuery(paths.databaseURL, "SELECT stack, position, entry_kind FROM library_undo_entries")
        #expect(undo.rows == [["undo", "0", "batch"]])
        let permanentBefore = try independentQuery(paths.databaseURL, "SELECT (SELECT count(*) FROM batches), (SELECT count(*) FROM batch_items)")
        let mark = try await migrated.storageMark()
        let sweep = try await migrated.sweepUnreferenced(Array(mark.registered.keys), active: []) { _ in Issue.record("a registered artifact was removed"); return true }
        #expect(sweep.removed.isEmpty && sweep.keptOnRecheck.count == mark.registered.count)
        #expect(try independentQuery(paths.databaseURL, "SELECT (SELECT count(*) FROM batches), (SELECT count(*) FROM batch_items)").rows
            == permanentBefore.rows && permanentBefore.rows == [["1", "1"]])
        try await store.close()
        #expect(await caughtPhotoErrorAsync { _ = try await maintenance.migrate(paths, lease: lease, backup: record) }?.code == .invalidInput)
    }

    @Test("T1: a future schema is refused for migration and for backup inspection")
    func futureRefused() async throws {
        let workspace = try TestWorkspace("s05b-future")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage("Future")
        try loadFixture("future-schema.sql", into: paths)
        let maintenance = GRDBCatalogMaintenance()
        let facts = try await maintenance.inspect(paths)
        #expect(facts.state == .newer(readable: true))
        let backupID = BackupID()
        let record = PreMigrationRecord(
            backupID: backupID, setName: BackupSetName(createdAt: Date(), backupID: backupID), destinationDisplay: "D", sourceSequence: 0,
            sourceSchemaVersion: 999, databaseBytes: 1, databaseSHA256: try Self.digest(1), manifestSHA256: try Self.digest(2), artifactCount: 0,
            artifactBytes: 0, startedAt: Date(), finishedAt: Date()
        )
        #expect(await caughtPhotoErrorAsync { _ = try await maintenance.migrate(paths, lease: lease, backup: record) }?.code == .invalidInput)
        let inspected = await caughtPhotoErrorAsync { _ = try await maintenance.inspectBackupDatabase(at: paths.databaseURL) }
        #expect(inspected?.code == .unsupportedFormat)
    }

    @Test("Library support tracks the writer level: a new v5 catalog and a migrated v4 catalog show their grid; v1 needs migration; newer is unsupported")
    func librarySupportTracksWriterLevel() async throws {
        #expect(GRDBCatalogStore.librarySupport(schemaVersion: 1) == .needsMigration)
        for version in Int64(2)...CatalogSchema.supportedWriterLevel {
            #expect(GRDBCatalogStore.librarySupport(schemaVersion: version) == .supported, "schema \(version)")
        }
        #expect(CatalogSchema.supportedWriterLevel >= 5, "S05b writes schema 5")
        #expect(GRDBCatalogStore.librarySupport(schemaVersion: CatalogSchema.supportedWriterLevel + 1) == .unsupportedSchema)

        let workspace = try TestWorkspace("s05b-library-support")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        let store = try await createCatalog(in: paths, lease: lease)
        #expect(Int64(store.summary.schemaVersion.rawValue) == CatalogSchema.supportedWriterLevel)
        #expect(store.librarySupport == .supported, "a current-schema catalog shows its grid (the S06 finding)")
        #expect(try await store.variantIDsInDisplayOrder().isEmpty)
        try await store.close()
    }

    // MARK: T2 constraints and triggers

    @Test("T2: one running backup per catalog; pins only while running; final states and identity immutable; complete/failed CHECKs")
    func constraints() async throws {
        let workspace = try TestWorkspace("s05b-t2")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        let store = try await createCatalog(in: paths, lease: lease)
        let hashes = try await Self.insertArtifacts(store, 0..<3)
        let catalog = Data(store.summary.catalogID.networkOrderBytes)
        let first = Data(BackupID().networkOrderBytes)
        let second = Data(BackupID().networkOrderBytes)
        func insert(_ id: Data, state: String = "running") -> String {
            "INSERT INTO backup_manifests(backup_id, source_catalog_id, source_sequence, source_schema_version, reason, state, set_name, "
                + "destination_display, started_at_ms) VALUES(x'\(id.map { String(format: "%02x", $0) }.joined())', "
                + "x'\(catalog.map { String(format: "%02x", $0) }.joined())', 0, 5, 'manual', '\(state)', '20261001-000000Z-x', 'D', 0)"
        }
        func fails(_ sql: String, arguments: StatementArguments = []) async -> Bool {
            do {
                try await store.pool.write { db in try db.execute(sql: sql, arguments: arguments) }
                return false
            } catch {
                return true
            }
        }
        #expect(await !fails(insert(first)))
        #expect(await fails(insert(second)), "a second running backup of the same catalog")
        #expect(await !fails("INSERT INTO backup_artifacts VALUES(?, ?)", arguments: [first, Data(hashes[0].bytes)]))
        #expect(await fails("INSERT INTO backup_artifacts VALUES(?, ?)", arguments: [first, Data(try Self.digest(99).bytes)]), "pin of an unknown artifact (FK)")
        #expect(await fails("UPDATE backup_manifests SET state = 'complete' WHERE backup_id = ?", arguments: [first]), "complete needs hashes")
        #expect(await fails("UPDATE backup_manifests SET state = 'failed' WHERE backup_id = ?", arguments: [first]), "failed needs an error code")
        #expect(await fails("UPDATE backup_manifests SET source_sequence = 3 WHERE backup_id = ?", arguments: [first]), "identity is immutable")
        #expect(await fails("UPDATE backup_manifests SET set_name = 'x' WHERE backup_id = ?", arguments: [first]), "identity is immutable")
        try await store.endBackup(try BackupID(networkOrderBytes: first), as: .failed, errorCode: .diskFull, at: Date())
        #expect(try await S05.count(store, "backup_artifacts") == 0, "ending a run releases its pins")
        #expect(await fails("UPDATE backup_manifests SET state = 'running' WHERE backup_id = ?", arguments: [first]), "final states are final")
        #expect(await fails("INSERT INTO backup_artifacts VALUES(?, ?)", arguments: [first, Data(hashes[1].bytes)]), "pins only while running")
        #expect(await !fails(insert(second)), "after the first ended, another may run")
        #expect(await fails("INSERT INTO backup_settings(singleton) VALUES(1)"), "one settings row")
        #expect(await fails("UPDATE backup_settings SET keep_daily = 0, keep_weekly = 0, keep_monthly = 0"), "keep at least one set")
        #expect(await fails("UPDATE backup_settings SET overdue_after_hours = 0"))
        #expect(await fails("INSERT INTO catalog_events(event_id, kind, recorded_at_ms) VALUES(x'00112233445566778899aabbccddeeff', 'exported', 0)"))
        let foreignKeys = try await store.pool.read { db in try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").count }
        #expect(foreignKeys == 0)
        try await store.close()
    }

    // MARK: Settings

    @Test("Settings: one backup.configure command (no history, no generation change), idempotent retry, values round-trip")
    func settingsCommand() async throws {
        let workspace = try TestWorkspace("s05b-settings")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        let store = try await createCatalog(in: paths, lease: lease)
        #expect(try await store.backupSettings() == .defaults)
        let settings = try BackupSettings(
            destinationBookmark: Data([1, 2, 3]), destinationDisplay: "Backup Disk", triggerMode: .manual, overdueAfterHours: 48,
            retention: try BackupRetentionPolicy(keepDaily: 3, keepWeekly: 2, keepMonthly: 1)
        )
        let command = CommandID()
        try await store.saveBackupSettings(settings, commandID: command)
        try await store.saveBackupSettings(settings, commandID: command)
        #expect(try await store.backupSettings() == settings)
        #expect(try await S05.count(store, "commands", where: "kind = 'backup.configure'") == 1, "the retry recorded nothing new")
        #expect(try await S05.count(store, "history_events") == 0)
        #expect(try await store.committedSequence().rawValue == 1)
        var changed = settings
        changed.overdueAfterHours = 12
        let conflict = await caughtPhotoErrorAsync { try await store.saveBackupSettings(changed, commandID: command) }
        #expect(conflict?.code == .invalidInput, "the same command ID with another intent")
        let intent = try independentQuery(paths.databaseURL, "SELECT intent FROM commands WHERE kind = 'backup.configure'")
        let recordedIntent: String = intent.rows.first?.first ?? ""
        #expect(!recordedIntent.contains("010203"), "the intent names a bookmark hash, never its bytes")
        try await store.close()
    }

    // MARK: T8 snapshot consistency and pins

    static func commitMany(_ store: GRDBCatalogStore, _ count: Int) async throws -> [Int64] {
        var sequences: [Int64] = []
        for _ in 0..<count {
            let sequence = try await store.write("t8 commit") { db in
                try CommandLedger.insert(db, id: CommandID(), kind: "test.concurrent", intent: Data("{}".utf8), result: Data("{}".utf8)).rawValue
            }
            sequences.append(sequence)
            try await Task.sleep(for: .milliseconds(1))
        }
        return sequences
    }

    @Test("T8: a 256-page-step copy of a ≥50 MiB catalog during 200 concurrent commits holds exactly the commits ≤ S; DELETE journal; pins; no own rows",
          .timeLimit(.minutes(5)))
    func snapshotConsistency() async throws {
        let workspace = try TestWorkspace("s05b-t8")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        let store = try await createCatalog(in: paths, lease: lease)
        let hashes = try await Self.insertArtifacts(store, 0..<5)
        try await store.pool.write { db in
            let blob = Data(repeating: 0x5A, count: 64 * 1024)
            for _ in 0..<820 { _ = try CommandLedger.insert(db, id: CommandID(), kind: "test.padding", intent: blob, result: Data("{}".utf8)) }
        }
        let preflight = try await store.backupPreflight()
        #expect(preflight.databaseBytes >= 50 << 20, "the source is ≥50 MiB: \(preflight.databaseBytes)")
        #expect(preflight.artifacts.map(\.hash) == hashes.sorted { $0.hex < $1.hex })
        let destination = workspace.url("copy.sqlite")
        try Self.emptyFile(destination)
        let start = Self.start()
        async let commits = Self.commitMany(store, 200)
        try await Task.sleep(for: .milliseconds(20))
        let steps = StepCounter()
        let result = try await store.pinAndCopySnapshot(start, into: destination, pagesPerStep: 256, shouldContinue: { _ in
            steps.increment()
            usleep(3000)
            return true
        }, atFirstStep: {})
        let pinsDuringRun = try await S05.count(store, "backup_artifacts")
        let sequences = try await commits
        #expect(steps.value >= 40, "the copy took many steps: \(steps.value)")
        #expect(result.pinnedArtifacts == 5 && pinsDuringRun == 5, "a pin per artifact row while the run is running")
        #expect(sequences.contains { $0 > result.sourceSequence.rawValue }, "commits landed after S during the copy")
        let copy = try DatabaseQueue(path: destination.path(percentEncoded: false), configuration: { var c = Configuration(); c.readonly = true; return c }())
        let facts = try await copy.read { db -> (Int64, Int64, Int, Int, String, Int) in
            (try Int64.fetchOne(db, sql: "SELECT committed_sequence FROM catalog_info") ?? -1,
             try Int64.fetchOne(db, sql: "SELECT max(sequence) FROM commands") ?? -1,
             try Int.fetchOne(db, sql: "SELECT count(*) FROM commands WHERE kind = 'test.concurrent'") ?? -1,
             try Int.fetchOne(db, sql: "SELECT count(*) FROM backup_manifests") ?? -1,
             try String.fetchOne(db, sql: "PRAGMA integrity_check") ?? "",
             try Int.fetchOne(db, sql: "SELECT count(*) FROM backup_artifacts") ?? -1)
        }
        try copy.close()
        let s = result.sourceSequence.rawValue
        #expect(facts.0 == s && facts.1 == s, "the copy's head sequence is S")
        #expect(facts.2 == sequences.filter { $0 <= s }.count, "exactly the commits ≤ S")
        #expect(facts.3 == 0 && facts.5 == 0, "the snapshot excludes its own running row and pins (C-2)")
        #expect(facts.4 == "ok")
        #expect(try Self.header(destination) == [1, 1], "journal_mode=DELETE: header bytes 18/19 = 1")
        for sidecar in ["-wal", "-shm", "-journal"] {
            #expect(!FileManager.default.fileExists(atPath: destination.path(percentEncoded: false) + sidecar), "no \(sidecar) beside the copy")
        }
        let running = try #require(try await store.runningBackup())
        #expect(running.backupID == start.backupID && running.sourceSequence == s)
        // Completion releases the pins in the same transaction.
        try await store.completeBackup(BackupCompletion(
            backupID: start.backupID, databaseBytes: 1, databaseSHA256: try Self.digest(1), manifestSHA256: try Self.digest(2), artifactCount: 5,
            artifactBytes: 50, finishedAt: Date()
        ))
        #expect(try await S05.count(store, "backup_artifacts") == 0)
        #expect(try await store.newestCompleteBackup()?.backupID == start.backupID)
        #expect(try await store.runningBackup() == nil)
        try await store.close()
    }

    @Test("A cancelled copy ends with `cancelled`, and its pins are kept until the run ends (the runner ends it)")
    func cancelledCopy() async throws {
        let workspace = try TestWorkspace("s05b-cancel")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        let store = try await createCatalog(in: paths, lease: lease)
        try await Self.insertArtifacts(store, 0..<2)
        try await store.pool.write { db in
            for _ in 0..<64 { _ = try CommandLedger.insert(db, id: CommandID(), kind: "test.padding", intent: Data(repeating: 1, count: 65536), result: Data("{}".utf8)) }
        }
        let destination = workspace.url("copy.sqlite")
        try Self.emptyFile(destination)
        let start = Self.start()
        let error = await caughtPhotoErrorAsync {
            _ = try await store.pinAndCopySnapshot(start, into: destination, pagesPerStep: 8, shouldContinue: { _ in false }, atFirstStep: {})
        }
        #expect(error?.code == .cancelled)
        #expect(try await store.runningBackup()?.backupID == start.backupID)
        try await store.endBackup(start.backupID, as: .cancelled, errorCode: nil, at: Date())
        #expect(try await S05.count(store, "backup_artifacts") == 0)
        #expect(try await store.runningBackup() == nil)
        // The store closes cleanly afterwards: the snapshot read ended.
        try await store.close()
    }

    // MARK: Pre-migration copy, inspection, restore finalization

    @Test("The read-only pre-migration copy of a v2 catalog changes nothing and inspects as a DELETE-journal backup")
    func readOnlySnapshot() async throws {
        let workspace = try TestWorkspace("s05b-premigration-copy")
        defer { workspace.remove() }
        let (paths, _) = try workspace.makePackage("V2")
        try loadFixture("v2-populated.sql", into: paths)
        let before = try databaseHashes(paths)
        let destination = workspace.url("copy.sqlite")
        try Self.emptyFile(destination)
        let maintenance = GRDBCatalogMaintenance()
        let result = try await maintenance.copyReadOnlySnapshot(of: paths, into: destination, pagesPerStep: 256, shouldContinue: { _ in true },
                                                               atFirstStep: {})
        #expect(result.schemaVersion == 2 && result.pinnedArtifacts == 0)
        #expect(try databaseHashes(paths) == before, "the old catalog's bytes are unchanged")
        let facts = try await maintenance.inspectBackupDatabase(at: destination)
        #expect(facts.schemaVersion == 2 && facts.headerVersions == [1, 1] && facts.integrityOK && facts.foreignKeysOK)
        #expect(facts.committedSequence == result.sourceSequence.rawValue && facts.assetCount == 3)
    }

    @Test("Restore finalization: a new catalog ID, running rows abandoned with their pins gone, one restored event, WAL, integrity")
    func finalizeRestore() async throws {
        let workspace = try TestWorkspace("s05b-finalize")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        let store = try await createCatalog(in: paths, lease: lease)
        try await Self.insertArtifacts(store, 0..<2)
        let destination = workspace.url("set-catalog.sqlite")
        try Self.emptyFile(destination)
        let running = Self.start()
        _ = try await store.pinAndCopySnapshot(running, into: destination, pagesPerStep: 256, shouldContinue: { _ in true }, atFirstStep: {})
        // The copy excludes its own run; simulate a set taken while another run was running.
        let sourceID = store.summary.catalogID
        try await store.close()
        let copy = try DatabaseQueue(path: destination.path(percentEncoded: false))
        let stale = BackupID()
        try await copy.write { db in
            try BackupRows.insertRunning(db, Self.start(stale), catalog: sourceID, sequence: 0, schema: 5)
            try db.execute(sql: "INSERT INTO backup_artifacts SELECT ?, artifact_hash FROM artifacts", arguments: [Data(stale.networkOrderBytes)])
        }
        try copy.close()
        let newID = CatalogID()
        let restoreID = RestoreID()
        let result = try await GRDBCatalogMaintenance().finalizeRestoredDatabase(at: destination, RestoreFinalization(
            newCatalogID: newID, restoreID: restoreID, sourceCatalogID: sourceID, sourceBackupID: running.backupID, sourceSequence: 2,
            recordedAt: Date()
        ))
        #expect(result.schemaVersion == Int64(CurrentSchema.version) && result.abandonedRuns == 1 && result.lineageRecorded)
        // Checked before the independent reader opens the WAL database (which creates its own -wal/-shm).
        #expect(try Self.header(destination) == [2, 2], "WAL, checkpointed and closed")
        let restoredWAL = destination.path(percentEncoded: false) + "-wal"
        let restoredWALBytes = FileManager.default.fileExists(atPath: restoredWAL)
            ? (try FileManager.default.attributesOfItem(atPath: restoredWAL)[.size] as? Int) ?? -1 : 0
        #expect(restoredWALBytes == 0, "every page checkpointed into the database file (TRUNCATE)")
        // Installed as the package's database, the file is settled as a closed catalog is left.
        try await GRDBCatalogMaintenance().settleInstalledDatabase(at: destination)
        var readOnly = Configuration()
        readOnly.readonly = true
        let reader = try DatabaseQueue(path: destination.path(percentEncoded: false), configuration: readOnly)
        let infoRows = try await reader.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM catalog_info") }
        #expect(infoRows == 1, "a read-only open of the restored catalog works, as for a catalog the app closed")
        try reader.close()
        let rows = try independentQuery(destination, "SELECT hex(catalog_id) FROM catalog_info")
        #expect(rows.rows == [[newID.networkOrderBytes.map { String(format: "%02X", $0) }.joined()]])
        #expect(try independentQuery(destination, "SELECT state FROM backup_manifests").rows == [["abandoned"]])
        #expect(try independentQuery(destination, "SELECT count(*) FROM backup_artifacts").rows == [["0"]])
        #expect(try independentQuery(destination, "SELECT kind, source_sequence FROM catalog_events").rows == [["restored", "2"]])
    }

    // MARK: Review F4: hostile backup databases

    /// A backup copy of a fresh schema-5 catalog, then `mutate` on it with checks as given.
    static func hostileCopy(_ workspace: TestWorkspace, name: String, mutate: String, ignoreChecks: Bool = false) async throws -> URL {
        let (paths, lease) = try workspace.makePackage(name)
        let store = try await createCatalog(in: paths, lease: lease)
        let destination = workspace.url("\(name)-set.sqlite")
        try Self.emptyFile(destination)
        let run = Self.start()
        _ = try await store.pinAndCopySnapshot(run, into: destination, pagesPerStep: 256, shouldContinue: { _ in true }, atFirstStep: {})
        try await store.close()
        let copy = try DatabaseQueue(path: destination.path(percentEncoded: false))
        try await copy.writeWithoutTransaction { db in
            if ignoreChecks { try db.execute(sql: "PRAGMA ignore_check_constraints = ON") }
            try db.execute(sql: mutate)
        }
        try copy.close()
        return destination
    }

    @Test("F4: a backup database with an unknown trigger or view is refused before any table is read; an oversized value is refused before any write")
    func hostileBackupDatabases() async throws {
        let workspace = try TestWorkspace("s05b-hostile")
        defer { workspace.remove() }
        let maintenance = GRDBCatalogMaintenance()
        let trigger = try await Self.hostileCopy(
            workspace, name: "Trigger", mutate: "CREATE TRIGGER restore_wipe AFTER UPDATE ON catalog_info BEGIN DELETE FROM history_events; END;"
        )
        let triggerError = await caughtPhotoErrorAsync { _ = try await maintenance.inspectBackupDatabase(at: trigger) }
        #expect(triggerError?.code == .integrityFailure && triggerError?.safeDiagnostic.contains("trigger") == true, "\(String(describing: triggerError))")
        let triggerFinalize = await caughtPhotoErrorAsync {
            _ = try await maintenance.finalizeRestoredDatabase(at: trigger, RestoreFinalization(
                newCatalogID: CatalogID(), restoreID: RestoreID(), sourceCatalogID: CatalogID(), sourceBackupID: BackupID(), sourceSequence: 0,
                recordedAt: Date()
            ))
        }
        #expect(triggerFinalize?.code == .integrityFailure, "finalize refuses before its writable open")
        let view = try await Self.hostileCopy(workspace, name: "View", mutate: "CREATE VIEW restore_peek AS SELECT * FROM assets;")
        #expect(await caughtPhotoErrorAsync { _ = try await maintenance.inspectBackupDatabase(at: view) }?.code == .integrityFailure)
        let oversized = try await Self.hostileCopy(
            workspace, name: "Oversized", mutate: "INSERT INTO catalog_events(event_id, kind, recorded_at_ms) VALUES(zeroblob(16), printf('%.*c', 2097152, 'x'), 0)",
            ignoreChecks: true
        )
        let before = try Data(contentsOf: oversized)
        let oversizedError = await caughtPhotoErrorAsync {
            _ = try await maintenance.finalizeRestoredDatabase(at: oversized, RestoreFinalization(
                newCatalogID: CatalogID(), restoreID: RestoreID(), sourceCatalogID: CatalogID(), sourceBackupID: BackupID(), sourceSequence: 0,
                recordedAt: Date()
            ))
        }
        #expect(oversizedError?.code == .integrityFailure && oversizedError?.safeDiagnostic.contains("constraint") == true,
                "\(String(describing: oversizedError))")
        #expect(try Data(contentsOf: oversized) == before, "nothing was written to the refused copy")
    }

    // MARK: Review F2: an edit never references a deleted artifact file

    @Test("F2: a commit that adds an artifact row requires the promoted file; a missing file fails the command and writes nothing")
    func commitRequiresArtifactFile() async throws {
        let c = try await S05.catalog("s05b-f2-commit")
        defer { c.workspace.remove() }
        let hash = try Self.digest(77)
        let reference = AcceptedArtifactReference(hash: hash, role: "mask", formatID: "test", formatVersion: 1)
        let base = try S05.recipe(asset: c.photos[0].assetID, hundredths: 10)
        let recipe = DevelopRecipe(
            sourceAssetID: c.photos[0].assetID, providerConfig: base.providerConfig, exposure: base.exposure, acceptedArtifacts: [reference]
        )
        let bytes = try RecipeEncoder.encode(recipe)
        func commit() throws -> RevisionCommit {
            let edit = try S05.edit(c, photo: 0, base: c.photos[0].revisionID, generation: 0, hundredths: 10, recipeBytes: bytes)
            return RevisionCommit(
                commandID: edit.commandID, kind: edit.kind, intent: edit.intent, variantID: edit.variantID, baseRevisionID: edit.baseRevisionID,
                expectedGeneration: edit.expectedGeneration, newRevisionID: edit.newRevisionID, historyEventID: edit.historyEventID,
                action: .edit, label: edit.label, recipe: edit.recipe, recipeHash: edit.recipeHash,
                artifacts: [CommittedArtifact(hash: hash, byteLength: 10, formatID: "test", formatVersion: 1, role: "mask")]
            )
        }
        let missing = await caughtPhotoErrorAsync { _ = try await c.store.commitRevision(try commit()) }
        #expect(missing?.code == .integrityFailure && missing?.safeDiagnostic.contains("missing") == true, "\(String(describing: missing))")
        #expect(try await S05.count(c.store, "artifacts") == 0, "nothing was written")
        let file = c.paths.promotedArtifactURL(hash)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 10).write(to: file)
        _ = try await c.store.commitRevision(try commit())
        #expect(try await S05.count(c.store, "artifacts") == 1, "with the file present the commit lands")
        try await c.store.close()
    }

    @Test("Restore finalization of an older (v2) set changes only the catalog ID and records no lineage (stated limit)")
    func finalizeOlderRestore() async throws {
        let workspace = try TestWorkspace("s05b-finalize-v2")
        defer { workspace.remove() }
        let (paths, _) = try workspace.makePackage("V2")
        try loadFixture("v2-populated.sql", into: paths)
        let newID = CatalogID()
        let result = try await GRDBCatalogMaintenance().finalizeRestoredDatabase(at: paths.databaseURL, RestoreFinalization(
            newCatalogID: newID, restoreID: RestoreID(), sourceCatalogID: CatalogID(), sourceBackupID: BackupID(), sourceSequence: 4,
            recordedAt: Date()
        ))
        #expect(result.schemaVersion == 2 && !result.lineageRecorded && result.abandonedRuns == 0)
        #expect(try await GRDBCatalogMaintenance().inspect(paths).catalogID == newID)
    }

    // MARK: Manifest codec

    @Test("The strict manifest codec round-trips; newer versions are unsupportedFormat; malformed bytes integrityFailure")
    func manifestCodec() throws {
        let codec = StrictBackupManifestCodec()
        let record = BackupManifestRecord(
            backupID: BackupID(), sourceCatalogID: CatalogID(), sourceCatalogName: "My Catalog", sourceSchemaVersion: 5, sourceMinReader: 1,
            sourceMinWriter: 5, sourceCommittedSequence: 42, reason: .scheduled, createdAtSeconds: 1_759_320_000, appVersion: "0.1.0",
            appBuild: "7", databaseByteLength: 8192, databaseSHA256: try Self.digest(3), artifactCount: 2, artifactTotalBytes: 20,
            artifactListSHA256: try Self.digest(4), artifactsLinked: 1, artifactsCopied: 1
        )
        let bytes = try codec.encode(record)
        #expect(try codec.decode(bytes) == record)
        var text = String(decoding: bytes, as: UTF8.self)
        text = text.replacingOccurrences(of: "\"formatVersion\":1", with: "\"formatVersion\":2")
        #expect(caughtPhotoError { _ = try codec.decode(Data(text.utf8)) }?.code == .unsupportedFormat)
        #expect(caughtPhotoError { _ = try codec.decode(Data("{".utf8)) }?.code == .integrityFailure)
        let bad = BackupManifestRecord(
            backupID: record.backupID, sourceCatalogID: record.sourceCatalogID, sourceCatalogName: "a/b", sourceSchemaVersion: 5,
            sourceMinReader: 1, sourceMinWriter: 5, sourceCommittedSequence: 42, reason: .manual, createdAtSeconds: 0, appVersion: "x",
            appBuild: "y", databaseByteLength: 1, databaseSHA256: try Self.digest(3), artifactCount: 0, artifactTotalBytes: 0,
            artifactListSHA256: try Self.digest(4), artifactsLinked: 0, artifactsCopied: 0
        )
        #expect(caughtPhotoError { _ = try codec.encode(bad) }?.code == .invalidInput, "the writer never writes what restore rejects")
    }

    // MARK: Storage GC (SQL half)

    @Test("Storage mark covers rows and pins (registry checked); the sweep re-checks under the writer and removes only unreferenced hashes")
    func storageSweep() async throws {
        let workspace = try TestWorkspace("s05b-gc")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        let store = try await createCatalog(in: paths, lease: lease)
        let rows = try await Self.insertArtifacts(store, 0..<3)
        let id = Data(BackupID().networkOrderBytes)
        try await store.pool.write { db in
            try BackupRows.insertRunning(db, Self.start(try BackupID(networkOrderBytes: id)), catalog: store.summary.catalogID, sequence: 0, schema: 5)
            try db.execute(sql: "INSERT INTO backup_artifacts VALUES(?, ?)", arguments: [id, Data(rows[0].bytes)])
        }
        let mark = try await store.storageMark()
        #expect(Set(mark.registered.keys) == Set(rows) && mark.pinned == [rows[0]])
        // Batch B1-I: S23c's kept Lightroom previews and Smart Previews reference artifacts too, so the mark covers them.
        #expect(mark.registry == ["revision_artifacts.artifact_hash", "backup_artifacts.artifact_hash", "lightroom_previews.artifact_hash",
                                  "lightroom_smart_previews.artifact_hash"])
        let orphan = try Self.digest(50)
        let failing = try Self.digest(51)
        let active = try Self.digest(52)
        let removed = RemovedLog()
        let outcome = try await store.sweepUnreferenced([rows[1], orphan, failing, active], active: [active]) { hash in
            if hash == failing { throw PhotoError(.ioFailure, safeDiagnostic: "injected") }
            removed.append(hash)
            return true
        }
        #expect(outcome.removed == [orphan] && removed.all == [orphan])
        #expect(Set(outcome.keptOnRecheck) == [rows[1], active], "a registered row and an active hash are kept on the re-check")
        #expect(outcome.failures == 1)
        try await store.close()
    }
}

/// A thread-safe counter for progress callbacks.
final class StepCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

final class RemovedLog: @unchecked Sendable {
    private let lock = NSLock()
    private var hashes: [SHA256Digest] = []
    func append(_ hash: SHA256Digest) { lock.lock(); hashes.append(hash); lock.unlock() }
    var all: [SHA256Digest] { lock.lock(); defer { lock.unlock() }; return hashes }
}
