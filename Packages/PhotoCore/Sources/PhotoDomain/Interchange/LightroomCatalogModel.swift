import Foundation

/// Value types of the Lightroom catalog import preview (S23a; documents 05 and 15 WF-22;
/// ADR-032, ADR-050). The app only ever **reads** a Lightroom catalog, through a staged private
/// copy; nothing here can describe a write to one.

/// Why a chosen Lightroom catalog is not read (`PhotoErrorDetail.lightroomSource`). Every case
/// has actionable text in ``LightroomImportText``.
public enum LightroomSourceRefusal: Sendable, Hashable, Codable {
    /// A `<name>.lrcat.lock` file is next to the catalog: Lightroom has it open.
    case lockPresent
    /// A non-empty `<name>.lrcat-journal` is next to the catalog (an unfinished rollback).
    case rollbackJournalPresent
    /// Not an SQLite database (bad header, too short, not a regular file).
    case notADatabase
    /// `Adobe_DBVersion` is not one of ``LightroomCatalogVersion/supportedDatabaseVersions``
    /// (`found` is nil when the variable is missing or not a number).
    case unsupportedVersion(found: String?)
    /// The catalog or its write-ahead log changed while it was being copied (twice).
    case changedWhileCopying
    /// The user did not grant the catalog's folder, so the lock and journal checks cannot run.
    case folderAccessRequired
    /// SQLite's integrity check of the staged copy failed.
    case damaged
    /// A database without the tables every Lightroom Classic catalog has.
    case notALightroomCatalog
}

/// The catalog format version (`Adobe_variablesTable`: `Adobe_DBVersion`, `Adobe_CrsVersion`).
public struct LightroomCatalogVersion: Sendable, Hashable, Codable {
    /// The versions the reader was measured on (Q12: additive drift between them). Any other
    /// version is refused (S23a dispatch).
    public static let supportedDatabaseVersions = [1_400_000, 1_504_001]

    /// `Adobe_DBVersion` as stored, when present.
    public let databaseVersion: String?
    /// `Adobe_CrsVersion` as stored, when present (report only).
    public let cameraRawVersion: String?

    public init(databaseVersion: String?, cameraRawVersion: String?) {
        self.databaseVersion = databaseVersion
        self.cameraRawVersion = cameraRawVersion
    }

    /// The version as a number: ASCII digits (at most 9), optionally followed by `.0` (a value
    /// SQLite stored as a real). Anything else is nil and therefore unsupported.
    public var numericDatabaseVersion: Int? {
        guard var text = databaseVersion else { return nil }
        if text.hasSuffix(".0") { text.removeLast(2) }
        guard !text.isEmpty, text.utf8.count <= 9, text.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
        return Int(text)
    }

    public var isSupported: Bool {
        numericDatabaseVersion.map { Self.supportedDatabaseVersions.contains($0) } ?? false
    }
}

/// The table families the reader knows (Q12 version table). A family whose required column is
/// missing is skipped and reported, never guessed.
public enum LightroomSchemaFamily: String, Sendable, Hashable, Codable, CaseIterable {
    case catalogIdentity
    case foldersAndRoots
    case images
    case ratingsFlagsLabels
    case collections
    case keywords
    case stacks
    case metadata
    case developSettings
    case historyAndSnapshots
}

/// One file of the Lightroom source as it was read: the catalog, or its write-ahead log.
public struct LightroomSourceFile: Sendable, Hashable, Codable {
    public enum Role: String, Sendable, Hashable, Codable {
        case catalog
        case writeAheadLog
    }

    public let role: Role
    public let byteLength: Int64
    public let sha256: SHA256Digest

    public init(role: Role, byteLength: Int64, sha256: SHA256Digest) {
        self.role = role
        self.byteLength = byteLength
        self.sha256 = sha256
    }
}

/// How the staged copy is opened (S23 brief section 2.4).
public enum LightroomStagedOpenMode: String, Sendable, Hashable, Codable {
    /// No write-ahead log (or an empty one): the copy is opened read-only and immutable.
    case immutable
    /// A non-empty write-ahead log was copied with the catalog: the copy is opened read-only so
    /// SQLite applies the log; "unsaved Lightroom changes were included".
    case withWriteAheadLog
}

