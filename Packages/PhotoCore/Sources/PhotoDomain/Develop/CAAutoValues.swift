import Foundation

// S17c: OP-CA-AUTO-1 v1, "Remove Chromatic Aberration" (S17 brief section 6; document 29
// OP-CA-AUTO-1 with C17-8's ρ definition). Values, the recipe encoding, the one-TCA-source rule
// (S17 brief sections 6–7: never a double correction) and the Float64 channel map the geometry
// node's hook 5 mirrors in float32.
//
// **Model** (S17 brief section 6): the red and blue sample positions are radial scales of the green
// position x_G (a source position after distortion) about the image centre M of the oriented
// full-resolution source S:
//
//     x_c = M + (x_G − M)(1 + c1_c + c3_c ρ²),   ρ = |x_G − M| / h,   h = hypot(W, H) / 2,
//
// so the radial misregistration of channel c at radius ρ is δ_c(ρ) = h ρ (c1_c + c3_c ρ²) source px.
// The estimate is made on the uncorrected provider surface (``AutoCAEstimator``), so it measures
// the CA that is actually in the photo; it is written to `resolved` and rendered only from there.
//
// **Encoding** (brief section 5): `{"id":"caAuto","params":{"enabled":true,"resolved":{"c1B":…,
// "c1R":…,"c3B":…,"c3R":…,"status":"estimated"}},"version":1}`. Deviations recorded in the phase-1
// report: `resolved` is null while the estimate is pending (enabled, not yet estimated); a status
// other than `estimated` carries no numbers; a third status `rejected:residual` names a fit whose
// residual RMS failed the acceptance rule (the brief names only `skipped:lowEdges` and
// `rejected:bounds`; a residual failure is neither).
//
// **OP-CA-AUTO-1 v2 (ADR-131 item 3; E-CA-3 candidate Cv(Av+G1)).** The model gains a per-channel
// translation t_c (oriented full-resolution source px, x right, y down):
//
//     x_c = x_G + (x_G − M)(c1_c + c3_c ρ²) + t_c,
//
// estimated by ``AutoCAEstimator`` (content-gated 12 × 8 grid tiles, a 2-D shift per tile, a Huber fit
// of c1, c3, tx, ty per channel, each channel accepted on its own, a content-tile quadrant guard).
// Encoding: `caAuto` op version 2, an estimated result carries exactly
// `{c1B, c1R, c3B, c3R, status, txB, txR, tyB, tyR}`; skipped and rejected results are `{status}` as
// in v1. **Process versions (ADR-100.1):** a recipe that recorded version 1 keeps it, decodes with zero
// translation and renders as before (a pending v1 operation is estimated with the frozen v1 estimator,
// ``AutoCAEstimatorV1``) until Update to Current Process; only the edit that creates the operation
// records version 2. A resolution carries the version of the estimator that made it, and a pending
// operation is only ever filled with a resolution of its own version.

/// Why an estimate is, or is not, applied (`caAuto.params.resolved.status`).
public enum CAAutoStatus: String, Sendable, Hashable, Codable, CaseIterable {
    /// Accepted: ≥ 12 confident tiles, residual RMS ≤ 0.3 px and |c1|, |c3| within the bounds (*tune*).
    case estimated
    /// Too few confident tiles (a photo with few strong radial edges, or an already corrected one).
    case skippedLowEdges = "skipped:lowEdges"
    /// The fit left the coefficient bounds (|c1|, |c3| ≤ 0.002, *tune*).
    case rejectedBounds = "rejected:bounds"
    /// The fit's residual RMS exceeded 0.3 px (*tune*).
    case rejectedResidual = "rejected:residual"

    /// The panel's words: "auto-estimated", "skipped: too few strong edges", …
    public var displayText: String {
        switch self {
        case .estimated: "auto-estimated"
        case .skippedLowEdges: "skipped: too few strong edges"
        case .rejectedBounds: "rejected: the estimate is outside the bounds"
        case .rejectedResidual: "rejected: the estimate does not fit the edges"
        }
    }
}

