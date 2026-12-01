import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// S19d import options on schema 11 catalogs (migration v11; S19 brief sections 2.5, 5.1, 5.3–5.6).
/// Reads run on the reader pool; every write is part of an import writer transaction (the item's
/// commit chunk, or the second copy's reservation in its own transaction before any byte is
/// written) or a Library op chunk (`folder.syncMark`).
extension GRDBCatalogStore: ImportOptionsStore {
    var hasImportOptions: Bool { summary.schemaVersion.rawValue >= V11ImportOptionsSchema.version }

    public var importOptionsStore: (any ImportOptionsStore)? { hasImportOptions ? self : nil }

    public func pendingItems(job: JobID, afterPosition position: ImportItemPosition?, limit: Int) async throws -> [PendingImportItem] {
        guard hasImportOptions else {
            return try await pendingItems(job: job, after: position?.ordinal, limit: limit)
        }
        let window = min(max(limit, 1), ImportLimits.windowSize)
        let phase = position?.phase ?? 0
        let ordinal = position?.ordinal ?? -1
        return try await read("read pending import items") { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT ordinal, relative_path, discovered_size, discovered_mtime_ns, file_class, command_id, attempt,
                           destination_root_id, destination_relpath, phase, pair_key
                    FROM import_items
                    WHERE job_id = ? AND state = 'pending' AND (phase > ? OR (phase = ? AND ordinal > ?))
                    ORDER BY phase, ordinal LIMIT ?
                    """,
                arguments: [StoredValues.blob(job), phase, phase, ordinal, window]
            )
            return try rows.map { row in
                guard let fileClass = ImportFileClass(rawValue: row["file_class"]) else {
                    throw PhotoError(.integrityFailure, safeDiagnostic: "unknown import file class")
                }
                let destinationRoot: DatabaseValue = row["destination_root_id"]
                return PendingImportItem(
                    ordinal: row["ordinal"], relativePath: row["relative_path"], discoveredSize: row["discovered_size"],
                    discoveredModificationNanoseconds: row["discovered_mtime_ns"], fileClass: fileClass,
                    commandID: try StoredValues.entityID(row["command_id"], column: "command_id"), attempt: row["attempt"],
                    destinationRootID: try StoredValues.optionalEntityID(destinationRoot, column: "destination_root_id"),
                    destinationRelativePath: row["destination_relpath"], phase: Int(row["phase"] as Int64), pairKey: row["pair_key"]
                )
            }
        }
    }

    public func pairMembers(job: JobID, pairKey: String) async throws -> [ImportPairing.Member] {
        guard hasImportOptions else { return [] }
        return try await read("read import pair members") { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT ordinal, file_class, state, asset_id, matched_asset_id, destination_relpath FROM import_items
                    WHERE job_id = ? AND pair_key = ? ORDER BY ordinal LIMIT 64
                    """,
                arguments: [StoredValues.blob(job), pairKey]
            ).map { row in
                guard let fileClass = ImportFileClass(rawValue: row["file_class"]), let state = ImportItemState(rawValue: row["state"]) else {
                    throw PhotoError(.integrityFailure, safeDiagnostic: "unknown import item class or state")
                }
                return ImportPairing.Member(
                    ordinal: row["ordinal"], fileClass: fileClass, state: state,
                    assetID: try StoredValues.optionalEntityID(row["asset_id"], column: "asset_id"),
                    matchedAssetID: try StoredValues.optionalEntityID(row["matched_asset_id"], column: "matched_asset_id"),
                    destinationRelativePath: row["destination_relpath"]
                )
            }
        }
    }

    public func cataloguedRawSibling(rootID: SourceRootID, candidates: [String]) async throws -> AssetID? {
        guard !candidates.isEmpty else { return nil }
        return try await read("look up a catalogued RAW sibling") { db in
            for chunk in stride(from: 0, to: candidates.count, by: 64).map({ Array(candidates[$0..<min($0 + 64, candidates.count)]) }) {
                let marks = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
                var arguments: [(any DatabaseValueConvertible)?] = [StoredValues.blob(rootID)]
                for path in chunk { arguments.append(path) }
                if let asset = try ImportJobQueries.assetID(
                    db,
                    sql: "SELECT asset_id FROM asset_locations WHERE root_id = ? AND is_primary = 1 AND relative_path IN (\(marks)) ORDER BY relative_path LIMIT 1",
                    StatementArguments(arguments)
                ) { return asset }
            }
            return nil
        }
    }

    public func cataloguedRawSiblings(rootID: SourceRootID, candidates: [String]) async throws -> [CataloguedRawSibling] {
        guard !candidates.isEmpty else { return [] }
        return try await read("look up catalogued RAW siblings") { db in
            let removed = try db.tableExists("removed_variants")
                ? "EXISTS(SELECT 1 FROM variants v JOIN removed_variants x ON x.variant_id = v.variant_id WHERE v.asset_id = l.asset_id AND v.label = '')"
                : "0"
            var found: [CataloguedRawSibling] = []
            var seen: Set<AssetID> = []
            for chunk in stride(from: 0, to: candidates.count, by: 64).map({ Array(candidates[$0..<min($0 + 64, candidates.count)]) }) {
                let marks = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
                var arguments: [(any DatabaseValueConvertible)?] = [StoredValues.blob(rootID)]
                for path in chunk { arguments.append(path) }
                for row in try Row.fetchAll(
                    db,
                    sql: "SELECT l.asset_id, (\(removed)) AS removed FROM asset_locations l "
                        + "WHERE l.root_id = ? AND l.is_primary = 1 AND l.relative_path IN (\(marks)) ORDER BY l.relative_path",
                    arguments: StatementArguments(arguments)
                ) {
                    let asset: AssetID = try StoredValues.entityID(row["asset_id"], column: "asset_id")
                    if seen.insert(asset).inserted { found.append(CataloguedRawSibling(assetID: asset, removed: (row["removed"] as Int64) != 0)) }
                }
            }
            return found
        }
    }

    public func pairingFacts(of assets: [AssetID]) async throws -> [AssetID: ImportPairing.Facts] {
        guard !assets.isEmpty else { return [:] }
        return try await read("read pairing facts") { db in
            var result: [AssetID: ImportPairing.Facts] = [:]
            for chunk in stride(from: 0, to: assets.count, by: 64).map({ Array(assets[$0..<min($0 + 64, assets.count)]) }) {
                let marks = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
                for row in try Row.fetchAll(
                    db, sql: "SELECT asset_id, capture_time, json_extract(metadata, '$.model') AS model FROM assets WHERE asset_id IN (\(marks))",
                    arguments: StatementArguments(chunk.map { StoredValues.blob($0) })
                ) {
                    let asset: AssetID = try StoredValues.entityID(row["asset_id"], column: "asset_id")
                    result[asset] = ImportPairing.Facts(model: row["model"], captureTime: row["capture_time"])
                }
            }
            return result
        }
    }

    public func renamedCount(job: JobID) async throws -> Int {
        try await read("count renamed import items") { db in
            try Int.fetchOne(
                db,
                sql: """
                    SELECT count(*) FROM import_items WHERE job_id = ? AND destination_key IS NOT NULL
                      AND file_class IN ('raw', 'rendered') AND (outcome_detail IS NULL OR outcome_detail NOT IN ('attachedSidecar', 'copiedAlongside'))
                    """
                    + (self.hasImportOptions ? " AND phase = 0" : ""),
                arguments: [StoredValues.blob(job)]
            ) ?? 0
        }
    }

    public func secondCopyRoot(id: OutputRootID) async throws -> OutputRootRecord? {
        guard hasImportOptions else { return nil }
        return try await read("read the second copy's folder") { db in try ExportQueries.root(db, id: id) }
    }

    public func chosenOutputRoots() async throws -> [OutputRootRecord] {
        guard hasImportOptions else { return [] }
        return try await read("read chosen output folders") { db in
            try DatabaseValue.fetchAll(db, sql: "SELECT root_id FROM output_roots WHERE kind = 'chosenFolder' ORDER BY created_sequence")
                .compactMap { try ExportQueries.root(db, id: try StoredValues.entityID($0, column: "root_id")) }
        }
    }

    public func reserveSecondCopy(job: JobID, generation: Int64, ordinal: Int64, outputRootID: OutputRootID, relativePath: String) async throws -> Bool {
        guard hasImportOptions else {
            throw PhotoError(.unsupportedOperation, detail: .migrationRequiresBackup, safeDiagnostic: "this catalog cannot record second copies")
        }
        guard ImportPaths.isSafeRelativePath(relativePath) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "unsafe second-copy path")
        }
        let key = ImportPaths.destinationKey(relativePath)
        return try await write("reserve a second copy") { db in
            try ImportJobGuard.require(db, job: job, generation: generation, states: [.running])
            if let holder = try Row.fetchOne(
                db, sql: "SELECT job_id, ordinal FROM import_second_copies WHERE output_root_id = ? AND path_key = ?",
                arguments: [StoredValues.blob(outputRootID), key]
            ) {
                let holderJob: JobID = try StoredValues.entityID(holder["job_id"], column: "job_id")
                return holderJob == job && (holder["ordinal"] as Int64) == ordinal
            }
            if try Row.fetchOne(db, sql: "SELECT 1 FROM import_second_copies WHERE job_id = ? AND ordinal = ?", arguments: [StoredValues.blob(job), ordinal]) != nil {
                // The item holds another name already (a retry after a collision): moved here.
                try db.execute(
                    sql: "UPDATE import_second_copies SET relative_path = ?, path_key = ?, state = 'pending', verified_hash = NULL, error_code = NULL WHERE job_id = ? AND ordinal = ?",
                    arguments: [relativePath, key, StoredValues.blob(job), ordinal]
                )
                return true
            }
            try db.execute(
                sql: """
                    INSERT INTO import_second_copies(job_id, ordinal, output_root_id, relative_path, path_key, state)
                    VALUES(?, ?, ?, ?, ?, 'pending')
                    """,
                arguments: [StoredValues.blob(job), ordinal, StoredValues.blob(outputRootID), relativePath, key]
            )
            return true
        }
    }

    public func secondCopyReservation(job: JobID, ordinal: Int64) async throws -> SecondCopyReservation? {
        guard hasImportOptions else { return nil }
        return try await read("read a second copy") { db in
            guard let row = try Row.fetchOne(
                db, sql: "SELECT output_root_id, relative_path, state FROM import_second_copies WHERE job_id = ? AND ordinal = ?",
                arguments: [StoredValues.blob(job), ordinal]
            ), let state = ImportSecondCopyState(rawValue: row["state"]) else { return nil }
            return SecondCopyReservation(
                outputRootID: try StoredValues.entityID(row["output_root_id"], column: "output_root_id"), relativePath: row["relative_path"],
                state: state
            )
        }
    }

    public func assetForSidecarLocation(key: SHA256Digest) async throws -> AssetID? {
        guard hasImportOptions else { return nil }
        return try await read("look up a sidecar location") { db in
            try ImportJobQueries.assetID(db, sql: "SELECT asset_id FROM asset_sidecars WHERE location_key = ?", [StoredValues.blob(key)])
        }
    }

    public func copiedAlongsideEarlier(sourceLocation key: SHA256Digest, sourceHash: SHA256Digest?) async throws -> Bool {
        try await read("look up a file copied alongside") { db in
            try Bool.fetchOne(
                db,
                sql: """
                    SELECT EXISTS(SELECT 1 FROM import_items WHERE source_location_key = ? AND (? IS NULL OR source_hash = ?)
                                  AND state = 'unsupported' AND outcome_detail = 'copiedAlongside')
                    """,
                arguments: [StoredValues.blob(key), sourceHash.map { StoredValues.blob($0) } ?? .null, sourceHash.map { StoredValues.blob($0) } ?? .null]
            ) ?? false
        }
    }

    // MARK: Synchronize Folder reads

    public func cataloguedKeys(rootID: SourceRootID, among relativePaths: [String]) async throws -> Set<String> {
        guard !relativePaths.isEmpty else { return [] }
        let sidecars = hasImportOptions
        let wanted = Set(relativePaths.map(FolderSyncDiff.key))
        return try await read("look up catalogued paths") { db in
            // The contract compares NFC + case-folded keys (FolderSyncDiff.key): a file renamed only in
            // case or normalization outside the app is still the catalogued file, never a new one. SQL
            // cannot fold Unicode case, so the root's rows are read once (a cursor, one row at a time)
            // and folded here (batch B1-H: the earlier exact-spelling lookup missed such a file).
            var found: Set<String> = []
            let tables = sidecars ? ["asset_locations", "asset_sidecars"] : ["asset_locations"]
            for table in tables {
                let paths = try String.fetchCursor(db, sql: "SELECT relative_path FROM \(table) WHERE root_id = ?",
                                                   arguments: [StoredValues.blob(rootID)])
                while let path = try paths.next() {
                    let key = FolderSyncDiff.key(path)
                    if wanted.contains(key) { found.insert(key) }
                }
            }
            return found
        }
    }

    public func syncCatalogEntries(rootID: SourceRootID, folder: String, after: String?, limit: Int) async throws -> [FolderSyncDiff.CatalogEntry] {
        guard FolderPaths.isValidFolderPath(folder) else { return [] }
        let window = min(max(limit, 1), 500)
        let sidecars = hasImportOptions
        return try await read("read catalogued files of a folder") { db in
            let inside = FolderJournal.insideFolder("x.relative_path", folder)
            var arguments: [(any DatabaseValueConvertible)?] = []
            // Batch B1-H (decision 3): a photo removed from the catalog takes no part in Synchronize
            // Folder: its file (and its companions) is neither missing, changed nor restored. It stays
            // known (`cataloguedKeys`), so it is not offered again either.
            let notRemoved = try db.tableExists("removed_variants")
                ? " AND NOT EXISTS(SELECT 1 FROM variants rv JOIN removed_variants rx ON rx.variant_id = rv.variant_id"
                    + " WHERE rv.asset_id = x.asset_id AND rv.label = '')"
                : ""
            func base(_ table: String, _ select: String) -> String {
                "SELECT \(select) FROM \(table) x WHERE x.root_id = ? AND \(inside.sql) AND x.relative_path > ?\(notRemoved)"
            }
            // Primary locations with the asset's master variant; then sidecars.
            var sql = base(
                "asset_locations",
                """
                'location' AS kind, x.location_id AS id, x.asset_id, x.relative_path, x.verified_size, x.verified_mtime_ns, x.availability,
                (SELECT v.variant_id FROM variants v WHERE v.asset_id = x.asset_id AND v.label = '' ORDER BY v.variant_id LIMIT 1) AS variant_id
                """
            ) + " AND x.is_primary = 1"
            arguments.append(StoredValues.blob(rootID))
            for value in inside.arguments { arguments.append(value) }
            arguments.append(after ?? "")
            if sidecars {
                sql += " UNION ALL " + base(
                    "asset_sidecars",
                    """
                    'sidecar' AS kind, x.sidecar_id AS id, x.asset_id, x.relative_path, x.verified_size, x.verified_mtime_ns, x.availability,
                    (SELECT v.variant_id FROM variants v WHERE v.asset_id = x.asset_id AND v.label = '' ORDER BY v.variant_id LIMIT 1) AS variant_id
                    """
                )
                arguments.append(StoredValues.blob(rootID))
                for value in inside.arguments { arguments.append(value) }
                arguments.append(after ?? "")
            }
            sql += " ORDER BY relative_path, kind LIMIT ?"
            arguments.append(window)
            return try Row.fetchAll(db, sql: sql, arguments: StatementArguments(arguments)).compactMap { row in
                guard let availability = LocationAvailability(rawValue: row["availability"]),
                      let variant: VariantID = try StoredValues.optionalEntityID(row["variant_id"], column: "variant_id")
                else { return nil }
                let kind: String = row["kind"]
                let reference: FolderSyncDiff.CatalogEntry.Reference = kind == "sidecar"
                    ? .sidecar(try StoredValues.entityID(row["id"], column: "sidecar_id"))
                    : .location(try StoredValues.entityID(row["id"], column: "location_id"))
                return FolderSyncDiff.CatalogEntry(
                    reference: reference, assetID: try StoredValues.entityID(row["asset_id"], column: "asset_id"), variantID: variant,
                    relativePath: row["relative_path"], verifiedSize: try StoredValues.integer(row["verified_size"], column: "verified_size"),
                    verifiedModificationNanoseconds: row["verified_mtime_ns"], availability: availability
                )
            }
        }
    }

    public func sidecars(of assets: [AssetID]) async throws -> [AssetSidecarRecord] {
        guard hasImportOptions, !assets.isEmpty else { return [] }
        let bounded = Array(assets.prefix(256))
        return try await read("read asset sidecars") { db in
            let marks = Array(repeating: "?", count: bounded.count).joined(separator: ", ")
            return try Row.fetchAll(
                db,
                sql: """
                    SELECT sidecar_id, asset_id, kind, root_id, relative_path, verified_size, verified_hash, availability FROM asset_sidecars
                    WHERE asset_id IN (\(marks)) ORDER BY asset_id, relative_path
                    """,
                arguments: StatementArguments(bounded.map { StoredValues.blob($0) })
            ).compactMap { row in
                guard let kind = ImportSidecarKind(rawValue: row["kind"]), let availability = LocationAvailability(rawValue: row["availability"]) else {
                    return nil
                }
                return AssetSidecarRecord(
                    sidecarID: try StoredValues.entityID(row["sidecar_id"], column: "sidecar_id"),
                    assetID: try StoredValues.entityID(row["asset_id"], column: "asset_id"), kind: kind,
                    rootID: try StoredValues.entityID(row["root_id"], column: "root_id"), relativePath: row["relative_path"],
                    verifiedSize: try StoredValues.integer(row["verified_size"], column: "verified_size"),
                    verifiedHash: try StoredValues.digest(row["verified_hash"], column: "verified_hash"), availability: availability
                )
            }
        }
    }
}

