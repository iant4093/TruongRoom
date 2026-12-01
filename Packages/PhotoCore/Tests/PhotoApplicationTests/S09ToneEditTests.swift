import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoApplication

/// Collects the durable path's events (delivered on the main actor).
final class S09EventLog {
    var submitted: [(kind: String, label: String, hundredths: Int?)] = []
    var queuedKinds: [String] = []
    var acknowledgedKinds: [String] = []
    var refusals: [String] = []
    var checkpoints: [String] = []

    func record(_ event: DurableEditController.Event) {
        switch event {
        case let .submitted(_, _, kind, label, hundredths): submitted.append((kind, label, hundredths))
        case let .queued(_, _, kind, _, _, _, _): queuedKinds.append(kind)
        case let .acknowledged(_, kind, _): acknowledgedKinds.append(kind)
        case .refused(let reason): refusals.append(reason)
        case let .checkpoint(_, _, outcome, _): checkpoints.append(outcome)
        default: break
        }
    }
}

/// S09 on the durable command path (brief section 3; PATCH): one revision per tone gesture,
/// field patches composing on the predicted head, Auto Tone as one revision, graph v2 for
/// every edited recipe, the Highlights/Shadows refusal, checkpoints and recovery of a tone
/// gesture, the per-control gesture tracker and the presentation rule for the `J` indicators.
@Suite("S09 application: tone patches on the durable path, slider gestures, presentation", .serialized)
struct S09ToneEditTests {
    typealias S05 = S05EditServiceTests

    @MainActor
    static func setUp() async -> (store: FakeEditStore, service: DurableEditController, variant: VariantID, baseline: RevisionID, log: S09EventLog) {
        let store = FakeEditStore()
        let variant = VariantID()
        let baseline = store.addVariant(variant, asset: S05.asset, recipe: S05.baselineBytes())
        let service = S05.service(store)
        let log = S09EventLog()
        service.onEvent = { log.record($0) }
        _ = await S05.waitUntil { service.isReady }
        service.prepare(S05.record(variant, head: baseline))
        return (store, service, variant, baseline, log)
    }

    static func text(_ data: Data?) -> String { String(decoding: data ?? Data(), as: UTF8.self) }

    // MARK: Recipes the edit path writes