// MARK: Counts

public enum LightroomPreviewFamily: String, Sendable, Hashable, Codable, CaseIterable {
    case photos
    case folders
    case collections
    case keywords
    case stacks
    case metadata
    case edits
    case masks
    case unsupported
}

/// One counted thing in the preview. The raw value is the stable key used by the CSV report
/// and the independent verifier; its prefix is the family.
public enum LightroomPreviewItem: String, Sendable, Hashable, Codable, CaseIterable {
    case photosTotal = "photos.total"
    case photosMasters = "photos.masters"
    case photosVirtualCopies = "photos.virtualCopies"
    case photosWithoutFile = "photos.withoutFile"
    case photosPicked = "photos.picked"
    case photosRejected = "photos.rejected"
    case photosRated = "photos.rated"
    case photosDefaultLabel = "photos.defaultLabel"
    /// One entry per custom label text (`name`).
    case photosCustomLabel = "photos.customLabel"

    case foldersRoots = "folders.roots"
    case foldersFolders = "folders.folders"

    case collectionsSets = "collections.sets"
    case collectionsRegular = "collections.regular"
    case collectionsSmart = "collections.smart"
    case collectionsSmartRules = "collections.smartRules"
    case collectionsSmartUnreadable = "collections.smartUnreadable"
    case collectionsQuickPhotos = "collections.quickPhotos"
    /// One entry per origin (`name` is the Lightroom module: Book, Slideshow, Print, Web, Other).
    case collectionsOtherModule = "collections.otherModule"
    case collectionsPublish = "collections.publish"
    case collectionsSystem = "collections.system"
    case collectionsMemberships = "collections.memberships"

    case keywordsKeywords = "keywords.keywords"
    case keywordsPerson = "keywords.person"
    case keywordsSynonyms = "keywords.synonyms"
    case keywordsAssignments = "keywords.assignments"

    case stacksStacks = "stacks.stacks"
    case stacksMembers = "stacks.members"

    case metadataCaptionOrCopyright = "metadata.captionOrCopyright"
    case metadataGPS = "metadata.gps"
    case metadataPackets = "metadata.packets"

    case editsWithSettings = "edits.withSettings"
    case editsWithoutSettings = "edits.withoutSettings"
    case editsBlocked = "edits.blocked"
    case editsLegacyProcess = "edits.legacyProcess"
    case editsOtherProcess = "edits.otherProcess"
    case editsUnknownProcess = "edits.unknownProcess"
    /// One entry per camera profile name (`name`).
    case editsCameraProfile = "edits.cameraProfile"
    /// One entry per profile look name (`name`).
    case editsLook = "edits.look"
    case editsLensProfile = "edits.lensProfile"
    case editsPresetRecord = "edits.presetRecord"
    case editsHistorySteps = "edits.historySteps"
    case editsSnapshots = "edits.snapshots"

    case masksPhotos = "masks.photos"
    case masksPhotosAI = "masks.photosAI"
    case masksRadial = "masks.radial"
    case masksLinear = "masks.linear"
    case masksBrush = "masks.brush"
    case masksRange = "masks.range"
    case masksAI = "masks.ai"
    /// One entry per AI selection kind (`name`: Subject, Sky, Facial skin, …).
    case masksAIKind = "masks.aiKind"
    case masksUnknown = "masks.unknown"

    case unsupportedFaces = "unsupported.faces"
    case unsupportedCulling = "unsupported.culling"
    case unsupportedDuplicateStacks = "unsupported.duplicateStacks"
    case unsupportedVideos = "unsupported.videos"
    case unsupportedPluginMetadata = "unsupported.pluginMetadata"
    case unsupportedFolderLabels = "unsupported.folderLabels"
    case unsupportedCollectionCovers = "unsupported.collectionCovers"
    case unsupportedCollectionStacks = "unsupported.collectionStacks"
    case unsupportedCollectionFlags = "unsupported.collectionFlags"
    case unsupportedSmartPreviews = "unsupported.smartPreviews"
    case unsupportedLookTables = "unsupported.lookTables"

