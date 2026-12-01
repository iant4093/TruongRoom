import Foundation
import GRDB
import PhotoDomain

/// Every table and column the Lightroom reader touches, by family (S23a; the Q12 version table,
/// measured on catalog versions 1400000 and 1504001). Tables are read **by name, column by
/// column**; nothing else in the source schema is touched: no star select, no view, no trigger.
///
/// A missing required column makes its family unsupported for that catalog (skipped and
/// reported, never guessed). A missing optional column reads as NULL. `family == nil` marks
/// tables that are only counted for the "not imported" list.
struct LightroomTableContract: Sendable {
    let family: LightroomSchemaFamily?
    let table: String
    let required: [String]
    let optional: [String]
}

enum LightroomColumnContract {
    static let tables: [LightroomTableContract] = [
        .init(family: .catalogIdentity, table: "Adobe_variablesTable", required: ["name", "value"], optional: []),
        .init(family: .foldersAndRoots, table: "AgLibraryRootFolder", required: ["id_local", "id_global", "absolutePath", "name"],
              optional: ["relativePathFromCatalog"]),
        .init(family: .foldersAndRoots, table: "AgLibraryFolder", required: ["id_local", "id_global", "pathFromRoot", "rootFolder"],
              optional: ["parentId"]),
        .init(family: .foldersAndRoots, table: "AgLibraryFile", required: ["id_local", "id_global", "baseName", "extension", "folder"],
              optional: ["originalFilename", "sidecarExtensions", "md5"]),
        .init(family: .images, table: "Adobe_images", required: ["id_local", "id_global", "rootFile", "captureTime", "orientation", "fileFormat"],
              optional: ["masterImage", "copyName", "fileWidth", "fileHeight", "touchTime"]),
        .init(family: .ratingsFlagsLabels, table: "Adobe_images", required: ["rating", "pick", "colorLabels"], optional: []),
        .init(family: .collections, table: "AgLibraryCollection", required: ["id_local", "creationId", "name", "parent"],
              optional: ["systemOnly"]),
        .init(family: .collections, table: "AgLibraryCollectionContent", required: ["collection", "content", "owningModule"], optional: []),
        .init(family: .collections, table: "AgLibraryCollectionImage", required: ["collection", "image"],
              optional: ["positionInCollection", "pick"]),
        .init(family: .keywords, table: "AgLibraryKeyword", required: ["id_local", "id_global", "name", "parent"],
              optional: ["keywordType", "includeOnExport", "includeParents", "includeSynonyms"]),
        .init(family: .keywords, table: "AgLibraryKeywordImage", required: ["image", "tag"], optional: []),
        .init(family: .keywords, table: "AgLibraryKeywordSynonym", required: ["keyword", "name"], optional: []),
        .init(family: .stacks, table: "AgLibraryFolderStack", required: ["id_local", "id_global"], optional: ["collapsed"]),
        .init(family: .stacks, table: "AgLibraryFolderStackImage", required: ["image", "stack", "position"], optional: ["collapsed"]),
        .init(family: .metadata, table: "Adobe_AdditionalMetadata", required: ["image", "xmp"], optional: []),
        .init(family: .metadata, table: "AgLibraryIPTC", required: ["image"], optional: ["caption", "copyright"]),
        .init(family: .metadata, table: "AgHarvestedExifMetadata", required: ["image"], optional: ["hasGPS", "gpsLatitude", "gpsLongitude"]),
        .init(family: .developSettings, table: "Adobe_imageDevelopSettings", required: ["image", "text"], optional: ["processVersion"]),
        .init(family: .historyAndSnapshots, table: "Adobe_libraryImageDevelopHistoryStep", required: ["image", "text"],
              optional: ["name", "dateCreated"]),
        .init(family: .historyAndSnapshots, table: "Adobe_libraryImageDevelopSnapshot", required: ["image", "text"],
              optional: ["name", "locked"]),
        // Counted only, for the "not imported" list.
        .init(family: nil, table: "AgLibraryCollectionStack", required: [], optional: []),
        .init(family: nil, table: "AgLibraryFace", required: [], optional: []),
        .init(family: nil, table: "AgLibraryPublishedCollection", required: [], optional: []),
        .init(family: nil, table: "AgLibraryDuplicateStack", required: [], optional: []),
        .init(family: nil, table: "AgVideoInfo", required: [], optional: []),
        .init(family: nil, table: "Adobe_libraryImageDevelop3DLUTColorTable", required: [], optional: []),
        .init(family: nil, table: "AgLibraryImageCullingScore", required: [], optional: []),
        .init(family: nil, table: "AgLibraryImageEmbeddings", required: [], optional: []),
        .init(family: nil, table: "AgPhotoProperty", required: [], optional: []),
        .init(family: nil, table: "AgLibraryCollectionCoverImage", required: [], optional: []),
        .init(family: nil, table: "AgLibraryFolderLabel", required: [], optional: []),
        // S23c: read for Smart Previews (fileUUID = AgLibraryFile.id_global; synthetic only so far).
        .init(family: nil, table: "AgDNGProxyInfo", required: [], optional: ["fileUUID", "status"]),
    ]
}

