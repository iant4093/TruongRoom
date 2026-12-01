import Foundation
import PhotoDomain
import Testing

/// S19b domain values (S19 brief sections 2.3, 4, 5.2 and 6.1): collection names and keys, the
/// collections snapshot (order, sets, cycles), Library op kinds and payloads, folder path rules,
/// the folder tree and the journal reconciliation rule in every disk state.
@Suite("S19b domain values: collections, Library ops, folders")
struct S19bDomainTests {
    // MARK: Collection names

    /// The shared fixture list of the brief (ß, Turkish İ, combining marks, full-width).
    static let names = ["Best", "best", "Straße", "STRASSE", "İstanbul", "istanbul", "Cafe\u{301}", "Café", "ＡＢＣ", "abc", " padded ", "a/b"]

    @Test("Name keys follow the Copy-destination rule (NFC + case folding) on the shared fixture list")
    func nameKeysMatchTheImportRule() {
        for name in Self.names {
            #expect(CollectionName.key(name) == ImportPaths.destinationKey(name), "key of \(name)")
        }
        #expect(CollectionName.key("Best") == CollectionName.key("best"))
        #expect(CollectionName.key("Cafe\u{301}") == CollectionName.key("Café"), "NFD and NFC spellings are one name")
        #expect(CollectionName.key("Best") != CollectionName.key("Bests"))
    }

    @Test("A typed name is trimmed and NFC; empty, over-long and control characters are refused")
    func nameNormalization() {
        #expect(CollectionName.normalized("  Best  ") == "Best")
        let composed = CollectionName.normalized("Cafe\u{301}")
        #expect(composed.map { Array($0.unicodeScalars).count } == 4, "stored precomposed")
        #expect(CollectionName.normalized("") == nil && CollectionName.normalized("   ") == nil)
        #expect(CollectionName.normalized("a\u{7}b") == nil && CollectionName.normalized("a\nb") == nil)
        #expect(CollectionName.normalized(String(repeating: "x", count: 256)) != nil)
        #expect(CollectionName.normalized(String(repeating: "x", count: 257)) == nil)
        #expect(CollectionName.normalized("Trips / 2026") == "Trips / 2026", "a slash is an ordinary character in a collection name")
    }

    // MARK: Snapshot

    static func record(_ kind: CollectionKind, _ name: String, parent: CollectionID? = nil, id: CollectionID = CollectionID()) -> CollectionRecord {
        CollectionRecord(id: id, kind: kind, parentID: parent, name: name, photoCount: kind == .set ? nil : 0, createdSequence: 1)
    }

    @Test("Children are sorted by name key, then spelling, then ID; subtrees list parents first; a set never moves into itself")
    func snapshotOrderAndSets() {
        let trips = Self.record(.set, "Trips")
        let inner = Self.record(.set, "2026", parent: trips.id)
        let best = Self.record(.manual, "best", parent: inner.id)
        let alpha = Self.record(.manual, "alpha")
        let zeta = Self.record(.smart, "Zeta")
        let beta = Self.record(.manual, "Beta")
        let snapshot = CollectionsSnapshot(
            collections: [zeta, best, trips, inner, beta, alpha], quickCollectionID: nil, quickCount: 0, targetID: best.id,
            allPhotographsCount: 0, previousImportCount: 0
        )
        #expect(snapshot.children(of: nil).map(\.name) == ["alpha", "Beta", "Trips", "Zeta"])
        #expect(snapshot.children(of: trips.id).map(\.name) == ["2026"])
        #expect(snapshot.subtree(of: trips.id) == [trips.id, inner.id, best.id])
        #expect(snapshot.ancestors(of: best.id) == [inner.id, trips.id])
        #expect(snapshot.canMove(best.id, under: trips.id) && snapshot.canMove(best.id, under: nil))
        #expect(!snapshot.canMove(trips.id, under: inner.id), "a set cannot move into its own subtree")
        #expect(!snapshot.canMove(trips.id, under: trips.id))
        #expect(!snapshot.canMove(alpha.id, under: beta.id), "only a set holds collections")
        #expect(snapshot.targetName == "best")
        #expect(CollectionsSnapshot.empty.targetName == "Quick Collection")
    }