/// `caAuto.params.resolved`: the estimate as the render reads it. Numbers exist only for
/// `estimated`; every other status renders nothing.
public struct CAAutoResolution: Sendable, Hashable {
    public let status: CAAutoStatus
    public let c1R: Double
    public let c3R: Double
    public let c1B: Double
    public let c3B: Double
    /// v2: the red and blue translations t_c (oriented full-resolution source px; 0 in a v1 result).
    public let txR: Double
    public let tyR: Double
    public let txB: Double
    public let tyB: Double
    /// The `caAuto` operation version whose estimator made this result (1 or 2). It fixes the
    /// encoding (a v1 result has no translation keys) and which pending operation it may fill.
    public let version: Int

    /// The **storage** bound of a coefficient (a format limit, wider than the acceptance bound
    /// ``AutoCABounds/coefficient``, so a later retune of the acceptance bound never makes an old
    /// recipe unreadable).
    public static let storageBound = 0.01
    /// v2: the storage bound of a translation component (source px; the acceptance bound is
    /// ``AutoCABounds/translation``, 1 px, on the length).
    public static let translationStorageBound = 4.0

    public init(status: CAAutoStatus, c1R: Double = 0, c3R: Double = 0, c1B: Double = 0, c3B: Double = 0, txR: Double = 0, tyR: Double = 0,
                txB: Double = 0, tyB: Double = 0, version: Int = CAAutoValues.algorithmVersion) throws(PhotoError) {
        guard CAAutoValues.renderableVersions.contains(version) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "caAuto version \(version) is not rendered by this build")
        }
        let numbers = [c1R, c3R, c1B, c3B]
        guard numbers.allSatisfy({ $0.isFinite && abs($0) <= Self.storageBound }) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "caAuto coefficients must be finite and within ±\(Self.storageBound)")
        }
        let translations = [txR, tyR, txB, tyB]
        guard translations.allSatisfy({ $0.isFinite && abs($0) <= Self.translationStorageBound }) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "caAuto translations must be finite and within ±\(Self.translationStorageBound) px")
        }
        if version == CAAutoValues.legacyVersion, translations.contains(where: { $0 != 0 }) {
            throw PhotoError(.invalidInput, safeDiagnostic: "a caAuto version 1 result has no translation")
        }
        if status != .estimated, (numbers + translations).contains(where: { $0 != 0 }) {
            throw PhotoError(.invalidInput, safeDiagnostic: "only an estimated caAuto result carries coefficients")
        }
        self.status = status
        self.c1R = c1R
        self.c3R = c3R
        self.c1B = c1B
        self.c3B = c3B
        self.txR = txR
        self.tyR = tyR
        self.txB = txB
        self.tyB = tyB
        self.version = version
    }

    /// A result without numbers (skipped or rejected) of the estimator `version`.
    public static func notApplied(_ status: CAAutoStatus, version: Int = CAAutoValues.algorithmVersion) -> CAAutoResolution {
        CAAutoResolution(uncheckedStatus: status == .estimated ? .skippedLowEdges : status,
                         version: CAAutoValues.renderableVersions.contains(version) ? version : CAAutoValues.algorithmVersion)
    }

    private init(uncheckedStatus status: CAAutoStatus, version: Int) {
        self.status = status
        c1R = 0
        c3R = 0
        c1B = 0
        c3B = 0
        txR = 0
        tyR = 0
        txB = 0
        tyB = 0
        self.version = version
    }

    /// Renders a correction: estimated with a coefficient or (v2) a translation that is not 0.
    public var rendersCorrection: Bool {
        status == .estimated && (c1R != 0 || c3R != 0 || c1B != 0 || c3B != 0 || txR != 0 || tyR != 0 || txB != 0 || tyB != 0)
    }

    /// v2: whether the result carries a translation that is not 0.
    public var hasTranslation: Bool { txR != 0 || tyR != 0 || txB != 0 || tyB != 0 }

    /// δ_c(ρ) in source pixels for a half-diagonal `h` (the radial misregistration the model removes).
    public func radialShift(red: Bool, rho: Double, halfDiagonal h: Double) -> Double {
        red ? h * rho * (c1R + c3R * rho * rho) : h * rho * (c1B + c3B * rho * rho)
    }
}

