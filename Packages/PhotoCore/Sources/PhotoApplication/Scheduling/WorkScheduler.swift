import Foundation
import os
import PhotoContracts
import PhotoDomain

/// The one scheduling policy of the app (S07 brief section 2; docs/23:34-52, docs/26:64-68).
///
/// - **Heavy lease**: exactly one heavy job runs at a time (the PhotoImaging lane thread is the
///   executor; this object only chooses, C7-5). A running native call is never preempted.
/// - **Priority**: `interactive.activeFit` > `interactive.activeFull` > `userJob.export` >
///   `nearby.prefetch` > `bulk.previewBuild`, FIFO within a class.
/// - **Fairness (exact docs/26:66 rule)**: at each admission point, if an explicit user job is
///   queued and either the interactive streak is ≥ 4 or its queued age is ≥ 2.0 s, and its
///   estimate fits, it is admitted (`fairness.streak` / `fairness.age`) and the streak resets.
///   Otherwise the highest-priority job whose estimate fits is admitted; an interactive admission
///   increments the streak (once per user-visible request, C7-3), any other resets it. If nothing
///   fits, nothing is admitted and a decline is logged with its reason.
/// - **Holds**: background previews wait while a Develop gesture is active and for 1.0 s after the
///   last slider, navigation or 100 % input, while the Library scrolls with both thumbnail slots
///   busy, at memory warning, and while an export job runs (ADR-044 item 2: exports first). They
///   get no 2 s boost (C7-4).
/// - **Pressure** (S07 brief 2.5): warning pauses prefetch and bulk work and admits no isolation
///   job; critical admits only a fitting active fit, asks running prefetch and bulk work to stop
///   at their next safe point, pauses export at its next item boundary and import between items.
/// - **Isolation**: a non-interactive job whose estimate was never observed for its size class
///   runs with prefetch and bulk paused and unleased caches evicted (docs/26:68).
/// - **Measurement**: a 4 Hz sampler takes each lease's interval maximum (the macOS 27 SDK has no
///   public interval reset, C7-14); `EstimateBook` refines estimates; an observed delta above its
///   estimate is logged as `estimateExceeded`.
///
/// Every decision goes to `scheduler.jsonl` (UI-test launches) and the `scheduler` signposts.
public final class WorkScheduler: HeavyAdmissionPolicy, Sendable {
    public struct Configuration: Sendable, Hashable {
        public var budget: AdmissionBudget
        /// docs/26:66: four consecutive interactive submissions.
        public var streakLimit: Int
        /// docs/26:66: an explicit user job reaching 2 s queued age.
        public var userJobAgeBoostSeconds: Double
        /// ADR-044 item 2: preview building resumes 1 s after the last input.
        public var bulkIdleSeconds: Double
        /// Re-evaluation period of a declined admission (S07 brief 2.2 rule 3).
        public var reevaluateSeconds: Double
        /// The in-app footprint sampler (interval maximum per lease, soft pressure).
        public var samplerHertz: Double
        /// At most one eviction request per this many seconds while a job waits for memory.
        public var evictionIntervalSeconds: Double

        public init(budget: AdmissionBudget = .standard, streakLimit: Int = 4, userJobAgeBoostSeconds: Double = 2.0,
                    bulkIdleSeconds: Double = PreviewBuildLimits.idleSeconds, reevaluateSeconds: Double = 0.25, samplerHertz: Double = 4,
                    evictionIntervalSeconds: Double = 2.0) {
            self.budget = budget
            self.streakLimit = streakLimit
            self.userJobAgeBoostSeconds = userJobAgeBoostSeconds
            self.bulkIdleSeconds = bulkIdleSeconds
            self.reevaluateSeconds = reevaluateSeconds
            self.samplerHertz = samplerHertz
            self.evictionIntervalSeconds = evictionIntervalSeconds
        }
    }

    /// Why background work is held (logged as `pause`/`resume`).
    public enum HoldReason: String, Sendable, Hashable, Codable, CaseIterable {
        case gesture
        case navigation
        case fullResolution
        case libraryScroll
        case memory
        case exportFirst
        case isolation
    }

    /// The eligibility of one queued job at one admission point.
    private enum Eligibility: Equatable {
        case eligible(isolation: Bool)
        case blocked(DeclineReason)
    }

    private struct State {
        var interactiveStreak = 0
        var lastCounted: (jobClass: JobClass, key: String)?
        var gestureActive = false
        var bulkHoldUntil: TimeInterval = 0
        var lastInteraction: (reason: HoldReason, at: TimeInterval)?
        var exportJobsRunning: Set<String> = []
        var isolationRunning = false
        var bulkHeldLogged: Set<HoldReason>?
        var queued: [UInt64: QueuedHeavyJob] = [:]
        var running: ResourceGrant?
        var runningIntervalMax = 0
        var lastDecline: (reason: DeclineReason, head: UInt64?, at: TimeInterval)?
        var lastEviction: TimeInterval = -.infinity
        var maxWaitMs: [JobClass: Double] = [:]
        var jobs: [String: JobProgressSnapshot] = [:]
        var metricsIntervalMax = 0
        var filePausedLogged = false
        var signposts: [UInt64: OSSignpostIntervalState] = [:]
        /// The footprint the last admitting `select` decided on (re-read after an eviction request),
        /// so the grant and its log line carry the value the fit test used (the replay recomputes it).
        var decisionFootprint: (id: UInt64, bytes: Int)?
        /// B1-A lease 10: the head of the heavy queue is an export item the lane declines for memory
        /// (noFit or pressure). The export coordinator shows "Waiting for memory" while it is set.
        var exportWaitingForMemory = false
        var lastBoundaryDecline: (item: String, at: TimeInterval)?
    }

