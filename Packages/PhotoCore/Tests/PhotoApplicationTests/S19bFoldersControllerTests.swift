import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoApplication

/// The main-actor Folders path (S19 brief sections 4 and 5.1–5.2; acceptance B5, B7) against
/// an in-memory catalog and an in-memory folder tree: the three durable steps of a rename, move
/// and new subfolder in order, what each failure leaves behind, the reconciliation of a `pending`
/// row at open in every disk state, write grants, and Locate Missing Folder. The real catalog is
/// S19bFolderJournalTests, the real disk S19bFolderRenameTests, and both under kills are the
/// DurabilityHost cases and RU-6.
@Suite("S19b folders controller: journaled commands, reconciliation at open, write grants, Locate Missing Folder", .serialized)
struct S19bFoldersControllerTests {
    typealias Box = S05aBatchServiceTests.Box

    static let contents = ["top.CR3": "top", "trip/a.CR3": "a", "trip/b.CR3": "bb", "trip/day1/c.CR3": "ccc", "trip2/f.CR3": "f"]
    static let rootPath = "/fake/Photos"

    @MainActor
    final class Rig {
        let store = FakeFolderStore()
        let files = FakeFolderFiles()
        let root = SourceRootID()
        let url = URL(fileURLWithPath: S19bFoldersControllerTests.rootPath, isDirectory: true)
        let resolver: SourceRootResolver
        let controller: FoldersController
        let log = Box<[String]>([])
        let locationChanges = Box<Int>(0)

        init() {
            let sessions = CatalogSessionController(packageAccess: FakePackageAccess(log: CallLog()), storeFactory: FakeStoreFactory(log: CallLog()))
            resolver = SourceRootResolver(sessions: sessions, sourceAccess: FakeSourceAccess())
            controller = FoldersController(
                services: FoldersController.Services(files: files, sourceAccess: FakeSourceAccess(), digester: FakeDigester()), resolver: resolver
            )
            let log = self.log
            let locationChanges = self.locationChanges
            controller.onEvent = { event in
                switch event {
                case .began(_, let kind, _): log.value.append("began \(kind)")
                case .diskDone(_, let kind): log.value.append("disk \(kind)")
                case .finished(_, let kind, let state, _, let rewritten, let reconciled):
                    log.value.append("finished \(kind) \(state) rewritten=\(rewritten) reconciled=\(reconciled)")
                case .refused(let kind, let reason): log.value.append("refused \(kind) \(reason)")
                case .failed(_, let kind, let code, _): log.value.append("failed \(kind) \(code.rawValue)")
                case .relocated(_, _, let rewritten, let newRoot): log.value.append("relocated rewritten=\(rewritten) newRoot=\(newRoot)")
                }
            }
            controller.onLocationsChanged = { locationChanges.value += 1 }
        }

        func path(_ relative: String) -> URL { url.appending(path: relative, directoryHint: .isDirectory) }

        /// Opens the catalog and waits until the tree (after any reconciliation) is shown.
        func open(writable: Bool = true) async {
            // catalogChanged bumps the revision once; a complete reload (the tree, then what is
            // on disk) twice more.
            let target = controller.revision + 3
            controller.catalogChanged(store: store, writable: writable)
            _ = await S05EditServiceTests.waitUntil { self.controller.snapshot.roots.count == 1 && self.controller.revision >= target }
        }
    }

    /// A catalog with one root whose files are on the fake disk; `prepare` runs before the open.
    @MainActor
    static func rig(readOnlyRoot: Bool = false, writable: Bool = true, registered: Bool = true, prepare: (Rig) -> Void = { _ in }) async -> Rig {
        let rig = Rig()
        rig.store.addRoot(rig.root, name: "Photos", readOnly: readOnlyRoot, url: rig.url, files: contents)
        rig.files.addRoot(rig.url, files: contents)
        if registered { await rig.resolver.register(rootID: rig.root, url: rig.url) }
        prepare(rig)
        await rig.open(writable: writable)
        return rig
    }

    static func refusal<Value>(_ value: Validated<Value>) -> String? {
        if case .refused(let reason) = value { return reason }
        return nil
    }

    static let renamed = ["journey/a.CR3", "journey/b.CR3", "journey/day1/c.CR3", "top.CR3", "trip2/f.CR3"]

