import Foundation

/// One field of OP-GRAIN-1 (`grain` v1; S10–S15 operator sheets section 6.2).
public enum GrainField: String, Sendable, Hashable, CaseIterable, Codable {
    case amount
    case size
    case roughness

    /// The row title ("Amount").
    public var label: String {
        switch self {
        case .amount: "Amount"
        case .size: "Size"
        case .roughness: "Roughness"
        }
    }

    /// The history label ("Grain Size"; menus read "Undo Grain Size").
    public var historyLabel: String { "Grain \(label)" }

    /// The slider row's control identifier (`grain.amount`; accessibility id `develop.grain.amount`).
    public var controlID: String { "grain.\(rawValue)" }

    /// Lightroom's defaults: 0 / 25 / 50.
    public var defaultValue: Int {
        switch self {
        case .amount: 0
        case .size: 25
        case .roughness: 50
        }
    }

    /// The rows of the Grain section in display order (Lightroom's order).
    public static let displayOrder: [GrainField] = [.amount, .size, .roughness]
}

/// The grain seed a new grain operation stores, and the rule older recipes recorded.
///
/// **ADR-103 (Lightroom's rule):** every new grain operation stores the same fixed seed
/// ``lightroomLike`` (`0x54524731`, "TRG1"), on every variant: first edits, virtual copies, re-imports,
/// pasted or synced settings, presets and Lightroom sidecars or catalogs alike. Lightroom Classic shows
/// one fixed, image-anchored noise field (E-LRP batch 3, `grain-seed-2026-10-24/REPORT.md`): it does
/// not depend on the file name, the import, the catalog or the virtual copy. The lattice stays anchored
/// to the full-resolution image's top-left pixel (frame T), so two photos with the same settings show
/// the same field, shifted by the difference of their crop origins.
///
/// The seed is still **stored** in the recipe and never derived at render time: preview, 100% and
/// export read the stored number, so a later change of the rule is again a version change. Recipes
/// written before ADR-103 keep the seed they stored (``variantDerived(for:)``, S15's rule) and render
/// bit-identically until Update to Current Process.
///
/// PhotoDomain imports Foundation only, so the one-block SHA-256 the S15 rule needs (a 21-byte
/// message) is written out here; `S15DomainTests` checks it against the independent oracle's `hashlib`.
public enum GrainSeed {
    /// The ASCII bytes of "grain".
    static let suffix: [UInt8] = [0x67, 0x72, 0x61, 0x69, 0x6E]

    /// ADR-103: the one seed every new grain operation stores ("TRG1").
    public static let lightroomLike: UInt32 = 0x5452_4731

    /// The seed the edit (or import, paste, preset) that creates the grain operation on `variantID`
    /// stores: ``lightroomLike`` for every variant (ADR-103). The variant is not an input; the parameter
    /// keeps every caller explicit about which photo gets the new operation.
    public static func newOperation(for variantID: VariantID) -> UInt32 {
        _ = variantID
        return lightroomLike
    }

    /// S15's rule, kept for recipes written before ADR-103 and their oracle: the first four bytes,
    /// big-endian, of SHA-256(the variant's 16 id bytes in network order ‖ "grain"). No new operation
    /// stores it.
    public static func variantDerived(for variantID: VariantID) -> UInt32 {
        firstWord(ofSHA256: variantID.networkOrderBytes + suffix)
    }

    private static let initial: [UInt32] = [
        0x6A09E667, 0xBB67AE85, 0x3C6EF372, 0xA54FF53A, 0x510E527F, 0x9B05688C, 0x1F83D9AB, 0x5BE0CD19,
    ]

    private static let roundConstants: [UInt32] = [
        0x428A2F98, 0x71374491, 0xB5C0FBCF, 0xE9B5DBA5, 0x3956C25B, 0x59F111F1,
        0x923F82A4, 0xAB1C5ED5, 0xD807AA98, 0x12835B01, 0x243185BE, 0x550C7DC3,
        0x72BE5D74, 0x80DEB1FE, 0x9BDC06A7, 0xC19BF174, 0xE49B69C1, 0xEFBE4786,
        0x0FC19DC6, 0x240CA1CC, 0x2DE92C6F, 0x4A7484AA, 0x5CB0A9DC, 0x76F988DA,
        0x983E5152, 0xA831C66D, 0xB00327C8, 0xBF597FC7, 0xC6E00BF3, 0xD5A79147,
        0x06CA6351, 0x14292967, 0x27B70A85, 0x2E1B2138, 0x4D2C6DFC, 0x53380D13,
        0x650A7354, 0x766A0ABB, 0x81C2C92E, 0x92722C85, 0xA2BFE8A1, 0xA81A664B,
        0xC24B8B70, 0xC76C51A3, 0xD192E819, 0xD6990624, 0xF40E3585, 0x106AA070,
        0x19A4C116, 0x1E376C08, 0x2748774C, 0x34B0BCB5, 0x391C0CB3, 0x4ED8AA4A,
        0x5B9CCA4F, 0x682E6FF3, 0x748F82EE, 0x78A5636F, 0x84C87814, 0x8CC70208,
        0x90BEFFFA, 0xA4506CEB, 0xBEF9A3F7, 0xC67178F2,
    ]

