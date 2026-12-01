import Foundation
import GRDB

/// Renders a database's schema in the normalized golden form of
/// `Tests/Fixtures/catalog/schema-v<N>.sql`. The independent Python verifier
/// (`Tests/IndependentVerifier/verify_catalog.py`) renders the same form on its own.
///
/// Format: a header line, the `application_id`, then one entry per `sqlite_master` row
/// ordered by type and name — `-- object: <type>|<name>|<tbl_name>` followed by the
/// object's SQL with every whitespace run collapsed to one space and a trailing `;`
/// (SQLite's automatic indexes have no SQL and get the comment line only).
enum SchemaSnapshot {
    static let header = "-- TruongRoom catalog schema golden file (normalized sqlite_master). Frozen: a registered migration must never change it."

    static func render(_ db: Database) throws -> String {
        var lines = [header]
        let applicationID = try Int64.fetchOne(db, sql: "PRAGMA application_id") ?? 0
        lines.append("-- application_id: \(applicationID)")
        let rows = try Row.fetchAll(db, sql: "SELECT type, name, tbl_name, sql FROM sqlite_master ORDER BY type, name")
        for row in rows {
            let type: String = row["type"]
            let name: String = row["name"]
            let table: String = row["tbl_name"]
            lines.append("-- object: \(type)|\(name)|\(table)")
            if let sql: String = row["sql"] {
                lines.append(normalize(sql) + ";")
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func normalize(_ sql: String) -> String {
        sql.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" || $0 == "\r" })
            .joined(separator: " ")
    }
}
