import Foundation
import PhotoDomain

/// The honest texts of the Basic panel's Presence group in this build (S14; documents 28 and 33):
/// Texture and Clarity; Dehaze (ADR-130) labelled "approximate — not matching Lightroom"; Vibrance and
/// Saturation (S10). Nothing here claims a match with Lightroom.
public enum PresenceStatusText {
    public static let groupTitle = "Presence"

    /// ADR-130 item 1: the label beside the Dehaze row (and its accessibility help), verbatim.
    public static let dehazeLabel = DehazeStatus.approximateLabel

    /// The note under the rows (ADR-130 item 1).
    public static let note = DehazeStatus.approximateNote

    /// The tooltip of the Dehaze row (no Option view: document 28 lists none).
    public static let dehazeToolTip =
        "Drag, or use ←/→ (Shift for steps of 1). Positive values cut haze; negative values add it. \(DehazeStatus.approximateNote) Double-click the label or thumb to reset."

    /// Under the rows at fit while Texture or Clarity is not 0: their radii are scaled to the fit
    /// view (operator sheet 0.9), so the fit view is a declared approximation; 100 % and exports
    /// are exact.
    public static let fitHint = "\(LocalFiltersLabel.reducedResolution): zoom to 100% to judge Texture and Clarity"

    /// A substring of the strict codec's refusal of a recipe that carries a Dehaze version this build
    /// does not render ("operation dehaze version 2 is not available in this build"): the not-rendered
    /// text names Dehaze.
    public static let dehazeDiagnosticMarker = "operation \(DehazeStatus.operationID) "

    /// The tooltip of an enabled Texture or Clarity row (no Option view: document 28 lists none).
    public static func toolTip(_ field: DetailBandField) -> String {
        let meaning: String
        switch field {
        case .texture: meaning = " Positive values bring out fine detail (very small differences are left alone); negative values smooth it."
        case .clarity: meaning = " Positive values add midtone contrast to larger structures; negative values soften them."
        }
        return "Drag, or use ←/→ (Shift for steps of 1).\(meaning) Double-click the label or thumb to reset."
    }
}

/// The label of a local filter rendered below 100 % (PhotoImaging's `LocalFilters.reducedResolutionLabel`;
/// repeated here because PhotoApplication does not import PhotoImaging, and pinned equal by a test).
public enum LocalFiltersLabel {
    public static let reducedResolution = "Reduced-resolution preview"
}
