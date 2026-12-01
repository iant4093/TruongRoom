import Foundation
import PhotoDomain

/// Contracts of S23c (S23 brief sections 10 and 11; ADR-050.3, ADR-054.2, ADR-057; migration v14):
/// reading Lightroom's previews and Smart Previews next to a catalog, keeping them for offline
/// originals, relinking offline originals later (duplicates become new variants), and the reads
/// behind *Remove Imported Photos…*. PhotoFiles reads the side files (read-only, bounded),
/// PhotoCatalog opens the staged `previews.db` with the ADR-057 hardening and writes our catalog,
/// PhotoInterchange validates the bytes through PhotoParsers, PhotoImaging checks that a Smart
/// Preview decodes, and PhotoApplication orchestrates. Nothing here writes to a Lightroom file.

// MARK: Lightroom side files

/// A private copy of `<catalog> Previews.lrdata/previews.db` inside the import's staging folder,
/// hashed before and after the copy like the catalog itself.
public struct LightroomStagedPreviews: Sendable, Hashable {
    public let databaseURL: URL
    public let byteLength: Int64
    public let sha256: SHA256Digest

    public init(databaseURL: URL, byteLength: Int64, sha256: SHA256Digest) {
        self.databaseURL = databaseURL
        self.byteLength = byteLength
        self.sha256 = sha256
    }
}

/// Why the Lightroom previews of a catalog are not used (reported once per import).
public enum LightroomPreviewsUnavailable: Error, Sendable, Hashable, Codable {
    /// No `Previews.lrdata` folder or no `previews.db` in it.
    case absent
    /// `previews.db` has a non-empty write-ahead log or a rollback journal: Lightroom may be
    /// running; the previews are skipped rather than read stale (the catalog's own rule).
    case busy
    /// Not a regular file, not SQLite, too large, or it changed while it was copied.
    case unreadable
    /// The staging volume has less free space than the copy needs: its size plus the catalog copy's margin
    /// (pre-build review, batch B1-I; follow-up round 2, item 4). `neededBytes` is that total.
    case insufficientSpace(neededBytes: Int64)
}

/// Read-only access to the files next to a Lightroom catalog (implemented by PhotoFiles). Every
/// file is opened `O_RDONLY | O_NOFOLLOW`, checked to be a regular file and read with a size
/// bound; relative paths come from ``LightroomMediaPaths`` and are refused if unsafe. The only
/// file created is the staged `previews.db` copy (exclusive create inside `stagedFolder`).
public protocol LightroomMediaFiles: Sendable {
    /// Copies `previews.db` into `stagedFolder` (which the import owns) when it exists and is
    /// quiescent. `.failure` names why the previews are not used; never throws for those.
    func stagePreviewsDatabase(
        catalogFolder: URL, catalogFileName: String, into stagedFolder: URL, isCancelled: @escaping @Sendable () -> Bool
    ) throws -> Result<LightroomStagedPreviews, LightroomPreviewsUnavailable>

    /// One preview level file (≤ ``LightroomMediaFormats/maximumPreviewBytes``). `relativePath` is
    /// inside the Previews folder. Throws `sourceUnavailable` when absent.
    func readPreviewLevel(catalogFolder: URL, catalogFileName: String, relativePath: String) throws -> Data

    /// One Smart Preview (≤ ``LightroomMediaFormats/maximumSmartPreviewBytes``), or nil when the
    /// file is not there. `relativePath` is inside the Smart Previews folder.
    func readSmartPreview(catalogFolder: URL, catalogFileName: String, relativePath: String) throws -> Data?

    /// Whether `<catalog> Smart Previews.lrdata` exists (a `stat`).
    func hasSmartPreviewsFolder(catalogFolder: URL, catalogFileName: String) -> Bool

    /// Removes the staged `previews.db` (and the `-shm`/`-wal` SQLite may have made next to it).
    func removeStagedPreviews(_ staged: LightroomStagedPreviews)
}

/// Opens a staged `previews.db` (implemented by PhotoCatalog/LightroomSource, ADR-057).
public protocol LightroomPreviewsDatabaseFactory: Sendable {
    /// Read-only, hardened (defensive mode, length limit, `trusted_schema=OFF`, `query_only`), the
    /// `immutable` URI; refuses a database without the observed tables and columns
    /// (`unsupportedFormat`).
    func open(_ staged: LightroomStagedPreviews) throws -> any LightroomPreviewsDatabase
}

/// A read-only, bounded view of one staged `previews.db`. Blocking: call it on a worker.
public protocol LightroomPreviewsDatabase: Sendable {
    /// The cache entry and pyramid levels of each image (`ImageCacheEntry.imageId` =
    /// `Adobe_images.id_local`), at most 32 images per call, at most 16 levels each. Images without
    /// an entry are absent from the result; a malformed row is skipped (never guessed).
    func entries(imageIDs: [Int64]) throws -> [Int64: LightroomPreviewEntryRecord]
    func close()
}

