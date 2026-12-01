import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// Import jobs and items (migration v2; S03 brief sections 2 and 3). Every mutation is one
/// writer transaction on GRDB's serial writer queue, never on the main actor.
extension GRDBCatalogStore: ImportStore {
    /// Schema 2 (S03) and later carry the import tables; writes are still gated by the open mode.
    /// From schema 6 the `jobs` table also holds export jobs (S06), so every query and update
    /// here filters `kind = 'import'` (C6-2).
    public var importStore: (any ImportStore)? {
        (2...CatalogSchema.supportedWriterLevel).contains(Int64(summary.schemaVersion.rawValue)) ? self : nil
    }

    // MARK: Job lifecycle

    public func startImportJob(_ start: ImportJobStart) async throws {
        try await write("start import job") { db in
            let result = try CanonicalJSON.encode(["jobID": start.jobID.description])
            if try CommandLedger.replay(db, id: start.commandID, kind: ImportCommandKind.start, intent: start.intentBytes) != nil {
                return
            }
            let sequence = try CommandLedger.insert(
                db, id: start.commandID, kind: ImportCommandKind.start, intent: start.intentBytes, result: result
            )
            for root in start.roots {
                try db.execute(
                    sql: """
                        INSERT INTO source_roots(root_id, role, bookmark, read_only, volume_uuid, display_path, created_sequence)
                        VALUES(?, ?, ?, ?, ?, ?, ?)
                        """,
                    arguments: [
                        StoredValues.blob(root.rootID), root.role.rawValue, root.bookmark, root.readOnly ? 1 : 0,
                        root.volumeUUID, root.displayName, sequence.rawValue,
                    ]
                )
            }
            // S19d: the second copy's chosen folder (S06's `output_roots`, C19-8). One row per folder
            // across imports and exports: a row that exists is reused unchanged.
            if !start.outputRoots.isEmpty {
                guard try db.tableExists("output_roots") else {
                    throw PhotoError(.unsupportedOperation, safeDiagnostic: "this catalog cannot record a second-copy folder")
                }
                for root in start.outputRoots {
                    try db.execute(
                        sql: """
                            INSERT INTO output_roots(root_id, kind, source_root_id, bookmark, volume_uuid, display_name, created_sequence)
                            VALUES(?, 'chosenFolder', NULL, ?, ?, ?, ?) ON CONFLICT(root_id) DO NOTHING
                            """,
                        arguments: [StoredValues.blob(root.rootID), root.bookmark, root.volumeUUID, String(root.displayName.prefix(255)), sequence.rawValue]
                    )
                }
            }
            try db.execute(
                sql: """
                    INSERT INTO jobs(job_id, kind, state, generation, intent, intent_hash, priority, enqueue_sequence,
                                     start_command_id, error_code, retry_count, discovery_complete)
                    VALUES(?, 'import', 'discovering', 0, ?, ?, 0, ?, ?, NULL, 0, 0)
                    """,
                arguments: [
                    StoredValues.blob(start.jobID), start.intentBytes, StoredValues.blob(start.intentHash),
                    sequence.rawValue, StoredValues.blob(start.commandID),
                ]
            )
        }
    }

