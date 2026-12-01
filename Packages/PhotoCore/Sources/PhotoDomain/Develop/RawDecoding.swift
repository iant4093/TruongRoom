import Foundation

/// Why a RAW provider cannot decode a file (Tier C, document 11; S04 brief section 2.6).
/// Each maps to `unsupportedFormat` and an explicit "unsupported" state, never a black frame.
public enum RawUnsupportedReason: String, Sendable, Hashable, Codable {
    /// The provider's initializer returned nil.
    case providerRejectedFile
    /// The provider offers no decoder version for the file.
    case noDecoderVersion
    /// The provider's native size is outside 1…131072.
    case invalidNativeSize
    /// The provider produced no image, or a 0×0 image.
    case emptyOutput

    // Rendered (non-RAW) files, reported by the ImageIO rendered provider (ADR-047; S19 brief
    // section 5.5). Each is an explicit Develop "Unsupported" state with its own reason.
    /// A recognized format that is not a supported source format.
    case renderedFormatAVIF
    case renderedFormatJPEGXL
    case renderedFormatWebP
    case renderedFormatGIF
    case renderedFormatBMP
    case renderedFormatPSD
    /// Any other non-RAW image type.
    case renderedFormatOther
    case renderedCMYK
    case renderedLab
    /// A color model other than RGB or gray, or none declared.
    case renderedColorModel
    case renderedIndexedColor
    /// The file declares an alpha channel (document 20: transparent inputs are rejected until
    /// the graph implements an alpha convention; never silently flattened, C19-5).
    case renderedTransparency
    case renderedFloatSamples
    /// Bits per component outside 1…16, or not declared.
    case renderedBitDepth
    /// More than 268,435,456 declared pixels: refused before any decode.
    case renderedTooManyPixels
    /// The decode estimate exceeds what this Mac can ever admit: refused before any decode.
    case renderedOverMemoryEstimate
    /// A declared dimension is missing or outside 1…131072.
    case renderedInvalidSize
    /// ImageIO cannot read the container or the image header, or produced no image.
    case renderedUndecodable

    /// True for the reasons the rendered provider reports (the others are RAW Tier C reasons).
    public var isRenderedReason: Bool {
        switch self {
        case .providerRejectedFile, .noDecoderVersion, .invalidNativeSize, .emptyOutput: false
        case .renderedFormatAVIF, .renderedFormatJPEGXL, .renderedFormatWebP, .renderedFormatGIF, .renderedFormatBMP,
             .renderedFormatPSD, .renderedFormatOther, .renderedCMYK, .renderedLab, .renderedColorModel, .renderedIndexedColor,
             .renderedTransparency, .renderedFloatSamples, .renderedBitDepth, .renderedTooManyPixels,
             .renderedOverMemoryEstimate, .renderedInvalidSize, .renderedUndecodable: true
        }
    }
}

/// Whether a source decodes with the provider.
public enum RawDecodability: Sendable, Hashable {
    case decodable
    case unsupported(RawUnsupportedReason)

    public var isDecodable: Bool { self == .decodable }
}

/// Who applied one optical correction component (document 27 Q02/S17 vocabulary).
public enum CorrectionComponentState: String, Sendable, Hashable, Codable {
    case decoderApplied
    case graphApplied
    case notApplied
    /// No evidence either way. `lensCorrectionSupported=false` does not prove that no hidden
    /// or baked correction exists (document 20).
    case unknown
}

/// Per-component correction state (distortion, vignette, transverse chromatic aberration).
public struct CorrectionStatus: Sendable, Hashable, Codable {
    public let distortion: CorrectionComponentState
    public let vignette: CorrectionComponentState
    public let chromaticAberration: CorrectionComponentState
    /// True only when the components were individually established; a provider that
    /// applies "lens correction" as a whole leaves this false.
    public let componentsVerified: Bool

    public init(distortion: CorrectionComponentState, vignette: CorrectionComponentState,
                chromaticAberration: CorrectionComponentState, componentsVerified: Bool) {
        self.distortion = distortion
        self.vignette = vignette
        self.chromaticAberration = chromaticAberration
        self.componentsVerified = componentsVerified
    }

    public static let unknown = CorrectionStatus(distortion: .unknown, vignette: .unknown, chromaticAberration: .unknown, componentsVerified: false)
    /// The provider applies its own correction as a whole (Tier B bodies Apple corrects):
    /// recorded so S17 never corrects twice.
    public static let decoderAppliedComponentsUnknown = CorrectionStatus(
        distortion: .decoderApplied, vignette: .decoderApplied, chromaticAberration: .decoderApplied, componentsVerified: false
    )

