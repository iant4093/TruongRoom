import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// The generic Library undo/redo lists (`library_undo_entries`, generic since migration v4; ops from v8; ADR-041, ADR-048
/// item 1: one ⌘Z list for ratings, flags, labels, collection changes and Remove from Catalog).
///
/// An entry is an applied S05a batch (`entry_kind = 'batch'`) or an applied Library op (`'op'`).
/// Each list is contiguous from position 0, top = highest. A new applied batch or op pushes the
/// undo list and clears the redo list; an undo moves the top of the undo list to the redo list,
/// a redo moves it back. Both S05a's batch transactions and S19b's op transactions change the
/// lists only through this type, inside their own writer transaction.
///
/// Rehearsal note: S19b was written against a batch-only (`batch_id`) list that its v9 rebuilt;
/// at integration v4 (S05a review) already makes the list generic, so the batch-only reads below
/// only matter for a catalog that never had that shape on main (kept, harmless).
enum LibraryUndoList {
    enum EntryKind: String {
        case batch
        case op
    }

    struct Entry: Equatable {
        let kind: String
        let id: Data
    }

    /// True for the generic table shape.
    static func isGeneric(_ db: Database) throws -> Bool {
        try db.columns(in: "library_undo_entries").contains { $0.name == "entry_kind" }
    }

    /// The entry on top of a list.
    static func top(_ db: Database, of stack: String) throws -> Entry? {
        if try isGeneric(db) {
            guard let row = try Row.fetchOne(
                db, sql: "SELECT entry_kind, entry_id FROM library_undo_entries WHERE stack = ? ORDER BY position DESC LIMIT 1",
                arguments: [stack]
            ) else { return nil }
            guard case .blob(let id) = (row["entry_id"] as DatabaseValue).storage, id.count == 16 else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "Library list entry ID is not a 16-byte BLOB")
            }
            return Entry(kind: row["entry_kind"], id: id)
        }
        guard let value = try DatabaseValue.fetchOne(
            db, sql: "SELECT batch_id FROM library_undo_entries WHERE stack = ? ORDER BY position DESC LIMIT 1", arguments: [stack]
        ), case .blob(let id) = value.storage else { return nil }
        return Entry(kind: EntryKind.batch.rawValue, id: id)
    }

    /// The batch on top of a list, when the top entry is a batch.
    static func topBatch(_ db: Database, of stack: String) throws -> BatchID? {
        guard let entry = try top(db, of: stack), entry.kind == EntryKind.batch.rawValue else { return nil }
        let id: BatchID = try StoredValues.entityID(entry.id.databaseValue, column: "entry_id")
        return id
    }

    /// The op on top of a list, when the top entry is an op.
    static func topOp(_ db: Database, of stack: String) throws -> LibraryOpID? {
        guard let entry = try top(db, of: stack), entry.kind == EntryKind.op.rawValue else { return nil }
        let id: LibraryOpID = try StoredValues.entityID(entry.id.databaseValue, column: "entry_id")
        return id
    }

    static func push<Kind>(_ db: Database, _ kind: EntryKind, _ id: EntityID<Kind>, on stack: String) throws {
        let next = try Int64.fetchOne(
            db, sql: "SELECT coalesce(max(position) + 1, 0) FROM library_undo_entries WHERE stack = ?", arguments: [stack]
        ) ?? 0
        try db.execute(
            sql: "INSERT INTO library_undo_entries(stack, position, entry_kind, entry_id) VALUES(?, ?, ?, ?)",
            arguments: [stack, next, kind.rawValue, StoredValues.blob(id)]
        )
    }

    /// Removes exactly this entry from a list (it must be there).
    static func remove<Kind>(_ db: Database, _ kind: EntryKind, _ id: EntityID<Kind>, from stack: String, commandID: CommandID) throws {
        try db.execute(
            sql: "DELETE FROM library_undo_entries WHERE stack = ? AND entry_kind = ? AND entry_id = ?",
            arguments: [stack, kind.rawValue, StoredValues.blob(id)]
        )
        guard db.changesCount == 1 else {
            throw PhotoError(.integrityFailure, commandID: commandID, safeDiagnostic: "Library \(stack) entry was not removed")
        }
    }

    /// A new applied batch or op: the redo list no longer applies.
    static func clearRedo(_ db: Database) throws {
        try db.execute(sql: "DELETE FROM library_undo_entries WHERE stack = 'redo'")
    }

    /// The tops of both lists with their summaries (menus, the unified ⌘Z).
    static func tops(_ db: Database) throws -> LibraryUndoTops {
        LibraryUndoTops(undo: try summary(db, stack: "undo"), redo: try summary(db, stack: "redo"))
    }

    static func summary(_ db: Database, stack: String) throws -> LibraryUndoEntry? {
        guard let entry = try top(db, of: stack) else { return nil }
        switch entry.kind {
        case EntryKind.batch.rawValue:
            guard let batch = try BatchTransactions.summary(db, stack: stack) else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "the Library \(stack) list names a batch that does not exist")
            }
            return .batch(batch)
        case EntryKind.op.rawValue:
            let opID: LibraryOpID = try StoredValues.entityID(entry.id.databaseValue, column: "entry_id")
            guard let op = try LibraryOpRows.summary(db, op: opID) else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "the Library \(stack) list names an op that does not exist")
            }
            return .op(op)
        default:
            // Written by a newer build: this build cannot undo it, and says so by not offering it.
            throw PhotoError(.unsupportedOperation, safeDiagnostic: "the Library \(stack) list holds an entry kind this build does not know")
        }
    }
}
