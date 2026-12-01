import Foundation
import PhotoDomain

/// The seeded noise infrastructure of OP-GRAIN-1 (S10–S15 operator sheets section 6.2; brief
/// section 3 "Seeded noise"): the PCG hash, the integer lattice, the separable Gaussian field
/// generator and the bounded cache of generated field tiles.
///
/// **Determinism.** Every number comes from the stored seed, integer lattice coordinates and
/// IEEE-754 double arithmetic in a fixed order. There is no clock, no random source and no
/// dependence on the region or thread that asks: a field value depends only on the field's
/// parameters and the pixel's place in the output frame. So a tile, a band and the whole frame
/// hold bit-identical values (GR-F1), 100% and export read the same field (GR-F2), and a reopen
/// or another machine reproduces it from the recipe (GR-F3).
public enum SeededNoise {
    // MARK: Hash and lattice

    /// The golden-ratio step between octaves.
    public static let octaveStep: UInt32 = 0x9E37_79B9

    /// PCG-RXS-M-XS-32 (fixed algorithm): `state = v·747796405 + 2891336453`;
    /// `word = ((state >> ((state >> 28) + 4)) ^ state)·277803737`; `(word >> 22) ^ word`
    /// (all mod 2³²). `pcg(0) = 129708002`.
    public static func pcg(_ value: UInt32) -> UInt32 {
        let state = value &* 747_796_405 &+ 2_891_336_453
        let word = ((state >> ((state >> 28) &+ 4)) ^ state) &* 277_803_737
        return (word >> 22) ^ word
    }

    /// `pcg(seed + o·0x9E3779B9)`: the first of the three chained hashes, one per octave.
    public static func octaveHash(seed: UInt32, octave: Int) -> UInt32 {
        pcg(seed &+ UInt32(truncatingIfNeeded: octave) &* octaveStep)
    }

    /// `pcg(octaveHash + qx)`: the second, one per lattice column (`qx` as two's-complement 32-bit).
    public static func columnHash(_ octaveHash: UInt32, qx: Int) -> UInt32 {
        pcg(octaveHash &+ UInt32(truncatingIfNeeded: qx))
    }

    /// `u(pcg(columnHash + qy))` with `u(h) = ((h >> 8) + 0.5)·2⁻²³ − 1`: uniform in (−1, 1),
    /// mean 0, variance 1/3.
    public static func value(_ columnHash: UInt32, qy: Int) -> Double {
        let hash = pcg(columnHash &+ UInt32(truncatingIfNeeded: qy))
        return (Double(hash >> 8) + 0.5) * 0x1p-23 - 1
    }

    /// The lattice value `g(o, qx, qy)`.
    public static func lattice(seed: UInt32, octave: Int, qx: Int, qy: Int) -> Double {
        value(columnHash(octaveHash(seed: seed, octave: octave), qx: qx), qy: qy)
    }

    // MARK: Gaussian taps

    /// The lattice taps of one axis at coordinate `q`: the `2R` integers
    /// `⌊q⌋ − R + 1 … ⌊q⌋ + R` with `R = ⌈3σ⌉ + 1` (the sheet's band halo), weighted by
    /// `exp(−(q − k)²/(2σ²))` and normalized to sum 1 (summed in ascending `k`).
    public struct AxisTaps: Sendable, Hashable {
        public let first: Int
        public let weights: [Double]
    }

    public static func tapRadius(sigma: Double) -> Int {
        Int((3 * sigma).rounded(.up)) + 1
    }

    public static func taps(at q: Double, sigma: Double) -> AxisTaps {
        let radius = tapRadius(sigma: sigma)
        let first = Int(q.rounded(.down)) - radius + 1
        var weights = [Double](repeating: 0, count: 2 * radius)
        var total = 0.0
        for n in 0..<(2 * radius) {
            let distance = q - Double(first + n)
            let weight = exp(-(distance * distance) / (2 * sigma * sigma))
            weights[n] = weight
            total += weight
        }
        for n in 0..<(2 * radius) { weights[n] /= total }
        return AxisTaps(first: first, weights: weights)
    }

    /// `σ_eff = √(σ² + (0.5/s)² − 0.25)` for one lattice step per render pixel `step = 1/s`
    /// (C-30): the same lattice values behind a Gaussian prefilter, never new random numbers.
    /// At `step = 1` it is `σ` exactly.
    public static func effectiveSigma(_ sigma: Double, step: Double) -> Double {
        (sigma * sigma + 0.25 * (step * step - 1)).squareRoot()
    }

