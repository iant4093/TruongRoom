import CoreImage
import Foundation
import Metal
import PhotoDomain

/// The field of `grain` version 5 (``GrainV5Model``), Float64: `grain_u.field` for the G12 band-pass form,
/// `F = (mix₀·n₀)·(conv2(L₀, g) − conv2(L₀, b)) + (mix₁·n₁)·conv2(L₁, g₁)`: two full convolutions subtracted, each a
/// 'valid' separable correlation with the horizontal pass first (one sum per lattice row and column), taps ascending,
/// Float64 accumulation. The lattice is ``GrainV5Lattice`` at the lattice point of each output pixel (version 4's
/// mapping through ``EffectsFrame``; at one step per pixel the point is the absolute frame pixel). Unbounded; the gain
/// bounds it (`F_c = 4·tanh(F/4)`).
public enum GrainFieldV5 {
    /// `F` for the rectangle `[x, x + width) × [y, y + height)` of the output frame, row-major, row 0 at the top.
    public static func values(_ spec: GrainFieldSpec, plan: GrainV5Plan, x: Int, y: Int, width: Int, height: Int) -> [Double] {
        guard width > 0, height > 0 else { return [] }
        let region = GrainFieldV4Region(spec, x: x, y: y, width: width, height: height)
        let ax = plan.axis(step: spec.stepX), ay = plan.axis(step: spec.stepY)
        let latticeX0 = Int(region.qx[0]) - ax.reach, latticeWidth = Int(region.qx[region.kWidth - 1]) - Int(region.qx[0]) + 2 * ax.reach + 1
        let latticeY0 = Int(region.qy[0]) - ay.reach, latticeHeight = Int(region.qy[region.kHeight - 1]) - Int(region.qy[0]) + 2 * ay.reach + 1
        let lattice = GrainV5Lattice.block(seed: spec.seed, x0: latticeX0, width: latticeWidth, y0: latticeY0, height: latticeHeight)
        let columns = region.kWidth
        // Horizontal pass over every lattice row: g and b on octave 0, g₁ on octave 1.
        func horizontal(_ taps: [Double], octave: Int) -> [Double] {
            let radius = (taps.count - 1) / 2
            var sums = [Double](repeating: 0, count: latticeHeight * columns)
            for row in 0..<latticeHeight {
                let line = (octave * latticeHeight + row) * latticeWidth
                for column in 0..<columns {
                    let start = Int(region.qx[column]) - radius - latticeX0
                    var sum = 0.0
                    for n in 0..<taps.count { sum += taps[n] * Double(lattice[line + start + n]) }
                    sums[row * columns + column] = sum
                }
            }
            return sums
        }
        let hg = horizontal(ax.g, octave: 0), hb = horizontal(ax.b, octave: 0), hg1 = horizontal(ax.g1, octave: 1)
        func vertical(_ sums: [Double], _ taps: [Double], row qyRow: Int, column: Int) -> Double {
            let start = qyRow - (taps.count - 1) / 2 - latticeY0
            var sum = 0.0
            for m in 0..<taps.count { sum += taps[m] * sums[(start + m) * columns + column] }
            return sum
        }
        let c0 = plan.mix0 * plan.n0, c1 = plan.mix1 * plan.n1
        var output = [Double](repeating: 0, count: width * height)
        for kRow in 0..<region.kHeight {
            let qyRow = Int(region.qy[kRow])
            for column in 0..<columns {
                let a = vertical(hg, ay.g, row: qyRow, column: column), b = vertical(hb, ay.b, row: qyRow, column: column)
                let c = vertical(hg1, ay.g1, row: qyRow, column: column)
                let pixel = region.outputPixel(kx: region.kx0 + column, ky: region.ky0 + kRow)
                output[pixel.v * width + pixel.u] = c0 * (a - b) + c1 * c
            }
        }
        return output
    }

