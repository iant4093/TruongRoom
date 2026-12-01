import Foundation
import PhotoContracts
import PhotoDomain
@testable import PhotoApplication
import Testing

/// ADR-101 in the application: the import's decision (a camera RAW's baseline records the policy; a
/// rendered file records nothing) and the Lens panel's "Built-in" row.
@Suite("ADR-101 built-in lens correction: import decision and panel row")
struct ADR101BuiltInLensTests {
    static func metadata(make: String?, model: String?, kind: SourceMediaKind = .raw, facts: EmbeddedLensFacts? = nil) -> SourceImageMetadata {
        var metadata = SourceImageMetadata(
            width: 6000, height: 4000, orientation: 1, orientationInvalid: false, captureTime: nil, captureOffset: nil, make: make, model: model,
            lensModel: nil, lensMake: nil, focalLength: nil, fNumber: nil, exposureTime: nil, iso: nil,
            typeIdentifier: kind == .raw ? "com.sony.arw-raw-image" : "public.jpeg", mediaKind: kind
        )
        metadata.embeddedLens = facts
        return metadata
    }

    @Test("Import: a RAW records the policy's decision; a rendered file records none; Lightroom's Camera Settings turns it on")
    func importDecision() {
        let sony = ImportCoordinator.builtInLensCorrection(for: Self.metadata(make: "SONY", model: "ILCE-6000",
                                                                              facts: EmbeddedLensFacts(format: .tiff, sonyDistortionCorrection: 17)))
        #expect(sony == BuiltInLensCorrection(enabled: false, policy: 2, rule: "sonyInterchangeable"))
        let r7 = ImportCoordinator.builtInLensCorrection(for: Self.metadata(make: "Canon", model: "Canon EOS R7"))
        #expect(r7 == BuiltInLensCorrection(enabled: false, policy: 2, rule: "notCovered"), "no facts read (CR3): model rules only")
        let fuji = ImportCoordinator.builtInLensCorrection(for: Self.metadata(make: "FUJIFILM", model: "X-H1",
                                                                              facts: EmbeddedLensFacts(format: .raf, fujifilmGeometryNonZero: true)))
        #expect(fuji?.enabled == true && fuji?.rule == "fujifilmGeometry")
        #expect(ImportCoordinator.builtInLensCorrection(for: Self.metadata(make: "SONY", model: "ILCE-6000", kind: .rendered)) == nil)
        let lightroom = ImportCoordinator.builtInLensCorrection(for: Self.metadata(make: "SONY", model: "ILCE-7M3"),
                                                                lightroomLensProfileName: "Camera Settings")
        #expect(lightroom?.rule == "lightroomCameraSettings" && lightroom?.enabled == true && lightroom?.verified == false)
    }

