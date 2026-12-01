import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoApplication

/// S10 on the durable command path (brief section 5; C-38): one revision per gesture on the
/// Presence and mixer rows, field patches composing on the predicted head, the treatment toggle
/// and the tab Reset as single commands, the Targeted Adjustment Tool's state machine and its
/// drag as one checkpointed gesture, and the recovered-step labels.
@Suite("S10 application: presence/mixer/treatment patches on the durable path, the targeted adjustment tool", .serialized)
struct S10ColorEditTests {
    typealias S05 = S05EditServiceTests
    typealias S09 = S09ToneEditTests

    static let pin = DecoderPin(providerID: "apple.cirawfilter", decoderVersion: "9")

    /// A sample of the mixer input with the weights of TAT-F1: h = 45.6° (w_red 0.2120, w_orange 0.7880).
    static func sample(hue: Double = 45.6, chroma: Double = 0.1, weights: [Double]? = nil) -> StageSample {
        let lightSkin = [0.21196805165884958, 0.7880319483411505, 0, 0, 0, 0, 0, 0]
        return StageSample(point: NormalizedPoint(x: 0.4, y: 0.6), surface: "fit", workingX: 100, workingY: 100, rgb: [0.3, 0.2, 0.15],
                           oklab: [0.6, 0.07, 0.07], hue: hue, chroma: chroma, bandWeights: weights ?? lightSkin)
    }

