import Foundation
import Testing
import PhotoApplication
import PhotoContracts
import PhotoDomain

/// Use-case ordering, one-catalog-per-process state and the read-only gate, with fakes.
@Suite("Catalog create/open/close use cases")
struct CatalogSessionControllerTests {
    let log = CallLog()
    let access: FakePackageAccess
    let factory: FakeStoreFactory
    let controller: CatalogSessionController
    let alpha = URL(fileURLWithPath: "/fake/work/S02 Alpha.trcat", isDirectory: true)
    let beta = URL(fileURLWithPath: "/fake/work/S02 Beta.trcat", isDirectory: true)

    init() {
        access = FakePackageAccess(log: log)
        factory = FakeStoreFactory(log: log)
        controller = CatalogSessionController(packageAccess: access, storeFactory: factory)
    }

    @Test("Create: assess → package+lock → schema → manifest last; the manifest carries the store's ID")
    func createOrdering() async throws {
        let summary = try await controller.createCatalog(at: alpha)
        #expect(log.all == ["createPackage", "assess", "store.create", "writeManifest"])
        #expect(summary.displayName == "S02 Alpha")
        #expect(summary.mode == .writable)
        #expect(access.state.withLock { $0.manifests[alpha.standardizedFileURL]?.catalogID } == summary.catalogID)
        #expect(await controller.currentSummary == summary)
    }

    @Test("Create at a refused location removes its package folder again and writes no schema", arguments: LocationKind.allCases)
    func createRefused(kind: LocationKind) async {
        access.state.withLock { $0.verdict = .refused(kind) }
        let error = await caughtPhotoErrorAsync { _ = try await controller.createCatalog(at: alpha) }
        #expect(error?.code == .unsupportedOperation)
        #expect(error?.detail == .unsupportedLocation(kind))
        #expect(log.all == ["createPackage", "assess", "discard"])
        #expect(access.state.withLock { !$0.existing.contains(alpha.standardizedFileURL) })
    }

    @Test("A failed schema creation discards only this attempt's package and keeps the error")
    func createFailureDiscards() async {
        let failure = PhotoError(.diskFull, safeDiagnostic: "full")
        factory.state.withLock { $0.createError = failure }
        let error = await caughtPhotoErrorAsync { _ = try await controller.createCatalog(at: alpha) }
        #expect(error?.code == .diskFull)
        #expect(error?.operationID != failure.operationID, "re-attributed to the use case's operation")
        #expect(log.all == ["createPackage", "assess", "store.create", "discard"])
        #expect(access.state.withLock { state in state.leases.allSatisfy { !$0.isHeld } })
        #expect(await controller.currentSummary == nil)
    }

    @Test("A failed manifest write closes the new store and discards the package")
    func manifestFailureDiscards() async {
        access.state.withLock { $0.manifestWriteError = PhotoError(.diskFull, safeDiagnostic: "full") }
        let error = await caughtPhotoErrorAsync { _ = try await controller.createCatalog(at: alpha) }
        #expect(error?.code == .diskFull)
        #expect(factory.state.withLock { state in state.stores.allSatisfy(\.isClosed) })
        #expect(log.all.last == "discard")
    }

    @Test("Open writable takes the lock after the package and manifest checks; a missing manifest is restored")
    func openWritable() async throws {
        let created = try await controller.createCatalog(at: alpha)
        try await controller.closeCatalog()
        access.state.withLock { $0.manifests = [:] }
        let summary = try await controller.openCatalog(at: alpha, request: .writable)
        #expect(summary.catalogID == created.catalogID)
        #expect(Array(log.all.suffix(6)) == ["assess", "existingPackage", "readManifest", "acquireLease", "store.open", "writeManifest"])
        #expect(access.state.withLock { $0.manifests[alpha.standardizedFileURL]?.catalogID } == created.catalogID)
    }

