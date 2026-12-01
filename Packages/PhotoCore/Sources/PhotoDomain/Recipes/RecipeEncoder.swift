import Foundation

/// Provider configuration of a recipe (document 30 required field `providerConfig`).
///
/// S03 records `decoderSelection: "providerDefault"` as an explicit value, not a missing
/// field (orchestrator decision C-5): S03 cannot resolve the CIRAWFilter decoder version.
/// S05 (D4-2, brief C5-12): the first edit revision **pins** the decoder that rendered the
/// frame the user edited: `{"decoderSelection":"pinned","decoderVersion":"<v>",
/// "kind":"cameraRaw","providerID":"apple.cirawfilter"}`. Later edits copy the base's pin; the
/// baseline's bytes never change, so undoing to it returns to `providerDefault`. A pinned
/// decoder the OS no longer offers blocks rendering visibly; there is never a silent fallback
/// (WF-05). The OS RAW identity is provenance in the command result, not part of the recipe.
///
/// S19d-1 (ADR-047): a rendered (non-RAW) source records the rendered-format provider and its
/// version instead: `{"provider":"imageio-rendered","version":1}`. There is no decoder to
/// pin, so edits keep exactly this object; a provider or version this build does not know
/// blocks rendering through the strict decoder ("needs a newer build").
///
/// ADR-101: a camera RAW configuration may record **built-in lens correction**
/// (``builtInLensCorrection``: `{"policy":1,"rule":"…","value":"on"|"off"}`), resolved once by
/// ``EmbeddedLensPolicy`` at import (or for a Lightroom-imported edit, or by Update to Current Process).
/// The key is absent from every configuration written before ADR-101: those keep their bytes and render
/// with the provider's read-back default, as they always did (ADR-100.1). Pins and repins keep it.
public struct RecipeProviderConfig: Sendable, Hashable, Encodable {
    public static let providerDefault = "providerDefault"
    public static let pinnedSelection = "pinned"
    public static let cameraRawKind = "cameraRaw"
    /// In-memory values of a rendered configuration (never encoded: its bytes are
    /// `provider` and `version` only).
    public static let renderedKind = "renderedFile"
    public static let renderedSelection = "renderedProvider"

    public let kind: String
    public let decoderSelection: String
    /// Present only when pinned (absent keys are omitted, so baseline bytes are unchanged),
    /// or the rendered-format provider's identifier.
    public let providerID: String?
    public let decoderVersion: String?
    /// The rendered-format provider's version; nil for a camera RAW configuration.
    public let renderedProviderVersion: Int?
    /// ADR-101: the recorded built-in lens correction of a camera RAW configuration; nil when the recipe
    /// predates ADR-101 (the provider's read-back default renders) and for a rendered configuration.
    public let builtInLensCorrection: BuiltInLensCorrection?

    public init(
        kind: String = RecipeProviderConfig.cameraRawKind, decoderSelection: String = RecipeProviderConfig.providerDefault,
        builtInLensCorrection: BuiltInLensCorrection? = nil
    ) {
        self.kind = kind
        self.decoderSelection = decoderSelection
        providerID = nil
        decoderVersion = nil
        renderedProviderVersion = nil
        self.builtInLensCorrection = builtInLensCorrection
    }

    private init(kind: String, providerID: String, decoderVersion: String, builtInLensCorrection: BuiltInLensCorrection?) {
        self.kind = kind
        decoderSelection = Self.pinnedSelection
        self.providerID = providerID
        self.decoderVersion = decoderVersion
        renderedProviderVersion = nil
        self.builtInLensCorrection = builtInLensCorrection
    }

    private init(renderedProviderID: String, version: Int) {
        kind = Self.renderedKind
        decoderSelection = Self.renderedSelection
        providerID = renderedProviderID
        decoderVersion = nil
        renderedProviderVersion = version
        builtInLensCorrection = nil
    }

    /// The configuration of a rendered (non-RAW) source (S19d-1).
    public static func rendered(
        providerID: String = RenderedProviderIdentity.providerID, version: Int = RenderedProviderIdentity.version
    ) -> RecipeProviderConfig {
        RecipeProviderConfig(renderedProviderID: providerID, version: version)
    }

    /// The baseline configuration for a source of `mediaKind`. ADR-101: a camera RAW baseline records
    /// `builtInLensCorrection` (the import's ``EmbeddedLensPolicy`` decision); a rendered one never does.
    public static func baseline(for mediaKind: SourceMediaKind, builtInLensCorrection: BuiltInLensCorrection? = nil) -> RecipeProviderConfig {
        switch mediaKind {
        case .raw: RecipeProviderConfig(builtInLensCorrection: builtInLensCorrection)
        case .rendered: .rendered()
        }
    }

