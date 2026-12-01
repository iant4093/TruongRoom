import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// Develop batches on real catalogs created by the production factory (S20 brief sections 2.3
/// and 7.1; ADR-051 item 1): the chunk transaction on the S05a batch tables (no migration),
/// idempotency, chunking and a crash between chunks, explicit skip/conflict outcomes, a rejected
/// recipe never erasing another photo's edit, Library undo/redo of a recipe batch, Reset, and a
/// streamed (Auto Tone) batch. Tests end with the independent verifier (V01–V109).
@Suite("S20a develop batch store: commit, idempotency, chunks, commands between chunks, outcomes, Library undo/redo, reset, streamed batch", .serialized)
struct S20aDevelopBatchStoreTests {
    static func expectVerified(_ c: S05.Catalog, store: GRDBCatalogStore? = nil) async throws {
        try await (store ?? c.store).close()
        let verification = try S05.verify(c.paths)
        #expect(verification.passed, "verifier: \(verification.failed) \(verification.output.prefix(1500))")
    }

    static func counts(_ c: S05.Catalog) async throws -> [Int] {
        [try await S05.count(c.store, "commands"), try await S05.count(c.store, "revisions"), try await S05.count(c.store, "batch_items"),
         try await S05.count(c.store, "history_events"), try await S05.count(c.store, "library_undo_entries"), try await S05.count(c.store, "batches")]
    }

    // MARK: Commit

