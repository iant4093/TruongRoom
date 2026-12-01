import Foundation

/// History labels of the S15 edits (document 02: menus name the step).
public enum EffectsEditLabels {
    /// The label of the gesture that turned `base` into `recipe` when only the post-crop vignette
    /// or grain changed (launch recovery names the recovered step from the checkpointed recipe,
    /// which stores no label): the changed field's label ("Vignette Amount", "Grain Size") when
    /// exactly one field of one of the two operations differs and nothing else does, else nil
    /// (the caller shows "Edit"). A first grain edit also stores the seed; that is not a second
    /// change.
    public static func gestureLabel(from base: DevelopRecipe, to recipe: DevelopRecipe) -> String? {
        var other = base.values
        other.postCropVignette = recipe.postCropVignette
        other.grain = recipe.grain
        guard other == recipe.values else { return nil }
        let vignette = VignetteField.allCases.filter { base.postCropVignette[$0] != recipe.postCropVignette[$0] }
        let grain = GrainField.allCases.filter { base.grain[$0] != recipe.grain[$0] }
        guard base.postCropVignette.style == recipe.postCropVignette.style else { return nil }
        if vignette.count == 1, grain.isEmpty { return vignette[0].historyLabel }
        if grain.count == 1, vignette.isEmpty { return grain[0].historyLabel }
        return nil
    }
}
