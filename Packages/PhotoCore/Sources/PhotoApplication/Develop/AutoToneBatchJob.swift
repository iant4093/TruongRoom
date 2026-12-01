import Foundation
import Observation
import PhotoContracts
import PhotoDomain

/// "Auto Tone (each photo)" over a frozen selection (S20 brief section 2.5; C-17; ADR-051
/// item 1): Auto is **recomputed for every photo from an analysis of that photo**, never a copy
/// of one photo's values (document 15 WF-07; document 29).
///
/// - **Provider.** The Auto algorithm belongs to the Basic tone operator (S09). The job is
///   written against ``AutoToneProviding``; while no provider is registered the command is
///   unavailable and ``unavailableReason`` says why (no working-looking control). Batch B1-F: S09
///   is in the build and its single-photo Auto Tone (⌘U) works, but no per-photo batch provider
///   is registered yet, and the reason says exactly that.
/// - **One batch, one item per chunk.** Items are processed in the frozen order. For each photo:
///   its current head is read once every earlier command that touches it is saved; the provider
///   analyzes it (its heavy work runs under the provider's own heavy-lane descriptor); the result
///   is merged through the settings registry, so **only the rows Auto owns can change**; the item
///   is then committed as chunk `i` of one `develop.autoTone` batch (its own transaction and
///   command). Chunk 0 creates the batch row and the Library undo entry.
/// - **Outcomes.** applied / unchanged / skipped (unreadable or newer recipe, original
///   unavailable, decoder not resolvable) / conflict (the photo changed between its analysis and
///   its commit: kept, never overwritten). A failure on one photo never touches another.
/// - **Exact progress.** `total = done + remaining`, `done = applied + unchanged + skipped +
///   conflicts`, counted from the committed items only; reported to the scheduler's job list.
/// - **Cancel.** Stops before the next photo; an analysis in flight is discarded. Committed
///   items stay and are undone as one batch ("applied to N of M").
/// - **Kill-safe.** Every item is one transaction; after a crash the batch holds a prefix of its
///   targets and is on the Library undo list. The job itself is not resumed (it has no persisted
///   job row: no migration in S20a); the next open of the catalog says so from the batch row and
///   its items ("applied to N of M; interrupted by a catalog close, quit or crash; not resumed").
/// - Other edits interleave between items: the job never holds the commit queue.
@MainActor
@Observable
public final class AutoToneBatchJob {
    public static let noProviderReason = "Auto Tone for each selected photo is not in this build yet; Auto Tone (⌘U) works on the photo open in Develop"

    /// Ledger events for UI-test evidence.
    public enum Event: Sendable {
        case started(batchID: BatchID, targets: [VariantID], provider: String)
        case item(batchID: BatchID, index: Int, variantID: VariantID, status: String, reason: String?, recipeHash: SHA256Digest?,
                  analysisMilliseconds: Double)
        case finished(batchID: BatchID, total: Int, committed: Int, cancelled: Bool, stopped: Bool, milliseconds: Double)
    }

    /// The running job's progress (the footer shows it), or nil.
    public private(set) var progress: DevelopBatchProgress?
    /// True once an Auto provider is registered (the menu item is enabled only then).
    public private(set) var hasProvider = false

    @ObservationIgnored public var onEvent: ((Event) -> Void)?
    @ObservationIgnored private var provider: (any AutoToneProviding)?
    @ObservationIgnored private let edits: DurableEditController
    @ObservationIgnored private let codec: any RecipeCodec
    @ObservationIgnored private let digester: any ContentDigester
    @ObservationIgnored private let scheduler: WorkScheduler?
    @ObservationIgnored private var token: CancellationToken?
    /// The catalog is closing or the app quits: the job stops without a report (the next open of
    /// the catalog says how far it got).
    @ObservationIgnored private var closing = false
    @ObservationIgnored private var task: Task<Void, Never>?

    public init(edits: DurableEditController, codec: any RecipeCodec, digester: any ContentDigester, scheduler: WorkScheduler? = nil) {
        self.edits = edits
        self.codec = codec
        self.digester = digester
        self.scheduler = scheduler
    }

