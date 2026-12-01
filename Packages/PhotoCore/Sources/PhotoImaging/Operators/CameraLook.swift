import CoreImage
import Foundation
import PhotoDomain

/// The camera look kernel (`trCameraLook`, `Shaders/TRLookKernels.ci.metal`); nil when the
/// library has no S18a section (a look node then fails with a typed error; the other kernels keep
/// working).
public struct CameraLookKernels: Sendable {
    let look: CIKernel

    init?(metallibData data: Data) {
        guard let look = try? CIKernel(functionName: "trCameraLook", fromMetalLibraryData: data, outputPixelFormat: PhotoImagingKernels.rgbHandoffFormat) else { return nil }
        self.look = look
    }
}

/// The Float32 uniforms of `trCameraLook` (see the kernel's comment), all taken from the CPU
/// reference's constants so the two sides cannot disagree.
public struct CameraLookUniforms: Sendable, Hashable {
    public let row0: [Float]
    public let row1: [Float]
    public let row2: [Float]
    public let transferA: [Float]
    public let transferB: [Float]
    public let shape: [Float]
    public let weights: [Float]

    public init(_ tables: CameraLookTables) {
        let m = tables.matrix
        row0 = [Float(m[0]), Float(m[1]), Float(m[2]), 0]
        row1 = [Float(m[3]), Float(m[4]), Float(m[5]), 0]
        row2 = [Float(m[6]), Float(m[7]), Float(m[8]), 0]
        transferA = [Float(TransferTRC.toeSlope), Float(TransferTRC.breakLinear), Float(TransferTRC.breakEncoded), Float(tables.tone.count - 1)]
        transferB = [Float(TransferTRC.scale), Float(TransferTRC.offset), Float(TransferTRC.gamma), Float(1 / TransferTRC.gamma)]
        shape = [Float(tables.residualSize), tables.toneMode == .luminance ? 1 : 0, Float(CameraLookEvaluator.luminanceFloor), 0]
        let weights = TransferTRC.luminanceWeights
        self.weights = [Float(weights.red), Float(weights.green), Float(weights.blue), 0]
    }
}

/// The table texels of one look, as the kernel reads them (Foundation only; the images are made
/// from them by ``CameraLookTextures``).
///
/// Each Float32 table value is stored as `(hi, lo)`: `hi` the value rounded to half precision and
/// `lo = value − hi` (exact in Float32). The kernel adds the two, so a table that Core Image
/// copies into a half-float intermediate still yields the value to about 10⁻⁷, and a Float32
/// texture yields it exactly (the S11 curve-table convention; operator sheet: "bound as Float32,
/// never half-float").
public enum CameraLookTexels {
    /// The tone table: `count × 1` texels `(hi, lo, 0, 1)`.
    public static func tone(_ tables: CameraLookTables) -> [Float] {
        var texels = [Float](repeating: 0, count: tables.tone.count * 4)
        for (index, sample) in tables.tone.enumerated() {
            let high = Float(Float16(sample))
            texels[index * 4] = high
            texels[index * 4 + 1] = sample - high
            texels[index * 4 + 3] = 1
        }
        return texels
    }

    /// The residual table as two `N² × 2N` RGBA images (the hi parts and the lo parts): x = g·N + b,
    /// and node row r is stored at **both** bitmap rows r and 2N − 1 − r. The kernel fetches at
    /// y = r + 0.5, which reads node row r whichever way a bitmap's rows map to Core Image's
    /// y axis, so the layout cannot be silently upside down.
    public static func residual(_ tables: CameraLookTables) -> (high: [Float], low: [Float], width: Int, height: Int) {
        let n = tables.residualSize
        let width = n * n, height = 2 * n
        var high = [Float](repeating: 0, count: width * height * 4)
        var low = [Float](repeating: 0, count: width * height * 4)
        for r in 0..<n {
            for g in 0..<n {
                for b in 0..<n {
                    let node = ((r * n + g) * n + b) * 3
                    for row in [r, height - 1 - r] {
                        let texel = (row * width + g * n + b) * 4
                        for channel in 0..<3 {
                            let value = tables.residual[node + channel]
                            let rounded = Float(Float16(value))
                            high[texel + channel] = rounded
                            low[texel + channel] = value - rounded
                        }
                        high[texel + 3] = 1
                        low[texel + 3] = 1
                    }
                }
            }
        }
        return (high, low, width, height)
    }
}

