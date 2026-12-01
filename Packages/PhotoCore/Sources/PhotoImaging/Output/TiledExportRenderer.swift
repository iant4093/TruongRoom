import CoreGraphics
import CoreImage
import Foundation
import Metal
import PhotoContracts
import PhotoDomain

// ADR-102 (user, 2026-10-24): the tiled full-resolution export path (`ExportRenderPath.tiled`; the
// design and its measured limits are in PhotoDomain's `ExportTiledPath`). Whole-frame stays the
// reference and is taken whenever it fits (`ExportRenderPlanner`); this path exists for sources
// whose whole-frame render cannot fit the item budget (ADR-106: 12 GiB) or a 16,384 px Metal surface.

/// Where a tiled render's source pixels come from: an image of the **whole** frame's extent whose
/// pixels inside a requested window are the provider's.
protocol ExportWindowSource: AnyObject {
    /// The oriented source size (top-down pixels).
    var width: Int { get }
    var height: Int { get }
    /// A source image (Core Image coordinates, extent the whole frame at the origin) whose pixels
    /// inside `window` (top-down) are the provider's; outside it, the window's edge pixels repeated
    /// (never read for an output pixel: the window holds the region of interest of what is rendered).
    func image(covering window: PixelRect) throws -> CIImage
    /// Windows rendered so far, and the milliseconds spent rendering them.
    var windowsRendered: Int { get }
    var windowMilliseconds: Double { get }
    /// Empties every texture the source holds (also on cancel or error).
    func release()
    /// ADR-140 (packet P3b-2): the scene tap X₀ registered with `image`, the image the last ``image(covering:)`` returned
    /// (its window of X₀, cut at the same rectangle and placed the same way); nil for any other image (the region-of-interest
    /// walk's proxy, which a pointwise scene stage reads at the same rectangle in either form) or when the item has no
    /// scene tap.
    func sceneInput(for image: CIImage) -> SceneStageInput?
}

/// ADR-140 (packet P3b-2): the scene tap X₀ of a tiled export: the scene provider image (production windows, rendered at
/// y₀'s window rectangles through the item's provider context) or a whole-frame X₀ surface (the identity qualification's
/// windows, copied like y₀'s).
struct TiledSceneSource {
    let image: CIImage?
    let surface: (any MTLTexture)?
    let configuration: SceneTapConfiguration
}

/// The last window a source returned and its X₀ window (``ExportWindowSource/sceneInput(for:)``).
private struct LastSceneWindow {
    let image: CIImage
    let scene: SceneStageInput
}

/// The production window source: the one provider image of the item (one configured provider at
/// scale 1), each window rendered through **one** short-lived provider context for the whole item
/// (so the RAW's data is unpacked once and cached by Core Image across windows) into a float32
/// window texture tagged extended linear Rec.2020, exactly as the whole-frame path renders its
/// surface (same context options, same precision, same destination color space, unclamped).
final class ProviderWindowSource: ExportWindowSource {
    let width: Int
    let height: Int
    private let full: CIImage
    private let renderContext: MetalRenderContext
    private let providerContext: CIContext
    private var textures: [SIMD2<Int>: any MTLTexture] = [:]
    private(set) var windowsRendered = 0
    private(set) var windowMilliseconds = 0.0
    /// Bytes of window textures allocated (the item's GPU accounting).
    private(set) var allocatedBytes = 0
    /// ADR-140: the scene tap's provider image (same extent) and configuration; its windows go to `sceneTextures`.
    private let scene: (image: CIImage, configuration: SceneTapConfiguration)?
    private var sceneTextures: [SIMD2<Int>: any MTLTexture] = [:]
    private var last: LastSceneWindow?
    /// ADR-147 (F2): each window is rendered in row strips (the provider's ``SurfaceProvider/rendersFullResolutionInStrips``).
    private let inStrips: Bool

    init(full: CIImage, renderContext: MetalRenderContext, providerContext: CIContext, scene: (image: CIImage, configuration: SceneTapConfiguration)? = nil,
         inStrips: Bool = false) {
        self.full = full
        self.inStrips = inStrips
        width = Int(full.extent.width)
        height = Int(full.extent.height)
        self.renderContext = renderContext
        self.providerContext = providerContext
        self.scene = scene
    }

    func image(covering window: PixelRect) throws -> CIImage {
        let texture = try windowTexture(window, in: &textures)
        let sceneTexture = try scene.map { _ in try windowTexture(window, in: &sceneTextures) }
        let started = MetalRenderContext.now()
        try autoreleasepool {
            try renderContext.renderProviderWindow(full, imageHeight: height, window: window, into: texture, context: providerContext, inStrips: inStrips)
            // ADR-140: X₀ of the same rectangle, through the same provider context.
            if let scene, let sceneTexture {
                try renderContext.renderProviderWindow(scene.image, imageHeight: height, window: window, into: sceneTexture, context: providerContext,
                                                       inStrips: inStrips)
            }
        }
        windowsRendered += 1
        windowMilliseconds += (MetalRenderContext.now() - started) * 1000
        let image = ExportWindows.placed(renderContext.topDownImage(texture), window: window, imageWidth: width, imageHeight: height)
        last = nil
        if let scene, let sceneTexture {
            let placed = ExportWindows.placed(renderContext.topDownImage(sceneTexture), window: window, imageWidth: width, imageHeight: height)
            last = LastSceneWindow(image: image, scene: SceneTap.floatInput(placed, scene: scene.configuration))
        }
        return image
    }

    func sceneInput(for image: CIImage) -> SceneStageInput? {
        guard let last, last.image === image else { return nil }
        return last.scene
    }

