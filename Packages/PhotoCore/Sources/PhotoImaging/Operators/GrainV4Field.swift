import CoreImage
import Foundation
import Metal
import PhotoDomain

/// The float32 parameters of one `grain` v4 field (from ``GrainFieldV4``'s Float64 plan, converted once): what the
/// GPU kernels (`trGrainV4*`, `Shaders/TRCompute.metal`) and their CPU twin ``GrainFieldV4Float`` both read.
struct GrainFieldV4Float32Plan: Sendable {
    struct Octave: Sendable {
        let gx: [Float]
        let gy: [Float]
        /// The blurred taps (two longer), empty without the high-pass.
        let bx: [Float]
        let by: [Float]
        let norm: Float
        var radiusX: Int { (gx.count - 1) / 2 }
        var radiusY: Int { (gy.count - 1) / 2 }
    }

    let octaves: [Octave]
    let highPass: Bool
    let h: Float
    let m0: Float
    let m1: Float
    let inverseDeviation: Float
    let bases: [UInt32]

    init(_ spec: GrainFieldSpec) {
        let plan = GrainFieldV4.plan(spec)
        octaves = plan.octaves.map { octave in
            Octave(gx: octave.x.gaussian.map { Float($0) }, gy: octave.y.gaussian.map { Float($0) }, bx: octave.x.blurred.map { Float($0) },
                   by: octave.y.blurred.map { Float($0) }, norm: Float(octave.normalizer))
        }
        highPass = plan.highPass > 0
        h = Float(plan.highPass)
        m0 = Float(plan.mix.octave0)
        m1 = Float(plan.mix.octave1)
        inverseDeviation = Float(1 / (plan.deviation ?? 1))
        bases = [SeededNoise.octaveHash(seed: spec.seed, octave: 0), SeededNoise.octaveHash(seed: spec.seed, octave: 1)]
    }

    /// The widest lattice reach of the plan on each axis (one more lattice point for the blurred taps).
    var reachX: Int { octaves.map(\.radiusX).max()! + (highPass ? 1 : 0) }
    var reachY: Int { octaves.map(\.radiusY).max()! + (highPass ? 1 : 0) }
}

/// One region of the output frame in the crop frame K: its rectangle, the lattice index of every K column and row
/// (Float64, ``GrainFieldV4/latticeIndex(frame:pixel:step:)``) and the signed permutation from output-local `(u, v)` to K.
struct GrainFieldV4Region: Sendable {
    let kx0: Int
    let ky0: Int
    let kWidth: Int
    let kHeight: Int
    let qx: [Int32]
    let qy: [Int32]
    /// kx = p00x + ax·u + bx·v, ky = p00y + ay·u + by·v.
    let p00x: Int
    let p00y: Int
    let ax: Int
    let bx: Int
    let ay: Int
    let by: Int
    let width: Int
    let height: Int

    init(_ spec: GrainFieldSpec, x: Int, y: Int, width: Int, height: Int) {
        func source(_ a: Int, _ b: Int) -> (x: Int, y: Int) {
            spec.dihedral.sourcePixel(x: a, y: b, outputWidth: spec.outputWidth, outputHeight: spec.outputHeight)
        }
        let p00 = source(x, y), p10 = source(x + 1, y), p01 = source(x, y + 1)
        p00x = p00.x
        p00y = p00.y
        ax = p10.x - p00.x
        ay = p10.y - p00.y
        bx = p01.x - p00.x
        by = p01.y - p00.y
        let corner = source(x + width - 1, y + height - 1)
        kx0 = min(p00.x, corner.x)
        ky0 = min(p00.y, corner.y)
        kWidth = abs(p00.x - corner.x) + 1
        kHeight = abs(p00.y - corner.y) + 1
        let firstColumn = min(p00.x, corner.x), firstRow = min(p00.y, corner.y)
        qx = (0..<kWidth).map { Int32(GrainFieldV4.latticeIndex(frame: spec.frameX, pixel: firstColumn + $0, step: spec.stepX)) }
        qy = (0..<kHeight).map { Int32(GrainFieldV4.latticeIndex(frame: spec.frameY, pixel: firstRow + $0, step: spec.stepY)) }
        self.width = width
        self.height = height
    }

