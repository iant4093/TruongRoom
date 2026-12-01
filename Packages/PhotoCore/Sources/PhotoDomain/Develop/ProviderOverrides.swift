import Foundation

/// The provider controls a recipe operation replaces at decode time (S08; document 20
/// `DecodeConfig`; S10–S15 brief section 3 "Provider override: S08, used by S13").
///
/// A provider-stage operation is not a graph node. Its values become entries here; the decode
/// configuration records them next to the read-back defaults (``DecodeConfig/overrides``), so
/// the configuration hash, and with it the materialized-surface key, changes with every value,
/// while the defaults stay recorded.
///
/// **Units.** A white balance override is the provider's own number. A noise-reduction override
/// (S13) is recorded in Lightroom's 0…100 and converted at decode time by the anchored mapping
/// (``Control/anchor``, ``NoiseReductionMapping``), because the mapping needs the file's read-back
/// default, which only the decode configuration has. Either way the configuration bytes, and so
/// every key, change with every value.
///
/// **Adding a provider-stage operation** (S13: provider noise reduction, sharpening under P-A):
/// 1. one `case` in ``Control`` (the provider control's name, exactly as inspection reports it);
/// 2. one line in ``DevelopValues/providerOverrides`` that maps the operation's values to it;
/// 3. one line in the adapter's `applyOverridableControls` when the control needs an order.
/// Nothing else changes: the keys, the drag-preview path, export, previews and the capability
/// question (``RawInspection/supports(_:)``) all read this one structure.
///
/// Only the controls listed in ``Control`` can ever be overridden: tone, exposure and boost
/// controls stay at their read-back defaults (document 20).
public struct ProviderOverrides: Sendable, Hashable, Encodable, CustomStringConvertible {
    /// An overridable provider control. The raw value is the control's name in
    /// ``RawInspection/controls`` and ``DecodeConfig/controls``.
    public enum Control: String, Sendable, Hashable, CaseIterable, Codable, Comparable {
        /// S08: kelvin on the provider's scale.
        case neutralTemperature
        /// S08: tint on the provider's scale (+ is magenta).
        case neutralTint
        /// S13: Color noise reduction. **Anchored**: the override is Lightroom's 0…100 (see ``anchor``).
        case colorNoiseReductionAmount
        /// S13: Luminance Contrast of the noise reduction. Anchored.
        case contrastAmount
        /// S13: Luminance noise reduction. Anchored; provider decoder 8 only (ADR-060 item 2).
        case luminanceNoiseReductionAmount

        public static func < (lhs: Control, rhs: Control) -> Bool { lhs.rawValue < rhs.rawValue }

        /// S13: for an **anchored** control, the override is recorded in its recipe operation's own
        /// units (Lightroom's 0…100) and this is the Lightroom default it is anchored at: the
        /// decode converts it with the control's read-back default (``providerValue(override:readBack:)``),
        /// which only the decode configuration knows. nil: the override is already the provider's
        /// number (white balance).
        public var anchor: Int? {
            switch self {
            case .neutralTemperature, .neutralTint: nil
            case .colorNoiseReductionAmount: NoiseReductionField.color.defaultValue
            case .contrastAmount: NoiseReductionField.luminanceContrast.defaultValue
            case .luminanceNoiseReductionAmount: NoiseReductionField.luminance.defaultValue
            }
        }

        /// S13: the provider decoders the control may be overridden with; nil: any decoder. The
        /// rule keys on the decoder version read back for the file, never on a file extension.
        public var decoderVersions: Set<String>? {
            switch self {
            case .luminanceNoiseReductionAmount: ["8"]
            case .neutralTemperature, .neutralTint, .colorNoiseReductionAmount, .contrastAmount: nil
            }
        }

        /// The recipe operation this control belongs to (S08 review: a refusal names it).
        public var operation: RecipeOperationKind {
            switch self {
            case .neutralTemperature, .neutralTint: .whiteBalance
            case .colorNoiseReductionAmount, .contrastAmount, .luminanceNoiseReductionAmount: .noiseReduction
            }
        }

