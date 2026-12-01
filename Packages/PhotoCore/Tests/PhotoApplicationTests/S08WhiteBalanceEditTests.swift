import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoApplication

/// A renderer double with provider-stage support (this target may not import Metal): it resolves
/// overrides like the engine does (the configuration with the overrides, hashed), records every
/// materialization with its configuration hash and priority, can hold decodes at a gate, and
/// counts the drag-session releases.
final class OverrideRenderService: DevelopRenderService {
    struct Calls {
        var materialized: [(config: SHA256Digest, priority: DecodePriority)] = []
        var cancelled = 0
        var renderStarted: [(id: UUID, interaction: RenderInteraction)] = []
        var dragEnded = 0
        var full: [SHA256Digest] = []
        var autoToneOverrides: [ProviderOverrides] = []
    }

    static let controls = [
        ProviderControl(name: "neutralTemperature", supported: true, value: 5274.53662109375),
        ProviderControl(name: "neutralTint", supported: true, value: 16.034523010253906),
        ProviderControl(name: "boostAmount", supported: true, value: 1),
    ]

    let calls = Protected(Calls())
    let holdDecodes = Protected(false)
    let holdRenders = Protected(false)
    let supportsWhiteBalance: Bool
    private let surfaces = Protected(Set<SHA256Digest>())
    private let inspections = Protected<[SHA256Digest: SourceInspection]>([:])

    init(supportsWhiteBalance: Bool = true) {
        self.supportsWhiteBalance = supportsWhiteBalance
    }

    func baseInspection(_ source: RawSourceHandle) -> SourceInspection {
        let raw = RawInspection(
            providerID: supportsWhiteBalance ? "apple.cirawfilter" : "rendered", supportedDecoderVersions: ["8"], defaultDecoderVersion: "8",
            nativeWidth: 6960, nativeHeight: 4640, providerOrientation: 1, cameraModelListed: true,
            controls: supportsWhiteBalance ? Self.controls : [], lensCorrection: LensCorrectionState(supported: false, enabled: false),
            decodability: .decodable
        )
        let config = DecodeConfig(sourceHash: source.sourceHash, inspection: raw, decoderSelection: "providerDefault", osRawIdentity: "27A1",
                                  orientation: source.orientation.rawValue)
        return SourceInspection(inspection: raw, config: config, configHash: FakeDigester.digest((try? config.encoded()) ?? Data()),
                                declaredSizeMismatch: false, orientationMismatch: false)
    }

    func inspect(_ source: RawSourceHandle, decoderSelection: String, priority: DecodePriority) async throws -> SourceInspection {
        let inspection = baseInspection(source)
        inspections.withLock { $0[source.sourceHash] = inspection }
        return inspection
    }

    func cachedInspection(for source: RawSourceHandle) -> SourceInspection? {
        inspections.withLock { $0[source.sourceHash] }
    }

    func resolvedInspection(_ inspection: SourceInspection, overrides: ProviderOverrides) throws -> SourceInspection {
        guard let base = inspection.config else { return inspection }
        let config = try base.applying(overrides)
        return SourceInspection(inspection: inspection.inspection, config: config, configHash: FakeDigester.digest(try config.encoded()),
                                declaredSizeMismatch: inspection.declaredSizeMismatch, orientationMismatch: inspection.orientationMismatch)
    }

    func hasFitSurface(for source: RawSourceHandle) -> Bool {
        hasFitSurface(for: source, overrides: .none)
    }

    func hasFitSurface(for source: RawSourceHandle, overrides: ProviderOverrides) -> Bool {
        guard let base = cachedInspection(for: source), let hash = try? resolvedInspection(base, overrides: overrides).configHash else { return false }
        return surfaces.withLock { $0.contains(hash) }
    }

    func materializeFit(_ source: RawSourceHandle, inspection: SourceInspection, priority: DecodePriority) async throws -> BufferDescriptor {
        let hash = inspection.configHash ?? source.sourceHash
        calls.withLock { $0.materialized.append((hash, priority)) }
        do {
            while holdDecodes.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
            try Task.checkCancellation()
        } catch {
            calls.withLock { $0.cancelled += 1 }
            throw PhotoError(.cancelled, safeDiagnostic: "superseded")
        }
        surfaces.withLock { _ = $0.insert(hash) }
        return BufferDescriptor(width: 2560, height: 1706, bytesPerRow: 2560 * 8, sourceConfigHash: hash, resolutionScale: 2.71875,
                                storageOwner: "fake")
    }

    func materializeFull(_ source: RawSourceHandle, inspection: SourceInspection, visible: PixelRect) async throws -> FullResolutionStatus {
        calls.withLock { $0.full.append(inspection.configHash ?? source.sourceHash) }
        return FullResolutionStatus(region: visible, bandsDone: 1, bandsTotal: 1, visibleReady: true, visibleSeconds: 0)
    }

    func fullResolutionStatus() -> FullResolutionStatus? { nil }
    func releaseFullResolution() {}

    func render(_ request: RenderRequest) async throws -> PresentationFrame {
        calls.withLock { $0.renderStarted.append((request.requestID, request.interaction)) }
        while holdRenders.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
        throw PhotoError(.cancelled, safeDiagnostic: "fake renderer produces no frames")
    }

    func renderEmbeddedPreview(_ request: PlaceholderRequest) async throws -> PresentationFrame? { nil }
    func renderCachedPreview(_ request: PlaceholderRequest) async throws -> PresentationFrame? { nil }
    func storeRenderedPreviews(source: RawSourceHandle, inspection: SourceInspection, headRecipeHash: SHA256Digest, values: DevelopValues, catalogID: CatalogID?) {}

    func autoTone(_ source: RawSourceHandle, overrides: ProviderOverrides) async throws -> AutoToneResult {
        calls.withLock { $0.autoToneOverrides.append(overrides) }
        throw PhotoError(.unsupportedOperation, safeDiagnostic: "fake has no analysis")
    }

