import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoApplication

/// The main-actor batch path (S05a brief sections 2.5, 3 and 4.1) against the in-memory store:
/// predicted badges while saving, one admission slot per batch, chunking, unchanged batches,
/// Discard reverting predictions, Library undo/redo with conflicts, and Develop's per-photo
/// undo of a batch item (T10, facade half). The real store is S05aBatchStoreTests.
@Suite("S05a batch path: prediction, chunks, Discard, Library undo/redo", .serialized)
struct S05aBatchServiceTests {
    static let asset = S05EditServiceTests.asset

    @MainActor
    static func service(_ store: FakeEditStore) -> DurableEditController {
        let service = DurableEditController(services: DurableEditController.Services(
            codec: FakeRecipeCodec(), digester: FakeDigester(), osRawIdentity: { "26A434" }
        ))
        service.catalogChanged(store: store, writable: true, batchStore: store)
        return service
    }

    @MainActor
    static func photos(_ store: FakeEditStore, _ count: Int) -> [(VariantID, RevisionID)] {
        (0..<count).map { _ in
            let variant = VariantID()
            return (variant, store.addVariant(variant, asset: asset, recipe: S05EditServiceTests.baselineBytes()))
        }
    }

    static func three() -> MetadataValue { .rating(try! Rating(3)) }

