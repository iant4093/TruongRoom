import Foundation

/// ADR-101: built-in (in-file) lens correction — the correction data some cameras write into the RAW
/// file, which Apple's decoder applies through the RAW filter's lens-correction switch (`isLensCorrectionEnabled`, PhotoImaging/RAW).
///
/// **One explicit setting.** Built-in lens correction is a recorded decode setting of the recipe's
/// provider configuration (``RecipeProviderConfig/builtInLensCorrection``), resolved **once** — at import,
/// for a Lightroom-imported edit, or by Update to Current Process — by a versioned ``EmbeddedLensPolicy``
/// and stored with the rule that decided it. It is never an implicit provider default: a recipe that
/// records nothing (every recipe written before ADR-101) keeps rendering exactly as it did, with the
/// provider's read-back default (ADR-100.1: the photo's own process until Update to Current Process).
///
/// Persisted form (inside `providerConfig`, sorted keys):
/// `"builtInLensCorrection":{"policy":1,"rule":"sonyInterchangeable","value":"off"}`.
public struct BuiltInLensCorrection: Sendable, Hashable, Encodable {
    /// The value set on the decoder (`on` / `off`).
    public let enabled: Bool
    /// The ``EmbeddedLensPolicy`` version that resolved it (the process version of this decision).
    public let policy: Int
    /// The policy rule that decided it (an ``EmbeddedLensRule`` raw value; kept as text, so a recipe
    /// written by a later policy still renders with its explicit value).
    public let rule: String

    public init(enabled: Bool, policy: Int, rule: String) {
        self.enabled = enabled
        self.policy = policy
        self.rule = rule
    }

    /// The decision of a policy rule.
    public init(_ decision: EmbeddedLensDecision) {
        enabled = decision.enabled
        policy = decision.policy
        rule = decision.rule.rawValue
    }

    /// The rule, when this build knows it.
    public var knownRule: EmbeddedLensRule? { EmbeddedLensRule(rawValue: rule) }

    /// Lightroom's behaviour for this rule was observed or documented (false: "unverified", ADR-101.2/6;
    /// an unknown rule from a later policy counts as unverified).
    public var verified: Bool { knownRule?.verified ?? false }

    /// The persisted value token.
    public var valueToken: String { enabled ? "on" : "off" }

    enum CodingKeys: String, CodingKey {
        case policy, rule, value
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(policy, forKey: .policy)
        try container.encode(rule, forKey: .rule)
        try container.encode(valueToken, forKey: .value)
    }

    /// Persisted bounds (the strict decoder checks the same).
    public static let maximumRuleLength = 64
}