    /// The output-local pixel of K pixel `(kx, ky)` (the inverse of a signed permutation is its transpose).
    func outputPixel(kx: Int, ky: Int) -> (u: Int, v: Int) {
        let dx = kx - p00x, dy = ky - p00y
        return (ax * dx + ay * dy, bx * dx + by * dy)
    }

    /// K rows per band: about 256 lattice rows, whatever the render step (bounded memory on the GPU and the CPU).
    static func bandRows(stepY: Double) -> Int { max(1, Int((256 / max(stepY, 1)).rounded(.down))) }
}

/// The bit-exact float32 twin of the GPU field of `grain` v4: the UNBOUNDED field `F` (the amplitude kernel bounds it,
/// `4·tanh(F/4)`). Every multiply-add is a fused `addingProduct` (the kernels' `fma`), every sum runs in ascending tap
/// order, the lattice values are exact in float32 (``latticeValue(_:qy:)``), and the normaliser, mix and deviation
/// are the same float32 constants. So it gives the GPU's bits; it is also the field when no GPU kernel is available.
/// Against the Float64 definition (``GrainFieldV4``) it differs only by float32 rounding (test: ≤ 5e-5 in F).
public enum GrainFieldV4Float {
    /// `(h >> 8 + 0.5)·2⁻²³ − 1` exactly: `(2m + 1)·2⁻²⁴` with `m = (h >> 8) − 2²³` (|2m + 1| < 2²⁴).
    static func latticeValue(_ columnHash: UInt32, qy: Int) -> Float {
        let hash = SeededNoise.pcg(columnHash &+ UInt32(truncatingIfNeeded: qy))
        let m = Int32(hash >> 8) - 8_388_608
        return Float(2 * m + 1) * 0x1p-24
    }

    /// `F` at one output-frame pixel (the definition, pixel by pixel).
    public static func value(_ spec: GrainFieldSpec, x: Int, y: Int) -> Float {
        let plan = GrainFieldV4Float32Plan(spec)
        let point = GrainFieldV4.latticePoint(spec, x: x, y: y)
        func sum(_ wx: [Float], _ wy: [Float], _ base: UInt32) -> Float {
            let rx = (wx.count - 1) / 2, ry = (wy.count - 1) / 2
            var outer: Float = 0
            for (m, weightY) in wy.enumerated() {
                var inner: Float = 0
                for (n, weightX) in wx.enumerated() {
                    inner = inner.addingProduct(weightX, latticeValue(SeededNoise.columnHash(base, qx: point.x - rx + n), qy: point.y - ry + m))
                }
                outer = outer.addingProduct(weightY, inner)
            }
            return outer
        }
        var parts: [Float] = []
        for (index, octave) in plan.octaves.enumerated() {
            let smooth = sum(octave.gx, octave.gy, plan.bases[index])
            if plan.highPass {
                parts.append(octave.norm * smooth.addingProduct(-plan.h, sum(octave.bx, octave.by, plan.bases[index])))
            } else {
                parts.append(octave.norm * smooth)
            }
        }
        return combine(plan, parts[0], parts[1])
    }

    static func combine(_ plan: GrainFieldV4Float32Plan, _ f0: Float, _ f1: Float) -> Float {
        let mixed = (plan.m0 * f0).addingProduct(plan.m1, f1)
        return plan.highPass ? mixed * plan.inverseDeviation : mixed
    }

    /// `F` for the rectangle `[x, x + width) × [y, y + height)` of the output frame, row-major, row 0 at the top:
    /// the GPU's two passes in K-row bands. Bit-identical to ``value(_:x:y:)`` at every pixel.
    public static func values(_ spec: GrainFieldSpec, x: Int, y: Int, width: Int, height: Int) -> [Float] {
        guard width > 0, height > 0 else { return [] }
        let plan = GrainFieldV4Float32Plan(spec)
        let region = GrainFieldV4Region(spec, x: x, y: y, width: width, height: height)
        var output = [Float](repeating: 0, count: width * height)
        let bandRows = GrainFieldV4Region.bandRows(stepY: spec.stepY)
        var row0 = 0
        while row0 < region.kHeight {
            let rows = min(bandRows, region.kHeight - row0)
            fillBand(plan, region, row0: row0, rows: rows) { kx, ky, value in
                let pixel = region.outputPixel(kx: kx, ky: ky)
                output[pixel.v * width + pixel.u] = value
            }
            row0 += rows
        }
        return output
    }

