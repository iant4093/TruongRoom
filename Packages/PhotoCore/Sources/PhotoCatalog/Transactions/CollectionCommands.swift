import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import PhotoParsers

/// One `collections` row.
struct CollectionRow: Equatable {
    let id: CollectionID
    let kind: CollectionKind
    let parentID: CollectionID?
    let name: String
    let rule: Data?
    let ruleHash: Data?
    let createdSequence: Int64
    let deletedSequence: Int64?

    var isLive: Bool { deletedSequence == nil }
}

/// Reads and small writes of `collections`, `collection_members` and `library_settings`, inside
/// the caller's transaction.
enum CollectionRows {
    static let columns = "collection_id, kind, parent_id, name, rule, rule_hash, created_sequence, deleted_sequence"

    static func decode(_ row: Row) throws -> CollectionRow {
        guard let kind = CollectionKind(rawValue: row["kind"]) else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "collection kind outside its domain")
        }
        return CollectionRow(
            id: try StoredValues.entityID(row["collection_id"], column: "collection_id"), kind: kind,
            parentID: try StoredValues.optionalEntityID(row["parent_id"], column: "parent_id"), name: row["name"], rule: row["rule"],
            ruleHash: row["rule_hash"], createdSequence: try StoredValues.integer(row["created_sequence"], column: "created_sequence"),
            deletedSequence: row["deleted_sequence"]
        )
    }

    static func fetch(_ db: Database, id: CollectionID) throws -> CollectionRow? {
        try Row.fetchOne(db, sql: "SELECT \(columns) FROM collections WHERE collection_id = ?", arguments: [StoredValues.blob(id)]).map(decode)
    }

    static func quickCollectionID(_ db: Database) throws -> CollectionID? {
        try DatabaseValue.fetchOne(db, sql: "SELECT collection_id FROM collections WHERE kind = 'quick'")
            .map { try StoredValues.entityID($0, column: "collection_id") }
    }

    /// True when a live collection other than `excluding` has this name key under `parent`.
    static func siblingExists(_ db: Database, parent: CollectionID?, key: String, excluding: CollectionID?) throws -> Bool {
        try Int.fetchOne(
            db,
            sql: """
                SELECT count(*) FROM collections
                WHERE ifnull(parent_id, x'') = ifnull(?, x'') AND name_key = ? AND deleted_sequence IS NULL
                  AND collection_id <> ifnull(?, x'')
                """,
            arguments: [parent.map { StoredValues.blob($0) }, key, excluding.map { StoredValues.blob($0) }]
        ) ?? 0 > 0
    }

    /// The stored target collection (NULL or no row: the quick collection).
    static func target(_ db: Database) throws -> CollectionID? {
        guard let value = try DatabaseValue.fetchOne(db, sql: "SELECT target_collection_id FROM library_settings WHERE singleton = 1"),
              !value.isNull
        else { return nil }
        let id: CollectionID = try StoredValues.entityID(value, column: "target_collection_id")
        return id
    }

    static func setTarget(_ db: Database, _ id: CollectionID?) throws {
        try db.execute(
            sql: """
                INSERT INTO library_settings(singleton, target_collection_id) VALUES(1, ?)
                ON CONFLICT(singleton) DO UPDATE SET target_collection_id = excluded.target_collection_id
                """,
            arguments: [id.map { StoredValues.blob($0) }]
        )
    }

    /// `id` and every live collection inside it, parents before children. More than `limit`
    /// collections inside is `invalidInput`: the delete bound by default (one delete payload);
    /// a read of the set as a source passes its own, larger bound (ADR-115 area review
    /// finding 10a: the delete bound made the whole Collections panel fail to load).
    static func liveSubtree(
        _ db: Database, of id: CollectionID, limit: Int = LibraryOpPayload.maximumDeletedCollections
    ) throws -> [CollectionID] {
        var result = [id]
        var seen: Set<CollectionID> = [id]
        var index = 0
        while index < result.count {
            guard result.count <= limit + 1 else {
                throw PhotoError(.invalidInput, safeDiagnostic: "the collection set holds more than \(limit) collections")
            }
            let children: [CollectionID] = try DatabaseValue.fetchAll(
                db, sql: "SELECT collection_id FROM collections WHERE parent_id = ? AND deleted_sequence IS NULL ORDER BY collection_id",
                arguments: [StoredValues.blob(result[index])]
            ).map { try StoredValues.entityID($0, column: "collection_id") }
            for child in children where seen.insert(child).inserted { result.append(child) }
            index += 1
        }
        return result
    }

    /// How many sets lie above `id` (0 at the top level), or nil when the chain is longer than
    /// the bound (a cycle, which the application never writes).
    static func depth(_ db: Database, of id: CollectionID) throws -> Int? {
        var depth = 0
        var current = try fetch(db, id: id)?.parentID
        while let parent = current {
            depth += 1
            guard depth <= LibraryOpLimits.maximumDepth else { return nil }
            current = try fetch(db, id: parent)?.parentID
        }
        return depth
    }

    /// True when `candidate` is `ancestor` or lies inside it.
    static func isSameOrInside(_ db: Database, _ candidate: CollectionID, ancestor: CollectionID) throws -> Bool {
        var current: CollectionID? = candidate
        var steps = 0
        while let id = current {
            if id == ancestor { return true }
            steps += 1
            guard steps <= LibraryOpLimits.maximumDepth + 1 else { return true }
            current = try fetch(db, id: id)?.parentID
        }
        return false
    }

    static func position(_ db: Database, collection: CollectionID, variant: VariantID) throws -> Int64? {
        try Int64.fetchOne(
            db, sql: "SELECT position FROM collection_members WHERE collection_id = ? AND variant_id = ?",
            arguments: [StoredValues.blob(collection), StoredValues.blob(variant)]
        )
    }

    static func nextPosition(_ db: Database, collection: CollectionID) throws -> Int64 {
        try Int64.fetchOne(
            db, sql: "SELECT coalesce(max(position) + 1, 0) FROM collection_members WHERE collection_id = ?", arguments: [StoredValues.blob(collection)]
        ) ?? 0
    }

    static func positionTaken(_ db: Database, collection: CollectionID, position: Int64) throws -> Bool {
        try Int.fetchOne(
            db, sql: "SELECT count(*) FROM collection_members WHERE collection_id = ? AND position = ?",
            arguments: [StoredValues.blob(collection), position]
        ) ?? 0 > 0
    }

    static func variantExists(_ db: Database, _ variant: VariantID) throws -> Bool {
        try Int.fetchOne(db, sql: "SELECT count(*) FROM variants WHERE variant_id = ?", arguments: [StoredValues.blob(variant)]) ?? 0 > 0
    }

    static func insertMember(_ db: Database, collection: CollectionID, variant: VariantID, position: Int64, sequence: CommandSequence) throws {
        try db.execute(
            sql: "INSERT INTO collection_members(collection_id, variant_id, position, added_sequence) VALUES(?, ?, ?, ?)",
            arguments: [StoredValues.blob(collection), StoredValues.blob(variant), position, sequence.rawValue]
        )
    }

    static func deleteMember(_ db: Database, collection: CollectionID, variant: VariantID, commandID: CommandID) throws {
        try db.execute(
            sql: "DELETE FROM collection_members WHERE collection_id = ? AND variant_id = ?",
            arguments: [StoredValues.blob(collection), StoredValues.blob(variant)]
        )
        guard db.changesCount == 1 else {
            throw PhotoError(.integrityFailure, commandID: commandID, safeDiagnostic: "a planned member row was not there")
        }
    }

    static func ruleHash(_ bytes: Data) -> Data {
        Data(ParserSHA256.digest([UInt8](bytes)))
    }

    /// Canonical, strictly decodable version 1 rule bytes within the stored-rule bound; anything
    /// else is `invalidInput` and nothing is written.
    static func validateRule(_ bytes: Data, commandID: CommandID) throws {
        guard bytes.count <= LibraryOpPayload.maximumRuleBytes else {
            throw PhotoError(.invalidInput, commandID: commandID, safeDiagnostic: "smart collection rule is \(bytes.count) bytes; at most \(LibraryOpPayload.maximumRuleBytes) allowed")
        }
        let codec = StrictLibraryRuleCodec()
        let rule = try codec.decode(bytes, context: .write)
        guard try codec.encode(rule) == bytes else {
            throw PhotoError(.invalidInput, commandID: commandID, safeDiagnostic: "smart collection rule bytes are not canonical")
        }
    }

    static func setRule(_ db: Database, collection: CollectionID, bytes: Data) throws {
        try db.execute(
            sql: "UPDATE collections SET rule = ?, rule_version = ?, rule_hash = ? WHERE collection_id = ?",
            arguments: [bytes, Int64(LibraryRule.formatVersion), ruleHash(bytes), StoredValues.blob(collection)]
        )
    }

    static func setDeleted(_ db: Database, collection: CollectionID, sequence: Int64?) throws {
        try db.execute(
            sql: "UPDATE collections SET deleted_sequence = ? WHERE collection_id = ?", arguments: [sequence, StoredValues.blob(collection)]
        )
    }
}

