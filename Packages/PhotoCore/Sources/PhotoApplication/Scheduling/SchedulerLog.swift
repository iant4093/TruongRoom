import Foundation
import os
import PhotoContracts
import PhotoDomain

/// Seconds since boot on `CLOCK_UPTIME_RAW`: the clock of `NSEvent.timestamp`, the frame ledger,
/// drawable presented times and every S07 log line, so the verifier can align them.
public enum SchedulerClock {
    public static func now() -> TimeInterval { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }
}

/// One line of `scheduler.jsonl` (S07 brief 4.3): every enqueue, admission, decline, completion,
/// cancel request/acknowledgement, hold change and pressure change, with what the verifier needs
/// to recompute the docs/26:66 rule (the queue at the decision, the streak, the oldest user job's
/// age, the footprint and the holds). Paths never appear: jobs are opaque `job8` identities.
public struct SchedulerLogEvent: Sendable, Encodable, Hashable {
    /// One queued job as the decision saw it.
    public struct QueueEntry: Sendable, Encodable, Hashable {
        public let id: UInt64
        public let jobClass: String
        public let ageMs: Double
        public let estimate: Int
        public let observed: Bool

        enum CodingKeys: String, CodingKey {
            case id, ageMs, estimate, observed
            case jobClass = "class"
        }
    }

    public var t: Double
    /// Unix seconds, set by a sink that writes a file (people align runs by it; the verifier by `t`).
    public var wall: Double?
    public var event: String
    public var lane: String = SchedulerLane.heavy.rawValue
    public var id: UInt64?
    public var job8: String?
    public var kind: String?
    public var jobClass: String?
    public var rank: Int?
    public var estimate: Int?
    public var estimateObserved: Bool?
    public var footprint: Int?
    public var reason: String?
    public var streak: Int?
    public var oldestUserJobAgeMs: Double?
    public var waitMs: Double?
    public var runMs: Double?
    public var observedDelta: Int?
    public var pressure: String?
    public var holds: [String]?
    public var queue: [QueueEntry]?
    public var requestKey: String?
    public var noninterruptible: Bool?
    public var simulated: Bool?
    public var outcome: String?
    public var detail: [String: String]?

    public init(t: Double, event: String) {
        self.t = t
        self.event = event
    }

    enum CodingKeys: String, CodingKey {
        case t, wall, event, lane, id, job8, kind, rank, estimate, estimateObserved, footprint, reason, streak, oldestUserJobAgeMs, waitMs,
             runMs, observedDelta, pressure, holds, queue, requestKey, noninterruptible, simulated, outcome, detail
        case jobClass = "class"
    }
}

/// Where scheduler events go (AppMac writes `scheduler.jsonl` under the UI-test guard; tests
/// collect them in memory). Must not block: it is called under the scheduler's lock order.
public protocol SchedulerEventSink: Sendable {
    func record(_ event: SchedulerLogEvent)
}

/// An in-memory sink (tests, the hosted integration checks).
public final class CollectingSchedulerSink: SchedulerEventSink, Sendable {
    private let events = LockedState<[SchedulerLogEvent]>([])

    public init() {}

    public func record(_ event: SchedulerLogEvent) {
        events.withLock { $0.append(event) }
    }

    public var all: [SchedulerLogEvent] { events.withLock { $0 } }

    public func named(_ name: String) -> [SchedulerLogEvent] { all.filter { $0.event == name } }
}

/// Progress of one persisted job for `app-metrics.jsonl` (`jobs[]`, S07 brief 4.2). Counts obey
/// docs/17:35: total = pending + running + succeeded + failed + cancelled (+ skipped for export).
public struct JobProgressSnapshot: Sendable, Hashable, Encodable {
    public let id8: String
    public let kind: String
    public let state: String
    public let total: Int
    public let pending: Int
    public let running: Int
    public let succeeded: Int
    public let failed: Int
    public let cancelled: Int
    public let skipped: Int

