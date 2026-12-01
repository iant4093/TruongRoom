import CoreImage
import Foundation
import PhotoContracts
import PhotoDomain

// ADR-140 item 3 (packet P3a): the scene tap X₀ in the provider and the fit cache.
// Plan: TestWork/tone-slice-plan-2026-11-14/PLAN.md §5.

/// The scene tap's decode configuration for one render configuration (ADR-140 item 3; plan §5.1, §5.5): the recipe's
/// own resolved ``DecodeConfig`` with `boostAmount` 0 and gamut mapping off (``DecodeConfig/sceneTap``), its own hash
/// (the configuration's bytes carry ``DecodeConfig/sceneTapToken``) and the render configuration it pairs with.
///
/// X₀ is a **reconstructible cache**, never authoritative storage: it is decoded again from the original whenever it is
/// not cached. It never receives the camera look (it is a provider output; the look is a graph stage on y₀ only).
public struct SceneTapConfiguration: Sendable, Hashable {
    /// The scene-tap configuration (``DecodeConfig/isSceneTap``).
    public let config: DecodeConfig
    /// SHA-256 of `config.encoded()`: the scene surface's cache key and descriptor hash.
    public let hash: SHA256Digest
    /// The hash of the render configuration this scene tap pairs with (y₀'s).
    public let renderConfigHash: SHA256Digest

    /// The identity a scene-stage input carries (``SceneStageInput/identity``) and export provenance records (plan §5.5):
    /// the decode identity (provider, decoder, its selection, OS RAW identity, the whole configuration through its
    /// hash) plus ``DecodeConfig/sceneTapToken``.
    public var identity: String {
        "\(config.providerID)/decoder-\(config.decoderVersion)-\(config.decoderSelection)/os-\(config.osRawIdentity)/config-\(hash.hex)/\(DecodeConfig.sceneTapToken)"
    }
}

/// The scene tap's derivation and cache keys.
public enum SceneTap {
    /// The descriptor owner of every scene-tap surface.
    static let storageOwner = "PhotoImaging.SceneTap"

    /// The scene-tap configuration of the render configuration `config` (hash `configHash`), nil when the source has
    /// no scene data (``DecodeConfig/sceneTap``: a rendered file, another decoder than 8, a provider without the
    /// controls). The scene stage then takes its labelled oracle form (ADR-140 item 3), never a silent skip.
    public static func configuration(for config: DecodeConfig, configHash: SHA256Digest, digester: any ContentDigester)
        -> SceneTapConfiguration? {
        guard !config.isSceneTap, let scene = config.sceneTap, let bytes = try? scene.encoded() else { return nil }
        return SceneTapConfiguration(config: scene, hash: digester.sha256(of: bytes), renderConfigHash: configHash)
    }

    /// The fit-cache key of the scene surface of `source`: the render key's source and orientation with the scene
    /// configuration's hash (plan §2.1: a separate key in the shared LRU).
    static func cacheKey(_ source: RawSourceHandle, scene: SceneTapConfiguration) -> MaterializedPreviewCache.Key {
        MaterializedPreviewCache.Key(sourceHash: source.sourceHash, orientation: source.orientation.rawValue, configHash: scene.hash)
    }

    /// The fit-cache key of the render surface the scene surface pairs with.
    static func renderKey(_ source: RawSourceHandle, scene: SceneTapConfiguration) -> MaterializedPreviewCache.Key {
        MaterializedPreviewCache.Key(sourceHash: source.sourceHash, orientation: source.orientation.rawValue, configHash: scene.renderConfigHash)
    }

    /// Export provenance of an item whose scene stage rendered with the scene tap (plan §5.5): ``DecodeConfig/sceneTapToken``.
    public static let provenanceSceneTap = DecodeConfig.sceneTapToken
    /// Export provenance of an item whose scene stage rendered its labelled oracle form (no scene data, plan §5.3).
    public static let provenanceOracle = "sceneStage/oracle"

    /// The scene-stage input of a scene surface (float32 for export, half for the refinement's 2× fit pair) read through an
    /// `RGBAf` Core Image context (export and the refinement's graph context): `hi` is the surface itself and `lo` nil.
    /// Such a context samples an `rgba32Float` texture at float32 (a 64 × 64 probe on the reference Mac, 2026-11-15: 12,288
    /// of 12,288 values exact), so `hi + lo` is X₀ exactly, as the pair hi = half(v), lo = v − hi carries it
    /// (ADR140SceneExportPlumbingTests checks the two give bit-identical stage outputs in the export context).
    static func floatInput(_ image: CIImage, scene: SceneTapConfiguration) -> SceneStageInput {
        SceneStageInput(hi: image, lo: nil, identity: scene.identity)
    }

    /// `lease` labelled as a scene-tap surface: owner ``storageOwner`` and domain
    /// ``BufferDescriptor/Domain/providerSceneLinear`` (every other descriptor field kept).
    static func relabelled(_ lease: SurfaceLease) -> SurfaceLease {
        let d = lease.descriptor
        let descriptor = BufferDescriptor(
            width: d.width, height: d.height, bytesPerRow: d.bytesPerRow, sourceConfigHash: d.sourceConfigHash,
            resolutionScale: d.resolutionScale, regionOriginX: d.regionOriginX, regionOriginY: d.regionOriginY,
            storageOwner: storageOwner, domain: .providerSceneLinear
        )
        return SurfaceLease(texture: lease.texture, descriptor: descriptor, fullWidth: lease.fullWidth, fullHeight: lease.fullHeight)
    }
}

/// A provider that can (or explicitly cannot) produce the scene tap. Both providers conform: the CIRAWFilter adapter
/// decodes X₀ with the scene-tap configuration through its ordinary oriented, scaled output path (so X₀ is registered
/// with y₀ by construction); the rendered-file provider has no scene data and returns nil from every call.
protocol SceneTapSource: SurfaceProvider {
    /// X₀ at the fit scale of y₀ (`longEdge`, the same scale rule as ``SurfaceProvider/decodeFit``), or nil without
    /// scene data. Heavy lane only.
    func decodeSceneTapFit(_ source: RawSourceHandle, scene: SceneTapConfiguration, longEdge: Int, ephemeralContext: Bool) throws
        -> SurfaceLease?
    /// X₀ for any decode target (full-resolution bands like y₀'s), or nil without scene data. Heavy lane only.
    func decodeSceneTap(_ source: RawSourceHandle, scene: SceneTapConfiguration, target: DecodeTarget,
                        isCancelled: @Sendable () -> Bool) throws -> SurfaceLease?
    /// The oriented full-resolution X₀ image (lazy, like ``SurfaceProvider/fullResolutionImage``), for the whole-frame
    /// export decode; nil without scene data.
    func sceneTapFullResolutionImage(_ source: RawSourceHandle, scene: SceneTapConfiguration) throws -> CIImage?
}

extension SurfaceProvider {
    /// This provider as a scene-tap source (both providers are; nil only for a test double that is not).
    var sceneTapSource: (any SceneTapSource)? { self as? any SceneTapSource }
}
