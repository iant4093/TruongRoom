import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoApplication

/// INT-2 (orchestrator decisions 2026-10-03, rehearsal items 8 and 9) against the in-memory store:
/// Library ⌘[ / ⌘] and Photo ▸ Flip go through S16's `LibraryRecipeBatchService` seam, which
/// ``DurableEditController`` now implements with S20a's chunked develop batches (one Library undo
/// step per batch; ADR-061 interleaving; ADR-041 per-item undo checks); and `develop.applyPreset`
/// behaves as a Develop edit everywhere (history, undo, a sync source, a `changedSince` change).
/// The real store is PhotoCatalogTests (INT2DevelopTurnStoreTests).
@Suite("INT-2: Library turns on the develop batch path; presets are Develop edits", .serialized)
struct INT2LibraryTurnTests {
    typealias S05 = S05EditServiceTests
    typealias S20a = S20aSyncServiceTests
    static let asset = S05EditServiceTests.asset

    struct Missing: Error {}

    /// A writable service on the fake store with the codec that reads crops (S16's fields).
    @MainActor
    static func ready(_ store: FakeEditStore, pins: FakePinResolver? = FakePinResolver(version: "10")) async -> DurableEditController {
        let service = DurableEditController(services: DurableEditController.Services(
            codec: FakeRecipeCodec(), digester: FakeDigester(), osRawIdentity: { "26A434" }
        ))
        service.pinResolver = pins
        service.catalogChanged(store: store, writable: true, batchStore: store)
        _ = await S05.waitUntil { service.isReady }
        return service
    }

    static func head(_ store: FakeEditStore, _ variant: VariantID) throws -> DevelopRecipe {
        guard let bytes = store.headRecipe(variant) else { throw Missing() }
        return try FakeRecipeCodec().decode(bytes, ownerAssetID: asset, context: .read)
    }

    static func turns(_ store: FakeEditStore, _ variant: VariantID) -> Int? {
        (try? head(store, variant))?.crop.quarterTurns
    }

    /// Develop's record of a photo's persisted head (read with the crop-aware codec).
    static func record(_ store: FakeEditStore, _ variant: VariantID) throws -> DevelopSourceRecord {
        guard let (head, generation) = store.head(variant), let bytes = store.recipe(head) else { throw Missing() }
        return DevelopSourceRecord(
            variantID: variant, assetID: asset, sourceHash: nil, rootID: SourceRootID(), relativePath: "a.CR3", orientation: 1,
            declaredWidth: 10, declaredHeight: 10, verifiedSize: 1, verifiedModificationNanoseconds: nil, availability: .available,
            headRevisionID: head, headRecipe: bytes, headRecipeHash: FakeDigester.digest(bytes), make: nil, model: nil,
            generation: try VariantGeneration(generation), recipe: try? FakeRecipeCodec().decode(bytes, ownerAssetID: asset, context: .read),
            metadata: store.metadata(variant) ?? .unmarked
        )
    }

    /// A Develop edit (Exposure, pins decoder "9"), acknowledged.
    @MainActor
    static func edit(_ service: DurableEditController, _ store: FakeEditStore, _ variant: VariantID, _ patch: EditPatch,
                     kind: EditGestureKind = .pointer) async throws {
        service.prepare(try record(store, variant))
        _ = service.submit(patch, to: variant, gesture: S05.gesture(kind))
        _ = await S05.waitUntil { service.pendingCount == 0 }
    }

    static func preset(_ name: String = "TV Warm", hundredths: Int = 45) -> PresetApplication {
        PresetApplication(
            presetID: PresetID(), versionID: PresetVersionID(), sourceHash: FakeDigester.digest(Data(name.utf8)), capabilityHash: S22aSupport.capability,
            tableVersion: "crs-fields/1", mode: .full, name: name, appliedRowIDs: ["FT-037"],
            delta: PresetRecipeDelta(exposure: .clamping(hundredths: hundredths))
        )
    }

