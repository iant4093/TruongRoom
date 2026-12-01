import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoApplication

/// A recording store for the S20c commands (document 25: fakes never satisfy a real-app release
/// test; the real catalog is S20cVariantStoreTests and the real app VariantsStacksRealUseTests).
/// It records every chunk the controller submits, acknowledges each item `applied` (with a
/// `created` entry per copy), keeps a one-entry undo list of the last undoable op, and answers the
/// planning reads from configured stacks and variant records.
final class FakeVariantStackStore: CollectionStore, VariantStackStore, @unchecked Sendable {
    private let lock = NSLock()
    var chunks: [LibraryOpChunk] = []
    var stackSnapshots: [StackSnapshot] = []
    var records: [VariantID: VariantRecord] = [:]
    var copiesOfMasters: [VariantID: [VariantID]] = [:]
    var collections: [CollectionRecord] = []
    private var sequence: Int64 = 0
    private var top: LibraryOpSummary?
    private var items: [LibraryOpID: [LibraryOpItemOutcome]] = [:]

    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    var recorded: [LibraryOpChunk] { withLock { chunks } }

    func commitLibraryOpChunk(_ chunk: LibraryOpChunk) async throws -> LibraryOpAcknowledgement {
        withLock {
            sequence += 1
            chunks.append(chunk)
            let moved: BatchItemStatus = chunk.header.kind == LibraryOpKind.undo ? .reverted : chunk.header.kind == LibraryOpKind.redo ? .reapplied : .applied
            let outcomes = chunk.targets.map { LibraryOpItemOutcome(itemIndex: $0.itemIndex, variantID: $0.variantID, status: moved) }
            let created: [CreatedCopy]? = chunk.header.kind == LibraryOpKind.variantCreate ? chunk.targets.map { target in
                CreatedCopy(itemIndex: target.itemIndex, variant: target.variantID, source: target.copy!.source, sourceRevision: RevisionID(),
                            revision: target.copy!.revision, label: "Copy \(target.itemIndex + 1)", stack: target.copy!.stack, stackPosition: 1,
                            joinedCollection: chunk.header.payload.collection != nil, descriptiveCopied: false)
            } : nil
            items[chunk.header.opID, default: []] += outcomes
            if LibraryOpKind.undoable.contains(chunk.header.kind), chunk.chunkIndex == 0 {
                top = LibraryOpSummary(opID: chunk.header.opID, kind: chunk.header.kind, payload: chunk.header.payload, label: chunk.header.label,
                                       targetCount: chunk.header.targetCount, itemCount: chunk.header.targetCount, sequence: try! CommandSequence(sequence))
            } else if chunk.header.kind == LibraryOpKind.undo {
                top = nil
            }
            let outcome: BatchItemStatus? = chunk.header.targetCount == 0 ? (chunk.header.kind == LibraryOpKind.undo ? .reverted : .applied) : nil
            return LibraryOpAcknowledgement(
                commandID: chunk.commandID, sequence: try! CommandSequence(sequence),
                result: LibraryOpChunkResult(opID: chunk.header.opID, chunkIndex: chunk.chunkIndex, sequence: sequence, outcome: outcome, items: outcomes,
                                             created: created),
                replayed: false
            )
        }
    }

    func collectionsSnapshot() async throws -> CollectionsSnapshot {
        withLock {
            CollectionsSnapshot(collections: collections, quickCollectionID: nil, quickCount: 0, targetID: nil, allPhotographsCount: 10, previousImportCount: 0)
        }
    }

    func libraryUndoTops() async throws -> LibraryUndoTops {
        withLock { LibraryUndoTops(undo: top.map { .op($0) }, redo: nil) }
    }

    func libraryOpItems(_ opID: LibraryOpID, from: Int, limit: Int) async throws -> [LibraryOpItemOutcome] {
        withLock { Array((items[opID] ?? []).dropFirst(from).prefix(limit)) }
    }

    func collectionMembers(_ id: CollectionID) async throws -> [VariantID] { [] }
    func members(among variants: [VariantID], of id: CollectionID) async throws -> Set<VariantID> { [] }

