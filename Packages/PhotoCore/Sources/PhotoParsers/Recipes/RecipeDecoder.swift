/// The strict decoder of recipe schema 1 (document 30 "Version and validation rules"; S05
/// brief section 4.4). It reads stored or about-to-be-stored recipe bytes and returns their
/// typed content, or a ``ParseFailure``:
///
/// - the eight top-level keys of schema 1, exactly: `acceptedArtifacts`, `graphVersion`,
///   `maskRoots`, `operations`, `profileDependencies`, `providerConfig`, `schemaVersion`,
///   `sourceAssetID` (a missing or extra key is malformed);
/// - `schemaVersion` 1 and `graphVersion` 1, 2 or 3 (S09, C-11; graph v3: S10–S15 operator
///   sheets 0.7, C16-1); any other positive integer is unsupported;
/// - `providerConfig` is `providerDefault` (`decoderSelection`, `kind`) or `pinned`
///   (plus `decoderVersion` and `providerID`); another selection or kind is unsupported;
///   or, for a rendered (non-RAW) source (S19d-1, ADR-047), exactly `{provider, version}` with
///   provider `imageio-rendered` version 1 (another provider or version is unsupported);
///   ADR-101: a camera RAW configuration may also carry `builtInLensCorrection`, exactly
///   `{policy, rule, value}` (a positive integer, a token, `on` or `off`); a rendered one never does;
/// - ordered `operations`, each `{id, params, version}`, in the canonical order of
///   ``RecipeOperationTable`` (graph v3 declares twenty operations), each at most once; any
///   other order or a duplicate is malformed. A declared operation in a recipe of a graph
///   version that does not have it is malformed (graph 1 has only `exposure`; graph 2 adds
///   `whiteBalance` and `basicTone`).
///   - `exposure` version 1: `params` is `{ev}`, and `ev` must be the binary64 value nearest to
///     an exact hundredth in [-5, 5], never 0 (identity is encoded as no operation).
///   - `basicTone` versions 1 (S09) and 2 (ADR-144, the same parameters): `params` is exactly `{blacks, contrast,
///     highlights, shadows, whites}`, each an integer in [-100, 100], not all zero (all five fields are
///     rendered since S09b; the parser always read them).
///   - `whiteBalance` version 1 (S08): `params` is exactly `{mode, temperature, tint}`: mode
///     `custom` or `auto`, an integer temperature in 2000…50000 and an integer tint in −150…150
///     (`WhiteBalanceOperationParser.swift`); `mode: "asShot"` is malformed (As Shot is encoded
///     as no operation).
///   - `noiseReduction` version 1 and `sharpen` version 1 (S13): six integers in 0…100, and
///     `{amount 0…150, detail 0…100, masking 0…100, radiusTenths 5…30}`; all at their defaults is
///     malformed (`DetailOperationParsers.swift`).
///   - `detailBand` versions 1 (S14) and 2 (ADR-095): `{clarity, texture}`, integers in −100…100, not both 0
///     (`DetailBandOperationParser.swift`).
///   - `presence` versions 1 (S10) and 2 (ADR-144, the same parameters) and `colorMixer` version 1 (S10): see
///     `PresenceMixerOperations.swift`.
///   - `toneCurve` versions 1 and 2 (S11; ADR-140: the same parameters): see `ToneCurveOperation.swift`.
///   - `colorGrade` version 1 (S12): see `ColorGradeOperation.swift`.
///   - `postCropVignette` versions 1 and 2 (S15; ADR-140: the same parameters) and `grain` versions 1, 4 and 5 (S15;
///     ADR-103; ADR-144: the same parameters): see `EffectsOperations.swift`.
///   - `crop` version 1 (S16): see ``ParsedCrop`` (`CropOperationParser.swift`).
///   - `lensProfile` version 1 and `lensManual` version 1 (S17b): see `LensOperationParsers.swift`.
///   - `caAuto` versions 1 (S17c) and 2 (ADR-131): see ``ParsedCAAuto`` (`CAAutoOperationParser.swift`).
///   - `cameraLook` version 1 (S18a): see `CameraLookOperationParser.swift`.
///   - `defringe` version 1 (S17d): see ``ParsedDefringe`` (`DefringeOperationParser.swift`).
///   - `dehaze` version 1 (ADR-130): `{amount}`, an integer in −100…100, not 0
///     (`DehazeOperationParser.swift`).
///   Every declared operation now has a parser; a version a parser does not list is unsupported.
///   An unknown id or version is unsupported, so rendering is blocked rather than guessed
///   (document 26 item 4). Within `operations`, a structural fault in any element (keys,
///   order, duplicate, graph gate, malformed parameters of an implemented operation) is
///   reported before "unsupported";
/// - `maskRoots` and `profileDependencies` must be empty in this build (a non-empty value is
///   unsupported: "mask graphs need a newer build", S05 brief C5-14);
/// - `acceptedArtifacts` entries are `{formatID, formatVersion, hash, role}` with a lowercase
///   64-digit SHA-256 and no duplicate (hash, role);
/// - `sourceAssetID` is a lowercase hyphenated UUID and, when the caller passes the owning
///   asset, equal to it (otherwise `integrity`).
///
/// It deliberately does **not** compare a re-encoding with the input: stored bytes stay
/// authoritative (document 26 item 3; brief C5-16). The writer performs that check before it
/// stores new bytes.
public struct ParsedRecipe: Sendable, Hashable {
    public let schemaVersion: UInt32
    public let graphVersion: UInt32
    public let sourceAssetID: String
    public let providerConfig: ParsedProviderConfig
    public let operations: [ParsedOperation]
    public let acceptedArtifacts: [ParsedArtifactReference]
    /// ADR-101: the camera RAW configuration's recorded built-in lens correction (nil: absent).
    public var builtInLensCorrection: ParsedBuiltInLensCorrection? = nil
    /// ADR-140: each element's recorded `version`, in the order of ``operations`` (empty for a value built without the
    /// decoder: read every version as 1). `postCropVignette` and `toneCurve` (versions 1 and 2, the same parameters;
    /// ADR-140) and `presence` and `basicTone` (versions 1 and 2, the same parameters; ADR-144) carry their version here;
    /// `grain` and `perspective` also carry theirs in the operation itself.
    public var operationVersions: [Int] = []