    private static func rotateRight(_ value: UInt32, _ count: UInt32) -> UInt32 {
        (value >> count) | (value << (32 - count))
    }

    /// The first 32 bits (big-endian) of the SHA-256 of a message of at most 55 bytes (one
    /// block: FIPS 180-4 sections 5.1.1 and 6.2). A longer message is a programming error.
    static func firstWord(ofSHA256 message: [UInt8]) -> UInt32 {
        precondition(message.count <= 55, "the one-block SHA-256 takes at most 55 bytes")
        var block = [UInt8](repeating: 0, count: 64)
        for (index, byte) in message.enumerated() { block[index] = byte }
        block[message.count] = 0x80
        let bits = UInt64(message.count) * 8
        for index in 0..<8 {
            block[56 + index] = UInt8(truncatingIfNeeded: bits >> UInt64(8 * (7 - index)))
        }
        var words = [UInt32](repeating: 0, count: 64)
        for index in 0..<16 {
            let offset = index * 4
            words[index] = UInt32(block[offset]) << 24 | UInt32(block[offset + 1]) << 16 | UInt32(block[offset + 2]) << 8
                | UInt32(block[offset + 3])
        }
        for index in 16..<64 {
            let w15 = words[index - 15]
            let w2 = words[index - 2]
            let s0 = rotateRight(w15, 7) ^ rotateRight(w15, 18) ^ (w15 >> 3)
            let s1 = rotateRight(w2, 17) ^ rotateRight(w2, 19) ^ (w2 >> 10)
            words[index] = words[index - 16] &+ s0 &+ words[index - 7] &+ s1
        }
        var a = initial[0], b = initial[1], c = initial[2], d = initial[3]
        var e = initial[4], f = initial[5], g = initial[6], h = initial[7]
        for index in 0..<64 {
            let big1 = rotateRight(e, 6) ^ rotateRight(e, 11) ^ rotateRight(e, 25)
            let choice = (e & f) ^ (~e & g)
            let t1 = h &+ big1 &+ choice &+ roundConstants[index] &+ words[index]
            let big0 = rotateRight(a, 2) ^ rotateRight(a, 13) ^ rotateRight(a, 22)
            let majority = (a & b) ^ (a & c) ^ (b & c)
            let t2 = big0 &+ majority
            h = g
            g = f
            f = e
            e = d &+ t1
            d = c
            c = b
            b = a
            a = t1 &+ t2
        }
        return initial[0] &+ a
    }
}

