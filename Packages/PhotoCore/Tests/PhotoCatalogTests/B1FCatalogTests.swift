import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// Batch B1-F integration (catalog): S20a develop batches with S20c virtual copies, and S05b's
/// restore with the ADR-057 hardening shim that S23a brought.
@Suite("Batch B1-F catalog: Reset of a virtual copy; backup databases are opened hardened", .serialized)
struct B1FCatalogTests {
    @Test("S20a with S20c: a virtual copy's Reset target is variants.baseline_revision (its master's import baseline), not the copy's own first revision")
    func resetTargetOfAVirtualCopy() async throws {
        let c = try await S05.catalog("b1f-reset-copy", photos: 2)
        defer { c.workspace.remove() }
        try await S20a.edit(c, photo: 0, hundredths: 70)
        let copy = try #require(try await S20c.copy(c.store, [c.variants[0]]).copies.first)
        let row = try await S20c.variant(c.store, copy)
        let copied = try await S20a.head(c.store, copy)
        #expect(copied.hundredths == 70, "the copy starts with its source's settings (ADR-051 item 3)")
        #expect(row.baseline == c.photos[0].revisionID, "S20c records the master's import baseline for the copy")
        #expect(copied.head.baselineRevision == c.photos[0].revisionID && copied.head.baselineRecipe == c.photos[0].recipe,
                "the develop batch reads that baseline, not the copy's parentless first revision")
        #expect(copied.head.head != copied.head.baselineRevision)
        // The master's own baseline is unchanged by the rule.
        let master = try await S20a.head(c.store, c.variants[0])
        #expect(master.head.baselineRevision == c.photos[0].revisionID)

        let ack = try #require(try await S20a.commit(c, S20a.resetBatch(targets: 1), [copy]).first)
        #expect(ack.result.items.map(\.status) == [.applied], "a copy of an edited photo has something to reset")
        let reset = try await S20a.head(c.store, copy)
        #expect(reset.hundredths == 0 && reset.decoder == S05.pin.decoderVersion, "back to the import settings; the decoder pin is kept")
        #expect(try await S20a.head(c.store, c.variants[0]).hundredths == 70, "the master keeps its edit")
    }

    @Test("S05b with ADR-057's shim: every connection BackupSchemaGuard hardens is defensive, has the 64 MiB value limit, and keeps its pragmas")
    func backupConnectionsAreHardened() throws {
        let workspace = try TestWorkspace("b1f-backup-hardening")
        defer { workspace.remove() }
        var configuration = Configuration()
        BackupSchemaGuard.harden(&configuration)
        let queue = try DatabaseQueue(path: workspace.url("backup.sqlite").path(percentEncoded: false), configuration: configuration)
        defer { try? queue.close() }
        let state = try queue.read { db in UntrustedSQLiteHardening.state(db) }
        #expect(state.defensive == 1 && state.lengthLimit == Int(UntrustedSQLiteHardening.maximumValueLength))
        #expect(try queue.read { db in try Int64.fetchOne(db, sql: "PRAGMA trusted_schema") } == 0)
        #expect(try queue.read { db in try Int64.fetchOne(db, sql: "PRAGMA cell_size_check") } == 1)
        // Defensive mode: the schema of a backup being restored cannot be made writable.
        let writable = try queue.writeWithoutTransaction { db -> Int64? in
            try db.execute(sql: "PRAGMA writable_schema = ON")
            return try Int64.fetchOne(db, sql: "PRAGMA writable_schema")
        }
        #expect(writable == 0)
        // What restore's finalize does on such a connection still works: checks, a write, WAL.
        try queue.writeWithoutTransaction { db in
            try db.execute(sql: "CREATE TABLE t(v BLOB NOT NULL CHECK(length(v) <= 1048576))")
            try db.execute(sql: "INSERT INTO t VALUES(zeroblob(1048576))")
            #expect(try String.fetchAll(db, sql: "PRAGMA integrity_check") == ["ok"])
            #expect(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
            #expect(try String.fetchOne(db, sql: "PRAGMA journal_mode = WAL")?.lowercased() == "wal")
            _ = try db.checkpoint(.truncate)
        }
    }
}