    /// The recorded version of operation `index` (1 when the decoder did not record one).
    public func operationVersion(at index: Int) -> Int {
        operationVersions.indices.contains(index) ? operationVersions[index] : 1
    }
}

/// ADR-101: `providerConfig.builtInLensCorrection` — `{"policy":1,"rule":"…","value":"on"|"off"}`.
public struct ParsedBuiltInLensCorrection: Sendable, Hashable {
    public let policy: Int
    public let rule: String
    public let enabled: Bool

    public init(policy: Int, rule: String, enabled: Bool) {
        self.policy = policy
        self.rule = rule
        self.enabled = enabled
    }
}

public enum ParsedProviderConfig: Sendable, Hashable {
    case providerDefault(kind: String)
    case pinned(kind: String, providerID: String, decoderVersion: String)
    /// A rendered (non-RAW) source: the rendered-format provider and its version (S19d-1).
    case rendered(provider: String, version: Int)
}

/// One decoded operation. A slice that fills a slot adds its case here (and its ``id``).
public enum ParsedOperation: Sendable, Hashable {
    /// OP-EXPOSURE-1 version 1, EV × 100 (never 0).
    case exposure(hundredths: Int)
    /// OP-TONE-BASIC-1 version 1 (graph v2 and later): five integers in −100…100, not all zero.
    case basicTone(contrast: Int, highlights: Int, shadows: Int, whites: Int, blacks: Int)
    /// OP-WB-1 version 1 (graph v2 and later): mode `custom` or `auto`, kelvin 2000…50000, tint −150…150.
    case whiteBalance(mode: String, temperature: Int, tint: Int)
    /// OP-NR-CONV-1 version 1 (graph v3): six integers in 0…100, not all at their defaults.
    case noiseReduction(luminance: Int, luminanceDetail: Int, luminanceContrast: Int, color: Int, colorDetail: Int, colorSmoothness: Int)
    /// OP-SHARPEN-BASELINE-1 version 1 (graph v3): amount 0…150, radius in tenths 5…30, detail and
    /// masking 0…100, not all at their defaults.
    case sharpen(amount: Int, radiusTenths: Int, detail: Int, masking: Int)
    /// `detailBand` (graph v3): clarity and texture in −100…100, not both 0; `version` 1 is
    /// OP-DETAIL-BAND-1, 2 is OP-DETAIL-BAND-2 (ADR-095.3: same parameters, the recorded version
    /// renders). The default keeps version-1 call sites unchanged.
    case detailBand(clarity: Int, texture: Int, version: Int = 1)
    /// OP-PRESENCE-1 version 1 (graph v3): two integers in −100…100, not both zero.
    case presence(saturation: Int, vibrance: Int)
    /// OP-HSL-1 version 1 (graph v3): `mode` is "color" or "grayscale"; four lists of eight
    /// integers in −100…100 (red … magenta); not color mode with every value zero.
    case colorMixer(mode: String, hue: [Int], saturation: [Int], luminance: [Int], gray: [Int])
    /// OP-CURVE-PARAM-1 and OP-CURVE-1 version 1 (graph v3): four knot lists and the parametric
    /// values; never every value at its default.
    case toneCurve(ParsedToneCurve)
    /// OP-GRADE-1 version 1 (graph v3): four ranges (hue 0…359, saturation 0…100, luminance
    /// −100…100), balance −100…100 and blending 0…100; never every value at its default.
    case colorGrade(shadows: ParsedGradeRange, midtones: ParsedGradeRange, highlights: ParsedGradeRange, global: ParsedGradeRange,
                    balance: Int, blending: Int)
    /// OP-VIGNETTE-PC-1 version 1 (graph v3): amount and roundness in −100…100; midpoint, feather
    /// and highlights in 0…100; `style` is "highlightPriority", "colorPriority" or "paintOverlay"
    /// (only the first can be rendered; the caller decides); never every field at its default.
    case postCropVignette(amount: Int, midpoint: Int, roundness: Int, feather: Int, highlights: Int, style: String)
    /// `grain` (graph v3): three integers in 0…100, the stored UInt32 seed and the recorded version
    /// (1: OP-GRAIN-1, S15; 4: grain v4, ADR-103; the same parameters).
    case grain(amount: Int, size: Int, roughness: Int, seed: UInt32, version: Int = 1)
    /// OP-PERSPECTIVE-1 candidate, version 1 (S16b; graph v3): not every field at its default.
    case perspective(ParsedPerspective)
    /// OP-CROP-GEOM-1 version 1 (S16; graph v3): not every field at its default.
    case crop(ParsedCrop)
    /// OP-LENS-1 `lensProfile` version 1 (S17b; graph v3): not every field at its default.
    case lensProfile(ParsedLensProfile)
    /// OP-LENS-1 `lensManual` version 1 (S17b; graph v3): distortion and vignetting amount in
    /// −100…100, midpoint 0…100; not all at their defaults.
    case lensManual(distortion: Int, vignettingAmount: Int, vignettingMidpoint: Int)
    /// OP-CA-AUTO-1 `caAuto` version 1 (S17c) or 2 (ADR-131; graph v3): not off without an estimate.
    case caAuto(ParsedCAAuto)
    /// OP-LOOK-1 `cameraLook` version 1 (S18a; graph v3): the look's id, version (1…65535) and the
    /// SHA-256 of its file (64 lowercase hexadecimal digits).
    case cameraLook(id: String, version: Int, sha256: String)
    /// OP-DEFRINGE-1 `defringe` version 1 (S17d; graph v3): amounts 0…20, hue endpoints 0…100 with
    /// low ≤ high per colour; not all at their defaults.
    case defringe(ParsedDefringe)
    /// `dehaze` version 1 (ADR-130; graph v3): the amount in −100…100, not 0, and its recorded version.
    case dehaze(amount: Int, version: Int)

