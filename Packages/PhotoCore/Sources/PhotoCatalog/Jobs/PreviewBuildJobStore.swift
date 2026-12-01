import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// Command kinds of preview-build jobs (S07; the import/export pattern).
enum PreviewBuildCommandKind {
    static let create = "previewBuild.create"
    static let cancel = "previewBuild.cancel"
    static let pause = "previewBuild.pause"
    static let resume = "previewBuild.resume"
    static let retry = "previewBuild.retry"
}

/// Background preview-build job intents (migration v7; S07 brief section 3). Only intent is
/// persisted: the `jobs` row, its `preview_build_jobs` row and, for a frozen selection, its scope.
/// Progress is counted from the preview cache, never stored. Every mutation is one writer
/// transaction on GRDB's serial writer queue; a cancel bumps the generation first, so a later
/// completion at the old generation changes nothing (docs/17:31), and a cancelled job is never
/// resumed (docs/17:33).
extension GRDBCatalogStore: PreviewBuildStore {
    public var previewBuildStore: (any PreviewBuildStore)? {
        summary.schemaVersion.rawValue >= 7 ? self : nil
    }

    /// Batch B1-H (S19d × S07): the photos of an import job are the photos it added. A companion it
    /// attached (S19d: an `imported` item with its RAW's asset and `attachedSidecar`) names a photo
    /// that already has its own item (or its own, earlier job), so it is not built or counted again.
    static let previewScopeNotCompanion = "(i.outcome_detail IS NULL OR i.outcome_detail <> 'attachedSidecar')"

    static let previewJobColumns = """
        j.job_id, j.state, j.generation, j.intent, j.error_code, j.enqueue_sequence, p.scope_kind, p.import_job_id, p.scope_count,
        p.user_paused
        """

