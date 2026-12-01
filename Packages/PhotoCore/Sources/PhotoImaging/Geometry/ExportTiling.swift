import CoreGraphics
import CoreImage
import Foundation
import Metal
import PhotoDomain

/// Export tiling for a geometry node (S16 brief section 3; C16-11): the output is rendered in
/// **512 × 512 output tiles**, never in full-width row bands. A rotated 512-row band would read
/// nearly the whole source at 45°; a tile reads only its own source bounding box plus two taps
/// (and, for later neighborhood operators, their halos), which Core Image requests through the
/// geometry kernel's region-of-interest callback.
///
/// The tiles of one 512-row output band are rendered one after another (one command buffer
/// each) into the same float band texture S06 already uses, and the band is then quantized by
/// S06's `trQuantizeRGB`. The export's memory phases are therefore S06's, plus one tile's
/// intermediates (``Estimate``).
///
/// INT-1: with an output stage (resize, output sharpening, watermark) the same tiles are rendered
/// into linear, unclamped bands that feed the stage's horizontal pass instead of the quantizer
/// (`OutputStageInput.geometryTiles`, OutputStage.swift).
public enum GeometryExportTiling {
    public static let tileSize = 512

    /// The tiles of an output of `width × height` pixels, band by band from the top, left to
    /// right; every tile of a band has the band's full height (`ExportLimits.bandRows` rows, fewer
    /// in the last band).
    public static func bands(outputWidth width: Int, outputHeight height: Int, tile: Int = tileSize, bandRows: Int = ExportLimits.bandRows) -> [[PixelRect]] {
        guard width > 0, height > 0, tile > 0, bandRows > 0 else { return [] }
        var bands: [[PixelRect]] = []
        var row = 0
        while row < height {
            let rows = min(bandRows, height - row)
            var tiles: [PixelRect] = []
            var column = 0
            while column < width {
                let columns = min(tile, width - column)
                tiles.append(PixelRect(x: column, y: row, width: columns, height: rows))
                column += columns
            }
            bands.append(tiles)
            row += rows
        }
        return bands
    }

    /// The Float64 anchor of a tile: its center pixel (integer coordinates).
    public static func anchor(of tile: PixelRect) -> GeometryPoint {
        GeometryPoint(x: Double(tile.x + tile.width / 2), y: Double(tile.y + tile.height / 2))
    }

    /// The estimated memory of one export with a geometry node, by phase (bytes). Seeds for the
    /// phase-2 measurement; the provider phase is S06's and stays the peak.
    public struct Estimate: Sendable, Hashable {
        /// The float32 pre-geometry surface of the whole source (16 B per pixel; S06).
        public let surfaceBytes: Int
        /// The packed RGB output raster.
        public let rasterBytes: Int
        /// One float band of the output (output width × 512 × 16 B; S06).
        public let bandBytes: Int
        /// The largest source bounding box of one tile (with `halo`), as float32 RGBA, times the
        /// two intermediates Core Image may hold for it.
        public let tileIntermediateBytes: Int
        public let largestTileSource: PixelRect

        /// surface + raster + band + tile intermediates.
        public var graphPhaseBytes: Int { surfaceBytes + rasterBytes + bandBytes + tileIntermediateBytes }
    }

    public static func estimate(plan: GeometryPlan, bitDepth: Int, halo: Int = 0) -> Estimate {
        var largest = PixelRect(x: 0, y: 0, width: 0, height: 0)
        for band in bands(outputWidth: plan.outputWidth, outputHeight: plan.outputHeight) {
            for tile in band {
                let source = plan.sourceBounds(ofOutput: tile, halo: halo)
                if source.width * source.height > largest.width * largest.height { largest = source }
            }
        }
        let bytesPerSample = bitDepth > 8 ? 2 : 1
        return Estimate(
            surfaceBytes: plan.sourceWidth * plan.sourceHeight * 16,
            rasterBytes: plan.outputWidth * plan.outputHeight * 3 * bytesPerSample,
            bandBytes: plan.outputWidth * min(ExportLimits.bandRows, plan.outputHeight) * 16,
            tileIntermediateBytes: largest.width * largest.height * 16 * 2,
            largestTileSource: largest
        )
    }
}

extension MetalRenderContext {
    /// One output tile of `image` (the composed graph output for this tile, Core Image
    /// coordinates, origin bottom-left, height `outputHeight`) into `band` at the tile's column,
    /// in sRGB, clamped. The tile has the band's full height. One command buffer; blocking; heavy
    /// lane only.
    /// Rehearsal (S16 x S21a): `colorSpace` is the output encoding's space, as in the band path.
    /// INT-1: the output stage renders the tiles as linear Rec. 2020, unclamped (`clamped: false`),
    /// exactly as its whole-frame graph bands (`renderLinearBand`).
    func renderExportTile(
        _ image: CIImage, outputHeight: Int, tile: PixelRect, band: any MTLTexture, colorSpace: ExportBandSpace = .srgb
    ) throws {
        gate.acquireBlocking()
        defer { gate.release() }
        guard let buffer = queue.makeCommandBuffer() else {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "could not create a command buffer")
        }
        let rect = CGRect(x: tile.x, y: outputHeight - tile.maxY, width: tile.width, height: tile.height)
        let destination = Self.topDownDestination(band, commandBuffer: buffer, colorSpace: colorSpace.colorSpace, clamped: colorSpace.clamped)
        do {
            _ = try exportGraphContext.startTask(toRender: image, from: rect, to: destination, at: CGPoint(x: tile.x, y: 0))
        } catch {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "an export tile could not be encoded")
        }
        buffer.commit()
        buffer.waitUntilCompleted()
        if buffer.status == .error {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "export tile command buffer failed")
        }
    }

    /// Quantizes a finished band (rows `[firstRow, firstRow + rows)` of the output) into `output`
    /// with S06's kernel. `colorSpace` is the space the band was rendered into (ADR-112: a linear
    /// Adobe RGB band is encoded by the kernel). One command buffer; blocking.
    func quantizeExportBand(
        _ band: any MTLTexture, rows: Int, firstRow: Int, quantize: any MTLComputePipelineState, output: any MTLBuffer, rowBytes: Int,
        bitDepth: Int, colorSpace: ExportBandSpace
    ) throws {
        gate.acquireBlocking()
        defer { gate.release() }
        guard let buffer = queue.makeCommandBuffer(), let encoder = buffer.makeComputeCommandEncoder() else {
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
}