    @Test("Panel row: applied/off as Lightroom, unverified labels, an earlier process, and no row for a rendered file")
    func panelRow() {
        let supportedOn = LensCorrectionState(supported: true, enabled: true)
        let unsupported = LensCorrectionState(supported: false, enabled: true)
        let fuji = BuiltInLensCorrection(enabled: true, policy: 1, rule: "fujifilmGeometry")
        let nikonOptional = BuiltInLensCorrection(enabled: true, policy: 1, rule: "nikonZOptional")
        let sony = BuiltInLensCorrection(enabled: false, policy: 1, rule: "sonyInterchangeable")
        let r7 = BuiltInLensCorrection(enabled: false, policy: 1, rule: "notCovered")
        #expect(LensStatusText.builtInLine(recorded: fuji, decoder: supportedOn, sourceIsRaw: true)
            == "Built-in lens correction (camera data) — applied, as Lightroom")
        #expect(LensStatusText.builtInLine(recorded: nikonOptional, decoder: supportedOn, sourceIsRaw: true)
            == "Built-in lens correction (camera data) — applied, as Lightroom · unverified")
        #expect(LensStatusText.builtInLine(recorded: sony, decoder: supportedOn, sourceIsRaw: true)
            == "Built-in lens correction (camera data) — off, as Lightroom")
        #expect(LensStatusText.builtInLine(recorded: r7, decoder: unsupported, sourceIsRaw: true) == "Built-in lens correction: none for this file")
        #expect(LensStatusText.builtInLine(recorded: nil, decoder: supportedOn, sourceIsRaw: true)
            == "Built-in lens correction (camera data) — applied by the decoder's default (earlier process)")
        #expect(LensStatusText.builtInLine(recorded: nil, decoder: unsupported, sourceIsRaw: true) == nil)
        #expect(LensStatusText.builtInLine(recorded: fuji, decoder: supportedOn, sourceIsRaw: false) == nil)
        #expect(LensStatusText.builtInValue(recorded: sony, decoder: supportedOn)
            == "recorded=off rule=sonyInterchangeable policy=1 verified=yes supported=yes applied=no")
        #expect(LensStatusText.builtInValue(recorded: nil, decoder: supportedOn) == "recorded=none supported=yes applied=yes")
        #expect(LensStatusText.builtInValue(recorded: fuji, decoder: nil).hasSuffix("supported=unknown applied=unknown"))
    }
}

/// ADR-101 for Lightroom catalog imports (batch B1-I): the imported state records the decision.
@Suite("ADR-101 Lightroom catalog import records the policy's decision")
struct ADR101LightroomImportTests {
    @Test("LightroomImportPlanner.recipe records the built-in lens correction in the provider configuration")
    func plannerRecords() throws {
        let decision = BuiltInLensCorrection(enabled: false, policy: 1, rule: "sonyInterchangeable")
        let recipe = try LightroomImportPlanner.recipe(
            assetID: AssetID(), kind: .raw, delta: PresetRecipeDelta(exposure: try ExposureValue(hundredths: 50)), builtInLensCorrection: decision
        )
        #expect(recipe.providerConfig.builtInLensCorrection == decision && recipe.exposure.hundredths == 50)
        #expect(try LightroomImportPlanner.recipe(assetID: AssetID(), kind: .raw, delta: .empty).providerConfig.builtInLensCorrection == nil)
        #expect(try LightroomImportPlanner.recipe(assetID: AssetID(), kind: .rendered, delta: .empty, builtInLensCorrection: decision)
            .providerConfig.builtInLensCorrection == nil, "a rendered file never records one")
    }
}

/// ADR-100.1 / ADR-101: Update to Current Process over the in-memory store (the real job and edit service).
@Suite("ADR-100.1 Update to Current Process: one batch, one step each, earlier photos only", .serialized)
struct ADR100ProcessUpdateJobTests {
    typealias Sync = S20aSyncServiceTests

    final class FakeInputs: ProcessInputsResolving, @unchecked Sendable {
        let unavailable: Set<VariantID>
        init(unavailable: Set<VariantID>) { self.unavailable = unavailable }
        func processInputs(for variantID: VariantID, steps: [ProcessUpdateStep]) async -> ProcessUpdateInputs? {
            guard !unavailable.contains(variantID) else { return nil }
            return ProcessUpdateInputs(embeddedLens: EmbeddedLensPolicy.Input(make: "SONY", model: "ILCE-6000", facts: EmbeddedLensFacts(format: .tiff)))
        }
    }