    /// One band of K rows, as the GPU: lattice values, horizontal sums per lattice row and K column, vertical sums.
    static func fillBand(_ plan: GrainFieldV4Float32Plan, _ region: GrainFieldV4Region, row0: Int, rows: Int,
                         write: (_ kx: Int, _ ky: Int, _ value: Float) -> Void) {
        let reachX = plan.reachX, reachY = plan.reachY
        let latticeX0 = Int(region.qx[0]) - reachX, latticeX1 = Int(region.qx[region.kWidth - 1]) + reachX
        let latticeY0 = Int(region.qy[row0]) - reachY, latticeY1 = Int(region.qy[row0 + rows - 1]) + reachY
        let latticeWidth = latticeX1 - latticeX0 + 1, latticeHeight = latticeY1 - latticeY0 + 1
        let columns = region.kWidth
        var smooth = [[Float]](), blurred = [[Float]]()
        for (index, octave) in plan.octaves.enumerated() {
            let hashes = (0..<latticeWidth).map { SeededNoise.columnHash(plan.bases[index], qx: latticeX0 + $0) }
            var horizontalSmooth = [Float](repeating: 0, count: latticeHeight * columns)
            var horizontalBlurred = [Float](repeating: 0, count: plan.highPass ? latticeHeight * columns : 0)
            var line = [Float](repeating: 0, count: latticeWidth)
            for latticeRow in 0..<latticeHeight {
                for column in 0..<latticeWidth { line[column] = latticeValue(hashes[column], qy: latticeY0 + latticeRow) }
                for column in 0..<columns {
                    let start = Int(region.qx[column]) - octave.radiusX - latticeX0
                    var inner: Float = 0
                    for n in 0..<octave.gx.count { inner = inner.addingProduct(octave.gx[n], line[start + n]) }
                    horizontalSmooth[latticeRow * columns + column] = inner
                    if plan.highPass {
                        var sum: Float = 0
                        for n in 0..<octave.bx.count { sum = sum.addingProduct(octave.bx[n], line[start - 1 + n]) }
                        horizontalBlurred[latticeRow * columns + column] = sum
                    }
                }
            }
            smooth.append(horizontalSmooth)
            blurred.append(horizontalBlurred)
        }
        for row in 0..<rows {
            let qyRow = Int(region.qy[row0 + row])
            for column in 0..<columns {
                var parts: [Float] = [0, 0]
                for (index, octave) in plan.octaves.enumerated() {
                    let start = qyRow - octave.radiusY - latticeY0
                    var s: Float = 0
                    for m in 0..<octave.gy.count { s = s.addingProduct(octave.gy[m], smooth[index][(start + m) * columns + column]) }
                    if plan.highPass {
                        var b: Float = 0
                        for m in 0..<octave.by.count { b = b.addingProduct(octave.by[m], blurred[index][(start - 1 + m) * columns + column]) }
                        parts[index] = octave.norm * s.addingProduct(-plan.h, b)
                    } else {
                        parts[index] = octave.norm * s
                    }
                }
                write(region.kx0 + column, region.ky0 + row0 + row, combine(plan, parts[0], parts[1]))
            }
        }
    }
}

/// The uniforms of the `trGrainV4*` kernels (`TRGrainV4Uniforms` in `TRCompute.metal`: 38 four-byte fields, the same order).
struct GrainFieldV4Uniforms {
    var base0: UInt32 = 0
    var base1: UInt32 = 0
    var latticeX0: Int32 = 0
    var latticeY0: Int32 = 0
    var latticeWidth: UInt32 = 0
    var latticeHeight: UInt32 = 0
    var columns: UInt32 = 0
    var rows: UInt32 = 0
    var bandRow0: UInt32 = 0
    var highPass: UInt32 = 0
    var h: Float = 0
    var m0: Float = 0
    var m1: Float = 0
    var inverseDeviation: Float = 1
    var norm0: Float = 0
    var norm1: Float = 0
    var taps0: UInt32 = 0
    var tapsY0: UInt32 = 0
    var taps1: UInt32 = 0
    var tapsY1: UInt32 = 0
    var offsetsX0: UInt32 = 0
    var offsetsY0: UInt32 = 0
    var offsetsBX0: UInt32 = 0
    var offsetsBY0: UInt32 = 0
    var offsetsX1: UInt32 = 0
    var offsetsY1: UInt32 = 0
    var offsetsBX1: UInt32 = 0
    var offsetsBY1: UInt32 = 0
    var kx0: Int32 = 0
    var ky0: Int32 = 0
    var p00x: Int32 = 0
    var p00y: Int32 = 0
    var ax: Int32 = 0
    var bx: Int32 = 0
    var ay: Int32 = 0
    var by: Int32 = 0
    var outputWidth: UInt32 = 0
    var outputHeight: UInt32 = 0
}

