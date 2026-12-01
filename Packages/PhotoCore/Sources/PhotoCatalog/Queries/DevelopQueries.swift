import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// Develop's source query (S04 brief section 9; S05): the head revision's recipe bytes, hash
/// and strictly decoded content, the variant's generation, the asset's identity and declared
/// facts, and the primary location's verified size/time. One indexed lookup by variant ID.
extension GRDBCatalogStore: DevelopQuery {
    public var developQuery: (any DevelopQuery)? {
        librarySupport == .supported ? self : nil
    }

    public func developSource(for variantID: VariantID) async throws -> DevelopSourceRecord? {
        guard librarySupport == .supported else {
            throw PhotoError(.unsupportedOperation, safeDiagnostic: "Develop needs catalog schema 2")
        }
        let metadataColumns = MetadataColumns.select("r", available: hasMetadataColumns)
        return try await read("read develop source") { db in
            var lightroomOffline: DevelopLightroomOffline?
            var found = try Row.fetchOne(
                db,
                sql: """
                    SELECT v.variant_id, v.head_revision, v.generation, v.label, a.asset_id, a.source_hash, a.width, a.height, a.orientation,
                           a.metadata, l.root_id, l.relative_path, l.verified_size, l.verified_mtime_ns, l.availability,
                           l.volume_uuid,
                           r.recipe, r.recipe_hash, \(metadataColumns)
                    FROM variants v
                    JOIN assets a ON a.asset_id = v.asset_id
                    JOIN asset_locations l ON l.asset_id = a.asset_id AND l.is_primary = 1
                    JOIN revisions r ON r.revision_id = v.head_revision AND r.variant_id = v.variant_id
                    WHERE v.variant_id = ?
                    """,
                arguments: [StoredValues.blob(variantID)]
            )
            // S23c: an imported Lightroom photo whose original has never been on this Mac has no
            // location. Develop gets an `offline` record (its root a placeholder nothing resolves) and,
            // when the import kept its Smart Preview, the proxy to edit (docs/20 PROXY-1; ADR-054.2).
            if found == nil, try db.tableExists("offline_originals") {
                found = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT v.variant_id, v.head_revision, v.generation, v.label, a.asset_id, a.source_hash, a.width, a.height, a.orientation,
                               a.metadata, o.lr_root_id AS root_id, o.file_name AS relative_path, 0 AS verified_size, NULL AS verified_mtime_ns,
                               'offline' AS availability, NULL AS volume_uuid,
                               r.recipe, r.recipe_hash, \(metadataColumns)
                        FROM variants v
                        JOIN assets a ON a.asset_id = v.asset_id
                        JOIN offline_originals o ON o.asset_id = a.asset_id AND o.state = 'offline'
                        JOIN revisions r ON r.revision_id = v.head_revision AND r.variant_id = v.variant_id
                        WHERE v.variant_id = ?
                        """,
                    arguments: [StoredValues.blob(variantID)]
                )
                if let offline = found {
                    let asset: AssetID = try StoredValues.entityID(offline["asset_id"], column: "asset_id")
                    if let proxy = try LightroomRelinkQueries.smartPreview(db, asset: asset) {
                        lightroomOffline = DevelopLightroomOffline(smartPreview: proxy.artifact, proxyWidth: proxy.width, proxyHeight: proxy.height)
                    } else {
                        lightroomOffline = DevelopLightroomOffline(smartPreview: nil, proxyWidth: 0, proxyHeight: 0)
                    }
                }
            }
            guard let row = found else { return nil }
            let metadata = DevelopMetadata.decode(row["metadata"])
            let availabilityText: String = row["availability"]
            let assetID: AssetID = try StoredValues.entityID(row["asset_id"], column: "asset_id")
            let recipeBytes: Data = row["recipe"]
            // Stored bytes stay authoritative: a rejected head blocks rendering and is kept.
            var recipe: DevelopRecipe?
            var recipeFailure: PhotoError?
            do {
                recipe = try RevisionWriter.codec.decode(recipeBytes, ownerAssetID: assetID, context: .read)
            } catch {
                recipeFailure = (error as Any) as? PhotoError
                    ?? PhotoError(.integrityFailure, safeDiagnostic: "stored recipe could not be decoded")
            }
            return DevelopSourceRecord(
                variantID: try StoredValues.entityID(row["variant_id"], column: "variant_id"),
                assetID: assetID,
                sourceHash: try StoredValues.optionalDigest(row["source_hash"], column: "source_hash"),
                rootID: try StoredValues.entityID(row["root_id"], column: "root_id"),
                relativePath: row["relative_path"],
                orientation: row["orientation"],
                declaredWidth: row["width"],
                declaredHeight: row["height"],
                verifiedSize: row["verified_size"],
                verifiedModificationNanoseconds: row["verified_mtime_ns"],
                availability: LocationAvailability(rawValue: availabilityText) ?? .missing,
                headRevisionID: try StoredValues.entityID(row["head_revision"], column: "head_revision"),
                headRecipe: recipeBytes,
                headRecipeHash: try StoredValues.digest(row["recipe_hash"], column: "recipe_hash"),
                make: metadata.make,
                model: metadata.model,
                volumeUUID: row["volume_uuid"],
                generation: try VariantGeneration(try StoredValues.integer(row["generation"], column: "generation")),
                recipe: recipe,
                recipeFailure: recipeFailure,
                metadata: try MetadataColumns.decode(row),
                lensModel: metadata.lensModel,
                focalLength: metadata.focalLength.flatMap { $0.isFinite && $0 > 0 ? $0 : nil },
                fNumber: metadata.fNumber.flatMap { $0.isFinite && $0 > 0 ? $0 : nil },
                variantLabel: row["label"],
                lightroomOffline: lightroomOffline
            )
        }
    }

    /// S20d: the Before pane's revision. With `revision`, that revision when it belongs to the
    /// variant (a snapshot's pin or a History step); else the variant's import baseline:
    /// `variants.baseline_revision` (schema 10; a virtual copy's is its master's baseline, an
    /// imported Lightroom copy's its own, ADR-072), or the variant's first revision on an older
    /// catalog. One indexed read; writes nothing (D3).
    public func comparisonRevision(for variantID: VariantID, revision: RevisionID?) async throws -> ComparisonRevision? {
        guard librarySupport == .supported else {
            throw PhotoError(.unsupportedOperation, safeDiagnostic: "Develop needs catalog schema 2")
        }
        return try await read("read comparison revision") { db in
            guard let variant = try Row.fetchOne(db, sql: "SELECT asset_id FROM variants WHERE variant_id = ?",
                                                 arguments: [StoredValues.blob(variantID)])
            else { return nil }
            let assetID: AssetID = try StoredValues.entityID(variant["asset_id"], column: "asset_id")
            let hasBaseline = try db.columns(in: "variants").contains { $0.name == "baseline_revision" }
            let baseline: RevisionID?
            if hasBaseline {
                let row = try Row.fetchOne(db, sql: "SELECT baseline_revision FROM variants WHERE variant_id = ?",
                                           arguments: [StoredValues.blob(variantID)])
                // No row and a NULL column both read as `.null`, hence a nil baseline.
                let value: DatabaseValue = row?["baseline_revision"] ?? .null
                baseline = try StoredValues.optionalEntityID(value, column: "baseline_revision")
            } else {
                let row = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT revision_id FROM revisions WHERE variant_id = ? AND parent_revision IS NULL
                        ORDER BY sequence LIMIT 1
                        """,
                    arguments: [StoredValues.blob(variantID)]
                )
                let value: DatabaseValue = row?["revision_id"] ?? .null
                baseline = try StoredValues.optionalEntityID(value, column: "revision_id")
            }
            // Batch B1-H (orchestrator decision 5): the default Before is the state Reset returns to: the
            // photo's standing import-defaults step when it has one, otherwise its import baseline. A
            // virtual copy reads its master's step on its `baseline_revision`, as its Reset does (ADR-115 EF 13).
            var defaultBefore = baseline
            if revision == nil, let step = try ImportDefaultsBaselineQueries.stepRevision(db, for: variantID) { defaultBefore = step }
            guard let wanted = revision ?? defaultBefore else { return nil }
            // A plain `revision_id` lookup is not enough: the revision must be this variant's own
            // (a copy's baseline is the master's revision, which `baseline_revision` names on purpose).
            let ownerClause = revision == nil ? "" : " AND variant_id = ?"
            var arguments: [DatabaseValue] = [StoredValues.blob(wanted)]
            if revision != nil { arguments.append(StoredValues.blob(variantID)) }
            guard let row = try Row.fetchOne(
                db, sql: "SELECT recipe, recipe_hash FROM revisions WHERE revision_id = ?" + ownerClause,
                arguments: StatementArguments(arguments)
            ) else { return nil }
            let bytes: Data = row["recipe"]
            var recipe: DevelopRecipe?
            var failure: PhotoError?
            do {
                // The variant's own asset owns every revision of its history (and its master's baseline).
                recipe = try RevisionWriter.codec.decode(bytes, ownerAssetID: assetID, context: .read)
            } catch {
                failure = (error as Any) as? PhotoError
                    ?? PhotoError(.integrityFailure, safeDiagnostic: "stored recipe could not be decoded")
            }
            return ComparisonRevision(
                variantID: variantID, revisionID: wanted, isBaseline: revision == nil || revision == baseline, recipeBytes: bytes,
                recipeHash: try StoredValues.digest(row["recipe_hash"], column: "recipe_hash"), recipe: recipe, recipeFailure: failure
            )
        }
    }
}

/// The camera and lens fields Develop shows (tier label, lens identity), decoded leniently.
private struct DevelopMetadata: Decodable {
    let make: String?
    let model: String?
    /// S17a: lens identity inputs (Exif LensModel as imported; focal length in mm; f-number).
    let lensModel: String?
    let focalLength: Double?
    let fNumber: Double?

    static func decode(_ data: Data?) -> DevelopMetadata {
        guard let data, let decoded = try? JSONDecoder().decode(DevelopMetadata.self, from: data) else {
            return DevelopMetadata(make: nil, model: nil, lensModel: nil, focalLength: nil, fNumber: nil)
        }
        return decoded
    }
}