/// OP-CA-AUTO-1 `caAuto` v1: "Remove Chromatic Aberration" and the photo's own estimate.
///
/// - **Recipe identity:** off with no stored estimate (no operation is written).
/// - **Pending:** on with no estimate yet. The render then uses the estimate the renderer finds for
///   this source (a pure function of the source, the pinned decoder, the OS RAW identity and this
///   version; brief section 6 "Determinism and storage"); the next commit of the photo stores it.
/// - **Render identity:** off, or the status is not `estimated`, or every coefficient is 0.
public struct CAAutoValues: Sendable, Hashable {
    public static let operationID = "caAuto"
    /// The version new operations record (ADR-131 item 3): 2, the gated 2-D estimator with translation.
    public static let algorithmVersion = 2
    /// S17c's OP-CA-AUTO-1 v1, kept for the recipes that recorded it (ADR-100.1).
    public static let legacyVersion = 1
    /// The versions this build decodes and renders.
    public static let renderableVersions: Set<Int> = [1, 2]

    public let enabled: Bool
    public let resolved: CAAutoResolution?
    /// The operation version (1 or 2). A stored result's own version wins; values without an
    /// operation (off, nothing stored) always carry ``algorithmVersion``.
    public let version: Int

    /// `version` is used only while `resolved` is nil (a pending operation); default ``algorithmVersion``.
    public init(enabled: Bool, resolved: CAAutoResolution? = nil, version: Int? = nil) {
        self.enabled = enabled
        self.resolved = resolved
        if !enabled && resolved == nil {
            self.version = Self.algorithmVersion
        } else if let resolved {
            precondition(version == nil || version == resolved.version, "a caAuto operation and its result have one version")
            self.version = resolved.version
        } else {
            let requested = version ?? Self.algorithmVersion
            self.version = Self.renderableVersions.contains(requested) ? requested : Self.algorithmVersion
        }
    }

    public static let identity = CAAutoValues(enabled: false, resolved: nil)

    /// What lens defaults write for a new photo (U-12, ADR-073: Lightroom's AutoLateralCA was 1 on
    /// 450 of 450 of the user's photos, EXP-008): on, estimate pending.
    public static let defaultForNewPhotos = CAAutoValues(enabled: true, resolved: nil)

    public var isRecipeIdentity: Bool { self == .identity }

    /// On, with no estimate stored yet.
    public var needsEstimate: Bool { enabled && resolved == nil }

    /// On and estimated with a non-zero correction: the geometry node removes lateral CA.
    public var rendersCorrection: Bool { enabled && (resolved?.rendersCorrection ?? false) }

    public var isRenderIdentity: Bool { !rendersCorrection }

    /// The switch changed; the photo's own estimate and the operation's version are kept (it
    /// describes the photo, not the switch). Switching on from no operation creates one at
    /// ``algorithmVersion``.
    public func with(enabled: Bool) -> CAAutoValues {
        CAAutoValues(enabled: enabled, resolved: resolved, version: resolved == nil ? version : nil)
    }

    /// The photo's estimate stored (the operation takes the result's version; callers store only a
    /// result of the operation's own version, ``filling(_:)``).
    public func with(resolved: CAAutoResolution?) -> CAAutoValues {
        CAAutoValues(enabled: enabled, resolved: resolved, version: resolved == nil ? version : nil)
    }

    /// For the render: a pending value with the renderer's estimate for this source filled in
    /// (anything else is returned unchanged; a stored estimate always wins). An estimate of another
    /// version than the operation's is never used (ADR-100.1: versions never cross).
    public func filling(_ estimate: CAAutoResolution?) -> CAAutoValues {
        guard needsEstimate, let estimate, estimate.version == version else { return self }
        return CAAutoValues(enabled: true, resolved: estimate)
    }

    /// ADR-100.1 with ADR-131: an operation recorded at an older version (Update to Current Process).
    public var needsProcessUpdate: Bool { !isRecipeIdentity && version != Self.algorithmVersion }

    /// Update to Current Process: the switch kept, the old estimate dropped, so the photo is estimated
    /// again with the current estimator (pending when on; no operation when off). Values at the
    /// current version are returned unchanged.
    public var atCurrentProcess: CAAutoValues {
        guard needsProcessUpdate else { return self }
        return CAAutoValues(enabled: enabled, resolved: nil, version: Self.algorithmVersion)
    }
}

/// The acceptance bounds of an estimate (*tune*; E-CA decides). |c1|, |c3| ≤ 0.002 is at most
/// 16.7 px of radial shift at the R7 corner (h = 4182 px).
public enum AutoCABounds {
    public static let coefficient = 0.002
    /// v2 (E-CA-3, *tune*): the largest accepted translation length |t_c| (source px).
    public static let translation = 1.0
}

