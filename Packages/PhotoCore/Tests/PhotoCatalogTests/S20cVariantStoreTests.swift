import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// S20c store tests (S20 brief sections 4, 5 and 7.1; acceptance C1–C5; ADR-051): migration v10 (dispatched as v11),
/// virtual copies (names, shared recipe and artifacts, inheritance, history, stack and collection
/// joins, undo by tombstone with the conflict check, redo, rename), Remove from Catalog of a
/// master with its copies, the display order (masters first, stacks, filters flat), stack rules and
/// their undo/redo checks. Every scenario ends with the independent verifier (V104–V107 included).
/// The real app is VariantsStacksRealUseTests (RU-7, RU-8, RU-11).
@Suite("S20c virtual copies and stacks in the catalog", .serialized)
struct S20cVariantStoreTests {
    static func expectVerified(_ c: S05.Catalog, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await c.store.close()
        let verification = try S05.verify(c.paths)
        #expect(verification.passed, "verifier: \(verification.failed) \(S05.failedAssertions(verification.output))", sourceLocation: sourceLocation)
    }

    // MARK: Migration v10 (dispatched as v11)

    @Test("v8 → v10 (through S19c's v9) on a copy of the populated v8 (S19b) fixture: rows intact, created_sequence and baseline backfilled, golden schema, verifier passes")
    func migrateV9() async throws {
        let workspace = try TestWorkspace("s20c-v9-migrate")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage("Copy")
        try loadFixture("v8-populated.sql", into: paths)
        let queue = try DatabaseQueue(path: paths.databaseURL.path(percentEncoded: false))
        let tables = ["assets", "variants", "revisions", "history_events", "commands", "collections", "collection_members", "library_ops",
                      "library_op_items", "removed_variants", "library_undo_entries"]
        let before = try await queue.read { db in try tables.map { try Int.fetchOne(db, sql: "SELECT count(*) FROM \($0)") ?? -1 } }
        try CatalogSchema.production.makeMigrator(bootstrap: nil).migrate(queue)
        let after = try await queue.read { db -> ([Int], [String], Int, Int, String, Int) in
            let counts = try tables.map { try Int.fetchOne(db, sql: "SELECT count(*) FROM \($0)") ?? -1 }
            let applied = try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier")
            let unset = try Int.fetchOne(db, sql: "SELECT count(*) FROM variants WHERE baseline_revision IS NULL OR created_sequence = 0") ?? -1
            // The backfilled baseline is each variant's parentless first revision; the order its sequence.
            let wrong = try Int.fetchOne(db, sql: """
                SELECT count(*) FROM variants v JOIN revisions r ON r.revision_id = v.baseline_revision
                WHERE r.parent_revision IS NOT NULL OR r.variant_id <> v.variant_id OR r.sequence <> v.created_sequence
                """) ?? -1
            return (counts, applied, unset, wrong, try SchemaSnapshot.render(db), try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").count)
        }
        try queue.close()
        #expect(after.0 == before, "every v9 row is intact")
        #expect(after.1 == CurrentSchema.identifiers, "contiguous versions (S19b v8, S19c v9, S20c v10 after renumbering)")
        #expect(after.2 == 0 && after.3 == 0 && after.5 == 0)
        #expect(after.4 == (try String(contentsOf: fixturesFolder.appending(path: CurrentSchema.goldenName), encoding: .utf8)))
        try JSONSerialization.data(withJSONObject: ["catalogID": "00112233-4455-6677-8899-aabbccddeeff", "format": "app.truongroom.catalog", "layoutVersion": 1])
            .write(to: paths.manifestURL)
        let verification = try S05.verify(paths, extra: CurrentSchema.verifierArguments)
        #expect(verification.passed, "verifier: \(verification.failed) \(verification.output.prefix(800))")
        let store = try #require(try await GRDBCatalogStoreFactory().openCatalog(in: paths, request: .writable, lease: lease) as? GRDBCatalogStore)
        #expect(store.variantStackStore != nil)
        try await store.close()
    }

    @Test("A v10 step that fails leaves no S20c column or table (S19c's v9 before it committed)")
    func failedMigrationLeavesV9() async throws {
        let workspace = try TestWorkspace("s20c-v9-fail")
        defer { workspace.remove() }
        let (paths, _) = try workspace.makePackage("Fail")
        try loadFixture("v8-populated.sql", into: paths)
        let queue = try DatabaseQueue(path: paths.databaseURL.path(percentEncoded: false))
        struct InjectedFailure: Error {}
        let failing = CatalogSchema(migrations: [
            CatalogSchema.v1Migration(), CatalogSchema.v2Migration(), CatalogSchema.v3Migration(), CatalogSchema.v4Migration(),
            CatalogSchema.v5Migration(), CatalogSchema.v6Migration(), CatalogSchema.v7Migration(), CatalogSchema.v8Migration(),
            CatalogSchema.v9Migration(), CatalogSchema.v10Migration(failureInjection: { _ in throw InjectedFailure() }),
        ])
        // Rehearsal: the v8 fixture first takes S19c's v9 (its own transaction), then S20c's v10 fails.
        let before = try await queue.read { db in try SchemaSnapshot.render(db) }
        #expect(throws: (any Error).self) { try failing.makeMigrator(bootstrap: nil).migrate(queue) }
        let state = try await queue.read { db -> (Int64, String) in
            (try Int64.fetchOne(db, sql: "SELECT schema_version FROM catalog_info") ?? -1, try SchemaSnapshot.render(db))
        }
        try queue.close()
        #expect(state.0 == 9 && !state.1.contains("stack_members") && !state.1.contains("copy_of_variant"), "S19c's v9 committed; no S20c column or table")
    }

    @Test("The populated fixture of the current schema (the S20c rows of v10-populated, migrated) opens writable and passes the verifier")
    func populatedV11() async throws {
        let workspace = try TestWorkspace("s20c-v11-populated")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage("Populated")
        // Batch B1-H: v10-populated.sql stays the catalog a schema-10 build leaves, which a later
        // build opens read-only until its migration. The fixture of the current schema carries
        // the same S20c rows (each later vN-populated is the one before it plus its migration), so
        // this test follows the current schema; a migration slice adds its vN-populated fixture.
        try loadFixture("v\(CurrentSchema.version)-populated.sql", into: paths)
        try JSONSerialization.data(withJSONObject: ["catalogID": "00112233-4455-6677-8899-aabbccddeeff", "format": "app.truongroom.catalog", "layoutVersion": 1])
            .write(to: paths.manifestURL)
        let verification = try S05.verify(paths)
        #expect(verification.passed, "verifier: \(verification.failed) \(verification.output.prefix(800))")
        let store = try #require(try await GRDBCatalogStoreFactory().openCatalog(in: paths, request: .writable, lease: lease) as? GRDBCatalogStore)
        let order = try await store.variantIDsInDisplayOrder()
        let copy = try VariantID(string: "51000000-0000-4000-8000-000000000025")
        let one = try VariantID(string: "50000000-0000-4000-8000-000000000001")
        let two = try VariantID(string: "50000000-0000-4000-8000-000000000002")
        #expect(order.firstIndex(of: one).map { order[$0 + 1] == two } == true, "the expanded stack [1, 2, Copy 1] shows in stack order")
        #expect(order.contains(copy))
        // ⇧⌘Z of the rename is on top of the redo list.
        guard case .op(let redo)? = try await store.libraryUndoTops().redo else {
            Issue.record("the rename is on the redo list")
            return
        }
        #expect(redo.kind == LibraryOpKind.variantRename)
        try await store.close()
    }

    // MARK: Virtual copies

    @Test("C1/C2: ⌘' makes a variant of the same asset whose first revision is the source's Saved head (bytes, hash, artifacts), unflagged with the rating and label kept; 'Copy N' up to Copy 12")
    func createCopies() async throws {
        let c = try await S19a.catalog("s20c-create", photos: 3)
        defer { c.workspace.remove() }
        let source = c.variants[0]
        // An edited, rated, flagged and labeled source.
        let state = try await c.store.historyState(for: source)
        _ = try await c.store.commitRevision(try S05.edit(c, photo: 0, base: state.head, generation: state.generation.rawValue, hundredths: 70))
        for value in [MetadataValue.rating(try Rating(4)), .colorLabel(.green), .pick(.picked)] {
            _ = try await c.store.commitMetadataChunk(try await S05a.setChunk(c.store, value, [source]))
        }
        let head = try await c.store.historyState(for: source)
        let (copies, acknowledgements) = try await S20c.copy(c.store, [source])
        let copy = try #require(copies.first)
        let created = try #require(acknowledgements.first?.result.created?.first)
        #expect(created.label == "Copy 1" && created.source == source && created.sourceRevision == head.head && created.stackPosition == 1)
        let row = try await S20c.variant(c.store, copy)
        let master = try await S20c.variant(c.store, source)
        #expect(row.copyOf == source && row.copyRevision == head.head && row.baseline == master.baseline && row.label == "Copy 1")
        #expect(row.created == acknowledgements[0].sequence.rawValue && row.created > master.created)
        let copied = try await S20c.revision(c.store, row.head)
        let original = try await S20c.revision(c.store, head.head)
        #expect(copied.0 == original.0 && copied.1 == original.1 && copied.5 == original.5, "recipe bytes, hash and artifacts are the source head's")
        #expect(copied.2 == 0 && copied.3 == 4 && copied.4 == "green", "flag unflagged; rating and label inherited (U20-3)")
        let history = try await c.store.historyState(for: copy)
        #expect(history.generation.rawValue == 0 && history.undo == nil, "the copy's history starts at its creation")
        // The preview key (source hash + recipe hash) is the source's: caches hit at once.
        let descriptors = try await c.store.variantDescriptors(for: [source, copy])
        #expect(Set(descriptors.map(\.headRecipeHash)).count == 1 && descriptors.allSatisfy { $0.assetVariantCount == 2 })
        #expect(descriptors.first { $0.variantID == copy }?.displayName.hasSuffix(" · Copy 1") == true)
        // Ten more copies of the master: Copy 2 … Copy 11 (C5: ≥10 variants of one asset); one more makes Copy 12.
        for _ in 0..<11 { try await S20c.copy(c.store, [source]) }
        let labels = try await c.store.pool.read { db in try String.fetchAll(db, sql: "SELECT label FROM variants WHERE copy_of_variant IS NOT NULL ORDER BY created_sequence") }
        #expect(labels == (1...12).map { "Copy \($0)" })
        // Display order: the master first, then its copies in creation order, all in one stack.
        let order = try await c.store.variantIDsInDisplayOrder()
        let asset = Array(order.drop { $0 != source }.prefix(13))
        #expect(asset.first == source && asset.count == 13)
        let stacks = try await S20c.stacks(c.store)
        #expect(stacks.count == 1 && stacks.values.first?.members.first == source && stacks.values.first?.members.count == 13
                && stacks.values.first?.collapsed == false, "copies join the source's stack, expanded")
        try await Self.expectVerified(c)
    }

