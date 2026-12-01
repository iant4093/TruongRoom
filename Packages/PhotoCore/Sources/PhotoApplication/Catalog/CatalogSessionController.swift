import Foundation
import PhotoContracts
import PhotoDomain

/// One open catalog: its store, its package and (for writable sessions) the writer lock.
public struct CatalogSession: Sendable {
    public let store: any CatalogStore
    public let paths: CatalogPackagePaths
    let lease: (any CatalogWriterLease)?

    public var summary: CatalogSummary { store.summary }
}

/// Catalog create/open/close use cases and the one-catalog-per-process state
/// (document 02: "One catalog open per app process, like Lightroom Classic").
///
/// Ordering (brief sections 3 and 5, accepted; creation order adjusted for the sandbox):
/// - create: package folder + writer lock (mkdir is the exclusive "must not exist" check)
///   → assess the location on that folder → schema and `catalog_info` in one transaction →
///   settings audit → manifest last. A refusal or failure removes only what this attempt
///   created.
/// - open: assess location → package shape → bounded manifest → writer lock (writable) →
///   version gates → settings audit → manifest/ID match.
///
/// The actor runs off the main actor. Its file-system calls are short blocking system
/// calls executed on the actor's executor; the dedicated bounded workers of document 26
/// arrive with the S07 scheduler. It never touches SQL: storage goes through the
/// PhotoContracts protocols injected by the composition root.
public actor CatalogSessionController {
    private let packageAccess: any CatalogPackageAccess
    private let storeFactory: any CatalogStoreFactory
    private var current: CatalogSession?

    public init(packageAccess: any CatalogPackageAccess, storeFactory: any CatalogStoreFactory) {
        self.packageAccess = packageAccess
        self.storeFactory = storeFactory
    }

    public var currentSummary: CatalogSummary? { current?.summary }
    public var currentPackageURL: URL? { current?.paths.packageURL }
    /// The open catalog's store (import jobs and Library queries go through its
    /// `importStore`/`libraryQuery` contracts; S03).
    public var currentStore: (any CatalogStore)? { current?.store }
    /// The staging sweep of the last writable open (S05; nil before any, or when it failed).
    public private(set) var lastStagingSweep: StagingSweepReport?
    /// Unreferenced `staging/<command-uuid>/` folders are removed after this grace period
    /// (document 30: 24 hours).
    public static let stagingGrace: TimeInterval = 24 * 3600

    /// Creates a new, empty catalog package and makes it the open catalog.
    public func createCatalog(at packageURL: URL) async throws -> CatalogSummary {
        let operationID = OperationID()
        do {
            let paths = try CatalogPackagePaths(packageURL: packageURL)
            // The sandbox grants the save panel's target path only, not its parent folder,
            // so the location is assessed on the newly created (still empty) package
            // folder; a refused location removes it again before anything else is written.
            let created = try packageAccess.createPackage(at: paths.packageURL)
            do {
                let assessment = try packageAccess.assessLocation(of: created.paths.packageURL, intent: .createWritable)
                switch assessment.verdict {
                case .allowed:
                    break
                case .refused(let kind), .readOnlyOnly(let kind):
                    throw PhotoError(
                        .unsupportedOperation, detail: .unsupportedLocation(kind),
                        safeDiagnostic: "writable catalogs are not supported at this location (\(kind.rawValue))"
                    )
                }
                try Task.checkCancellation()
                let store = try await storeFactory.createCatalog(
                    in: created.paths, catalogID: CatalogID(), lease: created.lease
                )
                do {
                    try packageAccess.writeManifest(
                        CatalogManifest(catalogID: store.summary.catalogID), to: created.paths, lease: created.lease
                    )
                } catch {
                    try? await store.close()
                    throw error
                }
                await replaceCurrent(with: CatalogSession(store: store, paths: created.paths, lease: created.lease))
                return store.summary
            } catch {
                // The original failure is what the user must see. A leftover that cannot be
                // removed is never deleted further than this attempt's own entries.
                try? packageAccess.discardFailedCreation(created)
                throw error
            }
        } catch {
            throw Self.typed(error, operation: "create catalog", operationID: operationID)
        }
    }

    /// Opens an existing catalog, closing the current one first when it is a different
    /// package. Re-opening the already open package in a compatible mode returns it.
    public func openCatalog(at packageURL: URL, request: CatalogOpenRequest) async throws -> CatalogSummary {
        let operationID = OperationID()
        do {
            let requestedPaths = try CatalogPackagePaths(packageURL: packageURL)
            if let current, current.paths == requestedPaths {
                if case .readOnly = request { return current.summary }
                if current.summary.mode.isWritable { return current.summary }
                // Upgrade from read-only to writable: close the read-only session first.
                try await closeCatalog()
            }

            var effectiveRequest = request
            let intent: CatalogLocationIntent = switch request {
            case .writable: .openWritable
            case .readOnly: .openReadOnly
            }
            let assessment = try packageAccess.assessLocation(of: requestedPaths.packageURL, intent: intent)
            switch assessment.verdict {
            case .allowed:
                break
            case .readOnlyOnly:
                effectiveRequest = .readOnly(.readOnlyVolume)
            case .refused(let kind):
                throw PhotoError(
                    .unsupportedOperation, detail: .unsupportedLocation(kind),
                    safeDiagnostic: "catalogs are not supported at this location (\(kind.rawValue))"
                )
            }

            let paths = try packageAccess.existingPackage(at: requestedPaths.packageURL)
            let manifest = try packageAccess.readManifest(of: paths)

            switch effectiveRequest {
            case .writable:
                let lease = try packageAccess.acquireWriterLease(for: paths)
                do {
                    let store = try await storeFactory.openCatalog(in: paths, request: .writable, lease: lease)
                    do {
                        try Self.checkManifest(manifest, matches: store.summary)
                        if manifest == nil {
                            // The manifest is a derived hint; restore it from the database.
                            try packageAccess.writeManifest(
                                CatalogManifest(catalogID: store.summary.catalogID), to: paths, lease: lease
                            )
                        }
                    } catch {
                        try? await store.close()
                        throw error
                    }
                    await replaceCurrent(with: CatalogSession(store: store, paths: paths, lease: lease))
                    // S05: under the held lock, remove only staging folders older than 24 h.
                    // A failed sweep never blocks the open; leftovers are reported by the verifier.
                    lastStagingSweep = try? packageAccess.sweepStaging(
                        of: paths, lease: lease, olderThan: Self.stagingGrace, now: Date()
                    )
                    return store.summary
                } catch {
                    lease.release()
                    throw error
                }

            case .readOnly(let reason):
                let store = try await storeFactory.openCatalog(in: paths, request: .readOnly(reason), lease: nil)
                do {
                    try Self.checkManifest(manifest, matches: store.summary)
                } catch {
                    try? await store.close()
                    throw error
                }
                await replaceCurrent(with: CatalogSession(store: store, paths: paths, lease: nil))
                return store.summary
            }
        } catch {
            throw Self.typed(error, operation: "open catalog", operationID: operationID)
        }
    }

    /// Closes the open catalog (database first, then the writer lock).
    public func closeCatalog() async throws {
        guard let session = current else { return }
        do {
            try await session.store.close()
        } catch {
            // The database did not close cleanly: keep the session and its writer lock so no
            // second writer can start, and report the failure.
            throw Self.typed(error, operation: "close catalog", operationID: OperationID())
        }
        current = nil
        session.lease?.release()
    }

    /// The open catalog's package paths (S05b: the backup's live artifacts).
    public var currentPaths: CatalogPackagePaths? { current?.paths }

    /// S05b (brief section 4): runs `body` under this package's exclusive writer lock with no
    /// session open on it (a read-only session of the same package is closed first; another open
    /// catalog stays open). The lock is released afterwards on every path. Errors from `body`
    /// pass through unchanged; package and lock errors are typed.
    public func withExclusiveLease<T: Sendable>(
        for packageURL: URL, _ body: @Sendable (CatalogPackagePaths, any CatalogWriterLease) async throws -> T
    ) async throws -> T {
        let operationID = OperationID()
        let paths: CatalogPackagePaths
        let lease: any CatalogWriterLease
        do {
            let requested = try CatalogPackagePaths(packageURL: packageURL)
            if let current, current.paths == requested {
                try await closeCatalog()
            }
            let assessment = try packageAccess.assessLocation(of: requested.packageURL, intent: .openWritable)
            switch assessment.verdict {
            case .allowed:
                break
            case .readOnlyOnly(let kind), .refused(let kind):
                throw PhotoError(
                    .unsupportedOperation, detail: .unsupportedLocation(kind),
                    safeDiagnostic: "catalogs cannot be changed at this location (\(kind.rawValue))"
                )
            }
            paths = try packageAccess.existingPackage(at: requested.packageURL)
            lease = try packageAccess.acquireWriterLease(for: paths)
        } catch {
            throw Self.typed(error, operation: "lock catalog", operationID: operationID)
        }
        defer { lease.release() }
        return try await body(paths, lease)
    }

    /// The read-only gate for every mutating command (`permissionDenied` /
    /// `readOnlyCatalog`).
    public func requireWritableSession(for operation: String) throws {
        guard let current else {
            throw PhotoError(.invalidInput, safeDiagnostic: "\(operation) needs an open catalog")
        }
        guard current.summary.mode.isWritable, let lease = current.lease, lease.isHeld else {
            throw PhotoError(
                .permissionDenied, detail: .readOnlyCatalog,
                safeDiagnostic: "\(operation) refused: the catalog is open read-only"
            )
        }
    }

    /// The settings audit of the open catalog, for diagnostics and evidence.
    public func durabilityAudit() async throws -> CatalogDurabilityAudit? {
        guard let current else { return nil }
        return try await current.store.durabilityAudit()
    }

    // MARK: Private

    /// Leases of previous catalogs whose database failed to close; held until the process
    /// ends so no other writer can open a possibly unclosed database.
    private var retainedLeases: [any CatalogWriterLease] = []

    private func replaceCurrent(with session: CatalogSession) async {
        if let previous = current {
            current = nil
            do {
                try await previous.store.close()
                previous.lease?.release()
            } catch {
                if let lease = previous.lease { retainedLeases.append(lease) }
            }
        }
        current = session
    }

    private static func checkManifest(_ manifest: CatalogManifest?, matches summary: CatalogSummary) throws {
        if let manifest, manifest.catalogID != summary.catalogID {
            throw PhotoError(
                .integrityFailure, detail: .catalogIDMismatch,
                safeDiagnostic: "catalog manifest ID does not match the database"
            )
        }
    }

    private static func typed(_ error: any Error, operation: String, operationID: OperationID) -> PhotoError {
        if let photoError = error as? PhotoError {
            return photoError.attributed(to: operationID)
        }
        if error is CancellationError {
            return PhotoError(.cancelled, operationID: operationID, safeDiagnostic: "\(operation) cancelled")
        }
        return PhotoError(.ioFailure, operationID: operationID, safeDiagnostic: "\(operation) failed: \(type(of: error))")
    }
}
