import Darwin
import Foundation
import PhotoContracts
import PhotoDomain

/// Observed facts about the volume and sync state of a location. `nil` means the system
/// did not report the value.
public struct VolumeFacts: Sendable, Hashable {
    public var volumeIsLocal: Bool?
    public var volumeIsInternal: Bool?
    public var volumeIsRemovable: Bool?
    public var volumeIsEjectable: Bool?
    public var volumeIsReadOnly: Bool?
    /// `statfs` `f_fstypename`, e.g. `apfs`, `hfs`, `smbfs`.
    public var fileSystemType: String?
    /// `statfs` `MNT_LOCAL`.
    public var mountIsLocal: Bool?
    /// `statfs` `MNT_RDONLY`.
    public var mountIsReadOnly: Bool?
    /// `URLResourceKey.isUbiquitousItemKey` on the item or its nearest existing ancestor.
    public var isUbiquitousItem: Bool?
    /// The resolved path lies under the real home's `Library/CloudStorage` (File Provider
    /// sync roots) or `Library/Mobile Documents` (iCloud Drive).
    public var isUnderCloudStorageRoot: Bool
    /// `statfs` `f_mntonname`: the mount point of the volume (never put into evidence).
    public var mountPoint: String?

    public init(
        volumeIsLocal: Bool? = nil, volumeIsInternal: Bool? = nil, volumeIsRemovable: Bool? = nil,
        volumeIsEjectable: Bool? = nil, volumeIsReadOnly: Bool? = nil, fileSystemType: String? = nil,
        mountIsLocal: Bool? = nil, mountIsReadOnly: Bool? = nil, isUbiquitousItem: Bool? = nil,
        isUnderCloudStorageRoot: Bool = false, mountPoint: String? = nil
    ) {
        self.volumeIsLocal = volumeIsLocal
        self.volumeIsInternal = volumeIsInternal
        self.volumeIsRemovable = volumeIsRemovable
        self.volumeIsEjectable = volumeIsEjectable
        self.volumeIsReadOnly = volumeIsReadOnly
        self.fileSystemType = fileSystemType
        self.mountIsLocal = mountIsLocal
        self.mountIsReadOnly = mountIsReadOnly
        self.isUbiquitousItem = isUbiquitousItem
        self.isUnderCloudStorageRoot = isUnderCloudStorageRoot
        self.mountPoint = mountPoint
    }

    /// Facts as strings for evidence. Contains no path.
    public var evidence: [String: String] {
        func text(_ value: Bool?) -> String { value.map { $0 ? "true" : "false" } ?? "unknown" }
        return [
            "volumeIsLocal": text(volumeIsLocal),
            "volumeIsInternal": text(volumeIsInternal),
            "volumeIsRemovable": text(volumeIsRemovable),
            "volumeIsEjectable": text(volumeIsEjectable),
            "volumeIsReadOnly": text(volumeIsReadOnly),
            "fileSystemType": fileSystemType ?? "unknown",
            "mountIsLocal": text(mountIsLocal),
            "mountIsReadOnly": text(mountIsReadOnly),
            "isUbiquitousItem": text(isUbiquitousItem),
            "isUnderCloudStorageRoot": isUnderCloudStorageRoot ? "true" : "false",
        ]
    }
}

/// The writable-catalog location policy (document 26: local APFS only initially; refuse
/// network and cloud-synchronized locations; external volumes need separate
/// qualification).
///
/// Limits, stated rather than claimed:
/// - Sync clients that watch ordinary folders (not File Provider, not iCloud) cannot be
///   detected.
/// - File Provider sync roots are recognized by location under the real home's
///   `Library/CloudStorage`. `NSFileProviderManager` is not used: the FileProvider
///   framework is outside PhotoFiles' import allowlist (document 25).
public struct CatalogLocationPolicy: Sendable {
    public static let unverifiedChecks = [
        "folder-watching sync clients that are neither iCloud nor File Provider cannot be detected",
        "File Provider roots are recognized only under the real home Library/CloudStorage (NSFileProviderManager not queried)",
    ]

