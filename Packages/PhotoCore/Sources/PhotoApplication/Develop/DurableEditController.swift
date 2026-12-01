import Foundation
import Observation
import PhotoContracts
import PhotoDomain

/// The durable command path on the main actor (S05 brief sections 2–3; documents 12, 21, 26,
/// 33; ADR-040). It replaces S04's in-memory sink and supersedes ADR-039 item 1.
///
/// - **Submission.** A completed gesture becomes one command with a pre-assigned command ID,
///   new revision ID and history event ID. Its base is the *predicted* head (the last
///   acknowledged head plus every queued head move), so a second gesture queues behind a
///   pending one without waiting. The recipe is computed and passed through the write-time
///   self-consistency gate outside any transaction; the committer actor writes it.
/// - **Order.** Every user command runs through one serial chain, so commands reach the
///   committer in the order the user issued them. Undo/redo wait until their variant's earlier
///   commands are acknowledged, then read the persisted history (`parent(head)`, the redo top).
/// - **Saved.** Shown only when nothing is pending or failed; it names the exact revision.
///   A failure halts the queue and raises the persistent banner (Retry / Keep for Recovery /
///   Discard Unsaved; document 33). Admission is bounded (16): beyond it the slider waits.
/// - **Checkpoints.** While a gesture changes the value, its transient recipe is checkpointed
///   1 s after the gesture began and then at most once per second (``CheckpointCadence``).
/// - **Launch recovery.** After a writable open, before Develop shows a variant, each
///   checkpoint whose base is still the head becomes a "Recovered …" revision (⌘Z removes it);
///   a stale one is discarded by a logged command (ADR-040 item 2).
/// - **Flags, ratings, labels (S05a, ADR-041).** A key press or menu command is one batch over
///   the frozen targets (the Library selection, or Develop's active photo), split into chunks
///   of ≤500 targets and handed to the committer as **one** admission slot. The predicted
///   value is shown at once (badges with "saving"; C5a-6), Saved only after every chunk is
///   acknowledged, and a Discard reverts the prediction to the acknowledged values. Library
///   ⌘Z/⇧⌘Z undo/redo the newest batch as one unit from the persisted Library list, item by
///   item (reverted/skipped/conflict); in Develop a rating is one step of the photo's history.
/// - **History and Snapshots panels (S20b, ADR-051 item 2).** A click on a History step is one
///   command (``moveHistory(_:to:)``) planned from the persisted history after the photo's
///   earlier commands are acknowledged: k undo or redo steps in one transaction, the clicked
///   step shown at once. Snapshot commands run through the same chain and committer, so they
///   keep their order with edits; create, rename, update and delete move no head (Saved then
///   names the snapshot), apply is a new revision that keeps the current flag, rating and label.
///   ``historyRevision`` and ``snapshotsRevision`` tell the panels to read again.
/// - **Develop batches (S20a, ADR-051 item 1).** Paste, Paste from Previous, Sync and Reset are one
///   batch over the frozen targets: one Library undo entry, one history step per changed photo.
///   The batch is driven chunk by chunk (≤500 targets): each chunk is its own command, queued
///   only after the one before it is acknowledged, so **the user's own edits are saved between
///   chunks** (they wait for at most the chunk in flight) and at once while the batch is paused.
///   A chunk's outcomes (applied, unchanged, skipped, conflict, with reasons) are computed in the
///   committer from immutable revisions just before its transaction, so nothing is predicted: the
///   photos show the new settings when their chunk is acknowledged, and the command chain waits
///   for that one chunk only. A target whose settings the user changed after the command was
///   issued is kept (`conflict`). Per-photo Auto Tone streams one photo per chunk through the same
///   path (``AutoToneBatchJob``).
@MainActor
@Observable
public final class DurableEditController: DurableEditService {
    public struct Services: Sendable {
        public let codec: any RecipeCodec
        public let digester: any ContentDigester
        public let barriers: (any FaultBarrierHook)?
        public let osRawIdentity: @Sendable () -> String?
        /// Monotonic seconds (checkpoint cadence and acknowledgement latency).
        public let now: @Sendable () -> Double

        public init(
            codec: any RecipeCodec, digester: any ContentDigester, barriers: (any FaultBarrierHook)? = nil,
            osRawIdentity: @escaping @Sendable () -> String? = { nil },
            now: @escaping @Sendable () -> Double = { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
        ) {
            self.codec = codec
            self.digester = digester
            self.barriers = barriers
            self.osRawIdentity = osRawIdentity
            self.now = now
        }
    }

    /// The persistent save-failure banner (document 33).
    public struct SaveFailure: Sendable, Hashable {
        public let code: PhotoErrorCode
        public let commandID: CommandID?
        public let message: String
        /// Retry resubmits the same commands (offered unless the code is permanent).
        public let canRetry: Bool
        /// Keep for Recovery is offered only when a held gesture already has a durable checkpoint.
        public let canKeepForRecovery: Bool
        public let diagnostic: String
    }

    /// Ledger events for UI-test evidence (the app writes them only under the UI-test guard).
    public enum Event: Sendable {
        case submitted(commandID: CommandID, variantID: VariantID, kind: String, label: String, hundredths: Int?)
        case queued(commandID: CommandID, variantID: VariantID, kind: String, base: RevisionID, expectedGeneration: Int64,
                    newRevision: RevisionID, recipeHash: SHA256Digest?)
        case acknowledged(EditAcknowledgement, kind: String, latencySeconds: Double)
        case failed(commandID: CommandID?, code: PhotoErrorCode, diagnostic: String)
        case refused(reason: String)
        case checkpoint(gestureID: GestureID, variantID: VariantID, outcome: String, sequence: Int64)
        case recovered(EditAcknowledgement, gestureID: GestureID)
        case discardedCheckpoint(gestureID: GestureID, variantID: VariantID, reason: String)
        /// The checkpoint of a cancelled gesture could not be deleted (`code`: the store's error code);
        /// it may be recovered at the next launch.
        case checkpointDeleteFailed(gestureID: GestureID, variantID: VariantID, code: String)
        case recoveryFailed(code: PhotoErrorCode, diagnostic: String)
        case retried(count: Int)
        case discarded(count: Int, preservedRecovery: Bool, checkpointsDeleted: Bool)
        case nothingToChange(kind: String, variantID: VariantID)
        /// S05a: a batch (apply, or a Library undo/redo) was accepted with its frozen targets
        /// (undo/redo: the targets are known once planned).
        case batchSubmitted(commandID: CommandID, batchID: BatchID, role: BatchRole, field: String, value: String, scope: BatchScope?,
                            targets: [VariantID], label: String)
        case batchQueued(commandIDs: [CommandID], batchID: BatchID, role: BatchRole, sourceBatchID: BatchID?, items: Int,
                         predictedMoves: Int, targets: [VariantID])
        case batchAcknowledged(batchID: BatchID, role: BatchRole, sequences: [Int64], counts: [String: Int], latencySeconds: Double,
                               replayed: Bool)
        /// Every target already had the value: nothing was submitted (C5a: no empty batch).
        case metadataUnchanged(field: String, value: String, targets: Int)
        /// S20b: a history move was planned and handed to the committer: its direction, path
        /// ends and every step's own command ID (the events of the move carry those).
        case historyMoveQueued(commandID: CommandID, variantID: VariantID, direction: String, from: RevisionID, to: RevisionID,
                               expectedGeneration: Int64, stepCommands: [CommandID], recipeHash: SHA256Digest)
        /// S20b: a snapshot command that moves no head was handed to the committer.
        case snapshotQueued(commandID: CommandID, variantID: VariantID, kind: String, snapshotID: SnapshotID, revision: RevisionID?,
                            name: String?)
        case snapshotAcknowledged(commandID: CommandID, variantID: VariantID?, kind: String, snapshotID: SnapshotID, sequence: Int64,
                                  latencySeconds: Double)
        /// S20a: one chunk of a develop batch was committed (exact progress: its item counts).
        case developChunkCommitted(commandID: CommandID, batchID: BatchID, chunkIndex: Int, sequence: Int64, counts: [String: Int],
                                   cancelled: Bool)
        /// S20a: a develop batch ended (every chunk acknowledged; a cancelled one has `skipped` items).
        case developBatchFinished(batchID: BatchID, kind: String, total: Int, counts: [String: Int], cancelled: Bool,
                                  latencySeconds: Double)
    }

    // MARK: Observable state

    public private(set) var saveState: SaveState = .nothingToSave
    public private(set) var failure: SaveFailure?
    /// "Recovered 1 unfinished edit" after launch recovery (nonmodal; cleared by the UI).
    public private(set) var recoveryNotice: String?
    /// A note after Discard when a checkpoint could not be deleted.
    public private(set) var discardNote: String?
    /// False while launch recovery runs (Develop waits before reading a variant).
    public private(set) var isReady = true
    public private(set) var isWritable = false
    /// A catalog is open (possibly read-only, or an older schema without edits).
    public private(set) var isCatalogOpen = false
    /// Photos whose unsaved gesture was kept for recovery (Keep for Recovery) and is not yet
    /// restored. Their checkpoint is promoted to a "Recovered" revision as soon as writes
    /// succeed again; until then edits, undo and redo on them wait, so nothing can supersede or
    /// stale the kept checkpoint (S05 review: never lose a kept edit silently).
    public private(set) var keptForRecovery: Set<VariantID> = []
    /// S23c (B1-J INDEX item 117, C3): the last refused ``submit(_:to:gesture:)``, until the next
    /// accepted one (Develop shows it for its photo; a refusal is never a silent snap-back).
    public private(set) var lastEditRefusal: EditRefusal?
    public var pendingCount: Int { pending.count }
    /// S05a: the tops of the persisted Library undo/redo lists (refreshed after every batch).
    public private(set) var libraryUndo: LibraryUndoState = .empty
    /// S05a: a nonmodal note after a Library undo/redo that kept changed photos
    /// ("1 photo changed since; kept").
    public private(set) var batchNotice: String?
    /// S05a: bumped whenever a predicted flag/rating/label changes (views that show them refresh).
    public private(set) var metadataRevision = 0
    /// S20b: bumped whenever a photo's persisted history may have changed (an acknowledged head
    /// move, a recovery, a discard, another catalog): the History panel reads again.
    public private(set) var historyRevision = 0
    /// S20b: bumped whenever a photo's snapshots may have changed (an acknowledged snapshot
    /// command, a discard, another catalog): the Snapshots panel reads again.
    public private(set) var snapshotsRevision = 0
    /// S20a: the running Paste / Sync / Reset batch (the footer: progress, Pause, Cancel), or nil.
    public private(set) var developProgress: DevelopBatchProgress?
    /// S20a: what the last finished develop batch did (the nonmodal report), until dismissed.
    public private(set) var developReport: DevelopBatchReport?
    /// S20a: a develop batch is still adding items (a running or paused Paste / Sync / Reset, or
    /// Auto Tone on each photo): Library ⌘Z / ⇧⌘Z wait for it, and their titles say for what.
    public private(set) var streamedBatch: BatchID?
    public private(set) var streamedBatchName = "Auto Tone"

    // MARK: Callbacks (composition root)

    @ObservationIgnored public var onEvent: ((Event) -> Void)?
    /// A command's head move was durably acknowledged (grid invalidation, Develop reload).
    @ObservationIgnored public var onHeadAcknowledged: ((VariantID, EditAcknowledgement) -> Void)?
    /// The predicted head changed without a gesture (undo/redo queued, discard): show it.
    @ObservationIgnored public var onPredictedHeadChanged: ((VariantID, DevelopRecipe) -> Void)?
    /// ⌘Z/⇧⌘Z found nothing to do (the UI beeps).
    @ObservationIgnored public var onNothingToChange: (() -> Void)?
    /// S05a: the predicted flag/rating/label of these variants changed (submitted, planned,
    /// discarded or reloaded): badges refresh from ``displayedMetadata(_:acknowledged:)``.
    @ObservationIgnored public var onPredictedMetadataChanged: ((Set<VariantID>) -> Void)?
    /// S05a: a batch's moves of these variants were durably acknowledged (descriptors and the
    /// Develop record are read again; recipe hashes are unchanged, so no preview is invalidated).
    @ObservationIgnored public var onMetadataAcknowledged: ((Set<VariantID>) -> Void)?
    /// S05a: a photo's display name (file name) for notices, when the app knows it.
    @ObservationIgnored public var photoName: ((VariantID) -> String?)?
    /// S05a: the chunk size of batches (≤500; tests inject a small one to exercise chunking).
    @ObservationIgnored public var batchChunkSize = BatchLimits.maximumChunkSize
    /// S19c: a batch was durably acknowledged: the photos whose head moved, and whether a keyword
    /// definition changed (the Metadata, Keywording and Keyword List panels read the Saved state again).
    @ObservationIgnored public var onBatchAcknowledged: ((Set<VariantID>, Bool) -> Void)?
    /// S20a: develop settings of these variants were durably changed by a batch (or by a Library
    /// undo/redo of one): thumbnails and previews of the old heads are stale. The new recipe hash
    /// is given for applied items.
    @ObservationIgnored public var onRecipesAcknowledged: ((Set<VariantID>, [VariantID: SHA256Digest]) -> Void)?
    /// S20a: resolves the decoder of a destination that still has its import baseline (D4-2).
    @ObservationIgnored public var pinResolver: (any DecoderPinResolving)?
    /// S17b: re-resolves copied lens assignments in Paste and Sync (nil: destinations keep their own).
    @ObservationIgnored public var lensResolver: (any LensRecipeResolving)?
    /// ADR-083 item 4 (batch B1-H): each photo's recorded import-defaults step, for Reset (nil: Reset goes to the
    /// import baseline).
    @ObservationIgnored public var importDefaultsBaseline: (any ImportDefaultsBaselineReading)?
    /// S18b: checks copied camera looks in Paste and Sync (nil: a look is never written onto another photo).
    @ObservationIgnored public var cameraLookChecker: (any CameraLookRecipeChecking)?
    /// S20a: the settings rows of the running build.
    @ObservationIgnored public var settingsRegistry = SettingsRegistry.current
    /// S17c: the automatic lateral-CA estimates Develop made for photos whose `caAuto` is pending; a
    /// photo's next edit stores its estimate in the new revision (S17 brief section 6). Bounded.
    @ObservationIgnored private var autoCAEstimates: [VariantID: CAAutoResolution] = [:]

    // MARK: Private state

    struct PendingCommand {
        enum Kind: String {
            case edit, undo, redo, batch, batchUndo, batchRedo
            /// S20b: a History-panel click, and the snapshot commands.
            case historyMove, snapshotApply, snapshotCreate, snapshotRename, snapshotUpdate, snapshotDelete
        }
        let commandID: CommandID
        let variantID: VariantID
        let kind: Kind
        var label: String
        let gestureID: GestureID?
        /// The `commands.kind` of an edit (`edit.exposure`, `edit.tone`, `edit.autoTone`; S09).
        var commandKind = EditCommandKind.exposure
        let submittedAt: Double
        /// Handed to the committer (as opposed to still being computed in the chain).
        var queued = false
        /// S05a batches: every variant whose head the batch may move (undo/redo: once planned).
        var targets: Set<VariantID> = []
        var batchID: BatchID?
        /// S05a batches: the per-photo history label ("Rating 3 Stars (batch of 50)").
        var eventLabel = ""
        /// Submission order: a later submission's prediction is never overwritten by an
        /// earlier command's (late) plan.
        var serial = 0
        /// S04b: a batch whose items get new recipe bytes (a decoder upgrade, or a Library
        /// undo/redo of one): the acknowledged recipe is then not the predicted one.
        var changesRecipe = false
        /// What the save-failure banner calls a batch (S19c: "the metadata change").
        var changeNoun = "the flag, rating or label change"
        /// S20a: a develop batch (`kind == .batch`): its command kind.
        var developKind: DevelopBatchKind?
        /// S20a: the command may change recipes of `targets` (a develop batch, or a Library
        /// undo/redo of one), unlike a flag/rating/label batch.
        var changesRecipes = false
        /// S20a: the footer's progress and the report follow this batch (Paste, Sync, Reset).
        var tracksProgress = false
        /// S20a: false for a streamed chunk that is not the last of its batch (no
        /// `batchAcknowledged` ledger event yet).
        var announcesEnd = true
        /// S20a: the frozen number of targets of the whole batch (a streamed chunk has one).
        var batchTargetCount = 0

        func touches(_ variant: VariantID) -> Bool {
            variantID == variant || targets.contains(variant)
        }

        var isBatch: Bool { kind == .batch || kind == .batchUndo || kind == .batchRedo }

        /// S20b: snapshot create, rename, update and delete never move a head or change a recipe.
        var movesHead: Bool {
            switch kind {
            case .snapshotCreate, .snapshotRename, .snapshotUpdate, .snapshotDelete: false
            default: true
            }
        }

        var isSnapshotOnly: Bool { !movesHead }
    }

    struct PredictedHead {
        let revision: RevisionID
        let generation: VariantGeneration
        /// Nil for a variant only a batch has touched (metadata revisions copy the recipe; it
        /// is filled in when Develop loads the variant or an edit needs it).
        var recipe: DevelopRecipe?
        var metadata: PhotoMetadata
    }

    /// The last acknowledged command (the Saved value).
    enum LastSaved {
        case revision(CommandSequence, RevisionID)
        case batch(CommandSequence, BatchID, Int)
        /// S20b: a snapshot command that moved no head.
        case snapshot(CommandSequence, SnapshotID)

        var sequence: CommandSequence {
            switch self {
            case .revision(let sequence, _), .batch(let sequence, _, _), .snapshot(let sequence, _): sequence
            }
        }
    }

    /// A predicted flag/rating/label value and the submission serial that set it.
    struct OverlayField<Value> {
        let value: Value
        let serial: Int
    }

    struct MetadataOverlay {
        var pick: OverlayField<Pick>?
        var rating: OverlayField<Rating>?
        var colorLabel: OverlayField<ColorLabel>?

        func applied(to metadata: PhotoMetadata) -> PhotoMetadata {
            var result = metadata
            if let pick { result.pick = pick.value }
            if let rating { result.rating = rating.value }
            if let colorLabel { result.colorLabel = colorLabel.value }
            return result
        }

        /// Sets one field unless a later submission already set it.
        mutating func set(_ value: MetadataValue, serial: Int) {
            switch value {
            case .pick(let pick) where (self.pick?.serial ?? .min) <= serial: self.pick = OverlayField(value: pick, serial: serial)
            case .rating(let rating) where (self.rating?.serial ?? .min) <= serial: self.rating = OverlayField(value: rating, serial: serial)
            case .colorLabel(let label) where (self.colorLabel?.serial ?? .min) <= serial:
                self.colorLabel = OverlayField(value: label, serial: serial)
            default: break
            }
        }

        mutating func set(_ metadata: PhotoMetadata, serial: Int) {
            set(.pick(metadata.pick), serial: serial)
            set(.rating(metadata.rating), serial: serial)
            set(.colorLabel(metadata.colorLabel), serial: serial)
        }

        /// Forgets the fields this serial set (its prediction never happened).
        mutating func clear(serial: Int) {
            if pick?.serial == serial { pick = nil }
            if rating?.serial == serial { rating = nil }
            if colorLabel?.serial == serial { colorLabel = nil }
        }
    }

    struct ActiveGesture {
        let gestureID: GestureID
        let variantID: VariantID
        let pin: DecoderPin?
        /// The patch of the gesture's current value (S09: any slider, not only Exposure).
        var patch: EditPatch
        var cadence: CheckpointCadence
        var loop: Task<Void, Never>?
        var lastWrite: Task<Void, Never>?
        var checkpointed = false
    }

