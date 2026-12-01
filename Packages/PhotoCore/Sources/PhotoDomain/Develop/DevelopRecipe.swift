import Foundation

/// The encoder element of one exposure operation (OP-EXPOSURE-1, version 1):
/// `{"id":"exposure","params":{"ev":0.37},"version":1}`. S05's strict decoder in PhotoParsers
/// reads it back (it accepts `ev` only as the binary64 nearest an exact hundredth).
public struct ExposureOperationElement: Sendable, Hashable, Encodable {
    public let exposure: ExposureValue

    public init(_ exposure: ExposureValue) {
        self.exposure = exposure
    }

    enum CodingKeys: String, CodingKey {
        case id, params, version
    }

    private struct Parameters: Encodable {
        let ev: Double
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(ExposureValue.operationID, forKey: .id)
        try container.encode(Parameters(ev: exposure.ev), forKey: .params)
        try container.encode(ExposureValue.algorithmVersion, forKey: .version)
    }
}

/// A recipe's reference to one accepted immutable artifact (document 30 `acceptedArtifacts`;
/// S05 brief section 4.3): `{formatID, formatVersion, hash, role}`. It must equal the
/// revision's `revision_artifacts` rows.
public struct AcceptedArtifactReference: Sendable, Hashable, Encodable {
    public let hash: SHA256Digest
    public let role: String
    public let formatID: String
    public let formatVersion: UInt32

    public init(hash: SHA256Digest, role: String, formatID: String, formatVersion: UInt32) {
        self.hash = hash
        self.role = role
        self.formatID = formatID
        self.formatVersion = formatVersion
    }

    enum CodingKeys: String, CodingKey {
        case formatID, formatVersion, hash, role
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(formatID, forKey: .formatID)
        try container.encode(formatVersion, forKey: .formatVersion)
        try container.encode(hash.hex, forKey: .hash)
        try container.encode(role, forKey: .role)
    }
}

/// One element of a recipe's ordered `operations` array. The array order is the canonical
/// order of ``GraphRegistry`` (graph v3; C-11, C16-1); identity operations are omitted.
///
/// A slice that fills a slot adds its case here, its ``kind`` and its `encode` line.
public enum RecipeOperationElement: Sendable, Hashable, Encodable {
    case exposure(ExposureOperationElement)
    case basicTone(BasicToneOperationElement)
    case whiteBalance(WhiteBalanceOperationElement)
    case noiseReduction(NoiseReductionOperationElement)
    case sharpen(SharpenOperationElement)
    case detailBand(DetailBandOperationElement)
    case presence(PresenceOperationElement)
    case colorMixer(ColorMixerOperationElement)
    case toneCurve(ToneCurveOperationElement)
    case colorGrade(ColorGradeOperationElement)
    case postCropVignette(VignetteOperationElement)
    case grain(GrainOperationElement)
    case crop(CropOperationElement)
    case perspective(PerspectiveOperationElement)
    case lensProfile(LensProfileOperationElement)
    case lensManual(LensManualOperationElement)
    case caAuto(CAAutoOperationElement)
    /// S18a: OP-LOOK-1 `cameraLook` (the look reference).
    case cameraLook(CameraLookOperationElement)
    case defringe(DefringeOperationElement)
    /// ADR-130: `dehaze` (approximate, labelled).
    case dehaze(DehazeOperationElement)

    /// The registry kind of this element (it decides the element's place in the array).
    public var kind: RecipeOperationKind {
        switch self {
        case .exposure: .exposure
        case .basicTone: .basicTone
        case .whiteBalance: .whiteBalance
        case .noiseReduction: .noiseReduction
        case .sharpen: .sharpen
        case .detailBand: .detailBand
        case .presence: .presence
        case .colorMixer: .colorMixer
        case .toneCurve: .toneCurve
        case .colorGrade: .colorGrade
        case .postCropVignette: .postCropVignette
        case .grain: .grain
        case .crop: .crop
        case .perspective: .perspective
        case .lensProfile: .lensProfile
        case .lensManual: .lensManual
        case .caAuto: .caAuto
        case .cameraLook: .cameraLook
        case .defringe: .defringe
        case .dehaze: .dehaze
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .exposure(let element): try element.encode(to: encoder)
        case .basicTone(let element): try element.encode(to: encoder)
        case .whiteBalance(let element): try element.encode(to: encoder)
        case .noiseReduction(let element): try element.encode(to: encoder)
        case .sharpen(let element): try element.encode(to: encoder)
        case .detailBand(let element): try element.encode(to: encoder)
        case .presence(let element): try element.encode(to: encoder)
        case .colorMixer(let element): try element.encode(to: encoder)
        case .toneCurve(let element): try element.encode(to: encoder)
        case .colorGrade(let element): try element.encode(to: encoder)
        case .postCropVignette(let element): try element.encode(to: encoder)
        case .grain(let element): try element.encode(to: encoder)
        case .crop(let element): try element.encode(to: encoder)
        case .perspective(let element): try element.encode(to: encoder)
        case .lensProfile(let element): try element.encode(to: encoder)
        case .lensManual(let element): try element.encode(to: encoder)
        case .caAuto(let element): try element.encode(to: encoder)
        case .cameraLook(let element): try element.encode(to: encoder)
        case .defringe(let element): try element.encode(to: encoder)
        case .dehaze(let element): try element.encode(to: encoder)
        }
    }
}

