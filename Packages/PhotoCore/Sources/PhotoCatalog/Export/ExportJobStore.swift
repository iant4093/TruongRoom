import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// Export jobs, items and output roots (migration v6; S06 brief section 2). Every mutation is
/// one writer transaction on GRDB's serial writer queue, never on the main actor. Output never
/// commits after a generation change (docs/17:31): the accept point is a compare-and-set on the
/// job's `state='running' AND generation=?` inside the item update.
extension GRDBCatalogStore: ExportStore {
    public var exportStore: (any ExportStore)? {
        summary.schemaVersion.rawValue >= 6 ? self : nil
    }

    // MARK: Enqueue and roots

    public func enqueueExport(_ request: ExportEnqueue) async throws -> ExportEnqueueResult {
        guard !request.items.isEmpty, request.items.count <= ExportLimits.maximumOutputsPerJob else {
            throw PhotoError(.invalidInput, safeDiagnostic: "an export job holds 1…\(ExportLimits.maximumOutputsPerJob) outputs")
        }
        guard (2...65_536).contains(request.intentBytes.count) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "export intent is \(request.intentBytes.count) bytes")
        }
        return try await write("enqueue export") { db in
            if let recorded = try CommandLedger.replay(db, id: request.commandID, kind: ExportCommandKind.enqueue, intent: request.intentBytes) {
                struct Recorded: Decodable { let jobID: JobID }
                let job = try CanonicalJSON.decode(Recorded.self, from: recorded.result).jobID
                return ExportEnqueueResult(summary: try ExportQueries.requireSummary(db, job: job), replayed: true)
            }
            let result = try CanonicalJSON.encode(["jobID": request.jobID.description])
            let sequence = try CommandLedger.insert(
                db, id: request.commandID, kind: ExportCommandKind.enqueue, intent: request.intentBytes, result: result
            )
            // The job's folders: the request's root (S06/S21a) plus S21d's further chosen folders.
            var newRoots: [NewOutputRoot] = request.newRoot.map { [$0] } ?? []
            if let root = request.newRoot, root.rootID != request.rootID {
                throw PhotoError(.invalidInput, safeDiagnostic: "the new output root is not the job's destination")
            }
            newRoots += request.additionalNewRoots
            for root in newRoots {
                try db.execute(
                    sql: """
                        INSERT INTO output_roots(root_id, kind, source_root_id, bookmark, volume_uuid, display_name, created_sequence)
                        VALUES(?, 'chosenFolder', NULL, ?, ?, ?, ?)
                        ON CONFLICT(root_id) DO UPDATE SET bookmark = excluded.bookmark WHERE output_roots.kind = 'chosenFolder'
                        """,
                    arguments: [StoredValues.blob(root.rootID), root.bookmark, root.volumeUUID, root.displayName, sequence.rawValue]
                )
            }
            // Every item's root must be recorded (and a revoked grant is never written into).
            var checkedRoots: Set<OutputRootID> = []
            for root in Set([request.rootID] + request.items.compactMap(\.outputRootID)) where !checkedRoots.contains(root) {
                guard let record = try ExportQueries.root(db, id: root) else {
                    throw PhotoError(.invalidInput, safeDiagnostic: "the export destination is not recorded in this catalog")
                }
                guard !record.isRevoked else {
                    throw PhotoError(.permissionDenied, safeDiagnostic: "write permission for an original's folder was revoked; grant it again")
                }
                checkedRoots.insert(root)
            }
            // `jobs.kind` is an open, bounded token from v6; the store validates what it writes.
            try JobKindName.validate(JobKindName.export)
            try db.execute(
                sql: """
                    INSERT INTO jobs(job_id, kind, state, generation, intent, intent_hash, priority, enqueue_sequence,
                                     start_command_id, error_code, retry_count, discovery_complete)
                    VALUES(?, ?, 'queued', 0, ?, ?, 0, ?, ?, NULL, 0, 1)
                    """,
                arguments: [
                    StoredValues.blob(request.jobID), JobKindName.export, request.intentBytes, StoredValues.blob(request.intentHash),
                    sequence.rawValue, StoredValues.blob(request.commandID),
                ]
            )
            // Names are allocated in item order (cross-configuration collisions get -2, -3 …).
            var assigned: [OutputRootID: Set<String>] = [:]
            for (index, plan) in request.items.enumerated() {
                let root = plan.outputRootID ?? request.rootID
                let location = ExportOutputLocation(rootID: root, subpath: plan.outputSubpath)
                if let subpath = location.subpath, !ExportDestinationSpec.isSafeSubpath(subpath) {
                    throw PhotoError(.invalidInput, safeDiagnostic: "an export subfolder is not a safe relative path")
                }
                let occupied = location == ExportOutputLocation(rootID: request.rootID, subpath: nil) && request.occupiedByLocation.byLocation[location] == nil
                    ? request.occupiedKeys : request.occupiedByLocation.keys(at: location)
                let allocated: (name: String, suffix: Int?, key: String)
                if plan.skipped {
                    // A skipped row reserves nothing (it is never written).
                    let name = OutputNaming.candidate(stem: plan.stem, suffix: 1, fileExtension: plan.fileExtension)
                    allocated = (name, nil, OutputNaming.collisionKey(name, subpath: location.subpath))
                } else {
                    allocated = try ExportQueries.allocateName(
                        db, root: root, stem: plan.stem, fileExtension: plan.fileExtension, occupied: occupied,
                        assigned: assigned[root] ?? [], startingAfter: nil, except: nil, subpath: location.subpath
                    )
                    assigned[root, default: []].insert(allocated.key)
                }
                try db.execute(
                    sql: """
                        INSERT INTO job_items(job_id, item_id, role, item_token, variant_id, revision_id, recipe_hash, source_hash,
                                              dependency_hash, config_index, settings_hash, output_root_id, output_subpath, output_name,
                                              output_key, name_suffix, state, attempt)
                        VALUES(?, ?, 'exportOutput', ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0)
                        """,
                    arguments: [
                        StoredValues.blob(request.jobID), Int64(index), ExportQueries.blob(plan.itemToken), StoredValues.blob(plan.variantID),
                        StoredValues.blob(plan.revisionID), StoredValues.blob(plan.recipeHash), StoredValues.blob(plan.sourceHash),
                        StoredValues.blob(plan.dependencyHash), Int64(plan.configIndex), StoredValues.blob(plan.settingsHash),
                        StoredValues.blob(root), location.subpath, allocated.name, ExportQueries.keyHash(allocated.key),
                        allocated.suffix.map { Int64($0) },
                        plan.skipped ? ExportItemState.skipped.rawValue : ExportItemState.pending.rawValue,
                    ]
                )
            }
            return ExportEnqueueResult(summary: try ExportQueries.requireSummary(db, job: request.jobID), replayed: false)
        }
    }

    public func outputRoot(id: OutputRootID) async throws -> OutputRootRecord? {
        try await read("read output root") { db in try ExportQueries.root(db, id: id) }
    }

    public func updateOutputRootBookmark(id: OutputRootID, bookmark: Data) async throws {
        try await write("refresh output root bookmark") { db in
            try db.execute(sql: "UPDATE output_roots SET bookmark = ? WHERE root_id = ?", arguments: [bookmark, StoredValues.blob(id)])
        }
    }

    public func reservedOutputKeys(root: OutputRootID, keys: [String]) async throws -> Set<String> {
        try await read("read export reservations") { db in
            var reserved: Set<String> = []
            for key in keys {
                if try ExportQueries.isReserved(db, root: root, key: key) { reserved.insert(key) }
            }
            return reserved
        }
    }

    // MARK: Runner

    public func nextQueuedExportJob() async throws -> JobID? {
        try await read("read next export job") { db in
            guard let value = try DatabaseValue.fetchOne(
                db, sql: "SELECT job_id FROM jobs WHERE kind = 'export' AND state = 'queued' ORDER BY enqueue_sequence LIMIT 1"
            ) else { return nil }
            return try StoredValues.entityID(value, column: "job_id")
        }
    }

    public func beginExportJob(_ job: JobID) async throws -> Int64 {
        try await write("begin export job") { db in
            try db.execute(
                sql: "UPDATE jobs SET state = 'running' WHERE job_id = ? AND kind = 'export' AND state = 'queued'",
                arguments: [StoredValues.blob(job)]
            )
            guard db.changesCount == 1, let state = try ExportQueries.jobState(db, job: job) else {
                throw PhotoError(.invalidInput, safeDiagnostic: "the export job is not queued")
            }
            return state.generation
        }
    }

    public func exportJobState(_ job: JobID) async throws -> (state: ExportJobState, generation: Int64)? {
        try await read("read export job state") { db in try ExportQueries.jobState(db, job: job) }
    }

    public func pendingExportItems(job: JobID, after itemID: Int64?, limit: Int) async throws -> [ExportItemRecord] {
        let window = min(max(limit, 1), ExportLimits.windowSize)
        return try await read("read pending export items") { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT \(ExportQueries.itemColumns) FROM job_items
                    WHERE job_id = ? AND state = 'pending' AND item_id > ? ORDER BY item_id LIMIT ?
                    """,
                arguments: [StoredValues.blob(job), itemID ?? -1, window]
            ).map(ExportQueries.item)
        }
    }

    public func acceptExportOutput(job: JobID, generation: Int64, itemID: Int64, attempt: Int, facts: ExportOutputFacts) async throws -> Bool {
        guard [8, 10, 16].contains(facts.bitDepth), facts.byteCount > 0, facts.width > 0, facts.height > 0 else {
            throw PhotoError(.invalidInput, safeDiagnostic: "export output facts are out of range")
        }
        return try await write("accept export output") { db in
            try db.execute(
                sql: """
                    UPDATE job_items SET state = 'promoting', output_hash = ?, output_bytes = ?, output_width = ?, output_height = ?,
                           output_bit_depth = ?, provenance = ?, outcome_code = NULL, outcome_detail = NULL
                    WHERE job_id = ? AND item_id = ? AND state = 'pending' AND attempt = ?
                      AND EXISTS(SELECT 1 FROM jobs WHERE job_id = ? AND kind = 'export' AND state = 'running' AND generation = ?)
                    """,
                arguments: [
                    StoredValues.blob(facts.outputHash), facts.byteCount, Int64(facts.width), Int64(facts.height), Int64(facts.bitDepth),
                    facts.provenance, StoredValues.blob(job), itemID, Int64(attempt), StoredValues.blob(job), generation,
                ]
            )
            return db.changesCount == 1
        }
    }

    public func reallocateExportName(job: JobID, itemID: Int64, occupiedKeys: Set<String>) async throws -> String {
        try await reallocateName(job: job, itemID: itemID) { _ in occupiedKeys }
    }

    public func reallocateExportName(job: JobID, itemID: Int64, occupied: ExportOccupiedNames) async throws -> String {
        try await reallocateName(job: job, itemID: itemID) { occupied.keys(at: $0) }
    }

    /// The next free suffix in the item's own folder (`occupiedAt` gives that folder's listing).
    private func reallocateName(job: JobID, itemID: Int64, occupiedAt: @escaping @Sendable (ExportOutputLocation) -> Set<String>) async throws -> String {
        try await write("reallocate export name") { db in
            guard let item = try ExportQueries.item(db, job: job, itemID: itemID) else {
                throw PhotoError(.invalidInput, safeDiagnostic: "no such export item")
            }
            guard item.state == .promoting || item.state == .pending else {
                throw PhotoError(.invalidInput, safeDiagnostic: "export item is \(item.state.rawValue); its name is final")
            }
            let base = ExportQueries.stem(of: item.outputName, suffix: item.nameSuffix)
            var occupied = occupiedAt(item.location)
            occupied.insert(OutputNaming.collisionKey(item.outputName))
            let allocated = try ExportQueries.allocateName(
                db, root: item.outputRootID, stem: base.stem, fileExtension: base.fileExtension, occupied: occupied, assigned: [],
                startingAfter: item.nameSuffix ?? 1, except: (job, itemID), subpath: item.outputSubpath
            )
            try db.execute(
                sql: "UPDATE job_items SET output_name = ?, output_key = ?, name_suffix = ? WHERE job_id = ? AND item_id = ?",
                arguments: [allocated.name, ExportQueries.keyHash(allocated.key), allocated.suffix.map { Int64($0) }, StoredValues.blob(job), itemID]
            )
            return allocated.name
        }
    }

    public func completeExportOutput(job: JobID, itemID: Int64, note: String?) async throws -> ExportItemRecord {
        try await write("complete export output") { db in
            try db.execute(
                sql: "UPDATE job_items SET state = 'succeeded', outcome_detail = ? WHERE job_id = ? AND item_id = ? AND state = 'promoting'",
                arguments: [note.map { String($0.prefix(512)) }, StoredValues.blob(job), itemID]
            )
            guard let item = try ExportQueries.item(db, job: job, itemID: itemID), item.state == .succeeded else {
                throw PhotoError(.invalidInput, safeDiagnostic: "export item is not promoting")
            }
            return item
        }
    }

    public func failPromotingItem(job: JobID, itemID: Int64, code: PhotoErrorCode, detail: String) async throws {
        try await write("fail promoting export item") { db in
            try db.execute(
                sql: """
                    UPDATE job_items SET state = 'failed', output_hash = NULL, output_bytes = NULL, output_width = NULL,
                           output_height = NULL, output_bit_depth = NULL, provenance = NULL, outcome_code = ?, outcome_detail = ?
                    WHERE job_id = ? AND item_id = ? AND state = 'promoting'
                    """,
                arguments: [code.rawValue, String(detail.prefix(512)), StoredValues.blob(job), itemID]
            )
        }
    }

    public func failExportItem(job: JobID, generation: Int64, itemID: Int64, attempt: Int, code: PhotoErrorCode, detail: String) async throws -> Bool {
        try await write("fail export item") { db in
            try db.execute(
                sql: """
                    UPDATE job_items SET state = 'failed', outcome_code = ?, outcome_detail = ?
                    WHERE job_id = ? AND item_id = ? AND state = 'pending' AND attempt = ?
                      AND EXISTS(SELECT 1 FROM jobs WHERE job_id = ? AND kind = 'export' AND state = 'running' AND generation = ?)
                    """,
                arguments: [code.rawValue, String(detail.prefix(512)), StoredValues.blob(job), itemID, Int64(attempt), StoredValues.blob(job), generation]
            )
            return db.changesCount == 1
        }
    }

    public func stopExportJob(job: JobID, generation: Int64, code: PhotoErrorCode) async throws -> ExportJobSummary {
        try await write("stop export job") { db in
            try db.execute(
                sql: "UPDATE jobs SET state = 'failed', error_code = ? WHERE job_id = ? AND kind = 'export' AND state = 'running' AND generation = ?",
                arguments: [code.rawValue, StoredValues.blob(job), generation]
            )
            return try ExportQueries.requireSummary(db, job: job)
        }
    }

    public func completeExportJob(job: JobID, generation: Int64) async throws -> ExportJobSummary {
        try await write("complete export job") { db in
            let open = try Int.fetchOne(
                db, sql: "SELECT count(*) FROM job_items WHERE job_id = ? AND state IN ('pending','promoting')", arguments: [StoredValues.blob(job)]
            ) ?? 0
            guard open == 0 else {
                throw PhotoError(.invalidInput, safeDiagnostic: "export job still has \(open) open items")
            }
            try db.execute(
                sql: "UPDATE jobs SET state = 'completed', error_code = NULL WHERE job_id = ? AND kind = 'export' AND state = 'running' AND generation = ?",
                arguments: [StoredValues.blob(job), generation]
            )
            return try ExportQueries.requireSummary(db, job: job)
        }
    }

    // MARK: Commands

    public func cancelExportJob(_ command: ExportJobCommand) async throws -> ExportJobSummary {
        try await closeJob(command, kind: ExportCommandKind.cancel, allowed: [.queued, .running, .interrupted, .failed])
    }

    public func discardExportJob(_ command: ExportJobCommand) async throws -> ExportJobSummary {
        try await closeJob(command, kind: ExportCommandKind.discard, allowed: [.queued, .interrupted, .failed])
    }

    /// Terminal intent: bump the generation first so no accept point can commit afterwards, then
    /// close every pending item. A `promoting` item (past SP7) completes on its own.
    private func closeJob(_ command: ExportJobCommand, kind: String, allowed: Set<ExportJobState>) async throws -> ExportJobSummary {
        let intent = try CanonicalJSON.encode(["jobID": command.jobID.description])
        return try await write("close export job") { db in
            if try CommandLedger.replay(db, id: command.commandID, kind: kind, intent: intent) == nil {
                guard let state = try ExportQueries.jobState(db, job: command.jobID) else {
                    throw PhotoError(.invalidInput, safeDiagnostic: "no such export job")
                }
                if allowed.contains(state.state) {
                    _ = try CommandLedger.insert(db, id: command.commandID, kind: kind, intent: intent, result: Data("{}".utf8))
                    try db.execute(
                        sql: "UPDATE jobs SET state = 'cancelled', generation = generation + 1 WHERE job_id = ?",
                        arguments: [StoredValues.blob(command.jobID)]
                    )
                    try db.execute(
                        sql: "UPDATE job_items SET state = 'cancelled', outcome_code = 'cancelled' WHERE job_id = ? AND state = 'pending'",
                        arguments: [StoredValues.blob(command.jobID)]
                    )
                } else if !state.state.isTerminal {
                    throw PhotoError(.invalidInput, safeDiagnostic: "export job is \(state.state.rawValue)")
                }
            }
            return try ExportQueries.requireSummary(db, job: command.jobID)
        }
    }

    public func retryExportJob(_ command: ExportJobCommand, occupiedKeys: Set<String>) async throws -> ExportJobSummary {
        try await retryJob(command) { _ in occupiedKeys }
    }

    public func retryExportJob(_ command: ExportJobCommand, occupied: ExportOccupiedNames) async throws -> ExportJobSummary {
        try await retryJob(command) { occupied.keys(at: $0) }
    }

    private func retryJob(_ command: ExportJobCommand, occupiedAt: @escaping @Sendable (ExportOutputLocation) -> Set<String>) async throws
        -> ExportJobSummary {
        let intent = try CanonicalJSON.encode(["jobID": command.jobID.description])
        return try await write("retry export job") { db in
            if try CommandLedger.replay(db, id: command.commandID, kind: ExportCommandKind.retry, intent: intent) == nil {
                guard let state = try ExportQueries.jobState(db, job: command.jobID),
                      [.failed, .cancelled, .completed].contains(state.state)
                else {
                    throw PhotoError(.invalidInput, safeDiagnostic: "retry needs a stopped, cancelled or finished export job")
                }
                _ = try CommandLedger.insert(db, id: command.commandID, kind: ExportCommandKind.retry, intent: intent, result: Data("{}".utf8))
                let rows = try Row.fetchAll(
                    db,
                    sql: "SELECT \(ExportQueries.itemColumns) FROM job_items WHERE job_id = ? AND state IN ('failed','cancelled') ORDER BY item_id",
                    arguments: [StoredValues.blob(command.jobID)]
                ).map(ExportQueries.item)
                for item in rows {
                    try GRDBCatalogStore.reopen(db, item, occupiedKeys: occupiedAt(item.location))
                }
                let pending = try Int.fetchOne(
                    db, sql: "SELECT count(*) FROM job_items WHERE job_id = ? AND state = 'pending'", arguments: [StoredValues.blob(command.jobID)]
                ) ?? 0
                if pending > 0 {
                    try db.execute(
                        sql: """
                            UPDATE jobs SET state = 'queued', generation = generation + 1, retry_count = retry_count + 1, error_code = NULL
                            WHERE job_id = ?
                            """,
                        arguments: [StoredValues.blob(command.jobID)]
                    )
                }
            }
            return try ExportQueries.requireSummary(db, job: command.jobID)
        }
    }

    public func retryExportItem(_ command: ExportJobCommand, itemID: Int64, occupiedKeys: Set<String>) async throws -> ExportJobSummary {
        try await retryItem(command, itemID: itemID) { _ in occupiedKeys }
    }

    public func retryExportItem(_ command: ExportJobCommand, itemID: Int64, occupied: ExportOccupiedNames) async throws -> ExportJobSummary {
        try await retryItem(command, itemID: itemID) { occupied.keys(at: $0) }
    }

    private func retryItem(_ command: ExportJobCommand, itemID: Int64, occupiedAt: @escaping @Sendable (ExportOutputLocation) -> Set<String>)
        async throws -> ExportJobSummary {
        let intent = try CanonicalJSON.encode(["itemID": String(itemID), "jobID": command.jobID.description])
        return try await write("retry export item") { db in
            if try CommandLedger.replay(db, id: command.commandID, kind: ExportCommandKind.retryItem, intent: intent) == nil {
                guard let item = try ExportQueries.item(db, job: command.jobID, itemID: itemID), item.state == .failed,
                      let state = try ExportQueries.jobState(db, job: command.jobID)
                else {
                    throw PhotoError(.invalidInput, safeDiagnostic: "only a failed export item can be retried")
                }
                _ = try CommandLedger.insert(db, id: command.commandID, kind: ExportCommandKind.retryItem, intent: intent, result: Data("{}".utf8))
                try GRDBCatalogStore.reopen(db, item, occupiedKeys: occupiedAt(item.location))
                if [.failed, .cancelled, .completed].contains(state.state) {
                    try db.execute(
                        sql: """
                            UPDATE jobs SET state = 'queued', generation = generation + 1, retry_count = retry_count + 1, error_code = NULL
                            WHERE job_id = ?
                            """,
                        arguments: [StoredValues.blob(command.jobID)]
                    )
                }
            }
            return try ExportQueries.requireSummary(db, job: command.jobID)
        }
    }

    /// A failed or cancelled item becomes `pending` with the next attempt. Its captured name is
    /// kept unless it now collides with a file in the listing or another item's reservation
    /// (S06 brief 2.4 "Retry": captured names kept unless they now collide).
    private static func reopen(_ db: Database, _ item: ExportItemRecord, occupiedKeys: Set<String>) throws {
        // S21d: the reservation key covers the item's subfolder; the listing holds plain names.
        let plainKey = OutputNaming.collisionKey(item.outputName)
        let key = OutputNaming.collisionKey(item.outputName, subpath: item.outputSubpath)
        var name = item.outputName
        var suffix = item.nameSuffix
        var finalKey = key
        let reservedElsewhere = try ExportQueries.isReserved(db, root: item.outputRootID, key: key, except: (item.jobID, item.itemID))
        if occupiedKeys.contains(plainKey) || reservedElsewhere {
            let base = ExportQueries.stem(of: item.outputName, suffix: item.nameSuffix)
            let allocated = try ExportQueries.allocateName(
                db, root: item.outputRootID, stem: base.stem, fileExtension: base.fileExtension, occupied: occupiedKeys.union([plainKey]),
                assigned: [], startingAfter: item.nameSuffix ?? 1, except: (item.jobID, item.itemID), subpath: item.outputSubpath
            )
            name = allocated.name
            suffix = allocated.suffix
            finalKey = allocated.key
        }
        try db.execute(
            sql: """
                UPDATE job_items SET state = 'pending', attempt = attempt + 1, outcome_code = NULL, outcome_detail = NULL,
                       output_name = ?, output_key = ?, name_suffix = ?
                WHERE job_id = ? AND item_id = ? AND state IN ('failed','cancelled')
                """,
            arguments: [name, ExportQueries.keyHash(finalKey), suffix.map { Int64($0) }, StoredValues.blob(item.jobID), item.itemID]
        )
    }

    public func markInterruptedExportJobs(commandID: CommandID) async throws -> [JobID] {
        try await write("reconcile interrupted export jobs") { db in
            let blobs = try DatabaseValue.fetchAll(
                db, sql: "SELECT job_id FROM jobs WHERE kind = 'export' AND state IN ('queued','running') ORDER BY enqueue_sequence"
            )
            let jobs: [JobID] = try blobs.map { try StoredValues.entityID($0, column: "job_id") }
            guard !jobs.isEmpty else { return [] }
            let intent = try CanonicalJSON.encode(["jobIDs": jobs.map(\.description)])
            if try CommandLedger.replay(db, id: commandID, kind: ExportCommandKind.reconcile, intent: intent) != nil {
                return jobs
            }
            _ = try CommandLedger.insert(db, id: commandID, kind: ExportCommandKind.reconcile, intent: intent, result: Data("{}".utf8))
            try db.execute(
                sql: "UPDATE jobs SET state = 'interrupted', generation = generation + 1 WHERE kind = 'export' AND state IN ('queued','running')"
            )
            return jobs
        }
    }

    public func resumeExportJob(_ command: ExportJobCommand) async throws -> ExportJobSummary {
        let intent = try CanonicalJSON.encode(["jobID": command.jobID.description])
        return try await write("resume export job") { db in
            if try CommandLedger.replay(db, id: command.commandID, kind: ExportCommandKind.resume, intent: intent) == nil {
                guard try ExportQueries.jobState(db, job: command.jobID)?.state == .interrupted else {
                    throw PhotoError(.invalidInput, safeDiagnostic: "only an interrupted export job can be resumed")
                }
                _ = try CommandLedger.insert(db, id: command.commandID, kind: ExportCommandKind.resume, intent: intent, result: Data("{}".utf8))
                try db.execute(
                    sql: "UPDATE jobs SET state = 'queued', generation = generation + 1 WHERE job_id = ? AND state = 'interrupted'",
                    arguments: [StoredValues.blob(command.jobID)]
                )
            }
            return try ExportQueries.requireSummary(db, job: command.jobID)
        }
    }

    // MARK: Reconciliation

    public func promotingExportItems() async throws -> [ExportItemRecord] {
        try await read("read promoting export items") { db in
            try Row.fetchAll(
                db, sql: "SELECT \(ExportQueries.itemColumns) FROM job_items WHERE state = 'promoting' ORDER BY job_id, item_id"
            ).map(ExportQueries.item)
        }
    }

    public func resolvePromotingItem(job: JobID, itemID: Int64, resolution: PromotingResolution) async throws {
        try await write("resolve promoting export item") { db in
            switch resolution {
            case .succeeded:
                try db.execute(
                    sql: "UPDATE job_items SET state = 'succeeded' WHERE job_id = ? AND item_id = ? AND state = 'promoting'",
                    arguments: [StoredValues.blob(job), itemID]
                )
            case .pending:
                // A fresh attempt: the old temporary (if any) is removed at Resume by its token.
                try db.execute(
                    sql: """
                        UPDATE job_items SET state = 'pending', attempt = attempt + 1, output_hash = NULL, output_bytes = NULL,
                               output_width = NULL, output_height = NULL, output_bit_depth = NULL, provenance = NULL
                        WHERE job_id = ? AND item_id = ? AND state = 'promoting'
                        """,
                    arguments: [StoredValues.blob(job), itemID]
                )
            }
        }
    }

    // MARK: Queries

    public func exportJobSummary(job: JobID) async throws -> ExportJobSummary? {
        try await read("read export job") { db in try ExportQueries.summary(db, job: job) }
    }

    public func recentExportJobs(limit: Int) async throws -> [ExportJobSummary] {
        try await read("read recent export jobs") { db in
            let blobs = try DatabaseValue.fetchAll(
                db, sql: "SELECT job_id FROM jobs WHERE kind = 'export' ORDER BY enqueue_sequence DESC LIMIT ?", arguments: [max(1, limit)]
            )
            return try blobs.compactMap { try ExportQueries.summary(db, job: try StoredValues.entityID($0, column: "job_id")) }
        }
    }

    public func exportItems(job: JobID, after itemID: Int64?, limit: Int) async throws -> [ExportItemRecord] {
        try await read("read export items") { db in
            try Row.fetchAll(
                db,
                sql: "SELECT \(ExportQueries.itemColumns) FROM job_items WHERE job_id = ? AND item_id > ? ORDER BY item_id LIMIT ?",
                arguments: [StoredValues.blob(job), itemID ?? -1, min(max(limit, 1), 1000)]
            ).map(ExportQueries.item)
        }
    }

    public func exportJobIntent(job: JobID) async throws -> ExportJobIntent? {
        try await read("read export job intent") { db in try ExportQueries.intent(db, job: job) }
    }

    public func frozenRecipe(revisionID: RevisionID, variantID: VariantID) async throws -> FrozenRecipe? {
        try await read("read frozen export recipe") { db in
            guard let row = try Row.fetchOne(
                db,
                sql: """
                    SELECT r.recipe, r.recipe_hash, v.asset_id FROM revisions r JOIN variants v ON v.variant_id = r.variant_id
                    WHERE r.revision_id = ? AND r.variant_id = ?
                    """,
                arguments: [StoredValues.blob(revisionID), StoredValues.blob(variantID)]
            ) else { return nil }
            let assetID: AssetID = try StoredValues.entityID(row["asset_id"], column: "asset_id")
            let bytes: Data = row["recipe"]
            var recipe: DevelopRecipe?
            var failure: PhotoError?
            do {
                recipe = try RevisionWriter.codec.decode(bytes, ownerAssetID: assetID, context: .read)
            } catch {
                failure = (error as Any) as? PhotoError ?? PhotoError(.integrityFailure, safeDiagnostic: "stored recipe could not be decoded")
            }
            return FrozenRecipe(
                revisionID: revisionID, variantID: variantID, assetID: assetID,
                recipeHash: try StoredValues.digest(row["recipe_hash"], column: "recipe_hash"), recipe: recipe, failure: failure
            )
        }
    }
}
