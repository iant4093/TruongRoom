import Foundation
import PhotoContracts
import PhotoDomain

// Copy / Paste / Paste from Previous / Sync / Reset (S20a; S20 brief sections 2.2–2.4; ADR-051
// item 1) on the durable command path. This file holds the request and report values, the
// chunk intents and the planner that computes a chunk's outcomes outside any transaction;
// `DurableEditController` drives the batch chunk by chunk (one Library undo entry; the user's own
// edits are committed between chunks) and `EditCommitter` commits each chunk.

/// Where a develop batch takes its settings from.
public enum DevelopBatchSource: Sendable, Hashable {
    /// One frozen, immutable revision (the settings clipboard, the previous photo, the sync source).
    case revision(SettingsSource)
    /// Each target's own import baseline (Reset).
    case baseline
    /// INT-2: each target's own head turned or flipped relative to itself (S16's Library ⌘[ / ⌘]
    /// and Photo ▸ Flip). No source photo and no checklist.
    case relative(LibraryTurn)
    /// Each target's neutral recipe (S22b Reset to Defaults; ADR-049.3): every operation at its
    /// default, the decoder pin and artifact rows kept (``DevelopRecipe/neutralDefaults()``).
    case defaults

    public var value: DevelopBatchValue.Source {
        switch self {
        case .revision(let source):
            DevelopBatchValue.Source(kind: DevelopBatchValue.Source.revisionKind, variant: source.variantID, revision: source.revisionID,
                                     recipeHash: source.recipeHash)
        case .baseline:
            DevelopBatchValue.Source(kind: DevelopBatchValue.Source.baselineKind)
        case .relative:
            DevelopBatchValue.Source(kind: DevelopBatchValue.Source.relativeKind)
        case .defaults:
            DevelopBatchValue.Source(kind: DevelopBatchValue.Source.defaultsKind)
        }
    }
}

/// One Paste, Paste from Previous, Sync or Reset over a frozen target list (WF-03), or (INT-2) one
/// Library turn or flip.
public struct DevelopBatchRequest: Sendable, Hashable {
    public let kind: DevelopBatchKind
    /// The checked rows. Reset (⌘⇧R) passes every row of the registry.
    public let items: Set<SettingsItemID>
    public let source: DevelopBatchSource
    /// The frozen targets in displayed order (the source photo is not among a sync's targets).
    public let targets: [VariantID]
    public let scope: BatchScope

    public init(kind: DevelopBatchKind, items: Set<SettingsItemID>, source: DevelopBatchSource, targets: [VariantID], scope: BatchScope) {
        self.kind = kind
        self.items = items
        self.source = source
        self.targets = targets
        self.scope = scope
    }

    /// INT-2: a relative source only with its own turn's kind, and a relative kind only with it.
    public var sourceFitsKind: Bool {
        switch source {
        case .relative(let turn): turn.developBatchKind == kind
        case .revision, .baseline: !kind.isRelative
        // S22b × INT-2 (batch B1-H): the neutral source belongs to Reset to Defaults alone.
        case .defaults: kind == .resetToDefaults
        }
    }
}

/// Everything the chunks of one develop batch share (the `batches` row).
public struct DevelopBatchDescriptor: Sendable, Hashable {
    public let batchID: BatchID
    public let kind: DevelopBatchKind
    public let items: Set<SettingsItemID>
    public let source: DevelopBatchValue.Source
    public let scope: BatchScope
    /// The frozen number of targets of the whole batch.
    public let targetCount: Int
    public let chunkCount: Int
    public let label: String
    public let eventLabel: String
    /// `batches.value` (``DevelopBatchValue/storedText()``).
    public let value: String

    public init(
        batchID: BatchID = BatchID(), kind: DevelopBatchKind, items: Set<SettingsItemID>, source: DevelopBatchValue.Source, scope: BatchScope,
        targetCount: Int, chunkCount: Int, allItems: Bool
    ) throws(PhotoError) {
        guard !items.isEmpty, items.count <= DevelopBatchLimits.maximumItems, items.allSatisfy(\.isValidToken) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "a develop batch needs 1…\(DevelopBatchLimits.maximumItems) valid setting rows")
        }
        self.batchID = batchID
        self.kind = kind
        self.items = items
        self.source = source
        self.scope = scope
        self.targetCount = targetCount
        self.chunkCount = chunkCount
        label = kind.batchLabel(count: targetCount, allItems: allItems)
        eventLabel = kind.eventLabel(count: targetCount, allItems: allItems)
        value = try DevelopBatchValue(items: items, source: source).storedText()
    }

    public var header: BatchHeader {
        BatchHeader(batchID: batchID, kind: kind.rawValue, role: .apply, field: DevelopBatchKind.field, value: value, sourceBatchID: nil,
                    scope: scope, targetCount: targetCount, chunkCount: chunkCount, label: label)
    }
}