/// The rules of ``EmbeddedLensPolicy`` (v1: ADR-101 item 2; v2: the batch-3 Lightroom observations,
/// `e-lrp-2026-10-17/batch3/run/lens-panel-notes.txt`). Each says whether built-in correction is on and whether
/// Lightroom's behaviour for the class was observed (E-EMBEDDED-LENS, batch 3) or documented. Rule tokens are stored
/// in recipes: a rule is never renamed or removed (a v1 recipe keeps its rule until Update to Current Process).
public enum EmbeddedLensRule: String, Sendable, Hashable, CaseIterable {
    /// Fujifilm RAF whose geometric-distortion parameters (FujiIFD 0xF00B) are not all zero: on
    /// (observed: X-H1, Lightroom matches Apple on within 3.8 px; batch 3: "Built-in", no off switch).
    case fujifilmGeometry
    /// Fujifilm RAF with zero or no geometric-distortion parameters (the X100F): nothing to apply, off.
    case fujifilmNoGeometry
    /// Micro Four Thirds RW2/ORF (Panasonic Lumix G, Olympus/OM System): on (documented; batch 3 observed the
    /// Panasonic GX80: "Built-in", no off switch, profile checkbox on or off).
    case microFourThirds
    /// A fixed-lens compact (Canon PowerShot, Sony RX/ZV-1, Nikon COOLPIX, Panasonic LX/TZ/ZS/FZ): on
    /// (observed: Canon G5 X II, Lightroom matches Apple on within 2.6 px; batch 3: "Built-in", no off switch).
    case fixedLensCompact
    /// Sony E/FE (and A-mount) interchangeable-lens ARW, whatever the camera's distortion setting: off
    /// (observed: A6000 "Auto fixed by lens" and A7C II "Auto", Lightroom matches Apple off within 0.16 px).
    case sonyInterchangeable
    /// Nikon Z with "On (Required)" distortion data: on.
    case nikonZRequired
    /// Nikon Z with "On (Optional)" distortion data: on, **unverified** (v1 for every body; v2 for the bodies
    /// Lightroom was not observed on — the Z 50 and Z6III files carry the same Optional tag and Lightroom treats
    /// them differently, so the tag alone does not decide).
    case nikonZOptional
    /// v2: a Nikon Z body Lightroom was observed to apply the built-in profile on ("Built-in Lens Profile applied",
    /// no off switch; batch 3: the Z 50 with Optional data): on.
    case nikonZObservedBuiltIn
    /// v2: a Nikon Z body Lightroom was observed NOT to apply built-in correction on (profile None, no built-in note;
    /// batch 3: the Z6III with Optional data): off.
    case nikonZObservedNone
    /// Nikon Z whose distortion data says "Off": off.
    case nikonZOff
    /// Nikon Z without distortion data (no lens, or no tag): off.
    case nikonZNoData
    /// v1 only: a Canon EOS R body whose files Apple's decoder corrects (the R5 Mark II in the survey): on,
    /// unverified. **Refuted** by batch 3 (Lightroom shows None on the R5 II): v2 resolves such a file to
    /// ``canonEOSRObservedNone``; a v1 recipe keeps this rule until Update to Current Process.
    case canonEOSRSupported
    /// v2: a Canon EOS R body Apple's decoder corrects but Lightroom does not (batch 3: R5 II, profile None, no
    /// built-in note): off.
    case canonEOSRObservedNone
    /// A DNG whose OpcodeList3 has a non-optional warp or vignette opcode: on (DNG 1.6 chapter 7: such
    /// opcodes are part of the image).
    case dngOpcodeList3
    /// A DNG without such an opcode: off.
    case dngWithoutOpcodes
    /// A Lightroom edit (sidecar, catalog) that names the "Camera Settings" lens profile (v1) or, v2, the
    /// "Built-in" one (the name batch 3 saw Lightroom's panel show for a built-in profile): on, **unverified** (the
    /// XMP name Lightroom writes is not observed yet; ADR-101.6).
    case lightroomCameraSettings
    /// Every other camera (Apple's decoder does not correct them; the R7, Canon/Nikon DSLRs, Pentax): off,
    /// so their rendering is unchanged.
    case notCovered

    public var enabled: Bool {
        switch self {
        case .fujifilmGeometry, .microFourThirds, .fixedLensCompact, .nikonZRequired, .nikonZOptional, .nikonZObservedBuiltIn, .canonEOSRSupported,
             .dngOpcodeList3, .lightroomCameraSettings: true
        case .fujifilmNoGeometry, .sonyInterchangeable, .nikonZOff, .nikonZNoData, .nikonZObservedNone, .canonEOSRObservedNone,
             .dngWithoutOpcodes, .notCovered: false
        }
    }

    /// False where Lightroom's behaviour for the rule's class was neither observed nor documented ("unverified"):
    /// Nikon Z Optional data on a body not observed, Nikon Z Required data (no file observed), the v1 Canon EOS R rule
    /// (refuted) and the Lightroom profile-name rule. The batch-3 observations verify Micro Four Thirds, compacts,
    /// Fujifilm, the Z 50, the Z6III and the R5 II.
    public var verified: Bool {
        switch self {
        case .nikonZOptional, .nikonZRequired, .canonEOSRSupported, .lightroomCameraSettings: false
        default: true
        }
    }