/// The GPU field of `grain` v4 (ADR-103 follow-up: the field is generated per region from absolute coordinates on
/// the GPU instead of on the CPU). Two compute passes per band of K rows (horizontal sums with the lattice hashed in
/// place, then vertical sums), encoded into Core Image's command buffer.
final class GrainFieldV4GPU: @unchecked Sendable {
    static let kernelNames = ["trGrainV4Horizontal", "trGrainV4Vertical"]
    /// Columns per threadgroup of the horizontal pass (`TR_GRAIN_V4_RUN`).
    static let run = 256
    let horizontal: any MTLComputePipelineState
    let vertical: any MTLComputePipelineState

    /// Nil when the compute library or one of its two kernels is missing (the CPU twin then fills the field).
    init?(computeLibraryURL: URL, device: (any MTLDevice)? = MTLCreateSystemDefaultDevice()) {
        guard let device, FileManager.default.fileExists(atPath: computeLibraryURL.path(percentEncoded: false)),
              let library = try? device.makeLibrary(URL: computeLibraryURL) else { return nil }
        let pipelines = Self.kernelNames.compactMap { name in library.makeFunction(name: name).flatMap { try? device.makeComputePipelineState(function: $0) } }
        guard pipelines.count == 2 else { return nil }
        horizontal = pipelines[0]
        vertical = pipelines[1]
    }

    static func threadgroup(_ pipeline: any MTLComputePipelineState) -> MTLSize {
        let width = pipeline.threadExecutionWidth
        return MTLSize(width: width, height: max(1, pipeline.maxTotalThreadsPerThreadgroup / width / 2), depth: 1)
    }

    /// The uniforms shared by both forms (the band fields are set per band).
    static func uniforms(_ plan: GrainFieldV4Float32Plan, _ region: GrainFieldV4Region, offsets: [UInt32], width: Int, height: Int) -> GrainFieldV4Uniforms {
        var u = GrainFieldV4Uniforms()
        u.base0 = plan.bases[0]
        u.base1 = plan.bases[1]
        u.columns = UInt32(region.kWidth)
        u.highPass = plan.highPass ? 1 : 0
        u.h = plan.h
        u.m0 = plan.m0
        u.m1 = plan.m1
        u.inverseDeviation = plan.inverseDeviation
        u.norm0 = plan.octaves[0].norm
        u.norm1 = plan.octaves[1].norm
        u.taps0 = UInt32(plan.octaves[0].gx.count)
        u.tapsY0 = UInt32(plan.octaves[0].gy.count)
        u.taps1 = UInt32(plan.octaves[1].gx.count)
        u.tapsY1 = UInt32(plan.octaves[1].gy.count)
        (u.offsetsX0, u.offsetsY0, u.offsetsBX0, u.offsetsBY0) = (offsets[0], offsets[1], offsets[2], offsets[3])
        (u.offsetsX1, u.offsetsY1, u.offsetsBX1, u.offsetsBY1) = (offsets[4], offsets[5], offsets[6], offsets[7])
        u.kx0 = Int32(region.kx0)
        u.ky0 = Int32(region.ky0)
        (u.p00x, u.p00y, u.ax, u.bx, u.ay, u.by) = (Int32(region.p00x), Int32(region.p00y), Int32(region.ax), Int32(region.bx),
                                                    Int32(region.ay), Int32(region.by))
        u.outputWidth = UInt32(width)
        u.outputHeight = UInt32(height)
        return u
    }

