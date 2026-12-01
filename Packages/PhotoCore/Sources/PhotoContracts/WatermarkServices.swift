import Foundation
import PhotoDomain

// S21c: the service boundaries of export watermarks (S21 brief sections 4 and 5.1). Files live in
// the app container's Application Support, `TruongRoom/Export/`, shared by every catalog:
//   Watermarks/<id>.trwatermark.json   named specs (WatermarkFileStore)
//   Assets/<sha256>.<png|jpg>          user-chosen images, content-addressed (ExportAssetStore)
// A job never depends on them except for the asset bytes, which it reads by hash and verifies.
// Every `throws` here throws a typed `PhotoError` (no paths in diagnostics).

/// What the header of a user-chosen watermark image declares, read **before** any decode.
public struct ExportAssetHeader: Sendable, Hashable {
    public let format: WatermarkImageReference.Format
    public let width: Int
    public let height: Int
    public let bitDepth: Int
    public let hasAlpha: Bool
    /// An embedded ICC profile (PNG `iCCP`, JPEG APP2 `ICC_PROFILE`). Without one the image is sRGB.
    public let hasICCProfile: Bool
    /// PNG `sRGB` chunk.
    public let declaresSRGB: Bool
    /// JPEG Exif orientation when present (1 = upright).
    public let orientation: Int

    public init(format: WatermarkImageReference.Format, width: Int, height: Int, bitDepth: Int, hasAlpha: Bool, hasICCProfile: Bool,
                declaresSRGB: Bool, orientation: Int) {
        self.format = format
        self.width = width
        self.height = height
        self.bitDepth = bitDepth
        self.hasAlpha = hasAlpha
        self.hasICCProfile = hasICCProfile
        self.declaresSRGB = declaresSRGB
        self.orientation = orientation
    }
}

/// One stored asset.
public struct ExportAssetFacts: Sendable, Hashable {
    public let sha256: String
    public let byteCount: Int
    public let header: ExportAssetHeader

    public init(sha256: String, byteCount: Int, header: ExportAssetHeader) {
        self.sha256 = sha256
        self.byteCount = byteCount
        self.header = header
    }

    /// The reference a spec stores.
    public var reference: WatermarkImageReference {
        WatermarkImageReference(sha256: sha256, width: header.width, height: header.height, format: header.format)
    }
}

/// Judges a candidate image's bytes (PhotoImaging, through PhotoParsers' bounded header reader and
/// ImageIO): the header first (format, size ≤ 64 MP and the working limit), then a decode that must
/// agree with the header. A refusal is a typed `invalidInput` or `unsupportedFormat`.
public protocol ExportAssetInspector: Sendable {
    /// The header only; never decodes pixels. `bytes` may be just the file's first bytes.
    func inspectHeader(_ bytes: Data) throws -> ExportAssetHeader
    /// A full decode at the header's size (called only after ``inspectHeader(_:)`` accepted it).
    func verifyDecodes(_ bytes: Data, header: ExportAssetHeader) throws
}

/// The content-addressed export asset store (PhotoFiles). Imports are checked from the file size
/// and the header before anything is decoded; nothing is ever overwritten; assets are never deleted
/// in Beta 1 (they are small, and a queued job may still need one).
public protocol ExportAssetStore: Sendable {
    /// Copies a user-chosen PNG or JPEG into the store and returns its facts (the same bytes imported
    /// twice give the same asset).
    func importAsset(from url: URL) throws -> ExportAssetFacts
    /// The bytes of an asset, verified against its hash. A missing asset is `sourceUnavailable`;
    /// changed bytes are `integrityFailure`.
    func read(sha256: String) throws -> Data
    func contains(sha256: String) -> Bool
}

/// One entry of the watermark folder: a readable record, or a file that could not be read (listed
/// with its reason and never deleted or rewritten; S21 brief 5.1).
public struct WatermarkFileEntry: Sendable, Hashable, Identifiable {
    public let fileName: String
    public let record: WatermarkRecord?
    public let problem: String?

    public init(fileName: String, record: WatermarkRecord?, problem: String?) {
        self.fileName = fileName
        self.record = record
        self.problem = problem
    }

    public var id: String { fileName }
}

/// Strict decoding and canonical encoding of watermark files (PhotoImaging through PhotoParsers'
/// strict JSON; ≤ 256 KiB; schema 1; a newer schema is refused, never rewritten).
public protocol WatermarkFileCodec: Sendable {
    func decode(_ bytes: Data) throws -> WatermarkRecord
    func encode(_ record: WatermarkRecord) throws -> Data
}

/// The watermark folder (PhotoFiles): atomic writes (temporary file, full sync, exclusive rename or
/// swap, folder sync), listing with unreadable files reported, and deletion of one named file.
public protocol WatermarkFileStore: Sendable {
    func list() throws -> [WatermarkFileEntry]
    func save(_ record: WatermarkRecord) throws
    func delete(id: String) throws
    /// The folder, for Reveal in Finder.
    var folderURL: URL { get }
}
