import Foundation

/// The per-operation values of a recipe, as one value (G3). It is the **only** type that
/// carries operation values between layers: `RenderRequest`, `DevelopOpenContext`,
/// `PreviewWriteRequest`, the preview and export render paths and `DevelopGraph` all take a
/// `DevelopValues`, never one parameter per operation. A slice that adds an operation adds one
/// field here (with its identity as the default) and one in ``DevelopRecipe``; no signature
/// that passes values changes.
///
/// What it is **not**:
/// - not an identity. Frames, cached previews and exports are identified by the recipe hash
///   (plus the graph version), never by these values; two recipes with equal values but another
///   decoder pin or graph version are different recipes.
/// - not display state. The Option diagnostic, the `J` clipping indicators, zoom and the
///   display space stay outside it (they are never part of a recipe or an export).
/// - not the provider configuration or the accepted artifacts, which stay on the recipe.
///
/// Every field is the operation's identity by default, so `DevelopValues()` is "no operation":
/// the graph has no node and returns its input.
///
/// "Identity" here is the **recipe** identity (operator sheet 0.6): a value can be stored and
/// still have no graph node (a B&W mix while the treatment is Color). `isIdentity` is true only
/// when nothing is stored; `DevelopGraph.nodes(_:)` decides what renders.
public struct DevelopValues: Sendable, Hashable {
    /// OP-WB-1 (S08): a provider-stage operation. It has no graph node; it becomes decode
    /// overrides (``providerOverrides``).
    public var whiteBalance: WhiteBalanceSetting
    /// OP-EXPOSURE-1 (S04).
    public var exposure: ExposureValue
    /// OP-TONE-BASIC-1 (S09).
    public var basicTone: BasicToneValues
    /// OP-NR-CONV-1 (S13): the provider's noise reduction, a provider-stage operation (no graph
    /// node; ``providerOverrides``).
    public var noiseReduction: NoiseReductionValues
    /// OP-SHARPEN-BASELINE-1 (S13): our sharpening, on top of the provider's own.
    public var sharpen: SharpenValues
    /// OP-DETAIL-BAND-1 (S14): Clarity and Texture, after exposure, before Basic tone.
    public var detailBand: DetailBandValues
    /// OP-PRESENCE-1 (S10): Saturation and Vibrance.
    public var presence: PresenceValues
    /// OP-HSL-1 (S10): the HSL mixer, or the Black & White treatment with its mixer.
    public var colorMixer: ColorMixerValues
    /// OP-CURVE-PARAM-1 and OP-CURVE-1 (S11): the parametric curve and the four point curves.
    public var toneCurve: ToneCurveValues
    /// OP-GRADE-1 (S12): color grading (shadows, midtones, highlights, global; Balance, Blending).
    public var colorGrade: ColorGradeValues
    /// OP-VIGNETTE-PC-1 (S15): the post-crop vignette (Highlight Priority).
    public var postCropVignette: VignetteValues
    /// OP-GRAIN-1 (S15): grain and its stored seed.
    public var grain: GrainValues
    /// OP-CROP-GEOM-1 (S16): crop, straighten, quarter turns and flip.
    public var crop: CropValues
    /// OP-PERSPECTIVE-1 candidate (S16b): the manual Transform sliders.
    public var perspective: PerspectiveValues
    /// OP-LENS-1 (S17b): the profile correction (Enable Profile Corrections, the resolved terms and
    /// the three amounts): vignetting at the vignetting stage, distortion and lateral CA in the
    /// geometry resample.
    public var lensProfile: LensProfileValues
    /// OP-LENS-1 (S17b): the Manual tab (distortion, vignetting amount and midpoint).
    public var lensManual: LensManualValues
    /// OP-CA-AUTO-1 (S17c): Remove Chromatic Aberration and the photo's estimate (in the geometry
    /// resample, one lateral-CA source with the profile's TCA: ``LateralCASource``).
    public var caAuto: CAAutoValues
    /// OP-LOOK-1 (S18a): the camera look reference; identity is Apple's native rendering. The
    /// look's tables are not values: the render paths get them from the look store by this
    /// reference's hash.
    public var cameraLook: CameraLookValues
    /// OP-DEFRINGE-1 (S17d; a candidate until E-DF): the purple and green Defringe amounts and hue
    /// windows (the first stage after the geometry node).
    public var defringe: DefringeValues
    /// `dehaze` (ADR-130): card 5's approximation, between exposure and detailBand; labelled
    /// "approximate — not matching Lightroom".
    public var dehaze: DehazeValues

