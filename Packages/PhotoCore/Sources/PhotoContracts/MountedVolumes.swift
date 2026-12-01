import Foundation

/// One mounted file system, as the mounted-volume list reports it (no lookup on any path).
public struct MountedVolume: Sendable, Hashable {
    /// Where it is mounted (`f_mntonname`), for example `/` or `/Volumes/Card`.
    public let mountPoint: String
    /// Its file system type (`f_fstypename`), for example `apfs`, `smbfs`, `autofs`.
    public let fileSystemType: String
    /// The kernel reports it as local storage (`MNT_LOCAL`).
    public let isLocal: Bool

    public init(mountPoint: String, fileSystemType: String, isLocal: Bool) {
        self.mountPoint = mountPoint
        self.fileSystemType = fileSystemType
        self.isLocal = isLocal
    }
}

/// The mounted volumes at one moment, read once from the mounted-volume list (ADR-129 item 6(e), orchestrator
/// 2026-11-08). The Lightroom import preview and every Lightroom-import path decide from it whether a recorded
/// path may be looked at at all: a path whose volume is not mounted is offline, and no file system call is ever
/// made on it. Nothing here touches a path, so nothing can trigger an automount, a network connection or a
/// system dialog (RU-6: one `open` of a recorded root path blocked for minutes and raised a system dialog).
///
/// A path may be probed only when all of these hold:
/// - it is absolute and, read lexically (``lexicallyNormalized(_:)``, no file system call), stays inside `/`;
/// - it is not under `/net`, `/Network` or `/automount` (automounter maps);
/// - a path under `/Volumes/<name>` has that very volume mounted (a missing volume is offline, every root on it);
/// - the volume that holds it (the longest mounted prefix) is local storage and not an automounter or network
///   file system (`autofs`, `smbfs`, `afpfs`, `nfs`, `webdav`, …): reading one could open a network connection.
///
/// With an empty list (the list could not be read), only paths outside `/Volumes` and the automounter maps pass.
public struct MountedVolumeSnapshot: Sendable {
    public let volumes: [MountedVolume]

    /// File system types never probed: the automounter and network file systems.
    public static let unreachableFileSystemTypes: Set<String> = [
        "autofs", "smbfs", "afpfs", "nfs", "webdav", "ftp", "cifs", "cddafs", "mtmfs",
    ]
    /// Top-level folders served by the automounter.
    public static let automounterFolders: Set<String> = ["net", "Network", "automount"]

    public init(volumes: [MountedVolume]) {
        self.volumes = volumes
    }

    /// `path` with `.`, empty components and `..` resolved lexically (no file system call), or nil when it is not
    /// absolute, holds a NUL, or climbs above `/`. Never ends with `/` (except `/` itself).
    public static func lexicallyNormalized(_ path: String) -> String? {
        guard path.hasPrefix("/"), !path.contains("\0") else { return nil }
        var parts: [Substring] = []
        for component in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch component {
            case ".": continue
            case "..":
                guard !parts.isEmpty else { return nil }
                parts.removeLast()
            default: parts.append(component)
            }
        }
        return "/" + parts.joined(separator: "/")
    }

    /// Whether a file system call on `path` is allowed (see the type's rules). Pure: reads only the list.
    public func allowsProbe(atPath path: String) -> Bool {
        guard let normalized = Self.lexicallyNormalized(path) else { return false }
        let components = normalized.split(separator: "/").map(String.init)
        if let first = components.first, Self.automounterFolders.contains(first) { return false }
        // The volume that holds the path: the longest mount point that is a whole-component prefix of it.
        var holder: (MountedVolume, [String])?
        for volume in volumes {
            guard let mountPath = Self.lexicallyNormalized(volume.mountPoint) else { continue }
            let mount: [String] = mountPath.split(separator: "/").map(String.init)
            guard mount.count <= components.count, Array(components.prefix(mount.count)) == mount else { continue }
            if let current = holder, current.1.count >= mount.count { continue }
            holder = (volume, mount)
        }
        if components.first == "Volumes", components.count >= 2 {
            // A path on /Volumes/<name> needs that volume itself mounted; /Volumes on the system volume is not it.
            guard let holder, holder.1.count >= 2, holder.1[0] == "Volumes", holder.1[1] == components[1] else { return false }
        }
        guard let holder else { return volumes.isEmpty }
        return holder.0.isLocal && !Self.unreachableFileSystemTypes.contains(holder.0.fileSystemType.lowercased())
    }
}

