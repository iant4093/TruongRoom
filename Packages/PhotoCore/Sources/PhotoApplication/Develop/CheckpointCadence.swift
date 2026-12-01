import Foundation

/// When a gesture's recovery checkpoint is due (S05 brief section 2.4; document 12: "Debounce
/// must have a maximum wait: constant editing must not postpone autosave forever").
///
/// - The first checkpoint is due **1 s after the gesture began**: a short drag needs none.
/// - After that, one is due **≥1 s after the previous write** whenever the value changed since
///   that write. A timer drives it, not a debounce, so constant motion still checkpoints.
/// - One slot per gesture, latest value wins: a write in flight is never queued behind;
///   the next due write takes whatever value is newest then.
///
/// Pure value logic with an explicit clock (seconds), tested deterministically (T18). The
/// interval is an initial target to measure, not a guarantee (document 26).
public struct CheckpointCadence: Sendable, Hashable {
    public static let firstDelay: Double = 1.0
    public static let interval: Double = 1.0

    public let startedAt: Double
    public private(set) var lastWriteAt: Double?
    /// Bumped by every value change.
    public private(set) var valueVersion = 0
    /// The value version the last write carried.
    public private(set) var writtenVersion = 0
    public private(set) var writeInFlight = false
    public private(set) var writes = 0

    public init(startedAt: Double) {
        self.startedAt = startedAt
    }

    public mutating func valueChanged() {
        valueVersion += 1
    }

    /// The time the next write is due, or nil when nothing new needs writing.
    public var nextDue: Double? {
        guard valueVersion > writtenVersion, !writeInFlight else { return nil }
        guard let lastWriteAt else { return startedAt + Self.firstDelay }
        return lastWriteAt + Self.interval
    }

    public func isDue(at now: Double) -> Bool {
        guard let due = nextDue else { return false }
        return now >= due
    }

    /// Starts a write of the current value at `now`; returns the version it carries.
    public mutating func beginWrite(at now: Double) -> Int {
        writeInFlight = true
        lastWriteAt = now
        writes += 1
        return valueVersion
    }

    /// The write carrying `version` finished (written, superseded or skipped).
    public mutating func endWrite(version: Int) {
        writeInFlight = false
        writtenVersion = max(writtenVersion, version)
    }
}
