import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// S19b migration v8 (dispatched as v9; renumbered at integration) behind the backup gate (S19 brief sections 2.1 and 2.3; S05b brief section 4).
/// A populated schema 7 catalog (an S07/S19a build's; schema 8 is reserved and unused) stays
/// read-only with its bytes unchanged until the verified-backup migration; the migrator on a
/// **copy** reaches schema 8 with every row intact and the generic Library undo list (v4) kept,
/// entry for entry, into the generic list; an injected failure leaves schema 7 intact. The golden
/// v8 schema of a new catalog is SchemaTests.
@Suite("S19b migration v8 and the backup gate", .serialized)
struct S19bMigrationTests {
    static let variantOne = try! VariantID(string: "50000000-0000-4000-8000-000000000001")
    static let tables = [
        "assets", "variants", "revisions", "history_events", "commands", "import_items", "asset_locations", "redo_entries", "snapshots", "batches",
        "batch_items", "library_undo_entries", "jobs",
    ]
    static let v8Tables = ["collections", "collection_members", "library_settings", "library_ops", "library_op_items", "removed_variants", "folder_ops", "catalog_folders"]

    @Test("A v7 catalog is refused writable (migrationRequiresBackup) with its bytes unchanged; read-only shows its grid, marks and batch lists")
    func v7RefusedWritable() async throws {
        let workspace = try TestWorkspace("s19b-v7-gate")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage("V7 Populated")
        try loadFixture("v7-populated.sql", into: paths)
        let before = try databaseHashes(paths)
        let factory = GRDBCatalogStoreFactory()
        let error = await caughtPhotoErrorAsync { _ = try await factory.openCatalog(in: paths, request: .writable, lease: lease) }
        #expect(error?.code == .unsupportedOperation)
        #expect(error?.detail == .migrationRequiresBackup)
        #expect(try databaseHashes(paths)["catalog.sqlite"] == before["catalog.sqlite"], "refused catalog bytes unchanged")

        let store = try #require(try await factory.openCatalog(in: paths, request: .readOnly(.migrationPending), lease: nil) as? GRDBCatalogStore)
        #expect(store.summary.schemaVersion.rawValue == 7)
        #expect(store.librarySupport == .supported && store.collectionStore == nil && store.folderStore == nil)
        #expect(try await store.variantIDsInDisplayOrder().count == 3)
        // A command of this build is refused on the read-only session.
        let chunk = try S19b.chunks(LibraryOpKind.catalogRemove, variants: [Self.variantOne])[0]
        let refused = await caughtPhotoErrorAsync { _ = try await store.commitLibraryOpChunk(chunk) }
        #expect(refused?.detail == .readOnlyCatalog)
        try await store.close()
        #expect(try databaseHashes(paths)["catalog.sqlite"] == before["catalog.sqlite"])
    }

