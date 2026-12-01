import Foundation
import os
import PhotoContracts

/// Pause-only fault barriers for the S05 crash qualification (brief section 5.2, C5-6;
/// documents 14/35). They exist **only** in a launch under the UI-test guard
/// (`-TRPreferencesSuite app.truongroom.TruongRoom.uitest-<run>`, which also creates the frame
/// ledger) that names barriers explicitly:
///
///     -TRFaultBarrier E2[,E3…]   which barriers are armed
///     -TRFaultBarrierHold <s>    how long the calling thread sleeps (default 8, at most 10; at most
///                                120 for the S05b backup/migration barriers BK1–BK9 and MG1, which
///                                pause a background worker, never an edit's writer or the main
///                                thread, so RU-3 can edit while a backup is held at BK3)
///     -TRFaultBarrierCount <n>   how many times each fires (default 1)
///
/// Reaching an armed barrier appends a `barrier` record to the uitest frame ledger, flushes it,
/// then sleeps the calling thread (never the main thread: every barrier sits on the committer,
/// the catalog writer or the session actor) so the independent probe can SIGKILL the app
/// exactly there (`kill-at-barrier`). Barriers never change state; without a kill the app
/// continues normally (`barrierReleased`). Random kills use no barrier.
final class UITestFaultBarriers: FaultBarrierHook {
    let armed: Set<FaultBarrier>
    let holdSeconds: Double
    private let ledger: FrameLedger
    private let remaining: OSAllocatedUnfairLock<[FaultBarrier: Int]>

    /// The requested hold before the per-barrier cap.
    let requestedHoldSeconds: Double

    init(armed: Set<FaultBarrier>, holdSeconds: Double, count: Int, ledger: FrameLedger) {
        self.armed = armed
        requestedHoldSeconds = max(holdSeconds, 0)
        self.holdSeconds = min(max(holdSeconds, 0), 10)
        self.ledger = ledger
        remaining = OSAllocatedUnfairLock(initialState: Dictionary(uniqueKeysWithValues: armed.map { ($0, max(1, count)) }))
    }

    /// The barriers of this launch, or nil (no UI-test guard, no ledger or none named).
    /// `defaults`: tests only; a launch reads its own arguments (B1-A review item 9).
    static func fromLaunchArguments(uiTestSuite: String?, ledger: FrameLedger?, defaults: UserDefaults? = nil) -> UITestFaultBarriers? {
        let defaults = LaunchArguments.of(defaults)
        guard uiTestSuite != nil, let ledger, let list = defaults.string(forKey: "TRFaultBarrier") else { return nil }
        let armed = Set(list.split(separator: ",").compactMap { FaultBarrier(rawValue: $0.trimmingCharacters(in: .whitespaces).uppercased()) })
        guard !armed.isEmpty else { return nil }
        let hold = defaults.object(forKey: "TRFaultBarrierHold") == nil ? 8 : defaults.double(forKey: "TRFaultBarrierHold")
        let count = defaults.object(forKey: "TRFaultBarrierCount") == nil ? 1 : defaults.integer(forKey: "TRFaultBarrierCount")
        return UITestFaultBarriers(armed: armed, holdSeconds: hold, count: count, ledger: ledger)
    }

    func reach(_ barrier: FaultBarrier) {
        guard armed.contains(barrier) else { return }
        let fire = remaining.withLock { counts -> Bool in
            guard let left = counts[barrier], left > 0 else { return false }
            counts[barrier] = left - 1
            return true
        }
        guard fire else { return }
        let hold = barrier.isBackgroundBarrier ? min(requestedHoldSeconds, 120) : holdSeconds
        ledger.record("barrier", ["id": barrier.rawValue, "pid": Int(getpid()), "holdSeconds": hold,
                                  "mainThread": Thread.isMainThread])
        ledger.flush()
        Thread.sleep(forTimeInterval: hold)
        ledger.record("barrierReleased", ["id": barrier.rawValue])
    }
}
