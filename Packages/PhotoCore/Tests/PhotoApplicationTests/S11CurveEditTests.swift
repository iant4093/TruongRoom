import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoApplication

/// S11 on the durable command path (brief section 5; C-38): the curve editor's rules, one
/// revision per gesture on a point curve, the parametric rows and the split handles, patches
/// composing on the predicted head, the Targeted Adjustment Tool's tone curve mode and its drag
/// as one checkpointed gesture, and the recovered-step labels.
@Suite("S11 application: curve editing rules, curve/parametric patches on the durable path, the targeted tone curve mode", .serialized)
struct S11CurveEditTests {
    typealias S05 = S05EditServiceTests
    typealias S09 = S09ToneEditTests

    static let pin = DecoderPin(providerID: "apple.cirawfilter", decoderVersion: "9")

    static func knots(_ pairs: [(Int, Int)]) -> [CurveKnot] { pairs.map { CurveKnot(x: $0.0, y: $0.1) } }
    static let identity = ToneCurveValues.identityKnots
    static let k5 = knots([(0, 10), (40, 36), (128, 130), (200, 212), (255, 245)])
    static let k2 = knots([(0, 0), (64, 40), (192, 215), (255, 255)])

    /// A sample of the tone curve's input: a gray of the given linear level.
    static func sample(gray: Double = 0.18) -> StageSample {
        StageSample(point: NormalizedPoint(x: 0.4, y: 0.6), surface: "fit", workingX: 100, workingY: 100, rgb: [gray, gray, gray],
                    oklab: [0.5, 0, 0], hue: 0, chroma: 0, bandWeights: [1, 0, 0, 0, 0, 0, 0, 0])
    }