    public init(exposure: ExposureValue = .zero, basicTone: BasicToneValues = .identity,
                whiteBalance: WhiteBalanceSetting = .asShot, noiseReduction: NoiseReductionValues = .defaults,
                sharpen: SharpenValues = .defaults, detailBand: DetailBandValues = .identity,
                presence: PresenceValues = .identity, colorMixer: ColorMixerValues = .identity,
                toneCurve: ToneCurveValues = .identity, colorGrade: ColorGradeValues = .identity,
                postCropVignette: VignetteValues = .identity, grain: GrainValues = .identity,
                crop: CropValues = .identity, perspective: PerspectiveValues = .identity,
                lensProfile: LensProfileValues = .identity, lensManual: LensManualValues = .identity,
                caAuto: CAAutoValues = .identity, cameraLook: CameraLookValues = .identity, defringe: DefringeValues = .identity,
                dehaze: DehazeValues = .identity) {
        self.exposure = exposure
        self.basicTone = basicTone
        self.whiteBalance = whiteBalance
        self.noiseReduction = noiseReduction
        self.sharpen = sharpen
        self.detailBand = detailBand
        self.presence = presence
        self.colorMixer = colorMixer
        self.toneCurve = toneCurve
        self.colorGrade = colorGrade
        self.postCropVignette = postCropVignette
        self.grain = grain
        self.crop = crop
        self.perspective = perspective
        self.lensProfile = lensProfile
        self.lensManual = lensManual
        self.caAuto = caAuto
        self.cameraLook = cameraLook
        self.defringe = defringe
        self.dehaze = dehaze
    }

    /// Every operation at identity.
    public static let identity = DevelopValues()

    /// Whether every operation is at identity (the graph is an exact bypass).
    public var isIdentity: Bool { self == .identity }
}

extension DevelopRecipe {
    /// The operation values of this recipe.
    public var values: DevelopValues {
        DevelopValues(exposure: exposure, basicTone: basicTone, whiteBalance: whiteBalance, noiseReduction: noiseReduction,
                      sharpen: sharpen, detailBand: detailBand, presence: presence, colorMixer: colorMixer, toneCurve: toneCurve, colorGrade: colorGrade, postCropVignette: postCropVignette, grain: grain, crop: crop, perspective: perspective,
                      lensProfile: lensProfile, lensManual: lensManual, caAuto: caAuto, cameraLook: cameraLook, defringe: defringe, dehaze: dehaze)
    }

    /// The same recipe (provider configuration, accepted artifacts, graph version) with other
    /// operation values.
    public func with(values: DevelopValues) -> DevelopRecipe {
        with(exposure: values.exposure).with(basicTone: values.basicTone).with(whiteBalance: values.whiteBalance)
            .with(noiseReduction: values.noiseReduction).with(sharpen: values.sharpen).with(detailBand: values.detailBand)
            .with(presence: values.presence).with(colorMixer: values.colorMixer)
            .with(toneCurve: values.toneCurve)
            .with(colorGrade: values.colorGrade)
            .with(postCropVignette: values.postCropVignette).with(grain: values.grain).with(crop: values.crop)
            .with(perspective: values.perspective)
            .with(lensProfile: values.lensProfile).with(lensManual: values.lensManual).with(caAuto: values.caAuto)
            .with(cameraLook: values.cameraLook)
            .with(defringe: values.defringe)
            .with(dehaze: values.dehaze)
    }
}
