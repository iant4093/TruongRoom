import Foundation

/// Where a configuration's outputs go (S21 brief 5.4; document 32; ADR-052 item 4).
public enum ExportDestinationMode: String, Sendable, Hashable, Codable, CaseIterable {
    /// One folder the user chose (S06 `output_roots`, kind `chosenFolder`).
    case specific
    /// Beside each original: its source root plus the original's relative folder. A root
    /// imported with Add is read-only for the app until the user grants write access once
    /// (kind `sourceFolder`, linked to the source root; C21-4). Refused per photo without a
    /// grant, never a silent fallback to another folder.
    case sameAsOriginal
    /// No folder in the preset: Queue Export asks once per such configuration (NSOpenPanel);
    /// names are still resolved before enqueue (document 32).
    case chooseLater

    public var title: String {
        switch self {
        case .specific: "Specific folder"
        case .sameAsOriginal: "Same folder as original"
        case .chooseLater: "Choose folder later"
        }
    }
}

/// A folder a preset or the panel remembers: an app-scoped read-write security bookmark plus
/// the folder's name (display only; never a path, docs/30).
public struct ExportFolderReference: Sendable, Hashable {
    public let bookmark: Data
    public let displayName: String

    public init(bookmark: Data, displayName: String) {
        self.bookmark = bookmark
        self.displayName = displayName
    }
}

/// Why a subfolder name was refused (shown under the field).
public enum ExportSubfolderProblem: Error, Sendable, Hashable {
    case empty
    case tooLong
    case reservedName
    case forbiddenCharacter
    case leadingDot

    public var message: String {
        switch self {
        case .empty: "Type a subfolder name."
        case .tooLong: "A subfolder name is at most 255 bytes."
        case .reservedName: "“.” and “..” can't be used as folder names."
        case .forbiddenCharacter: "A subfolder name can't contain “/”, “:” or control characters."
        case .leadingDot: "A subfolder name can't start with a dot (it would be hidden)."
        }
    }
}

/// The destination of one configuration: a mode, the folder for `specific`, and an optional
/// subfolder (one path component, created at the first output with `mkdirat`; a symlink there is
/// refused, S21 brief 5.4).
public struct ExportDestinationSpec: Sendable, Hashable {
    public static let maximumSubpathBytes = 1024

    public let mode: ExportDestinationMode
    /// The chosen folder (`specific` only; nil until chosen).
    public let folder: ExportFolderReference?
    /// One validated path component, or nil.
    public let subfolder: String?

    public init(mode: ExportDestinationMode, folder: ExportFolderReference? = nil, subfolder: String? = nil) {
        self.mode = mode
        self.folder = mode == .specific ? folder : nil
        self.subfolder = subfolder
    }

    public static let unchosen = ExportDestinationSpec(mode: .specific)

    /// Why this destination cannot be queued yet, or nil.
    public var problem: String? {
        if mode == .specific, folder == nil { return "Choose a destination folder" }
        if let subfolder, case .failure(let problem) = Self.validatedSubfolder(subfolder) { return problem.message }
        return nil
    }

    /// A subfolder name exactly as it will be created: NFC, one component, no `/ :` or control
    /// characters, no leading dot, not `.`/`..`, at most 255 UTF-8 bytes. Refused, never changed.
    public static func validatedSubfolder(_ raw: String) -> Result<String, ExportSubfolderProblem> {
        let name = raw.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return .failure(.empty) }
        guard name != ".", name != ".." else { return .failure(.reservedName) }
        guard !name.hasPrefix(".") else { return .failure(.leadingDot) }
        guard !name.unicodeScalars.contains(where: FilenameTemplate.isForbiddenLiteral) else { return .failure(.forbiddenCharacter) }
        guard name.utf8.count <= OutputNaming.maximumNameBytes else { return .failure(.tooLong) }
        return .success(name)
    }

    /// The relative folder below the output root an output is written to: for `sameAsOriginal`
    /// the original's relative folder, then the subfolder (if any). nil means the root itself.
    public static func outputSubpath(mode: ExportDestinationMode, originalRelativePath: String, subfolder: String?) -> String? {
        var components: [String] = []
        if mode == .sameAsOriginal {
            let folder = (originalRelativePath as NSString).deletingLastPathComponent
            if !folder.isEmpty, folder != "." { components.append(folder) }
        }
        if let subfolder, !subfolder.isEmpty { components.append(subfolder) }
        guard !components.isEmpty else { return nil }
        return components.joined(separator: "/")
    }

    /// A relative subpath the export writer may create: components that are each a valid folder
    /// name (as ``validatedSubfolder(_:)`` accepts, except that an original's existing folder may
    /// start with a dot), no empty component, at most 1,024 bytes.
    public static func isSafeSubpath(_ subpath: String) -> Bool {
        guard !subpath.isEmpty, subpath.utf8.count <= maximumSubpathBytes, !subpath.hasPrefix("/"), !subpath.hasSuffix("/") else { return false }
        for component in subpath.split(separator: "/", omittingEmptySubsequences: false) {
            let name = String(component)
            guard !name.isEmpty, name != ".", name != "..", name.utf8.count <= OutputNaming.maximumNameBytes,
                  !name.unicodeScalars.contains(where: { $0 == ":" || $0.value < 0x20 || $0.value == 0x7F })
            else { return false }
        }
        return true
    }
}

/// Where one output is written: an `output_roots` row and a relative subfolder (nil: the root).
public struct ExportOutputLocation: Sendable, Hashable, Codable, CustomStringConvertible {
    public let rootID: OutputRootID
    public let subpath: String?

    public init(rootID: OutputRootID, subpath: String?) {
        self.rootID = rootID
        self.subpath = (subpath?.isEmpty ?? true) ? nil : subpath
    }

    public var description: String { rootID.description + "/" + (subpath ?? "") }
}

/// The kind of an `output_roots` row (migration v6 with the S21 amendment).
public enum OutputRootKindValue: String, Sendable, Hashable, Codable {
    /// A folder the user chose (Specific folder, Choose folder later).
    case chosenFolder
    /// A one-time write grant into a source root ("Same folder as original"; C21-4).
    case sourceFolder
}
