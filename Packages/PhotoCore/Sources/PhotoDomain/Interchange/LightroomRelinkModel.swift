import Foundation

// S23c: what the Lightroom import keeps for offline originals (Lightroom previews, Smart Previews,
// optional full history) and how an offline original is relinked later (S23 brief sections 10
// and 11; ADR-050.3, ADR-050.5, ADR-054.2; migration v14). Plain values only.

/// One `lightroom_roots` row (the other machine's root folder of one import).
public enum LightroomRootRowEntityKind: EntityKind { public static let kindName = "Lightroom root" }
public typealias LightroomRootRowID = EntityID<LightroomRootRowEntityKind>

// MARK: Full Lightroom history (ADR-050.5 option)

/// One history step's settings text kept with *Keep full Lightroom history*: Lightroom's own
/// framing (4-byte big-endian decoded length + zlib), stored inline like S23b's retained bytes.
public struct LightroomHistorySettingsCommit: Sendable, Hashable {
    public let position: Int
    public let framed: Data
    public let decodedSHA256: SHA256Digest
    public let decodedLength: Int

    public init(position: Int, framed: Data, decodedSHA256: SHA256Digest, decodedLength: Int) {
        self.position = position
        self.framed = framed
        self.decodedSHA256 = decodedSHA256
        self.decodedLength = decodedLength
    }
}

// MARK: Lightroom previews and Smart Previews (ADR-054.2)

/// What is kept for an offline original.
public enum LightroomMediaKind: String, Sendable, Hashable, Codable, CaseIterable {
    /// Lightroom's own rendered preview (`<catalog> Previews.lrdata`), already edited: shown as the
    /// grid thumbnail marked "Lightroom preview"; never an editing source (lab Q12 mapping §11).
    case lightroomPreview
    /// The Smart Preview (`<catalog> Smart Previews.lrdata`, a lossy DNG): the labelled proxy that
    /// edits run on while the original is offline. Authoritative (it cannot be rebuilt while the
    /// original is offline, U23-3).
    case smartPreview
}

/// Artifact formats and bounds of the kept media (document 30 artifact rows; S05 artifact store).
public enum LightroomMediaFormats {
    public static let previewFormatID = "lr-preview-jpeg"
    public static let smartPreviewFormatID = "lr-smart-preview-dng"
    public static let formatVersion: UInt32 = 1
    /// A Lightroom preview level file is read only up to this size (the observed levels were plain
    /// JPEGs of 320–3420 px; the import keeps one level ≤ ``preferredPreviewLongEdge``).
    public static let maximumPreviewBytes = 4 << 20
    /// A Smart Preview is documented as a lossy DNG of at most 2560 px (docs/13:64) and about
    /// 1–2 MB (ADR-054.2); larger files are refused, not cut.
    public static let maximumSmartPreviewBytes = 32 << 20
    public static let maximumSmartPreviewLongEdge = 2560
    /// The grid's large thumbnail is 1024 px (docs/20): the largest level not above it is kept.
    public static let preferredPreviewLongEdge = 1024
    public static let maximumPreviewLongEdge = 4096
}

/// A promoted artifact (S05 artifact store) that a commit references.
public struct LightroomMediaArtifact: Sendable, Hashable, Codable {
    public let hash: SHA256Digest
    public let byteLength: Int64
    public let formatID: String
    public let formatVersion: UInt32

    public init(hash: SHA256Digest, byteLength: Int64, formatID: String, formatVersion: UInt32) {
        self.hash = hash
        self.byteLength = byteLength
        self.formatID = formatID
        self.formatVersion = formatVersion
    }
}

/// One kept preview or Smart Preview of an imported photo. A Lightroom preview belongs to the
/// photo's variant (a virtual copy has its own rendered preview); a Smart Preview to its asset.
public struct LightroomMediaCommit: Sendable, Hashable {
    public let kind: LightroomMediaKind
    public let artifact: LightroomMediaArtifact
    public let width: Int
    public let height: Int
    /// Lightroom's pyramid level long side (previews), or the DNG's long side.
    public let longDimension: Int
    /// The Lightroom file `id_global` the file is named by (Smart Previews; display never).
    public let lrFileUUID: String?

    public init(kind: LightroomMediaKind, artifact: LightroomMediaArtifact, width: Int, height: Int, longDimension: Int, lrFileUUID: String?) {
        self.kind = kind
        self.artifact = artifact
        self.width = width
        self.height = height
        self.longDimension = longDimension
        self.lrFileUUID = lrFileUUID
    }
}

