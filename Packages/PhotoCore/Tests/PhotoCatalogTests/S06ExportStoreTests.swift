import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// Builders for the S06 store tests: export jobs over photos imported through the production
/// registration path (S05's catalog builder), with real intents and canonical hashes.
enum S06 {
    static let rootID = try! OutputRootID(string: "0e000000-0000-4000-8000-000000000001")

    static func newRoot(_ id: OutputRootID = rootID, name: String = "Exports") -> NewOutputRoot {
        NewOutputRoot(rootID: id, bookmark: Data([1, 2, 3]), volumeUUID: "TEST-VOLUME", displayName: name)
    }

    static func plan(_ catalog: S05.Catalog, photo: Int, stem: String? = nil, format: ExportFormat = .jpeg, skipped: Bool = false,
                     revision: RevisionID? = nil, recipeHash: SHA256Digest? = nil) -> ExportItemPlan {
        let registration = catalog.photos[photo]
        return ExportItemPlan(
            variantID: registration.variantID, revisionID: revision ?? registration.revisionID, recipeHash: recipeHash ?? registration.recipeHash,
            sourceHash: registration.sourceHash, dependencyHash: S03.digest(seed: 900 + photo), settingsHash: S03.digest(seed: 800),
            stem: stem ?? "IMG_\(photo)", fileExtension: format.fileExtension, skipped: skipped
        )
    }

    @discardableResult
    static func enqueue(
        _ catalog: S05.Catalog, plans: [ExportItemPlan], format: ExportFormat = .jpeg, occupied: Set<String> = [],
        root: OutputRootID = rootID, newRoot: NewOutputRoot? = S06.newRoot(), commandID: CommandID = CommandID(), jobID: JobID = JobID()
    ) async throws -> ExportEnqueueResult {
        let settings = ExportSettings(format: format)
        let intent = ExportJobIntent(
            jobID: jobID, settings: settings, destinationRootID: root, destinationName: "Exports", targetCount: plans.count,
            outputCount: plans.filter { !$0.skipped }.count, targetManifestHash: S03.digest(seed: 700), recipeChoice: .currentSaved
        )
        let bytes = try CanonicalJSON.encode(intent)
        return try await catalog.store.enqueueExport(ExportEnqueue(
            commandID: commandID, jobID: jobID, intent: intent, intentBytes: bytes,
            intentHash: try S03.sha256(bytes, workspace: catalog.workspace), rootID: root, newRoot: newRoot, items: plans,
            occupiedKeys: occupied
        ))
    }

    static func facts(_ seed: Int, depth: Int = 8) throws -> ExportOutputFacts {
        ExportOutputFacts(outputHash: S03.digest(seed: seed), byteCount: 1000, width: 64, height: 48, bitDepth: depth,
                          provenance: try CanonicalJSON.encode(["decoderVersion": "8", "encoder": "imageio.jpeg/test"]))
    }

    static func items(_ catalog: S05.Catalog, _ job: JobID) async throws -> [ExportItemRecord] {
        try await catalog.store.exportItems(job: job, after: nil, limit: 1000)
    }
}

/// S06 catalog tests (brief section 6.2): T3 the v5→v6 migration, T4 constraints, T5 the state
/// machine, T6 the store side of reconciliation, T7 import queries ignore export jobs.
@Suite("S06 export store: migration v6, constraints, state machine, reconciliation, import isolation", .serialized)
struct S06ExportStoreTests {
    // MARK: T3 migration v6

    static func rows(_ queue: DatabaseQueue, _ sql: String) async throws -> [[DatabaseValue]] {
        try await queue.read { db in try Row.fetchAll(db, sql: sql).map { row in Array(row.databaseValues) } }
    }

