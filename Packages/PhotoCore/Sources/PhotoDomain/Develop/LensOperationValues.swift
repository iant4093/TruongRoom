import Foundation

// S17b: the two lens recipe operations (S17 brief section 5; graph v3 rows `lensProfile` and
// `lensManual`, both at the vignetting stage with their distortion and lateral-CA parts in the one
// geometry resample).
//
// **Pinning.** A profile correction is rendered only from `resolved`: the interpolated,
// evaluator-ready terms at the photo's own focal length, aperture and orientation. The lens
// database, an imported LCP or another Mac can therefore never change an old render (document 11
// "pin profile versions", document 26 item 18). Changing the lens, a rule, the manual aperture or
// running "Update Lens Corrections" writes a new `resolved` in a new revision.
//
// Encoding deviations from the brief's proposed JSON (recorded in the phase-1 report):
// `center` and `realFocal` sit on `resolved` (they normalize every component, not only
// distortion); `resolved.orientation` records the sensor → frame S relation the terms were resolved
// for; `profile.calibAspect` and `profile.name` are added (the Hugin rescale needs the calibration
// aspect; the panel shows the name). Every number is finite; every list is bounded.

/// Where a lens profile comes from (`lensProfile.params.profile.source`).
public enum LensProfileSourceID: String, Sendable, Hashable, Codable, CaseIterable {
    /// The bundled, pinned Lensfun database (CC BY-SA 3.0).
    case lensfun
    /// An Adobe LCP the user imported themselves (local only; ADR-031 item 5, ADR-054 item 4).
    case userLCP
    /// The project's own calibration (Q02; none exists while the captures are NOT RUN, ADR-054 item 5).
    case projectCalibration
}

/// How the photo's lens was chosen (`selection.mode`; the panel's Setup menu).
public enum LensSelectionMode: String, Sendable, Hashable, Codable, CaseIterable {
    /// An exact native match found by the matcher (or the user's confirmed candidate).
    case auto
    /// An app-wide lens rule assigned it ("R7 + no lens data → Viltrox 75mm").
    case rule
    /// The user assigned it in Assign Lens….
    case manual

    public var displayName: String {
        switch self {
        case .auto: "Auto"
        case .rule: "Rule"
        case .manual: "Manual"
        }
    }
}

/// Where a shot value came from (`shot.focalSource`, `shot.apertureSource`).
public enum LensValueSource: String, Sendable, Hashable, Codable, CaseIterable {
    case exif
    case manual
    case rule
    case none
}

/// The profile a photo uses (provenance; the render reads only ``LensProfileResolution``).
public struct LensProfileReference: Sendable, Hashable {
    /// Calibration sensor aspect (long ÷ short side; Lensfun `<aspect-ratio>`, default 1.5).
    public let calibAspect: Double
    /// Calibration crop factor.
    public let calibCrop: Double
    /// The candidate key: `maker|model` (Lensfun), `userLCP|<sha256 prefix>` (imported).
    public let key: String
    public let mountRelation: LensMountRelation
    /// The display name ("Sigma 17-40mm F1.8 DC | Art 025").
    public let name: String
    public let source: LensProfileSourceID
    /// The Lensfun commit, or the imported file's SHA-256 (lowercase hexadecimal).
    public let sourceVersion: String

    public init(
        calibAspect: Double, calibCrop: Double, key: String, mountRelation: LensMountRelation, name: String, source: LensProfileSourceID,
        sourceVersion: String
    ) throws(PhotoError) {
        guard calibAspect.isFinite, calibAspect >= LensValueLimits.aspectRange.lowerBound, calibAspect <= LensValueLimits.aspectRange.upperBound else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the calibration aspect is outside \(LensValueLimits.aspectRange)")
        }
        guard calibCrop.isFinite, LensValueLimits.cropRange.contains(calibCrop) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the calibration crop factor is outside \(LensValueLimits.cropRange)")
        }
        for (text, name) in [(key, "key"), (name, "name"), (sourceVersion, "sourceVersion")] {
            guard !text.isEmpty, text.utf8.count <= LensValueLimits.maximumTextBytes, !text.unicodeScalars.contains(where: { $0.value < 0x20 }) else {
                throw PhotoError(.invalidInput, safeDiagnostic: "the lens profile \(name) is empty, too long or has control characters")
            }
        }
        self.calibAspect = calibAspect
        self.calibCrop = calibCrop
        self.key = key
        self.mountRelation = mountRelation
        self.name = name
        self.source = source
        self.sourceVersion = sourceVersion
    }
}

