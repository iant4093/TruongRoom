import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoApplication

/// S15 on the durable command path (brief section 5; C-38): one revision per gesture on the
/// vignette and grain rows, field patches composing on the predicted head, the grain seed stored
/// by the first grain revision (and therefore removed by undo and restored by redo), the shown
/// values and the committed recipe being the same bytes, the rows' own availability, and the
/// recovered-step labels.
@Suite("S15 application: vignette and grain patches on the durable path, the stored seed, the rows", .serialized)
struct S15EffectsEditTests {
    typealias S05 = S05EditServiceTests
    typealias S09 = S09ToneEditTests

    static let pin = DecoderPin(providerID: "apple.cirawfilter", decoderVersion: "9")

    // MARK: Controls and the slider gesture

    @Test("Develop controls: the eight Effects rows' identifiers, ranges, labels, patches, values and no Option view")
    func developControls() throws {
        #expect(DevelopControl.effectsRows.map(\.controlID) == [
            "vignette.amount", "vignette.midpoint", "vignette.roundness", "vignette.feather", "vignette.highlights",
            "grain.amount", "grain.size", "grain.roughness",
        ])
        #expect(DevelopControl.effectsRows.allSatisfy { $0.isEffect && $0.isAvailable && $0.clippingDiagnostic == nil })
        #expect(!DevelopControl.exposure.isEffect && !DevelopControl.presence(.vibrance).isEffect)
        #expect(DevelopControl.vignette(.amount).label == "Vignette Amount" && DevelopControl.grain(.size).label == "Grain Size")
        #expect(DevelopControl.vignette(.feather).effectRowLabel == "Feather" && DevelopControl.exposure.effectRowLabel == nil)
        #expect(DevelopControl.vignette(.amount).effectRange! == (-100, 100, 0) && DevelopControl.vignette(.midpoint).effectRange! == (0, 100, 50))
        #expect(DevelopControl.vignette(.roundness).effectRange! == (-100, 100, 0) && DevelopControl.vignette(.highlights).effectRange! == (0, 100, 0))
        #expect(DevelopControl.grain(.amount).effectRange! == (0, 100, 0) && DevelopControl.grain(.roughness).effectRange! == (0, 100, 50))
        #expect(DevelopControl.vignette(.amount).effectDisplayText(-30) == "\u{2212}30" && DevelopControl.grain(.size).effectDisplayText(25) == "25")
        // Patches: clamped; a grain patch made without a variant offers no seed; with one it offers the variant's.
        #expect(DevelopControl.vignette(.midpoint).patch(140) == .setVignette(.midpoint, 100))
        #expect(DevelopControl.vignette(.amount).patch(-140) == .setVignette(.amount, -100))
        #expect(DevelopControl.grain(.amount).patch(25) == .setGrain(.amount, 25, seed: nil))
        let variant = VariantID()
        let seed = GrainSeed.newOperation(for: variant)
        #expect(DevelopControl.grain(.amount).patch(250, variantID: variant) == .setGrain(.amount, 100, seed: seed))
        #expect(DevelopControl.vignette(.amount).patch(-30, variantID: variant) == .setVignette(.amount, -30))
        #expect(DevelopControl.exposure.patch(37, variantID: variant) == .setExposure(.clamping(hundredths: 37)))
        // Values in a recipe and in the shown values agree.
        let recipe = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: AssetID()), exposure: .zero)
            .with(postCropVignette: try VignetteValues(amount: -30, feather: 60)).with(grain: try GrainValues(amount: 25, seed: seed))
        var values = recipe.values
        for control in DevelopControl.effectsRows {
            #expect(control.value(in: values) == control.value(in: recipe), "\(control.controlID)")
        }
        #expect(DevelopControl.vignette(.feather).value(in: recipe) == 60 && DevelopControl.grain(.size).value(in: recipe) == 25)
        values = DevelopControl.vignette(.highlights).setting(500, in: values, variantID: variant)
        values = DevelopControl.grain(.roughness).setting(10, in: values, variantID: variant)
        #expect(values.postCropVignette.highlights == 100 && values.grain.roughness == 10 && values.grain.seed == seed, "one control at a time; clamped")
    }

    @MainActor
    @Test("The shown values and the patch write the same recipe for a first grain change (the seed is in both); without a variant nothing is invented")
    func shownValuesMatchPatches() throws {
        let variant = VariantID()
        let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: S05.asset), exposure: .zero)
        for control in DevelopControl.effectsRows {
            for value in [-40, 0, 25, 77] {
                let shown = control.setting(value, in: base.values, variantID: variant)
                let viaValues = DurableEditController.edited(base, values: shown, pin: Self.pin)
                let viaPatch = DurableEditController.edited(base, patch: control.patch(value, variantID: variant), pin: Self.pin)
                #expect(viaValues == viaPatch, "\(control.controlID) \(value)")
                #expect(try viaValues.encoded() == viaPatch.encoded(), "the transient hash during a drag is the committed hash")
            }
        }
        let grained = Self.edit(.grain(.amount), 25, variant: variant, on: base)
        #expect(grained.grain.seed == GrainSeed.newOperation(for: variant) && grained.operationKinds == [.grain] && grained.graphVersion == 3)
        // Without a variant, a grain row cannot create the operation (it has no seed to offer).
        #expect(DevelopControl.grain(.amount).setting(25, in: base.values) == base.values)
        #expect(DevelopControl.grain(.amount).setting(25, in: base.values, variantID: nil) == base.values)
        // Once the operation exists, the row without a variant still edits it (the stored seed is kept).
        #expect(DevelopControl.grain(.size).setting(40, in: grained.values).grain == (try GrainValues(amount: 25, size: 40, seed: GrainSeed.newOperation(for: variant))))
    }

    @MainActor
    static func edit(_ control: DevelopControl, _ value: Int, variant: VariantID, on recipe: DevelopRecipe) -> DevelopRecipe {
        DurableEditController.edited(recipe, patch: control.patch(value, variantID: variant), pin: Self.pin)
    }

    @Test("SliderGestureTracker: an Effects row is one gesture; its intent's patch carries the gesture's variant seed; Escape restores")
    func sliderGestures() {
        var tracker = SliderGestureTracker()
        let variant = VariantID(), head = RevisionID()
        _ = tracker.begin(kind: .pointer, variantID: variant, baseHeadRevisionID: head, control: .grain(.amount), value: 0)
        for value in [5, 12, 25] { tracker.update(value) }
        #expect(tracker.active?.patch == .setGrain(.amount, 25, seed: GrainSeed.newOperation(for: variant)), "the checkpoint's patch")
        let next = tracker.begin(kind: .keyboard, variantID: variant, baseHeadRevisionID: head, control: .vignette(.amount), value: 0)
        #expect(next.ended?.patch == .setGrain(.amount, 25, seed: GrainSeed.newOperation(for: variant)) && next.ended?.control == .grain(.amount))
        tracker.update(-5)
        tracker.update(-30)
        let intent = tracker.end()
        #expect(intent?.patch == .setVignette(.amount, -30) && intent?.before == 0 && intent?.after == -30 && intent?.kind == .keyboard)
        _ = tracker.begin(kind: .pointer, variantID: variant, baseHeadRevisionID: head, control: .vignette(.feather), value: 50)
        tracker.update(80)
        let cancelled = tracker.cancel()
        #expect(cancelled?.control == .vignette(.feather) && cancelled?.before == 50 && tracker.active == nil)
    }

    @Test("Row availability: Highlights only for a darkening vignette; grain Size and Roughness only with grain; the values are kept")
    func rowAvailability() throws {
        var values = DevelopValues.identity
        #expect(DevelopControl.vignette(.highlights).effectInactiveReason(in: values) == VignetteValues.highlightsDisabledReason)
        #expect(DevelopControl.grain(.size).effectInactiveReason(in: values) == GrainValues.inactiveRowReason)
        #expect(DevelopControl.grain(.roughness).effectInactiveReason(in: values) == GrainValues.inactiveRowReason)
        for control in [DevelopControl.vignette(.amount), .vignette(.midpoint), .vignette(.roundness), .vignette(.feather), .grain(.amount)] {
            #expect(control.effectInactiveReason(in: values) == nil, "\(control.controlID) is always available")
        }
        values.postCropVignette = VignetteValues.identity.with(.amount, -30).with(.highlights, 50)
        #expect(DevelopControl.vignette(.highlights).effectInactiveReason(in: values) == nil)
        values.postCropVignette = values.postCropVignette.with(.amount, 20)
        #expect(DevelopControl.vignette(.highlights).effectInactiveReason(in: values) != nil && values.postCropVignette.highlights == 50, "kept")
        values.grain = GrainValues.identity.with(.amount, 25, seed: 1).with(.size, 40, seed: 1)
        #expect(DevelopControl.grain(.size).effectInactiveReason(in: values) == nil)
        values.grain = values.grain.with(.amount, 0, seed: nil)
        #expect(DevelopControl.grain(.size).effectInactiveReason(in: values) != nil && values.grain.size == 40, "kept")
        #expect(DevelopControl.exposure.effectInactiveReason(in: values) == nil && DevelopControl.tone(.contrast).effectInactiveReason(in: values) == nil)
    }

    // MARK: Recipes the edit path writes

    @MainActor
    @Test("edited(): S15 patches pin the decoder and write graph 3; values stored at amount 0 are a change that must be saved")
    func editedRecipes() throws {
        let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: S05.asset), exposure: .zero)
        #expect(DurableEditController.edited(base, patch: .setVignette(.amount, 0), pin: Self.pin) == base, "no change: the head itself")
        #expect(DurableEditController.edited(base, patch: .setGrain(.amount, 0, seed: 7), pin: Self.pin) == base, "no grain is created at its defaults")
        let vignette = DurableEditController.edited(base, patch: .setVignette(.amount, -30), pin: Self.pin)
        #expect(vignette.graphVersion == 3 && vignette.providerConfig.isPinned && vignette.operationKinds == [.postCropVignette])
        let grain = DurableEditController.edited(vignette, patch: .setGrain(.amount, 25, seed: 7), pin: Self.pin)
        #expect(grain.operationKinds == [.postCropVignette, .grain] && grain.grain.seed == 7)
        // A stored-but-inert change (Midpoint at amount 0) is still a change of the recipe.
        let stored = DurableEditController.edited(base, patch: .setVignette(.midpoint, 30), pin: Self.pin)
        #expect(stored != base && stored.postCropVignette.isRenderIdentity && stored.operationKinds == [.postCropVignette])
        // Grain back at every default keeps the operation (its seed); the vignette back at its defaults leaves.
        let resetGrain = DurableEditController.edited(grain, patch: .setGrain(.amount, 0, seed: 9), pin: Self.pin)
        #expect(resetGrain.grain.seed == 7 && resetGrain.operationKinds == [.postCropVignette, .grain])
        let resetVignette = DurableEditController.edited(resetGrain, patch: .setVignette(.amount, 0), pin: Self.pin)
        #expect(resetVignette.operationKinds == [.grain])
    }

    @Test("Edit intents carry the S15 patch with the offered seed; earlier intents keep their bytes")
    func intents() throws {
        func intent(_ patch: EditPatch) throws -> String {
            String(decoding: try EditIntents.encode(EditIntents.Edit(
                base: try RevisionID(string: "11111111-1111-4111-8111-111111111111"),
                event: try HistoryEventID(string: "22222222-2222-4222-8222-222222222222"), expectedGeneration: 3,
                gesture: try GestureID(string: "33333333-3333-4333-8333-333333333333"), gestureKind: .pointer,
                newRevision: try RevisionID(string: "44444444-4444-4444-8444-444444444444"), patch: patch, pin: nil,
                recipeHash: FakeDigester.digest(Data("r".utf8)), variant: try VariantID(string: "55555555-5555-4555-8555-555555555555"),
                autoToneAlgorithm: patch.autoToneAlgorithm
            )), as: UTF8.self)
        }
        #expect(try intent(.setVignette(.amount, -30)).contains(#""patch":{"setVignette":{"field":"amount","value":-30}}"#))
        let grain = try intent(.setGrain(.size, 40, seed: 2_930_046_837))
        #expect(grain.contains(#""patch":{"setGrain":{"field":"size","seed":2930046837,"value":40}}"#) && !grain.contains("autoToneAlgorithm"))
        #expect(try intent(.setExposure(.clamping(hundredths: 37))).contains(#""patch":{"setExposure":{"hundredths":37}}"#))
    }

    // MARK: PATCH, undo and redo with the seed

    @MainActor
    @Test("PATCH: queued vignette and grain patches compose on the predicted head; the first grain revision stores the variant's seed")
    func queuedPatchesCompose() async throws {
        let (store, service, variant, _, log) = await S09.setUp()
        let seed = GrainSeed.newOperation(for: variant)
        store.closeGate()
        let patches: [EditPatch] = [
            .setVignette(.amount, -30), .setVignette(.feather, 60), .setVignette(.highlights, 50),
            .setGrain(.amount, 25, seed: seed), .setGrain(.size, 40, seed: seed),
        ]
        var tickets: [CommandTicket] = []
        for patch in patches {
            tickets.append(try #require(service.submit(patch, to: variant, gesture: S05.gesture())))
        }
        #expect(service.saveState == .saving(pending: 5, waitingForDisk: false))
        #expect(service.undoStep(for: variant) == HistoryMenuStep(enabled: true, title: "Undo Grain Size"))
        store.openGate()
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        let last = try #require(tickets.last?.newRevisionID)
        #expect(store.head(variant)?.0 == last && store.head(variant)?.1 == 5, "five revisions")
        let head = S09.text(store.recipe(last))
        // ADR-140 P5: a vignette created by an edit records version 2 (VG-1).
        #expect(head.contains(#"{"id":"postCropVignette","params":{"amount":-30,"feather":60,"highlights":50,"midpoint":50,"roundness":0,"style":"highlightPriority"},"version":2}"#),
                "\(head)")
        #expect(head.contains(#"{"id":"grain","params":{"amount":25,"roughness":50,"seed":\#(seed),"size":40},"version":\#(GrainValues.algorithmVersion)}"#),
                "ADR-103: a new operation is grain v4 (ADR-144: the current version) with the fixed seed: \(head)")
        #expect(head.contains(#""graphVersion":3"#) && head.contains(#""decoderSelection":"pinned""#))
        // The revisions before the first grain edit have no grain operation; from it on, the same seed.
        #expect(!S09.text(store.recipe(try #require(tickets[2].newRevisionID))).contains(#""id":"grain""#))
        #expect(S09.text(store.recipe(try #require(tickets[3].newRevisionID))).contains(#""seed":\#(seed)"#))
        #expect(log.submitted.map(\.kind) == ["edit.vignette", "edit.vignette", "edit.vignette", "edit.grain", "edit.grain"])
        #expect(log.submitted.map(\.label) == ["Vignette Amount", "Vignette Feather", "Vignette Highlights", "Grain Amount", "Grain Size"])
        #expect(log.submitted.allSatisfy { $0.hundredths == nil })
        let predicted = try #require(service.predictedRecipe(for: variant))
        #expect(predicted.grain == (try GrainValues(amount: 25, size: 40, seed: seed)) && predicted.postCropVignette.highlights == 50)
    }

    @MainActor
    @Test("Undo removes the grain operation with its seed; redo restores the same seed because it is in the recipe (GR-F3)")
    func undoRedoSeed() async throws {
        let (store, service, variant, baseline, _) = await S09.setUp()
        let seed = GrainSeed.newOperation(for: variant)
        let ticket = try #require(service.submit(.setGrain(.amount, 25, seed: seed), to: variant, gesture: S05.gesture()))
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        let revision = try #require(ticket.newRevisionID)
        let bytes = S09.text(store.recipe(revision))
        let shown = S09ShownRecipes()
        service.onPredictedHeadChanged = { _, recipe in shown.values.append(recipe) }
        service.undo(variant)
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(store.head(variant)?.0 == baseline && shown.values.last?.grain == .identity, "undo removes the operation and its seed")
        service.redo(variant)
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(store.head(variant)?.0 == revision && shown.values.last?.grain.seed == seed, "redo restores the same seed")
        #expect(S09.text(store.recipe(revision)) == bytes, "the stored bytes never change")
    }

    // MARK: Recovery

    @MainActor
    @Test("Launch recovery names an S15 gesture: 'Recovered Vignette Amount', 'Recovered Grain Amount' (with the seed) (not saved before quit)")
    func recoveryLabels() async throws {
        let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: S05.asset), exposure: .zero)
        let variantSeed: UInt32 = 2_930_046_837
        let cases: [(EditPatch, String)] = [
            (.setVignette(.amount, -30), "Recovered Vignette Amount (not saved before quit)"),
            (.setVignette(.feather, 70), "Recovered Vignette Feather (not saved before quit)"),
            (.setGrain(.amount, 25, seed: variantSeed), "Recovered Grain Amount (not saved before quit)"),
        ]
        for (patch, label) in cases {
            let store = FakeEditStore()
            let variant = VariantID()
            let baseline = store.addVariant(variant, asset: S05.asset, recipe: S05.baselineBytes())
            let bytes = try RecipeEncoder.encode(DurableEditController.edited(base, patch: patch, pin: Self.pin))
            _ = try await store.writeCheckpoint(GestureCheckpoint(
                gestureID: GestureID(), variantID: variant, baseRevisionID: baseline, baseGeneration: .initial, checkpointSequence: 1,
                recipe: bytes, recipeHash: FakeDigester.digest(bytes), recordedAtMilliseconds: 0
            ))
            let service = DurableEditController(services: DurableEditController.Services(codec: FakeRecipeCodec(), digester: FakeDigester()))
            service.catalogWillChange()
            service.catalogChanged(store: store, writable: true)
            #expect(await S05.waitUntil { service.isReady })
            #expect(service.recoveryNotice == "Recovered 1 unfinished edit")
            let state = try await store.historyState(for: variant)
            #expect(state.undo?.label == label && state.undo?.target == baseline, "⌘Z removes it")
            #expect(S09.text(state.headRecipe) == String(decoding: bytes, as: UTF8.self) && store.checkpointCount == 0)
        }
    }

    @Test("The open context and render request carry the S15 values; equal values under another recipe hash are another frame")
    func carrierInRequests() throws {
        let view = ViewTransform(zoom: .fit, center: .center, canvasPixelWidth: 100, canvasPixelHeight: 100)
        let values = DevelopValues(postCropVignette: try VignetteValues(amount: -30), grain: try GrainValues(amount: 25, seed: 9))
        let context = DevelopOpenContext(generation: 1, values: values, view: view, display: .sRGBFallback, catalogID: nil, inputTimestamp: nil)
        #expect(context.values.postCropVignette.amount == -30 && context.values.grain.seed == 9)
    }
}