    /// A short phrase for the Lens panel and the import report.
    public var summary: String {
        switch self {
        case .fujifilmGeometry: "Fujifilm lens data in the file"
        case .fujifilmNoGeometry: "no Fujifilm lens data in the file"
        case .microFourThirds: "Micro Four Thirds lens data in the file"
        case .fixedLensCompact: "fixed-lens camera data in the file"
        case .sonyInterchangeable: "Sony interchangeable lens: Lightroom does not apply the camera's correction"
        case .nikonZRequired: "Nikon Z lens data (required)"
        case .nikonZOptional: "Nikon Z lens data (optional)"
        case .nikonZObservedBuiltIn: "Nikon Z lens data (Lightroom applies it on this camera)"
        case .nikonZObservedNone: "Nikon Z lens data that Lightroom does not apply on this camera"
        case .nikonZOff: "Nikon Z lens data switched off in the camera"
        case .nikonZNoData: "no Nikon Z lens data in the file"
        case .canonEOSRSupported: "Canon lens data in the file"
        case .canonEOSRObservedNone: "Canon lens data that Lightroom does not apply"
        case .dngOpcodeList3: "lens correction opcodes in the DNG"
        case .dngWithoutOpcodes: "no lens correction opcodes in the DNG"
        case .lightroomCameraSettings: "Lightroom used the camera's own lens profile"
        case .notCovered: "no built-in lens correction for this camera"
        }
    }
}

/// One policy result.
public struct EmbeddedLensDecision: Sendable, Hashable {
    public let rule: EmbeddedLensRule
    public let policy: Int
    /// Extra facts for the report (for example the Sony camera's own setting); never part of the recipe.
    public let note: String?

    public init(rule: EmbeddedLensRule, policy: Int, note: String? = nil) {
        self.rule = rule
        self.policy = policy
        self.note = note
    }

    public var enabled: Bool { rule.enabled }
    public var verified: Bool { rule.verified }
    public var recorded: BuiltInLensCorrection { BuiltInLensCorrection(self) }
}

/// The RAW container a file's bytes declare (read by our own parser; never the file name).
public enum RawContainerFormat: String, Sendable, Hashable {
    /// TIFF-structured with DNGVersion in IFD0.
    case dng
    /// Fujifilm RAF (`FUJIFILMCCD-RAW`).
    case raf
    /// Olympus/OM System ORF (TIFF with the `RO`/`RS`/`OR` magic).
    case orf
    /// Panasonic RW2 (TIFF with the `U` magic).
    case rw2
    /// Any other TIFF-structured RAW (ARW, NEF, CR2, PEF, …).
    case tiff
    /// ISO base media (CR3).
    case isobmff
    case unknown
}

/// The in-file facts the policy reads (ADR-101 item 2), parsed from the file's bytes by PhotoParsers'
/// `EmbeddedLensTagReader`. Absent facts are nil.
public struct EmbeddedLensFacts: Sendable, Hashable {
    /// One DNG opcode of OpcodeList3.
    public struct DNGOpcode: Sendable, Hashable {
        public let id: UInt32
        /// Flag bit 0 (DNG 1.6 §7): the opcode may be skipped.
        public let optional: Bool

        public init(id: UInt32, optional: Bool) {
            self.id = id
            self.optional = optional
        }

        /// WarpRectilinear (1), WarpFisheye (2), FixVignetteRadial (3), WarpRectilinear2 (14).
        public static let lensOpcodeIDs: Set<UInt32> = [1, 2, 3, 14]

        public var correctsLens: Bool { Self.lensOpcodeIDs.contains(id) }
    }

    public var format: RawContainerFormat
    /// Sony raw SubIFD tag 0x7036 DistortionCorrection: 0 Off, 1 Auto, 17 "Auto fixed by lens",
    /// 255 "No correction params available".
    public var sonyDistortionCorrection: Int?
    /// Nikon NEFInfo DistortionInfo byte 4: 0 no lens, 1 "On (Optional)", 2 Off, 3 "On (Required)".
    public var nikonDistortionCorrection: Int?
    /// Fujifilm FujiIFD 0xF00B GeometricDistortionParams: true when a coefficient is not 0, false when
    /// all are 0, nil when the tag is absent or unreadable.
    public var fujifilmGeometryNonZero: Bool?
    /// DNG OpcodeList3 of the main raw image (nil: no such tag).
    public var dngOpcodeList3: [DNGOpcode]?

