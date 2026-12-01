import Foundation
import PhotoDomain

/// The identity of one display-referred rendered preview on disk (D4-5, D4-14; documents
/// 04/20/34). The resolved decoder and configuration are a function of the source bytes,
/// the OS RAW identity and S04's fixed adapter policy, so those three stand in for them and
/// a lookup never needs a RAW inspection (the grid and "Cached preview" use it).
///
/// Assumption (accepted by the orchestrator, to be recorded in document 20): the provider's
/// default decoder for a file changes only with an OS update (captured by `osRawIdentity`).
/// If Apple ever changes it otherwise (for example through downloaded RAW resources), a
/// cached preview could show the previous decoder until the OS identity changes.
public struct RenderedPreviewKey: Sendable, Hashable {
    public static let formatVersion = 1
    /// 8-bit Display P3 HEIC, SDR.
    public static let displayIntent = "displayP3-8bit-sdr"

    public let catalogID: CatalogID?
    public let sourceHash: SHA256Digest
    public let recipeHash: SHA256Digest
    public let osRawIdentity: String
    public let providerID: String
    public let adapterPolicyVersion: Int
    public let graphVersion: UInt32
    /// `PhotoImagingKernels.kernelVersion` (B1-A review item 10): a changed kernel never serves a
    /// preview rendered by the previous one.
    public let kernelVersion: Int
    public let longEdge: Int

    public init(catalogID: CatalogID?, sourceHash: SHA256Digest, recipeHash: SHA256Digest, osRawIdentity: String,
                providerID: String, adapterPolicyVersion: Int, graphVersion: UInt32, kernelVersion: Int, longEdge: Int) {
        self.catalogID = catalogID
        self.sourceHash = sourceHash
        self.recipeHash = recipeHash
        self.osRawIdentity = osRawIdentity
        self.providerID = providerID
        self.adapterPolicyVersion = adapterPolicyVersion
        self.graphVersion = graphVersion
        self.kernelVersion = kernelVersion
        self.longEdge = longEdge
    }

    /// The canonical text hashed into the file name (never contains a path or a file name).
    public var canonicalText: String {
        [
            "previews-v\(Self.formatVersion)", sourceHash.hex, recipeHash.hex, osRawIdentity, providerID,
            "policy\(adapterPolicyVersion)", "graph\(graphVersion)", "kernel\(kernelVersion)", Self.displayIntent, "\(longEdge)",
        ].joined(separator: "|")
    }
}

/// The bounded, reconstructible rendered-preview disk cache (5 GiB LRU in the app's Caches
/// directory). Never authoritative; a corrupt entry is deleted and re-rendered.
public protocol RenderedPreviewCache: Sendable {
    var quotaBytes: Int64 { get }
    func contains(_ key: RenderedPreviewKey) -> Bool
    /// The entry's bytes, touching its LRU time; nil on a miss.
    func read(_ key: RenderedPreviewKey) -> Data?
    /// Deletes an entry that failed to decode.
    func discard(_ key: RenderedPreviewKey)
    /// Atomic write (temporary file, then rename) on the utility writer; returns false
    /// when the writer was busy and the write was dropped.
    @discardableResult
    func write(_ data: Data, for key: RenderedPreviewKey) -> Bool
    /// Bytes currently on disk (after the bounded launch scan).
    func currentBytes() -> Int64
}
