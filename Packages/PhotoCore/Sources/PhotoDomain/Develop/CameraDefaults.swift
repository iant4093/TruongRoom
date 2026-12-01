import Foundation

/// The app-wide camera defaults (S18b; S18 brief section 3.3; ADR-083 item 3): for a camera model
/// that has a bundled look, whether new photos start with it. Stored in
/// `Application Support/TruongRoom/CameraDefaults.json` (PhotoFiles `CameraDefaultsStore`),
/// written atomically and read through PhotoParsers' strict reader.
///
/// It stores the look **id** only. The version applied is the newest version of that id this copy
/// of the app has at the moment the default is applied, and the recipe pins that exact version
/// and hash. Out of the box every camera is Apple native
/// (``CameraLookText/newPhotosStartWithLookByDefault``; U18-8).
public struct CameraDefaultEntry: Sendable, Hashable {
    public static let maximumTextBytes = 256

    public let make: String
    public let model: String
    /// nil: Apple native for this camera (an explicit "off" that survives a later default-on).
    public let lookID: String?

    public init(make: String, model: String, lookID: String?) throws(PhotoError) {
        for text in [make, model] {
            guard !text.trimmingCharacters(in: .whitespaces).isEmpty, text.utf8.count <= Self.maximumTextBytes,
                  text.unicodeScalars.allSatisfy({ $0.value >= 0x20 })
            else { throw PhotoError(.invalidInput, safeDiagnostic: "a camera default needs a camera make and model") }
        }
        if let lookID, !CameraLookReference.isValidID(lookID) {
            throw PhotoError(.invalidInput, safeDiagnostic: "a camera default names an invalid look id")
        }
        self.make = make
        self.model = model
        self.lookID = lookID
    }

    /// The camera key (case-insensitive, white space collapsed: S17's camera identity rule).
    public var key: String { CameraDefaults.key(make: make, model: model) }
}

public struct CameraDefaults: Sendable, Hashable {
    public static let formatVersion = 1
    public static let maximumEntries = 256
    public static let maximumByteCount = 128 * 1024

    /// One entry per camera, in the order they were first set.
    public let entries: [CameraDefaultEntry]

    public init(entries: [CameraDefaultEntry]) throws(PhotoError) {
        guard entries.count <= Self.maximumEntries else {
            throw PhotoError(.invalidInput, safeDiagnostic: "at most \(Self.maximumEntries) camera defaults are allowed")
        }
        guard Set(entries.map(\.key)).count == entries.count else {
            throw PhotoError(.invalidInput, safeDiagnostic: "a camera has two defaults")
        }
        self.entries = entries
    }

    private init(unchecked entries: [CameraDefaultEntry]) {
        self.entries = entries
    }

    /// No file yet, or an unreadable one: every camera is Apple native.
    public static let none = CameraDefaults(unchecked: [])

    public static func key(make: String, model: String) -> String {
        LensRules.normalized(make) + "\u{1F}" + LensRules.normalized(model)
    }

    /// The entry of a camera; nil when the user never chose for it.
    public func entry(make: String?, model: String?) -> CameraDefaultEntry? {
        guard let make, let model else { return nil }
        let wanted = Self.key(make: make, model: model)
        return entries.first { $0.key == wanted }
    }

    /// The look id new photos of this camera start with; nil for Apple native. A camera without
    /// an entry follows ``CameraLookText/newPhotosStartWithLookByDefault`` (off), for which the
    /// caller passes the id of the camera's bundled look as `fallback`.
    public func lookID(make: String?, model: String?, fallback: String? = nil) -> String? {
        if let entry = entry(make: make, model: model) { return entry.lookID }
        return CameraLookText.newPhotosStartWithLookByDefault ? fallback : nil
    }