/// One Adobe camera model ("acm"; Adobe Camera Model technical report, LCP `stCamera` models):
/// the focal length per axis in units of the longer image side, the image centre per axis
/// (fractions of the width and height: the convention observed on the user's own LCPs, C17-4),
/// and the polynomial terms (geometry and chromatic: k1, k2, k3, k4, k5; vignette: α1, α2, α3).
public struct LensACMModel: Sendable, Hashable {
    public let focalX: Double
    public let focalY: Double
    public let centerX: Double
    public let centerY: Double
    public let terms: [Double]

    public init(focalX: Double, focalY: Double, centerX: Double, centerY: Double, terms: [Double], termCount: Int) throws(PhotoError) {
        guard [focalX, focalY].allSatisfy({ $0.isFinite && LensValueLimits.acmFocalRange.contains($0) }) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "an LCP focal length is outside \(LensValueLimits.acmFocalRange)")
        }
        guard [centerX, centerY].allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 1 }) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "an LCP image centre is outside 0…1")
        }
        try LensValueLimits.checkTerms(terms, count: termCount)
        self.focalX = focalX
        self.focalY = focalY
        self.centerX = centerX
        self.centerY = centerY
        self.terms = terms
    }
}

/// A lateral-CA channel model of an LCP: the ACM polynomial relative to green and its scale.
public struct LensACMChromatic: Sendable, Hashable {
    public let model: LensACMModel
    public let scale: Double

    public init(model: LensACMModel, scale: Double) throws(PhotoError) {
        guard scale.isFinite, LensValueLimits.chromaticScaleRange.contains(scale) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "an LCP chromatic scale factor is outside \(LensValueLimits.chromaticScaleRange)")
        }
        self.model = model
        self.scale = scale
    }
}

/// Resolved distortion terms (`resolved.distortion`). Lensfun terms are the **raw database terms
/// at the shot's focal length**; the evaluator rescales them at render (``LensOpticalMap``).
public enum LensDistortionTerms: Sendable, Hashable {
    case poly3(k1: Double)
    case poly5(k1: Double, k2: Double)
    case ptlens(a: Double, b: Double, c: Double)
    case acm(LensACMModel)

    public var modelName: String {
        switch self {
        case .poly3: "poly3"
        case .poly5: "poly5"
        case .ptlens: "ptlens"
        case .acm: "acm"
        }
    }
}

/// Resolved lateral chromatic aberration terms (`resolved.tca`): Lensfun `linear` [kr, kb],
/// `poly3` [vr, vb, cr, cb, br, bb] (raw database order), or an LCP's two chromatic models.
public enum LensTCATerms: Sendable, Hashable {
    case linear(red: Double, blue: Double)
    case poly3([Double])
    case acm(red: LensACMChromatic, blue: LensACMChromatic)

    public var modelName: String {
        switch self {
        case .linear: "linear"
        case .poly3: "poly3"
        case .acm: "acm"
        }
    }
}

/// Resolved vignetting terms (`resolved.vignetting`): Lensfun `pa` [k1, k2, k3] or an LCP vignette model.
public enum LensVignettingTerms: Sendable, Hashable {
    case pa(k1: Double, k2: Double, k3: Double)
    case acm(LensACMModel)

    public var modelName: String {
        switch self {
        case .pa: "pa"
        case .acm: "acm"
        }
    }
}

/// `lensProfile.params.resolved`: everything the render reads.
public struct LensProfileResolution: Sendable, Hashable {
    /// Lensfun `<center>` offset (sensor frame, units of half the shorter side); [0, 0] for LCPs.
    public let centerX: Double
    public let centerY: Double
    public let distortion: LensDistortionTerms?
    public let tca: LensTCATerms?
    public let vignetting: LensVignettingTerms?
    /// Facts about the resolution, sorted and unique (shown in the details).
    public let flags: [LensResolutionFlag]
    /// The photo camera's crop factor (database camera entry).
    public let imageCrop: Double
    /// The sensor → frame S relation the terms were resolved for (the photo's EXIF orientation).
    public let orientation: ExifOrientation
    /// The real focal length the Lensfun normalization uses (the shot's focal length for LCPs).
    public let realFocal: Double