    /// `F_c = 4·tanh(F/4)`.
    public static func bounded(_ field: Double) -> Double {
        ProcessBump2Tables.Grain.fieldClip * tanh(field / ProcessBump2Tables.Grain.fieldClip)
    }
}

/// The float32 constants of one v5 field (from ``GrainV5Plan``'s Float64 taps, converted once), read by the GPU kernels
/// (`trGrainV5*`, `Shaders/TRCompute.metal`) and their CPU twin ``GrainFieldV5Float``.
///
/// Two summation forms of octave 0 (PLAN §3.3): ``Form/difference`` is the reference's two full convolutions subtracted,
/// `(g⊗g)∗L − (b⊗b)∗L`; ``Form/identity`` is the exact separable identity `g⊗g − b⊗b = g⊗(g − b) + (g − b)⊗b` (horizontal
/// sums with g and with g − b, vertical sums with g − b and with b, then added), which avoids the float32 cancellation of two
/// near-equal blurs at large Size (n₀ up to 348). Both are one generic pair of kernels: horizontal taps (P, Q), vertical
/// taps (P′, Q′), `d = A + sign·B`.
struct GrainFieldV5Float32Plan: Sendable, Hashable {
    enum Form: String, Sendable, Hashable { case difference, identity }
    /// The form the product renders (chosen by the A-U2 pixel line at Size 75/100; see the P4 report).
    static let productForm: Form = .difference

    let form: Form
    /// Horizontal taps of octave 0 (P, Q) and octave 1 (g₁), x axis.
    let px: [Float]
    let qx: [Float]
    let g1x: [Float]
    /// Vertical taps of octave 0 (P′, Q′) and octave 1, y axis.
    let py: [Float]
    let qy: [Float]
    let g1y: [Float]
    /// `float(mix₀·n₀)`, `float(mix₁·n₁)`; `d = A + sign·B`.
    let m0: Float
    let m1: Float
    let sign: Float

    init(_ plan: GrainV5Plan, spec: GrainFieldSpec, form: Form = productForm) {
        let ax = plan.axis(step: spec.stepX), ay = plan.axis(step: spec.stepY)
        func floats(_ values: [Double]) -> [Float] { values.map { Float($0) } }
        func difference(_ a: [Double], _ b: [Double]) -> [Double] { zip(a, b).map { $0 - $1 } }
        self.form = form
        switch form {
        case .difference:
            px = floats(ax.g)
            qx = floats(ax.b)
            py = floats(ay.g)
            qy = floats(ay.b)
            sign = -1
        case .identity:
            px = floats(ax.g)
            qx = floats(difference(ax.g, ax.b))
            py = floats(difference(ay.g, ay.b))
            qy = floats(ay.b)
            sign = 1
        }
        g1x = floats(ax.g1)
        g1y = floats(ay.g1)
        m0 = Float(plan.mix0 * plan.n0)
        m1 = Float(plan.mix1 * plan.n1)
    }

    var radius0X: Int { (px.count - 1) / 2 }
    var radius1X: Int { (g1x.count - 1) / 2 }
    var radius0Y: Int { (py.count - 1) / 2 }
    var radius1Y: Int { (g1y.count - 1) / 2 }
    var reachX: Int { max(radius0X, radius1X) }
    var reachY: Int { max(radius0Y, radius1Y) }

    /// The lattice rectangle a region reads: its first column and row and its size.
    func lattice(_ region: GrainFieldV4Region) -> (x0: Int, y0: Int, width: Int, height: Int) {
        (Int(region.qx[0]) - reachX, Int(region.qy[0]) - reachY,
         Int(region.qx[region.kWidth - 1]) - Int(region.qx[0]) + 2 * reachX + 1,
         Int(region.qy[region.kHeight - 1]) - Int(region.qy[0]) + 2 * reachY + 1)
    }

