import CoreImage
import Foundation
import PhotoDomain

/// One point curve baked for the GPU (S10–S15 operator sheet 2.1 "Evaluation"; brief section 3
/// "LUT baker"; ADR-060 item 4): **16,384** Float32 samples of the Float64 curve on [0, 1], plus
/// the curve's value and slope at both ends for the analytic linear extension outside [0, 1].
///
/// Only point curves are baked. The parametric curve is evaluated analytically in the kernel,
/// never composed into the master table (orchestrator ruling on S11, 2026-10-02): a single table
/// of `master ∘ parametric` was 6.70×10⁻⁴ away from the curve where the parametric curve
/// steepens a one-unit step (Darks −100 / Lights +100), above the 2×10⁻⁴ bound.
///
/// 16,384 samples, never 4,096: with knots one unit apart (which a preset may carry) a
/// 4,096-entry table is 2.54×10⁻³ away from the curve; 16,384 entries are within 1.75×10⁻⁴
/// (lab E-CURVE), inside the 2×10⁻⁴ bound of T-LUT.
///
/// ``callAsFunction(_:)`` is the kernel's arithmetic in Float32 (`trCurveLookup` in
/// `Shaders/TRCurveKernels.ci.metal`), so the table's error against the Float64 curve can be
/// measured on the CPU, without a GPU.
public struct CurveLUT: Sendable, Hashable {
    public static let sampleCount = 16_384

    /// `samples[i] = Float(f(i / (count − 1)))`.
    public let samples: [Float]
    /// `f(0)`, `f′(0)`, `f(1)`, `f′(1)`.
    public let startValue: Float
    public let startSlope: Float
    public let endValue: Float
    public let endSlope: Float

    /// Bakes `function` (Float64, defined on [0, 1]).
    public init(count: Int = CurveLUT.sampleCount, startValue: Double, startSlope: Double, endValue: Double, endSlope: Double,
                _ function: (Double) -> Double) {
        precondition(count >= 2, "a curve table has at least two samples")
        let last = Double(count - 1)
        var samples = [Float](repeating: 0, count: count)
        for index in 0..<count {
            samples[index] = Float(function(Double(index) / last))
        }
        self.samples = samples
        self.startValue = Float(startValue)
        self.startSlope = Float(startSlope)
        self.endValue = Float(endValue)
        self.endSlope = Float(endSlope)
    }

    /// The table of one point curve.
    public init(_ curve: PointCurve, count: Int = CurveLUT.sampleCount) {
        self.init(count: count, startValue: curve.startValue, startSlope: curve.startSlope, endValue: curve.endValue,
                  endSlope: curve.endSlope) { curve($0) }
    }

    /// The uniform of one table: `(f(0), f′(0), f(1), f′(1))`.
    public var ends: [Float] { [startValue, startSlope, endValue, endSlope] }

    /// The curve at an encoded value, exactly as the kernel computes it (Float32): linear
    /// interpolation between two samples inside [0, 1], the linear extension outside.
    public func callAsFunction(_ x: Float) -> Float {
        if x <= 0 { return startValue + startSlope * x }
        if x >= 1 { return endValue + endSlope * (x - 1) }
        let last = Float(samples.count - 1)
        let position = x * last
        let index = min(position.rounded(.down), last - 1)
        let t = position - index
        let lower = samples[Int(index)]
        let upper = samples[Int(index) + 1]
        return lower + (upper - lower) * t
    }

    /// The table's texels, four Float32 per sample: `(hi, lo, 0, 1)` with `hi` the sample
    /// rounded to half precision and `lo = sample − hi` (exact in Float32). The kernel adds the
    /// two, so a table that Core Image copies into a half-float intermediate (the preview
    /// context's working format) still yields the sample to about 10⁻⁷, and a Float32 texture
    /// yields it exactly.
    public func texels() -> [Float] {
        var texels = [Float](repeating: 0, count: samples.count * 4)
        for (index, sample) in samples.enumerated() {
            let high = Float(Float16(sample))
            texels[index * 4] = high
            texels[index * 4 + 1] = sample - high
            texels[index * 4 + 3] = 1
        }
        return texels
    }

    /// The table as a `count × 1` image without a color space (data, never color-matched),
    /// sampled at texel centers.
    public func image() -> CIImage {
        let data = texels().withUnsafeBufferPointer { Data(buffer: $0) }
        return CIImage(
            bitmapData: data, bytesPerRow: samples.count * 4 * MemoryLayout<Float>.size,
            size: CGSize(width: samples.count, height: 1), format: .RGBAf, colorSpace: nil
        ).samplingNearest()
    }
}

/// What one baked curve stands for: the point curve's knots themselves (their hash is the cache
/// key's hash; equal knots are the same table, whether the master or a channel uses them).
public struct CurveLUTKey: Sendable, Hashable {
    public let knots: [CurveKnot]

    public init(_ knots: [CurveKnot]) {
        self.knots = knots
    }
}

/// A baked curve with its texture image.
public struct BakedCurve: Sendable {
    public let table: CurveLUT
    public let image: CIImage
}

/// The bounded cache of baked curves (brief section 3: "cache keyed by the curve parameter
/// hash"; section 6: "a curve → LUT rebake only"). A drag of one knot changes one curve, so each
/// frame bakes at most one table (16,384 Hermite evaluations) and the other three are hits. A
/// region value or split changes no table at all (the parametric curve is a uniform).
///
/// At most ``capacity`` tables are kept, least recently used first out: 16 tables are about
/// 5 MB (64 KiB of samples and 256 KiB of texels each). The cache is reconstructible state,
/// never authoritative.
public final class CurveLUTCache: Sendable {
    public static let shared = CurveLUTCache()
    public static let capacity = 16

    public struct Statistics: Sendable, Hashable {
        public var hits = 0
        public var bakes = 0
        public var entries = 0
    }

    private struct State {
        /// Least recently used first.
        var entries: [(key: CurveLUTKey, curve: BakedCurve)] = []
        var statistics = Statistics()
    }

    private let state = Protected(State())
    private let capacity: Int

    public init(capacity: Int = CurveLUTCache.capacity) {
        self.capacity = max(1, capacity)
    }

    public var statistics: Statistics {
        state.withLock { state in
            var statistics = state.statistics
            statistics.entries = state.entries.count
            return statistics
        }
    }

    /// The baked curve of a key: from the cache, or baked now (outside the lock; a second
    /// thread baking the same key at the same moment produces an equal table).
    public func baked(_ key: CurveLUTKey) -> BakedCurve {
        let cached: BakedCurve? = state.withLock { state in
            guard let index = state.entries.firstIndex(where: { $0.key == key }) else { return nil }
            let entry = state.entries.remove(at: index)
            state.entries.append(entry)
            state.statistics.hits += 1
            return entry.curve
        }
        if let cached { return cached }
        let table = CurveLUT(PointCurve(key.knots) ?? .identity)
        let curve = BakedCurve(table: table, image: table.image())
        state.withLock { state in
            state.statistics.bakes += 1
            if !state.entries.contains(where: { $0.key == key }) {
                state.entries.append((key: key, curve: curve))
                if state.entries.count > capacity { state.entries.removeFirst(state.entries.count - capacity) }
            }
        }
        return curve
    }

    /// Drops every table (tests).
    public func removeAll() {
        state.withLock { $0.entries.removeAll() }
    }
}
