import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// Job state checks run first inside every import writer transaction.
enum ImportJobGuard {
    struct JobState {
        let state: ImportJobState
        let generation: Int64
    }

    static func state(_ db: Database, job: JobID) throws -> JobState? {
        guard let row = try Row.fetchOne(
            db, sql: "SELECT state, generation FROM jobs WHERE job_id = ? AND kind = 'import'", arguments: [StoredValues.blob(job)]
        ) else { return nil }
        guard let state = ImportJobState(rawValue: row["state"]) else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "unknown import job state")
        }
        return JobState(state: state, generation: row["generation"])
    }

    /// Requires the job to be in one of `states` at exactly `generation`.
    static func require(_ db: Database, job: JobID, generation: Int64, states: Set<ImportJobState>) throws {
        guard let current = try state(db, job: job) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "no such import job")
        }
        guard states.contains(current.state), current.generation == generation else {
            try throwNotActive(current, generation: generation)
        }
    }

    static func throwNotActive(_ db: Database, job: JobID, generation: Int64) throws -> Never {
        guard let current = try state(db, job: job) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "no such import job")
        }
        try throwNotActive(current, generation: generation)
    }

    /// Cancelled → `cancelled`; a changed generation → `staleGeneration`; otherwise the
    /// job is in a state that does not accept this step.
    static func throwNotActive(_ current: JobState, generation: Int64) throws -> Never {
        if current.state == .cancelled {
            throw PhotoError(.cancelled, safeDiagnostic: "import job was cancelled; nothing further commits")
        }
        if current.generation != generation {
            throw PhotoError(
                .staleGeneration, retryability: .permanent,
                safeDiagnostic: "import job generation is \(current.generation), not \(generation)"
            )
        }
        throw PhotoError(.invalidInput, safeDiagnostic: "import job is \(current.state.rawValue)")
    }
}

/// Read helpers shared by the import store's queries.
enum ImportJobQueries {
    static func assetID(_ db: Database, sql: String, _ arguments: StatementArguments) throws -> AssetID? {
        guard let value = try DatabaseValue.fetchOne(db, sql: sql, arguments: arguments), !value.isNull else { return nil }
        return try StoredValues.entityID(value, column: "asset_id")
    }

    static func intent(_ db: Database, job: JobID) throws -> ImportJobIntent? {
        guard let data = try Data.fetchOne(db, sql: "SELECT intent FROM jobs WHERE job_id = ? AND kind = 'import'", arguments: [StoredValues.blob(job)]) else {
            return nil
        }
        return try CanonicalJSON.decode(ImportJobIntent.self, from: data)
    }

    static func summary(_ db: Database, job: JobID) throws -> ImportJobSummary? {
        guard let row = try Row.fetchOne(
            db, sql: "SELECT state, generation, intent, discovery_complete FROM jobs WHERE job_id = ? AND kind = 'import'",
            arguments: [StoredValues.blob(job)]
        ) else { return nil }
        guard let state = ImportJobState(rawValue: row["state"]) else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "unknown import job state")
        }
        let intent = try CanonicalJSON.decode(ImportJobIntent.self, from: row["intent"])
        var counts: [ImportItemState: Int] = [:]
        for countRow in try Row.fetchAll(
            db, sql: "SELECT state, count(*) AS n FROM import_items WHERE job_id = ? GROUP BY state",
            arguments: [StoredValues.blob(job)]
        ) {
            guard let itemState = ImportItemState(rawValue: countRow["state"]) else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "unknown import item state")
            }
            let count: Int = countRow["n"]
            counts[itemState] = count
        }
        let cloned = try Int.fetchOne(
            db, sql: "SELECT count(*) FROM import_items WHERE job_id = ? AND state = 'imported' AND outcome_detail = 'cloned'",
            arguments: [StoredValues.blob(job)]
        ) ?? 0
        let discoveryComplete: Int = row["discovery_complete"]
        return ImportJobSummary(
            jobID: job, state: state, generation: row["generation"], mode: intent.mode,
            duplicatePolicy: intent.duplicatePolicy, discoveryComplete: discoveryComplete == 1,
            counts: ImportOutcomeCounts(byState: counts), sourceName: intent.sourceName, clonedCount: cloned
        )
    }

    static func roots(_ db: Database, where condition: String, _ arguments: StatementArguments) throws -> [SourceRootRecord] {
        try Row.fetchAll(
            db,
            sql: "SELECT root_id, role, bookmark, read_only, volume_uuid, display_path FROM source_roots WHERE \(condition) ORDER BY created_sequence",
            arguments: arguments
        ).map { row in
            guard let role = SourceRootRole(rawValue: row["role"]) else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "unknown source root role")
            }
            let readOnly: Int = row["read_only"]
            return SourceRootRecord(
                rootID: try StoredValues.entityID(row["root_id"], column: "root_id"), role: role, bookmark: row["bookmark"],
                readOnly: readOnly == 1, volumeUUID: row["volume_uuid"], displayName: row["display_path"]
            )
        }
    }
}

