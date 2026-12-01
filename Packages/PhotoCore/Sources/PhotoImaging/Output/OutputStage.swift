import CoreGraphics
import CoreImage
import Foundation
import Metal
import PhotoContracts
import PhotoDomain

/// The compute pipelines of the export output stage, from the bundled compute library (built by
/// Scripts/compile-metal.sh; never compiled at runtime). A missing kernel leaves its pipeline
/// nil: an export that needs it then fails with a typed, permanent error. Nothing falls back to
/// another filter, and the S06 path (no resize, no sharpening) does not need any of them.
struct OutputStagePipelines {
    let resampleHorizontal: (any MTLComputePipelineState)?
    let resampleVertical: (any MTLComputePipelineState)?
    let sharpenLuminance: (any MTLComputePipelineState)?
    let sharpen: (any MTLComputePipelineState)?
    /// S21c: OP-WATERMARK-1's composite (`trWatermarkOver`).
    let watermarkOver: (any MTLComputePipelineState)?

    static let kernelNames = ["trResampleLanczos3H", "trResampleLanczos3V", "trOutputSharpenLumaH", "trOutputSharpen", "trWatermarkOver"]

    /// No compute library: every pipeline is missing.
    static var unavailable: OutputStagePipelines {
        OutputStagePipelines(resampleHorizontal: nil, resampleVertical: nil, sharpenLuminance: nil, sharpen: nil, watermarkOver: nil)
    }

    init(resampleHorizontal: (any MTLComputePipelineState)?, resampleVertical: (any MTLComputePipelineState)?,
         sharpenLuminance: (any MTLComputePipelineState)?, sharpen: (any MTLComputePipelineState)?,
         watermarkOver: (any MTLComputePipelineState)? = nil) {
        self.resampleHorizontal = resampleHorizontal
        self.resampleVertical = resampleVertical
        self.sharpenLuminance = sharpenLuminance
        self.sharpen = sharpen
        self.watermarkOver = watermarkOver
    }

    init(library: any MTLLibrary, device: any MTLDevice) {
        func pipeline(_ name: String) -> (any MTLComputePipelineState)? {
            library.makeFunction(name: name).flatMap { try? device.makeComputePipelineState(function: $0) }
        }
        self.init(resampleHorizontal: pipeline("trResampleLanczos3H"), resampleVertical: pipeline("trResampleLanczos3V"),
                  sharpenLuminance: pipeline("trOutputSharpenLumaH"), sharpen: pipeline("trOutputSharpen"),
                  watermarkOver: pipeline("trWatermarkOver"))
    }
}

/// INT-1: what step 1 of the output stage reads, in linear light: the **full graph output**,
/// after the geometry node when the recipe has one. One processing graph for preview and export:
/// both cases run `DevelopGraph` exactly as Develop does; only the render's tiling differs.
enum OutputStageInput {
    /// No geometry node: the whole graph on the provider surface, rendered in full-width bands
    /// (S21b). `graph` builds it from the surface's Core Image wrapper.
    case wholeFrame(graph: (CIImage) throws -> CIImage)
    /// A geometry node (crop, straighten, quarter turns, flip, perspective; S16/S16b): the output
    /// frame O in S16's output tiles (`GeometryExportTiling`). `tile` builds the composed graph of
    /// one tile from the surface's wrapper: the same graph with the geometry map evaluated at the
    /// tile's center, which reads only the tile's source box (C16-11). The stage's source size
    /// (`OutputStagePlan.sourceSize`) is then the frame O.
    case geometryTiles(tile: (CIImage, PixelRect) throws -> CIImage)
}

/// INT-1: the rows of every band of one stage run and the size of the geometry tiles. Every
/// export uses ``standard`` (512 rows, 512 × 512 tiles; S06, S16); the tests vary them to show
/// that tiles and bands change no result (the stage's bands change no bits, the geometry tiles
/// stay within S16's anchor tolerance, and a pure turn or flip is bit-exact).
struct OutputStageBanding: Sendable, Equatable {
    let bandRows: Int
    let tileSize: Int

    static let standard = OutputStageBanding(bandRows: ExportLimits.bandRows, tileSize: GeometryExportTiling.tileSize)

    init(bandRows: Int, tileSize: Int) {
        precondition(bandRows > 0 && tileSize > 0, "bands and tiles have at least one pixel")
        self.bandRows = bandRows
        self.tileSize = tileSize
    }
}

/// INT-1: what the stage writes, independent of the request type (the export passes its frozen
/// settings; the tests pass synthetic ones).
struct OutputStageTarget {
    let bitDepth: Int
    let colorEncoding: OutputColorEncoding
    let watermark: WatermarkRenderInput?

    init(bitDepth: Int, colorEncoding: OutputColorEncoding, watermark: WatermarkRenderInput?) {
        self.bitDepth = bitDepth
        self.colorEncoding = colorEncoding
        self.watermark = watermark
    }

    init(_ request: ExportRenderRequest) {
        self.init(bitDepth: request.bitDepth, colorEncoding: request.colorEncoding, watermark: request.watermark)
    }
}

/// What the output stage hands back to the export render.
struct OutputStageResult {
    let raster: OutputRaster
    let bands: Int
    let graphMilliseconds: Int
    let stageMilliseconds: [String: Int]
    /// S21c: the mark drawn (nil without a watermark).
    let watermark: WatermarkProvenance?
}

