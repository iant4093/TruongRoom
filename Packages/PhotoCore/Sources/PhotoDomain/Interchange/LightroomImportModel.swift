import Foundation

// Value types of the Lightroom catalog import commit (S23b; S23 brief sections 5–10; ADR-050,
// ADR-054.2, ADR-057, ADR-065). The preview's types are in LightroomCatalogModel.swift (S23a).
//
// The flow: the reader returns plain records (catalog structure once, then pages of ≤32 photos,
// then pages of stacks) from the staged private copy; PhotoApplication maps them (label mapping,
// adapter output, roots) into commit values; PhotoCatalog writes one transaction per window.
// Nothing here can describe a write to a Lightroom file.

public enum LightroomImportEntityKind: EntityKind { public static let kindName = "Lightroom import" }
/// One Lightroom import (`lightroom_imports`): one job, one source catalog, one set of options.
public typealias LightroomImportID = EntityID<LightroomImportEntityKind>

// MARK: Catalog identity and structure (read once, phase 0)

/// Which catalog the photos came from, for the idempotency key `(identity, id_global)` (C23-16).
public struct LightroomCatalogIdentity: Sendable, Hashable, Codable {
    public enum Source: String, Sendable, Hashable, Codable {
        /// `Adobe_variablesTable.Adobe_storeProviderID` (recalled name; unverified on real catalogs).
        case storeProvider
        /// No usable variable: the `id_global` of the photo with the lowest `id_local`, which is
        /// stable while that photo stays in the catalog (reported as a weaker identity).
        case firstImage
        /// A catalog without photos: there is nothing to key.
        case empty
    }

    /// At most 128 characters: `lr:<value>`.
    public let value: String
    public let source: Source

    public init(value: String, source: Source) {
        self.value = value
        self.source = source
    }
}

/// One `AgLibraryFolder` row.
public struct LightroomFolderRecord: Sendable, Hashable {
    public let id: Int64
    public let rootID: Int64
    /// `pathFromRoot`: empty for the root itself, otherwise ending in `/`.
    public let pathFromRoot: String

    public init(id: Int64, rootID: Int64, pathFromRoot: String) {
        self.id = id
        self.rootID = rootID
        self.pathFromRoot = pathFromRoot
    }
}

/// What a Lightroom collection becomes (ADR-050.1).
public enum LightroomCollectionRole: String, Sendable, Hashable, Codable {
    /// `com.adobe.ag.library.group`: a collection set.
    case set
    /// `com.adobe.ag.library.collection`, not system: an ordinary collection.
    case regular
    /// `com.adobe.ag.library.smart_collection`.
    case smart
    /// The system `com.adobe.ag.library.collection`: the Quick Collection (imported as an
    /// ordinary "Quick Collection (Lightroom)" when it has photos, otherwise skipped).
    case quick
    /// A Book, Slideshow, Print or Web collection, or a publish-service collection: an ordinary
    /// collection labeled with its origin; layouts are dropped.
    case otherModule
    /// Another system collection (unsaved slideshow, …): skipped and reported.
    case internalSystem
}

/// One collection, collection set or smart collection.
public struct LightroomCollectionRecord: Sendable, Hashable {
    /// `id_local` (publish-service collections: their own table's `id_local`, offset by
    /// ``LightroomCollectionRecord/publishOffset`` so the two tables never collide).
    public let id: Int64
    public let parentID: Int64?
    public let name: String
    public let role: LightroomCollectionRole
    /// The origin label of ``LightroomCollectionRole/otherModule`` ("Book", "Publish", …).
    public let origin: String?
    /// `creationId` as stored (at most 128 characters).
    public let creationID: String
    /// The smart rule's Lua text (bounded), or nil.
    public let smartRule: [UInt8]?
    /// The smart rule could not be read (wrong storage class, over the bound).
    public let smartRuleUnreadable: Bool
    public let memberCount: Int

    public static let publishOffset: Int64 = 1 << 40

    public init(
        id: Int64, parentID: Int64?, name: String, role: LightroomCollectionRole, origin: String?, creationID: String, smartRule: [UInt8]?,
        smartRuleUnreadable: Bool, memberCount: Int
    ) {
        self.id = id
        self.parentID = parentID
        self.name = name
        self.role = role
        self.origin = origin
        self.creationID = creationID
        self.smartRule = smartRule
        self.smartRuleUnreadable = smartRuleUnreadable
        self.memberCount = memberCount
    }
}

/// One `AgLibraryKeyword` row with its synonyms.
public struct LightroomKeywordRecord: Sendable, Hashable {
    public let id: Int64
    /// nil or the root tag: a top-level keyword.
    public let parentID: Int64?
    public let name: String
    public let isPerson: Bool
    public let includeOnExport: Bool
    public let exportParents: Bool
    public let exportSynonyms: Bool
    public let synonyms: [String]

    public init(
        id: Int64, parentID: Int64?, name: String, isPerson: Bool, includeOnExport: Bool, exportParents: Bool, exportSynonyms: Bool,
        synonyms: [String]
    ) {
        self.id = id
        self.parentID = parentID
        self.name = name
        self.isPerson = isPerson
        self.includeOnExport = includeOnExport
        self.exportParents = exportParents
        self.exportSynonyms = exportSynonyms
        self.synonyms = synonyms
    }
}

/// Everything the import needs before the photos: read once from the staged copy.
public struct LightroomCatalogStructure: Sendable, Hashable {
    public let identity: LightroomCatalogIdentity
    public let roots: [LightroomRootRecord]
    public let folders: [LightroomFolderRecord]
    public let collections: [LightroomCollectionRecord]
    public let keywords: [LightroomKeywordRecord]
    /// `Adobe_images` rows (masters and copies) and folder stacks, for progress.
    public let photoCount: Int
    public let masterCount: Int
    public let stackCount: Int

    public init(
        identity: LightroomCatalogIdentity, roots: [LightroomRootRecord], folders: [LightroomFolderRecord], collections: [LightroomCollectionRecord],
        keywords: [LightroomKeywordRecord], photoCount: Int, masterCount: Int, stackCount: Int
    ) {
        self.identity = identity
        self.roots = roots
        self.folders = folders
        self.collections = collections
        self.keywords = keywords
        self.photoCount = photoCount
        self.masterCount = masterCount
        self.stackCount = stackCount
    }
}

// MARK: Photo pages

/// A Lua or XMP text column as read: absent, unreadable (with the typed failure kind), or the
/// decoded bytes (length + zlib framing removed).
public enum LightroomTextColumn: Sendable, Hashable {
    case absent
    case unreadable(kind: String)
    case bytes([UInt8])

    public var bytes: [UInt8]? {
        if case .bytes(let value) = self { return value }
        return nil
    }
}

/// The original file of a master.
public struct LightroomPhotoFile: Sendable, Hashable {
    public let rootID: Int64
    public let folderID: Int64
    /// `pathFromRoot` + `baseName.extension`, `/`-separated.
    public let relativePath: String
    public let fileName: String
    /// `AgLibraryFile.md5` when present (a hint only).
    public let md5: String?

    public init(rootID: Int64, folderID: Int64, relativePath: String, fileName: String, md5: String?) {
        self.rootID = rootID
        self.folderID = folderID
        self.relativePath = relativePath
        self.fileName = fileName
        self.md5 = md5
    }
}

/// One `AgLibraryCollectionImage` row of a photo.
public struct LightroomMembershipRecord: Sendable, Hashable {
    public let collectionID: Int64
    public let position: Double?

    public init(collectionID: Int64, position: Double?) {
        self.collectionID = collectionID
        self.position = position
    }
}

/// One `Adobe_libraryImageDevelopSnapshot` row.
public struct LightroomSnapshotRecord: Sendable, Hashable {
    public let id: Int64
    public let name: String?
    public let locked: Bool
    public let settings: LightroomTextColumn

    public init(id: Int64, name: String?, locked: Bool, settings: LightroomTextColumn) {
        self.id = id
        self.name = name
        self.locked = locked
        self.settings = settings
    }
}

