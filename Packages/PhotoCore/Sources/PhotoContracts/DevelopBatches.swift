import Foundation
import PhotoDomain

// Develop batches (S20a; S20 brief sections 2.2–2.5; ADR-051 item 1): Paste, Paste from
// Previous, Sync, Reset and per-photo Auto Tone (and, since INT-2, S16's Library Rotate Left /
// Right and Flip Horizontal / Vertical) over a frozen target list, on the S05a batch
// tables (`batches`, `batch_items`, `library_undo_entries`; no migration). A batch is split into
// chunks of ≤500 targets; each chunk is one command and one writer transaction. Each applied
// item is one `edit` revision of its photo (one step of its own Develop history); the batch is
// one entry of the generic Library undo list, undone and redone by the S05a batch moves.
//
// The chunk's intent carries only identities (batch, kind, checked rows, source, targets with
// their predicted base and pre-assigned new revision). The merged recipes are computed per
// chunk, outside the transaction, from immutable revisions, and the result records every item's
// outcome with its recipe hash and reason.

/// The canonical text of `batches.value` for a develop batch (sorted-key JSON, ≤4096 bytes).
public struct DevelopBatchValue: Sendable, Hashable, Codable {
    public struct Source: Sendable, Hashable, Codable {
        /// `revision` (paste, paste from previous, sync), `baseline` (reset: each target's own
        /// import baseline), `auto` (Auto Tone: computed per photo), `relative` (INT-2: the
        /// Library turns and flips, each target's own head turned or flipped; the batch kind
        /// says which) or `defaults` (S22b Reset to Defaults: each target's neutral recipe).
        public let kind: String
        public let variant: VariantID?
        public let revision: RevisionID?
        public let recipeHash: SHA256Digest?
        /// Auto only: the provider and its algorithm version (`OP-AUTO-1/1`).
        public let provider: String?

        public init(kind: String, variant: VariantID? = nil, revision: RevisionID? = nil, recipeHash: SHA256Digest? = nil, provider: String? = nil) {
            self.kind = kind
            self.variant = variant
            self.revision = revision
            self.recipeHash = recipeHash
            self.provider = provider
        }

        public static let revisionKind = "revision"
        public static let baselineKind = "baseline"
        public static let autoKind = "auto"
        public static let relativeKind = "relative"
        /// S22b Reset to Defaults: each target's neutral recipe (no stored source).
        public static let defaultsKind = "defaults"
        /// Update to Current Process (ADR-100.1): each target brought to the current process; `provider` names it.
        public static let processKind = "process"
    }

    /// The checked rows, sorted.
    public let items: [SettingsItemID]
    public let source: Source

    public init(items: Set<SettingsItemID>, source: Source) {
        self.items = items.sorted()
        self.source = source
    }

    public static let maximumByteCount = 4096

    /// The stored text, or `invalidInput` when it would not fit the column (never truncated).
    public func storedText() throws(PhotoError) -> String {
        let data = try CanonicalJSON.encode(self)
        guard data.count <= Self.maximumByteCount else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the settings list of a develop batch is \(data.count) bytes; allowed 4096")
        }
        return String(decoding: data, as: UTF8.self)
    }
}

/// One target of a develop chunk: the predicted head and generation its transaction requires
/// (else `staleGeneration` rolls back the whole chunk), and the pre-assigned ID of the revision
/// it creates when its settings change.
public struct DevelopBatchTarget: Sendable, Hashable {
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

/// One chunk of a develop batch. `intent` is the exact sorted-key JSON it was first submitted
/// with; a retry with the same command ID must carry the same bytes and gets the recorded result.
public struct DevelopBatchChunk: Sendable, Hashable {
    public let commandID: CommandID
    public let intent: Data
    /// `kind` is a ``DevelopBatchKind`` raw value, `role` is `apply`, `field` is `settings`.
    public let header: BatchHeader
    public let chunkIndex: Int
    /// The history label of each applied item: "Sync Settings (batch of 50)".
    public let eventLabel: String
    public let targets: [DevelopBatchTarget]

    public init(commandID: CommandID, intent: Data, header: BatchHeader, chunkIndex: Int, eventLabel: String, targets: [DevelopBatchTarget]) {
        self.commandID = commandID
        self.intent = intent
        self.header = header
        self.chunkIndex = chunkIndex
        self.eventLabel = eventLabel
        self.targets = targets
    }

