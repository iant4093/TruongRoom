import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// Grid queries (S03 brief section 5): one indexed query for the ordered ID list (10k IDs
/// are about 160 KB), and descriptors only for requested IDs.
extension GRDBCatalogStore: LibraryQuery {
    public var libraryQuery: (any LibraryQuery)? { self }

    public var librarySupport: LibrarySupport {
        Self.librarySupport(schemaVersion: Int64(summary.schemaVersion.rawValue))
    }

    /// Every schema from v2 (import tables) up to the newest this build writes shows its grid:
    /// later migrations only add tables and columns the grid queries do not need (v3 history,
    /// v4 metadata and batches, v5 backups, v6 export jobs, v7 preview-build intents, v8 S19b collections and Library ops), and an older catalog opened read-only until its
    /// verified-backup migration still shows its photos. The upper bound tracks
    /// ``CatalogSchema/supportedWriterLevel`` so a new migration cannot be forgotten here (the S06
    /// finding: a hard-coded 2...4 refused schema-5 catalogs).
    static func librarySupport(schemaVersion: Int64) -> LibrarySupport {
        switch schemaVersion {
        case ..<2: .needsMigration
        case 2...CatalogSchema.supportedWriterLevel: .supported
        default: .unsupportedSchema
        }
    }

    /// S19a: the filtered, sorted ID list. The rule and the sort become SQL only in
    /// ``LibraryRuleCompiler`` (whitelisted fragments, bound arguments); the total and the IDs
    /// are read in one snapshot. S19b: the source (a collection, smart collection, folder, the
    /// quick collection or the previous import) is looked up in the same snapshot, and photos
    /// removed from the catalog are in no result.
    public func variantIDs(matching request: LibraryQueryRequest) async throws -> LibraryQueryResult {
        try requireLibrarySupport()
        // An invalid rule is refused before anything is read.
        try request.rule?.validate()
        let metadataColumns = self.hasMetadataColumns
        return try await read("read filtered library order") { db in
            let schema = try GRDBCatalogStore.querySchema(db, metadataColumns: metadataColumns)
            let source = try LibrarySourceResolver.resolve(db, request.source)
            let query = try LibraryRuleCompiler.compile(request, source: source, schema: schema)
            let ordered: [VariantID] = try DatabaseValue.fetchAll(db, sql: query.sql, arguments: GRDBCatalogStore.statementArguments(query.arguments))
                .map { try StoredValues.entityID($0, column: "variant_id") }
            // S20c: stacks show together (a collapsed one by its top) in All Photographs and
            // folders without a filter; otherwise every member shows (U20-6). The total stays the
            // number of photos in the source.
            let ids = schema.hasStacks && StackQueries.arranges(request) ? StackDisplay.arrange(ordered, members: try StackQueries.displayMembers(db)) : ordered
            guard request.rule != nil else { return LibraryQueryResult(variantIDs: ids, totalCount: ordered.count) }
            let total = try LibraryRuleCompiler.compileTotal(source, schema: schema)
            let count = try Int.fetchOne(db, sql: total.sql, arguments: GRDBCatalogStore.statementArguments(total.arguments)) ?? 0
            return LibraryQueryResult(variantIDs: ids, totalCount: count)
        }
    }

    /// S19a "Metadata ▾": one column's values and counts under the request's rule, on the reader
    /// pool. Names equal up to canonical equivalence are merged (shown precomposed); a stored
    /// value of an unexpected JSON type counts as Unknown. ADR-115 area review finding 1: the
    /// source is looked up in the same snapshot as ``variantIDs(matching:)`` does, so the counts
    /// are the source's photos only, and removed photos count nowhere.
    public func facetCounts(matching request: LibraryFacetRequest) async throws -> [LibraryFacetCount] {
        try requireLibrarySupport()
        try request.rule?.validate()
        let metadataColumns = self.hasMetadataColumns
        let rows: [(DatabaseValue, Int)] = try await read("read library facet counts") { db in
            // Rehearsal: S19b's schema detection (tombstones too), as the S19a note asks S19b to adopt.
            let schema = try Self.querySchema(db, metadataColumns: metadataColumns)
            let source = try LibrarySourceResolver.resolve(db, request.source)
            let query = try LibraryRuleCompiler.compileFacets(request, source: source, schema: schema)
            return try Row.fetchAll(db, sql: query.sql, arguments: GRDBCatalogStore.statementArguments(query.arguments)).map { row in
                (row["facet_key"] as DatabaseValue, row["facet_count"] as Int)
            }
        }
        return Self.facetCounts(rows, column: request.column)
    }