    /// ADR-115 area review finding 10b: a smart collection inside a set whose rule cannot be read
    /// adds nothing to the set; the snapshot names that state so the panel can say so.
    @Test("A set with an unreadable smart collection inside, at any depth, is partly shown; a newer-build rule wins over a damaged one")
    func unreadableSmartInsideSets() {
        let outer = Self.record(.set, "Outer")
        let inner = Self.record(.set, "Inner", parent: outer.id)
        let other = Self.record(.set, "Other")
        let readable = CollectionRecord(id: CollectionID(), kind: .smart, parentID: outer.id, name: "Fives", photoCount: 3,
                                        rule: LibraryRule(match: .all, rules: []), ruleState: .readable, createdSequence: 1)
        let damaged = CollectionRecord(id: CollectionID(), kind: .smart, parentID: inner.id, name: "Broken", photoCount: nil,
                                       ruleState: .damaged, createdSequence: 1)
        var snapshot = CollectionsSnapshot(collections: [outer, inner, other, readable, damaged], quickCollectionID: nil, quickCount: 0,
                                           targetID: nil, allPhotographsCount: 0, previousImportCount: 0)
        #expect(snapshot.unreadableSmart(inside: outer.id) == .damaged && snapshot.unreadableSmart(inside: inner.id) == .damaged)
        #expect(snapshot.unreadableSmart(inside: other.id) == nil)
        let newer = CollectionRecord(id: CollectionID(), kind: .smart, parentID: outer.id, name: "Newer", photoCount: nil,
                                     ruleState: .needsNewerBuild, createdSequence: 1)
        snapshot = CollectionsSnapshot(collections: [outer, inner, other, readable, damaged, newer], quickCollectionID: nil, quickCount: 0,
                                       targetID: nil, allPhotographsCount: 0, previousImportCount: 0)
        #expect(snapshot.unreadableSmart(inside: outer.id) == .needsNewerBuild && snapshot.unreadableSmart(inside: inner.id) == .damaged)
        #expect(snapshot.unreadableSmart(inside: damaged.id) == nil, "a smart collection itself is not a set")
    }

    // MARK: Ops

    @Test("Op kinds: undoable kinds, photo kinds and the command kind of each (undo and redo are library.undo / library.redo)")
    func opKinds() {
        #expect(LibraryOpKind.commandKind(LibraryOpKind.collectionAdd) == "collection.add")
        #expect(LibraryOpKind.commandKind(LibraryOpKind.undo) == "library.undo" && LibraryOpKind.commandKind(LibraryOpKind.redo) == "library.redo")
        #expect(!LibraryOpKind.undoable.contains(LibraryOpKind.collectionSetTarget), "the target is a setting, not an undo step")
        #expect(LibraryOpKind.undoable.contains(LibraryOpKind.catalogRemove))
        // S19b's 12 kinds plus S20c's 8 (variant.create/rename, five stack replacements, stack.setCollapsed; batch B1-E).
        #expect(LibraryOpKind.variantStackKinds.count == 8)
        // Batch B1-H: plus S19d's folder.syncMark, a photo-item kind that is not an undo step by design (it records what the
        // disk shows; the next synchronization marks again).
        #expect(LibraryOpKind.all.count == 12 + 8 + 1 && LibraryOpKind.commandKinds.count == 12 + 8 + 1)
        #expect(LibraryOpKind.itemKinds.subtracting([LibraryOpKind.folderSyncMark]).isSubset(of: LibraryOpKind.undoable))
        #expect(!LibraryOpKind.undoable.contains(LibraryOpKind.folderSyncMark))
    }

    @Test("A payload is sorted-key JSON; absent fields are omitted and decode as nil; rules travel as base64")
    func payloadEncoding() throws {
        let collection = try CollectionID(string: "c0000000-0000-4000-8000-000000000001")
        var payload = LibraryOpPayload(chunks: 2, collection: collection)
        payload.name = "Best"
        payload.rule = Data("{}".utf8)
        let bytes = try CanonicalJSON.encode(payload)
        #expect(String(decoding: bytes, as: UTF8.self)
            == #"{"chunks":2,"collection":"c0000000-0000-4000-8000-000000000001","name":"Best","rule":"e30=","v":1}"#)
        let decoded = try CanonicalJSON.decode(LibraryOpPayload.self, from: bytes)
        #expect(decoded == payload && decoded.parent == nil && decoded.deleted == nil && decoded.outcome == nil)
        #expect(try CanonicalJSON.encode(decoded) == bytes, "encoding is stable")
    }

    @Test("Labels state the scope with counts and stay within the 256-character column")
    func labels() {
        #expect(LibraryOpLabels.add(count: 3, to: "Best", quick: false) == "Add to Collection “Best” (3 Photos)")
        #expect(LibraryOpLabels.add(count: 1, to: "", quick: true) == "Add to Quick Collection (1 Photo)")
        #expect(LibraryOpLabels.removeFromCatalog(count: 2) == "Remove from Catalog (2 Photos)")
        #expect(LibraryOpLabels.create(.set, name: "Trips", count: 0) == "Create Collection Set “Trips”")
        let long = LibraryOpLabels.bounded(LibraryOpLabels.rename(.manual, from: String(repeating: "a", count: 200), to: String(repeating: "b", count: 200)))
        #expect(long.unicodeScalars.count == 256 && long.hasSuffix("…"))
        #expect(LibraryOpLabels.bounded("") == "Library change")
    }

