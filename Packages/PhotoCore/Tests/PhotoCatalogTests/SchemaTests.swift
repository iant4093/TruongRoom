import Foundation
import GRDB
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoCatalog

/// C1 (brief section 6): bootstrap from an empty package, the frozen golden schema and
/// migration atomicity.
@Suite("Schema bootstrap and golden schema", .serialized)
struct SchemaTests {
    @Test("Empty package → the current schema (v1…current, contiguous) equal to the golden file, grdb_migrations = every version, one catalog_info row")
    func bootstrapMatchesGolden() async throws {
        let workspace = try TestWorkspace("schema")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        let id = try CatalogID(string: "01020304-0506-0708-090a-0b0c0d0e0f10")
        let store = try await createCatalog(in: paths, lease: lease, id: id)
        #expect(store.summary.catalogID == id)
        #expect(store.summary.schemaVersion.rawValue == CurrentSchema.version)
        #expect(store.summary.committedSequence.rawValue == 0)
        #expect(store.summary.mode == .writable)
        #expect(store.summary.displayName == "Test Catalog")

        let rendered = try await store.pool.read { db in try SchemaSnapshot.render(db) }
        let golden = try String(contentsOf: fixturesFolder.appending(path: CurrentSchema.goldenName), encoding: .utf8)
        #expect(rendered == golden, "schema drifted from Tests/Fixtures/catalog/\(CurrentSchema.goldenName)")

        let facts = try await store.pool.read { db -> ([String], Int, Int64) in
            let migrations = try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier")
            let rows = try Int.fetchOne(db, sql: "SELECT count(*) FROM catalog_info") ?? -1
            let appID = try Int64.fetchOne(db, sql: "PRAGMA application_id") ?? 0
            return (migrations, rows, appID)
        }
        #expect(facts.0 == CurrentSchema.identifiers)
        #expect(facts.1 == 1)
        #expect(facts.2 == 0x5452_4354)
        try await store.close()

        // Independent reader: python sqlite3 sees the same 16 network-order bytes.
        let independent = try independentQuery(
            paths.databaseURL, "SELECT catalog_id, schema_version, min_reader, min_writer FROM catalog_info"
        )
        #expect(independent.error == nil)
        #expect(independent.rows == [["0102030405060708090a0b0c0d0e0f10", String(CurrentSchema.version), "1", String(CurrentSchema.version)]])
    }

    @Test("A migration that throws midway leaves no schema, no catalog_info, no applied migration")
    func failedMigrationIsAtomic() async throws {
        let workspace = try TestWorkspace("schema-fail")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        struct InjectedFailure: Error {}
        let failing = CatalogSchema(migrations: [CatalogSchema.v1Migration(failureInjection: { _ in throw InjectedFailure() })])
        let factory = GRDBCatalogStoreFactory(schema: failing)
        let error = await caughtPhotoErrorAsync { _ = try await factory.createCatalog(in: paths, catalogID: CatalogID(), lease: lease) }
        // A non-SQLite failure inside the migration maps to databaseFailure (not retryable).
        #expect(error?.code == .databaseFailure)
        #expect(error?.retryability == .permanent)

        let queue = try DatabaseQueue(path: paths.databaseURL.path(percentEncoded: false))
        defer { try? queue.close() }
        let state = try await queue.read { db -> ([String], Int, Int64) in
            let tables = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name")
            let applied = try Int.fetchOne(db, sql: "SELECT count(*) FROM grdb_migrations") ?? -1
            let appID = try Int64.fetchOne(db, sql: "PRAGMA application_id") ?? -1
            return (tables, applied, appID)
        }
        // GRDB creates its bookkeeping table outside the migration transaction.
        #expect(state.0 == ["grdb_migrations"])
        #expect(state.1 == 0)
        #expect(state.2 == 0, "application_id rolled back with the transaction")

        // Opening that package is refused as incomplete, never "created" by the open path.
        let reopen = await caughtPhotoErrorAsync {
            _ = try await GRDBCatalogStoreFactory().openCatalog(in: paths, request: .writable, lease: lease)
        }
        #expect(reopen?.code == .unsupportedFormat)
        #expect(reopen?.detail == .incompleteCatalog)
    }

    @Test("createCatalog refuses a package that already has a database")
    func createRefusesExistingDatabase() async throws {
        let workspace = try TestWorkspace("schema-exists")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        try Data("existing".utf8).write(to: paths.databaseURL)
        let error = await caughtPhotoErrorAsync { _ = try await createCatalog(in: paths, lease: lease) }
        #expect(error?.detail == .targetExists)
        #expect(try String(contentsOf: paths.databaseURL, encoding: .utf8) == "existing")
    }

    @Test("Writable create/open require the package's held writer lease")
    func leaseRequired() async throws {
        let workspace = try TestWorkspace("schema-lease")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        lease.release()
        let error = await caughtPhotoErrorAsync { _ = try await createCatalog(in: paths, lease: lease) }
        #expect(error?.code == .invalidInput)
        #expect(!FileManager.default.fileExists(atPath: paths.databaseURL.path(percentEncoded: false)))
    }

    @Test("A clean close checkpoints the WAL: no -wal content remains and an immutable read of catalog.sqlite verifies")
    func cleanCloseCheckpointsWAL() async throws {
        let workspace = try TestWorkspace("schema-checkpoint")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        let id = CatalogID()
        let store = try await createCatalog(in: paths, lease: lease, id: id)
        _ = try await store.write("allocate") { db in try CatalogSequencing.allocateCommandSequence(db) }
        try await store.close()
        let wal = paths.databaseURL.path(percentEncoded: false) + "-wal"
        let walSize = (try? FileManager.default.attributesOfItem(atPath: wal)[.size] as? NSNumber)?.int64Value ?? 0
        #expect(walSize == 0, "-wal after clean close: \(walSize) bytes")
        let dbSize = (try FileManager.default.attributesOfItem(atPath: paths.databaseURL.path(percentEncoded: false))[.size] as? NSNumber)?.int64Value ?? 0
        #expect(dbSize > 4096, "catalog.sqlite holds the schema: \(dbSize) bytes")

        // Independent verifier on the database file alone (immutable=1: the WAL is not read).
        try JSONSerialization.data(withJSONObject: ["catalogID": id.description, "format": "app.truongroom.catalog", "layoutVersion": 1])
            .write(to: paths.manifestURL)
        let verifier = repositoryRoot.appending(path: "Tests/IndependentVerifier/verify_catalog.py").path(percentEncoded: false)
        let result = try runProcess("/usr/bin/python3", [verifier, "--package", paths.packageURL.path(percentEncoded: false), "--lock", "skip", "--immutable"])
        let report = try JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any]
        #expect(report?["result"] as? String == "PASS", "verifier: \(result.output.prefix(400))")
        #expect((report?["facts"] as? [String: Any])?["openMode"] as? String == "ro+immutable")
        #expect((report?["facts"] as? [String: Any])?["committedSequence"] as? Int == 1)
    }
}
