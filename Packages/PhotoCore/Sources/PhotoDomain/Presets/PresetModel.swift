import Foundation

public enum PresetKind: EntityKind { public static let kindName = "preset" }
public enum PresetVersionKind: EntityKind { public static let kindName = "preset version" }

/// A develop preset in the shared preset library (S22a; ADR-054.1: one library for all
/// catalogs). Names and groups are display values, never keys (document 32).
public typealias PresetID = EntityID<PresetKind>
/// One immutable version of a preset: the exact imported bytes and their typed reading.
public typealias PresetVersionID = EntityID<PresetVersionKind>

/// The compatibility outcome of a preset under one capability set (S22 brief section 5;
/// ADR-049). It is structural (documents 32 levels 1–3): "settings mapped", never "looks the
/// same as Lightroom".
public enum PresetOutcome: String, Sendable, Hashable, Codable, CaseIterable {
    /// Every setting is applied by this build.
    case fully
    /// As ``fully``, with a categorical substitution (a camera profile or look).
    case fullyWithSubstitutions
    /// Some setting is deferred, unsupported or unknown: the default Apply is blocked and
    /// "Apply supported settings only" is offered when anything can be applied.
    case partial
    /// The preset has adaptive (AI-mask) corrections, which arrive in Beta 3 (ADR-049.2). Its
    /// global settings are handled like ``partial``.
    case needsAdaptive
    /// Not usable as a develop preset (invalid, not a develop preset, RGB tables, PV2003/2010).
    /// Such files are never registered; a registered preset can only become unsupported when a
    /// later build's field table rejects it.
    case unsupported

    public var badge: String {
        switch self {
        case .fully: "Fully supported"
        case .fullyWithSubstitutions: "Fully supported (with substitutions)"
        case .partial: "Partially supported"
        case .needsAdaptive: "Needs adaptive masks"
        case .unsupported: "Unsupported"
        }
    }

    /// The default Apply (every setting) is allowed.
    public var allowsFullApply: Bool { self == .fully || self == .fullyWithSubstitutions }
}

/// What one field of a preset does in this build (lab classifier spec section 4).
public enum PresetFieldOutcome: String, Sendable, Hashable, Codable, CaseIterable {
    /// Identity, display, provenance or registry flags.
    case metadata
    /// Present, with no rendering effect in this context.
    case inert
    /// Mapped to an operation this build renders.
    case supported
    /// A categorical value mapped to our counterpart (always listed).
    case substituted
    /// Mapped to an operation or milestone that is not in this build. Never silently dropped.
    case deferred
    /// No operator is planned, the feature is excluded, or the value has no counterpart.
    case unsupported
    /// A Camera Raw field without a table row (no fuzzy matching).
    case unknown
    /// A type, range or duplicate error: the whole preset is unsupported.
    case invalid

    /// Whether the field keeps a preset from being fully supported.
    public var blocksFullSupport: Bool {
        switch self {
        case .deferred, .unsupported, .unknown, .invalid: true
        case .metadata, .inert, .supported, .substituted: false
        }
    }
}

public enum PresetOrigin: String, Sendable, Hashable, Codable, CaseIterable {
    case xmpFile
    case zipPack
    /// S22c (ADR-059): made in TruongRoom with New Preset… or Update with Current Settings. Its
    /// stored bytes are a native preset document (native field paths), not a Lightroom file.
    case native

    /// Imported bytes, exported verbatim while the version is unchanged.
    public var isImported: Bool { self != .native }
}

/// A note that travels with a compatibility result.
public enum PresetWarning: String, Sendable, Hashable, Codable, CaseIterable, Comparable {
    /// No `crs:ProcessVersion`: the photo's current process is kept (a "default assumed" label).
    case processVersionAbsent
    case processVersionNewer
    /// PV 10/11 and similar (ADR-049.1): applied with this warning, never refused.
    case processVersionOlder

    public static func < (lhs: PresetWarning, rhs: PresetWarning) -> Bool { lhs.rawValue < rhs.rawValue }

