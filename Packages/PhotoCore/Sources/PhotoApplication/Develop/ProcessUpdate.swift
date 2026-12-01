import Foundation
import Observation
import PhotoContracts
import PhotoDomain

/// The app's ``ProcessInputsResolving``: a photo's original as the catalog last verified it (same size and modification
/// time as at import), read through the metadata reader the import uses (ADR-101: make, model and the in-file lens facts
/// from the file's own bytes). Light reads on a file worker; never the heavy lane.
public actor SourceProcessInputsResolver: ProcessInputsResolving {
    private let sessions: CatalogSessionController
    private let resolver: SourceRootResolver
    private let fileAccess: any ImportFileAccess
    private let metadataReader: any SourceMetadataReader
    private let files = BlockingWorker(label: "app.truongroom.process.files", jobClass: .fileDevelop)

    public init(sessions: CatalogSessionController, resolver: SourceRootResolver, fileAccess: any ImportFileAccess, metadataReader: any SourceMetadataReader) {
        self.sessions = sessions
        self.resolver = resolver
        self.fileAccess = fileAccess
        self.metadataReader = metadataReader
    }

    public func processInputs(for variantID: VariantID, steps: [ProcessUpdateStep]) async -> ProcessUpdateInputs? {
        guard !steps.isEmpty else { return ProcessUpdateInputs() }
        guard let query = await sessions.currentStore?.developQuery, let record = try? await query.developSource(for: variantID),
              record.availability == .available,
              let url = try? await resolver.fileURL(rootID: record.rootID, relativePath: record.relativePath)
        else { return nil }
        let fileAccess = self.fileAccess
        let reader = metadataReader
        guard let facts = try? await files.run({ try fileAccess.readFacts(of: url, hashContent: false, isCancelled: { false }) }),
              facts.byteLength == record.verifiedSize,
              record.verifiedModificationNanoseconds == nil || facts.modificationNanoseconds == record.verifiedModificationNanoseconds,
              case .photo(let metadata)? = try? await files.run({ reader.readMetadata(at: url) })
        else { return nil }
        var inputs = ProcessUpdateInputs()
        if steps.contains(.embeddedLensPolicy) {
            inputs.embeddedLens = EmbeddedLensPolicy.Input(make: metadata.make, model: metadata.model, facts: metadata.embeddedLens ?? EmbeddedLensFacts())
        }
        return inputs
    }
}

/// Photo ▸ Develop Settings ▸ **Update to Current Process** (ADR-100.1; ADR-101): one undoable Library batch over the
/// frozen scope (Develop: the active photo; Library: the selection), each photo brought to the current process by
/// ``CurrentProcess`` with its own facts, "Update to Current Process" in its history (Lightroom's name). Built like
/// Auto Tone (each photo): one item per photo in the frozen order, each its own chunk of one `develop.updateProcess`
/// batch; outcomes applied / unchanged (already current) / skipped (unreadable recipe, original unavailable, decoder
/// not resolvable) / conflict; cancel stops before the next photo; kill-safe. Only the provider configuration and the
/// steps' own fields change; every operation value is kept. ADR-100's graph v4 adds its step to ``CurrentProcess``;
/// this job, the menu item and the history label stay as they are.
@MainActor
@Observable
public final class ProcessUpdateBatchJob {
    public enum Event: Sendable {
        case started(batchID: BatchID, targets: [VariantID])
        case item(batchID: BatchID, index: Int, variantID: VariantID, status: String, reason: String?, recipeHash: SHA256Digest?, steps: [String])
        case finished(batchID: BatchID, total: Int, committed: Int, cancelled: Bool, stopped: Bool)
    }

    public private(set) var progress: DevelopBatchProgress?

    @ObservationIgnored public var onEvent: ((Event) -> Void)?
    @ObservationIgnored private let edits: DurableEditController
    @ObservationIgnored private let codec: any RecipeCodec
    @ObservationIgnored private let digester: any ContentDigester
    @ObservationIgnored private let inputs: any ProcessInputsResolving
    @ObservationIgnored private var token: CancellationToken?
    @ObservationIgnored private var closing = false
    @ObservationIgnored private var task: Task<Void, Never>?

    public init(edits: DurableEditController, codec: any RecipeCodec, digester: any ContentDigester, inputs: any ProcessInputsResolving) {
        self.edits = edits
        self.codec = codec
        self.digester = digester
        self.inputs = inputs
    }

    public var isRunning: Bool { progress != nil }

    /// Why it cannot start now, or nil.
    public var unavailableReason: String? {
        if progress != nil { return "\(CurrentProcess.historyLabel) is still running" }
        if edits.streamedBatch != nil { return "Another batch is still running" }
        return edits.developBlockedReason
    }

