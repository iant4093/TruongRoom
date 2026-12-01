import Foundation
import PhotoContracts
import PhotoDomain

/// The serial committer of durable edit commands (S05 brief section 2.2 step 2; document 12:
/// "Serialize catalog writes with bounded queues … apply backpressure rather than
/// accumulating unlimited volatile edits").
///
/// - FIFO, at most ``capacity`` commands catalog-wide (in flight included). Admission past it
///   is refused; the main actor shows "Saving… waiting for disk".
/// - Distinct gestures are never merged: each command is one revision or one head move.
/// - On any failure the queue **halts**: later commands were computed against the predicted
///   generation, so they stay pending and are not attempted. ``retry()`` resubmits from the
///   failed command with the same IDs and intent bytes (a command that did commit returns its
///   recorded outcome and creates no second revision); ``dropAll()`` discards them.
/// - Pause-only barriers (UI-test launches only): E1 before an edit's transaction; E3/U2/R1
///   after a COMMIT and before its acknowledgement is reported; B1/B3 the same around each
///   chunk of a batch (S05a).
/// - S05a: a batch (flags/ratings/labels, or a Library undo/redo of one; S04b: a decoder upgrade) is **one** queue entry
///   whose chunks run in order, each its own transaction. A failed chunk halts the queue with
///   the whole batch at its head; Retry runs it again, and chunks that did commit return their
///   recorded outcome (same IDs and intent bytes), so nothing is applied twice.
/// - S20b: a History-panel click (``HistoryMove``: k undo or redo steps) is one queue entry and
///   one transaction; H2 pauses after its COMMIT. Applying a snapshot is a revision command;
///   snapshot create, rename, update and delete move no head and report a
///   ``SnapshotCommandOutcome`` instead of a head acknowledgement, in the same FIFO order.
/// - S20a: a develop chunk (``DevelopBatchJob``: one chunk of a Paste, Sync or Reset, or one Auto
///   Tone item) is one queue entry. Its outcomes are computed outside the transaction by the
///   job's planner, then committed in one transaction (B1 before, B3 after the COMMIT, as for
///   S05a). **A develop batch never holds the queue**: its chunks are separate entries submitted
///   one at a time by the main actor, so the user's own edits are committed between chunks, and a
///   paused batch has nothing in the queue. A chunk acknowledged before a failure is not computed
///   again on Retry.
/// - The acknowledgement is reported only after the store returned, i.e. after COMMIT.
/// Its work runs on the store's own writer queue; the actor holds only small values.
public actor EditCommitter {
    public static let capacity = 16

    public enum Command: Sendable, Hashable {
        case revision(RevisionCommit)
        case headMove(HeadMove)
        /// S05a: every chunk of one `metadata.set` batch (≥1), in order.
        case metadataBatch([MetadataSetChunk])
        /// S05a: every chunk of one Library undo/redo of a batch (≥1), in order.
        case batchMove([BatchMoveChunk])
        /// S04b: every chunk of one decoder upgrade (≥1), in order (a batch: B1/B2/B3).
        case decoderUpgrade([DecoderUpgradeChunk])
        /// S19c: every chunk of one descriptive batch or keyword definition command (≥1), in order.
        case libraryBatch([LibraryBatchChunk])
        /// S20b: a click on a History-panel step (k undo or redo steps in one transaction).
        case historyMove(HistoryMove)
        /// S20b: applying a snapshot (a new revision copying its recipe).
        case snapshotApply(SnapshotApply)
        /// S20b: snapshot create, rename, update or delete (no head move).
        case snapshot(SnapshotCommand)
        /// S20a: every chunk of one develop batch submission (≥1), in order.
        case developBatch(DevelopBatchJob)

        /// The command (for a batch: its first chunk's command) the main actor tracks.
        public var commandID: CommandID {
            switch self {
            case .revision(let commit): commit.commandID
            case .headMove(let move): move.commandID
            case .metadataBatch(let chunks): chunks[0].commandID
            case .batchMove(let chunks): chunks[0].commandID
            case .decoderUpgrade(let chunks): chunks[0].commandID
            case .libraryBatch(let chunks): chunks[0].commandID
            case .historyMove(let move): move.commandID
            case .snapshotApply(let apply): apply.commandID
            case .snapshot(let command): command.commandID
            case .developBatch(let job): job.chunks[0].commandID
            }
        }

        public var isBatch: Bool {
            switch self {
            case .metadataBatch, .batchMove, .decoderUpgrade, .libraryBatch, .developBatch: true
            case .revision, .headMove, .historyMove, .snapshotApply, .snapshot: false
            }
        }
    }

    public typealias Report = @MainActor @Sendable (CommandID, Result<EditAcknowledgement, PhotoError>) -> Void
    /// S05a: a batch's outcome (every chunk's acknowledgement, in order), or the error of the
    /// first chunk that failed.
    public typealias BatchReport = @MainActor @Sendable (CommandID, Result<[BatchChunkAcknowledgement], PhotoError>) -> Void
    /// S20b: the outcome of a snapshot command that moved no head.
    public typealias SnapshotReport = @MainActor @Sendable (CommandID, Result<SnapshotCommandOutcome, PhotoError>) -> Void

    private let store: any EditStore
    private let batchStore: (any BatchStore)?
    private let descriptiveStore: (any DescriptiveStore)?
    private let historyStore: (any HistoryStore)?
    private let developStore: (any DevelopBatchStore)?
    private let barriers: (any FaultBarrierHook)?
    private let report: Report
    private let batchReport: BatchReport?
    private let snapshotReport: SnapshotReport?
    private var queue: [Command] = []
    private var halted = false
    private var running = false
    /// S20a: chunks of the batch at the head of the queue that are already committed (a Retry
    /// after a later chunk failed does not compute them again).
    private var developAcknowledged: [CommandID: BatchChunkAcknowledgement] = [:]

    public init(
        store: any EditStore, batchStore: (any BatchStore)? = nil, descriptiveStore: (any DescriptiveStore)? = nil,
        historyStore: (any HistoryStore)? = nil, developStore: (any DevelopBatchStore)? = nil,
        barriers: (any FaultBarrierHook)?, report: @escaping Report, batchReport: BatchReport? = nil, snapshotReport: SnapshotReport? = nil
    ) {
        self.store = store
        self.batchStore = batchStore
        self.descriptiveStore = descriptiveStore
        self.historyStore = historyStore
        self.developStore = developStore
        self.barriers = barriers
        self.report = report
        self.batchReport = batchReport
        self.snapshotReport = snapshotReport
    }

    public var pendingCount: Int { queue.count }
    public var isHalted: Bool { halted }

    /// S05b (brief section 5): the artifact hashes of commands still in memory (queued or in
    /// flight). The storage cleanup's mark includes them, so a promoted file a pending command
    /// will reference is never swept.
    public func activeArtifactHashes() -> Set<SHA256Digest> {
        var hashes = Set<SHA256Digest>()
        for command in queue {
            if case .revision(let commit) = command {
                for artifact in commit.artifacts { hashes.insert(artifact.hash) }
            }
        }
        return hashes
    }

    /// Appends a command; false when the queue is full (backpressure) or halted.
    @discardableResult
    public func enqueue(_ command: Command) -> Bool {
        guard !halted, queue.count < Self.capacity else { return false }
        queue.append(command)
        // S07 (C7-11): lane C is not scheduled, only its queue age is measured.
        CommitQueueGauge.shared.enqueued(command.commandID)
        startPumpIfNeeded()
        return true
    }

    /// Resumes a halted queue from the failed command (same IDs, same intent bytes).
    public func retry() {
        guard halted else { return }
        halted = false
        startPumpIfNeeded()
    }

    /// Drops every pending command (Discard unsaved, Quit Without Saving). A command whose
    /// transaction is in flight finishes or fails on its own; it is never reported Saved
    /// unless its COMMIT returned.
    public func dropAll() -> [Command] {
        let dropped = running && !halted ? Array(queue.dropFirst()) : queue
        queue = running && !halted ? Array(queue.prefix(1)) : []
        halted = false
        for command in dropped { CommitQueueGauge.shared.finished(command.commandID) }
        if queue.isEmpty { developAcknowledged = [:] }
        return dropped
    }

    private func startPumpIfNeeded() {
        guard !running, !halted, !queue.isEmpty else { return }
        running = true
        Task { await self.pump() }
    }

    private func pump() async {
        while !halted, let next = queue.first {
            if next.isBatch {
                let outcome = await executeBatch(next)
                switch outcome {
                case .success:
                    if queue.first?.commandID == next.commandID { queue.removeFirst() }
                    CommitQueueGauge.shared.finished(next.commandID)
                    if case .developBatch = next { developAcknowledged = [:] }
                case .failure:
                    halted = true
                }
                if let batchReport { await batchReport(next.commandID, outcome) }
                continue
            }
            if case .snapshot(let command) = next {
                let outcome = await executeSnapshot(command)
                switch outcome {
                case .success:
                    if queue.first?.commandID == next.commandID { queue.removeFirst() }
                    CommitQueueGauge.shared.finished(next.commandID)
                case .failure:
                    halted = true
                }
                if let snapshotReport { await snapshotReport(next.commandID, outcome) }
                continue
            }
            let outcome: Result<EditAcknowledgement, PhotoError>
            let interval = SchedulerSignposts.catalog.beginInterval("commit")
            defer { SchedulerSignposts.catalog.endInterval("commit", interval) }
            do {
                if case .revision(let commit) = next, commit.action == .edit { barriers?.reach(.e1) }
                let acknowledgement = try await execute(next)
                switch next {
                case .revision(let commit) where commit.action == .edit: barriers?.reach(.e3)
                case .headMove(let move): barriers?.reach(move.direction == .undo ? .u2 : .r1)
                case .historyMove: barriers?.reach(.h2)
                default: break
                }
                outcome = .success(acknowledgement)
            } catch {
                outcome = .failure(Self.typed(error, commandID: next.commandID))
            }
            switch outcome {
            case .success:
                if queue.first?.commandID == next.commandID { queue.removeFirst() }
                CommitQueueGauge.shared.finished(next.commandID)
            case .failure:
                halted = true
            }
            await report(next.commandID, outcome)
        }
        running = false
        // A command enqueued while the last report was delivered.
        startPumpIfNeeded()
    }

    private func execute(_ command: Command) async throws -> EditAcknowledgement {
        switch command {
        case .revision(let commit): return try await store.commitRevision(commit)
        case .headMove(let move): return try await store.moveHead(move)
        case .historyMove(let move):
            guard let historyStore else {
                throw PhotoError(.unsupportedOperation, commandID: move.commandID, safeDiagnostic: "this catalog has no history moves")
            }
            return try await historyStore.moveHistory(move)
        case .snapshotApply(let apply): return try await store.applySnapshot(apply)
        case .metadataBatch, .batchMove, .decoderUpgrade, .libraryBatch, .snapshot, .developBatch:
            throw PhotoError(.invalidInput, commandID: command.commandID, safeDiagnostic: "not a single head-moving command")
        }
    }

    /// One snapshot command that moves no head (its own transaction).
    private func executeSnapshot(_ command: SnapshotCommand) async -> Result<SnapshotCommandOutcome, PhotoError> {
        do {
            switch command {
            case .create(let create):
                let record = try await store.createSnapshot(create)
                return .success(SnapshotCommandOutcome(commandID: create.commandID, kind: command.kind, sequence: record.sequence,
                                                       snapshotID: record.snapshotID, snapshot: record))
            case .delete(let delete):
                let sequence = try await store.deleteSnapshot(delete)
                return .success(SnapshotCommandOutcome(commandID: delete.commandID, kind: command.kind, sequence: sequence,
                                                       snapshotID: delete.snapshotID, snapshot: nil))
            case .rename(let rename):
                guard let historyStore else {
                    throw PhotoError(.unsupportedOperation, commandID: rename.commandID, safeDiagnostic: "this catalog cannot rename snapshots")
                }
                return .success(try await historyStore.renameSnapshot(rename))
            case .update(let update):
                guard let historyStore else {
                    throw PhotoError(.unsupportedOperation, commandID: update.commandID, safeDiagnostic: "this catalog cannot update snapshots")
                }
                return .success(try await historyStore.updateSnapshot(update))
            }
        } catch {
            return .failure(Self.typed(error, commandID: command.commandID))
        }
    }

    /// Runs every chunk of a batch in order (B1 before, B3 after each COMMIT).
    private func executeBatch(_ command: Command) async -> Result<[BatchChunkAcknowledgement], PhotoError> {
        guard let batchStore else {
            return .failure(PhotoError(.unsupportedOperation, commandID: command.commandID, safeDiagnostic: "this catalog has no batches"))
        }
        var acknowledgements: [BatchChunkAcknowledgement] = []
        do {
            switch command {
            case .metadataBatch(let chunks):
                for chunk in chunks {
                    barriers?.reach(.b1)
                    do {
                        acknowledgements.append(try await batchStore.commitMetadataChunk(chunk))
                    } catch {
                        throw Self.typed(error, commandID: chunk.commandID)
                    }
                    barriers?.reach(.b3)
                }
            case .batchMove(let chunks):
                for chunk in chunks {
                    barriers?.reach(.b1)
                    do {
                        acknowledgements.append(try await batchStore.commitBatchMoveChunk(chunk))
                    } catch {
                        throw Self.typed(error, commandID: chunk.commandID)
                    }
                    barriers?.reach(.b3)
                }
            case .decoderUpgrade(let chunks):
                guard let upgrades = batchStore as? any DecoderUpgradeStore else {
                    throw PhotoError(.unsupportedOperation, commandID: command.commandID, safeDiagnostic: "this catalog has no decoder upgrades")
                }
                for chunk in chunks {
                    barriers?.reach(.b1)
                    do {
                        acknowledgements.append(try await upgrades.commitDecoderUpgradeChunk(chunk))
                    } catch {
                        throw Self.typed(error, commandID: chunk.commandID)
                    }
                    barriers?.reach(.b3)
                }
            case .libraryBatch(let chunks):
                // S19c: the same crash points as S05a's batches (B1 before, B3 after each COMMIT).
                guard let descriptiveStore else {
                    throw PhotoError(.unsupportedOperation, commandID: command.commandID, safeDiagnostic: "this catalog has no descriptive metadata")
                }
                for chunk in chunks {
                    barriers?.reach(.b1)
                    do {
                        switch chunk {
                        case .descriptive(let set): acknowledgements.append(try await descriptiveStore.commitDescriptiveChunk(set))
                        case .definition(let definition): acknowledgements.append(try await descriptiveStore.commitKeywordDefinition(definition))
                        }
                    } catch {
                        throw Self.typed(error, commandID: chunk.commandID)
                    }
                    barriers?.reach(.b3)
                }
            case .developBatch(let job):
                guard let developStore else {
                    throw PhotoError(.unsupportedOperation, commandID: command.commandID, safeDiagnostic: "this catalog has no develop batches")
                }
                for chunk in job.chunks {
                    if let done = developAcknowledged[chunk.commandID] {
                        acknowledgements.append(done)
                        continue
                    }
                    barriers?.reach(.b1)
                    do {
                        let plans = try await job.planner.plans(for: chunk)
                        let acknowledgement = try await developStore.commitDevelopChunk(chunk, plans: plans)
                        developAcknowledged[chunk.commandID] = acknowledgement
                        acknowledgements.append(acknowledgement)
                        barriers?.reach(.b3)
                    } catch {
                        throw Self.typed(error, commandID: chunk.commandID)
                    }
                }
            case .revision, .headMove, .historyMove, .snapshotApply, .snapshot:
                break
            }
        } catch {
            return .failure((error as? PhotoError) ?? Self.typed(error, commandID: command.commandID))
        }
        return .success(acknowledgements)
    }

    static func typed(_ error: any Error, commandID: CommandID) -> PhotoError {
        if let typed = error as? PhotoError { return typed.attributed(to: typed.operationID, commandID: commandID) }
        if error is CancellationError { return PhotoError(.cancelled, commandID: commandID, safeDiagnostic: "commit cancelled") }
        return PhotoError(.databaseFailure, commandID: commandID, safeDiagnostic: "commit failed: \(type(of: error))")
    }
}