/// The export output stage (S21b; S21 brief 3.1; document 29 OP-OUTPUT-1): linear light, after
/// the single processing graph and before the destination transform and the encoder.
///
/// 1. the graph in 512-row bands into **float32 linear Rec. 2020**, unclamped; each band at once
///    runs the **horizontal** Lanczos pass into an intermediate of output width × source height,
///    so no second full-size surface exists; the provider surface is released after the last band.
///    INT-1: with a geometry node the "source" is the graph's output frame O (crop, turns,
///    perspective) and each band is filled from S16's 512 × 512 output tiles before its
///    horizontal pass (``OutputStageInput``); resize targets, sharpening and the watermark's
///    placement are therefore of the cropped frame (Lightroom: the dimensions refer to the
///    cropped image, and the mark sits on the final output);
/// 2. the **vertical** pass into the output-size float surface; the intermediate is released;
/// 3. **output sharpening** (when chosen): the horizontally blurred Y′ plane of the surface, then
///    per output band the vertical blur, the unsharp mask and the gain into a linear band;
/// 4. per output band the **destination transform** by Core Image (as S06: linear Rec. 2020 into
///    the output encoding's space, clamped, undithered), then our round-half-even quantizer.
///    S21c: a band that the watermark's layer covers is first composited with it, in linear
///    light (`trWatermarkOver`, OP-WATERMARK-1, after sharpening), into a band of its own; the
///    layer itself is built once on the CPU (WatermarkRenderer). Bands the mark does not touch
///    take exactly S21b's path.
///
/// A photo that keeps its size with no sharpening never enters this stage: it takes the S06 path
/// exactly (identity bypass). Every band is one command buffer through the shared gate, so
/// Develop frames interleave; cancellation is checked between bands. The horizontal pass is
/// row-independent, the vertical pass column-independent and the sharpener reads its halo from
/// whole-frame planes, so banding changes no bits (tests compare banded with whole-frame runs).
extension DevelopRenderEngine {
    /// The plan for a graph output of `width` × `height` (the provider image, or INT-1 the output
    /// frame after geometry), or a typed, permanent refusal.
    func outputStagePlan(for request: ExportRenderRequest, width: Int, height: Int) throws(PhotoError) -> OutputStagePlan {
        try outputStagePlan(resize: request.resize, sharpening: request.sharpening, watermark: request.watermark != nil,
                            width: width, height: height)
    }