    private func windowTexture(_ window: PixelRect, in store: inout [SIMD2<Int>: any MTLTexture]) throws -> any MTLTexture {
        let key = SIMD2(window.width, window.height)
        if let existing = store[key] { return existing }
        // At most a few sizes (first, middle and last bands; the last column): drop the others first.
        if store.count >= 4 {
            for texture in store.values { _ = texture.setPurgeableState(.empty) }
            store.removeAll()
            last = nil
        }
        let texture = try renderContext.makeFloatTexture(width: window.width, height: window.height)
        store[key] = texture
        allocatedBytes += window.width * window.height * 16
        return texture
    }

    func release() {
        for texture in textures.values { _ = texture.setPurgeableState(.empty) }
        textures.removeAll()
        for texture in sceneTextures.values { _ = texture.setPurgeableState(.empty) }
        sceneTextures.removeAll()
        last = nil
    }
}

/// The identity qualification's window source (ADR-102.3): windows copied out of a whole-frame
/// provider surface (one render, exactly the whole-frame path's), so a tiled render from it must
/// equal the whole-frame render bit for bit. Never used by a production export.
final class SurfaceWindowSource: ExportWindowSource {
    let width: Int
    let height: Int
    private let surface: any MTLTexture
    private let renderContext: MetalRenderContext
    private var textures: [SIMD2<Int>: any MTLTexture] = [:]
    private(set) var windowsRendered = 0
    private(set) var windowMilliseconds = 0.0
    /// ADR-140: the whole-frame X₀ surface (same size) and its configuration; its windows go to `sceneTextures`.
    private let scene: (surface: any MTLTexture, configuration: SceneTapConfiguration)?
    private var sceneTextures: [SIMD2<Int>: any MTLTexture] = [:]
    private var last: LastSceneWindow?

    init(surface: any MTLTexture, renderContext: MetalRenderContext, scene: (surface: any MTLTexture, configuration: SceneTapConfiguration)? = nil) {
        self.surface = surface
        width = surface.width
        height = surface.height
        self.renderContext = renderContext
        self.scene = scene
    }

    func image(covering window: PixelRect) throws -> CIImage {
        let texture = try copy(window, of: surface, into: &textures)
        windowsRendered += 1
        let image = ExportWindows.placed(renderContext.topDownImage(texture), window: window, imageWidth: width, imageHeight: height)
        last = nil
        if let scene {
            // ADR-140: X₀'s window of the same rectangle.
            let sceneTexture = try copy(window, of: scene.surface, into: &sceneTextures)
            let placed = ExportWindows.placed(renderContext.topDownImage(sceneTexture), window: window, imageWidth: width, imageHeight: height)
            last = LastSceneWindow(image: image, scene: SceneTap.floatInput(placed, scene: scene.configuration))
        }
        return image
    }

    func sceneInput(for image: CIImage) -> SceneStageInput? {
        guard let last, last.image === image else { return nil }
        return last.scene
    }

    private func copy(_ window: PixelRect, of source: any MTLTexture, into store: inout [SIMD2<Int>: any MTLTexture]) throws -> any MTLTexture {
        let key = SIMD2(window.width, window.height)
        let texture: any MTLTexture
        if let existing = store[key] {
            texture = existing
        } else {
            texture = try renderContext.makeFloatTexture(width: window.width, height: window.height)
            store[key] = texture
        }
        guard let buffer = renderContext.queue.makeCommandBuffer(), let blit = buffer.makeBlitCommandEncoder() else {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "could not copy a surface window")
        }
        blit.copy(from: source, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: window.x, y: window.y, z: 0),
                  sourceSize: MTLSize(width: window.width, height: window.height, depth: 1), to: texture, destinationSlice: 0,
                  destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        blit.endEncoding()
        buffer.commit()
        buffer.waitUntilCompleted()
        return texture
    }

    func release() {
        for texture in textures.values { _ = texture.setPurgeableState(.empty) }
        textures.removeAll()
        for texture in sceneTextures.values { _ = texture.setPurgeableState(.empty) }
        sceneTextures.removeAll()
        last = nil
    }
}