// MARK: - One lateral-CA source per photo

/// Which correction removes lateral chromatic aberration in the geometry node: **exactly one**
/// source per photo, so lateral CA is never corrected twice (S17 brief sections 6 and 7).
///
/// The rule, in order:
/// 1. a **qualified** profile TCA that renders (enabled, resolved, amount > 0) is the source;
/// 2. else, when Remove Chromatic Aberration is on, the photo's own estimate (only when it is
///    `estimated`; pending, skipped or rejected removes nothing, and the panel says why). The
///    profile's unqualified TCA is **not** used then;
/// 3. else an unqualified profile TCA that renders (Remove Chromatic Aberration off, profile
///    corrections on);
/// 4. else none.
///
/// The estimate is always made on the provider surface **before** the geometry node, which holds
/// no TruongRoom TCA correction, so it measures the photo's own misregistration and the two
/// sources can never stack. A decoder that corrected CA itself (Tier B) leaves a residual of about
/// 0, which is skipped (C17-3).
///
/// **Qualification is not in the recipe.** No profile component is qualified in this build (no Q02
/// rows: ADR-054 item 5), so rule 1 never fires and `profileTCAQualified` is false at every call
/// site. Before a manifest row can make it true, the qualification must be pinned in the recipe
/// (so a manifest update cannot change an old render): recorded as a phase-1 question.
public enum LateralCASource: Sendable, Hashable {
    case none
    case profile
    case auto(CAAutoResolution)

    public static func resolve(profile: LensProfileValues, caAuto: CAAutoValues, profileTCAQualified: Bool = false) -> LateralCASource {
        let profileTCA = profile.renders(.chromaticAberration)
        if profileTCA, profileTCAQualified { return .profile }
        if caAuto.enabled {
            if let resolved = caAuto.resolved, resolved.rendersCorrection { return .auto(resolved) }
            return .none
        }
        return profileTCA ? .profile : .none
    }

    public var isNone: Bool { self == .none }
}

// MARK: - The Float64 channel map

/// OP-CA-AUTO-1's map on the oriented full-resolution source S (continuous pixel coordinates,
/// centres at +0.5): `x_c = M + (x_G − M)(1 + c1 + c3 ρ²) + t_c`, `ρ² = |x_G − M|² / h²`
/// (t_c = 0 for a v1 result).
public struct AutoLateralCAModel: Sendable, Hashable {
    public let center: GeometryPoint
    public let halfDiagonal: Double
    public let c1R: Double
    public let c3R: Double
    public let c1B: Double
    public let c3B: Double
    /// v2: the channel translations (source px, y down).
    public let txR: Double
    public let tyR: Double
    public let txB: Double
    public let tyB: Double

    public init(_ resolution: CAAutoResolution, sourceWidth: Int, sourceHeight: Int) {
        let w = Double(max(1, sourceWidth)), h = Double(max(1, sourceHeight))
        center = GeometryPoint(x: w / 2, y: h / 2)
        halfDiagonal = (w * w + h * h).squareRoot() / 2
        c1R = resolution.c1R
        c3R = resolution.c3R
        c1B = resolution.c1B
        c3B = resolution.c3B
        txR = resolution.txR
        tyR = resolution.tyR
        txB = resolution.txB
        tyB = resolution.tyB
    }

    /// `1 / h²` (the kernel's uniform).
    public var inverseHalfDiagonalSquared: Double { 1 / (halfDiagonal * halfDiagonal) }

    /// Whether the model has a translation (the kernel then adds it; a v1 model runs v1's statements).
    public var hasTranslation: Bool { txR != 0 || tyR != 0 || txB != 0 || tyB != 0 }

    public func channelPoints(green: GeometryPoint) -> (red: GeometryPoint, green: GeometryPoint, blue: GeometryPoint) {
        let dx = green.x - center.x, dy = green.y - center.y
        let rho2 = (dx * dx + dy * dy) * inverseHalfDiagonalSquared
        let fr = c1R + c3R * rho2, fb = c1B + c3B * rho2
        guard hasTranslation else {
            return (
                GeometryPoint(x: green.x + dx * fr, y: green.y + dy * fr), green,
                GeometryPoint(x: green.x + dx * fb, y: green.y + dy * fb)
            )
        }
        return (
            GeometryPoint(x: green.x + (dx * fr + txR), y: green.y + (dy * fr + tyR)), green,
            GeometryPoint(x: green.x + (dx * fb + txB), y: green.y + (dy * fb + tyB))
        )
    }
}

