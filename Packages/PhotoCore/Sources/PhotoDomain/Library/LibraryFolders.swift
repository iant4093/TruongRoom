import Foundation

// The Folders tree and the journaled in-app folder operations (S19b; S19 brief sections 4 and
// 5.1–5.2; documents 15 WF-04 and 30). A folder is a path prefix inside one catalogued root
// (`source_roots` + `asset_locations.relative_path`); the catalog never stores an absolute path.

public enum FolderOpEntityKind: EntityKind { public static let kindName = "folder operation" }

/// One journaled folder rename, move or new subfolder (`folder_ops`).
public typealias FolderOpID = EntityID<FolderOpEntityKind>

/// What a folder operation does. Stored as the `commands.kind` of its begin command
/// (`folder.rename`, `folder.move`, `folder.create`).
public enum FolderOpKind: String, Sendable, Hashable, CaseIterable, Codable {
    /// The same parent, another name.
    case rename
    /// Another parent inside the same root.
    case move
    /// A new, empty subfolder.
    case create

    public var commandKind: String { "folder.\(rawValue)" }

    public init?(commandKind: String) {
        guard commandKind.hasPrefix("folder.") else { return nil }
        self.init(rawValue: String(commandKind.dropFirst("folder.".count)))
    }

    public static let finishCommandKind = "folder.finish"
    public static let relocateCommandKind = "folder.relocate"
    public static let commandKinds: Set<String> = Set(allCases.map(\.commandKind)).union([finishCommandKind, relocateCommandKind])
}

/// `folder_ops.state` (S19 brief section 5.2).
public enum FolderOpState: String, Sendable, Hashable, CaseIterable, Codable {
    /// The journal row is committed; the disk step and the catalog step may or may not have run.
    case pending
    /// Disk and catalog both name the new path.
    case completed
    /// The disk step never happened; the catalog is unchanged.
    case rolledBack
    /// The disk is in neither expected state; nothing was touched and it is reported.
    case conflict
}

/// One journal row.
public struct FolderOpRecord: Sendable, Hashable, Identifiable {
    public let id: FolderOpID
    public let kind: FolderOpKind
    public let rootID: SourceRootID
    /// The folder before (relative to the root); empty for `create`.
    public let fromPath: String
    public let toPath: String
    public let state: FolderOpState
    /// Catalogued locations under `fromPath` when the op began.
    public let affectedCount: Int
    public let sequence: Int64

    public init(
        id: FolderOpID, kind: FolderOpKind, rootID: SourceRootID, fromPath: String, toPath: String, state: FolderOpState, affectedCount: Int,
        sequence: Int64
    ) {
        self.id = id
        self.kind = kind
        self.rootID = rootID
        self.fromPath = fromPath
        self.toPath = toPath
        self.state = state
        self.affectedCount = affectedCount
        self.sequence = sequence
    }
}

/// What the disk shows for the two paths of a pending op.
public struct FolderDiskState: Sendable, Hashable {
    /// `fromPath` is a folder (not a link, not a file).
    public let fromExists: Bool
    /// `toPath` is a folder.
    public let toExists: Bool

    public init(fromExists: Bool, toExists: Bool) {
        self.fromExists = fromExists
        self.toExists = toExists
    }
}

/// The reconciliation rule of a `pending` folder op found at open (S19 brief section 5.2):
/// - rename/move: `to` exists and `from` does not → finish the catalog step; `from` exists and
///   `to` does not → the disk step never ran, `rolledBack`; both or neither → `conflict`,
///   reported, nothing touched.
/// - create: the new folder exists → finish; else `rolledBack`.
/// The app never deletes, merges or renames anything while reconciling.
public enum FolderJournalRule {
    public static func decide(_ kind: FolderOpKind, disk: FolderDiskState) -> FolderOpState {
        switch kind {
        case .create:
            return disk.toExists ? .completed : .rolledBack
        case .rename, .move:
            switch (disk.fromExists, disk.toExists) {
            case (false, true): return .completed
            case (true, false): return .rolledBack
            default: return .conflict
            }
        }
    }
}

/// Why a folder name is refused.
public enum FolderNameProblem: String, Error, Sendable, Hashable, Codable {
    case empty
    case tooLong
    /// `/`, `:`, NUL or another control character.
    case forbiddenCharacter
    /// A leading dot would hide the folder.
    case leadingDot

    public var message: String {
        switch self {
        case .empty: "Type a folder name."
        case .tooLong: "The name is too long (at most 255 bytes)."
        case .forbiddenCharacter: "A folder name cannot contain “/”, “:” or control characters."
        case .leadingDot: "A folder name cannot start with a dot."
        }
    }
}