    func outputStagePlan(
        resize: ExportResizeSettings, sharpening: ExportSharpeningSettings, watermark: Bool, width: Int, height: Int
    ) throws(PhotoError) -> OutputStagePlan {
        switch resize.outputSize(sourceWidth: width, sourceHeight: height) {
        case .success(let size):
            return OutputStagePlan(sourceSize: OutputPixelSize(width: width, height: height), outputSize: size,
                                   sharpening: sharpening.parameters, watermark: watermark)
        case .failure(let refusal):
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: refusal.message)
        }
    }

    /// The safe point between two bands of any step of the stage (SP3.k, counted across the
    /// steps): cancellation stops here, and the caller's hook may throw.
    private static func checkpoint(_ bands: inout Int, isCancelled: () -> Bool, safePoint: (ExportSafePoint) throws -> Void) throws {
        if isCancelled() { throw PhotoErrorBridge.cancelled() }
        try safePoint(.betweenBands(bands))
        bands += 1
    }

    /// Steps 1–4 above for a plan that is not the identity. `surface` holds the whole-frame
    /// provider render and is set to nil here as soon as the last graph band has been read.
    /// The input builds the whole Develop graph on the provider image (every operation of the recipe,
    /// with its local context and effects frame), replacing S21b's exposure-only apply.
    /// INT-1: `input` is the full graph output, after geometry when the recipe has a geometry node
    /// (then `plan.sourceSize` is the output frame O); `banding` is ``OutputStageBanding/standard``
    /// in every export.
    ///
    /// Batch B1-D, the export item accounting of S06/S07 phase 2 (review F1, ADR-079), which this
    /// stage was written before: every surface is emptied as soon as the stage is done with it (the
    /// provider surface after the last graph band or tile, the intermediate after the vertical pass,
    /// the output surface, the Y′ plane and the bands on return, also on a cancel or an error; the
    /// output buffer when its raster is released), and the surfaces that live to the end of the
    /// item count toward the item's surfaces, which the lane waits to see leave the footprint.
    func renderThroughOutputStage(
        _ target: OutputStageTarget, plan: OutputStagePlan, surface: inout (any MTLTexture)?, quantize: any MTLComputePipelineState,
        input: OutputStageInput, banding: OutputStageBanding = .standard, windows: (any ExportWindowSource)? = nil, declaredHalo: Int = 0,
        sourceBounds: ((PixelRect) -> PixelRect)? = nil,
        isCancelled: @Sendable () -> Bool, safePoint: (ExportSafePoint) throws -> Void
    ) throws -> OutputStageResult {
        let pipelines = context.outputStage
        let source = plan.sourceSize, output = plan.outputSize
        let bandRows = banding.bandRows
        let horizontal = LanczosAxisPlan(inputSize: source.width, outputSize: output.width)
        let vertical = LanczosAxisPlan(inputSize: source.height, outputSize: output.height)
        if !horizontal.isIdentity, pipelines.resampleHorizontal == nil {
            throw context.computeUnavailable ?? MetalRenderContext.unavailable("the export resize kernel is missing")
        }
        if !vertical.isIdentity, pipelines.resampleVertical == nil {
            throw context.computeUnavailable ?? MetalRenderContext.unavailable("the export resize kernel is missing")
        }
        if plan.sharpening != nil, pipelines.sharpenLuminance == nil || pipelines.sharpen == nil {
            throw context.computeUnavailable ?? MetalRenderContext.unavailable("the output sharpening kernel is missing")
        }
        if target.watermark != nil, pipelines.watermarkOver == nil {
            throw context.computeUnavailable ?? MetalRenderContext.unavailable("the watermark kernel is missing")
        }
        var bands = 0

        // 1. Graph bands in linear light, each resampled horizontally at once.
        let graphStart = MetalRenderContext.now()
        var intermediate: (any MTLTexture)? = try context.makeStageTexture(width: output.width, height: source.height)
        defer { _ = intermediate?.setPurgeableState(.empty) }
        try autoreleasepool {
            // ADR-102: on the tiled path there is no provider surface (`windows`): each band (or, with a
            // geometry node, each output tile) is rendered from the graph on the provider window that
            // holds its region of interest, united with the declared halo (and the tile's source box).
            var providerImage: CIImage?
            if windows == nil {
                guard let providerSurface = surface else {
                    throw PhotoError(.resourceUnavailable, safeDiagnostic: "the provider surface is missing")
                }
                providerImage = context.topDownImage(providerSurface)
            }
            func sourceImage(for rect: PixelRect, frameHeight: Int, graph: (CIImage) throws -> CIImage) throws -> CIImage {
                if let providerImage { return providerImage }
                guard let windows else { throw PhotoError(.resourceUnavailable, safeDiagnostic: "the provider windows are missing") }
                let full = PixelRect(x: 0, y: 0, width: windows.width, height: windows.height)
                let found = try ExportWindows.window(for: rect, imageWidth: windows.width, imageHeight: windows.height, outputHeight: frameHeight,
                                                     declaredHalo: 0, graph: graph)
                var window = ExportWindows.expanded(sourceBounds?(rect) ?? rect, by: declaredHalo).intersection(full)
                if let roi = found.regionOfInterest, !roi.isEmpty {
                    window = ExportWindows.union(window, ExportWindows.expanded(roi, by: declaredHalo).intersection(full))
                }
                return try windows.image(covering: window.isEmpty ? PixelRect(x: 0, y: 0, width: 1, height: 1) : window)
            }
            let tables: MetalRenderContext.ResampleTables? = try horizontal.isIdentity ? nil : context.makeResampleTables(horizontal)
            var scratches: [Int: any MTLTexture] = [:]
            defer { for band in scratches.values { _ = band.setPurgeableState(.empty) } }
            func scratch(_ rows: Int) throws -> any MTLTexture {
                if let existing = scratches[rows] { return existing }
                let band = try context.makeStageTexture(width: source.width, height: rows)
                scratches[rows] = band
                return band
            }
            switch input {
            case .wholeFrame(let graph):
                let whole = try providerImage.map(graph)
                var row = 0
                while row < source.height {
                    try Self.checkpoint(&bands, isCancelled: isCancelled, safePoint: safePoint)
                    let rows = min(bandRows, source.height - row)
                    let band = try scratch(rows)
                    try autoreleasepool {
                        let working = try whole ?? graph(sourceImage(for: PixelRect(x: 0, y: row, width: source.width, height: rows),
                                                                     frameHeight: source.height, graph: graph))
                        try context.renderLinearBand(working, imageHeight: source.height, firstRow: row, rows: rows, band: band,
                                                     into: intermediate!, tables: tables, pipeline: pipelines.resampleHorizontal)
                    }
                    row += rows
                }
            case .geometryTiles(let tileImage):
                // INT-1: S16's output tiles of each band of the frame, linear and unclamped (as the
                // whole-frame bands), then the band's horizontal pass. Cancellation is checked
                // between tiles too (a rotated tile can read a large source box).
                for tiles in GeometryExportTiling.bands(outputWidth: source.width, outputHeight: source.height, tile: banding.tileSize,
                                                        bandRows: bandRows) {
                    guard let first = tiles.first else { continue }
                    try Self.checkpoint(&bands, isCancelled: isCancelled, safePoint: safePoint)
                    let band = try scratch(first.height)
                    for tile in tiles {
                        if isCancelled() { throw PhotoErrorBridge.cancelled() }
                        try autoreleasepool {
                            let image = try tileImage(sourceImage(for: tile, frameHeight: source.height) { try tileImage($0, tile) }, tile)
                            try context.renderExportTile(image, outputHeight: source.height, tile: tile, band: band,
                                                         colorSpace: ExportBandSpace(colorSpace: WorkingSpaces.linearRec2020, clamped: false))
                        }
                    }
                    try context.storeLinearBand(band, firstRow: first.y, rows: first.height, into: intermediate!, tables: tables,
                                                pipeline: pipelines.resampleHorizontal)
                }
            }
        }
        // The provider surface is no longer read. It is emptied here, not only dropped: anything that
        // still refers to it (the local context was built on an image of it) would otherwise keep its
        // 16 B per source pixel under the stage's surfaces to the end of the item.
        _ = surface?.setPurgeableState(.empty)
        surface = nil
        let graphMilliseconds = Int((MetalRenderContext.now() - graphStart) * 1000)

        // 2. The vertical pass into the output-size surface.
        let verticalStart = MetalRenderContext.now()
        let outputSurface: any MTLTexture
        if vertical.isIdentity {
            outputSurface = intermediate!
        } else {
            let resized = try context.makeStageTexture(width: output.width, height: output.height)
            do {
                let tables = try context.makeResampleTables(vertical)
                var row = 0
                while row < output.height {
                    try Self.checkpoint(&bands, isCancelled: isCancelled, safePoint: safePoint)
                    let rows = min(bandRows, output.height - row)
                    try context.resampleVertical(source: intermediate!, destination: resized, tables: tables, firstRow: row, rows: rows,
                                                 pipeline: pipelines.resampleVertical)
                    row += rows
                }
            } catch {
                _ = resized.setPurgeableState(.empty)
                throw error
            }
            outputSurface = resized
            _ = intermediate?.setPurgeableState(.empty)
        }
        intermediate = nil
        // The output surface lives until the transform below is done.
        defer { _ = outputSurface.setPurgeableState(.empty) }
        exportItemGPUBytes.withLock { $0 += output.pixels * ExportItemDescriptor.floatSurfaceBytesPerPixel }
        let resizeMilliseconds = Int((MetalRenderContext.now() - verticalStart) * 1000)

        // 3. Output sharpening, first pass: the horizontally blurred Y′ plane.
        let sharpenStart = MetalRenderContext.now()
        var sharpener: MetalRenderContext.SharpenResources?
        defer { _ = sharpener?.luminance.setPurgeableState(.empty) }
        if let parameters = plan.sharpening {
            let resources = try context.makeSharpenResources(parameters, width: output.width, height: output.height)
            sharpener = resources
            exportItemGPUBytes.withLock { $0 += output.pixels * 4 }
            var row = 0
            while row < output.height {
                try Self.checkpoint(&bands, isCancelled: isCancelled, safePoint: safePoint)
                let rows = min(bandRows, output.height - row)
                try context.sharpenLuminance(source: outputSurface, resources: resources, firstRow: row, rows: rows,
                                             pipeline: pipelines.sharpenLuminance)
                row += rows
            }
        }
        let sharpenMilliseconds = Int((MetalRenderContext.now() - sharpenStart) * 1000)

        // S21c: the mark's layer at the output size (CPU; the same code as the placement preview).
        let watermarkStart = MetalRenderContext.now()
        var mark: (layer: WatermarkLayer, texture: any MTLTexture)?
        defer { _ = mark?.texture.setPurgeableState(.empty) }
        var watermarkProvenance: WatermarkProvenance?
        if let input = target.watermark {
            try Self.checkpoint(&bands, isCancelled: isCancelled, safePoint: safePoint)
            let built = try WatermarkRenderer.build(input, outputSize: output)
            watermarkProvenance = built.provenance
            if let layer = built.layer { mark = (layer, try context.uploadWatermarkLayer(layer)) }
        }
        let watermarkMilliseconds = Int((MetalRenderContext.now() - watermarkStart) * 1000)

        // 4. Destination transform and quantization, per output band.
        let transformStart = MetalRenderContext.now()
        let outputSpace = OutputColorSpaces.renderSpace(target.colorEncoding)
        let bytesPerSample = target.bitDepth / 8
        let rowBytes = output.width * OutputRaster.channels * bytesPerSample
        guard let buffer = context.device.makeBuffer(length: rowBytes * output.height, options: .storageModeShared) else {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "could not allocate the \(output.width)x\(output.height) output raster")
        }
        exportItemGPUBytes.withLock { $0 += rowBytes * output.height }
        try autoreleasepool {
            var encodedBands: [Int: any MTLTexture] = [:]
            var linearBands: [Int: any MTLTexture] = [:]
            var markedBands: [Int: any MTLTexture] = [:]
            defer {
                for band in encodedBands.values { _ = band.setPurgeableState(.empty) }
                for band in linearBands.values { _ = band.setPurgeableState(.empty) }
                for band in markedBands.values { _ = band.setPurgeableState(.empty) }
            }
            let linearImage = sharpener == nil ? context.topDownImage(outputSurface) : nil
            var row = 0
            while row < output.height {
                try Self.checkpoint(&bands, isCancelled: isCancelled, safePoint: safePoint)
                let rows = min(bandRows, output.height - row)
                let band: any MTLTexture
                if let existing = encodedBands[rows] {
                    band = existing
                } else {
                    band = try context.makeStageTexture(width: output.width, height: rows)
                    encodedBands[rows] = band
                }
                if let mark, mark.layer.intersects(rows: row..<(row + rows)) {
                    // S21c: composite the mark in linear light, then the destination transform.
                    let markedBand: any MTLTexture
                    if let existing = markedBands[rows] {
                        markedBand = existing
                    } else {
                        markedBand = try context.makeStageTexture(width: output.width, height: rows)
                        markedBands[rows] = markedBand
                    }
                    if let sharpener {
                        let linearBand: any MTLTexture
                        if let existing = linearBands[rows] {
                            linearBand = existing
                        } else {
                            linearBand = try context.makeStageTexture(width: output.width, height: rows)
                            linearBands[rows] = linearBand
                        }
                        try context.sharpenBand(source: outputSurface, resources: sharpener, destination: linearBand, firstRow: row, rows: rows,
                                                pipeline: pipelines.sharpen)
                        try context.watermarkBand(source: linearBand, sourceFirstRow: 0, imageFirstRow: row, rows: rows, layer: mark.layer,
                                                  layerTexture: mark.texture, destination: markedBand, pipeline: pipelines.watermarkOver)
                    } else {
                        try context.watermarkBand(source: outputSurface, sourceFirstRow: row, imageFirstRow: row, rows: rows, layer: mark.layer,
                                                  layerTexture: mark.texture, destination: markedBand, pipeline: pipelines.watermarkOver)
                    }
                    try context.renderLinearBandToOutput(
                        linearBand: markedBand, firstRow: row, rows: rows, band: band, quantize: quantize, output: buffer, rowBytes: rowBytes,
                        bitDepth: target.bitDepth, colorSpace: outputSpace
                    )
                } else if let sharpener {
                    let linearBand: any MTLTexture
                    if let existing = linearBands[rows] {
                        linearBand = existing
                    } else {
                        linearBand = try context.makeStageTexture(width: output.width, height: rows)
                        linearBands[rows] = linearBand
                    }
                    try context.renderSharpenedExportBand(
                        source: outputSurface, resources: sharpener, firstRow: row, rows: rows, linearBand: linearBand, band: band,
                        sharpen: pipelines.sharpen, quantize: quantize, output: buffer, rowBytes: rowBytes, bitDepth: target.bitDepth,
                        colorSpace: outputSpace
                    )
                } else if let linearImage {
                    try context.renderExportBand(
                        linearImage, imageHeight: output.height, firstRow: row, rows: rows, band: band, quantize: quantize, output: buffer,
                        rowBytes: rowBytes, bitDepth: target.bitDepth, colorSpace: outputSpace
                    )
                }
                row += rows
            }
        }
        let transformMilliseconds = Int((MetalRenderContext.now() - transformStart) * 1000)
        let raster = OutputRaster(
            width: output.width, height: output.height, bitsPerSample: target.bitDepth, rowBytes: rowBytes,
            bytes: UnsafeMutableRawBufferPointer(start: buffer.contents(), count: rowBytes * output.height), owner: PurgedOnRelease(buffer),
            colorEncoding: target.colorEncoding
        )
        // "graph" (returned separately) includes the horizontal pass, which runs inside each graph
        // band's command buffer; "resize" is the vertical pass.
        var milliseconds = ["transform": transformMilliseconds]
        if plan.resizes { milliseconds["resize"] = resizeMilliseconds }
        if plan.sharpening != nil { milliseconds["sharpen"] = sharpenMilliseconds }
        if target.watermark != nil { milliseconds["watermark"] = watermarkMilliseconds }
        return OutputStageResult(raster: raster, bands: bands, graphMilliseconds: graphMilliseconds, stageMilliseconds: milliseconds,
                                 watermark: watermarkProvenance)
    }
}

