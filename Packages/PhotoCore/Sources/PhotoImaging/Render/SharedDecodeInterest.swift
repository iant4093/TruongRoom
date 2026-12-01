import Foundation
import PhotoContracts

/// Who is still waiting for one shared in-flight fit decode (S08 pre-build review, phase-2 item 1).
///
/// Several callers can wait for the same decode (the same source and decode configuration): the
/// active photo's render, a prefetch, an undo and a redo of the same white balance. A caller that
/// stops waiting must never fail the others:
/// - while another caller waits, the decode goes on, at the most urgent remaining priority;
/// - when the last caller leaves, a prefetch or a superseded provider-override decode is given up
///   (cancelled), and an abandoned active decode still fills the cache at prefetch priority, as
///   before (S04 review).
struct SharedDecodeInterest: Sendable, Hashable {
    private(set) var waiters: [DecodePriority: Int] = [:]

    /// Callers waiting now.
    var count: Int { waiters.values.reduce(0, +) }
    /// The most urgent priority among the callers waiting now.
    var mostUrgent: DecodePriority? { waiters.keys.min() }

    mutating func join(_ priority: DecodePriority) {
        waiters[priority, default: 0] += 1
    }

    enum Leave: Sendable, Hashable {
        /// Others still wait. `demoteTo`: their most urgent priority when it is less urgent than
        /// the decode's current one (nil: nothing changes).
        case kept(demoteTo: DecodePriority?)
        /// Nobody waits and the work is given up: cancel the decode.
        case abandon
        /// Nobody waits, but the decode still fills the cache, at prefetch priority.
        case demoteToPrefetch
    }

    /// A caller that joined with `priority` stops waiting. `givesUpWhenAlone`: that caller's work
    /// is not worth finishing for the cache (a prefetch, or a provider override that was
    /// superseded). `current`: the decode's priority now.
    mutating func leave(_ priority: DecodePriority, givesUpWhenAlone: Bool, current: DecodePriority) -> Leave {
        if let waiting = waiters[priority] {
            waiters[priority] = waiting > 1 ? waiting - 1 : nil
        }
        if let remaining = mostUrgent {
            return .kept(demoteTo: remaining > current ? remaining : nil)
        }
        return givesUpWhenAlone ? .abandon : .demoteToPrefetch
    }
}