    /// The operation's `id` in recipe bytes (a row of ``RecipeOperationTable``).
    public var id: String {
        switch self {
        case .exposure: "exposure"
        case .basicTone: "basicTone"
        case .whiteBalance: "whiteBalance"
        case .noiseReduction: "noiseReduction"
        case .sharpen: "sharpen"
        case .detailBand: "detailBand"
        case .presence: "presence"
        case .colorMixer: "colorMixer"
        case .toneCurve: "toneCurve"
        case .colorGrade: "colorGrade"
        case .postCropVignette: "postCropVignette"
        case .grain: "grain"
        case .perspective: "perspective"
        case .crop: "crop"
        case .lensProfile: "lensProfile"
        case .lensManual: "lensManual"
        case .caAuto: "caAuto"
        case .cameraLook: "cameraLook"
        case .defringe: "defringe"
        case .dehaze: "dehaze"
        }
    }
}

public struct ParsedArtifactReference: Sendable, Hashable {
    /// Lowercase 64-digit hex.
    public let hashHex: String
    public let role: String
    public let formatID: String
    public let formatVersion: UInt32

    public init(hashHex: String, role: String, formatID: String, formatVersion: UInt32) {
        self.hashHex = hashHex
        self.role = role
        self.formatID = formatID
        self.formatVersion = formatVersion
    }
}

