import Foundation
import PhotoDomain

// Durable edits, history and recovery checkpoints (S05 brief sections 2–3; documents 21, 26,
// 30). PhotoCatalog implements ``EditStore``; PhotoApplication's committer and the
// MainActor ``DurableEditService`` use it. Every head move is a new revision whose parent is
// the current head, an undo to `parent(head)`, or a redo to the top of `redo_entries`.

/// How a slider gesture was performed (one history step per gesture; document 33).
public enum EditGestureKind: String, Sendable, Hashable, Codable {
    case pointer
    case keyboard
    case text
    case reset
    /// S09: a single-shot command (Auto Tone): no drag, no checkpoint, one revision.
    case command
    /// S16: a canvas tool session (the crop tool from entry to Done): checkpointed like a drag,
    /// one revision when it is committed, none when it is cancelled.
    case tool
    /// S22a: a click on a develop preset (one command; it has no drag and no checkpoint).
    case preset
}

/// Provenance recorded in a command's result, never in the recipe (brief C5-12).
public struct CommandProvenance: Sendable, Hashable, Codable {
    /// `sysctl kern.osversion` when the command was computed (OS updates can change decoding).
    public let osRawIdentity: String?

    public init(osRawIdentity: String?) {
        self.osRawIdentity = osRawIdentity
    }

    public static let none = CommandProvenance(osRawIdentity: nil)
}

/// An accepted artifact referenced by a new revision (`artifacts` + `revision_artifacts`).
/// Its bytes are already promoted and flushed before the transaction starts.
public struct CommittedArtifact: Sendable, Hashable {
    public let hash: SHA256Digest
    public let byteLength: Int64
    public let formatID: String
    public let formatVersion: UInt32
    public let role: String

    public init(hash: SHA256Digest, byteLength: Int64, formatID: String, formatVersion: UInt32, role: String) {
        self.hash = hash
        self.byteLength = byteLength
        self.formatID = formatID
        self.formatVersion = formatVersion
        self.role = role
    }
}

/// One revision-creating command: an edit, a launch recovery, a snapshot apply, an artifact
/// commit or (S05a) one item of a flag/rating/label batch. **The single revision-insert path.**
/// S05a: `metadata` nil (every path except a metadata command) copies the base revision's
/// flag, rating and label in the same `INSERT` (V46); a metadata command sets them.
///
/// `intent` is the exact sorted-key JSON the command was first submitted with; a retry with the
/// same command ID must carry the same bytes and gets the recorded outcome (no second
/// revision); the same ID with other bytes is `invalidInput` (document 30).
public struct RevisionCommit: Sendable, Hashable {
    public let commandID: CommandID
    public let kind: String
    public let intent: Data
    public let variantID: VariantID
    public let baseRevisionID: RevisionID
    public let expectedGeneration: VariantGeneration
    public let newRevisionID: RevisionID
    public let historyEventID: HistoryEventID
    public let action: HistoryAction
    public let label: String
    public let recipe: Data
    public let recipeHash: SHA256Digest
    public let artifacts: [CommittedArtifact]
    /// The gesture whose recovery checkpoint this command completes (deleted in the same
    /// transaction), if any.
    public let completesGesture: GestureID?
    public let provenance: CommandProvenance
    /// The new revision's flag, rating and label; nil copies the base revision's (S05a, V46).
    public let metadata: PhotoMetadata?
    /// The new revision's descriptive set (S19c): the base's, or the one a descriptive command names.
    public let descriptive: DescriptiveAssignment