/// A complete recipe of schema 1 as this build understands it (S05; graph v2 from S09, graph v3
/// from G3): the provider configuration, the ordered operations and the accepted artifacts. Recipes are
/// decoded from stored bytes by the strict decoder (PhotoParsers via the catalog's
/// `RecipeCodec`) and encoded by ``RecipeEncoder``. At EV 0 with Basic tone at identity the
/// operations are empty, so a baseline's re-encoding equals the S03 baseline bytes exactly.
///
/// **Graph versions (C-11, ADR-046 item 5; graph v3: S10–S15 operator sheets 0.7, C16-1).**
/// Graph v1 is exposure only. Graph v2 declares white balance (provider stage) → exposure →
/// basic tone. Graph v3 declares every slot of ``GraphRegistry``; its operations that this
/// build has no implementation for are reported as unsupported, never ignored. Stored v1 and
/// v2 bytes are never rewritten and render bit-identically under the v3 code path (an absent
/// operation has no node); every revision an edit creates is written at v3
/// (``upgradedToCurrentGraph()``). A metadata revision copies its base's bytes, whatever
/// their graph version.
///
/// Develop renders the transient recipe built exactly as the commit will build it (pinned
/// decoder included), so the presented frame's recipe hash equals the committed
/// `recipe_hash` (S05 brief section 2.7; D4-14).
public struct DevelopRecipe: Sendable, Hashable, Encodable {
    /// The graph version new revisions are written at (graph v3).
    public static let currentGraphVersion: UInt32 = GraphRegistry.currentGraphVersion
    /// The graph versions this build decodes and renders.
    public static let readableGraphVersions: Set<UInt32> = GraphRegistry.readableGraphVersions

    public let sourceAssetID: AssetID
    public let providerConfig: RecipeProviderConfig
    public let exposure: ExposureValue
    public let acceptedArtifacts: [AcceptedArtifactReference]
    /// OP-TONE-BASIC-1 (graph v2 and later; identity under graph v1).
    public let basicTone: BasicToneValues
    /// OP-PRESENCE-1 (S10; graph v3): Saturation and Vibrance.
    public let presence: PresenceValues
    /// OP-HSL-1 (S10; graph v3): the HSL mixer or Black & White. Stored whenever any value
    /// differs from its default, rendered only when it changes pixels (operator sheet 0.6).
    public let colorMixer: ColorMixerValues
    /// OP-CURVE-PARAM-1 and OP-CURVE-1 (S11; graph v3): the parametric curve and the four point
    /// curves. Stored whenever any value differs from its default (moved splits included),
    /// rendered only when it changes pixels (operator sheet 0.6).
    public let toneCurve: ToneCurveValues
    /// OP-GRADE-1 (S12; graph v3): color grading. Stored whenever any value differs from its
    /// default (Blending 50, everything else 0), rendered only when a saturation or a luminance
    /// is not 0 (operator sheet 0.6).
    public let colorGrade: ColorGradeValues
    /// OP-VIGNETTE-PC-1 (S15; graph v3): the post-crop vignette. Stored whenever a field differs
    /// from its default, rendered only when the amount is not 0 (operator sheet 0.6).
    public let postCropVignette: VignetteValues
    /// OP-GRAIN-1 (S15; graph v3): grain and its stored seed. Stored once it has a seed, rendered
    /// only when the amount is not 0.
    public let grain: GrainValues
    /// OP-CROP-GEOM-1 (S16; graph v3; identity under graphs 1 and 2).
    public let crop: CropValues
    /// OP-PERSPECTIVE-1 candidate (S16b; graph v3; identity under graphs 1 and 2).
    public let perspective: PerspectiveValues
    /// OP-LENS-1 `lensProfile` (S17b; graph v3): stored whenever a field differs from its default,
    /// rendered only from its resolved terms while enabled (render identity: disabled, nothing
    /// resolved, or every resolved component at amount 0).
    public let lensProfile: LensProfileValues
    /// OP-LENS-1 `lensManual` (S17b; graph v3): stored whenever a field differs from its default
    /// (midpoint 50, the others 0); a midpoint alone renders nothing.
    public let lensManual: LensManualValues
    /// OP-CA-AUTO-1 `caAuto` (S17c; graph v3): stored when on or when it holds an estimate; renders
    /// only an `estimated` result while on (a pending one renders the renderer's estimate for the
    /// source, the same number every time; the next commit stores it).
    public let caAuto: CAAutoValues
    /// OP-LOOK-1 `cameraLook` (S18a; graph v3): the camera look reference; `.identity` is Apple's
    /// native rendering (no operation). Recipe identity is render identity.
    public let cameraLook: CameraLookValues
    /// OP-DEFRINGE-1 `defringe` (S17d; graph v3; a candidate until E-DF): stored whenever a field
    /// differs from its default (amounts 0, purple hue 30–70, green hue 40–60); renders only when
    /// an amount is not 0.
    public let defringe: DefringeValues
    /// `dehaze` (ADR-130; graph v3): card 5's approximation, labelled "approximate — not matching
    /// Lightroom"; stored (and rendered) when the amount is not 0, at its recorded version.
    public let dehaze: DehazeValues
    /// The graph version of these bytes (1 for a baseline and for S05-era edits).
    public let graphVersion: UInt32
    /// OP-WB-1 (S08; graph v2 and later; As Shot under graph v1): a provider-stage operation.
    public let whiteBalance: WhiteBalanceSetting
    /// OP-NR-CONV-1 (S13; graph v3): the provider's noise reduction, a provider-stage operation.
    public let noiseReduction: NoiseReductionValues
    /// OP-SHARPEN-BASELINE-1 (S13; graph v3): stored when any field is not its default, rendered
    /// when Amount is not 0.
    public let sharpen: SharpenValues
    /// OP-DETAIL-BAND-1 (S14; graph v3): Clarity and Texture, stored (and rendered) when either
    /// is not 0.
    public let detailBand: DetailBandValues

