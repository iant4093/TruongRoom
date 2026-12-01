import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// T4 (S05a brief section 5.1): migration v4 behind the backup gate. A populated v3 catalog
/// stays read-only until S05b (C5a-10) with its bytes unchanged, and still shows its grid,
/// Develop source and history (unmarked); the migrator on a **copy** reaches schema 4 with every
/// row intact and every existing revision unmarked; an injected failure leaves v3 intact. The
/// golden v4 schema is SchemaTests; the future fixture (schema 999) is VersionGateTests.
@Suite("S05a migration v4 and the backup gate", .serialized)
struct S05aMigrationTests {
    static let variantOne = try! VariantID(string: "50000000-0000-4000-8000-000000000001")
    static let variantTwo = try! VariantID(string: "50000000-0000-4000-8000-000000000002")

    @Test("T4: a v3 catalog is refused writable (migrationRequiresBackup) with its bytes unchanged; read-only shows it unmarked")
    func v3RefusedWritable() async throws {
        let workspace = try TestWorkspace("s05a-v3-gate")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage("V3 Populated")
        try loadFixture("v3-populated.sql", into: paths)
        let before = try databaseHashes(paths)
        let factory = GRDBCatalogStoreFactory()
        let error = await caughtPhotoErrorAsync { _ = try await factory.openCatalog(in: paths, request: .writable, lease: lease) }
        #expect(error?.code == .unsupportedOperation)
        #expect(error?.detail == .migrationRequiresBackup)
        #expect(try databaseHashes(paths)["catalog.sqlite"] == before["catalog.sqlite"], "refused catalog bytes unchanged")

        let store = try #require(try await factory.openCatalog(in: paths, request: .readOnly(.migrationPending), lease: nil) as? GRDBCatalogStore)
        #expect(store.summary.schemaVersion.rawValue == 3)
        #expect(store.librarySupport == .supported && store.batchStore == nil, "no v4 tables: no flags or ratings")
        let ids = try await store.variantIDsInDisplayOrder()
        #expect(ids.count == 3)
        let descriptors = try await store.variantDescriptors(for: ids)
        #expect(descriptors.count == 3 && descriptors.allSatisfy { $0.metadata == .unmarked })
        let develop = try #require(try await store.developSource(for: Self.variantOne))
        #expect(develop.metadata == .unmarked && develop.recipe?.exposure.hundredths == 37)
        let history = try await store.historyState(for: Self.variantTwo)
        #expect(history.headMetadata == .unmarked && history.redo != nil, "the undone edit's redo entry is read")
        #expect(await caughtPhotoErrorAsync { _ = try await store.commitRevision(RevisionCommit(
            commandID: CommandID(), kind: EditCommandKind.exposure, intent: Data("{}".utf8), variantID: Self.variantOne,
            baseRevisionID: develop.headRevisionID, expectedGeneration: develop.generation, newRevisionID: RevisionID(),
            historyEventID: HistoryEventID(), action: .edit, label: "Exposure", recipe: develop.headRecipe, recipeHash: develop.headRecipeHash
        )) }?.detail == .readOnlyCatalog)
        try await store.close()
        #expect(try databaseHashes(paths)["catalog.sqlite"] == before["catalog.sqlite"])
    }

    @Test("T4: the migrator runs v3 → v4 (→ the current schema) on a copy; rows intact and unmarked; schema equals the current golden; verifier passes")
    func migrateCopy() async throws {
        let workspace = try TestWorkspace("s05a-v3-migrate")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage("Copy")
        try loadFixture("v3-populated.sql", into: paths)
        let tables = ["assets", "variants", "revisions", "history_events", "commands", "import_items", "asset_locations", "redo_entries", "snapshots"]
        let queue = try DatabaseQueue(path: paths.databaseURL.path(percentEncoded: false))
        let rowsBefore = try await queue.read { db in try tables.map { try Int.fetchOne(db, sql: "SELECT count(*) FROM \($0)") ?? -1 } }
        let headsSQL = "SELECT hex(variant_id) || ':' || hex(head_revision) || ':' || generation FROM variants ORDER BY variant_id"
        let headsBefore = try await queue.read { db in try String.fetchAll(db, sql: headsSQL) }
        try CatalogSchema.production.makeMigrator(bootstrap: nil).migrate(queue)
        let after = try await queue.read { db -> ([Int], [String], Int, [String], String, [Int64]) in
            let rows = try tables.map { try Int.fetchOne(db, sql: "SELECT count(*) FROM \($0)") ?? -1 }
            let heads = try String.fetchAll(db, sql: headsSQL)
            let marked = try Int.fetchOne(db, sql: "SELECT count(*) FROM revisions WHERE pick <> 0 OR rating <> 0 OR color_label <> 'none'") ?? -1
            let applied = try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier")
            let versions = try Row.fetchOne(db, sql: "SELECT schema_version, min_reader, min_writer FROM catalog_info").map {
                [$0[0] as Int64, $0[1] as Int64, $0[2] as Int64]
            } ?? []
            return (rows, heads, marked, applied, try SchemaSnapshot.render(db), versions)
        }
        try queue.close()
        #expect(after.0 == rowsBefore, "every v3 row is intact")
        #expect(after.1 == headsBefore, "heads and generations unchanged")
        #expect(after.2 == 0, "every existing revision is unmarked")
        #expect(after.3 == CurrentSchema.identifiers && after.5 == CurrentSchema.versionRecord)
        let golden = try String(contentsOf: fixturesFolder.appending(path: CurrentSchema.goldenName), encoding: .utf8)
        #expect(after.4 == golden, "the migrated schema equals the golden v7 schema")
        try JSONSerialization.data(withJSONObject: ["catalogID": "00112233-4455-6677-8899-aabbccddeeff", "format": "app.truongroom.catalog", "layoutVersion": 1])
            .write(to: paths.manifestURL)
        let verification = try S05.verify(paths, extra: CurrentSchema.verifierArguments)
        #expect(verification.passed, "verifier: \(verification.failed) \(verification.output.prefix(800))")

        // The migrated copy opens writable and takes a rating on the edited photo.
        let store = try #require(try await GRDBCatalogStoreFactory().openCatalog(in: paths, request: .writable, lease: lease) as? GRDBCatalogStore)
        let ack = try await store.commitMetadataChunk(try await S05a.setChunk(store, .rating(try Rating(4)), [Self.variantOne]))
        #expect(ack.result.items.first?.status == .applied)
        #expect(try await store.developSource(for: Self.variantOne)?.recipe?.exposure.hundredths == 37, "the edit's recipe was copied")
        try await store.close()
        let again = try S05.verify(paths, extra: CurrentSchema.verifierArguments)
        #expect(again.passed, "verifier after a rating: \(again.failed) \(again.output.prefix(800))")
    }

    @Test("T4: a v4 step that fails leaves the v3 catalog intact (schema 3, no batch tables, no metadata columns)")
    func failedMigrationLeavesV3() async throws {
        let workspace = try TestWorkspace("s05a-v3-fail")
        defer { workspace.remove() }
        let (paths, _) = try workspace.makePackage("Fail")
        try loadFixture("v3-populated.sql", into: paths)
        let before = try databaseHashes(paths)
        let queue = try DatabaseQueue(path: paths.databaseURL.path(percentEncoded: false))
        struct InjectedFailure: Error {}
        let failing = CatalogSchema(migrations: [
            CatalogSchema.v1Migration(), CatalogSchema.v2Migration(), CatalogSchema.v3Migration(),
            CatalogSchema.v4Migration(failureInjection: { _ in throw InjectedFailure() }),
        ])
        #expect(throws: (any Error).self) { try failing.makeMigrator(bootstrap: nil).migrate(queue) }
        let state = try await queue.read { db -> (Int64, [String], Int, [String]) in
            let schema = try Int64.fetchOne(db, sql: "SELECT schema_version FROM catalog_info") ?? -1
            let applied = try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier")
            let v4Tables = try Int.fetchOne(
                db, sql: "SELECT count(*) FROM sqlite_master WHERE name IN ('batches', 'batch_items', 'library_undo_entries')"
            ) ?? -1
            let columns = try Row.fetchAll(db, sql: "PRAGMA table_info(revisions)").map { $0["name"] as String }
            return (schema, applied, v4Tables, columns)
        }
        try queue.close()
        #expect(state.0 == 3 && state.1 == ["v1", "v2", "v3"] && state.2 == 0)
        #expect(!state.3.contains("pick") && !state.3.contains("rating") && !state.3.contains("color_label"), "ALTER TABLE rolled back")
        _ = before
    }
}