    @MainActor
    @Test("B5/B7: a rename is journal row, disk step, catalog step, in that order; every location under the folder follows with its new key")
    func rename() async throws {
        let r = await Self.rig()
        #expect(r.controller.snapshot.root(r.root)?.tree.node(at: "trip")?.totalCount == 3 && r.controller.missingFolders.isEmpty)
        let outcome = await r.controller.rename(root: r.root, path: "trip", to: "  journey ")
        #expect(outcome == .completed("journey"))
        #expect(r.log.value == ["began folder.rename", "disk folder.rename", "finished folder.rename completed rewritten=3 reconciled=false"])
        #expect(r.files.folderList(r.url) == ["journey", "journey/day1", "trip2"] && r.files.stepLog == ["rename trip -> journey"])
        #expect(r.store.paths(r.root) == Self.renamed && r.store.states == ["rename:trip>journey:completed"])
        #expect(r.store.location(r.root, "journey/day1/c.CR3")?.key == FakeFolderFiles.locationKey(Self.rootPath, "journey/day1/c.CR3"), "the key of the file at its new place")
        #expect(r.store.location(r.root, "top.CR3")?.key == FakeFolderFiles.locationKey(Self.rootPath, "top.CR3"), "files outside keep theirs")
        #expect(r.controller.lastOutcome.hasPrefix("completed op=") && r.controller.lastOutcome.hasSuffix("rewritten=3"))
        #expect(r.locationChanges.value == 1 && r.controller.busy == nil && r.controller.notice == nil)
        let tree = try #require(r.controller.snapshot.root(r.root)?.tree)
        #expect(tree.node(at: "journey")?.totalCount == 3 && tree.node(at: "trip") == nil)
        // The same name again is not a command.
        #expect(await r.controller.rename(root: r.root, path: "trip2", to: "trip2") == .completed("trip2"))
        #expect(r.store.states.count == 1 && r.files.stepLog.count == 1)
        // A catalogued file that is not on disk is renamed in the catalog with the key its path gives.
        r.files.removeFile(r.url, "trip2/f.CR3")
        #expect(await r.controller.rename(root: r.root, path: "trip2", to: "trip3") == .completed("trip3"))
        #expect(r.store.location(r.root, "trip3/f.CR3")?.key == FakeFolderFiles.locationKey(Self.rootPath, "trip3/f.CR3"))
        #expect(await r.controller.drain(timeout: .seconds(1)))
    }

    /// ADR-115 area review finding 20: the typed name is trimmed and made NFC; the stored name was
    /// compared as raw bytes, so confirming an NFD-stored (Finder-made) or trailing-space name
    /// unchanged renamed the folder on disk and journalled it.
    @MainActor
    @Test("Rename confirmed with the name unchanged is not a command when the stored name is NFD or ends with a space")
    func unchangedNameIsNotACommand() async throws {
        let nfd = "Cafe\u{301}"
        let files = ["\(nfd)/a.CR3": "a", "Trip /b.CR3": "b", "top.CR3": "top"]
        let r = Rig()
        r.store.addRoot(r.root, name: "Photos", url: r.url, files: files)
        r.files.addRoot(r.url, files: files)
        await r.resolver.register(rootID: r.root, url: r.url)
        await r.open()
        #expect(await r.controller.rename(root: r.root, path: nfd, to: nfd) == .completed(nfd))
        #expect(await r.controller.rename(root: r.root, path: nfd, to: "Caf\u{E9}") == .completed(nfd), "the same name typed precomposed")
        #expect(await r.controller.rename(root: r.root, path: "Trip ", to: "Trip ") == .completed("Trip "))
        #expect(r.files.stepLog.isEmpty && r.store.states.isEmpty, "nothing renamed on disk, nothing journalled")
        #expect(r.files.folderList(r.url).contains { $0.utf8.elementsEqual(nfd.utf8) }, "the folder keeps its stored bytes")
        // A real change is still a rename.
        #expect(await r.controller.rename(root: r.root, path: "Trip ", to: "Trips") == .completed("Trips"))
        #expect(r.files.stepLog == ["rename Trip  -> Trips"])
    }

