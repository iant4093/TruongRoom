import Foundation
import PhotoDomain

// Batch commands over a frozen target list (S05a brief sections 2.4–3; documents 21, 26, 30;
// ADR-041, ADR-048). A batch is split into chunks of ≤500 targets; each chunk is one command
// and one writer transaction. Chunk 0 inserts the `batches` row and updates the generic
// Library undo/redo list (`library_undo_entries`). The whole batch occupies one admission slot
// of the committer.

/// The `batches` row every chunk of one batch carries (identical in every chunk).
public struct BatchHeader: Sendable, Hashable {
    public let batchID: BatchID
    /// An open, bounded token (`metadata.set` in S05a; S19 adds descriptive kinds).
    public let kind: String
    public let role: BatchRole
    /// An open, bounded token (`pick`, `rating`, `colorLabel` in S05a).
    public let field: String
    /// The canonical value set (undo/redo: the source batch's value).
    public let value: String
    /// Undo/redo: the applied batch acted on. Nil for `apply`.
    public let sourceBatchID: BatchID?
    public let scope: BatchScope
    /// The frozen number of targets (WF-03), ≥ 1.
    public let targetCount: Int
    public let chunkCount: Int
    /// "Rating 3 Stars (50 Photos)"; undo/redo: "Undo Rating 3 Stars (50 Photos)".
    public let label: String

    public init(
        batchID: BatchID, kind: String, role: BatchRole, field: String, value: String, sourceBatchID: BatchID?, scope: BatchScope,
        targetCount: Int, chunkCount: Int, label: String
    ) {
        self.batchID = batchID
        self.kind = kind
        self.role = role
        self.field = field
        self.value = value
        self.sourceBatchID = sourceBatchID
        self.scope = scope
        self.targetCount = targetCount
        self.chunkCount = chunkCount
        self.label = label
    }
}

/// One target of a `metadata.set` chunk: the predicted head and generation the transaction
/// requires (else `staleGeneration` rolls back the whole chunk), and the pre-assigned ID of the
/// revision it creates when the value does not hold yet.
public struct MetadataSetTarget: Sendable, Hashable {
    /// Position in the frozen target list (`batch_items.item_index`).
    public let itemIndex: Int
    public let variantID: VariantID
    public let baseRevisionID: RevisionID
    public let expectedGeneration: VariantGeneration
    public let newRevisionID: RevisionID

    public init(itemIndex: Int, variantID: VariantID, baseRevisionID: RevisionID, expectedGeneration: VariantGeneration, newRevisionID: RevisionID) {
        self.itemIndex = itemIndex
        self.variantID = variantID
        self.baseRevisionID = baseRevisionID
        self.expectedGeneration = expectedGeneration
        self.newRevisionID = newRevisionID
    }
}

/// One chunk of a flag/rating/label batch (`metadata.set`). `intent` is the exact sorted-key
/// JSON it was first submitted with; a retry with the same command ID must carry the same bytes.
public struct MetadataSetChunk: Sendable, Hashable {
    public let commandID: CommandID
    public let intent: Data
    public let header: BatchHeader
    public let value: MetadataValue
    public let chunkIndex: Int
    /// The history event label of each item: "Rating 3 Stars (batch of 50)".
    public let eventLabel: String
    public let targets: [MetadataSetTarget]

    public init(
        commandID: CommandID, intent: Data, header: BatchHeader, value: MetadataValue, chunkIndex: Int, eventLabel: String,
        targets: [MetadataSetTarget]
    ) {
        self.commandID = commandID
        self.intent = intent
        self.header = header
        self.value = value
        self.chunkIndex = chunkIndex
        self.eventLabel = eventLabel
        self.targets = targets
    }
}

