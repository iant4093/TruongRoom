import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// ADR-083 item 4 (batch B1-H; reconciles ADR-049 item 3 with WF-05): **Reset returns to the state
/// after the photo's recorded import-defaults step when it has one, otherwise to the import
/// baseline.** Import baselines are fixed bytes (ADR-073), so what an import adds beyond them (lens
/// defaults; with S18b the camera's default look) is a step after the baseline; without this,
/// Reset would remove it.
///
/// The recorded step of a photo is the item of a `develop.importDefaults` batch that made a
/// revision **on its Reset target** (`before_revision` = `variants.baseline_revision`, so a
/// virtual copy, whose Reset target is its master's import baseline, reads its master's step) and
/// still stands. A Library undo or redo never changes that row: it inserts another batch (role
/// `undo` or `redo`, `source_batch` = the applied batch) with its own item for the photo
/// (`reverted` or `reapplied`). So the step stands when the newest such move of that photo is a
/// redo, or when there is none; an item whose batch was undone in Library and not redone no
/// longer counts. A baseline with several standing steps takes its first. Read-only; schema 10
/// and later (the `baseline_revision` column); an older catalog has no import-defaults step.
///
/// (S18b's branch carries a file of this name keyed by the variant alone; this one supersedes it.)
enum ImportDefaultsBaselineQueries {
    /// The revision the standing import-defaults step made on a photo's Reset target (the default Before of the
    /// comparison views, decision 5), or nil: no step, or a step undone in Library. A virtual copy, whose Reset
    /// target is its master's import baseline, reads its master's step, exactly as ``recipes(_:variants:)`` does for
    /// Reset (ADR-115 area review EF finding 13: the copy's Before showed the bare baseline while Reset went to
    /// the step). A catalog without `baseline_revision` (before schema 10) has no copies: the photo's own step.
    static func stepRevision(_ db: Database, for variant: VariantID) throws -> RevisionID? {
        guard try db.tableExists("batch_items") else { return nil }
        let hasBaseline = try db.columns(in: "variants").contains { $0.name == "baseline_revision" }
        let owner = hasBaseline ? "base.variant_id" : "t.variant_id"
        let baseJoin = hasBaseline ? "JOIN revisions base ON base.revision_id = t.baseline_revision" : ""
        let row = try Row.fetchOne(
            db,
            sql: """
                SELECT i.after_revision
                FROM variants t
                \(baseJoin)
                JOIN batches b ON b.kind = 'develop.importDefaults' AND b.role = 'apply'
                JOIN batch_items i ON i.batch_id = b.batch_id AND i.variant_id = \(owner)
                WHERE t.variant_id = ? AND i.status = 'applied'
                      AND COALESCE((
                          SELECT m.status FROM batch_items m JOIN batches u ON u.batch_id = m.batch_id
                          WHERE u.source_batch = b.batch_id AND u.role IN ('undo', 'redo') AND m.variant_id = i.variant_id
                                AND m.status IN ('reverted', 'reapplied')
                          ORDER BY u.first_sequence DESC LIMIT 1), 'reapplied') = 'reapplied'
                ORDER BY b.first_sequence LIMIT 1
                """,
            arguments: [StoredValues.blob(variant)]
        )
        // No row and a NULL column both read as `.null`, hence nil.
        let value: DatabaseValue = row?["after_revision"] ?? .null
        return try StoredValues.optionalEntityID(value, column: "after_revision")
    }