    func endProviderDrag() {
        calls.withLock { $0.dragEnded += 1 }
    }

    func pinSurfaces(for sourceHashes: Set<SHA256Digest>) {}
    func handleMemoryPressure(_ level: MemoryPressureLevel) {}
    func sample(_ frame: PresentationFrame, request: RenderRequest, points: [NormalizedPoint]) async -> FrameSamples? { nil }
    func statistics() -> RenderStatistics { RenderStatistics() }
    func resetSession() {}
}

/// S08 on the durable command path and in the render coordinator (brief sections 3–4): one
/// revision per white balance gesture or command, the whole setting in each patch (so gestures on
/// the two rows compose), As Shot as the removal of the operation, checkpoints and recovery, the
/// slider tracker's companion value, materialization per provider overrides with a superseded
/// decode cancelled, the drag tick dropped at gesture end, and the presenter's approximation rule.
@Suite("S08 application: white balance on the durable path, provider-stage materialization, presentation", .serialized)
struct S08WhiteBalanceEditTests {
    typealias S05 = S05EditServiceTests
    typealias S09 = S09ToneEditTests

    static let pin = DecoderPin(providerID: "apple.cirawfilter", decoderVersion: "9")
    static let custom = WhiteBalanceSetting.clamping(temperature: 5300, tint: 16)

    // MARK: Controls and gestures

