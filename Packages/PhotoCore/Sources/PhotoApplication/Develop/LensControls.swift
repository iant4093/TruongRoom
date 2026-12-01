import Foundation
import PhotoDomain

/// S17b: the texts and rules of the Lens Corrections rows (Panels/LensCorrectionsPanel.swift).
public enum LensControls {
    public static let midpointInactiveReason = "Midpoint applies once Vignetting is not 0"
    /// The `+`/`−` step of every Lens Corrections row (profile amounts and the Manual tab) and its Shift step
    /// (ADR-098 results item 1: Lightroom's 4× on a 5-unit row, 5 → 20; not observed on these rows, unverified).
    public static let keyboardStep = 5
    public static var largeKeyboardStep: Int { SliderKeySteps.large(keyboardStep) }

    /// Why a profile amount row does nothing for these values, or nil.
    public static func scaleInactiveReason(_ field: LensScaleField, in profile: LensProfileValues) -> String? {
        guard profile.profile != nil else { return "No lens profile is assigned to this photo: Apply Lens Defaults or Assign Lens…" }
        guard profile.enabled else { return "Enable Profile Corrections to use the \(field.label) amount" }
        guard let resolved = profile.resolved else { return "The lens profile could not be resolved for this shot" }
        guard resolved.has(field.component) else { return "The profile has no \(field.label.lowercased()) data" }
        return nil
    }

    /// "100", "0", "200" for amounts; "+20", "−20" for the Manual tab's signed rows.
    public static func displayText(_ control: DevelopControl, _ value: Int) -> String {
        switch control {
        case .lensManual(.distortion), .lensManual(.vignettingAmount):
            value > 0 ? "+\(value)" : (value < 0 ? "−\(-value)" : "0")
        default:
            String(value)
        }
    }

    /// Parses what the user typed into a lens row's value field.
    public static func parse(_ text: String) -> Int? {
        let cleaned = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "−", with: "-").replacingOccurrences(of: "+", with: "")
        guard let value = Double(cleaned), value.isFinite else { return nil }
        return Int(value.rounded(.toNearestOrAwayFromZero))
    }
}
