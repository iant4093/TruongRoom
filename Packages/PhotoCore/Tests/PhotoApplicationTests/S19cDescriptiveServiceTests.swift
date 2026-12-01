import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoApplication

/// The main-actor descriptive path (S19c; S19 brief sections 2.4 and 4) against the in-memory
/// stores: one batch and one admission slot per change, planned from the Saved state after every
/// earlier command; nothing submitted when nothing changes; chunking with keywords created by the
/// first chunk; order with flags and ratings; Library undo and redo; keyword definition commands
/// and the delete of a keyword photos carry; refusals. The real store is PhotoCatalogTests.
@Suite("S19c descriptive path: batches, keywords, templates on the durable command path", .serialized)
struct S19cDescriptiveServiceTests {
    @MainActor
    static func service(_ store: FakeEditStore, _ descriptive: FakeDescriptiveStore?, writable: Bool = true) -> DurableEditController {
        let service = DurableEditController(services: DurableEditController.Services(
            codec: FakeRecipeCodec(), digester: FakeDigester(), osRawIdentity: { "26A434" }
        ))
        service.catalogChanged(store: store, writable: writable, batchStore: store, descriptiveStore: descriptive)
        return service
    }

    @MainActor
    static func setUp(photos count: Int) async -> (FakeEditStore, FakeDescriptiveStore, DurableEditController, [VariantID]) {
        let store = FakeEditStore()
        let descriptive = FakeDescriptiveStore(edits: store)
        let targets = S05aBatchServiceTests.photos(store, count).map(\.0)
        let controller = Self.service(store, descriptive)
        _ = await S05EditServiceTests.waitUntil { controller.isReady }
        return (store, descriptive, controller, targets)
    }

    final class Acknowledged: @unchecked Sendable {
        var batches: [(Set<VariantID>, Bool)] = []
    }

    @MainActor
    @Test("A committed caption is one batch: Saving… until acknowledged, Saved names the batch, recipes, flags and ratings are untouched")
    func oneBatchPerChange() async throws {
        let (store, descriptive, service, targets) = await Self.setUp(photos: 3)
        _ = try #require(service.setMetadata(.rating(try Rating(4)), on: [targets[0]], scope: .selection).ticket)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        let acknowledged = Acknowledged()
        service.onBatchAcknowledged = { moved, definitions in acknowledged.batches.append((moved, definitions)) }
        let heads = targets.map { store.head($0)!.0 }
        store.closeGate()
        let ticket = try #require(service.applyDescriptive(try DescriptivePatch(set: [.caption: "Evening light"]), on: targets, scope: .selection).ticket)
        #expect(ticket.label == "Caption (3 Photos)" && ticket.targetCount == 3)
        #expect(service.saveState == .saving(pending: 1, waitingForDisk: false) && service.isDescriptivePending)
        #expect(service.libraryUndoStep() == HistoryMenuStep(enabled: true, title: "Undo Caption (3 Photos)"))
        #expect(descriptive.set(targets[0])?.isEmpty == true, "nothing is stored before the commit")
        store.openGate()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        guard case .savedBatch(_, let batch, let items) = service.saveState else {
            Issue.record("not saved: \(service.saveState)")
            return
        }
        #expect(batch == ticket.batchID && items == 3 && !service.isDescriptivePending)
        for (index, variant) in targets.enumerated() {
            #expect(descriptive.set(variant)?.fields == [.caption: "Evening light"])
            #expect(store.recipe(store.head(variant)!.0) == store.recipe(heads[index]), "recipe bytes copied")
        }
        #expect(store.metadata(targets[0])?.rating.stars == 4 && store.metadata(targets[1])?.rating.stars == 0, "flags and ratings copied")
        #expect(acknowledged.batches.count == 1 && acknowledged.batches[0].0 == Set(targets) && acknowledged.batches[0].1 == false)
        #expect(await S05EditServiceTests.waitUntil { service.libraryUndo.undo?.label == "Caption (3 Photos)" })
        // The intent carries the patch text, the frozen targets and an informational time.
        guard case .descriptive(let chunk)? = descriptive.chunks.first else {
            Issue.record("no descriptive chunk")
            return
        }
        let intent = try #require(try JSONSerialization.jsonObject(with: chunk.intent) as? [String: Any])
        #expect(intent["action"] as? String == "descriptive.set" && (intent["targets"] as? [Any])?.count == 3 && intent["patch"] is String)
        #expect((intent["recordedAtMilliseconds"] as? Int64 ?? 0) > 1_700_000_000_000, "an informational edit time (never used for order)")
        #expect(chunk.header.kind == DescriptiveBatchKind.set && chunk.header.field == "descriptive" && chunk.header.scope == .selection)
    }

