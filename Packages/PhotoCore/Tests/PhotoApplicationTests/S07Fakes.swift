import Foundation
import os
import PhotoApplication
import PhotoContracts
import PhotoDomain

/// In-memory fakes for the S07 scheduler and preview-build tests. The real heavy lane, disk cache
/// and SQLite store are covered by PhotoImagingTests/PhotoCatalogTests (S07*), the DurabilityHost's
/// `schedule-mix` (real decodes, exports and previews through the real scheduler) and the Release
/// real-use scenarios (ContentionRealUseTests).

// MARK: Footprint and clock

/// A scripted process footprint (bytes), settable from the test.
final class S07Footprint: ProcessFootprintReader, @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int
    private var lifetime: Int

    init(_ bytes: Int = 500 << 20) {
        value = bytes
        lifetime = bytes
    }

    func set(_ bytes: Int) {
        lock.lock()
        value = bytes
        lifetime = max(lifetime, bytes)
        lock.unlock()
    }

    func physicalFootprint() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func lifetimeMaximumFootprint() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return lifetime
    }

    func kernelIntervalMaximumFootprint() -> Int { lifetimeMaximumFootprint() }
    func diskIO() -> (bytesRead: UInt64, bytesWritten: UInt64) { (0, 0) }
}

/// A manual clock (seconds since an arbitrary origin).
final class S07Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval

    init(_ start: TimeInterval = 1000) { value = start }

    var now: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock()
        value += seconds
        lock.unlock()
    }

    var function: @Sendable () -> TimeInterval { { [self] in now } }
}

/// One scheduler with injected footprint, clock and an in-memory log; no sampler thread.
struct S07Policy {
    let clock = S07Clock()
    let footprint = S07Footprint()
    let sink = CollectingSchedulerSink()
    let pressure: MemoryPressureCoordinator
    let estimates: EstimateBook
    let scheduler: WorkScheduler
    let evictions = OSAllocatedUnfairLock(initialState: 0)

    /// ADR-106 raised the budgets (8 GiB editing, 12 GiB per export item) and the soft pressure levels
    /// with them; the S07 mechanism tests keep their measured figures at the performance-phase
    /// budgets (3 GiB / 5 GiB, soft levels 2.5 / 2.9 / 2.25 GiB), which these fakes use by default.
    static let performancePhaseBudget = AdmissionBudget(budgetBytes: ExportLimits.performancePhaseEditingBudgetBytes,
                                                        exportBudgetBytes: ExportLimits.performancePhaseExportBudgetBytes)
    static let performancePhaseThresholds = MemoryPressureCoordinator.Thresholds(
        warningBytes: Int(2.5 * 1_073_741_824), criticalBytes: Int(2.9 * 1_073_741_824), normalBelowBytes: Int(2.25 * 1_073_741_824)
    )

    init(configuration: WorkScheduler.Configuration = WorkScheduler.Configuration(budget: S07Policy.performancePhaseBudget),
         estimates: EstimateBook? = nil) {
        let clock = self.clock
        pressure = MemoryPressureCoordinator(thresholds: S07Policy.performancePhaseThresholds, clock: clock.function)
        self.estimates = estimates ?? EstimateBook(osBuild: "TEST", providerVersion: "test")
        scheduler = WorkScheduler(
            configuration: configuration, footprint: footprint, pressure: pressure, estimates: self.estimates, sink: sink,
            clock: clock.function, startSampler: false
        )
        let evictions = self.evictions
        scheduler.setEvictionHandler { evictions.withLock { $0 += 1 } }
    }

    var context: AdmissionContext { scheduler.currentContext() }

    /// A queued job of `jobClass` enqueued `age` seconds ago.
    func job(_ id: UInt64, _ jobClass: JobClass, age: TimeInterval = 0, estimate: ResourceEstimate = .negligible, key: String? = nil,
             kind: HeavyJobKind = .other) -> QueuedHeavyJob {
        QueuedHeavyJob(
            id: id,
            descriptor: HeavyJobDescriptor(jobClass: jobClass, kind: kind, estimate: estimate, noninterruptible: true, requestKey: key,
                                           job8: "job\(id)"),
            enqueuedAt: clock.now - age
        )
    }

    /// select + grant (what the lane does at one admission point); nil when nothing is admitted.
    @discardableResult
    func admit(_ queue: [QueuedHeavyJob]) -> (job: QueuedHeavyJob, reason: AdmissionReason)? {
        let context = self.context
        switch scheduler.select(queue, running: nil, context: context) {
        case .admit(let id, let reason):
            let job = queue.first { $0.id == id }!
            let grant = scheduler.grant(job, reason: reason, context: context)
            scheduler.complete(grant, outcome: .completed, now: clock.now)
            return (job, reason)
        case .drop, .wait:
            return nil
        }
    }
}