    public init(
        centerX: Double = 0, centerY: Double = 0, distortion: LensDistortionTerms?, tca: LensTCATerms?, vignetting: LensVignettingTerms?,
        flags: [LensResolutionFlag], imageCrop: Double, orientation: ExifOrientation, realFocal: Double
    ) throws(PhotoError) {
        guard [centerX, centerY].allSatisfy({ $0.isFinite && abs($0) <= LensValueLimits.maximumCenterOffset }) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the lens centre offset is outside ±\(LensValueLimits.maximumCenterOffset)")
        }
        guard imageCrop.isFinite, LensValueLimits.cropRange.contains(imageCrop) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the image crop factor is outside \(LensValueLimits.cropRange)")
        }
        guard realFocal.isFinite, LensValueLimits.focalRange.contains(realFocal) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the real focal length is outside \(LensValueLimits.focalRange)")
        }
        switch distortion {
        case .poly3(let k1)?: try LensValueLimits.checkTerms([k1], count: 1)
        case .poly5(let k1, let k2)?: try LensValueLimits.checkTerms([k1, k2], count: 2)
        case .ptlens(let a, let b, let c)?:
            try LensValueLimits.checkTerms([a, b, c], count: 3)
            guard 1 - a - b - c != 0 else { throw PhotoError(.invalidInput, safeDiagnostic: "ptlens terms with a + b + c = 1 cannot be normalized") }
        case .acm(let model)?: guard model.terms.count == 5 else { throw PhotoError(.invalidInput, safeDiagnostic: "an LCP geometry model has five terms") }
        case nil: break
        }
        switch tca {
        case .linear(let red, let blue)?: try LensValueLimits.checkTerms([red, blue], count: 2)
        case .poly3(let terms)?: try LensValueLimits.checkTerms(terms, count: 6)
        case .acm(let red, let blue)?:
            guard red.model.terms.count == 5, blue.model.terms.count == 5 else {
                throw PhotoError(.invalidInput, safeDiagnostic: "an LCP chromatic model has five terms")
            }
        case nil: break
        }
        switch vignetting {
        case .pa(let k1, let k2, let k3)?: try LensValueLimits.checkTerms([k1, k2, k3], count: 3)
        case .acm(let model)?: guard model.terms.count == 3 else { throw PhotoError(.invalidInput, safeDiagnostic: "an LCP vignette model has three terms") }
        case nil: break
        }
        // The LCP models and the Lensfun models are never mixed in one resolution.
        let models = [distortion?.modelName, tca?.modelName, vignetting?.modelName].compactMap { $0 }
        let acm = models.filter { $0 == "acm" }.count
        guard acm == 0 || acm == models.count else {
            throw PhotoError(.invalidInput, safeDiagnostic: "a lens resolution mixes LCP and Lensfun models")
        }
        self.centerX = centerX
        self.centerY = centerY
        self.distortion = distortion
        self.tca = tca
        self.vignetting = vignetting
        self.flags = Array(Set(flags)).sorted { $0.rawValue < $1.rawValue }
        self.imageCrop = imageCrop
        self.orientation = orientation
        self.realFocal = realFocal
    }

    public var isLCP: Bool {
        if case .acm? = distortion { return true }
        if case .acm? = tca { return true }
        if case .acm? = vignetting { return true }
        return false
    }

    public func has(_ component: LensComponent) -> Bool {
        switch component {
        case .distortion: distortion != nil
        case .vignetting: vignetting != nil
        case .chromaticAberration: tca != nil
        }
    }
}

/// The Lightroom amounts of the profile components, 0…200 (FT-171…173): 100 = the profile as
/// calibrated, 0 removes that component's node contribution.
public enum LensScaleField: String, Sendable, Hashable, Codable, CaseIterable {
    case distortion
    case tca
    case vignetting

    public var label: String {
        switch self {
        case .distortion: "Distortion"
        case .tca: "Chromatic Aberration"
        case .vignetting: "Vignetting"
        }
    }

    /// "Distortion Amount" (history; menus read "Undo Distortion Amount").
    public var historyLabel: String { "\(label) Amount" }

    /// `lens.distortionScale` (accessibility `develop.lens.distortionScale`).
    public var controlID: String { "lens.\(rawValue)Scale" }

    public var component: LensComponent {
        switch self {
        case .distortion: .distortion
        case .tca: .chromaticAberration
        case .vignetting: .vignetting
        }
    }

    public static let range = 0...200
    public static let defaultValue = 100
}

public struct LensComponentScales: Sendable, Hashable {
    public let distortion: Int
    public let tca: Int
    public let vignetting: Int

    public init(distortion: Int = 100, tca: Int = 100, vignetting: Int = 100) throws(PhotoError) {
        for value in [distortion, tca, vignetting] where !LensScaleField.range.contains(value) {
            throw PhotoError(.invalidInput, safeDiagnostic: "a lens amount is outside 0…200")
        }
        self.distortion = distortion
        self.tca = tca
        self.vignetting = vignetting
    }

    public static let defaults = LensComponentScales(uncheckedDistortion: 100, tca: 100, vignetting: 100)