    public init(
        format: RawContainerFormat = .unknown, sonyDistortionCorrection: Int? = nil, nikonDistortionCorrection: Int? = nil,
        fujifilmGeometryNonZero: Bool? = nil, dngOpcodeList3: [DNGOpcode]? = nil
    ) {
        self.format = format
        self.sonyDistortionCorrection = sonyDistortionCorrection
        self.nikonDistortionCorrection = nikonDistortionCorrection
        self.fujifilmGeometryNonZero = fujifilmGeometryNonZero
        self.dngOpcodeList3 = dngOpcodeList3
    }

    /// The camera's own Sony distortion setting as ExifTool names it, for the report.
    public var sonySettingName: String? {
        switch sonyDistortionCorrection {
        case 0?: "Off"
        case 1?: "Auto"
        case 17?: "Auto fixed by lens"
        case 255?: "No correction params available"
        case let other?: "\(other)"
        case nil: nil
        }
    }
}

/// ADR-101's versioned policy: which photos get built-in lens correction, so that the result follows
/// Lightroom Classic (ADR-098). Pure: make, model and the in-file facts in, one rule out.
///
/// v1 (ADR-101 item 2), first match wins:
/// 1. DNG: a non-optional warp/vignette opcode in OpcodeList3 → on; else off;
/// 2. Fujifilm RAF: non-zero geometric-distortion parameters → on; else off;
/// 3. fixed-lens compacts (Canon PowerShot, Sony DSC/ZV-1, Nikon COOLPIX, Panasonic LX/TZ/ZS/FZ/LF) → on;
/// 4. Micro Four Thirds (Panasonic RW2 other than the full-frame DC-S bodies, Olympus/OM System ORF) → on;
/// 5. Sony interchangeable-lens ARW → off, whatever the camera's own setting (Off, Auto, "Auto fixed by
///    lens", no parameters);
/// 6. Nikon Z: Required → on; Optional → on (unverified); Off or no data → off;
/// 7. Canon EOS R bodies Apple's decoder corrects (R5 Mark II) → on (unverified);
/// 8. everything else → off (Apple's decoder does not correct them, so nothing changes: the R7).
/// A Lightroom edit that names the "Camera Settings" lens profile turns it on (unverified, ADR-101.6).
///
/// **v2** (current; the batch-3 Lightroom observations) changes only rules 6, 7 and the profile name:
/// 6. Nikon Z: the observed bodies follow Lightroom — Z 50 → on, Z6III → off (both files carry "On (Optional)":
///    the tag does not separate them, so no tag rule is derived); other bodies: Required → on, Optional → on, both
///    unverified; Off or no data → off;
/// 7. Canon EOS R bodies Apple's decoder corrects (R5 Mark II) → **off** (Lightroom shows None, no built-in note);
/// and a Lightroom profile name "Built-in" (what its panel shows) turns it on like "Camera Settings" (unverified).
/// Every other rule is unchanged, so a v1 decision equals v2's except on those files.
///
/// **Versions (ADR-100.1).** A recipe records the policy that resolved it; a v1 recipe keeps its value until Update
/// to Current Process resolves it again with the current policy (``DevelopRecipe/needsEmbeddedLensPolicyUpdate``).
///
/// **Open question for ADR-101.4 (batch 3).** On the Sony A6000 with profile corrections ON, Lightroom applies the
/// Adobe profile AND shows "Built-in Lens Profile applied". Whether its built-in part adds anything to the profile
/// (and which components) is not measured. Unchanged here: Sony built-in stays off (measured with the profile off),
/// and a profile on a Sony file applies normally.
public enum EmbeddedLensPolicy {
    /// The current policy version (written into every resolved recipe).
    public static let currentVersion = 2
    /// The versions this build can resolve.
    public static let versions: ClosedRange<Int> = 1...2

    /// The inputs of one resolution.
    public struct Input: Sendable, Hashable {
        public var make: String?
        public var model: String?
        public var facts: EmbeddedLensFacts
        /// `crs:LensProfileName` of a Lightroom edit being imported (sidecar, catalog), else nil.
        public var lightroomLensProfileName: String?

