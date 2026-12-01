import Foundation

// S17d: the Copy / Paste / Sync row of OP-DEFRINGE-1 (S20 brief section 2.1; PHASE1-RULES "Operator
// slices: settings groups and preset fields"; ADR-071). One row, "Defringe", in the Lens
// Corrections group, registered directly after "Chromatic Aberration" (Lightroom lists Defringe in
// its Lens Corrections group; the exact row order and whether its own dialog folds Defringe into
// the Chromatic Aberration row are recalled, unverified until the keymap/reference pass).
//
// It is its own row because a registry row holds the fields of exactly one operation
// (`SettingsRegistry.defects`): `caAuto` and `defringe` are two operations.
//
// **Whole windows.** Each colour is one field (its amount and both hue endpoints together), so a
// paste never clamps one endpoint against the destination's old window. The values are plain
// numbers, valid for any photo: nothing here is per photo.

extension SettingsItemID {
    /// S17d: the purple and green Defringe amounts and hue ranges.
    public static let lensDefringe = SettingsItemID("lens.defringe")
}

extension OperationSettings {
    /// OP-DEFRINGE-1 `defringe`: one row, "Defringe", in Lens Corrections.
    public static let defringe = OperationSettings(
        operationID: DefringeValues.operationID, recipeProperties: ["defringe"],
        items: [
            SettingsItem(
                id: .lensDefringe, group: .lensCorrections, title: "Defringe",
                fields: DefringeColor.allCases.map { color in
                    SettingsField(
                        path: SettingsFieldPath(operationID: DefringeValues.operationID, paramKey: color.rawValue),
                        read: { .token(DefringeSettingsRows.token($0.defringe[color])) },
                        assign: { source, destination in
                            destination.with(defringe: destination.defringe.with(color, source.defringe[color]) ?? destination.defringe)
                        }
                    )
                }
            ),
        ]
    )
}

public enum DefringeSettingsRows {
    /// `amount/hueLo/hueHi` ("5/30/70") for reports.
    public static func token(_ window: DefringeWindow) -> String {
        "\(window.amount)/\(window.hueLo)/\(window.hueHi)"
    }
}