    init(uncheckedDistortion distortion: Int, tca: Int, vignetting: Int) {
        self.distortion = distortion
        self.tca = tca
        self.vignetting = vignetting
    }

    public subscript(_ field: LensScaleField) -> Int {
        switch field {
        case .distortion: distortion
        case .tca: tca
        case .vignetting: vignetting
        }
    }

    /// The same scales with one field changed (clamped to 0…200).
    public func with(_ field: LensScaleField, _ value: Int) -> LensComponentScales {
        let clamped = min(max(value, LensScaleField.range.lowerBound), LensScaleField.range.upperBound)
        return LensComponentScales(
            uncheckedDistortion: field == .distortion ? clamped : distortion, tca: field == .tca ? clamped : tca,
            vignetting: field == .vignetting ? clamped : vignetting
        )
    }
}

public struct LensSelection: Sendable, Hashable {
    public let mode: LensSelectionMode
    /// The rule that assigned the lens (mode `rule`), else nil.
    public let ruleID: String?

    public init(mode: LensSelectionMode, ruleID: String? = nil) throws(PhotoError) {
        if let ruleID {
            guard mode == .rule, LensRuleID.isValid(ruleID) else {
                throw PhotoError(.invalidInput, safeDiagnostic: "a lens rule ID is set without rule mode, or is not a rule ID")
            }
        } else if mode == .rule {
            throw PhotoError(.invalidInput, safeDiagnostic: "rule mode needs a rule ID")
        }
        self.mode = mode
        self.ruleID = ruleID
    }

    public static let auto = LensSelection(unchecked: .auto)

    private init(unchecked mode: LensSelectionMode) {
        self.mode = mode
        ruleID = nil
    }
}

/// The shot values a resolution was made for (`shot`), with where each came from.
public struct LensShotParameters: Sendable, Hashable {
    public let focalMM: Double?
    public let focalSource: LensValueSource
    public let fNumber: Double?
    public let apertureSource: LensValueSource
    /// Focus distance in metres; nil: far focus assumed (ImageIO exposes none for CR3).
    public let distanceM: Double?

    public init(
        focalMM: Double?, focalSource: LensValueSource, fNumber: Double?, apertureSource: LensValueSource, distanceM: Double? = nil
    ) throws(PhotoError) {
        guard (focalMM == nil) == (focalSource == .none), (fNumber == nil) == (apertureSource == .none) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "a lens shot value and its source disagree")
        }
        if let focalMM, !(focalMM.isFinite && LensValueLimits.focalRange.contains(focalMM)) {
            throw PhotoError(.invalidInput, safeDiagnostic: "the shot focal length is outside \(LensValueLimits.focalRange)")
        }
        if let fNumber, !(fNumber.isFinite && LensValueLimits.fNumberRange.contains(fNumber)) {
            throw PhotoError(.invalidInput, safeDiagnostic: "the shot f-number is outside \(LensValueLimits.fNumberRange)")
        }
        if let distanceM, !(distanceM.isFinite && LensValueLimits.distanceRange.contains(distanceM)) {
            throw PhotoError(.invalidInput, safeDiagnostic: "the focus distance is outside \(LensValueLimits.distanceRange)")
        }
        self.focalMM = focalMM
        self.focalSource = focalSource
        self.fNumber = fNumber
        self.apertureSource = apertureSource
        self.distanceM = distanceM
    }

    public static let none = LensShotParameters(uncheckedNone: ())

    private init(uncheckedNone: Void) {
        focalMM = nil
        focalSource = .none
        fNumber = nil
        apertureSource = .none
        distanceM = nil
    }
}

/// What a lens assignment command writes (`profile`, `resolved`, `selection`, `shot`); the
/// enable switch and the amounts are kept from the photo.
public struct LensAssignment: Sendable, Hashable {
    public let profile: LensProfileReference
    /// Nil when nothing could be resolved (no focal length, an unsupported model): the photo keeps
    /// the reference and renders no correction, and the status says why.
    public let resolved: LensProfileResolution?
    public let selection: LensSelection
    public let shot: LensShotParameters

    public init(profile: LensProfileReference, resolved: LensProfileResolution?, selection: LensSelection, shot: LensShotParameters) {
        self.profile = profile
        self.resolved = resolved
        self.selection = selection
        self.shot = shot
    }
}

/// OP-LENS-1 `lensProfile` v1: Enable Profile Corrections, the selected profile, its resolved
/// terms and the three amounts.
///
/// - **Recipe identity:** every field at its default (disabled, no profile, amounts 100, Auto):
///   no operation is written.
/// - **Render identity:** disabled, or nothing resolved, or each resolved component at amount 0.
///   An enabled photo whose lens has no profile is stored (the user's choice) and renders nothing;
///   the panel says why.
public struct LensProfileValues: Sendable, Hashable {
    public static let operationID = "lensProfile"
    public static let algorithmVersion = 1