    public init(baseline: BaselineRecipe, exposure: ExposureValue) {
        sourceAssetID = baseline.sourceAssetID
        providerConfig = baseline.providerConfig
        self.exposure = exposure
        acceptedArtifacts = []
        basicTone = .identity
        presence = .identity
        colorMixer = .identity
        toneCurve = .identity
        colorGrade = .identity
        postCropVignette = .identity
        grain = .identity
        crop = .identity
        perspective = .identity
        lensProfile = .identity
        lensManual = .identity
        caAuto = .identity
        cameraLook = .identity
        defringe = .identity
        dehaze = .identity
        graphVersion = BaselineRecipe.graphVersion
        whiteBalance = .asShot
        noiseReduction = .defaults
        sharpen = .defaults
        detailBand = .identity
    }

    public init(
        sourceAssetID: AssetID, providerConfig: RecipeProviderConfig, exposure: ExposureValue,
        acceptedArtifacts: [AcceptedArtifactReference] = [], basicTone: BasicToneValues = .identity,
        presence: PresenceValues = .identity, colorMixer: ColorMixerValues = .identity, toneCurve: ToneCurveValues = .identity,
        colorGrade: ColorGradeValues = .identity, postCropVignette: VignetteValues = .identity, grain: GrainValues = .identity,
        graphVersion: UInt32 = BaselineRecipe.graphVersion, whiteBalance: WhiteBalanceSetting = .asShot,
        noiseReduction: NoiseReductionValues = .defaults, sharpen: SharpenValues = .defaults,
        detailBand: DetailBandValues = .identity, crop: CropValues = .identity,
        perspective: PerspectiveValues = .identity, lensProfile: LensProfileValues = .identity,
        lensManual: LensManualValues = .identity, caAuto: CAAutoValues = .identity, cameraLook: CameraLookValues = .identity,
        defringe: DefringeValues = .identity, dehaze: DehazeValues = .identity
    ) {
        self.sourceAssetID = sourceAssetID
        self.providerConfig = providerConfig
        self.exposure = exposure
        self.acceptedArtifacts = acceptedArtifacts
        self.basicTone = basicTone
        self.presence = presence
        self.colorMixer = colorMixer
        self.toneCurve = toneCurve
        self.colorGrade = colorGrade
        self.postCropVignette = postCropVignette
        self.grain = grain
        self.graphVersion = graphVersion
        self.whiteBalance = whiteBalance
        self.noiseReduction = noiseReduction
        self.sharpen = sharpen
        self.detailBand = detailBand
        self.crop = crop
        self.perspective = perspective
        self.lensProfile = lensProfile
        self.lensManual = lensManual
        self.caAuto = caAuto
        self.cameraLook = cameraLook
        self.defringe = defringe
        self.dehaze = dehaze
    }

    /// The same recipe with another exposure.
    public func with(exposure: ExposureValue) -> DevelopRecipe {
        DevelopRecipe(sourceAssetID: sourceAssetID, providerConfig: providerConfig, exposure: exposure,
                      acceptedArtifacts: acceptedArtifacts, basicTone: basicTone, presence: presence, colorMixer: colorMixer, toneCurve: toneCurve, colorGrade: colorGrade, postCropVignette: postCropVignette, grain: grain,
                      graphVersion: graphVersion, whiteBalance: whiteBalance, noiseReduction: noiseReduction, sharpen: sharpen,
                      detailBand: detailBand, crop: crop, perspective: perspective,
                      lensProfile: lensProfile, lensManual: lensManual, caAuto: caAuto, cameraLook: cameraLook, defringe: defringe, dehaze: dehaze)
    }