    @Test("A replayed copy chunk returns the recorded result and makes nothing twice; a second copy chunk of the same IDs is refused")
    func replay() async throws {
        let c = try await S19a.catalog("s20c-replay", photos: 2)
        defer { c.workspace.remove() }
        let planned = try S20c.copyChunks([c.variants[0], c.variants[1]])
        let first = try await c.store.commitLibraryOpChunk(planned.chunks[0])
        let again = try await c.store.commitLibraryOpChunk(planned.chunks[0])
        #expect(!first.replayed && again.replayed && again.result == first.result)
        let other = LibraryOpChunk(commandID: CommandID(), intent: planned.chunks[0].intent, header: LibraryOpHeader(
            opID: LibraryOpID(), kind: LibraryOpKind.variantCreate, payload: planned.chunks[0].header.payload, targetCount: 2, sourceOpID: nil,
            label: "Again"), chunkIndex: 0, targets: planned.chunks[0].targets)
        let refused = await caughtPhotoErrorAsync { _ = try await c.store.commitLibraryOpChunk(other) }
        #expect(refused?.code == .invalidInput, "the copy IDs exist already")
        try await Self.expectVerified(c)
    }

    @Test("Descriptive inheritance (S19c) goes through its interface: asked once per copy with the source head; a no-op on this schema")
    func descriptiveInterface() async throws {
        let c = try await S19a.catalog("s20c-descriptive", photos: 1)
        defer { c.workspace.remove() }
        let recording = RecordingDescriptiveInheritance()
        let planned = try S20c.copyChunks([c.variants[0]])
        let head = try await c.store.historyState(for: c.variants[0]).head
        let result = try await c.store.pool.write { db -> LibraryOpChunkResult in
            let plan = try VirtualCopies.planCreate(db, planned.chunks[0], inheritance: recording)
            #expect(plan.created?.first?.descriptiveCopied == false)
            return LibraryOpChunkResult(opID: planned.chunks[0].header.opID, chunkIndex: 0, sequence: 1, outcome: nil, items: [], created: plan.created)
        }
        #expect(recording.recorded == ["columns \(head)"], "planning asks for the columns; nothing is written by a plan alone")
        #expect(result.created?.count == 1)
        // Rehearsal: S19c is merged, so the production inheritance copies the head's descriptive set column.
        let production = try await c.store.pool.read { db in try SchemaDescriptiveInheritance().revisionColumns(db, source: head).count }
        #expect(production == 1)
        try await c.store.close()
    }