    private let cloudRoots: [String]
    /// S05 (brief C5-5): the mount point of the disposable disk image a UI-test run may hold a
    /// writable catalog on (the real ENOSPC scenario on the Release build). Set only by the
    /// composition root under the UI-test guard, for exactly `…/TestWork/…/ui-runs/<run>/full-mnt`
    /// of the running test; nil in every normal launch.
    private let testDiskImageMountPoint: String?
    #if DEBUG
    /// Test-only: allows local external volumes (a bounded disposable disk image for the
    /// real ENOSPC test). Compiled out of Release builds.
    private let allowsExternalVolumesForTesting: Bool
    #endif

    /// - Parameter realHomeDirectory: the user's real home directory. In the sandbox
    ///   `HOME` is the container, so the default reads the password database.
    public init(realHomeDirectory: URL = CatalogLocationPolicy.realHomeDirectory(), uiTestDiskImageMountPoint: URL? = nil) {
        let home = realHomeDirectory.standardizedFileURL.path(percentEncoded: false)
        let base = home.hasSuffix("/") ? home : home + "/"
        cloudRoots = [base + "Library/CloudStorage/", base + "Library/Mobile Documents/"]
        testDiskImageMountPoint = uiTestDiskImageMountPoint.map(Self.normalizedMountPath)
        #if DEBUG
        allowsExternalVolumesForTesting = false
        #endif
    }

    /// The UI-test disk-image allowance accepts only `<…>/TestWork/<…>/ui-runs/<run>/full-mnt`
    /// for the given run name (S05 brief C5-5); anything else yields nil (no allowance).
    public static func uiTestDiskImageMountPoint(_ path: String?, runName: String) -> URL? {
        guard let path, path.hasPrefix("/"), !runName.isEmpty,
              runName.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
        else { return nil }
        let normalized = normalizedMountPath(URL(fileURLWithPath: path))
        guard normalized.contains("/TestWork/"), normalized.hasSuffix("/ui-runs/\(runName)/full-mnt"),
              !normalized.split(separator: "/").contains("..")
        else { return nil }
        return URL(fileURLWithPath: normalized, isDirectory: true)
    }

    static func normalizedMountPath(_ url: URL) -> String {
        var path = url.standardizedFileURL.path(percentEncoded: false)
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }

    #if DEBUG
    /// Test-only initializer (compiled out of Release).
    public init(realHomeDirectory: URL, allowingExternalVolumesForTesting: Bool) {
        let home = realHomeDirectory.standardizedFileURL.path(percentEncoded: false)
        let base = home.hasSuffix("/") ? home : home + "/"
        cloudRoots = [base + "Library/CloudStorage/", base + "Library/Mobile Documents/"]
        testDiskImageMountPoint = nil
        allowsExternalVolumesForTesting = allowingExternalVolumesForTesting
    }
    #endif

    /// The real home directory from the password database (not `HOME`).
    public static func realHomeDirectory() -> URL {
        if let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: directory), isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    /// Assesses `packageURL`. For creation the package does not exist yet, so the facts
    /// come from its nearest existing ancestor.
    public func assess(_ packageURL: URL, intent: CatalogLocationIntent) throws -> LocationAssessment {
        let facts = try observeFacts(at: packageURL)
        return evaluate(facts, intent: intent)
    }

