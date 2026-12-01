import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// Reads of descriptive metadata, keywords and templates (S19c). Everything comes from the
/// Saved heads: a pending change is never shown as stored.
enum DescriptiveQueries {
    static let sliceSize = 256

    /// The values a file declared at import (`assets.metadata`, the `v:2` keys), decoded
    /// leniently for display: a missing or damaged value is "no value".
    struct FileValues: Decodable {
        let title: String?
        let caption: String?
        let creator: String?
        let copyright: String?
        let sublocation: String?
        let city: String?
        let state: String?
        let country: String?

        static func decode(_ data: Data?) -> [DescriptiveField: String] {
            guard let data, let decoded = try? JSONDecoder().decode(FileValues.self, from: data) else { return [:] }
            var values: [DescriptiveField: String] = [:]
            values[.title] = decoded.title
            values[.caption] = decoded.caption
            values[.creator] = decoded.creator
            values[.copyright] = decoded.copyright
            values[.sublocation] = decoded.sublocation
            values[.city] = decoded.city
            values[.state] = decoded.state
            values[.country] = decoded.country
            return values
        }
    }

    /// A decoded set per distinct hash within one read (sets are shared by many photos).
    struct SetCache {
        private var sets: [SHA256Digest: DescriptiveSet] = [:]

        mutating func set(hash: DatabaseValue, body: DatabaseValue) throws -> (DescriptiveSet, SHA256Digest?) {
            guard let digest = try StoredValues.optionalDigest(hash, column: "descriptive_hash") else { return (.empty, nil) }
            if let cached = sets[digest] { return (cached, digest) }
            guard case .blob(let bytes) = body.storage else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "a revision names a descriptive set that is not stored")
            }
            let decoded = try DescriptiveSets.decode(bytes, hash: digest)
            sets[digest] = decoded
            return (decoded, digest)
        }
    }

    static func heads(_ db: Database, variants: [VariantID]) throws -> [DescriptiveHead] {
        var cache = SetCache()
        var heads: [DescriptiveHead] = []
        heads.reserveCapacity(variants.count)
        var start = 0
        while start < variants.count {
            let slice = variants[start..<min(start + sliceSize, variants.count)]
            start += slice.count
            let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ",")
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT v.variant_id, v.head_revision, v.generation, \(MetadataColumns.select("r", available: true)),
                           r.descriptive_hash, s.body
                    FROM variants v JOIN revisions r ON r.revision_id = v.head_revision AND r.variant_id = v.variant_id
                    LEFT JOIN descriptive_sets s ON s.descriptive_hash = r.descriptive_hash
                    WHERE v.variant_id IN (\(placeholders))
                    """,
                arguments: StatementArguments(slice.map { StoredValues.blob($0) })
            )
            for row in rows {
                let (set, hash) = try cache.set(hash: row["descriptive_hash"], body: row["body"])
                heads.append(DescriptiveHead(
                    variantID: try StoredValues.entityID(row["variant_id"], column: "variant_id"),
                    head: try StoredValues.entityID(row["head_revision"], column: "head_revision"),
                    generation: try VariantGeneration(try StoredValues.integer(row["generation"], column: "generation")),
                    metadata: try MetadataColumns.decode(row), set: set, descriptiveHash: hash
                ))
            }
        }
        return heads
    }

    /// The panel summary: per field the one shown value or "mixed", and how many of the selected
    /// photos carry each live keyword.
    static func summary(_ db: Database, variants: [VariantID]) throws -> DescriptiveSelectionSummary {
        var cache = SetCache()
        var fields: [DescriptiveField: DescriptiveSelectionSummary.FieldState] = [:]
        var keywordCounts: [KeywordID: Int] = [:]
        var photoCount = 0
        var start = 0
        while start < variants.count {
            let slice = variants[start..<min(start + sliceSize, variants.count)]
            start += slice.count
            let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ",")
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT r.descriptive_hash, s.body, a.metadata
                    FROM variants v JOIN revisions r ON r.revision_id = v.head_revision AND r.variant_id = v.variant_id
                    JOIN assets a ON a.asset_id = v.asset_id
                    LEFT JOIN descriptive_sets s ON s.descriptive_hash = r.descriptive_hash
                    WHERE v.variant_id IN (\(placeholders))
                    """,
                arguments: StatementArguments(slice.map { StoredValues.blob($0) })
            )
            for row in rows {
                photoCount += 1
                let (set, _) = try cache.set(hash: row["descriptive_hash"], body: row["body"])
                let file = FileValues.decode(row["metadata"] as Data?)
                for field in DescriptiveField.allCases {
                    let value = set.effective(field, file: file)
                    switch fields[field] {
                    case nil:
                        fields[field] = .same(value)
                    case .same(let shown)?:
                        if shown.text != value.text {
                            fields[field] = .mixed
                        } else if shown.source != value.source {
                            // The same text from the file on one photo and from the catalog on
                            // another is shown without the "from file" note.
                            fields[field] = .same(DescriptiveValue(text: value.text, source: .catalog))
                        }
                    case .mixed?:
                        break
                    }
                }
                for keyword in set.keywords { keywordCounts[keyword, default: 0] += 1 }
            }
        }
        // A head may still name a tombstone (a per-photo undo of a delete step): never shown.
        let live = try liveKeywords(db, among: Array(keywordCounts.keys))
        return DescriptiveSelectionSummary(photoCount: photoCount, fields: fields, keywordCounts: keywordCounts.filter { live.contains($0.key) })
    }

    static func liveKeywords(_ db: Database, among ids: [KeywordID]) throws -> Set<KeywordID> {
        var live = Set<KeywordID>()
        var start = 0
        while start < ids.count {
            let slice = ids[start..<min(start + sliceSize, ids.count)]
            start += slice.count
            let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ",")
            let rows = try DatabaseValue.fetchAll(
                db, sql: "SELECT keyword_id FROM keywords WHERE deleted_sequence IS NULL AND keyword_id IN (\(placeholders))",
                arguments: StatementArguments(slice.map { StoredValues.blob($0) })
            )
            for value in rows { live.insert(try StoredValues.entityID(value, column: "keyword_id")) }
        }
        return live
    }

    /// Every live keyword with its direct count (heads that carry it) and its inclusive count
    /// (heads that carry it or a descendant, each photo once).
    static func keywordList(_ db: Database) throws -> [KeywordListEntry] {
        var inclusive: [KeywordID: Int] = [:]
        for row in try Row.fetchAll(db, sql: inclusiveCountsSQL) {
            inclusive[try StoredValues.entityID(row["ancestor"], column: "ancestor")] = Int(try StoredValues.integer(row["photos"], column: "photos"))
        }
        return try Row.fetchAll(db, sql: keywordListSQL).map { row in
            let state = try KeywordRows.decode(row)
            return KeywordListEntry(
                keyword: Keyword(id: state.id, parentID: state.parentID, attributes: state.attributes, isDeleted: false),
                directCount: Int(try StoredValues.integer(row["direct_count"], column: "direct_count")),
                inclusiveCount: inclusive[state.id] ?? 0
            )
        }
    }

    /// ADR-115 area review finding 8: photos removed from the catalog keep their `variant_keywords`
    /// rows (an exact undo of Remove needs them) but count nowhere, as in every Library result.
    /// `removed_variants` (v8) always exists where `keywords` (v9) does.
    static let keywordListSQL = """
        SELECT k.keyword_id, k.parent_id, k.name, k.synonyms, k.include_on_export, k.export_parents, k.export_synonyms, k.is_person,
               k.deleted_sequence, (SELECT count(*) FROM variant_keywords vk WHERE vk.keyword_id = k.keyword_id
                 AND NOT EXISTS(SELECT 1 FROM removed_variants x WHERE x.variant_id = vk.variant_id)) AS direct_count
        FROM keywords k WHERE k.deleted_sequence IS NULL ORDER BY k.lookup, k.keyword_id
        """

    /// `up` pairs every live keyword with itself and each of its ancestors (UNION, so even a
    /// damaged cyclic chain terminates); the join counts each photo once per ancestor.
    static let inclusiveCountsSQL = """
        WITH RECURSIVE up(keyword_id, ancestor) AS (
          SELECT keyword_id, keyword_id FROM keywords WHERE deleted_sequence IS NULL
          UNION
          SELECT up.keyword_id, k.parent_id FROM up JOIN keywords k ON k.keyword_id = up.ancestor WHERE k.parent_id IS NOT NULL
        )
        SELECT up.ancestor AS ancestor, count(DISTINCT vk.variant_id) AS photos
        FROM up JOIN variant_keywords vk ON vk.keyword_id = up.keyword_id
        WHERE NOT EXISTS(SELECT 1 FROM removed_variants x WHERE x.variant_id = vk.variant_id)
        GROUP BY up.ancestor
        """

    /// Autocomplete: live keywords whose lookup key starts with the prefix's key, by lookup key.
    /// A range on `keywords_lookup` (binary collation: every key with the prefix sorts below the
    /// prefix followed by U+10FFFF).
    static func suggestions(_ db: Database, prefix: String, limit: Int) throws -> [Keyword] {
        guard let name = KeywordName.normalized(prefix), limit > 0 else { return [] }
        let key = KeywordName.lookup(name)
        return try Row.fetchAll(
            db, sql: suggestionsSQL, arguments: [key, key + "\u{10FFFF}", Int64(min(limit, 64))]
        ).map { row in
            let state = try KeywordRows.decode(row)
            return Keyword(id: state.id, parentID: state.parentID, attributes: state.attributes, isDeleted: false)
        }
    }

    static let suggestionsSQL = """
        SELECT keyword_id, parent_id, name, synonyms, include_on_export, export_parents, export_synonyms, is_person, deleted_sequence
        FROM keywords WHERE lookup >= ? AND lookup < ? AND deleted_sequence IS NULL ORDER BY lookup, keyword_id LIMIT ?
        """

    /// Variants whose Saved head carries any of the keywords (from the mirror), by variant ID bytes.
    static func variantsCarrying(_ db: Database, keywords: [KeywordID]) throws -> [VariantID] {
        var found = Set<VariantID>()
        var start = 0
        while start < keywords.count {
            let slice = keywords[start..<min(start + sliceSize, keywords.count)]
            start += slice.count
            let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ",")
            let rows = try DatabaseValue.fetchAll(
                db, sql: "SELECT DISTINCT variant_id FROM variant_keywords WHERE keyword_id IN (\(placeholders))",
                arguments: StatementArguments(slice.map { StoredValues.blob($0) })
            )
            for value in rows { found.insert(try StoredValues.entityID(value, column: "variant_id")) }
        }
        return found.sorted { $0.networkOrderBytes.lexicographicallyPrecedes($1.networkOrderBytes) }
    }
}
