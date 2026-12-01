import Foundation
import PhotoContracts
import PhotoDomain

/// S20b: the in-memory store's History-panel semantics (S20 brief section 3), for the facade and
/// panel-model tests: pages of the head's path with the undone steps, the plan of a click, a
/// history move as one all-or-nothing command of k undo or redo steps, and snapshot rename and
/// update. The real store is tested in PhotoCatalogTests (S20bHistoryStoreTests).
extension FakeEditStore: HistoryStore {
    private func row(_ id: RevisionID, state: HistoryRowState) throws -> HistoryRow {
        guard let revision = revisions[id] else { throw PhotoError(.integrityFailure, safeDiagnostic: "missing revision") }
        return HistoryRow(
            revisionID: id, parentRevisionID: revision.parent, sequence: try CommandSequence(revision.sequence), actionName: revision.action,
            label: revision.label, state: state, recipeHash: revision.hash, metadata: revision.metadata,
            recipe: revision.recipe.count <= HistoryPanelLimits.maximumRowRecipeBytes ? revision.recipe : nil
        )
    }

    func historyPage(for variantID: VariantID, from cursor: HistoryCursor?, limit: Int) async throws -> HistoryPage {
        try withLock {
            guard let variant = variants[variantID] else { throw PhotoError(.invalidInput, safeDiagnostic: "no variant") }
            let bounded = min(max(limit, 1), HistoryPanelLimits.maximumPageSize)
            guard revisionVariant[cursor?.revisionID ?? variant.head] == variantID else {
                throw PhotoError(.invalidInput, safeDiagnostic: "cursor of another variant")
            }
            var path: [HistoryRow] = []
            var next: HistoryCursor?
            var current: RevisionID? = cursor?.revisionID ?? variant.head
            var depth = cursor?.depth ?? 0
            while let id = current {
                if path.count == bounded {
                    next = HistoryCursor(revisionID: id, depth: depth)
                    break
                }
                path.append(try row(id, state: depth == 0 ? .current : .past(undoSteps: depth)))
                current = revisions[id]?.parent
                depth += 1
            }
            var undone: [HistoryRow] = []
            var hidden = 0
            if cursor == nil {
                // `redo` is bottom → top; the top is one redo step away. Newest (bottom) first.
                let listed = variant.redo.suffix(HistoryPanelLimits.maximumUndoneRows)
                hidden = variant.redo.count - listed.count
                for (offset, id) in listed.enumerated() {
                    undone.append(try row(id, state: .undone(redoSteps: listed.count - offset)))
                }
            }
            return HistoryPage(variantID: variantID, assetID: variant.assetID, head: variant.head,
                               generation: try VariantGeneration(variant.generation), undone: undone, hiddenUndoneCount: hidden, path: path,
                               next: next)
        }
    }

    func planHistoryMove(for variantID: VariantID, to target: RevisionID) async throws -> HistoryMovePlan {
        try withLock {
            guard let variant = variants[variantID], let revision = revisions[target], revisionVariant[target] == variantID else {
                throw PhotoError(.invalidInput, safeDiagnostic: "the clicked step is not a revision of this photo")
            }
            let record = RevisionRecord(revisionID: target, variantID: variantID, parentRevisionID: revision.parent,
                                        sequence: try CommandSequence(revision.sequence), recipe: revision.recipe, recipeHash: revision.hash,
                                        metadata: revision.metadata)
            let generation = try VariantGeneration(variant.generation)
            func plan(_ direction: HeadMove.Direction?, _ steps: [HistoryMovePlan.Step]) -> HistoryMovePlan {
                HistoryMovePlan(variantID: variantID, assetID: variant.assetID, head: variant.head, generation: generation,
                                direction: direction, steps: steps, target: record)
            }
            if target == variant.head { return plan(nil, []) }
            if let position = variant.redo.firstIndex(of: target) {
                var from = variant.head
                var steps: [HistoryMovePlan.Step] = []
                for id in variant.redo[position...].reversed() {
                    steps.append(HistoryMovePlan.Step(from: from, to: id, label: revisions[id]?.label ?? "Edit"))
                    from = id
                }
                return plan(.redo, steps)
            }
            var steps: [HistoryMovePlan.Step] = []
            var current = variant.head
            while current != target {
                guard let parent = revisions[current]?.parent else {
                    throw PhotoError(.invalidInput, safeDiagnostic: "the clicked step is no longer on this photo's history path")
                }
                steps.append(HistoryMovePlan.Step(from: current, to: parent, label: revisions[current]?.label ?? "Edit"))
                current = parent
            }
            return plan(.undo, steps)
        }
    }

