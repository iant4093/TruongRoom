import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// T6/T7 (S05 brief section 3.3): a populated v2 catalog stays read-only until the backup
/// slice (C-8); the v3 migrator on a **copy** reaches schema 3 with every row intact, and an
/// injected failure leaves v2 intact. T5 (golden v3) is SchemaTests; T8 (future-schema.sql)
/// is VersionGateTests.
@Suite("S05 migration v3 and the backup gate", .serialized)
struct S05MigrationTests {
    @Test("A new catalog is schema 8 (S19b) and offers every store: import, library, develop, edits, batches, backups, exports, collections and folders")
    func newCatalogOffersEveryStore() async throws {
        let workspace = try TestWorkspace("s05-new-catalog-stores")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        let store = try await createCatalog(in: paths, lease: lease)
        #expect(store.summary.schemaVersion.rawValue == CurrentSchema.version)
        #expect(store.importStore != nil, "imports must work on the current schema")
        #expect(store.libraryQuery != nil && store.developQuery != nil && store.editStore != nil && store.batchStore != nil)
        #expect(store.backupStore != nil)
        #expect(store.exportStore != nil)
        #expect(store.collectionStore != nil && store.folderStore != nil)
        try await store.close()
    }

    @Test("T7: a v2 catalog is refused writable (migrationRequiresBackup) with its bytes unchanged; read-only shows its grid")
    func v2RefusedWritable() async throws {
        let workspace = try TestWorkspace("s05-v2-gate")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage("V2 Populated")
        try loadFixture("v2-populated.sql", into: paths)
        let before = try databaseHashes(paths)
        let factory = GRDBCatalogStoreFactory()
        let error = await caughtPhotoErrorAsync { _ = try await factory.openCatalog(in: paths, request: .writable, lease: lease) }
        #expect(error?.code == .unsupportedOperation)
        #expect(error?.detail == .migrationRequiresBackup)
        #expect(try databaseHashes(paths)["catalog.sqlite"] == before["catalog.sqlite"], "refused catalog bytes unchanged")

        let store = try #require(try await factory.openCatalog(in: paths, request: .readOnly(.migrationPending), lease: nil) as? GRDBCatalogStore)
        #expect(store.summary.schemaVersion.rawValue == 2)
        #expect(store.librarySupport == .supported, "a read-only v2 catalog still shows its grid")
        #expect(store.editStore == nil, "no v3 tables: no history, no edits")
        #expect(try await store.variantIDsInDisplayOrder().count == 3)
        try await store.close()
        #expect(try databaseHashes(paths)["catalog.sqlite"] == before["catalog.sqlite"])
    }

    @Test("T6: the migrator runs v2 → v3 → v4 → v5 on a copy, each in one transaction; rows intact; schema equals the golden v5 (S05b)")
    func migrateCopy() async throws {
        let workspace = try TestWorkspace("s05-v2-migrate")
        defer { workspace.remove() }
        let (paths, _) = try workspace.makePackage("Copy")
        try loadFixture("v2-populated.sql", into: paths)
        let queue = try DatabaseQueue(path: paths.databaseURL.path(percentEncoded: false))
        let rowsBefore = try await queue.read { db in
            try ["assets", "variants", "revisions", "history_events", "commands", "import_items", "asset_locations"].map {
                try Int.fetchOne(db, sql: "SELECT count(*) FROM \($0)") ?? -1
            }
        }
        try CatalogSchema.production.makeMigrator(bootstrap: nil).migrate(queue)
        let after = try await queue.read { db -> ([Int], Int64, Int64, [String], String) in
            let rows = try ["assets", "variants", "revisions", "history_events", "commands", "import_items", "asset_locations"].map {
                try Int.fetchOne(db, sql: "SELECT count(*) FROM \($0)") ?? -1
            }
            let schema = try Int64.fetchOne(db, sql: "SELECT schema_version FROM catalog_info") ?? -1
            let writer = try Int64.fetchOne(db, sql: "SELECT min_writer FROM catalog_info") ?? -1
            let applied = try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier")
            return (rows, schema, writer, applied, try SchemaSnapshot.render(db))
        }
        try queue.close()
        #expect(after.0 == rowsBefore, "every v2 row is intact")
        #expect(after.1 == Int64(CurrentSchema.version) && after.2 == Int64(CurrentSchema.version))
        #expect(after.3 == CurrentSchema.identifiers)
        let golden = try String(contentsOf: fixturesFolder.appending(path: CurrentSchema.goldenName), encoding: .utf8)
        #expect(after.4 == golden, "the migrated schema equals the golden v7 schema")
        // The migrated copy opens writable and the verifier accepts it.
        try JSONSerialization.data(withJSONObject: ["catalogID": "00112233-4455-6677-8899-aabbccddeeff", "format": "app.truongroom.catalog", "layoutVersion": 1])
            .write(to: paths.manifestURL)
        let verification = try S05.verify(paths, extra: CurrentSchema.verifierArguments)
        #expect(verification.passed, "verifier: \(verification.failed) \(verification.output.prefix(800))")
    }

    @Test("T6: a v3 step that fails leaves the v2 catalog intact (schema 2, no v3 tables)")
    func failedMigrationLeavesV2() async throws {
        let workspace = try TestWorkspace("s05-v2-fail")
        defer { workspace.remove() }
        let (paths, _) = try workspace.makePackage("Fail")
        try loadFixture("v2-populated.sql", into: paths)
        let queue = try DatabaseQueue(path: paths.databaseURL.path(percentEncoded: false))
        struct InjectedFailure: Error {}
        let failing = CatalogSchema(migrations: [
            CatalogSchema.v1Migration(), CatalogSchema.v2Migration(),
            CatalogSchema.v3Migration(failureInjection: { _ in throw InjectedFailure() }),
        ])
        #expect(throws: (any Error).self) { try failing.makeMigrator(bootstrap: nil).migrate(queue) }
        let state = try await queue.read { db -> (Int64, [String], Int) in
            let schema = try Int64.fetchOne(db, sql: "SELECT schema_version FROM catalog_info") ?? -1
            let applied = try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier")
            let v3Tables = try Int.fetchOne(
                db, sql: "SELECT count(*) FROM sqlite_master WHERE name IN ('redo_entries', 'snapshots', 'recovery_checkpoints')"
            ) ?? -1
            return (schema, applied, v3Tables)
        }
        try queue.close()
        #expect(state.0 == 2 && state.1 == ["v1", "v2"] && state.2 == 0)
    }
}
