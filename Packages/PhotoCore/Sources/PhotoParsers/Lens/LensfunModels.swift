/// Value types of the Lensfun XML database as this project reads it (S17a; documents 11 and 29
/// OP-LENS-1). The database is CC BY-SA 3.0 data; no Lensfun (LGPL-3.0) code is used.
///
/// Format provenance (Lensfun commit bbd4332a9ec566fd9aa548c9e0d8ced238c56261): the manual
/// pages `el_mount`, `el_camera`, `el_lens` and `elem_calibration` (docs/manual-main.txt), with
/// behaviour cross-checked by reading the reference reader (study only).

/// A name with its optional `lang` attribute (the entry without `lang` is the primary one).
public struct LensfunLocalizedName: Sendable, Hashable {
    public let lang: String?
    public let value: String

    public init(lang: String?, value: String) {
        self.lang = lang
        self.value = value
    }
}

public struct LensfunMount: Sendable, Hashable {
    public var names: [LensfunLocalizedName] = []
    /// Mounts whose lenses fit this mount through an adapter the database declares (`<compat>`).
    public var compatibleMounts: [String] = []

    public init() {}

    public var primaryName: String { names.first { $0.lang == nil }?.value ?? names.first?.value ?? "" }
}

public struct LensfunCamera: Sendable, Hashable {
    public var makers: [LensfunLocalizedName] = []
    public var models: [LensfunLocalizedName] = []
    public var variants: [LensfunLocalizedName] = []
    public var mount = ""
    public var cropFactor = 1.0

    public init() {}

    public var primaryMaker: String { makers.first { $0.lang == nil }?.value ?? makers.first?.value ?? "" }
    public var primaryModel: String { models.first { $0.lang == nil }?.value ?? models.first?.value ?? "" }
}

public enum LensfunLensType: String, Sendable, Hashable, CaseIterable {
    case rectilinear, fisheye, panoramic, equirectangular, orthographic, stereographic, equisolid
    case fisheyeThoby = "fisheye_thoby"
}

public enum LensfunDistortionModel: String, Sendable, Hashable, CaseIterable {
    case none, poly3, poly5, ptlens, acm
}

public enum LensfunTCAModel: String, Sendable, Hashable, CaseIterable {
    case none, linear, poly3, acm
}

public enum LensfunVignettingModel: String, Sendable, Hashable, CaseIterable {
    case none, pa, acm
}

/// One `<distortion>` sample.
public struct LensfunDistortion: Sendable, Hashable {
    public var model = LensfunDistortionModel.none
    /// Nominal focal length of the sample, in millimetres.
    public var focal = 0.0
    /// The real focal length: the `real-focal` attribute when given, else derived from the
    /// model (ptlens: focal·(1 − a − b − c); poly3: focal·(1 − k1); otherwise the nominal focal).
    public var realFocal = 0.0
    public var realFocalMeasured = false
    /// Five terms: poly3 `k1`; poly5 `k1, k2`; ptlens `a, b, c`; acm `k1…k5`. Unused terms are 0.
    public var terms: [Double] = [0, 0, 0, 0, 0]

    public init() {}
}

/// One `<tca>` sample.
public struct LensfunTCA: Sendable, Hashable {
    public var model = LensfunTCAModel.none
    public var focal = 0.0
    /// Twelve terms. linear: `kr, kb`. poly3: `vr, vb, cr, cb, br, bb`. acm: `alpha0, beta0,
    /// alpha1, beta1, … alpha5, beta5`. The first two default to 1, the rest to 0.
    public var terms: [Double] = [1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]

    public init() {}
}

/// One `<vignetting>` sample.
public struct LensfunVignetting: Sendable, Hashable {
    public var model = LensfunVignettingModel.none
    public var focal = 0.0
    /// f-number.
    public var aperture = 0.0
    /// Focus distance in metres.
    public var distance = 0.0
    /// pa: `k1, k2, k3`; acm: `alpha1, alpha2, alpha3`.
    public var terms: [Double] = [0, 0, 0]

    public init() {}
}

public struct LensfunLens: Sendable, Hashable {
    public var makers: [LensfunLocalizedName] = []
    public var models: [LensfunLocalizedName] = []
    public var mounts: [String] = []
    public var type = LensfunLensType.rectilinear
    public var minFocal = 0.0
    public var maxFocal = 0.0
    public var minAperture = 0.0
    public var maxAperture = 0.0
    /// Crop factor of the camera the calibration shots were made with (default 1).
    public var cropFactor = 1.0
    /// Long side ÷ short side of that camera (default 1.5).
    public var aspectRatio = 1.5
    /// Optical-axis offset; the smaller image dimension spans 2.
    public var centerX = 0.0
    public var centerY = 0.0
    public var distortion: [LensfunDistortion] = []
    public var tca: [LensfunTCA] = []
    public var vignetting: [LensfunVignetting] = []
    /// Name of the database file the entry came from, and its position among that file's lenses.
    public var sourceFile = ""
    public var ordinal = 0

    public init() {}

    public var primaryMaker: String { makers.first { $0.lang == nil }?.value ?? makers.first?.value ?? "" }
    public var primaryModel: String { models.first { $0.lang == nil }?.value ?? models.first?.value ?? "" }
}

/// One parsed database file. A file is all or nothing: any error rejects the whole file.
public struct LensfunFile: Sendable, Hashable {
    public var version = 0
    public var mounts: [LensfunMount] = []
    public var cameras: [LensfunCamera] = []
    public var lenses: [LensfunLens] = []

    public init() {}
}

public struct LensfunLimits: Sendable, Hashable {
    /// The largest pinned file is 780 KB with depth 4; the caps are far above it.
    public var xml = BoundedXMLLimits(
        maximumBytes: 8 << 20, maximumDepth: 16, maximumElements: 100_000, maximumTextBytes: 4 << 20,
        maximumAttributesPerElement: 32, maximumAttributeValueBytes: 4096, maximumNameBytes: 128
    )
    public var maximumStringBytes = 512
    public var maximumMountsPerFile = 2000
    public var maximumCamerasPerFile = 20_000
    public var maximumLensesPerFile = 20_000
    public var maximumNamesPerEntry = 64
    public var maximumCalibrationEntriesPerLens = 4096
    /// For a multi-file database (checked by the loader, not by the per-file reader).
    public var maximumFiles = 256

    public init() {}

    public static let standard = LensfunLimits()
}
