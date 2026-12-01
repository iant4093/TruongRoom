import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoApplication

/// S12 on the durable command path (brief section 5; C-38): one revision per gesture on the
/// fourteen color grading rows, field patches composing on the predicted head, a hue that wraps,
/// a checkpointed gesture whose commit writes exactly the checkpointed recipe, the
/// recovered-step labels, and the rows' text and swatch helpers.
@Suite("S12 application: color grading rows on the durable path, text, swatch", .serialized)
struct S12GradeEditTests {
    typealias S05 = S05EditServiceTests
    typealias S09 = S09ToneEditTests

    static let pin = DecoderPin(providerID: "apple.cirawfilter", decoderVersion: "9")

    // MARK: Controls and the slider gesture

    @Test("Develop controls: the fourteen grading rows' identifiers, labels, patches, values and no Option view")
    func developControls() throws {
        #expect(DevelopControl.gradeRows.count == 14 && Set(DevelopControl.gradeRows).count == 14)
        #expect(DevelopControl.gradeRows.map(\.controlID) == [
            "grade.shadows.hue", "grade.shadows.sat", "grade.shadows.lum", "grade.midtones.hue", "grade.midtones.sat", "grade.midtones.lum",
            "grade.highlights.hue", "grade.highlights.sat", "grade.highlights.lum", "grade.global.hue", "grade.global.sat", "grade.global.lum",
            "grade.balance", "grade.blending",
        ])
        #expect(DevelopControl.grade(.range(.shadows, .hue)).label == "Shadows Hue" && DevelopControl.grade(.balance).label == "Color Grading Balance")
        for control in DevelopControl.gradeRows {
            #expect(control.isAvailable && control.clippingDiagnostic == nil, "\(control.controlID): available, no Option view (document 28)")
        }
        // A hue wraps; everything else is clamped to the control's range.
        #expect(DevelopControl.grade(.range(.shadows, .hue)).patch(364) == .setGrade(.range(.shadows, .hue), 4))
        #expect(DevelopControl.grade(.range(.shadows, .hue)).patch(-5) == .setGrade(.range(.shadows, .hue), 355))
        #expect(DevelopControl.grade(.range(.global, .saturation)).patch(140) == .setGrade(.range(.global, .saturation), 100))
        #expect(DevelopControl.grade(.range(.global, .luminance)).patch(-140) == .setGrade(.range(.global, .luminance), -100))
        #expect(DevelopControl.grade(.blending).patch(-3) == .setGrade(.blending, 0) && DevelopControl.grade(.balance).patch(101) == .setGrade(.balance, 100))
        let grade = try ColorGradeValues(shadows: try GradeRangeValues(hue: 220, saturation: 20), highlights: try GradeRangeValues(hue: 40, saturation: 25),
                                         balance: 20)
        let recipe = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: AssetID()), exposure: .zero).with(colorGrade: grade)
        #expect(DevelopControl.grade(.range(.shadows, .hue)).value(in: recipe) == 220 && DevelopControl.grade(.balance).value(in: recipe) == 20)
        #expect(DevelopControl.grade(.blending).value(in: recipe) == 50 && DevelopControl.grade(.range(.midtones, .saturation)).value(in: recipe) == 0)
        // The same through the values carrier (what Develop shows).
        var values = recipe.values
        for control in DevelopControl.basicPanel + DevelopControl.presenceRows + DevelopControl.mixerRows + DevelopControl.gradeRows {
            #expect(control.value(in: values) == control.value(in: recipe), "\(control.controlID)")
        }
        values = DevelopControl.grade(.range(.global, .luminance)).setting(-10, in: values)
        values = DevelopControl.grade(.range(.highlights, .hue)).setting(361, in: values)
        values = DevelopControl.grade(.blending).setting(500, in: values)
        values = DevelopControl.presence(.vibrance).setting(11, in: values)
        #expect(values.colorGrade.global.luminance == -10 && values.colorGrade.highlights.hue == 1 && values.colorGrade.blending == 100
            && values.colorGrade.shadows.hue == 220 && values.presence.vibrance == 11, "one control at a time; wrapped or clamped")
        // A photo that was never graded shows Blending 50 (U-4).
        #expect(DevelopControl.grade(.blending).value(in: DevelopValues.identity) == 50)
        #expect(DevelopControl.gradeRows.filter { $0 != .grade(.blending) }.allSatisfy { $0.value(in: DevelopValues.identity) == 0 })
    }

    @Test("SliderGestureTracker: a grading row is one gesture with its own patch; another row ends it; Escape restores")
    func sliderGestures() {
        var tracker = SliderGestureTracker()
        let variant = VariantID(), head = RevisionID()
        _ = tracker.begin(kind: .pointer, variantID: variant, baseHeadRevisionID: head, control: .grade(.range(.shadows, .hue)), value: 0)
        for value in [40, 180, 220] { tracker.update(value) }
        #expect(tracker.active?.patch == .setGrade(.range(.shadows, .hue), 220) && tracker.active?.updates == 3)
        let next = tracker.begin(kind: .keyboard, variantID: variant, baseHeadRevisionID: head, control: .grade(.range(.shadows, .saturation)), value: 0)
        #expect(next.ended?.patch == .setGrade(.range(.shadows, .hue), 220) && next.ended?.control == .grade(.range(.shadows, .hue)))
        tracker.update(5)
        tracker.update(20)
        let intent = tracker.end()
        #expect(intent?.patch == .setGrade(.range(.shadows, .saturation), 20) && intent?.before == 0 && intent?.after == 20 && intent?.kind == .keyboard)
        // A gesture that ends where it began makes no intent (Blending dragged away and back to 50).
        _ = tracker.begin(kind: .pointer, variantID: variant, baseHeadRevisionID: head, control: .grade(.blending), value: 50)
        tracker.update(80)
        tracker.update(50)
        #expect(tracker.end() == nil)
        _ = tracker.begin(kind: .pointer, variantID: variant, baseHeadRevisionID: head, control: .grade(.balance), value: 12)
        tracker.update(60)
        let cancelled = tracker.cancel()
        #expect(cancelled?.control == .grade(.balance) && cancelled?.before == 12 && tracker.active == nil)
    }

    // MARK: Text and swatch

    @Test("Row text: a hue reads 215°, a saturation and the Blending 5, a luminance and the Balance +15; typed text parses back")
    func text() {
        let hue = GradeField.range(.shadows, .hue), sat = GradeField.range(.shadows, .saturation), lum = GradeField.range(.global, .luminance)
        #expect(ColorGradeText.display(215, of: hue) == "215°" && ColorGradeText.display(0, of: hue) == "0°")
        #expect(ColorGradeText.display(5, of: sat) == "5" && ColorGradeText.display(100, of: .blending) == "100")
        #expect(ColorGradeText.display(15, of: .balance) == "+15" && ColorGradeText.display(-20, of: lum) == "-20" && ColorGradeText.display(0, of: lum) == "0")
        let cases: [(String, GradeField, Int?)] = [
            ("215", hue, 215), ("215°", hue, 215), (" 215 ° ", hue, 215), ("360", hue, 0), ("365°", hue, 5), ("-10", hue, 350), ("+7", hue, 7),
            ("5", sat, 5), ("140", sat, 140), ("+15", .balance, 15), ("−20", lum, -20), ("-20", lum, -20), ("100", .blending, 100),
            ("", hue, nil), ("°", hue, nil), ("1.5", sat, nil), ("abc", .balance, nil), ("1234", hue, nil), ("5°", sat, nil), ("+", lum, nil),
        ]
        for (text, field, expected) in cases {
            #expect(ColorGradeText.parse(text, of: field) == expected, "\"\(text)\" for \(field.token)")
        }
        // What is shown parses back to itself, for every field at its ends and default.
        for field in GradeField.allFields {
            for value in [field.minimum, field.defaultValue, field.maximum] {
                #expect(ColorGradeText.parse(ColorGradeText.display(value, of: field), of: field) == value, "\(field.token) \(value)")
            }
        }
    }

    @Test("Swatch: the wheel color of the hue number, filled by the saturation, an outline at saturation 0; never a control")
    func swatch() {
        func near(_ a: (red: Double, green: Double, blue: Double), _ b: (Double, Double, Double)) -> Bool {
            abs(a.red - b.0) <= 1e-12 && abs(a.green - b.1) <= 1e-12 && abs(a.blue - b.2) <= 1e-12
        }
        // Red 0, yellow 60, green 120, cyan 180, blue 240, magenta 300 (the reading the hue map's anchors use).
        #expect(near(ColorGradeSwatch.sRGB(hue: 0), (1, 0, 0)) && near(ColorGradeSwatch.sRGB(hue: 60), (1, 1, 0)))
        #expect(near(ColorGradeSwatch.sRGB(hue: 120), (0, 1, 0)) && near(ColorGradeSwatch.sRGB(hue: 180), (0, 1, 1)))
        #expect(near(ColorGradeSwatch.sRGB(hue: 240), (0, 0, 1)) && near(ColorGradeSwatch.sRGB(hue: 300), (1, 0, 1)))
        #expect(near(ColorGradeSwatch.sRGB(hue: 30), (1, 0.5, 0)) && near(ColorGradeSwatch.sRGB(hue: 210), (0, 0.5, 1)))
        #expect(near(ColorGradeSwatch.sRGB(hue: 360), (1, 0, 0)) && near(ColorGradeSwatch.sRGB(hue: 359), (1, 0, 1.0 / 60)))
        for hue in 0..<360 {
            let color = ColorGradeSwatch.sRGB(hue: hue)
            #expect(max(color.red, color.green, color.blue) == 1 && min(color.red, color.green, color.blue) == 0, "fully saturated at \(hue)")
        }
        #expect(ColorGradeSwatch.fill(saturation: 0) == 0 && ColorGradeSwatch.fill(saturation: 100) == 1)
        #expect(ColorGradeSwatch.fill(saturation: 1) > 0.35 && ColorGradeSwatch.fill(saturation: 5) < ColorGradeSwatch.fill(saturation: 50))
        #expect(ColorGradeSwatch.description(hue: 215, saturation: 5) == "hue 215°, saturation 5")
        #expect(ColorGradeSwatch.description(hue: 215, saturation: 0) == "hue 215°, no tint (saturation 0)")
    }

    // MARK: Recipes the edit path writes

    @MainActor
    @Test("edited(): a grading patch pins the decoder and writes graph 3; the values carrier writes the same recipe as the patch")
    func editedRecipes() throws {
        let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: S05.asset), exposure: .zero)
        #expect(DurableEditController.edited(base, patch: .setGrade(.blending, 50), pin: Self.pin) == base, "no change: the head itself")
        #expect(DurableEditController.edited(base, patch: .setGrade(.range(.shadows, .hue), 360), pin: Self.pin) == base, "360 is 0")
        let hue = DurableEditController.edited(base, patch: .setGrade(.range(.shadows, .hue), 220), pin: Self.pin)
        #expect(hue.graphVersion == 3 && hue.providerConfig.isPinned && hue.colorGrade.shadows.hue == 220 && hue.operationKinds == [.colorGrade])
        #expect(hue.colorGrade.isRenderIdentity, "a stored-but-inert change is still a change of the recipe (it must be saved)")
        let tinted = DurableEditController.edited(hue, patch: .setGrade(.range(.shadows, .saturation), 20), pin: Self.pin)
        let tintedShadows = try GradeRangeValues(hue: 220, saturation: 20)
        #expect(tinted.colorGrade.shadows == tintedShadows && !tinted.colorGrade.isRenderIdentity)
        // The carrier (what Develop hashes its frames with) equals the patch path.
        var values = base.values
        values.colorGrade = values.colorGrade.with(.range(.shadows, .hue), 220)
        #expect(DurableEditController.edited(base, values: values, pin: Self.pin) == hue)
        values.colorGrade = values.colorGrade.with(.range(.shadows, .saturation), 20)
        let carried = DurableEditController.edited(base, values: values, pin: Self.pin)
        #expect(carried == tinted)
        let carriedBytes = try carried.encoded(), tintedBytes = try tinted.encoded()
        #expect(carriedBytes == tintedBytes, "the transient hash during a drag is the committed hash")
        // After the mixer in the stored bytes.
        let withMixer = DurableEditController.edited(tinted, patch: .setTreatment(.grayscale), pin: Self.pin)
        #expect(withMixer.operationKinds == [.colorMixer, .colorGrade])
        // Back to every default: a pinned, graph-3 recipe with no operations.
        let stored = DurableEditController.edited(base, patch: .setGrade(.blending, 100), pin: Self.pin)
        let back = DurableEditController.edited(stored, patch: .setGrade(.blending, 50), pin: Self.pin)
        #expect(stored.operationKinds == [.colorGrade] && back.operations.isEmpty && back.graphVersion == 3 && back != base)
    }

    @Test("Edit intents carry the setGrade patch; earlier intents keep their bytes")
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
        let hue = try intent(.setGrade(.range(.shadows, .hue), 220))
        #expect(hue.contains(#""patch":{"setGrade":{"field":"shadows.hue","value":220}}"#) && !hue.contains("autoToneAlgorithm"))
        let luminance = try intent(.setGrade(.range(.global, .luminance), -10))
        #expect(luminance.contains(#""patch":{"setGrade":{"field":"global.lum","value":-10}}"#))
        let blending = try intent(.setGrade(.blending, 30))
        #expect(blending.contains(#""patch":{"setGrade":{"field":"blending","value":30}}"#))
        let presence = try intent(.setPresence(.vibrance, 11))
        #expect(presence.contains(#""patch":{"setPresence":{"field":"vibrance","value":11}}"#), "an S10 intent keeps its bytes")
        let exposure = try intent(.setExposure(.clamping(hundredths: 37)))
        #expect(exposure.contains(#""patch":{"setExposure":{"hundredths":37}}"#), "the bytes of an exposure intent are what S05 wrote")
    }

    // MARK: PATCH

    @MainActor
    @Test("PATCH: queued grading patches compose on the predicted head: one revision each, every value in the head (RU-1's values)")
    func queuedPatchesCompose() async throws {
        let (store, service, variant, _, log) = await S09.setUp()
        store.closeGate()
        let patches: [EditPatch] = [
            .setGrade(.range(.shadows, .hue), 220), .setGrade(.range(.shadows, .saturation), 20), .setGrade(.range(.highlights, .hue), 40),
            .setGrade(.range(.highlights, .saturation), 25), .setGrade(.balance, 30), .setGrade(.blending, 30),
            .setGrade(.range(.global, .luminance), -10),
        ]
        var tickets: [CommandTicket] = []
        for patch in patches {
            tickets.append(try #require(service.submit(patch, to: variant, gesture: S05.gesture())))
        }
        #expect(service.saveState == .saving(pending: 7, waitingForDisk: false))
        #expect(service.undoStep(for: variant) == HistoryMenuStep(enabled: true, title: "Undo Global Luminance"))
        store.openGate()
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(store.head(variant)?.0 == tickets[6].newRevisionID && store.head(variant)?.1 == 7, "seven revisions")
        let head = S09.text(store.recipe(tickets[6].newRevisionID!))
        #expect(head.contains(
            #"{"id":"colorGrade","params":{"balance":30,"blending":30,"global":{"hue":0,"lum":-10,"sat":0},"highlights":{"hue":40,"lum":0,"sat":25},"midtones":{"hue":0,"lum":0,"sat":0},"shadows":{"hue":220,"lum":0,"sat":20}},"version":1}"#
        ), "\(head)")
        #expect(head.contains(#""graphVersion":3"#) && head.contains(#""decoderSelection":"pinned""#))
        // Each intermediate revision has exactly the patches before it: the first stores a hue with no tint yet.
        let first = S09.text(store.recipe(tickets[0].newRevisionID!))
        #expect(first.contains(#""shadows":{"hue":220,"lum":0,"sat":0}"#) && first.contains(#""blending":50"#), "\(first)")
        #expect(S09.text(store.recipe(tickets[4].newRevisionID!)).contains(#""balance":30,"blending":50"#))
        let predicted = try #require(service.predictedRecipe(for: variant))
        #expect(predicted.colorGrade.shadows.hue == 220 && predicted.colorGrade.blending == 30 && predicted.colorGrade.global.luminance == -10)
        #expect(log.submitted.map(\.kind) == [String](repeating: "edit.grade", count: 7))
        #expect(log.submitted.map(\.label) == ["Shadows Hue", "Shadows Saturation", "Highlights Hue", "Highlights Saturation",
                                               "Color Grading Balance", "Color Grading Blending", "Global Luminance"])
        #expect(log.submitted.allSatisfy { $0.hundredths == nil })
        #expect(log.acknowledgedKinds == [String](repeating: "edit.grade", count: 7))
        let state = try await store.historyState(for: variant)
        #expect(state.undo?.label == "Global Luminance" && state.undo?.target == tickets[5].newRevisionID)
    }

    @MainActor
    @Test("⌘Z walks the grading steps back one by one; the stored hue outlives its saturation; redo restores")
    func undoRedo() async throws {
        let (store, service, variant, baseline, _) = await S09.setUp()
        var revisions: [RevisionID] = []
        for patch in [EditPatch.setGrade(.range(.shadows, .hue), 220), .setGrade(.range(.shadows, .saturation), 20), .setGrade(.blending, 100)] {
            let ticket = try #require(service.submit(patch, to: variant, gesture: S05.gesture()))
            revisions.append(try #require(ticket.newRevisionID))
        }
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        let shown = S09ShownRecipes()
        service.onPredictedHeadChanged = { _, recipe in shown.values.append(recipe) }
        service.undo(variant)
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(store.head(variant)?.0 == revisions[1] && shown.values.last?.colorGrade.blending == 50, "⌘Z removed the Blending step only")
        let tintedShadows = try GradeRangeValues(hue: 220, saturation: 20)
        #expect(shown.values.last?.colorGrade.shadows == tintedShadows)
        service.undo(variant)
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(store.head(variant)?.0 == revisions[0] && shown.values.last?.colorGrade.shadows.hue == 220
            && shown.values.last?.colorGrade.isRenderIdentity == true, "the hue stays; no tint")
        service.undo(variant)
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(store.head(variant)?.0 == baseline && shown.values.last?.colorGrade == .identity)
        #expect(service.redoStep(for: variant) == HistoryMenuStep(enabled: true, title: "Redo Shadows Hue"))
        service.redo(variant)
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(store.head(variant)?.0 == revisions[0] && shown.values.last?.colorGrade.shadows.hue == 220)
    }

    // MARK: The gesture on the durable path

    @MainActor
    @Test("A grading drag is one checkpointed gesture and one revision: the commit writes exactly the checkpointed recipe")
    func gestureOneRevision() async throws {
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
        var tracker = SliderGestureTracker()
        let control = DevelopControl.grade(.range(.shadows, .saturation))
        let gesture = tracker.begin(kind: .pointer, variantID: variant, baseHeadRevisionID: baseline, control: control, value: 0).gesture
        tracker.update(8)
        service.gestureChanged(gesture.id, variantID: variant, patch: try #require(tracker.active?.patch), pin: Self.pin)
        #expect(service.saveState == .saving(pending: 0, waitingForDisk: false))
        clock.advance(1.1)
        tracker.update(20)
        let patch = try #require(tracker.active?.patch)
        service.gestureChanged(gesture.id, variantID: variant, patch: patch, pin: Self.pin)
        #expect(await S05.waitUntil { store.checkpointCount == 1 })
        let checkpoint = try #require(try await store.recoveryCheckpoints().first)
        let bytes = S09.text(checkpoint.recipe)
        #expect(bytes.contains(#""shadows":{"hue":0,"lum":0,"sat":20}"#) && bytes.contains(#""graphVersion":3"#), "\(bytes)")
        // The frame Develop shows during the drag is keyed by exactly these bytes.
        let transient = try #require(service.transientRecipe(for: variant, patch: patch, pin: Self.pin))
        #expect(S09.text(try transient.encoded()) == bytes)
        let intentResult = tracker.end()
        let intent = try #require(intentResult)
        let ticket = try #require(service.submit(intent.patch, to: variant,
                                                 gesture: GestureReference(gestureID: intent.gestureID, kind: intent.kind, pin: Self.pin)))
        #expect(service.undoStep(for: variant).title == "Undo Shadows Saturation")
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(store.checkpointCount == 0 && store.head(variant)?.0 == ticket.newRevisionID && store.head(variant)?.1 == 1, "one revision")
        #expect(S09.text(store.recipe(try #require(ticket.newRevisionID))) == bytes, "the commit writes exactly the checkpointed recipe")
        #expect(log.submitted.map(\.kind) == ["edit.grade"] && log.submitted.map(\.label) == ["Shadows Saturation"])
        // A gesture that ends on its starting value is cancelled: no command, nothing pending.
        let second = tracker.begin(kind: .pointer, variantID: variant, baseHeadRevisionID: try #require(ticket.newRevisionID),
                                   control: control, value: 20).gesture
        tracker.update(35)
        tracker.update(20)
        #expect(tracker.end() == nil)
        service.gestureCancelled(second.id)
        #expect(service.pendingCount == 0 && store.head(variant)?.1 == 1)
    }

    @MainActor
    @Test("Launch recovery names a grading gesture: 'Recovered Shadows Hue', 'Recovered Color Grading Balance' (not saved before quit)")
    func recoveryLabels() async throws {
        let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: S05.asset), exposure: .zero)
        let cases: [(EditPatch, String)] = [
            (.setGrade(.range(.shadows, .hue), 220), "Recovered Shadows Hue (not saved before quit)"),
            (.setGrade(.range(.highlights, .saturation), 25), "Recovered Highlights Saturation (not saved before quit)"),
            (.setGrade(.range(.global, .luminance), -10), "Recovered Global Luminance (not saved before quit)"),
            (.setGrade(.balance, 30), "Recovered Color Grading Balance (not saved before quit)"),
            (.setGrade(.blending, 100), "Recovered Color Grading Blending (not saved before quit)"),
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

    @Test("The open context and render request carry the grading values; a stored-but-inert grading is another recipe")
    func carrierInRequests() throws {
        let view = ViewTransform(zoom: .fit, center: .center, canvasPixelWidth: 100, canvasPixelHeight: 100)
        let values = DevelopValues(colorGrade: ColorGradeValues.identity.with(.range(.shadows, .saturation), 20).with(.range(.shadows, .hue), 220))
        let context = DevelopOpenContext(generation: 1, values: values, view: view, display: .sRGBFallback, catalogID: nil, inputTimestamp: nil)
        #expect(context.values.colorGrade.shadows.hue == 220 && !context.values.isIdentity)
        let plain = DevelopOpenContext(generation: 1, values: .identity, view: view, display: .sRGBFallback, catalogID: nil, inputTimestamp: nil)
        #expect(context != plain)
        let stored = DevelopValues(colorGrade: ColorGradeValues.identity.with(.blending, 100))
        #expect(!stored.isIdentity && stored.colorGrade.isRenderIdentity)
    }
}