    public init(
        commandID: CommandID, kind: String, intent: Data, variantID: VariantID, baseRevisionID: RevisionID,
        expectedGeneration: VariantGeneration, newRevisionID: RevisionID, historyEventID: HistoryEventID, action: HistoryAction,
        label: String, recipe: Data, recipeHash: SHA256Digest, artifacts: [CommittedArtifact] = [], completesGesture: GestureID? = nil,
        provenance: CommandProvenance = .none, metadata: PhotoMetadata? = nil, descriptive: DescriptiveAssignment = .copyBase
    ) {
        self.commandID = commandID
        self.kind = kind
        self.intent = intent
        self.variantID = variantID
        self.baseRevisionID = baseRevisionID
        self.expectedGeneration = expectedGeneration
        self.newRevisionID = newRevisionID
        self.historyEventID = historyEventID
        self.action = action
        self.label = label
        self.recipe = recipe
        self.recipeHash = recipeHash
        self.artifacts = artifacts
        self.completesGesture = completesGesture
        self.provenance = provenance
        self.metadata = metadata
        self.descriptive = descriptive
    }
}

/// Undo (head → `parent(head)`, pushes a redo entry) or redo (pops the top redo entry).
public struct HeadMove: Sendable, Hashable {
    public enum Direction: String, Sendable, Hashable, Codable {
        case undo
        case redo
    }

    public let commandID: CommandID
    public let direction: Direction
    public let intent: Data
    public let variantID: VariantID
    public let from: RevisionID
    public let to: RevisionID
    public let expectedGeneration: VariantGeneration
    public let historyEventID: HistoryEventID
    public let label: String

    public init(
        commandID: CommandID, direction: Direction, intent: Data, variantID: VariantID, from: RevisionID, to: RevisionID,
        expectedGeneration: VariantGeneration, historyEventID: HistoryEventID, label: String
    ) {
        self.commandID = commandID
        self.direction = direction
        self.intent = intent
        self.variantID = variantID
        self.from = from
        self.to = to
        self.expectedGeneration = expectedGeneration
        self.historyEventID = historyEventID
        self.label = label
    }

    public var kind: String { direction == .undo ? EditCommandKind.undo : EditCommandKind.redo }
}

/// A durable acknowledgement: returned only after COMMIT, i.e. after the WAL frame is synced
/// (`synchronous=FULL`, `fullfsync`; document 26). `revisionID` is the variant's head after
/// the command.
public struct EditAcknowledgement: Sendable, Hashable {
    public let commandID: CommandID
    public let variantID: VariantID
    public let revisionID: RevisionID
    public let sequence: CommandSequence
    public let generation: VariantGeneration
    public let recipeHash: SHA256Digest
    /// True when the command was already recorded and its stored outcome was returned.
    public let replayed: Bool

    public init(
        commandID: CommandID, variantID: VariantID, revisionID: RevisionID, sequence: CommandSequence, generation: VariantGeneration,
        recipeHash: SHA256Digest, replayed: Bool
    ) {
        self.commandID = commandID
        self.variantID = variantID
        self.revisionID = revisionID
        self.sequence = sequence
        self.generation = generation
        self.recipeHash = recipeHash
        self.replayed = replayed
    }
}

/// The JSON recorded in `commands.result` for edits, recoveries, snapshot applies and head moves.
public struct EditCommandResult: Sendable, Hashable, Codable {
    public let revisionID: RevisionID
    public let generation: Int64
    public let sequence: Int64
    public let recipeHash: SHA256Digest
    public let osRawIdentity: String?

    public init(revisionID: RevisionID, generation: Int64, sequence: Int64, recipeHash: SHA256Digest, osRawIdentity: String?) {
        self.revisionID = revisionID
        self.generation = generation
        self.sequence = sequence
        self.recipeHash = recipeHash
        self.osRawIdentity = osRawIdentity
    }
}

/// The latest transient state of an unfinished gesture (`recovery_checkpoints`, S05 brief
/// section 2.4). At most one row per gesture and per variant; it takes no command sequence and
/// no history row.
public struct GestureCheckpoint: Sendable, Hashable {
    public let gestureID: GestureID
    public let variantID: VariantID
    public let baseRevisionID: RevisionID
    public let baseGeneration: VariantGeneration
    /// Increases with every write of the same gesture (> 0); an older write never replaces a
    /// newer one.
    public let checkpointSequence: Int64
    public let recipe: Data
    public let recipeHash: SHA256Digest
    /// Informational wall clock (document 26 item 2: never orders anything).
    public let recordedAtMilliseconds: Int64