    public var text: String {
        switch self {
        case .processVersionAbsent:
            "This preset does not state a process version; the current process is assumed (default assumed)."
        case .processVersionNewer:
            "Made for a newer Lightroom process version; the look may differ."
        case .processVersionOlder:
            "Made for an older Lightroom process version; the look may differ."
        }
    }
}

/// How many fields have each outcome.
public struct PresetOutcomeCounts: Sendable, Hashable, Codable {
    public var metadata = 0
    public var inert = 0
    public var supported = 0
    public var substituted = 0
    public var deferred = 0
    public var unsupported = 0
    public var unknown = 0
    public var invalid = 0

    public init() {}

    public subscript(outcome: PresetFieldOutcome) -> Int {
        get {
            switch outcome {
            case .metadata: metadata
            case .inert: inert
            case .supported: supported
            case .substituted: substituted
            case .deferred: deferred
            case .unsupported: unsupported
            case .unknown: unknown
            case .invalid: invalid
            }
        }
        set {
            switch outcome {
            case .metadata: metadata = newValue
            case .inert: inert = newValue
            case .supported: supported = newValue
            case .substituted: substituted = newValue
            case .deferred: deferred = newValue
            case .unsupported: unsupported = newValue
            case .unknown: unknown = newValue
            case .invalid: invalid = newValue
            }
        }
    }

    /// Fields that carry a setting (everything except metadata and inert fields).
    public var settings: Int { supported + substituted + deferred + unsupported + unknown + invalid }
}

/// The stored compatibility result of one version under one capability set. The per-field list
/// is recomputed from the stored bytes on demand; the bytes never change.
public struct PresetClassificationSummary: Sendable, Hashable {
    public let capabilityHash: SHA256Digest
    public let outcome: PresetOutcome
    public let counts: PresetOutcomeCounts
    /// Fields this build can apply (supported or substituted with a native effect).
    public let applicable: Int
    /// Local corrections listed (never applied before Beta 2/3).
    public let corrections: Int
    public let unverifiedMapping: Int
    public let defaultAssumed: Int
    public let warnings: [PresetWarning]
    public let classifiedSequence: Int64

    public init(
        capabilityHash: SHA256Digest, outcome: PresetOutcome, counts: PresetOutcomeCounts, applicable: Int, corrections: Int,
        unverifiedMapping: Int, defaultAssumed: Int, warnings: [PresetWarning], classifiedSequence: Int64
    ) {
        self.capabilityHash = capabilityHash
        self.outcome = outcome
        self.counts = counts
        self.applicable = applicable
        self.corrections = corrections
        self.unverifiedMapping = unverifiedMapping
        self.defaultAssumed = defaultAssumed
        self.warnings = warnings.sorted()
        self.classifiedSequence = classifiedSequence
    }

    /// "Partially supported · 1 of 12 settings available in this build".
    public var listText: String {
        var parts = [outcome.badge]
        if !outcome.allowsFullApply, outcome != .unsupported {
            parts.append(applicable == 0
                ? "no setting available in this build"
                : "\(applicable) of \(counts.settings) settings available in this build")
        }
        if corrections > 0 { parts.append(corrections == 1 ? "1 local correction listed" : "\(corrections) local corrections listed") }
        if !warnings.isEmpty { parts.append(warnings.contains(.processVersionAbsent) && warnings.count == 1 ? "process version assumed" : "process version differs") }
        return parts.joined(separator: " · ")
    }
}

public struct PresetVersionRecord: Sendable, Hashable {
    public let versionID: PresetVersionID
    public let ordinal: Int
    public let origin: PresetOrigin
    /// SHA-256 of the exact imported bytes (stored unchanged as `sources/<hex>.xmp`).
    public let sourceHash: SHA256Digest
    public let byteLength: Int
    public let typedHash: SHA256Digest
    public let tableVersion: String
    public let createdSequence: Int64
    public let classifications: [PresetClassificationSummary]

    public init(
        versionID: PresetVersionID, ordinal: Int, origin: PresetOrigin, sourceHash: SHA256Digest, byteLength: Int, typedHash: SHA256Digest,
        tableVersion: String, createdSequence: Int64, classifications: [PresetClassificationSummary]
    ) {
        self.versionID = versionID
        self.ordinal = ordinal
        self.origin = origin
        self.sourceHash = sourceHash
        self.byteLength = byteLength
        self.typedHash = typedHash
        self.tableVersion = tableVersion
        self.createdSequence = createdSequence
        self.classifications = classifications
    }