/// The plans of collection ops (S19 brief sections 2.3 and 4; RU-3). Every function reads and
/// checks only; the returned ``LibraryOpTransactions/Plan`` writes.
enum CollectionCommands {
    typealias Plan = LibraryOpTransactions.Plan
    typealias PlannedItem = LibraryOpTransactions.PlannedItem

    static func invalid(_ chunk: LibraryOpChunk, _ diagnostic: String, detail: PhotoErrorDetail? = nil) -> PhotoError {
        PhotoError(.invalidInput, detail: detail, commandID: chunk.commandID, safeDiagnostic: diagnostic)
    }

    static func sameText(_ a: String, _ b: String) -> Bool {
        a.utf8.elementsEqual(b.utf8)
    }

    // MARK: collection.create

    /// A new set, collection or smart collection; a collection may include photos (chunked).
    /// Chunk 0 inserts the row; every chunk adds its photos.
    static func planCreate(_ db: Database, _ chunk: LibraryOpChunk) throws -> Plan {
        let header = chunk.header
        let payload = header.payload
        guard let id = payload.collection, let kind = payload.kind, kind != .quick, let name = payload.name else {
            throw invalid(chunk, "collection.create names a collection, a kind and a name")
        }
        let first = chunk.chunkIndex == 0
        if first {
            guard let normalized = CollectionName.normalized(name), sameText(normalized, name) else {
                throw invalid(chunk, "the collection name is empty, too long or not normalized")
            }
            guard try CollectionRows.fetch(db, id: id) == nil else { throw invalid(chunk, "the collection ID already exists") }
            if let parent = payload.parent {
                guard let row = try CollectionRows.fetch(db, id: parent), row.isLive, row.kind == .set else {
                    throw invalid(chunk, "the parent is not a collection set")
                }
                guard let depth = try CollectionRows.depth(db, of: parent), depth + 1 < LibraryOpLimits.maximumDepth else {
                    throw invalid(chunk, "collection sets nest at most \(LibraryOpLimits.maximumDepth) deep")
                }
            }
            guard try !CollectionRows.siblingExists(db, parent: payload.parent, key: CollectionName.key(name), excluding: nil) else {
                throw invalid(chunk, "a collection with this name already exists there", detail: .targetExists)
            }
            if kind == .smart {
                guard let rule = payload.rule else { throw invalid(chunk, "a smart collection needs a rule") }
                try CollectionRows.validateRule(rule, commandID: chunk.commandID)
            } else {
                guard payload.rule == nil else { throw invalid(chunk, "only a smart collection stores a rule") }
            }
            guard kind == .manual || header.targetCount == 0 else { throw invalid(chunk, "only a collection includes photos") }
        } else {
            guard let row = try CollectionRows.fetch(db, id: id), row.isLive, row.kind == .manual else {
                throw invalid(chunk, "the collection of this chunk does not exist")
            }
        }
        var items: [PlannedItem] = []
        var next: Int64 = try first ? 0 : CollectionRows.nextPosition(db, collection: id)
        for target in chunk.targets {
            guard try CollectionRows.variantExists(db, target.variantID) else { throw invalid(chunk, "a photo of the op is not in the catalog") }
            if !first, try CollectionRows.position(db, collection: id, variant: target.variantID) != nil {
                items.append(PlannedItem(target: target, status: .unchanged, position: nil))
            } else {
                items.append(PlannedItem(target: target, status: .applied, position: next))
                next += 1
            }
        }
        let planned = items
        return Plan(outcome: first ? .applied : nil, items: items, payload: payload) { db, sequence in
            if first {
                try db.execute(
                    sql: """
                        INSERT INTO collections(collection_id, kind, parent_id, name, name_key, rule, rule_version, rule_hash, created_sequence, deleted_sequence)
                        VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)
                        """,
                    arguments: [
                        StoredValues.blob(id), kind.rawValue, payload.parent.map { StoredValues.blob($0) }, name, CollectionName.key(name),
                        payload.rule, payload.rule == nil ? nil : Int64(LibraryRule.formatVersion), payload.rule.map(CollectionRows.ruleHash),
                        sequence.rawValue,
                    ]
                )
            }
            for item in planned where item.status == .applied {
                try CollectionRows.insertMember(db, collection: id, variant: item.target.variantID, position: item.position ?? 0, sequence: sequence)
            }
        }
    }

