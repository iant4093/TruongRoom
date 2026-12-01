import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// Builders for the S07 store tests: preview-build jobs with real canonical intents and SHA-256
/// hashes (the verifier re-checks them independently).
enum S07 {
    static func create(
        _ catalog: S05.Catalog, importJob: JobID? = nil, selection: [VariantID] = [], commandID: CommandID = CommandID(), jobID: JobID = JobID()
    ) async throws -> PreviewBuildJobSummary {
        var manifest = Data()
        for variant in selection { manifest.append(contentsOf: variant.networkOrderBytes) }
        let intent = PreviewBuildIntent(
            jobID: jobID, scope: importJob == nil ? .selection : .importJob, importJobID: importJob,
            manifestHash: importJob == nil ? try S03.sha256(manifest, workspace: catalog.workspace) : nil, createdUnixMilliseconds: 1_759_400_000_000
        )
        let bytes = try CanonicalJSON.encode(intent)
        return try await catalog.store.createPreviewBuildJob(PreviewBuildCreate(
            commandID: commandID, intent: intent, intentBytes: bytes, intentHash: try S03.sha256(bytes, workspace: catalog.workspace),
            selection: selection
        ))
    }

    static func importJob(_ catalog: S05.Catalog) async throws -> JobID {
        try #require(try await catalog.store.recentImportJobs(limit: 5).first?.jobID)
    }
}

/// S07 catalog tests (brief section 3; C7-17): migration v7, the preview-build intent store (one
/// job per import, frozen selections, keyset scope windows, the generation-guarded state machine,
/// Pause persisted, cancel terminal, interrupt at close), constraints and triggers, isolation from
/// import and export queries, and the independent verifier's V73.
@Suite("S07 preview-build job store: migration v7, intents, scope walk, state machine", .serialized)
struct S07PreviewJobStoreTests {
    // MARK: Migration v7

