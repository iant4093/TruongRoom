import Darwin
import Foundation
import PhotoContracts
import PhotoDomain

/// ADR-153 item 1: in UI-test mode a catalog may be created or opened only strictly inside the one
/// folder the test names. The composition root makes one only under the UI-test guard; a normal
/// launch has none, and none of this code runs.
///
/// A location is accepted only when **both** hold; anything else, including any failure to find
/// out, is a refusal:
///
/// 1. its text lies inside the root's text. This stage makes no file-system call, so a location
///    outside the root (the user's Pictures folder, say) is refused without being looked at. `..`
///    is refused, not collapsed, and letter case is significant. Only the system's fixed aliases are
///    unified: the `/System/Volumes/Data` firmlink prefix and `/tmp`, `/var`, `/etc` → `/private/…`;
/// 2. its resolved path (`realpath`, every symlink resolved) has the root folder itself, compared
///    by device and inode, among its ancestors. What does not exist yet is judged by the
///    nearest folder above it that does. The package and the entries a catalog writes through may not be symlinks.
///
/// Both stages use only text and metadata calls, which the App Sandbox allows on paths it has not
/// granted. The check cannot be atomic with the operation after it: every operation is checked
/// again (``RootGuardedCatalogPackageAccess``), but a folder swapped in between is not detected.
public struct CatalogRootGuard: Sendable {
    /// Nil refuses everything: no root was passed, or the root is not usable.
    private let root: [String]?
    /// Told of every refused catalog location (``UITestLocationGuard/reporting(to:)``).
    var onRefusal: (@Sendable (String) -> Void)?

    private func reported(_ body: () throws -> Void) throws {
        do {
            try body()
        } catch {
            onRefusal?((error as? PhotoError)?.safeDiagnostic ?? "UI-test mode: a catalog location was refused")
            throw error
        }
    }

    /// - Parameter allowedRoot: an absolute path without `..`, that is neither `/` nor overlaps the
    ///   user's Pictures folder in either direction. It must be its own resolved path.
    /// - Parameter runName: the run the root must belong to: its last component must be exactly this.
    ///   Nil demands no name (the composition root passes nil for the alpha demo's suite only).
    public init(allowedRoot: String?, runName: String?, realHomeDirectory: URL = CatalogLocationPolicy.realHomeDirectory()) {
        guard let allowedRoot, let root = Self.components(allowedRoot), let last = root.last,
              runName.map({ Array($0.utf8) == Array(last.utf8) }) ?? true,
              let home = Self.components(realHomeDirectory.path(percentEncoded: false))
        else {
            self.root = nil
            return
        }
        let pictures = (home + ["Pictures"]).map { $0.lowercased() }
        let lowered = root.map { $0.lowercased() }
        let overlaps = pictures.starts(with: lowered) || lowered.starts(with: pictures)
        self.root = overlaps ? nil : root
    }

    /// Throws unless `packageURL` is inside the allowed root. Never writes.
    public func check(_ packageURL: URL) throws { try reported { try checkPackage(packageURL) } }

    private func checkPackage(_ packageURL: URL) throws {
        guard let root else { throw Self.refusal("no usable allowed root was passed") }
        let path = packageURL.path(percentEncoded: false)
        guard packageURL.isFileURL, let target = Self.components(path) else {
            throw Self.refusal("the location is not a plain absolute path")
        }
        guard target.count > root.count, zip(root, target).allSatisfy({ Array($0.utf8) == Array($1.utf8) }) else {
            throw Self.refusal("the location is outside the allowed root")
        }
        // The path as given, not its unified text: what the operation will use is what is resolved.
        try checkResolved(Self.path(Self.split(path)), root: root, package: true)
    }

    /// The same two checks for any other location: an import source, an export, backup or report
    /// destination. The location itself may be a symlink when what it leads to is inside. `orRoot`: the
    /// root itself passes too (a folder something inside is looked up in).
    public func checkLocation(_ url: URL, orRoot: Bool = false) throws {
        guard let root else { throw Self.refusal("no usable allowed root was passed") }
        let path = url.path(percentEncoded: false)
        guard url.isFileURL, let target = Self.components(path), target.count >= root.count + (orRoot ? 0 : 1),
              zip(root, target).allSatisfy({ Array($0.utf8) == Array($1.utf8) })
        else { throw Self.refusal("the location is outside the allowed root") }
        try checkResolved(Self.path(Self.split(path)), root: root, package: false, orRoot: orRoot)
    }

    /// What a package holds may not lead out of it (the review's F3): no hard-linked file where SQLite
    /// or the lock would open it, and no symlink in the artifact, staging and recovery folders, one
    /// level down. It lists those folders, so it needs access to the package: only
    /// ``RootGuardedCatalogPackageAccess`` calls it, when a package is opened or leased.
    public func checkContents(_ packageURL: URL) throws { try reported { try checkPackageContents(packageURL) } }

