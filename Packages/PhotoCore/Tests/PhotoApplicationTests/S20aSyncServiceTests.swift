import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoApplication

/// The main-actor develop-batch path (S20 brief sections 2.2–2.5, 7.1; ADR-051 item 1) against
/// the in-memory store: Paste / Sync / Reset as one batch with explicit per-item outcomes, the
/// chunked committer with exact progress, Pause and Cancel, failures (Retry, Discard), Library
/// undo/redo of a recipe batch with conflicts, and the per-photo Auto Tone job against a test
/// provider. The real store is S20aDevelopBatchStoreTests.
@Suite("S20a develop batches: sync, paste, reset, chunks, edits between chunks, cancel, pause, failures, Library undo, Auto Tone job", .serialized)
struct S20aSyncServiceTests {
    static let asset = S05EditServiceTests.asset

    @MainActor
    static func service(_ store: FakeEditStore, pins: FakePinResolver? = FakePinResolver(version: "10")) -> DurableEditController {
        let service = DurableEditController(services: DurableEditController.Services(
            codec: S20aCodec(), digester: FakeDigester(), osRawIdentity: { "26A434" }
        ))
        service.pinResolver = pins
        service.catalogChanged(store: store, writable: true, batchStore: store)
        return service
    }

    @MainActor
    static func photos(_ store: FakeEditStore, _ count: Int) -> [VariantID] {
        (0..<count).map { _ in
            let variant = VariantID()
            store.addVariant(variant, asset: asset, recipe: S05EditServiceTests.baselineBytes())
            return variant
        }
    }

    /// Develop's record of a photo's persisted head.
    static func record(_ store: FakeEditStore, _ variant: VariantID) -> DevelopSourceRecord {
        let (head, generation) = store.head(variant)!
        let bytes = store.recipe(head)!
        return DevelopSourceRecord(
            variantID: variant, assetID: asset, sourceHash: nil, rootID: SourceRootID(), relativePath: "a.CR3", orientation: 1,
            declaredWidth: 10, declaredHeight: 10, verifiedSize: 1, verifiedModificationNanoseconds: nil, availability: .available,
            headRevisionID: head, headRecipe: bytes, headRecipeHash: FakeDigester.digest(bytes), make: nil, model: nil,
            generation: try! VariantGeneration(generation), recipe: try? S20aCodec().decode(bytes, ownerAssetID: asset, context: .read),
            metadata: store.metadata(variant) ?? .unmarked
        )
    }

    /// An Exposure edit through the durable path (pins decoder "9"), acknowledged.
    @MainActor
    static func edit(_ service: DurableEditController, _ store: FakeEditStore, _ variant: VariantID, _ hundredths: Int) async {
        service.prepare(record(store, variant))
        _ = service.submit(.setExposure(.clamping(hundredths: hundredths)), to: variant, gesture: S05EditServiceTests.gesture())
        _ = await S05EditServiceTests.waitUntil { service.pendingCount == 0 }
    }

    @MainActor
    static func source(_ service: DurableEditController, _ variant: VariantID) async throws -> SettingsSource {
        try await service.savedSettingsSource(for: variant, displayName: "IMG_0001.CR3").get()
    }

    @MainActor
    static func ready(_ store: FakeEditStore, pins: FakePinResolver? = FakePinResolver(version: "10")) async -> DurableEditController {
        let service = Self.service(store, pins: pins)
        _ = await S05EditServiceTests.waitUntil { service.isReady }
        return service
    }

    static func sync(_ source: SettingsSource, _ targets: [VariantID]) -> DevelopBatchRequest {
        DevelopBatchRequest(kind: .sync, items: [.exposure], source: .revision(source), targets: targets, scope: .selection)
    }

    // MARK: Sync

