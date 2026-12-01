import Foundation

// S18b: the Copy / Paste / Sync / Reset row of the `cameraLook` operation (S18 brief section 7;
// PHASE1-RULES "Operator slices: settings groups and preset fields"): one row "Profile" in the
// Treatment & Profile group, field path `cameraLook.look`, value token `native` or `<id>@<version>`,
// checked by default like every row except Crop.
//
// **A look is for one camera.** The merge here knows the two recipes only, not the photos'
// cameras, so it assigns the source's look and the app's ``CameraLookSettingsRows`` hook
// (PhotoApplication `CameraLookRecipeChecking`) then decides per destination:
// - pasting Apple native always applies;
// - pasting a look applies only to a destination it is applicable to; any other destination
//   keeps its own profile and its outcome notes "Profile skipped: … is for <camera>", while the
//   other checked settings still apply to that photo.
// Without the hook a pasted look is never written onto another photo (the destination keeps its own).

extension SettingsItemID {
    /// S18b: the camera profile (Apple native, or a matched look).
    public static let cameraProfile = SettingsItemID("profile.cameraLook")
}

extension OperationSettings {
    /// OP-LOOK-1 `cameraLook`: one row, "Profile", in Treatment & Profile.
    public static let cameraLook = OperationSettings(
        operationID: CameraLookValues.operationID, recipeProperties: ["cameraLook"],
        items: [
            SettingsItem(
                id: .cameraProfile, group: .treatmentProfile, title: CameraLookText.rowTitle,
                fields: [
                    SettingsField(
                        path: SettingsFieldPath(operationID: CameraLookValues.operationID, paramKey: "look"),
                        read: { .token($0.cameraLook.token) },
                        assign: { source, destination in destination.with(cameraLook: source.cameraLook) }
                    ),
                ],
                applicability: .rule(CameraLookSettingsRows.applicability)
            ),
        ]
    )
}

public enum CameraLookSettingsRows {
    /// A rendered (non-RAW) destination has no profile choice: the row is left out and noted.
    static let applicability: @Sendable (SettingsMergeContext) -> String? = { context in
        context.destinationKind == RecipeProviderConfig.renderedKind ? CameraLookInapplicableReason.renderedFile.token : nil
    }

    /// Whether a merged destination took a look from the source that the app must check against
    /// the destination's own camera before the batch commits: the merged look is a look (not
    /// Apple native) and differs from the one the destination had.
    public static func needsCheck(destination: DevelopRecipe, merged: DevelopRecipe) -> Bool {
        merged.cameraLook.look != nil && merged.cameraLook != destination.cameraLook
    }

    /// The merged recipe with the destination's own profile put back (the look did not apply).
    public static func keepingOwnProfile(destination: DevelopRecipe, merged: DevelopRecipe) -> DevelopRecipe {
        merged.with(cameraLook: destination.cameraLook)
    }

    /// The note of a skipped Profile row: `profile.cameraLook:profileOtherCamera`.
    public static func note(_ reason: CameraLookInapplicableReason) -> SettingsItemNote {
        SettingsItemNote(item: .cameraProfile, reason: reason.token)
    }

    /// The note of a Profile row left alone for `reason` (a `CameraDefaultDecision` reason or an
    /// inapplicability token; batch B1-J, the camera part of the import-defaults step).
    public static func note(reason: String) -> SettingsItemNote {
        SettingsItemNote(item: .cameraProfile, reason: reason)
    }

    /// The note when the pasted look is not in this copy of the app (it is never written).
    public static let lookUnavailableNote = SettingsItemNote(item: .cameraProfile, reason: CameraDefaultDecision.lookUnavailableReason)
}
