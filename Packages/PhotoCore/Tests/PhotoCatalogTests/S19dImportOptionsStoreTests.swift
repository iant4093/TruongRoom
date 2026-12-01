import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// S19d store tests (S19 brief sections 2.5, 5.1–5.6; acceptance D1–D5, D7; ADR-037, ADR-048):
/// migration v11 (the next number after the rehearsal's v10), phase ordering and pair members,
/// companions attached as sidecars, files copied alongside, second-copy reservations, the preset
/// and metadata steps committed with a registration, Synchronize Folder's reads and its
/// `folder.syncMark` op, and sidecars moving with an in-app folder rename. Every scenario that
/// writes ends with the independent verifier. The real app is ImportOptionsRealUseTests.
@Suite("S19d import options in the catalog", .serialized)
struct S19dImportOptionsStoreTests {
    static func expectVerified(_ c: S05.Catalog, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await c.store.close()
        let verification = try S05.verify(c.paths)
        #expect(verification.passed, "verifier: \(verification.failed) \(S05.failedAssertions(verification.output))", sourceLocation: sourceLocation)
    }

    /// A catalog with no photos and a running job of `mode` whose discovered items are `paths`.
    static func catalogWithJob(
        _ name: String, mode: ImportMode = .add, paths: [(String, ImportFileClass)], outputRoot: OutputRootRecord? = nil,
        secondCopy: ImportSecondCopySpec? = nil, metadata: ImportMetadataSpec? = nil, preset: ImportPresetSpec? = nil
    ) async throws -> (S05.Catalog, S03.Job, [PendingImportItem]) {
        let workspace = try TestWorkspace(name)
        let (packagePaths, lease) = try workspace.makePackage()
        let catalogID = CatalogID()
        let store = try await createCatalog(in: packagePaths, lease: lease, id: catalogID)
        try JSONSerialization.data(withJSONObject: ["catalogID": catalogID.description, "format": "app.truongroom.catalog", "layoutVersion": 1])
            .write(to: packagePaths.manifestURL)
        let source = S03.root(mode == .add ? .addSource : .copySource, name: "card")
        let destination = mode == .copy ? S03.root(.copyDestination, name: "destination") : nil
        let intent = ImportJobIntent(
            mode: mode, duplicatePolicy: .skipSuspectedDuplicates, layout: mode == .copy ? .byCaptureDate : nil, sourceRootID: source.rootID,
            destinationRootID: destination?.rootID, sourceName: "card", secondCopy: secondCopy, copyOtherFiles: mode == .copy ? true : nil,
            metadata: metadata, preset: preset
        )
        let bytes = try CanonicalJSON.encode(intent)
        let jobID = JobID()
        try await store.startImportJob(ImportJobStart(
            jobID: jobID, commandID: CommandID(), intent: intent, intentBytes: bytes, intentHash: try S03.sha256(bytes, workspace: workspace),
            roots: [source] + (destination.map { [$0] } ?? []), outputRoots: outputRoot.map { [$0] } ?? []
        ))
        let job = S03.Job(id: jobID, intent: intent, source: source, destination: destination)
        let items = paths.map {
            NewImportItem(file: DiscoveredFile(relativePath: $0.0, byteLength: 1000, modificationNanoseconds: 1, fileClass: $0.1), commandID: CommandID())
        }
        _ = try await store.appendDiscoveredItems(job: jobID, generation: 0, items: items)
        try await store.finishDiscovery(job: jobID, generation: 0)
        var pending: [PendingImportItem] = []
        var after: ImportItemPosition?
        while true {
            let page = try await store.pendingItems(job: jobID, afterPosition: after, limit: 32)
            guard let last = page.last else { break }
            pending += page
            after = last.position
        }
        return (S05.Catalog(workspace: workspace, paths: packagePaths, lease: lease, store: store, photos: []), job, pending)
    }

    // MARK: Migration v11

