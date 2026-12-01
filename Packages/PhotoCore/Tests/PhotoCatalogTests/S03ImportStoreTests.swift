import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// S03 brief section 6: I1 (migration v2), I3 (registration transaction), I4 (command
/// retry), store halves of I5 (cancel), I7 (duplicate/provenance lookups) and I8
/// (reservation keys), plus the grid queries.
@Suite("S03 catalog: migration v2, import jobs, registration, library queries", .serialized)
struct S03ImportStoreTests {
    // MARK: I1 migration v2

    @Test("I1: a populated v1 catalog is refused writable with bytes unchanged, opens read-only, Library needs migration")
    func v1FixtureRefusedWritable() async throws {
        let workspace = try TestWorkspace("s03-v1")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage("Older")
        try loadFixture("v1-populated.sql", into: paths)
        let before = try databaseHashes(paths)
        let factory = GRDBCatalogStoreFactory()
        let error = await caughtPhotoErrorAsync { _ = try await factory.openCatalog(in: paths, request: .writable, lease: lease) }
        #expect(error?.code == .unsupportedOperation)
        #expect(error?.detail == .migrationRequiresBackup)
        #expect(try databaseHashes(paths)["catalog.sqlite"] == before["catalog.sqlite"], "refused v1 bytes unchanged")

        let store = try #require(try await factory.openCatalog(in: paths, request: .readOnly(.migrationPending), lease: nil) as? GRDBCatalogStore)
        #expect(store.summary.mode == .readOnly(.migrationPending))
        #expect(store.summary.schemaVersion.rawValue == 1)
        #expect(store.librarySupport == .needsMigration)
        #expect(store.importStore == nil, "no import tables in schema 1")
        let libraryError = await caughtPhotoErrorAsync { _ = try await store.variantIDsInDisplayOrder() }
        #expect(libraryError?.detail == .migrationRequiresBackup)
        try await store.close()
        #expect(try databaseHashes(paths)["catalog.sqlite"] == before["catalog.sqlite"])
    }

    @Test("I1: a v2 step that fails during creation leaves a complete v1 schema (each migration is its own transaction)")
    func failingV2LeavesV1() async throws {
        let workspace = try TestWorkspace("s03-v2-fail")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        struct InjectedFailure: Error {}
        let schema = CatalogSchema(migrations: [CatalogSchema.v1Migration(), CatalogSchema.v2Migration(failureInjection: { _ in throw InjectedFailure() })])
        let error = await caughtPhotoErrorAsync {
            _ = try await GRDBCatalogStoreFactory(schema: schema).createCatalog(in: paths, catalogID: CatalogID(), lease: lease)
        }
        #expect(error?.code == .databaseFailure)
        let rows = try independentQuery(paths.databaseURL, "SELECT schema_version, min_reader, min_writer FROM catalog_info")
        #expect(rows.rows == [["1", "1", "1"]], "v1 intact")
        let migrations = try independentQuery(paths.databaseURL, "SELECT identifier FROM grdb_migrations ORDER BY identifier")
        #expect(migrations.rows == [["v1"]])
        let tables = try independentQuery(paths.databaseURL, "SELECT count(*) FROM sqlite_master WHERE name IN ('jobs','import_items','asset_locations','source_roots')")
        #expect(tables.rows == [["0"]], "no partial v2 table")
        // An S03 build sees it as pending migration: refused writable, never "completed".
        let reopen = await caughtPhotoErrorAsync { _ = try await GRDBCatalogStoreFactory().openCatalog(in: paths, request: .writable, lease: lease) }
        #expect(reopen?.detail == .migrationRequiresBackup)
    }

    // MARK: I3 registration transaction

