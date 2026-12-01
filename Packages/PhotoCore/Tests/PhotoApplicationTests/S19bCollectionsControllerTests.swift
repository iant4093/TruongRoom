import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoApplication

/// The main-actor collections path (S19 brief sections 2.3 and 4; acceptance B1, B3, B4, B6)
/// against the in-memory store: Saved only after the last chunk, chunking, refusals before
/// anything is queued, `B` and the target collection, the quick collection commands, a failure
/// mid-op, Remove from Catalog, and the one Library undo list shared with flag/rating/label
/// batches. The real store is S19bCollectionStoreTests; the real app is RU-3, RU-9b, RU-10, RU-11.
@Suite("S19b collections controller: commands, chunks, target collection, one undo list", .serialized)
struct S19bCollectionsControllerTests {
    typealias Box = S05aBatchServiceTests.Box

    @MainActor
    final class Rig {
        let store: FakeCollectionStore
        let controller: CollectionsController
        let photos: [VariantID]
        let log = Box<[String]>([])
        let changed = Box<[Set<CollectionID>]>([])
        let contentChanges = Box<Int>(0)
        let beeps = Box<Int>(0)

        init(store: FakeCollectionStore, controller: CollectionsController, photos: [VariantID]) {
            self.store = store
            self.controller = controller
            self.photos = photos
            let log = self.log
            let changed = self.changed
            let contentChanges = self.contentChanges
            let beeps = self.beeps
            controller.onEvent = { event in
                switch event {
                case .submitted(let kind, _, let targets):
                    log.value.append("submitted \(kind) \(targets)")
                case .queued(let commands, _, let kind, _, let targets):
                    log.value.append("queued \(kind) chunks=\(commands.count) targets=\(targets)")
                case .acknowledged(_, let kind, let sequences, let counts, let outcome, _):
                    let statuses = counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
                    log.value.append("ack \(kind) chunks=\(sequences.count) [\(statuses)] \(outcome ?? "-")")
                case .failed(_, let kind, let code, _, let chunks):
                    log.value.append("failed \(kind) \(code.rawValue) chunks=\(chunks)")
                case .refused(let kind, _):
                    log.value.append("refused \(kind)")
                case .nothingToChange(let kind):
                    log.value.append("nothing \(kind)")
                }
            }
            controller.onCollectionsChanged = { changed.value.append($0) }
            controller.onCatalogContentChanged = { contentChanges.value += 1 }
            controller.onNothingToChange = { beeps.value += 1 }
        }

        func settle() async -> Bool {
            await S05EditServiceTests.waitUntil { self.controller.pendingCount == 0 }
        }
    }

    @MainActor
    static func rig(photos count: Int, writable: Bool = true, edits: (DurableEditController, FakeEditStore)? = nil, variants: [VariantID]? = nil) async -> Rig {
        let photos = variants ?? (0..<count).map { _ in VariantID() }
        let store = FakeCollectionStore(edits: edits?.1)
        store.catalog = Set(photos)
        let controller = CollectionsController(ruleCodec: store.codec, edits: edits?.0)
        let rig = Rig(store: store, controller: controller, photos: photos)
        controller.catalogChanged(store: store, writable: writable)
        _ = await S05EditServiceTests.waitUntil { controller.snapshot.allPhotographsCount == photos.count }
        return rig
    }

    static func rule(_ stars: Int) -> LibraryRule {
        LibraryRule(match: .all, rules: [.condition(.rating(.atLeast, try! Rating(stars)))])
    }

    @MainActor
    @Test("B1: a command is Saving at once and Saved only after its COMMIT; the panel shows acknowledged counts; names are normalized")
    func createAddRemove() async throws {
        let r = await Self.rig(photos: 4)
        #expect(r.controller.state == .idle && r.controller.blockedReason == nil)
        r.store.closeGate()
        #expect(r.controller.createCollection(kind: .manual, name: "  Best ", parent: nil, including: [r.photos[0], r.photos[1], r.photos[0]]) == nil)
        #expect(r.controller.state == .saving(pending: 1) && r.controller.state.text == "Saving…")
        #expect(r.controller.snapshot.collections.isEmpty, "nothing is shown before it is acknowledged")
        try? await Task.sleep(for: .milliseconds(50))
        #expect(r.controller.state == .saving(pending: 1), "not Saved while the commit is held")
        r.store.openGate()
        #expect(await r.settle())
        let best = try #require(r.controller.snapshot.collections.first)
        #expect(best.name == "Best" && best.kind == .manual && best.photoCount == 2)
        #expect(r.controller.state.text == "Saved" && r.controller.state.accessibilityValue.hasPrefix("saved seq=101 op="))
        #expect(r.controller.state.accessibilityValue.hasSuffix("changed=3"), "two photos and the collection itself")
        #expect(r.log.value == ["submitted collection.create 2", "queued collection.create chunks=1 targets=2", "ack collection.create chunks=1 [applied=2] applied"])
        #expect(r.changed.value == [[best.id]])

        #expect(r.controller.add([r.photos[2], r.photos[1]], to: best.id) == nil)
        #expect(await r.settle())
        #expect(r.log.value.last == "ack collection.add chunks=1 [applied=1,unchanged=1] -")
        #expect(r.store.memberList(best.id) == [r.photos[0], r.photos[1], r.photos[2]])
        #expect(r.controller.snapshot.collection(best.id)?.photoCount == 3)
        #expect(r.controller.remove([r.photos[0]], from: best.id) == nil)
        #expect(await r.settle())
        #expect(r.store.memberList(best.id) == [r.photos[1], r.photos[2]])
        #expect(r.controller.undoStep() == HistoryMenuStep(enabled: true, title: "Undo Remove from Collection “Best” (1 Photo)"))
        #expect(r.controller.redoStep().enabled == false)
        #expect(r.beeps.value == 0)
    }