    public func classification(for capabilityHash: SHA256Digest) -> PresetClassificationSummary? {
        classifications.first { $0.capabilityHash == capabilityHash }
    }
}

public struct PresetRecord: Sendable, Hashable, Identifiable {
    public let presetID: PresetID
    public let name: String
    public let group: String
    public let favorite: Bool
    /// The opaque `crs:UUID` text of the import, when it had one.
    public let externalUUID: String?
    public let createdSequence: Int64
    /// Set when the preset was deleted (a tombstone; its bytes stay for provenance).
    public let deletedSequence: Int64?
    public let currentVersionID: PresetVersionID
    public let versions: [PresetVersionRecord]

    public init(
        presetID: PresetID, name: String, group: String, favorite: Bool, externalUUID: String?, createdSequence: Int64,
        deletedSequence: Int64?, currentVersionID: PresetVersionID, versions: [PresetVersionRecord]
    ) {
        self.presetID = presetID
        self.name = name
        self.group = group
        self.favorite = favorite
        self.externalUUID = externalUUID
        self.createdSequence = createdSequence
        self.deletedSequence = deletedSequence
        self.currentVersionID = currentVersionID
        self.versions = versions
    }

    public var id: PresetID { presetID }
    public var isDeleted: Bool { deletedSequence != nil }

    public var currentVersion: PresetVersionRecord? {
        versions.first { $0.versionID == currentVersionID }
    }
}

/// The whole library at one registry sequence.
public struct PresetLibrarySnapshot: Sendable, Hashable {
    public let sequence: Int64
    /// Every preset, tombstones included, in creation order.
    public let presets: [PresetRecord]

    public init(sequence: Int64, presets: [PresetRecord]) {
        self.sequence = sequence
        self.presets = presets
    }

    public static let empty = PresetLibrarySnapshot(sequence: 0, presets: [])

    /// The presets the panel lists: not deleted, by group then name (both case-insensitively),
    /// then creation order.
    public var visible: [PresetRecord] {
        presets.filter { !$0.isDeleted }.sorted { lhs, rhs in
            let left = (lhs.group.lowercased(), lhs.name.lowercased(), lhs.createdSequence, lhs.presetID.description)
            let right = (rhs.group.lowercased(), rhs.name.lowercased(), rhs.createdSequence, rhs.presetID.description)
            return left < right
        }
    }

    public func preset(_ presetID: PresetID) -> PresetRecord? {
        presets.first { $0.presetID == presetID }
    }
}

// MARK: Capabilities

/// One operation this build renders: its recipe operation ID and algorithm version.
public struct DevelopCapability: Sendable, Hashable, Codable, Comparable {
    public let operation: String
    public let version: Int

    public init(operation: String, version: Int) {
        self.operation = operation
        self.version = version
    }

    public static func < (lhs: DevelopCapability, rhs: DevelopCapability) -> Bool {
        (lhs.operation, lhs.version) < (rhs.operation, rhs.version)
    }
}

/// What this build can apply from an external preset: the operations it renders and the cameras
/// with a matched "Faithful" look (S18; none yet). A preset field is *supported* only when its
/// mapped operation is here; otherwise it is *deferred* ("operator not available in this build").
/// Operator slices extend ``current`` when they are integrated; stored presets are then
/// classified again from their unchanged bytes.
public struct DevelopCapabilitySet: Sendable, Hashable {
    public let operations: [DevelopCapability]
    public let matchedLookCameras: [String]

    public init(operations: [DevelopCapability], matchedLookCameras: [String] = []) {
        self.operations = Array(Set(operations)).sorted()
        self.matchedLookCameras = Array(Set(matchedLookCameras)).sorted()
    }