        public init(make: String?, model: String?, facts: EmbeddedLensFacts, lightroomLensProfileName: String? = nil) {
            self.make = make
            self.model = model
            self.facts = facts
            self.lightroomLensProfileName = lightroomLensProfileName
        }
    }

    /// Canon EOS R bodies whose files Apple's decoder corrects (E-EMBEDDED-LENS survey, macOS 27.0.1).
    /// The EXIF model string exactly as the camera writes it.
    public static let canonEOSRSupportedModels: Set<String> = ["Canon EOS R5m2"]

    /// v2: Nikon Z bodies Lightroom was observed on (batch 3), by EXIF model upper-cased: true = it applies the
    /// built-in profile, false = it does not. The Optional tag is the same on both observed files.
    public static let nikonZObserved: [String: Bool] = ["NIKON Z 50": true, "NIKON Z6_3": false]

    /// The current policy (``currentVersion``), or an earlier one (`version` 1) for tests and provenance.
    public static func resolve(_ input: Input, version: Int = currentVersion) -> EmbeddedLensDecision {
        let version = min(max(version, versions.lowerBound), versions.upperBound)
        var decision = resolveFromFile(input, version: version)
        if let name = input.lightroomLensProfileName, isCameraSettingsProfile(name, version: version), !decision.enabled {
            decision = EmbeddedLensDecision(rule: .lightroomCameraSettings, policy: version, note: decision.note)
        }
        return decision
    }

    /// "Camera Settings" in a Lightroom lens profile name (ADR-101.6; unverified); v2 also "Built-in" (the name
    /// Lightroom's panel shows for a built-in profile, batch 3; whether its XMP writes it is not observed).
    public static func isCameraSettingsProfile(_ name: String, version: Int = currentVersion) -> Bool {
        if name.range(of: "Camera Settings", options: [.caseInsensitive]) != nil { return true }
        return version >= 2 && name.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("Built-in") == .orderedSame
    }

    static func resolveFromFile(_ input: Input, version: Int) -> EmbeddedLensDecision {
        let make = (input.make ?? "").trimmingCharacters(in: .whitespaces).uppercased()
        let model = (input.model ?? "").trimmingCharacters(in: .whitespaces)
        let upperModel = model.uppercased()
        let facts = input.facts
        func decide(_ rule: EmbeddedLensRule, _ note: String? = nil) -> EmbeddedLensDecision {
            EmbeddedLensDecision(rule: rule, policy: version, note: note)
        }
        // 1. DNG: the file's own opcodes decide (any make).
        if facts.format == .dng {
            let lens = (facts.dngOpcodeList3 ?? []).contains { $0.correctsLens && !$0.optional }
            return decide(lens ? .dngOpcodeList3 : .dngWithoutOpcodes)
        }
        // 2. Fujifilm RAF.
        if make.hasPrefix("FUJIFILM") || facts.format == .raf {
            return decide(facts.fujifilmGeometryNonZero == true ? .fujifilmGeometry : .fujifilmNoGeometry)
        }
        // 3. Fixed-lens compacts.
        if isFixedLensCompact(make: make, model: upperModel) { return decide(.fixedLensCompact) }
        // 4. Micro Four Thirds.
        if make.hasPrefix("PANASONIC") || (make.hasPrefix("LEICA") && facts.format == .rw2) {
            // The full-frame L-mount Lumix S bodies are not Micro Four Thirds.
            return decide(upperModel.hasPrefix("DC-S") ? .notCovered : .microFourThirds)
        }
        if make.hasPrefix("OLYMPUS") || make.hasPrefix("OM DIGITAL") || facts.format == .orf {
            return decide(.microFourThirds)
        }
        // 5. Sony interchangeable-lens ARW.
        if make.hasPrefix("SONY") {
            return decide(.sonyInterchangeable, facts.sonySettingName.map { "camera setting: \($0)" })
        }
        // 6. Nikon Z.
        if make.hasPrefix("NIKON"), isNikonZ(upperModel) {
            let note = facts.nikonDistortionCorrection.map { "camera data: \($0 == 3 ? "required" : $0 == 1 ? "optional" : $0 == 2 ? "off" : "none")" }
            // v2: Lightroom observed on this body (only when the file has distortion data to apply).
            if version >= 2, let observed = nikonZObserved[upperModel], facts.nikonDistortionCorrection == 1 || facts.nikonDistortionCorrection == 3 {
                return decide(observed ? .nikonZObservedBuiltIn : .nikonZObservedNone, note)
            }
            switch facts.nikonDistortionCorrection {
            case 3?: return decide(.nikonZRequired, note)
            case 1?: return decide(.nikonZOptional, note)
            case 2?: return decide(.nikonZOff, note)
            default: return decide(.nikonZNoData, note)
            }
        }
        // 7. Canon EOS R bodies Apple's decoder corrects.
        if make.hasPrefix("CANON"), canonEOSRSupportedModels.contains(model) {
            // v2: Lightroom shows None on the R5 II (batch 3): off.
            return decide(version >= 2 ? .canonEOSRObservedNone : .canonEOSRSupported)
        }
        // 8. Everything else.
        return decide(.notCovered)
    }