extension MetalRenderContext {
    /// The CPU-built taps of one axis as Metal buffers.
    struct ResampleTables {
        let bounds: any MTLBuffer
        let weights: any MTLBuffer
        let tapCount: Int
    }

    /// The Gaussian weights and the Y′ plane of one sharpening run.
    struct SharpenResources {
        let weights: any MTLBuffer
        let radius: Int
        let amount: Float
        /// R32Float, output size: the horizontally blurred Y′.
        let luminance: any MTLTexture
    }

    /// A private RGBA32Float texture of the output stage.
    func makeStageTexture(width: Int, height: Int, format: MTLPixelFormat = .rgba32Float, shared: Bool = false) throws(PhotoError) -> any MTLTexture {
        guard width > 0, height > 0, width <= ExportLimits.maximumDimension, height <= ExportLimits.maximumDimension else {
            throw PhotoError(.invalidInput, safeDiagnostic: "output stage surface \(width)x\(height) is outside 1...16384")
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        descriptor.usage = format == .rgba32Float ? [.shaderRead, .shaderWrite, .renderTarget] : [.shaderRead, .shaderWrite]
        descriptor.storageMode = shared ? .shared : .private
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "could not allocate a \(width)x\(height) output stage surface")
        }
        return texture
    }

    func makeResampleTables(_ plan: LanczosAxisPlan) throws(PhotoError) -> ResampleTables {
        let bounds = plan.bounds.withUnsafeBytes { bytes in
            bytes.baseAddress.flatMap { device.makeBuffer(bytes: $0, length: bytes.count, options: .storageModeShared) }
        }
        let weights = plan.weights.withUnsafeBytes { bytes in
            bytes.baseAddress.flatMap { device.makeBuffer(bytes: $0, length: bytes.count, options: .storageModeShared) }
        }
        guard let bounds, let weights else {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "could not allocate the resize tables")
        }
        return ResampleTables(bounds: bounds, weights: weights, tapCount: plan.tapCount)
    }

    func makeSharpenResources(_ parameters: OutputSharpenParameters, width: Int, height: Int) throws(PhotoError) -> SharpenResources {
        let values = OutputSharpenReference.gaussianWeights(sigma: parameters.sigma)
        let weights = values.withUnsafeBytes { bytes in
            bytes.baseAddress.flatMap { device.makeBuffer(bytes: $0, length: bytes.count, options: .storageModeShared) }
        }
        guard let weights else {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "could not allocate the sharpening weights")
        }
        let luminance = try makeStageTexture(width: width, height: height, format: .r32Float)
        return SharpenResources(weights: weights, radius: parameters.radius, amount: Float(parameters.amount), luminance: luminance)
    }

    /// One command buffer with one compute pass, through the gate; blocking (heavy lane only).
    /// (Internal since S21c: the watermark composite uses it too.)
    func runCompute(_ what: String, _ encode: (any MTLComputeCommandEncoder) -> Void) throws {
        gate.acquireBlocking()
        defer { gate.release() }
        guard let buffer = queue.makeCommandBuffer(), let encoder = buffer.makeComputeCommandEncoder() else {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "could not encode \(what)")
        }
        encode(encoder)
        encoder.endEncoding()
        buffer.commit()
        buffer.waitUntilCompleted()
        if buffer.status == .error {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "\(what) command buffer failed")
        }
    }

    private static func dispatch(_ encoder: any MTLComputeCommandEncoder, width: Int, height: Int) {
        let threads = MTLSize(width: 16, height: 16, depth: 1)
        let groups = MTLSize(width: (width + 15) / 16, height: (height + 15) / 16, depth: 1)
        encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: threads)
    }

    private static func encodeResample(
        _ encoder: any MTLComputeCommandEncoder, pipeline: any MTLComputePipelineState, source: any MTLTexture, destination: any MTLTexture,
        tables: ResampleTables, rows: Int, firstRow: Int
    ) {
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(source, index: 0)
        encoder.setTexture(destination, index: 1)
        encoder.setBuffer(tables.bounds, offset: 0, index: 0)
        encoder.setBuffer(tables.weights, offset: 0, index: 1)
        var geometry = SIMD4<UInt32>(UInt32(destination.width), UInt32(rows), UInt32(firstRow), UInt32(tables.tapCount))
        encoder.setBytes(&geometry, length: MemoryLayout<SIMD4<UInt32>>.size, index: 2)
        dispatch(encoder, width: destination.width, height: rows)
    }

    /// One graph band: top-down rows `[firstRow, firstRow + rows)` of `image` (Core Image
    /// coordinates, height `imageHeight`) into `band` as **linear Rec. 2020, unclamped**, then
    /// either the horizontal resample (`tables`) or a plain copy into rows `firstRow…` of `target`.
    /// One command buffer, blocking.
    func renderLinearBand(
        _ image: CIImage, imageHeight: Int, firstRow: Int, rows: Int, band: any MTLTexture, into target: any MTLTexture,
        tables: ResampleTables?, pipeline: (any MTLComputePipelineState)?
    ) throws {
        gate.acquireBlocking()
        defer { gate.release() }
        guard let buffer = queue.makeCommandBuffer() else {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "could not create a command buffer")
        }
        let rect = CGRect(x: 0, y: imageHeight - firstRow - rows, width: band.width, height: rows)
        let destination = Self.topDownDestination(band, commandBuffer: buffer, colorSpace: WorkingSpaces.linearRec2020, clamped: false)
        do {
            _ = try exportGraphContext.startTask(toRender: image, from: rect, to: destination, at: .zero)
        } catch {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "an export band could not be encoded")
        }
        try Self.encodeBandStore(buffer, band: band, firstRow: firstRow, rows: rows, into: target, tables: tables, pipeline: pipeline)
        buffer.commit()
        buffer.waitUntilCompleted()
        if buffer.status == .error {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "export band command buffer failed")
        }
    }

    /// The second half of a graph band: the horizontal resample of the band's rows (`tables`) or a
    /// plain copy into rows `firstRow…` of `target`, encoded into `buffer`.
    private static func encodeBandStore(
        _ buffer: any MTLCommandBuffer, band: any MTLTexture, firstRow: Int, rows: Int, into target: any MTLTexture, tables: ResampleTables?,
        pipeline: (any MTLComputePipelineState)?
    ) throws {
        if let tables {
            guard let pipeline, let encoder = buffer.makeComputeCommandEncoder() else {
                throw PhotoError(.resourceUnavailable, safeDiagnostic: "could not encode the horizontal resize")
            }
            encodeResample(encoder, pipeline: pipeline, source: band, destination: target, tables: tables, rows: rows, firstRow: firstRow)
            encoder.endEncoding()
        } else {
            guard let blit = buffer.makeBlitCommandEncoder() else {
                throw PhotoError(.resourceUnavailable, safeDiagnostic: "could not encode the band copy")
            }
            blit.copy(from: band, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: band.width, height: rows, depth: 1), to: target, destinationSlice: 0, destinationLevel: 0,
                      destinationOrigin: MTLOrigin(x: 0, y: firstRow, z: 0))
            blit.endEncoding()
        }
    }

    /// INT-1: a band already filled (by S16's geometry tiles, each in its own completed command
    /// buffer) into the stage's intermediate: its horizontal pass (`tables`) or a plain copy into
    /// rows `firstRow…` of `target`. One command buffer through the gate; blocking.
    func storeLinearBand(
        _ band: any MTLTexture, firstRow: Int, rows: Int, into target: any MTLTexture, tables: ResampleTables?,
        pipeline: (any MTLComputePipelineState)?
    ) throws {
        gate.acquireBlocking()
        defer { gate.release() }
        guard let buffer = queue.makeCommandBuffer() else {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "could not create a command buffer")
        }
        try Self.encodeBandStore(buffer, band: band, firstRow: firstRow, rows: rows, into: target, tables: tables, pipeline: pipeline)
        buffer.commit()
        buffer.waitUntilCompleted()
        if buffer.status == .error {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "export band command buffer failed")
        }
    }

    /// The horizontal pass of rows `[firstRow, firstRow + rows)`, read from a band texture whose
    /// row 0 is `firstRow` (the export path does this inside ``renderLinearBand``; tests call it).
    func resampleHorizontal(
        band: any MTLTexture, destination: any MTLTexture, tables: ResampleTables, firstRow: Int, rows: Int,
        pipeline: (any MTLComputePipelineState)?
    ) throws {
        guard let pipeline else { throw Self.unavailable("the export resize kernel is missing") }
        try runCompute("the horizontal resize") { encoder in
            Self.encodeResample(encoder, pipeline: pipeline, source: band, destination: destination, tables: tables, rows: rows, firstRow: firstRow)
        }
    }

    /// The vertical pass of output rows `[firstRow, firstRow + rows)`.
    func resampleVertical(
        source: any MTLTexture, destination: any MTLTexture, tables: ResampleTables, firstRow: Int, rows: Int,
        pipeline: (any MTLComputePipelineState)?
    ) throws {
        guard let pipeline else { throw Self.unavailable("the export resize kernel is missing") }
        try runCompute("the vertical resize") { encoder in
            Self.encodeResample(encoder, pipeline: pipeline, source: source, destination: destination, tables: tables, rows: rows, firstRow: firstRow)
        }
    }

    /// The horizontally blurred Y′ of rows `[firstRow, firstRow + rows)` of `source`.
    func sharpenLuminance(
        source: any MTLTexture, resources: SharpenResources, firstRow: Int, rows: Int, pipeline: (any MTLComputePipelineState)?
    ) throws {
        guard let pipeline else { throw Self.unavailable("the output sharpening kernel is missing") }
        try runCompute("the sharpening luminance pass") { encoder in
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(source, index: 0)
            encoder.setTexture(resources.luminance, index: 1)
            encoder.setBuffer(resources.weights, offset: 0, index: 0)
            var geometry = SIMD4<UInt32>(UInt32(source.width), UInt32(rows), UInt32(firstRow), UInt32(resources.radius))
            encoder.setBytes(&geometry, length: MemoryLayout<SIMD4<UInt32>>.size, index: 1)
            Self.dispatch(encoder, width: source.width, height: rows)
        }
    }

    private static func encodeSharpen(
        _ encoder: any MTLComputeCommandEncoder, pipeline: any MTLComputePipelineState, source: any MTLTexture, resources: SharpenResources,
        destination: any MTLTexture, firstRow: Int, rows: Int
    ) {
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(source, index: 0)
        encoder.setTexture(resources.luminance, index: 1)
        encoder.setTexture(destination, index: 2)
        encoder.setBuffer(resources.weights, offset: 0, index: 0)
        var geometry = SIMD4<UInt32>(UInt32(source.width), UInt32(rows), UInt32(firstRow), UInt32(resources.radius))
        encoder.setBytes(&geometry, length: MemoryLayout<SIMD4<UInt32>>.size, index: 1)
        var parameters = SIMD4<Float>(resources.amount, 0, 0, 0)
        encoder.setBytes(&parameters, length: MemoryLayout<SIMD4<Float>>.size, index: 2)
        dispatch(encoder, width: source.width, height: rows)
    }

    /// Rows `[firstRow, firstRow + rows)` of the sharpened linear image into `destination` at row 0.
    func sharpenBand(
        source: any MTLTexture, resources: SharpenResources, destination: any MTLTexture, firstRow: Int, rows: Int,
        pipeline: (any MTLComputePipelineState)?
    ) throws {
        guard let pipeline else { throw Self.unavailable("the output sharpening kernel is missing") }
        try runCompute("the output sharpening") { encoder in
            Self.encodeSharpen(encoder, pipeline: pipeline, source: source, resources: resources, destination: destination,
                               firstRow: firstRow, rows: rows)
        }
    }

    /// One sharpened output band: the sharpening kernel into `linearBand` (its own command buffer,
    /// completed first, so Core Image never reads a band that is still being written, whatever
    /// buffers it uses internally), then Core Image's transform of that band into `band` in
    /// `colorSpace` (clamped) and the quantizer into `output` at row `firstRow`. Blocking.
    func renderSharpenedExportBand(
        source: any MTLTexture, resources: SharpenResources, firstRow: Int, rows: Int, linearBand: any MTLTexture, band: any MTLTexture,
        sharpen: (any MTLComputePipelineState)?, quantize: any MTLComputePipelineState, output: any MTLBuffer, rowBytes: Int, bitDepth: Int,
        colorSpace: ExportBandSpace
    ) throws {
        try sharpenBand(source: source, resources: resources, destination: linearBand, firstRow: firstRow, rows: rows, pipeline: sharpen)
        try renderLinearBandToOutput(linearBand: linearBand, firstRow: firstRow, rows: rows, band: band, quantize: quantize, output: output,
                                     rowBytes: rowBytes, bitDepth: bitDepth, colorSpace: colorSpace)
    }

    /// Core Image's transform of a completed linear band (row 0 = output row `firstRow`) into `band`
    /// in `colorSpace` (clamped), then the quantizer into `output` at row `firstRow`. Blocking.
    /// (S21c split this out of ``renderSharpenedExportBand``; the sharpened path is unchanged.)
    func renderLinearBandToOutput(
        linearBand: any MTLTexture, firstRow: Int, rows: Int, band: any MTLTexture, quantize: any MTLComputePipelineState,
        output: any MTLBuffer, rowBytes: Int, bitDepth: Int, colorSpace: ExportBandSpace
    ) throws {
        gate.acquireBlocking()
        defer { gate.release() }
        guard let buffer = queue.makeCommandBuffer() else {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "could not create a command buffer")
        }
        let image = topDownImage(linearBand)
        let destination = Self.topDownDestination(band, commandBuffer: buffer, colorSpace: colorSpace.colorSpace, clamped: colorSpace.clamped)
        do {
            _ = try exportGraphContext.startTask(toRender: image, from: CGRect(x: 0, y: 0, width: band.width, height: rows),
                                                 to: destination, at: .zero)
        } catch {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "an export band could not be encoded")
        }
        guard let encoder = buffer.makeComputeCommandEncoder() else {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "could not encode the quantizer")
        }
        encodeQuantize(encoder, pipeline: quantize, source: band, rows: rows, firstRow: firstRow, output: output, rowBytes: rowBytes,
                       bitDepth: bitDepth, encode: colorSpace.encode?.arguments ?? .none)
        buffer.commit()
        buffer.waitUntilCompleted()
        if buffer.status == .error {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "export band command buffer failed")
        }
    }

    // MARK: Test and measurement entries (T21-6, T21-7, M21-4)

    /// Uploads a 4-channel CPU image into a shared float texture.
    func uploadForTesting(_ image: FloatImage) throws -> any MTLTexture {
        guard image.channels == 4 else { throw PhotoError(.invalidInput, safeDiagnostic: "the kernels take RGBA float images") }
        let texture = try makeStageTexture(width: image.width, height: image.height, shared: true)
        image.samples.withUnsafeBytes { bytes in
            texture.replace(region: MTLRegionMake2D(0, 0, image.width, image.height), mipmapLevel: 0, withBytes: bytes.baseAddress!,
                            bytesPerRow: image.width * 16)
        }
        return texture
    }

    /// Reads a shared RGBA32Float texture back.
    func downloadForTesting(_ texture: any MTLTexture) -> FloatImage {
        var samples = [Float](repeating: 0, count: texture.width * texture.height * 4)
        samples.withUnsafeMutableBytes { bytes in
            texture.getBytes(bytes.baseAddress!, bytesPerRow: texture.width * 16,
                             from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
        }
        return FloatImage(width: texture.width, height: texture.height, channels: 4, samples: samples)
    }

    /// OP-RESIZE-1 with the Metal kernels on a CPU image, in bands of `bandRows` source rows
    /// (horizontal) and output rows (vertical), exactly as the export stage dispatches them.
    func resizeForTesting(_ image: FloatImage, to size: OutputPixelSize, bandRows: Int = ExportLimits.bandRows) throws -> FloatImage {
        let horizontal = LanczosAxisPlan(inputSize: image.width, outputSize: size.width)
        let vertical = LanczosAxisPlan(inputSize: image.height, outputSize: size.height)
        var middle = try makeStageTexture(width: size.width, height: image.height, shared: true)
        if horizontal.isIdentity {
            middle = try uploadForTesting(image)
        } else {
            let tables = try makeResampleTables(horizontal)
            var row = 0
            while row < image.height {
                let rows = min(bandRows, image.height - row)
                let band = try uploadForTesting(image.rows(row..<(row + rows)))
                try resampleHorizontal(band: band, destination: middle, tables: tables, firstRow: row, rows: rows,
                                       pipeline: outputStage.resampleHorizontal)
                row += rows
            }
        }
        if vertical.isIdentity { return downloadForTesting(middle) }
        let target = try makeStageTexture(width: size.width, height: size.height, shared: true)
        let tables = try makeResampleTables(vertical)
        var row = 0
        while row < size.height {
            let rows = min(bandRows, size.height - row)
            try resampleVertical(source: middle, destination: target, tables: tables, firstRow: row, rows: rows,
                                 pipeline: outputStage.resampleVertical)
            row += rows
        }
        return downloadForTesting(target)
    }

    /// OP-OUTPUT-SHARPEN-1 with the Metal kernels on a CPU image, in bands of `bandRows` rows.
    func sharpenForTesting(_ image: FloatImage, parameters: OutputSharpenParameters, bandRows: Int = ExportLimits.bandRows) throws -> FloatImage {
        let source = try uploadForTesting(image)
        let resources = try makeSharpenResources(parameters, width: image.width, height: image.height)
        var row = 0
        while row < image.height {
            let rows = min(bandRows, image.height - row)
            try sharpenLuminance(source: source, resources: resources, firstRow: row, rows: rows, pipeline: outputStage.sharpenLuminance)
            row += rows
        }
        var output = FloatImage(width: image.width, height: image.height, channels: 4)
        row = 0
        while row < image.height {
            let rows = min(bandRows, image.height - row)
            let band = try makeStageTexture(width: image.width, height: rows, shared: true)
            try sharpenBand(source: source, resources: resources, destination: band, firstRow: row, rows: rows, pipeline: outputStage.sharpen)
            let values = downloadForTesting(band)
            output.samples.replaceSubrange((row * image.width * 4)..<((row + rows) * image.width * 4), with: values.samples)
            row += rows
        }
        return output
    }
}