    /// The S04 rule (brief section 2.5): provider correction supported and enabled by its
    /// default → decoder applied (components unknown); otherwise every component unknown.
    public static func from(_ lens: LensCorrectionState) -> CorrectionStatus {
        lens.supported && lens.enabled ? .decoderAppliedComponentsUnknown : .unknown
    }
}

/// The provider's lens-correction control, as read back from a fresh decoder instance.
public struct LensCorrectionState: Sendable, Hashable, Codable {
    public let supported: Bool
    public let enabled: Bool

    public init(supported: Bool, enabled: Bool) {
        self.supported = supported
        self.enabled = enabled
    }
}

/// One provider control and the default value it reported. Every control is set
/// explicitly to this value before decoding (document 20: never assume zero is untouched).
public struct ProviderControl: Sendable, Hashable, Codable, Comparable {
    public let name: String
    public let supported: Bool
    public let value: Double

    public init(name: String, supported: Bool, value: Double) {
        self.name = name
        self.supported = supported
        self.value = value
    }

    public static func < (lhs: ProviderControl, rhs: ProviderControl) -> Bool { lhs.name < rhs.name }
}

/// What `RawProvider.inspect` reports about one source (document 20 `inspect`).
public struct RawInspection: Sendable, Hashable {
    public let providerID: String
    public let supportedDecoderVersions: [String]
    /// The decoder a fresh instance selects by default ("providerDefault" resolves to this).
    public let defaultDecoderVersion: String
    /// Unoriented provider size.
    public let nativeWidth: Int
    public let nativeHeight: Int
    /// The orientation the provider read from the file (1…8).
    public let providerOrientation: Int
    /// Whether the model appears in Apple's supported-camera list. Informational only:
    /// the list does not predict decoding (Q13).
    public let cameraModelListed: Bool?
    /// Every control with its read-back default, sorted by name.
    public let controls: [ProviderControl]
    public let lensCorrection: LensCorrectionState
    public let correctionStatus: CorrectionStatus
    public let decodability: RawDecodability
    /// S04b: the decoder version this inspection's controls, sizes and lens state were read back
    /// with (the instance's `decoderVersion` after it was set, read again). It equals
    /// ``defaultDecoderVersion`` for a fresh instance; it is the recipe's pinned version for an
    /// inspection of a pinned decoder that is not the default (`RawProvider.inspect(_:decoderVersion:)`).
    /// ``DecodeConfig`` decodes with this version.
    public let readBackDecoderVersion: String
    /// Present only when the rendered-format provider inspected the source (S19d-1): the
    /// file's format, depth, color profile and notes. nil for RAW providers.
    public let rendered: RenderedSourceFacts?

    public init(
        providerID: String, supportedDecoderVersions: [String], defaultDecoderVersion: String, nativeWidth: Int,
        nativeHeight: Int, providerOrientation: Int, cameraModelListed: Bool?, controls: [ProviderControl],
        lensCorrection: LensCorrectionState, decodability: RawDecodability, readBackDecoderVersion: String? = nil,
        rendered: RenderedSourceFacts? = nil
    ) {
        self.providerID = providerID
        self.supportedDecoderVersions = supportedDecoderVersions
        self.defaultDecoderVersion = defaultDecoderVersion
        self.readBackDecoderVersion = readBackDecoderVersion ?? defaultDecoderVersion
        self.nativeWidth = nativeWidth
        self.nativeHeight = nativeHeight
        self.providerOrientation = providerOrientation
        self.cameraModelListed = cameraModelListed
        self.controls = controls.sorted()
        self.lensCorrection = lensCorrection
        self.correctionStatus = CorrectionStatus.from(lensCorrection)
        self.decodability = decodability
        self.rendered = rendered
    }

    /// The rendered-format provider inspected this source (a JPEG, HEIC/HEIF, TIFF or PNG file).
    public var isRenderedSource: Bool { providerID == RenderedProviderIdentity.providerID }

    public func control(_ name: String) -> ProviderControl? {
        controls.first { $0.name == name }
    }
}