    /// Fixed-lens compacts by make and model (upper-cased).
    static func isFixedLensCompact(make: String, model: String) -> Bool {
        if make.hasPrefix("CANON") { return model.hasPrefix("CANON POWERSHOT") }
        if make.hasPrefix("SONY") { return model.hasPrefix("DSC-") || model.hasPrefix("ZV-1") }
        if make.hasPrefix("NIKON") { return model.hasPrefix("COOLPIX") || model.hasPrefix("NIKON COOLPIX") }
        if make.hasPrefix("PANASONIC") {
            return ["DMC-LX", "DC-LX", "DMC-TZ", "DC-TZ", "DMC-ZS", "DC-ZS", "DMC-FZ", "DC-FZ", "DMC-LF"].contains { model.hasPrefix($0) }
        }
        return false
    }

    /// "NIKON Z 50", "NIKON Z6_3", "NIKON Z f" (EXIF Model; upper-cased).
    static func isNikonZ(_ model: String) -> Bool {
        model.hasPrefix("NIKON Z") || model.hasPrefix("Z ")
    }
}

extension LensCorrectionState {
    /// ADR-101: the state a decode with `recorded` has. A recorded value replaces the provider's
    /// read-back default where the provider supports the control; without one (a recipe written before
    /// ADR-101) the read-back default stays, as before. A provider that does not support the control
    /// corrects nothing either way.
    public func effective(recorded: Bool?) -> LensCorrectionState {
        guard supported, let recorded else { return self }
        return LensCorrectionState(supported: true, enabled: recorded)
    }

    /// The decoder corrects the lens with this state.
    public var corrects: Bool { supported && enabled }
}

extension DevelopRecipe {
    /// ADR-101: the same recipe (every operation value, pin, accepted artifacts, graph version) with
    /// another recorded built-in lens correction. Update to Current Process writes the current policy's
    /// decision this way; a rendered recipe is returned unchanged.
    public func with(builtInLensCorrection value: BuiltInLensCorrection?) -> DevelopRecipe {
        let config = providerConfig.with(builtInLensCorrection: value)
        guard config != providerConfig else { return self }
        return DevelopRecipe(
            sourceAssetID: sourceAssetID, providerConfig: config, exposure: exposure, acceptedArtifacts: acceptedArtifacts, graphVersion: graphVersion
        ).with(values: values)
    }

    /// ADR-100.1 for ADR-101: true when the recipe's built-in lens correction was not resolved by the
    /// current policy (nothing recorded, or an older policy): Update to Current Process would resolve it.
    public var needsEmbeddedLensPolicyUpdate: Bool {
        guard !providerConfig.isRendered else { return false }
        return (providerConfig.builtInLensCorrection?.policy ?? 0) < EmbeddedLensPolicy.currentVersion
    }
}

// MARK: ADR-101.4 — per component, the built-in correction or a profile, never both

