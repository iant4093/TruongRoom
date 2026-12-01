import Foundation
import GRDB
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoCatalog

/// C4 (brief section 6): sequence allocation and compare-and-advance head updates.
@Suite("Sequence allocation and generation-checked head", .serialized)
struct SequencingTests {
    struct State: Equatable, Sendable {
        let head: Data
        let generation: Int64
        let committed: Int64
    }

    private func state(_ store: GRDBCatalogStore, _ variant: VariantID) async throws -> State {
        try await store.pool.read { db in
            let row = try #require(try Row.fetchOne(db, sql: "SELECT head_revision, generation FROM variants WHERE variant_id = ?", arguments: [StoredValues.blob(variant)]))
            let committed = try Int64.fetchOne(db, sql: "SELECT committed_sequence FROM catalog_info") ?? -1
            return State(head: row["head_revision"], generation: row["generation"], committed: committed)
        }
    }

    @Test("Sequences are allocated 1, 2, 3 inside the writer transaction; outside one is refused")
    func allocation() async throws {
        let workspace = try TestWorkspace("seq-alloc")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        let store = try await createCatalog(in: paths, lease: lease)
        var allocated: [Int64] = []
        for _ in 0..<3 {
            allocated.append(try await store.write("allocate") { db in try CatalogSequencing.allocateCommandSequence(db).rawValue })
        }
        #expect(allocated == [1, 2, 3])
        let outside = await caughtPhotoErrorAsync {
            _ = try await store.pool.writeWithoutTransaction { db in try CatalogSequencing.allocateCommandSequence(db) }
        }
        #expect(outside?.code == .invalidInput)
        // A rolled-back transaction does not consume a sequence.
        struct Rollback: Error {}
        _ = await caughtPhotoErrorAsync {
            _ = try await store.write("allocate then fail") { db -> Int64 in
                _ = try CatalogSequencing.allocateCommandSequence(db)
                throw Rollback()
            }
        }
        #expect(try await store.write("allocate") { db in try CatalogSequencing.allocateCommandSequence(db).rawValue } == 4)
        try await store.close()
    }

    @Test("A stale generation changes nothing (staleGeneration); the expected one advances by exactly one")
    func compareAndAdvance() async throws {
        let workspace = try TestWorkspace("seq-cas")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        let store = try await createCatalog(in: paths, lease: lease)
        let rows = CoreRows()
        try await store.write("bootstrap") { db in
            _ = try CatalogSequencing.allocateCommandSequence(db)
            try rows.bootstrap(db)
        }
        let before = try await state(store, rows.variantA)
        #expect(before.generation == 0)
        #expect(before.committed == 1)

        // Stale: expected generation 5, actual 0. The command and revision inserted in the
        // same transaction roll back together with the sequence bump.
        let newRevision = RevisionID()
        let stale = await caughtPhotoErrorAsync {
            _ = try await store.write("edit with stale generation") { db -> Int64 in
                let sequence = try CatalogSequencing.allocateCommandSequence(db)
                try rows.insertCommand(db, rows.command2, sequence: sequence.rawValue)
                try rows.insertRevision(db, newRevision, variant: rows.variantA, parent: rows.revisionA1, command: rows.command2, sequence: sequence.rawValue)
                return try CatalogSequencing.advanceHead(db, variant: rows.variantA, expected: VariantGeneration(5), newHead: newRevision).rawValue
            }
        }
        #expect(stale?.code == .staleGeneration)
        #expect(stale?.retryability == .transient)
        #expect(try await state(store, rows.variantA) == before, "head, generation and committed_sequence unchanged")
        let revisions = try await store.pool.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM revisions") }
        #expect(revisions == 1)

        // Correct generation: exactly one row, generation + 1, sequence allocated in the same transaction.
        let generation = try await store.write("edit") { db -> Int64 in
            let sequence = try CatalogSequencing.allocateCommandSequence(db)
            try rows.insertCommand(db, rows.command2, sequence: sequence.rawValue)
            try rows.insertRevision(db, newRevision, variant: rows.variantA, parent: rows.revisionA1, command: rows.command2, sequence: sequence.rawValue)
            return try CatalogSequencing.advanceHead(db, variant: rows.variantA, expected: .initial, newHead: newRevision).rawValue
        }
        #expect(generation == 1)
        let after = try await state(store, rows.variantA)
        #expect(after.generation == 1)
        #expect(after.committed == 2)
        #expect(after.head == Data(newRevision.networkOrderBytes))
        try await store.close()
    }
}
