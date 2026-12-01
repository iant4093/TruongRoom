import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// Develop batches on schema 4+ catalogs (S20a; S20 brief section 2.3; ADR-051 item 1): Paste,
/// Paste from Previous, Sync, Reset and per-photo Auto Tone, on the S05a batch tables (no
/// migration). One chunk (≤500 targets) is one command and one writer transaction:
///
/// 1. `CommandLedger.replay`: the same command ID and intent returns the recorded result; the
///    same ID with another intent is `invalidInput`.
/// 2. Per target, the head and generation must equal the chunk's, otherwise `staleGeneration`
///    rolls back the whole chunk (a defect in the single-writer design; the queue halts).
/// 3. Outcomes: `apply` with a recipe hash different from the base's → `applied`; `apply` with
///    the base's hash, or `unchanged` → `unchanged` (no revision, no event); `skip` → `skipped`
///    and `conflict` → `conflict`, each with its reason in the recorded result.
/// 4. The command row (result final at insert), then chunk 0 inserts the `batches` row, pushes
///    it on the Library undo list and clears the Library redo list.
/// 5. Each applied target gets a new revision through ``RevisionWriter`` (the single insert
///    path): the new recipe bytes (strictly decoded for the target's own asset), the base's
///    flag, rating and label copied in the same statement (V46/V109), the base's artifact rows
///    (a develop batch never changes accepted artifacts), a history event `action='edit'`, the
///    head advanced and the photo's redo stack cleared. Then one `batch_items` row per target.
///
/// A failure on one photo never erases another photo's previous edit: a rejected recipe fails
/// the whole chunk before anything of it is committed, and a skipped item writes nothing but
/// its own item row. Library ⌘Z / ⇧⌘Z of the batch are the S05a ``BatchTransactions/commitMove``.
enum DevelopBatchTransactions {
    static func commit(_ db: Database, _ chunk: DevelopBatchChunk, plans: [DevelopTargetPlan]) throws -> BatchChunkAcknowledgement {
        if let recorded = try CommandLedger.replay(db, id: chunk.commandID, kind: chunk.kind, intent: chunk.intent) {
            return try BatchTransactions.acknowledgement(recorded, commandID: chunk.commandID, batchID: chunk.header.batchID)
        }
        let header = chunk.header
        guard DevelopBatchKind(rawValue: header.kind) != nil, header.role == .apply, header.sourceBatchID == nil,
              header.field == DevelopBatchKind.field
        else {
            throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "not a develop batch header")
        }
        try BatchTransactions.validateShape(header, chunkIndex: chunk.chunkIndex, indices: chunk.targets.map(\.itemIndex),
                                            variants: chunk.targets.map(\.variantID), commandID: chunk.commandID)
        guard plans.count == chunk.targets.count, zip(plans, chunk.targets).allSatisfy({ $0.itemIndex == $1.itemIndex }) else {
            throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "the chunk's outcomes do not match its targets")
        }

        struct Planned {
            let target: DevelopBatchTarget
            let status: BatchItemStatus
            let recipe: Data?
            let recipeHash: SHA256Digest?
            let reason: String?
            let notes: [String]
        }
        var planned: [Planned] = []
        planned.reserveCapacity(chunk.targets.count)
        for (target, plan) in zip(chunk.targets, plans) {
            let head = try VariantHeadQuery.head(db, variant: target.variantID)
            guard head.revision == target.baseRevisionID, head.generation == target.expectedGeneration else {
                throw PhotoError(
                    .staleGeneration, retryability: .permanent, commandID: chunk.commandID,
                    safeDiagnostic: "variant head moved (generation \(head.generation.rawValue), expected \(target.expectedGeneration.rawValue))"
                )
            }
            guard plan.notes.allSatisfy(Self.validNote) else {
                throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "an item note is not a bounded token")
            }
            let notes = plan.notes
            switch plan.outcome {
            case .apply(let recipe, let recipeHash):
                let baseHash = try HeadMoveTransaction.targetRecipeHash(db, target.baseRevisionID, variant: target.variantID, commandID: chunk.commandID)
                if baseHash == recipeHash {
                    planned.append(Planned(target: target, status: .unchanged, recipe: nil, recipeHash: nil, reason: nil, notes: notes))
                } else {
                    planned.append(Planned(target: target, status: .applied, recipe: recipe, recipeHash: recipeHash, reason: nil, notes: notes))
                }
            case .unchanged:
                planned.append(Planned(target: target, status: .unchanged, recipe: nil, recipeHash: nil, reason: nil, notes: notes))
            case .skip(let reason):
                guard Self.validToken(reason) else {
                    throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "a skip reason is not a bounded token")
                }
                planned.append(Planned(target: target, status: .skipped, recipe: nil, recipeHash: nil, reason: reason, notes: notes))
            case .conflict(let reason):
                guard Self.validToken(reason) else {
                    throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "a conflict reason is not a bounded token")
                }
                planned.append(Planned(target: target, status: .conflict, recipe: nil, recipeHash: nil, reason: reason, notes: notes))
            }
        }
        let outcomes: [BatchItemOutcome] = try planned.map { item in
            let applied = item.status == .applied
            let advanced = try item.target.expectedGeneration.next().rawValue
            return BatchItemOutcome(
                itemIndex: item.target.itemIndex, variantID: item.target.variantID, status: item.status,
                beforeRevision: item.target.baseRevisionID, afterRevision: applied ? item.target.newRevisionID : item.target.baseRevisionID,
                generation: applied ? advanced : item.target.expectedGeneration.rawValue,
                recipeHash: item.recipeHash, reason: item.reason, notes: item.notes.isEmpty ? nil : item.notes
            )
        }
        let sequence = try CommandLedger.insert(db, id: chunk.commandID, kind: chunk.kind, intent: chunk.intent) { sequence in
            try CanonicalJSON.encode(BatchChunkResult(batchID: header.batchID, chunkIndex: chunk.chunkIndex, sequence: sequence.rawValue, items: outcomes))
        }
        try BatchTransactions.recordBatch(db, header, chunkIndex: chunk.chunkIndex, sequence: sequence, commandID: chunk.commandID)
        if chunk.chunkIndex == 0 {
            // A new applied batch joins the Library undo list; the redo list is cleared.
            try LibraryUndoList.clearRedo(db)  // rehearsal: the one generic list's writer (S19b)
            try BatchTransactions.push(db, header.batchID, on: "undo")
        }
        for item in planned where item.status == .applied {
            guard let recipe = item.recipe, let recipeHash = item.recipeHash else { continue }
            let commit = RevisionCommit(
                commandID: chunk.commandID, kind: chunk.kind, intent: chunk.intent, variantID: item.target.variantID,
                baseRevisionID: item.target.baseRevisionID, expectedGeneration: item.target.expectedGeneration,
                newRevisionID: item.target.newRevisionID, historyEventID: HistoryEventID(), action: .edit, label: chunk.eventLabel,
                recipe: recipe, recipeHash: recipeHash, artifacts: try RevisionWriter.artifacts(db, of: item.target.baseRevisionID)
            )
            _ = try RevisionWriter.insertAndAdvance(db, commit, sequence: sequence)
        }
        for (item, outcome) in zip(planned, outcomes) {
            try BatchTransactions.insertItem(db, batch: header.batchID, outcome: outcome, commandID: chunk.commandID,
                                             expected: item.target.expectedGeneration)
        }
        return BatchChunkAcknowledgement(
            commandID: chunk.commandID, sequence: sequence,
            result: BatchChunkResult(batchID: header.batchID, chunkIndex: chunk.chunkIndex, sequence: sequence.rawValue, items: outcomes),
            replayed: false
        )
    }

    /// 1…64 printable ASCII bytes without spaces.
    static func validToken(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        return !bytes.isEmpty && bytes.count <= 64 && bytes.allSatisfy { $0 > 0x20 && $0 < 0x7F }
    }

    /// `rowID:reason`, at most 130 printable ASCII bytes.
    static func validNote(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        return !bytes.isEmpty && bytes.count <= 130 && bytes.allSatisfy { $0 > 0x20 && $0 < 0x7F }
    }

    // MARK: Reads

    /// The newest applied develop batch with its recorded item count (the interrupted-batch
    /// notice at catalog open; ADR-061 item 4), or nil.
    static func latest(_ db: Database) throws -> BatchSummary? {
        let kinds = DevelopBatchKind.allCases.map(\.rawValue).sorted()
        let placeholders = Array(repeating: "?", count: kinds.count).joined(separator: ",")
        guard let row = try Row.fetchOne(
            db,
            sql: """
                SELECT b.batch_id, b.kind, b.field, b.value, b.scope, b.label, b.target_count, b.first_sequence,
                       (SELECT count(*) FROM batch_items i WHERE i.batch_id = b.batch_id) AS item_count
                FROM batches b WHERE b.role = 'apply' AND b.kind IN (\(placeholders))
                ORDER BY b.first_sequence DESC LIMIT 1
                """,
            arguments: StatementArguments(kinds)
        ) else { return nil }
        guard let scope = BatchScope(rawValue: row["scope"]) else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "batch scope outside its domain")
        }
        return BatchSummary(
            batchID: try StoredValues.entityID(row["batch_id"], column: "batch_id"), kind: row["kind"], field: row["field"],
            value: row["value"], scope: scope, label: row["label"], targetCount: Int(row["target_count"] as Int64),
            itemCount: Int(row["item_count"] as Int64),
            firstSequence: try CommandSequence(try StoredValues.integer(row["first_sequence"], column: "first_sequence"))
        )
    }

    /// The persisted heads of `variants` with their recipe bytes and import baselines.
    ///
    /// The baseline is the Reset target. With S20c's `variants.baseline_revision` (schema 10) it is
    /// that revision: a master's import baseline, and for a virtual copy its master's baseline
    /// (ADR-051, ADR-065; a Lightroom-imported copy keeps its own, ADR-072). A copy's first
    /// revision carries the settings it was copied with, so it is never the Reset target. Without
    /// the column (a catalog below schema 10) it is the variant's parentless first revision.
    static func heads(_ db: Database, variants: ArraySlice<VariantID>) throws -> [DevelopHead] {
        guard !variants.isEmpty else { return [] }
        let placeholders = Array(repeating: "?", count: variants.count).joined(separator: ",")
        let hasBaselineColumn = try db.columns(in: "variants").contains { $0.name == "baseline_revision" }
        let baselineJoin = hasBaselineColumn
            ? "LEFT JOIN revisions b ON b.revision_id = v.baseline_revision"
            : """
                LEFT JOIN revisions b ON b.variant_id = v.variant_id AND b.parent_revision IS NULL
                     AND b.sequence = (SELECT min(f.sequence) FROM revisions f WHERE f.variant_id = v.variant_id)
                """
        return try Row.fetchAll(
            db,
            sql: """
                SELECT v.variant_id, v.asset_id, v.head_revision, v.generation, r.recipe, r.recipe_hash,
                       b.revision_id AS baseline_revision, b.recipe AS baseline_recipe,
                       a.width AS asset_width, a.height AS asset_height, a.orientation AS asset_orientation,
                       (\(ImportDefaultsTargetQueries.asImported(baseline: hasBaselineColumn ? "v.baseline_revision" : nil))) AS as_imported
                FROM variants v
                JOIN revisions r ON r.revision_id = v.head_revision AND r.variant_id = v.variant_id
                JOIN assets a ON a.asset_id = v.asset_id
                \(baselineJoin)
                WHERE v.variant_id IN (\(placeholders))
                """,
            arguments: StatementArguments(variants.map { StoredValues.blob($0) })
        ).map { row in
            // Batch B1-H: the declared size in the displayed orientation (EXIF 5…8 swap the sides):
            // a synced or reset Transform or lens distortion refits a Constrain crop with it.
            let declaredWidth = try StoredValues.integer(row["asset_width"], column: "width")
            let declaredHeight = try StoredValues.integer(row["asset_height"], column: "height")
            let orientation = try StoredValues.integer(row["asset_orientation"], column: "orientation")
            let swapped = (5...8).contains(orientation)
            return DevelopHead(
                variantID: try StoredValues.entityID(row["variant_id"], column: "variant_id"),
                assetID: try StoredValues.entityID(row["asset_id"], column: "asset_id"),
                head: try StoredValues.entityID(row["head_revision"], column: "head_revision"),
                generation: try VariantGeneration(try StoredValues.integer(row["generation"], column: "generation")),
                recipe: row["recipe"], recipeHash: try StoredValues.digest(row["recipe_hash"], column: "recipe_hash"),
                baselineRevision: try StoredValues.optionalEntityID(row["baseline_revision"], column: "baseline_revision"),
                baselineRecipe: row["baseline_recipe"],
                geometrySource: GeometrySourceSize(
                    width: Int(swapped ? declaredHeight : declaredWidth), height: Int(swapped ? declaredWidth : declaredHeight)
                ),
                asImported: ((row["as_imported"] as Int64?) ?? 0) != 0
            )
        }
    }
}

