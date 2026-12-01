import Foundation
import GRDB
import os
import PhotoContracts
import PhotoDomain
import PhotoParsers

/// Opens staged Lightroom catalogs (S23a; S23 brief sections 2.4, 2.7, 2.8 and 4; C23-8:
/// PhotoCatalog is the only GRDB importer, so the read-only reader of a foreign SQLite file
/// lives here behind the `LightroomCatalogSource` contract).
///
/// **Only the staged copy is opened**, never a file the user chose. It is opened read-only:
/// - without a write-ahead log: `file:<path>?immutable=1` with `SQLITE_OPEN_READONLY`, so SQLite
///   takes no lock and creates no sibling file (document 05: `mode=ro&immutable=1`);
/// - with a staged write-ahead log: the plain path with `SQLITE_OPEN_READONLY`, so SQLite applies
///   the log through a `-shm` it creates next to the copy; a read-only connection cannot
///   checkpoint, so the staged bytes stay as copied (checked on SQLite 3.54, macOS 27).
///
/// Hardening for an untrusted file: `SQLITE_DBCONFIG_DEFENSIVE` and a 64 MiB
/// `SQLITE_LIMIT_LENGTH` (ADR-057, through ``UntrustedSQLiteHardening``; both read back),
/// `trusted_schema = OFF`, `cell_size_check = ON`, `mmap_size = 0`, `query_only = ON` (read back),
/// no extension loading, named columns of named ordinary tables only, every value read through
/// ``LightroomValues``, every text or blob length checked in SQL (`octet_length`) before the value
/// is copied out, and every list bounded by `LIMIT`.
public struct GRDBLightroomCatalogSourceFactory: LightroomCatalogSourceFactory {
    public init() {}

    public func open(_ staged: LightroomStagedCatalog) throws -> any LightroomCatalogSource {
        let path = staged.catalogURL.path(percentEncoded: false)
        let location: String
        switch staged.openMode {
        case .immutable: location = Self.immutableURI(path: path)
        case .withWriteAheadLog: location = path
        }
        var configuration = Configuration()
        configuration.readonly = true
        configuration.foreignKeysEnabled = false
        configuration.busyMode = .timeout(2)
        configuration.label = "TruongRoom.lightroomSource"
        configuration.prepareDatabase { db in
            // ADR-057: defensive mode and the value-length limit, before any statement reads.
            try UntrustedSQLiteHardening.apply(db)
            try db.execute(sql: """
                PRAGMA trusted_schema = OFF;
                PRAGMA cell_size_check = ON;
                PRAGMA mmap_size = 0;
                PRAGMA query_only = ON;
                """)
            for (pragma, expected) in [("trusted_schema", Int64(0)), ("cell_size_check", 1), ("query_only", 1)] {
                let value = try DatabaseValue.fetchOne(db, sql: "PRAGMA \(pragma)").flatMap(LightroomValues.int64)
                guard value == expected else {
                    throw PhotoError(.databaseFailure, safeDiagnostic: "Lightroom source hardening not in effect: \(pragma)")
                }
            }
        }
        let interrupted = OSAllocatedUnfairLock(initialState: false)
        return try GRDBLightroomCatalogSource.mapping("open staged Lightroom catalog", interrupted: interrupted) { () throws -> GRDBLightroomCatalogSource in
            let queue = try DatabaseQueue(path: location, configuration: configuration)
            do {
                let (schema, version) = try queue.read { db -> (LightroomSchema, LightroomCatalogVersion) in
                    let schema = try LightroomSchema.read(db)
                    guard schema.supports(.catalogIdentity), schema.supports(.images) else {
                        throw PhotoError(
                            .unsupportedFormat, detail: .lightroomSource(.notALightroomCatalog),
                            safeDiagnostic: "the database lacks the Lightroom identity or image tables"
                        )
                    }
                    return (schema, try Self.readVersion(db))
                }
                guard version.isSupported else {
                    throw PhotoError(
                        .unsupportedFormat, detail: .lightroomSource(.unsupportedVersion(found: Self.displayableVersion(version.databaseVersion))),
                        safeDiagnostic: "unsupported Lightroom catalog version"
                    )
                }
                return GRDBLightroomCatalogSource(queue: queue, schema: schema, version: version, interrupted: interrupted)
            } catch {
                try? queue.close()
                throw error
            }
        }
    }

