import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// S19b folder journal (S19 brief section 5.2; acceptance B5, B7): the catalog side of a journaled
/// rename, move and new subfolder (begin → finish, each one command and one transaction), the
/// refusals that keep the catalog from naming a path twice, and Locate Missing Folder. The disk
/// step is PhotoFiles' (S19bFolderRenameTests); the two together under kills are the
/// DurabilityHost cases and RU-6. Location keys here are synthetic: the key rule is checked by
/// the verifier from real files (V92 with `--root`) in the real-use scenarios.
@Suite("S19b folder journal: begin, finish, reconcile states, Locate Missing Folder", .serialized)
struct S19bFolderJournalTests {
    static let paths = [
        "top.CR3", "trip/a.CR3", "trip/b.CR3", "trip/day1/c.CR3", "trip/day1/raw/d.CR3", "trip/day10/e.CR3", "trip2/f.CR3", "é/g.CR3",
    ]

    static func locations(_ store: GRDBCatalogStore) async throws -> [String] {
        try await store.pool.read { db in try String.fetchAll(db, sql: "SELECT relative_path FROM asset_locations ORDER BY relative_path") }
    }

    static func journal(_ store: GRDBCatalogStore) async throws -> [String] {
        try await store.pool.read { db in
            try Row.fetchAll(db, sql: "SELECT f.from_path, f.to_path, f.state, f.affected_count FROM folder_ops f JOIN commands c ON c.command_id = f.command_id ORDER BY c.sequence")
                .map { "\($0["from_path"] as String)>\($0["to_path"] as String):\($0["state"] as String):\($0["affected_count"] as Int64)" }
        }
    }

    static func expectVerified(_ c: S05.Catalog, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await c.store.close()
        let verification = try S05.verify(c.paths)
        #expect(verification.passed, "verifier: \(verification.failed) \(verification.output.prefix(1200))", sourceLocation: sourceLocation)
    }

    @Test("B5/B7: a rename is begin (pending, nothing else changes) then finish (every location under the old path rewritten in one transaction)")
    func renameBeginFinish() async throws {
        let c = try await S19b.catalog("s19b-rename", paths: Self.paths)
        defer { c.workspace.remove() }
        let root = S19b.root(c, photo: 0)
        let before = try await Self.locations(c.store)
        let counts = try await S19b.historyCounts(c.store)
        let lists = try await S19b.lists(c.store)
        let id = FolderOpID()
        let beginCommand = CommandID()

        let began = try await S19b.begin(c.store, .rename, root: root, from: "trip", to: "journey", id: id, commandID: beginCommand)
        #expect(began.folderOp == id && began.state == .pending && began.rewritten == 0)
        let pending = try await c.store.pendingFolderOps()
        #expect(pending.map(\.id) == [id] && pending.first?.kind == .rename && pending.first?.affectedCount == 5 && pending.first?.fromPath == "trip")
        #expect(try await Self.locations(c.store) == before, "begin changes no location")
        // The same begin again returns the recorded result and writes nothing.
        let commands = try await S05.count(c.store, "commands")
        #expect(try await S19b.begin(c.store, .rename, root: root, from: "trip", to: "journey", id: id, commandID: beginCommand) == began)
        let commandCount = try await S05.count(c.store, "commands")
        let folderOpCount = try await S05.count(c.store, "folder_ops")
        #expect(commandCount == commands && folderOpCount == 1)
        // One operation per root at a time; Locate Missing Folder waits too.
        #expect(await caughtPhotoErrorAsync { _ = try await S19b.begin(c.store, .rename, root: root, from: "trip2", to: "other") }?.code == .invalidInput)
        let relocation = FolderRelocation(
            commandID: CommandID(), intent: Data(#"{"action":"folder.relocate"}"#.utf8), rootID: root, newRoot: nil,
            rewrites: try await S19b.rewrites(c.store, root: root, from: "trip2", to: "moved")
        )
        #expect(await caughtPhotoErrorAsync { _ = try await c.store.relocateFolder(relocation) }?.code == .invalidInput)

        // finish: exactly one rewrite per location under the old path, each to the same path under the new one.
        let rewrites = try await S19b.rewrites(c.store, root: root, from: "trip", to: "journey")
        #expect(rewrites.count == 5)
        #expect(await caughtPhotoErrorAsync { _ = try await S19b.finish(c.store, id, .completed, rewrites: Array(rewrites.dropLast())) }?.code == .invalidInput,
                "a rewrite is missing")
        var elsewhere = rewrites
        elsewhere[0] = FolderLocationRewrite(locationID: rewrites[0].locationID, relativePath: "elsewhere/a.CR3", locationKey: rewrites[0].locationKey)
        #expect(await caughtPhotoErrorAsync { _ = try await S19b.finish(c.store, id, .completed, rewrites: elsewhere) }?.code == .invalidInput,
                "a rewrite moves its file somewhere else")
        var twice = rewrites
        twice[1] = rewrites[0]
        #expect(await caughtPhotoErrorAsync { _ = try await S19b.finish(c.store, id, .completed, rewrites: twice) }?.code == .invalidInput)
        #expect(await caughtPhotoErrorAsync { _ = try await S19b.finish(c.store, id, .pending) }?.code == .invalidInput)
        #expect(await caughtPhotoErrorAsync { _ = try await S19b.finish(c.store, id, .rolledBack, rewrites: rewrites) }?.code == .invalidInput)
        #expect(try await Self.locations(c.store) == before, "a refused finish changes nothing")
        #expect(try await c.store.pendingFolderOps().count == 1)