    @MainActor
    @Test("Earlier photos get 'Update to Current Process' with the policy recorded and the decoder pinned; current ones are unchanged; an unavailable original is skipped; one Library undo entry")
    func batch() async throws {
        let store = FakeEditStore()
        let photos = Sync.photos(store, 3)
        let current = try RecipeEncoder.encode(BaselineRecipe(sourceAssetID: Sync.asset, providerConfig: .baseline(
            for: .raw, builtInLensCorrection: BuiltInLensCorrection(enabled: false, policy: EmbeddedLensPolicy.currentVersion, rule: "notCovered")
        )))
        store.forceHead(photos[1], recipe: current, label: "Import")
        let service = await Sync.ready(store)
        let job = ProcessUpdateBatchJob(edits: service, codec: S20aCodec(), digester: FakeDigester(), inputs: FakeInputs(unavailable: [photos[2]]))
        let batch = try #require(job.start(targets: photos, scope: .selection))
        #expect(await S05EditServiceTests.waitUntil { !job.isRunning && service.pendingCount == 0 })
        let header = try #require(store.header(of: batch))
        #expect(header.kind == "develop.updateProcess" && header.label == "Update to Current Process (3 Photos)" && header.targetCount == 3)
        #expect(store.items(of: batch).map(\.status) == [.applied, .unchanged, .skipped])
        #expect(store.allRecordedItems.filter { $0.status == .skipped }.map(\.reason) == [SettingsSkipReason.processInputsUnavailable.rawValue])
        #expect(store.headLabel(photos[0]) == "Update to Current Process")
        let (head, _) = try #require(store.head(photos[0]))
        let updated = try S20aCodec().decode(try #require(store.recipe(head)), ownerAssetID: Sync.asset, context: .read)
        #expect(updated.providerConfig.builtInLensCorrection == BuiltInLensCorrection(enabled: false, policy: 2, rule: "sonyInterchangeable"))
        #expect(updated.providerConfig.isPinned && updated.providerConfig.decoderVersion == "10", "an edit revision pins its decoder")
        #expect(store.headLabel(photos[1]) == "Import" && store.headLabel(photos[2]) != "Update to Current Process")
        #expect(store.libraryLists.undo == [batch], "one Library undo entry")
    }

    @MainActor
    @Test("ADR-103: a version-1 grain photo at the current lens policy gets the grain step without its original (no facts read); slider values kept")
    func grainStep() async throws {
        let store = FakeEditStore()
        let photos = Sync.photos(store, 2)
        let lens = BuiltInLensCorrection(enabled: false, policy: EmbeddedLensPolicy.currentVersion, rule: "notCovered")
        let legacyGrain = try GrainValues(amount: 30, size: 20, roughness: 38, seed: 1_653_368_407, version: 1)
        let legacy = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: Sync.asset, providerConfig: .baseline(for: .raw, builtInLensCorrection: lens)),
                                   exposure: .zero).upgradedToCurrentGraph().with(grain: legacyGrain)
        let currentGrain = legacy.with(grain: legacyGrain.atCurrentProcess)
        store.forceHead(photos[0], recipe: try legacy.encoded(), label: "Import")
        store.forceHead(photos[1], recipe: try currentGrain.encoded(), label: "Import")
        #expect(CurrentProcess.pendingSteps(legacy) == [.grainVersion] && CurrentProcess.pendingSteps(currentGrain).isEmpty)
        let service = await Sync.ready(store)
        // Both originals are "unavailable": the grain step needs none.
        let job = ProcessUpdateBatchJob(edits: service, codec: FakeRecipeCodec(), digester: FakeDigester(), inputs: FakeInputs(unavailable: Set(photos)))
        let batch = try #require(job.start(targets: photos, scope: .selection))
        #expect(await S05EditServiceTests.waitUntil { !job.isRunning && service.pendingCount == 0 })
        #expect(store.items(of: batch).map(\.status) == [.applied, .unchanged])
        let (head, _) = try #require(store.head(photos[0]))
        let updated = try FakeRecipeCodec().decode(try #require(store.recipe(head)), ownerAssetID: Sync.asset, context: .read)
        #expect(updated.grain == (try GrainValues(amount: 30, size: 20, roughness: 38, seed: GrainSeed.lightroomLike, version: GrainValues.algorithmVersion)))
        #expect(updated.providerConfig.builtInLensCorrection == lens && store.headLabel(photos[0]) == "Update to Current Process")
    }
}