extension BuiltInLensCorrection {
    /// The components Apple's built-in switch corrects (ADR-101.4): distortion, and lateral chromatic
    /// aberration until that is measured (E-EMBEDDED-LENS left it undetermined). Its vignetting is
    /// unchanged (≤ 0.03 stop), so a profile's vignetting stays the photo's to apply.
    ///
    /// Open question (batch 3): with profile corrections ON on a Sony A6000 (built-in off by policy), Lightroom applies
    /// the Adobe profile and still shows "Built-in Lens Profile applied"; what its built-in part contributes next to a
    /// profile is not measured. Until it is, a policy-off file's profile applies every component, as here.
    public static let coveredComponents: Set<LensComponent> = [.distortion, .chromaticAberration]
}

extension LensCorrectionState {
    /// The components the decoder's built-in correction covers in this state (none when it does not correct).
    public var builtInCoveredComponents: Set<LensComponent> { corrects ? BuiltInLensCorrection.coveredComponents : [] }
}

extension LensProfileResolution {
    /// The same resolution without `components`' terms (and their outside-range flags): the profile part a photo
    /// whose built-in correction covers them may still apply (ADR-101.4). Unchanged when nothing is removed.
    public func excluding(_ components: Set<LensComponent>) -> LensProfileResolution {
        guard components.contains(where: has) else { return self }
        let dropped: Set<LensResolutionFlag> = Set(components.map { component in
            switch component {
            case .distortion: .distortionOutsideCalibratedRange
            case .vignetting: .vignettingOutsideCalibratedRange
            case .chromaticAberration: .chromaticAberrationOutsideCalibratedRange
            }
        })
        // Removing terms keeps every check the initializer makes (ranges, one model family), so it cannot throw.
        return (try? LensProfileResolution(
            centerX: centerX, centerY: centerY, distortion: components.contains(.distortion) ? nil : distortion,
            tca: components.contains(.chromaticAberration) ? nil : tca, vignetting: components.contains(.vignetting) ? nil : vignetting,
            flags: flags.filter { !dropped.contains($0) }, imageCrop: imageCrop, orientation: orientation, realFocal: realFocal
        )) ?? self
    }

    /// Whether any component has terms.
    public var hasAnyComponent: Bool { LensComponent.allCases.contains(where: has) }
}

extension LensAssignment {
    /// ADR-101.4: the assignment for a photo whose built-in correction covers `components`: the profile is kept
    /// (provenance), its terms for those components are left out, so only the others (vignetting) render.
    public func excluding(_ components: Set<LensComponent>) -> LensAssignment {
        guard !components.isEmpty, let resolved else { return self }
        return LensAssignment(profile: profile, resolved: resolved.excluding(components), selection: selection, shot: shot)
    }

    /// True when the assignment resolves at least one component.
    public var resolvesAnyComponent: Bool { resolved?.hasAnyComponent ?? false }
}

/// ADR-101.4 for every writer of a lens profile (Enable Profile Corrections, Apply Lens Defaults, rules, Assign Lens…,
/// a re-resolution, a Lightroom import): with built-in correction on, the profile applies every component except the
/// ones the built-in correction covers (distortion and lateral CA); with it off, every component.
public enum BuiltInLensProfileRule {
    /// The components to leave out for a photo whose decoder reads back `decoder` and whose recipe records `recorded`
    /// (nil: an earlier process, the decoder's default decides).
    public static func covered(decoder: LensCorrectionState, recorded: BuiltInLensCorrection?) -> Set<LensComponent> {
        decoder.effective(recorded: recorded?.enabled).builtInCoveredComponents
    }

    /// The assignment to write, or nil when nothing of a resolved profile is left once `covered` is removed (the photo
    /// then keeps its look, reported as "the decoder corrects the lens"). An assignment that resolves nothing (no focal
    /// length, an unsupported model) is returned as it is: the profile is stored and the status says why.
    public static func profilePart(_ assignment: LensAssignment, covered: Set<LensComponent>) -> LensAssignment? {
        let part = assignment.excluding(covered)
        if !covered.isEmpty, assignment.resolvesAnyComponent, !part.resolvesAnyComponent { return nil }
        return part
    }
}
