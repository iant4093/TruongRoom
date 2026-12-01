import Foundation

/// Folder identity and containment for import roots (S03 review MUST-FIX 1 and 2).
///
/// Paths are resolved first (standardized, symlinks resolved), then compared by **file
/// identity**: the volume identifier plus the file resource identifier of each folder, so
/// a symlink, a firmlink (`/System/Volumes/Data/Users/…` vs `/Users/…`) or a case variant
/// cannot hide that two spellings name the same folder. When the system reports no
/// identity (the folder does not exist, as in fakes), the resolved paths are compared.
public enum FolderIdentity {
    /// True when `a` and `b` name the same folder.
    public static func same(_ a: URL, _ b: URL) -> Bool {
        let first = resolvedPath(a)
        let second = resolvedPath(b)
        if let idA = identity(URL(fileURLWithPath: first, isDirectory: true)),
           let idB = identity(URL(fileURLWithPath: second, isDirectory: true)) {
            return idA == idB
        }
        return first == second
    }

    /// True when `inner` is `outer` or lies anywhere inside it.
    ///
    /// The ancestors are built from the resolved path's components, so the walk is bounded
    /// by the path depth. (An earlier version walked with `URL.deletingLastPathComponent()`,
    /// which for NSURL-bridged URLs (what NSOpenPanel returns) goes past the root as
    /// `/../../..` and never terminated: the sheet's overlap check then allocated without
    /// bound; S03 UI run at c77108e, 26.4 GB footprint, 20 GB swap.)
    public static func contains(_ outer: URL, _ inner: URL) -> Bool {
        let outerPath = resolvedPath(outer)
        let innerPath = resolvedPath(inner)
        let prefix = outerPath.hasSuffix("/") ? outerPath : outerPath + "/"
        if innerPath == outerPath || innerPath.hasPrefix(prefix) { return true }
        guard let outerID = identity(URL(fileURLWithPath: outerPath, isDirectory: true)) else { return false }
        for ancestor in ancestors(of: innerPath) {
            if let id = identity(URL(fileURLWithPath: ancestor, isDirectory: true)), id == outerID { return true }
        }
        return false
    }

    /// `/a/b/c` → `/a/b/c`, `/a/b`, `/a`, `/` (at most the path's component count).
    public static func ancestors(of path: String) -> [String] {
        var components = (path as NSString).pathComponents.filter { $0 != "/" && !$0.isEmpty }
        var result: [String] = []
        while true {
            result.append("/" + components.joined(separator: "/"))
            if components.isEmpty { break }
            components.removeLast()
        }
        return result
    }

    /// The standardized, symlink-resolved absolute path.
    static func resolvedPath(_ url: URL) -> String {
        let path = resolved(url).path(percentEncoded: false)
        let standardized = (path as NSString).standardizingPath
        return standardized.isEmpty ? "/" : standardized
    }

    /// True when either folder contains the other (or they are the same folder): a Copy
    /// must never write into its source tree, nor read a source that contains its own
    /// destination.
    public static func overlaps(_ a: URL, _ b: URL) -> Bool {
        contains(a, b) || contains(b, a)
    }

    static func resolved(_ url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath()
    }

    /// Volume identifier + file resource identifier, compared as objects.
    struct Identity: Equatable {
        let volume: NSObject
        let file: NSObject

        static func == (lhs: Identity, rhs: Identity) -> Bool {
            lhs.volume.isEqual(rhs.volume) && lhs.file.isEqual(rhs.file)
        }
    }

    static func identity(_ url: URL) -> Identity? {
        guard let values = try? url.resourceValues(forKeys: [.volumeIdentifierKey, .fileResourceIdentifierKey]),
              let volume = values.volumeIdentifier as? NSObject, let file = values.fileResourceIdentifier as? NSObject
        else { return nil }
        return Identity(volume: volume, file: file)
    }
}
