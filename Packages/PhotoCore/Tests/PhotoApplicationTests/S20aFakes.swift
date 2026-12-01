import Foundation
import os
import PhotoContracts
import PhotoDomain
@testable import PhotoApplication

/// S20a: the in-memory store's develop-batch semantics (S20 brief section 2.3), for the facade
/// and job tests. The real store is tested in PhotoCatalogTests (S20aDevelopBatchStoreTests).
extension FakeEditStore: DevelopBatchStore {
    func commitDevelopChunk(_ chunk: DevelopBatchChunk, plans: [DevelopTargetPlan]) async throws -> BatchChunkAcknowledgement {
        await passGate()
        return try withLock {
            attempts.append(chunk.commandID)
            if let recorded = batchCommands[chunk.commandID] {
                guard recorded.intent == chunk.intent else { throw PhotoError(.invalidInput, safeDiagnostic: "reused ID") }
                return BatchChunkAcknowledgement(commandID: chunk.commandID, sequence: recorded.ack.sequence, result: recorded.ack.result, replayed: true)
            }
            if let failure = injectedFailure() { throw failure }
            guard DevelopBatchKind(rawValue: chunk.header.kind) != nil, chunk.header.field == DevelopBatchKind.field, plans.count == chunk.targets.count,
                  chunk.chunkIndex == 0 || batches[chunk.header.batchID] != nil
            else { throw PhotoError(.invalidInput, safeDiagnostic: "bad develop chunk") }
            for target in chunk.targets {
                guard let variant = variants[target.variantID], variant.head == target.baseRevisionID,
                      variant.generation == target.expectedGeneration.rawValue
                else { throw PhotoError(.staleGeneration, retryability: .permanent, safeDiagnostic: "stale") }
            }
            sequence += 1
            var outcomes: [BatchItemOutcome] = []
            var records: [BatchItemRecord] = []
            for (target, plan) in zip(chunk.targets, plans) {
                var variant = variants[target.variantID]!
                let base = revisions[variant.head]!
                var status = BatchItemStatus.unchanged
                var reason: String?
                var applied: (Data, SHA256Digest)?
                switch plan.outcome {
                case .apply(let recipe, let hash):
                    if hash != base.hash {
                        status = .applied
                        applied = (recipe, hash)
                    }
                case .unchanged:
                    break
                case .skip(let why):
                    status = .skipped
                    reason = why
                case .conflict(let why):
                    status = .conflict
                    reason = why
                }
                if let (recipe, hash) = applied {
                    // Like every non-metadata revision, it copies the base's flag, rating and label (V46).
                    revisions[target.newRevisionID] = Revision(id: target.newRevisionID, parent: base.id, recipe: recipe, hash: hash,
                                                               label: chunk.eventLabel, sequence: sequence, metadata: base.metadata, action: "edit")
                    revisionVariant[target.newRevisionID] = target.variantID
                    variant.head = target.newRevisionID
                    variant.generation += 1
                    variant.redo = []
                    variants[target.variantID] = variant
                }
                let after = applied == nil ? base.id : target.newRevisionID
                outcomes.append(BatchItemOutcome(itemIndex: target.itemIndex, variantID: target.variantID, status: status, beforeRevision: base.id,
                                                 afterRevision: after, generation: variant.generation, recipeHash: applied?.1, reason: reason,
                                                 notes: plan.notes.isEmpty ? nil : plan.notes))
                records.append(BatchItemRecord(itemIndex: target.itemIndex, variantID: target.variantID, status: status, beforeRevision: base.id,
                                               afterRevision: after, beforeMetadata: base.metadata, afterMetadata: base.metadata))
            }
            if chunk.chunkIndex == 0 {
                batches[chunk.header.batchID] = (chunk.header, sequence)
                undoList.append(chunk.header.batchID)
                redoList = []
            }
            batchItemRecords[chunk.header.batchID, default: []] += records
            let ack = BatchChunkAcknowledgement(
                commandID: chunk.commandID, sequence: try CommandSequence(sequence),
                result: BatchChunkResult(batchID: chunk.header.batchID, chunkIndex: chunk.chunkIndex, sequence: sequence, items: outcomes),
                replayed: false
            )
            batchCommands[chunk.commandID] = (chunk.intent, ack)
            return ack
        }
    }

    func developHeads(for ids: [VariantID]) async throws -> [DevelopHead] {
        try withLock {
            try ids.compactMap { id in
                guard let variant = variants[id], let head = revisions[variant.head] else { return nil }
                var root = head
                while let parent = root.parent, let next = revisions[parent] { root = next }
                // Batch B1-H: a photo whose import state was marked (an import-time step after the baseline) says whether it is still there.
                return DevelopHead(variantID: id, assetID: variant.assetID, head: variant.head, generation: try VariantGeneration(variant.generation),
                                   recipe: head.recipe, recipeHash: head.hash, baselineRevision: root.id, baselineRecipe: root.recipe,
                                   asImported: isAsImported(id))
            }
        }
    }

