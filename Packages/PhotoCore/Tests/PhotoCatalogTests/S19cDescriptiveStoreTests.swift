import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// S19c descriptive batches on real catalogs created by the production factory (S19 brief
/// sections 2.4 and 6.1): recipe bytes, hash, flag, rating and label copied; tri-state fields;
/// keywords created with the change; the keyword mirror after an edit, an undo, a redo and a
/// Library undo; idempotency and `staleGeneration`; chunking. Every test ends with the
/// independent verifier (V01–V96, including V83–V86).
@Suite("S19c descriptive batches: copies, mirror, idempotency, chunks, Library undo/redo", .serialized)
struct S19cDescriptiveStoreTests {
    static func counts(_ store: GRDBCatalogStore) async throws -> [Int] {
        var result: [Int] = []
        for table in ["commands", "revisions", "batch_items", "history_events", "library_undo_entries", "keywords", "descriptive_sets", "variant_keywords"] {
            result.append(try await S05.count(store, table))
        }
        return result
    }

    @Test("A caption and two keywords on five photos: one revision each with the base's recipe bytes, hash, flag, rating and label; keywords created in the same command; mirror = heads")
    func commitCopiesEverythingElse() async throws {
        let c = try await S05.catalog("s19c-commit", photos: 5)
        defer { c.workspace.remove() }
        // Photo 0 has an edit and a rating first: both must survive the descriptive step.
        let edit = try await c.store.commitRevision(try S05.edit(c, photo: 0, base: c.photos[0].revisionID, generation: 0, hundredths: 37))
        _ = try await c.store.commitMetadataChunk(try await S05a.setChunk(c.store, .rating(try Rating(4)), [c.variants[0]]))
        let before = try await S05a.heads(c.store, c.variants)
        let travel = KeywordDraft(parentID: nil, name: "Travel")
        let places = KeywordDraft(parentID: nil, name: "Places")
        let japan = KeywordDraft(parentID: places.id, name: "Japan")
        let kyoto = KeywordDraft(parentID: japan.id, name: "Kyoto")
        let patch = try DescriptivePatch(set: [.caption: "Evening light\nover the river"], addKeywords: [travel.id, kyoto.id])
        let chunk = try await S19c.setChunk(c.store, patch, c.variants, create: [travel, places, japan, kyoto], step: "Caption and Keywords")
        let ack = try await c.store.commitDescriptiveChunk(chunk)
        #expect(!ack.replayed && ack.result.items.count == 5 && ack.result.items.allSatisfy { $0.status == .applied } && ack.result.definition == nil)

        let after = try await S19c.heads(c.store, c.variants)
        for variant in c.variants {
            let old = try #require(before[variant]), new = try #require(after[variant])
            #expect(new.generation.rawValue == old.generation.rawValue + 1)
            #expect(new.metadata == old.metadata, "flag, rating and label copied")
            #expect(new.set.fields == [.caption: "Evening light\nover the river"])
            #expect(Set(new.set.keywords) == [travel.id, kyoto.id])
            let record = try #require(try await c.store.revisionRecord(new.head))
            let base = try #require(try await c.store.revisionRecord(old.head))
            #expect(record.recipe == base.recipe && record.recipeHash == old.recipeHash && record.parentRevisionID == old.head, "recipe bytes and hash copied")
            #expect(try await S19c.mirror(c.store, variant) == [travel.id, kyoto.id], "the mirror follows the head")
        }
        #expect(after[c.variants[0]]?.metadata.rating.stars == 4)
        #expect(try await c.store.developSource(for: c.variants[0])?.recipe?.exposure.hundredths == 37, "the edit's recipe is still the head's")
        #expect(try await c.store.revisionRecord(edit.revisionID) != nil)
        // One shared set row for five photos (content-addressed).
        #expect(try await S05.count(c.store, "descriptive_sets") == 1)
        #expect(try await S05.count(c.store, "keywords", where: "deleted_sequence IS NULL") == 4)
        #expect(try await S05.count(c.store, "history_events", where: "action = 'metadata' AND label = 'Caption and Keywords (batch of 5)'") == 5)
        let state = try await c.store.libraryUndoState()
        #expect(state.undo?.batchID == chunk.header.batchID && state.undo?.label == "Caption and Keywords (5 Photos)" && state.undo?.definitionOnly == false)
        #expect(state.undo?.menuLabel == "Caption and Keywords (5 Photos)")

        // The same change again: every item unchanged, no revision, no event.
        let revisions = try await S05.count(c.store, "revisions")
        let again = try await c.store.commitDescriptiveChunk(try await S19c.setChunk(c.store, patch, c.variants, step: "Caption and Keywords"))
        #expect(again.result.items.allSatisfy { $0.status == .unchanged && $0.beforeRevision == $0.afterRevision })
        #expect(try await S05.count(c.store, "revisions") == revisions)
        try await S19c.expectVerified(c)
    }