    // MARK: collection.add / remove / clear

    /// Adds photos to a manual or quick collection. The quick collection's row is created by the
    /// first add to it (`payload.kind == .quick`): there is exactly one, and no command runs at
    /// catalog open just to create it.
    static func planAdd(_ db: Database, _ chunk: LibraryOpChunk) throws -> Plan {
        let payload = chunk.header.payload
        guard let id = payload.collection else { throw invalid(chunk, "collection.add names a collection") }
        var createsQuick = false
        if let row = try CollectionRows.fetch(db, id: id) {
            guard row.isLive, row.kind.holdsMembers else { throw invalid(chunk, "photos are added only to a collection or the quick collection") }
        } else {
            guard payload.kind == .quick, chunk.chunkIndex == 0, try CollectionRows.quickCollectionID(db) == nil else {
                throw invalid(chunk, "no such collection")
            }
            createsQuick = true
        }
        var items: [PlannedItem] = []
        var next: Int64 = try createsQuick ? 0 : CollectionRows.nextPosition(db, collection: id)
        for target in chunk.targets {
            guard try CollectionRows.variantExists(db, target.variantID) else { throw invalid(chunk, "a photo of the op is not in the catalog") }
            if !createsQuick, try CollectionRows.position(db, collection: id, variant: target.variantID) != nil {
                items.append(PlannedItem(target: target, status: .unchanged, position: nil))
            } else {
                items.append(PlannedItem(target: target, status: .applied, position: next))
                next += 1
            }
        }
        let planned = items
        return Plan(outcome: nil, items: items, payload: payload) { db, sequence in
            if createsQuick {
                try db.execute(
                    sql: """
                        INSERT INTO collections(collection_id, kind, parent_id, name, name_key, rule, rule_version, rule_hash, created_sequence, deleted_sequence)
                        VALUES(?, 'quick', NULL, ?, ?, NULL, NULL, NULL, ?, NULL)
                        """,
                    arguments: [StoredValues.blob(id), CollectionName.quickCollection, CollectionName.key(CollectionName.quickCollection), sequence.rawValue]
                )
            }
            for item in planned where item.status == .applied {
                try CollectionRows.insertMember(db, collection: id, variant: item.target.variantID, position: item.position ?? 0, sequence: sequence)
            }
        }
    }