    /// `file:` URI of an absolute path: every byte outside the unreserved set and `/` is
    /// percent-encoded, so `?`, `#` and `%` in a folder name cannot change the query.
    static func immutableURI(path: String) -> String {
        let unreserved = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/".utf8)
        let hex = Array("0123456789ABCDEF".utf8)
        var encoded: [UInt8] = []
        for byte in path.utf8 {
            if unreserved.contains(byte) {
                encoded.append(byte)
            } else {
                encoded.append(contentsOf: [UInt8(ascii: "%"), hex[Int(byte >> 4)], hex[Int(byte & 0x0F)]])
            }
        }
        return "file:" + String(decoding: encoded, as: UTF8.self) + "?immutable=1"
    }

    static func readVersion(_ db: Database) throws -> LightroomCatalogVersion {
        var values: [String: String] = [:]
        let rows = try Row.fetchAll(
            db, sql: "SELECT \"name\", \"value\" FROM \"Adobe_variablesTable\" WHERE \"name\" IN ('Adobe_DBVersion', 'Adobe_CrsVersion') LIMIT 8"
        )
        for row in rows {
            guard let name = LightroomValues.text(row[0] as DatabaseValue, limit: 64) else { continue }
            let stored: DatabaseValue = row[1]
            let text: String?
            switch stored.storage {
            case .string(let string): text = String(string.prefix(64))
            case .int64(let number): text = "\(number)"
            case .double: text = LightroomValues.int64(stored).map { "\($0)" }
            default: text = nil
            }
            if let text, !text.isEmpty, values[name] == nil { values[name] = text }
        }
        return LightroomCatalogVersion(databaseVersion: values["Adobe_DBVersion"], cameraRawVersion: values["Adobe_CrsVersion"])
    }

    /// The stored version, if it is short and made of digits and dots; otherwise nil, so text
    /// from an untrusted file never reaches a message.
    static func displayableVersion(_ text: String?) -> String? {
        guard let text, !text.isEmpty, text.utf8.count <= 16, text.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2E }) else {
            return nil
        }
        return text
    }
}

/// A read-only, bounded view of one staged Lightroom catalog (see ``LightroomCatalogSource``).
final class GRDBLightroomCatalogSource: LightroomCatalogSource {
    /// Rows per `IN (…)` page and the page-size cap (document 26: at most 32 descriptors).
    static let maximumPage = 32
    static let maximumRoots = 10_000
    static let maximumHistorySteps = 10_000
    /// *Keep full Lightroom history*: the framed settings texts kept for one photo, in bytes.
    static let maximumKeptHistoryBytes = 256 << 20
    static let maximumSmartCollections = 10_000
    static let maximumCustomLabels = 64
    static let defaultLabels = ["Red", "Yellow", "Green", "Blue", "Purple"]

    let version: LightroomCatalogVersion
    let schema: LightroomSchema
    private let queue: DatabaseQueue
    private let interrupted: OSAllocatedUnfairLock<Bool>
    private let closed = OSAllocatedUnfairLock(initialState: false)

    var skippedFamilies: [LightroomSchemaFamily] { schema.skippedFamilies }

    init(queue: DatabaseQueue, schema: LightroomSchema, version: LightroomCatalogVersion, interrupted: OSAllocatedUnfairLock<Bool>) {
        self.queue = queue
        self.schema = schema
        self.version = version
        self.interrupted = interrupted
    }

    deinit {
        close()
    }

    func interrupt() {
        interrupted.withLock { $0 = true }
        queue.interrupt()
    }

    func close() {
        let alreadyClosed = closed.withLock { value -> Bool in
            defer { value = true }
            return value
        }
        if !alreadyClosed { try? queue.close() }
    }

    /// Maps every failure to a typed error. Diagnostics carry result codes only.
    static func mapping<T>(_ operation: String, interrupted: OSAllocatedUnfairLock<Bool>, _ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as PhotoError {
            throw error
        } catch let error as DatabaseError {
            let diagnostic = "\(operation) failed: SQLite \(error.resultCode.rawValue) (extended \(error.extendedResultCode.rawValue))"
            switch error.resultCode {
            case .SQLITE_INTERRUPT where interrupted.withLock({ $0 }):
                throw PhotoError(.cancelled, safeDiagnostic: "\(operation) cancelled")
            case .SQLITE_NOTADB:
                throw PhotoError(.unsupportedFormat, detail: .lightroomSource(.notADatabase), safeDiagnostic: diagnostic)
            case .SQLITE_CORRUPT:
                throw PhotoError(.integrityFailure, detail: .lightroomSource(.damaged), safeDiagnostic: diagnostic)
            default:
                throw SQLiteErrorMapping.map(error, operation: operation)
            }
        } catch {
            throw SQLiteErrorMapping.map(error, operation: operation)
        }
    }