/// What a Library undo/redo does to one item of the source batch, planned on the main actor
/// from the persisted state after every earlier command was acknowledged.
public enum BatchMoveAction: String, Sendable, Hashable, Codable {
    /// Undo: head = the item's `after` → head move to its `before` (`reverted`).
    case revert
    /// Redo: head = the item's `before` and the variant's redo top = its `after` (`reapplied`).
    case reapply
    /// Already in the requested state, or the source item changed nothing (`skipped`).
    case skip
    /// The photo changed since the batch: left unchanged and reported (`conflict`).
    case conflict

    public var status: BatchItemStatus {
        switch self {
        case .revert: .reverted
        case .reapply: .reapplied
        case .skip: .skipped
        case .conflict: .conflict
        }
    }
}

public struct BatchMoveItem: Sendable, Hashable {
    /// The source item's index (`batch_items.item_index` of both batches).
    public let itemIndex: Int
    public let variantID: VariantID
    public let action: BatchMoveAction
    /// The head the plan saw (the transaction requires it, with `expectedGeneration`).
    public let head: RevisionID
    public let expectedGeneration: VariantGeneration
    /// Where the head moves (revert/reapply); equal to `head` for skip/conflict.
    public let target: RevisionID

    public init(itemIndex: Int, variantID: VariantID, action: BatchMoveAction, head: RevisionID, expectedGeneration: VariantGeneration, target: RevisionID) {
        self.itemIndex = itemIndex
        self.variantID = variantID
        self.action = action
        self.head = head
        self.expectedGeneration = expectedGeneration
        self.target = target
    }
}

/// One chunk of a Library ⌘Z / ⇧⌘Z of a whole batch (`batch.undo` / `batch.redo`).
public struct BatchMoveChunk: Sendable, Hashable {
    public let commandID: CommandID
    public let intent: Data
    public let header: BatchHeader
    public let chunkIndex: Int
    /// The history event label of each moved item: "Undo Rating 3 Stars (batch of 50)".
    public let eventLabel: String
    public let items: [BatchMoveItem]

    public init(commandID: CommandID, intent: Data, header: BatchHeader, chunkIndex: Int, eventLabel: String, items: [BatchMoveItem]) {
        self.commandID = commandID
        self.intent = intent
        self.header = header
        self.chunkIndex = chunkIndex
        self.eventLabel = eventLabel
        self.items = items
    }

    public var kind: String { header.role == .redo ? EditCommandKind.batchRedo : EditCommandKind.batchUndo }
}

/// The recorded outcome of one item (`batch_items`).
public struct BatchItemOutcome: Sendable, Hashable, Codable {
    public let itemIndex: Int
    public let variantID: VariantID
    public let status: BatchItemStatus
    public let beforeRevision: RevisionID
    public let afterRevision: RevisionID
    /// The variant's generation after the chunk.
    public let generation: Int64
    /// S20a develop batches only (absent from the JSON otherwise, so S05a results keep their
    /// bytes): the recipe hash of an `applied` item's new revision.
    public let recipeHash: SHA256Digest?
    /// S20a: why a `skipped` or `conflict` item was left unchanged (a ``SettingsSkipReason`` token).
    public let reason: String?
    /// S20a: checked rows that did not apply to this photo while others did (`rowID:reason`).
    public let notes: [String]?

    public init(
        itemIndex: Int, variantID: VariantID, status: BatchItemStatus, beforeRevision: RevisionID, afterRevision: RevisionID, generation: Int64,
        recipeHash: SHA256Digest? = nil, reason: String? = nil, notes: [String]? = nil
    ) {
        self.itemIndex = itemIndex
        self.variantID = variantID
        self.status = status
        self.beforeRevision = beforeRevision
        self.afterRevision = afterRevision
        self.generation = generation
        self.recipeHash = recipeHash
        self.reason = reason
        self.notes = notes
    }
}

/// The JSON recorded in `commands.result` of a batch chunk, and its acknowledgement (returned
/// only after COMMIT, like ``EditAcknowledgement``).
public struct BatchChunkResult: Sendable, Hashable, Codable {
    public let batchID: BatchID
    public let chunkIndex: Int
    public let sequence: Int64
    public let items: [BatchItemOutcome]
    /// S19c: what the chunk did to a keyword definition (absent from the JSON when nil, so
    /// flag/rating/label results keep their bytes).
    public let definition: DefinitionStatus?