    /// Develop's record of a photo's persisted head (with its flag, rating and label).
    static func record(_ store: FakeEditStore, _ variant: VariantID) -> DevelopSourceRecord {
        let (head, generation) = store.head(variant)!
        let bytes = store.recipe(head)!
        return DevelopSourceRecord(
            variantID: variant, assetID: asset, sourceHash: nil, rootID: SourceRootID(), relativePath: "a.CR3", orientation: 1,
            declaredWidth: 10, declaredHeight: 10, verifiedSize: 1, verifiedModificationNanoseconds: nil, availability: .available,
            headRevisionID: head, headRecipe: bytes, headRecipeHash: FakeDigester.digest(bytes), make: nil, model: nil,
            generation: try! VariantGeneration(generation), recipe: DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero),
            metadata: store.metadata(variant) ?? .unmarked
        )
    }

    final class Box<Value>: @unchecked Sendable {
        var value: Value
        init(_ value: Value) { self.value = value }
    }

    @MainActor
    @Test("A key press is one batch: predicted at once with 'saving', Saved names the batch, recipes are untouched")
    func predictedThenSaved() async throws {
        let store = FakeEditStore()
        let photos = Self.photos(store, 3)
        let targets = photos.map(\.0)
        let service = Self.service(store)
        #expect(await S05EditServiceTests.waitUntil { service.isReady })
        let notified = Box<[Set<VariantID>]>([])
        service.onPredictedMetadataChanged = { notified.value.append($0) }
        store.closeGate()
        let submission = service.setMetadata(Self.three(), on: targets, scope: .selection)
        let ticket = try #require(submission.ticket)
        #expect(ticket.label == "Rating 3 Stars (3 Photos)")
        for variant in targets {
            #expect(service.displayedMetadata(variant, acknowledged: .unmarked).rating.stars == 3, "predicted at once (C5a-6)")
            #expect(service.isMetadataPending(variant))
        }
        #expect(notified.value.first == Set(targets))
        #expect(service.saveState == .saving(pending: 1, waitingForDisk: false), "the whole batch is one pending command")
        #expect(service.libraryUndoStep() == HistoryMenuStep(enabled: true, title: "Undo Rating 3 Stars (3 Photos)"))
        store.openGate()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        guard case .savedBatch(_, let batch, let items) = service.saveState else {
            Issue.record("not saved: \(service.saveState)")
            return
        }
        #expect(batch == ticket.batchID && items == 3)
        #expect(service.saveState.accessibilityValue.hasPrefix("saved seq=") && service.saveState.accessibilityValue.contains("batch=\(batch) items=3"))
        for (variant, baseline) in photos {
            #expect(store.metadata(variant)?.rating.stars == 3)
            #expect(!service.isMetadataPending(variant))
            #expect(store.recipe(store.head(variant)!.0) == store.recipe(baseline), "recipe bytes copied")
        }
        #expect(await S05EditServiceTests.waitUntil { service.libraryUndo.undo?.batchID == batch })
    }

    @MainActor
    @Test("T8 (facade): chunks of the injected size are one admission slot; Saved only after the last chunk")
    func chunking() async throws {
        let store = FakeEditStore()
        let targets = Self.photos(store, 10).map(\.0)
        let service = Self.service(store)
        service.batchChunkSize = 4
        #expect(await S05EditServiceTests.waitUntil { service.isReady })
        _ = try #require(service.setMetadata(.pick(.picked), on: targets, scope: .selection).ticket)
        #expect(service.pendingCount == 1)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        #expect(store.batchCommandCount == 3, "10 targets in chunks of 4: three commands")
        #expect(store.libraryLists.undo.count == 1, "one batch, one Library undo entry")
        #expect(targets.allSatisfy { store.metadata($0)?.pick == .picked })
        if case .savedBatch(_, _, let items) = service.saveState { #expect(items == 10) } else { Issue.record("\(service.saveState)") }
    }

    @MainActor
    @Test("Every target already holds the value: nothing is submitted (no empty batch, nothing to undo)")
    func unchanged() async throws {
        let store = FakeEditStore()
        let targets = Self.photos(store, 2).map(\.0)
        let service = Self.service(store)
        #expect(await S05EditServiceTests.waitUntil { service.isReady })
        _ = service.setMetadata(Self.three(), on: targets, scope: .selection)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        let commands = store.batchCommandCount
        #expect(service.setMetadata(Self.three(), on: targets, scope: .selection) == .unchanged)
        #expect(store.batchCommandCount == commands)
        // A target the main actor knows nothing about is always submitted.
        let unknown = Self.photos(store, 1).map(\.0)
        #expect(service.setMetadata(Self.three(), on: targets + unknown, scope: .selection).ticket != nil)
    }

    @MainActor
    @Test("C5a-6: a failed batch keeps its prediction with the banner; Discard reverts to the acknowledged values")
    func discardRevertsPrediction() async throws {
        let store = FakeEditStore()
        let targets = Self.photos(store, 2).map(\.0)
        let service = Self.service(store)
        #expect(await S05EditServiceTests.waitUntil { service.isReady })
        store.failures = [(PhotoError(.diskFull, safeDiagnostic: "injected ENOSPC"), 1)]
        _ = try #require(service.setMetadata(.colorLabel(.red), on: targets, scope: .selection).ticket)
        #expect(await S05EditServiceTests.waitUntil { service.failure != nil })
        #expect(service.failure?.message.contains("flag, rating or label") == true)
        #expect(service.displayedMetadata(targets[0], acknowledged: .unmarked).colorLabel == .red, "shown with 'saving' until resolved")
        #expect(service.setMetadata(.colorLabel(.blue), on: targets, scope: .selection) == .refused(reason: "saveFailureOutstanding"))
        await service.discardFailed(preserveRecovery: false)
        #expect(service.failure == nil)
        for variant in targets {
            #expect(service.displayedMetadata(variant, acknowledged: .unmarked).colorLabel == .none, "reverted after Discard")
            #expect(store.metadata(variant)?.colorLabel == ColorLabel.none)
            #expect(!service.isMetadataPending(variant))
        }
        #expect(store.batchCommandCount == 0)
    }

    @MainActor
    @Test("ADR-041 item 1: Library ⌘Z undoes the batch as one unit; a photo changed since is kept and reported; ⇧⌘Z redoes")
    func libraryUndoRedo() async throws {
        let store = FakeEditStore()
        let photos = Self.photos(store, 3)
        let targets = photos.map(\.0)
        let service = Self.service(store)
        service.photoName = { $0 == targets[2] ? "IMG_0003.CR3" : nil }
        #expect(await S05EditServiceTests.waitUntil { service.isReady })
        _ = service.setMetadata(Self.three(), on: targets, scope: .selection)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && service.libraryUndo.undo != nil })
        // Photo 3 changes afterwards: an Exposure edit on top of its rating.
        service.prepare(Self.record(store, targets[2]))
        _ = try #require(service.submit(.setExposure(.clamping(hundredths: 40)), to: targets[2], gesture: S05EditServiceTests.gesture()))
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        #expect(store.metadata(targets[2])?.rating.stars == 3, "the exposure edit copied the rating (V46)")
        #expect(service.libraryUndoStep() == HistoryMenuStep(enabled: true, title: "Undo Rating 3 Stars (3 Photos)"))

        service.undoLibraryBatch()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && service.libraryUndo.redo != nil })
        #expect(store.metadata(targets[0])?.rating.stars == 0 && store.metadata(targets[1])?.rating.stars == 0)
        #expect(store.metadata(targets[2])?.rating.stars == 3, "conflict: kept, never overwritten")
        #expect(service.batchNotice == "Undo: 1 photo changed since; kept IMG_0003.CR3", "the notice names the photo it kept")
        #expect(service.displayedMetadata(targets[0], acknowledged: .unmarked).rating.stars == 0)
        #expect(service.libraryRedoStep() == HistoryMenuStep(enabled: true, title: "Redo Rating 3 Stars (3 Photos)"))
        #expect(service.libraryUndoStep().enabled == false, "nothing else on the Library list")

        service.redoLibraryBatch()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && service.libraryUndo.undo != nil })
        #expect(store.metadata(targets[0])?.rating.stars == 3 && store.metadata(targets[1])?.rating.stars == 3)
        #expect(store.libraryLists.redo.isEmpty && store.libraryLists.undo.count == 1)

        // A new batch clears the Library redo list.
        service.undoLibraryBatch()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && service.libraryUndo.redo != nil })
        _ = service.setMetadata(.pick(.rejected), on: [targets[0]], scope: .selection)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && service.libraryUndo.redo == nil })
    }

    @Test("The conflict notice names the kept photos: up to three names, the rest counted; unknown names are counted")
    func conflictNoticeNames() {
        let ids = (0..<5).map { _ in VariantID() }
        let names = Dictionary(uniqueKeysWithValues: zip(ids, ["A.CR3", "B.CR3", "C.CR3", "D.CR3", "E.CR3"]))
        let name: (VariantID) -> String? = { names[$0] }
        #expect(DurableEditController.conflictNotice(verb: "Undo", conflicted: [ids[0]], name: name) == "Undo: 1 photo changed since; kept A.CR3")
        #expect(DurableEditController.conflictNotice(verb: "Redo", conflicted: Array(ids.prefix(2)), name: name)
                == "Redo: 2 photos changed since; kept A.CR3 and B.CR3")
        #expect(DurableEditController.conflictNotice(verb: "Undo", conflicted: Array(ids.prefix(3)), name: name)
                == "Undo: 3 photos changed since; kept A.CR3, B.CR3 and C.CR3")
        #expect(DurableEditController.conflictNotice(verb: "Undo", conflicted: ids, name: name)
                == "Undo: 5 photos changed since; kept A.CR3, B.CR3, C.CR3 and 2 more")
        #expect(DurableEditController.conflictNotice(verb: "Undo", conflicted: [VariantID()], name: name) == "Undo: 1 photo changed since; kept")
        #expect(DurableEditController.conflictNotice(verb: "Undo", conflicted: [ids[0]], name: nil) == "Undo: 1 photo changed since; kept")
    }

    @MainActor
    @Test("C19-1(b): a top Library entry this version cannot undo disables the menu item and is refused, never skipped")
    func unsupportedLibraryEntry() async throws {
        let store = FakeEditStore()
        let targets = Self.photos(store, 2).map(\.0)
        let service = Self.service(store)
        #expect(await S05EditServiceTests.waitUntil { service.isReady })
        _ = service.setMetadata(Self.three(), on: targets, scope: .selection)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && service.libraryUndo.undo != nil })
        store.setUnsupportedUndoTop("library_op")
        let commandsBefore = store.batchCommandCount
        service.undoLibraryBatch()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && service.batchNotice != nil })
        #expect(service.batchNotice == "Undo: the newest Library action can't be changed by this version")
        #expect(service.libraryUndo.undoUnsupported == "library_op")
        #expect(service.libraryUndoStep() == HistoryMenuStep(enabled: false, title: "Undo"))
        #expect(store.batchCommandCount == commandsBefore, "nothing below the unsupported entry was undone")
        #expect(targets.allSatisfy { store.metadata($0)?.rating.stars == 3 })
    }

    @MainActor
    @Test("T10 (facade): Develop ⌘Z steps one photo back over its rating; a later Library ⌘Z skips that photo")
    func developUndoThenLibraryUndo() async throws {
        let store = FakeEditStore()
        let targets = Self.photos(store, 2).map(\.0)
        let service = Self.service(store)
        #expect(await S05EditServiceTests.waitUntil { service.isReady })
        _ = service.setMetadata(.rating(try Rating(5)), on: [targets[0]], scope: .active)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        service.prepare(Self.record(store, targets[0]))
        #expect(await S05EditServiceTests.waitUntil { service.undoStep(for: targets[0]).title == "Undo Rating 5 Stars" },
                "in Develop a rating is one step of the photo's history: \(service.undoStep(for: targets[0]).title)")
        service.undo(targets[0])
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        #expect(store.metadata(targets[0])?.rating.stars == 0)
        service.undoLibraryBatch()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && service.libraryUndo.redo != nil })
        #expect(store.metadata(targets[0])?.rating.stars == 0)
        #expect(service.batchNotice == "Undo: nothing to change; the photos already show it")
    }

    @MainActor
    @Test("Refusals: read-only, no batch store, a kept-for-recovery photo; the queue bound counts a batch once")
    func refusals() async throws {
        let store = FakeEditStore()
        let targets = Self.photos(store, 1).map(\.0)
        let readOnly = DurableEditController(services: .init(codec: FakeRecipeCodec(), digester: FakeDigester()))
        readOnly.catalogChanged(store: store, writable: false, batchStore: store)
        #expect(readOnly.setMetadata(Self.three(), on: targets, scope: .selection) == .refused(reason: "notWritable"))
        let older = DurableEditController(services: .init(codec: FakeRecipeCodec(), digester: FakeDigester()))
        older.catalogChanged(store: store, writable: true)
        #expect(await S05EditServiceTests.waitUntil { older.isReady })
        #expect(older.metadataBlockedReason == "This catalog needs a format upgrade for flags and ratings")
        let service = Self.service(store)
        #expect(await S05EditServiceTests.waitUntil { service.isReady })
        #expect(service.setMetadata(Self.three(), on: [], scope: .selection) == .refused(reason: "noTargets"))
        let others = Self.photos(store, EditCommitter.capacity).map(\.0)
        store.closeGate()
        for variant in others {
            #expect(service.setMetadata(Self.three(), on: [variant], scope: .selection).ticket != nil)
        }
        #expect(service.setMetadata(Self.three(), on: targets, scope: .selection) == .refused(reason: "queueFull"))
        store.openGate()
    }
}