    /// The same recipe with other Basic tone values.
    public func with(basicTone: BasicToneValues) -> DevelopRecipe {
        DevelopRecipe(sourceAssetID: sourceAssetID, providerConfig: providerConfig, exposure: exposure,
                      acceptedArtifacts: acceptedArtifacts, basicTone: basicTone, presence: presence, colorMixer: colorMixer, toneCurve: toneCurve, colorGrade: colorGrade, postCropVignette: postCropVignette, grain: grain,
                      graphVersion: graphVersion, whiteBalance: whiteBalance, noiseReduction: noiseReduction, sharpen: sharpen,
                      detailBand: detailBand, crop: crop, perspective: perspective,
                      lensProfile: lensProfile, lensManual: lensManual, caAuto: caAuto, cameraLook: cameraLook, defringe: defringe, dehaze: dehaze)
    }

    /// The same recipe with another white balance (`.asShot` removes the operation).
    public func with(whiteBalance: WhiteBalanceSetting) -> DevelopRecipe {
        DevelopRecipe(sourceAssetID: sourceAssetID, providerConfig: providerConfig, exposure: exposure,
                      acceptedArtifacts: acceptedArtifacts, basicTone: basicTone, presence: presence, colorMixer: colorMixer, toneCurve: toneCurve, colorGrade: colorGrade, postCropVignette: postCropVignette, grain: grain,
                      graphVersion: graphVersion, whiteBalance: whiteBalance, noiseReduction: noiseReduction, sharpen: sharpen,
                      detailBand: detailBand, crop: crop, perspective: perspective,
                      lensProfile: lensProfile, lensManual: lensManual, caAuto: caAuto, cameraLook: cameraLook, defringe: defringe, dehaze: dehaze)
    }

    /// The same recipe with other noise reduction values (all defaults removes the operation).
    public func with(noiseReduction: NoiseReductionValues) -> DevelopRecipe {
        DevelopRecipe(sourceAssetID: sourceAssetID, providerConfig: providerConfig, exposure: exposure,
                      acceptedArtifacts: acceptedArtifacts, basicTone: basicTone, presence: presence, colorMixer: colorMixer, toneCurve: toneCurve, colorGrade: colorGrade, postCropVignette: postCropVignette, grain: grain,
                      graphVersion: graphVersion, whiteBalance: whiteBalance, noiseReduction: noiseReduction, sharpen: sharpen,
                      detailBand: detailBand, crop: crop, perspective: perspective,
                      lensProfile: lensProfile, lensManual: lensManual, caAuto: caAuto, cameraLook: cameraLook, defringe: defringe, dehaze: dehaze)
    }

    /// The same recipe with other sharpening values (all defaults removes the operation).
    public func with(sharpen: SharpenValues) -> DevelopRecipe {
        DevelopRecipe(sourceAssetID: sourceAssetID, providerConfig: providerConfig, exposure: exposure,
                      acceptedArtifacts: acceptedArtifacts, basicTone: basicTone, presence: presence, colorMixer: colorMixer, toneCurve: toneCurve, colorGrade: colorGrade, postCropVignette: postCropVignette, grain: grain,
                      graphVersion: graphVersion, whiteBalance: whiteBalance, noiseReduction: noiseReduction, sharpen: sharpen,
                      detailBand: detailBand, crop: crop, perspective: perspective,
                      lensProfile: lensProfile, lensManual: lensManual, caAuto: caAuto, cameraLook: cameraLook, defringe: defringe, dehaze: dehaze)
    }

    /// The same recipe with other Clarity and Texture values (both 0 removes the operation).
    public func with(detailBand: DetailBandValues) -> DevelopRecipe {
        DevelopRecipe(sourceAssetID: sourceAssetID, providerConfig: providerConfig, exposure: exposure,
                      acceptedArtifacts: acceptedArtifacts, basicTone: basicTone, presence: presence, colorMixer: colorMixer, toneCurve: toneCurve, colorGrade: colorGrade, postCropVignette: postCropVignette, grain: grain,
                      graphVersion: graphVersion, whiteBalance: whiteBalance, noiseReduction: noiseReduction, sharpen: sharpen,
                      detailBand: detailBand, crop: crop, perspective: perspective,
                      lensProfile: lensProfile, lensManual: lensManual, caAuto: caAuto, cameraLook: cameraLook, defringe: defringe, dehaze: dehaze)
    }

    /// The same recipe with other Presence values (S10).
    public func with(presence: PresenceValues) -> DevelopRecipe {
        DevelopRecipe(sourceAssetID: sourceAssetID, providerConfig: providerConfig, exposure: exposure,
                      acceptedArtifacts: acceptedArtifacts, basicTone: basicTone, presence: presence, colorMixer: colorMixer, toneCurve: toneCurve, colorGrade: colorGrade, postCropVignette: postCropVignette, grain: grain,
                      graphVersion: graphVersion, whiteBalance: whiteBalance, noiseReduction: noiseReduction, sharpen: sharpen,
                      detailBand: detailBand, crop: crop, perspective: perspective,
                      lensProfile: lensProfile, lensManual: lensManual, caAuto: caAuto, cameraLook: cameraLook, defringe: defringe, dehaze: dehaze)
    }

