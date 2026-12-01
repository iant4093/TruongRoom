import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// S19b: collections, membership, Remove from Catalog and the generic Library undo list on
/// schema 8 catalogs. Each chunk is one writer transaction with the S05 error mapping; barrier L2
/// pauses after its rows are written and before COMMIT (UI-test launches only).
extension GRDBCatalogStore: CollectionStore {
    /// Schema 8 (S19b; dispatched as 9) has collections, Library ops, tombstones and the folder journal.
    var hasLibraryOrganization: Bool { summary.schemaVersion.rawValue >= V8LibrarySchema.version }

    public var collectionStore: (any CollectionStore)? {
        hasLibraryOrganization ? self : nil
    }

    public func commitLibraryOpChunk(_ chunk: LibraryOpChunk) async throws -> LibraryOpAcknowledgement {
        // S20c: VC1 / ST1 sit just before L2 for the copy and stack commands (anchored kills).
        let specific = FaultBarrier.inTransaction(forOpKind: chunk.header.kind)
        let barriers = self.barriers
        return try await editWrite("commit \(chunk.commandKind)", barrier: .l2) { db in
            let acknowledgement = try LibraryOpTransactions.commit(db, chunk)
            if let specific { barriers?.reach(specific) }
            return acknowledgement
        }
    }

    public func collectionsSnapshot() async throws -> CollectionsSnapshot {
        guard hasLibraryOrganization else { return .empty }
        let metadataColumns = hasMetadataColumns
        return try await read("read collections") { db in try CollectionQueries.snapshot(db, metadataColumns: metadataColumns) }
    }

    public func libraryUndoTops() async throws -> LibraryUndoTops {
        guard hasLibraryOrganization else { return .empty }
        return try await read("read the Library undo lists") { db in try LibraryUndoList.tops(db) }
    }

    public func libraryOpItems(_ opID: LibraryOpID, from: Int, limit: Int) async throws -> [LibraryOpItemOutcome] {
        guard hasLibraryOrganization, limit > 0 else { return [] }
        return try await read("read Library op items") { db in try LibraryOpRows.items(db, op: opID, from: max(0, from), limit: min(limit, 4096)) }
    }

    public func collectionMembers(_ id: CollectionID) async throws -> [VariantID] {
        guard hasLibraryOrganization else { return [] }
        return try await read("read collection members") { db in try CollectionQueries.members(db, collection: id) }
    }

    public func members(among variants: [VariantID], of id: CollectionID) async throws -> Set<VariantID> {
        guard hasLibraryOrganization, !variants.isEmpty else { return [] }
        return try await read("read collection membership") { db in try CollectionQueries.members(db, among: variants, of: id) }
    }
}

/// Reads of the Collections and Catalog panels (S19 brief sections 3.2 and 4).
enum CollectionQueries {
    /// Smart collections counted per snapshot (each count is one filtered scan of the catalog);
    /// a catalog with more shows the rest without a count.
    static let maximumSmartCounts = 64
    /// Collection sets counted per snapshot (the distinct photos of everything inside each).
    static let maximumSetCounts = 64