    /// Encodes the field of the output-frame rectangle into `texture` (r32Float, region-sized, row 0 at the top).
    func encode(_ spec: GrainFieldSpec, x: Int, y: Int, width: Int, height: Int, into texture: any MTLTexture,
                commandBuffer: any MTLCommandBuffer) throws(PhotoError) {
        let device = texture.device
        let plan = GrainFieldV4Float32Plan(spec)
        let region = GrainFieldV4Region(spec, x: x, y: y, width: width, height: height)
        var taps: [Float] = []
        var offsets: [UInt32] = []
        for octave in plan.octaves {
            for part in [octave.gx, octave.gy, octave.bx, octave.by] {
                offsets.append(UInt32(taps.count))
                taps += part
            }
        }
        taps.append(0)
        guard let tapBuffer = device.makeBuffer(bytes: taps, length: taps.count * 4, options: .storageModeShared),
              let qxBuffer = device.makeBuffer(bytes: region.qx, length: region.qx.count * 4, options: .storageModeShared),
              let qyBuffer = device.makeBuffer(bytes: region.qy, length: region.qy.count * 4, options: .storageModeShared)
        else { throw PhotoError(.resourceUnavailable, retryability: .transient, safeDiagnostic: "the grain field buffers could not be made") }
        var u = Self.uniforms(plan, region, offsets: offsets, width: width, height: height)
        let bandRows = GrainFieldV4Region.bandRows(stepY: spec.stepY)
        let latticeWidth = Int(region.qx[region.kWidth - 1]) - Int(region.qx[0]) + 2 * plan.reachX + 1
        var bands: [(row0: Int, rows: Int, latticeY0: Int, latticeHeight: Int)] = []
        var row0 = 0
        while row0 < region.kHeight {
            let rows = min(bandRows, region.kHeight - row0)
            let latticeY0 = Int(region.qy[row0]) - plan.reachY
            bands.append((row0, rows, latticeY0, Int(region.qy[row0 + rows - 1]) + plan.reachY - latticeY0 + 1))
            row0 += rows
        }
        let maxLatticeHeight = bands.map(\.latticeHeight).max()!
        guard let smoothBuffer = device.makeBuffer(length: 2 * maxLatticeHeight * region.kWidth * 4, options: .storageModePrivate),
              let blurredBuffer = device.makeBuffer(length: plan.highPass ? 2 * maxLatticeHeight * region.kWidth * 4 : 4, options: .storageModePrivate),
              let encoder = commandBuffer.makeComputeCommandEncoder()
        else { throw PhotoError(.resourceUnavailable, retryability: .transient, safeDiagnostic: "the grain field could not be encoded") }
        u.latticeX0 = Int32(Int(region.qx[0]) - plan.reachX)
        u.latticeWidth = UInt32(latticeWidth)
        for band in bands {
            u.latticeY0 = Int32(band.latticeY0)
            u.latticeHeight = UInt32(band.latticeHeight)
            u.rows = UInt32(band.rows)
            u.bandRow0 = UInt32(band.row0)
            let size = MemoryLayout<GrainFieldV4Uniforms>.stride
            encoder.setComputePipelineState(horizontal)
            encoder.setBuffer(tapBuffer, offset: 0, index: 1)
            encoder.setBuffer(qxBuffer, offset: 0, index: 2)
            encoder.setBuffer(smoothBuffer, offset: 0, index: 3)
            encoder.setBuffer(blurredBuffer, offset: 0, index: 4)
            encoder.setBytes(&u, length: size, index: 5)
            // One threadgroup per run of 256 columns of one lattice row and octave (`TR_GRAIN_V4_RUN` in TRCompute.metal).
            encoder.dispatchThreads(MTLSize(width: region.kWidth, height: band.latticeHeight, depth: 2),
                                    threadsPerThreadgroup: MTLSize(width: Self.run, height: 1, depth: 1))
            encoder.setComputePipelineState(vertical)
            encoder.setBuffer(smoothBuffer, offset: 0, index: 0)
            encoder.setBuffer(blurredBuffer, offset: 0, index: 1)
            encoder.setBuffer(tapBuffer, offset: 0, index: 2)
            encoder.setBuffer(qyBuffer, offset: 0, index: 3)
            encoder.setBytes(&u, length: size, index: 4)
            encoder.setTexture(texture, index: 0)
            encoder.dispatchThreads(MTLSize(width: region.kWidth, height: band.rows, depth: 1), threadsPerThreadgroup: Self.threadgroup(vertical))
        }
        encoder.endEncoding()
    }
}

