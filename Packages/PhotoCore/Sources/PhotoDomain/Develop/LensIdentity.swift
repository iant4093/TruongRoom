import Foundation

/// What a photo's own metadata says about the camera, lens and shot (S17a). The lens name is
/// Exif `LensModel` exactly as written. Canon's numeric LensType is never part of an identity
/// (the Yongnuo reports an EF-S macro there; document 11).
public struct LensShotIdentity: Sendable, Hashable {
    public let cameraMake: String?
    public let cameraModel: String?
    public let lensModel: String?
    /// Millimetres; nil when the file has none (a lens without electronic contacts).
    public let focalLength: Double?
    public let fNumber: Double?
    /// Metadata-declared unoriented image size.
    public let imageWidth: Int
    public let imageHeight: Int

    public init(
        cameraMake: String?, cameraModel: String?, lensModel: String?, focalLength: Double?, fNumber: Double?, imageWidth: Int,
        imageHeight: Int
    ) {
        self.cameraMake = cameraMake
        self.cameraModel = cameraModel
        self.lensModel = lensModel
        self.focalLength = focalLength
        self.fNumber = fNumber
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
    }
}

/// How a lens got its profile (the Q15b recommendation; document 11 "Lens sources after Q15
/// and Q15b").
public enum LensProfileSourceKind: String, Sendable, Hashable, Codable, CaseIterable {
    /// The bundled Lensfun database, exact identity on the camera's own mount.
    case lensfunExact
    /// The bundled Lensfun database, exact model calibrated on another mount.
    case lensfunOtherMount
    /// An Adobe LCP the user imported themselves (local only; ADR-031 item 5, ADR-054).
    case userLCP
    /// Embedded-JPEG self-calibration (a cross-check; not built in S17a).
    case selfCal
    /// The manual sliders (S17b).
    case manual
}

/// How a database lens relates to the camera's mount.
public enum LensMountRelation: String, Sendable, Hashable, Codable {
    /// The lens lists the camera's mount.
    case native
    /// The lens lists a mount the camera's mount declares compatible through an adapter.
    case adaptedViaCompat
    /// Anything else. Never matched automatically.
    case otherMount
}

/// The kind of an other-mount alias. An alias is only ever offered, never applied by itself.
public enum LensAliasKind: String, Sendable, Hashable, Codable {
    /// The maker documents one optical construction for every mount (recorded in the profile
    /// manifest with its evidence).
    case otherMountSameOptics = "otherMount-sameOptics"
    /// No evidence that the other-mount version has the same optics.
    case otherMountUnverifiedOptics = "otherMount-unverifiedOptics"
}

/// Which correction components a profile carries, with their calibrated ranges.
public struct LensComponentAvailability: Sendable, Hashable {
    public var distortion: Bool
    public var chromaticAberration: Bool
    public var vignetting: Bool
    /// Calibrated focal lengths (millimetres), lowest and highest; nil when unknown.
    public var focalRange: ClosedRange<Double>?
    /// Calibrated f-numbers of the vignetting data.
    public var apertureRange: ClosedRange<Double>?
    /// Number of calibration samples: distortion, chromatic aberration, vignetting.
    public var sampleCounts: [Int]

    public init(
        distortion: Bool, chromaticAberration: Bool, vignetting: Bool, focalRange: ClosedRange<Double>? = nil,
        apertureRange: ClosedRange<Double>? = nil, sampleCounts: [Int] = [0, 0, 0]
    ) {
        self.distortion = distortion
        self.chromaticAberration = chromaticAberration
        self.vignetting = vignetting
        self.focalRange = focalRange
        self.apertureRange = apertureRange
        self.sampleCounts = sampleCounts
    }

    public func has(_ component: LensComponent) -> Bool {
        switch component {
        case .distortion: distortion
        case .vignetting: vignetting
        case .chromaticAberration: chromaticAberration
        }
    }
}