    @Test("Sources: stored values for the accessibility fact; collections are the hand-edited sources")
    func sources() throws {
        let root = try SourceRootID(string: "10000000-0000-4000-8000-000000000001")
        let collection = try CollectionID(string: "c0000000-0000-4000-8000-000000000002")
        #expect(LibrarySource.allPhotographs.storedValue == "all" && LibrarySource.quickCollection.storedValue == "quick")
        #expect(LibrarySource.previousImport.storedValue == "previousImport")
        #expect(LibrarySource.collection(collection).storedValue == "collection:c0000000-0000-4000-8000-000000000002")
        #expect(LibrarySource.folder(root: root, path: "2026/trip", includeSubfolders: true).storedValue
            == "folder:10000000-0000-4000-8000-000000000001:recursive:2026/trip")
        #expect(LibrarySource.folder(root: root, path: "", includeSubfolders: false).storedValue == "folder:10000000-0000-4000-8000-000000000001:direct:")
        #expect(LibrarySource.quickCollection.isCollection && LibrarySource.collection(collection).isCollection)
        #expect(!LibrarySource.allPhotographs.isCollection && !LibrarySource.previousImport.isCollection)
    }

    @Test("Sources round-trip through their stored value (the per-catalog selected source); anything else is nil")
    func storedSources() throws {
        let root = try SourceRootID(string: "10000000-0000-4000-8000-000000000001")
        let collection = try CollectionID(string: "c0000000-0000-4000-8000-000000000002")
        let sources: [LibrarySource] = [
            .allPhotographs, .quickCollection, .previousImport, .collection(collection),
            .folder(root: root, path: "", includeSubfolders: true), .folder(root: root, path: "2026/trip", includeSubfolders: false),
            .folder(root: root, path: "a:b/c d/é", includeSubfolders: true),
        ]
        for source in sources { #expect(LibrarySource(storedValue: source.storedValue) == source, "\(source.storedValue)") }
        for bad in ["", "All", "collection:", "collection:nope", "collection:c0000000-0000-4000-8000-00000000000", "folder:",
                    "folder:10000000-0000-4000-8000-000000000001", "folder:10000000-0000-4000-8000-000000000001:sideways:a",
                    "folder:10000000-0000-4000-8000-000000000001:recursive:../a", "folder:10000000-0000-4000-8000-000000000001:direct:a//b",
                    "folder:not-a-uuid:recursive:a", "keyword:c0000000-0000-4000-8000-000000000002"] {
            #expect(LibrarySource(storedValue: bad) == nil, "\(bad)")
        }
    }

    // MARK: Folder paths

    @Test("Folder names: trimmed and NFC; empty, over-long, slash, colon, control characters and a leading dot are refused")
    func folderNames() {
        func problem(_ name: String) -> FolderNameProblem? {
            if case .failure(let problem) = FolderPaths.validatedName(name) { return problem }
            return nil
        }
        #expect((try? FolderPaths.validatedName(" 2026 Lisbon ").get()) == "2026 Lisbon")
        #expect(problem("") == .empty && problem("   ") == .empty)
        #expect(problem("a/b") == .forbiddenCharacter && problem("a:b") == .forbiddenCharacter && problem("a\u{0}b") == .forbiddenCharacter)
        #expect(problem(".hidden") == .leadingDot && problem("..") == .leadingDot)
        #expect(problem(String(repeating: "é", count: 128)) == .tooLong, "255 bytes, not characters")
        #expect(problem(String(repeating: "x", count: 255)) == nil)
    }

    @Test("Paths are cut and compared as bytes: parents, joins, containment (a is not ab), ranges and prefix rewrites")
    func folderPaths() {
        #expect(FolderPaths.parent(of: "a/b/c") == "a/b" && FolderPaths.parent(of: "a") == "" && FolderPaths.parent(of: "") == "")
        #expect(FolderPaths.lastComponent(of: "a/b/c") == "c" && FolderPaths.lastComponent(of: "a") == "a")
        #expect(FolderPaths.join("", "a") == "a" && FolderPaths.join("a/b", "c") == "a/b/c")
        #expect(FolderPaths.isSameOrInside("a/b/c.CR3", folder: "a") && FolderPaths.isSameOrInside("a", folder: "a"))
        #expect(!FolderPaths.isSameOrInside("ab/c.CR3", folder: "a"), "a prefix of the name is not the folder")
        #expect(FolderPaths.isSameOrInside("anything", folder: ""))
        let range = FolderPaths.childRange(of: "a/b")
        #expect(range?.lower == "a/b/" && range?.upper == "a/b0")
        #expect(FolderPaths.childRange(of: "") == nil)
        #expect(FolderPaths.rewritten("a/b/c.CR3", from: "a/b", to: "x") == "x/c.CR3")
        #expect(FolderPaths.rewritten("a/b", from: "a/b", to: "x/y") == "x/y")
        #expect(FolderPaths.rewritten("a/bc/d.CR3", from: "a/b", to: "x") == nil)
        #expect(FolderPaths.folders(above: "a/b/c.CR3") == ["a/b", "a"] && FolderPaths.folders(above: "c.CR3").isEmpty)
        #expect(FolderPaths.depth("") == 0 && FolderPaths.depth("a/b") == 2)
        // NFC and NFD spellings are different bytes: one is never taken for the other's folder.
        let composed = "caf\u{e9}"
        let decomposed = "cafe\u{301}"
        #expect(!FolderPaths.isSameOrInside("\(decomposed)/x.CR3", folder: composed))
        #expect(FolderPaths.rewritten("\(decomposed)/x.CR3", from: composed, to: "y") == nil)
        #expect(FolderPaths.isValidFolderPath("") && FolderPaths.isValidFolderPath("a/b") && !FolderPaths.isValidFolderPath("a/../b")
            && !FolderPaths.isValidFolderPath("/a"))
    }

    // MARK: Folder tree

    @Test("The tree: every folder above a counted or in-app folder exists; totals include subfolders; children sort by name")
    func folderTree() throws {
        let root = try SourceRootID(string: "10000000-0000-4000-8000-000000000001")
        let tree = FolderTreeBuilder.build(
            rootID: root, rootName: "Pictures", directCounts: ["": 1, "2026/trip/day1": 4, "2026/trip": 2, "2025": 3, "b": 0],
            explicitFolders: ["2026/new", "Archive"]
        )
        #expect(tree.name == "Pictures" && tree.path == "" && tree.directCount == 1 && tree.totalCount == 10)
        #expect(tree.children.map(\.name) == ["2025", "2026", "Archive", "b"])
        let year = try #require(tree.node(at: "2026"))
        #expect(year.directCount == 0 && year.totalCount == 6 && year.children.map(\.name) == ["new", "trip"])
        #expect(tree.node(at: "2026/trip")?.totalCount == 6 && tree.node(at: "2026/trip/day1")?.directCount == 4)
        #expect(tree.node(at: "2026/new")?.totalCount == 0, "an in-app folder shows before it holds a photo")
        #expect(tree.node(at: "2026/tri") == nil && tree.node(at: "missing") == nil)
        #expect(tree.allPaths.count == 8 && tree.allPaths.first == "")
        #expect(FolderTreeBuilder.build(rootID: root, rootName: "Empty", directCounts: [:], explicitFolders: []).children.isEmpty)
    }

    // MARK: Journal reconciliation

    @Test("A pending rename or move is reconciled from the disk in all four states; a new subfolder in both")
    func journalRule() {
        for kind in [FolderOpKind.rename, .move] {
            #expect(FolderJournalRule.decide(kind, disk: FolderDiskState(fromExists: false, toExists: true)) == .completed)
            #expect(FolderJournalRule.decide(kind, disk: FolderDiskState(fromExists: true, toExists: false)) == .rolledBack)
            #expect(FolderJournalRule.decide(kind, disk: FolderDiskState(fromExists: true, toExists: true)) == .conflict)
            #expect(FolderJournalRule.decide(kind, disk: FolderDiskState(fromExists: false, toExists: false)) == .conflict)
        }
        #expect(FolderJournalRule.decide(.create, disk: FolderDiskState(fromExists: false, toExists: true)) == .completed)
        #expect(FolderJournalRule.decide(.create, disk: FolderDiskState(fromExists: false, toExists: false)) == .rolledBack)
        #expect(FolderOpKind.rename.commandKind == "folder.rename" && FolderOpKind(commandKind: "folder.create") == .create)
        #expect(FolderOpKind(commandKind: "folder.finish") == nil && FolderOpKind(commandKind: "collection.add") == nil)
        #expect(FolderOpKind.commandKinds == ["folder.rename", "folder.move", "folder.create", "folder.finish", "folder.relocate"])
    }
}