    @Test("A manifest ID that disagrees with the database is an integrity failure; lock released, store closed")
    func manifestMismatch() async throws {
        _ = try await controller.createCatalog(at: alpha)
        try await controller.closeCatalog()
        access.state.withLock { $0.manifests[alpha.standardizedFileURL] = CatalogManifest(catalogID: CatalogID()) }
        let error = await caughtPhotoErrorAsync { _ = try await controller.openCatalog(at: alpha, request: .writable) }
        #expect(error?.code == .integrityFailure)
        #expect(error?.detail == .catalogIDMismatch)
        #expect(access.state.withLock { state in state.leases.allSatisfy { !$0.isHeld } })
        #expect(factory.state.withLock { state in state.stores.allSatisfy(\.isClosed) })
        #expect(await controller.currentSummary == nil)
    }

    @Test("Already open elsewhere → catalogInUse; Open Read-Only then works without a lock")
    func openInUseThenReadOnly() async throws {
        _ = try await controller.createCatalog(at: alpha)
        try await controller.closeCatalog()
        access.state.withLock { _ = $0.lockedElsewhere.insert(alpha.standardizedFileURL) }
        let error = await caughtPhotoErrorAsync { _ = try await controller.openCatalog(at: alpha, request: .writable) }
        #expect(error?.code == .resourceUnavailable)
        #expect(error?.detail == .catalogInUse)
        let leasesBefore = access.state.withLock { $0.leases.count }
        let summary = try await controller.openCatalog(at: alpha, request: .readOnly(.openInAnotherProcess))
        #expect(summary.mode == .readOnly(.openInAnotherProcess))
        #expect(access.state.withLock { $0.leases.count } == leasesBefore, "read-only sessions never take the lock")

        let gate = await caughtPhotoErrorAsync { try await controller.requireWritableSession(for: "edit") }
        #expect(gate?.code == .permissionDenied)
        #expect(gate?.detail == .readOnlyCatalog)
    }

    @Test("A read-only volume opens read-only automatically")
    func readOnlyVolume() async throws {
        _ = try await controller.createCatalog(at: alpha)
        try await controller.closeCatalog()
        access.state.withLock { $0.verdict = .readOnlyOnly(.readOnlyVolume) }
        let summary = try await controller.openCatalog(at: alpha, request: .writable)
        #expect(summary.mode == .readOnly(.readOnlyVolume))
    }

    @Test("One catalog per process: opening another closes the current store and releases its lock")
    func oneCatalogPerProcess() async throws {
        _ = try await controller.createCatalog(at: alpha)
        let firstStore = try #require(factory.state.withLock { $0.stores.first })
        let firstLease = try #require(access.state.withLock { $0.leases.first })
        _ = try await controller.createCatalog(at: beta)
        #expect(firstStore.isClosed)
        #expect(!firstLease.isHeld)
        #expect(await controller.currentSummary?.displayName == "S02 Beta")
    }

    @Test("Re-opening the open catalog returns it without a second open")
    func reopenSameCatalog() async throws {
        let created = try await controller.createCatalog(at: alpha)
        let before = log.all.count
        let again = try await controller.openCatalog(at: alpha, request: .writable)
        #expect(again == created)
        #expect(log.all.count == before)
    }

    @Test("Close releases the lock after the store is closed; the gate then reports no catalog")
    func close() async throws {
        _ = try await controller.createCatalog(at: alpha)
        try await controller.closeCatalog()
        #expect(factory.state.withLock { state in state.stores.allSatisfy(\.isClosed) })
        #expect(access.state.withLock { state in state.leases.allSatisfy { !$0.isHeld } })
        let gate = await caughtPhotoErrorAsync { try await controller.requireWritableSession(for: "edit") }
        #expect(gate?.code == .invalidInput)
        try await controller.closeCatalog() // idempotent
    }
}

@Suite("Catalog error presentation (D4)")
struct CatalogErrorPresentationTests {
    @Test("Every code except cancelled maps to actionable text; cancelled shows no dialog", arguments: PhotoErrorCode.allCases)
    func everyCodeMaps(code: PhotoErrorCode) {
        let error = PhotoError(code, safeDiagnostic: "diagnostic")
        for attempt in [CatalogAttempt.create, .openWritable, .openReadOnly] {
            let alert = CatalogErrorPresentation.alert(for: error, catalogName: "S02 Alpha", attempt: attempt)
            if code == .cancelled {
                #expect(alert == nil)
            } else {
                #expect(alert?.title.isEmpty == false)
                #expect(alert?.message.isEmpty == false)
                #expect(alert?.actions.isEmpty == false)
                #expect(alert?.reference.contains(code.rawValue) == true)
                #expect(alert?.reference.contains(error.operationID.description) == true)
            }
        }
    }