    /// The algorithm version of every operation this build carries (one line per operator
    /// slice; `INT3` tests require it to name exactly ``GraphRegistry/availableKinds``). ``current``
    /// holds the rendered ones only (ADR-096: Defringe is carried, not rendered, until R1).
    /// ADR-140/ADR-144: the versioned operations name their ``algorithmVersion`` (`basicTone`/`presence` 2 and `grain` 5
    /// with ``ProcessBump2/isEnabled``), so the capability hash changes exactly once, when the switch ships. A `static let`:
    /// it reads the shipped state once (a task-local test override does not recompute it).
    public static let renderedVersions: [String: Int] = makeRenderedVersions()

    /// ``renderedVersions`` in the current state of the switches (ADR-144: tests compute the switched-on set with it;
    /// product code reads the cached ``renderedVersions`` and ``current``).
    static func makeRenderedVersions() -> [String: Int] { [
        WhiteBalanceSetting.operationID: WhiteBalanceSetting.algorithmVersion,
        NoiseReductionValues.operationID: NoiseReductionValues.algorithmVersion,
        ExposureValue.operationID: ExposureValue.algorithmVersion,
        DetailBandValues.operationID: DetailBandValues.algorithmVersion,
        // ADR-130: Dehaze (`dehaze` version 1; approximate — not matching Lightroom).
        DehazeValues.operationID: DehazeValues.algorithmVersion,
        BasicToneValues.operationID: BasicToneValues.algorithmVersion,
        PresenceValues.operationID: PresenceValues.algorithmVersion,
        ToneCurveValues.operationID: ToneCurveValues.algorithmVersion,
        ColorMixerValues.operationID: ColorMixerValues.algorithmVersion,
        ColorGradeValues.operationID: ColorGradeValues.algorithmVersion,
        SharpenValues.operationID: SharpenValues.algorithmVersion,
        PerspectiveValues.operationID: PerspectiveValues.algorithmVersion,
        CropValues.operationID: CropValues.algorithmVersion,
        VignetteValues.operationID: VignetteValues.algorithmVersion,
        GrainValues.operationID: GrainValues.algorithmVersion,
        // S17b (batch B1-H): the lens operations (OP-LENS-1; structural, unverified units).
        LensProfileValues.operationID: LensProfileValues.algorithmVersion,
        LensManualValues.operationID: LensManualValues.algorithmVersion,
        // S17c: Remove Chromatic Aberration (OP-CA-AUTO-1 `caAuto`; the switch only). ADR-131: version 2 (v1 recipes still render).
        CAAutoValues.operationID: CAAutoValues.algorithmVersion,
        // S18a (batch B1-J): the camera look (OP-LOOK-1 `cameraLook` version 1). No XMP row maps to it yet:
        // `crs:CameraProfile`/`crs:Look` stay reported as substituted or unsupported until S18c, and
        // `matchedLookCameras` stays empty until S18d ships a look (the capability hash changes once here).
        CameraLookValues.operationID: CameraLookValues.algorithmVersion,
        // S17d (batch B1-J): Defringe (OP-DEFRINGE-1 `defringe` version 1; structural, unverified units). Inert until R1
        // (ADR-096, `DefringeAvailability`): not in ``current`` while the switch is off.
        DefringeValues.operationID: DefringeValues.algorithmVersion,
    ] }

    /// This build (INT-3): every operation graph v3 renders (S04 Exposure, S08 white balance, S09
    /// Basic tone, S10 presence and the color mixer, S11 curves, S12 grading, S13 sharpening and
    /// noise reduction, S14 Clarity/Texture, S15 vignette and grain, S16 crop, S16b Transform).
    /// S17b's lens operations joined in batch B1-H; S18a's camera look in batch B1-J; ADR-130's Dehaze
    /// (approximate). Not here is an inert operation (ADR-096: S17d's Defringe until R1, ``GraphRegistry/renderedKinds``):
    /// a preset field of it is then deferred with ``DefringeAvailability/notAppliedNote``.
    public static let current = makeCurrent(renderedVersions)

    /// The rendered operations at `versions` (``current`` is this at the cached ``renderedVersions``).
    static func makeCurrent(_ versions: [String: Int]) -> DevelopCapabilitySet {
        DevelopCapabilitySet(operations: GraphRegistry.renderedKinds.compactMap { kind in
            versions[kind.operationID].map { DevelopCapability(operation: kind.operationID, version: $0) }
        })
    }

