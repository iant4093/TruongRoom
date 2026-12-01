import Foundation
import os
import PhotoContracts
import PhotoDomain

/// Mutable state guarded by an unfair lock. `@unchecked Sendable`: every access goes
/// through `withLock`, and callers never let references to non-Sendable values escape it
/// except objects that are immutable after construction (documented where used).
final class Protected<State>: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private var state: State

    init(_ state: State) {
        self.state = state
    }

    func withLock<Result>(_ body: (inout State) throws -> Result) rethrows -> Result {
        try lock.withLockUnchecked { _ in try body(&state) }
    }
}

/// Bounds submitted GPU command buffers (document 26: at most two render command buffers
/// in flight). Blocking acquisition is for the heavy lane thread; asynchronous acquisition
/// for Swift tasks. Release happens in command-buffer completion handlers.
final class InFlightGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var available: Int
    private var inFlight = 0
    private(set) var peakInFlight = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) {
        available = limit
    }

    /// Blocks the calling (non-cooperative) thread until a slot is free.
    func acquireBlocking() {
        condition.lock()
        while available == 0 { condition.wait() }
        take()
        condition.unlock()
    }

    /// Suspends the calling task until a slot is free.
    func acquire() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            enqueueOrResume(continuation)
        }
    }

    private func enqueueOrResume(_ continuation: CheckedContinuation<Void, Never>) {
        condition.lock()
        if available > 0 {
            take()
            condition.unlock()
            continuation.resume()
        } else {
            waiters.append(continuation)
            condition.unlock()
        }
    }

    /// Returns a slot (called from a completion handler).
    func release() {
        condition.lock()
        inFlight -= 1
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            inFlight += 1
            peakInFlight = max(peakInFlight, inFlight)
            condition.unlock()
            next.resume()
            return
        }
        available += 1
        condition.signal()
        condition.unlock()
    }

    private func take() {
        available -= 1
        inFlight += 1
        peakInFlight = max(peakInFlight, inFlight)
    }

    var peak: Int {
        condition.lock()
        defer { condition.unlock() }
        return peakInFlight
    }

    /// Command buffers in flight now (S07 metrics: `gpu.inFlightBuffers`).
    var current: Int {
        condition.lock()
        defer { condition.unlock() }
        return inFlight
    }
}

/// The imaging heavy lane (S04 brief section 4.3): one dedicated thread runs every
/// CIRAWFilter creation, inspection and decode, one job at a time, highest priority first
/// (active fit, then active full-resolution band, then export, then prefetch, then background
/// previews), FIFO within a priority. A running job is never preempted; cancelled jobs that have
/// not started never run.
///
/// S07 (brief 2.3, C7-5): the lane keeps its thread and its jobs as (descriptor, closure); the
/// choice of the next job is delegated to the injected ``HeavyAdmissionPolicy`` (S07's
/// `WorkScheduler`): the exact docs/26 fairness rule, holds, pressure, isolation and the fit test.
/// Without a policy (tests, the durability host) the S04 rule `min(priority, id)` applies
/// unchanged. A declined admission is re-evaluated when a job is enqueued or released, when the
/// policy wakes the lane (a hold, pressure or estimate changed) and every 250 ms.
final class HeavyLane: @unchecked Sendable {
    struct Job {
        let id: UInt64
        var priority: Int
        var descriptor: HeavyJobDescriptor
        let enqueuedAt: TimeInterval
        let work: (ResourceGrant?) -> HeavyJobOutcome
        let cancelled: () -> Void

        var queued: QueuedHeavyJob { QueuedHeavyJob(id: id, descriptor: descriptor, enqueuedAt: enqueuedAt) }
    }

    /// How long a declined admission waits before it is re-evaluated without a wake.
    static let reevaluateSeconds = 0.25

    private let condition = NSCondition()
    private var jobs: [Job] = []
    private var nextID: UInt64 = 0
    private var running: UInt64?
    private var stopped = false
    private var thread: Thread?
    let policy: (any HeavyAdmissionPolicy)?
    /// ADR-091: told when the policy wakes the lane (pressure, a hold or an estimate changed) and
    /// when a job's task is cancelled, so a running job that waits for memory re-checks at once.
    private let notify: (@Sendable () -> Void)?