/// The table images of one look: built once per look and cached by the look's hash.
public struct CameraLookTextures: Sendable {
    public let tables: CameraLookTables
    public let uniforms: CameraLookUniforms
    let tone: CIImage
    let residualHigh: CIImage
    let residualLow: CIImage

    public init(_ tables: CameraLookTables) {
        self.tables = tables
        uniforms = CameraLookUniforms(tables)
        tone = Self.image(CameraLookTexels.tone(tables), width: tables.tone.count, height: 1)
        let residual = CameraLookTexels.residual(tables)
        residualHigh = Self.image(residual.high, width: residual.width, height: residual.height)
        residualLow = Self.image(residual.low, width: residual.width, height: residual.height)
    }

    /// A data image without a color space (never color-matched), sampled at texel centers.
    static func image(_ texels: [Float], width: Int, height: Int) -> CIImage {
        let data = texels.withUnsafeBufferPointer { Data(buffer: $0) }
        return CIImage(bitmapData: data, bytesPerRow: width * 4 * MemoryLayout<Float>.size, size: CGSize(width: width, height: height),
                       format: .RGBAf, colorSpace: nil).samplingNearest()
    }
}

/// What the graph walker needs to render a `cameraLook` node (S18 brief section 4, "Tables at
/// render time"): the look store, and the textures built from its tables, cached by the look's
/// hash (at most ``capacity`` looks: a 33³ look is about 2.3 MB of texels). Reconstructible.
///
/// The engine owns one and passes it to every graph call; operation values still travel only in
/// `DevelopValues`. A walker without it refuses a look node (`missingProfile`): it never renders
/// the photo without its look.
public final class CameraLookRenderResources: Sendable {
    public static let capacity = 8

    public let store: CameraLookStore

    private struct State {
        /// Least recently used first.
        var entries: [(hash: SHA256Digest, textures: CameraLookTextures)] = []
        var builds = 0
        var hits = 0
    }

    private let state = Protected(State())

    public init(store: CameraLookStore) {
        self.store = store
    }

    /// The tables of exactly the bytes a recipe names (the CPU reference; the analysis node v3).
    public func tables(for reference: CameraLookReference) throws(PhotoError) -> CameraLookTables {
        try store.tables(for: reference)
    }

    /// The textures of exactly the bytes a recipe names: from the cache, or built now.
    public func textures(for reference: CameraLookReference) throws(PhotoError) -> CameraLookTextures {
        let cached: CameraLookTextures? = state.withLock { state in
            guard let index = state.entries.firstIndex(where: { $0.hash == reference.sha256 }) else { return nil }
            let entry = state.entries.remove(at: index)
            state.entries.append(entry)
            state.hits += 1
            return entry.textures
        }
        if let cached { return cached }
        let textures = CameraLookTextures(try store.tables(for: reference))
        state.withLock { state in
            state.builds += 1
            if !state.entries.contains(where: { $0.hash == reference.sha256 }) {
                state.entries.append((hash: reference.sha256, textures: textures))
                if state.entries.count > Self.capacity { state.entries.removeFirst(state.entries.count - Self.capacity) }
            }
        }
        return textures
    }

    /// Evidence counters: a profile switch builds a look's textures once.
    public var counts: (builds: Int, hits: Int, entries: Int) {
        state.withLock { ($0.builds, $0.hits, $0.entries.count) }
    }
}