    func latestDevelopBatch() async throws -> BatchSummary? {
        try withLock {
            let develop = batches.filter { DevelopBatchKind(rawValue: $0.value.header.kind) != nil && $0.value.header.role == .apply }
            guard let (id, batch) = develop.max(by: { $0.value.firstSequence < $1.value.firstSequence }) else { return nil }
            return BatchSummary(
                batchID: id, kind: batch.header.kind, field: batch.header.field, value: batch.header.value, scope: batch.header.scope,
                label: batch.header.label, targetCount: batch.header.targetCount, itemCount: batchItemRecords[id]?.count ?? 0,
                firstSequence: try CommandSequence(batch.firstSequence)
            )
        }
    }

    // MARK: Test reads and edits

    /// The exposure (hundredths) of a variant's head recipe.
    func exposure(_ variant: VariantID) -> Int? {
        guard let bytes = withLock({ variants[variant].flatMap { revisions[$0.head]?.recipe } }) else { return nil }
        return S20aCodec.hundredths(bytes)
    }

    func headRecipe(_ variant: VariantID) -> Data? {
        withLock { variants[variant].flatMap { revisions[$0.head]?.recipe } }
    }

    func headLabel(_ variant: VariantID) -> String? {
        withLock { variants[variant].flatMap { revisions[$0.head]?.label } }
    }

    // `revisionCount(_:)` is S20b's (S20bFakes.swift), with the same meaning.

    /// Replaces a variant's head with a revision of arbitrary recipe bytes (a recipe a newer build
    /// wrote, or damaged bytes), as if another build had committed it.
    @discardableResult
    func forceHead(_ variant: VariantID, recipe: Data, label: String = "Edit") -> RevisionID {
        withLock {
            sequence += 1
            let id = RevisionID()
            var entry = variants[variant]!
            revisions[id] = Revision(id: id, parent: entry.head, recipe: recipe, hash: FakeDigester.digest(recipe), label: label, sequence: sequence,
                                     metadata: revisions[entry.head]?.metadata ?? .unmarked, action: "edit")
            revisionVariant[id] = variant
            entry.head = id
            entry.generation += 1
            entry.redo = []
            variants[variant] = entry
            return id
        }
    }

    /// The commit sequence of a variant's head revision (the order things were saved in).
    func headSequence(_ variant: VariantID) -> Int64? {
        withLock { variants[variant].flatMap { revisions[$0.head]?.sequence } }
    }

    /// The commit sequences of a batch's chunks, in chunk order.
    func chunkSequences(of batch: BatchID) -> [Int64] {
        withLock { batchCommands.values.filter { $0.ack.result.batchID == batch }.sorted { $0.ack.result.chunkIndex < $1.ack.result.chunkIndex }.map(\.ack.result.sequence) }
    }

    /// Batch B1-H: the photo's present head is its import state (what an import-time preset or metadata step left).
    func markImportState(_ variant: VariantID) { withLock { importStates[variant] = variants[variant]?.head } }

    /// Batch B1-H (the catalog's `asImported` over this store; call inside `withLock`): from the head back to the
    /// baseline (or the marked import state) every revision is a metadata revision (flag, rating, label,
    /// descriptive), which keeps the recipe. An undone edit is not on that way.
    func isAsImported(_ variant: VariantID) -> Bool {
        guard var revision = variants[variant].flatMap({ revisions[$0.head] }) else { return false }
        for _ in 0..<64 {
            if revision.parent == nil || importStates[variant] == revision.id { return true }
            guard revision.action == "metadata" || revision.action == "descriptive", let parent = revision.parent.flatMap({ revisions[$0] }) else { return false }
            revision = parent
        }
        return false
    }

    func items(of batch: BatchID) -> [BatchItemRecord] { withLock { batchItemRecords[batch] ?? [] } }
    func header(of batch: BatchID) -> BatchHeader? { withLock { batches[batch]?.header } }
    func recordedItems(_ command: CommandID) -> [BatchItemOutcome] { withLock { batchCommands[command]?.ack.result.items ?? [] } }
    var allRecordedItems: [BatchItemOutcome] { withLock { batchCommands.values.sorted { $0.ack.sequence < $1.ack.sequence }.flatMap(\.ack.result.items) } }
}

