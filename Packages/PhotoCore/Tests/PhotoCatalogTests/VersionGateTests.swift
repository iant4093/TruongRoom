import Foundation
import GRDB
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoCatalog

/// C5 (brief section 6): version gates before anything can write.
@Suite("Version gates: newer, pending, foreign, empty and corrupt catalogs", .serialized)
struct VersionGateTests {
    let factory = GRDBCatalogStoreFactory()

    @Test("A newer catalog (future-schema.sql) is refused writable with its bytes unchanged, and opens read-only")
    func newerCatalog() async throws {
        let workspace = try TestWorkspace("gate-newer")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage("Future")
        try loadFixture("future-schema.sql", into: paths)
        let before = try databaseHashes(paths)

        let error = await caughtPhotoErrorAsync { _ = try await factory.openCatalog(in: paths, request: .writable, lease: lease) }
        #expect(error?.code == .unsupportedFormat)
        #expect(error?.detail == .newerCatalog(readOnlyAvailable: true))
        #expect(try databaseHashes(paths)["catalog.sqlite"] == before["catalog.sqlite"], "refused catalog bytes unchanged")

        let store = try await factory.openCatalog(in: paths, request: .readOnly(.openInAnotherProcess), lease: nil)
        #expect(store.summary.mode == .readOnly(.newerCatalog))
        #expect(store.summary.schemaVersion.rawValue == 999)
        #expect(store.summary.catalogID.description == "00112233-4455-6677-8899-aabbccddeeff")
        try await store.close()
        #expect(try databaseHashes(paths)["catalog.sqlite"] == before["catalog.sqlite"])
    }

    @Test("A catalog whose minimum reader is newer cannot be opened at all")
    func newerReader() async throws {
        let workspace = try TestWorkspace("gate-reader")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage("Future Reader")
        try loadFixture("future-schema.sql", into: paths)
        let queue = try DatabaseQueue(path: paths.databaseURL.path(percentEncoded: false))
        try await queue.write { db in try db.execute(sql: "UPDATE catalog_info SET min_reader = 2") }
        try queue.close()
        let writable = await caughtPhotoErrorAsync { _ = try await factory.openCatalog(in: paths, request: .writable, lease: lease) }
        #expect(writable?.detail == .newerCatalog(readOnlyAvailable: false))
        let readOnly = await caughtPhotoErrorAsync {
            _ = try await factory.openCatalog(in: paths, request: .readOnly(.openInAnotherProcess), lease: nil)
        }
        #expect(readOnly?.detail == .newerCatalog(readOnlyAvailable: false))
    }

    @Test("A pending migration refuses writable open (migrationRequiresBackup), bytes unchanged; read-only works")
    func pendingMigration() async throws {
        let workspace = try TestWorkspace("gate-pending")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage("Older")
        try await createCatalog(in: paths, lease: lease).close()
        let before = try databaseHashes(paths)

        // A build that knows a (test-only) next migration sees this current catalog as pending.
        // The test-only next migration is the one after production's newest (v8 since S07's v7).
        let current = CatalogSchema.supportedWriterLevel
        let next = CatalogMigration(
            version: try CatalogSchemaVersion(stored: current + 1), minimumReader: 1, minimumWriter: current, foreignKeyChecks: .deferred
        ) { db, _ in
            try db.execute(sql: "CREATE TABLE future_feature(id INTEGER PRIMARY KEY)")
        }
        let newerBuild = GRDBCatalogStoreFactory(schema: CatalogSchema(migrations: CatalogSchema.production.migrations + [next]))
        let error = await caughtPhotoErrorAsync { _ = try await newerBuild.openCatalog(in: paths, request: .writable, lease: lease) }
        #expect(error?.code == .unsupportedOperation)
        #expect(error?.detail == .migrationRequiresBackup)
        #expect(try databaseHashes(paths)["catalog.sqlite"] == before["catalog.sqlite"])

        let store = try await newerBuild.openCatalog(in: paths, request: .readOnly(.migrationPending), lease: nil)
        #expect(store.summary.mode == .readOnly(.migrationPending))
        try await store.close()
    }