    /// ADR-096: the operations this build carries but does not render (decoded and kept, never applied
    /// from a preset, sidecar or catalog): ``GraphRegistry/inertKinds`` with their versions.
    public static let inert = DevelopCapabilitySet(operations: GraphRegistry.inertKinds.compactMap { kind in
        renderedVersions[kind.operationID].map { DevelopCapability(operation: kind.operationID, version: $0) }
    })

    public func renders(_ operation: String, version: Int) -> Bool {
        operations.contains(DevelopCapability(operation: operation, version: version))
    }

    /// Whether any version of the operation is rendered.
    public func renders(_ operation: String) -> Bool {
        operations.contains { $0.operation == operation }
    }

    /// One line per capability, then one per camera: the text whose SHA-256 (with the field
    /// table and field map versions) is the capability hash.
    public var canonicalText: String {
        let lines = operations.map { "op \($0.operation) \($0.version)" } + matchedLookCameras.map { "look \($0)" }
        return lines.joined(separator: "\n")
    }
}

/// The photo a preset would be applied to, for per-destination dependencies (camera profile,
/// `CameraModelRestriction`, provider-stage settings). Nil facts mean "unknown".
public struct PresetDestination: Sendable, Hashable {
    public let cameraModel: String?
    /// True for a rendered file (JPEG, HEIC, TIFF, PNG): kelvin white balance and provider noise
    /// reduction cannot apply (ADR-047, C19-15).
    public let isRenderedFile: Bool?
    /// The decoder that renders the photo (its pinned decoder, else the provider's default for
    /// the file): Luminance noise reduction applies with decoder 8 only (ADR-060 item 2).
    public let renderingDecoder: String?
    /// Batch B1-H (orchestrator decision 10): the destination is one photo (a sidecar's RAW, an
    /// import's photo), so a setting that depends on the decoder is refused when the decoder is not
    /// known, never accepted silently. False for a photo-free report (the preset library's list).
    public let requiresKnownDecoder: Bool

    public init(cameraModel: String?, isRenderedFile: Bool? = nil, renderingDecoder: String? = nil, requiresKnownDecoder: Bool = false) {
        self.cameraModel = cameraModel
        self.isRenderedFile = isRenderedFile
        self.renderingDecoder = renderingDecoder
        self.requiresKnownDecoder = requiresKnownDecoder
    }

    /// Why a preset setting with this native path and value cannot apply to this photo, or nil
    /// (a value equal to the field's default always applies: it changes nothing a decoder does).
    public func unavailableReason(path: String, value: PresetSettingValue) -> String? {
        guard let field = PresetFieldTable.field(path), !field.isDefault(value) else { return nil }
        switch field.operation {
        case WhiteBalanceSetting.operationID where isRenderedFile == true:
            return "white balance in kelvin is available for RAW photos only"
        case NoiseReductionValues.operationID where isRenderedFile == true:
            return NoiseReductionSupport.notRawReason
        case NoiseReductionValues.operationID where path == PresetFieldTable.noisePath(.luminance):
            guard let renderingDecoder else { return requiresKnownDecoder ? NoiseReductionSupport.luminanceUnknownDecoderReason : nil }
            guard !ProviderOverrides.Control.luminanceNoiseReductionAmount.isApplicable(decoderVersion: renderingDecoder) else { return nil }
            return NoiseReductionSupport.luminanceDecoderReason(renderingDecoder)
        default:
            return nil
        }
    }
}

// MARK: Reports

/// One field of a preset in the capability report.
public struct PresetFieldReport: Sendable, Hashable, Identifiable {
    /// The Camera Raw local name (`Exposure2012`).
    public let name: String
    public let rowID: String?
    public let outcome: PresetFieldOutcome
    /// A fixed phrase ("operator not available in this build (arrives with S18)"); empty when
    /// nothing needs saying.
    public let reason: String
    /// The stored text of a scalar value, at most 64 characters (the user's own preset, shown
    /// only in the report sheet; never logged).
    public let lexical: String?
    /// The native operation the row maps to, when it has one.
    public let operation: String?
    /// The slice that brings the operator, when it is not in this build.
    public let slice: String?
    /// The mapping's units or semantics are unverified (ADR-049.5): reported, never guessed silently.
    public let unverifiedMapping: Bool
    /// A default was assumed for something the file does not state.
    public let defaultAssumed: Bool