    @MainActor
    @Test("B1/RU-9b: an op over many photos is chunks of the injected size with one header; Saved after the last; its undo is chunked too")
    func chunking() async throws {
        let r = await Self.rig(photos: 5)
        r.controller.chunkSize = 2
        #expect(r.controller.add(r.photos, to: nil) == nil)
        #expect(r.controller.pendingCount == 1, "one op, one pending command, however many chunks")
        #expect(await r.settle())
        let chunks = r.store.withLock { r.store.committed }
        #expect(chunks.count == 3 && chunks.map(\.targets.count) == [2, 2, 1] && chunks.map(\.chunkIndex) == [0, 1, 2])
        #expect(Set(chunks.map(\.header)).count == 1 && chunks[0].header.targetCount == 5 && chunks[0].header.payload.chunks == 3)
        #expect(chunks[0].header.payload.kind == .quick, "the first add creates the quick collection")
        #expect(chunks.flatMap(\.targets).map(\.itemIndex) == [0, 1, 2, 3, 4] && chunks.flatMap(\.targets).map(\.variantID) == r.photos)
        #expect(Set(chunks.map(\.intent)).count == 3 && Set(chunks.map(\.commandID)).count == 3)
        #expect(chunks[0].header.label == "Add to Quick Collection (5 Photos)")
        #expect(r.controller.snapshot.quickCount == 5 && r.controller.targetMembers == Set(r.photos))
        #expect(r.controller.state.accessibilityValue.hasSuffix("changed=5"))
        #expect(r.log.value.last == "ack collection.add chunks=3 [applied=5] -")

        r.controller.undo()
        #expect(await r.settle())
        #expect(r.store.commandCount == 6 && r.controller.snapshot.quickCount == 0 && r.controller.targetMembers.isEmpty)
        #expect(r.log.value.last == "ack undo chunks=3 [reverted=5] -")
        #expect(r.controller.redoStep() == HistoryMenuStep(enabled: true, title: "Redo Add to Quick Collection (5 Photos)"))
        r.controller.redo()
        #expect(await r.settle())
        #expect(r.store.memberList(try #require(r.store.quickID)) == r.photos, "the photos return at their positions")
    }