    @Test("A sync over 29 photos: the checked row on every applied target, one edit revision and event each, ratings and pins kept, unchanged items create nothing")
    func syncCommit() async throws {
        let c = try await S05.catalog("s20a-sync", photos: 30)
        defer { c.workspace.remove() }
        try await S20a.edit(c, photo: 0, hundredths: 70)                      // the source
        try await S20a.edit(c, photo: 1, hundredths: 70)                      // already has the value
        try await S20a.edit(c, photo: 2, hundredths: -30)
        _ = try await c.store.commitMetadataChunk(try await S05a.setChunk(c.store, .rating(try Rating(3)), [c.variants[2]]))
        let undone = try await S20a.edit(c, photo: 3, hundredths: 25)        // photo 3 has an undone edit (a redo entry)
        _ = try await c.store.moveHead(try S05.move(c, photo: 3, .undo, from: undone.revisionID, to: c.photos[3].revisionID, generation: 1))
        let targets = Array(c.variants[1...])
        let before = Dictionary(uniqueKeysWithValues: try await c.store.developHeads(for: targets).map { ($0.variantID, $0) })
        let revisionsBefore = try await S05.count(c.store, "revisions")
        let batch = try await S20a.revisionBatch(c, sourcePhoto: 0, targets: targets.count)
        let chunk = try await S20a.chunk(c.store, batch, targets)
        let ack = try await c.store.commitDevelopChunk(chunk, plans: try await S20a.plans(c, batch, chunk))

        #expect(!ack.replayed && ack.result.items.count == 29)
        #expect(ack.result.items.filter { $0.status == .unchanged }.map(\.variantID) == [c.variants[1]])
        #expect(ack.result.items.filter { $0.status == .applied }.count == 28)
        #expect(try await S05.count(c.store, "revisions") == revisionsBefore + 28, "unchanged items create no revision")
        let after = try await c.store.developHeads(for: targets)
        #expect(after.count == 29)
        for new in after {
            let old = try #require(before[new.variantID])
            let state = try await S20a.head(c.store, new.variantID)
            #expect(state.hundredths == 70 && state.decoder == S05.pin.decoderVersion)
            if new.variantID == c.variants[1] {
                #expect(new.head == old.head && new.generation == old.generation)
                continue
            }
            #expect(new.generation.rawValue == old.generation.rawValue + 1)
            let record = try #require(try await c.store.revisionRecord(new.head))
            #expect(record.parentRevisionID == old.head && record.recipeHash == new.recipeHash)
            let item = try #require(ack.result.items.first { $0.variantID == new.variantID })
            #expect(item.afterRevision == new.head && item.beforeRevision == old.head && item.recipeHash == new.recipeHash && item.reason == nil)
            #expect(new.baselineRevision == old.baselineRevision, "the import baseline is still the photo's first revision")
        }
        #expect(try await S05a.metadata(c.store, c.variants[2]).rating.stars == 3, "a sync never changes a rating (V109)")
        #expect(try await c.store.historyState(for: c.variants[3]).redo == nil, "a sync step is a branch point: the photo's redo stack is cleared")
        #expect(try await S05.count(c.store, "history_events", where: "action = 'edit' AND label = 'Sync Settings (batch of 29)'") == 28)
        #expect(try await S05.count(c.store, "commands", where: "kind = 'develop.sync'") == 1)
        let state = try await c.store.libraryUndoState()
        #expect(state.undo?.batchID == batch.batchID && state.undo?.label == "Sync Settings (29 Photos)" && state.undo?.kind == "develop.sync"
            && state.undo?.field == "settings" && state.redo == nil)
        // The source photo was not a target.
        #expect(try await S20a.head(c.store, c.variants[0]).head.generation.rawValue == 1)
        try await Self.expectVerified(c)
    }

    @Test("The same ID and intent returns the recorded result; another intent is invalidInput; a stale target rolls back the whole chunk")
    func idempotencyAndStale() async throws {
        let c = try await S05.catalog("s20a-idempotent", photos: 4)
        defer { c.workspace.remove() }
        try await S20a.edit(c, photo: 0, hundredths: 45)
        let targets = Array(c.variants[1...])
        let batch = try await S20a.revisionBatch(c, sourcePhoto: 0, targets: 3)
        let chunk = try await S20a.chunk(c.store, batch, targets)
        let plans = try await S20a.plans(c, batch, chunk)
        let first = try await c.store.commitDevelopChunk(chunk, plans: plans)
        let committed = try await Self.counts(c)
        // A retry: the same bytes return the recorded result even when the outcomes are recomputed
        // differently (here: all cancelled); nothing is written twice.
        let cancelled = chunk.targets.map { DevelopTargetPlan(itemIndex: $0.itemIndex, outcome: .skip(reason: "cancelled")) }
        let again = try await c.store.commitDevelopChunk(chunk, plans: cancelled)
        #expect(again.replayed && again.sequence == first.sequence && again.result == first.result)
        #expect(try await Self.counts(c) == committed, "no second revision")
        let other = try await S20a.chunk(c.store, batch, targets, commandID: chunk.commandID, salt: "other")
        #expect(await caughtPhotoErrorAsync { _ = try await c.store.commitDevelopChunk(other, plans: cancelled) }?.code == .invalidInput)
        // A stale target (expected generation 0 after the sync moved it) rolls back everything.
        try await S20a.edit(c, photo: 0, hundredths: -80)
        let second = try await S20a.revisionBatch(c, sourcePhoto: 0, targets: 3)
        let fresh = try await S20a.chunk(c.store, second, targets)
        var staleTargets = fresh.targets
        staleTargets[1] = DevelopBatchTarget(itemIndex: 1, variantID: targets[1], baseRevisionID: c.photos[2].revisionID, expectedGeneration: .initial,
                                             newRevisionID: RevisionID())
        let stale = DevelopBatchChunk(commandID: fresh.commandID, intent: fresh.intent, header: fresh.header, chunkIndex: 0,
                                      eventLabel: fresh.eventLabel, targets: staleTargets)
        let stalePlans = try await S20a.plans(c, second, fresh)
        let editCounts = try await Self.counts(c)
        #expect(await caughtPhotoErrorAsync { _ = try await c.store.commitDevelopChunk(stale, plans: stalePlans) }?.code == .staleGeneration)
        #expect(try await Self.counts(c) == editCounts, "nothing of the stale chunk was written")
        #expect(try await S20a.head(c.store, targets[0]).hundredths == 45)
        try await Self.expectVerified(c)
    }

    // MARK: Chunks

    @Test("Chunk size 4 over 10 photos: three commands, one batch row, one list entry; a crash between chunks leaves 'applied to 8 of 10'")
    func chunksAndPartialBatch() async throws {
        let c = try await S05.catalog("s20a-chunks", photos: 11)
        defer { c.workspace.remove() }
        #expect(try await c.store.latestDevelopBatch() == nil, "no develop batch yet")
        try await S20a.edit(c, photo: 0, hundredths: 35)
        let targets = Array(c.variants[1...])
        let batch = try await S20a.revisionBatch(c, sourcePhoto: 0, targets: 10, chunkCount: 3)
        // Only chunks 0 and 1 commit (the process "dies" before chunk 2).
        let acknowledgements = try await S20a.commit(c, batch, targets, size: 4, upTo: 2)
        #expect(acknowledgements.count == 2 && acknowledgements.map(\.result.chunkIndex) == [0, 1])
        #expect(try await S05.count(c.store, "commands", where: "kind = 'develop.sync'") == 2)
        do {
            // The awaited values are read first: the right side of && is a synchronous autoclosure.
            let first = try await S05.count(c.store, "batches")
            let second = try await S05.count(c.store, "library_undo_entries")
            #expect(first == 1 && second == 1)
        }
        var state = try await c.store.libraryUndoState()
        #expect(state.undo?.itemCount == 8 && state.undo?.targetCount == 10 && state.undo?.menuLabel == "Sync Settings (10 Photos; applied to 8)")
        // The interrupted-batch notice at the next open is read from this catalog state (ADR-061 item 4).
        var latest = try #require(try await c.store.latestDevelopBatch())
        #expect(latest.batchID == batch.batchID && latest.kind == "develop.sync" && latest.itemCount == 8 && latest.targetCount == 10)
        do {
            // The awaited values are read first: the right side of && is a synchronous autoclosure.
            let first = try await S20a.head(c.store, targets[7]).hundredths
            let second = try await S20a.head(c.store, targets[8]).hundredths
            #expect(first == 35 && second == 0)
        }
        // A chunk whose header differs from its batch, a chunk of a batch without its first chunk,
        // and outcomes that do not match the targets are refused.
        let last = Array(targets[8...])
        let renamed = S20a.Batch(batchID: batch.batchID, kind: .paste, items: batch.items, source: batch.source, sourceRecipe: batch.sourceRecipe,
                                 targetCount: 10, chunkCount: 3)
        let wrongHeader = try await S20a.chunk(c.store, renamed, last, chunkIndex: 2, firstIndex: 8)
        #expect(await caughtPhotoErrorAsync { _ = try await c.store.commitDevelopChunk(wrongHeader, plans: try await S20a.plans(c, renamed, wrongHeader)) }?.code
            == .invalidInput)
        let orphanBatch = try await S20a.revisionBatch(c, sourcePhoto: 0, targets: 10, chunkCount: 3)
        let orphan = try await S20a.chunk(c.store, orphanBatch, last, chunkIndex: 2, firstIndex: 8)
        #expect(await caughtPhotoErrorAsync { _ = try await c.store.commitDevelopChunk(orphan, plans: try await S20a.plans(c, orphanBatch, orphan)) }?.code
            == .invalidInput)
        let third = try await S20a.chunk(c.store, batch, last, chunkIndex: 2, firstIndex: 8)
        let thirdPlans = try await S20a.plans(c, batch, third)
        #expect(await caughtPhotoErrorAsync { _ = try await c.store.commitDevelopChunk(third, plans: Array(thirdPlans.dropLast())) }?.code == .invalidInput)
        #expect(try await S05.count(c.store, "batch_items") == 8, "none of the refused chunks wrote anything")
        // The third chunk then completes the batch.
        _ = try await c.store.commitDevelopChunk(third, plans: thirdPlans)
        state = try await c.store.libraryUndoState()
        #expect(state.undo?.itemCount == 10 && state.undo?.menuLabel == "Sync Settings (10 Photos)")
        do {
            // The awaited values are read first: the right side of && is a synchronous autoclosure.
            let first = try await S05.count(c.store, "batches")
            let second = try await S05.count(c.store, "library_undo_entries")
            #expect(first == 1 && second == 1)
        }
        latest = try #require(try await c.store.latestDevelopBatch())
        #expect(latest.batchID == batch.batchID && latest.itemCount == 10, "complete: nothing reads as interrupted")
        try await Self.expectVerified(c)
    }

    // MARK: The user's commands between chunks

    @Test("The user's commands are committed between the chunks of a sync; a kill after an interleaved edit keeps the chunks and the edits, the batch is a prefix, and the verifier reconciles")
    func commandsBetweenChunksAndAKill() async throws {
        let c = try await S05.catalog("s20a-between-chunks", photos: 9)
        defer { c.workspace.remove() }
        try await S20a.edit(c, photo: 0, hundredths: 35)
        let targets = Array(c.variants[1...6])
        let batch = try await S20a.revisionBatch(c, sourcePhoto: 0, targets: 6, chunkCount: 3)
        // Chunk 0, then the user's own commands while the batch runs (or is paused): an edit of
        // a photo outside the batch, an edit of a target the batch has not reached, and a rating
        // of another target it has not reached.
        let first = try #require(try await S20a.commit(c, batch, targets, size: 2, upTo: 1).first)
        let outside = try await S20a.edit(c, photo: 7, hundredths: -40)
        let onTarget = try await S20a.edit(c, photo: 4, hundredths: -10)
        let rated = try await c.store.commitMetadataChunk(try await S05a.setChunk(c.store, .rating(try Rating(4)), [targets[2]]))
        // Chunk 1 as the application plans it: the rated photo gets the step on its new head (its
        // settings did not change), the edited one is kept (`conflict`, `changedSince`).
        let second = try await S20a.chunk(c.store, batch, [targets[2], targets[3]], chunkIndex: 1, firstIndex: 2)
        var plans = try await S20a.plans(c, batch, second)
        plans[1] = DevelopTargetPlan(itemIndex: 3, outcome: .conflict(reason: "changedSince"))
        let chunk1 = try await c.store.commitDevelopChunk(second, plans: plans)
        #expect(chunk1.result.items.map(\.status) == [.applied, .conflict])
        #expect(chunk1.result.items[0].beforeRevision == rated.result.items[0].afterRevision, "the step is a child of the rated head")
        // One more edit, and the process dies before chunk 2.
        let last = try await S20a.edit(c, photo: 8, hundredths: -20)
        #expect(first.sequence < outside.sequence && outside.sequence < onTarget.sequence && onTarget.sequence < rated.sequence
            && rated.sequence < chunk1.sequence && chunk1.sequence < last.sequence, "the commands are committed in the order they were issued")
        try await c.store.close()
        let verification = try S05.verify(c.paths)
        #expect(verification.passed, "verifier after the kill: \(verification.failed) \(verification.output.prefix(1500))")

        let reopened = try #require(try await GRDBCatalogStoreFactory().openCatalog(in: c.paths, request: .writable, lease: c.lease) as? GRDBCatalogStore)
        do {
            // The awaited values are read first: the right side of && is a synchronous autoclosure.
            let first = try await S20a.head(reopened, c.variants[7]).hundredths
            let second = try await S20a.head(reopened, c.variants[8]).hundredths
            #expect(first == -40 && second == -20, "both interleaved edits are durable")
        }
        #expect(try await S20a.head(reopened, targets[3]).hundredths == -10, "the later edit of a target is never overwritten")
        do {
            // The awaited values are read first: the right side of && is a synchronous autoclosure.
            let first = try await S20a.head(reopened, targets[2]).hundredths
            let second = try await S05a.metadata(reopened, targets[2]).rating.stars
            #expect(first == 35 && second == 4, "the rated target has the settings and keeps its rating")
        }
        do {
            // The awaited values are read first: the right side of && is a synchronous autoclosure.
            let first = try await S20a.head(reopened, targets[0]).hundredths
            let second = try await S20a.head(reopened, targets[1]).hundredths
            #expect(first == 35 && second == 35)
        }
        do {
            // The awaited values are read first: the right side of && is a synchronous autoclosure.
            let first = try await S20a.head(reopened, targets[4]).hundredths
            let second = try await S20a.head(reopened, targets[5]).hundredths
            #expect(first == 0 && second == 0, "the chunk that never ran changed nothing")
        }
        let items = try await reopened.batchItems(batch.batchID)
        #expect(items.map(\.itemIndex) == [0, 1, 2, 3] && items.map(\.status) == [.applied, .applied, .applied, .conflict],
                "the batch is a prefix of its frozen targets")
        #expect(try await S05.count(reopened, "batches", where: "kind = 'develop.sync'") == 1)
        // Library ⌘Z: the rating made meanwhile is the newest entry; the sync step sits on top of
        // it, so that photo is kept (conflict). The next ⌘Z reverts the partial sync and skips
        // the photo the batch kept.
        var state = try await reopened.libraryUndoState()
        #expect(state.undo?.kind == BatchKindName.metadataSet)
        let ratingUndo = try await reopened.commitBatchMoveChunk(try await S05a.moveChunk(reopened, .undo))
        #expect(ratingUndo.result.items.map(\.status) == [.conflict])
        state = try await reopened.libraryUndoState()
        #expect(state.undo?.batchID == batch.batchID && state.undo?.itemCount == 4 && state.undo?.targetCount == 6)
        let syncUndo = try await reopened.commitBatchMoveChunk(try await S05a.moveChunk(reopened, .undo))
        #expect(syncUndo.result.items.map(\.status) == [.reverted, .reverted, .reverted, .skipped])
        do {
            // The awaited values are read first: the right side of && is a synchronous autoclosure.
            let first = try await S20a.head(reopened, targets[2]).hundredths
            let second = try await S05a.metadata(reopened, targets[2]).rating.stars
            #expect(first == 0 && second == 4, "back at the rated head")
        }
        #expect(try await S20a.head(reopened, targets[3]).hundredths == -10)
        try await Self.expectVerified(c, store: reopened)
    }

    // MARK: Outcomes

    @Test("Skip and conflict items are recorded with their reasons and touch nothing; a recipe of another photo fails the whole chunk and erases no edit")
    func outcomes() async throws {
        let c = try await S05.catalog("s20a-outcomes", photos: 5)
        defer { c.workspace.remove() }
        try await S20a.edit(c, photo: 0, hundredths: 60)
        try await S20a.edit(c, photo: 2, hundredths: -45)
        let targets = Array(c.variants[1...])
        let batch = try await S20a.revisionBatch(c, sourcePhoto: 0, targets: 4)
        let chunk = try await S20a.chunk(c.store, batch, targets)
        var plans = try await S20a.plans(c, batch, chunk)
        // A recipe that belongs to another photo (the wrong asset) in item 3: nothing is committed,
        // and photo 2's previous edit (−0.45) is still there.
        let foreign = try StrictRecipeCodec().encodeForWrite(try S05.recipe(asset: c.photos[0].assetID, hundredths: 60))
        let good = plans
        plans[3] = DevelopTargetPlan(itemIndex: 3, outcome: .apply(recipe: foreign, recipeHash: try S03.sha256(foreign, workspace: c.workspace)))
        let before = try await Self.counts(c)
        #expect(await caughtPhotoErrorAsync { _ = try await c.store.commitDevelopChunk(chunk, plans: plans) }?.code == .invalidInput)
        #expect(try await Self.counts(c) == before, "all-or-nothing per chunk")
        #expect(try await S20a.head(c.store, c.variants[2]).hundredths == -45, "a failure on one photo never erases another photo's edit")
        // A reason that is not a bounded token is refused.
        plans[3] = DevelopTargetPlan(itemIndex: 3, outcome: .skip(reason: "not a token"))
        #expect(await caughtPhotoErrorAsync { _ = try await c.store.commitDevelopChunk(chunk, plans: plans) }?.code == .invalidInput)
        // Explicit outcomes: item 0 applied, item 1 skipped, item 2 conflict, item 3 an `apply`
        // whose recipe is the photo's own head (recorded unchanged).
        let own = try await S20a.head(c.store, targets[3]).head
        let outcomes = [
            good[0],
            DevelopTargetPlan(itemIndex: 1, outcome: .skip(reason: "decoderUnresolved")),
            DevelopTargetPlan(itemIndex: 2, outcome: .conflict(reason: "changedSince"), notes: ["toneCurve.points:unknownItem"]),
            DevelopTargetPlan(itemIndex: 3, outcome: .apply(recipe: own.recipe, recipeHash: own.recipeHash)),
        ]
        let ack = try await c.store.commitDevelopChunk(chunk, plans: outcomes)
        #expect(ack.result.items.map(\.status) == [.applied, .skipped, .conflict, .unchanged])
        #expect(ack.result.items.map(\.reason) == [nil, "decoderUnresolved", "changedSince", nil])
        #expect(ack.result.items[2].notes == ["toneCurve.points:unknownItem"] && ack.result.items[0].notes == nil)
        #expect(ack.result.items.dropFirst().allSatisfy { $0.beforeRevision == $0.afterRevision && $0.recipeHash == nil })
        do {
            // The awaited values are read first: the right side of && is a synchronous autoclosure.
            let first = try await S20a.head(c.store, c.variants[2]).hundredths
            let second = try await S20a.head(c.store, targets[2]).hundredths
            #expect(first == -45 && second == 0)
        }
        #expect(try await S05.count(c.store, "revisions", where: "command_id = \(S05a.blobLiteral(chunk.commandID))") == 1)
        let stored = try await c.store.batchItems(batch.batchID)
        #expect(stored.map(\.status) == [.applied, .skipped, .conflict, .unchanged])
        // The recorded result is what a replay returns.
        let replay = try await c.store.commitDevelopChunk(chunk, plans: outcomes)
        #expect(replay.replayed && replay.result == ack.result)
        try await c.store.close()
        // V100 objects to the scripted outcomes (a photo that could be synced was "skipped"): the
        // structural checks and V109 must still pass.
        let verification = try S05.verify(c.paths)
        #expect(Set(verification.failed).isSubset(of: ["V100-sync-oracle"]), "verifier: \(verification.failed) \(verification.output.prefix(1500))")
    }

    @Test("A develop step keeps the photo's accepted-artifact rows and never copies the source's")
    func artifactsStay() async throws {
        let c = try await S05.catalog("s20a-artifacts", photos: 2)
        defer { c.workspace.remove() }
        try await S20a.edit(c, photo: 0, hundredths: 20)
        // Photo 1 gets a revision with an accepted artifact. Since S05b review F2 a new artifact row needs its promoted file
        // (batch B1-F: the test places a 10-byte file; its content is not verified here).
        let artifact = CommittedArtifact(hash: S03.digest(9), byteLength: 10, formatID: "test", formatVersion: 1, role: "mask")
        let file = c.paths.promotedArtifactURL(artifact.hash)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 10).write(to: file)
        let state = try await c.store.historyState(for: c.variants[1])
        let withArtifact = DevelopRecipe(
            sourceAssetID: c.photos[1].assetID, providerConfig: .pinned(providerID: S05.pin.providerID, decoderVersion: S05.pin.decoderVersion),
            exposure: .zero, acceptedArtifacts: [AcceptedArtifactReference(hash: artifact.hash, role: artifact.role, formatID: artifact.formatID,
                                                                           formatVersion: artifact.formatVersion)]
        )
        let bytes = try StrictRecipeCodec().encodeForWrite(withArtifact)
        _ = try await c.store.commitRevision(RevisionCommit(
            commandID: CommandID(), kind: EditCommandKind.artifacts, intent: Data("{}".utf8), variantID: c.variants[1], baseRevisionID: state.head,
            expectedGeneration: state.generation, newRevisionID: RevisionID(), historyEventID: HistoryEventID(), action: .edit, label: "Mask",
            recipe: bytes, recipeHash: try S03.sha256(bytes, workspace: c.workspace), artifacts: [artifact]
        ))
        let batch = try await S20a.revisionBatch(c, kind: .paste, sourcePhoto: 0, targets: 1)
        let ack = try await S20a.commit(c, batch, [c.variants[1]])
        #expect(ack.first?.result.items.map(\.status) == [.applied])
        let head = try await S20a.head(c.store, c.variants[1])
        #expect(head.hundredths == 20)
        let recipe = try StrictRecipeCodec().decode(head.head.recipe, ownerAssetID: head.head.assetID, context: .read)
        #expect(recipe.acceptedArtifacts == withArtifact.acceptedArtifacts, "the photo's own artifacts stay in its recipe")
        #expect(try await S05.count(c.store, "revision_artifacts", where: "revision_id = \(S05a.blobLiteral(head.head.head))") == 1)
        do {
            // The awaited values are read first: the right side of && is a synchronous autoclosure.
            let first = try await S05.count(c.store, "revision_artifacts")
            let second = try await S05.count(c.store, "artifacts")
            #expect(first == 2 && second == 1)
        }
    }

    // MARK: Library undo / redo

    @Test("Library undo of a sync reverts, skips a photo already undone in Develop, keeps a changed photo; redo reapplies; it survives a reopen")
    func libraryUndoRedo() async throws {
        let c = try await S05.catalog("s20a-library-undo", photos: 5)
        defer { c.workspace.remove() }
        try await S20a.edit(c, photo: 0, hundredths: 70)
        try await S20a.edit(c, photo: 4, hundredths: 70)                      // unchanged in the batch
        let targets = Array(c.variants[1...])
        let batch = try await S20a.revisionBatch(c, sourcePhoto: 0, targets: 4)
        let sync = try #require(try await S20a.commit(c, batch, targets).first)
        let items = sync.result.items
        // Photo 2: Develop ⌘Z of its sync step. Photo 3: an Exposure edit on top (conflict).
        _ = try await c.store.moveHead(try S05.move(c, photo: 2, .undo, from: items[1].afterRevision, to: items[1].beforeRevision, generation: 1))
        let edit = try await S20a.edit(c, photo: 3, hundredths: -100)

        let undo = try await c.store.commitBatchMoveChunk(try await S05a.moveChunk(c.store, .undo))
        #expect(undo.result.items.map(\.status) == [.reverted, .skipped, .conflict, .skipped])
        #expect(try await S20a.head(c.store, targets[0]).hundredths == 0)
        #expect(try await c.store.historyState(for: targets[2]).head == edit.revisionID, "a conflict is never overwritten")
        var state = try await c.store.libraryUndoState()
        #expect(state.redo?.batchID == batch.batchID && state.undo == nil)
        #expect(try await c.store.historyState(for: targets[0]).redo?.target == items[0].afterRevision, "the undo is one step of the photo's own history")

        try await c.store.close()
        let reopened = try #require(try await GRDBCatalogStoreFactory().openCatalog(in: c.paths, request: .writable, lease: c.lease) as? GRDBCatalogStore)
        state = try await reopened.libraryUndoState()
        #expect(state.redo?.batchID == batch.batchID && state.redo?.label == "Sync Settings (4 Photos)")
        let redo = try await reopened.commitBatchMoveChunk(try await S05a.moveChunk(reopened, .redo))
        #expect(redo.result.items.map(\.status) == [.reapplied, .reapplied, .conflict, .skipped])
        do {
            // The awaited values are read first: the right side of && is a synchronous autoclosure.
            let first = try await S20a.head(reopened, targets[0]).hundredths
            let second = try await S20a.head(reopened, targets[1]).hundredths
            #expect(first == 70 && second == 70)
        }
        #expect(try await S20a.head(reopened, targets[2]).hundredths == -100)
        try await Self.expectVerified(c, store: reopened)
    }

    // MARK: Reset and Paste

    @Test("Reset assigns each photo's own import baseline values and keeps its pin; heads are read with their baselines in windows")
    func resetAndHeads() async throws {
        let c = try await S05.catalog("s20a-reset", photos: 32)
        defer { c.workspace.remove() }
        try await S20a.edit(c, photo: 0, hundredths: 50)
        try await S20a.edit(c, photo: 1, hundredths: -120)
        try await S20a.edit(c, photo: 1, hundredths: 15)
        let heads = try await c.store.developHeads(for: c.variants + [VariantID()])
        #expect(heads.count == 32, "33 requested IDs are read in two windows of at most 32 rows; an unknown photo is left out")
        #expect(Set(heads.map(\.variantID)) == Set(c.variants))
        for (index, photo) in c.photos.enumerated() {
            let head = try #require(heads.first { $0.variantID == photo.variantID })
            #expect(head.baselineRevision == photo.revisionID && head.baselineRecipe == photo.recipe && head.assetID == photo.assetID)
            #expect((head.head == photo.revisionID) == (index > 1))
        }
        let batch = S20a.resetBatch(targets: 3)
        let ack = try #require(try await S20a.commit(c, batch, Array(c.variants[0...2])).first)
        #expect(ack.result.items.map(\.status) == [.applied, .applied, .unchanged])
        for photo in 0...1 {
            let state = try await S20a.head(c.store, c.variants[photo])
            #expect(state.hundredths == 0 && state.decoder == S05.pin.decoderVersion, "a reset is an edit revision: the photo keeps its decoder pin")
            #expect(state.head.recipe != c.photos[photo].recipe, "so its bytes differ from the unpinned baseline's")
            #expect(state.head.baselineRevision == c.photos[photo].revisionID)
        }
        #expect(try await S05.count(c.store, "history_events", where: "action = 'edit' AND label = 'Reset'") == 2)
        #expect(try await c.store.libraryUndoState().undo?.label == "Reset (3 Photos)")
        // Library ⌘Z brings both edits back.
        _ = try await c.store.commitBatchMoveChunk(try await S05a.moveChunk(c.store, .undo))
        do {
            // The awaited values are read first: the right side of && is a synchronous autoclosure.
            let first = try await S20a.head(c.store, c.variants[0]).hundredths
            let second = try await S20a.head(c.store, c.variants[1]).hundredths
            #expect(first == 50 && second == 15)
        }
        try await Self.expectVerified(c)
    }

    // MARK: Streamed batch (Auto Tone on each photo)

    @Test("A streamed batch commits one item per chunk; other commands interleave; after a stop it holds a prefix and Library undo reverts it")
    func streamedBatch() async throws {
        let c = try await S05.catalog("s20a-streamed", photos: 6)
        defer { c.workspace.remove() }
        let targets = c.variants
        let batch = S20a.Batch(
            batchID: BatchID(), kind: .autoTone, items: [.exposure],
            source: DevelopBatchValue.Source(kind: DevelopBatchValue.Source.autoKind, provider: "uitest-auto/1"), sourceRecipe: nil,
            targetCount: 6, chunkCount: 6
        )
        var committed: [BatchChunkAcknowledgement] = []
        for index in 0..<4 {
            let variant = targets[index]
            let chunk = try await S20a.chunk(c.store, batch, [variant], chunkIndex: index, firstIndex: index)
            // Each photo's own value (the labeled UI-test double's rule, which V100 replays).
            let own = try S05.recipe(asset: c.photos[index].assetID, hundredths: S20a.testAutoHundredths(variant), pinned: false)
            committed.append(try await c.store.commitDevelopChunk(chunk, plans: try await S20a.plans(c, batch, chunk, override: [variant: own])))
            // Another command between two items (a rating): the batch keeps growing afterwards.
            if index == 1 { _ = try await c.store.commitMetadataChunk(try await S05a.setChunk(c.store, .pick(.picked), [targets[5]])) }
        }
        #expect(committed.map(\.result.chunkIndex) == [0, 1, 2, 3] && committed.allSatisfy { $0.result.items.count == 1 })
        for index in 0..<4 {
            #expect(try await S20a.head(c.store, targets[index]).hundredths == S20a.testAutoHundredths(targets[index]))
        }
        #expect(try await S20a.head(c.store, targets[4]).hundredths == 0, "a photo the job did not reach is untouched")
        let items = try await c.store.batchItems(batch.batchID)
        #expect(items.count == 4 && items.map(\.itemIndex) == [0, 1, 2, 3])
        // A chunk out of the batch's range is refused.
        let outside = try await S20a.chunk(c.store, batch, [targets[5]], chunkIndex: 6, firstIndex: 5)
        #expect(await caughtPhotoErrorAsync { _ = try await c.store.commitDevelopChunk(outside, plans: [DevelopTargetPlan(itemIndex: 5, outcome: .unchanged)]) }?.code
            == .invalidInput)
        // The rating batch is on top of the Library list; the partial Auto batch is under it.
        var state = try await c.store.libraryUndoState()
        #expect(state.undo?.kind == BatchKindName.metadataSet)
        _ = try await c.store.commitBatchMoveChunk(try await S05a.moveChunk(c.store, .undo))
        state = try await c.store.libraryUndoState()
        #expect(state.undo?.batchID == batch.batchID && state.undo?.menuLabel == "Auto Tone (each of 6 Photos; applied to 4)")
        let undo = try await c.store.commitBatchMoveChunk(try await S05a.moveChunk(c.store, .undo))
        #expect(undo.result.items.count == 4)
        for index in 0..<4 { #expect(try await S20a.head(c.store, targets[index]).hundredths == 0) }
        try await Self.expectVerified(c)
    }
}