/// Validates kept media (implemented by PhotoInterchange over PhotoParsers' bounded readers).
public protocol LightroomMediaValidating: Sendable {
    /// Artifact codecs (`lr-preview-jpeg` v1, `lr-smart-preview-dng` v1) for the artifact store.
    var previewCodec: any ArtifactFormatCodec { get }
    var smartPreviewCodec: any ArtifactFormatCodec { get }
    /// A preview level file: a whole plain JPEG whose long side equals the level's.
    func previewFacts(_ bytes: Data, expectedLongEdge: Int?) throws -> LightroomMediaFacts
    /// A Smart Preview: a DNG whose main image is at most 2560 px.
    func smartPreviewFacts(_ bytes: Data) throws -> LightroomMediaFacts
}

/// E-SP per file (S23 brief section 11): whether the platform RAW decoder renders a staged Smart
/// Preview (implemented by PhotoImaging/RAW with CIRAWFilter). A Smart Preview that does not
/// decode is not kept: the report says "Smart Preview present but not usable".
public protocol SmartPreviewDecodeCheck: Sendable {
    /// The decoded size, or nil when the decoder does not render the file. Bounded: the file is a
    /// ≤ 2560 px DNG; only its properties and a draft-size output extent are read.
    func decodedSize(of url: URL) -> (width: Int, height: Int)?
}

// MARK: Relink and removal (PhotoCatalog; migration v14)

/// What a relink needs from the catalog, and the relink commit. Every write is one writer
/// transaction through the S05 command ledger (a retried command ID with the same intent returns
/// its recorded result).
public protocol LightroomRelinkStore: AnyObject, Sendable {
    /// Every Lightroom root that has (or had) offline originals, newest import first.
    func lightroomOfflineRoots() async throws -> [LightroomOfflineRootSummary]

    /// One root's offline originals (state `offline`), in asset order after `after`, at most
    /// `limit` (≤ 500).
    func lightroomOfflineOriginals(root: LightroomRootRowID, after: AssetID?, limit: Int) async throws -> [LightroomOfflineOriginal]

    /// One asset's offline original, or nil when it is not an offline Lightroom original.
    func lightroomOfflineOriginal(asset: AssetID) async throws -> LightroomOfflineOriginal?
    /// Batch B1-I: how many imported Lightroom photos of these assets have settings waiting for their original
    /// (``LightroomPhotoReport/waitsForOriginal``). A relink does not apply them (S23d); the sheet says so.
    func lightroomSettingsWaitingCount(assets: [AssetID]) async throws -> Int

    /// A catalogued asset other than `excluding` whose content hash is `sourceHash` (a merge,
    /// ADR-050.3), and whether `locationKey` is already some asset's location (and whose).
    func lightroomRelinkTarget(
        sourceHash: SHA256Digest, locationKey: SHA256Digest, excluding: AssetID
    ) async throws -> LightroomRelinkTargetFacts

    /// One relink window (≤ 32 originals): each still-offline original is relinked, or merged into
    /// the catalogued asset with the same bytes (its live variants re-created there with re-encoded
    /// recipes and its own tombstoned, C23-13). All or nothing. Barrier LR3 inside the
    /// transaction before COMMIT, LR4 after it (UI-test and host launches only).
    func commitLightroomRelink(_ window: LightroomRelinkWindow) async throws -> LightroomRelinkAcknowledgement

    /// The live (not removed) variants this import created, including variants re-created by a
    /// merge from them, in Lightroom `id_local` order: what *Remove Imported Photos…* removes.
    func lightroomImportLiveVariants(importID: LightroomImportID) async throws -> [VariantID]
}

public struct LightroomRelinkTargetFacts: Sendable, Hashable {
    /// The asset a merge would go to, with its original's file name.
    public let mergeInto: AssetID?
    public let mergeFileName: String?
    /// The file is already the primary or secondary location of this asset.
    public let locationOwner: AssetID?
    /// That location's asset has a different content hash (the file changed since it was imported).
    public let locationOwnerDiffers: Bool

    public init(mergeInto: AssetID?, mergeFileName: String?, locationOwner: AssetID?, locationOwnerDiffers: Bool) {
        self.mergeInto = mergeInto
        self.mergeFileName = mergeFileName
        self.locationOwner = locationOwner
        self.locationOwnerDiffers = locationOwnerDiffers
    }

    public static let none = LightroomRelinkTargetFacts(mergeInto: nil, mergeFileName: nil, locationOwner: nil, locationOwnerDiffers: false)
}

// MARK: The import source (S23b) gains media and full-history reads

/// S23c reads of the GRDB import source. A separate protocol, so S23b's source fakes keep
/// conforming to ``LightroomCatalogImportSource`` unchanged: the coordinator asks
/// `source as? any LightroomCatalogMediaSource` and, without it, keeps no media and no history
/// settings (and says so in the report).
public protocol LightroomCatalogMediaSource: LightroomCatalogImportSource {
    /// Each image's master file `id_global` and whether `AgDNGProxyInfo` names it (≤ 32 images).
    func lightroomMediaFacts(images: [Int64]) throws -> [Int64: LightroomImageMediaFacts]
    /// The S23b page; with `keepingHistorySettings`, each readable history step also carries its
    /// settings text in Lightroom's framing (the page's byte budget already counts those bytes).
    func importPage(
        pass: LightroomPhotoPass, after idLocal: Int64, limit: Int, byteBudget: Int, keepingHistorySettings: Bool
    ) throws -> [LightroomPhotoImportRecord]
}