    @MainActor
    @Test("B7: New Subfolder and Move are journaled the same way; an empty folder shows in the tree")
    func createAndMove() async throws {
        let r = await Self.rig()
        #expect(await r.controller.newSubfolder(root: r.root, parent: "trip", name: "selects") == .completed("trip/selects"))
        #expect(r.log.value == ["began folder.create", "disk folder.create", "finished folder.create completed rewritten=0 reconciled=false"])
        #expect(r.controller.snapshot.root(r.root)?.tree.node(at: "trip/selects")?.totalCount == 0)
        #expect(await r.controller.newSubfolder(root: r.root, parent: "", name: "inbox") == .completed("inbox"))
        #expect(await r.controller.move(root: r.root, path: "trip/day1", toParent: "trip2") == .completed("trip2/day1"))
        #expect(r.store.paths(r.root).contains("trip2/day1/c.CR3") && r.files.fileList(r.url).contains("trip2/day1/c.CR3"))
        #expect(await r.controller.move(root: r.root, path: "trip2/day1", toParent: "") == .completed("day1"))
        #expect(await r.controller.move(root: r.root, path: "day1", toParent: "") == .completed("day1"), "already there: not a command")
        #expect(r.files.stepLog == ["mkdir trip/selects", "mkdir inbox", "rename trip/day1 -> trip2/day1", "rename trip2/day1 -> day1"])
        #expect(r.store.states == ["create:>trip/selects:completed", "create:>inbox:completed", "move:trip/day1>trip2/day1:completed", "move:trip2/day1>day1:completed"])
        #expect(r.store.paths(r.root) == ["day1/c.CR3", "top.CR3", "trip/a.CR3", "trip/b.CR3", "trip2/f.CR3"])
        #expect(r.locationChanges.value == 4)
    }

    @MainActor
    @Test("B7: refused before the journal row exists: the root itself, bad names, into itself, an existing target, a missing source, a busy app, a pending row")
    func refusals() async throws {
        let r = await Self.rig()
        #expect(await r.controller.rename(root: r.root, path: "", to: "x") == .refused(.rootFolder))
        #expect(await r.controller.rename(root: r.root, path: "trip", to: "a/b") == .refused(.invalidName(.forbiddenCharacter)))
        #expect(await r.controller.rename(root: r.root, path: "trip", to: ".hidden") == .refused(.invalidName(.leadingDot)))
        #expect(await r.controller.rename(root: r.root, path: "trip", to: "   ") == .refused(.invalidName(.empty)))
        #expect(await r.controller.newSubfolder(root: r.root, parent: "trip", name: "a:b") == .refused(.invalidName(.forbiddenCharacter)))
        #expect(await r.controller.newSubfolder(root: r.root, parent: "../x", name: "new") == .refused(.unsafePath))
        #expect(await r.controller.move(root: r.root, path: "trip", toParent: "trip/day1") == .refused(.intoItself))
        #expect(await r.controller.move(root: r.root, path: "trip", toParent: "../x") == .refused(.unsafePath))
        #expect(await r.controller.move(root: r.root, path: "", toParent: "trip") == .refused(.rootFolder))
        #expect(await r.controller.rename(root: r.root, path: "trip", to: "trip2") == .refused(.targetExists))
        #expect(await r.controller.rename(root: r.root, path: "nowhere", to: "x") == .refused(.sourceMissing))
        #expect(await r.controller.newSubfolder(root: r.root, parent: "nowhere", name: "x") == .refused(.targetParentMissing))
        #expect(await r.controller.newSubfolder(root: r.root, parent: "", name: "trip") == .refused(.targetExists))
        #expect(await r.controller.rename(root: SourceRootID(), path: "trip", to: "x") == .refused(.rootUnavailable))
        #expect(r.controller.lastOutcome == "refused rootUnavailable")
        r.controller.activity = { "An import" }
        #expect(await r.controller.rename(root: r.root, path: "trip", to: "journey") == .refused(.busy("An import")))
        r.controller.activity = nil
        _ = r.store.addPending(.rename, root: r.root, from: "trip2", to: "trip3")
        #expect(await r.controller.rename(root: r.root, path: "trip", to: "journey") == .refused(.pendingOperation))
        #expect(r.store.states == ["rename:trip2>trip3:pending"] && r.files.stepLog.isEmpty && r.store.finishCount == 0, "nothing was journaled or touched")
        #expect(r.log.value.allSatisfy { $0.hasPrefix("refused ") } && r.log.value.count == 16 && r.locationChanges.value == 0)
        #expect(r.store.paths(r.root) == Self.contents.keys.sorted())

        let readOnly = await Self.rig(writable: false)
        #expect(await readOnly.controller.rename(root: readOnly.root, path: "trip", to: "journey") == .refused(.readOnlyCatalog))
        #expect(Self.refusal(await readOnly.controller.planRelocation(root: readOnly.root, folder: "trip", chosen: readOnly.path("x"))) == FolderOperationRefusal.readOnlyCatalog.message)
    }