    /// `c(σ)`: the factor that makes the field's variance 1 at full resolution. It is the sheet's
    /// summation at pixel offset (0.5, 0.5) over the lattice points within `⌈4σ⌉ + 1`:
    /// `c(0.5) = 3.5910`, `c(1.0) = 6.1406`, `c(1.5) = 9.2099`, `c(2.5) = 15.3496`.
    public static func normalizer(sigma: Double) -> Double {
        let radius = Int((4 * sigma).rounded(.up)) + 1
        var raw = [Double]()
        var total = 0.0
        for k in (-radius + 1)...radius {
            let distance = 0.5 - Double(k)
            let weight = exp(-(distance * distance) / (2 * sigma * sigma))
            raw.append(weight)
            total += weight
        }
        var one = 0.0
        for weight in raw { one += (weight / total) * (weight / total) }
        // Lattice values have variance 1/3; the two-dimensional weights are the outer product.
        return 1 / (one * one / 3).squareRoot()
    }
}

/// Everything a grain field depends on (the cache key of the brief: size, roughness, seed,
/// geometry, scale, and since ADR-103 the operation version). The image's origin in the output
/// frame is **not** part of it: a field is a function on the whole output frame, and every image
/// reads its own rectangle of it.
public struct GrainFieldSpec: Sendable, Hashable {
    public let seed: UInt32
    public let size: Int
    public let roughness: Int
    /// The grain version whose field this is: 1 (``GrainFieldGenerator``'s own definition) or 4
    /// (``GrainFieldV4``).
    public let version: Int
    public let frameX: Double
    public let frameY: Double
    public let stepX: Double
    public let stepY: Double
    public let dihedral: EffectsDihedral
    public let outputWidth: Int
    public let outputHeight: Int

    public init(seed: UInt32, size: Int, roughness: Int, frame: EffectsFrame, version: Int = GrainValues.legacyVersion) {
        self.seed = seed
        self.size = size
        self.roughness = roughness
        self.version = version
        frameX = frame.frameX
        frameY = frame.frameY
        stepX = frame.stepX
        stepY = frame.stepY
        dihedral = frame.dihedral
        outputWidth = frame.outputWidth
        outputHeight = frame.outputHeight
    }

    /// `σ₀ = 0.5 + 2·size/100` source pixels and `σ₁ = max(0.5, σ₀/2)` (tune).
    public static let sigmaBase = 0.5
    public static let sigmaSpan = 2.0
    public static let sigmaFloor = 0.5
    /// `F_c = bound·tanh(F/bound)` (C-31): |F_c| ≤ 4, so the luminance map never folds.
    public static let bound = 4.0

    public static func sigma(size: Int, octave: Int) -> Double {
        let sigma0 = sigmaBase + sigmaSpan * Double(size) / 100
        return octave == 0 ? sigma0 : max(sigmaFloor, sigma0 / 2)
    }

    /// `θ = (π/2)·roughness/100`: `F = cos θ·F₀ + sin θ·F₁` (unit variance).
    public var mix: (octave0: Double, octave1: Double) {
        let theta = Double.pi / 2 * Double(roughness) / 100
        return (cos(theta), sin(theta))
    }

    /// The lattice coordinate of the center of output-frame pixel `(x, y)`.
    public func latticePoint(x: Int, y: Int) -> (x: Double, y: Double) {
        let pixel = dihedral.sourcePixel(x: x, y: y, outputWidth: outputWidth, outputHeight: outputHeight)
        return (frameX + (Double(pixel.x) + 0.5) * stepX, frameY + (Double(pixel.y) + 0.5) * stepY)
    }
}