    /// Removes photos from a manual or quick collection (`collection.remove`, and
    /// `collection.clear` over the quick collection's frozen member list). Never a catalog
    /// removal and never a file operation (WF-04).
    static func planRemove(_ db: Database, _ chunk: LibraryOpChunk) throws -> Plan {
        let payload = chunk.header.payload
        guard let id = payload.collection, let row = try CollectionRows.fetch(db, id: id), row.isLive, row.kind.holdsMembers else {
            throw invalid(chunk, "photos are removed only from a collection or the quick collection")
        }
        var items: [PlannedItem] = []
        for target in chunk.targets {
            if let position = try CollectionRows.position(db, collection: id, variant: target.variantID) {
                items.append(PlannedItem(target: target, status: .applied, position: position))
            } else {
                items.append(PlannedItem(target: target, status: .unchanged, position: nil))
            }
        }
        let planned = items
        let commandID = chunk.commandID
        return Plan(outcome: nil, items: items, payload: payload) { db, _ in
            for item in planned where item.status == .applied {
                try CollectionRows.deleteMember(db, collection: id, variant: item.target.variantID, commandID: commandID)
            }
        }
    }

    /// Undo/redo of an add, remove or clear: each photo the source op changed goes back to (or
    /// forward to) the membership the source describes, unless it is already there (`skipped`).
    /// A removed member returns at its old position when that is still free.
    static func planMembershipMove(_ db: Database, _ chunk: LibraryOpChunk, source: LibraryOpRows.Stored, undo: Bool, sourceAdded: Bool) throws -> Plan {
        guard let id = source.payload.collection, let row = try CollectionRows.fetch(db, id: id), row.kind.holdsMembers else {
            throw invalid(chunk, "the source op's collection does not exist")
        }
        // Undo of an add and redo of a remove take the photo out; the other two put it in. A
        // tombstoned collection keeps its dormant members, so the move applies all the same.
        let memberAfter = undo != sourceAdded
        let moved: BatchItemStatus = undo ? .reverted : .reapplied
        var items: [PlannedItem] = []
        var next = try CollectionRows.nextPosition(db, collection: id)
        var taken = Set<Int64>()
        for target in chunk.targets {
            let recorded = try LibraryOpTransactions.sourceItem(db, source: source.opID, target: target, commandID: chunk.commandID)
            guard recorded.status == .applied else {
                items.append(PlannedItem(target: target, status: .skipped, position: nil))
                continue
            }
            let current = try CollectionRows.position(db, collection: id, variant: target.variantID)
            if memberAfter {
                if current != nil {
                    items.append(PlannedItem(target: target, status: .skipped, position: nil))
                    continue
                }
                var position = next
                if let old = recorded.position, !taken.contains(old), try !CollectionRows.positionTaken(db, collection: id, position: old) {
                    position = old
                }
                taken.insert(position)
                next = max(next, position + 1)
                items.append(PlannedItem(target: target, status: moved, position: position))
            } else if let current {
                items.append(PlannedItem(target: target, status: moved, position: current))
            } else {
                items.append(PlannedItem(target: target, status: .skipped, position: nil))
            }
        }
        let planned = items
        let commandID = chunk.commandID
        var payload = chunk.header.payload
        payload.collection = id
        return Plan(outcome: nil, items: items, payload: payload) { db, sequence in
            for item in planned where item.status == moved {
                if memberAfter {
                    try CollectionRows.insertMember(db, collection: id, variant: item.target.variantID, position: item.position ?? 0, sequence: sequence)
                } else {
                    try CollectionRows.deleteMember(db, collection: id, variant: item.target.variantID, commandID: commandID)
                }
            }
        }
    }