/// The complete, explicit provider configuration of one decode (document 20 `DecodeConfig`;
/// S04 brief section 2.2). Its encoded bytes (sorted keys) are hashed into every cache key.
/// The scale of a particular decode is a separate key component.
///
/// S08: provider-stage operations (white balance; S13: provider noise reduction) are recorded
/// as ``overrides`` next to the read-back defaults in ``controls``, which stay as inspected.
/// A decode sets every supported control to its override when there is one and to its
/// read-back default otherwise (``effectiveValue(_:)``).
public struct DecodeConfig: Sendable, Hashable, Encodable {
    /// Version of the adapter's control policy; part of every key. 1: S04's "set every control
    /// to its read-back default". 2 (S08): the same, with the recorded ``overrides`` applied on
    /// top (an empty set decodes the same pixels as policy 1).
    ///
    /// S13 does **not** raise it: noise-reduction overrides are new entries of ``overrides``
    /// (recorded in Lightroom's 0…100 and converted by ``effectiveValue(_:)`` with the anchored
    /// mapping), so no configuration that existed before S13 changes its bytes or its hash, and no
    /// cached surface or preview is invalidated. A later change of the mapping itself (its
    /// anchors or the provider maximum) must raise this number.
    public static let adapterPolicyVersion = 2
    public static let providerWorkingSpace = "default-extended-linear-sRGB"
    public static let graphWorkingSpace = "extended-linear-rec2020"

    public let sourceHash: SHA256Digest
    public let providerID: String
    public let adapterPolicyVersion: Int
    /// "providerDefault" resolved at render time (D4-2); the baseline is never rewritten.
    /// S04b: a recipe's pinned decoder when it is offered and is not the default (the
    /// inspection's ``RawInspection/readBackDecoderVersion``; `decoderSelection` "pinned").
    public let decoderVersion: String
    public let decoderSelection: String
    /// `sysctl kern.osversion`: OS updates can change decoding without a version change.
    public let osRawIdentity: String
    /// The orientation our transform applies (the catalog's `assets.orientation`).
    public let orientation: Int
    /// What the provider reported; it is reset to 1 before decoding.
    public let providerOrientation: Int
    public let controls: [ProviderControl]
    public let lensCorrection: LensCorrectionState
    public let draftMode: Bool
    public let providerWorkingSpace: String
    public let graphWorkingSpace: String
    /// S08: the controls a recipe's provider-stage operations replace (empty: As Shot and the
    /// provider defaults). Encoded as an object, `{}` when empty.
    public let overrides: ProviderOverrides
    /// ADR-101: the recipe's recorded built-in lens correction (``RecipeProviderConfig/builtInLensCorrection``),
    /// set explicitly on the decoder whenever the provider supports the control. nil for a recipe that
    /// records none (written before ADR-101): the key is then absent, so such a configuration keeps its
    /// bytes, hash and cached surfaces and decodes with the read-back default exactly as before (ADR-100.1).
    ///
    /// ``adapterPolicyVersion`` is deliberately **not** raised (the S13 precedent): a recorded value is a new
    /// key, so only configurations that carry one get new bytes; the process version of the decision is the
    /// recipe's ``BuiltInLensCorrection/policy``.
    public let builtInLensCorrection: Bool?
    /// ADR-140 (plan §5.1, §5.5): ``sceneTapToken`` on a scene-tap configuration (``sceneTap``), nil on every other
    /// configuration. nil is not encoded, so no configuration that existed before ADR-140 changes its bytes, hash or
    /// cached surfaces, and ``adapterPolicyVersion`` is not raised (the S13 and ADR-101 precedent).
    public let sceneTapVersion: String?

    public init(
        sourceHash: SHA256Digest, inspection: RawInspection, decoderSelection: String, osRawIdentity: String,
        orientation: Int
    ) {
        self.sourceHash = sourceHash
        providerID = inspection.providerID
        adapterPolicyVersion = Self.adapterPolicyVersion
        // S04b: the version the inspection read back (the default for a fresh instance, so every
        // configuration that existed before S04b keeps its bytes and hash).
        decoderVersion = inspection.readBackDecoderVersion
        self.decoderSelection = decoderSelection
        self.osRawIdentity = osRawIdentity
        self.orientation = orientation
        providerOrientation = inspection.providerOrientation
        controls = inspection.controls
        lensCorrection = inspection.lensCorrection
        draftMode = false
        providerWorkingSpace = Self.providerWorkingSpace
        graphWorkingSpace = Self.graphWorkingSpace
        overrides = .none
        builtInLensCorrection = nil
        sceneTapVersion = nil
    }

    /// The same configuration with another override set.
    private init(_ base: DecodeConfig, overrides: ProviderOverrides) {
        self.init(base, overrides: overrides, builtInLensCorrection: base.builtInLensCorrection)
    }

    private init(_ base: DecodeConfig, overrides: ProviderOverrides, builtInLensCorrection: Bool?) {
        self.init(base, overrides: overrides, builtInLensCorrection: builtInLensCorrection, sceneTapVersion: base.sceneTapVersion)
    }