    /// The bands of a region (K rows, about 256 lattice rows each, as version 4) and each band's lattice rows.
    func bands(_ region: GrainFieldV4Region, stepY: Double) -> [(row0: Int, rows: Int, latticeY0: Int, latticeHeight: Int)] {
        let bandRows = GrainFieldV4Region.bandRows(stepY: stepY)
        var bands: [(row0: Int, rows: Int, latticeY0: Int, latticeHeight: Int)] = []
        var row0 = 0
        while row0 < region.kHeight {
            let rows = min(bandRows, region.kHeight - row0)
            let latticeY0 = Int(region.qy[row0]) - reachY
            bands.append((row0, rows, latticeY0, Int(region.qy[row0 + rows - 1]) + reachY - latticeY0 + 1))
            row0 += rows
        }
        return bands
    }

    /// Ruling Q1's measurement: the bytes one region's float32 lattice (both octaves) occupies.
    func latticeBytes(_ region: GrainFieldV4Region) -> Int {
        let rectangle = lattice(region)
        return GrainV5Lattice.bytes(width: rectangle.width, height: rectangle.height)
    }

    /// The bytes of the field's other float32 buffers for a region: the three horizontal-sum planes of the largest band.
    func sumBytes(_ region: GrainFieldV4Region, stepY: Double) -> Int {
        3 * (bands(region, stepY: stepY).map(\.latticeHeight).max() ?? 0) * region.kWidth * MemoryLayout<Float>.stride
    }
}

/// The bit-exact float32 twin of the GPU field of version 5: the UNBOUNDED field `F`. Every multiply-add is a fused
/// `addingProduct` (the kernels' `fma`) in ascending tap order, the lattice is the same float32 buffer
/// (``GrainV5Lattice``), the constants are ``GrainFieldV5Float32Plan``'s. So it gives the GPU's bits and is the field
/// when no GPU kernel is available. Against the Float64 definition (``GrainFieldV5``) it differs by float32 rounding.
public enum GrainFieldV5Float {
    /// `F` for an output-frame rectangle in the product's form (row-major, row 0 at the top).
    public static func values(_ spec: GrainFieldSpec, plan: GrainV5Plan, x: Int, y: Int, width: Int, height: Int) -> [Float] {
        values(spec, plan: GrainFieldV5Float32Plan(plan, spec: spec), x: x, y: y, width: width, height: height)
    }

    static func values(_ spec: GrainFieldSpec, plan: GrainFieldV5Float32Plan, x: Int, y: Int, width: Int, height: Int) -> [Float] {
        guard width > 0, height > 0 else { return [] }
        let region = GrainFieldV4Region(spec, x: x, y: y, width: width, height: height)
        let rectangle = plan.lattice(region)
        let lattice = GrainV5Lattice.block(seed: spec.seed, x0: rectangle.x0, width: rectangle.width, y0: rectangle.y0, height: rectangle.height)
        var output = [Float](repeating: 0, count: width * height)
        let columns = region.kWidth
        for band in plan.bands(region, stepY: spec.stepY) {
            // Horizontal sums of the band's lattice rows: planes P, Q (octave 0) and g₁ (octave 1).
            var sums = [Float](repeating: 0, count: 3 * band.latticeHeight * columns)
            for row in 0..<band.latticeHeight {
                let latticeRow = band.latticeY0 + row - rectangle.y0
                for (plane, taps, octave) in [(0, plan.px, 0), (1, plan.qx, 0), (2, plan.g1x, 1)] {
                    let radius = (taps.count - 1) / 2
                    let line = (octave * rectangle.height + latticeRow) * rectangle.width
                    for column in 0..<columns {
                        let start = line + Int(region.qx[column]) - radius - rectangle.x0
                        var sum: Float = 0
                        for n in 0..<taps.count { sum = sum.addingProduct(taps[n], lattice[start + n]) }
                        sums[(plane * band.latticeHeight + row) * columns + column] = sum
                    }
                }
            }
            for row in 0..<band.rows {
                let qyRow = Int(region.qy[band.row0 + row])
                for column in 0..<columns {
                    func vertical(_ plane: Int, _ taps: [Float]) -> Float {
                        let start = qyRow - (taps.count - 1) / 2 - band.latticeY0
                        var sum: Float = 0
                        for m in 0..<taps.count { sum = sum.addingProduct(taps[m], sums[(plane * band.latticeHeight + start + m) * columns + column]) }
                        return sum
                    }
                    let d = vertical(0, plan.py).addingProduct(plan.sign, vertical(1, plan.qy))
                    let f = (plan.m0 * d).addingProduct(plan.m1, vertical(2, plan.g1y))
                    let pixel = region.outputPixel(kx: region.kx0 + column, ky: region.ky0 + band.row0 + row)
                    output[pixel.v * width + pixel.u] = f
                }
            }
        }
        return output
    }
}