/// The intent of one develop chunk (sorted-key JSON; the verifier V100/V101 reads it). It holds
/// identities only: the outcomes are in the command's recorded result.
struct DevelopBatchIntent: Encodable {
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

    /// The command kind (`develop.sync`, …).
    let action: String
    let batchID: BatchID
    let chunk: Chunk
    let eventLabel: String
    let items: [SettingsItemID]
    let label: String
    let scope: BatchScope
    let source: DevelopBatchValue.Source
    let targetCount: Int
    let targets: [Target]
}

public enum DevelopBatchChunks {
    /// The chunks of `targets` (item indices from `firstItemIndex`, chunk indices from
    /// `firstChunkIndex`), each with its canonical intent. `commandID` names the first chunk.
    public static func make(
        _ descriptor: DevelopBatchDescriptor, targets: [DevelopBatchTarget], firstChunkIndex: Int = 0, chunkSize: Int,
        commandID: CommandID
    ) throws(PhotoError) -> [DevelopBatchChunk] {
        let header = descriptor.header
        let slices = MetadataCommandPlanner.chunks(targets, size: min(max(1, chunkSize), BatchLimits.maximumChunkSize))
        var chunks: [DevelopBatchChunk] = []
        for (offset, slice) in slices.enumerated() {
            let index = firstChunkIndex + offset
            let intent = try CanonicalJSON.encode(DevelopBatchIntent(
                action: descriptor.kind.rawValue, batchID: descriptor.batchID, chunk: .init(count: descriptor.chunkCount, index: index),
                eventLabel: descriptor.eventLabel, items: descriptor.items.sorted(), label: descriptor.label, scope: descriptor.scope,
                source: descriptor.source, targetCount: descriptor.targetCount,
                targets: slice.map { DevelopBatchIntent.Target(baseRevision: $0.baseRevisionID, expectedGeneration: $0.expectedGeneration.rawValue,
                                                               index: $0.itemIndex, newRevisionID: $0.newRevisionID, variant: $0.variantID) }
            ))
            chunks.append(DevelopBatchChunk(commandID: offset == 0 ? commandID : CommandID(), intent: intent, header: header, chunkIndex: index,
                                            eventLabel: descriptor.eventLabel, targets: Array(slice)))
        }
        return chunks
    }

    /// `ceil(count / size)`, at least 1.
    public static func count(targets: Int, chunkSize: Int) -> Int {
        let size = min(max(1, chunkSize), BatchLimits.maximumChunkSize)
        return max(1, (targets + size - 1) / size)
    }
}

/// One submission of a develop batch to the committer: its chunks in order, and the planner that
/// computes each chunk's outcomes just before its transaction. Equality is by the chunks.
public struct DevelopBatchJob: Sendable, Hashable {
    public let chunks: [DevelopBatchChunk]
    public let planner: any DevelopChunkPlanning

    public init(chunks: [DevelopBatchChunk], planner: any DevelopChunkPlanning) {
        self.chunks = chunks
        self.planner = planner
    }

    public static func == (lhs: DevelopBatchJob, rhs: DevelopBatchJob) -> Bool { lhs.chunks == rhs.chunks }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(chunks)
    }
}

