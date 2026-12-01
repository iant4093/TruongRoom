import Foundation
import PhotoDomain

/// The taps of one axis of OP-RESIZE-1 (S21 brief 3.2): Lanczos-3, `L(x) = sinc(x)·sinc(x/3)` for
/// −3 ≤ x < 3, built on the CPU and shared by the CPU reference and the Metal kernels.
///
/// For input size `n` and output size `m`: `scale = n/m`, `fs = max(scale, 1)`, support `3·fs`
/// (so a downscale widens the kernel and an upscale keeps 3), `center = (i + ½)·scale`. The taps
/// of output sample `i` are the source samples `j ∈ [xmin, xmax)` with
/// `xmin = max(0, ⌊center − support + ½⌋)`, `xmax = min(n, ⌊center + support + ½⌋)` and weight
/// `L((j − center + ½)/fs)`. Taps outside the image are dropped and the rest are renormalized to
/// sum 1. Weights are computed in double and stored as float32.
///
/// This tap set and these weights are defined to equal those of Pillow 12.3.0's
/// `precompute_coeffs` for `Image.LANCZOS` (reference study only; this code is our own), which
/// gives an independent oracle in Pillow's float mode (T21-6).
///
/// The **main lobe** of a sample is the run of taps with `|(j − center + ½)/fs| < 1`. Anti-ringing
/// (variant V1, chosen by E-RS1): after each pass a sample is raised to the minimum of its
/// main-lobe taps, so the negative lobes of the kernel cannot draw a dark halo below the local
/// surroundings. The bright side is left alone.
struct LanczosAxisPlan: Sendable, Equatable {
    static let lobes = 3.0

    let inputSize: Int
    let outputSize: Int
    /// Table columns per output sample: `⌈support⌉·2 + 1`.
    let tapCount: Int
    /// Per output sample: (first source index, taps, first main-lobe tap, main-lobe taps).
    let bounds: [SIMD4<Int32>]
    /// `outputSize × tapCount` weights; unused columns are 0.
    let weights: [Float]

    /// The size does not change: the pass is skipped (exact identity).
    var isIdentity: Bool { inputSize == outputSize }

    init(inputSize: Int, outputSize: Int) {
        precondition(inputSize > 0 && outputSize > 0, "resample sizes must be positive")
        self.inputSize = inputSize
        self.outputSize = outputSize
        let scale = Double(inputSize) / Double(outputSize)
        let filterScale = max(scale, 1.0)
        let support = Self.lobes * filterScale
        let step = 1.0 / filterScale
        let tapCount = Int(support.rounded(.up)) * 2 + 1
        self.tapCount = tapCount
        var bounds = [SIMD4<Int32>](repeating: .zero, count: outputSize)
        var weights = [Float](repeating: 0, count: outputSize * tapCount)
        var values = [Double](repeating: 0, count: tapCount)
        for index in 0..<outputSize {
            let center = (Double(index) + 0.5) * scale
            var first = Int(center - support + 0.5)
            if first < 0 { first = 0 }
            var end = Int(center + support + 0.5)
            if end > inputSize { end = inputSize }
            let count = end - first
            var total = 0.0
            var mainFirst = -1
            var mainCount = 0
            for tap in 0..<count {
                let argument = (Double(tap + first) - center + 0.5) * step
                let weight = Self.lanczos(argument)
                values[tap] = weight
                total += weight
                if abs(argument) < 1 {
                    if mainFirst < 0 { mainFirst = tap }
                    mainCount += 1
                }
            }
            for tap in 0..<count {
                weights[index * tapCount + tap] = Float(total != 0 ? values[tap] / total : values[tap])
            }
            bounds[index] = SIMD4(Int32(first), Int32(count), Int32(max(mainFirst, 0)), Int32(mainCount))
        }
        self.bounds = bounds
        self.weights = weights
    }

    static func sinc(_ x: Double) -> Double {
        if x == 0 { return 1 }
        let argument = x * Double.pi
        return sin(argument) / argument
    }

    static func lanczos(_ x: Double) -> Double {
        (-lobes <= x && x < lobes) ? sinc(x) * sinc(x / lobes) : 0
    }
}

/// The memory and the steps of one photo's output stage (S21 brief 3.1), used by the renderer and
/// mirrored by ``ExportItemDescriptor``'s estimate.
struct OutputStageLayout: Sendable, Equatable {
    static let floatBytesPerPixel = 16
    static let lumaBytesPerPixel = 4

    let plan: OutputStagePlan

    /// The intermediate after the horizontal pass: output width × source height.
    var intermediateBytes: Int {
        plan.resizes ? plan.outputSize.width * plan.sourceSize.height * Self.floatBytesPerPixel : 0
    }
    /// The linear float output surface.
    var outputSurfaceBytes: Int { plan.outputSize.pixels * Self.floatBytesPerPixel }
    /// The horizontally blurred luminance plane of the sharpener.
    var lumaBytes: Int { plan.sharpening == nil ? 0 : plan.outputSize.pixels * Self.lumaBytesPerPixel }
}