    public init(
        name: String, rowID: String?, outcome: PresetFieldOutcome, reason: String, lexical: String?, operation: String?, slice: String?,
        unverifiedMapping: Bool = false, defaultAssumed: Bool = false
    ) {
        self.name = name
        self.rowID = rowID
        self.outcome = outcome
        self.reason = reason
        self.lexical = lexical
        self.operation = operation
        self.slice = slice
        self.unverifiedMapping = unverifiedMapping
        self.defaultAssumed = defaultAssumed
    }

    public var id: String { name }
}

/// One local correction of a preset. Corrections are listed and never applied before Beta 2
/// (manual masks) and Beta 3 (adaptive masks).
public struct PresetCorrectionReport: Sendable, Hashable, Identifiable {
    /// 1-based, in stored (stacking) order.
    public let index: Int
    public let outcome: PresetFieldOutcome
    public let reason: String
    /// True when a component is an AI mask: the correction needs adaptive masks (Beta 3).
    public let adaptive: Bool
    /// Candidate selector names per component ("facial skin (candidate)"), from the observed
    /// tuples of document 36; never from a mask's display name.
    public let selectors: [String]
    public let fieldCount: Int

    public init(index: Int, outcome: PresetFieldOutcome, reason: String, adaptive: Bool, selectors: [String], fieldCount: Int) {
        self.index = index
        self.outcome = outcome
        self.reason = reason
        self.adaptive = adaptive
        self.selectors = selectors
        self.fieldCount = fieldCount
    }

    public var id: Int { index }
}

// `PresetRecipeDelta` (the supported settings of a preset as native values) is in
// `PresetRecipeDelta.swift`; its field table in `PresetFieldTable.swift`.

/// The capability report of one preset for one destination (the report sheet shows it).
public struct PresetCompatibilityReport: Sendable, Hashable {
    public let outcome: PresetOutcome
    /// Why the preset is unsupported, or what blocks the default Apply (fixed phrases).
    public let reasons: [String]
    public let fields: [PresetFieldReport]
    public let corrections: [PresetCorrectionReport]
    public let counts: PresetOutcomeCounts
    public let warnings: [PresetWarning]
    public let capabilityHash: SHA256Digest
    public let tableVersion: String
    /// The supported settings as native values, and the table rows they came from (sorted).
    public let delta: PresetRecipeDelta
    public let appliedRowIDs: [String]
    /// A per-destination dependency that forbids applying to this photo at all
    /// ("camera mismatch"), or nil.
    public let destinationBlock: String?

    public init(
        outcome: PresetOutcome, reasons: [String], fields: [PresetFieldReport], corrections: [PresetCorrectionReport],
        counts: PresetOutcomeCounts, warnings: [PresetWarning], capabilityHash: SHA256Digest, tableVersion: String,
        delta: PresetRecipeDelta, appliedRowIDs: [String], destinationBlock: String?
    ) {
        self.outcome = outcome
        self.reasons = reasons
        self.fields = fields
        self.corrections = corrections
        self.counts = counts
        self.warnings = warnings.sorted()
        self.capabilityHash = capabilityHash
        self.tableVersion = tableVersion
        self.delta = delta
        self.appliedRowIDs = appliedRowIDs.sorted()
        self.destinationBlock = destinationBlock
    }

    public var applicableCount: Int { appliedRowIDs.count }
    public var unverifiedMappingCount: Int { fields.filter(\.unverifiedMapping).count }
    public var defaultAssumedCount: Int { fields.filter(\.defaultAssumed).count + (warnings.contains(.processVersionAbsent) ? 1 : 0) }

    /// The default Apply: every setting of a fully supported preset.
    public var canApplyFully: Bool { outcome.allowsFullApply && destinationBlock == nil && !delta.isEmpty }

