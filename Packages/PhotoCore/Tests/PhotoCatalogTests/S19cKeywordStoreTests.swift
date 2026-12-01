import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// S19c keyword definitions and templates on real catalogs (S19 brief sections 2.4 and 6.1):
/// sibling uniqueness by the NFC + case-folded key, cycle rejection, tombstone delete (rows are
/// never removed), Library undo and redo of definition commands with conflicts, the delete of a
/// keyword photos carry (chunked; tombstones in the last chunk), and template commands.
@Suite("S19c keywords and templates: uniqueness, cycles, tombstones, definition undo/redo", .serialized)
struct S19cKeywordStoreTests {
    static func violation(_ store: GRDBCatalogStore, _ sql: String) async -> Bool {
        do {
            try await store.pool.write { db in try db.execute(sql: sql) }
            return false
        } catch {
            return true
        }
    }

    @Test("Create, rename, move and edit are batches without items on the Library undo list; their rows and labels")
    func definitionCommands() async throws {
        let c = try await S05.catalog("s19c-definitions", photos: 1)
        defer { c.workspace.remove() }
        let places = try await S19c.create(c.store, "Places")
        let japan = try await S19c.create(c.store, "Japan", parent: places)
        let kyoto = try await S19c.create(c.store, "Kyoto")
        var state = try await c.store.libraryUndoState()
        #expect(state.undo?.label == "Create Keyword Kyoto" && state.undo?.definitionOnly == true && state.undo?.itemCount == 0)
        #expect(state.undo?.menuLabel == "Create Keyword Kyoto", "a definition command is never shown as a partial batch")

        let rename = try await c.store.commitKeywordDefinition(try await S19c.change(
            c.store, kyoto, kind: DescriptiveBatchKind.keywordRename, label: DescriptiveLabels.keywordRename("Kyoto", to: "Kyōto")
        ) { $0.attributes.name = "Kyōto" })
        #expect(rename.result.items.isEmpty && rename.result.definition == .applied)
        _ = try await c.store.commitKeywordDefinition(try await S19c.change(
            c.store, kyoto, kind: DescriptiveBatchKind.keywordMove, label: DescriptiveLabels.keywordMove("Kyōto")
        ) { $0.parentID = japan })
        _ = try await c.store.commitKeywordDefinition(try await S19c.change(
            c.store, japan, kind: DescriptiveBatchKind.keywordEdit, label: DescriptiveLabels.keywordEdit("Japan")
        ) {
            $0.attributes.synonyms = ["Nippon", "日本"]
            $0.attributes.includeOnExport = false
            $0.attributes.isPerson = false
        })
        let tree = try await S19c.tree(c.store)
        #expect(tree.rows.map { "\($0.depth):\($0.entry.keyword.name)" } == ["0:Places", "1:Japan", "2:Kyōto"])
        #expect(tree.displayPath(of: kyoto) == "Places > Japan > Kyōto")
        #expect(tree.keyword(japan)?.attributes.synonyms == ["Nippon", "日本"] && tree.keyword(japan)?.attributes.includeOnExport == false)
        let batchItemRows = try await S05.count(c.store, "batch_items")
        let definitionOpRows = try await S05.count(c.store, "definition_ops")
        #expect(batchItemRows == 0 && definitionOpRows == 6)
        #expect(try await S05.count(c.store, "revisions") == 1, "a definition command creates no revision")
        state = try await c.store.libraryUndoState()
        #expect(state.undo?.label == "Edit Keyword Japan")
        // The definition rows cannot be changed or removed, and a keyword row cannot be deleted.
        #expect(await Self.violation(c.store, "UPDATE definition_ops SET status = 'conflict'"))
        #expect(await Self.violation(c.store, "DELETE FROM definition_ops"))
        #expect(await Self.violation(c.store, "DELETE FROM keywords"))
        try await S19c.expectVerified(c)
    }