    /// The same recipe with other color mixer values (S10).
    public func with(colorMixer: ColorMixerValues) -> DevelopRecipe {
        DevelopRecipe(sourceAssetID: sourceAssetID, providerConfig: providerConfig, exposure: exposure,
                      acceptedArtifacts: acceptedArtifacts, basicTone: basicTone, presence: presence, colorMixer: colorMixer, toneCurve: toneCurve, colorGrade: colorGrade, postCropVignette: postCropVignette, grain: grain,
                      graphVersion: graphVersion, whiteBalance: whiteBalance, noiseReduction: noiseReduction, sharpen: sharpen,
                      detailBand: detailBand, crop: crop, perspective: perspective,
                      lensProfile: lensProfile, lensManual: lensManual, caAuto: caAuto, cameraLook: cameraLook, defringe: defringe, dehaze: dehaze)
    }

    /// The same recipe with other tone curve values (S11).
    public func with(toneCurve: ToneCurveValues) -> DevelopRecipe {
        DevelopRecipe(sourceAssetID: sourceAssetID, providerConfig: providerConfig, exposure: exposure,
                      acceptedArtifacts: acceptedArtifacts, basicTone: basicTone, presence: presence, colorMixer: colorMixer, toneCurve: toneCurve, colorGrade: colorGrade, postCropVignette: postCropVignette, grain: grain,
                      graphVersion: graphVersion, whiteBalance: whiteBalance, noiseReduction: noiseReduction, sharpen: sharpen,
                      detailBand: detailBand, crop: crop, perspective: perspective,
                      lensProfile: lensProfile, lensManual: lensManual, caAuto: caAuto, cameraLook: cameraLook, defringe: defringe, dehaze: dehaze)
    }

    /// The same recipe with other color grading values (S12).
    public func with(colorGrade: ColorGradeValues) -> DevelopRecipe {
        DevelopRecipe(sourceAssetID: sourceAssetID, providerConfig: providerConfig, exposure: exposure,
                      acceptedArtifacts: acceptedArtifacts, basicTone: basicTone, presence: presence, colorMixer: colorMixer, toneCurve: toneCurve, colorGrade: colorGrade, postCropVignette: postCropVignette, grain: grain,
                      graphVersion: graphVersion, whiteBalance: whiteBalance, noiseReduction: noiseReduction, sharpen: sharpen,
                      detailBand: detailBand, crop: crop, perspective: perspective,
                      lensProfile: lensProfile, lensManual: lensManual, caAuto: caAuto, cameraLook: cameraLook, defringe: defringe, dehaze: dehaze)
    }

    /// The same recipe with other post-crop vignette values (S15).
    public func with(postCropVignette: VignetteValues) -> DevelopRecipe {
        DevelopRecipe(sourceAssetID: sourceAssetID, providerConfig: providerConfig, exposure: exposure,
                      acceptedArtifacts: acceptedArtifacts, basicTone: basicTone, presence: presence, colorMixer: colorMixer, toneCurve: toneCurve, colorGrade: colorGrade,
                      postCropVignette: postCropVignette, grain: grain,
                      graphVersion: graphVersion, whiteBalance: whiteBalance, noiseReduction: noiseReduction, sharpen: sharpen,
                      detailBand: detailBand, crop: crop, perspective: perspective,
                      lensProfile: lensProfile, lensManual: lensManual, caAuto: caAuto, cameraLook: cameraLook, defringe: defringe, dehaze: dehaze)
    }

    /// The same recipe with other grain values (S15); the seed travels with them.
    public func with(grain: GrainValues) -> DevelopRecipe {
        DevelopRecipe(sourceAssetID: sourceAssetID, providerConfig: providerConfig, exposure: exposure,
                      acceptedArtifacts: acceptedArtifacts, basicTone: basicTone, presence: presence, colorMixer: colorMixer, toneCurve: toneCurve, colorGrade: colorGrade,
                      postCropVignette: postCropVignette, grain: grain,
                      graphVersion: graphVersion, whiteBalance: whiteBalance, noiseReduction: noiseReduction, sharpen: sharpen,
                      detailBand: detailBand, crop: crop, perspective: perspective,
                      lensProfile: lensProfile, lensManual: lensManual, caAuto: caAuto, cameraLook: cameraLook, defringe: defringe, dehaze: dehaze)
    }

    /// The same recipe with other crop values (S16).
    public func with(crop: CropValues) -> DevelopRecipe {
        DevelopRecipe(sourceAssetID: sourceAssetID, providerConfig: providerConfig, exposure: exposure,
                      acceptedArtifacts: acceptedArtifacts, basicTone: basicTone, presence: presence, colorMixer: colorMixer, toneCurve: toneCurve, colorGrade: colorGrade,
                      postCropVignette: postCropVignette, grain: grain,
                      graphVersion: graphVersion, whiteBalance: whiteBalance, noiseReduction: noiseReduction, sharpen: sharpen,
                      detailBand: detailBand, crop: crop, perspective: perspective,
                      lensProfile: lensProfile, lensManual: lensManual, caAuto: caAuto, cameraLook: cameraLook, defringe: defringe, dehaze: dehaze)
    }

