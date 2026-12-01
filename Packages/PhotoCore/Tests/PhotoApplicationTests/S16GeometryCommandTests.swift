import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoApplication

/// A recipe-batch service that records what Library submits (the seam's test conformer).
@MainActor
final class RecordingRecipeBatchService: LibraryRecipeBatchService {
    var recipeBatchBlockedReason: String?
    var submitted: [(turn: LibraryTurn, targets: [VariantID], scope: BatchScope)] = []
    var accepts = true

    func submitTurn(_ turn: LibraryTurn, targets: [VariantID], scope: BatchScope) -> Bool {
        submitted.append((turn, targets, scope))
        return accepts
    }
}

/// S16 on the durable command path (brief section 5 as fixed by the dispatch; P-2): a crop
/// session is one history step when committed and none when cancelled with Escape, turns, flips
/// and Reset Crop are single commands, undo and redo walk through every one, a crop session is
/// checkpointed and recovered like a slider gesture, and Library turns are planned per target
/// for the one batch path (C16-7).
@Suite("S16 application: crop session, geometry commands on the durable path, Library turns", .serialized)
struct S16GeometryCommandTests {
    typealias S05 = S05EditServiceTests
    static let width = 6960
    static let height = 4640
    static let pin = DecoderPin(providerID: "apple.cirawfilter", decoderVersion: "9")

    /// The full frame with Constrain on (ADR-067: Constrain is off by default).
    static let constrained = CropValues.identity.with(constrain: true)

    static func session(_ entry: CropValues = .identity) -> CropSession {
        CropSession(variantID: VariantID(), entry: entry, sourceWidth: width, sourceHeight: height)
    }

    // MARK: Crop session

    @Test("A session that changes nothing commits nothing; entering with an invalid constrained crop refits it as part of the session")
    func sessionEntry() throws {
        let untouched = Self.session()
        #expect(untouched.current == .identity && !untouched.hasChanges && untouched.actions.isEmpty && untouched.updates == 0)
        #expect(CropSessionEnd.committing(untouched) == .unchanged)
        // An imported crop with fill inside it and Constrain on.
        let invalid = try CropValues(angleHundredths: 1000, constrain: true)
        let refitted = Self.session(invalid)
        #expect(refitted.entry == invalid && refitted.hasChanges && refitted.actions == [.crop] && refitted.step == .crop)
        #expect(CropFrame(refitted.current, sourceWidth: Self.width, sourceHeight: Self.height).isValid(refitted.current.rect))
        #expect(CropSessionEnd.committing(refitted) == .commit(.setCrop(refitted.current, .crop)))
        // With Constrain off the same crop is kept as it is.
        let free = Self.session(try CropValues(angleHundredths: 1000, constrain: false))
        #expect(!free.hasChanges)
    }

