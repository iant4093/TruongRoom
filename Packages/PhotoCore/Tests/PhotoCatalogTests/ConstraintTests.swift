import Foundation
import GRDB
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoCatalog

/// Fixed IDs for the constraint scenarios.
struct CoreRows {
    let asset = AssetID()
    let variantA = VariantID()
    let variantB = VariantID()
    let command1 = CommandID()
    let command2 = CommandID()
    let revisionA1 = RevisionID()
    let revisionB1 = RevisionID()
    static let recipe = Data("{}".utf8)
    static let recipeHash = Data(repeating: 0xab, count: 32)

    func insertAsset(_ db: Database) throws {
        try db.execute(
            sql: "INSERT INTO assets(asset_id, source_hash, byte_length, width, height, orientation, capture_time, metadata) VALUES(?, NULL, 10, 6960, 4640, 1, NULL, ?)",
            arguments: [StoredValues.blob(asset), Data("{}".utf8)]
        )
    }

    func insertCommand(_ db: Database, _ id: CommandID, sequence: Int64) throws {
        try db.execute(
            sql: "INSERT INTO commands(command_id, sequence, kind, intent, result) VALUES(?, ?, 'test', X'00', X'00')",
            arguments: [StoredValues.blob(id), sequence]
        )
    }

    /// S20c (schema 11): `variants_label` makes labels unique per asset, so each variant gets its
    /// own label; otherwise a second variant of the asset would fail on that index before the
    /// foreign-key rule a test aims at.
    func insertVariant(_ db: Database, _ variant: VariantID, head: RevisionID) throws {
        try db.execute(
            sql: "INSERT INTO variants(variant_id, asset_id, head_revision, generation, label) VALUES(?, ?, ?, 0, ?)",
            arguments: [StoredValues.blob(variant), StoredValues.blob(asset), StoredValues.blob(head), variant == variantA ? "Original" : variant.description]
        )
    }

    func insertRevision(
        _ db: Database, _ revision: RevisionID, variant: VariantID, parent: RevisionID?, command: CommandID,
        sequence: Int64, recipe: Data = CoreRows.recipe
    ) throws {
        try db.execute(
            sql: "INSERT INTO revisions(revision_id, variant_id, parent_revision, command_id, sequence, graph_version, recipe_version, recipe, recipe_hash) VALUES(?, ?, ?, ?, ?, 1, 1, ?, ?)",
            arguments: [
                StoredValues.blob(revision), StoredValues.blob(variant), parent.map { StoredValues.blob($0) } ?? .null,
                StoredValues.blob(command), sequence, recipe, CoreRows.recipeHash,
            ]
        )
    }

    /// Asset + command 1 + variant A (head A1) + revision A1, in one transaction: the
    /// variant/head cycle commits only because the FKs are deferred.
    func bootstrap(_ db: Database) throws {
        try insertAsset(db)
        try insertCommand(db, command1, sequence: 1)
        try insertVariant(db, variantA, head: revisionA1)
        try insertRevision(db, revisionA1, variant: variantA, parent: nil, command: command1, sequence: 1)
    }
}

/// C3 (brief section 6): EXP-004's eight assertions ported to GRDB on a file-backed WAL
/// catalog, plus the S02 additions.
@Suite("Core DDL constraints (FK, generation, CHECK, triggers)", .serialized)
struct ConstraintTests {
    private func expectConstraint(
        _ error: (any Error)?, _ extended: ResultCode? = nil, message: String? = nil,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        guard let databaseError = error as? DatabaseError else {
            Issue.record("expected a DatabaseError, got \(String(describing: error))", sourceLocation: sourceLocation)
            return
        }
        #expect(databaseError.resultCode == .SQLITE_CONSTRAINT, sourceLocation: sourceLocation)
        if let extended {
            #expect(databaseError.extendedResultCode == extended, "\(databaseError)", sourceLocation: sourceLocation)
        }
        if let message {
            #expect(databaseError.message?.contains(message) == true, "\(databaseError)", sourceLocation: sourceLocation)
        }
    }