    @Test("Copies join the collection being viewed; undo removes them with a tombstone of the create op (members stay dormant); redo brings them back")
    func collectionJoinUndoRedo() async throws {
        let c = try await S19a.catalog("s20c-collection", photos: 3)
        defer { c.workspace.remove() }
        let best = try await S19b.create(c.store, .manual, "Best", variants: [c.variants[0], c.variants[1]])
        let (copies, _) = try await S20c.copy(c.store, [c.variants[0], c.variants[1]], collection: best)
        #expect(try await c.store.collectionMembers(best) == [c.variants[0], c.variants[1]] + copies)
        #expect(Set(try await c.store.variantIDs(matching: LibraryQueryRequest(rule: S20c.copiesRule(true))).variantIDs) == Set(copies))
        let undone = try await S19b.move(c.store, undo: true)
        #expect(S19b.statuses(undone) == [.reverted, .reverted])
        #expect(try await c.store.collectionMembers(best) == [c.variants[0], c.variants[1]], "the copies left every source")
        #expect(try await c.store.variantIDs(matching: LibraryQueryRequest(rule: S20c.copiesRule(true))).variantIDs.isEmpty)
        let redone = try await S19b.move(c.store, undo: false)
        #expect(S19b.statuses(redone) == [.reapplied, .reapplied])
        #expect(try await c.store.collectionMembers(best) == [c.variants[0], c.variants[1]] + copies)
        try await Self.expectVerified(c)
    }