/// Computes the outcomes of a Paste / Sync / Reset chunk from immutable revisions (S20 brief
/// section 2.2), outside any transaction: the chunk's head recipes are read in windows of 32,
/// strictly decoded, merged with the checked rows of the source, pinned to the destination's
/// own decoder when it still has its baseline's `providerDefault`, re-encoded through the
/// write-time gate and hashed. Nothing here writes.
///
/// **A photo that changed after the command was issued.** The user's own edits are committed
/// between the chunks of a batch, so a target may have a newer head than the one frozen when
/// the batch was issued (`frozen`). The rule (ST-05 "later edits not overwritten"; the ADR-041
/// conflict rule):
/// - its develop settings are still those of the frozen head (only flag, rating or label steps
///   were added: the recipe hash is unchanged) → the settings are applied on the new head as one
///   more step, and the flag, rating and label stay as the user set them;
/// - its develop settings changed (an edit — a slider, a crop step or an applied preset
///   (`develop.applyPreset` is a Develop edit like any other; INT-2) —, an undo or redo, a paste, a
///   snapshot) → the photo is kept as it is: `conflict`, reason `changedSince`, reported and never
///   overwritten.
///
/// The same rule holds for the Library turns and flips (INT-2, `source == .relative`): one batch
/// path, one interleaving rule (ADR-061 item 2), although a relative turn could be applied on top.
public struct SettingsChunkPlanner: DevelopChunkPlanning {
    public let store: any DevelopBatchStore
    public let codec: any RecipeCodec
    public let digester: any ContentDigester
    public let registry: SettingsRegistry
    public let pins: (any DecoderPinResolving)?
    public let source: DevelopBatchSource
    public let items: Set<SettingsItemID>
    /// Each target's head when the command was issued (a target without an entry is not checked).
    public let frozen: [VariantID: RevisionID]
    /// Reads a frozen revision's recipe hash when a target's head has moved since.
    public let revisions: (any EditStore)?
    /// S17b: re-resolves a copied lens assignment for each destination (nil: the destination keeps its own).
    public let lens: (any LensRecipeResolving)?
    /// ADR-083 item 4 (batch B1-H): reads each target's recorded import-defaults step for Reset
    /// (nil: Reset goes to the import baseline, as before the step existed).
    public let importDefaults: (any ImportDefaultsBaselineReading)?
    /// S18b: checks a copied camera look against each destination's own camera (nil: a look is
    /// never written onto another photo; the destination keeps its own profile).
    public let looks: (any CameraLookRecipeChecking)?

    public init(
        store: any DevelopBatchStore, codec: any RecipeCodec, digester: any ContentDigester, registry: SettingsRegistry = .current,
        pins: (any DecoderPinResolving)?, source: DevelopBatchSource, items: Set<SettingsItemID>, frozen: [VariantID: RevisionID] = [:],
        revisions: (any EditStore)? = nil, lens: (any LensRecipeResolving)? = nil, importDefaults: (any ImportDefaultsBaselineReading)? = nil, looks: (any CameraLookRecipeChecking)? = nil
    ) {
        self.lens = lens
        self.importDefaults = importDefaults
        self.looks = looks
        self.store = store
        self.codec = codec
        self.digester = digester
        self.registry = registry
        self.pins = pins
        self.source = source
        self.items = items
        self.frozen = frozen
        self.revisions = revisions
    }