// MARK: Writers inside the import chunk transaction

/// The rows S19d adds to an import chunk's transaction: a companion's sidecar, the metadata step,
/// second-copy outcomes and per-item notes. Each runs after the item's own registration rows.
enum ImportOptionsWriter {
    static func hasTables(_ db: Database) throws -> Bool {
        try db.tableExists("asset_sidecars")
    }

    /// `import.attachSidecar`: one `asset_sidecars` row for the RAW's asset and the item imported
    /// with `attachedSidecar`. A retry with the same command ID replays the recorded result.
    static func attach(_ db: Database, job: JobID, _ s: SidecarAttachment) throws {
        if try CommandLedger.replay(db, id: s.commandID, kind: SidecarAttachment.commandKind, intent: s.intentBytes) != nil { return }
        guard try hasTables(db) else {
            throw PhotoError(.unsupportedOperation, commandID: s.commandID, safeDiagnostic: "this catalog cannot record sidecars")
        }
        guard try String.fetchOne(
            db, sql: "SELECT state FROM import_items WHERE job_id = ? AND ordinal = ?", arguments: [StoredValues.blob(job), s.ordinal]
        ) == ImportItemState.pending.rawValue else {
            throw PhotoError(.invalidInput, commandID: s.commandID, safeDiagnostic: "import item is not pending")
        }
        guard try Int.fetchOne(db, sql: "SELECT count(*) FROM assets WHERE asset_id = ?", arguments: [StoredValues.blob(s.assetID)]) == 1 else {
            throw PhotoError(.invalidInput, commandID: s.commandID, safeDiagnostic: "the companion's RAW is not in the catalog")
        }
        // The same file seen again (already an asset location or a sidecar): already imported.
        let key = StoredValues.blob(s.facts.locationKey)
        if let existing = try ImportJobQueries.assetID(db, sql: "SELECT asset_id FROM asset_locations WHERE location_key = ?", [key])
            ?? ImportJobQueries.assetID(db, sql: "SELECT asset_id FROM asset_sidecars WHERE location_key = ?", [key]) {
            try ImportRegistrationWriter.record(db, job: job, ImportItemOutcome(
                ordinal: s.ordinal, state: .alreadyImported, code: nil, detail: "alreadyInCatalog", sourceHash: s.sourceHash,
                sourceLocationKey: s.sourceLocationKey, matchedAssetID: existing, secondCopy: s.secondCopy
            ))
            return
        }
        let sequence = try CommandLedger.insert(
            db, id: s.commandID, kind: SidecarAttachment.commandKind, intent: s.intentBytes,
            result: try CanonicalJSON.encode(["assetID": s.assetID.description, "sidecarID": s.sidecarID.description])
        )
        try db.execute(
            sql: """
                INSERT INTO asset_sidecars(sidecar_id, asset_id, kind, root_id, relative_path, location_key, volume_uuid, verified_size,
                    verified_mtime_ns, verified_hash, verified_sequence, availability, command_id)
                VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'available', ?)
                """,
            arguments: [
                StoredValues.blob(s.sidecarID), StoredValues.blob(s.assetID), s.kind.rawValue, StoredValues.blob(s.rootID), s.relativePath,
                key, s.facts.volumeUUID, s.facts.byteLength, s.facts.modificationNanoseconds, StoredValues.blob(s.sourceHash),
                sequence.rawValue, StoredValues.blob(s.commandID),
            ]
        )
        try db.execute(
            sql: """
                UPDATE import_items SET state = 'imported', asset_id = ?, source_hash = ?, source_location_key = ?,
                    outcome_code = NULL, outcome_detail = ?
                WHERE job_id = ? AND ordinal = ? AND state = 'pending'
                """,
            arguments: [
                StoredValues.blob(s.assetID), StoredValues.blob(s.sourceHash), StoredValues.blob(s.sourceLocationKey),
                ImportOutcomeDetail.attachedSidecar, StoredValues.blob(job), s.ordinal,
            ]
        )
        guard db.changesCount == 1 else {
            throw PhotoError(.integrityFailure, commandID: s.commandID, safeDiagnostic: "sidecar item update changed \(db.changesCount) rows")
        }
        if let copy = s.secondCopy { try recordSecondCopy(db, job: job, ordinal: s.ordinal, copy) }
    }