        let finishCommand = CommandID()
        let finished = try await S19b.finish(c.store, id, .completed, rewrites: rewrites, commandID: finishCommand)
        #expect(finished.state == .completed && finished.rewritten == 5 && finished.sequence > began.sequence)
        let expected = before.map { FolderPaths.rewritten($0, from: "trip", to: "journey") ?? $0 }.sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }
        #expect(try await Self.locations(c.store) == expected)
        #expect(expected.contains("journey/day1/raw/d.CR3") && expected.contains("trip2/f.CR3") && !expected.contains { $0.hasPrefix("trip/") })
        #expect(try await c.store.pendingFolderOps().isEmpty)
        #expect(try await Self.journal(c.store) == ["trip>journey:completed:5"])
        // The new keys are the rewrites' keys; every other location keeps its own.
        let keys = try await c.store.pool.read { db in
            try Row.fetchAll(db, sql: "SELECT location_id, location_key FROM asset_locations").reduce(into: [Data: Data]()) { $0[$1["location_id"] as Data] = $1["location_key"] as Data }
        }
        for rewrite in rewrites { #expect(keys[Data(rewrite.locationID.networkOrderBytes)] == Data(rewrite.locationKey.bytes)) }
        #expect(keys[Data(c.photos[0].locationID.networkOrderBytes)] == Data(c.photos[0].sourceLocationKey.bytes), "a file outside the folder keeps its key")
        // The grid's folder source follows.
        let inJourney = try await c.store.variantIDs(matching: LibraryQueryRequest(source: .folder(root: root, path: "journey", includeSubfolders: true)))
        #expect(Set(inJourney.variantIDs) == Set(c.variants[1...5]))
        #expect(try await c.store.variantIDs(matching: LibraryQueryRequest(source: .folder(root: root, path: "trip", includeSubfolders: true))).variantIDs.isEmpty)
        let tree = try #require(try await c.store.foldersSnapshot().root(root)?.tree)
        #expect(tree.node(at: "journey")?.totalCount == 5 && tree.node(at: "journey/day1/raw")?.directCount == 1 && tree.node(at: "trip") == nil)
        // Replay of the finish returns its record; another finish finds nothing pending.
        #expect(try await S19b.finish(c.store, id, .completed, rewrites: rewrites, commandID: finishCommand) == finished)
        #expect(await caughtPhotoErrorAsync { _ = try await S19b.finish(c.store, id, .completed, rewrites: rewrites) }?.code == .invalidInput)
        // A folder operation is not an edit and not a Library undo step (WF-04, V96).
        #expect(try await S19b.historyCounts(c.store) == counts)
        #expect(try await S19b.lists(c.store) == lists)
        try await Self.expectVerified(c)
    }

    @Test("B5: a pending row ends as rolledBack or conflict without touching a location; then the next operation may begin")
    func rolledBackAndConflict() async throws {
        let c = try await S19b.catalog("s19b-rollback", paths: Self.paths)
        defer { c.workspace.remove() }
        let root = S19b.root(c, photo: 0)
        let before = try await Self.locations(c.store)
        let first = FolderOpID()
        _ = try await S19b.begin(c.store, .rename, root: root, from: "trip", to: "journey", id: first)
        let rolledBack = try await S19b.finish(c.store, first, .rolledBack)
        #expect(rolledBack.state == .rolledBack && rolledBack.rewritten == 0)
        let second = FolderOpID()
        _ = try await S19b.begin(c.store, .move, root: root, from: "trip/day1", to: "é/day1", id: second)
        #expect(try await S19b.finish(c.store, second, .conflict).state == .conflict)
        #expect(try await Self.locations(c.store) == before)
        #expect(try await Self.journal(c.store) == ["trip>journey:rolledBack:5", "trip/day1>é/day1:conflict:2"])
        #expect(try await c.store.pendingFolderOps().isEmpty)
        // A pending row survives a reopen (it is what reconciliation reads at open).
        let third = FolderOpID()
        _ = try await S19b.begin(c.store, .rename, root: root, from: "trip2", to: "trip3", id: third)
        try await c.store.close()
        let pendingVerification = try S05.verify(c.paths)
        #expect(pendingVerification.failed == ["V92-folder-journal"], "a pending row is a finding unless the run allows it: \(pendingVerification.failed)")
        #expect(try S05.verify(c.paths, extra: ["--allow-pending-folder-ops"]).passed)
        let reopened = try #require(try await GRDBCatalogStoreFactory().openCatalog(in: c.paths, request: .writable, lease: c.lease) as? GRDBCatalogStore)
        let pending = try await reopened.pendingFolderOps()
        #expect(pending.map(\.id) == [third] && pending.first?.toPath == "trip3" && pending.first?.affectedCount == 1)
        let rewrites = try await S19b.rewrites(reopened, root: root, from: "trip2", to: "trip3")
        #expect(try await S19b.finish(reopened, third, .completed, rewrites: rewrites).rewritten == 1)
        try await reopened.close()
        let verification = try S05.verify(c.paths)
        #expect(verification.passed, "verifier: \(verification.failed) \(verification.output.prefix(1200))")
    }

    @Test("B7: begin refuses what would make the catalog name a path twice, leave its root, or move a folder into itself")
    func beginRefusals() async throws {
        let c = try await S19b.catalog("s19b-begin-refusals", paths: Self.paths)
        defer { c.workspace.remove() }
        let root = S19b.root(c, photo: 0)
        func refused(_ kind: FolderOpKind, _ from: String, _ to: String, root other: SourceRootID? = nil, _ comment: Comment) async {
            let error = await caughtPhotoErrorAsync { _ = try await S19b.begin(c.store, kind, root: other ?? root, from: from, to: to) }
            #expect(error?.code == .invalidInput, comment)
        }
        await refused(.rename, "trip", "journey", root: SourceRootID(), "an unknown root")
        await refused(.rename, "trip", "../journey", "the new path leaves the root")
        await refused(.rename, "trip", "/journey", "an absolute path")
        await refused(.rename, "", "journey", "the root folder itself")
        await refused(.rename, "trip/day1", "é/day1", "a rename keeps the parent")
        await refused(.move, "trip/day1", "trip/day2", "a move changes the parent")
        await refused(.move, "trip", "trip/day1/trip", "into itself")
        await refused(.rename, "trip", "trip2", "the catalog already holds photos under the new path")
        await refused(.rename, "trip", "top.CR3", "the catalog already holds a photo at the new path")
        await refused(.create, "trip", "trip/new", "a new subfolder has no old path")
        await refused(.create, "", "trip", "the catalog already holds photos there")
        let journalRows = try await S05.count(c.store, "folder_ops")
        let pendingOps = try await c.store.pendingFolderOps()
        #expect(journalRows == 0 && pendingOps.isEmpty)
        // A rename that differs only in case is a rename (APFS is case-insensitive; the catalog is exact).
        let caseOnly = FolderOpID()
        _ = try await S19b.begin(c.store, .rename, root: root, from: "trip", to: "Trip", id: caseOnly)
        let rewrites = try await S19b.rewrites(c.store, root: root, from: "trip", to: "Trip")
        #expect(try await S19b.finish(c.store, caseOnly, .completed, rewrites: rewrites).rewritten == 5)
        #expect(try await Self.locations(c.store).contains("Trip/day1/c.CR3"))
        try await Self.expectVerified(c)
    }

    @Test("B7: New Subfolder is journaled too; the empty folder shows in the tree and follows a later rename of its parent")
    func createAndMove() async throws {
        let c = try await S19b.catalog("s19b-create-folder", paths: Self.paths)
        defer { c.workspace.remove() }
        let root = S19b.root(c, photo: 0)
        let abandoned = FolderOpID()
        _ = try await S19b.begin(c.store, .create, root: root, from: "", to: "trip/never", id: abandoned)
        #expect(try await S19b.finish(c.store, abandoned, .rolledBack).state == .rolledBack)
        #expect(try await S05.count(c.store, "catalog_folders") == 0, "a folder that was never made is not recorded")

        let created = FolderOpID()
        let began = try await S19b.begin(c.store, .create, root: root, from: "", to: "trip/selects", id: created)
        let pendingAfterBegin = try await c.store.pendingFolderOps()
        #expect(began.state == .pending && pendingAfterBegin.first?.affectedCount == 0)
        #expect(await caughtPhotoErrorAsync {
            _ = try await S19b.finish(c.store, created, .completed, rewrites: try await S19b.rewrites(c.store, root: root, from: "trip2", to: "x"))
        }?.code == .invalidInput, "a new folder rewrites nothing")
        #expect(try await S19b.finish(c.store, created, .completed).rewritten == 0)
        var tree = try #require(try await c.store.foldersSnapshot().root(root)?.tree)
        #expect(tree.node(at: "trip/selects")?.totalCount == 0 && tree.node(at: "trip")?.children.map(\.path) == ["trip/day1", "trip/day10", "trip/selects"])
        #expect(tree.node(at: "trip/never") == nil)

        // Move "trip/day1" under "é", then rename "trip": the in-app folder follows its parent.
        let moved = FolderOpID()
        _ = try await S19b.begin(c.store, .move, root: root, from: "trip/day1", to: "é/day1", id: moved)
        let moveRewrites = try await S19b.rewrites(c.store, root: root, from: "trip/day1", to: "é/day1")
        #expect(try await S19b.finish(c.store, moved, .completed, rewrites: moveRewrites).rewritten == 2)
        let renamed = FolderOpID()
        _ = try await S19b.begin(c.store, .rename, root: root, from: "trip", to: "journey", id: renamed)
        let renameRewrites = try await S19b.rewrites(c.store, root: root, from: "trip", to: "journey")
        #expect(try await S19b.finish(c.store, renamed, .completed, rewrites: renameRewrites).rewritten == 3)
        tree = try #require(try await c.store.foldersSnapshot().root(root)?.tree)
        #expect(tree.node(at: "journey/selects")?.totalCount == 0 && tree.node(at: "trip") == nil)
        #expect(tree.node(at: "é")?.totalCount == 3 && tree.node(at: "é/day1/raw")?.directCount == 1)
        let inAppFolders = try await c.store.pool.read { db in try String.fetchAll(db, sql: "SELECT relative_path FROM catalog_folders") }
        #expect(inAppFolders == ["journey/selects"])
        #expect(try await Self.journal(c.store)
            == [">trip/never:rolledBack:0", ">trip/selects:completed:0", "trip/day1>é/day1:completed:2", "trip>journey:completed:3"])
        // A photo in a collection stays in it through the rename (membership is by variant).
        let collection = try await S19b.create(c.store, .manual, "Kept", variants: [c.variants[1], c.variants[3]])
        #expect(try await c.store.collectionMembers(collection) == [c.variants[1], c.variants[3]])
        try await Self.expectVerified(c)
    }

    @Test("Locate Missing Folder: one transaction rewrites paths and keys (and the root's bookmark when the whole root moved); refused when malformed")
    func relocate() async throws {
        let c = try await S19b.catalog("s19b-relocate", paths: Self.paths)
        defer { c.workspace.remove() }
        let root = S19b.root(c, photo: 0)
        let counts = try await S19b.historyCounts(c.store)
        try await c.store.pool.write { db in try db.execute(sql: "UPDATE asset_locations SET availability = 'missing' WHERE relative_path >= 'trip/' AND relative_path < 'trip0'") }
        func relocation(_ rewrites: [FolderLocationRewrite], newRoot: FolderRelocation.NewRoot? = nil, root other: SourceRootID? = nil, command: CommandID = CommandID(), salt: Int = 0)
            -> FolderRelocation {
            FolderRelocation(commandID: command, intent: Data(#"{"action":"folder.relocate","rewrites":\#(rewrites.count),"salt":\#(salt)}"#.utf8),
                             rootID: other ?? root, newRoot: newRoot, rewrites: rewrites)
        }
        let rewrites = try await S19b.rewrites(c.store, root: root, from: "trip", to: "archive/2026/trip")
        #expect(rewrites.count == 5)
        // Refusals: nothing to do, a location twice, an unsafe path, an unknown root.
        #expect(await caughtPhotoErrorAsync { _ = try await c.store.relocateFolder(relocation([])) }?.code == .invalidInput)
        #expect(await caughtPhotoErrorAsync { _ = try await c.store.relocateFolder(relocation([rewrites[0], rewrites[0]])) }?.code == .invalidInput)
        let unsafe = FolderLocationRewrite(locationID: rewrites[0].locationID, relativePath: "../a.CR3", locationKey: rewrites[0].locationKey)
        #expect(await caughtPhotoErrorAsync { _ = try await c.store.relocateFolder(relocation([unsafe])) }?.code == .invalidInput)
        #expect(await caughtPhotoErrorAsync { _ = try await c.store.relocateFolder(relocation(rewrites, root: SourceRootID())) }?.code == .invalidInput)
        let foreign = FolderLocationRewrite(locationID: AssetLocationID(), relativePath: "archive/x.CR3", locationKey: rewrites[0].locationKey)
        #expect(await caughtPhotoErrorAsync { _ = try await c.store.relocateFolder(relocation([foreign])) } != nil, "a location that is not in this root")
        #expect(try await S05.count(c.store, "asset_locations", where: "availability = 'missing'") == 5, "refusals change nothing")

        let command = CommandID()
        let result = try await c.store.relocateFolder(relocation(rewrites, command: command))
        #expect(result.rewritten == 5 && result.folderOp == nil && result.state == nil)
        #expect(try await c.store.relocateFolder(relocation(rewrites, command: command)) == result, "replay")
        #expect(try await S05.count(c.store, "asset_locations", where: "availability = 'missing'") == 0, "found files are available again")
        #expect(try await Self.locations(c.store).contains("archive/2026/trip/day1/raw/d.CR3"))
        #expect(try await S05.count(c.store, "folder_ops") == 0, "a relocation is not a journaled disk operation")

        // The whole root moved: its bookmark, volume and name change with every location's key.
        let all = try await c.store.folderLocations(root: root, folder: "")
        let rekeyed = all.enumerated().map { FolderLocationRewrite(locationID: $0.element.locationID, relativePath: $0.element.relativePath, locationKey: S03.digest(seed: 700_000 + $0.offset)) }
        let newRoot = FolderRelocation.NewRoot(bookmark: Data([9, 8, 7, 6]), volumeUUID: "OTHER-VOLUME", displayName: "Photos Moved")
        #expect(await caughtPhotoErrorAsync {
            _ = try await c.store.relocateFolder(relocation(rekeyed, newRoot: FolderRelocation.NewRoot(bookmark: Data(), volumeUUID: nil, displayName: "x"), salt: 1))
        }?.code == .invalidInput, "an empty bookmark")
        #expect(try await c.store.relocateFolder(relocation(rekeyed, newRoot: newRoot, salt: 2)).rewritten == all.count)
        let record = try #require(try await c.store.sourceRootRecords().first { $0.rootID == root })
        #expect(record.bookmark == Data([9, 8, 7, 6]) && record.volumeUUID == "OTHER-VOLUME" && record.displayName == "Photos Moved")
        #expect(try await S05.count(c.store, "asset_locations", where: "volume_uuid = 'OTHER-VOLUME'") == all.count)
        #expect(try await S19b.historyCounts(c.store) == counts)
        try await Self.expectVerified(c)
    }

    @Test("Constraints of the journal tables")
    func constraints() async throws {
        let c = try await S19b.catalog("s19b-journal-constraints", paths: Self.paths)
        defer { c.workspace.remove() }
        let root = S05a.blobLiteral(S19b.root(c, photo: 0))
        _ = try await S19b.begin(c.store, .create, root: S19b.root(c, photo: 0), from: "", to: "new")
        func violation(_ sql: String) async -> Bool {
            do {
                try await c.store.pool.write { db in try db.execute(sql: sql) }
                return false
            } catch {
                return true
            }
        }
        let command = "(SELECT command_id FROM commands ORDER BY sequence DESC LIMIT 1)"
        let import_ = "(SELECT command_id FROM commands ORDER BY sequence LIMIT 1)"
        #expect(await violation("INSERT INTO folder_ops VALUES(randomblob(16), \(command), \(root), '', 'x', 'pending', 0)"), "one journal row per command")
        #expect(await violation("INSERT INTO folder_ops VALUES(randomblob(16), \(import_), \(root), '', 'x', 'done', 0)"), "state domain")
        #expect(await violation("INSERT INTO folder_ops VALUES(randomblob(16), \(import_), \(root), '', '', 'pending', 0)"), "the new path is never empty")
        #expect(await violation("INSERT INTO folder_ops VALUES(randomblob(16), \(import_), randomblob(16), '', 'x', 'pending', 0)"), "the root exists")
        #expect(await violation("INSERT INTO folder_ops VALUES(randomblob(16), \(import_), \(root), '', 'x', 'pending', -1)"))
        #expect(await violation("INSERT INTO catalog_folders VALUES(\(root), '', 1)"), "an in-app folder has a path")
        #expect(await violation("INSERT INTO catalog_folders VALUES(randomblob(16), 'x', 1)"), "the root exists")
        #expect(await violation("INSERT INTO catalog_folders VALUES(\(root), 'x', 0)"))
        try await c.store.close()
    }
}