/// The field generator: `F_o(p) = c(σ_o)·Σ_ky w_y(ky)·(Σ_kx w_x(kx)·g(o, kx, ky))`, the inner sum
/// in ascending `kx`, the outer in ascending `ky`; `F = cos θ·F₀ + sin θ·F₁`;
/// `F_c = 4·tanh(F/4)`. Float64 throughout.
///
/// The crop frame's axes are the lattice's axes (the lattice is axis-aligned in the straightened
/// frame), so the field is separable for every straighten angle and every dihedral element:
/// ``values(_:x:y:width:height:)`` sums each lattice row once per column (the horizontal pass)
/// and then combines rows (the vertical pass). ``value(_:x:y:)`` is the same definition written
/// pixel by pixel; the two give bit-identical numbers, which the tests require.
public enum GrainFieldGenerator {
    /// One octave's unbounded field at one output-frame pixel (the definition, pixel by pixel).
    public static func octave(_ spec: GrainFieldSpec, octave: Int, x: Int, y: Int) -> Double {
        let sigma = GrainFieldSpec.sigma(size: spec.size, octave: octave)
        let point = spec.latticePoint(x: x, y: y)
        let tapsX = SeededNoise.taps(at: point.x, sigma: SeededNoise.effectiveSigma(sigma, step: spec.stepX))
        let tapsY = SeededNoise.taps(at: point.y, sigma: SeededNoise.effectiveSigma(sigma, step: spec.stepY))
        let base = SeededNoise.octaveHash(seed: spec.seed, octave: octave)
        var outer = 0.0
        for (m, weightY) in tapsY.weights.enumerated() {
            var inner = 0.0
            for (n, weightX) in tapsX.weights.enumerated() {
                inner += weightX * SeededNoise.value(SeededNoise.columnHash(base, qx: tapsX.first + n), qy: tapsY.first + m)
            }
            outer += weightY * inner
        }
        return SeededNoise.normalizer(sigma: sigma) * outer
    }

    /// `F` (both octaves mixed by the roughness) at one output-frame pixel.
    public static func unbounded(_ spec: GrainFieldSpec, x: Int, y: Int) -> Double {
        let mix = spec.mix
        return mix.octave0 * octave(spec, octave: 0, x: x, y: y) + mix.octave1 * octave(spec, octave: 1, x: x, y: y)
    }

    /// `F_c = 4·tanh(F/4)`.
    public static func bounded(_ field: Double) -> Double {
        GrainFieldSpec.bound * tanh(field / GrainFieldSpec.bound)
    }

    /// `F_c` at one output-frame pixel (the reference the tests compare everything with). A version-4
    /// spec is ``GrainFieldV4``'s.
    public static func value(_ spec: GrainFieldSpec, x: Int, y: Int) -> Double {
        if spec.version == GrainValues.v4Version { return GrainFieldV4.value(spec, x: x, y: y) }
        return bounded(unbounded(spec, x: x, y: y))
    }

    /// `F_c` for the rectangle `[x, x + width) × [y, y + height)` of the output frame, row-major,
    /// row 0 at the top. Bit-identical to ``value(_:x:y:)`` at every pixel, for every rectangle.
    public static func values(_ spec: GrainFieldSpec, x: Int, y: Int, width: Int, height: Int) -> [Double] {
        if spec.version == GrainValues.v4Version { return GrainFieldV4.values(spec, x: x, y: y, width: width, height: height) }
        guard width > 0, height > 0 else { return [] }
        // The rectangle in the crop frame K (D⁻¹ maps an axis-aligned rectangle to one).
        let cornerA = spec.dihedral.sourcePixel(x: x, y: y, outputWidth: spec.outputWidth, outputHeight: spec.outputHeight)
        let cornerB = spec.dihedral.sourcePixel(x: x + width - 1, y: y + height - 1, outputWidth: spec.outputWidth, outputHeight: spec.outputHeight)
        let kx0 = min(cornerA.x, cornerB.x), ky0 = min(cornerA.y, cornerB.y)
        let kWidth = abs(cornerA.x - cornerB.x) + 1, kHeight = abs(cornerA.y - cornerB.y) + 1
        let mix = spec.mix
        var field = [Double](repeating: 0, count: kWidth * kHeight)
        for octave in 0..<2 {
            let part = octaveRectangle(spec, octave: octave, kx: kx0, ky: ky0, width: kWidth, height: kHeight)
            let factor = octave == 0 ? mix.octave0 : mix.octave1
            if octave == 0 {
                for index in 0..<field.count { field[index] = factor * part[index] }
            } else {
                for index in 0..<field.count { field[index] = field[index] + factor * part[index] }
            }
        }
        // Into output-frame order.
        var output = [Double](repeating: 0, count: width * height)
        for row in 0..<height {
            for column in 0..<width {
                let pixel = spec.dihedral.sourcePixel(x: x + column, y: y + row, outputWidth: spec.outputWidth, outputHeight: spec.outputHeight)
                output[row * width + column] = bounded(field[(pixel.y - ky0) * kWidth + (pixel.x - kx0)])
            }
        }
        return output
    }