public enum RecipeDecoder {
    public static let supportedSchemaVersion: Int64 = 1
    /// Graph versions this build decodes: 1 (exposure only), 2 (white balance → exposure →
    /// basic tone; C-11) and 3 (every slot of ``RecipeOperationTable``).
    public static let supportedGraphVersions: Set<Int64> = RecipeOperationTable.graphVersions
    /// The operations this build has a parameter parser for, by `id`, with the versions it reads.
    public static let parsedOperationVersions: [String: Set<Int64>] = [
        "exposure": [1],
        "basicTone": [1, 2],   // ADR-144: version 2 parses in every state; the codec decides whether it renders
        "whiteBalance": [1],
        "noiseReduction": [1],
        "sharpen": [1],
        "detailBand": DetailBandV2Switch.recipeVersions,   // version 2 only while DetailBandV2Switch is on
        "presence": [1, 2],    // ADR-144 (as basicTone)
        "colorMixer": [1],
        "toneCurve": [1, 2],
        "colorGrade": [1],
        "postCropVignette": [1, 2],
        "grain": [1, 4, 5],    // ADR-103: 4; ADR-144: 5 (as basicTone)
        "perspective": [1, 2],
        "crop": [1],
        "lensProfile": [1],
        "lensManual": [1],
        "caAuto": [1, 2],
        "cameraLook": [1],
        "defringe": [1],
        "dehaze": [1],
    ]
    public static let basicToneKeys: Set<String> = ["blacks", "contrast", "highlights", "shadows", "whites"]
    public static let topLevelKeys: Set<String> = [
        "acceptedArtifacts", "graphVersion", "maskRoots", "operations", "profileDependencies", "providerConfig",
        "schemaVersion", "sourceAssetID",
    ]
    public static let maximumOperations = 64
    public static let maximumArtifacts = 256
    /// The rendered-format provider this build renders (ADR-047). PhotoParsers depends on no
    /// project module, so the identity is repeated here; a Domain test compares the two.
    public static let renderedProviderID = "imageio-rendered"
    public static let renderedProviderVersion: Int64 = 1

    /// Decodes recipe bytes. `expectedAssetID` (lowercase hyphenated) is the owning asset.
    public static func decode(_ bytes: [UInt8], expectedAssetID: String? = nil) throws(ParseFailure) -> ParsedRecipe {
        let document = try StrictJSON.parse(bytes, limits: .recipe)
        guard case .object(let root) = document else {
            throw ParseFailure(.malformed, "a recipe must be a JSON object")
        }
        try requireKeys(root, Self.topLevelKeys, context: "recipe")

        let schemaVersion = try positiveInteger(root["schemaVersion"], context: "schemaVersion")
        guard schemaVersion == supportedSchemaVersion else {
            throw ParseFailure(.unsupported, "recipe schema \(schemaVersion) is not supported (this build reads 1)")
        }
        let graphVersion = try positiveInteger(root["graphVersion"], context: "graphVersion")
        guard supportedGraphVersions.contains(graphVersion) else {
            throw ParseFailure(.unsupported, "graph version \(graphVersion) is not supported (this build renders 1, 2 and 3)")
        }

        guard case .string(let assetID) = root["sourceAssetID"] else {
            throw ParseFailure(.malformed, "sourceAssetID must be a string")
        }
        guard isLowercaseUUID(assetID) else { throw ParseFailure(.malformed, "sourceAssetID is not a lowercase hyphenated UUID") }
        if let expectedAssetID, expectedAssetID != assetID {
            throw ParseFailure(.integrity, "sourceAssetID is not the owning asset")
        }

        let provider = try providerConfig(root["providerConfig"])
        let builtIn = try builtInLensCorrection(root["providerConfig"])
        let versioned = try versionedOperationList(root["operations"], graphVersion: graphVersion)

        guard case .array(let maskRoots) = root["maskRoots"] else { throw ParseFailure(.malformed, "maskRoots must be an array") }
        guard maskRoots.isEmpty else { throw ParseFailure(.unsupported, "mask graphs need a newer build") }
        guard case .array(let profiles) = root["profileDependencies"] else {
            throw ParseFailure(.malformed, "profileDependencies must be an array")
        }
        guard profiles.isEmpty else { throw ParseFailure(.unsupported, "profile dependencies need a newer build") }

        let artifacts = try artifactList(root["acceptedArtifacts"])
        return ParsedRecipe(
            schemaVersion: UInt32(schemaVersion), graphVersion: UInt32(graphVersion), sourceAssetID: assetID,
            providerConfig: provider, operations: versioned.map(\.operation), acceptedArtifacts: artifacts, builtInLensCorrection: builtIn,
            operationVersions: versioned.map(\.version)
        )
    }

