import Foundation
import Testing
import PhotoApplication
import PhotoContracts
import PhotoDomain

/// Batch B1-G, decided work C (batch B1-E decision 5): an export item whose destination is "same
/// folder as original" is written where its original is **now**. A job freezes each item's folder
/// at Queue Export; a folder renamed or moved in the Library while the job was interrupted makes
/// that folder stale. On Resume the item is moved to the original's present folder before anything
/// is created or rendered; an item whose folder cannot be resolved fails with its reason; nothing
/// is ever written to the path the original had at Queue.
///
/// The pure rule (``DestinationPlanner/runLocation``), then the coordinator over the S06 in-memory
/// fakes (which keep no subfolders: the moved case there is a photo that changed source roots; a
/// renamed subfolder is the real-use scenario `test05_B1G_resumeAfterFolderRename` and V114).
@Suite("Batch B1-G: Resume re-resolves a same-folder-as-original destination", .serialized)
struct B1GResumeDestinationTests {
    typealias Harness = S06CoordinatorTests.Harness

    static let sourceA = SourceRootID()
    static let sourceB = SourceRootID()
    static let grantA = OutputRootID()
    static let grantB = OutputRootID()
    static let chosen = OutputRootID()

    static func destination(_ mode: ExportDestinationMode, subfolder: String? = nil) -> ExportJobDestination {
        ExportJobDestination(mode: mode, rootID: mode == .sameAsOriginal ? nil : chosen, name: mode == .sameAsOriginal ? nil : "A", subfolder: subfolder)
    }

    // MARK: The rule

