import Foundation
import PhotoDomain

// S22b: XMP sidecar read on import (S22 brief section 9; WF-21). PhotoApplication reaches the
// parser and classifier (PhotoParsers/PhotoInterchange) and the file system (PhotoFiles) only
// through these contracts; the catalog records the result through ``SidecarReadStore``.

/// A sidecar's bytes, read once through one read-only open (`O_RDONLY | O_NOFOLLOW`), never
/// written. The size, modification time and inode are taken before and after the read and must
/// agree, so a file that changed while it was read is reported, not half-read.
public struct SidecarFileBytes: Sendable, Hashable {
    public let bytes: [UInt8]
    public let sha256: SHA256Digest
    public let byteLength: Int64
    public let modificationNanoseconds: Int64?
    public let inode: UInt64

    public init(bytes: [UInt8], sha256: SHA256Digest, byteLength: Int64, modificationNanoseconds: Int64?, inode: UInt64) {
        self.bytes = bytes
        self.sha256 = sha256
        self.byteLength = byteLength
        self.modificationNanoseconds = modificationNanoseconds
        self.inode = inode
    }
}

/// Why a sidecar file could not be read (the CSV's `error` token, `file.<case>`).
public enum SidecarFileProblem: String, Sendable, Hashable, Codable, CaseIterable {
    /// Larger than the XML limit (8 MiB, document 26); never read past it.
    case tooLarge
    case notRegularFile
    case unreadable
    case changedDuringRead

    public var token: String { "file.\(rawValue)" }
}

public protocol SidecarFileReading: Sendable {
    /// Reads at most `maximumBytes` from a regular file without following a symbolic link.
    /// Throws ``SidecarFileReadError``; never writes, renames or touches the file's metadata.
    func readSidecar(at url: URL, maximumBytes: Int) throws -> SidecarFileBytes
}

public struct SidecarFileReadError: Error, Sendable, Hashable {
    public let problem: SidecarFileProblem

    public init(_ problem: SidecarFileProblem) {
        self.problem = problem
    }
}

/// The sidecar's exact bytes, kept with the variant so a later build can apply what this one
/// defers (lab OQ-12; docs/26:18): zlib-compressed, with the length and SHA-256 of the decoded
/// bytes (the catalog inflates and checks both before storing).
public struct RetainedSidecar: Sendable, Hashable {
    public let compressed: Data
    public let decodedLength: Int
    public let sha256: SHA256Digest

    public init(compressed: Data, decodedLength: Int, sha256: SHA256Digest) {
        self.compressed = compressed
        self.decodedLength = decodedLength
        self.sha256 = sha256
    }
}

/// What one sidecar does to the photo it belongs to (PhotoInterchange computes it).
public struct SidecarAdaptation: Sendable, Hashable {
    /// The report with its lists bounded (``SidecarReadReport/bound()``).
    public let report: SidecarReadReport
    /// The counts of the full lists (the CSV's numbers).
    public let counts: SidecarCounts
    /// The native values for the import-baseline recipe (empty unless the report's outcome
    /// applies develop settings).
    public let delta: PresetRecipeDelta
    public let metadata: SidecarMetadataDecision
    /// Nil when the bytes were not retained (an unreadable file, a file that is not this photo's).
    public let retained: RetainedSidecar?
    /// ADR-101: `crs:LensProfileName` of this photo's own sidecar (report only, and the policy's
    /// "Camera Settings" input); nil when absent.
    public var lightroomLensProfileName: String?

    public init(report: SidecarReadReport, counts: SidecarCounts, delta: PresetRecipeDelta, metadata: SidecarMetadataDecision, retained: RetainedSidecar?) {
        self.report = report
        self.counts = counts
        self.delta = delta
        self.metadata = metadata
        self.retained = retained
    }
}

/// The photo the sidecar belongs to, as the import read it.
public struct SidecarPhotoContext: Sendable, Hashable {
    /// The original's file name (for `crs:RawFileName`), never a path.
    public let originalFileName: String
    public let cameraModel: String?
    /// The EXIF orientation ImageIO read (a differing `tiff:Orientation` is reported, C22-11).
    public let orientation: Int
    /// Keywords the original declares itself (sidecar keywords win; a difference is reported).
    public let embeddedKeywords: [String]
    /// Batch B1-H (orchestrator decision 10): the RAW decoder that renders this photo, when the
    /// import resolved it (the photo's own inspection). Luminance noise reduction applies with
    /// decoder 8 only; without a known decoder it is reported as not applied.
    public let renderingDecoder: String?

    public init(originalFileName: String, cameraModel: String?, orientation: Int, embeddedKeywords: [String] = [], renderingDecoder: String? = nil) {
        self.originalFileName = originalFileName
        self.cameraModel = cameraModel
        self.orientation = orientation
        self.embeddedKeywords = embeddedKeywords
        self.renderingDecoder = renderingDecoder
    }
}