    /// Maps grouped `(key, count)` rows to display-ordered values, merging canonically
    /// equivalent names.
    static func facetCounts(_ rows: [(DatabaseValue, Int)], column: LibraryMetadataColumn) -> [LibraryFacetCount] {
        var counts: [LibraryFacetValue: Int] = [:]
        for (key, count) in rows {
            let value: LibraryFacetValue
            switch (column, key.storage) {
            case (.camera, .string(let name)), (.lens, .string(let name)):
                value = .text(name.precomposedStringWithCanonicalMapping)
            case (.date, .int64(let day)):
                value = .day(day)
            case (.iso, .int64(let iso)) where iso >= 0 && iso <= Int64(LibraryRule.maximumISO):
                value = .iso(Int(iso))
            case (.iso, .double(let iso)) where iso == iso.rounded() && iso >= 0 && iso <= Double(LibraryRule.maximumISO):
                value = .iso(Int(iso))
            case (.focalLength, .int64(let length)):
                value = .focalLength(Double(length))
            case (.focalLength, .double(let length)) where length.isFinite:
                value = .focalLength(length)
            default:
                value = .unknown
            }
            counts[value, default: 0] += count
        }
        return counts.keys.sorted(by: LibraryFacetValue.displayOrder).map { LibraryFacetCount(value: $0, count: counts[$0] ?? 0) }
    }

    /// What the open catalog's schema offers the compiler, detected from the tables and columns
    /// (S20c adds `variants.baseline_revision` and `created_sequence` under a migration number
    /// assigned at its dispatch; `removed_variants` arrives with v8).
    static func querySchema(_ db: Database, metadataColumns: Bool) throws -> LibraryQuerySchema {
        let columns = Set(try db.columns(in: "variants").map(\.name))
        return LibraryQuerySchema(
            hasMetadataColumns: metadataColumns, hasBaselineRevision: columns.contains("baseline_revision"),
            hasCreatedSequence: columns.contains("created_sequence"), hasTombstones: try db.tableExists("removed_variants"),
            hasKeywords: try DescriptiveSchema.isPresent(db),
            hasVirtualCopies: columns.contains("copy_of_variant"), hasStacks: try db.tableExists("stack_members"),
            hasOfflineOriginals: try db.tableExists("offline_originals")
        )
    }

    static func statementArguments(_ arguments: [LibrarySQLArgument]) -> StatementArguments {
        StatementArguments(arguments.map { argument -> DatabaseValue in
            switch argument {
            case .integer(let value): value.databaseValue
            case .real(let value): value.databaseValue
            case .text(let value): value.databaseValue
            case .blob(let value): value.databaseValue
            }
        })
    }

