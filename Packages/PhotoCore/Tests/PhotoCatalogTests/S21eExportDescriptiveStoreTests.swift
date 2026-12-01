import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// S21e on real catalogs created by the production factory: `frozenDescriptives` answers a
/// revision's own set (not the head's), the values the file declared at import, and the rows of the
/// set's keywords with their ancestors, tombstones included. No schema change: the catalog stays
/// at the current version and passes the independent verifier afterwards.
@Suite("S21e frozen descriptive metadata of a revision (catalog)", .serialized)
struct S21eExportDescriptiveStoreTests {
    static func key(_ head: DescriptiveHead) -> FrozenRevisionKey { FrozenRevisionKey(revisionID: head.head, variantID: head.variantID) }

    @Test("A revision's set is answered for that revision after the photo was edited again; a revision asked under another variant, or an unknown one, is omitted")
    func revisionNotHead() async throws {
        let c = try await S05.catalog("s21e-frozen", photos: 3)
        defer { c.workspace.remove() }
        // S21e adds no migration: the reads below work on the current schema as it is.
        #expect(try await S05.count(c.store, "catalog_info", where: "schema_version = \(CurrentSchema.version)") == 1)
        let places = try await S19c.create(c.store, "Places")
        let kyoto = try await S19c.create(c.store, "Kyoto", parent: places)
        _ = try await S19c.commit(c.store, try DescriptivePatch(set: [.title: "Dusk", .copyright: "© 2026 Ada", .caption: ""], addKeywords: [kyoto]),
                                  [c.variants[0]], step: "Metadata")
        let queued = try #require(try await S19c.heads(c.store, [c.variants[0]])[c.variants[0]])
        // "Queue Export" happens here: the item names `queued.head`. Then the Library edits the photo.
        _ = try await S19c.commit(c.store, try DescriptivePatch(set: [.title: "Edited later"], clear: [.copyright], removeKeywords: [kyoto]),
                                  [c.variants[0]], step: "Metadata")
        let later = try #require(try await S19c.heads(c.store, [c.variants[0]])[c.variants[0]])
        #expect(later.head != queued.head && later.set.fields[.title] == "Edited later")

        let frozen = try await c.store.frozenDescriptives([Self.key(queued), Self.key(later)])
        let byRevision = Dictionary(uniqueKeysWithValues: frozen.map { ($0.revisionID, $0) })
        let atQueue = try #require(byRevision[queued.head])
        #expect(atQueue.set == queued.set && atQueue.descriptiveHash == queued.descriptiveHash && atQueue.variantID == c.variants[0])
        #expect(atQueue.set.fields == [.title: "Dusk", .copyright: "© 2026 Ada", .caption: ""])
        #expect(Set(atQueue.keywords.map(\.id)) == [kyoto, places], "the keyword and its ancestor")
        let descriptive = atQueue.exportDescriptive
        #expect(descriptive.keywords.flat == ["Kyoto", "Places"] && descriptive.keywords.hierarchical == ["Places|Kyoto"])
        #expect(descriptive.resolution(of: .caption) == .remove && descriptive.resolution(of: .creator) == .embedded)
        #expect(atQueue.effectiveTitle == "Dusk")
        let afterEdit = try #require(byRevision[later.head])
        #expect(afterEdit.set.fields == [.title: "Edited later", .caption: ""] && afterEdit.keywords.isEmpty)

        // The baseline revision of an untouched photo: the empty set, no hash, no keyword.
        let plain = try #require(try await S19c.heads(c.store, [c.variants[1]])[c.variants[1]])
        let untouched = try #require(try await c.store.frozenDescriptives([Self.key(plain)]).first)
        #expect(untouched.set.isEmpty && untouched.descriptiveHash == nil && untouched.keywords.isEmpty && untouched.exportDescriptive.isEmpty)
        #expect(untouched.effectiveTitle == nil)

        // Not the item's revision: another variant's ID, or an unknown revision.
        let crossed = FrozenRevisionKey(revisionID: queued.head, variantID: c.variants[1])
        let unknown = FrozenRevisionKey(revisionID: RevisionID(), variantID: c.variants[0])
        #expect(try await c.store.frozenDescriptives([crossed, unknown]).isEmpty)
        #expect(try await c.store.frozenDescriptives([]).isEmpty)
        // Asked twice in one call: answered once.
        #expect(try await c.store.frozenDescriptives([Self.key(queued), Self.key(queued)]).count == 1)
        try await S19c.expectVerified(c)
    }