    @Test("grdb_migrations disagreeing with catalog_info.schema_version is an integrity failure (C-5)")
    func versionRecordsDisagree() async throws {
        let workspace = try TestWorkspace("gate-disagree")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage("Disagree")
        try await createCatalog(in: paths, lease: lease).close()
        // A build that knows one more migration than production reads a catalog that records it
        // as applied in grdb_migrations while catalog_info still says the current schema.
        let current = CatalogSchema.supportedWriterLevel
        let extra = CatalogMigration(
            version: try CatalogSchemaVersion(stored: current + 1), minimumReader: 1, minimumWriter: current, foreignKeyChecks: .deferred
        ) { _, _ in }
        let twoVersionBuild = GRDBCatalogStoreFactory(schema: CatalogSchema(migrations: CatalogSchema.production.migrations + [extra]))
        let queue = try DatabaseQueue(path: paths.databaseURL.path(percentEncoded: false))
        try await queue.write { db in try db.execute(sql: "INSERT INTO grdb_migrations VALUES('\(extra.identifier)')") }
        try queue.close()
        let error = await caughtPhotoErrorAsync { _ = try await twoVersionBuild.openCatalog(in: paths, request: .writable, lease: lease) }
        #expect(error?.code == .integrityFailure)

        // Removing the extra record restores agreement and the catalog opens again.
        let repair = try DatabaseQueue(path: paths.databaseURL.path(percentEncoded: false))
        try await repair.write { db in try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = '\(extra.identifier)'") }
        try repair.close()
        let reopened = try await factory.openCatalog(in: paths, request: .writable, lease: lease)
        try await reopened.close()
    }

    @Test("A foreign SQLite database is notACatalog; an empty file is incomplete; garbage is integrityFailure")
    func foreignEmptyGarbage() async throws {
        let workspace = try TestWorkspace("gate-foreign")
        defer { workspace.remove() }

        let (foreign, foreignLease) = try workspace.makePackage("Foreign")
        let queue = try DatabaseQueue(path: foreign.databaseURL.path(percentEncoded: false))
        try await queue.write { db in try db.execute(sql: "CREATE TABLE notes(id INTEGER PRIMARY KEY, body TEXT)") }
        try queue.close()
        let foreignBefore = try databaseHashes(foreign)
        let foreignError = await caughtPhotoErrorAsync { _ = try await factory.openCatalog(in: foreign, request: .writable, lease: foreignLease) }
        #expect(foreignError?.code == .unsupportedFormat)
        #expect(foreignError?.detail == .notACatalog)
        #expect(try databaseHashes(foreign)["catalog.sqlite"] == foreignBefore["catalog.sqlite"])

        let (empty, emptyLease) = try workspace.makePackage("Empty")
        try Data().write(to: empty.databaseURL)
        let emptyError = await caughtPhotoErrorAsync { _ = try await factory.openCatalog(in: empty, request: .writable, lease: emptyLease) }
        #expect(emptyError?.detail == .incompleteCatalog)

        let (garbage, garbageLease) = try workspace.makePackage("Garbage")
        try Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 11) }).write(to: garbage.databaseURL)
        let garbageBefore = try databaseHashes(garbage)
        let garbageError = await caughtPhotoErrorAsync { _ = try await factory.openCatalog(in: garbage, request: .writable, lease: garbageLease) }
        #expect(garbageError?.code == .integrityFailure, "SQLITE_NOTADB")
        #expect(try databaseHashes(garbage)["catalog.sqlite"] == garbageBefore["catalog.sqlite"])
    }

    @Test("A missing database file is sourceUnavailable")
    func missingDatabase() async throws {
        let workspace = try TestWorkspace("gate-missing")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage("Missing")
        let error = await caughtPhotoErrorAsync { _ = try await factory.openCatalog(in: paths, request: .writable, lease: lease) }
        #expect(error?.code == .sourceUnavailable)
        #expect(!FileManager.default.fileExists(atPath: paths.databaseURL.path(percentEncoded: false)), "open never creates a database")
    }
}
