import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// S19b store tests (S19 brief sections 2.3, 4 and 6.1; acceptance B1–B4, B6): collections, sets
/// and smart collections; membership in chunks with idempotent replay; the quick and target
/// collections; Remove from Catalog tombstones; and the one generic Library undo list shared
/// with S05a's batches. Every scenario ends with the independent verifier (V80–V82, V87, V93).
@Suite("S19b collections, Library ops and the generic Library undo list", .serialized)
struct S19bCollectionStoreTests {
    static func expectVerified(_ c: S05.Catalog, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await c.store.close()
        let verification = try S05.verify(c.paths)
        #expect(verification.passed, "verifier: \(verification.failed) \(verification.output.prefix(1200))", sourceLocation: sourceLocation)
    }

    // MARK: Schema

    @Test("A new catalog is schema 8 with the collection and folder stores; the v8 constraints hold")
    func schemaAndConstraints() async throws {
        let c = try await S19a.catalog("s19b-constraints", photos: 4)
        defer { c.workspace.remove() }
        #expect(c.store.summary.schemaVersion.rawValue == CurrentSchema.version && c.store.collectionStore != nil && c.store.folderStore != nil)
        let best = try await S19b.create(c.store, .manual, "Best", variants: [c.variants[0]])
        let literal = S05a.blobLiteral(best)
        let variant = S05a.blobLiteral(c.variants[1])
        func violation(_ sql: String) async -> Bool {
            do {
                try await c.store.pool.write { db in try db.execute(sql: sql) }
                return false
            } catch {
                return true
            }
        }
        let command = "(SELECT command_id FROM commands ORDER BY sequence DESC LIMIT 1)"
        #expect(await violation("INSERT INTO collections VALUES(randomblob(16), 'album', NULL, 'x', 'x', NULL, NULL, NULL, 1, NULL)"), "kind domain")
        #expect(await violation("INSERT INTO collections VALUES(randomblob(16), 'manual', NULL, 'BEST', 'best', NULL, NULL, NULL, 1, NULL)"),
                "live siblings are unique by key")
        #expect(await violation("INSERT INTO collections VALUES(randomblob(16), 'smart', NULL, 's', 's', NULL, NULL, NULL, 1, NULL)"),
                "a smart collection stores a rule")
        #expect(await violation("INSERT INTO collections VALUES(randomblob(16), 'manual', NULL, 'm', 'm', x'7b7d', 1, zeroblob(32), 1, NULL)"),
                "only a smart collection stores a rule")
        #expect(await violation("INSERT INTO collections VALUES(randomblob(16), 'quick', \(literal), 'q', 'q', NULL, NULL, NULL, 1, NULL)"),
                "the quick collection is at the top level")
        #expect(await violation("INSERT INTO collection_members VALUES(\(literal), \(variant), 0, 1)"), "positions are unique in a collection")
        #expect(await violation("INSERT INTO collection_members VALUES(\(literal), randomblob(16), 5, 1)"), "a member is a variant")
        #expect(await violation("UPDATE library_ops SET label = 'changed'"), "ops are immutable")
        #expect(await violation("DELETE FROM library_ops"), "ops are permanent")
        #expect(await violation("UPDATE library_op_items SET status = 'unchanged'"))
        #expect(await violation("DELETE FROM library_op_items"))
        #expect(await violation("INSERT INTO library_ops VALUES(randomblob(16), \(command), 'collection.add', NULL, x'7b7d', 0, NULL, 'x')"),
                "one op per command")
        #expect(await violation("INSERT INTO library_undo_entries VALUES('undo', 0, 'op', randomblob(16))"), "positions are unique in a list")
        #expect(await violation("INSERT INTO library_settings VALUES(2, NULL)"), "one settings row")
        #expect(await violation("INSERT INTO removed_variants VALUES(\(variant), randomblob(16))"), "a tombstone names an op")
        let foreignKeys = try await c.store.pool.read { db in try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").count }
        #expect(foreignKeys == 0)
        try await Self.expectVerified(c)
    }

    // MARK: B1 definitions

    @Test("B1: sets, collections and smart collections are created with validated names, parents and rules; the snapshot shows them with counts")
    func createAndSnapshot() async throws {
        let c = try await S19a.catalog("s19b-create", photos: 12)
        defer { c.workspace.remove() }
        try await S19a.mark(c)
        let before = try await S19b.historyCounts(c.store)
        let trips = try await S19b.create(c.store, .set, "Trips")
        let best = try await S19b.create(c.store, .manual, "Best", parent: trips, variants: Array(c.variants[0..<5]))
        let threeStars = S19b.rule(.rating(.atLeast, try Rating(3)))
        let smart = try await S19b.create(c.store, .smart, "Three Stars", rule: threeStars)
        let snapshot = try await c.store.collectionsSnapshot()
        #expect(snapshot.collections.count == 3 && snapshot.quickCollectionID == nil && snapshot.targetID == nil)
        #expect(snapshot.allPhotographsCount == 12 && snapshot.previousImportCount == 12)
        #expect(snapshot.collection(trips)?.photoCount == 5 && snapshot.collection(best)?.photoCount == 5, "a set counts what is inside it")
        #expect(snapshot.collection(best)?.parentID == trips)
        let rows = try await S19a.rows(c.store)
        let expected = rows.filter { $0.rating >= 3 }.count
        #expect(expected > 0 && snapshot.collection(smart)?.photoCount == expected && snapshot.collection(smart)?.ruleState == .readable)
        #expect(snapshot.collection(smart)?.rule == threeStars)

        // Refusals: nothing is written, and the reason is typed.
        let count = try await S05.count(c.store, "commands")
        let duplicate = await caughtPhotoErrorAsync { _ = try await S19b.create(c.store, .manual, "best", parent: trips) }
        #expect(duplicate?.code == .invalidInput && duplicate?.detail == .targetExists, "the same name key under the same set")
        _ = try await S19b.create(c.store, .manual, "Best")  // the same name elsewhere is fine
        #expect(await caughtPhotoErrorAsync { _ = try await S19b.create(c.store, .manual, "Inside", parent: best) }?.code == .invalidInput,
                "only a set holds collections")
        #expect(await caughtPhotoErrorAsync { _ = try await S19b.create(c.store, .manual, " padded ") }?.code == .invalidInput, "names are stored normalized")
        #expect(await caughtPhotoErrorAsync { _ = try await S19b.create(c.store, .smart, "No Rule") }?.code == .invalidInput)
        #expect(await caughtPhotoErrorAsync { _ = try await S19b.create(c.store, .set, "With Photos", variants: [c.variants[0]]) }?.code == .invalidInput)
        var hostile = LibraryOpPayload(collection: CollectionID())
        hostile.kind = .smart
        hostile.name = "Hostile"
        hostile.rule = Data(#"{"v":1,"match":"all","rules":[]}"#.utf8)  // valid JSON, not the canonical bytes
        #expect(await caughtPhotoErrorAsync { try await S19b.commit(c.store, LibraryOpKind.collectionCreate, hostile) }?.code == .invalidInput,
                "a rule is stored only as canonical bytes the strict decoder accepts")
        hostile.rule = Data(#"{"match":"all","rules":[{"field":"collection","op":"in","value":["0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0"]}],"v":1}"#.utf8)
        #expect(await caughtPhotoErrorAsync { try await S19b.commit(c.store, LibraryOpKind.collectionCreate, hostile) }?.code == .invalidInput,
                "a rule this build cannot evaluate is never stored")
        #expect(try await S05.count(c.store, "commands") == count + 1, "only the one accepted create wrote a command")
        #expect(try await S19b.historyCounts(c.store) == before, "organization never creates a revision or history event (V96)")
        try await Self.expectVerified(c)
    }

    // MARK: B1 membership

    @Test("B1: add and remove in chunks; statuses, positions, replay with the same command, refusal of another intent; membership survives reopen")
    func membershipInChunks() async throws {
        let c = try await S19a.catalog("s19b-members", photos: 70)
        defer { c.workspace.remove() }
        let best = try await S19b.create(c.store, .manual, "Best", variants: Array(c.variants[0..<10]))
        let chunks = try S19b.chunks(LibraryOpKind.collectionAdd, LibraryOpPayload(collection: best), variants: Array(c.variants[5..<65]), size: 25)
        #expect(chunks.count == 3 && chunks.map(\.targets.count) == [25, 25, 10])
        // A later chunk needs the first.
        #expect(await caughtPhotoErrorAsync { _ = try await c.store.commitLibraryOpChunk(chunks[1]) }?.code == .invalidInput)
        var acknowledgements: [LibraryOpAcknowledgement] = []
        for chunk in chunks { acknowledgements.append(try await c.store.commitLibraryOpChunk(chunk)) }
        let statuses = S19b.statuses(acknowledgements)
        #expect(statuses.filter { $0 == .unchanged }.count == 5 && statuses.filter { $0 == .applied }.count == 55)
        #expect(acknowledgements.map(\.sequence.rawValue) == acknowledgements.map(\.sequence.rawValue).sorted(), "one sequence per chunk, in order")
        #expect(try await c.store.collectionMembers(best) == Array(c.variants[0..<65]), "append order")
        let stored = try await S19b.storedMembers(c.store, best)
        #expect(stored.map(\.1) == Array(0..<65).map(Int64.init), "positions are contiguous for appended members")

        // Replay: the same command and intent returns the recorded outcome and writes nothing.
        let commands = try await S05.count(c.store, "commands")
        let replayed = try await c.store.commitLibraryOpChunk(chunks[2])
        #expect(replayed.replayed && replayed.result == acknowledgements[2].result && replayed.sequence == acknowledgements[2].sequence)
        #expect(try await S05.count(c.store, "commands") == commands)
        #expect(try await S05.count(c.store, "collection_members") == 65)
        // The same command ID with another intent is refused.
        let other = try S19b.chunks(LibraryOpKind.collectionAdd, LibraryOpPayload(collection: best), variants: [c.variants[66]], salt: "other")[0]
        let reused = LibraryOpChunk(commandID: chunks[0].commandID, intent: other.intent, header: other.header, chunkIndex: 0, targets: other.targets)
        #expect(await caughtPhotoErrorAsync { _ = try await c.store.commitLibraryOpChunk(reused) }?.code == .invalidInput)

        let removed = try await S19b.remove(c.store, [c.variants[1], c.variants[69], c.variants[3]], from: best)
        #expect(S19b.statuses(removed) == [.applied, .unchanged, .applied], "a photo that is not a member is unchanged")
        #expect(try await c.store.members(among: Array(c.variants[0..<6]), of: best) == Set([c.variants[0], c.variants[2], c.variants[4], c.variants[5]]))
        // A photo that is not in the catalog, a set and a smart collection take no members.
        #expect(await caughtPhotoErrorAsync { _ = try await S19b.add(c.store, [VariantID()], to: best) }?.code == .invalidInput)
        let set = try await S19b.create(c.store, .set, "Set")
        #expect(await caughtPhotoErrorAsync { _ = try await S19b.add(c.store, [c.variants[0]], to: set) }?.code == .invalidInput)

        // Membership is catalog data: it survives a reopen.
        try await c.store.close()
        let reopened = try #require(try await GRDBCatalogStoreFactory().openCatalog(in: c.paths, request: .writable, lease: c.lease) as? GRDBCatalogStore)
        #expect(try await reopened.collectionMembers(best).count == 63)
        #expect(try await reopened.collectionsSnapshot().collection(best)?.photoCount == 63)
        try await reopened.close()
        let verification = try S05.verify(c.paths)
        #expect(verification.passed, "verifier: \(verification.failed) \(verification.output.prefix(1200))")
    }

    // MARK: B3 quick and target

    @Test("B3: exactly one quick collection, created by the first add to it; the target is a collection or none")
    func quickAndTarget() async throws {
        let c = try await S19a.catalog("s19b-quick", photos: 8)
        defer { c.workspace.remove() }
        let quick = CollectionID()
        #expect(await caughtPhotoErrorAsync { _ = try await S19b.add(c.store, [c.variants[0]], to: quick) }?.code == .invalidInput,
                "an unknown collection is not created by accident")
        let added = try await S19b.add(c.store, Array(c.variants[0..<3]), to: quick, quick: true)
        #expect(S19b.statuses(added) == [.applied, .applied, .applied])
        var snapshot = try await c.store.collectionsSnapshot()
        #expect(snapshot.quickCollectionID == quick && snapshot.quickCount == 3 && snapshot.collections.isEmpty, "the quick collection is not listed among collections")
        #expect(await caughtPhotoErrorAsync { _ = try await S19b.add(c.store, [c.variants[4]], to: CollectionID(), quick: true) }?.code == .invalidInput,
                "there is one quick collection")
        #expect(Set(try await c.store.variantIDs(matching: LibraryQueryRequest(source: .quickCollection)).variantIDs) == Set(c.variants[0..<3]))

        let best = try await S19b.create(c.store, .manual, "Best")
        var target = LibraryOpPayload(collection: best)
        target.target = best
        let lists = try await S19b.lists(c.store)
        #expect(try await S19b.commit(c.store, LibraryOpKind.collectionSetTarget, target).first?.result.outcome == .applied)
        snapshot = try await c.store.collectionsSnapshot()
        #expect(snapshot.targetID == best && snapshot.targetName == "Best")
        #expect(try await S19b.lists(c.store) == lists, "setting the target is not an undo step")
        var bad = LibraryOpPayload(collection: quick)
        bad.target = quick
        #expect(await caughtPhotoErrorAsync { try await S19b.commit(c.store, LibraryOpKind.collectionSetTarget, bad) }?.code == .invalidInput,
                "the quick collection is the target when none is stored")
        try await S19b.commit(c.store, LibraryOpKind.collectionSetTarget, LibraryOpPayload())
        #expect(try await c.store.collectionsSnapshot().targetID == nil)

        // Clear (⌘⇧B) is a removal of the frozen member list, one undo step.
        let members = try await c.store.collectionMembers(quick)
        let cleared = try await S19b.commit(c.store, LibraryOpKind.collectionClear, LibraryOpPayload(collection: quick), variants: members)
        #expect(S19b.statuses(cleared) == [.applied, .applied, .applied])
        #expect(try await c.store.collectionsSnapshot().quickCount == 0)
        #expect(S19b.statuses(try await S19b.move(c.store, undo: true)) == [.reverted, .reverted, .reverted])
        #expect(try await S19b.storedMembers(c.store, quick).map(\.1) == [0, 1, 2], "undo restores the old positions")
        try await Self.expectVerified(c)
    }

    // MARK: B6 one undo list

    @Test("B6: add, remove and their Library undo/redo; a new op clears redo; only the top of the list can be undone")
    func undoRedoMembership() async throws {
        let c = try await S19a.catalog("s19b-undo", photos: 20)
        defer { c.workspace.remove() }
        let best = try await S19b.create(c.store, .manual, "Best", variants: Array(c.variants[0..<4]))
        _ = try await S19b.add(c.store, Array(c.variants[2..<8]), to: best)
        #expect(try await c.store.collectionMembers(best).count == 8)
        var tops = try await c.store.libraryUndoTops()
        guard case .op(let top)? = tops.undo else { Issue.record("an op is on top"); return }
        #expect(top.kind == LibraryOpKind.collectionAdd && top.targetCount == 6 && top.itemCount == 6 && tops.redo == nil)

        let undone = try await S19b.move(c.store, undo: true, size: 4)
        #expect(undone.count == 2, "the undo is chunked like the op")
        #expect(S19b.statuses(undone) == [.skipped, .skipped, .reverted, .reverted, .reverted, .reverted], "photos the add did not change are skipped")
        #expect(try await c.store.collectionMembers(best) == Array(c.variants[0..<4]))
        tops = try await c.store.libraryUndoTops()
        guard case .op(let redoTop)? = tops.redo, case .op(let create)? = tops.undo else { Issue.record("redo and undo tops"); return }
        #expect(redoTop.opID == top.opID && create.kind == LibraryOpKind.collectionCreate)

        // Only the top of a list moves: an undo that names another source is refused.
        let wrong = try S19b.chunks(LibraryOpKind.undo, variants: [], source: top.opID, label: "Undo")
        #expect(await caughtPhotoErrorAsync { _ = try await c.store.commitLibraryOpChunk(wrong[0]) }?.code == .invalidInput)

        let redone = try await S19b.move(c.store, undo: false)
        #expect(S19b.statuses(redone) == [.skipped, .skipped, .reapplied, .reapplied, .reapplied, .reapplied])
        #expect(try await c.store.collectionMembers(best).count == 8)

        // A member someone removed meanwhile is skipped by the undo of the add; nothing is forced.
        _ = try await S19b.move(c.store, undo: true)
        _ = try await S19b.move(c.store, undo: false)
        let removal = try await S19b.remove(c.store, [c.variants[7]], from: best)
        #expect(S19b.statuses(removal) == [.applied])
        #expect(try await c.store.libraryUndoTops().redo == nil, "an applied op clears the redo list")
        #expect(S19b.statuses(try await S19b.move(c.store, undo: true)) == [.reverted])
        #expect(try await S19b.storedMembers(c.store, best).last?.1 == 7, "the removed member returns at its old position")
        #expect(try await S19b.lists(c.store) == ["undo:op", "undo:op", "redo:op"])
        try await Self.expectVerified(c)
    }

    @Test("B6: one list for batches and ops: a rating batch and a collection op are undone in the order they were made")
    func oneListWithBatches() async throws {
        let c = try await S19a.catalog("s19b-one-list", photos: 6)
        defer { c.workspace.remove() }
        _ = try await c.store.commitMetadataChunk(try await S05a.setChunk(c.store, .rating(try Rating(4)), Array(c.variants[0..<3])))
        let best = try await S19b.create(c.store, .manual, "Best", variants: [c.variants[0]])
        _ = try await c.store.commitMetadataChunk(try await S05a.setChunk(c.store, .pick(.picked), [c.variants[1]]))
        #expect(try await S19b.lists(c.store) == ["undo:batch", "undo:op", "undo:batch"])

        // Top: the flag batch (S05a path). The batch API sees it; the op is beneath it.
        var tops = try await c.store.libraryUndoTops()
        guard case .batch(let flag)? = tops.undo else { Issue.record("the flag batch is on top"); return }
        #expect(flag.field == MetadataField.pick.rawValue)
        #expect(try await c.store.libraryUndoState().undo?.batchID == flag.batchID)
        _ = try await c.store.commitBatchMoveChunk(try await S05a.moveChunk(c.store, .undo))
        #expect(try await S05a.metadata(c.store, c.variants[1]).pick == .unflagged)

        // Now the op is on top: the batch API offers no batch (it never undoes past an op).
        tops = try await c.store.libraryUndoTops()
        guard case .op(let created)? = tops.undo, case .batch? = tops.redo else { Issue.record("the op is on top, the batch on redo"); return }
        #expect(try await c.store.libraryUndoState().undo == nil)
        let outcome = try await S19b.move(c.store, undo: true)
        #expect(outcome.first?.result.outcome == .reverted && created.payload.collection == best)
        #expect(try await c.store.collectionsSnapshot().collection(best) == nil, "undoing its creation deletes the collection")
        #expect(try await c.store.variantIDs(matching: LibraryQueryRequest(source: .collection(best))).variantIDs.isEmpty)

        // Then the rating batch; redo comes back in reverse.
        _ = try await c.store.commitBatchMoveChunk(try await S05a.moveChunk(c.store, .undo))
        #expect(try await S05a.metadata(c.store, c.variants[0]).rating.stars == 0)
        #expect(try await S19b.lists(c.store) == ["redo:batch", "redo:op", "redo:batch"])
        _ = try await c.store.commitBatchMoveChunk(try await S05a.moveChunk(c.store, .redo))
        #expect(try await S19b.move(c.store, undo: false).first?.result.outcome == .reapplied)
        #expect(try await c.store.collectionMembers(best) == [c.variants[0]], "the collection returns with its photo")
        // A new batch clears the redo list for ops and batches alike.
        _ = try await c.store.commitMetadataChunk(try await S05a.setChunk(c.store, .colorLabel(.red), [c.variants[5]]))
        #expect(try await c.store.libraryUndoTops().redo == nil)
        #expect(try await S19b.lists(c.store) == ["undo:batch", "undo:op", "undo:batch"])
        try await Self.expectVerified(c)
    }

    // MARK: B1 rename, move, delete, rule

    @Test("B1/B6: rename, move, delete (a set with its contents, the target reset) and edit a rule; each is one undo step")
    func definitionsAndUndo() async throws {
        let c = try await S19a.catalog("s19b-definitions", photos: 10)
        defer { c.workspace.remove() }
        try await S19a.mark(c)
        let trips = try await S19b.create(c.store, .set, "Trips")
        let year = try await S19b.create(c.store, .set, "2026", parent: trips)
        let best = try await S19b.create(c.store, .manual, "Best", parent: year, variants: Array(c.variants[0..<3]))
        let other = try await S19b.create(c.store, .manual, "Other")
        let smart = try await S19b.create(c.store, .smart, "Rated", rule: S19b.rule(.rating(.atLeast, try Rating(3))))
        var target = LibraryOpPayload(collection: best)
        target.target = best
        try await S19b.commit(c.store, LibraryOpKind.collectionSetTarget, target)

        // Rename.
        var rename = LibraryOpPayload(collection: other)
        rename.name = "Favorites"
        rename.beforeName = "Other"
        try await S19b.commit(c.store, LibraryOpKind.collectionRename, rename)
        #expect(try await c.store.collectionsSnapshot().collection(other)?.name == "Favorites")
        var clash = LibraryOpPayload(collection: smart)
        clash.name = "favorites"
        clash.beforeName = "Rated"
        #expect(await caughtPhotoErrorAsync { try await S19b.commit(c.store, LibraryOpKind.collectionRename, clash) }?.detail == .targetExists)
        #expect(try await S19b.move(c.store, undo: true).first?.result.outcome == .reverted)
        #expect(try await c.store.collectionsSnapshot().collection(other)?.name == "Other")
        #expect(try await S19b.move(c.store, undo: false).first?.result.outcome == .reapplied)

        // Move: a set never into itself; a collection under a set.
        var cycle = LibraryOpPayload(collection: trips)
        cycle.parent = year
        #expect(await caughtPhotoErrorAsync { try await S19b.commit(c.store, LibraryOpKind.collectionMove, cycle) }?.code == .invalidInput)
        var move = LibraryOpPayload(collection: other)
        move.parent = trips
        try await S19b.commit(c.store, LibraryOpKind.collectionMove, move)
        #expect(try await c.store.collectionsSnapshot().collection(other)?.parentID == trips)

        // Edit the smart rule.
        let codec = StrictLibraryRuleCodec()
        var edit = LibraryOpPayload(collection: smart)
        edit.beforeRule = try codec.encode(S19b.rule(.rating(.atLeast, try Rating(3))))
        edit.rule = try codec.encode(S19b.rule(.pick(.picked)))
        try await S19b.commit(c.store, LibraryOpKind.collectionSetRule, edit)
        let rows = try await S19a.rows(c.store)
        #expect(try await c.store.collectionsSnapshot().collection(smart)?.photoCount == rows.filter { $0.pick == 1 }.count)
        #expect(try await S19b.move(c.store, undo: true).first?.result.outcome == .reverted)
        #expect(try await c.store.collectionsSnapshot().collection(smart)?.photoCount == rows.filter { $0.rating >= 3 }.count)

        // Delete the set: everything inside goes with it and the target resets; undo restores all.
        var delete = LibraryOpPayload(collection: trips)
        delete.deleted = [trips, year, best, other]
        delete.clearedTarget = true
        delete.beforeTarget = best
        var stale = delete
        stale.deleted = [trips, year]
        #expect(await caughtPhotoErrorAsync { try await S19b.commit(c.store, LibraryOpKind.collectionDelete, stale) }?.code == .invalidInput,
                "the delete names exactly what the set holds now")
        try await S19b.commit(c.store, LibraryOpKind.collectionDelete, delete)
        var snapshot = try await c.store.collectionsSnapshot()
        #expect(snapshot.collections.map(\.id) == [smart] && snapshot.targetID == nil)
        #expect(try await c.store.variantIDs(matching: LibraryQueryRequest(source: .collection(best))).variantIDs.isEmpty)
        #expect(try await S19b.storedMembers(c.store, best).count == 3, "members stay dormant, so the undo is exact")
        #expect(try await S19b.move(c.store, undo: true).first?.result.outcome == .reverted)
        snapshot = try await c.store.collectionsSnapshot()
        #expect(snapshot.collections.count == 5 && snapshot.targetID == best && snapshot.collection(best)?.photoCount == 3)
        #expect(try await S19b.move(c.store, undo: false).first?.result.outcome == .reapplied)
        #expect(try await c.store.collectionsSnapshot().collections.count == 1)
        _ = try await S19b.move(c.store, undo: true)
        try await Self.expectVerified(c)
    }

    // MARK: B4 Remove from Catalog

    @Test("B4: Remove from Catalog is a tombstone: the photo leaves every source and count, nothing else changes, and undo restores it exactly")
    func removeFromCatalog() async throws {
        let c = try await S19a.catalog("s19b-remove", photos: 40)
        defer { c.workspace.remove() }
        try await S19a.mark(c)
        let best = try await S19b.create(c.store, .manual, "Best", variants: Array(c.variants[0..<6]))
        let smart = try await S19b.create(c.store, .smart, "Rated", rule: S19b.rule(.rating(.atLeast, try Rating(1))))
        let before = try await S19b.historyCounts(c.store)
        let rows = try await S19a.rows(c.store)
        let all = try await c.store.variantIDs(matching: .standard).variantIDs
        let root = S19b.root(c, photo: 0)
        let folderBefore = try await c.store.variantIDs(matching: LibraryQueryRequest(source: .folder(root: root, path: "", includeSubfolders: true))).variantIDs
        let smartBefore = try await c.store.variantIDs(matching: LibraryQueryRequest(source: .collection(smart))).variantIDs

        let targets = [c.variants[0], c.variants[2], c.variants[33]]
        let removed = try await S19b.removeFromCatalog(c.store, targets, size: 2)
        #expect(S19b.statuses(removed) == [.applied, .applied, .applied] && removed.count == 2)
        let gone = Set(targets)
        #expect(try await c.store.variantIDs(matching: .standard).variantIDs == all.filter { !gone.contains($0) })
        #expect(try await c.store.variantIDsInDisplayOrder() == all.filter { !gone.contains($0) })
        #expect(try await c.store.collectionMembers(best) == Array(c.variants[0..<6]).filter { !gone.contains($0) })
        #expect(try await c.store.variantIDs(matching: LibraryQueryRequest(source: .collection(smart))).variantIDs == smartBefore.filter { !gone.contains($0) })
        #expect(try await c.store.variantIDs(matching: LibraryQueryRequest(source: .folder(root: root, path: "", includeSubfolders: true))).variantIDs
            == folderBefore.filter { !gone.contains($0) })
        let filtered = try await c.store.variantIDs(matching: LibraryQueryRequest(rule: S19b.rule(.rating(.atLeast, try Rating(1)))))
        #expect(filtered.totalCount == 37 && filtered.variantIDs.count == rows.filter { $0.rating >= 1 && !gone.contains($0.variant) }.count)
        let snapshot = try await c.store.collectionsSnapshot()
        #expect(snapshot.allPhotographsCount == 37 && snapshot.collection(best)?.photoCount == 4)
        #expect(try await S19b.historyCounts(c.store) == before, "no revision, event, variant or asset row changed")
        #expect(try await S19b.storedMembers(c.store, best).count == 6, "the removed photos' memberships stay, dormant")
        // The descriptor of a removed photo still reads (its file and edits are untouched).
        #expect(try await c.store.variantDescriptors(for: [c.variants[0]]).count == 1)
        // Removing again changes nothing.
        #expect(S19b.statuses(try await S19b.removeFromCatalog(c.store, [c.variants[0], c.variants[5]])) == [.unchanged, .applied])
        #expect(S19b.statuses(try await S19b.move(c.store, undo: true)) == [.skipped, .reverted])

        // ⌘Z: everything is back exactly; ⇧⌘Z removes again.
        #expect(S19b.statuses(try await S19b.move(c.store, undo: true)) == [.reverted, .reverted, .reverted])
        #expect(try await c.store.variantIDs(matching: .standard).variantIDs == all)
        #expect(try await c.store.collectionMembers(best) == Array(c.variants[0..<6]))
        #expect(try await S05.count(c.store, "removed_variants") == 0)
        #expect(S19b.statuses(try await S19b.move(c.store, undo: false)) == [.reapplied, .reapplied, .reapplied])
        #expect(try await c.store.collectionsSnapshot().allPhotographsCount == 37)
        try await Self.expectVerified(c)
    }

    // MARK: B2 smart collections

    @Test("B2: a smart collection is its rule over the catalog now: a saved rating changes its photos; a rule from a newer build shows nothing")
    func smartCollectionsAreLive() async throws {
        let c = try await S19a.catalog("s19b-smart", photos: 24)
        defer { c.workspace.remove() }
        let rule = LibraryRule(match: .all, rules: [.condition(.rating(.atLeast, try Rating(3))), .condition(.colorLabel([.red]))])
        let smart = try await S19b.create(c.store, .smart, "3 Stars and Red", rule: rule)
        let request = LibraryQueryRequest(source: .collection(smart))
        #expect(try await c.store.variantIDs(matching: request).variantIDs.isEmpty)
        _ = try await c.store.commitMetadataChunk(try await S05a.setChunk(c.store, .rating(try Rating(4)), Array(c.variants[0..<6])))
        _ = try await c.store.commitMetadataChunk(try await S05a.setChunk(c.store, .colorLabel(.red), Array(c.variants[3..<9])))
        var rows = try await S19a.rows(c.store)
        #expect(try await c.store.variantIDs(matching: request).variantIDs == S19a.expected(LibraryQueryRequest(rule: rule), rows))
        #expect(try await c.store.collectionsSnapshot().collection(smart)?.photoCount == 3)
        // The filter bar's rule is ANDed with the smart rule; the total is the collection's size.
        let picked = S19b.rule(.pick(.picked))
        _ = try await c.store.commitMetadataChunk(try await S05a.setChunk(c.store, .pick(.picked), [c.variants[4]]))
        rows = try await S19a.rows(c.store)
        let both = try await c.store.variantIDs(matching: LibraryQueryRequest(source: .collection(smart), rule: picked))
        #expect(both.variantIDs == [c.variants[4]] && both.totalCount == 3)
        // Stored hash and version.
        // Row is not Sendable: the three values are read out inside the read.
        let read = try await c.store.pool.read { db -> (Data, Int64, Data)? in
            try Row.fetchOne(db, sql: "SELECT rule, rule_version, rule_hash FROM collections WHERE kind = 'smart'").map {
                ($0["rule"] as Data, $0["rule_version"] as Int64, $0["rule_hash"] as Data)
            }
        }
        let (bytes, version, hash) = try #require(read)
        let canonical = try StrictLibraryRuleCodec().encode(rule)
        let expectedHash = Data(try S03.sha256(bytes, workspace: c.workspace).bytes)
        #expect(bytes == canonical && version == 1 && hash == expectedHash)

        // A rule written by a newer build (a reserved field): shown as such, no photos, never partly evaluated.
        let newer = Data(#"{"match":"all","rules":[{"field":"collection","op":"in","value":["0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0"]}],"v":1}"#.utf8)
        let newerHash = Data(try S03.sha256(newer, workspace: c.workspace).bytes)
        try await c.store.pool.write { db in
            try db.execute(sql: "UPDATE collections SET rule = ?, rule_hash = ? WHERE kind = 'smart'", arguments: [newer, newerHash])
        }
        let snapshot = try await c.store.collectionsSnapshot()
        #expect(snapshot.collection(smart)?.ruleState == .needsNewerBuild && snapshot.collection(smart)?.photoCount == nil)
        #expect(try await c.store.variantIDs(matching: request).variantIDs.isEmpty)
        try await c.store.close()
    }
}
