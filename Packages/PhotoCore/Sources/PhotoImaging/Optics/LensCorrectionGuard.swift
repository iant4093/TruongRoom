import Foundation
import PhotoDomain

/// The render compiler's double-correction assertion (S17 brief section 7), **per component** (ADR-101.4):
/// a recipe that would apply a lens **profile** component that the decoder corrects itself, or whose
/// decoder state is unknown, fails with `unsupportedOperation`. It never renders silently.
///
/// | Provider | A profile component in the recipe |
/// |---|---|
/// | RAW, built-in lens correction not supported, or supported and off (ADR-101: the recipe's recorded value, else the read-back default) | allowed |
/// | RAW, built-in lens correction supported and on | distortion and lateral CA refused; **vignetting allowed** |
/// | rendered file (JPEG, HEIC/HEIF, TIFF, PNG): the camera may have corrected it | refused |
///
/// ADR-101.4: Apple's switch counts as distortion — and as lateral chromatic aberration until that is
/// measured (E-EMBEDDED-LENS left it undetermined) — while its vignetting is unchanged (≤ 0.03 stop), so a
/// profile's vignetting stays allowed. A profile on a file whose built-in correction is off applies
/// normally, every component.
///
/// The manual sliders are not profile corrections: they are the user's own adjustment and are
/// allowed everywhere (as Lightroom allows them on any file). Estimated lateral CA (S17c) measures
/// residual misregistration and is allowed regardless (C17-3).
public enum LensCorrectionGuard {
    public static let decoderAppliedDiagnostic =
        "the file's built-in lens correction already corrects distortion and chromatic aberration; TruongRoom never corrects them a second time (turn Enable Profile Corrections off)"
    public static let renderedDiagnostic =
        "this file may already have been corrected by its camera; lens profile corrections apply to RAW files only"

    /// ADR-101.4: the components the decoder's built-in correction covers when it is on.
    public static let builtInComponents: Set<LensComponent> = BuiltInLensCorrection.coveredComponents

    /// The components built-in correction covers for a decoder in `state` (none when it does not correct).
    public static func builtInCovered(_ state: LensCorrectionState) -> Set<LensComponent> {
        state.builtInCoveredComponents
    }

    /// Whether a profile may correct `component` of a RAW whose decoder is in `state` (ADR-101.4).
    public static func profileAllowed(_ component: LensComponent, decoder state: LensCorrectionState) -> Bool {
        !builtInCovered(state).contains(component)
    }

    /// The rule itself: throws when `values` would correct a component the decoder corrects, or a
    /// rendered file's lens.
    public static func check(_ values: DevelopValues, decoder state: LensCorrectionState, renderedSource: Bool) throws(PhotoError) {
        guard !values.lensProfile.isRenderIdentity else { return }
        if renderedSource {
            throw PhotoError(.unsupportedOperation, retryability: .permanent, safeDiagnostic: renderedDiagnostic)
        }
        if !values.lensProfile.renderedComponents.isDisjoint(with: builtInCovered(state)) {
            throw PhotoError(.unsupportedOperation, retryability: .permanent, safeDiagnostic: decoderAppliedDiagnostic)
        }
    }

    /// The rule on a source inspection: the state its configuration decodes with (ADR-101: the recipe's
    /// recorded value, ``SourceInspection/effectiveLensCorrection``).
    public static func check(_ values: DevelopValues, inspection: SourceInspection) throws(PhotoError) {
        try check(values, decoder: inspection.effectiveLensCorrection, renderedSource: inspection.inspection.isRenderedSource)
    }

    /// The rule on a provider inspection alone (the read-back default: a recipe that records nothing).
    public static func check(_ values: DevelopValues, inspection: RawInspection) throws(PhotoError) {
        try check(values, decoder: inspection.lensCorrection, renderedSource: inspection.isRenderedSource)
    }

    /// The same rule on the decode configuration (export and preview builds resolve one).
    public static func check(_ values: DevelopValues, config: DecodeConfig) throws(PhotoError) {
        try check(values, decoder: config.effectiveLensCorrection, renderedSource: config.providerID == RenderedProviderIdentity.providerID)
    }
}