/// One profile the matcher found for a photo.
public struct LensCandidate: Sendable, Hashable, Identifiable {
    /// Stable identity of this candidate for this camera mount; the key under which a user
    /// confirmation is remembered (for example `lensfun-bbd4332a|Sigma|Sigma 56mm …|Canon RF`).
    public let id: String
    public let sourceKind: LensProfileSourceKind
    /// The manifest source ID ("lensfun-bbd4332a") or, for an imported LCP, "userLCP".
    public let sourceID: String
    /// The pinned database commit, or the imported file's SHA-256.
    public let sourceVersion: String
    public let maker: String
    /// The profile's lens name (the database model the photo's name matched).
    public let model: String
    public let mounts: [String]
    public let mountRelation: LensMountRelation
    /// Set for every candidate that is not on the camera's own mount.
    public let aliasKind: LensAliasKind?
    /// The manifest's evidence for a same-optics alias; nil otherwise.
    public let aliasEvidence: String?
    /// The user confirmed this candidate (one time, app-wide).
    public let confirmed: Bool
    /// Crop factor of the calibration body.
    public let calibrationCrop: Double
    /// Image crop ÷ calibration crop ≥ 0.96 (a calibration made on a larger sensor covers a
    /// smaller one, not the reverse).
    public let cropUsable: Bool
    public let components: LensComponentAvailability
    /// Plain-language caveats ("vignetting approximate: calibrated at crop 1.534").
    public let caveats: [String]
    /// For an imported profile calibrated on another body: what differs.
    public let bodyMismatch: String?

    public init(
        id: String, sourceKind: LensProfileSourceKind, sourceID: String, sourceVersion: String, maker: String, model: String,
        mounts: [String], mountRelation: LensMountRelation, aliasKind: LensAliasKind?, aliasEvidence: String?, confirmed: Bool,
        calibrationCrop: Double, cropUsable: Bool, components: LensComponentAvailability, caveats: [String] = [],
        bodyMismatch: String? = nil
    ) {
        self.id = id
        self.sourceKind = sourceKind
        self.sourceID = sourceID
        self.sourceVersion = sourceVersion
        self.maker = maker
        self.model = model
        self.mounts = mounts
        self.mountRelation = mountRelation
        self.aliasKind = aliasKind
        self.aliasEvidence = aliasEvidence
        self.confirmed = confirmed
        self.calibrationCrop = calibrationCrop
        self.cropUsable = cropUsable
        self.components = components
        self.caveats = caveats
        self.bodyMismatch = bodyMismatch
    }

    /// May be used without asking: an exact identity on the camera's own mount (or an imported
    /// profile for exactly this body) whose calibration covers the sensor.
    public var isAutomatic: Bool {
        mountRelation == .native && aliasKind == nil && bodyMismatch == nil && cropUsable
    }
}

public enum LensUnidentifiedReason: String, Sendable, Hashable, Codable {
    /// The file has no lens name (a manual lens without contacts).
    case noLensModel
    /// The file has no camera make or model.
    case noCameraData
    case cameraNotInDatabase
    /// More than one database camera has this make and model.
    case cameraAmbiguous
}

/// The result of exact-identity matching. There is no near-name or cross-mount automatic match.
public enum LensMatchOutcome: Sendable, Hashable {
    case unidentified(LensUnidentifiedReason)
    /// Exactly one automatic candidate.
    case exact(LensCandidate)
    /// More than one automatic or confirmed candidate: the user chooses (S17b).
    case ambiguous([LensCandidate])
    /// Only adapted, other-mount or other-body candidates, none confirmed: offered, labeled,
    /// never applied by themselves.
    case candidatesNeedConfirmation([LensCandidate])
    /// Exactly one candidate the user confirmed.
    case confirmed(LensCandidate)
    case noEntry

    /// The profile that is (or would be) used, when exactly one qualifies.
    public var selected: LensCandidate? {
        switch self {
        case .exact(let candidate), .confirmed(let candidate): candidate
        default: nil
        }
    }

    public var candidates: [LensCandidate] {
        switch self {
        case .exact(let candidate), .confirmed(let candidate): [candidate]
        case .ambiguous(let list), .candidatesNeedConfirmation(let list): list
        case .unidentified, .noEntry: []
        }
    }

    /// A short machine name for ledgers and tests.
    public var ledgerName: String {
        switch self {
        case .unidentified(let reason): "unidentified:\(reason.rawValue)"
        case .exact: "exact"
        case .ambiguous: "ambiguous"
        case .candidatesNeedConfirmation: "candidatesNeedConfirmation"
        case .confirmed: "confirmed"
        case .noEntry: "noEntry"
        }
    }
}