    @Test("Already open elsewhere offers Open Read-Only when opening for editing")
    func inUseOffersReadOnly() throws {
        let error = PhotoError(.resourceUnavailable, detail: .catalogInUse, safeDiagnostic: "busy")
        let alert = try #require(CatalogErrorPresentation.alert(for: error, catalogName: "S02 Alpha", attempt: .openWritable))
        #expect(alert.title == "“S02 Alpha” is already open in another TruongRoom process.")
        #expect(alert.actions == [.openReadOnly, .cancel])
    }

    @Test("Newer catalogs offer read-only only when their minimum reader allows it")
    func newerCatalog() throws {
        let readable = PhotoError(.unsupportedFormat, detail: .newerCatalog(readOnlyAvailable: true), safeDiagnostic: "x")
        #expect(CatalogErrorPresentation.alert(for: readable, catalogName: "C", attempt: .openWritable)?.actions == [.openReadOnly, .cancel])
        let unreadable = PhotoError(.unsupportedFormat, detail: .newerCatalog(readOnlyAvailable: false), safeDiagnostic: "x")
        #expect(CatalogErrorPresentation.alert(for: unreadable, catalogName: "C", attempt: .openWritable)?.actions == [.ok])
    }

    @Test("Refused locations explain the reason and offer another location when creating", arguments: LocationKind.allCases)
    func refusedLocation(kind: LocationKind) throws {
        let error = PhotoError(.unsupportedOperation, detail: .unsupportedLocation(kind), safeDiagnostic: "x")
        let alert = try #require(CatalogErrorPresentation.alert(for: error, catalogName: "C", attempt: .create))
        #expect(alert.actions.first == .chooseAnotherLocation)
        #expect(alert.message.contains("Nothing was created"))
        #expect(alert.reference.contains("unsupportedLocation.\(kind.rawValue)"))
    }

    @Test("Migration requiring a backup offers Back Up and Update…, read-only and Cancel (S05b, ADR-043 item 5)")
    func migrationRequiresBackup() throws {
        let error = PhotoError(.unsupportedOperation, detail: .migrationRequiresBackup, safeDiagnostic: "x")
        let alert = try #require(CatalogErrorPresentation.alert(for: error, catalogName: "C", attempt: .openWritable))
        #expect(alert.message.contains("verified backup"))
        #expect(alert.actions == [.backUpAndUpdate, .openReadOnly, .cancel])
        #expect(CatalogAlertContent.Action.backUpAndUpdate.title == "Back Up and Update…")
        #expect(CatalogErrorPresentation.alert(for: error, catalogName: "C", attempt: .create)?.actions == [.ok])
    }

    @Test("A refused backup destination names the reason and offers another folder")
    func backupDestinationRefused() throws {
        for refusal in BackupDestinationRefusal.allCases {
            let error = PhotoError(.unsupportedOperation, detail: .backupDestinationRefused(refusal), safeDiagnostic: "x")
            let alert = try #require(CatalogErrorPresentation.alert(for: error, catalogName: "C", attempt: .openWritable))
            #expect(alert.actions == [.chooseAnotherLocation, .cancel])
            #expect(alert.reference.contains("backupDestinationRefused.\(refusal.rawValue)"))
        }
    }

    @Test("A missing Open Recent catalog offers removal from the list (never pruned silently)")
    func missingRecentOffersRemoval() throws {
        let error = PhotoError(.sourceUnavailable, safeDiagnostic: "resolve bookmark failed")
        let alert = try #require(CatalogErrorPresentation.alert(for: error, catalogName: "Gone", attempt: .openRecent))
        #expect(alert.actions == [.removeFromRecents, .cancel])
        #expect(alert.message.contains("nothing on disk is deleted"))
        #expect(CatalogErrorPresentation.alert(for: error, catalogName: "Gone", attempt: .openWritable)?.actions == [.ok])
    }
}