    /// `commands.kind` of the chunk (= `batches.kind`).
    public var kind: String { header.kind }
}

/// What one target's computation decided, before the transaction.
public enum DevelopTargetOutcome: Sendable, Hashable {
    /// A new revision with these exact recipe bytes (strictly decodable for the target's asset).
    case apply(recipe: Data, recipeHash: SHA256Digest)
    /// The checked settings already hold: no revision, no history event.
    case unchanged
    /// Left exactly as it is, with the reason (a ``SettingsSkipReason`` token).
    case skip(reason: String)
    /// The photo changed since the command was issued: kept and reported.
    case conflict(reason: String)
}

public struct DevelopTargetPlan: Sendable, Hashable {
    public let itemIndex: Int
    public let outcome: DevelopTargetOutcome
    /// Checked rows that did not apply to this photo (`rowID:reason`).
    public let notes: [String]

    public init(itemIndex: Int, outcome: DevelopTargetOutcome, notes: [String] = []) {
        self.itemIndex = itemIndex
        self.outcome = outcome
        self.notes = notes
    }
}

/// A variant's persisted head as a develop batch plans it, with its import baseline (Reset).
public struct DevelopHead: Sendable, Hashable {
    public let variantID: VariantID
    public let assetID: AssetID
    public let head: RevisionID
    public let generation: VariantGeneration
    public let recipe: Data
    public let recipeHash: SHA256Digest
    /// The Reset target: `variants.baseline_revision` (S20c; a virtual copy's is its master's
    /// import baseline), or the variant's parentless first revision on a catalog without that
    /// column. Nil only for a damaged history.
    public let baselineRevision: RevisionID?
    public let baselineRecipe: Data?
    /// Batch B1-H: the asset's oriented source size as the catalog declares it (width and height
    /// swapped for EXIF orientations 5…8). A copied or reset Transform or lens distortion refits a
    /// crop whose Constrain is on with it (``SettingsMergeContext/geometrySource``). Nil: unknown
    /// (the crop is then left as it is). The decoded size may differ from the declared one by a
    /// few pixels; the refit works in the crop's normalized frame.
    public let geometrySource: GeometrySourceSize?
    /// Batch B1-H (orchestrator decision 4, corrected 2026-10-12): whether the photo is still in
    /// its **import state**: no develop-changing user command stands since the import. Every
    /// revision from the head back to the baseline was made by the import (its preset step, its
    /// metadata step) or by a metadata-only command (flags, ratings, labels, keywords, title,
    /// caption); an edit that was undone is not on that way. Read from the commands' own records,
    /// never from recipe bytes. Nil: the store did not say (the import-defaults scope then falls
    /// back to "the head is the baseline revision").
    public let asImported: Bool?