/// One `Adobe_images` row with everything the import commits for it.
public struct LightroomPhotoImportRecord: Sendable, Hashable {
    public let id: Int64
    /// `id_global` (at most 64 characters), or nil when missing or not text.
    public let globalID: String?
    public let masterID: Int64?
    /// The master's `id_global` (virtual copies only).
    public let masterGlobalID: String?
    public let copyName: String?
    /// The master's original; nil for a virtual copy and for a photo without a file record.
    public let file: LightroomPhotoFile?
    public let fileFormat: String?
    public let captureTime: String?
    public let orientation: String?
    public let width: Int?
    public let height: Int?
    public let rating: Double?
    public let pick: Double?
    public let colorLabel: String?
    public let develop: LightroomTextColumn
    public let keywordIDs: [Int64]
    public let memberships: [LightroomMembershipRecord]
    public let caption: String?
    public let copyright: String?
    public let hasGPS: Bool
    /// The decoded `Adobe_AdditionalMetadata.xmp` packet.
    public let metadataPacket: LightroomTextColumn
    public let snapshots: [LightroomSnapshotRecord]
    public let history: [LightroomHistoryStepRecord]

    public init(
        id: Int64, globalID: String?, masterID: Int64?, masterGlobalID: String?, copyName: String?, file: LightroomPhotoFile?, fileFormat: String?,
        captureTime: String?,
        orientation: String?, width: Int?, height: Int?, rating: Double?, pick: Double?, colorLabel: String?, develop: LightroomTextColumn,
        keywordIDs: [Int64], memberships: [LightroomMembershipRecord], caption: String?, copyright: String?, hasGPS: Bool,
        metadataPacket: LightroomTextColumn, snapshots: [LightroomSnapshotRecord], history: [LightroomHistoryStepRecord]
    ) {
        self.id = id
        self.globalID = globalID
        self.masterID = masterID
        self.masterGlobalID = masterGlobalID
        self.copyName = copyName
        self.file = file
        self.fileFormat = fileFormat
        self.captureTime = captureTime
        self.orientation = orientation
        self.width = width
        self.height = height
        self.rating = rating
        self.pick = pick
        self.colorLabel = colorLabel
        self.develop = develop
        self.keywordIDs = keywordIDs
        self.memberships = memberships
        self.caption = caption
        self.copyright = copyright
        self.hasGPS = hasGPS
        self.metadataPacket = metadataPacket
        self.snapshots = snapshots
        self.history = history
    }

    public var isVirtualCopy: Bool { masterID != nil }
}

/// Which `Adobe_images` rows a page holds (S23 brief section 4: masters first, then copies, so a
/// copy's master always exists).
public enum LightroomPhotoPass: String, Sendable, Hashable, Codable {
    case masters
    case copies
}

/// One folder stack (`AgLibraryFolderStack` + its members by position).
public struct LightroomStackRecord: Sendable, Hashable {
    public let id: Int64
    public let collapsed: Bool
    /// The members' `id_global`s in stored position order (top first; unverified). Members
    /// without a usable `id_global` are left out by the reader.
    public let memberGlobalIDs: [String]

    public init(id: Int64, collapsed: Bool, memberGlobalIDs: [String]) {
        self.id = id
        self.collapsed = collapsed
        self.memberGlobalIDs = memberGlobalIDs
    }
}

// MARK: Field mappings (pure, unit-tested)

/// Bounds of the Lightroom import (S23 brief section 4; C23-6; document 26: ≤32 descriptors).
public enum LightroomImportLimits {
    public static let windowSize = 32
}

/// Lightroom's stored values → TruongRoom values. Every mapping is structural; the unverified
/// ones say so (ADR-049.5).
public enum LightroomFieldMapping {
    /// The default English label names (observed: the catalog stores the label's **name**).
    public static let defaultLabels: [String: ColorLabel] = ["Red": .red, "Yellow": .yellow, "Green": .green, "Blue": .blue, "Purple": .purple]

    /// `Adobe_images.pick` REAL: −1, 0, 1 (−1 unverified on real catalogs); NULL → unflagged.
    public static func pick(_ value: Double?) -> Pick? {
        guard let value else { return .unflagged }
        switch value {
        case -1: return .rejected
        case 0: return .unflagged
        case 1: return .picked
        default: return nil
        }
    }

    /// `Adobe_images.rating` REAL or NULL: NULL → 0; a non-integral or out-of-range value → nil
    /// (reported, stored as 0).
    public static func rating(_ value: Double?) -> Rating? {
        guard let value else { return Rating.none }
        guard value == value.rounded(), let rating = try? Rating(Int(value)) else { return nil }
        return rating
    }

    /// A label name: the default set by name, otherwise the import options' mapping (custom
    /// texts the user mapped in the preview), otherwise none + reported.
    public static func label(_ text: String?, mapping: [String: ColorLabel]) -> (label: ColorLabel, unmapped: String?) {
        guard let text, !text.isEmpty else { return (.none, nil) }
        if let label = defaultLabels[text] { return (label, nil) }
        if let label = mapping[text] { return (label, nil) }
        return (.none, text)
    }

    /// Lightroom's orientation corner pair → EXIF orientation 1…8. AB → 1 and DA → 8 are
    /// observed (Q12); the other six are derived from the corner notation and unverified.
    public static func orientation(_ text: String?) -> (value: Int, verified: Bool)? {
        switch text {
        case "AB": return (1, true)
        case "DA": return (8, true)
        case "BC": return (6, false)
        case "CD": return (3, false)
        case "BA": return (2, false)
        case "DC": return (4, false)
        case "AD": return (5, false)
        case "CB": return (7, false)
        default: return nil
        }
    }

    /// `Adobe_images.fileFormat` → the type identifier recorded for an **offline** original (the
    /// file's own type is read when it is online) and its media kind. nil: not a photo this app
    /// imports (video, PSD …), which is skipped and reported.
    public static func fileType(_ format: String?) -> (typeIdentifier: String, kind: SourceMediaKind)? {
        switch format?.uppercased() {
        case "RAW", nil: return ("public.camera-raw-image", .raw)
        case "DNG": return ("com.adobe.raw-image", .raw)
        case "JPG", "JPEG": return ("public.jpeg", .rendered)
        case "TIFF", "TIF": return ("public.tiff", .rendered)
        case "PNG": return ("public.png", .rendered)
        case "HEIC", "HEIF": return ("public.heic", .rendered)
        default: return nil
        }
    }
}

/// Floating-local milliseconds from Lightroom's `captureTime` text (`2026-01-02T03:04:05.67`,
/// optionally with an offset that is ignored, S03 C-9). Mirrors PhotoParsers' `LightroomDates`
/// (Domain cannot import PhotoParsers); both are tested against the same cases.
public enum LightroomCaptureTime {
    public static func milliseconds(_ text: String?) -> Int64? {
        guard let text else { return nil }
        let bytes = Array(text.utf8)
        guard bytes.count >= 10, bytes.count <= 64, bytes[4] == 0x2D, bytes[7] == 0x2D else { return nil }
        func number(_ range: Range<Int>) -> Int? {
            guard range.upperBound <= bytes.count else { return nil }
            var value = 0
            for index in range {
                guard bytes[index] >= 0x30, bytes[index] <= 0x39 else { return nil }
                value = value * 10 + Int(bytes[index] - 0x30)
            }
            return value
        }
        guard let year = number(0..<4), let month = number(5..<7), let day = number(8..<10), (1...9999).contains(year), (1...12).contains(month) else {
            return nil
        }
        let leap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
        let lengths = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard day >= 1, day <= lengths[month - 1] else { return nil }
        let y = Int64(month <= 2 ? year - 1 : year)
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let m = Int64(month)
        let doy = (153 * (m > 2 ? m - 3 : m + 9) + 2) / 5 + Int64(day) - 1
        let days = era * 146_097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719_468
        var milliseconds = days * 86_400_000
        guard bytes.count > 10 else { return milliseconds }
        guard bytes[10] == 0x54 || bytes[10] == 0x20, let hour = number(11..<13), hour <= 23, bytes.count >= 16, bytes[13] == 0x3A,
              let minute = number(14..<16), minute <= 59
        else { return nil }
        milliseconds += Int64(hour) * 3_600_000 + Int64(minute) * 60_000
        var index = 16
        if index < bytes.count, bytes[index] == 0x3A {
            guard let second = number(17..<19), second <= 60 else { return nil }
            milliseconds += Int64(min(second, 59)) * 1000
            index = 19
            if index < bytes.count, bytes[index] == 0x2E {
                index += 1
                var scale: Int64 = 100
                var read = 0
                while index < bytes.count, bytes[index] >= 0x30, bytes[index] <= 0x39 {
                    if read < 3 { milliseconds += Int64(bytes[index] - 0x30) * scale; scale /= 10 }
                    read += 1
                    index += 1
                }
                guard read >= 1, read <= 9 else { return nil }
            }
        }
        let rest = bytes[index...]
        if !rest.isEmpty {
            let offset = (rest.first == 0x2B || rest.first == 0x2D) && (rest.count == 5 || rest.count == 6)
                && rest.dropFirst().allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x3A }
            guard rest.elementsEqual([0x5A]) || offset else { return nil }
        }
        return milliseconds
    }
}