    public init(batchID: BatchID, chunkIndex: Int, sequence: Int64, items: [BatchItemOutcome], definition: DefinitionStatus? = nil) {
        self.batchID = batchID
        self.chunkIndex = chunkIndex
        self.sequence = sequence
        self.items = items
        self.definition = definition
    }
}

public struct BatchChunkAcknowledgement: Sendable, Hashable {
    public let commandID: CommandID
    public let sequence: CommandSequence
    public let result: BatchChunkResult
    /// True when the chunk was already recorded and its stored outcome was returned.
    public let replayed: Bool

    public init(commandID: CommandID, sequence: CommandSequence, result: BatchChunkResult, replayed: Bool) {
        self.commandID = commandID
        self.sequence = sequence
        self.result = result
        self.replayed = replayed
    }
}

/// A variant's persisted head as a batch plans it (no recipe bytes: metadata revisions copy them).
public struct VariantMetadataHead: Sendable, Hashable {
    public let variantID: VariantID
    public let head: RevisionID
    public let generation: VariantGeneration
    public let metadata: PhotoMetadata
    public let recipeHash: SHA256Digest
    /// The top of the variant's redo stack (Library ⇧⌘Z planning), if any.
    public let redoTop: RevisionID?

    public init(variantID: VariantID, head: RevisionID, generation: VariantGeneration, metadata: PhotoMetadata, recipeHash: SHA256Digest, redoTop: RevisionID?) {
        self.variantID = variantID
        self.head = head
        self.generation = generation
        self.metadata = metadata
        self.recipeHash = recipeHash
        self.redoTop = redoTop
    }
}

/// An applied batch on the Library undo or redo list.
public struct BatchSummary: Sendable, Hashable {
    public let batchID: BatchID
    public let kind: String
    public let field: String
    public let value: String
    public let scope: BatchScope
    public let label: String
    public let targetCount: Int
    /// Items recorded by its committed chunks (< targetCount after a crash mid-batch:
    /// "applied to N of M", never Saved).
    public let itemCount: Int
    public let firstSequence: CommandSequence
    /// S19c: a keyword definition command without photo targets (no items by design, never
    /// a partial batch).
    public let definitionOnly: Bool

    public init(
        batchID: BatchID, kind: String, field: String, value: String, scope: BatchScope, label: String, targetCount: Int, itemCount: Int,
        firstSequence: CommandSequence, definitionOnly: Bool = false
    ) {
        self.batchID = batchID
        self.kind = kind
        self.field = field
        self.value = value
        self.scope = scope
        self.label = label
        self.targetCount = targetCount
        self.itemCount = itemCount
        self.firstSequence = firstSequence
        self.definitionOnly = definitionOnly
    }

    /// "Rating 3 Stars (50 Photos)", or "… (50 Photos; applied to 20)" for a partial batch.
    public var menuLabel: String {
        guard itemCount < targetCount, !definitionOnly else { return label }
        return label.hasSuffix(")") ? "\(label.dropLast()); applied to \(itemCount))" : "\(label) (applied to \(itemCount))"
    }
}

/// `library_undo_entries.entry_kind` values (an open, bounded token: C19-1(b)). S05a writes only
/// ``batch`` (an applied `batches` row); later kinds add their own table and validation trigger.
public enum LibraryUndoEntryKind {
    public static let batch = "batch"
}

/// The tops of the generic Library undo and redo lists (persisted; ADR-041/048).
public struct LibraryUndoState: Sendable, Hashable {
    /// The top applied batch this version can undo, if the undo list's top is one.
    public let undo: BatchSummary?
    public let redo: BatchSummary?
    /// The top entry when this version cannot undo/redo it (another entry kind, or a batch kind
    /// or scope it does not know): `"<entry kind>"` or `"batch:<kind>"`. The menu item is then
    /// disabled; nothing below it is reachable until a newer version undoes it.
    public let undoUnsupported: String?
    public let redoUnsupported: String?