    @MainActor
    @Test("B7: a root the app may only read asks once for the root folder; any other folder is not a grant; a denied step asks again")
    func writeGrant() async throws {
        let r = await Self.rig(readOnlyRoot: true)
        #expect(r.controller.needsWriteGrant(r.root))
        #expect(await r.controller.rename(root: r.root, path: "trip", to: "journey") == .refused(.needsWriteAccess))
        #expect(r.store.states.isEmpty)
        #expect(await r.controller.grantWriteAccess(root: r.root, chosen: r.path("trip")) == false, "a folder inside the root is not the root")
        #expect(await r.controller.grantWriteAccess(root: r.root, chosen: URL(fileURLWithPath: "/fake/Other", isDirectory: true)) == false)
        #expect(r.controller.needsWriteGrant(r.root))
        #expect(await r.controller.grantWriteAccess(root: r.root, chosen: r.url))
        #expect(!r.controller.needsWriteGrant(r.root))
        #expect(await r.controller.rename(root: r.root, path: "trip", to: "journey") == .completed("journey"))
        // The system refuses the step after all: nothing changed, the row is rolled back, and the grant is asked for again.
        r.files.failBeforeStep = PhotoError(.permissionDenied, safeDiagnostic: "EACCES")
        #expect(await r.controller.rename(root: r.root, path: "journey", to: "voyage") == .refused(.needsWriteAccess))
        #expect(r.store.states == ["rename:trip>journey:completed", "rename:journey>voyage:rolledBack"] && r.controller.needsWriteGrant(r.root))
        #expect(r.store.paths(r.root) == Self.renamed)
        // A catalog reopened: grants are per session.
        #expect(await r.controller.grantWriteAccess(root: r.root, chosen: r.url))
        await r.open()
        #expect(r.controller.needsWriteGrant(r.root))
    }

    @MainActor
    @Test("B5: a disk step that fails before it changed anything rolls the journal row back; a target that appeared is 'exists', never merged; a failed flush still completes")
    func diskStepFailures() async throws {
        let r = await Self.rig()
        r.files.failBeforeStep = PhotoError(.ioFailure, safeDiagnostic: "EIO")
        let failed = await r.controller.rename(root: r.root, path: "trip", to: "journey")
        #expect(failed == .failed("The folder was not changed (ioFailure)."))
        #expect(r.log.value == ["began folder.rename", "finished folder.rename rolledBack rewritten=0 reconciled=false", "failed folder.rename ioFailure"])
        #expect(r.store.states == ["rename:trip>journey:rolledBack"] && r.store.paths(r.root) == Self.contents.keys.sorted())
        #expect(r.controller.notice == "The folder was not changed (ioFailure)." && r.controller.lastOutcome == "failed ioFailure" && r.locationChanges.value == 0)

        // Something else creates the target between the check and the rename.
        let url = r.url
        r.files.beforeStep = { $0.addFolder(url, "journey") }
        #expect(await r.controller.rename(root: r.root, path: "trip", to: "journey") == .refused(.targetExists))
        #expect(r.store.states.last == "rename:trip>journey:rolledBack", "the step never ran: rolled back, not a conflict")
        #expect(r.files.folderList(r.url) == ["journey", "trip", "trip/day1", "trip2"] && r.files.fileList(r.url) == Self.contents.keys.sorted(), "nothing merged")
        #expect(r.store.paths(r.root) == Self.contents.keys.sorted())

        // rename(2) returned, then the folder's flush failed: the disk has the new name, so the catalog follows.
        r.files.failAfterStep = PhotoError(.ioFailure, safeDiagnostic: "fsync")
        #expect(await r.controller.rename(root: r.root, path: "trip", to: "voyage") == .completed("voyage"))
        #expect(r.store.states.last == "rename:trip>voyage:completed" && r.store.paths(r.root).contains("voyage/day1/c.CR3"))
        #expect(r.controller.notice?.contains("did not confirm") == true && r.locationChanges.value == 1)
        // The catalog cannot record the begin: nothing happens on disk.
        r.store.failBegin = PhotoError(.databaseFailure, safeDiagnostic: "busy")
        let steps = r.files.stepLog.count
        guard case .failed = await r.controller.rename(root: r.root, path: "voyage", to: "cruise") else {
            Issue.record("a begin that fails is a failure")
            return
        }
        #expect(r.files.stepLog.count == steps && r.files.folderList(r.url).contains("voyage"))
    }