    /// "Apply supported settings only": a partial or adaptive preset with something this build
    /// can apply. The omitted settings are listed first; the preset is never relabeled.
    public var canApplySupportedOnly: Bool {
        (outcome == .partial || outcome == .needsAdaptive) && destinationBlock == nil && !delta.isEmpty
    }

    /// Why nothing can be applied, or nil when one of the two Apply actions is available.
    public var applyBlockedReason: String? {
        if let destinationBlock { return destinationBlock }
        if outcome == .unsupported { return "This preset is unsupported in this build" }
        if delta.isEmpty {
            // A substitution alone (a profile mapped to Apple's native rendering) changes no recipe value.
            if outcome.allowsFullApply { return "This preset changes no setting in this build" }
            return corrections.contains(where: \.adaptive) && counts.settings == 0
                ? "Available when adaptive masks arrive (Beta 3)"
                : "No setting of this preset can be applied in this build"
        }
        return nil
    }

    /// The settings "Apply supported settings only" leaves out, for its sheet.
    public var omittedFields: [PresetFieldReport] { fields.filter { $0.outcome.blocksFullSupport } }

    public func summary(classifiedSequence: Int64) -> PresetClassificationSummary {
        PresetClassificationSummary(
            capabilityHash: capabilityHash, outcome: outcome, counts: counts, applicable: applicableCount, corrections: corrections.count,
            unverifiedMapping: unverifiedMappingCount, defaultAssumed: defaultAssumedCount, warnings: warnings,
            classifiedSequence: classifiedSequence
        )
    }
}

// MARK: Apply

public enum PresetApplyMode: String, Sendable, Hashable, Codable {
    /// The default Apply of a fully supported preset.
    case full
    /// The user's explicit "Apply supported settings only".
    case supportedOnly
}

/// The photo a preset was applied to, as Lightroom's numbers need it (E-LRP batch 2, crs-map/7): its
/// oriented source size (frame S) and the EXIF orientation that shows its unrotated sensor frame as S.
/// Lightroom keeps crops and the Transform in that sensor frame, so a preset's crop corners and
/// Transform fields are applied there (``PresetRecipeDelta/applied(to:geometrySource:)``). The intent
/// records it as `"frame":{"h":…,"orientation":…,"w":…}`; an application without it (and every intent
/// written before it existed) applies Lightroom's numbers in S as before.
public struct PresetApplyFrame: Sendable, Hashable, Encodable {
    public let width: Int
    public let height: Int
    public let orientation: ExifOrientation

    public init(width: Int, height: Int, orientation: ExifOrientation) {
        self.width = max(1, width)
        self.height = max(1, height)
        self.orientation = orientation
    }

    /// The frame of a photo stored `storedWidth × storedHeight` and shown with `orientation` (5…8 exchange the sides).
    public init(storedWidth: Int, storedHeight: Int, orientation: ExifOrientation) {
        let size = orientation.orientedSize(width: storedWidth, height: storedHeight)
        self.init(width: size.width, height: size.height, orientation: orientation)
    }

    public var geometrySource: GeometrySourceSize {
        GeometrySourceSize(width: width, height: height, sensorOrientation: orientation)
    }

    enum CodingKeys: String, CodingKey {
        case width = "w"
        case height = "h"
        case orientation
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(width, forKey: .width)
        try container.encode(height, forKey: .height)
        try container.encode(orientation.rawValue, forKey: .orientation)
    }
}

/// One application of a preset to one photo: what the command intent records (S22 brief
/// section 7). The registry is global, so provenance is by content hash: the SHA-256 of the
/// imported bytes names exactly what was applied. Recipes gain no preset field (document 30).
public struct PresetApplication: Sendable, Hashable, Encodable {
    public let presetID: PresetID
    public let versionID: PresetVersionID
    public let sourceHash: SHA256Digest
    public let capabilityHash: SHA256Digest
    public let tableVersion: String
    public let mode: PresetApplyMode
    /// The preset's display name when it was applied (the history label).
    public let name: String
    public let appliedRowIDs: [String]
    public let delta: PresetRecipeDelta
    /// The photo's frame (crs-map/7): with it the delta's crop and Transform are Lightroom's sensor-frame numbers.
    /// Nil: not known (encoded as absent; Lightroom's numbers are applied in S, crs-map/6).
    public let frame: PresetApplyFrame?