    /// Pure policy decision over observed facts (unit-tested with injected facts).
    public func evaluate(_ facts: VolumeFacts, intent: CatalogLocationIntent) -> LocationAssessment {
        var unverified = Self.unverifiedChecks
        func result(_ verdict: LocationAssessment.Verdict) -> LocationAssessment {
            LocationAssessment(verdict: verdict, facts: facts.evidence, unverifiedChecks: unverified)
        }

        // Network file systems: SQLite WAL needs shared memory on one host, so even
        // read-only access is refused.
        if facts.volumeIsLocal == false || facts.mountIsLocal == false {
            return result(.refused(.network))
        }
        if facts.volumeIsLocal == nil && facts.mountIsLocal == nil {
            unverified.append("volume locality not reported; treated as network")
            return result(.refused(.network))
        }
        if intent == .openReadOnly {
            return result(.allowed)
        }
        if facts.isUbiquitousItem == true || facts.isUnderCloudStorageRoot {
            return result(.refused(.cloudSynced))
        }
        var external = facts.volumeIsInternal != true || facts.volumeIsRemovable == true
            || facts.volumeIsEjectable == true
        #if DEBUG
        if allowsExternalVolumesForTesting { external = false }
        #endif
        if external, let allowed = testDiskImageMountPoint, let mount = facts.mountPoint, mount == allowed,
           facts.fileSystemType?.lowercased() == "apfs", facts.volumeIsLocal == true || facts.mountIsLocal == true {
            // A UI-test run's own disposable disk image (S05 C5-5), disclosed in its run.json.
            external = false
            unverified.append("UI-test allowance: the run's disposable disk image (not a qualified external volume)")
        }
        if external {
            if facts.volumeIsInternal == nil { unverified.append("volume internal flag not reported; treated as external") }
            return result(.refused(.externalVolume))
        }
        if facts.fileSystemType?.lowercased() != "apfs" {
            return result(.refused(.unqualifiedFilesystem))
        }
        if facts.volumeIsReadOnly == true || facts.mountIsReadOnly == true {
            return result(intent == .createWritable ? .refused(.readOnlyVolume) : .readOnlyOnly(.readOnlyVolume))
        }
        return result(.allowed)
    }

    /// Reads resource values and `statfs` for the item or its nearest existing ancestor.
    public func observeFacts(at url: URL) throws -> VolumeFacts {
        // A path-string URL, and a bounded walk: an NSURL-bridged URL's
        // deletingLastPathComponent() never converges past "/" (S03 disk incident).
        var probe = URL(fileURLWithPath: url.standardizedFileURL.path(percentEncoded: false))
        var steps = 0
        while (try lstatIfPresent(probe, operation: "inspect catalog location")) == nil {
            let parent = probe.deletingLastPathComponent()
            steps += 1
            if steps > 1024 || parent.path(percentEncoded: false) == probe.path(percentEncoded: false) {
                throw PhotoError(.sourceUnavailable, safeDiagnostic: "no existing ancestor for the catalog location")
            }
            probe = parent
        }
        let keys: Set<URLResourceKey> = [
            .volumeIsLocalKey, .volumeIsInternalKey, .volumeIsRemovableKey, .volumeIsEjectableKey,
            .volumeIsReadOnlyKey, .isUbiquitousItemKey,
        ]
        let values: URLResourceValues
        do {
            values = try probe.resourceValues(forKeys: keys)
        } catch {
            throw POSIXErrorMapping.error(from: error, operation: "read volume properties")
        }
        var facts = VolumeFacts(
            volumeIsLocal: values.volumeIsLocal,
            volumeIsInternal: values.volumeIsInternal,
            volumeIsRemovable: values.volumeIsRemovable,
            volumeIsEjectable: values.volumeIsEjectable,
            volumeIsReadOnly: values.volumeIsReadOnly,
            isUbiquitousItem: values.isUbiquitousItem
        )
        var info = statfs()
        let status = try withFileSystemPath(probe) { path in
            let value = statfs(path, &info)
            return SyscallResult(value: value, errorNumber: value < 0 ? errno : 0)
        }
        guard status.succeeded else {
            throw POSIXErrorMapping.error(errno: status.errorNumber, operation: "statfs catalog location")
        }
        facts.fileSystemType = withUnsafeBytes(of: info.f_fstypename) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        facts.mountIsLocal = (info.f_flags & UInt32(MNT_LOCAL)) != 0
        facts.mountIsReadOnly = (info.f_flags & UInt32(MNT_RDONLY)) != 0
        facts.mountPoint = withUnsafeBytes(of: info.f_mntonname) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        // No symlink resolution: resolving walks every ancestor folder, which the sandbox
        // does not grant and which makes macOS ask for Desktop/Documents access (observed in
        // S02 real use). The standardized path plus the ubiquitous flag cover cloud roots.
        let resolved = probe.standardizedFileURL.path(percentEncoded: false)
        let resolvedDirectory = resolved.hasSuffix("/") ? resolved : resolved + "/"
        facts.isUnderCloudStorageRoot = cloudRoots.contains { resolvedDirectory.hasPrefix($0) }
        return facts
    }
}
