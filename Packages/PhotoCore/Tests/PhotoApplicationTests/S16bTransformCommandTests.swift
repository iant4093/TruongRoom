import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoApplication

/// S16b on the durable command path: a Transform slider gesture is one history step (the S09
/// slider tracker, unchanged), its patch is relative to the predicted head and carries the source
/// size so the crop is refitted in the same revision; queued gestures on different rows compose;
/// Reset Transform is one step; undo and redo walk through them; a checkpointed Transform gesture
/// is recovered with its label; the crop session runs under the head's warp.
@Suite("S16b application: Transform gestures on the durable path, crop session under a warp", .serialized)
struct S16bTransformCommandTests {
    typealias S05 = S05EditServiceTests
    typealias S16 = S16GeometryCommandTests
    static let source = GeometrySourceSize(width: 6960, height: 4640)

    @Test("DevelopControl.perspective: ids, labels, value in a recipe, patch with and without the source size, no Option map")
    func control() {
        let control = DevelopControl.perspective(.vertical)
        #expect(control.controlID == "transform.vertical" && control.label == "Transform Vertical" && control.isAvailable)
        #expect(control.clippingDiagnostic == nil)
        #expect(control.patch(-24, source: Self.source) == .setPerspective(.vertical, -24, source: Self.source))
        #expect(control.patch(-400) == .setPerspective(.vertical, -100, source: nil), "clamped to the row's range")
        let recipe = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: S05.asset), exposure: .zero)
            .with(perspective: PerspectiveValues.identity.with(.x, 125))
        #expect(DevelopControl.perspective(.x).value(in: recipe) == 125 && DevelopControl.perspective(.scale).value(in: recipe) == 100)
        #expect(DevelopControl.transformPanel.count == 7 && DevelopControl.transformPanel.first == .perspective(.vertical))
    }

    @MainActor
    @Test("One gesture = one edit.geometry revision with the refitted crop; queued rows compose; undo and redo walk back; Reset Transform is one step")
    func gestures() async throws {
        let (store, service, variant, baseline, log) = await S16.setUp()
        // Constrain Crop on first (ADR-067: the per-photo flag is off by default): one step.
        let constrained = try #require(service.submit(.setCrop(CropValues.identity.with(constrain: true), .constrain), to: variant,
                                                      gesture: S05.gesture()))
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        var tracker = SliderGestureTracker()
        // Vertical: a drag of several values, one intent.
        let started = tracker.begin(kind: .pointer, variantID: variant, baseHeadRevisionID: baseline, control: .perspective(.vertical), value: 0)
        #expect(started.ended == nil)
        for value in [-5, -18, -40] { tracker.update(value) }
        let ended = tracker.end()
        let intent = try #require(ended)
        let first = try #require(service.submit(intent.control.patch(intent.after, source: Self.source), to: variant,
                                                gesture: GestureReference(gestureID: intent.gestureID, kind: .pointer, pin: S16.pin)))
        // Horizontal right behind it (queued): composes with the predicted head.
        let second = try #require(service.submit(.setPerspective(.horizontal, 30, source: Self.source), to: variant, gesture: S05.gesture()))
        #expect(service.undoStep(for: variant).title == "Undo Transform Horizontal")
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        let predicted = try #require(service.predictedRecipe(for: variant))
        #expect(predicted.perspective.vertical == -40 && predicted.perspective.horizontal == 30, "the two rows composed")
        #expect(predicted.crop.constrain && !predicted.crop.isFullFrame)
        let frame = CropFrame(predicted.crop, sourceWidth: 6960, sourceHeight: 4640, perspective: predicted.perspective)
        #expect(frame.isValid(predicted.crop.rect), "the stored crop shows no fill under the stored warp")
        #expect(log.submitted.map(\.kind) == ["edit.geometry", "edit.geometry", "edit.geometry"])
        #expect(log.submitted.map(\.label) == ["Constrain Crop", "Transform Vertical", "Transform Horizontal"])
        #expect(log.submitted.map(\.hundredths) == [nil, nil, nil])
        #expect(store.head(variant)?.0 == second.newRevisionID && store.head(variant)?.1 == 3 && first.newRevisionID != nil)
        // Undo twice: back to the Constrain Crop step exactly (the crop too); redo once.
        service.undo(variant)
        service.undo(variant)
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(store.head(variant)?.0 == constrained.newRevisionID && service.predictedRecipe(for: variant)?.perspective.isIdentity == true)
        #expect(service.predictedRecipe(for: variant)?.crop == CropValues.identity.with(constrain: true))
        _ = baseline
        service.redo(variant)
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(service.predictedRecipe(for: variant)?.perspective.vertical == -40)
        // Reset Transform: one step.
        _ = try #require(service.submit(.resetPerspective(source: Self.source), to: variant, gesture: S05.gesture()))
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(service.predictedRecipe(for: variant)?.perspective.isIdentity == true && log.submitted.last?.label == "Reset Transform")
    }

    @MainActor
    @Test("A Transform gesture is checkpointed (Constrain off by default: the crop is kept); Escape (cancel) deletes the checkpoint and writes nothing")
    func checkpointAndCancel() async throws {
        let clock = TestClock()
        let (store, service, variant, baseline, log) = await S16.setUp(clock: clock)
        let gesture = GestureID()
        service.gestureChanged(gesture, variantID: variant, patch: .setPerspective(.aspect, 20, source: Self.source), pin: S16.pin)
        clock.advance(1.1)
        service.gestureChanged(gesture, variantID: variant, patch: .setPerspective(.aspect, 45, source: Self.source), pin: S16.pin)
        #expect(await S05.waitUntil { store.checkpointCount == 1 })
        let checkpoint = S16.text(try #require(try await store.recoveryCheckpoints().first).recipe)
        #expect(checkpoint.contains(#""id":"perspective""#) && checkpoint.contains(#""aspect":45"#), "\(checkpoint)")
        #expect(!checkpoint.contains(#""id":"crop""#), "Constrain off (the default, ADR-067): the crop is kept, so there is none: \(checkpoint)")
        service.gestureCancelled(gesture)
        #expect(await S05.waitUntil { store.checkpointCount == 0 })
        #expect(store.head(variant)?.0 == baseline && log.submitted.isEmpty)
    }

    @MainActor
    @Test("Launch recovery names a recovered Transform gesture: 'Recovered Transform Scale (not saved before quit)'")
    func recoveryLabel() async throws {
        let store = FakeEditStore()
        let variant = VariantID()
        let baseline = store.addVariant(variant, asset: S05.asset, recipe: S05.baselineBytes())
        let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: S05.asset), exposure: .zero)
        let recipe = DurableEditController.edited(base, patch: .setPerspective(.scale, 125, source: Self.source), pin: S16.pin)
        #expect(recipe.perspective.scale == 125)
        let bytes = try RecipeEncoder.encode(recipe)
        _ = try await store.writeCheckpoint(GestureCheckpoint(
            gestureID: GestureID(), variantID: variant, baseRevisionID: baseline, baseGeneration: .initial, checkpointSequence: 1,
            recipe: bytes, recipeHash: FakeDigester.digest(bytes), recordedAtMilliseconds: 0
        ))
        let service = DurableEditController(services: DurableEditController.Services(codec: FakeRecipeCodec(), digester: FakeDigester()))
        service.catalogWillChange()
        service.catalogChanged(store: store, writable: true)
        #expect(await S05.waitUntil { service.isReady })
        let state = try await store.historyState(for: variant)
        #expect(state.undo?.label == "Recovered Transform Scale (not saved before quit)" && state.undo?.target == baseline)
    }

    @Test("The crop session runs under the head's warp: entry refit, a 1:1 aspect, Reset Crop refits the whole frame (no fill)")
    func cropSessionUnderWarp() throws {
        let perspective = PerspectiveValues.identity.with(.horizontal, -50)
        let on = CropValues.identity.with(constrain: true) // ADR-067: off by default
        var session = CropSession(variantID: VariantID(), entry: on, sourceWidth: 6960, sourceHeight: 4640, perspective: perspective)
        #expect(session.hasChanges && session.step == .crop, "entering with the full frame under a warp refits it")
        let frame = { (crop: CropValues) in CropFrame(crop, sourceWidth: 6960, sourceHeight: 4640, perspective: perspective) }
        #expect(frame(session.current).isValid(session.current.rect))
        let changed = session.setAspect(.ratio(width: 1, height: 1))
        #expect(changed && frame(session.current).isValid(session.current.rect))
        let reset = session.reset()
        #expect(reset && !session.current.isFullFrame && frame(session.current).isValid(session.current.rect), "Reset Crop under a warp has no fill")
        #expect(session.step == .crop || session.step == .reset)
        // Without a warp the S16 session is unchanged.
        let plain = CropSession(variantID: VariantID(), entry: .identity, sourceWidth: 6960, sourceHeight: 4640)
        #expect(!plain.hasChanges && plain.perspective.isIdentity)
    }
}