/// What the bounded container check found (PhotoParsers' Lightroom preview / Smart Preview readers).
public struct LightroomMediaFacts: Sendable, Hashable {
    public let width: Int
    public let height: Int
    /// "jpeg-baseline", "jpeg-progressive" (previews); "uncompressed", "jpeg", "lossy-jpeg", "jpeg-xl" (DNG).
    public let encoding: String

    public init(width: Int, height: Int, encoding: String) {
        self.width = width
        self.height = height
        self.encoding = encoding
    }

    public var longEdge: Int { max(width, height) }
}

/// One photo's preview in `previews.db` (`ImageCacheEntry` + its `PyramidLevel` rows), as the
/// hardened reader returns it. Observed on the user's catalog copy (lab Q12, previews.db store
/// version 13): `ImageCacheEntry.imageId` = `Adobe_images.id_local`, `uuid` = the photo's
/// `AgLibraryFile.id_global`, and each level is a plain JPEG file
/// `<uuid[0]>/<uuid[0..<4]>/<uuid>-<digest>_<longDimension>` in `<catalog> Previews.lrdata`.
public struct LightroomPreviewEntryRecord: Sendable, Hashable {
    public struct Level: Sendable, Hashable {
        public let level: Int
        public let longDimension: Int
        public let width: Int
        public let height: Int

        public init(level: Int, longDimension: Int, width: Int, height: Int) {
            self.level = level
            self.longDimension = longDimension
            self.width = width
            self.height = height
        }
    }

    public let imageID: Int64
    public let uuid: String
    public let digest: String
    public let orientation: String?
    public let levels: [Level]

    public init(imageID: Int64, uuid: String, digest: String, orientation: String?, levels: [Level]) {
        self.imageID = imageID
        self.uuid = uuid
        self.digest = digest
        self.orientation = orientation
        self.levels = levels
    }

    /// The level the import keeps: the largest not above `preferred`, else the smallest.
    public func preferredLevel(preferred: Int = LightroomMediaFormats.preferredPreviewLongEdge) -> Level? {
        let usable = levels.filter { $0.longDimension > 0 && $0.longDimension <= LightroomMediaFormats.maximumPreviewLongEdge }
        return usable.filter { $0.longDimension <= preferred }.max { $0.longDimension < $1.longDimension }
            ?? usable.min { $0.longDimension < $1.longDimension }
    }
}

/// The per-photo media facts of the import's own catalog read: the master's file `id_global` and
/// whether `AgDNGProxyInfo` names it (Smart Previews; the link is `AgDNGProxyInfo.fileUUID` =
/// `AgLibraryFile.id_global`, synthetic only so far).
public struct LightroomImageMediaFacts: Sendable, Hashable {
    public let fileGlobalID: String?
    public let hasSmartPreviewRecord: Bool

    public init(fileGlobalID: String?, hasSmartPreviewRecord: Bool) {
        self.fileGlobalID = fileGlobalID
        self.hasSmartPreviewRecord = hasSmartPreviewRecord
    }
}

/// The relative paths of Lightroom's media files, from untrusted catalog values. Every component
/// is validated before it is used, so no value can climb out of the folder (`..`, `/`) or name
/// anything but the expected file. Observed for previews (lab Q12); recalled and **unverified**
/// for Smart Previews (no real Smart Preview has been seen; E-SP).
public enum LightroomMediaPaths {
    /// `<catalog base> Previews.lrdata`, where the base is the catalog file name without `.lrcat`.
    public static func previewsFolderName(catalogFileName: String) -> String? {
        base(catalogFileName).map { $0 + " Previews.lrdata" }
    }

    /// `<catalog base> Smart Previews.lrdata` (recalled, unverified).
    public static func smartPreviewsFolderName(catalogFileName: String) -> String? {
        base(catalogFileName).map { $0 + " Smart Previews.lrdata" }
    }

    static func base(_ catalogFileName: String) -> String? {
        let name = catalogFileName
        guard name.lowercased().hasSuffix(".lrcat"), name.count > 6, name.count <= 255, !name.contains("/"), !name.hasPrefix(".") else { return nil }
        return String(name.dropLast(6))
    }