/// Window geometry of the tiled path (pure apart from Core Image's region-of-interest walk).
enum ExportWindows {
    /// A window image (top-down texture image, extent at the origin) placed at its position in the
    /// whole frame, clamped beyond its edges and cropped to the whole frame: every operator then sees
    /// the whole frame's extent (its mirror and box borders are the real image border).
    static func placed(_ windowImage: CIImage, window: PixelRect, imageWidth: Int, imageHeight: Int) -> CIImage {
        let offset = CGAffineTransform(translationX: CGFloat(window.x), y: CGFloat(imageHeight - window.maxY))
        return windowImage.transformed(by: offset).clampedToExtent()
            .cropped(to: CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight))
    }

    /// The Core Image rectangle of top-down pixels `rect` in an image `imageHeight` rows tall.
    static func ciRect(_ rect: PixelRect, imageHeight: Int) -> CGRect {
        CGRect(x: rect.x, y: imageHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    /// The top-down pixel rectangle covering Core Image rectangle `rect` (outward rounding).
    static func pixelRect(_ rect: CGRect, imageHeight: Int) -> PixelRect? {
        guard !rect.isNull, !rect.isInfinite, !rect.isEmpty, rect.width.isFinite, rect.height.isFinite else { return nil }
        let x0 = Int(rect.minX.rounded(.down)), x1 = Int(rect.maxX.rounded(.up))
        let y0 = imageHeight - Int(rect.maxY.rounded(.up)), y1 = imageHeight - Int(rect.minY.rounded(.down))
        return PixelRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    /// A 1 × 1 float image (mid gray, opaque) for the region-of-interest walk.
    static func proxyPixel() -> CIImage {
        var pixel: [Float] = [0.18, 0.18, 0.18, 1]
        let data = Data(bytes: &pixel, count: 16)
        return CIImage(bitmapData: data, bytesPerRow: 16, size: CGSize(width: 1, height: 1), format: .RGBAf, colorSpace: WorkingSpaces.linearRec2020)
    }

    static func union(_ a: PixelRect, _ b: PixelRect) -> PixelRect {
        let x0 = min(a.x, b.x), y0 = min(a.y, b.y)
        return PixelRect(x: x0, y: y0, width: max(a.maxX, b.maxX) - x0, height: max(a.maxY, b.maxY) - y0)
    }

    /// Consecutive tiles of a band that share one window: a tile joins the current group while the
    /// union of the windows stays within ``ExportTiledPath/maximumWindowPixels`` and one texture.
    static func groups(_ windows: [PixelRect], maximumPixels: Int = ExportTiledPath.maximumWindowPixels)
        -> [(window: PixelRect, members: [Int])] {
        var result: [(window: PixelRect, members: [Int])] = []
        for (index, window) in windows.enumerated() {
            if let last = result.last {
                let joined = union(last.window, window)
                if joined.width <= ExportLimits.maximumDimension, joined.height <= ExportLimits.maximumDimension,
                   joined.width * joined.height <= maximumPixels {
                    result[result.count - 1] = (joined, last.members + [index])
                    continue
                }
            }
            result.append((window, [index]))
        }
        return result
    }

    static func expanded(_ rect: PixelRect, by halo: Int) -> PixelRect {
        PixelRect(x: rect.x - halo, y: rect.y - halo, width: rect.width + 2 * halo, height: rect.height + 2 * halo)
    }

    /// The source window an output rectangle `tile` needs: the region of interest Core Image's own
    /// walk of `graph` reports for the source (the kernels' ROI callbacks, exactly what a render of
    /// that rectangle reads), united with the tile widened by the recipe's declared halo, clipped to
    /// the image. `graph` builds the item's graph on the given source image.
    /// `outputHeight` is the height of the frame `tile` is in (the source's own without a geometry
    /// node; the geometry node's output frame with one).
    static func window(for tile: PixelRect, imageWidth: Int, imageHeight: Int, outputHeight: Int? = nil, declaredHalo: Int,
                       graph: (CIImage) throws -> CIImage) rethrows -> (window: PixelRect, regionOfInterest: PixelRect?) {
        let full = PixelRect(x: 0, y: 0, width: imageWidth, height: imageHeight)
        // The proxy has the same shape as a real window source (an image clamped beyond its edges and
        // cropped to the whole frame; never a constant color, which Core Image may fold); the walk
        // asks for the region of the proxy node itself.
        let proxy = placed(proxyPixel(), window: PixelRect(x: 0, y: 0, width: 1, height: 1), imageWidth: imageWidth, imageHeight: imageHeight)
        let output = try graph(proxy)
        let roi = pixelRect(output.regionOfInterest(for: proxy, in: ciRect(tile, imageHeight: outputHeight ?? imageHeight)), imageHeight: imageHeight)
        var window = expanded(tile, by: max(0, declaredHalo))
        if let roi { window = union(window, roi) }
        return (window.intersection(full), roi?.intersection(full))
    }
}

extension MetalRenderContext {
    /// One window of the provider image (top-down pixels `window` of an image `imageHeight` rows
    /// tall) into `texture` (the window's size), stored as extended linear Rec.2020, unclamped —
    /// the whole-frame surface render (`renderProviderFloat`) restricted to the window. Blocking;
    /// heavy lane only. ADR-147 (F2): `inStrips` renders the window in row strips (``renderProviderStrips``).
    func renderProviderWindow(_ image: CIImage, imageHeight: Int, window: PixelRect, into texture: any MTLTexture, context: CIContext,
                              inStrips: Bool = false) throws {
        if inStrips {
            try renderProviderStrips(image, imageHeight: imageHeight, rect: window, into: texture, context: context)
            return
        }
        gate.acquireBlocking()
        defer { gate.release() }
        guard let buffer = queue.makeCommandBuffer() else {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "could not create a command buffer")
        }
        let destination = Self.topDownDestination(texture, commandBuffer: buffer, colorSpace: WorkingSpaces.linearRec2020, clamped: false)
        do {
            _ = try context.startTask(toRender: image, from: ExportWindows.ciRect(window, imageHeight: imageHeight), to: destination, at: .zero)
        } catch {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "a provider window could not be encoded")
        }
        buffer.commit()
        buffer.waitUntilCompleted()
        if buffer.status == .error {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "provider window command buffer failed")
        }
    }

    /// One output tile (top-down pixels `tile` of an image `imageHeight` rows tall) of `image` into
    /// `scratch` (the tile's size), in `colorSpace`, clamped, undithered — the same render as a
    /// whole-frame band (`renderExportBand`), whose rectangle a full-width tile is — then quantized
    /// into `output` at the tile's row and column, in the same command buffer. Blocking.
    func renderExportTileBand(
        _ image: CIImage, imageHeight: Int, tile: PixelRect, scratch: any MTLTexture, quantize: any MTLComputePipelineState,
        output: any MTLBuffer, rowBytes: Int, bitDepth: Int, colorSpace: ExportBandSpace = .srgb
    ) throws {
        gate.acquireBlocking()
        defer { gate.release() }
        guard let buffer = queue.makeCommandBuffer() else {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "could not create a command buffer")
        }
        let destination = Self.topDownDestination(scratch, commandBuffer: buffer, colorSpace: colorSpace.colorSpace, clamped: colorSpace.clamped)
        do {
            _ = try exportGraphContext.startTask(toRender: image, from: ExportWindows.ciRect(tile, imageHeight: imageHeight), to: destination,
                                                 at: .zero)
        } catch {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "an export tile could not be encoded")
        }
        guard let encoder = buffer.makeComputeCommandEncoder() else {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "could not encode the quantizer")
        }
        encodeQuantize(encoder, pipeline: quantize, source: scratch, rows: tile.height, firstRow: tile.y, output: output,
                       outputOffset: tile.x * OutputRaster.channels * (bitDepth / 8), rowBytes: rowBytes, bitDepth: bitDepth,
                       encode: colorSpace.encode?.arguments ?? .none)
        buffer.commit()
        buffer.waitUntilCompleted()
        if buffer.status == .error {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "export tile command buffer failed")
        }
    }

    /// `encodeQuantize` writing the tile's columns at `outputOffset` bytes into each output row (the
    /// kernel's row stride stays the whole raster's).
    func encodeQuantize(
        _ encoder: any MTLComputeCommandEncoder, pipeline: any MTLComputePipelineState, source: any MTLTexture, rows: Int, firstRow: Int,
        output: any MTLBuffer, outputOffset: Int, rowBytes: Int, bitDepth: Int, encode: QuantizeEncode.Arguments = .none
    ) {
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(source, index: 0)
        encoder.setBuffer(output, offset: outputOffset, index: 0)
        var geometry = SIMD4<UInt32>(UInt32(source.width), UInt32(rows), UInt32(firstRow), UInt32(bitDepth))
        encoder.setBytes(&geometry, length: MemoryLayout<SIMD4<UInt32>>.size, index: 1)
        var stride = UInt32(rowBytes)
        encoder.setBytes(&stride, length: MemoryLayout<UInt32>.size, index: 2)
        var arguments = encode
        encoder.setBytes(&arguments, length: MemoryLayout<QuantizeEncode.Arguments>.stride, index: 3)
        let threads = MTLSize(width: 16, height: 16, depth: 1)
        let groups = MTLSize(width: (source.width + 15) / 16, height: (rows + 15) / 16, depth: 1)
        encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: threads)
        encoder.endEncoding()
    }
}