    /// Runs the independent Python oracle (Tests/IndependentVerifier/s11_curve.py) on a spec.
    static func oracle(_ mode: String, spec: [String: Any], filePath: String = #filePath) throws -> [String: Any] {
        let root = URL(fileURLWithPath: filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let specURL = FileManager.default.temporaryDirectory.appending(path: "s11-spec-\(UUID().uuidString).json")
        try JSONSerialization.data(withJSONObject: spec).write(to: specURL)
        defer { try? FileManager.default.removeItem(at: specURL) }
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [root.appending(path: "Tests/IndependentVerifier/s11_curve.py").path(percentEncoded: false), mode,
                             specURL.path(percentEncoded: false)]
        process.standardOutput = pipe
        process.standardError = Pipe()
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    static func pairs(_ value: Any?) -> [[Int]] {
        (value as? [[NSNumber]])?.map { $0.map(\.intValue) } ?? []
    }

    // MARK: Controls and the slider gesture

    @Test("Develop controls: the parametric rows and splits have identifiers, labels, patches, values and no Option view")
    func developControls() throws {
        #expect(DevelopControl.parametricRows == [.parametric(.highlights), .parametric(.lights), .parametric(.darks), .parametric(.shadows)])
        #expect(DevelopControl.parametricRows.map(\.controlID)
            == ["curve.param.highlights", "curve.param.lights", "curve.param.darks", "curve.param.shadows"])
        #expect(DevelopControl.parametric(.midtoneSplit).controlID == "curve.split.midtone")
        #expect(DevelopControl.parametric(.highlights).label == "Curve Highlights" && DevelopControl.parametric(.shadowSplit).label == "Curve Shadow Split")
        for field in ParametricField.allCases {
            let control = DevelopControl.parametric(field)
            #expect(control.isAvailable && control.clippingDiagnostic == nil, "\(control.controlID): available, no Option view (document 28)")
            #expect(control.patch(7) == .setParametric(field, 7))
        }
        let curve = ToneCurveValues.identity.with(.shadows, 30).with(.midtoneSplit, 60)
        let recipe = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: AssetID()), exposure: .zero).with(toneCurve: curve)
        #expect(DevelopControl.parametric(.shadows).value(in: recipe) == 30 && DevelopControl.parametric(.midtoneSplit).value(in: recipe) == 60)
        #expect(DevelopControl.parametric(.highlightSplit).value(in: recipe) == 75 && DevelopControl.parametric(.darks).value(in: recipe) == 0)
        // The same through the values carrier (what Develop shows); a split is kept apart from its neighbors.
        var values = recipe.values
        for field in ParametricField.allCases {
            #expect(DevelopControl.parametric(field).value(in: values) == DevelopControl.parametric(field).value(in: recipe), "\(field)")
        }
        values = DevelopControl.parametric(.highlights).setting(-500, in: values)
        values = DevelopControl.parametric(.highlightSplit).setting(61, in: values)
        values = DevelopControl.presence(.vibrance).setting(11, in: values)
        #expect(values.toneCurve.parametric.highlights == -100 && values.toneCurve.parametric.splits == [25, 60, 65] && values.presence.vibrance == 11)
        #expect(values.toneCurve.parametric.shadows == 30, "one control at a time")
    }

    @Test("SliderGestureTracker: a region row or a split handle is one gesture with its own patch; Escape restores")
    func sliderGestures() {
        var tracker = SliderGestureTracker()
        let variant = VariantID(), head = RevisionID()
        _ = tracker.begin(kind: .pointer, variantID: variant, baseHeadRevisionID: head, control: .parametric(.highlights), value: 0)
        for value in [-10, -30, -50] { tracker.update(value) }
        #expect(tracker.active?.patch == .setParametric(.highlights, -50))
        let next = tracker.begin(kind: .keyboard, variantID: variant, baseHeadRevisionID: head, control: .parametric(.midtoneSplit), value: 50)
        #expect(next.ended?.patch == .setParametric(.highlights, -50) && next.ended?.control == .parametric(.highlights))
        tracker.update(55)
        tracker.update(60)
        let intent = tracker.end()
        #expect(intent?.patch == .setParametric(.midtoneSplit, 60) && intent?.before == 50 && intent?.after == 60 && intent?.kind == .keyboard)
        _ = tracker.begin(kind: .pointer, variantID: variant, baseHeadRevisionID: head, control: .parametric(.shadowSplit), value: 25)
        tracker.update(40)
        let cancelled = tracker.cancel()
        #expect(cancelled?.control == .parametric(.shadowSplit) && cancelled?.before == 25 && tracker.active == nil)
    }

    // MARK: The curve editor's rules

    @Test("Curve editing: add on the curve, move within the neighbors, keep the ends' x, remove an inner point, reset to the diagonal")
    func editingRules() throws {
        // Insert.
        let inserted = try #require(CurveEditing.inserting(CurveKnot(x: 128, y: 140), into: Self.identity))
        #expect(inserted.knots == Self.knots([(0, 0), (128, 140), (255, 255)]) && inserted.index == 1)
        let second = try #require(CurveEditing.inserting(CurveKnot(x: 64, y: 50), into: inserted.knots))
        #expect(second.knots == Self.knots([(0, 0), (64, 50), (128, 140), (255, 255)]) && second.index == 1)
        #expect(CurveEditing.inserting(CurveKnot(x: 128, y: 1), into: inserted.knots) == nil, "a knot is already at that x")
        #expect(CurveEditing.inserting(CurveKnot(x: 0, y: 9), into: Self.identity) == nil && CurveEditing.inserting(CurveKnot(x: 255, y: 9), into: Self.identity) == nil,
                "the end knots exist")
        let full = [CurveKnot(x: 0, y: 0)] + (1...62).map { CurveKnot(x: 4 * $0, y: 4 * $0) } + [CurveKnot(x: 255, y: 255)]
        #expect(full.count == 64 && CurveEditing.inserting(CurveKnot(x: 2, y: 2), into: full) == nil, "64 knots is the limit")
        #expect(CurveEditing.inserting(CurveKnot(x: 9, y: 9), into: Self.knots([(0, 0)])) == nil, "not a point curve")
        // Move: x is kept between the neighbors (x ± 1), y within 0…255; the ends keep their x.
        let base = second.knots
        #expect(CurveEditing.moving(1, toX: 70, y: 60, in: base) == Self.knots([(0, 0), (70, 60), (128, 140), (255, 255)]))
        #expect(CurveEditing.moving(1, toX: 200, y: 60, in: base)[1] == CurveKnot(x: 127, y: 60), "clamped below the next knot")
        #expect(CurveEditing.moving(2, toX: 10, y: 300, in: base)[2] == CurveKnot(x: 65, y: 255), "clamped above the previous knot; y clamped")
        #expect(CurveEditing.moving(1, toX: -9, y: -9, in: base)[1] == CurveKnot(x: 1, y: 0))
        #expect(CurveEditing.moving(0, toX: 50, y: 20, in: base)[0] == CurveKnot(x: 0, y: 20), "the first knot keeps x 0")
        #expect(CurveEditing.moving(3, toX: 50, y: 240, in: base)[3] == CurveKnot(x: 255, y: 240), "the last knot keeps x 255")
        #expect(CurveEditing.moving(9, toX: 50, y: 50, in: base) == base)
        // Every result is a point curve.
        for index in base.indices {
            for x in [-20, 0, 64, 65, 127, 128, 255, 400] {
                #expect(ToneCurveValues.isValid(CurveEditing.moving(index, toX: x, y: x, in: base)), "knot \(index) to \(x)")
            }
        }
        // Remove and reset.
        #expect(CurveEditing.removing(1, from: base) == inserted.knots && CurveEditing.removing(2, from: base)?.count == 3)
        #expect(CurveEditing.removing(0, from: base) == nil && CurveEditing.removing(3, from: base) == nil, "the ends cannot be removed")
        #expect(CurveEditing.resettingToIdentity(2, in: base)[2] == CurveKnot(x: 128, y: 128))
        #expect(CurveEditing.resettingToIdentity(0, in: Self.k5)[0] == CurveKnot(x: 0, y: 0) && CurveEditing.resettingToIdentity(4, in: Self.k5)[4] == CurveKnot(x: 255, y: 255))
        // Hit testing and the accessible description.
        #expect(CurveEditing.nearestKnot(toX: 66, y: 52, in: base, radius: 8) == 1 && CurveEditing.nearestKnot(toX: 100, y: 100, in: base, radius: 8) == nil)
        #expect(CurveEditing.nearestKnot(toX: 64, y: 70, in: base, radius: 8) == nil, "near in x but not in y")
        #expect(CurveEditing.index(ofX: 128, in: base) == 2 && CurveEditing.index(ofX: 129, in: base) == nil)
        #expect(CurveEditing.description(of: 2, in: base) == "Point 3 of 4, input 128, output 140")
    }

    @Test("CurveGestureTracker: one gesture per drag or run of keys; no intent when the knots end as they started; Escape restores")
    func curveGestures() {
        var tracker = CurveGestureTracker()
        let variant = VariantID(), head = RevisionID()
        #expect(tracker.end() == nil && tracker.cancel() == nil)
        let began = tracker.begin(kind: .pointer, variantID: variant, baseHeadRevisionID: head, curve: .master, knots: Self.identity)
        #expect(began.ended == nil && tracker.active?.before == Self.identity && tracker.active?.curve == .master)
        let step1 = Self.knots([(0, 0), (128, 128), (255, 255)]), step2 = Self.knots([(0, 0), (128, 140), (255, 255)])
        tracker.update(step1)
        tracker.update(step2)
        tracker.update(Self.knots([(0, 0), (128, 1), (128, 2), (255, 255)]))
        #expect(tracker.active?.current == step2 && tracker.active?.updates == 2, "a list that is not a point curve is ignored")
        #expect(tracker.active?.patch == .setToneCurve(.master, step2))
        // Beginning another gesture ends the live one with its intent.
        let next = tracker.begin(kind: .keyboard, variantID: variant, baseHeadRevisionID: head, curve: .red, knots: Self.identity)
        #expect(next.ended?.patch == .setToneCurve(.master, step2) && next.ended?.before == Self.identity && next.ended?.kind == .pointer)
        // A gesture that ends on its starting knots makes no intent.
        tracker.update(step1)
        tracker.update(Self.identity)
        #expect(tracker.end() == nil && tracker.active == nil)
        _ = tracker.begin(kind: .pointer, variantID: variant, baseHeadRevisionID: head, curve: .blue, knots: Self.k5)
        tracker.update(Self.k2)
        let cancelled = tracker.cancel()
        #expect(cancelled?.curve == .blue && cancelled?.before == Self.k5 && tracker.active == nil)
    }

    // MARK: Recipes the edit path writes

    @MainActor
    @Test("edited(): S11 patches pin the decoder and write graph 3; the values carrier writes the same recipe as the patch")
    func editedRecipes() throws {
        let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: S05.asset), exposure: .zero)
        #expect(DurableEditController.edited(base, patch: .setToneCurve(.master, Self.identity), pin: Self.pin) == base, "no change: the head itself")
        #expect(DurableEditController.edited(base, patch: .setParametric(.shadows, 0), pin: Self.pin) == base)
        #expect(DurableEditController.edited(base, patch: .setParametric(.midtoneSplit, 50), pin: Self.pin) == base)
        let curve = DurableEditController.edited(base, patch: .setToneCurve(.master, Self.k5), pin: Self.pin)
        #expect(curve.graphVersion == 3 && curve.providerConfig.isPinned && curve.toneCurve.master == Self.k5 && curve.operationKinds == [.toneCurve])
        let both = DurableEditController.edited(curve, patch: .setParametric(.highlights, -50), pin: Self.pin)
        #expect(both.toneCurve.master == Self.k5 && both.toneCurve.parametric.highlights == -50 && both.operationKinds == [.toneCurve])
        // The carrier (what Develop hashes its frames with) equals the patch path.
        var values = base.values
        values.toneCurve = values.toneCurve.with(.master, knots: Self.k5)
        #expect(DurableEditController.edited(base, values: values, pin: Self.pin) == curve)
        values.toneCurve = values.toneCurve.with(.highlights, -50)
        let carried = DurableEditController.edited(base, values: values, pin: Self.pin)
        let carriedBytes = try carried.encoded(), bothBytes = try both.encoded()
        #expect(carried == both && carriedBytes == bothBytes, "the transient hash during a drag is the committed hash")
        // Moved splits alone are a change of the recipe (they must be saved), though nothing renders.
        let stored = DurableEditController.edited(base, patch: .setParametric(.midtoneSplit, 60), pin: Self.pin)
        #expect(stored != base && stored.toneCurve.isRenderIdentity && stored.operationKinds == [.toneCurve])
        // Back to every default: a pinned, graph-3 recipe with no operations.
        let back = DurableEditController.edited(curve, patch: .setToneCurve(.master, Self.identity), pin: Self.pin)
        #expect(back.operations.isEmpty && back.graphVersion == 3 && back != base)
    }

    @Test("Edit intents carry the S11 patch; earlier intents keep their bytes")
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
        let curve = try intent(.setToneCurve(.master, Self.knots([(0, 0), (128, 140), (255, 255)])))
        #expect(curve.contains(#""patch":{"setToneCurve":{"kind":"master","knots":[[0,0],[128,140],[255,255]]}}"#) && !curve.contains("autoToneAlgorithm"))
        let parametric = try intent(.setParametric(.highlightSplit, 80))
        #expect(parametric.contains(#""patch":{"setParametric":{"field":"highlightSplit","value":80}}"#))
        let targeted = try intent(.applyTargetedCurve(Self.knots([(0, 0), (97, 88), (255, 255)])))
        #expect(targeted.contains(#""patch":{"applyTargetedCurve":{"knots":[[0,0],[97,88],[255,255]]}}"#))
        let presence = try intent(.setPresence(.vibrance, 11))
        #expect(presence.contains(#""patch":{"setPresence":{"field":"vibrance","value":11}}"#), "the bytes of an S10 intent are what S10 wrote")
    }

    // MARK: PATCH

    @MainActor
    @Test("PATCH: queued curve, parametric and Presence patches compose on the predicted head: one revision each, every value in the head")
    func queuedPatchesCompose() async throws {
        let (store, service, variant, _, log) = await S09.setUp()
        store.closeGate()
        let first = try #require(service.submit(.setToneCurve(.master, Self.k5), to: variant, gesture: S05.gesture()))
        let second = try #require(service.submit(.setParametric(.highlights, -50), to: variant, gesture: S05.gesture(.keyboard)))
        let third = try #require(service.submit(.setToneCurve(.red, Self.k2), to: variant, gesture: S05.gesture()))
        let fourth = try #require(service.submit(.setPresence(.vibrance, 11), to: variant, gesture: S05.gesture()))
        #expect(service.saveState == .saving(pending: 4, waitingForDisk: false))
        #expect(service.undoStep(for: variant) == HistoryMenuStep(enabled: true, title: "Undo Vibrance"))
        store.openGate()
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(store.head(variant)?.0 == fourth.newRevisionID && store.head(variant)?.1 == 4, "four revisions")
        let head = S09.text(store.recipe(fourth.newRevisionID!))
        #expect(head.contains(#""master":[[0,10],[40,36],[128,130],[200,212],[255,245]]"#), "\(head)")
        #expect(head.contains(#""parametric":{"darks":0,"highlights":-50,"lights":0,"shadows":0,"splits":[25,50,75]}"#), "\(head)")
        #expect(head.contains(#""red":[[0,0],[64,40],[192,215],[255,255]]"#) && head.contains(#""vibrance":11"#), "\(head)")
        #expect(head.contains(#""graphVersion":3"#) && head.contains(#""decoderSelection":"pinned""#))
        // Canonical order in the stored bytes: presence, then toneCurve.
        let presence = try #require(head.range(of: #""id":"presence""#)), curve = try #require(head.range(of: #""id":"toneCurve""#))
        #expect(presence.lowerBound < curve.lowerBound)
        // Each intermediate revision has exactly the patches before it.
        #expect(S09.text(store.recipe(first.newRevisionID!)).contains(#""highlights":0"#))
        #expect(S09.text(store.recipe(second.newRevisionID!)).contains(#""red":[[0,0],[255,255]]"#))
        #expect(!S09.text(store.recipe(third.newRevisionID!)).contains("presence"))
        let predicted = try #require(service.predictedRecipe(for: variant))
        #expect(predicted.toneCurve.master == Self.k5 && predicted.toneCurve.red == Self.k2 && predicted.toneCurve.parametric.highlights == -50)
        #expect(log.submitted.map(\.kind) == ["edit.curve", "edit.curve", "edit.curve", "edit.presence"])
        #expect(log.submitted.map(\.label) == ["Tone Curve", "Curve Highlights", "Red Channel Curve", "Vibrance"])
        #expect(log.submitted.allSatisfy { $0.hundredths == nil })
        let state = try await store.historyState(for: variant)
        #expect(state.undo?.label == "Vibrance" && state.undo?.target == third.newRevisionID)
    }

    @MainActor
    @Test("A curve drag is one checkpointed gesture and one revision: kind edit.curve, label 'Tone Curve'; Escape leaves none")
    func curveGestureOneRevision() async throws {
        let store = FakeEditStore()
        let variant = VariantID()
        let baseline = store.addVariant(variant, asset: S05.asset, recipe: S05.baselineBytes())
        let clock = TestClock()
        let service = DurableEditController(services: DurableEditController.Services(codec: FakeRecipeCodec(), digester: FakeDigester(), now: { clock.now }))
        let log = S09EventLog()
        service.onEvent = { log.record($0) }
        service.catalogChanged(store: store, writable: true)
        #expect(await S05.waitUntil { service.isReady })
        service.prepare(S05.record(variant, head: baseline))
        var tracker = CurveGestureTracker()
        // A click on the curve inserts the point; the drag moves it.
        let inserted = try #require(CurveEditing.inserting(CurveKnot(x: 128, y: 128), into: Self.identity))
        let began = tracker.begin(kind: .pointer, variantID: variant, baseHeadRevisionID: baseline, curve: .master, knots: Self.identity)
        tracker.update(inserted.knots)
        service.gestureChanged(began.gesture.id, variantID: variant, patch: try #require(tracker.active?.patch), pin: Self.pin)
        #expect(service.saveState == .saving(pending: 0, waitingForDisk: false))
        clock.advance(1.1)
        tracker.update(CurveEditing.moving(inserted.index, toX: 120, y: 150, in: inserted.knots))
        let patch = try #require(tracker.active?.patch)
        service.gestureChanged(began.gesture.id, variantID: variant, patch: patch, pin: Self.pin)
        #expect(await S05.waitUntil { store.checkpointCount == 1 })
        let checkpoint = try #require(try await store.recoveryCheckpoints().first)
        let bytes = S09.text(checkpoint.recipe)
        #expect(bytes.contains(#""master":[[0,0],[120,150],[255,255]]"#) && bytes.contains(#""graphVersion":3"#), "\(bytes)")
        // The frame Develop shows during the drag is keyed by exactly these bytes.
        let transient = try #require(service.transientRecipe(for: variant, patch: patch, pin: Self.pin))
        #expect(S09.text(try transient.encoded()) == bytes)
        let intentResult = tracker.end()
        let intent = try #require(intentResult)
        let ticket = try #require(service.submit(intent.patch, to: variant,
                                                 gesture: GestureReference(gestureID: intent.gestureID, kind: intent.kind, pin: Self.pin)))
        #expect(service.undoStep(for: variant).title == "Undo Tone Curve")
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(store.checkpointCount == 0 && store.head(variant)?.0 == ticket.newRevisionID && store.head(variant)?.1 == 1, "one revision")
        #expect(S09.text(store.recipe(try #require(ticket.newRevisionID))) == bytes, "the commit writes exactly the checkpointed recipe")
        #expect(log.submitted.map(\.kind) == ["edit.curve"] && log.submitted.map(\.label) == ["Tone Curve"])
        // Escape: the gesture is cancelled, its checkpoint goes, no command exists.
        let head = try #require(service.predictedRecipe(for: variant)).toneCurve.master
        let second = tracker.begin(kind: .pointer, variantID: variant, baseHeadRevisionID: try #require(ticket.newRevisionID), curve: .master, knots: head)
        tracker.update(CurveEditing.moving(1, toX: 120, y: 30, in: head))
        service.gestureChanged(second.gesture.id, variantID: variant, patch: try #require(tracker.active?.patch), pin: Self.pin)
        let cancelledResult = tracker.cancel()
        let cancelled = try #require(cancelledResult)
        #expect(cancelled.before == head)
        service.gestureCancelled(second.gesture.id)
        #expect(service.pendingCount == 0 && store.head(variant)?.1 == 1 && log.submitted.count == 1)
    }

    // MARK: The targeted tone curve mode (operator sheet 2.3)

    @Test("The tone curve mode of the targeted tool: its key, label, stage and no treatment; the mixer modes are unchanged")
    func targetedMode() {
        #expect(TargetedMode.allCases == [.hue, .saturation, .luminance, .grayMix, .toneCurve])
        #expect(TargetedMode.toneCurve.key == "t" && TargetedMode.toneCurve.label == "Targeted Tone Curve" && TargetedMode.toneCurve.menuTitle == "Tone Curve")
        #expect(TargetedMode.toneCurve.field == nil && TargetedMode.toneCurve.treatment == nil && TargetedMode.toneCurve.stage == .toneCurve)
        #expect(TargetedMode.toneCurve.controlID == "targeted.curve" && TargetedMode.saturation.controlID == "targeted.sat")
        #expect(TargetedMode.mixerModes.allSatisfy { $0.stage == .colorMixer && $0.field != nil })
        #expect(TargetedMode.mixerModes.map(\.menuTitle) == ["Hue", "Saturation", "Luminance", "Black & White Mix"])
        #expect(Set(TargetedMode.allCases.map(\.key)).count == 5, "five different keys")
        // The mixer's tracker does not begin in the tone curve mode.
        var mixer = TargetedAdjustmentTracker()
        mixer.enter(.toneCurve)
        #expect(mixer.begin(sample: S10ColorEditTests.sample(), values: .identity, variantID: VariantID(), baseHeadRevisionID: RevisionID()) == .ignored)
    }

    @Test("Targeted curve: the sampled tone is E(Y); a knot within 6 units is moved, else one is inserted on the curve; the drag changes only its y")
    func targetedCurveRules() throws {
        let sampleX = try #require(TargetedCurveTracker.encodedLuminance(rgb: [0.18, 0.18, 0.18]))
        #expect(abs(sampleX - (1.055 * pow(0.18, 1 / 2.4) - 0.055)) <= 1e-15)
        let xi = Int((sampleX * 255).rounded())
        #expect(xi == 118)
        // Luminance weights; clamping to [0, 1]; unusable samples.
        #expect(abs(try #require(TargetedCurveTracker.encodedLuminance(rgb: [1, 0, 0])) - TransferTRC.encode(0.2627)) <= 1e-15)
        #expect(TargetedCurveTracker.encodedLuminance(rgb: [4, 4, 4]) == 1 && TargetedCurveTracker.encodedLuminance(rgb: [-1, -1, -1]) == 0)
        #expect(TargetedCurveTracker.encodedLuminance(rgb: [0.1, 0.1]) == nil && TargetedCurveTracker.encodedLuminance(rgb: [.nan, 0, 0]) == nil)
        // On the identity: a knot is inserted on the curve at (xi, xi).
        let onIdentity = try #require(TargetedCurveTracker.target(sampleX: sampleX, in: Self.identity))
        #expect(onIdentity.inserted && onIdentity.index == 1 && onIdentity.knots == Self.knots([(0, 0), (xi, xi), (255, 255)]))
        // On K5: 118 is 10 units from the knot at 128, so a knot is inserted at round(255 · f(x_s)).
        let onK5 = try #require(TargetedCurveTracker.target(sampleX: sampleX, in: Self.k5))
        let curve = try #require(PointCurve(Self.k5))
        #expect(onK5.inserted && onK5.index == 2 && onK5.knots[2] == CurveKnot(x: xi, y: Int((curve(sampleX) * 255).rounded())))
        // A knot within 6 units is moved instead (the lower one on a tie).
        let near = Self.knots([(0, 0), (xi + 6, 140), (255, 255)])
        let moved = try #require(TargetedCurveTracker.target(sampleX: sampleX, in: near))
        #expect(!moved.inserted && moved.index == 1 && moved.knots == near)
        let far = Self.knots([(0, 0), (xi + 7, 140), (255, 255)])
        #expect(try #require(TargetedCurveTracker.target(sampleX: sampleX, in: far)).inserted)
        let tie = Self.knots([(0, 0), (xi - 3, 100), (xi + 3, 140), (255, 255)])
        #expect(try #require(TargetedCurveTracker.target(sampleX: sampleX, in: tie)).index == 1)
        // With 64 knots already, the nearest knot is moved whatever its distance.
        let full = [CurveKnot(x: 0, y: 0)] + (1...62).map { CurveKnot(x: 180 + $0, y: 180 + $0) } + [CurveKnot(x: 255, y: 255)]
        let onFull = try #require(TargetedCurveTracker.target(sampleX: sampleX, in: full))
        #expect(!onFull.inserted && onFull.index == 1 && onFull.knots == full)
        // The ends: a sample at black or white moves the end knot.
        #expect(try #require(TargetedCurveTracker.target(sampleX: 0, in: Self.k5)).index == 0)
        #expect(try #require(TargetedCurveTracker.target(sampleX: 1, in: Self.k5)).index == 4)
        #expect(TargetedCurveTracker.target(sampleX: 0.5, in: []) == nil)
        #expect(TargetedCurveTracker.nearestKnotDistance == 6)
    }

    @Test("Targeted curve drag: 2 points per unit, Shift one tenth, y clamped; no movement leaves the curve as it was; Escape restores")
    func targetedCurveDrag() throws {
        var tracker = TargetedCurveTracker()
        let variant = VariantID(), head = RevisionID()
        #expect(tracker.move(byPoints: -10, fine: false) == nil && tracker.end() == nil && tracker.cancel() == nil)
        guard case .began(let drag) = tracker.begin(sample: Self.sample(), master: Self.identity, variantID: variant, baseHeadRevisionID: head) else {
            Issue.record("the drag did not begin")
            return
        }
        #expect(drag.inserted && drag.targetX == 118 && drag.original == Self.identity && drag.start.count == 3 && !drag.hasMoved)
        #expect(drag.knots == Self.identity, "until the knot moves, the curve is the curve before the gesture")
        // A second mouse-down while a drag is live is ignored.
        #expect(tracker.begin(sample: Self.sample(), master: Self.identity, variantID: variant, baseHeadRevisionID: head) == .ignored)
        // 40 points down lowers the knot by 20.
        let loweredResult = tracker.move(byPoints: 40, fine: false)
        let lowered = try #require(loweredResult)
        #expect(lowered == Self.knots([(0, 0), (118, 98), (255, 255)]) && tracker.drag?.deltaUnits == -20 && tracker.drag?.hasMoved == true)
        // Shift: one tenth of the speed; a move too small to change the integer changes nothing.
        #expect(tracker.move(byPoints: 2, fine: true) == nil)
        let movedFine = tracker.move(byPoints: 18, fine: true)
        #expect(try #require(movedFine) == Self.knots([(0, 0), (118, 97), (255, 255)]))
        // Back to the start: the inserted knot is dropped again.
        let backResult = tracker.move(byPoints: -42, fine: false)
        let back = try #require(backResult)
        #expect(back == Self.identity && tracker.drag?.hasMoved == false)
        // Far up: clamped at 255.
        let movedFar = tracker.move(byPoints: -2000, fine: false)
        #expect(try #require(movedFar)[1] == CurveKnot(x: 118, y: 255))
        let endedResult = tracker.end()
        let ended = try #require(endedResult)
        #expect(ended.knots == Self.knots([(0, 0), (118, 255), (255, 255)]) && ended.drag.gestureID == drag.gestureID && tracker.drag == nil)
        // A plain click: no knots.
        _ = tracker.begin(sample: Self.sample(), master: Self.k5, variantID: variant, baseHeadRevisionID: head)
        let clickResult = tracker.end()
        let click = try #require(clickResult)
        #expect(click.knots == nil && click.drag.original == Self.k5)
        // Escape restores the curve before the gesture.
        _ = tracker.begin(sample: Self.sample(), master: Self.k5, variantID: variant, baseHeadRevisionID: head)
        _ = tracker.move(byPoints: -30, fine: false)
        #expect(tracker.cancel() == Self.k5 && tracker.drag == nil)
        // An unusable sample begins nothing.
        let bad = StageSample(point: .center, surface: "fit", workingX: 0, workingY: 0, rgb: [.nan, 0, 0], oklab: [0, 0, 0], hue: 0, chroma: 0,
                              bandWeights: [])
        #expect(tracker.begin(sample: bad, master: Self.k5, variantID: variant, baseHeadRevisionID: head) == .ignored)
    }

    @Test("Targeted curve against the independent oracle: 60 samples, curves and drags give the same knots")
    func targetedCurveOracle() throws {
        var state: UInt64 = 0x5117_0001
        func next(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int(state >> 33) % bound
        }
        let curves = [Self.identity, Self.k5, Self.k2, Self.knots([(0, 255), (255, 0)]), Self.knots([(0, 0), (128, 255), (255, 0)])]
        for index in 0..<60 {
            let rgb = [Double(next(1000)) / 800, Double(next(1000)) / 800, Double(next(1000)) / 800]
            let master = curves[index % curves.count]
            let delta = next(121) - 60
            let expected = try Self.oracle("tat", spec: ["rgb": rgb, "master": ToneCurveOperationElement.pairs(master), "deltaV": delta])
            var tracker = TargetedCurveTracker()
            let sample = StageSample(point: .center, surface: "fit", workingX: 10, workingY: 10, rgb: rgb, oklab: [0, 0, 0], hue: 0, chroma: 0,
                                     bandWeights: [1, 0, 0, 0, 0, 0, 0, 0])
            guard case .began(let drag) = tracker.begin(sample: sample, master: master, variantID: VariantID(), baseHeadRevisionID: RevisionID()) else {
                Issue.record("case \(index) did not begin")
                continue
            }
            #expect(abs(drag.sampleX - ((expected["sampleX"] as? NSNumber)?.doubleValue ?? -1)) <= 1e-12, "case \(index)")
            #expect(drag.targetX == (expected["targetX"] as? NSNumber)?.intValue || !drag.inserted, "case \(index)")
            #expect(drag.inserted == (expected["inserted"] as? NSNumber)?.boolValue && drag.index == (expected["index"] as? NSNumber)?.intValue, "case \(index)")
            #expect(ToneCurveOperationElement.pairs(drag.start) == Self.pairs(expected["start"]), "case \(index)")
            _ = tracker.move(byPoints: Double(-2 * delta), fine: false)
            let afterResult = tracker.end()
            let after = try #require(afterResult)
            #expect(ToneCurveOperationElement.pairs(after.knots ?? master) == Self.pairs(expected["knots"]), "case \(index): delta \(delta)")
        }
    }

    // MARK: The targeted drag on the durable path

    @MainActor
    @Test("A targeted curve drag is one checkpointed gesture and one revision: kind edit.curve, label 'Tone Curve (targeted)'")
    func targetedGestureOneRevision() async throws {
        let store = FakeEditStore()
        let variant = VariantID()
        let baseline = store.addVariant(variant, asset: S05.asset, recipe: S05.baselineBytes())
        let clock = TestClock()
        let service = DurableEditController(services: DurableEditController.Services(codec: FakeRecipeCodec(), digester: FakeDigester(), now: { clock.now }))
        let log = S09EventLog()
        service.onEvent = { log.record($0) }
        service.catalogChanged(store: store, writable: true)
        #expect(await S05.waitUntil { service.isReady })
        service.prepare(S05.record(variant, head: baseline))
        var tracker = TargetedCurveTracker()
        guard case .began(let drag) = tracker.begin(sample: Self.sample(), master: Self.identity, variantID: variant, baseHeadRevisionID: baseline) else {
            Issue.record("the drag did not begin")
            return
        }
        let firstResult = tracker.move(byPoints: 20, fine: false)
        let first = try #require(firstResult)
        service.gestureChanged(drag.gestureID, variantID: variant, patch: .applyTargetedCurve(first), pin: Self.pin)
        #expect(service.saveState == .saving(pending: 0, waitingForDisk: false))
        clock.advance(1.1)
        let secondResult = tracker.move(byPoints: 20, fine: false)
        let second = try #require(secondResult)
        service.gestureChanged(drag.gestureID, variantID: variant, patch: .applyTargetedCurve(second), pin: Self.pin)
        #expect(await S05.waitUntil { store.checkpointCount == 1 })
        let checkpoint = try #require(try await store.recoveryCheckpoints().first)
        let bytes = S09.text(checkpoint.recipe)
        #expect(bytes.contains(#""master":[[0,0],[118,98],[255,255]]"#) && bytes.contains(#""graphVersion":3"#), "\(bytes)")
        let transient = try #require(service.transientRecipe(for: variant, patch: .applyTargetedCurve(second), pin: Self.pin))
        #expect(S09.text(try transient.encoded()) == bytes)
        let endedResult = tracker.end()
        let ended = try #require(endedResult)
        let endedKnots = try #require(ended.knots)
        let submitted = service.submit(.applyTargetedCurve(endedKnots), to: variant,
                                       gesture: GestureReference(gestureID: drag.gestureID, kind: .pointer, pin: Self.pin))
        let ticket = try #require(submitted)
        #expect(service.undoStep(for: variant).title == "Undo Tone Curve (targeted)")
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(store.checkpointCount == 0 && store.head(variant)?.0 == ticket.newRevisionID && store.head(variant)?.1 == 1, "one revision")
        #expect(S09.text(store.recipe(try #require(ticket.newRevisionID))) == bytes, "the commit writes exactly the checkpointed recipe")
        #expect(log.submitted.map(\.kind) == ["edit.curve"] && log.submitted.map(\.label) == ["Tone Curve (targeted)"])
        // A drag that ends on its starting output is cancelled: no command, nothing pending.
        let master = try #require(service.predictedRecipe(for: variant)).toneCurve.master
        _ = tracker.begin(sample: Self.sample(), master: master, variantID: variant, baseHeadRevisionID: try #require(ticket.newRevisionID))
        #expect(tracker.drag?.inserted == false, "the knot at 118 is moved now")
        _ = tracker.move(byPoints: -6, fine: false)
        _ = tracker.move(byPoints: 6, fine: false)
        let unchangedResult = tracker.end()
        let unchanged = try #require(unchangedResult)
        #expect(unchanged.knots == nil)
        service.gestureCancelled(unchanged.drag.gestureID)
        #expect(service.pendingCount == 0 && store.head(variant)?.1 == 1)
    }

    @MainActor
    @Test("Launch recovery names an S11 gesture: 'Recovered Tone Curve', 'Recovered Curve Highlights' (not saved before quit)")
    func recoveryLabels() async throws {
        let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: S05.asset), exposure: .zero)
        let cases: [(EditPatch, String)] = [
            (.setToneCurve(.master, Self.k5), "Recovered Tone Curve (not saved before quit)"),
            (.setToneCurve(.blue, Self.k2), "Recovered Blue Channel Curve (not saved before quit)"),
            (.setParametric(.highlights, -50), "Recovered Curve Highlights (not saved before quit)"),
            (.setParametric(.shadowSplit, 20), "Recovered Curve Shadow Split (not saved before quit)"),
            (.applyTargetedCurve(Self.knots([(0, 0), (118, 98), (255, 255)])), "Recovered Tone Curve (not saved before quit)"),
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

    @Test("The open context and render request carry the tone curve; equal values under another recipe hash are another frame")
    func carrierInRequests() throws {
        let view = ViewTransform(zoom: .fit, center: .center, canvasPixelWidth: 100, canvasPixelHeight: 100)
        let values = DevelopValues(toneCurve: ToneCurveValues.identity.with(.master, knots: Self.k5))
        let context = DevelopOpenContext(generation: 1, values: values, view: view, display: .sRGBFallback, catalogID: nil, inputTimestamp: nil)
        #expect(context.values.toneCurve.master == Self.k5 && !context.values.isIdentity)
        let plain = DevelopOpenContext(generation: 1, values: .identity, view: view, display: .sRGBFallback, catalogID: nil, inputTimestamp: nil)
        #expect(context != plain)
    }
}