    public init(
        presetID: PresetID, versionID: PresetVersionID, sourceHash: SHA256Digest, capabilityHash: SHA256Digest, tableVersion: String,
        mode: PresetApplyMode, name: String, appliedRowIDs: [String], delta: PresetRecipeDelta, frame: PresetApplyFrame? = nil
    ) {
        self.presetID = presetID
        self.versionID = versionID
        self.sourceHash = sourceHash
        self.capabilityHash = capabilityHash
        self.tableVersion = tableVersion
        self.mode = mode
        self.name = name
        self.appliedRowIDs = appliedRowIDs.sorted()
        self.delta = delta
        self.frame = frame
    }

    /// The recipe after this application: the delta with the photo's frame (``frame``).
    public func applied(to recipe: DevelopRecipe) -> DevelopRecipe {
        delta.applied(to: recipe, geometrySource: frame?.geometrySource)
    }

    /// Batch B1-H (decision 10): the same application without one setting (its path and its row),
    /// for a photo that setting cannot apply to.
    public func without(path: String, rowID: String) -> PresetApplication {
        PresetApplication(
            presetID: presetID, versionID: versionID, sourceHash: sourceHash, capabilityHash: capabilityHash, tableVersion: tableVersion,
            mode: mode, name: name, appliedRowIDs: appliedRowIDs.filter { $0 != rowID },
            delta: PresetRecipeDelta(settings: delta.settings.filter { $0.key != path }, grainSeed: delta.grainSeed), frame: frame
        )
    }

    /// The same application for one destination photo: its delta takes that photo's grain seed
    /// when it sets a grain field (``PresetRecipeDelta/seeded(_:)``; the S15 seed rule). An
    /// application frozen for many photos (a preset chosen at import) is seeded for each of them.
    public func seeded(_ seed: UInt32?) -> PresetApplication {
        PresetApplication(
            presetID: presetID, versionID: versionID, sourceHash: sourceHash, capabilityHash: capabilityHash, tableVersion: tableVersion,
            mode: mode, name: name, appliedRowIDs: appliedRowIDs, delta: delta.seeded(seed), frame: frame
        )
    }

    /// The same application on one destination photo's frame (crs-map/7): an application frozen for many photos (a
    /// preset chosen at import) takes each photo's own size and orientation.
    public func framed(_ frame: PresetApplyFrame?) -> PresetApplication {
        PresetApplication(
            presetID: presetID, versionID: versionID, sourceHash: sourceHash, capabilityHash: capabilityHash, tableVersion: tableVersion,
            mode: mode, name: name, appliedRowIDs: appliedRowIDs, delta: delta, frame: frame
        )
    }

    /// "Preset: Name" or "Preset: Name (supported settings only)", within the 256-byte label bound.
    public var historyLabel: String {
        let suffix = mode == .supportedOnly ? " (supported settings only)" : ""
        var shown = name
        while ("Preset: " + shown + suffix).utf8.count > 256, !shown.isEmpty { shown.removeLast() }
        return "Preset: " + shown + suffix
    }
}

/// ADR-121 item 5 (ADR-115 area review EF 22d): Lightroom Classic shows one "User Presets" list for presets without a
/// group and presets whose group is named "User Presets". So does this app, everywhere a group is compared (the list,
/// "Name (2)" checks, restore, New Preset, Set Group). Stored group text is kept as the file states it (an imported
/// preset exports its own bytes), so only the comparison key is shared.
public enum PresetGroupName {
    /// The title of the ungrouped list, which is also Lightroom's group of that name.
    public static let userPresets = "User Presets"

    /// The comparison key of a group: case-insensitive, with "" and "User Presets" one key ("").
    public static func key(_ group: String) -> String {
        let lowered = group.lowercased()
        return lowered == userPresets.lowercased() ? "" : lowered
    }

    /// Whether two stored groups are the same group.
    public static func same(_ lhs: String, _ rhs: String) -> Bool { key(lhs) == key(rhs) }
}