    // MARK: collection.rename / move / delete / setRule / setTarget

    static func planRename(_ db: Database, _ chunk: LibraryOpChunk) throws -> Plan {
        let payload = chunk.header.payload
        guard let id = payload.collection, let name = payload.name, let before = payload.beforeName,
              let row = try CollectionRows.fetch(db, id: id), row.isLive, row.kind != .quick
        else { throw invalid(chunk, "collection.rename names a live collection and both names") }
        guard sameText(row.name, before) else { throw invalid(chunk, "the collection was renamed since") }
        guard let normalized = CollectionName.normalized(name), sameText(normalized, name), !sameText(name, before) else {
            throw invalid(chunk, "the new name is empty, too long, not normalized or unchanged")
        }
        guard try !CollectionRows.siblingExists(db, parent: row.parentID, key: CollectionName.key(name), excluding: id) else {
            throw invalid(chunk, "a collection with this name already exists there", detail: .targetExists)
        }
        return Plan(outcome: .applied, payload: payload) { db, _ in
            try rename(db, id, to: name)
        }
    }

    static func rename(_ db: Database, _ id: CollectionID, to name: String) throws {
        try db.execute(
            sql: "UPDATE collections SET name = ?, name_key = ? WHERE collection_id = ?",
            arguments: [name, CollectionName.key(name), StoredValues.blob(id)]
        )
    }

    /// nil when `id` may move under `parent` now; otherwise why not.
    static func moveProblem(_ db: Database, _ row: CollectionRow, under parent: CollectionID?) throws -> String? {
        if let parent {
            guard let target = try CollectionRows.fetch(db, id: parent), target.isLive, target.kind == .set else { return "the new parent is not a collection set" }
            if try CollectionRows.isSameOrInside(db, parent, ancestor: row.id) { return "a set cannot move into itself" }
            guard let depth = try CollectionRows.depth(db, of: parent), depth + 1 < LibraryOpLimits.maximumDepth else {
                return "collection sets nest at most \(LibraryOpLimits.maximumDepth) deep"
            }
        }
        if try CollectionRows.siblingExists(db, parent: parent, key: CollectionName.key(row.name), excluding: row.id) {
            return "a collection with this name already exists there"
        }
        return nil
    }