    // MARK: Library turns (rehearsal item 8)

    @MainActor
    @Test("Library ⌘[ on three photos: one develop.rotateLeft batch, a 'Rotate Left (batch of 3)' step on each photo's own head, one Library undo entry; ⌘Z keeps a photo edited since; ⇧⌘Z reapplies")
    func rotateThreeUndoRedo() async throws {
        let store = FakeEditStore()
        let photos = S20a.photos(store, 3)
        let service = await Self.ready(store)
        let command = LibraryRotateCommand(service: service)
        #expect(command.blockedReason(targetCount: 3) == nil)
        let selection = SelectionSnapshot(variantIDs: photos, focused: photos[0], displayGeneration: 1)
        #expect(command.perform(.rotateLeft, selection: selection))
        #expect(await S05.waitUntil { !service.isDevelopBatchRunning && service.pendingCount == 0 && service.libraryUndo.undo != nil })
        for photo in photos {
            let recipe = try Self.head(store, photo)
            #expect(recipe.crop.quarterTurns == 3 && !recipe.crop.dihedral.flipH, "turned left relative to its own (unturned) head")
            #expect(recipe.graphVersion == DevelopRecipe.currentGraphVersion, "written at the current graph, as Develop's ⌘[ writes it")
            #expect(store.headLabel(photo) == "Rotate Left (batch of 3)")
            #expect(S20aCodec.isPinned(try #require(store.headRecipe(photo))) == "10", "pinned to the photo's own decoder (D4-2)")
            #expect(store.revisionCount(photo) == 2)
        }
        let report = try #require(service.developReport)
        #expect(report.summary == "Rotate finished: 3 applied" && report.kind == .rotateLeft)
        let header = try #require(store.header(of: report.batchID))
        #expect(header.kind == "develop.rotateLeft" && header.label == "Rotate Left (3 Photos)" && header.field == "settings" && header.scope == .selection)
        let value = try #require(try JSONSerialization.jsonObject(with: Data(header.value.utf8)) as? [String: Any])
        #expect(value["items"] as? [String] == ["crop.orientation"] && (value["source"] as? [String: Any])?["kind"] as? String == "relative")
        #expect(service.libraryUndoStep() == HistoryMenuStep(enabled: true, title: "Undo Rotate Left (3 Photos)"))

        // The third photo is edited in Develop afterwards: Library ⌘Z keeps it (ADR-041 per-item check).
        try await Self.edit(service, store, photos[2], .setExposure(.clamping(hundredths: 25)))
        service.undoLibraryBatch()
        #expect(await S05.waitUntil { service.pendingCount == 0 && service.libraryUndo.redo != nil })
        #expect(Self.turns(store, photos[0]) == 0 && Self.turns(store, photos[1]) == 0, "reverted to the unturned heads")
        #expect(Self.turns(store, photos[2]) == 3 && store.exposure(photos[2]) == 25, "changed since: kept, never overwritten")
        #expect(service.batchNotice == "Undo: 1 photo changed since; kept")
        service.redoLibraryBatch()
        #expect(await S05.waitUntil { service.pendingCount == 0 && service.libraryUndo.undo != nil })
        #expect(Self.turns(store, photos[0]) == 3 && Self.turns(store, photos[1]) == 3, "⇧⌘Z reapplies the turn")
        #expect(Self.turns(store, photos[2]) == 3 && store.exposure(photos[2]) == 25)
        #expect(service.batchNotice == "Redo: 1 photo changed since; kept")
    }