    @Test("Every other revision path copies the descriptive set (V86); Develop undo and redo of a keyword step move the mirror")
    func otherPathsCopyAndTheMirrorFollows() async throws {
        let c = try await S05.catalog("s19c-copy", photos: 2)
        defer { c.workspace.remove() }
        let keyword = try await S19c.create(c.store, "Kyoto")
        _ = try await S19c.commit(c.store, try DescriptivePatch(set: [.title: "Kamo"], addKeywords: [keyword]), [c.variants[0]], step: "Title and Keywords")
        let tagged = try #require(try await S19c.heads(c.store, [c.variants[0]])[c.variants[0]])
        let hash = try #require(tagged.descriptiveHash)

        // An exposure edit, then a rating: both keep the set.
        let edit = try await c.store.commitRevision(try S05.edit(c, photo: 0, base: tagged.head, generation: tagged.generation.rawValue, hundredths: 50))
        _ = try await c.store.commitMetadataChunk(try await S05a.setChunk(c.store, .pick(.picked), [c.variants[0]]))
        var head = try #require(try await S19c.heads(c.store, [c.variants[0]])[c.variants[0]])
        #expect(head.descriptiveHash == hash && head.metadata.pick == .picked && head.set.fields[.title] == "Kamo")
        #expect(try await S19c.mirror(c.store, c.variants[0]) == [keyword])

        // Develop ⌘Z back over the flag and the edit keeps the set; one more undoes the keyword step.
        _ = try await c.store.moveHead(try S05.move(c, photo: 0, .undo, from: head.head, to: edit.revisionID, generation: head.generation.rawValue))
        _ = try await c.store.moveHead(try S05.move(c, photo: 0, .undo, from: edit.revisionID, to: tagged.head, generation: head.generation.rawValue + 1))
        #expect(try await S19c.mirror(c.store, c.variants[0]) == [keyword], "undoing an edit keeps the keywords")
        _ = try await c.store.moveHead(try S05.move(c, photo: 0, .undo, from: tagged.head, to: c.photos[0].revisionID, generation: head.generation.rawValue + 2))
        head = try #require(try await S19c.heads(c.store, [c.variants[0]])[c.variants[0]])
        #expect(head.set.isEmpty && head.descriptiveHash == nil)
        #expect(try await S19c.mirror(c.store, c.variants[0]).isEmpty, "the keyword step's undo empties the mirror")
        // ⇧⌘Z brings the keyword back.
        _ = try await c.store.moveHead(try S05.move(c, photo: 0, .redo, from: c.photos[0].revisionID, to: tagged.head, generation: head.generation.rawValue))
        #expect(try await S19c.mirror(c.store, c.variants[0]) == [keyword])
        #expect(try await S19c.set(c.store, c.variants[0]).fields[.title] == "Kamo")
        #expect(try await S19c.mirror(c.store, c.variants[1]).isEmpty)
        try await S19c.expectVerified(c)
    }

