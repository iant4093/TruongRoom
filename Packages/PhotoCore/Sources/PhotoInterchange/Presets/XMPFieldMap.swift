import PhotoDomain
import PhotoParsers

/// How one field-table row maps onto a native operation (S22 brief section 6; document 32 "field
/// mapping manifest"). The table row (PhotoParsers) holds the external facts; this map adds the
/// native side: the operator card, the recipe operation ID and algorithm version, the parameter,
/// and the slice that brings the operator.
///
/// The operation IDs are the recipe operation IDs of graph v3 (INT-3: `crop` and `perspective`
/// replace S22a's placeholders); operators that do not exist in this build (`autoTone`,
/// `whiteBalanceRGB`) keep the IDs their sheets propose
/// and fail the capability check. A row is *supported* only when (a) its operation and version
/// are in the build's ``DevelopCapabilitySet``, (b) ``PresetApplyPlan`` has a converter for it and
/// (c) the value converts (value rules in ``PresetCompatibility``). Every other mapped row is
/// *deferred* with its slice named, or *unsupported* with its reason; nothing is silently dropped.
/// The native parameter is the operator sheet's name (it equals the public CSV's column);
/// ``PresetApplyPlan`` maps each row to the ``PresetFieldTable`` path it sets (`colorMixer`
/// `hue[0]` is `colorMixer.hue.red`).
///
/// `unverifiedMapping`: the row's semantics evidence is unverified, or its units are only
/// proposed (ADR-049.5 forbids the Lightroom reference runs that would settle them). Such a field
/// is reported with the "unverified mapping" label when it is applied, never guessed silently.
public struct XMPFieldMapEntry: Sendable, Hashable {
    public let rowID: String
    /// The operator card (documents 29 and the operator sheets): `OP-EXPOSURE-1`.
    public let card: String
    /// The recipe operation ID.
    public let operation: String
    /// The native parameter (`-` where the sheet names none yet).
    public let parameter: String
    public let version: Int
    /// The slice that implements the operator (`S04`, `S09` …).
    public let slice: String
    public let unverifiedMapping: Bool

    public init(rowID: String, card: String, operation: String, parameter: String, version: Int, slice: String, unverifiedMapping: Bool) {
        self.rowID = rowID
        self.card = card
        self.operation = operation
        self.parameter = parameter
        self.version = version
        self.slice = slice
        self.unverifiedMapping = unverifiedMapping
    }
}

