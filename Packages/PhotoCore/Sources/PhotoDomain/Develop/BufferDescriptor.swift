import Foundation

/// The complete descriptor of a reusable image buffer (document 20, "Ownership and
/// interfaces": geometry, storage, color, domain, alpha, provenance and owner). A framework
/// class name is not a color contract; every field here is explicit.
public struct BufferDescriptor: Sendable, Hashable {
    public enum Origin: String, Sendable, Hashable, Codable { case upperLeft }
    public enum PixelStorage: String, Sendable, Hashable, Codable { case rgba16Float }
    public enum Primaries: String, Sendable, Hashable, Codable { case bt2020 }
    public enum WhitePoint: String, Sendable, Hashable, Codable { case d65 }
    public enum Transfer: String, Sendable, Hashable, Codable { case linear }
    public enum ValueRange: String, Sendable, Hashable, Codable { case extended }
    /// Provider-rendered linear RGB: CIRAWFilter output with Apple's default tone rendering
    /// (boost), linear-encoded. It is not scene-referred sensor data (S04 brief 2.4).
    /// `renderedFileLinear` (S19d-1): a rendered (display-referred) JPEG/HEIC/TIFF/PNG file,
    /// linearized through its color profile. It is not scene-referred either.
    /// `providerSceneLinear` (ADR-140 item 3): the scene tap X₀, the provider's output of the same decode configuration
    /// with its tone boost off and gamut mapping off: scene-linear (it equals the `linearSpaceFilter` input, tone v5
    /// RUN-REPORT §1), unclipped, in the same primaries, orientation and pixel grid as the paired render surface. It is a
    /// reconstructible cache and an input of the scene stage only, never a display or export surface.
    public enum Domain: String, Sendable, Hashable, Codable {
        case providerRenderedLinear
        case renderedFileLinear
        case providerSceneLinear
    }
    public enum Alpha: String, Sendable, Hashable, Codable { case opaqueOne }

    /// The valid pixel extent (the whole buffer; `x`, `y` are 0).
    public let width: Int
    public let height: Int
    public let origin: Origin
    public let orientationApplied: Bool
    public let coordinateSpaceVersion: Int
    public let storage: PixelStorage
    public let bytesPerRow: Int
    public let planeCount: Int
    public let primaries: Primaries
    public let whitePoint: WhitePoint
    public let transfer: Transfer
    public let range: ValueRange
    public let domain: Domain
    public let alpha: Alpha
    /// SHA-256 of the decode configuration that produced it.
    public let sourceConfigHash: SHA256Digest
    /// Oriented full-resolution pixels per buffer pixel (1 at 100%; about 2.72 for an R7
    /// fit surface).
    public let resolutionScale: Double
    /// When the buffer covers a region of the oriented full-resolution image: its origin
    /// in full-resolution pixels (0, 0 for whole-image buffers).
    public let regionOriginX: Int
    public let regionOriginY: Int
    public let storageOwner: String

    public init(
        width: Int, height: Int, bytesPerRow: Int, sourceConfigHash: SHA256Digest, resolutionScale: Double,
        regionOriginX: Int = 0, regionOriginY: Int = 0, storageOwner: String, domain: Domain = .providerRenderedLinear
    ) {
        self.width = width
        self.height = height
        origin = .upperLeft
        orientationApplied = true
        coordinateSpaceVersion = 1
        storage = .rgba16Float
        self.bytesPerRow = bytesPerRow
        planeCount = 1
        primaries = .bt2020
        whitePoint = .d65
        transfer = .linear
        range = .extended
        self.domain = domain
        alpha = .opaqueOne
        self.sourceConfigHash = sourceConfigHash
        self.resolutionScale = resolutionScale
        self.regionOriginX = regionOriginX
        self.regionOriginY = regionOriginY
        self.storageOwner = storageOwner
    }

    public var byteCount: Int { bytesPerRow * height }
}
