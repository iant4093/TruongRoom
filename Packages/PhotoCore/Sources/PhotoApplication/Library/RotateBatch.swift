import Foundation
import PhotoContracts
import PhotoDomain

/// Library ⌘[ / ⌘] and Photo ▸ Flip (S16 brief sections 4–5; document 02): a quarter turn or a
/// flip of every photo in the frozen selection, as **one** Library undo batch with one "Rotate
/// Left/Right" or "Flip Horizontal/Vertical" step in each photo's own history.
///
/// **One batch path, not two (C16-7).** A rotation changes recipe bytes, so its batch needs
/// revision-creating chunks with a new recipe per target. That path is S20a's develop batch
/// (`DevelopBatchStore.commitDevelopChunk`, `DevelopChunkPlanning`, the generic Library undo of
/// S05a's batch tables). S16 supplies what is its own — the labels, the batch kinds and the
/// per-target rule ``applied(to:)`` — and submits through the ``LibraryRecipeBatchService`` seam.
///
/// **INT-2 (orchestrator decision 2026-10-03, rehearsal item 8):** ``DurableEditController``
/// conforms to the seam (below). A turn is a ``DevelopBatchRequest`` of the matching
/// ``DevelopBatchKind`` (`develop.rotateLeft`, …) with source ``DevelopBatchSource/relative(_:)``,
/// driven exactly like a Paste or Sync: chunks of ≤500 frozen targets, one command each, the user's
/// own edits committed between chunks (ADR-061 item 1), a target whose develop settings changed
/// after the command was issued kept as `conflict: changedSince` (ADR-061 item 2), one `edit` step
/// per photo it changes, and **one** Library undo entry undone and redone by the S05a batch moves
/// with their per-item conflict checks (ADR-041 item 1, ADR-051 item 1). ``SettingsChunkPlanner``
/// computes each target with ``applied(to:)`` and its shared pin/gate/hash step. It never falls
/// back to per-photo commands, which Library ⌘Z could not undo as one unit. Develop's ⌘[ / ⌘] act
/// on the active photo through the ordinary edit path and need none of this.
public enum LibraryTurn: String, Sendable, Hashable, CaseIterable {
    case rotateLeft
    case rotateRight
    case flipHorizontal
    case flipVertical

    /// The relative patch each target receives (composes with whatever turn the photo has).
    public var patch: EditPatch {
        switch self {
        case .rotateLeft: .rotateQuarter(-1)
        case .rotateRight: .rotateQuarter(1)
        case .flipHorizontal: .flip(.horizontal)
        case .flipVertical: .flip(.vertical)
        }
    }

    public var step: CropStep {
        switch self {
        case .rotateLeft: .rotateLeft
        case .rotateRight: .rotateRight
        case .flipHorizontal: .flipHorizontal
        case .flipVertical: .flipVertical
        }
    }

    /// The `batches.kind` / `commands.kind` of the batch (like S20a's `develop.sync`):
    /// `develop.rotateLeft`, `develop.rotateRight`, `develop.flipHorizontal`, `develop.flipVertical`.
    public var batchKind: String { developBatchKind.rawValue }

    /// INT-2: the develop batch kind this turn is submitted as.
    public var developBatchKind: DevelopBatchKind {
        switch self {
        case .rotateLeft: .rotateLeft
        case .rotateRight: .rotateRight
        case .flipHorizontal: .flipHorizontal
        case .flipVertical: .flipVertical
        }
    }

    /// The recipe one target gets: its own head turned or flipped relative to itself (the crop
    /// rectangle and angle are untouched), written at the current graph version, exactly as
    /// Develop's ⌘[ / ⌘] write it (``DurableEditController/edited(_:patch:pin:)``, which is main-actor
    /// isolated; the decoder pin is added by the caller).
    public func applied(to head: DevelopRecipe) -> DevelopRecipe {
        let turned = patch.applied(to: head)
        return turned == head ? head : turned.upgradedToCurrentGraph()
    }

    /// "Rotate Left (3 Photos)": the Library undo list entry and Edit ▸ Undo title.
    public func batchLabel(count: Int) -> String {
        "\(step.label) (\(MetadataLabels.photos(count)))"
    }

    /// Each photo's own history step: "Rotate Left", or "Rotate Left (batch of 3)".
    public func eventLabel(count: Int) -> String {
        count == 1 ? step.label : "\(step.label) (batch of \(count))"
    }

    /// The 2 s footer feedback: "Rotated 3 photos left", "Flipped 1 photo horizontally".
    public func feedback(count: Int) -> String {
        let photos = count == 1 ? "1 photo" : "\(count) photos"
        switch self {
        case .rotateLeft: return "Rotated \(photos) left"
        case .rotateRight: return "Rotated \(photos) right"
        case .flipHorizontal: return "Flipped \(photos) horizontally"
        case .flipVertical: return "Flipped \(photos) vertically"
        }
    }
}

