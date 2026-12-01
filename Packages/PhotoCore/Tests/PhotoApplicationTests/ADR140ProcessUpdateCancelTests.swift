import Foundation
import PhotoContracts
@_spi(Testing) import PhotoDomain
@testable import PhotoApplication
import Testing

/// ADR-140 P6 (orchestrator ruling on RU-3): Cancel of a running Update to Current Process. The photos already processed
/// stay updated, each one atomically (its whole update or nothing), the rest are untouched, and the processed part is one
/// Library undo entry. The real job and edit service over the in-memory store, whose chunk gate holds the first photo's
/// commit while Cancel is pressed. The pending step is ADR-103's grain step (version 1 → 4): the in-memory store's fake
/// codec keeps a grain version but not a vignette version, and the job's Cancel is the same for every step; the vignette
/// step is the hosted test's (ADR140ProcessCancelIntegrationTests, the strict codec) and RU-3's.
@Suite("ADR-140 Update to Current Process: Cancel mid-batch", .serialized)
struct ADR140ProcessUpdateCancelTests {
    typealias Sync = S20aSyncServiceTests

    final class NoInputs: ProcessInputsResolving, @unchecked Sendable {
        func processInputs(for variantID: VariantID, steps: [ProcessUpdateStep]) async -> ProcessUpdateInputs? { ProcessUpdateInputs() }
    }

