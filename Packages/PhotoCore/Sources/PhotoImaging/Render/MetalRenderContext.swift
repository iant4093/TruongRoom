import CoreImage
import Foundation
import Metal
import os
import PhotoDomain

/// One application-owned Metal device, one ordered command queue and the two Core Image
/// contexts that share it (document 20; S04 brief 2.4, 4.3):
/// - `providerContext`: Core Image's default working space (extended linear sRGB),
///   RGBA16Float intermediates, no intermediate caching: every CIRAWFilter render (F1);
/// - `graphContext`: extended linear Rec.2020 working space, RGBA16Float intermediates.
/// At most two command buffers are in flight (`gate`). Nothing here runs on the main actor.
///
/// Half-float storage (B1, predeclared ≤ ½ ulp): Core Image's own float→half conversion
/// when it writes an RGBA16Float destination rounds toward zero on macOS 27.0.1 (measured:
/// up to 0.993 ulp). Every render into an RGBA16Float surface therefore goes through
/// `renderRoundedToHalf`: Core Image renders into an RGBA32Float strip, and a compute kernel
/// converts with an explicit `half4(float4)` conversion, which the Metal Shading Language
/// defines as round-to-nearest-even, into the half surface.
///
/// `@unchecked Sendable`: its properties are immutable references to thread-safe objects
/// (Metal device/queue, CIContext) and the internally locked gate.
final class MetalRenderContext: @unchecked Sendable {
    let device: any MTLDevice
    let queue: any MTLCommandQueue
    let providerContext: CIContext
    let graphContext: CIContext
    let gate = InFlightGate(limit: 2)
    /// float4 → half4 (round-to-nearest-even) from a strip into a region of a half surface,
    /// from the bundled PhotoImagingCompute.metallib (built by Scripts/compile-metal.sh;
    /// document 25: never compiled at runtime). Nil when the library is missing or invalid:
    /// every render into a surface then fails with `computeUnavailable` (typed, permanent),
    /// and Develop shows "Rendering failed", never a wrongly rounded frame.
    private let roundToHalf: (any MTLComputePipelineState)?
    let computeUnavailable: PhotoError?
    /// S06: the export quantizer (float sRGB band → packed RGB8/RGB16, round half to even). Nil
    /// when the library lacks it: every export render then fails with a typed, permanent error.
    let quantizeRGB: (any MTLComputePipelineState)?
    /// S06 (C6-4): the export graph context — extended linear Rec.2020 working space with
    /// **float32** intermediates (`RGBAf`), so 16-bit outputs are not limited by half precision.
    /// Develop's half-float graph context is a declared preview approximation.
    let exportGraphContext: CIContext
    /// S21b: the export output stage's kernels (resize and output sharpening; OutputStage.swift).
    /// Missing ones fail only the exports that need them, with a typed, permanent error.
    let outputStage: OutputStagePipelines

    static let computeLibraryName = "PhotoImagingCompute.metallib"

