import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// S20d: the Before pane's catalog read (S20 brief section 6.3; D2, D3). The import baseline is
/// `variants.baseline_revision` (a virtual copy's is its master's baseline, S20c); a chosen revision
/// must be the variant's own; the read writes nothing. Real schema-10 catalogs created by the
/// production factory and filled through the production import path.
@Suite("S20d comparison revision (Before) in the catalog", .serialized)
struct S20dComparisonQueryTests {
    /// Rows that any write would change (D3: the viewers create no command, revision, history event,
    /// snapshot, batch or export, and move no head).
    static func fingerprint(_ store: GRDBCatalogStore) async throws -> [String: Int64] {
        try await store.pool.read { db in
            var counts: [String: Int64] = [:]
            for table in ["commands", "revisions", "history_events", "snapshots", "batches", "variants"] {
                counts[table] = try Int64.fetchOne(db, sql: "SELECT count(*) FROM \(table)") ?? -1
            }
            counts["generations"] = try Int64.fetchOne(db, sql: "SELECT ifnull(sum(generation), 0) FROM variants") ?? -1
            counts["maxSequence"] = try Int64.fetchOne(db, sql: "SELECT ifnull(max(sequence), 0) FROM commands") ?? -1
            return counts
        }
    }

    @Test("The import baseline by default; still the baseline after edits; a chosen revision of the photo; nil for another photo's revision or an unknown photo")
    func baselineAndChosenRevision() async throws {
        let c = try await S19a.catalog("s20d-before", photos: 2)
        defer { c.workspace.remove() }
        let photo = c.variants[0]
        let imported = try await c.store.historyState(for: photo)
        let baseline = try #require(try await c.store.comparisonRevision(for: photo, revision: nil))
        #expect(baseline.revisionID == imported.head && baseline.isBaseline && baseline.recipe != nil && baseline.recipeFailure == nil)
        let stored = try #require(try await c.store.revisionRecord(imported.head))
        #expect(baseline.recipeBytes == stored.recipe && baseline.recipeHash == stored.recipeHash)

        // Two edits: the Before stays the import; a chosen step is that step.
        _ = try await c.store.commitRevision(try S05.edit(c, photo: 0, base: imported.head, generation: imported.generation.rawValue, hundredths: 70))
        let first = try await c.store.historyState(for: photo)
        _ = try await c.store.commitRevision(try S05.edit(c, photo: 0, base: first.head, generation: first.generation.rawValue, hundredths: -40))
        let second = try await c.store.historyState(for: photo)
        let stillBaseline = try #require(try await c.store.comparisonRevision(for: photo, revision: nil))
        #expect(stillBaseline.revisionID == imported.head && stillBaseline.recipeHash == baseline.recipeHash)
        let chosen = try #require(try await c.store.comparisonRevision(for: photo, revision: first.head))
        #expect(chosen.revisionID == first.head && !chosen.isBaseline && chosen.recipe?.exposure == ExposureValue.clamping(hundredths: 70))
        #expect(try await c.store.comparisonRevision(for: photo, revision: imported.head)?.isBaseline == true)
        #expect(second.head != first.head)

        // Another photo's revision is never shown as this photo's Before; an unknown photo has none.
        let other = try await c.store.historyState(for: c.variants[1])
        #expect(try await c.store.comparisonRevision(for: photo, revision: other.head) == nil)
        #expect(try await c.store.comparisonRevision(for: VariantID(), revision: nil) == nil)
        try await S20cVariantStoreTests.expectVerified(c)
    }

    @Test("A virtual copy's Before is its master's import baseline (baseline_revision), not the edited head it was copied from")
    func virtualCopyBaseline() async throws {
        let c = try await S19a.catalog("s20d-copy-before", photos: 1)
        defer { c.workspace.remove() }
        let master = c.variants[0]
        let imported = try await c.store.historyState(for: master)
        _ = try await c.store.commitRevision(try S05.edit(c, photo: 0, base: imported.head, generation: imported.generation.rawValue, hundredths: 120))
        let (copies, _) = try await S20c.copy(c.store, [master])
        let copy = try #require(copies.first)
        let copyRoot = try await c.store.historyState(for: copy)
        let before = try #require(try await c.store.comparisonRevision(for: copy, revision: nil))
        #expect(before.revisionID == imported.head && before.isBaseline, "the master's baseline, a revision of another variant on purpose")
        #expect(before.revisionID != copyRoot.head)
        #expect(before.recipe?.exposure == ExposureValue.zero)
        // The copy's own root is a chosen revision of the copy; the master's edited head is not.
        #expect(try await c.store.comparisonRevision(for: copy, revision: copyRoot.head)?.revisionID == copyRoot.head)
        let masterHead = try await c.store.historyState(for: master)
        #expect(try await c.store.comparisonRevision(for: copy, revision: masterHead.head) == nil)
        try await S20cVariantStoreTests.expectVerified(c)
    }

    @Test("D3: reading the Before (and the Develop source) changes no row: commands, revisions, history, snapshots, batches, heads, sequence")
    func readsWriteNothing() async throws {
        let c = try await S19a.catalog("s20d-readonly", photos: 2)
        defer { c.workspace.remove() }
        let photo = c.variants[0]
        let imported = try await c.store.historyState(for: photo)
        _ = try await c.store.commitRevision(try S05.edit(c, photo: 0, base: imported.head, generation: imported.generation.rawValue, hundredths: 30))
        let before = try await Self.fingerprint(c.store)
        for _ in 0..<5 {
            _ = try await c.store.comparisonRevision(for: photo, revision: nil)
            _ = try await c.store.comparisonRevision(for: photo, revision: imported.head)
            _ = try await c.store.developSource(for: photo)
        }
        #expect(try await Self.fingerprint(c.store) == before)
        try await S20cVariantStoreTests.expectVerified(c)
    }
}