    public func plans(for chunk: DevelopBatchChunk) async throws -> [DevelopTargetPlan] {
        let heads = try await store.developHeads(for: chunk.targets.map(\.variantID))
        let byVariant = Dictionary(heads.map { ($0.variantID, $0) }, uniquingKeysWith: { first, _ in first })
        // ADR-083 item 4 (batch B1-H): Reset returns to the state after the photo's recorded
        // import-defaults step when it has one that still stands, otherwise to its import baseline.
        // One rule for every row (S17b's lens rows, S18b's Profile row, a sidecar baseline's rows):
        // the Reset source is that step's whole recipe. A failed read is never a guess: the photo
        // then resets to its import baseline, as without the step.
        var defaultsSteps: [VariantID: Data] = [:]
        if case .baseline = source, let importDefaults {
            defaultsSteps = (try? await importDefaults.importDefaultsRecipes(for: chunk.targets.map(\.variantID))) ?? [:]
        }
        var plans: [DevelopTargetPlan] = []
        plans.reserveCapacity(chunk.targets.count)
        for target in chunk.targets {
            guard let head = byVariant[target.variantID] else {
                throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "a target photo is no longer in the catalog")
            }
            if try await settingsChangedSinceIssued(head) {
                plans.append(DevelopTargetPlan(itemIndex: target.itemIndex, outcome: .conflict(reason: SettingsSkipReason.changedSince.rawValue)))
                continue
            }
            plans.append(await Self.plan(itemIndex: target.itemIndex, head: head, source: source, items: items, registry: registry,
                                         codec: codec, digester: digester, pins: pins, lens: lens, looks: looks,
                                         importDefaultsRecipe: defaultsSteps[target.variantID]))
        }
        return plans
    }

    /// True when the photo's head is not the one frozen at issue time **and** its recipe differs
    /// from that revision's (flag, rating and label steps copy the recipe, so they do not count).
    func settingsChangedSinceIssued(_ head: DevelopHead) async throws -> Bool {
        guard let issued = frozen[head.variantID], issued != head.head else { return false }
        guard let revisions, let record = try await revisions.revisionRecord(issued) else { return true }
        return record.recipeHash != head.recipeHash
    }

    /// Warms the decoder-pin cache for the photos of the next chunk that still have their import
    /// baseline, **before** the chunk is queued: an inspection of an original can take long, and
    /// it must never run while the chunk holds the commit queue (the user's edits are committed
    /// between chunks and wait for at most one chunk's own transaction).
    public func prepare(_ variants: [VariantID]) async {
        guard let pins, let heads = try? await store.developHeads(for: variants) else { return }
        for head in heads {
            // S19d-1: a rendered file (JPEG, HEIC, TIFF, PNG) has no RAW decoder to pin; nothing is inspected for it.
            guard let recipe = try? codec.decode(head.recipe, ownerAssetID: head.assetID, context: .read), recipe.providerConfig.needsDecoderPin else {
                continue
            }
            _ = await pins.decoderPin(for: head.variantID)
        }
    }

    /// One target's outcome. An unreadable or newer destination, an unreadable source, rows that
    /// do not apply, a decoder that cannot be pinned and a recipe the write-time gate rejects are
    /// each an explicit `skip` with its reason; the destination is then left exactly as it is.
    public static func plan(
        itemIndex: Int, head: DevelopHead, source: DevelopBatchSource, items: Set<SettingsItemID>, registry: SettingsRegistry,
        codec: any RecipeCodec, digester: any ContentDigester, pins: (any DecoderPinResolving)?, lens: (any LensRecipeResolving)? = nil,
        looks: (any CameraLookRecipeChecking)? = nil, importDefaultsRecipe: Data? = nil
    ) async -> DevelopTargetPlan {
        func skip(_ reason: SettingsSkipReason, _ notes: [SettingsItemNote] = []) -> DevelopTargetPlan {
            DevelopTargetPlan(itemIndex: itemIndex, outcome: .skip(reason: reason.rawValue), notes: notes.map(\.description))
        }
        let destination: DevelopRecipe
        do {
            destination = try codec.decode(head.recipe, ownerAssetID: head.assetID, context: .read)
        } catch {
            return skip(Self.needsNewerBuild(error) ? .destinationNeedsNewerBuild : .destinationUnreadable)
        }
        let sourceRecipe: DevelopRecipe
        switch source {
        case .relative(let turn):
            // INT-2: no merge and no checklist: the photo's own head turned or flipped, written as a
            // Develop ⌘[ / ⌘] edit is (``LibraryTurn/applied(to:)``), then pinned, gated and hashed.
            return await finish(itemIndex: itemIndex, recipe: turn.applied(to: destination), head: head, notes: [], codec: codec,
                                digester: digester, pins: pins)
        case .revision(let frozen):
            sourceRecipe = frozen.recipe
        case .defaults:
            // S22b Reset to Defaults: the whole recipe returns to the neutral defaults (every
            // operation, not only the registry's rows), keeping the pin and artifact rows; a photo
            // already neutral is `unchanged` (no revision, whatever its graph version or pin).
            guard !destination.isNeutralDefaults else { return DevelopTargetPlan(itemIndex: itemIndex, outcome: .unchanged) }
            return await finish(itemIndex: itemIndex, recipe: destination.neutralDefaults().upgradedToCurrentGraph(), head: head, notes: [],
                                codec: codec, digester: digester, pins: pins)
        case .baseline:
            guard let bytes = head.baselineRecipe else { return skip(.noBaseline) }
            do {
                let baseline = try codec.decode(bytes, ownerAssetID: head.assetID, context: .read)
                // ADR-083 item 4: the state after the recorded import-defaults step (that step was
                // made on exactly this baseline, so its recipe is the baseline plus the defaults),
                // when the photo has one; a step whose bytes this build cannot read is not used.
                if let importDefaultsRecipe, let defaults = try? codec.decode(importDefaultsRecipe, ownerAssetID: head.assetID, context: .read) {
                    sourceRecipe = defaults
                } else {
                    sourceRecipe = baseline
                }
            } catch {
                return skip(Self.needsNewerBuild(error) ? .sourceNeedsNewerBuild : .sourceUnreadable)
            }
        }
        // INT-3: grain copied onto a photo without grain is a new operation (ADR-103: grain v4, the fixed seed).
        // Batch B1-H: the destination's own oriented source size (the catalog's declared size) is
        // passed, so a copied or reset Transform or lens distortion refits a Constrain crop.
        switch SettingsMerge.merge(
            destination: destination, source: sourceRecipe, items: items, registry: registry,
            destinationGrainSeed: GrainSeed.newOperation(for: head.variantID), geometrySource: head.geometrySource
        ) {
        case .skipped(let reason):
            return skip(reason)
        case .unchanged(let notes):
            return DevelopTargetPlan(itemIndex: itemIndex, outcome: .unchanged, notes: notes.map(\.description))
        case .merged(var merged, var notes):
            // S18b: a copied camera look is written only onto a photo it is for (its own camera, provider
            // and source kind). Otherwise the photo keeps its own profile, the row is noted ("Profile
            // skipped: …") and the other checked settings still apply. Pasting Apple native always applies.
            if CameraLookSettingsRows.needsCheck(destination: destination, merged: merged) {
                let skipped: SettingsItemNote?
                if let looks {
                    skipped = await looks.skippedProfileNote(for: merged, variant: head.variantID)
                } else {
                    skipped = CameraLookSettingsRows.lookUnavailableNote
                }
                if let skipped {
                    // Lease 12 (S18 RU-5, V100): the other checked rows are merged again without the
                    // Profile row, so nothing the look alone would have brought is kept: a graph-1 photo
                    // from another camera is not moved to the current graph (or pinned and given a
                    // revision) when no other row changed it.
                    let others = items.subtracting([.cameraProfile])
                    let rest = others.isEmpty ? MergeOutcome.unchanged(notApplied: []) : SettingsMerge.merge(
                        destination: destination, source: sourceRecipe, items: others, registry: registry,
                        destinationGrainSeed: GrainSeed.newOperation(for: head.variantID), geometrySource: head.geometrySource
                    )
                    switch rest {
                    case .merged(let without, let otherNotes):
                        merged = without
                        notes = otherNotes + [skipped]
                    case .unchanged(let otherNotes):
                        return DevelopTargetPlan(itemIndex: itemIndex, outcome: .unchanged, notes: (otherNotes + [skipped]).map(\.description))
                    case .skipped(.notApplicable):
                        // Only the Profile row applied, and it was skipped: the photo is left as it is.
                        return DevelopTargetPlan(itemIndex: itemIndex, outcome: .unchanged, notes: (notes + [skipped]).map(\.description))
                    case .skipped(let reason):
                        return skip(reason)
                    }
                }
            }
            // S17b: a copied, hand-chosen lens assignment is resolved for this photo (its own
            // orientation and camera); without a resolver the photo keeps its own assignment.
            if LensSettingsRows.needsResolution(source: sourceRecipe, merged: merged) {
                if let lens, let resolved = await lens.reresolved(merged, for: head.variantID) {
                    merged = resolved
                } else {
                    // The photo keeps its own assignment; the row's switch and amounts still follow
                    // the source (batch B1-H: the amounts were dropped with the assignment).
                    var own = destination.lensProfile.with(enabled: merged.lensProfile.enabled)
                    for field in LensScaleField.allCases { own = own.with(field, merged.lensProfile.scales[field]) }
                    merged = merged.with(lensProfile: own)
                    // ADR-115 area review EF finding 14: the kept assignment is noted, never reported as copied.
                    notes.append(SettingsItemNote(item: .lensProfileCorrections, reason: LensSettingsRows.unresolvedReason))
                }
                if merged == destination { return DevelopTargetPlan(itemIndex: itemIndex, outcome: .unchanged, notes: notes.map(\.description)) }
            }
            return await finish(itemIndex: itemIndex, recipe: merged, head: head, notes: notes, codec: codec, digester: digester, pins: pins)
        }
    }

    /// A stored recipe a newer build wrote (`unsupportedOperation`), as opposed to malformed bytes.
    static func needsNewerBuild(_ error: any Error) -> Bool {
        ((error as Any) as? PhotoError)?.code == .unsupportedOperation
    }

    /// Pins an unpinned changed camera RAW recipe to the photo's own decoder, passes it through the
    /// write-time self-consistency gate and hashes it.
    public static func finish(
        itemIndex: Int, recipe: DevelopRecipe, head: DevelopHead, notes: [SettingsItemNote], codec: any RecipeCodec,
        digester: any ContentDigester, pins: (any DecoderPinResolving)?
    ) async -> DevelopTargetPlan {
        let noteTexts = notes.map(\.description)
        var final = recipe
        if final.providerConfig.needsDecoderPin {
            // Every edit revision of a camera RAW pins its decoder (S05 D4-2): this photo's own
            // inspection decides. A rendered file's configuration already names its provider and
            // version (S19d-1), so it is written as it is, also while its original is offline.
            // S23c (B1-J INDEX item 117, C3): an offline Lightroom original with a kept Smart Preview
            // is edited on its proxy, unpinned, exactly as a Develop edit of it is; the first edit
            // after the relink pins. Any other unresolved decoder is still skipped.
            switch await pins?.pinDecision(for: head.variantID) ?? .unresolved {
            case .pin(let pin):
                final = final.pinning(providerID: pin.providerID, decoderVersion: pin.decoderVersion)
            case .unpinnedLightroomProxy:
                break
            case .unresolved:
                return DevelopTargetPlan(itemIndex: itemIndex, outcome: .skip(reason: SettingsSkipReason.decoderUnresolved.rawValue), notes: noteTexts)
            }
        }
        do {
            let bytes = try codec.encodeForWrite(final)
            let hash = digester.sha256(of: bytes)
            guard hash != head.recipeHash else { return DevelopTargetPlan(itemIndex: itemIndex, outcome: .unchanged, notes: noteTexts) }
            return DevelopTargetPlan(itemIndex: itemIndex, outcome: .apply(recipe: bytes, recipeHash: hash), notes: noteTexts)
        } catch {
            return DevelopTargetPlan(itemIndex: itemIndex, outcome: .skip(reason: SettingsSkipReason.encodingRejected.rawValue), notes: noteTexts)
        }
    }
}