/// What a test may force on an export render (ADR-102 identity qualification). Production renders
/// never set it: the planner's path is taken.
enum ExportPathOverride: Sendable, Hashable {
    /// The whole-frame path, whatever the planner says (only where it can run: both sides ≤ 16,384).
    case wholeFrame
    /// The tiled path with its windows rendered from the provider (the production tiled path).
    case tiledFromProvider(bandRows: Int, maximumColumns: Int?)
    /// The tiled path with its windows copied from one whole-frame provider surface (identity
    /// qualification: must equal the whole-frame render bit for bit).
    case tiledFromSurface(bandRows: Int, maximumColumns: Int?)
}

/// Tests only (ADR-144 P5, hosted A-H3): the export routes a hosted test may force (``ExportPathOverride``'s, for targets that
/// cannot import PhotoImaging's internals).
@_spi(Testing) public enum ExportRouteForTesting: Sendable, Hashable {
    case wholeFrame
    case tiledFromProvider(bandRows: Int, maximumColumns: Int?)
    case tiledFromSurface(bandRows: Int, maximumColumns: Int?)
}

extension DevelopRenderEngine {
    /// Tests only (ADR-144 P5, hosted A-H3): forces the path of this engine's later export renders, as ADR-102's package
    /// tests do through ``exportPathOverride``; nil returns them to the planner. Never called by product code.
    @_spi(Testing) public func setExportRouteForTesting(_ route: ExportRouteForTesting?) {
        let forced: ExportPathOverride? = switch route {
        case nil: nil
        case .wholeFrame: .wholeFrame
        case .tiledFromProvider(let rows, let columns): .tiledFromProvider(bandRows: rows, maximumColumns: columns)
        case .tiledFromSurface(let rows, let columns): .tiledFromSurface(bandRows: rows, maximumColumns: columns)
        }
        exportPathOverride.withLock { $0 = forced }
    }
}