    public init(id8: String, kind: String, state: String, total: Int, pending: Int, running: Int, succeeded: Int, failed: Int,
                cancelled: Int, skipped: Int = 0) {
        self.id8 = String(id8.prefix(8))
        self.kind = kind
        self.state = state
        self.total = total
        self.pending = pending
        self.running = running
        self.succeeded = succeeded
        self.failed = failed
        self.cancelled = cancelled
        self.skipped = skipped
    }

    public var reconciles: Bool { total == pending + running + succeeded + failed + cancelled + skipped }

    public static func importJob(_ summary: ImportJobSummary) -> JobProgressSnapshot {
        let counts = summary.counts
        return JobProgressSnapshot(
            id8: summary.jobID.description, kind: "import", state: summary.state.rawValue, total: counts.total, pending: counts.pending,
            running: 0, succeeded: counts.succeeded, failed: counts.failed, cancelled: counts.cancelled
        )
    }

    public static func exportJob(_ summary: ExportJobSummary) -> JobProgressSnapshot {
        let counts = summary.counts
        return JobProgressSnapshot(
            id8: summary.jobID.description, kind: "export", state: summary.state.rawValue, total: counts.total, pending: counts.pending,
            running: counts.promoting, succeeded: counts.succeeded, failed: counts.failed, cancelled: counts.cancelled,
            skipped: counts.skipped
        )
    }
}

/// The heavy lane's state for `app-metrics.jsonl` (`lanes.H`).
public struct HeavyLaneSnapshot: Sendable, Hashable, Encodable {
    public struct Running: Sendable, Hashable, Encodable {
        public let kind: String
        public let jobClass: String
        public let ageMs: Double
        public let estimate: Int
        public let reason: String

        enum CodingKeys: String, CodingKey {
            case kind, ageMs, estimate, reason
            case jobClass = "class"
        }
    }

    public struct Queued: Sendable, Hashable, Encodable {
        public let n: Int
        public let oldestAgeMs: Double
    }

    public let running: Running?
    public let queuedByClass: [String: Queued]
    /// The longest any job of each class waited for admission so far (docs/35:45).
    public let maxWaitMsByClass: [String: Double]
    public let interactiveStreak: Int
    public let holds: [String]
}

/// One file lane's state (`lanes.F`, and every other dedicated blocking worker).
public struct FileLaneSnapshot: Sendable, Hashable, Encodable {
    public let label: String
    public let running: String?
    public let runningAgeMs: Double?
    public let queued: Int
    public let oldestQueuedAgeMs: Double?
    public let completed: Int
    public let maxWaitMsByClass: [String: Double]
}

/// The catalog writer's queue (lane C): S07 measures its age only (C7-11).
public final class CommitQueueGauge: Sendable {
    public static let shared = CommitQueueGauge()

    private struct State {
        var enqueued: [CommandID: TimeInterval] = [:]
        var maxAgeMs: Double = 0
    }

    private let state = LockedState(State())

    public init() {}

    public func enqueued(_ command: CommandID, now: TimeInterval = SchedulerClock.now()) {
        state.withLock { $0.enqueued[command] = now }
    }

    public func finished(_ command: CommandID, now: TimeInterval = SchedulerClock.now()) {
        state.withLock { state in
            if let start = state.enqueued.removeValue(forKey: command) { state.maxAgeMs = max(state.maxAgeMs, (now - start) * 1000) }
        }
    }

    public func reset() {
        state.withLock { $0 = State() }
    }

    /// (queued commands, oldest queue age in ms, worst age so far in ms).
    public func snapshot(now: TimeInterval = SchedulerClock.now()) -> (queued: Int, oldestAgeMs: Double, maxAgeMs: Double) {
        state.withLock { state in
            let oldest = state.enqueued.values.min().map { (now - $0) * 1000 } ?? 0
            return (state.enqueued.count, oldest, state.maxAgeMs)
        }
    }
}

/// The `os_signpost` categories of S07 (brief 4.1). Field values are opaque IDs, never paths.
public enum SchedulerSignposts {
    public static let subsystem = "app.truongroom.TruongRoom"
    public static let scheduler = OSSignposter(subsystem: subsystem, category: "scheduler")
    public static let previews = OSSignposter(subsystem: subsystem, category: "previews")
    public static let catalog = OSSignposter(subsystem: subsystem, category: "catalog")
}