/// The planner of a chunk whose batch was cancelled: nothing is computed, every item is recorded
/// as `skipped: cancelled`, and no photo is touched.
public struct CancelledChunkPlanner: DevelopChunkPlanning {
    public init() {}

    public func plans(for chunk: DevelopBatchChunk) async throws -> [DevelopTargetPlan] {
        chunk.targets.map { DevelopTargetPlan(itemIndex: $0.itemIndex, outcome: .skip(reason: SettingsSkipReason.cancelled.rawValue)) }
    }
}

/// The outcomes of chunks whose recipes were computed before submission (Auto Tone: one item per
/// chunk, analyzed on the photo's head `basedOn`). A photo whose head is no longer that revision
/// when its chunk runs is a `conflict` (kept, reported), never overwritten.
public struct PrecomputedChunkPlanner: DevelopChunkPlanning {
    public struct Item: Sendable, Hashable {
        public let basedOn: RevisionID
        public let outcome: DevelopTargetOutcome
        public let notes: [String]

        public init(basedOn: RevisionID, outcome: DevelopTargetOutcome, notes: [String] = []) {
            self.basedOn = basedOn
            self.outcome = outcome
            self.notes = notes
        }
    }

    public let items: [VariantID: Item]

    public init(items: [VariantID: Item]) {
        self.items = items
    }