/// Pure path rules of the Folders tree. Paths are relative to a root, `/`-separated, never
/// empty except for the root itself (`""`), and never contain `.` or `..` segments.
public enum FolderPaths {
    /// The stored spelling of a typed folder name (trimmed, NFC), or the reason it is refused.
    public static func validatedName(_ raw: String) -> Result<String, FolderNameProblem> {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        guard !name.isEmpty else { return .failure(.empty) }
        guard name.utf8.count <= 255 else { return .failure(.tooLong) }
        for scalar in name.unicodeScalars where scalar.value < 0x20 || scalar.value == 0x7F || scalar == "/" || scalar == ":" {
            return .failure(.forbiddenCharacter)
        }
        guard !name.hasPrefix(".") else { return .failure(.leadingDot) }
        return .success(name)
    }

    /// True for `""` (the root) or a safe relative path (``ImportPaths/isSafeRelativePath(_:)``).
    public static func isValidFolderPath(_ path: String) -> Bool {
        path.isEmpty || ImportPaths.isSafeRelativePath(path)
    }

    // Paths are compared and cut as UTF-8 bytes, exactly as SQLite's BINARY collation and the
    // file system see them (Swift's String comparison would treat NFC and NFD spellings as equal).

    /// The folder holding `path`: `"a/b/c"` → `"a/b"`, `"a"` → `""`.
    public static func parent(of path: String) -> String {
        let bytes = Array(path.utf8)
        guard let slash = bytes.lastIndex(of: 0x2F) else { return "" }
        return String(decoding: bytes[..<slash], as: UTF8.self)
    }

    public static func lastComponent(of path: String) -> String {
        let bytes = Array(path.utf8)
        guard let slash = bytes.lastIndex(of: 0x2F) else { return path }
        return String(decoding: bytes[(slash + 1)...], as: UTF8.self)
    }

    public static func join(_ parent: String, _ name: String) -> String {
        parent.isEmpty ? name : "\(parent)/\(name)"
    }

    static func sameBytes(_ a: String, _ b: String) -> Bool {
        a.utf8.elementsEqual(b.utf8)
    }

    /// True when `path` is `folder` itself or lies anywhere inside it (`""` contains everything).
    public static func isSameOrInside(_ path: String, folder: String) -> Bool {
        folder.isEmpty || sameBytes(path, folder) || path.utf8.starts(with: (folder + "/").utf8)
    }

    /// The byte range of every path strictly inside `folder`: `lower <= path < upper`. `/` is
    /// 0x2F and `0` is 0x30, so every string that starts with `folder/` sorts inside it in
    /// SQLite's BINARY order. nil for the root (no bound).
    public static func childRange(of folder: String) -> (lower: String, upper: String)? {
        guard !folder.isEmpty else { return nil }
        return (folder + "/", folder + "0")
    }

    /// `path` with its `from` prefix replaced by `to`, or nil when it is not inside `from`.
    /// (`from` itself maps to `to`.)
    public static func rewritten(_ path: String, from: String, to: String) -> String? {
        if sameBytes(path, from) { return to }
        guard !from.isEmpty, path.utf8.starts(with: (from + "/").utf8) else { return nil }
        return to + String(decoding: Array(path.utf8.dropFirst(from.utf8.count)), as: UTF8.self)
    }

    /// The folder of a file's relative path, and every folder above it up to (not including) the
    /// root: `"a/b/c.CR3"` → `["a/b", "a"]`.
    public static func folders(above filePath: String) -> [String] {
        var result: [String] = []
        var current = parent(of: filePath)
        while !current.isEmpty {
            result.append(current)
            current = parent(of: current)
        }
        return result
    }

    /// Number of path components (`""` is 0).
    public static func depth(_ path: String) -> Int {
        path.isEmpty ? 0 : path.split(separator: "/", omittingEmptySubsequences: false).count
    }
}

/// One folder of the tree.
public struct FolderNode: Sendable, Hashable, Identifiable {
    public let rootID: SourceRootID
    /// Relative to the root; `""` is the root folder itself.
    public let path: String
    public let name: String
    /// Photos directly in this folder (removed photos excluded).
    public let directCount: Int
    /// Photos in this folder and every folder below it.
    public let totalCount: Int
    public let children: [FolderNode]

    public var id: String { "\(rootID):\(path)" }