/// The contract tables and columns that exist in one staged catalog.
struct LightroomSchema: Sendable {
    /// Ordinary tables of the contract found in the catalog, with their column names.
    let columns: [String: Set<String>]
    let skippedFamilies: [LightroomSchemaFamily]

    func has(_ table: String) -> Bool { columns[table] != nil }

    func has(_ table: String, _ column: String) -> Bool { columns[table]?.contains(column) ?? false }

    func supports(_ family: LightroomSchemaFamily) -> Bool { !skippedFamilies.contains(family) }

    /// A quoted column reference, or `NULL` when the optional column is absent.
    func column(_ table: String, _ column: String, qualifier: String? = nil) -> String {
        guard has(table, column) else { return "NULL" }
        return (qualifier.map { "\($0)." } ?? "") + "\"\(column)\""
    }

    /// Reads which contract tables exist as ordinary tables and which of their columns exist.
    /// A view or a virtual table with a contract name counts as absent (it is never read).
    static func read(_ db: Database) throws -> LightroomSchema {
        var columns: [String: Set<String>] = [:]
        for name in Set(LightroomColumnContract.tables.map(\.table)) {
            let stored = try DatabaseValue.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?", arguments: [name])
            guard let definition = stored.flatMap({ LightroomValues.text($0, limit: 64) }) else { continue }
            let head = definition.uppercased().split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" || $0 == "\r" })
            guard head.count >= 2, head[0] == "CREATE", head[1] == "TABLE" else { continue }
            let names = try DatabaseValue.fetchAll(db, sql: "SELECT name FROM pragma_table_info(?) LIMIT 2000", arguments: [name])
            columns[name] = Set(names.compactMap { LightroomValues.text($0, limit: 256) })
        }
        var skipped: [LightroomSchemaFamily] = []
        for family in LightroomSchemaFamily.allCases {
            let complete = LightroomColumnContract.tables.filter { $0.family == family }.allSatisfy { contract in
                guard let present = columns[contract.table] else { return false }
                return contract.required.allSatisfy(present.contains)
            }
            if !complete { skipped.append(family) }
        }
        return LightroomSchema(columns: columns, skippedFamilies: skipped)
    }
}

/// Defensive conversions of values read from an untrusted catalog: a column of an unexpected
/// storage class reads as nil, never as a trap or a guess.
enum LightroomValues {
    /// TEXT only, cut to `limit` characters.
    static func text(_ value: DatabaseValue, limit: Int = 4096) -> String? {
        guard case .string(let string) = value.storage else { return nil }
        return string.count > limit ? String(string.prefix(limit)) : string
    }

    /// INTEGER, or a REAL with an integral value (Lightroom stores some identifiers as reals).
    static func int64(_ value: DatabaseValue) -> Int64? {
        switch value.storage {
        case .int64(let number): return number
        case .double(let number) where number == number.rounded(.towardZero) && abs(number) < 9.0e15: return Int64(number)
        default: return nil
        }
    }

    static func double(_ value: DatabaseValue) -> Double? {
        switch value.storage {
        case .int64(let number): return Double(number)
        case .double(let number) where number.isFinite: return number
        default: return nil
        }
    }

    static func blob(_ value: DatabaseValue) -> [UInt8]? {
        guard case .blob(let data) = value.storage else { return nil }
        return [UInt8](data)
    }
}