    public func plans(for chunk: DevelopBatchChunk) async throws -> [DevelopTargetPlan] {
        try chunk.targets.map { target in
            guard let item = items[target.variantID] else {
                throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "no computed outcome for a target")
            }
            guard item.basedOn == target.baseRevisionID else {
                return DevelopTargetPlan(itemIndex: target.itemIndex, outcome: .conflict(reason: SettingsSkipReason.changedSince.rawValue))
            }
            return DevelopTargetPlan(itemIndex: target.itemIndex, outcome: item.outcome, notes: item.notes)
        }
    }
}

/// Progress of the running develop batch (the footer: "Syncing 4,500 of 10,000 · Pause · Cancel").
/// `done` counts committed items; `total = done + remaining`, and
/// `done = applied + unchanged + skipped + conflicts` (exact reconciliation, ST-05).
public struct DevelopBatchProgress: Sendable, Hashable {
    public enum Phase: String, Sendable, Hashable {
        /// Waiting for earlier commands, or reading the targets' heads.
        case preparing
        case running
        case paused
        /// Cancel was requested: the remaining chunks are recorded as skipped.
        case cancelling
    }

    public let commandID: CommandID
    public let batchID: BatchID
    public let kind: DevelopBatchKind
    public var phase: Phase
    public let total: Int
    public var applied = 0
    public var unchanged = 0
    public var skipped = 0
    public var conflicts = 0

    public init(commandID: CommandID, batchID: BatchID, kind: DevelopBatchKind, phase: Phase, total: Int) {
        self.commandID = commandID
        self.batchID = batchID
        self.kind = kind
        self.phase = phase
        self.total = total
    }

    public var done: Int { applied + unchanged + skipped + conflicts }
    public var remaining: Int { max(0, total - done) }

    public mutating func add(_ items: [BatchItemOutcome]) {
        for item in items {
            switch item.status {
            case .applied, .reapplied, .reverted: applied += 1
            case .unchanged: unchanged += 1
            case .skipped: skipped += 1
            case .conflict: conflicts += 1
            }
        }
    }