    public let enabled: Bool
    public let profile: LensProfileReference?
    public let resolved: LensProfileResolution?
    public let scales: LensComponentScales
    public let selection: LensSelection
    public let shot: LensShotParameters

    public init(
        enabled: Bool, profile: LensProfileReference?, resolved: LensProfileResolution?, scales: LensComponentScales = .defaults,
        selection: LensSelection = .auto, shot: LensShotParameters = .none
    ) throws(PhotoError) {
        guard resolved == nil || profile != nil else {
            throw PhotoError(.invalidInput, safeDiagnostic: "resolved lens terms need their profile")
        }
        if selection.mode != .auto, profile == nil {
            throw PhotoError(.invalidInput, safeDiagnostic: "a rule or manual lens selection needs a profile")
        }
        self.enabled = enabled
        self.profile = profile
        self.resolved = resolved
        self.scales = scales
        self.selection = selection
        self.shot = shot
    }

    private init(identity: Void) {
        enabled = false
        profile = nil
        resolved = nil
        scales = .defaults
        selection = .auto
        shot = .none
    }

    /// No operation.
    public static let identity = LensProfileValues(identity: ())

    public var isRecipeIdentity: Bool { self == .identity }

    /// Which components this operation renders.
    public func renders(_ component: LensComponent) -> Bool {
        guard enabled, let resolved else { return false }
        switch component {
        case .distortion: return resolved.distortion != nil && scales.distortion > 0
        case .chromaticAberration: return resolved.tca != nil && scales.tca > 0
        case .vignetting: return resolved.vignetting != nil && scales.vignetting > 0
        }
    }

    public var renderedComponents: Set<LensComponent> { Set(LensComponent.allCases.filter(renders)) }

    public var isRenderIdentity: Bool { renderedComponents.isEmpty }

    /// Renders distortion or lateral CA (the geometry node's part).
    public var rendersGeometry: Bool { renders(.distortion) || renders(.chromaticAberration) }

    // MARK: Edits

    public func with(enabled: Bool) -> LensProfileValues {
        LensProfileValues(unchecked: enabled, profile: profile, resolved: resolved, scales: scales, selection: selection, shot: shot)
    }

    public func with(_ field: LensScaleField, _ value: Int) -> LensProfileValues {
        LensProfileValues(unchecked: enabled, profile: profile, resolved: resolved, scales: scales.with(field, value), selection: selection, shot: shot)
    }

    /// A new assignment; `enable` nil keeps the switch (an aperture or database update), true turns
    /// it on (assigning a lens, a rule, the defaults).
    public func with(_ assignment: LensAssignment, enable: Bool?) -> LensProfileValues {
        LensProfileValues(
            unchecked: enable ?? enabled, profile: assignment.profile, resolved: assignment.resolved, scales: scales,
            selection: assignment.selection, shot: assignment.shot
        )
    }

    /// The profile removed (back to Auto with no profile); the switch and the amounts are kept.
    public var withoutProfile: LensProfileValues {
        LensProfileValues(unchecked: enabled, profile: nil, resolved: nil, scales: scales, selection: .auto, shot: .none)
    }

    private init(
        unchecked enabled: Bool, profile: LensProfileReference?, resolved: LensProfileResolution?, scales: LensComponentScales,
        selection: LensSelection, shot: LensShotParameters
    ) {
        self.enabled = enabled
        self.profile = profile
        self.resolved = profile == nil ? nil : resolved
        self.scales = scales
        self.selection = profile == nil ? .auto : selection
        self.shot = shot
    }
}

/// One control of the Manual tab (FT-174…176).
public enum LensManualField: String, Sendable, Hashable, Codable, CaseIterable {
    case distortion
    case vignettingAmount
    case vignettingMidpoint

    public var label: String {
        switch self {
        case .distortion: "Distortion"
        case .vignettingAmount: "Vignetting"
        case .vignettingMidpoint: "Midpoint"
        }
    }

    /// History labels keep the manual controls apart from the profile amounts.
    public var historyLabel: String {
        switch self {
        case .distortion: "Manual Distortion"
        case .vignettingAmount: "Lens Vignetting Amount"
        case .vignettingMidpoint: "Lens Vignetting Midpoint"
        }
    }

    /// `lens.manualDistortion` (accessibility `develop.lens.manualDistortion`).
    public var controlID: String {
        switch self {
        case .distortion: "lens.manualDistortion"
        case .vignettingAmount: "lens.manualVignetting"
        case .vignettingMidpoint: "lens.manualMidpoint"
        }
    }