/// A test ``RecipeCodec`` for S20a: like ``FakeRecipeCodec``, and a recipe with an operation other
/// than `exposure` is `unsupportedOperation` at read (a newer build's recipe), as the strict
/// decoder reports it.
struct S20aCodec: RecipeCodec {
    func decode(_ bytes: Data, ownerAssetID: AssetID, context: RecipeDecodeContext) throws(PhotoError) -> DevelopRecipe {
        if let object = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any], let operations = object["operations"] as? [[String: Any]],
           operations.contains(where: { $0["id"] as? String != "exposure" }) {
            throw PhotoError(context == .write ? .invalidInput : .unsupportedOperation, safeDiagnostic: "recipe needs a newer build")
        }
        return try FakeRecipeCodec().decode(bytes, ownerAssetID: ownerAssetID, context: context)
    }

    static func hundredths(_ bytes: Data) -> Int? {
        guard let object = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { return nil }
        guard let operations = object["operations"] as? [[String: Any]], let first = operations.first,
              let params = first["params"] as? [String: Any], let ev = params["ev"] as? Double
        else { return 0 }
        return Int((ev * 100).rounded())
    }

    static func isPinned(_ bytes: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let provider = object["providerConfig"] as? [String: Any], provider["decoderSelection"] as? String == "pinned"
        else { return nil }
        return provider["decoderVersion"] as? String
    }

    /// A recipe with an operation this build does not have (as a newer build would write it).
    static func newerRecipe(asset: AssetID) -> Data {
        let text = #"{"acceptedArtifacts":[],"graphVersion":1,"maskRoots":[],"operations":[{"id":"toneCurve","params":{"points":[0,1]},"version":1}],"#
            + #""profileDependencies":[],"providerConfig":{"decoderSelection":"providerDefault","kind":"cameraRaw"},"schemaVersion":1,"sourceAssetID":""#
            + asset.description + #""}"#
        return Data(text.utf8)
    }
}

/// A scripted ``DecoderPinResolving``: every photo resolves to `version`, except those listed.
final class FakePinResolver: DecoderPinResolving, @unchecked Sendable {
    private let lock = NSLock()
    private var unresolved: Set<VariantID>
    private var asked: [VariantID] = []
    private var hooks: [VariantID: @Sendable () -> Void] = [:]
    let version: String

    init(version: String = "9", unresolved: Set<VariantID> = []) {
        self.version = version
        self.unresolved = unresolved
    }

    /// Runs once, when the pin of `variant` is first asked for (a chunk is being computed).
    func onFirstRequest(for variant: VariantID, _ action: @escaping @Sendable () -> Void) {
        lock.withLock { hooks[variant] = action }
    }

    func decoderPin(for variantID: VariantID) async -> DecoderPin? {
        let (hook, pin) = lock.withLock { () -> ((@Sendable () -> Void)?, DecoderPin?) in
            asked.append(variantID)
            let hook = hooks.removeValue(forKey: variantID)
            return (hook, unresolved.contains(variantID) ? nil : DecoderPin(providerID: "apple.cirawfilter", decoderVersion: version))
        }
        hook?()
        return pin
    }

    var requests: [VariantID] { lock.withLock { asked } }
}

/// A scripted Auto provider: each photo gets its own value (from `values`, else derived from its
/// ID), so a copy of one photo's values would be detected. `unavailable` photos return nil;
/// `beforeReturn` runs after the analysis (to change a photo between its analysis and commit).
final class FakeAutoProvider: AutoToneProviding, @unchecked Sendable {
    let identifier = "fake-auto/1"
    let items: Set<SettingsItemID> = [.exposure]
    private let lock = NSLock()
    private var analyzed: [VariantID] = []
    var values: [VariantID: Int] = [:]
    var unavailable: Set<VariantID> = []
    var failing: Set<VariantID> = []
    var beforeReturn: (@Sendable (VariantID) async -> Void)?
    var delay: Duration = .zero

    static func derived(_ variant: VariantID) -> Int {
        (Int(variant.networkOrderBytes[15]) % 41 - 20) * 5
    }

    func autoTone(for variantID: VariantID, recipe: DevelopRecipe, isCancelled: @escaping @Sendable () -> Bool) async throws -> DevelopRecipe? {
        lock.withLock { analyzed.append(variantID) }
        if delay > .zero { try? await Task.sleep(for: delay) }
        if failing.contains(variantID) { throw PhotoError(.unsupportedFormat, safeDiagnostic: "analysis failed") }
        if unavailable.contains(variantID) { return nil }
        await beforeReturn?(variantID)
        return recipe.with(exposure: .clamping(hundredths: values[variantID] ?? Self.derived(variantID)))
    }

    var requests: [VariantID] { lock.withLock { analyzed } }
}