    @MainActor
    @Test("B5: the catalog step fails after the disk step: the row stays pending, the next command waits, and the next open finishes it")
    func catalogStepFailureIsFinishedAtOpen() async throws {
        let r = await Self.rig()
        r.store.failFinish = (PhotoError(.databaseFailure, safeDiagnostic: "io"), 1)
        guard case .failed(let message) = await r.controller.rename(root: r.root, path: "trip", to: "journey") else {
            Issue.record("the catalog step failed")
            return
        }
        #expect(message.contains("finished at the next start") && r.controller.notice == message)
        #expect(r.files.folderList(r.url).contains("journey") && r.store.paths(r.root) == Self.contents.keys.sorted(), "disk renamed, catalog not yet")
        #expect(r.store.states == ["rename:trip>journey:pending"] && r.locationChanges.value == 0)
        #expect(r.log.value == ["began folder.rename", "disk folder.rename", "failed folder.rename databaseFailure"])
        #expect(r.controller.missingFolders[r.root] == Set(["trip", "trip/day1"]), "the tree says what is not on disk")
        #expect(await r.controller.rename(root: r.root, path: "trip2", to: "trip3") == .refused(.pendingOperation))

        await r.open()
        #expect(r.store.states == ["rename:trip>journey:completed"] && r.store.paths(r.root) == Self.renamed)
        #expect(r.log.value.last == "finished folder.rename completed rewritten=3 reconciled=true")
        #expect(r.locationChanges.value == 1 && r.controller.missingFolders.isEmpty && r.controller.notice == nil)
        #expect(r.store.lastFinish?.rewrites.count == 3)
        #expect(await r.controller.rename(root: r.root, path: "trip2", to: "trip3") == .completed("trip3"))
    }

