import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import PhotoParsers

// S23b: the import reads of a staged Lightroom catalog (S23 brief sections 4 and 5), on the same
// hardened read-only connection as the preview (ADR-057; LightroomCatalogReader.swift). The rules
// are the preview's: named columns of named ordinary tables only (the column contract), every
// text or blob length checked in SQL before it is copied out, every list bounded, every value
// read through ``LightroomValues`` (an unexpected storage class reads as nil, never a trap).

extension GRDBLightroomCatalogSourceFactory: LightroomCatalogImportSourceFactory {
    public func openForImport(_ staged: LightroomStagedCatalog) throws -> any LightroomCatalogImportSource {
        guard let source = try open(staged) as? GRDBLightroomCatalogSource else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "the Lightroom source factory returned another source type")
        }
        return source
    }
}

extension GRDBLightroomCatalogSource: LightroomCatalogImportSource {
    static let maximumFolders = 100_000
    static let maximumCollections = 10_000
    static let maximumKeywords = 100_000
    static let maximumSynonymsPerKeyword = 64
    static let maximumKeywordsPerPhoto = 512
    static let maximumMembershipsPerPhoto = 10_000
    static let maximumSnapshotsPerPhoto = 1_000
    static let maximumRuleBytes = 65_536
    /// Text fields (caption, copyright): read up to this many bytes; longer ones are cut here and
    /// rejected by the descriptive bounds in the application (reported, never stored cut).
    static let maximumFieldBytes = 16_384
    static let maximumGlobalIDBytes = 64
    /// An original's folder path and its file name parts are read one scalar past what the catalog stores (4,096 and
    /// 1,024; ``LightroomOriginalPath``), so a longer one reaches the import as longer and is skipped (follow-up round
    /// 2, item 4: never stored cut). SQLite's `substr` counts scalars, as the stored CHECKs do.
    static let pathReadScalars = LightroomOriginalPath.maximumRelativePathScalars + 1
    static let nameReadScalars = LightroomOriginalPath.maximumFileNameScalars + 1
    static let publishOffset = LightroomCollectionRecord.publishOffset
    /// Decoded bytes of develop, metadata and snapshot texts one page may hold (pre-build review,
    /// batch B1-I). The page's byte budget counts *stored* bytes, and a framed text may inflate a
    /// thousandfold: without this bound a small hostile catalog (1,000 snapshots per photo, each a
    /// few kilobytes that declare 8 MiB) would fill memory. A text past the bound is `unreadable`
    /// (`limitExceeded`) for its photo or snapshot only; the photo's organization still imports.
    /// A real page is far below it (tens of kilobytes per text).
    static let maximumDecodedPageBytes = 128 << 20

    private static func integer(_ db: Database, _ sql: String, _ arguments: StatementArguments = StatementArguments()) throws -> Int {
        try DatabaseValue.fetchOne(db, sql: sql, arguments: arguments).flatMap(LightroomValues.int64).map { Int(clamping: $0) } ?? 0
    }

    private static func placeholders(_ count: Int) -> String {
        Array(repeating: "?", count: count).joined(separator: ",")
    }

    private static func tooLarge(_ what: String, _ limit: Int) -> PhotoError {
        PhotoError(.unsupportedFormat, safeDiagnostic: "the Lightroom catalog has more than \(limit) \(what); TruongRoom does not import it partly")
    }

    // MARK: Structure

    public func catalogStructure() throws -> LightroomCatalogStructure {
        let rootRecords = try roots()
        return try read("read the Lightroom catalog structure") { db in
            let identity = try Self.identity(db, schema: schema)
            let photos = try Self.integer(db, "SELECT COUNT(*) FROM \"Adobe_images\"")
            let copies = schema.has("Adobe_images", "masterImage")
                ? try Self.integer(db, "SELECT COUNT(*) FROM \"Adobe_images\" WHERE \"masterImage\" IS NOT NULL") : 0
            let stacks = schema.supports(.stacks) ? try Self.integer(db, "SELECT COUNT(*) FROM \"AgLibraryFolderStack\"") : 0
            return LightroomCatalogStructure(
                identity: identity, roots: rootRecords, folders: try folders(db), collections: try collections(db), keywords: try keywords(db),
                photoCount: photos, masterCount: photos - copies, stackCount: stacks
            )
        }
    }

    /// `Adobe_storeProviderID` (recalled name; unverified) when it is a short printable text, else
    /// the `id_global` of the lowest `id_local` photo.
    static func identity(_ db: Database, schema: LightroomSchema) throws -> LightroomCatalogIdentity {
        let stored = try DatabaseValue.fetchOne(db, sql: """
            SELECT CASE WHEN typeof("value") = 'text' AND length("value") BETWEEN 8 AND 120 THEN "value" END
            FROM "Adobe_variablesTable" WHERE "name" = 'Adobe_storeProviderID' LIMIT 1
            """)
        if let text = stored.flatMap({ LightroomValues.text($0, limit: 120) }), isPrintable(text) {
            return LightroomCatalogIdentity(value: "lr:" + text, source: .storeProvider)
        }
        let first = try DatabaseValue.fetchOne(db, sql: """
            SELECT CASE WHEN typeof("id_global") = 'text' AND length("id_global") BETWEEN 1 AND 64 THEN "id_global" END
            FROM "Adobe_images" WHERE typeof("id_local") = 'integer' ORDER BY "id_local" LIMIT 1
            """)
        if let text = first.flatMap({ LightroomValues.text($0, limit: 64) }), isPrintable(text) {
            return LightroomCatalogIdentity(value: "lr-first:" + text, source: .firstImage)
        }
        return LightroomCatalogIdentity(value: "lr-empty", source: .empty)
    }