extension DevelopRenderEngine {
    /// The declared halo of the recipe's spatial operators at scale 1 (ADR-102.3), in pixels on each
    /// side, summed in graph order (each operator reads its halo of the previous one's output):
    /// - exposure, Basic tone (S09: Highlights and Shadows are one global curve): pointwise, 0;
    /// - white balance and noise reduction: decode settings inside the provider render, 0 here;
    /// - Clarity/Texture (S14, OP-DETAIL-BAND-1): two box passes of radius r_m in each direction
    ///   (`2·r_m + 1`); Clarity's base adds none (coefficients of the fit analysis, upsampled);
    ///   OP-DETAIL-BAND-2 (ADR-095, `detailBand` v2): the pyramid's reach `8·2^ℓmax − 4` (≤ R_dep);
    /// - sharpening (S13, OP-SHARPEN-BASELINE-1): its Gaussian `⌈3σ⌉` plus the fine Gaussian and the
    ///   centered difference (`⌈3σ⌉ + 2`);
    /// - the camera look (S18a): pointwise, 0; defringe (S17d, OP-DEFRINGE-1): `r + 1`.
    /// Core Image's own region of interest is the authority for a window (``ExportWindows``); this
    /// sum is the floor every window has and what the tests check every ROI against.
    static func declaredExportHalo(_ values: DevelopValues, imageWidth: Int, imageHeight: Int) -> Int {
        var halo = 0
        for node in DevelopGraph.nodes(values) {
            switch node {
            // Pointwise (B1-B): Presence, the tone curve, the color mixer and color grading; the
            // post-crop vignette and grain are functions of the pixel's place in the whole frame (the
            // grain field is generated from position and seed, never read from the source).
            case .exposure, .basicTone, .presence, .toneCurve, .colorMixer, .colorGrade, .postCropVignette: break
            // Grain v1/v4: pointwise. ADR-144 grain v5: its blur-mix (Size > 30, Amount > 0) reads r_b = ⌈3σ_b⌉ + 1 real
            // pixels of the previous output on each side (the field stays a function of position).
            case .grain(let grain):
                if grain.version == 5 {
                    halo += GrainV5Model(amount: grain.amount, size: grain.size, roughness: grain.roughness).blurHalo
                }
            // S17b: the optical vignetting gain is a function of the pixel's place in the source.
            case .lensVignette: break
            // S18a: the camera look is pointwise (one table lookup per pixel).
            case .cameraLook: break
            // ADR-140: the scene stage is pointwise (its scene tap is cut at the same rectangles as the render).
            case .sceneStage: break
            // S17d: defringe reads `r + 1` beyond its own pixels on the output frame.
            case .defringe(let defringe):
                halo += DefringeOperator(defringe, scale: 1).halo
            // S16/S16b: one Catmull-Rom resample (two taps beyond the mapped point, and one pixel
            // of rounding) in the source; the output tile's source box comes from the plan (S17b/S17c:
            // with the lens distortion and the lateral CA of every channel).
            case .geometry: halo += 3
            // ADR-130: Dehaze's detail term reads detailBand v2's dependency radius (the JBU reads the analysis grid only).
            case .dehaze:
                halo += DetailBandPyramid.dependencyRadius(renderLongEdge: max(imageWidth, imageHeight))
            case .detailBand(let band):
                // ADR-095.3: the recorded version's reach (v2: the pyramid's level-0 reach 8·2^ℓmax − 4,
                // never more than R_dep: 252 px to a 6960 px long edge).
                if band.version == 1 {
                    halo += DetailBandOperator(band, renderLongEdge: max(imageWidth, imageHeight), exposure: values.exposure).halo
                } else {
                    halo += DetailBandPyramidOperator(band, renderLongEdge: max(imageWidth, imageHeight)).reach
                }
            case .sharpen(let sharpen):
                halo += SharpenOperator(sharpen, scale: 1).halo
            }
        }
        return halo
    }

    /// The tiled path's local context (S13/S14): the frame is the WHOLE source (scale 1), and the
    /// sharpening mask threshold is the whole frame's statistic, read in the statistic's own bands,
    /// each built on the provider window that holds that band's region of interest (never a band's
    /// own statistic, never an estimate). Clarity's coefficients are the fit analysis's, as in the
    /// whole-frame path.
    func tiledExportLocalContext(
        values: DevelopValues, windows: any ExportWindowSource, clarity: ClarityCoefficients?, dehaze: DehazeAnalysis? = nil,
        whitesAnchor: WhitesAnchor? = nil, maximumColumns: Int, isCancelled: @Sendable () -> Bool
    ) throws -> LocalFilterContext {
        let extent = CGRect(x: 0, y: 0, width: windows.width, height: windows.height)
        let frame = LocalFilterFrame(scale: 1, extent: extent)
        // ADR-144: the export's one Whites anchor (fit analysis) in the context of every band and of the statistic.
        guard SharpenOperator.needsThreshold(values.sharpen, view: nil) else {
            return LocalFilterContext(frame: frame, clarity: clarity, dehaze: dehaze, whitesAnchor: whitesAnchor)
        }
        let started = MetalRenderContext.now()
        let local = LocalFilterContext(frame: frame, clarity: clarity, dehaze: dehaze, whitesAnchor: whitesAnchor)
        let kernels = self.kernels
        let execution = configuration.exposureExecution
        func edge(_ source: CIImage) throws -> CIImage {
            // ADR-140: the window's X₀ (the scene stage precedes sharpening).
            let stage = try DevelopGraph.apply(values, to: source, execution: execution, kernels: kernels, local: local, before: .sharpen,
                                               looks: cameraLooks, scene: windows.sceneInput(for: source))
            return try DevelopGraph.sharpenEdgeMeasure(stage, values: values.sharpen, frame: frame, kernels: kernels)
        }
        let halo = Self.declaredExportHalo(values, imageWidth: windows.width, imageHeight: windows.height)
        let policy = SharpenMaskPolicy.candidate
        let measured = try SharpenAnalysis.measure(
            edgeForBand: { rect in
                guard let band = ExportWindows.pixelRect(rect, imageHeight: windows.height) else {
                    throw PhotoError(.invalidInput, safeDiagnostic: "an empty statistic band")
                }
                let window = try ExportWindows.window(for: band, imageWidth: windows.width, imageHeight: windows.height, declaredHalo: halo,
                                                      graph: edge).window
                return try edge(windows.image(covering: window))
            },
            extent: extent, policy: policy, context: context.exportGraphContext, gate: context.gate, maximumColumns: maximumColumns,
            isCancelled: isCancelled
        )
        sharpenAnalysis.noteExport(milliseconds: (MetalRenderContext.now() - started) * 1000, samples: measured.samples)
        return LocalFilterContext(frame: frame, sharpenThreshold: SharpenMaskThreshold(
            value: measured.value, reference: .frame, policyVersion: policy.version, samples: measured.samples
        ), clarity: clarity, dehaze: dehaze, whitesAnchor: whitesAnchor)
    }