// MARK: Options (frozen in the job intent)

/// The user's choice for one Lightroom root, frozen at Start. Paths are not part of it: the other
/// machine's path is stored only in `lightroom_roots` (C23-7), and a located folder travels as a
/// bookmark in ``LightroomRootBinding``.
public struct LightroomRootPlan: Sendable, Hashable, Codable {
    public let lrRootID: Int64
    public let decision: LightroomRootDecision

    public init(lrRootID: Int64, decision: LightroomRootDecision) {
        self.lrRootID = lrRootID
        self.decision = decision
    }

    /// The sorted-key JSON of a root plan in `lrRootID` order (`[{"decision":…,"lrRootID":…},…]`): the bytes the
    /// intent's ``LightroomRootPlanSeal`` hashes, and what the verifier rebuilds from `lightroom_roots` (one row per
    /// Lightroom root with its decision).
    public static func canonicalBytes(_ plans: [LightroomRootPlan]) throws(PhotoError) -> Data {
        try CanonicalJSON.encode(plans.sorted { $0.lrRootID < $1.lrRootID })
    }
}

/// Follow-up round 2 (item 3): a catalog's per-root decisions scale with its roots (the reader allows 10,000), so they
/// are stored in rows (`lightroom_roots`, one per Lightroom root with its decision), never in the bounded options or
/// intent (64 KiB; about 1,350 roots of `{"decision":…,"lrRootID":…}` used to fill it). The intent freezes them by
/// this seal: how many roots and the SHA-256 of ``LightroomRootPlan/canonicalBytes(_:)``.
public struct LightroomRootPlanSeal: Sendable, Hashable, Codable {
    public let count: Int
    public let sha256: SHA256Digest

    public init(count: Int, sha256: SHA256Digest) {
        self.count = count
        self.sha256 = sha256
    }
}

/// One custom label text mapped to a slot in the preview (ADR-050.1).
public struct LightroomLabelMapping: Sendable, Hashable, Codable {
    public let text: String
    public let label: ColorLabel

    public init(text: String, label: ColorLabel) {
        self.text = text
        self.label = label
    }
}

/// How much of the Lightroom history is kept (ADR-050.5). By default only step names and dates;
/// S23c's optional *Keep full Lightroom history* also keeps each readable step's settings text
/// (length + zlib framed in transit; stored as `historyStepSettings` rows of `retained_interchange`). Either way the steps stay read-only and
/// are never undo targets (C23-3).
public enum LightroomHistoryMode: String, Sendable, Hashable, Codable {
    case namesAndDates
    case full
}

public struct LightroomImportOptions: Sendable, Hashable, Codable {
    public var roots: [LightroomRootPlan]
    public var labelMapping: [LightroomLabelMapping]
    public var historyMode: LightroomHistoryMode
    /// S23c (ADR-054.2, U23-3/U23-4): for photos whose original is offline, keep Lightroom's own
    /// preview as the grid thumbnail (marked "Lightroom preview") and the photo's Smart Preview, if
    /// one decodes, as a labelled proxy. Recorded options of an S23b import lack the key and read as
    /// false (that import kept neither); a new import defaults to true.
    public var keepLightroomMedia: Bool

    public init(
        roots: [LightroomRootPlan], labelMapping: [LightroomLabelMapping], historyMode: LightroomHistoryMode = .namesAndDates,
        keepLightroomMedia: Bool = true
    ) {
        self.roots = roots.sorted { $0.lrRootID < $1.lrRootID }
        self.labelMapping = labelMapping.sorted { $0.text < $1.text }
        self.historyMode = historyMode
        self.keepLightroomMedia = keepLightroomMedia
    }

    enum CodingKeys: String, CodingKey {
        case roots, labelMapping, historyMode, keepLightroomMedia
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Follow-up round 2 (item 3): the stored options no longer carry the root plan (rows hold it); an older
        // encoding's list is still read.
        roots = try container.decodeIfPresent([LightroomRootPlan].self, forKey: .roots) ?? []
        labelMapping = try container.decode([LightroomLabelMapping].self, forKey: .labelMapping)
        historyMode = try container.decode(LightroomHistoryMode.self, forKey: .historyMode)
        keepLightroomMedia = try container.decodeIfPresent(Bool.self, forKey: .keepLightroomMedia) ?? false
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        // Follow-up round 2 (item 3): `roots` is not encoded. The per-root decisions are `lightroom_roots` rows and the
        // intent's ``LightroomRootPlanSeal``; encoded here they made the options and the job intent grow past their
        // 64 KiB bound for a catalog of about 1,350 roots.
        try container.encode(labelMapping, forKey: .labelMapping)
        try container.encode(historyMode, forKey: .historyMode)
        try container.encode(keepLightroomMedia, forKey: .keepLightroomMedia)
    }

    public var labels: [String: ColorLabel] {
        Dictionary(labelMapping.map { ($0.text, $0.label) }, uniquingKeysWith: { first, _ in first })
    }

    public func decision(forRoot id: Int64) -> LightroomRootDecision {
        roots.first { $0.lrRootID == id }?.decision ?? .importOffline
    }

    /// Every root's decision by `lrRootID` (one lookup each; a root without a plan imports offline).
    public var decisions: [Int64: LightroomRootDecision] {
        Dictionary(roots.map { ($0.lrRootID, $0.decision) }, uniquingKeysWith: { first, _ in first })
    }
}

/// The intent of `lightroom.import.start` (also the job's intent; sorted-key JSON). No path.
public struct LightroomImportIntent: Sendable, Hashable, Codable {
    public let importID: LightroomImportID
    public let catalogFileName: String
    public let identity: LightroomCatalogIdentity
    public let databaseVersion: String
    public let cameraRawVersion: String?
    public let sourceSHA256: SHA256Digest
    public let openMode: LightroomStagedOpenMode
    /// The options without the root plan (encoded without it; follow-up round 2, item 3).
    public let options: LightroomImportOptions
    /// The root plan's seal (follow-up round 2, item 3); nil in an intent made before it (its options listed the roots).
    public let rootPlan: LightroomRootPlanSeal?

    public init(
        importID: LightroomImportID, catalogFileName: String, identity: LightroomCatalogIdentity, databaseVersion: String, cameraRawVersion: String?,
        sourceSHA256: SHA256Digest, openMode: LightroomStagedOpenMode, options: LightroomImportOptions, rootPlan: LightroomRootPlanSeal? = nil
    ) {
        self.rootPlan = rootPlan
        self.importID = importID
        self.catalogFileName = catalogFileName
        self.identity = identity
        self.databaseVersion = databaseVersion
        self.cameraRawVersion = cameraRawVersion
        self.sourceSHA256 = sourceSHA256
        self.openMode = openMode
        self.options = options
    }
}

// MARK: Per-photo report (S23 brief section 9)

/// The outcome of one imported photo (variant).
public enum LightroomPhotoOutcome: String, Sendable, Hashable, Codable, CaseIterable {
    case fully
    case fullyWithSubstitutions
    case partial
    /// The develop text failed the bounded parser, or holds an invalid value: organization is
    /// imported, the baseline is neutral.
    case editsBlocked
    /// PV2003/PV2010 (ADR-054.1): develop settings unsupported; organization and metadata import.
    case organizationOnly

