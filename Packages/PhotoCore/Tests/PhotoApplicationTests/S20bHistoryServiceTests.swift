import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoApplication

/// The main-actor path of the History and Snapshots panels (S20 brief section 3; ADR-051 item 2)
/// against the in-memory store: a click on a step as one command planned from the persisted
/// history, the prediction shown at once, ratings undone with the step, snapshot commands in
/// order with edits, and the panel model's rows, value column, paging and reloads. The real
/// store is S20bHistoryStoreTests.
@Suite("S20b history path: clicks as one command, snapshots, the panel model", .serialized)
struct S20bHistoryServiceTests {
    static let asset = S05EditServiceTests.asset

    @MainActor
    static func service(_ store: FakeEditStore, writable: Bool = true) -> DurableEditController {
        let service = DurableEditController(services: DurableEditController.Services(
            codec: FakeRecipeCodec(), digester: FakeDigester(), osRawIdentity: { "26A434" }
        ))
        service.catalogChanged(store: store, writable: writable, batchStore: store, historyStore: store)
        return service
    }

    /// A photo with `values.count` saved Exposure edits; returns the variant, its baseline and the edits' revisions.
    @MainActor
    static func photo(_ store: FakeEditStore, _ service: DurableEditController, edits values: [Int]) async throws -> (VariantID, RevisionID, [RevisionID]) {
        let variant = VariantID()
        let baseline = store.addVariant(variant, asset: asset, recipe: S05EditServiceTests.baselineBytes())
        #expect(await S05EditServiceTests.waitUntil { service.isReady })
        service.prepare(S05EditServiceTests.record(variant, head: baseline))
        var revisions: [RevisionID] = []
        for value in values {
            let ticket = try #require(service.submit(.setExposure(.clamping(hundredths: value)), to: variant, gesture: S05EditServiceTests.gesture()))
            revisions.append(try #require(ticket.newRevisionID))
        }
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        return (variant, baseline, revisions)
    }

    @MainActor
    final class Log {
        var shown: [Int] = []
        var events: [String] = []
        var beeps = 0

        func attach(_ service: DurableEditController) {
            service.onPredictedHeadChanged = { [self] _, recipe in shown.append(recipe.exposure.hundredths) }
            service.onNothingToChange = { [self] in beeps += 1 }
            service.onEvent = { [self] event in
                switch event {
                case .historyMoveQueued(_, _, let direction, _, _, _, let steps, _): events.append("move:\(direction):\(steps.count)")
                case .snapshotQueued(_, _, let kind, _, _, _): events.append("queued:\(kind)")
                case .snapshotAcknowledged(_, _, let kind, _, _, _): events.append("ack:\(kind)")
                case .nothingToChange(let kind, _): events.append("nothing:\(kind)")
                case .refused(let reason): events.append("refused:\(reason)")
                case .failed(_, let code, _): events.append("failed:\(code.rawValue)")
                default: break
                }
            }
        }
    }

    // MARK: History clicks

    @MainActor
    @Test("A click on an older step is one command: the step shows at once, Saved names it, later steps come back with ⇧⌘Z or a click, and a new edit clears them")
    func clickOlderStep() async throws {
        let store = FakeEditStore()
        let service = Self.service(store)
        let (variant, baseline, edits) = try await Self.photo(store, service, edits: [10, 20, 30, 40, 50])
        let log = Log()
        log.attach(service)
        let attemptsBefore = store.attempts.count
        store.closeGate()
        service.moveHistory(variant, to: edits[1])
        #expect(await S05EditServiceTests.waitUntil { log.shown == [20] }, "the clicked step's settings show before the acknowledgement")
        #expect(service.saveState == .saving(pending: 1, waitingForDisk: false))
        #expect(service.unsavedVariants() == [variant], "an unacknowledged history move blocks export of the photo")
        store.openGate()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        #expect(store.attempts.count == attemptsBefore + 1, "one command, however many steps")
        #expect(store.moveStepCounts == [3] && log.events == ["move:undo:3"])
        #expect(store.head(variant)?.0 == edits[1] && store.head(variant)?.1 == 5 + 3, "generation advances by k")
        #expect(store.redoStack(variant) == [edits[4], edits[3], edits[2]])
        guard case .saved(_, let revision) = service.saveState else {
            Issue.record("not saved: \(service.saveState)")
            return
        }
        #expect(revision == edits[1])
        #expect(await S05EditServiceTests.waitUntil { service.redoStep(for: variant) == HistoryMenuStep(enabled: true, title: "Redo Exposure") })
        #expect(service.undoStep(for: variant) == HistoryMenuStep(enabled: true, title: "Undo Exposure"))

        // ⇧⌘Z brings the next step back; a click on the furthest dimmed step brings the rest.
        service.redo(variant)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        #expect(store.head(variant)?.0 == edits[2])
        service.moveHistory(variant, to: edits[4])
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        #expect(store.head(variant)?.0 == edits[4] && store.redoStack(variant).isEmpty && store.moveStepCounts == [3, 2])
        #expect(log.shown == [20, 30, 50])

        // Back to the import, then a new edit: the branch clears the undone steps.
        service.moveHistory(variant, to: baseline)
        _ = service.submit(.setExposure(.clamping(hundredths: -70)), to: variant, gesture: S05EditServiceTests.gesture())
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        #expect(store.redoStack(variant).isEmpty, "the edit queued behind the click branched from the import")
        let state = try await store.historyState(for: variant)
        #expect(state.undo?.target == baseline && store.moveStepCounts == [3, 2, 5])
        #expect(store.revisionCount(variant) == 7, "abandoned revisions are kept")
        #expect(log.beeps == 0)
    }

    @MainActor
    @Test("A click queues behind the photo's pending edit and is planned from the persisted history; a click on the current step does nothing; an abandoned step is refused")
    func clickOrderingAndRefusals() async throws {
        let store = FakeEditStore()
        let service = Self.service(store)
        let (variant, baseline, edits) = try await Self.photo(store, service, edits: [10, 20])
        let log = Log()
        log.attach(service)
        store.closeGate()
        let pending = try #require(service.submit(.setExposure(.clamping(hundredths: 30)), to: variant, gesture: S05EditServiceTests.gesture()))
        service.moveHistory(variant, to: edits[0])
        #expect(service.pendingCount == 2)
        #expect(service.undoStep(for: variant).enabled && service.redoStep(for: variant).enabled, "decided once the click is planned")
        store.openGate()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        #expect(store.head(variant)?.0 == edits[0] && store.moveStepCounts == [2], "two steps: the new edit and the second edit")
        let pendingRevision = try #require(pending.newRevisionID)
        #expect(store.redoStack(variant) == [pendingRevision, edits[1]])

        // The current step: no command, no beep, the save state names the last acknowledged command.
        let saved = service.saveState
        let attempts = store.attempts.count
        service.moveHistory(variant, to: edits[0])
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && log.events.last == "nothing:edit.historyMove" })
        #expect(store.attempts.count == attempts && service.saveState == saved && log.beeps == 0)

