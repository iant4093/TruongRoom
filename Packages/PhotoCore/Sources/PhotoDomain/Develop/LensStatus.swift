import Foundation

/// The three optical correction components (document 11; S17 brief section 7).
public enum LensComponent: String, Sendable, Hashable, Codable, CaseIterable {
    case distortion
    case vignetting
    case chromaticAberration

    /// The panel order: distortion, vignetting, chromatic aberration.
    public static let displayOrder: [LensComponent] = [.distortion, .vignetting, .chromaticAberration]

    public var displayName: String {
        switch self {
        case .distortion: "Distortion"
        case .vignetting: "Vignetting"
        case .chromaticAberration: "Chromatic aberration"
        }
    }
}

/// Why TruongRoom does not correct a component.
public enum LensNotAppliedReason: String, Sendable, Hashable, Codable, CaseIterable {
    /// A profile is ready, but this build shows status only: applying corrections is S17b.
    case applicationNotBuilt
    /// The matched profile has no data for this component (the 17-40 has no lateral CA data).
    case componentNotInProfile
    case noProfile
    /// Only other-mount or other-body candidates exist and none is confirmed.
    case needsConfirmation
    /// Several profiles qualify; the user has to choose.
    case ambiguous
    case lensUnidentified
    case databaseUnavailable
    /// The calibration was made on a smaller sensor than the photo's (crop gate).
    case calibrationDoesNotCoverSensor
    /// The profile uses a model this build does not evaluate.
    case unsupportedModel
    /// The RAW has not been inspected yet, so the decoder's own correction state is unknown.
    case awaitingInspection
    /// The photo is not rendered at all (original offline, missing, changed or undecodable).
    case sourceNotRendered
    /// S17b: Enable Profile Corrections is off for this photo.
    case disabledInRecipe
    /// S17b: the component's amount is 0.
    case amountZero
    /// S17b: a profile matches, but this photo carries no lens correction (it was in the catalog
    /// before lens support, ADR-054 item 4): Apply Lens Defaults adds it.
    case notInRecipe
    /// S17b: a profile is assigned but nothing could be resolved (no focal length, no aperture,
    /// an unsupported model): the flags say which.
    case notResolved
    /// S17c: Remove Chromatic Aberration is on and the photo's estimate is being made.
    case autoCAEstimating
    /// S17c: the estimate was skipped (too few strong radial edges): nothing is corrected.
    case autoCASkipped
    /// S17c: the estimate was rejected (outside the bounds, or it does not fit): nothing is corrected.
    case autoCARejected
}

/// Who corrects one component. Exactly one of these holds; a component the decoder applied,
/// or whose decoder state is unknown, is never corrected a second time.
public enum LensComponentState: Sendable, Hashable {
    case appliedByDecoder
    case appliedByTruongRoom
    case notApplied(LensNotAppliedReason)
    /// No evidence either way (for example a non-RAW file): never corrected by TruongRoom.
    case unknown

    public var ledgerName: String {
        switch self {
        case .appliedByDecoder: "appliedByDecoder"
        case .appliedByTruongRoom: "appliedByTruongRoom"
        case .notApplied(let reason): "notApplied:\(reason.rawValue)"
        case .unknown: "unknown"
        }
    }
}

/// Labels shown next to a component. "qualified" needs a Q02 evidence row in the profile
/// manifest; without one every profile component is "unqualified" (ADR-054 item 5).
public enum LensQualificationLabel: String, Sendable, Hashable, Codable, CaseIterable {
    case qualified
    case unqualified
    case disputed
    case outsideCalibratedRange
    case importedAdobeLCP
    case otherMount
    case userAssigned
    case estimated

    public var displayName: String {
        switch self {
        case .qualified: "qualified"
        case .unqualified: "unqualified"
        case .disputed: "disputed"
        case .outsideCalibratedRange: "outside calibrated range"
        // ADR-142 item 2: "Adobe (imported by you)".
        case .importedAdobeLCP: "Adobe (imported by you)"
        case .otherMount: "other mount"
        case .userAssigned: "user-assigned"
        case .estimated: "estimated"
        }
    }
}

public struct LensComponentStatus: Sendable, Hashable {
    public let component: LensComponent
    public let state: LensComponentState
    /// Whether the selected profile carries data for this component.
    public let profileAvailable: Bool
    public let labels: [LensQualificationLabel]
    /// The dispute text from the profile manifest, when this component is disputed.
    public let dispute: String?

    public init(component: LensComponent, state: LensComponentState, profileAvailable: Bool, labels: [LensQualificationLabel], dispute: String? = nil) {
        self.component = component
        self.state = state
        self.profileAvailable = profileAvailable
        self.labels = labels
        self.dispute = dispute
    }
}

/// The bundled lens database as this launch found it.
public enum LensDatabaseStatus: Sendable, Hashable {
    case loading
    /// Loaded and verified against the manifest hashes.
    case available(sourceID: String, version: String, license: String, fileCount: Int, lensCount: Int, cameraCount: Int)
    /// Missing, changed or unreadable: shown as unavailable; no correction is guessed.
    case unavailable(PhotoErrorCode, reason: String)

    public var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }
}

/// Everything the Lens Corrections panel shows for one photo (S17a: status only).
public struct LensCorrectionReport: Sendable, Hashable {
    public let shot: LensShotIdentity
    public let database: LensDatabaseStatus
    /// Mount and crop factor of the photo's camera from the database; nil when unidentified.
    public let cameraMount: String?
    public let cameraCrop: Double?
    public let outcome: LensMatchOutcome
    /// Distortion, vignetting, chromatic aberration, in that order.
    public let components: [LensComponentStatus]
    /// Interpolated terms of the selected profile, when one is selected and resolvable.
    public let resolved: LensResolvedTerms?
    /// True when the profile manifest holds a Q02 evidence row for any component of the
    /// selected lens (none exists while the captures are NOT RUN).
    public let hasQualificationEvidence: Bool
    /// ADR-142 item 9: short notes for the panel, e.g. an imported Adobe profile that was passed over because it has no
    /// usable model for this photo (empty otherwise).
    public let notes: [String]

    public init(
        shot: LensShotIdentity, database: LensDatabaseStatus, cameraMount: String?, cameraCrop: Double?, outcome: LensMatchOutcome,
        components: [LensComponentStatus], resolved: LensResolvedTerms?, hasQualificationEvidence: Bool, notes: [String] = []
    ) {
        self.notes = notes
        self.shot = shot
        self.database = database
        self.cameraMount = cameraMount
        self.cameraCrop = cameraCrop
        self.outcome = outcome
        self.components = components
        self.resolved = resolved
        self.hasQualificationEvidence = hasQualificationEvidence
    }

    public func status(_ component: LensComponent) -> LensComponentStatus? {
        components.first { $0.component == component }
    }
}