    /// ADR-101: the same configuration (pin, kind) with another recorded built-in lens correction (nil
    /// removes it). A rendered configuration has none and is returned unchanged.
    public func with(builtInLensCorrection value: BuiltInLensCorrection?) -> RecipeProviderConfig {
        guard !isRendered else { return self }
        if isPinned, let providerID, let decoderVersion {
            return RecipeProviderConfig(kind: kind, providerID: providerID, decoderVersion: decoderVersion, builtInLensCorrection: value)
        }
        return RecipeProviderConfig(kind: kind, decoderSelection: decoderSelection, builtInLensCorrection: value)
    }

    public var isRendered: Bool { renderedProviderVersion != nil }
    /// An edit of this recipe must pin a RAW decoder first (D4-2). A rendered source has none.
    public var needsDecoderPin: Bool { !isPinned && !isRendered }
    /// The provider that renders a recipe with this configuration, when the recipe names it
    /// (pinned RAW or rendered); nil for `providerDefault`.
    public var namedProviderID: String? { providerID }

    /// A pinned decoder (D4-2). ADR-101: a pin keeps the configuration's recorded built-in lens
    /// correction (callers pass the base's).
    public static func pinned(
        kind: String = RecipeProviderConfig.cameraRawKind, providerID: String, decoderVersion: String,
        builtInLensCorrection: BuiltInLensCorrection? = nil
    ) -> RecipeProviderConfig {
        RecipeProviderConfig(kind: kind, providerID: providerID, decoderVersion: decoderVersion, builtInLensCorrection: builtInLensCorrection)
    }

    public var isPinned: Bool { decoderSelection == Self.pinnedSelection }

    enum CodingKeys: String, CodingKey {
        case builtInLensCorrection, decoderSelection, decoderVersion, kind, providerID
        case provider, version
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if let renderedProviderVersion {
            try container.encode(providerID ?? RenderedProviderIdentity.providerID, forKey: .provider)
            try container.encode(renderedProviderVersion, forKey: .version)
            return
        }
        try container.encodeIfPresent(builtInLensCorrection, forKey: .builtInLensCorrection)
        try container.encode(decoderSelection, forKey: .decoderSelection)
        try container.encodeIfPresent(decoderVersion, forKey: .decoderVersion)
        try container.encode(kind, forKey: .kind)
        try container.encodeIfPresent(providerID, forKey: .providerID)
    }
}

/// The import baseline recipe, schema version 1 (document 30 required fields; S03 brief
/// section 3.4). Its ordered operations, mask roots, profile dependencies and accepted
/// artifacts are all empty: an alpha baseline truthfully has no operations. S05 adds the
/// operation element types together with the strict decoder.
public struct BaselineRecipe: Sendable, Hashable, Encodable {
    public static let schemaVersion: UInt32 = 1
    public static let graphVersion: UInt32 = 1

    public let sourceAssetID: AssetID
    public let providerConfig: RecipeProviderConfig

    public init(sourceAssetID: AssetID, providerConfig: RecipeProviderConfig = RecipeProviderConfig()) {
        self.sourceAssetID = sourceAssetID
        self.providerConfig = providerConfig
    }

    enum CodingKeys: String, CodingKey {
        case acceptedArtifacts, graphVersion, maskRoots, operations, profileDependencies, providerConfig
        case schemaVersion, sourceAssetID
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        let empty: [String] = []
        try container.encode(empty, forKey: .acceptedArtifacts)
        try container.encode(Self.graphVersion, forKey: .graphVersion)
        try container.encode(empty, forKey: .maskRoots)
        try container.encode(empty, forKey: .operations)
        try container.encode(empty, forKey: .profileDependencies)
        try container.encode(providerConfig, forKey: .providerConfig)
        try container.encode(Self.schemaVersion, forKey: .schemaVersion)
        try container.encode(sourceAssetID, forKey: .sourceAssetID)
    }
}

/// Encodes recipes to their exact persisted bytes (document 26, item 3; document 30):
/// UTF-8 JSON from `JSONEncoder` with sorted object keys, no slash escaping, and a
/// **throwing** non-finite-number strategy; size 2 B…1 MiB. The hash is SHA-256 of these
/// exact bytes, computed by a ``ContentDigester``-style service outside the domain.
/// There is no cross-encoder canonicalization claim. The strict decoder lives in PhotoParsers
/// (S05); a writer stores new bytes only after decoding and re-encoding them reproduces the
/// exact bytes (the write-time self-consistency gate, brief section 2.2 step 3).
public enum RecipeEncoder {
    public static let minimumByteCount = 2
    public static let maximumByteCount = 1 << 20

    public static func encode<Recipe: Encodable>(_ recipe: Recipe) throws(PhotoError) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.nonConformingFloatEncodingStrategy = .throw
        let data: Data
        do {
            data = try encoder.encode(recipe)
        } catch {
            throw PhotoError(.invalidInput, safeDiagnostic: "recipe is not encodable: non-finite number or invalid value")
        }
        guard data.count >= minimumByteCount, data.count <= maximumByteCount else {
            throw PhotoError(.invalidInput, safeDiagnostic: "recipe is \(data.count) bytes; allowed 2...1048576")
        }
        return data
    }
}