    @MainActor
    @Test("B5: a pending row found at open is settled from what the disk shows: finish, roll back, or conflict with nothing touched")
    func reconcileAtOpen() async throws {
        // from exists, to does not: the disk step never ran.
        var r = await Self.rig { _ = $0.store.addPending(.rename, root: $0.root, from: "trip", to: "journey") }
        #expect(r.store.states == ["rename:trip>journey:rolledBack"] && r.store.paths(r.root) == Self.contents.keys.sorted())
        #expect(r.log.value == ["finished folder.rename rolledBack rewritten=0 reconciled=true"] && r.controller.notice == nil)
        #expect(r.files.stepLog.isEmpty, "reconciliation never renames")

        // to exists, from does not: the rename happened; the catalog follows.
        r = await Self.rig {
            _ = $0.store.addPending(.move, root: $0.root, from: "trip/day1", to: "trip2/day1")
            $0.files.moveOutsideApp($0.url, from: "trip/day1", to: "trip2/day1")
        }
        #expect(r.store.states == ["move:trip/day1>trip2/day1:completed"] && r.store.paths(r.root).contains("trip2/day1/c.CR3"))
        #expect(r.log.value == ["finished folder.move completed rewritten=1 reconciled=true"] && r.locationChanges.value == 1)
        #expect(r.store.location(r.root, "trip2/day1/c.CR3")?.key == FakeFolderFiles.locationKey(Self.rootPath, "trip2/day1/c.CR3"))

        // both exist, or neither: reported, nothing touched.
        r = await Self.rig {
            _ = $0.store.addPending(.rename, root: $0.root, from: "trip", to: "journey")
            $0.files.addFolder($0.url, "journey")
        }
        #expect(r.store.states == ["rename:trip>journey:conflict"] && r.store.paths(r.root) == Self.contents.keys.sorted())
        #expect(r.controller.notice?.contains("both the old and the new folder exist, or neither") == true)
        #expect(r.files.folderList(r.url) == ["journey", "trip", "trip/day1", "trip2"] && r.files.stepLog.isEmpty)
        r = await Self.rig {
            _ = $0.store.addPending(.rename, root: $0.root, from: "trip", to: "journey")
            $0.files.moveOutsideApp($0.url, from: "trip", to: "elsewhere")
        }
        #expect(r.store.states == ["rename:trip>journey:conflict"] && r.store.paths(r.root) == Self.contents.keys.sorted())
        #expect(r.controller.missingFolders[r.root] == Set(["trip", "trip/day1"]))

        // New Subfolder: the folder is there or it is not.
        r = await Self.rig {
            _ = $0.store.addPending(.create, root: $0.root, from: "", to: "trip/selects")
            $0.files.addFolder($0.url, "trip/selects")
        }
        #expect(r.store.states == ["create:>trip/selects:completed"] && r.controller.snapshot.root(r.root)?.tree.node(at: "trip/selects") != nil)
        r = await Self.rig { _ = $0.store.addPending(.create, root: $0.root, from: "", to: "trip/selects") }
        #expect(r.store.states == ["create:>trip/selects:rolledBack"] && r.controller.snapshot.root(r.root)?.tree.node(at: "trip/selects") == nil)

        // A read-only catalog and an unreachable root leave the row pending for a later open.
        r = await Self.rig(writable: false) { _ = $0.store.addPending(.rename, root: $0.root, from: "trip", to: "journey") }
        #expect(r.store.states == ["rename:trip>journey:pending"] && r.store.finishCount == 0 && r.log.value.isEmpty)
        r = await Self.rig(registered: false) { _ = $0.store.addPending(.rename, root: $0.root, from: "trip", to: "journey") }
        #expect(r.store.states == ["rename:trip>journey:pending"] && r.store.finishCount == 0)
        #expect(r.controller.notice?.contains("volume is not available") == true && r.controller.unavailableRoots == [r.root])
    }

    @MainActor
    @Test("Locate Missing Folder inside its root: every file is found by size and SHA-256 before one transaction rewrites the catalog; partial matches are named")
    func locateFolderInsideRoot() async throws {
        let r = await Self.rig()
        r.files.moveOutsideApp(r.url, from: "trip", to: "archive/trip")
        r.controller.refresh()
        #expect(await S05EditServiceTests.waitUntil { r.controller.missingFolders[r.root] == Set(["trip", "trip/day1"]) })

        // Refusals change nothing.
        #expect(Self.refusal(await r.controller.planRelocation(root: r.root, folder: "trip", chosen: URL(fileURLWithPath: "/fake/Elsewhere/trip", isDirectory: true)))?
            .contains("inside “Photos”") == true)
        #expect(Self.refusal(await r.controller.planRelocation(root: r.root, folder: "trip", chosen: r.path("trip")))?.contains("already expects") == true)
        #expect(Self.refusal(await r.controller.planRelocation(root: r.root, folder: "trip", chosen: r.path("trip2")))?.contains("None of the 3") == true)
        #expect(Self.refusal(await r.controller.planRelocation(root: SourceRootID(), folder: "trip", chosen: r.path("archive/trip"))) != nil)
        #expect(Self.refusal(await r.controller.planRelocation(root: r.root, folder: "../x", chosen: r.path("archive/trip"))) != nil)
        r.controller.activity = { "An export" }
        #expect(Self.refusal(await r.controller.planRelocation(root: r.root, folder: "trip", chosen: r.path("archive/trip")))?.contains("An export") == true)
        r.controller.activity = nil
        #expect(r.store.relocations.isEmpty && r.store.paths(r.root) == Self.contents.keys.sorted())