    @Test("White balance controls: identifiers, labels, provider stage, no Option map, patches with the companion number")
    func controls() throws {
        #expect(DevelopControl.whiteBalancePanel == [.whiteBalance(.temperature), .whiteBalance(.tint)])
        #expect(DevelopControl.whiteBalancePanel.map(\.controlID) == ["wb.temperature", "wb.tint"])
        #expect(DevelopControl.whiteBalancePanel.map(\.label) == ["Temperature", "Tint"])
        #expect(DevelopControl.whiteBalancePanel.allSatisfy { $0.isAvailable && $0.isProviderStage && $0.clippingDiagnostic == nil },
                "document 28 lists no Option view for white balance")
        #expect(!DevelopControl.exposure.isProviderStage && !DevelopControl.tone(.whites).isProviderStage)
        #expect(DevelopControl.basicPanel.count == 6 && !DevelopControl.basicPanel.contains(.whiteBalance(.temperature)), "the S09 panel list is unchanged")
        #expect(DevelopControl.whiteBalance(.temperature).patch(6200, companion: 16)
            == .setWhiteBalance(.clamping(temperature: 6200, tint: 16), .temperature))
        #expect(DevelopControl.whiteBalance(.tint).patch(-22, companion: 5300) == .setWhiteBalance(.clamping(temperature: 5300, tint: -22), .tint))
        #expect(DevelopControl.whiteBalance(.temperature).patch(90_000, companion: 400) == .setWhiteBalance(.clamping(temperature: 50000, tint: 150), .temperature),
                "both numbers clamp to their ranges")
        // The companion never changes the patches of the other controls.
        #expect(DevelopControl.exposure.patch(37, companion: 5) == .setExposure(.clamping(hundredths: 37)))
        #expect(DevelopControl.tone(.whites).patch(9, companion: 5) == .setTone(.whites, 9))
        let recipe = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: AssetID()), exposure: .zero).with(whiteBalance: Self.custom)
        #expect(DevelopControl.whiteBalance(.temperature).value(in: recipe) == 5300 && DevelopControl.whiteBalance(.tint).value(in: recipe) == 16)
    }

    @Test("A white balance gesture: one intent whose patch is the whole setting (the moved number and the row's companion); none on no change")
    func gestures() {
        var tracker = SliderGestureTracker()
        let variant = VariantID(), head = RevisionID()
        let begun = tracker.begin(kind: .pointer, variantID: variant, baseHeadRevisionID: head, control: .whiteBalance(.temperature), value: 5275,
                                  companion: 16)
        #expect(begun.gesture.companion == 16 && tracker.active?.control.isProviderStage == true)
        for value in [5400, 6000, 6800] { tracker.update(value) }
        #expect(tracker.active?.patch == .setWhiteBalance(.clamping(temperature: 6800, tint: 16), .temperature))
        let intent = tracker.end()
        #expect(intent?.before == 5275 && intent?.after == 6800 && intent?.companion == 16 && intent?.control == .whiteBalance(.temperature))
        #expect(intent?.patch == .setWhiteBalance(.clamping(temperature: 6800, tint: 16), .temperature))
        #expect(intent?.patch.historyLabel == "Temperature" && intent?.patch.commandKind == "edit.whiteBalance")

        _ = tracker.begin(kind: .keyboard, variantID: variant, baseHeadRevisionID: head, control: .whiteBalance(.tint), value: 16, companion: 6800)
        tracker.update(21)
        tracker.update(26)
        let tint = tracker.end()
        #expect(tint?.patch == .setWhiteBalance(.clamping(temperature: 6800, tint: 26), .tint) && tint?.kind == .keyboard)

        // Back to the starting value: no intent (the controller then restores the setting it started from).
        _ = tracker.begin(kind: .pointer, variantID: variant, baseHeadRevisionID: head, control: .whiteBalance(.temperature), value: 5275, companion: 16)
        tracker.update(7000)
        tracker.update(5275)
        #expect(tracker.end() == nil)
        // Escape returns the control and its starting value.
        _ = tracker.begin(kind: .pointer, variantID: variant, baseHeadRevisionID: head, control: .whiteBalance(.tint), value: 16, companion: 5275)
        tracker.update(90)
        let cancelled = tracker.cancel()
        #expect(cancelled?.control == .whiteBalance(.tint) && cancelled?.before == 16 && tracker.active == nil)
        // A gesture on another control has no companion.
        let exposure = tracker.begin(kind: .pointer, variantID: variant, baseHeadRevisionID: head, control: .exposure, value: 0)
        #expect(exposure.gesture.companion == nil)
    }

    // MARK: Recipes the edit path writes

    @MainActor // DurableEditController (and its static `edited`) is main-actor isolated
    @Test("edited(): a white balance change pins the decoder and writes graph 3; the same setting returns the base itself; the values carrier agrees")
    func editedRecipes() throws {
        let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: S05.asset), exposure: .zero)
        #expect(DurableEditController.edited(base, patch: .setWhiteBalance(.asShot, .asShot), pin: Self.pin) == base, "As Shot on As Shot: no change")
        let edited = DurableEditController.edited(base, patch: .setWhiteBalance(Self.custom, .temperature), pin: Self.pin)
        #expect(edited.graphVersion == 3 && edited.providerConfig.isPinned && edited.whiteBalance == Self.custom && edited.exposure == .zero)
        #expect(DurableEditController.edited(edited, patch: .setWhiteBalance(Self.custom, .tint), pin: Self.pin) == edited)
        #expect(String(decoding: try edited.encoded(), as: UTF8.self)
            .contains(#""operations":[{"id":"whiteBalance","params":{"mode":"custom","temperature":5300,"tint":16},"version":1}]"#))
        // Develop hashes its frames with the carrier: the same recipe as the patch.
        #expect(DurableEditController.edited(base, values: DevelopValues(whiteBalance: Self.custom), pin: Self.pin) == edited)
        // Back to As Shot: a new, pinned, graph-3 recipe with no operations (not the baseline's bytes).
        let removed = DurableEditController.edited(edited, patch: .setWhiteBalance(.asShot, .asShot), pin: Self.pin)
        #expect(removed.operations.isEmpty && removed.providerConfig.isPinned && removed.graphVersion == 3 && removed != base)
        #expect(DurableEditController.edited(edited, values: .identity, pin: Self.pin) == removed)
    }

    @Test("Edit intents: a white balance patch; the Auto algorithm only for change auto; other intents are unchanged")
    func intents() throws {
        func intent(_ patch: EditPatch) throws -> String {
            String(decoding: try EditIntents.encode(EditIntents.Edit(
                base: try RevisionID(string: "11111111-1111-4111-8111-111111111111"),
                event: try HistoryEventID(string: "22222222-2222-4222-8222-222222222222"), expectedGeneration: 3,
                gesture: try GestureID(string: "33333333-3333-4333-8333-333333333333"), gestureKind: .pointer,
                newRevision: try RevisionID(string: "44444444-4444-4444-8444-444444444444"), patch: patch, pin: nil,
                recipeHash: FakeDigester.digest(Data("r".utf8)), variant: try VariantID(string: "55555555-5555-4555-8555-555555555555"),
                autoToneAlgorithm: patch.autoToneAlgorithm, autoWhiteBalanceAlgorithm: patch.autoWhiteBalanceAlgorithm
            )), as: UTF8.self)
        }
        let row = try intent(.setWhiteBalance(Self.custom, .temperature))
        #expect(row.contains(#""patch":{"setWhiteBalance":{"change":"temperature","mode":"custom","temperature":5300,"tint":16}}"#))
        #expect(!row.contains("autoWhiteBalanceAlgorithm") && !row.contains("autoToneAlgorithm"))
        let asShot = try intent(.setWhiteBalance(.asShot, .asShot))
        #expect(asShot.contains(#""patch":{"setWhiteBalance":{"change":"asShot","mode":"asShot"}}"#))
        let auto = try intent(.setWhiteBalance(.clamping(mode: .auto, temperature: 4850, tint: 9), .auto))
        #expect(auto.contains(#""autoWhiteBalanceAlgorithm":1"#) && auto.contains(#""mode":"auto""#))
        let exposure = try intent(.setExposure(.clamping(hundredths: 37)))
        #expect(exposure.contains(#""patch":{"setExposure":{"hundredths":37}}"#) && !exposure.contains("WhiteBalance"),
                "the bytes of an exposure intent are what S05 wrote")
    }

    // MARK: The durable path

    @MainActor
    @Test("One revision per white balance gesture; queued Temperature then Tint compose (each patch is the whole setting); menus name the step")
    func queuedGesturesCompose() async throws {
        let (store, service, variant, _, log) = await S09.setUp()
        store.closeGate()
        let warmer = WhiteBalanceSetting.clamping(temperature: 6200, tint: 16)
        let tinted = WhiteBalanceSetting.clamping(temperature: 6200, tint: 30)
        let first = try #require(service.submit(.setWhiteBalance(warmer, .temperature), to: variant, gesture: S05.gesture()))
        let second = try #require(service.submit(.setWhiteBalance(tinted, .tint), to: variant, gesture: S05.gesture(.keyboard)))
        #expect(service.undoStep(for: variant) == HistoryMenuStep(enabled: true, title: "Undo Tint"))
        store.openGate()
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(store.head(variant)?.0 == second.newRevisionID && store.head(variant)?.1 == 2, "two revisions")
        let head = S09.text(store.recipe(second.newRevisionID!))
        #expect(head.contains(#"{"id":"whiteBalance","params":{"mode":"custom","temperature":6200,"tint":30},"version":1}"#), "\(head)")
        #expect(head.contains(#""graphVersion":3"#) && head.contains(#""decoderSelection":"pinned""#))
        #expect(S09.text(store.recipe(first.newRevisionID!)).contains(#""temperature":6200,"tint":16"#))
        #expect(service.predictedRecipe(for: variant)?.whiteBalance == tinted)
        #expect(log.submitted.map(\.kind) == ["edit.whiteBalance", "edit.whiteBalance"] && log.submitted.map(\.label) == ["Temperature", "Tint"])
        #expect(log.submitted.allSatisfy { $0.hundredths == nil })
        #expect(log.acknowledgedKinds == ["edit.whiteBalance", "edit.whiteBalance"])
        let state = try await store.historyState(for: variant)
        #expect(state.undo?.label == "Tint" && state.undo?.target == first.newRevisionID)
    }

    @MainActor
    @Test("White balance keeps exposure and tone and they keep it; a pick and As Shot are single revisions; ⌘Z steps back one command")
    func interleaved() async throws {
        let (store, service, variant, baseline, log) = await S09.setUp()
        let exposure = try #require(service.submit(.setExposure(.clamping(hundredths: 50)), to: variant, gesture: S05.gesture()))
        let balance = try #require(service.submit(.setWhiteBalance(Self.custom, .picker), to: variant, gesture: S05.gesture(.command)))
        let whites = try #require(service.submit(.setTone(.whites, 9), to: variant, gesture: S05.gesture()))
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        let head = S09.text(store.recipe(whites.newRevisionID!))
        #expect(head.contains(#""operations":[{"id":"whiteBalance","params":{"mode":"custom","temperature":5300,"tint":16},"version":1},{"id":"exposure","params":{"ev":0.5},"version":1},{"id":"basicTone""#),
                "canonical order whatever order the edits were made in: \(head)")
        #expect(log.submitted.map(\.label) == ["Exposure", "White Balance (picker)", "Whites"])
        // As Shot removes the operation in one revision and keeps the rest.
        let asShot = try #require(service.submit(.setWhiteBalance(.asShot, .asShot), to: variant, gesture: S05.gesture(.command)))
        #expect(service.undoStep(for: variant).title == "Undo White Balance: As Shot")
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        let removed = S09.text(store.recipe(asShot.newRevisionID!))
        #expect(!removed.contains("whiteBalance") && removed.contains(#""ev":0.5"#) && removed.contains(#""whites":9"#), "\(removed)")
        #expect(store.head(variant)?.1 == 4, "four commands, four revisions")
        // ⌘Z: back to the pick's setting; then past Whites and the pick to the exposure-only recipe.
        service.undo(variant)
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(service.predictedRecipe(for: variant)?.whiteBalance == Self.custom && store.head(variant)?.0 == whites.newRevisionID)
        service.undo(variant)
        service.undo(variant)
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(store.head(variant)?.0 == exposure.newRevisionID && service.predictedRecipe(for: variant)?.whiteBalance == .asShot)
        #expect(store.head(variant)?.0 != balance.newRevisionID && store.head(variant)?.0 != baseline)
    }

    @MainActor
    @Test("A white balance gesture is checkpointed with its transient recipe; the commit writes exactly that recipe and removes the checkpoint")
    func gestureCheckpoint() async throws {
        let store = FakeEditStore()
        let variant = VariantID()
        let baseline = store.addVariant(variant, asset: S05.asset, recipe: S05.baselineBytes())
        let clock = TestClock()
        let service = DurableEditController(services: DurableEditController.Services(codec: FakeRecipeCodec(), digester: FakeDigester(), now: { clock.now }))
        service.catalogChanged(store: store, writable: true)
        #expect(await S05.waitUntil { service.isReady })
        service.prepare(S05.record(variant, head: baseline))
        let gesture = S05.gesture()
        let final = WhiteBalanceSetting.clamping(temperature: 6800, tint: 16)
        service.gestureChanged(gesture.gestureID, variantID: variant, patch: .setWhiteBalance(.clamping(temperature: 6000, tint: 16), .temperature),
                               pin: gesture.pin)
        #expect(service.saveState == .saving(pending: 0, waitingForDisk: false))
        clock.advance(1.1)
        service.gestureChanged(gesture.gestureID, variantID: variant, patch: .setWhiteBalance(final, .temperature), pin: gesture.pin)
        #expect(await S05.waitUntil { store.checkpointCount == 1 })
        let checkpoint = try #require(try await store.recoveryCheckpoints().first)
        let bytes = S09.text(checkpoint.recipe)
        #expect(bytes.contains(#""temperature":6800,"tint":16"#) && bytes.contains(#""graphVersion":3"#) && checkpoint.baseRevisionID == baseline, "\(bytes)")
        _ = service.submit(.setWhiteBalance(final, .temperature), to: variant, gesture: gesture)
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(store.checkpointCount == 0)
        #expect(S09.text(store.recipe(try #require(store.head(variant)).0)) == bytes, "the commit writes exactly the checkpointed recipe")
    }

    @MainActor
    @Test("Launch recovery restores the checkpointed value and names the step: 'Recovered White Balance' from As Shot, the row from an explicit setting")
    func recoveryLabel() async throws {
        for (start, change, expected) in [
            (WhiteBalanceSetting.asShot, WhiteBalanceSetting.clamping(temperature: 6800, tint: 16), "Recovered White Balance (not saved before quit)"),
            (Self.custom, WhiteBalanceSetting.clamping(temperature: 6800, tint: 16), "Recovered Temperature (not saved before quit)"),
            (Self.custom, WhiteBalanceSetting.clamping(temperature: 5300, tint: 40), "Recovered Tint (not saved before quit)"),
        ] {
            let store = FakeEditStore()
            let variant = VariantID()
            let base = DurableEditController.edited(DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: S05.asset), exposure: .zero),
                                                    patch: .setWhiteBalance(start, .picker), pin: Self.pin)
            let head = store.addVariant(variant, asset: S05.asset, recipe: try RecipeEncoder.encode(base))
            let recipe = DurableEditController.edited(base, patch: .setWhiteBalance(change, .temperature), pin: Self.pin)
            let bytes = try RecipeEncoder.encode(recipe)
            _ = try await store.writeCheckpoint(GestureCheckpoint(
                gestureID: GestureID(), variantID: variant, baseRevisionID: head, baseGeneration: .initial, checkpointSequence: 1,
                recipe: bytes, recipeHash: FakeDigester.digest(bytes), recordedAtMilliseconds: 0
            ))
            let service = DurableEditController(services: DurableEditController.Services(codec: FakeRecipeCodec(), digester: FakeDigester()))
            service.catalogWillChange()
            service.catalogChanged(store: store, writable: true)
            #expect(await S05.waitUntil { service.isReady })
            let state = try await store.historyState(for: variant)
            #expect(state.undo?.label == expected && state.undo?.target == head, "⌘Z removes it: \(state.undo?.label ?? "none")")
            #expect(S09.text(state.headRecipe) == String(decoding: bytes, as: UTF8.self) && store.checkpointCount == 0,
                    "the relaunch renders exactly the checkpointed value; a drag approximation is never persisted")
        }
    }

    // MARK: The coordinator: materialization per provider overrides

    static func record(recipe: DevelopRecipe? = nil, sourceTag: String = "active") -> DevelopSourceRecord {
        let asset = AssetID()
        let head = recipe.map { DevelopRecipe(sourceAssetID: asset, providerConfig: $0.providerConfig, exposure: $0.exposure,
                                              basicTone: $0.basicTone, graphVersion: $0.graphVersion, whiteBalance: $0.whiteBalance) }
            ?? DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero)
        let bytes = (try? RecipeEncoder.encode(head)) ?? Data()
        return DevelopSourceRecord(
            variantID: VariantID(), assetID: asset, sourceHash: FakeDigester.digest(Data(sourceTag.utf8)), rootID: SourceRootID(),
            relativePath: "a/IMG_1.CR3", orientation: 1, declaredWidth: 6960, declaredHeight: 4640, verifiedSize: 1000,
            verifiedModificationNanoseconds: 42, availability: .available, headRevisionID: RevisionID(), headRecipe: bytes,
            headRecipeHash: FakeDigester.digest(bytes), make: "Canon", model: "Canon EOS R7", recipe: head
        )
    }

    static func context(_ values: DevelopValues, generation: Int64 = 1) -> DevelopOpenContext {
        DevelopOpenContext(generation: generation, values: values,
                           view: ViewTransform(zoom: .fit, center: .center, canvasPixelWidth: 1840, canvasPixelHeight: 1228),
                           display: .sRGBFallback, catalogID: CatalogID(), inputTimestamp: nil)
    }

    static func coordinator(_ service: OverrideRenderService, _ events: S08EventLog) -> DevelopRenderCoordinator {
        DevelopRenderCoordinator(
            service: service, resolve: { _, path in URL(fileURLWithPath: "/fake/\(path)") }, fileAccess: FactsFileAccess(size: 1000, mtime: 42),
            deliver: { event in events.append(event) }
        )
    }

    static func handle(_ record: DevelopSourceRecord) -> RawSourceHandle {
        RawSourceHandle(url: URL(fileURLWithPath: "/fake/a/IMG_1.CR3"), sourceHash: record.sourceHash!, orientation: .up, declaredWidth: 6960,
                        declaredHeight: 4640, cameraModel: "Canon EOS R7")
    }

    @Test("Opening a photo whose head has a white balance materializes the surface of that decode configuration, not As Shot")
    func openWithWhiteBalance() async throws {
        let service = OverrideRenderService()
        let events = S08EventLog()
        let coordinator = Self.coordinator(service, events)
        let record = Self.record()
        let values = DevelopValues(whiteBalance: Self.custom)
        await coordinator.open(record, context: Self.context(values))
        try await events.waitFor { !$0.fitReady.isEmpty }
        let base = service.baseInspection(Self.handle(record))
        let wanted = try service.resolvedInspection(base, overrides: values.providerOverrides).configHash
        #expect(events.snapshot().fitReady == [wanted] && wanted != base.configHash)
        #expect(service.calls.withLock { $0.materialized.map(\.config) } == [wanted], "one decode, with the white balance")
        // The inspection reported to Develop is the base one: its controls are the As-Shot read-back.
        #expect(events.snapshot().inspections.last??.configHash == base.configHash)
        #expect(events.snapshot().inspections.last??.inspection.whiteBalanceSupport == .supported)
        // As Shot opens the base configuration, exactly as before S08.
        let plain = Self.record(sourceTag: "plain")
        await coordinator.open(plain, context: Self.context(.identity, generation: 2))
        try await events.waitFor { $0.fitReady.count == 2 }
        #expect(events.snapshot().fitReady.last == service.baseInspection(Self.handle(plain)).configHash)
        #expect(service.calls.withLock { $0.dragEnded } == 2, "every open releases a drag session of the previous photo")
    }

    @Test("A white balance change re-materializes and announces the new surface; a superseded one is cancelled and never announced; undo is a cache hit")
    func rematerialize() async throws {
        let service = OverrideRenderService()
        let events = S08EventLog()
        let coordinator = Self.coordinator(service, events)
        let record = Self.record()
        await coordinator.open(record, context: Self.context(.identity))
        try await events.waitFor { $0.fitReady.count == 1 }
        let base = service.baseInspection(Self.handle(record))
        func hash(_ setting: WhiteBalanceSetting) throws -> SHA256Digest? {
            try service.resolvedInspection(base, overrides: DevelopValues(whiteBalance: setting).providerOverrides).configHash
        }
        let first = WhiteBalanceSetting.clamping(temperature: 5300, tint: 16)
        let second = WhiteBalanceSetting.clamping(temperature: 5400, tint: 16)
        // Two changes in a row while decodes are slow: only the newer one is announced.
        service.holdDecodes.withLock { $0 = true }
        await coordinator.materialize(DevelopValues(whiteBalance: first), generation: 1)
        try await waitUntil { service.calls.withLock { $0.materialized.count } == 2 }
        await coordinator.materialize(DevelopValues(whiteBalance: second), generation: 1)
        try await waitUntil { service.calls.withLock { $0.materialized.count } == 3 }
        service.holdDecodes.withLock { $0 = false }
        try await events.waitFor { $0.fitReady.count == 2 }
        try await waitUntil { service.calls.withLock { $0.cancelled } == 1 }
        let firstHash = try hash(first)
        let secondHash = try hash(second)
        #expect(events.snapshot().fitReady.last == secondHash)
        #expect(!events.snapshot().fitReady.contains(firstHash), "the superseded decode was cancelled, never announced")
        #expect(service.calls.withLock { $0.materialized.map(\.priority) }.allSatisfy { $0 == .activeFit })
        // Undo to As Shot: the surface is still there; it is announced again without a state change.
        await coordinator.materialize(.identity, generation: 1)
        try await events.waitFor { $0.fitReady.count == 3 }
        #expect(events.snapshot().fitReady.last == base.configHash)
        #expect(service.hasFitSurface(for: Self.handle(record), overrides: DevelopValues(whiteBalance: second).providerOverrides))
        #expect(!service.hasFitSurface(for: Self.handle(record), overrides: DevelopValues(whiteBalance: first).providerOverrides))
        // 100 % uses the surface of the shown overrides.
        await coordinator.materialize(DevelopValues(whiteBalance: second), generation: 1)
        try await events.waitFor { $0.fitReady.count == 4 }
        await coordinator.enterFullResolution(generation: 1, visible: PixelRect(x: 0, y: 0, width: 100, height: 100))
        try await waitUntil { service.calls.withLock { $0.full.count } == 1 }
        let fullHash = try #require(secondHash)
        #expect(service.calls.withLock { $0.full } == [fullHash])
    }

    @Test("A provider without white balance refuses the override: the open and the re-materialization report a failed state, never an As-Shot decode")
    func providerWithoutWhiteBalance() async throws {
        let service = OverrideRenderService(supportsWhiteBalance: false)
        let events = S08EventLog()
        let coordinator = Self.coordinator(service, events)
        let record = Self.record()
        await coordinator.open(record, context: Self.context(DevelopValues(whiteBalance: Self.custom)))
        try await events.waitFor { log in log.states.contains { $0 == .failed(.unsupportedOperation) } }
        #expect(service.calls.withLock { $0.materialized.isEmpty }, "nothing was decoded without the operation")
        #expect(events.snapshot().fitReady.isEmpty)
        #expect(events.snapshot().inspections.last??.inspection.whiteBalanceSupport.isSupported == false)
        // As Shot on the same provider renders as always.
        await coordinator.open(record, context: Self.context(.identity, generation: 2))
        try await events.waitFor { $0.fitReady.count == 1 }
        await coordinator.materialize(DevelopValues(whiteBalance: Self.custom), generation: 2)
        try await events.waitFor { log in log.states.filter { $0 == .failed(.unsupportedOperation) }.count == 2 }
        #expect(service.calls.withLock { $0.materialized.count } == 1)
        let text = DevelopStatusText.coverage(state: .failed(.unsupportedOperation), inspection: nil, record: record)
        #expect(text.hasPrefix("Not rendered: this photo's edits use a setting its decoder cannot apply"))
        // S08 review: with the operation the error carried, the line names what was refused.
        let named = DevelopStatusText.coverage(state: .failed(.unsupportedOperation), inspection: nil, record: record, refusedOperation: "whiteBalance")
        #expect(named.hasPrefix("Not rendered: this photo's edits use a setting its decoder cannot apply (white balance: ")
            && !named.contains("noise reduction"), "the white balance refusal says white balance only: \(named)")
        let noise = DevelopStatusText.coverage(state: .failed(.unsupportedOperation), inspection: nil, record: record, refusedOperation: "noiseReduction")
        #expect(noise.contains("(noise reduction that this file's decoder does not offer)") && !noise.contains("white balance"),
                "a noise reduction refusal never says white balance: \(noise)")
        #expect(DevelopStatusText.coverage(state: .failed(.unsupportedOperation), inspection: nil, record: record, refusedOperation: "sharpen") == text,
                "an operation without a provider stage keeps the general text")
        #expect(DevelopStatusText.coverage(state: .failed(.resourceUnavailable), inspection: nil, record: record, refusedOperation: "whiteBalance")
            == DevelopStatusText.coverage(state: .failed(.resourceUnavailable), inspection: nil, record: record), "only this state uses it")
    }

    @Test("At gesture end a pending drag tick is dropped and the drag session released; a settled request is never dropped")
    func dragEnd() async throws {
        let service = OverrideRenderService()
        service.holdRenders.withLock { $0 = true }
        let events = S08EventLog()
        let coordinator = Self.coordinator(service, events)
        let record = Self.record()
        func request(_ sequence: UInt64, _ interaction: RenderInteraction) -> RenderRequest {
            RenderRequest(variantID: record.variantID, generation: 1, sequence: sequence, source: Self.handle(record),
                          values: DevelopValues(whiteBalance: .clamping(temperature: 5000 + Int(sequence), tint: 0)),
                          recipeHash: FakeDigester.digest(Data("r\(sequence)".utf8)), quality: .fit,
                          view: ViewTransform(zoom: .fit, center: .center, canvasPixelWidth: 100, canvasPixelHeight: 100), region: nil,
                          diagnostic: .none, display: .sRGBFallback, inputTimestamp: nil, interaction: interaction)
        }
        let ticks = (1...3).map { request(UInt64($0), .providerDrag) }
        await coordinator.render(ticks[0])
        try await waitUntil { service.calls.withLock { $0.renderStarted.count } == 1 }
        await coordinator.render(ticks[1])
        await coordinator.render(ticks[2]) // coalesced: replaces the pending tick
        try await events.waitFor { $0.superseded == [ticks[1].requestID] }
        await coordinator.endProviderDrag()
        try await events.waitFor { $0.superseded == [ticks[1].requestID, ticks[2].requestID] }
        #expect(service.calls.withLock { $0.dragEnded } == 1)
        service.holdRenders.withLock { $0 = false }
        try await Task.sleep(for: .milliseconds(100))
        #expect(service.calls.withLock { $0.renderStarted.map(\.interaction) } == [.providerDrag], "the dropped tick never started")
        // A pending settled request survives the end of a drag.
        service.holdRenders.withLock { $0 = true }
        let running = request(10, .settled), pending = request(11, .settled)
        await coordinator.render(running)
        try await waitUntil { service.calls.withLock { $0.renderStarted.count } == 2 }
        await coordinator.render(pending)
        await coordinator.endProviderDrag()
        service.holdRenders.withLock { $0 = false }
        try await waitUntil { service.calls.withLock { $0.renderStarted.count } == 3 }
        #expect(service.calls.withLock { $0.renderStarted.last?.id } == pending.requestID)
        #expect(request(1, .settled).interaction == .settled && RenderRequest(
            variantID: record.variantID, generation: 1, source: Self.handle(record), values: .identity, recipeHash: FakeDigester.digest(Data()),
            quality: .fit, view: ViewTransform(zoom: .fit, center: .center, canvasPixelWidth: 1, canvasPixelHeight: 1), region: nil,
            diagnostic: .none, display: .sRGBFallback, inputTimestamp: nil
        ).interaction == .settled, "settled is the default: every S04–S09 request is unchanged")
    }

    @MainActor // DurableEditController.edited is main-actor isolated
    @Test("Prefetch decodes a neighbor with its own head white balance")
    func prefetchWithOverrides() async throws {
        let service = OverrideRenderService()
        let events = S08EventLog()
        let coordinator = Self.coordinator(service, events)
        await coordinator.open(Self.record(), context: Self.context(.identity))
        try await events.waitFor { $0.fitReady.count == 1 }
        // S04b: a neighbor is prefetched only with its pinned decoder, so the pin is the one this fake file offers (8).
        let neighborRecipe = DurableEditController.edited(DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: AssetID()), exposure: .zero),
                                                          patch: .setWhiteBalance(Self.custom, .temperature),
                                                          pin: DecoderPin(providerID: "apple.cirawfilter", decoderVersion: "8"))
        let neighbor = Self.record(recipe: neighborRecipe, sourceTag: "neighbor")
        await coordinator.setNeighbors([neighbor])
        try await events.waitFor(timeout: 5) { $0.prefetched == 1 }
        let base = service.baseInspection(Self.handle(neighbor))
        let wanted = try service.resolvedInspection(base, overrides: neighborRecipe.values.providerOverrides).configHash
        let prefetched = service.calls.withLock { $0.materialized.filter { $0.priority == .prefetch }.map(\.config) }
        let wantedHash = try #require(wanted)
        #expect(prefetched == [wantedHash] && wanted != base.configHash)
    }

    // MARK: Presentation and labels

    @Test("C1 with the drag preview: it shows for its recipe, never replaces an exact frame of the same state, and the exact frame replaces it")
    func approximationRule() {
        let variant = VariantID()
        let hash = FakeDigester.digest(Data("recipe".utf8)), other = FakeDigester.digest(Data("other".utf8))
        func frame(_ approximation: FrameApproximation, recipe: SHA256Digest = hash, quality: RenderQuality = .fit) -> FrameIdentity {
            FrameIdentity(variantID: variant, generation: 4, recipeHash: recipe, diagnostic: .none, displaySpaceID: "sRGB", quality: quality,
                          approximation: approximation)
        }
        let state = PresentationState(variantID: variant, generation: 4, recipeHash: hash, diagnostic: .none, displaySpaceID: "sRGB")
        #expect(PresentationRule.decide(frame(.scale), current: state, onScreen: nil) == .present)
        #expect(PresentationRule.decide(frame(.scale), current: state, onScreen: frame(.none, recipe: other)) == .present,
                "a drag tick replaces the frame of the previous value")
        #expect(PresentationRule.decide(frame(.scale), current: state, onScreen: frame(.scale)) == .present, "the newer tick of the same value")
        #expect(PresentationRule.decide(frame(.none), current: state, onScreen: frame(.scale)) == .present, "the exact frame replaces the preview")
        #expect(PresentationRule.decide(frame(.scale), current: state, onScreen: frame(.none)) == .reject(.lowerQuality),
                "a late drag tick never replaces the exact frame of the same state")
        #expect(PresentationRule.decide(frame(.scale), current: state, onScreen: frame(.none, quality: .full)) == .reject(.lowerQuality))
        #expect(PresentationRule.decide(frame(.scale, recipe: other), current: state, onScreen: nil) == .reject(.wrongRecipe),
                "a preview of another value is as stale as any other frame")
        #expect(PresentationRule.decide(frame(.none), current: state, onScreen: frame(.none)) == .present, "S04's rule is unchanged")
    }

    @Test("The drag strategy: A2 is selected; scales, labels and the predeclared E-WB-DRAG budgets")
    func dragStrategy() {
        #expect(ProviderDragStrategy.selected.arm == .exactHalfCanvas && ProviderDragStrategy.selected.description == "A2")
        let a = ProviderDragStrategy(arm: .exactCanvas), a2 = ProviderDragStrategy(arm: .exactHalfCanvas), a2d = ProviderDragStrategy(arm: .exactHalfCanvasDraft)
        #expect(a.linearDivisor == 1 && a2.linearDivisor == 2 && a2d.linearDivisor == 2)
        #expect(!a.draftMode && !a2.draftMode && a2d.draftMode)
        #expect([a, a2, a2d].allSatisfy { $0.approximation == .scale }, "every drag frame is replaced by the exact frame")
        // The acceptance layout: an 1840 px fit frame of a 6960 px R7 frame.
        #expect(abs(a.scale(canvasLongEdge: 1840, nativeLongEdge: 6960) - 1840.0 / 6960) < 1e-12)
        #expect(abs(a2.scale(canvasLongEdge: 1840, nativeLongEdge: 6960) - 920.0 / 6960) < 1e-12)
        #expect(a2.scale(canvasLongEdge: 4000, nativeLongEdge: 1000) == 1, "never above the native size")
        #expect(a2.scale(canvasLongEdge: 40, nativeLongEdge: 6960) == 64.0 / 6960, "never below 64 px")
        #expect(a2.scale(canvasLongEdge: 100, nativeLongEdge: 0) == 1)
        #expect(Set(ProviderDragStrategy.Arm.allCases.map(\.rawValue)) == ["A", "A2", "A2d"])
        #expect(a2.frameLabel.contains("half the canvas resolution") && a.frameLabel.contains("canvas resolution"))
        // q01-wb-drag-experiment.md section 5 (predeclared; never changed after a run).
        #expect(ProviderDragStrategy.inputToFrameP95BudgetMilliseconds == 50 && ProviderDragStrategy.imageUpdateIntervalP95BudgetMilliseconds == 33.3)
        #expect(ProviderDragStrategy.peakFootprintBudgetBytes == 3 << 30 && ProviderDragStrategy.refinementP95BudgetSeconds == 1.5)
    }

    @Test("Picking: the provider's floats become Custom integers, rounded half away from zero; a range end is reported; messages")
    func pickRounding() {
        let picked = WhiteBalanceSetting.fromPick(temperature: 5310.36376953125, tint: 8.747421264648438)
        #expect(picked.setting == .clamping(temperature: 5310, tint: 9) && !picked.clamped && picked.setting.mode == .custom)
        #expect(WhiteBalanceSetting.fromPick(temperature: 6543.5, tint: -0.5).setting == .clamping(temperature: 6544, tint: -1))
        let low = WhiteBalanceSetting.fromPick(temperature: 1500, tint: 16)
        #expect(low.setting.temperature == 2000 && low.clamped)
        let high = WhiteBalanceSetting.fromPick(temperature: 61000, tint: 200)
        #expect(high.setting == .clamping(temperature: 50000, tint: 150) && high.clamped)
        #expect(WhiteBalanceSetting.fromPick(temperature: .nan, tint: .infinity).clamped, "a non-finite read-back never becomes a silent value")
        #expect(WhiteBalanceSetting.limitReachedNote == "White balance limit reached")
        #expect(WhiteBalancePickRejection.clipped.message == "Can't set white balance from a clipped area")
        #expect(WhiteBalancePickRejection.tooDark.message == "Too dark to measure")
        #expect(WhiteBalancePickRejection.allCases.count == 3)
    }

    @Test("Labels: the coverage line states the white balance scale for a provider that has one; the updating label")
    func labels() {
        let record = S04DevelopTests.record(model: "Canon EOS R7")
        let service = OverrideRenderService()
        let handle = RawSourceHandle(url: URL(fileURLWithPath: "/fake/a.CR3"), sourceHash: S04DevelopTests.recipe1, orientation: .up,
                                     declaredWidth: 6960, declaredHeight: 4640, cameraModel: "Canon EOS R7")
        let raw = DevelopStatusText.coverage(state: .decodable, inspection: service.baseInspection(handle), record: record)
        #expect(raw.contains("White balance: Apple RAW neutral (Kelvin/tint on Apple's scale)") && raw.contains("Apple RAW decoder 8"))
        #expect(raw.hasSuffix(DevelopStatusText.coverageCaveat), "the caveat stays last")
        let rendered = DevelopStatusText.coverage(state: .decodable, inspection: OverrideRenderService(supportsWhiteBalance: false).baseInspection(handle),
                                                  record: record)
        #expect(!rendered.contains("White balance"), "no white balance claim for a provider without the controls")
        #expect(DevelopStatusText.coverage(state: .decodable, inspection: S04DevelopTests.inspection(), record: record).contains("Apple native color"))
        #expect(DevelopStatusText.updatingWhiteBalance == "Updating…")
        let details = DevelopStatusText.coverageDetails(inspection: OverrideRenderService(supportsWhiteBalance: false).baseInspection(handle), record: record)
        #expect(details.contains(WhiteBalanceSupport.notRawReason))
    }
}

/// The coordinator's events for the S08 tests: the configuration hash of every announced surface.
final class S08EventLog: Sendable {
    struct Snapshot {
        var fitReady: [SHA256Digest?] = []
        var states: [DevelopSourceState] = []
        var inspections: [SourceInspection?] = []
        var superseded: [UUID] = []
        var prefetched = 0
    }

    private let log = Protected(Snapshot())

    func append(_ event: DevelopEvent) {
        log.withLock { log in
            switch event {
            case let .sourceState(_, _, state, inspection, _):
                log.states.append(state)
                if inspection != nil { log.inspections.append(inspection) }
            case let .fitReady(_, _, descriptor): log.fitReady.append(descriptor.sourceConfigHash)
            case .superseded(let request): log.superseded.append(request.requestID)
            case .prefetched: log.prefetched += 1
            default: break
            }
        }
    }

    func snapshot() -> Snapshot { log.withLock { $0 } }

    func waitFor(timeout: Double = 5, _ condition: @escaping @Sendable (Snapshot) -> Bool) async throws {
        try await waitUntil(timeout: timeout) { condition(self.snapshot()) }
    }
}