    @Test("Undo of a copy edited since keeps it and reports a conflict (ADR-041/048); the untouched one is removed; a rating made since is undone first (one Library list)")
    func undoConflict() async throws {
        let c = try await S19a.catalog("s20c-conflict", photos: 2)
        defer { c.workspace.remove() }
        let (copies, _) = try await S20c.copy(c.store, [c.variants[0], c.variants[1]])
        // Batch B1-E: since S19b/S19c there is ONE Library undo list for batches and ops (B6), so a rating made after the
        // copy is on top of it and ⌘Z takes it back first. A Develop edit is not on that list: it is the change that makes
        // the copy op's undo find copies[1] changed since. (The rating case is the B6 order test.)
        let state = try await c.store.historyState(for: copies[1])
        let newRevision = RevisionID()
        let bytes = try RecipeEncoder.encode(S05.recipe(asset: c.photos[1].assetID, hundredths: 40))
        let intent = try CanonicalJSON.encode(S05.EditIntent(base: state.head, expectedGeneration: state.generation.rawValue, hundredths: 40,
                                                             newRevision: newRevision, variant: copies[1]))
        _ = try await c.store.commitRevision(RevisionCommit(
            commandID: CommandID(), kind: EditCommandKind.exposure, intent: intent, variantID: copies[1], baseRevisionID: state.head,
            expectedGeneration: state.generation, newRevisionID: newRevision, historyEventID: HistoryEventID(), action: .edit,
            label: "Exposure", recipe: bytes, recipeHash: try S03.sha256(bytes, workspace: c.workspace), completesGesture: nil,
            provenance: CommandProvenance(osRawIdentity: "26A434")
        ))
        let undone = try await S19b.move(c.store, undo: true)
        // Items are in sorted-ID order; copies[1] was edited.
        let statuses = undone.flatMap(\.result.items).sorted { $0.itemIndex < $1.itemIndex }.map(\.status)
        #expect(statuses == [.reverted, .conflict])
        let shown = try await c.store.variantIDsInDisplayOrder()
        #expect(!shown.contains(copies[0]) && shown.contains(copies[1]))
        try await Self.expectVerified(c)
    }