    @Test("I3: one registration writes consistent command/asset/location/variant/revision/history/item rows; verifier passes")
    func registrationTransaction() async throws {
        let workspace = try TestWorkspace("s03-register")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        let catalogID = CatalogID()
        let store = try await createCatalog(in: paths, lease: lease, id: catalogID)
        let job = try await S03.startJob(store, workspace: workspace)
        let items = try await S03.discoverAndRun(store, job, paths: ["a/IMG_0001.CR3", "a/IMG_0002.CR3", "notes.txt"])
        #expect(items.map(\.ordinal) == [0, 1, 2])
        let first = try S03.registration(items[0], job: job, workspace: workspace)
        let second = try S03.registration(items[1], job: job, workspace: workspace, captureTime: nil)
        let acks = try await store.commitImportResults(job: job.id, generation: 0, results: [
            .imported(first), .imported(second),
            .outcome(ImportItemOutcome(ordinal: 2, state: .unsupported, code: "unsupportedFormat", detail: "notAPhoto")),
        ])
        #expect(acks.count == 2)
        #expect(acks.allSatisfy { !$0.replayed })
        #expect(acks[0].result.assetID == first.assetID)
        try await store.completeImportJob(job: job.id, generation: 0)

        let facts = try await store.pool.read { db -> [String: Int] in
            var out: [String: Int] = [:]
            for table in ["assets", "variants", "revisions", "history_events", "asset_locations"] {
                out[table] = try Int.fetchOne(db, sql: "SELECT count(*) FROM \(table)") ?? -1
            }
            out["register"] = try Int.fetchOne(db, sql: "SELECT count(*) FROM commands WHERE kind = 'import.registerAsset'") ?? -1
            out["seqMismatch"] = try Int.fetchOne(db, sql: """
                SELECT count(*) FROM revisions r JOIN commands c ON c.command_id = r.command_id WHERE r.sequence != c.sequence
                """) ?? -1
            out["heads"] = try Int.fetchOne(db, sql: """
                SELECT count(*) FROM variants v JOIN revisions r ON r.revision_id = v.head_revision AND r.variant_id = v.variant_id
                """) ?? -1
            out["fk"] = try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").count
            out["master"] = try Int.fetchOne(db, sql: "SELECT count(*) FROM variants WHERE label = '' AND generation = 0") ?? -1
            return out
        }
        #expect(facts == ["assets": 2, "variants": 2, "revisions": 2, "history_events": 2, "asset_locations": 2,
                          "register": 2, "seqMismatch": 0, "heads": 2, "fk": 0, "master": 2])
        let summary = try #require(try await store.importJobSummary(job: job.id))
        #expect(summary.state == .completed)
        #expect(summary.counts[.imported] == 2 && summary.counts[.unsupported] == 1 && summary.counts.reconciles)
        #expect(store.summary.committedSequence.rawValue == 0, "the summary is the open-time snapshot")
        try await store.close()

        // Independent verifier (python sqlite3): recipes, hashes, counts, no orphans.
        try JSONSerialization.data(withJSONObject: ["catalogID": catalogID.description, "format": "app.truongroom.catalog", "layoutVersion": 1])
            .write(to: paths.manifestURL)
        let verifier = repositoryRoot.appending(path: "Tests/IndependentVerifier/verify_catalog.py").path(percentEncoded: false)
        let result = try runProcess("/usr/bin/python3", [verifier, "--package", paths.packageURL.path(percentEncoded: false), "--no-active-jobs", "--expect-assets", "2"])
        let report = try JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any]
        #expect(report?["result"] as? String == "PASS", "verifier: \(result.output.suffix(1500))")
    }

    // MARK: I4 idempotent retry

    @Test("I4: retrying a command ID with the same intent returns the recorded result and adds no row; another intent is invalidInput")
    func commandRetry() async throws {
        let workspace = try TestWorkspace("s03-retry")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        let store = try await createCatalog(in: paths, lease: lease)
        let job = try await S03.startJob(store)
        let items = try await S03.discoverAndRun(store, job, paths: ["IMG_1.CR3"])
        let registration = try S03.registration(items[0], job: job, workspace: workspace)
        let first = try await store.commitImportResults(job: job.id, generation: 0, results: [.imported(registration)])
        let rowsBefore = try await store.pool.read { db in try Int.fetchOne(db, sql: "SELECT (SELECT count(*) FROM commands) + (SELECT count(*) FROM assets)") }
        let again = try await store.commitImportResults(job: job.id, generation: 0, results: [.imported(registration)])
        #expect(again.first?.replayed == true)
        #expect(again.first?.result == first.first?.result)
        #expect(again.first?.sequence == first.first?.sequence)
        let rowsAfter = try await store.pool.read { db in try Int.fetchOne(db, sql: "SELECT (SELECT count(*) FROM commands) + (SELECT count(*) FROM assets)") }
        #expect(rowsBefore == rowsAfter)

        // Same command ID, different intent (another hash): invalidInput, nothing written.
        let tampered = try S03.registration(items[0], job: job, workspace: workspace, sourceHash: S03.digest(0xAB))
        let conflicting = ImportRegistration(
            ordinal: tampered.ordinal, commandID: registration.commandID, intent: tampered.intent, intentBytes: tampered.intentBytes,
            assetID: tampered.assetID, variantID: tampered.variantID, revisionID: tampered.revisionID,
            historyEventID: tampered.historyEventID, locationID: tampered.locationID, locationRootID: tampered.locationRootID,
            locationRelativePath: tampered.locationRelativePath, locationFacts: tampered.locationFacts,
            sourceHash: tampered.sourceHash, sourceLocationKey: tampered.sourceLocationKey, metadata: tampered.metadata,
            metadataJSON: tampered.metadataJSON, recipe: tampered.recipe, recipeHash: tampered.recipeHash, transferDetail: "referenced"
        )
        let error = await caughtPhotoErrorAsync { _ = try await store.commitImportResults(job: job.id, generation: 0, results: [.imported(conflicting)]) }
        #expect(error?.code == .invalidInput)
        let rowsFinal = try await store.pool.read { db in try Int.fetchOne(db, sql: "SELECT (SELECT count(*) FROM commands) + (SELECT count(*) FROM assets)") }
        #expect(rowsFinal == rowsAfter)
        try await store.close()
    }

    // MARK: I5 cancel (store half)

    @Test("I5: cancel bumps the generation; nothing commits afterwards; pending items become cancelled; counts reconcile")
    func cancelBlocksLaterCommits() async throws {
        let workspace = try TestWorkspace("s03-cancel")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        let store = try await createCatalog(in: paths, lease: lease)
        let job = try await S03.startJob(store)
        let items = try await S03.discoverAndRun(store, job, paths: (0..<5).map { "IMG_\($0).CR3" })
        _ = try await store.commitImportResults(job: job.id, generation: 0, results: [.imported(try S03.registration(items[0], job: job, workspace: workspace))])
        let late = try S03.registration(items[1], job: job, workspace: workspace)

        let cancelled = try await store.cancelImportJob(ImportJobCommand(jobID: job.id))
        #expect(cancelled.state == .cancelled)
        #expect(cancelled.generation == 1)
        #expect(cancelled.counts[.imported] == 1 && cancelled.counts[.cancelled] == 4 && cancelled.counts.pending == 0)
        #expect(cancelled.counts.reconciles)

        // A late worker commit with the old generation is refused (cancelled), nothing written.
        let error = await caughtPhotoErrorAsync { _ = try await store.commitImportResults(job: job.id, generation: 0, results: [.imported(late)]) }
        #expect(error?.code == .cancelled)
        let assets = try await store.pool.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM assets") }
        #expect(assets == 1)
        // Cancelling again is a no-op returning the same summary.
        #expect(try await store.cancelImportJob(ImportJobCommand(jobID: job.id)).generation == 1)
        try await store.close()
    }

    @Test("Interrupted jobs: reconcile marks active jobs interrupted; resume respects discovery_complete; retry keeps command IDs")
    func interruptResumeRetry() async throws {
        let workspace = try TestWorkspace("s03-resume")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        let store = try await createCatalog(in: paths, lease: lease)
        let discovering = try await S03.startJob(store, name: "one")
        _ = try await store.appendDiscoveredItems(job: discovering.id, generation: 0, items: S03.discovered(["a.CR3"]))
        let interrupted = try await store.markInterruptedJobs(commandID: CommandID())
        #expect(interrupted == [discovering.id])
        #expect(try await store.markInterruptedJobs(commandID: CommandID()).isEmpty, "nothing left to reconcile")
        let resumed = try await store.resumeImportJob(ImportJobCommand(jobID: discovering.id))
        #expect(resumed.state == .discovering, "discovery was not complete")
        #expect(resumed.generation == 2)
        // Discovery re-runs idempotently after resume.
        let inserted = try await store.appendDiscoveredItems(job: discovering.id, generation: 2, items: S03.discovered(["a.CR3", "b.CR3"]))
        #expect(inserted == 1)
        try await store.finishDiscovery(job: discovering.id, generation: 2)
        let pending = try await store.pendingItems(job: discovering.id, after: nil, limit: 32)
        #expect(pending.map(\.relativePath) == ["a.CR3", "b.CR3"])
        #expect(pending.map(\.ordinal) == [0, 1])

        // Failed items return to pending with the same command IDs and attempt + 1.
        _ = try await store.commitImportResults(job: discovering.id, generation: 2, results: [
            .outcome(ImportItemOutcome(ordinal: 0, state: .transferError, code: "diskFull", detail: nil)),
            .outcome(ImportItemOutcome(ordinal: 1, state: .unavailable, code: "sourceUnavailable", detail: nil)),
        ])
        try await store.completeImportJob(job: discovering.id, generation: 2)
        let (retrySummary, retried) = try await store.retryFailedItems(ImportJobCommand(jobID: discovering.id))
        #expect(retried == 2)
        #expect(retrySummary.state == .running && retrySummary.generation == 3)
        let again = try await store.pendingItems(job: discovering.id, after: nil, limit: 32)
        #expect(again.map(\.commandID) == pending.map(\.commandID))
        #expect(again.map(\.attempt) == [1, 1])
        let commands = try await store.pool.read { db in
            try String.fetchAll(db, sql: "SELECT kind FROM commands ORDER BY sequence")
        }
        #expect(commands == ["import.start", "import.reconcile", "import.resume", "import.retryFailed"])
        try await store.close()
    }

    @Test("Discovery: at most 32 items per call; re-adding a relative path inserts nothing")
    func discoveryBounds() async throws {
        let workspace = try TestWorkspace("s03-discovery")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        let store = try await createCatalog(in: paths, lease: lease)
        let job = try await S03.startJob(store)
        let tooMany = await caughtPhotoErrorAsync {
            _ = try await store.appendDiscoveredItems(job: job.id, generation: 0, items: S03.discovered((0..<33).map { "f\($0).CR3" }))
        }
        #expect(tooMany?.code == .invalidInput)
        #expect(try await store.appendDiscoveredItems(job: job.id, generation: 0, items: S03.discovered(["x.CR3", "y.CR3"])) == 2)
        #expect(try await store.appendDiscoveredItems(job: job.id, generation: 0, items: S03.discovered(["y.CR3", "z.CR3"])) == 1)
        let stale = await caughtPhotoErrorAsync { _ = try await store.appendDiscoveredItems(job: job.id, generation: 7, items: S03.discovered(["w.CR3"])) }
        #expect(stale?.code == .staleGeneration)
        try await store.close()
    }

    // MARK: I7 duplicate and provenance lookups

    @Test("I7: location, size/capture prefilter, full-hash duplicate and Copy provenance lookups")
    func duplicateLookups() async throws {
        let workspace = try TestWorkspace("s03-dup")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        let store = try await createCatalog(in: paths, lease: lease)
        let job = try await S03.startJob(store, mode: .copy)
        let items = try await S03.discoverAndRun(store, job, paths: ["IMG_1.CR3"], size: 4321)
        let hash = S03.digest(0x42)
        let sourceKey = S03.digest(0x51)
        var registration = try S03.registration(items[0], job: job, workspace: workspace, sourceHash: hash, byteLength: 4321, captureTime: 99)
        registration = ImportRegistration(
            ordinal: registration.ordinal, commandID: registration.commandID, intent: registration.intent,
            intentBytes: registration.intentBytes, assetID: registration.assetID, variantID: registration.variantID,
            revisionID: registration.revisionID, historyEventID: registration.historyEventID, locationID: registration.locationID,
            locationRootID: registration.locationRootID, locationRelativePath: "2026/2026-01-01/IMG_1.CR3",
            locationFacts: registration.locationFacts, sourceHash: hash, sourceLocationKey: sourceKey,
            metadata: registration.metadata, metadataJSON: registration.metadataJSON, recipe: registration.recipe,
            recipeHash: registration.recipeHash, transferDetail: "copied"
        )
        _ = try await store.commitImportResults(job: job.id, generation: 0, results: [.imported(registration)])
        #expect(try await store.assetForLocation(key: registration.locationFacts.locationKey) == registration.assetID)
        #expect(try await store.assetForLocation(key: S03.digest(0x99)) == nil)
        #expect(try await store.hasFingerprintCandidate(byteLength: 4321, captureTime: 99))
        #expect(try await !store.hasFingerprintCandidate(byteLength: 4321, captureTime: 100))
        #expect(try await store.duplicateAsset(byteLength: 4321, captureTime: 99, sourceHash: hash) == registration.assetID)
        #expect(try await store.duplicateAsset(byteLength: 4321, captureTime: 99, sourceHash: S03.digest(0x43)) == nil)
        #expect(try await store.hasImportedSourceLocation(key: sourceKey))
        #expect(try await store.assetImported(fromSourceLocation: sourceKey, sourceHash: hash) == registration.assetID)
        #expect(try await store.assetImported(fromSourceLocation: sourceKey, sourceHash: S03.digest(0x43)) == nil, "same card name, new bytes")
        try await store.close()
    }

    @Test("Two items with one location key in a chunk (a hard link): the second is alreadyImported, never a second asset")
    func locationKeyCollision() async throws {
        let workspace = try TestWorkspace("s03-hardlink")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        let store = try await createCatalog(in: paths, lease: lease)
        let job = try await S03.startJob(store)
        let items = try await S03.discoverAndRun(store, job, paths: ["a.CR3", "link-to-a.CR3"])
        let key = S03.digest(0x77)
        let acks = try await store.commitImportResults(job: job.id, generation: 0, results: [
            .imported(try S03.registration(items[0], job: job, workspace: workspace, locationKey: key)),
            .imported(try S03.registration(items[1], job: job, workspace: workspace, locationKey: key)),
        ])
        #expect(acks.count == 1)
        let summary = try #require(try await store.importJobSummary(job: job.id))
        #expect(summary.counts[.imported] == 1 && summary.counts[.alreadyImported] == 1)
        try await store.close()
    }

    // MARK: I8 reservations

    @Test("I8: reservations are unique per NFC + case-folded key; a cancelled item's reservation can be taken over")
    func reservations() async throws {
        let workspace = try TestWorkspace("s03-reserve")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        let store = try await createCatalog(in: paths, lease: lease)
        let job = try await S03.startJob(store, mode: .copy)
        let items = try await S03.discoverAndRun(store, job, paths: ["x/Caf\u{E9}.CR3", "y/cafe\u{301}.cr3", "z/other.CR3"])
        let root = try #require(job.destination?.rootID)
        #expect(try await store.reserveDestination(job: job.id, generation: 0, ordinal: 0, rootID: root, relativePath: "2026/2026-01-01/Caf\u{E9}.CR3"))
        // Case-only and NFD-vs-NFC variants name the same file on APFS: refused.
        #expect(try await !store.reserveDestination(job: job.id, generation: 0, ordinal: 1, rootID: root, relativePath: "2026/2026-01-01/CAFE\u{301}.cr3"))
        #expect(try await store.reserveDestination(job: job.id, generation: 0, ordinal: 1, rootID: root, relativePath: "2026/2026-01-01/cafe\u{301} (2).cr3"))
        // Re-reserving one's own name is idempotent.
        #expect(try await store.reserveDestination(job: job.id, generation: 0, ordinal: 0, rootID: root, relativePath: "2026/2026-01-01/Caf\u{E9}.CR3"))
        let holder = try #require(try await store.reservationHolder(rootID: root, relativePath: "2026/2026-01-01/cafe\u{301}.CR3"))
        #expect(holder.ordinal == 0 && holder.state == .pending)

        // After cancel, a new job may take the reservation over (its verified file is adopted).
        _ = try await store.cancelImportJob(ImportJobCommand(jobID: job.id))
        let next = try await S03.startJob(store, mode: .copy)
        let nextItems = try await S03.discoverAndRun(store, next, paths: ["x/Caf\u{E9}.CR3"])
        let cancelledHolder = try #require(try await store.reservationHolder(rootID: root, relativePath: "2026/2026-01-01/Caf\u{E9}.CR3"))
        #expect(cancelledHolder.state == .cancelled)
        #expect(try await store.takeOverReservation(from: cancelledHolder, toJob: next.id, generation: 0, ordinal: nextItems[0].ordinal))
        let moved = try #require(try await store.reservationHolder(rootID: root, relativePath: "2026/2026-01-01/Caf\u{E9}.CR3"))
        #expect(moved.jobID == next.id)
        try await store.close()
    }

    @Test("MUST-FIX 1: two different import jobs to one destination folder share its root; names reserved by one are seen by the other")
    func reservationsSpanImports() async throws {
        let workspace = try TestWorkspace("s03-two-jobs")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        let store = try await createCatalog(in: paths, lease: lease)
        let first = try await S03.startJob(store, mode: .copy, name: "card-1")
        let destination = try #require(first.destination)
        let second = try await S03.startJob(store, mode: .copy, name: "card-2", reusing: destination)
        #expect(first.id != second.id)
        #expect(second.intent.destinationRootID == destination.rootID)
        #expect(try await store.sourceRoots(role: .copyDestination).map(\.rootID) == [destination.rootID], "one root for the folder")
        #expect(try await store.sourceRoots(role: .copySource).count == 2)

        let firstItems = try await S03.discoverAndRun(store, first, paths: ["IMG_0001.CR3"])
        let secondItems = try await S03.discoverAndRun(store, second, paths: ["IMG_0001.CR3"])
        let name = "2026/2026-06-21/IMG_0001.CR3"
        #expect(try await store.reserveDestination(job: first.id, generation: 0, ordinal: firstItems[0].ordinal, rootID: destination.rootID, relativePath: name))
        #expect(try await !store.reserveDestination(job: second.id, generation: 0, ordinal: secondItems[0].ordinal, rootID: destination.rootID, relativePath: name),
                "the other import's reservation of the same file name is visible")
        let holder = try #require(try await store.reservationHolder(rootID: destination.rootID, relativePath: name))
        #expect(holder.jobID == first.id)

        // The first import is interrupted and discarded: the second takes its reservation
        // over (its verified file would be adopted, never copied again as "(2)").
        _ = try await store.markInterruptedJobs(commandID: CommandID())
        _ = try await store.cancelImportJob(ImportJobCommand(jobID: first.id))
        let resumed = try await store.resumeImportJob(ImportJobCommand(jobID: second.id))
        let cancelledHolder = try #require(try await store.reservationHolder(rootID: destination.rootID, relativePath: name))
        #expect(cancelledHolder.state == .cancelled)
        #expect(try await store.takeOverReservation(from: cancelledHolder, toJob: second.id, generation: resumed.generation, ordinal: secondItems[0].ordinal))
        #expect(try await store.reservationHolder(rootID: destination.rootID, relativePath: name)?.jobID == second.id)
        try await store.close()
    }

    // MARK: Grid queries

    @Test("Library: IDs in (capture_time, asset_id) order with unknown times first; descriptors by ID; indexed plan")
    func libraryQueries() async throws {
        let workspace = try TestWorkspace("s03-library")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        let store = try await createCatalog(in: paths, lease: lease)
        let job = try await S03.startJob(store)
        let items = try await S03.discoverAndRun(store, job, paths: ["late.CR3", "early.CR3", "undated.CR3", "same.CR3"])
        let registrations = [
            try S03.registration(items[0], job: job, workspace: workspace, captureTime: 3000),
            try S03.registration(items[1], job: job, workspace: workspace, captureTime: 1000),
            try S03.registration(items[2], job: job, workspace: workspace, captureTime: nil),
            try S03.registration(items[3], job: job, workspace: workspace, captureTime: 3000),
        ]
        _ = try await store.commitImportResults(job: job.id, generation: 0, results: registrations.map { .imported($0) })
        let order = try await store.variantIDsInDisplayOrder()
        let byVariant = Dictionary(uniqueKeysWithValues: registrations.map { ($0.variantID, $0) })
        #expect(order.first == registrations[2].variantID, "unknown capture time sorts first")
        #expect(order[1] == registrations[1].variantID)
        let tied = [registrations[0], registrations[3]].sorted { $0.assetID.networkOrderBytes.lexicographicallyPrecedes($1.assetID.networkOrderBytes) }
        #expect(Array(order[2...]) == tied.map(\.variantID), "ties broken by asset ID bytes")

        let descriptors = try await store.variantDescriptors(for: Array(order.reversed()) + [VariantID()])
        #expect(descriptors.count == 4, "unknown IDs are omitted")
        for descriptor in descriptors {
            let registration = try #require(byVariant[descriptor.variantID])
            #expect(descriptor.fileName == (registration.locationRelativePath as NSString).lastPathComponent)
            #expect(descriptor.camera == "Canon EOS R7")
            #expect(descriptor.lens == "RF100-400mm F5.6-8 IS USM")
            #expect(descriptor.availability == .available)
            #expect(descriptor.width == 6960 && descriptor.height == 4640)
        }
        let plan = try await store.pool.read { db in
            try Row.fetchAll(db, sql: """
                EXPLAIN QUERY PLAN SELECT v.variant_id FROM assets a CROSS JOIN variants v ON v.asset_id = a.asset_id
                ORDER BY a.capture_time, a.asset_id, v.variant_id
                """).map { row -> String in row["detail"] }.joined(separator: " | ")
        }
        #expect(plan.contains("assets_capture") && plan.contains("variants_asset") && !plan.contains("TEMP B-TREE FOR ORDER BY"), "plan: \(plan)")
        try await store.close()
    }

    @Test("A read-only session refuses every import write (permissionDenied / readOnlyCatalog)")
    func readOnlyRefusesWrites() async throws {
        let workspace = try TestWorkspace("s03-readonly")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        try await createCatalog(in: paths, lease: lease).close()
        lease.release()
        let store = try #require(try await GRDBCatalogStoreFactory().openCatalog(in: paths, request: .readOnly(.openInAnotherProcess), lease: nil) as? GRDBCatalogStore)
        let error = await caughtPhotoErrorAsync { _ = try await S03.startJob(store) }
        #expect(error?.code == .permissionDenied)
        #expect(error?.detail == .readOnlyCatalog)
        #expect(try await store.variantIDsInDisplayOrder().isEmpty)
        try await store.close()
    }

    @Test("R1: a source-root read made by a cancelled task throws `cancelled`; it is not an answer about the root, which the next read returns")
    func cancelledSourceRootReadThrowsCancelled() async throws {
        let workspace = try TestWorkspace("s03-root-read-cancelled")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        let store = try await createCatalog(in: paths, lease: lease)
        let job = try await S03.startJob(store)
        let root = job.source.rootID
        // What Develop's neighbor prefetch is when the next arrow key cancels it mid-resolution.
        let cancelled = Task { () -> PhotoError? in
            withUnsafeCurrentTask { $0?.cancel() }
            return await caughtPhotoErrorAsync { _ = try await store.sourceRoot(id: root) }
        }
        #expect(await cancelled.value?.code == .cancelled)
        #expect(try await store.sourceRoot(id: root)?.rootID == root, "the row is there; only that read was cancelled")
        try await store.close()
    }
}