    /// Internal (not private) since S23b: the import reads in LightroomCatalogReader+Import.swift use it.
    func read<T>(_ operation: String, _ body: (Database) throws -> T) throws -> T {
        try Self.mapping(operation, interrupted: interrupted) {
            try queue.read { db in try body(db) }
        }
    }

    #if DEBUG
    /// Test-only: the hardening pragmas, the defensive flag and the value-length limit as the
    /// connection reports them.
    func hardeningStateForTesting() throws -> [String: Int64] {
        try read("read hardening state") { db in
            var state: [String: Int64] = [:]
            for pragma in ["trusted_schema", "cell_size_check", "query_only"] {
                state[pragma] = try DatabaseValue.fetchOne(db, sql: "PRAGMA \(pragma)").flatMap(LightroomValues.int64)
            }
            let shim = UntrustedSQLiteHardening.state(db)
            state["defensive"] = Int64(shim.defensive)
            state["lengthLimit"] = Int64(shim.lengthLimit)
            return state
        }
    }

    /// Test-only: proves that the connection refuses a write (it must throw).
    func attemptWriteForTesting() throws {
        try Self.mapping("write to staged Lightroom catalog", interrupted: interrupted) {
            try queue.writeWithoutTransaction { db in try db.execute(sql: "CREATE TABLE truongroom_must_not_exist (x)") }
        }
    }
    #endif

    // MARK: Integrity

    func passesIntegrityCheck() throws -> Bool {
        try read("check staged Lightroom catalog") { db in
            let rows = try DatabaseValue.fetchAll(db, sql: "PRAGMA quick_check(1)")
            return rows.count == 1 && LightroomValues.text(rows[0], limit: 16) == "ok"
        }
    }

    // MARK: Whole-table counts

    /// SQL for a TEXT value cut to `limit` characters; any other storage class reads as NULL
    /// (`substr` alone would turn a number into text).
    static func boundedText(_ expression: String, _ limit: Int) -> String {
        "CASE WHEN typeof(\(expression)) = 'text' THEN substr(\(expression), 1, \(limit)) END"
    }

    private static func count(_ db: Database, _ sql: String, _ arguments: StatementArguments = StatementArguments()) throws -> Int {
        let value = try DatabaseValue.fetchOne(db, sql: sql, arguments: arguments)
        return value.flatMap(LightroomValues.int64).map { Int(clamping: $0) } ?? 0
    }

    private func tableCount(_ db: Database, _ table: String) throws -> Int {
        guard schema.has(table) else { return 0 }
        return try Self.count(db, "SELECT COUNT(*) FROM \"\(table)\"")
    }

