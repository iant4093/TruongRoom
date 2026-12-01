import Foundation
import GRDB
import PhotoDomain

/// `revisions.pick/rating/color_label` (migration v4) read and written explicitly. A value
/// outside the domain read from the store is an integrity failure (the CHECKs make it
/// impossible in a schema 4 catalog; the verifier re-checks it independently, V45).
/// Schema 2–3 catalogs (read-only until S05b) have no such columns: reads select the import
/// defaults instead, so their grid and Develop still open.
enum MetadataColumns {
    /// The select list for `revisions` aliased `alias`.
    static func select(_ alias: String, available: Bool) -> String {
        available
            ? "\(alias).pick AS pick, \(alias).rating AS rating, \(alias).color_label AS color_label"
            : "0 AS pick, 0 AS rating, 'none' AS color_label"
    }

    static func decode(_ row: Row) throws -> PhotoMetadata {
        let pickValue = try StoredValues.integer(row["pick"], column: "pick")
        let ratingValue = try StoredValues.integer(row["rating"], column: "rating")
        guard let pick = Pick(rawValue: Int(pickValue)), Rating.range.contains(Int(ratingValue)),
              case .string(let labelText) = (row["color_label"] as DatabaseValue).storage, let label = ColorLabel(rawValue: labelText)
        else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "revision metadata outside its domain")
        }
        return PhotoMetadata(pick: pick, rating: try Rating(Int(ratingValue)), colorLabel: label)
    }

    /// The metadata of one revision of `variant`, inside the caller's transaction.
    static func read(_ db: Database, revision: RevisionID, variant: VariantID) throws -> PhotoMetadata {
        guard let row = try Row.fetchOne(
            db, sql: "SELECT pick, rating, color_label FROM revisions WHERE revision_id = ? AND variant_id = ?",
            arguments: [StoredValues.blob(revision), StoredValues.blob(variant)]
        ) else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "revision is not part of the variant")
        }
        return try decode(row)
    }
}