    // S19c: the members below marked internal (not private) are used by the descriptive
    // extension in `Library/DurableEditController+Descriptive.swift`.
    @ObservationIgnored let services: Services
    @ObservationIgnored private var store: (any EditStore)?
    @ObservationIgnored var batchStore: (any BatchStore)?
    /// S19c: descriptive metadata, keywords and templates (nil on a catalog without them).
    @ObservationIgnored var descriptiveStore: (any DescriptiveStore)?
    /// S20b: history moves and snapshot rename/update (nil on a catalog without them).
    @ObservationIgnored var historyStore: (any HistoryStore)?
    /// S20a: develop batches (Paste, Sync, Reset, Auto Tone).
    @ObservationIgnored var developStore: (any DevelopBatchStore)?
    /// S20a: chain steps waiting for the end of a batch command (its items, or nil when it was
    /// discarded or dropped), and ends that arrived before their step waited.
    @ObservationIgnored private var batchEndWaiters: [CommandID: CheckedContinuation<[BatchItemOutcome]?, Never>] = [:]
    @ObservationIgnored private var batchEnds: [CommandID: [BatchItemOutcome]] = [:]
    @ObservationIgnored private var awaitedBatches: Set<CommandID> = []
    /// S20a: the running Paste / Sync / Reset and its driver's pause waiters.
    @ObservationIgnored private var developRun: DevelopRun?
    @ObservationIgnored private var developPauseWaiters: [CheckedContinuation<Void, Never>] = []
    /// S20a: the batch command whose end the command chain is waiting for (set before it is
    /// handed to the committer), if any.
    @ObservationIgnored private var chainWaitsForBatch: CommandID?
    @ObservationIgnored var committer: EditCommitter?
    @ObservationIgnored var epoch = 0
    @ObservationIgnored var pending: [PendingCommand] = []
    /// Commands computed while the committer was halted; enqueued again on Retry.
    @ObservationIgnored private var held: [EditCommitter.Command] = []
    @ObservationIgnored var heads: [VariantID: PredictedHead] = [:]
    /// S23c: photos last prepared as a Lightroom Smart Preview proxy (see ``prepare(_:)``).
    @ObservationIgnored var lightroomProxies: Set<VariantID> = []
    @ObservationIgnored private var history: [VariantID: VariantHistoryState] = [:]
    @ObservationIgnored private var lastSaved: LastSaved?
    @ObservationIgnored private var overlay: [VariantID: MetadataOverlay] = [:]
    @ObservationIgnored private var serial = 0
    @ObservationIgnored private var gesture: ActiveGesture?
    /// Gestures whose checkpoint is durable and whose final commit is still pending.
    @ObservationIgnored private var checkpointedGestures: Set<GestureID> = []
    @ObservationIgnored private var keptGestures: [VariantID: Set<GestureID>] = [:]
    @ObservationIgnored private var keptRestoreLoop: Task<Void, Never>?
    /// Seconds between attempts to restore kept edits while writes still fail.
    @ObservationIgnored public var keptRestoreInterval: Double = 3
    @ObservationIgnored private var chain: Task<Void, Never>?
    @ObservationIgnored private var changeWaiters: [CheckedContinuation<Void, Never>] = []
    /// S19b: the ticket of the ``runInSubmissionOrder(_:)`` step whose body is running, or nil.
    @ObservationIgnored private var submissionTicket: Int?
    @ObservationIgnored private var readyWaiters: [CheckedContinuation<Void, Never>] = []

    public init(services: Services) {
        self.services = services
    }

    // MARK: Catalog lifecycle

    /// The open catalog changed. The caller has drained (or deliberately dropped) pending
    /// commands first. A writable schema-3 store runs launch recovery before ``isReady``.
    public func catalogChanged(
        store: (any EditStore)?, writable: Bool, catalogOpen: Bool? = nil, batchStore: (any BatchStore)? = nil,
        descriptiveStore: (any DescriptiveStore)? = nil, historyStore: (any HistoryStore)? = nil
    ) {
        epoch += 1
        isCatalogOpen = catalogOpen ?? (store != nil)
        gesture?.loop?.cancel()
        gesture = nil
        pending = []
        held = []
        heads = [:]
        lightroomProxies = []
        lastEditRefusal = nil
        autoCAEstimates = [:]
        history = [:]
        lastSaved = nil
        checkpointedGestures = []
        keptGestures = [:]
        keptForRecovery = []
        keptRestoreLoop?.cancel()
        keptRestoreLoop = nil
        failure = nil
        recoveryNotice = nil
        discardNote = nil
        batchNotice = nil
        overlay = [:]
        libraryUndo = .empty
        metadataRevision += 1
        historyRevision += 1
        snapshotsRevision += 1
        chain = nil
        submissionTicket = nil
        abandonAllBatchWaiters()
        developProgress = nil
        developReport = nil
        streamedBatch = nil
        developRun = nil
        resumeDevelopPauseWaiters()
        self.store = store
        self.batchStore = store == nil ? nil : batchStore
        self.descriptiveStore = store == nil ? nil : descriptiveStore
        self.historyStore = store == nil ? nil : historyStore
        // S20a: develop batches are served by the same store as the S05a batches (schema ≥ 4).
        self.developStore = self.batchStore as? any DevelopBatchStore
        isWritable = writable && store != nil
        let epoch = self.epoch
        committer = store.map { store in
            EditCommitter(
                store: store, batchStore: self.batchStore, descriptiveStore: self.descriptiveStore, historyStore: self.historyStore,
                developStore: self.developStore, barriers: services.barriers,
                report: { [weak self] commandID, result in self?.committed(commandID, result, epoch: epoch) },
                batchReport: { [weak self] commandID, result in self?.batchCommitted(commandID, result, epoch: epoch) },
                snapshotReport: { [weak self] commandID, result in self?.snapshotCommitted(commandID, result, epoch: epoch) }
            )
        }
        updateSaveState()
        resumeChangeWaiters()
        refreshLibraryUndo()
        guard isWritable, let store else {
            setReady()
            return
        }
        isReady = false
        Task { [weak self] in
            await self?.recoverAtLaunch(store: store, epoch: epoch)
        }
    }

    /// The open catalog is about to change: Develop must wait for ``catalogChanged(store:writable:)``
    /// (and its launch recovery) before reading any variant.
    public func catalogWillChange() {
        epoch += 1
        gesture?.loop?.cancel()
        gesture = nil
        isReady = false
    }

    public func dismissRecoveryNotice() {
        recoveryNotice = nil
    }

    public func dismissDiscardNote() {
        discardNote = nil
    }

    public func waitUntilReady() async {
        if isReady { return }
        await withCheckedContinuation { continuation in readyWaiters.append(continuation) }
    }

