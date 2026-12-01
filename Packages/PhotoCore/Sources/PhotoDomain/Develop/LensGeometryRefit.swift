import Foundation

/// Batch B1-H (S17b × S16/S16b × S20a/S22a): the one rule for refitting a crop whose Constrain
/// flag is on after a command other than a Lens Corrections or Transform gesture changed the warp
/// of the photo (Paste, Sync, Reset, a preset, a sidecar). A Lens Corrections edit
/// (``LensEdit/applied(to:)``) and a Transform edit (``PerspectiveEditing``) already refit; a
/// settings merge and a preset delta now do the same, so a constrained crop never keeps a
/// rectangle that reaches outside the corrected frame.
///
/// Constrain is resolved here, at edit time, with the destination's own oriented source size;
/// the render never runs the solver (ADR-067). Without the source size the crop is left as it is
/// (the caller did not know the photo).
public enum LensGeometryRefit {
    /// The part of the lens operations that moves the green coordinate of the single resample:
    /// the profile's distortion as it renders (its resolved terms and its amount) and the Manual
    /// distortion. Lateral CA moves red and blue only (the coverage follows green) and vignetting
    /// is a gain, so neither refits a crop.
    private struct Warp: Hashable {
        let resolved: LensProfileResolution?
        let scale: Int
        let manual: Int
    }

    private static func warp(_ lens: LensCorrectionValues) -> Warp {
        let renders = lens.profile.renders(.distortion)
        return Warp(
            resolved: renders ? lens.profile.resolved : nil, scale: renders ? lens.profile.scales[.distortion] : 0,
            manual: lens.manual.distortion
        )
    }

    /// Whether the two lens values warp the photo differently.
    public static func warpChanged(from old: LensCorrectionValues, to new: LensCorrectionValues) -> Bool {
        warp(old) != warp(new)
    }

    /// The crop of `values` refitted to the warp of `values` (its perspective and its lens
    /// geometry) when Constrain is on and the source size is known; otherwise unchanged.
    public static func resolvedCrop(_ crop: CropValues, values: DevelopValues, source: GeometrySourceSize?) -> CropValues {
        guard crop.constrain, let source else { return crop }
        return CropEditing.resolved(
            crop, sourceWidth: source.width, sourceHeight: source.height, perspective: values.perspective, lens: values.lens
        )
    }
}