    public init(
        gestureID: GestureID, variantID: VariantID, baseRevisionID: RevisionID, baseGeneration: VariantGeneration,
        checkpointSequence: Int64, recipe: Data, recipeHash: SHA256Digest, recordedAtMilliseconds: Int64
    ) {
        self.gestureID = gestureID
        self.variantID = variantID
        self.baseRevisionID = baseRevisionID
        self.baseGeneration = baseGeneration
        self.checkpointSequence = checkpointSequence
        self.recipe = recipe
        self.recipeHash = recipeHash
        self.recordedAtMilliseconds = recordedAtMilliseconds
    }
}

public enum CheckpointWriteOutcome: String, Sendable, Hashable {
    /// The row now holds this checkpoint.
    case written
    /// The variant's head or generation is no longer the checkpoint's base: nothing written.
    case skippedStaleBase
    /// The stored row is already newer (a higher checkpoint sequence): nothing written.
    case superseded
}

/// `edit.discardCheckpoint`: a stale checkpoint is deleted by its own logged command, never
/// applied (S05 brief section 2.5).
public struct CheckpointDiscard: Sendable, Hashable {
    public let commandID: CommandID
    public let intent: Data
    public let gestureID: GestureID

    public init(commandID: CommandID, intent: Data, gestureID: GestureID) {
        self.commandID = commandID
        self.intent = intent
        self.gestureID = gestureID
    }
}

/// A named snapshot pinning one revision (no head move, no history event, no generation
/// change). The panel and ⌘N arrive with S20.
public struct SnapshotRecord: Sendable, Hashable {
    public let snapshotID: SnapshotID
    public let variantID: VariantID
    public let revisionID: RevisionID
    public let name: String
    public let sequence: CommandSequence

    public init(snapshotID: SnapshotID, variantID: VariantID, revisionID: RevisionID, name: String, sequence: CommandSequence) {
        self.snapshotID = snapshotID
        self.variantID = variantID
        self.revisionID = revisionID
        self.name = name
        self.sequence = sequence
    }
}

public struct SnapshotCreate: Sendable, Hashable {
    public let commandID: CommandID
    public let intent: Data
    public let snapshotID: SnapshotID
    public let variantID: VariantID
    public let revisionID: RevisionID
    public let name: String

    public init(commandID: CommandID, intent: Data, snapshotID: SnapshotID, variantID: VariantID, revisionID: RevisionID, name: String) {
        self.commandID = commandID
        self.intent = intent
        self.snapshotID = snapshotID
        self.variantID = variantID
        self.revisionID = revisionID
        self.name = name
    }
}

/// `snapshot.apply` creates a **new revision copying the snapshot's recipe bytes** whose
/// parent is the current head; it never jumps the head (that would break the undo invariant).
public struct SnapshotApply: Sendable, Hashable {
    public let commandID: CommandID
    public let intent: Data
    public let snapshotID: SnapshotID
    public let variantID: VariantID
    public let baseRevisionID: RevisionID
    public let expectedGeneration: VariantGeneration
    public let newRevisionID: RevisionID
    public let historyEventID: HistoryEventID

    public init(
        commandID: CommandID, intent: Data, snapshotID: SnapshotID, variantID: VariantID, baseRevisionID: RevisionID,
        expectedGeneration: VariantGeneration, newRevisionID: RevisionID, historyEventID: HistoryEventID
    ) {
        self.commandID = commandID
        self.intent = intent
        self.snapshotID = snapshotID
        self.variantID = variantID
        self.baseRevisionID = baseRevisionID
        self.expectedGeneration = expectedGeneration
        self.newRevisionID = newRevisionID
        self.historyEventID = historyEventID
    }
}