    public var range: ClosedRange<Int> { self == .vignettingMidpoint ? 0...100 : -100...100 }
    public var defaultValue: Int { self == .vignettingMidpoint ? 50 : 0 }
}

/// OP-LENS-1 `lensManual` v1: the Manual tab's distortion and vignetting sliders (candidate
/// formulas, *(tune)*; signs unverified against Lightroom):
/// - distortion (−100…100): `r_d = r_u (1 + k ρ²)`, `k = −0.15·amount/100`, ρ normalized by the
///   half-diagonal about the image centre (positive corrects barrel);
/// - vignetting (−100…100, midpoint 0…100): `ΔEV(ρ) = 1.5·(amount/100)·ρ^q`,
///   `q = 2·2^((midpoint − 50)/25)` (positive brightens the corners).
public struct LensManualValues: Sendable, Hashable {
    public static let operationID = "lensManual"
    public static let algorithmVersion = 1

    public let distortion: Int
    public let vignettingAmount: Int
    public let vignettingMidpoint: Int

    public init(distortion: Int = 0, vignettingAmount: Int = 0, vignettingMidpoint: Int = 50) throws(PhotoError) {
        guard LensManualField.distortion.range.contains(distortion), LensManualField.vignettingAmount.range.contains(vignettingAmount),
              LensManualField.vignettingMidpoint.range.contains(vignettingMidpoint)
        else {
            throw PhotoError(.invalidInput, safeDiagnostic: "a manual lens value is out of range")
        }
        self.distortion = distortion
        self.vignettingAmount = vignettingAmount
        self.vignettingMidpoint = vignettingMidpoint
    }

    private init(unchecked distortion: Int, _ amount: Int, _ midpoint: Int) {
        self.distortion = distortion
        vignettingAmount = amount
        vignettingMidpoint = midpoint
    }

    public static let identity = LensManualValues(unchecked: 0, 0, 50)

    public var isRecipeIdentity: Bool { self == .identity }
    /// A midpoint alone is stored (UI state) but renders nothing.
    public var isRenderIdentity: Bool { distortion == 0 && vignettingAmount == 0 }

    public subscript(_ field: LensManualField) -> Int {
        switch field {
        case .distortion: distortion
        case .vignettingAmount: vignettingAmount
        case .vignettingMidpoint: vignettingMidpoint
        }
    }

    /// One field changed (clamped to its range).
    public func with(_ field: LensManualField, _ value: Int) -> LensManualValues {
        let clamped = min(max(value, field.range.lowerBound), field.range.upperBound)
        return LensManualValues(
            unchecked: field == .distortion ? clamped : distortion, field == .vignettingAmount ? clamped : vignettingAmount,
            field == .vignettingMidpoint ? clamped : vignettingMidpoint
        )
    }
}

/// The lens operations together, as the graph nodes carry them (S17c: with `caAuto`, the automatic
/// lateral-CA removal, which shares hook 5 of the geometry resample).
public struct LensCorrectionValues: Sendable, Hashable {
    public let profile: LensProfileValues
    public let manual: LensManualValues
    /// S17c: OP-CA-AUTO-1. Its estimate and the profile's TCA are never both applied
    /// (``lateralCASource``).
    public let caAuto: CAAutoValues

    public init(profile: LensProfileValues = .identity, manual: LensManualValues = .identity, caAuto: CAAutoValues = .identity) {
        self.profile = profile
        self.manual = manual
        self.caAuto = caAuto
    }

    public static let identity = LensCorrectionValues()

    /// S17c: the one lateral-CA source of the photo (no profile TCA is qualified in this build).
    public var lateralCASource: LateralCASource { LateralCASource.resolve(profile: profile, caAuto: caAuto) }

    /// The geometry node's lens part (profile distortion, the one lateral-CA source, manual
    /// distortion) renders nothing.
    public var isGeometryIdentity: Bool { !profile.renders(.distortion) && manual.distortion == 0 && lateralCASource.isNone }

    /// The vignetting stage renders nothing.
    public var isVignettingIdentity: Bool { !profile.renders(.vignetting) && manual.vignettingAmount == 0 }
}

