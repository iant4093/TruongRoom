import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// Batch B1-H, decided work C (orchestrator decision 2026-10-11 on batch B1-G), the catalog half:
/// a Library folder rename or move rewrites, in the same transaction as the originals' locations,
/// the stored location of the export items written beside the originals of that folder ("same
/// folder as original"), so a finished row's Reveal in Finder points at the real file after the
/// rename and V114 needs no folder history. Items in a chosen folder, items of another source
/// root and items beside originals of another folder are not touched.
@Suite("Batch B1-H catalog: export items follow a Library folder rename or move", .serialized)
struct B1HCatalogTests {
    typealias S21d = S21dExportStoreTests

    static let paths = ["trip/a.CR3", "trip/b.CR3", "trip/day2/c.CR3", "other/d.CR3"]

    /// One job: photos 0…3 beside their originals (grant of their source root; the original's
    /// folder plus the configured subfolder "Exports" for photo 1), and photo 0 again in a chosen folder.
    static func job(_ c: S05.Catalog, grant: OutputRootRecord) async throws -> JobID {
        let beside = [
            S21d.plan(c, photo: 0, config: 0, stem: "a", root: grant.rootID, subpath: "trip"),
            S21d.plan(c, photo: 1, config: 0, stem: "b", root: grant.rootID, subpath: "trip/Exports"),
            S21d.plan(c, photo: 2, config: 0, stem: "c", root: grant.rootID, subpath: "trip/day2"),
            S21d.plan(c, photo: 3, config: 0, stem: "d", root: grant.rootID, subpath: "other"),
        ]
        let chosen = (0..<4).map { S21d.plan(c, photo: $0, config: 1, stem: "chosen\($0)", root: S21d.rootA, subpath: "trip") }
        let result = try await S21d.enqueue(
            c, plans: beside + chosen,
            configs: [S21d.config(0, mode: .sameAsOriginal, root: nil), S21d.config(1, mode: .specific, root: S21d.rootA)],
            targets: 4, primary: grant.rootID, newRoots: [S06.newRoot(S21d.rootA, name: "A")]
        )
        return result.summary.jobID
    }

    static func subpaths(_ c: S05.Catalog, _ job: JobID) async throws -> [String] {
        try await S06.items(c, job).map { "\($0.configIndex):\($0.outputSubpath ?? "-")/\($0.outputName)" }.sorted()
    }