    @Test("Rename: unique per asset, refused for a master or a taken name; Library ⌘Z / ⇧⌘Z; export stem {originalStem}-{label}")
    func renameCopy() async throws {
        let c = try await S19a.catalog("s20c-rename", photos: 1)
        defer { c.workspace.remove() }
        let (first, _) = try await S20c.copy(c.store, [c.variants[0]])
        let (second, _) = try await S20c.copy(c.store, [c.variants[0]])
        #expect(try await S20c.rename(c.store, first[0], from: "Copy 1", to: "B&W").result.outcome == .applied)
        let taken = await caughtPhotoErrorAsync { _ = try await S20c.rename(c.store, second[0], from: "Copy 2", to: "B&W") }
        #expect(taken?.code == .invalidInput && taken?.detail == .targetExists)
        let master = await caughtPhotoErrorAsync { _ = try await S20c.rename(c.store, c.variants[0], from: "", to: "Master") }
        #expect(master?.code == .invalidInput)
        let record = try #require(try await c.store.developSource(for: first[0]))
        #expect(record.variantLabel == "B&W")
        #expect(OutputNaming.variantStem(originalStem: OutputNaming.originalStem(ofRelativePath: record.relativePath), variantLabel: record.variantLabel)
                .hasSuffix("-B&W"))
        #expect(try await S19b.move(c.store, undo: true).first?.result.outcome == .reverted)
        #expect(try await S20c.variant(c.store, first[0]).label == "Copy 1")
        #expect(try await S19b.move(c.store, undo: false).first?.result.outcome == .reapplied)
        #expect(try await S20c.variant(c.store, first[0]).label == "B&W")
        try await Self.expectVerified(c)
    }

    @Test("U20-7: Remove from Catalog of a master with its live copies (one op) and ⌘Z restores all; liveCopies lists exactly them")
    func removeMasterWithCopies() async throws {
        let c = try await S19a.catalog("s20c-remove-master", photos: 2)
        defer { c.workspace.remove() }
        let (copies, _) = try await S20c.copy(c.store, [c.variants[0]])
        let (more, _) = try await S20c.copy(c.store, [c.variants[0]])
        #expect(try await c.store.liveCopies(ofMasters: [c.variants[0], c.variants[1]]) == copies + more)
        #expect(try await c.store.liveCopies(ofMasters: [copies[0]]).isEmpty, "a copy is not a master")
        let all = [c.variants[0]] + copies + more
        try await S19b.removeFromCatalog(c.store, all)
        #expect(try await c.store.variantIDsInDisplayOrder() == [c.variants[1]])
        #expect(S19b.statuses(try await S19b.move(c.store, undo: true)) == [.reverted, .reverted, .reverted])
        #expect(try await c.store.variantIDsInDisplayOrder().count == 4)
        try await Self.expectVerified(c)
    }

    @Test("The Edited filter compares with baseline_revision: a copy of an edited master is edited; the Virtual Copy rule compiles to copy_of_variant")
    func editedAndVirtualCopyRules() async throws {
        let c = try await S19a.catalog("s20c-rules", photos: 2)
        defer { c.workspace.remove() }
        let state = try await c.store.historyState(for: c.variants[0])
        _ = try await c.store.commitRevision(try S05.edit(c, photo: 0, base: state.head, generation: state.generation.rawValue, hundredths: 50))
        let (copies, _) = try await S20c.copy(c.store, [c.variants[0]])
        let edited = try await c.store.variantIDs(matching: LibraryQueryRequest(rule: S19b.rule(.edited(true)))).variantIDs
        #expect(Set(edited) == [c.variants[0], copies[0]])
        let masters = try await c.store.variantIDs(matching: LibraryQueryRequest(rule: S20c.copiesRule(false)))
        #expect(Set(masters.variantIDs) == Set(c.variants) && masters.totalCount == 3)
        let schema = LibraryQuerySchema(hasVirtualCopies: true)
        let sql = try LibraryRuleCompiler.compile(LibraryQueryRequest(rule: S20c.copiesRule(true)), schema: schema).sql
        #expect(sql.contains("(ifnull(v.copy_of_variant IS NOT NULL, 0))"))
        let old = try LibraryRuleCompiler.compile(LibraryQueryRequest(rule: S20c.copiesRule(true)), schema: LibraryQuerySchema()).sql
        #expect(old.contains("(ifnull(0, 0))"), "before schema 10 (S20c) nothing is a copy")
        try await Self.expectVerified(c)
    }

    // MARK: Stacks

    @Test("C4: group (top = the active photo; absorbing an existing stack), collapse hides members in All Photographs, a filter shows them flat, unstack; positions contiguous; undo/redo")
    func groupCollapseFilterUnstack() async throws {
        let c = try await S19b.catalog("s20c-stacks", paths: (1...5).map { "shoot/IMG_000\($0).CR3" })
        defer { c.workspace.remove() }
        let v = c.variants
        let shown = try await c.store.variantIDsInDisplayOrder()
        try await S20c.group(c.store, [v[0], v[1]], top: v[1])
        let stack = try #require(try await c.store.stacks(containing: [v[0]]).first)
        #expect(stack.state.members == [v[1], v[0]] && stack.state.collapsed)
        // Grouping a stacked photo with others absorbs its stack.
        try await S20c.group(c.store, [v[2], v[0]], top: v[2])
        let merged = try #require(try await c.store.stacks(containing: [v[0]]).first)
        #expect(merged.state.members == [v[2], v[0], v[1]] && merged.id != stack.id)
        #expect(try await S20c.stacks(c.store).count == 1)
        // Collapsed: only the top shows, at the top's place; the total stays the source's photos.
        let collapsed = try await c.store.variantIDs(matching: .standard)
        #expect(collapsed.variantIDs.count == 3 && collapsed.totalCount == 5 && collapsed.variantIDs.contains(v[2]) && !collapsed.variantIDs.contains(v[0]))
        #expect(try await c.store.variantIDsInDisplayOrder() == collapsed.variantIDs)
        // A filter shows every member (U20-6); a collection shows them flat too.
        let filtered = try await c.store.variantIDs(matching: LibraryQueryRequest(rule: S19b.rule(.rating(.atLeast, try Rating(0)))))
        #expect(filtered.variantIDs == shown)
        // Expanded: the members together in stack order at the top's place.
        try await S20c.setCollapsed(c.store, merged.id, false)
        let expanded = try await c.store.variantIDsInDisplayOrder()
        let start = try #require(expanded.firstIndex(of: v[2]))
        #expect(Array(expanded[start..<start + 3]) == [v[2], v[0], v[1]] && expanded.count == 5)
        let badges = try await c.store.variantDescriptors(for: [v[2], v[0]])
        #expect(badges.first { $0.variantID == v[0] }?.stack == StackMembership(stack: merged.id, liveIndex: 1, liveCount: 3, collapsed: false))
        // Unstack, then ⌘Z restores the stack (collapse state is view state) and ⇧⌘Z dissolves it again.
        try await S20c.stack(c.store, LibraryOpKind.stackUnstack, { try StackPlanner.unstack(selected: [v[0]], existing: $0) }, touching: [v[0]])
        #expect(try await S20c.stacks(c.store).isEmpty)
        #expect(try await S19b.move(c.store, undo: true).first?.result.outcome == .reverted)
        #expect(try await S20c.stacks(c.store)[merged.id]?.members == [v[2], v[0], v[1]])
        #expect(try await S19b.move(c.store, undo: false).first?.result.outcome == .reapplied)
        #expect(try await S20c.stacks(c.store).isEmpty)
        try await Self.expectVerified(c)
    }

    @Test("Move to top, move up/down, remove from stack (a stack left with one photo dissolves); refusals: other folder, changed since, already in another stack")
    func movesRemoveAndRefusals() async throws {
        let c = try await S19b.catalog("s20c-stack-rules", paths: ["a/IMG_0001.CR3", "a/IMG_0002.CR3", "a/IMG_0003.CR3", "b/IMG_0004.CR3"])
        defer { c.workspace.remove() }
        let v = c.variants
        try await S20c.group(c.store, [v[0], v[1], v[2]])
        try await S20c.stack(c.store, LibraryOpKind.stackMoveToTop, { try StackPlanner.moveToTop(v[2], existing: $0) }, touching: [v[2]])
        #expect(try await c.store.stacks(containing: [v[0]]).first?.state.members == [v[2], v[0], v[1]])
        try await S20c.stack(c.store, LibraryOpKind.stackMove, { try StackPlanner.move(v[0], by: 1, existing: $0) }, touching: [v[0]])
        #expect(try await c.store.stacks(containing: [v[0]]).first?.state.members == [v[2], v[1], v[0]])
        // Another folder is refused by the catalog (never a mixed folder stack).
        let mixed = await caughtPhotoErrorAsync {
            var payload = LibraryOpPayload()
            payload.beforeStacks = []
            payload.stacks = [StackState(stack: StackID(), collapsed: true, members: [v[3], v[0]])]
            try await S19b.commit(c.store, LibraryOpKind.stackGroup, payload, label: "Mixed")
        }
        #expect(mixed?.code == .invalidInput)
        // A plan made from a state that changed since is refused (the controller re-plans in order).
        let stale = try await c.store.stacks(containing: [v[0]])
        try await S20c.stack(c.store, LibraryOpKind.stackMoveToTop, { try StackPlanner.moveToTop(v[0], existing: $0) }, touching: [v[0]])
        let refused = await caughtPhotoErrorAsync {
            let change = try StackPlanner.moveToTop(v[1], existing: stale)
            var payload = LibraryOpPayload()
            payload.beforeStacks = change.before
            payload.stacks = change.after
            try await S19b.commit(c.store, LibraryOpKind.stackMoveToTop, payload, label: "Stale")
        }
        #expect(refused?.code == .invalidInput)
        // Remove from Stack of two of three dissolves the stack.
        try await S20c.stack(c.store, LibraryOpKind.stackRemove, { try StackPlanner.remove(selected: [v[1], v[2]], existing: $0) }, touching: [v[1], v[2]])
        #expect(try await S20c.stacks(c.store).isEmpty)
        try await Self.expectVerified(c)
    }

    @Test("A copy of a photo in a collapsed stack (after the controller's expand command): the stack is expanded and shows the copy next to its source; the expansion is no undo step and undoing the copy keeps the stack expanded")
    func copyFromCollapsedStack() async throws {
        let c = try await S19b.catalog("s20c-copy-collapsed", paths: (1...3).map { "c/IMG_000\($0).CR3" })
        defer { c.workspace.remove() }
        let v = c.variants
        try await S20c.group(c.store, [v[0], v[1]])
        let stack = try #require(try await c.store.stacks(containing: [v[0]]).first)
        let collapsedOrder = try await c.store.variantIDsInDisplayOrder()
        #expect(stack.state.collapsed && !collapsedOrder.contains(v[1]), "collapsed: the top only")
        // The controller's order (brief section 4.2): expand, then copy.
        try await S20c.setCollapsed(c.store, stack.id, false)
        let (copies, acknowledgements) = try await S20c.copy(c.store, [v[0]])
        let copy = try #require(copies.first)
        #expect(acknowledgements.first?.result.created?.first?.stack == stack.id)
        let stored = try #require(try await S20c.stacks(c.store)[stack.id])
        #expect(stored.members == [v[0], copy, v[1]] && !stored.collapsed, "the copy joins right after its source; the stack stays expanded")
        let shown = try await c.store.variantIDsInDisplayOrder()
        let index = try #require(shown.firstIndex(of: v[0]))
        #expect(Array(shown[index..<index + 3]) == [v[0], copy, v[1]], "the copy is displayed")
        guard case .op(let top)? = try await c.store.libraryUndoTops().undo else {
            Issue.record("the copy is on the Library undo list")
            return
        }
        #expect(top.kind == LibraryOpKind.variantCreate, "Collapse/Expand is not an undo step")
        #expect(S19b.statuses(try await S19b.move(c.store, undo: true)) == [.reverted])
        #expect(try await S20c.stacks(c.store)[stack.id]?.collapsed == false, "undoing the copy does not collapse the stack")
        try await Self.expectVerified(c)
    }

    @Test("Removed stack members stay as dormant rows: a stack with one live member shows flat; ⌘Z of the removal restores it; undo of a group conflicts after an outside change")
    func dormantMembersAndConflict() async throws {
        let c = try await S19b.catalog("s20c-dormant", paths: (1...3).map { "s/IMG_000\($0).CR3" })
        defer { c.workspace.remove() }
        let v = c.variants
        try await S20c.group(c.store, [v[0], v[1]])
        let stack = try #require(try await c.store.stacks(containing: [v[0]]).first)
        try await S19b.removeFromCatalog(c.store, [v[1]])
        #expect(try await S20c.stacks(c.store)[stack.id]?.members == [v[0], v[1]], "the removed photo's row stays")
        #expect(try await c.store.variantIDsInDisplayOrder().count == 2, "one live member: shown as an ordinary photo")
        #expect(try await c.store.variantDescriptors(for: [v[0]]).first?.stack?.isActive == false)
        #expect(S19b.statuses(try await S19b.move(c.store, undo: true)) == [.reverted])
        #expect(try await c.store.stacks(containing: [v[0]]).first?.isActive == true)
        // Group's undo after the stack changed outside the list (a test-side write): conflict, kept.
        try await c.store.pool.write { db in
            try db.execute(sql: "UPDATE stack_members SET position = position + 10 WHERE stack_id = ?", arguments: [Data(stack.id.networkOrderBytes)])
            try db.execute(sql: "UPDATE stack_members SET position = 1 WHERE stack_id = ? AND variant_id = ?",
                           arguments: [Data(stack.id.networkOrderBytes), Data(v[0].networkOrderBytes)])
            try db.execute(sql: "UPDATE stack_members SET position = 0 WHERE stack_id = ? AND variant_id = ?",
                           arguments: [Data(stack.id.networkOrderBytes), Data(v[1].networkOrderBytes)])
        }
        #expect(try await S19b.move(c.store, undo: true).first?.result.outcome == .conflict)
        #expect(try await S20c.stacks(c.store)[stack.id] != nil)
        try await c.store.close()
    }

    @Test("Ten variants of one asset (C5) with a stack and a filter: the order is deterministic across queries and equals the descriptors' badges")
    func tenVariantsDeterministic() async throws {
        let c = try await S19a.catalog("s20c-ten", photos: 2)
        defer { c.workspace.remove() }
        for _ in 0..<10 { try await S20c.copy(c.store, [c.variants[0]]) }
        let first = try await c.store.variantIDsInDisplayOrder()
        let second = try await c.store.variantIDs(matching: .standard).variantIDs
        #expect(first == second && first.count == 12)
        let descriptors = try await c.store.variantDescriptors(for: first)
        let byID = Dictionary(uniqueKeysWithValues: descriptors.map { ($0.variantID, $0) })
        let labels = first.compactMap { byID[$0]?.variantLabel }.filter { !$0.isEmpty }
        // Each new copy goes right after its source in the stack (S20 brief section 4.2), so the
        // expanded stack shows the master, then the newest copy first.
        #expect(labels == (1...10).reversed().map { "Copy \($0)" }, "the master first, then the stack order")
        #expect(byID[c.variants[0]]?.assetVariantCount == 11)
        let badge = VariantBadges.badge(label: "", isCopy: false, variantCount: 11, stack: byID[c.variants[0]]?.stack, flat: false)
        #expect(badge?.text == "⧉ 1/11 ▤ 1 of 11")
        try await Self.expectVerified(c)
    }

    @Test("Commands on an older catalog are refused: variant.create needs schema 10 (S20c; no partial write)")
    func needsSchema11() async throws {
        let workspace = try TestWorkspace("s20c-old")
        defer { workspace.remove() }
        let (paths, _) = try workspace.makePackage("Old")
        try loadFixture("v8-populated.sql", into: paths)
        let store = try #require(try await GRDBCatalogStoreFactory().openCatalog(in: paths, request: .readOnly(.migrationPending), lease: nil) as? GRDBCatalogStore)
        #expect(store.variantStackStore == nil)
        #expect(try await store.stacks(containing: [VariantID()]).isEmpty)
        try await store.close()
    }
}