    /// 36 characters: 8-4-4-4-12 hexadecimal digits (either case) and hyphens.
    public static func isUUID(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard bytes.count == 36 else { return false }
        for (index, byte) in bytes.enumerated() {
            if [8, 13, 18, 23].contains(index) {
                guard byte == UInt8(ascii: "-") else { return false }
            } else {
                guard isHex(byte) else { return false }
            }
        }
        return true
    }

    /// A Lightroom render digest: 32 hexadecimal digits (observed lowercase).
    public static func isDigest(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        return bytes.count == 32 && bytes.allSatisfy(isHex)
    }

    static func isHex(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x46) || (byte >= 0x61 && byte <= 0x66)
    }

    /// `<U>/<UUUU>/<uuid>-<digest>_<longDimension>` inside the Previews folder, or nil.
    public static func previewLevelPath(uuid: String, digest: String, longDimension: Int) -> String? {
        guard isUUID(uuid), isDigest(digest), (1...LightroomMediaFormats.maximumPreviewLongEdge).contains(longDimension) else { return nil }
        let first = String(uuid.prefix(1))
        let four = String(uuid.prefix(4))
        return "\(first)/\(four)/\(uuid)-\(digest)_\(longDimension)"
    }

    /// `<U>/<UUUU>/<uuid>.dng` inside the Smart Previews folder, or nil (layout unverified).
    public static func smartPreviewPath(uuid: String) -> String? {
        guard isUUID(uuid) else { return nil }
        return "\(uuid.prefix(1))/\(uuid.prefix(4))/\(uuid).dng"
    }
}

// MARK: Offline originals and relink (S23 brief section 10; C23-13)

/// One Lightroom root of an import that still has offline originals (or had them).
public struct LightroomOfflineRootSummary: Sendable, Hashable, Identifiable {
    public let rootRowID: LightroomRootRowID
    public let importID: LightroomImportID
    public let catalogFileName: String
    /// `id_local` of the root in its Lightroom catalog.
    public let lrIDLocal: Int64
    public let lrName: String
    /// The other machine's path, shown only in the relink sheet (C23-7: never in logs, evidence
    /// or the CSV).
    public let lrAbsolutePath: String
    public let offline: Int
    public let relinked: Int
    public let merged: Int

    public init(
        rootRowID: LightroomRootRowID, importID: LightroomImportID, catalogFileName: String, lrIDLocal: Int64, lrName: String, lrAbsolutePath: String,
        offline: Int, relinked: Int, merged: Int
    ) {
        self.rootRowID = rootRowID
        self.importID = importID
        self.catalogFileName = catalogFileName
        self.lrIDLocal = lrIDLocal
        self.lrName = lrName
        self.lrAbsolutePath = lrAbsolutePath
        self.offline = offline
        self.relinked = relinked
        self.merged = merged
    }

    public var id: LightroomRootRowID { rootRowID }
}

/// One offline original (`offline_originals` state `offline`) with what the relink check needs.
public struct LightroomOfflineOriginal: Sendable, Hashable {
    public let assetID: AssetID
    public let rootRowID: LightroomRootRowID
    /// Under its Lightroom root: `pathFromRoot` + file name (`/`-separated).
    public let relativePath: String
    public let fileName: String
    /// Lightroom's `fileWidth` × `fileHeight` (the asset's stored dimensions).
    public let width: Int
    public let height: Int
    /// Live variants of the asset (masters and virtual copies) that a merge would re-create.
    public let liveVariants: Int
    /// The asset's capture time (`assets.capture_time`): Lightroom's `captureTime` as floating-local
    /// milliseconds (any UTC offset in Lightroom's text ignored), or nil when Lightroom recorded none.
    public let captureTime: Int64?
    /// The camera model in the asset's metadata, when the import recorded one. The Lightroom import of
    /// this build records none for an offline original, so this is nil for every offline photo today
    /// and the identity rule's camera fact is "not compared" (``LightroomRelinkIdentity``).
    public let cameraModel: String?

    public init(
        assetID: AssetID, rootRowID: LightroomRootRowID, relativePath: String, fileName: String, width: Int, height: Int, liveVariants: Int,
        captureTime: Int64? = nil, cameraModel: String? = nil
    ) {
        self.assetID = assetID
        self.rootRowID = rootRowID
        self.relativePath = relativePath
        self.fileName = fileName
        self.width = width
        self.height = height
        self.liveVariants = liveVariants
        self.captureTime = captureTime
        self.cameraModel = cameraModel
    }
}