    public var displayName: String {
        switch self {
        case .fully: "Fully supported"
        case .fullyWithSubstitutions: "Fully supported (with substitutions)"
        case .partial: "Partial"
        case .editsBlocked: "Edits blocked (parse error)"
        case .organizationOnly: "Organization only"
        }
    }
}

/// The per-photo report entry (`lightroom_import_map.detail`, sorted-key JSON). Lists hold fixed
/// field names and phrases only, never values or paths; each list holds at most 64 entries.
public struct LightroomPhotoReport: Sendable, Hashable, Codable {
    public static let maximumEntries = 64

    public var outcome: LightroomPhotoOutcome
    public var applied: [String]
    public var substituted: [String]
    public var deferred: [String]
    public var unsupported: [String]
    public var defaultAssumed: [String]
    public var unverifiedMapping: [String]
    /// Mask kind → count (`radial`, `linear`, `brush`, `range`, `ai.subject` …).
    public var masksPending: [String: Int]
    public var offline: Bool
    /// The file name of the asset this photo was added to as a variant (ADR-050.3), if any.
    public var variantOf: String?
    /// Fixed phrases: process-version warnings, label text unmapped, rating out of range, …
    public var notes: [String]

    public init(
        outcome: LightroomPhotoOutcome, applied: [String] = [], substituted: [String] = [], deferred: [String] = [], unsupported: [String] = [],
        defaultAssumed: [String] = [], unverifiedMapping: [String] = [], masksPending: [String: Int] = [:], offline: Bool = false,
        variantOf: String? = nil, notes: [String] = []
    ) {
        self.outcome = outcome
        self.applied = Self.bounded(applied)
        self.substituted = Self.bounded(substituted)
        self.deferred = Self.bounded(deferred)
        self.unsupported = Self.bounded(unsupported)
        self.defaultAssumed = Self.bounded(defaultAssumed)
        self.unverifiedMapping = Self.bounded(unverifiedMapping)
        self.masksPending = masksPending
        self.offline = offline
        self.variantOf = variantOf
        self.notes = Self.bounded(notes)
    }

    /// At most ``maximumEntries`` distinct entries of at most ``maximumEntryScalars`` Unicode scalars each (follow-up
    /// round 2: scalars, as SQLite and the stored JSON count them, not `Character`s, of which one can hold any number of
    /// scalars). An entry that reads like a storage count line ("+N more", ``storageBounded()``) gets a leading
    /// apostrophe, so a count line is never Lightroom's text.
    public static func bounded(_ list: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for item in list {
            var entry = LightroomStoredText.prefix(item, maximumScalars: maximumEntryScalars)
            if isMoreLine(entry) { entry = LightroomStoredText.prefix("'" + entry, maximumScalars: maximumEntryScalars) }
            guard seen.insert(entry).inserted else { continue }
            result.append(entry)
            if result.count == maximumEntries { break }
        }
        return result
    }

    public static let maximumEntryScalars = 128

    // MARK: The stored form (follow-up round 2, item 2)

    /// The most bytes `lightroom_import_map.detail` holds (its CHECK allows 65,536; the margin is never needed by the
    /// rule below, it only keeps the bound well clear of the CHECK).
    public static let maximumStoredBytes = 61_440

    /// The lists in the order the stored form keeps their entries: what a later relink reads first (`deferred`), then
    /// what was not applied, then what was, then the notes.
    public static var storageOrder: [WritableKeyPath<LightroomPhotoReport, [String]>] {
        [\.deferred, \.unsupported, \.substituted, \.applied, \.defaultAssumed, \.unverifiedMapping, \.notes]
    }
    /// The JSON keys of ``storageOrder`` (the verifier and the oracle read the same order).
    public static let storageOrderKeys = ["deferred", "unsupported", "substituted", "applied", "defaultAssumed", "unverifiedMapping", "notes"]

    /// The count line that stands for `count` left-out entries of one list: "+N more". It is a count, never a field
    /// name or a phrase.
    public static func moreLine(_ count: Int) -> String { "+\(count) more" }

    /// "+N more" with N a positive decimal without leading zeros.
    public static func isMoreLine(_ text: String) -> Bool {
        guard text.hasPrefix("+"), text.hasSuffix(" more") else { return false }
        let digits = text.dropFirst().dropLast(5)
        guard let first = digits.first, first != "0", digits.count <= 9 else { return false }
        return digits.allSatisfy { $0 >= "0" && $0 <= "9" }
    }

    /// The report as `lightroom_import_map.detail` stores it, decided before the window's transaction and the same for
    /// the same report (follow-up round 2, item 2): its sorted-key JSON when that is at most ``maximumStoredBytes``.
    /// Otherwise whole entries are kept in one sequence (the lists in ``storageOrder``, each list's entries in their
    /// order) while the JSON stays within the bound; at the first entry that does not fit, it and every later entry
    /// of the sequence are left out, and each list that lost entries ends with one count line ``moreLine(_:)``. So at
    /// most one list keeps entries and has a count line, and every list after it holds only a count line or nothing.
    /// `masksPending` (a fixed set of mask kinds), `offline` and `outcome` are never cut; `variantOf` is at most
    /// 1,024 scalars.
    public func storageBounded() throws(PhotoError) -> (report: LightroomPhotoReport, json: Data) {
        var stored = self
        stored.variantOf = variantOf.map { LightroomStoredText.prefix($0, maximumScalars: 1024) }
        // Every list as ``bounded(_:)`` makes it, whatever path set it (idempotent for a list it already made).
        for path in Self.storageOrder { stored[keyPath: path] = Self.bounded(stored[keyPath: path]) }
        let full = try CanonicalJSON.encode(stored)
        if full.count <= Self.maximumStoredBytes { return (stored, full) }
        var skeleton = stored
        for path in Self.storageOrder { skeleton[keyPath: path] = [] }
        // Room for one count line per list (",\"+64 more\"" is 11 bytes).
        var remaining = Self.maximumStoredBytes - (try CanonicalJSON.encode(skeleton)).count - Self.storageOrder.count * 16
        var cut = false
        for path in Self.storageOrder {
            let list = stored[keyPath: path]
            var kept: [String] = []
            for entry in list {
                if cut { break }
                // An entry's bytes in a JSON array: its encoding (context-free) and the comma before it.
                let size = (try CanonicalJSON.encode([entry])).count - 2 + (kept.isEmpty ? 0 : 1)
                if size <= remaining {
                    kept.append(entry)
                    remaining -= size
                } else {
                    cut = true
                }
            }
            if kept.count < list.count { kept.append(Self.moreLine(list.count - kept.count)) }
            stored[keyPath: path] = kept
        }
        let json = try CanonicalJSON.encode(stored)
        if json.count <= Self.maximumStoredBytes { return (stored, json) }
        // Unreachable by the arithmetic above; still never a CHECK failure: every list is its count line alone.
        for path in Self.storageOrder {
            let count = Self.bounded(self[keyPath: path]).count
            stored[keyPath: path] = count == 0 ? [] : [Self.moreLine(count)]
        }
        return (stored, try CanonicalJSON.encode(stored))
    }

    public mutating func note(_ text: String) {
        notes = Self.bounded(notes + [text])
    }

    public var masksPendingTotal: Int { masksPending.values.reduce(0, +) }

    /// Batch B1-I: the `deferred` entries of settings that wait for the photo's original (they need its
    /// file: the decoder for Luminance noise reduction, the decoder's lens state for a profile match).
    /// With the retained settings text they are the record a later relink step reads (S23d).
    public static let lensProfileWaitingEntry = "LensProfile (decided when the original is online)"
    public static let luminanceFieldName = "LuminanceSmoothing"
    /// ADR-115 area review G-J SF-1 (ADR-101): the built-in lens correction of an offline RAW (or of a copy of one) is
    /// resolved from the file's own facts, so it waits for the original too.
    public static let builtInLensWaitingEntry = "BuiltInLensCorrection (decided when the original is online)"

    /// True when this photo has settings waiting for its original.
    public var waitsForOriginal: Bool {
        deferred.contains(Self.lensProfileWaitingEntry) || deferred.contains(Self.builtInLensWaitingEntry)
            || (offline && deferred.contains { $0.hasPrefix(Self.luminanceFieldName) })
    }
}