    static func previewSummary(_ row: Row) throws -> PreviewBuildJobSummary {
        guard let state = PreviewBuildJobState(rawValue: row["state"]) else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "unknown preview job state")
        }
        guard let scope = PreviewBuildScopeKind(rawValue: row["scope_kind"]) else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "unknown preview scope kind")
        }
        let intentBytes: Data = row["intent"]
        let intent = try CanonicalJSON.decode(PreviewBuildIntent.self, from: intentBytes)
        let count: Int64? = row["scope_count"]
        let paused: Int64 = row["user_paused"]
        return PreviewBuildJobSummary(
            jobID: try StoredValues.entityID(row["job_id"], column: "job_id"), state: state, generation: row["generation"], scope: scope,
            importJobID: try StoredValues.optionalEntityID(row["import_job_id"], column: "import_job_id"),
            selectionCount: count.map(Int.init), userPaused: paused == 1, errorCode: row["error_code"],
            enqueueSequence: row["enqueue_sequence"], intent: intent
        )
    }

    static func previewSummary(_ db: Database, job: JobID) throws -> PreviewBuildJobSummary? {
        try Row.fetchOne(
            db,
            sql: """
                SELECT \(previewJobColumns) FROM jobs j JOIN preview_build_jobs p ON p.job_id = j.job_id
                WHERE j.job_id = ? AND j.kind = 'previewBuild'
                """,
            arguments: [StoredValues.blob(job)]
        ).map(previewSummary)
    }

    static func requirePreviewSummary(_ db: Database, job: JobID) throws -> PreviewBuildJobSummary {
        guard let summary = try previewSummary(db, job: job) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "no such preview job")
        }
        return summary
    }

    // MARK: Create

    public func createPreviewBuildJob(_ request: PreviewBuildCreate) async throws -> PreviewBuildJobSummary {
        guard (2...65_536).contains(request.intentBytes.count) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "preview job intent is \(request.intentBytes.count) bytes")
        }
        let intent = request.intent
        switch intent.scope {
        case .importJob:
            guard intent.importJobID != nil, request.selection.isEmpty else {
                throw PhotoError(.invalidInput, safeDiagnostic: "an import-scope preview job names its import and no selection")
            }
        case .selection:
            guard intent.importJobID == nil, !request.selection.isEmpty, request.selection.count <= PreviewBuildLimits.maximumSelection,
                  Set(request.selection).count == request.selection.count
            else {
                throw PhotoError(.invalidInput, safeDiagnostic: "a selection scope holds 1…\(PreviewBuildLimits.maximumSelection) distinct photos")
            }
        }
        return try await write("create preview job") { db in
            if let recorded = try CommandLedger.replay(db, id: request.commandID, kind: PreviewBuildCommandKind.create, intent: request.intentBytes) {
                struct Recorded: Decodable { let jobID: JobID }
                let job = try CanonicalJSON.decode(Recorded.self, from: recorded.result).jobID
                return try Self.requirePreviewSummary(db, job: job)
            }
            if let importJob = intent.importJobID {
                guard try String.fetchOne(db, sql: "SELECT kind FROM jobs WHERE job_id = ?", arguments: [StoredValues.blob(importJob)]) == "import"
                else {
                    throw PhotoError(.invalidInput, safeDiagnostic: "the preview job's import is not in the catalog")
                }
                // One preview job per import: an existing one is returned as is (no second command).
                if let value = try DatabaseValue.fetchOne(
                    db, sql: "SELECT job_id FROM preview_build_jobs WHERE import_job_id = ?", arguments: [StoredValues.blob(importJob)]
                ) {
                    return try Self.requirePreviewSummary(db, job: try StoredValues.entityID(value, column: "job_id"))
                }
            }
            let result = try CanonicalJSON.encode(["jobID": intent.jobID.description])
            let sequence = try CommandLedger.insert(
                db, id: request.commandID, kind: PreviewBuildCommandKind.create, intent: request.intentBytes, result: result
            )
            // `jobs.kind` is an open, bounded token from v6 (S06); the store validates what it writes.
            try JobKindName.validate(JobKindName.previewBuild)
            try db.execute(
                sql: """
                    INSERT INTO jobs(job_id, kind, state, generation, intent, intent_hash, priority, enqueue_sequence,
                                     start_command_id, error_code, retry_count, discovery_complete)
                    VALUES(?, ?, 'queued', 0, ?, ?, ?, ?, ?, NULL, 0, 1)
                    """,
                arguments: [
                    StoredValues.blob(intent.jobID), JobKindName.previewBuild, request.intentBytes, StoredValues.blob(request.intentHash),
                    PreviewBuildLimits.jobPriority, sequence.rawValue, StoredValues.blob(request.commandID),
                ]
            )
            try db.execute(
                sql: "INSERT INTO preview_build_jobs(job_id, scope_kind, import_job_id, scope_count, user_paused) VALUES(?, ?, ?, ?, 0)",
                arguments: [
                    StoredValues.blob(intent.jobID), intent.scope.rawValue, intent.importJobID.map { StoredValues.blob($0) },
                    intent.scope == .selection ? Int64(request.selection.count) : nil,
                ]
            )
            for (ordinal, variant) in request.selection.enumerated() {
                try db.execute(
                    sql: "INSERT INTO preview_build_scope(job_id, ordinal, variant_id) VALUES(?, ?, ?)",
                    arguments: [StoredValues.blob(intent.jobID), Int64(ordinal), StoredValues.blob(variant)]
                )
            }
            return try Self.requirePreviewSummary(db, job: intent.jobID)
        }
    }

    // MARK: Queries

    public func previewBuildJob(_ job: JobID) async throws -> PreviewBuildJobSummary? {
        try await read("read preview job") { db in try Self.previewSummary(db, job: job) }
    }

    public func previewBuildJob(forImport importJob: JobID) async throws -> PreviewBuildJobSummary? {
        try await read("read preview job of an import") { db in
            guard let value = try DatabaseValue.fetchOne(
                db, sql: "SELECT job_id FROM preview_build_jobs WHERE import_job_id = ?", arguments: [StoredValues.blob(importJob)]
            ) else { return nil }
            return try Self.previewSummary(db, job: try StoredValues.entityID(value, column: "job_id"))
        }
    }

    public func previewBuildJobs(states: Set<PreviewBuildJobState>, limit: Int) async throws -> [PreviewBuildJobSummary] {
        let names = states.map(\.rawValue).sorted()
        guard !names.isEmpty else { return [] }
        let placeholders = Array(repeating: "?", count: names.count).joined(separator: ",")
        let bounded = min(max(limit, 1), 1000)
        return try await read("read preview jobs") { db in
            var arguments = StatementArguments(names)
            arguments += [Int64(bounded)]
            return try Row.fetchAll(
                db,
                sql: """
                    SELECT \(Self.previewJobColumns) FROM jobs j JOIN preview_build_jobs p ON p.job_id = j.job_id
                    WHERE j.kind = 'previewBuild' AND j.state IN (\(placeholders)) ORDER BY j.enqueue_sequence LIMIT ?
                    """,
                arguments: arguments
            ).map(Self.previewSummary)
        }
    }

    public func previewScope(job: JobID, after cursor: PreviewScopeEntry?, limit: Int) async throws -> [PreviewScopeEntry] {
        let window = min(max(limit, 1), PreviewBuildLimits.windowSize)
        return try await read("read preview scope") { db in
            let summary = try Self.requirePreviewSummary(db, job: job)
            let rows: [Row]
            switch summary.scope {
            case .selection:
                rows = try Row.fetchAll(
                    db,
                    sql: "SELECT ordinal, variant_id FROM preview_build_scope WHERE job_id = ? AND ordinal > ? ORDER BY ordinal LIMIT ?",
                    arguments: [StoredValues.blob(job), cursor?.ordinal ?? -1, window]
                )
            case .importJob:
                guard let importJob = summary.importJobID else { return [] }
                let afterVariant = cursor.map { Data($0.variantID.networkOrderBytes) } ?? Data()
                rows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT i.ordinal AS ordinal, v.variant_id AS variant_id FROM import_items i
                        JOIN variants v ON v.asset_id = i.asset_id
                        WHERE i.job_id = ? AND i.state = 'imported' AND \(Self.previewScopeNotCompanion)
                              AND (i.ordinal > ? OR (i.ordinal = ? AND v.variant_id > ?))
                        ORDER BY i.ordinal, v.variant_id LIMIT ?
                        """,
                    arguments: [StoredValues.blob(importJob), cursor?.ordinal ?? -1, cursor?.ordinal ?? -1, afterVariant, window]
                )
            }
            return try rows.map { row in
                PreviewScopeEntry(ordinal: row["ordinal"], variantID: try StoredValues.entityID(row["variant_id"], column: "variant_id"))
            }
        }
    }

    public func previewScopeCount(job: JobID) async throws -> Int {
        try await read("count preview scope") { db in
            let summary = try Self.requirePreviewSummary(db, job: job)
            switch summary.scope {
            case .selection:
                return summary.selectionCount ?? 0
            case .importJob:
                guard let importJob = summary.importJobID else { return 0 }
                return try Int.fetchOne(
                    db,
                    sql: """
                        SELECT count(*) FROM import_items i JOIN variants v ON v.asset_id = i.asset_id
                        WHERE i.job_id = ? AND i.state = 'imported' AND \(Self.previewScopeNotCompanion)
                        """,
                    arguments: [StoredValues.blob(importJob)]
                ) ?? 0
            }
        }
    }

    public func previewScopeIsOpen(job: JobID) async throws -> Bool {
        try await read("read preview scope state") { db in
            let summary = try Self.requirePreviewSummary(db, job: job)
            guard summary.scope == .importJob, let importJob = summary.importJobID else { return false }
            let state = try String.fetchOne(
                db, sql: "SELECT state FROM jobs WHERE job_id = ? AND kind = 'import'", arguments: [StoredValues.blob(importJob)]
            )
            return state == "discovering" || state == "running"
        }
    }

    // MARK: Runner transitions (system transitions: no command)

    public func beginPreviewBuildJob(_ job: JobID) async throws -> Int64 {
        try await write("begin preview job") { db in
            try db.execute(
                sql: """
                    UPDATE jobs SET state = 'running'
                    WHERE job_id = ? AND kind = 'previewBuild' AND state IN ('queued','interrupted','running')
                    """,
                arguments: [StoredValues.blob(job)]
            )
            guard db.changesCount == 1, let summary = try Self.previewSummary(db, job: job) else {
                throw PhotoError(.invalidInput, safeDiagnostic: "the preview job cannot run (cancelled, completed or stopped)")
            }
            return summary.generation
        }
    }

    public func completePreviewBuildJob(_ job: JobID, generation: Int64) async throws -> Bool {
        try await write("complete preview job") { db in
            try db.execute(
                sql: """
                    UPDATE jobs SET state = 'completed', error_code = NULL
                    WHERE job_id = ? AND kind = 'previewBuild' AND state = 'running' AND generation = ?
                    """,
                arguments: [StoredValues.blob(job), generation]
            )
            return db.changesCount == 1
        }
    }

    public func stopPreviewBuildJob(_ job: JobID, generation: Int64, code: String) async throws -> Bool {
        try await write("stop preview job") { db in
            try db.execute(
                sql: """
                    UPDATE jobs SET state = 'failed', error_code = ?
                    WHERE job_id = ? AND kind = 'previewBuild' AND state = 'running' AND generation = ?
                    """,
                arguments: [String(code.prefix(64)), StoredValues.blob(job), generation]
            )
            return db.changesCount == 1
        }
    }

    /// More scope arrived (a resumed import committed chunks) after the job completed:
    /// `completed` → `queued`, generation + 1. A cancelled job stays cancelled.
    public func reopenPreviewBuildJob(_ job: JobID) async throws -> Bool {
        try await write("reopen preview job") { db in
            try db.execute(
                sql: "UPDATE jobs SET state = 'queued', generation = generation + 1 WHERE job_id = ? AND kind = 'previewBuild' AND state = 'completed'",
                arguments: [StoredValues.blob(job)]
            )
            return db.changesCount == 1
        }
    }

    public func interruptPreviewBuildJobs() async throws -> [JobID] {
        try await write("interrupt preview jobs") { db in
            let values = try DatabaseValue.fetchAll(
                db, sql: "SELECT job_id FROM jobs WHERE kind = 'previewBuild' AND state IN ('queued','running') ORDER BY enqueue_sequence"
            )
            let jobs: [JobID] = try values.map { try StoredValues.entityID($0, column: "job_id") }
            guard !jobs.isEmpty else { return [] }
            try db.execute(
                sql: "UPDATE jobs SET state = 'interrupted', generation = generation + 1 WHERE kind = 'previewBuild' AND state IN ('queued','running')"
            )
            return jobs
        }
    }

    // MARK: User commands

    public func cancelPreviewBuildJob(_ command: PreviewBuildCommand) async throws -> PreviewBuildJobSummary {
        let intent = try CanonicalJSON.encode(["jobID": command.jobID.description])
        return try await write("cancel preview job") { db in
            if try CommandLedger.replay(db, id: command.commandID, kind: PreviewBuildCommandKind.cancel, intent: intent) == nil {
                let summary = try Self.requirePreviewSummary(db, job: command.jobID)
                if !summary.state.isTerminal {
                    _ = try CommandLedger.insert(db, id: command.commandID, kind: PreviewBuildCommandKind.cancel, intent: intent,
                                                 result: Data("{}".utf8))
                    try db.execute(
                        sql: "UPDATE jobs SET state = 'cancelled', generation = generation + 1 WHERE job_id = ? AND kind = 'previewBuild'",
                        arguments: [StoredValues.blob(command.jobID)]
                    )
                }
            }
            return try Self.requirePreviewSummary(db, job: command.jobID)
        }
    }

    public func setPreviewBuildPaused(_ command: PreviewBuildCommand, paused: Bool) async throws -> PreviewBuildJobSummary {
        let intent = try CanonicalJSON.encode(["jobID": command.jobID.description])
        let kind = paused ? PreviewBuildCommandKind.pause : PreviewBuildCommandKind.resume
        return try await write("pause preview job") { db in
            if try CommandLedger.replay(db, id: command.commandID, kind: kind, intent: intent) == nil {
                let summary = try Self.requirePreviewSummary(db, job: command.jobID)
                guard !summary.state.isTerminal else {
                    throw PhotoError(.invalidInput, safeDiagnostic: "preview job is \(summary.state.rawValue)")
                }
                if summary.userPaused != paused {
                    _ = try CommandLedger.insert(db, id: command.commandID, kind: kind, intent: intent, result: Data("{}".utf8))
                    try db.execute(
                        sql: "UPDATE preview_build_jobs SET user_paused = ? WHERE job_id = ?",
                        arguments: [paused ? 1 : 0, StoredValues.blob(command.jobID)]
                    )
                }
            }
            return try Self.requirePreviewSummary(db, job: command.jobID)
        }
    }

    public func retryPreviewBuildJob(_ command: PreviewBuildCommand) async throws -> PreviewBuildJobSummary {
        let intent = try CanonicalJSON.encode(["jobID": command.jobID.description])
        return try await write("retry preview job") { db in
            if try CommandLedger.replay(db, id: command.commandID, kind: PreviewBuildCommandKind.retry, intent: intent) == nil {
                guard try Self.requirePreviewSummary(db, job: command.jobID).state == .failed else {
                    throw PhotoError(.invalidInput, safeDiagnostic: "only a stopped preview job can be retried")
                }
                _ = try CommandLedger.insert(db, id: command.commandID, kind: PreviewBuildCommandKind.retry, intent: intent, result: Data("{}".utf8))
                try db.execute(
                    sql: """
                        UPDATE jobs SET state = 'queued', generation = generation + 1, retry_count = retry_count + 1, error_code = NULL
                        WHERE job_id = ? AND kind = 'previewBuild' AND state = 'failed'
                        """,
                    arguments: [StoredValues.blob(command.jobID)]
                )
            }
            return try Self.requirePreviewSummary(db, job: command.jobID)
        }
    }
}
