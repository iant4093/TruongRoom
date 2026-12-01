import Foundation

/// Independent unsigned version numbers (document 26, item 3; document 30, "Version and
/// validation rules"). Each kind is a distinct type so a recipe version can never be
/// compared with a catalog schema version.
public protocol VersionKind: Sendable {
    static var kindName: String { get }
}

public enum CatalogSchemaVersionKind: VersionKind { public static let kindName = "catalog schema" }
public enum RecipeSchemaVersionKind: VersionKind { public static let kindName = "recipe schema" }
public enum GraphVersionKind: VersionKind { public static let kindName = "graph" }
public enum ArtifactContainerVersionKind: VersionKind { public static let kindName = "artifact container" }
public enum OperationAlgorithmVersionKind: VersionKind { public static let kindName = "operation algorithm" }

public typealias CatalogSchemaVersion = Version<CatalogSchemaVersionKind>
public typealias RecipeSchemaVersion = Version<RecipeSchemaVersionKind>
public typealias GraphVersion = Version<GraphVersionKind>
public typealias ArtifactContainerVersion = Version<ArtifactContainerVersionKind>

/// A version number in `1...UInt32.max`. Stored as SQLite INTEGER (signed 64-bit), so the
/// store adapters validate the range when reading (orchestrator decision C-14).
public struct Version<Kind: VersionKind>: Hashable, Comparable, Sendable, CustomStringConvertible {
    public let rawValue: UInt32

    public init(_ rawValue: UInt32) throws(PhotoError) {
        guard rawValue >= 1 else {
            throw PhotoError(.invalidInput, safeDiagnostic: "\(Kind.kindName) version must be >= 1")
        }
        self.rawValue = rawValue
    }

    /// Validates a stored 64-bit integer. Out-of-range stored values are integrity failures.
    public init(stored value: Int64) throws(PhotoError) {
        guard value >= 1, value <= Int64(UInt32.max) else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "stored \(Kind.kindName) version \(value) out of range")
        }
        self.rawValue = UInt32(value)
    }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    public var description: String { String(rawValue) }
}

/// The versioned algorithm of one named operation (document 26, item 3).
public struct OperationAlgorithmVersion: Hashable, Sendable {
    public let operation: String
    public let version: Version<OperationAlgorithmVersionKind>

    public init(operation: String, version: Version<OperationAlgorithmVersionKind>) throws(PhotoError) {
        guard !operation.isEmpty, operation.utf8.count <= 128 else {
            throw PhotoError(.invalidInput, safeDiagnostic: "operation name must be 1...128 UTF-8 bytes")
        }
        self.operation = operation
        self.version = version
    }
}

/// A registry of the versions this build can read and write. "The reader accepts only
/// explicitly registered versions" (document 30): anything else is unsupported, never an
/// attempted downgrade.
public struct VersionSupport<Kind: VersionKind>: Sendable, Hashable {
    public let readable: Set<Version<Kind>>
    public let writable: Set<Version<Kind>>

    /// `writable` must be a subset of `readable`.
    public init(readable: Set<Version<Kind>>, writable: Set<Version<Kind>>) {
        precondition(writable.isSubset(of: readable), "writable versions must also be readable")
        self.readable = readable
        self.writable = writable
    }

    public var newestReadable: Version<Kind>? { readable.max() }
    public var newestWritable: Version<Kind>? { writable.max() }

    public func canRead(_ version: Version<Kind>) -> Bool { readable.contains(version) }
    public func canWrite(_ version: Version<Kind>) -> Bool { writable.contains(version) }
}