    @Test("The same command ID and intent returns the recorded result; another intent is invalidInput; a stale target rolls back the chunk and the keywords it would have created")
    func idempotencyAndStaleTargets() async throws {
        let c = try await S05.catalog("s19c-idempotent", photos: 3)
        defer { c.workspace.remove() }
        let draft = KeywordDraft(parentID: nil, name: "Travel")
        let patch = try DescriptivePatch(addKeywords: [draft.id])
        let chunk = try await S19c.setChunk(c.store, patch, c.variants, create: [draft], step: "Add Keyword Travel")
        let first = try await c.store.commitDescriptiveChunk(chunk)
        let committed = try await Self.counts(c.store)
        let again = try await c.store.commitDescriptiveChunk(chunk)
        #expect(again.replayed && again.sequence == first.sequence && again.result == first.result)
        #expect(try await Self.counts(c.store) == committed, "no second revision, keyword or list entry")
        let other = DescriptiveSetChunk(
            commandID: chunk.commandID, intent: Data(#"{"other":true}"#.utf8), header: chunk.header, patch: chunk.patch, chunkIndex: 0,
            eventLabel: chunk.eventLabel, targets: chunk.targets, createKeywords: chunk.createKeywords
        )
        #expect(await caughtPhotoErrorAsync { _ = try await c.store.commitDescriptiveChunk(other) }?.code == .invalidInput)

        // A stale target (generation 0 after the batch moved it) rolls back everything, the new keyword included.
        let second = KeywordDraft(parentID: nil, name: "Places")
        let fresh = try await S19c.setChunk(c.store, try DescriptivePatch(addKeywords: [second.id]), c.variants, create: [second])
        var targets = fresh.targets
        targets[1] = MetadataSetTarget(itemIndex: 1, variantID: c.variants[1], baseRevisionID: c.photos[1].revisionID, expectedGeneration: .initial,
                                       newRevisionID: RevisionID())
        let stale = DescriptiveSetChunk(
            commandID: fresh.commandID, intent: fresh.intent, header: fresh.header, patch: fresh.patch, chunkIndex: 0,
            eventLabel: fresh.eventLabel, targets: targets, createKeywords: fresh.createKeywords
        )
        #expect(await caughtPhotoErrorAsync { _ = try await c.store.commitDescriptiveChunk(stale) }?.code == .staleGeneration)
        #expect(try await Self.counts(c.store) == committed, "nothing of the stale chunk was written")

        // A header that does not name its patch, and a keyword that does not exist, are refused.
        let wrongValue = try await S19c.setChunk(c.store, try DescriptivePatch(set: [.title: "A"]), c.variants)
        let mismatched = DescriptiveSetChunk(
            commandID: wrongValue.commandID, intent: wrongValue.intent, header: wrongValue.header, patch: try DescriptivePatch(set: [.title: "B"]),
            chunkIndex: 0, eventLabel: wrongValue.eventLabel, targets: wrongValue.targets
        )
        #expect(await caughtPhotoErrorAsync { _ = try await c.store.commitDescriptiveChunk(mismatched) }?.code == .invalidInput)
        let unknown = try await S19c.setChunk(c.store, try DescriptivePatch(addKeywords: [KeywordID()]), c.variants)
        #expect(await caughtPhotoErrorAsync { _ = try await c.store.commitDescriptiveChunk(unknown) }?.code == .invalidInput)
        #expect(try await Self.counts(c.store) == committed)
        try await S19c.expectVerified(c)
    }

    @Test("A batch of seven in chunks of three: one batch row, contiguous items, each chunk its own command; a batch stopped after two chunks says so")
    func chunks() async throws {
        let c = try await S05.catalog("s19c-chunks", photos: 7)
        defer { c.workspace.remove() }
        let patch = try DescriptivePatch(set: [.copyright: "© 2026 Example"])
        let batchID = BatchID()
        // Two of three chunks, as after a crash between chunks.
        let slices = [Array(c.variants[0..<3]), Array(c.variants[3..<6]), Array(c.variants[6..<7])]
        for index in 0..<2 {
            _ = try await c.store.commitDescriptiveChunk(try await S19c.setChunk(
                c.store, patch, slices[index], batchID: batchID, chunkIndex: index, chunkCount: 3, targetCount: 7, firstIndex: index * 3,
                step: "Copyright"
            ))
        }
        var state = try await c.store.libraryUndoState()
        #expect(state.undo?.itemCount == 6 && state.undo?.targetCount == 7)
        #expect(state.undo?.menuLabel == "Copyright (7 Photos; applied to 6)", "a partial batch is never shown as complete")
        #expect(try await S19c.set(c.store, c.variants[6]).isEmpty)
        _ = try await c.store.commitDescriptiveChunk(try await S19c.setChunk(
            c.store, patch, slices[2], batchID: batchID, chunkIndex: 2, chunkCount: 3, targetCount: 7, firstIndex: 6, step: "Copyright"
        ))
        state = try await c.store.libraryUndoState()
        #expect(state.undo?.itemCount == 7 && state.undo?.menuLabel == "Copyright (7 Photos)")
        #expect(try await S05.count(c.store, "batches") == 1)
        #expect(try await S05.count(c.store, "commands", where: "kind = 'descriptive.set'") == 3)
        let indices = try await c.store.pool.read { db in try Int.fetchAll(db, sql: "SELECT item_index FROM batch_items ORDER BY item_index") }
        #expect(indices == Array(0..<7))
        try await S19c.expectVerified(c)
    }

    @Test("Library undo reverts every item and the mirror; a photo changed since is kept (conflict); redo reapplies")
    func libraryUndoRedo() async throws {
        let c = try await S05.catalog("s19c-undo", photos: 4)
        defer { c.workspace.remove() }
        let keyword = try await S19c.create(c.store, "Travel")
        _ = try await S19c.commit(c.store, try DescriptivePatch(set: [.caption: "Trip"], addKeywords: [keyword]), c.variants, step: "Caption and Keywords")
        // Photo 3 gets a rating afterwards: its head is no longer the batch's `after`.
        _ = try await c.store.commitMetadataChunk(try await S05a.setChunk(c.store, .rating(try Rating(2)), [c.variants[3]]))
        // The newest batch is the rating; undo it first, then the descriptive batch.
        _ = try await c.store.commitBatchMoveChunk(try await S19c.moveChunk(c.store, .undo))
        let undo = try await c.store.commitBatchMoveChunk(try await S19c.moveChunk(c.store, .undo))
        #expect(undo.result.items.map(\.status) == [.reverted, .reverted, .reverted, .reverted])
        for variant in c.variants {
            #expect(try await S19c.set(c.store, variant).isEmpty)
            #expect(try await S19c.mirror(c.store, variant).isEmpty)
        }
        #expect(try await c.store.libraryUndoState().redo?.label == "Caption and Keywords (4 Photos)")
        let redo = try await c.store.commitBatchMoveChunk(try await S19c.moveChunk(c.store, .redo))
        #expect(redo.result.items.allSatisfy { $0.status == .reapplied })
        for variant in c.variants {
            #expect(try await S19c.set(c.store, variant).fields[.caption] == "Trip")
            #expect(try await S19c.mirror(c.store, variant) == [keyword])
        }
        // A conflict: photo 0 gets a title after the batch; the undo keeps it and reverts the others.
        _ = try await S19c.commit(c.store, try DescriptivePatch(set: [.title: "Later"]), [c.variants[0]], step: "Title")
        // (the title batch is on top: undo it, change photo 0 in Develop instead)
        _ = try await c.store.commitBatchMoveChunk(try await S19c.moveChunk(c.store, .undo))
        let head = try #require(try await S19c.heads(c.store, [c.variants[0]])[c.variants[0]])
        _ = try await c.store.commitRevision(try S05.edit(c, photo: 0, base: head.head, generation: head.generation.rawValue, hundredths: 10))
        let conflicted = try await c.store.commitBatchMoveChunk(try await S19c.moveChunk(c.store, .undo))
        #expect(conflicted.result.items.map(\.status) == [.conflict, .reverted, .reverted, .reverted])
        #expect(try await S19c.set(c.store, c.variants[0]).fields[.caption] == "Trip", "the changed photo is kept")
        #expect(try await S19c.mirror(c.store, c.variants[0]) == [keyword])
        #expect(try await S19c.mirror(c.store, c.variants[1]).isEmpty)
        try await S19c.expectVerified(c)
    }

    @Test("An explicitly empty value, Use File Value (clear), and a set that becomes empty again (NULL, no row)")
    func explicitEmptyAndClear() async throws {
        let c = try await S05.catalog("s19c-empty", photos: 1)
        defer { c.workspace.remove() }
        let variant = c.variants[0]
        _ = try await S19c.commit(c.store, try DescriptivePatch(set: [.title: ""]), [variant], step: "Clear Title")
        var head = try #require(try await S19c.heads(c.store, [variant])[variant])
        #expect(head.set.fields == [.title: ""] && head.descriptiveHash != nil, "explicitly empty is a stored value")
        #expect(head.set.effective(.title, file: [.title: "From the file"]) == DescriptiveValue(text: "", source: .catalog))
        _ = try await S19c.commit(c.store, try DescriptivePatch(clear: [.title]), [variant], step: "Title from File")
        head = try #require(try await S19c.heads(c.store, [variant])[variant])
        #expect(head.set.isEmpty && head.descriptiveHash == nil, "the empty set is NULL on the revision")
        #expect(head.set.effective(.title, file: [.title: "From the file"]) == DescriptiveValue(text: "From the file", source: .file))
        // Clearing again changes nothing.
        let again = try await S19c.commit(c.store, try DescriptivePatch(clear: [.title]), [variant], step: "Title from File")
        #expect(again.first?.result.items.first?.status == .unchanged)
        try await S19c.expectVerified(c)
    }

    @Test("A long caption: the batch value is the patch's SHA-256 form, and the command intent holds the whole patch")
    func longPatchValue() async throws {
        let c = try await S05.catalog("s19c-long", photos: 1)
        defer { c.workspace.remove() }
        let caption = String(repeating: "写真 ", count: 660).trimmingCharacters(in: .whitespaces)
        let patch = try DescriptivePatch(set: [.caption: caption])
        let chunk = try await S19c.setChunk(c.store, patch, c.variants, step: "Caption")
        #expect(chunk.header.value.hasPrefix(#"{"sha256":""#) && chunk.header.value.utf8.count < 100)
        _ = try await c.store.commitDescriptiveChunk(chunk)
        #expect(try await S19c.set(c.store, c.variants[0]).fields[.caption] == caption)
        try await S19c.expectVerified(c)
    }
}