    private func setReady() {
        isReady = true
        let waiters = readyWaiters
        readyWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    /// Develop loaded a variant's head: it becomes the prediction base unless commands for the
    /// variant are still pending (then the prediction is newer).
    public func prepare(_ record: DevelopSourceRecord) {
        // S23c: which photos Develop shows as a Lightroom Smart Preview proxy (an unpinned proxy
        // gesture is accepted only for them; a relinked photo's record has no `lightroomOffline`).
        if record.lightroomOffline?.hasProxy == true {
            lightroomProxies.insert(record.variantID)
        } else {
            lightroomProxies.remove(record.variantID)
        }
        guard let recipe = record.recipe else { return }
        let touching = pending.filter { $0.touches(record.variantID) && $0.movesHead }
        guard touching.isEmpty else {
            // Only flag/rating/label commands pending: they never change the recipe, so the
            // acknowledged recipe is also the predicted one (S05a).
            if heads[record.variantID]?.recipe == nil, touching.allSatisfy({ $0.isBatch && !$0.changesRecipe && !$0.changesRecipes }) {
                heads[record.variantID]?.recipe = recipe
            }
            return
        }
        heads[record.variantID] = PredictedHead(
            revision: record.headRevisionID, generation: record.generation, recipe: recipe, metadata: record.metadata
        )
        refreshHistory(record.variantID)
    }

    /// The predicted head recipe of a variant (the base of its next edit).
    public func predictedRecipe(for variantID: VariantID) -> DevelopRecipe? {
        heads[variantID]?.recipe
    }

    /// S17c: Develop has the photo's automatic CA estimate (the selected arm's, from the renderer).
    /// The photo's next edit stores it when its `caAuto` is still pending.
    public func noteAutoCAEstimate(_ resolution: CAAutoResolution, for variantID: VariantID) {
        if autoCAEstimates.count >= 4096 { autoCAEstimates.removeAll() }
        autoCAEstimates[variantID] = resolution
    }

    /// S17c: the estimate Develop noted for a photo, if any.
    public func autoCAEstimate(for variantID: VariantID) -> CAAutoResolution? {
        autoCAEstimates[variantID]
    }

    /// The transient recipe exactly as the commit of a gesture ending now would build it
    /// (pinned decoder included), so Develop renders under the hash that will be Saved.
    public func transientRecipe(for variantID: VariantID, exposure: ExposureValue, pin: DecoderPin?) -> DevelopRecipe? {
        transientRecipe(for: variantID, patch: .setExposure(exposure), pin: pin)
    }

    /// S09: the same for any patch (a tone field's gesture, Auto Tone).
    public func transientRecipe(for variantID: VariantID, patch: EditPatch, pin: DecoderPin?) -> DevelopRecipe? {
        guard let recipe = heads[variantID]?.recipe else { return nil }
        return Self.edited(recipe, patch: patch, pin: pin, autoCA: autoCAEstimates[variantID])
    }

    /// The recipe an edit of `base` writes. A patch that changes nothing returns `base` itself
    /// (its bytes and hash are the head's). A patch that changes something pins the decoder
    /// (D4-2) and writes the result at the current graph version (S09, C-11: every revision an
    /// edit creates is written at the current graph, v3; the base's own bytes are never rewritten).
    /// S17c: `autoCA`, the photo's estimate when Develop has it, is stored in a revision whose
    /// `caAuto` is still pending (on, nothing stored), so export and other Macs use explicit numbers;
    /// a patch that changes nothing still writes nothing.
    public static func edited(_ base: DevelopRecipe, patch: EditPatch, pin: DecoderPin?, autoCA: CAAutoResolution? = nil) -> DevelopRecipe {
        var recipe = patch.applied(to: base)
        guard recipe != base else { return base }
        recipe = recipe.upgradedToCurrentGraph()
        if let pin { recipe = recipe.pinning(providerID: pin.providerID, decoderVersion: pin.decoderVersion) }
        return recipe.with(caAuto: recipe.caAuto.filling(autoCA))
    }

    /// The recipe an edit of `base` to exactly these operation values writes: the same rule as
    /// ``edited(_:patch:pin:)`` for the whole carrier (G3). Develop computes the transient
    /// recipe hash of the shown values with it, whatever operations the values hold.
    public static func edited(_ base: DevelopRecipe, values: DevelopValues, pin: DecoderPin?, autoCA: CAAutoResolution? = nil) -> DevelopRecipe {
        var recipe = base.with(values: values)
        guard recipe != base else { return base }
        recipe = recipe.upgradedToCurrentGraph()
        if let pin { recipe = recipe.pinning(providerID: pin.providerID, decoderVersion: pin.decoderVersion) }
        return recipe.with(caAuto: recipe.caAuto.filling(autoCA))
    }

    /// Why an edit cannot start now (the slider shows it), or nil.
    public var editBlockedReason: String? {
        if !isWritable { return isCatalogOpen ? "This catalog is open read-only: edits cannot be saved" : nil }
        if failure != nil { return "Saving failed: choose Retry or Discard in the banner first" }
        if pending.count >= EditCommitter.capacity { return "Saving… waiting for disk" }
        if !isReady { return "Recovering unfinished edits…" }
        return nil
    }

    /// ``editBlockedReason``, plus a photo whose kept edit is still being restored.
    public func editBlockedReason(for variantID: VariantID?) -> String? {
        if let reason = editBlockedReason { return reason }
        if let variantID, keptForRecovery.contains(variantID) {
            return "Restoring the edit kept for recovery on this photo… it is saved as soon as the disk has room"
        }
        return nil
    }

    // MARK: Submission

    public func submit(_ patch: EditPatch, to variantID: VariantID, gesture reference: GestureReference) -> CommandTicket? {
        endGestureTracking(reference.gestureID, cancelled: false)
        guard isWritable, isReady, failure == nil, committer != nil else {
            refuseEdit(failure != nil ? "saveFailureOutstanding" : "notWritable", variantID)
            return nil
        }
        guard !keptForRecovery.contains(variantID) else {
            refuseEdit("keptForRecovery", variantID)
            return nil
        }
        // Every edit revision pins its decoder (D4-2): an unpinned head needs the resolved pin.
        // A rendered source has no decoder to pin (S19d-1). S23c (B1-J INDEX item 117, C3): a
        // gesture explicitly marked as made on a Lightroom Smart Preview proxy, on a photo Develop
        // prepared as one, pins nothing by design; the first edit after the relink pins.
        if reference.pin == nil, let recipe = heads[variantID]?.recipe, recipe.providerConfig.needsDecoderPin,
           !(reference.isUnpinnedLightroomProxy && lightroomProxies.contains(variantID)) {
            refuseEdit("decoderUnresolved", variantID)
            return nil
        }
        // S13: a patch that would give Luminance Detail, Color Detail or Color Smoothness a value is
        // refused before any command exists (the rows are disabled; this is the backstop behind
        // them). Integration: S09b removed the S09 Highlights/Shadows guard here; S13's extension of
        // it is kept for the noise reduction fields only.
        if let recipe = heads[variantID]?.recipe, patch.setsUnavailableField(on: recipe) {
            refuseEdit("noiseFieldUnavailable", variantID)
            return nil
        }
        guard pending.count < EditCommitter.capacity else {
            refuseEdit("queueFull", variantID, waitingForDisk: true)
            return nil
        }
        if lastEditRefusal != nil { lastEditRefusal = nil }
        let commandID = CommandID()
        let newRevision = RevisionID()
        // S22a: the patch names its exposure (Auto Tone and a preset's delta included) and its
        // command kind (`edit.exposure`, …, `develop.applyPreset`); every other patch carries none.
        let hundredths = patch.exposure?.hundredths
        pending.append(PendingCommand(
            commandID: commandID, variantID: variantID, kind: .edit, label: patch.historyLabel, gestureID: reference.gestureID,
            commandKind: patch.commandKind, submittedAt: services.now(), serial: nextSerial()
        ))
        onEvent?(.submitted(commandID: commandID, variantID: variantID, kind: patch.commandKind, label: patch.historyLabel,
                            hundredths: hundredths))
        updateSaveState()
        let epoch = self.epoch
        enqueueStep { [weak self] in
            await self?.computeEdit(patch, variantID: variantID, reference: reference, commandID: commandID, newRevision: newRevision, epoch: epoch)
        }
        return CommandTicket(commandID: commandID, variantID: variantID, newRevisionID: newRevision)
    }

    /// S23c (B1-J INDEX item 117, C3): a refused submission is recorded (event and
    /// ``lastEditRefusal``, which Develop shows) and the save state is recomputed: the submission
    /// ended its gesture, so "Saving…" must not outlive it (before, it stayed forever).
    private func refuseEdit(_ reason: String, _ variantID: VariantID, waitingForDisk: Bool = false) {
        onEvent?(.refused(reason: reason))
        lastEditRefusal = EditRefusal(variantID: variantID, reason: reason, message: editRefusalMessage(reason, variantID))
        updateSaveState(waitingForDisk: waitingForDisk)
    }

    private func editRefusalMessage(_ reason: String, _ variantID: VariantID) -> String {
        if let blocked = editBlockedReason(for: variantID) { return "The edit was not saved: \(blocked)" }
        switch reason {
        case "decoderUnresolved":
            return "The edit was not saved: this photo's RAW decoder is not resolved yet (its original could not be inspected)"
        case "noiseFieldUnavailable":
            return "The edit was not saved: this noise reduction control is unavailable for this photo"
        default:
            return "The edit was not saved (\(reason))"
        }
    }

    private func computeEdit(
        _ patch: EditPatch, variantID: VariantID, reference: GestureReference, commandID: CommandID, newRevision: RevisionID, epoch: Int
    ) async {
        guard epoch == self.epoch, pending.contains(where: { $0.commandID == commandID }) else { return }
        guard var head = heads[variantID] else {
            dropPending(commandID, event: .failed(commandID: commandID, code: .invalidInput, diagnostic: "no head loaded for the variant"))
            return
        }
        if head.recipe == nil {
            // Only a batch touched this photo (S05a): read its recipe once the batch is saved.
            await waitForQuiescence(variantID, excluding: commandID)
            guard epoch == self.epoch, pending.contains(where: { $0.commandID == commandID }) else { return }
            await loadRecipe(variantID)
            guard let reloaded = heads[variantID], reloaded.recipe != nil else {
                dropPending(commandID, event: .failed(commandID: commandID, code: .databaseFailure, diagnostic: "the head recipe could not be read"))
                return
            }
            head = reloaded
        }
        guard let baseRecipe = head.recipe else { return }
        let autoCA = autoCAEstimates[variantID]
        let recipe = Self.edited(baseRecipe, patch: patch, pin: reference.pin, autoCA: autoCA)
        do {
            let bytes = try services.codec.encodeForWrite(recipe)
            let hash = services.digester.sha256(of: bytes)
            let generation = try head.generation.next()
            let event = HistoryEventID()
            let intent = try EditIntents.encode(EditIntents.Edit(
                base: head.revision, event: event, expectedGeneration: head.generation.rawValue, gesture: reference.gestureID,
                gestureKind: reference.kind, newRevision: newRevision, patch: patch, pin: reference.pin, recipeHash: hash,
                variant: variantID, autoToneAlgorithm: patch.autoToneAlgorithm,
                autoWhiteBalanceAlgorithm: patch.autoWhiteBalanceAlgorithm,
                autoCAStored: baseRecipe.caAuto.needsEstimate && recipe.caAuto.resolved != nil && recipe != baseRecipe
                    ? recipe.caAuto.resolved.map(CAAutoResolutionEncoding.init) : nil
            ))
            let commit = RevisionCommit(
                commandID: commandID, kind: patch.commandKind, intent: intent, variantID: variantID, baseRevisionID: head.revision,
                expectedGeneration: head.generation, newRevisionID: newRevision, historyEventID: event, action: .edit,
                label: patch.historyLabel, recipe: bytes, recipeHash: hash, completesGesture: reference.gestureID,
                provenance: CommandProvenance(osRawIdentity: services.osRawIdentity())
            )
            heads[variantID] = PredictedHead(revision: newRevision, generation: generation, recipe: recipe, metadata: head.metadata)
            markQueued(commandID)
            onEvent?(.queued(commandID: commandID, variantID: variantID, kind: commit.kind, base: head.revision,
                             expectedGeneration: head.generation.rawValue, newRevision: newRevision, recipeHash: hash))
            await hand(.revision(commit))
        } catch {
            let typed = (error as Any) as? PhotoError ?? PhotoError(.invalidInput, commandID: commandID, safeDiagnostic: "edit could not be encoded")
            // The recipe failed the write-time gate: a defect, never written; Discard only.
            dropPending(commandID, event: .failed(commandID: commandID, code: typed.code, diagnostic: typed.safeDiagnostic))
            raiseFailure(typed, commandID: commandID)
        }
    }

    // MARK: Undo / redo

    public func undo(_ variantID: VariantID) { headMove(.undo, variantID) }
    public func redo(_ variantID: VariantID) { headMove(.redo, variantID) }

    private func headMove(_ direction: HeadMove.Direction, _ variantID: VariantID) {
        guard isWritable, isReady, failure == nil, committer != nil, pending.count < EditCommitter.capacity,
              !keptForRecovery.contains(variantID)
        else {
            onNothingToChange?()
            return
        }
        let commandID = CommandID()
        pending.append(PendingCommand(
            commandID: commandID, variantID: variantID, kind: direction == .undo ? .undo : .redo, label: "", gestureID: nil,
            submittedAt: services.now(), serial: nextSerial()
        ))
        onEvent?(.submitted(commandID: commandID, variantID: variantID, kind: direction == .undo ? EditCommandKind.undo : EditCommandKind.redo,
                            label: "", hundredths: nil))
        updateSaveState()
        let epoch = self.epoch
        enqueueStep { [weak self] in
            await self?.computeHeadMove(direction, variantID: variantID, commandID: commandID, epoch: epoch)
        }
    }

    private func computeHeadMove(_ direction: HeadMove.Direction, variantID: VariantID, commandID: CommandID, epoch: Int) async {
        await waitForQuiescence(variantID, excluding: commandID)
        // Discarded meanwhile (a failure was resolved with Discard): nothing to do.
        guard epoch == self.epoch, let store, pending.contains(where: { $0.commandID == commandID }) else { return }
        guard failure == nil else {
            dropPending(commandID, event: .refused(reason: "saveFailureOutstanding"))
            return
        }
        do {
            let state = try await store.historyState(for: variantID)
            guard epoch == self.epoch else { return }
            guard let step = direction == .undo ? state.undo : state.redo else {
                dropPending(commandID, event: .nothingToChange(kind: direction.rawValue, variantID: variantID))
                onNothingToChange?()
                return
            }
            guard let target = try await store.revisionRecord(step.target) else {
                throw PhotoError(.integrityFailure, commandID: commandID, safeDiagnostic: "history target revision is missing")
            }
            let recipe = try services.codec.decode(target.recipe, ownerAssetID: state.assetID, context: .read)
            guard epoch == self.epoch else { return }
            let event = HistoryEventID()
            let intent = try EditIntents.encode(EditIntents.Move(
                action: direction.rawValue, event: event, expectedGeneration: state.generation.rawValue, from: state.head,
                to: step.target, variant: variantID
            ))
            let move = HeadMove(
                commandID: commandID, direction: direction, intent: intent, variantID: variantID, from: state.head, to: step.target,
                expectedGeneration: state.generation, historyEventID: event,
                label: direction == .undo ? HistoryLabels.undo(step.label) : HistoryLabels.redo(step.label)
            )
            heads[variantID] = PredictedHead(revision: step.target, generation: try state.generation.next(), recipe: recipe,
                                             metadata: target.metadata)
            if let index = pending.firstIndex(where: { $0.commandID == commandID }) {
                pending[index].label = step.label
                predictMetadata([variantID: target.metadata], serial: pending[index].serial)
            }
            markQueued(commandID)
            onEvent?(.queued(commandID: commandID, variantID: variantID, kind: move.kind, base: state.head,
                             expectedGeneration: state.generation.rawValue, newRevision: step.target, recipeHash: target.recipeHash))
            onPredictedHeadChanged?(variantID, recipe)
            await hand(.headMove(move))
        } catch {
            let typed = (error as? PhotoError) ?? PhotoError(.databaseFailure, commandID: commandID, safeDiagnostic: "history read failed")
            dropPending(commandID, event: .failed(commandID: commandID, code: typed.code, diagnostic: typed.safeDiagnostic))
            onNothingToChange?()
        }
    }

    public func undoStep(for variantID: VariantID?) -> HistoryMenuStep {
        menuStep(.undo, variantID)
    }

    public func redoStep(for variantID: VariantID?) -> HistoryMenuStep {
        menuStep(.redo, variantID)
    }

    private func menuStep(_ direction: HeadMove.Direction, _ variantID: VariantID?) -> HistoryMenuStep {
        let verb = direction == .undo ? "Undo" : "Redo"
        guard let variantID, isWritable, isReady, failure == nil, !keptForRecovery.contains(variantID) else {
            return HistoryMenuStep(enabled: false, title: verb)
        }
        // Snapshot create/rename/update/delete move no head: they never change what ⌘Z does.
        if let last = pending.last(where: { $0.touches(variantID) && $0.movesHead }) {
            switch (direction, last.kind) {
            case (.undo, .edit), (.undo, .redo), (.undo, .snapshotApply):
                return HistoryMenuStep(enabled: true, title: last.label.isEmpty ? verb : "\(verb) \(last.label)")
            case (.undo, .batch):
                return HistoryMenuStep(enabled: true, title: "\(verb) \(last.eventLabel)")
            case (.undo, .undo), (.undo, .batchUndo), (.undo, .batchRedo), (.undo, .historyMove):
                return HistoryMenuStep(enabled: true, title: verb)
            case (.redo, .undo):
                return HistoryMenuStep(enabled: true, title: last.label.isEmpty ? verb : "\(verb) \(last.label)")
            case (.redo, .redo), (.redo, .batchUndo), (.redo, .batchRedo), (.redo, .historyMove):
                return HistoryMenuStep(enabled: true, title: verb)
            case (.redo, .edit), (.redo, .batch), (.redo, .snapshotApply):
                return HistoryMenuStep(enabled: false, title: verb)
            case (_, .snapshotCreate), (_, .snapshotRename), (_, .snapshotUpdate), (_, .snapshotDelete):
                return HistoryMenuStep(enabled: false, title: verb)
            }
        }
        guard let state = history[variantID], let step = direction == .undo ? state.undo : state.redo else {
            return HistoryMenuStep(enabled: false, title: verb)
        }
        return HistoryMenuStep(enabled: true, title: "\(verb) \(step.label)")
    }

    private func refreshHistory(_ variantID: VariantID) {
        guard let store else { return }
        let epoch = self.epoch
        Task { [weak self] in
            guard let state = try? await store.historyState(for: variantID) else { return }
            guard let self, epoch == self.epoch else { return }
            self.history[variantID] = state
        }
    }

    // MARK: History panel (S20b, ADR-051 item 2)

    /// A click on a History-panel step: moves `variantID`'s head to `revisionID` as repeated ⌘Z
    /// (an ancestor of the head) or ⇧⌘Z (an undone step on the redo stack) would, as **one**
    /// command and one transaction. It queues behind the photo's pending commands and is planned
    /// from the persisted history, like ⌘Z. Clicking the current step does nothing.
    public func moveHistory(_ variantID: VariantID, to revisionID: RevisionID) {
        guard isWritable, isReady, failure == nil, committer != nil, historyStore != nil, pending.count < EditCommitter.capacity,
              !keptForRecovery.contains(variantID)
        else {
            let queueFull = pending.count >= EditCommitter.capacity
            onEvent?(.refused(reason: failure != nil ? "saveFailureOutstanding"
                : (historyStore == nil ? "noHistoryStore" : (queueFull ? "queueFull" : "notWritable"))))
            if queueFull { updateSaveState(waitingForDisk: true) }
            onNothingToChange?()
            return
        }
        let commandID = CommandID()
        pending.append(PendingCommand(
            commandID: commandID, variantID: variantID, kind: .historyMove, label: "", gestureID: nil, submittedAt: services.now(),
            serial: nextSerial()
        ))
        onEvent?(.submitted(commandID: commandID, variantID: variantID, kind: EditCommandKind.historyMove, label: "", hundredths: nil))
        updateSaveState()
        let epoch = self.epoch
        enqueueStep { [weak self] in
            await self?.computeHistoryMove(variantID: variantID, target: revisionID, commandID: commandID, epoch: epoch)
        }
    }

    private func computeHistoryMove(variantID: VariantID, target: RevisionID, commandID: CommandID, epoch: Int) async {
        await waitForQuiescence(variantID, excluding: commandID)
        // Discarded meanwhile (a failure was resolved with Discard): nothing to do.
        guard epoch == self.epoch, let historyStore, pending.contains(where: { $0.commandID == commandID }) else { return }
        guard failure == nil else {
            dropPending(commandID, event: .refused(reason: "saveFailureOutstanding"))
            return
        }
        do {
            let plan = try await historyStore.planHistoryMove(for: variantID, to: target)
            guard epoch == self.epoch else { return }
            guard let direction = plan.direction, !plan.steps.isEmpty else {
                // The clicked step is the head already.
                dropPending(commandID, event: .nothingToChange(kind: EditCommandKind.historyMove, variantID: variantID))
                return
            }
            let recipe = try services.codec.decode(plan.target.recipe, ownerAssetID: plan.assetID, context: .read)
            var generation = plan.generation
            var steps: [HistoryMove.Step] = []
            var path: [EditIntents.HistoryMove.Step] = []
            steps.reserveCapacity(plan.steps.count)
            path.reserveCapacity(plan.steps.count)
            for (index, step) in plan.steps.enumerated() {
                let stepCommand = CommandID()
                let event = HistoryEventID()
                let intent = try EditIntents.encode(EditIntents.HistoryMoveStep(
                    action: direction.rawValue, event: event, expectedGeneration: generation.rawValue, from: step.from, index: index,
                    parent: commandID, to: step.to, variant: variantID
                ))
                steps.append(HistoryMove.Step(
                    commandID: stepCommand, historyEventID: event, intent: intent, from: step.from, to: step.to,
                    label: direction == .undo ? HistoryLabels.undo(step.label) : HistoryLabels.redo(step.label)
                ))
                path.append(EditIntents.HistoryMove.Step(command: stepCommand, event: event, from: step.from, to: step.to))
                generation = try generation.next()
            }
            let intent = try EditIntents.encode(EditIntents.HistoryMove(
                direction: direction.rawValue, expectedGeneration: plan.generation.rawValue, from: plan.head, steps: path, to: target,
                variant: variantID
            ))
            let move = HistoryMove(
                commandID: commandID, direction: direction, intent: intent, variantID: variantID, from: plan.head, to: target,
                expectedGeneration: plan.generation, steps: steps
            )
            heads[variantID] = PredictedHead(revision: target, generation: generation, recipe: recipe, metadata: plan.target.metadata)
            if let index = pending.firstIndex(where: { $0.commandID == commandID }) {
                pending[index].label = plan.steps.count == 1 ? plan.steps[0].label : ""
                // Ratings, flags and labels set after the clicked step are undone with it (ADR-051 item 2).
                predictMetadata([variantID: plan.target.metadata], serial: pending[index].serial)
            }
            markQueued(commandID)
            onEvent?(.historyMoveQueued(
                commandID: commandID, variantID: variantID, direction: direction.rawValue, from: plan.head, to: target,
                expectedGeneration: plan.generation.rawValue, stepCommands: steps.map(\.commandID), recipeHash: plan.target.recipeHash
            ))
            onPredictedHeadChanged?(variantID, recipe)
            await hand(.historyMove(move))
        } catch {
            let typed = (error as? PhotoError) ?? PhotoError(.databaseFailure, commandID: commandID, safeDiagnostic: "history move planning failed")
            dropPending(commandID, event: .failed(commandID: commandID, code: typed.code, diagnostic: typed.safeDiagnostic))
            // The panel may be stale (the step left the path): it reads again.
            historyRevision += 1
            onNothingToChange?()
        }
    }

    /// Why a History click or a snapshot command cannot be accepted now (the panels show it), or nil.
    public func historyBlockedReason(for variantID: VariantID?) -> String? {
        if !isWritable { return isCatalogOpen ? "This catalog is open read-only: history steps and snapshots cannot be changed" : nil }
        if historyStore == nil { return "This catalog needs a format upgrade for the History and Snapshots panels" }
        return editBlockedReason(for: variantID)
    }

    /// One page of a photo's History panel, read on the catalog's reader pool.
    public func historyPage(
        for variantID: VariantID, from cursor: HistoryCursor? = nil, limit: Int = HistoryPanelLimits.pageSize
    ) async throws -> HistoryPage {
        guard let historyStore else {
            throw PhotoError(.unsupportedOperation, safeDiagnostic: "no open catalog with a history")
        }
        return try await historyStore.historyPage(for: variantID, from: cursor, limit: limit)
    }

    /// A photo's snapshots in panel order (by name, natural order; ties by sequence).
    public func snapshots(for variantID: VariantID) async throws -> [SnapshotRecord] {
        guard let store else { return [] }
        return SnapshotNames.sorted(try await store.snapshots(for: variantID), name: \.name, sequence: \.sequence.rawValue)
    }

    /// The strict decode of stored recipe bytes (the History panel's value column), or nil.
    public var recipeCodec: any RecipeCodec { services.codec }

    // MARK: Snapshots (S20b; S20 brief section 3.2)

    /// Guards shared by the snapshot commands; the reason is recorded when refused.
    private func acceptsSnapshotCommand(_ variantID: VariantID, needsHistoryStore: Bool) -> Bool {
        guard isWritable, isReady, failure == nil, committer != nil, !keptForRecovery.contains(variantID),
              !needsHistoryStore || historyStore != nil
        else {
            onEvent?(.refused(reason: failure != nil ? "saveFailureOutstanding" : "notWritable"))
            return false
        }
        guard pending.count < EditCommitter.capacity else {
            onEvent?(.refused(reason: "queueFull"))
            updateSaveState(waitingForDisk: true)
            return false
        }
        return true
    }

    private func appendSnapshotCommand(_ kind: PendingCommand.Kind, commandID: CommandID, variantID: VariantID, label: String) {
        let entry = PendingCommand(
            commandID: commandID, variantID: variantID, kind: kind, label: label, gestureID: nil, submittedAt: services.now(),
            serial: nextSerial()
        )
        pending.append(entry)
        // Rehearsal: kindName takes the pending command since G3 (an edit's kind is its own command kind).
        onEvent?(.submitted(commandID: commandID, variantID: variantID, kind: kindName(entry), label: label, hundredths: nil))
        updateSaveState()
    }

    /// ⌘N in Develop, the panel's "+" and "Create Snapshot from This Step…": pins `revisionID`,
    /// or the photo's predicted head (every earlier command of the photo included). No head
    /// move and no history step. Returns the new snapshot's ID, or nil when refused.
    @discardableResult
    public func createSnapshot(of variantID: VariantID, named name: String, pinning revisionID: RevisionID? = nil) -> SnapshotID? {
        guard let name = SnapshotNames.normalized(name) else {
            onEvent?(.refused(reason: "invalidSnapshotName"))
            return nil
        }
        guard acceptsSnapshotCommand(variantID, needsHistoryStore: false) else { return nil }
        let commandID = CommandID()
        let snapshotID = SnapshotID()
        // The name is user text: it goes into the command's intent, never into the event ledger.
        appendSnapshotCommand(.snapshotCreate, commandID: commandID, variantID: variantID, label: "")
        let epoch = self.epoch
        enqueueStep { [weak self] in
            guard let self, epoch == self.epoch, self.pending.contains(where: { $0.commandID == commandID }) else { return }
            guard let pinned = revisionID ?? self.heads[variantID]?.revision else {
                self.dropPending(commandID, event: .failed(commandID: commandID, code: .invalidInput, diagnostic: "no head loaded for the variant"))
                return
            }
            do {
                let intent = try EditIntents.encode(EditIntents.SnapshotCreate(name: name, revision: pinned, snapshot: snapshotID, variant: variantID))
                let create = SnapshotCreate(commandID: commandID, intent: intent, snapshotID: snapshotID, variantID: variantID,
                                            revisionID: pinned, name: name)
                self.markQueued(commandID)
                self.onEvent?(.snapshotQueued(commandID: commandID, variantID: variantID, kind: EditCommandKind.snapshotCreate,
                                              snapshotID: snapshotID, revision: pinned, name: name))
                await self.hand(.snapshot(.create(create)))
            } catch {
                self.dropPending(commandID, event: .failed(commandID: commandID, code: .invalidInput, diagnostic: "snapshot intent could not be encoded"))
            }
        }
        return snapshotID
    }

    /// Double-click rename in the panel. No head move, no history step.
    @discardableResult
    public func renameSnapshot(_ snapshotID: SnapshotID, of variantID: VariantID, to name: String) -> Bool {
        guard let name = SnapshotNames.normalized(name) else {
            onEvent?(.refused(reason: "invalidSnapshotName"))
            return false
        }
        guard acceptsSnapshotCommand(variantID, needsHistoryStore: true) else { return false }
        let commandID = CommandID()
        appendSnapshotCommand(.snapshotRename, commandID: commandID, variantID: variantID, label: "")
        let epoch = self.epoch
        enqueueStep { [weak self] in
            guard let self, epoch == self.epoch, self.pending.contains(where: { $0.commandID == commandID }) else { return }
            do {
                let intent = try EditIntents.encode(EditIntents.SnapshotRename(name: name, snapshot: snapshotID, variant: variantID))
                self.markQueued(commandID)
                self.onEvent?(.snapshotQueued(commandID: commandID, variantID: variantID, kind: EditCommandKind.snapshotRename,
                                              snapshotID: snapshotID, revision: nil, name: name))
                await self.hand(.snapshot(.rename(SnapshotRename(commandID: commandID, intent: intent, snapshotID: snapshotID,
                                                                  variantID: variantID, name: name))))
            } catch {
                self.dropPending(commandID, event: .failed(commandID: commandID, code: .invalidInput, diagnostic: "snapshot intent could not be encoded"))
            }
        }
        return true
    }

    /// "Update with Current Settings": the snapshot is replaced by one of the same name pinning
    /// the photo's predicted head. Returns the replacing snapshot's ID, or nil when refused.
    @discardableResult
    public func updateSnapshot(_ snapshotID: SnapshotID, of variantID: VariantID) -> SnapshotID? {
        guard acceptsSnapshotCommand(variantID, needsHistoryStore: true) else { return nil }
        let commandID = CommandID()
        let newSnapshotID = SnapshotID()
        appendSnapshotCommand(.snapshotUpdate, commandID: commandID, variantID: variantID, label: "")
        let epoch = self.epoch
        enqueueStep { [weak self] in
            guard let self, epoch == self.epoch, self.pending.contains(where: { $0.commandID == commandID }) else { return }
            guard let pinned = self.heads[variantID]?.revision else {
                self.dropPending(commandID, event: .failed(commandID: commandID, code: .invalidInput, diagnostic: "no head loaded for the variant"))
                return
            }
            do {
                let intent = try EditIntents.encode(EditIntents.SnapshotUpdate(newSnapshot: newSnapshotID, revision: pinned, snapshot: snapshotID,
                                                                             variant: variantID))
                self.markQueued(commandID)
                self.onEvent?(.snapshotQueued(commandID: commandID, variantID: variantID, kind: EditCommandKind.snapshotUpdate,
                                              snapshotID: newSnapshotID, revision: pinned, name: nil))
                await self.hand(.snapshot(.update(SnapshotUpdate(commandID: commandID, intent: intent, snapshotID: snapshotID,
                                                                  newSnapshotID: newSnapshotID, variantID: variantID, revisionID: pinned))))
            } catch {
                self.dropPending(commandID, event: .failed(commandID: commandID, code: .invalidInput, diagnostic: "snapshot intent could not be encoded"))
            }
        }
        return newSnapshotID
    }

    /// Removes the snapshot only; the revision it pinned and the photo's history stay
    /// (document 30). The panel asks first: snapshot commands are on no undo list.
    @discardableResult
    public func deleteSnapshot(_ snapshotID: SnapshotID, of variantID: VariantID) -> Bool {
        guard acceptsSnapshotCommand(variantID, needsHistoryStore: false) else { return false }
        let commandID = CommandID()
        appendSnapshotCommand(.snapshotDelete, commandID: commandID, variantID: variantID, label: "")
        let epoch = self.epoch
        enqueueStep { [weak self] in
            guard let self, epoch == self.epoch, self.pending.contains(where: { $0.commandID == commandID }) else { return }
            do {
                let intent = try EditIntents.encode(EditIntents.SnapshotDelete(snapshot: snapshotID, variant: variantID))
                self.markQueued(commandID)
                self.onEvent?(.snapshotQueued(commandID: commandID, variantID: variantID, kind: EditCommandKind.snapshotDelete,
                                              snapshotID: snapshotID, revision: nil, name: nil))
                await self.hand(.snapshot(.delete(SnapshotDelete(commandID: commandID, intent: intent, snapshotID: snapshotID))))
            } catch {
                self.dropPending(commandID, event: .failed(commandID: commandID, code: .invalidInput, diagnostic: "snapshot intent could not be encoded"))
            }
        }
        return true
    }

    /// A click on a snapshot: a **new revision** copying the snapshot's recipe bytes and
    /// artifacts whose parent is the head (one history step "Apply Snapshot X", undoable with
    /// ⌘Z). The flag, rating and label stay the current head's (S05a, V46). Planned after the
    /// photo's earlier commands are acknowledged; the snapshot's settings show at once.
    @discardableResult
    public func applySnapshot(_ snapshotID: SnapshotID, to variantID: VariantID) -> CommandTicket? {
        guard acceptsSnapshotCommand(variantID, needsHistoryStore: false) else { return nil }
        let commandID = CommandID()
        let newRevision = RevisionID()
        appendSnapshotCommand(.snapshotApply, commandID: commandID, variantID: variantID, label: "")
        let epoch = self.epoch
        enqueueStep { [weak self] in
            await self?.computeSnapshotApply(snapshotID, variantID: variantID, commandID: commandID, newRevision: newRevision, epoch: epoch)
        }
        return CommandTicket(commandID: commandID, variantID: variantID, newRevisionID: newRevision)
    }

    private func computeSnapshotApply(
        _ snapshotID: SnapshotID, variantID: VariantID, commandID: CommandID, newRevision: RevisionID, epoch: Int
    ) async {
        await waitForQuiescence(variantID, excluding: commandID)
        guard epoch == self.epoch, let store, pending.contains(where: { $0.commandID == commandID }) else { return }
        guard failure == nil else {
            dropPending(commandID, event: .refused(reason: "saveFailureOutstanding"))
            return
        }
        do {
            let state = try await store.historyState(for: variantID)
            guard let snapshot = try await store.snapshots(for: variantID).first(where: { $0.snapshotID == snapshotID }),
                  let source = try await store.revisionRecord(snapshot.revisionID)
            else {
                throw PhotoError(.invalidInput, commandID: commandID, safeDiagnostic: "no such snapshot of this photo")
            }
            let recipe = try services.codec.decode(source.recipe, ownerAssetID: state.assetID, context: .read)
            guard epoch == self.epoch else { return }
            let event = HistoryEventID()
            let intent = try EditIntents.encode(EditIntents.SnapshotApply(
                base: state.head, event: event, expectedGeneration: state.generation.rawValue, newRevision: newRevision,
                recipeHash: source.recipeHash, snapshot: snapshotID, variant: variantID
            ))
            let apply = SnapshotApply(
                commandID: commandID, intent: intent, snapshotID: snapshotID, variantID: variantID, baseRevisionID: state.head,
                expectedGeneration: state.generation, newRevisionID: newRevision, historyEventID: event
            )
            // The develop settings change; the flag, rating and label stay the head's.
            heads[variantID] = PredictedHead(revision: newRevision, generation: try state.generation.next(), recipe: recipe,
                                             metadata: state.headMetadata)
            if let index = pending.firstIndex(where: { $0.commandID == commandID }) {
                pending[index].label = HistoryLabels.snapshotApply(snapshot.name)
            }
            markQueued(commandID)
            onEvent?(.queued(commandID: commandID, variantID: variantID, kind: EditCommandKind.snapshotApply, base: state.head,
                             expectedGeneration: state.generation.rawValue, newRevision: newRevision, recipeHash: source.recipeHash))
            onPredictedHeadChanged?(variantID, recipe)
            await hand(.snapshotApply(apply))
        } catch {
            let typed = (error as? PhotoError) ?? PhotoError(.databaseFailure, commandID: commandID, safeDiagnostic: "snapshot apply planning failed")
            dropPending(commandID, event: .failed(commandID: commandID, code: typed.code, diagnostic: typed.safeDiagnostic))
            snapshotsRevision += 1
            onNothingToChange?()
        }
    }

    /// The committer finished a snapshot command that moved no head, or it failed.
    private func snapshotCommitted(_ commandID: CommandID, _ result: Result<SnapshotCommandOutcome, PhotoError>, epoch: Int) {
        guard epoch == self.epoch else { return }
        let entry = pending.first(where: { $0.commandID == commandID })
        switch result {
        case .success(let outcome):
            pending.removeAll { $0.commandID == commandID }
            if lastSaved.map({ $0.sequence < outcome.sequence }) ?? true {
                lastSaved = .snapshot(outcome.sequence, outcome.snapshotID)
            }
            let latency = entry.map { services.now() - $0.submittedAt } ?? -1
            onEvent?(.snapshotAcknowledged(commandID: commandID, variantID: entry?.variantID, kind: outcome.kind, snapshotID: outcome.snapshotID,
                                           sequence: outcome.sequence.rawValue, latencySeconds: latency))
            snapshotsRevision += 1
            if !keptGestures.isEmpty { scheduleKeptRestore(immediately: true) }
        case .failure(let error):
            onEvent?(.failed(commandID: commandID, code: error.code, diagnostic: error.safeDiagnostic))
            raiseFailure(error, commandID: commandID)
        }
        updateSaveState()
        resumeChangeWaiters()
    }

    // MARK: Committer reports

    private func committed(_ commandID: CommandID, _ result: Result<EditAcknowledgement, PhotoError>, epoch: Int) {
        guard epoch == self.epoch else { return }
        let entry = pending.first(where: { $0.commandID == commandID })
        switch result {
        case .success(let acknowledgement):
            pending.removeAll { $0.commandID == commandID }
            if let gesture = entry?.gestureID { checkpointedGestures.remove(gesture) }
            if lastSaved.map({ $0.sequence < acknowledgement.sequence }) ?? true {
                lastSaved = .revision(acknowledgement.sequence, acknowledgement.revisionID)
            }
            let latency = entry.map { services.now() - $0.submittedAt } ?? -1
            onEvent?(.acknowledged(acknowledgement, kind: entry.map { kindName($0) } ?? "unknown", latencySeconds: latency))
            refreshHistory(acknowledgement.variantID)
            historyRevision += 1
            onHeadAcknowledged?(acknowledgement.variantID, acknowledgement)
            if !keptGestures.isEmpty { scheduleKeptRestore(immediately: true) }
        case .failure(let error):
            onEvent?(.failed(commandID: commandID, code: error.code, diagnostic: error.safeDiagnostic))
            raiseFailure(error, commandID: commandID)
        }
        updateSaveState()
        resumeChangeWaiters()
    }

    private func kindName(_ command: PendingCommand) -> String {
        switch command.kind {
        case .edit: command.commandKind
        case .undo: EditCommandKind.undo
        case .redo: EditCommandKind.redo
        case .batch: command.commandKind == EditCommandKind.decoderUpgrade ? EditCommandKind.decoderUpgrade : EditCommandKind.metadataSet
        case .batchUndo: EditCommandKind.batchUndo
        case .batchRedo: EditCommandKind.batchRedo
        case .historyMove: EditCommandKind.historyMove
        case .snapshotApply: EditCommandKind.snapshotApply
        case .snapshotCreate: EditCommandKind.snapshotCreate
        case .snapshotRename: EditCommandKind.snapshotRename
        case .snapshotUpdate: EditCommandKind.snapshotUpdate
        case .snapshotDelete: EditCommandKind.snapshotDelete
        }
    }

    func raiseFailure(_ error: PhotoError, commandID: CommandID?) {
        let heldGestures = Set(pending.compactMap(\.gestureID))
        let failedEntry = commandID.flatMap { id in pending.first(where: { $0.commandID == id }) }
        let isBatch = failedEntry?.isBatch ?? false
        // S04b: a decoder upgrade (or a Library undo/redo of one) names itself; S19c: every other
        // batch carries its own noun ("the metadata change"); S20b: a snapshot command that moves
        // no head is "the snapshot change".
        let isDecoderUpgrade = failedEntry?.commandKind == EditCommandKind.decoderUpgrade
        // S20a: a develop batch (or a Library undo/redo of one) is "the settings change".
        let noun = failedEntry?.changesRecipes == true ? "the settings change" : (failedEntry?.changeNoun ?? "the flag, rating or label change")
        let single = failedEntry?.isSnapshotOnly == true ? "the snapshot change" : "your edit"
        let what = isDecoderUpgrade ? "the RAW decoder update" : (isBatch ? noun : single)
        let message: String = switch error.code {
        case .diskFull: "Couldn't save \(what): the disk is full. Free some space, then choose Retry."
        case .staleGeneration: isBatch ? "A photo changed; \(noun) was not applied." : "This photo changed; the edit was not applied."
        case .ioFailure: "Couldn't save \(what): the disk reported an input/output error."
        case .permissionDenied: "Couldn't save \(what): the catalog is read-only."
        case .integrityFailure: "Couldn't save \(what): the catalog reported an integrity problem. Nothing was changed."
        default: "Couldn't save \(what) (\(error.code.rawValue))."
        }
        failure = SaveFailure(
            code: error.code, commandID: commandID, message: message,
            canRetry: error.retryability != .permanent && error.code != .staleGeneration,
            canKeepForRecovery: !heldGestures.isDisjoint(with: checkpointedGestures), diagnostic: error.safeDiagnostic
        )
    }

    // MARK: Failure actions (document 33)

    public func retryFailed() {
        guard failure?.canRetry == true, let committer else { return }
        failure = nil
        discardNote = nil
        updateSaveState()
        let toResend = held
        held = []
        onEvent?(.retried(count: pending.count))
        let resend: @MainActor () async -> Void = { [weak self] in
            await committer.retry()
            for command in toResend { await self?.hand(command) }
        }
        // S20a: while the command chain waits for the end of a develop batch (the failed command,
        // or one held behind it), nothing else can hand commands, so the retry runs at once; it
        // could never run behind the step that waits for it.
        if chainWaitsForBatch == nil {
            enqueueStep(resend)
        } else {
            Task { await resend() }
        }
    }

    public func discardFailed(preserveRecovery: Bool) async {
        guard failure != nil, let committer else { return }
        let dropped = await committer.dropAll()
        let droppedIDs = Set(dropped.map(\.commandID) + held.map(\.commandID))
        held = []
        let affected = pending.filter { droppedIDs.contains($0.commandID) || !$0.queued }
        let gestures = affected.compactMap(\.gestureID)
        var checkpointsDeleted = true
        if !preserveRecovery, let store, !gestures.isEmpty {
            do {
                try await store.deleteCheckpoints(gestures: gestures)
            } catch {
                checkpointsDeleted = false
                discardNote = "The unfinished edit could not be removed; it will be offered for recovery at the next launch."
            }
        }
        let affectedIDs = Set(affected.map(\.commandID))
        pending.removeAll { affectedIDs.contains($0.commandID) }
        // S20a: a discarded develop chunk releases the command chain; its batch's driver then
        // stops the batch where it is and reports it.
        for id in affectedIDs { abandonBatchWaiter(id) }
        if preserveRecovery {
            for entry in affected {
                guard let gesture = entry.gestureID, checkpointedGestures.contains(gesture) else { continue }
                keptGestures[entry.variantID, default: []].insert(gesture)
            }
            keptForRecovery = Set(keptGestures.keys)
        }
        for gesture in gestures { checkpointedGestures.remove(gesture) }
        failure = nil
        onEvent?(.discarded(count: affected.count, preservedRecovery: preserveRecovery, checkpointsDeleted: checkpointsDeleted))
        // Back to the acknowledged heads (and flags/ratings/labels) of the affected variants.
        let affectedVariants = affected.reduce(into: Set<VariantID>()) { $0.insert($1.variantID); $0.formUnion($1.targets) }
        let toReload = affectedVariants.filter { variant in !pending.contains(where: { $0.touches(variant) }) }
        // Photos Develop has loaded are reloaded with their recipe; batch-only photos in bulk.
        let withRecipe = toReload.filter { history[$0] != nil || heads[$0]?.recipe != nil }
        for variantID in withRecipe {
            await reloadHead(variantID)
        }
        await reloadMetadataHeads(toReload.subtracting(withRecipe))
        for entry in affected where entry.isBatch { clearPrediction(of: entry) }
        if affected.contains(where: \.isBatch) { refreshLibraryUndo() }
        // S20a: chunks of a develop batch that did commit before the failure changed recipes.
        let recipeTargets = affected.filter(\.changesRecipes).reduce(into: Set<VariantID>()) { $0.formUnion($1.targets) }
        if !recipeTargets.isEmpty { onRecipesAcknowledged?(recipeTargets, [:]) }
        historyRevision += 1
        snapshotsRevision += 1
        updateSaveState()
        resumeChangeWaiters()
        if !keptGestures.isEmpty { scheduleKeptRestore(immediately: true) }
    }

    // MARK: Kept edits (Keep for Recovery)

    /// Restores kept edits now and then every ``keptRestoreInterval`` seconds until none is left
    /// (the catalog changing ends the loop; an unrestored checkpoint stays for launch recovery).
    private func scheduleKeptRestore(immediately: Bool) {
        guard keptRestoreLoop == nil else { return }
        let epoch = self.epoch
        keptRestoreLoop = Task { [weak self] in
            var first = immediately
            while let self, epoch == self.epoch, !self.keptGestures.isEmpty {
                if !first {
                    try? await Task.sleep(for: .seconds(self.keptRestoreInterval))
                    guard epoch == self.epoch else { return }
                }
                first = false
                await self.restoreKept(epoch: epoch)
            }
            if let self, epoch == self.epoch { self.keptRestoreLoop = nil }
        }
    }

    /// One attempt: each kept photo's newest kept checkpoint becomes a "Recovered" revision.
    /// A kept checkpoint that is gone or stale is reported in the discard note, never dropped
    /// silently; a failed write leaves it kept for the next attempt.
    func restoreKept(epoch: Int) async {
        guard let store, epoch == self.epoch, failure == nil else { return }
        guard let checkpoints = try? await store.recoveryCheckpoints(), epoch == self.epoch else { return }
        var restored = 0
        var lost = 0
        for (variantID, gestures) in keptGestures {
            let candidates = checkpoints.filter { $0.variantID == variantID && gestures.contains($0.gestureID) }
            guard let newest = candidates.max(by: { $0.checkpointSequence < $1.checkpointSequence }) else {
                lost += 1
                keptGestures[variantID] = nil
                continue
            }
            do {
                if try await recover(newest, store: store, keptInSession: true) {
                    restored += 1
                } else {
                    lost += 1
                }
                keptGestures[variantID] = nil
                await reloadHead(variantID)
                refreshHistory(variantID)
                historyRevision += 1
            } catch {
                continue // still failing (e.g. the disk is still full): try again later
            }
            guard epoch == self.epoch else { return }
        }
        keptForRecovery = Set(keptGestures.keys)
        if restored > 0 {
            recoveryNotice = restored == 1 ? "Recovered 1 kept edit" : "Recovered \(restored) kept edits"
        }
        if lost > 0 {
            discardNote = lost == 1
                ? "An edit kept for recovery could not be restored: the photo changed or its checkpoint is gone"
                : "\(lost) edits kept for recovery could not be restored: the photos changed or their checkpoints are gone"
        }
        updateSaveState()
        resumeChangeWaiters()
    }

    /// Quit Without Saving / Close Without Saving: drops everything pending and tries to
    /// delete the gestures' checkpoints (a failure leaves them for recovery at next launch).
    /// Returns false when a checkpoint could not be deleted.
    public func dropAllPending() async -> Bool {
        guard let committer else { return true }
        _ = await committer.dropAll()
        let gestures = pending.compactMap(\.gestureID) + (gesture.map { [$0.gestureID] } ?? [])
        gesture?.loop?.cancel()
        gesture = nil
        held = []
        var deleted = true
        if let store, !gestures.isEmpty {
            do { try await store.deleteCheckpoints(gestures: gestures) } catch { deleted = false }
        }
        onEvent?(.discarded(count: pending.count, preservedRecovery: false, checkpointsDeleted: deleted))
        pending = []
        failure = nil
        // S20a: Quit / Close Without Saving also stops a running batch where it is.
        stopDevelopBatchForClose()
        abandonAllBatchWaiters()
        updateSaveState()
        resumeChangeWaiters()
        return deleted
    }

    private func reloadHead(_ variantID: VariantID) async {
        guard let store, let state = try? await store.historyState(for: variantID),
              let recipe = try? services.codec.decode(state.headRecipe, ownerAssetID: state.assetID, context: .read)
        else {
            heads[variantID] = nil
            return
        }
        heads[variantID] = PredictedHead(revision: state.head, generation: state.generation, recipe: recipe, metadata: state.headMetadata)
        history[variantID] = state
        predictMetadata([variantID: state.headMetadata], serial: nextSerial())
        onPredictedHeadChanged?(variantID, recipe)
    }

    /// S05b (brief section 5): the storage cleanup may run only when nothing is pending and no
    /// save failure is outstanding; then it returns the in-memory artifact hashes (the mark
    /// includes them). Nil means "not now".
    public func storageCleanupGate() async -> Set<SHA256Digest>? {
        guard pending.isEmpty, gesture == nil, failure == nil else { return nil }
        guard let committer else { return [] }
        let hashes = await committer.activeArtifactHashes()
        // Re-check after the hop: a command submitted meanwhile postpones the cleanup.
        guard pending.isEmpty, failure == nil else { return nil }
        return hashes
    }

    /// S06 (U6-4; ADR-045 item 5): the variants whose recipe edits are not durably saved: an
    /// active gesture, commands pending or held behind a failure (edits, undo, redo), and edits
    /// kept for recovery. Export blocks these rows ("Not saved"); it never exports unsaved edits.
    /// Flag, rating and label batches never change a recipe hash, so they never block an export.
    public func unsavedVariants() -> Set<VariantID> {
        var result = keptForRecovery
        // Snapshot create/rename/update/delete never change a recipe either (S20b).
        for command in pending where !command.isBatch && command.movesHead {
            result.insert(command.variantID)
        }
        // S20a: a develop batch (or a Library undo/redo of one) changes the recipes of its targets.
        for command in pending where command.changesRecipes { result.formUnion(command.targets) }
        if let gesture { result.insert(gesture.variantID) }
        return result
    }

    public func drain(timeout: Duration) async -> DrainOutcome {
        let deadline = ContinuousClock.now + timeout
        while true {
            if let failure { return .failed(failure.code) }
            if pending.isEmpty, gesture == nil { return .drained }
            if ContinuousClock.now >= deadline { return .timedOut(pending: pending.count) }
            try? await Task.sleep(for: .milliseconds(25))
        }
    }

    // MARK: Gesture checkpoints

    /// The value of a gesture changed (the first change starts "Saving…" and the cadence).
    public func gestureChanged(_ gestureID: GestureID, variantID: VariantID, exposure: ExposureValue, pin: DecoderPin?) {
        gestureChanged(gestureID, variantID: variantID, patch: .setExposure(exposure), pin: pin)
    }

    /// S09: the same for a gesture on any slider; `patch` carries the control's current value.
    public func gestureChanged(_ gestureID: GestureID, variantID: VariantID, patch: EditPatch, pin: DecoderPin?) {
        guard isWritable, isReady, failure == nil, !keptForRecovery.contains(variantID) else { return }
        if gesture?.gestureID != gestureID {
            if let previous = gesture { endGestureTracking(previous.gestureID, cancelled: false) }
            gesture = ActiveGesture(
                gestureID: gestureID, variantID: variantID, pin: pin, patch: patch, cadence: CheckpointCadence(startedAt: services.now())
            )
            startCheckpointLoop()
            updateSaveState()
        }
        gesture?.patch = patch
        gesture?.cadence.valueChanged()
    }

    /// The gesture ended without a commit (Escape, or no change): its checkpoint is deleted.
    public func gestureCancelled(_ gestureID: GestureID) {
        endGestureTracking(gestureID, cancelled: true)
        updateSaveState()
    }

    private func endGestureTracking(_ gestureID: GestureID, cancelled: Bool) {
        guard let active = gesture, active.gestureID == gestureID else { return }
        active.loop?.cancel()
        gesture = nil
        if active.checkpointed { checkpointedGestures.insert(gestureID) }
        // A cancelled gesture is never recovered. A checkpoint write that was ISSUED counts as a
        // checkpoint whether or not it has been acknowledged: Escape can arrive while the gesture's
        // first write is still in flight (`checkpointed` is set only by its acknowledgement), and that
        // write then lands after the cancel. The delete is chained after the gesture's last write on
        // the gesture's own serial write chain, so it always follows it; nothing here waits on the
        // main actor. (Before the B1-A lease pass an unacknowledged write was left behind and the
        // cancelled edit came back at the next launch as "Recovered <step>".)
        //
        // A gesture that is COMMITTED while a write is in flight needs nothing here: the commit
        // transaction completes the gesture and removes its checkpoint; a write that reaches the
        // store after the commit has a stale base and is refused there (or, if a store accepted it,
        // discarded as `staleBase` at the next launch, never recovered).
        //
        // What stays: a kill after the in-flight write has landed and before this delete has. The
        // next launch then recovers the gesture's last checkpoint as one undoable step — as for a
        // kill an instant before Escape, which that durable state cannot be told from.
        guard cancelled, let store, active.checkpointed || active.lastWrite != nil else { return }
        let lastWrite = active.lastWrite
        checkpointedGestures.remove(gestureID)
        let variantID = active.variantID
        Task { [weak self] in
            await lastWrite?.value
            do {
                try await store.deleteCheckpoints(gestures: [gestureID])
            } catch {
                // B1-A review item 7: a cancelled gesture's checkpoint that could not be deleted would come
                // back at the next launch as a recovered step; the failure is recorded, never swallowed.
                let code = (error as? PhotoError)?.code.rawValue ?? "error"
                self?.onEvent?(.checkpointDeleteFailed(gestureID: gestureID, variantID: variantID, code: code))
                return
            }
            // The in-flight write's own completion recorded the gesture as checkpointed (the gesture
            // was no longer active when it landed): it has none any more.
            self?.checkpointedGestures.remove(gestureID)
        }
    }

    private func startCheckpointLoop() {
        guard let gestureID = gesture?.gestureID else { return }
        let now = services.now
        gesture?.loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let active = self.gesture, active.gestureID == gestureID else { return }
                let due = active.cadence.nextDue
                let wait = max(0.02, min(0.25, (due ?? (now() + 0.25)) - now()))
                try? await Task.sleep(for: .milliseconds(Int(wait * 1000)))
                guard !Task.isCancelled, let current = self.gesture, current.gestureID == gestureID else { return }
                if current.cadence.isDue(at: now()) { self.writeCheckpoint() }
            }
        }
    }