    @Test("v8 → v11 on a copy of the populated v8 fixture: rows intact, v11 tables and columns, golden schema, verifier passes")
    func migrate() async throws {
        let workspace = try TestWorkspace("s19d-migrate")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage("Copy")
        try loadFixture("v8-populated.sql", into: paths)
        let queue = try DatabaseQueue(path: paths.databaseURL.path(percentEncoded: false))
        let tables = ["assets", "variants", "revisions", "history_events", "commands", "import_items", "asset_locations"]
        let before = try await queue.read { db in try tables.map { try Int.fetchOne(db, sql: "SELECT count(*) FROM \($0)") ?? -1 } }
        try CatalogSchema.production.makeMigrator(bootstrap: nil).migrate(queue)
        let after = try await queue.read { db -> ([Int], [String], String, Int, Int) in
            (
                try tables.map { try Int.fetchOne(db, sql: "SELECT count(*) FROM \($0)") ?? -1 },
                try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier"),
                try SchemaSnapshot.render(db),
                try Int.fetchOne(db, sql: "SELECT count(*) FROM import_items WHERE phase <> 0 OR pair_key IS NOT NULL OR options_note IS NOT NULL") ?? -1,
                try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").count
            )
        }
        try queue.close()
        #expect(after.0 == before, "every row is intact")
        #expect(after.1 == CurrentSchema.identifiers && CurrentSchema.version >= V11ImportOptionsSchema.version)
        #expect(after.2 == (try String(contentsOf: fixturesFolder.appending(path: CurrentSchema.goldenName), encoding: .utf8)))
        #expect(after.3 == 0 && after.4 == 0, "existing items are phase 0 without a pair key or note")
        try JSONSerialization.data(withJSONObject: ["catalogID": "00112233-4455-6677-8899-aabbccddeeff", "format": "app.truongroom.catalog", "layoutVersion": 1])
            .write(to: paths.manifestURL)
        let verification = try S05.verify(paths, extra: CurrentSchema.verifierArguments)
        #expect(verification.passed, "verifier: \(verification.failed) \(verification.output.prefix(800))")
        let store = try #require(try await GRDBCatalogStoreFactory().openCatalog(in: paths, request: .writable, lease: lease) as? GRDBCatalogStore)
        #expect(store.importOptionsStore != nil)
        try await store.close()
    }

    @Test("A v11 step that fails leaves schema 10 and no S19d table or column")
    func failedMigration() async throws {
        let workspace = try TestWorkspace("s19d-migrate-fail")
        defer { workspace.remove() }
        let (paths, _) = try workspace.makePackage("Fail")
        try loadFixture("v8-populated.sql", into: paths)
        let queue = try DatabaseQueue(path: paths.databaseURL.path(percentEncoded: false))
        struct InjectedFailure: Error {}
        let failing = CatalogSchema(migrations: [
            CatalogSchema.v1Migration(), CatalogSchema.v2Migration(), CatalogSchema.v3Migration(), CatalogSchema.v4Migration(),
            CatalogSchema.v5Migration(), CatalogSchema.v6Migration(), CatalogSchema.v7Migration(), CatalogSchema.v8Migration(),
            CatalogSchema.v9Migration(), CatalogSchema.v10Migration(), CatalogSchema.v11Migration(failureInjection: { _ in throw InjectedFailure() }),
        ])
        #expect(throws: (any Error).self) { try failing.makeMigrator(bootstrap: nil).migrate(queue) }
        let state = try await queue.read { db -> (Int64, String) in
            (try Int64.fetchOne(db, sql: "SELECT schema_version FROM catalog_info") ?? -1, try SchemaSnapshot.render(db))
        }
        try queue.close()
        #expect(state.0 == 10 && !state.1.contains("asset_sidecars") && !state.1.contains("pair_key") && !state.1.contains("import_second_copies"))
    }

    // MARK: Phases and pairs