/// `snapshot.delete` removes only the snapshot row, never its revision.
public struct SnapshotDelete: Sendable, Hashable {
    public let commandID: CommandID
    public let intent: Data
    public let snapshotID: SnapshotID

    public init(commandID: CommandID, intent: Data, snapshotID: SnapshotID) {
        self.commandID = commandID
        self.intent = intent
        self.snapshotID = snapshotID
    }
}

/// One stored revision (read API for undo prediction, recovery and S06's frozen export).
public struct RevisionRecord: Sendable, Hashable {
    public let revisionID: RevisionID
    public let variantID: VariantID
    public let parentRevisionID: RevisionID?
    public let sequence: CommandSequence
    public let recipe: Data
    public let recipeHash: SHA256Digest
    /// The revision's flag, rating and label (S05a; `.unmarked` before schema 4).
    public let metadata: PhotoMetadata

    public init(
        revisionID: RevisionID, variantID: VariantID, parentRevisionID: RevisionID?, sequence: CommandSequence, recipe: Data,
        recipeHash: SHA256Digest, metadata: PhotoMetadata = .unmarked
    ) {
        self.revisionID = revisionID
        self.variantID = variantID
        self.parentRevisionID = parentRevisionID
        self.sequence = sequence
        self.recipe = recipe
        self.recipeHash = recipeHash
        self.metadata = metadata
    }
}

/// The catalog's durable edit API (implemented by PhotoCatalog). Each mutating method runs in
/// exactly one writer transaction and returns only after COMMIT. Errors are typed
/// ``PhotoError``s: `staleGeneration` (head or generation changed; nothing written),
/// `invalidInput` (command ID reused with another intent, or invalid values),
/// `integrityFailure` (constraint or consistency violation), `diskFull`, `ioFailure`,
/// `permissionDenied`/`readOnlyCatalog`.
public protocol EditStore: AnyObject, Sendable {
    func commitRevision(_ commit: RevisionCommit) async throws -> EditAcknowledgement
    func moveHead(_ move: HeadMove) async throws -> EditAcknowledgement
    func historyState(for variantID: VariantID) async throws -> VariantHistoryState
    func revisionRecord(_ revisionID: RevisionID) async throws -> RevisionRecord?

    func writeCheckpoint(_ checkpoint: GestureCheckpoint) async throws -> CheckpointWriteOutcome
    /// Deletes the checkpoints of these gestures (Quit Without Saving / Discard unsaved).
    func deleteCheckpoints(gestures: [GestureID]) async throws
    func recoveryCheckpoints() async throws -> [GestureCheckpoint]
    func discardCheckpoint(_ discard: CheckpointDiscard) async throws -> CommandSequence

    func createSnapshot(_ create: SnapshotCreate) async throws -> SnapshotRecord
    func applySnapshot(_ apply: SnapshotApply) async throws -> EditAcknowledgement
    func deleteSnapshot(_ delete: SnapshotDelete) async throws -> CommandSequence
    func snapshots(for variantID: VariantID) async throws -> [SnapshotRecord]
}