    @MainActor
    @Test("edited(): an unchanged patch returns the base itself; a change pins the decoder and writes the current graph (3)")
    func editedRecipes() throws {
        let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: S05.asset), exposure: .zero)
        let pin = DecoderPin(providerID: "apple.cirawfilter", decoderVersion: "9")
        #expect(DurableEditController.edited(base, patch: .setTone(.contrast, 0), pin: pin) == base, "no change: the head's own bytes and hash")
        #expect(DurableEditController.edited(base, patch: .setExposure(.zero), pin: pin) == base)
        #expect(DurableEditController.edited(base, patch: .applyAutoTone(.zero, .identity), pin: pin) == base)
        let tone = DurableEditController.edited(base, patch: .setTone(.contrast, 24), pin: pin)
        #expect(tone.graphVersion == 3 && tone.providerConfig.isPinned && tone.basicTone.contrast == 24 && tone.exposure == .zero)
        let exposure = DurableEditController.edited(base, patch: .setExposure(.clamping(hundredths: 37)), pin: pin)
        #expect(exposure.graphVersion == 3 && exposure.providerConfig.isPinned, "every revision an edit creates is written at the current graph (v3 since G3)")
        #expect(String(decoding: try exposure.encoded(), as: UTF8.self).contains(#""graphVersion":3"#))
        // Back to the identity values: still a new, pinned, graph-3 recipe with no operations.
        let back = DurableEditController.edited(tone, patch: .setTone(.contrast, 0), pin: pin)
        #expect(back.operations.isEmpty && back.graphVersion == 3 && back.providerConfig.isPinned && back != base)
        // The "all shown values" patch (what Develop hashes its frames with) equals the single-field patch.
        let shown = DurableEditController.edited(base, patch: .applyAutoTone(.zero, try BasicToneValues(contrast: 24)), pin: pin)
        #expect(try shown == tone && shown.encoded() == tone.encoded())
        // G3: the values carrier writes the same recipes as the patches (Develop hashes its frames with it).
        let carried = DurableEditController.edited(base, values: DevelopValues(basicTone: try BasicToneValues(contrast: 24)), pin: pin)
        #expect(carried == tone)
        #expect(DurableEditController.edited(base, values: base.values, pin: pin) == base, "the head's own values: the head itself")
        #expect(DurableEditController.edited(tone, values: .identity, pin: pin) == back)
        let both = DevelopValues(exposure: .clamping(hundredths: 37), basicTone: try BasicToneValues(contrast: 24))
        #expect(DurableEditController.edited(base, values: both, pin: pin)
            == DurableEditController.edited(base, patch: .applyAutoTone(both.exposure, both.basicTone), pin: pin))
    }

    @Test("Edit intents: a tone patch and an Auto Tone patch with its algorithm; an exposure intent is unchanged")
    func intents() throws {
        func intent(_ patch: EditPatch) throws -> String {
            let base = try RevisionID(string: "11111111-1111-4111-8111-111111111111")
            return String(decoding: try EditIntents.encode(EditIntents.Edit(
                base: base, event: try HistoryEventID(string: "22222222-2222-4222-8222-222222222222"), expectedGeneration: 3,
                gesture: try GestureID(string: "33333333-3333-4333-8333-333333333333"), gestureKind: .pointer,
                newRevision: try RevisionID(string: "44444444-4444-4444-8444-444444444444"), patch: patch, pin: nil,
                recipeHash: FakeDigester.digest(Data("r".utf8)), variant: try VariantID(string: "55555555-5555-4555-8555-555555555555"),
                autoToneAlgorithm: patch.autoToneAlgorithm
            )), as: UTF8.self)
        }
        let tone = try intent(.setTone(.whites, -12))
        #expect(tone.contains(#""patch":{"setTone":{"field":"whites","value":-12}}"#) && !tone.contains("autoToneAlgorithm"))
        let auto = try intent(.applyAutoTone(.clamping(hundredths: 270), try BasicToneValues(whites: 100, blacks: -37)))
        #expect(auto.contains(#""autoToneAlgorithm":1"#))
        #expect(auto.contains(#""patch":{"applyAutoTone":{"blacks":-37,"contrast":0,"exposureHundredths":270,"highlights":0,"shadows":0,"whites":100}}"#))
        let exposure = try intent(.setExposure(.clamping(hundredths: 37)))
        #expect(exposure.contains(#""patch":{"setExposure":{"hundredths":37}}"#) && !exposure.contains("autoToneAlgorithm"),
                "the bytes of an exposure intent are what S05 wrote")
    }

    // MARK: PATCH

    @MainActor
    @Test("PATCH: queued setTone(contrast) then setTone(whites) compose on the predicted head: two revisions, both values in the head")
    func queuedTonePatchesCompose() async throws {
        let (store, service, variant, _, log) = await Self.setUp()
        store.closeGate()
        let first = try #require(service.submit(.setTone(.contrast, 24), to: variant, gesture: S05.gesture()))
        let second = try #require(service.submit(.setTone(.whites, -12), to: variant, gesture: S05.gesture(.keyboard)))
        #expect(service.saveState == .saving(pending: 2, waitingForDisk: false))
        #expect(service.undoStep(for: variant) == HistoryMenuStep(enabled: true, title: "Undo Whites"))
        store.openGate()
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(store.head(variant)?.0 == second.newRevisionID && store.head(variant)?.1 == 2, "two revisions")
        let head = Self.text(store.recipe(second.newRevisionID!))
        #expect(head.contains(#""params":{"blacks":0,"contrast":24,"highlights":0,"shadows":0,"whites":-12}"#), "\(head)")
        #expect(head.contains(#""graphVersion":3"#) && head.contains(#""decoderSelection":"pinned""#))
        let middle = Self.text(store.recipe(first.newRevisionID!))
        #expect(middle.contains(#""params":{"blacks":0,"contrast":24,"highlights":0,"shadows":0,"whites":0}"#))
        #expect(service.predictedRecipe(for: variant)?.basicTone == (try BasicToneValues(contrast: 24, whites: -12)))
        #expect(log.submitted.map(\.kind) == ["edit.tone", "edit.tone"] && log.submitted.map(\.label) == ["Contrast", "Whites"])
        #expect(log.submitted.allSatisfy { $0.hundredths == nil })
        #expect(log.queuedKinds == ["edit.tone", "edit.tone"] && log.acknowledgedKinds == ["edit.tone", "edit.tone"])
        let state = try await store.historyState(for: variant)
        #expect(state.undo?.label == "Whites" && state.undo?.target == first.newRevisionID)
        guard case .saved(_, let revision) = service.saveState else {
            Issue.record("not saved: \(service.saveState)")
            return
        }
        #expect(revision == second.newRevisionID)
    }

    @MainActor
    @Test("Exposure and tone gestures interleave: each keeps the other's values; undo steps back one gesture")
    func exposureAndTone() async throws {
        let (store, service, variant, baseline, _) = await Self.setUp()
        let exposure = try #require(service.submit(.setExposure(.clamping(hundredths: 50)), to: variant, gesture: S05.gesture()))
        let blacks = try #require(service.submit(.setTone(.blacks, -30), to: variant, gesture: S05.gesture()))
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        let head = Self.text(store.recipe(blacks.newRevisionID!))
        #expect(head.contains(#"{"id":"exposure","params":{"ev":0.5},"version":1},{"id":"basicTone","params":{"blacks":-30,"#), "\(head)")
        let shown = S09ShownRecipes()
        service.onPredictedHeadChanged = { _, recipe in shown.values.append(recipe) }
        service.undo(variant)
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(store.head(variant)?.0 == exposure.newRevisionID)
        #expect(shown.values.last?.exposure.hundredths == 50 && shown.values.last?.basicTone == .identity, "⌘Z removed the Blacks step only")
        service.undo(variant)
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(store.head(variant)?.0 == baseline, "back to the import baseline (graph 1 bytes, never rewritten)")
        #expect(Self.text(store.recipe(baseline)).contains(#""graphVersion":1"#))
        service.redo(variant)
        service.redo(variant)
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(store.head(variant)?.0 == blacks.newRevisionID && shown.values.last?.basicTone.blacks == -30)
    }

    // MARK: Auto Tone

    @MainActor
    @Test("Auto Tone: exposure and tone in one revision, kind edit.autoTone, label 'Auto Tone'; ⌘Z restores the values before it")
    func autoToneOneRevision() async throws {
        let (store, service, variant, _, log) = await Self.setUp()
        let before = try #require(service.submit(.setTone(.contrast, 20), to: variant, gesture: S05.gesture()))
        let values = try BasicToneValues(whites: 40, blacks: -12)
        let auto = try #require(service.submit(
            .applyAutoTone(.clamping(hundredths: -30), values), to: variant,
            gesture: GestureReference(gestureID: GestureID(), kind: .command, pin: DecoderPin(providerID: "apple.cirawfilter", decoderVersion: "9"))
        ))
        #expect(service.undoStep(for: variant).title == "Undo Auto Tone")
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(store.head(variant)?.0 == auto.newRevisionID && store.head(variant)?.1 == 2, "one revision for Auto Tone")
        let head = Self.text(store.recipe(auto.newRevisionID!))
        #expect(head.contains(#""ev":-0.3"#) && head.contains(#""params":{"blacks":-12,"contrast":0,"highlights":0,"shadows":0,"whites":40}"#), "\(head)")
        #expect(log.submitted.last?.kind == "edit.autoTone" && log.submitted.last?.label == "Auto Tone" && log.submitted.last?.hundredths == -30)
        #expect(log.acknowledgedKinds.last == "edit.autoTone")
        // The same values again are the predicted head itself: Develop submits nothing (AT-F5).
        let predicted = try #require(service.predictedRecipe(for: variant))
        let again = try #require(service.transientRecipe(for: variant, patch: .applyAutoTone(.clamping(hundredths: -30), values), pin: nil))
        #expect(again == predicted)
        service.undo(variant)
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(store.head(variant)?.0 == before.newRevisionID)
        #expect(service.predictedRecipe(for: variant)?.basicTone.contrast == 20 && service.predictedRecipe(for: variant)?.exposure == .zero)
    }

    // MARK: Highlights and Shadows (S09b; ADR-063 item 3)

    @MainActor
    @Test("Highlights and Shadows patches commit like every tone field: a ticket, one revision each, labels Highlights and Shadows")
    func highlightsShadowsCommit() async throws {
        let (store, service, variant, baseline, log) = await Self.setUp()
        #expect(service.submit(.setTone(.highlights, -30), to: variant, gesture: S05.gesture()) != nil)
        #expect(service.submit(.setTone(.shadows, 18), to: variant, gesture: S05.gesture()) != nil)
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(log.refusals.isEmpty && log.submitted.map(\.kind) == ["edit.tone", "edit.tone"])
        #expect(log.submitted.map(\.label) == ["Highlights", "Shadows"])
        #expect(store.head(variant)?.0 != baseline && store.head(variant)?.1 == 2)
        let head = try #require(service.predictedRecipe(for: variant))
        #expect(head.basicTone.highlights == -30 && head.basicTone.shadows == 18 && service.failure == nil)
        // Auto Tone may set them too (one revision).
        #expect(service.submit(.applyAutoTone(.zero, BasicToneValues.identity.with(.highlights, -60)), to: variant, gesture: S05.gesture(.command)) != nil)
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(service.predictedRecipe(for: variant)?.basicTone.highlights == -60 && service.predictedRecipe(for: variant)?.basicTone.shadows == 0)
        // The other fields still work afterwards.
        #expect(service.submit(.setTone(.whites, 5), to: variant, gesture: S05.gesture()) != nil)
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(service.saveState.isSaved)
    }

    // MARK: Checkpoints and recovery of a tone gesture

    @MainActor
    @Test("A tone gesture is checkpointed with its transient recipe; the final commit removes the checkpoint")
    func toneGestureCheckpoint() async throws {
        let store = FakeEditStore()
        let variant = VariantID()
        let baseline = store.addVariant(variant, asset: S05.asset, recipe: S05.baselineBytes())
        let clock = TestClock()
        let service = DurableEditController(services: DurableEditController.Services(codec: FakeRecipeCodec(), digester: FakeDigester(), now: { clock.now }))
        service.catalogChanged(store: store, writable: true)
        #expect(await S05.waitUntil { service.isReady })
        service.prepare(S05.record(variant, head: baseline))
        let gesture = S05.gesture()
        service.gestureChanged(gesture.gestureID, variantID: variant, patch: .setTone(.whites, 10), pin: gesture.pin)
        #expect(service.saveState == .saving(pending: 0, waitingForDisk: false))
        clock.advance(1.1)
        service.gestureChanged(gesture.gestureID, variantID: variant, patch: .setTone(.whites, 35), pin: gesture.pin)
        #expect(await S05.waitUntil { store.checkpointCount == 1 })
        let checkpoint = try #require(try await store.recoveryCheckpoints().first)
        let bytes = Self.text(checkpoint.recipe)
        #expect(bytes.contains(#""whites":35"#) && bytes.contains(#""graphVersion":3"#) && checkpoint.baseRevisionID == baseline, "\(bytes)")
        _ = service.submit(.setTone(.whites, 35), to: variant, gesture: gesture)
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(store.checkpointCount == 0)
        #expect(Self.text(store.recipe(try #require(store.head(variant)).0)) == bytes, "the commit writes exactly the checkpointed recipe")
    }

    @MainActor
    @Test("Launch recovery names the step after what the gesture changed: 'Recovered Whites (not saved before quit)'")
    func toneRecoveryLabel() async throws {
        let store = FakeEditStore()
        let variant = VariantID()
        let baseline = store.addVariant(variant, asset: S05.asset, recipe: S05.baselineBytes())
        let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: S05.asset), exposure: .zero)
        let recipe = DurableEditController.edited(base, patch: .setTone(.whites, 35), pin: DecoderPin(providerID: "apple.cirawfilter", decoderVersion: "9"))
        let bytes = try RecipeEncoder.encode(recipe)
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
        #expect(state.undo?.label == "Recovered Whites (not saved before quit)" && state.undo?.target == baseline, "⌘Z removes it")
        #expect(Self.text(state.headRecipe) == String(decoding: bytes, as: UTF8.self) && store.checkpointCount == 0)
    }

    // MARK: Slider gestures (the generalized tracker)

    @Test("SliderGestureTracker: one intent per gesture on any control; no intent on no change; Escape restores; a new row ends the live one")
    func sliderGestures() {
        var tracker = SliderGestureTracker()
        let variant = VariantID(), head = RevisionID()
        let begun = tracker.begin(kind: .pointer, variantID: variant, baseHeadRevisionID: head, control: .tone(.contrast), value: 0)
        #expect(begun.ended == nil && tracker.active?.control == .tone(.contrast))
        for value in [3, 11, 24] { tracker.update(value) }
        #expect(tracker.active?.patch == .setTone(.contrast, 24) && tracker.active?.updates == 3)
        let intent = tracker.end()
        #expect(intent?.before == 0 && intent?.after == 24 && intent?.control == .tone(.contrast) && intent?.patch == .setTone(.contrast, 24))
        #expect(intent?.gestureID == begun.gesture.id && intent?.kind == .pointer && tracker.end() == nil)

        _ = tracker.begin(kind: .keyboard, variantID: variant, baseHeadRevisionID: head, control: .tone(.blacks), value: -5)
        tracker.update(-10)
        tracker.update(-5)
        #expect(tracker.end() == nil, "back to the starting value: no intent")

        _ = tracker.begin(kind: .pointer, variantID: variant, baseHeadRevisionID: head, control: .tone(.whites), value: 7)
        tracker.update(60)
        let cancelled = tracker.cancel()
        #expect(cancelled?.control == .tone(.whites) && cancelled?.before == 7 && tracker.active == nil)

        _ = tracker.begin(kind: .keyboard, variantID: variant, baseHeadRevisionID: head, control: .exposure, value: 0)
        tracker.update(10)
        let next = tracker.begin(kind: .pointer, variantID: variant, baseHeadRevisionID: head, control: .tone(.contrast), value: 24)
        #expect(next.ended?.control == .exposure && next.ended?.patch == .setExposure(.clamping(hundredths: 10)),
                "beginning on another row ends the live gesture with its intent")
    }

    @Test("Develop controls: identifiers, labels, patches, values, availability and the Option map of each row")
    func developControls() throws {
        #expect(DevelopControl.basicPanel == [.exposure, .tone(.contrast), .tone(.highlights), .tone(.shadows), .tone(.whites), .tone(.blacks)])
        #expect(DevelopControl.basicPanel.map(\.controlID) == ["exposure", "tone.contrast", "tone.highlights", "tone.shadows", "tone.whites", "tone.blacks"])
        #expect(DevelopControl.basicPanel.map(\.label) == ["Exposure", "Contrast", "Highlights", "Shadows", "Whites", "Blacks"])
        // S09b: Highlights and Shadows render, so every Basic row is available.
        #expect(DevelopControl.basicPanel.filter(\.isAvailable) == DevelopControl.basicPanel)
        // Document 28 / operator sheet 4: Exposure, Highlights, Whites → highlights; Shadows, Blacks → shadows; Contrast none.
        #expect(DevelopControl.exposure.clippingDiagnostic == .highlight && DevelopControl.tone(.whites).clippingDiagnostic == .highlight)
        #expect(DevelopControl.tone(.highlights).clippingDiagnostic == .highlight)
        #expect(DevelopControl.tone(.blacks).clippingDiagnostic == .shadow && DevelopControl.tone(.shadows).clippingDiagnostic == .shadow)
        #expect(DevelopControl.tone(.contrast).clippingDiagnostic == nil)
        #expect(DevelopControl.exposure.patch(900) == .setExposure(.clamping(hundredths: 500)), "clamped to the control's range")
        #expect(DevelopControl.tone(.whites).patch(-140) == .setTone(.whites, -100))
        let recipe = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: AssetID()), exposure: .clamping(hundredths: 37))
            .with(basicTone: try BasicToneValues(contrast: 12, blacks: -5))
        #expect(DevelopControl.exposure.value(in: recipe) == 37 && DevelopControl.tone(.contrast).value(in: recipe) == 12
            && DevelopControl.tone(.blacks).value(in: recipe) == -5 && DevelopControl.tone(.whites).value(in: recipe) == 0)
    }

    // MARK: Presentation

    @Test("C1 with the J indicators: a render with the wrong indicator state is rejected; placeholders show either way")
    func clipIndicatorRule() throws {
        let variant = VariantID()
        let hash = FakeDigester.digest(Data("recipe".utf8))
        func frame(clip: Bool, quality: RenderQuality = .fit, diagnostic: DiagnosticKind = .none) -> FrameIdentity {
            FrameIdentity(variantID: variant, generation: 4, recipeHash: quality.isPlaceholder ? nil : hash, diagnostic: diagnostic,
                          displaySpaceID: "sRGB", quality: quality, clipIndicators: clip)
        }
        func state(clip: Bool, diagnostic: DiagnosticKind = .none) -> PresentationState {
            PresentationState(variantID: variant, generation: 4, recipeHash: hash, diagnostic: diagnostic, displaySpaceID: "sRGB", clipIndicators: clip)
        }
        #expect(PresentationRule.decide(frame(clip: true), current: state(clip: true), onScreen: nil) == .present)
        #expect(PresentationRule.decide(frame(clip: false), current: state(clip: false), onScreen: nil) == .present)
        #expect(PresentationRule.decide(frame(clip: false), current: state(clip: true), onScreen: nil) == .reject(.wrongClipIndicators))
        #expect(PresentationRule.decide(frame(clip: true), current: state(clip: false), onScreen: nil) == .reject(.wrongClipIndicators))
        #expect(PresentationRule.decide(frame(clip: false, quality: .embedded), current: state(clip: true), onScreen: nil) == .present,
                "a camera preview carries no indicators and still shows while nothing better is on screen")
        // An Option diagnostic takes precedence: its state has no indicators, and the J frame is rejected while it is active.
        let shadow = DiagnosticKind.shadowClipping(controlID: "tone.blacks", gestureID: UUID())
        #expect(PresentationRule.decide(frame(clip: true), current: state(clip: false, diagnostic: shadow), onScreen: nil) == .reject(.wrongDiagnostic))
        #expect(PresentationRule.decide(frame(clip: false, diagnostic: shadow), current: state(clip: false, diagnostic: shadow), onScreen: nil) == .present)
        // On release the last J frame matches again at once.
        #expect(PresentationRule.decide(frame(clip: true), current: state(clip: true), onScreen: frame(clip: false, diagnostic: shadow)) == .present)
        #expect(FrameRejection.allCases.contains(.wrongClipIndicators))
    }

    @Test("Labels: the shadow map, the unsupported Highlights/Shadows head, the histogram domain")
    func labels() throws {
        #expect(DevelopStatusText.previewLabel(quality: .fit, state: .decodable, zoom: .fit, diagnostic: true, updatingFull: false,
                                               diagnosticLabel: DevelopStatusText.shadowDiagnosticLabel) == "SDR shadow clipping (fit resolution)")
        #expect(DevelopStatusText.previewLabel(quality: .fit, state: .decodable, zoom: .actualPixels, diagnostic: true, updatingFull: false)
            == "SDR highlight clipping", "the S04 default is unchanged")
        #expect(DevelopStatusText.shadowDiagnosticLabel == ClippingDiagnostic.shadow.label && DevelopStatusText.diagnosticLabel == ClippingDiagnostic.highlight.label)
        #expect(DevelopStatusText.histogramDomain == HistogramData.domainLabel)
        // A head the codec refused says so (no Highlights/Shadows special case since S09b).
        let asset = AssetID()
        let bytes = try RecipeEncoder.encode(BaselineRecipe(sourceAssetID: asset))
        func record(_ failure: PhotoError) -> DevelopSourceRecord {
            DevelopSourceRecord(
                variantID: VariantID(), assetID: asset, sourceHash: nil, rootID: SourceRootID(), relativePath: "a.CR3", orientation: 1,
                declaredWidth: 10, declaredHeight: 10, verifiedSize: 1, verifiedModificationNanoseconds: nil, availability: .available,
                headRevisionID: RevisionID(), headRecipe: bytes, headRecipeHash: FakeDigester.digest(bytes), make: nil, model: nil,
                recipe: nil, recipeFailure: failure
            )
        }
        // An operation without a text of its own (S14 gives a Dehaze head its own sentence; S14DetailBandEditTests).
        let other = record(PhotoError(.unsupportedOperation, safeDiagnostic: "recipe needs a newer build: unsupported: operation grain version 1 is not supported"))
        #expect(DevelopStatusText.coverage(state: .unknownRecipe, inspection: nil, record: other)
            .hasPrefix("This photo's edit recipe needs a newer build — not rendered"))
    }

    @Test("The open context carries the shown values: a cached preview of the head is used only when every value equals the head's")
    func openContext() throws {
        let view = ViewTransform(zoom: .fit, center: .center, canvasPixelWidth: 100, canvasPixelHeight: 100)
        let plain = DevelopOpenContext(generation: 1, values: .identity, view: view, display: .sRGBFallback, catalogID: nil, inputTimestamp: nil)
        #expect(plain.values.basicTone == .identity && plain.values.isIdentity)
        let toned = DevelopOpenContext(generation: 1, values: DevelopValues(basicTone: try BasicToneValues(whites: 9)), view: view,
                                       display: .sRGBFallback, catalogID: nil, inputTimestamp: nil)
        #expect(toned.values.basicTone.whites == 9 && toned != plain)
    }
}

/// Predicted heads delivered to Develop (on the main actor).
final class S09ShownRecipes {
    var values: [DevelopRecipe] = []
}
