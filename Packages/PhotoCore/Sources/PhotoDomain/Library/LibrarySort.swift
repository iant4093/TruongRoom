import Foundation

/// What the Library grid is sorted by (S19 brief A2). Every order is total and deterministic:
/// the sort key, then capture time (unknown first), then the asset ID bytes, then the variant's
/// creation order (document 17: "stable IDs and deterministic sort tie-breakers"). Descending is
/// the exact reverse of ascending.
public enum LibrarySortKey: String, Sendable, Hashable, CaseIterable {
    /// Capture time, floating local (S03 C-9); the default.
    case captureTime
    /// The order photos were added to the catalog (the sequence of the variant's first revision).
    case addedOrder
    /// The order of the latest saved change (the head revision's sequence; a flag, rating or
    /// label counts, because each is a saved step of the photo's history).
    case editOrder
    /// The file name (last path component), ASCII case-insensitive, then exact bytes.
    case fileName
    case fileType
    case rating
    /// Rejected, unflagged, picked.
    case pick
    /// None, red, yellow, green, blue, purple (slot order, not alphabetical).
    case colorLabel

    public var displayName: String {
        switch self {
        case .captureTime: "Capture Time"
        case .addedOrder: "Added Order"
        case .editOrder: "Edit Order"
        case .fileName: "File Name"
        case .fileType: "File Type"
        case .rating: "Rating"
        case .pick: "Pick"
        case .colorLabel: "Color Label"
        }
    }

    /// True when a saved change can move a photo in this order.
    public var dependsOnHeadState: Bool {
        switch self {
        case .editOrder, .rating, .pick, .colorLabel: true
        case .captureTime, .addedOrder, .fileName, .fileType: false
        }
    }
}

public struct LibrarySort: Sendable, Hashable {
    public var key: LibrarySortKey
    public var ascending: Bool

    public init(key: LibrarySortKey = .captureTime, ascending: Bool = true) {
        self.key = key
        self.ascending = ascending
    }

    /// Capture time ascending: the grid's order since S03.
    public static let standard = LibrarySort()

    /// "captureTime:asc" (a UI preference and the `library.sort` accessibility value).
    public var storedValue: String {
        "\(key.rawValue):\(ascending ? "asc" : "desc")"
    }

    public init?(storedValue: String) {
        let parts = storedValue.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let key = LibrarySortKey(rawValue: String(parts[0])) else { return nil }
        switch parts[1] {
        case "asc": self.init(key: key, ascending: true)
        case "desc": self.init(key: key, ascending: false)
        default: return nil
        }
    }

    /// "Capture Time ↑".
    public var displayText: String {
        "\(key.displayName) \(ascending ? "↑" : "↓")"
    }
}

/// What the grid shows before any filter (S19a: All Photographs; S19b: the Catalog, Folders and
/// Collections panels' sources). A source is window UI state, never catalog data: it is kept per
/// catalog in the app's preferences (``storedValue``), never in a recipe or on an undo list.
public enum LibrarySource: Sendable, Hashable {
    case allPhotographs
    /// The catalog's one quick collection (empty until a photo is added with `B`).
    case quickCollection
    /// The photos of the most recent import that added at least one photo.
    case previousImport
    /// A collection, a smart collection, or a collection set (the distinct photos of every
    /// collection and smart collection inside it, at any depth).
    case collection(CollectionID)
    /// A folder of a catalogued root (`path` relative to the root, `""` = the root folder), with
    /// or without the photos of its subfolders (Library ▸ Include Photos from Subfolders).
    case folder(root: SourceRootID, path: String, includeSubfolders: Bool)

    /// `kind:id` (the `library.source` accessibility value); All Photographs has no ID.
    public var storedValue: String {
        switch self {
        case .allPhotographs: "all"
        case .quickCollection: "quick"
        case .previousImport: "previousImport"
        case .collection(let id): "collection:\(id)"
        case .folder(let root, let path, let includeSubfolders): "folder:\(root):\(includeSubfolders ? "recursive" : "direct"):\(path)"
        }
    }

    /// The source a ``storedValue`` names, or nil for anything else (a later format, damage).
    public init?(storedValue: String) {
        switch storedValue {
        case "all": self = .allPhotographs
        case "quick": self = .quickCollection
        case "previousImport": self = .previousImport
        default:
            if storedValue.hasPrefix("collection:") {
                guard let id = try? CollectionID(string: String(storedValue.dropFirst("collection:".count))) else { return nil }
                self = .collection(id)
                return
            }
            guard storedValue.hasPrefix("folder:") else { return nil }
            // folder:<root>:recursive|direct:<path>; the path may itself hold ":".
            let parts = storedValue.dropFirst("folder:".count).split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3, parts[1] == "recursive" || parts[1] == "direct", let root = try? SourceRootID(string: String(parts[0])),
                  FolderPaths.isValidFolderPath(String(parts[2]))
            else { return nil }
            self = .folder(root: root, path: String(parts[2]), includeSubfolders: parts[1] == "recursive")
        }
    }

    public var displayName: String {
        switch self {
        case .allPhotographs: "All Photographs"
        case .quickCollection: CollectionName.quickCollection
        case .previousImport: "Previous Import"
        case .collection: "Collection"
        case .folder(_, let path, _): path.isEmpty ? "Folder" : FolderPaths.lastComponent(of: path)
        }
    }

    /// True for the two sources that are photo lists the user edits by hand (Delete removes
    /// from them instead of opening Remove from Catalog; S19 brief section 4).
    public var isCollection: Bool {
        switch self {
        case .quickCollection, .collection: true
        case .allPhotographs, .previousImport, .folder: false
        }
    }
}