/// Pause-only fault barriers for the crash qualification (S05 brief section 5.2, C5-6). The
/// hook exists only in launches under the UI-test guard that name barriers explicitly; it
/// records reaching the barrier, flushes, and sleeps the calling (never the main) thread for a
/// bounded time so the probe can SIGKILL the app there. It never changes state.
public enum FaultBarrier: String, Sendable, Hashable, CaseIterable, Codable {
    /// An edit was dequeued by the committer, before its transaction (`Saving…`).
    case e1 = "E1"
    /// Inside an edit's transaction: rows written, before COMMIT.
    case e2 = "E2"
    /// After an edit's COMMIT, before the acknowledgement reaches the main actor.
    case e3 = "E3"
    /// Inside an undo's transaction, before COMMIT.
    case u1 = "U1"
    /// After an undo's COMMIT, before its acknowledgement.
    case u2 = "U2"
    /// After a redo's COMMIT, before its acknowledgement.
    case r1 = "R1"
    /// Inside the launch-recovery transaction, before COMMIT.
    case k1 = "K1"
    /// Quit: every command drained, before the closing WAL checkpoint.
    case q1 = "Q1"
    /// After a gesture checkpoint's COMMIT (the gesture continues).
    case c1 = "C1"
    /// S05a: a batch chunk (flags, ratings, labels; Library undo/redo) was dequeued, before its
    /// transaction (`Saving…`).
    case b1 = "B1"
    /// S05a: inside a batch chunk's transaction, every row written, before COMMIT.
    case b2 = "B2"
    /// S05a: after a batch chunk's COMMIT, before its acknowledgement reaches the main actor.
    case b3 = "B3"
    /// S05b backup crash points (brief section 2.5). BK1: preflight done, before the pin commit.
    case bk1 = "BK1"
    /// BK2: pins committed, the database copy has started (a partial `catalog.sqlite`).
    case bk2 = "BK2"
    /// BK3: the database copy and its `.sha256` marker are durable (the snapshot is complete).
    case bk3 = "BK3"
    /// BK4: in the middle of the artifact copies (after the first one).
    case bk4 = "BK4"
    /// BK5: every artifact copied and flushed, before the manifest.
    case bk5 = "BK5"
    /// BK6: the manifest written and flushed, before verification.
    case bk6 = "BK6"
    /// BK7: inside the independent verification.
    case bk7 = "BK7"
    /// BK8: renamed into `sets/`, before the live row says `complete`.
    case bk8 = "BK8"
    /// BK9: the live row says `complete`; retention moved a set to `trash/` and is deleting it.
    case bk9 = "BK9"
    /// S05b: inside the v5 migration step, its DDL run, before COMMIT.
    case mg1 = "MG1"
    /// S06 export crash points (brief section 6.4 RU-3). X1: after the `export.enqueue` commit,
    /// before the job starts.
    case x1 = "X1"
    /// X2: an item's temporary is written and verified (heavy lease released), before lane F.
    case x2 = "X2"
    /// X3: after the accept point committed `promoting`, before the exclusive rename.
    case x3 = "X3"
    /// X4: after the rename and the folder flush, before the `succeeded` commit.
    case x4 = "X4"
    /// X5: after the `succeeded` commit, before the UI shows the item done.
    case x5 = "X5"
    /// S19b Library ops (collections, membership, Remove from Catalog; brief RU-10). L1: a chunk
    /// was dequeued, before its transaction.
    case l1 = "L1"
    /// L2: inside a chunk's transaction, every row written, before COMMIT.
    case l2 = "L2"
    /// L3: after a chunk's COMMIT, before its acknowledgement reaches the main actor.
    case l3 = "L3"
    /// S19b folder journal (brief section 5.2, RU-6). F0: the `pending` journal row is committed,
    /// before rename(2).
    case f0 = "F0"
    /// F1: after rename(2) (or mkdir) returned, before the parent folders are flushed and before
    /// the catalog step.
    case f1 = "F1"
    /// F2: inside the catalog step's transaction (every location rewritten, the journal row
    /// `completed`), before COMMIT.
    case f2 = "F2"
    /// F3: after the catalog step's COMMIT, before the UI shows the new tree.
    case f3 = "F3"
    /// S20b: inside a history move's transaction, every step written, before COMMIT.
    case h1 = "H1"
    /// S20b: after a history move's COMMIT, before its acknowledgement reaches the main actor.
    case h2 = "H2"
    /// S20c (brief RU-11): VC1 inside a `variant.createCopy` chunk's transaction (copies, their
    /// revisions, history, stack and collection rows written), before COMMIT; VC2 after its COMMIT,
    /// before the acknowledgement. ST1/ST2 the same for a stack command (group, unstack, remove,
    /// move, collapse). Each sits next to L2/L3, so a kill can be anchored to exactly these commands.
    case vc1 = "VC1"
    case vc2 = "VC2"
    case st1 = "ST1"
    case st2 = "ST2"
    /// S22a preset-library import. P1: every source file of the import is written and flushed,
    /// before the manifest is replaced (a kill here registers nothing). S22c New Preset… and
    /// Update with Current Settings pass the same two points (the native source, then the one
    /// manifest replace).
    case p1 = "P1"
    /// P2: after the manifest replace, before the import is reported finished.
    case p2 = "P2"
    /// S19d import options (brief RU-7, durability). I1: a Copy item's primary file is renamed into
    /// the destination and verified, before its second copy starts (on the import worker).
    case i1 = "I1"
    /// I2: the item's second copy is renamed and verified, before the chunk's commit.
    case i2 = "I2"
    /// I3: inside an import chunk's commit transaction (registrations, option steps, sidecars and
    /// second-copy rows written), before COMMIT.
    case i3 = "I3"
    /// S22b sidecar read on import. SC1: a RAW's sidecar was read once and adapted (its baseline
    /// recipe and report built), before the item's chunk commits (on the import worker). I3 then
    /// pauses inside the chunk's transaction with the sidecar rows written.
    case sc1 = "SC1"
    /// S19d Synchronize Folder. S1: inside a `folder.syncMark` chunk's transaction, before COMMIT.
    case s1 = "S1"
    /// S2: the sync marks are committed, before the synchronization's import job starts.
    case s2 = "S2"
    /// S23b Lightroom import. LR1: inside a window's (or stack chunk's) transaction, every row
    /// written, before COMMIT; LR2: after its COMMIT, before the import runner moves on. A kill
    /// at LR1 loses exactly that window; at LR2 none (V-L5: the resumed digest equals the
    /// one-shot digest).
    case lr1 = "LR1"
    case lr2 = "LR2"
    /// S23c relink of offline Lightroom originals. LR3: inside a relink window's transaction, every
    /// row written, before COMMIT; LR4: after its COMMIT, before the relink runner moves on. A kill
    /// at LR3 loses exactly that window (the originals stay offline); at LR4 none.
    case lr3 = "LR3"
    case lr4 = "LR4"