/// The uniforms of the `trGrainV5*` kernels (`TRGrainV5Uniforms` in `TRCompute.metal`: 30 four-byte fields, this order).
struct GrainFieldV5Uniforms {
    var latticeX0: Int32 = 0
    var latticeY0: Int32 = 0
    var latticeWidth: UInt32 = 0
    var latticeHeight: UInt32 = 0
    var columns: UInt32 = 0
    var rows: UInt32 = 0
    var bandRow0: UInt32 = 0
    var bandLatticeY0: Int32 = 0
    var bandLatticeHeight: UInt32 = 0
    var m0: Float = 0
    var m1: Float = 0
    var sign: Float = -1
    var countX0: UInt32 = 0
    var countX1: UInt32 = 0
    var countY0: UInt32 = 0
    var countY1: UInt32 = 0
    var offsetPX: UInt32 = 0
    var offsetQX: UInt32 = 0
    var offsetG1X: UInt32 = 0
    var offsetPY: UInt32 = 0
    var offsetQY: UInt32 = 0
    var offsetG1Y: UInt32 = 0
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

/// The GPU field of `grain` v5: the region's lattice generated on the CPU (``GrainV5Lattice``, float32, shared buffer),
/// then two compute passes per band of K rows (horizontal sums of the band's lattice rows, vertical sums and the mix),
/// encoded into Core Image's command buffer. Returns the lattice bytes (ruling Q1's measurement).
final class GrainFieldV5GPU: @unchecked Sendable {
    static let kernelNames = ["trGrainV5Horizontal", "trGrainV5Vertical"]
    let horizontal: any MTLComputePipelineState
    let vertical: any MTLComputePipelineState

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

