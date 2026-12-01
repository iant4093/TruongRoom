import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import PhotoParsers

// S23c: the media reads of a staged Lightroom catalog (S23 brief section 11), on the same hardened
// read-only connection (ADR-057; LightroomCatalogReader.swift): named columns of named ordinary
// tables, lengths checked in SQL before a value is copied out, every list bounded.

extension GRDBLightroomCatalogSource: LightroomCatalogMediaSource {
    /// Each image's master file `id_global` (the name of its Lightroom preview and Smart Preview)
    /// and whether `AgDNGProxyInfo` has a row for that file. At most one page (32 images).
    public func lightroomMediaFacts(images: [Int64]) throws -> [Int64: LightroomImageMediaFacts] {
        let ids = Array(Set(images)).sorted().prefix(Self.maximumPage)
        guard !ids.isEmpty, schema.supports(.foldersAndRoots) else { return [:] }
        let proxies = schema.has("AgDNGProxyInfo", "fileUUID")
            ? "(SELECT count(*) FROM \"AgDNGProxyInfo\" p WHERE typeof(p.\"fileUUID\") = 'text' AND p.\"fileUUID\" = f.\"id_global\")" : "0"
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
        return try read("read Lightroom media facts") { db in
            var facts: [Int64: LightroomImageMediaFacts] = [:]
            let rows = try Row.fetchAll(db, sql: """
                SELECT i."id_local",
                       CASE WHEN typeof(f."id_global") = 'text' AND octet_length(f."id_global") <= \(Self.maximumGlobalIDBytes) THEN f."id_global" END,
                       \(proxies)
                FROM "Adobe_images" i LEFT JOIN "AgLibraryFile" f ON f."id_local" = i."rootFile"
                WHERE i."id_local" IN (\(placeholders)) AND typeof(i."id_local") = 'integer'
                LIMIT \(Self.maximumPage)
                """, arguments: StatementArguments(Array(ids)))
            for row in rows {
                guard let id = LightroomValues.int64(row[0] as DatabaseValue) else { continue }
                let global = LightroomValues.text(row[1] as DatabaseValue, limit: Self.maximumGlobalIDBytes)
                let proxyRows = LightroomValues.int64(row[2] as DatabaseValue) ?? 0
                facts[id] = LightroomImageMediaFacts(fileGlobalID: global, hasSmartPreviewRecord: proxyRows > 0 && global != nil)
            }
            return facts
        }
    }
}
