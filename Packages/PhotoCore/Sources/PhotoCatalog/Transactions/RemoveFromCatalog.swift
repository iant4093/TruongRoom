import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// Remove from Catalog (`catalog.remove`; S19 brief section 2.3; WF-04; ADR-048 item 2: no
/// Delete from Disk in Beta 1). A removed photo gets one tombstone row in `removed_variants`.
/// Its variant, revisions, history and collection memberships stay untouched (dormant), every
/// Library query excludes it, and ⌘Z deletes the tombstone, so the photo returns exactly as it
/// was. The original file is never opened, moved or deleted.
enum RemoveFromCatalog {
    typealias Plan = LibraryOpTransactions.Plan
    typealias PlannedItem = LibraryOpTransactions.PlannedItem

    /// The op that removed this variant, when it is removed.
    static func removingOp(_ db: Database, _ variant: VariantID) throws -> LibraryOpID? {
        guard let value = try DatabaseValue.fetchOne(
            db, sql: "SELECT op_id FROM removed_variants WHERE variant_id = ?", arguments: [StoredValues.blob(variant)]
        ) else { return nil }
        let id: LibraryOpID = try StoredValues.entityID(value, column: "op_id")
        return id
    }

    static func plan(_ db: Database, _ chunk: LibraryOpChunk) throws -> Plan {
        let op = chunk.header.opID
        var items: [PlannedItem] = []
        for target in chunk.targets {
            guard try CollectionRows.variantExists(db, target.variantID) else {
                throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "a photo of the op is not in the catalog")
            }
            let removed = try removingOp(db, target.variantID) != nil
            items.append(PlannedItem(target: target, status: removed ? .unchanged : .applied, position: nil))
        }
        let planned = items
        return Plan(outcome: nil, items: items, payload: chunk.header.payload) { db, _ in
            for item in planned where item.status == .applied {
                try insert(db, variant: item.target.variantID, op: op)
            }
        }
    }

    /// Undo deletes the tombstones this op wrote (a photo no longer removed is `skipped`; one
    /// removed again by another op is kept and reported, `conflict`). Redo writes them again.
    static func planMove(_ db: Database, _ chunk: LibraryOpChunk, source: LibraryOpRows.Stored, undo: Bool) throws -> Plan {
        let moved: BatchItemStatus = undo ? .reverted : .reapplied
        var items: [PlannedItem] = []
        for target in chunk.targets {
            let recorded = try LibraryOpTransactions.sourceItem(db, source: source.opID, target: target, commandID: chunk.commandID)
            guard recorded.status == .applied else {
                items.append(PlannedItem(target: target, status: .skipped, position: nil))
                continue
            }
            let remover = try removingOp(db, target.variantID)
            let status: BatchItemStatus
            if undo {
                status = remover == nil ? .skipped : (remover == source.opID ? moved : .conflict)
            } else {
                status = remover == nil ? moved : .skipped
            }
            items.append(PlannedItem(target: target, status: status, position: nil))
        }
        let planned = items
        let sourceOp = source.opID
        let commandID = chunk.commandID
        return Plan(outcome: nil, items: items, payload: chunk.header.payload) { db, _ in
            for item in planned where item.status == moved {
                if undo {
                    try db.execute(
                        sql: "DELETE FROM removed_variants WHERE variant_id = ? AND op_id = ?",
                        arguments: [StoredValues.blob(item.target.variantID), StoredValues.blob(sourceOp)]
                    )
                    guard db.changesCount == 1 else {
                        throw PhotoError(.integrityFailure, commandID: commandID, safeDiagnostic: "a planned tombstone was not there")
                    }
                } else {
                    // The tombstone names the applied op again, so a later undo finds it.
                    try insert(db, variant: item.target.variantID, op: sourceOp)
                }
            }
        }
    }

    static func insert(_ db: Database, variant: VariantID, op: LibraryOpID) throws {
        try db.execute(
            sql: "INSERT INTO removed_variants(variant_id, op_id) VALUES(?, ?)", arguments: [StoredValues.blob(variant), StoredValues.blob(op)]
        )
    }
}