    /// Encodes the field of the output-frame rectangle into `texture` (r32Float, region-sized, row 0 at the top).
    @discardableResult
    func encode(_ spec: GrainFieldSpec, plan: GrainFieldV5Float32Plan, x: Int, y: Int, width: Int, height: Int, into texture: any MTLTexture,
                commandBuffer: any MTLCommandBuffer) throws(PhotoError) -> Int {
        let device = texture.device
        let region = GrainFieldV4Region(spec, x: x, y: y, width: width, height: height)
        let rectangle = plan.lattice(region)
        var taps: [Float] = []
        var offsets: [UInt32] = []
        for part in [plan.px, plan.qx, plan.g1x, plan.py, plan.qy, plan.g1y] {
            offsets.append(UInt32(taps.count))
            taps += part
        }
        let latticeBytes = GrainV5Lattice.bytes(width: rectangle.width, height: rectangle.height)
        guard let tapBuffer = device.makeBuffer(bytes: taps, length: taps.count * 4, options: .storageModeShared),
              let qxBuffer = device.makeBuffer(bytes: region.qx, length: region.qx.count * 4, options: .storageModeShared),
              let qyBuffer = device.makeBuffer(bytes: region.qy, length: region.qy.count * 4, options: .storageModeShared),
              let latticeBuffer = device.makeBuffer(length: latticeBytes, options: .storageModeShared)
        else { throw PhotoError(.resourceUnavailable, retryability: .transient, safeDiagnostic: "the grain field buffers could not be made") }
        GrainV5Lattice.fill(seed: spec.seed, x0: rectangle.x0, width: rectangle.width, y0: rectangle.y0, height: rectangle.height,
                            into: latticeBuffer.contents().assumingMemoryBound(to: Float.self))
        let bands = plan.bands(region, stepY: spec.stepY)
        let maxBandHeight = bands.map(\.latticeHeight).max()!
        guard let sumBuffer = device.makeBuffer(length: 3 * maxBandHeight * region.kWidth * 4, options: .storageModePrivate),
              let encoder = commandBuffer.makeComputeCommandEncoder()
        else { throw PhotoError(.resourceUnavailable, retryability: .transient, safeDiagnostic: "the grain field could not be encoded") }
        var u = GrainFieldV5Uniforms()
        u.latticeX0 = Int32(rectangle.x0)
        u.latticeY0 = Int32(rectangle.y0)
        u.latticeWidth = UInt32(rectangle.width)
        u.latticeHeight = UInt32(rectangle.height)
        u.columns = UInt32(region.kWidth)
        u.m0 = plan.m0
        u.m1 = plan.m1
        u.sign = plan.sign
        (u.countX0, u.countX1, u.countY0, u.countY1) = (UInt32(plan.px.count), UInt32(plan.g1x.count), UInt32(plan.py.count), UInt32(plan.g1y.count))
        (u.offsetPX, u.offsetQX, u.offsetG1X, u.offsetPY, u.offsetQY, u.offsetG1Y) = (offsets[0], offsets[1], offsets[2], offsets[3], offsets[4], offsets[5])
        u.kx0 = Int32(region.kx0)
        u.ky0 = Int32(region.ky0)
        (u.p00x, u.p00y, u.ax, u.bx, u.ay, u.by) = (Int32(region.p00x), Int32(region.p00y), Int32(region.ax), Int32(region.bx),
                                                    Int32(region.ay), Int32(region.by))
        u.outputWidth = UInt32(width)
        u.outputHeight = UInt32(height)
        let size = MemoryLayout<GrainFieldV5Uniforms>.stride
        for band in bands {
            u.rows = UInt32(band.rows)
            u.bandRow0 = UInt32(band.row0)
            u.bandLatticeY0 = Int32(band.latticeY0)
            u.bandLatticeHeight = UInt32(band.latticeHeight)
            encoder.setComputePipelineState(horizontal)
            encoder.setBuffer(latticeBuffer, offset: 0, index: 0)
            encoder.setBuffer(tapBuffer, offset: 0, index: 1)
            encoder.setBuffer(qxBuffer, offset: 0, index: 2)
            encoder.setBuffer(sumBuffer, offset: 0, index: 3)
            encoder.setBytes(&u, length: size, index: 4)
            encoder.dispatchThreads(MTLSize(width: region.kWidth, height: band.latticeHeight, depth: 2), threadsPerThreadgroup: Self.threadgroup(horizontal))
            encoder.setComputePipelineState(vertical)
            encoder.setBuffer(sumBuffer, offset: 0, index: 0)
            encoder.setBuffer(tapBuffer, offset: 0, index: 1)
            encoder.setBuffer(qyBuffer, offset: 0, index: 2)
            encoder.setBytes(&u, length: size, index: 3)
            encoder.setTexture(texture, index: 0)
            encoder.dispatchThreads(MTLSize(width: region.kWidth, height: band.rows, depth: 1), threadsPerThreadgroup: Self.threadgroup(vertical))
        }
        encoder.endEncoding()
        return latticeBytes
    }
}

/// What the v5 field image of one render needs (immutable; equal requests are one image).
final class GrainFieldV5Request: NSObject, @unchecked Sendable {
    let spec: GrainFieldSpec
    let plan: GrainFieldV5Float32Plan
    let originX: Int
    let originY: Int
    let extentMinX: Int
    let extentMaxY: Int
    let gpu: GrainFieldV5GPU?