    /// "Syncing 4,500 of 10,000", "Paused: Syncing 4,500 of 10,000". Your own edits are saved
    /// between chunks while a batch runs, and at once while it is paused.
    public var text: String {
        let counts = "\(kind.progressVerb) \(Self.grouped(done)) of \(Self.grouped(total))"
        switch phase {
        case .preparing: return "\(kind.progressVerb): preparing \(Self.grouped(total)) photo\(total == 1 ? "" : "s")…"
        case .running: return counts
        case .paused: return "Paused: \(counts)"
        case .cancelling: return "Cancelling: \(counts)"
        }
    }

    /// `phase=<p> done=<n> total=<n> applied=<n> unchanged=<n> skipped=<n> conflicts=<n>` (UI tests, ledgers).
    public var accessibilityValue: String {
        "phase=\(phase.rawValue) done=\(done) total=\(total) applied=\(applied) unchanged=\(unchanged) skipped=\(skipped) conflicts=\(conflicts)"
    }

    static func grouped(_ value: Int) -> String {
        var digits = Array(String(abs(value)))
        var index = digits.count - 3
        while index > 0 {
            digits.insert(",", at: index)
            index -= 3
        }
        return (value < 0 ? "-" : "") + String(digits)
    }
}

/// The catalog's newest develop batch, found at catalog open to have stopped before it reached
/// every target (ADR-061 item 4). Read from catalog state only (the batch row and its items).
public struct InterruptedDevelopBatch: Sendable, Hashable {
    public let batchID: BatchID
    /// The batch's label with its frozen count ("Sync Settings (50 Photos)").
    public let label: String
    /// The frozen number of targets.
    public let total: Int
    /// Items recorded `applied` (the photos whose settings it changed).
    public let applied: Int

    public init(batchID: BatchID, label: String, total: Int, applied: Int) {
        self.batchID = batchID
        self.label = label
        self.total = total
        self.applied = applied
    }

    /// "Sync Settings (50 Photos): applied to 20 of 50; interrupted by a catalog close, quit or
    /// crash; not resumed". The wording fits each way a batch is interrupted.
    public var notice: String {
        "\(label): applied to \(applied) of \(total); interrupted by a catalog close, quit or crash; not resumed"
    }
}

/// What a finished develop batch did, item by item (the nonmodal report: "Sync finished: 47
/// applied, 2 skipped, 1 unchanged · Details"). Applied and unchanged photos are only counted;
/// skipped and conflicting ones are listed with their reason (at most ``maximumRows``).
public struct DevelopBatchReport: Sendable, Hashable, Identifiable {
    public struct Row: Sendable, Hashable, Identifiable {
        public let itemIndex: Int
        public let variantID: VariantID
        public let status: BatchItemStatus
        /// A ``SettingsSkipReason`` token (or a newer build's).
        public let reason: String?
        /// `rowID:reason` of checked rows that did not apply.
        public let notes: [String]

        public var id: Int { itemIndex }

        public var reasonText: String {
            // Batch B1-H: the import-defaults step's own reasons are words too, not tokens; S18b: a defaults batch's
            // camera skip tokens ("cameraNoDefault") read as their sentence, not as the token.
            let text = reason.map { SettingsSkipReason(rawValue: $0)?.text ?? ImportDefaultsScope.text(for: $0) ?? SidecarLensRule.text(for: $0)
                ?? CameraLookStatusText.defaultsSkipText($0) ?? $0 } ?? ""
            guard !notes.isEmpty else { return text }
            // S18b: a skipped Profile row reads as a sentence ("Profile skipped: the copied look is for another camera").
            let profile = notes.compactMap(CameraLookStatusText.noteText)
            let others = notes.filter { CameraLookStatusText.noteText($0) == nil }
            var parts = text.isEmpty ? [] : [text]
            if !others.isEmpty {
                parts.append("not applied: " + others.map { $0.replacingOccurrences(of: ":", with: " (") + ")" }.joined(separator: ", "))
            }
            return (parts + profile).joined(separator: "; ")
        }
    }

    public static let maximumRows = 1_000

    public let batchID: BatchID
    public let kind: DevelopBatchKind
    public let label: String
    public let total: Int
    public let applied: Int
    public let unchanged: Int
    public let skipped: Int
    public let conflicts: Int
    /// Targets whose chunk never ran (a streamed batch that was cancelled or stopped).
    public let notRun: Int
    public let cancelled: Bool
    /// The batch stopped before its end without a Cancel (a save failure was discarded, or the
    /// catalog closed): the remaining photos were not run.
    public let stopped: Bool
    public let rows: [Row]
    /// Listed rows beyond ``maximumRows``.
    public let omittedRows: Int

    public var id: BatchID { batchID }