    // MARK: Parts

    /// ADR-101: the optional member of a camera RAW configuration.
    static let builtInLensKey = "builtInLensCorrection"

    static func providerConfig(_ value: StrictJSONValue?) throws(ParseFailure) -> ParsedProviderConfig {
        guard case .object(let object) = value else { throw ParseFailure(.malformed, "providerConfig must be an object") }
        // ADR-101: `builtInLensCorrection` is an optional member of a camera RAW configuration only.
        let optional: Set<String> = object[builtInLensKey] != nil ? [builtInLensKey] : []
        if object["provider"] != nil {
            // A rendered (non-RAW) source: exactly {provider, version}.
            try requireKeys(object, ["provider", "version"], context: "providerConfig")
            guard case .string(let provider) = object["provider"], isToken(provider) else {
                throw ParseFailure(.malformed, "providerConfig.provider must be a printable ASCII token")
            }
            let version = try positiveInteger(object["version"], context: "providerConfig.version")
            guard provider == renderedProviderID else { throw ParseFailure(.unsupported, "rendered provider is not supported") }
            guard version == renderedProviderVersion else {
                throw ParseFailure(.unsupported, "rendered provider version \(version) is not supported (this build renders \(renderedProviderVersion))")
            }
            return .rendered(provider: provider, version: Int(version))
        }
        guard case .string(let selection) = object["decoderSelection"] else {
            throw ParseFailure(.malformed, "providerConfig.decoderSelection must be a string")
        }
        guard case .string(let kind) = object["kind"] else { throw ParseFailure(.malformed, "providerConfig.kind must be a string") }
        guard kind == "cameraRaw" else { throw ParseFailure(.unsupported, "provider kind is not supported") }
        switch selection {
        case "providerDefault":
            try requireKeys(object, Set(["decoderSelection", "kind"]).union(optional), context: "providerConfig")
            return .providerDefault(kind: kind)
        case "pinned":
            try requireKeys(object, Set(["decoderSelection", "decoderVersion", "kind", "providerID"]).union(optional), context: "providerConfig")
            guard case .string(let providerID) = object["providerID"], isToken(providerID) else {
                throw ParseFailure(.malformed, "providerConfig.providerID must be a printable ASCII token")
            }
            guard case .string(let decoderVersion) = object["decoderVersion"], isToken(decoderVersion) else {
                throw ParseFailure(.malformed, "providerConfig.decoderVersion must be a printable ASCII token")
            }
            return .pinned(kind: kind, providerID: providerID, decoderVersion: decoderVersion)
        default:
            throw ParseFailure(.unsupported, "decoder selection is not supported")
        }
    }

    /// ADR-101: `providerConfig.builtInLensCorrection`, exactly `{policy, rule, value}`; nil when absent.
    /// (``providerConfig(_:)`` has already refused it on a rendered configuration.)
    static func builtInLensCorrection(_ value: StrictJSONValue?) throws(ParseFailure) -> ParsedBuiltInLensCorrection? {
        guard case .object(let config) = value, let member = config[builtInLensKey] else { return nil }
        guard case .object(let object) = member else { throw ParseFailure(.malformed, "providerConfig.builtInLensCorrection must be an object") }
        try requireKeys(object, ["policy", "rule", "value"], context: "providerConfig.builtInLensCorrection")
        let policy = try positiveInteger(object["policy"], context: "providerConfig.builtInLensCorrection.policy")
        guard policy <= Int64(Int32.max) else { throw ParseFailure(.malformed, "providerConfig.builtInLensCorrection.policy is too large") }
        guard case .string(let rule) = object["rule"], isToken(rule) else {
            throw ParseFailure(.malformed, "providerConfig.builtInLensCorrection.rule must be a printable ASCII token")
        }
        let enabled: Bool
        switch object["value"] {
        case .string("on")?: enabled = true
        case .string("off")?: enabled = false
        default: throw ParseFailure(.malformed, "providerConfig.builtInLensCorrection.value must be on or off")
        }
        return ParsedBuiltInLensCorrection(policy: Int(policy), rule: rule, enabled: enabled)
    }