/// Texts written inside a Lightroom import transaction, bounded before it (follow-up round 2, item 2). SQLite's
/// `length()` of a TEXT counts Unicode scalars (code points) up to the first U+0000, so a `prefix(n)` of Swift
/// `Character`s (grapheme clusters, each any number of scalars) can still exceed a `CHECK(length(x) <= n)`, and a
/// text that starts with U+0000 has length 0. Every bound here counts scalars and drops U+0000.
public enum LightroomStoredText {
    /// The text without U+0000, cut to at most `maximumScalars` scalars at a character boundary (a first character
    /// that alone is longer is cut inside). The same text always gives the same result.
    public static func prefix(_ text: String, maximumScalars: Int) -> String {
        var clean = text
        if text.unicodeScalars.contains("\u{0}") {
            clean = String(String.UnicodeScalarView(text.unicodeScalars.filter { $0 != "\u{0}" }))
        }
        guard maximumScalars > 0 else { return "" }
        guard clean.unicodeScalars.count > maximumScalars else { return clean }
        var result = ""
        var count = 0
        for character in clean {
            let scalars = character.unicodeScalars.count
            if count + scalars > maximumScalars { break }
            result.append(character)
            count += scalars
        }
        if result.isEmpty {
            return String(String.UnicodeScalarView(clean.unicodeScalars.prefix(maximumScalars)))
        }
        return result
    }

    /// Unicode scalars, as SQLite's `length()` counts a TEXT without U+0000.
    public static func length(_ text: String) -> Int { text.unicodeScalars.count }

    /// The text fits a column of `1 … maximumScalars` scalars exactly, uncut.
    public static func fits(_ text: String, maximumScalars: Int) -> Bool {
        let count = length(text)
        return count >= 1 && count <= maximumScalars && !text.unicodeScalars.contains("\u{0}")
    }
}

/// Where a Lightroom original's path is stored (`offline_originals.relative_path` ≤ 4,096 and `file_name` ≤ 1,024
/// Unicode scalars, as SQLite counts them). Follow-up round 2, item 4: a longer path is never cut: such a master is not
/// imported (skipped with ``LightroomSkipReason/pathTooLong``; its virtual copies are then `masterNotImported`).
public enum LightroomOriginalPath {
    public static let maximumRelativePathScalars = 4096
    public static let maximumFileNameScalars = 1024

    /// The path and file name are stored exactly as Lightroom recorded them.
    public static func isStorable(_ file: LightroomPhotoFile) -> Bool {
        LightroomStoredText.fits(file.relativePath, maximumScalars: maximumRelativePathScalars)
            && LightroomStoredText.fits(file.fileName, maximumScalars: maximumFileNameScalars)
    }
}

/// What the adapter (S22's classifier in state-document mode) made of one develop text.
public struct LightroomDevelopAdaptation: Sendable, Hashable {
    /// The supported settings as native values: every operator this build renders (INT-3's rows;
    /// batch B1-I), as a preset's or a sidecar's.
    public let delta: PresetRecipeDelta
    /// The photo's outcome and report lists (masks, substitutions, deferred, unsupported …).
    public let report: LightroomPhotoReport
    /// The classifier, field table and capability set that decided (for the report header).
    public let identity: String
    /// ADR-101.6: Lightroom's `LensProfileName` (report only, and the embedded-lens policy's "Camera
    /// Settings" input); nil when absent.
    public var lightroomLensProfileName: String?

    public init(delta: PresetRecipeDelta, report: LightroomPhotoReport, identity: String) {
        self.delta = delta
        self.report = report
        self.identity = identity
    }
}

/// A converted smart rule: the canonical rule bytes to store, and whether they are exact.
public struct LightroomSmartRuleAdaptation: Sendable, Hashable {
    public enum Status: String, Sendable, Hashable, Codable {
        /// The rule is Lightroom's, expressed exactly.
        case converted
        /// A criterion has no exact counterpart: the stored rule matches nothing (never broadened).
        case unsupported
        /// The Lua text failed the bounded parser: the stored rule matches nothing.
        case unreadable
    }

    public let status: Status
    /// Canonical format-1 rule bytes (the strict codec validates them again before storing).
    public let ruleBytes: Data
    public let unsupportedItems: [String]

    public init(status: Status, ruleBytes: Data, unsupportedItems: [String]) {
        self.status = status
        self.ruleBytes = ruleBytes
        self.unsupportedItems = unsupportedItems
    }
}

/// The descriptive values of an `Adobe_AdditionalMetadata` XMP packet (title, creator, location;
/// the caption and copyright come from `AgLibraryIPTC` and win).
public struct LightroomMetadataPacketFields: Sendable, Hashable {
    public let fields: [DescriptiveField: String]
    /// GPS coordinates are present (kept in the retained packet only; not imported as fields).
    public let hasGPS: Bool
    /// Other IPTC / XMP properties that are kept in the retained packet but not imported.
    public let otherProperties: Int
    public let unreadable: Bool

    public init(fields: [DescriptiveField: String], hasGPS: Bool, otherProperties: Int, unreadable: Bool) {
        self.fields = fields
        self.hasGPS = hasGPS
        self.otherProperties = otherProperties
        self.unreadable = unreadable
    }

    public static let none = LightroomMetadataPacketFields(fields: [:], hasGPS: false, otherProperties: 0, unreadable: false)
}

// MARK: Commit values (application → catalog)

/// Bytes kept with an imported variant or snapshot so later builds can rebuild masks without the
/// source catalog (C23-11): length + zlib framed in transit; stored inline in `retained_interchange` (the one retained-interchange store, ADR-075 item 1).
public struct LightroomRetainedBytes: Sendable, Hashable {
    public enum Role: String, Sendable, Hashable, Codable, CaseIterable {
        case developSettings
        case metadataPacket
        case snapshotSettings
    }

    /// The variant (develop, metadata) or snapshot (snapshot settings) the bytes belong to.
    public let ownerID: UUID
    public let role: Role
    public let framed: Data
    public let decodedSHA256: SHA256Digest
    public let decodedLength: Int

    public init(ownerID: UUID, role: Role, framed: Data, decodedSHA256: SHA256Digest, decodedLength: Int) {
        self.ownerID = ownerID
        self.role = role
        self.framed = framed
        self.decodedSHA256 = decodedSHA256
        self.decodedLength = decodedLength
    }
}

/// One `lightroom_history` row (read-only; ADR-050.5).
public struct LightroomHistoryRow: Sendable, Hashable, Codable {
    public let position: Int
    public let name: String
    /// The step date as Lightroom stored it (seconds since 2001-01-01, as text), when known.
    public let stepDate: String?
    public let settingsSHA256: SHA256Digest?

    public init(position: Int, name: String, stepDate: String?, settingsSHA256: SHA256Digest?) {
        self.position = position
        self.name = name
        self.stepDate = stepDate
        self.settingsSHA256 = settingsSHA256
    }
}

/// A snapshot to create on an imported variant: its own immutable revision and `snapshots` row.
public struct LightroomSnapshotCommit: Sendable, Hashable {
    public let commandID: CommandID
    public let snapshotID: SnapshotID
    public let revisionID: RevisionID
    public let name: String
    public let recipe: Data
    public let recipeHash: SHA256Digest
    public let lrSnapshotID: Int64
    /// ADR-144 F1: the decoder the snapshot's recipe is pinned to (nil: unpinned), recorded in its command's intent.
    public var pin: ImportBaselinePin?
    /// ADR-144 F1: the snapshot holds settings on a camera RAW whose decoder could not be resolved now.
    public var pinUnresolved = false

    public init(commandID: CommandID, snapshotID: SnapshotID, revisionID: RevisionID, name: String, recipe: Data, recipeHash: SHA256Digest, lrSnapshotID: Int64) {
        self.commandID = commandID
        self.snapshotID = snapshotID
        self.revisionID = revisionID
        self.name = name
        self.recipe = recipe
        self.recipeHash = recipeHash
        self.lrSnapshotID = lrSnapshotID
    }
}

