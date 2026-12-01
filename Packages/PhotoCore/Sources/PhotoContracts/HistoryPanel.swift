import Foundation
import PhotoDomain

// The History and Snapshots panels (S20b; S20 brief section 3, ADR-051 item 2) on the S05 data
// model. No migration: everything here uses the v1 `commands`/`history_events` and the v3
// `redo_entries`/`snapshots` tables. PhotoCatalog implements ``HistoryStore``.

/// A click on a History-panel step: **one user command and one writer transaction** that moves
/// the head by k consecutive undo steps (an older step was clicked) or k redo steps (a dimmed,
/// undone step was clicked), pushing or popping `redo_entries` exactly as k presses of ⌘Z or
/// ⇧⌘Z would. The generation advances by k and every S05 invariant holds (V35, V36).
///
/// `history_events` carries `UNIQUE(variant_id, command_id)` and `UNIQUE(variant_id, sequence)`
/// (schema v1, frozen), so k events of one variant need k command rows. The move therefore
/// writes one `edit.historyMove.step` command per step (pre-assigned IDs, named in the move's
/// intent) and then its own `edit.historyMove` row, all in the same transaction: all k steps
/// commit or none does, and a retry with the same ID and intent returns the recorded outcome.
public struct HistoryMove: Sendable, Hashable {
    /// One undo (`to` = `parent(from)`) or redo (`to` = the top of the redo stack) of the move.
    public struct Step: Sendable, Hashable {
        public let commandID: CommandID
        public let historyEventID: HistoryEventID
        /// The step command's own sorted-key JSON intent (it names the move and its index).
        public let intent: Data
        public let from: RevisionID
        public let to: RevisionID
        /// "Undo Exposure" / "Redo Exposure", as ⌘Z / ⇧⌘Z would label the event.
        public let label: String

        public init(commandID: CommandID, historyEventID: HistoryEventID, intent: Data, from: RevisionID, to: RevisionID, label: String) {
            self.commandID = commandID
            self.historyEventID = historyEventID
            self.intent = intent
            self.from = from
            self.to = to
            self.label = label
        }
    }

    public let commandID: CommandID
    public let direction: HeadMove.Direction
    /// The move's sorted-key JSON intent: variant, direction, expected generation, from, to and
    /// every step's command, event, from and to (the path).
    public let intent: Data
    public let variantID: VariantID
    /// The head the move starts from.
    public let from: RevisionID
    /// The clicked step: the head after the move.
    public let to: RevisionID
    public let expectedGeneration: VariantGeneration
    /// 1…``HistoryPanelLimits/maximumMoveSteps`` contiguous steps from `from` to `to`.
    public let steps: [Step]

    public init(
        commandID: CommandID, direction: HeadMove.Direction, intent: Data, variantID: VariantID, from: RevisionID, to: RevisionID,
        expectedGeneration: VariantGeneration, steps: [Step]
    ) {
        self.commandID = commandID
        self.direction = direction
        self.intent = intent
        self.variantID = variantID
        self.from = from
        self.to = to
        self.expectedGeneration = expectedGeneration
        self.steps = steps
    }
}

/// What a click on a step would do, read from the persisted history in one transaction.
public struct HistoryMovePlan: Sendable, Hashable {
    public struct Step: Sendable, Hashable {
        public let from: RevisionID
        public let to: RevisionID
        /// The label of the step being undone (the event that created `from`) or redone (the
        /// event that created `to`).
        public let label: String

        public init(from: RevisionID, to: RevisionID, label: String) {
            self.from = from
            self.to = to
            self.label = label
        }
    }

    public let variantID: VariantID
    public let assetID: AssetID
    public let head: RevisionID
    public let generation: VariantGeneration
    /// Nil when the target is the head (nothing to do).
    public let direction: HeadMove.Direction?
    public let steps: [Step]
    /// The clicked revision (its recipe is what Develop shows at once).
    public let target: RevisionRecord

    public init(
        variantID: VariantID, assetID: AssetID, head: RevisionID, generation: VariantGeneration, direction: HeadMove.Direction?,
        steps: [Step], target: RevisionRecord
    ) {
        self.variantID = variantID
        self.assetID = assetID
        self.head = head
        self.generation = generation
        self.direction = direction
        self.steps = steps
        self.target = target
    }
}

/// `snapshot.rename`: only the name changes (the v3 trigger freezes id, variant, revision,
/// command and sequence). No head move, no history event.
public struct SnapshotRename: Sendable, Hashable {
    public let commandID: CommandID
    public let intent: Data
    public let snapshotID: SnapshotID
    public let variantID: VariantID
    public let name: String