    public var family: LightroomPreviewFamily {
        let prefix = rawValue.split(separator: ".").first.map(String.init) ?? ""
        return LightroomPreviewFamily(rawValue: prefix) ?? .unsupported
    }
}

public struct LightroomPreviewEntry: Sendable, Hashable, Codable {
    public let item: LightroomPreviewItem
    /// A qualifier taken from the catalog (profile name, label text) or a fixed kind name.
    public let name: String?
    public let count: Int

    public init(_ item: LightroomPreviewItem, name: String? = nil, count: Int) {
        self.item = item
        self.name = name
        self.count = count
    }
}

// MARK: Roots and remap

/// One Lightroom root folder (`AgLibraryRootFolder`). `absolutePath` is another machine's
/// path: it is shown only in the remap table and never written to logs, evidence or the CSV
/// report (S23 brief C23-7).
public struct LightroomRootRecord: Sendable, Hashable, Identifiable {
    /// `id_local`.
    public let id: Int64
    public let name: String
    public let absolutePath: String
    public let relativePathFromCatalog: String?
    public let folderCount: Int
    public let photoCount: Int

    public init(id: Int64, name: String, absolutePath: String, relativePathFromCatalog: String?, folderCount: Int, photoCount: Int) {
        self.id = id
        self.name = name
        self.absolutePath = absolutePath
        self.relativePathFromCatalog = relativePathFromCatalog
        self.folderCount = folderCount
        self.photoCount = photoCount
    }
}

/// One original's place under its root: `pathFromRoot` + `baseName.extension`, `/`-separated.
public struct LightroomFileRecord: Sendable, Hashable {
    /// `AgLibraryFile.id_local`.
    public let id: Int64
    public let relativePath: String

    public init(id: Int64, relativePath: String) {
        self.id = id
        self.relativePath = relativePath
    }
}

public enum LightroomRootStatus: String, Sendable, Hashable, Codable {
    /// The folder exists at the path Lightroom recorded and this app may read it.
    case foundAtRecordedPath
    /// The folder exists at `relativePathFromCatalog` next to the chosen catalog.
    case foundNextToCatalog
    /// The user chose a folder with Locate….
    case located
    /// Not found, or not readable from this Mac without the user locating it.
    case notFound
}

public enum LightroomRootDecision: String, Sendable, Hashable, Codable, CaseIterable {
    /// Use the found or located folder; photos whose file is missing there import as offline.
    case useFolder
    /// Import the root's photos as offline originals (relink later).
    case importOffline
    /// Leave this root's photos out.
    case skip
}

public struct LightroomRootPreview: Sendable, Hashable, Identifiable {
    public let root: LightroomRootRecord
    public var status: LightroomRootStatus
    /// Files found under the resolved folder by relative path, once checked.
    public var matchedFiles: Int?
    /// Files of this root that were checked (its file records with a safe relative path).
    public var checkedFiles: Int?
    public var decision: LightroomRootDecision
    /// The last path component of the resolved folder (display only; never a full path).
    public var resolvedFolderName: String?

    public var id: Int64 { root.id }

    public init(
        root: LightroomRootRecord, status: LightroomRootStatus, matchedFiles: Int? = nil, checkedFiles: Int? = nil,
        decision: LightroomRootDecision, resolvedFolderName: String? = nil
    ) {
        self.root = root
        self.status = status
        self.matchedFiles = matchedFiles
        self.checkedFiles = checkedFiles
        self.decision = decision
        self.resolvedFolderName = resolvedFolderName
    }
}

// MARK: Develop settings (the classifier seam)

/// One scalar field of a photo's Lightroom develop settings, addressed in the field table's
/// `lua_path` syntax (`s.Exposure2012`, `s.MaskGroupBasedCorrections[i].CorrectionMasks[j].What`).
public struct LightroomDevelopField: Sendable, Hashable {
    public enum Value: Sendable, Hashable {
        case bool(Bool)
        /// The number's exact source text.
        case number(String)
        case string(String)
        /// A string too long to carry (only its length is known).
        case longString(byteCount: Int)
        case emptyTable
    }

