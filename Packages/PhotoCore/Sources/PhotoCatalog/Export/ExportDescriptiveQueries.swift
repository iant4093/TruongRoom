import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// S21e: the descriptive metadata of the revisions export items name (their frozen revisions),
/// with the definitions of the keywords those revisions carry. Read-only; no schema change.
enum ExportDescriptiveQueries {
    static let sliceSize = 128

    static func frozen(_ db: Database, revisions: [FrozenRevisionKey]) throws -> [FrozenDescriptive] {
        struct Pending {
            let key: FrozenRevisionKey
            let hash: SHA256Digest?
            let set: DescriptiveSet
            let file: [DescriptiveField: String]
        }
        var cache = DescriptiveQueries.SetCache()
        var pending: [Pending] = []
        var seen = Set<FrozenRevisionKey>()
        let distinct = revisions.filter { seen.insert($0).inserted }
        var start = 0
        while start < distinct.count {
            let slice = distinct[start..<min(start + sliceSize, distinct.count)]
            start += slice.count
            let wanted = Set(slice)
            let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ",")
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT r.revision_id, r.variant_id, r.descriptive_hash, s.body, a.metadata
                    FROM revisions r JOIN variants v ON v.variant_id = r.variant_id JOIN assets a ON a.asset_id = v.asset_id
                    LEFT JOIN descriptive_sets s ON s.descriptive_hash = r.descriptive_hash
                    WHERE r.revision_id IN (\(placeholders))
                    """,
                arguments: StatementArguments(slice.map { StoredValues.blob($0.revisionID) })
            )
            for row in rows {
                let key = FrozenRevisionKey(revisionID: try StoredValues.entityID(row["revision_id"], column: "revision_id"),
                                            variantID: try StoredValues.entityID(row["variant_id"], column: "variant_id"))
                // A revision of another variant than the one named is not the item's revision.
                guard wanted.contains(key) else { continue }
                let (set, hash) = try cache.set(hash: row["descriptive_hash"], body: row["body"])
                pending.append(Pending(key: key, hash: hash, set: set, file: DescriptiveQueries.FileValues.decode(row["metadata"] as Data?)))
            }
        }
        let definitions = try keywordClosure(db, of: Array(Set(pending.flatMap(\.set.keywords))))
        return pending.map { entry in
            // The item's own keywords and their ancestors, in a stable order (ID bytes).
            var needed = Set<KeywordID>()
            for id in entry.set.keywords {
                var current: KeywordID? = id
                var steps = 0
                while let next = current, steps <= KeywordTree.maximumDepth, needed.insert(next).inserted {
                    current = definitions[next]?.parentID
                    steps += 1
                }
            }
            let keywords = needed.compactMap { definitions[$0] }
                .sorted { $0.id.networkOrderBytes.lexicographicallyPrecedes($1.id.networkOrderBytes) }
            return FrozenDescriptive(revisionID: entry.key.revisionID, variantID: entry.key.variantID, descriptiveHash: entry.hash,
                                     set: entry.set, file: entry.file, keywords: keywords)
        }
    }

    /// The rows of `ids` and of every ancestor of them, tombstones included, level by level (at most
    /// ``KeywordTree/maximumDepth`` levels, so a damaged cyclic chain terminates).
    static func keywordClosure(_ db: Database, of ids: [KeywordID]) throws -> [KeywordID: Keyword] {
        var found: [KeywordID: Keyword] = [:]
        var frontier = ids
        var level = 0
        while !frontier.isEmpty, level <= KeywordTree.maximumDepth {
            var next: [KeywordID] = []
            var start = 0
            while start < frontier.count {
                let slice = frontier[start..<min(start + DescriptiveQueries.sliceSize, frontier.count)]
                start += slice.count
                let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ",")
                let rows = try Row.fetchAll(
                    db, sql: "SELECT \(KeywordRows.columns) FROM keywords WHERE keyword_id IN (\(placeholders))",
                    arguments: StatementArguments(slice.map { StoredValues.blob($0) })
                )
                for row in rows {
                    let state = try KeywordRows.decode(row)
                    found[state.id] = Keyword(id: state.id, parentID: state.parentID, attributes: state.attributes, isDeleted: state.isDeleted)
                    if let parent = state.parentID, found[parent] == nil { next.append(parent) }
                }
            }
            frontier = Array(Set(next)).filter { found[$0] == nil }
            level += 1
        }
        return found
    }
}

/// S21e: export items read the descriptive metadata of their frozen revisions.
extension GRDBCatalogStore {
    public func frozenDescriptives(_ revisions: [FrozenRevisionKey]) async throws -> [FrozenDescriptive] {
        guard hasDescriptiveTables, !revisions.isEmpty else { return [] }
        return try await read("read frozen export metadata") { db in try ExportDescriptiveQueries.frozen(db, revisions: revisions) }
    }
}