    func stacks(containing variants: [VariantID]) async throws -> [StackSnapshot] {
        withLock { stackSnapshots.filter { snapshot in snapshot.state.members.contains(where: variants.contains) } }
    }

    func variantRecords(_ variants: [VariantID]) async throws -> [VariantRecord] {
        withLock { variants.compactMap { records[$0] } }
    }

    func liveCopies(ofMasters variants: [VariantID]) async throws -> [VariantID] {
        withLock { variants.flatMap { copiesOfMasters[$0] ?? [] } }
    }
}

/// The main-actor S20c commands (S20 brief sections 4 and 5; ADR-051) against the recording store:
/// copy requests and sorted new IDs, chunking, the collection join, stack plans recorded as
/// before/after, planner refusals that submit nothing, collapse as a non-undo command, rename,
/// removal targets of masters with copies, the Library undo of copies, and the refusal on a
/// catalog without schema 11.
@Suite("S20c controller: virtual copies and stacks as Library ops", .serialized)
struct S20cVariantsControllerTests {
    typealias Box = S05aBatchServiceTests.Box

    @MainActor
    static func rig(collections: [CollectionRecord] = [], variantStore: Bool = true) async -> (FakeVariantStackStore, CollectionsController, Box<[VariantsChange]>) {
        let store = FakeVariantStackStore()
        store.collections = collections
        let controller = CollectionsController(ruleCodec: S19bRuleCodec(), edits: nil)
        let changes = Box<[VariantsChange]>([])
        controller.onVariantsChanged = { changes.value.append($0) }
        controller.catalogChanged(store: store, writable: true)
        if variantStore { controller.setVariantStackStore(store) }
        _ = await S05EditServiceTests.waitUntil { controller.isLoaded }
        return (store, controller, changes)
    }

    @MainActor
    static func settle(_ controller: CollectionsController) async -> Bool {
        await S05EditServiceTests.waitUntil { controller.pendingCount == 0 }
    }