    public init(rootID: SourceRootID, path: String, name: String, directCount: Int, totalCount: Int, children: [FolderNode]) {
        self.rootID = rootID
        self.path = path
        self.name = name
        self.directCount = directCount
        self.totalCount = totalCount
        self.children = children
    }

    /// The node at `path` in this subtree.
    public func node(at path: String) -> FolderNode? {
        if path == self.path { return self }
        for child in children where FolderPaths.isSameOrInside(path, folder: child.path) {
            return child.node(at: path)
        }
        return nil
    }

    /// Every path of this subtree, parents first.
    public var allPaths: [String] {
        [path] + children.flatMap(\.allPaths)
    }
}

/// A catalogued root and its tree.
public struct FolderRoot: Sendable, Hashable, Identifiable {
    public let rootID: SourceRootID
    /// The last path component of the chosen folder (never a full path; document 30).
    public let displayName: String
    public let role: SourceRootRole
    /// The stored bookmark grants read access only (Add imports): an in-app folder operation
    /// first asks the user to choose the folder, which grants write access for the session.
    public let readOnly: Bool
    public let tree: FolderNode

    public var id: SourceRootID { rootID }

    public init(rootID: SourceRootID, displayName: String, role: SourceRootRole, readOnly: Bool, tree: FolderNode) {
        self.rootID = rootID
        self.displayName = displayName
        self.role = role
        self.readOnly = readOnly
        self.tree = tree
    }
}

public struct FoldersSnapshot: Sendable, Hashable {
    public let roots: [FolderRoot]

    public init(roots: [FolderRoot]) {
        self.roots = roots
    }

    public static let empty = FoldersSnapshot(roots: [])

    public func root(_ id: SourceRootID) -> FolderRoot? {
        roots.first { $0.rootID == id }
    }
}

/// Builds a root's tree from the catalog's facts: the number of photos directly in each folder
/// (`directCounts`, keyed by the folder's relative path, `""` for the root) and the folders the
/// user created in the app (`explicitFolders`, possibly still empty). Every folder above a
/// counted or explicit folder exists in the tree. Children are sorted by name (the NFC,
/// case-folded key, then the exact spelling), so the order is total and stable.
public enum FolderTreeBuilder {
    public static func build(rootID: SourceRootID, rootName: String, directCounts: [String: Int], explicitFolders: [String]) -> FolderNode {
        var paths = Set<String>()
        for path in Array(directCounts.keys) + explicitFolders where !path.isEmpty && ImportPaths.isSafeRelativePath(path) {
            var current = path
            while !current.isEmpty, paths.insert(current).inserted {
                current = FolderPaths.parent(of: current)
            }
        }
        var childrenOf: [String: [String]] = [:]
        for path in paths { childrenOf[FolderPaths.parent(of: path), default: []].append(path) }

        func node(_ path: String, name: String) -> FolderNode {
            let children = (childrenOf[path] ?? []).sorted(by: order).map { node($0, name: FolderPaths.lastComponent(of: $0)) }
            let direct = directCounts[path] ?? 0
            return FolderNode(
                rootID: rootID, path: path, name: name, directCount: direct,
                totalCount: direct + children.reduce(0) { $0 + $1.totalCount }, children: children
            )
        }
        return node("", name: rootName)
    }

    static func order(_ a: String, _ b: String) -> Bool {
        let nameA = FolderPaths.lastComponent(of: a)
        let nameB = FolderPaths.lastComponent(of: b)
        let keyA = ImportPaths.destinationKey(nameA)
        let keyB = ImportPaths.destinationKey(nameB)
        if keyA != keyB { return keyA < keyB }
        return nameA < nameB
    }
}

/// A catalogued file under a folder (what a rename, move or Locate Missing Folder rewrites).
public struct FolderLocationRecord: Sendable, Hashable {
    public let locationID: AssetLocationID
    public let relativePath: String
    public let verifiedSize: Int64
    public let verifiedHash: SHA256Digest

    public init(locationID: AssetLocationID, relativePath: String, verifiedSize: Int64, verifiedHash: SHA256Digest) {
        self.locationID = locationID
        self.relativePath = relativePath
        self.verifiedSize = verifiedSize
        self.verifiedHash = verifiedHash
    }
}

/// The new path and location key of one catalogued file.
public struct FolderLocationRewrite: Sendable, Hashable {
    public let locationID: AssetLocationID
    public let relativePath: String
    public let locationKey: SHA256Digest

    public init(locationID: AssetLocationID, relativePath: String, locationKey: SHA256Digest) {
        self.locationID = locationID
        self.relativePath = relativePath
        self.locationKey = locationKey
    }
}