    @Test("Keyword definitions are read as they are now: a rename shows in a frozen revision's keywords, a deleted keyword is a tombstone the export leaves out, export flags are honoured")
    func definitionsAreCurrent() async throws {
        let c = try await S05.catalog("s21e-definitions", photos: 1)
        defer { c.workspace.remove() }
        let places = try await S19c.create(c.store, "Places")
        let kyoto = try await S19c.create(c.store, "Kyoto", parent: places)
        let client = try await S19c.create(c.store, "Client X")
        _ = try await S19c.commit(c.store, try DescriptivePatch(addKeywords: [kyoto, client]), c.variants, step: "Keywords")
        let queued = try #require(try await S19c.heads(c.store, c.variants)[c.variants[0]])
        #expect(try await c.store.frozenDescriptives([Self.key(queued)]).first?.exportDescriptive.keywords.flat == ["Client X", "Kyoto", "Places"])

        // "Client X" is set not to export; "Kyoto" is renamed. The revision is unchanged.
        _ = try await c.store.commitKeywordDefinition(try await S19c.change(
            c.store, client, kind: DescriptiveBatchKind.keywordEdit, label: DescriptiveLabels.keywordEdit("Client X")
        ) { $0.attributes.includeOnExport = false })
        _ = try await c.store.commitKeywordDefinition(try await S19c.change(
            c.store, kyoto, kind: DescriptiveBatchKind.keywordRename, label: DescriptiveLabels.keywordRename("Kyoto", to: "Kyōto")
        ) { $0.attributes.name = "Kyōto" })
        let renamed = try #require(try await c.store.frozenDescriptives([Self.key(queued)]).first)
        #expect(renamed.descriptiveHash == queued.descriptiveHash, "a keyword rename creates no revision")
        #expect(renamed.exportDescriptive.keywords.flat == ["Kyōto", "Places"], "\(renamed.exportDescriptive.keywords.flat)")
        #expect(renamed.exportDescriptive.keywords.hierarchical == ["Places|Kyōto"])

        // Deleting the parent tombstones the subtree and removes it from the head; the frozen
        // revision still names the keyword, whose row is now a tombstone: nothing is exported for it.
        for chunk in try await S19c.deleteChunks(c.store, places) {
            switch chunk {
            case .descriptive(let set): _ = try await c.store.commitDescriptiveChunk(set)
            case .definition(let definition): _ = try await c.store.commitKeywordDefinition(definition)
            }
        }
        let afterDelete = try #require(try await c.store.frozenDescriptives([Self.key(queued)]).first)
        #expect(Set(afterDelete.set.keywords) == [kyoto, client], "the revision is immutable")
        let deletedIDs = afterDelete.keywords.filter(\.isDeleted).map(\.id).sorted { $0.description < $1.description }
        let expectedDeleted = [kyoto, places].sorted { $0.description < $1.description }
        #expect(deletedIDs == expectedDeleted)
        #expect(afterDelete.exportDescriptive.keywords.isEmpty)
        try await S19c.expectVerified(c)
    }

    @Test("Many revisions are read in bounded slices; the file's declared title is the fallback of {title}")
    func slicesAndFileValues() async throws {
        // B1-J: S05.catalog imports one window (at most 32 photos); S19a's helper imports 300 in jobs of 32.
        let c = try await S19a.catalog("s21e-slices", photos: 300)
        defer { c.workspace.remove() }
        _ = try await S19c.commit(c.store, try DescriptivePatch(set: [.title: "Shared title"]), Array(c.variants.prefix(150)), step: "Title")
        let heads = try await c.store.descriptiveHeads(for: c.variants)
        let frozen = try await c.store.frozenDescriptives(heads.map(Self.key))
        #expect(frozen.count == 300 && Set(frozen.map(\.revisionID)).count == 300)
        #expect(frozen.filter { $0.effectiveTitle == "Shared title" }.count == 150)
        // A file-declared title (asset metadata version 2) is the title of a revision that sets none.
        let variant = c.variants[299]
        try await c.store.pool.write { db in
            try db.execute(
                sql: """
                    UPDATE assets SET metadata = json_set(CAST(metadata AS TEXT), '$.v', 2, '$.title', 'From the file')
                    WHERE asset_id = (SELECT asset_id FROM variants WHERE variant_id = ?)
                    """,
                arguments: [StoredValues.blob(variant)]
            )
        }
        let head = try #require(heads.first { $0.variantID == variant })
        let declared = try #require(try await c.store.frozenDescriptives([Self.key(head)]).first)
        #expect(declared.file[.title] == "From the file" && declared.effectiveTitle == "From the file" && declared.set.isEmpty)
    }
}
