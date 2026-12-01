import Foundation
import GRDB
import PhotoDomain

/// Command rows with idempotent retry (document 30: "An idempotent command retry must match
/// the original intent hash/bytes; reuse of an ID with different intent returns
/// invalidInput, never the previous success").
enum CommandLedger {
    struct Recorded: Sendable {
        let kind: String
        let intent: Data
        let result: Data
        let sequence: CommandSequence
    }

    /// The stored command with this ID, if any.
    static func existing(_ db: Database, id: CommandID) throws -> Recorded? {
        guard let row = try Row.fetchOne(
            db, sql: "SELECT kind, intent, result, sequence FROM commands WHERE command_id = ?",
            arguments: [StoredValues.blob(id)]
        ) else { return nil }
        guard case .blob(let intent) = (row["intent"] as DatabaseValue).storage,
              case .blob(let result) = (row["result"] as DatabaseValue).storage
        else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "stored command intent/result is not a BLOB")
        }
        let sequence = try CommandSequence(try StoredValues.integer(row["sequence"], column: "sequence"))
        return Recorded(kind: row["kind"], intent: intent, result: result, sequence: sequence)
    }

    /// Returns the recorded command when `id` exists with identical kind and intent bytes;
    /// nil when it does not exist; `invalidInput` when it exists with another intent.
    static func replay(_ db: Database, id: CommandID, kind: String, intent: Data) throws -> Recorded? {
        guard let recorded = try existing(db, id: id) else { return nil }
        guard recorded.kind == kind, recorded.intent == intent else {
            throw PhotoError(
                .invalidInput, commandID: id,
                safeDiagnostic: "command ID reused with a different intent (\(kind))"
            )
        }
        return recorded
    }

    /// Allocates the next catalog sequence and inserts the command, in the caller's writer
    /// transaction.
    static func insert(_ db: Database, id: CommandID, kind: String, intent: Data, result: Data) throws -> CommandSequence {
        try insert(db, id: id, kind: kind, intent: intent) { _ in result }
    }

    /// As ``insert(_:id:kind:intent:result:)``, for results that contain the command's own
    /// sequence (S05 edit results). Commands are immutable, so the result is final here.
    static func insert(
        _ db: Database, id: CommandID, kind: String, intent: Data, result: (CommandSequence) throws -> Data
    ) throws -> CommandSequence {
        let sequence = try CatalogSequencing.allocateCommandSequence(db)
        try db.execute(
            sql: "INSERT INTO commands(command_id, sequence, kind, intent, result) VALUES(?, ?, ?, ?, ?)",
            arguments: [StoredValues.blob(id), sequence.rawValue, kind, intent, try result(sequence)]
        )
        return sequence
    }
}