// MARK: Preview build: store, renderer, catalog

/// A faithful in-memory model of the v7 preview-build store (generation guards, idempotent
/// commands, keyset scope windows, one job per import).
final class MemoryPreviewStore: PreviewBuildStore, DevelopQuery, @unchecked Sendable {
    struct Job {
        var summary: PreviewBuildJobSummary
        var selection: [VariantID]
    }

    struct State {
        var jobs: [JobID: Job] = [:]
        var sequence: Int64 = 0
        var commands: Set<CommandID> = []
        var records: [VariantID: DevelopSourceRecord] = [:]
        /// Import job → its imported variants in ordinal order, and whether it still runs.
        var imports: [JobID: (variants: [VariantID], open: Bool)] = [:]
        var commandKinds: [String] = []
    }

    let state = OSAllocatedUnfairLock(initialState: State())

    func developSource(for variantID: VariantID) async throws -> DevelopSourceRecord? { state.withLock { $0.records[variantID] } }

    private static func with(_ summary: PreviewBuildJobSummary, state: PreviewBuildJobState? = nil, generation: Int64? = nil,
                             paused: Bool? = nil, error: String?? = nil) -> PreviewBuildJobSummary {
        PreviewBuildJobSummary(
            jobID: summary.jobID, state: state ?? summary.state, generation: generation ?? summary.generation, scope: summary.scope,
            importJobID: summary.importJobID, selectionCount: summary.selectionCount, userPaused: paused ?? summary.userPaused,
            errorCode: error ?? summary.errorCode, enqueueSequence: summary.enqueueSequence, intent: summary.intent
        )
    }

    private func update(_ job: JobID, _ change: (inout Job) throws -> Void) throws -> PreviewBuildJobSummary {
        // `withLockUnchecked`: `change` is a non-Sendable closure (withLock's body must be @Sendable).
        try state.withLockUnchecked { state in
            guard var entry = state.jobs[job] else { throw PhotoError(.invalidInput, safeDiagnostic: "no such preview job") }
            try change(&entry)
            state.jobs[job] = entry
            return entry.summary
        }
    }

    func createPreviewBuildJob(_ request: PreviewBuildCreate) async throws -> PreviewBuildJobSummary {
        try state.withLock { state in
            if let importJob = request.intent.importJobID,
               let existing = state.jobs.values.first(where: { $0.summary.importJobID == importJob }) {
                return existing.summary
            }
            if state.commands.contains(request.commandID), let existing = state.jobs[request.intent.jobID] { return existing.summary }
            guard (2...65_536).contains(request.intentBytes.count) else { throw PhotoError(.invalidInput, safeDiagnostic: "intent size") }
            state.sequence += 1
            state.commands.insert(request.commandID)
            state.commandKinds.append("previewBuild.create")
            let summary = PreviewBuildJobSummary(
                jobID: request.intent.jobID, state: .queued, generation: 0, scope: request.intent.scope, importJobID: request.intent.importJobID,
                selectionCount: request.intent.scope == .selection ? request.selection.count : nil, userPaused: false, errorCode: nil,
                enqueueSequence: state.sequence, intent: request.intent
            )
            state.jobs[request.intent.jobID] = Job(summary: summary, selection: request.selection)
            return summary
        }
    }

    func previewBuildJob(_ job: JobID) async throws -> PreviewBuildJobSummary? { state.withLock { $0.jobs[job]?.summary } }

    func previewBuildJob(forImport importJob: JobID) async throws -> PreviewBuildJobSummary? {
        state.withLock { $0.jobs.values.first { $0.summary.importJobID == importJob }?.summary }
    }

    func previewBuildJobs(states: Set<PreviewBuildJobState>, limit: Int) async throws -> [PreviewBuildJobSummary] {
        state.withLock { state in
            Array(state.jobs.values.map(\.summary).filter { states.contains($0.state) }.sorted { $0.enqueueSequence < $1.enqueueSequence }
                .prefix(limit))
        }
    }

    func beginPreviewBuildJob(_ job: JobID) async throws -> Int64 {
        try update(job) { entry in
            guard entry.summary.state.isResumable else { throw PhotoError(.invalidInput, safeDiagnostic: "not runnable") }
            entry.summary = Self.with(entry.summary, state: .running)
        }.generation
    }

    func previewScope(job: JobID, after cursor: PreviewScopeEntry?, limit: Int) async throws -> [PreviewScopeEntry] {
        state.withLock { state in
            guard let entry = state.jobs[job] else { return [] }
            let members: [VariantID]
            if let importJob = entry.summary.importJobID {
                members = state.imports[importJob]?.variants ?? []
            } else {
                members = entry.selection
            }
            let all = members.enumerated().map { PreviewScopeEntry(ordinal: Int64($0.offset), variantID: $0.element) }
            return Array(all.filter { $0.ordinal > (cursor?.ordinal ?? -1) }.prefix(min(limit, PreviewBuildLimits.windowSize)))
        }
    }