    public let configuration: Configuration
    public let governor: ResourceGovernor
    public let estimates: EstimateBook
    public let pressure: MemoryPressureCoordinator
    private let footprint: any ProcessFootprintReader
    private let sink: (any SchedulerEventSink)?
    private let clock: @Sendable () -> TimeInterval
    private let state = LockedState(State())
    private let wakers = LockedState<[@Sendable () -> Void]>([])
    private let evictor = LockedState<(@Sendable () -> Void)?>(nil)
    private let sampler = LockedState<(any DispatchSourceTimer)?>(nil)
    private let signposter = SchedulerSignposts.scheduler

    public init(
        configuration: Configuration = Configuration(), footprint: any ProcessFootprintReader, pressure: MemoryPressureCoordinator,
        estimates: EstimateBook, sink: (any SchedulerEventSink)?, clock: @escaping @Sendable () -> TimeInterval = SchedulerClock.now,
        startSampler: Bool = true
    ) {
        self.configuration = configuration
        governor = ResourceGovernor(budget: configuration.budget)
        self.estimates = estimates
        self.pressure = pressure
        self.footprint = footprint
        self.sink = sink
        self.clock = clock
        pressure.addObserver { [weak self] change in self?.pressureChanged(change) }
        if startSampler { startSampling() }
        var config = SchedulerLogEvent(t: clock(), event: "config")
        config.detail = [
            "budgetBytes": String(configuration.budget.budgetBytes),
            "refusalMarginBytes": String(configuration.budget.refusalMarginBytes),
            "normalEditTargetBytes": String(configuration.budget.normalEditTargetBytes),
            "reserveInteractiveBytes": String(configuration.budget.reserveInteractiveBytes),
            "admissionMarginBytes": String(configuration.budget.admissionMarginBytes),
            "exportBudgetBytes": String(configuration.budget.exportBudgetBytes),
            "streakLimit": String(configuration.streakLimit),
            "userJobAgeBoostSeconds": String(configuration.userJobAgeBoostSeconds),
            "bulkIdleSeconds": String(configuration.bulkIdleSeconds),
            "osBuild": estimates.osBuild, "providerVersion": estimates.providerVersion,
            "intervalMaxSource": "in-app 4 Hz sampler (no public ri_interval_max reset, C7-14)",
        ]
        sink?.record(config)
    }

    deinit {
        sampler.withLock { $0?.cancel() }
    }

    // MARK: Wiring

    public func attachLane(wake: @escaping @Sendable () -> Void) {
        wakers.withLock { $0.append(wake) }
    }

    /// The engine's "evict unleased fit surfaces and the texture pool" (isolation, and a
    /// non-interactive job that does not fit yet; at most once per 2 s).
    public func setEvictionHandler(_ handler: @escaping @Sendable () -> Void) {
        evictor.withLock { $0 = handler }
    }

