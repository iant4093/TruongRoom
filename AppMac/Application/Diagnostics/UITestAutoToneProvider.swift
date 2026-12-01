import Foundation
import PhotoContracts
import PhotoDomain

/// A **labeled test double** of the Auto Tone provider, for UI-test launches only (S20a
/// dispatch: the real Auto algorithm arrives with the Basic tone operator, S09). It exists so
/// the per-photo Auto Tone *batch* (one item per chunk, exact progress, Cancel, kill-safety,
/// Library undo) can be driven through the real UI before S09 is integrated.
///
/// It is **not** Auto Tone: it sets Exposure to a value derived from the photo's own ID
/// (`((last ID byte mod 41) − 20) × 0.05 EV`, so −1.00…+1.00 EV), which differs between photos
/// and which the independent verifier recomputes. It is created only under the UI-test guard
/// with `-TRUITestAutoToneProvider YES`; the window then shows "Test Auto provider (not Auto
/// Tone)" for the whole session, and run.json discloses the argument. A normal launch has no
/// provider, and the menu item says why it is unavailable.
struct UITestAutoToneProvider: AutoToneProviding {
    static let label = "Test Auto provider (not Auto Tone): sets Exposure from the photo's ID"

    let identifier = "uitest-auto/1"
    let items: Set<SettingsItemID> = [.exposure]
    /// A per-photo delay standing in for the analysis render (`-TRUITestAutoToneDelayMs`, ≤ 5,000).
    let delayMilliseconds: Int

    static func fromLaunchArguments(uiTestSuite: String?, defaults: UserDefaults = .standard) -> UITestAutoToneProvider? {
        guard uiTestSuite != nil, defaults.bool(forKey: "TRUITestAutoToneProvider") else { return nil }
        let delay = min(max(defaults.integer(forKey: "TRUITestAutoToneDelayMs"), 0), 5_000)
        return UITestAutoToneProvider(delayMilliseconds: delay)
    }

    /// The exposure this double assigns to a photo, in hundredths of an EV.
    static func hundredths(for variantID: VariantID) -> Int {
        (Int(variantID.networkOrderBytes[15]) % 41 - 20) * 5
    }

    func autoTone(for variantID: VariantID, recipe: DevelopRecipe, isCancelled: @escaping @Sendable () -> Bool) async throws -> DevelopRecipe? {
        if delayMilliseconds > 0 { try? await Task.sleep(for: .milliseconds(delayMilliseconds)) }
        if isCancelled() { return nil }
        return recipe.with(exposure: ExposureValue.clamping(hundredths: Self.hundredths(for: variantID)))
    }
}