    /// The second copy's final state (`verified` with its hash, or `failed` with the code).
    static func recordSecondCopy(_ db: Database, job: JobID, ordinal: Int64, _ outcome: SecondCopyOutcome) throws {
        guard try hasTables(db) else { return }
        switch outcome {
        case .verified(let relativePath, let hash):
            try db.execute(
                sql: """
                    UPDATE import_second_copies SET state = 'verified', verified_hash = ?, error_code = NULL
                    WHERE job_id = ? AND ordinal = ? AND relative_path = ?
                    """,
                arguments: [StoredValues.blob(hash), StoredValues.blob(job), ordinal, relativePath]
            )
            guard db.changesCount == 1 else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "a verified second copy has no reservation")
            }
        case .failed(_, let code):
            try db.execute(
                sql: "UPDATE import_second_copies SET state = 'failed', verified_hash = NULL, error_code = ? WHERE job_id = ? AND ordinal = ?",
                arguments: [code, StoredValues.blob(job), ordinal]
            )
        }
    }

    static func recordNote(_ db: Database, job: JobID, ordinal: Int64, _ note: String?) throws {
        guard let note, try db.columns(in: "import_items").contains(where: { $0.name == "options_note" }) else { return }
        try db.execute(
            sql: "UPDATE import_items SET options_note = ? WHERE job_id = ? AND ordinal = ?",
            arguments: [String(note.prefix(256)), StoredValues.blob(job), ordinal]
        )
    }

    // MARK: Metadata step

    struct MetadataIntent: Encodable {
        let action = ImportMetadataStep.commandKind
        let base: RevisionID
        let createKeywords: [Draft]
        let event: HistoryEventID
        let expectedGeneration: Int64
        let job: JobID
        let label: String
        let newRevision: RevisionID
        let ordinal: Int64
        /// The canonical patch text (the strict codec's bytes), as `descriptive.set` records it.
        let patch: String
        let template: MetadataTemplateID?
        let templateVersion: Int?
        let variant: VariantID
    }

    struct Draft: Encodable {
        let id: KeywordID
        let name: String
        let parent: KeywordID?
    }

    /// "Import: Template …" on the variant's head (the baseline, or the preset step's revision):
    /// the template's fields, its live keywords and the typed keywords (created when missing, at
    /// the step's sequence, recorded in its intent) in one new descriptive set. Recipe bytes, flag,
    /// rating and label are copied (V46/V86). No step when the set would not change. Returns the
    /// item's note (template keywords deleted since the job started), or nil.
    static func applyMetadata(_ db: Database, _ step: ImportMetadataStep, variant: VariantID) throws -> String? {
        guard try DescriptiveSchema.isPresent(db) else { return nil }
        let head = try VariantHeadQuery.head(db, variant: variant)
        let baseHash = try DescriptiveSets.hash(db, revision: head.revision, variant: variant)
        let base = try DescriptiveSets.load(db, hash: baseHash)

        func liveKeyword(parent: KeywordID?, name: String) throws -> KeywordID? {
            let value = try DatabaseValue.fetchOne(
                db,
                sql: "SELECT keyword_id FROM keywords WHERE ifnull(parent_id, x'') = ifnull(?, x'') AND lookup = ? AND deleted_sequence IS NULL",
                arguments: [parent.map { StoredValues.blob($0) } ?? .null, KeywordName.lookup(name)]
            )
            return try value.map { try StoredValues.entityID($0, column: "keyword_id") }
        }

        var drafts: [KeywordDraft] = []
        var added: [KeywordID] = []
        for path in step.spec.keywords {
            var parent: KeywordID?
            for name in path {
                let lookup = KeywordName.lookup(name)
                if let existing = try liveKeyword(parent: parent, name: name) {
                    parent = existing
                } else if let drafted = drafts.first(where: { $0.parentID == parent && KeywordName.lookup($0.name) == lookup }) {
                    parent = drafted.id
                } else {
                    let draft = KeywordDraft(parentID: parent, name: name)
                    drafts.append(draft)
                    parent = draft.id
                }
            }
            if let parent { added.append(parent) }
        }
        var fields: [DescriptiveField: String] = [:]
        var dropped = 0
        if let template = step.spec.template {
            fields = try template.typedFields()
            for keyword in template.keywords {
                let live = try Bool.fetchOne(
                    db, sql: "SELECT deleted_sequence IS NULL FROM keywords WHERE keyword_id = ?", arguments: [StoredValues.blob(keyword)]
                ) ?? false
                if live { added.append(keyword) } else { dropped += 1 }
            }
        }
        let note = dropped > 0 ? "\(ImportOutcomeDetail.templateKeywordsDroppedPrefix)\(dropped)" : nil
        let unique = DescriptiveSet.canonicalOrder(added)
        guard !fields.isEmpty || !unique.isEmpty else { return note }
        let patch = try DescriptivePatch(set: fields, addKeywords: unique)
        let next = try base.applying(patch)
        guard next != base else { return note }

        guard let recipeRow = try Row.fetchOne(
            db, sql: "SELECT recipe, recipe_hash FROM revisions WHERE revision_id = ? AND variant_id = ?",
            arguments: [StoredValues.blob(head.revision), StoredValues.blob(variant)]
        ), case .blob(let recipe) = (recipeRow["recipe"] as DatabaseValue).storage else {
            throw PhotoError(.integrityFailure, commandID: step.commandID, safeDiagnostic: "the head revision of an imported photo is missing")
        }
        let recipeHash = try StoredValues.digest(recipeRow["recipe_hash"], column: "recipe_hash")
        let patchText = String(decoding: try DescriptiveSets.codec.encode(patch), as: UTF8.self)
        let label = step.spec.label
        let intent = try CanonicalJSON.encode(MetadataIntent(
            base: head.revision, createKeywords: drafts.map { Draft(id: $0.id, name: $0.name, parent: $0.parentID) }, event: step.historyEventID,
            expectedGeneration: head.generation.rawValue, job: step.jobID, label: label, newRevision: step.revisionID, ordinal: step.ordinal,
            patch: patchText, template: step.spec.template?.id, templateVersion: step.spec.template?.version, variant: variant
        ))
        let generation = try head.generation.next()
        let sequence = try CommandLedger.insert(db, id: step.commandID, kind: ImportMetadataStep.commandKind, intent: intent) { sequence in
            try CanonicalJSON.encode(EditCommandResult(
                revisionID: step.revisionID, generation: generation.rawValue, sequence: sequence.rawValue, recipeHash: recipeHash, osRawIdentity: nil
            ))
        }
        try KeywordRows.create(db, drafts, sequence: sequence, commandID: step.commandID)
        let setHash = try DescriptiveSets.store(db, next)
        let commit = RevisionCommit(
            commandID: step.commandID, kind: ImportMetadataStep.commandKind, intent: intent, variantID: variant, baseRevisionID: head.revision,
            expectedGeneration: head.generation, newRevisionID: step.revisionID, historyEventID: step.historyEventID, action: .metadata,
            label: label, recipe: recipe, recipeHash: recipeHash, artifacts: try RevisionWriter.artifacts(db, of: head.revision),
            metadata: try MetadataColumns.read(db, revision: head.revision, variant: variant), descriptive: .set(setHash)
        )
        let advanced = try RevisionWriter.insertAndAdvance(db, commit, sequence: sequence)
        guard advanced == generation else {
            throw PhotoError(.integrityFailure, commandID: step.commandID, safeDiagnostic: "head advanced to an unexpected generation")
        }
        return note
    }
}

