import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoApplication

/// S14 on the durable command path and in Develop's controls: one revision per Texture or Clarity
/// gesture, field patches composing on the predicted head, checkpoints and the recovered step's
/// label, the Presence controls (identifiers, labels, patches, no Option view, not provider-stage),
/// a head carrying a later Dehaze version refused (never skipped), and the honest texts (ADR-130: Dehaze approximate).
@Suite("S14 application: Clarity and Texture patches, Presence controls, a later Dehaze version refused, texts", .serialized)
struct S14DetailBandEditTests {
    typealias S05 = S05EditServiceTests

    static func text(_ data: Data?) -> String { String(decoding: data ?? Data(), as: UTF8.self) }

    @MainActor
    @Test("edited(): a detailBand patch pins the decoder and writes graph 3; back to 0 leaves no detailBand operation; the carrier writes the same recipe")
    func editedRecipes() throws {
        let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: S05.asset), exposure: .zero)
        let pin = DecoderPin(providerID: "apple.cirawfilter", decoderVersion: "8")
        #expect(DurableEditController.edited(base, patch: .setDetailBand(.texture, 0), pin: pin) == base, "0: no change, no revision")
        let textured = DurableEditController.edited(base, patch: .setDetailBand(.texture, 50), pin: pin)
        #expect(textured.graphVersion == 3 && textured.providerConfig.isPinned && textured.detailBand.texture == 50)
        // ADR-134: an edit records detailBand version 1.
        #expect(Self.text(try textured.encoded()).contains(#"{"id":"detailBand","params":{"clarity":0,"texture":50},"version":1}"#))
        let both = DurableEditController.edited(textured, patch: .setDetailBand(.clarity, -20), pin: pin)
        let expectedBand = try DetailBandValues(texture: 50, clarity: -20)
        #expect(both.detailBand == expectedBand && both.operationKinds == [.detailBand])
        let back = DurableEditController.edited(both, values: base.values, pin: pin)
        #expect(back.operations.isEmpty && back.graphVersion == 3)
        let values = DevelopValues(detailBand: try DetailBandValues(texture: 50, clarity: -20))
        #expect(DurableEditController.edited(base, values: values, pin: pin) == both, "the frame's recipe hash equals the commit's")
    }

    @MainActor
    @Test("ADR-095.3 with ADR-134: editing Clarity or Texture keeps the recorded version (a version-2 value stays 2); a recipe without the operation gets version 1")
    func editKeepsRecordedVersion() throws {
        let pin = DecoderPin(providerID: "apple.cirawfilter", decoderVersion: "8")
        let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: S05.asset), exposure: .zero)
        let v2 = DurableEditController.edited(base, patch: .setDetailBand(.texture, 20), pin: pin)
            .with(detailBand: try DetailBandValues(texture: 20, clarity: 10, version: 2))
        let edited = DurableEditController.edited(v2, patch: .setDetailBand(.clarity, -30), pin: pin)
        #expect(edited.detailBand == (try DetailBandValues(texture: 20, clarity: -30, version: 2)))
        #expect(Self.text(try edited.encoded()).contains(#"{"id":"detailBand","params":{"clarity":-30,"texture":20},"version":2}"#))
        let again = DurableEditController.edited(edited, patch: .setDetailBand(.texture, 0), pin: pin)
        #expect(again.detailBand.version == 2 && again.detailBand.clarity == -30, "one field at 0 keeps the operation and its version")
        #expect(DurableEditController.edited(base, patch: .setDetailBand(.clarity, 15), pin: pin).detailBand.version == 1)
    }

    @Test("Edit intents: {\"setDetailBand\":{\"field\":…,\"value\":…}}; no provenance fields")
    func intents() throws {
        let encoded = String(decoding: try EditIntents.encode(EditIntents.Edit(
            base: try RevisionID(string: "11111111-1111-4111-8111-111111111111"),
            event: try HistoryEventID(string: "22222222-2222-4222-8222-222222222222"), expectedGeneration: 3,
            gesture: try GestureID(string: "33333333-3333-4333-8333-333333333333"), gestureKind: .pointer,
            newRevision: try RevisionID(string: "44444444-4444-4444-8444-444444444444"), patch: .setDetailBand(.clarity, -20), pin: nil,
            recipeHash: FakeDigester.digest(Data("r".utf8)), variant: try VariantID(string: "55555555-5555-4555-8555-555555555555"),
            autoToneAlgorithm: nil, autoWhiteBalanceAlgorithm: nil
        )), as: UTF8.self)
        #expect(encoded.contains(#""patch":{"setDetailBand":{"field":"clarity","value":-20}}"#) && !encoded.contains("Algorithm"))
    }

    @MainActor
    @Test("PATCH: queued setDetailBand(texture) and setDetailBand(clarity) compose on the predicted head: two revisions, labels Texture, Clarity")
    func queuedPatchesCompose() async throws {
        let (store, service, variant, _, log) = await S13DetailEditTests.setUp()
        store.closeGate()
        _ = try #require(service.submit(.setDetailBand(.texture, 50), to: variant, gesture: S05.gesture()))
        let second = try #require(service.submit(.setDetailBand(.clarity, -20), to: variant, gesture: S05.gesture(.keyboard)))
        #expect(service.undoStep(for: variant) == HistoryMenuStep(enabled: true, title: "Undo Clarity"))
        store.openGate()
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(store.head(variant)?.0 == second.newRevisionID && store.head(variant)?.1 == 2)
        let head = Self.text(store.recipe(second.newRevisionID!))
        #expect(head.contains(#"{"id":"detailBand","params":{"clarity":-20,"texture":50},"version":1}"#), "\(head)")
        #expect(service.predictedRecipe(for: variant)?.detailBand == (try DetailBandValues(texture: 50, clarity: -20)))
        #expect(log.submitted.map(\.kind) == ["edit.detailBand", "edit.detailBand"])
        #expect(log.submitted.map(\.label) == ["Texture", "Clarity"])
        #expect(log.submitted.allSatisfy { $0.hundredths == nil })
        let state = try await store.historyState(for: variant)
        #expect(state.undo?.label == "Clarity")
        #expect(service.saveState.isSaved)
    }

    @MainActor
    @Test("A Texture gesture is checkpointed with its transient recipe; launch recovery names it 'Recovered Texture (not saved before quit)'")
    func checkpointAndRecovery() async throws {
        let store = FakeEditStore()
        let variant = VariantID()
        let baseline = store.addVariant(variant, asset: S05.asset, recipe: S05.baselineBytes())
        let clock = TestClock()
        let service = DurableEditController(services: DurableEditController.Services(codec: FakeRecipeCodec(), digester: FakeDigester(), now: { clock.now }))
        service.catalogChanged(store: store, writable: true)
        #expect(await S05.waitUntil { service.isReady })
        service.prepare(S05.record(variant, head: baseline))
        let gesture = S05.gesture()
        service.gestureChanged(gesture.gestureID, variantID: variant, patch: .setDetailBand(.texture, 20), pin: gesture.pin)
        clock.advance(1.1)
        service.gestureChanged(gesture.gestureID, variantID: variant, patch: .setDetailBand(.texture, 70), pin: gesture.pin)
        #expect(await S05.waitUntil { store.checkpointCount == 1 })
        let checkpoint = try #require(try await store.recoveryCheckpoints().first)
        #expect(Self.text(checkpoint.recipe).contains(#""texture":70"#))

        let recovered = FakeEditStore()
        let other = VariantID()
        let otherBaseline = recovered.addVariant(other, asset: S05.asset, recipe: S05.baselineBytes())
        let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: S05.asset), exposure: .zero)
        let recipe = DurableEditController.edited(base, patch: .setDetailBand(.texture, 70), pin: DecoderPin(providerID: "apple.cirawfilter", decoderVersion: "8"))
        let bytes = try RecipeEncoder.encode(recipe)
        _ = try await recovered.writeCheckpoint(GestureCheckpoint(
            gestureID: GestureID(), variantID: other, baseRevisionID: otherBaseline, baseGeneration: .initial, checkpointSequence: 1,
            recipe: bytes, recipeHash: FakeDigester.digest(bytes), recordedAtMilliseconds: 0
        ))
        let relaunched = DurableEditController(services: DurableEditController.Services(codec: FakeRecipeCodec(), digester: FakeDigester()))
        relaunched.catalogWillChange()
        relaunched.catalogChanged(store: recovered, writable: true)
        #expect(await S05.waitUntil { relaunched.isReady })
        let state = try await recovered.historyState(for: other)
        #expect(state.undo?.label == "Recovered Texture (not saved before quit)" && state.undo?.target == otherBaseline, "⌘Z removes it")
    }

    @Test("Presence controls: identifiers, labels, clamped patches, values, available, not provider-stage, no Option view")
    func presenceControls() throws {
        #expect(DevelopControl.detailBandRows == [.detailBand(.texture), .detailBand(.clarity)])
        #expect(DevelopControl.detailBandRows.map(\.controlID) == ["detail.texture", "detail.clarity"])
        #expect(DevelopControl.detailBandRows.map(\.label) == ["Texture", "Clarity"])
        #expect(DevelopControl.detailBandRows.allSatisfy { $0.isAvailable && !$0.isProviderStage && !$0.hasDiagnostic })
        #expect(DevelopControl.detailBandRows.allSatisfy { $0.clippingDiagnostic == nil && $0.sharpenDiagnostic == nil }, "document 28 lists none")
        #expect(DevelopControl.detailBand(.texture).patch(500) == .setDetailBand(.texture, 100))
        #expect(DevelopControl.detailBand(.clarity).patch(-500) == .setDetailBand(.clarity, -100))
        let recipe = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: AssetID()), exposure: .zero)
            .with(detailBand: try DetailBandValues(texture: 11, clarity: -12))
        #expect(DevelopControl.detailBand(.texture).value(in: recipe) == 11 && DevelopControl.detailBand(.clarity).value(in: recipe) == -12)
    }

    @Test("SliderGestureTracker on a Presence row: one intent per gesture; Escape returns the start value; no intent without a change")
    func presenceGestures() {
        var tracker = SliderGestureTracker()
        let variant = VariantID(), head = RevisionID()
        _ = tracker.begin(kind: .pointer, variantID: variant, baseHeadRevisionID: head, control: .detailBand(.texture), value: 0)
        for value in [5, 18, 50] { tracker.update(value) }
        let intent = tracker.end()
        #expect(intent?.patch == .setDetailBand(.texture, 50) && intent?.before == 0 && intent?.after == 50)
        _ = tracker.begin(kind: .keyboard, variantID: variant, baseHeadRevisionID: head, control: .detailBand(.clarity), value: -5)
        tracker.update(-20)
        let cancelled = tracker.cancel()
        #expect(cancelled?.control == .detailBand(.clarity) && cancelled?.before == -5)
        _ = tracker.begin(kind: .pointer, variantID: variant, baseHeadRevisionID: head, control: .detailBand(.texture), value: 10)
        tracker.update(14)
        tracker.update(10)
        #expect(tracker.end() == nil)
    }

    @Test("A head that carries a later Dehaze version is refused by the codec (never rendered as amount 0); the not-rendered text names Dehaze")
    func dehazeHeadRefused() async throws {
        let codec = FakeRecipeCodec()
        let bytes = Data(#"{"acceptedArtifacts":[],"graphVersion":3,"maskRoots":[],"operations":[{"id":"dehaze","params":{"amount":16},"version":2}],"profileDependencies":[],"providerConfig":{"decoderSelection":"pinned","decoderVersion":"8","kind":"cameraRaw","providerID":"apple.cirawfilter"},"schemaVersion":1,"sourceAssetID":"\#(S05.asset.description)"}"#.utf8)
        let read = await caughtPhotoErrorAsync { _ = try codec.decode(bytes, ownerAssetID: S05.asset, context: .read) }
        #expect(read?.code == .unsupportedOperation)
        let write = await caughtPhotoErrorAsync { _ = try codec.decode(bytes, ownerAssetID: S05.asset, context: .write) }
        #expect(write?.code == .invalidInput)
        // The strict codec's wording ("recipe needs a newer build: operation dehaze version 2 is not available in this build").
        let diagnostic = "recipe needs a newer build: operation dehaze version 2 is not available in this build"
        #expect(diagnostic.contains(PresenceStatusText.dehazeDiagnosticMarker))
        #expect(!"recipe needs a newer build: operation detailBand version 3 is not available".contains(PresenceStatusText.dehazeDiagnosticMarker))
    }

    @Test("Texts: the Dehaze label (ADR-130), the note, the fit hint (the reduced-resolution label), the row help; nothing says AI or claims a match")
    func texts() {
        #expect(PresenceStatusText.dehazeLabel == "approximate — not matching Lightroom")
        #expect(PresenceStatusText.groupTitle == "Presence")
        #expect(PresenceStatusText.fitHint.hasPrefix("Reduced-resolution preview"))
        #expect(LocalFiltersLabel.reducedResolution == "Reduced-resolution preview")
        #expect(PresenceStatusText.note == "Dehaze is approximate — not matching Lightroom.")
        #expect(PresenceStatusText.dehazeToolTip.contains(PresenceStatusText.note) && PresenceStatusText.dehazeToolTip.contains("Double-click"))
        #expect(PresenceStatusText.toolTip(.texture).contains("Double-click") && PresenceStatusText.toolTip(.clarity).contains("Shift"))
        let all = [PresenceStatusText.groupTitle, PresenceStatusText.dehazeLabel, PresenceStatusText.note, PresenceStatusText.fitHint,
                   PresenceStatusText.dehazeToolTip] + DetailBandField.allCases.map { PresenceStatusText.toolTip($0) }
        for text in all {
            let words = text.split(whereSeparator: { !$0.isLetter }).map(String.init)
            // ADR-130: Lightroom is named only to say the result does not match it.
            let mentionsLightroom = text.lowercased().contains("lightroom")
            #expect(!words.contains("AI") && (!mentionsLightroom || text.contains("not matching Lightroom")), "\(text): no AI label, no Lightroom-match claim")
        }
    }
}