    init(computeLibraryURL: URL?) throws(PhotoError) {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "no Metal device is available")
        }
        self.device = device
        self.queue = queue
        var pipeline: (any MTLComputePipelineState)?
        var quantize: (any MTLComputePipelineState)?
        var failure: PhotoError?
        var stage = OutputStagePipelines.unavailable
        if let computeLibraryURL {
            do {
                let library = try device.makeLibrary(URL: computeLibraryURL)
                if let function = library.makeFunction(name: "trRoundToHalf") {
                    pipeline = try device.makeComputePipelineState(function: function)
                } else {
                    failure = Self.unavailable("the half-rounding kernel is missing from the compute library")
                }
                if let function = library.makeFunction(name: "trQuantizeRGB") {
                    quantize = try? device.makeComputePipelineState(function: function)
                }
                stage = OutputStagePipelines(library: library, device: device)
            } catch {
                failure = Self.unavailable("the compute kernel library could not be loaded")
            }
        } else {
            failure = Self.unavailable("no compute kernel library was supplied")
        }
        roundToHalf = pipeline
        quantizeRGB = quantize
        outputStage = stage
        computeUnavailable = failure
        providerContext = CIContext(mtlCommandQueue: queue, options: [
            .workingFormat: CIFormat.RGBAh,
            .cacheIntermediates: false,
        ])
        graphContext = CIContext(mtlCommandQueue: queue, options: [
            .workingColorSpace: WorkingSpaces.linearRec2020,
            .workingFormat: CIFormat.RGBAh,
            .cacheIntermediates: false,
        ])
        exportGraphContext = CIContext(mtlCommandQueue: queue, options: [
            .workingColorSpace: WorkingSpaces.linearRec2020,
            .workingFormat: CIFormat.RGBAf,
            .cacheIntermediates: false,
        ])
    }

    static func unavailable(_ diagnostic: String) -> PhotoError {
        PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: diagnostic)
    }

    /// An RGBA16Float 2D texture, CPU-readable (`.shared`: unified memory; the frame ledgers
    /// and tests read samples back).
    func makeSurfaceTexture(width: Int, height: Int) throws(PhotoError) -> any MTLTexture {
        guard width > 0, height > 0, width <= 16_384, height <= 16_384 else {
            throw PhotoError(.invalidInput, safeDiagnostic: "surface size \(width)x\(height) is outside 1...16384")
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "could not allocate a \(width)x\(height) surface")
        }
        return texture
    }

    /// A destination whose memory rows run top-down (row 0 = the image's top row).
    static func topDownDestination(_ texture: any MTLTexture, commandBuffer: (any MTLCommandBuffer)?, colorSpace: CGColorSpace, clamped: Bool) -> CIRenderDestination {
        let destination = CIRenderDestination(mtlTexture: texture, commandBuffer: commandBuffer)
        destination.isFlipped = true
        destination.colorSpace = colorSpace
        destination.isClamped = clamped
        destination.isDithered = false
        return destination
    }

    /// Reads a top-down texture back as a Core Image image with its extent at the origin.
    func topDownImage(_ texture: any MTLTexture, colorSpace: CGColorSpace = WorkingSpaces.linearRec2020) -> CIImage {
        let image = CIImage(mtlTexture: texture, options: [.colorSpace: colorSpace]) ?? CIImage.empty()
        return image.transformed(by: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: CGFloat(texture.height)))
    }

    // MARK: Provider stage (heavy lane only; blocking)

    /// Renders the whole provider image (extent at the origin) into a surface, stored as
    /// extended linear Rec.2020 through the provider context (F1), rounded to nearest even.
    /// ADR-147 (F2): `isolatedStrips` (a provider whose ``SurfaceProvider/rendersFullResolutionInStrips``) gives every
    /// strip its own command buffer (``renderRoundedToHalfBlocking``).
    func renderProvider(_ image: CIImage, into texture: any MTLTexture, context: CIContext? = nil, isolatedStrips: Bool = false) throws {
        try renderRoundedToHalfBlocking(image, from: image.extent, into: texture, at: MTLOrigin(x: 0, y: 0, z: 0),
                                        context: context ?? providerContext, colorSpace: WorkingSpaces.linearRec2020, clamped: false,
                                        isolatedStrips: isolatedStrips)
    }

    /// A short-lived provider context (same options) for one large decode: Core Image keeps
    /// decode buffers with the context that rendered them, so a 45 MP decode through the
    /// long-lived context left ~1.2 GB held (measured, fit-decode-peak.json); dropping the
    /// context afterwards returns most of it.
    func makeEphemeralProviderContext(precision: ExportRenderPrecision = .halfFloat) -> CIContext {
        CIContext(mtlCommandQueue: queue, options: [.workingFormat: Self.providerWorkingFormat(precision), .cacheIntermediates: false])
    }

    /// The Core Image working format of a provider render (ADR-079: export outputs above 8 bits
    /// per sample render at float32; Develop and 8-bit outputs at half float).
    static func providerWorkingFormat(_ precision: ExportRenderPrecision) -> CIFormat {
        switch precision {
        case .halfFloat: CIFormat.RGBAh
        case .fullFloat: CIFormat.RGBAf
        }
    }

    /// This process's current physical footprint (the number the 3 GiB limit is about).
    static func physicalFootprint() -> Int {
        var info = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        return rc == 0 ? Int(info.ri_phys_footprint) : 0
    }

    /// Renders one band (full-resolution, top-down `band`) of the oriented provider image
    /// into `texture`, which covers `region`.
    /// `isolatedStrips` as in ``renderProvider(_:into:context:isolatedStrips:)``.
    func renderBand(_ full: CIImage, imageHeight: Int, band: PixelRect, region: PixelRect, into texture: any MTLTexture,
                    context: CIContext? = nil, isolatedStrips: Bool = false) throws {
        let rect = CGRect(x: band.x, y: imageHeight - band.maxY, width: band.width, height: band.height)
        try renderRoundedToHalfBlocking(full, from: rect, into: texture, at: MTLOrigin(x: band.x - region.x, y: band.y - region.y, z: 0),
                                        context: context ?? providerContext, colorSpace: WorkingSpaces.linearRec2020, clamped: false,
                                        isolatedStrips: isolatedStrips)
    }

    /// The strip height ``encodeRoundedToHalf`` uses for a rectangle `width × height`.
    static func halfStripRows(width: Int, height: Int) -> Int {
        max(1, min(height, (64 << 20) / (max(1, width) * 16)))
    }

    /// ADR-147 (F2): with `isolatedStrips` every strip of ``encodeRoundedToHalf`` is encoded, committed and completed in a
    /// command buffer of its own. Measured (`ADR147RenderedStripTests`, A-F2-4 (ii)): with several full strips in one command
    /// buffer, a `CGImage`-backed image (ImageIO's own bitmap and ADR-129's in-memory copy alike) arrives with strips 0 and
    /// 2 holding strips 1 and 3's pixels; a `CIRAWFilter` image and a Metal-texture image do not. The strips' rectangles
    /// are the same, so an image Core Image renders correctly gives the same pixels either way.
    private func renderRoundedToHalfBlocking(
        _ image: CIImage, from rect: CGRect, into texture: any MTLTexture, at origin: MTLOrigin,
        context: CIContext, colorSpace: CGColorSpace, clamped: Bool, isolatedStrips: Bool = false
    ) throws {
        if isolatedStrips {
            let width = Int(rect.width.rounded()), height = Int(rect.height.rounded())
            let stripRows = Self.halfStripRows(width: width, height: height)
            var row = 0
            while row < height {
                let rows = min(stripRows, height - row)
                // Top-down rows [row, row + rows) of the rectangle, in Core Image coordinates.
                let strip = CGRect(x: rect.minX, y: rect.maxY - CGFloat(row + rows), width: rect.width, height: CGFloat(rows))
                try renderRoundedToHalfBlocking(image, from: strip, into: texture, at: MTLOrigin(x: origin.x, y: origin.y + row, z: 0),
                                                context: context, colorSpace: colorSpace, clamped: clamped)
                row += rows
            }
            return
        }
        gate.acquireBlocking()
        defer { gate.release() }
        guard let buffer = queue.makeCommandBuffer() else {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "could not create a command buffer")
        }
        try encodeRoundedToHalf(image, from: rect, into: texture, at: origin, context: context, colorSpace: colorSpace,
                                clamped: clamped, buffer: buffer)
        buffer.commit()
        buffer.waitUntilCompleted()
        if buffer.status == .error {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "provider command buffer failed")
        }
    }

    /// Encodes `rect` of `image` (Core Image coordinates) into `texture` at `origin`
    /// (top-down) in RGBA32Float strips of at most 64 MiB, each converted to half with
    /// round-to-nearest-even. Full strips share one scratch texture: Metal's hazard tracking
    /// orders each strip's Core Image render after the previous strip's conversion.
    private func encodeRoundedToHalf(
        _ image: CIImage, from rect: CGRect, into texture: any MTLTexture, at origin: MTLOrigin,
        context: CIContext, colorSpace: CGColorSpace, clamped: Bool, buffer: any MTLCommandBuffer
    ) throws {
        guard let roundToHalf else {
            throw computeUnavailable ?? Self.unavailable("the compute kernel library is unavailable")
        }
        let width = Int(rect.width.rounded())
        let height = Int(rect.height.rounded())
        guard width > 0, height > 0 else { return }
        // 64 MiB keeps a 512-row band of a full-width R7 region in one strip: splitting a
        // band made the decoder's setup run per strip (first band 0.35–0.39 s instead of
        // 0.26 s; band-timing evidence), which lengthens the band cancel latency.
        let stripRows = Self.halfStripRows(width: width, height: height)
        // Each strip's scratch is exactly the strip's height: Core Image places a flipped
        // render relative to the destination's full height, so a shorter final strip in a
        // taller scratch lands at its bottom (run 4 screenshots: the image's top repeated
        // below the fit frame and shifted 100 % bands). At most two scratch sizes.
        var scratches: [Int: any MTLTexture] = [:]
        func scratch(rows: Int) throws -> any MTLTexture {
            if let existing = scratches[rows] { return existing }
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: width, height: rows, mipmapped: false)
            descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
            descriptor.storageMode = .private
            guard let texture = device.makeTexture(descriptor: descriptor) else {
                throw PhotoError(.resourceUnavailable, safeDiagnostic: "could not allocate a float strip")
            }
            scratches[rows] = texture
            return texture
        }
        var row = 0
        while row < height {
            let rows = min(stripRows, height - row)
            let scratch = try scratch(rows: rows)
            // Top-down rows [row, row + rows) of the target are Core Image rows counted from the top.
            let stripRect = CGRect(x: rect.minX, y: rect.maxY - CGFloat(row + rows), width: CGFloat(width), height: CGFloat(rows))
            let destination = Self.topDownDestination(scratch, commandBuffer: buffer, colorSpace: colorSpace, clamped: clamped)
            do {
                _ = try context.startTask(toRender: image, from: stripRect, to: destination, at: .zero)
            } catch {
                throw PhotoError(.resourceUnavailable, safeDiagnostic: "a render could not be encoded")
            }
            guard let encoder = buffer.makeComputeCommandEncoder() else {
                throw PhotoError(.resourceUnavailable, safeDiagnostic: "could not encode the half conversion")
            }
            encoder.setComputePipelineState(roundToHalf)
            encoder.setTexture(scratch, index: 0)
            encoder.setTexture(texture, index: 1)
            var geometry = SIMD4<UInt32>(UInt32(width), UInt32(rows), UInt32(origin.x), UInt32(origin.y + row))
            encoder.setBytes(&geometry, length: MemoryLayout<SIMD4<UInt32>>.size, index: 0)
            let threads = MTLSize(width: 16, height: 16, depth: 1)
            let groups = MTLSize(width: (width + 15) / 16, height: (rows + 15) / 16, depth: 1)
            encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: threads)
            encoder.endEncoding()
            row += rows
        }
    }

    // MARK: Graph stage (async; GPU completion without blocking a thread)

    /// Renders `rect` of `image` (graph context) into `texture`, top-down, color matched to
    /// `colorSpace`. Returns the GPU time in milliseconds. The gate slot is released in the
    /// command buffer's completion handler.
    func renderGraph(_ image: CIImage, from rect: CGRect, into texture: any MTLTexture, colorSpace: CGColorSpace, clamped: Bool) async throws -> Double {
        // S07 signposts (`render`): gateWait, graphEncode and gpu (commit → completed handler).
        let signposts = DevelopRenderEngine.renderSignposts
        let gateInterval = signposts.beginInterval("gateWait")
        await gate.acquire()
        signposts.endInterval("gateWait", gateInterval)
        guard let buffer = queue.makeCommandBuffer() else {
            gate.release()
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "could not create a command buffer")
        }
        let encodeInterval = signposts.beginInterval("graphEncode")
        do {
            try encodeRoundedToHalf(image, from: rect, into: texture, at: MTLOrigin(x: 0, y: 0, z: 0), context: graphContext,
                                    colorSpace: colorSpace, clamped: clamped, buffer: buffer)
        } catch {
            signposts.endInterval("graphEncode", encodeInterval)
            gate.release()
            // A missing compute library stays its typed, permanent error (no retry loop).
            throw (error as? PhotoError) ?? PhotoError(.resourceUnavailable, safeDiagnostic: "graph render could not be encoded")
        }
        signposts.endInterval("graphEncode", encodeInterval)
        let gate = self.gate
        let gpuInterval = signposts.beginInterval("gpu")
        let failed: Bool = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            buffer.addCompletedHandler { completed in
                gate.release()
                signposts.endInterval("gpu", gpuInterval)
                continuation.resume(returning: completed.status == .error)
            }
            buffer.commit()
        }
        if failed {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "graph command buffer failed")
        }
        return max(0, (buffer.gpuEndTime - buffer.gpuStartTime) * 1000)
    }

    /// Seconds since boot on the mach absolute clock: the clock of `NSEvent.timestamp`,
    /// `CACurrentMediaTime()` and drawable presented times.
    static func now() -> TimeInterval { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }
}
