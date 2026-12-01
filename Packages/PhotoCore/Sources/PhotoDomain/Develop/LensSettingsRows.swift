import Foundation

// S17b: the Copy / Paste / Sync rows of the two lens operations (S20 brief section 2.1; PHASE1-RULES
// "Operator slices: settings groups and preset fields"; S17 brief section 5 "Copy/Sync: a Lens
// Corrections category"). Lightroom's Lens Corrections group lists "Lens Profile Corrections",
// "Chromatic Aberration", Upright and Transform rows and "Lens Vignetting" (recalled; unverified in
// the keymap/reference pass). Chromatic Aberration is OP-CA-AUTO-1 (S17c) and has no row until S17c.
//
// **Resolved terms are per photo.** `resolved` holds the profile's terms at one photo's own focal
// length, aperture and orientation, so they are never pasted blindly onto another photo:
// - the assignment field copies the source's assignment only when the source's lens was chosen by
//   hand (Manual or a rule: the same lens for every photo, as in a Viltrox series); an Auto source
//   leaves each destination's own assignment in place (each photo keeps its own exact match);
// - a copied assignment is re-resolved for each destination by the app's lens resolver before the
//   batch commits (``LensSettingsRows/needsResolution(_:)``; PhotoApplication `LensResolutionHook`).
//   Without a resolver the destination keeps its own assignment and the row is noted.

extension SettingsItemID {
    /// S17b: Enable Profile Corrections, the profile assignment and the three amounts.
    public static let lensProfileCorrections = SettingsItemID("lens.profileCorrections")
    /// S17b: Manual distortion.
    public static let lensManualDistortion = SettingsItemID("lens.manualDistortion")
    /// S17b: Manual vignetting (amount and midpoint).
    public static let lensVignetting = SettingsItemID("lens.vignetting")
}

extension OperationSettings {
    /// OP-LENS-1 `lensProfile`: one row, "Lens Profile Corrections", in Lens Corrections.
    public static let lensProfile = OperationSettings(
        operationID: LensProfileValues.operationID, recipeProperties: ["lensProfile"],
        items: [
            SettingsItem(
                id: .lensProfileCorrections, group: .lensCorrections, title: "Lens Profile Corrections",
                fields: [
                    SettingsField(
                        path: SettingsFieldPath(operationID: LensProfileValues.operationID, paramKey: "enable"),
                        read: { .integer($0.lensProfile.enabled ? 1 : 0) },
                        assign: { source, destination in destination.with(lensProfile: destination.lensProfile.with(enabled: source.lensProfile.enabled)) }
                    ),
                    SettingsField(
                        path: SettingsFieldPath(operationID: LensProfileValues.operationID, paramKey: "scales"),
                        read: { recipe in
                            let scales = recipe.lensProfile.scales
                            return .token("\(scales.distortion)/\(scales.tca)/\(scales.vignetting)")
                        },
                        assign: { source, destination in
                            var profile = destination.lensProfile
                            for field in LensScaleField.allCases { profile = profile.with(field, source.lensProfile.scales[field]) }
                            return destination.with(lensProfile: profile)
                        }
                    ),
                    SettingsField(
                        path: SettingsFieldPath(operationID: LensProfileValues.operationID, paramKey: "profile"),
                        read: { recipe in .token(LensSettingsRows.assignmentToken(recipe.lensProfile)) },
                        assign: { source, destination in LensSettingsRows.assigningProfile(from: source, to: destination) }
                    ),
                ],
                applicability: .rule(LensSettingsRows.profileApplicability)
            ),
        ]
    )

