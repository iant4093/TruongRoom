import Foundation

/// The naming part of a configuration: a filename template (version 2), the Custom Text and the
/// start number of `{seq}` (Lightroom's "Start Number"; default 1).
public struct ExportNamingSpec: Sendable, Hashable {
    public static let maximumStart = FilenameTemplate.maximumSequenceStart
    public static let maximumCustomBytes = 255

    public let template: FilenameTemplate
    public let custom: String?
    public let start: Int

    public init(template: FilenameTemplate = .defaultExport, custom: String? = nil, start: Int = 1) {
        self.template = template
        self.custom = custom.flatMap { $0.isEmpty ? nil : $0 }
        self.start = min(max(start, 0), Self.maximumStart)
    }

    /// ADR-052 item 4: `{originalStem}{variantSuffix}`, no custom text, start 1.
    public static let standard = ExportNamingSpec()

    /// Why this naming cannot be queued, or nil.
    public var problem: String? {
        if template.usesCustomText, (custom ?? "").trimmingCharacters(in: .whitespaces).isEmpty {
            return "The file name template uses Custom Text; type it."
        }
        if let custom, custom.utf8.count > Self.maximumCustomBytes { return "Custom Text is at most 255 bytes." }
        if let custom, custom.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            return "Custom Text can't contain control characters."
        }
        return nil
    }
}

/// One export preset (S21 brief 5.1; ADR-052 item 3): a **global file**
/// `Application Support/TruongRoom/Export/Presets/<uuid>.trexport.json`, shared by every
/// catalog. A job never depends on it: Queue Export freezes a full copy of the settings, the
/// destination and the naming into the job intent, so renaming, updating or deleting a preset
/// never changes a queued or finished job.
///
/// The file is sorted-key JSON (``canonicalBytes()``), at most 256 KiB, read back by
/// PhotoParsers' strict `ExportPresetDecoder`. Watermark fields belong to S21c (the settings'
/// `watermark` reference); this type carries them through unchanged.
public struct ExportPreset: Sendable, Hashable, Identifiable {
    public static let schema = 1
    public static let maximumBytes = 256 * 1024
    public static let fileSuffix = ".trexport.json"
    public static let maximumNameBytes = 256

    public let id: UUID
    public let name: String
    public let group: String?
    public let settings: ExportSettings
    public let destination: ExportDestinationSpec
    public let naming: ExportNamingSpec

    public init(id: UUID = UUID(), name: String, group: String? = nil, settings: ExportSettings, destination: ExportDestinationSpec,
                naming: ExportNamingSpec) {
        self.id = id
        self.name = name
        self.group = group.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
        self.settings = settings
        self.destination = destination
        self.naming = naming
    }

    /// `<lowercase uuid>.trexport.json`.
    public var fileName: String { Self.fileName(for: id) }

    public static func fileName(for id: UUID) -> String { id.uuidString.lowercased() + fileSuffix }

    /// The preset ID a file name stands for, or nil when the name is not ours.
    public static func id(fromFileName name: String) -> UUID? {
        guard name.hasSuffix(fileSuffix) else { return nil }
        let stem = String(name.dropLast(fileSuffix.count))
        guard stem == stem.lowercased(), stem.utf8.count == 36, let id = UUID(uuidString: stem) else { return nil }
        return id
    }

    /// Names are unique after NFC and case folding (S21 brief 5.1).
    public var nameKey: String { Self.nameKey(name) }