    func organizationCounts() throws -> [LightroomPreviewEntry] {
        try read("count Lightroom catalog families") { db in
            var entries: [LightroomPreviewEntry] = []
            func add(_ item: LightroomPreviewItem, _ count: Int, name: String? = nil) {
                entries.append(LightroomPreviewEntry(item, name: name, count: count))
            }
            func addIfAny(_ item: LightroomPreviewItem, _ count: Int) {
                if count > 0 { add(item, count) }
            }

            // Photos (the open already required this family).
            let total = try Self.count(db, "SELECT COUNT(*) FROM \"Adobe_images\"")
            let copies = try schema.has("Adobe_images", "masterImage")
                ? Self.count(db, "SELECT COUNT(*) FROM \"Adobe_images\" WHERE \"masterImage\" IS NOT NULL") : 0
            add(.photosTotal, total)
            add(.photosMasters, total - copies)
            add(.photosVirtualCopies, copies)
            if schema.supports(.foldersAndRoots) {
                add(.photosWithoutFile, try Self.count(db, """
                    SELECT COUNT(*) FROM "Adobe_images" i
                    WHERE NOT EXISTS (SELECT 1 FROM "AgLibraryFile" f WHERE f."id_local" = i."rootFile")
                    """))
                add(.foldersRoots, try Self.count(db, "SELECT COUNT(*) FROM \"AgLibraryRootFolder\""))
                add(.foldersFolders, try Self.count(db, "SELECT COUNT(*) FROM \"AgLibraryFolder\""))
            }
            if schema.supports(.ratingsFlagsLabels) {
                add(.photosPicked, try Self.count(db, "SELECT COUNT(*) FROM \"Adobe_images\" WHERE \"pick\" = 1"))
                add(.photosRejected, try Self.count(db, "SELECT COUNT(*) FROM \"Adobe_images\" WHERE \"pick\" = -1"))
                add(.photosRated, try Self.count(db, "SELECT COUNT(*) FROM \"Adobe_images\" WHERE \"rating\" >= 1 AND \"rating\" <= 5"))
                let defaults = Self.defaultLabels.map { "'\($0)'" }.joined(separator: ", ")
                add(.photosDefaultLabel, try Self.count(db, "SELECT COUNT(*) FROM \"Adobe_images\" WHERE \"colorLabels\" IN (\(defaults))"))
                // Custom label texts: the label's name is stored, not a slot (Q12 mapping §3).
                let labels = try Row.fetchAll(db, sql: """
                    SELECT substr("colorLabels", 1, 64) AS label, COUNT(*) AS n FROM "Adobe_images"
                    WHERE typeof("colorLabels") = 'text' AND "colorLabels" != '' AND "colorLabels" NOT IN (\(defaults))
                    GROUP BY label ORDER BY n DESC, label LIMIT \(Self.maximumCustomLabels)
                    """)
                for row in labels {
                    guard let label = LightroomValues.text(row[0] as DatabaseValue, limit: 64), let n = LightroomValues.int64(row[1] as DatabaseValue)
                    else { continue }
                    add(.photosCustomLabel, Int(clamping: n), name: label)
                }
            }

            if schema.supports(.collections) {
                try self.collectionCounts(db, add: add)
            }
            addIfAny(.collectionsPublish, try tableCount(db, "AgLibraryPublishedCollection"))

            if schema.supports(.keywords) {
                add(.keywordsKeywords, try Self.count(db, "SELECT COUNT(*) FROM \"AgLibraryKeyword\" WHERE \"parent\" IS NOT NULL"))
                // `keywordType = 'person'` is the recalled encoding (no person keyword was
                // observed in a real catalog); it is counted, not interpreted.
                add(.keywordsPerson, try schema.has("AgLibraryKeyword", "keywordType")
                    ? Self.count(db, "SELECT COUNT(*) FROM \"AgLibraryKeyword\" WHERE \"keywordType\" = 'person'") : 0)
                add(.keywordsSynonyms, try Self.count(db, "SELECT COUNT(*) FROM \"AgLibraryKeywordSynonym\""))
                add(.keywordsAssignments, try Self.count(db, "SELECT COUNT(*) FROM \"AgLibraryKeywordImage\""))
            }
            if schema.supports(.stacks) {
                add(.stacksStacks, try Self.count(db, "SELECT COUNT(*) FROM \"AgLibraryFolderStack\""))
                add(.stacksMembers, try Self.count(db, "SELECT COUNT(*) FROM \"AgLibraryFolderStackImage\""))
            }
            if schema.supports(.metadata) {
                let caption = schema.column("AgLibraryIPTC", "caption")
                let copyright = schema.column("AgLibraryIPTC", "copyright")
                add(.metadataCaptionOrCopyright, try Self.count(db, """
                    SELECT COUNT(*) FROM "AgLibraryIPTC"
                    WHERE (typeof(\(caption)) = 'text' AND \(caption) != '') OR (typeof(\(copyright)) = 'text' AND \(copyright) != '')
                    """))
                add(.metadataGPS, try schema.has("AgHarvestedExifMetadata", "hasGPS")
                    ? Self.count(db, "SELECT COUNT(*) FROM \"AgHarvestedExifMetadata\" WHERE \"hasGPS\" = 1") : 0)
                add(.metadataPackets, try Self.count(db, "SELECT COUNT(*) FROM \"Adobe_AdditionalMetadata\""))
            }
            if schema.supports(.historyAndSnapshots) {
                add(.editsHistorySteps, try Self.count(db, "SELECT COUNT(*) FROM \"Adobe_libraryImageDevelopHistoryStep\""))
                add(.editsSnapshots, try Self.count(db, "SELECT COUNT(*) FROM \"Adobe_libraryImageDevelopSnapshot\""))
            }

            // Counted only: what the import does not bring over (Q12 unsupported-items §A).
            addIfAny(.unsupportedFaces, try tableCount(db, "AgLibraryFace"))
            addIfAny(.unsupportedCulling, try tableCount(db, "AgLibraryImageCullingScore") + tableCount(db, "AgLibraryImageEmbeddings"))
            addIfAny(.unsupportedDuplicateStacks, try tableCount(db, "AgLibraryDuplicateStack"))
            addIfAny(.unsupportedVideos, try tableCount(db, "AgVideoInfo"))
            addIfAny(.unsupportedPluginMetadata, try tableCount(db, "AgPhotoProperty"))
            addIfAny(.unsupportedFolderLabels, try tableCount(db, "AgLibraryFolderLabel"))
            addIfAny(.unsupportedCollectionCovers, try tableCount(db, "AgLibraryCollectionCoverImage"))
            addIfAny(.unsupportedCollectionStacks, try tableCount(db, "AgLibraryCollectionStack"))
            addIfAny(.unsupportedSmartPreviews, try tableCount(db, "AgDNGProxyInfo"))
            addIfAny(.unsupportedLookTables, try tableCount(db, "Adobe_libraryImageDevelop3DLUTColorTable"))
            if schema.supports(.collections), schema.has("AgLibraryCollectionImage", "pick") {
                addIfAny(.unsupportedCollectionFlags, try Self.count(
                    db, "SELECT COUNT(*) FROM \"AgLibraryCollectionImage\" WHERE \"pick\" IS NOT NULL AND \"pick\" != 0"
                ))
            }
            return entries
        }
    }