    /// Wakes the lane asynchronously: a wake can be caused on the lane thread itself (inside an
    /// admission point, under the lane's non-recursive lock), so it is never called inline.
    private func wakeLanes() {
        let wakers = self.wakers.withLock { $0 }
        guard !wakers.isEmpty else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            for wake in wakers { wake() }
        }
    }

    // MARK: HeavyAdmissionPolicy

    public func currentContext() -> AdmissionContext {
        AdmissionContext(footprintBytes: footprint.physicalFootprint(), pressure: pressure.effective, now: clock())
    }

    public func enqueued(_ job: QueuedHeavyJob) {
        let interval = signposter.beginInterval("queued", id: signposter.makeSignpostID(), "\(job.descriptor.jobClass.rawValue)")
        let streak = state.withLock { state -> Int in
            state.queued[job.id] = job
            state.signposts[job.id] = interval
            return state.interactiveStreak
        }
        var event = Self.event("enqueue", job: job, now: job.enqueuedAt)
        event.streak = streak
        sink?.record(event)
    }

    /// The lane changed a queued job's class (promote or demote): the policy's queue (the snapshot
    /// every admission logs) follows, and the change is logged so a replay can follow it too.
    public func reclassified(_ job: QueuedHeavyJob, from previous: JobClass, now: TimeInterval) {
        let known = state.withLock { state -> Bool in
            guard state.queued[job.id] != nil else { return false }
            state.queued[job.id] = job
            return true
        }
        guard known else { return }
        var event = Self.event("reclassify", job: job, now: now)
        event.detail = ["from": previous.rawValue]
        event.waitMs = (now - job.enqueuedAt) * 1000
        sink?.record(event)
        signposter.emitEvent("reclassify", "\(previous.rawValue) → \(job.descriptor.jobClass.rawValue)")
    }

    public func removedBeforeStart(_ job: QueuedHeavyJob, reason: String, now: TimeInterval) {
        let interval = state.withLock { state -> OSSignpostIntervalState? in
            state.queued[job.id] = nil
            return state.signposts.removeValue(forKey: job.id)
        }
        if let interval { signposter.endInterval("queued", interval, "removed") }
        var event = Self.event("drop", job: job, now: now)
        event.reason = reason
        event.waitMs = (now - job.enqueuedAt) * 1000
        sink?.record(event)
    }

    public func select(_ queued: [QueuedHeavyJob], running: ResourceGrant?, context: AdmissionContext) -> AdmissionDecision {
        guard !queued.isEmpty else { return .wait(reason: .paused, headID: nil) }
        var context = context
        let now = context.now
        let snapshot: State = state.withLock { $0 }
        let holds = bulkHolds(snapshot, pressure: context.pressure, now: now, queued: queued)

        // Prefetch that cannot run now is dropped (S04's declined prefetch), never parked.
        for job in queued where job.descriptor.jobClass == .nearbyPrefetch {
            var reason: DeclineReason?
            if context.pressure >= .warning {
                reason = .pressure
            } else if snapshot.isolationRunning {
                reason = .isolation
            } else if !governor.verdict(job.descriptor, footprint: context.footprintBytes).fits {
                reason = .noFit
            }
            if let reason {
                logDecision("dropDecision", job: job, reason: reason.rawValue, queued: queued, context: context, snapshot: snapshot,
                            holds: holds)
                return .drop(id: job.id, reason: reason)
            }
        }

        let ordered = queued.sorted { ($0.descriptor.jobClass.heavyRank, $0.id) < ($1.descriptor.jobClass.heavyRank, $1.id) }
        var firstBlocked: (reason: DeclineReason, id: UInt64)?

        // Rule 1: an explicit user job at streak ≥ 4 or queued age ≥ 2 s, if it fits.
        if let user = ordered.first(where: { $0.descriptor.jobClass.isExplicitUserJob }) {
            let age = now - user.enqueuedAt
            let streakDue = snapshot.interactiveStreak >= configuration.streakLimit
            if streakDue || age >= configuration.userJobAgeBoostSeconds {
                switch eligibility(user, context: &context, snapshot: snapshot, holds: holds) {
                case .eligible(let isolation):
                    state.withLock { $0.decisionFootprint = (user.id, context.footprintBytes) }
                    return .admit(id: user.id, reason: isolation ? .isolation : (streakDue ? .fairnessStreak : .fairnessAge))
                case .blocked(let reason):
                    firstBlocked = (reason, user.id)
                }
            }
        }

        // Rule 2: the highest-priority job whose estimate fits (FIFO within a class: a later job of
        // a non-interactive class never passes the head of its class).
        var seenClasses: Set<JobClass> = []
        for job in ordered {
            let jobClass = job.descriptor.jobClass
            if !jobClass.isInteractive, seenClasses.contains(jobClass) { continue }
            seenClasses.insert(jobClass)
            switch eligibility(job, context: &context, snapshot: snapshot, holds: holds) {
            case .eligible(let isolation):
                state.withLock { $0.decisionFootprint = (job.id, context.footprintBytes) }
                return .admit(id: job.id, reason: isolation ? .isolation : .priority)
            case .blocked(let reason):
                if firstBlocked == nil { firstBlocked = (reason, job.id) }
            }
        }

        // Rule 3: nothing fits.
        let reason = firstBlocked?.reason ?? .paused
        let head = firstBlocked?.id ?? ordered.first?.id
        let exportWaiting = (reason == .noFit || reason == .pressure)
            && ordered.first(where: { $0.id == head })?.descriptor.jobClass == .userExport
        let shouldLog = state.withLock { state -> Bool in
            state.exportWaitingForMemory = exportWaiting
            if let last = state.lastDecline, last.reason == reason, last.head == head, now - last.at < 2.0 { return false }
            state.lastDecline = (reason, head, now)
            return true
        }
        if shouldLog, let job = ordered.first(where: { $0.id == head }) {
            logDecision("decline", job: job, reason: reason.rawValue, queued: queued, context: context, snapshot: snapshot, holds: holds)
        }
        return .wait(reason: reason, headID: head)
    }

    /// Whether `job` may run now (and whether in isolation). `context` may be refreshed after an
    /// eviction request.
    private func eligibility(_ job: QueuedHeavyJob, context: inout AdmissionContext, snapshot: State, holds: Set<HoldReason>) -> Eligibility {
        let descriptor = job.descriptor
        switch descriptor.jobClass {
        case .activeFit:
            // Even at critical pressure: the S04 in-job sequence evicts and refuses if it still cannot fit.
            return .eligible(isolation: false)
        case .activeFull:
            return context.pressure == .critical ? .blocked(.pressure) : .eligible(isolation: false)
        case .nearbyPrefetch:
            return .eligible(isolation: false)
        case .userExport, .bulkPreviewBuild:
            if context.pressure == .critical { return .blocked(.pressure) }
            if descriptor.jobClass == .bulkPreviewBuild, !holds.isEmpty {
                return .blocked(holds.contains(.memory) ? .pressure : .paused)
            }
            let isolation = !descriptor.estimate.observed
            if isolation, context.pressure >= .warning { return .blocked(.pressure) }
            if governor.verdict(descriptor, footprint: context.footprintBytes).fits && !isolation {
                return .eligible(isolation: false)
            }
            // Isolation, or not fitting yet: one eviction request (rate-limited), then re-check.
            if requestEviction(now: context.now, job: job) {
                context = AdmissionContext(footprintBytes: footprint.physicalFootprint(), pressure: context.pressure, now: context.now)
            }
            return governor.verdict(descriptor, footprint: context.footprintBytes).fits ? .eligible(isolation: isolation) : .blocked(.noFit)
        case .fileImport, .fileExportFinalize, .fileBackup, .fileDevelop, .fileOther:
            // Lane F classes never reach the heavy lane.
            return .eligible(isolation: false)
        }
    }

    private func requestEviction(now: TimeInterval, job: QueuedHeavyJob) -> Bool {
        let due = state.withLock { state -> Bool in
            guard now - state.lastEviction >= configuration.evictionIntervalSeconds else { return false }
            state.lastEviction = now
            return true
        }
        guard due, let evict = evictor.withLock({ $0 }) else { return false }
        evict()
        var event = Self.event("eviction", job: job, now: now)
        event.footprint = footprint.physicalFootprint()
        sink?.record(event)
        return true
    }

    public func grant(_ job: QueuedHeavyJob, reason: AdmissionReason, context: AdmissionContext) -> ResourceGrant {
        // The footprint the decision used: `select` re-reads it after an eviction request.
        let decided = state.withLock { state -> Int? in
            defer { state.decisionFootprint = nil }
            return state.decisionFootprint?.id == job.id ? state.decisionFootprint?.bytes : nil
        }
        let context = AdmissionContext(footprintBytes: decided ?? context.footprintBytes, pressure: context.pressure, now: context.now)
        // A hold that just ran out (the 1 s idle window) is logged as `resume` before the admission
        // it allows, so the log's hold windows never contain a background admission (found in real
        // use: the admission came 1.0005 s after the last input, the scheduled `resume` at 1.01 s).
        if job.descriptor.jobClass == .bulkPreviewBuild { logHoldChange(now: context.now) }
        let grant = ResourceGrant(jobID: job.id, descriptor: job.descriptor, reason: reason, enqueuedAt: job.enqueuedAt, grantedAt: context.now,
                                  footprintAtGrant: context.footprintBytes)
        let jobClass = job.descriptor.jobClass
        // ADR-079 item 2: while one export item holds the lease, the soft pressure level is judged
        // against its 5 GiB budget (its own render must not read as memory pressure).
        if jobClass == .userExport {
            pressure.setSoftThresholdOverride(MemoryPressureCoordinator.softThresholds(budgetBytes: configuration.budget.exportBudgetBytes))
        }
        let (streakBefore, queued, holds, queuedInterval, oldestUser) = state.withLock { state
            -> (Int, [QueuedHeavyJob], [String], OSSignpostIntervalState?, TimeInterval?) in
            let before = state.interactiveStreak
            let queuedSnapshot = Array(state.queued.values)
            state.queued[job.id] = nil
            if reason == .fairnessStreak || reason == .fairnessAge {
                state.interactiveStreak = 0
                state.lastCounted = nil
            } else if jobClass.isInteractive {
                let key = job.descriptor.requestKey ?? "job-\(job.id)"
                if state.lastCounted?.jobClass != jobClass || state.lastCounted?.key != key {
                    state.interactiveStreak += 1
                    state.lastCounted = (jobClass, key)
                }
            } else {
                state.interactiveStreak = 0
                state.lastCounted = nil
            }
            state.running = grant
            state.runningIntervalMax = context.footprintBytes
            state.lastDecline = nil
            state.exportWaitingForMemory = false
            if reason == .isolation { state.isolationRunning = true }
            state.maxWaitMs[jobClass] = max(state.maxWaitMs[jobClass] ?? 0, grant.waitSeconds * 1000)
            let holds = Self.holdNames(self.bulkHolds(state, pressure: context.pressure, now: context.now, queued: queuedSnapshot))
            let oldestUser = queuedSnapshot.filter { $0.descriptor.jobClass.isExplicitUserJob }.map(\.enqueuedAt).min()
            return (before, queuedSnapshot, holds, state.signposts.removeValue(forKey: job.id), oldestUser)
        }
        if let queuedInterval { signposter.endInterval("queued", queuedInterval, "\(reason.rawValue)") }
        let runInterval = signposter.beginInterval("run", id: signposter.makeSignpostID(), "\(jobClass.rawValue) \(reason.rawValue)")
        state.withLock { $0.signposts[job.id] = runInterval }
        var event = Self.event("admit", job: job, now: context.now)
        event.reason = reason.rawValue
        event.streak = streakBefore
        event.footprint = context.footprintBytes
        event.pressure = context.pressure.rawValue
        event.waitMs = grant.waitSeconds * 1000
        event.holds = holds
        event.queue = queued.sorted { $0.id < $1.id }.map { Self.entry($0, now: context.now) }
        event.oldestUserJobAgeMs = oldestUser.map { (context.now - $0) * 1000 }
        sink?.record(event)
        if reason == .isolation { logHoldChange(now: context.now) }
        return grant
    }

    public func complete(_ grant: ResourceGrant, outcome: HeavyJobOutcome, now: TimeInterval) {
        let end = footprint.physicalFootprint()
        let (intervalMax, interval) = state.withLock { state -> (Int, OSSignpostIntervalState?) in
            let maximum = max(state.runningIntervalMax, end)
            state.running = nil
            state.runningIntervalMax = 0
            if grant.reason == .isolation { state.isolationRunning = false }
            return (maximum, state.signposts.removeValue(forKey: grant.jobID))
        }
        if let interval { signposter.endInterval("run", interval, "\(outcome.rawValue)") }
        if grant.descriptor.jobClass == .userExport {
            // Back to the 3 GiB thresholds, judged on the footprint after the item released its memory.
            pressure.observeFootprint(end)
            pressure.setSoftThresholdOverride(nil)
        }
        let delta = max(0, intervalMax - grant.footprintAtGrant)
        let descriptor = grant.descriptor
        var event = SchedulerLogEvent(t: now, event: "complete")
        event.id = grant.jobID
        event.job8 = descriptor.job8
        event.kind = descriptor.kind.rawValue
        event.jobClass = descriptor.jobClass.rawValue
        event.rank = descriptor.jobClass.heavyRank
        event.estimate = descriptor.estimate.peakBytes
        event.estimateObserved = descriptor.estimate.observed
        event.runMs = (now - grant.grantedAt) * 1000
        event.observedDelta = delta
        event.footprint = end
        event.outcome = outcome.rawValue
        event.noninterruptible = descriptor.noninterruptible
        event.detail = ["kernelIntervalMax": String(footprint.kernelIntervalMaximumFootprint())]
        sink?.record(event)
        if outcome == .completed, descriptor.kind != .other {
            let key = estimates.key(for: descriptor)
            if estimates.record(key, observedDelta: delta, estimate: descriptor.estimate) {
                var exceeded = SchedulerLogEvent(t: now, event: "estimateExceeded")
                exceeded.id = grant.jobID
                exceeded.kind = descriptor.kind.rawValue
                exceeded.jobClass = descriptor.jobClass.rawValue
                exceeded.estimate = descriptor.estimate.peakBytes
                exceeded.observedDelta = delta
                exceeded.detail = ["key": key.description, "corrected": String(estimates.estimate(for: key, seed: descriptor.estimate).peakBytes)]
                sink?.record(exceeded)
                signposter.emitEvent("estimateExceeded", "\(descriptor.kind.rawValue)")
            }
        }
        if grant.reason == .isolation { logHoldChange(now: now) }
    }

    public func shouldYield(_ grant: ResourceGrant) -> Bool {
        grant.descriptor.jobClass.isBackground && pressure.effective == .critical
    }

    // MARK: Estimates

    /// The estimate of a heavy job for a source of `pixels` (seed refined by the book).
    public func estimate(_ kind: HeavyJobKind, pixels: Int) -> ResourceEstimate {
        let seed = EstimateBook.seed(kind, pixels: pixels, budget: configuration.budget)
        return estimates.estimate(for: estimates.key(kind, sizeClass: pixels > 0 ? SourceSizeClass(pixels: pixels) : nil), seed: seed)
    }

    /// S06 hook G → a heavy-job descriptor (class `userJob.export`, refined estimate, noninterruptible).
    public func exportDescriptor(_ item: ExportItemDescriptor) -> HeavyJobDescriptor {
        refine(.export(item))
    }

    /// The seed refined by the `EstimateBook` for the descriptor's kind and size class.
    public func refine(_ descriptor: HeavyJobDescriptor) -> HeavyJobDescriptor {
        guard descriptor.kind != .other else { return descriptor }
        var refined = descriptor
        refined.estimate = estimates.estimate(for: estimates.key(for: descriptor), seed: descriptor.estimate)
        return refined
    }

    // MARK: Holds and interactions

    /// A Develop gesture began or ended (slider drag, key repeat, typed value).
    public func setGestureActive(_ active: Bool) {
        let now = clock()
        state.withLock { state in
            state.gestureActive = active
            state.bulkHoldUntil = max(state.bulkHoldUntil, now + configuration.bulkIdleSeconds)
            state.lastInteraction = (.gesture, now)
        }
        logHoldChange(now: now)
        if !active { scheduleHoldExpiry() }
    }

    /// A navigation, 100 % input or a Library scroll with both thumbnail slots busy: background
    /// previews wait until 1.0 s after the last one.
    public func noteInteraction(_ reason: HoldReason) {
        let now = clock()
        let wasHeld = state.withLock { state -> Bool in
            let held = state.bulkHoldUntil > now
            state.bulkHoldUntil = max(state.bulkHoldUntil, now + configuration.bulkIdleSeconds)
            state.lastInteraction = (reason, now)
            return held
        }
        if !wasHeld { logHoldChange(now: now) }
        scheduleHoldExpiry()
    }

    /// An export job started or ended (ADR-044 item 2: exports run before preview building).
    public func setExportJobRunning(_ jobID: String, running: Bool) {
        let now = clock()
        state.withLock { state in
            if running { state.exportJobsRunning.insert(jobID) } else { state.exportJobsRunning.remove(jobID) }
        }
        logHoldChange(now: now)
        if !running { wakeLanes() }
    }

    /// The current reasons background previews are held (empty: they may run).
    public func bulkHoldReasons() -> Set<HoldReason> {
        let now = clock()
        let level = pressure.effective
        return state.withLock { bulkHolds($0, pressure: level, now: now, queued: Array($0.queued.values)) }
    }

    /// Suspends until background previews may run (checked between preview stages). Throws
    /// `CancellationError` when the calling task is cancelled.
    public func waitUntilBulkAllowed() async throws {
        while !bulkHoldReasons().isEmpty {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(100))
        }
        try Task.checkCancellation()
    }

    private func bulkHolds(_ state: State, pressure level: MemoryPressureLevel, now: TimeInterval, queued: [QueuedHeavyJob]) -> Set<HoldReason> {
        var holds: Set<HoldReason> = []
        if state.gestureActive { holds.insert(.gesture) }
        if state.bulkHoldUntil > now, let last = state.lastInteraction { holds.insert(last.reason == .gesture ? .gesture : last.reason) }
        if level >= .warning { holds.insert(.memory) }
        if !state.exportJobsRunning.isEmpty || queued.contains(where: { $0.descriptor.jobClass.isExplicitUserJob })
            || state.running?.descriptor.jobClass.isExplicitUserJob == true {
            holds.insert(.exportFirst)
        }
        if state.isolationRunning { holds.insert(.isolation) }
        return holds
    }

    private static func holdNames(_ holds: Set<HoldReason>) -> [String] {
        holds.map(\.rawValue).sorted()
    }

    /// Logs `pause`/`resume` of background previews when the set of hold reasons changes, and wakes
    /// the lane on a release.
    private func logHoldChange(now: TimeInterval) {
        let level = pressure.effective
        let change: (paused: Bool, holds: Set<HoldReason>, previous: Set<HoldReason>?, last: (reason: HoldReason, at: TimeInterval)?)? =
            state.withLock { state in
                let holds = bulkHolds(state, pressure: level, now: now, queued: Array(state.queued.values))
                let previous = state.bulkHeldLogged
                guard previous != holds else { return nil }
                state.bulkHeldLogged = holds
                return (!holds.isEmpty, holds, previous, state.lastInteraction)
            }
        guard let change else { return }
        let wasPaused = !(change.previous ?? []).isEmpty
        if change.paused || wasPaused {
            var event = SchedulerLogEvent(t: now, event: change.paused ? "pause" : "resume")
            event.jobClass = JobClass.bulkPreviewBuild.rawValue
            event.holds = Self.holdNames(change.holds)
            event.pressure = level.rawValue
            if let last = change.last {
                event.detail = ["lastInteraction": last.reason.rawValue, "lastInteractionT": String(last.at)]
            }
            sink?.record(event)
            signposter.emitEvent(change.paused ? "pause" : "resume", "\(Self.holdNames(change.holds).joined(separator: ","))")
        }
        if !change.paused { wakeLanes() }
    }

    /// Re-checks the hold when the 1 s idle window ends (logs `resume` and wakes the lane).
    private func scheduleHoldExpiry() {
        let until = state.withLock { $0.bulkHoldUntil }
        let delay = max(0, until - clock()) + 0.01
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.logHoldChange(now: self.clock())
        }
    }

    // MARK: Pressure

    private func pressureChanged(_ change: MemoryPressureCoordinator.Change) {
        var event = SchedulerLogEvent(t: change.at, event: "pressure")
        event.pressure = change.effective.rawValue
        event.footprint = change.footprintBytes
        event.simulated = change.simulated != nil
        event.detail = ["previous": change.previous.rawValue, "os": change.os.rawValue, "soft": change.soft.rawValue,
                        "simulatedLevel": change.simulated?.rawValue ?? "none"]
        sink?.record(event)
        signposter.emitEvent("pressure", "\(change.effective.rawValue)")
        logHoldChange(now: change.at)
        wakeLanes()
    }

    /// Export item boundary (S06 hook F; S07 brief 2.5), asked at SP0 and again right before the item
    /// takes its lease: at critical pressure, and at warning for an item whose need was never
    /// observed, the item waits ("Waiting for memory": the job's state is never cancelled or failed);
    /// otherwise the engine's admission (evict, then fit under the 5 GiB export budget, or wait) decides.
    public func exportBoundary(_ item: ExportItemDescriptor, interim: (ExportItemDescriptor) -> ExportAdmission,
                               laneDescriptor: ((ExportItemDescriptor) -> HeavyJobDescriptor)? = nil) -> ExportAdmission {
        let level = pressure.effective
        // The lane's own rules, applied here so the wait is visible ("Waiting for memory") instead of
        // an item sitting in the lane behind a stage text (found in real use, RU-5): no export at
        // critical pressure; at warning none whose need was never observed (an isolation job).
        let unobserved = !exportDescriptor(item).estimate.observed
        if level == .critical || (level == .warning && unobserved) {
            let footprintNow = footprint.physicalFootprint()
            var event = SchedulerLogEvent(t: clock(), event: "decline")
            event.job8 = String(item.jobID.description.prefix(8))
            event.kind = HeavyJobKind.exportItem.rawValue
            event.jobClass = JobClass.userExport.rawValue
            event.reason = DeclineReason.pressure.rawValue
            event.pressure = level.rawValue
            event.footprint = footprintNow
            event.estimateObserved = !unobserved
            event.detail = ["safePoint": "SP0", "itemID": String(item.itemID)]
            sink?.record(event)
            return .wait(footprintBytes: footprintNow, estimateBytes: item.estimate.residentBytes + item.estimate.scratchBytes)
        }
        // The engine's own admission evicts and knows what this camera model and precision needed in
        // this session (S06 review F1; ADR-079's 5 GiB budget). Its "admitted" is not the last word:
        // B1-A lease 10 (2026-10-24, S06 RU-1) — the engine admitted a TIFF16 item that the lane then
        // declined noFit 881 times (5 MB over, inside the lane's 64 MiB interactive reserve), and the
        // item sat in the lane for 35 min with no "Waiting for memory". One fit authority: the item
        // leaves SP0 only when the lane's own test (the governor, on the descriptor the lane will
        // submit, refined as the lane refines it) admits it now; otherwise it waits here, visibly.
        let answer = interim(item)
        guard case .admitted = answer else { return answer }
        var lane = refine(laneDescriptor?(item) ?? HeavyJobDescriptor.export(item))
        lane.jobClass = .userExport
        let footprintNow = footprint.physicalFootprint()
        guard case .noFit(let need, let limit) = governor.verdict(lane, footprint: footprintNow) else { return .admitted }
        let now = clock()
        let itemKey = "\(item.jobID)-\(item.itemID)"
        let shouldLog = state.withLock { state -> Bool in
            if let last = state.lastBoundaryDecline, last.item == itemKey, now - last.at < 2.0 { return false }
            state.lastBoundaryDecline = (itemKey, now)
            return true
        }
        if shouldLog {
            var event = SchedulerLogEvent(t: now, event: "decline")
            event.job8 = String(item.jobID.description.prefix(8))
            event.kind = HeavyJobKind.exportItem.rawValue
            event.jobClass = JobClass.userExport.rawValue
            event.reason = DeclineReason.noFit.rawValue
            event.pressure = level.rawValue
            event.footprint = footprintNow
            event.estimateObserved = lane.estimate.observed
            event.detail = ["safePoint": "SP0", "itemID": String(item.itemID), "needBytes": String(need), "limitBytes": String(limit)]
            sink?.record(event)
        }
        return .wait(footprintBytes: footprintNow, estimateBytes: lane.estimate.peakBytes)
    }

    /// B1-A lease 10: true while the heavy lane's head is an export item declined for memory (noFit
    /// or pressure); the export coordinator shows "Waiting for memory" on the item while it is.
    public var exportWaitingForMemory: Bool {
        state.withLock { $0.exportWaitingForMemory }
    }

    /// Lane F between import items: waits while pressure is critical ("Import pauses between
    /// items", S07 brief 2.5). Returns at once otherwise.
    public func waitForFileAdmission(_ jobClass: JobClass, isCancelled: @Sendable () -> Bool) async {
        var logged = false
        while pressure.effective == .critical, !isCancelled() {
            if !logged {
                logged = true
                var event = SchedulerLogEvent(t: clock(), event: "pause")
                event.lane = SchedulerLane.file.rawValue
                event.jobClass = jobClass.rawValue
                event.reason = DeclineReason.pressure.rawValue
                sink?.record(event)
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        if logged {
            var event = SchedulerLogEvent(t: clock(), event: "resume")
            event.lane = SchedulerLane.file.rawValue
            event.jobClass = jobClass.rawValue
            sink?.record(event)
        }
    }

    // MARK: Cancellation and job progress (docs/14:116: acknowledgement vs native completion)

    public func noteCancelRequested(kind: String, job: JobID) {
        var event = SchedulerLogEvent(t: clock(), event: "cancelRequested")
        event.kind = kind
        event.job8 = String(job.description.prefix(8))
        sink?.record(event)
        signposter.emitEvent("cancelRequested", "\(kind)")
    }

    public func noteCancelAcked(kind: String, job: JobID, milliseconds: Double) {
        var event = SchedulerLogEvent(t: clock(), event: "cancelAcked")
        event.kind = kind
        event.job8 = String(job.description.prefix(8))
        event.detail = ["ackMs": String(milliseconds)]
        sink?.record(event)
        signposter.emitEvent("cancelAcked", "\(kind)")
    }

    public func noteNativeDone(kind: String, job: JobID, safePoint: String, milliseconds: Double) {
        var event = SchedulerLogEvent(t: clock(), event: "nativeDone")
        event.kind = kind
        event.job8 = String(job.description.prefix(8))
        event.detail = ["safePoint": safePoint, "sinceCancelMs": String(milliseconds)]
        sink?.record(event)
    }

    /// The progress of one persisted job (import, export, previewBuild, backup) for the metrics.
    public func reportJob(_ snapshot: JobProgressSnapshot) {
        state.withLock { state in
            if ["completed", "cancelled", "failed", "interrupted"].contains(snapshot.state), state.jobs.count > 16 {
                state.jobs[snapshot.id8] = nil
            } else {
                state.jobs[snapshot.id8] = snapshot
            }
        }
    }

    public func jobSnapshots() -> [JobProgressSnapshot] {
        state.withLock { $0.jobs.values.sorted { $0.id8 < $1.id8 } }
    }

    // MARK: Metrics

    public func heavySnapshot() -> HeavyLaneSnapshot {
        let now = clock()
        let level = pressure.effective
        return state.withLock { state in
            var byClass: [String: HeavyLaneSnapshot.Queued] = [:]
            for (jobClass, jobs) in Dictionary(grouping: state.queued.values, by: { $0.descriptor.jobClass }) {
                let oldest = jobs.map(\.enqueuedAt).min() ?? now
                byClass[jobClass.rawValue] = HeavyLaneSnapshot.Queued(n: jobs.count, oldestAgeMs: (now - oldest) * 1000)
            }
            let running = state.running.map {
                HeavyLaneSnapshot.Running(kind: $0.descriptor.kind.rawValue, jobClass: $0.descriptor.jobClass.rawValue,
                                          ageMs: (now - $0.grantedAt) * 1000, estimate: $0.descriptor.estimate.peakBytes, reason: $0.reason.rawValue)
            }
            return HeavyLaneSnapshot(
                running: running, queuedByClass: byClass,
                maxWaitMsByClass: Dictionary(uniqueKeysWithValues: state.maxWaitMs.map { ($0.key.rawValue, $0.value) }),
                interactiveStreak: state.interactiveStreak,
                holds: Self.holdNames(bulkHolds(state, pressure: level, now: now, queued: Array(state.queued.values)))
            )
        }
    }

    /// The largest footprint the sampler saw since the previous call (the metrics line's interval).
    public func takeMetricsIntervalMaximum() -> Int {
        state.withLock { state in
            let maximum = state.metricsIntervalMax
            state.metricsIntervalMax = 0
            return maximum
        }
    }

    // MARK: Sampler (4 Hz)

    private func startSampling() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "app.truongroom.scheduler.sampler", qos: .utility))
        let period = 1.0 / max(1, configuration.samplerHertz)
        timer.schedule(deadline: .now() + period, repeating: period, leeway: .milliseconds(20))
        timer.setEventHandler { [weak self] in self?.tick() }
        sampler.withLock { $0 = timer }
        timer.resume()
    }

    /// One sample: the running lease's interval maximum, the metrics interval maximum and the soft
    /// pressure level. Tests call it directly.
    public func tick() {
        let bytes = footprint.physicalFootprint()
        state.withLock { state in
            if state.running != nil { state.runningIntervalMax = max(state.runningIntervalMax, bytes) }
            state.metricsIntervalMax = max(state.metricsIntervalMax, bytes)
        }
        pressure.observeFootprint(bytes)
    }

    // MARK: Log helpers

    private func logDecision(_ name: String, job: QueuedHeavyJob, reason: String, queued: [QueuedHeavyJob], context: AdmissionContext,
                             snapshot: State, holds: Set<HoldReason>) {
        var event = Self.event(name, job: job, now: context.now)
        event.reason = reason
        event.streak = snapshot.interactiveStreak
        event.footprint = context.footprintBytes
        event.pressure = context.pressure.rawValue
        event.holds = Self.holdNames(holds)
        event.queue = queued.sorted { $0.id < $1.id }.map { Self.entry($0, now: context.now) }
        event.oldestUserJobAgeMs = queued.filter { $0.descriptor.jobClass.isExplicitUserJob }.map(\.enqueuedAt).min()
            .map { (context.now - $0) * 1000 }
        sink?.record(event)
        if name == "decline" { signposter.emitEvent("decline", "\(reason)") }
    }

    private static func event(_ name: String, job: QueuedHeavyJob, now: TimeInterval) -> SchedulerLogEvent {
        var event = SchedulerLogEvent(t: now, event: name)
        event.id = job.id
        event.job8 = job.descriptor.job8
        event.kind = job.descriptor.kind.rawValue
        event.jobClass = job.descriptor.jobClass.rawValue
        event.rank = job.descriptor.jobClass.heavyRank
        event.estimate = job.descriptor.estimate.peakBytes
        event.estimateObserved = job.descriptor.estimate.observed
        event.requestKey = job.descriptor.requestKey.map { String($0.prefix(16)) }
        event.noninterruptible = job.descriptor.noninterruptible
        return event
    }

    private static func entry(_ job: QueuedHeavyJob, now: TimeInterval) -> SchedulerLogEvent.QueueEntry {
        SchedulerLogEvent.QueueEntry(id: job.id, jobClass: job.descriptor.jobClass.rawValue, ageMs: (now - job.enqueuedAt) * 1000,
                                     estimate: job.descriptor.estimate.peakBytes, observed: job.descriptor.estimate.observed)
    }
}