// MARK: - Encoder element

/// `{"id":"caAuto","params":{"enabled":…,"resolved":…},"version":1}` (sorted keys, through ``RecipeEncoder``).
public struct CAAutoOperationElement: Sendable, Hashable, Encodable {
    public let values: CAAutoValues

    public init(_ values: CAAutoValues) {
        self.values = values
    }

    enum CodingKeys: String, CodingKey {
        case id, params, version
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(CAAutoValues.operationID, forKey: .id)
        try container.encode(CAAutoParameters(values), forKey: .params)
        // ADR-100.1: the operation's own version (a v1 recipe re-encodes as v1, byte for byte).
        try container.encode(values.version, forKey: .version)
    }
}

/// The `params` object of `caAuto` v1 (also the settings-row and intent payload form).
public struct CAAutoParameters: Sendable, Hashable, Encodable {
    public let values: CAAutoValues

    public init(_ values: CAAutoValues) {
        self.values = values
    }

    enum CodingKeys: String, CodingKey {
        case enabled, resolved
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(values.enabled, forKey: .enabled)
        try container.encode(values.resolved.map(CAAutoResolutionEncoding.init), forKey: .resolved)
    }
}

/// `{"c1B":…,"c1R":…,"c3B":…,"c3R":…,"status":"estimated"}` (v1),
/// `{"c1B":…,"c1R":…,"c3B":…,"c3R":…,"status":"estimated","txB":…,"txR":…,"tyB":…,"tyR":…}` (v2), or
/// `{"status":"skipped:lowEdges"}` (both versions).
public struct CAAutoResolutionEncoding: Sendable, Hashable, Encodable {
    public let resolution: CAAutoResolution

    public init(_ resolution: CAAutoResolution) {
        self.resolution = resolution
    }

    enum CodingKeys: String, CodingKey {
        case c1B, c1R, c3B, c3R, status, txB, txR, tyB, tyR
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if resolution.status == .estimated {
            try container.encode(resolution.c1B, forKey: .c1B)
            try container.encode(resolution.c1R, forKey: .c1R)
            try container.encode(resolution.c3B, forKey: .c3B)
            try container.encode(resolution.c3R, forKey: .c3R)
            if resolution.version >= 2 {
                try container.encode(resolution.txB, forKey: .txB)
                try container.encode(resolution.txR, forKey: .txR)
                try container.encode(resolution.tyB, forKey: .tyB)
                try container.encode(resolution.tyR, forKey: .tyR)
            }
        }
        try container.encode(resolution.status.rawValue, forKey: .status)
    }
}

// MARK: - Status for the panel

/// What the Lens Corrections panel's chromatic-aberration row says (S17 brief section 7:
/// "CA: auto-estimated (profile CA available, unqualified)").
public enum AutoCARowState: Sendable, Hashable {
    /// Remove Chromatic Aberration is off.
    case off
    /// On; the estimate is being computed (or waits for Develop to open the photo).
    case estimating
    /// On; the estimate is applied (or was skipped / rejected, with the reason).
    case resolved(CAAutoResolution)

    public static func of(_ values: CAAutoValues, runtimeEstimate: CAAutoResolution?) -> AutoCARowState {
        guard values.enabled else { return .off }
        if let resolved = values.resolved ?? runtimeEstimate { return .resolved(resolved) }
        return .estimating
    }

    /// `off`, `estimating`, `estimated`, `skipped:lowEdges`, … (accessibility value and ledgers).
    public var token: String {
        switch self {
        case .off: "off"
        case .estimating: "estimating"
        case .resolved(let resolution): resolution.status.rawValue
        }
    }
}

// MARK: - One estimate as the renderer reports it

/// E-CA's two arms (S17 brief section 6; C17-8). Which one the settled render and export use is
/// ``AutoCAConstants/selectedArm`` (PhotoImaging), switched by E-CA, never per photo.
public enum AutoCAArm: String, Sendable, Hashable, Codable, CaseIterable {
    /// (A) the ≤ 2048 px analysis image of the fit surface.
    case fitScale
    /// (B) full-resolution 192² tiles decoded as regions: v1, 48 tiles on rings ρ ∈ {0.45, 0.65, 0.85};
    /// v2 (ADR-131), the 12 × 8 grid without the tiles whose centre is nearer than ρ 0.3. The name is
    /// kept (it is part of every estimate's cache key).
    case ringTiles