    public init(batchID: BatchID, kind: DevelopBatchKind, label: String, total: Int, items: [BatchItemOutcome], cancelled: Bool, stopped: Bool = false) {
        self.batchID = batchID
        self.kind = kind
        self.label = label
        self.total = total
        self.cancelled = cancelled
        self.stopped = stopped
        var counts: [BatchItemStatus: Int] = [:]
        var listed: [Row] = []
        var omitted = 0
        for item in items {
            counts[item.status, default: 0] += 1
            let notes = item.notes ?? []
            guard item.status == .skipped || item.status == .conflict || !notes.isEmpty else { continue }
            if listed.count < Self.maximumRows {
                listed.append(Row(itemIndex: item.itemIndex, variantID: item.variantID, status: item.status, reason: item.reason, notes: notes))
            } else {
                omitted += 1
            }
        }
        applied = counts[.applied] ?? 0
        unchanged = counts[.unchanged] ?? 0
        skipped = counts[.skipped] ?? 0
        conflicts = counts[.conflict] ?? 0
        notRun = max(0, total - items.count)
        rows = listed
        omittedRows = omitted
    }

    /// True when something needs the user's attention (the report then stays until dismissed).
    public var needsAttention: Bool { skipped > 0 || conflicts > 0 || notRun > 0 || !rows.isEmpty }

    /// "Sync finished: 47 applied, 2 skipped, 1 unchanged", "Sync cancelled: 500 applied, 9,500 skipped".
    public var summary: String {
        var parts: [String] = []
        if applied > 0 || (unchanged == 0 && skipped == 0 && conflicts == 0 && notRun == 0) { parts.append("\(DevelopBatchProgress.grouped(applied)) applied") }
        if skipped > 0 { parts.append("\(DevelopBatchProgress.grouped(skipped)) skipped") }
        if conflicts > 0 { parts.append("\(DevelopBatchProgress.grouped(conflicts)) changed since; kept") }
        if unchanged > 0 { parts.append("\(DevelopBatchProgress.grouped(unchanged)) unchanged") }
        if notRun > 0 { parts.append("\(DevelopBatchProgress.grouped(notRun)) not run") }
        return "\(kind.reportName) \(cancelled ? "cancelled" : (stopped ? "stopped" : "finished")): \(parts.joined(separator: ", "))"
    }

    /// `applied=<n> unchanged=<n> skipped=<n> conflicts=<n> notRun=<n> total=<n> cancelled=<0|1>` (UI tests, ledgers).
    public var accessibilityValue: String {
        "applied=\(applied) unchanged=\(unchanged) skipped=\(skipped) conflicts=\(conflicts) notRun=\(notRun) total=\(total) cancelled=\(cancelled ? 1 : 0)"
            + (stopped ? " stopped=1" : "")
    }

    /// Reasons with their counts, most frequent first ("2 photos: needs a newer TruongRoom").
    public var reasonCounts: [(reason: String, count: Int)] {
        var counts: [String: Int] = [:]
        for row in rows where row.status == .skipped || row.status == .conflict { counts[row.reason ?? "unknown", default: 0] += 1 }
        return counts.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.map { (reason: $0.key, count: $0.value) }
    }

    /// One line of the Details sheet per reason ("1 photo: <reason>"). ADR-140 P6 (orchestrator ruling on RU-3): an Update to
    /// Current Process item skipped because its original is offline or missing (S05 D4-2: the unpinned head's decoder cannot
    /// be recorded; ADR-101: a lens fact cannot be read) says so and tells the user what to do.
    public var reasonLines: [String] {
        reasonCounts.map { entry in
            let text = SettingsSkipReason(rawValue: entry.reason)?.text ?? entry.reason
            return "\(entry.count == 1 ? "1 photo" : "\(DevelopBatchProgress.grouped(entry.count)) photos"): \(text)\(Self.remedy(kind: kind, reason: entry.reason).map { ". \($0)" } ?? "")"
        }
    }

    /// What the user can do about a skip, when there is something (nil otherwise).
    public static func remedy(kind: DevelopBatchKind, reason: String?) -> String? {
        guard kind == .updateProcess, let reason, let token = SettingsSkipReason(rawValue: reason),
              token == .decoderUnresolved || token == .processInputsUnavailable else { return nil }
        return "The original is offline or missing: reconnect the original and run Update to Current Process again"
    }

    /// The report as CSV (`index,photo,outcome,reason`): opaque photo IDs, no file names.
    public var csv: String {
        var lines = ["index,photo,outcome,reason"]
        for row in rows {
            lines.append("\(row.itemIndex),\(row.variantID),\(row.status.rawValue),\"\(row.reasonText.replacingOccurrences(of: "\"", with: "\"\""))\"")
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
