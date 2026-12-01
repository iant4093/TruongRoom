import CoreGraphics
import Foundation
import Metal
import os
import PhotoContracts
import PhotoDomain

/// The composite of OP-WATERMARK-1 (S21c; C21-9): `out.rgb = layer.rgb + base.rgb · (1 − layer.a)`,
/// `out.a = base.a`, in **linear working RGB** (linear Rec. 2020), after output sharpening and
/// before the destination transform. The layer holds `rgb = C·α·o` and `a = α·o`, so this is
/// `C·α·o + base·(1 − α·o)` (S21 brief section 4).
///
/// The composite is per pixel, so the export applies it band by band (the bands of the output
/// stage's transform step) and a banded run gives exactly the bits of a whole-frame run; the CPU
/// reference below is the definition, and the Metal kernel `trWatermarkOver` must match it to
/// 1e-6 (T21-9; it may fuse the multiply-add).
enum WatermarkCompositor {
    /// Composites `layer` over rows `[firstRow, firstRow + image.height)` of the output held in
    /// `image` (a band whose row 0 is output row `firstRow`; 4 channels, linear). Pure CPU.
    static func composite(_ image: inout FloatImage, firstRow: Int, layer: WatermarkLayer) {
        precondition(image.channels == 4 && layer.image.channels == 4, "the composite takes RGBA float images")
        let top = max(firstRow, layer.originY), bottom = min(firstRow + image.height, layer.originY + layer.height)
        let left = max(0, layer.originX), right = min(image.width, layer.originX + layer.width)
        guard top < bottom, left < right else { return }
        let layerWidth = layer.width, layerX = layer.originX, layerY = layer.originY
        let imageWidth = image.width
        layer.image.samples.withUnsafeBufferPointer { mark in
            image.samples.withUnsafeMutableBufferPointer { base in
                for y in top..<bottom {
                    let markRow = (y - layerY) * layerWidth
                    let baseRow = (y - firstRow) * imageWidth
                    for x in left..<right {
                        let m = (markRow + x - layerX) * 4
                        let b = (baseRow + x) * 4
                        let keep = 1 - mark[m + 3]
                        base[b] = mark[m] + base[b] * keep
                        base[b + 1] = mark[m + 1] + base[b + 1] * keep
                        base[b + 2] = mark[m + 2] + base[b + 2] * keep
                    }
                }
            }
        }
    }

    /// The whole image composited in bands of `bandRows` (tests prove banded = whole, bit for bit).
    static func compositeInBands(_ image: FloatImage, layer: WatermarkLayer, bandRows: Int) -> FloatImage {
        var output = image
        var row = 0
        while row < image.height {
            let rows = min(bandRows, image.height - row)
            var band = image.rows(row..<(row + rows))
            composite(&band, firstRow: row, layer: layer)
            output.samples.replaceSubrange((row * image.width * 4)..<((row + rows) * image.width * 4), with: band.samples)
            row += rows
        }
        return output
    }
}

extension MetalRenderContext {
    /// The mark's layer as a shared RGBA32Float texture (uploaded once per item).
    func uploadWatermarkLayer(_ layer: WatermarkLayer) throws -> any MTLTexture {
        try uploadForTesting(layer.image)
    }

    /// Rows `[imageFirstRow, imageFirstRow + rows)` of the output, read from `source` starting at its
    /// row `sourceFirstRow`, composited with the mark into `destination` at row 0. One command
    /// buffer, blocking (the transform that follows reads `destination` only after it completed).
    func watermarkBand(
        source: any MTLTexture, sourceFirstRow: Int, imageFirstRow: Int, rows: Int, layer: WatermarkLayer, layerTexture: any MTLTexture,
        destination: any MTLTexture, pipeline: (any MTLComputePipelineState)?
    ) throws {
        guard let pipeline else { throw Self.unavailable("the watermark kernel is missing") }
        try runCompute("the watermark composite") { encoder in
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(source, index: 0)
            encoder.setTexture(layerTexture, index: 1)
            encoder.setTexture(destination, index: 2)
            var geometry = SIMD4<UInt32>(UInt32(destination.width), UInt32(rows), UInt32(sourceFirstRow), UInt32(imageFirstRow))
            encoder.setBytes(&geometry, length: MemoryLayout<SIMD4<UInt32>>.size, index: 0)
            var placement = SIMD4<Int32>(Int32(layer.originX), Int32(layer.originY), Int32(layer.width), Int32(layer.height))
            encoder.setBytes(&placement, length: MemoryLayout<SIMD4<Int32>>.size, index: 1)
            let threads = MTLSize(width: 16, height: 16, depth: 1)
            let groups = MTLSize(width: (destination.width + 15) / 16, height: (rows + 15) / 16, depth: 1)
            encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: threads)
        }
    }

    /// T21-9 / C2 entry: the Metal composite of `layer` over a CPU image, in bands of `bandRows`,
    /// exactly as the export dispatches it.
    func watermarkForTesting(_ image: FloatImage, layer: WatermarkLayer, bandRows: Int = ExportLimits.bandRows) throws -> FloatImage {
        let source = try uploadForTesting(image)
        let layerTexture = try uploadWatermarkLayer(layer)
        var output = image
        var row = 0
        while row < image.height {
            let rows = min(bandRows, image.height - row)
            let band = try makeStageTexture(width: image.width, height: rows, shared: true)
            try watermarkBand(source: source, sourceFirstRow: row, imageFirstRow: row, rows: rows, layer: layer, layerTexture: layerTexture,
                              destination: band, pipeline: outputStage.watermarkOver)
            let values = downloadForTesting(band)
            output.samples.replaceSubrange((row * image.width * 4)..<((row + rows) * image.width * 4), with: values.samples)
            row += rows
        }
        return output
    }
}