    @Test("Sibling names are unique by their NFC + case-folded key; the same name elsewhere in the tree is allowed")
    func siblingUniqueness() async throws {
        let c = try await S05.catalog("s19c-unique", photos: 1)
        defer { c.workspace.remove() }
        let places = try await S19c.create(c.store, "Places")
        _ = try await S19c.create(c.store, "Kyoto", parent: places)
        _ = try await S19c.create(c.store, "Straße")
        _ = try await S19c.create(c.store, "École")
        let before = try await S05.count(c.store, "keywords")
        let duplicates: [(String, KeywordID?)] = [
            ("KYOTO", places), ("kyoto", places), ("STRASSE", nil), ("strasse", nil),
            ("E\u{301}cole".precomposedStringWithCanonicalMapping, nil), ("ÉCOLE", nil),
        ]
        for (name, parent) in duplicates {
            let error = await caughtPhotoErrorAsync { _ = try await S19c.create(c.store, name, parent: parent) }
            #expect(error?.code == .invalidInput, "\(name) must be refused as a duplicate sibling")
        }
        #expect(try await S05.count(c.store, "keywords") == before)
        // The same name under another parent, and at the top level, is another keyword.
        _ = try await S19c.create(c.store, "Kyoto")
        // A rename onto a sibling's name is refused; onto its own name in another case is a rename.
        let straße = try #require(try await S19c.tree(c.store).child(of: nil, named: "strasse")).id
        let taken = await caughtPhotoErrorAsync {
            _ = try await c.store.commitKeywordDefinition(try await S19c.change(
                c.store, straße, kind: DescriptiveBatchKind.keywordRename, label: "Rename"
            ) { $0.attributes.name = "école" })
        }
        #expect(taken?.code == .invalidInput)
        _ = try await c.store.commitKeywordDefinition(try await S19c.change(
            c.store, straße, kind: DescriptiveBatchKind.keywordRename, label: "Rename Keyword Straße to STRASSE"
        ) { $0.attributes.name = "STRASSE" })
        #expect(try await S19c.tree(c.store).keyword(straße)?.name == "STRASSE")
        // The index itself refuses a duplicate that bypasses the command.
        #expect(await Self.violation(c.store, "INSERT INTO keywords(keyword_id, parent_id, name, lookup, created_sequence) VALUES(x'00000000000040008000000000000001', NULL, 'Places', 'places', 1)"))
        // A name that is not in its stored form (not NFC) never reaches the catalog.
        let decomposed = KeywordID()
        let chunk = try? S19c.definitionChunk(
            DescriptiveBatchKind.keywordCreate,
            KeywordDefinition(subjectID: decomposed, changes: [KeywordChange(before: nil, after: S19c.state(decomposed, "Cafe\u{301}"))]), label: "Create"
        )
        #expect(chunk == nil, "the codec refuses a name that is not NFC")
        try await S19c.expectVerified(c)
    }

    @Test("A keyword cannot move inside itself (command and trigger); a keyword with live children cannot be tombstoned alone")
    func cyclesAndOrphans() async throws {
        let c = try await S05.catalog("s19c-cycle", photos: 1)
        defer { c.workspace.remove() }
        let a = try await S19c.create(c.store, "A")
        let b = try await S19c.create(c.store, "B", parent: a)
        let leaf = try await S19c.create(c.store, "C", parent: b)
        let cycle = await caughtPhotoErrorAsync {
            _ = try await c.store.commitKeywordDefinition(try await S19c.change(c.store, a, kind: DescriptiveBatchKind.keywordMove, label: "Move") { $0.parentID = leaf })
        }
        #expect(cycle?.code == .invalidInput)
        #expect(await Self.violation(c.store, "UPDATE keywords SET parent_id = \(S05a.blobLiteral(leaf)) WHERE keyword_id = \(S05a.blobLiteral(a))"), "the trigger refuses it too")
        #expect(await Self.violation(c.store, "UPDATE keywords SET parent_id = keyword_id WHERE keyword_id = \(S05a.blobLiteral(a))"))
        // Tombstoning B alone would leave C under a tombstone.
        let alone = KeywordDefinition(subjectID: b, changes: [KeywordChange(before: S19c.state(b, "B", parent: a), after: S19c.state(b, "B", parent: a, deleted: true))])
        let orphan = await caughtPhotoErrorAsync {
            _ = try await c.store.commitKeywordDefinition(try S19c.definitionChunk(DescriptiveBatchKind.keywordDelete, alone, label: "Delete Keyword B"))
        }
        #expect(orphan?.code == .invalidInput)
        #expect(try await S19c.tree(c.store).count == 3)
        try await S19c.expectVerified(c)
    }