/// S20a develop batches on schema 4+ catalogs. Each chunk is one writer transaction with the S05
/// error mapping; barrier B2 pauses after its rows are written and before COMMIT (UI-test
/// launches only), as for the S05a chunks.
extension GRDBCatalogStore: DevelopBatchStore {
    public var developBatchStore: (any DevelopBatchStore)? {
        hasMetadataColumns ? self : nil
    }

    public func commitDevelopChunk(_ chunk: DevelopBatchChunk, plans: [DevelopTargetPlan]) async throws -> BatchChunkAcknowledgement {
        try await editWrite("commit \(chunk.kind)", barrier: .b2) { db in
            try DevelopBatchTransactions.commit(db, chunk, plans: plans)
        }
    }

    public func latestDevelopBatch() async throws -> BatchSummary? {
        guard hasMetadataColumns else { return nil }
        return try await read("read the newest develop batch") { db in try DevelopBatchTransactions.latest(db) }
    }

    public func developHeads(for variants: [VariantID]) async throws -> [DevelopHead] {
        guard hasMetadataColumns else {
            throw PhotoError(.unsupportedOperation, detail: .migrationRequiresBackup, safeDiagnostic: "develop batches need catalog schema 4")
        }
        guard !variants.isEmpty else { return [] }
        return try await read("read develop heads") { db in
            var heads: [DevelopHead] = []
            heads.reserveCapacity(variants.count)
            var start = 0
            while start < variants.count {
                let slice = variants[start..<min(start + DevelopBatchLimits.readWindow, variants.count)]
                start += slice.count
                heads += try DevelopBatchTransactions.heads(db, variants: slice)
            }
            return heads
        }
    }
}
