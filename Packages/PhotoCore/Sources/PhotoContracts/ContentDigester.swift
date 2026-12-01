import Foundation
import PhotoDomain

/// SHA-256 of in-memory bytes (recipes, intents, metadata). Implemented by PhotoFiles
/// (CryptoKit), so PhotoApplication depends only on this protocol (document 25).
public protocol ContentDigester: Sendable {
    func sha256(of data: Data) -> SHA256Digest
}

/// Reads image metadata through ImageIO (implemented by PhotoImaging). Headers only: it must
/// never decode pixels, cache the image, or run on the main actor (S03 brief section 4).
public protocol SourceMetadataReader: Sendable {
    func readMetadata(at url: URL) -> SourceMetadataResult
}
