import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// S20b store tests on real catalogs created by the production factory (S20 brief section 7.1):
/// a History-panel click as one command of k undo or redo steps (generation + k, the redo stack,
/// the branch after a move, idempotent replay, all-or-nothing), the panel's pages and the plan of
/// a click, a 500-step history within the proposed budget (B4; a synthetic history, labeled so),
/// and snapshot rename, update and delete. Every test ends with the independent verifier
/// (V01–V73 with V102, V102b and V103).
@Suite("S20b history store: k-step moves, panel pages, a 500-step history, snapshot rename/update/delete", .serialized)
struct S20bHistoryStoreTests {
    static let three = MetadataValue.rating(try! Rating(3))

    // MARK: B2: a click equals repeated ⌘Z / ⇧⌘Z

    @Test("A click on an older step is one command of k undo events: generation + k, the redo stack and the history equal k presses of ⌘Z; a click on a dimmed step equals k presses of ⇧⌘Z")
    func clickEqualsRepeatedUndoRedo() async throws {
        let c = try await S05.catalog("s20b-click", photos: 2)
        defer { c.workspace.remove() }
        // Five Exposure edits and a rating on both photos: photo 0 is clicked, photo 1 gets ⌘Z/⇧⌘Z.
        var edits: [[RevisionID]] = []
        for photo in 0..<2 { edits.append(try await S20b.edits(c, photo: photo, hundredths: [10, 20, 30, 40, 50])) }
        let rated = try await c.store.commitMetadataChunk(try await S05a.setChunk(c.store, Self.three, c.variants))
        let ratingSteps = rated.result.items.sorted { $0.itemIndex < $1.itemIndex }.map(\.afterRevision)
        let all = (0..<2).map { photo in [c.photos[photo].revisionID] + edits[photo] + [ratingSteps[photo]] }
        let clicked = c.variants[0]
        let pressed = c.variants[1]

        // Click step 2 (the second edit): rating, edit 5, edit 4 and edit 3 are undone as one command.
        let move = try await S20b.move(c.store, variant: clicked, to: edits[0][1])
        let ratingLabel = MetadataLabels.event(Self.three, count: 2)
        #expect(move.direction == .undo && move.steps.count == 4)
        #expect(move.steps.map(\.label) == [HistoryLabels.undo(ratingLabel), "Undo Exposure", "Undo Exposure", "Undo Exposure"])
        let before = try await S20b.counts(c.store)
        let acknowledged = try await c.store.moveHistory(move)
        #expect(!acknowledged.replayed && acknowledged.revisionID == edits[0][1] && acknowledged.commandID == move.commandID)
        #expect(acknowledged.generation.rawValue == 6 + 4, "generation advances by k")
        let after = try await S20b.counts(c.store)
        #expect(after == [before[0] + 5, before[1], before[2] + 4, before[3] + 4, before[4]],
                "k step commands and the move's own; k events; k redo entries; no revision: \(before) → \(after)")
        var state = try await c.store.historyState(for: clicked)
        #expect(state.head == edits[0][1] && state.generation.rawValue == 10)
        #expect(state.headMetadata.rating.stars == 0, "the rating set after the clicked step is undone with it (ADR-051 item 2)")
        #expect(state.redo == HistoryStep(target: edits[0][2], label: "Exposure") && state.undo?.target == edits[0][0])
        // The move's own row is last: the highest sequence of the move, the one acknowledged.
        let rows = try await c.store.pool.read { db in
            try Row.fetchAll(db, sql: "SELECT kind, sequence FROM commands ORDER BY sequence DESC LIMIT 5").map { row in
                ("\(row["kind"] as String)", row["sequence"] as Int64)
            }
        }
        #expect(rows.map(\.0) == [EditCommandKind.historyMove] + Array(repeating: EditCommandKind.historyMoveStep, count: 4))
        #expect(rows.map(\.1) == (0..<5).map { acknowledged.sequence.rawValue - Int64($0) }, "consecutive sequences: \(rows)")

        // The same on photo 1 by four presses of ⌘Z.
        for _ in 0..<4 { _ = try await S20b.press(c.store, .undo, variant: pressed) }
        var a = try await S20b.shape(c.store, clicked, revisions: all[0])
        var b = try await S20b.shape(c.store, pressed, revisions: all[1])
        #expect(a == b, "click: \(a)\n⌘Z×4: \(b)")
        #expect(a.head == 2 && a.redo == [6, 5, 4, 3] && a.generation == 10 && a.rating == 0)

