import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// History reads (S05): the head, its undo target `parent(head)` and the top of the redo stack,
/// each with the label of the step it would undo or redo (the label of the event that created
/// that revision: an edit, a recovery, a snapshot apply). S20b adds the History panel's pages
/// (the head's path and the undone steps) and the plan of a click on a step.
enum HistoryQueries {
    static func state(_ db: Database, variant: VariantID, metadata: Bool = true) throws -> VariantHistoryState {
        guard let row = try Row.fetchOne(
            db,
            sql: """
                SELECT v.head_revision, v.generation, v.asset_id, r.parent_revision, r.sequence, r.recipe, r.recipe_hash,
                       \(MetadataColumns.select("r", available: metadata))
                FROM variants v JOIN revisions r ON r.revision_id = v.head_revision AND r.variant_id = v.variant_id
                WHERE v.variant_id = ?
                """,
            arguments: [StoredValues.blob(variant)]
        ) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "no such variant")
        }
        let head: RevisionID = try StoredValues.entityID(row["head_revision"], column: "head_revision")
        var undo: HistoryStep?
        if let parent: RevisionID = try StoredValues.optionalEntityID(row["parent_revision"], column: "parent_revision") {
            undo = HistoryStep(target: parent, label: try creatingLabel(db, revision: head, variant: variant))
        }
        var redo: HistoryStep?
        if let top = try DatabaseValue.fetchOne(
            db, sql: "SELECT target_revision FROM redo_entries WHERE variant_id = ? ORDER BY position DESC LIMIT 1",
            arguments: [StoredValues.blob(variant)]
        ) {
            let target: RevisionID = try StoredValues.entityID(top, column: "target_revision")
            redo = HistoryStep(target: target, label: try creatingLabel(db, revision: target, variant: variant))
        }
        return VariantHistoryState(
            variantID: variant, assetID: try StoredValues.entityID(row["asset_id"], column: "asset_id"), head: head,
            generation: try VariantGeneration(try StoredValues.integer(row["generation"], column: "generation")),
            headSequence: try CommandSequence(try StoredValues.integer(row["sequence"], column: "sequence")),
            headRecipe: row["recipe"], headRecipeHash: try StoredValues.digest(row["recipe_hash"], column: "recipe_hash"),
            undo: undo, redo: redo, headMetadata: try MetadataColumns.decode(row)
        )
    }

    /// The label of the history event that created `revision` ("Exposure", "Recovered …",
    /// "Rating 3 Stars (batch of 50)"). The creating event is found through the revision's own
    /// command (`UNIQUE(variant_id, command_id)`, one indexed lookup; S20 brief C20-19) instead
    /// of a scan of the variant's events by `after_revision`.
    static func creatingLabel(_ db: Database, revision: RevisionID, variant: VariantID) throws -> String {
        try String.fetchOne(
            db,
            sql: """
                SELECT e.label FROM revisions r
                JOIN history_events e ON e.variant_id = r.variant_id AND e.command_id = r.command_id AND e.after_revision = r.revision_id
                WHERE r.revision_id = ? AND r.variant_id = ? AND e.action IN (\(creatingActions))
                """,
            arguments: [StoredValues.blob(revision), StoredValues.blob(variant)]
        ) ?? HistoryLabels.unknownStep
    }

    /// `history_events.action` values of events that create a revision (or the import baseline).
    static let creatingActions = "'import', 'edit', 'recover', 'snapshot.apply', 'metadata', 'variant.create'"  // S20c: a copy's first revision

    // MARK: History panel (S20b)

    /// The columns of one panel row; `r` is the revision, `e` its creating event (LEFT JOIN).
    private static func rowColumns(metadata: Bool) -> String {
        """
        r.revision_id, r.parent_revision, r.sequence, r.recipe_hash,
        CASE WHEN length(r.recipe) <= \(HistoryPanelLimits.maximumRowRecipeBytes) THEN r.recipe END AS small_recipe,
        \(MetadataColumns.select("r", available: metadata)), e.action AS event_action, e.label AS event_label
        """
    }

    private static let creatingEventJoin = """
        LEFT JOIN history_events e ON e.variant_id = r.variant_id AND e.command_id = r.command_id AND e.after_revision = r.revision_id
        """

    private static func panelRow(_ row: Row, state: HistoryRowState) throws -> HistoryRow {
        var recipe: Data?
        if case .blob(let bytes) = (row["small_recipe"] as DatabaseValue).storage { recipe = bytes }
        return HistoryRow(
            revisionID: try StoredValues.entityID(row["revision_id"], column: "revision_id"),
            parentRevisionID: try StoredValues.optionalEntityID(row["parent_revision"], column: "parent_revision"),
            sequence: try CommandSequence(try StoredValues.integer(row["sequence"], column: "sequence")),
            actionName: (row["event_action"] as String?) ?? "", label: (row["event_label"] as String?) ?? HistoryLabels.unknownStep,
            state: state, recipeHash: try StoredValues.digest(row["recipe_hash"], column: "recipe_hash"),
            metadata: try MetadataColumns.decode(row), recipe: recipe
        )
    }

    /// The path query of ``page(_:variant:cursor:limit:metadata:)``: arguments are the start
    /// revision, the variant (twice) and the deepest depth to return. The tests assert its query
    /// plan (primary-key lookups along the chain; the creating event by `(variant_id, command_id)`).
    static func pathPageSQL(metadata: Bool) -> String {
        """
        WITH RECURSIVE path(revision_id, parent_revision, depth) AS (
          SELECT revision_id, parent_revision, 0 FROM revisions WHERE revision_id = ? AND variant_id = ?
          UNION ALL
          SELECT p.revision_id, p.parent_revision, path.depth + 1 FROM path
          JOIN revisions p ON p.revision_id = path.parent_revision AND p.variant_id = ?
          WHERE path.depth < ?
        )
        SELECT path.depth AS depth, \(rowColumns(metadata: metadata)) FROM path
        JOIN revisions r ON r.revision_id = path.revision_id
        \(creatingEventJoin)
        ORDER BY path.depth
        """
    }

    /// One page of the History panel in the caller's read transaction (S20 brief section 3.1):
    /// the head's path through `parent_revision` by a recursive CTE (one primary-key lookup per
    /// step), newest first, `limit` rows from `cursor` (nil: from the head), each with its
    /// creating event. The first page also carries the variant's redo stack as the undone steps
    /// above the head (the ``HistoryPanelLimits/maximumUndoneRows`` nearest the head; the rest
    /// are counted). Abandoned branches are kept in the catalog but not listed.
    static func page(_ db: Database, variant: VariantID, cursor: HistoryCursor?, limit: Int, metadata: Bool) throws -> HistoryPage {
        let head = try VariantHeadQuery.head(db, variant: variant)
        let bounded = min(max(limit, 1), HistoryPanelLimits.maximumPageSize)
        let start = cursor?.revisionID ?? head.revision
        let startDepth = max(cursor?.depth ?? 0, 0)
        // Depths 0…bounded: one row more than the page, to know whether another page follows.
        let fetched = try Row.fetchAll(
            db, sql: pathPageSQL(metadata: metadata),
            arguments: [StoredValues.blob(start), StoredValues.blob(variant), StoredValues.blob(variant), Int64(bounded)]
        )
        guard !fetched.isEmpty else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the history page starts at a revision that is not part of the variant")
        }
        var path: [HistoryRow] = []
        path.reserveCapacity(min(fetched.count, bounded))
        var next: HistoryCursor?
        for (offset, fetchedRow) in fetched.enumerated() {
            let depth = startDepth + offset
            if offset == bounded {
                next = HistoryCursor(revisionID: try StoredValues.entityID(fetchedRow["revision_id"], column: "revision_id"), depth: depth)
                break
            }
            path.append(try panelRow(fetchedRow, state: depth == 0 ? .current : .past(undoSteps: depth)))
        }

        var undone: [HistoryRow] = []
        var hidden = 0
        if cursor == nil {
            let total = try Int.fetchOne(
                db, sql: "SELECT count(*) FROM redo_entries WHERE variant_id = ?", arguments: [StoredValues.blob(variant)]
            ) ?? 0
            if total > 0 {
                // The top of the stack (the highest position) is the next ⇧⌘Z: one redo step away.
                let entries = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT x.position AS position, \(rowColumns(metadata: metadata)) FROM redo_entries x
                        JOIN revisions r ON r.revision_id = x.target_revision AND r.variant_id = x.variant_id
                        \(creatingEventJoin)
                        WHERE x.variant_id = ? ORDER BY x.position DESC LIMIT ?
                        """,
                    arguments: [StoredValues.blob(variant), Int64(HistoryPanelLimits.maximumUndoneRows)]
                )
                undone = try entries.enumerated().map { offset, entry in try panelRow(entry, state: .undone(redoSteps: offset + 1)) }
                undone.reverse() // newest (furthest from the head) first
                hidden = total - entries.count
            }
        }
        return HistoryPage(
            variantID: variant, assetID: head.assetID, head: head.revision, generation: head.generation, undone: undone,
            hiddenUndoneCount: hidden, path: path, next: next
        )
    }

    /// The steps a click on `target` takes from the persisted head (S20 brief section 3.1,
    /// ADR-051 item 2): redo steps when the target is on the redo stack, undo steps when it is an
    /// ancestor of the head, none when it is the head.
    static func plan(_ db: Database, variant: VariantID, target: RevisionID, metadata: Bool) throws -> HistoryMovePlan {
        let head = try VariantHeadQuery.head(db, variant: variant)
        guard let record = try revision(db, id: target, metadata: metadata), record.variantID == variant else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the clicked step is not a revision of this photo")
        }
        let limit = HistoryPanelLimits.maximumMoveSteps
        func tooFar() -> PhotoError {
            PhotoError(.invalidInput, safeDiagnostic: "the clicked step is more than \(limit) steps away")
        }
        if target == head.revision {
            return HistoryMovePlan(variantID: variant, assetID: head.assetID, head: head.revision, generation: head.generation,
                                   direction: nil, steps: [], target: record)
        }
        if let position = try Int64.fetchOne(
            db, sql: "SELECT position FROM redo_entries WHERE variant_id = ? AND target_revision = ?",
            arguments: [StoredValues.blob(variant), StoredValues.blob(target)]
        ) {
            // Redo from the top of the stack down to the clicked entry.
            let entries = try Row.fetchAll(
                db,
                sql: """
                    SELECT x.target_revision AS target_revision, e.label AS event_label FROM redo_entries x
                    JOIN revisions r ON r.revision_id = x.target_revision AND r.variant_id = x.variant_id
                    \(creatingEventJoin)
                    WHERE x.variant_id = ? AND x.position >= ? ORDER BY x.position DESC LIMIT ?
                    """,
                arguments: [StoredValues.blob(variant), position, Int64(limit + 1)]
            )
            guard entries.count <= limit else { throw tooFar() }
            var from = head.revision
            var steps: [HistoryMovePlan.Step] = []
            steps.reserveCapacity(entries.count)
            for entry in entries {
                let to: RevisionID = try StoredValues.entityID(entry["target_revision"], column: "target_revision")
                steps.append(HistoryMovePlan.Step(from: from, to: to, label: (entry["event_label"] as String?) ?? HistoryLabels.unknownStep))
                from = to
            }
            guard from == target else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "the redo stack does not lead to the clicked step")
            }
            return HistoryMovePlan(variantID: variant, assetID: head.assetID, head: head.revision, generation: head.generation,
                                   direction: .redo, steps: steps, target: record)
        }
        // Undo: the head's parent chain down to the clicked step (the walk stops at the target).
        let chain = try Row.fetchAll(
            db,
            sql: """
                WITH RECURSIVE path(revision_id, parent_revision, depth) AS (
                  SELECT revision_id, parent_revision, 0 FROM revisions WHERE revision_id = ? AND variant_id = ?
                  UNION ALL
                  SELECT p.revision_id, p.parent_revision, path.depth + 1 FROM path
                  JOIN revisions p ON p.revision_id = path.parent_revision AND p.variant_id = ?
                  WHERE path.revision_id <> ? AND path.depth < ?
                )
                SELECT path.revision_id AS revision_id, e.label AS event_label FROM path
                JOIN revisions r ON r.revision_id = path.revision_id
                \(creatingEventJoin)
                ORDER BY path.depth
                """,
            arguments: [
                StoredValues.blob(head.revision), StoredValues.blob(variant), StoredValues.blob(variant), StoredValues.blob(target),
                Int64(limit + 1),
            ]
        )
        let revisions: [RevisionID] = try chain.map { try StoredValues.entityID($0["revision_id"], column: "revision_id") }
        guard revisions.last == target else {
            if revisions.count > limit + 1 { throw tooFar() }
            // Neither an ancestor of the head nor on the redo stack: an abandoned branch.
            throw PhotoError(.invalidInput, safeDiagnostic: "the clicked step is no longer on this photo's history path")
        }
        guard revisions.count - 1 <= limit else { throw tooFar() }
        var steps: [HistoryMovePlan.Step] = []
        steps.reserveCapacity(revisions.count - 1)
        for index in 0..<(revisions.count - 1) {
            steps.append(HistoryMovePlan.Step(
                from: revisions[index], to: revisions[index + 1], label: (chain[index]["event_label"] as String?) ?? HistoryLabels.unknownStep
            ))
        }
        return HistoryMovePlan(variantID: variant, assetID: head.assetID, head: head.revision, generation: head.generation,
                               direction: .undo, steps: steps, target: record)
    }

    static func revision(_ db: Database, id: RevisionID, metadata: Bool = true) throws -> RevisionRecord? {
        guard let row = try Row.fetchOne(
            db,
            sql: """
                SELECT r.variant_id, r.parent_revision, r.sequence, r.recipe, r.recipe_hash, \(MetadataColumns.select("r", available: metadata))
                FROM revisions r WHERE r.revision_id = ?
                """,
            arguments: [StoredValues.blob(id)]
        ) else { return nil }
        return RevisionRecord(
            revisionID: id, variantID: try StoredValues.entityID(row["variant_id"], column: "variant_id"),
            parentRevisionID: try StoredValues.optionalEntityID(row["parent_revision"], column: "parent_revision"),
            sequence: try CommandSequence(try StoredValues.integer(row["sequence"], column: "sequence")),
            recipe: row["recipe"], recipeHash: try StoredValues.digest(row["recipe_hash"], column: "recipe_hash"),
            metadata: try MetadataColumns.decode(row)
        )
    }
}