    private func checkPackageContents(_ packageURL: URL) throws {
        try checkPackage(packageURL)
        let package = Self.path(Self.split(packageURL.path(percentEncoded: false)))
        for name in Self.packageEntries {
            guard let info = Self.info(package + "/" + name) else {
                guard errno == ENOENT || errno == ENOTDIR else { throw Self.refusal("the catalog's entries could not be checked") }
                continue
            }
            if info.st_mode & S_IFMT == S_IFREG, info.st_nlink != 1 { throw Self.refusal("the catalog holds a hard-linked file") }
            guard info.st_mode & S_IFMT == S_IFDIR else { continue }
            guard let directory = opendir(package + "/" + name) else { throw Self.refusal("the catalog's folders could not be listed") }
            defer { closedir(directory) }
            while true {
                errno = 0
                guard let entry = readdir(directory) else {
                    guard errno == 0 else { throw Self.refusal("the catalog's folders could not be listed") }
                    break
                }
                let child = withUnsafeBytes(of: entry.pointee.d_name) { raw in String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self) }
                if child == "." || child == ".." { continue }
                guard let info = Self.info(package + "/" + name + "/" + child) else {
                    // Gone since it was listed (another process's staging folder): nothing to lead out through.
                    guard errno == ENOENT else { throw Self.refusal("the catalog's entries could not be checked") }
                    continue
                }
                guard info.st_mode & S_IFMT != S_IFLNK else { throw Self.refusal("the catalog holds a symlink") }
            }
        }
    }

    /// The root as a folder URL (panels start there in a UI-test run); nil when unusable, also when it
    /// is not an existing folder given by its resolved path: a symlink would lead a panel elsewhere.
    public var rootURL: URL? {
        guard let root, Self.resolvedRoot(root) != nil else { return nil }
        return URL(fileURLWithPath: Self.path(root), isDirectory: true)
    }

    /// The root folder's metadata, when it exists and the root is its own resolved path.
    private static func resolvedRoot(_ root: [String]) -> stat? {
        let path = Self.path(root)
        guard let resolved = resolve(path), components(resolved) == root, let info = info(path), info.st_mode & S_IFMT == S_IFDIR
        else { return nil }
        return info
    }

    /// The check as the use cases take it.
    public var locationGuard: CatalogLocationGuard { { url in try check(url) } }

    private func checkResolved(_ target: String, root: [String], package: Bool, orRoot: Bool = false) throws {
        guard let rootInfo = Self.resolvedRoot(root) else { throw Self.refusal("the allowed root is not an existing folder given by its resolved path") }

        guard let found = Self.nearest(target, beyondUnreadable: !package) else { throw Self.refusal("the location could not be resolved") }
        var ancestor = found.resolved
        if found.isTarget {
            guard !package || found.info.st_mode & S_IFMT != S_IFLNK else { throw Self.refusal("the location is a symlink") }
            for name in package ? Self.packageEntries : [] {
                var entry = stat()
                if lstat(target + "/" + name, &entry) == 0 {
                    guard entry.st_mode & S_IFMT != S_IFLNK else { throw Self.refusal("the catalog holds a symlink") }
                } else if errno != ENOENT && errno != ENOTDIR {
                    throw Self.refusal("the catalog's entries could not be checked")
                }
            }
            if !orRoot { ancestor = Self.parent(found.resolved) }
        }
        while true {
            guard let info = Self.info(ancestor) else { throw Self.refusal("the location's folders could not be checked") }
            if info.st_dev == rootInfo.st_dev && info.st_ino == rootInfo.st_ino { return }
            guard ancestor != "/" else { throw Self.refusal("the resolved location is outside the allowed root") }
            ancestor = Self.parent(ancestor)
        }
    }

    /// What a catalog's files and folders are called (``CatalogPackagePaths``).
    private static let packageEntries = [
        CatalogPackagePaths.databaseName, CatalogPackagePaths.databaseName + "-wal", CatalogPackagePaths.databaseName + "-shm",
        CatalogPackagePaths.databaseName + "-journal", CatalogPackagePaths.lockName, CatalogPackagePaths.manifestName,
        CatalogPackagePaths.artifactsName, CatalogPackagePaths.stagingName, CatalogPackagePaths.recoveryName,
    ]

    /// Not private: the composition root and the location guard use the same text.
    static func refusal(_ reason: String) -> PhotoError {
        PhotoError(.unsupportedOperation, safeDiagnostic: "UI-test mode: \(reason); refused (allowed root: -TRUITestCatalogRoot)")
    }

    /// The path's components with the system's fixed aliases unified; nil when it is not a plain
    /// absolute path. Text only: no file-system call (`standardizedFileURL` makes some).
    static func components(_ path: String) -> [String]? {
        guard path.utf8.first == UInt8(ascii: "/"), !path.utf8.contains(0) else { return nil }
        var parts = split(path).filter { $0 != "." }
        // A first component like "/.nofollow" or "/.vol" is another spelling of the whole tree (F7).
        guard !parts.contains(".."), parts.first?.utf8.first != UInt8(ascii: ".") else { return nil }
        if parts.starts(with: ["System", "Volumes", "Data"]) { parts.removeFirst(3) }
        if let first = parts.first, ["tmp", "var", "etc"].contains(first) { parts.insert("private", at: 0) }
        return parts
    }

    /// By bytes: a Character split takes "/" and a following combining mark as one (F8).
    private static func split(_ path: String) -> [String] {
        path.utf8.split(separator: UInt8(ascii: "/")).map { String(decoding: $0, as: UTF8.self) }
    }

    private static func path(_ components: [String]) -> String { "/" + components.joined(separator: "/") }

    private static func parent(_ path: String) -> String {
        self.path(Array(split(path).dropLast()))
    }

    /// What exists of a path: the path itself, or, when it does not exist, the nearest folder above it
    /// that does (nothing can be behind a component that is not there), by its resolved path. Nil when
    /// that cannot be found out; a symlink that leads nowhere exists, and does not resolve.
    ///
    /// `beyondUnreadable`: also what is below a file or a folder this process may not search is judged by
    /// that file or folder, so that the operation gives its own error, which it must (the app cannot reach
    /// through either). Not for a catalog: there it stays a refusal.
    static func nearest(_ path: String, beyondUnreadable: Bool) -> (resolved: String, isTarget: Bool, info: stat)? {
        var parts = split(path)
        let count = parts.count
        while true {
            let candidate = self.path(parts)
            var value = stat()
            if lstat(candidate, &value) == 0 {
                guard let resolved = resolve(candidate) else { return nil }
                return (resolved, parts.count == count, value)
            }
            guard errno == ENOENT || beyondUnreadable && (errno == ENOTDIR || errno == EACCES), !parts.isEmpty else { return nil }
            parts.removeLast()
        }
    }

    private static func info(_ path: String) -> stat? {
        var value = stat()
        return lstat(path, &value) == 0 ? value : nil
    }

    private static func resolve(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(validatingCString: resolved)
    }
}

