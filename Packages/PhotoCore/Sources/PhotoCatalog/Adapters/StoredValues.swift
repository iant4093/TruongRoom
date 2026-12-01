import Foundation
import GRDB
import PhotoDomain

/// Explicit conversions between domain values and SQLite storage.
///
/// IDs are BLOBs of exactly 16 network-order bytes and digests BLOBs of exactly 32 bytes
/// (document 30). TEXT, NULL or wrong-length values read from the store are integrity
/// failures. GRDB's built-in UUID coding is deliberately not used, because it also
/// accepts TEXT.
enum StoredValues {
    static func blob<Kind>(_ id: EntityID<Kind>) -> DatabaseValue {
        Data(id.networkOrderBytes).databaseValue
    }

    static func blob(_ digest: SHA256Digest) -> DatabaseValue {
        Data(digest.bytes).databaseValue
    }

    static func entityID<Kind>(_ value: DatabaseValue, column: String) throws -> EntityID<Kind> {
        guard case .blob(let data) = value.storage else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "column \(column) is not a BLOB")
        }
        guard data.count == EntityID<Kind>.byteCount else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "column \(column) holds \(data.count) bytes, expected 16")
        }
        do {
            return try EntityID<Kind>(networkOrderBytes: data)
        } catch {
            throw PhotoError(.integrityFailure, safeDiagnostic: "column \(column) is not a valid ID")
        }
    }

    static func digest(_ value: DatabaseValue, column: String) throws -> SHA256Digest {
        guard case .blob(let data) = value.storage, data.count == SHA256Digest.byteCount else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "column \(column) is not a 32-byte BLOB")
        }
        do {
            return try SHA256Digest(bytes: data)
        } catch {
            throw PhotoError(.integrityFailure, safeDiagnostic: "column \(column) is not a valid SHA-256")
        }
    }

    /// NULL → nil; otherwise exactly ``entityID(_:column:)``.
    static func optionalEntityID<Kind>(_ value: DatabaseValue, column: String) throws -> EntityID<Kind>? {
        if value.isNull { return nil }
        return try entityID(value, column: column) as EntityID<Kind>
    }

    /// NULL → nil; otherwise exactly ``digest(_:column:)``.
    static func optionalDigest(_ value: DatabaseValue, column: String) throws -> SHA256Digest? {
        if value.isNull { return nil }
        return try digest(value, column: column)
    }

    static func integer(_ value: DatabaseValue, column: String) throws -> Int64 {
        guard case .int64(let number) = value.storage else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "column \(column) is not an INTEGER")
        }
        return number
    }
}