/// A master's original as the commit records it.
public enum LightroomOriginalCommit: Sendable, Hashable {
    /// Not on this Mac (or the root is imported offline): `offline_originals` row, no location.
    case offline(lrRootID: Int64, relativePath: String, fileName: String, md5: String?)
    /// Found under a mapped root: hashed now and recorded as a primary location (add-in-place).
    case online(LightroomOnlineOriginal)
}

/// The facts of an online original read through one read-only open (S03's path).
public struct LightroomOnlineOriginal: Sendable, Hashable {
    public let rootID: SourceRootID
    public let relativePath: String
    public let byteLength: Int64
    public let modificationNanoseconds: Int64?
    public let volumeUUID: String?
    public let locationKey: SHA256Digest
    public let sourceHash: SHA256Digest

    public init(
        rootID: SourceRootID, relativePath: String, byteLength: Int64, modificationNanoseconds: Int64?, volumeUUID: String?,
        locationKey: SHA256Digest, sourceHash: SHA256Digest
    ) {
        self.rootID = rootID
        self.relativePath = relativePath
        self.byteLength = byteLength
        self.modificationNanoseconds = modificationNanoseconds
        self.volumeUUID = volumeUUID
        self.locationKey = locationKey
        self.sourceHash = sourceHash
    }
}

/// Where the imported variant lives.
public enum LightroomVariantPlacement: Sendable, Hashable {
    /// A new asset (a master).
    case newAsset(assetID: AssetID, original: LightroomOriginalCommit, width: Int, height: Int, orientation: Int, captureTime: Int64?, metadataJSON: Data)
    /// A master whose online original is the same file as (location key), or byte-identical to
    /// (source hash), an asset already in the catalog or earlier in the window: a new variant of
    /// that asset (ADR-050.3), recorded as a copy of the asset's first variant. Nothing is
    /// overwritten. The transaction makes `preferredLabel` unique among the asset's variants.
    case existingAsset(assetID: AssetID, preferredLabel: String, fileName: String)
    /// A Lightroom virtual copy of an imported master (by the master's `id_global`). The
    /// transaction makes `preferredLabel` unique ("Copy N" when Lightroom's name is empty).
    case virtualCopy(masterGlobalID: String, preferredLabel: String)
}

/// ADR-129 item 6 (S23 virtual-copy frame): the declared size and orientation an asset was placed with (its `assets` row:
/// a Lightroom master's are its ``LightroomVariantPlacement/newAsset(assetID:original:width:height:orientation:captureTime:metadataJSON:)``
/// values). A virtual copy, or a variant of an asset already in the catalog, takes Lightroom's crop and Transform numbers
/// through this frame, the one its master was placed with: they share the file, so Lightroom keeps their numbers in the same
/// unrotated sensor frame (crs-map/7 H5).
public struct LightroomAssetFrame: Sendable, Hashable {
    public let width: Int
    public let height: Int
    /// EXIF orientation 1…8.
    public let orientation: Int

    public init(width: Int, height: Int, orientation: Int) {
        self.width = width
        self.height = height
        self.orientation = orientation
    }

    /// The frame a new asset's placement writes to its `assets` row; nil for any other placement.
    public init?(newAsset placement: LightroomVariantPlacement) {
        guard case .newAsset(_, _, let width, let height, let orientation, _, _) = placement else { return nil }
        self.init(width: width, height: height, orientation: orientation)
    }
}

/// One imported Lightroom photo: command, variant, baseline revision, metadata and organization.
public struct LightroomPhotoCommit: Sendable, Hashable {
    public let commandID: CommandID
    public let lrIDLocal: Int64
    public let lrGlobalID: String
    public let placement: LightroomVariantPlacement
    public let variantID: VariantID
    public let revisionID: RevisionID
    public let historyEventID: HistoryEventID
    public let recipe: Data
    public let recipeHash: SHA256Digest
    public let pick: Pick
    public let rating: Rating
    public let colorLabel: ColorLabel
    public let fields: [DescriptiveField: String]
    public let lrKeywordIDs: [Int64]
    /// (Lightroom collection id, rank within the collection).
    public let memberships: [LightroomMembershipCommit]
    public let history: [LightroomHistoryRow]
    public let snapshots: [LightroomSnapshotCommit]
    public let retained: [LightroomRetainedBytes]
    public let outcome: LightroomPhotoOutcome
    /// Sorted-key JSON of the ``LightroomPhotoReport``.
    public let reportJSON: Data
    /// S23c: with *Keep full Lightroom history*, each readable step's settings text, by position
    /// (its decoded SHA-256 equals the step's `settingsSHA256`). Empty by default.
    public let historySettings: [LightroomHistorySettingsCommit]
    /// S23c (ADR-054.2): for an offline original, the promoted artifacts of its Lightroom preview
    /// (owned by this variant) and, for a master, its Smart Preview (owned by its new asset).
    public let media: [LightroomMediaCommit]
    /// ADR-144 F1 (D4-2): the decoder the baseline recipe is pinned to (nil: unpinned), recorded in the photo command's
    /// intent as an edit's intent names its pin.
    public var baselinePin: ImportBaselinePin?
    /// ADR-144 F1: the baseline holds Lightroom's settings on a camera RAW whose decoder could not be resolved now (an
    /// offline original, a file that could not be inspected): it is unpinned and the intent says so.
    public var baselinePinUnresolved = false
    /// ADR-144 F1: the OS RAW identity when a pin was recorded for this photo (its baseline or a snapshot), written into
    /// the photo command's result (the provenance an edit's result records with its pin).
    public var osRawIdentity: String?

    public init(
        commandID: CommandID, lrIDLocal: Int64, lrGlobalID: String, placement: LightroomVariantPlacement, variantID: VariantID, revisionID: RevisionID,
        historyEventID: HistoryEventID, recipe: Data, recipeHash: SHA256Digest, pick: Pick, rating: Rating, colorLabel: ColorLabel,
        fields: [DescriptiveField: String], lrKeywordIDs: [Int64], memberships: [LightroomMembershipCommit], history: [LightroomHistoryRow],
        snapshots: [LightroomSnapshotCommit], retained: [LightroomRetainedBytes], outcome: LightroomPhotoOutcome, reportJSON: Data,
        historySettings: [LightroomHistorySettingsCommit] = [], media: [LightroomMediaCommit] = []
    ) {
        self.historySettings = historySettings
        self.media = media
        self.commandID = commandID
        self.lrIDLocal = lrIDLocal
        self.lrGlobalID = lrGlobalID
        self.placement = placement
        self.variantID = variantID
        self.revisionID = revisionID
        self.historyEventID = historyEventID
        self.recipe = recipe
        self.recipeHash = recipeHash
        self.pick = pick
        self.rating = rating
        self.colorLabel = colorLabel
        self.fields = fields
        self.lrKeywordIDs = lrKeywordIDs
        self.memberships = memberships
        self.history = history
        self.snapshots = snapshots
        self.retained = retained
        self.outcome = outcome
        self.reportJSON = reportJSON
    }
}

public struct LightroomMembershipCommit: Sendable, Hashable, Codable {
    public let lrCollectionID: Int64
    /// The photo's rank in the collection's Lightroom order (`positionInCollection`, then
    /// `id_local`), computed over the whole collection before the import: positions are stable
    /// across windows and resumes, and gaps remain where photos were skipped.
    public let position: Int64

    public init(lrCollectionID: Int64, position: Int64) {
        self.lrCollectionID = lrCollectionID
        self.position = position
    }
}

/// Why an `Adobe_images` row was not imported (recorded so a resume and the report know).
public enum LightroomSkipReason: String, Sendable, Hashable, Codable, CaseIterable {
    case alreadyImported
    case duplicateGlobalID
    case missingGlobalID
    case rootSkipped
    case noFileRecord
    case notAPhoto
    case dimensionsUnknown
    case masterNotImported
    case unreadableRow
    /// Follow-up round 2 (item 4): the original's relative path is longer than 4,096 or its file name longer than
    /// 1,024 Unicode scalars (``LightroomOriginalPath``); a path is never stored cut.
    case pathTooLong
}

public struct LightroomSkippedPhoto: Sendable, Hashable, Codable {
    public let lrIDLocal: Int64
    public let lrGlobalID: String?
    public let reason: LightroomSkipReason