    public init(undo: BatchSummary?, redo: BatchSummary?, undoUnsupported: String? = nil, redoUnsupported: String? = nil) {
        self.undo = undo
        self.redo = redo
        self.undoUnsupported = undo == nil ? undoUnsupported : nil
        self.redoUnsupported = redo == nil ? redoUnsupported : nil
    }

    public static let empty = LibraryUndoState(undo: nil, redo: nil)
}

/// One recorded item of a batch (undo/redo planning).
public struct BatchItemRecord: Sendable, Hashable {
    public let itemIndex: Int
    public let variantID: VariantID
    public let status: BatchItemStatus
    public let beforeRevision: RevisionID
    public let afterRevision: RevisionID
    /// The metadata of the `before` and `after` revisions (what an undo or redo shows).
    public let beforeMetadata: PhotoMetadata
    public let afterMetadata: PhotoMetadata

    public init(
        itemIndex: Int, variantID: VariantID, status: BatchItemStatus, beforeRevision: RevisionID, afterRevision: RevisionID,
        beforeMetadata: PhotoMetadata = .unmarked, afterMetadata: PhotoMetadata = .unmarked
    ) {
        self.itemIndex = itemIndex
        self.variantID = variantID
        self.status = status
        self.beforeRevision = beforeRevision
        self.afterRevision = afterRevision
        self.beforeMetadata = beforeMetadata
        self.afterMetadata = afterMetadata
    }
}

/// Batches on the catalog's durable edit API (PhotoCatalog implements them on schema 4). Each
/// commit runs in exactly one writer transaction and returns only after COMMIT; replay and
/// errors follow ``EditStore``.
public protocol BatchStore: AnyObject, Sendable {
    func commitMetadataChunk(_ chunk: MetadataSetChunk) async throws -> BatchChunkAcknowledgement
    func commitBatchMoveChunk(_ chunk: BatchMoveChunk) async throws -> BatchChunkAcknowledgement
    /// Persisted heads of these variants (any count; read in bounded slices).
    func metadataHeads(for variants: [VariantID]) async throws -> [VariantMetadataHead]
    func libraryUndoState() async throws -> LibraryUndoState
    /// Every recorded item of a batch, in item order.
    func batchItems(_ batchID: BatchID) async throws -> [BatchItemRecord]
}

/// Bounds of a batch (document 21: "bounded per-item or small-chunk transactions"; the chunk
/// size is a proposed value to measure, S05a brief section 2.5).
public enum BatchLimits {
    /// At most this many targets per chunk (one command, one transaction).
    public static let maximumChunkSize = 500
    public static let maximumTargets = 1_000_000
}

extension BatchMoveAction {
    /// What a Library undo (`direction == .undo`) or redo does to one item of an applied batch,
    /// from the variant's persisted head and redo top (S05a brief section 3, option A; ADR-041):
    /// - an item the batch did not change (`unchanged`) is skipped;
    /// - undo: head = the item's `after` → revert; head = its `before` (already undone, for
    ///   example in Develop) → skip; otherwise conflict (changed since; kept and reported);
    /// - redo: head = `before` with `after` on top of the redo stack → reapply; head = `after`
    ///   → skip; otherwise conflict.
    /// The main actor plans with it and the transaction recomputes it; they must agree.
    public static func classify(
        _ direction: HeadMove.Direction, sourceStatus: BatchItemStatus, before: RevisionID, after: RevisionID, head: RevisionID,
        redoTop: RevisionID?
    ) -> BatchMoveAction {
        guard sourceStatus == .applied else { return .skip }
        switch direction {
        case .undo:
            if head == after { return .revert }
            return head == before ? .skip : .conflict
        case .redo:
            if head == before, redoTop == after { return .reapply }
            return head == after ? .skip : .conflict
        }
    }
}
