import Foundation
import PhotoContracts
import PhotoDomain

/// S17d: the texts and rules of the Defringe rows and the fringe eyedropper (Lens Corrections ▸
/// Manual ▸ Defringe; Panels/LensCorrectionsPanel.swift). OP-DEFRINGE-1 v1 is a **candidate**:
/// experiment E-DF decides whether it is accepted, and every text that describes what the rows do
/// says so.
public enum DefringeControls {
    /// The group's title in the Manual tab.
    public static let title = "Defringe"
    /// The Defringe line of the Lens Corrections details (evidence text, as the vignetting route's
    /// "provisional" line is): the numbers, and that the formula is a candidate until E-DF.
    /// "Defringe: purple 5 (hue 30–70), green 0 (hue 40–60) · OP-DEFRINGE-1 v1, a candidate formula: E-DF not measured, not checked against Lightroom."
    public static func detailsLine(_ values: DefringeValues) -> String {
        "Defringe: purple \(values.purpleAmount) (hue \(values.purpleHueLo)–\(values.purpleHueHi)), "
            + "green \(values.greenAmount) (hue \(values.greenHueLo)–\(values.greenHueHi)) · \(candidateNote)"
    }

    public static let candidateNote = "OP-DEFRINGE-1 v1, a candidate formula: E-DF not measured, not checked against Lightroom."

    // MARK: Inert until R1 (ADR-096)

    /// Whether Develop shows the Defringe group (the six rows and the fringe color selector): only when
    /// this build renders Defringe (``DefringeAvailability/isEnabled``; E-DF failed, so not before R1).
    public static var isShown: Bool { GraphRegistry.isRendered(.defringe) }

    /// Why the fringe color selector refuses while Defringe is inert.
    public static let inertReason = DefringeAvailability.notAppliedNote

    /// The Defringe lines of the Lens Corrections details: ``detailsLine(_:)`` when Defringe renders; while
    /// it is inert, one line only for a photo whose recipe holds Defringe values ("… · Defringe not applied
    /// in this build (planned for R1)"), else none.
    public static func detailsLines(_ values: DefringeValues) -> [String] {
        if isShown { return [detailsLine(values)] }
        guard !values.isRecipeIdentity else { return [] }
        return ["Defringe: purple \(values.purpleAmount) (hue \(values.purpleHueLo)–\(values.purpleHueHi)), "
            + "green \(values.greenAmount) (hue \(values.greenHueLo)–\(values.greenHueHi)) · \(DefringeAvailability.notAppliedNote)"]
    }

    /// The tooltip of an enabled Defringe row (what the row does, its steps, what Option shows).
    public static func toolTip(_ field: DefringeField) -> String {
        let color = field.color.label.lowercased()
        let meaning: String
        let steps: String
        switch field.part {
        case .amount:
            meaning = "Removes \(color) color fringes next to high-contrast edges (0 = off, 20 = all of the selected fringe color)."
            steps = "Drag, or use ←/→."
        case .hueLo:
            meaning = "The low end of the \(color) hue range that counts as fringe."
            steps = "Drag, or use ←/→ (Shift for steps of 1)."
        case .hueHi:
            meaning = "The high end of the \(color) hue range that counts as fringe."
            steps = "Drag, or use ←/→ (Shift for steps of 1)."
        }
        return "\(meaning) \(steps) Hold Option to see what is selected: white is treated, black is untouched. "
            + "Double-click the label or thumb to reset. (\(DefringeDiagnosticView.candidateNote))"
    }

    /// The label over the canvas while a Defringe view is shown (document 28): the view, the
    /// Amount-0 note when the colour's amount is 0, and the reduced-resolution note at fit.
    public static func diagnosticLabel(_ view: DefringeDiagnosticView, zoom: ZoomLevel, values: DefringeValues) -> String {
        var parts = [view.label]
        if values[view.color].amount == 0 { parts.append(DefringeDiagnosticView.amountZeroNote) }
        if zoom == .fit { parts.append(DefringeDiagnosticView.reducedResolutionNote) }
        return parts.joined(separator: " · ")
    }

    // MARK: The fringe eyedropper

    public static let eyedropperTitle = "Fringe Color Selector"
    public static let eyedropperHelp = "Click a purple or green fringe in the photo: its hue range is set to the clicked hue ± 10 and its Amount to 5 if it was 0 (one history step). Escape leaves the tool."
    public static let eyedropperActiveNote = "Click a purple or green fringe in the photo. Escape leaves the tool."
    public static let eyedropperOutside = "Click inside the photo."
    public static let eyedropperUnavailable = "Nothing to sample at this point."
    public static let eyedropperNotLoaded = "The fringe color selector is available when the photo has finished loading."
    public static let eyedropperNoPhoto = "Open a photo in Develop to use the fringe color selector."

    /// What a sample does: the patch of the one history step, or the message of a refused sample
    /// (the tool then stays active and nothing is written).
    public enum SampleResult: Sendable, Hashable {
        case patch(EditPatch, color: DefringeColor, window: DefringeWindow)
        /// The sampled colour already is the colour's window and amount: nothing to write.
        case unchanged(DefringeColor)
        case refused(String)
    }

    /// The result of a click whose stage-input sample is `sample` (the defringe stage's own input:
    /// `DevelopRenderService.sampleStageInput(_:stage:at:)` with the output-frame point) for a photo
    /// showing `values`.
    public static func result(of sample: StageSample?, values: DefringeValues) -> SampleResult {
        guard let sample else { return .refused(eyedropperUnavailable) }
        let outcome = DefringeSampling.outcome(hue: sample.hue, chroma: sample.chroma, in: values)
        guard case .window(let color, let window) = outcome else {
            return .refused(DefringeSampling.message(outcome) ?? eyedropperUnavailable)
        }
        if values[color] == window { return .unchanged(color) }
        return .patch(.lens(.sampleDefringe(color, window)), color: color, window: window)
    }

    /// "Purple hue range 42–62, Amount 5" (the panel's note after a sample).
    public static func sampledNote(_ color: DefringeColor, _ window: DefringeWindow) -> String {
        "\(color.label) hue range \(window.hueLo)–\(window.hueHi), Amount \(window.amount)"
    }
}