    func moveHistory(_ move: HistoryMove) async throws -> EditAcknowledgement {
        await passGate()
        return try withLock {
            attempts.append(move.commandID)
            if let recorded = commands[move.commandID] {
                guard recorded.intent == move.intent else { throw PhotoError(.invalidInput, safeDiagnostic: "reused ID") }
                let ack = recorded.ack
                return EditAcknowledgement(commandID: ack.commandID, variantID: ack.variantID, revisionID: ack.revisionID, sequence: ack.sequence,
                                           generation: ack.generation, recipeHash: ack.recipeHash, replayed: true)
            }
            if let failure = injectedFailure() { throw failure }
            guard var variant = variants[move.variantID], variant.head == move.from, variant.generation == move.expectedGeneration.rawValue else {
                throw PhotoError(.staleGeneration, retryability: .permanent, safeDiagnostic: "stale")
            }
            guard !move.steps.isEmpty, move.steps.last?.to == move.to else { throw PhotoError(.invalidInput, safeDiagnostic: "shape") }
            // Applied to a copy: all k steps, or none.
            for step in move.steps {
                guard step.from == variant.head else { throw PhotoError(.invalidInput, safeDiagnostic: "not contiguous") }
                switch move.direction {
                case .undo:
                    guard revisions[step.from]?.parent == step.to else { throw PhotoError(.invalidInput, safeDiagnostic: "not parent") }
                    variant.redo.append(step.from)
                case .redo:
                    guard variant.redo.last == step.to else { throw PhotoError(.invalidInput, safeDiagnostic: "not redo top") }
                    variant.redo.removeLast()
                }
                variant.head = step.to
                variant.generation += 1
            }
            // One sequence per step command, then the move's own (the highest).
            sequence += Int64(move.steps.count) + 1
            variants[move.variantID] = variant
            historyMoveStepCounts.append(move.steps.count)
            let ack = EditAcknowledgement(commandID: move.commandID, variantID: move.variantID, revisionID: move.to,
                                          sequence: try CommandSequence(sequence), generation: try VariantGeneration(variant.generation),
                                          recipeHash: revisions[move.to]!.hash, replayed: false)
            commands[move.commandID] = (move.intent, ack)
            return ack
        }
    }

    func renameSnapshot(_ rename: SnapshotRename) async throws -> SnapshotCommandOutcome {
        await passGate()
        return try withLock {
            attempts.append(rename.commandID)
            if let recorded = snapshotCommands[rename.commandID] {
                guard recorded.intent == rename.intent else { throw PhotoError(.invalidInput, safeDiagnostic: "reused ID") }
                return recorded.outcome
            }
            if let failure = injectedFailure() { throw failure }
            guard let name = SnapshotNames.normalized(rename.name), let existing = snapshotRecords[rename.snapshotID],
                  existing.variantID == rename.variantID
            else { throw PhotoError(.invalidInput, safeDiagnostic: "no such snapshot, or an invalid name") }
            sequence += 1
            let record = SnapshotRecord(snapshotID: existing.snapshotID, variantID: existing.variantID, revisionID: existing.revisionID, name: name,
                                        sequence: existing.sequence)
            snapshotRecords[rename.snapshotID] = record
            let outcome = SnapshotCommandOutcome(commandID: rename.commandID, kind: EditCommandKind.snapshotRename,
                                                 sequence: try CommandSequence(sequence), snapshotID: rename.snapshotID, snapshot: record)
            snapshotCommands[rename.commandID] = (rename.intent, outcome)
            return outcome
        }
    }

    func updateSnapshot(_ update: SnapshotUpdate) async throws -> SnapshotCommandOutcome {
        await passGate()
        return try withLock {
            attempts.append(update.commandID)
            if let recorded = snapshotCommands[update.commandID] {
                guard recorded.intent == update.intent else { throw PhotoError(.invalidInput, safeDiagnostic: "reused ID") }
                return recorded.outcome
            }
            if let failure = injectedFailure() { throw failure }
            guard let existing = snapshotRecords[update.snapshotID], existing.variantID == update.variantID,
                  revisionVariant[update.revisionID] == update.variantID, update.newSnapshotID != update.snapshotID
            else { throw PhotoError(.invalidInput, safeDiagnostic: "no such snapshot of this variant") }
            sequence += 1
            let record = SnapshotRecord(snapshotID: update.newSnapshotID, variantID: update.variantID, revisionID: update.revisionID,
                                        name: existing.name, sequence: try CommandSequence(sequence))
            snapshotRecords[update.snapshotID] = nil
            snapshotRecords[update.newSnapshotID] = record
            let outcome = SnapshotCommandOutcome(commandID: update.commandID, kind: EditCommandKind.snapshotUpdate, sequence: record.sequence,
                                                 snapshotID: update.newSnapshotID, snapshot: record)
            snapshotCommands[update.commandID] = (update.intent, outcome)
            return outcome
        }
    }

    /// Test access.
    func redoStack(_ variant: VariantID) -> [RevisionID] { withLock { variants[variant]?.redo ?? [] } }
    func snapshot(_ id: SnapshotID) -> SnapshotRecord? { withLock { snapshotRecords[id] } }
    var snapshotCount: Int { withLock { snapshotRecords.count } }
    func revisionCount(_ variant: VariantID) -> Int { withLock { revisionVariant.values.filter { $0 == variant }.count } }
    var moveStepCounts: [Int] { withLock { historyMoveStepCounts } }
}