    /// The canonical position of a declared operation in the recipe array (graph v3; C-11,
    /// C16-1); nil for an id the graph does not declare.
    public static func graphSlot(_ id: String) -> Int? {
        RecipeOperationTable.entry(id)?.order
    }

    /// Reads the `operations` array in two passes, so that **a structural fault anywhere wins
    /// over "unsupported"**: a recipe is reported as needing a newer build only when everything
    /// this build can check about its operations is in order.
    /// 1. Structure of every element: the `{id, params, version}` key set, the canonical order,
    ///    no duplicate, and the graph-version gate.
    /// 2. Parameters of the operations this build implements (malformed parameters throw at
    ///    once); the first operation it cannot read is reported after the last element.
    static func operationList(_ value: StrictJSONValue?, graphVersion: Int64 = 3) throws(ParseFailure) -> [ParsedOperation] {
        try versionedOperationList(value, graphVersion: graphVersion).map(\.operation)
    }

    /// ``operationList(_:graphVersion:)`` with each element's recorded version (ADR-140).
    static func versionedOperationList(_ value: StrictJSONValue?, graphVersion: Int64 = 3) throws(ParseFailure)
        -> [(operation: ParsedOperation, version: Int)] {
        guard case .array(let elements) = value else { throw ParseFailure(.malformed, "operations must be an array") }
        guard elements.count <= maximumOperations else {
            throw ParseFailure(.limitExceeded, "more than \(maximumOperations) operations")
        }
        var headers: [(id: String, version: Int64, params: StrictJSONValue?, declared: Bool)] = []
        var lastOrder = -1
        for element in elements {
            guard case .object(let object) = element else { throw ParseFailure(.malformed, "an operation must be an object") }
            try requireKeys(object, ["id", "params", "version"], context: "operation")
            guard case .string(let id) = object["id"] else { throw ParseFailure(.malformed, "operation id must be a string") }
            let version = try positiveInteger(object["version"], context: "operation version")
            let declared = RecipeOperationTable.entry(id)
            if let declared {
                // Order and duplicates are checked before versions, so a duplicate is malformed
                // even when its version is unknown or its slot is not available.
                guard declared.order != lastOrder else { throw ParseFailure(.malformed, "\(id) appears twice") }
                guard declared.order > lastOrder else { throw ParseFailure(.malformed, "operations are not in the graph order") }
                lastOrder = declared.order
                // The graph-version gate: a recipe may carry only the operations of its own graph.
                guard graphVersion >= declared.firstGraphVersion else {
                    throw ParseFailure(.malformed, "\(id) is not an operation of graph \(graphVersion)")
                }
            }
            headers.append((id: id, version: version, params: object["params"], declared: declared != nil))
        }
        var operations: [(operation: ParsedOperation, version: Int)] = []
        var unsupported: ParseFailure?
        for header in headers {
            if let parsed = try parsedOperation(id: header.id, version: header.version, params: header.params) {
                operations.append((operation: parsed, version: Int(header.version)))
            } else if unsupported == nil {
                // A declared slot with no parser in this build (or a later version of an
                // implemented operation), or an id nobody declared: typed unsupported, never
                // skipped, parameters unread.
                unsupported = header.declared
                    ? ParseFailure(.unsupported, "operation \(header.id) version \(header.version) is not available in this build")
                    : ParseFailure(.unsupported, "operation \(isToken(header.id) ? header.id : "<non-token>") version \(header.version) is not supported")
            }
        }
        if let unsupported { throw unsupported }
        return operations
    }

