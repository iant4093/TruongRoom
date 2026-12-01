import Foundation
import PhotoContracts
import PhotoDomain

/// The S15 rows of the Effects panel as Develop controls (brief sections 5 and 7): five
/// post-crop vignette rows and three grain rows. They use the generic slider path
/// (``SliderGestureTracker``): one gesture, one revision, checkpoints, Escape restores.
///
/// **The grain seed.** The edit that first creates the grain operation on a variant stores the
/// new-operation seed (`GrainSeed.newOperation(for:)`: since ADR-103 the one fixed seed, with grain
/// version 4) in the recipe; undo removes it with the operation,
/// and redo restores the same number because it is in the recipe. The seed therefore travels in
/// the patch (`EditPatch.setGrain(_, _, seed:)`) and in the shown values, both made here from the
/// variant, so the transient frame, the checkpoint and the committed revision all hold the same
/// recipe bytes.
extension DevelopControl {
    /// The eight Effects rows in display order: the vignette's, then grain's.
    public static let vignetteRows: [DevelopControl] = VignetteField.displayOrder.map { DevelopControl.vignette($0) }
    public static let grainRows: [DevelopControl] = GrainField.displayOrder.map { DevelopControl.grain($0) }
    public static let effectsRows: [DevelopControl] = vignetteRows + grainRows

    /// Whether the control belongs to the Effects panel.
    public var isEffect: Bool {
        switch self {
        case .vignette, .grain: true
        default: false
        }
    }

    /// The patch of a gesture on `variantID`: for a grain row it offers the new-operation seed
    /// (used only if the head has none); every other control is ``patch(_:)``.
    public func patch(_ value: Int, variantID: VariantID) -> EditPatch {
        if case .grain(let field) = self {
            return .setGrain(field, GrainValues.clamp(value), seed: GrainSeed.newOperation(for: variantID))
        }
        return patch(value)
    }

    /// Rehearsal integration (S08 + S15): a gesture's patch carries both the white balance
    /// companion (S08) and, for grain, the new-operation seed (S15, ADR-103).
    public func patch(_ value: Int, companion: Int?, variantID: VariantID) -> EditPatch {
        patch(value, companion: companion, variantID: variantID, source: nil)
    }

    /// S16b integration (lease 12): a gesture's patch with everything a row needs — the white balance
    /// companion (S08), the grain seed (S15) and the oriented source size (S16b; a Transform or lens row
    /// refits the crop with it). S16b's call sites passed only the source, so a white balance commit
    /// stored 2000 K / tint 0 for the other number and a grain gesture lost its seed.
    public func patch(_ value: Int, companion: Int?, variantID: VariantID, source: GeometrySourceSize?) -> EditPatch {
        if case .grain = self { return patch(value, variantID: variantID) }
        return patch(value, companion: companion, source: source)
    }

    /// The shown values with this control set to `value`, exactly as ``patch(_:variantID:)``
    /// changes the recipe (so the transient recipe hash equals the committed one).
    public func setting(_ value: Int, in values: DevelopValues, variantID: VariantID?) -> DevelopValues {
        if case .grain(let field) = self, let variantID {
            var result = values
            result.grain = values.grain.with(field, value, seed: GrainSeed.newOperation(for: variantID))
            return result
        }
        return setting(value, in: values)
    }

    /// The row's range, default and steps (Lightroom's numbers; brief section 7).
    public var effectRange: (minimum: Int, maximum: Int, defaultValue: Int)? {
        switch self {
        case .vignette(let field): (field.minimum, field.maximum, field.defaultValue)
        case .grain(let field): (GrainValues.minimum, GrainValues.maximum, field.defaultValue)
        default: nil
        }
    }

    /// The row's short title ("Amount"): the section header says which effect it belongs to.
    public var effectRowLabel: String? {
        switch self {
        case .vignette(let field): field.label
        case .grain(let field): field.label
        default: nil
        }
    }

    /// Why the row cannot be moved for these values, or nil: Highlights while the vignette's
    /// amount is 0 or positive (it applies to darkening only); Size and Roughness while the
    /// grain amount is 0. The stored values are kept either way.
    public func effectInactiveReason(in values: DevelopValues) -> String? {
        switch self {
        case .vignette(.highlights): values.postCropVignette.highlightsApplies ? nil : VignetteValues.highlightsDisabledReason
        case .grain(.size), .grain(.roughness): values.grain.shapeRowsApply ? nil : GrainValues.inactiveRowReason
        // S17b: a profile amount needs an enabled profile with that component (no control that
        // looks working and does nothing); the Midpoint needs a Vignetting amount.
        case .lensScale(let field): LensControls.scaleInactiveReason(field, in: values.lensProfile)
        case .lensManual(.vignettingMidpoint): values.lensManual.vignettingAmount != 0 ? nil : LensControls.midpointInactiveReason
        default: nil
        }
    }

    /// The row's display text ("−30", "+10", "50").
    public func effectDisplayText(_ value: Int) -> String {
        switch self {
        case .vignette(let field): VignetteValues.displayText(value, field)
        default: String(value)
        }
    }
}
