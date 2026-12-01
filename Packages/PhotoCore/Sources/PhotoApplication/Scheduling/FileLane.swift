import Foundation
import PhotoContracts
import PhotoDomain

/// A serial worker for blocking file and ImageIO calls, instrumented for S07 (document 26: "A
/// dedicated bounded worker executes blocking decode/inference/file calls"). One lane = at most
/// one blocking call at a time, off the main thread and off Swift's cooperative pool.
///
/// The app has **one shared lane F** (`app.truongroom.files`, S07 brief 2.1) for import discovery
/// and items (`io.import`) and export finalize (`io.exportFinalize`, S06 hook I). Other dedicated
/// workers (backup, restore, migration, storage cleanup, export source checks, Develop's light
/// file checks, C7-15) stay separate lanes, each instrumented the same way. Every live lane is
/// listed by ``FileLane/registered()`` for `app-metrics.jsonl` (queue age per class, docs/35:45).
/// Import I/O on lane F never holds the heavy lease (C7-2).
public final class FileLane: Sendable {
    public let label: String
    public let defaultClass: JobClass
    private let queue: DispatchQueue

    private struct State {
        var nextTicket: UInt64 = 0
        var queued: [UInt64: (jobClass: JobClass, enqueuedAt: TimeInterval)] = [:]
        var running: (jobClass: JobClass, startedAt: TimeInterval)?
        var completed = 0
        var maxWaitMs: [JobClass: Double] = [:]
    }

    private let state = LockedState(State())

    public init(label: String, defaultClass: JobClass = .fileOther, qos: DispatchQoS = .utility) {
        self.label = label
        self.defaultClass = defaultClass
        queue = DispatchQueue(label: label, qos: qos)
        FileLane.register(self)
    }

    /// Runs `body` on the lane (FIFO) and returns its result.
    public func run<T: Sendable>(_ jobClass: JobClass? = nil, _ body: @escaping @Sendable () throws -> T) async throws -> T {
        let jobClass = jobClass ?? defaultClass
        let ticket = state.withLock { state -> UInt64 in
            state.nextTicket += 1
            state.queued[state.nextTicket] = (jobClass, SchedulerClock.now())
            return state.nextTicket
        }
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                let started = SchedulerClock.now()
                state.withLock { state in
                    if let entry = state.queued.removeValue(forKey: ticket) {
                        state.maxWaitMs[jobClass] = max(state.maxWaitMs[jobClass] ?? 0, (started - entry.enqueuedAt) * 1000)
                    }
                    state.running = (jobClass, started)
                }
                let result = Result(catching: { try body() })
                state.withLock { state in
                    state.running = nil
                    state.completed += 1
                }
                continuation.resume(with: result)
            }
        }
    }

    public func snapshot(now: TimeInterval = SchedulerClock.now()) -> FileLaneSnapshot {
        state.withLock { state in
            let oldest = state.queued.values.map(\.enqueuedAt).min()
            return FileLaneSnapshot(
                label: label, running: state.running?.jobClass.rawValue, runningAgeMs: state.running.map { (now - $0.startedAt) * 1000 },
                queued: state.queued.count, oldestQueuedAgeMs: oldest.map { (now - $0) * 1000 }, completed: state.completed,
                maxWaitMsByClass: Dictionary(uniqueKeysWithValues: state.maxWaitMs.map { ($0.key.rawValue, $0.value) })
            )
        }
    }

    // MARK: Registry (weak; metrics only)

    private final class WeakLane: @unchecked Sendable {
        weak var lane: FileLane?
        init(_ lane: FileLane) { self.lane = lane }
    }

    private static let registry = LockedState<[WeakLane]>([])

    private static func register(_ lane: FileLane) {
        registry.withLock { lanes in
            lanes.removeAll { $0.lane == nil }
            lanes.append(WeakLane(lane))
        }
    }

    /// Every live lane, for the metrics sampler.
    public static func registered() -> [FileLane] {
        registry.withLock { lanes in lanes.compactMap(\.lane) }
    }
}

/// A file lane bound to one job class (the call sites of a coordinator keep their shape).
public struct FileLaneClient: Sendable {
    public let lane: FileLane
    public let jobClass: JobClass

    public init(lane: FileLane, jobClass: JobClass) {
        self.lane = lane
        self.jobClass = jobClass
    }

    public func run<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await lane.run(jobClass, body)
    }
}