    /// One octave's unbounded field for a rectangle of the crop frame K (row-major), separably.
    static func octaveRectangle(_ spec: GrainFieldSpec, octave: Int, kx: Int, ky: Int, width: Int, height: Int) -> [Double] {
        let sigma = GrainFieldSpec.sigma(size: spec.size, octave: octave)
        let sigmaX = SeededNoise.effectiveSigma(sigma, step: spec.stepX)
        let sigmaY = SeededNoise.effectiveSigma(sigma, step: spec.stepY)
        let tapsX = (0..<width).map { SeededNoise.taps(at: spec.frameX + (Double(kx + $0) + 0.5) * spec.stepX, sigma: sigmaX) }
        let tapsY = (0..<height).map { SeededNoise.taps(at: spec.frameY + (Double(ky + $0) + 0.5) * spec.stepY, sigma: sigmaY) }
        let tapCountX = tapsX[0].weights.count, tapCountY = tapsY[0].weights.count
        // Flat copies for the two passes (the same numbers; no per-pixel array traffic).
        let firstsX = tapsX.map(\.first), firstsY = tapsY.map(\.first)
        let weightsX = tapsX.flatMap(\.weights), weightsY = tapsY.flatMap(\.weights)
        // The lattice columns and rows the rectangle reaches (the taps move monotonically).
        let latticeX0 = min(tapsX[0].first, tapsX[width - 1].first)
        let latticeX1 = max(tapsX[0].first, tapsX[width - 1].first) + tapCountX - 1
        let latticeY0 = min(tapsY[0].first, tapsY[height - 1].first)
        let latticeY1 = max(tapsY[0].first, tapsY[height - 1].first) + tapCountY - 1
        let base = SeededNoise.octaveHash(seed: spec.seed, octave: octave)
        let columnHashes = (latticeX0...latticeX1).map { SeededNoise.columnHash(base, qx: $0) }
        let latticeRows = latticeY1 - latticeY0 + 1
        // Horizontal pass: for each lattice row, the inner sum at each column.
        var horizontal = [Double](repeating: 0, count: latticeRows * width)
        var line = [Double](repeating: 0, count: columnHashes.count)
        for latticeRow in 0..<latticeRows {
            let qy = latticeY0 + latticeRow
            for index in 0..<columnHashes.count { line[index] = SeededNoise.value(columnHashes[index], qy: qy) }
            for column in 0..<width {
                let start = firstsX[column] - latticeX0
                let weights = column * tapCountX
                var inner = 0.0
                for n in 0..<tapCountX { inner += weightsX[weights + n] * line[start + n] }
                horizontal[latticeRow * width + column] = inner
            }
        }
        // Vertical pass: the outer sum, then the normalizer.
        let normalizer = SeededNoise.normalizer(sigma: sigma)
        var result = [Double](repeating: 0, count: width * height)
        for row in 0..<height {
            let start = firstsY[row] - latticeY0
            let weights = row * tapCountY
            for column in 0..<width {
                var outer = 0.0
                for m in 0..<tapCountY { outer += weightsY[weights + m] * horizontal[(start + m) * width + column] }
                result[row * width + column] = normalizer * outer
            }
        }
        return result
    }
}

/// The bounded cache of generated field tiles ("the field texture is cached by size, roughness,
/// seed, geometry and scale in a bounded cache"). A tile is `tileSize × tileSize` Float32 values
/// of `F_c` at fixed positions of the output frame, so every image, band or region of the same
/// field reads the same tiles. The cache is reconstructible: evicting a tile only costs its
/// regeneration, which gives the same bytes.
///
/// Bound: `limitBytes` (least recently used first). Generation runs outside the lock; two
/// callers that miss the same tile both generate it (same bytes) and one result is kept.
public final class GrainFieldCache: @unchecked Sendable {
    public static let tileSize = 256
    /// 48 MiB: an R7 fit field (70 tiles, 18 MiB) and a 100% view's tiles together.
    public static let defaultLimitBytes = 48 * 1024 * 1024

    /// The process-wide cache the grain node reads (reconstructible; never authoritative).
    public static let shared = GrainFieldCache()

    public struct Statistics: Sendable, Hashable {
        public var tiles = 0
        public var bytes = 0
        public var hits = 0
        public var generated = 0
        public var evictions = 0
    }