    /// Runs the independent Python oracle (Tests/IndependentVerifier/s10_color.py).
    static func oracle(_ arguments: [String], filePath: String = #filePath) throws -> [String: Any] {
        let root = URL(fileURLWithPath: filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [root.appending(path: "Tests/IndependentVerifier/s10_color.py").path(percentEncoded: false)] + arguments
        process.standardOutput = pipe
        process.standardError = Pipe()
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    // MARK: Controls and the slider gesture

    @Test("Develop controls: the Presence and mixer rows' identifiers, labels, patches, values and no Option view")
    func developControls() throws {
        #expect(DevelopControl.presenceRows == [.presence(.vibrance), .presence(.saturation)])
        #expect(DevelopControl.presenceRows.map(\.controlID) == ["presence.vibrance", "presence.saturation"])
        #expect(DevelopControl.mixerRows.count == 32 && Set(DevelopControl.mixerRows).count == 32)
        #expect(DevelopControl.mixerRows.prefix(3).map(\.controlID) == ["mixer.hue.red", "mixer.hue.orange", "mixer.hue.yellow"])
        #expect(DevelopControl.mixer(.saturation, .orange).controlID == "mixer.sat.orange" && DevelopControl.mixer(.gray, .magenta).controlID == "mixer.gray.magenta")
        #expect(DevelopControl.mixer(.luminance, .blue).label == "Blue Luminance" && DevelopControl.presence(.vibrance).label == "Vibrance")
        for control in DevelopControl.presenceRows + DevelopControl.mixerRows {
            #expect(control.isAvailable && control.clippingDiagnostic == nil, "\(control.controlID): available, no Option view (document 28)")
        }
        #expect(DevelopControl.presence(.vibrance).patch(140) == .setPresence(.vibrance, 100), "clamped to the control's range")
        #expect(DevelopControl.mixer(.hue, .aqua).patch(-140) == .setMixer(.hue, .aqua, -100))
        let recipe = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: AssetID()), exposure: .zero)
            .with(presence: try PresenceValues(saturation: -3, vibrance: 11)).with(colorMixer: ColorMixerValues.identity.with(.saturation, .orange, -20))
        #expect(DevelopControl.presence(.vibrance).value(in: recipe) == 11 && DevelopControl.presence(.saturation).value(in: recipe) == -3)
        #expect(DevelopControl.mixer(.saturation, .orange).value(in: recipe) == -20 && DevelopControl.mixer(.saturation, .red).value(in: recipe) == 0)
        // The same through the values carrier (what Develop shows).
        var values = recipe.values
        for control in DevelopControl.basicPanel + DevelopControl.presenceRows + DevelopControl.mixerRows {
            #expect(control.value(in: values) == control.value(in: recipe), "\(control.controlID)")
        }
        values = DevelopControl.mixer(.gray, .blue).setting(-30, in: values)
        values = DevelopControl.presence(.saturation).setting(500, in: values)
        values = DevelopControl.exposure.setting(37, in: values)
        values = DevelopControl.tone(.whites).setting(9, in: values)
        #expect(values.colorMixer[.gray, .blue] == -30 && values.presence.saturation == 100 && values.exposure.hundredths == 37
            && values.basicTone.whites == 9 && values.presence.vibrance == 11, "one control at a time; clamped")
    }

    @Test("SliderGestureTracker: a Presence or mixer row is one gesture with its own patch; Escape restores")
    func sliderGestures() {
        var tracker = SliderGestureTracker()
        let variant = VariantID(), head = RevisionID()
        _ = tracker.begin(kind: .pointer, variantID: variant, baseHeadRevisionID: head, control: .presence(.vibrance), value: 0)
        for value in [3, 8, 11] { tracker.update(value) }
        #expect(tracker.active?.patch == .setPresence(.vibrance, 11))
        let next = tracker.begin(kind: .keyboard, variantID: variant, baseHeadRevisionID: head, control: .mixer(.saturation, .orange), value: 0)
        #expect(next.ended?.patch == .setPresence(.vibrance, 11) && next.ended?.control == .presence(.vibrance))
        tracker.update(-5)
        tracker.update(-20)
        let intent = tracker.end()
        #expect(intent?.patch == .setMixer(.saturation, .orange, -20) && intent?.before == 0 && intent?.after == -20 && intent?.kind == .keyboard)
        _ = tracker.begin(kind: .pointer, variantID: variant, baseHeadRevisionID: head, control: .mixer(.hue, .red), value: 12)
        tracker.update(60)
        let cancelled = tracker.cancel()
        #expect(cancelled?.control == .mixer(.hue, .red) && cancelled?.before == 12 && tracker.active == nil)
    }

    // MARK: Recipes the edit path writes

    @MainActor
    @Test("edited(): S10 patches pin the decoder and write graph 3; the values carrier writes the same recipe as the patch")
    func editedRecipes() throws {
        let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: S05.asset), exposure: .zero)
        #expect(DurableEditController.edited(base, patch: .setPresence(.vibrance, 0), pin: Self.pin) == base, "no change: the head itself")
        #expect(DurableEditController.edited(base, patch: .setTreatment(.color), pin: Self.pin) == base)
        #expect(DurableEditController.edited(base, patch: .resetMixer(.hue), pin: Self.pin) == base)
        let vibrance = DurableEditController.edited(base, patch: .setPresence(.vibrance, 11), pin: Self.pin)
        #expect(vibrance.graphVersion == 3 && vibrance.providerConfig.isPinned && vibrance.presence.vibrance == 11 && vibrance.operationKinds == [.presence])
        let mixer = DurableEditController.edited(vibrance, patch: .setMixer(.saturation, .orange, -20), pin: Self.pin)
        #expect(mixer.operationKinds == [.presence, .colorMixer] && mixer.presence.vibrance == 11)
        // The carrier (what Develop hashes its frames with) equals the patch path, for every S10 patch.
        var values = base.values
        values.presence = try PresenceValues(vibrance: 11)
        #expect(DurableEditController.edited(base, values: values, pin: Self.pin) == vibrance)
        values.colorMixer = ColorMixerValues.identity.with(.saturation, .orange, -20)
        let carried = DurableEditController.edited(base, values: values, pin: Self.pin)
        #expect(carried == mixer)
        let carriedBytes = try carried.encoded(), mixerBytes = try mixer.encoded()
        #expect(carriedBytes == mixerBytes, "the transient hash during a drag is the committed hash")
        let change = TargetedMixerChange(field: .saturation, dominant: .orange,
                                         values: [MixerBandValue(band: .red, value: 5), MixerBandValue(band: .orange, value: 0)])
        let targeted = DurableEditController.edited(mixer, patch: .applyTargeted(change), pin: Self.pin)
        values.colorMixer = values.colorMixer.applying(change)
        #expect(DurableEditController.edited(mixer, values: values, pin: Self.pin) == targeted)
        // A stored-but-inert change is still a change of the recipe (it must be saved).
        let stored = DurableEditController.edited(base, patch: .setMixer(.gray, .orange, 40), pin: Self.pin)
        #expect(stored != base && stored.colorMixer.isRenderIdentity && stored.operationKinds == [.colorMixer])
        // Back to every default: a pinned, graph-3 recipe with no operations.
        let back = DurableEditController.edited(vibrance, patch: .setPresence(.vibrance, 0), pin: Self.pin)
        #expect(back.operations.isEmpty && back.graphVersion == 3 && back != base)
    }

    @Test("Edit intents carry the S10 patch; earlier intents keep their bytes")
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
        let presence = try intent(.setPresence(.vibrance, 11))
        #expect(presence.contains(#""patch":{"setPresence":{"field":"vibrance","value":11}}"#) && !presence.contains("autoToneAlgorithm"))
        let mixer = try intent(.setMixer(.saturation, .orange, -20))
        #expect(mixer.contains(#""patch":{"setMixer":{"band":"orange","field":"saturation","value":-20}}"#))
        let treatment = try intent(.setTreatment(.grayscale))
        #expect(treatment.contains(#""patch":{"setTreatment":{"mode":"grayscale"}}"#))
        let reset = try intent(.resetMixer(.luminance))
        #expect(reset.contains(#""patch":{"resetMixer":{"field":"luminance"}}"#))
        let change = TargetedMixerChange(field: .hue, dominant: .red, values: [MixerBandValue(band: .red, value: 20), MixerBandValue(band: .magenta, value: 4)])
        let targeted = try intent(.applyTargeted(change))
        #expect(targeted.contains(#""patch":{"applyTargeted":{"dominant":"red","field":"hue","values":[{"band":"red","value":20},{"band":"magenta","value":4}]}}"#))
        let exposure = try intent(.setExposure(.clamping(hundredths: 37)))
        #expect(exposure.contains(#""patch":{"setExposure":{"hundredths":37}}"#), "the bytes of an exposure intent are what S05 wrote")
    }

    // MARK: PATCH

    @MainActor
    @Test("PATCH: queued Presence, mixer and treatment patches compose on the predicted head: one revision each, every value in the head")
    func queuedPatchesCompose() async throws {
        let (store, service, variant, _, log) = await S09.setUp()
        store.closeGate()
        let first = try #require(service.submit(.setPresence(.vibrance, 11), to: variant, gesture: S05.gesture()))
        let second = try #require(service.submit(.setMixer(.saturation, .orange, -20), to: variant, gesture: S05.gesture(.keyboard)))
        let third = try #require(service.submit(.setTreatment(.grayscale), to: variant, gesture: S05.gesture(.command)))
        let fourth = try #require(service.submit(.setTone(.contrast, 12), to: variant, gesture: S05.gesture()))
        #expect(service.saveState == .saving(pending: 4, waitingForDisk: false))
        #expect(service.undoStep(for: variant) == HistoryMenuStep(enabled: true, title: "Undo Contrast"))
        store.openGate()
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(store.head(variant)?.0 == fourth.newRevisionID && store.head(variant)?.1 == 4, "four revisions")
        let head = S09.text(store.recipe(fourth.newRevisionID!))
        // A new operation records the current version (1; ADR-144: 2 with ProcessBump2).
        #expect(head.contains(#"{"id":"presence","params":{"saturation":0,"vibrance":11},"version":\#(PresenceValues.algorithmVersion)}"#), "\(head)")
        #expect(head.contains(#""mode":"grayscale","saturation":[0,-20,0,0,0,0,0,0]"#) && head.contains(#""contrast":12"#), "\(head)")
        #expect(head.contains(#""graphVersion":3"#) && head.contains(#""decoderSelection":"pinned""#))
        // Canonical order in the stored bytes: basicTone, presence, colorMixer.
        let tone = try #require(head.range(of: #""id":"basicTone""#)), presence = try #require(head.range(of: #""id":"presence""#))
        let mixer = try #require(head.range(of: #""id":"colorMixer""#))
        #expect(tone.lowerBound < presence.lowerBound && presence.lowerBound < mixer.lowerBound)
        // Each intermediate revision has exactly the patches before it.
        #expect(!S09.text(store.recipe(first.newRevisionID!)).contains("colorMixer"))
        #expect(S09.text(store.recipe(second.newRevisionID!)).contains(#""mode":"color""#))
        #expect(S09.text(store.recipe(third.newRevisionID!)).contains(#""mode":"grayscale""#))
        let predicted = try #require(service.predictedRecipe(for: variant))
        #expect(predicted.presence.vibrance == 11 && predicted.colorMixer[.saturation, .orange] == -20 && predicted.colorMixer.mode == .grayscale)
        #expect(log.submitted.map(\.kind) == ["edit.presence", "edit.mixer", "edit.treatment", "edit.tone"])
        #expect(log.submitted.map(\.label) == ["Vibrance", "Orange Saturation", "Treatment: Black & White", "Contrast"])
        #expect(log.submitted.allSatisfy { $0.hundredths == nil })
        #expect(log.acknowledgedKinds == ["edit.presence", "edit.mixer", "edit.treatment", "edit.tone"])
        let state = try await store.historyState(for: variant)
        #expect(state.undo?.label == "Contrast" && state.undo?.target == third.newRevisionID)
    }

    @MainActor
    @Test("T-RECIPE-ID through the service: V on, B&W Orange +40, V off, V on is four revisions and the mix survives; ⌘Z walks them back")
    func treatmentRoundTrip() async throws {
        let (store, service, variant, baseline, _) = await S09.setUp()
        var revisions: [RevisionID] = []
        for patch in [EditPatch.setTreatment(.grayscale), .setMixer(.gray, .orange, 40), .setTreatment(.color), .setTreatment(.grayscale)] {
            let ticket = try #require(service.submit(patch, to: variant, gesture: S05.gesture(.command)))
            revisions.append(try #require(ticket.newRevisionID))
        }
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(store.head(variant)?.1 == 4, "four revisions")
        let color = S09.text(store.recipe(revisions[2]))
        #expect(color.contains(#""gray":[0,40,0,0,0,0,0,0]"#) && color.contains(#""mode":"color""#), "the mix is stored while in Color: \(color)")
        let head = try #require(service.predictedRecipe(for: variant))
        #expect(head.colorMixer.mode == .grayscale && head.colorMixer[.gray, .orange] == 40)
        let shown = S09ShownRecipes()
        service.onPredictedHeadChanged = { _, recipe in shown.values.append(recipe) }
        service.undo(variant)
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(store.head(variant)?.0 == revisions[2])
        #expect(shown.values.last?.colorMixer.mode == .color && shown.values.last?.colorMixer[.gray, .orange] == 40, "⌘Z removed the last V only")
        for expected in [revisions[1], revisions[0], baseline] {
            service.undo(variant)
            #expect(await S05.waitUntil { service.pendingCount == 0 })
            #expect(store.head(variant)?.0 == expected)
        }
        #expect(shown.values.last?.colorMixer == .identity)
    }

    // MARK: The targeted adjustment state machine (operator sheet 1.5)

    @Test("TAT-F1: at h = 45.6° a drag of +20 gives orange +20 and red +5; the dominant band names the step")
    func targetedFixture() throws {
        #expect(TargetedAdjustmentTracker.values(start: [Int](repeating: 0, count: 8), weights: Self.sample().bandWeights, delta: 20)
            == [5, 20, 0, 0, 0, 0, 0, 0])
        #expect(TargetedAdjustmentTracker.dominantBand(weights: Self.sample().bandWeights) == .orange)
        #expect(TargetedAdjustmentTracker.units(forPoints: -40, fine: false) == 20 && TargetedAdjustmentTracker.units(forPoints: -40, fine: true) == 2)
        #expect(TargetedAdjustmentTracker.units(forPoints: 10, fine: false) == -5, "down decreases")
        #expect(TargetedAdjustmentTracker.minimumChroma == 0.02 && TargetedAdjustmentTracker.pointsPerUnit == 2)
        // From existing values, with clamping: the dominant band moves 1:1, its neighbor proportionally.
        let start = [10, 95, 0, 0, 0, 0, 0, -7]
        #expect(TargetedAdjustmentTracker.values(start: start, weights: Self.sample().bandWeights, delta: 20) == [15, 100, 0, 0, 0, 0, 0, -7])
        #expect(TargetedAdjustmentTracker.values(start: start, weights: Self.sample().bandWeights, delta: -40) == [-1, 55, 0, 0, 0, 0, 0, -7])
        // Exactly on a band center only that band moves; on a tie the lower band is the dominant one.
        let center = [0.0, 1, 0, 0, 0, 0, 0, 0]
        #expect(TargetedAdjustmentTracker.values(start: start, weights: center, delta: -5) == [10, 90, 0, 0, 0, 0, 0, -7])
        #expect(TargetedAdjustmentTracker.dominantBand(weights: [0, 0, 0.5, 0.5, 0, 0, 0, 0]) == .yellow)
        // Rounding is to nearest, half away from zero.
        #expect(TargetedAdjustmentTracker.values(start: [0, 0, 0, 0, 0, 0, 0, 0], weights: [0.5, 1, 0, 0, 0, 0, 0, 0], delta: 5)[0] == 3)
        #expect(TargetedAdjustmentTracker.values(start: [0, 0, 0, 0, 0, 0, 0, 0], weights: [0.5, 1, 0, 0, 0, 0, 0, 0], delta: -5)[0] == -3)
        // S11 added the tone curve mode to the same tool; the four mixer modes are `mixerModes`.
        #expect(TargetedMode.mixerModes.map(\.field) == [.hue, .saturation, .luminance, .gray] && TargetedMode.grayMix.treatment == .grayscale)
        #expect(TargetedMode.mixerModes.map(\.key) == ["h", "s", "l", "g"] && TargetedMode(field: .gray) == .grayMix)
        #expect(TargetedMode.saturation.label == "Targeted Saturation" && TargetedMode.hue.treatment == .color)
    }

    @Test("TAT against the independent oracle: the same band values for hues around the wheel and drags of every size")
    func targetedOracle() throws {
        var mismatches = 0
        for (index, hue) in [45.6, 29.23, 10, 64.0816, 200, 328.35, 359.9, 150.5].enumerated() {
            let facts = try Self.oracle(["weights", "\(hue)"])
            let weights = try #require((facts["weights"] as? [NSNumber])?.map(\.doubleValue))
            for delta in [-150, -37, -1, 0, 3, 20, 99, 150] {
                let start = (0..<8).map { ($0 * 37 + index * 11) % 201 - 100 }
                let spec = FileManager.default.temporaryDirectory.appending(path: "s10-tat-\(UUID().uuidString).json")
                try JSONSerialization.data(withJSONObject: ["hue": hue, "start": start, "deltaV": delta]).write(to: spec)
                defer { try? FileManager.default.removeItem(at: spec) }
                let result = try Self.oracle(["tat", spec.path(percentEncoded: false)])
                let expected = try #require(result["values"] as? [Int])
                if TargetedAdjustmentTracker.values(start: start, weights: weights, delta: delta) != expected { mismatches += 1 }
                let dominant = TargetedAdjustmentTracker.dominantBand(weights: weights).name
                if dominant != result["dominant"] as? String { mismatches += 1 }
            }
        }
        #expect(mismatches == 0)
    }

    @Test("Tracker: a mode, a sample, a drag as one gesture; neutral areas and plain clicks do nothing; Shift is a tenth; Escape restores")
    func targetedTracker() throws {
        var tracker = TargetedAdjustmentTracker()
        let variant = VariantID(), head = RevisionID()
        let mixer = ColorMixerValues.identity.with(.saturation, .orange, 10)
        // No mode: nothing begins.
        #expect(tracker.begin(sample: Self.sample(), values: mixer, variantID: variant, baseHeadRevisionID: head) == .ignored)
        tracker.enter(.saturation)
        #expect(tracker.mode == .saturation && tracker.drag == nil)
        // A neutral area (chroma below 0.02): no gesture.
        #expect(tracker.begin(sample: Self.sample(chroma: 0.0199), values: mixer, variantID: variant, baseHeadRevisionID: head) == .neutral)
        #expect(tracker.drag == nil && TargetedAdjustmentTracker.neutralNotice == "Neutral area — no color to adjust")
        // A plain click: begin and end without a move is no change.
        guard case .began(let click) = tracker.begin(sample: Self.sample(), values: mixer, variantID: variant, baseHeadRevisionID: head) else {
            Issue.record("the drag did not begin")
            return
        }
        #expect(click.start == mixer.saturation && click.dominant == .orange && click.change == nil && click.mode == .saturation)
        let clickEnd = tracker.end()
        let clicked = try #require(clickEnd)
        #expect(clicked.change == nil && clicked.drag.gestureID == click.gestureID && tracker.drag == nil && tracker.mode == .saturation)
        // A drag up by 40 points: +20 on orange (10 → 30), +5 on red.
        _ = tracker.begin(sample: Self.sample(), values: mixer, variantID: variant, baseHeadRevisionID: head)
        #expect(tracker.move(byPoints: -1, fine: false) == [0, 11, 0, 0, 0, 0, 0, 0], "half a unit rounds away from zero: +1 on orange")
        var last: [Int]?
        for _ in 0..<39 { if let moved = tracker.move(byPoints: -1, fine: false) { last = moved } }
        #expect(last == [5, 30, 0, 0, 0, 0, 0, 0] && tracker.drag?.deltaUnits == 20)
        let change = try #require(tracker.drag?.change)
        #expect(change.field == .saturation && change.dominant == .orange && change.label == "Targeted: Orange Saturation")
        #expect(change.values == [MixerBandValue(band: .red, value: 5), MixerBandValue(band: .orange, value: 30)])
        #expect(mixer.applying(change).saturation == [5, 30, 0, 0, 0, 0, 0, 0])
        // Shift mid-drag: the next 40 points move a tenth (no jump: the delta accumulates per event).
        for _ in 0..<40 { _ = tracker.move(byPoints: -1, fine: true) }
        #expect(tracker.drag?.deltaUnits == 22 && tracker.drag?.current == [6, 32, 0, 0, 0, 0, 0, 0])
        // Back down to the start: no change left.
        _ = tracker.move(byPoints: 44, fine: false)
        #expect(tracker.drag?.change == nil && tracker.drag?.current == mixer.saturation)
        // Escape restores the starting values and ends the drag; the mode stays.
        _ = tracker.move(byPoints: -60, fine: false)
        let cancelled = tracker.cancel()
        #expect(cancelled?.start == mixer.saturation && cancelled?.mode == .saturation && tracker.drag == nil && tracker.mode == .saturation)
        // Leaving the tool during a drag abandons it.
        _ = tracker.begin(sample: Self.sample(), values: mixer, variantID: variant, baseHeadRevisionID: head)
        _ = tracker.move(byPoints: -10, fine: false)
        #expect(tracker.exit()?.start == mixer.saturation && tracker.mode == nil && tracker.drag == nil)
        #expect(tracker.end() == nil && tracker.cancel() == nil && tracker.move(byPoints: -10, fine: false) == nil)
        // The B&W mode changes the gray field.
        tracker.enter(.grayMix)
        _ = tracker.begin(sample: Self.sample(), values: mixer.with(mode: .grayscale), variantID: variant, baseHeadRevisionID: head)
        _ = tracker.move(byPoints: -80, fine: false)
        #expect(tracker.end()?.change?.label == "Targeted: Orange B&W Mix")
        // A value at the end of its range cannot move further: only the neighbor changes, or nothing.
        tracker.enter(.saturation)
        _ = tracker.begin(sample: Self.sample(), values: ColorMixerValues.identity.with(.saturation, .orange, 100).with(.saturation, .red, 100),
                          variantID: variant, baseHeadRevisionID: head)
        _ = tracker.move(byPoints: -80, fine: false)
        #expect(tracker.end()?.change == nil, "both bands are at +100 already: no revision")
    }

    // MARK: The targeted drag on the durable path

    @MainActor
    @Test("A targeted drag is one checkpointed gesture and one revision: kind edit.mixer, label 'Targeted: Orange Saturation'")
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
        var tracker = TargetedAdjustmentTracker()
        tracker.enter(.saturation)
        guard case .began(let drag) = tracker.begin(sample: Self.sample(), values: .identity, variantID: variant, baseHeadRevisionID: baseline) else {
            Issue.record("the drag did not begin")
            return
        }
        _ = tracker.move(byPoints: -20, fine: false)
        service.gestureChanged(drag.gestureID, variantID: variant, patch: .applyTargeted(try #require(tracker.drag?.change)), pin: Self.pin)
        #expect(service.saveState == .saving(pending: 0, waitingForDisk: false))
        clock.advance(1.1)
        _ = tracker.move(byPoints: -20, fine: false)
        let change = try #require(tracker.drag?.change)
        service.gestureChanged(drag.gestureID, variantID: variant, patch: .applyTargeted(change), pin: Self.pin)
        #expect(await S05.waitUntil { store.checkpointCount == 1 })
        let checkpoint = try #require(try await store.recoveryCheckpoints().first)
        let bytes = S09.text(checkpoint.recipe)
        #expect(bytes.contains(#""saturation":[5,20,0,0,0,0,0,0]"#) && bytes.contains(#""graphVersion":3"#), "\(bytes)")
        // The frame Develop shows during the drag is keyed by exactly these bytes.
        let transient = try #require(service.transientRecipe(for: variant, patch: .applyTargeted(change), pin: Self.pin))
        #expect(S09.text(try transient.encoded()) == bytes)
        let dragEnd = tracker.end()
        let ended = try #require(dragEnd)
        let endedChange = try #require(ended.change)
        let submitted = service.submit(.applyTargeted(endedChange), to: variant,
                                       gesture: GestureReference(gestureID: drag.gestureID, kind: .pointer, pin: Self.pin))
        let ticket = try #require(submitted)
        #expect(service.undoStep(for: variant).title == "Undo Targeted: Orange Saturation")
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        #expect(store.checkpointCount == 0 && store.head(variant)?.0 == ticket.newRevisionID && store.head(variant)?.1 == 1, "one revision")
        #expect(S09.text(store.recipe(try #require(ticket.newRevisionID))) == bytes, "the commit writes exactly the checkpointed recipe")
        #expect(log.submitted.map(\.kind) == ["edit.mixer"] && log.submitted.map(\.label) == ["Targeted: Orange Saturation"])
        // A drag that ends on its starting values is cancelled: no command, nothing pending.
        _ = tracker.begin(sample: Self.sample(), values: try #require(service.predictedRecipe(for: variant)).colorMixer, variantID: variant,
                          baseHeadRevisionID: try #require(ticket.newRevisionID))
        _ = tracker.move(byPoints: -6, fine: false)
        _ = tracker.move(byPoints: 6, fine: false)
        let unchangedEnd = tracker.end()
        let unchanged = try #require(unchangedEnd)
        #expect(unchanged.change == nil)
        service.gestureCancelled(unchanged.drag.gestureID)
        #expect(service.pendingCount == 0 && store.head(variant)?.1 == 1)
    }

    @MainActor
    @Test("Launch recovery names an S10 gesture: 'Recovered Vibrance', 'Recovered Targeted: Orange Saturation' (not saved before quit)")
    func recoveryLabels() async throws {
        let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: S05.asset), exposure: .zero)
        let change = TargetedMixerChange(field: .saturation, dominant: .orange,
                                         values: [MixerBandValue(band: .red, value: 5), MixerBandValue(band: .orange, value: 20)])
        let cases: [(EditPatch, String)] = [
            (.setPresence(.vibrance, 35), "Recovered Vibrance (not saved before quit)"),
            (.setMixer(.luminance, .blue, -50), "Recovered Blue Luminance (not saved before quit)"),
            (.setTreatment(.grayscale), "Recovered Treatment: Black & White (not saved before quit)"),
            (.applyTargeted(change), "Recovered Targeted: Orange Saturation (not saved before quit)"),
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

    @Test("The open context and render request carry the S10 values; equal values under another recipe hash are another frame")
    func carrierInRequests() throws {
        let view = ViewTransform(zoom: .fit, center: .center, canvasPixelWidth: 100, canvasPixelHeight: 100)
        let values = DevelopValues(presence: try PresenceValues(vibrance: 11), colorMixer: ColorMixerValues.identity.with(mode: .grayscale))
        let context = DevelopOpenContext(generation: 1, values: values, view: view, display: .sRGBFallback, catalogID: nil, inputTimestamp: nil)
        #expect(context.values.presence.vibrance == 11 && context.values.colorMixer.mode == .grayscale && !context.values.isIdentity)
        let plain = DevelopOpenContext(generation: 1, values: .identity, view: view, display: .sRGBFallback, catalogID: nil, inputTimestamp: nil)
        #expect(context != plain)
    }
}