    /// The parameter parsers of the operations this build implements; nil when this build has
    /// none for `(id, version)`. A slice that fills a slot adds its `case` here, in canonical
    /// order, with the parser itself in its own file, and its entry in
    /// ``parsedOperationVersions``.
    static func parsedOperation(id: String, version: Int64, params: StrictJSONValue?) throws(ParseFailure) -> ParsedOperation? {
        switch (id, version) {
        case ("whiteBalance", 1):
            return try whiteBalanceOperation(params)
        case ("noiseReduction", 1):
            return try noiseReductionOperation(params)
        case ("exposure", 1):
            return try exposureOperation(params)
        case ("dehaze", 1):
            return try dehazeOperation(params, version: Int(version))
        case ("detailBand", let recorded) where DetailBandV2Switch.recipeVersions.contains(recorded):
            return try detailBandOperation(params, version: Int(version))
        case ("basicTone", 1), ("basicTone", 2):
            // ADR-144: version 2 (T10 Whites/Blacks) has version 1's parameters; the version is in
            // `ParsedRecipe.operationVersions`.
            return try basicToneOperation(params)
        case ("sharpen", 1):
            return try sharpenOperation(params)
        case ("presence", 1), ("presence", 2):
            // ADR-144: version 2 (vibrance v2) has version 1's parameters; the version is in `ParsedRecipe.operationVersions`.
            return try presenceOperation(params)
        case ("colorMixer", 1):
            return try colorMixerOperation(params)
        case ("toneCurve", 1), ("toneCurve", 2):
            // ADR-140: version 2 (V5-PC) has version 1's parameters; the version is in `ParsedRecipe.operationVersions`.
            return try toneCurveOperation(params)
        case ("colorGrade", 1):
            return try colorGradeOperation(params)
        case ("postCropVignette", 1), ("postCropVignette", 2):
            // ADR-140: version 2 (VG-1) has version 1's parameters; the version is in `ParsedRecipe.operationVersions`.
            return try postCropVignetteOperation(params)
        case ("grain", 1), ("grain", 4), ("grain", 5):
            // ADR-144: version 5 (G12) has the parameters of versions 1 and 4; the operation carries its version.
            return try grainOperation(params, version: Int(version))
        case ("perspective", 1), ("perspective", 2):
            return try perspectiveOperation(params, version: Int(version))
        case ("crop", 1):
            return try cropOperation(params)
        case ("lensProfile", 1):
            return try lensProfileOperation(params)
        case ("lensManual", 1):
            return try lensManualOperation(params)
        case ("caAuto", 1), ("caAuto", 2):
            return try caAutoOperation(params, version: Int(version))
        case ("cameraLook", 1):
            return try cameraLookOperation(params)
        case ("defringe", 1):
            return try defringeOperation(params)
        default:
            return nil
        }
    }

    /// `exposure` version 1: `params` is exactly `{ev}`.
    static func exposureOperation(_ value: StrictJSONValue?) throws(ParseFailure) -> ParsedOperation {
        guard case .object(let params) = value else { throw ParseFailure(.malformed, "exposure params must be an object") }
        try requireKeys(params, ["ev"], context: "exposure params")
        guard case .number(let ev) = params["ev"] else { throw ParseFailure(.malformed, "exposure ev must be a number") }
        return .exposure(hundredths: try exposureHundredths(ev))
    }

    /// `basicTone` version 1: `params` is exactly the five fields, each an integer in −100…100,
    /// not all zero.
    static func basicToneOperation(_ value: StrictJSONValue?) throws(ParseFailure) -> ParsedOperation {
        guard case .object(let params) = value else { throw ParseFailure(.malformed, "basicTone params must be an object") }
        try requireKeys(params, basicToneKeys, context: "basicTone params")
        let contrast = try toneInteger(params["contrast"], context: "contrast")
        let highlights = try toneInteger(params["highlights"], context: "highlights")
        let shadows = try toneInteger(params["shadows"], context: "shadows")
        let whites = try toneInteger(params["whites"], context: "whites")
        let blacks = try toneInteger(params["blacks"], context: "blacks")
        guard contrast != 0 || highlights != 0 || shadows != 0 || whites != 0 || blacks != 0 else {
            throw ParseFailure(.malformed, "basicTone with every field 0 is encoded as no operation")
        }
        return .basicTone(contrast: contrast, highlights: highlights, shadows: shadows, whites: whites, blacks: blacks)
    }

    /// One `basicTone` field: a JSON integer in −100…100 (a fraction, an exponent form that is
    /// not an integer, or a value outside the range is malformed).
    static func toneInteger(_ value: StrictJSONValue?, context: String) throws(ParseFailure) -> Int {
        guard case .number(let number) = value, let integer = number.int64 else {
            throw ParseFailure(.malformed, "basicTone \(context) must be an integer")
        }
        guard integer >= -100, integer <= 100 else { throw ParseFailure(.malformed, "basicTone \(context) is outside -100...100") }
        return Int(integer)
    }