    /// {variant: the recipe bytes of the revision the import-defaults step made on its baseline}.
    static func recipes(_ db: Database, variants: ArraySlice<VariantID>) throws -> [VariantID: Data] {
        guard !variants.isEmpty else { return [:] }
        let placeholders = Array(repeating: "?", count: variants.count).joined(separator: ",")
        var result: [VariantID: Data] = [:]
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT t.variant_id, r.recipe
                FROM variants t
                JOIN revisions base ON base.revision_id = t.baseline_revision
                JOIN batches b ON b.kind = 'develop.importDefaults' AND b.role = 'apply'
                JOIN batch_items i ON i.batch_id = b.batch_id AND i.variant_id = base.variant_id
                JOIN revisions r ON r.revision_id = i.after_revision AND r.variant_id = i.variant_id
                WHERE i.status = 'applied'
                      AND t.variant_id IN (\(placeholders))
                      AND COALESCE((
                          SELECT m.status FROM batch_items m JOIN batches u ON u.batch_id = m.batch_id
                          WHERE u.source_batch = b.batch_id AND u.role IN ('undo', 'redo') AND m.variant_id = i.variant_id
                                AND m.status IN ('reverted', 'reapplied')
                          ORDER BY u.first_sequence DESC LIMIT 1), 'reapplied') = 'reapplied'
                ORDER BY b.first_sequence
                """,
            arguments: StatementArguments(variants.map { StoredValues.blob($0) })
        )
        for row in rows {
            let variant: VariantID = try StoredValues.entityID(row["variant_id"], column: "variant_id")
            if result[variant] == nil { result[variant] = row["recipe"] }
        }
        return result
    }
}

/// The catalog reads of the one import-defaults step (ADR-083 item 3; orchestrator rules
/// 2026-10-11; ``ImportDefaultsTargetReading``; the shape is S18b's, whose copy is deleted at its
/// integration).
///
/// - **Pending photos of a job.** The variants of the job's `imported` items that have no item in
///   any apply-role `develop.importDefaults` batch, in the job's item order. Left out: a companion
///   the job attached to an older photo (S19d: also `imported`, with that photo's asset and
///   `attachedSidecar`) and a virtual copy. A photo removed from the catalog stays in the list,
///   flagged, so the step records it as skipped and its batch still reaches its frozen count.
///   "Still as imported" is `head_revision = baseline_revision` (S20c's column; identity, not
///   equal bytes); on a catalog without the column, a head revision without a parent.
/// - **Unfinished steps.** A `batches` row of kind `develop.importDefaults`, role `apply`, whose
///   recorded items are fewer than its `target_count`, are the indices 0 ..< count, and that no
///   undo or redo batch names as its source. Its import job is the one job that added its items'
///   photos.
/// - **The durable fact** (`import_defaults_steps`, migration v11): written by
///   `completeImportJob`, read at catalog open, settled when nothing is left to do.
///
/// The import tables are schema 2, the batch tables schema 4, the fact schema 11.
enum ImportDefaultsTargetQueries {
    static let kind = "develop.importDefaults"
    static let stepsTable = "import_defaults_steps"
    static let notCompanion = "(i.outcome_detail IS NULL OR i.outcome_detail <> 'attachedSidecar')"

    /// **The import state** (orchestrator decision 4, corrected 2026-10-12), for a `variants v` row:
    /// **no develop-changing user command stands since the import.** Only commands that change the
    /// develop recipe count. Read from the commands' own records, never from recipe bytes:
    /// the photo's standing history is walked from its head revision back to its baseline, and
    /// every revision on the way must have been made by
    /// - an import-time command: the import's metadata step (`import.applyMetadata`) or its preset
    ///   step (`develop.applyPreset` whose intent names an import job; a Develop preset apply does
    ///   not), or
    /// - a metadata-only command (``metadataOnlyKinds``): flags, ratings and colour labels
    ///   (`metadata.set`), keywords, title, caption and the other descriptive edits.
    /// Collection membership and stacking make no revision at all. Anything else on the way — a
    /// Develop edit, a develop batch (a Library rotate or flip is one), a decoder upgrade, a
    /// recovered gesture, an applied snapshot — is a develop change: the photo is not as imported.
    ///
    /// **Undo and redo.** An undo moves the head back; a revision that is only redo-able is not
    /// on the way from the head to the baseline, so an edit followed by an undo back to the
    /// import state counts as as-imported. The import-defaults step then commits on that head like
    /// any new edit after an undo (the redo-able revisions are no longer redo-able).
    ///
    /// The import-defaults step is made on this state: baseline (with the sidecar) → import preset
    /// → import metadata → (the user's flags, ratings, keywords) → import defaults. The walk is
    /// bounded (``maximumStateDepth`` revisions); a longer way is "not as imported".
    static let maximumStateDepth = 64

    /// The batch kinds whose items make a revision with the same recipe: the registry
    /// `MetadataBatchTransactions.movesHere` is built from (`metadata.set`, the descriptive and
    /// keyword kinds), without the kinds that change recipe bytes (`BatchKindName.changesRecipe`)
    /// and without the develop batches. A kind added later is a develop change until it is listed
    /// in those registries, which is the safe side (the photo is skipped, never overwritten).
    static var metadataOnlyKinds: [String] {
        ([BatchKindName.metadataSet] + DescriptiveBatchKind.all)
            .filter { !BatchKindName.changesRecipe($0) && DevelopBatchKind(rawValue: $0) == nil }
            .sorted()
    }

    /// Whether the command of a revision (`column` = its `command_id`) leaves the develop recipe as the import made it.
    static func keepsImportState(_ column: String) -> String {
        let kinds = ([ImportMetadataStep.commandKind] + metadataOnlyKinds).map { "'\($0)'" }.joined(separator: ", ")
        return "EXISTS(SELECT 1 FROM commands k WHERE k.command_id = \(column) AND (k.kind IN (\(kinds)) "
            + "OR (k.kind = 'develop.applyPreset' AND instr(CAST(k.intent AS TEXT), '\"importJob\":\"') > 0)))"
    }

    /// The predicate for a `variants v` row. `baseline`: the SQL of the row's baseline revision
    /// (`v.baseline_revision`), or nil on a catalog without that column (then a parentless revision).
    static func asImported(baseline: String?) -> String {
        let reached = baseline.map { "chain.revision_id = \($0)" } ?? "chain.parent_revision IS NULL"
        return "EXISTS(WITH RECURSIVE chain(revision_id, parent_revision, keeps, depth) AS ("
            + "SELECT r0.revision_id, r0.parent_revision, \(keepsImportState("r0.command_id")), 0 FROM revisions r0 WHERE r0.revision_id = v.head_revision "
            + "UNION ALL SELECT p.revision_id, p.parent_revision, \(keepsImportState("p.command_id")), c.depth + 1 "
            + "FROM chain c JOIN revisions p ON p.revision_id = c.parent_revision WHERE c.keeps = 1 AND c.depth < \(maximumStateDepth)) "
            + "SELECT 1 FROM chain WHERE \(reached))"
    }

    static func pending(_ db: Database, job: JobID) throws -> ImportDefaultsPending {
        guard try db.tableExists("import_items") else { return .none }
        let variantColumns = Set(try db.columns(in: "variants").map(\.name))
        var filters = ""
        if variantColumns.contains("copy_of_variant") { filters += " AND v.copy_of_variant IS NULL" }
        if try db.tableExists("batch_items") {
            filters += """
                 AND NOT EXISTS(SELECT 1 FROM batch_items m JOIN batches d ON d.batch_id = m.batch_id
                                WHERE m.variant_id = v.variant_id AND d.kind = '\(kind)' AND d.role = 'apply')
                """
        }
        // Decision 4: still in the import state (no develop-changing user command stands since the import).
        let untouched = try db.tableExists("commands")
            ? asImported(baseline: variantColumns.contains("baseline_revision") ? "v.baseline_revision" : nil) : "r.parent_revision IS NULL"
        let removed = try db.tableExists("removed_variants")
            ? "EXISTS(SELECT 1 FROM removed_variants x WHERE x.variant_id = v.variant_id)" : "0"
        let lightroomPredicate = try lightroomState(db)
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT v.variant_id, min(i.ordinal) AS first_ordinal, (\(untouched)) AS untouched, (\(removed)) AS removed,
                       (\(lightroomPredicate)) AS lightroom
                FROM import_items i
                JOIN variants v ON v.asset_id = i.asset_id
                JOIN revisions r ON r.revision_id = v.head_revision AND r.variant_id = v.variant_id
                WHERE i.job_id = ? AND i.state = 'imported' AND \(notCompanion)\(filters)
                GROUP BY v.variant_id
                ORDER BY first_ordinal, v.variant_id
                """,
            arguments: [StoredValues.blob(job)]
        )
        var variants: [VariantID] = []
        variants.reserveCapacity(rows.count)
        var untouchedCount = 0
        var gone: Set<VariantID> = []
        var lightroom: Set<VariantID> = []
        for row in rows {
            let variant: VariantID = try StoredValues.entityID(row["variant_id"], column: "variant_id")
            variants.append(variant)
            if (row["removed"] as Int64) != 0 {
                gone.insert(variant)
            } else if (row["lightroom"] as Int64) != 0 {
                // Batch B1-I: Lightroom's develop state is never given the import defaults on top.
                lightroom.insert(variant)
            } else if (row["untouched"] as Int64?) ?? 0 != 0 {
                untouchedCount += 1
            }
        }
        return ImportDefaultsPending(variants: variants, untouchedCount: untouchedCount, removed: gone, importedFromLightroom: lightroom)
    }

    /// Batch B1-I (ADR-083, ADR-072): the SQL predicate "the import-time state of variant `v` came
    /// from a Lightroom catalog import": it has a row in `lightroom_import_map` (S23b, schema 13),
    /// or a merge on relink re-created it for such a variant (`lightroom_merged_variants`, S23c,
    /// schema 14). `0` on a catalog without those tables.
    static func lightroomState(_ db: Database) throws -> String {
        var terms: [String] = []
        if try db.tableExists("lightroom_import_map") {
            terms.append("EXISTS(SELECT 1 FROM lightroom_import_map lm WHERE lm.variant_id = v.variant_id)")
        }
        if try db.tableExists("lightroom_merged_variants") {
            terms.append("EXISTS(SELECT 1 FROM lightroom_merged_variants mv WHERE mv.new_variant_id = v.variant_id)")
        }
        return terms.isEmpty ? "0" : terms.joined(separator: " OR ")
    }

    /// Batch B1-I: the durable fact of a **Lightroom import** job, written in the transaction that
    /// starts it: `notNeeded`, for both parts. Its photos take their develop state from Lightroom,
    /// so no import-defaults step ever runs for the job, whether it finishes, is cancelled or is
    /// resumed; ``pendingSteps(_:)`` never lists it.
    static func recordNotNeeded(_ db: Database, lightroomImportJob job: JobID) throws {
        guard try db.tableExists(stepsTable) else { return }
        try db.execute(
            sql: "INSERT INTO \(stepsTable)(job_id, parts, state) VALUES(?, 'lens,camera', 'notNeeded') ON CONFLICT(job_id) DO NOTHING",
            arguments: [StoredValues.blob(job)]
        )
    }

    /// The one import job that added the photos of a batch's items, or nil when it is not exactly one.
    static func importJob(_ db: Database, ofBatch batch: BatchID) throws -> JobID? {
        let jobs = try Row.fetchAll(
            db,
            sql: """
                SELECT DISTINCT i.job_id FROM batch_items m
                JOIN variants v ON v.variant_id = m.variant_id
                JOIN import_items i ON i.asset_id = v.asset_id AND i.state = 'imported' AND \(notCompanion)
                WHERE m.batch_id = ?
                """,
            arguments: [StoredValues.blob(batch)]
        )
        guard jobs.count == 1 else { return nil }
        let job: JobID = try StoredValues.entityID(jobs[0]["job_id"], column: "job_id")
        return job
    }

    static func unfinished(_ db: Database) throws -> [UnfinishedImportDefaults] {
        guard try db.tableExists("batch_items"), try db.tableExists("import_items") else { return [] }
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT b.batch_id, b.value, b.scope, b.label, b.target_count, b.chunk_count,
                       (SELECT count(*) FROM batch_items i WHERE i.batch_id = b.batch_id) AS item_count,
                       (SELECT max(i.item_index) FROM batch_items i WHERE i.batch_id = b.batch_id) AS last_index
                FROM batches b
                WHERE b.kind = ? AND b.role = 'apply'
                      AND NOT EXISTS(SELECT 1 FROM batches u WHERE u.source_batch = b.batch_id)
                ORDER BY b.first_sequence
                """,
            arguments: [kind]
        )
        var result: [UnfinishedImportDefaults] = []
        for row in rows {
            let targetCount = Int(row["target_count"] as Int64), itemCount = Int(row["item_count"] as Int64)
            let lastIndex = (row["last_index"] as Int64?).map { Int($0) }
            // Only a prefix can go on: items 0 ..< count, fewer than the frozen target count.
            guard itemCount > 0, itemCount < targetCount, lastIndex == itemCount - 1,
                  let scope = BatchScope(rawValue: row["scope"])
            else { continue }
            let batch: BatchID = try StoredValues.entityID(row["batch_id"], column: "batch_id")
            // Exactly one import job added the batch's photos (the verifier's V173); otherwise the step is left alone.
            guard let job = try importJob(db, ofBatch: batch) else { continue }
            result.append(UnfinishedImportDefaults(
                batchID: batch, importJob: job, value: row["value"], scope: scope, label: row["label"], targetCount: targetCount,
                chunkCount: Int(row["chunk_count"] as Int64), itemCount: itemCount
            ))
        }
        return result
    }

    // MARK: The durable fact (migration v11)

    /// `completeImportJob`'s part: the fact of `job`, `pending` when the job added a photo, else
    /// `notNeeded`. A job that completes again (Retry Failed, a resumed job) is pending again.
    static func recordAtCompletion(_ db: Database, job: JobID, parts: ImportDefaultsParts?) throws {
        guard try db.tableExists(stepsTable) else { return }
        guard let parts else {
            // The job completed without asking for defaults (the preference is off at this completion): its
            // pending fact, if an earlier completion left one, is settled here; an unfinished batch still
            // finishes with its own frozen rows, but no new step starts from the earlier fact's parts.
            let reached = try db.tableExists("batch_items") ? """
                EXISTS(SELECT 1 FROM batch_items m JOIN batches d ON d.batch_id = m.batch_id
                       JOIN variants v ON v.variant_id = m.variant_id
                       JOIN import_items i ON i.asset_id = v.asset_id AND i.state = 'imported' AND \(notCompanion)
                       WHERE i.job_id = \(stepsTable).job_id AND d.kind = '\(kind)' AND d.role = 'apply')
                """ : "0"
            try db.execute(
                sql: "UPDATE \(stepsTable) SET state = CASE WHEN \(reached) THEN 'finished' ELSE 'notNeeded' END WHERE job_id = ? AND state = 'pending'",
                arguments: [StoredValues.blob(job)]
            )
            return
        }
        let added = try Int.fetchOne(
            db, sql: "SELECT count(*) FROM import_items i WHERE i.job_id = ? AND i.state = 'imported' AND \(notCompanion)",
            arguments: [StoredValues.blob(job)]
        ) ?? 0
        try db.execute(
            sql: """
                INSERT INTO \(stepsTable)(job_id, parts, state) VALUES(?, ?, ?)
                ON CONFLICT(job_id) DO UPDATE SET parts = excluded.parts, state = excluded.state
                """,
            arguments: [StoredValues.blob(job), parts.token, (added > 0 ? ImportDefaultsStepState.pending : .notNeeded).rawValue]
        )
    }

    static func pendingSteps(_ db: Database) throws -> [ImportDefaultsStepRequest] {
        guard try db.tableExists(stepsTable) else { return [] }
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT s.job_id, s.parts FROM \(stepsTable) s JOIN jobs j ON j.job_id = s.job_id
                WHERE s.state = 'pending' ORDER BY j.enqueue_sequence
                """
        )
        var result: [ImportDefaultsStepRequest] = []
        for row in rows {
            guard let parts = ImportDefaultsParts(token: row["parts"]) else { continue }
            let job: JobID = try StoredValues.entityID(row["job_id"], column: "job_id")
            result.append(ImportDefaultsStepRequest(importJob: job, parts: parts))
        }
        return result
    }

    /// Settles a pending fact when nothing is left to do for its job: no unfinished batch and no
    /// pending photo that is still as imported; or the job's step was undone in Library (an undone
    /// step is not continued).
    static func settle(_ db: Database, job: JobID) throws -> ImportDefaultsStepState? {
        guard try db.tableExists(stepsTable),
              let stored = try String.fetchOne(db, sql: "SELECT state FROM \(stepsTable) WHERE job_id = ?", arguments: [StoredValues.blob(job)])
        else { return nil }
        guard stored == ImportDefaultsStepState.pending.rawValue else { return ImportDefaultsStepState(rawValue: stored) }
        let hasBatches = try db.tableExists("batch_items")
        var reached = false
        var undone = false
        if hasBatches {
            let ofJob = """
                FROM batch_items m JOIN batches d ON d.batch_id = m.batch_id
                JOIN variants v ON v.variant_id = m.variant_id
                JOIN import_items i ON i.asset_id = v.asset_id AND i.state = 'imported' AND \(notCompanion)
                WHERE i.job_id = ? AND d.kind = '\(kind)' AND d.role = 'apply'
                """
            reached = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 \(ofJob))", arguments: [StoredValues.blob(job)]) ?? false
            undone = try Bool.fetchOne(
                db, sql: "SELECT EXISTS(SELECT 1 \(ofJob) AND EXISTS(SELECT 1 FROM batches u WHERE u.source_batch = d.batch_id))",
                arguments: [StoredValues.blob(job)]
            ) ?? false
        }
        if !undone {
            if try unfinished(db).contains(where: { $0.importJob == job }) { return .pending }
            if try pending(db, job: job).untouchedCount > 0 { return .pending }
        }
        let state: ImportDefaultsStepState = reached ? .finished : .notNeeded
        try db.execute(
            sql: "UPDATE \(stepsTable) SET state = ? WHERE job_id = ? AND state = 'pending'", arguments: [state.rawValue, StoredValues.blob(job)]
        )
        return state
    }
}