    /// Collections by `creationId` (Q12 mapping §5; ADR-050.1): sets, ordinary and smart
    /// collections; the Quick Collection (a system `library.collection`); collections of the
    /// excluded modules, which import as ordinary collections with an origin label; and
    /// Lightroom's other system collections, which are skipped.
    private func collectionCounts(_ db: Database, add: (LightroomPreviewItem, Int, String?) -> Void) throws {
        let system = schema.has("AgLibraryCollection", "systemOnly")
            ? "CASE WHEN \"systemOnly\" IS NULL OR \"systemOnly\" = 0 OR \"systemOnly\" IN ('', '0', '0.0') THEN 0 ELSE 1 END" : "0"
        let qualifiedSystem = system.replacingOccurrences(of: "\"systemOnly\"", with: "c.\"systemOnly\"")
        let rows = try Row.fetchAll(db, sql: """
            SELECT \(Self.boundedText("\"creationId\"", 128)) AS creation, \(system) AS isSystem, COUNT(*) AS n FROM "AgLibraryCollection"
            GROUP BY creation, isSystem ORDER BY creation, isSystem LIMIT 256
            """)
        var sets = 0, regular = 0, smart = 0, internalCollections = 0
        var modules: [String: Int] = [:]
        for row in rows {
            let creation = LightroomValues.text(row[0] as DatabaseValue, limit: 128) ?? ""
            let isSystem = LightroomValues.int64(row[1] as DatabaseValue) == 1
            let count = Int(clamping: LightroomValues.int64(row[2] as DatabaseValue) ?? 0)
            switch creation {
            case "com.adobe.ag.library.group": sets += count
            case "com.adobe.ag.library.smart_collection": smart += count
            case "com.adobe.ag.library.collection":
                // The system one is the Quick Collection: counted by its photos below.
                if !isSystem { regular += count }
            default:
                if isSystem {
                    internalCollections += count
                } else {
                    modules[LightroomImportText.moduleName(creationID: creation), default: 0] += count
                }
            }
        }
        add(.collectionsSets, sets, nil)
        add(.collectionsRegular, regular, nil)
        add(.collectionsSmart, smart, nil)
        for (module, count) in modules.sorted(by: { $0.key < $1.key }) { add(.collectionsOtherModule, count, module) }
        add(.collectionsSystem, internalCollections, nil)
        add(.collectionsMemberships, try Self.count(db, "SELECT COUNT(*) FROM \"AgLibraryCollectionImage\""), nil)
        add(.collectionsQuickPhotos, try Self.count(db, """
            SELECT COUNT(*) FROM "AgLibraryCollectionImage" m JOIN "AgLibraryCollection" c ON c."id_local" = m."collection"
            WHERE c."creationId" = 'com.adobe.ag.library.collection' AND (\(qualifiedSystem)) = 1
            """), nil)

        // Smart-collection rules: one bounded Lua document each, streamed.
        var rules = 0, unreadable = 0
        let cursor = try Row.fetchCursor(db, sql: """
            SELECT typeof("content"), CASE WHEN octet_length("content") <= ? THEN CAST("content" AS BLOB) END
            FROM "AgLibraryCollectionContent" WHERE "owningModule" = 'ag.library.smart_collection' LIMIT \(Self.maximumSmartCollections)
            """, arguments: [LuaTableLimits.catalog.maximumBytes])
        while let row = try cursor.next() {
            guard LightroomValues.text(row[0] as DatabaseValue, limit: 8) == "text", let bytes = LightroomValues.blob(row[1] as DatabaseValue),
                  let summary = try? LightroomSmartRules.summarize(bytes)
            else {
                unreadable += 1
                continue
            }
            rules += summary.ruleCount
            if summary.unreadableItems > 0 { unreadable += 1 }
        }
        add(.collectionsSmartRules, rules, nil)
        add(.collectionsSmartUnreadable, unreadable, nil)
    }