    @Test("A chosen folder is never re-resolved: its frozen location holds whatever happened to the original")
    func chosenFolderIsFrozen() {
        let frozen = ExportOutputLocation(rootID: Self.chosen, subpath: "Web")
        for mode in [ExportDestinationMode.specific, .chooseLater] {
            #expect(DestinationPlanner.runLocation(destination: Self.destination(mode, subfolder: "Web"), frozen: frozen, originalRootID: nil,
                                                   originalRelativePath: nil, grant: nil) == .frozen, "\(mode)")
            #expect(DestinationPlanner.runLocation(destination: Self.destination(mode, subfolder: "Web"), frozen: frozen,
                                                   originalRootID: Self.sourceB, originalRelativePath: "moved/IMG_1.CR3", grant: Self.grantB) == .frozen)
        }
    }

    @Test("Same folder as original: the frozen folder holds while the original is where it was; a renamed or moved folder moves the output with it")
    func followsTheOriginal() {
        let same = Self.destination(.sameAsOriginal)
        let frozen = ExportOutputLocation(rootID: Self.grantA, subpath: "2026/day1")
        #expect(DestinationPlanner.runLocation(destination: same, frozen: frozen, originalRootID: Self.sourceA,
                                               originalRelativePath: "2026/day1/IMG_1.CR3", grant: Self.grantA) == .frozen)
        // The folder was renamed in the Library: the output goes to the renamed folder, never to "2026/day1".
        #expect(DestinationPlanner.runLocation(destination: same, frozen: frozen, originalRootID: Self.sourceA,
                                               originalRelativePath: "2026/Lisbon/IMG_1.CR3", grant: Self.grantA)
            == .moved(ExportOutputLocation(rootID: Self.grantA, subpath: "2026/Lisbon")))
        // Moved to the root's own folder: no subpath.
        #expect(DestinationPlanner.runLocation(destination: same, frozen: frozen, originalRootID: Self.sourceA,
                                               originalRelativePath: "IMG_1.CR3", grant: Self.grantA)
            == .moved(ExportOutputLocation(rootID: Self.grantA, subpath: nil)))
        // Moved to another source root: that root's grant, the folder it has there.
        #expect(DestinationPlanner.runLocation(destination: same, frozen: frozen, originalRootID: Self.sourceB,
                                               originalRelativePath: "2026/day1/IMG_1.CR3", grant: Self.grantB)
            == .moved(ExportOutputLocation(rootID: Self.grantB, subpath: "2026/day1")))
        // The configuration's own subfolder stays below the original's present folder.
        let web = Self.destination(.sameAsOriginal, subfolder: "Web")
        let frozenWeb = ExportOutputLocation(rootID: Self.grantA, subpath: "2026/day1/Web")
        #expect(DestinationPlanner.runLocation(destination: web, frozen: frozenWeb, originalRootID: Self.sourceA,
                                               originalRelativePath: "2026/day1/IMG_1.CR3", grant: Self.grantA) == .frozen)
        #expect(DestinationPlanner.runLocation(destination: web, frozen: frozenWeb, originalRootID: Self.sourceA,
                                               originalRelativePath: "2026/Lisbon/IMG_1.CR3", grant: Self.grantA)
            == .moved(ExportOutputLocation(rootID: Self.grantA, subpath: "2026/Lisbon/Web")))
    }

    @Test("Same folder as original: a folder that cannot be resolved is refused with its reason (no record, no grant for the present root, an unsafe folder name)")
    func refusals() {
        let same = Self.destination(.sameAsOriginal)
        let frozen = ExportOutputLocation(rootID: Self.grantA, subpath: "day1")
        #expect(DestinationPlanner.runLocation(destination: same, frozen: frozen, originalRootID: nil, originalRelativePath: nil, grant: nil)
            == .refused(.originalGone))
        #expect(DestinationPlanner.runLocation(destination: same, frozen: frozen, originalRootID: Self.sourceB,
                                               originalRelativePath: "day1/IMG_1.CR3", grant: nil) == .refused(.noGrant),
                "never the grant of the root the original used to be in")
        #expect(DestinationPlanner.runLocation(destination: same, frozen: frozen, originalRootID: Self.sourceA,
                                               originalRelativePath: "a:b/IMG_1.CR3", grant: Self.grantA) == .refused(.unsafeFolder))
        for refusal in ExportRunRefusal.allCases {
            #expect(!refusal.message.isEmpty && !refusal.message.contains("/"), "a reason in words, no path: \(refusal)")
        }
        #expect(ExportRunRefusal.noGrant.message.contains("Grant it in Destination"))
    }

    // MARK: The coordinator (fakes)

    /// One same-folder-as-original job of `photos`, frozen at `root` (a grant), left interrupted as
    /// after a quit: nothing has run.
    static func interruptedSameFolderJob(_ h: Harness, _ photos: [S06CoordinatorTests.Photo], root: OutputRootID) async throws -> JobID {
        let job = JobID()
        let config = ExportJobConfig(index: 0, preset: nil, settings: ExportSettings(format: .jpeg), destination: destination(.sameAsOriginal),
                                     naming: ExportJobNaming(template: ExportSettings.stemTemplate, custom: nil, start: 1))
        let intent = ExportJobIntent(jobID: job, configs: [config], targetCount: photos.count, outputCount: photos.count,
                                     targetManifestHash: FakeDigester.digest(Data("targets".utf8)), recipeChoice: .currentSaved)
        let bytes = Data("b1g-\(job)".utf8)
        let plans = photos.map { photo in
            ExportItemPlan(variantID: photo.variant, revisionID: photo.revision, recipeHash: photo.recipeHash, sourceHash: photo.sourceHash,
                           dependencyHash: FakeDigester.digest(Data("dependency".utf8)), settingsHash: FakeDigester.digest(Data("settings".utf8)),
                           stem: "IMG_\(photo.index)", fileExtension: "jpg", outputRootID: root)
        }
        _ = try await h.memory.enqueueExport(ExportEnqueue(
            commandID: CommandID(), jobID: job, intent: intent, intentBytes: bytes, intentHash: FakeDigester.digest(bytes), rootID: root,
            newRoot: nil, items: plans, occupiedKeys: []
        ))
        let interrupted = try await h.memory.markInterruptedExportJobs(commandID: CommandID())
        #expect(interrupted == [job])
        return job
    }

    @Test("Resume: an item whose original moved to another granted root is written there and nowhere else; an item whose original stayed keeps its folder")
    func resumeFollowsTheOriginal() async throws {
        let h = Harness()
        try await h.open()
        let stays = try h.photo(0)
        let moves = try h.photo(1)
        let grantA = h.memory.grant(h.sourceRoot, path: "/src")
        let job = try await Self.interruptedSameFolderJob(h, [stays, moves], root: grantA.rootID)
        #expect(h.memory.items(job).map(\.outputRootID) == [grantA.rootID, grantA.rootID], "frozen beside the originals at Queue")

        // While the job is interrupted the second original is moved to another source root (a Library
        // folder command; the catalog's record names the new place), which has its own grant.
        let movedRoot = SourceRootID()
        await h.resolver.register(rootID: movedRoot, url: URL(fileURLWithPath: "/moved", isDirectory: true))
        let grantB = h.memory.grant(movedRoot, path: "/moved")
        try h.move(moves, to: movedRoot, folder: "/moved")

        _ = try await h.coordinator.resume(job)
        try await h.settle(job)
        let items = h.memory.items(job)
        #expect(h.memory.job(job)?.state == .completed && items.map(\.state) == [.succeeded, .succeeded], "\(items.map { $0.outcomeCode ?? "ok" })")
        #expect(items.map(\.outputRootID) == [grantA.rootID, grantB.rootID], "the moved original's item is recorded in its present folder")
        #expect(h.destination.names(in: "/src").filter { !OutputNaming.isOwnPartialName($0) } == ["IMG_0.jpg"],
                "nothing of the moved photo is written to the folder it had at Queue")
        #expect(h.destination.names(in: "/moved").filter { !OutputNaming.isOwnPartialName($0) } == ["IMG_1.jpg"])
        let relocations = h.memory.state.withLock { $0.relocations }
        #expect(relocations.count == 1 && relocations.first?.itemID == 1 && relocations.first?.location == ExportOutputLocation(rootID: grantB.rootID, subpath: nil),
                "only the item whose original moved was moved")
        #expect(h.destination.temporaries.isEmpty)
    }

    @Test("Resume: an item whose original is now in a root without a grant fails with the reason; nothing is rendered or written for it, and the other item exports")
    func resumeRefusesAnUngrantedFolder() async throws {
        let h = Harness()
        try await h.open()
        let stays = try h.photo(0)
        let moves = try h.photo(1)
        let grantA = h.memory.grant(h.sourceRoot, path: "/src")
        let job = try await Self.interruptedSameFolderJob(h, [moves, stays], root: grantA.rootID)
        let movedRoot = SourceRootID()
        await h.resolver.register(rootID: movedRoot, url: URL(fileURLWithPath: "/moved", isDirectory: true))
        try h.move(moves, to: movedRoot, folder: "/moved")

        _ = try await h.coordinator.resume(job)
        try await h.settle(job)
        let items = h.memory.items(job)
        #expect(items.map(\.state) == [.failed, .succeeded], "the job goes on: only the unresolved item fails")
        #expect(items[0].outcomeCode == PhotoErrorCode.permissionDenied.rawValue && items[0].outputRootID == grantA.rootID)
        try await h.waitFor { h.events.all.contains { if case .itemFailed = $0 { return true } else { return false } } }
        let details = h.events.all.compactMap { event -> String? in
            if case .itemFailed(_, let itemID, _, let detail) = event, itemID == 0 { return detail } else { return nil }
        }
        #expect(details == ["No permission to save beside this original. Grant it in Destination, then Retry."])
        let rendered = h.renderer.state.withLock { $0.requests.count }
        #expect(rendered == 1, "the refused item was never rendered")
        #expect(h.destination.names(in: "/src").filter { !OutputNaming.isOwnPartialName($0) } == ["IMG_0.jpg"])
        let relocations = h.memory.state.withLock { $0.relocations.count }
        #expect(h.destination.names(in: "/moved").isEmpty && relocations == 0)
    }
}

extension S06CoordinatorTests.Harness {
    /// Batch B1-G: the catalog's record of `photo` after a Library folder command moved its original
    /// to `root` (the file is at `folder` now; nothing else of the record changes).
    func move(_ photo: S06CoordinatorTests.Photo, to root: SourceRootID, folder: String) throws {
        let old = try #require(memory.state.withLock { $0.records[photo.variant] })
        let name = (old.relativePath as NSString).lastPathComponent
        files.put("\(folder)/\(name)", try #require(files.data("/src/\(name)")))
        let record = DevelopSourceRecord(
            variantID: old.variantID, assetID: old.assetID, sourceHash: old.sourceHash, rootID: root, relativePath: name,
            orientation: old.orientation, declaredWidth: old.declaredWidth, declaredHeight: old.declaredHeight, verifiedSize: old.verifiedSize,
            verifiedModificationNanoseconds: old.verifiedModificationNanoseconds, availability: old.availability,
            headRevisionID: old.headRevisionID, headRecipe: old.headRecipe, headRecipeHash: old.headRecipeHash, make: old.make, model: old.model,
            recipe: old.recipe, recipeFailure: old.recipeFailure, metadata: old.metadata
        )
        memory.state.withLock { $0.records[photo.variant] = record }
    }
}
