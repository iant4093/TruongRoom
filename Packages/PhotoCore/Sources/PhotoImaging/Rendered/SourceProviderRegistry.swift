import CoreImage
import Foundation
import PhotoContracts
import PhotoDomain

/// What the render engine needs from a provider beyond the public ``RawProvider`` contract:
/// the fit surface, the lazy or decoded full-resolution image, and the identity its previews
/// are keyed by. The CIRAWFilter adapter and the ImageIO rendered provider both conform.
protocol SurfaceProvider: RawProvider {
    func decodeFit(_ source: RawSourceHandle, config: DecodeConfig, configHash: SHA256Digest, longEdge: Int,
                   ephemeralContext: Bool) throws -> SurfaceLease
    func fullResolutionImage(_ source: RawSourceHandle, config: DecodeConfig) throws -> CIImage
    /// The policy version in rendered-preview cache keys (`RenderedPreviewKey.adapterPolicyVersion`).
    var previewPolicyVersion: Int { get }
    /// The domain of the surfaces this provider fills (buffer descriptors).
    var surfaceDomain: BufferDescriptor.Domain { get }
    /// ADR-147 (F2): whether every render of ``fullResolutionImage(_:config:)`` goes through Core Image in row strips, each
    /// one task in a command buffer of its own: the float surfaces and windows of export
    /// (``MetalRenderContext/renderProviderStrips(_:imageHeight:rect:into:context:)``) and the half surfaces of fit, Develop
    /// and analysis (`isolatedStrips`). True for the rendered provider, whose image is `CGImage`-backed. Measured on Core
    /// Image (macOS 27.0.1): one task over ADR-129's in-memory TIFF/PNG bitmap of about 20 MP and more (16-bit) returns a
    /// copied half of the frame; and several strips of any `CGImage`-backed image (ImageIO's own bitmap too) encoded into
    /// one command buffer arrive with some strips holding the next strip's pixels. False for the RAW adapter: neither was
    /// observed on a `CIRAWFilter` image, and Apple's decoder output depends on the region a render asks for (ADR-102.3,
    /// C6-3), so its renders keep their rectangles and command buffers.
    var rendersFullResolutionInStrips: Bool { get }
}

extension CIRAWFilterProvider: SurfaceProvider {
    var previewPolicyVersion: Int { DecodeConfig.adapterPolicyVersion }
    var surfaceDomain: BufferDescriptor.Domain { .providerRenderedLinear }
    var rendersFullResolutionInStrips: Bool { false }
}

extension ImageIORenderedProvider: SurfaceProvider {
    var previewPolicyVersion: Int { Self.version }
    var surfaceDomain: BufferDescriptor.Domain { .renderedFileLinear }
    var rendersFullResolutionInStrips: Bool { true }
}

/// The one place that decides which provider handles a source (S19 brief section 5.5; ADR-047):
/// by the type ImageIO reads from the file's bytes at inspection, and by the recorded provider
/// identifier afterwards. Callers never test for a format themselves.
///
/// A camera RAW type, and a file ImageIO reads no type from, go to the RAW provider (so a
/// truncated RAW keeps its Tier C "unsupported RAW" state exactly as before). Every other
/// image type goes to the rendered provider, which reports its own unsupported reasons.
final class SourceProviderRegistry: Sendable {
    let raw: CIRAWFilterProvider
    let rendered: ImageIORenderedProvider

    /// `simulation`: S04b's uitest-only decoder-offer simulation of the RAW adapter (nil in production).
    init(renderContext: MetalRenderContext, simulation: DecoderOfferSimulation? = nil) {
        raw = CIRAWFilterProvider(renderContext: renderContext, simulation: simulation)
        rendered = ImageIORenderedProvider(renderContext: renderContext)
    }

    /// Every provider, RAW first. Lookups that know only hashes (the grid thumbnail and the
    /// cached-preview placeholder) try the providers' keys in this order.
    var providers: [any SurfaceProvider] { [raw, rendered] }

    func provider(for kind: SourceKindProbe.Kind) -> any SurfaceProvider {
        switch kind {
        case .rendered: rendered
        case .raw, .unknown: raw
        }
    }

    /// The provider for a file, from the type ImageIO reads (header only).
    func provider(forFileAt url: URL) -> any SurfaceProvider {
        provider(for: SourceKindProbe.kind(of: url))
    }

    /// The provider that produced an inspection or a decode configuration.
    func provider(id: String) -> (any SurfaceProvider)? {
        providers.first { $0.providerID == id }
    }

    /// The provider a recipe's configuration names: the rendered provider for a rendered
    /// recipe, else the RAW provider (a `providerDefault` or pinned camera RAW recipe).
    func provider(for recipeConfig: RecipeProviderConfig) -> any SurfaceProvider {
        recipeConfig.isRendered ? rendered : raw
    }

    func inspect(_ source: RawSourceHandle) -> RawInspection {
        provider(forFileAt: source.url).inspect(source)
    }
}