        public func isApplicable(decoderVersion: String) -> Bool {
            decoderVersions?.contains(decoderVersion) ?? true
        }

        /// **The** decision whether this override can be applied to one photo (S13; orchestrator
        /// ruling 2026-10-02): the provider reported the control as supported with a finite
        /// read-back default, and the control is enabled for the decoder that **renders** the
        /// photo (the recipe's pinned decoder, else the one the provider resolves for the file:
        /// ``RawInspection/renderingDecoder(for:)``), never the OS default of a pinned photo.
        /// `RawInspection.supports`, `RawInspection.noiseReductionSupport` and
        /// `DecodeConfig.applying` all answer through this one function.
        public func decision(reported: ProviderControl?, renderingDecoder: String) -> ProviderOverrideDecision {
            guard let reported, reported.supported, reported.value.isFinite else { return .notReported }
            guard isApplicable(decoderVersion: renderingDecoder) else { return .decoderExcluded }
            return .applicable
        }

        /// Whether `value` is a valid override of this control (finite; an anchored one inside 0…100).
        public func isValid(_ value: Double) -> Bool {
            guard value.isFinite else { return false }
            guard anchor != nil else { return true }
            return value >= 0 && value <= Double(NoiseReductionMapping.sliderMaximum) && value == value.rounded()
        }

        /// The number the adapter sets on the provider for an override, given the control's
        /// read-back default: the override itself, or the anchored mapping of it.
        public func providerValue(override: Double, readBack: Double) -> Double {
            guard let anchor else { return override }
            return NoiseReductionMapping.providerValue(Int(override.rounded()), defaultValue: anchor, readBack: readBack)
        }
    }

    private var values: [Control: Double]

    public init() {
        values = [:]
    }

    /// No override: every control keeps its read-back default (As Shot, provider defaults).
    public static let none = ProviderOverrides()

    public var isEmpty: Bool { values.isEmpty }

    /// The overridden controls, sorted by name.
    public var controls: [Control] { values.keys.sorted() }

    /// The recipe operations these overrides come from, each once, in canonical graph order.
    public var operations: [RecipeOperationKind] { Array(Set(controls.map(\.operation))).sorted() }

    /// The refusal of these overrides by a provider that has none of them: `unsupportedOperation`
    /// naming the first operation (S08 review).
    public func refusedBy(_ diagnostic: String) -> PhotoError {
        PhotoError(.unsupportedOperation, detail: operations.first.map { .operationRefused(operation: $0.operationID) },
                   retryability: .permanent, safeDiagnostic: diagnostic)
    }

    public subscript(control: Control) -> Double? {
        get { values[control] }
        set { values[control] = newValue }
    }

    /// The override of a control by its inspection name; nil when it is not overridden (or not
    /// an overridable control).
    public func value(named name: String) -> Double? {
        Control(rawValue: name).flatMap { values[$0] }
    }

    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }

        init(_ name: String) { stringValue = name }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    /// `{"neutralTemperature":5300,"neutralTint":16}` (an empty object for no override); the
    /// encoder sorts the keys.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        for control in controls {
            try container.encode(values[control] ?? 0, forKey: Key(control.rawValue))
        }
    }

    public var description: String {
        isEmpty ? "none" : controls.map { "\($0.rawValue)=\(values[$0] ?? 0)" }.joined(separator: " ")
    }
}

extension DevelopValues {
    /// The decode-time overrides of these values: one line per provider-stage operation. An
    /// operation at identity contributes nothing, so `DevelopValues()` decodes exactly as before
    /// S08.
    public var providerOverrides: ProviderOverrides {
        var overrides = ProviderOverrides.none
        // whiteBalance — S08 (temperature first, then tint: the order the adapter sets them in).
        if let explicit = whiteBalance.explicit {
            overrides[.neutralTemperature] = Double(explicit.temperature)
            overrides[.neutralTint] = Double(explicit.tint)
        }
        // noiseReduction — S13 (each changed field, in Lightroom's 0…100; anchored at decode time)
        noiseReduction.addOverrides(to: &overrides)
        return overrides
    }
}