    @Test("A v6 catalog migrates through v7 (preview_build_jobs and preview_build_scope) to the current schema; the current golden")
    func migrationV7() async throws {
        let workspace = try TestWorkspace("s07-migrate")
        defer { workspace.remove() }
        let (paths, _) = try workspace.makePackage("V6")
        let queue = try DatabaseQueue(path: paths.databaseURL.path(percentEncoded: false))
        let v6 = CatalogSchema(migrations: [
            CatalogSchema.v1Migration(), CatalogSchema.v2Migration(), CatalogSchema.v3Migration(), CatalogSchema.v4Migration(),
            CatalogSchema.v5Migration(), CatalogSchema.v6Migration(),
        ])
        try v6.makeMigrator(bootstrap: CatalogBootstrap(catalogID: CatalogID())).migrate(queue)
        let before = try await queue.read { db in try Int64.fetchOne(db, sql: "SELECT schema_version FROM catalog_info") }
        #expect(before == 6)
        try CatalogSchema.production.makeMigrator(bootstrap: nil).migrate(queue)
        let facts = try await queue.read { db -> ([Int64], [String], String, Int) in
            let versions = try Row.fetchOne(db, sql: "SELECT schema_version, min_reader, min_writer FROM catalog_info").map {
                [$0[0] as Int64, $0[1] as Int64, $0[2] as Int64]
            } ?? []
            let applied = try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier")
            return (versions, applied, try SchemaSnapshot.render(db), try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").count)
        }
        try queue.close()
        #expect(facts.0 == CatalogSchema.currentVersions && facts.1 == CatalogSchema.currentIdentifiers)
        #expect(facts.2 == (try String(contentsOf: fixturesFolder.appending(path: "schema-v\(CatalogSchema.supportedWriterLevel).sql"), encoding: .utf8)))
        #expect(facts.3 == 0, "foreign_key_check is empty")
    }

    @Test("v6-populated (an S06-era catalog) is refused writable, shows its grid read-only, and migrates to v7 with every job, item and output root identical")
    func migrateV6Fixture() async throws {
        let workspace = try TestWorkspace("s07-v6-fixture")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage("V6 Populated")
        try loadFixture("v6-populated.sql", into: paths)
        let hashesBefore = try databaseHashes(paths)
        let refused = await caughtPhotoErrorAsync { _ = try await GRDBCatalogStoreFactory().openCatalog(in: paths, request: .writable, lease: lease) }
        #expect(refused?.code == .unsupportedOperation && refused?.detail == .migrationRequiresBackup)
        #expect(try databaseHashes(paths)["catalog.sqlite"] == hashesBefore["catalog.sqlite"], "refused catalog bytes unchanged")
        let readOnly = try #require(try await GRDBCatalogStoreFactory().openCatalog(in: paths, request: .readOnly(.migrationPending), lease: nil) as? GRDBCatalogStore)
        #expect(readOnly.summary.schemaVersion.rawValue == 6 && readOnly.librarySupport == .supported && readOnly.previewBuildStore == nil)
        try await readOnly.close()

        let tables = ["jobs", "job_items", "output_roots", "import_items", "commands", "revisions", "history_events", "backup_manifests"]
        func dump() throws -> [String: [[String]]] {
            var result: [String: [[String]]] = [:]
            for table in tables {
                let columns = try independentQuery(paths.databaseURL, "SELECT group_concat('quote(' || name || ')', ', ') FROM pragma_table_info('\(table)')").rows[0][0]
                result[table] = try independentQuery(paths.databaseURL, "SELECT \(columns) FROM \(table) ORDER BY 1, 2").rows
            }
            return result
        }
        let before = try dump()
        #expect(before["jobs"]?.count == 3 && before["job_items"]?.count == 2 && before["output_roots"]?.count == 1)
        let queue = try DatabaseQueue(path: paths.databaseURL.path(percentEncoded: false))
        // This test is about the v7 step alone: later migrations (v8 and on) add columns to the
        // dumped tables, and each has its own fixture test.
        try CatalogSchema.production.makeMigrator(bootstrap: nil).migrate(queue, upTo: "v7")
        let facts = try await queue.read { db -> ([Int64], Int, String) in
            let versions = try Row.fetchOne(db, sql: "SELECT schema_version, min_reader, min_writer FROM catalog_info").map {
                [$0[0] as Int64, $0[1] as Int64, $0[2] as Int64]
            } ?? []
            return (versions, try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").count, try SchemaSnapshot.render(db))
        }
        try queue.close()
        #expect(facts.0 == [7, 1, 7] && facts.1 == 0)
        #expect(facts.2 == (try String(contentsOf: fixturesFolder.appending(path: "schema-v7.sql"), encoding: .utf8)))
        #expect(try dump() == before, "v7 only adds tables: every existing row is identical, column for column")
    }

    @Test("Restore allow-list v7: a backup snapshot of a schema 7 catalog holding a preview job passes the guard and restores as schema 7 with its intent")
    func restoreAllowListV7() async throws {
        #expect(BackupSchemaGuard.restorableVersions[7] != nil && BackupSchemaGuard.expected[7] != nil, "S07 adds its row with its migration")
        let catalog = try await S05.catalog("s07-restore-v7", photos: 3)
        defer { catalog.workspace.remove() }
        let importJob = try await S07.importJob(catalog)
        let fromImport = try await S07.create(catalog, importJob: importJob).jobID
        let selection = try await S07.create(catalog, selection: [catalog.variants[1], catalog.variants[0]]).jobID
        _ = try await catalog.store.setPreviewBuildPaused(PreviewBuildCommand(jobID: selection), paused: true)
        let destination = catalog.workspace.url("v7-set.sqlite")
        #expect(FileManager.default.createFile(atPath: destination.path(percentEncoded: false), contents: nil))
        let run = S05bCatalogTests.start()
        _ = try await catalog.store.pinAndCopySnapshot(run, into: destination, pagesPerStep: 256, shouldContinue: { _ in true }, atFirstStep: {})
        try await catalog.store.close()
        let maintenance = GRDBCatalogMaintenance()
        let facts = try await maintenance.inspectBackupDatabase(at: destination)
        let result = try await maintenance.finalizeRestoredDatabase(at: destination, RestoreFinalization(
            newCatalogID: CatalogID(), restoreID: RestoreID(), sourceCatalogID: catalog.store.summary.catalogID, sourceBackupID: run.backupID,
            sourceSequence: facts.committedSequence, recordedAt: Date()
        ))
        #expect(result.schemaVersion == CatalogSchema.supportedWriterLevel, "the catalog is at the current schema (7 when S07 wrote this test)")
        let jobs = try independentQuery(destination, "SELECT hex(j.job_id), p.scope_kind, p.user_paused, (SELECT count(*) FROM preview_build_scope s WHERE s.job_id = j.job_id) FROM jobs j JOIN preview_build_jobs p ON p.job_id = j.job_id ORDER BY j.enqueue_sequence")
        func hex(_ job: JobID) -> String { job.networkOrderBytes.map { String(format: "%02X", $0) }.joined() }
        #expect(jobs.rows == [[hex(fromImport), "importJob", "0", "0"], [hex(selection), "selection", "1", "2"]],
                "the restored v7 catalog keeps its preview jobs, the persisted Pause and the frozen selection")
        // A hostile v7 set (one more trigger on the preview tables) is refused before any table is read.
        let hostile = catalog.workspace.url("v7-hostile.sqlite")
        try FileManager.default.copyItem(at: destination, to: hostile)
        let tamper = try DatabaseQueue(path: hostile.path(percentEncoded: false))
        try await tamper.write { db in
            try db.execute(sql: "CREATE TRIGGER preview_extra AFTER INSERT ON preview_build_scope BEGIN SELECT 1; END")
        }
        try tamper.close()
        let refused = await caughtPhotoErrorAsync { _ = try await maintenance.inspectBackupDatabase(at: hostile) }
        #expect(refused?.code == .integrityFailure, "an unknown trigger on a v7 table is not a schema this build creates")
    }

    @Test("A catalog at the newest schema (7 when S07 wrote this; 10 since batch B1-E) keeps its Library grid: librarySupport tracks the writer level, which tracks the newest migration")
    func librarySupportTracksWriterLevel() async throws {
        // Phase-2 note (a), found by S19a: `case 2...6` refused the grid of every schema 7 catalog.
        #expect(CatalogSchema.supportedWriterLevel == Int64(CatalogSchema.production.newest.version.rawValue),
                "a new migration raises the writer level with it")
        let catalog = try await S05.catalog("s07-library-support", photos: 2)
        defer { catalog.workspace.remove() }
        #expect(catalog.store.summary.schemaVersion.rawValue == CatalogSchema.production.newest.version.rawValue, "a new catalog is at the newest schema")
        #expect(catalog.store.librarySupport == .supported, "the newest schema keeps the Library")
        #expect(try await catalog.store.variantIDsInDisplayOrder().count == 2, "the grid query is not refused")
        #expect(catalog.store.previewBuildStore != nil)
    }