    static func isPrintable(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy { $0.value >= 0x21 && $0.value < 0x7F }
    }

    private func folders(_ db: Database) throws -> [LightroomFolderRecord] {
        guard schema.supports(.foldersAndRoots) else { return [] }
        let rows = try Row.fetchAll(db, sql: """
            SELECT "id_local", "rootFolder", \(Self.boundedText("\"pathFromRoot\"", 4096)) FROM "AgLibraryFolder"
            WHERE typeof("id_local") = 'integer' ORDER BY "id_local" LIMIT \(Self.maximumFolders + 1)
            """)
        guard rows.count <= Self.maximumFolders else { throw Self.tooLarge("folders", Self.maximumFolders) }
        return rows.compactMap { row in
            guard let id = LightroomValues.int64(row[0] as DatabaseValue), let root = LightroomValues.int64(row[1] as DatabaseValue) else { return nil }
            return LightroomFolderRecord(id: id, rootID: root, pathFromRoot: LightroomValues.text(row[2] as DatabaseValue) ?? "")
        }
    }

    /// Every collection, set and smart collection, and the publish-service collections (ADR-050.1).
    private func collections(_ db: Database) throws -> [LightroomCollectionRecord] {
        guard schema.supports(.collections) else { return [] }
        var counts: [Int64: Int] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT \"collection\", COUNT(*) FROM \"AgLibraryCollectionImage\" GROUP BY \"collection\" LIMIT \(Self.maximumCollections + 1)") {
            if let id = LightroomValues.int64(row[0] as DatabaseValue), let n = LightroomValues.int64(row[1] as DatabaseValue) { counts[id] = Int(clamping: n) }
        }
        var rules: [Int64: (bytes: [UInt8]?, unreadable: Bool)] = [:]
        let ruleRows = try Row.fetchAll(db, sql: """
            SELECT "collection", typeof("content"), CASE WHEN octet_length("content") <= ? THEN CAST("content" AS BLOB) END
            FROM "AgLibraryCollectionContent" WHERE "owningModule" = 'ag.library.smart_collection' LIMIT \(Self.maximumCollections + 1)
            """, arguments: [Self.maximumRuleBytes])
        for row in ruleRows {
            guard let id = LightroomValues.int64(row[0] as DatabaseValue), rules[id] == nil else { continue }
            let bytes = LightroomValues.text(row[1] as DatabaseValue, limit: 8) == "text" ? LightroomValues.blob(row[2] as DatabaseValue) : nil
            rules[id] = (bytes, bytes == nil)
        }
        let system = schema.has("AgLibraryCollection", "systemOnly")
            ? "CASE WHEN \"systemOnly\" IS NULL OR \"systemOnly\" = 0 OR \"systemOnly\" IN ('', '0', '0.0') THEN 0 ELSE 1 END" : "0"
        let rows = try Row.fetchAll(db, sql: """
            SELECT "id_local", "parent", \(Self.boundedText("\"name\"", 1024)), \(Self.boundedText("\"creationId\"", 128)), \(system)
            FROM "AgLibraryCollection" WHERE typeof("id_local") = 'integer' ORDER BY "id_local" LIMIT \(Self.maximumCollections + 1)
            """)
        guard rows.count <= Self.maximumCollections else { throw Self.tooLarge("collections", Self.maximumCollections) }
        var records: [LightroomCollectionRecord] = []
        for row in rows {
            guard let id = LightroomValues.int64(row[0] as DatabaseValue) else { continue }
            let creation = LightroomValues.text(row[3] as DatabaseValue, limit: 128) ?? ""
            let isSystem = LightroomValues.int64(row[4] as DatabaseValue) == 1
            let role: LightroomCollectionRole
            var origin: String?
            switch creation {
            case "com.adobe.ag.library.group": role = .set
            case "com.adobe.ag.library.smart_collection": role = .smart
            case "com.adobe.ag.library.collection": role = isSystem ? .quick : .regular
            default:
                if isSystem {
                    role = .internalSystem
                } else {
                    role = .otherModule
                    origin = LightroomImportText.moduleName(creationID: creation)
                }
            }
            let rule = rules[id]
            records.append(LightroomCollectionRecord(
                id: id, parentID: LightroomValues.int64(row[1] as DatabaseValue), name: LightroomValues.text(row[2] as DatabaseValue, limit: 1024) ?? "",
                role: role, origin: origin, creationID: creation.isEmpty ? "unknown" : creation,
                smartRule: role == .smart ? rule?.bytes : nil, smartRuleUnreadable: role == .smart && (rule?.unreadable ?? true),
                memberCount: counts[id] ?? 0
            ))
        }
        // Publish-service collections (counted by the preview): ordinary collections labeled
        // "Publish" (ADR-050.1), top level, read only when the tables have the columns used here.
        if schema.has("AgLibraryPublishedCollection", "id_local"), schema.has("AgLibraryPublishedCollection", "name") {
            var publishCounts: [Int64: Int] = [:]
            if schema.has("AgLibraryPublishedCollectionImage", "collection"), schema.has("AgLibraryPublishedCollectionImage", "image") {
                for row in try Row.fetchAll(db, sql: """
                    SELECT "collection", COUNT(*) FROM "AgLibraryPublishedCollectionImage" GROUP BY "collection" LIMIT \(Self.maximumCollections + 1)
                    """) {
                    if let id = LightroomValues.int64(row[0] as DatabaseValue), let n = LightroomValues.int64(row[1] as DatabaseValue) { publishCounts[id] = Int(clamping: n) }
                }
            }
            let creation = schema.column("AgLibraryPublishedCollection", "creationId")
            let published = try Row.fetchAll(db, sql: """
                SELECT "id_local", \(Self.boundedText("\"name\"", 1024)), \(Self.boundedText(creation, 128)) FROM "AgLibraryPublishedCollection"
                WHERE typeof("id_local") = 'integer' ORDER BY "id_local" LIMIT \(Self.maximumCollections + 1)
                """)
            guard records.count + published.count <= Self.maximumCollections else { throw Self.tooLarge("collections", Self.maximumCollections) }
            for row in published {
                guard let id = LightroomValues.int64(row[0] as DatabaseValue), id >= 0, id < Self.publishOffset else { continue }
                records.append(LightroomCollectionRecord(
                    id: Self.publishOffset + id, parentID: nil, name: LightroomValues.text(row[1] as DatabaseValue, limit: 1024) ?? "", role: .otherModule,
                    origin: "Publish", creationID: LightroomValues.text(row[2] as DatabaseValue, limit: 128).flatMap { $0.isEmpty ? nil : $0 } ?? "publish", smartRule: nil,
                    smartRuleUnreadable: false, memberCount: publishCounts[id] ?? 0
                ))
            }
        }
        return records
    }

    /// Keywords with their synonyms. The root tag (`AgLibraryKeyword_rootTagID`, or the nameless
    /// parentless row) is not a keyword; its children are top-level keywords.
    private func keywords(_ db: Database) throws -> [LightroomKeywordRecord] {
        guard schema.supports(.keywords) else { return [] }
        let rootTag = try DatabaseValue.fetchOne(db, sql: """
            SELECT "value" FROM "Adobe_variablesTable" WHERE "name" = 'AgLibraryKeyword_rootTagID' LIMIT 1
            """).flatMap { value -> Int64? in
            if let number = LightroomValues.int64(value) { return number }
            return LightroomValues.text(value, limit: 20).flatMap { Int64($0) }
        }
        var synonyms: [Int64: [String]] = [:]
        let synonymRows = try Row.fetchAll(db, sql: """
            SELECT "keyword", \(Self.boundedText("\"name\"", 256)) FROM "AgLibraryKeywordSynonym" ORDER BY "keyword", "name" LIMIT \(Self.maximumKeywords + 1)
            """)
        for row in synonymRows {
            guard let keyword = LightroomValues.int64(row[0] as DatabaseValue), let name = LightroomValues.text(row[1] as DatabaseValue, limit: 256), !name.isEmpty
            else { continue }
            if synonyms[keyword, default: []].count < Self.maximumSynonymsPerKeyword { synonyms[keyword, default: []].append(name) }
        }
        func flag(_ column: String) -> String {
            schema.has("AgLibraryKeyword", column) ? "CASE WHEN \"\(column)\" IS NULL OR \"\(column)\" != 0 THEN 1 ELSE 0 END" : "1"
        }
        let type = schema.column("AgLibraryKeyword", "keywordType")
        let rows = try Row.fetchAll(db, sql: """
            SELECT "id_local", "parent", \(Self.boundedText("\"name\"", 256)), CASE WHEN \(type) = 'person' THEN 1 ELSE 0 END,
                   \(flag("includeOnExport")), \(flag("includeParents")), \(flag("includeSynonyms"))
            FROM "AgLibraryKeyword" WHERE typeof("id_local") = 'integer' ORDER BY "id_local" LIMIT \(Self.maximumKeywords + 1)
            """)
        guard rows.count <= Self.maximumKeywords else { throw Self.tooLarge("keywords", Self.maximumKeywords) }
        var records: [LightroomKeywordRecord] = []
        for row in rows {
            guard let id = LightroomValues.int64(row[0] as DatabaseValue), id != rootTag else { continue }
            let parent = LightroomValues.int64(row[1] as DatabaseValue)
            guard let name = LightroomValues.text(row[2] as DatabaseValue, limit: 256), !name.isEmpty else { continue }   // the nameless root
            records.append(LightroomKeywordRecord(
                id: id, parentID: parent == rootTag ? nil : parent, name: name, isPerson: LightroomValues.int64(row[3] as DatabaseValue) == 1,
                includeOnExport: LightroomValues.int64(row[4] as DatabaseValue) == 1, exportParents: LightroomValues.int64(row[5] as DatabaseValue) == 1,
                exportSynonyms: LightroomValues.int64(row[6] as DatabaseValue) == 1, synonyms: synonyms[id] ?? []
            ))
        }
        return records
    }

    // MARK: Resume (follow-up round 2, item 1)

    /// Masters after `idLocal` under `roots` and every virtual copy of one of them (see the protocol). The roots are
    /// bound in chunks of 500 (they are distinct, so the counts add up).
    public func remainingPhotoCount(underRoots roots: Set<Int64>, mastersAfter idLocal: Int64) throws -> Int {
        guard schema.supports(.foldersAndRoots), !roots.isEmpty else { return 0 }
        let hasMaster = schema.has("Adobe_images", "masterImage")
        let sorted = roots.sorted()
        var total = 0
        for start in stride(from: 0, to: sorted.count, by: 500) {
            let chunk = Array(sorted[start..<min(start + 500, sorted.count)])
            let masterOf = hasMaster ? "coalesce(i.\"masterImage\", i.\"id_local\")" : "i.\"id_local\""
            let masterOnly = hasMaster ? "AND m.\"masterImage\" IS NULL" : ""
            total += try read("count a Lightroom import's remaining photos") { db in
                try Self.integer(db, """
                    SELECT COUNT(*) FROM "Adobe_images" i
                    JOIN "Adobe_images" m ON m."id_local" = \(masterOf)
                    JOIN "AgLibraryFile" fi ON fi."id_local" = m."rootFile" JOIN "AgLibraryFolder" fo ON fo."id_local" = fi."folder"
                    WHERE typeof(m."id_local") = 'integer' AND m."id_local" > ? \(masterOnly) AND fo."rootFolder" IN (\(Self.placeholders(chunk.count)))
                    """, StatementArguments([Int(idLocal)] + chunk.map { Int($0) }))
            }
        }
        return total
    }

    // MARK: Photo pages

    public func importPage(pass: LightroomPhotoPass, after idLocal: Int64, limit: Int, byteBudget: Int) throws -> [LightroomPhotoImportRecord] {
        try importPage(pass: pass, after: idLocal, limit: limit, byteBudget: byteBudget, keepingHistorySettings: false)
    }

    /// S23c: the page, optionally with each readable history step's framed settings text (the byte
    /// budget below already counts the history texts' stored lengths).
    public func importPage(
        pass: LightroomPhotoPass, after idLocal: Int64, limit: Int, byteBudget: Int, keepingHistorySettings: Bool
    ) throws -> [LightroomPhotoImportRecord] {
        let bounded = max(1, min(limit, Self.maximumPage))
        let hasMaster = schema.has("Adobe_images", "masterImage")
        if pass == .copies, !hasMaster { return [] }
        let filter = hasMaster ? (pass == .masters ? "AND \"masterImage\" IS NULL" : "AND \"masterImage\" IS NOT NULL") : ""
        // The page's rows and their text sizes (lengths only; nothing large is copied yet).
        let candidates = try read("size a Lightroom photo page") { db -> [(Int64, Int)] in
            let develop = schema.supports(.developSettings)
                ? "coalesce((SELECT max(octet_length(d.\"text\")) FROM \"Adobe_imageDevelopSettings\" d WHERE d.\"image\" = i.\"id_local\"), 0)" : "0"
            let snapshots = schema.supports(.historyAndSnapshots)
                ? "coalesce((SELECT sum(octet_length(s.\"text\")) FROM \"Adobe_libraryImageDevelopSnapshot\" s WHERE s.\"image\" = i.\"id_local\"), 0)" : "0"
            let history = schema.supports(.historyAndSnapshots)
                ? "coalesce((SELECT sum(octet_length(h.\"text\")) FROM \"Adobe_libraryImageDevelopHistoryStep\" h WHERE h.\"image\" = i.\"id_local\"), 0)" : "0"
            let metadata = schema.supports(.metadata)
                ? "coalesce((SELECT max(octet_length(m.\"xmp\")) FROM \"Adobe_AdditionalMetadata\" m WHERE m.\"image\" = i.\"id_local\"), 0)" : "0"
            let rows = try Row.fetchAll(db, sql: """
                SELECT i."id_local", \(develop) + \(snapshots) + \(history) + \(metadata) FROM "Adobe_images" i
                WHERE i."id_local" > ? AND typeof(i."id_local") = 'integer' \(filter.replacingOccurrences(of: "\"masterImage\"", with: "i.\"masterImage\""))
                ORDER BY i."id_local" LIMIT ?
                """, arguments: [idLocal, bounded])
            return rows.compactMap { row in
                guard let id = LightroomValues.int64(row[0] as DatabaseValue) else { return nil }
                return (id, Int(clamping: LightroomValues.int64(row[1] as DatabaseValue) ?? 0))
            }
        }
        var ids: [Int64] = []
        var bytes = 0
        for (id, size) in candidates {
            if !ids.isEmpty, bytes + size > byteBudget { break }
            ids.append(id)
            bytes += size
        }
        guard !ids.isEmpty else { return [] }
        var records = try read("read a Lightroom photo page") { db in try photoRecords(db, ids: ids) }
        // History steps: decoded and parsed one photo at a time (bounded per photo).
        for index in records.indices {
            let steps = try historySteps(forImage: records[index].id, keepSettings: keepingHistorySettings)
            records[index] = records[index].withHistory(steps)
        }
        return records
    }

    private func photoRecords(_ db: Database, ids: [Int64]) throws -> [LightroomPhotoImportRecord] {
        let marks = Self.placeholders(ids.count)
        let idArguments = StatementArguments(ids.map { Int($0) })
        func column(_ name: String) -> String { schema.column("Adobe_images", name, qualifier: "i") }
        let ratings = schema.supports(.ratingsFlagsLabels)
        let images = try Row.fetchAll(db, sql: """
            SELECT i."id_local", \(Self.boundedText("i.\"id_global\"", Self.maximumGlobalIDBytes)), \(column("masterImage")),
                   \(Self.boundedText(column("copyName"), 256)), i."rootFile", \(Self.boundedText("i.\"fileFormat\"", 16)),
                   \(Self.boundedText("i.\"captureTime\"", 64)), \(Self.boundedText("i.\"orientation\"", 8)), \(column("fileWidth")), \(column("fileHeight")),
                   \(ratings ? "i.\"rating\"" : "NULL"), \(ratings ? "i.\"pick\"" : "NULL"), \(ratings ? Self.boundedText("i.\"colorLabels\"", 64) : "NULL"),
                   CASE WHEN typeof(i."id_global") = 'text' AND length(i."id_global") > \(Self.maximumGlobalIDBytes) THEN 1 ELSE 0 END,
                   \(column("masterImage") == "NULL" ? "NULL" : "(SELECT " + Self.boundedText("mi.\"id_global\"", Self.maximumGlobalIDBytes)
                       + " FROM \"Adobe_images\" mi WHERE mi.\"id_local\" = i.\"masterImage\")")
            FROM "Adobe_images" i WHERE i."id_local" IN (\(marks)) ORDER BY i."id_local"
            """, arguments: idArguments)

        // Original files (masters' rootFile).
        var files: [Int64: LightroomPhotoFile] = [:]
        if schema.supports(.foldersAndRoots) {
            let md5 = schema.column("AgLibraryFile", "md5", qualifier: "fi")
            let rows = try Row.fetchAll(db, sql: """
                SELECT i."id_local", fo."rootFolder", fo."id_local", \(Self.boundedText("fo.\"pathFromRoot\"", Self.pathReadScalars)),
                       \(Self.boundedText("fi.\"baseName\"", Self.nameReadScalars)), \(Self.boundedText("fi.\"extension\"", Self.nameReadScalars)),
                       \(Self.boundedText(md5, 64))
                FROM "Adobe_images" i JOIN "AgLibraryFile" fi ON fi."id_local" = i."rootFile" JOIN "AgLibraryFolder" fo ON fo."id_local" = fi."folder"
                WHERE i."id_local" IN (\(marks))
                """, arguments: idArguments)
            for row in rows {
                guard let image = LightroomValues.int64(row[0] as DatabaseValue), let root = LightroomValues.int64(row[1] as DatabaseValue),
                      let folder = LightroomValues.int64(row[2] as DatabaseValue),
                      let base = LightroomValues.text(row[4] as DatabaseValue, limit: Self.nameReadScalars), !base.isEmpty,
                      files[image] == nil
                else { continue }
                // Read one scalar past what is stored (follow-up round 2, item 4), so a longer path or name is seen as
                // longer and skipped (pathTooLong) by the import, never imported cut.
                let path = LightroomValues.text(row[3] as DatabaseValue, limit: Self.pathReadScalars) ?? ""
                let fileExtension = LightroomValues.text(row[5] as DatabaseValue, limit: Self.nameReadScalars) ?? ""
                let prefix = path.isEmpty || path.hasSuffix("/") ? path : path + "/"
                let name = base + (fileExtension.isEmpty ? "" : "." + fileExtension)
                files[image] = LightroomPhotoFile(
                    rootID: root, folderID: folder, relativePath: prefix + name, fileName: name,
                    md5: LightroomValues.text(row[6] as DatabaseValue, limit: 64).flatMap { $0.isEmpty ? nil : $0 }
                )
            }
        }

        // The decoded bytes this page may still hold (see ``maximumDecodedPageBytes``).
        var decodedBudget = Self.maximumDecodedPageBytes

        // Develop settings (TEXT, or the length + zlib framing).
        var develop: [Int64: LightroomTextColumn] = [:]
        if schema.supports(.developSettings) {
            let cursor = try Row.fetchCursor(db, sql: """
                SELECT "image", typeof("text"), CASE WHEN octet_length("text") <= ? THEN CAST("text" AS BLOB) END
                FROM "Adobe_imageDevelopSettings" WHERE "image" IN (\(marks))
                """, arguments: StatementArguments([LuaTableLimits.catalog.maximumBytes]) + idArguments)
            while let row = try cursor.next() {
                guard let image = LightroomValues.int64(row[0] as DatabaseValue), develop[image] == nil else { continue }
                develop[image] = Self.textColumn(kind: LightroomValues.text(row[1] as DatabaseValue, limit: 8), value: row[2], limit: LightroomBlob.maximumLuaLength,
                                                 budget: &decodedBudget)
            }
        }

        // Keywords and memberships.
        var keywords: [Int64: [Int64]] = [:]
        if schema.supports(.keywords) {
            for row in try Row.fetchAll(db, sql: """
                SELECT "image", "tag" FROM "AgLibraryKeywordImage" WHERE "image" IN (\(marks)) ORDER BY "image", "tag"
                LIMIT \(Self.maximumKeywordsPerPhoto * ids.count)
                """, arguments: idArguments) {
                guard let image = LightroomValues.int64(row[0] as DatabaseValue), let tag = LightroomValues.int64(row[1] as DatabaseValue) else { continue }
                if !(keywords[image]?.contains(tag) ?? false) { keywords[image, default: []].append(tag) }
            }
        }
        var memberships: [Int64: [LightroomMembershipRecord]] = [:]
        if schema.supports(.collections) {
            let position = schema.column("AgLibraryCollectionImage", "positionInCollection")
            for row in try Row.fetchAll(db, sql: """
                SELECT "image", "collection", \(position) FROM "AgLibraryCollectionImage" WHERE "image" IN (\(marks))
                LIMIT \(Self.maximumMembershipsPerPhoto * ids.count)
                """, arguments: idArguments) {
                guard let image = LightroomValues.int64(row[0] as DatabaseValue), let collection = LightroomValues.int64(row[1] as DatabaseValue) else { continue }
                memberships[image, default: []].append(LightroomMembershipRecord(collectionID: collection, position: LightroomValues.double(row[2] as DatabaseValue)))
            }
            if schema.has("AgLibraryPublishedCollectionImage", "collection"), schema.has("AgLibraryPublishedCollectionImage", "image") {
                for row in try Row.fetchAll(db, sql: """
                    SELECT "image", "collection" FROM "AgLibraryPublishedCollectionImage" WHERE "image" IN (\(marks))
                    LIMIT \(Self.maximumMembershipsPerPhoto * ids.count)
                    """, arguments: idArguments) {
                    guard let image = LightroomValues.int64(row[0] as DatabaseValue), let collection = LightroomValues.int64(row[1] as DatabaseValue),
                          collection >= 0, collection < Self.publishOffset
                    else { continue }
                    memberships[image, default: []].append(LightroomMembershipRecord(collectionID: Self.publishOffset + collection, position: nil))
                }
            }
        }

        // Metadata: IPTC caption and copyright, GPS presence, the XMP packet.
        var iptc: [Int64: (String?, String?)] = [:]
        var gps = Set<Int64>()
        var packets: [Int64: LightroomTextColumn] = [:]
        if schema.supports(.metadata) {
            let caption = schema.column("AgLibraryIPTC", "caption")
            let copyright = schema.column("AgLibraryIPTC", "copyright")
            for row in try Row.fetchAll(db, sql: """
                SELECT "image", \(Self.boundedText(caption, Self.maximumFieldBytes)), \(Self.boundedText(copyright, Self.maximumFieldBytes))
                FROM "AgLibraryIPTC" WHERE "image" IN (\(marks))
                """, arguments: idArguments) {
                guard let image = LightroomValues.int64(row[0] as DatabaseValue), iptc[image] == nil else { continue }
                iptc[image] = (LightroomValues.text(row[1] as DatabaseValue, limit: Self.maximumFieldBytes),
                               LightroomValues.text(row[2] as DatabaseValue, limit: Self.maximumFieldBytes))
            }
            if schema.has("AgHarvestedExifMetadata", "hasGPS") {
                for value in try DatabaseValue.fetchAll(db, sql: """
                    SELECT "image" FROM "AgHarvestedExifMetadata" WHERE "image" IN (\(marks)) AND "hasGPS" = 1
                    """, arguments: idArguments) {
                    if let image = LightroomValues.int64(value) { gps.insert(image) }
                }
            }
            let cursor = try Row.fetchCursor(db, sql: """
                SELECT "image", typeof("xmp"), CASE WHEN octet_length("xmp") <= ? THEN CAST("xmp" AS BLOB) END
                FROM "Adobe_AdditionalMetadata" WHERE "image" IN (\(marks))
                """, arguments: StatementArguments([LightroomBlob.maximumLuaLength]) + idArguments)
            while let row = try cursor.next() {
                guard let image = LightroomValues.int64(row[0] as DatabaseValue), packets[image] == nil else { continue }
                packets[image] = Self.textColumn(kind: LightroomValues.text(row[1] as DatabaseValue, limit: 8), value: row[2], limit: LightroomBlob.maximumLuaLength,
                                                 budget: &decodedBudget)
            }
        }

        // Snapshots.
        var snapshots: [Int64: [LightroomSnapshotRecord]] = [:]
        if schema.supports(.historyAndSnapshots) {
            let table = "Adobe_libraryImageDevelopSnapshot"
            let identifier = schema.column(table, "id_local")
            let name = schema.column(table, "name")
            let locked = schema.column(table, "locked")
            let cursor = try Row.fetchCursor(db, sql: """
                SELECT "image", \(identifier), \(Self.boundedText(name, 256)), \(locked), typeof("text"),
                       CASE WHEN octet_length("text") <= ? THEN CAST("text" AS BLOB) END
                FROM "\(table)" WHERE "image" IN (\(marks)) ORDER BY "image", \(identifier == "NULL" ? "rowid" : identifier)
                LIMIT \(Self.maximumSnapshotsPerPhoto * ids.count)
                """, arguments: StatementArguments([LightroomBlob.maximumLuaLength]) + idArguments)
            var ordinal: Int64 = 0
            while let row = try cursor.next() {
                guard let image = LightroomValues.int64(row[0] as DatabaseValue) else { continue }
                ordinal += 1
                let lockedValue = LightroomValues.int64(row[3] as DatabaseValue) ?? 0
                let settings = Self.textColumn(kind: LightroomValues.text(row[4] as DatabaseValue, limit: 8), value: row[5], limit: LightroomBlob.maximumLuaLength,
                                               budget: &decodedBudget)
                snapshots[image, default: []].append(LightroomSnapshotRecord(
                    id: LightroomValues.int64(row[1] as DatabaseValue) ?? -ordinal, name: LightroomValues.text(row[2] as DatabaseValue, limit: 256),
                    locked: lockedValue != 0, settings: settings
                ))
            }
        }

        return images.compactMap { row -> LightroomPhotoImportRecord? in
            guard let id = LightroomValues.int64(row[0] as DatabaseValue) else { return nil }
            let tooLong = LightroomValues.int64(row[13] as DatabaseValue) == 1
            let globalID = tooLong ? nil : LightroomValues.text(row[1] as DatabaseValue, limit: Self.maximumGlobalIDBytes).flatMap { $0.isEmpty ? nil : $0 }
            let master = LightroomValues.int64(row[2] as DatabaseValue)
            func dimension(_ value: DatabaseValue) -> Int? {
                guard let number = LightroomValues.int64(value), number > 0, number <= Int64(SourceImageMetadata.maximumDimension) else { return nil }
                return Int(number)
            }
            let (caption, copyright) = iptc[id] ?? (nil, nil)
            return LightroomPhotoImportRecord(
                id: id, globalID: globalID, masterID: master,
                masterGlobalID: master == nil ? nil : LightroomValues.text(row[14] as DatabaseValue, limit: Self.maximumGlobalIDBytes),
                copyName: LightroomValues.text(row[3] as DatabaseValue, limit: 256),
                file: master == nil ? files[id] : nil, fileFormat: LightroomValues.text(row[5] as DatabaseValue, limit: 16),
                captureTime: LightroomValues.text(row[6] as DatabaseValue, limit: 64), orientation: LightroomValues.text(row[7] as DatabaseValue, limit: 8),
                width: dimension(row[8]), height: dimension(row[9]), rating: LightroomValues.double(row[10] as DatabaseValue),
                pick: LightroomValues.double(row[11] as DatabaseValue), colorLabel: LightroomValues.text(row[12] as DatabaseValue, limit: 64),
                develop: develop[id] ?? .absent, keywordIDs: keywords[id] ?? [], memberships: memberships[id] ?? [], caption: caption, copyright: copyright,
                hasGPS: gps.contains(id), metadataPacket: packets[id] ?? .absent, snapshots: snapshots[id] ?? [], history: []
            )
        }
    }

    /// A TEXT value is the bytes themselves; a BLOB is Lightroom's length + zlib framing; NULL is
    /// absent; anything else, or a value over the bound, is unreadable (that photo only).
    static func textColumn(kind: String?, value: DatabaseValue, limit: Int) -> LightroomTextColumn {
        switch kind {
        case "null", nil:
            return .absent
        case "text":
            guard let raw = LightroomValues.blob(value) else { return .unreadable(kind: ParseFailure.Kind.limitExceeded.rawValue) }
            return raw.isEmpty ? .absent : .bytes(raw)
        case "blob":
            guard let raw = LightroomValues.blob(value) else { return .unreadable(kind: ParseFailure.Kind.limitExceeded.rawValue) }
            do {
                return .bytes(try LightroomBlob.inflate(raw, maximumDecodedLength: limit))
            } catch {
                return .unreadable(kind: failureKind(error))
            }
        default:
            return .unreadable(kind: ParseFailure.Kind.malformed.rawValue)
        }
    }

    /// ``textColumn(kind:value:limit:)`` within what is left of a page's decoded-byte budget: a framed
    /// text is inflated only when its declared length fits what is left (the declared length is
    /// checked before any allocation), and the bytes of a readable text are taken off the budget. A
    /// text that does not fit is `unreadable` (`limitExceeded`), never cut.
    static func textColumn(kind: String?, value: DatabaseValue, limit: Int, budget: inout Int) -> LightroomTextColumn {
        let column = textColumn(kind: kind, value: value, limit: min(limit, max(0, budget)))
        guard case .bytes(let bytes) = column else { return column }
        guard bytes.count <= budget else { return .unreadable(kind: ParseFailure.Kind.limitExceeded.rawValue) }
        budget -= bytes.count
        return column
    }

    public func membershipRanks(images: [Int64]) throws -> [Int64: [Int64: Int64]] {
        guard schema.supports(.collections), !images.isEmpty else { return [:] }
        let bounded = Array(images.prefix(Self.maximumPage))
        let marks = Self.placeholders(bounded.count)
        let position = schema.has("AgLibraryCollectionImage", "positionInCollection")
            ? "CASE WHEN typeof(%@.\"positionInCollection\") IN ('integer', 'real') THEN %@.\"positionInCollection\" ELSE 1e308 END" : "0"
        let mine = position.replacingOccurrences(of: "%@", with: "m")
        let other = position.replacingOccurrences(of: "%@", with: "o")
        return try read("rank Lightroom collection members") { db in
            var ranks: [Int64: [Int64: Int64]] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT m."image", m."collection",
                       (SELECT COUNT(*) FROM "AgLibraryCollectionImage" o WHERE o."collection" = m."collection"
                        AND (\(other) < \(mine) OR (\(other) = \(mine) AND o."image" < m."image")))
                FROM "AgLibraryCollectionImage" m WHERE m."image" IN (\(marks))
                """, arguments: StatementArguments(bounded.map { Int($0) })) {
                guard let image = LightroomValues.int64(row[0] as DatabaseValue), let collection = LightroomValues.int64(row[1] as DatabaseValue),
                      let rank = LightroomValues.int64(row[2] as DatabaseValue)
                else { continue }
                ranks[image, default: [:]][collection] = rank
            }
            if schema.has("AgLibraryPublishedCollectionImage", "collection"), schema.has("AgLibraryPublishedCollectionImage", "image") {
                for row in try Row.fetchAll(db, sql: """
                    SELECT m."image", m."collection",
                           (SELECT COUNT(*) FROM "AgLibraryPublishedCollectionImage" o WHERE o."collection" = m."collection" AND o."image" < m."image")
                    FROM "AgLibraryPublishedCollectionImage" m WHERE m."image" IN (\(marks))
                    """, arguments: StatementArguments(bounded.map { Int($0) })) {
                    guard let image = LightroomValues.int64(row[0] as DatabaseValue), let collection = LightroomValues.int64(row[1] as DatabaseValue),
                          collection >= 0, collection < Self.publishOffset, let rank = LightroomValues.int64(row[2] as DatabaseValue)
                    else { continue }
                    ranks[image, default: [:]][Self.publishOffset + collection] = rank
                }
            }
            return ranks
        }
    }

    // MARK: Stacks

    public func stackPage(after idLocal: Int64, limit: Int) throws -> [LightroomStackRecord] {
        guard schema.supports(.stacks) else { return [] }
        let bounded = max(1, min(limit, Self.maximumPage))
        let collapsed = schema.column("AgLibraryFolderStack", "collapsed")
        return try read("read Lightroom stacks") { db in
            let stacks = try Row.fetchAll(db, sql: """
                SELECT "id_local", \(collapsed) FROM "AgLibraryFolderStack" WHERE "id_local" > ? AND typeof("id_local") = 'integer'
                ORDER BY "id_local" LIMIT ?
                """, arguments: [idLocal, bounded])
            let ids = stacks.compactMap { LightroomValues.int64($0[0] as DatabaseValue) }
            guard !ids.isEmpty else { return [] }
            var members: [Int64: [String]] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT s."stack", \(Self.boundedText("i.\"id_global\"", Self.maximumGlobalIDBytes))
                FROM "AgLibraryFolderStackImage" s JOIN "Adobe_images" i ON i."id_local" = s."image"
                WHERE s."stack" IN (\(Self.placeholders(ids.count)))
                ORDER BY s."stack", CASE WHEN typeof(s."position") IN ('integer', 'real') THEN s."position" ELSE 1e308 END, s."image"
                LIMIT \(ids.count * 501)
                """, arguments: StatementArguments(ids.map { Int($0) })) {
                guard let stack = LightroomValues.int64(row[0] as DatabaseValue),
                      let global = LightroomValues.text(row[1] as DatabaseValue, limit: Self.maximumGlobalIDBytes), !global.isEmpty
                else { continue }
                if !(members[stack]?.contains(global) ?? false) { members[stack, default: []].append(global) }
            }
            return stacks.compactMap { row in
                guard let id = LightroomValues.int64(row[0] as DatabaseValue) else { return nil }
                let value = LightroomValues.int64(row[1] as DatabaseValue)
                return LightroomStackRecord(id: id, collapsed: value.map { $0 != 0 } ?? true, memberGlobalIDs: members[id] ?? [])
            }
        }
    }
}

extension LightroomPhotoImportRecord {
    func withHistory(_ steps: [LightroomHistoryStepRecord]) -> LightroomPhotoImportRecord {
        LightroomPhotoImportRecord(
            id: id, globalID: globalID, masterID: masterID, masterGlobalID: masterGlobalID, copyName: copyName, file: file, fileFormat: fileFormat,
            captureTime: captureTime,
            orientation: orientation, width: width, height: height, rating: rating, pick: pick, colorLabel: colorLabel, develop: develop,
            keywordIDs: keywordIDs, memberships: memberships, caption: caption, copyright: copyright, hasGPS: hasGPS, metadataPacket: metadataPacket,
            snapshots: snapshots, history: steps
        )
    }
}