    static func setParent(_ db: Database, _ id: CollectionID, _ parent: CollectionID?) throws {
        try db.execute(
            sql: "UPDATE collections SET parent_id = ? WHERE collection_id = ?", arguments: [parent.map { StoredValues.blob($0) }, StoredValues.blob(id)]
        )
    }

    static func planMove(_ db: Database, _ chunk: LibraryOpChunk) throws -> Plan {
        let payload = chunk.header.payload
        guard let id = payload.collection, let row = try CollectionRows.fetch(db, id: id), row.isLive, row.kind != .quick else {
            throw invalid(chunk, "collection.move names a live collection")
        }
        guard row.parentID == payload.beforeParent, payload.parent != payload.beforeParent else {
            throw invalid(chunk, "the collection was moved since, or the move changes nothing")
        }
        if let problem = try moveProblem(db, row, under: payload.parent) {
            throw invalid(chunk, problem, detail: problem.contains("already exists") ? .targetExists : nil)
        }
        let parent = payload.parent
        return Plan(outcome: .applied, payload: payload) { db, _ in
            try setParent(db, id, parent)
        }
    }

    /// Deletes a collection, smart collection or set (with everything inside it) as tombstones.
    /// Members stay as dormant rows, so the undo restores the collection exactly. A deleted
    /// target collection resets the target to the quick collection.
    static func planDelete(_ db: Database, _ chunk: LibraryOpChunk) throws -> Plan {
        let payload = chunk.header.payload
        guard let id = payload.collection, let row = try CollectionRows.fetch(db, id: id), row.isLive, row.kind != .quick else {
            throw invalid(chunk, "collection.delete names a live collection")
        }
        let subtree = try CollectionRows.liveSubtree(db, of: id)
        guard let deleted = payload.deleted, deleted.first == id, deleted.count == subtree.count, Set(deleted) == Set(subtree),
              deleted.count <= LibraryOpPayload.maximumDeletedCollections
        else { throw invalid(chunk, "the set's contents changed since the delete was planned") }
        let target = try CollectionRows.target(db)
        let clearsTarget = target.map { subtree.contains($0) } ?? false
        guard (payload.clearedTarget ?? false) == clearsTarget, !clearsTarget || payload.beforeTarget == target else {
            throw invalid(chunk, "the target collection changed since the delete was planned")
        }
        return Plan(outcome: .applied, payload: payload) { db, sequence in
            for collection in subtree { try CollectionRows.setDeleted(db, collection: collection, sequence: sequence.rawValue) }
            if clearsTarget { try CollectionRows.setTarget(db, nil) }
        }
    }

    static func planSetRule(_ db: Database, _ chunk: LibraryOpChunk) throws -> Plan {
        let payload = chunk.header.payload
        guard let id = payload.collection, let rule = payload.rule, let before = payload.beforeRule,
              let row = try CollectionRows.fetch(db, id: id), row.isLive, row.kind == .smart
        else { throw invalid(chunk, "collection.setRule names a live smart collection and both rules") }
        guard row.rule == before, rule != before else { throw invalid(chunk, "the rule changed since, or the edit changes nothing") }
        try CollectionRows.validateRule(rule, commandID: chunk.commandID)
        return Plan(outcome: .applied, payload: payload) { db, _ in
            try CollectionRows.setRule(db, collection: id, bytes: rule)
        }
    }

    /// The target collection of `B`: a live collection, or none (the quick collection). A durable
    /// setting, not an undo step.
    static func planSetTarget(_ db: Database, _ chunk: LibraryOpChunk) throws -> Plan {
        let payload = chunk.header.payload
        if let target = payload.target {
            guard let row = try CollectionRows.fetch(db, id: target), row.isLive, row.kind == .manual else {
                throw invalid(chunk, "the target is a collection or the quick collection")
            }
        }
        let target = payload.target
        return Plan(outcome: .applied, payload: payload) { db, _ in
            try CollectionRows.setTarget(db, target)
        }
    }

    // MARK: Undo and redo of definition ops