    /// The exact hundredth an `ev` number stands for. The binary64 value must equal
    /// `Double(h) / 100` for an integer `h` in −500…500, `h ≠ 0` (0.29 is stored as the
    /// nearest binary64 to 0.29, so `ev × 100` is not itself an integer).
    static func exposureHundredths(_ number: StrictJSONNumber) throws(ParseFailure) -> Int {
        let scaled = (number.value * 100).rounded(.toNearestOrAwayFromZero)
        guard scaled >= -500, scaled <= 500 else { throw ParseFailure(.malformed, "exposure is outside -5...+5 EV") }
        let hundredths = Int(scaled)
        guard Double(hundredths) / 100 == number.value else {
            throw ParseFailure(.malformed, "exposure is not an exact multiple of 0.01 EV")
        }
        guard hundredths != 0 else { throw ParseFailure(.malformed, "exposure 0 is encoded as no operation") }
        return hundredths
    }

    static func artifactList(_ value: StrictJSONValue?) throws(ParseFailure) -> [ParsedArtifactReference] {
        guard case .array(let elements) = value else { throw ParseFailure(.malformed, "acceptedArtifacts must be an array") }
        guard elements.count <= maximumArtifacts else {
            throw ParseFailure(.limitExceeded, "more than \(maximumArtifacts) accepted artifacts")
        }
        var references: [ParsedArtifactReference] = []
        var seen = Set<String>()
        for element in elements {
            guard case .object(let object) = element else { throw ParseFailure(.malformed, "an artifact reference must be an object") }
            try requireKeys(object, ["formatID", "formatVersion", "hash", "role"], context: "artifact reference")
            guard case .string(let hash) = object["hash"], hash.utf8.count == 64,
                  hash.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) })
            else { throw ParseFailure(.malformed, "artifact hash must be 64 lowercase hex digits") }
            guard case .string(let role) = object["role"], isToken(role) else {
                throw ParseFailure(.malformed, "artifact role must be a printable ASCII token")
            }
            guard case .string(let formatID) = object["formatID"], isToken(formatID) else {
                throw ParseFailure(.malformed, "artifact formatID must be a printable ASCII token")
            }
            let formatVersion = try positiveInteger(object["formatVersion"], context: "artifact formatVersion")
            guard formatVersion <= Int64(UInt32.max) else { throw ParseFailure(.malformed, "artifact formatVersion is out of range") }
            guard seen.insert(hash + "\u{0}" + role).inserted else {
                throw ParseFailure(.malformed, "duplicate artifact reference")
            }
            references.append(ParsedArtifactReference(hashHex: hash, role: role, formatID: formatID, formatVersion: UInt32(formatVersion)))
        }
        return references
    }

    // MARK: Helpers

    static func requireKeys(_ object: StrictJSONObject, _ expected: Set<String>, context: String) throws(ParseFailure) {
        let keys = Set(object.keys)
        guard keys == expected else {
            let missing = expected.subtracting(keys).count
            let extra = keys.subtracting(expected).count
            throw ParseFailure(.malformed, "\(context) has \(missing) missing and \(extra) unknown keys")
        }
    }

    static func positiveInteger(_ value: StrictJSONValue?, context: String) throws(ParseFailure) -> Int64 {
        guard case .number(let number) = value, let integer = number.int64 else {
            throw ParseFailure(.malformed, "\(context) must be an integer")
        }
        guard integer >= 1 else { throw ParseFailure(.malformed, "\(context) must be at least 1") }
        return integer
    }

    /// 1…64 printable ASCII characters without spaces (identifiers, versions, roles).
    static func isToken(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        return !bytes.isEmpty && bytes.count <= 64 && bytes.allSatisfy { $0 > 0x20 && $0 < 0x7F }
    }

    /// `xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx`, lowercase hex.
    static func isLowercaseUUID(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard bytes.count == 36 else { return false }
        for (index, byte) in bytes.enumerated() {
            if index == 8 || index == 13 || index == 18 || index == 23 {
                guard byte == UInt8(ascii: "-") else { return false }
            } else {
                guard (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x66) else { return false }
            }
        }
        return true
    }
}