/// The placement preview of the Export workspace (S21c; S21 brief section 4): the mark composited
/// by the **same** layer and composite code as the export, over the selected photo's cached fit
/// or camera preview, at that preview's own size (so the mark has the same relative size and
/// position as in the file). It returns a `CGImage` the panel shows in an image view; AppMac never
/// touches Core Image or Metal. The panel labels it "Preview, not the exported file". Develop
/// never shows it.
///
/// Decoding and resizing a large logo is the slow part, so the last image layer is kept (one
/// entry, keyed by everything that shapes it); moving the anchor or changing an inset reuses it.
public final class WatermarkPreviewRenderer: Sendable {
    public struct Result: Sendable {
        public let image: CGImage
        public let placement: WatermarkPlacement
    }

    private struct LayerKey: Hashable {
        let specHash: String
        let text: String?
        let width: Int
        let height: Int
    }

    private let cache = OSAllocatedUnfairLock<(key: LayerKey, layer: WatermarkLayer?)?>(initialState: nil)

    public init() {}

    /// The preview of `input` over `base`, or the typed reason it cannot be drawn.
    public func render(base: CGImage, input: WatermarkRenderInput) throws -> Result {
        let width = base.width, height = base.height
        guard width > 0, height > 0, width * height <= 4_194_304 else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the preview image is outside 1…4 MP")
        }
        let size = OutputPixelSize(width: width, height: height)
        let key = LayerKey(specHash: input.specHash, text: input.text, width: width, height: height)
        let placement: WatermarkPlacement
        let layer: WatermarkLayer?
        if let cached = cache.withLock({ $0 }), cached.key == key {
            layer = cached.layer
            placement = try WatermarkRenderer.placement(input, outputSize: size)
        } else {
            let built = try WatermarkRenderer.build(input, outputSize: size)
            layer = built.layer
            placement = built.placement
            cache.withLock { $0 = (key, built.layer) }
        }
        guard let space = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020) else {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "linear Rec. 2020 is unavailable")
        }
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 32, bytesPerRow: width * 16, space: space,
                                      bitmapInfo: info)
        else { throw PhotoError(.resourceUnavailable, safeDiagnostic: "could not allocate the preview") }
        context.interpolationQuality = .none
        context.setBlendMode(.copy)
        context.draw(base, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = context.data else { throw PhotoError(.resourceUnavailable, safeDiagnostic: "the preview has no memory") }
        let count = width * height * 4
        let floats = data.bindMemory(to: Float.self, capacity: count)
        var image = FloatImage(width: width, height: height, channels: 4, samples: Array(UnsafeBufferPointer(start: floats, count: count)))
        if let layer { WatermarkCompositor.composite(&image, firstRow: 0, layer: layer) }
        let bytes = image.samples.withUnsafeBytes { Data($0) }
        guard let provider = CGDataProvider(data: bytes as CFData),
              let output = CGImage(width: width, height: height, bitsPerComponent: 32, bitsPerPixel: 128, bytesPerRow: width * 16, space: space,
                                   bitmapInfo: CGBitmapInfo(rawValue: info), provider: provider, decode: nil, shouldInterpolate: true,
                                   intent: .defaultIntent)
        else { throw PhotoError(.resourceUnavailable, safeDiagnostic: "could not make the preview image") }
        return Result(image: output, placement: placement)
    }
}