    init(spec: GrainFieldSpec, plan: GrainFieldV5Float32Plan, originX: Int, originY: Int, extentMinX: Int, extentMaxY: Int, gpu: GrainFieldV5GPU?) {
        self.spec = spec
        self.plan = plan
        self.originX = originX
        self.originY = originY
        self.extentMinX = extentMinX
        self.extentMaxY = extentMaxY
        self.gpu = gpu
    }

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? GrainFieldV5Request else { return false }
        return spec == other.spec && plan == other.plan && originX == other.originX && originY == other.originY && extentMinX == other.extentMinX
            && extentMaxY == other.extentMaxY && (gpu == nil) == (other.gpu == nil)
    }

    override var hash: Int {
        var hasher = Hasher()
        hasher.combine(spec)
        hasher.combine(plan)
        hasher.combine(originX)
        hasher.combine(originY)
        hasher.combine(extentMinX)
        hasher.combine(extentMaxY)
        return hasher.finalize()
    }
}

/// The v5 field image: one float32 channel (`.Rf`, which a processor keeps at float32 in every context; A-U8 reads it back
/// from the Develop context), the UNBOUNDED field `F` of exactly the region a render asks for, on the GPU when Core Image
/// gives a Metal command buffer and the kernels exist, else from the CPU twin (the same bits). Nothing is cached.
public final class GrainFieldV5Processor: CIImageProcessorKernel {
    static let requestKey = "request"

    /// Diagnostics: regions filled on the GPU and by the CPU twin, and ruling Q1's lattice measurement (the largest region
    /// and its lattice bytes, and the lattice bytes summed over all regions since the last reset).
    struct Statistics: Sendable {
        var gpu = 0
        var cpu = 0
        var largestRegionPixels = 0
        var largestLatticeBytes = 0
        var totalLatticeBytes = 0
    }
    static let statistics = Protected(Statistics())

    override public class var outputFormat: CIFormat { .Rf }
    override public class var outputIsOpaque: Bool { true }
    override public class var synchronizeInputs: Bool { false }

    override public class func process(with inputs: [any CIImageProcessorInput]?, arguments: [String: Any]?, output: any CIImageProcessorOutput) throws {
        guard let request = arguments?[requestKey] as? GrainFieldV5Request else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the grain field was asked for without its request")
        }
        let region = output.region.integral
        let width = Int(region.width), height = Int(region.height)
        guard width > 0, height > 0 else { return }
        let x = request.originX + Int(region.minX) - request.extentMinX
        let y = request.originY + request.extentMaxY - Int(region.maxY)
        let latticeBytes = request.plan.latticeBytes(GrainFieldV4Region(request.spec, x: x, y: y, width: width, height: height))
        func record(gpu: Bool) {
            statistics.withLock {
                if gpu { $0.gpu += 1 } else { $0.cpu += 1 }
                $0.largestRegionPixels = max($0.largestRegionPixels, width * height)
                $0.largestLatticeBytes = max($0.largestLatticeBytes, latticeBytes)
                $0.totalLatticeBytes += latticeBytes
            }
        }
        if let gpu = request.gpu, let texture = output.metalTexture, let commandBuffer = output.metalCommandBuffer,
           texture.pixelFormat == .r32Float {
            try gpu.encode(request.spec, plan: request.plan, x: x, y: y, width: width, height: height, into: texture, commandBuffer: commandBuffer)
            record(gpu: true)
            return
        }
        guard output.format == .Rf else {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "the grain field's output is not float32")
        }
        record(gpu: false)
        let values = GrainFieldV5Float.values(request.spec, plan: request.plan, x: x, y: y, width: width, height: height)
        let rowBytes = output.bytesPerRow
        let base = output.baseAddress
        values.withUnsafeBufferPointer { source in
            for row in 0..<height {
                base.advanced(by: row * rowBytes).assumingMemoryBound(to: Float.self).update(from: source.baseAddress! + row * width, count: width)
            }
        }
    }
}