/// The parameters of `grain` (Lightroom's numbers and ranges: amount, size and roughness 0…100,
/// defaults 0 / 25 / 50; `crs:GrainAmount`, `crs:GrainSize`, `crs:GrainFrequency`), the stored seed and
/// the operation version that renders them. Adobe's noise pattern is not reproduced, and no pixel match
/// with Lightroom is claimed for any value.
///
/// **Versions (ADR-103, under ADR-100.1).** Version 1 is OP-GRAIN-1 (S15: on Oklab L with a bump, a
/// lattice between pixel centres). Version 4 is E-FX card 3's grain v4 (frozen `ae6bc45c…`, arm G4: a
/// pixel-aligned lattice, a fine-size high-pass, Lightroom-fitted knot laws and a constant tone weight
/// in `V = Y^(1/γ)`; versions 2 and 3 were lab cards only and never stored). Version 5 is G12 (ADR-144 item 1(c):
/// blur-mix, a two-octave DoG field and a per-channel gain in linear ProPhoto; the same fixed seed as version 4); it
/// exists only with ``ProcessBump2/isEnabled``. **The recorded version is
/// kept**, as for `perspective` (ADR-099.3): decoded values carry their version, an edit keeps it, and
/// only the edit that creates the operation records ``algorithmVersion``. A version-1 recipe therefore
/// renders bit-identically until Update to Current Process (ADR-100.1).
///
/// **The seed and the two identities** (operator sheets 0.6 and 6.2):
/// - the operation is **present in the recipe** exactly when it has a seed. The seed is assigned
///   by the first edit that changes a grain field on the variant (``with(_:_:seed:)``; since ADR-103
///   ``GrainSeed/lightroomLike``), is kept by every later edit, including one that returns every field
///   to its default, and goes away only when undo returns to a revision without the operation;
/// - the operation has a **graph node** only when the amount is not 0.
///
/// Values without a seed are therefore always the defaults; the initializer refuses anything
/// else, so a recipe can never carry grain whose pattern is undefined.
public struct GrainValues: Sendable, Hashable, CustomStringConvertible {
    public static let operationID = "grain"
    /// The version new operations record: 5 (G12, ADR-144) when ``ProcessBump2/isEnabled``, else 4 (ADR-103, E-FX card 3's
    /// grain v4). Inside ``testLegacyCreation`` it is 1 (S15's state, before ADR-103).
    public static var algorithmVersion: Int {
        if testLegacyCreation == true { return legacyVersion }
        return ProcessBump2.isEnabled ? 5 : 4
    }
    /// S15's OP-GRAIN-1, kept for the recipes that recorded it.
    public static let legacyVersion = 1
    /// ADR-103's grain v4 (E-FX card 3), kept for the recipes that recorded it. Renderers compare with this, never with
    /// ``algorithmVersion`` (which follows ``ProcessBump2`` and is 5 once it ships; ADR-144 L-REG).
    public static let v4Version = 4
    /// The versions this build renders (version 5 only with ``ProcessBump2/isEnabled``).
    public static var renderableVersions: Set<Int> { ProcessBump2.isEnabled ? [1, 4, 5] : [1, 4] }
    /// Tests and the DurabilityHost only (never product code): `GrainValues.$testLegacyCreation.withValue(true) { … }`
    /// makes the edit that creates a grain operation record version 1, as a build before ADR-103 did (S15; the caller
    /// offers the variant-derived seed, ``GrainSeed/variantDerived(for:)``), so the state such a build left can be made
    /// with real edits. A task-local value: it reaches the edit tasks started inside it, nothing else.
    @_spi(Testing) @TaskLocal public static var testLegacyCreation: Bool?
    public static let minimum = 0
    public static let maximum = 100
    /// Arrow-key step and Shift+arrow fine step (brief section 7; to be verified against Lightroom).
    public static let keyboardStep = 5
    public static let fineStep = 1
    /// What the Size and Roughness rows show while the amount is 0.
    public static let inactiveRowReason = "Raise Amount above 0 to use Size and Roughness"

    /// No seed and every field at its default, at ``algorithmVersion`` (computed: it follows ``ProcessBump2``).
    public static var identity: GrainValues { GrainValues(unchecked: 0, 25, 50, nil, version: algorithmVersion) }

    public let amount: Int
    public let size: Int
    public let roughness: Int
    /// The stored seed of the noise lattice; nil exactly when the operation is absent.
    public let seed: UInt32?
    /// The operation version that renders these values (1, 4 or 5; ``algorithmVersion`` without an operation).
    public let version: Int

    private init(unchecked amount: Int, _ size: Int, _ roughness: Int, _ seed: UInt32?, version: Int) {
        self.amount = amount
        self.size = size
        self.roughness = roughness
        self.seed = seed
        // No operation, nothing to version: values without a seed always carry the current version.
        self.version = seed == nil ? Self.algorithmVersion : version
    }