    @Test("The migrator runs v7 → v8 on a copy: rows intact, the generic Library list entries untouched, schema equals the golden, verifier passes, the lists still work")
    func migrateCopy() async throws {
        let workspace = try TestWorkspace("s19b-v7-migrate")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage("Copy")
        try loadFixture("v7-populated.sql", into: paths)
        let queue = try DatabaseQueue(path: paths.databaseURL.path(percentEncoded: false))
        let tables = Self.tables
        let v8Tables = Self.v8Tables
        let rowsBefore = try await queue.read { db in try tables.map { try Int.fetchOne(db, sql: "SELECT count(*) FROM \($0)") ?? -1 } }
        let listBefore = try await queue.read { db in
            // Rehearsal: v4 already made the list generic (entry_kind, entry_id), so v8 does not rebuild it.
            try Row.fetchAll(db, sql: "SELECT stack, position, entry_kind, entry_id FROM library_undo_entries ORDER BY stack, position")
                .map { "\($0["stack"] as String):\($0["position"] as Int64):\(($0["entry_id"] as Data).map { String(format: "%02x", $0) }.joined()):\($0["entry_kind"] as String)" }
        }
        #expect(listBefore.count == 2, "one batch on each list")
        try CatalogSchema.production.makeMigrator(bootstrap: nil).migrate(queue)
        let after = try await queue.read { db -> ([Int], [String], [String], String, [Int64], [Int], Int) in
            let rows = try tables.map { try Int.fetchOne(db, sql: "SELECT count(*) FROM \($0)") ?? -1 }
            let list = try Row.fetchAll(db, sql: "SELECT stack, position, entry_kind, entry_id FROM library_undo_entries ORDER BY stack, position")
                .map { "\($0["stack"] as String):\($0["position"] as Int64):\(($0["entry_id"] as Data).map { String(format: "%02x", $0) }.joined()):\($0["entry_kind"] as String)" }
            let applied = try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier")
            let versions = try Row.fetchOne(db, sql: "SELECT schema_version, min_reader, min_writer FROM catalog_info").map {
                [$0[0] as Int64, $0[1] as Int64, $0[2] as Int64]
            } ?? []
            let empty = try v8Tables.map { try Int.fetchOne(db, sql: "SELECT count(*) FROM \($0)") ?? -1 }
            let foreignKeys = try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").count
            return (rows, list, applied, try SchemaSnapshot.render(db), versions, empty, foreignKeys)
        }
        try queue.close()
        #expect(after.0 == rowsBefore, "every v7 row is intact")
        #expect(after.1 == listBefore && listBefore.allSatisfy { $0.hasSuffix(":batch") }, "both list entries intact with their stack and position")
        #expect(after.2 == CatalogSchema.currentIdentifiers && after.4 == CatalogSchema.currentVersions, "contiguous versions (S19b's v9 renumbered v8 at integration)")
        let golden = try String(contentsOf: fixturesFolder.appending(path: "schema-v\(CatalogSchema.supportedWriterLevel).sql"), encoding: .utf8)
        #expect(after.3 == golden, "the migrated schema equals the current golden schema")
        #expect(after.5.allSatisfy { $0 == 0 } && after.6 == 0, "no collection, op, tombstone or journal row; foreign keys hold")
        try JSONSerialization.data(withJSONObject: ["catalogID": "00112233-4455-6677-8899-aabbccddeeff", "format": "app.truongroom.catalog", "layoutVersion": 1])
            .write(to: paths.manifestURL)
        let verification = try S05.verify(paths, extra: ["--schema-version", String(CatalogSchema.supportedWriterLevel)])
        #expect(verification.passed, "verifier: \(verification.failed) \(verification.output.prefix(800))")

        // The migrated copy opens writable, and the copied entries are
        // live list entries: the redo of the undone label batch, then a collection on top.
        let store = try #require(try await GRDBCatalogStoreFactory().openCatalog(in: paths, request: .writable, lease: lease) as? GRDBCatalogStore)
        #expect(store.summary.schemaVersion.rawValue == CatalogSchema.supportedWriterLevel && store.collectionStore != nil)
        let tops = try await store.libraryUndoTops()
        guard case .batch(let undoTop)? = tops.undo, case .batch(let redoTop)? = tops.redo else {
            Issue.record("both tops are batches: \(tops)")
            return
        }
        #expect(undoTop.batchID != redoTop.batchID && redoTop.label == "Label Red (1 Photo)")
        let redo = try await store.commitBatchMoveChunk(try await S05a.moveChunk(store, .redo))
        #expect(redo.result.items.map(\.status) == [.reapplied])
        #expect(try await S05a.metadata(store, Self.variantOne).colorLabel == .red)
        #expect(try await S19b.lists(store) == ["undo:batch", "undo:batch"])
        let collection = try await S19b.create(store, .manual, "After Migration", variants: [Self.variantOne])
        #expect(try await store.collectionMembers(collection) == [Self.variantOne])
        #expect(try await S19b.lists(store) == ["undo:batch", "undo:batch", "undo:op"])
        #expect(try await S19b.move(store, undo: true).first?.result.outcome == .reverted)
        try await store.close()
        let again = try S05.verify(paths, extra: ["--schema-version", String(CatalogSchema.supportedWriterLevel)])
        #expect(again.passed, "verifier after commands: \(again.failed) \(again.output.prefix(800))")
    }