/// The outcome of ``ProviderOverrides/Control/decision(reported:renderingDecoder:)``.
public enum ProviderOverrideDecision: Sendable, Hashable {
    case applicable
    /// The provider did not report the control as supported (or its read-back is not finite).
    case notReported
    /// The control is not enabled for the decoder that renders the photo (Luminance NR: 8 only).
    case decoderExcluded
}

/// Whether a source's provider can apply a white-balance override, with the reason when not.
public enum WhiteBalanceSupport: Sendable, Hashable {
    case supported
    case unsupported(reason: String)

    public var isSupported: Bool { self == .supported }

    public var reason: String? {
        if case .unsupported(let reason) = self { return reason }
        return nil
    }

    /// The row reason for a file whose provider has no kelvin white balance (rendered files:
    /// JPEG, HEIC, TIFF, PNG). Their own adaptation operator is a separate, later operation
    /// (OP-WB-RGB-1), labeled differently.
    public static let notRawReason = "White balance by temperature is available for RAW photos only; this file's decoder has no such control"
    /// INT-2: the same answer for a rendered file (the rendered-file provider reports no kelvin controls).
    public static let renderedFileReason = RenderedProviderIdentity.rawOnlyRowReason
}

extension RawInspection {
    /// Asks the provider's own control inventory whether it can apply an override: true only
    /// when inspection reported the control as supported. It never looks at a file name or
    /// extension, so any provider (CIRAWFilter, the rendered-file provider, a later one) answers
    /// for itself.
    ///
    /// S13: `renderingDecoder` is the decoder that renders the photo (``renderingDecoder(for:)``);
    /// nil means an unpinned photo, rendered with the decoder the provider resolves for the file.
    public func supports(_ control: ProviderOverrides.Control, renderingDecoder: String? = nil) -> Bool {
        control.decision(reported: self.control(control.rawValue), renderingDecoder: renderingDecoder ?? readBackDecoderVersion) == .applicable
    }

    /// Whether every control of `overrides` can be applied with that rendering decoder.
    public func supports(_ overrides: ProviderOverrides, renderingDecoder: String? = nil) -> Bool {
        overrides.controls.allSatisfy { supports($0, renderingDecoder: renderingDecoder) }
    }

    /// S13: the decoder that renders a photo with this provider configuration: the recipe's
    /// pinned decoder version, else (an unpinned recipe, or none yet) the decoder the provider
    /// resolves for the file. Never the OS default for a pinned photo.
    ///
    /// S04b: the fallback is ``readBackDecoderVersion``, the decoder this inspection was read back
    /// with: the default for a fresh instance, and the pinned version for the inspection of a
    /// pinned decoder (equal to the pin then), so every caller agrees with the decode.
    public func renderingDecoder(for providerConfig: RecipeProviderConfig?) -> String {
        if let providerConfig, providerConfig.isPinned, let pinned = providerConfig.decoderVersion { return pinned }
        return readBackDecoderVersion
    }

    /// The white-balance capability of this source's provider.
    public var whiteBalanceSupport: WhiteBalanceSupport {
        guard decodability.isDecodable else { return .unsupported(reason: "White balance is unavailable: this photo cannot be decoded") }
        guard supports(.neutralTemperature), supports(.neutralTint),
              (self.control(ProviderOverrides.Control.neutralTemperature.rawValue)?.value ?? 0) > 0
        else {
            // INT-2: the capability decided; a rendered file's provider is named in the reason.
            return .unsupported(reason: isRenderedSource ? WhiteBalanceSupport.renderedFileReason : WhiteBalanceSupport.notRawReason)
        }
        return .supported
    }
}