    @Test("D5: discovery records pair keys and phases; pending items come RAWs and other files first, companions after; pair members")
    func phasesAndPairs() async throws {
        let (c, job, pending) = try await Self.catalogWithJob("s19d-phases", paths: [
            ("DCIM/IMG_1.JPG", .rendered), ("DCIM/IMG_1.CR3", .raw), ("DCIM/clip.MOV", .other), ("DCIM/IMG_1.xmp", .sidecar), ("DCIM/scan.png", .rendered),
        ])
        defer { c.workspace.remove() }
        #expect(pending.map(\.relativePath) == ["DCIM/IMG_1.CR3", "DCIM/clip.MOV", "DCIM/scan.png", "DCIM/IMG_1.JPG", "DCIM/IMG_1.xmp"])
        #expect(pending.map(\.phase) == [0, 0, 0, 1, 1])
        #expect(pending[1].pairKey == nil && pending[2].pairKey == nil && pending[0].pairKey == pending[3].pairKey)
        let members = try await c.store.pairMembers(job: job.id, pairKey: try #require(pending[0].pairKey))
        #expect(members.map(\.fileClass) == [.rendered, .raw, .sidecar])
        #expect(ImportPairing.decide(members: members) == .rawNotImported(rawOrdinal: 1), "the RAW is still pending")
        try await c.store.close()
    }

    // MARK: Companions, other files, second copies

    @Test("D5: a companion attaches to its RAW's asset as a sidecar (imported, attachedSidecar); a replay changes nothing; the verifier passes")
    func companionAttach() async throws {
        let (c, job, pending) = try await Self.catalogWithJob("s19d-companion", paths: [("DCIM/IMG_1.CR3", .raw), ("DCIM/IMG_1.JPG", .rendered)])
        defer { c.workspace.remove() }
        let raw = try S03.registration(pending[0], job: job, workspace: c.workspace)
        _ = try await c.store.commitImportResults(job: job.id, generation: 0, results: [.imported(raw)])
        let members = try await c.store.pairMembers(job: job.id, pairKey: try #require(pending[1].pairKey))
        guard case .attach(let asset, _, nil) = ImportPairing.decide(members: members) else {
            Issue.record("the JPEG pairs with its one RAW")
            return
        }
        #expect(asset == raw.assetID)
        let hash = S03.digest(seed: 77)
        let key = S03.digest(seed: 78)
        let intent = SidecarAttachmentIntent(jobID: job.id, ordinal: pending[1].ordinal, assetID: asset, kind: .rendered, sourceHash: hash, locationKey: key)
        let attachment = SidecarAttachment(
            ordinal: pending[1].ordinal, commandID: pending[1].commandID, intent: intent, intentBytes: try CanonicalJSON.encode(intent),
            sidecarID: SidecarID(), assetID: asset, kind: .rendered, rootID: job.source.rootID, relativePath: "DCIM/IMG_1.JPG",
            facts: SourceReadFacts(byteLength: 1000, modificationNanoseconds: 1, volumeUUID: "TEST-VOLUME", locationKey: key, contentHash: hash),
            sourceHash: hash, sourceLocationKey: key, transferDetail: "referenced"
        )
        _ = try await c.store.commitImportResults(job: job.id, generation: 0, results: [.attachedSidecar(attachment)])
        #expect(try await c.store.assetForSidecarLocation(key: key) == asset)
        #expect(try await S05.count(c.store, "asset_sidecars") == 1)
        #expect(try await S05.count(c.store, "import_items", where: "state = 'imported' AND outcome_detail = 'attachedSidecar'") == 1)
        #expect(try await S05.count(c.store, "assets") == 1, "the companion is not a second photo")
        let sidecars = try await c.store.sidecars(of: [asset])
        #expect(sidecars.map(\.relativePath) == ["DCIM/IMG_1.JPG"] && sidecars.first?.kind == .rendered)
        let rows = try await c.store.importReportRows(job: job.id, limit: 10)
        #expect(rows.map(\.outcomeDetail) == [ImportOutcomeDetail.attachedSidecar], "the report names the attached companion")
        try await c.store.completeImportJob(job: job.id, generation: 0)
        try await Self.expectVerified(c)
    }

    @Test("WF-19: a file copied alongside keeps its reserved destination, is `unsupported` with copiedAlongside and is never an asset")
    func copiedAlongside() async throws {
        let (c, job, pending) = try await Self.catalogWithJob("s19d-alongside", mode: .copy, paths: [("DCIM/clip.MOV", .other)])
        defer { c.workspace.remove() }
        let destination = try #require(job.destination)
        #expect(try await c.store.reserveDestination(
            job: job.id, generation: 0, ordinal: pending[0].ordinal, rootID: destination.rootID, relativePath: "2026/2026-06-21/clip.MOV"
        ))
        let hash = S03.digest(seed: 90)
        let key = S03.digest(seed: 91)
        _ = try await c.store.commitImportResults(job: job.id, generation: 0, results: [.outcome(ImportItemOutcome(
            ordinal: pending[0].ordinal, state: .unsupported, code: nil, detail: ImportOutcomeDetail.copiedAlongside, sourceHash: hash, sourceLocationKey: key
        ))])
        #expect(try await S05.count(c.store, "import_items", where: "outcome_detail = 'copiedAlongside' AND destination_relpath = '2026/2026-06-21/clip.MOV'") == 1)
        #expect(try await S05.count(c.store, "assets") == 0)
        #expect(try await c.store.copiedAlongsideEarlier(sourceLocation: key, sourceHash: nil))
        #expect(try await c.store.copiedAlongsideEarlier(sourceLocation: key, sourceHash: hash))
        #expect(!(try await c.store.copiedAlongsideEarlier(sourceLocation: key, sourceHash: S03.digest(seed: 92))))
        // Another item can never take the name of a file copied alongside.
        let holder = try #require(try await c.store.reservationHolder(rootID: destination.rootID, relativePath: "2026/2026-06-21/clip.mov"))
        #expect(holder.state == .unsupported)
        try await c.store.completeImportJob(job: job.id, generation: 0)
        try await Self.expectVerified(c)
    }

