import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// A History-panel click (S20b; S20 brief section 3.1, ADR-051 item 2): **one writer
/// transaction** that moves a variant's head by k consecutive undo steps or k consecutive redo
/// steps, exactly as k presses of ⌘Z or ⇧⌘Z would:
///
/// 1. `CommandLedger.replay` on the move's own command ID: the same ID and intent returns the
///    recorded outcome (nothing is written twice); the same ID with another intent is
///    `invalidInput`.
/// 2. The head and generation must equal the move's `from` and expected generation, otherwise
///    `staleGeneration` and nothing is written.
/// 3. Per step, in order: the S05 validation (``HeadMoveTransaction/validate``: undo goes to
///    `parent(from)`, redo to the top of `redo_entries` whose parent is `from`), one
///    `edit.historyMove.step` command row with its own sequence, then the S05 application
///    (``HeadMoveTransaction/apply``): one `undo`/`redo` history event, the head advanced by
///    compare-and-advance, and the redo entry pushed or popped. Each step sees the previous
///    step's rows, so the stack and the generation move exactly as separate commands would.
/// 4. The move's `edit.historyMove` row last (the highest sequence of the move), with the
///    final head and generation (`expected + k`) as its result.
///
/// Why k command rows: `history_events` has `UNIQUE(variant_id, command_id)` and
/// `UNIQUE(variant_id, sequence)` (schema v1, frozen), so one command row cannot own k events
/// of one variant, and S20b adds no migration. The step rows exist only inside this
/// transaction: all of them commit with the move, or none does.
///
/// Invariants kept (verifier V35/V36/V102): event k's before = event k−1's after; head = the
/// last event's after; `generation = events − 1`; the redo stack stays contiguous with each
/// entry's source the undo that left it. No revision is created or rewritten, so a later edit
/// branches and clears the undone steps as after ⌘Z.
enum HistoryMoveTransaction {
    static func run(_ db: Database, _ move: HistoryMove) throws -> EditAcknowledgement {
        if let recorded = try CommandLedger.replay(db, id: move.commandID, kind: EditCommandKind.historyMove, intent: move.intent) {
            return try EditResults.acknowledgement(recorded, commandID: move.commandID, variantID: move.variantID)
        }
        try validateShape(move)
        let head = try VariantHeadQuery.head(db, variant: move.variantID)
        guard head.revision == move.from, head.generation == move.expectedGeneration else {
            throw PhotoError(
                .staleGeneration, retryability: .permanent, commandID: move.commandID,
                safeDiagnostic: "variant head moved (generation \(head.generation.rawValue), expected \(move.expectedGeneration.rawValue))"
            )
        }
        var generation = move.expectedGeneration
        for step in move.steps {
            let popPosition = try HeadMoveTransaction.validate(
                db, move.direction, variant: move.variantID, from: step.from, to: step.to, commandID: move.commandID
            )
            let recipeHash = try HeadMoveTransaction.targetRecipeHash(db, step.to, variant: move.variantID, commandID: move.commandID)
            let after = try generation.next()
            let sequence = try CommandLedger.insert(db, id: step.commandID, kind: EditCommandKind.historyMoveStep, intent: step.intent) { sequence in
                try CanonicalJSON.encode(EditCommandResult(
                    revisionID: step.to, generation: after.rawValue, sequence: sequence.rawValue, recipeHash: recipeHash, osRawIdentity: nil
                ))
            }
            let advanced = try HeadMoveTransaction.apply(
                db, move.direction, variant: move.variantID, from: step.from, to: step.to, expected: generation,
                event: step.historyEventID, commandID: step.commandID, sequence: sequence, label: step.label, popPosition: popPosition
            )
            guard advanced == after else {
                throw PhotoError(.integrityFailure, commandID: move.commandID, safeDiagnostic: "head advanced to an unexpected generation")
            }
            generation = advanced
        }
        let recipeHash = try HeadMoveTransaction.targetRecipeHash(db, move.to, variant: move.variantID, commandID: move.commandID)
        let final = generation
        let sequence = try CommandLedger.insert(db, id: move.commandID, kind: EditCommandKind.historyMove, intent: move.intent) { sequence in
            try CanonicalJSON.encode(EditCommandResult(
                revisionID: move.to, generation: final.rawValue, sequence: sequence.rawValue, recipeHash: recipeHash, osRawIdentity: nil
            ))
        }
        return EditAcknowledgement(
            commandID: move.commandID, variantID: move.variantID, revisionID: move.to, sequence: sequence, generation: final,
            recipeHash: recipeHash, replayed: false
        )
    }

    /// 1…``HistoryPanelLimits/maximumMoveSteps`` steps forming one contiguous path from the
    /// move's `from` to its `to`, with distinct command and event IDs (none the move's own).
    static func validateShape(_ move: HistoryMove) throws {
        let steps = move.steps
        guard !steps.isEmpty, steps.count <= HistoryPanelLimits.maximumMoveSteps else {
            throw PhotoError(.invalidInput, commandID: move.commandID,
                             safeDiagnostic: "a history move has 1…\(HistoryPanelLimits.maximumMoveSteps) steps, not \(steps.count)")
        }
        var previous = move.from
        for step in steps {
            guard step.from == previous, step.to != step.from, !step.intent.isEmpty, !step.label.isEmpty else {
                throw PhotoError(.invalidInput, commandID: move.commandID, safeDiagnostic: "history move steps are not one contiguous path")
            }
            previous = step.to
        }
        let commands = Set(steps.map(\.commandID))
        guard previous == move.to, commands.count == steps.count, !commands.contains(move.commandID),
              Set(steps.map(\.historyEventID)).count == steps.count
        else {
            throw PhotoError(.invalidInput, commandID: move.commandID, safeDiagnostic: "history move steps do not end at the target or reuse an ID")
        }
    }
}
