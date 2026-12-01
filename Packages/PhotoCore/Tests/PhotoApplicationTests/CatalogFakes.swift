import Foundation
import os
import PhotoContracts
import PhotoDomain

/// Test-only fakes implementing the PhotoContracts protocols (document 25: fakes never
/// satisfy real-app release tests; the real stack is covered by package and UI tests).

final class FakeLease: CatalogWriterLease {
    let packageURL: URL
    private let held = OSAllocatedUnfairLock(initialState: true)
    init(packageURL: URL) { self.packageURL = packageURL }
    var isHeld: Bool { held.withLock { $0 } }
    func release() { held.withLock { $0 = false } }
}

final class FakeStore: CatalogStore {
    let summary: CatalogSummary
    private let closed = OSAllocatedUnfairLock(initialState: false)
    init(summary: CatalogSummary) { self.summary = summary }
    var isClosed: Bool { closed.withLock { $0 } }

    func durabilityAudit() async throws -> CatalogDurabilityAudit {
        CatalogDurabilityAudit(connections: [], maximumReaderCount: 4, sqliteVersion: "fake", compileOptions: [])
    }

    func close() async throws { closed.withLock { $0 = true } }
}

/// Records every call in order so tests can assert the use-case ordering.
final class CallLog: Sendable {
    private let entries = OSAllocatedUnfairLock<[String]>(initialState: [])
    func append(_ entry: String) { entries.withLock { $0.append(entry) } }
    var all: [String] { entries.withLock { $0 } }
}

final class FakePackageAccess: CatalogPackageAccess {
    struct State {
        var verdict: LocationAssessment.Verdict = .allowed
        var lockedElsewhere: Set<URL> = []
        var manifests: [URL: CatalogManifest] = [:]
        var existing: Set<URL> = []
        var manifestWriteError: PhotoError?
        var leases: [FakeLease] = []
    }

    let log: CallLog
    let state = OSAllocatedUnfairLock(initialState: State())

    init(log: CallLog) { self.log = log }

    func assessLocation(of packageURL: URL, intent: CatalogLocationIntent) throws -> LocationAssessment {
        log.append("assess")
        return LocationAssessment(verdict: state.withLock { $0.verdict }, facts: [:], unverifiedChecks: [])
    }

    func createPackage(at packageURL: URL) throws -> CreatedCatalogPackage {
        log.append("createPackage")
        let paths = try CatalogPackagePaths(packageURL: packageURL)
        let lease = FakeLease(packageURL: paths.packageURL)
        try state.withLock { state in
            if state.existing.contains(paths.packageURL) {
                throw PhotoError(.invalidInput, detail: .targetExists, safeDiagnostic: "exists")
            }
            state.existing.insert(paths.packageURL)
            state.leases.append(lease)
        }
        return CreatedCatalogPackage(paths: paths, lease: lease)
    }

    func discardFailedCreation(_ created: CreatedCatalogPackage) throws {
        log.append("discard")
        state.withLock { _ = $0.existing.remove(created.paths.packageURL) }
        created.lease.release()
    }

    func existingPackage(at packageURL: URL) throws -> CatalogPackagePaths {
        log.append("existingPackage")
        let paths = try CatalogPackagePaths(packageURL: packageURL)
        guard state.withLock({ $0.existing.contains(paths.packageURL) }) else {
            throw PhotoError(.sourceUnavailable, safeDiagnostic: "missing")
        }
        return paths
    }

    func acquireWriterLease(for paths: CatalogPackagePaths) throws -> any CatalogWriterLease {
        log.append("acquireLease")
        return try state.withLock { state in
            if state.lockedElsewhere.contains(paths.packageURL) {
                throw PhotoError(.resourceUnavailable, detail: .catalogInUse, retryability: .transient, safeDiagnostic: "busy")
            }
            let lease = FakeLease(packageURL: paths.packageURL)
            state.leases.append(lease)
            return lease
        }
    }

    func readManifest(of paths: CatalogPackagePaths) throws -> CatalogManifest? {
        log.append("readManifest")
        return state.withLock { $0.manifests[paths.packageURL] }
    }

    func writeManifest(_ manifest: CatalogManifest, to paths: CatalogPackagePaths, lease: any CatalogWriterLease) throws {
        log.append("writeManifest")
        try state.withLock { state in
            if let error = state.manifestWriteError { throw error }
            guard lease.isHeld else { throw PhotoError(.permissionDenied, safeDiagnostic: "no lease") }
            state.manifests[paths.packageURL] = manifest
        }
    }
}

final class FakeStoreFactory: CatalogStoreFactory {
    struct State {
        var catalogIDs: [URL: CatalogID] = [:]
        var createError: PhotoError?
        var openError: PhotoError?
        var stores: [FakeStore] = []
    }

    let log: CallLog
    let state = OSAllocatedUnfairLock(initialState: State())

    init(log: CallLog) { self.log = log }

    func createCatalog(in paths: CatalogPackagePaths, catalogID: CatalogID, lease: any CatalogWriterLease) async throws -> any CatalogStore {
        log.append("store.create")
        return try state.withLock { state in
            if let error = state.createError { throw error }
            guard lease.isHeld else { throw PhotoError(.invalidInput, safeDiagnostic: "no lease") }
            state.catalogIDs[paths.packageURL] = catalogID
            let store = FakeStore(summary: CatalogSummary(
                catalogID: catalogID, displayName: paths.displayName, schemaVersion: try CatalogSchemaVersion(1),
                committedSequence: .initial, mode: .writable
            ))
            state.stores.append(store)
            return store
        }
    }

    func openCatalog(in paths: CatalogPackagePaths, request: CatalogOpenRequest, lease: (any CatalogWriterLease)?) async throws -> any CatalogStore {
        log.append("store.open")
        return try state.withLock { state in
            if let error = state.openError { throw error }
            let id = state.catalogIDs[paths.packageURL] ?? CatalogID()
            state.catalogIDs[paths.packageURL] = id
            let mode: CatalogAccessMode
            switch request {
            case .writable:
                guard lease?.isHeld == true else { throw PhotoError(.invalidInput, safeDiagnostic: "no lease") }
                mode = .writable
            case .readOnly(let reason):
                mode = .readOnly(reason)
            }
            let store = FakeStore(summary: CatalogSummary(
                catalogID: id, displayName: paths.displayName, schemaVersion: try CatalogSchemaVersion(1),
                committedSequence: .initial, mode: mode
            ))
            state.stores.append(store)
            return store
        }
    }
}

/// The ``PhotoError`` thrown by an async `body`, or nil.
func caughtPhotoErrorAsync(_ body: () async throws -> Void) async -> PhotoError? {
    do {
        try await body()
        return nil
    } catch let error as PhotoError {
        return error
    } catch {
        return nil
    }
}