    /// Registers the Auto provider (the composition root does it when the Basic tone operator
    /// exists in the build).
    public func register(_ provider: any AutoToneProviding) {
        self.provider = provider
        hasProvider = true
    }

    public var isRunning: Bool { progress != nil }

    /// Why Auto Tone (each photo) cannot start now, or nil.
    public var unavailableReason: String? {
        if provider == nil { return Self.noProviderReason }
        if progress != nil { return "Auto Tone is still running" }
        if edits.streamedBatch != nil { return "Another batch is still running" }
        return edits.developBlockedReason
    }

    /// Starts Auto Tone on each of the frozen targets. Nil when it cannot start (the reason is
    /// ``unavailableReason``).
    @discardableResult
    public func start(targets frozen: [VariantID], scope: BatchScope) -> BatchID? {
        let targets = MetadataCommandPlanner.distinct(frozen)
        guard unavailableReason == nil, let provider, !targets.isEmpty, targets.count <= BatchLimits.maximumTargets else { return nil }
        let descriptor: DevelopBatchDescriptor
        do {
            descriptor = try DevelopBatchDescriptor(
                kind: .autoTone, items: provider.items,
                source: DevelopBatchValue.Source(kind: DevelopBatchValue.Source.autoKind, provider: provider.identifier), scope: scope,
                targetCount: targets.count, chunkCount: targets.count, allItems: false
            )
        } catch {
            return nil
        }
        let token = CancellationToken()
        self.token = token
        closing = false
        progress = DevelopBatchProgress(commandID: CommandID(), batchID: descriptor.batchID, kind: .autoTone, phase: .running, total: targets.count)
        edits.setStreamedBatch(descriptor.batchID)
        edits.publishDevelopReport(nil)
        onEvent?(.started(batchID: descriptor.batchID, targets: targets, provider: provider.identifier))
        task = Task { [weak self] in
            await self?.run(descriptor, targets: targets, provider: provider, token: token)
        }
        return descriptor.batchID
    }

    /// Cancel: no further photo is started; items already saved stay.
    public func cancel() {
        guard let token, progress != nil else { return }
        token.cancel()
        progress?.phase = .cancelling
        if let batchID = progress?.batchID { scheduler?.noteCancelRequested(kind: "autoTone", job: JobID(uuid: batchID.uuid)) }
    }

    /// The catalog is closing or the app quits: no further photo is started. Photos already saved
    /// stay; no report is shown now (the batch reads "applied to N of M").
    public func requestStopForClose() {
        guard progress != nil else { return }
        closing = true
        token?.cancel()
    }

    /// As ``requestStopForClose()``, then waits for the item in flight (its commit either
    /// completes or is dropped with the other pending commands).
    public func stopForClose() async {
        requestStopForClose()
        await task?.value
    }

