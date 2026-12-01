import Foundation

/// A recipe's reference to one immutable camera look (S18a; S18 brief section 3.1; OP-LOOK-1 v1):
/// the look's `id` and `version`, and the SHA-256 of the look file's bytes. The hash is part of
/// the recipe bytes, so the recipe hash, the preview cache key and the export dependency hash
/// change with the look's content and with nothing else of it; a later build can never change an
/// old edit (docs/11: one graph, pinned data).
public struct CameraLookReference: Sendable, Hashable {
    public static let maximumIDBytes = 64
    public static let versionRange: ClosedRange<Int> = 1...65535

    /// 1…64 bytes of `[a-z0-9.-]`.
    public let id: String
    /// 1…65535. (`id`, `version`) is immutable: new numbers are a new version.
    public let version: Int
    /// SHA-256 of the look file's bytes.
    public let sha256: SHA256Digest

    public init(id: String, version: Int, sha256: SHA256Digest) throws(PhotoError) {
        guard Self.isValidID(id) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "a camera look id is 1 to 64 characters of a-z, 0-9, dot and hyphen")
        }
        guard Self.versionRange.contains(version) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "a camera look version is 1 to 65535")
        }
        self.id = id
        self.version = version
        self.sha256 = sha256
    }

    /// 1…64 bytes of `[a-z0-9.-]` (the same rule as the look file and the recipe parser).
    public static func isValidID(_ id: String) -> Bool {
        let bytes = Array(id.utf8)
        guard !bytes.isEmpty, bytes.count <= maximumIDBytes else { return false }
        return bytes.allSatisfy { byte in
            (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z")) || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
                || byte == UInt8(ascii: ".") || byte == UInt8(ascii: "-")
        }
    }

    /// `<id>@<version>`: the settings-row and report token (never the hash).
    public var token: String { "\(id)@\(version)" }
}

/// The `cameraLook` operation of a recipe (S18a; graph v3 slot `cameraLook`, after `lensManual`
/// and before `exposure`): **absent = Apple native**, present = exactly one look reference. There
/// is no stored-but-inert state, so recipe identity equals render identity (operator sheet 0.6).
public struct CameraLookValues: Sendable, Hashable {
    public static let operationID = "cameraLook"
    public static let algorithmVersion = 1
    /// The settings-row token of "no look".
    public static let nativeToken = "native"

    /// nil: Apple's native rendering (no operation, no graph node).
    public let look: CameraLookReference?

    public init(look: CameraLookReference? = nil) {
        self.look = look
    }

    /// Apple native: no operation.
    public static let identity = CameraLookValues()

    public var isIdentity: Bool { look == nil }
    /// Recipe identity is render identity for this operation.
    public var isRecipeIdentity: Bool { look == nil }
    public var isRenderIdentity: Bool { look == nil }

    /// `native` or `<id>@<version>` (Copy / Paste / Sync row value; reports).
    public var token: String { look?.token ?? Self.nativeToken }
}

/// `{"id":"cameraLook","params":{"look":{"id":"…","sha256":"<64 lowercase hex>","version":1}},"version":1}`
/// (sorted keys, through ``RecipeEncoder``). Never encoded for ``CameraLookValues/identity``:
/// identity is no operation.
public struct CameraLookOperationElement: Sendable, Hashable, Encodable {
    public let reference: CameraLookReference

    public init(_ reference: CameraLookReference) {
        self.reference = reference
    }

    enum CodingKeys: String, CodingKey {
        case id, params, version
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(CameraLookValues.operationID, forKey: .id)
        try container.encode(CameraLookParameters(reference), forKey: .params)
        try container.encode(CameraLookValues.algorithmVersion, forKey: .version)
    }
}

/// The `params` object of `cameraLook` v1: exactly `{look: {id, sha256, version}}`.
public struct CameraLookParameters: Sendable, Hashable, Encodable {
    public let reference: CameraLookReference

    public init(_ reference: CameraLookReference) {
        self.reference = reference
    }

    enum CodingKeys: String, CodingKey {
        case look
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(CameraLookReferenceEncoding(reference), forKey: .look)
    }
}

/// `{"id":"…","sha256":"…","version":1}`.
public struct CameraLookReferenceEncoding: Sendable, Hashable, Encodable {
    public let reference: CameraLookReference

    public init(_ reference: CameraLookReference) {
        self.reference = reference
    }

    enum CodingKeys: String, CodingKey {
        case id, sha256, version
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(reference.id, forKey: .id)
        try container.encode(reference.sha256.hex, forKey: .sha256)
        try container.encode(reference.version, forKey: .version)
    }
}

/// What the Profile menu selected (S18b): the recipe value and the name the history step shows.
/// The name is the look's display name **at the time of the edit**; it is command provenance,
/// never part of the recipe.
public struct CameraLookSelection: Sendable, Hashable {
    public let values: CameraLookValues
    /// "Faithful (matched)", "TEST LOOK A (synthetic)", or ``CameraLookText/nativeName`` for no look.
    public let displayName: String
    /// Why the profile changed (the history label's form).
    public let step: CameraLookStep

    public init(values: CameraLookValues, displayName: String, step: CameraLookStep = .choose) {
        self.values = values
        self.displayName = displayName
        self.step = step
    }

    /// Apple native chosen in the menu.
    public static let native = CameraLookSelection(values: .identity, displayName: CameraLookText.nativeName)

    /// "Use Apple Native" on a photo whose look this copy does not include.
    public static let useNative = CameraLookSelection(values: .identity, displayName: CameraLookText.nativeName, step: .useNative)

    public var historyLabel: String { CameraLookText.historyLabel(displayName: displayName) }
}

/// Why a `cameraLook` edit was written.
public enum CameraLookStep: String, Sendable, Hashable, Codable, CaseIterable {
    /// The Profile menu.
    case choose
    /// "Use Apple Native" on a photo whose look is missing (brief section 2).
    case useNative
}

extension CameraLookSelection: Encodable {
    enum CodingKeys: String, CodingKey {
        case look, name, step
    }

    /// `{"look":{"id":"…","sha256":"…","version":1},"name":"Faithful (matched)","step":"choose"}`
    /// (`look` null for Apple native).
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(values.look.map(CameraLookReferenceEncoding.init), forKey: .look)
        try container.encode(displayName, forKey: .name)
        try container.encode(step.rawValue, forKey: .step)
    }
}