    @MainActor
    @Test("A sync is one batch: the checked row on every target, unchanged targets create nothing, ratings and pins are the destination's own")
    func syncAppliesCheckedRows() async throws {
        let store = FakeEditStore()
        let photos = Self.photos(store, 5)
        let service = await Self.ready(store)
        await Self.edit(service, store, photos[0], 70)
        await Self.edit(service, store, photos[1], 70)
        await Self.edit(service, store, photos[2], -30)
        _ = service.setMetadata(.rating(try Rating(3)), on: [photos[2]], scope: .selection)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        let source = try await Self.source(service, photos[0])
        #expect(source.recipe.exposure.hundredths == 70 && source.revisionID == store.head(photos[0])?.0)
        let targets = Array(photos[1...])
        let revisionsBefore = targets.map { store.revisionCount($0) }

        store.closeGate()
        let ticket = try #require(service.submitDevelopBatch(Self.sync(source, targets)).ticket)
        #expect(ticket.label == "Sync Settings (4 Photos)" && ticket.targetCount == 4)
        #expect(service.developProgress?.total == 4 && service.isDevelopBatchRunning)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 1 }, "the chunk in flight is one pending command")
        #expect(service.saveState == .saving(pending: 1, waitingForDisk: false))
        #expect(service.libraryUndoStep() == HistoryMenuStep(enabled: false, title: "Undo (Sync is still running)"),
                "Library undo waits while the batch is still adding items, and says for what")
        #expect(service.unsavedVariants().isSuperset(of: targets), "a develop chunk changes recipes: its targets are not exportable until Saved")
        #expect(service.isMetadataPending(targets[0]))
        store.openGate()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && service.developReport != nil })

        guard case .savedBatch(_, let batch, let items) = service.saveState else {
            Issue.record("not saved: \(service.saveState)")
            return
        }
        #expect(batch == ticket.batchID && items == 3, "three photos changed; one already had the value")
        #expect(targets.map { store.exposure($0) } == [70, 70, 70, 70])
        #expect(store.revisionCount(targets[0]) == revisionsBefore[0], "unchanged: no revision")
        #expect(zip(targets.dropFirst(), revisionsBefore.dropFirst()).allSatisfy { store.revisionCount($0) == $1 + 1 }, "one history step per changed photo")
        #expect(targets.dropFirst().allSatisfy { store.headLabel($0) == "Sync Settings (batch of 4)" })
        #expect(store.metadata(photos[2])?.rating.stars == 3, "the sync never touches a rating (V109)")
        #expect(S20aCodec.isPinned(store.headRecipe(photos[2])!) == "9", "an edited destination keeps its own decoder pin")
        #expect(S20aCodec.isPinned(store.headRecipe(photos[3])!) == "10" && S20aCodec.isPinned(store.headRecipe(photos[4])!) == "10",
                "a baseline destination pins the decoder its own inspection resolves, not the source's")
        #expect(store.exposure(photos[0]) == 70 && store.head(photos[0])?.0 == source.revisionID, "the source is not a target")
        let header = try #require(store.header(of: batch))
        #expect(header.kind == "develop.sync" && header.field == "settings" && header.role == .apply && header.targetCount == 4)
        let value = try CanonicalJSON.decode(DevelopBatchValue.self, from: Data(header.value.utf8))
        #expect(value.items == [.exposure] && value.source.kind == "revision" && value.source.revision == source.revisionID
            && value.source.variant == photos[0] && value.source.recipeHash == source.recipeHash)
        #expect(store.items(of: batch).map(\.status) == [.unchanged, .applied, .applied, .applied])
        let report = try #require(service.developReport)
        #expect(report.summary == "Sync finished: 3 applied, 1 unchanged" && !report.needsAttention && report.rows.isEmpty)
        #expect(report.accessibilityValue == "applied=3 unchanged=1 skipped=0 conflicts=0 notRun=0 total=4 cancelled=0")
        #expect(service.developProgress == nil && service.unsavedVariants().isEmpty)
        #expect(await S05EditServiceTests.waitUntil { service.libraryUndo.undo?.batchID == batch })
        #expect(store.libraryLists.undo.last == batch)
    }

    @MainActor
    @Test("Chunks of the injected size are separate commands in order with exact progress; each saved chunk is announced; the report covers the batch")
    func chunksAndProgress() async throws {
        let store = FakeEditStore()
        let photos = Self.photos(store, 11)
        let service = await Self.ready(store)
        service.batchChunkSize = 4
        await Self.edit(service, store, photos[0], 25)
        let source = try await Self.source(service, photos[0])
        let targets = Array(photos[1...])
        let progress = S05aBatchServiceTests.Box<[(chunk: Int, counts: [String: Int])]>([])
        let finished = S05aBatchServiceTests.Box<[String: Int]>([:])
        let changed = S05aBatchServiceTests.Box<[Set<VariantID>]>([])
        service.onEvent = { event in
            switch event {
            case .developChunkCommitted(_, _, let chunk, _, let counts, _): progress.value.append((chunk, counts))
            case .developBatchFinished(_, _, _, let counts, _, _): finished.value = counts
            default: break
            }
        }
        service.onRecipesAcknowledged = { variants, hashes in
            changed.value.append(variants)
            #expect(Set(hashes.keys) == variants)
        }
        let commandsBefore = store.batchCommandCount
        let ticket = try #require(service.submitDevelopBatch(Self.sync(source, targets)).ticket)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && service.developReport != nil })
        #expect(store.batchCommandCount == commandsBefore + 3, "10 targets in chunks of 4: three commands")
        #expect(progress.value.map(\.chunk) == [0, 1, 2])
        #expect(progress.value.map { $0.counts["applied"] ?? 0 } == [4, 4, 2], "progress is the committed items, chunk by chunk")
        #expect(finished.value == ["applied": 10])
        #expect(changed.value == [Set(targets[0..<4]), Set(targets[4..<8]), Set(targets[8...])], "each saved chunk announces its photos")
        #expect(targets.allSatisfy { store.exposure($0) == 25 })
        #expect(store.libraryLists.undo.count == 1, "one batch, one Library undo entry")
        #expect(store.items(of: ticket.batchID).map(\.itemIndex) == Array(0..<10) && store.header(of: ticket.batchID)?.chunkCount == 3)
        // Saved names the last chunk; the report counts the whole batch.
        if case .savedBatch(_, let batch, let items) = service.saveState { #expect(items == 2 && batch == ticket.batchID) } else { Issue.record("\(service.saveState)") }
        #expect(service.developReport?.accessibilityValue == "applied=10 unchanged=0 skipped=0 conflicts=0 notRun=0 total=10 cancelled=0")
        #expect(!service.isDevelopBatchRunning && service.streamedBatch == nil)
    }

    @MainActor
    @Test("Explicit outcomes: a newer build's recipe and an unresolvable decoder are skipped with reasons; those photos keep their previous edit")
    func explicitOutcomes() async throws {
        let store = FakeEditStore()
        let photos = Self.photos(store, 4)
        let pins = FakePinResolver(version: "10", unresolved: [photos[2]])
        let service = await Self.ready(store, pins: pins)
        await Self.edit(service, store, photos[0], 70)
        let newer = S20aCodec.newerRecipe(asset: Self.asset)
        let newerHead = store.forceHead(photos[1], recipe: newer)
        let source = try await Self.source(service, photos[0])
        let ticket = try #require(service.submitDevelopBatch(Self.sync(source, Array(photos[1...]))).ticket)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && service.developReport != nil })
        #expect(store.head(photos[1])?.0 == newerHead && store.headRecipe(photos[1]) == newer, "an unknown operation is never erased or rewritten")
        #expect(store.exposure(photos[2]) == 0 && store.revisionCount(photos[2]) == 1, "no pin, no change")
        #expect(store.exposure(photos[3]) == 70)
        let recorded = store.allRecordedItems.filter { item in store.items(of: ticket.batchID).contains { $0.variantID == item.variantID } }
        #expect(recorded.map(\.status) == [.skipped, .skipped, .applied])
        #expect(recorded.map(\.reason) == ["destinationNeedsNewerBuild", "decoderUnresolved", nil])
        #expect(recorded[2].recipeHash == FakeDigester.digest(store.headRecipe(photos[3])!))
        let report = try #require(service.developReport)
        #expect(report.summary == "Sync finished: 1 applied, 2 skipped" && report.needsAttention)
        #expect(report.rows.map(\.variantID) == [photos[1], photos[2]])
        #expect(report.rows.map(\.reasonText) == ["its settings need a newer TruongRoom", "the original is unavailable, so its RAW decoder cannot be recorded"])
        #expect(report.reasonCounts.map(\.reason).sorted() == ["decoderUnresolved", "destinationNeedsNewerBuild"])
        #expect(report.csv.hasPrefix("index,photo,outcome,reason\n0,\(photos[1]),skipped,"))
        #expect(pins.requests.contains(photos[2]) && pins.requests.contains(photos[3]) && !pins.requests.contains(photos[1]),
                "a photo that is skipped before the merge is never inspected")
        if case .savedBatch(_, _, let items) = service.saveState { #expect(items == 1) } else { Issue.record("\(service.saveState)") }
    }

    @MainActor
    @Test("A source a newer build wrote cannot be copied; the planner reports unreadable recipes as skips")
    func plannerEdges() async throws {
        let store = FakeEditStore()
        let photos = Self.photos(store, 2)
        let service = await Self.ready(store)
        store.forceHead(photos[0], recipe: S20aCodec.newerRecipe(asset: Self.asset))
        let unreadable = await service.savedSettingsSource(for: photos[0], displayName: nil)
        guard case .failure(let error) = unreadable else {
            Issue.record("a newer recipe was accepted as a source")
            return
        }
        #expect(error.code == .unsupportedOperation)
        // The planner on damaged bytes and on a missing baseline.
        let head = try #require(try await store.developHeads(for: [photos[1]]).first)
        let damaged = DevelopHead(variantID: head.variantID, assetID: head.assetID, head: head.head, generation: head.generation,
                                  recipe: Data("{".utf8), recipeHash: head.recipeHash, baselineRevision: nil, baselineRecipe: nil)
        let frozen = SettingsSource(variantID: photos[0], revisionID: RevisionID(), recipeHash: head.recipeHash,
                                    recipe: DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: Self.asset), exposure: .clamping(hundredths: 10)),
                                    displayName: nil)
        func plan(_ head: DevelopHead, _ source: DevelopBatchSource, items: Set<SettingsItemID> = [.exposure]) async -> DevelopTargetPlan {
            await SettingsChunkPlanner.plan(itemIndex: 7, head: head, source: source, items: items, registry: .current, codec: S20aCodec(),
                                            digester: FakeDigester(), pins: FakePinResolver())
        }
        #expect(await plan(damaged, .revision(frozen)) == DevelopTargetPlan(itemIndex: 7, outcome: .skip(reason: "destinationUnreadable")))
        let noBaseline = DevelopHead(variantID: head.variantID, assetID: head.assetID, head: head.head, generation: head.generation,
                                     recipe: head.recipe, recipeHash: head.recipeHash, baselineRevision: nil, baselineRecipe: nil)
        #expect(await plan(noBaseline, .baseline) == DevelopTargetPlan(itemIndex: 7, outcome: .skip(reason: "noBaseline")))
        #expect(await plan(head, .baseline) == DevelopTargetPlan(itemIndex: 7, outcome: .unchanged), "a baseline photo reset to its baseline")
        let unknownRow = await plan(head, .revision(frozen), items: [.exposure, SettingsItemID("toneCurve.parametric")])
        guard case .apply(let bytes, let hash) = unknownRow.outcome else {
            Issue.record("\(unknownRow)")
            return
        }
        #expect(S20aCodec.hundredths(bytes) == 10 && hash == FakeDigester.digest(bytes) && S20aCodec.isPinned(bytes) == "9")
        #expect(unknownRow.notes == ["toneCurve.parametric:unknownItem"], "a row this build does not know is reported with the item")
        #expect(await plan(head, .revision(frozen), items: [SettingsItemID("toneCurve.parametric")])
            == DevelopTargetPlan(itemIndex: 7, outcome: .skip(reason: "notApplicable")))
    }

    // MARK: Paste and Reset

    @MainActor
    @Test("Paste on one photo is a batch of one with the label Paste Settings; Develop ⌘Z of that photo undoes it; Library ⌘Z skips it afterwards")
    func pasteOnActive() async throws {
        let store = FakeEditStore()
        let photos = Self.photos(store, 2)
        let service = await Self.ready(store)
        await Self.edit(service, store, photos[0], 45)
        let clipboard = SettingsClipboard(source: try await Self.source(service, photos[0]), items: [.exposure])
        service.prepare(Self.record(store, photos[1]))
        let shown = S05aBatchServiceTests.Box<[Int]>([])
        service.onPredictedHeadChanged = { variant, recipe in if variant == photos[1] { shown.value.append(recipe.exposure.hundredths) } }
        let request = DevelopBatchRequest(kind: .paste, items: clipboard.items, source: .revision(clipboard.source), targets: [photos[1]], scope: .active)
        let ticket = try #require(service.submitDevelopBatch(request).ticket)
        #expect(ticket.label == "Paste Settings (1 Photo)")
        #expect(await S05EditServiceTests.waitUntil { !service.isDevelopBatchRunning && service.pendingCount == 0 && shown.value == [45] }, "the active photo shows the pasted settings once Saved: \(shown.value)")
        #expect(store.exposure(photos[1]) == 45 && store.headLabel(photos[1]) == "Paste Settings")
        #expect(service.predictedRecipe(for: photos[1])?.exposure.hundredths == 45, "the next edit of this photo starts from the pasted settings")
        #expect(await S05EditServiceTests.waitUntil { service.undoStep(for: photos[1]).title == "Undo Paste Settings" })
        service.undo(photos[1])
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && store.exposure(photos[1]) == 0 })
        service.undoLibraryBatch()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && service.batchNotice != nil })
        #expect(service.batchNotice == "Undo: nothing to change; the photos already show it")
        #expect(store.exposure(photos[1]) == 0)
    }

    @MainActor
    @Test("History ▸ Copy Step Settings: any step of the photo is a frozen source; a revision of another photo is refused")
    func stepSource() async throws {
        let store = FakeEditStore()
        let photos = Self.photos(store, 2)
        let service = await Self.ready(store)
        await Self.edit(service, store, photos[0], 30)
        let step = try #require(store.head(photos[0])).0
        await Self.edit(service, store, photos[0], 90)
        let source = try await service.settingsSource(for: photos[0], revision: step, displayName: "IMG_0001.CR3").get()
        #expect(source.recipe.exposure.hundredths == 30 && source.revisionID == step && source.variantID == photos[0])
        #expect(source.recipeHash == FakeDigester.digest(try #require(store.recipe(step))))
        let foreign = await service.settingsSource(for: photos[1], revision: step, displayName: nil)
        guard case .failure(let error) = foreign else {
            Issue.record("a revision of another photo was accepted")
            return
        }
        #expect(error.code == .invalidInput)
        // Pasting the step assigns the step's value, not the source photo's current one.
        let request = DevelopBatchRequest(kind: .paste, items: [.exposure], source: .revision(source), targets: [photos[1]], scope: .active)
        _ = try #require(service.submitDevelopBatch(request).ticket)
        #expect(await S05EditServiceTests.waitUntil { !service.isDevelopBatchRunning && service.pendingCount == 0 })
        #expect(store.exposure(photos[1]) == 30)
    }

    @MainActor
    @Test("Reset returns the checked rows to each photo's own import baseline and keeps its decoder pin; a baseline photo is unchanged")
    func reset() async throws {
        let store = FakeEditStore()
        let photos = Self.photos(store, 3)
        let service = await Self.ready(store)
        await Self.edit(service, store, photos[0], 50)
        await Self.edit(service, store, photos[1], -120)
        let request = DevelopBatchRequest(kind: .reset, items: service.settingsRegistry.allItemIDs, source: .baseline, targets: photos, scope: .selection)
        let ticket = try #require(service.submitDevelopBatch(request).ticket)
        #expect(ticket.label == "Reset (3 Photos)")
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && service.developReport != nil })
        #expect(photos.map { store.exposure($0) } == [0, 0, 0])
        #expect(S20aCodec.isPinned(store.headRecipe(photos[0])!) == "9", "a reset is an edit revision: the photo's pin stays")
        #expect(store.headLabel(photos[0]) == "Reset" && store.revisionCount(photos[2]) == 1)
        #expect(store.items(of: ticket.batchID).map(\.status) == [.applied, .applied, .unchanged])
        let value = try CanonicalJSON.decode(DevelopBatchValue.self, from: Data(try #require(store.header(of: ticket.batchID)).value.utf8))
        #expect(value.source.kind == "baseline" && value.source.revision == nil)
        // Library ⌘Z brings both edits back.
        service.undoLibraryBatch()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && store.exposure(photos[0]) == 50 })
        #expect(store.exposure(photos[1]) == -120)
    }

    @MainActor
    @Test("Refusals: read-only, no rows, no targets, a running batch; each says why and changes nothing")
    func refusals() async throws {
        let store = FakeEditStore()
        let photos = Self.photos(store, 3)
        let readOnly = DurableEditController(services: .init(codec: S20aCodec(), digester: FakeDigester()))
        readOnly.catalogChanged(store: store, writable: false, batchStore: store)
        #expect(readOnly.developBlockedReason == "This catalog is open read-only")
        let service = await Self.ready(store)
        await Self.edit(service, store, photos[0], 10)
        let source = try await Self.source(service, photos[0])
        #expect(readOnly.submitDevelopBatch(Self.sync(source, [photos[1]])) == .refused(reason: "notWritable"))
        #expect(service.submitDevelopBatch(Self.sync(source, [])) == .refused(reason: "noTargets"))
        let none = DevelopBatchRequest(kind: .sync, items: [], source: .revision(source), targets: [photos[1]], scope: .selection)
        #expect(service.submitDevelopBatch(none) == .refused(reason: "noSettings"))
        store.closeGate()
        #expect(service.submitDevelopBatch(Self.sync(source, [photos[1]])).ticket != nil)
        #expect(service.developBlockedReason == "Sync is still running" && service.isDevelopBatchRunning)
        #expect(service.submitDevelopBatch(Self.sync(source, [photos[2]])) == .refused(reason: "batchRunning"))
        store.openGate()
        #expect(await S05EditServiceTests.waitUntil { !service.isDevelopBatchRunning && service.pendingCount == 0 })
        #expect(store.exposure(photos[1]) == 10 && store.exposure(photos[2]) == 0, "the first request ran; the refused one changed nothing")
    }

    // MARK: Cancel, pause, order

    @MainActor
    @Test("Cancel between chunks: saved chunks stay, the remaining photos are recorded as skipped (cancelled) and are not changed; Library ⌘Z reverts the saved ones")
    func cancelBetweenChunks() async throws {
        let store = FakeEditStore()
        let photos = Self.photos(store, 7)
        let pins = FakePinResolver(version: "10")
        let service = await Self.ready(store, pins: pins)
        service.batchChunkSize = 2
        await Self.edit(service, store, photos[0], 60)
        let source = try await Self.source(service, photos[0])
        let targets = Array(photos[1...])
        store.closeGate()
        let ticket = try #require(service.submitDevelopBatch(Self.sync(source, targets)).ticket)
        // The first chunk is computed (both of its photos were inspected) and waits at the store's
        // gate, not yet committed: cancel now.
        #expect(await S05EditServiceTests.waitUntil { service.developProgress?.phase == .running && pins.requests.count == 4 },
                "inspected once before the chunk was queued and once when it was computed: \(pins.requests.count)")
        try await Task.sleep(for: .milliseconds(50))
        service.cancelDevelopBatch()
        #expect(service.developProgress?.phase == .cancelling)
        try await Task.sleep(for: .milliseconds(50))
        store.openGate()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && service.developReport != nil })
        #expect(targets.map { store.exposure($0) } == [60, 60, 0, 0, 0, 0], "the chunk already in flight is saved; nothing after it is changed")
        let items = store.items(of: ticket.batchID)
        #expect(items.map(\.status) == [.applied, .applied, .skipped, .skipped, .skipped, .skipped], "every frozen target has an item")
        #expect(store.allRecordedItems.filter { $0.status == .skipped }.allSatisfy { $0.reason == "cancelled" })
        let report = try #require(service.developReport)
        #expect(report.cancelled && report.summary == "Sync cancelled: 2 applied, 4 skipped")
        #expect(report.accessibilityValue == "applied=2 unchanged=0 skipped=4 conflicts=0 notRun=0 total=6 cancelled=1")
        service.undoLibraryBatch()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && store.exposure(targets[0]) == 0 })
        #expect(store.exposure(targets[1]) == 0)
    }

    @MainActor
    @Test("An edit of another photo while a batch runs is saved between two chunks, long before the batch ends")
    func editOfAnotherPhotoIsSavedBetweenChunks() async throws {
        let store = FakeEditStore()
        let photos = Self.photos(store, 8)
        let pins = FakePinResolver(version: "10")
        let service = await Self.ready(store, pins: pins)
        service.batchChunkSize = 2
        await Self.edit(service, store, photos[0], 60)
        let source = try await Self.source(service, photos[0])
        let targets = Array(photos[1...6])
        let other = photos[7]
        service.prepare(Self.record(store, other))
        store.closeGate()
        let ticket = try #require(service.submitDevelopBatch(Self.sync(source, targets)).ticket)
        // The first chunk is computed and waits at the store's gate; the user edits another photo.
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 1 && pins.requests.count == 4 })
        let edit = service.submit(.setExposure(.clamping(hundredths: -40)), to: other, gesture: S05EditServiceTests.gesture())
        #expect(edit != nil && service.pendingCount == 2, "the edit is accepted while the batch runs")
        store.openGate()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && service.developReport != nil })
        #expect(store.exposure(other) == -40 && targets.allSatisfy { store.exposure($0) == 60 })
        let chunks = store.chunkSequences(of: ticket.batchID)
        let edited = try #require(store.headSequence(other))
        #expect(chunks.count == 3)
        #expect(chunks[0] < edited && edited < chunks[1], "the edit was saved right after the chunk in flight, before the next chunk: \(edited) in \(chunks)")
        #expect(service.developReport?.summary == "Sync finished: 6 applied")
    }

    @MainActor
    @Test("While a batch is paused nothing of it is queued: edits are saved at once; a target edited meanwhile is kept (conflict), a target rated meanwhile keeps its rating and gets the settings")
    func editsDuringAPausedBatch() async throws {
        let store = FakeEditStore()
        let photos = Self.photos(store, 8)
        let pins = FakePinResolver(version: "10")
        let service = await Self.ready(store, pins: pins)
        service.batchChunkSize = 2
        await Self.edit(service, store, photos[0], 60)
        let source = try await Self.source(service, photos[0])
        let targets = Array(photos[1...6])
        let other = photos[7]
        service.prepare(Self.record(store, other))
        service.prepare(Self.record(store, targets[3]))
        store.closeGate()
        let ticket = try #require(service.submitDevelopBatch(Self.sync(source, targets)).ticket)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 1 && pins.requests.count == 4 })
        service.pauseDevelopBatch()
        #expect(service.developProgress?.phase == .paused && service.developProgress?.text == "Paused: Syncing 0 of 6")
        store.openGate()
        #expect(await S05EditServiceTests.waitUntil { service.developProgress?.done == 2 && service.pendingCount == 0 }, "the chunk in flight is saved")
        try await Task.sleep(for: .milliseconds(100))
        #expect(service.developProgress?.done == 2 && service.pendingCount == 0 && store.exposure(targets[2]) == 0, "paused: nothing more is queued")
        #expect(service.saveState.isSaved, "Saved stays prompt while a batch is paused: \(service.saveState)")

        // 1. An edit of a photo outside the batch: saved at once.
        _ = try #require(service.submit(.setExposure(.clamping(hundredths: -40)), to: other, gesture: S05EditServiceTests.gesture()))
        #expect(await S05EditServiceTests.waitUntil(2) { service.pendingCount == 0 && store.exposure(other) == -40 }, "saved while the batch is paused")
        guard case .saved = service.saveState else {
            Issue.record("Saved names the edit's revision: \(service.saveState)")
            return
        }
        // 2. An edit of a target the batch has not reached: saved at once.
        _ = try #require(service.submit(.setExposure(.clamping(hundredths: -10)), to: targets[3], gesture: S05EditServiceTests.gesture()))
        #expect(await S05EditServiceTests.waitUntil(2) { service.pendingCount == 0 && store.exposure(targets[3]) == -10 })
        // 3. A rating of another target the batch has not reached: saved at once.
        _ = service.setMetadata(.rating(try Rating(4)), on: [targets[4]], scope: .selection)
        #expect(await S05EditServiceTests.waitUntil(2) { service.pendingCount == 0 && store.metadata(targets[4])?.rating.stars == 4 })
        #expect(service.developProgress?.phase == .paused && service.developProgress?.done == 2, "the batch is still paused")

        service.resumeDevelopBatch()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && service.developReport != nil })
        #expect(store.exposure(targets[3]) == -10, "the later edit is kept, never overwritten")
        #expect(store.revisionCount(targets[3]) == 2, "baseline and the edit: no sync step on a photo whose settings changed since")
        #expect(store.exposure(targets[4]) == 60 && store.metadata(targets[4])?.rating.stars == 4, "rated since: the settings are applied on the new head and the rating stays")
        #expect(store.revisionCount(targets[4]) == 3, "baseline, the rating, then the sync step")
        #expect([0, 1, 2, 5].allSatisfy { store.exposure(targets[$0]) == 60 })
        let items = store.items(of: ticket.batchID)
        #expect(items.map(\.status) == [.applied, .applied, .applied, .conflict, .applied, .applied])
        #expect(store.allRecordedItems.first { $0.variantID == targets[3] && $0.status == .conflict }?.reason == "changedSince")
        let report = try #require(service.developReport)
        #expect(report.summary == "Sync finished: 5 applied, 1 changed since; kept" && report.rows.map(\.variantID) == [targets[3]])
        // Library ⌘Z. The newest entry is the rating made while the batch was paused; the sync
        // step now sits on top of it, so that photo is kept and reported (ADR-041 per-item check).
        #expect(service.libraryUndo.undo?.batchID != ticket.batchID)
        service.undoLibraryBatch()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && service.libraryUndo.redo != nil })
        #expect(service.batchNotice == "Undo: 1 photo changed since; kept")
        #expect(store.metadata(targets[4])?.rating.stars == 4 && store.exposure(targets[4]) == 60)
        // The next ⌘Z is the sync: the five are reverted (to the rated head where there is one);
        // the photo the batch kept is not touched.
        #expect(service.libraryUndo.undo?.batchID == ticket.batchID)
        service.undoLibraryBatch()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && store.exposure(targets[0]) == 0 })
        #expect(store.exposure(targets[3]) == -10 && store.exposure(targets[4]) == 0 && store.exposure(targets[5]) == 0)
        #expect(store.metadata(targets[4])?.rating.stars == 4, "the undo returns to the rated head")
    }

    @MainActor
    @Test("One batch at a time: a second request while one runs or is paused is refused as batchRunning; the planner's changed-since rule")
    func oneBatchAtATimeAndTheChangedSinceRule() async throws {
        let store = FakeEditStore()
        let photos = Self.photos(store, 4)
        let service = await Self.ready(store)
        await Self.edit(service, store, photos[0], 60)
        let source = try await Self.source(service, photos[0])
        // The rule on its own: a head that moved with the same recipe is not a change; another recipe is.
        let issued = try #require(store.head(photos[1])).0
        _ = service.setMetadata(.rating(try Rating(2)), on: [photos[1]], scope: .selection)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        let planner = SettingsChunkPlanner(store: store, codec: S20aCodec(), digester: FakeDigester(), pins: FakePinResolver(), source: .revision(source),
                                           items: [.exposure], frozen: [photos[1]: issued, photos[2]: try #require(store.head(photos[2])).0], revisions: store)
        let rated = try #require(try await store.developHeads(for: [photos[1]]).first)
        #expect(try await planner.settingsChangedSinceIssued(rated) == false, "a rating step copies the recipe")
        await Self.edit(service, store, photos[1], 15)
        let edited = try #require(try await store.developHeads(for: [photos[1]]).first)
        #expect(try await planner.settingsChangedSinceIssued(edited), "an edit changes the settings")
        let untouched = try #require(try await store.developHeads(for: [photos[2]]).first)
        #expect(try await planner.settingsChangedSinceIssued(untouched) == false)
        // A paused batch still counts as running.
        store.closeGate()
        _ = try #require(service.submitDevelopBatch(Self.sync(source, [photos[2]])).ticket)
        #expect(await S05EditServiceTests.waitUntil { service.developProgress?.phase == .running })
        service.pauseDevelopBatch()
        #expect(service.developProgress?.phase == .paused)
        #expect(service.isDevelopBatchRunning && service.developBlockedReason == "Sync is still running")
        #expect(service.submitDevelopBatch(Self.sync(source, [photos[3]])) == .refused(reason: "batchRunning"))
        store.openGate()
        service.resumeDevelopBatch()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && !service.isDevelopBatchRunning })
        #expect(store.exposure(photos[3]) == 0, "the refused request changed nothing")
        #expect(await service.interruptedDevelopBatch() == nil, "the newest batch reached every target: nothing was interrupted")
        // Stopping for a closing catalog: no report, nothing more is queued.
        service.batchChunkSize = 1
        store.closeGate()
        let last = try #require(service.submitDevelopBatch(Self.sync(source, [photos[3], photos[1]])).ticket)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 1 })
        service.stopDevelopBatchForClose()
        store.openGate()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && !service.isDevelopBatchRunning })
        #expect(store.exposure(photos[3]) == 60 && store.exposure(photos[1]) == 15, "the chunk in flight is saved; the next one is not started")
        #expect(service.developReport?.batchID != last.batchID, "no report now: the next open of the catalog says how far it got")
        // The next open reads it from the catalog (the newest develop batch has fewer items than targets).
        let interrupted = try #require(await service.interruptedDevelopBatch())
        #expect(interrupted == InterruptedDevelopBatch(batchID: last.batchID, label: last.label, total: 2, applied: 1))
        #expect(interrupted.notice == "Sync Settings (2 Photos): applied to 1 of 2; interrupted by a catalog close, quit or crash; not resumed")
    }

    // MARK: Failures

    @MainActor
    @Test("A chunk fails: the queue halts with the batch at its head; Retry finishes it without applying a chunk twice")
    func failureAndRetry() async throws {
        let store = FakeEditStore()
        let photos = Self.photos(store, 7)
        let pins = FakePinResolver(version: "10")
        let service = await Self.ready(store, pins: pins)
        service.batchChunkSize = 2
        await Self.edit(service, store, photos[0], 60)
        let source = try await Self.source(service, photos[0])
        let targets = Array(photos[1...])
        let commandsBefore = store.batchCommandCount
        // The first chunk passes; while the second is computed the disk "fills up" once.
        pins.onFirstRequest(for: targets[2]) { store.withLock { store.failures = [(PhotoError(.diskFull, safeDiagnostic: "injected ENOSPC"), 1)] } }
        _ = try #require(service.submitDevelopBatch(Self.sync(source, targets)).ticket)
        #expect(await S05EditServiceTests.waitUntil { service.failure != nil })
        let failure = try #require(service.failure)
        #expect(failure.code == .diskFull && failure.canRetry)
        #expect(failure.message == "Couldn't save the settings change: the disk is full. Free some space, then choose Retry.")
        #expect(service.saveState == .failed(code: .diskFull, pending: 1))
        #expect(targets.map { store.exposure($0) } == [60, 60, 0, 0, 0, 0], "the first chunk is saved; the failed chunk changed nothing")
        #expect(service.developProgress?.done == 2)
        let inspectedBeforeRetry = pins.requests.count
        service.retryFailed()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && service.developReport != nil })
        #expect(!pins.requests[inspectedBeforeRetry...].contains(targets[0]), "a chunk acknowledged before the failure is not computed again")
        #expect(targets.allSatisfy { store.exposure($0) == 60 })
        #expect(store.batchCommandCount == commandsBefore + 3, "three chunks, each recorded once")
        #expect(targets.allSatisfy { store.revisionCount($0) == 2 }, "no photo got two sync steps")
        #expect(service.developReport?.summary == "Sync finished: 6 applied")
    }

    @MainActor
    @Test("Discard after a failed chunk: saved chunks stay, the rest is dropped, the command chain is released and later edits work")
    func failureAndDiscard() async throws {
        let store = FakeEditStore()
        let photos = Self.photos(store, 5)
        let service = await Self.ready(store)
        service.batchChunkSize = 2
        await Self.edit(service, store, photos[0], 60)
        let source = try await Self.source(service, photos[0])
        let targets = Array(photos[1...])
        store.failures = [(PhotoError(.diskFull, safeDiagnostic: "injected ENOSPC"), 1)]
        _ = try #require(service.submitDevelopBatch(Self.sync(source, targets)).ticket)
        #expect(await S05EditServiceTests.waitUntil { service.failure != nil })
        #expect(targets.allSatisfy { store.exposure($0) == 0 }, "the first chunk failed: nothing is changed")
        await service.discardFailed(preserveRecovery: false)
        #expect(service.failure == nil && service.pendingCount == 0)
        #expect(await S05EditServiceTests.waitUntil { !service.isDevelopBatchRunning && service.developReport != nil }, "the batch stops where it is")
        #expect(service.developReport?.summary == "Sync stopped: 4 not run" && service.developReport?.stopped == true)
        // The chain is free again: an edit of a former target is saved.
        await Self.edit(service, store, targets[0], 15)
        #expect(store.exposure(targets[0]) == 15)
        #expect(store.libraryLists.undo.isEmpty, "a batch whose first chunk never committed is not on the Library list")
    }

    @MainActor
    @Test("A save failure of the user's own edit does not end a running batch: the batch waits, and goes on after Retry")
    func editFailureDoesNotEndTheBatch() async throws {
        let store = FakeEditStore()
        let photos = Self.photos(store, 6)
        let pins = FakePinResolver(version: "10")
        let service = await Self.ready(store, pins: pins)
        service.batchChunkSize = 2
        await Self.edit(service, store, photos[0], 60)
        let source = try await Self.source(service, photos[0])
        let targets = Array(photos[1...4])
        let other = photos[5]
        service.prepare(Self.record(store, other))
        store.closeGate()
        _ = try #require(service.submitDevelopBatch(Self.sync(source, targets)).ticket)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 1 && pins.requests.count == 4 })
        service.pauseDevelopBatch()
        store.openGate()
        #expect(await S05EditServiceTests.waitUntil { service.developProgress?.done == 2 && service.pendingCount == 0 })
        store.withLock { store.failures = [(PhotoError(.diskFull, safeDiagnostic: "injected ENOSPC"), 1)] }
        _ = try #require(service.submit(.setExposure(.clamping(hundredths: -40)), to: other, gesture: S05EditServiceTests.gesture()))
        #expect(await S05EditServiceTests.waitUntil { service.failure != nil })
        #expect(service.failure?.message == "Couldn't save your edit: the disk is full. Free some space, then choose Retry.")
        service.resumeDevelopBatch()
        try await Task.sleep(for: .milliseconds(100))
        #expect(service.developProgress?.done == 2 && store.exposure(targets[2]) == 0, "the batch waits while a save failure is outstanding")
        service.retryFailed()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && service.developReport != nil })
        #expect(store.exposure(other) == -40 && targets.allSatisfy { store.exposure($0) == 60 })
        #expect(service.developReport?.summary == "Sync finished: 4 applied")
    }

    // MARK: Library undo

    @MainActor
    @Test("Library ⌘Z of a sync reverts each photo, keeps one changed since (reported), and ⇧⌘Z reapplies; recipes are read again afterwards")
    func libraryUndoWithConflict() async throws {
        let store = FakeEditStore()
        let photos = Self.photos(store, 4)
        let service = await Self.ready(store)
        await Self.edit(service, store, photos[0], 70)
        let source = try await Self.source(service, photos[0])
        let targets = Array(photos[1...])
        _ = try #require(service.submitDevelopBatch(Self.sync(source, targets)).ticket)
        #expect(await S05EditServiceTests.waitUntil { !service.isDevelopBatchRunning && service.pendingCount == 0 && service.libraryUndo.undo != nil })
        // Photo 3 is edited afterwards in Develop.
        await Self.edit(service, store, targets[2], -100)
        #expect(store.exposure(targets[2]) == -100)
        let changed = S05aBatchServiceTests.Box<[Set<VariantID>]>([])
        service.onRecipesAcknowledged = { variants, _ in changed.value.append(variants) }
        #expect(service.libraryUndoStep() == HistoryMenuStep(enabled: true, title: "Undo Sync Settings (3 Photos)"))
        service.undoLibraryBatch()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && service.libraryUndo.redo != nil })
        #expect(store.exposure(targets[0]) == 0 && store.exposure(targets[1]) == 0, "reverted")
        #expect(store.exposure(targets[2]) == -100, "conflict: kept, never overwritten")
        #expect(service.batchNotice == "Undo: 1 photo changed since; kept")
        #expect(changed.value == [[targets[0], targets[1]]], "the reverted photos' thumbnails are stale")
        #expect(service.unsavedVariants().isEmpty)
        // The next edit of a reverted photo starts from its reverted settings.
        await Self.edit(service, store, targets[0], 5)
        #expect(store.exposure(targets[0]) == 5)
        service.redoLibraryBatch()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && service.libraryUndo.undo != nil })
        #expect(store.exposure(targets[1]) == 70, "reapplied")
        #expect(store.exposure(targets[0]) == 5, "edited since the undo: kept")
        #expect(service.batchNotice == "Redo: 2 photos changed since; kept")
    }

    // MARK: Auto Tone (each photo)

    @MainActor
    @Test("Auto Tone is unavailable without a provider and says why; with one, each photo gets its own analysis, never a copy")
    func autoToneEachPhoto() async throws {
        let store = FakeEditStore()
        let photos = Self.photos(store, 6)
        let service = await Self.ready(store)
        let job = AutoToneBatchJob(edits: service, codec: S20aCodec(), digester: FakeDigester())
        #expect(!job.hasProvider && job.unavailableReason == AutoToneBatchJob.noProviderReason)
        #expect(job.start(targets: photos, scope: .selection) == nil, "no working-looking command without a provider")
        let provider = FakeAutoProvider()
        for (index, photo) in photos.enumerated() { provider.values[photo] = 10 * (index + 1) }
        provider.values[photos[5]] = 0 // Auto finds nothing to change on this one
        job.register(provider)
        #expect(job.hasProvider && job.unavailableReason == nil)
        let events = S05aBatchServiceTests.Box<[String]>([])
        job.onEvent = { event in
            if case .item(_, let index, _, let status, _, _, _) = event { events.value.append("\(index):\(status)") }
            if case .finished(_, let total, let committed, let cancelled, _, _) = event { events.value.append("finished:\(committed)/\(total):\(cancelled)") }
        }
        let batch = try #require(job.start(targets: photos, scope: .selection))
        #expect(service.streamedBatch == batch && job.isRunning)
        #expect(service.libraryUndoStep().enabled == false, "Library ⌘Z waits while the batch is still adding items")
        #expect(await S05EditServiceTests.waitUntil { !job.isRunning && service.pendingCount == 0 })
        #expect(photos.map { store.exposure($0) } == [10, 20, 30, 40, 50, 0], "each photo's own Auto value")
        #expect(Set(photos.prefix(5).map { store.exposure($0) }).count == 5, "never a copy of the first photo's values")
        #expect(provider.requests == photos, "one analysis per photo, in the frozen order")
        #expect(photos.prefix(5).allSatisfy { store.headLabel($0) == "Auto Tone" })
        #expect(store.items(of: batch).map(\.status) == [.applied, .applied, .applied, .applied, .applied, .unchanged])
        let header = try #require(store.header(of: batch))
        #expect(header.kind == "develop.autoTone" && header.label == "Auto Tone (each of 6 Photos)" && header.chunkCount == 6 && header.targetCount == 6)
        let value = try CanonicalJSON.decode(DevelopBatchValue.self, from: Data(header.value.utf8))
        #expect(value.source.kind == "auto" && value.source.provider == "fake-auto/1" && value.items == [.exposure])
        #expect(events.value == ["0:applied", "1:applied", "2:applied", "3:applied", "4:applied", "5:unchanged", "finished:6/6:false"])
        #expect(service.streamedBatch == nil && job.progress == nil)
        #expect(service.developReport?.summary == "Auto Tone finished: 5 applied, 1 unchanged")
        #expect(store.libraryLists.undo == [batch], "one Library undo entry for the whole job")
        #expect(await S05EditServiceTests.waitUntil { service.libraryUndoStep().title == "Undo Auto Tone (each of 6 Photos)" })
        service.undoLibraryBatch()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && service.libraryUndo.redo != nil })
        #expect(photos.allSatisfy { store.exposure($0) == 0 })
    }

    @MainActor
    @Test("Auto Tone outcomes: an unavailable original and a failed analysis are skipped; a photo changed during its analysis is kept (conflict)")
    func autoToneOutcomes() async throws {
        let store = FakeEditStore()
        let photos = Self.photos(store, 4)
        let service = await Self.ready(store)
        let job = AutoToneBatchJob(edits: service, codec: S20aCodec(), digester: FakeDigester())
        let provider = FakeAutoProvider()
        provider.unavailable = [photos[0]]
        provider.failing = [photos[1]]
        for photo in photos { provider.values[photo] = 33 }
        // Photo 3 is changed by "the user" after its analysis and before its commit.
        provider.beforeReturn = { variant in
            if variant == photos[2] { store.forceHead(variant, recipe: try! RecipeEncoder.encode(
                DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: Self.asset), exposure: .clamping(hundredths: -77)))) }
        }
        job.register(provider)
        let batch = try #require(job.start(targets: photos, scope: .selection))
        #expect(await S05EditServiceTests.waitUntil { !job.isRunning && service.pendingCount == 0 })
        #expect(store.items(of: batch).map(\.status) == [.skipped, .skipped, .conflict, .applied])
        #expect(store.allRecordedItems.map(\.reason) == ["autoUnavailable", "autoUnavailable", "changedSince", nil])
        #expect(store.exposure(photos[2]) == -77, "changed during the analysis: kept, never overwritten")
        #expect(store.exposure(photos[3]) == 33 && store.exposure(photos[0]) == 0)
        let report = try #require(service.developReport)
        #expect(report.summary == "Auto Tone finished: 1 applied, 2 skipped, 1 changed since; kept" && report.rows.count == 3)
    }

    @MainActor
    @Test("Cancelling Auto Tone stops before the next photo; saved items stay as a partial batch that Library ⌘Z undoes")
    func autoToneCancel() async throws {
        let store = FakeEditStore()
        let photos = Self.photos(store, 12)
        let service = await Self.ready(store)
        let job = AutoToneBatchJob(edits: service, codec: S20aCodec(), digester: FakeDigester())
        let provider = FakeAutoProvider()
        provider.delay = .milliseconds(40)
        for (index, photo) in photos.enumerated() { provider.values[photo] = 5 * (index + 1) }
        job.register(provider)
        let batch = try #require(job.start(targets: photos, scope: .selection))
        #expect(await S05EditServiceTests.waitUntil { (job.progress?.done ?? 0) >= 3 })
        job.cancel()
        #expect(job.progress?.phase == .cancelling || !job.isRunning)
        #expect(await S05EditServiceTests.waitUntil { !job.isRunning && service.pendingCount == 0 })
        let committed = store.items(of: batch).count
        #expect(committed >= 3 && committed < 12, "committed \(committed)")
        #expect(photos.prefix(committed).enumerated().allSatisfy { store.exposure($0.element) == 5 * ($0.offset + 1) })
        #expect(photos.dropFirst(committed).allSatisfy { store.exposure($0) == 0 }, "photos after the cancel are not touched")
        let report = try #require(service.developReport)
        #expect(report.cancelled && report.notRun == 12 - committed && report.applied == committed)
        #expect(await S05EditServiceTests.waitUntil { service.libraryUndo.undo?.batchID == batch })
        #expect(service.libraryUndo.undo?.itemCount == committed && service.libraryUndo.undo?.targetCount == 12)
        #expect(service.libraryUndoStep().title == "Undo Auto Tone (each of 12 Photos; applied to \(committed))")
        service.undoLibraryBatch()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && service.libraryUndo.redo != nil })
        #expect(photos.allSatisfy { store.exposure($0) == 0 })
    }

    @MainActor
    @Test("Auto Tone stopped by a quit shows no report then and is not resumed; the catalog then says 'applied to N of M; interrupted …'")
    func autoToneStoppedForClose() async throws {
        let store = FakeEditStore()
        let photos = Self.photos(store, 12)
        let service = await Self.ready(store)
        let job = AutoToneBatchJob(edits: service, codec: S20aCodec(), digester: FakeDigester())
        let provider = FakeAutoProvider()
        provider.delay = .milliseconds(40)
        for (index, photo) in photos.enumerated() { provider.values[photo] = 5 * (index + 1) }
        job.register(provider)
        let batch = try #require(job.start(targets: photos, scope: .selection))
        #expect(await S05EditServiceTests.waitUntil { (job.progress?.done ?? 0) >= 3 })
        await job.stopForClose()
        #expect(!job.isRunning && service.streamedBatch == nil)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        let items = store.items(of: batch)
        #expect(items.count >= 3 && items.count < 12, "committed \(items.count)")
        #expect(service.developReport == nil, "no report at quit: the next open of the catalog says how far the job got")
        #expect(photos.dropFirst(items.count).allSatisfy { store.exposure($0) == 0 }, "photos after the stop are not touched")
        let applied = items.filter { $0.status == .applied }.count
        let interrupted = try #require(await service.interruptedDevelopBatch(), "read from the catalog: the newest batch has fewer items than targets")
        #expect(interrupted.batchID == batch && interrupted.applied == applied && interrupted.total == 12)
        #expect(interrupted.notice == "Auto Tone (each of 12 Photos): applied to \(applied) of 12; interrupted by a catalog close, quit or crash; not resumed")
        // Nothing resumes it: a new job is a new batch.
        #expect(job.unavailableReason == nil && job.progress == nil)
    }
}