public enum XMPFieldMap {
    /// Changes whenever a mapping or a converter changes (part of the capability hash).
    /// crs-map/3 (batch B1-H): the lens profile switch, amounts, manual lens controls and Remove
    /// Chromatic Aberration are mapped and encoded.
    /// crs-map/4 (batch B1-J): S17d's six Defringe rows FT-186…191 are mapped and encoded
    /// (structural, unverified units; OP-DEFRINGE-1 is a candidate until E-DF).
    /// crs-map/6 (ADR-099.2a, from E-LRP batch 1): a turned crop is Lightroom's corners (H4) and the
    /// Transform rows import as `perspective` version 2. Numbered after B2-M3's /5 so that it differs
    /// from every value any batch line has used.
    /// crs-map/7 (E-LRP batch 2, F3/F4): with the photo's orientation known (a sidecar or catalog import), a crop
    /// is Lightroom's corners in the unrotated sensor frame (H5) and the Transform fields are taken from that frame
    /// into the displayed one (PerspectiveXMPMapping.displayed); presets without a photo are unchanged.
    /// crs-map/8 (ADR-103): Lightroom's grain rows (FT-148…150) import as `grain` version 4 (OP-GRAIN-4, E-FX card 3)
    /// with the fixed seed, as every new grain operation.
    /// crs-map/10 (ADR-115 area review EF finding 5): the manual Transform rows FT-192…FT-198 lose their inert rule, so
    /// an explicit 0 (Scale 100) is applied like any other value instead of being skipped (document 32: zero is never a
    /// reset without a field rule). The rows live in the field table, whose version differs on each batch line; the
    /// recompute is carried by this map version, numbered after the B2 line's /9 so it differs from every value used.
    /// crs-map/11 (ADR-131): `AutoLateralCA` (FT-177) maps to `caAuto` version 2 (OP-CA-AUTO-1 v2), so this build's
    /// capability set (caAuto 2) converts it; a preset switch creates a v2 operation, and a photo's recorded v1 operation
    /// keeps its version (the switch only).
    /// crs-map/12 (ADR-130): `crs:Dehaze` (FT-046) maps to `dehaze` version 1 (OP-DEHAZE-5, card 5's H-c/N-b, approximate —
    /// not matching Lightroom) and is applied and encoded; it was refused while Dehaze was BLOCKED. Numbered after every
    /// value any line has used (/11, ADR-131).
    /// crs-map/13 (ADR-140; numbered after main's crs-map/11 for ADR-131 and the Dehaze line's /12, renumbered at merge if
    /// that order changes): with ``ToneProcessV3/isEnabled`` the post-crop vignette rows (FT-141…146) import as
    /// `postCropVignette` version 2 (VG-1) and the tone curve rows (FT-071…082) as `toneCurve` version 2 (V5-PC point
    /// curves); while the switch is off the map is unchanged (crs-map/12, version 1), so the capability hash changes
    /// exactly once, with the switch.
    /// crs-map/14 (ADR-144): with ``ProcessBump2/isEnabled`` the Basic tone rows (FT-038…042, one operation) import as
    /// `basicTone` version 2 (OP-TONE-BASIC-2, T10 Whites/Blacks), Vibrance and Saturation (FT-047/048) as `presence`
    /// version 2 (OP-PRESENCE-2, vibrance v2) and the grain rows (FT-148…150) as `grain` version 5 (OP-GRAIN-5, G12);
    /// while that switch is off the map is unchanged (crs-map/13, or /12 with ``ToneProcessV3`` off too), so the capability
    /// hash changes exactly once, with the switch.
    public static var version: String {
        if ProcessBump2.isEnabled { return "crs-map/14" }
        return ToneProcessV3.isEnabled ? "crs-map/13" : "crs-map/12"
    }
    /// ADR-140: the operator card of the vignette and curve rows at the versions they import as.
    static var vignetteCard: String { VignetteValues.algorithmVersion == 2 ? "OP-VIGNETTE-PC-2" : "OP-VIGNETTE-PC-1" }
    static var pointCurveCard: String { ToneCurveValues.algorithmVersion == 2 ? "OP-CURVE-2" : "OP-CURVE-1" }
    /// ADR-144: the operator card of the Basic tone, presence and grain rows at the versions they import as.
    static var basicToneCard: String { BasicToneValues.algorithmVersion == 2 ? "OP-TONE-BASIC-2" : "OP-TONE-BASIC-1" }
    static var presenceCard: String { PresenceValues.algorithmVersion == 2 ? "OP-PRESENCE-2" : "OP-PRESENCE-1" }
    static var grainCard: String { GrainValues.algorithmVersion == 5 ? "OP-GRAIN-5" : "OP-GRAIN-4" }

    /// The rows, built once at the shipped state (a `static let`: a task-local switch override does not rebuild them).
    public static let entries: [XMPFieldMapEntry] = makeEntries()

    /// The rows in the current state of the switches (ADR-144: tests build the switched-on rows with it; product code
    /// reads ``entries``).
    static func makeEntries() -> [XMPFieldMapEntry] {
        whiteBalanceAndToneEntries + colorEntries + detailAndGeometryEntries
    }

    private static let index: [String: XMPFieldMapEntry] = Dictionary(uniqueKeysWithValues: entries.map { ($0.rowID, $0) })

    public static func entry(rowID: String) -> XMPFieldMapEntry? {
        index[rowID]
    }

    private static func entry(
        _ rowID: String, _ card: String, _ operation: String, _ parameter: String, _ version: Int, _ slice: String, unverified: Bool
    ) -> XMPFieldMapEntry {
        XMPFieldMapEntry(
            rowID: rowID, card: card, operation: operation, parameter: parameter, version: version, slice: slice,
            unverifiedMapping: unverified
        )
    }