    @Test("A delete without photo targets is refused when a Saved head carries the keyword (a stale plan): nothing is written")
    func staleDefinitionOnlyDelete() async throws {
        let c = try await S05.catalog("s19c-stale-delete", photos: 1)
        defer { c.workspace.remove() }
        let travel = try await S19c.create(c.store, "Travel")
        _ = try await S19c.commit(c.store, try DescriptivePatch(addKeywords: [travel]), c.variants, step: "Add Keyword Travel")
        let stale = KeywordDefinition(
            subjectID: travel, changes: [KeywordChange(before: S19c.state(travel, "Travel"), after: S19c.state(travel, "Travel", deleted: true))]
        )
        let refused = await caughtPhotoErrorAsync {
            _ = try await c.store.commitKeywordDefinition(try S19c.definitionChunk(DescriptiveBatchKind.keywordDelete, stale, label: "Delete Keyword Travel"))
        }
        #expect(refused?.code == .invalidInput)
        #expect(try await S19c.tree(c.store).keyword(travel) != nil, "the keyword stays live")
        #expect(try await S19c.mirror(c.store, c.variants[0]) == [travel], "the photo keeps it")
        try await S19c.expectVerified(c)
    }

    @Test("Delete without photos: the subtree becomes tombstones, the names are free again, the rows stay; undo restores unless a name is taken (conflict)")
    func tombstoneDeleteAndDefinitionUndo() async throws {
        let c = try await S05.catalog("s19c-tombstone", photos: 1)
        defer { c.workspace.remove() }
        let places = try await S19c.create(c.store, "Places")
        let japan = try await S19c.create(c.store, "Japan", parent: places)
        let acks = try await S19c.commit(c.store, try await S19c.deleteChunks(c.store, places))
        #expect(acks.count == 1 && acks[0].result.items.isEmpty && acks[0].result.definition == .applied)
        #expect(try await S19c.tree(c.store).isEmpty)
        let keywordRows = try await S05.count(c.store, "keywords")
        let tombstonedKeywordRows = try await S05.count(c.store, "keywords", where: "deleted_sequence IS NOT NULL")
        #expect(keywordRows == 2 && tombstonedKeywordRows == 2)
        #expect(try await c.store.libraryUndoState().undo?.label == "Delete Keyword Places")

        // Undo: both come back under the same IDs.
        let undo = try await c.store.commitBatchMoveChunk(try await S19c.moveChunk(c.store, .undo))
        #expect(undo.result.definition == .reverted && undo.result.items.isEmpty)
        var tree = try await S19c.tree(c.store)
        #expect(tree.displayPath(of: japan) == "Places > Japan" && tree.keyword(places) != nil)
        // Redo deletes again; then a new "Places" takes the name, so the next undo is a conflict and changes nothing.
        let redo = try await c.store.commitBatchMoveChunk(try await S19c.moveChunk(c.store, .redo))
        #expect(redo.result.definition == .reapplied)
        let replacement = try await S19c.create(c.store, "places")
        // (the create is on top of the undo list; undo it, then recreate outside the list order is not possible:
        //  the delete is now below the create, so undo the create's batch first and check the delete's undo works,
        //  then repeat with the name taken by a keyword created through a descriptive change.)
        _ = try await c.store.commitBatchMoveChunk(try await S19c.moveChunk(c.store, .undo))
        #expect(try await S19c.tree(c.store).keyword(replacement) == nil, "the undone create is a tombstone")
        let draft = KeywordDraft(parentID: nil, name: "PLACES")
        _ = try await S19c.commit(c.store, try DescriptivePatch(addKeywords: [draft.id]), c.variants, create: [draft], step: "Add Keyword PLACES")
        _ = try await c.store.commitBatchMoveChunk(try await S19c.moveChunk(c.store, .undo))
        // The photo lost the keyword again, but the keyword the change created stays (live, count 0).
        tree = try await S19c.tree(c.store)
        #expect(tree.keyword(draft.id)?.name == "PLACES" && tree.entry(draft.id)?.directCount == 0)
        let conflicted = try await c.store.commitBatchMoveChunk(try await S19c.moveChunk(c.store, .undo))
        #expect(conflicted.result.definition == .conflict, "the name is taken: the deleted keyword stays deleted")
        tree = try await S19c.tree(c.store)
        #expect(tree.keyword(places) == nil && tree.count == 1)
        #expect(try await S05.count(c.store, "keywords") == 4, "no keyword row is ever removed")
        try await S19c.expectVerified(c)
    }

