import Foundation

/// Lightroom's lens-correction fields as an importer read them from XMP (`crs:` namespace; Q05
/// field table FT-165…177, FT-186…191), already parsed. Absent fields are nil.
public struct LightroomLensFields: Sendable, Hashable {
    /// `crs:LensProfileEnable` (FT-165): 1 on, 0 off.
    public var profileEnable: Int?
    /// `crs:LensProfileSetup` (FT-166): "LensDefaults", "Auto" or "Custom".
    public var profileSetup: String?
    /// `crs:LensProfileName` (FT-167): report only.
    public var profileName: String?
    /// `crs:LensProfileFilename` (FT-168): report only.
    public var profileFilename: String?
    /// `crs:LensProfileDigest` (FT-169): never matched (the digest algorithm is unknown).
    public var profileDigest: String?
    /// `crs:LensProfileIsEmbedded` (FT-170): report only.
    public var profileIsEmbedded: Bool?
    /// `crs:LensProfileDistortionScale`, `…VignettingScale`, `…ChromaticAberrationScale`
    /// (FT-171…173), 0…200.
    public var distortionScale: Double?
    public var vignettingScale: Double?
    public var chromaticAberrationScale: Double?
    /// `crs:LensManualDistortionAmount` (FT-174), −100…100.
    public var manualDistortion: Double?
    /// `crs:VignetteAmount` / `crs:VignetteMidpoint` (FT-175, FT-176): the Manual tab's lens vignetting.
    public var vignetteAmount: Double?
    public var vignetteMidpoint: Double?
    /// `crs:AutoLateralCA` (FT-177): Remove Chromatic Aberration, OP-CA-AUTO-1 (S17c), 1 on, 0 off.
    public var autoLateralCA: Int?

    public init(
        profileEnable: Int? = nil, profileSetup: String? = nil, profileName: String? = nil, profileFilename: String? = nil,
        profileDigest: String? = nil, profileIsEmbedded: Bool? = nil, distortionScale: Double? = nil, vignettingScale: Double? = nil,
        chromaticAberrationScale: Double? = nil, manualDistortion: Double? = nil, vignetteAmount: Double? = nil, vignetteMidpoint: Double? = nil,
        autoLateralCA: Int? = nil
    ) {
        self.profileEnable = profileEnable
        self.profileSetup = profileSetup
        self.profileName = profileName
        self.profileFilename = profileFilename
        self.profileDigest = profileDigest
        self.profileIsEmbedded = profileIsEmbedded
        self.distortionScale = distortionScale
        self.vignettingScale = vignettingScale
        self.chromaticAberrationScale = chromaticAberrationScale
        self.manualDistortion = manualDistortion
        self.vignetteAmount = vignetteAmount
        self.vignetteMidpoint = vignetteMidpoint
        self.autoLateralCA = autoLateralCA
    }
}

/// The result of mapping Lightroom's lens fields (always labeled unverified).
public struct LensXMPImport: Sendable, Hashable {
    /// Enable Profile Corrections as Lightroom stored it (nil when absent).
    public let enable: Bool?
    /// Setup: LensDefaults/Auto → auto; Custom → manual (the profile itself is never taken from
    /// Lightroom: the importer resolves the photo's own exact match, or reports the profile name).
    public let selectionMode: LensSelectionMode?
    /// The three amounts (nil fields stay at the destination's values).
    public let distortionScale: Int?
    public let vignettingScale: Int?
    public let tcaScale: Int?
    /// The Manual tab as `lensManual` v1 values (nil when no manual field is present).
    public let manual: LensManualValues?
    /// "Lightroom used <name>": report only, compared with imported LCP names by name.
    public let lightroomProfileName: String?
    public let label: String
    public let notes: [String]
    /// S17c: Remove Chromatic Aberration (`crs:AutoLateralCA`; nil when absent or not a 0/1 flag).
    /// The photo's own estimate is made by TruongRoom; Lightroom's is never stored in XMP.
    public var removeChromaticAberration: Bool? = nil
}

/// Lightroom lens fields ↔ the lens operations (**structural, unverified units**; S17 brief section
/// 10; ADR-049.5). Consumed by S22 (presets, sidecars) and S23 (catalogs).
///
/// - Import: Enable, Setup and the amounts map directly; Lightroom's profile name, file name and
///   digest are **report only** (the digest algorithm is unknown and is never matched); the profile
///   that renders is always the photo's own exact match, rule or imported LCP, resolved by the app.
/// - Export writes Enable, Setup and the amounts and the Manual fields, **never** a profile name,
///   file name or digest (no Adobe profile is ever named by TruongRoom).
public enum LensXMPMapping {
    public static let unverifiedLabel = "lens correction mapping unverified"
    public static let digestNote = "Lightroom's lens profile digest is not compared (its algorithm is unknown)."

