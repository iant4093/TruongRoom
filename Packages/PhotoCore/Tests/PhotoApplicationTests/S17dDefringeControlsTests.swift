import Foundation
import PhotoContracts
@testable import PhotoApplication
import PhotoDomain
import Testing

/// S17d: the application side of Defringe — the six rows as Develop controls (one gesture, one
/// `edit.lens` intent; Escape restores), their Option view (the row's own colour), the fringe
/// eyedropper's decision from a stage-input sample, and the words the panel shows.
@Suite("S17d defringe: controls, one gesture one step, Option view, eyedropper, texts")
struct S17dDefringeControlsTests {
    let asset = try! AssetID(string: "0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0")
    var baseline: DevelopRecipe { DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero) }
    static let pin = DecoderPin(providerID: "apple.cirawfilter", decoderVersion: "9")

    static func sample(hue: Double, chroma: Double) -> StageSample {
        StageSample(point: NormalizedPoint(x: 0.4, y: 0.6), surface: "full", workingX: 100, workingY: 80, rgb: [0.2, 0.1, 0.4],
                    oklab: [0.5, 0.1, -0.2], hue: hue, chroma: chroma, bandWeights: [0, 0, 0, 0, 0, 0, 1, 0])
    }

    @Test("The six rows: ids, labels, values and patches; a row is never a provider-stage control and always available")
    func controls() throws {
        #expect(DevelopControl.defringeRows == DefringeField.displayOrder.map { DevelopControl.defringe($0) })
        #expect(DevelopControl.defringeRows.map(\.controlID) == ["defringe.purpleAmount", "defringe.purpleHueLo", "defringe.purpleHueHi",
                                                                 "defringe.greenAmount", "defringe.greenHueLo", "defringe.greenHueHi"])
        #expect(DevelopControl.defringeRows.map(\.label) == ["Purple Amount", "Purple Hue", "Purple Hue", "Green Amount", "Green Hue", "Green Hue"],
                "the history label of a gesture on each row")
        let stored = try DefringeValues(purpleAmount: 7, purpleHueLo: 20, purpleHueHi: 85, greenAmount: 3, greenHueLo: 10, greenHueHi: 90)
        let recipe = baseline.upgradedToCurrentGraph().with(defringe: stored)
        for field in DefringeField.allCases {
            let control = DevelopControl.defringe(field)
            // ADR-096: available (shown, editable) only when Defringe renders; inert until R1.
            #expect(control.isAvailable == DefringeAvailability.isEnabled && !control.isProviderStage && control.clippingDiagnostic == nil
                && control.sharpenDiagnostic == nil)
            #expect(control.value(in: recipe) == stored[field] && control.value(in: recipe.values) == stored[field], "\(field)")
            #expect(control.patch(field.range.upperBound + 50) == .lens(.setDefringe(field, field.range.upperBound)), "\(field): clamped to its range")
            #expect(control.patch(-5) == .lens(.setDefringe(field, 0)))
            #expect(control.patch(4).commandKind == EditCommandKind.lens && control.patch(4).historyLabel == field.historyLabel)
            #expect(control.effectInactiveReason(in: recipe.values) == nil, "every Defringe row can always be moved")
        }
        // The shown values follow the command's rule: a hue endpoint stops at the other endpoint.
        let shown = DevelopControl.defringe(.purpleHueLo).setting(99, in: recipe.values)
        #expect(shown.defringe.purpleHueLo == 85 && shown.defringe.purpleHueHi == 85)
        #expect(DevelopControl.defringe(.greenAmount).setting(12, in: recipe.values).defringe.greenAmount == 12)
        var expected = recipe.values
        expected.defringe = stored.with(.greenAmount, 12)
        #expect(DevelopControl.defringe(.greenAmount).setting(12, in: recipe.values) == expected, "nothing else of the values changes")
    }

    @Test("Option view (document 28): every Defringe row has one, of its own colour; no other lens row has one")
    func optionView() {
        for field in DefringeField.allCases {
            let control = DevelopControl.defringe(field)
            #expect(control.hasDiagnostic && control.defringeDiagnostic == DefringeDiagnosticView(field.color), "\(field)")
        }
        #expect(DevelopControl.defringe(.purpleHueHi).defringeDiagnostic == .purple && DevelopControl.defringe(.greenAmount).defringeDiagnostic == .green)
        for control in DevelopControl.lensProfileRows + DevelopControl.lensManualRows {
            #expect(!control.hasDiagnostic && control.defringeDiagnostic == nil, "\(control.controlID)")
        }
        #expect(DevelopControl.exposure.defringeDiagnostic == nil && DevelopControl.sharpen(.masking).defringeDiagnostic == nil)
        #expect(DevelopControl.exposure.hasDiagnostic && DevelopControl.sharpen(.masking).hasDiagnostic, "the earlier views are unchanged")
    }

    @Test("One drag is one intent and one history step; a drag back to its start is none; Escape restores the starting value")
    @MainActor func oneGestureOneStep() throws {
        let variant = VariantID(), head = RevisionID()
        var tracker = SliderGestureTracker()
        let control = DevelopControl.defringe(.purpleAmount)
        _ = tracker.begin(kind: .pointer, variantID: variant, baseHeadRevisionID: head, control: control, value: 0)
        for value in [1, 3, 6, 9, 8] { tracker.update(value) }
        #expect(tracker.active?.updates == 5 && tracker.active?.patch == .lens(.setDefringe(.purpleAmount, 8)))
        // Batch B1-J: the mutating call is made before #require (its expansion takes the receiver as immutable).
        let ended = tracker.end()
        let intent = try #require(ended)
        #expect(intent.before == 0 && intent.after == 8 && intent.control == control && intent.patch == .lens(.setDefringe(.purpleAmount, 8)))
        #expect(tracker.active == nil && tracker.end() == nil, "one intent per gesture")
        // The commit of that intent is one recipe change with the row's label.
        let committed = DurableEditController.edited(baseline, patch: intent.patch, pin: Self.pin)
        let wanted = try DefringeValues(purpleAmount: 8)
        #expect(committed.defringe == wanted && committed.graphVersion == DevelopRecipe.currentGraphVersion && committed.providerConfig.isPinned)
        #expect(intent.patch.historyLabel == "Purple Amount" && HistoryLabels.gestureLabel(from: baseline, to: committed) == "Purple Amount")
        // Back to the starting value: no intent, no command.
        _ = tracker.begin(kind: .pointer, variantID: variant, baseHeadRevisionID: head, control: control, value: 8)
        tracker.update(12)
        tracker.update(8)
        #expect(tracker.end() == nil)
        // Escape: the gesture is abandoned and its starting value returned.
        _ = tracker.begin(kind: .keyboard, variantID: variant, baseHeadRevisionID: head, control: DevelopControl.defringe(.greenHueLo), value: 40)
        tracker.update(25)
        let cancelled = tracker.cancel()
        #expect(cancelled?.before == 40 && cancelled?.control == .defringe(.greenHueLo) && tracker.active == nil && tracker.end() == nil)
        // A patch that changes nothing writes nothing (the base itself: its bytes and hash).
        #expect(DurableEditController.edited(committed, patch: .lens(.setDefringe(.purpleAmount, 8)), pin: Self.pin) == committed)
        // Amount back to 0 with the default windows removes the operation.
        let cleared = DurableEditController.edited(committed, patch: .lens(.setDefringe(.purpleAmount, 0)), pin: Self.pin)
        #expect(cleared.defringe.isRecipeIdentity && !cleared.operationKinds.contains(.defringe))
    }

    @Test("The eyedropper: a fringe hue gives one patch (window hue ± 10, amount 5 if it was 0); a neutral, another color or no sample is refused")
    @MainActor func eyedropper() throws {
        // A purple fringe on a photo with the defaults.
        switch DefringeControls.result(of: Self.sample(hue: 302.4, chroma: 0.22), values: .identity) {
        case .patch(let patch, let color, let window):
            #expect(color == .purple && window == DefringeWindow(amount: 5, hueLo: 42, hueHi: 62))
            #expect(patch == .lens(.sampleDefringe(.purple, window)) && patch.historyLabel == "Sample Purple Fringe")
            let applied = DurableEditController.edited(baseline, patch: patch, pin: Self.pin)
            let wanted = try DefringeValues(purpleAmount: 5, purpleHueLo: 42, purpleHueHi: 62)
            #expect(applied.defringe == wanted)
            #expect(DefringeControls.sampledNote(color, window) == "Purple hue range 42–62, Amount 5")
        default:
            Issue.record("a purple fringe sample must give a patch")
        }
        // A green fringe on a photo whose green amount is already set: the amount is kept.
        let green = try DefringeValues(greenAmount: 12)
        switch DefringeControls.result(of: Self.sample(hue: 136.3, chroma: 0.19), values: green) {
        case .patch(_, let color, let window):
            #expect(color == .green && window == DefringeWindow(amount: 12, hueLo: 36, hueHi: 56))
        default:
            Issue.record("a green fringe sample must give a patch")
        }
        // The same sample again changes nothing: no command.
        let sampled = try DefringeValues(greenAmount: 12, greenHueLo: 36, greenHueHi: 56)
        #expect(DefringeControls.result(of: Self.sample(hue: 136.3, chroma: 0.19), values: sampled) == .unchanged(.green))
        // Refusals: nothing is written, the tool stays active with the reason.
        #expect(DefringeControls.result(of: nil, values: .identity) == .refused(DefringeControls.eyedropperUnavailable))
        let neutral = DefringeControls.result(of: Self.sample(hue: 302, chroma: 0.01), values: .identity)
        let skin = DefringeControls.result(of: Self.sample(hue: 48, chroma: 0.07), values: .identity)
        let sky = DefringeControls.result(of: Self.sample(hue: 220, chroma: 0.12), values: .identity)
        for refused in [neutral, skin, sky] {
            if case .refused(let message) = refused {
                #expect(!message.isEmpty)
            } else {
                Issue.record("\(refused) should be refused")
            }
        }
        #expect(neutral != skin, "a neutral and a wrong color say different things")
    }

    @Test("Texts: the Option label says Amount 0 and reduced resolution when they apply; help and details say the formula is a candidate")
    func texts() throws {
        let values = try DefringeValues(purpleAmount: 4)
        #expect(DefringeControls.diagnosticLabel(.purple, zoom: .actualPixels, values: values) == DefringeDiagnosticView.purple.label)
        #expect(DefringeControls.diagnosticLabel(.purple, zoom: .fit, values: values)
            == DefringeDiagnosticView.purple.label + " · " + DefringeDiagnosticView.reducedResolutionNote)
        #expect(DefringeControls.diagnosticLabel(.green, zoom: .actualPixels, values: values)
            == DefringeDiagnosticView.green.label + " · " + DefringeDiagnosticView.amountZeroNote)
        #expect(DefringeControls.diagnosticLabel(.green, zoom: .fit, values: values).contains(DefringeDiagnosticView.amountZeroNote)
            && DefringeControls.diagnosticLabel(.green, zoom: .fit, values: values).contains(DefringeDiagnosticView.reducedResolutionNote))
        for field in DefringeField.allCases {
            let help = DefringeControls.toolTip(field)
            #expect(help.contains("Hold Option") && help.contains("candidate formula") && help.contains(field.color.label.lowercased()), "\(field)")
            #expect(!help.lowercased().contains("lightroom's") && !help.contains("AI"), "\(field): no parity claim, never called AI")
        }
        let details = DefringeControls.detailsLine(values)
        #expect(details.hasPrefix("Defringe: purple 4 (hue 30–70), green 0 (hue 40–60)") && details.contains("candidate") && details.contains("E-DF not measured"))
        if DefringeAvailability.isEnabled { #expect(DefringeControls.detailsLines(values) == [details]) }
    }

    @Test("ADR-096: while Defringe is inert the group is not shown, its rows are unavailable, the selector refuses, and the details name a photo's kept values only",
          .enabled(if: !DefringeAvailability.isEnabled))
    func inertControls() throws {
        #expect(!DefringeControls.isShown && DevelopControl.shownDefringeRows.isEmpty)
        #expect(DevelopControl.defringeRows.count == 6 && DevelopControl.defringeRows.allSatisfy { !$0.isAvailable }, "declared, never offered")
        #expect(DefringeControls.inertReason == "Defringe not applied in this build (planned for R1)")
        #expect(DefringeControls.detailsLines(.identity).isEmpty, "a photo without Defringe values: no line")
        let held = try DefringeValues(purpleAmount: 4)
        let kept = DefringeControls.detailsLines(held)
        #expect(kept == ["Defringe: purple 4 (hue 30–70), green 0 (hue 40–60) · Defringe not applied in this build (planned for R1)"])
        // The other lens rows are unaffected.
        #expect((DevelopControl.lensProfileRows + DevelopControl.lensManualRows).allSatisfy { $0.isAvailable })
    }
}