    @MainActor
    @Test("B1: refusals name the reason and queue nothing: empty and duplicate names, a set into itself, a rule-less smart collection, no photos")
    func refusals() async throws {
        let r = await Self.rig(photos: 2)
        #expect(r.controller.createCollection(kind: .set, name: "Trips", parent: nil) == nil)
        #expect(r.controller.createCollection(kind: .manual, name: "Best", parent: nil) == nil)
        #expect(await r.settle())
        let trips = try #require(r.controller.snapshot.collections.first { $0.name == "Trips" }).id
        let best = try #require(r.controller.snapshot.collections.first { $0.name == "Best" }).id
        #expect(r.controller.createCollection(kind: .set, name: "Inner", parent: trips) == nil)
        #expect(await r.settle())
        let inner = try #require(r.controller.snapshot.collections.first { $0.name == "Inner" }).id
        let commands = r.store.commandCount

        #expect(r.controller.createCollection(kind: .manual, name: "   ", parent: nil) == "Type a name.")
        #expect(r.controller.createCollection(kind: .manual, name: "best", parent: nil)?.contains("already exists") == true, "names are compared case-folded")
        #expect(r.controller.createCollection(kind: .manual, name: "a\u{7}b", parent: nil) != nil)
        #expect(r.controller.createCollection(kind: .smart, name: "Smart", parent: nil) == "A smart collection needs a rule.")
        #expect(r.controller.createCollection(kind: .smart, name: "Smart", parent: nil, rule: LibraryRule(match: .all, rules: [])) == "Add at least one rule.")
        #expect(r.controller.createCollection(kind: .quick, name: "Quick", parent: nil) != nil)
        #expect(r.controller.rename(best, to: "trips")?.contains("already exists") == true)
        #expect(r.controller.rename(best, to: "Best") == nil, "the same name is not a command")
        #expect(r.controller.rename(CollectionID(), to: "X") != nil)
        #expect(r.controller.move(trips, under: inner) != nil && r.controller.move(trips, under: trips) != nil, "a set never moves into itself")
        #expect(r.controller.move(inner, under: best) != nil, "only a set holds collections")
        #expect(r.controller.move(best, under: nil) == nil, "already there: not a command")
        #expect(r.controller.add([], to: best) == "Select photos first.")
        #expect(r.controller.add([r.photos[0]], to: trips) != nil, "a set holds no photos")
        #expect(r.controller.remove([], from: best) != nil && r.controller.removeFromCatalog([]) != nil && r.controller.toggleTarget([]) != nil)
        #expect(r.controller.setTarget(trips) != nil, "only a collection is a target")
        #expect(r.controller.setRule(best, rule: Self.rule(3)) != nil)
        #expect(r.controller.saveQuickCollection(name: "Saved", clearAfter: false) == "The quick collection is empty.")
        #expect(r.controller.pendingCount == 0 && r.store.commandCount == commands, "nothing was queued")
        if case .ok(let name) = r.controller.validatedName(" Best ", under: trips) { #expect(name == "Best") } else { Issue.record("the same name under another set is fine") }
        // The quick collection's own top-level name stays free for its row (created by the first B).
        #expect(r.controller.createCollection(kind: .manual, name: "quick collection", parent: nil) != nil, "reserved at the top level")
        #expect(r.controller.rename(best, to: "Quick Collection") != nil || r.controller.snapshot.collection(best)?.parentID != nil)
        if case .ok = r.controller.validatedName("Quick Collection", under: trips) {} else { Issue.record("inside a set the name is free") }
        #expect(r.controller.pendingCount == 0 && r.store.commandCount == commands, "nothing was queued")

        // A read-only catalog and no catalog refuse every command with the reason.
        let readOnly = await Self.rig(photos: 1, writable: false)
        #expect(readOnly.controller.blockedReason == "This catalog is open read-only")
        #expect(readOnly.controller.add(readOnly.photos, to: nil) == "This catalog is open read-only")
        readOnly.controller.undo()
        #expect(readOnly.beeps.value == 1 && readOnly.log.value == ["refused collection.add", "refused undo"])
        #expect(readOnly.controller.undoStep().enabled == false && readOnly.store.commandCount == 0)
        // An older catalog (no collection tables) is open: the reason is the format, not "no catalog".
        readOnly.controller.catalogChanged(store: nil, writable: false, catalogOpen: true)
        #expect(readOnly.controller.blockedReason == "This catalog needs a format upgrade for collections" && !readOnly.controller.isAvailable)
        #expect(readOnly.controller.add(readOnly.photos, to: nil) == "This catalog needs a format upgrade for collections")
        readOnly.controller.catalogChanged(store: nil, writable: false)
        #expect(readOnly.controller.blockedReason == "No catalog is open" && readOnly.controller.snapshot == .empty)
    }

    @MainActor
    @Test("B3: B adds to the target collection, or removes when every photo is already in it; presses run in order; the target is a setting, not an undo step")
    func targetToggle() async throws {
        let r = await Self.rig(photos: 5)
        #expect(r.controller.snapshot.targetName == "Quick Collection")
        #expect(r.controller.toggleTarget([r.photos[0], r.photos[1]]) == nil)
        #expect(await r.settle())
        let quick = try #require(r.store.quickID)
        #expect(r.store.memberList(quick) == [r.photos[0], r.photos[1]] && r.controller.targetMembers == Set(r.photos[0...1]))
        #expect(r.controller.toggleTarget([r.photos[0], r.photos[1]]) == nil)
        #expect(await r.settle())
        #expect(r.store.memberList(quick).isEmpty, "every photo was in it: B removes")
        #expect(r.controller.toggleTarget([r.photos[0]]) == nil)
        #expect(r.controller.toggleTarget([r.photos[0], r.photos[1]]) == nil, "one of two is in it: B adds the other")
        #expect(await r.settle())
        #expect(r.store.memberList(quick) == [r.photos[0], r.photos[1]])
        #expect(r.log.value.last == "ack collection.add chunks=1 [applied=1,unchanged=1] -")

        // Three presses without waiting: three ops, each planned after the one before.
        for _ in 0..<3 { #expect(r.controller.toggleTarget([r.photos[2]]) == nil) }
        #expect(r.controller.pendingCount == 3 && r.controller.state == .saving(pending: 3))
        #expect(await r.settle())
        #expect(Array(r.store.kinds.suffix(3)) == [LibraryOpKind.collectionAdd, LibraryOpKind.collectionRemove, LibraryOpKind.collectionAdd])
        #expect(r.store.memberList(quick) == [r.photos[0], r.photos[1], r.photos[2]])

        // A collection as the target (Set as Target Collection at creation).
        #expect(r.controller.createCollection(kind: .manual, name: "Picks", parent: nil, setAsTarget: true) == nil)
        #expect(await r.settle())
        let picks = try #require(r.controller.snapshot.collections.first { $0.name == "Picks" }).id
        #expect(r.controller.snapshot.targetID == picks && r.controller.snapshot.targetName == "Picks" && r.controller.targetMembers.isEmpty)
        #expect(r.controller.undoStep().title == "Undo Create Collection “Picks”", "setting the target is not on the undo list")
        #expect(r.controller.toggleTarget([r.photos[3]]) == nil)
        #expect(await r.settle())
        #expect(r.store.memberList(picks) == [r.photos[3]] && r.controller.targetMembers == [r.photos[3]])
        #expect(r.store.memberList(quick).count == 3, "the quick collection is untouched")
        #expect(r.controller.undoStep().title == "Undo Add to Collection “Picks” (1 Photo)")
        #expect(r.controller.setTarget(nil) == nil)
        #expect(await r.settle())
        #expect(r.controller.snapshot.targetID == nil && r.controller.targetMembers == Set(r.photos[0...2]))
        #expect(r.controller.setTarget(nil) == nil)
        #expect(await r.settle())
        #expect(r.log.value.last == "nothing collection.setTarget", "already the target: nothing is written")
    }

    @MainActor
    @Test("B3: Save Quick Collection makes a collection of its photos; Clear empties it; each is one undo step")
    func quickCollectionCommands() async throws {
        let r = await Self.rig(photos: 3)
        #expect(r.controller.clearQuickCollection() == nil)
        #expect(await r.settle())
        #expect(r.log.value.last == "nothing collection.clear" && r.beeps.value == 1 && r.store.commandCount == 0)
        #expect(r.controller.add(r.photos, to: nil) == nil)
        #expect(await r.settle())
        #expect(r.controller.saveQuickCollection(name: "From Quick", clearAfter: true) == nil)
        #expect(await r.settle())
        let saved = try #require(r.controller.snapshot.collections.first { $0.name == "From Quick" })
        #expect(saved.photoCount == 3 && r.store.memberList(saved.id) == r.photos && r.controller.snapshot.quickCount == 0)
        #expect(Array(r.store.kinds.suffix(2)) == [LibraryOpKind.collectionCreate, LibraryOpKind.collectionClear])
        #expect(r.controller.undoStep().title == "Undo Clear Quick Collection (3 Photos)")
        r.controller.undo()
        #expect(await r.settle())
        #expect(r.controller.snapshot.quickCount == 3 && r.controller.snapshot.collection(saved.id) != nil)
        r.controller.undo()
        #expect(await r.settle())
        #expect(r.controller.snapshot.collection(saved.id) == nil, "undoing the creation removes the collection, not the photos")
        #expect(r.controller.snapshot.allPhotographsCount == 3 && r.controller.snapshot.quickCount == 3)
    }

    @MainActor
    @Test("B6: a chunk that fails ends its op: what committed stays and is one undo step, the failure says how far it got, and it is never Saved")
    func failureMidOp() async throws {
        let r = await Self.rig(photos: 5)
        r.controller.chunkSize = 2
        r.store.failAtAttempt[2] = PhotoError(.diskFull, safeDiagnostic: "full")
        #expect(r.controller.add(r.photos, to: nil) == nil)
        #expect(await r.settle())
        #expect(r.controller.state == .failed(code: .diskFull) && r.controller.state.text == "Not saved")
        #expect(r.controller.notice?.contains("stopped after 2 of 5 photos") == true && r.controller.notice?.contains("the disk is full") == true)
        #expect(r.log.value.contains("failed collection.add diskFull chunks=1"))
        #expect(r.controller.snapshot.quickCount == 2 && r.store.commandCount == 1, "the first chunk is saved; the third never ran")
        #expect(r.changed.value.count == 1, "views refresh for what was saved")
        #expect(r.controller.undoStep().title == "Undo Add to Quick Collection (5 Photos; applied to 2)")
        r.controller.undo()
        #expect(await r.settle())
        #expect(r.log.value.last == "ack undo chunks=1 [reverted=2] -" && r.controller.snapshot.quickCount == 0)
        #expect(r.controller.state.text == "Saved", "the next acknowledged command clears the failure")
        // A failure before anything committed: nothing saved, nothing to undo from it.
        r.store.failAtAttempt[4] = PhotoError(.databaseFailure, safeDiagnostic: "io")
        #expect(r.controller.createCollection(kind: .manual, name: "Never", parent: nil) == nil)
        #expect(await r.settle())
        #expect(r.controller.state == .failed(code: .databaseFailure) && r.controller.notice?.contains("was not saved") == true)
        #expect(r.controller.snapshot.collections.isEmpty)
    }

    /// ADR-115 area review finding 21: "Removed N photos from the catalog" was shown when the
    /// command was queued, before its COMMIT, and also when it then failed.
    @MainActor
    @Test("onSaved runs only after the op's last chunk is acknowledged: not while held, not after a failure, not when nothing changes")
    func onSavedOnlyAfterCommit() async throws {
        let r = await Self.rig(photos: 4)
        let saved = Box<[String]>([])
        r.store.closeGate()
        #expect(r.controller.removeFromCatalog([r.photos[0]]) { saved.value.append("remove") } == nil)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(saved.value.isEmpty, "nothing is said while the commit is held")
        r.store.openGate()
        #expect(await r.settle())
        #expect(saved.value == ["remove"])
        // A failed op never says it was done.
        r.store.failAtAttempt[r.store.attempts + 1] = PhotoError(.diskFull, safeDiagnostic: "full")
        #expect(r.controller.add([r.photos[1]], to: nil) { saved.value.append("add") } == nil)
        #expect(await r.settle())
        #expect(r.controller.state == .failed(code: .diskFull) && saved.value == ["remove"])
        // Nothing to remove (not in the quick collection): no done text either.
        #expect(r.controller.remove([r.photos[2]], from: nil) { saved.value.append("removeFromQuick") } == nil)
        #expect(await r.settle())
        #expect(saved.value == ["remove"])
        #expect(r.controller.add([r.photos[2]], to: nil) { saved.value.append("add") } == nil)
        #expect(await r.settle())
        #expect(saved.value == ["remove", "add"])
    }

    @MainActor
    @Test("B4: Remove from Catalog takes photos out of every source and count; ⌘Z restores them; the grid is told both times")
    func removeFromCatalog() async throws {
        let r = await Self.rig(photos: 4)
        #expect(r.controller.createCollection(kind: .manual, name: "Best", parent: nil, including: Array(r.photos[0...2])) == nil)
        #expect(await r.settle())
        let best = try #require(r.controller.snapshot.collections.first).id
        #expect(r.controller.removeFromCatalog([r.photos[0], r.photos[3], r.photos[0]]) == nil)
        #expect(await r.settle())
        #expect(r.contentChanges.value == 1 && r.changed.value.count == 1, "catalog content changed; no collection's definition did")
        #expect(r.controller.snapshot.allPhotographsCount == 2 && r.controller.snapshot.collection(best)?.photoCount == 2)
        #expect(r.log.value.last == "ack catalog.remove chunks=1 [applied=2] -")
        #expect(r.controller.undoStep().title == "Undo Remove from Catalog (2 Photos)")
        r.controller.undo()
        #expect(await r.settle())
        #expect(r.contentChanges.value == 2 && r.controller.snapshot.allPhotographsCount == 4 && r.controller.snapshot.collection(best)?.photoCount == 3)
        #expect(r.store.memberList(best) == Array(r.photos[0...2]), "membership is exactly as before")
        r.controller.redo()
        #expect(await r.settle())
        #expect(r.contentChanges.value == 3 && r.controller.snapshot.allPhotographsCount == 2)
        // Undo of an undo that has nothing left to change says so.
        r.controller.undo()
        #expect(await r.settle())
        r.controller.redo()
        r.controller.redo()
        #expect(await r.settle())
        #expect(r.log.value.last == "nothing redo" && r.beeps.value == 1)
    }

    @MainActor
    @Test("B1/B6: rename, move, edit a rule and delete a set with everything in it (the target resets); each undo restores exactly")
    func definitions() async throws {
        let r = await Self.rig(photos: 3)
        #expect(r.controller.createCollection(kind: .set, name: "Trips", parent: nil) == nil)
        #expect(await r.settle())
        let trips = try #require(r.controller.snapshot.collections.first).id
        #expect(r.controller.createCollection(kind: .manual, name: "Lisbon", parent: trips, including: [r.photos[0]], setAsTarget: true) == nil)
        #expect(r.controller.createCollection(kind: .smart, name: "Rated", parent: nil, rule: Self.rule(3)) == nil)
        #expect(await r.settle())
        let lisbon = try #require(r.controller.snapshot.collections.first { $0.name == "Lisbon" }).id
        let rated = try #require(r.controller.snapshot.collections.first { $0.name == "Rated" }).id
        #expect(r.controller.snapshot.targetID == lisbon && r.controller.snapshot.collection(rated)?.rule == Self.rule(3))

        #expect(r.controller.rename(lisbon, to: "Lisboa") == nil)
        #expect(r.controller.move(rated, under: trips) == nil)
        #expect(r.controller.setRule(rated, rule: Self.rule(4)) == nil)
        #expect(await r.settle())
        #expect(r.controller.snapshot.collection(lisbon)?.name == "Lisboa" && r.controller.snapshot.collection(rated)?.parentID == trips)
        #expect(r.controller.snapshot.collection(rated)?.rule == Self.rule(4))
        #expect(r.controller.setRule(rated, rule: Self.rule(4)) == nil)
        #expect(await r.settle())
        #expect(r.log.value.last == "nothing collection.setRule", "the same rule is not a command")
        #expect(r.controller.undoStep().title == "Undo Edit Smart Collection “Rated”")

        #expect(r.controller.delete(trips) == nil)
        #expect(await r.settle())
        #expect(r.controller.snapshot.collections.isEmpty && r.controller.snapshot.targetID == nil, "the set, its collections and the target are gone")
        let deletion = try #require(r.store.withLock { r.store.committed.last })
        #expect(Set(deletion.header.payload.deleted ?? []) == Set([trips, lisbon, rated]) && deletion.header.payload.deleted?.first == trips)
        #expect(deletion.header.payload.clearedTarget == true && deletion.header.payload.beforeTarget == lisbon)
        #expect(r.changed.value.last == Set([trips, lisbon, rated]))
        #expect(r.controller.snapshot.allPhotographsCount == 3, "the photos stay in the catalog")
        r.controller.undo()
        #expect(await r.settle())
        #expect(r.controller.snapshot.collections.count == 3 && r.controller.snapshot.targetID == lisbon)
        #expect(r.controller.snapshot.collection(lisbon)?.photoCount == 1)
        // Undo the rule edit, the move and the rename, in that order.
        for _ in 0..<3 { r.controller.undo() }
        #expect(await r.settle())
        #expect(r.controller.snapshot.collection(rated)?.rule == Self.rule(3) && r.controller.snapshot.collection(rated)?.parentID == nil)
        #expect(r.controller.snapshot.collection(lisbon)?.name == "Lisbon")
        #expect(Array(r.log.value.filter { $0.hasPrefix("ack ") }.suffix(3)) == Array(repeating: "ack undo chunks=1 [] reverted", count: 3))
    }

    @MainActor
    @Test("B6: one ⌘Z list: a rating batch and a collection op are undone and redone in the order they were made, each by its own path")
    func oneUndoList() async throws {
        let editStore = FakeEditStore()
        let photos = S05aBatchServiceTests.photos(editStore, 3).map(\.0)
        let service = S05aBatchServiceTests.service(editStore)
        #expect(await S05EditServiceTests.waitUntil { service.isReady })
        let r = await Self.rig(photos: 3, edits: (service, editStore), variants: photos)

        _ = try #require(service.setMetadata(.rating(try Rating(3)), on: [photos[0], photos[1]], scope: .selection).ticket)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        r.controller.libraryListsChanged()
        #expect(await S05EditServiceTests.waitUntil { r.controller.undoTops.undo != nil })
        #expect(r.controller.undoStep() == HistoryMenuStep(enabled: true, title: "Undo Rating 3 Stars (2 Photos)"))
        #expect(r.controller.add([photos[0]], to: nil) == nil)
        #expect(await r.settle())
        #expect(r.controller.undoStep().title == "Undo Add to Quick Collection (1 Photo)")

        // ⌘Z: the op on top, by the op path.
        r.controller.undo()
        #expect(await r.settle())
        #expect(r.controller.snapshot.quickCount == 0 && editStore.metadata(photos[0])?.rating.stars == 3, "the rating is untouched")
        #expect(r.controller.undoStep().title == "Undo Rating 3 Stars (2 Photos)" && r.controller.redoStep().title == "Redo Add to Quick Collection (1 Photo)")
        // ⌘Z again: the batch beneath it, by the durable edit path.
        r.controller.undo()
        #expect(await S05EditServiceTests.waitUntil { editStore.libraryLists.redo.count == 1 && service.pendingCount == 0 })
        #expect(editStore.metadata(photos[0])?.rating.stars == 0 && editStore.metadata(photos[1])?.rating.stars == 0)
        #expect(r.store.commandCount == 2, "the batch's undo wrote no Library op")
        r.controller.libraryListsChanged()
        #expect(await S05EditServiceTests.waitUntil { r.controller.undoTops.undo == nil })
        #expect(r.controller.undoStep().enabled == false && r.controller.redoStep().title == "Redo Rating 3 Stars (2 Photos)")

        // ⇧⌘Z twice: the batch, then the op.
        r.controller.redo()
        #expect(await S05EditServiceTests.waitUntil { editStore.libraryLists.undo.count == 1 && service.pendingCount == 0 })
        #expect(editStore.metadata(photos[0])?.rating.stars == 3)
        r.controller.libraryListsChanged()
        #expect(await S05EditServiceTests.waitUntil { r.controller.redoStep().title == "Redo Add to Quick Collection (1 Photo)" })
        r.controller.redo()
        #expect(await r.settle())
        #expect(r.controller.snapshot.quickCount == 1 && r.controller.redoStep().enabled == false)
        let lists = r.store.lists
        #expect(lists.undo.count == 2 && lists.redo.isEmpty)
        // A rating still saving is what the menu names.
        editStore.closeGate()
        _ = service.setMetadata(.pick(.picked), on: [photos[2]], scope: .selection)
        #expect(r.controller.undoStep() == service.libraryUndoStep() && r.controller.undoStep().enabled, "the pending batch: \(r.controller.undoStep().title)")
        editStore.openGate()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
    }

    @MainActor
    @Test("One submission order: an edit command and a Library op issued back-to-back commit in the order they were issued, either way round")
    func submissionOrderAcrossKinds() async throws {
        let editStore = FakeEditStore()
        let photos = S05aBatchServiceTests.photos(editStore, 4).map(\.0)
        let service = S05aBatchServiceTests.service(editStore)
        #expect(await S05EditServiceTests.waitUntil { service.isReady })
        let r = await Self.rig(photos: 4, edits: (service, editStore), variants: photos)
        func settled() async -> Bool {
            await S05EditServiceTests.waitUntil { r.controller.pendingCount == 0 && service.pendingCount == 0 }
        }

        // Edit, then op: the rating's commit is held; the op issued right after it must wait.
        editStore.closeGate()
        _ = try #require(service.setMetadata(.rating(try Rating(3)), on: [photos[0]], scope: .selection).ticket)
        #expect(r.controller.add([photos[0]], to: nil) == nil)
        try? await Task.sleep(for: .milliseconds(200))
        #expect(editStore.batchCommandCount == 0 && r.store.commandCount == 0, "the op never overtakes the edit issued before it")
        #expect(r.controller.state == .saving(pending: 1))
        editStore.openGate()
        #expect(await settled())
        #expect(r.store.withLock { r.store.editCommandsAtCommit } == [1], "the rating committed first")

        // Op, then edit: the op's commit is held; the flag issued right after it must wait,
        // while its badge is predicted at once.
        r.store.closeGate()
        #expect(r.controller.add([photos[1]], to: nil) == nil)
        _ = try #require(service.setMetadata(.pick(.picked), on: [photos[1]], scope: .selection).ticket)
        #expect(service.displayedMetadata(photos[1], acknowledged: .unmarked).pick == .picked, "predicted at once")
        try? await Task.sleep(for: .milliseconds(200))
        #expect(editStore.batchCommandCount == 1 && r.store.commandCount == 1, "the flag never overtakes the op issued before it")
        r.store.openGate()
        #expect(await settled())
        #expect(editStore.batchCommandCount == 2 && r.store.withLock { r.store.editCommandsAtCommit } == [1, 1])

        // Five commands of both kinds without waiting: label, op, rating, op (two chunks), flag.
        r.controller.chunkSize = 1
        _ = try #require(service.setMetadata(.colorLabel(.red), on: [photos[2]], scope: .selection).ticket)
        #expect(r.controller.add([photos[2]], to: nil) == nil)
        _ = try #require(service.setMetadata(.rating(try Rating(5)), on: [photos[3]], scope: .selection).ticket)
        #expect(r.controller.remove([photos[0], photos[1]], from: nil) == nil)
        _ = try #require(service.setMetadata(.pick(.rejected), on: [photos[3]], scope: .selection).ticket)
        #expect(await settled())
        #expect(r.store.withLock { r.store.editCommandsAtCommit } == [1, 1, 3, 4, 4], "each op chunk sits between its neighbours")
        #expect(editStore.batchCommandCount == 5)
        // The one Library list holds all nine commands in the order they were issued.
        let lists = r.store.lists
        let kinds = lists.undo.map { entry -> String in
            if case .op = entry { return "op" }
            return "batch"
        }
        #expect(kinds == ["batch", "op", "op", "batch", "batch", "op", "batch", "op", "batch"] && lists.redo.isEmpty)

        // A halted edit queue refuses the op that waited for it; nothing is planned on top.
        editStore.failures = [(PhotoError(.diskFull, safeDiagnostic: "full"), 1)]
        _ = service.setMetadata(.rating(try Rating(1)), on: [photos[0]], scope: .selection)
        #expect(r.controller.add([photos[3]], to: nil) == nil)
        #expect(await S05EditServiceTests.waitUntil { r.controller.pendingCount == 0 })
        #expect(service.failure != nil && r.log.value.last == "refused collection.add" && r.store.commandCount == 5)
        #expect(r.controller.blockedReason?.contains("Saving failed") == true)
    }

    @MainActor
    @Test("One submission order: ⌘Z of a rating batch, then B at once: the undo commits first and the add never buries the batch")
    func undoBatchThenAdd() async throws {
        let editStore = FakeEditStore()
        let photos = S05aBatchServiceTests.photos(editStore, 2).map(\.0)
        let service = S05aBatchServiceTests.service(editStore)
        #expect(await S05EditServiceTests.waitUntil { service.isReady })
        let r = await Self.rig(photos: 2, edits: (service, editStore), variants: photos)
        _ = try #require(service.setMetadata(.rating(try Rating(3)), on: [photos[0]], scope: .selection).ticket)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        r.controller.libraryListsChanged()
        #expect(await S05EditServiceTests.waitUntil { r.controller.undoTops.undo != nil })

        // The batch's undo is held at the edit store; the add issued right after ⌘Z must wait.
        editStore.closeGate()
        r.controller.undo()
        #expect(r.controller.add([photos[1]], to: nil) == nil)
        try? await Task.sleep(for: .milliseconds(200))
        #expect(r.store.commandCount == 0, "the add never overtakes the ⌘Z issued before it")
        editStore.openGate()
        #expect(await S05EditServiceTests.waitUntil { r.controller.pendingCount == 0 && service.pendingCount == 0 })
        #expect(editStore.metadata(photos[0])?.rating.stars == 0, "the rating was undone")
        #expect(editStore.libraryLists.redo.count == 1 && r.store.commandCount == 1)
        #expect(r.store.withLock { r.store.editCommandsAtCommit } == [2], "the add committed after the batch and its undo")
    }

    @MainActor
    @Test("ADR-129 (S20a test05): while a streamed batch is being written, Library Undo/Redo are disabled and ⌘Z/⇧⌘Z are refused, whatever is on top")
    func streamedBatchBlocksLibraryMoves() async throws {
        let editStore = FakeEditStore()
        let photos = S05aBatchServiceTests.photos(editStore, 2).map(\.0)
        let service = S05aBatchServiceTests.service(editStore)
        #expect(await S05EditServiceTests.waitUntil { service.isReady })
        let r = await Self.rig(photos: 2, edits: (service, editStore), variants: photos)
        _ = try #require(service.setMetadata(.rating(try Rating(3)), on: [photos[0]], scope: .selection).ticket)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        r.controller.libraryListsChanged()
        #expect(await S05EditServiceTests.waitUntil { r.controller.undoTops.undo != nil })
        #expect(r.controller.undoStep() == HistoryMenuStep(enabled: true, title: "Undo Rating 3 Stars (1 Photo)"))

        // A streamed batch (Auto Tone on each photo) begins: nothing is pending between its chunks.
        service.setStreamedBatch(BatchID())
        #expect(service.pendingCount == 0)
        #expect(r.controller.undoStep() == HistoryMenuStep(enabled: false, title: "Undo (Auto Tone is still running)"), "\(r.controller.undoStep())")
        #expect(r.controller.redoStep().enabled == false)
        // ⌘Z between chunks (a key equivalent that reached the controller anyway) is refused.
        let beeps = r.beeps.value
        r.controller.undo()
        #expect(await S05EditServiceTests.waitUntil { r.controller.pendingCount == 0 && service.pendingCount == 0 })
        try? await Task.sleep(for: .milliseconds(100))
        #expect(editStore.metadata(photos[0])?.rating.stars == 3, "the batch beneath the streamed one was not undone")
        #expect(editStore.libraryLists.redo.isEmpty && r.log.value.last == "refused undo" && r.beeps.value == beeps + 1)

        // A ⌘Z accepted before the batch began, whose step runs while it streams, is refused then.
        service.setStreamedBatch(nil)
        r.store.closeGate()
        #expect(r.controller.add([photos[1]], to: nil) == nil)
        r.controller.undo()
        service.setStreamedBatch(BatchID())
        r.store.openGate()
        #expect(await r.settle())
        try? await Task.sleep(for: .milliseconds(100))
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        #expect(r.controller.snapshot.quickCount == 1 && r.store.commandCount == 1 && r.log.value.last == "refused undo")

        // A collection op on top is refused as well while the batch streams.
        #expect(r.controller.undoStep().enabled == false)
        r.controller.undo()
        #expect(await r.settle())
        #expect(r.controller.snapshot.quickCount == 1 && r.store.commandCount == 1 && r.log.value.last == "refused undo")

        // The batch ends: ⌘Z works again, by the right path.
        service.setStreamedBatch(nil)
        #expect(await S05EditServiceTests.waitUntil { r.controller.undoStep().enabled })
        #expect(r.controller.undoStep().title == "Undo Add to Quick Collection (1 Photo)")
        r.controller.undo()
        #expect(await r.settle())
        #expect(r.controller.snapshot.quickCount == 0 && r.store.commandCount == 2)
    }

    @MainActor
    @Test("Close waits for accepted commands: drain reports a timeout while a commit is held, then completes")
    func drain() async throws {
        let r = await Self.rig(photos: 2)
        r.store.closeGate()
        #expect(r.controller.add(r.photos, to: nil) == nil)
        #expect(await r.controller.drain(timeout: .milliseconds(150)) == false)
        r.store.openGate()
        #expect(await r.controller.drain(timeout: .seconds(5)))
        #expect(r.controller.state.text == "Saved" && r.controller.snapshot.quickCount == 2)
        // The admission bound: at most `capacity` accepted commands wait at once.
        r.store.closeGate()
        for _ in 0..<CollectionsController.capacity { #expect(r.controller.toggleTarget([r.photos[0]]) == nil) }
        #expect(r.controller.toggleTarget([r.photos[0]]) == "Saving… waiting for disk")
        r.store.openGate()
        #expect(await r.controller.drain(timeout: .seconds(10)))
    }
}
