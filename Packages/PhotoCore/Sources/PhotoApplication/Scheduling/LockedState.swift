import Foundation
import os

/// Mutable state guarded by an unfair lock (the scheduling objects are called from the heavy lane
/// thread, file-lane queues and the main actor). `@unchecked Sendable`: every access goes through
/// `withLock`, whose body never lets a reference to the state escape.
final class LockedState<State>: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private var state: State

    init(_ state: State) {
        self.state = state
    }

    func withLock<Result>(_ body: (inout State) throws -> Result) rethrows -> Result {
        try lock.withLockUnchecked { _ in try body(&state) }
    }
}