    @Test("A completed rename moves the export items beside the folder's originals with it, in the finish transaction; name keys follow; other items stay")
    func renameMovesExportItems() async throws {
        let c = try await S19b.catalog("b1h-export-follow", paths: Self.paths)
        defer { c.workspace.remove() }
        let root = S19b.root(c, photo: 0)
        let grant = try await S21d.grant(c)
        let job = try await Self.job(c, grant: grant)
        let before = try await Self.subpaths(c, job)
        #expect(before == ["0:other/d.jpg", "0:trip/Exports/b.jpg", "0:trip/a.jpg", "0:trip/day2/c.jpg",
                           "1:trip/chosen0.jpg", "1:trip/chosen1.jpg", "1:trip/chosen2.jpg", "1:trip/chosen3.jpg"])

        let id = FolderOpID()
        _ = try await S19b.begin(c.store, .rename, root: root, from: "trip", to: "Lisbon", id: id)
        #expect(try await Self.subpaths(c, job) == before, "a pending folder operation changes no export item")
        let rewrites = try await S19b.rewrites(c.store, root: root, from: "trip", to: "Lisbon")
        let finished = try await S19b.finish(c.store, id, .completed, rewrites: rewrites)
        #expect(finished.state == .completed && finished.rewritten == 3, "the result still counts the originals' locations only")

        let after = try await Self.subpaths(c, job)
        #expect(after == ["0:Lisbon/Exports/b.jpg", "0:Lisbon/a.jpg", "0:Lisbon/day2/c.jpg", "0:other/d.jpg",
                          "1:trip/chosen0.jpg", "1:trip/chosen1.jpg", "1:trip/chosen2.jpg", "1:trip/chosen3.jpg"],
                "beside-the-original items follow the folder; a chosen folder's own subfolder called trip is another place")
        // The name reservations moved with the rows (the items are pending): free under the old name, held under the new one.
        let old = try await c.store.reservedOutputKeys(location: ExportOutputLocation(rootID: grant.rootID, subpath: "trip"), names: ["a.jpg"])
        #expect(old.isEmpty)
        let now = try await c.store.reservedOutputKeys(location: ExportOutputLocation(rootID: grant.rootID, subpath: "Lisbon"), names: ["a.jpg"])
        #expect(now == [OutputNaming.collisionKey("a.jpg", subpath: "Lisbon")])
        let stored = try await S05.count(c.store, "job_items", where: "output_subpath LIKE 'trip%' AND config_index = 0")
        #expect(stored == 0)

        // A rolled-back rename changes nothing; the rename back restores the first state.
        let back = FolderOpID()
        _ = try await S19b.begin(c.store, .rename, root: root, from: "Lisbon", to: "trip", id: back)
        _ = try await S19b.finish(c.store, back, .rolledBack)
        #expect(try await Self.subpaths(c, job) == after)
        let again = FolderOpID()
        _ = try await S19b.begin(c.store, .rename, root: root, from: "Lisbon", to: "trip", id: again)
        _ = try await S19b.finish(c.store, again, .completed, rewrites: try await S19b.rewrites(c.store, root: root, from: "Lisbon", to: "trip"))
        #expect(try await Self.subpaths(c, job) == before)
        try await c.store.close()
    }

    @Test("A move of a subfolder rewrites only the items under it; an item whose reserved name is taken in the new folder is left for its run-time relocation")
    func moveAndReservedCollision() async throws {
        let c = try await S19b.catalog("b1h-export-follow-move", paths: Self.paths)
        defer { c.workspace.remove() }
        let root = S19b.root(c, photo: 0)
        let grant = try await S21d.grant(c)
        let job = try await Self.job(c, grant: grant)
        // A second job already reserves other/day2/c.jpg (pending) beside photo 3's originals.
        let holder = try await S21d.enqueue(
            c, plans: [S21d.plan(c, photo: 3, config: 0, stem: "c", root: grant.rootID, subpath: "other/day2")],
            configs: [S21d.config(0, mode: .sameAsOriginal, root: nil)], targets: 1, primary: grant.rootID, newRoots: []
        ).summary.jobID
        let moved = try await c.store.write("test: move export items") { db in
            try FolderJournal.moveExportItems(db, root: root, from: "trip/day2", to: "other/day2")
        }
        #expect(moved == 0, "the only item under trip/day2 would take a name another pending item holds in the new folder")
        #expect(try await Self.subpaths(c, job).contains("0:trip/day2/c.jpg"))
        #expect(try await S06.items(c, holder).map(\.outputSubpath) == ["other/day2"])
        // Without the collision the same move rewrites exactly that item.
        let free = try await c.store.write("test: move export items") { db in
            try FolderJournal.moveExportItems(db, root: root, from: "trip/day2", to: "archive/day2")
        }
        #expect(free == 1)
        #expect(try await Self.subpaths(c, job).filter { $0.hasPrefix("0:") } == ["0:archive/day2/c.jpg", "0:other/d.jpg", "0:trip/Exports/b.jpg", "0:trip/a.jpg"])
        // Another source root's folder of the same name moves nothing.
        let none = try await c.store.write("test: move export items") { db in
            try FolderJournal.moveExportItems(db, root: SourceRootID(), from: "trip", to: "elsewhere")
        }
        #expect(none == 0)
        try await c.store.close()
    }

    @Test("Decision 7: Locate Missing Folder moves the export items beside the located originals too, in its one transaction; a chosen folder's rows stay")
    func locateMissingFolderMovesExportItems() async throws {
        let c = try await S19b.catalog("b1h-export-follow-locate", paths: Self.paths)
        defer { c.workspace.remove() }
        let root = S19b.root(c, photo: 0)
        let grant = try await S21d.grant(c)
        let job = try await Self.job(c, grant: grant)
        let before = try await Self.subpaths(c, job)
        // The folder "trip" was moved outside the app to "archive/2026/trip" and is located there.
        let rewrites = try await S19b.rewrites(c.store, root: root, from: "trip", to: "archive/2026/trip")
        let relocation = FolderRelocation(
            commandID: CommandID(), intent: Data(#"{"action":"folder.relocate","rewrites":\#(rewrites.count),"salt":0}"#.utf8),
            rootID: root, newRoot: nil, rewrites: rewrites
        )
        _ = try await c.store.relocateFolder(relocation)
        let after = try await Self.subpaths(c, job)
        #expect(after == ["0:archive/2026/trip/Exports/b.jpg", "0:archive/2026/trip/a.jpg", "0:archive/2026/trip/day2/c.jpg", "0:other/d.jpg",
                          "1:trip/chosen0.jpg", "1:trip/chosen1.jpg", "1:trip/chosen2.jpg", "1:trip/chosen3.jpg"],
                "was \(before)")
        #expect(try await S05.count(c.store, "job_items", where: "output_subpath LIKE 'trip%' AND config_index = 0") == 0,
                "V114 needs no folder history after a Locate either")
        try await c.store.close()
    }
}