    public init(commandID: CommandID, intent: Data, snapshotID: SnapshotID, variantID: VariantID, name: String) {
        self.commandID = commandID
        self.intent = intent
        self.snapshotID = snapshotID
        self.variantID = variantID
        self.name = name
    }
}

/// `snapshot.update` ("Update with Current Settings"): the snapshot is deleted and a new one
/// with the same name pins `revisionID`, in one transaction (a pin is immutable). The pinned
/// revisions themselves are never deleted. No head move, no history event.
public struct SnapshotUpdate: Sendable, Hashable {
    public let commandID: CommandID
    public let intent: Data
    /// The snapshot being replaced.
    public let snapshotID: SnapshotID
    public let newSnapshotID: SnapshotID
    public let variantID: VariantID
    /// The revision the new snapshot pins (the current head).
    public let revisionID: RevisionID

    public init(
        commandID: CommandID, intent: Data, snapshotID: SnapshotID, newSnapshotID: SnapshotID, variantID: VariantID, revisionID: RevisionID
    ) {
        self.commandID = commandID
        self.intent = intent
        self.snapshotID = snapshotID
        self.newSnapshotID = newSnapshotID
        self.variantID = variantID
        self.revisionID = revisionID
    }
}

/// A snapshot command that moves no head (create, rename, update, delete).
public enum SnapshotCommand: Sendable, Hashable {
    case create(SnapshotCreate)
    case rename(SnapshotRename)
    case update(SnapshotUpdate)
    case delete(SnapshotDelete)

    public var commandID: CommandID {
        switch self {
        case .create(let create): create.commandID
        case .rename(let rename): rename.commandID
        case .update(let update): update.commandID
        case .delete(let delete): delete.commandID
        }
    }

    public var kind: String {
        switch self {
        case .create: EditCommandKind.snapshotCreate
        case .rename: EditCommandKind.snapshotRename
        case .update: EditCommandKind.snapshotUpdate
        case .delete: EditCommandKind.snapshotDelete
        }
    }

    /// The snapshot the command leaves (create, rename: the same ID; update: the new one) or
    /// removes (delete).
    public var snapshotID: SnapshotID {
        switch self {
        case .create(let create): create.snapshotID
        case .rename(let rename): rename.snapshotID
        case .update(let update): update.newSnapshotID
        case .delete(let delete): delete.snapshotID
        }
    }
}

/// The durable outcome of a ``SnapshotCommand`` (returned only after COMMIT).
public struct SnapshotCommandOutcome: Sendable, Hashable {
    public let commandID: CommandID
    public let kind: String
    public let sequence: CommandSequence
    /// The snapshot named by the Saved value (see ``SnapshotCommand/snapshotID``).
    public let snapshotID: SnapshotID
    /// The stored snapshot after the command; nil after a delete.
    public let snapshot: SnapshotRecord?

    public init(commandID: CommandID, kind: String, sequence: CommandSequence, snapshotID: SnapshotID, snapshot: SnapshotRecord?) {
        self.commandID = commandID
        self.kind = kind
        self.sequence = sequence
        self.snapshotID = snapshotID
        self.snapshot = snapshot
    }
}

/// History-panel reads and the S20b commands (implemented by PhotoCatalog). Reads run on the
/// store's reader pool, never the main actor. Each mutating method is exactly one writer
/// transaction and returns only after COMMIT; errors are typed ``PhotoError``s as for
/// ``EditStore``.
public protocol HistoryStore: AnyObject, Sendable {
    /// One page of the History panel. `cursor` nil: from the head, with the undone steps.
    func historyPage(for variantID: VariantID, from cursor: HistoryCursor?, limit: Int) async throws -> HistoryPage
    /// The steps a click on `target` takes now: undo steps when it is an ancestor of the head,
    /// redo steps when it is on the redo stack, none when it is the head. `invalidInput` when it
    /// is neither (an abandoned branch) or further than ``HistoryPanelLimits/maximumMoveSteps``.
    func planHistoryMove(for variantID: VariantID, to target: RevisionID) async throws -> HistoryMovePlan
    func moveHistory(_ move: HistoryMove) async throws -> EditAcknowledgement
    /// The outcome carries the command's own sequence (a rename keeps the snapshot's sequence).
    func renameSnapshot(_ rename: SnapshotRename) async throws -> SnapshotCommandOutcome
    func updateSnapshot(_ update: SnapshotUpdate) async throws -> SnapshotCommandOutcome
}