    private init(_ base: DecodeConfig, overrides: ProviderOverrides, builtInLensCorrection: Bool?, sceneTapVersion: String?) {
        sourceHash = base.sourceHash
        providerID = base.providerID
        adapterPolicyVersion = base.adapterPolicyVersion
        decoderVersion = base.decoderVersion
        decoderSelection = base.decoderSelection
        osRawIdentity = base.osRawIdentity
        orientation = base.orientation
        providerOrientation = base.providerOrientation
        controls = base.controls
        lensCorrection = base.lensCorrection
        draftMode = base.draftMode
        providerWorkingSpace = base.providerWorkingSpace
        graphWorkingSpace = base.graphWorkingSpace
        self.overrides = overrides
        self.builtInLensCorrection = builtInLensCorrection
        self.sceneTapVersion = sceneTapVersion
    }

    /// ADR-101: this configuration with the recipe's recorded built-in lens correction (nil: none recorded,
    /// the configuration as inspected). Overrides and every other field are kept.
    public func with(builtInLensCorrection value: Bool?) -> DecodeConfig {
        value == builtInLensCorrection ? self : DecodeConfig(self, overrides: overrides, builtInLensCorrection: value)
    }

    /// The provider control that switches built-in lens correction (the RAW filter's `isLensCorrectionEnabled`, used only in PhotoImaging/RAW).
    public static let lensCorrectionControl = "lensCorrection"

    /// ADR-101: the lens-correction state this configuration decodes with: the recorded value where the
    /// provider supports the control, else the read-back state (``lensCorrection``).
    public var effectiveLensCorrection: LensCorrectionState {
        lensCorrection.effective(recorded: builtInLensCorrection)
    }

    public func control(_ name: String) -> ProviderControl? {
        controls.first { $0.name == name }
    }

    // MARK: ADR-140 scene tap

    /// The identity token of the scene tap (plan §5.5): in the scene-tap configuration's bytes, so its hash, cache keys
    /// and provenance differ from the render's. A change of what the scene tap is (its controls, its decoders) raises it.
    public static let sceneTapToken = "sceneTap/1"
    /// The provider controls the scene tap replaces, with the value it decodes with: Apple's tone boost off and gamut
    /// mapping off (tone v5 RUN-REPORT §1: that output equals the `linearSpaceFilter` input, unclipped).
    public static let sceneTapControls: [(name: String, value: Double)] = [("boostAmount", 0), ("gamutMapping", 0)]
    /// The decoders whose scene data the scene stage reads (plan §4.1: κ and b are decoder-8 measurements). Any other
    /// decoder has no scene tap; the scene stage then takes its labelled oracle form (ADR-140 item 3).
    public static let sceneTapDecoderVersions: Set<String> = ["8"]

    /// True for a scene-tap configuration.
    public var isSceneTap: Bool { sceneTapVersion != nil }

    /// ADR-140 item 3: the scene tap's decode configuration: this configuration (decoder pin, white balance, noise
    /// reduction, built-in lens correction, highlight recovery, orientation, every other control) with `boostAmount` 0
    /// and gamut mapping off, carrying ``sceneTapToken``. nil when the source has no scene data: a rendered file (its
    /// provider reports neither control), a provider that does not support either control, or a decoder outside
    /// ``sceneTapDecoderVersions``. A scene-tap configuration returns itself.
    public var sceneTap: DecodeConfig? {
        if isSceneTap { return self }
        guard Self.sceneTapDecoderVersions.contains(decoderVersion),
              Self.sceneTapControls.allSatisfy({ control($0.name)?.supported == true })
        else { return nil }
        return DecodeConfig(self, overrides: overrides, builtInLensCorrection: builtInLensCorrection, sceneTapVersion: Self.sceneTapToken)
    }