extension GRDBCatalogStore: ImportDefaultsBaselineReading, ImportDefaultsTargetReading, ImportDefaultsStepStore {
    public func importDefaultsRecipes(for variants: [VariantID]) async throws -> [VariantID: Data] {
        // A catalog without the batch tables or the Reset-target column has no import-defaults step:
        // every Reset goes to the baseline.
        guard hasMetadataColumns, !variants.isEmpty else { return [:] }
        return try await read("read import-defaults steps") { db in
            guard try db.columns(in: "variants").contains(where: { $0.name == "baseline_revision" }) else { return [:] }
            var result: [VariantID: Data] = [:]
            var start = 0
            while start < variants.count {
                let slice = variants[start..<min(start + DevelopBatchLimits.readWindow, variants.count)]
                start += slice.count
                result.merge(try ImportDefaultsBaselineQueries.recipes(db, variants: slice)) { first, _ in first }
            }
            return result
        }
    }

    public func importDefaultsPending(importedBy job: JobID) async throws -> ImportDefaultsPending {
        try await read("read an import's pending defaults") { db in
            try ImportDefaultsTargetQueries.pending(db, job: job)
        }
    }

    public func unfinishedImportDefaults() async throws -> [UnfinishedImportDefaults] {
        guard hasMetadataColumns else { return [] }
        return try await read("read unfinished import-defaults steps") { db in try ImportDefaultsTargetQueries.unfinished(db) }
    }