    public func variantIDsInDisplayOrder() async throws -> [VariantID] {
        try requireLibrarySupport()
        return try await read("read library order") { db in
            // CROSS JOIN keeps assets as the outer loop, so assets_capture(capture_time, asset_id)
            // orders the scan and variants_asset(asset_id, variant_id) joins it without a temp
            // sort (EXPLAIN QUERY PLAN is asserted in the tests); NULL capture times first.
            // S19b: photos removed from the catalog are excluded (a primary-key probe per row).
            let notRemoved = try db.tableExists("removed_variants") ? " WHERE " + LibraryRuleCompiler.notRemoved : ""
            // S20c: an asset's variants in creation order (master first), over variants_asset_order.
            let schema = try GRDBCatalogStore.querySchema(db, metadataColumns: false)
            let variantOrder = schema.hasCreatedSequence ? "v.created_sequence, v.variant_id" : "v.variant_id"
            let ordered: [VariantID] = try DatabaseValue.fetchAll(
                db,
                sql: """
                    SELECT v.variant_id FROM assets a
                    CROSS JOIN variants v ON v.asset_id = a.asset_id\(notRemoved)
                    ORDER BY a.capture_time, a.asset_id, \(variantOrder)
                    """
            ).map { try StoredValues.entityID($0, column: "variant_id") }
            return schema.hasStacks ? StackDisplay.arrange(ordered, members: try StackQueries.displayMembers(db)) : ordered
        }
    }