    /// OP-LENS-1 `lensManual`: "Manual Distortion" and "Lens Vignetting" in Lens Corrections.
    public static let lensManual = OperationSettings(
        operationID: LensManualValues.operationID, recipeProperties: ["lensManual"],
        items: [
            SettingsItem(
                id: .lensManualDistortion, group: .lensCorrections, title: "Manual Distortion",
                fields: [
                    SettingsField(
                        path: SettingsFieldPath(operationID: LensManualValues.operationID, paramKey: "distortion"),
                        read: { .integer($0.lensManual.distortion) },
                        assign: { source, destination in
                            destination.with(lensManual: destination.lensManual.with(.distortion, source.lensManual.distortion))
                        }
                    ),
                ]
            ),
            SettingsItem(
                id: .lensVignetting, group: .lensCorrections, title: "Lens Vignetting",
                fields: [
                    SettingsField(
                        path: SettingsFieldPath(operationID: LensManualValues.operationID, paramKey: "vignetting"),
                        read: { recipe in .token("\(recipe.lensManual.vignettingAmount)/\(recipe.lensManual.vignettingMidpoint)") },
                        assign: { source, destination in
                            destination.with(lensManual: destination.lensManual
                                .with(.vignettingAmount, source.lensManual.vignettingAmount)
                                .with(.vignettingMidpoint, source.lensManual.vignettingMidpoint))
                        }
                    ),
                ]
            ),
        ]
    )
}

public enum LensSettingsRows {
    /// The reason token of a profile row on a rendered (non-RAW) destination: the camera may have
    /// corrected such a file already, so its components are "unknown" and never corrected twice.
    public static let rawOnlyReason = "lensProfileRawOnly"
    /// The note of a profile row whose copied, hand-chosen assignment could not be resolved for the
    /// destination (no resolver, or no profile matches that photo): the photo kept its own assignment,
    /// while the row's switch and amounts follow the source (ADR-115 area review EF finding 14).
    public static let unresolvedReason = "lensUnresolved"

    static let profileApplicability: @Sendable (SettingsMergeContext) -> String? = { context in
        context.destinationIsRendered ? rawOnlyReason : nil
    }

    /// A compact identity of the assignment for reports: `mode|key|f/N` (or `none`).
    public static func assignmentToken(_ values: LensProfileValues) -> String {
        guard let profile = values.profile else { return "none" }
        let aperture = values.shot.fNumber.map { String(format: "f/%.2f", $0) } ?? "f/-"
        return "\(values.selection.mode.rawValue)|\(profile.key)|\(aperture)"
    }

    /// The assignment field's merge: a hand-chosen source assignment (Manual or a rule) is copied
    /// with the source's resolved terms marked for re-resolution; an Auto source leaves the
    /// destination's own assignment.
    ///
    /// Batch B1-H (ADR-083 item 4): when the source is **the same photo** (Reset to its own
    /// import-defaults step or baseline, a paste onto itself, a virtual copy of the same asset),
    /// the assignment is that photo's own and is taken exactly, Auto and "no profile" included:
    /// its resolved terms were made for this asset and need no re-resolution.
    static func assigningProfile(from source: DevelopRecipe, to destination: DevelopRecipe) -> DevelopRecipe {
        let from = source.lensProfile
        if source.sourceAssetID == destination.sourceAssetID {
            guard let profile = from.profile else { return destination.with(lensProfile: destination.lensProfile.withoutProfile) }
            let own = LensAssignment(profile: profile, resolved: from.resolved, selection: from.selection, shot: from.shot)
            return destination.with(lensProfile: destination.lensProfile.with(own, enable: nil))
        }
        guard from.selection.mode != .auto, let profile = from.profile else { return destination }
        let assignment = LensAssignment(profile: profile, resolved: from.resolved, selection: from.selection, shot: from.shot)
        return destination.with(lensProfile: destination.lensProfile.with(assignment, enable: nil))
    }

    /// Whether a merged destination carries a copied assignment whose terms must be re-resolved
    /// for that photo before the batch commits: its assignment equals the source's, the source's
    /// lens was chosen by hand, and the destination is another photo.
    public static func needsResolution(source: DevelopRecipe, merged: DevelopRecipe) -> Bool {
        let from = source.lensProfile
        guard from.selection.mode != .auto, from.profile != nil, merged.sourceAssetID != source.sourceAssetID else { return false }
        return merged.lensProfile.profile == from.profile && merged.lensProfile.resolved == from.resolved
    }
}