/// Reads one sidecar's bytes into an adaptation (PhotoInterchange's ``SidecarInterchangeAdapter``).
public protocol SidecarInterchangeAdapting: Sendable {
    /// The field table, map and capability set the reports are computed with.
    var identity: String { get }
    /// Never throws: a parse failure is an `unreadable` report with its typed error.
    func adapt(_ file: SidecarFileBytes, sidecarFileName: String, photo: SidecarPhotoContext) -> SidecarAdaptation
    /// The report of a sidecar that could not be read at all (a file problem), or that was found
    /// and deliberately not read (another application's naming, an ambiguous pair).
    func notRead(sidecarFileName: String, problem: SidecarFileProblem?, reason: SidecarNotAppliedReason?) -> SidecarAdaptation
}

/// What the registration of one RAW records about its sidecar, in the same writer transaction
/// (`sidecar_reads`, migration v12; the retained bytes in `retained_interchange` since v13, batch B1-I).
public struct SidecarReadRecord: Sendable, Hashable {
    /// The XMP companion's own import item, when it is in the job (its attach is checked against
    /// ``report``'s hash).
    public let sidecarOrdinal: Int64?
    public let report: SidecarReadReport
    /// Counts taken before the report's lists were bounded.
    public let counts: SidecarCounts
    public let metadata: SidecarMetadataDecision
    public let retained: RetainedSidecar?
    /// The graph version of the registration's recipe bytes (1 for the neutral baseline; the
    /// current graph when a sidecar setting needs an operation graph 1 does not declare).
    public let recipeGraphVersion: UInt32

    public init(
        sidecarOrdinal: Int64?, report: SidecarReadReport, counts: SidecarCounts, metadata: SidecarMetadataDecision, retained: RetainedSidecar?,
        recipeGraphVersion: UInt32 = BaselineRecipe.graphVersion
    ) {
        self.sidecarOrdinal = sidecarOrdinal
        self.report = report
        self.counts = counts
        self.metadata = metadata
        self.retained = retained
        self.recipeGraphVersion = recipeGraphVersion
    }

    /// The history label of the import-baseline revision.
    public var baselineLabel: String {
        report.outcome.appliesDevelopSettings ? SidecarReadRecord.sidecarBaselineLabel : "Import"
    }

    public static let sidecarBaselineLabel = "Imported settings from sidecar"
}

/// A file of the job with a given pair key (S19d's `import_items.pair_key`).
public struct SidecarPairMember: Sendable, Hashable {
    public let ordinal: Int64
    public let relativePath: String
    public let fileClass: ImportFileClass
    public let discoveredSize: Int64
    public let discoveredModificationNanoseconds: Int64?

    public init(ordinal: Int64, relativePath: String, fileClass: ImportFileClass, discoveredSize: Int64, discoveredModificationNanoseconds: Int64?) {
        self.ordinal = ordinal
        self.relativePath = relativePath
        self.fileClass = fileClass
        self.discoveredSize = discoveredSize
        self.discoveredModificationNanoseconds = discoveredModificationNanoseconds
    }
}

/// A variant's retained sidecar bytes (decoded and checked by the catalog).
public struct RetainedSidecarBytes: Sendable, Hashable {
    public let variantID: VariantID
    public let bytes: Data
    public let sha256: SHA256Digest

    public init(variantID: VariantID, bytes: Data, sha256: SHA256Digest) {
        self.variantID = variantID
        self.bytes = bytes
        self.sha256 = sha256
    }
}

/// The catalog side of sidecar reads (PhotoCatalog implements it on schema 12 and later).
public protocol SidecarReadStore: AnyObject, Sendable {
    /// The job's files with one of these pair keys, in ordinal order (at most 64).
    func sidecarPairMembers(job: JobID, pairKeys: [String]) async throws -> [SidecarPairMember]
    /// One window of the job's per-photo sidecar rows, in ordinal order, after `ordinal`.
    func sidecarReportRows(job: JobID, after ordinal: Int64?, limit: Int) async throws -> [(ordinal: Int64, row: SidecarReportRow)]
    /// The summary of every sidecar row of the job (streamed in windows; nil when the job has none).
    func sidecarSummary(job: JobID) async throws -> SidecarImportSummary?
    /// ADR-073: the variants among these whose sidecar stated a lens-correction setting (the lens
    /// defaults batch skips them with ``SidecarLensRule/skipReason``).
    func variantsWithSidecarLensSettings(among variants: [VariantID]) async throws -> Set<VariantID>
    func retainedSidecar(variant: VariantID) async throws -> RetainedSidecarBytes?
}

public enum SidecarLimits {
    /// The XML size limit (document 26: 8 MiB): a larger sidecar is never read past it.
    public static let maximumBytes = 8 << 20
    /// Report rows and pair members read at once (document 26: ≤32 descriptors for batch jobs;
    /// report rows are small value rows, shown in pages).
    public static let reportWindow = 256
    public static let maximumPairMembers = 64
}