    public func variantDescriptors(for ids: [VariantID]) async throws -> [VariantDescriptor] {
        try requireLibrarySupport()
        guard !ids.isEmpty else { return [] }
        let metadataColumns = MetadataColumns.select("r", available: hasMetadataColumns)
        return try await read("read library descriptors") { db in
            var descriptors: [VariantDescriptor] = []
            descriptors.reserveCapacity(ids.count)
            // S20c: copy names, the variant a copy was made from, live variants per asset, stacks.
            let schema = try GRDBCatalogStore.querySchema(db, metadataColumns: false)
            let liveFilter = schema.hasTombstones ? " AND NOT EXISTS(SELECT 1 FROM removed_variants x WHERE x.variant_id = w.variant_id)" : ""
            let variantColumns = "v.label, " + (schema.hasVirtualCopies ? "v.copy_of_variant" : "NULL AS copy_of_variant")
                + ", (SELECT count(*) FROM variants w WHERE w.asset_id = v.asset_id\(liveFilter)) AS variant_count"
            // S23c: photos imported from Lightroom whose original has never been on this Mac have no
            // location; they are described from `offline_originals` (schema ≥ 12).
            let hasOffline = try db.tableExists("offline_originals")
            let sharedColumns = """
                v.variant_id, a.asset_id, a.capture_time, a.width, a.height, a.orientation, a.metadata, a.source_hash, r.recipe_hash, \(metadataColumns),
                CASE WHEN instr(r.recipe, CAST('"id":"crop"' AS BLOB)) > 0
                       OR instr(r.recipe, CAST('"id":"perspective"' AS BLOB)) > 0 THEN r.recipe END AS crop_recipe,
                \(variantColumns)
                """
            var start = 0
            while start < ids.count {
                let slice = ids[start..<min(start + 256, ids.count)]
                start += slice.count
                let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ",")
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT \(sharedColumns), l.root_id, l.relative_path, l.availability
                        FROM variants v
                        JOIN assets a ON a.asset_id = v.asset_id
                        JOIN asset_locations l ON l.asset_id = a.asset_id AND l.is_primary = 1
                        LEFT JOIN revisions r ON r.revision_id = v.head_revision AND r.variant_id = v.variant_id
                        WHERE v.variant_id IN (\(placeholders))
                        """,
                    arguments: StatementArguments(slice.map { StoredValues.blob($0) })
                )
                var offlineRows: [Row] = []
                if hasOffline, rows.count < slice.count {
                    offlineRows = try Row.fetchAll(
                        db,
                        sql: """
                            SELECT \(sharedColumns), o.lr_root_id AS root_id, o.file_name AS relative_path, 'offline' AS availability
                            FROM variants v
                            JOIN assets a ON a.asset_id = v.asset_id
                            JOIN offline_originals o ON o.asset_id = a.asset_id AND o.state = 'offline'
                            LEFT JOIN revisions r ON r.revision_id = v.head_revision AND r.variant_id = v.variant_id
                            WHERE v.variant_id IN (\(placeholders))
                            """,
                        arguments: StatementArguments(slice.map { StoredValues.blob($0) })
                    )
                }
                let presentations = offlineRows.isEmpty ? [:] : try LightroomRelinkQueries.offlinePresentations(
                    db, ids: try offlineRows.map { try StoredValues.entityID($0["variant_id"], column: "variant_id") }
                )
                let stacks = schema.hasStacks ? try StackQueries.memberships(db, of: Array(slice)) : [:]
                for (row, offline) in rows.map({ ($0, false) }) + offlineRows.map({ ($0, true) }) {
                    let relativePath: String = row["relative_path"]
                    // S05a: the Saved head's flag, rating and label (badges, Quick Info).
                    let headMetadata: PhotoMetadata = if (row["recipe_hash"] as DatabaseValue).isNull { .unmarked } else { try MetadataColumns.decode(row) }
                    let metadata = DescriptorMetadata.decode(row["metadata"])
                    let variantID: VariantID = try StoredValues.entityID(row["variant_id"], column: "variant_id")
                    let assetID: AssetID = try StoredValues.entityID(row["asset_id"], column: "asset_id")
                    // S16: only a head with a `crop` (S16b: or `perspective`) operation has its recipe
                    // read here (the grid's camera-preview approximation); a recipe this build cannot
                    // read shows no crop.
                    var crop = CropValues.identity
                    var hasPerspective = false
                    if let recipe: Data = row["crop_recipe"],
                       let decoded = try? RevisionWriter.codec.decode(recipe, ownerAssetID: assetID, context: .read) {
                        crop = decoded.crop
                        hasPerspective = !decoded.perspective.isIdentity
                    }
                    descriptors.append(VariantDescriptor(
                        variantID: variantID,
                        assetID: assetID,
                        fileName: (relativePath as NSString).lastPathComponent,
                        // S23c: an offline Lightroom original's placeholder root is its Lightroom root's
                        // row ID, which no `source_roots` row has: nothing resolves it.
                        rootID: try StoredValues.entityID(row["root_id"], column: "root_id"),
                        relativePath: relativePath,
                        captureTime: row["capture_time"], width: row["width"], height: row["height"],
                        orientation: row["orientation"], camera: metadata.model ?? metadata.make, lens: metadata.lensModel,
                        availability: LocationAvailability(rawValue: row["availability"]) ?? .missing,
                        // S04: identity of a rendered grid preview (D4-14).
                        sourceHash: try StoredValues.optionalDigest(row["source_hash"], column: "source_hash"),
                        headRecipeHash: try StoredValues.optionalDigest(row["recipe_hash"], column: "recipe_hash"),
                        metadata: headMetadata, crop: crop, hasPerspective: hasPerspective,
                        variantLabel: row["label"],
                        copyOf: try StoredValues.optionalEntityID(row["copy_of_variant"], column: "copy_of_variant"),
                        assetVariantCount: Int(row["variant_count"] as Int64),
                        stack: stacks[variantID],
                        lightroomOffline: offline ? (presentations[variantID] ?? LightroomOfflinePresentation(preview: nil, hasSmartPreview: false)) : nil
                    ))
                }
            }
            return descriptors
        }
    }

    public func sourceRootRecords() async throws -> [SourceRootRecord] {
        try requireLibrarySupport()
        return try await read("read source roots") { db in
            try ImportJobQueries.roots(db, where: "1", [])
        }
    }

    private func requireLibrarySupport() throws {
        switch librarySupport {
        case .supported:
            return
        case .needsMigration:
            throw PhotoError(
                .unsupportedOperation, detail: .migrationRequiresBackup,
                safeDiagnostic: "the Library needs catalog schema 2; this catalog needs a migration"
            )
        case .unsupportedSchema:
            throw PhotoError(
                .unsupportedFormat, detail: .newerCatalog(readOnlyAvailable: true),
                safeDiagnostic: "the Library layout of catalog schema \(summary.schemaVersion) is unknown to this build"
            )
        }
    }
}

/// The few metadata fields the grid shows, decoded leniently (display only).
private struct DescriptorMetadata: Decodable {
    let make: String?
    let model: String?
    let lensModel: String?

    static func decode(_ data: Data?) -> DescriptorMetadata {
        guard let data, let decoded = try? JSONDecoder().decode(DescriptorMetadata.self, from: data) else {
            return DescriptorMetadata(make: nil, model: nil, lensModel: nil)
        }
        return decoded
    }
}

/// Looks a Library source up inside the read transaction (S19b): the compiler gets a collection
/// ID, a decoded smart rule, a folder prefix or an import job, never a name to search for.
enum LibrarySourceResolver {
    /// Collections a set may hold, at any depth, and still be shown as one source (ADR-115 area
    /// review finding 10a). Far above the 1,000 of one delete, and far below SQLite's 32,766 bound
    /// arguments; a larger set is refused as a source (its count reads as unknown), and the rest
    /// of the Collections panel still loads.
    static let maximumSetCollections = 8192

    static func resolve(_ db: Database, _ source: LibrarySource) throws -> ResolvedLibrarySource {
        switch source {
        case .allPhotographs:
            return .all
        case .quickCollection:
            guard try db.tableExists("collections"), let id = try CollectionRows.quickCollectionID(db) else { return .nothing }
            return .members(id)
        case .previousImport:
            guard let job = try previousImportJob(db) else { return .nothing }
            return .importJob(job)
        case .collection(let id):
            guard try db.tableExists("collections"), let row = try CollectionRows.fetch(db, id: id), row.deletedSequence == nil else { return .nothing }
            switch row.kind {
            case .manual, .quick:
                return .members(id)
            case .smart:
                // A rule this build cannot evaluate shows no photos, never a partial evaluation.
                guard let bytes = row.rule, let rule = try? StrictLibraryRuleCodec().decode(bytes, context: .read) else { return .nothing }
                return .smart(rule)
            case .set:
                // A set shows the union of every live collection and smart collection inside it,
                // at any depth (as Lightroom does). A smart rule this build cannot evaluate adds
                // nothing, as when it is shown by itself; that is never silent (ADR-115 area
                // review finding 10b): the panel marks the set and the grid says it is partly shown.
                var members: [CollectionID] = []
                var smart: [LibraryRule] = []
                let codec = StrictLibraryRuleCodec()
                // (``CollectionsSnapshot/unreadableSmart(inside:)`` names that state.)
                for inside in try CollectionRows.liveSubtree(db, of: id, limit: maximumSetCollections).dropFirst() {
                    guard let child = try CollectionRows.fetch(db, id: inside) else { continue }
                    switch child.kind {
                    case .manual:
                        members.append(inside)
                    case .smart:
                        if let bytes = child.rule, let rule = try? codec.decode(bytes, context: .read) { smart.append(rule) }
                    case .set, .quick:
                        break
                    }
                }
                return members.isEmpty && smart.isEmpty ? .nothing : .union(members: members, smart: smart)
            }
        case .folder(let root, let path, let includeSubfolders):
            guard FolderPaths.isValidFolderPath(path) else { return .nothing }
            return .folder(root: root, path: path, includeSubfolders: includeSubfolders)
        }
    }

    /// The most recent import job that added at least one photo (Previous Import). Batch B1-H: a
    /// job that only attached companions to photos already in the catalog (S19d, Synchronize
    /// Folder) added none.
    static func previousImportJob(_ db: Database) throws -> JobID? {
        try DatabaseValue.fetchOne(
            db,
            sql: """
                SELECT j.job_id FROM jobs j
                WHERE j.kind = 'import' AND EXISTS(SELECT 1 FROM import_items i WHERE i.job_id = j.job_id AND i.state = 'imported'
                                                   AND (i.outcome_detail IS NULL OR i.outcome_detail <> 'attachedSidecar'))
                ORDER BY j.enqueue_sequence DESC LIMIT 1
                """
        ).map { try StoredValues.entityID($0, column: "job_id") }
    }
}