    /// The stored payload of an undo/redo op: what the controller sent, plus what happened.
    static func moved(_ chunk: LibraryOpChunk, source: LibraryOpRows.Stored, outcome: BatchItemStatus) -> LibraryOpPayload {
        var payload = chunk.header.payload
        payload.collection = source.payload.collection
        payload.outcome = outcome
        return payload
    }

    /// Undo of a create tombstones the collection (its included photos stay as dormant members);
    /// redo brings it back.
    static func planCreateMove(_ db: Database, _ chunk: LibraryOpChunk, source: LibraryOpRows.Stored, undo: Bool) throws -> Plan {
        guard let id = source.payload.collection, let row = try CollectionRows.fetch(db, id: id) else {
            throw invalid(chunk, "the source op's collection does not exist")
        }
        if undo {
            guard row.isLive else { return Plan(outcome: .skipped, payload: moved(chunk, source: source, outcome: .skipped)) }
            // A set that got collections since is kept and reported (the list is LIFO, so this
            // means something outside the list changed it).
            guard try CollectionRows.liveSubtree(db, of: id).count == 1 else {
                return Plan(outcome: .conflict, payload: moved(chunk, source: source, outcome: .conflict))
            }
            let wasTarget = try CollectionRows.target(db) == id
            var payload = moved(chunk, source: source, outcome: .reverted)
            if wasTarget {
                payload.clearedTarget = true
                payload.beforeTarget = id
            }
            return Plan(outcome: .reverted, payload: payload) { db, sequence in
                try CollectionRows.setDeleted(db, collection: id, sequence: sequence.rawValue)
                if wasTarget { try CollectionRows.setTarget(db, nil) }
            }
        }
        guard !row.isLive else { return Plan(outcome: .skipped, payload: moved(chunk, source: source, outcome: .skipped)) }
        if let parent = row.parentID {
            guard let parentRow = try CollectionRows.fetch(db, id: parent), parentRow.isLive else {
                return Plan(outcome: .conflict, payload: moved(chunk, source: source, outcome: .conflict))
            }
        }
        guard try !CollectionRows.siblingExists(db, parent: row.parentID, key: CollectionName.key(row.name), excluding: id) else {
            return Plan(outcome: .conflict, payload: moved(chunk, source: source, outcome: .conflict))
        }
        return Plan(outcome: .reapplied, payload: moved(chunk, source: source, outcome: .reapplied)) { db, _ in
            try CollectionRows.setDeleted(db, collection: id, sequence: nil)
        }
    }

    static func planRenameMove(_ db: Database, _ chunk: LibraryOpChunk, source: LibraryOpRows.Stored, undo: Bool) throws -> Plan {
        guard let id = source.payload.collection, let after = source.payload.name, let before = source.payload.beforeName,
              let row = try CollectionRows.fetch(db, id: id)
        else { throw invalid(chunk, "the source rename is incomplete") }
        let from = undo ? after : before
        let to = undo ? before : after
        let done: BatchItemStatus = undo ? .reverted : .reapplied
        if row.isLive, sameText(row.name, to) { return Plan(outcome: .skipped, payload: moved(chunk, source: source, outcome: .skipped)) }
        guard row.isLive, sameText(row.name, from),
              try !CollectionRows.siblingExists(db, parent: row.parentID, key: CollectionName.key(to), excluding: id)
        else { return Plan(outcome: .conflict, payload: moved(chunk, source: source, outcome: .conflict)) }
        return Plan(outcome: done, payload: moved(chunk, source: source, outcome: done)) { db, _ in
            try rename(db, id, to: to)
        }
    }

    static func planParentMove(_ db: Database, _ chunk: LibraryOpChunk, source: LibraryOpRows.Stored, undo: Bool) throws -> Plan {
        guard let id = source.payload.collection, let row = try CollectionRows.fetch(db, id: id) else {
            throw invalid(chunk, "the source op's collection does not exist")
        }
        let from = undo ? source.payload.parent : source.payload.beforeParent
        let to = undo ? source.payload.beforeParent : source.payload.parent
        let done: BatchItemStatus = undo ? .reverted : .reapplied
        if row.isLive, row.parentID == to { return Plan(outcome: .skipped, payload: moved(chunk, source: source, outcome: .skipped)) }
        guard row.isLive, row.parentID == from, try moveProblem(db, row, under: to) == nil else {
            return Plan(outcome: .conflict, payload: moved(chunk, source: source, outcome: .conflict))
        }
        return Plan(outcome: done, payload: moved(chunk, source: source, outcome: done)) { db, _ in
            try setParent(db, id, to)
        }
    }

