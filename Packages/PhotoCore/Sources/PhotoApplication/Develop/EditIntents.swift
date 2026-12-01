import Foundation
import PhotoContracts
import PhotoDomain

/// The intents of S05 commands, encoded once as sorted-key JSON (`CanonicalJSON`) when the
/// command is created. A retry resubmits exactly those bytes (document 30: a retry must carry
/// the original intent; another intent under the same ID is `invalidInput`). The independent
/// verifier (V39/V42) reads them; no file names or paths appear in them.
enum EditIntents {
    struct Edit: Encodable {
        let action = "edit"
        let base: RevisionID
        let event: HistoryEventID
        let expectedGeneration: Int64
        let gesture: GestureID?
        let gestureKind: EditGestureKind?
        let newRevision: RevisionID
        let patch: EditPatch
        let pin: DecoderPin?
        let recipeHash: SHA256Digest
        let variant: VariantID
        /// S09: provenance of an Auto Tone command (the algorithm that computed the values).
        /// Omitted for every other edit, so their intent bytes are unchanged. Never in the recipe.
        var autoToneAlgorithm: Int? = nil
        /// S08: provenance of an Auto white balance command (none is created in this build:
        /// ADR-046 item 4). Omitted for every other edit. Never in the recipe.
        var autoWhiteBalanceAlgorithm: Int? = nil
        /// S17c: the automatic CA estimate this revision stored for a pending `caAuto` (the same
        /// numbers as the recipe's `caAuto.resolved`). Omitted when none was stored, so every other
        /// edit's intent bytes are unchanged.
        var autoCAStored: CAAutoResolutionEncoding? = nil
        /// S19d: the import job whose preset step this is ("Import: Preset …"). Omitted for every
        /// other edit, so their intent bytes are unchanged.
        var importJob: JobID? = nil
    }

    struct Move: Encodable {
        let action: String
        let event: HistoryEventID
        let expectedGeneration: Int64
        let from: RevisionID
        let to: RevisionID
        let variant: VariantID
    }

    struct Recover: Encodable {
        let action = "recover"
        let base: RevisionID
        let checkpointSequence: Int64
        let event: HistoryEventID
        let expectedGeneration: Int64
        let gesture: GestureID
        let newRevision: RevisionID
        let recipeHash: SHA256Digest
        let variant: VariantID
    }

    struct DiscardCheckpoint: Encodable {
        let action = "discardCheckpoint"
        let gesture: GestureID
        let reason: String
        let variant: VariantID
    }

    /// S05a: one chunk of a `metadata.set` batch. The batch ID and every new revision ID are in
    /// it, so a retry never creates a second revision.
    struct BatchSet: Encodable {
        struct Chunk: Encodable {
            let count: Int
            let index: Int
        }

        struct Target: Encodable {
            let baseRevision: RevisionID
            let expectedGeneration: Int64
            let index: Int
            let newRevisionID: RevisionID
            let variant: VariantID
        }

        let action = "metadata.set"
        let batchID: BatchID
        let chunk: Chunk
        let eventLabel: String
        let field: String
        let label: String
        let scope: BatchScope
        let targetCount: Int
        let targets: [Target]
        let value: String
    }

    /// S05a: one chunk of a Library ⌘Z / ⇧⌘Z of a whole batch, with the planned action per item.
    struct BatchMove: Encodable {
        struct Item: Encodable {
            let action: BatchMoveAction
            let expectedGeneration: Int64
            let head: RevisionID
            let index: Int
            let target: RevisionID
            let variant: VariantID
        }

        let action: String
        let batchID: BatchID
        let chunk: BatchSet.Chunk
        let eventLabel: String
        let field: String
        let items: [Item]
        let kind: String
        let label: String
        let sourceBatchID: BatchID
        let targetCount: Int
        let value: String
    }

    /// S04b: one chunk of a decoder upgrade, with each photo's planned base, new revision, the
    /// new recipe's hash (nil: unchanged) and the pins it moves between.
    struct DecoderUpgrade: Encodable {
        struct Target: Encodable {
            let baseRevision: RevisionID
            let expectedGeneration: Int64
            let from: DecoderPin
            let index: Int
            let newRevisionID: RevisionID
            let recipeHash: SHA256Digest?
            let to: DecoderPin
            let variant: VariantID
        }

        let action = "decoder.upgrade"
        let batchID: BatchID
        let chunk: BatchSet.Chunk
        let label: String
        let scope: BatchScope
        let targetCount: Int
        let targets: [Target]
    }

    /// S20b: a History-panel click. `steps` is the path: every step's own command and event IDs
    /// with the revisions it moves between, so a retry writes nothing twice and the verifier
    /// (V102) can match the k events to the move.
    struct HistoryMove: Encodable {
        struct Step: Encodable {
            let command: CommandID
            let event: HistoryEventID
            let from: RevisionID
            let to: RevisionID
        }

        let action = "historyMove"
        let direction: String
        let expectedGeneration: Int64
        let from: RevisionID
        let steps: [Step]
        let to: RevisionID
        let variant: VariantID
    }

    /// S20b: one step of a history move (its own command row; see ``HistoryMove``).
    struct HistoryMoveStep: Encodable {
        /// `undo` or `redo`.
        let action: String
        let event: HistoryEventID
        let expectedGeneration: Int64
        let from: RevisionID
        let index: Int
        /// The `edit.historyMove` command this step belongs to.
        let parent: CommandID
        let to: RevisionID
        let variant: VariantID
    }

    /// S20b snapshot commands (the panel and ⌘N).
    struct SnapshotCreate: Encodable {
        let action = "snapshot.create"
        let name: String
        let revision: RevisionID
        let snapshot: SnapshotID
        let variant: VariantID
    }

    struct SnapshotApply: Encodable {
        let action = "snapshot.apply"
        let base: RevisionID
        let event: HistoryEventID
        let expectedGeneration: Int64
        let newRevision: RevisionID
        let recipeHash: SHA256Digest
        let snapshot: SnapshotID
        let variant: VariantID
    }

    struct SnapshotRename: Encodable {
        let action = "snapshot.rename"
        let name: String
        let snapshot: SnapshotID
        let variant: VariantID
    }

    struct SnapshotUpdate: Encodable {
        let action = "snapshot.update"
        let newSnapshot: SnapshotID
        let revision: RevisionID
        let snapshot: SnapshotID
        let variant: VariantID
    }

    struct SnapshotDelete: Encodable {
        let action = "snapshot.delete"
        let snapshot: SnapshotID
        let variant: VariantID
    }

    static func encode<Value: Encodable>(_ value: Value) throws(PhotoError) -> Data {
        try CanonicalJSON.encode(value)
    }
}