    // MARK: Roots and files

    func roots() throws -> [LightroomRootRecord] {
        guard schema.supports(.foldersAndRoots) else { return [] }
        return try read("read Lightroom root folders") { db in
            var folderCounts: [Int64: Int] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT \"rootFolder\", COUNT(*) FROM \"AgLibraryFolder\" GROUP BY \"rootFolder\" LIMIT \(Self.maximumRoots)") {
                if let root = LightroomValues.int64(row[0] as DatabaseValue), let n = LightroomValues.int64(row[1] as DatabaseValue) {
                    folderCounts[root] = Int(clamping: n)
                }
            }
            var photoCounts: [Int64: Int] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT fo."rootFolder", COUNT(*) FROM "Adobe_images" i
                JOIN "AgLibraryFile" fi ON fi."id_local" = i."rootFile"
                JOIN "AgLibraryFolder" fo ON fo."id_local" = fi."folder"
                GROUP BY fo."rootFolder" LIMIT \(Self.maximumRoots)
                """) {
                if let root = LightroomValues.int64(row[0] as DatabaseValue), let n = LightroomValues.int64(row[1] as DatabaseValue) {
                    photoCounts[root] = Int(clamping: n)
                }
            }
            let relative = schema.column("AgLibraryRootFolder", "relativePathFromCatalog")
            let rows = try Row.fetchAll(db, sql: """
                SELECT "id_local", \(Self.boundedText("\"name\"", 1024)), \(Self.boundedText("\"absolutePath\"", 4096)),
                       \(Self.boundedText(relative, 4096))
                FROM "AgLibraryRootFolder" WHERE typeof("id_local") = 'integer' ORDER BY "id_local" LIMIT \(Self.maximumRoots)
                """)
            return rows.compactMap { row -> LightroomRootRecord? in
                guard let id = LightroomValues.int64(row[0] as DatabaseValue) else { return nil }
                let relativePath = LightroomValues.text(row[3] as DatabaseValue)
                return LightroomRootRecord(
                    id: id, name: LightroomValues.text(row[1] as DatabaseValue, limit: 1024) ?? "",
                    absolutePath: LightroomValues.text(row[2] as DatabaseValue) ?? "",
                    relativePathFromCatalog: (relativePath ?? "").isEmpty ? nil : relativePath,
                    folderCount: folderCounts[id] ?? 0, photoCount: photoCounts[id] ?? 0
                )
            }
        }
    }

    func filePage(inRoot rootID: Int64, after idLocal: Int64, limit: Int) throws -> [LightroomFileRecord] {
        guard schema.supports(.foldersAndRoots) else { return [] }
        let bounded = max(1, min(limit, Self.maximumPage))
        return try read("read Lightroom file records") { db in
            // Rows without a text base name are filtered here, not after the LIMIT: a page of
            // only such rows would otherwise come back empty and end the caller's paging early.
            let rows = try Row.fetchAll(db, sql: """
                SELECT fi."id_local", \(Self.boundedText("fo.\"pathFromRoot\"", 4096)), \(Self.boundedText("fi.\"baseName\"", 1024)),
                       \(Self.boundedText("fi.\"extension\"", 64))
                FROM "AgLibraryFile" fi JOIN "AgLibraryFolder" fo ON fo."id_local" = fi."folder"
                WHERE fo."rootFolder" = ? AND fi."id_local" > ? AND typeof(fi."id_local") = 'integer'
                  AND typeof(fi."baseName") = 'text' AND fi."baseName" != ''
                ORDER BY fi."id_local" LIMIT ?
                """, arguments: [rootID, idLocal, bounded])
            return rows.compactMap { row -> LightroomFileRecord? in
                guard let id = LightroomValues.int64(row[0] as DatabaseValue), let base = LightroomValues.text(row[2] as DatabaseValue), !base.isEmpty
                else { return nil }
                let folder = LightroomValues.text(row[1] as DatabaseValue) ?? ""
                let fileExtension = LightroomValues.text(row[3] as DatabaseValue) ?? ""
                // `pathFromRoot` is empty for the root itself and ends with "/" otherwise.
                let prefix = folder.isEmpty || folder.hasSuffix("/") ? folder : folder + "/"
                return LightroomFileRecord(id: id, relativePath: prefix + base + (fileExtension.isEmpty ? "" : "." + fileExtension))
            }
        }
    }

    // MARK: Photos and develop settings

    func photoPage(after idLocal: Int64, limit: Int) throws -> [LightroomPhotoScanRecord] {
        let bounded = max(1, min(limit, Self.maximumPage))
        return try read("read Lightroom photos") { db in
            let master = schema.column("Adobe_images", "masterImage")
            let images = try Row.fetchAll(db, sql: """
                SELECT "id_local", \(master) FROM "Adobe_images"
                WHERE "id_local" > ? AND typeof("id_local") = 'integer' ORDER BY "id_local" LIMIT ?
                """, arguments: [idLocal, bounded])
            let ids = images.compactMap { LightroomValues.int64($0[0] as DatabaseValue) }
            guard !ids.isEmpty else { return [] }
            var scans: [Int64: LightroomDevelopScan] = [:]
            if schema.supports(.developSettings) {
                let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
                // Lengths are checked in SQL, so an oversized value is never copied out.
                let cursor = try Row.fetchCursor(db, sql: """
                    SELECT "image", typeof("text"), CASE WHEN octet_length("text") <= ? THEN CAST("text" AS BLOB) END
                    FROM "Adobe_imageDevelopSettings" WHERE "image" IN (\(placeholders))
                    """, arguments: StatementArguments([LuaTableLimits.catalog.maximumBytes] + ids.map { Int($0) }))
                while let row = try cursor.next() {
                    guard let image = LightroomValues.int64(row[0] as DatabaseValue), scans[image] == nil else { continue }
                    scans[image] = Self.developScan(kind: LightroomValues.text(row[1] as DatabaseValue, limit: 8), value: row[2])
                }
            }
            return images.compactMap { row -> LightroomPhotoScanRecord? in
                guard let id = LightroomValues.int64(row[0] as DatabaseValue) else { return nil }
                return LightroomPhotoScanRecord(id: id, isVirtualCopy: !(row[1] as DatabaseValue).isNull, develop: scans[id] ?? .absent)
            }
        }
    }

    /// TEXT is the settings' UTF-8 bytes; a BLOB is the length + zlib framing (history steps
    /// and snapshots; accepted here too). A NULL text is "no settings"; a value over the
    /// parser's bound, or of another storage class, blocks the edits of that photo only.
    static func developScan(kind: String?, value: DatabaseValue) -> LightroomDevelopScan {
        let bytes: [UInt8]
        switch kind {
        case "null":
            return .absent
        case "text":
            guard let raw = LightroomValues.blob(value) else { return .blocked(kind: ParseFailure.Kind.limitExceeded.rawValue) }
            bytes = raw
        case "blob":
            guard let raw = LightroomValues.blob(value) else { return .blocked(kind: ParseFailure.Kind.limitExceeded.rawValue) }
            do {
                bytes = try LightroomBlob.inflate(raw)
            } catch {
                return .blocked(kind: failureKind(error))
            }
        default:
            return .blocked(kind: ParseFailure.Kind.malformed.rawValue)
        }
        do {
            return .parsed(facts(try LightroomDevelopSettings.summarize(bytes)))
        } catch {
            return .blocked(kind: failureKind(error))
        }
    }

    /// The typed parser failure's kind (every parser here throws only `ParseFailure`).
    static func failureKind(_ error: any Error) -> String {
        ((error as Any) as? ParseFailure)?.kind.rawValue ?? ParseFailure.Kind.malformed.rawValue
    }

    static func facts(_ summary: LightroomDevelopSummary) -> LightroomDevelopFacts {
        let masks = summary.masks.map { mask -> LightroomMaskFact in
            let shape: LightroomMaskFact.Shape
            switch mask.shape {
            case .radialGradient: shape = .radialGradient
            case .linearGradient: shape = .linearGradient
            case .brush: shape = .brush
            case .range: shape = .range
            case .image: shape = .aiSelection
            case .unknown: shape = .unknown
            }
            return LightroomMaskFact(shape: shape, subType: mask.subType, subCategory: mask.subCategory, inverted: mask.inverted)
        }
        let fields = summary.leaves.map { leaf -> LightroomDevelopField in
            let value: LightroomDevelopField.Value
            switch leaf.value {
            case .bool(let flag): value = .bool(flag)
            case .number(let text): value = .number(text)
            case .string(let text): value = .string(text)
            case .longString(let byteCount): value = .longString(byteCount: byteCount)
            case .emptyTable: value = .emptyTable
            }
            return LightroomDevelopField(path: leaf.path, value: value)
        }
        return LightroomDevelopFacts(
            processVersion: summary.processVersion.map { String($0.prefix(32)) }, cameraProfile: summary.cameraProfile.map { String($0.prefix(128)) },
            lookName: summary.lookName.map { String($0.prefix(128)) },
            lensProfileByName: summary.hasLensProfileName, hasAppliedPresetRecord: summary.hasAppliedPresetRecord, masks: masks,
            document: LightroomDevelopDocument(
                processVersion: summary.processVersion.map { String($0.prefix(32)) }, fields: fields, truncated: summary.leavesTruncated
            )
        )
    }

    // MARK: History

    func historySteps(forImage idLocal: Int64) throws -> [LightroomHistoryStepRecord] {
        try historySteps(forImage: idLocal, keepSettings: false)
    }

    /// S23c: with `keepSettings`, a readable step also carries its settings text in Lightroom's
    /// framing (a stored blob as it is; a text step framed here) for *Keep full Lightroom history*.
    func historySteps(forImage idLocal: Int64, keepSettings: Bool) throws -> [LightroomHistoryStepRecord] {
        guard schema.supports(.historyAndSnapshots) else { return [] }
        // Pre-build review, batch B1-I: with *Keep full Lightroom history* every readable step's framed
        // text stays in memory until its window commits, and a page always holds at least one photo
        // whatever its size (10,000 steps of up to 8 MiB each). The kept texts of one photo are
        // therefore bounded; a step past the bound is reported like an unreadable one (its name and
        // date are kept, its settings and their hash are not), never cut.
        let table = "Adobe_libraryImageDevelopHistoryStep"
        let name = schema.column(table, "name")
        let date = schema.column(table, "dateCreated")
        let order = schema.has(table, "dateCreated") ? "ORDER BY \"dateCreated\"" : ""
        return try read("read Lightroom history steps") { db in
            var steps: [LightroomHistoryStepRecord] = []
            var keptBytes = 0
            let cursor = try Row.fetchCursor(db, sql: """
                SELECT \(Self.boundedText(name, 1024)), \(date), typeof("text"), CASE WHEN octet_length("text") <= ? THEN CAST("text" AS BLOB) END
                FROM "\(table)" WHERE "image" = ? \(order) LIMIT \(Self.maximumHistorySteps)
                """, arguments: [LightroomBlob.maximumLuaLength, idLocal])
            while let row = try cursor.next() {
                let kind = LightroomValues.text(row[2] as DatabaseValue, limit: 8)
                var digest: SHA256Digest?
                var failure: String?
                var framed: [UInt8]?
                var decodedLength: Int?
                do {
                    guard let raw = LightroomValues.blob(row[3] as DatabaseValue), kind == "blob" || kind == "text" else {
                        throw ParseFailure(kind == "blob" || kind == "text" ? .limitExceeded : .malformed, "history step is not readable text")
                    }
                    let decoded = try kind == "blob" ? LightroomBlob.inflate(raw) : raw
                    guard try LuaTableParser.parse(decoded).name == LightroomDevelopSettings.documentName else {
                        throw ParseFailure(.malformed, "unexpected top-level name", offset: 0)
                    }
                    digest = try? SHA256Digest(bytes: ParserSHA256.digest(decoded))
                    if keepSettings, digest != nil {
                        // A stored blob is already Lightroom's framing (it inflated above); text is framed here.
                        let kept = kind == "blob" ? raw : try LightroomBlob.deflate(decoded)
                        guard keptBytes + kept.count <= Self.maximumKeptHistoryBytes else {
                            throw ParseFailure(.limitExceeded, "the kept history settings of one photo are over their bound")
                        }
                        keptBytes += kept.count
                        framed = kept
                        decodedLength = decoded.count
                    }
                } catch {
                    failure = Self.failureKind(error)
                    // A step that failed carries no hash (a step over the kept-settings bound fails after its hash was read).
                    digest = nil
                    framed = nil
                    decodedLength = nil
                }
                steps.append(LightroomHistoryStepRecord(
                    name: LightroomValues.text(row[0] as DatabaseValue, limit: 1024), dateCreated: LightroomValues.double(row[1] as DatabaseValue),
                    settingsSHA256: digest, failureKind: failure, framedSettings: framed, decodedLength: decodedLength
                ))
            }
            return steps
        }
    }
}