    @Test("T3: v5→v6 on a copy of v5-populated: import jobs and items identical, foreign_key_check empty, golden v6, versions agree")
    func migrateV5() async throws {
        let workspace = try TestWorkspace("s06-t3")
        defer { workspace.remove() }
        let (paths, _) = try workspace.makePackage("V5")
        try loadFixture("v5-populated.sql", into: paths)
        let queue = try DatabaseQueue(path: paths.databaseURL.path(percentEncoded: false))
        let jobsBefore = try await Self.rows(queue, "SELECT * FROM jobs ORDER BY job_id")
        let itemsBefore = try await Self.rows(queue, "SELECT * FROM import_items ORDER BY job_id, ordinal")
        let otherTables = ["assets", "variants", "revisions", "history_events", "commands", "backup_manifests", "backup_settings", "source_roots"]
        let countsBefore = try await queue.read { db in try otherTables.map { try Int.fetchOne(db, sql: "SELECT count(*) FROM \($0)") ?? -1 } }
        #expect(jobsBefore.count == 2 && itemsBefore.count == 5)
        try CatalogSchema.production.makeMigrator(bootstrap: nil).migrate(queue)
        let jobsAfter = try await Self.rows(queue, "SELECT * FROM jobs ORDER BY job_id")
        let itemsAfter = try await Self.rows(queue, "SELECT * FROM import_items ORDER BY job_id, ordinal")
        let facts = try await queue.read { db -> ([Int], Int, [String], [Int64], String, String) in
            let counts = try otherTables.map { try Int.fetchOne(db, sql: "SELECT count(*) FROM \($0)") ?? -1 }
            let fk = try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").count
            let applied = try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier")
            let versions = try Row.fetchOne(db, sql: "SELECT schema_version, min_reader, min_writer FROM catalog_info").map {
                [$0[0] as Int64, $0[1] as Int64, $0[2] as Int64]
            } ?? []
            let jobsSQL = try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE name = 'jobs'") ?? ""
            return (counts, fk, applied, versions, try SchemaSnapshot.render(db), jobsSQL)
        }
        try queue.close()
        #expect(jobsAfter == jobsBefore, "import jobs carried over column for column")
        // Batch B1-H: v11 (S19d) appended three columns to import_items (pair_key, phase, options_note)
        // with NULL / 0 / NULL for existing rows: the columns that existed are unchanged.
        let width = itemsBefore.first?.count ?? 0
        #expect(itemsAfter.map { Array($0.prefix(width)) } == itemsBefore, "import items unchanged")
        #expect(itemsAfter.allSatisfy { $0.count == width + 3 }, "v11's three columns follow")
        #expect(facts.0 == countsBefore, "every other row intact")
        #expect(facts.1 == 0, "foreign_key_check is empty after the rebuild")
        #expect(facts.2 == CatalogSchema.currentIdentifiers && facts.3 == CatalogSchema.currentVersions)
        #expect(facts.4 == (try String(contentsOf: fixturesFolder.appending(path: "schema-v\(CatalogSchema.supportedWriterLevel).sql"), encoding: .utf8)))
        #expect(facts.5.contains("'queued'") && facts.5.contains("length(kind) BETWEEN 1 AND 64") && !facts.5.contains("kind IN"),
                "jobs.kind is an open, bounded token: no closed list of kinds (orchestrator note 2026-10-02)")
    }

    @Test("T3: an injected failure inside the v6 step leaves the v5 catalog intact (old jobs table, no export tables)")
    func failedV6LeavesV5() async throws {
        let workspace = try TestWorkspace("s06-t3-fail")
        defer { workspace.remove() }
        let (paths, _) = try workspace.makePackage("Fail")
        try loadFixture("v5-populated.sql", into: paths)
        let queue = try DatabaseQueue(path: paths.databaseURL.path(percentEncoded: false))
        let before = try await Self.rows(queue, "SELECT * FROM jobs ORDER BY job_id")
        struct InjectedFailure: Error {}
        let failing = CatalogSchema(migrations: [
            CatalogSchema.v1Migration(), CatalogSchema.v2Migration(), CatalogSchema.v3Migration(), CatalogSchema.v4Migration(),
            CatalogSchema.v5Migration(), CatalogSchema.v6Migration(failureInjection: { _ in throw InjectedFailure() }),
        ])
        #expect(throws: (any Error).self) { try failing.makeMigrator(bootstrap: nil).migrate(queue) }
        let state = try await queue.read { db -> (Int64, [String], Int, String, Bool) in
            (try Int64.fetchOne(db, sql: "SELECT schema_version FROM catalog_info") ?? -1,
             try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier"),
             try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master WHERE name IN ('job_items','output_roots','jobs_v6')") ?? -1,
             try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE name = 'jobs'") ?? "",
             try Bool.fetchOne(db, sql: "PRAGMA foreign_keys") ?? false)
        }
        let after = try await Self.rows(queue, "SELECT * FROM jobs ORDER BY job_id")
        try queue.close()
        #expect(state.0 == 5 && state.1 == ["v1", "v2", "v3", "v4", "v5"] && state.2 == 0)
        #expect(state.3.contains("kind IN ('import')"), "the v2 jobs table is still in place")
        #expect(state.4, "foreign keys are on again after the deferred step")
        #expect(after == before)
    }

    @Test("T3/A4: the verified-backup migration of v5-populated reaches v6; writable open offers exports and the old import jobs")
    func maintenanceMigrateV5() async throws {
        let workspace = try TestWorkspace("s06-t3-maintenance")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage("V5 Populated")
        try loadFixture("v5-populated.sql", into: paths)
        try S05bCatalogTests.manifest(paths)
        let maintenance = GRDBCatalogMaintenance()
        let facts = try await maintenance.inspect(paths)
        #expect(facts.state == .pendingMigration && facts.schemaVersion == 5 && facts.currentVersion == Int64(CurrentSchema.version) && facts.committedSequence.rawValue == 11)
        // A v5 catalog does not open writable in a v6 build before its backup and migration.
        let refused = await caughtPhotoErrorAsync {
            _ = try await GRDBCatalogStoreFactory().openCatalog(in: paths, request: .writable, lease: lease)
        }
        #expect(refused?.detail == .migrationRequiresBackup)
        let backupID = BackupID()
        let record = PreMigrationRecord(
            backupID: backupID, setName: BackupSetName(createdAt: Date(), backupID: backupID), destinationDisplay: "Backup Disk",
            sourceSequence: 11, sourceSchemaVersion: 5, databaseBytes: 4096, databaseSHA256: try S05bCatalogTests.digest(1),
            manifestSHA256: try S05bCatalogTests.digest(2), artifactCount: 0, artifactBytes: 0,
            startedAt: Date(timeIntervalSince1970: 1_759_300_000), finishedAt: Date(timeIntervalSince1970: 1_759_300_010)
        )
        let result = try await maintenance.migrate(paths, lease: lease, backup: record)
        #expect(result.fromVersion == 5 && result.toVersion == CatalogSchema.supportedWriterLevel)
        let store = try await GRDBCatalogStoreFactory().openCatalog(in: paths, request: .writable, lease: lease)
        #expect(Int64(store.summary.schemaVersion.rawValue) == CatalogSchema.supportedWriterLevel && store.exportStore != nil)
        // The v2-era fixture job's intent lacks the "v" key real S03 intents carry (a fixture
        // defect since S05, recorded in the S06 phase-2 report), so the import jobs are counted
        // in SQL and only the S05b-era job (complete intent) is read through the import store.
        let gs = store as! GRDBCatalogStore
        #expect(try await S05.count(gs, "jobs", where: "kind = 'import'") == 2)
        let interrupted = try JobID(string: "20000000-0000-4000-8000-000000000002")
        #expect(try await store.importStore?.importJobSummary(job: interrupted)?.state == .interrupted)
        #expect(try await store.exportStore?.recentExportJobs(limit: 10).isEmpty == true)
        try await store.close()
        let verification = try S05.verify(paths, extra: CurrentSchema.verifierArguments)
        #expect(verification.passed, "verifier: \(verification.failed) \(verification.output.prefix(600))")
    }

    // MARK: T4 constraints

    @Test("T4: every export CHECK, the composite revision FK, the name reservation and UNIQUE(job, variant, config)")
    func constraints() async throws {
        let catalog = try await S05.catalog("s06-t4", photos: 2)
        defer { catalog.workspace.remove() }
        let first = try await S06.enqueue(catalog, plans: [S06.plan(catalog, photo: 0), S06.plan(catalog, photo: 1)])
        let job = first.summary.jobID
        let other = catalog.photos[1]
        // GRDB errors are DatabaseErrors here (no PhotoError mapping): count any thrown error.
        func throwsAny(_ sql: String, _ arguments: StatementArguments = []) async -> Bool {
            do {
                try await catalog.store.pool.write { db in try db.execute(sql: sql, arguments: arguments) }
                return false
            } catch {
                return true
            }
        }
        let jobBlob = Data(job.uuid.uuidBytes)
        #expect(await throwsAny("UPDATE job_items SET state = 'bogus' WHERE job_id = ?", [jobBlob]), "unknown item state")
        #expect(await throwsAny("UPDATE job_items SET state = 'promoting' WHERE job_id = ? AND item_id = 0", [jobBlob]), "promoting needs facts")
        #expect(await throwsAny("UPDATE job_items SET state = 'failed' WHERE job_id = ? AND item_id = 0", [jobBlob]), "failed needs an outcome code")
        #expect(await throwsAny("""
            UPDATE job_items SET state = 'succeeded', output_hash = zeroblob(32), output_bytes = 1, output_width = 1, output_height = 1,
                   output_bit_depth = 12, provenance = '{}' WHERE job_id = ? AND item_id = 0
            """, [jobBlob]), "12-bit outputs are not allowed")
        #expect(!(await throwsAny("""
            UPDATE job_items SET state = 'succeeded', output_hash = zeroblob(32), output_bytes = 1, output_width = 1, output_height = 1,
                   output_bit_depth = 10, provenance = '{}' WHERE job_id = ? AND item_id = 0
            """, [jobBlob])), "10-bit is allowed for S21")
        #expect(await throwsAny("UPDATE job_items SET revision_id = ? WHERE job_id = ? AND item_id = 0",
                                [Data(other.revisionID.uuid.uuidBytes), jobBlob]), "a revision of another variant breaks the composite FK")
        #expect(await throwsAny("""
            INSERT INTO job_items SELECT job_id, 2, role, randomblob(16), variant_id, revision_id, recipe_hash, source_hash, dependency_hash,
                   config_index, settings_hash, output_root_id, output_subpath, 'other.jpg', randomblob(32), NULL, 'pending', 0, NULL, NULL, NULL,
                   NULL, NULL, NULL, NULL, NULL FROM job_items WHERE job_id = ? AND item_id = 1
            """, [jobBlob]), "UNIQUE(job_id, variant_id, config_index)")
        #expect(await throwsAny("""
            INSERT INTO job_items SELECT job_id, 2, role, randomblob(16), variant_id, revision_id, recipe_hash, source_hash, dependency_hash,
                   1, settings_hash, output_root_id, output_subpath, 'x.jpg', (SELECT output_key FROM job_items WHERE job_id = ? AND item_id = 1),
                   NULL, 'pending', 0, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL FROM job_items WHERE job_id = ? AND item_id = 1
            """, [jobBlob, jobBlob]), "two open items cannot reserve one name in one root")
        #expect(await throwsAny("UPDATE jobs SET state = 'discovering' WHERE job_id = ?", [jobBlob]), "an export job never discovers")
        #expect(await throwsAny("UPDATE jobs SET kind = '' WHERE job_id = ?", [jobBlob]), "an empty job kind")
        #expect(await throwsAny("UPDATE jobs SET kind = ? WHERE job_id = ?", [String(repeating: "k", count: 65), jobBlob]), "a 65-character job kind")
        #expect(await throwsAny("UPDATE jobs SET kind = zeroblob(6) WHERE job_id = ?", [jobBlob]), "a non-text job kind")
        #expect(await throwsAny("UPDATE job_items SET name_suffix = 1 WHERE job_id = ?", [jobBlob]), "suffix starts at 2")
        // A second job with the same stems gets -2 names, never the same name: IMG_1 by the pending
        // item's reservation, IMG_0 (its item is succeeded above) by the file in the listing.
        let second = try await S06.enqueue(catalog, plans: [S06.plan(catalog, photo: 0), S06.plan(catalog, photo: 1)],
                                           occupied: [OutputNaming.collisionKey("IMG_0.jpg")], newRoot: nil)
        let names = try await S06.items(catalog, second.summary.jobID).map(\.outputName)
        #expect(names == ["IMG_0-2.jpg", "IMG_1-2.jpg"])
    }

    // MARK: T5 state machine

    @Test("T5: enqueue is idempotent by command ID; another intent under the same ID is invalidInput; names avoid the listing")
    func enqueueIdempotency() async throws {
        let catalog = try await S05.catalog("s06-t5-enqueue", photos: 3)
        defer { catalog.workspace.remove() }
        let command = CommandID()
        let job = JobID()
        let plans = [S06.plan(catalog, photo: 0), S06.plan(catalog, photo: 1, skipped: true), S06.plan(catalog, photo: 2)]
        let occupied: Set<String> = [OutputNaming.collisionKey("img_0.JPG")]
        let first = try await S06.enqueue(catalog, plans: plans, occupied: occupied, commandID: command, jobID: job)
        #expect(!first.replayed && first.summary.state == .queued && first.summary.counts.total == 3 && first.summary.counts.skipped == 1)
        let again = try await S06.enqueue(catalog, plans: plans, occupied: occupied, commandID: command, jobID: job)
        #expect(again.replayed && again.summary.jobID == job)
        #expect(try await S05.count(catalog.store, "jobs", where: "kind = 'export'") == 1, "no second job")
        let conflicting = await caughtPhotoErrorAsync {
            _ = try await S06.enqueue(catalog, plans: Array(plans.prefix(1)), commandID: command, jobID: job)
        }
        #expect(conflicting?.code == .invalidInput)
        let items = try await S06.items(catalog, job)
        #expect(items.map(\.outputName) == ["IMG_0-2.jpg", "IMG_1.jpg", "IMG_2.jpg"], "a listed file takes the -2 suffix")
        #expect(items.map(\.state) == [.pending, .skipped, .pending] && items.map(\.itemID) == [0, 1, 2])
        #expect(items[0].nameSuffix == 2 && items[2].nameSuffix == nil)
        let record = try await catalog.store.exportJobIntent(job: job)
        #expect(record?.targetCount == 3 && record?.outputCount == 2)
    }

    @Test("T5: cancel bumps the generation, closes pending items and the accept point refuses; retry keeps the names; counts reconcile")
    func cancelAndRetry() async throws {
        let catalog = try await S05.catalog("s06-t5-cancel", photos: 3)
        defer { catalog.workspace.remove() }
        let job = try await S06.enqueue(catalog, plans: (0..<3).map { S06.plan(catalog, photo: $0) }).summary.jobID
        let generation = try await catalog.store.beginExportJob(job)
        #expect(generation == 0)
        #expect(try await catalog.store.acceptExportOutput(job: job, generation: 0, itemID: 0, attempt: 0, facts: S06.facts(1)))
        _ = try await catalog.store.completeExportOutput(job: job, itemID: 0, note: nil)
        let cancelled = try await catalog.store.cancelExportJob(ExportJobCommand(jobID: job))
        #expect(cancelled.state == .cancelled && cancelled.generation == 1)
        #expect(cancelled.counts.succeeded == 1 && cancelled.counts.cancelled == 2 && cancelled.counts.identityHolds)
        // An item still in heavy work reaches its accept point after the cancel: nothing commits.
        #expect(try await catalog.store.acceptExportOutput(job: job, generation: 0, itemID: 1, attempt: 0, facts: S06.facts(2)) == false)
        #expect(try await catalog.store.acceptExportOutput(job: job, generation: 1, itemID: 1, attempt: 0, facts: S06.facts(2)) == false,
                "cancelled items are not pending")
        let namesBefore = try await S06.items(catalog, job).map(\.outputName)
        let retried = try await catalog.store.retryExportJob(ExportJobCommand(jobID: job), occupiedKeys: [OutputNaming.collisionKey("IMG_0.jpg")])
        #expect(retried.state == .queued && retried.generation == 2 && retried.retryCount == 1)
        let items = try await S06.items(catalog, job)
        #expect(items.map(\.outputName) == namesBefore, "captured names kept (the listing holds only the succeeded output)")
        #expect(items.map(\.state) == [.succeeded, .pending, .pending] && items.map(\.attempt) == [0, 1, 1], "succeeded never reruns")
        let generation2 = try await catalog.store.beginExportJob(job)
        #expect(generation2 == 2)
        #expect(try await catalog.store.acceptExportOutput(job: job, generation: 2, itemID: 1, attempt: 0, facts: S06.facts(3)) == false,
                "a stale attempt cannot accept")
        #expect(try await catalog.store.acceptExportOutput(job: job, generation: 2, itemID: 1, attempt: 1, facts: S06.facts(3)))
        let promoting = try await catalog.store.promotingExportItems()
        #expect(promoting.map(\.itemID) == [1])
        // A cancel after SP7: the promoting item completes, the pending one is cancelled.
        let late = try await catalog.store.cancelExportJob(ExportJobCommand(jobID: job))
        #expect(late.counts.promoting == 1 && late.counts.pending == 0)
        let completed = try await catalog.store.completeExportOutput(job: job, itemID: 1, note: nil)
        #expect(completed.state == .succeeded && completed.outputHash == S03.digest(seed: 3) && completed.outputWidth == 64)
        let final = try #require(try await catalog.store.exportJobSummary(job: job))
        #expect(final.counts.succeeded == 2 && final.counts.cancelled == 1 && final.counts.identityHolds)
    }

    @Test("T5: a retried cancelled item whose name was taken meanwhile gets the next suffix; EEXIST reallocation too")
    func retryRenames() async throws {
        let catalog = try await S05.catalog("s06-t5-rename", photos: 2)
        defer { catalog.workspace.remove() }
        let job = try await S06.enqueue(catalog, plans: [S06.plan(catalog, photo: 0), S06.plan(catalog, photo: 1)]).summary.jobID
        _ = try await catalog.store.cancelExportJob(ExportJobCommand(jobID: job))
        // Another job now reserves IMG_0.jpg (the cancelled item released it).
        let other = try await S06.enqueue(catalog, plans: [S06.plan(catalog, photo: 0)], newRoot: nil)
        #expect(try await S06.items(catalog, other.summary.jobID).map(\.outputName) == ["IMG_0.jpg"])
        _ = try await catalog.store.retryExportJob(ExportJobCommand(jobID: job), occupiedKeys: [OutputNaming.collisionKey("IMG_1.jpg")])
        let items = try await S06.items(catalog, job)
        #expect(items.map(\.outputName) == ["IMG_0-2.jpg", "IMG_1-2.jpg"], "reserved and listed names both move on")
        let generation = try await catalog.store.beginExportJob(job)
        #expect(try await catalog.store.acceptExportOutput(job: job, generation: generation, itemID: 0, attempt: 1, facts: S06.facts(4)))
        let renamed = try await catalog.store.reallocateExportName(job: job, itemID: 0, occupiedKeys: [OutputNaming.collisionKey("IMG_0-3.jpg")])
        #expect(renamed == "IMG_0-4.jpg", "EEXIST at the rename: the next free suffix after the taken ones")
        #expect(try await S06.items(catalog, job).first?.nameSuffix == 4)
    }

    @Test("T5: a job-level stop (disk full) leaves the rest pending; Retry continues; completion needs no open items")
    func stopAndComplete() async throws {
        let catalog = try await S05.catalog("s06-t5-stop", photos: 3)
        defer { catalog.workspace.remove() }
        let job = try await S06.enqueue(catalog, plans: (0..<3).map { S06.plan(catalog, photo: $0, format: .tiff) }, format: .tiff).summary.jobID
        let generation = try await catalog.store.beginExportJob(job)
        #expect(try await catalog.store.acceptExportOutput(job: job, generation: generation, itemID: 0, attempt: 0, facts: S06.facts(5, depth: 16)))
        _ = try await catalog.store.completeExportOutput(job: job, itemID: 0, note: nil)
        #expect(try await catalog.store.failExportItem(job: job, generation: generation, itemID: 1, attempt: 0, code: .diskFull,
                                                       detail: "The destination disk is full. Free space, then Retry."))
        let stopped = try await catalog.store.stopExportJob(job: job, generation: generation, code: .diskFull)
        #expect(stopped.state == .failed && stopped.errorCode == .diskFull && stopped.counts.pending == 1 && stopped.counts.failed == 1)
        #expect(await caughtPhotoErrorAsync { _ = try await catalog.store.completeExportJob(job: job, generation: generation) }?.code == .invalidInput)
        let retried = try await catalog.store.retryExportJob(ExportJobCommand(jobID: job), occupiedKeys: [OutputNaming.collisionKey("IMG_0.tif")])
        #expect(retried.state == .queued && retried.counts.pending == 2 && retried.errorCode == nil)
        let g2 = try await catalog.store.beginExportJob(job)
        for item in [1, 2] {
            let attempt = try await S06.items(catalog, job)[item].attempt
            #expect(try await catalog.store.acceptExportOutput(job: job, generation: g2, itemID: Int64(item), attempt: attempt,
                                                               facts: S06.facts(10 + item, depth: 16)))
            _ = try await catalog.store.completeExportOutput(job: job, itemID: Int64(item), note: nil)
        }
        let done = try await catalog.store.completeExportJob(job: job, generation: g2)
        #expect(done.state == .completed && done.counts.succeeded == 3 && done.counts.identityHolds)
    }

    @Test("T5: interrupted at open, Resume queues again, Discard cancels; retrying one failed row")
    func interruptResumeDiscard() async throws {
        let catalog = try await S05.catalog("s06-t5-resume", photos: 2)
        defer { catalog.workspace.remove() }
        let a = try await S06.enqueue(catalog, plans: [S06.plan(catalog, photo: 0)]).summary.jobID
        let b = try await S06.enqueue(catalog, plans: [S06.plan(catalog, photo: 1)], newRoot: nil).summary.jobID
        let generation = try await catalog.store.beginExportJob(a)
        let interrupted = try await catalog.store.markInterruptedExportJobs(commandID: CommandID())
        #expect(Set(interrupted) == [a, b], "running and queued export jobs")
        let stateA = try await catalog.store.exportJobState(a)
        #expect(stateA?.state == .interrupted && stateA?.generation == generation + 1)
        #expect(try await catalog.store.markInterruptedExportJobs(commandID: CommandID()).isEmpty)
        let resumed = try await catalog.store.resumeExportJob(ExportJobCommand(jobID: a))
        #expect(resumed.state == .queued && resumed.generation == generation + 2)
        #expect(try await catalog.store.nextQueuedExportJob() == a)
        let discarded = try await catalog.store.discardExportJob(ExportJobCommand(jobID: b))
        #expect(discarded.state == .cancelled && discarded.counts.cancelled == 1)
        let g = try await catalog.store.beginExportJob(a)
        #expect(try await catalog.store.failExportItem(job: a, generation: g, itemID: 0, attempt: 0, code: .sourceUnavailable, detail: "offline"))
        _ = try await catalog.store.completeExportJob(job: a, generation: g)
        let again = try await catalog.store.retryExportItem(ExportJobCommand(jobID: a), itemID: 0, occupiedKeys: [])
        #expect(again.state == .queued && again.counts.pending == 1)
    }

    // MARK: T6 store side of reconciliation

    @Test("T6: a promoting row settles to succeeded (final present with its hash) or back to pending with a fresh attempt")
    func promotingResolution() async throws {
        let catalog = try await S05.catalog("s06-t6", photos: 2)
        defer { catalog.workspace.remove() }
        let job = try await S06.enqueue(catalog, plans: [S06.plan(catalog, photo: 0), S06.plan(catalog, photo: 1)]).summary.jobID
        let generation = try await catalog.store.beginExportJob(job)
        for item in [0, 1] {
            #expect(try await catalog.store.acceptExportOutput(job: job, generation: generation, itemID: Int64(item), attempt: 0, facts: S06.facts(20 + item)))
        }
        _ = try await catalog.store.markInterruptedExportJobs(commandID: CommandID())
        try await catalog.store.resolvePromotingItem(job: job, itemID: 0, resolution: .succeeded)
        try await catalog.store.resolvePromotingItem(job: job, itemID: 1, resolution: .pending)
        let items = try await S06.items(catalog, job)
        #expect(items[0].state == .succeeded && items[0].outputHash == S03.digest(seed: 20))
        #expect(items[1].state == .pending && items[1].outputHash == nil && items[1].attempt == 1 && items[1].outputBytes == nil)
        #expect(try await catalog.store.promotingExportItems().isEmpty)
    }

    // MARK: T7 import isolation (C6-2)

    @Test("T7: import queries and reconciliation ignore export jobs; export reconciliation ignores import jobs")
    func importIgnoresExport() async throws {
        let catalog = try await S05.catalog("s06-t7", photos: 1)
        defer { catalog.workspace.remove() }
        let exportJob = try await S06.enqueue(catalog, plans: [S06.plan(catalog, photo: 0)]).summary.jobID
        _ = try await catalog.store.beginExportJob(exportJob)
        // An import job left discovering (a crash during discovery).
        let importJob = try await S03.startJob(catalog.store, workspace: catalog.workspace)
        #expect(try await catalog.store.markInterruptedJobs(commandID: CommandID()) == [importJob.id], "only the import job")
        #expect(try await catalog.store.exportJobState(exportJob)?.state == .running, "the export job is untouched by import reconciliation")
        #expect(try await catalog.store.importJobSummary(job: exportJob) == nil)
        #expect(try await catalog.store.importJobIntent(job: exportJob) == nil)
        #expect(try await catalog.store.recentImportJobs(limit: 10).map(\.jobID).contains(exportJob) == false)
        #expect(await caughtPhotoErrorAsync { _ = try await catalog.store.cancelImportJob(ImportJobCommand(jobID: exportJob)) }?.code == .invalidInput)
        #expect(await caughtPhotoErrorAsync { _ = try await catalog.store.resumeImportJob(ImportJobCommand(jobID: exportJob)) }?.code == .invalidInput)
        #expect(await caughtPhotoErrorAsync { _ = try await catalog.store.retryFailedItems(ImportJobCommand(jobID: exportJob)) }?.code == .invalidInput)
        #expect(try await catalog.store.exportJobState(exportJob)?.state == .running)
        // And the other way round.
        let resumedImport = try await catalog.store.resumeImportJob(ImportJobCommand(jobID: importJob.id))
        #expect(resumedImport.state == .discovering)
        #expect(try await catalog.store.markInterruptedExportJobs(commandID: CommandID()) == [exportJob])
        #expect(try await catalog.store.importJobSummary(job: importJob.id)?.state == .discovering, "export reconciliation leaves imports")
        #expect(try await catalog.store.exportJobSummary(job: importJob.id) == nil)
        #expect(catalog.store.librarySupport == .supported, "schema 6 keeps the Library")
    }

    // MARK: Restore allow-list per version (orchestrator note after the S06 pre-build review)

    @Test("Restore allow-list: one row per registered migration; each version's schema equals its golden file; a backup of every version restores")
    func restoreAllowListPerVersion() async throws {
        let versions = CatalogSchema.production.migrations.map { Int64($0.version.rawValue) }
        #expect(BackupSchemaGuard.restorableVersions.keys.sorted() == versions, "every migration slice adds its row (v7–v11 …)")
        #expect(BackupSchemaGuard.expected.keys.sorted() == versions)
        // The allow-listed objects of each version are exactly the golden schema of that version.
        for version in versions {
            let queue = try DatabaseQueue()
            let golden = try String(contentsOf: fixturesFolder.appending(path: "schema-v\(version).sql"), encoding: .utf8)
            var objects: [String] = []
            // Tables first (the golden lists objects by type, so indexes and triggers come earlier).
            let statements = golden.split(separator: "\n").filter { $0.hasPrefix("CREATE ") }
            for line in statements.filter({ $0.hasPrefix("CREATE TABLE") }) + statements.filter({ !$0.hasPrefix("CREATE TABLE") }) {
                try await queue.write { db in try db.execute(sql: String(line)) }
            }
            objects = try await queue.read { db in try BackupSchemaGuard.objects(db) }
            #expect(objects == BackupSchemaGuard.expected[version], "schema v\(version) equals schema-v\(version).sql")
        }
        // A backup database of each version (a `vN-populated.sql` fixture for every version below the
        // current one; the newest a real snapshot copy holding an export job) passes the guard, inspects
        // and finalizes as a restored catalog of that version. v6 is the S06-era fixture (its export job
        // and items kept). A migration slice adds the fixture of the version before its own.
        let workspace = try TestWorkspace("s06-restore-allow-list")
        defer { workspace.remove() }
        let maintenance = GRDBCatalogMaintenance()
        var restored: [Int64: Int64] = [:]
        for version in 1..<Int(CatalogSchema.supportedWriterLevel) {
            let (paths, _) = try workspace.makePackage("V\(version)")
            try loadFixture("v\(version)-populated.sql", into: paths)
            let facts = try await maintenance.inspectBackupDatabase(at: paths.databaseURL)
            let result = try await maintenance.finalizeRestoredDatabase(at: paths.databaseURL, RestoreFinalization(
                newCatalogID: CatalogID(), restoreID: RestoreID(), sourceCatalogID: CatalogID(), sourceBackupID: BackupID(),
                sourceSequence: facts.committedSequence, recordedAt: Date()
            ))
            restored[Int64(version)] = result.schemaVersion
            if version == 6 {
                let kept = try independentQuery(paths.databaseURL, "SELECT (SELECT count(*) FROM jobs WHERE kind = 'export'), (SELECT count(*) FROM job_items)")
                #expect(kept.rows == [["1", "2"]], "the restored v6 catalog keeps its export job and items")
            }
        }
        let current = CatalogSchema.supportedWriterLevel
        let catalog = try await S05.catalog("s06-restore-current", photos: 2)
        defer { catalog.workspace.remove() }
        let job = try await S06.enqueue(catalog, plans: [S06.plan(catalog, photo: 0), S06.plan(catalog, photo: 1)]).summary.jobID
        let destination = workspace.url("current-set.sqlite")
        #expect(FileManager.default.createFile(atPath: destination.path(percentEncoded: false), contents: nil))
        let run = S05bCatalogTests.start()
        _ = try await catalog.store.pinAndCopySnapshot(run, into: destination, pagesPerStep: 256, shouldContinue: { _ in true }, atFirstStep: {})
        try await catalog.store.close()
        let facts = try await maintenance.inspectBackupDatabase(at: destination)
        let result = try await maintenance.finalizeRestoredDatabase(at: destination, RestoreFinalization(
            newCatalogID: CatalogID(), restoreID: RestoreID(), sourceCatalogID: catalog.store.summary.catalogID, sourceBackupID: run.backupID,
            sourceSequence: facts.committedSequence, recordedAt: Date()
        ))
        restored[current] = result.schemaVersion
        #expect(restored == Dictionary(uniqueKeysWithValues: versions.map { ($0, $0) }), "every registered version restores as itself")
        let items = try independentQuery(destination, "SELECT count(*) FROM job_items WHERE job_id = X'\(job.networkOrderBytes.map { String(format: "%02X", $0) }.joined())'")
        #expect(items.rows == [["2"]], "the restored current-schema catalog keeps its export job and items")
    }

    // MARK: Open job kinds (orchestrator note 2026-10-02)

    @Test("jobs.kind: the bounded text rule; a kind from a newer build is stored without a rebuild and ignored by import and export")
    func openJobKinds() async throws {
        for kind in ["import", "export", "previewBuild", "denoise.batch", String(repeating: "k", count: 64)] {
            #expect(JobKindName.isValid(kind), "\(kind)")
        }
        for kind in ["", "Export", "1pass", "a b", "auto-tone", "ünicode", String(repeating: "k", count: 65)] {
            #expect(!JobKindName.isValid(kind), "\(kind)")
        }
        #expect(caughtPhotoError { try JobKindName.validate("") }?.code == .invalidInput)
        let catalog = try await S05.catalog("s06-open-kinds", photos: 1)
        defer { catalog.workspace.remove() }
        let exportJob = try await S06.enqueue(catalog, plans: [S06.plan(catalog, photo: 0)]).summary.jobID
        let future = JobID()
        try await catalog.store.pool.write { db in
            let command = CommandID()
            let sequence = try CommandLedger.insert(db, id: command, kind: "denoise.start", intent: Data("{}".utf8), result: Data("{}".utf8))
            try db.execute(
                sql: """
                    INSERT INTO jobs(job_id, kind, state, generation, intent, intent_hash, priority, enqueue_sequence,
                                     start_command_id, error_code, retry_count, discovery_complete)
                    VALUES(?, 'denoise.batch', 'queued', 0, X'7B7D', zeroblob(32), 0, ?, ?, NULL, 0, 1)
                    """,
                arguments: [Data(future.uuid.uuidBytes), sequence.rawValue, Data(command.uuid.uuidBytes)]
            )
        }
        #expect(try await catalog.store.nextQueuedExportJob() == exportJob, "export ignores the newer kind")
        #expect(try await catalog.store.exportJobSummary(job: future) == nil)
        #expect(try await catalog.store.importJobSummary(job: future) == nil)
        #expect(try await catalog.store.recentExportJobs(limit: 10).map(\.jobID) == [exportJob])
        #expect(try await catalog.store.markInterruptedExportJobs(commandID: CommandID()) == [exportJob])
        #expect(try await S05.count(catalog.store, "jobs", where: "kind = 'denoise.batch' AND state = 'queued'") == 1, "left as written")
    }
}

private extension UUID {
    var uuidBytes: [UInt8] { withUnsafeBytes(of: uuid) { Array($0) } }
}