/// The result of checking one offline original against a file found in the chosen folder: the one
/// heading the review counts it under. The facts behind it are in ``LightroomRelinkEvidence``.
public enum LightroomRelinkCheck: String, Sendable, Hashable, Codable, CaseIterable {
    /// Name, pixel size and capture time (to the second) all match, and the camera model where both
    /// sides have one: relinked (or merged) without asking (``LightroomRelinkIdentity``).
    case matches
    /// Found under another name.
    case nameDiffers
    /// The file's dimensions differ from Lightroom's: the user must confirm (S23 brief section 10).
    case dimensionsDiffer
    /// The file's dimensions cannot be read: the user must confirm.
    case dimensionsUnknown
    /// Name and size match but the capture times differ (whole hours included): the user must confirm.
    case captureTimeDiffers
    /// Name and size match but Lightroom, the file or both record no capture time: the user must confirm.
    case captureTimeUnknown
    /// Name, size and capture time match but both sides name a camera model and they differ.
    case cameraDiffers
    /// Nothing at the expected place.
    case notFound
    /// The file could not be read (permission, I/O) or is not a regular file.
    case unreadable
    /// The file is already the catalogued location of another photo whose bytes differ (it changed
    /// since it was imported): not relinked.
    case locationTaken

    /// Whether a relink needs the user's confirmation (listed in the review, unticked).
    public var needsConfirmation: Bool {
        switch self {
        case .nameDiffers, .dimensionsDiffer, .dimensionsUnknown, .captureTimeDiffers, .captureTimeUnknown, .cameraDiffers: true
        case .matches, .notFound, .unreadable, .locationTaken: false
        }
    }

    public var isRelinkable: Bool { self == .matches || needsConfirmation }
}

/// One offline original and the file the check found for it.
public struct LightroomRelinkCandidate: Sendable, Hashable, Identifiable {
    public let original: LightroomOfflineOriginal
    public let check: LightroomRelinkCheck
    /// Each fact of the identity rule, when a readable file was found (nil for not found / unreadable).
    public let evidence: LightroomRelinkEvidence?
    /// The file as read once (size, time, location key, SHA-256), when one was found.
    public let found: LightroomOnlineOriginal?
    /// The file's own metadata JSON (S03 encoding), when readable; it replaces the Lightroom one.
    public let metadataJSON: Data?
    public let foundWidth: Int?
    public let foundHeight: Int?
    /// The file's capture time (floating-local milliseconds) and camera model, from its metadata.
    public let foundCaptureTime: Int64?
    public let foundCameraModel: String?
    /// A catalogued asset with the same bytes: the relink becomes a merge (ADR-050.3). Predicted
    /// here; the transaction decides again from the catalog.
    public let predictedMerge: AssetID?
    public let predictedMergeFileName: String?

    public init(
        original: LightroomOfflineOriginal, check: LightroomRelinkCheck, evidence: LightroomRelinkEvidence? = nil, found: LightroomOnlineOriginal?,
        metadataJSON: Data?, foundWidth: Int?, foundHeight: Int?, foundCaptureTime: Int64? = nil, foundCameraModel: String? = nil,
        predictedMerge: AssetID?, predictedMergeFileName: String?
    ) {
        self.original = original
        self.check = check
        self.evidence = evidence
        self.found = found
        self.metadataJSON = metadataJSON
        self.foundWidth = foundWidth
        self.foundHeight = foundHeight
        self.foundCaptureTime = foundCaptureTime
        self.foundCameraModel = foundCameraModel
        self.predictedMerge = predictedMerge
        self.predictedMergeFileName = predictedMergeFileName
    }

    public var id: AssetID { original.assetID }
}

/// The folder the user located (a new read-only Add source, like S23b's located roots).
public struct LightroomRelinkRoot: Sendable, Hashable {
    public let sourceRootID: SourceRootID
    public let bookmark: Data
    public let volumeUUID: String?
    /// The folder's last path component only (docs/30: never a full path).
    public let displayName: String

    public init(sourceRootID: SourceRootID, bookmark: Data, volumeUUID: String?, displayName: String) {
        self.sourceRootID = sourceRootID
        self.bookmark = bookmark
        self.volumeUUID = volumeUUID
        self.displayName = displayName
    }
}