    @Test("D2: second copies are reserved before any byte (unique per folder), recorded verified with the item, cancelled with a cancelled job")
    func secondCopies() async throws {
        let output = OutputRootRecord(rootID: OutputRootID(), bookmark: Data([9]), volumeUUID: "BACKUP", displayName: "Backup")
        let spec = try ImportSecondCopySpec(outputRootID: output.rootID, folder: "Imported on 2026-10-03")
        let (c, job, pending) = try await Self.catalogWithJob(
            "s19d-second-copy", mode: .copy, paths: [("DCIM/IMG_1.CR3", .raw), ("DCIM/IMG_2.CR3", .raw)], outputRoot: output, secondCopy: spec
        )
        defer { c.workspace.remove() }
        #expect(try await c.store.secondCopyRoot(id: output.rootID)?.displayName == "Backup")
        #expect(try await c.store.chosenOutputRoots().map(\.rootID) == [output.rootID])
        let path = spec.relativePath(forDestination: "2026/2026-06-21/IMG_1.CR3")
        #expect(try await c.store.reserveSecondCopy(job: job.id, generation: 0, ordinal: pending[0].ordinal, outputRootID: output.rootID, relativePath: path))
        #expect(try await c.store.reserveSecondCopy(job: job.id, generation: 0, ordinal: pending[0].ordinal, outputRootID: output.rootID, relativePath: path),
                "the item keeps its own reservation")
        #expect(!(try await c.store.reserveSecondCopy(
            job: job.id, generation: 0, ordinal: pending[1].ordinal, outputRootID: output.rootID, relativePath: path.uppercased()
        )), "the NFC + case-folded key is taken")
        #expect(try await c.store.secondCopyReservation(job: job.id, ordinal: pending[0].ordinal)?.state == .pending)
        var registration = try S03.registration(pending[0], job: job, workspace: c.workspace)
        registration.secondCopy = .verified(relativePath: path, hash: registration.sourceHash)
        _ = try await c.store.commitImportResults(job: job.id, generation: 0, results: [.imported(registration)])
        #expect(try await c.store.secondCopyReservation(job: job.id, ordinal: pending[0].ordinal)?.state == .verified)
        #expect(try await S05.count(c.store, "asset_locations") == 1, "a second copy is never an asset location")
        // The second item's reservation is cancelled with the job.
        let other = spec.relativePath(forDestination: "2026/2026-06-21/IMG_2.CR3")
        #expect(try await c.store.reserveSecondCopy(job: job.id, generation: 0, ordinal: pending[1].ordinal, outputRootID: output.rootID, relativePath: other))
        _ = try await c.store.cancelImportJob(ImportJobCommand(jobID: job.id))
        #expect(try await c.store.secondCopyReservation(job: job.id, ordinal: pending[1].ordinal)?.state == .cancelled)
        #expect(try await c.store.secondCopyReservation(job: job.id, ordinal: pending[0].ordinal)?.state == .verified)
        try await Self.expectVerified(c)
    }

    // MARK: Steps applied at import

    @Test("WF-18: the preset step and the metadata step commit with the registration as normal history steps; typed keywords are created as a hierarchy")
    func optionSteps() async throws {
        // The job freezes its preset and metadata choices in its intent, as the import coordinator does (V89b reads them there).
        let template = MetadataTemplate(
            id: MetadataTemplateID(), name: "©Ian", version: 3, body: try MetadataTemplateBody(fields: [.copyright: "© Ian"]),
            bodyHash: S03.digest(seed: 5)
        )
        let spec = try ImportMetadataSpec(template: ImportTemplateSpec(template: template), keywords: [["Places", "Japan", "Kyoto"], ["Travel"]])
        let presetSpec = ImportPresetSpec(
            presetID: PresetID(), versionID: PresetVersionID(), name: "Warm", sourceHash: S03.digest(seed: 6), capabilityHash: S03.digest(seed: 7),
            applicationHash: S03.digest(seed: 8)
        )
        let (c, job, pending) = try await Self.catalogWithJob("s19d-steps", paths: [("DCIM/IMG_1.CR3", .raw)], metadata: spec, preset: presetSpec)
        defer { c.workspace.remove() }
        var registration = try S03.registration(pending[0], job: job, workspace: c.workspace)
        // The preset step: a pinned exposure edit of the baseline, kind develop.applyPreset.
        let recipe = try RecipeEncoder.encode(try S05.recipe(asset: registration.assetID, hundredths: 50))
        let presetRevision = RevisionID()
        let intent = try CanonicalJSON.encode(["action": "edit", "gestureKind": "preset", "importJob": job.id.description])
        registration.presetStep = RevisionCommit(
            commandID: CommandID(), kind: EditCommandKind.applyPreset, intent: intent, variantID: registration.variantID,
            baseRevisionID: registration.revisionID, expectedGeneration: .initial, newRevisionID: presetRevision, historyEventID: HistoryEventID(),
            action: .edit, label: "Import: Preset Warm", recipe: recipe, recipeHash: try S03.sha256(recipe, workspace: c.workspace),
            provenance: CommandProvenance(osRawIdentity: "26A434")
        )
        registration.metadataStep = ImportMetadataStep(
            commandID: CommandID(), revisionID: RevisionID(), historyEventID: HistoryEventID(), jobID: job.id, ordinal: pending[0].ordinal, spec: spec
        )
        _ = try await c.store.commitImportResults(job: job.id, generation: 0, results: [.imported(registration)])
        let variantID = registration.variantID  // a constant for the Sendable read closures below
        let labels = try await c.store.pool.read { db in
            try String.fetchAll(db, sql: "SELECT label FROM history_events WHERE variant_id = ? ORDER BY sequence", arguments: [StoredValues.blob(variantID)])
        }
        #expect(labels == ["Import", "Import: Preset Warm", "Import: Template ©Ian and Keywords"])
        let head = try await c.store.historyState(for: registration.variantID)
        #expect(head.generation.rawValue == 2 && head.head == registration.metadataStep?.revisionID)
        let keywords = try await c.store.pool.read { db in
            try Row.fetchAll(db, sql: "SELECT name, parent_id IS NULL AS root FROM keywords ORDER BY created_sequence, name").map { ($0["name"] as String, $0["root"] as Bool) }
        }
        #expect(Set(keywords.map(\.0)) == ["Places", "Japan", "Kyoto", "Travel"] && keywords.filter(\.1).count == 2, "two roots, a hierarchy below Places")
        #expect(try await S05.count(c.store, "variant_keywords") == 2, "the photo carries Kyoto and Travel")
        // The recipe of the metadata step is the preset's (bytes copied); the descriptive set of the
        // preset step is the baseline's (none).
        let recipes = try await c.store.pool.read { db in
            try Data.fetchAll(db, sql: "SELECT recipe_hash FROM revisions WHERE variant_id = ? ORDER BY sequence", arguments: [StoredValues.blob(variantID)])
        }
        #expect(recipes.count == 3 && recipes[1] == recipes[2] && recipes[0] != recipes[1])
        try await c.store.completeImportJob(job: job.id, generation: 0)
        try await Self.expectVerified(c)
    }

    @Test("A metadata step that would change nothing writes no step; a deleted template keyword is noted, never applied")
    func emptyMetadataStep() async throws {
        let (c, job, pending) = try await Self.catalogWithJob("s19d-step-empty", paths: [("DCIM/IMG_1.CR3", .raw)])
        defer { c.workspace.remove() }
        var registration = try S03.registration(pending[0], job: job, workspace: c.workspace)
        let template = MetadataTemplate(
            id: MetadataTemplateID(), name: "Gone", version: 1, body: try MetadataTemplateBody(keywords: [KeywordID()]), bodyHash: S03.digest(seed: 6)
        )
        registration.metadataStep = ImportMetadataStep(
            commandID: CommandID(), revisionID: RevisionID(), historyEventID: HistoryEventID(), jobID: job.id, ordinal: pending[0].ordinal,
            spec: try ImportMetadataSpec(template: ImportTemplateSpec(template: template), keywords: [])
        )
        _ = try await c.store.commitImportResults(job: job.id, generation: 0, results: [.imported(registration)])
        #expect(try await S05.count(c.store, "history_events") == 1)
        #expect(try await S05.count(c.store, "import_items", where: "options_note = 'templateKeywordsDropped:1'") == 1)
        try await c.store.completeImportJob(job: job.id, generation: 0)
        try await Self.expectVerified(c)
    }

    // MARK: Synchronize Folder

    struct MarkIntent: Encodable {
        struct Item: Encodable {
            let index: Int
            let variant: VariantID
        }

        struct Mark: Encodable {
            let after: LocationAvailability
            let before: LocationAvailability
            let id: UUID
            let item: Int
            let kind: String
        }

        let action = LibraryOpKind.folderSyncMark
        let items: [Item]
        let marks: [Mark]
        let op: LibraryOpID
    }

    @Test("D7: sync reads (catalogued keys, entries by folder) and a folder.syncMark op change availability only; the verifier passes")
    func syncMarks() async throws {
        let c = try await S05.catalog("s19d-sync-marks", photos: 3)
        defer { c.workspace.remove() }
        let rootID = c.photos[0].locationRootID
        let known = try await c.store.cataloguedKeys(rootID: rootID, among: ["s05/IMG_0.CR3", "S05/img_1.cr3", "s05/new.CR3"])
        #expect(known == [FolderSyncDiff.key("s05/IMG_0.CR3"), FolderSyncDiff.key("s05/IMG_1.CR3")])
        let entries = try await c.store.syncCatalogEntries(rootID: rootID, folder: "s05", after: nil, limit: 500)
        #expect(entries.map(\.relativePath) == ["s05/IMG_0.CR3", "s05/IMG_1.CR3", "s05/IMG_2.CR3"])
        #expect(Set(entries.map(\.variantID)) == Set(c.variants) && entries.allSatisfy { $0.availability == .available && !$0.isSidecar })
        let paged = try await c.store.syncCatalogEntries(rootID: rootID, folder: "s05", after: "s05/IMG_0.CR3", limit: 1)
        #expect(paged.map(\.relativePath) == ["s05/IMG_1.CR3"])
        let revisionsBefore = try await S05.count(c.store, "revisions")
        guard case .location(let location) = entries[1].reference else {
            Issue.record("a location entry")
            return
        }
        let opID = LibraryOpID()
        let label = "Synchronize Folder “s05” (1 file)"
        var payload = LibraryOpPayload(chunks: 1)
        payload.chunks = 1
        let header = LibraryOpHeader(opID: opID, kind: LibraryOpKind.folderSyncMark, payload: payload, targetCount: 1, sourceOpID: nil, label: label)
        let chunk = LibraryOpChunk(
            commandID: CommandID(),
            intent: try CanonicalJSON.encode(MarkIntent(
                items: [.init(index: 0, variant: entries[1].variantID)],
                marks: [.init(after: .missing, before: .available, id: location.uuid, item: 0, kind: SyncMark.locationKind)], op: opID
            )),
            header: header, chunkIndex: 0, targets: [LibraryOpTarget(itemIndex: 0, variantID: entries[1].variantID)]
        )
        let acknowledgement = try await c.store.commitLibraryOpChunk(chunk)
        #expect(acknowledgement.result.items.map(\.status) == [.applied])
        #expect(try await S05.count(c.store, "asset_locations", where: "availability = 'missing'") == 1)
        #expect(try await S05.count(c.store, "revisions") == revisionsBefore, "no revision (V91)")
        #expect(try await c.store.libraryUndoTops().undo == nil, "not an undo step")
        let replay = try await c.store.commitLibraryOpChunk(chunk)
        #expect(replay.replayed)
        try await Self.expectVerified(c)
    }

    @Test("A sync mark naming a file of another photo is refused and changes nothing")
    func syncMarkRefused() async throws {
        let c = try await S05.catalog("s19d-sync-refused", photos: 2)
        defer { c.workspace.remove() }
        let entries = try await c.store.syncCatalogEntries(rootID: c.photos[0].locationRootID, folder: "", after: nil, limit: 500)
        guard case .location(let other) = entries[1].reference else {
            Issue.record("a location entry")
            return
        }
        let opID = LibraryOpID()
        let header = LibraryOpHeader(opID: opID, kind: LibraryOpKind.folderSyncMark, payload: LibraryOpPayload(chunks: 1), targetCount: 1, sourceOpID: nil,
                                     label: "Synchronize Folder")
        let chunk = LibraryOpChunk(
            commandID: CommandID(),
            intent: try CanonicalJSON.encode(MarkIntent(
                items: [.init(index: 0, variant: entries[0].variantID)],
                marks: [.init(after: .missing, before: .available, id: other.uuid, item: 0, kind: SyncMark.locationKind)], op: opID
            )),
            header: header, chunkIndex: 0, targets: [LibraryOpTarget(itemIndex: 0, variantID: entries[0].variantID)]
        )
        await #expect(throws: PhotoError.self) { _ = try await c.store.commitLibraryOpChunk(chunk) }
        #expect(try await S05.count(c.store, "asset_locations", where: "availability <> 'available'") == 0)
        #expect(try await S05.count(c.store, "library_ops") == 0)
        try await Self.expectVerified(c)
    }

    // MARK: Folder operations move sidecars

    @Test("An in-app folder rename moves the folder's sidecars with its photos; a finish that leaves one out is refused")
    func folderRenameMovesSidecars() async throws {
        let (c, job, pending) = try await Self.catalogWithJob("s19d-folder-sidecars", paths: [("trip/IMG_1.CR3", .raw), ("trip/IMG_1.JPG", .rendered)])
        defer { c.workspace.remove() }
        let raw = try S03.registration(pending[0], job: job, workspace: c.workspace)
        _ = try await c.store.commitImportResults(job: job.id, generation: 0, results: [.imported(raw)])
        let hash = S03.digest(seed: 40)
        let key = S03.digest(seed: 41)
        let intent = SidecarAttachmentIntent(jobID: job.id, ordinal: pending[1].ordinal, assetID: raw.assetID, kind: .rendered, sourceHash: hash, locationKey: key)
        let sidecarID = SidecarID()
        _ = try await c.store.commitImportResults(job: job.id, generation: 0, results: [.attachedSidecar(SidecarAttachment(
            ordinal: pending[1].ordinal, commandID: pending[1].commandID, intent: intent, intentBytes: try CanonicalJSON.encode(intent), sidecarID: sidecarID,
            assetID: raw.assetID, kind: .rendered, rootID: job.source.rootID, relativePath: "trip/IMG_1.JPG",
            facts: SourceReadFacts(byteLength: 1000, modificationNanoseconds: 1, volumeUUID: "TEST-VOLUME", locationKey: key, contentHash: hash),
            sourceHash: hash, sourceLocationKey: key, transferDetail: "referenced"
        ))])
        try await c.store.completeImportJob(job: job.id, generation: 0)
        #expect(try await c.store.folderSidecars(root: job.source.rootID, folder: "trip").map(\.sidecarID) == [sidecarID])
        let opID = FolderOpID()
        _ = try await c.store.beginFolderOp(FolderOpBegin(
            commandID: CommandID(), intent: try CanonicalJSON.encode(["op": opID.description]), folderOpID: opID, kind: .rename,
            rootID: job.source.rootID, fromPath: "trip", toPath: "kyoto"
        ))
        let locations = try await c.store.folderLocations(root: job.source.rootID, folder: "trip")
        let rewrites = locations.map { FolderLocationRewrite(locationID: $0.locationID, relativePath: "kyoto/IMG_1.CR3", locationKey: S03.digest(seed: 42)) }
        // Without the sidecar's rewrite: refused, nothing changes.
        await #expect(throws: PhotoError.self) {
            _ = try await c.store.finishFolderOp(FolderOpFinish(
                commandID: CommandID(), intent: try CanonicalJSON.encode(["finish": "a"]), folderOpID: opID, state: .completed, rewrites: rewrites
            ))
        }
        _ = try await c.store.finishFolderOp(FolderOpFinish(
            commandID: CommandID(), intent: try CanonicalJSON.encode(["finish": "b"]), folderOpID: opID, state: .completed, rewrites: rewrites,
            sidecarRewrites: [FolderSidecarRewrite(sidecarID: sidecarID, relativePath: "kyoto/IMG_1.JPG", locationKey: S03.digest(seed: 43))]
        ))
        #expect(try await c.store.folderSidecars(root: job.source.rootID, folder: "kyoto").map(\.relativePath) == ["kyoto/IMG_1.JPG"])
        #expect(try await c.store.assetForSidecarLocation(key: S03.digest(seed: 43)) == raw.assetID)
        try await c.store.close()
    }
}