    func previewScopeCount(job: JobID) async throws -> Int {
        state.withLock { state in
            guard let entry = state.jobs[job] else { return 0 }
            if let importJob = entry.summary.importJobID { return state.imports[importJob]?.variants.count ?? 0 }
            return entry.selection.count
        }
    }

    func previewScopeIsOpen(job: JobID) async throws -> Bool {
        state.withLock { state in
            guard let importJob = state.jobs[job]?.summary.importJobID else { return false }
            return state.imports[importJob]?.open ?? false
        }
    }

    func completePreviewBuildJob(_ job: JobID, generation: Int64) async throws -> Bool {
        state.withLock { state in
            guard let entry = state.jobs[job], entry.summary.state == .running, entry.summary.generation == generation else { return false }
            state.jobs[job]?.summary = Self.with(entry.summary, state: .completed, error: .some(nil))
            return true
        }
    }

    func stopPreviewBuildJob(_ job: JobID, generation: Int64, code: String) async throws -> Bool {
        state.withLock { state in
            guard let entry = state.jobs[job], entry.summary.state == .running, entry.summary.generation == generation else { return false }
            state.jobs[job]?.summary = Self.with(entry.summary, state: .failed, error: .some(code))
            return true
        }
    }

    func cancelPreviewBuildJob(_ command: PreviewBuildCommand) async throws -> PreviewBuildJobSummary {
        try update(command.jobID) { entry in
            guard !entry.summary.state.isTerminal else { return }
            entry.summary = Self.with(entry.summary, state: .cancelled, generation: entry.summary.generation + 1)
        }
    }

    func setPreviewBuildPaused(_ command: PreviewBuildCommand, paused: Bool) async throws -> PreviewBuildJobSummary {
        try update(command.jobID) { entry in
            guard !entry.summary.state.isTerminal else { throw PhotoError(.invalidInput, safeDiagnostic: "terminal") }
            entry.summary = Self.with(entry.summary, paused: paused)
        }
    }

    func retryPreviewBuildJob(_ command: PreviewBuildCommand) async throws -> PreviewBuildJobSummary {
        try update(command.jobID) { entry in
            guard entry.summary.state == .failed else { throw PhotoError(.invalidInput, safeDiagnostic: "not failed") }
            entry.summary = Self.with(entry.summary, state: .queued, generation: entry.summary.generation + 1, error: .some(nil))
        }
    }

    func interruptPreviewBuildJobs() async throws -> [JobID] {
        state.withLock { state in
            let ids = state.jobs.values.filter { $0.summary.state == .queued || $0.summary.state == .running }.map(\.summary.jobID)
            for id in ids {
                if let entry = state.jobs[id] {
                    state.jobs[id]?.summary = Self.with(entry.summary, state: .interrupted, generation: entry.summary.generation + 1)
                }
            }
            return ids
        }
    }

    func reopenPreviewBuildJob(_ job: JobID) async throws -> Bool {
        state.withLock { state in
            guard let entry = state.jobs[job], entry.summary.state == .completed else { return false }
            state.jobs[job]?.summary = Self.with(entry.summary, state: .queued, generation: entry.summary.generation + 1)
            return true
        }
    }

    func job(_ id: JobID) -> PreviewBuildJobSummary? { state.withLock { $0.jobs[id]?.summary } }
}

/// The fake imaging side: an in-memory preview cache with a quota, decode/write counters,
/// unsupported sources and gates (a stage can be held until the test releases it).
final class FakePreviewRenderer: PreviewBuildRenderService, @unchecked Sendable {
    struct State {
        var files: [String: Int] = [:]
        var writes: [String: Int] = [:]
        var decodes = 0
        var inspections = 0
        var unsupported: Set<SHA256Digest> = []
        var quotaBytes: Int64 = 5 << 30
        var bytesPerPreview = 1000
        /// After this many written files the cache reports full.
        var fullAfterFiles: Int?
        var discarded = 0
    }

    final class Surface: PreviewSurface, @unchecked Sendable {
        var byteCount: Int { 1024 * 683 * 8 }
    }

    let state = OSAllocatedUnfairLock(initialState: State())
    let gates: Gates

    init(gates: Gates) { self.gates = gates }

    static func name(_ key: RenderedPreviewKey) -> String { key.canonicalText }

    func previewKey(catalogID: CatalogID?, sourceHash: SHA256Digest, recipeHash: SHA256Digest, longEdge: Int) -> RenderedPreviewKey {
        RenderedPreviewKey(catalogID: catalogID, sourceHash: sourceHash, recipeHash: recipeHash, osRawIdentity: "TEST", providerID: "fake",
                           adapterPolicyVersion: 1, graphVersion: 1, kernelVersion: 1, longEdge: longEdge)
    }

