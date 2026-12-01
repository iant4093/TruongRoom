import Foundation
import PhotoDomain

/// The save state the toolbar and Develop show (documents 12/26/33; S05 brief section 2.2
/// step 6). `Saved` names the exact acknowledged revision and appears only when nothing is
/// pending or failed.
public enum SaveState: Sendable, Hashable {
    /// No edit was submitted in this session.
    case nothingToSave
    /// A gesture is active or commands are pending. `waitingForDisk`: the bounded queue is
    /// full and new edits are refused until it drains (backpressure, document 12).
    case saving(pending: Int, waitingForDisk: Bool)
    /// Every submitted command is durably acknowledged; the last one is this revision.
    case saved(sequence: CommandSequence, revision: RevisionID)
    /// S05a: every submitted command is durably acknowledged; the last one was a batch (its
    /// last chunk's sequence, and how many items its committed chunks applied or moved).
    case savedBatch(sequence: CommandSequence, batch: BatchID, items: Int)
    /// S20b: every submitted command is durably acknowledged; the last one was a snapshot
    /// command that moved no head (create, rename, update: the snapshot it left; delete: the one
    /// it removed).
    case savedSnapshot(sequence: CommandSequence, snapshot: SnapshotID)
    /// A command failed; later commands are held (not attempted) until Retry or Discard.
    case failed(code: PhotoErrorCode, pending: Int)

    public var text: String {
        switch self {
        case .nothingToSave: "Nothing to save"
        case .saving(_, let waiting): waiting ? "Saving… waiting for disk" : "Saving…"
        case .saved, .savedBatch, .savedSnapshot: "Saved"
        case .failed: "Save failed"
        }
    }

    /// The accessibility value the UI tests read: `saved seq=<n> rev=<uuid>` (docs 26/35),
    /// `saved seq=<n> batch=<uuid> items=<n>` (S05a), `saved seq=<n> snapshot=<uuid>` (S20b),
    /// `saving pending=<n>`, `failed code=<code> pending=<n>` or `idle`.
    public var accessibilityValue: String {
        switch self {
        case .nothingToSave: "idle"
        case .saving(let pending, let waiting): "saving pending=\(pending)" + (waiting ? " waitingForDisk" : "")
        case .saved(let sequence, let revision): "saved seq=\(sequence.rawValue) rev=\(revision)"
        case .savedBatch(let sequence, let batch, let items): "saved seq=\(sequence.rawValue) batch=\(batch) items=\(items)"
        case .savedSnapshot(let sequence, let snapshot): "saved seq=\(sequence.rawValue) snapshot=\(snapshot)"
        case .failed(let code, let pending): "failed code=\(code.rawValue) pending=\(pending)"
        }
    }

    public var isSaved: Bool {
        switch self {
        case .saved, .savedBatch, .savedSnapshot: return true
        default: return false
        }
    }
}

/// The decoder a first edit pins (D4-2): the one that rendered the frame the user edited.
public struct DecoderPin: Sendable, Hashable, Codable {
    public let providerID: String
    public let decoderVersion: String

    public init(providerID: String, decoderVersion: String) {
        self.providerID = providerID
        self.decoderVersion = decoderVersion
    }
}

/// The gesture an edit completes.
public struct GestureReference: Sendable, Hashable {
    public let gestureID: GestureID
    public let kind: EditGestureKind
    public let pin: DecoderPin?
    /// S23c (B1-J INDEX item 117, C3): the edit is made on a Lightroom Smart Preview proxy (the
    /// original is offline). It pins nothing by design, since the proxy's decoder is not the
    /// original's; the first edit after the relink pins (S23 brief section 8, S05 D4-2). Only such a
    /// gesture may leave an unpinned camera-RAW head unpinned; every other unpinned edit is refused.
    public let isUnpinnedLightroomProxy: Bool

    public init(gestureID: GestureID, kind: EditGestureKind, pin: DecoderPin?) {
        self.gestureID = gestureID
        self.kind = kind
        self.pin = pin
        isUnpinnedLightroomProxy = false
    }

    private init(proxyGesture gestureID: GestureID, kind: EditGestureKind) {
        self.gestureID = gestureID
        self.kind = kind
        pin = nil
        isUnpinnedLightroomProxy = true
    }

    /// A gesture on a Lightroom Smart Preview proxy: no pin, explicitly marked (see
    /// ``isUnpinnedLightroomProxy``).
    public static func unpinnedLightroomProxy(gestureID: GestureID, kind: EditGestureKind) -> GestureReference {
        GestureReference(proxyGesture: gestureID, kind: kind)
    }
}

