import Foundation
import GRDB
import os
import PhotoContracts
import PhotoDomain

/// Opens a staged copy of a Lightroom catalog's `previews.db` (S23c; S23 brief section 11; ADR-057:
/// "hardening for reading the Lightroom previews database"). Another application's SQLite file is
/// untrusted, so it gets the catalog reader's measures unchanged:
/// `SQLITE_DBCONFIG_DEFENSIVE` and the 64 MiB value-length limit (read back), `trusted_schema=OFF`,
/// `cell_size_check=ON`, `mmap_size=0`, `query_only=ON`, the `immutable` URI on the staged copy,
/// named columns of named ordinary tables only (a view or virtual table with a contract name counts
/// as absent), lengths and storage classes checked in SQL before a value is copied out, every list
/// bounded.
///
/// The tables and columns read are those observed on a lab copy of the user's catalog (previews
/// store version 13; lab Q12 mapping §11): `ImageCacheEntry(imageId, uuid, digest, orientation)` and
/// `PyramidLevel(uuid, digest, level, longDimension, width, height)`. `imageId` was stored as REAL;
/// integral values are accepted either way. Anything else in the file is never read.
public struct GRDBLightroomPreviewsDatabaseFactory: LightroomPreviewsDatabaseFactory {
    static let requiredColumns: [String: [String]] = [
        "ImageCacheEntry": ["imageId", "uuid", "digest"],
        "PyramidLevel": ["uuid", "digest", "level", "longDimension", "width", "height"],
    ]

    public init() {}

    public func open(_ staged: LightroomStagedPreviews) throws -> any LightroomPreviewsDatabase {
        let location = GRDBLightroomCatalogSourceFactory.immutableURI(path: staged.databaseURL.path(percentEncoded: false))
        let configuration = UntrustedSQLiteHardening.readOnlyConfiguration(label: "TruongRoom.lightroomPreviews")
        let interrupted = OSAllocatedUnfairLock(initialState: false)
        return try GRDBLightroomCatalogSource.mapping("open staged Lightroom previews", interrupted: interrupted) { () throws -> GRDBLightroomPreviewsDatabase in
            let queue = try DatabaseQueue(path: location, configuration: configuration)
            do {
                let orientation = try queue.read { db -> Bool in
                    for (table, columns) in Self.requiredColumns {
                        let stored = try DatabaseValue.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?", arguments: [table])
                        guard let definition = stored.flatMap({ LightroomValues.text($0, limit: 64) }),
                              definition.uppercased().hasPrefix("CREATE TABLE") else {
                            throw PhotoError(.unsupportedFormat, safeDiagnostic: "the Lightroom previews database lacks a table this build reads")
                        }
                        let present = Set(try DatabaseValue.fetchAll(db, sql: "SELECT name FROM pragma_table_info(?) LIMIT 200", arguments: [table])
                            .compactMap { LightroomValues.text($0, limit: 64) })
                        guard columns.allSatisfy(present.contains) else {
                            throw PhotoError(.unsupportedFormat, safeDiagnostic: "the Lightroom previews database lacks a column this build reads")
                        }
                    }
                    let entryColumns = try DatabaseValue.fetchAll(db, sql: "SELECT name FROM pragma_table_info('ImageCacheEntry') LIMIT 200")
                    return entryColumns.contains { LightroomValues.text($0, limit: 64) == "orientation" }
                }
                return GRDBLightroomPreviewsDatabase(queue: queue, hasOrientation: orientation, interrupted: interrupted)
            } catch {
                try? queue.close()
                throw error
            }
        }
    }
}

final class GRDBLightroomPreviewsDatabase: LightroomPreviewsDatabase {
    static let maximumImages = 32
    static let maximumLevels = 16

    private let queue: DatabaseQueue
    private let hasOrientation: Bool
    private let interrupted: OSAllocatedUnfairLock<Bool>
    private let closed = OSAllocatedUnfairLock(initialState: false)

    init(queue: DatabaseQueue, hasOrientation: Bool, interrupted: OSAllocatedUnfairLock<Bool>) {
        self.queue = queue
        self.hasOrientation = hasOrientation
        self.interrupted = interrupted
    }

    deinit {
        close()
    }

    func close() {
        let already = closed.withLock { value -> Bool in
            defer { value = true }
            return value
        }
        if !already { try? queue.close() }
    }

    func entries(imageIDs: [Int64]) throws -> [Int64: LightroomPreviewEntryRecord] {
        let ids = Array(Set(imageIDs)).sorted().prefix(Self.maximumImages)
        guard !ids.isEmpty else { return [:] }
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
        let orientation = hasOrientation
            ? "CASE WHEN typeof(e.\"orientation\") = 'text' AND octet_length(e.\"orientation\") <= 8 THEN e.\"orientation\" END" : "NULL"
        return try GRDBLightroomCatalogSource.mapping("read Lightroom previews", interrupted: interrupted) {
            try queue.read { db in
                var result: [Int64: LightroomPreviewEntryRecord] = [:]
                let rows = try Row.fetchAll(db, sql: """
                    SELECT e."imageId",
                           CASE WHEN typeof(e."uuid") = 'text' AND octet_length(e."uuid") = 36 THEN e."uuid" END,
                           CASE WHEN typeof(e."digest") = 'text' AND octet_length(e."digest") = 32 THEN e."digest" END,
                           \(orientation)
                    FROM "ImageCacheEntry" e WHERE e."imageId" IN (\(placeholders))
                    LIMIT \(Self.maximumImages * 2)
                    """, arguments: StatementArguments(Array(ids)))
                for row in rows {
                    guard let image = LightroomValues.int64(row[0] as DatabaseValue), result[image] == nil,
                          let uuid = LightroomValues.text(row[1] as DatabaseValue, limit: 36), LightroomMediaPaths.isUUID(uuid),
                          let digest = LightroomValues.text(row[2] as DatabaseValue, limit: 32), LightroomMediaPaths.isDigest(digest)
                    else { continue }
                    var levels: [LightroomPreviewEntryRecord.Level] = []
                    for level in try Row.fetchAll(db, sql: """
                        SELECT "level", "longDimension", "width", "height" FROM "PyramidLevel"
                        WHERE "uuid" = ? AND "digest" = ? ORDER BY "level" LIMIT \(Self.maximumLevels)
                        """, arguments: [uuid, digest]) {
                        guard let number = LightroomValues.int64(level[0] as DatabaseValue),
                              let long = LightroomValues.int64(level[1] as DatabaseValue),
                              let width = LightroomValues.double(level[2] as DatabaseValue),
                              let height = LightroomValues.double(level[3] as DatabaseValue),
                              (1...Int64(LightroomMediaFormats.maximumPreviewLongEdge)).contains(long), (0...64).contains(number),
                              width >= 1, height >= 1, width <= 65535, height <= 65535
                        else { continue }
                        levels.append(LightroomPreviewEntryRecord.Level(
                            level: Int(number), longDimension: Int(long), width: Int(width.rounded()), height: Int(height.rounded())
                        ))
                    }
                    result[image] = LightroomPreviewEntryRecord(
                        imageID: image, uuid: uuid, digest: digest, orientation: LightroomValues.text(row[3] as DatabaseValue, limit: 8), levels: levels
                    )
                }
                return result
            }
        }
    }
}
