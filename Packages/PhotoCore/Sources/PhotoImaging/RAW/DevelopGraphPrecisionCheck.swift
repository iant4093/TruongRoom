import CoreImage
import Foundation
import PhotoContracts
import PhotoDomain

// In RAW/ because it decodes with CIRAWFilter, which only PhotoImaging/RAW may use (Scripts/verify-dependencies.sh).
extension DevelopGraph {
    /// ADR-143's hosted check (tests only; app tests never touch Core Image themselves): decodes `rawURL` once with
    /// CIRAWFilter at about `longEdge` px on the long edge, reads it back as float32, and renders `values` through the
    /// graph from that same bitmap in Develop's half-float graph context and in the export's float32 graph context
    /// (`MetalRenderContext`'s own `graphContext` and `exportGraphContext`). Only the handoffs between kernels differ
    /// between the two renders. Returns both as top-down float RGBA in linear Rec.2020.
    ///
    /// ADR-140 on ADR-143: with `sceneTap` the same file is decoded a second time as the scene tap (plan §5.1: boost 0, gamut
    /// mapping off, same scale), read back as float32 and handed to the scene stage as the pair hi = half(v), lo = v − hi, so
    /// both contexts see the same X₀ and a version-2 vignette renders its ratio form; the effects frame is the whole image.
    /// ADR-144 P5: a basicTone-version-2 Whites stage gets its anchor from the decoded bitmap's own blocks, and a grain recipe
    /// the whole frame.
    @_spi(Testing) public static func renderInDevelopAndExportContexts(
        rawURL: URL, longEdge: Int, values: DevelopValues, kernels: PhotoImagingKernels, sceneTap: Bool = false
    ) throws -> (width: Int, height: Int, develop: [Float], export: [Float]) {
        let context = try MetalRenderContext(computeLibraryURL: nil)
        guard let raw = CIRAWFilter(imageURL: rawURL) else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "the file does not open as a RAW image")
        }
        let native = raw.nativeSize
        let scale = Double(longEdge) / Double(max(native.width, native.height))
        raw.scaleFactor = Float(scale)
        guard let decoded = raw.outputImage else {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "the RAW image did not decode")
        }
        let width = Int(decoded.extent.width.rounded(.down)), height = Int(decoded.extent.height.rounded(.down))
        guard width > 0, height > 0 else { throw PhotoError(.invalidInput, safeDiagnostic: "the decoded image is empty") }
        var pixels = [Float](repeating: 0, count: width * height * 4)
        pixels.withUnsafeMutableBytes { bytes in
            context.exportGraphContext.render(decoded, toBitmap: bytes.baseAddress!, rowBytes: width * 16,
                                              bounds: CGRect(x: decoded.extent.minX, y: decoded.extent.minY, width: CGFloat(width), height: CGFloat(height)),
                                              format: .RGBAf, colorSpace: WorkingSpaces.linearRec2020)
        }
        for index in 0..<(width * height) { pixels[index * 4 + 3] = 1 }
        let image = CIImage(bitmapData: pixels.withUnsafeBytes { Data($0) }, bytesPerRow: width * 16, size: CGSize(width: width, height: height),
                            format: .RGBAf, colorSpace: WorkingSpaces.linearRec2020)
        // ADR-144 P5: a basicTone-version-2 recipe with Whites needs the T10 anchor (D-W1). It is resolved as the engine resolves
        // it (blocks of an analysis image of the stage input, then the values), here from the decoded bitmap itself (no look),
        // so both contexts read the same scalar. Recipes without a T10 Whites stage are unchanged (no anchor).
        let whitesAnchor = WhitesAnchorBlocks.isNeeded(values)
            ? WhitesAnchorBlocks.make(ToneAnalysis.make(width: width, height: height, channels: 4) { Double(pixels[$0]) }).anchor(for: values)
            : nil
        let local = LocalFilterContext(frame: LocalFilterFrame(scale: scale, extent: image.extent), whitesAnchor: whitesAnchor)
        var scene: SceneStageInput?
        if sceneTap {
            guard let tapFilter = CIRAWFilter(imageURL: rawURL) else {
                throw PhotoError(.unsupportedFormat, safeDiagnostic: "the file does not open as a RAW image")
            }
            tapFilter.scaleFactor = Float(scale)
            tapFilter.boostAmount = 0
            tapFilter.isGamutMappingEnabled = false
            guard let tap = tapFilter.outputImage, Int(tap.extent.width.rounded(.down)) == width, Int(tap.extent.height.rounded(.down)) == height else {
                throw PhotoError(.resourceUnavailable, safeDiagnostic: "the scene tap did not decode at the render's size")
            }
            var values32 = [Float](repeating: 0, count: width * height * 4)
            values32.withUnsafeMutableBytes { bytes in
                context.exportGraphContext.render(tap, toBitmap: bytes.baseAddress!, rowBytes: width * 16,
                                                  bounds: CGRect(x: tap.extent.minX, y: tap.extent.minY, width: CGFloat(width), height: CGFloat(height)),
                                                  format: .RGBAf, colorSpace: WorkingSpaces.linearRec2020)
            }
            var hi = [Float](repeating: 1, count: width * height * 4), lo = [Float](repeating: 0, count: width * height * 4)
            for index in 0..<(width * height) {
                for c in 0..<3 {
                    let v = values32[index * 4 + c], high = Float(Float16(v))
                    hi[index * 4 + c] = high
                    lo[index * 4 + c] = v - high
                }
            }
            func surface(_ texels: [Float]) -> CIImage {
                CIImage(bitmapData: texels.withUnsafeBytes { Data($0) }, bytesPerRow: width * 16, size: CGSize(width: width, height: height),
                        format: .RGBAf, colorSpace: WorkingSpaces.linearRec2020)
            }
            scene = SceneStageInput(hi: surface(hi), lo: surface(lo), identity: "precision-check/sceneTap/1")
        }
        // ADR-144 P5: grain (version 5's lattice sits on frame pixels) gets the whole frame too; other recipes are unchanged.
        let frame: EffectsFrame? = sceneTap || !values.grain.isRenderIdentity ? EffectsFrame.whole(imageWidth: width, imageHeight: height) : nil
        let output = try apply(values, to: image, kernels: kernels, local: local, frame: frame, scene: scene)
        let ow = Int(output.extent.width), oh = Int(output.extent.height)
        func render(_ graph: CIContext) -> [Float] {
            var out = [Float](repeating: 0, count: ow * oh * 4)
            out.withUnsafeMutableBytes { bytes in
                graph.render(output, toBitmap: bytes.baseAddress!, rowBytes: ow * 16, bounds: output.extent, format: .RGBAf,
                             colorSpace: WorkingSpaces.linearRec2020)
            }
            return out
        }
        return (ow, oh, render(context.graphContext), render(context.exportGraphContext))
    }
}