/// Batch B1-H, decided work B (orchestrator rules 2026-10-11), the catalog half: the pending photos
/// of an import job, the batches a kill left unfinished, and the durable fact that a job's
/// import-defaults step is pending (`import_defaults_steps`, part of migration v11), written in
/// the transaction that completes the import job and settled when nothing is left to do. The
/// step's chunks are committed here as the application commits them (one item per chunk, kind
/// `develop.importDefaults`), and "the kill" is simply stopping: what is durable is exactly what
/// the next open of the catalog reads.
@Suite("Batch B1-H catalog: the import-defaults step's pending photos, unfinished batches and durable fact", .serialized)
struct B1HImportDefaultsScopeTests {
    static let defaults = 30
    static let lens = ImportDefaultsParts(lens: true, camera: false)!

    static func firstImportJob(_ c: S05.Catalog) async throws -> JobID {
        try await c.store.read("test: read the import job") { db in
            let row = try #require(try Row.fetchOne(db, sql: "SELECT job_id FROM jobs WHERE kind = 'import' ORDER BY enqueue_sequence LIMIT 1"))
            let job: JobID = try StoredValues.entityID(row["job_id"], column: "job_id")
            return job
        }
    }

    /// A second import of `paths` into the same catalog (its own source root), completed asking for `parts`.
    static func secondImport(_ c: S05.Catalog, paths: [String], parts: ImportDefaultsParts? = lens) async throws
        -> (job: JobID, variants: [VariantID], assets: [AssetID]) {
        let job = try await S03.startJob(c.store, name: "second-card", workspace: c.workspace)
        let items = try await S03.discoverAndRun(c.store, job, paths: paths)
        var registrations: [ImportRegistration] = []
        for item in items {
            // Batch B1-H: hashes and location keys of their own (S03's defaults derive both from the ordinal, so a second
            // job's photos collided with the first job's and were never registered as this job's photos).
            registrations.append(try S03.registration(
                item, job: job, workspace: c.workspace, sourceHash: S03.digest(seed: Int(item.ordinal) + 20_000),
                locationKey: S03.digest(seed: Int(item.ordinal) + 30_000), captureTime: 1_750_000_100_000 + item.ordinal
            ))
        }
        _ = try await c.store.commitImportResults(job: job.id, generation: 0, results: registrations.map { .imported($0) })
        try await c.store.completeImportJob(job: job.id, generation: 0, importDefaults: parts)
        return (job.id, registrations.map(\.variantID), registrations.map(\.assetID))
    }

    /// An import-defaults batch frozen over `targets` photos (one item per chunk, as the job streams it).
    static func batch(targets: Int) -> S20a.Batch {
        S20a.Batch(
            batchID: BatchID(), kind: .importDefaults, items: [.exposure],
            source: DevelopBatchValue.Source(kind: DevelopBatchValue.Source.autoKind, provider: "defaults/import"), sourceRecipe: nil,
            targetCount: targets, chunkCount: targets
        )
    }

    /// Commits the batch's item `index` for `variant`: its "defaults" are Exposure +0.30 on the photo's own recipe.
    static func commitItem(_ c: S05.Catalog, _ batch: S20a.Batch, index: Int, variant: VariantID, asset: AssetID) async throws {
        let chunk = try await S20a.chunk(c.store, batch, [variant], chunkIndex: index, firstIndex: index)
        let own = try S05.recipe(asset: asset, hundredths: Self.defaults, pinned: false)
        _ = try await c.store.commitDevelopChunk(chunk, plans: try await S20a.plans(c, batch, chunk, override: [variant: own]))
    }