    public init(lrIDLocal: Int64, lrGlobalID: String?, reason: LightroomSkipReason) {
        self.lrIDLocal = lrIDLocal
        self.lrGlobalID = lrGlobalID
        self.reason = reason
    }
}

/// One window: ≤32 photos of one pass, committed in one writer transaction.
public struct LightroomImportWindow: Sendable, Hashable {
    public let importID: LightroomImportID
    public let jobID: JobID
    public let generation: Int64
    /// The window's own command (`lightroom.import.window`): the ledger anchor of the commit.
    public let commandID: CommandID
    public let pass: LightroomPhotoPass
    public let photos: [LightroomPhotoCommit]
    public let skipped: [LightroomSkippedPhoto]
    /// The highest `id_local` of the window (the resume key of its pass).
    public let lastIDLocal: Int64

    public init(
        importID: LightroomImportID, jobID: JobID, generation: Int64, commandID: CommandID, pass: LightroomPhotoPass, photos: [LightroomPhotoCommit],
        skipped: [LightroomSkippedPhoto], lastIDLocal: Int64
    ) {
        self.importID = importID
        self.jobID = jobID
        self.generation = generation
        self.commandID = commandID
        self.pass = pass
        self.photos = photos
        self.skipped = skipped
        self.lastIDLocal = lastIDLocal
    }
}

/// A located or found root folder the import reads originals from: its bookmark becomes a
/// `source_roots` row (role `addSource`, read-only) at Start.
public struct LightroomRootBinding: Sendable, Hashable {
    public let lrRootID: Int64
    public let sourceRootID: SourceRootID
    public let bookmark: Data
    public let volumeUUID: String?
    /// The folder's last path component (never a full path; docs/30).
    public let displayName: String
    /// Follow-up round 2 (item 1): the `source_roots` row an earlier import of the same Lightroom catalog bound this
    /// root to, for the same folder. Start then records no new `source_roots` row (the folder is not listed twice).
    public let reused: Bool

    public init(lrRootID: Int64, sourceRootID: SourceRootID, bookmark: Data, volumeUUID: String?, displayName: String, reused: Bool = false) {
        self.reused = reused
        self.lrRootID = lrRootID
        self.sourceRootID = sourceRootID
        self.bookmark = bookmark
        self.volumeUUID = volumeUUID
        self.displayName = displayName
    }
}

/// A collection to create at Start (phase 0).
public struct LightroomCollectionCommit: Sendable, Hashable {
    public let lrID: Int64
    public let collectionID: CollectionID
    public let kind: CollectionKind
    public let parentLRID: Int64?
    /// The stored name (unique among its siblings; a clash got a " (2)"-style suffix).
    public let name: String
    public let source: String
    public let creationID: String
    public let ruleBytes: Data?
    public let ruleStatus: LightroomSmartRuleAdaptation.Status?
    /// The Lightroom rule text kept for a later build (smart collections only, ≤64 KiB).
    public let lrRule: Data?

    public init(
        lrID: Int64, collectionID: CollectionID, kind: CollectionKind, parentLRID: Int64?, name: String, source: String, creationID: String,
        ruleBytes: Data?, ruleStatus: LightroomSmartRuleAdaptation.Status?, lrRule: Data?
    ) {
        self.lrID = lrID
        self.collectionID = collectionID
        self.kind = kind
        self.parentLRID = parentLRID
        self.name = name
        self.source = source
        self.creationID = creationID
        self.ruleBytes = ruleBytes
        self.ruleStatus = ruleStatus
        self.lrRule = lrRule
    }
}

/// The phase-0 command: job, import row, roots, collections and keywords in one transaction.
public struct LightroomImportStart: Sendable, Hashable {
    public let commandID: CommandID
    public let jobID: JobID
    public let intent: LightroomImportIntent
    public let intentBytes: Data
    public let intentHash: SHA256Digest
    public let stagedSHA256: SHA256Digest
    public let roots: [LightroomRootRecord]
    public let bindings: [LightroomRootBinding]
    /// Parents before children (the application orders and breaks cycles).
    public let collections: [LightroomCollectionCommit]
    /// Parents before children.
    public let keywords: [LightroomKeywordRecord]
    /// Report lines decided at Start (cycles broken, collections renamed, skipped system ones).
    public let notes: [String]

    public init(
        commandID: CommandID, jobID: JobID, intent: LightroomImportIntent, intentBytes: Data, intentHash: SHA256Digest, stagedSHA256: SHA256Digest,
        roots: [LightroomRootRecord], bindings: [LightroomRootBinding], collections: [LightroomCollectionCommit], keywords: [LightroomKeywordRecord],
        notes: [String]
    ) {
        self.commandID = commandID
        self.jobID = jobID
        self.intent = intent
        self.intentBytes = intentBytes
        self.intentHash = intentHash
        self.stagedSHA256 = stagedSHA256
        self.roots = roots
        self.bindings = bindings
        self.collections = collections
        self.keywords = keywords
        self.notes = notes
    }
}

/// One chunk of ≤32 folder stacks (phase 2).
public struct LightroomStackCommit: Sendable, Hashable {
    public let stackID: StackID
    public let lrStackID: Int64
    public let collapsed: Bool
    /// Lightroom `id_global`s in position order (top first); unknown ones are dropped in the
    /// transaction and reported.
    public let memberGlobalIDs: [String]

    public init(stackID: StackID, lrStackID: Int64, collapsed: Bool, memberGlobalIDs: [String]) {
        self.stackID = stackID
        self.lrStackID = lrStackID
        self.collapsed = collapsed
        self.memberGlobalIDs = memberGlobalIDs
    }
}

public struct LightroomStackChunk: Sendable, Hashable {
    public let importID: LightroomImportID
    public let jobID: JobID
    public let generation: Int64
    public let commandID: CommandID
    public let stacks: [LightroomStackCommit]
    public let lastLRStackID: Int64

    public init(importID: LightroomImportID, jobID: JobID, generation: Int64, commandID: CommandID, stacks: [LightroomStackCommit], lastLRStackID: Int64) {
        self.importID = importID
        self.jobID = jobID
        self.generation = generation
        self.commandID = commandID
        self.stacks = stacks
        self.lastLRStackID = lastLRStackID
    }
}

// MARK: Job state and acknowledgements

/// Where an import is (`lightroom_imports.phase`).
public enum LightroomImportPhase: String, Sendable, Hashable, Codable, CaseIterable {
    case masters
    case copies
    case stacks
    case finished
}

/// The persisted state of one import, re-read from the catalog (never from memory).
public struct LightroomImportSummary: Sendable, Hashable {
    public let importID: LightroomImportID
    public let jobID: JobID
    public let jobState: String
    public let generation: Int64
    public let phase: LightroomImportPhase
    public let intent: LightroomImportIntent
    public let lastCommittedIDLocal: Int64?
    public let lastCommittedStackID: Int64?
    public let importedVariants: Int
    public let skipped: [LightroomSkipReason: Int]
    public let outcomes: [LightroomPhotoOutcome: Int]
    public let offlineAssets: Int
    public let stacks: Int
    public let collections: Int
    public let keywords: Int
    public let historyRows: Int
    public let snapshots: Int
    public let masksPending: Int
    public let notes: [String]
    /// Batch B1-I (orchestrator decision 4): the user discarded this unfinished import. It never resumes;
    /// what its committed windows imported stays (Remove Imported Photos… removes it), its staged copy is gone.
    public let discarded: Bool

    public init(
        importID: LightroomImportID, jobID: JobID, jobState: String, generation: Int64, phase: LightroomImportPhase, intent: LightroomImportIntent,
        lastCommittedIDLocal: Int64?, lastCommittedStackID: Int64?, importedVariants: Int, skipped: [LightroomSkipReason: Int],
        outcomes: [LightroomPhotoOutcome: Int], offlineAssets: Int, stacks: Int, collections: Int, keywords: Int, historyRows: Int, snapshots: Int,
        masksPending: Int, notes: [String], discarded: Bool = false
    ) {
        self.discarded = discarded
        self.importID = importID
        self.jobID = jobID
        self.jobState = jobState
        self.generation = generation
        self.phase = phase
        self.intent = intent
        self.lastCommittedIDLocal = lastCommittedIDLocal
        self.lastCommittedStackID = lastCommittedStackID
        self.importedVariants = importedVariants
        self.skipped = skipped
        self.outcomes = outcomes
        self.offlineAssets = offlineAssets
        self.stacks = stacks
        self.collections = collections
        self.keywords = keywords
        self.historyRows = historyRows
        self.snapshots = snapshots
        self.masksPending = masksPending
        self.notes = notes
    }