    /// This configuration with exactly `overrides` (replacing any it had). Refused, never
    /// skipped: an override of a control the provider did not report as supported throws
    /// `unsupportedOperation` (a rendered file has no kelvin white balance), a non-finite value
    /// `invalidInput`. The read-back defaults in ``controls`` are unchanged.
    public func applying(_ overrides: ProviderOverrides) throws(PhotoError) -> DecodeConfig {
        guard overrides != self.overrides else { return self }
        for control in overrides.controls {
            // S13: the same decision as `RawInspection.supports` / `noiseReductionSupport`, with
            // this configuration's decoder: the one that renders the photo.
            let decision = control.decision(reported: self.control(control.rawValue), renderingDecoder: decoderVersion)
            guard decision != .notReported else {
                // INT-2: a recipe that carries a RAW-only row for a rendered file stays refused, and
                // the message says why in the words the rows use (without "/", which the diagnostic sanitizer reads as a path).
                let rendered = providerID == RenderedProviderIdentity.providerID ? " (\(RenderedProviderIdentity.rawOnlyDiagnosticReason))" : ""
                throw PhotoError(.unsupportedOperation, detail: .operationRefused(operation: control.operation.operationID),
                                 retryability: .permanent,
                                 safeDiagnostic: "\(Self.overrideUnsupportedDiagnostic): \(control.rawValue)\(rendered)")
            }
            guard overrides[control]?.isFinite == true else {
                throw PhotoError(.invalidInput, safeDiagnostic: "provider override \(control.rawValue) is not a finite number")
            }
            // S13: a control enabled for some provider decoders only (Luminance noise reduction:
            // decoder 8, ADR-060 item 2) is refused for any other decoder that renders the photo.
            guard decision != .decoderExcluded else {
                throw PhotoError(.unsupportedOperation, detail: .operationRefused(operation: control.operation.operationID),
                                 retryability: .permanent,
                                 safeDiagnostic: "\(Self.overrideUnsupportedDiagnostic): \(control.rawValue) with decoder \(decoderVersion)")
            }
            guard let value = overrides[control], control.isValid(value) else {
                throw PhotoError(.invalidInput, safeDiagnostic: "provider override \(control.rawValue) is outside its range")
            }
        }
        return DecodeConfig(self, overrides: overrides)
    }

    /// The phrase of the refusal above (Develop's coverage line recognizes it).
    public static let overrideUnsupportedDiagnostic = "this file's decoder cannot apply a setting of the photo's edits"

    /// The value the adapter sets for a supported control: its override, else its read-back
    /// default; nil for a control the provider does not support (never set).
    public func effectiveValue(_ name: String) -> Double? {
        guard let control = control(name), control.supported else { return nil }
        // ADR-140: a scene-tap configuration decodes with the scene tap's values for its controls.
        if isSceneTap, let scene = Self.sceneTapControls.first(where: { $0.name == name }) { return scene.value }
        // ADR-101: the recorded built-in lens correction replaces the read-back default.
        if name == Self.lensCorrectionControl, let recorded = builtInLensCorrection { return recorded ? 1 : 0 }
        guard let override = overrides.value(named: name) else { return control.value }
        // S13: an anchored override (noise reduction, Lightroom's 0…100) becomes the provider's
        // amount here, from the control's read-back default; a white balance override is the
        // provider's number already.
        return ProviderOverrides.Control(rawValue: name)?.providerValue(override: override, readBack: control.value) ?? override
    }

    /// UTF-8 JSON with sorted keys; throws `invalidInput` on a non-finite control value.
    public func encoded() throws(PhotoError) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.nonConformingFloatEncodingStrategy = .throw
        do {
            return try encoder.encode(self)
        } catch {
            throw PhotoError(.invalidInput, safeDiagnostic: "decode configuration is not encodable (non-finite control value)")
        }
    }
}

/// Everything the Develop path knows about one source after inspection.
public struct SourceInspection: Sendable, Hashable {
    public let inspection: RawInspection
    /// Present only for decodable sources.
    public let config: DecodeConfig?
    /// SHA-256 of `config.encoded()`.
    public let configHash: SHA256Digest?
    /// ADR-101: the lens-correction state the photo decodes with (its configuration's, which carries the
    /// recipe's recorded value), else the provider's read-back state.
    public var effectiveLensCorrection: LensCorrectionState {
        config?.effectiveLensCorrection ?? inspection.lensCorrection
    }
    /// The catalog's metadata-declared unoriented size differs from the provider's (C-6):
    /// reported, never overwritten (D4-16).
    public let declaredSizeMismatch: Bool
    /// The file header's orientation differs from the provider's (rendered with the
    /// catalog value; D4-13).
    public let orientationMismatch: Bool
    /// S04b: the recipe pins this decoder version and the provider no longer offers it for the
    /// file (or its read-back differed from the pin). `config` is then nil, so nothing decodes:
    /// there is never a silent fallback to another decoder (WF-05). Nil otherwise.
    public let unavailableDecoder: String?

    public init(inspection: RawInspection, config: DecodeConfig?, configHash: SHA256Digest?,
                declaredSizeMismatch: Bool, orientationMismatch: Bool, unavailableDecoder: String? = nil) {
        self.inspection = inspection
        self.config = config
        self.configHash = configHash
        self.declaredSizeMismatch = declaredSizeMismatch
        self.orientationMismatch = orientationMismatch
        self.unavailableDecoder = unavailableDecoder
    }
}