    /// These defaults with one camera's choice replaced (or added).
    public func setting(lookID: String?, make: String, model: String) throws(PhotoError) -> CameraDefaults {
        let replacement = try CameraDefaultEntry(make: make, model: model, lookID: lookID)
        var updated = entries
        if let index = updated.firstIndex(where: { $0.key == replacement.key }) {
            updated[index] = replacement
        } else {
            updated.append(replacement)
        }
        return try CameraDefaults(entries: updated)
    }

    /// `{"defaults":[{"lookID":"…"|null,"make":"…","model":"…"}],"version":1}` (sorted keys, no
    /// whitespace; PhotoParsers' `CameraDefaultsDocumentParser` reads exactly this).
    public func encoded() throws(PhotoError) -> Data {
        let data = try CanonicalJSON.encode(CameraDefaultsFileElement(entries: entries))
        guard data.count <= Self.maximumByteCount else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the camera defaults are \(data.count) bytes; at most \(Self.maximumByteCount) are allowed")
        }
        return data
    }
}

private struct CameraDefaultsFileElement: Encodable {
    let entries: [CameraDefaultEntry]

    enum CodingKeys: String, CodingKey { case defaults, version }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(entries.map(CameraDefaultEntryElement.init), forKey: .defaults)
        try container.encode(CameraDefaults.formatVersion, forKey: .version)
    }
}

private struct CameraDefaultEntryElement: Encodable {
    let entry: CameraDefaultEntry

    enum CodingKeys: String, CodingKey { case lookID, make, model }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(entry.lookID, forKey: .lookID)
        try container.encode(entry.make, forKey: .make)
        try container.encode(entry.model, forKey: .model)
    }
}

/// What the camera part of a defaults step decided for one photo (S18b; brief section 6): the
/// import-defaults step and "Apply Camera Default to Selected" use the same rule.
public enum CameraDefaultDecision: Sendable, Hashable {
    /// The photo's camera has a default look that applies: select it.
    case apply(CameraLookDescriptor)
    /// No default is set for this camera (or the camera is not recorded): the photo is left alone.
    case noDefault
    /// The default names a look this copy does not have, or one that does not apply to this photo.
    case unavailable(reason: String)

    /// Reason tokens of the skipped cases (batch items; 1…64 printable ASCII bytes).
    public static let noDefaultReason = "cameraNoDefault"
    public static let lookUnavailableReason = "cameraLookUnavailable"
    public static let renderedReason = "cameraRenderedFile"
    public static let noRecordReason = "cameraNoRecord"
    /// Batch B1-J (orchestrator decision 4 of batch B1-H for the Profile row): an import-time step (a
    /// sidecar, the import's preset) stated the photo's profile; the import default does not replace it.
    public static let statedAtImportReason = "cameraProfileStatedAtImport"
}

public enum CameraDefaultsPlanner {
    /// The decision for a photo of this camera, given the looks this copy can render (`looks`:
    /// every available descriptor).
    public static func decision(
        defaults: CameraDefaults, looks: [CameraLookDescriptor], make: String?, model: String?, providerID: String?, isRendered: Bool
    ) -> CameraDefaultDecision {
        if isRendered { return .unavailable(reason: CameraDefaultDecision.renderedReason) }
        // The newest version of each look for this camera; a test look is never a default candidate
        // unless the user (a test run) chose it explicitly in the defaults file.
        let forCamera = looks.filter { $0.matchesCamera(make: make, model: model) }
        let fallback = forCamera.filter { !$0.isTestLook }.max { $0.reference.version < $1.reference.version }?.reference.id
        guard let wanted = defaults.lookID(make: make, model: model, fallback: fallback) else { return .noDefault }
        guard let look = forCamera.filter({ $0.reference.id == wanted }).max(by: { $0.reference.version < $1.reference.version }) else {
            return .unavailable(reason: CameraDefaultDecision.lookUnavailableReason)
        }
        if let reason = CameraLookApplicability.reason(look, make: make, model: model, providerID: providerID, isRendered: isRendered) {
            return .unavailable(reason: reason.token)
        }
        return .apply(look)
    }
}