/// The render compiler's applicability assertion for a look (S18 brief section 4 "Preflight";
/// operator sheet "Failure behavior"): a recipe with a look that is not for this source fails
/// with `unsupportedOperation`, before any expensive render, and is never rendered without it.
///
/// | Source | A look in the recipe |
/// |---|---|
/// | rendered file (JPEG, HEIC/HEIF, TIFF, PNG) | refused |
/// | RAW decoded by another provider than the look was fitted on | refused |
/// | RAW of another camera model, or with no recorded model | refused |
/// | RAW of the look's camera, any decoder version | allowed (a decoder the look was not fitted on is labelled, not refused) |
///
/// The engine knows the camera **model** (its source handle) but not the make; the application
/// layer checks make and model before it ever writes a look into a recipe.
public enum CameraLookGuard {
    public static func check(_ values: DevelopValues, inspection: RawInspection, cameraModel: String?, looks: CameraLookRenderResources?)
        throws(PhotoError) {
        guard let reference = values.cameraLook.look else { return }
        guard let looks else {
            throw PhotoError(.missingProfile, retryability: .permanent, safeDiagnostic: CameraLookText.missingDiagnostic(reference))
        }
        guard let descriptor = looks.store.descriptor(for: reference) else {
            throw CameraLookStore.unavailableError(looks.store.snapshot.resolution(for: values.cameraLook), reference: reference)
        }
        if let reason = CameraLookApplicability.reason(descriptor, make: nil, model: cameraModel, providerID: inspection.providerID,
                                                       isRendered: inspection.isRenderedSource) {
            throw PhotoError(.unsupportedOperation, retryability: .permanent, safeDiagnostic: CameraLookText.renderDiagnostic(reason))
        }
    }
}

/// The executor of the S18a graph node through the Core Image kernel `trCameraLook`
/// (`Shaders/TRLookKernels.ci.metal`). A missing kernel library is `resourceUnavailable`; a look
/// this copy does not have is `missingProfile`; neither is ever a skipped operation.
extension DevelopGraph {
    static let cameraLookKernelUnavailable = "the camera look kernel is unavailable"

    /// OP-LOOK-1 v1: `trCameraLook` with the look's tone and residual tables and its uniforms.
    /// The kernel reads the source only at the destination pixel, so its region of interest is
    /// the destination rectangle; a table's is the whole table.
    static func applyCameraLook(
        _ reference: CameraLookReference, to image: CIImage, kernels: PhotoImagingKernels?, looks: CameraLookRenderResources?
    ) throws(PhotoError) -> CIImage {
        guard let looks else {
            throw PhotoError(.missingProfile, retryability: .permanent, safeDiagnostic: CameraLookText.missingDiagnostic(reference))
        }
        let textures = try looks.textures(for: reference)
        guard let kernel = kernels?.cameraLook?.look else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: cameraLookKernelUnavailable)
        }
        let u = textures.uniforms
        let toneExtent = textures.tone.extent
        let residualExtent = textures.residualHigh.extent
        let arguments: [Any] = [
            image, textures.tone, textures.residualHigh, textures.residualLow,
            vector(u.row0), vector(u.row1), vector(u.row2), vector(u.transferA), vector(u.transferB), vector(u.shape), vector(u.weights),
        ]
        let output = kernel.apply(
            extent: image.extent,
            roiCallback: { index, rect in index == 0 ? rect : (index == 1 ? toneExtent : residualExtent) },
            arguments: arguments
        )
        guard let output else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the camera look kernel could not be applied")
        }
        return output
    }
}

// MARK: - Analysis node v3 (operator sheet section 5)

extension ToneAnalysis {
    /// **A3 = Look(Vig(A0))**: the analysis image the consumers of analysis node v3 read (Auto
    /// Tone's statistics, Clarity's base). `image` is A0, today's analysis image of the
    /// materialized surface, built exactly as before.
    ///
    /// - **Vig** is the route-B lens vignetting gain at each analysis pixel's center (C17-2),
    ///   ``applying(vignetting:sourceWidth:sourceHeight:to:)``; batch B1-J added it to this one
    ///   definition when S18a joined S17b (one shared bump, `AnalysisNode.version` 3; both key slots
    ///   filled: the look's hash and ``AnalysisNode/vignettingKey(_:sourceWidth:sourceHeight:)``).
    /// - **Look** is OP-LOOK-1 on the CPU reference in Float64 per analysis pixel, stored as
    ///   Float32. L0 is recomputed from the looked pixels.
    /// - The provider-clip plateau mask, the channel maxima and the plateau fractions stay those
    ///   of A0: clipping is a property of the provider's output.
    ///
    /// With no look the input itself is returned, so the node is byte-identical to v2 (T-AN3).
    ///
    /// **Declared approximation:** Look(downsample(x)) is not downsample(Look(x)) for a nonlinear
    /// look. Preview and export use the same A3, so they agree with each other by construction;
    /// the difference from the exact order is measured by E-LOOK-AN (phase 2).
    public static func applying(look tables: CameraLookTables?, to image: ToneAnalysisImage) -> ToneAnalysisImage {
        guard let tables else { return image }
        return relabelled(image, rgb: CameraLookEvaluator.apply(rgb: image.rgb, tables: tables))
    }

