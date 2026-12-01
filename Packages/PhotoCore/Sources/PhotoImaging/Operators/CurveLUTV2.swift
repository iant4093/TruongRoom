import CoreImage
import Foundation
import PhotoDomain

/// One point curve of `toneCurve` version 2 (V5-PC; ADR-120 item 9; plan §3.3) as its lookup table: the frozen
/// arm's `lut` (`vpc.py`): the natural cubic spline (``NaturalPointCurve``) sampled at **4,081** points evenly
/// spaced on the 0…255 axis (step 1/16, exact in binary), two knots a straight line, every sample clipped to
/// [0, 255]. Between samples the curve is read by linear interpolation (`np.interp`), so the table **is** the
/// operator, not an approximation of the spline: the CPU reference and the GPU read the same 4,081 numbers.
///
/// - ``samples``: Float64, on the 0…255 axis (the CPU reference, compared with the goldens).
/// - ``gpuSamples``: the same divided by 255 in Float32 (the kernel works on the encoded [0, 1] axis).
/// - ``texels()`` / ``image()``: the GPU table, `(hi, lo, 0, 1)` per sample with `hi` exact in half precision
///   (as version 1's ``CurveLUT``), so a half-float copy of the table keeps each sample to about 1e-7.
public struct CurveLUTV2: Sendable, Hashable {
    /// `ToneProcessV3Tables.V5PC.lutSamples` (4,081); at least 4,081 by contract (plan §3.3).
    public static let sampleCount = ToneProcessV3Tables.V5PC.lutSamples
    /// The 0…255 axis.
    public static let domainHigh = ToneProcessV3Tables.V5PC.lutDomainHigh
    /// The spacing of the samples on the 0…255 axis: 255 / 4080 = 1/16.
    public static let step = (ToneProcessV3Tables.V5PC.lutDomainHigh - ToneProcessV3Tables.V5PC.lutDomainLow) / Double(sampleCount - 1)

    public let knots: [CurveKnot]
    /// `samples[i]` = the curve at `i · step` (0…255 axis), Float64.
    public let samples: [Double]
    /// `Float(samples[i] / 255)`.
    public let gpuSamples: [Float]

    /// Nil when the list is not a point curve.
    public init?(_ knots: [CurveKnot]) {
        guard let curve = NaturalPointCurve(knots) else { return nil }
        self.knots = knots
        var samples = [Double](repeating: 0, count: Self.sampleCount)
        for index in 0..<Self.sampleCount {
            samples[index] = curve(Double(index) * Self.step)
        }
        self.samples = samples
        gpuSamples = samples.map { Float($0 / Self.domainHigh) }
    }

    /// The table of the identity curve `[(0, 0), (255, 255)]` (bound to the kernel for an absent curve, never read).
    public static let identity = CurveLUTV2(ToneCurveValues.identityKnots)!

    /// The curve at `x` on the 0…255 axis, as `np.interp(x, XS, T)` (Float64): linear between the two samples
    /// around `x`, the end samples outside [0, 255].
    public func callAsFunction(_ x: Double) -> Double {
        if !(x > 0) { return samples[0] }
        let last = Self.sampleCount - 1
        if x >= Self.domainHigh { return samples[last] }
        let index = min(Int((x / Self.step).rounded(.down)), last - 1)
        let x0 = Double(index) * Self.step
        let slope = (samples[index + 1] - samples[index]) / Self.step
        return slope * (x - x0) + samples[index]
    }

    /// The kernel's lookup (`trCurveV2Lookup`) in Float32 on the encoded [0, 1] axis, for its emulation: position
    /// `e · 4080`, linear interpolation between two samples, the end samples outside [0, 1].
    public func lookup(_ encoded: Float) -> Float {
        let last = Float(Self.sampleCount - 1)
        let position = min(max(encoded, 0), 1) * last
        let index = min(position.rounded(.down), last - 1)
        let t = position - index
        let lower = gpuSamples[Int(index)]
        let upper = gpuSamples[Int(index) + 1]
        return lower + (upper - lower) * t
    }

    /// Four Float32 per sample: `(hi, lo, 0, 1)`, `hi` the sample rounded to half precision and `lo = sample − hi`.
    public func texels() -> [Float] {
        var texels = [Float](repeating: 0, count: gpuSamples.count * 4)
        for (index, sample) in gpuSamples.enumerated() {
            let high = Float(Float16(sample))
            texels[index * 4] = high
            texels[index * 4 + 1] = sample - high
            texels[index * 4 + 3] = 1
        }
        return texels
    }

    /// The table as a `4081 × 1` image without a color space (data, never color-matched), sampled at texel centers.
    public func image() -> CIImage {
        let data = texels().withUnsafeBufferPointer { Data(buffer: $0) }
        return CIImage(
            bitmapData: data, bytesPerRow: gpuSamples.count * 4 * MemoryLayout<Float>.size,
            size: CGSize(width: gpuSamples.count, height: 1), format: .RGBAf, colorSpace: nil
        ).samplingNearest()
    }

    public static func == (lhs: CurveLUTV2, rhs: CurveLUTV2) -> Bool { lhs.knots == rhs.knots }
    public func hash(into hasher: inout Hasher) { hasher.combine(knots) }
}

/// A version-2 table with its texture image.
public struct BakedCurveV2: Sendable {
    public let table: CurveLUTV2
    public let image: CIImage
}

/// The bounded cache of version-2 tables, keyed by the knots (as version 1's ``CurveLUTCache``: a knot drag bakes
/// one table of 4,081 spline evaluations; at most ``capacity`` tables, least recently used out; about 100 KB per
/// table). Reconstructible state, never authoritative.
public final class CurveLUTV2Cache: Sendable {
    public static let shared = CurveLUTV2Cache()
    public static let capacity = 16

    public struct Statistics: Sendable, Hashable {
        public var hits = 0
        public var bakes = 0
        public var entries = 0
    }

    private struct State {
        /// Least recently used first.
        var entries: [(key: [CurveKnot], curve: BakedCurveV2)] = []
        var statistics = Statistics()
    }

    private let state = Protected(State())
    private let capacity: Int

    public init(capacity: Int = CurveLUTV2Cache.capacity) {
        self.capacity = max(1, capacity)
    }

    public var statistics: Statistics {
        state.withLock { state in
            var statistics = state.statistics
            statistics.entries = state.entries.count
            return statistics
        }
    }

    /// The baked table of a knot list (a list that is not a point curve gets the identity table; the values type
    /// never holds one).
    public func baked(_ knots: [CurveKnot]) -> BakedCurveV2 {
        let cached: BakedCurveV2? = state.withLock { state in
            guard let index = state.entries.firstIndex(where: { $0.key == knots }) else { return nil }
            let entry = state.entries.remove(at: index)
            state.entries.append(entry)
            state.statistics.hits += 1
            return entry.curve
        }
        if let cached { return cached }
        let table = CurveLUTV2(knots) ?? .identity
        let curve = BakedCurveV2(table: table, image: table.image())
        state.withLock { state in
            state.statistics.bakes += 1
            if !state.entries.contains(where: { $0.key == knots }) {
                state.entries.append((key: knots, curve: curve))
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