    static func factState(_ c: S05.Catalog, _ job: JobID) async throws -> String? {
        try await c.store.read("test: read the fact") { db in
            try String.fetchOne(db, sql: "SELECT parts || ':' || state FROM import_defaults_steps WHERE job_id = ?", arguments: [StoredValues.blob(job)])
        }
    }

    @Test("Pending photos of a job: its own imported photos without an import-defaults item, in order; edited and removed ones are listed but not counted untouched")
    func pendingPhotos() async throws {
        let c = try await S05.catalog("b1h-defaults-pending", photos: 6)
        defer { c.workspace.remove() }
        let first = try await Self.firstImportJob(c)
        let second = try await Self.secondImport(c, paths: ["second/IMG_A.CR3", "second/IMG_B.CR3"])
        #expect(try await c.store.importDefaultsPending(importedBy: first) == ImportDefaultsPending(variants: c.variants, untouchedCount: 6))
        let secondPending = try await c.store.importDefaultsPending(importedBy: second.job)
        #expect(secondPending == ImportDefaultsPending(variants: second.variants, untouchedCount: 2), "\(secondPending) vs \(second.variants)")
        #expect(try await c.store.importDefaultsPending(importedBy: JobID()) == .none, "an unknown job has no photos")
        #expect(try await c.store.unfinishedImportDefaults().isEmpty, "no step was started")

        try await S20a.edit(c, photo: 1, hundredths: 55) // the head is no longer the baseline revision
        try await S20a.edit(c, photo: 2, hundredths: 40)
        try await S20a.edit(c, photo: 2, hundredths: 0) // the baseline's values again: still a later revision (identity)
        _ = try await S19b.removeFromCatalog(c.store, [c.variants[3]])
        // Correction 2026-10-12: a flag (a metadata-only command) makes a revision and keeps the import state.
        _ = try await c.store.commitMetadataChunk(try await S05a.setChunk(c.store, .pick(.picked), [c.variants[5]]))
        let pending = try await c.store.importDefaultsPending(importedBy: first)
        #expect(pending.variants == c.variants && pending.untouchedCount == 3 && pending.removed == [c.variants[3]])
        // Decision 4: the heads say whether a photo is still in its import state, from its commands' records.
        let heads = Dictionary(uniqueKeysWithValues: try await c.store.developHeads(for: c.variants).map { ($0.variantID, $0.asImported) })
        #expect(heads[c.variants[0]] == true && heads[c.variants[1]] == false && heads[c.variants[2]] == false,
                "an edit back to the baseline's values is still a develop command that stands")
        #expect(heads[c.variants[5]] == true, "flagged since import: no develop change, still as imported")
        #expect(ImportDefaultsTargetQueries.metadataOnlyKinds.contains(BatchKindName.metadataSet)
            && ImportDefaultsTargetQueries.metadataOnlyKinds.contains(DescriptiveBatchKind.set)
            && !ImportDefaultsTargetQueries.metadataOnlyKinds.contains(BatchKindName.decoderUpgrade)
            && ImportDefaultsTargetQueries.metadataOnlyKinds.allSatisfy { DevelopBatchKind(rawValue: $0) == nil },
                "the registry of metadata-only kinds: no develop batch, no recipe-changing kind")

        // Reached by an import-defaults batch: no longer pending, whatever happens to the photo later.
        let batch = Self.batch(targets: 6)
        try await Self.commitItem(c, batch, index: 0, variant: c.variants[0], asset: c.photos[0].assetID)
        let after = try await c.store.importDefaultsPending(importedBy: first)
        #expect(after.variants == Array(c.variants[1...]) && after.untouchedCount == 2)
        let unfinished = try await c.store.unfinishedImportDefaults()
        #expect(unfinished.map(\.batchID) == [batch.batchID] && unfinished.first?.importJob == first && unfinished.first?.itemCount == 1
            && unfinished.first?.targetCount == 6 && unfinished.first?.label == batch.label)
        // A sync of another kind does not count as "reached".
        let sync = try await S20a.revisionBatch(c, sourcePhoto: 1, targets: 1)
        try await S20a.commit(c, sync, [c.variants[4]])
        #expect(try await c.store.importDefaultsPending(importedBy: first).variants == Array(c.variants[1...]))
        let secondAfter = try await c.store.importDefaultsPending(importedBy: second.job)
        #expect(secondAfter.untouchedCount == 2, "the other job's photos are not affected: \(secondAfter)")
        try await c.store.close()
    }

    @Test("The durable fact: written with the job's completion; kill before the first commit, mid-step and before settling; settled when nothing is left")
    func durableFactAndTheThreeKillPoints() async throws {
        let c = try await S05.catalog("b1h-defaults-fact", photos: 2)
        defer { c.workspace.remove() }
        let first = try await Self.firstImportJob(c)
        #expect(try await Self.factState(c, first) == nil, "a job completed without asking for defaults has no fact")
        #expect(try await c.store.settleImportDefaultsStep(job: first) == nil)
        // Kill point 1: the import completed; nothing of the step was committed. The fact is in the catalog.
        let job = try await Self.secondImport(c, paths: (0..<5).map { "second/IMG_\($0).CR3" })
        #expect(try await Self.factState(c, job.job) == "lens:pending")
        #expect(try await c.store.pendingImportDefaultsSteps() == [ImportDefaultsStepRequest(importJob: job.job, parts: Self.lens)])
        #expect(try await c.store.unfinishedImportDefaults().isEmpty)
        #expect(try await c.store.settleImportDefaultsStep(job: job.job) == .pending, "five untouched photos are pending: not settled")

        // Kill point 2: the step was frozen over the five photos and stopped after two items.
        let batch = Self.batch(targets: 5)
        for index in 0..<2 { try await Self.commitItem(c, batch, index: index, variant: job.variants[index], asset: job.assets[index]) }
        let unfinished = try await c.store.unfinishedImportDefaults()
        #expect(unfinished.map(\.batchID) == [batch.batchID] && unfinished.first?.importJob == job.job && unfinished.first?.itemCount == 2)
        #expect(try await c.store.settleImportDefaultsStep(job: job.job) == .pending, "an unfinished batch plus the pending fact")
        // The same batch goes on: its next items are the job's pending photos (the store takes a later chunk of the batch).
        let rest = try await c.store.importDefaultsPending(importedBy: job.job)
        #expect(rest.variants == Array(job.variants[2...]) && rest.untouchedCount == 3)
        for (offset, variant) in rest.variants.enumerated() {
            try await Self.commitItem(c, batch, index: 2 + offset, variant: variant, asset: job.assets[2 + offset])
        }
        #expect(try await c.store.batchItems(batch.batchID).map(\.itemIndex) == [0, 1, 2, 3, 4])
        #expect(try await c.store.unfinishedImportDefaults().isEmpty)

        // Kill point 3: the last item is committed and the fact is still pending; the next open settles it.
        #expect(try await Self.factState(c, job.job) == "lens:pending")
        #expect(try await c.store.settleImportDefaultsStep(job: job.job) == .finished)
        #expect(try await Self.factState(c, job.job) == "lens:finished")
        #expect(try await c.store.pendingImportDefaultsSteps().isEmpty)
        for index in 0..<5 { #expect(try await S20a.head(c.store, job.variants[index]).hundredths == Self.defaults) }
        #expect(try await S05.count(c.store, "batches", where: "kind = 'develop.importDefaults'") == 1, "one batch, one Library undo entry")
        #expect(try await c.store.importDefaultsRecipes(for: job.variants).count == 5, "Reset returns to the step for each of them")
        // Decision 5: the default Before is the same state (the step's revision); a photo without a step shows its baseline.
        let stepped = try #require(try await c.store.comparisonRevision(for: job.variants[0], revision: nil))
        #expect(stepped.revisionID == (try await S20a.head(c.store, job.variants[0]).head.head))
        let plain = try #require(try await c.store.comparisonRevision(for: c.variants[0], revision: nil))
        #expect(plain.isBaseline)

        // A job that added nothing is settled at its completion; a job that never completed can have its fact recorded by the step.
        let empty = try await S03.startJob(c.store, name: "empty-card", workspace: c.workspace)
        _ = try await S03.discoverAndRun(c.store, empty, paths: ["empty/NOT_A_PHOTO.CR3"])
        try await c.store.write("test: the only file is not a photo") { db in
            try db.execute(sql: "UPDATE import_items SET state = 'unsupported' WHERE job_id = ?", arguments: [StoredValues.blob(empty.id)])
        }
        try await c.store.completeImportJob(job: empty.id, generation: 0, importDefaults: Self.lens)
        #expect(try await Self.factState(c, empty.id) == "lens:notNeeded")
        try await c.store.recordImportDefaultsStep(job: first, parts: Self.lens)
        #expect(try await Self.factState(c, first) == "lens:pending")
        try await c.store.recordImportDefaultsStep(job: job.job, parts: ImportDefaultsParts(lens: true, camera: true)!)
        #expect(try await Self.factState(c, job.job) == "lens:finished", "an existing fact is left as it is")
        try await c.store.close()
    }

    @Test("ADR-115 EF finding 13: a virtual copy's default Before is its Reset target, its master's standing import-defaults step")
    func virtualCopyBeforeIsItsResetTarget() async throws {
        let c = try await S05.catalog("b1h-defaults-copy-before", photos: 1)
        defer { c.workspace.remove() }
        let job = try await Self.secondImport(c, paths: ["second/IMG_0.CR3"])
        let batch = Self.batch(targets: 1)
        try await Self.commitItem(c, batch, index: 0, variant: job.variants[0], asset: job.assets[0])
        let step = try await S20a.head(c.store, job.variants[0]).head.head
        let copy = try #require(try await S20c.copy(c.store, [job.variants[0]]).copies.first)
        #expect(try await c.store.importDefaultsRecipes(for: [copy])[copy] != nil, "the copy's Reset returns to its master's step (ADR-083 item 4)")
        let copyBefore = try #require(try await c.store.comparisonRevision(for: copy, revision: nil))
        #expect(copyBefore.revisionID == step, "the copy's default Before is that same state (decision 5), not the bare import baseline")
        let masterBefore = try #require(try await c.store.comparisonRevision(for: job.variants[0], revision: nil))
        #expect(masterBefore.revisionID == step, "the master's Before is unchanged")
        // A copy of a photo without a step shows its master's import baseline.
        let plainCopy = try #require(try await S20c.copy(c.store, [c.variants[0]]).copies.first)
        let plainBefore = try #require(try await c.store.comparisonRevision(for: plainCopy, revision: nil))
        #expect(plainBefore.isBaseline && plainBefore.revisionID != step)
        try await c.store.close()
    }

    @Test("A companion attached by a later job (a JPEG beside an older RAW) does not make the RAW one of that job's photos")
    func companionIsNotAnImportedPhoto() async throws {
        let c = try await S05.catalog("b1h-defaults-companion", photos: 2)
        defer { c.workspace.remove() }
        let job = try await Self.firstImportJob(c)
        // The S19d shape: an `imported` item of another job that names the RAW's asset with outcome detail `attachedSidecar`.
        let later = try await S03.startJob(c.store, name: "sync", workspace: c.workspace)
        _ = try await S03.discoverAndRun(c.store, later, paths: ["s05/IMG_0.JPG"])
        let asset = c.photos[0].assetID
        try await c.store.write("test: attach a companion") { db in
            try db.execute(
                sql: "UPDATE import_items SET state = 'imported', asset_id = ?, outcome_detail = ? WHERE job_id = ?",
                arguments: [StoredValues.blob(asset), ImportOutcomeDetail.attachedSidecar, StoredValues.blob(later.id)]
            )
        }
        #expect(try await c.store.importDefaultsPending(importedBy: later.id) == .none)
        #expect(try await c.store.importDefaultsPending(importedBy: job).variants == c.variants)
        // A job that only attached a companion asks for no step: its fact is settled at completion.
        try await c.store.completeImportJob(job: later.id, generation: 0, importDefaults: Self.lens)
        #expect(try await Self.factState(c, later.id) == "lens:notNeeded")
        // The same rule for Previous Import (S19d × S19b): a job that only attached a companion added no photo.
        let previous = try await c.store.read("test: previous import") { db in try LibrarySourceResolver.previousImportJob(db) }
        #expect(previous == job)
        let shown = try await c.store.read("test: imported by") { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM variants v WHERE \(LibraryRuleCompiler.importedBy)", arguments: [StoredValues.blob(later.id)]) ?? -1
        }
        #expect(shown == 0, "the later job's Previous Import list would be empty")
        try await c.store.close()
    }
}