    /// White balance, exposure, Basic tone, presence and curves (one line per row; compare with the public CSV).
    private static var whiteBalanceAndToneEntries: [XMPFieldMapEntry] { [
        entry("FT-029", "OP-WB-1", "whiteBalance", "mode", 1, "S08", unverified: false),
        entry("FT-030", "OP-WB-1", "whiteBalance", "temperature", 1, "S08", unverified: false),
        entry("FT-031", "OP-WB-1", "whiteBalance", "tint", 1, "S08", unverified: false),
        // No slice brings OP-WB-RGB-1 (a backlog item, orchestrator decision 2026-10-11): the slice column is the
        // table's; the reason shown for these rows names no slice (``PresetCompatibility``).
        entry("FT-032", "OP-WB-RGB-1", "whiteBalanceRGB", "temperature", 1, "S19", unverified: true),
        entry("FT-033", "OP-WB-RGB-1", "whiteBalanceRGB", "tint", 1, "S19", unverified: true),
        entry("FT-037", "OP-EXPOSURE-1", "exposure", "ev", 1, "S04", unverified: false),
        entry("FT-038", basicToneCard, "basicTone", "contrast", BasicToneValues.algorithmVersion, "S09", unverified: false),
        entry("FT-039", basicToneCard, "basicTone", "highlights", BasicToneValues.algorithmVersion, "S09", unverified: false),
        entry("FT-040", basicToneCard, "basicTone", "shadows", BasicToneValues.algorithmVersion, "S09", unverified: false),
        entry("FT-041", basicToneCard, "basicTone", "whites", BasicToneValues.algorithmVersion, "S09", unverified: false),
        entry("FT-042", basicToneCard, "basicTone", "blacks", BasicToneValues.algorithmVersion, "S09", unverified: false),
        entry("FT-043", "OP-AUTO-1", "autoTone", "-", 1, "S09", unverified: true),
        entry("FT-044", "OP-DETAIL-BAND-1", "detailBand", "texture", 1, "S14", unverified: false),
        entry("FT-045", "OP-DETAIL-BAND-1", "detailBand", "clarity", 1, "S14", unverified: false),
        // ADR-130: card 5's H-c/N-b (`dehaze` v1), approximate — not matching Lightroom (the note travels with the
        // applied field, ``DehazeStatus/importedNote``); the number itself is Lightroom's.
        entry("FT-046", "OP-DEHAZE-5", "dehaze", "amount", 1, "S14", unverified: false),
        entry("FT-047", presenceCard, "presence", "vibrance", PresenceValues.algorithmVersion, "S10", unverified: false),
        entry("FT-048", presenceCard, "presence", "saturation", PresenceValues.algorithmVersion, "S10", unverified: false),
        entry("FT-071", pointCurveCard, "toneCurve", "label", ToneCurveValues.algorithmVersion, "S11", unverified: false),
        entry("FT-072", pointCurveCard, "toneCurve", "master", ToneCurveValues.algorithmVersion, "S11", unverified: false),
        entry("FT-073", pointCurveCard, "toneCurve", "red", ToneCurveValues.algorithmVersion, "S11", unverified: false),
        entry("FT-074", pointCurveCard, "toneCurve", "green", ToneCurveValues.algorithmVersion, "S11", unverified: false),
        entry("FT-075", pointCurveCard, "toneCurve", "blue", ToneCurveValues.algorithmVersion, "S11", unverified: false),
        entry("FT-076", "OP-CURVE-PARAM-1", "toneCurve", "parametric.shadows", ToneCurveValues.algorithmVersion, "S11", unverified: false),
        entry("FT-077", "OP-CURVE-PARAM-1", "toneCurve", "parametric.darks", ToneCurveValues.algorithmVersion, "S11", unverified: false),
        entry("FT-078", "OP-CURVE-PARAM-1", "toneCurve", "parametric.lights", ToneCurveValues.algorithmVersion, "S11", unverified: false),
        entry("FT-079", "OP-CURVE-PARAM-1", "toneCurve", "parametric.highlights", ToneCurveValues.algorithmVersion, "S11", unverified: false),
        entry("FT-080", "OP-CURVE-PARAM-1", "toneCurve", "parametric.splits[0]", ToneCurveValues.algorithmVersion, "S11", unverified: false),
        entry("FT-081", "OP-CURVE-PARAM-1", "toneCurve", "parametric.splits[1]", ToneCurveValues.algorithmVersion, "S11", unverified: false),
        entry("FT-082", "OP-CURVE-PARAM-1", "toneCurve", "parametric.splits[2]", ToneCurveValues.algorithmVersion, "S11", unverified: false),
    ] }