    /// The same recipe with other perspective values (S16b).
    public func with(perspective: PerspectiveValues) -> DevelopRecipe {
        DevelopRecipe(sourceAssetID: sourceAssetID, providerConfig: providerConfig, exposure: exposure,
                      acceptedArtifacts: acceptedArtifacts, basicTone: basicTone, presence: presence, colorMixer: colorMixer, toneCurve: toneCurve, colorGrade: colorGrade,
                      postCropVignette: postCropVignette, grain: grain,
                      graphVersion: graphVersion, whiteBalance: whiteBalance, noiseReduction: noiseReduction, sharpen: sharpen,
                      detailBand: detailBand, crop: crop, perspective: perspective,
                      lensProfile: lensProfile, lensManual: lensManual, caAuto: caAuto, cameraLook: cameraLook, defringe: defringe, dehaze: dehaze)
    }

    /// The same recipe with another lens profile correction (S17b; `.identity` removes the operation).
    public func with(lensProfile: LensProfileValues) -> DevelopRecipe {
        DevelopRecipe(sourceAssetID: sourceAssetID, providerConfig: providerConfig, exposure: exposure,
                      acceptedArtifacts: acceptedArtifacts, basicTone: basicTone, presence: presence, colorMixer: colorMixer, toneCurve: toneCurve, colorGrade: colorGrade,
                      postCropVignette: postCropVignette, grain: grain,
                      graphVersion: graphVersion, whiteBalance: whiteBalance, noiseReduction: noiseReduction, sharpen: sharpen,
                      detailBand: detailBand, crop: crop, perspective: perspective,
                      lensProfile: lensProfile, lensManual: lensManual, caAuto: caAuto, cameraLook: cameraLook, defringe: defringe, dehaze: dehaze)
    }

    /// The same recipe with other manual lens values (S17b; `.identity` removes the operation).
    public func with(lensManual: LensManualValues) -> DevelopRecipe {
        DevelopRecipe(sourceAssetID: sourceAssetID, providerConfig: providerConfig, exposure: exposure,
                      acceptedArtifacts: acceptedArtifacts, basicTone: basicTone, presence: presence, colorMixer: colorMixer, toneCurve: toneCurve, colorGrade: colorGrade,
                      postCropVignette: postCropVignette, grain: grain,
                      graphVersion: graphVersion, whiteBalance: whiteBalance, noiseReduction: noiseReduction, sharpen: sharpen,
                      detailBand: detailBand, crop: crop, perspective: perspective,
                      lensProfile: lensProfile, lensManual: lensManual, caAuto: caAuto, cameraLook: cameraLook, defringe: defringe, dehaze: dehaze)
    }

    /// The same recipe with other automatic CA values (S17c; `.identity` removes the operation).
    public func with(caAuto: CAAutoValues) -> DevelopRecipe {
        DevelopRecipe(sourceAssetID: sourceAssetID, providerConfig: providerConfig, exposure: exposure,
                      acceptedArtifacts: acceptedArtifacts, basicTone: basicTone, presence: presence, colorMixer: colorMixer, toneCurve: toneCurve, colorGrade: colorGrade,
                      postCropVignette: postCropVignette, grain: grain,
                      graphVersion: graphVersion, whiteBalance: whiteBalance, noiseReduction: noiseReduction, sharpen: sharpen,
                      detailBand: detailBand, crop: crop, perspective: perspective,
                      lensProfile: lensProfile, lensManual: lensManual, caAuto: caAuto, cameraLook: cameraLook, defringe: defringe, dehaze: dehaze)
    }

    /// The same recipe with another camera look (S18a; `.identity` removes the operation: Apple native).
    // Batch B1-J: S18a's copy was written before S17c's caAuto existed on its base and dropped it (every
    // recipe rebuilt from values lost Remove Chromatic Aberration); caAuto is carried like every operation.
    public func with(cameraLook: CameraLookValues) -> DevelopRecipe {
        DevelopRecipe(sourceAssetID: sourceAssetID, providerConfig: providerConfig, exposure: exposure,
                      acceptedArtifacts: acceptedArtifacts, basicTone: basicTone, presence: presence, colorMixer: colorMixer, toneCurve: toneCurve, colorGrade: colorGrade,
                      postCropVignette: postCropVignette, grain: grain,
                      graphVersion: graphVersion, whiteBalance: whiteBalance, noiseReduction: noiseReduction, sharpen: sharpen,
                      detailBand: detailBand, crop: crop, perspective: perspective,
                      lensProfile: lensProfile, lensManual: lensManual, caAuto: caAuto, cameraLook: cameraLook, defringe: defringe, dehaze: dehaze)
    }