    /// Backup and migration barriers pause a background worker (never the writer of an edit or
    /// the main thread), so a UI-test hold may last longer than an edit barrier's.
    public var isBackgroundBarrier: Bool {
        switch self {
        case .bk1, .bk2, .bk3, .bk4, .bk5, .bk6, .bk7, .bk8, .bk9, .mg1, .p1, .p2, .lr1, .lr2, .lr3, .lr4: true
        default: false
        }
    }
}

extension FaultBarrier {
    /// S20c: the slice-specific barrier inside a Library op chunk's transaction (VC1 for new
    /// virtual copies, ST1 for stack commands), or nil. Undo/redo chunks use only L2.
    public static func inTransaction(forOpKind kind: String) -> FaultBarrier? {
        if kind == LibraryOpKind.variantCreate { return .vc1 }
        if LibraryOpKind.stackReplaceKinds.contains(kind) || kind == LibraryOpKind.stackSetCollapsed { return .st1 }
        if kind == LibraryOpKind.folderSyncMark { return .s1 }
        return nil
    }

    /// S20c: the slice-specific barrier after a chunk's COMMIT, before its acknowledgement.
    public static func afterCommit(forOpKind kind: String) -> FaultBarrier? {
        if kind == LibraryOpKind.variantCreate { return .vc2 }
        if LibraryOpKind.stackReplaceKinds.contains(kind) || kind == LibraryOpKind.stackSetCollapsed { return .st2 }
        return nil
    }
}

public protocol FaultBarrierHook: Sendable {
    func reach(_ barrier: FaultBarrier)
}