    @Test("One session, one patch: the step is named after what the user did (Straighten, Crop Aspect, Rotate Right, Reset Crop, or Crop)")
    func sessionSteps() throws {
        // Every operation reports whether it changed the crop; the results are collected first
        // (a mutating call is never made inside an expectation).
        var straighten = Self.session(Self.constrained)
        let first = straighten.setAngle(hundredths: 172)
        let again = straighten.setAngle(hundredths: 172)
        #expect(first && !again, "the same value again is not a change")
        #expect(straighten.updates == 1 && straighten.step == .straighten)
        #expect([straighten.current.left, straighten.current.top, straighten.current.right, straighten.current.bottom] == [21336, 21336, 978_664, 978_664] as [Int])
        #expect(straighten.patch == .setCrop(straighten.current, .straighten) && straighten.patch.historyLabel == "Straighten")
        #expect(straighten.patch.commandKind == "edit.geometry")

        var level = Self.session(Self.constrained)
        let leveled = level.straighten(from: GeometryPoint(x: 0, y: 0), to: GeometryPoint(x: 1000, y: 30))
        let tooShort = level.straighten(from: GeometryPoint(x: 0, y: 0), to: GeometryPoint(x: 1, y: 0))
        #expect(leveled && !tooShort && level.current == straighten.current && level.step == .straighten, "a line shorter than 2 px changes nothing")

        var aspect = Self.session()
        let portrait = aspect.setAspect(.ratio(width: 4, height: 5))
        let swapped = aspect.swapAspect()
        #expect(portrait && swapped && aspect.step == .aspect && aspect.current.aspect == .ratio(width: 5, height: 4) && aspect.updates == 2)
        let unlocked = aspect.toggleLock()
        #expect(unlocked && aspect.current.aspect == .free && aspect.step == .aspect)

        var mixed = Self.session(Self.constrained)
        let freed = mixed.setAspect(.free)
        let dragged = mixed.drag(.right, from: .full, to: (x: 0.6, y: 0.5), symmetric: false, toggleLock: false)
        #expect(freed && dragged && mixed.current.right == 600_000 && mixed.current.left == 0 && mixed.step == .crop, "several kinds of change are one 'Crop'")
        let moved = mixed.move(from: mixed.current.rect, byX: 0.1, y: 0)
        #expect(moved && mixed.current.left == 100_000 && mixed.current.right == 700_000)
        let angled = mixed.setAngle(hundredths: 500)
        let released = mixed.setConstrain(false)
        #expect(angled && released && mixed.step == .crop && !mixed.current.constrain && mixed.updates == 5)

        var constrain = Self.session()
        let on = constrain.setConstrain(true)
        #expect(on && constrain.step == .constrain && constrain.patch.historyLabel == "Constrain Crop", "off by default (ADR-067); on is the step")

        var turn = Self.session()
        let quarter = turn.rotate(clockwise: true)
        #expect(quarter && turn.step == .rotateRight)
        let half = turn.rotate(clockwise: true)
        #expect(half && turn.step == .crop, "a half turn has no single name")
        turn.rotate(clockwise: false)
        turn.rotate(clockwise: false)
        #expect(!turn.hasChanges && CropSessionEnd.committing(turn) == .unchanged, "back where it started: nothing to save")

        var flip = Self.session()
        let vertical = flip.flip(.vertical)
        #expect(vertical && flip.step == .flipVertical && flip.current.dihedral == DihedralTransform.turns(2, flipH: true))
        let horizontal = flip.flip(.horizontal)
        #expect(horizontal && flip.step == .crop && flip.current.dihedral == DihedralTransform.turns(2))

        var left = Self.session()
        left.rotate(clockwise: false)
        #expect(left.step == .rotateLeft && left.patch.historyLabel == "Rotate Left")

        var reset = Self.session(straighten.current)
        #expect(!reset.hasChanges)
        let wasReset = reset.reset()
        #expect(wasReset && reset.current == Self.constrained && reset.step == .reset && reset.patch.historyLabel == "Reset Crop",
                "Reset Crop keeps the per-photo Constrain flag (ADR-067)")
        var nothingToReset = Self.session()
        let noReset = nothingToReset.reset()
        #expect(!noReset && !nothingToReset.hasChanges)
        var resetAfterEdits = Self.session(straighten.current)
        resetAfterEdits.setAspect(.free)
        resetAfterEdits.reset()
        #expect(resetAfterEdits.current == Self.constrained && resetAfterEdits.step == .reset, "every field back at its default but Constrain")
        // The flag changed in the same session. Ending at the identity is still a Reset Crop (as CropStep.classify names it);
        // ending at the cleared values of ANOTHER Constrain state than the entry's is several kinds of change: "Crop".
        var resetAndReleased = Self.session(straighten.current)
        resetAndReleased.setAspect(.free)
        resetAndReleased.setConstrain(false)
        resetAndReleased.reset()
        #expect(resetAndReleased.current == .identity && resetAndReleased.step == .reset, "back at the identity: Reset Crop")
        var resetOfUnconstrained = Self.session(try CropValues(left: 100_000, top: 100_000, right: 900_000, bottom: 900_000, constrain: false))
        resetOfUnconstrained.setConstrain(true)
        resetOfUnconstrained.reset()
        #expect(resetOfUnconstrained.current == Self.constrained && resetOfUnconstrained.step == .crop, "a reset that also turned Constrain on is not a plain Reset Crop")
    }

    @Test("Guides cycle with O; aspect presets follow the rectangle's orientation and map back from a stored ratio")
    func guidesAndPresets() {
        #expect(CropGuide.thirds.next == .grid && CropGuide.grid.next == .diagonal && CropGuide.diagonal.next == CropGuide.none && CropGuide.none.next == .thirds)
        #expect(Set(CropGuide.allCases.map(\.label)).count == 4)
        #expect(CropAspectPreset.allCases.count == 10 && Set(CropAspectPreset.allCases.map(\.label)).count == 10)
        #expect(CropAspectPreset.allCases.first == .original && CropAspectPreset.allCases[1] == .free)
        #expect(CropAspectPreset.fourByFive.aspect(landscape: true) == .ratio(width: 5, height: 4))
        #expect(CropAspectPreset.fourByFive.aspect(landscape: false) == .ratio(width: 4, height: 5))
        #expect(CropAspectPreset.eightAndHalfByEleven.aspect(landscape: true) == .ratio(width: 22, height: 17))
        #expect(CropAspectPreset.sixteenByTen.aspect(landscape: true) == .ratio(width: 8, height: 5))
        #expect(CropAspectPreset.square.aspect(landscape: false) == .ratio(width: 1, height: 1))
        #expect(CropAspectPreset.original.aspect(landscape: true) == .original && CropAspectPreset.free.aspect(landscape: false) == .free)
        for preset in CropAspectPreset.allCases {
            #expect(CropAspectPreset.preset(of: preset.aspect(landscape: true)) == preset && CropAspectPreset.preset(of: preset.aspect(landscape: false)) == preset)
            #expect(preset.aspect(landscape: true).isValid)
        }
        #expect(CropAspectPreset.preset(of: .ratio(width: 7, height: 3)) == nil, "a custom ratio")
    }

    // MARK: The durable path (P-2)

    @MainActor
    static func setUp(clock: TestClock? = nil) async -> (store: FakeEditStore, service: DurableEditController, variant: VariantID, baseline: RevisionID, log: S09EventLog) {
        let store = FakeEditStore()
        let variant = VariantID()
        let baseline = store.addVariant(variant, asset: S05.asset, recipe: S05.baselineBytes())
        let service: DurableEditController
        if let clock {
            service = DurableEditController(services: DurableEditController.Services(codec: FakeRecipeCodec(), digester: FakeDigester(), now: { clock.now }))
            service.catalogChanged(store: store, writable: true)
        } else {
            service = S05.service(store)
        }
        let log = S09EventLog()
        service.onEvent = { log.record($0) }
        _ = await S05.waitUntil { service.isReady }
        service.prepare(S05.record(variant, head: baseline))
        return (store, service, variant, baseline, log)
    }

    static func text(_ data: Data?) -> String { String(decoding: data ?? Data(), as: UTF8.self) }

    static func toolGesture(_ session: CropSession) -> GestureReference {
        GestureReference(gestureID: session.gestureID, kind: .tool, pin: pin)
    }

    @MainActor
    @Test("edited(): a geometry patch pins the decoder and writes graph 3; a patch that changes nothing is the head itself; the intent carries the patch")
    func editedRecipes() throws {
        let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: S05.asset), exposure: .zero)
        #expect(DurableEditController.edited(base, patch: .rotateQuarter(4), pin: Self.pin) == base, "four quarter turns: the head's own bytes and hash")
        #expect(DurableEditController.edited(base, patch: .setCrop(.identity, .crop), pin: Self.pin) == base)
        #expect(DurableEditController.edited(base, patch: .resetCrop, pin: Self.pin) == base)
        let turned = DurableEditController.edited(base, patch: .rotateQuarter(1), pin: Self.pin)
        #expect(turned.graphVersion == 3 && turned.providerConfig.isPinned && turned.crop.quarterTurns == 1 && turned.operationKinds == [.crop])
        let carried = DurableEditController.edited(base, values: DevelopValues(crop: turned.crop), pin: Self.pin)
        #expect(carried == turned, "the values carrier writes the same recipe as the patch (Develop hashes its frames with it)")
        let crop = try CropValues(left: 21336, top: 21336, right: 978_664, bottom: 978_664, angleHundredths: 172, constrain: true)
        let intent = String(decoding: try EditIntents.encode(EditIntents.Edit(
            base: try RevisionID(string: "11111111-1111-4111-8111-111111111111"),
            event: try HistoryEventID(string: "22222222-2222-4222-8222-222222222222"), expectedGeneration: 3,
            gesture: try GestureID(string: "33333333-3333-4333-8333-333333333333"), gestureKind: .tool,
            newRevision: try RevisionID(string: "44444444-4444-4444-8444-444444444444"), patch: .setCrop(crop, .straighten), pin: nil,
            recipeHash: FakeDigester.digest(Data("r".utf8)), variant: try VariantID(string: "55555555-5555-4555-8555-555555555555")
        )), as: UTF8.self)
        #expect(intent.contains(#""gestureKind":"tool""#) && !intent.contains("autoToneAlgorithm"), "\(intent)")
        #expect(intent.contains(#""patch":{"setCrop":{"crop":{"angle":1.72,"aspect":"original","bottom":0.978664,"constrain":true,"flipH":false,"left":0.021336,"quarterTurns":0,"right":0.978664,"top":0.021336},"step":"straighten"}}"#), "\(intent)")
    }

    @MainActor
    @Test("P-2: a committed crop session is one revision; turn, flip and reset are one each; undo and redo walk through every one")
    func geometryCommands() async throws {
        let (store, service, variant, baseline, log) = await Self.setUp()
        // Constrain on (ADR-067: off by default), so the straighten refits the rectangle.
        var session = CropSession(variantID: variant, entry: Self.constrained, sourceWidth: Self.width, sourceHeight: Self.height)
        session.setAngle(hundredths: 100)
        session.setAngle(hundredths: 172)
        session.setAspect(.original)
        guard case .commit(let patch) = CropSessionEnd.committing(session) else {
            Issue.record("the session has changes")
            return
        }
        let cropped = try #require(service.submit(patch, to: variant, gesture: Self.toolGesture(session)))
        #expect(service.undoStep(for: variant) == HistoryMenuStep(enabled: true, title: "Undo Straighten"))
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(store.head(variant)?.0 == cropped.newRevisionID && store.head(variant)?.1 == 1, "many changes in the tool, one revision")
        let head = Self.text(store.recipe(cropped.newRevisionID!))
        #expect(head.contains(#"{"id":"crop","params":{"angle":1.72,"aspect":"original","bottom":0.978664,"constrain":true,"flipH":false,"left":0.021336,"quarterTurns":0,"right":0.978664,"top":0.021336},"version":1}"#), "\(head)")
        #expect(head.contains(#""graphVersion":3"#) && head.contains(#""decoderSelection":"pinned""#))

        let command = GestureReference(gestureID: GestureID(), kind: .command, pin: Self.pin)
        let turned = try #require(service.submit(.rotateQuarter(1), to: variant, gesture: command))
        let exposed = try #require(service.submit(.setExposure(.clamping(hundredths: 37)), to: variant, gesture: S05.gesture()))
        let flipped = try #require(service.submit(.flip(.vertical), to: variant, gesture: GestureReference(gestureID: GestureID(), kind: .command, pin: Self.pin)))
        let reset = try #require(service.submit(.resetCrop, to: variant, gesture: GestureReference(gestureID: GestureID(), kind: .command, pin: Self.pin)))
        #expect(service.undoStep(for: variant).title == "Undo Reset Crop")
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(store.head(variant)?.0 == reset.newRevisionID && store.head(variant)?.1 == 5)
        #expect(log.submitted.map(\.kind) == ["edit.geometry", "edit.geometry", "edit.exposure", "edit.geometry", "edit.geometry"])
        #expect(log.submitted.map(\.label) == ["Straighten", "Rotate Right", "Exposure", "Flip Vertical", "Reset Crop"])
        #expect(log.submitted.map(\.hundredths) == [nil, nil, 37, nil, nil] && log.acknowledgedKinds.count == 5)
        let afterReset = try #require(service.predictedRecipe(for: variant))
        #expect(afterReset.crop == Self.constrained && afterReset.exposure.hundredths == 37 && afterReset.operationKinds == [.exposure, .crop],
                "Reset Crop resets only the crop, and keeps its Constrain flag (ADR-067)")
        let flippedText = Self.text(store.recipe(flipped.newRevisionID!))
        #expect(flippedText.contains(#""flipH":true"#) && flippedText.contains(#""quarterTurns":3"#) && flippedText.contains(#""angle":1.72"#), "\(flippedText)")
        #expect(Self.text(store.recipe(exposed.newRevisionID!)).contains(#""quarterTurns":1"#), "an exposure edit keeps the crop")

        // ⌘Z five times, then ⇧⌘Z five times.
        let expected: [(RevisionID?, Int, Bool)] = [
            (flipped.newRevisionID, 3, true), (exposed.newRevisionID, 1, false), (turned.newRevisionID, 1, false),
            (cropped.newRevisionID, 0, false), (baseline, 0, false),
        ]
        for (revision, turns, flip) in expected {
            service.undo(variant)
            #expect(await S05.waitUntil { service.pendingCount == 0 })
            #expect(store.head(variant)?.0 == revision)
            let predicted = try #require(service.predictedRecipe(for: variant))
            #expect(predicted.crop.quarterTurns == turns && predicted.crop.flipH == flip, "after undo to \(String(describing: revision))")
        }
        #expect(service.predictedRecipe(for: variant)?.crop.isIdentity == true && Self.text(store.recipe(baseline)).contains(#""graphVersion":1"#))
        #expect(await S05.waitUntil { service.redoStep(for: variant).title == "Redo Straighten" }, "\(service.redoStep(for: variant))")
        for _ in 0..<5 {
            service.redo(variant)
            #expect(await S05.waitUntil { service.pendingCount == 0 })
        }
        #expect(store.head(variant)?.0 == reset.newRevisionID && service.predictedRecipe(for: variant)?.crop == Self.constrained)
        service.undo(variant)
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        let restored = try #require(service.predictedRecipe(for: variant))
        #expect(restored.crop.angleHundredths == 172 && restored.crop.left == 21336 && restored.crop.dihedral == DihedralTransform.turns(3, flipH: true),
                "⌘Z after Reset Crop restores the crop exactly")
        // The same turn again from here is a change; four turns are not.
        #expect(service.transientRecipe(for: variant, patch: .rotateQuarter(4), pin: nil) == restored)
        #expect(service.transientRecipe(for: variant, patch: .rotateQuarter(1), pin: nil) != restored)
    }

    @MainActor
    @Test("Escape cancels an uncommitted crop without history: the checkpoint is deleted, no command, no revision")
    func escapeCancels() async throws {
        let clock = TestClock()
        let (store, service, variant, baseline, log) = await Self.setUp(clock: clock)
        var session = CropSession(variantID: variant, entry: .identity, sourceWidth: Self.width, sourceHeight: Self.height)
        session.setAngle(hundredths: 100)
        service.gestureChanged(session.gestureID, variantID: variant, patch: session.patch, pin: Self.pin)
        #expect(service.saveState == .saving(pending: 0, waitingForDisk: false))
        clock.advance(1.1)
        session.setAngle(hundredths: 172)
        service.gestureChanged(session.gestureID, variantID: variant, patch: session.patch, pin: Self.pin)
        #expect(await S05.waitUntil { store.checkpointCount == 1 })
        let checkpoint = try #require(try await store.recoveryCheckpoints().first)
        #expect(Self.text(checkpoint.recipe).contains(#""angle":1.72"#) && checkpoint.baseRevisionID == baseline && checkpoint.gestureID == session.gestureID)
        // Escape.
        service.gestureCancelled(session.gestureID)
        #expect(await S05.waitUntil { store.checkpointCount == 0 })
        #expect(store.head(variant)?.0 == baseline && store.head(variant)?.1 == 0, "no revision")
        #expect(log.submitted.isEmpty && log.queuedKinds.isEmpty && service.pendingCount == 0 && service.failure == nil)
        #expect(service.undoStep(for: variant).enabled == false, "no history step")
        #expect(service.predictedRecipe(for: variant)?.crop.isIdentity == true)
    }

    @MainActor
    @Test("A crop session is checkpointed with its transient recipe; Done commits exactly that recipe and removes the checkpoint")
    func sessionCheckpointAndCommit() async throws {
        let clock = TestClock()
        let (store, service, variant, _, log) = await Self.setUp(clock: clock)
        var session = CropSession(variantID: variant, entry: .identity, sourceWidth: Self.width, sourceHeight: Self.height)
        session.setAspect(.ratio(width: 1, height: 1))
        service.gestureChanged(session.gestureID, variantID: variant, patch: session.patch, pin: Self.pin)
        clock.advance(1.1)
        session.setAngle(hundredths: -250)
        service.gestureChanged(session.gestureID, variantID: variant, patch: session.patch, pin: Self.pin)
        #expect(await S05.waitUntil { store.checkpointCount == 1 })
        let bytes = Self.text(try #require(try await store.recoveryCheckpoints().first).recipe)
        #expect(bytes.contains(#""angle":-2.5"#) && bytes.contains(#""aspect":{"h":1,"w":1}"#), "\(bytes)")
        let ticket = try #require(service.submit(session.patch, to: variant, gesture: Self.toolGesture(session)))
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(store.checkpointCount == 0)
        #expect(Self.text(store.recipe(ticket.newRevisionID!)) == bytes, "the commit writes exactly the checkpointed recipe")
        #expect(log.submitted.map(\.label) == ["Crop"] && store.head(variant)?.1 == 1)
        #expect(log.checkpoints.contains("written"))
    }

    @MainActor
    @Test("Launch recovery names a recovered crop session from its values: 'Recovered Straighten (not saved before quit)'")
    func recoveryLabel() async throws {
        let store = FakeEditStore()
        let variant = VariantID()
        let baseline = store.addVariant(variant, asset: S05.asset, recipe: S05.baselineBytes())
        let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: S05.asset), exposure: .zero)
        let crop = CropEditing.setAngle(172, in: .identity, sourceWidth: Self.width, sourceHeight: Self.height)
        let recipe = DurableEditController.edited(base, patch: .setCrop(crop, .straighten), pin: Self.pin)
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
        #expect(state.undo?.label == "Recovered Straighten (not saved before quit)" && state.undo?.target == baseline, "⌘Z removes it")
        #expect(Self.text(state.headRecipe) == String(decoding: bytes, as: UTF8.self) && store.checkpointCount == 0)
    }

    // MARK: Library turns (C16-7)

    @MainActor
    @Test("The per-target planner turns each photo relative to its own turns: pinned, graph 3, hashed; unreadable and unpinnable heads are skipped")
    func rotatePlanner() throws {
        let planner = RotateBatchPlanner(codec: FakeRecipeCodec(), digester: FakeDigester())
        let asset = S05.asset
        let codec = FakeRecipeCodec()
        func decoded(_ outcome: RotateTargetOutcome) throws -> DevelopRecipe {
            guard case .apply(let bytes, let hash) = outcome else {
                Issue.record("skipped: \(outcome)")
                throw PhotoError(.invalidInput, safeDiagnostic: "skipped")
            }
            #expect(hash == FakeDigester.digest(bytes))
            return try codec.decode(bytes, ownerAssetID: asset, context: .read)
        }
        // An import baseline (providerDefault, graph 1).
        let left = try decoded(planner.outcome(headRecipe: S05.baselineBytes(), assetID: asset, turn: .rotateLeft, pin: Self.pin))
        #expect(left.crop.dihedral == DihedralTransform.turns(3) && left.graphVersion == 3 && left.providerConfig.isPinned && left.crop.isFullFrame)
        #expect(planner.outcome(headRecipe: S05.baselineBytes(), assetID: asset, turn: .rotateLeft, pin: nil) == .skip(reason: "decoderUnresolved"),
                "exactly as a single edit of an unpinned photo is refused when the decoder cannot be resolved")
        #expect(planner.outcome(headRecipe: Data("{".utf8), assetID: asset, turn: .rotateRight, pin: Self.pin) == .skip(reason: "unsupportedRecipe"))
        #expect(planner.outcome(headRecipe: S05.baselineBytes(AssetID()), assetID: asset, turn: .rotateRight, pin: Self.pin) == .skip(reason: "unsupportedRecipe"),
                "a recipe of another asset")
        // A cropped, straightened, already turned head: the rectangle and angle stay; the turn composes.
        let crop = try CropValues(left: 100_000, top: 200_000, right: 900_000, bottom: 800_000, angleHundredths: 172, aspect: .free, dihedral: .turns(1))
        let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .clamping(hundredths: 37))
        let head = DurableEditController.edited(base, patch: .setCrop(crop, .crop), pin: Self.pin)
        var bytes = try RecipeEncoder.encode(head)
        var recipe = head
        for expectedTurns in [2, 3, 0, 1] {
            recipe = try decoded(planner.outcome(headRecipe: bytes, assetID: asset, turn: .rotateRight, pin: nil))
            #expect(recipe.crop.quarterTurns == expectedTurns && recipe.crop.left == 100_000 && recipe.crop.angleHundredths == 172 && recipe.exposure.hundredths == 37)
            bytes = try RecipeEncoder.encode(recipe)
        }
        let headBytes = try RecipeEncoder.encode(head)
        #expect(recipe == head && bytes == headBytes, "four quarter turns return the head's own bytes")
        let flipped = try decoded(planner.outcome(headRecipe: bytes, assetID: asset, turn: .flipVertical, pin: nil))
        #expect(flipped.crop.dihedral == DihedralTransform.turns(1).flippedVertically())
        let mirrored = try decoded(planner.outcome(headRecipe: S05.baselineBytes(), assetID: asset, turn: .flipHorizontal, pin: Self.pin))
        #expect(mirrored.crop.dihedral == DihedralTransform.turns(0, flipH: true))
    }

    @Test("Library turn labels: the batch entry, each photo's step, the footer feedback, the proposed batch kinds")
    func turnLabels() {
        #expect(LibraryTurn.allCases.map(\.batchKind) == ["develop.rotateLeft", "develop.rotateRight", "develop.flipHorizontal", "develop.flipVertical"])
        #expect(LibraryTurn.rotateLeft.batchLabel(count: 3) == "Rotate Left (3 Photos)" && LibraryTurn.rotateRight.batchLabel(count: 1) == "Rotate Right (1 Photo)")
        #expect(LibraryTurn.rotateLeft.eventLabel(count: 1) == "Rotate Left" && LibraryTurn.flipVertical.eventLabel(count: 3) == "Flip Vertical (batch of 3)")
        #expect(LibraryTurn.rotateLeft.feedback(count: 3) == "Rotated 3 photos left" && LibraryTurn.flipHorizontal.feedback(count: 1) == "Flipped 1 photo horizontally")
        for turn in LibraryTurn.allCases {
            #expect(turn.patch.historyLabel == turn.step.label && turn.patch.commandKind == "edit.geometry")
        }
        #expect(LibraryTurn.rotateLeft.patch == .rotateQuarter(-1) && LibraryTurn.flipVertical.patch == .flip(.vertical))
    }

    @MainActor
    @Test("Library ⌘[ ⌘] go through the one batch seam: unavailable with a reason until it is registered, then one submission of the frozen, distinct selection")
    func libraryRotateSeam() {
        let first = VariantID(), second = VariantID()
        let selection = SelectionSnapshot(variantIDs: [first, second, first], focused: first, displayGeneration: 4)
        let command = LibraryRotateCommand()
        #expect(command.blockedReason(targetCount: 2) == LibraryRotateCommand.unavailableReason && !command.perform(.rotateLeft, selection: selection),
                "never a per-photo fallback that Library ⌘Z could not undo as one unit")
        #expect(LibraryRotateCommand.unavailableReason.contains("Develop"))
        let service = RecordingRecipeBatchService()
        command.service = service
        #expect(command.blockedReason(targetCount: 0) == "Select a photo to rotate" && command.blockedReason(targetCount: 2) == nil)
        #expect(!command.perform(.rotateLeft, selection: SelectionSnapshot(variantIDs: [], focused: nil, displayGeneration: 4)) && service.submitted.isEmpty)
        #expect(command.perform(.rotateLeft, selection: selection))
        #expect(service.submitted.count == 1 && service.submitted[0].turn == .rotateLeft && service.submitted[0].targets == [first, second]
            && service.submitted[0].scope == .selection)
        service.recipeBatchBlockedReason = "Another batch is running"
        #expect(command.blockedReason(targetCount: 2) == "Another batch is running" && !command.perform(.flipHorizontal, selection: selection))
        #expect(service.submitted.count == 1)
        service.recipeBatchBlockedReason = nil
        service.accepts = false
        #expect(!command.perform(.flipVertical, selection: selection) && service.submitted.count == 2, "a refusal by the batch path is reported")
    }
}
