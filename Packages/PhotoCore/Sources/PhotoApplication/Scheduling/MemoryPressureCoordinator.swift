import Foundation
import os
import PhotoContracts
import PhotoDomain

/// The one memory-pressure source of the app (S07 brief 2.5). It replaces the two
/// `DispatchSource`s S04 had (Develop and the thumbnail loader) and merges:
///
/// - the **OS** level (one `DispatchSource.makeMemoryPressureSource`, wired by AppMac);
/// - a **soft** level from the physical footprint: `warning` above 2.5 GiB, `critical` above
///   2.9 GiB (budget 3 GiB; ADR-106: the same fractions of the 8 GiB editing budget, ``Thresholds/scaled(_:)``);
/// - a **simulated** level (UI-test launches only; ADR-044 item 3: in-app, labeled simulated; the
///   system-wide `memory_pressure` tool is never used).
///
/// The effective level rises at once and falls with hysteresis: a lower level is taken only after
/// 2 s continuously at or below it, and `normal` additionally needs the footprint below 2.25 GiB
/// (otherwise the level steps down to `warning` only).
public final class MemoryPressureCoordinator: Sendable {
    public struct Thresholds: Sendable, Hashable {
        public var warningBytes: Int
        public var criticalBytes: Int
        public var normalBelowBytes: Int
        public var hysteresisSeconds: Double

        public init(warningBytes: Int = Thresholds.scaled(ExportLimits.editingMemoryBudgetBytes).warningBytes,
                    criticalBytes: Int = Thresholds.scaled(ExportLimits.editingMemoryBudgetBytes).criticalBytes,
                    normalBelowBytes: Int = Thresholds.scaled(ExportLimits.editingMemoryBudgetBytes).normalBelowBytes,
                    hysteresisSeconds: Double = 2.0) {
            self.warningBytes = warningBytes
            self.criticalBytes = criticalBytes
            self.normalBelowBytes = normalBelowBytes
            self.hysteresisSeconds = hysteresisSeconds
        }

        /// The soft levels as the same fractions of an editing budget as S07 set them for 3 GiB
        /// (warning 2.5/3, critical 2.9/3, normal below 2.25/3). ADR-106: the default budget is
        /// 8 GiB (about 6.67, 7.73 and 6.0 GiB); `scaled(3 << 30)` gives S07's own figures.
        public static func scaled(_ budget: Int) -> (warningBytes: Int, criticalBytes: Int, normalBelowBytes: Int) {
            (budget / 6 * 5, budget / 30 * 29, budget / 4 * 3)
        }
    }

    /// One change of the effective level.
    public struct Change: Sendable, Hashable {
        public let previous: MemoryPressureLevel
        public let effective: MemoryPressureLevel
        public let os: MemoryPressureLevel
        public let soft: MemoryPressureLevel
        public let simulated: MemoryPressureLevel?
        public let footprintBytes: Int
        public let at: TimeInterval
        /// True when the simulated level is what raised (or held) the effective level.
        public var isSimulated: Bool { (simulated ?? .normal) >= effective && effective > max(os, soft) }
    }

    public struct Snapshot: Sendable, Hashable, Encodable {
        public let os: MemoryPressureLevel
        public let soft: MemoryPressureLevel
        public let simulated: MemoryPressureLevel?
        public let effective: MemoryPressureLevel
    }

    private struct State {
        var os: MemoryPressureLevel = .normal
        var soft: MemoryPressureLevel = .normal
        var simulated: MemoryPressureLevel?
        var effective: MemoryPressureLevel = .normal
        var lowerSince: TimeInterval?
        var lowerTarget: MemoryPressureLevel?
        var footprint = 0
        var observers: [UUID: @Sendable (Change) -> Void] = [:]
        /// Soft thresholds in force instead of the default ones (an export item's 5 GiB budget).
        var override: Thresholds?
    }

    public let thresholds: Thresholds
    private let clock: @Sendable () -> TimeInterval
    private let state = LockedState(State())

    public init(thresholds: Thresholds = Thresholds(), clock: @escaping @Sendable () -> TimeInterval = SchedulerClock.now) {
        self.thresholds = thresholds
        self.clock = clock
    }

    public var effective: MemoryPressureLevel { state.withLock { $0.effective } }