    /// Color mixer, B&W mixer, split toning and color grading.
    private static let colorEntries: [XMPFieldMapEntry] = [
        entry("FT-083", "OP-HSL-1", "colorMixer", "hue[0]", 1, "S10", unverified: false),
        entry("FT-084", "OP-HSL-1", "colorMixer", "hue[1]", 1, "S10", unverified: false),
        entry("FT-085", "OP-HSL-1", "colorMixer", "hue[2]", 1, "S10", unverified: false),
        entry("FT-086", "OP-HSL-1", "colorMixer", "hue[3]", 1, "S10", unverified: false),
        entry("FT-087", "OP-HSL-1", "colorMixer", "hue[4]", 1, "S10", unverified: false),
        entry("FT-088", "OP-HSL-1", "colorMixer", "hue[5]", 1, "S10", unverified: false),
        entry("FT-089", "OP-HSL-1", "colorMixer", "hue[6]", 1, "S10", unverified: false),
        entry("FT-090", "OP-HSL-1", "colorMixer", "hue[7]", 1, "S10", unverified: false),
        entry("FT-091", "OP-HSL-1", "colorMixer", "saturation[0]", 1, "S10", unverified: false),
        entry("FT-092", "OP-HSL-1", "colorMixer", "saturation[1]", 1, "S10", unverified: false),
        entry("FT-093", "OP-HSL-1", "colorMixer", "saturation[2]", 1, "S10", unverified: false),
        entry("FT-094", "OP-HSL-1", "colorMixer", "saturation[3]", 1, "S10", unverified: false),
        entry("FT-095", "OP-HSL-1", "colorMixer", "saturation[4]", 1, "S10", unverified: false),
        entry("FT-096", "OP-HSL-1", "colorMixer", "saturation[5]", 1, "S10", unverified: false),
        entry("FT-097", "OP-HSL-1", "colorMixer", "saturation[6]", 1, "S10", unverified: false),
        entry("FT-098", "OP-HSL-1", "colorMixer", "saturation[7]", 1, "S10", unverified: false),
        entry("FT-099", "OP-HSL-1", "colorMixer", "luminance[0]", 1, "S10", unverified: false),
        entry("FT-100", "OP-HSL-1", "colorMixer", "luminance[1]", 1, "S10", unverified: false),
        entry("FT-101", "OP-HSL-1", "colorMixer", "luminance[2]", 1, "S10", unverified: false),
        entry("FT-102", "OP-HSL-1", "colorMixer", "luminance[3]", 1, "S10", unverified: false),
        entry("FT-103", "OP-HSL-1", "colorMixer", "luminance[4]", 1, "S10", unverified: false),
        entry("FT-104", "OP-HSL-1", "colorMixer", "luminance[5]", 1, "S10", unverified: false),
        entry("FT-105", "OP-HSL-1", "colorMixer", "luminance[6]", 1, "S10", unverified: false),
        entry("FT-106", "OP-HSL-1", "colorMixer", "luminance[7]", 1, "S10", unverified: false),
        entry("FT-107", "OP-HSL-1", "colorMixer", "gray[0]", 1, "S10", unverified: false),
        entry("FT-108", "OP-HSL-1", "colorMixer", "gray[1]", 1, "S10", unverified: false),
        entry("FT-109", "OP-HSL-1", "colorMixer", "gray[2]", 1, "S10", unverified: false),
        entry("FT-110", "OP-HSL-1", "colorMixer", "gray[3]", 1, "S10", unverified: false),
        entry("FT-111", "OP-HSL-1", "colorMixer", "gray[4]", 1, "S10", unverified: false),
        entry("FT-112", "OP-HSL-1", "colorMixer", "gray[5]", 1, "S10", unverified: false),
        entry("FT-113", "OP-HSL-1", "colorMixer", "gray[6]", 1, "S10", unverified: false),
        entry("FT-114", "OP-HSL-1", "colorMixer", "gray[7]", 1, "S10", unverified: false),
        entry("FT-115", "OP-HSL-1", "colorMixer", "mode", 1, "S10", unverified: false),
        entry("FT-116", "OP-HSL-1", "colorMixer", "mode", 1, "S10", unverified: false),
        entry("FT-117", "OP-GRADE-1", "colorGrade", "shadows.hue", 1, "S12", unverified: false),
        entry("FT-118", "OP-GRADE-1", "colorGrade", "shadows.sat", 1, "S12", unverified: false),
        entry("FT-119", "OP-GRADE-1", "colorGrade", "highlights.hue", 1, "S12", unverified: false),
        entry("FT-120", "OP-GRADE-1", "colorGrade", "highlights.sat", 1, "S12", unverified: false),
        entry("FT-121", "OP-GRADE-1", "colorGrade", "balance", 1, "S12", unverified: true),
        entry("FT-122", "OP-GRADE-1", "colorGrade", "midtones.hue", 1, "S12", unverified: false),
        entry("FT-123", "OP-GRADE-1", "colorGrade", "midtones.sat", 1, "S12", unverified: false),
        entry("FT-124", "OP-GRADE-1", "colorGrade", "midtones.lum", 1, "S12", unverified: false),
        entry("FT-125", "OP-GRADE-1", "colorGrade", "shadows.lum", 1, "S12", unverified: false),
        entry("FT-126", "OP-GRADE-1", "colorGrade", "highlights.lum", 1, "S12", unverified: false),
        entry("FT-127", "OP-GRADE-1", "colorGrade", "global.hue", 1, "S12", unverified: false),
        entry("FT-128", "OP-GRADE-1", "colorGrade", "global.sat", 1, "S12", unverified: false),
        entry("FT-129", "OP-GRADE-1", "colorGrade", "global.lum", 1, "S12", unverified: false),
        entry("FT-130", "OP-GRADE-1", "colorGrade", "blending", 1, "S12", unverified: false),
    ]

