import Foundation
import PhotoContracts
import PhotoDomain

/// CryptoKit SHA-256 of in-memory bytes (recipes, intents), behind ``ContentDigester``.
public struct SHA256ContentDigester: ContentDigester {
    public init() {}

    public func sha256(of data: Data) -> SHA256Digest {
        StreamingSHA256.digest(of: data)
    }
}