        // A new edit abandons the undone steps; a click on one of them is refused with a beep.
        _ = service.submit(.setExposure(.clamping(hundredths: 44)), to: variant, gesture: S05EditServiceTests.gesture())
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        let revisionBefore = service.historyRevision
        service.moveHistory(variant, to: edits[1])
        #expect(await S05EditServiceTests.waitUntil { log.beeps == 1 && service.pendingCount == 0 })
        #expect(log.events.last == "failed:invalidInput" && service.failure == nil, "refused, not a save failure")
        #expect(service.historyRevision > revisionBefore, "the panel reads again")
        #expect(store.head(variant)?.1 == 2 + 1 + 2 + 1 && baseline != edits[0])
    }

    @MainActor
    @Test("Ratings set after the clicked step are undone with it and return with the redo click (ADR-051 item 2); predicted at once")
    func ratingsFollowTheStep() async throws {
        let store = FakeEditStore()
        let service = Self.service(store)
        let (variant, _, edits) = try await Self.photo(store, service, edits: [10])
        #expect(service.setMetadata(.rating(try Rating(3)), on: [variant], scope: .active).ticket != nil)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        let ratingStep = try #require(store.head(variant)?.0)
        #expect(store.metadata(variant)?.rating.stars == 3)
        store.closeGate()
        service.moveHistory(variant, to: edits[0])
        #expect(await S05EditServiceTests.waitUntil {
            service.displayedMetadata(variant, acknowledged: PhotoMetadata(rating: try! Rating(3))).rating.stars == 0
        }, "the badge shows the predicted rating while the move is saving")
        #expect(service.isMetadataPending(variant))
        store.openGate()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        #expect(store.metadata(variant)?.rating.stars == 0 && store.head(variant)?.0 == edits[0])
        service.moveHistory(variant, to: ratingStep)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        #expect(store.metadata(variant)?.rating.stars == 3 && store.head(variant)?.0 == ratingStep)
        #expect(service.displayedMetadata(variant, acknowledged: .unmarked).rating.stars == 3)
    }

    @MainActor
    @Test("A failed history move halts the queue; Retry commits it once with the same command ID; a read-only catalog refuses clicks and snapshot commands")
    func failureAndReadOnly() async throws {
        let store = FakeEditStore()
        let service = Self.service(store)
        let (variant, baseline, edits) = try await Self.photo(store, service, edits: [10, 20])
        store.failures = [(PhotoError(.diskFull, safeDiagnostic: "injected ENOSPC"), 1)]
        service.moveHistory(variant, to: baseline)
        #expect(await S05EditServiceTests.waitUntil { service.failure != nil })
        #expect(service.failure?.code == .diskFull && service.failure?.canRetry == true)
        #expect(store.head(variant)?.0 == edits[1], "nothing moved")
        #expect(service.historyBlockedReason(for: variant) != nil && service.createSnapshot(of: variant, named: "No") == nil)
        let failed = try #require(service.failure?.commandID)
        service.retryFailed()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && service.saveState.isSaved })
        #expect(store.head(variant)?.0 == baseline && store.attempts.filter { $0 == failed }.count == 2 && store.moveStepCounts == [2])

        let readOnly = Self.service(store, writable: false)
        let log = Log()
        log.attach(readOnly)
        readOnly.moveHistory(variant, to: edits[1])
        #expect(log.beeps == 1 && readOnly.pendingCount == 0 && log.events == ["refused:notWritable"])
        #expect(readOnly.historyBlockedReason(for: variant) == "This catalog is open read-only: history steps and snapshots cannot be changed")
        #expect(readOnly.createSnapshot(of: variant, named: "Warm") == nil && readOnly.applySnapshot(SnapshotID(), to: variant) == nil)
        #expect(!readOnly.renameSnapshot(SnapshotID(), of: variant, to: "x") && readOnly.updateSnapshot(SnapshotID(), of: variant) == nil
                && !readOnly.deleteSnapshot(SnapshotID(), of: variant))
        // The panel still reads a read-only catalog's history.
        let page = try await readOnly.historyPage(for: variant)
        #expect(page.path.count == 1 && page.undone.count == 2)
    }

    // MARK: Snapshots

    @MainActor
    @Test("Snapshots: create pins the predicted head behind a pending edit, rename and update keep the order of commands, apply is a new step that keeps the rating, delete keeps every revision")
    func snapshotCommands() async throws {
        let store = FakeEditStore()
        let service = Self.service(store)
        let (variant, _, edits) = try await Self.photo(store, service, edits: [10])
        let log = Log()
        log.attach(service)

        // ⌘N right after a gesture: the snapshot pins the edit that is still saving.
        store.closeGate()
        let pending = try #require(service.submit(.setExposure(.clamping(hundredths: 55)), to: variant, gesture: S05EditServiceTests.gesture()))
        let warm = try #require(service.createSnapshot(of: variant, named: "  Warm "))
        #expect(service.pendingCount == 2)
        #expect(service.undoStep(for: variant) == HistoryMenuStep(enabled: true, title: "Undo Exposure"), "a pending snapshot never changes ⌘Z")
        store.openGate()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        #expect(store.snapshot(warm)?.revisionID == pending.newRevisionID && store.snapshot(warm)?.name == "Warm")
        guard case .savedSnapshot(let sequence, let saved) = service.saveState else {
            Issue.record("not a snapshot Saved value: \(service.saveState)")
            return
        }
        #expect(saved == warm && service.saveState.accessibilityValue == "saved seq=\(sequence.rawValue) snapshot=\(warm)")
        #expect(service.saveState.text == "Saved" && service.saveState.isSaved)
        #expect(store.head(variant)?.0 == pending.newRevisionID && store.head(variant)?.1 == 2, "no head move")
        #expect(service.unsavedVariants().isEmpty)

        // A snapshot of a History step (the context menu), and names in panel order.
        let cool = try #require(service.createSnapshot(of: variant, named: "Cool 10", pinning: edits[0]))
        let two = try #require(service.createSnapshot(of: variant, named: "cool 2"))
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        #expect(store.snapshot(cool)?.revisionID == edits[0])
        #expect(try await service.snapshots(for: variant).map(\.name) == ["cool 2", "Cool 10", "Warm"], "natural order, case-insensitive")

        // Rename, then update with current settings after another edit.
        let revisionBefore = service.snapshotsRevision
        #expect(service.renameSnapshot(cool, of: variant, to: "Cold"))
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        #expect(store.snapshot(cool)?.name == "Cold" && store.snapshot(cool)?.revisionID == edits[0])
        #expect(service.snapshotsRevision > revisionBefore, "the panel reads again after the acknowledgement")
        let newer = try #require(service.submit(.setExposure(.clamping(hundredths: -30)), to: variant, gesture: S05EditServiceTests.gesture()))
        let replaced = try #require(service.updateSnapshot(warm, of: variant))
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        #expect(store.snapshot(warm) == nil && store.snapshot(replaced)?.name == "Warm" && store.snapshot(replaced)?.revisionID == newer.newRevisionID)
        let replacedSequence = try #require(store.snapshot(replaced)?.sequence)
        #expect(service.saveState == .savedSnapshot(sequence: replacedSequence, snapshot: replaced))

        // Apply "Cold" on a rated photo: a new revision with the snapshot's recipe; the rating stays.
        #expect(service.setMetadata(.rating(try Rating(4)), on: [variant], scope: .active).ticket != nil)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        let before = try #require(store.head(variant))
        let ticket = try #require(service.applySnapshot(cool, to: variant))
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        let applied = try #require(store.head(variant))
        #expect(applied.0 == ticket.newRevisionID && applied.1 == before.1 + 1)
        #expect(store.recipe(applied.0) == store.recipe(edits[0]), "the snapshot's recipe bytes")
        #expect(store.metadata(variant)?.rating.stars == 4, "apply keeps the current flag, rating and label")
        #expect(log.shown.last == 10, "the snapshot's settings show at once")
        #expect(await S05EditServiceTests.waitUntil { service.undoStep(for: variant) == HistoryMenuStep(enabled: true, title: "Undo Apply Snapshot Cold") })
        service.undo(variant)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        #expect(store.head(variant)?.0 == before.0, "⌘Z returns to the head before the apply")

        // Delete removes the snapshot only.
        let revisions = store.revisionCount(variant)
        #expect(service.deleteSnapshot(cool, of: variant))
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        #expect(store.snapshot(cool) == nil && store.snapshotCount == 2 && store.revisionCount(variant) == revisions)
        #expect(service.saveState.accessibilityValue.hasSuffix("snapshot=\(cool)"), "\(service.saveState.accessibilityValue)")

        // Invalid names are refused before anything is queued.
        #expect(service.createSnapshot(of: variant, named: "   ") == nil && !service.renameSnapshot(two, of: variant, to: String(repeating: "x", count: 257)))
        #expect(service.pendingCount == 0 && log.events.suffix(2) == ["refused:invalidSnapshotName", "refused:invalidSnapshotName"])
        // A snapshot that no longer exists: the apply is refused with a beep, never a save failure.
        _ = service.applySnapshot(cool, to: variant)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && log.beeps == 1 })
        #expect(service.failure == nil)
        #expect(log.events.filter { $0.hasPrefix("ack:") } == ["ack:snapshot.create", "ack:snapshot.create", "ack:snapshot.create", "ack:snapshot.rename",
                                                                 "ack:snapshot.update", "ack:snapshot.delete"])
    }

    @MainActor
    @Test("A failed snapshot command halts the queue and raises the banner; Retry saves it once")
    func snapshotFailure() async throws {
        let store = FakeEditStore()
        let service = Self.service(store)
        let (variant, _, _) = try await Self.photo(store, service, edits: [10])
        store.failures = [(PhotoError(.diskFull, safeDiagnostic: "injected ENOSPC"), 1)]
        let snapshot = try #require(service.createSnapshot(of: variant, named: "Warm"))
        #expect(await S05EditServiceTests.waitUntil { service.failure != nil })
        #expect(service.failure?.message == "Couldn't save the snapshot change: the disk is full. Free some space, then choose Retry.")
        #expect(store.snapshot(snapshot) == nil && service.saveState == .failed(code: .diskFull, pending: 1))
        service.retryFailed()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && service.saveState.isSaved })
        #expect(store.snapshot(snapshot)?.name == "Warm" && store.snapshotCount == 1)
    }

    // MARK: The panel model

    @MainActor
    @Test("The panel model lists undone steps, the head and its path with kinds and values, and reads again after every acknowledged command")
    func panelModel() async throws {
        let store = FakeEditStore()
        let service = Self.service(store)
        let (variant, baseline, edits) = try await Self.photo(store, service, edits: [37, -150])
        let panel = HistoryPanelModel(edits: service)
        #expect(panel.accessibilityValue == "variant=none" && panel.rows.isEmpty)
        panel.setActive(variant)
        #expect(await S05EditServiceTests.waitUntil { panel.loadCount == 1 })
        #expect(panel.rows.map(\.revisionID) == [edits[1], edits[0], baseline])
        #expect(panel.rows.map(\.label) == ["Exposure", "Exposure", "Import"] && panel.rows.map(\.valueText) == ["-1.50", "+0.37", ""])
        #expect(panel.rows.map(\.kind) == [.edit, .edit, .importBaseline])
        #expect(panel.rows.map(\.state) == [.current, .past(undoSteps: 1), .past(undoSteps: 2)])
        #expect(panel.rows[0].accessibilityLabel == "Exposure -1.50, edit step, current step")
        #expect(panel.rows[1].accessibilityLabel == "Exposure +0.37, edit step" && panel.rows[2].accessibilityLabel == "Import, import step")
        #expect(panel.rows[1].accessibilityValue == "rev=\(edits[0]) state=past kind=edit steps=1")
        #expect(panel.accessibilityValue == "variant=\(variant) gen=2 head=\(edits[1]) rows=3 undone=0 hidden=0 more=false loading=false")
        #expect(panel.lastLoadSeconds != nil && !panel.hasMore && panel.loadError == nil)

        // A rating and a click: the panel reloads by itself with the undone rows dimmed above the head.
        #expect(service.setMetadata(.rating(try Rating(5)), on: [variant], scope: .active).ticket != nil)
        #expect(await S05EditServiceTests.waitUntil { panel.rows.count == 4 })
        #expect(panel.rows[0].kind == .metadata && panel.rows[0].valueText.isEmpty && panel.rows[0].isCurrent)
        service.moveHistory(variant, to: edits[0])
        #expect(await S05EditServiceTests.waitUntil { panel.rows.first?.isUndone == true && panel.generation == 5 })
        #expect(panel.rows.map(\.state) == [.undone(redoSteps: 2), .undone(redoSteps: 1), .current, .past(undoSteps: 1)])
        #expect(panel.rows[0].accessibilityLabel.hasSuffix("metadata step, undone step"), "\(panel.rows[0].accessibilityLabel)")
        #expect(panel.rows[1].accessibilityValue == "rev=\(edits[1]) state=undone kind=edit steps=1")
        #expect(panel.rows[0].actionHint.contains("⇧⌘Z 2 times") && panel.rows[3].actionHint.contains("⌘Z once"))
        #expect(panel.accessibilityValue.contains("gen=5") && panel.accessibilityValue.contains("undone=2"))

        // A new edit: the undone rows leave the panel.
        _ = service.submit(.setExposure(.clamping(hundredths: 80)), to: variant, gesture: S05EditServiceTests.gesture())
        #expect(await S05EditServiceTests.waitUntil { panel.rows.count == 3 && panel.rows.allSatisfy { !$0.isUndone } })
        #expect(panel.rows.map(\.valueText) == ["+0.80", "+0.37", ""])

        // Snapshots: panel order, reloaded after each acknowledged command.
        _ = service.createSnapshot(of: variant, named: "Look 10")
        _ = service.createSnapshot(of: variant, named: "look 2")
        #expect(await S05EditServiceTests.waitUntil { panel.snapshots.map(\.name) == ["look 2", "Look 10"] })
        #expect(panel.snapshotsAccessibilityValue == "variant=\(variant) count=2")
        let firstSnapshot = try #require(panel.snapshots.first)
        #expect(service.deleteSnapshot(firstSnapshot.snapshotID, of: variant))
        #expect(await S05EditServiceTests.waitUntil { panel.snapshots.map(\.name) == ["Look 10"] })

        // Another photo, then none.
        let other = VariantID()
        _ = store.addVariant(other, asset: Self.asset, recipe: S05EditServiceTests.baselineBytes())
        panel.setActive(other)
        #expect(await S05EditServiceTests.waitUntil { panel.rows.count == 1 && panel.snapshots.isEmpty })
        #expect(panel.rows[0].kind == .importBaseline && panel.rows[0].isCurrent)
        panel.setActive(nil)
        #expect(panel.rows.isEmpty && panel.accessibilityValue == "variant=none" && panel.snapshotsAccessibilityValue == "variant=none")
    }

    @MainActor
    @Test("A Recovered step is its own kind; the panel pages a 450-step history 200 rows at a time and starts again when the head moves")
    func recoveredRowAndPaging() async throws {
        let store = FakeEditStore()
        let variant = VariantID()
        let baseline = store.addVariant(variant, asset: Self.asset, recipe: S05EditServiceTests.baselineBytes())
        // 449 edits and a recovered step, committed straight to the store (a synthetic history).
        var head = baseline
        for index in 0..<450 {
            let bytes = try RecipeEncoder.encode(DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: Self.asset), exposure: .clamping(hundredths: index % 300 + 1)))
            let new = RevisionID()
            _ = try await store.commitRevision(RevisionCommit(
                commandID: CommandID(), kind: index == 449 ? EditCommandKind.recover : EditCommandKind.exposure, intent: Data("i\(index)".utf8),
                variantID: variant, baseRevisionID: head, expectedGeneration: try VariantGeneration(Int64(index)), newRevisionID: new,
                historyEventID: HistoryEventID(), action: index == 449 ? .recover : .edit,
                label: index == 449 ? HistoryLabels.recovered("Exposure") : "Exposure", recipe: bytes, recipeHash: FakeDigester.digest(bytes)
            ))
            head = new
        }
        let service = Self.service(store)
        #expect(await S05EditServiceTests.waitUntil { service.isReady })
        let panel = HistoryPanelModel(edits: service)
        panel.setActive(variant)
        #expect(await S05EditServiceTests.waitUntil { panel.loadCount == 1 })
        #expect(panel.rows.count == 200 && panel.hasMore)
        #expect(panel.rows[0].kind == .recovered && panel.rows[0].label == "Recovered Exposure (not saved before quit)")
        #expect(panel.rows[0].valueText == "+1.50" && panel.rows[0].accessibilityLabel == "Recovered Exposure (not saved before quit) +1.50, recovered step, current step")
        #expect(panel.rows[0].accessibilityValue.contains("kind=recovered"))
        panel.loadMore()
        #expect(await S05EditServiceTests.waitUntil { panel.rows.count == 400 })
        #expect(panel.hasMore && panel.rows[399].state == .past(undoSteps: 399))
        panel.loadMore()
        #expect(await S05EditServiceTests.waitUntil { panel.rows.count == 451 })
        #expect(!panel.hasMore && panel.rows.last?.revisionID == baseline && panel.rows.last?.state == .past(undoSteps: 450))
        panel.loadMore()
        #expect(panel.rows.count == 451, "nothing more to load")
        #expect(Set(panel.rows.map(\.id)).count == 451, "row identities are unique")

        // ⌘Z removes the Recovered step: the panel starts again from the new head.
        service.prepare(S05aBatchServiceTests.record(store, variant))
        service.undo(variant)
        #expect(await S05EditServiceTests.waitUntil { panel.rows.first?.isUndone == true })
        #expect(panel.rows.count == 201 && panel.rows[0].kind == .recovered && panel.rows[1].isCurrent && panel.hasMore)
    }
}