        // Click the furthest dimmed step (the rating): four redo events as one command.
        let redo = try await S20b.move(c.store, variant: clicked, to: ratingSteps[0])
        #expect(redo.direction == .redo && redo.steps.count == 4)
        #expect(redo.steps.map(\.label) == ["Redo Exposure", "Redo Exposure", "Redo Exposure", HistoryLabels.redo(ratingLabel)])
        let redone = try await c.store.moveHistory(redo)
        #expect(redone.revisionID == ratingSteps[0] && redone.generation.rawValue == 14)
        for _ in 0..<4 { _ = try await S20b.press(c.store, .redo, variant: pressed) }
        a = try await S20b.shape(c.store, clicked, revisions: all[0])
        b = try await S20b.shape(c.store, pressed, revisions: all[1])
        #expect(a == b, "click: \(a)\n⇧⌘Z×4: \(b)")
        #expect(a.head == 6 && a.redo.isEmpty && a.rating == 3, "the rating is back with its step")

        // Two steps back, then one dimmed step forward (a partial redo keeps the rest of the stack).
        _ = try await c.store.moveHistory(try await S20b.move(c.store, variant: clicked, to: edits[0][3]))
        let partial = try await S20b.move(c.store, variant: clicked, to: edits[0][4])
        #expect(partial.direction == .redo && partial.steps.count == 1)
        _ = try await c.store.moveHistory(partial)
        for direction in [HeadMove.Direction.undo, .undo, .redo] { _ = try await S20b.press(c.store, direction, variant: pressed) }
        a = try await S20b.shape(c.store, clicked, revisions: all[0])
        b = try await S20b.shape(c.store, pressed, revisions: all[1])
        #expect(a == b && a.head == 5 && a.redo == [6] && a.generation == 17, "clicks: \(a)\n⌘Z, ⌘Z, ⇧⌘Z: \(b)")
        state = try await c.store.historyState(for: clicked)
        #expect(state.redo?.target == ratingSteps[0] && state.redo?.label == ratingLabel)
        try await S20b.expectVerified(c, "click = repeated undo/redo")
    }

    // MARK: Branch after a move

    @Test("A new edit after a click branches: the undone steps leave the redo stack and the panel, their revisions stay, and a click on an abandoned step is refused")
    func branchAfterMove() async throws {
        let c = try await S05.catalog("s20b-branch", photos: 1)
        defer { c.workspace.remove() }
        let variant = c.variants[0]
        let baseline = c.photos[0].revisionID
        let edits = try await S20b.edits(c, photo: 0, hundredths: [10, 20, 30])
        _ = try await c.store.moveHistory(try await S20b.move(c.store, variant: variant, to: edits[0]))
        var page = try await c.store.historyPage(for: variant, from: nil, limit: 200)
        #expect(page.undone.map(\.revisionID) == [edits[2], edits[1]] && page.path.map(\.revisionID) == [edits[0], baseline])
        let branch = try await S20b.edits(c, photo: 0, hundredths: [-40])
        page = try await c.store.historyPage(for: variant, from: nil, limit: 200)
        #expect(page.undone.isEmpty && page.hiddenUndoneCount == 0, "the new edit cleared the undone steps")
        #expect(page.path.map(\.revisionID) == [branch[0], edits[0], baseline])
        #expect(page.generation.rawValue == 3 + 2 + 1)
        #expect(try await S05.count(c.store, "revisions") == 5, "abandoned revisions are kept (no pruning)")
        #expect(try await S05.count(c.store, "redo_entries") == 0)
        let abandoned = await caughtPhotoErrorAsync { _ = try await c.store.planHistoryMove(for: variant, to: edits[2]) }
        #expect(abandoned?.code == .invalidInput, "an abandoned step is neither an ancestor nor on the redo stack")
        try await S20b.expectVerified(c, "branch after a move")
    }

    // MARK: Idempotency, stale heads and all-or-nothing

    @Test("A move is idempotent by its command ID, refuses a stale head, and commits all of its steps or none")
    func idempotencyAndFailures() async throws {
        let c = try await S05.catalog("s20b-failures", photos: 2)
        defer { c.workspace.remove() }
        let variant = c.variants[0]
        let baseline = c.photos[0].revisionID
        let edits = try await S20b.edits(c, photo: 0, hundredths: [10, 20, 30, 40])

        // The head itself: nothing to move. Another photo's revision: refused.
        let nothing = try await c.store.planHistoryMove(for: variant, to: edits[3])
        #expect(nothing.direction == nil && nothing.steps.isEmpty && nothing.head == edits[3])
        let foreign = await caughtPhotoErrorAsync { _ = try await c.store.planHistoryMove(for: variant, to: c.photos[1].revisionID) }
        #expect(foreign?.code == .invalidInput)

        // All or nothing: the third step is wrong (edit 2's parent is edit 1, not the baseline),
        // after two valid steps were written in the same transaction.
        let plan = try await c.store.planHistoryMove(for: variant, to: edits[1])
        let broken = HistoryMovePlan(
            variantID: plan.variantID, assetID: plan.assetID, head: plan.head, generation: plan.generation, direction: .undo,
            steps: plan.steps + [HistoryMovePlan.Step(from: edits[1], to: baseline, label: "Exposure")],
            target: try #require(try await c.store.revisionRecord(baseline))
        )
        var counts = try await S20b.counts(c.store)
        let rolledBack = await caughtPhotoErrorAsync { _ = try await c.store.moveHistory(try S20b.move(from: broken, direction: .undo)) }
        #expect(rolledBack?.code == .invalidInput, "\(String(describing: rolledBack))")
        #expect(try await S20b.counts(c.store) == counts, "no step row, event or redo entry of a failed move stays")
        var state = try await c.store.historyState(for: variant)
        #expect(state.head == edits[3] && state.generation.rawValue == 4 && state.redo == nil)

        // Shapes the transaction refuses before writing: no steps, a reused step ID, the move's own ID as a step.
        let valid = try await S20b.move(c.store, variant: variant, to: edits[1])
        func reshaped(_ steps: [HistoryMove.Step]) -> HistoryMove {
            HistoryMove(commandID: valid.commandID, direction: valid.direction, intent: valid.intent, variantID: variant, from: valid.from,
                        to: valid.to, expectedGeneration: valid.expectedGeneration, steps: steps)
        }
        func same(_ step: HistoryMove.Step, command: CommandID) -> HistoryMove.Step {
            HistoryMove.Step(commandID: command, historyEventID: step.historyEventID, intent: step.intent, from: step.from, to: step.to, label: step.label)
        }
        for (name, shape) in [
            ("no steps", reshaped([])),
            ("a reused step command", reshaped([valid.steps[0], same(valid.steps[1], command: valid.steps[0].commandID)])),
            ("the move's own ID as a step", reshaped([valid.steps[0], same(valid.steps[1], command: valid.commandID)])),
            ("steps that stop short of the target", reshaped([valid.steps[0]])),
        ] {
            let refused = await caughtPhotoErrorAsync { _ = try await c.store.moveHistory(shape) }
            #expect(refused?.code == .invalidInput, "\(name): \(String(describing: refused))")
        }
        #expect(try await S20b.counts(c.store) == counts)

        // Idempotent: the same ID and intent returns the recorded outcome and writes nothing.
        let first = try await c.store.moveHistory(valid)
        counts = try await S20b.counts(c.store)
        let again = try await c.store.moveHistory(valid)
        #expect(again.replayed && again.sequence == first.sequence && again.generation == first.generation && again.revisionID == first.revisionID)
        #expect(try await S20b.counts(c.store) == counts)
        // The same ID with another intent is refused.
        let otherIntent = HistoryMove(commandID: valid.commandID, direction: valid.direction, intent: Data(#"{"other":true}"#.utf8),
                                      variantID: variant, from: valid.from, to: valid.to, expectedGeneration: valid.expectedGeneration, steps: valid.steps)
        let reused = await caughtPhotoErrorAsync { _ = try await c.store.moveHistory(otherIntent) }
        #expect(reused?.code == .invalidInput)

        // Stale: planned at one head, then the head moves (a new edit) before the move commits.
        let stale = try await S20b.move(c.store, variant: variant, to: baseline)
        _ = try await S20b.edits(c, photo: 0, hundredths: [77])
        counts = try await S20b.counts(c.store)
        let staleError = await caughtPhotoErrorAsync { _ = try await c.store.moveHistory(stale) }
        #expect(staleError?.code == .staleGeneration)
        #expect(try await S20b.counts(c.store) == counts)
        state = try await c.store.historyState(for: variant)
        #expect(state.generation.rawValue == 4 + 2 + 1)
        try await S20b.expectVerified(c, "idempotency and failures")
    }

    // MARK: B1: the panel's pages

    @Test("The panel page lists the undone steps (newest first), the head and its path with labels, actions and distances; pages chain by cursor")
    func pages() async throws {
        let c = try await S05.catalog("s20b-pages", photos: 2)
        defer { c.workspace.remove() }
        let variant = c.variants[0]
        let baseline = c.photos[0].revisionID
        let edits = try await S20b.edits(c, photo: 0, hundredths: [10, 20, 30, 40, 50])
        let rated = try await c.store.commitMetadataChunk(try await S05a.setChunk(c.store, Self.three, [variant]))
        let rating = try #require(rated.result.items.first).afterRevision
        _ = try await c.store.moveHistory(try await S20b.move(c.store, variant: variant, to: edits[3]))

        let page = try await c.store.historyPage(for: variant, from: nil, limit: 200)
        #expect(page.variantID == variant && page.assetID == c.photos[0].assetID && page.head == edits[3] && page.generation.rawValue == 8)
        #expect(page.undone.map(\.revisionID) == [rating, edits[4]], "undone steps newest first; the last is the next ⇧⌘Z")
        #expect(page.undone.map(\.state) == [.undone(redoSteps: 2), .undone(redoSteps: 1)] && page.hiddenUndoneCount == 0)
        #expect(page.path.map(\.revisionID) == [edits[3], edits[2], edits[1], edits[0], baseline])
        #expect(page.path.map(\.state) == [.current, .past(undoSteps: 1), .past(undoSteps: 2), .past(undoSteps: 3), .past(undoSteps: 4)])
        #expect(page.next == nil, "the page ends at the import baseline")
        #expect((page.undone + page.path).map(\.actionName) == ["metadata", "edit", "edit", "edit", "edit", "edit", "import"])
        #expect((page.undone + page.path).map(\.label) == [MetadataLabels.event(Self.three, count: 1)] + Array(repeating: "Exposure", count: 5) + ["Import"])
        #expect(page.undone[0].metadata.rating.stars == 3 && page.path[0].metadata.rating.stars == 0)
        #expect(page.path.last?.parentRevisionID == nil && page.path[0].parentRevisionID == edits[2])
        // Small recipes come with the row (the value column): the head's bytes say +0.40 EV.
        let headRecipe = try #require(page.path[0].recipe)
        #expect(String(decoding: headRecipe, as: UTF8.self).contains(#""ev":0.4"#))
        // The undo and redo labels of the S05 state are those of the same rows (the creating
        // event is found through the revision's command, C20-19).
        let state = try await c.store.historyState(for: variant)
        #expect(page.path[0].recipeHash == state.headRecipeHash)
        #expect(state.undo?.label == "Exposure" && state.redo?.label == "Exposure")

        // Paging: two rows per page, chained by the cursor; the undone steps only on the first page.
        let first = try await c.store.historyPage(for: variant, from: nil, limit: 2)
        #expect(first.undone.count == 2 && first.path.map(\.revisionID) == [edits[3], edits[2]])
        #expect(first.next == HistoryCursor(revisionID: edits[1], depth: 2))
        let second = try await c.store.historyPage(for: variant, from: first.next, limit: 2)
        #expect(second.undone.isEmpty && second.path.map(\.revisionID) == [edits[1], edits[0]])
        #expect(second.path.map(\.state) == [.past(undoSteps: 2), .past(undoSteps: 3)] && second.head == page.head)
        #expect(second.next == HistoryCursor(revisionID: baseline, depth: 4))
        let third = try await c.store.historyPage(for: variant, from: second.next, limit: 2)
        #expect(third.path.map(\.revisionID) == [baseline] && third.path[0].state == .past(undoSteps: 4) && third.next == nil)
        // The limit is clamped to 1…500; a cursor of another photo is refused.
        #expect(try await c.store.historyPage(for: variant, from: nil, limit: 0).path.count == 1)
        #expect(try await c.store.historyPage(for: variant, from: nil, limit: 100_000).path.count == 5)
        let foreign = await caughtPhotoErrorAsync {
            _ = try await c.store.historyPage(for: variant, from: HistoryCursor(revisionID: c.photos[1].revisionID, depth: 1), limit: 2)
        }
        #expect(foreign?.code == .invalidInput)
        // An untouched photo: one row, the import.
        let untouched = try await c.store.historyPage(for: c.variants[1], from: nil, limit: 200)
        #expect(untouched.path.count == 1 && untouched.path[0].state == .current && untouched.path[0].actionName == "import"
                && untouched.undone.isEmpty && untouched.generation.rawValue == 0)
        try await S20b.expectVerified(c, "pages")
    }

    // MARK: B4: a 500-step history (synthetic, labeled so)

    @Test("B4 (synthetic 500-step history built through the catalog API): the first page within the proposed 50 ms p95, primary-key lookups only; a 500-step click and its 500-step redo are one transaction each")
    func fiveHundredSteps() async throws {
        let c = try await S05.catalog("s20b-500", photos: 1)
        defer { c.workspace.remove() }
        let variant = c.variants[0]
        let baseline = c.photos[0].revisionID
        let edits = try await S20b.edits(c, photo: 0, hundredths: (0..<500).map { $0 % 400 + 1 })
        #expect(edits.count == 500)

        // The plan of the page query: no scan of revisions or history_events.
        // The plan of the production page query: the only scan is of the recursive path itself.
        let details = try await c.store.pool.read { db in
            try Row.fetchAll(
                db, sql: "EXPLAIN QUERY PLAN " + HistoryQueries.pathPageSQL(metadata: true),
                arguments: [StoredValues.blob(edits[499]), StoredValues.blob(variant), StoredValues.blob(variant), Int64(200)]
            ).map { row in row["detail"] as String }
        }
        let plan = details.joined(separator: " | ")
        #expect(details.filter { $0.hasPrefix("SCAN") }.allSatisfy { $0 == "SCAN path" }, "no table scan: \(plan)")
        #expect(details.contains { $0.hasPrefix("SEARCH p USING") && $0.contains("revision_id=?") }, "the chain is walked by primary key: \(plan)")
        #expect(details.contains { $0.hasPrefix("SEARCH e USING") && $0.contains("command_id=?") },
                "the creating event is found by (variant, command): \(plan)")

        // First page (200 rows) read 40 times on the reader pool; measured, with the proposed budget.
        var seconds: [Double] = []
        var page = try await c.store.historyPage(for: variant, from: nil, limit: HistoryPanelLimits.pageSize)
        for _ in 0..<40 {
            let start = DispatchTime.now().uptimeNanoseconds
            page = try await c.store.historyPage(for: variant, from: nil, limit: HistoryPanelLimits.pageSize)
            seconds.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9)
        }
        seconds.sort()
        let p50 = seconds[seconds.count / 2]
        let p95 = seconds[Int(Double(seconds.count) * 0.95)]
        #expect(page.path.count == 200 && page.path[0].revisionID == edits[499] && page.next == HistoryCursor(revisionID: edits[299], depth: 200))
        S20b.writeEvidence("s20b-b4-history-page.json", [
            "label": "synthetic history: 500 Exposure edits committed through the PhotoCatalog API on one imported photo (not a real-use measurement)",
            "steps": 500, "pageRows": 200, "runs": seconds.count, "p50Ms": p50 * 1000, "p95Ms": p95 * 1000, "maxMs": (seconds.last ?? 0) * 1000,
            "proposedBudgetMsP95": 50, "queryPlan": plan,
        ])
        #expect(p95 <= 0.050, "first page p95 \(p95 * 1000) ms (p50 \(p50 * 1000) ms) against the proposed 50 ms")

        // All three pages chain to the baseline: 501 rows.
        var rows = page.path
        var cursor = page.next
        while let from = cursor {
            let next = try await c.store.historyPage(for: variant, from: from, limit: HistoryPanelLimits.pageSize)
            rows += next.path
            cursor = next.next
        }
        #expect(rows.count == 501 && rows.last?.revisionID == baseline && rows.last?.state == .past(undoSteps: 500))

        // A click on the import: 500 undo steps, one command, one transaction.
        let toBaseline = try await S20b.move(c.store, variant: variant, to: baseline)
        #expect(toBaseline.steps.count == 500)
        var start = DispatchTime.now().uptimeNanoseconds
        let undone = try await c.store.moveHistory(toBaseline)
        let undoSeconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
        #expect(undone.generation.rawValue == 1000 && undone.revisionID == baseline)
        page = try await c.store.historyPage(for: variant, from: nil, limit: HistoryPanelLimits.pageSize)
        #expect(page.undone.count == 500 && page.hiddenUndoneCount == 0 && page.path.map(\.revisionID) == [baseline])
        #expect(page.undone.first?.revisionID == edits[499] && page.undone.first?.state == .undone(redoSteps: 500)
                && page.undone.last?.revisionID == edits[0] && page.undone.last?.state == .undone(redoSteps: 1))
        // A click on the newest dimmed step: 500 redo steps.
        let back = try await S20b.move(c.store, variant: variant, to: edits[499])
        #expect(back.direction == .redo && back.steps.count == 500)
        start = DispatchTime.now().uptimeNanoseconds
        let redone = try await c.store.moveHistory(back)
        let redoSeconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
        #expect(redone.generation.rawValue == 1500 && redone.revisionID == edits[499])
        #expect(try await S05.count(c.store, "redo_entries") == 0)
        #expect(try await S05.count(c.store, "commands", where: "kind = 'edit.historyMove.step'") == 1000)
        S20b.writeEvidence("s20b-500-step-move.json", [
            "label": "synthetic history (see s20b-b4-history-page.json)", "steps": 500, "undoMoveMs": undoSeconds * 1000,
            "redoMoveMs": redoSeconds * 1000, "intentBytes": toBaseline.intent.count,
        ])
        try await S20b.expectVerified(c, "500 steps")
    }

    // MARK: B3: snapshots

    @Test("Snapshots: rename keeps the pin, update replaces it under the same name, delete removes only the row; each is idempotent and none moves the head or deletes a revision")
    func snapshotRenameUpdateDelete() async throws {
        let c = try await S05.catalog("s20b-snapshots", photos: 2)
        defer { c.workspace.remove() }
        let variant = c.variants[0]
        let edits = try await S20b.edits(c, photo: 0, hundredths: [40, -20])
        func intent(_ text: String) -> Data { Data(#"{"test":"\#(text)"}"#.utf8) }
        let warm = try await c.store.createSnapshot(SnapshotCreate(
            commandID: CommandID(), intent: intent("create warm"), snapshotID: SnapshotID(), variantID: variant, revisionID: edits[0],
            name: "  Warm  "
        ))
        #expect(warm.name == "Warm" && warm.revisionID == edits[0], "names are trimmed")
        let generation = try await c.store.historyState(for: variant).generation
        let revisionsBefore = try await S05.count(c.store, "revisions")
        let eventsBefore = try await S05.count(c.store, "history_events")

        // Rename: only the name changes.
        let rename = SnapshotRename(commandID: CommandID(), intent: intent("rename"), snapshotID: warm.snapshotID, variantID: variant, name: " Warmer ")
        let renamed = try await c.store.renameSnapshot(rename)
        #expect(renamed.kind == EditCommandKind.snapshotRename && renamed.snapshotID == warm.snapshotID)
        #expect(renamed.snapshot?.name == "Warmer" && renamed.snapshot?.revisionID == edits[0] && renamed.snapshot?.sequence == warm.sequence)
        #expect(renamed.sequence > warm.sequence, "the rename is its own command")
        var list = try await c.store.snapshots(for: variant)
        #expect(list == [SnapshotRecord(snapshotID: warm.snapshotID, variantID: variant, revisionID: edits[0], name: "Warmer", sequence: warm.sequence)])
        let renamedAgain = try await c.store.renameSnapshot(rename)
        #expect(renamedAgain == renamed, "the same ID and intent returns the recorded outcome")
        for name in ["", "   ", String(repeating: "x", count: 257)] {
            let refused = await caughtPhotoErrorAsync {
                _ = try await c.store.renameSnapshot(SnapshotRename(commandID: CommandID(), intent: intent("bad"), snapshotID: warm.snapshotID,
                                                                    variantID: variant, name: name))
            }
            #expect(refused?.code == .invalidInput, "name of \(name.count) characters")
        }
        let otherPhoto = await caughtPhotoErrorAsync {
            _ = try await c.store.renameSnapshot(SnapshotRename(commandID: CommandID(), intent: intent("other"), snapshotID: warm.snapshotID,
                                                                variantID: c.variants[1], name: "Mine"))
        }
        #expect(otherPhoto?.code == .invalidInput, "a snapshot belongs to its photo")
        // The pin itself stays immutable (the v3 trigger).
        var pinRefused = false
        do {
            let pinned = edits[1]
            let target = warm.snapshotID
            try await c.store.pool.write { db in
                try db.execute(sql: "UPDATE snapshots SET revision_id = ? WHERE snapshot_id = ?",
                               arguments: [StoredValues.blob(pinned), StoredValues.blob(target)])
            }
        } catch {
            pinRefused = true
        }
        #expect(pinRefused, "a snapshot's revision cannot be changed in place")
        #expect(try await c.store.snapshots(for: variant).first?.revisionID == edits[0])

        // Update with Current Settings: a new snapshot of the same name pins the head.
        let update = SnapshotUpdate(commandID: CommandID(), intent: intent("update"), snapshotID: warm.snapshotID, newSnapshotID: SnapshotID(),
                                    variantID: variant, revisionID: edits[1])
        let updated = try await c.store.updateSnapshot(update)
        #expect(updated.kind == EditCommandKind.snapshotUpdate && updated.snapshotID == update.newSnapshotID)
        #expect(updated.snapshot?.name == "Warmer" && updated.snapshot?.revisionID == edits[1] && updated.snapshot?.sequence == updated.sequence)
        list = try await c.store.snapshots(for: variant)
        #expect(list.map(\.snapshotID) == [update.newSnapshotID], "the replaced snapshot is gone")
        #expect(try await c.store.updateSnapshot(update) == updated, "idempotent")
        let goneUpdate = await caughtPhotoErrorAsync {
            _ = try await c.store.updateSnapshot(SnapshotUpdate(commandID: CommandID(), intent: intent("gone"), snapshotID: warm.snapshotID,
                                                                newSnapshotID: SnapshotID(), variantID: variant, revisionID: edits[1]))
        }
        #expect(goneUpdate?.code == .invalidInput)
        let sameID = await caughtPhotoErrorAsync {
            _ = try await c.store.updateSnapshot(SnapshotUpdate(commandID: CommandID(), intent: intent("same"), snapshotID: update.newSnapshotID,
                                                                newSnapshotID: update.newSnapshotID, variantID: variant, revisionID: edits[1]))
        }
        #expect(sameID?.code == .invalidInput)

        // Two snapshots may share a name; delete removes one row and no revision.
        let twin = try await c.store.createSnapshot(SnapshotCreate(
            commandID: CommandID(), intent: intent("twin"), snapshotID: SnapshotID(), variantID: variant, revisionID: edits[0], name: "Warmer"
        ))
        #expect(try await c.store.snapshots(for: variant).map(\.name) == ["Warmer", "Warmer"])
        _ = try await c.store.deleteSnapshot(SnapshotDelete(commandID: CommandID(), intent: intent("delete"), snapshotID: update.newSnapshotID))
        #expect(try await c.store.snapshots(for: variant).map(\.snapshotID) == [twin.snapshotID])
        #expect(try await S05.count(c.store, "revisions") == revisionsBefore, "no snapshot command creates or deletes a revision")
        #expect(try await S05.count(c.store, "history_events") == eventsBefore, "no history event")
        #expect(try await c.store.historyState(for: variant).generation == generation, "no head move")

        // Apply keeps the photo's rating (V46) and is one step that ⌘Z undoes.
        _ = try await c.store.commitMetadataChunk(try await S05a.setChunk(c.store, Self.three, [variant]))
        let head = try await c.store.historyState(for: variant)
        let applied = try await c.store.applySnapshot(SnapshotApply(
            commandID: CommandID(), intent: intent("apply"), snapshotID: twin.snapshotID, variantID: variant, baseRevisionID: head.head,
            expectedGeneration: head.generation, newRevisionID: RevisionID(), historyEventID: HistoryEventID()
        ))
        let after = try await c.store.historyState(for: variant)
        #expect(after.head == applied.revisionID && after.headMetadata.rating.stars == 3, "apply keeps the current rating")
        #expect(after.undo?.label == HistoryLabels.snapshotApply("Warmer") && after.undo?.target == head.head)
        let page = try await c.store.historyPage(for: variant, from: nil, limit: 10)
        #expect(page.path[0].actionName == "snapshot.apply" && page.path[0].label == "Apply Snapshot Warmer")
        let pinnedRecord = try await c.store.revisionRecord(edits[0])
        #expect(page.path[0].recipeHash == pinnedRecord?.recipeHash, "the snapshot's recipe bytes")
        try await S20b.expectVerified(c, "snapshots")
    }
}
