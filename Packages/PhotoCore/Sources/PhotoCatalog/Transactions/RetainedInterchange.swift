import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import PhotoParsers

/// The one retained-interchange store (`retained_interchange`, migration v13; ADR-075 item 1,
/// batch B1-I): the exact text another application wrote about a photo, kept for a later build.
///
/// | source | role | owner | written by |
/// |---|---|---|---|
/// | `xmpSidecar` | `sidecar` | variant | S22b, the RAW's registration (`import.registerAsset`) |
/// | `lightroomCatalog` | `developSettings`, `metadataPacket` | variant | S23b, `lightroom.import.photo`; S23c copies them to a variant re-created by a merge on relink |
/// | `lightroomCatalog` | `snapshotSettings` | snapshot | S23b, `lightroom.import.snapshot` |
/// | `lightroomCatalog` | `historyStepSettings` (+ `position`) | variant | S23c, only with *Keep full Lightroom history* |
///
/// One shape for all: `compressed` is one zlib stream that inflates to exactly `decoded_length`
/// bytes (at most 8 MiB) whose SHA-256 is `decoded_sha256`. Every insert inflates the bytes first
/// (bounded: the output buffer is exactly the declared length), so nothing is stored unchecked. The
/// rows are append-only. The text is **data**: later consumers (Beta 2 "Apply Lightroom Local
/// Adjustments…", Beta 3 mask regeneration and adaptive presets) read it through the bounded XMP
/// and Lua-table readers; nothing in it is ever executed, and nothing is written back to a sidecar
/// or to a Lightroom catalog.
enum RetainedInterchange {
    static let table = "retained_interchange"

    enum Source: String {
        case xmpSidecar
        case lightroomCatalog
    }

    /// The role of a photo's own XMP sidecar (the Lightroom roles are ``LightroomRetainedBytes/Role``'s
    /// raw values and ``historyStepSettings``).
    static let sidecarRole = "sidecar"
    static let historyStepSettingsRole = "historyStepSettings"

    /// 8 MiB: the bound of both bounded readers (XMP sidecars and Lua tables).
    static let maximumDecodedLength = 8 << 20
    static let maximumCompressedLength = 16 << 20

    static func isPresent(_ db: Database) throws -> Bool {
        try db.tableExists(table)
    }

    /// Inserts one row after checking that `compressed` is a zlib stream of exactly
    /// `decodedLength` bytes with that SHA-256.
    static func insert(
        _ db: Database, owner: UUID, source: Source, role: String, position: Int, compressed: Data, decodedSHA256: SHA256Digest,
        decodedLength: Int, command: CommandID, what: String
    ) throws {
        guard decodedLength >= 1, decodedLength <= maximumDecodedLength, compressed.count >= 8, compressed.count <= maximumCompressedLength,
              position >= 0
        else {
            throw PhotoError(.invalidInput, commandID: command, safeDiagnostic: "\(what) are out of bounds")
        }
        _ = try inflate(compressed, decodedLength: decodedLength, expected: decodedSHA256, command: command, what: what)
        try db.execute(
            sql: """
                INSERT INTO \(table)(owner_id, role, position, source, compressed, decoded_sha256, decoded_length, command_id)
                VALUES(?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                StoredValues.blob(LightroomImportID(uuid: owner)), role, Int64(position), source.rawValue, compressed, StoredValues.blob(decodedSHA256),
                decodedLength, StoredValues.blob(command),
            ]
        )
    }

    /// Lightroom's framing (a 4-byte big-endian decoded length, then one zlib stream): the prefix
    /// must state `decodedLength`; the stream alone is stored.
    static func insertLightroomFramed(
        _ db: Database, owner: UUID, role: String, position: Int, framed: Data, decodedSHA256: SHA256Digest, decodedLength: Int,
        command: CommandID, what: String
    ) throws {
        guard framed.count >= LightroomBlob.headerLength + 6, decodedLength >= 1, decodedLength <= LightroomBlob.maximumLuaLength else {
            throw PhotoError(.invalidInput, commandID: command, safeDiagnostic: "\(what) are out of bounds")
        }
        let header = [UInt8](framed.prefix(LightroomBlob.headerLength))
        let declared = Int(header[0]) << 24 | Int(header[1]) << 16 | Int(header[2]) << 8 | Int(header[3])
        guard declared == decodedLength else {
            throw PhotoError(.invalidInput, commandID: command, safeDiagnostic: "\(what) declare another length than recorded")
        }
        try insert(
            db, owner: owner, source: .lightroomCatalog, role: role, position: position, compressed: Data(framed.dropFirst(LightroomBlob.headerLength)),
            decodedSHA256: decodedSHA256, decodedLength: decodedLength, command: command, what: what
        )
    }

    /// The decoded bytes of a stored stream, or a typed error: never more than `decodedLength` bytes.
    static func inflate(_ compressed: Data, decodedLength: Int, expected: SHA256Digest, command: CommandID? = nil, what: String) throws -> [UInt8] {
        let decoded: [UInt8]
        do {
            decoded = try BoundedZlib.inflate([UInt8](compressed), decodedLength: decodedLength)
        } catch {
            throw PhotoError(.invalidInput, commandID: command, safeDiagnostic: "\(what) do not decode: \(error.kind.rawValue)")
        }
        guard decoded.count == decodedLength, ParserSHA256.digest(decoded) == expected.bytes else {
            throw PhotoError(.invalidInput, commandID: command, safeDiagnostic: "\(what) do not match their hash")
        }
        return decoded
    }

    /// One row's decoded bytes (what Beta 2/3 will read), or nil when there is none.
    static func decoded(_ db: Database, owner: UUID, role: String, position: Int = 0) throws -> (bytes: [UInt8], sha256: SHA256Digest)? {
        guard try isPresent(db), let row = try Row.fetchOne(
            db, sql: "SELECT compressed, decoded_sha256, decoded_length FROM \(table) WHERE owner_id = ? AND role = ? AND position = ?",
            arguments: [StoredValues.blob(LightroomImportID(uuid: owner)), role, Int64(position)]
        ) else { return nil }
        let digest = try StoredValues.digest(row["decoded_sha256"], column: "decoded_sha256")
        let bytes = try inflate(row["compressed"] as Data, decodedLength: row["decoded_length"], expected: digest, what: "retained interchange bytes")
        return (bytes, digest)
    }

    /// Copies a variant's Lightroom rows (develop settings, metadata packet, kept history settings)
    /// to the variant a merge on relink re-created for it (S23c; C23-13). The source rows stay.
    static func copyLightroomRows(_ db: Database, from old: UUID, to new: UUID, command: CommandID) throws {
        try db.execute(
            sql: """
                INSERT INTO \(table)(owner_id, role, position, source, compressed, decoded_sha256, decoded_length, command_id)
                SELECT ?, role, position, source, compressed, decoded_sha256, decoded_length, ? FROM \(table)
                WHERE owner_id = ? AND source = 'lightroomCatalog' AND role IN ('developSettings', 'metadataPacket', 'historyStepSettings')
                ORDER BY role, position
                """,
            arguments: [StoredValues.blob(LightroomImportID(uuid: new)), StoredValues.blob(command), StoredValues.blob(LightroomImportID(uuid: old))]
        )
    }
}