    @Test("A v8 step that fails leaves the v7 catalog intact (schema 7, the list untouched, no v8 table)")
    func failedMigrationLeavesV7() async throws {
        let workspace = try TestWorkspace("s19b-v7-fail")
        defer { workspace.remove() }
        let (paths, _) = try workspace.makePackage("Fail")
        try loadFixture("v7-populated.sql", into: paths)
        let queue = try DatabaseQueue(path: paths.databaseURL.path(percentEncoded: false))
        struct InjectedFailure: Error {}
        let failing = CatalogSchema(migrations: [
            CatalogSchema.v1Migration(), CatalogSchema.v2Migration(), CatalogSchema.v3Migration(), CatalogSchema.v4Migration(),
            CatalogSchema.v5Migration(), CatalogSchema.v6Migration(), CatalogSchema.v7Migration(),
            CatalogSchema.v8Migration(failureInjection: { _ in throw InjectedFailure() }),
        ])
        let v8Tables = Self.v8Tables
        let before = try await queue.read { db in try SchemaSnapshot.render(db) }
        #expect(throws: (any Error).self) { try failing.makeMigrator(bootstrap: nil).migrate(queue) }
        let state = try await queue.read { db -> (Int64, [String], Int, [String], Int, String) in
            let schema = try Int64.fetchOne(db, sql: "SELECT schema_version FROM catalog_info") ?? -1
            let applied = try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier")
            let names = v8Tables.map { "'\($0)'" }.joined(separator: ", ")
            let created = try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master WHERE name IN (\(names), 'library_undo_entries_v9')") ?? -1
            let columns = try Row.fetchAll(db, sql: "PRAGMA table_info(library_undo_entries)").map { $0["name"] as String }
            let entries = try Int.fetchOne(db, sql: "SELECT count(*) FROM library_undo_entries") ?? -1
            return (schema, applied, created, columns, entries, try SchemaSnapshot.render(db))
        }
        try queue.close()
        #expect(state.0 == 7 && state.1 == ["v1", "v2", "v3", "v4", "v5", "v6", "v7"] && state.2 == 0)
        #expect(state.3 == ["stack", "position", "entry_kind", "entry_id"] && state.4 == 2, "the generic list and its rows are untouched")
        #expect(state.5 == before, "the schema is exactly what it was")
    }

    @Test("Versions are contiguous: a catalog with v1…vN applied is this build's; one that also claims a later version is not")
    func reservedVersion() async throws {
        let c = try await S05.catalog("s19b-reserved", photos: 1)
        defer { c.workspace.remove() }
        let applied = try await c.store.pool.read { db in try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier") }
        #expect(applied == CatalogSchema.currentIdentifiers)
        #expect(c.store.summary.schemaVersion.rawValue == CurrentSchema.version && CatalogSchema.supportedWriterLevel == Int64(CurrentSchema.version))
        try await c.store.close()
        // An applied migration this build does not know (a later build's next version) is never opened writable.
        let queue = try DatabaseQueue(path: c.paths.databaseURL.path(percentEncoded: false))
        let later = "v\(CurrentSchema.version + 1)"
        try await queue.write { db in try db.execute(sql: "INSERT INTO grdb_migrations VALUES(?)", arguments: [later]) }
        try queue.close()
        let error = await caughtPhotoErrorAsync { _ = try await GRDBCatalogStoreFactory().openCatalog(in: c.paths, request: .writable, lease: c.lease) }
        #expect(error != nil, "an unknown applied migration is refused, never run past")
    }
}