/// What a relink was started from.
public enum LightroomRelinkScope: Sendable, Hashable {
    /// *Locate Folder…* for one Lightroom root: files matched by their path under the root.
    case root(LightroomRootRowID)
    /// Photo ▸ *Locate Original…* for one photo: its file looked up in the chosen folder.
    case original(AssetID)
}

/// The plan shown before anything is written: every candidate with its check.
public struct LightroomRelinkPlan: Sendable, Hashable {
    public let scope: LightroomRelinkScope
    public let root: LightroomRelinkRoot
    public let candidates: [LightroomRelinkCandidate]

    public init(scope: LightroomRelinkScope, root: LightroomRelinkRoot, candidates: [LightroomRelinkCandidate]) {
        self.scope = scope
        self.root = root
        self.candidates = candidates
    }

    public func count(_ check: LightroomRelinkCheck) -> Int { candidates.filter { $0.check == check }.count }
    public var predictedMerges: Int { candidates.filter { $0.check.isRelinkable && $0.predictedMerge != nil }.count }
    /// The candidates the review lists for the user's confirmation (none is applied without a tick).
    public var needingConfirmation: [LightroomRelinkCandidate] { candidates.filter { $0.check.needsConfirmation } }
}

/// One original of a relink window. The transaction checks again that it is still offline, decides
/// its identity again from the catalog's own rows and the found facts below
/// (``LightroomRelinkIdentity``), and turns it into a merge when a catalogued asset has the same
/// SHA-256 (ADR-050.3).
public struct LightroomRelinkItem: Sendable, Hashable {
    public let assetID: AssetID
    public let file: LightroomOnlineOriginal
    public let metadataJSON: Data?
    public let foundWidth: Int?
    public let foundHeight: Int?
    /// The file's capture time (floating-local milliseconds) and camera model, from its metadata.
    public let foundCaptureTime: Int64?
    public let foundCameraModel: String?
    /// The user ticked this file in the review although a fact differs or is missing. Without it, a
    /// file whose identity is not proven is not bound (`skipped`), whatever the caller planned.
    public let confirmedMismatch: Bool
    /// ADR-144 F1 (ADR-147 item 1): the decoder the found file's own inspection resolved, for a merge: the re-created
    /// revisions of a Lightroom baseline that was unresolved at import (offline) are pinned to it. Nil: not resolved.
    public var pin: ImportBaselinePin?
    /// ADR-147 item 1: the OS RAW identity recorded with that pin.
    public var osRawIdentity: String?

    public init(
        assetID: AssetID, file: LightroomOnlineOriginal, metadataJSON: Data?, foundWidth: Int?, foundHeight: Int?, foundCaptureTime: Int64?,
        foundCameraModel: String?, confirmedMismatch: Bool
    ) {
        self.assetID = assetID
        self.file = file
        self.metadataJSON = metadataJSON
        self.foundWidth = foundWidth
        self.foundHeight = foundHeight
        self.foundCaptureTime = foundCaptureTime
        self.foundCameraModel = foundCameraModel
        self.confirmedMismatch = confirmedMismatch
    }

    public var foundFacts: LightroomRelinkFoundFacts {
        LightroomRelinkFoundFacts(relativePath: file.relativePath, width: foundWidth, height: foundHeight, captureTime: foundCaptureTime,
                                  cameraModel: foundCameraModel)
    }
}

/// One relink window (≤32 originals, one writer transaction, all or nothing).
public struct LightroomRelinkWindow: Sendable, Hashable {
    public static let maximumItems = 32

    public let commandID: CommandID
    public let root: LightroomRelinkRoot
    public let items: [LightroomRelinkItem]
    /// The Library op that tombstones merged originals' variants (kind `lightroom.relinkMerge`,
    /// not on the undo list); only used when the window merges.
    public let mergeOpID: LibraryOpID

    public init(commandID: CommandID, root: LightroomRelinkRoot, items: [LightroomRelinkItem], mergeOpID: LibraryOpID = LibraryOpID()) {
        self.commandID = commandID
        self.root = root
        self.items = items
        self.mergeOpID = mergeOpID
    }
}

/// What one asset of a window became.
public enum LightroomRelinkResult: String, Sendable, Hashable, Codable {
    case relinked
    case merged
    /// Not offline any more (relinked meanwhile) or not a Lightroom offline original: nothing done.
    case skipped
}