    public var isTerminal: Bool { jobState == "completed" || jobState == "failed" }
    public var canResume: Bool { !discarded && (jobState == "interrupted" || jobState == "cancelled") }
    /// An unfinished import the user can still end for good (the same states Resume is offered in).
    public var canDiscard: Bool { canResume }
    public var skippedTotal: Int { skipped.values.reduce(0, +) }
}

/// The result of one committed window or stack chunk (or its replay).
public struct LightroomWindowAcknowledgement: Sendable, Hashable {
    public let sequence: CommandSequence
    public let imported: Int
    public let skipped: Int
    public let replayed: Bool

    public init(sequence: CommandSequence, imported: Int, skipped: Int, replayed: Bool) {
        self.sequence = sequence
        self.imported = imported
        self.skipped = skipped
        self.replayed = replayed
    }
}

/// One row of the per-photo report / CSV (C23-7: file names only, never folder paths).
public struct LightroomReportRow: Sendable, Hashable {
    public let lrGlobalID: String
    public let fileName: String
    public let variantLabel: String
    public let report: LightroomPhotoReport

    public init(lrGlobalID: String, fileName: String, variantLabel: String, report: LightroomPhotoReport) {
        self.lrGlobalID = lrGlobalID
        self.fileName = fileName
        self.variantLabel = variantLabel
        self.report = report
    }
}

/// The read-only Lightroom history of one variant and the variant's import facts, for Develop
/// (the History panel's collapsed "Lightroom history (read-only)" group, the masks note).
public struct LightroomVariantImportInfo: Sendable, Hashable {
    public let history: [LightroomHistoryRow]
    public let outcome: LightroomPhotoOutcome
    public let masksPending: Int
    public let offline: Bool
    /// S23c: positions of the history steps whose full settings text is kept (*Keep full Lightroom
    /// history*); still read-only.
    public let fullSettingsPositions: Set<Int>
    /// S23c: this variant was re-created on an existing photo when its original was relinked and
    /// turned out byte-identical to that photo (ADR-050.3, C23-13).
    public let mergedOnRelink: Bool
    /// S23c: the photo shows a Smart Preview as its proxy (offline original).
    public let hasSmartPreview: Bool

    public init(
        history: [LightroomHistoryRow], outcome: LightroomPhotoOutcome, masksPending: Int, offline: Bool, fullSettingsPositions: Set<Int> = [],
        mergedOnRelink: Bool = false, hasSmartPreview: Bool = false
    ) {
        self.history = history
        self.outcome = outcome
        self.masksPending = masksPending
        self.offline = offline
        self.fullSettingsPositions = fullSettingsPositions
        self.mergedOnRelink = mergedOnRelink
        self.hasSmartPreview = hasSmartPreview
    }
}

// MARK: Re-import of the same catalog and sibling names (follow-up round 2, items 1 and 5)

/// Names of the collections an import creates, unique among their live siblings (a clash gets " (2)", " (3)" …) in
/// time linear in the siblings and the names given: each parent's live sibling keys are read once (`existing`), and
/// each clashing name remembers the next suffix to try, so no suffix is tried twice for one name under one parent.
/// ``probes`` counts the key lookups (a test bounds it).
public struct LightroomCollectionNames: Sendable {
    private var taken: [String: Set<String>] = [:]
    private var nextSuffix: [String: Int] = [:]
    public private(set) var probes = 0

    public init() {}

    /// A name for a new collection under `parent` (nil: the top level): `name` itself when no live sibling and no
    /// name given before has its key, else "name (n)" with the smallest free n ≥ 2 not tried before for this name
    /// under this parent. A name too long for its suffix is cut (whole characters) so the result stays a valid
    /// collection name (at most ``CollectionName/maximumScalars`` scalars).
    public mutating func unique(
        _ name: String, parent: CollectionID?, existing: (CollectionID?) throws -> Set<String>
    ) rethrows -> String {
        let parentKey = parent?.description ?? ""
        if taken[parentKey] == nil { taken[parentKey] = try existing(parent) }
        let key = CollectionName.key(name)
        probes += 1
        if taken[parentKey, default: []].insert(key).inserted { return name }
        let counter = parentKey + "\u{0}" + key
        var suffix = nextSuffix[counter] ?? 2
        while true {
            let candidate = Self.suffixed(name, suffix)
            suffix += 1
            probes += 1
            if taken[parentKey, default: []].insert(CollectionName.key(candidate)).inserted {
                nextSuffix[counter] = suffix
                return candidate
            }
        }
    }

    /// "name (n)", the name cut at a character boundary when the two would be longer than a collection name may be.
    public static func suffixed(_ name: String, _ number: Int) -> String {
        let suffix = " (\(number))"
        let room = CollectionName.maximumScalars - suffix.unicodeScalars.count
        let base = LightroomStoredText.prefix(name, maximumScalars: room).trimmingCharacters(in: .whitespacesAndNewlines)
        return CollectionName.normalized((base.isEmpty ? "Untitled Collection" : base) + suffix) ?? "Untitled Collection\(suffix)"
    }
}

/// A second import of the same Lightroom catalog (the same catalog identity, for example after the catalog changed
/// and its import could not resume: "start a new import; photos already imported are skipped") continues the first:
/// it reuses the earlier imports' collections, keyword matches and folder bindings, so new photos join the
/// collections they are in, and nothing is created again as "Name (2)". A catalog with another identity, even with
/// equal names, gets its own tree. An empty catalog's identity (`lr-empty`) names no catalog and shares nothing.
public enum LightroomReimport {
    public static func sharesStructure(_ identity: LightroomCatalogIdentity) -> Bool {
        identity.source != .empty && identity.value != "lr-empty"
    }

    /// A live collection an earlier import of the same identity created for a Lightroom collection (the most recent
    /// import's when several did).
    public struct EarlierCollection: Sendable, Hashable {
        public let collectionID: CollectionID
        public let kind: CollectionKind

        public init(collectionID: CollectionID, kind: CollectionKind) {
            self.collectionID = collectionID
            self.kind = kind
        }
    }

    /// What Start does with one planned collection.
    public enum CollectionStep: Sendable, Hashable {
        /// The earlier import's live collection of the same kind: no new collection, no rename, no move.
        case reuse(CollectionID)
        /// A new collection under `parent` with a name unique among its live siblings.
        case create(name: String, parent: CollectionID?)
        /// Its parent set is not placed: left out (as before).
        case skip
    }

    /// One step per planned collection (parents before children, as planned). A collection is reused when an earlier
    /// import of the same identity created one for its Lightroom `id_local` that is still live and of the same kind;
    /// a child of a reused set is placed under that set. Every other collection is created with a unique name
    /// (``LightroomCollectionNames``; `existing` gives a parent's live sibling keys).
    public static func collectionSteps(
        _ planned: [LightroomCollectionCommit], earlier: [Int64: EarlierCollection], existing: (CollectionID?) throws -> Set<String>
    ) rethrows -> (steps: [CollectionStep], probes: Int) {
        var placed: [Int64: CollectionID] = [:]
        var names = LightroomCollectionNames()
        var steps: [CollectionStep] = []
        steps.reserveCapacity(planned.count)
        for commit in planned {
            let parent = commit.parentLRID.flatMap { placed[$0] }
            if commit.parentLRID != nil, parent == nil {
                steps.append(.skip)
                continue
            }
            if let found = earlier[commit.lrID], found.kind == commit.kind {
                placed[commit.lrID] = found.collectionID
                steps.append(.reuse(found.collectionID))
                continue
            }
            let name = try names.unique(commit.name, parent: parent, existing: existing)
            placed[commit.lrID] = commit.collectionID
            steps.append(.create(name: name, parent: parent))
        }
        return (steps, names.probes)
    }
}