    public static func importLens(_ fields: LightroomLensFields) -> LensXMPImport? {
        let present: [Bool] = [
            fields.profileEnable != nil, fields.profileSetup != nil, fields.distortionScale != nil, fields.vignettingScale != nil,
            fields.chromaticAberrationScale != nil, fields.manualDistortion != nil, fields.vignetteAmount != nil, fields.vignetteMidpoint != nil,
            fields.profileName != nil, fields.autoLateralCA != nil,
        ]
        guard present.contains(true) else { return nil }
        var notes = ["Lightroom's lens correction amounts are mapped structurally; equal numbers do not mean equal pixels."]
        var mode: LensSelectionMode?
        switch fields.profileSetup {
        case "LensDefaults", "Auto": mode = .auto
        case "Custom": mode = .manual
        case nil: mode = nil
        case let other?:
            notes.append("Lens profile setup \"\(other.prefix(32))\" is not known; Auto is used.")
            mode = .auto
        }
        if let name = fields.profileName, !name.isEmpty {
            notes.append("Lightroom used the profile \"\(name.prefix(128))\"; TruongRoom applies its own exact match, rule or imported profile.")
        }
        if fields.profileDigest != nil { notes.append(digestNote) }
        var removeCA: Bool?
        switch fields.autoLateralCA {
        case 0?: removeCA = false
        case 1?: removeCA = true
        case let other?: notes.append("Remove Chromatic Aberration was \(other), not 0 or 1, and was ignored.")
        case nil: break
        }
        if removeCA == true {
            notes.append("Remove Chromatic Aberration: TruongRoom estimates this photo's own lateral CA (Lightroom's correction is not stored in XMP).")
        }
        func amount(_ value: Double?, _ range: ClosedRange<Int>, _ name: String) -> Int? {
            guard let value else { return nil }
            guard value.isFinite else {
                notes.append("\(name) was not a finite number and was ignored.")
                return nil
            }
            let rounded = Int(max(min(value.rounded(.toNearestOrAwayFromZero), 1e6), -1e6))
            if Double(rounded) != value { notes.append("\(name) was rounded to a whole number.") }
            let clamped = min(max(rounded, range.lowerBound), range.upperBound)
            if clamped != rounded { notes.append("\(name) was outside its range and was clamped.") }
            return clamped
        }
        let distortion = amount(fields.distortionScale, LensScaleField.range, "Distortion amount")
        let vignetting = amount(fields.vignettingScale, LensScaleField.range, "Vignetting amount")
        let tca = amount(fields.chromaticAberrationScale, LensScaleField.range, "Chromatic aberration amount")
        var manual: LensManualValues?
        if fields.manualDistortion != nil || fields.vignetteAmount != nil || fields.vignetteMidpoint != nil {
            var values = LensManualValues.identity
            if let value = amount(fields.manualDistortion, LensManualField.distortion.range, "Manual distortion") { values = values.with(.distortion, value) }
            if let value = amount(fields.vignetteAmount, LensManualField.vignettingAmount.range, "Lens vignetting amount") {
                values = values.with(.vignettingAmount, value)
            }
            if let value = amount(fields.vignetteMidpoint, LensManualField.vignettingMidpoint.range, "Lens vignetting midpoint") {
                values = values.with(.vignettingMidpoint, value)
            }
            manual = values
        }
        return LensXMPImport(
            enable: fields.profileEnable.map { $0 != 0 }, selectionMode: mode, distortionScale: distortion, vignettingScale: vignetting,
            tcaScale: tca, manual: manual, lightroomProfileName: fields.profileName, label: unverifiedLabel, notes: notes,
            removeChromaticAberration: removeCA
        )
    }

    /// The fields an export writes for these values (structural; never a profile name or digest).
    /// Values as Camera Raw writes them: integers, `LensProfileSetup` "LensDefaults" for Auto and
    /// "Custom" otherwise.
    /// S17c: `AutoLateralCA` (FT-177) from `caAuto` (nil: not written, the S17b field set).
    public static func exportFields(profile: LensProfileValues, manual: LensManualValues, caAuto: CAAutoValues? = nil) -> [(field: String, value: String)] {
        var fields: [(String, String)] = [
            ("LensProfileEnable", profile.enabled ? "1" : "0"),
            ("LensProfileSetup", profile.selection.mode == .auto ? "LensDefaults" : "Custom"),
            ("LensProfileDistortionScale", String(profile.scales.distortion)),
            ("LensProfileVignettingScale", String(profile.scales.vignetting)),
            ("LensProfileChromaticAberrationScale", String(profile.scales.tca)),
        ]
        fields += [
            ("LensManualDistortionAmount", String(manual.distortion)),
            ("VignetteAmount", String(manual.vignettingAmount)),
            ("VignetteMidpoint", String(manual.vignettingMidpoint)),
        ]
        if let caAuto { fields.append(("AutoLateralCA", caAuto.enabled ? "1" : "0")) }
        return fields
    }

    /// Applies an import to a recipe's lens operations: the switch, the amounts and the Manual tab.
    /// The profile assignment is left as it is (the app resolves the photo's own profile).
    public static func applied(_ lens: LensXMPImport, to recipe: DevelopRecipe) -> DevelopRecipe {
        var profile = recipe.lensProfile
        if let enable = lens.enable { profile = profile.with(enabled: enable) }
        if let value = lens.distortionScale { profile = profile.with(.distortion, value) }
        if let value = lens.vignettingScale { profile = profile.with(.vignetting, value) }
        if let value = lens.tcaScale { profile = profile.with(.tca, value) }
        var updated = recipe.with(lensProfile: profile)
        if let manual = lens.manual { updated = updated.with(lensManual: manual) }
        // S17c: the switch only; the photo's own estimate (if any) is kept, else it is made in Develop.
        if let removeCA = lens.removeChromaticAberration { updated = updated.with(caAuto: updated.caAuto.with(enabled: removeCA)) }
        return updated
    }
}

// Batch B1-H: the lens part of a develop preset is no longer a separate delta type (S17b's
// `LensPresetDelta`): Enable, the three amounts, the Manual tab and Remove Chromatic Aberration are
// fields of ``PresetFieldTable`` (INT-3's pattern), applied by ``PresetRecipeDelta``.