    public func snapshot() -> Snapshot {
        state.withLock { Snapshot(os: $0.os, soft: $0.soft, simulated: $0.simulated, effective: $0.effective) }
    }

    /// Observers run on the thread that caused the change, outside the lock; they must hop to
    /// their own executor for anything slow.
    @discardableResult
    public func addObserver(_ handler: @escaping @Sendable (Change) -> Void) -> UUID {
        let id = UUID()
        state.withLock { $0.observers[id] = handler }
        return id
    }

    public func removeObserver(_ id: UUID) {
        state.withLock { _ = $0.observers.removeValue(forKey: id) }
    }

    /// The OS memory-pressure source fired (`.normal`, `.warning` or `.critical`).
    public func osEvent(_ level: MemoryPressureLevel) {
        evaluate { $0.os = level }
    }

    /// UI-test launches only (the composition root never exposes it otherwise): a labeled
    /// simulated level; `nil` or `.normal` clears it (the fall still takes the hysteresis).
    public func simulate(_ level: MemoryPressureLevel?) {
        evaluate { $0.simulated = (level == .normal) ? nil : level }
    }

    /// A footprint sample (the scheduler's 4 Hz sampler); also advances the hysteresis clock.
    public func observeFootprint(_ bytes: Int) {
        evaluate { $0.footprint = bytes }
    }

    /// While one export item holds the heavy lease its budget is 5 GiB (ADR-079 item 2), so the
    /// soft level is judged against that budget; `nil` restores the 3 GiB thresholds. The OS level
    /// and the simulated level are unaffected.
    public func setSoftThresholdOverride(_ thresholds: Thresholds?) {
        evaluate { $0.override = thresholds }
    }

    /// Soft thresholds for a budget of `budgetBytes`: warning 512 MiB under it, critical 100 MiB
    /// under it, back to normal 1 GiB under it (the default set is 2.5 / 2.9 / 2.25 GiB of 3 GiB).
    public static func softThresholds(budgetBytes: Int, hysteresisSeconds: Double = 2.0) -> Thresholds {
        Thresholds(warningBytes: budgetBytes - (512 << 20), criticalBytes: budgetBytes - (100 << 20),
                   normalBelowBytes: budgetBytes - (1 << 30), hysteresisSeconds: hysteresisSeconds)
    }

    private func softLevel(_ footprint: Int, _ thresholds: Thresholds) -> MemoryPressureLevel {
        if footprint > thresholds.criticalBytes { return .critical }
        if footprint > thresholds.warningBytes { return .warning }
        return .normal
    }

    private func evaluate(_ mutate: (inout State) -> Void) {
        let now = clock()
        let (change, observers): (Change?, [@Sendable (Change) -> Void]) = state.withLock { state in
            mutate(&state)
            let thresholds = state.override ?? self.thresholds
            state.soft = softLevel(state.footprint, thresholds)
            let raw = max(state.os, state.soft, state.simulated ?? .normal)
            let previous = state.effective
            var changed = false
            if raw > state.effective {
                state.effective = raw
                state.lowerSince = nil
                state.lowerTarget = nil
                changed = true
            } else if raw < state.effective {
                // `normal` needs OS normal and the footprint under 2.25 GiB; otherwise step to warning.
                var target = raw
                if target == .normal, state.footprint >= thresholds.normalBelowBytes { target = .warning }
                if target < state.effective {
                    // The 2 s window runs while the level stays below the effective one; the level
                    // taken at its end is the highest seen during the window (conservative).
                    if state.lowerSince == nil {
                        state.lowerSince = now
                        state.lowerTarget = target
                    } else {
                        state.lowerTarget = max(state.lowerTarget ?? target, target)
                    }
                    if let since = state.lowerSince, now - since >= thresholds.hysteresisSeconds, let lower = state.lowerTarget {
                        state.effective = lower
                        state.lowerSince = nil
                        state.lowerTarget = nil
                        changed = true
                    }
                } else {
                    state.lowerSince = nil
                    state.lowerTarget = nil
                }
            } else {
                state.lowerSince = nil
                state.lowerTarget = nil
            }
            guard changed else { return (nil, []) }
            let change = Change(previous: previous, effective: state.effective, os: state.os, soft: state.soft, simulated: state.simulated,
                                footprintBytes: state.footprint, at: now)
            return (change, Array(state.observers.values))
        }
        guard let change else { return }
        for observer in observers { observer(change) }
    }
}