    public static func nameKey(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespaces)
            .folding(options: [.caseInsensitive], locale: nil)
    }

    /// A preset or group name as stored: NFC, trimmed, 1…256 UTF-8 bytes, no control characters.
    public static func validatedName(_ raw: String) -> Result<String, PhotoError> {
        let name = raw.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return .failure(PhotoError(.invalidInput, safeDiagnostic: "Type a preset name.")) }
        guard name.utf8.count <= maximumNameBytes else {
            return .failure(PhotoError(.invalidInput, safeDiagnostic: "A preset name is at most 256 bytes."))
        }
        guard !name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F || (0x80...0x9F).contains($0.value) }) else {
            return .failure(PhotoError(.invalidInput, safeDiagnostic: "A preset name can't contain control characters."))
        }
        return .success(name)
    }

    public func with(name newName: String) -> ExportPreset {
        ExportPreset(id: id, name: newName, group: group, settings: settings, destination: destination, naming: naming)
    }

    public func with(settings newSettings: ExportSettings, destination newDestination: ExportDestinationSpec,
                     naming newNaming: ExportNamingSpec) -> ExportPreset {
        ExportPreset(id: id, name: name, group: group, settings: newSettings, destination: newDestination, naming: newNaming)
    }

    /// The canonical file bytes (sorted keys; ≤ 256 KiB). The codec decodes them again before
    /// they are written and requires the same value back.
    public func canonicalBytes() throws(PhotoError) -> Data {
        let bytes = try CanonicalJSON.encode(ExportPresetFile(self))
        guard bytes.count <= Self.maximumBytes else {
            throw PhotoError(.invalidInput, safeDiagnostic: "an export preset is at most 256 KiB")
        }
        return bytes
    }
}

/// The file shape of preset schema 1 (encode only; reading goes through the strict decoder).
struct ExportPresetFile: Encodable {
    struct Folder: Encodable {
        let bookmark: String
        let name: String
    }

    struct Destination: Encodable {
        let folder: Folder?
        let mode: String
        let subfolder: String?

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            if let folder { try container.encode(folder, forKey: .folder) } else { try container.encodeNil(forKey: .folder) }
            try container.encode(mode, forKey: .mode)
            if let subfolder { try container.encode(subfolder, forKey: .subfolder) } else { try container.encodeNil(forKey: .subfolder) }
        }

        enum CodingKeys: String, CodingKey { case folder, mode, subfolder }
    }

    struct Naming: Encodable {
        let custom: String?
        let start: Int
        let template: String
        let templateVersion: Int

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            if let custom { try container.encode(custom, forKey: .custom) } else { try container.encodeNil(forKey: .custom) }
            try container.encode(start, forKey: .start)
            try container.encode(template, forKey: .template)
            try container.encode(templateVersion, forKey: .templateVersion)
        }

        enum CodingKeys: String, CodingKey { case custom, start, template, templateVersion }
    }

    let destination: Destination
    let group: String?
    let id: String
    let name: String
    let naming: Naming
    let schema: Int
    let settings: ExportSettings

    init(_ preset: ExportPreset) {
        destination = Destination(
            folder: preset.destination.folder.map { Folder(bookmark: $0.bookmark.base64EncodedString(), name: $0.displayName) },
            mode: preset.destination.mode.rawValue, subfolder: preset.destination.subfolder
        )
        group = preset.group
        id = preset.id.uuidString.lowercased()
        name = preset.name
        naming = Naming(custom: preset.naming.custom, start: preset.naming.start, template: preset.naming.template.text,
                        templateVersion: preset.naming.template.version)
        schema = ExportPreset.schema
        settings = preset.settings
    }

    enum CodingKeys: String, CodingKey { case destination, group, id, name, naming, schema, settings }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(destination, forKey: .destination)
        if let group { try container.encode(group, forKey: .group) } else { try container.encodeNil(forKey: .group) }
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(naming, forKey: .naming)
        try container.encode(schema, forKey: .schema)
        try container.encode(settings, forKey: .settings)
    }
}

/// One entry of the preset folder listing: a preset, or a file that couldn't be read (damaged,
/// too large, or written by a newer build). Unreadable files are shown with Reveal in Finder and
/// are never deleted or rewritten (S21 brief 5.1; ADR-059 item 3 pattern).
public enum ExportPresetEntry: Sendable, Hashable, Identifiable {
    case preset(ExportPreset, contentHash: SHA256Digest)
    case unreadable(fileName: String, reason: String, newer: Bool)

    public var id: String {
        switch self {
        case .preset(let preset, _): preset.fileName
        case .unreadable(let fileName, _, _): fileName
        }
    }

    public var preset: ExportPreset? {
        if case .preset(let preset, _) = self { preset } else { nil }
    }

    public var fileName: String { id }
}

/// What a job records about the preset a configuration came from (display only; the job never
/// reads the preset file again).
public struct ExportJobPresetReference: Sendable, Hashable, Codable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    public init(_ preset: ExportPreset) {
        id = preset.id.uuidString.lowercased()
        name = preset.name
    }
}