    @MainActor
    @Test("Every target already shows the value: no batch, no command, a note instead (nothing to save or undo)")
    func unchangedSubmitsNothing() async throws {
        let (store, _, service, targets) = await Self.setUp(photos: 2)
        let patch = try DescriptivePatch(set: [.title: "Kamo"])
        _ = try #require(service.applyDescriptive(patch, on: targets, scope: .selection).ticket)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        let commands = store.batchCommandCount
        let saved = service.saveState
        _ = try #require(service.applyDescriptive(patch, on: targets, scope: .selection).ticket)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        #expect(store.batchCommandCount == commands && store.libraryLists.undo.count == 1)
        #expect(service.saveState == saved, "Saved still names the first batch")
        #expect(service.batchNotice == "No change: 2 photos already set (Title)")
    }

    @MainActor
    @Test("Ten targets in chunks of four are one admission slot and three commands; only the first chunk creates the new keywords")
    func chunksAndCreatedKeywords() async throws {
        let (store, descriptive, service, targets) = await Self.setUp(photos: 10)
        service.batchChunkSize = 4
        let places = KeywordDraft(parentID: nil, name: "Places")
        let kyoto = KeywordDraft(parentID: places.id, name: "Kyoto")
        let patch = try DescriptivePatch(addKeywords: [kyoto.id])
        _ = try #require(service.applyDescriptive(patch, createKeywords: [places, kyoto], on: targets, scope: .selection, step: "Add Keyword Kyoto").ticket)
        #expect(service.pendingCount == 1)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        #expect(store.batchCommandCount == 3 && store.libraryLists.undo.count == 1)
        let chunks = descriptive.chunks.compactMap { chunk -> DescriptiveSetChunk? in
            if case .descriptive(let set) = chunk { return set }
            return nil
        }
        #expect(chunks.map(\.targets.count) == [4, 4, 2] && chunks.map(\.createKeywords.count) == [2, 0, 0])
        #expect(Set(chunks.map(\.header)).count == 1 && chunks.map(\.chunkIndex) == [0, 1, 2])
        #expect(targets.allSatisfy { descriptive.set($0)?.keywords == [kyoto.id] })
        #expect(descriptive.keyword(kyoto.id)?.parentID == places.id)
        if case .savedBatch(_, _, let items) = service.saveState { #expect(items == 10) } else { Issue.record("\(service.saveState)") }
        #expect(await S05EditServiceTests.waitUntil { service.libraryUndoStep().title == "Undo Add Keyword Kyoto (10 Photos)" })
    }

    @MainActor
    @Test("A rating pressed right after a caption is based on the caption's new head: both are saved, in order")
    func orderWithOtherBatches() async throws {
        let (store, descriptive, service, targets) = await Self.setUp(photos: 2)
        store.closeGate()
        _ = try #require(service.applyDescriptive(try DescriptivePatch(set: [.caption: "First"]), on: targets, scope: .selection).ticket)
        _ = try #require(service.setMetadata(.rating(try Rating(5)), on: targets, scope: .selection).ticket)
        _ = try #require(service.applyDescriptive(try DescriptivePatch(set: [.title: "Second"]), on: [targets[0]], scope: .selection).ticket)
        #expect(service.pendingCount == 3)
        store.openGate()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        #expect(service.failure == nil)
        #expect(descriptive.set(targets[0])?.fields == [.caption: "First", .title: "Second"] && descriptive.set(targets[1])?.fields == [.caption: "First"],
                "\(String(describing: descriptive.set(targets[0])?.fields)) / \(String(describing: descriptive.set(targets[1])?.fields))")
        #expect(store.metadata(targets[0])?.rating.stars == 5 && store.metadata(targets[1])?.rating.stars == 5)
        #expect(store.head(targets[0])?.1 == 3 && store.head(targets[1])?.1 == 2, "one generation per step")
        #expect(store.libraryLists.undo.count == 3)
    }