/// What the planner decides for one target, before any transaction (the shape of S20a's
/// `DevelopTargetOutcome`).
public enum RotateTargetOutcome: Sendable, Hashable {
    /// A new revision with these exact recipe bytes (strictly decodable for the target's asset).
    case apply(recipe: Data, recipeHash: SHA256Digest)
    /// Left exactly as it is, with the reason token: `unsupportedRecipe` (the head needs a newer
    /// build or is malformed) or `decoderUnresolved` (an unpinned head whose decoder could not be
    /// resolved now, D4-2: exactly as a single edit of such a photo is refused).
    case skip(reason: String)

    public static let unsupportedRecipe = "unsupportedRecipe"
    public static let decoderUnresolved = "decoderUnresolved"
}

/// Computes one target's rotated recipe from its immutable head, outside any transaction.
public struct RotateBatchPlanner: Sendable {
    public let codec: any RecipeCodec
    public let digester: any ContentDigester

    public init(codec: any RecipeCodec, digester: any ContentDigester) {
        self.codec = codec
        self.digester = digester
    }

    /// The head recipe is strictly decoded, turned by one quarter relative to its own turns and
    /// flip (the crop rectangle and angle are untouched), written at the current graph version,
    /// pinned to `pin` when it still has its baseline's `providerDefault`, passed through the
    /// write-time gate and hashed. Nothing here writes.
    public func outcome(headRecipe: Data, assetID: AssetID, turn: LibraryTurn, pin: DecoderPin?) -> RotateTargetOutcome {
        guard let head = try? codec.decode(headRecipe, ownerAssetID: assetID, context: .read) else {
            return .skip(reason: RotateTargetOutcome.unsupportedRecipe)
        }
        if head.providerConfig.needsDecoderPin, pin == nil { return .skip(reason: RotateTargetOutcome.decoderUnresolved) }
        // The rule of `DurableEditController.edited(_:patch:pin:)` (which is main-actor isolated):
        // apply, write at the current graph, pin an unpinned head.
        var rotated = turn.applied(to: head)
        if let pin { rotated = rotated.pinning(providerID: pin.providerID, decoderVersion: pin.decoderVersion) }
        guard let bytes = try? codec.encodeForWrite(rotated) else { return .skip(reason: RotateTargetOutcome.unsupportedRecipe) }
        return .apply(recipe: bytes, recipeHash: digester.sha256(of: bytes))
    }
}

/// The seam through which Library recipe batches reach the durable batch path (see
/// ``LibraryTurn``). Its conformer owns admission, chunking, the Library undo entry, the
/// progress and the report; a caller only freezes the targets.
@MainActor
public protocol LibraryRecipeBatchService: AnyObject {
    /// Why a recipe batch cannot be accepted now (the menu item shows it), or nil.
    var recipeBatchBlockedReason: String? { get }
    /// Submits one turn or flip over the frozen targets in displayed order: one batch, one Library
    /// undo entry, one history step per photo it changes. False when refused.
    func submitTurn(_ turn: LibraryTurn, targets: [VariantID], scope: BatchScope) -> Bool
}

/// Library's ⌘[ / ⌘] and Photo ▸ Rotate Left / Right / Flip on the frozen selection.
@MainActor
public final class LibraryRotateCommand {
    /// The registered batch path: the app's ``DurableEditController`` (INT-2). Nil only in a host
    /// that registers none; the command then says so instead of doing nothing.
    public weak var service: (any LibraryRecipeBatchService)?

    public static let unavailableReason = "Rotating and flipping photos in Library is not available yet: it needs the batch settings path. "
        + "Use Develop instead (⌘[ and ⌘])."

    public init(service: (any LibraryRecipeBatchService)? = nil) {
        self.service = service
    }

    /// Why the command cannot run now, or nil.
    public func blockedReason(targetCount: Int) -> String? {
        guard let service else { return Self.unavailableReason }
        if targetCount == 0 { return "Select a photo to rotate" }
        return service.recipeBatchBlockedReason
    }

    /// True when the batch was accepted.
    public func perform(_ turn: LibraryTurn, selection: SelectionSnapshot) -> Bool {
        let targets = MetadataCommandPlanner.distinct(selection.variantIDs)
        guard blockedReason(targetCount: targets.count) == nil, let service else { return false }
        return service.submitTurn(turn, targets: targets, scope: .selection)
    }
}

extension SettingsItemID {
    /// INT-2: the one "row" a Library turn or flip batch records (`batches.value.items`): the
    /// crop's orientation (quarter turns and flip). It is not a checklist row: a turn is relative
    /// to each photo's own head and never goes through ``SettingsMerge``.
    public static let cropOrientation = SettingsItemID("crop.orientation")
}

/// INT-2 (rehearsal item 8): S20a's develop batches are the one Library recipe batch path.
extension DurableEditController: LibraryRecipeBatchService {
    /// Why a turn or flip cannot be accepted now: the develop batch's own reason ("No catalog is
    /// open", "Sync is still running", …), or nil.
    public var recipeBatchBlockedReason: String? { developBlockedReason }

    /// One turn or flip over the frozen targets in displayed order as one develop batch.
    public func submitTurn(_ turn: LibraryTurn, targets: [VariantID], scope: BatchScope) -> Bool {
        submitDevelopBatch(DevelopBatchRequest(
            kind: turn.developBatchKind, items: [.cropOrientation], source: .relative(turn), targets: targets, scope: scope
        )).ticket != nil
    }
}