    private func run(_ descriptor: DevelopBatchDescriptor, targets: [VariantID], provider: any AutoToneProviding, token: CancellationToken) async {
        let started = SchedulerClock.now()
        var committed: [BatchItemOutcome] = []
        var stopped = false
        report(descriptor, state: "running")
        for (index, variant) in targets.enumerated() {
            if token.isCancelled { break }
            // This photo's current head, once everything submitted before is saved.
            guard let head = await edits.settledDevelopHead(for: variant) else {
                stopped = true
                break
            }
            let analysisStarted = SchedulerClock.now()
            let item = await analyze(head, provider: provider, token: token)
            let analysisMilliseconds = (SchedulerClock.now() - analysisStarted) * 1000
            // A cancel during the analysis discards its result: nothing of this photo is committed.
            if token.isCancelled { break }
            let outcomes = await edits.commitDevelopItems(
                descriptor, items: [(itemIndex: index, variantID: variant)], firstChunkIndex: index,
                planner: PrecomputedChunkPlanner(items: [variant: item]), announcing: index == 0 ? targets : nil,
                final: index == targets.count - 1
            )
            guard let outcomes else {
                // Refused, failed and discarded, or dropped: the job stops and says so.
                stopped = true
                break
            }
            committed += outcomes
            progress?.add(outcomes)
            for outcome in outcomes {
                onEvent?(.item(batchID: descriptor.batchID, index: outcome.itemIndex, variantID: outcome.variantID, status: outcome.status.rawValue,
                               reason: outcome.reason, recipeHash: outcome.recipeHash, analysisMilliseconds: analysisMilliseconds))
            }
            report(descriptor, state: "running")
        }
        let cancelled = token.isCancelled
        let finished = DevelopBatchReport(batchID: descriptor.batchID, kind: .autoTone, label: descriptor.label, total: targets.count,
                                          items: committed, cancelled: cancelled, stopped: stopped && !cancelled)
        report(descriptor, state: cancelled || stopped ? "cancelled" : "completed")
        if cancelled {
            scheduler?.noteCancelAcked(kind: "autoTone", job: JobID(uuid: descriptor.batchID.uuid), milliseconds: 0)
        }
        progress = nil
        self.token = nil
        task = nil
        edits.setStreamedBatch(nil)
        if !closing { edits.publishDevelopReport(finished) }
        onEvent?(.finished(batchID: descriptor.batchID, total: targets.count, committed: committed.count, cancelled: cancelled, stopped: stopped,
                           milliseconds: (SchedulerClock.now() - started) * 1000))
    }

    /// One photo's outcome, computed before its commit: the provider's result merged through the
    /// registry (only Auto's rows change), pinned, gated and hashed like any pasted recipe.
    private func analyze(_ head: DevelopHead, provider: any AutoToneProviding, token: CancellationToken) async -> PrecomputedChunkPlanner.Item {
        func skip(_ reason: SettingsSkipReason) -> PrecomputedChunkPlanner.Item {
            PrecomputedChunkPlanner.Item(basedOn: head.head, outcome: .skip(reason: reason.rawValue))
        }
        let recipe: DevelopRecipe
        do {
            recipe = try codec.decode(head.recipe, ownerAssetID: head.assetID, context: .read)
        } catch {
            return skip(SettingsChunkPlanner.needsNewerBuild(error) ? .destinationNeedsNewerBuild : .destinationUnreadable)
        }
        let analyzed: DevelopRecipe?
        do {
            analyzed = try await provider.autoTone(for: head.variantID, recipe: recipe, isCancelled: { token.isCancelled })
        } catch {
            return skip(.autoUnavailable)
        }
        guard let analyzed else { return skip(.autoUnavailable) }
        switch SettingsMerge.merge(destination: recipe, source: analyzed, items: provider.items, registry: edits.settingsRegistry) {
        case .skipped(let reason):
            return skip(reason)
        case .unchanged(let notes):
            return PrecomputedChunkPlanner.Item(basedOn: head.head, outcome: .unchanged, notes: notes.map(\.description))
        case .merged(let merged, let notes):
            let plan = await SettingsChunkPlanner.finish(itemIndex: 0, recipe: merged, head: head, notes: notes, codec: codec, digester: digester,
                                                         pins: edits.pinResolver)
            return PrecomputedChunkPlanner.Item(basedOn: head.head, outcome: plan.outcome, notes: plan.notes)
        }
    }

    /// The job in the scheduler's job list (`app-metrics.jsonl` `jobs[]`): exact reconciliation.
    private func report(_ descriptor: DevelopBatchDescriptor, state: String) {
        guard let scheduler, let progress else { return }
        let ended = state != "running"
        scheduler.reportJob(JobProgressSnapshot(
            id8: descriptor.batchID.description, kind: "autoTone", state: state, total: progress.total,
            pending: ended ? 0 : max(0, progress.remaining - 1), running: ended ? 0 : min(1, progress.remaining),
            succeeded: progress.applied + progress.unchanged, failed: 0, cancelled: ended ? progress.remaining : 0,
            skipped: progress.skipped + progress.conflicts
        ))
    }
}
