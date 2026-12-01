import Foundation
import PhotoDomain

// S04b: the decoder upgrade as an S05a batch (documents 21, 26, 30; ADR-041, ADR-048). Develop's
// "Update to Apple RAW decoder N…" is a batch of one (scope `active`); the Library command is a
// batch over the frozen selection (scope `selection`). Each chunk (≤500 targets) is one command
// and one writer transaction; chunk 0 inserts the `batches` row and joins the generic Library
// undo list, so Library ⌘Z undoes the whole upgrade through `batch.undo` and each photo's own
// history shows one step that Develop ⌘Z undoes. No schema change: `batches.kind` is an open token.

/// One photo of a decoder upgrade: the predicted head and generation the transaction requires
/// (else `staleGeneration` rolls back the whole chunk; revisions are immutable, so the head
/// names the base recipe exactly), and the new revision's exact recipe bytes (the base recipe with only its pin replaced,
/// through the write-time gate). `recipe` nil: nothing to change for this photo (`unchanged`).
public struct DecoderUpgradeTarget: Sendable, Hashable {
    public let itemIndex: Int
    public let variantID: VariantID
    public let baseRevisionID: RevisionID
    public let expectedGeneration: VariantGeneration
    public let newRevisionID: RevisionID
    public let recipe: Data?
    public let recipeHash: SHA256Digest?
    /// The per-photo history label ("Update to Apple RAW decoder 9 (from 8)").
    public let eventLabel: String

    public init(
        itemIndex: Int, variantID: VariantID, baseRevisionID: RevisionID, expectedGeneration: VariantGeneration, newRevisionID: RevisionID,
        recipe: Data?, recipeHash: SHA256Digest?, eventLabel: String
    ) {
        self.itemIndex = itemIndex
        self.variantID = variantID
        self.baseRevisionID = baseRevisionID
        self.expectedGeneration = expectedGeneration
        self.newRevisionID = newRevisionID
        self.recipe = recipe
        self.recipeHash = recipeHash
        self.eventLabel = eventLabel
    }
}

/// One chunk of a decoder upgrade (`decoder.upgrade`). `intent` is the exact sorted-key JSON it
/// was first submitted with; a retry with the same command ID must carry the same bytes.
public struct DecoderUpgradeChunk: Sendable, Hashable {
    public let commandID: CommandID
    public let intent: Data
    public let header: BatchHeader
    public let chunkIndex: Int
    public let targets: [DecoderUpgradeTarget]

    public init(commandID: CommandID, intent: Data, header: BatchHeader, chunkIndex: Int, targets: [DecoderUpgradeTarget]) {
        self.commandID = commandID
        self.intent = intent
        self.header = header
        self.chunkIndex = chunkIndex
        self.targets = targets
    }
}

/// The decoder-upgrade chunk on the catalog's durable edit API (PhotoCatalog implements it on
/// schema 4 next to ``BatchStore``). Replay, errors and the B2 barrier follow ``BatchStore``.
/// The transaction refuses a target whose new recipe differs from its base in anything but the
/// provider configuration, or whose new provider configuration is not a pin (`invalidInput`).
public protocol DecoderUpgradeStore: AnyObject, Sendable {
    func commitDecoderUpgradeChunk(_ chunk: DecoderUpgradeChunk) async throws -> BatchChunkAcknowledgement
}

/// One photo the caller wants updated (planned from its inspection: Develop's active photo, or
/// the Library planner's per-file answer). The controller re-checks the photo's predicted head
/// recipe: a photo whose pin is no longer `from` is left unchanged.
public struct DecoderUpgradeRequest: Sendable, Hashable {
    public let variantID: VariantID
    public let from: DecoderPin
    public let to: DecoderPin

    public init(variantID: VariantID, from: DecoderPin, to: DecoderPin) {
        self.variantID = variantID
        self.from = from
        self.to = to
    }
}