/// Which recorded paths the app may look at without any consent prompt (ADR-129 item 6(g), orchestrator 2026-11-08).
///
/// S23b RU-6 raised a system dialog ~15 s into the Lightroom preview's folder phase even with the mounted-volume rule
/// (only /, Recovery and one disk image were mounted): a recorded root on the system volume inside a privacy-protected
/// location. A recorded root is probed only when the app already holds access to it without a prompt:
/// - a folder it holds a security-scoped grant for (``grantedFolders``: the chosen catalog's folder, the app's own
///   container), or
/// - a folder an entitlement covers (``entitledFolders``: `~/Pictures` from `com.apple.security.assets.pictures.*`),
///   except a Photos library package inside it (`*.photoslibrary`, its own consent).
/// Everything else in a protected location is offline until the user picks it (Locate Folder… gives the grant):
/// `~/Desktop`, `~/Documents`, `~/Downloads`, `~/Pictures` (without the entitlement), `~/Movies`, `~/Music`,
/// `~/Library/Mobile Documents`, `~/Library/CloudStorage`, other apps' data (`~/Library/Containers`,
/// `~/Library/Group Containers`), any other account's home, and any volume under `/Volumes` not granted.
/// Each decision carries a neutral class (never path text) for the diagnostics.
public struct RecordedPathAccess: Sendable, Hashable {
    /// The account's own home folder (lexically normalized), nil when unknown.
    public let homeDirectory: String?
    public let entitledFolders: [String]
    public let grantedFolders: [String]

    /// Home sub-folders that need the user's consent, with their neutral class names.
    public static let protectedHomeFolders: [(path: String, name: String)] = [
        ("Desktop", "desktop"), ("Documents", "documents"), ("Downloads", "downloads"), ("Pictures", "pictures"),
        ("Movies", "movies"), ("Music", "music"), ("Library/Mobile Documents", "icloud"), ("Library/CloudStorage", "cloud-storage"),
        ("Library/Containers", "app-data"), ("Library/Group Containers", "app-data"),
    ]

    public init(homeDirectory: String?, entitledFolders: [String], grantedFolders: [String]) {
        self.homeDirectory = homeDirectory.flatMap(MountedVolumeSnapshot.lexicallyNormalized)
        self.entitledFolders = entitledFolders.compactMap(MountedVolumeSnapshot.lexicallyNormalized)
        self.grantedFolders = grantedFolders.compactMap(MountedVolumeSnapshot.lexicallyNormalized)
    }

    /// The same access with `folder` granted too (the catalog folder the user chose for a preview).
    public func granting(_ folder: String) -> RecordedPathAccess {
        RecordedPathAccess(homeDirectory: homeDirectory, entitledFolders: entitledFolders, grantedFolders: grantedFolders + [folder])
    }

    static func isInside(_ path: String, _ folder: String) -> Bool {
        folder == "/" || path == folder || path.hasPrefix(folder + "/")
    }

    /// Whether a recorded path (absolute) may be probed, and its neutral class. Pure: no file system call.
    public func decision(forPath raw: String) -> (allowed: Bool, probeClass: String) {
        guard let path = MountedVolumeSnapshot.lexicallyNormalized(raw) else { return (false, "invalid") }
        if grantedFolders.contains(where: { Self.isInside(path, $0) }) { return (true, "granted") }
        if let home = homeDirectory, Self.isInside(path, home) {
            if entitledFolders.contains(where: { Self.isInside(path, $0) }) {
                let photosLibrary = path.split(separator: "/").contains { $0.lowercased().hasSuffix(".photoslibrary") }
                return photosLibrary ? (false, "protected-photos-library") : (true, "entitled")
            }
            for folder in Self.protectedHomeFolders where Self.isInside(path, home + "/" + folder.path) {
                return (false, "protected-\(folder.name)")
            }
            return (true, "home-other")
        }
        let components = path.split(separator: "/").map(String.init)
        if components.first == "Users", components.count >= 2, components[1] != "Shared" { return (false, "protected-other-home") }
        if components.first == "Volumes" { return (false, "protected-volume") }
        return (true, "system-volume")
    }
}