    private func attempt(_ store: GRDBCatalogStore, _ body: @escaping @Sendable (Database) throws -> Void) async -> (any Error)? {
        do {
            try await store.pool.write { db in try body(db) }
            return nil
        } catch {
            return error
        }
    }

    private func withStore(_ name: String, _ body: (GRDBCatalogStore, CoreRows) async throws -> Void) async throws {
        let workspace = try TestWorkspace(name)
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        let store = try await createCatalog(in: paths, lease: lease)
        let rows = CoreRows()
        try await body(store, rows)
        try await store.close()
        let check = try await verifyIntegrity(paths)
        #expect(check == ["ok"])
    }

    private func verifyIntegrity(_ paths: CatalogPackagePaths) async throws -> [String] {
        let queue = try DatabaseQueue(path: paths.databaseURL.path(percentEncoded: false))
        defer { try? queue.close() }
        return try await queue.read { db in
            let fk = try Row.fetchAll(db, sql: "PRAGMA foreign_key_check")
            return fk.isEmpty ? try String.fetchAll(db, sql: "PRAGMA integrity_check") : ["foreign key violations: \(fk.count)"]
        }
    }

    @Test("1. Deferred variant/head bootstrap commits in one transaction")
    func deferredBootstrapCommits() async throws {
        try await withStore("ddl-1") { store, rows in
            #expect(await attempt(store) { db in try rows.bootstrap(db) } == nil)
            let count = try await store.pool.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM variants") }
            #expect(count == 1)
        }
    }

    @Test("2. A head revision belonging to another variant is rejected at commit")
    func crossVariantHead() async throws {
        try await withStore("ddl-2") { store, rows in
            _ = await attempt(store) { db in try rows.bootstrap(db) }
            let error = await attempt(store) { db in
                try rows.insertCommand(db, rows.command2, sequence: 2)
                try rows.insertVariant(db, rows.variantB, head: rows.revisionA1) // A1 belongs to variant A
            }
            expectConstraint(error, .SQLITE_CONSTRAINT_FOREIGNKEY)
        }
    }

    @Test("3. A missing head revision is rejected at commit")
    func missingHead() async throws {
        try await withStore("ddl-3") { store, rows in
            _ = await attempt(store) { db in try rows.bootstrap(db) }
            let error = await attempt(store) { db in try rows.insertVariant(db, rows.variantB, head: RevisionID()) }
            expectConstraint(error, .SQLITE_CONSTRAINT_FOREIGNKEY)
        }
    }

    @Test("4. Revisions are immutable (UPDATE rejected by trigger)")
    func revisionImmutable() async throws {
        try await withStore("ddl-4") { store, rows in
            _ = await attempt(store) { db in try rows.bootstrap(db) }
            let error = await attempt(store) { db in
                try db.execute(sql: "UPDATE revisions SET recipe = X'7B7D7B7D'")
            }
            expectConstraint(error, .SQLITE_CONSTRAINT_TRIGGER, message: "immutable revision")
        }
    }

    @Test("5. Commands are immutable (UPDATE rejected by trigger)")
    func commandImmutable() async throws {
        try await withStore("ddl-5") { store, rows in
            _ = await attempt(store) { db in try rows.bootstrap(db) }
            let error = await attempt(store) { db in try db.execute(sql: "UPDATE commands SET kind = 'changed'") }
            expectConstraint(error, .SQLITE_CONSTRAINT_TRIGGER, message: "immutable command")
        }
    }

    @Test("6. Duplicate command ID or sequence is rejected")
    func duplicateCommand() async throws {
        try await withStore("ddl-6") { store, rows in
            _ = await attempt(store) { db in try rows.bootstrap(db) }
            expectConstraint(await attempt(store) { db in try rows.insertCommand(db, rows.command1, sequence: 7) }, .SQLITE_CONSTRAINT_PRIMARYKEY)
            expectConstraint(await attempt(store) { db in try rows.insertCommand(db, rows.command2, sequence: 1) }, .SQLITE_CONSTRAINT_UNIQUE)
        }
    }