/// Bounds of every stored lens number (finite only; the strict decoder enforces the same).
public enum LensValueLimits {
    public static let maximumTextBytes = 256
    public static let aspectRange = 0.25...4.0
    public static let cropRange = 0.1...20.0
    public static let focalRange = 0.1...5000.0
    public static let fNumberRange = 0.5...128.0
    public static let distanceRange = 0.01...100_000.0
    public static let acmFocalRange = 0.01...100.0
    public static let chromaticScaleRange = 0.5...2.0
    public static let maximumCenterOffset = 2.0
    /// ADR-142 item 10 (A5): as the LCP reader's bound (A1). Adobe's long-focal models carry coefficients far beyond 1e6
    /// (the RF-S 18-150's resolved vignette term reaches about -9.7e6 at 150 mm; 1.2e12 elsewhere), because the radius is
    /// normalised by the focal length. Non-finite values stay refused. Pre-release: a catalog holding such a term is refused
    /// by builds before this change (no migration).
    public static let maximumTerm = 1e15

    static func checkTerms(_ terms: [Double], count: Int) throws(PhotoError) {
        guard terms.count == count, terms.allSatisfy({ $0.isFinite && abs($0) <= maximumTerm }) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "lens terms must be \(count) finite numbers within ±\(maximumTerm)")
        }
    }
}

/// A lens rule's identity: `rule-` followed by 1…48 lowercase letters, digits or hyphens.
public enum LensRuleID {
    public static func isValid(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard bytes.count >= 6, bytes.count <= 53, text.hasPrefix("rule-") else { return false }
        return bytes.dropFirst(5).allSatisfy { ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2D }
    }
}

// MARK: - Encoder elements

/// `{"id":"lensProfile","params":{…},"version":1}` (sorted keys, through ``RecipeEncoder``).
public struct LensProfileOperationElement: Sendable, Hashable, Encodable {
    public let values: LensProfileValues

    public init(_ values: LensProfileValues) {
        self.values = values
    }

    enum CodingKeys: String, CodingKey {
        case id, params, version
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(LensProfileValues.operationID, forKey: .id)
        try container.encode(LensProfileParameters(values), forKey: .params)
        try container.encode(LensProfileValues.algorithmVersion, forKey: .version)
    }
}

/// The `params` object of `lensProfile` v1 (also the settings-row and intent payload form).
public struct LensProfileParameters: Sendable, Hashable, Encodable {
    public let values: LensProfileValues

    public init(_ values: LensProfileValues) {
        self.values = values
    }

    enum CodingKeys: String, CodingKey {
        case enable, profile, resolved, scales, selection, shot
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(values.enabled, forKey: .enable)
        try container.encode(values.profile.map(LensProfileReferenceEncoding.init), forKey: .profile)
        try container.encode(values.resolved.map(LensResolutionEncoding.init), forKey: .resolved)
        try container.encode(LensScalesEncoding(values.scales), forKey: .scales)
        try container.encode(LensSelectionEncoding(values.selection), forKey: .selection)
        try container.encode(LensShotEncoding(values.shot), forKey: .shot)
    }
}

struct LensProfileReferenceEncoding: Encodable {
    let reference: LensProfileReference

    init(_ reference: LensProfileReference) {
        self.reference = reference
    }

    enum CodingKeys: String, CodingKey {
        case calibAspect, calibCrop, key, mountRelation, name, source, sourceVersion
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(reference.calibAspect, forKey: .calibAspect)
        try container.encode(reference.calibCrop, forKey: .calibCrop)
        try container.encode(reference.key, forKey: .key)
        try container.encode(reference.mountRelation.rawValue, forKey: .mountRelation)
        try container.encode(reference.name, forKey: .name)
        try container.encode(reference.source.rawValue, forKey: .source)
        try container.encode(reference.sourceVersion, forKey: .sourceVersion)
    }
}

struct LensACMEncoding: Encodable {
    let model: LensACMModel
    let modelName: String?
    let scale: Double?

    enum CodingKeys: String, CodingKey {
        case focal, imageCenter, model, scale, terms
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode([model.focalX, model.focalY], forKey: .focal)
        try container.encode([model.centerX, model.centerY], forKey: .imageCenter)
        if let modelName { try container.encode(modelName, forKey: .model) }
        if let scale { try container.encode(scale, forKey: .scale) }
        try container.encode(model.terms, forKey: .terms)
    }
}

struct LensResolutionEncoding: Encodable {
    let resolution: LensProfileResolution

    init(_ resolution: LensProfileResolution) {
        self.resolution = resolution
    }

    enum CodingKeys: String, CodingKey {
        case center, distortion, flags, imageCrop, orientation, realFocal, tca, vignetting
    }

    private struct Terms: Encodable {
        let model: String
        let terms: [Double]
    }

    private struct ChromaticPair: Encodable {
        let red: LensACMEncoding
        let blue: LensACMEncoding