    static func snapshot(_ db: Database, metadataColumns: Bool) throws -> CollectionsSnapshot {
        let schema = try GRDBCatalogStore.querySchema(db, metadataColumns: metadataColumns)
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT \(CollectionRows.columns),
                       (SELECT count(*) FROM collection_members m WHERE m.collection_id = c.collection_id
                         AND NOT EXISTS(SELECT 1 FROM removed_variants x WHERE x.variant_id = m.variant_id)) AS member_count
                FROM collections c WHERE c.deleted_sequence IS NULL
                """
        )
        var records: [CollectionRecord] = []
        var quickID: CollectionID?
        var quickCount = 0
        var smartCounted = 0
        var setsCounted = 0
        let codec = StrictLibraryRuleCodec()
        for row in rows {
            let stored = try CollectionRows.decode(row)
            let members = Int(row["member_count"] as Int64)
            switch stored.kind {
            case .quick:
                quickID = stored.id
                quickCount = members
            case .set:
                // The distinct photos of every collection and smart collection inside the set.
                var count: Int?
                if setsCounted < maximumSetCounts {
                    setsCounted += 1
                    // ADR-115 area review finding 10a: a set that cannot be resolved (more
                    // collections inside than a source may hold) shows no count; it never makes
                    // the whole panel fail. A database error still fails the read.
                    do {
                        let query = try LibraryRuleCompiler.compileTotal(try LibrarySourceResolver.resolve(db, .collection(stored.id)), schema: schema)
                        count = try Int.fetchOne(db, sql: query.sql, arguments: GRDBCatalogStore.statementArguments(query.arguments))
                    } catch let error as PhotoError where error.code == .invalidInput {
                        count = nil
                    }
                }
                records.append(CollectionRecord(id: stored.id, kind: .set, parentID: stored.parentID, name: stored.name, photoCount: count,
                                                createdSequence: stored.createdSequence))
            case .manual:
                records.append(CollectionRecord(id: stored.id, kind: .manual, parentID: stored.parentID, name: stored.name, photoCount: members,
                                                createdSequence: stored.createdSequence))
            case .smart:
                var rule: LibraryRule?
                var state = SmartRuleState.damaged
                if let bytes = stored.rule {
                    do {
                        rule = try codec.decode(bytes, context: .read)
                        state = .readable
                    } catch {
                        // A rule from a newer build is shown, never partly evaluated (brief 2.6).
                        state = ((error as Any) as? PhotoError)?.code == .unsupportedOperation ? .needsNewerBuild : .damaged
                    }
                }
                var count: Int?
                if let rule, smartCounted < maximumSmartCounts {
                    let query = try LibraryRuleCompiler.compileTotal(.smart(rule), schema: schema)
                    count = try Int.fetchOne(db, sql: query.sql, arguments: GRDBCatalogStore.statementArguments(query.arguments))
                    smartCounted += 1
                }
                records.append(CollectionRecord(id: stored.id, kind: .smart, parentID: stored.parentID, name: stored.name, photoCount: count,
                                                rule: rule, ruleState: state, createdSequence: stored.createdSequence))
            }
        }
        // A stored target that is no longer a live collection reads as the quick collection.
        var target = try CollectionRows.target(db)
        if let id = target, !records.contains(where: { $0.id == id && $0.kind == .manual }) { target = nil }
        let all = try LibraryRuleCompiler.compileTotal(.all, schema: schema)
        let previous = try LibraryRuleCompiler.compileTotal(try LibrarySourceResolver.resolve(db, .previousImport), schema: schema)
        return CollectionsSnapshot(
            collections: records, quickCollectionID: quickID, quickCount: quickCount, targetID: target,
            allPhotographsCount: try Int.fetchOne(db, sql: all.sql, arguments: GRDBCatalogStore.statementArguments(all.arguments)) ?? 0,
            previousImportCount: try Int.fetchOne(db, sql: previous.sql, arguments: GRDBCatalogStore.statementArguments(previous.arguments)) ?? 0
        )
    }

    /// Members that are in the catalog, in position order.
    static func members(_ db: Database, collection: CollectionID) throws -> [VariantID] {
        try DatabaseValue.fetchAll(
            db,
            sql: """
                SELECT m.variant_id FROM collection_members m
                WHERE m.collection_id = ? AND NOT EXISTS(SELECT 1 FROM removed_variants x WHERE x.variant_id = m.variant_id)
                ORDER BY m.position
                """,
            arguments: [StoredValues.blob(collection)]
        ).map { try StoredValues.entityID($0, column: "variant_id") }
    }

    static func members(_ db: Database, among variants: [VariantID], of collection: CollectionID) throws -> Set<VariantID> {
        var result = Set<VariantID>()
        var start = 0
        while start < variants.count {
            let slice = variants[start..<min(start + 256, variants.count)]
            start += slice.count
            let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ",")
            var arguments: [DatabaseValue] = [StoredValues.blob(collection)]
            arguments += slice.map { StoredValues.blob($0) }
            let found: [VariantID] = try DatabaseValue.fetchAll(
                db, sql: "SELECT variant_id FROM collection_members WHERE collection_id = ? AND variant_id IN (\(placeholders))",
                arguments: StatementArguments(arguments)
            ).map { try StoredValues.entityID($0, column: "variant_id") }
            result.formUnion(found)
        }
        return result
    }
}