    /// Starts the update on the frozen targets; nil when it cannot start (``unavailableReason``).
    @discardableResult
    public func start(targets frozen: [VariantID], scope: BatchScope) -> BatchID? {
        let targets = MetadataCommandPlanner.distinct(frozen)
        guard unavailableReason == nil, !targets.isEmpty, targets.count <= BatchLimits.maximumTargets else { return nil }
        let descriptor: DevelopBatchDescriptor
        do {
            descriptor = try DevelopBatchDescriptor(
                kind: .updateProcess, items: [CurrentProcess.settingsItem],
                source: DevelopBatchValue.Source(kind: DevelopBatchValue.Source.processKind, provider: CurrentProcess.identifier), scope: scope,
                targetCount: targets.count, chunkCount: targets.count, allItems: false
            )
        } catch {
            return nil
        }
        let token = CancellationToken()
        self.token = token
        closing = false
        progress = DevelopBatchProgress(commandID: CommandID(), batchID: descriptor.batchID, kind: .updateProcess, phase: .running, total: targets.count)
        edits.setStreamedBatch(descriptor.batchID)
        edits.publishDevelopReport(nil)
        onEvent?(.started(batchID: descriptor.batchID, targets: targets))
        task = Task { [weak self] in await self?.run(descriptor, targets: targets, token: token) }
        return descriptor.batchID
    }

    public func cancel() {
        guard token != nil, progress != nil else { return }
        token?.cancel()
        progress?.phase = .cancelling
    }

    /// The catalog closes or the app quits: no further photo is started; saved items stay.
    public func stopForClose() async {
        guard progress != nil else { return }
        closing = true
        token?.cancel()
        await task?.value
    }

    private func run(_ descriptor: DevelopBatchDescriptor, targets: [VariantID], token: CancellationToken) async {
        var committed: [BatchItemOutcome] = []
        var stopped = false
        for (index, variant) in targets.enumerated() {
            if token.isCancelled { break }
            guard let head = await edits.settledDevelopHead(for: variant) else {
                stopped = true
                break
            }
            let (item, steps) = await plan(head)
            if token.isCancelled { break }
            let outcomes = await edits.commitDevelopItems(
                descriptor, items: [(itemIndex: index, variantID: variant)], firstChunkIndex: index,
                planner: PrecomputedChunkPlanner(items: [variant: item]), announcing: index == 0 ? targets : nil, final: index == targets.count - 1
            )
            guard let outcomes else {
                stopped = true
                break
            }
            committed += outcomes
            progress?.add(outcomes)
            for outcome in outcomes {
                onEvent?(.item(batchID: descriptor.batchID, index: outcome.itemIndex, variantID: outcome.variantID, status: outcome.status.rawValue,
                               reason: outcome.reason, recipeHash: outcome.recipeHash, steps: steps.map(\.rawValue)))
            }
        }
        let cancelled = token.isCancelled
        let finished = DevelopBatchReport(batchID: descriptor.batchID, kind: .updateProcess, label: descriptor.label, total: targets.count,
                                          items: committed, cancelled: cancelled, stopped: stopped && !cancelled)
        progress = nil
        self.token = nil
        task = nil
        edits.setStreamedBatch(nil)
        if !closing { edits.publishDevelopReport(finished) }
        onEvent?(.finished(batchID: descriptor.batchID, total: targets.count, committed: committed.count, cancelled: cancelled, stopped: stopped))
    }

    /// One photo's outcome, computed before its commit (and the steps it had pending).
    func plan(_ head: DevelopHead) async -> (PrecomputedChunkPlanner.Item, [ProcessUpdateStep]) {
        func skip(_ reason: SettingsSkipReason) -> PrecomputedChunkPlanner.Item {
            PrecomputedChunkPlanner.Item(basedOn: head.head, outcome: .skip(reason: reason.rawValue))
        }
        let recipe: DevelopRecipe
        do {
            recipe = try codec.decode(head.recipe, ownerAssetID: head.assetID, context: .read)
        } catch {
            return (skip(SettingsChunkPlanner.needsNewerBuild(error) ? .destinationNeedsNewerBuild : .destinationUnreadable), [])
        }
        let steps = CurrentProcess.pendingSteps(recipe)
        guard !steps.isEmpty else { return (PrecomputedChunkPlanner.Item(basedOn: head.head, outcome: .unchanged), steps) }
        // Only the steps that need the original's facts read it (ADR-103's grain step needs none, so a photo whose
        // original is offline still gets it).
        let factSteps = steps.filter(\.needsSourceFacts)
        let resolved = factSteps.isEmpty ? ProcessUpdateInputs() : await inputs.processInputs(for: head.variantID, steps: factSteps)
        guard let photoInputs = resolved else {
            return (skip(.processInputsUnavailable), steps)
        }
        switch CurrentProcess.update(recipe, inputs: photoInputs) {
        case .current:
            return (PrecomputedChunkPlanner.Item(basedOn: head.head, outcome: .unchanged), steps)
        case .missingInput:
            return (skip(.processInputsUnavailable), steps)
        case .updated(let updated):
            // Pinned (an edit revision pins its decoder), gated and hashed like every develop batch item.
            let plan = await SettingsChunkPlanner.finish(itemIndex: 0, recipe: updated, head: head, notes: [], codec: codec, digester: digester,
                                                         pins: edits.pinResolver)
            return (PrecomputedChunkPlanner.Item(basedOn: head.head, outcome: plan.outcome, notes: plan.notes), steps)
        }
    }
}
