import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// Builders for the S20b store tests: Exposure edits on top of the persisted head, the history
/// move a click on a step makes (planned from the persisted history exactly as the main actor
/// plans it, with the app's intent shape so the verifier's V102 can match intent and rows), and
/// per-photo facts that are comparable between two photos.
enum S20b {
    struct MoveIntent: Encodable {
        struct Step: Encodable {
            let command: CommandID
            let event: HistoryEventID
            let from: RevisionID
            let to: RevisionID
        }

        let action = "historyMove"
        let direction: String
        let expectedGeneration: Int64
        let from: RevisionID
        let steps: [Step]
        let to: RevisionID
        let variant: VariantID
    }

    struct StepIntent: Encodable {
        let action: String
        let event: HistoryEventID
        let expectedGeneration: Int64
        let from: RevisionID
        let index: Int
        let parent: CommandID
        let to: RevisionID
        let variant: VariantID
    }

    /// Commits one Exposure edit per value on top of the photo's persisted head; returns the new revisions.
    static func edits(_ c: S05.Catalog, photo: Int, hundredths: [Int]) async throws -> [RevisionID] {
        let state = try await c.store.historyState(for: c.photos[photo].variantID)
        var base = state.head
        var generation = state.generation.rawValue
        var revisions: [RevisionID] = []
        revisions.reserveCapacity(hundredths.count)
        for value in hundredths {
            let acknowledged = try await c.store.commitRevision(try S05.edit(c, photo: photo, base: base, generation: generation, hundredths: value))
            base = acknowledged.revisionID
            generation = acknowledged.generation.rawValue
            revisions.append(base)
        }
        return revisions
    }

    /// The history move of a click on `target`.
    static func move(
        _ store: GRDBCatalogStore, variant: VariantID, to target: RevisionID, commandID: CommandID = CommandID()
    ) async throws -> HistoryMove {
        let plan = try await store.planHistoryMove(for: variant, to: target)
        let direction = try #require(plan.direction, "the target is the head: nothing to move")
        return try move(from: plan, direction: direction, commandID: commandID)
    }

    static func move(from plan: HistoryMovePlan, direction: HeadMove.Direction, commandID: CommandID = CommandID()) throws -> HistoryMove {
        var generation = plan.generation.rawValue
        var steps: [HistoryMove.Step] = []
        var path: [MoveIntent.Step] = []
        for (index, step) in plan.steps.enumerated() {
            let command = CommandID()
            let event = HistoryEventID()
            let intent = try CanonicalJSON.encode(StepIntent(
                action: direction.rawValue, event: event, expectedGeneration: generation, from: step.from, index: index, parent: commandID,
                to: step.to, variant: plan.variantID
            ))
            steps.append(HistoryMove.Step(
                commandID: command, historyEventID: event, intent: intent, from: step.from, to: step.to,
                label: direction == .undo ? HistoryLabels.undo(step.label) : HistoryLabels.redo(step.label)
            ))
            path.append(MoveIntent.Step(command: command, event: event, from: step.from, to: step.to))
            generation += 1
        }
        let intent = try CanonicalJSON.encode(MoveIntent(
            direction: direction.rawValue, expectedGeneration: plan.generation.rawValue, from: plan.head, steps: path,
            to: plan.target.revisionID, variant: plan.variantID
        ))
        return HistoryMove(
            commandID: commandID, direction: direction, intent: intent, variantID: plan.variantID, from: plan.head,
            to: plan.target.revisionID, expectedGeneration: plan.generation, steps: steps
        )
    }

    /// One ⌘Z (or ⇧⌘Z) as S05 commits it, labeled from the persisted history.
    static func press(_ store: GRDBCatalogStore, _ direction: HeadMove.Direction, variant: VariantID) async throws -> EditAcknowledgement {
        let state = try await store.historyState(for: variant)
        let step = try #require(direction == .undo ? state.undo : state.redo, "nothing to \(direction.rawValue)")
        return try await store.moveHead(HeadMove(
            commandID: CommandID(), direction: direction,
            intent: try CanonicalJSON.encode(S05.MoveIntent(direction: direction.rawValue, expectedGeneration: state.generation.rawValue,
                                                            from: state.head, to: step.target)),
            variantID: variant, from: state.head, to: step.target, expectedGeneration: state.generation, historyEventID: HistoryEventID(),
            label: direction == .undo ? HistoryLabels.undo(step.label) : HistoryLabels.redo(step.label)
        ))
    }

    /// What two photos with the same history must share: positions in `revisions` (the photo's
    /// own baseline, edits and rating step, in creation order) instead of IDs.
    struct Shape: Equatable, Sendable, CustomStringConvertible {
        let head: Int
        let generation: Int64
        /// The redo stack bottom → top.
        let redo: [Int]
        /// `action|label|before|after` of every event in sequence order.
        let events: [String]
        let rating: Int

        var description: String { "head \(head) gen \(generation) redo \(redo) rating \(rating) events \(events.count): \(events.suffix(6))" }
    }

    static func shape(_ store: GRDBCatalogStore, _ variant: VariantID, revisions: [RevisionID]) async throws -> Shape {
        let index: @Sendable (RevisionID?) -> Int = { revision in revision.flatMap { revisions.firstIndex(of: $0) } ?? -1 }
        let state = try await store.historyState(for: variant)
        return try await store.pool.read { db in
            let redo = try Row.fetchAll(
                db, sql: "SELECT target_revision FROM redo_entries WHERE variant_id = ? ORDER BY position", arguments: [StoredValues.blob(variant)]
            ).map { row -> Int in index(try StoredValues.entityID(row["target_revision"], column: "target_revision") as RevisionID) }
            let events = try Row.fetchAll(
                db, sql: "SELECT action, label, before_revision, after_revision FROM history_events WHERE variant_id = ? ORDER BY sequence",
                arguments: [StoredValues.blob(variant)]
            ).map { row -> String in
                let before: RevisionID? = try StoredValues.optionalEntityID(row["before_revision"], column: "before_revision")
                let after: RevisionID = try StoredValues.entityID(row["after_revision"], column: "after_revision")
                return "\(row["action"] as String)|\(row["label"] as String)|\(index(before))|\(index(after))"
            }
            return Shape(head: index(state.head), generation: state.generation.rawValue, redo: redo, events: events,
                         rating: state.headMetadata.rating.stars)
        }
    }

    /// `[commands, revisions, history_events, redo_entries, snapshots]` row counts.
    static func counts(_ store: GRDBCatalogStore) async throws -> [Int] {
        var result: [Int] = []
        for table in ["commands", "revisions", "history_events", "redo_entries", "snapshots"] {
            result.append(try await S05.count(store, table))
        }
        return result
    }

    static func expectVerified(_ c: S05.Catalog, _ label: String) async throws {
        try await c.store.close()
        let verification = try S05.verify(c.paths)
        #expect(verification.passed, "\(label): verifier \(verification.failed) \(verification.output.prefix(1500))")
    }

    /// Writes a JSON evidence file when `TR_S20B_EVIDENCE` names a folder (Scripts/test-unit.sh --s20b-evidence).
    static func writeEvidence(_ name: String, _ object: [String: Any]) {
        guard let folder = ProcessInfo.processInfo.environment["TR_S20B_EVIDENCE"], !folder.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .prettyPrinted])
        else { return }
        try? data.write(to: URL(fileURLWithPath: folder, isDirectory: true).appending(path: name, directoryHint: .notDirectory))
    }
}