    public func appendDiscoveredItems(job: JobID, generation: Int64, items: [NewImportItem]) async throws -> Int {
        guard items.count <= ImportLimits.windowSize else {
            throw PhotoError(.invalidInput, safeDiagnostic: "at most \(ImportLimits.windowSize) discovered items per chunk")
        }
        let pairing = hasImportOptions
        return try await write("record discovered import items") { db in
            try ImportJobGuard.require(db, job: job, generation: generation, states: [.discovering])
            var next = try Int64.fetchOne(
                db, sql: "SELECT coalesce(max(ordinal) + 1, 0) FROM import_items WHERE job_id = ?",
                arguments: [StoredValues.blob(job)]
            ) ?? 0
            var inserted = 0
            for item in items {
                // S19d (schema 11): the pair key and phase of RAWs and companion candidates.
                try db.execute(
                    sql: pairing
                        ? """
                            INSERT INTO import_items(job_id, ordinal, relative_path, discovered_size, discovered_mtime_ns,
                                                     file_class, state, attempt, command_id, pair_key, phase)
                            VALUES(?, ?, ?, ?, ?, ?, 'pending', 0, ?, ?, ?)
                            ON CONFLICT(job_id, relative_path) DO NOTHING
                            """
                        : """
                            INSERT INTO import_items(job_id, ordinal, relative_path, discovered_size, discovered_mtime_ns,
                                                     file_class, state, attempt, command_id)
                            VALUES(?, ?, ?, ?, ?, ?, 'pending', 0, ?)
                            ON CONFLICT(job_id, relative_path) DO NOTHING
                            """,
                    arguments: StatementArguments([
                        StoredValues.blob(job), next.databaseValue, item.file.relativePath.databaseValue, item.file.byteLength.databaseValue,
                        item.file.modificationNanoseconds.databaseValue, item.file.fileClass.rawValue.databaseValue, StoredValues.blob(item.commandID),
                    ] + (pairing ? [item.pairKey.databaseValue, Int64(item.phase).databaseValue] : []))
                )
                if db.changesCount == 1 {
                    next += 1
                    inserted += 1
                }
            }
            return inserted
        }
    }

    public func finishDiscovery(job: JobID, generation: Int64) async throws {
        try await write("finish import discovery") { db in
            try db.execute(
                sql: """
                    UPDATE jobs SET state = 'running', discovery_complete = 1
                    WHERE job_id = ? AND kind = 'import' AND state = 'discovering' AND generation = ?
                    """,
                arguments: [StoredValues.blob(job), generation]
            )
            guard db.changesCount == 1 else {
                try ImportJobGuard.throwNotActive(db, job: job, generation: generation)
            }
        }
    }