    /// Steps 2–4 of the tiled path for a recipe without a geometry node: the plan's bands (or
    /// tiles), each from the graph on the provider window holding its region of interest.
    func renderTiledGraph(
        values: DevelopValues, windows: any ExportWindowSource, plan: ExportTilePlan, local: LocalFilterContext,
        quantize: any MTLComputePipelineState, bitDepth: Int, colorEncoding: OutputColorEncoding = .srgb, isCancelled: @Sendable () -> Bool,
        safePoint: (ExportSafePoint) throws -> Void
    ) throws -> (raster: OutputRaster, bands: Int, tiles: Int, scratchBytes: Int) {
        let kernels = self.kernels
        let execution = configuration.exposureExecution
        // Batch B1-B: the post-crop vignette and grain are functions of the pixel's place in the WHOLE
        // frame (`EffectsFrame.whole`), exactly as in the whole-frame path; the grain field is
        // generated per band from the stored seed (no field is kept).
        let frame = EffectsFrame.whole(imageWidth: windows.width, imageHeight: windows.height)
        return try renderTiledOutput(
            outputWidth: windows.width, outputHeight: windows.height, bands: plan.bands, windows: windows,
            declaredHalo: Self.declaredExportHalo(values, imageWidth: windows.width, imageHeight: windows.height),
            graph: { source, _ in
                // ADR-140: the window's X₀, cut at the same rectangle as this source window.
                try DevelopGraph.apply(values, to: source, execution: execution, kernels: kernels, local: local, frame: frame,
                                       storeGrainField: false, looks: cameraLooks, scene: windows.sceneInput(for: source))
            },
            quantize: quantize, bitDepth: bitDepth, colorEncoding: colorEncoding, isCancelled: isCancelled, safePoint: safePoint
        )
    }

    /// Steps 2–4 of the tiled path, for any output tiling: `bands` are the output's bands of tiles
    /// (top-down output pixels), `graph(source, tile)` builds the item's graph for one tile on a
    /// whole-frame source image (the same graph the whole-frame path renders that tile from), and
    /// `sourceBounds` (a geometry node's output tiles) maps a tile to its source box by the plan. The tiles of a band share one window while their union
    /// stays within ``ExportTiledPath/maximumWindowPixels`` and one texture; each tile is rendered and
    /// quantized straight into the packed raster at its row and column. Cancellation and the safe
    /// points act between bands; cancellation also between tiles.
    func renderTiledOutput(
        outputWidth: Int, outputHeight: Int, bands plannedBands: [[PixelRect]], windows: any ExportWindowSource, declaredHalo: Int,
        graph: (CIImage, PixelRect) throws -> CIImage, sourceBounds: ((PixelRect) -> PixelRect)? = nil,
        quantize: any MTLComputePipelineState, bitDepth: Int, colorEncoding: OutputColorEncoding = .srgb, isCancelled: @Sendable () -> Bool,
        safePoint: (ExportSafePoint) throws -> Void
    ) throws -> (raster: OutputRaster, bands: Int, tiles: Int, scratchBytes: Int) {
        let width = outputWidth, height = outputHeight
        // S21a: every tile is rendered into the output encoding's space, as the whole-frame bands are.
        let outputSpace = OutputColorSpaces.renderSpace(colorEncoding)
        let sourceFull = PixelRect(x: 0, y: 0, width: windows.width, height: windows.height)
        let bytesPerSample = bitDepth / 8
        let rowBytes = width * OutputRaster.channels * bytesPerSample
        guard let buffer = context.device.makeBuffer(length: rowBytes * height, options: .storageModeShared) else {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "could not allocate the \(width)x\(height) output raster")
        }
        exportItemGPUBytes.withLock { $0 += rowBytes * height }
        var scratches: [SIMD2<Int>: any MTLTexture] = [:]
        var scratchBytes = 0
        defer { for scratch in scratches.values { _ = scratch.setPurgeableState(.empty) } }
        func scratch(_ tile: PixelRect) throws -> any MTLTexture {
            let key = SIMD2(tile.width, tile.height)
            if let existing = scratches[key] { return existing }
            let texture = try context.makeFloatTexture(width: tile.width, height: tile.height)
            scratches[key] = texture
            scratchBytes += tile.width * tile.height * 16
            return texture
        }
        var bandCount = 0
        var tileCount = 0
        for band in plannedBands {
            if isCancelled() { throw PhotoErrorBridge.cancelled() }
            try safePoint(.betweenBands(bandCount))
            // Each tile's window: Core Image's region of interest of the tile's graph (in the
            // source), united with the declared halo around the tile (or around its source box).
            let needed: [PixelRect] = try band.map { tile in
                let found = try ExportWindows.window(for: tile, imageWidth: windows.width, imageHeight: windows.height, outputHeight: height,
                                                     declaredHalo: 0) { source in
                    try graph(source, tile)
                }
                guard let sourceBounds else {
                    var window = ExportWindows.expanded(tile, by: declaredHalo).intersection(sourceFull)
                    if let roi = found.regionOfInterest { window = ExportWindows.union(window, roi) }
                    return window
                }
                // Output tiles (a geometry node): the walk's region of interest (the geometry kernel's
                // ROI callback maps the tile into the source) united with the tile's source box by the
                // plan, both widened by the declared halo (the ADR102 halo test checks they agree).
                var window = ExportWindows.expanded(sourceBounds(tile), by: declaredHalo).intersection(sourceFull)
                if let roi = found.regionOfInterest, !roi.isEmpty {
                    window = ExportWindows.union(window, ExportWindows.expanded(roi, by: declaredHalo).intersection(sourceFull))
                }
                return window.isEmpty ? PixelRect(x: 0, y: 0, width: 1, height: 1) : window
            }
            for group in ExportWindows.groups(needed) {
                if isCancelled() { throw PhotoErrorBridge.cancelled() }
                try autoreleasepool {
                    let source = try windows.image(covering: group.window)
                    for index in group.members {
                        if isCancelled() { throw PhotoErrorBridge.cancelled() }
                        let tile = band[index]
                        let working = try graph(source, tile)
                        try context.renderExportTileBand(working, imageHeight: height, tile: tile, scratch: try scratch(tile), quantize: quantize,
                                                         output: buffer, rowBytes: rowBytes, bitDepth: bitDepth, colorSpace: outputSpace)
                        tileCount += 1
                    }
                }
            }
            bandCount += 1
        }
        let raster = OutputRaster(
            width: width, height: height, bitsPerSample: bitDepth, rowBytes: rowBytes,
            bytes: UnsafeMutableRawBufferPointer(start: buffer.contents(), count: rowBytes * height), owner: PurgedOnRelease(buffer),
            colorEncoding: colorEncoding
        )
        return (raster, bandCount, tileCount, scratchBytes)
    }
}