    struct TileKey: Hashable {
        let spec: GrainFieldSpec
        let tileX: Int
        let tileY: Int
    }

    private struct Entry {
        let values: [Float]
        var lastUse: UInt64
    }

    private struct State {
        var entries: [TileKey: Entry] = [:]
        var clock: UInt64 = 0
        var statistics = Statistics()
    }

    public let limitBytes: Int
    private let state = Protected(State())

    public init(limitBytes: Int = GrainFieldCache.defaultLimitBytes) {
        self.limitBytes = limitBytes
    }

    public var statistics: Statistics {
        state.withLock { state in
            var copy = state.statistics
            copy.tiles = state.entries.count
            copy.bytes = state.entries.count * Self.tileBytes
            return copy
        }
    }

    public func removeAll() {
        state.withLock { $0.entries.removeAll() }
    }

    static let tileBytes = tileSize * tileSize * MemoryLayout<Float>.size

    /// The Float32 tile `(tileX, tileY)` of a field: output-frame pixels
    /// `[tileX·256, tileX·256 + 256) × [tileY·256, …)`.
    static func generate(_ key: TileKey) -> [Float] {
        GrainFieldGenerator.values(key.spec, x: key.tileX * tileSize, y: key.tileY * tileSize, width: tileSize, height: tileSize)
            .map { Float($0) }
    }

    func tile(_ key: TileKey, store: Bool) -> [Float] {
        let cached: [Float]? = state.withLock { state in
            guard var entry = state.entries[key] else { return nil }
            state.clock += 1
            entry.lastUse = state.clock
            state.entries[key] = entry
            state.statistics.hits += 1
            return entry.values
        }
        if let cached { return cached }
        let values = Self.generate(key)
        state.withLock { state in
            state.statistics.generated += 1
            guard store, Self.tileBytes <= limitBytes else { return }
            state.clock += 1
            state.entries[key] = Entry(values: values, lastUse: state.clock)
            while state.entries.count * Self.tileBytes > limitBytes,
                  let oldest = state.entries.min(by: { $0.value.lastUse < $1.value.lastUse })?.key {
                state.entries[oldest] = nil
                state.statistics.evictions += 1
            }
        }
        return values
    }

    /// `F_c` as Float32 for the rectangle `[x, x + width) × [y, y + height)` of the output frame,
    /// row-major, row 0 at the top, assembled from tiles. Missing tiles are generated in parallel
    /// (bounded by the processor count). `store: false` (export) reads cached tiles but keeps
    /// none, so one export never evicts the preview's field.
    public func field(_ spec: GrainFieldSpec, x: Int, y: Int, width: Int, height: Int, store: Bool = true) -> [Float] {
        guard width > 0, height > 0 else { return [] }
        let size = Self.tileSize
        let tileX0 = Self.floorDivide(x, size), tileX1 = Self.floorDivide(x + width - 1, size)
        let tileY0 = Self.floorDivide(y, size), tileY1 = Self.floorDivide(y + height - 1, size)
        var keys: [TileKey] = []
        for tileY in tileY0...tileY1 {
            for tileX in tileX0...tileX1 { keys.append(TileKey(spec: spec, tileX: tileX, tileY: tileY)) }
        }
        let tiles = Protected([[Float]](repeating: [], count: keys.count))
        let wanted = keys
        DispatchQueue.concurrentPerform(iterations: wanted.count) { index in
            let values = self.tile(wanted[index], store: store)
            tiles.withLock { $0[index] = values }
        }
        let filled = tiles.withLock { $0 }
        var output = [Float](repeating: 0, count: width * height)
        for (index, key) in keys.enumerated() {
            let values = filled[index]
            let left = max(x, key.tileX * size), right = min(x + width, (key.tileX + 1) * size)
            let top = max(y, key.tileY * size), bottom = min(y + height, (key.tileY + 1) * size)
            guard left < right, top < bottom else { continue }
            for row in top..<bottom {
                let source = (row - key.tileY * size) * size + (left - key.tileX * size)
                let destination = (row - y) * width + (left - x)
                for offset in 0..<(right - left) { output[destination + offset] = values[source + offset] }
            }
        }
        return output
    }

    /// `⌊a / b⌋` for `b > 0` (Swift's `/` truncates toward zero).
    static func floorDivide(_ a: Int, _ b: Int) -> Int {
        a >= 0 ? a / b : -((-a + b - 1) / b)
    }
}
