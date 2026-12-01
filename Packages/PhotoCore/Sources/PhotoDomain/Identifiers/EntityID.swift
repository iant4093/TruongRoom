import Foundation

/// Phantom kind of an ``EntityID``. Distinct kinds make an asset ID unusable where a
/// variant ID is expected.
public protocol EntityKind: Sendable {
    static var kindName: String { get }
}

public enum CatalogKind: EntityKind { public static let kindName = "catalog" }
public enum AssetKind: EntityKind { public static let kindName = "asset" }
public enum VariantKind: EntityKind { public static let kindName = "variant" }
public enum RevisionKind: EntityKind { public static let kindName = "revision" }
public enum CommandKind: EntityKind { public static let kindName = "command" }
public enum HistoryEventKind: EntityKind { public static let kindName = "event" }
public enum OperationKind: EntityKind { public static let kindName = "operation" }
public enum SourceRootKind: EntityKind { public static let kindName = "source root" }
public enum AssetLocationKind: EntityKind { public static let kindName = "asset location" }
public enum JobKind: EntityKind { public static let kindName = "job" }
public enum SnapshotKind: EntityKind { public static let kindName = "snapshot" }
public enum GestureKind: EntityKind { public static let kindName = "gesture" }
public enum BatchEntityKind: EntityKind { public static let kindName = "batch" }

public typealias CatalogID = EntityID<CatalogKind>
public typealias AssetID = EntityID<AssetKind>
public typealias VariantID = EntityID<VariantKind>
public typealias RevisionID = EntityID<RevisionKind>
public typealias CommandID = EntityID<CommandKind>
public typealias HistoryEventID = EntityID<HistoryEventKind>
/// Identifies one attempt of a user-visible operation in errors and diagnostics.
public typealias OperationID = EntityID<OperationKind>
/// A user-chosen folder (import source or Copy destination) held by one bookmark (S03, C-3).
public typealias SourceRootID = EntityID<SourceRootKind>
public typealias AssetLocationID = EntityID<AssetLocationKind>
/// A persisted job (S03: import; S06/S07 add other kinds).
public typealias JobID = EntityID<JobKind>
/// A named snapshot of one variant's revision (S05; the panel arrives with S20).
public typealias SnapshotID = EntityID<SnapshotKind>
/// One slider gesture: its recovery checkpoints are keyed by it (S05, `recovery_checkpoints`).
public typealias GestureID = EntityID<GestureKind>
/// A batch command over a frozen target list (S05a: flags, ratings and labels), and the
/// Library undo/redo batches that act on it (`batches`, migration v4).
public typealias BatchID = EntityID<BatchEntityKind>

/// A UUID identity stored as exactly 16 bytes in RFC 4122 network byte order
/// (document 26, item 1; document 30).
///
/// - The byte order is the UUID's textual order: `00112233-4455-6677-8899-aabbccddeeff`
///   is stored as `00 11 22 33 … ee ff`. It is never a native-endian integer layout
///   (a mixed-endian "GUID" encoder would store `33 22 11 00 55 44 77 66 …`).
/// - The display form is the lowercase hyphenated string.
/// - New IDs are random (version 4). No ordering is ever derived from an ID or a time.
public struct EntityID<Kind: EntityKind>: Hashable, Sendable, CustomStringConvertible, Codable {
    public static var byteCount: Int { 16 }

    public let uuid: UUID

    /// A new random (version 4) identifier.
    public init() {
        uuid = UUID()
    }

    public init(uuid: UUID) {
        self.uuid = uuid
    }

    /// Decodes exactly 16 network-order bytes. Any other length is `invalidInput`.
    public init(networkOrderBytes bytes: some Collection<UInt8>) throws(PhotoError) {
        guard bytes.count == Self.byteCount else {
            throw PhotoError(
                .invalidInput,
                safeDiagnostic: "\(Kind.kindName) ID must be \(Self.byteCount) bytes, got \(bytes.count)"
            )
        }
        let b = Array(bytes)
        uuid = UUID(uuid: (
            b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
            b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]
        ))
    }

    /// Parses the hyphenated 36-character form (either letter case).
    public init(string: String) throws(PhotoError) {
        guard string.utf8.count == 36, let uuid = UUID(uuidString: string) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "malformed \(Kind.kindName) ID string")
        }
        self.uuid = uuid
    }

    /// The 16 bytes in network (RFC 4122) order.
    public var networkOrderBytes: [UInt8] {
        withUnsafeBytes(of: uuid.uuid) { Array($0) }
    }

    /// Lowercase hyphenated form (Foundation's `uuidString` is uppercase).
    public var description: String {
        uuid.uuidString.lowercased()
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard text.utf8.count == 36, let uuid = UUID(uuidString: text) else {
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "malformed \(Kind.kindName) ID string"
            )
        }
        self.uuid = uuid
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}