/// What the v4 field image of one render needs: the spec, where the image sits in the output frame and in Core
/// Image's space, and the GPU kernels (nil: the CPU twin, the same bits). Immutable; equal requests are one image.
final class GrainFieldV4Request: NSObject, @unchecked Sendable {
    let spec: GrainFieldSpec
    let originX: Int
    let originY: Int
    let extentMinX: Int
    let extentMaxY: Int
    let gpu: GrainFieldV4GPU?

    init(spec: GrainFieldSpec, originX: Int, originY: Int, extentMinX: Int, extentMaxY: Int, gpu: GrainFieldV4GPU?) {
        self.spec = spec
        self.originX = originX
        self.originY = originY
        self.extentMinX = extentMinX
        self.extentMaxY = extentMaxY
        self.gpu = gpu
    }

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? GrainFieldV4Request else { return false }
        return spec == other.spec && originX == other.originX && originY == other.originY && extentMinX == other.extentMinX
            && extentMaxY == other.extentMaxY && (gpu == nil) == (other.gpu == nil)
    }

    override var hash: Int {
        var hasher = Hasher()
        hasher.combine(spec)
        hasher.combine(originX)
        hasher.combine(originY)
        hasher.combine(extentMinX)
        hasher.combine(extentMaxY)
        return hasher.finalize()
    }
}

/// The v4 field image: one float32 channel, the UNBOUNDED field `F` of exactly the region a render asks for, on the
/// GPU when Core Image gives a Metal command buffer and the kernels exist, else from the CPU twin (the same bits).
/// Nothing is cached: generating a region costs less than reading a cache (ADR-103 follow-up, L-COST).
public final class GrainFieldV4Processor: CIImageProcessorKernel {
    static let requestKey = "request"
    /// Regions filled on the GPU and by the CPU twin (diagnostics; tests check which path ran).
    static let regions = Protected((gpu: 0, cpu: 0))
    override public class var outputFormat: CIFormat { .Rf }

    /// The v4 field image of an image of `extent` at `frame`'s place (diagnostics and measurement).
    public static func fieldImage(_ spec: GrainFieldSpec, extent: CGRect, frame: EffectsFrame, kernels: PhotoImagingKernels?) throws -> CIImage {
        try DevelopGraph.grainFieldImageV4(spec, extent: extent, frame: frame, kernels: kernels)
    }

    /// Whether the GPU field kernels were found next to the kernel library.
    public static func gpuAvailable(_ kernels: PhotoImagingKernels) -> Bool { kernels.grainFieldV4 != nil }
    override public class var outputIsOpaque: Bool { true }
    override public class var synchronizeInputs: Bool { false }

    override public class func process(with inputs: [any CIImageProcessorInput]?, arguments: [String: Any]?, output: any CIImageProcessorOutput) throws {
        guard let request = arguments?[requestKey] as? GrainFieldV4Request else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the grain field was asked for without its request")
        }
        let region = output.region.integral
        let width = Int(region.width), height = Int(region.height)
        guard width > 0, height > 0 else { return }
        let x = request.originX + Int(region.minX) - request.extentMinX
        let y = request.originY + request.extentMaxY - Int(region.maxY)
        if let gpu = request.gpu, let texture = output.metalTexture, let commandBuffer = output.metalCommandBuffer,
           texture.pixelFormat == .r32Float {
            try gpu.encode(request.spec, x: x, y: y, width: width, height: height, into: texture, commandBuffer: commandBuffer)
            regions.withLock { $0.gpu += 1 }
            return
        }
        regions.withLock { $0.cpu += 1 }
        let values = GrainFieldV4Float.values(request.spec, x: x, y: y, width: width, height: height)
        let rowBytes = output.bytesPerRow
        let base = output.baseAddress
        values.withUnsafeBufferPointer { source in
            for row in 0..<height {
                base.advanced(by: row * rowBytes).assumingMemoryBound(to: Float.self).update(from: source.baseAddress! + row * width, count: width)
            }
        }
    }
}
