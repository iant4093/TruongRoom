import Foundation
import PhotoContracts
import PhotoDomain

/// ADR-091 item 2: where an active fit or full-resolution decode waits for memory. The decode
/// waits **on the heavy lane thread** (one decode at a time; never the main actor), blocked on a
/// condition, and re-checks its admission when something may have freed memory:
///
/// - a surface lease is released (the leased set changes, the 100 % surface or a drag session is
///   released, reconstructible caches are evicted);
/// - a large decode finished;
/// - the effective memory-pressure level changed (the engine's `handleMemoryPressure`, and the
///   policy's lane wake);
/// - the job's task was cancelled (a newer open or edit), or its decode was demoted to prefetch;
///
/// and otherwise every `recheckSeconds` (memory that Core Image or Metal returns on its own
/// schedule has no event). Nothing here spins: between wakes the thread sleeps on the condition.
final class MemoryAdmissionWaiter: @unchecked Sendable {
    private let condition = NSCondition()
    private var wakes: UInt64 = 0
    private var sequence: UInt64 = 0
    /// Batch B1-G: one renderer serves Develop, the Library loupe and the Before pane, each with its
    /// own coordinator, so every registered observer is told (one slot let the last one win).
    private var observers: [UUID: @Sendable (MemoryAdmissionWait) -> Void] = [:]

    /// Wakes every waiting decode (they re-check; a wake with nobody waiting costs a lock).
    func wake() {
        condition.lock()
        wakes &+= 1
        condition.broadcast()
        condition.unlock()
    }

    /// The number of wakes so far (a waiter passes it back to `wait(after:until:)`).
    var wakeCount: UInt64 {
        condition.lock()
        defer { condition.unlock() }
        return wakes
    }

    /// Blocks the calling (heavy-lane) thread until a wake newer than `seen`, or until `deadline`
    /// (seconds on `MetalRenderContext.now()`'s clock). Returns the wake count.
    func wait(after seen: UInt64, until deadline: TimeInterval) -> UInt64 {
        condition.lock()
        defer { condition.unlock() }
        while wakes == seen {
            let remaining = deadline - MetalRenderContext.now()
            if remaining <= 0 { break }
            _ = condition.wait(until: Date(timeIntervalSinceNow: remaining))
        }
        return wakes
    }

    func addObserver(_ observer: @escaping @Sendable (MemoryAdmissionWait) -> Void) -> UUID {
        let id = UUID()
        condition.lock()
        observers[id] = observer
        condition.unlock()
        return id
    }

    func removeObserver(_ id: UUID) {
        condition.lock()
        observers[id] = nil
        condition.unlock()
    }

    var observerCount: Int {
        condition.lock()
        defer { condition.unlock() }
        return observers.count
    }

    /// Bytes in use in every malloc zone (`malloc_zone_statistics`, all zones): the live heap. On
    /// macOS 27 the malloc large-block cache keeps freed large blocks counted in the physical
    /// footprint for ~100–160 s (lab diagnosis 2026-10-17), so the refusal diagnostic carries this
    /// beside the footprint to tell a cache-inflated footprint apart. Diagnostic only: admission
    /// decides on the footprint (ADR-091 item 1).
    static func liveHeapBytes() -> Int {
        var statistics = malloc_statistics_t()
        malloc_zone_statistics(nil, &statistics)
        return Int(statistics.size_in_use)
    }

    /// Reports one phase of a wait to every observer (outside the lock), numbered in order.
    func report(_ phase: MemoryAdmissionWait.Phase, sourceHash: SHA256Digest?, footprintBytes: Int, estimateBytes: Int) {
        condition.lock()
        sequence &+= 1
        let event = MemoryAdmissionWait(sourceHash: sourceHash, phase: phase, footprintBytes: footprintBytes,
                                        estimateBytes: estimateBytes, sequence: sequence)
        let observers = Array(self.observers.values)
        condition.unlock()
        for observer in observers { observer(event) }
    }
}
