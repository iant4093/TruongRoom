import Foundation
import PhotoContracts
import PhotoDomain

/// ADR-091 item 3: Develop re-opens a photo whose decode failed for TruongRoom's own memory limit
/// **once**, when the effective memory-pressure level changes back to `normal`. The re-open is
/// armed only when that change can still come: the failure happened while the level was above
/// normal, and this photo was not re-opened automatically since the user opened it. Otherwise
/// nothing is armed and the status says to open the photo again (it never promises a retry that
/// will not come). A user open of a photo (the same or another one) makes the one re-open
/// available again; the automatic re-open itself never does, so the path cannot loop.
public struct MemoryFailureReopen: Sendable, Hashable {
    /// The photo whose re-open is armed (failed for memory above normal, not re-opened yet).
    public private(set) var armed: VariantID?
    /// The photo already re-opened automatically since its last user open.
    public private(set) var reopened: VariantID?

    public init() {}

    /// The user opened `variant` (navigation, or no photo).
    public mutating func userOpened(_ variant: VariantID?) {
        armed = nil
        reopened = nil
    }

    /// The active photo's decode failed for TruongRoom's memory limit while the effective level
    /// was `level`. Returns whether the one re-open is armed (the status may then promise it).
    @discardableResult
    public mutating func failedForMemory(_ variant: VariantID, level: MemoryPressureLevel) -> Bool {
        armed = level != .normal && reopened != variant ? variant : nil
        return armed == variant
    }

    /// Whether `variant`'s re-open is armed.
    public func isArmed(for variant: VariantID?) -> Bool {
        variant != nil && armed == variant
    }

    /// The effective memory-pressure level changed to `level`: true when Develop re-opens
    /// `active` now (at most once per user open).
    public mutating func pressureChanged(_ level: MemoryPressureLevel, active: VariantID?) -> Bool {
        guard level == .normal, let active, armed == active, reopened != active else { return false }
        armed = nil
        reopened = active
        return true
    }
}
