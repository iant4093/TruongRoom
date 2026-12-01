import Foundation
import PhotoDomain

/// Names and paths inside a `.trcat` catalog package (document 26, "Catalog bundle and
/// durability"; `catalog.lock` added by orchestrator decision C-2).
///
/// ```text
/// <Name>.trcat/
///   catalog.sqlite (+ -wal/-shm)   SQLite owns the WAL/SHM lifecycle
///   catalog.lock                   permanent zero-length flock target, never deleted
///   catalog-manifest.json          catalog ID/format hint; not head truth
///   artifacts/  staging/  recovery/
/// ```
public struct CatalogPackagePaths: Sendable, Hashable {
    public static let packageExtension = "trcat"
    public static let databaseName = "catalog.sqlite"
    public static let lockName = "catalog.lock"
    public static let manifestName = "catalog-manifest.json"
    public static let artifactsName = "artifacts"
    public static let stagingName = "staging"
    public static let recoveryName = "recovery"

    public let packageURL: URL

    /// Accepts only a file URL whose last component ends in `.trcat` and has a name.
    public init(packageURL: URL) throws(PhotoError) {
        guard packageURL.isFileURL else {
            throw PhotoError(.invalidInput, safeDiagnostic: "catalog location is not a file URL")
        }
        let standardized = packageURL.standardizedFileURL
        guard standardized.pathExtension.lowercased() == Self.packageExtension,
              !standardized.deletingPathExtension().lastPathComponent.isEmpty
        else {
            throw PhotoError(.invalidInput, safeDiagnostic: "catalog package name must end in .trcat")
        }
        // One canonical form (directory URL built from the path) so that URLs from panels,
        // bookmarks and code compare equal regardless of trailing slashes or file-system
        // lookups that `standardizedFileURL` may make once the folder exists.
        self.packageURL = URL(fileURLWithPath: standardized.path(percentEncoded: false), isDirectory: true)
    }

    /// True when `url` names this same package (canonical comparison).
    public func isSamePackage(as url: URL) -> Bool {
        (try? CatalogPackagePaths(packageURL: url))?.packageURL == packageURL
    }

    /// The package name without the extension, for the toolbar.
    public var displayName: String { packageURL.deletingPathExtension().lastPathComponent }
    public var databaseURL: URL { packageURL.appending(path: Self.databaseName, directoryHint: .notDirectory) }
    public var lockURL: URL { packageURL.appending(path: Self.lockName, directoryHint: .notDirectory) }
    public var manifestURL: URL { packageURL.appending(path: Self.manifestName, directoryHint: .notDirectory) }
    public var artifactsURL: URL { packageURL.appending(path: Self.artifactsName, directoryHint: .isDirectory) }
    public var stagingURL: URL { packageURL.appending(path: Self.stagingName, directoryHint: .isDirectory) }
    public var recoveryURL: URL { packageURL.appending(path: Self.recoveryName, directoryHint: .isDirectory) }

    /// `artifacts/<first two hex>/<64 hex>`: where a promoted artifact lives (document 30).
    public func promotedArtifactURL(_ hash: SHA256Digest) -> URL {
        let hex = hash.hex
        return artifactsURL
            .appending(path: String(hex.prefix(2)), directoryHint: .isDirectory)
            .appending(path: hex, directoryHint: .notDirectory)
    }
}

/// The catalog manifest: a derived hint, never competing head truth (document 26). It
/// carries no schema version so a migration can never leave it stale.
public struct CatalogManifest: Sendable, Hashable, Codable {
    public static let formatIdentifier = "app.truongroom.catalog"
    public static let currentLayoutVersion = 1
    /// Manifests larger than this are rejected before decoding.
    public static let maximumByteCount = 64 * 1024

    public let format: String
    public let layoutVersion: Int
    public let catalogID: CatalogID

    public init(catalogID: CatalogID) {
        self.format = Self.formatIdentifier
        self.layoutVersion = Self.currentLayoutVersion
        self.catalogID = catalogID
    }
}