    @Test("7. Malformed UUID (15 bytes) and TEXT IDs are rejected by CHECK")
    func malformedUUID() async throws {
        try await withStore("ddl-7") { store, _ in
            let short = await attempt(store) { db in
                try db.execute(sql: "INSERT INTO commands VALUES(?, 1, 'x', X'00', X'00')", arguments: [Data(repeating: 1, count: 15)])
            }
            expectConstraint(short, .SQLITE_CONSTRAINT_CHECK)
            let text = await attempt(store) { db in
                try db.execute(sql: "INSERT INTO commands VALUES('00112233-4455-6677-8899-aabbccddeeff', 1, 'x', X'00', X'00')")
            }
            expectConstraint(text, .SQLITE_CONSTRAINT_CHECK)
        }
    }

    @Test("8. A parent revision from another variant is rejected")
    func crossVariantParent() async throws {
        try await withStore("ddl-8") { store, rows in
            _ = await attempt(store) { db in try rows.bootstrap(db) }
            let error = await attempt(store) { db in
                try rows.insertCommand(db, rows.command2, sequence: 2)
                try rows.insertVariant(db, rows.variantB, head: rows.revisionB1)
                try rows.insertRevision(db, rows.revisionB1, variant: rows.variantB, parent: rows.revisionA1, command: rows.command2, sequence: 2)
            }
            expectConstraint(error)
        }
    }

    @Test("S02: a parent with sequence >= the child's is rejected (trigger)")
    func parentOrder() async throws {
        try await withStore("ddl-9") { store, rows in
            _ = await attempt(store) { db in try rows.bootstrap(db) }
            let error = await attempt(store) { db in
                try rows.insertCommand(db, rows.command2, sequence: 2)
                try rows.insertRevision(db, RevisionID(), variant: rows.variantA, parent: rows.revisionA1, command: rows.command2, sequence: 1)
            }
            expectConstraint(error, .SQLITE_CONSTRAINT_TRIGGER, message: "invalid revision parent")
            // The valid order is accepted.
            let valid = await attempt(store) { db in
                try rows.insertCommand(db, rows.command2, sequence: 2)
                try rows.insertRevision(db, RevisionID(), variant: rows.variantA, parent: rows.revisionA1, command: rows.command2, sequence: 2)
            }
            #expect(valid == nil)
        }
    }

    @Test("S02: duplicate (variant, command) history events are rejected; sequence must be > 0")
    func historyConstraints() async throws {
        try await withStore("ddl-10") { store, rows in
            _ = await attempt(store) { db in try rows.bootstrap(db) }
            let insertEvent: @Sendable (Database, Int64) throws -> Void = { db, sequence in
                try db.execute(
                    sql: "INSERT INTO history_events VALUES(?, ?, ?, ?, NULL, ?, 'import', 'Import')",
                    arguments: [StoredValues.blob(HistoryEventID()), StoredValues.blob(rows.variantA), StoredValues.blob(rows.command1),
                                sequence, StoredValues.blob(rows.revisionA1)]
                )
            }
            #expect(await attempt(store) { db in try insertEvent(db, 1) } == nil)
            expectConstraint(await attempt(store) { db in try insertEvent(db, 2) }, .SQLITE_CONSTRAINT_UNIQUE)
            let zero = await attempt(store) { db in
                try rows.insertCommand(db, rows.command2, sequence: 2)
                try db.execute(
                    sql: "INSERT INTO history_events VALUES(?, ?, ?, 0, NULL, ?, 'x', 'x')",
                    arguments: [StoredValues.blob(HistoryEventID()), StoredValues.blob(rows.variantA), StoredValues.blob(rows.command2),
                                StoredValues.blob(rows.revisionA1)]
                )
            }
            expectConstraint(zero, .SQLITE_CONSTRAINT_CHECK)
        }
    }