    public func pendingImportDefaultsSteps() async throws -> [ImportDefaultsStepRequest] {
        try await read("read pending import-defaults steps") { db in try ImportDefaultsTargetQueries.pendingSteps(db) }
    }

    @discardableResult
    public func settleImportDefaultsStep(job: JobID) async throws -> ImportDefaultsStepState? {
        try await write("settle an import-defaults step") { db in try ImportDefaultsTargetQueries.settle(db, job: job) }
    }

    public func recordImportDefaultsStep(job: JobID, parts: ImportDefaultsParts) async throws {
        try await write("record an import-defaults step") { db in
            guard try db.tableExists(ImportDefaultsTargetQueries.stepsTable) else { return }
            try db.execute(
                sql: "INSERT INTO \(ImportDefaultsTargetQueries.stepsTable)(job_id, parts, state) VALUES(?, ?, 'pending') ON CONFLICT(job_id) DO NOTHING",
                arguments: [StoredValues.blob(job), parts.token]
            )
        }
    }
}

extension GRDBCatalogStore: ImportStatedLensReading {
    public func importStatedLensFields(among variants: [VariantID]) async throws -> [VariantID: ImportStatedLensFields] {
        guard hasMetadataColumns, !variants.isEmpty else { return [:] }
        return try await read("read lens fields stated at import") { db in
            var result: [VariantID: ImportStatedLensFields] = [:]
            let hasSidecars = try db.tableExists("sidecar_reads")
            var start = 0
            while start < variants.count {
                let window = Array(variants[start..<min(start + DevelopBatchLimits.readWindow, variants.count)])
                start += window.count
                let marks = Array(repeating: "?", count: window.count).joined(separator: ",")
                let arguments = StatementArguments(window.map { StoredValues.blob($0) })
                if hasSidecars {
                    // The sidecar's report: the names of the fields its baseline applied.
                    for row in try Row.fetchAll(db, sql: "SELECT variant_id, detail FROM sidecar_reads WHERE variant_id IN (\(marks))", arguments: arguments) {
                        guard let detail = try? CanonicalJSON.decode(SidecarReadReport.self, from: row["detail"] as Data) else { continue }
                        let variant: VariantID = try StoredValues.entityID(row["variant_id"], column: "variant_id")
                        var fields = result[variant] ?? ImportStatedLensFields()
                        if detail.applied.contains(ImportStatedLensFields.enableFieldName) { fields.enable = true }
                        if detail.applied.contains(ImportStatedLensFields.chromaticAberrationFieldName) { fields.chromaticAberration = true }
                        if fields != ImportStatedLensFields() { result[variant] = fields }
                    }
                }
                // The import's preset step: the rows its application applied.
                for row in try Row.fetchAll(
                    db,
                    sql: "SELECT h.variant_id, c.intent FROM history_events h JOIN commands c ON c.command_id = h.command_id "
                        + "WHERE h.variant_id IN (\(marks)) AND c.kind = 'develop.applyPreset' AND instr(CAST(c.intent AS TEXT), '\"importJob\":\"') > 0",
                    arguments: arguments
                ) {
                    guard let object = try? JSONSerialization.jsonObject(with: row["intent"] as Data) as? [String: Any],
                          let application = (object["patch"] as? [String: Any])?["applyPreset"] as? [String: Any],
                          let rows = application["appliedRowIDs"] as? [String]
                    else { continue }
                    let variant: VariantID = try StoredValues.entityID(row["variant_id"], column: "variant_id")
                    var fields = result[variant] ?? ImportStatedLensFields()
                    if rows.contains(ImportStatedLensFields.enableRowID) { fields.enable = true }
                    if rows.contains(ImportStatedLensFields.chromaticAberrationRowID) { fields.chromaticAberration = true }
                    if fields != ImportStatedLensFields() { result[variant] = fields }
                }
            }
            return result
        }
    }
}