    /// The same recipe with other Defringe values (S17d; `.identity` removes the operation).
    public func with(defringe: DefringeValues) -> DevelopRecipe {
        DevelopRecipe(sourceAssetID: sourceAssetID, providerConfig: providerConfig, exposure: exposure,
                      acceptedArtifacts: acceptedArtifacts, basicTone: basicTone, presence: presence, colorMixer: colorMixer, toneCurve: toneCurve, colorGrade: colorGrade,
                      postCropVignette: postCropVignette, grain: grain,
                      graphVersion: graphVersion, whiteBalance: whiteBalance, noiseReduction: noiseReduction, sharpen: sharpen,
                      detailBand: detailBand, crop: crop, perspective: perspective,
                      lensProfile: lensProfile, lensManual: lensManual, caAuto: caAuto, cameraLook: cameraLook, defringe: defringe, dehaze: dehaze)
    }

    /// The same recipe with another Dehaze amount (ADR-130; `.identity` removes the operation).
    public func with(dehaze: DehazeValues) -> DevelopRecipe {
        DevelopRecipe(sourceAssetID: sourceAssetID, providerConfig: providerConfig, exposure: exposure,
                      acceptedArtifacts: acceptedArtifacts, basicTone: basicTone, presence: presence, colorMixer: colorMixer, toneCurve: toneCurve, colorGrade: colorGrade,
                      postCropVignette: postCropVignette, grain: grain,
                      graphVersion: graphVersion, whiteBalance: whiteBalance, noiseReduction: noiseReduction, sharpen: sharpen,
                      detailBand: detailBand, crop: crop, perspective: perspective,
                      lensProfile: lensProfile, lensManual: lensManual, caAuto: caAuto, cameraLook: cameraLook, defringe: defringe, dehaze: dehaze)
    }

    /// The same recipe with other accepted artifacts (every operation is kept).
    public func with(acceptedArtifacts: [AcceptedArtifactReference]) -> DevelopRecipe {
        DevelopRecipe(sourceAssetID: sourceAssetID, providerConfig: providerConfig, exposure: exposure,
                      acceptedArtifacts: acceptedArtifacts, basicTone: basicTone, presence: presence, colorMixer: colorMixer, toneCurve: toneCurve, colorGrade: colorGrade, postCropVignette: postCropVignette, grain: grain,
                      graphVersion: graphVersion, whiteBalance: whiteBalance, noiseReduction: noiseReduction, sharpen: sharpen,
                      detailBand: detailBand, crop: crop, perspective: perspective,
                      lensProfile: lensProfile, lensManual: lensManual, caAuto: caAuto, cameraLook: cameraLook, defringe: defringe, dehaze: dehaze)
    }

    /// The same recipe at the graph version new revisions are written at (C-11). The operations
    /// are unchanged and every graph version orders the operations it shares with an older one
    /// the same way, so the upgrade never changes a pixel.
    public func upgradedToCurrentGraph() -> DevelopRecipe {
        guard graphVersion != Self.currentGraphVersion else { return self }
        return DevelopRecipe(sourceAssetID: sourceAssetID, providerConfig: providerConfig, exposure: exposure,
                             acceptedArtifacts: acceptedArtifacts, basicTone: basicTone, presence: presence, colorMixer: colorMixer, toneCurve: toneCurve, colorGrade: colorGrade, postCropVignette: postCropVignette, grain: grain,
                             graphVersion: Self.currentGraphVersion, whiteBalance: whiteBalance, noiseReduction: noiseReduction,
                             sharpen: sharpen, detailBand: detailBand, crop: crop, perspective: perspective,
                      lensProfile: lensProfile, lensManual: lensManual, caAuto: caAuto, cameraLook: cameraLook, defringe: defringe, dehaze: dehaze)
    }

    /// Pins the decoder when the recipe still says `providerDefault` (D4-2); an already pinned
    /// recipe keeps its pin.
    public func pinning(providerID: String, decoderVersion: String) -> DevelopRecipe {
        // A rendered source has no decoder to pin: its configuration already names the
        // provider and version, and every edit keeps it (S19d-1).
        guard providerConfig.needsDecoderPin else { return self }
        return DevelopRecipe(
            sourceAssetID: sourceAssetID,
            providerConfig: .pinned(
                kind: providerConfig.kind, providerID: providerID, decoderVersion: decoderVersion,
                builtInLensCorrection: providerConfig.builtInLensCorrection
            ),
            exposure: exposure, acceptedArtifacts: acceptedArtifacts, basicTone: basicTone, presence: presence, colorMixer: colorMixer, toneCurve: toneCurve, colorGrade: colorGrade, postCropVignette: postCropVignette, grain: grain,
            graphVersion: graphVersion, whiteBalance: whiteBalance, noiseReduction: noiseReduction, sharpen: sharpen, detailBand: detailBand, crop: crop, perspective: perspective,
            lensProfile: lensProfile, lensManual: lensManual, caAuto: caAuto, cameraLook: cameraLook, defringe: defringe, dehaze: dehaze
        )
    }