    public let path: String
    public let value: Value

    public init(path: String, value: Value) {
        self.path = path
        self.value = value
    }
}

/// What a develop-settings classifier receives for one photo (state-document mode, S22 brief
/// section 5): the recorded process version and a bounded list of fields.
public struct LightroomDevelopDocument: Sendable, Hashable {
    public let processVersion: String?
    public let fields: [LightroomDevelopField]
    /// True when the settings had more fields than the reader carries (the list is a prefix).
    public let truncated: Bool

    public init(processVersion: String?, fields: [LightroomDevelopField], truncated: Bool) {
        self.processVersion = processVersion
        self.fields = fields
        self.truncated = truncated
    }
}

/// The per-photo outcome a classifier reports (S23 brief section 9).
public enum LightroomDevelopOutcome: String, Sendable, Hashable, Codable, CaseIterable {
    case fullySupported
    case fullySupportedWithSubstitutions
    case partial
    case unsupported
}

public struct LightroomDevelopClassification: Sendable, Hashable {
    public let outcome: LightroomDevelopOutcome
    /// Fields whose mapping is unverified (ADR-049.5: reported, never guessed silently).
    public let unverifiedMappings: Int
    /// Fields the classifier does not know.
    public let unknownFields: Int

    public init(outcome: LightroomDevelopOutcome, unverifiedMappings: Int, unknownFields: Int) {
        self.outcome = outcome
        self.unverifiedMappings = unverifiedMappings
        self.unknownFields = unknownFields
    }
}

/// The classifier's totals over the catalog. Absent from the report when no classifier is
/// joined (the preview then says so rather than showing zeros).
public struct LightroomClassificationSummary: Sendable, Hashable {
    /// Which classifier and capability set produced the outcomes.
    public let classifierIdentity: String
    public let outcomes: [LightroomDevelopOutcome: Int]
    public let photosWithUnverifiedMappings: Int
    public let photosWithUnknownFields: Int

    public init(classifierIdentity: String, outcomes: [LightroomDevelopOutcome: Int], photosWithUnverifiedMappings: Int, photosWithUnknownFields: Int) {
        self.classifierIdentity = classifierIdentity
        self.outcomes = outcomes
        self.photosWithUnverifiedMappings = photosWithUnverifiedMappings
        self.photosWithUnknownFields = photosWithUnknownFields
    }
}

/// A mask component of a local adjustment, as counted by the preview (never applied in S23;
/// ADR-050, S23 brief section 8).
public struct LightroomMaskFact: Sendable, Hashable {
    public enum Shape: String, Sendable, Hashable, CaseIterable {
        case radialGradient
        case linearGradient
        case brush
        case range
        /// An AI selection (`Mask/Image`); its pixels are never read (document 05).
        case aiSelection
        case unknown
    }

    public let shape: Shape
    /// `MaskSubType` of an AI selection (document 36: 1 subject, 2 sky, 3 person part).
    public let subType: Int?
    /// `MaskSubCategoryID` of a person-part selection.
    public let subCategory: Int?
    public let inverted: Bool

    public init(shape: Shape, subType: Int?, subCategory: Int?, inverted: Bool) {
        self.shape = shape
        self.subType = subType
        self.subCategory = subCategory
        self.inverted = inverted
    }
}

/// One photo's develop settings as the reader saw them.
public enum LightroomDevelopScan: Sendable, Hashable {
    /// No `Adobe_imageDevelopSettings` row.
    case absent
    /// The settings text failed the bounded parser (`kind` is the typed failure kind) or is
    /// larger than the parser's bound: "edits blocked (parse error)".
    case blocked(kind: String)
    case parsed(LightroomDevelopFacts)
}

public struct LightroomDevelopFacts: Sendable, Hashable {
    public let processVersion: String?
    public let cameraProfile: String?
    public let lookName: String?
    public let lensProfileByName: Bool
    public let hasAppliedPresetRecord: Bool
    public let masks: [LightroomMaskFact]
    public let document: LightroomDevelopDocument