/// The package access of a UI-test run: every operation first passes the ``CatalogRootGuard``, then
/// goes to the real access unchanged. Used only under the UI-test guard.
public struct RootGuardedCatalogPackageAccess: CatalogPackageAccess {
    private let base: any CatalogPackageAccess
    private let rootGuard: CatalogRootGuard

    public init(base: any CatalogPackageAccess, rootGuard: CatalogRootGuard) {
        self.base = base
        self.rootGuard = rootGuard
    }

    public func assessLocation(of packageURL: URL, intent: CatalogLocationIntent) throws -> LocationAssessment {
        try rootGuard.check(packageURL)
        return try base.assessLocation(of: packageURL, intent: intent)
    }

    public func createPackage(at packageURL: URL) throws -> CreatedCatalogPackage {
        try rootGuard.check(packageURL)
        return try base.createPackage(at: packageURL)
    }

    /// Creation's own entries only, under its held lease. Refused, the lease is released and the entries stay.
    public func discardFailedCreation(_ created: CreatedCatalogPackage) throws {
        do {
            try rootGuard.check(created.paths.packageURL)
        } catch {
            created.lease.release()
            throw error
        }
        try base.discardFailedCreation(created)
    }

    public func existingPackage(at packageURL: URL) throws -> CatalogPackagePaths {
        try rootGuard.checkContents(packageURL)
        return try base.existingPackage(at: packageURL)
    }

    public func acquireWriterLease(for paths: CatalogPackagePaths) throws -> any CatalogWriterLease {
        try rootGuard.checkContents(paths.packageURL)
        return try base.acquireWriterLease(for: paths)
    }

    public func readManifest(of paths: CatalogPackagePaths) throws -> CatalogManifest? {
        try rootGuard.check(paths.packageURL)
        return try base.readManifest(of: paths)
    }

    public func writeManifest(_ manifest: CatalogManifest, to paths: CatalogPackagePaths, lease: any CatalogWriterLease) throws {
        try rootGuard.check(paths.packageURL)
        try base.writeManifest(manifest, to: paths, lease: lease)
    }

    public func sweepStaging(of paths: CatalogPackagePaths, lease: any CatalogWriterLease, olderThan grace: TimeInterval, now: Date) throws
        -> StagingSweepReport {
        try rootGuard.check(paths.packageURL)
        return try base.sweepStaging(of: paths, lease: lease, olderThan: grace, now: now)
    }
}