    /// Detail, effects, crop and lens corrections.
    private static var detailAndGeometryEntries: [XMPFieldMapEntry] { [
        entry("FT-131", "OP-SHARPEN-BASELINE-1", "sharpen", "amount", 1, "S13", unverified: true),
        entry("FT-132", "OP-SHARPEN-BASELINE-1", "sharpen", "radiusTenths", 1, "S13", unverified: true),
        entry("FT-133", "OP-SHARPEN-BASELINE-1", "sharpen", "detail", 1, "S13", unverified: true),
        entry("FT-134", "OP-SHARPEN-BASELINE-1", "sharpen", "masking", 1, "S13", unverified: true),
        entry("FT-135", "OP-NR-CONV-1", "noiseReduction", "luminance", 1, "S13", unverified: true),
        entry("FT-136", "OP-NR-CONV-1", "noiseReduction", "luminanceDetail", 1, "S13", unverified: true),
        entry("FT-137", "OP-NR-CONV-1", "noiseReduction", "luminanceContrast", 1, "S13", unverified: true),
        entry("FT-138", "OP-NR-CONV-1", "noiseReduction", "color", 1, "S13", unverified: true),
        entry("FT-139", "OP-NR-CONV-1", "noiseReduction", "colorDetail", 1, "S13", unverified: true),
        entry("FT-140", "OP-NR-CONV-1", "noiseReduction", "colorSmoothness", 1, "S13", unverified: true),
        entry("FT-141", vignetteCard, "postCropVignette", "amount", VignetteValues.algorithmVersion, "S15", unverified: false),
        entry("FT-142", vignetteCard, "postCropVignette", "midpoint", VignetteValues.algorithmVersion, "S15", unverified: true),
        entry("FT-143", vignetteCard, "postCropVignette", "feather", VignetteValues.algorithmVersion, "S15", unverified: true),
        entry("FT-144", vignetteCard, "postCropVignette", "roundness", VignetteValues.algorithmVersion, "S15", unverified: true),
        entry("FT-145", vignetteCard, "postCropVignette", "highlights", VignetteValues.algorithmVersion, "S15", unverified: true),
        entry("FT-146", vignetteCard, "postCropVignette", "style", VignetteValues.algorithmVersion, "S15", unverified: true),
        entry("FT-148", grainCard, "grain", "amount", GrainValues.algorithmVersion, "S15", unverified: false),
        entry("FT-149", grainCard, "grain", "size", GrainValues.algorithmVersion, "S15", unverified: false),
        entry("FT-150", grainCard, "grain", "roughness", GrainValues.algorithmVersion, "S15", unverified: false),
        entry("FT-152", "OP-CROP-GEOM-1", "crop", "hasCrop", 1, "S16", unverified: true),
        entry("FT-153", "OP-CROP-GEOM-1", "crop", "top", 1, "S16", unverified: true),
        entry("FT-154", "OP-CROP-GEOM-1", "crop", "left", 1, "S16", unverified: true),
        entry("FT-155", "OP-CROP-GEOM-1", "crop", "bottom", 1, "S16", unverified: true),
        entry("FT-156", "OP-CROP-GEOM-1", "crop", "right", 1, "S16", unverified: true),
        entry("FT-157", "OP-CROP-GEOM-1", "crop", "angle", 1, "S16", unverified: true),
        entry("FT-159", "OP-CROP-GEOM-1", "crop", "constrain", 1, "S16", unverified: true),
        entry("FT-165", "OP-LENS-1", "lensProfile", "enable", 1, "S17b", unverified: true),
        entry("FT-166", "OP-LENS-1", "lensProfile", "selection.mode", 1, "S17b", unverified: true),
        entry("FT-171", "OP-LENS-1", "lensProfile", "scales.distortion", 1, "S17b", unverified: true),
        entry("FT-172", "OP-LENS-1", "lensProfile", "scales.vignetting", 1, "S17b", unverified: true),
        entry("FT-173", "OP-LENS-1", "lensProfile", "scales.tca", 1, "S17b", unverified: true),
        entry("FT-174", "OP-LENS-1", "lensManual", "distortion", 1, "S17b", unverified: true),
        entry("FT-175", "OP-LENS-1", "lensManual", "vignetting.amount", 1, "S17b", unverified: true),
        entry("FT-176", "OP-LENS-1", "lensManual", "vignetting.midpoint", 1, "S17b", unverified: true),
        entry("FT-177", "OP-CA-AUTO-1", "caAuto", "enabled", 2, "S17c", unverified: true),
        entry("FT-192", "OP-PERSPECTIVE-2", "perspective", "vertical", 2, "S16b", unverified: true),
        entry("FT-193", "OP-PERSPECTIVE-2", "perspective", "horizontal", 2, "S16b", unverified: true),
        entry("FT-194", "OP-PERSPECTIVE-2", "perspective", "rotate", 2, "S16b", unverified: true),
        entry("FT-195", "OP-PERSPECTIVE-2", "perspective", "scale", 2, "S16b", unverified: true),
        entry("FT-196", "OP-PERSPECTIVE-2", "perspective", "aspect", 2, "S16b", unverified: true),
        entry("FT-197", "OP-PERSPECTIVE-2", "perspective", "x", 2, "S16b", unverified: true),
        entry("FT-198", "OP-PERSPECTIVE-2", "perspective", "y", 2, "S16b", unverified: true),
        // S17d: Defringe (a candidate operator until E-DF; structural, unverified units).
        entry("FT-186", "OP-DEFRINGE-1", "defringe", "purpleAmount", 1, "S17d", unverified: true),
        entry("FT-187", "OP-DEFRINGE-1", "defringe", "purpleHueLo", 1, "S17d", unverified: true),
        entry("FT-188", "OP-DEFRINGE-1", "defringe", "purpleHueHi", 1, "S17d", unverified: true),
        entry("FT-189", "OP-DEFRINGE-1", "defringe", "greenAmount", 1, "S17d", unverified: true),
        entry("FT-190", "OP-DEFRINGE-1", "defringe", "greenHueLo", 1, "S17d", unverified: true),
        entry("FT-191", "OP-DEFRINGE-1", "defringe", "greenHueHi", 1, "S17d", unverified: true),
    ] }
}