    /// Undo of a delete clears the tombstones of everything the delete removed (all or nothing:
    /// a name taken meanwhile keeps everything deleted and is reported); redo deletes again.
    static func planDeleteMove(_ db: Database, _ chunk: LibraryOpChunk, source: LibraryOpRows.Stored, undo: Bool) throws -> Plan {
        guard let deleted = source.payload.deleted, !deleted.isEmpty else { throw invalid(chunk, "the source delete names no collection") }
        var rows: [CollectionRow] = []
        for id in deleted {
            guard let row = try CollectionRows.fetch(db, id: id) else { throw invalid(chunk, "a collection of the source delete does not exist") }
            rows.append(row)
        }
        if undo {
            let tombstoned = rows.filter { !$0.isLive }
            guard !tombstoned.isEmpty else { return Plan(outcome: .skipped, payload: moved(chunk, source: source, outcome: .skipped)) }
            let restoring = Set(tombstoned.map(\.id))
            for row in tombstoned {
                if let parent = row.parentID, !restoring.contains(parent) {
                    guard let parentRow = try CollectionRows.fetch(db, id: parent), parentRow.isLive else {
                        return Plan(outcome: .conflict, payload: moved(chunk, source: source, outcome: .conflict))
                    }
                }
                if try CollectionRows.siblingExists(db, parent: row.parentID, key: CollectionName.key(row.name), excluding: row.id) {
                    return Plan(outcome: .conflict, payload: moved(chunk, source: source, outcome: .conflict))
                }
            }
            // The target the delete reset comes back with its collection, unless the user chose
            // another target meanwhile.
            var restoreTarget: CollectionID?
            if source.payload.clearedTarget == true, let before = source.payload.beforeTarget, restoring.contains(before),
               try CollectionRows.target(db) == nil, rows.first(where: { $0.id == before })?.kind == .manual {
                restoreTarget = before
            }
            var payload = moved(chunk, source: source, outcome: .reverted)
            payload.target = restoreTarget
            let restoredTarget = restoreTarget
            return Plan(outcome: .reverted, payload: payload) { db, _ in
                for row in tombstoned { try CollectionRows.setDeleted(db, collection: row.id, sequence: nil) }
                if let restoredTarget { try CollectionRows.setTarget(db, restoredTarget) }
            }
        }
        let live = rows.filter(\.isLive)
        guard !live.isEmpty else { return Plan(outcome: .skipped, payload: moved(chunk, source: source, outcome: .skipped)) }
        let target = try CollectionRows.target(db)
        let clearsTarget = target.map { id in live.contains { $0.id == id } } ?? false
        var payload = moved(chunk, source: source, outcome: .reapplied)
        if clearsTarget {
            payload.clearedTarget = true
            payload.beforeTarget = target
        }
        return Plan(outcome: .reapplied, payload: payload) { db, sequence in
            for row in live { try CollectionRows.setDeleted(db, collection: row.id, sequence: sequence.rawValue) }
            if clearsTarget { try CollectionRows.setTarget(db, nil) }
        }
    }

    static func planSetRuleMove(_ db: Database, _ chunk: LibraryOpChunk, source: LibraryOpRows.Stored, undo: Bool) throws -> Plan {
        guard let id = source.payload.collection, let after = source.payload.rule, let before = source.payload.beforeRule,
              let row = try CollectionRows.fetch(db, id: id)
        else { throw invalid(chunk, "the source rule edit is incomplete") }
        let from = undo ? after : before
        let to = undo ? before : after
        let done: BatchItemStatus = undo ? .reverted : .reapplied
        if row.isLive, row.rule == to { return Plan(outcome: .skipped, payload: moved(chunk, source: source, outcome: .skipped)) }
        guard row.isLive, row.kind == .smart, row.rule == from else {
            return Plan(outcome: .conflict, payload: moved(chunk, source: source, outcome: .conflict))
        }
        return Plan(outcome: done, payload: moved(chunk, source: source, outcome: done)) { db, _ in
            try CollectionRows.setRule(db, collection: id, bytes: to)
        }
    }
}