    /// A raw photo at the current lens policy with a version-1 grain (one pending step, no facts needed).
    static func legacyRecipe() throws -> DevelopRecipe {
        let lens = BuiltInLensCorrection(enabled: false, policy: EmbeddedLensPolicy.currentVersion, rule: "notCovered")
        let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: Sync.asset, providerConfig: .baseline(for: .raw, builtInLensCorrection: lens)),
                                 exposure: .zero).upgradedToCurrentGraph()
        return base.with(grain: try GrainValues(amount: 30, size: 20, roughness: 38, seed: 1_653_368_407, version: 1))
    }

    @MainActor
    @Test("Cancel while the first photo is being saved: that photo is updated whole, the other three are untouched, the report says cancelled, and Library undo reverts the processed part as one batch")
    func cancelMidBatch() async throws {
        #expect(ToneProcessV3.isEnabled, "ADR-140 P5: the tone process ships")
        let store = FakeEditStore()
        let photos = Sync.photos(store, 4)
        let legacy = try Self.legacyRecipe()
        #expect(CurrentProcess.pendingSteps(legacy) == [.grainVersion])
        let originals = photos.map { store.forceHead($0, recipe: try! legacy.encoded(), label: "Import") }
        let service = await Sync.ready(store)
        let job = ProcessUpdateBatchJob(edits: service, codec: FakeRecipeCodec(), digester: FakeDigester(), inputs: NoInputs())

        store.closeGate()
        let batch = try #require(job.start(targets: photos, scope: .selection))
        #expect(job.isRunning && job.progress?.total == 4)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 1 }, "the first photo's chunk is in flight")
        job.cancel()
        #expect(job.progress?.phase == .cancelling, "Cancel is shown as cancelling until the photo being saved is done")
        store.openGate()
        #expect(await S05EditServiceTests.waitUntil { !job.isRunning && service.pendingCount == 0 })

        // Counts: one item, applied; the report is the cancelled batch's.
        #expect(store.items(of: batch).map(\.status) == [.applied])
        let report = try #require(service.developReport)
        #expect(report.batchID == batch && report.cancelled && report.applied == 1 && report.total == 4 && !report.stopped)
        // Atomicity: the processed photo has its whole update (current version, every value kept); the others keep their revision.
        let (head, _) = try #require(store.head(photos[0]))
        let updated = try FakeRecipeCodec().decode(try #require(store.recipe(head)), ownerAssetID: Sync.asset, context: .read)
        #expect(updated.grain == legacy.grain.atCurrentProcess && updated.grain.version == GrainValues.algorithmVersion)
        #expect(updated.grain.amount == 30 && updated.grain.size == 20 && updated.grain.roughness == 38, "every slider value kept")
        #expect(store.headLabel(photos[0]) == "Update to Current Process")
        for (photo, original) in zip(photos.dropFirst(), originals.dropFirst()) {
            #expect(store.head(photo)?.0 == original && store.headLabel(photo) == "Import", "an unprocessed photo is untouched")
        }
        // Undo of the processed part: one Library undo entry, reverting exactly the processed photo.
        #expect(store.libraryLists.undo == [batch], "one Library undo entry")
        service.undoLibraryBatch()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && store.head(photos[0])?.0 == originals[0] })
        #expect(zip(photos, originals).allSatisfy { store.head($0)?.0 == $1 }, "every photo is back at its earlier revision")
        #expect(store.libraryLists.redo == [batch])

        // A second run finishes the rest; the photo undone above is pending again and is updated too.
        let second = try #require(job.start(targets: photos, scope: .selection))
        #expect(await S05EditServiceTests.waitUntil { !job.isRunning && service.pendingCount == 0 })
        #expect(store.items(of: second).map(\.status) == [.applied, .applied, .applied, .applied])
        #expect(service.developReport?.cancelled == false)
    }

    @MainActor
    @Test("Cancel before the first photo: nothing is changed and the batch reports cancelled with nothing applied")
    func cancelBeforeTheFirstPhoto() async throws {
        let store = FakeEditStore()
        let photos = Sync.photos(store, 3)
        let legacy = try Self.legacyRecipe()
        let originals = photos.map { store.forceHead($0, recipe: try! legacy.encoded(), label: "Import") }
        let service = await Sync.ready(store)
        let job = ProcessUpdateBatchJob(edits: service, codec: FakeRecipeCodec(), digester: FakeDigester(), inputs: NoInputs())
        let batch = try #require(job.start(targets: photos, scope: .selection))
        job.cancel()
        #expect(await S05EditServiceTests.waitUntil { !job.isRunning && service.pendingCount == 0 })
        #expect(store.items(of: batch).isEmpty)
        #expect(zip(photos, originals).allSatisfy { store.head($0)?.0 == $1 })
        #expect(service.developReport?.cancelled == true && service.developReport?.applied == 0)
    }

    @Test("RU-3 ruling (D4-2): an Update to Current Process skip for an offline original names it and says to reconnect the original and run the update again; other batches keep their wording")
    func offlineSkipWording() {
        let variants = (0..<3).map { _ in VariantID() }
        func outcome(_ index: Int, _ status: BatchItemStatus, _ reason: String?) -> BatchItemOutcome {
            BatchItemOutcome(itemIndex: index, variantID: variants[index], status: status, beforeRevision: RevisionID(), afterRevision: RevisionID(),
                             generation: 1, reason: reason)
        }
        let items = [outcome(0, .applied, nil), outcome(1, .skipped, "decoderUnresolved"), outcome(2, .skipped, "processInputsUnavailable")]
        let update = DevelopBatchReport(batchID: BatchID(), kind: .updateProcess, label: "Update to Current Process (3 Photos)", total: 3,
                                        items: items, cancelled: false)
        let remedy = "The original is offline or missing: reconnect the original and run Update to Current Process again"
        #expect(update.reasonLines == ["1 photo: the original is unavailable, so its RAW decoder cannot be recorded. \(remedy)",
                                       "1 photo: the original is unavailable, so its current process cannot be resolved. \(remedy)"])
        let sync = DevelopBatchReport(batchID: BatchID(), kind: .sync, label: "Sync Settings (3 Photos)", total: 3, items: items, cancelled: false)
        #expect(sync.reasonLines == ["1 photo: the original is unavailable, so its RAW decoder cannot be recorded",
                                     "1 photo: the original is unavailable, so its current process cannot be resolved"])
    }
}