/// What happened to one photo of a relink, for its line of the relink report.
public enum LightroomRelinkOutcome: String, Sendable, Hashable, Codable, CaseIterable {
    case relinked
    case merged
    /// Decided again in the transaction: no longer offline, identity not proven and not confirmed, a
    /// recipe that cannot be re-encoded, or a file that is another photo's changed original.
    case skipped
    /// The file changed on disk between the check and the relink.
    case changedSinceCheck
    /// Never sent to the catalog: not found, unreadable, taken, or needing a confirmation it did not get.
    case notApplied
}

/// One photo's line of the relink report: what happened and **how the binding was decided** (every
/// fact matched, or the user confirmed although named facts differed or were missing), and for a merge
/// what became of the offline photo's history. The decision is also stored in the relink command's
/// recorded result, where the independent verifier reads it (V-L17).
public struct LightroomRelinkReportLine: Sendable, Hashable, Identifiable {
    public let assetID: AssetID
    public let fileName: String
    public let outcome: LightroomRelinkOutcome
    public let evidence: LightroomRelinkEvidence?
    public let decidedBy: LightroomRelinkDecidedBy?
    /// A merge: the file name of the photo the versions were added to, when it has a location.
    public let mergedIntoFileName: String?
    /// A merge: the history steps the offline photo had after its import (every history event of its
    /// live variants after each one's first event, summed). They are not copied one by one: each
    /// variant's head edit becomes one step "Edits made before relink (merged)", or none when its head
    /// was back at the imported baseline (orchestrator decision 2: the collapse is reported here).
    public let historySteps: Int
    /// A merge: at least one re-created variant carries "Edits made before relink (merged)".
    public let editsKept: Bool
    /// A merge: variants whose folder stack already held ``StackLimits/maximumMembers`` rows, so the
    /// re-created variant could not join it (every other stack membership is kept).
    public let stackNotKept: Int

    public init(
        assetID: AssetID, fileName: String, outcome: LightroomRelinkOutcome, evidence: LightroomRelinkEvidence?, decidedBy: LightroomRelinkDecidedBy?,
        mergedIntoFileName: String? = nil, historySteps: Int = 0, editsKept: Bool = false, stackNotKept: Int = 0
    ) {
        self.assetID = assetID
        self.fileName = fileName
        self.outcome = outcome
        self.evidence = evidence
        self.decidedBy = decidedBy
        self.mergedIntoFileName = mergedIntoFileName
        self.historySteps = historySteps
        self.editsKept = editsKept
        self.stackNotKept = stackNotKept
    }

    public var id: AssetID { assetID }
}

public struct LightroomRelinkAcknowledgement: Sendable, Hashable {
    public let sequence: CommandSequence
    public let results: [AssetID: LightroomRelinkResult]
    /// Variants re-created on existing photos (merges), old → new.
    public let mergedVariants: [VariantID: VariantID]
    public let replayed: Bool
    /// One line per original of the window, in the window's order, re-read from the recorded command
    /// results (so a replay returns the same lines).
    public let report: [LightroomRelinkReportLine]

    public init(
        sequence: CommandSequence, results: [AssetID: LightroomRelinkResult], mergedVariants: [VariantID: VariantID], replayed: Bool,
        report: [LightroomRelinkReportLine] = []
    ) {
        self.sequence = sequence
        self.results = results
        self.mergedVariants = mergedVariants
        self.replayed = replayed
        self.report = report
    }

    public func count(_ result: LightroomRelinkResult) -> Int { results.values.filter { $0 == result }.count }
}

/// The history labels of S23c (C23-13).
public enum LightroomRelinkLabels {
    /// The baseline of a variant re-created on an existing photo at relink.
    public static let mergedBaseline = "Imported from Lightroom (merged on relink)"
    /// The re-created head when the offline variant was edited before the relink.
    public static let mergedEdits = "Edits made before relink (merged)"
    /// The Library op label of the tombstones a merge writes.
    public static func mergeOp(count: Int) -> String {
        count == 1 ? "Merge 1 relinked Lightroom photo" : "Merge \(count) relinked Lightroom photos"
    }

    /// The Library undo step of *Remove Imported Photos…* (one Remove from Catalog op).
    public static func removeImported(count: Int, catalogFileName: String) -> String {
        let name = String(catalogFileName.prefix(120))
        return count == 1 ? "Remove 1 photo imported from “\(name)”" : "Remove \(count) photos imported from “\(name)”"
    }
}