    private func writeCheckpoint() {
        guard var active = gesture, let store, let head = heads[active.variantID], let headRecipe = head.recipe else { return }
        let version = active.cadence.beginWrite(at: services.now())
        let sequence = Int64(active.cadence.writes)
        let recipe = Self.edited(headRecipe, patch: active.patch, pin: active.pin, autoCA: autoCAEstimates[active.variantID])
        guard let bytes = try? RecipeEncoder.encode(recipe) else {
            active.cadence.endWrite(version: version)
            gesture = active
            return
        }
        let checkpoint = GestureCheckpoint(
            gestureID: active.gestureID, variantID: active.variantID, baseRevisionID: head.revision, baseGeneration: head.generation,
            checkpointSequence: sequence, recipe: bytes, recipeHash: services.digester.sha256(of: bytes),
            recordedAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1000)
        )
        let barriers = services.barriers
        let gestureID = active.gestureID
        let previous = active.lastWrite
        active.lastWrite = Task { [weak self] in
            await previous?.value
            let outcome: String
            do {
                let result = try await store.writeCheckpoint(checkpoint)
                outcome = result.rawValue
                if result == .written, let barriers {
                    // C1: pause-only and off the main thread; the gesture continues.
                    Task.detached { barriers.reach(.c1) }
                }
            } catch {
                outcome = "failed:" + ((error as? PhotoError)?.code.rawValue ?? "error")
            }
            guard let self else { return }
            if self.gesture?.gestureID == gestureID {
                self.gesture?.cadence.endWrite(version: version)
                if outcome == CheckpointWriteOutcome.written.rawValue { self.gesture?.checkpointed = true }
            } else if outcome == CheckpointWriteOutcome.written.rawValue {
                self.checkpointedGestures.insert(gestureID)
            }
            self.onEvent?(.checkpoint(gestureID: gestureID, variantID: checkpoint.variantID, outcome: outcome, sequence: sequence))
        }
        gesture = active
    }

    // MARK: Launch recovery (ADR-040 item 2)

    private func recoverAtLaunch(store: any EditStore, epoch: Int) async {
        defer { if epoch == self.epoch { setReady() } }
        var recovered = 0
        var failedCount = 0
        do {
            let checkpoints = try await store.recoveryCheckpoints()
            for checkpoint in checkpoints {
                guard epoch == self.epoch else { return }
                do {
                    if try await recover(checkpoint, store: store) { recovered += 1 }
                } catch {
                    failedCount += 1
                    let typed = (error as? PhotoError) ?? PhotoError(.databaseFailure, safeDiagnostic: "recovery failed")
                    onEvent?(.recoveryFailed(code: typed.code, diagnostic: typed.safeDiagnostic))
                }
            }
        } catch {
            failedCount += 1
            let typed = (error as? PhotoError) ?? PhotoError(.databaseFailure, safeDiagnostic: "reading checkpoints failed")
            onEvent?(.recoveryFailed(code: typed.code, diagnostic: typed.safeDiagnostic))
        }
        guard epoch == self.epoch else { return }
        if recovered > 0 {
            recoveryNotice = recovered == 1 ? "Recovered 1 unfinished edit" : "Recovered \(recovered) unfinished edits"
        }
        if failedCount > 0 {
            recoveryNotice = (recoveryNotice.map { $0 + ". " } ?? "")
                + "\(failedCount) unfinished edit\(failedCount == 1 ? "" : "s") could not be recovered now; offered again at the next launch"
        }
        updateSaveState()
    }

    /// Recovers one checkpoint (true) or discards it as stale (false). `keptInSession`: an edit
    /// kept for recovery after a save failure and restored while the app still runs.
    private func recover(_ checkpoint: GestureCheckpoint, store: any EditStore, keptInSession: Bool = false) async throws -> Bool {
        let state = try await store.historyState(for: checkpoint.variantID)
        let digest = services.digester.sha256(of: checkpoint.recipe)
        let recipe = try? services.codec.decode(checkpoint.recipe, ownerAssetID: state.assetID, context: .write)
        guard state.head == checkpoint.baseRevisionID, state.generation == checkpoint.baseGeneration, let recipe,
              digest == checkpoint.recipeHash
        else {
            let reason = recipe == nil || digest != checkpoint.recipeHash ? "invalidRecipe" : "staleBase"
            let intent = try EditIntents.encode(EditIntents.DiscardCheckpoint(gesture: checkpoint.gestureID, reason: reason, variant: checkpoint.variantID))
            _ = try await store.discardCheckpoint(CheckpointDiscard(commandID: CommandID(), intent: intent, gestureID: checkpoint.gestureID))
            onEvent?(.discardedCheckpoint(gestureID: checkpoint.gestureID, variantID: checkpoint.variantID, reason: reason))
            return false
        }
        // The checkpoint stores no label: the recovered step is named after what the gesture
        // changed against its base ("Exposure", "Contrast", …; S09). A base that cannot be read
        // keeps S05's name.
        let base = try? services.codec.decode(state.headRecipe, ownerAssetID: state.assetID, context: .read)
        let step = base.map { HistoryLabels.gestureLabel(from: $0, to: recipe) } ?? EditPatch.setExposure(recipe.exposure).historyLabel
        let label = keptInSession ? HistoryLabels.restoredKept(step) : HistoryLabels.recovered(step)
        let newRevision = RevisionID()
        let event = HistoryEventID()
        let commandID = CommandID()
        let intent = try EditIntents.encode(EditIntents.Recover(
            base: checkpoint.baseRevisionID, checkpointSequence: checkpoint.checkpointSequence, event: event,
            expectedGeneration: checkpoint.baseGeneration.rawValue, gesture: checkpoint.gestureID, newRevision: newRevision,
            recipeHash: checkpoint.recipeHash, variant: checkpoint.variantID
        ))
        let acknowledgement = try await store.commitRevision(RevisionCommit(
            commandID: commandID, kind: EditCommandKind.recover, intent: intent, variantID: checkpoint.variantID,
            baseRevisionID: checkpoint.baseRevisionID, expectedGeneration: checkpoint.baseGeneration, newRevisionID: newRevision,
            historyEventID: event, action: .recover, label: label, recipe: checkpoint.recipe, recipeHash: checkpoint.recipeHash,
            completesGesture: checkpoint.gestureID, provenance: CommandProvenance(osRawIdentity: services.osRawIdentity())
        ))
        if lastSaved.map({ $0.sequence < acknowledgement.sequence }) ?? true {
            lastSaved = .revision(acknowledgement.sequence, acknowledgement.revisionID)
        }
        onEvent?(.recovered(acknowledgement, gestureID: checkpoint.gestureID))
        historyRevision += 1
        onHeadAcknowledged?(checkpoint.variantID, acknowledgement)
        return true
    }

    // MARK: Flags, ratings and labels (S05a, ADR-041)

    /// What a submitted batch is called until it is acknowledged.
    public struct BatchTicket: Sendable, Hashable {
        public let commandID: CommandID
        public let batchID: BatchID
        public let targetCount: Int
        public let label: String
    }

    /// The outcome of ``setMetadata(_:on:scope:known:)``.
    public enum MetadataSubmission: Sendable, Hashable {
        case submitted(BatchTicket)
        /// Every target already had the value: no batch (nothing to save or undo).
        case unchanged
        /// Not accepted (the reason: `notWritable`, `saveFailureOutstanding`, `queueFull`,
        /// `keptForRecovery`, `noTargets`); the shown values stay.
        case refused(reason: String)

        public var ticket: BatchTicket? {
            if case .submitted(let ticket) = self { return ticket }
            return nil
        }
    }

    /// The flag/rating/label to show for a variant: the acknowledged value (`acknowledged`, from
    /// its descriptor or record) with every predicted change of this session applied.
    public func displayedMetadata(_ variantID: VariantID, acknowledged: PhotoMetadata) -> PhotoMetadata {
        overlay[variantID]?.applied(to: acknowledged) ?? acknowledged
    }

    /// True while a command that may change this photo's head is not yet acknowledged
    /// (badges add "saving").
    public func isMetadataPending(_ variantID: VariantID) -> Bool {
        pending.contains { $0.touches(variantID) && $0.movesHead }
    }

    /// Why a flag/rating/label change cannot be accepted now, or nil.
    public var metadataBlockedReason: String? {
        if !isWritable { return isCatalogOpen ? "This catalog is open read-only" : "No catalog is open" }
        if batchStore == nil { return "This catalog needs a format upgrade for flags and ratings" }
        if failure != nil { return "Saving failed: choose Retry or Discard in the banner first" }
        if pending.count >= EditCommitter.capacity { return "Saving… waiting for disk" }
        if !isReady { return "Recovering unfinished edits…" }
        return nil
    }

    /// Sets one flag/rating/label value on the frozen targets as **one** batch (S05a brief
    /// section 2.5). The prediction is shown at once; nil when refused (the reason is in the
    /// event) or when every target already has the value (`known` holds the acknowledged
    /// metadata the caller has; an unknown target is always submitted).
    @discardableResult
    public func setMetadata(
        _ value: MetadataValue, on frozen: [VariantID], scope: BatchScope, known: [VariantID: PhotoMetadata] = [:]
    ) -> MetadataSubmission {
        let targets = MetadataCommandPlanner.distinct(frozen)
        guard metadataBlockedReason == nil, committer != nil, !targets.isEmpty, targets.count <= BatchLimits.maximumTargets else {
            let full = pending.count >= EditCommitter.capacity
            let reason = failure != nil ? "saveFailureOutstanding" : (full ? "queueFull" : (targets.isEmpty ? "noTargets" : "notWritable"))
            onEvent?(.refused(reason: reason))
            if full { updateSaveState(waitingForDisk: true) }
            return .refused(reason: reason)
        }
        guard keptForRecovery.isDisjoint(with: targets) else {
            onEvent?(.refused(reason: "keptForRecovery"))
            return .refused(reason: "keptForRecovery")
        }
        let allHold = targets.allSatisfy { variant in
            guard let acknowledged = heads[variant]?.metadata ?? known[variant] else { return false }
            return value.holds(in: displayedMetadata(variant, acknowledged: acknowledged))
        }
        guard !allHold else {
            onEvent?(.metadataUnchanged(field: value.field.rawValue, value: value.storedValue, targets: targets.count))
            return .unchanged
        }
        let commandID = CommandID()
        let batchID = BatchID()
        let label = MetadataLabels.batch(value, count: targets.count)
        let eventLabel = MetadataLabels.event(value, count: targets.count)
        let serial = nextSerial()
        pending.append(PendingCommand(
            commandID: commandID, variantID: targets[0], kind: .batch, label: label, gestureID: nil, submittedAt: services.now(),
            targets: Set(targets), batchID: batchID, eventLabel: eventLabel, serial: serial
        ))
        predictMetadata(value, on: targets, serial: serial)
        onEvent?(.batchSubmitted(commandID: commandID, batchID: batchID, role: .apply, field: value.field.rawValue, value: value.storedValue,
                                 scope: scope, targets: targets, label: label))
        updateSaveState()
        let epoch = self.epoch
        enqueueStep { [weak self] in
            await self?.computeBatch(value, targets: targets, scope: scope, commandID: commandID, batchID: batchID, label: label,
                                     eventLabel: eventLabel, epoch: epoch)
        }
        return .submitted(BatchTicket(commandID: commandID, batchID: batchID, targetCount: targets.count, label: label))
    }

    private func computeBatch(
        _ value: MetadataValue, targets: [VariantID], scope: BatchScope, commandID: CommandID, batchID: BatchID, label: String,
        eventLabel: String, epoch: Int
    ) async {
        guard epoch == self.epoch, let entry = pending.first(where: { $0.commandID == commandID }), let batchStore else { return }
        // Prediction bases: the predicted head of every photo a pending command touches (it is
        // in `heads`), else the persisted head (nothing pending can move it).
        let missing = targets.filter { heads[$0] == nil }
        if !missing.isEmpty {
            do {
                let read = try await batchStore.metadataHeads(for: missing)
                guard epoch == self.epoch else { return }
                for head in read where heads[head.variantID] == nil {
                    heads[head.variantID] = PredictedHead(revision: head.head, generation: head.generation, recipe: nil, metadata: head.metadata)
                }
            } catch {
                let typed = (error as? PhotoError) ?? PhotoError(.databaseFailure, commandID: commandID, safeDiagnostic: "reading heads failed")
                clearPrediction(of: entry)
                dropPending(commandID, event: .failed(commandID: commandID, code: typed.code, diagnostic: typed.safeDiagnostic))
                return
            }
        }
        do {
            var planned: [EditIntents.BatchSet.Target] = []
            var setTargets: [MetadataSetTarget] = []
            var moves = 0
            for (index, variant) in targets.enumerated() {
                guard let head = heads[variant] else {
                    throw PhotoError(.invalidInput, commandID: commandID, safeDiagnostic: "a target photo is no longer in the catalog")
                }
                let newRevision = RevisionID()
                planned.append(EditIntents.BatchSet.Target(
                    baseRevision: head.revision, expectedGeneration: head.generation.rawValue, index: index, newRevisionID: newRevision,
                    variant: variant
                ))
                setTargets.append(MetadataSetTarget(
                    itemIndex: index, variantID: variant, baseRevisionID: head.revision, expectedGeneration: head.generation,
                    newRevisionID: newRevision
                ))
                if !value.holds(in: head.metadata) {
                    moves += 1
                    heads[variant] = PredictedHead(revision: newRevision, generation: try head.generation.next(), recipe: head.recipe,
                                                   metadata: value.applied(to: head.metadata))
                }
            }
            let plannedChunks = MetadataCommandPlanner.chunks(planned, size: min(batchChunkSize, BatchLimits.maximumChunkSize))
            let targetChunks = MetadataCommandPlanner.chunks(setTargets, size: min(batchChunkSize, BatchLimits.maximumChunkSize))
            let header = BatchHeader(
                batchID: batchID, kind: BatchKindName.metadataSet, role: .apply, field: value.field.rawValue, value: value.storedValue,
                sourceBatchID: nil, scope: scope, targetCount: targets.count, chunkCount: plannedChunks.count, label: label
            )
            var chunks: [MetadataSetChunk] = []
            for (index, (intentTargets, chunkTargets)) in zip(plannedChunks, targetChunks).enumerated() {
                let intent = try EditIntents.encode(EditIntents.BatchSet(
                    batchID: batchID, chunk: .init(count: plannedChunks.count, index: index), eventLabel: eventLabel, field: value.field.rawValue,
                    label: label, scope: scope, targetCount: targets.count, targets: Array(intentTargets), value: value.storedValue
                ))
                chunks.append(MetadataSetChunk(
                    commandID: index == 0 ? commandID : CommandID(), intent: intent, header: header, value: value, chunkIndex: index,
                    eventLabel: eventLabel, targets: Array(chunkTargets)
                ))
            }
            markQueued(commandID)
            onEvent?(.batchQueued(commandIDs: chunks.map(\.commandID), batchID: batchID, role: .apply, sourceBatchID: nil, items: targets.count,
                                  predictedMoves: moves, targets: targets))
            await hand(.metadataBatch(chunks))
        } catch {
            let typed = (error as? PhotoError) ?? PhotoError(.invalidInput, commandID: commandID, safeDiagnostic: "batch could not be encoded")
            dropPending(commandID, event: .failed(commandID: commandID, code: typed.code, diagnostic: typed.safeDiagnostic))
            await reloadMetadataHeads(Set(targets))
            raiseFailure(typed, commandID: commandID)
        }
    }

    // MARK: Decoder upgrade (S04b)

    /// The outcome of ``upgradeDecoder(_:scope:)``.
    public enum DecoderUpgradeSubmission: Sendable, Hashable {
        case submitted(BatchTicket)
        /// Not accepted (`notWritable`, `noDecoderUpgrades`, `saveFailureOutstanding`, `queueFull`,
        /// `recovering`, `noTargets`, `tooManyTargets`, `keptForRecovery`); nothing changed.
        case refused(reason: String)

        public var ticket: BatchTicket? {
            if case .submitted(let ticket) = self { return ticket }
            return nil
        }
    }

    /// Why a decoder upgrade cannot be accepted now, or nil.
    public var decoderUpgradeBlockedReason: String? {
        if !isWritable { return isCatalogOpen ? "This catalog is open read-only" : "No catalog is open" }
        if !(batchStore is any DecoderUpgradeStore) { return "This catalog needs a format upgrade for RAW decoder updates" }
        if failure != nil { return "Saving failed: choose Retry or Discard in the banner first" }
        if pending.count >= EditCommitter.capacity { return "Saving… waiting for disk" }
        if !isReady { return "Recovering unfinished edits…" }
        return nil
    }

    /// Why ``upgradeDecoder(_:scope:)`` refuses `targets` distinct photos now, in the order of
    /// ``decoderUpgradeBlockedReason`` (B1-A review item 6: each refusal names its own cause), or nil.
    func decoderUpgradeRefusal(targets: Int) -> String? {
        if !isWritable || committer == nil { return "notWritable" }
        if !(batchStore is any DecoderUpgradeStore) { return "noDecoderUpgrades" }
        if failure != nil { return "saveFailureOutstanding" }
        if pending.count >= EditCommitter.capacity { return "queueFull" }
        if !isReady { return "recovering" }
        if targets == 0 { return "noTargets" }
        if targets > BatchLimits.maximumTargets { return "tooManyTargets" }
        return nil
    }

    /// Re-pins each photo's decoder from `from` to `to` as **one** batch (S04b): Develop's
    /// command on the active photo (`scope` `.active`), or the Library command on the frozen
    /// selection. Each changed photo gets one new revision whose recipe differs from its head only
    /// in the pin (one history step, "Update to Apple RAW decoder 9 (from 8)"); a photo whose
    /// predicted head is no longer pinned to `from` is left unchanged. The new head is predicted at
    /// once (``onPredictedHeadChanged``); Saved only after every chunk is acknowledged. Develop
    /// ⌘Z undoes one photo's step, Library ⌘Z the whole batch. Older revisions are never rewritten.
    @discardableResult
    public func upgradeDecoder(_ requests: [DecoderUpgradeRequest], scope: BatchScope) -> DecoderUpgradeSubmission {
        var seen: Set<VariantID> = []
        let distinct = requests.filter { seen.insert($0.variantID).inserted }
        if let reason = decoderUpgradeRefusal(targets: distinct.count) {
            onEvent?(.refused(reason: reason))
            if reason == "queueFull" { updateSaveState(waitingForDisk: true) }
            return .refused(reason: reason)
        }
        let targets = distinct.map(\.variantID)
        guard keptForRecovery.isDisjoint(with: targets) else {
            onEvent?(.refused(reason: "keptForRecovery"))
            return .refused(reason: "keptForRecovery")
        }
        let commandID = CommandID()
        let batchID = BatchID()
        let label = Self.bounded(DecoderUpgradeText.batchLabel(targets: distinct.map(\.to.decoderVersion), count: distinct.count))
        pending.append(PendingCommand(
            commandID: commandID, variantID: targets[0], kind: .batch, label: label, gestureID: nil,
            commandKind: EditCommandKind.decoderUpgrade, submittedAt: services.now(), targets: Set(targets), batchID: batchID,
            eventLabel: distinct.count == 1
                ? DecoderUpgradeText.historyLabel(from: distinct[0].from.decoderVersion, to: distinct[0].to.decoderVersion) : label,
            serial: nextSerial(), changesRecipe: true
        ))
        onEvent?(.batchSubmitted(commandID: commandID, batchID: batchID, role: .apply, field: DecoderUpgradeText.batchField,
                                 value: DecoderUpgradeText.batchValue, scope: scope, targets: targets, label: label))
        updateSaveState()
        let epoch = self.epoch
        enqueueStep { [weak self] in
            await self?.computeDecoderUpgrade(distinct, scope: scope, commandID: commandID, batchID: batchID, label: label, epoch: epoch)
        }
        return .submitted(BatchTicket(commandID: commandID, batchID: batchID, targetCount: distinct.count, label: label))
    }

    private func computeDecoderUpgrade(
        _ requests: [DecoderUpgradeRequest], scope: BatchScope, commandID: CommandID, batchID: BatchID, label: String, epoch: Int
    ) async {
        guard epoch == self.epoch, pending.contains(where: { $0.commandID == commandID }) else { return }
        // Every target's predicted recipe: a photo whose recipe is not known here (never opened, or
        // only a flag batch touched it) waits for its own commands, then reads its persisted head.
        for request in requests where heads[request.variantID]?.recipe == nil {
            await waitForQuiescence(request.variantID, excluding: commandID)
            guard epoch == self.epoch, pending.contains(where: { $0.commandID == commandID }) else { return }
            await loadRecipe(request.variantID)
        }
        guard epoch == self.epoch, pending.contains(where: { $0.commandID == commandID }) else { return }
        do {
            var targets: [DecoderUpgradeTarget] = []
            var intentTargets: [EditIntents.DecoderUpgrade.Target] = []
            var predictions: [(VariantID, PredictedHead)] = []
            for (index, request) in requests.enumerated() {
                guard let head = heads[request.variantID], let recipe = head.recipe else {
                    throw PhotoError(.invalidInput, commandID: commandID, safeDiagnostic: "a target photo's recipe could not be read")
                }
                let newRevision = RevisionID()
                let config = recipe.providerConfig
                let pinnedFrom = config.isPinned && config.decoderVersion == request.from.decoderVersion
                    && (config.providerID ?? "") == request.from.providerID
                let changes = pinnedFrom && request.from != request.to
                var bytes: Data?
                var hash: SHA256Digest?
                if changes {
                    let upgraded = recipe.repinned(providerID: request.to.providerID, decoderVersion: request.to.decoderVersion)
                    let encoded = try services.codec.encodeForWrite(upgraded)
                    bytes = encoded
                    hash = services.digester.sha256(of: encoded)
                    predictions.append((request.variantID, PredictedHead(
                        revision: newRevision, generation: try head.generation.next(), recipe: upgraded, metadata: head.metadata
                    )))
                }
                targets.append(DecoderUpgradeTarget(
                    itemIndex: index, variantID: request.variantID, baseRevisionID: head.revision, expectedGeneration: head.generation,
                    newRevisionID: newRevision, recipe: bytes, recipeHash: hash,
                    eventLabel: DecoderUpgradeText.historyLabel(from: request.from.decoderVersion, to: request.to.decoderVersion)
                ))
                intentTargets.append(EditIntents.DecoderUpgrade.Target(
                    baseRevision: head.revision, expectedGeneration: head.generation.rawValue, from: request.from, index: index,
                    newRevisionID: newRevision, recipeHash: hash, to: request.to, variant: request.variantID
                ))
            }
            guard !predictions.isEmpty else {
                // Every photo is already on another pin (or the requested one): nothing to save or undo.
                dropPending(commandID, event: .metadataUnchanged(field: DecoderUpgradeText.batchField, value: DecoderUpgradeText.batchValue,
                                                                 targets: requests.count))
                return
            }
            let size = min(batchChunkSize, BatchLimits.maximumChunkSize)
            let targetChunks = MetadataCommandPlanner.chunks(targets, size: size)
            let intentChunks = MetadataCommandPlanner.chunks(intentTargets, size: size)
            let header = BatchHeader(
                batchID: batchID, kind: BatchKindName.decoderUpgrade, role: .apply, field: DecoderUpgradeText.batchField,
                value: DecoderUpgradeText.batchValue, sourceBatchID: nil, scope: scope, targetCount: requests.count,
                chunkCount: targetChunks.count, label: label
            )
            var chunks: [DecoderUpgradeChunk] = []
            for (index, (chunkTargets, chunkIntent)) in zip(targetChunks, intentChunks).enumerated() {
                let intent = try EditIntents.encode(EditIntents.DecoderUpgrade(
                    batchID: batchID, chunk: .init(count: targetChunks.count, index: index), label: label, scope: scope,
                    targetCount: requests.count, targets: Array(chunkIntent)
                ))
                chunks.append(DecoderUpgradeChunk(
                    commandID: index == 0 ? commandID : CommandID(), intent: intent, header: header, chunkIndex: index, targets: Array(chunkTargets)
                ))
            }
            for (variant, predicted) in predictions {
                heads[variant] = predicted
                if let recipe = predicted.recipe { onPredictedHeadChanged?(variant, recipe) }
            }
            markQueued(commandID)
            onEvent?(.batchQueued(commandIDs: chunks.map(\.commandID), batchID: batchID, role: .apply, sourceBatchID: nil, items: requests.count,
                                  predictedMoves: predictions.count, targets: requests.map(\.variantID)))
            await hand(.decoderUpgrade(chunks))
        } catch {
            // Nothing was predicted yet: the shown heads stay the acknowledged ones.
            let typed = (error as? PhotoError) ?? PhotoError(.invalidInput, commandID: commandID, safeDiagnostic: "decoder update could not be encoded")
            dropPending(commandID, event: .failed(commandID: commandID, code: typed.code, diagnostic: typed.safeDiagnostic))
            raiseFailure(typed, commandID: commandID)
        }
    }

    /// Library ⌘Z: undoes the newest applied batch on the persisted Library undo list as one
    /// unit (ADR-041 item 1). Photos changed since are kept and reported.
    public func undoLibraryBatch() { libraryBatchMove(.undo) }

    /// Library ⇧⌘Z: redoes the newest undone batch.
    public func redoLibraryBatch() { libraryBatchMove(.redo) }

    private func libraryBatchMove(_ direction: HeadMove.Direction) {
        // S20a: a streamed batch (Auto Tone on each photo) is still adding items: its undo waits.
        guard metadataBlockedReason == nil, committer != nil, streamedBatch == nil else {
            onNothingToChange?()
            return
        }
        let commandID = CommandID()
        let batchID = BatchID()
        let serial = nextSerial()
        pending.append(PendingCommand(
            commandID: commandID, variantID: VariantID(), kind: direction == .undo ? .batchUndo : .batchRedo, label: "", gestureID: nil,
            submittedAt: services.now(), batchID: batchID, serial: serial
        ))
        updateSaveState()
        let epoch = self.epoch
        enqueueStep { [weak self] in
            await self?.computeBatchMove(direction, commandID: commandID, batchID: batchID, epoch: epoch)
        }
    }

    private func computeBatchMove(_ direction: HeadMove.Direction, commandID: CommandID, batchID: BatchID, epoch: Int) async {
        await waitForAllQuiescence(excluding: commandID)
        guard epoch == self.epoch, let batchStore, let index = pending.firstIndex(where: { $0.commandID == commandID }) else { return }
        guard failure == nil else {
            dropPending(commandID, event: .refused(reason: "saveFailureOutstanding"))
            return
        }
        let serial = pending[index].serial
        var touched: Set<VariantID> = []
        do {
            let state = try await batchStore.libraryUndoState()
            guard epoch == self.epoch else { return }
            libraryUndo = state
            if (direction == .undo ? state.undoUnsupported : state.redoUnsupported) != nil {
                // The list's top is an entry this version does not undo (C19-1(b)): never skip it.
                dropPending(commandID, event: .refused(reason: "unsupportedLibraryEntry"))
                batchNotice = "\(direction == .undo ? "Undo" : "Redo"): the newest Library action can't be changed by this version"
                onNothingToChange?()
                return
            }
            guard let source = direction == .undo ? state.undo : state.redo else {
                dropPending(commandID, event: .nothingToChange(kind: direction == .undo ? EditCommandKind.batchUndo : EditCommandKind.batchRedo,
                                                               variantID: pending[index].variantID))
                onNothingToChange?()
                return
            }
            let items = try await batchStore.batchItems(source.batchID)
            let heads = try await batchStore.metadataHeads(for: items.map(\.variantID))
            // S19c: a keyword definition command without photo targets has no items by design.
            guard epoch == self.epoch, !items.isEmpty || source.definitionOnly else {
                dropPending(commandID, event: .refused(reason: "emptyBatch"))
                return
            }
            let byVariant = Dictionary(heads.map { ($0.variantID, $0) }, uniquingKeysWith: { first, _ in first })
            let label = Self.bounded(direction == .undo ? MetadataLabels.undo(source.label) : MetadataLabels.redo(source.label))
            // S20a: undoing or redoing a develop batch moves photos between recipes; a
            // flag/rating/label batch keeps them.
            let changesRecipes = DevelopBatchKind(rawValue: source.kind) != nil
            var planned: [BatchMoveItem] = []
            var predicted: [VariantID: PhotoMetadata] = [:]
            for item in items {
                guard let head = byVariant[item.variantID] else {
                    throw PhotoError(.integrityFailure, commandID: commandID, safeDiagnostic: "a batch item's photo has no head")
                }
                let action = BatchMoveAction.classify(direction, sourceStatus: item.status, before: item.beforeRevision, after: item.afterRevision,
                                                      head: head.head, redoTop: head.redoTop)
                let target: RevisionID = switch action {
                case .revert: item.beforeRevision
                case .reapply: item.afterRevision
                case .skip, .conflict: head.head
                }
                planned.append(BatchMoveItem(itemIndex: item.itemIndex, variantID: item.variantID, action: action, head: head.head,
                                             expectedGeneration: head.generation, target: target))
                if action == .revert || action == .reapply {
                    let metadata = action == .revert ? item.beforeMetadata : item.afterMetadata
                    predicted[item.variantID] = metadata
                    touched.insert(item.variantID)
                    // S04b: a batch that changed recipes (a decoder upgrade) moves the head to a
                    // revision with another recipe: the prediction reloads it, never keeps the old one.
                    let keepsRecipe = !BatchKindName.changesRecipe(source.kind)
                    self.heads[item.variantID] = PredictedHead(
                        revision: target, generation: try head.generation.next(),
                        recipe: keepsRecipe && !changesRecipes ? self.heads[item.variantID]?.recipe : nil, metadata: metadata
                    )
                } else if self.heads[item.variantID] == nil {
                    self.heads[item.variantID] = PredictedHead(revision: head.head, generation: head.generation, recipe: nil, metadata: head.metadata)
                }
            }
            // A definition-only source has one chunk without items (its `target_count` 1 names the keyword).
            let chunks = planned.isEmpty ? [planned[...]] : MetadataCommandPlanner.chunks(planned, size: min(batchChunkSize, BatchLimits.maximumChunkSize))
            let header = BatchHeader(
                batchID: batchID, kind: source.kind, role: direction == .undo ? .undo : .redo, field: source.field, value: source.value,
                sourceBatchID: source.batchID, scope: source.scope, targetCount: max(planned.count, 1), chunkCount: chunks.count, label: label
            )
            var moveChunks: [BatchMoveChunk] = []
            for (chunkIndex, chunk) in chunks.enumerated() {
                let intent = try EditIntents.encode(EditIntents.BatchMove(
                    action: direction == .undo ? "batch.undo" : "batch.redo", batchID: batchID,
                    chunk: .init(count: chunks.count, index: chunkIndex), eventLabel: label, field: source.field,
                    items: chunk.map { EditIntents.BatchMove.Item(action: $0.action, expectedGeneration: $0.expectedGeneration.rawValue, head: $0.head,
                                                                   index: $0.itemIndex, target: $0.target, variant: $0.variantID) },
                    kind: source.kind, label: label, sourceBatchID: source.batchID, targetCount: max(planned.count, 1), value: source.value
                ))
                moveChunks.append(BatchMoveChunk(
                    commandID: chunkIndex == 0 ? commandID : CommandID(), intent: intent, header: header, chunkIndex: chunkIndex,
                    eventLabel: label, items: Array(chunk)
                ))
            }
            if let current = pending.firstIndex(where: { $0.commandID == commandID }) {
                pending[current].targets = Set(predicted.keys)
                pending[current].label = label
                pending[current].eventLabel = label
                pending[current].changesRecipe = BatchKindName.changesRecipe(source.kind)
                if BatchKindName.changesRecipe(source.kind) { pending[current].commandKind = source.kind }
                pending[current].changesRecipes = changesRecipes
            }
            if changesRecipes { awaitedBatches.insert(commandID) }
            predictMetadata(predicted, serial: serial)
            markQueued(commandID)
            onEvent?(.batchSubmitted(commandID: commandID, batchID: batchID, role: header.role, field: source.field, value: source.value,
                                     scope: nil, targets: planned.map(\.variantID), label: label))
            onEvent?(.batchQueued(commandIDs: moveChunks.map(\.commandID), batchID: batchID, role: header.role, sourceBatchID: source.batchID,
                                  items: planned.count, predictedMoves: predicted.count, targets: planned.map(\.variantID)))
            if changesRecipes { chainWaitsForBatch = commandID }
            await hand(.batchMove(moveChunks))
            if changesRecipes {
                // The moved photos show their settings again once the move is saved; later
                // commands are computed after that (their recipes are read again).
                let moved = await batchEnd(of: commandID)
                if chainWaitsForBatch == commandID { chainWaitsForBatch = nil }
                guard epoch == self.epoch else { return }
                await settleDevelopHeads(moved)
            }
        } catch {
            let typed = (error as? PhotoError) ?? PhotoError(.databaseFailure, commandID: commandID, safeDiagnostic: "Library undo planning failed")
            abandonBatchWaiter(commandID)
            if chainWaitsForBatch == commandID { chainWaitsForBatch = nil }
            dropPending(commandID, event: .failed(commandID: commandID, code: typed.code, diagnostic: typed.safeDiagnostic))
            // Predictions made before the failure never happen: back to the persisted heads.
            await reloadMetadataHeads(touched)
            onNothingToChange?()
        }
    }

    /// The committer finished a batch (every chunk acknowledged) or a chunk failed.
    private func batchCommitted(_ commandID: CommandID, _ result: Result<[BatchChunkAcknowledgement], PhotoError>, epoch: Int) {
        guard epoch == self.epoch else { return }
        let entry = pending.first(where: { $0.commandID == commandID })
        switch result {
        case .success(let acknowledgements):
            pending.removeAll { $0.commandID == commandID }
            let items = acknowledgements.flatMap(\.result.items)
            var counts: [String: Int] = [:]
            for item in items { counts[item.status.rawValue, default: 0] += 1 }
            let moved = Set(items.filter(\.status.movesHead).map(\.variantID))
            if let last = acknowledgements.last, let batchID = entry?.batchID ?? acknowledgements.first?.result.batchID,
               lastSaved.map({ $0.sequence < last.sequence }) ?? true {
                lastSaved = .batch(last.sequence, batchID, moved.count)
            }
            let latency = entry.map { services.now() - $0.submittedAt } ?? -1
            let role: BatchRole = switch entry?.kind {
            case .batchUndo: .undo
            case .batchRedo: .redo
            default: .apply
            }
            if let batchID = acknowledgements.first?.result.batchID, entry?.announcesEnd ?? true {
                onEvent?(.batchAcknowledged(
                    batchID: batchID, role: role, sequences: acknowledgements.map(\.sequence.rawValue), counts: counts,
                    latencySeconds: latency, replayed: acknowledgements.allSatisfy(\.replayed)
                ))
            }
            // S19c: what the batch did to a keyword definition (its first or last chunk says).
            let definition = acknowledgements.compactMap(\.result.definition).first
            let definitionChanged = definition == .applied || definition == .reverted || definition == .reapplied
            if entry?.kind == .batchUndo || entry?.kind == .batchRedo {
                let conflicted = items.filter { $0.status == .conflict }.map(\.variantID)
                let verb = entry?.kind == .batchUndo ? "Undo" : "Redo"
                if definition == .conflict {
                    // S19c: the keyword definition itself changed since (rehearsal: the photo count
                    // stays S19c's wording; S05a review's photo names are for photo conflicts only).
                    batchNotice = conflicted.isEmpty
                        ? "\(verb): the keyword changed since; kept"
                        : "\(verb): the keyword and \(conflicted.count == 1 ? "1 photo" : "\(conflicted.count) photos") changed since; kept"
                } else if !conflicted.isEmpty {
                    batchNotice = Self.conflictNotice(verb: verb, conflicted: conflicted, name: photoName)
                } else if moved.isEmpty, !definitionChanged {
                    batchNotice = definition == .skipped
                        ? "\(verb): nothing to change; the keyword already shows it"
                        : "\(verb): nothing to change; the photos already show it"
                } else {
                    batchNotice = nil
                }
            }
            for variant in moved where history[variant] != nil { refreshHistory(variant) }
            onBatchAcknowledged?(moved, definitionChanged)
            if !moved.isEmpty { historyRevision += 1 }
            if entry?.changesRecipes == true {
                // S20a: recipes changed (a develop batch, or a Library undo/redo of one): the
                // grid's thumbnails and Develop's record follow the new Saved heads.
                var hashes: [VariantID: SHA256Digest] = [:]
                for item in items { if let hash = item.recipeHash { hashes[item.variantID] = hash } }
                onRecipesAcknowledged?(moved, hashes)
            } else {
                onMetadataAcknowledged?(moved)
            }
            notifyMetadata(entry?.targets ?? moved)
            refreshLibraryUndo()
            if let entry, entry.developKind != nil { developChunkAcknowledged(entry, acknowledgements) }
            finishBatchWaiter(commandID, items: items)
            if !keptGestures.isEmpty { scheduleKeptRestore(immediately: true) }
        case .failure(let error):
            onEvent?(.failed(commandID: commandID, code: error.code, diagnostic: error.safeDiagnostic))
            raiseFailure(error, commandID: commandID)
        }
        updateSaveState()
        resumeChangeWaiters()
    }

    /// "Undo: 1 photo changed since; kept IMG_0042.CR3" / "Undo: 3 photos changed since; kept
    /// A.CR3, B.CR3 and 1 more" (names the photos kept; a photo whose name is not known is counted).
    nonisolated static func conflictNotice(verb: String, conflicted: [VariantID], name: ((VariantID) -> String?)?) -> String {
        let count = conflicted.count
        let lead = count == 1 ? "\(verb): 1 photo changed since; kept" : "\(verb): \(count) photos changed since; kept"
        let names = conflicted.prefix(3).compactMap { variant in name?(variant).flatMap { $0.isEmpty ? nil : $0 } }
        guard !names.isEmpty else { return lead }
        let rest = count - names.count
        let listed = names.count == 1 ? names[0] : names.dropLast().joined(separator: ", ") + (rest > 0 ? ", " : " and ") + names[names.count - 1]
        return rest > 0 ? "\(lead) \(listed) and \(rest) more" : "\(lead) \(listed)"
    }

    public func dismissBatchNotice() {
        batchNotice = nil
    }

    /// S19c: a nonmodal note from the descriptive extension ("The keyword already exists here").
    func postBatchNotice(_ text: String?) {
        batchNotice = text
    }

    /// Edit ▸ Undo/Redo in Library: the newest batch on the persisted list, or the pending one.
    public func libraryUndoStep() -> HistoryMenuStep { libraryMenuStep(.undo) }
    public func libraryRedoStep() -> HistoryMenuStep { libraryMenuStep(.redo) }

    private func libraryMenuStep(_ direction: HeadMove.Direction) -> HistoryMenuStep {
        let verb = direction == .undo ? "Undo" : "Redo"
        guard isWritable, isReady, failure == nil, batchStore != nil else {
            return HistoryMenuStep(enabled: false, title: verb)
        }
        // S20a: a streamed batch is still adding items to the list's newest entry.
        if streamedBatch != nil { return HistoryMenuStep(enabled: false, title: "\(verb) (\(streamedBatchName) is still running)") }
        if let last = pending.last(where: \.isBatch) {
            switch (direction, last.kind) {
            case (.undo, .batch): return HistoryMenuStep(enabled: true, title: "\(verb) \(last.label)")
            case (.redo, .batch): return HistoryMenuStep(enabled: false, title: verb)
            default: return HistoryMenuStep(enabled: true, title: verb)
            }
        }
        guard let top = direction == .undo ? libraryUndo.undo : libraryUndo.redo else {
            // Empty list, or a top entry this version cannot undo/redo (disabled, never skipped).
            return HistoryMenuStep(enabled: false, title: verb)
        }
        return HistoryMenuStep(enabled: true, title: "\(verb) \(top.menuLabel)")
    }

    /// Re-reads the tops of the Library undo/redo lists (menus).
    private func refreshLibraryUndo() {
        guard let batchStore else {
            libraryUndo = .empty
            return
        }
        let epoch = self.epoch
        Task { [weak self] in
            guard let state = try? await batchStore.libraryUndoState() else { return }
            guard let self, epoch == self.epoch else { return }
            self.libraryUndo = state
        }
    }

    /// Reads the persisted heads of photos only batches touched (no recipe needed) and shows
    /// their acknowledged flag/rating/label.
    func reloadMetadataHeads(_ variants: Set<VariantID>) async {
        guard !variants.isEmpty else { return }
        guard let batchStore, let read = try? await batchStore.metadataHeads(for: Array(variants)) else {
            for variant in variants { heads[variant] = nil }
            return
        }
        var acknowledged: [VariantID: PhotoMetadata] = [:]
        for head in read {
            let recipe = heads[head.variantID].flatMap { $0.revision == head.head ? $0.recipe : nil }
            heads[head.variantID] = PredictedHead(revision: head.head, generation: head.generation, recipe: recipe, metadata: head.metadata)
            acknowledged[head.variantID] = head.metadata
        }
        for variant in variants where acknowledged[variant] == nil { heads[variant] = nil }
        predictMetadata(acknowledged, serial: nextSerial())
    }

    /// Fills the recipe of a predicted head from the persisted head (no UI callbacks).
    private func loadRecipe(_ variantID: VariantID) async {
        guard let store, let state = try? await store.historyState(for: variantID),
              let recipe = try? services.codec.decode(state.headRecipe, ownerAssetID: state.assetID, context: .read)
        else { return }
        heads[variantID] = PredictedHead(revision: state.head, generation: state.generation, recipe: recipe, metadata: state.headMetadata)
        history[variantID] = state
    }

    func nextSerial() -> Int {
        serial += 1
        return serial
    }

    private func predictMetadata(_ value: MetadataValue, on targets: [VariantID], serial: Int) {
        for variant in targets { overlay[variant, default: MetadataOverlay()].set(value, serial: serial) }
        notifyMetadata(Set(targets))
    }

    private func predictMetadata(_ values: [VariantID: PhotoMetadata], serial: Int) {
        guard !values.isEmpty else { return }
        for (variant, metadata) in values { overlay[variant, default: MetadataOverlay()].set(metadata, serial: serial) }
        notifyMetadata(Set(values.keys))
    }

    /// A batch that never reached the committer: its prediction is withdrawn.
    private func clearPrediction(of entry: PendingCommand) {
        guard entry.isBatch else { return }
        for variant in entry.targets { overlay[variant]?.clear(serial: entry.serial) }
        notifyMetadata(entry.targets)
    }

    private func notifyMetadata(_ variants: Set<VariantID>) {
        metadataRevision += 1
        if !variants.isEmpty { onPredictedMetadataChanged?(variants) }
    }

    /// A batch label within the 1…256-byte column bound.
    static func bounded(_ label: String) -> String {
        guard label.utf8.count > 256 else { return label }
        var result = ""
        for character in label {
            guard (result + String(character) + "…").utf8.count <= 256 else { break }
            result.append(character)
        }
        return result + "…"
    }

    // MARK: Develop settings batches (S20a; S20 brief section 2.3; ADR-051 item 1)

    /// What a submitted develop batch is called until it ends.
    public struct DevelopBatchTicket: Sendable, Hashable {
        public let commandID: CommandID
        public let batchID: BatchID
        public let targetCount: Int
        public let label: String
    }

    public enum DevelopSubmission: Sendable, Hashable {
        case submitted(DevelopBatchTicket)
        /// Not accepted (`notWritable`, `saveFailureOutstanding`, `queueFull`, `keptForRecovery`,
        /// `noTargets`, `noSettings`, `batchRunning`, `invalidRequest`); nothing changes.
        case refused(reason: String)

        public var ticket: DevelopBatchTicket? {
            if case .submitted(let ticket) = self { return ticket }
            return nil
        }
    }

    /// Why Paste, Sync or Reset cannot be accepted now (menus and sheets show it), or nil.
    public var developBlockedReason: String? {
        if !isWritable { return isCatalogOpen ? "This catalog is open read-only" : "No catalog is open" }
        if developStore == nil || batchStore == nil { return "This catalog needs a format upgrade before settings can be copied" }
        if failure != nil { return "Saving failed: choose Retry or Discard in the banner first" }
        if pending.count >= EditCommitter.capacity { return "Saving… waiting for disk" }
        if !isReady { return "Recovering unfinished edits…" }
        if let running = developProgress { return "\(running.kind.reportName) is still running" }
        if streamedBatch != nil { return "\(streamedBatchName) is still running" }
        return nil
    }

    /// True when the only thing in the way of a Paste, Sync or Reset is another batch that is
    /// still running (the UI then says so instead of dropping the request).
    public var isDevelopBatchRunning: Bool { developProgress != nil || streamedBatch != nil }

    /// Paste, Paste from Previous, Sync or Reset (and, since INT-2, a Library turn or flip, through
    /// ``LibraryRecipeBatchService/submitTurn(_:targets:scope:)``) over the frozen targets as **one** batch: one
    /// Library undo entry, one history step per photo whose settings change. Every target ends with
    /// an explicit outcome (applied, unchanged, skipped or conflict, with a reason); a photo that
    /// cannot take the settings keeps its previous edit untouched.
    ///
    /// The batch is driven chunk by chunk (≤500 targets): each chunk is its own command, queued
    /// only when the one before it is acknowledged. **It never holds back the user's own edits**:
    /// an edit, rating or undo issued while the batch runs is committed between two chunks (it
    /// waits for at most the chunk in flight), and while the batch is paused nothing of it is
    /// queued at all. The target list and each target's head are frozen when the command is
    /// issued; a target whose develop settings changed since then is kept (`conflict`,
    /// `changedSince`), one whose flag, rating or label changed gets the settings on its new head
    /// (see ``SettingsChunkPlanner``).
    @discardableResult
    public func submitDevelopBatch(_ request: DevelopBatchRequest) -> DevelopSubmission {
        let targets = MetadataCommandPlanner.distinct(request.targets)
        guard developBlockedReason == nil, committer != nil, let developStore, !targets.isEmpty, targets.count <= BatchLimits.maximumTargets else {
            let full = pending.count >= EditCommitter.capacity
            let reason = failure != nil ? "saveFailureOutstanding"
                : (full ? "queueFull" : (targets.isEmpty ? "noTargets" : (isDevelopBatchRunning ? "batchRunning" : "notWritable")))
            onEvent?(.refused(reason: reason))
            if full { updateSaveState(waitingForDisk: true) }
            return .refused(reason: reason)
        }
        guard keptForRecovery.isDisjoint(with: targets) else {
            onEvent?(.refused(reason: "keptForRecovery"))
            return .refused(reason: "keptForRecovery")
        }
        // INT-2: a Library turn is a relative batch of its own kind; nothing else is.
        guard request.sourceFitsKind else {
            onEvent?(.refused(reason: "invalidRequest"))
            return .refused(reason: "invalidRequest")
        }
        let chunkSize = min(batchChunkSize, BatchLimits.maximumChunkSize)
        let descriptor: DevelopBatchDescriptor
        do {
            descriptor = try DevelopBatchDescriptor(
                kind: request.kind, items: request.items, source: request.source.value, scope: request.scope, targetCount: targets.count,
                chunkCount: DevelopBatchChunks.count(targets: targets.count, chunkSize: chunkSize),
                allItems: request.items.isSuperset(of: settingsRegistry.allItemIDs)
            )
        } catch {
            onEvent?(.refused(reason: "noSettings"))
            return .refused(reason: "noSettings")
        }
        let runID = CommandID()
        developProgress = DevelopBatchProgress(commandID: runID, batchID: descriptor.batchID, kind: request.kind, phase: .preparing,
                                               total: targets.count)
        developReport = nil
        developRun = DevelopRun(runID: runID)
        setStreamedBatch(descriptor.batchID, name: request.kind.reportName)
        let epoch = self.epoch
        Task { [weak self] in
            await self?.driveDevelopBatch(descriptor, request: request, targets: targets, chunkSize: chunkSize, store: developStore, runID: runID,
                                          epoch: epoch)
        }
        return .submitted(DevelopBatchTicket(commandID: runID, batchID: descriptor.batchID, targetCount: targets.count, label: descriptor.label))
    }

    /// The state of the running Paste / Sync / Reset (its driver reads it between chunks).
    struct DevelopRun {
        let runID: CommandID
        var paused = false
        var cancelRequested = false
        /// The catalog is closing or the app quits: stop after the chunk in flight, record nothing more.
        var stopForClose = false
    }

    /// Drives one Paste / Sync / Reset: freezes every target's head, then for each chunk waits
    /// while paused, warms the decoder pins (off the queue), queues the chunk and waits for its
    /// acknowledgement. Cancel records the remaining chunks as skipped; a discarded save failure
    /// or a closing catalog stops the batch where it is ("applied to N of M").
    private func driveDevelopBatch(
        _ descriptor: DevelopBatchDescriptor, request: DevelopBatchRequest, targets: [VariantID], chunkSize: Int, store developStore: any DevelopBatchStore,
        runID: CommandID, epoch: Int
    ) async {
        let started = services.now()
        var items: [BatchItemOutcome] = []
        var stopped = false
        func isCurrent() -> Bool { epoch == self.epoch && developRun?.runID == runID && developRun?.stopForClose != true }

        if let frozen = await freezeHeads(of: targets, epoch: epoch), isCurrent() {
            let planner = SettingsChunkPlanner(
                store: developStore, codec: services.codec, digester: services.digester, registry: settingsRegistry, pins: pinResolver,
                source: request.source, items: request.items, frozen: frozen, revisions: self.store, lens: lensResolver,
                importDefaults: importDefaultsBaseline, looks: cameraLookChecker
            )
            if developProgress?.commandID == runID, developProgress?.phase == .preparing { developProgress?.phase = .running }
            for chunkIndex in 0..<descriptor.chunkCount {
                await waitWhileDevelopPaused(runID)
                guard isCurrent() else {
                    stopped = true
                    break
                }
                let lower = chunkIndex * chunkSize
                let slice = Array(targets[lower..<min(lower + chunkSize, targets.count)])
                if developRun?.cancelRequested != true {
                    // Inspections of originals happen here, before the chunk is queued.
                    await planner.prepare(slice)
                    await waitWhileDevelopPaused(runID)
                    guard isCurrent() else {
                        stopped = true
                        break
                    }
                }
                let chunkPlanner: any DevelopChunkPlanning = developRun?.cancelRequested == true ? CancelledChunkPlanner() : planner
                let committed = await commitDevelopItems(
                    descriptor, items: slice.enumerated().map { (itemIndex: lower + $0.offset, variantID: $0.element) }, firstChunkIndex: chunkIndex,
                    planner: chunkPlanner, announcing: chunkIndex == 0 ? targets : nil, final: chunkIndex == descriptor.chunkCount - 1,
                    chunkSize: chunkSize, tracksProgress: true
                )
                guard let committed else {
                    // Refused, failed and discarded, or dropped: the batch stops where it is.
                    stopped = true
                    break
                }
                items += committed
            }
        } else {
            stopped = true
        }

        let closing = developRun?.runID == runID && developRun?.stopForClose == true
        guard epoch == self.epoch else { return }
        if developRun?.runID == runID { developRun = nil }
        if developProgress?.commandID == runID { developProgress = nil }
        if streamedBatch == descriptor.batchID { setStreamedBatch(nil) }
        // A batch stopped by a closing catalog or a quit shows no report now: the next open of the
        // catalog says how far it got.
        guard !closing else { return }
        let cancelled = items.contains { $0.reason == SettingsSkipReason.cancelled.rawValue }
        developReport = DevelopBatchReport(batchID: descriptor.batchID, kind: descriptor.kind, label: descriptor.label, total: targets.count,
                                           items: items, cancelled: cancelled, stopped: stopped)
        if !stopped {
            var counts: [String: Int] = [:]
            for item in items { counts[item.status.rawValue, default: 0] += 1 }
            onEvent?(.developBatchFinished(batchID: descriptor.batchID, kind: descriptor.kind.rawValue, total: targets.count, counts: counts,
                                           cancelled: cancelled, latencySeconds: services.now() - started))
        }
    }

    /// Each target's head when the command was issued: the predicted head of a photo a pending
    /// command touches, else its persisted head. Runs in the command chain, so it is ordered
    /// after every command issued before the batch. Writes nothing.
    private func freezeHeads(of targets: [VariantID], epoch: Int) async -> [VariantID: RevisionID]? {
        await withCheckedContinuation { continuation in
            enqueueStep { [weak self] in
                guard let self, epoch == self.epoch, let batchStore = self.batchStore else {
                    continuation.resume(returning: nil)
                    return
                }
                var frozen: [VariantID: RevisionID] = [:]
                let missing = targets.filter { self.heads[$0] == nil }
                if !missing.isEmpty {
                    guard let read = try? await batchStore.metadataHeads(for: missing) else {
                        continuation.resume(returning: nil)
                        return
                    }
                    for head in read { frozen[head.variantID] = head.head }
                }
                for target in targets {
                    if let head = self.heads[target] { frozen[target] = head.revision }
                }
                continuation.resume(returning: frozen)
            }
        }
    }

    private func waitWhileDevelopPaused(_ runID: CommandID) async {
        while developRun?.runID == runID, developRun?.paused == true, developRun?.stopForClose != true {
            await withCheckedContinuation { continuation in developPauseWaiters.append(continuation) }
        }
    }

    private func resumeDevelopPauseWaiters() {
        let waiters = developPauseWaiters
        developPauseWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    /// Commits `items` as one or more chunks (`firstChunkIndex…`) of the batch `descriptor` and
    /// returns once they are acknowledged — the recorded outcomes, or nil when the submission was
    /// refused, failed and was discarded, or was dropped. `announcing` (the whole frozen target
    /// list) is passed with the first chunk, `final` with the last one. Paste / Sync / Reset pass
    /// one chunk of ≤500 targets at a time; Auto Tone passes one photo at a time.
    public func commitDevelopItems(
        _ descriptor: DevelopBatchDescriptor, items: [(itemIndex: Int, variantID: VariantID)], firstChunkIndex: Int,
        planner: any DevelopChunkPlanning, announcing: [VariantID]?, final: Bool, chunkSize: Int = 1, tracksProgress: Bool = false
    ) async -> [BatchItemOutcome]? {
        // A full queue is waited out (the batch never drops a photo because the user is editing),
        // and so is a save failure of another command: the batch goes on after Retry or Discard.
        // It stops only when its own chunk is discarded.
        let epoch = self.epoch
        while epoch == self.epoch, failure != nil || pending.count >= EditCommitter.capacity {
            await withCheckedContinuation { continuation in changeWaiters.append(continuation) }
        }
        guard epoch == self.epoch, isWritable, isReady, failure == nil, committer != nil, developStore != nil, !items.isEmpty,
              keptForRecovery.isDisjoint(with: items.map(\.variantID))
        else {
            onEvent?(.refused(reason: failure != nil ? "saveFailureOutstanding" : "notWritable"))
            return nil
        }
        return await withCheckedContinuation { continuation in
            startDevelopSubmission(
                descriptor, commandID: CommandID(), indexed: items, firstChunkIndex: firstChunkIndex, chunkSize: chunkSize, planner: planner,
                announcing: announcing, final: final, tracksProgress: tracksProgress, completion: { continuation.resume(returning: $0) }
            )
        }
    }

    /// A batch that is still adding items begins or ends (Library ⌘Z / ⇧⌘Z wait meanwhile, and
    /// say for what).
    public func setStreamedBatch(_ batchID: BatchID?, name: String = "Auto Tone") {
        streamedBatch = batchID
        streamedBatchName = name
        if batchID == nil { refreshLibraryUndo() }
    }

    /// The report of a streamed batch (its job counts the items it committed).
    public func publishDevelopReport(_ report: DevelopBatchReport?) {
        developReport = report
    }

    public func dismissDevelopReport() {
        developReport = nil
    }

    /// The catalog's newest develop batch when it stopped before reaching every target (ADR-061
    /// item 4: a catalog close, a quit or a crash; it is never resumed), with how far it got:
    /// "Sync Settings (10999 Photos): applied to 500 of 10999; interrupted by a catalog close,
    /// quit or crash; not resumed" (the count is the photos whose settings it changed). **Derived
    /// from catalog state only** (the batch row and its recorded items), never from a preference.
    /// Nil when the newest batch reached every target, when there is none, or when the catalog
    /// cannot say. A batch killed before its first chunk committed left nothing in the catalog
    /// and changed nothing, so there is nothing to report.
    ///
    /// S18b: the one exception is the import-defaults step, which **is** resumed at the next open
    /// (``LensDefaultsBatchJob/resumeInterrupted(lens:camera:reader:)``) and reports its own result,
    /// so it is never announced here as "not resumed".
    public func interruptedDevelopBatch() async -> InterruptedDevelopBatch? {
        // Batch B1-H: an import-defaults step is the one batch that IS continued at the next open
        // (`LensDefaultsBatchJob.resumeInterrupted(lens:camera:reader:)`), so it is never reported as "not resumed".
        guard let developStore, let batchStore, let latest = try? await developStore.latestDevelopBatch(),
              latest.itemCount < latest.targetCount, latest.kind != DevelopBatchKind.importDefaults.rawValue,
              let items = try? await batchStore.batchItems(latest.batchID)
        else { return nil }
        let applied = items.filter { $0.status == .applied }.count
        return InterruptedDevelopBatch(batchID: latest.batchID, label: latest.label, total: latest.targetCount, applied: applied)
    }

    private func startDevelopSubmission(
        _ descriptor: DevelopBatchDescriptor, commandID: CommandID, indexed: [(itemIndex: Int, variantID: VariantID)], firstChunkIndex: Int,
        chunkSize: Int, planner: any DevelopChunkPlanning, announcing: [VariantID]?, final: Bool, tracksProgress: Bool,
        completion: (([BatchItemOutcome]?) -> Void)?
    ) {
        let variants = indexed.map(\.variantID)
        var entry = PendingCommand(
            commandID: commandID, variantID: variants[0], kind: .batch, label: descriptor.label, gestureID: nil, submittedAt: services.now(),
            targets: Set(variants), batchID: descriptor.batchID, eventLabel: descriptor.eventLabel, serial: nextSerial()
        )
        entry.developKind = descriptor.kind
        entry.changesRecipes = true
        entry.tracksProgress = tracksProgress
        entry.announcesEnd = final
        entry.batchTargetCount = descriptor.targetCount
        pending.append(entry)
        awaitedBatches.insert(commandID)
        if let announcing {
            onEvent?(.batchSubmitted(commandID: commandID, batchID: descriptor.batchID, role: .apply, field: DevelopBatchKind.field,
                                     value: descriptor.value, scope: descriptor.scope, targets: announcing, label: descriptor.label))
        }
        notifyMetadata(Set(variants))
        updateSaveState()
        let epoch = self.epoch
        enqueueStep { [weak self] in
            let items = await self?.computeDevelopChunks(
                descriptor, commandID: commandID, indexed: indexed, firstChunkIndex: firstChunkIndex, chunkSize: chunkSize, planner: planner,
                epoch: epoch
            )
            completion?(items)
        }
    }

    /// The chain step of one develop chunk: takes each target's base (its predicted head now),
    /// hands the chunk to the committer and waits for **this chunk's** acknowledgement, so the
    /// commands issued after it are computed against the heads it left. The wait is one chunk's
    /// own computation and transaction, never the batch.
    private func computeDevelopChunks(
        _ descriptor: DevelopBatchDescriptor, commandID: CommandID, indexed: [(itemIndex: Int, variantID: VariantID)], firstChunkIndex: Int,
        chunkSize: Int, planner: any DevelopChunkPlanning, epoch: Int
    ) async -> [BatchItemOutcome]? {
        guard epoch == self.epoch, pending.contains(where: { $0.commandID == commandID }), let batchStore else {
            awaitedBatches.remove(commandID)
            return nil
        }
        let variants = indexed.map(\.variantID)
        // Bases: the predicted head of every photo a pending command touches (it is in `heads`),
        // else the persisted head (nothing pending can move it).
        let missing = variants.filter { heads[$0] == nil }
        if !missing.isEmpty {
            do {
                let read = try await batchStore.metadataHeads(for: missing)
                guard epoch == self.epoch else { return nil }
                for head in read where heads[head.variantID] == nil {
                    heads[head.variantID] = PredictedHead(revision: head.head, generation: head.generation, recipe: nil, metadata: head.metadata)
                }
            } catch {
                let typed = (error as? PhotoError) ?? PhotoError(.databaseFailure, commandID: commandID, safeDiagnostic: "reading heads failed")
                awaitedBatches.remove(commandID)
                dropPending(commandID, event: .failed(commandID: commandID, code: typed.code, diagnostic: typed.safeDiagnostic))
                notifyMetadata(Set(variants))
                return nil
            }
        }
        do {
            var targets: [DevelopBatchTarget] = []
            targets.reserveCapacity(indexed.count)
            for (index, variant) in indexed {
                guard let head = heads[variant] else {
                    throw PhotoError(.invalidInput, commandID: commandID, safeDiagnostic: "a target photo is no longer in the catalog")
                }
                targets.append(DevelopBatchTarget(itemIndex: index, variantID: variant, baseRevisionID: head.revision,
                                                  expectedGeneration: head.generation, newRevisionID: RevisionID()))
            }
            let chunks = try DevelopBatchChunks.make(descriptor, targets: targets, firstChunkIndex: firstChunkIndex, chunkSize: chunkSize,
                                                     commandID: commandID)
            // The outcomes are computed in the committer just before the transaction: until the
            // chunk is acknowledged the recipes these photos will have are not known here.
            for variant in variants { heads[variant]?.recipe = nil }
            markQueued(commandID)
            onEvent?(.batchQueued(commandIDs: chunks.map(\.commandID), batchID: descriptor.batchID, role: .apply, sourceBatchID: nil,
                                  items: targets.count, predictedMoves: 0, targets: variants))
            chainWaitsForBatch = commandID
            await hand(.developBatch(DevelopBatchJob(chunks: chunks, planner: planner)))
        } catch {
            let typed = (error as? PhotoError) ?? PhotoError(.invalidInput, commandID: commandID, safeDiagnostic: "the develop batch could not be encoded")
            awaitedBatches.remove(commandID)
            dropPending(commandID, event: .failed(commandID: commandID, code: typed.code, diagnostic: typed.safeDiagnostic))
            await reloadMetadataHeads(Set(variants))
            raiseFailure(typed, commandID: commandID)
            return nil
        }
        let items = await batchEnd(of: commandID)
        if chainWaitsForBatch == commandID { chainWaitsForBatch = nil }
        guard epoch == self.epoch else { return nil }
        await settleDevelopHeads(items)
        return items
    }

    /// One develop chunk was acknowledged: exact progress (the items it recorded), and the ledger
    /// event the kill scenarios anchor on.
    private func developChunkAcknowledged(_ entry: PendingCommand, _ acknowledgements: [BatchChunkAcknowledgement]) {
        for acknowledgement in acknowledgements {
            var counts: [String: Int] = [:]
            for item in acknowledgement.result.items { counts[item.status.rawValue, default: 0] += 1 }
            let cancelled = acknowledgement.result.items.contains { $0.reason == SettingsSkipReason.cancelled.rawValue }
            onEvent?(.developChunkCommitted(commandID: acknowledgement.commandID, batchID: acknowledgement.result.batchID,
                                            chunkIndex: acknowledgement.result.chunkIndex, sequence: acknowledgement.sequence.rawValue,
                                            counts: counts, cancelled: cancelled))
            if entry.tracksProgress, developProgress?.batchID == acknowledgement.result.batchID {
                developProgress?.add(acknowledgement.result.items)
            }
        }
    }

    /// After a develop chunk (or a Library undo/redo of a develop batch): each item's photo is at
    /// its recorded head with a recipe that is read again when needed; photos Develop has loaded
    /// are reloaded now and shown (``onPredictedHeadChanged``).
    private func settleDevelopHeads(_ items: [BatchItemOutcome]?) async {
        guard let items else { return }
        var loaded: [VariantID] = []
        for item in items {
            guard let generation = try? VariantGeneration(item.generation) else { continue }
            let metadata = heads[item.variantID]?.metadata ?? .unmarked
            if item.status.movesHead || heads[item.variantID]?.revision != item.afterRevision {
                heads[item.variantID] = PredictedHead(revision: item.afterRevision, generation: generation, recipe: nil, metadata: metadata)
            }
            if history[item.variantID] != nil { loaded.append(item.variantID) }
        }
        for variant in loaded where !pending.contains(where: { $0.touches(variant) && $0.queued }) {
            await reloadHead(variant)
        }
    }

    /// The end of a batch command the chain waits for: its recorded items, or nil when it was
    /// discarded or dropped (or the catalog changed).
    private func batchEnd(of commandID: CommandID) async -> [BatchItemOutcome]? {
        if let items = batchEnds.removeValue(forKey: commandID) {
            awaitedBatches.remove(commandID)
            return items
        }
        guard awaitedBatches.contains(commandID), pending.contains(where: { $0.commandID == commandID }) else {
            awaitedBatches.remove(commandID)
            return nil
        }
        return await withCheckedContinuation { continuation in batchEndWaiters[commandID] = continuation }
    }

    private func finishBatchWaiter(_ commandID: CommandID, items: [BatchItemOutcome]) {
        guard awaitedBatches.contains(commandID) else { return }
        if let waiter = batchEndWaiters.removeValue(forKey: commandID) {
            awaitedBatches.remove(commandID)
            waiter.resume(returning: items)
        } else {
            batchEnds[commandID] = items
        }
    }

    private func abandonBatchWaiter(_ commandID: CommandID) {
        awaitedBatches.remove(commandID)
        batchEnds[commandID] = nil
        batchEndWaiters.removeValue(forKey: commandID)?.resume(returning: nil)
    }

    private func abandonAllBatchWaiters() {
        let waiters = batchEndWaiters
        batchEndWaiters = [:]
        batchEnds = [:]
        awaitedBatches = []
        chainWaitsForBatch = nil
        for waiter in waiters.values { waiter.resume(returning: nil) }
    }

    /// Pause after the chunk being saved now. Nothing of a paused batch is queued, so your own
    /// edits are saved at once while it is paused.
    public func pauseDevelopBatch() {
        guard let progress = developProgress, progress.phase == .running, developRun?.runID == progress.commandID else { return }
        developRun?.paused = true
        developProgress?.phase = .paused
    }

    public func resumeDevelopBatch() {
        guard let progress = developProgress, progress.phase == .paused, developRun?.runID == progress.commandID else { return }
        developRun?.paused = false
        developProgress?.phase = .running
        resumeDevelopPauseWaiters()
    }

    /// Cancel: chunks already saved stay (and Library ⌘Z undoes them as one batch); the remaining
    /// photos are recorded as `skipped: cancelled` and are not changed.
    public func cancelDevelopBatch() {
        guard let progress = developProgress, progress.phase != .cancelling, developRun?.runID == progress.commandID else { return }
        developRun?.cancelRequested = true
        developRun?.paused = false
        developProgress?.phase = .cancelling
        resumeDevelopPauseWaiters()
    }

    /// The catalog is closing or the app quits: the running Paste / Sync / Reset stops after the
    /// chunk in flight and records nothing more (the photos it reached stay changed; the next
    /// open of the catalog says "applied to N of M; interrupted by a catalog close, quit or
    /// crash; not resumed", read from the catalog).
    public func stopDevelopBatchForClose() {
        guard developRun != nil else { return }
        developRun?.stopForClose = true
        resumeDevelopPauseWaiters()
    }

    /// The photo's persisted head with its recipe bytes, read once every earlier command that
    /// touches it is acknowledged (Copy and Sync take the **Saved** settings; Auto Tone analyzes
    /// the photo's current recipe). Nil when it cannot be read.
    public func settledDevelopHead(for variantID: VariantID) async -> DevelopHead? {
        await withCheckedContinuation { continuation in
            enqueueStep { [weak self] in
                guard let self, let developStore = self.developStore else {
                    continuation.resume(returning: nil)
                    return
                }
                await self.waitForQuiescence(variantID, excluding: CommandID())
                let heads = try? await developStore.developHeads(for: [variantID])
                continuation.resume(returning: heads?.first)
            }
        }
    }

    /// One step of a photo's history as a copy source (History ▸ Copy Step Settings): any stored
    /// revision of the photo, frozen (revisions are immutable).
    public func settingsSource(for variantID: VariantID, revision revisionID: RevisionID, displayName: String?) async -> Result<SettingsSource, PhotoError> {
        guard let store else {
            return .failure(PhotoError(.resourceUnavailable, safeDiagnostic: "no catalog is open"))
        }
        do {
            guard let record = try await store.revisionRecord(revisionID), record.variantID == variantID else {
                return .failure(PhotoError(.invalidInput, safeDiagnostic: "the step is not a revision of this photo"))
            }
            let state = try await store.historyState(for: variantID)
            let recipe = try services.codec.decode(record.recipe, ownerAssetID: state.assetID, context: .read)
            return .success(SettingsSource(variantID: variantID, revisionID: revisionID, recipeHash: record.recipeHash, recipe: recipe,
                                           displayName: displayName))
        } catch {
            return .failure((error as? PhotoError) ?? PhotoError(.databaseFailure, safeDiagnostic: "the step's settings could not be read"))
        }
    }

    /// The photo's Saved head as a copy, paste or sync source (a frozen, immutable revision).
    public func savedSettingsSource(for variantID: VariantID, displayName: String?) async -> Result<SettingsSource, PhotoError> {
        guard let head = await settledDevelopHead(for: variantID) else {
            return .failure(PhotoError(.resourceUnavailable, safeDiagnostic: "the photo's saved settings could not be read"))
        }
        do {
            let recipe = try services.codec.decode(head.recipe, ownerAssetID: head.assetID, context: .read)
            return .success(SettingsSource(variantID: variantID, revisionID: head.head, recipeHash: head.recipeHash, recipe: recipe,
                                           displayName: displayName))
        } catch {
            return .failure((error as Any) as? PhotoError ?? PhotoError(.integrityFailure, safeDiagnostic: "the photo's saved settings cannot be read"))
        }
    }

    // MARK: Helpers

    func enqueueStep(_ step: @escaping @MainActor () async -> Void) {
        let previous = chain
        chain = Task { @MainActor in
            await previous?.value
            await step()
        }
    }

    /// S19b: runs a foreign command (a Library op: collections, membership, Remove from Catalog,
    /// their Library undo/redo) as one step of this controller's serial chain, so there is one
    /// submission order for every catalog command the user issues.
    ///
    /// Ordering guarantee: `body` starts only after every command accepted **before** this call
    /// was acknowledged (or the queue halted with a failure, which `body` must check), and every
    /// command accepted **after** this call is computed and handed to the committer only after
    /// `body` returned. A `body` that awaits its own commits therefore gets command sequences
    /// between those of its neighbours, in the order the user issued them. Predictions of later
    /// commands (badges) still show at once; only their commits wait.
    public func runInSubmissionOrder(_ body: @escaping @MainActor () async -> Void) {
        let ticket = nextSerial()
        enqueueStep { [weak self] in
            await self?.waitForCommands(before: ticket)
            self?.submissionTicket = ticket
            await body()
            self?.submissionTicket = nil
        }
    }

    /// S19b: the Library ⌘Z/⇧⌘Z of a flag/rating/label batch, decided inside a
    /// ``runInSubmissionOrder(_:)`` step (the top of the one Library list was a batch). It is
    /// planned and handed now, in that step's place in the submission order: its pending command
    /// takes the step's ticket, so a command the user issued after the ⌘Z (a `B`, a rating) waits
    /// for its acknowledgement instead of committing first and burying the batch under a new
    /// entry. Outside such a step it is ``undoLibraryBatch()`` / ``redoLibraryBatch()``.
    public func moveLibraryBatchInSubmissionOrder(undo: Bool) async {
        let direction: HeadMove.Direction = undo ? .undo : .redo
        guard let ticket = submissionTicket else {
            libraryBatchMove(direction)
            return
        }
        // ADR-129 (S20a): never while a streamed batch is still adding items (as libraryBatchMove).
        guard metadataBlockedReason == nil, committer != nil, streamedBatch == nil else {
            onNothingToChange?()
            return
        }
        let commandID = CommandID()
        let batchID = BatchID()
        pending.append(PendingCommand(
            commandID: commandID, variantID: VariantID(), kind: undo ? .batchUndo : .batchRedo, label: "", gestureID: nil,
            submittedAt: services.now(), batchID: batchID, serial: ticket
        ))
        updateSaveState()
        await computeBatchMove(direction, commandID: commandID, batchID: batchID, epoch: epoch)
    }

    /// Until every command accepted before `ticket` is acknowledged, or the queue is halted.
    private func waitForCommands(before ticket: Int) async {
        while failure == nil, pending.contains(where: { $0.serial < ticket }) {
            await withCheckedContinuation { continuation in changeWaiters.append(continuation) }
        }
    }

    /// Hands a computed command to the committer; a halted committer keeps it for Retry.
    func hand(_ command: EditCommitter.Command) async {
        guard let committer else { return }
        if !(await committer.enqueue(command)) { held.append(command) }
    }

    func markQueued(_ commandID: CommandID) {
        if let index = pending.firstIndex(where: { $0.commandID == commandID }) { pending[index].queued = true }
    }

    func dropPending(_ commandID: CommandID, event: Event) {
        pending.removeAll { $0.commandID == commandID }
        onEvent?(event)
        updateSaveState()
        resumeChangeWaiters()
    }

    private func waitForQuiescence(_ variantID: VariantID, excluding commandID: CommandID) async {
        while failure == nil, pending.contains(where: { $0.touches(variantID) && $0.commandID != commandID && $0.queued }) {
            await withCheckedContinuation { continuation in changeWaiters.append(continuation) }
        }
    }

    /// Until every other queued command is acknowledged (a Library undo/redo plans from the
    /// persisted state of many photos).
    func waitForAllQuiescence(excluding commandID: CommandID) async {
        while failure == nil, pending.contains(where: { $0.commandID != commandID && $0.queued }) {
            await withCheckedContinuation { continuation in changeWaiters.append(continuation) }
        }
    }

    private func resumeChangeWaiters() {
        let waiters = changeWaiters
        changeWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    func updateSaveState(waitingForDisk: Bool = false) {
        if let failure {
            saveState = .failed(code: failure.code, pending: pending.count)
        } else if waitingForDisk || pending.count >= EditCommitter.capacity {
            saveState = .saving(pending: pending.count, waitingForDisk: true)
        } else if gesture != nil || !pending.isEmpty {
            saveState = .saving(pending: pending.count, waitingForDisk: false)
        } else if let lastSaved {
            switch lastSaved {
            case .revision(let sequence, let revision): saveState = .saved(sequence: sequence, revision: revision)
            case .batch(let sequence, let batch, let items): saveState = .savedBatch(sequence: sequence, batch: batch, items: items)
            case .snapshot(let sequence, let snapshot): saveState = .savedSnapshot(sequence: sequence, snapshot: snapshot)
            }
        } else {
            saveState = .nothingToSave
        }
    }
}