    @Test("S02: a recipe of 1 MiB + 1 bytes is rejected; 1 MiB is accepted")
    func recipeBound() async throws {
        try await withStore("ddl-11") { store, rows in
            _ = await attempt(store) { db in try rows.bootstrap(db) }
            let tooLarge = await attempt(store) { db in
                try rows.insertCommand(db, rows.command2, sequence: 2)
                try rows.insertRevision(db, RevisionID(), variant: rows.variantA, parent: rows.revisionA1, command: rows.command2,
                                        sequence: 2, recipe: Data(repeating: 0x20, count: 1_048_577))
            }
            expectConstraint(tooLarge, .SQLITE_CONSTRAINT_CHECK)
            let limit = await attempt(store) { db in
                try rows.insertCommand(db, rows.command2, sequence: 2)
                try rows.insertRevision(db, RevisionID(), variant: rows.variantA, parent: rows.revisionA1, command: rows.command2,
                                        sequence: 2, recipe: Data(repeating: 0x20, count: 1_048_576))
            }
            #expect(limit == nil)
        }
    }

    @Test("Constraint failures surface as invalidInput through the store's write path")
    func mappedToInvalidInput() async throws {
        try await withStore("ddl-map") { store, rows in
            _ = try await store.write("bootstrap") { db in try rows.bootstrap(db) }
            let error = await caughtPhotoErrorAsync {
                try await store.write("update revision") { db in try db.execute(sql: "UPDATE revisions SET sequence = 5") }
            }
            #expect(error?.code == .invalidInput)
            #expect(error?.safeDiagnostic.contains("SQLite 19") == true)
        }
    }

    @Test("D1 through the store: fixed ID bytes land as BLOBs that python reads back as the same hex")
    func idFixturesInStore() async throws {
        let workspace = try TestWorkspace("ddl-ids")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        let store = try await createCatalog(in: paths, lease: lease)
        let fixtures = [
            "00112233-4455-6677-8899-aabbccddeeff", "01020304-0506-0708-090a-0b0c0d0e0f10", "ffffffff-ffff-ffff-ffff-ffffffffffff",
        ]
        let ids = try fixtures.map { try AssetID(string: $0) }
        try await store.pool.write { db in
            for id in ids {
                try db.execute(
                    sql: "INSERT INTO assets VALUES(?, NULL, 1, 1, 1, 1, NULL, X'00')", arguments: [StoredValues.blob(id)]
                )
            }
        }
        let decoded: [AssetID] = try await store.pool.read { db in
            try Row.fetchAll(db, sql: "SELECT asset_id FROM assets ORDER BY asset_id").map {
                try StoredValues.entityID($0["asset_id"], column: "asset_id")
            }
        }
        #expect(decoded == ids)
        try await store.close()
        let independent = try independentQuery(paths.databaseURL, "SELECT asset_id FROM assets ORDER BY asset_id")
        #expect(independent.rows.map { $0[0] } == fixtures.map { $0.replacingOccurrences(of: "-", with: "") })
    }

    @Test("Adapters reject TEXT, NULL and wrong-length values read from the store")
    func adaptersRejectBadStorage() throws {
        #expect(caughtPhotoError { let _: AssetID = try StoredValues.entityID("00112233-4455-6677-8899-aabbccddeeff".databaseValue, column: "x") }?.code == .integrityFailure)
        #expect(caughtPhotoError { let _: AssetID = try StoredValues.entityID(.null, column: "x") }?.code == .integrityFailure)
        #expect(caughtPhotoError { let _: AssetID = try StoredValues.entityID(Data(repeating: 1, count: 17).databaseValue, column: "x") }?.code == .integrityFailure)
        #expect(caughtPhotoError { _ = try StoredValues.digest(Data(repeating: 1, count: 31).databaseValue, column: "x") }?.code == .integrityFailure)
        #expect(caughtPhotoError { _ = try StoredValues.integer("1".databaseValue, column: "x") }?.code == .integrityFailure)
        let id = AssetID()
        #expect(try StoredValues.entityID(StoredValues.blob(id), column: "x") == id)
    }
}
