import Foundation

// S17c: the Copy / Paste / Sync row of OP-CA-AUTO-1 (S20 brief section 2.1; PHASE1-RULES "Operator
// slices: settings groups and preset fields"; ADR-071: Remove Chromatic Aberration ↔
// `crs:AutoLateralCA`). Lightroom's Lens Corrections group lists "Lens Profile Corrections",
// "Chromatic Aberration", the Upright and Transform rows and "Lens Vignetting" (recalled; unverified
// in the keymap/reference pass), so the row is registered between the profile row and the Manual
// rows. Defringe (S17d) has its own row directly after this one (`DefringeSettingsRows.swift`): a
// registry row holds the fields of one operation only.
//
// **The estimate is per photo.** The row copies the switch only. A destination keeps its own
// estimate (or stays pending until its own is made): one photo's coefficients are never pasted onto
// another, whose lens, focal length and framing differ.

extension SettingsItemID {
    /// S17c: Remove Chromatic Aberration.
    public static let lensChromaticAberration = SettingsItemID("lens.chromaticAberration")
}

extension OperationSettings {
    /// OP-CA-AUTO-1 `caAuto`: one row, "Chromatic Aberration", in Lens Corrections.
    public static let caAuto = OperationSettings(
        operationID: CAAutoValues.operationID, recipeProperties: ["caAuto"],
        items: [
            SettingsItem(
                id: .lensChromaticAberration, group: .lensCorrections, title: "Chromatic Aberration",
                fields: [
                    SettingsField(
                        path: SettingsFieldPath(operationID: CAAutoValues.operationID, paramKey: "enabled"),
                        read: { .integer($0.caAuto.enabled ? 1 : 0) },
                        assign: { source, destination in CAAutoSettingsRows.assigningSwitch(from: source, to: destination) }
                    ),
                ]
            ),
        ]
    )
}

public enum CAAutoSettingsRows {
    /// The switch copied; the destination's own estimate kept. The same photo (a paste onto itself
    /// or a snapshot of it) keeps whatever it stores.
    static func assigningSwitch(from source: DevelopRecipe, to destination: DevelopRecipe) -> DevelopRecipe {
        destination.with(caAuto: destination.caAuto.with(enabled: source.caAuto.enabled))
    }
}