    /// The operations in the canonical order of ``GraphRegistry``; empty when every operation
    /// is at identity (identity is an exact bypass). The order is enforced here, whatever order
    /// the elements are collected in: a slice that adds an operation appends its element below
    /// and never needs to know its neighbours.
    public var operations: [RecipeOperationElement] {
        var elements: [RecipeOperationElement] = []
        if !exposure.isIdentity { elements.append(.exposure(ExposureOperationElement(exposure))) }
        if !basicTone.isIdentity { elements.append(.basicTone(BasicToneOperationElement(basicTone))) }
        if let explicit = whiteBalance.explicit { elements.append(.whiteBalance(WhiteBalanceOperationElement(explicit))) }
        // S13: stored whenever a field is not its default (recipe identity, operator sheet 0.6).
        if !noiseReduction.isRecipeIdentity { elements.append(.noiseReduction(NoiseReductionOperationElement(noiseReduction))) }
        if !sharpen.isRecipeIdentity { elements.append(.sharpen(SharpenOperationElement(sharpen))) }
        // S14: Clarity and Texture (both render-effective: recipe identity is render identity).
        if !detailBand.isRecipeIdentity { elements.append(.detailBand(DetailBandOperationElement(detailBand))) }
        // S10: present iff a stored value differs from its default (recipe identity, operator sheet 0.6).
        if !presence.isRecipeIdentity { elements.append(.presence(PresenceOperationElement(presence))) }
        if !colorMixer.isRecipeIdentity { elements.append(.colorMixer(ColorMixerOperationElement(colorMixer))) }
        // S11: present iff a stored value differs from its default (moved splits included).
        if !toneCurve.isRecipeIdentity { elements.append(.toneCurve(ToneCurveOperationElement(toneCurve))) }
        // S12: present iff a stored value differs from its default (Blending 50, everything else 0).
        if !colorGrade.isRecipeIdentity { elements.append(.colorGrade(ColorGradeOperationElement(colorGrade))) }
        // S15: the vignette is present iff a field differs from its default; grain iff it has a seed.
        if !postCropVignette.isRecipeIdentity { elements.append(.postCropVignette(VignetteOperationElement(postCropVignette))) }
        if !grain.isRecipeIdentity { elements.append(.grain(GrainOperationElement(grain))) }
        if !crop.isIdentity { elements.append(.crop(CropOperationElement(crop))) }
        if !perspective.isIdentity { elements.append(.perspective(PerspectiveOperationElement(perspective))) }
        // S17b: present iff a stored value differs from its default (recipe identity).
        if !lensProfile.isRecipeIdentity { elements.append(.lensProfile(LensProfileOperationElement(lensProfile))) }
        if !lensManual.isRecipeIdentity { elements.append(.lensManual(LensManualOperationElement(lensManual))) }
        // S17c: present when on or when an estimate is stored.
        if !caAuto.isRecipeIdentity { elements.append(.caAuto(CAAutoOperationElement(caAuto))) }
        // S18a: present iff a look is selected (absent = Apple native; no stored-but-inert state).
        if let look = cameraLook.look { elements.append(.cameraLook(CameraLookOperationElement(look))) }
        // S17d: present iff a stored value differs from its default (a moved hue window at Amount 0 included).
        if !defringe.isRecipeIdentity { elements.append(.defringe(DefringeOperationElement(defringe))) }
        // ADR-130: present iff the amount is not 0 (recipe identity is render identity).
        if !dehaze.isRecipeIdentity { elements.append(.dehaze(DehazeOperationElement(dehaze))) }
        return GraphRegistry.canonicallyOrdered(elements) { $0.kind }
    }

    /// The kinds of ``operations``, in the written order.
    public var operationKinds: [RecipeOperationKind] { operations.map(\.kind) }

    /// The operations these bytes may not carry: a kind the recipe's own graph version does
    /// not declare (for example `basicTone` in a graph-1 recipe), or a kind this build cannot
    /// render. A recipe the app builds never has one: every edit is upgraded to the current
    /// graph first, and only available operations have values. The catalog codec refuses such
    /// bytes at write; this is the same rule, readable without the codec.
    public var disallowedOperationKinds: [RecipeOperationKind] {
        operationKinds.filter { kind in
            let entry = GraphRegistry.entry(for: kind)
            return entry.firstGraphVersion > graphVersion || !entry.isAvailable
        }
    }

    enum CodingKeys: String, CodingKey {
        case acceptedArtifacts, graphVersion, maskRoots, operations, profileDependencies, providerConfig
        case schemaVersion, sourceAssetID
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        let empty: [String] = []
        try container.encode(acceptedArtifacts, forKey: .acceptedArtifacts)
        try container.encode(graphVersion, forKey: .graphVersion)
        try container.encode(empty, forKey: .maskRoots)
        try container.encode(operations, forKey: .operations)
        try container.encode(empty, forKey: .profileDependencies)
        try container.encode(providerConfig, forKey: .providerConfig)
        try container.encode(BaselineRecipe.schemaVersion, forKey: .schemaVersion)
        try container.encode(sourceAssetID, forKey: .sourceAssetID)
    }

    /// The exact bytes `RecipeEncoder` produces (sorted keys, throwing on non-finite).
    public func encoded() throws(PhotoError) -> Data {
        try RecipeEncoder.encode(self)
    }
}