        enum CodingKeys: String, CodingKey {
            case blue, model, red
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(blue, forKey: .blue)
            try container.encode("acm", forKey: .model)
            try container.encode(red, forKey: .red)
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode([resolution.centerX, resolution.centerY], forKey: .center)
        switch resolution.distortion {
        case .poly3(let k1)?: try container.encode(Terms(model: "poly3", terms: [k1]), forKey: .distortion)
        case .poly5(let k1, let k2)?: try container.encode(Terms(model: "poly5", terms: [k1, k2]), forKey: .distortion)
        case .ptlens(let a, let b, let c)?: try container.encode(Terms(model: "ptlens", terms: [a, b, c]), forKey: .distortion)
        case .acm(let model)?: try container.encode(LensACMEncoding(model: model, modelName: "acm", scale: nil), forKey: .distortion)
        case nil: try container.encodeNil(forKey: .distortion)
        }
        try container.encode(resolution.flags.map(\.rawValue), forKey: .flags)
        try container.encode(resolution.imageCrop, forKey: .imageCrop)
        try container.encode(resolution.orientation.rawValue, forKey: .orientation)
        try container.encode(resolution.realFocal, forKey: .realFocal)
        switch resolution.tca {
        case .linear(let red, let blue)?: try container.encode(Terms(model: "linear", terms: [red, blue]), forKey: .tca)
        case .poly3(let terms)?: try container.encode(Terms(model: "poly3", terms: terms), forKey: .tca)
        case .acm(let red, let blue)?:
            try container.encode(ChromaticPair(
                red: LensACMEncoding(model: red.model, modelName: nil, scale: red.scale),
                blue: LensACMEncoding(model: blue.model, modelName: nil, scale: blue.scale)
            ), forKey: .tca)
        case nil: try container.encodeNil(forKey: .tca)
        }
        switch resolution.vignetting {
        case .pa(let k1, let k2, let k3)?: try container.encode(Terms(model: "pa", terms: [k1, k2, k3]), forKey: .vignetting)
        case .acm(let model)?: try container.encode(LensACMEncoding(model: model, modelName: "acm", scale: nil), forKey: .vignetting)
        case nil: try container.encodeNil(forKey: .vignetting)
        }
    }
}

struct LensScalesEncoding: Encodable {
    let scales: LensComponentScales

    init(_ scales: LensComponentScales) {
        self.scales = scales
    }

    enum CodingKeys: String, CodingKey {
        case distortion, tca, vignetting
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(scales.distortion, forKey: .distortion)
        try container.encode(scales.tca, forKey: .tca)
        try container.encode(scales.vignetting, forKey: .vignetting)
    }
}

struct LensSelectionEncoding: Encodable {
    let selection: LensSelection

    init(_ selection: LensSelection) {
        self.selection = selection
    }

    enum CodingKeys: String, CodingKey {
        case mode, ruleID
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(selection.mode.rawValue, forKey: .mode)
        try container.encode(selection.ruleID, forKey: .ruleID)
    }
}

struct LensShotEncoding: Encodable {
    let shot: LensShotParameters

    init(_ shot: LensShotParameters) {
        self.shot = shot
    }

    enum CodingKeys: String, CodingKey {
        case apertureSource, distanceM, fNumber, focalMM, focalSource
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(shot.apertureSource.rawValue, forKey: .apertureSource)
        try container.encode(shot.distanceM, forKey: .distanceM)
        try container.encode(shot.fNumber, forKey: .fNumber)
        try container.encode(shot.focalMM, forKey: .focalMM)
        try container.encode(shot.focalSource.rawValue, forKey: .focalSource)
    }
}

/// `{"id":"lensManual","params":{"distortion":0,"vignetting":{"amount":0,"midpoint":50}},"version":1}`.
public struct LensManualOperationElement: Sendable, Hashable, Encodable {
    public let values: LensManualValues

    public init(_ values: LensManualValues) {
        self.values = values
    }

    enum CodingKeys: String, CodingKey {
        case id, params, version
    }

    public struct Parameters: Sendable, Hashable, Encodable {
        let values: LensManualValues

        public init(_ values: LensManualValues) {
            self.values = values
        }

        enum CodingKeys: String, CodingKey {
            case distortion, vignetting
        }

        private struct Vignetting: Encodable {
            let amount: Int
            let midpoint: Int
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(values.distortion, forKey: .distortion)
            try container.encode(Vignetting(amount: values.vignettingAmount, midpoint: values.vignettingMidpoint), forKey: .vignetting)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(LensManualValues.operationID, forKey: .id)
        try container.encode(Parameters(values), forKey: .params)
        try container.encode(LensManualValues.algorithmVersion, forKey: .version)
    }
}