    @Test("A failure inside the v7 step leaves the v6 catalog intact (no preview tables, version 6)")
    func failedV7LeavesV6() async throws {
        let workspace = try TestWorkspace("s07-migrate-fail")
        defer { workspace.remove() }
        let (paths, _) = try workspace.makePackage("Fail")
        let queue = try DatabaseQueue(path: paths.databaseURL.path(percentEncoded: false))
        struct InjectedFailure: Error {}
        let failing = CatalogSchema(migrations: [
            CatalogSchema.v1Migration(), CatalogSchema.v2Migration(), CatalogSchema.v3Migration(), CatalogSchema.v4Migration(),
            CatalogSchema.v5Migration(), CatalogSchema.v6Migration(), CatalogSchema.v7Migration(failureInjection: { _ in throw InjectedFailure() }),
        ])
        #expect(throws: (any Error).self) { try failing.makeMigrator(bootstrap: CatalogBootstrap(catalogID: CatalogID())).migrate(queue) }
        let state = try await queue.read { db -> (Int64, Int) in
            (try Int64.fetchOne(db, sql: "SELECT schema_version FROM catalog_info") ?? -1,
             try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master WHERE name LIKE 'preview_build_%'") ?? -1)
        }
        try queue.close()
        #expect(state.0 == 6 && state.1 == 0)
    }

    // MARK: Import scope

    @Test("Import scope: one job per import; the keyset walk returns the import's imported variants in ordinal order; count")
    func importScope() async throws {
        let catalog = try await S05.catalog("s07-import-scope", photos: 5)
        defer { catalog.workspace.remove() }
        let job = try await S07.importJob(catalog)
        let created = try await S07.create(catalog, importJob: job)
        #expect(created.state == .queued && created.scope == .importJob && created.importJobID == job && created.generation == 0)
        let again = try await S07.create(catalog, importJob: job)
        #expect(again.jobID == created.jobID, "one preview job per import")
        #expect(try await S05.count(catalog.store, "jobs", where: "kind = 'previewBuild'") == 1)
        var walked: [VariantID] = []
        var cursor: PreviewScopeEntry?
        while true {
            let window = try await catalog.store.previewScope(job: created.jobID, after: cursor, limit: 2)
            if window.isEmpty { break }
            #expect(window.count <= 2)
            walked += window.map(\.variantID)
            cursor = window.last
        }
        #expect(walked == catalog.variants, "imported variants in ordinal order")
        #expect(try await catalog.store.previewScopeCount(job: created.jobID) == 5)
        #expect(try await catalog.store.previewScopeIsOpen(job: created.jobID) == false, "the import completed")
        #expect(try await catalog.store.previewBuildJob(forImport: job)?.jobID == created.jobID)
    }

    // MARK: Selection scope

    @Test("Selection scope: frozen in order with scope_count and its manifest hash; duplicates and empty selections are refused")
    func selectionScope() async throws {
        let catalog = try await S05.catalog("s07-selection", photos: 4)
        defer { catalog.workspace.remove() }
        let selection = [catalog.variants[2], catalog.variants[0], catalog.variants[3]]
        let created = try await S07.create(catalog, selection: selection)
        #expect(created.scope == .selection && created.selectionCount == 3 && created.importJobID == nil)
        let window = try await catalog.store.previewScope(job: created.jobID, after: nil, limit: 32)
        #expect(window.map(\.variantID) == selection && window.map(\.ordinal) == [0, 1, 2])
        let duplicate = await caughtPhotoErrorAsync { _ = try await S07.create(catalog, selection: [catalog.variants[0], catalog.variants[0]]) }
        #expect(duplicate?.code == .invalidInput)
        let empty = await caughtPhotoErrorAsync { _ = try await S07.create(catalog, selection: []) }
        #expect(empty?.code == .invalidInput)
        let verification = try S05.verify(catalog.paths, extra: CurrentSchema.verifierArguments)
        #expect(verification.passed, "verifier (V73): \(verification.failed) \(verification.output.prefix(800))")
    }

    // MARK: State machine

    @Test("Generation-guarded transitions: complete/stop at a stale generation change nothing; retry; cancel is terminal")
    func stateMachine() async throws {
        let catalog = try await S05.catalog("s07-state", photos: 2)
        defer { catalog.workspace.remove() }
        let job = try await S07.create(catalog, selection: catalog.variants).jobID
        let generation = try await catalog.store.beginPreviewBuildJob(job)
        let begun = try await catalog.store.previewBuildJob(job)
        #expect(generation == 0 && begun?.state == .running)
        #expect(try await catalog.store.completePreviewBuildJob(job, generation: generation + 1) == false, "stale generation")
        #expect(try await catalog.store.stopPreviewBuildJob(job, generation: generation, code: PreviewBuildLimits.cacheFullCode))
        let stopped = try #require(try await catalog.store.previewBuildJob(job))
        #expect(stopped.state == .failed && stopped.errorCode == PreviewBuildLimits.cacheFullCode)
        let retried = try await catalog.store.retryPreviewBuildJob(PreviewBuildCommand(jobID: job))
        #expect(retried.state == .queued && retried.generation == 1 && retried.errorCode == nil)
        let resumed = try await catalog.store.beginPreviewBuildJob(job)
        #expect(try await catalog.store.completePreviewBuildJob(job, generation: resumed))
        #expect(try await catalog.store.reopenPreviewBuildJob(job), "completed → queued when more scope arrives")
        let cancel = PreviewBuildCommand(jobID: job)
        let cancelled = try await catalog.store.cancelPreviewBuildJob(cancel)
        #expect(cancelled.state == .cancelled && cancelled.generation == 3)
        let replay = try await catalog.store.cancelPreviewBuildJob(cancel)
        #expect(replay.generation == 3, "the same command replays; no second bump")
        let refused = await caughtPhotoErrorAsync { _ = try await catalog.store.beginPreviewBuildJob(job) }
        #expect(refused?.code == .invalidInput, "a cancelled job never runs again")
        #expect(try await catalog.store.reopenPreviewBuildJob(job) == false, "never resurrected")
        #expect(try await catalog.store.completePreviewBuildJob(job, generation: resumed) == false)
    }

    @Test("Pause is persisted (not a state change); a clean close interrupts queued/running jobs, which begin again at open")
    func pauseAndInterrupt() async throws {
        let catalog = try await S05.catalog("s07-pause", photos: 2)
        defer { catalog.workspace.remove() }
        let job = try await S07.create(catalog, importJob: try await S07.importJob(catalog)).jobID
        let paused = try await catalog.store.setPreviewBuildPaused(PreviewBuildCommand(jobID: job), paused: true)
        #expect(paused.userPaused && paused.state == .queued)
        _ = try await catalog.store.beginPreviewBuildJob(job)
        let interrupted = try await catalog.store.interruptPreviewBuildJobs()
        #expect(interrupted == [job])
        let after = try #require(try await catalog.store.previewBuildJob(job))
        #expect(after.state == .interrupted && after.generation == 1 && after.userPaused)
        let resumable = try await catalog.store.previewBuildJobs(states: [.queued, .running, .interrupted], limit: 10)
        #expect(resumable.map(\.jobID) == [job])
        #expect(try await catalog.store.beginPreviewBuildJob(job) == 1)
        let unpaused = try await catalog.store.setPreviewBuildPaused(PreviewBuildCommand(jobID: job), paused: false)
        #expect(!unpaused.userPaused)
    }

    // MARK: Constraints and isolation

    @Test("Triggers and CHECKs: rows need a previewBuild job and an import job; scope kinds are exclusive")
    func constraints() async throws {
        let catalog = try await S05.catalog("s07-constraints", photos: 2)
        defer { catalog.workspace.remove() }
        let importJob = try await S07.importJob(catalog)
        let preview = try await S07.create(catalog, selection: [catalog.variants[0]]).jobID
        func throwsAny(_ sql: String, _ arguments: StatementArguments = []) async -> Bool {
            do {
                try await catalog.store.pool.write { db in try db.execute(sql: sql, arguments: arguments) }
                return false
            } catch {
                return true
            }
        }
        let importBlob = Data(importJob.networkOrderBytes)
        let previewBlob = Data(preview.networkOrderBytes)
        #expect(await throwsAny("INSERT INTO preview_build_jobs VALUES(?, 'selection', NULL, 0, 0)", [importBlob]),
                "an import job cannot get a preview row")
        #expect(await throwsAny("UPDATE preview_build_jobs SET scope_kind = 'importJob' WHERE job_id = ?", [previewBlob]),
                "an import scope names its import")
        #expect(await throwsAny("UPDATE preview_build_jobs SET scope_count = NULL WHERE job_id = ?", [previewBlob]),
                "a selection scope has a count")
        #expect(await throwsAny("UPDATE preview_build_jobs SET user_paused = 2 WHERE job_id = ?", [previewBlob]))
        #expect(await throwsAny("INSERT INTO preview_build_scope VALUES(?, 0, ?)", [previewBlob, Data(catalog.variants[1].networkOrderBytes)]),
                "(job, ordinal) is unique")
        #expect(await throwsAny("UPDATE jobs SET state = 'discovering' WHERE job_id = ?", [previewBlob]), "only imports discover")
    }

    @Test("Import and export queries ignore preview jobs (reconcile, recent jobs, next queued export)")
    func isolationFromOtherKinds() async throws {
        let catalog = try await S05.catalog("s07-isolation", photos: 2)
        defer { catalog.workspace.remove() }
        let importJob = try await S07.importJob(catalog)
        let preview = try await S07.create(catalog, importJob: importJob).jobID
        _ = try await catalog.store.beginPreviewBuildJob(preview)
        _ = try await catalog.store.markInterruptedJobs(commandID: CommandID())
        #expect(try await catalog.store.previewBuildJob(preview)?.state == .running, "import reconciliation leaves preview jobs alone")
        #expect(try await catalog.store.recentImportJobs(limit: 10).map(\.jobID) == [importJob])
        #expect(try await catalog.store.nextQueuedExportJob() == nil)
        _ = try await catalog.store.markInterruptedExportJobs(commandID: CommandID())
        #expect(try await catalog.store.previewBuildJob(preview)?.state == .running, "export reconciliation leaves preview jobs alone")
        _ = try await catalog.store.interruptPreviewBuildJobs()
        let verification = try S05.verify(catalog.paths, extra: CurrentSchema.verifierArguments + ["--no-active-jobs"])
        #expect(verification.passed, "verifier (V26, V73): \(verification.failed) \(verification.output.prefix(800))")
    }
}