    /// Validation before any graph execution: a value outside 0…100, a non-default value without a
    /// seed, or a version this build does not render, is `invalidInput`.
    public init(amount: Int = 0, size: Int = 25, roughness: Int = 50, seed: UInt32?, version: Int = GrainValues.algorithmVersion) throws(PhotoError) {
        for (field, value) in [(GrainField.amount, amount), (.size, size), (.roughness, roughness)] {
            guard (Self.minimum...Self.maximum).contains(value) else {
                throw PhotoError(.invalidInput, safeDiagnostic: "grain \(field.rawValue) \(value) is outside 0...100")
            }
        }
        guard seed != nil || (amount == GrainField.amount.defaultValue && size == GrainField.size.defaultValue
            && roughness == GrainField.roughness.defaultValue) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "grain values need a seed")
        }
        guard Self.renderableVersions.contains(version) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "grain version \(version) is not rendered by this build")
        }
        self.init(unchecked: amount, size, roughness, seed, version: version)
    }

    public static func clamp(_ value: Int) -> Int { min(max(value, minimum), maximum) }

    public subscript(field: GrainField) -> Int {
        switch field {
        case .amount: amount
        case .size: size
        case .roughness: roughness
        }
    }

    /// The same values with one field changed (clamped to 0…100), **at `self`'s version**: an edit
    /// never changes the operator.
    ///
    /// `seed` is the seed a new operation stores (``GrainSeed/newOperation(for:)``). It is used only
    /// when these values have none **and** the change leaves a field off its default: that is the
    /// edit that creates the operation, which records ``algorithmVersion``. A stored seed (and its
    /// version) is always kept. Without a stored seed and without `seed`, the values are returned
    /// unchanged (grain cannot exist without a seed).
    public func with(_ field: GrainField, _ value: Int, seed newSeed: UInt32?) -> GrainValues {
        let clamped = Self.clamp(value)
        let amount = field == .amount ? clamped : amount
        let size = field == .size ? clamped : size
        let roughness = field == .roughness ? clamped : roughness
        if let seed {
            return GrainValues(unchecked: amount, size, roughness, seed, version: version)
        }
        let allDefault = amount == GrainField.amount.defaultValue && size == GrainField.size.defaultValue
            && roughness == GrainField.roughness.defaultValue
        guard !allDefault, let newSeed else { return self }
        return GrainValues(unchecked: amount, size, roughness, newSeed, version: Self.algorithmVersion)
    }

    /// ADR-103 with ADR-100.1: the same slider values at the current version with the fixed seed
    /// (Update to Current Process; ADR-144: version 5 from 1 and from 4, G12 keeps the fixed seed). Values without an
    /// operation are returned unchanged.
    public var atCurrentProcess: GrainValues {
        guard seed != nil else { return self }
        return GrainValues(unchecked: amount, size, roughness, GrainSeed.lightroomLike, version: Self.algorithmVersion)
    }

    /// A stored operation that is not at the current version with the fixed seed.
    public var needsProcessUpdate: Bool { seed != nil && (version != Self.algorithmVersion || seed != GrainSeed.lightroomLike) }

    /// No seed: the operation is absent from the recipe (every field is then its default).
    public var isRecipeIdentity: Bool { seed == nil }
    /// Amount 0: the operation has no graph node (an exact bypass; GR-F4).
    public var isRenderIdentity: Bool { amount == 0 }
    public var isIdentity: Bool { isRecipeIdentity }

    /// Size and Roughness shape grain that is there: their rows are disabled at amount 0 (the
    /// stored values are kept).
    public var shapeRowsApply: Bool { amount > 0 }

    public var description: String {
        let base = "amount \(amount), size \(size), roughness \(roughness), seed \(seed.map(String.init) ?? "none")"
        return seed == nil || version == Self.legacyVersion ? base : base + ", version \(version)"
    }
}

/// The encoder element of one `grain` operation, at the values' own version (versions 1, 4 and 5
/// have the same parameters):
/// `{"id":"grain","params":{"amount":10,"roughness":38,"seed":1414678321,"size":20},"version":4}`
/// (a version-1 recipe re-encodes as version 1, byte for byte).
/// All four keys are always present; the strict decoder requires exactly them. An operation
/// without a seed is never encoded (``GrainValues/isRecipeIdentity``); should one reach the
/// encoder, it throws instead of inventing a seed.
public struct GrainOperationElement: Sendable, Hashable, Encodable {
    public let grain: GrainValues

    public init(_ grain: GrainValues) {
        self.grain = grain
    }

    enum CodingKeys: String, CodingKey {
        case id, params, version
    }

    private struct Parameters: Encodable {
        let amount: Int
        let roughness: Int
        let seed: UInt32
        let size: Int
    }

    public func encode(to encoder: any Encoder) throws {
        guard let seed = grain.seed else {
            throw EncodingError.invalidValue(grain, EncodingError.Context(codingPath: encoder.codingPath,
                                                                          debugDescription: "a grain operation needs its seed"))
        }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(GrainValues.operationID, forKey: .id)
        try container.encode(Parameters(amount: grain.amount, roughness: grain.roughness, seed: seed, size: grain.size), forKey: .params)
        try container.encode(grain.version, forKey: .version)
    }
}