/// What the caller intends to do at a location.
public enum CatalogLocationIntent: Sendable, Hashable {
    case createWritable
    case openWritable
    case openReadOnly
}

/// The result of checking a catalog location against the writable-location policy.
public struct LocationAssessment: Sendable, Hashable {
    public enum Verdict: Sendable, Hashable {
        /// The requested intent is allowed here.
        case allowed
        /// Only read-only access is possible (for example a read-only volume).
        case readOnlyOnly(LocationKind)
        /// Refused for the requested intent.
        case refused(LocationKind)
    }

    public let verdict: Verdict
    /// Observed facts for evidence, e.g. `fileSystem=apfs`, `local=true`. No paths.
    public let facts: [String: String]
    /// Checks that could not be fully performed, stated rather than claimed.
    public let unverifiedChecks: [String]

    public init(verdict: Verdict, facts: [String: String], unverifiedChecks: [String]) {
        self.verdict = verdict
        self.facts = facts
        self.unverifiedChecks = unverifiedChecks
    }
}

/// Proof of holding the OS-level exclusive writer lock of one catalog package
/// (document 26: an OS-held exclusive advisory lock, never a stale-PID heuristic).
public protocol CatalogWriterLease: AnyObject, Sendable {
    var packageURL: URL { get }
    var isHeld: Bool { get }
    /// Releases the lock. Idempotent. The lock file itself is never deleted.
    func release()
}

/// A package created by one ``CatalogPackageAccess/createPackage(at:)`` attempt.
public struct CreatedCatalogPackage: Sendable {
    public let paths: CatalogPackagePaths
    public let lease: any CatalogWriterLease

    public init(paths: CatalogPackagePaths, lease: any CatalogWriterLease) {
        self.paths = paths
        self.lease = lease
    }
}

/// ADR-153: throws when a catalog location is refused before anything is read or written there. Only
/// a UI-test run has one; nil (every normal launch) checks nothing.
public typealias CatalogLocationGuard = @Sendable (URL) throws -> Void

/// Catalog package file operations (implemented by PhotoFiles).
public protocol CatalogPackageAccess: Sendable {
    /// Checks the writable-location policy for a package URL (or its parent for creation).
    func assessLocation(of packageURL: URL, intent: CatalogLocationIntent) throws -> LocationAssessment

    /// Creates a new package directory, takes its writer lock and creates the empty
    /// subdirectories, flushing each directory. The target must not exist.
    func createPackage(at packageURL: URL) throws -> CreatedCatalogPackage

    /// Removes exactly the entries a failed creation attempt made, while its lease is
    /// still held, then releases the lease. Never touches anything it did not create.
    func discardFailedCreation(_ created: CreatedCatalogPackage) throws

    /// Validates the shape of an existing package: a directory named `*.trcat` that
    /// contains a regular `catalog.sqlite`.
    func existingPackage(at packageURL: URL) throws -> CatalogPackagePaths

    /// Takes the exclusive writer lock without blocking. Another holder →
    /// `resourceUnavailable` with detail `catalogInUse`.
    func acquireWriterLease(for paths: CatalogPackagePaths) throws -> any CatalogWriterLease

    /// Reads the bounded manifest, or nil when it is missing.
    func readManifest(of paths: CatalogPackagePaths) throws -> CatalogManifest?

    /// Atomically writes the manifest (temp file, flush, rename, directory flush).
    /// Requires the package's held writer lease.
    func writeManifest(_ manifest: CatalogManifest, to paths: CatalogPackagePaths, lease: any CatalogWriterLease) throws

    /// S05: at writable open, under the held lease, removes only `staging/<command-uuid>/`
    /// folders older than `grace` (24 h, document 30) and reports everything else.
    func sweepStaging(of paths: CatalogPackagePaths, lease: any CatalogWriterLease, olderThan grace: TimeInterval, now: Date) throws
        -> StagingSweepReport
}

extension CatalogPackageAccess {
    public func sweepStaging(of paths: CatalogPackagePaths, lease: any CatalogWriterLease, olderThan grace: TimeInterval, now: Date) throws
        -> StagingSweepReport {
        StagingSweepReport()
    }
}
