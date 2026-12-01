import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// T5–T12 (S05a brief section 5.1) on real v4 catalogs created by the production factory:
/// constraints, batch commits with copied recipes, idempotency, chunking, Library undo/redo
/// with conflicts, Develop undo of a batch item, metadata copied by every other revision path
/// (V46) and recipe-hash stability. Every test ends with the independent verifier (V01–V50a).
@Suite("S05a batch store: constraints, commits, idempotency, chunks, Library undo/redo, V46, hash stability", .serialized)
struct S05aBatchStoreTests {
    static let three = MetadataValue.rating(try! Rating(3))

    static func expectVerified(_ c: S05.Catalog) async throws {
        try await c.store.close()
        let verification = try S05.verify(c.paths)
        #expect(verification.passed, "verifier: \(verification.failed) \(verification.output.prefix(1500))")
    }

    // MARK: T5

    @Test("T5: CHECK domains, cross-variant item revisions, the status/before/after CHECK, immutability, the list's UNIQUE")
    func constraints() async throws {
        let c = try await S05.catalog("s05a-constraints", photos: 2)
        defer { c.workspace.remove() }
        let ack = try await c.store.commitMetadataChunk(try await S05a.setChunk(c.store, Self.three, [c.variants[0]]))
        let batch = ack.result.batchID
        let item = try #require(ack.result.items.first)
        let other = c.photos[1]
        func violation(_ sql: String) async -> Bool {
            do {
                try await c.store.pool.write { db in try db.execute(sql: sql) }
                return false
            } catch {
                return true
            }
        }
        let revision = S05a.blobLiteral(item.afterRevision)
        let batchLiteral = S05a.blobLiteral(batch)
        // Domains (direct inserts with an otherwise valid row).
        let base = "INSERT INTO revisions(revision_id, variant_id, parent_revision, command_id, sequence, graph_version, recipe_version, recipe, recipe_hash, pick, rating, color_label) "
            + "SELECT x'00000000000040008000000000000099', variant_id, revision_id, command_id, 999, 1, 1, recipe, recipe_hash"
        #expect(await violation(base + ", 2, 0, 'none' FROM revisions WHERE revision_id = \(revision)"), "pick 2")
        #expect(await violation(base + ", 0, 6, 'none' FROM revisions WHERE revision_id = \(revision)"), "rating 6")
        #expect(await violation(base + ", 0, 0, 'orange' FROM revisions WHERE revision_id = \(revision)"), "label orange")
        #expect(await violation("INSERT INTO batches VALUES(x'00000000000040008000000000000001', 'metadata.set', 'apply', 'rating', '3', \(batchLiteral), 'selection', 1, 1, 1, 'x')"),
                "an applied batch has no source")
        #expect(await violation("INSERT INTO batches VALUES(x'00000000000040008000000000000002', 'metadata.set', 'undo', 'rating', '3', NULL, 'selection', 1, 1, 1, 'x')"),
                "an undo batch names its source")
        #expect(await violation("INSERT INTO batches VALUES(x'00000000000040008000000000000003', '', 'apply', 'rating', '3', NULL, 'selection', 1, 1, 1, 'x')"),
                "an empty kind")
        // Open but bounded tokens and value (C19-1(b)): scope ≤64 characters, value ≤1 MiB.
        #expect(await violation("INSERT INTO batches VALUES(x'00000000000040008000000000000004', 'metadata.set', 'apply', 'rating', '3', NULL, '\(String(repeating: "s", count: 65))', 1, 1, 1, 'x')"),
                "scope is a bounded token")
        #expect(await violation("INSERT INTO batches VALUES(x'00000000000040008000000000000005', 'metadata.set', 'apply', 'rating', hex(zeroblob(524289)), NULL, 'selection', 1, 1, 1, 'x')"),
                "value over 1 MiB")
        #expect(await violation("INSERT INTO batches VALUES(x'00000000000040008000000000000006', 'metadata.set', 'apply', 'rating', '', NULL, 'selection', 1, 1, 1, 'x')"),
                "empty value")
        // An item whose revisions belong to another photo (composite FK), and the status CHECK.
        let command = "(SELECT command_id FROM commands ORDER BY sequence DESC LIMIT 1)"
        #expect(await violation("INSERT INTO batch_items VALUES(\(batchLiteral), 7, \(S05a.blobLiteral(other.variantID)), \(command), 0, \(revision), \(revision), 'skipped')"),
                "cross-variant revisions")
        #expect(await violation("INSERT INTO batch_items VALUES(\(batchLiteral), 7, \(S05a.blobLiteral(c.variants[0])), \(command), 0, \(revision), \(revision), 'applied')"),
                "applied requires before ≠ after")
        #expect(await violation("INSERT INTO batch_items VALUES(\(batchLiteral), 7, \(S05a.blobLiteral(c.variants[0])), \(command), 0, \(revision), \(revision), 'bogus')"),
                "status domain")
        // Immutable and permanent.
        #expect(await violation("UPDATE batches SET label = 'changed'"))
        #expect(await violation("DELETE FROM batches"))
        #expect(await violation("UPDATE batch_items SET expected_generation = 5"))
        #expect(await violation("DELETE FROM batch_items"))
        #expect(await violation("UPDATE revisions SET rating = 5 WHERE revision_id = \(revision)"), "revisions stay immutable")
        // The generic list: (stack, position, entry_kind, entry_id); `batch` entries are validated by trigger.
        #expect(await violation("INSERT INTO library_undo_entries VALUES('redo', 0, 'batch', \(batchLiteral))"), "a batch is on one list once")
        #expect(await violation("INSERT INTO library_undo_entries VALUES('redo', 0, 'batch', x'000000000000400080000000000000aa')"),
                "a batch entry names an existing batch")
        #expect(await violation("INSERT INTO library_undo_entries VALUES('redo', 0, '', x'000000000000400080000000000000ab')"), "entry kind is a bounded token")
        #expect(await violation("INSERT INTO library_undo_entries VALUES('redo', 0, 'library_op', x'0000400080000000000000ac')"), "entry ID is 16 bytes")
        #expect(await violation("INSERT INTO library_undo_entries VALUES('pending', 0, 'library_op', x'000000000000400080000000000000ad')"), "stack domain")
        #expect(await violation("UPDATE library_undo_entries SET entry_id = x'000000000000400080000000000000ae'"),
                "a batch entry cannot be re-pointed at a missing batch")
        let foreignKeys = try await c.store.pool.read { db in try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").count }
        #expect(foreignKeys == 0)
        try await Self.expectVerified(c)
    }

    // MARK: T5b (C19-1(b): S19 needs no migration of these tables)

    @Test("T5b: a non-revision batch kind (no batch_items; 6 KB CJK value; open scope) and a non-batch undo entry fit the v4 tables; this version reports them unsupported and refuses to move them; the verifier fails them per kind")
    func nonRevisionKindsFit() async throws {
        let c = try await S05.catalog("s05a-s19-kinds", photos: 2)
        defer { c.workspace.remove() }
        _ = try await c.store.commitMetadataChunk(try await S05a.setChunk(c.store, Self.three, [c.variants[0]]))
        let membership = BatchID()
        // A descriptive patch as JSON: a 2,000-character CJK caption is ~6 KB of UTF-8.
        let caption = String(repeating: "写真説明", count: 500)
        let value = try String(decoding: JSONSerialization.data(withJSONObject: ["caption": caption, "keywords": ["k1", "k2"]], options: [.sortedKeys]),
                               as: UTF8.self)
        #expect(value.utf8.count > 6000)
        let syntheticOp = Data((0..<16).map { UInt8($0 &+ 0xA0) })
        try await c.store.pool.write { db in
            let sequence = try Int64.fetchOne(db, sql: "SELECT max(sequence) FROM commands") ?? 1
            try db.execute(
                sql: "INSERT INTO batches VALUES(?, 'collection.add', 'apply', 'collection', ?, NULL, 'collection', 2, 1, ?, 'Add to Collection (2 Photos)')",
                arguments: [StoredValues.blob(membership), value, sequence]
            )
            // A kind without revisions keeps its items in its own table keyed by batch_id
            // (a new table: no rebuild of batches, batch_items or library_undo_entries).
            try db.execute(sql: """
                CREATE TABLE s19_membership_items(
                 batch_id BLOB NOT NULL REFERENCES batches(batch_id), item_index INTEGER NOT NULL,
                 variant_id BLOB NOT NULL REFERENCES variants(variant_id), PRIMARY KEY(batch_id, item_index)) WITHOUT ROWID
                """)
            for (index, variant) in c.variants.enumerated() {
                try db.execute(sql: "INSERT INTO s19_membership_items VALUES(?, ?, ?)",
                               arguments: [StoredValues.blob(membership), index, StoredValues.blob(variant)])
            }
            try db.execute(sql: "DELETE FROM library_undo_entries WHERE stack = 'redo'")
            try db.execute(sql: "INSERT INTO library_undo_entries VALUES('undo', 1, 'batch', ?)", arguments: [StoredValues.blob(membership)])
        }
        #expect(try await S05.count(c.store, "batch_items", where: "batch_id = \(S05a.blobLiteral(membership))") == 0)
        var state = try await c.store.libraryUndoState()
        #expect(state.undo == nil && state.undoUnsupported == "batch:collection.add", "a batch kind this version cannot undo is reported, not skipped")
        #expect(try await c.store.batchItems(membership).isEmpty, "no revision items")
        // A different entry kind (S19's `library_op` rows) needs no foreign key target here.
        try await c.store.pool.write { db in
            try db.execute(sql: "INSERT INTO library_undo_entries VALUES('undo', 2, 'library_op', ?)", arguments: [syntheticOp])
        }
        state = try await c.store.libraryUndoState()
        #expect(state.undo == nil && state.undoUnsupported == "library_op", "a non-batch top entry is reported, not skipped")
        // This version never moves heads for a kind without revision items.
        let move = BatchMoveChunk(
            commandID: CommandID(), intent: try S05a.intent(BatchID(), chunk: 0, command: "batch.undo", items: []),
            header: BatchHeader(batchID: BatchID(), kind: "collection.add", role: .undo, field: "collection", value: value, sourceBatchID: membership,
                                scope: .selection, targetCount: 1, chunkCount: 1, label: "Undo Add to Collection (2 Photos)"),
            chunkIndex: 0, eventLabel: "Undo Add to Collection (2 Photos)",
            items: [BatchMoveItem(itemIndex: 0, variantID: c.variants[0], action: .skip, head: c.photos[0].revisionID,
                                  expectedGeneration: try VariantGeneration(0), target: c.photos[0].revisionID)]
        )
        await #expect(throws: PhotoError.self) { _ = try await c.store.commitBatchMoveChunk(move) }
        let foreignKeys = try await c.store.pool.read { db in try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").count }
        #expect(foreignKeys == 0)
        // The verifier checks per kind: it has no checks for these kinds yet, so it fails them
        // (V45 kind, V48 entry) rather than passing them unexamined; V07 reports the new table.
        try await c.store.close()
        let verification = try S05.verify(c.paths)
        #expect(!verification.passed)
        #expect(verification.failed.contains("V45-metadata-domains") && verification.failed.contains("V48-library-lists"), "\(verification.failed)")
        #expect(!verification.failed.contains("V47-batches") && !verification.failed.contains("V46-metadata-copied"), "\(verification.failed)")
    }

    // MARK: T6

    @Test("T6: a batch over 30 photos: one revision each with the base's recipe bytes and hash, generation +1, one metadata event, redo cleared; unchanged items create nothing")
    func commitBatch() async throws {
        let c = try await S05.catalog("s05a-commit", photos: 30)
        defer { c.workspace.remove() }
        // Photo 0 has an undone edit (a redo entry); photos 1–2 already have 3 stars.
        let edit = try await c.store.commitRevision(try S05.edit(c, photo: 0, base: c.photos[0].revisionID, generation: 0, hundredths: 25))
        _ = try await c.store.moveHead(try S05.move(c, photo: 0, .undo, from: edit.revisionID, to: c.photos[0].revisionID, generation: 1))
        _ = try await c.store.commitMetadataChunk(try await S05a.setChunk(c.store, Self.three, [c.variants[1], c.variants[2]]))
        let before = try await S05a.heads(c.store, c.variants)
        let revisionsBefore = try await S05.count(c.store, "revisions")
        let chunk = try await S05a.setChunk(c.store, Self.three, c.variants)
        let ack = try await c.store.commitMetadataChunk(chunk)
        #expect(!ack.replayed && ack.result.items.count == 30)
        #expect(ack.result.items.filter { $0.status == .unchanged }.map(\.variantID) == [c.variants[1], c.variants[2]])
        #expect(try await S05.count(c.store, "revisions") == revisionsBefore + 28, "unchanged items create no revision")
        let after = try await S05a.heads(c.store, c.variants)
        for (index, variant) in c.variants.enumerated() {
            let old = try #require(before[variant]), new = try #require(after[variant])
            #expect(new.metadata.rating.stars == 3)
            #expect(new.recipeHash == old.recipeHash, "recipe hash copied (no render invalidation)")
            if index == 1 || index == 2 {
                #expect(new.head == old.head && new.generation == old.generation)
            } else {
                #expect(new.generation.rawValue == old.generation.rawValue + 1)
                let record = try #require(try await c.store.revisionRecord(new.head))
                let base = try #require(try await c.store.revisionRecord(old.head))
                #expect(record.recipe == base.recipe && record.parentRevisionID == old.head)
            }
        }
        #expect(after[c.variants[0]]?.redoTop == nil, "a metadata revision is a branch point: redo cleared")
        let events = try await S05.count(c.store, "history_events", where: "action = 'metadata' AND label = 'Rating 3 Stars (batch of 30)'")
        #expect(events == 28)
        let state = try await c.store.libraryUndoState()
        #expect(state.undo?.batchID == chunk.header.batchID && state.undo?.label == "Rating 3 Stars (30 Photos)" && state.redo == nil)
        try await Self.expectVerified(c)
    }

    // MARK: T7

    @Test("T7: the same ID and intent returns the recorded result; another intent is invalidInput; a stale target rolls back the chunk")
    func idempotency() async throws {
        let c = try await S05.catalog("s05a-idempotent", photos: 3)
        defer { c.workspace.remove() }
        let chunk = try await S05a.setChunk(c.store, .pick(.picked), c.variants)
        let first = try await c.store.commitMetadataChunk(chunk)
        let counts = { () async throws -> [Int] in
            [try await S05.count(c.store, "commands"), try await S05.count(c.store, "revisions"), try await S05.count(c.store, "batch_items"),
             try await S05.count(c.store, "history_events"), try await S05.count(c.store, "library_undo_entries")]
        }
        let committed = try await counts()
        let again = try await c.store.commitMetadataChunk(chunk)
        #expect(again.replayed && again.sequence == first.sequence && again.result == first.result)
        #expect(try await counts() == committed, "no second revision")
        let other = try await S05a.setChunk(c.store, .pick(.rejected), c.variants, commandID: chunk.commandID, intentSalt: "-other")
        #expect(await caughtPhotoErrorAsync { _ = try await c.store.commitMetadataChunk(other) }?.code == .invalidInput)
        // A stale target (expected generation 0 after the batch moved it) rolls back everything.
        let fresh = try await S05a.setChunk(c.store, .colorLabel(.green), c.variants)
        var targets = fresh.targets
        targets[1] = MetadataSetTarget(itemIndex: targets[1].itemIndex, variantID: targets[1].variantID, baseRevisionID: c.photos[1].revisionID,
                                       expectedGeneration: .initial, newRevisionID: RevisionID())
        let stale = MetadataSetChunk(commandID: fresh.commandID, intent: fresh.intent, header: fresh.header, value: fresh.value,
                                     chunkIndex: 0, eventLabel: fresh.eventLabel, targets: targets)
        #expect(await caughtPhotoErrorAsync { _ = try await c.store.commitMetadataChunk(stale) }?.code == .staleGeneration)
        #expect(try await counts() == committed, "nothing of the stale chunk was written")
        #expect(try await S05a.metadata(c.store, c.variants[0]).colorLabel == ColorLabel.none)
        try await Self.expectVerified(c)
    }

    // MARK: T8

    @Test("T8: chunk size 4 over 10 photos: three commands, one batch row, one list entry; a failure in chunk 2 keeps chunks 0–1")
    func chunking() async throws {
        let c = try await S05.catalog("s05a-chunks", photos: 10)
        defer { c.workspace.remove() }
        let chunks = try await S05a.setChunks(c.store, .colorLabel(.yellow), c.variants, size: 4)
        #expect(chunks.count == 3)
        for chunk in chunks { _ = try await c.store.commitMetadataChunk(chunk) }
        #expect(try await S05.count(c.store, "commands", where: "kind = 'metadata.set'") == 3)
        #expect(try await S05.count(c.store, "batches") == 1)
        #expect(try await S05.count(c.store, "library_undo_entries") == 1)
        #expect(try await S05.count(c.store, "batch_items") == 10)
        // A second batch whose third chunk fails (its base moved): chunks 0–1 stay committed.
        let second = try await S05a.setChunks(c.store, .pick(.rejected), c.variants, size: 4)
        _ = try await c.store.commitMetadataChunk(second[0])
        _ = try await c.store.commitMetadataChunk(second[1])
        var targets = second[2].targets
        targets[0] = MetadataSetTarget(itemIndex: targets[0].itemIndex, variantID: targets[0].variantID, baseRevisionID: targets[0].baseRevisionID,
                                       expectedGeneration: try VariantGeneration(targets[0].expectedGeneration.rawValue + 7), newRevisionID: RevisionID())
        let failing = MetadataSetChunk(commandID: second[2].commandID, intent: second[2].intent, header: second[2].header, value: second[2].value,
                                       chunkIndex: 2, eventLabel: second[2].eventLabel, targets: targets)
        #expect(await caughtPhotoErrorAsync { _ = try await c.store.commitMetadataChunk(failing) }?.code == .staleGeneration)
        let items = try await c.store.batchItems(second[0].header.batchID)
        #expect(items.count == 8 && items.map(\.itemIndex) == Array(0..<8), "applied to 8 of 10")
        let state = try await c.store.libraryUndoState()
        #expect(state.undo?.itemCount == 8 && state.undo?.targetCount == 10 && state.undo?.menuLabel == "Flag Rejected (10 Photos; applied to 8)")
        // A chunk of a batch whose first chunk is missing is refused.
        let orphan = try await S05a.setChunk(c.store, .pick(.picked), [c.variants[0]], chunkIndex: 1, chunkCount: 2, targetCount: 2)
        #expect(await caughtPhotoErrorAsync { _ = try await c.store.commitMetadataChunk(orphan) }?.code == .invalidInput)
        try await Self.expectVerified(c)
    }

    // MARK: T9 / T10

    @Test("T9/T10: Library undo reverts, skips a photo already undone in Develop, keeps a changed photo (conflict); redo reapplies; lists persist")
    func libraryUndoRedo() async throws {
        let c = try await S05.catalog("s05a-library-undo", photos: 4)
        defer { c.workspace.remove() }
        // Photo 3 already has 3 stars (unchanged in the batch).
        _ = try await c.store.commitMetadataChunk(try await S05a.setChunk(c.store, Self.three, [c.variants[3]]))
        let set = try await c.store.commitMetadataChunk(try await S05a.setChunk(c.store, Self.three, c.variants))
        let items = set.result.items
        // Photo 1: Develop ⌘Z of its rating step (T10). Photo 2: an Exposure edit on top (conflict).
        _ = try await c.store.moveHead(try S05.move(c, photo: 1, .undo, from: items[1].afterRevision, to: items[1].beforeRevision, generation: 1))
        let edit = try await c.store.commitRevision(try S05.edit(c, photo: 2, base: items[2].afterRevision, generation: 1, hundredths: 40))
        #expect(try await S05a.metadata(c.store, c.variants[2]).rating.stars == 3, "V46: the edit copied the rating")

        let undo = try await c.store.commitBatchMoveChunk(try await S05a.moveChunk(c.store, .undo))
        #expect(undo.result.items.map(\.status) == [.reverted, .skipped, .conflict, .skipped])
        #expect(try await S05a.metadata(c.store, c.variants[0]).rating.stars == 0)
        #expect(try await S05a.metadata(c.store, c.variants[2]).rating.stars == 3)
        #expect(try await c.store.historyState(for: c.variants[2]).head == edit.revisionID, "a conflict is never overwritten")
        var state = try await c.store.libraryUndoState()
        #expect(state.redo?.batchID == set.result.batchID && state.undo?.label == "Rating 3 Stars (1 Photo)")
        // The undo is one step in photo 0's own history (Develop ⌘Z/⇧⌘Z see it).
        #expect(try await c.store.historyState(for: c.variants[0]).redo?.target == items[0].afterRevision)

        // The lists persist across reopen; redo reapplies photos 0 and 1 (its redo top is the batch's after).
        try await c.store.close()
        let reopened = try #require(try await GRDBCatalogStoreFactory().openCatalog(in: c.paths, request: .writable, lease: c.lease) as? GRDBCatalogStore)
        state = try await reopened.libraryUndoState()
        #expect(state.redo?.batchID == set.result.batchID)
        let redo = try await reopened.commitBatchMoveChunk(try await S05a.moveChunk(reopened, .redo))
        #expect(redo.result.items.map(\.status) == [.reapplied, .reapplied, .conflict, .skipped])
        #expect(try await S05a.metadata(reopened, c.variants[1]).rating.stars == 3)
        state = try await reopened.libraryUndoState()
        #expect(state.undo?.batchID == set.result.batchID && state.redo == nil)
        // Undo again, then a new batch clears the redo list.
        _ = try await reopened.commitBatchMoveChunk(try await S05a.moveChunk(reopened, .undo))
        #expect(try await reopened.libraryUndoState().redo != nil)
        _ = try await reopened.commitMetadataChunk(try await S05a.setChunk(reopened, .pick(.picked), [c.variants[0]]))
        #expect(try await reopened.libraryUndoState().redo == nil)
        // A redo with an empty list, and an undo of a batch that is not on top, are refused.
        let wrong = try await S05a.moveChunk(reopened, .undo)
        let notTop = BatchMoveChunk(
            commandID: CommandID(), intent: wrong.intent, header: BatchHeader(
                batchID: BatchID(), kind: wrong.header.kind, role: .undo, field: "rating", value: "3", sourceBatchID: set.result.batchID,
                scope: .selection, targetCount: 1, chunkCount: 1, label: "Undo"), chunkIndex: 0, eventLabel: "Undo", items: [wrong.items[0]]
        )
        #expect(await caughtPhotoErrorAsync { _ = try await reopened.commitBatchMoveChunk(notTop) }?.code == .invalidInput)
        try await reopened.close()
        let verification = try S05.verify(c.paths)
        #expect(verification.passed, "verifier: \(verification.failed) \(verification.output.prefix(1500))")
    }

    @Test("A plan that no longer matches the catalog is refused (staleGeneration or invalidInput); nothing is written")
    func movePlanMustMatch() async throws {
        let c = try await S05.catalog("s05a-move-plan", photos: 2)
        defer { c.workspace.remove() }
        _ = try await c.store.commitMetadataChunk(try await S05a.setChunk(c.store, .colorLabel(.purple), c.variants))
        let plan = try await S05a.moveChunk(c.store, .undo)
        var items = plan.items
        items[0] = BatchMoveItem(itemIndex: items[0].itemIndex, variantID: items[0].variantID, action: .conflict, head: items[0].head,
                                 expectedGeneration: items[0].expectedGeneration, target: items[0].head)
        let mismatched = BatchMoveChunk(commandID: plan.commandID, intent: plan.intent, header: plan.header, chunkIndex: 0,
                                        eventLabel: plan.eventLabel, items: items)
        let commands = try await S05.count(c.store, "commands")
        #expect(await caughtPhotoErrorAsync { _ = try await c.store.commitBatchMoveChunk(mismatched) }?.code == .invalidInput)
        #expect(try await S05.count(c.store, "commands") == commands)
        #expect(try await c.store.libraryUndoState().redo == nil, "the list did not move")
        try await Self.expectVerified(c)
    }

    // MARK: T11

    @Test("T11 (V46): edit, recover and snapshot.apply copy the head's flag, rating and label")
    func metadataCopiedByOtherPaths() async throws {
        let c = try await S05.catalog("s05a-copy", photos: 1)
        defer { c.workspace.remove() }
        let photo = c.photos[0]
        _ = try await c.store.commitMetadataChunk(try await S05a.setChunk(c.store, Self.three, [photo.variantID]))
        _ = try await c.store.commitMetadataChunk(try await S05a.setChunk(c.store, .colorLabel(.red), [photo.variantID]))
        var state = try await c.store.historyState(for: photo.variantID)
        let expected = PhotoMetadata(pick: .unflagged, rating: try Rating(3), colorLabel: .red)
        #expect(state.headMetadata == expected)
        let edit = try await c.store.commitRevision(try S05.edit(c, photo: 0, base: state.head, generation: state.generation.rawValue, hundredths: 30))
        #expect(try await c.store.revisionRecord(edit.revisionID)?.metadata == expected, "an exposure edit after rating 3 keeps 3")
        // A snapshot of the edited revision, then a flag change, then apply: the head's flag stays.
        let snapshot = try await c.store.createSnapshot(SnapshotCreate(
            commandID: CommandID(), intent: Data(#"{"s":1}"#.utf8), snapshotID: SnapshotID(), variantID: photo.variantID, revisionID: edit.revisionID,
            name: "Before flag"))
        _ = try await c.store.commitMetadataChunk(try await S05a.setChunk(c.store, .pick(.picked), [photo.variantID]))
        state = try await c.store.historyState(for: photo.variantID)
        let applied = try await c.store.applySnapshot(SnapshotApply(
            commandID: CommandID(), intent: Data(#"{"a":1}"#.utf8), snapshotID: snapshot.snapshotID, variantID: photo.variantID,
            baseRevisionID: state.head, expectedGeneration: state.generation, newRevisionID: RevisionID(), historyEventID: HistoryEventID()))
        #expect(try await c.store.revisionRecord(applied.revisionID)?.metadata.pick == .picked, "snapshot.apply keeps the head's flag")
        state = try await c.store.historyState(for: photo.variantID)
        let recovered = try await c.store.commitRevision(try S05.edit(c, photo: 0, base: state.head, generation: state.generation.rawValue,
                                                                       hundredths: -20, action: .recover))
        #expect(try await c.store.revisionRecord(recovered.revisionID)?.metadata == PhotoMetadata(pick: .picked, rating: try Rating(3), colorLabel: .red))
        // A metadata value through the generic revision path without the metadata action is refused.
        var misuse = try S05.edit(c, photo: 0, base: recovered.revisionID, generation: state.generation.rawValue + 1, hundredths: 10)
        misuse = RevisionCommit(commandID: misuse.commandID, kind: misuse.kind, intent: misuse.intent, variantID: misuse.variantID,
                                baseRevisionID: misuse.baseRevisionID, expectedGeneration: misuse.expectedGeneration, newRevisionID: misuse.newRevisionID,
                                historyEventID: misuse.historyEventID, action: .edit, label: misuse.label, recipe: misuse.recipe,
                                recipeHash: misuse.recipeHash, metadata: .unmarked)
        #expect(await caughtPhotoErrorAsync { _ = try await c.store.commitRevision(misuse) }?.code == .invalidInput)
        try await Self.expectVerified(c)
    }

    // MARK: T12

    @Test("T12: thumbnail and preview keys (descriptor and Develop head recipe hashes) are unchanged by metadata commands and their undo")
    func recipeHashStable() async throws {
        let c = try await S05.catalog("s05a-hash", photos: 2)
        defer { c.workspace.remove() }
        let edit = try await c.store.commitRevision(try S05.edit(c, photo: 0, base: c.photos[0].revisionID, generation: 0, hundredths: 55))
        let descriptorsBefore = try await c.store.variantDescriptors(for: c.variants)
        let developBefore = try #require(try await c.store.developSource(for: c.variants[0]))
        _ = try await c.store.commitMetadataChunk(try await S05a.setChunk(c.store, .rating(try Rating(5)), c.variants))
        _ = try await c.store.commitMetadataChunk(try await S05a.setChunk(c.store, .pick(.rejected), c.variants))
        let rated = try await c.store.variantDescriptors(for: c.variants)
        let developRated = try #require(try await c.store.developSource(for: c.variants[0]))
        #expect(Set(rated.map(\.headRecipeHash)) == Set(descriptorsBefore.map(\.headRecipeHash)))
        #expect(rated.allSatisfy { $0.metadata == PhotoMetadata(pick: .rejected, rating: try! Rating(5)) }, "descriptors carry the Saved metadata")
        #expect(developRated.headRecipeHash == developBefore.headRecipeHash && developRated.headRevisionID != edit.revisionID)
        #expect(developRated.metadata.rating.stars == 5 && developRated.recipe == developBefore.recipe)
        _ = try await c.store.commitBatchMoveChunk(try await S05a.moveChunk(c.store, .undo))
        let undone = try await c.store.variantDescriptors(for: c.variants)
        #expect(Set(undone.map(\.headRecipeHash)) == Set(descriptorsBefore.map(\.headRecipeHash)))
        #expect(undone.allSatisfy { $0.metadata.pick == .unflagged && $0.metadata.rating.stars == 5 })
        try await Self.expectVerified(c)
    }
}