    /// **Vig** of A3 = Look(Vig(A0)) (batch B1-J; S17b route B, C17-2): `rgb × gain(p)` with p the
    /// analysis pixel's center on the oriented full-resolution source S (W × H), the same Float64
    /// model the graph's `lensVignette` node evaluates (``LensVignetteModel/gain(at:)``). The
    /// identity — the input itself, byte for byte — under route A, without vignetting, or when the
    /// map cannot be built. The clip mask, maxima and plateau fractions stay A0's (clipping is the
    /// provider's).
    ///
    /// **Declared approximation** (as for the look): the gain at the analysis pixel's center, not
    /// the mean gain over the source pixels it averages; the gain is smooth, the difference small.
    public static func applying(vignetting lens: LensCorrectionValues?, sourceWidth: Int, sourceHeight: Int,
                                to image: ToneAnalysisImage) -> ToneAnalysisImage {
        guard let lens, LensVignettingRoute.selected == .gainOnMaterializedSurface, !lens.isVignettingIdentity,
              image.width > 0, image.height > 0, sourceWidth > 0, sourceHeight > 0,
              let map = lens.opticalMap(sourceWidth: sourceWidth, sourceHeight: sourceHeight), !map.vignette.isIdentity
        else { return image }
        let scaleX = Double(sourceWidth) / Double(image.width), scaleY = Double(sourceHeight) / Double(image.height)
        var rgb = image.rgb
        for y in 0..<image.height {
            for x in 0..<image.width {
                let gain = Float(map.vignetteGain(at: GeometryPoint(x: (Double(x) + 0.5) * scaleX, y: (Double(y) + 0.5) * scaleY)))
                let base = (y * image.width + x) * 3
                rgb[base] *= gain
                rgb[base + 1] *= gain
                rgb[base + 2] *= gain
            }
        }
        return relabelled(image, rgb: rgb)
    }

    /// A3 = Look(Vig(A0)) in one call (the consumers of analysis node v3).
    public static func analysisInput(_ image: ToneAnalysisImage, look tables: CameraLookTables?, vignetting lens: LensCorrectionValues?,
                                     sourceWidth: Int, sourceHeight: Int) -> ToneAnalysisImage {
        applying(look: tables, to: applying(vignetting: lens, sourceWidth: sourceWidth, sourceHeight: sourceHeight, to: image))
    }

    /// The image with new RGB and L0 recomputed from it; the clip facts stay the input's.
    private static func relabelled(_ image: ToneAnalysisImage, rgb: [Float]) -> ToneAnalysisImage {
        var logLuminance = [Float](repeating: 0, count: image.pixelCount)
        for pixel in 0..<image.pixelCount {
            let y = BasicToneCurve.luminance(Double(rgb[pixel * 3]), Double(rgb[pixel * 3 + 1]), Double(rgb[pixel * 3 + 2]))
            logLuminance[pixel] = Float(BasicToneCurve.logLuminance(y))
        }
        return ToneAnalysisImage(
            width: image.width, height: image.height, rgb: rgb, logLuminance: logLuminance, clipped: image.clipped,
            channelMaxima: image.channelMaxima, plateauFractions: image.plateauFractions, plateauChannels: image.plateauChannels,
            clippedCount: image.clippedCount
        )
    }
}