    public init(
        variantID: VariantID, assetID: AssetID, head: RevisionID, generation: VariantGeneration, recipe: Data, recipeHash: SHA256Digest,
        baselineRevision: RevisionID?, baselineRecipe: Data?, geometrySource: GeometrySourceSize? = nil, asImported: Bool? = nil
    ) {
        self.geometrySource = geometrySource
        self.asImported = asImported
        self.variantID = variantID
        self.assetID = assetID
        self.head = head
        self.generation = generation
        self.recipe = recipe
        self.recipeHash = recipeHash
        self.baselineRevision = baselineRevision
        self.baselineRecipe = baselineRecipe
    }
}

/// Develop batches on the catalog's durable edit API (PhotoCatalog implements them on schema 4
/// and later). The commit runs in exactly one writer transaction and returns only after COMMIT;
/// replay and errors follow ``EditStore``.
public protocol DevelopBatchStore: AnyObject, Sendable {
    /// Commits one chunk with the outcomes computed for its targets (`plans` in target order).
    /// - Every target's head and generation must equal the chunk's (else `staleGeneration`).
    /// - `apply`: a new revision through the single revision-insert path, copying the base's
    ///   flag, rating, label and artifact rows; a history event `action='edit'`; the head
    ///   advanced; the photo's redo stack cleared. An `apply` whose recipe hash equals the
    ///   base's is recorded `unchanged`.
    /// - `unchanged`, `skip`, `conflict`: an item row only; the photo is not touched.
    /// - Chunk 0 inserts the `batches` row, pushes it on the Library undo list and clears the
    ///   Library redo list.
    func commitDevelopChunk(_ chunk: DevelopBatchChunk, plans: [DevelopTargetPlan]) async throws -> BatchChunkAcknowledgement
    /// The persisted heads of these variants with their recipe bytes (any count; read in
    /// windows of ``DevelopBatchLimits/readWindow`` rows).
    func developHeads(for variants: [VariantID]) async throws -> [DevelopHead]
    /// The catalog's newest develop batch (`role='apply'`, a ``DevelopBatchKind`` kind; by its
    /// first chunk's sequence) with its recorded item count, or nil when there is none. Fewer
    /// items than targets means it stopped before its end (ADR-061 item 4: a quit, a crash or a
    /// catalog close, or a discarded save failure or a cancelled Auto Tone in that session). The
    /// interrupted-batch notice is derived from this catalog state, never from a preference.
    func latestDevelopBatch() async throws -> BatchSummary?
}

public enum DevelopBatchLimits {
    /// Head recipes are read and merged in windows of this many rows (document 26: "≤32
    /// descriptors in memory"; C20-22), although a chunk commits up to 500 targets.
    public static let readWindow = 32
    /// At most this many checked rows in one batch (the value column is also bounded by bytes).
    public static let maximumItems = 256
}

/// Resolves the decoder a photo's own inspection selects (S05 D4-2), for a destination whose
/// head still has its import baseline's `providerDefault`. Nil when the original cannot be
/// inspected now (offline, missing, changed or unsupported): the item is then skipped with
/// `decoderUnresolved`, exactly as a single edit of such a photo is refused.
public protocol DecoderPinResolving: Sendable {
    func decoderPin(for variantID: VariantID) async -> DecoderPin?
    /// What a batch writes for the photo's decoder: its pin, nothing for a Lightroom Smart Preview
    /// proxy (S23c), or `unresolved` (the item is skipped with `decoderUnresolved`).
    func pinDecision(for variantID: VariantID) async -> DecoderPinDecision
}

/// The decoder an edit revision of an unpinned camera-RAW head records (S05 D4-2).
public enum DecoderPinDecision: Sendable, Hashable {
    /// The photo's own inspection resolved this decoder: the revision pins it.
    case pin(DecoderPin)
    /// S23c (B1-J INDEX item 117, C3): an offline Lightroom original edited on its kept Smart
    /// Preview. Nothing is pinned (the proxy's decoder is not the original's), exactly as a
    /// Develop edit on the proxy; the first edit after the relink pins.
    case unpinnedLightroomProxy
    /// The decoder cannot be resolved now: nothing is written.
    case unresolved
}

public extension DecoderPinResolving {
    /// A resolver that knows nothing of proxies: the pin, or `unresolved`.
    func pinDecision(for variantID: VariantID) async -> DecoderPinDecision {
        if let pin = await decoderPin(for: variantID) { return .pin(pin) }
        return .unresolved
    }
}

/// Computes the outcomes of one chunk's targets, outside any transaction (PhotoApplication
/// implements it for fixed-source batches and for precomputed Auto Tone items).
public protocol DevelopChunkPlanning: Sendable {
    func plans(for chunk: DevelopBatchChunk) async throws -> [DevelopTargetPlan]
}

/// Per-photo Auto Tone (S20 brief section 2.5; C-17): the algorithm lives with the Basic tone
/// operator (S09). S20a's batch job is written against this protocol; while no provider is
/// registered the command is unavailable and says why.
public protocol AutoToneProviding: Sendable {
    /// The provider and algorithm version recorded in the batch (`OP-AUTO-1/1`): a token.
    var identifier: String { get }
    /// The rows Auto Tone assigns (recorded in the batch as its item list).
    var items: Set<SettingsItemID> { get }
    /// The recipe with this photo's own Auto values, computed from an analysis of this photo
    /// under `recipe` (its head), or nil when the photo cannot be analyzed now (offline,
    /// missing, unsupported). The heavy analysis runs under the provider's own heavy-lane
    /// descriptor; it must honor `isCancelled` between its stages.
    func autoTone(for variantID: VariantID, recipe: DevelopRecipe, isCancelled: @escaping @Sendable () -> Bool) async throws -> DevelopRecipe?
}

/// Update to Current Process (ADR-100.1, ADR-101): the facts a photo's pending process steps need, read from its
/// original (the catalog's verified file: same size and modification time as at import). Nil when the original is
/// unavailable now (offline, missing, changed, unreadable): the photo is then skipped and keeps its process.
public protocol ProcessInputsResolving: Sendable {
    func processInputs(for variantID: VariantID, steps: [ProcessUpdateStep]) async -> ProcessUpdateInputs?
}