/// The registration transaction of one imported file (S03 brief section 3.3), run inside
/// the chunk's writer transaction: command, asset, primary location, Master variant,
/// baseline revision and history event, then the item update. A failure rolls the whole
/// chunk back.
enum ImportRegistrationWriter {
    /// Registers the file, or replays the recorded result when the command already exists.
    /// Returns nil when the location turned out to be in the catalog already (the item is
    /// then recorded as `alreadyImported` instead).
    static func register(_ db: Database, job: JobID, _ r: ImportRegistration) throws -> RegistrationAcknowledgement? {
        if let recorded = try CommandLedger.replay(db, id: r.commandID, kind: ImportCommandKind.registerAsset, intent: r.intentBytes) {
            let result = try CanonicalJSON.decode(ImportRegistrationResult.self, from: recorded.result)
            return RegistrationAcknowledgement(ordinal: r.ordinal, result: result, sequence: recorded.sequence, replayed: true)
        }
        let itemState = try String.fetchOne(
            db, sql: "SELECT state FROM import_items WHERE job_id = ? AND ordinal = ?",
            arguments: [StoredValues.blob(job), r.ordinal]
        )
        guard itemState == ImportItemState.pending.rawValue else {
            throw PhotoError(.invalidInput, commandID: r.commandID, safeDiagnostic: "import item is not pending")
        }
        // Two paths to one file (a hard link) or a location committed earlier in this chunk:
        // the same original seen again, never a second asset.
        if let existing = try ImportJobQueries.assetID(
            db, sql: "SELECT asset_id FROM asset_locations WHERE location_key = ?", [StoredValues.blob(r.locationFacts.locationKey)]
        ) {
            try record(db, job: job, ImportItemOutcome(
                ordinal: r.ordinal, state: .alreadyImported, code: nil, detail: "alreadyInCatalog",
                sourceHash: r.sourceHash, sourceLocationKey: r.sourceLocationKey, matchedAssetID: existing
            ))
            return nil
        }
        guard r.recipe.count >= RecipeEncoder.minimumByteCount, r.recipe.count <= RecipeEncoder.maximumByteCount else {
            throw PhotoError(.invalidInput, commandID: r.commandID, safeDiagnostic: "recipe size out of bounds")
        }
        // ADR-144 F1: a baseline pinned at import records the OS RAW identity with its command, as an edit's result does.
        let result = ImportRegistrationResult(
            assetID: r.assetID, variantID: r.variantID, revisionID: r.revisionID,
            osRawIdentity: r.intent.baselinePin != nil ? r.baselineProvenance?.osRawIdentity : nil
        )
        let sequence = try CommandLedger.insert(
            db, id: r.commandID, kind: ImportCommandKind.registerAsset, intent: r.intentBytes,
            result: try CanonicalJSON.encode(result)
        )
        let m = r.metadata
        try db.execute(
            sql: """
                INSERT INTO assets(asset_id, source_hash, byte_length, width, height, orientation, capture_time, metadata)
                VALUES(?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                StoredValues.blob(r.assetID), StoredValues.blob(r.sourceHash), r.locationFacts.byteLength, m.width, m.height,
                m.orientation, m.captureTime, r.metadataJSON,
            ]
        )
        try db.execute(
            sql: """
                INSERT INTO asset_locations(location_id, asset_id, root_id, relative_path, location_key, volume_uuid,
                    verified_size, verified_mtime_ns, verified_hash, verified_sequence, availability, is_primary)
                VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'available', 1)
                """,
            arguments: [
                StoredValues.blob(r.locationID), StoredValues.blob(r.assetID), StoredValues.blob(r.locationRootID),
                r.locationRelativePath, StoredValues.blob(r.locationFacts.locationKey), r.locationFacts.volumeUUID,
                r.locationFacts.byteLength, r.locationFacts.modificationNanoseconds, StoredValues.blob(r.sourceHash),
                sequence.rawValue,
            ]
        )
        // Master variant ('' label); its head revision row follows (deferred FK, document 30).
        try db.execute(
            sql: "INSERT INTO variants(variant_id, asset_id, head_revision, generation, label) VALUES(?, ?, ?, 0, '')",
            arguments: [StoredValues.blob(r.variantID), StoredValues.blob(r.assetID), StoredValues.blob(r.revisionID)]
        )
        // S19c: keywords the file declares become catalog keywords in the baseline revision's
        // descriptive set (S19 brief section 2.4). The file's title, caption, creator, copyright
        // and location stay in `assets.metadata`: they are the fallback, never copied into a set.
        // S22b: a sidecar's keywords win over the file's own (C22-10): its hierarchy when it has
        // one, else its flat names.
        let sidecar = r.sidecarRead
        if sidecar != nil, try !SidecarReadWriter.hasTables(db) {
            throw PhotoError(.unsupportedOperation, commandID: r.commandID, safeDiagnostic: "this catalog cannot record sidecar reads")
        }
        let baselineKeywords: [KeywordID]
        if let paths = sidecar?.metadata.keywordPaths {
            baselineKeywords = try ImportKeywords.resolvePaths(db, paths: paths, sequence: sequence)
        } else if let names = sidecar?.metadata.keywordNames {
            baselineKeywords = try ImportKeywords.resolve(db, names: names, sequence: sequence)
        } else {
            baselineKeywords = try ImportKeywords.resolve(db, names: m.embedded?.keywords ?? [], sequence: sequence)
        }
        // Batch B1-H (orchestrator decision 9): a sidecar's title, caption, creator and copyright are
        // explicit values of the baseline's descriptive set, with its keywords (sidecar beats embedded;
        // the import dialog's metadata step, a later revision, wins for the fields it states).
        let sidecarText = sidecar?.metadata.descriptive ?? [:]
        let baselineDescriptive = baselineKeywords.isEmpty && sidecarText.isEmpty
            ? nil : try DescriptiveSets.store(db, try DescriptiveSet(fields: sidecarText, keywords: baselineKeywords))
        var revisionArguments: [DatabaseValue] = [
            StoredValues.blob(r.revisionID), StoredValues.blob(r.variantID), StoredValues.blob(r.commandID),
            sequence.rawValue.databaseValue, Int64(BaselineRecipe.graphVersion).databaseValue,
            Int64(BaselineRecipe.schemaVersion).databaseValue, r.recipe.databaseValue, StoredValues.blob(r.recipeHash),
        ]
        if let baselineDescriptive { revisionArguments.append(StoredValues.blob(baselineDescriptive)) }
        // S22b: the sidecar's flag, rating and label are on the same baseline revision (S05a
        // columns); without a sidecar the baseline is unmarked (the column defaults).
        let marks = sidecar?.metadata.metadata
        if let marks {
            revisionArguments += [Int64(marks.pick.rawValue).databaseValue, Int64(marks.rating.stars).databaseValue, marks.colorLabel.rawValue.databaseValue]
        }
        // S22b: a sidecar's develop settings are already in `r.recipe` (a full recipe at its graph
        // version; ADR-144 F1: pinned to the photo's own decoder, as a first edit pins, when it was resolved).
        if let sidecar {
            guard DevelopRecipe.readableGraphVersions.contains(sidecar.recipeGraphVersion) else {
                throw PhotoError(.invalidInput, commandID: r.commandID, safeDiagnostic: "the sidecar baseline names an unknown graph version")
            }
            revisionArguments[4] = Int64(sidecar.recipeGraphVersion).databaseValue
        }
        try db.execute(
            sql: """
                INSERT INTO revisions(revision_id, variant_id, parent_revision, command_id, sequence, graph_version,
                    recipe_version, recipe, recipe_hash\(baselineDescriptive == nil ? "" : ", descriptive_hash")\(marks == nil ? "" : ", pick, rating, color_label"))
                VALUES(?, ?, NULL, ?, ?, ?, ?, ?, ?\(baselineDescriptive == nil ? "" : ", ?")\(marks == nil ? "" : ", ?, ?, ?"))
                """,
            arguments: StatementArguments(revisionArguments)
        )
        for keyword in baselineKeywords {
            try db.execute(
                sql: "INSERT INTO variant_keywords(variant_id, keyword_id) VALUES(?, ?)",
                arguments: [StoredValues.blob(r.variantID), StoredValues.blob(keyword)]
            )
        }
        // S20c (schema 11): the master's creation order and its baseline (C20-3, C20-4).
        try VariantRows.recordMasterOrigin(db, variant: r.variantID, baseline: r.revisionID, sequence: sequence)
        try db.execute(
            sql: """
                INSERT INTO history_events(event_id, variant_id, command_id, sequence, before_revision, after_revision, action, label)
                VALUES(?, ?, ?, ?, NULL, ?, 'import', ?)
                """,
            arguments: [
                StoredValues.blob(r.historyEventID), StoredValues.blob(r.variantID), StoredValues.blob(r.commandID),
                sequence.rawValue, StoredValues.blob(r.revisionID), sidecar?.baselineLabel ?? "Import",
            ]
        )
        try db.execute(
            sql: """
                UPDATE import_items SET state = 'imported', asset_id = ?, source_hash = ?, source_location_key = ?,
                    outcome_code = ?, outcome_detail = ?
                WHERE job_id = ? AND ordinal = ? AND state = 'pending'
                """,
            arguments: [
                StoredValues.blob(r.assetID), StoredValues.blob(r.sourceHash), StoredValues.blob(r.sourceLocationKey),
                r.noteCode?.rawValue, r.transferDetail, StoredValues.blob(job), r.ordinal,
            ]
        )
        guard db.changesCount == 1 else {
            throw PhotoError(.integrityFailure, commandID: r.commandID, safeDiagnostic: "import item update changed \(db.changesCount) rows")
        }
        // S22b: the sidecar's report and retained bytes, with the registration (one transaction:
        // a kill leaves the photo with its sidecar result or no photo at all).
        if let sidecar {
            try SidecarReadWriter.record(db, job: job, ordinal: r.ordinal, variant: r.variantID, command: r.commandID, sidecar)
        }
        // S19d: the options applied at import, each a normal history step after the baseline, in
        // the same transaction (a kill leaves the photo with all of them or none): the preset
        // ("Import: Preset …", base = the baseline, generation 0), then the metadata step on the
        // head the preset left. Then the second copy's outcome and the item's note.
        var note = r.optionsNote
        if let step = r.presetStep {
            guard step.baseRevisionID == r.revisionID, step.variantID == r.variantID, step.expectedGeneration.rawValue == 0 else {
                throw PhotoError(.invalidInput, commandID: r.commandID, safeDiagnostic: "the preset step is not based on the import baseline")
            }
            _ = try CommitEditTransaction.run(db, step)
        }
        if let step = r.metadataStep {
            guard step.ordinal == r.ordinal, step.jobID == job else {
                throw PhotoError(.invalidInput, commandID: r.commandID, safeDiagnostic: "the metadata step names another item")
            }
            if let dropped = try ImportOptionsWriter.applyMetadata(db, step, variant: r.variantID) {
                note = note.map { "\($0);\(dropped)" } ?? dropped
            }
        }
        if let copy = r.secondCopy { try ImportOptionsWriter.recordSecondCopy(db, job: job, ordinal: r.ordinal, copy) }
        try ImportOptionsWriter.recordNote(db, job: job, ordinal: r.ordinal, note)
        return RegistrationAcknowledgement(ordinal: r.ordinal, result: result, sequence: sequence, replayed: false)
    }

    // (S19c: ``ImportKeywords`` below resolves a file's keywords for the baseline revision.)

    /// Records a final non-imported outcome for a pending item. An item that already has a
    /// final state is left unchanged (idempotent re-commit).
    static func record(_ db: Database, job: JobID, _ o: ImportItemOutcome) throws {
        try db.execute(
            sql: """
                UPDATE import_items SET state = ?, outcome_code = ?, outcome_detail = ?,
                    source_hash = coalesce(?, source_hash), source_location_key = coalesce(?, source_location_key),
                    matched_asset_id = ?
                WHERE job_id = ? AND ordinal = ? AND state = 'pending'
                """,
            arguments: [
                o.state.rawValue, o.code, o.detail, o.sourceHash.map { StoredValues.blob($0) },
                o.sourceLocationKey.map { StoredValues.blob($0) }, o.matchedAssetID.map { StoredValues.blob($0) },
                StoredValues.blob(job), o.ordinal,
            ]
        )
        // S19d: an item that just got its final state records its second copy and note (an item
        // that already had one is unchanged, like its state).
        guard db.changesCount == 1 else { return }
        if let copy = o.secondCopy { try ImportOptionsWriter.recordSecondCopy(db, job: job, ordinal: o.ordinal, copy) }
        try ImportOptionsWriter.recordNote(db, job: job, ordinal: o.ordinal, o.optionsNote)
    }
}

/// S19c: the keywords a file declares, as catalog keywords of its import baseline. Each name
/// means the live **root** keyword with that lookup key, created at the registration's sequence
/// when there is none (a file's flat keyword list carries no hierarchy). A catalog without the
/// S19c tables imports no keywords.
enum ImportKeywords {
    static func resolve(_ db: Database, names: [String], sequence: CommandSequence) throws -> [KeywordID] {
        guard !names.isEmpty, try DescriptiveSchema.isPresent(db) else { return [] }
        var ids: [KeywordID] = []
        for name in names.prefix(DescriptiveSet.maximumKeywords) where KeywordName.isValid(name) {
            let lookup = KeywordName.lookup(name)
            let id: KeywordID
            if let existing = try DatabaseValue.fetchOne(
                db, sql: "SELECT keyword_id FROM keywords WHERE parent_id IS NULL AND lookup = ? AND deleted_sequence IS NULL", arguments: [lookup]
            ) {
                id = try StoredValues.entityID(existing, column: "keyword_id")
            } else {
                id = KeywordID()
                try KeywordRows.insert(
                    db, KeywordState(id: id, parentID: nil, attributes: KeywordAttributes(name: name), isDeleted: false), sequence: sequence
                )
            }
            if !ids.contains(id) { ids.append(id) }
        }
        return ids
    }
}