    func previewExists(_ key: RenderedPreviewKey) -> Bool { state.withLock { $0.files[Self.name(key)] != nil } }

    func inspectForPreview(_ source: RawSourceHandle, requestKey: String) async throws -> SourceInspection {
        gates.pass("inspect")
        let unsupported = state.withLock { state -> Bool in
            state.inspections += 1
            return state.unsupported.contains(source.sourceHash)
        }
        let raw = RawInspection(
            providerID: "fake", supportedDecoderVersions: ["8"], defaultDecoderVersion: "8", nativeWidth: 6960, nativeHeight: 4640,
            providerOrientation: 1, cameraModelListed: true, controls: [], lensCorrection: LensCorrectionState(supported: false, enabled: false),
            decodability: unsupported ? .unsupported(.providerRejectedFile) : .decodable
        )
        guard !unsupported else {
            return SourceInspection(inspection: raw, config: nil, configHash: nil, declaredSizeMismatch: false, orientationMismatch: false)
        }
        let config = DecodeConfig(sourceHash: source.sourceHash, inspection: raw, decoderSelection: RecipeProviderConfig.providerDefault,
                                  osRawIdentity: "TEST", orientation: 1)
        return SourceInspection(inspection: raw, config: config, configHash: source.sourceHash, declaredSizeMismatch: false,
                                orientationMismatch: false)
    }

    func decodeForPreview(_ source: RawSourceHandle, inspection: SourceInspection, longEdge: Int, requestKey: String) async throws
        -> any PreviewSurface {
        gates.pass("decode")
        state.withLock { $0.decodes += 1 }
        return Surface()
    }

    func encodeAndStorePreviews(_ surface: any PreviewSurface, request: PreviewWriteRequest) async throws -> PreviewWriteOutcome {
        gates.pass("write")
        var written: [Int] = []
        for key in request.keys {
            let name = Self.name(key)
            guard request.isCurrent() else {
                state.withLock { $0.discarded += 1 }
                return .discarded
            }
            // `withLockUnchecked`: the body appends to the local `written` (not allowed in a @Sendable body).
            let outcome: PreviewWriteOutcome? = state.withLockUnchecked { state in
                if state.files[name] != nil {
                    written.append(0)
                    return nil
                }
                if let limit = state.fullAfterFiles, state.files.count >= limit {
                    let bytes = Int64(state.files.values.reduce(0, +))
                    return .cacheFull(cacheBytes: bytes, quotaBytes: state.quotaBytes, neededBytes: Int64(state.bytesPerPreview))
                }
                state.files[name] = state.bytesPerPreview
                state.writes[name, default: 0] += 1
                written.append(state.bytesPerPreview)
                return nil
            }
            if let outcome { return outcome }
        }
        return .written(written)
    }

    func previewCacheUsage() -> (bytes: Int64, quota: Int64) {
        state.withLock { (Int64($0.files.values.reduce(0, +)), $0.quotaBytes) }
    }

    var fileCount: Int { state.withLock { $0.files.count } }
    var maxWritesPerKey: Int { state.withLock { $0.writes.values.max() ?? 0 } }
    var decodes: Int { state.withLock { $0.decodes } }
}

/// A writable schema-7 catalog exposing the memory preview store and its develop query.
final class PreviewCatalogStore: CatalogStore {
    let summary: CatalogSummary
    let memory: MemoryPreviewStore
    init(summary: CatalogSummary, memory: MemoryPreviewStore) {
        self.summary = summary
        self.memory = memory
    }
    var previewBuildStore: (any PreviewBuildStore)? { memory }
    var developQuery: (any DevelopQuery)? { memory }
    func durabilityAudit() async throws -> CatalogDurabilityAudit {
        CatalogDurabilityAudit(connections: [], maximumReaderCount: 4, sqliteVersion: "fake", compileOptions: [])
    }
    func close() async throws {}
}

final class PreviewStoreFactory: CatalogStoreFactory {
    let memory: MemoryPreviewStore
    init(memory: MemoryPreviewStore) { self.memory = memory }

    func createCatalog(in paths: CatalogPackagePaths, catalogID: CatalogID, lease: any CatalogWriterLease) async throws -> any CatalogStore {
        PreviewCatalogStore(summary: CatalogSummary(
            catalogID: catalogID, displayName: paths.displayName, schemaVersion: try CatalogSchemaVersion(8), committedSequence: .initial,
            mode: .writable
        ), memory: memory)
    }

    func openCatalog(in paths: CatalogPackagePaths, request: CatalogOpenRequest, lease: (any CatalogWriterLease)?) async throws -> any CatalogStore {
        throw PhotoError(.unsupportedOperation, safeDiagnostic: "not used")
    }
}
