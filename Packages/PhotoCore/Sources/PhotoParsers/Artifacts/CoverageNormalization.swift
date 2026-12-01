/// Explicit, versioned normalization of producer coverage into the PEALPHA domain (ADR-042
/// item 4). Vision's scaled person-instance masks overshoot [0, 1] (observed −0.42…1.27 in the
/// Q07.R15 lab), and the writer refuses out-of-range values, so every producer applies a named
/// normalization and records its ID and version in the manifest. Changing the arithmetic needs
/// a new version: old artifacts keep the meaning they were written with.
public enum CoverageNormalization: Sendable, Hashable {
    /// `clamp-unit` v1: NaN → +0, below 0 → +0, above 1 (including +∞) → 1; −0 and values in
    /// [0, 1] are kept bit for bit.
    case clampUnitV1

    public var id: String {
        switch self {
        case .clampUnitV1: "clamp-unit"
        }
    }

    public var version: Int {
        switch self {
        case .clampUnitV1: 1
        }
    }

    @inline(__always) public func apply(_ value: Float) -> Float {
        switch self {
        case .clampUnitV1:
            if value.isNaN || value < 0 { return 0 }
            if value > 1 { return 1 }
            return value
        }
    }

    /// Normalizes in place and returns how many values changed (evidence for the producer).
    @discardableResult
    public func apply(to values: inout [Float]) -> Int {
        var changed = 0
        for index in values.indices {
            let normalized = apply(values[index])
            if normalized.bitPattern != values[index].bitPattern {
                values[index] = normalized
                changed += 1
            }
        }
        return changed
    }

    /// The registry (orchestrator ruling 2026-10-01: only clamp-unit v1); nil for anything else.
    public init?(id: String, version: Int) {
        switch (Array(id.utf8), version) {
        case (Array("clamp-unit".utf8), 1): self = .clampUnitV1
        default: return nil
        }
    }
}