/// How one export render runs (ADR-102): the planned path, or a test's override.
enum ExportRoute: Sendable, Hashable {
    case wholeFrame
    case tiled(bandRows: Int, maximumColumns: Int?, fromSurface: Bool)

    var isTiled: Bool {
        if case .tiled = self { return true }
        return false
    }
}

extension DevelopRenderEngine {
    /// The route of a render whose provider image is `width × height`: the planned path (a lease
    /// without a descriptor plans it here with the same static rule); a whole-frame plan for a
    /// source wider or taller than one Metal surface tiles (it cannot run whole-frame); a refused
    /// plan or a side over ``ExportLimits/maximumOutputSide`` throws the refusal.
    func exportRoute(planned: ExportRenderPath?, width: Int, height: Int, bitDepth: Int, model: String?) throws -> ExportRoute {
        guard width >= 1, height >= 1, width <= ExportLimits.maximumOutputSide, height <= ExportLimits.maximumOutputSide else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent,
                             safeDiagnostic: ExportRenderPlanner.refusalReason(width: width, height: height, tiledNeed: 0))
        }
        let fitsSurface = width <= ExportLimits.maximumDimension && height <= ExportLimits.maximumDimension
        if let forced = exportPathOverride.withLock({ $0 }) {
            switch forced {
            case .wholeFrame:
                guard fitsSurface else { throw PhotoError(.invalidInput, safeDiagnostic: "\(width)x\(height) has no whole-frame surface") }
                return .wholeFrame
            case .tiledFromProvider(let rows, let columns):
                return .tiled(bandRows: rows, maximumColumns: columns, fromSurface: false)
            case .tiledFromSurface(let rows, let columns):
                guard fitsSurface else { throw PhotoError(.invalidInput, safeDiagnostic: "\(width)x\(height) has no whole-frame surface") }
                return .tiled(bandRows: rows, maximumColumns: columns, fromSurface: true)
            }
        }
        var chosen = planned ?? ExportItemDescriptor.renderPath(width: width, height: height, bitDepth: bitDepth, cameraModel: model,
                                                                encoderResidentBytes: 0, outputEstimateBytes: 0)
        if chosen == .wholeFrame, !fitsSurface { chosen = .tiled }
        switch chosen {
        case .wholeFrame: return .wholeFrame
        case .tiled: return .tiled(bandRows: ExportTiledPath.bandRows, maximumColumns: nil, fromSurface: false)
        case .refused:
            let tiled = ExportItemDescriptor.tiledEstimate(width: width, height: height, bitDepth: bitDepth, encoderResidentBytes: 0,
                                                           outputEstimateBytes: 0)
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: ExportRenderPlanner.refusalReason(
                // ADR-115 D-2: the static plan refused it against the planning limit (budget less the app's allowance).
                width: width, height: height, tiledNeed: ExportItemDescriptor.tiledNeed(tiled), budget: ExportRenderPlanner.planningLimit()
            ))
        }
    }

    /// Steps 1–4 of the tiled path (``ExportTiledPath``): the item's one provider image rendered
    /// window by window (or, with `surface`, windows of a whole-frame surface: identity
    /// qualification only), the local context of the whole frame, then every band through the same
    /// graph, quantized into the packed raster. The window and band textures are emptied on return,
    /// cancel or error; the raster's buffer when the raster goes.
    func renderTiledExport(
        _ request: ExportRenderRequest, values: DevelopValues, full: CIImage, config: DecodeConfig, clarity: ClarityCoefficients?,
        dehaze: DehazeAnalysis? = nil, whitesAnchor: WhitesAnchor? = nil, quantize: any MTLComputePipelineState, bandRows: Int, maximumColumns: Int?,
        stagePlan: OutputStagePlan, footprintAtStart: Int,
        surface: (any MTLTexture)? = nil, providerMilliseconds: Int = 0, scene: TiledSceneSource? = nil, inStrips: Bool = false,
        isCancelled: @Sendable () -> Bool, safePoint: (ExportSafePoint) throws -> Void
    ) throws -> ExportRenderOutcome {
        let width = Int(full.extent.width), height = Int(full.extent.height)
        let precision = request.renderPrecision
        let started = MetalRenderContext.now()
        let windows: any ExportWindowSource
        if let surface {
            windows = SurfaceWindowSource(surface: surface, renderContext: context,
                                          scene: scene.flatMap { scene in scene.surface.map { (surface: $0, configuration: scene.configuration) } })
        } else {
            // One provider context for the whole item: Core Image keeps the provider's unpacked data
            // with the context that rendered it, so every window reuses it (and it all goes with it).
            // ADR-140: the scene tap's windows go through the same context.
            windows = ProviderWindowSource(full: full, renderContext: context, providerContext: context.makeEphemeralProviderContext(precision: precision),
                                           scene: scene.flatMap { scene in scene.image.map { (image: $0, configuration: scene.configuration) } },
                                           inStrips: inStrips)
        }
        defer {
            if let provider = windows as? ProviderWindowSource {
                exportItemGPUBytes.withLock { $0 += provider.allocatedBytes }
            }
            windows.release()
        }
        let halo = Self.declaredExportHalo(values, imageWidth: width, imageHeight: height)
        let plan = ExportTilePlan(width: width, height: height, bandRows: bandRows, maximumColumns: maximumColumns, halo: halo)
        // The whole frame's statistics first (S13's mask threshold, in columns no wider than the
        // plan's tiles), then the bands.
        let local = try autoreleasepool {
            try tiledExportLocalContext(values: values, windows: windows, clarity: clarity, dehaze: dehaze, whitesAnchor: whitesAnchor,
                                        maximumColumns: plan.maximumTileWidth,
                                        isCancelled: isCancelled)
        }
        if isCancelled() { throw PhotoErrorBridge.cancelled() }
        let footprintAfterProvider = MetalRenderContext.physicalFootprint()
        if surface == nil { try safePoint(.afterProviderRender) }
        // S16/S16b: a geometry node renders the OUTPUT frame in S16's 512 × 512 output tiles, each
        // with the geometry map evaluated at its center (the whole-frame path's own tiles), every
        // tile from the window holding its source box (by the plan) and its region of interest.
        // S17b/S17c: the lens operations' distortion and lateral CA (with the resolved automatic CA)
        // are part of the same plan.
        let geometry = GeometryPlan(values: values, sourceWidth: width, sourceHeight: height)
        if !stagePlan.isIdentity {
            // S21b/S21c; INT-1: the output stage (resize, output sharpening, watermark) takes the full
            // graph output after geometry, as on the whole-frame path, here every source band (or
            // geometry output tile) from its provider window; its own surfaces are of the output size
            // (planned within one texture each, `tiledStageFits`).
            // ADR-115 D-4: the stage's input is the geometry frame when there is a geometry node.
            guard ExportItemDescriptor.tiledStageFits(outputStage: stagePlan) else {
                throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: ExportRenderPlanner.refusalReason(
                    width: stagePlan.sourceSize.width, height: stagePlan.sourceSize.height, tiledNeed: 0, stage: true
                ))
            }
            var noSurface: (any MTLTexture)?
            let staged = try renderThroughOutputStage(
                OutputStageTarget(request), plan: stagePlan, surface: &noSurface, quantize: quantize,
                input: outputStageInput(values, plan: geometry, local: local, scene: { windows.sceneInput(for: $0) }), windows: windows,
                declaredHalo: halo,
                sourceBounds: geometry.isRenderIdentity ? nil : { geometry.sourceBounds(ofOutput: $0) },
                isCancelled: isCancelled, safePoint: safePoint
            )
            let windowMilliseconds = windows.windowMilliseconds
            return ExportRenderOutcome(
                raster: staged.raster, providerID: config.providerID, decoderVersion: config.decoderVersion, graphVersion: DevelopGraph.version,
                providerMilliseconds: surface == nil ? Int(windowMilliseconds) : providerMilliseconds,
                graphMilliseconds: staged.graphMilliseconds, bands: staged.bands, surfaceBytes: 0, footprintAfterProvider: footprintAfterProvider,
                renderPrecision: precision, footprintAtStart: footprintAtStart, outputStage: stagePlan,
                outputStageMilliseconds: staged.stageMilliseconds, watermark: staged.watermark, renderPath: .tiled, windows: windows.windowsRendered
            )
        }
        let rendered: (raster: OutputRaster, bands: Int, tiles: Int, scratchBytes: Int)
        if geometry.isRenderIdentity {
            rendered = try renderTiledGraph(values: values, windows: windows, plan: plan, local: local, quantize: quantize, bitDepth: request.bitDepth,
                                            colorEncoding: request.colorEncoding, isCancelled: isCancelled, safePoint: safePoint)
        } else {
            let surfaceFrame = GeometrySurface.whole(imageWidth: width, imageHeight: height)
            rendered = try renderTiledOutput(
                outputWidth: geometry.outputWidth, outputHeight: geometry.outputHeight,
                bands: GeometryExportTiling.bands(outputWidth: geometry.outputWidth, outputHeight: geometry.outputHeight), windows: windows,
                declaredHalo: halo,
                // The whole-frame path's own tile builder (the same graph per output tile).
                graph: { [self] source, tile in
                    try exportGeometryTile(values, image: source, surface: surfaceFrame, tile: tile, local: local, scene: windows.sceneInput(for: source))
                },
                sourceBounds: { geometry.sourceBounds(ofOutput: $0) },
                quantize: quantize, bitDepth: request.bitDepth, colorEncoding: request.colorEncoding, isCancelled: isCancelled,
                safePoint: safePoint
            )
        }
        exportItemGPUBytes.withLock { $0 += rendered.scratchBytes }
        let totalMilliseconds = (MetalRenderContext.now() - started) * 1000
        let windowMilliseconds = windows.windowMilliseconds
        return ExportRenderOutcome(
            raster: rendered.raster, providerID: config.providerID, decoderVersion: config.decoderVersion, graphVersion: DevelopGraph.version,
            providerMilliseconds: surface == nil ? Int(windowMilliseconds) : providerMilliseconds,
            graphMilliseconds: Int(max(0, totalMilliseconds - windowMilliseconds)), bands: rendered.bands, surfaceBytes: 0,
            footprintAfterProvider: footprintAfterProvider, renderPrecision: precision, footprintAtStart: footprintAtStart, renderPath: .tiled,
            windows: windows.windowsRendered
        )
    }
}