    @MainActor
    @Test("Library ⌘Z undoes the newest descriptive batch as one unit; ⇧⌘Z redoes it")
    func libraryUndoRedo() async throws {
        let (store, descriptive, service, targets) = await Self.setUp(photos: 3)
        _ = try #require(service.applyDescriptive(try DescriptivePatch(set: [.caption: "Trip"]), on: targets, scope: .selection).ticket)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && service.libraryUndo.undo != nil })
        service.undoLibraryBatch()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && service.libraryUndo.redo != nil })
        #expect(targets.allSatisfy { descriptive.set($0)?.isEmpty == true })
        #expect(service.libraryRedoStep().title == "Redo Caption (3 Photos)" && service.batchNotice == nil)
        service.redoLibraryBatch()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && service.libraryUndo.redo == nil })
        #expect(targets.allSatisfy { descriptive.set($0)?.fields == [.caption: "Trip"] })
        #expect(store.libraryLists.undo.count == 1 && store.libraryLists.redo.isEmpty)
    }

    // MARK: Keyword definitions

    @Test("A keyword request is planned against the live keywords; a taken name, a move into itself and no change are refused in the user's words")
    @MainActor
    func keywordPlans() throws {
        func entry(_ id: KeywordID, _ name: String, _ parent: KeywordID? = nil) -> KeywordListEntry {
            KeywordListEntry(keyword: Keyword(id: id, parentID: parent, attributes: KeywordAttributes(name: name)), directCount: 0, inclusiveCount: 0)
        }
        let (places, japan, kyoto, travel) = (KeywordID(), KeywordID(), KeywordID(), KeywordID())
        let tree = KeywordTree(entries: [entry(places, "Places"), entry(japan, "Japan", places), entry(kyoto, "Kyoto", japan), entry(travel, "Travel")])
        func refusal(_ request: DurableEditController.KeywordRequest) -> String? {
            do {
                _ = try DurableEditController.plan(request, in: tree)
                return nil
            } catch {
                return (error as? DurableEditController.KeywordRefusal)?.message
            }
        }
        let create = try DurableEditController.plan(.create(name: "  New   York ", parent: places), in: tree)
        #expect(create.kind == DescriptiveBatchKind.keywordCreate && create.label == "Create Keyword New York")
        #expect(create.definition.changes.count == 1 && create.definition.changes[0].before == nil && create.definition.changes[0].after.parentID == places)
        #expect(refusal(.create(name: "TRAVEL", parent: nil)) == "A keyword named “Travel” already exists here")
        #expect(refusal(.create(name: "  ", parent: nil)) == "A keyword name has 1 to 256 characters")
        #expect(refusal(.create(name: "x", parent: KeywordID())) == "The keyword does not exist any more")

        let rename = try DurableEditController.plan(.rename(kyoto, to: "Kyōto"), in: tree)
        #expect(rename.kind == DescriptiveBatchKind.keywordRename && rename.label == "Rename Keyword Kyoto to Kyōto")
        #expect(rename.definition.changes[0].before?.attributes.name == "Kyoto" && rename.definition.changes[0].after.attributes.name == "Kyōto")
        #expect(refusal(.rename(kyoto, to: "Kyoto")) == "The keyword already has this name")
        #expect(try DurableEditController.plan(.rename(kyoto, to: "KYOTO"), in: tree).definition.changes[0].after.attributes.name == "KYOTO", "its own name in another case is a rename")

        let move = try DurableEditController.plan(.move(kyoto, to: nil), in: tree)
        #expect(move.kind == DescriptiveBatchKind.keywordMove && move.definition.changes[0].after.parentID == nil)
        #expect(refusal(.move(places, to: kyoto)) == "A keyword cannot be moved inside itself")
        #expect(refusal(.move(kyoto, to: japan)) == "The keyword is already there")

        let edit = try DurableEditController.plan(.edit(japan, KeywordAttributes(name: "Japan", synonyms: [" Nippon ", "NIPPON", "日本"], isPerson: false)), in: tree)
        #expect(edit.definition.changes[0].after.attributes.synonyms == ["Nippon", "日本"], "synonyms are cleaned and distinct by key")
        #expect(refusal(.edit(japan, KeywordAttributes(name: "Japan"))) == "Nothing changed")

        let delete = try DurableEditController.plan(.delete(places), in: tree)
        #expect(delete.kind == DescriptiveBatchKind.keywordDelete && delete.definition.subjectID == places)
        #expect(delete.definition.changes.map(\.after.attributes.name) == ["Places", "Japan", "Kyoto"] && delete.definition.changes.allSatisfy { $0.after.isDeleted })
    }

    @MainActor
    @Test("Create and rename are batches without items on the Library undo list; ⌘Z puts the keyword back; a refused request leaves a note and no command")
    func definitionCommands() async throws {
        let (store, descriptive, service, _) = await Self.setUp(photos: 1)
        let acknowledged = Acknowledged()
        service.onBatchAcknowledged = { moved, definitions in acknowledged.batches.append((moved, definitions)) }
        _ = try #require(service.changeKeyword(.create(name: "Travel", parent: nil)).ticket)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        let travel = try #require(descriptive.keyword(named: "Travel"))
        #expect(acknowledged.batches.count == 1 && acknowledged.batches[0].0.isEmpty && acknowledged.batches[0].1, "a definition changed, no photo moved")
        #expect(service.saveState.isSaved)
        #expect(await S05EditServiceTests.waitUntil { service.libraryUndo.undo?.label == "Create Keyword Travel" })
        #expect(service.libraryUndoStep().title == "Undo Create Keyword Travel", "never shown as a partial batch")

        _ = try #require(service.changeKeyword(.rename(travel.id, to: "Trips")).ticket)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && descriptive.keyword(travel.id)?.attributes.name == "Trips" })
        service.undoLibraryBatch()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && descriptive.keyword(travel.id)?.attributes.name == "Travel" })
        #expect(service.batchNotice == nil && acknowledged.batches.last?.1 == true)
        service.redoLibraryBatch()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && descriptive.keyword(travel.id)?.attributes.name == "Trips" })

        // A duplicate name: no command, a note in the user's words.
        let commands = store.batchCommandCount
        _ = service.changeKeyword(.create(name: "TRIPS", parent: nil))
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && service.batchNotice != nil })
        #expect(service.batchNotice == "A keyword named “Trips” already exists here" && store.batchCommandCount == commands)
        guard case .definition(let chunk)? = descriptive.chunks.first else {
            Issue.record("no definition chunk")
            return
        }
        #expect(chunk.header.targetCount == 1 && chunk.header.chunkCount == 1 && chunk.header.field == "keyword" && chunk.header.value == travel.id.description)
    }

    @MainActor
    @Test("Deleting a keyword five photos carry: they lose it in chunks, the tombstones come with the last chunk; without photos it is one definition command")
    func deleteKeyword() async throws {
        let (store, descriptive, service, targets) = await Self.setUp(photos: 6)
        service.batchChunkSize = 2
        let travel = KeywordDraft(parentID: nil, name: "Travel")
        let inside = KeywordDraft(parentID: travel.id, name: "Road Trip")
        let unused = KeywordDraft(parentID: nil, name: "Unused")
        _ = try #require(service.applyDescriptive(try DescriptivePatch(addKeywords: [travel.id]), createKeywords: [travel, inside, unused],
                                                  on: Array(targets[0..<3]), scope: .selection).ticket)
        _ = try #require(service.applyDescriptive(try DescriptivePatch(addKeywords: [inside.id]), on: Array(targets[3..<5]), scope: .selection).ticket)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        let before = descriptive.chunks.count
        _ = try #require(service.changeKeyword(.delete(travel.id)).ticket)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        let chunks = descriptive.chunks.dropFirst(before).compactMap { chunk -> DescriptiveSetChunk? in
            if case .descriptive(let set) = chunk { return set }
            return nil
        }
        #expect(chunks.map(\.targets.count) == [2, 2, 1] && chunks.map { $0.definition != nil } == [false, false, true])
        #expect(chunks.allSatisfy { $0.header.kind == DescriptiveBatchKind.keywordDelete && $0.header.targetCount == 5 && $0.header.value == travel.id.description })
        #expect(Set(chunks[0].patch.removeKeywords) == [travel.id, inside.id] && chunks[0].patch.set.isEmpty)
        #expect(targets.allSatisfy { descriptive.set($0)?.isEmpty == true })
        #expect(descriptive.keyword(travel.id)?.isDeleted == true && descriptive.keyword(inside.id)?.isDeleted == true)
        #expect(await S05EditServiceTests.waitUntil { service.libraryUndo.undo?.label == "Delete Keyword Travel (5 Photos)" })
        // ⌘Z: the photos get the keywords back and the tombstones are lifted.
        service.undoLibraryBatch()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && descriptive.keyword(travel.id)?.isDeleted == false })
        #expect(descriptive.set(targets[0])?.keywords == [travel.id] && descriptive.set(targets[3])?.keywords == [inside.id])
        // A keyword no photo carries: one definition command.
        let commands = store.batchCommandCount
        _ = try #require(service.changeKeyword(.delete(unused.id)).ticket)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && descriptive.keyword(unused.id)?.isDeleted == true })
        #expect(store.batchCommandCount == commands + 1)
        #expect(await S05EditServiceTests.waitUntil { service.libraryUndo.undo?.label == "Delete Keyword Unused" })
    }

    // MARK: Refusals and templates

    @MainActor
    @Test("Refused without a writable catalog, without descriptive tables, with no targets and while a save failure is outstanding")
    func refusals() async throws {
        let store = FakeEditStore()
        let descriptive = FakeDescriptiveStore(edits: store)
        let targets = S05aBatchServiceTests.photos(store, 1).map(\.0)
        let patch = try DescriptivePatch(set: [.title: "x"])
        let readOnly = Self.service(store, descriptive, writable: false)
        #expect(readOnly.applyDescriptive(patch, on: targets, scope: .selection) == .refused(reason: "notWritable"))
        #expect(readOnly.descriptiveBlockedReason == "This catalog is open read-only")
        let older = Self.service(store, nil)
        _ = await S05EditServiceTests.waitUntil { older.isReady }
        #expect(older.applyDescriptive(patch, on: targets, scope: .selection) == .refused(reason: "notWritable"))
        #expect(older.descriptiveBlockedReason == "This catalog needs a format upgrade for keywords and metadata" && !older.supportsDescriptive)
        #expect(older.changeKeyword(.create(name: "x", parent: nil)) == .refused(reason: "notWritable"))
        let service = Self.service(store, descriptive)
        _ = await S05EditServiceTests.waitUntil { service.isReady }
        #expect(service.applyDescriptive(patch, on: [], scope: .selection) == .refused(reason: "noTargets"))
        // A failed chunk halts the queue; further changes are refused until Retry or Discard.
        store.failures = [(PhotoError(.diskFull, safeDiagnostic: "full"), 1)]
        _ = try #require(service.applyDescriptive(patch, on: targets, scope: .selection).ticket)
        #expect(await S05EditServiceTests.waitUntil { service.failure != nil })
        #expect(service.failure?.message == "Couldn't save the metadata change: the disk is full. Free some space, then choose Retry.")
        #expect(service.applyDescriptive(patch, on: targets, scope: .selection) == .refused(reason: "saveFailureOutstanding"))
        service.retryFailed()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && service.failure == nil })
        #expect(descriptive.set(targets[0])?.fields == [.title: "x"], "Retry sent the same command once")
        #expect(store.batchCommandCount == 1)
    }

    @MainActor
    @Test("Templates are saved and deleted as plain commands; applying one is a descriptive batch named after it")
    func templates() async throws {
        let (store, descriptive, service, targets) = await Self.setUp(photos: 2)
        let id = MetadataTemplateID()
        let body = try MetadataTemplateBody(fields: [.copyright: "© 2026 Example"])
        let saved = try await service.saveTemplate(id: id, name: "  © Example ", body: body, expectedVersion: nil)
        #expect(saved.result.version == 1)
        var templates = try #require(await service.metadataTemplates())
        #expect(templates.map(\.name) == ["© Example"])
        let duplicate = await S19cDescriptiveServiceTests.caught { _ = try await service.saveTemplate(id: MetadataTemplateID(), name: "© EXAMPLE", body: body, expectedVersion: nil) }
        #expect(duplicate?.detail == .targetExists)
        #expect(await S19cDescriptiveServiceTests.caught { _ = try await service.saveTemplate(id: id, name: " ", body: body, expectedVersion: 1) }?.code == .invalidInput)
        let (patch, step) = try #require(MetadataPanelModel.apply(templates[0]))
        _ = try #require(service.applyDescriptive(patch, on: targets, scope: .selection, step: step, template: id).ticket)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        #expect(targets.allSatisfy { descriptive.set($0)?.fields == [.copyright: "© 2026 Example"] })
        #expect(await S05EditServiceTests.waitUntil { service.libraryUndo.undo?.label == "Template © Example (2 Photos)" })
        #expect(store.libraryLists.undo.count == 1, "saving a template is not a Library undo step")
        _ = try await service.deleteTemplate(templates[0])
        templates = try #require(await service.metadataTemplates())
        #expect(templates.isEmpty)
    }

    /// ADR-115 area review finding 2: a template saved with keyword Travel, then Travel deleted,
    /// then Apply template. Before the fix the chunk named the tombstone, the transaction threw
    /// `invalidInput` (permanent), and every later edit was refused until Discard.
    @MainActor
    @Test("A change naming a keyword deleted since it was chosen is refused when planned: a note, no command, no save failure; later edits are accepted")
    func deletedKeywordIsRefusedNotAFailure() async throws {
        let (store, descriptive, service, targets) = await Self.setUp(photos: 2)
        let travel = KeywordDraft(parentID: nil, name: "Travel")
        _ = try #require(service.applyDescriptive(try DescriptivePatch(addKeywords: [travel.id]), createKeywords: [travel],
                                                  on: [targets[0]], scope: .selection).ticket)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        let template = MetadataTemplate(id: MetadataTemplateID(), name: "Trip", version: 1,
                                        body: try MetadataTemplateBody(fields: [.copyright: "© 2026 Example"], keywords: [travel.id]),
                                        bodyHash: FakeDigester.digest(Data("trip".utf8)))
        // The panel's view of the keywords before the delete (a stale tree), so the stale patch reaches the controller.
        let staleTree = KeywordTree(entries: try await descriptive.keywordList())
        _ = try #require(service.changeKeyword(.delete(travel.id)).ticket)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && descriptive.keyword(travel.id)?.isDeleted == true })
        let stale = MetadataPanelModel.apply(template, liveIn: staleTree)
        #expect(stale.droppedKeywords == 0, "the stale tree still lists Travel")
        let commands = store.batchCommandCount
        let stalePatch = try #require(stale.patch)
        _ = try #require(service.applyDescriptive(stalePatch, on: targets, scope: .selection, step: stale.step, template: template.id).ticket)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && service.batchNotice != nil })
        #expect(service.failure == nil, "a refusal, not a save failure")
        #expect(service.batchNotice == "A keyword of this change was deleted. Nothing was changed.")
        #expect(store.batchCommandCount == commands, "no command was sent")
        #expect(targets.allSatisfy { descriptive.set($0)?.fields[.copyright] == nil })
        // The panel, with the live tree, leaves the deleted keyword out and applies the rest.
        let live = MetadataPanelModel.apply(template, liveIn: KeywordTree(entries: try await descriptive.keywordList()))
        #expect(live.droppedKeywords == 1 && live.patch?.addKeywords == [] && live.patch?.set == [.copyright: "© 2026 Example"])
        let livePatch = try #require(live.patch)
        _ = try #require(service.applyDescriptive(livePatch, on: targets, scope: .selection, step: live.step, template: template.id).ticket)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        #expect(service.failure == nil && targets.allSatisfy { descriptive.set($0)?.fields == [.copyright: "© 2026 Example"] })
        // Later edits are accepted.
        _ = try #require(service.setMetadata(.rating(try Rating(2)), on: [targets[1]], scope: .selection).ticket)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && service.failure == nil })
    }

    @MainActor
    static func caught(_ body: @MainActor () async throws -> Void) async -> PhotoError? {
        do {
            try await body()
            return nil
        } catch {
            return error as? PhotoError
        }
    }
}