/// S23c (B1-J INDEX item 117, C3): why an edit submission was refused (nothing was written).
public struct EditRefusal: Sendable, Hashable {
    public let variantID: VariantID
    /// The ledger token (`decoderUnresolved`, `queueFull`, …).
    public let reason: String
    /// What Develop shows.
    public let message: String

    public init(variantID: VariantID, reason: String, message: String) {
        self.variantID = variantID
        self.reason = reason
        self.message = message
    }
}

/// What an accepted submission is called until it is acknowledged.
public struct CommandTicket: Sendable, Hashable {
    public let commandID: CommandID
    public let variantID: VariantID
    public let newRevisionID: RevisionID?

    public init(commandID: CommandID, variantID: VariantID, newRevisionID: RevisionID?) {
        self.commandID = commandID
        self.variantID = variantID
        self.newRevisionID = newRevisionID
    }
}

/// Edit ▸ Undo/Redo: enabled state and the title naming the step ("Undo Exposure").
public struct HistoryMenuStep: Sendable, Hashable {
    public let enabled: Bool
    public let title: String

    public init(enabled: Bool, title: String) {
        self.enabled = enabled
        self.title = title
    }
}

public enum DrainOutcome: Sendable, Hashable {
    /// Every command was acknowledged.
    case drained
    /// A command failed (the queue is halted).
    case failed(PhotoErrorCode)
    /// The timeout passed with commands still pending.
    case timedOut(pending: Int)
}

/// The main-actor facade of the durable command path (S05 brief section 2.1; replaces S04's
/// in-memory `EditIntentSink`, superseding ADR-039 item 1). The work runs in an actor; this
/// facade predicts heads so a second gesture can queue behind a pending one, publishes the save
/// state and offers the failure actions of document 33. S05a adds metadata patches through the
/// same submission, acknowledgement and undo machinery.
@MainActor
public protocol DurableEditService: AnyObject {
    var saveState: SaveState { get }
    var pendingCount: Int { get }
    /// Submits one completed gesture's patch. Nil when refused (the queue is full or a save
    /// failure is outstanding); the UI then shows why and keeps the last acknowledged state.
    func submit(_ patch: EditPatch, to variantID: VariantID, gesture: GestureReference) -> CommandTicket?
    /// ⌘Z / ⇧⌘Z on a variant's own persisted history (ADR-040 item 1).
    func undo(_ variantID: VariantID)
    func redo(_ variantID: VariantID)
    func undoStep(for variantID: VariantID?) -> HistoryMenuStep
    func redoStep(for variantID: VariantID?) -> HistoryMenuStep
    /// S20b (ADR-051 item 2): a click on a History-panel step moves the head there as repeated
    /// ⌘Z (an older step) or ⇧⌘Z (a dimmed, undone step) would, as one command. Ratings and
    /// other metadata steps on the way are undone or redone with it.
    func moveHistory(_ variantID: VariantID, to revisionID: RevisionID)
    /// S20b snapshots (S20 brief section 3.2). Create pins `revisionID`, or the photo's predicted
    /// head when nil; apply creates a new revision copying the snapshot's recipe and keeping the
    /// current flag, rating and label; rename, update and delete move no head and are not on any
    /// undo list. Each returns nil (or false) when refused: the queue is full, a save failure is
    /// outstanding, the catalog is read-only, or the name is empty or longer than 256 bytes.
    func createSnapshot(of variantID: VariantID, named name: String, pinning revisionID: RevisionID?) -> SnapshotID?
    func applySnapshot(_ snapshotID: SnapshotID, to variantID: VariantID) -> CommandTicket?
    func renameSnapshot(_ snapshotID: SnapshotID, of variantID: VariantID, to name: String) -> Bool
    func updateSnapshot(_ snapshotID: SnapshotID, of variantID: VariantID) -> SnapshotID?
    func deleteSnapshot(_ snapshotID: SnapshotID, of variantID: VariantID) -> Bool
    /// Resubmits the failed command and those held behind it, with the same IDs and intents.
    func retryFailed()
    /// Drops the failed and held commands. `preserveRecovery` keeps the checkpoints of their
    /// gestures (offered as recovered edits at the next launch).
    func discardFailed(preserveRecovery: Bool) async
    /// Waits for every pending command (quit, catalog close/switch).
    func drain(timeout: Duration) async -> DrainOutcome
}