        // One file changed and one is gone: the plan says so, and only the matching file moves.
        r.files.setFile(r.url, "archive/trip/a.CR3", content: "edited elsewhere")
        r.files.removeFile(r.url, "archive/trip/b.CR3")
        guard case .ok(let partial) = await r.controller.planRelocation(root: r.root, folder: "trip", chosen: r.path("archive/trip")) else {
            Issue.record("a partial match is a plan")
            return
        }
        #expect(partial.total == 3 && partial.matched == 1 && !partial.isComplete && partial.newFolder == "archive/trip" && partial.chosenName == "trip")
        #expect(partial.differentCount == 1 && partial.differentExamples == ["a.CR3"] && partial.missingCount == 1 && partial.missingExamples == ["b.CR3"])
        #expect(r.controller.relocationProgress == nil && r.store.relocations.isEmpty, "planning changes nothing")

        // Everything back in place: a complete plan, applied in one command.
        r.files.setFile(r.url, "archive/trip/a.CR3", content: "a")
        r.files.setFile(r.url, "archive/trip/b.CR3", content: "bb")
        guard case .ok(let plan) = await r.controller.planRelocation(root: r.root, folder: "trip", chosen: r.path("archive/trip")) else {
            Issue.record("every file is there")
            return
        }
        #expect(plan.isComplete && plan.matched == 3 && plan.missingCount == 0 && plan.differentCount == 0)
        #expect(await r.controller.applyRelocation(plan) == .completed("archive/trip"))
        #expect(r.store.paths(r.root) == ["archive/trip/a.CR3", "archive/trip/b.CR3", "archive/trip/day1/c.CR3", "top.CR3", "trip2/f.CR3"])
        #expect(r.store.relocations.count == 1 && r.store.relocations.first?.newRoot == nil && r.store.relocations.first?.rewrites.count == 3)
        #expect(r.store.location(r.root, "archive/trip/a.CR3")?.key == FakeFolderFiles.locationKey(Self.rootPath, "archive/trip/a.CR3"))
        #expect(r.log.value.last == "relocated rewritten=3 newRoot=false" && r.controller.lastOutcome.hasPrefix("relocated seq="))
        #expect(r.locationChanges.value == 1 && r.controller.missingFolders.isEmpty && r.store.states.isEmpty, "no disk operation, no journal row")
        #expect(r.files.stepLog.isEmpty, "Locate never renames or creates anything")
    }

    @MainActor
    @Test("Locate Missing Folder for a whole root that moved: the chosen folder becomes the root (bookmark, name, keys) when its files match")
    func locateWholeRoot() async throws {
        let r = await Self.rig()
        let moved = URL(fileURLWithPath: "/fake/Moved", isDirectory: true)
        r.files.addRoot(moved, files: Self.contents)
        r.files.removeRoot(r.url)
        r.controller.refresh()
        #expect(await S05EditServiceTests.waitUntil { r.controller.unavailableRoots == [r.root] })
        #expect(Self.refusal(await r.controller.planRelocation(root: r.root, folder: "", chosen: URL(fileURLWithPath: "/fake/Nothing", isDirectory: true))) == "Choose a folder.")
        guard case .ok(let plan) = await r.controller.planRelocation(root: r.root, folder: "", chosen: moved) else {
            Issue.record("the moved root holds every file")
            return
        }
        #expect(plan.isComplete && plan.total == 5 && plan.newFolder == nil && plan.chosenName == "Moved")
        #expect(await r.controller.applyRelocation(plan) == .completed(""))
        let relocation = try #require(r.store.relocations.first)
        #expect(relocation.newRoot?.displayName == "Moved" && relocation.newRoot?.bookmark == Data("/fake/Moved".utf8) && relocation.rewrites.count == 5)
        #expect(r.store.paths(r.root) == Self.contents.keys.sorted(), "relative paths are unchanged")
        #expect(r.store.location(r.root, "trip/a.CR3")?.key == FakeFolderFiles.locationKey("/fake/Moved", "trip/a.CR3"), "keys follow the new place")
        #expect(r.log.value.last == "relocated rewritten=5 newRoot=true")
        #expect(await r.controller.folderURL(root: r.root, path: "trip") == moved.appending(path: "trip", directoryHint: .isDirectory), "the root resolves to the chosen folder")
        #expect(r.controller.unavailableRoots.isEmpty && r.controller.snapshot.root(r.root)?.displayName == "Moved")
        #expect(await r.controller.folderURL(root: r.root, path: "../x") == nil)
    }
}