    @MainActor
    @Test("⌘' on 5 photos in chunks of 2: one op, 3 chunks, one copy request per item in source order, new IDs sorted, joins the viewed collection; created copies reported")
    func createCopies() async throws {
        let best = CollectionRecord(id: CollectionID(), kind: .manual, parentID: nil, name: "Best", photoCount: 0, createdSequence: 1)
        let (store, controller, changes) = await Self.rig(collections: [best])
        controller.chunkSize = 2
        let sources = (0..<5).map { _ in VariantID() }
        #expect(controller.createVirtualCopies(sources, joining: best.id) == nil)
        #expect(await Self.settle(controller))
        let chunks = store.recorded
        #expect(chunks.count == 3 && Set(chunks.map(\.header.opID)).count == 1)
        #expect(chunks.allSatisfy { $0.header.kind == LibraryOpKind.variantCreate && $0.commandKind == "variant.createCopy" })
        let targets = chunks.flatMap(\.targets)
        #expect(targets.map { $0.copy?.source } == sources, "item i copies source i")
        let ids = targets.map(\.variantID)
        #expect(ids == ids.sorted { $0.networkOrderBytes.lexicographicallyPrecedes($1.networkOrderBytes) }, "item order = ID order (stable creation ties)")
        #expect(chunks[0].header.payload.collection == best.id && chunks[0].header.label == "Create Virtual Copies (5 Photos)")
        #expect(String(decoding: chunks[0].intent, as: UTF8.self).contains("\"copy\""), "the copy request is in the intent (a retry carries the same IDs)")
        #expect(changes.value.last?.created == ids && changes.value.last?.undoOrRedo == false)
        if case .saved(_, _, let changed) = controller.state { #expect(changed == 5) } else { Issue.record("Saved after the last chunk: \(controller.state)") }
    }

    @MainActor
    @Test("A collection that is not a viewable collection is not joined; one copy names its variant in the payload")
    func noJoinAndSingle() async throws {
        let (store, controller, _) = await Self.rig()
        let source = VariantID()
        #expect(controller.createVirtualCopies([source], joining: CollectionID()) == nil)
        #expect(await Self.settle(controller))
        let chunk = try #require(store.recorded.first)
        #expect(chunk.header.payload.collection == nil && chunk.header.payload.variant == chunk.targets.first?.variantID)
        #expect(chunk.header.label == "Create Virtual Copy")
    }

    @MainActor
    @Test("Without schema 11 every S20c command is refused with the reason and nothing is submitted")
    func olderCatalog() async throws {
        let (store, controller, _) = await Self.rig(variantStore: false)
        #expect(controller.createVirtualCopies([VariantID()], joining: nil) == "This catalog needs a format upgrade for virtual copies and stacks")
        #expect(controller.groupIntoStack([VariantID(), VariantID()], top: nil) != nil)
        #expect(controller.setStackCollapsed(of: VariantID(), collapsed: nil) != nil)
        #expect(store.recorded.isEmpty)
    }

    @MainActor
    @Test("⌘G records the stacks before (absorbed) and after; one photo is refused at once; ⇧S on an unstacked photo submits nothing and says why")
    func groupAndRefusals() async throws {
        let (store, controller, changes) = await Self.rig()
        let v = (0..<4).map { _ in VariantID() }
        let old = StackSnapshot(state: StackState(stack: StackID(), collapsed: true, members: [v[2], v[3]]), live: [v[2], v[3]], createdSequence: 1)
        store.stackSnapshots = [old]
        #expect(controller.groupIntoStack([v[0]], top: v[0]) == StackRefusal.needsTwoPhotos.message)
        #expect(controller.groupIntoStack([v[0], v[1], v[2]], top: v[1]) == nil)
        #expect(await Self.settle(controller))
        let chunk = try #require(store.recorded.last)
        #expect(chunk.header.kind == LibraryOpKind.stackGroup && chunk.header.targetCount == 0)
        #expect(chunk.header.payload.beforeStacks == [old.state])
        #expect(chunk.header.payload.stacks?.first?.members == [v[1], v[0], v[2], v[3]])
        #expect(chunk.header.label == "Group into Stack (4 Photos)")
        #expect(changes.value.last?.kind == LibraryOpKind.stackGroup)
        let before = store.recorded.count
        #expect(controller.moveToTopOfStack(VariantID()) == nil, "accepted: the planner decides in submission order")
        #expect(await Self.settle(controller))
        #expect(store.recorded.count == before && controller.notice == StackRefusal.notStacked.message)
    }

    @MainActor
    @Test("S toggles from the stored state (not an undo step); Unstack, Remove from Stack and the moves record before/after")
    func collapseAndMoves() async throws {
        let (store, controller, _) = await Self.rig()
        let v = (0..<3).map { _ in VariantID() }
        let stack = StackSnapshot(state: StackState(stack: StackID(), collapsed: true, members: v), live: Set(v), createdSequence: 1)
        store.stackSnapshots = [stack]
        #expect(controller.setStackCollapsed(of: v[1], collapsed: nil) == nil)
        #expect(controller.moveInStack(v[0], by: 1) == nil)
        #expect(controller.removeFromStack([v[2]]) == nil)
        #expect(controller.unstack([v[0]]) == nil)
        #expect(await Self.settle(controller))
        let kinds = store.recorded.map(\.header.kind)
        #expect(kinds == [LibraryOpKind.stackSetCollapsed, LibraryOpKind.stackMove, LibraryOpKind.stackRemove, LibraryOpKind.stackUnstack])
        let collapse = store.recorded[0].header.payload
        #expect(collapse.stack == stack.id && collapse.collapsed == false)
        #expect(store.recorded[1].header.payload.stacks?.first?.members == [v[1], v[0], v[2]])
        #expect(store.recorded[2].header.payload.stacks?.first?.members == [v[0], v[1]])
        #expect(store.recorded[3].header.payload.stacks == [] && store.recorded[3].header.label == "Unstack (3 Photos)")
    }

    @MainActor
    @Test("Rename: a copy's name is checked, the old name recorded; a master is refused; removal targets add a master's live copies (U20-7)")
    func renameAndRemoval() async throws {
        let (store, controller, _) = await Self.rig()
        let master = VariantID()
        let copy = VariantID()
        let asset = AssetID()
        store.records = [
            master: VariantRecord(variantID: master, assetID: asset, label: "", copyOf: nil, removed: false, fileName: "IMG_0042.CR3"),
            copy: VariantRecord(variantID: copy, assetID: asset, label: "Copy 1", copyOf: master, removed: false, fileName: "IMG_0042.CR3"),
        ]
        store.copiesOfMasters = [master: [copy]]
        #expect(controller.renameVirtualCopy(copy, to: "   ") == "Type a name.")
        #expect(controller.renameVirtualCopy(copy, to: " B&W ") == nil)
        #expect(controller.renameVirtualCopy(master, to: "Master") == nil)
        #expect(await Self.settle(controller))
        let rename = try #require(store.recorded.first)
        #expect(store.recorded.count == 1 && rename.header.payload.name == "B&W" && rename.header.payload.beforeName == "Copy 1")
        #expect(rename.header.label == "Rename Virtual Copy “Copy 1” to “B&W”")
        #expect(controller.notice == "Only a virtual copy can be renamed.")
        let targets = await controller.removalTargets([master])
        #expect(targets.variants == [master, copy] && targets.copies == 1 && targets.fileName == "IMG_0042.CR3")
    }

    @MainActor
    @Test("⌘' on a photo of a collapsed stack: the stack is expanded first (stack.setCollapsed, not an undo step), then the copy is made and reported for selection; an expanded or unstacked source adds no expansion")
    func copyFromCollapsedStackExpandsIt() async throws {
        let (store, controller, changes) = await Self.rig()
        let v = (0..<4).map { _ in VariantID() }
        let collapsed = StackSnapshot(state: StackState(stack: StackID(), collapsed: true, members: [v[0], v[1]]), live: [v[0], v[1]], createdSequence: 1)
        let expanded = StackSnapshot(state: StackState(stack: StackID(), collapsed: false, members: [v[2], v[3]]), live: [v[2], v[3]], createdSequence: 2)
        store.stackSnapshots = [collapsed, expanded]
        #expect(controller.createVirtualCopies([v[1]], joining: nil) == nil)
        #expect(await Self.settle(controller))
        let first = store.recorded
        #expect(first.map(\.header.kind) == [LibraryOpKind.stackSetCollapsed, LibraryOpKind.variantCreate], "expand, then copy")
        #expect(first[0].header.payload.stack == collapsed.id && first[0].header.payload.collapsed == false)
        #expect(first[0].header.label == StackLabels.collapse(false))
        #expect(changes.value.last?.created == first[1].targets.map(\.variantID), "the copy is reported for selection")
        guard case .op(let top)? = try await store.libraryUndoTops().undo else {
            Issue.record("the copy is on the Library undo list")
            return
        }
        #expect(top.kind == LibraryOpKind.variantCreate, "the expansion is not an undo step")
        // An expanded stack, or a photo in no stack: no expansion.
        #expect(controller.createVirtualCopies([v[2], VariantID()], joining: nil) == nil)
        #expect(await Self.settle(controller))
        #expect(store.recorded.dropFirst(first.count).map(\.header.kind) == [LibraryOpKind.variantCreate])
        #expect(controller.pendingCount == 0)
    }

    @MainActor
    @Test("Library ⌘Z of new copies: the undo op names the create op and its recorded copies; the change is reported as an undo")
    func undoCopies() async throws {
        let (store, controller, changes) = await Self.rig()
        #expect(controller.createVirtualCopies([VariantID(), VariantID()], joining: nil) == nil)
        #expect(await Self.settle(controller))
        let created = store.recorded.flatMap(\.targets).map(\.variantID)
        controller.undo()
        #expect(await Self.settle(controller))
        let undo = try #require(store.recorded.last)
        #expect(undo.header.kind == LibraryOpKind.undo && undo.header.sourceOpID == store.recorded.first?.header.opID)
        #expect(undo.targets.map(\.variantID) == created && undo.header.label == "Undo Create Virtual Copies (2 Photos)")
        #expect(changes.value.last?.undoOrRedo == true && changes.value.last?.kind == LibraryOpKind.variantCreate)
    }
}
