import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoApplication

/// S04b: the coordinator renders the pinned decoder (handles carry the pin; the matrix pinned 8
/// under default 9, pinned 7 offered, pinned 7 withdrawn), the Library plan, the preflight's
/// refusal, and the durable decoder upgrade (one revision per photo, one history step, Develop and
/// Library undo, unchanged targets, a failure that Discard reverts) against the in-memory store.
@Suite("S04b application: pinned decoder rendering and the decoder upgrade", .serialized)
struct S04bDecoderUpgradeTests {
    static let asset = AssetID()
    static let provider = "apple.cirawfilter"

    static func recipe(pin: String?, exposure: Int = 30, asset: AssetID = asset) -> DevelopRecipe {
        let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .clamping(hundredths: exposure))
        return pin.map { base.pinning(providerID: provider, decoderVersion: $0) } ?? base
    }

    static func record(pin: String?) -> DevelopSourceRecord {
        let recipe = recipe(pin: pin)
        let bytes = try! RecipeEncoder.encode(recipe)
        return DevelopSourceRecord(
            variantID: VariantID(), assetID: asset, sourceHash: PinningRenderService.hash, rootID: SourceRootID(), relativePath: "a/IMG_1.CR3",
            orientation: 1, declaredWidth: 6960, declaredHeight: 4640, verifiedSize: 1000, verifiedModificationNanoseconds: 42,
            availability: .available, headRevisionID: RevisionID(), headRecipe: bytes, headRecipeHash: FakeDigester.digest(bytes),
            make: "Canon", model: "Canon EOS R7", recipe: recipe
        )
    }

    static func coordinator(_ service: PinningRenderService, _ events: EventLog) -> DevelopRenderCoordinator {
        DevelopRenderCoordinator(
            service: service, resolve: { _, path in URL(fileURLWithPath: "/fake/\(path)") }, fileAccess: FactsFileAccess(size: 1000, mtime: 42),
            deliver: { event in events.append(event) }
        )
    }

    static func context() -> DevelopOpenContext {
        DevelopOpenContext(generation: 1, values: .identity,
                           view: ViewTransform(zoom: .fit, center: .center, canvasPixelWidth: 1600, canvasPixelHeight: 1000),
                           display: .sRGBFallback, catalogID: CatalogID(), inputTimestamp: nil)
    }

    // MARK: The matrix through the coordinator

    @Test("Pinned 8 under default 9: inspected with the pin, decodable, materialized with decoder 8")
    func pinned8UnderDefault9() async throws {
        let service = PinningRenderService(offered: ["7", "8", "9"], defaultVersion: "9")
        let events = EventLog()
        // The coordinator's open task holds it weakly: the test keeps it alive until the frame is ready.
        let coordinator = Self.coordinator(service, events)
        await coordinator.open(Self.record(pin: "8"), context: Self.context())
        try await events.waitFor { $0.fitReady == 1 }
        #expect(service.calls.withLock { $0.inspectedPins } == ["8"])
        #expect(service.calls.withLock { $0.materializedDecoders } == ["8"])
        #expect(events.snapshot().states.contains { if case .decodable = $0.1 { return true }; return false })
        withExtendedLifetime(coordinator) {}
    }

    @Test("Pinned 7 while 7 is offered renders with 7")
    func pinned7Offered() async throws {
        let service = PinningRenderService(offered: ["7", "8"], defaultVersion: "8")
        let events = EventLog()
        let coordinator = Self.coordinator(service, events)
        await coordinator.open(Self.record(pin: "7"), context: Self.context())
        try await events.waitFor { $0.fitReady == 1 }
        #expect(service.calls.withLock { $0.materializedDecoders } == ["7"])
        withExtendedLifetime(coordinator) {}
    }

    @Test("Pinned 7 when 7 is not offered: decoderUnavailable(7), nothing decoded, the Library plan offers 7 → 9")
    func pinned7Withdrawn() async throws {
        let service = PinningRenderService(offered: ["8", "9"], defaultVersion: "9")
        let events = EventLog()
        let coordinator = Self.coordinator(service, events)
        let record = Self.record(pin: "7")
        await coordinator.open(record, context: Self.context())
        try await events.waitFor { log in log.states.contains { if case .decoderUnavailable("7") = $0.1 { return true }; return false } }
        #expect(service.calls.withLock { $0.materializedDecoders }.isEmpty, "never a silent other decoder")
        #expect(events.snapshot().fitReady == 0)
        let candidates = await coordinator.decoderUpgradeCandidates(for: [record, Self.record(pin: nil), Self.record(pin: "9")])
        #expect(candidates.count == 1)
        #expect(candidates[record.variantID] == DecoderUpgradeCandidate(providerID: Self.provider, pinnedVersion: "7", targetVersion: "9",
                                                                        pinnedUnavailable: true))
    }

    @Test("Never-edited (unpinned) photos resolve the current default at render time")
    func unpinnedDefault() async throws {
        let service = PinningRenderService(offered: ["8", "9"], defaultVersion: "9")
        let events = EventLog()
        let coordinator = Self.coordinator(service, events)
        await coordinator.open(Self.record(pin: nil), context: Self.context())
        try await events.waitFor { $0.fitReady == 1 }
        #expect(service.calls.withLock { $0.inspectedPins } == [nil])
        #expect(service.calls.withLock { $0.materializedDecoders } == ["9"])
        withExtendedLifetime(coordinator) {}
    }

    @Test("The block rule: an unavailable inspection blocks; the pinned inspection renders; status texts name the decoders")
    func blockRuleAndTexts() {
        let service = PinningRenderService(offered: ["8", "9"], defaultVersion: "9")
        let handle = RawSourceHandle(url: URL(fileURLWithPath: "/fake/a"), sourceHash: PinningRenderService.hash, orientation: .up,
                                     declaredWidth: 10, declaredHeight: 10, cameraModel: nil)
        let gone = service.resolved(handle.pinned(to: .pinned(providerID: Self.provider, decoderVersion: "7")))
        let eight = service.resolved(handle.pinned(to: .pinned(providerID: Self.provider, decoderVersion: "8")))
        #expect(DevelopRenderCoordinator.pinnedDecoderBlock(Self.recipe(pin: "7"), gone) == .decoderUnavailable(version: "7"))
        #expect(DevelopRenderCoordinator.pinnedDecoderBlock(Self.recipe(pin: "8"), eight) == nil)
        #expect(DevelopRenderCoordinator.pinnedDecoderBlock(Self.recipe(pin: "9"), eight) == .decoderUnavailable(version: "9"),
                "backstop: an inspection resolved for another pin never renders")
        let coverage = DevelopStatusText.coverage(state: .decoderUnavailable(version: "7"), inspection: gone, record: nil)
        #expect(coverage.contains("Edited with Apple RAW decoder 7") && coverage.contains("no longer offers"))
        let details = DevelopStatusText.coverageDetails(inspection: eight, record: nil)
        #expect(details.contains { $0.contains("Decoder used: 8 (pinned by this photo's edits; the default here is 9)") })
        #expect(DevelopStatusText.coverageDetails(inspection: gone, record: nil).contains { $0.contains("Decoder pinned by this photo's edits: 7") })
    }

    @Test("Export preflight: a pinned decoder that is not offered is decoderUnavailable, never ready")
    func preflight() {
        let service = PinningRenderService(offered: ["8", "9"], defaultVersion: "9")
        let record = Self.record(pin: "7")
        let handle = RawSourceHandle(url: URL(fileURLWithPath: "/fake/a"), sourceHash: PinningRenderService.hash, orientation: .up,
                                     declaredWidth: 10, declaredHeight: 10, cameraModel: nil).pinned(to: record.recipe?.providerConfig)
        let status = ExportRowClassifier.status(record: record, frozen: nil, capturedRecipeHash: nil, unsaved: false,
                                                inspection: service.resolved(handle))
        #expect(status == .decoderUnavailable("7"))
        let eightRecord = Self.record(pin: "8")
        let eight = service.resolved(handle.unpinned.pinned(to: eightRecord.recipe?.providerConfig))
        #expect(ExportRowClassifier.status(record: eightRecord, frozen: nil, capturedRecipeHash: nil, unsaved: false, inspection: eight) == .ready)
    }

    // MARK: The durable upgrade

    @MainActor
    static func service(_ store: FakeEditStore) -> DurableEditController {
        let service = DurableEditController(services: DurableEditController.Services(
            codec: FakeRecipeCodec(), digester: FakeDigester(), osRawIdentity: { "26A434" }
        ))
        service.catalogChanged(store: store, writable: true, batchStore: store)
        return service
    }

    @MainActor
    static func photo(_ store: FakeEditStore, pin: String?) -> (VariantID, RevisionID) {
        let variant = VariantID()
        return (variant, store.addVariant(variant, asset: asset, recipe: try! RecipeEncoder.encode(recipe(pin: pin))))
    }

    static func request(_ variant: VariantID, from: String, to: String) -> DecoderUpgradeRequest {
        DecoderUpgradeRequest(variantID: variant, from: DecoderPin(providerID: provider, decoderVersion: from),
                              to: DecoderPin(providerID: provider, decoderVersion: to))
    }

    final class Box<Value>: @unchecked Sendable {
        var value: Value
        init(_ value: Value) { self.value = value }
    }

    @MainActor
    @Test("Develop's upgrade: one new revision whose recipe differs only in the pin, one history step, predicted at once; ⌘Z restores 8")
    func developUpgradeAndUndo() async throws {
        let store = FakeEditStore()
        let (variant, base) = Self.photo(store, pin: "8")
        let service = Self.service(store)
        #expect(await S05EditServiceTests.waitUntil { service.isReady })
        let predicted = Box<[DevelopRecipe]>([])
        service.onPredictedHeadChanged = { _, recipe in predicted.value.append(recipe) }
        let ticket = try #require(service.upgradeDecoder([Self.request(variant, from: "8", to: "9")], scope: .active).ticket)
        #expect(ticket.label == "Update to Apple RAW Decoder 9 (1 Photo)")
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        let (head, generation) = try #require(store.head(variant))
        #expect(head != base && generation == 1)
        #expect(store.parent(head) == base, "the old revision is the parent, never rewritten")
        let baseBytes = try RecipeEncoder.encode(Self.recipe(pin: "8"))
        #expect(store.recipe(base) == baseBytes, "the base bytes are unchanged")
        #expect(store.label(head) == "Update to Apple RAW decoder 9 (from 8)")
        let upgraded = try FakeRecipeCodec().decode(try #require(store.recipe(head)), ownerAssetID: Self.asset, context: .read)
        #expect(upgraded.providerConfig.decoderVersion == "9" && upgraded.values == Self.recipe(pin: "8").values)
        #expect(predicted.value.first?.providerConfig.decoderVersion == "9", "predicted at once")
        guard case .savedBatch(_, let batch, let items) = service.saveState else {
            Issue.record("not saved: \(service.saveState)")
            return
        }
        #expect(batch == ticket.batchID && items == 1)
        #expect(await S05EditServiceTests.waitUntil { service.undoStep(for: variant).title == "Undo Update to Apple RAW decoder 9 (from 8)" })
        service.undo(variant)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && store.head(variant)?.0 == base })
        #expect(predicted.value.last?.providerConfig.decoderVersion == "8", "the undo predicts the decoder-8 head again")
    }

    @MainActor
    @Test("Library batch: changed photos get one step each, an already-moved photo is unchanged, Library ⌘Z reverts the batch")
    func libraryBatchAndUndo() async throws {
        let store = FakeEditStore()
        let a = Self.photo(store, pin: "8")
        let b = Self.photo(store, pin: "7")
        let c = Self.photo(store, pin: "9")
        let service = Self.service(store)
        service.batchChunkSize = 2
        #expect(await S05EditServiceTests.waitUntil { service.isReady })
        let requests = [Self.request(a.0, from: "8", to: "9"), Self.request(b.0, from: "7", to: "9"), Self.request(c.0, from: "8", to: "9")]
        let ticket = try #require(service.upgradeDecoder(requests, scope: .selection).ticket)
        #expect(ticket.targetCount == 3)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        #expect(store.batchCommandCount == 2, "3 targets in chunks of 2: two commands of one batch")
        #expect(store.head(a.0)?.0 != a.1 && store.head(b.0)?.0 != b.1)
        #expect(store.head(c.0)?.0 == c.1, "pinned 9 already, not 8: unchanged, no revision")
        #expect(store.libraryLists.undo.count == 1)
        #expect(await S05EditServiceTests.waitUntil { service.libraryUndo.undo?.batchID == ticket.batchID })
        #expect(service.libraryUndoStep().title == "Undo Update to Apple RAW Decoder 9 (3 Photos)")
        service.undoLibraryBatch()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && store.head(a.0)?.0 == a.1 && store.head(b.0)?.0 == b.1 })
        #expect(service.predictedRecipe(for: a.0) == nil, "a reverted upgrade reloads the recipe; the upgraded one is never kept")
    }

    @MainActor
    @Test("Nothing to change (every head already moved off the pin): no batch, nothing to undo")
    func unchanged() async throws {
        let store = FakeEditStore()
        let (variant, _) = Self.photo(store, pin: "9")
        let service = Self.service(store)
        #expect(await S05EditServiceTests.waitUntil { service.isReady })
        _ = service.upgradeDecoder([Self.request(variant, from: "8", to: "9")], scope: .active)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        #expect(store.batchCommandCount == 0 && store.libraryLists.undo.isEmpty)
    }

    @MainActor
    @Test("A failed upgrade names itself; Discard returns the photo to its acknowledged decoder-8 head")
    func failureAndDiscard() async throws {
        let store = FakeEditStore()
        let (variant, base) = Self.photo(store, pin: "8")
        let service = Self.service(store)
        #expect(await S05EditServiceTests.waitUntil { service.isReady })
        store.failures = [(PhotoError(.diskFull, safeDiagnostic: "full"), 5)]
        _ = try #require(service.upgradeDecoder([Self.request(variant, from: "8", to: "9")], scope: .active).ticket)
        #expect(await S05EditServiceTests.waitUntil { service.failure != nil })
        #expect(service.failure?.message.contains("RAW decoder update") == true)
        await service.discardFailed(preserveRecovery: false)
        #expect(store.head(variant)?.0 == base)
        #expect(await S05EditServiceTests.waitUntil { service.predictedRecipe(for: variant)?.providerConfig.decoderVersion == "8" })
    }

    @MainActor
    @Test("Refused without a writable catalog, and with no targets")
    func refusals() async throws {
        let store = FakeEditStore()
        let (variant, _) = Self.photo(store, pin: "8")
        let service = DurableEditController(services: DurableEditController.Services(codec: FakeRecipeCodec(), digester: FakeDigester()))
        service.catalogChanged(store: store, writable: false, batchStore: store)
        #expect(service.upgradeDecoder([Self.request(variant, from: "8", to: "9")], scope: .active) == .refused(reason: "notWritable"))
        #expect(service.decoderUpgradeBlockedReason == "This catalog is open read-only")
        let writable = Self.service(store)
        #expect(await S05EditServiceTests.waitUntil { writable.isReady })
        #expect(writable.upgradeDecoder([], scope: .selection) == .refused(reason: "noTargets"))
    }
}