    public func pendingItems(job: JobID, after ordinal: Int64?, limit: Int) async throws -> [PendingImportItem] {
        let window = min(max(limit, 1), ImportLimits.windowSize)
        return try await read("read pending import items") { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT ordinal, relative_path, discovered_size, discovered_mtime_ns, file_class, command_id, attempt,
                           destination_root_id, destination_relpath
                    FROM import_items
                    WHERE job_id = ? AND state = 'pending' AND ordinal > ?
                    ORDER BY ordinal LIMIT ?
                    """,
                arguments: [StoredValues.blob(job), ordinal ?? -1, window]
            )
            return try rows.map { row in
                guard let fileClass = ImportFileClass(rawValue: row["file_class"]) else {
                    throw PhotoError(.integrityFailure, safeDiagnostic: "unknown import file class")
                }
                let destinationRoot: DatabaseValue = row["destination_root_id"]
                return PendingImportItem(
                    ordinal: row["ordinal"], relativePath: row["relative_path"], discoveredSize: row["discovered_size"],
                    discoveredModificationNanoseconds: row["discovered_mtime_ns"], fileClass: fileClass,
                    commandID: try StoredValues.entityID(row["command_id"], column: "command_id"),
                    attempt: row["attempt"],
                    destinationRootID: try StoredValues.optionalEntityID(destinationRoot, column: "destination_root_id"),
                    destinationRelativePath: row["destination_relpath"]
                )
            }
        }
    }

    public func completeImportJob(job: JobID, generation: Int64, importDefaults: ImportDefaultsParts?) async throws {
        try await write("complete import job") { db in
            let pending = try Int.fetchOne(
                db, sql: "SELECT count(*) FROM import_items WHERE job_id = ? AND state = 'pending'",
                arguments: [StoredValues.blob(job)]
            ) ?? 0
            guard pending == 0 else {
                throw PhotoError(.invalidInput, safeDiagnostic: "import job still has \(pending) pending items")
            }
            try db.execute(
                sql: "UPDATE jobs SET state = 'completed' WHERE job_id = ? AND kind = 'import' AND state = 'running' AND generation = ?",
                arguments: [StoredValues.blob(job), generation]
            )
            guard db.changesCount == 1 else {
                try ImportJobGuard.throwNotActive(db, job: job, generation: generation)
            }
            // Batch B1-H (orchestrator rule 2026-10-11): the request for the import-defaults step is
            // durable with the completion, so a kill before the step's first commit cannot lose it.
            // Completed without asking (the preference is off now, e.g. at a Retry Failed): a fact an earlier
            // completion left pending is settled, so no step runs later from that fact's parts.
            try ImportDefaultsTargetQueries.recordAtCompletion(db, job: job, parts: importDefaults)
        }
    }

    public func cancelImportJob(_ command: ImportJobCommand) async throws -> ImportJobSummary {
        let intent = try CanonicalJSON.encode(["jobID": command.jobID.description])
        return try await write("cancel import job") { db in
            if try CommandLedger.replay(db, id: command.commandID, kind: ImportCommandKind.cancel, intent: intent) == nil {
                guard let state = try ImportJobGuard.state(db, job: command.jobID) else {
                    throw PhotoError(.invalidInput, safeDiagnostic: "no such import job")
                }
                if !state.state.isTerminal {
                    _ = try CommandLedger.insert(db, id: command.commandID, kind: ImportCommandKind.cancel, intent: intent, result: Data("{}".utf8))
                    // Terminal intent: bump the generation first so no registration can
                    // commit afterwards, then close every pending item.
                    try db.execute(
                        sql: "UPDATE jobs SET state = 'cancelled', generation = generation + 1 WHERE job_id = ? AND kind = 'import'",
                        arguments: [StoredValues.blob(command.jobID)]
                    )
                    // S19d: second copies of items that never finished are cancelled with them (a
                    // verified or failed row keeps its state).
                    if try db.tableExists("import_second_copies") {
                        try db.execute(
                            sql: """
                                UPDATE import_second_copies SET state = 'cancelled' WHERE job_id = ? AND state = 'pending'
                                  AND ordinal IN (SELECT ordinal FROM import_items WHERE job_id = ? AND state = 'pending')
                                """,
                            arguments: [StoredValues.blob(command.jobID), StoredValues.blob(command.jobID)]
                        )
                    }
                    try db.execute(
                        sql: "UPDATE import_items SET state = 'cancelled', outcome_code = 'cancelled' WHERE job_id = ? AND state = 'pending'",
                        arguments: [StoredValues.blob(command.jobID)]
                    )
                }
            }
            return try ImportJobQueries.summary(db, job: command.jobID).unwrapped()
        }
    }

    public func markInterruptedJobs(commandID: CommandID) async throws -> [JobID] {
        try await write("reconcile interrupted import jobs") { db in
            let blobs = try DatabaseValue.fetchAll(
                db, sql: "SELECT job_id FROM jobs WHERE kind = 'import' AND state IN ('discovering', 'running') ORDER BY enqueue_sequence"
            )
            let jobs: [JobID] = try blobs.map { try StoredValues.entityID($0, column: "job_id") }
            guard !jobs.isEmpty else { return [] }
            let intent = try CanonicalJSON.encode(["jobIDs": jobs.map(\.description)])
            if try CommandLedger.replay(db, id: commandID, kind: ImportCommandKind.reconcile, intent: intent) != nil {
                return jobs
            }
            _ = try CommandLedger.insert(db, id: commandID, kind: ImportCommandKind.reconcile, intent: intent, result: Data("{}".utf8))
            try db.execute(
                sql: "UPDATE jobs SET state = 'interrupted', generation = generation + 1 WHERE kind = 'import' AND state IN ('discovering', 'running')"
            )
            return jobs
        }
    }

    public func resumeImportJob(_ command: ImportJobCommand) async throws -> ImportJobSummary {
        let intent = try CanonicalJSON.encode(["jobID": command.jobID.description])
        return try await write("resume import job") { db in
            if try CommandLedger.replay(db, id: command.commandID, kind: ImportCommandKind.resume, intent: intent) == nil {
                guard try ImportJobGuard.state(db, job: command.jobID)?.state == .interrupted else {
                    throw PhotoError(.invalidInput, safeDiagnostic: "only an interrupted import job can be resumed")
                }
                _ = try CommandLedger.insert(db, id: command.commandID, kind: ImportCommandKind.resume, intent: intent, result: Data("{}".utf8))
                try db.execute(
                    sql: """
                        UPDATE jobs SET generation = generation + 1,
                               state = CASE discovery_complete WHEN 1 THEN 'running' ELSE 'discovering' END
                        WHERE job_id = ? AND kind = 'import' AND state = 'interrupted'
                        """,
                    arguments: [StoredValues.blob(command.jobID)]
                )
            }
            return try ImportJobQueries.summary(db, job: command.jobID).unwrapped()
        }
    }

    public func retryFailedItems(_ command: ImportJobCommand) async throws -> (summary: ImportJobSummary, retried: Int) {
        let intent = try CanonicalJSON.encode(["jobID": command.jobID.description])
        return try await write("retry failed import items") { db in
            var retried = 0
            if try CommandLedger.replay(db, id: command.commandID, kind: ImportCommandKind.retryFailed, intent: intent) == nil {
                guard let state = try ImportJobGuard.state(db, job: command.jobID)?.state, state.isTerminal else {
                    throw PhotoError(.invalidInput, safeDiagnostic: "retry needs a finished import job")
                }
                _ = try CommandLedger.insert(db, id: command.commandID, kind: ImportCommandKind.retryFailed, intent: intent, result: Data("{}".utf8))
                try db.execute(
                    sql: """
                        UPDATE import_items SET state = 'pending', attempt = attempt + 1, outcome_code = NULL, outcome_detail = NULL
                        WHERE job_id = ? AND state IN ('transferError', 'unavailable', 'failed')
                        """,
                    arguments: [StoredValues.blob(command.jobID)]
                )
                retried = db.changesCount
                if retried > 0 {
                    try db.execute(
                        sql: """
                            UPDATE jobs SET state = 'running', generation = generation + 1, retry_count = retry_count + 1
                            WHERE job_id = ? AND kind = 'import'
                            """,
                        arguments: [StoredValues.blob(command.jobID)]
                    )
                }
            }
            return (try ImportJobQueries.summary(db, job: command.jobID).unwrapped(), retried)
        }
    }

    // MARK: Reservations (WF-18: collisions resolved before any copy)

    public func reserveDestination(job: JobID, generation: Int64, ordinal: Int64, rootID: SourceRootID, relativePath: String) async throws -> Bool {
        guard ImportPaths.isSafeRelativePath(relativePath) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "unsafe destination path")
        }
        let key = ImportPaths.destinationKey(relativePath)
        return try await write("reserve import destination") { db in
            try ImportJobGuard.require(db, job: job, generation: generation, states: [.running])
            let holder = try Row.fetchOne(
                db, sql: "SELECT job_id, ordinal FROM import_items WHERE destination_root_id = ? AND destination_key = ?",
                arguments: [StoredValues.blob(rootID), key]
            )
            if let holder {
                let holderJob: JobID = try StoredValues.entityID(holder["job_id"], column: "job_id")
                let holderOrdinal: Int64 = holder["ordinal"]
                return holderJob == job && holderOrdinal == ordinal
            }
            try db.execute(
                sql: """
                    UPDATE import_items SET destination_root_id = ?, destination_relpath = ?, destination_key = ?
                    WHERE job_id = ? AND ordinal = ? AND state = 'pending'
                    """,
                arguments: [StoredValues.blob(rootID), relativePath, key, StoredValues.blob(job), ordinal]
            )
            guard db.changesCount == 1 else {
                throw PhotoError(.invalidInput, safeDiagnostic: "import item is not pending")
            }
            return true
        }
    }

    public func reservationHolder(rootID: SourceRootID, relativePath: String) async throws -> ReservationHolder? {
        let key = ImportPaths.destinationKey(relativePath)
        return try await read("read import reservation") { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT job_id, ordinal, state, source_hash FROM import_items WHERE destination_root_id = ? AND destination_key = ?",
                arguments: [StoredValues.blob(rootID), key]
            ) else { return nil }
            guard let state = ImportItemState(rawValue: row["state"]) else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "unknown import item state")
            }
            let hash: DatabaseValue = row["source_hash"]
            return ReservationHolder(
                jobID: try StoredValues.entityID(row["job_id"], column: "job_id"), ordinal: row["ordinal"], state: state,
                sourceHash: try StoredValues.optionalDigest(hash, column: "source_hash")
            )
        }
    }

    public func takeOverReservation(from holder: ReservationHolder, toJob job: JobID, generation: Int64, ordinal: Int64) async throws -> Bool {
        try await write("take over import reservation") { db in
            try ImportJobGuard.require(db, job: job, generation: generation, states: [.running])
            guard let row = try Row.fetchOne(
                db,
                sql: """
                    SELECT i.state, i.destination_root_id, i.destination_relpath, i.destination_key, j.state AS job_state
                    FROM import_items i JOIN jobs j ON j.job_id = i.job_id
                    WHERE i.job_id = ? AND i.ordinal = ?
                    """,
                arguments: [StoredValues.blob(holder.jobID), holder.ordinal]
            ) else { return false }
            let holderState: String = row["state"]
            let holderJobState: String = row["job_state"]
            // Never from an imported item (its file is a catalog original), nor from a
            // pending item of a job that may still run.
            guard holderState != ImportItemState.imported.rawValue,
                  !(holderState == ImportItemState.pending.rawValue && holderJobState != ImportJobState.cancelled.rawValue
                      && holderJobState != ImportJobState.completed.rawValue && holderJobState != ImportJobState.failed.rawValue),
                  let relpath = row["destination_relpath"] as String?, let key = row["destination_key"] as String?
            else { return false }
            let root: DatabaseValue = row["destination_root_id"]
            try db.execute(
                sql: """
                    UPDATE import_items SET destination_root_id = NULL, destination_relpath = NULL, destination_key = NULL
                    WHERE job_id = ? AND ordinal = ?
                    """,
                arguments: [StoredValues.blob(holder.jobID), holder.ordinal]
            )
            try db.execute(
                sql: """
                    UPDATE import_items SET destination_root_id = ?, destination_relpath = ?, destination_key = ?
                    WHERE job_id = ? AND ordinal = ? AND state = 'pending'
                    """,
                arguments: [root, relpath, key, StoredValues.blob(job), ordinal]
            )
            guard db.changesCount == 1 else {
                throw PhotoError(.invalidInput, safeDiagnostic: "import item is not pending")
            }
            return true
        }
    }

    public func clearReservation(job: JobID, generation: Int64, ordinal: Int64) async throws {
        try await write("clear import reservation") { db in
            try ImportJobGuard.require(db, job: job, generation: generation, states: [.running])
            try db.execute(
                sql: """
                    UPDATE import_items SET destination_root_id = NULL, destination_relpath = NULL, destination_key = NULL
                    WHERE job_id = ? AND ordinal = ? AND state = 'pending'
                    """,
                arguments: [StoredValues.blob(job), ordinal]
            )
        }
    }

    // MARK: Chunk commit and registration

    public func commitImportResults(job: JobID, generation: Int64, results: [ImportItemResult]) async throws -> [RegistrationAcknowledgement] {
        guard results.count <= ImportLimits.windowSize else {
            throw PhotoError(.invalidInput, safeDiagnostic: "at most \(ImportLimits.windowSize) results per chunk")
        }
        let barriers = self.barriers
        return try await write("commit import items") { db in
            // The same serialized acceptance path as cancel (document 17): nothing commits
            // once the job was cancelled or its generation changed.
            try ImportJobGuard.require(db, job: job, generation: generation, states: [.running])
            var acknowledgements: [RegistrationAcknowledgement] = []
            for result in results.sorted(by: { $0.ordinal < $1.ordinal }) {
                switch result {
                case .imported(let registration):
                    if let acknowledgement = try ImportRegistrationWriter.register(db, job: job, registration) {
                        acknowledgements.append(acknowledgement)
                    }
                case .outcome(let outcome):
                    try ImportRegistrationWriter.record(db, job: job, outcome)
                case .attachedSidecar(let attachment):
                    try ImportOptionsWriter.attach(db, job: job, attachment)
                }
            }
            // S19d I3: every row of the chunk written, before COMMIT (UI-test launches only).
            barriers?.reach(.i3)
            return acknowledgements
        }
    }

    // MARK: Duplicate and provenance lookups

    public func assetForLocation(key: SHA256Digest) async throws -> AssetID? {
        try await read("look up asset location") { db in
            try ImportJobQueries.assetID(db, sql: "SELECT asset_id FROM asset_locations WHERE location_key = ?", [StoredValues.blob(key)])
        }
    }

    public func assetImported(fromSourceLocation key: SHA256Digest, sourceHash: SHA256Digest) async throws -> AssetID? {
        try await read("look up imported source location") { db in
            try ImportJobQueries.assetID(
                db,
                sql: """
                    SELECT asset_id FROM import_items
                    WHERE source_location_key = ? AND state = 'imported' AND source_hash = ?
                    ORDER BY job_id, ordinal LIMIT 1
                    """,
                [StoredValues.blob(key), StoredValues.blob(sourceHash)]
            )
        }
    }

    public func hasImportedSourceLocation(key: SHA256Digest) async throws -> Bool {
        try await read("look up imported source location") { db in
            try Bool.fetchOne(
                db, sql: "SELECT EXISTS(SELECT 1 FROM import_items WHERE source_location_key = ? AND state = 'imported')",
                arguments: [StoredValues.blob(key)]
            ) ?? false
        }
    }

    public func hasFingerprintCandidate(byteLength: Int64, captureTime: Int64?) async throws -> Bool {
        try await read("duplicate prefilter") { db in
            try Bool.fetchOne(
                db, sql: "SELECT EXISTS(SELECT 1 FROM assets WHERE byte_length = ? AND capture_time IS ?)",
                arguments: [byteLength, captureTime]
            ) ?? false
        }
    }

    public func duplicateAsset(byteLength: Int64, captureTime: Int64?, sourceHash: SHA256Digest) async throws -> AssetID? {
        try await read("duplicate content check") { db in
            try ImportJobQueries.assetID(
                db,
                sql: """
                    SELECT asset_id FROM assets WHERE byte_length = ? AND capture_time IS ? AND source_hash = ?
                    ORDER BY asset_id LIMIT 1
                    """,
                [byteLength, captureTime, StoredValues.blob(sourceHash)]
            )
        }
    }

    // MARK: Summaries and report

    public func importJobSummary(job: JobID) async throws -> ImportJobSummary? {
        try await read("read import job") { db in try ImportJobQueries.summary(db, job: job) }
    }

    public func importJobIntent(job: JobID) async throws -> ImportJobIntent? {
        try await read("read import job intent") { db in try ImportJobQueries.intent(db, job: job) }
    }

    public func recentImportJobs(limit: Int) async throws -> [ImportJobSummary] {
        try await read("read recent import jobs") { db in
            let blobs = try DatabaseValue.fetchAll(
                db, sql: "SELECT job_id FROM jobs WHERE kind = 'import' ORDER BY enqueue_sequence DESC LIMIT ?",
                arguments: [max(1, limit)]
            )
            return try blobs.compactMap { blob in
                try ImportJobQueries.summary(db, job: try StoredValues.entityID(blob, column: "job_id"))
            }
        }
    }

    public func importReportRows(job: JobID, limit: Int) async throws -> [ImportReportRow] {
        let options = hasImportOptions
        return try await read("read import report") { db in
            // S19d: imported items are listed too when there is something to say about them (a
            // companion attached to its RAW, a note, a second copy that failed).
            let sql = options
                ? """
                    SELECT i.ordinal, i.relative_path, i.file_class, i.state, i.outcome_code, i.outcome_detail, i.options_note,
                           i.destination_relpath, c.state AS copy_state
                    FROM import_items i LEFT JOIN import_second_copies c ON c.job_id = i.job_id AND c.ordinal = i.ordinal
                    WHERE i.job_id = ? AND (i.state != 'imported' OR i.outcome_detail = 'attachedSidecar' OR i.options_note IS NOT NULL
                          OR c.state IN ('failed', 'pending') OR i.outcome_code = ?)
                    ORDER BY i.ordinal LIMIT ?
                    """
                : """
                    SELECT ordinal, relative_path, file_class, state, outcome_code, outcome_detail FROM import_items
                    WHERE job_id = ? AND (state != 'imported' OR outcome_code = ?) ORDER BY ordinal LIMIT ?
                    """
            // ADR-098 item 8: an imported Unsupported RAW is listed too, with why.
            let arguments: StatementArguments = [StoredValues.blob(job), ImportNoteCode.unsupportedRAW.rawValue, max(1, limit)]
            return try Row.fetchAll(db, sql: sql, arguments: arguments).map { row in
                guard let fileClass = ImportFileClass(rawValue: row["file_class"]), let state = ImportItemState(rawValue: row["state"]) else {
                    throw PhotoError(.integrityFailure, safeDiagnostic: "unknown import item class or state")
                }
                let copyState: String? = options ? row["copy_state"] : nil
                return ImportReportRow(
                    ordinal: row["ordinal"], relativePath: row["relative_path"], fileClass: fileClass, state: state,
                    outcomeCode: row["outcome_code"], outcomeDetail: row["outcome_detail"],
                    optionsNote: options ? row["options_note"] : nil, secondCopyState: copyState.flatMap(ImportSecondCopyState.init(rawValue:)),
                    destinationRelativePath: options ? row["destination_relpath"] : nil
                )
            }
        }
    }

    // MARK: Roots

    public func sourceRoot(id: SourceRootID) async throws -> SourceRootRecord? {
        try await read("read source root") { db in
            try ImportJobQueries.roots(db, where: "root_id = ?", [StoredValues.blob(id)]).first
        }
    }

    public func sourceRoots(role: SourceRootRole) async throws -> [SourceRootRecord] {
        try await read("read source roots") { db in
            try ImportJobQueries.roots(db, where: "role = ?", [role.rawValue])
        }
    }

    public func updateSourceRootBookmark(id: SourceRootID, bookmark: Data) async throws {
        try await write("refresh source root bookmark") { db in
            try db.execute(
                sql: "UPDATE source_roots SET bookmark = ? WHERE root_id = ?",
                arguments: [bookmark, StoredValues.blob(id)]
            )
        }
    }
}

/// Command kinds written by import (auditable ordering; document 17).
enum ImportCommandKind {
    static let start = "import.start"
    static let registerAsset = "import.registerAsset"
    static let cancel = "import.cancel"
    static let reconcile = "import.reconcile"
    static let resume = "import.resume"
    static let retryFailed = "import.retryFailed"
}

extension Optional where Wrapped == ImportJobSummary {
    func unwrapped() throws -> ImportJobSummary {
        guard let self else { throw PhotoError(.integrityFailure, safeDiagnostic: "import job row disappeared") }
        return self
    }
}