// MARK: INT-1 test and measurement entry

extension DevelopRenderEngine {
    /// Test and measurement entry (INT-1; T-INT1-1…4): the export path after the provider render,
    /// with a CPU **linear Rec. 2020** RGBA image standing in for the provider surface: the same
    /// geometry plan, frame, stage plan, local context, stage input (whole-frame bands, or S16's
    /// tiles with a geometry node) and output stage as `renderForExport`, then the destination
    /// transform into `colorEncoding` and the quantizer. `banding` varies the bands and tiles.
    /// Blocking; the caller holds no lease (tests only).
    func renderOutputStageForTesting(
        _ image: FloatImage, values: DevelopValues, resize: ExportResizeSettings, sharpening: ExportSharpeningSettings,
        watermark: WatermarkRenderInput? = nil, bitDepth: Int = 16, colorEncoding: OutputColorEncoding = .srgb,
        banding: OutputStageBanding = .standard
    ) throws -> (raster: OutputRaster, plan: OutputStagePlan, bands: Int) {
        guard let quantize = context.quantizeRGB else {
            throw context.computeUnavailable ?? MetalRenderContext.unavailable("the export quantizer kernel is missing")
        }
        try DevelopGraph.preflight(values, kernels: kernels, kernelError: kernelError, looks: cameraLooks)
        // S17b (batch B1-H): the lens operations' distortion and lateral CA are part of the plan.
        let plan = GeometryPlan(values: values, sourceWidth: image.width, sourceHeight: image.height)
        let frame = exportFrame(plan)
        let stagePlan = try outputStagePlan(resize: resize, sharpening: sharpening, watermark: watermark != nil,
                                            width: frame.width, height: frame.height)
        var surface: (any MTLTexture)? = try context.uploadForTesting(image)
        let local = try autoreleasepool {
            try exportLocalContext(values: values, image: context.topDownImage(surface!), clarity: nil, isCancelled: { false })
        }
        let result = try renderThroughOutputStage(
            OutputStageTarget(bitDepth: bitDepth, colorEncoding: colorEncoding, watermark: watermark), plan: stagePlan, surface: &surface,
            quantize: quantize, input: outputStageInput(values, plan: plan, local: local), banding: banding,
            isCancelled: { false }, safePoint: { _ in }
        )
        return (result.raster, stagePlan, result.bands)
    }
}