    public init(
        processVersion: String?, cameraProfile: String?, lookName: String?, lensProfileByName: Bool, hasAppliedPresetRecord: Bool,
        masks: [LightroomMaskFact], document: LightroomDevelopDocument
    ) {
        self.processVersion = processVersion
        self.cameraProfile = cameraProfile
        self.lookName = lookName
        self.lensProfileByName = lensProfileByName
        self.hasAppliedPresetRecord = hasAppliedPresetRecord
        self.masks = masks
        self.document = document
    }
}

/// One `Adobe_images` row in a develop-scan page.
public struct LightroomPhotoScanRecord: Sendable, Hashable {
    /// `id_local` (the page key).
    public let id: Int64
    public let isVirtualCopy: Bool
    public let develop: LightroomDevelopScan

    public init(id: Int64, isVirtualCopy: Bool, develop: LightroomDevelopScan) {
        self.id = id
        self.isVirtualCopy = isVirtualCopy
        self.develop = develop
    }
}

/// One Lightroom history step, decoded (for S23b's read-only history table; the preview only
/// counts steps).
public struct LightroomHistoryStepRecord: Sendable, Hashable {
    public let name: String?
    public let dateCreated: Double?
    /// SHA-256 of the decoded settings bytes when the step decoded and parsed; nil when the
    /// step is unreadable (counted and skipped, never fatal).
    public let settingsSHA256: SHA256Digest?
    public let failureKind: String?
    /// S23c (*Keep full Lightroom history*): the readable step's settings text in Lightroom's
    /// framing (4-byte big-endian decoded length + zlib) and its decoded length; nil unless asked.
    public let framedSettings: [UInt8]?
    public let decodedLength: Int?

    public init(
        name: String?, dateCreated: Double?, settingsSHA256: SHA256Digest?, failureKind: String?, framedSettings: [UInt8]? = nil,
        decodedLength: Int? = nil
    ) {
        self.name = name
        self.dateCreated = dateCreated
        self.settingsSHA256 = settingsSHA256
        self.failureKind = failureKind
        self.framedSettings = framedSettings
        self.decodedLength = decodedLength
    }
}

// MARK: The report

/// What the preview shows before anything is written (WF-22).
public struct LightroomPreviewReport: Sendable, Hashable {
    /// The chosen file's name (never its folder).
    public let catalogFileName: String
    public let version: LightroomCatalogVersion
    public let openMode: LightroomStagedOpenMode
    /// The source files as hashed when the preview started.
    public let sourceFiles: [LightroomSourceFile]
    /// The same files hashed again when the scan ended: equal means the source is unchanged.
    public let sourceFilesAfter: [LightroomSourceFile]
    public let entries: [LightroomPreviewEntry]
    public var roots: [LightroomRootPreview]
    /// Families skipped because a required table or column is missing.
    public let skippedFamilies: [LightroomSchemaFamily]
    public let classification: LightroomClassificationSummary?

    public init(
        catalogFileName: String, version: LightroomCatalogVersion, openMode: LightroomStagedOpenMode, sourceFiles: [LightroomSourceFile],
        sourceFilesAfter: [LightroomSourceFile], entries: [LightroomPreviewEntry], roots: [LightroomRootPreview],
        skippedFamilies: [LightroomSchemaFamily], classification: LightroomClassificationSummary?
    ) {
        self.catalogFileName = catalogFileName
        self.version = version
        self.openMode = openMode
        self.sourceFiles = sourceFiles
        self.sourceFilesAfter = sourceFilesAfter
        self.entries = entries
        self.roots = roots
        self.skippedFamilies = skippedFamilies
        self.classification = classification
    }

    public var sourceUnchanged: Bool { sourceFiles == sourceFilesAfter }

    /// The count of an item (the sum over its named entries when `name` is nil).
    public func count(_ item: LightroomPreviewItem, name: String? = nil) -> Int {
        entries.filter { $0.item == item && (name == nil || $0.name == name) }.reduce(0) { $0 + $1.count }
    }

    public func entries(in family: LightroomPreviewFamily) -> [LightroomPreviewEntry] {
        entries.filter { $0.item.family == family }
    }
}
