import Foundation
import Metal
import PhotoDomain

/// One source as the RAW provider sees it: a resolved file URL (its security scope is
/// held by the caller for the session), its content identity and the catalog orientation
/// our transform applies (D4-13).
public struct RawSourceHandle: Sendable, Hashable {
    public let url: URL
    public let sourceHash: SHA256Digest
    public let orientation: ExifOrientation
    /// Metadata-declared unoriented size (compared with the provider's native size, C-6).
    public let declaredWidth: Int
    public let declaredHeight: Int
    public let cameraModel: String?
    /// S04b: the decoder the recipe being rendered pins (nil: unpinned, the provider's default
    /// resolves at render time). Every render path builds the handle from the recipe it renders
    /// (``pinned(to:)``), so inspection, materialization, render, histogram, preview builds and
    /// export all resolve the same decoder through ``DecoderSelection``.
    public let decoderPin: DecoderPin?
    /// ADR-101: the built-in lens correction the recipe being rendered records (nil: none recorded — a
    /// recipe written before ADR-101 — so the provider's read-back default decodes, as before). It travels
    /// with the pin: every path that builds the handle from its recipe (``pinned(to:)``) decodes with it.
    public let builtInLensCorrection: Bool?

    public init(url: URL, sourceHash: SHA256Digest, orientation: ExifOrientation, declaredWidth: Int, declaredHeight: Int, cameraModel: String?,
                decoderPin: DecoderPin? = nil, builtInLensCorrection: Bool? = nil) {
        self.url = url
        self.sourceHash = sourceHash
        self.orientation = orientation
        self.declaredWidth = declaredWidth
        self.declaredHeight = declaredHeight
        self.cameraModel = cameraModel
        self.decoderPin = decoderPin
        self.builtInLensCorrection = builtInLensCorrection
    }

    /// The same source rendered for a recipe with this provider configuration (its pin, or none; ADR-101:
    /// its recorded built-in lens correction, or none).
    public func pinned(to providerConfig: RecipeProviderConfig?) -> RawSourceHandle {
        RawSourceHandle(url: url, sourceHash: sourceHash, orientation: orientation, declaredWidth: declaredWidth,
                        declaredHeight: declaredHeight, cameraModel: cameraModel, decoderPin: DecoderPin(providerConfig),
                        builtInLensCorrection: providerConfig?.builtInLensCorrection?.enabled)
    }

    /// The same source without a pin (the provider's default inspection).
    public var unpinned: RawSourceHandle {
        decoderPin == nil && builtInLensCorrection == nil ? self : pinned(to: nil)
    }
}

extension DecoderPin {
    /// The pin of a recipe's provider configuration; nil when unpinned.
    public init?(_ providerConfig: RecipeProviderConfig?) {
        guard let providerConfig, providerConfig.isPinned, let version = providerConfig.decoderVersion else { return nil }
        self.init(providerID: providerConfig.providerID ?? "", decoderVersion: version)
    }
}

/// What to materialize (document 20 `decode(…, resolution, …)`).
public enum DecodeTarget: Sendable, Hashable {
    /// The canonical fit surface: `scale = min(1, longEdge / nativeLongEdge)`, unbanded.
    case fit(longEdge: Int)
    /// Full resolution (scale 1) of `region` (oriented full-resolution pixels), rendered in
    /// `rows`-row bands, bands intersecting `visible` first, cancellable between bands.
    case fullBands(rows: Int, region: PixelRect, visible: PixelRect)
}

/// A materialized GPU surface and its complete descriptor. The texture is immutable once
/// the lease is handed out; storage returns to the system only after every command buffer
/// that referenced it has completed (Metal retains resources a committed buffer uses).
public protocol ImageLease: AnyObject, Sendable {
    var descriptor: BufferDescriptor { get }
    var texture: any MTLTexture { get }
}

/// The RAW provider boundary (document 20; S04 brief section 2). Both calls block and run
/// only on the imaging heavy lane, one at a time; framework decoder objects never leave it.
public protocol RawProvider: Sendable {
    var providerID: String { get }

    /// Identity, sizes, orientation, decoder versions, every control's read-back default
    /// and decodability. Tier C sources return `.unsupported`, never an error or a black frame.
    /// It ignores `source.decoderPin` (it is the default inspection).
    func inspect(_ source: RawSourceHandle) -> RawInspection

    /// S04b: the same inspection with `decoderVersion` selected **first** on a fresh instance (it
    /// can reset controls), then everything read back with it. Nil when the provider does not
    /// offer that version for the file, when the read-back of the decoder version differs from
    /// it, or when the file does not decode with it. The result's `defaultDecoderVersion` stays
    /// the provider's default; its `readBackDecoderVersion` is `decoderVersion`.
    func inspect(_ source: RawSourceHandle, decoderVersion: String) -> RawInspection?

    /// Materializes `target` with every control set explicitly to `config`. Throws
    /// `unsupportedFormat` for an empty output and `cancelled` between bands.
    func decode(
        _ source: RawSourceHandle, config: DecodeConfig, configHash: SHA256Digest, target: DecodeTarget,
        isCancelled: @Sendable () -> Bool
    ) throws -> any ImageLease
}

extension RawProvider {
    /// A provider with a single decoder per file (test doubles, the rendered-file provider):
    /// only its default can be selected.
    public func inspect(_ source: RawSourceHandle, decoderVersion: String) -> RawInspection? {
        let inspection = inspect(source)
        guard inspection.decodability.isDecodable, inspection.defaultDecoderVersion == decoderVersion else { return nil }
        return inspection
    }
}
