import Foundation
import os
import PhotoContracts
import PhotoDomain

/// What preview building publishes to the UI (and, under the UI-test guard, the ledger).
public enum PreviewBuildEvent: Sendable {
    /// The Library footer line (ADR-044 item 2).
    case progress(PreviewBuildProgress)
    /// These variants' rendered previews now exist (the grid re-requests their thumbnails, ≤ 4 Hz).
    case built(Set<VariantID>)
    /// One scope member's outcome (evidence: sizes per preview size, A-PB-4; stage timings).
    case item(jobID: JobID, variantID: VariantID, outcome: PreviewItemOutcome, bytes: [Int], milliseconds: Double)
    /// The cache is full: building stopped and says so (ADR-044 item 1).
    case cacheFull(jobID: JobID, cacheBytes: Int64, quotaBytes: Int64)
    /// Cancel acknowledged (the command committed) after `milliseconds`.
    case cancelAcknowledged(jobID: JobID, milliseconds: Double)
}

/// Builds rendered previews in the background (S07 brief section 3; ADR-039 item 4, ADR-044):
///
/// - **Trigger**: each committed import chunk ensures the import's `previewBuild` job (one per
///   import; its scope is the import's `imported` items, walked by keyset in windows of ≤ 32).
///   "Build Previews" for a selection freezes its scope at creation.
/// - **Item**: the head recipe's previews at 1024 px and 256 px only (ADR-044 item 1; 2560 px is
///   made when a photo is opened), keyed by source hash + head recipe hash + OS RAW identity +
///   provider/graph versions, never a revision ID (docs/17:54). An item whose previews exist is
///   skipped (idempotent: asking again for the same head builds nothing). Identical files imported
///   as separate photos (APFS clones included) do NOT share previews: the head recipe names its
///   asset, so each asset has its own recipe hash, its own keys and its own files. Unsupported
///   (Tier C), offline, missing or changed originals are skipped with an outcome, never retried in
///   a loop (docs/17:47).
/// - **Stages**: decode (heavy lane, `bulk.previewBuild`), graph + encode + an awaited write (the
///   cache writer). The scheduler holds the job while the user edits and for 1 s after, during
///   exports, at memory warning; the hold is checked before the decode and between the stages.
/// - **Quota**: when the next write would need the eviction of a leased preview or one this job
///   created, the job stops (`failed`, `previewCacheFull`): "Preview cache full (N of M)".
/// - **Persistence**: intent only (no per-item rows). A crash or quit resumes the walk at the next
///   open, skipping previews that exist (no duplicates, no lost intent). Cancel is terminal.
/// - **Pause ≠ cancel**: the user's Pause is persisted; the job keeps its state and resumes on Resume.
public actor PreviewBuildCoordinator {
    public struct Services: Sendable {
        public let renderer: any PreviewBuildRenderService
        public let fileAccess: any ImportFileAccess
        public let digester: any ContentDigester
        public let scheduler: WorkScheduler?
        /// False: no job is ever created (UI-test launches of earlier slices, unless they opt in).
        public let enabled: Bool

        public init(renderer: any PreviewBuildRenderService, fileAccess: any ImportFileAccess, digester: any ContentDigester,
                    scheduler: WorkScheduler?, enabled: Bool) {
            self.renderer = renderer
            self.fileAccess = fileAccess
            self.digester = digester
            self.scheduler = scheduler
            self.enabled = enabled
        }
    }

    /// Retries of an item whose decode found no memory before it is skipped.
    static let memoryRetries = 3
    static let memoryRetryDelay: Duration = .seconds(2)
    /// Back-off after a failed store read or transition before the queue loop tries the job again.
    static let storeRetryDelay: Duration = .seconds(1)
    /// Progress events at most this often (plus every phase change).
    static let progressInterval: Double = 0.25

    struct Running {
        let jobID: JobID
        let generation: Int64
        let token: CancellationToken
        var stopReason: StopReason?
    }

    enum StopReason: Sendable { case cancel, pause, close }

    private let sessions: CatalogSessionController
    private let resolver: SourceRootResolver
    private let services: Services
    /// Light stat checks of originals before a decode (never the heavy lane).
    private let files = BlockingWorker(label: "app.truongroom.previews.files", jobClass: .fileDevelop)
    private let signposter = SchedulerSignposts.previews
    private var continuations: [UUID: AsyncStream<PreviewBuildEvent>.Continuation] = [:]
    private var runner: Task<Void, Never>?
    private var kickRequested = false
    private var current: Running?
    private var closing = false
    private var progress = PreviewBuildProgress.idle
    private var lastProgressAt: Double = 0
    /// A committed import chunk arrived while the walk was at the end of an open scope.
    private var scopeGrew = false
    /// A committed import chunk arrived: the running job's total is counted again (the footer's
    /// "N/M" follows the import instead of staying at the first chunk's size; found in real use).
    private var totalStale = false

    public init(sessions: CatalogSessionController, resolver: SourceRootResolver, services: Services) {
        self.sessions = sessions
        self.resolver = resolver
        self.services = services
    }

    public var isEnabled: Bool { services.enabled }

    // MARK: Events

    public func events() -> AsyncStream<PreviewBuildEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: PreviewBuildEvent.self, bufferingPolicy: .bufferingNewest(256))
        let id = UUID()
        continuations[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeContinuation(id) }
        }
        continuation.yield(.progress(progress))
        return stream
    }

    private func removeContinuation(_ id: UUID) {
        continuations[id] = nil
    }

    private func publish(_ event: PreviewBuildEvent) {
        for continuation in continuations.values { continuation.yield(event) }
    }

    private func setProgress(_ value: PreviewBuildProgress, force: Bool = false) {
        let now = SchedulerClock.now()
        let phaseChanged = value.phase != progress.phase || value.jobID != progress.jobID
        progress = value
        guard force || phaseChanged || now - lastProgressAt >= Self.progressInterval else { return }
        lastProgressAt = now
        publish(.progress(value))
        if let jobID = value.jobID, let scheduler = services.scheduler {
            // docs/17:35: total = pending + running + succeeded + failed + cancelled + skipped (the
            // running item is taken out of pending, never counted twice).
            let running = value.phase == .building && value.done < value.total ? 1 : 0
            scheduler.reportJob(JobProgressSnapshot(
                id8: jobID.description, kind: "previewBuild", state: value.phase.rawValue, total: value.total,
                pending: max(0, value.total - value.done - running), running: running, succeeded: value.done - value.skipped,
                failed: 0, cancelled: 0, skipped: value.skipped
            ))
        }
    }

    public var currentProgress: PreviewBuildProgress { progress }

    // MARK: Store access

    private func store() async -> (any PreviewBuildStore)? {
        guard await sessions.currentSummary?.mode.isWritable == true else { return nil }
        return await sessions.currentStore?.previewBuildStore
    }

    private func intentBytes(_ intent: PreviewBuildIntent) throws -> (Data, SHA256Digest) {
        let bytes = try CanonicalJSON.encode(intent)
        return (bytes, services.digester.sha256(of: bytes))
    }

    // MARK: Triggers and commands

    /// A committed import chunk (or the import's end): ensures the import's preview job and wakes
    /// the runner. A completed job is queued again when new scope arrived; a cancelled one stays.
    public func importCommitted(_ importJob: JobID) async {
        guard services.enabled, !closing, let store = await store() else { return }
        scopeGrew = true
        totalStale = true
        do {
            if let existing = try await store.previewBuildJob(forImport: importJob) {
                if existing.state == .completed { _ = try await store.reopenPreviewBuildJob(existing.jobID) }
            } else {
                let jobID = JobID()
                let intent = PreviewBuildIntent(
                    jobID: jobID, scope: .importJob, importJobID: importJob, manifestHash: nil,
                    createdUnixMilliseconds: Int64(Date().timeIntervalSince1970 * 1000)
                )
                let (bytes, hash) = try intentBytes(intent)
                _ = try await store.createPreviewBuildJob(PreviewBuildCreate(intent: intent, intentBytes: bytes, intentHash: hash, selection: []))
            }
        } catch {
            return
        }
        kick()
    }

    /// "Build Previews" for a selection (frozen at creation, docs/33:28).
    @discardableResult
    public func buildPreviews(for variants: [VariantID]) async throws -> JobID {
        guard let store = await store() else {
            throw PhotoError(.permissionDenied, detail: .readOnlyCatalog, safeDiagnostic: "previews are built only in a writable catalog")
        }
        var seen: Set<VariantID> = []
        let selection = variants.filter { seen.insert($0).inserted }
        var manifest = Data()
        for variant in selection { manifest.append(contentsOf: variant.networkOrderBytes) }
        let jobID = JobID()
        let intent = PreviewBuildIntent(
            jobID: jobID, scope: .selection, importJobID: nil, manifestHash: services.digester.sha256(of: manifest),
            createdUnixMilliseconds: Int64(Date().timeIntervalSince1970 * 1000)
        )
        let (bytes, hash) = try intentBytes(intent)
        let summary = try await store.createPreviewBuildJob(PreviewBuildCreate(intent: intent, intentBytes: bytes, intentHash: hash,
                                                                               selection: selection))
        kick()
        return summary.jobID
    }

    /// The footer's job: the running one, else the oldest unfinished one.
    private func footerJob(_ store: any PreviewBuildStore) async -> PreviewBuildJobSummary? {
        if let current, let summary = try? await store.previewBuildJob(current.jobID) { return summary }
        let jobs = (try? await store.previewBuildJobs(states: [.queued, .running, .interrupted, .failed], limit: 8)) ?? []
        return jobs.first
    }

    /// Pause (persisted). The running item's result is discarded at its next stage; the job keeps
    /// its state and its intent (pause ≠ cancel).
    public func pause() async throws {
        guard let store = await store(), let job = await footerJob(store) else { return }
        _ = try await store.setPreviewBuildPaused(PreviewBuildCommand(jobID: job.jobID), paused: true)
        if current?.jobID == job.jobID {
            current?.stopReason = .pause
            current?.token.cancel()
        }
        setProgress(PreviewBuildProgress(jobID: job.jobID, phase: .paused, done: progress.done, total: progress.total, built: progress.built,
                                         skipped: progress.skipped, waitReason: nil), force: true)
    }

    public func resume() async throws {
        guard let store = await store(), let job = await footerJob(store) else { return }
        _ = try await store.setPreviewBuildPaused(PreviewBuildCommand(jobID: job.jobID), paused: false)
        kick()
    }

    /// Terminal (< 250 ms acknowledgement: the command commits at once; the running item's native
    /// call finishes and its result is discarded).
    public func cancel() async throws {
        guard let store = await store(), let job = await footerJob(store) else { return }
        let started = SchedulerClock.now()
        services.scheduler?.noteCancelRequested(kind: "previewBuild", job: job.jobID)
        setProgress(PreviewBuildProgress(jobID: job.jobID, phase: .cancelling, done: progress.done, total: progress.total,
                                         built: progress.built, skipped: progress.skipped, waitReason: nil), force: true)
        if current?.jobID == job.jobID {
            current?.stopReason = .cancel
            current?.token.cancel()
        }
        _ = try await store.cancelPreviewBuildJob(PreviewBuildCommand(jobID: job.jobID))
        let milliseconds = (SchedulerClock.now() - started) * 1000
        services.scheduler?.noteCancelAcked(kind: "previewBuild", job: job.jobID, milliseconds: milliseconds)
        publish(.cancelAcknowledged(jobID: job.jobID, milliseconds: milliseconds))
        setProgress(PreviewBuildProgress(jobID: job.jobID, phase: .cancelled, done: progress.done, total: progress.total,
                                         built: progress.built, skipped: progress.skipped, waitReason: nil), force: true)
        kick()
    }

    /// After the user freed cache space: a stopped job runs again (its walk skips what exists).
    public func retry() async throws {
        guard let store = await store(), let job = await footerJob(store), job.state == .failed else { return }
        _ = try await store.retryPreviewBuildJob(PreviewBuildCommand(jobID: job.jobID))
        kick()
    }

    // MARK: Open and close

    /// After a writable open: unfinished jobs resume on their own (ADR-044; cache work), paused
    /// ones show as paused, a stopped one shows "Preview cache full".
    public func reconcileAfterOpen() async {
        closing = false
        current = nil
        guard services.enabled, let store = await store() else {
            setProgress(.idle, force: true)
            return
        }
        if let job = await footerJob(store) {
            let total = (try? await store.previewScopeCount(job: job.jobID)) ?? 0
            let phase: PreviewBuildProgress.Phase = job.state == .failed ? .cacheFull : (job.userPaused ? .paused : .waiting)
            setProgress(PreviewBuildProgress(jobID: job.jobID, phase: phase, done: 0, total: total, built: 0, skipped: 0, waitReason: nil),
                        force: true)
        } else {
            setProgress(.idle, force: true)
        }
        kick()
    }

    /// Quit or catalog close: the running item stops at its next stage (its result is discarded)
    /// and unfinished jobs are left `interrupted`; they resume at the next open.
    public func stopForClose() async {
        closing = true
        if current != nil {
            current?.stopReason = .close
            current?.token.cancel()
        }
        runner?.cancel()
        await runner?.value
        if let store = await store() { _ = try? await store.interruptPreviewBuildJobs() }
        setProgress(.idle, force: true)
    }

    // MARK: Runner

    private func kick() {
        kickRequested = true
        guard services.enabled, runner == nil, !closing else { return }
        runner = Task { await self.runQueue() }
    }

    private func runQueue() async {
        while !closing, !Task.isCancelled {
            kickRequested = false
            guard let store = await store() else { break }
            let jobs = (try? await store.previewBuildJobs(states: [.queued, .running, .interrupted], limit: 64)) ?? []
            guard let job = jobs.first(where: { !$0.userPaused }) else {
                if kickRequested { continue }
                if let paused = jobs.first(where: \.userPaused) {
                    let total = (try? await store.previewScopeCount(job: paused.jobID)) ?? 0
                    setProgress(PreviewBuildProgress(jobID: paused.jobID, phase: .paused, done: progress.jobID == paused.jobID ? progress.done : 0,
                                                     total: total, built: 0, skipped: 0, waitReason: nil), force: true)
                } else if progress.phase == .building || progress.phase == .waiting {
                    setProgress(.idle, force: true)
                }
                break
            }
            await run(job, store: store)
        }
        runner = nil
        if kickRequested, !closing { kick() }
    }

    private func run(_ job: PreviewBuildJobSummary, store: any PreviewBuildStore) async {
        let generation: Int64
        do {
            generation = try await store.beginPreviewBuildJob(job.jobID)
        } catch {
            // The queue loop picks the same job again: a persistent store error (disk full, I/O)
            // must not become a busy loop on the actor and the writer.
            try? await Task.sleep(for: Self.storeRetryDelay)
            return
        }
        let token = CancellationToken()
        current = Running(jobID: job.jobID, generation: generation, token: token)
        defer { current = nil }
        let interval = signposter.beginInterval("job")
        defer { signposter.endInterval("job", interval) }
        let catalogID = await sessions.currentSummary?.catalogID
        var counts = (done: 0, built: 0, skipped: 0)
        var total = (try? await store.previewScopeCount(job: job.jobID)) ?? 0
        var cursor: PreviewScopeEntry?
        setProgress(PreviewBuildProgress(jobID: job.jobID, phase: .building, done: 0, total: total, built: 0, skipped: 0, waitReason: nil),
                    force: true)

        walk: while !token.isCancelled {
            let window: [PreviewScopeEntry]
            do {
                window = try await store.previewScope(job: job.jobID, after: cursor, limit: PreviewBuildLimits.windowSize)
            } catch {
                try? await Task.sleep(for: Self.storeRetryDelay)
                break walk
            }
            if window.isEmpty {
                if (try? await store.previewScopeIsOpen(job: job.jobID)) == true {
                    // The import still runs: wait for its next committed chunk (or 1 s).
                    scopeGrew = false
                    for _ in 0..<10 where !scopeGrew && !token.isCancelled { try? await Task.sleep(for: .milliseconds(100)) }
                    total = (try? await store.previewScopeCount(job: job.jobID)) ?? total
                    continue walk
                }
                total = (try? await store.previewScopeCount(job: job.jobID)) ?? total
                if (try? await store.completePreviewBuildJob(job.jobID, generation: generation)) == true {
                    setProgress(PreviewBuildProgress(jobID: job.jobID, phase: .completed, done: counts.done, total: total, built: counts.built,
                                                     skipped: counts.skipped, waitReason: nil), force: true)
                }
                return
            }
            for entry in window {
                if token.isCancelled { break walk }
                if totalStale {
                    totalStale = false
                    total = (try? await store.previewScopeCount(job: job.jobID)) ?? total
                    setProgress(PreviewBuildProgress(jobID: job.jobID, phase: .building, done: counts.done, total: max(total, counts.done),
                                                     built: counts.built, skipped: counts.skipped, waitReason: nil), force: true)
                }
                let started = SchedulerClock.now()
                let result = await process(entry, job: job, catalogID: catalogID, token: token, counts: counts, total: total)
                cursor = entry
                publish(.item(jobID: job.jobID, variantID: entry.variantID, outcome: result.outcome, bytes: result.bytes,
                              milliseconds: (SchedulerClock.now() - started) * 1000))
                if let full = result.cacheFull {
                    _ = try? await store.stopPreviewBuildJob(job.jobID, generation: generation, code: PreviewBuildLimits.cacheFullCode)
                    publish(.cacheFull(jobID: job.jobID, cacheBytes: full.bytes, quotaBytes: full.quota))
                    signposter.emitEvent("quotaStop")
                    setProgress(PreviewBuildProgress(jobID: job.jobID, phase: .cacheFull, done: counts.done, total: total, built: counts.built,
                                                     skipped: counts.skipped, waitReason: nil), force: true)
                    return
                }
                switch result.outcome {
                case .built:
                    counts.done += 1
                    counts.built += 1
                    publish(.built([entry.variantID]))
                case .existed:
                    counts.done += 1
                case .unsupported, .unavailable, .blocked:
                    counts.done += 1
                    counts.skipped += 1
                case .discarded:
                    break walk
                }
                setProgress(PreviewBuildProgress(jobID: job.jobID, phase: .building, done: counts.done, total: max(total, counts.done),
                                                 built: counts.built, skipped: counts.skipped, waitReason: nil))
            }
        }
        // Stopped by cancel, pause or close: the commands already recorded the state.
        let phase: PreviewBuildProgress.Phase
        switch current?.stopReason {
        case .cancel: phase = .cancelled
        case .pause: phase = .paused
        case .close, nil: phase = .idle
        }
        setProgress(PreviewBuildProgress(jobID: phase == .idle ? nil : job.jobID, phase: phase, done: counts.done, total: total,
                                         built: counts.built, skipped: counts.skipped, waitReason: nil), force: true)
    }

    struct ItemResult {
        var outcome: PreviewItemOutcome
        var bytes: [Int] = []
        var cacheFull: (bytes: Int64, quota: Int64)?
    }

    /// Waits while background previews are held (gesture, 1 s idle, export, pressure), showing why.
    /// Returns false when the job was stopped meanwhile.
    private func waitForBulk(_ token: CancellationToken, job: JobID, counts: (done: Int, built: Int, skipped: Int), total: Int) async -> Bool {
        guard let scheduler = services.scheduler else { return !token.isCancelled }
        var waiting = false
        while !token.isCancelled {
            let holds = scheduler.bulkHoldReasons()
            if holds.isEmpty { break }
            if !waiting {
                waiting = true
                let reason = Self.waitText(holds)
                setProgress(PreviewBuildProgress(jobID: job, phase: .waiting, done: counts.done, total: total, built: counts.built,
                                                 skipped: counts.skipped, waitReason: reason), force: true)
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        if waiting, !token.isCancelled {
            setProgress(PreviewBuildProgress(jobID: job, phase: .building, done: counts.done, total: total, built: counts.built,
                                             skipped: counts.skipped, waitReason: nil), force: true)
        }
        return !token.isCancelled
    }

    /// A heavy-lane `cancelled` while this job's own token is not cancelled: the scheduler asked the
    /// bulk job to yield at its next safe point (critical pressure), so the stage is retried.
    static func yielded(_ error: PhotoError, _ token: CancellationToken) -> Bool {
        error.code == .cancelled && !token.isCancelled
    }

    static func waitText(_ holds: Set<WorkScheduler.HoldReason>) -> String {
        if holds.contains(.memory) { return "memory is low" }
        if holds.contains(.exportFirst) { return "export runs first" }
        if holds.contains(.gesture) || holds.contains(.navigation) || holds.contains(.fullResolution) { return "editing" }
        if holds.contains(.libraryScroll) { return "scrolling" }
        return "busy"
    }

    private func process(
        _ entry: PreviewScopeEntry, job: PreviewBuildJobSummary, catalogID: CatalogID?, token: CancellationToken,
        counts: (done: Int, built: Int, skipped: Int), total: Int
    ) async -> ItemResult {
        let interval = signposter.beginInterval("item")
        defer { signposter.endInterval("item", interval) }
        guard let query = await sessions.currentStore?.developQuery,
              let record = try? await query.developSource(for: entry.variantID)
        else { return ItemResult(outcome: .unavailable) }
        guard let recipe = record.recipe else { return ItemResult(outcome: .blocked) }
        guard let sourceHash = record.sourceHash, record.availability == .available else { return ItemResult(outcome: .unavailable) }
        let renderer = services.renderer
        let keys = job.intent.longEdges.map {
            renderer.previewKey(catalogID: catalogID, sourceHash: sourceHash, recipeHash: record.headRecipeHash, longEdge: $0,
                                providerConfig: recipe.providerConfig)
        }
        if keys.allSatisfy({ renderer.previewExists($0) }) { return ItemResult(outcome: .existed) }

        // The original as import verified it (never decode a changed or offline file).
        guard let url = try? await resolver.fileURL(rootID: record.rootID, relativePath: record.relativePath) else {
            return ItemResult(outcome: .unavailable)
        }
        let fileAccess = services.fileAccess
        guard let facts = try? await files.run({ try fileAccess.readFacts(of: url, hashContent: false, isCancelled: { token.isCancelled }) }),
              facts.byteLength == record.verifiedSize,
              record.verifiedModificationNanoseconds == nil || facts.modificationNanoseconds == record.verifiedModificationNanoseconds
        else { return ItemResult(outcome: .unavailable) }
        // S04b: the head recipe's decoder pin: a preview is built with the decoder Develop renders.
        let handle = RawSourceHandle(
            url: url, sourceHash: sourceHash, orientation: ExifOrientation(normalizing: record.orientation),
            declaredWidth: record.declaredWidth, declaredHeight: record.declaredHeight, cameraModel: record.model,
            decoderPin: DecoderPin(recipe.providerConfig),
            builtInLensCorrection: recipe.providerConfig.builtInLensCorrection?.enabled
        )
        let requestKey = "preview-" + String(sourceHash.hex.prefix(12))

        // Stage 1: inspection and decode (heavy lane, bulk class; held while the user edits).
        guard await waitForBulk(token, job: job.jobID, counts: counts, total: total) else { return ItemResult(outcome: .discarded) }
        var inspected: SourceInspection?
        for attempt in 0...Self.memoryRetries {
            if token.isCancelled { return ItemResult(outcome: .discarded) }
            do {
                inspected = try await renderer.inspectForPreview(handle, requestKey: requestKey)
                break
            } catch let error as PhotoError where Self.yielded(error, token) {
                // The scheduler asked bulk work to yield (critical pressure, S07 brief 2.5): the item
                // waits for the hold to clear and runs again; it is never mislabeled unsupported.
                guard attempt < Self.memoryRetries else { return ItemResult(outcome: .unavailable) }
                guard await waitForBulk(token, job: job.jobID, counts: counts, total: total) else { return ItemResult(outcome: .discarded) }
            } catch {
                return ItemResult(outcome: token.isCancelled ? .discarded : .unsupported)
            }
        }
        guard let inspection = inspected else { return ItemResult(outcome: .unavailable) }
        // S04b: a pinned decoder that is not offered blocks the item (before the decodability guard,
        // whose configuration it has none of).
        if DevelopRenderCoordinator.pinnedDecoderBlock(recipe, inspection) != nil { return ItemResult(outcome: .blocked) }
        guard inspection.inspection.decodability.isDecodable, inspection.config != nil else { return ItemResult(outcome: .unsupported) }
        // S08: the decode uses the head's provider overrides (its white balance). A provider that
        // cannot apply them blocks the item: a preview is never built without an operation.
        guard let resolved = try? renderer.resolvedInspection(inspection, overrides: recipe.values.providerOverrides) else {
            return ItemResult(outcome: .blocked)
        }
        let longEdge = job.intent.longEdges.max() ?? PreviewBuildLimits.longEdges[0]
        var surface: (any PreviewSurface)?
        for attempt in 0...Self.memoryRetries {
            if token.isCancelled { return ItemResult(outcome: .discarded) }
            do {
                surface = try await renderer.decodeForPreview(handle, inspection: resolved, longEdge: longEdge, requestKey: requestKey)
                break
            } catch let error as PhotoError where error.code == .resourceUnavailable && error.retryability == .transient && attempt < Self.memoryRetries {
                try? await Task.sleep(for: Self.memoryRetryDelay)
            } catch let error as PhotoError where Self.yielded(error, token) && attempt < Self.memoryRetries {
                // Yielded at critical pressure (not cancelled by the user): wait, then decode again.
                guard await waitForBulk(token, job: job.jobID, counts: counts, total: total) else { return ItemResult(outcome: .discarded) }
            } catch {
                return ItemResult(outcome: token.isCancelled ? .discarded : .unavailable)
            }
        }
        guard let surface else { return ItemResult(outcome: .unavailable) }

        // Stage 2/3: graph + encode + the awaited write; the hold is checked first again.
        guard await waitForBulk(token, job: job.jobID, counts: counts, total: total) else { return ItemResult(outcome: .discarded) }
        let request = PreviewWriteRequest(keys: keys, values: recipe.values, protectCreatedSince: job.intent.createdAt,
                                          isCurrent: { !token.isCancelled })
        let outcome: PreviewWriteOutcome
        do {
            outcome = try await renderer.encodeAndStorePreviews(surface, request: request)
        } catch {
            return ItemResult(outcome: token.isCancelled ? .discarded : .unavailable)
        }
        switch outcome {
        case .written(let bytes):
            return ItemResult(outcome: bytes.contains { $0 > 0 } ? .built : .existed, bytes: bytes)
        case .discarded:
            return ItemResult(outcome: .discarded)
        case .writeFailed:
            return ItemResult(outcome: .unavailable)
        case .cacheFull(let cacheBytes, let quotaBytes, _):
            return ItemResult(outcome: .discarded, cacheFull: (cacheBytes, quotaBytes))
        }
    }
}