    @MainActor
    @Test("A turn composes with each photo's own orientation; Flip Horizontal mirrors the displayed image; Rotate Right four times returns the same crop")
    func turnsAreRelative() async throws {
        let store = FakeEditStore()
        let photos = S20a.photos(store, 2)
        let service = await Self.ready(store)
        // The first photo is already turned right in Develop.
        try await Self.edit(service, store, photos[0], .rotateQuarter(1))
        #expect(Self.turns(store, photos[0]) == 1)
        let command = LibraryRotateCommand(service: service)
        let selection = SelectionSnapshot(variantIDs: photos, focused: photos[0], displayGeneration: 1)
        for expected in [(2, 1), (3, 2), (0, 3)] {
            #expect(command.perform(.rotateRight, selection: selection))
            #expect(await S05.waitUntil { !service.isDevelopBatchRunning && service.pendingCount == 0 })
            #expect(Self.turns(store, photos[0]) == expected.0 && Self.turns(store, photos[1]) == expected.1)
        }
        #expect(command.perform(.flipHorizontal, selection: selection))
        #expect(await S05.waitUntil { !service.isDevelopBatchRunning && service.pendingCount == 0 })
        let flipped = try Self.head(store, photos[0])
        #expect(flipped.crop.dihedral == CropValues.identity.dihedral.followed(by: .turns(0, flipH: true)), "mirrored")
        #expect(store.headLabel(photos[0]) == "Flip Horizontal (batch of 2)")
        #expect(service.libraryUndoStep().title == "Undo Flip Horizontal (2 Photos)")
        #expect(service.developReport?.summary == "Flip finished: 2 applied")
    }

