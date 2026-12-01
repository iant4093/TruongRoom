import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// S20c reads of virtual copies and stacks on schema 11 catalogs (planning reads of the
/// application; the commands are Library ops through ``CollectionStore``).
extension GRDBCatalogStore: VariantStackStore {
    /// Schema 11 (S20c) has virtual copies and stacks.
    var hasVariantsAndStacks: Bool { summary.schemaVersion.rawValue >= V10VariantsStacksSchema.version }

    public var variantStackStore: (any VariantStackStore)? {
        hasVariantsAndStacks ? self : nil
    }

    public func stacks(containing variants: [VariantID]) async throws -> [StackSnapshot] {
        guard hasVariantsAndStacks, !variants.isEmpty else { return [] }
        return try await read("read stacks") { db in try StackQueries.snapshots(db, containing: variants) }
    }

    public func variantRecords(_ variants: [VariantID]) async throws -> [VariantRecord] {
        guard hasVariantsAndStacks, !variants.isEmpty else { return [] }
        return try await read("read variants") { db in try StackQueries.records(db, variants) }
    }

    public func liveCopies(ofMasters variants: [VariantID]) async throws -> [VariantID] {
        guard hasVariantsAndStacks, !variants.isEmpty else { return [] }
        return try await read("read virtual copies") { db in try StackQueries.liveCopies(db, ofMasters: variants) }
    }
}

enum StackQueries {
    static let notRemoved = "NOT EXISTS(SELECT 1 FROM removed_variants x WHERE x.variant_id = sm.variant_id)"

    /// Stacks group in All Photographs and in folders when no filter rule is active (U20-6); with a
    /// filter, or in a collection, every member shows by itself.
    static func arranges(_ request: LibraryQueryRequest) -> Bool {
        guard request.rule == nil else { return false }
        switch request.source {
        case .allPhotographs, .folder: return true
        case .quickCollection, .previousImport, .collection: return false
        }
    }

    /// The live members of every active stack (≥2 live members) with their positions and state.
    static func displayMembers(_ db: Database) throws -> [VariantID: StackDisplayMember] {
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT sm.variant_id, sm.stack_id, sm.position, s.collapsed FROM stack_members sm
                JOIN stacks s ON s.stack_id = sm.stack_id WHERE \(notRemoved)
                """
        )
        var byStack: [StackID: [(VariantID, Int, Bool)]] = [:]
        for row in rows {
            let stack: StackID = try StoredValues.entityID(row["stack_id"], column: "stack_id")
            let variant: VariantID = try StoredValues.entityID(row["variant_id"], column: "variant_id")
            byStack[stack, default: []].append((variant, Int(row["position"] as Int64), (row["collapsed"] as Int64) == 1))
        }
        var result: [VariantID: StackDisplayMember] = [:]
        for (stack, members) in byStack where members.count >= 2 {
            for (variant, position, collapsed) in members {
                result[variant] = StackDisplayMember(stack: stack, position: position, collapsed: collapsed)
            }
        }
        return result
    }

    /// Stack badges of the given variants (live members only; dormant rows are not counted).
    static func memberships(_ db: Database, of variants: [VariantID]) throws -> [VariantID: StackMembership] {
        guard !variants.isEmpty else { return [:] }
        let placeholders = Array(repeating: "?", count: variants.count).joined(separator: ",")
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT sm.variant_id, sm.stack_id, s.collapsed,
                       (SELECT count(*) FROM stack_members o WHERE o.stack_id = sm.stack_id AND o.position < sm.position
                          AND NOT EXISTS(SELECT 1 FROM removed_variants x WHERE x.variant_id = o.variant_id)) AS live_index,
                       (SELECT count(*) FROM stack_members o WHERE o.stack_id = sm.stack_id
                          AND NOT EXISTS(SELECT 1 FROM removed_variants x WHERE x.variant_id = o.variant_id)) AS live_count
                FROM stack_members sm JOIN stacks s ON s.stack_id = sm.stack_id
                WHERE sm.variant_id IN (\(placeholders)) AND \(notRemoved)
                """,
            arguments: StatementArguments(variants.map { StoredValues.blob($0) })
        )
        var result: [VariantID: StackMembership] = [:]
        for row in rows {
            let variant: VariantID = try StoredValues.entityID(row["variant_id"], column: "variant_id")
            result[variant] = StackMembership(
                stack: try StoredValues.entityID(row["stack_id"], column: "stack_id"), liveIndex: Int(row["live_index"] as Int64),
                liveCount: Int(row["live_count"] as Int64), collapsed: (row["collapsed"] as Int64) == 1
            )
        }
        return result
    }

    static func snapshots(_ db: Database, containing variants: [VariantID]) throws -> [StackSnapshot] {
        var ids: [StackID] = []
        var start = 0
        while start < variants.count {
            let slice = variants[start..<min(start + 256, variants.count)]
            start += slice.count
            let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ",")
            let found: [StackID] = try DatabaseValue.fetchAll(
                db, sql: "SELECT DISTINCT stack_id FROM stack_members WHERE variant_id IN (\(placeholders))",
                arguments: StatementArguments(slice.map { StoredValues.blob($0) })
            ).map { try StoredValues.entityID($0, column: "stack_id") }
            for id in found where !ids.contains(id) { ids.append(id) }
        }
        var result: [StackSnapshot] = []
        for id in ids {
            guard let stored = try StackRows.fetch(db, id) else { continue }
            result.append(StackSnapshot(state: stored.state, live: try StackRows.live(db, stored.state.members), createdSequence: stored.createdSequence))
        }
        return result
    }

    static func records(_ db: Database, _ variants: [VariantID]) throws -> [VariantRecord] {
        var result: [VariantRecord] = []
        for id in variants {
            guard let stored = try VariantRows.fetch(db, id) else { continue }
            result.append(VariantRecord(
                variantID: id, assetID: stored.assetID, label: stored.label, copyOf: stored.copyOf, removed: try VariantRows.isRemoved(db, id),
                fileName: try VariantRows.fileName(db, asset: stored.assetID)
            ))
        }
        return result
    }

    /// Live copies of the assets whose master (a variant without `copy_of_variant`) is listed.
    static func liveCopies(_ db: Database, ofMasters variants: [VariantID]) throws -> [VariantID] {
        var result: [VariantID] = []
        var seen = Set(variants)
        for id in variants {
            guard let stored = try VariantRows.fetch(db, id), stored.copyOf == nil else { continue }
            let copies: [VariantID] = try DatabaseValue.fetchAll(
                db,
                sql: """
                    SELECT v.variant_id FROM variants v WHERE v.asset_id = ? AND v.copy_of_variant IS NOT NULL
                      AND NOT EXISTS(SELECT 1 FROM removed_variants x WHERE x.variant_id = v.variant_id)
                    ORDER BY v.created_sequence, v.variant_id
                    """,
                arguments: [StoredValues.blob(stored.assetID)]
            ).map { try StoredValues.entityID($0, column: "variant_id") }
            for copy in copies where seen.insert(copy).inserted { result.append(copy) }
        }
        return result
    }
}
