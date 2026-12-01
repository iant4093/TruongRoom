import Foundation

/// Interpolated, evaluator-ready lens terms at one shot's focal length and aperture (S17 brief
/// section 5 `resolved`). S17a computes them for display in the Lens Corrections details;
/// S17b stores them in the recipe so an old render never depends on the database again.
public struct LensResolvedDistortion: Sendable, Hashable {
    /// "poly3", "poly5" or "ptlens".
    public let model: String
    /// Raw database terms at the shot's focal length (before normalization).
    public let terms: [Double]
    public let realFocal: Double

    public init(model: String, terms: [Double], realFocal: Double) {
        self.model = model
        self.terms = terms
        self.realFocal = realFocal
    }
}

public struct LensResolvedTCA: Sendable, Hashable {
    /// "linear" or "poly3".
    public let model: String
    public let terms: [Double]

    public init(model: String, terms: [Double]) {
        self.model = model
        self.terms = terms
    }
}

public struct LensResolvedVignetting: Sendable, Hashable {
    /// "pa".
    public let model: String
    public let terms: [Double]

    public init(model: String, terms: [Double]) {
        self.model = model
        self.terms = terms
    }
}

/// Facts about how the resolved terms were obtained. Each is shown to the user.
public enum LensResolutionFlag: String, Sendable, Hashable, Codable, CaseIterable {
    /// ImageIO exposes no focus distance for CR3: far focus (1000 m) is assumed.
    case focusDistanceAssumed
    /// The shot's focal length is outside the calibrated samples: the nearest sample is used,
    /// never an extrapolation.
    case distortionOutsideCalibratedRange
    case chromaticAberrationOutsideCalibratedRange
    case vignettingOutsideCalibratedRange
    /// No vignetting sample is close enough to the shot's focal length and aperture.
    case vignettingNoNearbySample
    /// The file has no focal length, so nothing can be interpolated.
    case noFocalLength
    /// The file has no aperture, so vignetting cannot be interpolated.
    case noAperture
    /// The profile uses a model this build does not evaluate.
    case unsupportedModel
    /// Imported Adobe LCP: the image-centre convention and sub-profile selection are unverified
    /// (C17-4). S17a resolved nothing for an LCP; S17b resolves it with the convention observed on
    /// the user's own profiles (centre per axis, focal × the longer side) and keeps this flag, so
    /// every LCP correction reads "imported (convention unverified)".
    case lcpConventionUnverified
    /// S17b: the LCP records no sensor format factor, so no cross-sensor rescale was applied.
    case lcpSensorUnknown
    /// S17b: the file has no focal length; the prime's calibrated focal length was used.
    case focalFromProfile
}

public struct LensResolvedTerms: Sendable, Hashable {
    /// The shot values the terms were resolved for.
    public let focalLength: Double?
    public let fNumber: Double?
    /// Crop factor of the photo's camera (from the database camera entry).
    public let imageCrop: Double
    public let distortion: LensResolvedDistortion?
    public let chromaticAberration: LensResolvedTCA?
    public let vignetting: LensResolvedVignetting?
    public let flags: [LensResolutionFlag]

    public init(
        focalLength: Double?, fNumber: Double?, imageCrop: Double, distortion: LensResolvedDistortion?,
        chromaticAberration: LensResolvedTCA?, vignetting: LensResolvedVignetting?, flags: [LensResolutionFlag]
    ) {
        self.focalLength = focalLength
        self.fNumber = fNumber
        self.imageCrop = imageCrop
        self.distortion = distortion
        self.chromaticAberration = chromaticAberration
        self.vignetting = vignetting
        self.flags = flags
    }
}