// MARK: folder.syncMark

/// `folder.syncMark` (S19 brief 5.1 step 4): one chunk of Synchronize Folder's availability marks.
/// Its items are the assets' master variants; the marks (location or sidecar, before, after) are
/// in the chunk's intent. Only `availability` changes: no revision, recipe, rating, keyword or
/// membership (V91). Not an undo step.
enum SyncMarks {
    struct Intent: Decodable {
        struct Mark: Decodable {
            let item: Int
            let kind: String
            let id: UUID
            let before: LocationAvailability
            let after: LocationAvailability
        }

        let action: String
        let marks: [Mark]
    }

    static func plan(_ db: Database, _ chunk: LibraryOpChunk) throws -> LibraryOpTransactions.Plan {
        let intent: Intent
        do {
            intent = try JSONDecoder().decode(Intent.self, from: chunk.intent)
        } catch {
            throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "a sync-mark chunk's intent does not name its marks")
        }
        guard intent.action == LibraryOpKind.folderSyncMark, !intent.marks.isEmpty, intent.marks.count <= 4 * LibraryOpLimits.maximumChunkSize else {
            throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "a sync-mark chunk names no marks or too many")
        }
        let hasSidecars = try ImportOptionsWriter.hasTables(db)
        var updates: [(sql: String, id: UUID, after: LocationAvailability)] = []
        var items: [LibraryOpTransactions.PlannedItem] = []
        for target in chunk.targets {
            guard let asset = try ImportJobQueries.assetID(
                db, sql: "SELECT asset_id FROM variants WHERE variant_id = ?", [StoredValues.blob(target.variantID)]
            ) else {
                throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "a sync mark names a photo that is not in the catalog")
            }
            let marks = intent.marks.filter { $0.item == target.itemIndex }
            guard !marks.isEmpty else {
                throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "a sync-mark item has no mark")
            }
            var changed = false
            for mark in marks {
                let table: String
                let column: String
                switch mark.kind {
                case SyncMark.locationKind: (table, column) = ("asset_locations", "location_id")
                case SyncMark.sidecarKind where hasSidecars: (table, column) = ("asset_sidecars", "sidecar_id")
                default: throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "a sync mark of an unknown kind")
                }
                guard let current = try String.fetchOne(
                    db, sql: "SELECT availability FROM \(table) WHERE \(column) = ? AND asset_id = ?",
                    arguments: [ExportQueries.blob(mark.id), StoredValues.blob(asset)]
                ) else {
                    throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "a sync mark names a file of another photo")
                }
                if current != mark.after.rawValue {
                    changed = true
                    updates.append(("UPDATE \(table) SET availability = ? WHERE \(column) = ?", mark.id, mark.after))
                }
            }
            items.append(LibraryOpTransactions.PlannedItem(target: target, status: changed ? .applied : .unchanged, position: nil))
        }
        var plan = LibraryOpTransactions.Plan(outcome: nil, items: items, payload: chunk.header.payload)
        plan.apply = { db, _ in
            for update in updates {
                try db.execute(sql: update.sql, arguments: [update.after.rawValue, ExportQueries.blob(update.id)])
            }
        }
        return plan
    }
}