    @Test("Delete of a keyword five photos carry, in chunks of two: photos lose it first, the tombstones come with the last chunk; Library undo and redo move both")
    func deleteWithPhotos() async throws {
        let c = try await S05.catalog("s19c-delete", photos: 6)
        defer { c.workspace.remove() }
        let travel = try await S19c.create(c.store, "Travel")
        let inside = try await S19c.create(c.store, "Road Trip", parent: travel)
        let other = try await S19c.create(c.store, "Family")
        _ = try await S19c.commit(c.store, try DescriptivePatch(addKeywords: [travel, other]), Array(c.variants[0..<3]), step: "Keywords")
        _ = try await S19c.commit(c.store, try DescriptivePatch(addKeywords: [inside]), Array(c.variants[3..<5]), step: "Add Keyword Road Trip")
        let entries = try await c.store.keywordList()
        let counts = Dictionary(uniqueKeysWithValues: entries.map { ($0.keyword.id, [$0.directCount, $0.inclusiveCount]) })
        #expect(counts[travel] == [3, 5] && counts[inside] == [2, 2] && counts[other] == [3, 3], "direct and inclusive counts")
        #expect(try await c.store.variantsCarrying([travel, inside]).count == 5)

        let chunks = try await S19c.deleteChunks(c.store, travel, size: 2)
        #expect(chunks.count == 3)
        // After the first two chunks (as after a crash): four photos lost it, the keyword is still live.
        _ = try await S19c.commit(c.store, Array(chunks[0..<2]))
        #expect(try await S19c.tree(c.store).keyword(travel) != nil, "no tombstone before the last chunk")
        #expect(try await c.store.variantsCarrying([travel, inside]).count == 1)
        let last = try await S19c.commit(c.store, Array(chunks[2...]))
        #expect(last[0].result.definition == .applied)
        var tree = try await S19c.tree(c.store)
        #expect(tree.keyword(travel) == nil && tree.keyword(inside) == nil && tree.keyword(other) != nil)
        for variant in c.variants[0..<3] { #expect(try await S19c.mirror(c.store, variant) == [other]) }
        for variant in c.variants[3..<5] { #expect(try await S19c.set(c.store, variant).isEmpty) }
        let state = try await c.store.libraryUndoState()
        #expect(state.undo?.label == "Delete Keyword Travel (5 Photos)" && state.undo?.itemCount == 5 && state.undo?.definitionOnly == false)

        let undo = try await c.store.commitBatchMoveChunk(try await S19c.moveChunk(c.store, .undo))
        #expect(undo.result.definition == .reverted && undo.result.items.allSatisfy { $0.status == .reverted })
        tree = try await S19c.tree(c.store)
        #expect(tree.entry(travel)?.inclusiveCount == 5 && tree.entry(inside)?.directCount == 2)
        #expect(try await S19c.mirror(c.store, c.variants[0]) == [travel, other])
        let redo = try await c.store.commitBatchMoveChunk(try await S19c.moveChunk(c.store, .redo))
        #expect(redo.result.definition == .reapplied && redo.result.items.allSatisfy { $0.status == .reapplied })
        #expect(try await S19c.tree(c.store).count == 1)
        // A per-photo undo (Develop ⌘Z) brings the tombstoned keyword back on that head only:
        // the mirror equals the head, and lists and counts ignore the tombstone.
        let head = try #require(try await S05a.heads(c.store, [c.variants[0]])[c.variants[0]])
        let parent = try #require(try await c.store.revisionRecord(head.head)?.parentRevisionID)
        _ = try await c.store.moveHead(try S05.move(c, photo: 0, .undo, from: head.head, to: parent, generation: head.generation.rawValue))
        #expect(try await S19c.mirror(c.store, c.variants[0]) == [travel, other])
        let summary = try await c.store.descriptiveSummary(for: [c.variants[0]])
        #expect(Set(summary.keywordCounts.keys) == [other], "a tombstone on a head is never shown")
        try await S19c.expectVerified(c)
    }

    /// ADR-115 area review finding 8: Remove from Catalog keeps the `variant_keywords` rows (for an
    /// exact undo), and the Keyword List counted them: "10" beside a keyword whose arrow showed 7.
    @Test("Keyword List counts leave out photos removed from the catalog and match what the keyword's filter shows; undo of the remove restores them")
    func countsLeaveOutRemovedPhotos() async throws {
        let c = try await S05.catalog("s19c-counts-removed", photos: 6)
        defer { c.workspace.remove() }
        let travel = try await S19c.create(c.store, "Travel")
        let inside = try await S19c.create(c.store, "Road Trip", parent: travel)
        _ = try await S19c.commit(c.store, try DescriptivePatch(addKeywords: [travel]), Array(c.variants[0..<3]), step: "Keywords")
        _ = try await S19c.commit(c.store, try DescriptivePatch(addKeywords: [inside]), Array(c.variants[3..<5]), step: "Add Keyword Road Trip")
        _ = try await S19b.removeFromCatalog(c.store, [c.variants[1], c.variants[4]])
        let counts = Dictionary(uniqueKeysWithValues: try await c.store.keywordList().map { ($0.keyword.id, [$0.directCount, $0.inclusiveCount]) })
        #expect(counts[travel] == [2, 3] && counts[inside] == [1, 1], "direct and inclusive counts without the removed photos: \(counts)")
        // The count is what the keyword's filter displays.
        let shown = try await c.store.variantIDs(matching: LibraryQueryRequest(
            rule: LibraryRule(match: .all, rules: [.condition(.keyword(.anyOf([travel])))]))).variantIDs
        #expect(shown.count == 3)
        _ = try await S19b.move(c.store, undo: true)
        let restored = Dictionary(uniqueKeysWithValues: try await c.store.keywordList().map { ($0.keyword.id, [$0.directCount, $0.inclusiveCount]) })
        #expect(restored[travel] == [3, 5] && restored[inside] == [2, 2], "undo of the remove brings the counts back")
        try await c.store.close()
    }

    @Test("A definition command is idempotent; a stale plan (the keyword changed since) is refused")
    func definitionIdempotency() async throws {
        let c = try await S05.catalog("s19c-definition-replay", photos: 1)
        defer { c.workspace.remove() }
        let id = KeywordID()
        let definition = KeywordDefinition(subjectID: id, changes: [KeywordChange(before: nil, after: S19c.state(id, "Travel"))])
        let chunk = try S19c.definitionChunk(DescriptiveBatchKind.keywordCreate, definition, label: "Create Keyword Travel")
        let first = try await c.store.commitKeywordDefinition(chunk)
        let again = try await c.store.commitKeywordDefinition(chunk)
        let keywordRowsAfterReplay = try await S05.count(c.store, "keywords")
        #expect(again.replayed && again.sequence == first.sequence && keywordRowsAfterReplay == 1)
        let other = try S19c.definitionChunk(DescriptiveBatchKind.keywordCreate, definition, label: "Create Keyword Travel", commandID: chunk.commandID, intentSalt: "x")
        #expect(await caughtPhotoErrorAsync { _ = try await c.store.commitKeywordDefinition(other) }?.code == .invalidInput)
        // A rename planned before another rename landed.
        let planned = try await S19c.change(c.store, id, kind: DescriptiveBatchKind.keywordRename, label: "Rename") { $0.attributes.name = "Trips" }
        _ = try await c.store.commitKeywordDefinition(try await S19c.change(c.store, id, kind: DescriptiveBatchKind.keywordRename, label: "Rename") { $0.attributes.name = "Journeys" })
        #expect(await caughtPhotoErrorAsync { _ = try await c.store.commitKeywordDefinition(planned) }?.code == .invalidInput)
        #expect(try await S19c.tree(c.store).keyword(id)?.name == "Journeys")
        // A kind that does not fit its changes is refused.
        let wrongKind = try await S19c.change(c.store, id, kind: DescriptiveBatchKind.keywordMove, label: "Move") { $0.attributes.name = "X" }
        #expect(await caughtPhotoErrorAsync { _ = try await c.store.commitKeywordDefinition(wrongKind) }?.code == .invalidInput)
        try await S19c.expectVerified(c)
    }

    @Test("Templates: create, update with the expected version, name uniqueness, tombstone delete; applying one is a descriptive batch")
    func templates() async throws {
        let c = try await S05.catalog("s19c-templates", photos: 3)
        defer { c.workspace.remove() }
        let keyword = try await S19c.create(c.store, "Portfolio")
        let id = MetadataTemplateID()
        func save(_ template: MetadataTemplateID, _ name: String, _ body: MetadataTemplateBody, expected: Int?, salt: String = "") async throws -> TemplateAcknowledgement {
            try await c.store.saveTemplate(TemplateSaveCommand(
                commandID: CommandID(), intent: Data(#"{"action":"template.save","name":"\#(name)\#(salt)"}"#.utf8), templateID: template, name: name, body: body,
                expectedVersion: expected
            ))
        }
        let first = try await save(id, "© Example", try MetadataTemplateBody(fields: [.copyright: "© 2026 Example"]), expected: nil)
        #expect(first.result.version == 1)
        let second = try await save(id, "© Example", try MetadataTemplateBody(fields: [.copyright: "© 2026 Example", .creator: ""], keywords: [keyword]), expected: 1)
        #expect(second.result.version == 2)
        #expect(await caughtPhotoErrorAsync { _ = try await save(id, "© Example", try MetadataTemplateBody(fields: [.city: "X"]), expected: 1, salt: "stale") }?.code == .staleGeneration)
        let duplicate = await caughtPhotoErrorAsync { _ = try await save(MetadataTemplateID(), "© EXAMPLE", try MetadataTemplateBody(fields: [.city: "X"]), expected: nil) }
        #expect(duplicate?.code == .invalidInput && duplicate?.detail == .targetExists)
        let unknownKeyword = await caughtPhotoErrorAsync {
            _ = try await save(MetadataTemplateID(), "Other", try MetadataTemplateBody(keywords: [KeywordID()]), expected: nil)
        }
        #expect(unknownKeyword?.code == .invalidInput)
        var templates = try await c.store.metadataTemplates()
        #expect(templates.count == 1 && templates[0].version == 2 && templates[0].body.fields == [.copyright: "© 2026 Example", .creator: ""])

        // Applying it: one batch; the creator becomes explicitly empty, the keyword is added.
        let patch = try #require(try templates[0].body.patch())
        let acks = try await S19c.commit(c.store, patch, c.variants, step: DescriptiveLabels.template(templates[0].name))
        #expect(acks[0].result.items.allSatisfy { $0.status == .applied })
        #expect(try await c.store.libraryUndoState().undo?.label == "Template © Example (3 Photos)")
        let set = try await S19c.set(c.store, c.variants[1])
        #expect(set.fields == [.copyright: "© 2026 Example", .creator: ""] && set.keywords == [keyword])

        let deleted = try await c.store.deleteTemplate(TemplateDeleteCommand(
            commandID: CommandID(), intent: Data(#"{"action":"template.delete"}"#.utf8), templateID: id, expectedVersion: 2
        ))
        #expect(deleted.result.version == 2)
        templates = try await c.store.metadataTemplates()
        let templateRows = try await S05.count(c.store, "metadata_templates")
        #expect(templates.isEmpty && templateRows == 1, "a tombstone, not a removed row")
        #expect(await Self.violation(c.store, "DELETE FROM metadata_templates"))
        // The name is free again.
        _ = try await save(MetadataTemplateID(), "© Example", try MetadataTemplateBody(fields: [.copyright: "©"]), expected: nil, salt: "again")
        #expect(try await S05.count(c.store, "revisions") == 6, "templates created no revision (3 baselines + 3 applied)")
        try await S19c.expectVerified(c)
    }
}