    /// The arm the settled view and export use. **Provisional** (E-CA not run): arm B, the
    /// full-resolution ring tiles, because ADR-063 puts fidelity first and arm A loses a factor of
    /// about 3.4 in shift resolution on an R7 frame (C17-8). E-CA takes the cheaper arm that passes
    /// and switches this one value.
    public static let selected: AutoCAArm = .ringTiles
}

/// One estimate of one source (renderer output; the recipe stores only ``resolution``).
public struct AutoCAEstimate: Sendable, Hashable {
    public let resolution: CAAutoResolution
    public let arm: AutoCAArm
    /// Confident tiles per channel (red, blue) and the fits' residual RMS in source pixels.
    public let confidentTiles: [Int]
    public let residualRMS: [Double]
    /// Wall time of the whole estimate (decode of the tiles plus the fit), for E-CA.
    public let milliseconds: Double

    public init(resolution: CAAutoResolution, arm: AutoCAArm, confidentTiles: [Int], residualRMS: [Double], milliseconds: Double) {
        self.resolution = resolution
        self.arm = arm
        self.confidentTiles = confidentTiles
        self.residualRMS = residualRMS
        self.milliseconds = milliseconds
    }
}

// MARK: - The chromatic-aberration row of the status report

/// S17c: the Lens Corrections report with its chromatic-aberration component describing the photo's
/// **one** lateral-CA source (S17 brief sections 6–7). With Remove Chromatic Aberration off the
/// profile's status stays as built (S17b). With it on, the row reports the automatic estimate:
/// "applied by TruongRoom · estimated · unqualified", "not applied: estimating…", "… skipped" or
/// "… rejected". The profile's own TCA is then never applied (not qualified in this build), and
/// `profileAvailable` still says whether the profile has CA data ("profile CA available").
///
/// Auto CA is allowed whatever the decoder does (C17-3: it measures the residual, so it cannot
/// correct twice); only a photo that cannot be rendered at all, or is not inspected yet, keeps the
/// decoder gate's state.
public enum AutoCAStatusOverlay {
    public static func apply(
        to report: LensCorrectionReport, caAuto: CAAutoValues, runtimeEstimate: CAAutoResolution?
    ) -> LensCorrectionReport {
        guard caAuto.enabled, let index = report.components.firstIndex(where: { $0.component == .chromaticAberration }) else { return report }
        let current = report.components[index]
        if case .notApplied(let reason) = current.state, reason == .sourceNotRendered || reason == .awaitingInspection { return report }
        var components = report.components
        components[index] = status(caAuto: caAuto, runtimeEstimate: runtimeEstimate, profileAvailable: current.profileAvailable)
        return LensCorrectionReport(
            shot: report.shot, database: report.database, cameraMount: report.cameraMount, cameraCrop: report.cameraCrop, outcome: report.outcome,
            components: components, resolved: report.resolved, hasQualificationEvidence: report.hasQualificationEvidence
        )
    }

    /// The row of an enabled `caAuto`.
    public static func status(caAuto: CAAutoValues, runtimeEstimate: CAAutoResolution?, profileAvailable: Bool) -> LensComponentStatus {
        let labels: [LensQualificationLabel] = [.estimated, .unqualified]
        switch AutoCARowState.of(caAuto, runtimeEstimate: runtimeEstimate) {
        case .off:
            return LensComponentStatus(component: .chromaticAberration, state: .notApplied(.disabledInRecipe), profileAvailable: profileAvailable,
                                       labels: [])
        case .estimating:
            return LensComponentStatus(component: .chromaticAberration, state: .notApplied(.autoCAEstimating), profileAvailable: profileAvailable,
                                       labels: labels)
        case .resolved(let resolution):
            let state: LensComponentState = switch resolution.status {
            case .estimated: .appliedByTruongRoom
            case .skippedLowEdges: .notApplied(.autoCASkipped)
            case .rejectedBounds, .rejectedResidual: .notApplied(.autoCARejected)
            }
            return LensComponentStatus(component: .chromaticAberration, state: state, profileAvailable: profileAvailable, labels: labels)
        }
    }
}
