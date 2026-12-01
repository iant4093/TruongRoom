import Foundation

/// Int64 ordering values (document 26, item 2). Wall-clock time never orders edits.

/// The sequence number of one accepted catalog command. Always greater than zero.
public struct CommandSequence: Hashable, Comparable, Sendable, CustomStringConvertible {
    public let rawValue: Int64

    public init(_ rawValue: Int64) throws(PhotoError) {
        guard rawValue > 0 else {
            throw PhotoError(.invalidInput, safeDiagnostic: "command sequence must be > 0, got \(rawValue)")
        }
        self.rawValue = rawValue
    }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    public var description: String { String(rawValue) }
}

/// The catalog's last committed command sequence (`catalog_info.committed_sequence`).
/// Zero for a catalog with no commands.
public struct CatalogSequence: Hashable, Comparable, Sendable, CustomStringConvertible {
    public static let initial = CatalogSequence(unchecked: 0)

    public let rawValue: Int64

    public init(_ rawValue: Int64) throws(PhotoError) {
        guard rawValue >= 0 else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "committed sequence must be >= 0, got \(rawValue)")
        }
        self.rawValue = rawValue
    }

    private init(unchecked rawValue: Int64) {
        self.rawValue = rawValue
    }

    /// The sequence the next command receives. Overflow is an integrity failure.
    public func nextCommandSequence() throws(PhotoError) -> CommandSequence {
        let (next, overflow) = rawValue.addingReportingOverflow(1)
        guard !overflow else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "catalog command sequence overflow")
        }
        return try CommandSequence(next)
    }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    public var description: String { String(rawValue) }
}

/// Per-variant compare-and-advance generation (document 26; document 30).
public struct VariantGeneration: Hashable, Comparable, Sendable, CustomStringConvertible {
    public static let initial = VariantGeneration(unchecked: 0)

    public let rawValue: Int64

    public init(_ rawValue: Int64) throws(PhotoError) {
        guard rawValue >= 0 else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "variant generation must be >= 0, got \(rawValue)")
        }
        self.rawValue = rawValue
    }

    private init(unchecked rawValue: Int64) {
        self.rawValue = rawValue
    }

    public func next() throws(PhotoError) -> VariantGeneration {
        let (next, overflow) = rawValue.addingReportingOverflow(1)
        guard !overflow else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "variant generation overflow")
        }
        return VariantGeneration(unchecked: next)
    }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    public var description: String { String(rawValue) }
}