    @MainActor
    @Test("Chunks interleave with the user's own commands (ADR-061): a photo edited or given a preset after the turn was issued is kept (changedSince); a photo rated meanwhile keeps its rating and is turned")
    func interleavingRule() async throws {
        let store = FakeEditStore()
        let targets = S20a.photos(store, 6)
        let service = await Self.ready(store)
        service.batchChunkSize = 2
        service.prepare(try Self.record(store, targets[3]))
        service.prepare(try Self.record(store, targets[4]))
        store.closeGate()
        let command = LibraryRotateCommand(service: service)
        #expect(command.perform(.rotateRight, selection: SelectionSnapshot(variantIDs: targets, focused: targets[0], displayGeneration: 1)))
        #expect(await S05.waitUntil { service.pendingCount == 1 }, "the first chunk is queued")
        service.pauseDevelopBatch()
        #expect(service.developProgress?.text == "Paused: Rotating 0 of 6")
        store.openGate()
        #expect(await S05.waitUntil { service.developProgress?.done == 2 && service.pendingCount == 0 }, "the chunk in flight is saved")
        // While it is paused: an Exposure edit, a preset and a rating of targets the batch has not reached.
        _ = try #require(service.submit(.setExposure(.clamping(hundredths: -10)), to: targets[3], gesture: S05.gesture()))
        _ = try #require(service.submit(.applyPreset(Self.preset()), to: targets[4], gesture: S05.gesture(.preset)))
        #expect(await S05.waitUntil(2) { service.pendingCount == 0 && store.exposure(targets[3]) == -10 && store.exposure(targets[4]) == 45 })
        _ = service.setMetadata(.rating(try Rating(4)), on: [targets[5]], scope: .selection)
        #expect(await S05.waitUntil(2) { service.pendingCount == 0 && store.metadata(targets[5])?.rating.stars == 4 })
        service.resumeDevelopBatch()
        #expect(await S05.waitUntil { service.pendingCount == 0 && service.developReport != nil })
        let report = try #require(service.developReport)
        #expect(report.summary == "Rotate finished: 4 applied, 2 changed since; kept")
        #expect(store.items(of: report.batchID).map(\.status) == [.applied, .applied, .applied, .conflict, .conflict, .applied])
        #expect(Self.turns(store, targets[3]) == 0 && store.exposure(targets[3]) == -10, "a later edit is kept")
        #expect(Self.turns(store, targets[4]) == 0 && store.exposure(targets[4]) == 45 && store.headLabel(targets[4]) == "Preset: TV Warm",
                "a preset applied after the turn was issued is a settings change like any Develop edit (item 9)")
        #expect(Self.turns(store, targets[5]) == 1 && store.metadata(targets[5])?.rating.stars == 4, "rated since: turned on its new head")
        #expect(store.allRecordedItems.filter { $0.status == .conflict }.allSatisfy { $0.reason == "changedSince" })
    }

    @MainActor
    @Test("Refusals: a relative source only with its own turn kind; blocked reasons come from the develop batch path (no catalog, a running batch)")
    func refusals() async throws {
        let closed = DurableEditController(services: DurableEditController.Services(codec: FakeRecipeCodec(), digester: FakeDigester(), osRawIdentity: { "26A434" }))
        #expect(LibraryRotateCommand(service: closed).blockedReason(targetCount: 3) == "No catalog is open")
        let store = FakeEditStore()
        let photos = S20a.photos(store, 2)
        let service = await Self.ready(store)
        for request in [
            DevelopBatchRequest(kind: .sync, items: [.cropOrientation], source: .relative(.rotateLeft), targets: photos, scope: .selection),
            DevelopBatchRequest(kind: .rotateRight, items: [.cropOrientation], source: .relative(.rotateLeft), targets: photos, scope: .selection),
            DevelopBatchRequest(kind: .rotateLeft, items: [.cropOrientation], source: .baseline, targets: photos, scope: .selection),
        ] {
            #expect(!request.sourceFitsKind && service.submitDevelopBatch(request) == .refused(reason: "invalidRequest"))
        }
        #expect(store.revisionCount(photos[0]) == 1 && store.revisionCount(photos[1]) == 1, "nothing changed")
        store.closeGate()
        #expect(service.submitTurn(.rotateLeft, targets: photos, scope: .selection))
        #expect(await S05.waitUntil { service.developProgress?.phase == .running })
        #expect(service.recipeBatchBlockedReason == "Rotate is still running")
        #expect(!service.submitTurn(.flipVertical, targets: photos, scope: .selection), "one batch at a time")
        store.openGate()
        #expect(await S05.waitUntil { service.pendingCount == 0 && !service.isDevelopBatchRunning })
        #expect(service.recipeBatchBlockedReason == nil && Self.turns(store, photos[0]) == 3)
    }

    @MainActor
    @Test("The planner's relative path: the target's own head turned, pinned only when it needs a pin, skipped when its decoder cannot be resolved")
    func relativePlanner() async throws {
        let store = FakeEditStore()
        let photos = S20a.photos(store, 1)
        let head = try #require(try await store.developHeads(for: photos).first)
        func plan(_ head: DevelopHead, pins: FakePinResolver) async -> DevelopTargetPlan {
            await SettingsChunkPlanner.plan(itemIndex: 4, head: head, source: .relative(.rotateRight), items: [.cropOrientation], registry: .current,
                                            codec: FakeRecipeCodec(), digester: FakeDigester(), pins: pins)
        }
        let turned = await plan(head, pins: FakePinResolver(version: "10"))
        guard case .apply(let bytes, let hash) = turned.outcome else {
            Issue.record("\(turned)")
            return
        }
        let recipe = try FakeRecipeCodec().decode(bytes, ownerAssetID: Self.asset, context: .read)
        #expect(recipe.crop.quarterTurns == 1 && hash == FakeDigester.digest(bytes) && S20aCodec.isPinned(bytes) == "10" && turned.notes.isEmpty)
        let unresolved = await plan(head, pins: FakePinResolver(unresolved: Set(photos)))
        #expect(unresolved == DevelopTargetPlan(itemIndex: 4, outcome: .skip(reason: "decoderUnresolved")))
        // An already pinned head keeps its pin and asks nobody.
        let pinnedBytes = try RecipeEncoder.encode(recipe)
        let pinnedHead = DevelopHead(variantID: head.variantID, assetID: head.assetID, head: head.head, generation: head.generation, recipe: pinnedBytes,
                                     recipeHash: FakeDigester.digest(pinnedBytes), baselineRevision: head.baselineRevision, baselineRecipe: head.baselineRecipe)
        let resolver = FakePinResolver(version: "11")
        let again = await plan(pinnedHead, pins: resolver)
        guard case .apply(let twice, _) = again.outcome else {
            Issue.record("\(again)")
            return
        }
        #expect(S20aCodec.isPinned(twice) == "10" && resolver.requests.isEmpty)
        #expect(try FakeRecipeCodec().decode(twice, ownerAssetID: Self.asset, context: .read).crop.quarterTurns == 2)
    }

    // MARK: Rendered files (rehearsal item 3)

    @Test("Rendered files: every noise reduction row Develop can offer is disabled for the photo with 'Not available for JPEG/HEIC/TIFF/PNG files'; the coverage line says the same")
    func renderedRowStates() {
        let rendered = RawInspection(
            providerID: RenderedProviderIdentity.providerID, supportedDecoderVersions: ["1"], defaultDecoderVersion: "1", nativeWidth: 64, nativeHeight: 32,
            providerOrientation: 1, cameraModelListed: nil, controls: [ProviderControl(name: "renderedImageIndex", supported: true, value: 0)],
            lensCorrection: LensCorrectionState(supported: false, enabled: false), decodability: .decodable
        )
        for field in NoiseReductionField.allCases where field.isAvailable {
            #expect(NoiseReductionRowState.resolve(field, hasPhoto: true, inspection: rendered)
                == .disabledForPhoto(reason: "Not available for JPEG/HEIC/TIFF/PNG files"), "\(field)")
        }
        #expect(DetailStatusText.noiseReductionCoverage(rendered) == "Noise reduction: Not available for JPEG/HEIC/TIFF/PNG files")
        #expect(rendered.whiteBalanceSupport.reason == "Not available for JPEG/HEIC/TIFF/PNG files")
    }

    // MARK: develop.applyPreset is a Develop edit (rehearsal item 9)

    @MainActor
    @Test("A preset application is one Develop step (Develop ⌘Z, never Library ⌘Z), and its Saved head is a Copy/Sync source like any edit")
    func presetIsADevelopEdit() async throws {
        let store = FakeEditStore()
        let photos = S20a.photos(store, 3)
        let service = await Self.ready(store)
        try await Self.edit(service, store, photos[0], .applyPreset(Self.preset("TV Warm", hundredths: 45)), kind: .preset)
        #expect(store.exposure(photos[0]) == 45 && store.headLabel(photos[0]) == "Preset: TV Warm" && store.revisionCount(photos[0]) == 2)
        #expect(service.libraryUndo.undo == nil, "a preset application is not a Library batch")
        #expect(service.undoStep(for: photos[0]) == HistoryMenuStep(enabled: true, title: "Undo Preset: TV Warm"))
        // The preset's step is the Saved head that Sync copies.
        let source = try await service.savedSettingsSource(for: photos[0], displayName: nil).get()
        #expect(source.revisionID == store.head(photos[0])?.0 && source.recipe.exposure.hundredths == 45)
        _ = try #require(service.submitDevelopBatch(S20a.sync(source, Array(photos[1...]))).ticket)
        #expect(await S05.waitUntil { !service.isDevelopBatchRunning && service.pendingCount == 0 })
        #expect(store.exposure(photos[1]) == 45 && store.exposure(photos[2]) == 45)
        #expect(service.libraryUndoStep().title == "Undo Sync Settings (2 Photos)", "the sync, not the preset, is the Library undo entry")
        // Develop ⌘Z of the source photo undoes the preset step only.
        service.undo(photos[0])
        #expect(await S05.waitUntil { service.pendingCount == 0 && store.exposure(photos[0]) == 0 })
        #expect(service.redoStep(for: photos[0]) == HistoryMenuStep(enabled: true, title: "Redo Preset: TV Warm"))
        #expect(store.exposure(photos[1]) == 45, "the synced photos keep the copied value")
    }
}