    init(name: String, policy: (any HeavyAdmissionPolicy)? = nil, notify: (@Sendable () -> Void)? = nil) {
        self.policy = policy
        self.notify = notify
        let thread = Thread { [weak self] in self?.loop() }
        thread.name = name
        thread.qualityOfService = .userInitiated
        thread.stackSize = 8 << 20
        self.thread = thread
        policy?.attachLane { [weak self] in self?.wake() }
        thread.start()
    }

    /// Runs `work` on the lane. Task cancellation before the job starts removes it and
    /// throws `cancelled`; after it starts, `work` observes `isCancelled` at its own safe
    /// points (between bands). `isCancelled` also turns true when the policy asks the job to
    /// yield (critical pressure on prefetch and bulk work, S07 brief 2.5). `descriptor` defaults
    /// to the legacy descriptor of `priority`.
    func run<T: Sendable>(
        priority: Int, ticket: LaneTicket? = nil, descriptor: HeavyJobDescriptor? = nil,
        _ work: @escaping @Sendable (_ isCancelled: @Sendable () -> Bool) throws -> T
    ) async throws -> T {
        let flag = Protected(false)
        let grantBox = Protected<ResourceGrant?>(nil)
        let policy = self.policy
        let isCancelled: @Sendable () -> Bool = {
            if flag.withLock({ $0 }) { return true }
            guard let policy, let grant = grantBox.withLock({ $0 }) else { return false }
            return policy.shouldYield(grant)
        }
        let idBox = ticket?.id ?? Protected<UInt64?>(nil)
        let descriptor = descriptor ?? .legacy(priority: priority)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
                let id = enqueue(
                    priority: priority,
                    descriptor: descriptor,
                    work: { grant in
                        grantBox.withLock { $0 = grant }
                        do {
                            if isCancelled() { throw PhotoErrorBridge.cancelled() }
                            continuation.resume(returning: try work(isCancelled))
                            return .completed
                        } catch {
                            continuation.resume(throwing: error)
                            return (error as? PhotoError)?.code == .cancelled ? .cancelled : .failed
                        }
                    },
                    cancelled: { continuation.resume(throwing: PhotoErrorBridge.cancelled()) }
                )
                idBox.withLock { $0 = id }
            }
        } onCancel: {
            flag.withLock { $0 = true }
            if let id = idBox.withLock({ $0 }) { self.cancelPending(id) }
            // A running job waiting for memory (ADR-091) sees the cancel now, not at its next re-check.
            self.notify?()
        }
    }

    private func enqueue(priority: Int, descriptor: HeavyJobDescriptor, work: @escaping (ResourceGrant?) -> HeavyJobOutcome,
                         cancelled: @escaping () -> Void) -> UInt64 {
        condition.lock()
        nextID += 1
        let id = nextID
        var described = policy?.refine(descriptor) ?? descriptor
        described.jobClass = JobClass(priority: priority)
        let job = Job(id: id, priority: priority, descriptor: described, enqueuedAt: MetalRenderContext.now(), work: work, cancelled: cancelled)
        jobs.append(job)
        // Logged under the lane lock (lane, then policy) so `enqueue` precedes its `admit`.
        policy?.enqueued(job.queued)
        condition.signal()
        condition.unlock()
        return id
    }

    /// Re-evaluates a declined admission now (a hold, pressure or estimate changed).
    func wake() {
        condition.lock()
        condition.broadcast()
        condition.unlock()
        notify?()
    }

    /// Raises a job that has not started to `priority` (an active request for a surface a
    /// prefetch job is already waiting to decode). A running job is unaffected.
    func promote(_ ticket: LaneTicket, to priority: Int) {
        guard let id = ticket.id.withLock({ $0 }) else { return }
        condition.lock()
        if let index = jobs.firstIndex(where: { $0.id == id }), jobs[index].priority > priority {
            reclassify(index, to: priority)
        }
        condition.signal()
        condition.unlock()
    }

    /// Sets a queued job's priority and class and tells the policy when the class changed (under the
    /// lane lock: lane, then policy, as for `enqueued`), so its queue and log match the lane's.
    private func reclassify(_ index: Int, to priority: Int) {
        let previous = jobs[index].descriptor.jobClass
        jobs[index].priority = priority
        jobs[index].descriptor.jobClass = JobClass(priority: priority)
        if jobs[index].descriptor.jobClass != previous {
            policy?.reclassified(jobs[index].queued, from: previous, now: MetalRenderContext.now())
        }
    }

    /// Lowers a queued (not yet started) job's priority: an abandoned active decode yields to
    /// the new active photo's work but still completes for the cache (S04 review).
    func demote(_ ticket: LaneTicket, to priority: Int) {
        guard let id = ticket.id.withLock({ $0 }) else { return }
        condition.lock()
        if let index = jobs.firstIndex(where: { $0.id == id }), jobs[index].priority < priority {
            reclassify(index, to: priority)
        }
        condition.unlock()
    }

    /// Removes a job that has not started; its continuation receives `cancelled`.
    private func cancelPending(_ id: UInt64) {
        condition.lock()
        let index = jobs.firstIndex { $0.id == id }
        let job = index.map { jobs.remove(at: $0) }
        if let job { policy?.removedBeforeStart(job.queued, reason: "cancelled", now: MetalRenderContext.now()) }
        condition.signal()
        condition.unlock()
        job?.cancelled()
    }

    /// Jobs waiting (not running) at each priority, for evidence.
    var pendingCount: Int {
        condition.lock()
        defer { condition.unlock() }
        return jobs.count
    }

    /// Lets the thread exit once no job is waiting (tests; the app's lane lives forever).
    func stop() {
        condition.lock()
        stopped = true
        condition.broadcast()
        condition.unlock()
    }

    /// The S04 rule: lowest priority value first; FIFO (lowest ID) within a priority.
    static func legacyChoice(_ jobs: [(priority: Int, id: UInt64)]) -> Int? {
        jobs.indices.min { (jobs[$0].priority, jobs[$0].id) < (jobs[$1].priority, jobs[$1].id) }
    }

    private func loop() {
        while true {
            condition.lock()
            var chosen: (job: Job, grant: ResourceGrant?)?
            var dropped: [Job] = []
            selection: while true {
                if jobs.isEmpty {
                    if stopped { break selection }
                    condition.wait()
                    continue
                }
                guard let policy else {
                    let index = Self.legacyChoice(jobs.map { ($0.priority, $0.id) })!
                    chosen = (jobs.remove(at: index), nil)
                    break selection
                }
                let context = policy.currentContext()
                switch policy.select(jobs.map(\.queued), running: nil, context: context) {
                case .admit(let id, let reason):
                    guard let index = jobs.firstIndex(where: { $0.id == id }) else { continue }
                    let job = jobs.remove(at: index)
                    chosen = (job, policy.grant(job.queued, reason: reason, context: context))
                    break selection
                case .drop(let id, let reason):
                    guard let index = jobs.firstIndex(where: { $0.id == id }) else { continue }
                    let job = jobs.remove(at: index)
                    policy.removedBeforeStart(job.queued, reason: reason.rawValue, now: context.now)
                    dropped.append(job)
                    // Callers are resumed outside the lock.
                    if !dropped.isEmpty { break selection }
                case .wait:
                    _ = condition.wait(until: Date(timeIntervalSinceNow: Self.reevaluateSeconds))
                }
            }
            if let chosen { running = chosen.job.id }
            let exit = chosen == nil && dropped.isEmpty && jobs.isEmpty && stopped
            condition.unlock()
            for job in dropped { job.cancelled() }
            if exit { return }
            guard let chosen else { continue }
            let outcome = autoreleasepool { chosen.job.work(chosen.grant) }
            if let grant = chosen.grant { policy?.complete(grant, outcome: outcome, now: MetalRenderContext.now()) }
            condition.lock()
            running = nil
            condition.unlock()
        }
    }
}

/// The identity of one lane job, so a caller can promote it before it starts.
final class LaneTicket: Sendable {
    let id = Protected<UInt64?>(nil)
}

/// Typed errors for the imaging layer (document 26: closed code list).
enum PhotoErrorBridge {
    static func cancelled() -> PhotoError {
        PhotoError(.cancelled, safeDiagnostic: "imaging work was cancelled")
    }
}
