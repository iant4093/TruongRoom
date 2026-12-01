import Foundation
import PhotoDomain

// MARK: - Constants (ADR-095.2)

/// **The constants of OP-DETAIL-BAND-2 (`detailBand` v2), behind one type** (ADR-095; E-DB card 2,
/// lab `q06-e-db-card2-2026-10-17`, predeclared sha256 ccdb0187…af22). Every number the v2
/// operator reads comes from here. The remap constants are the arms SELECTED on the development
/// set and CONFIRMED on F3 (ADR-095.2); the pyramid kernel, the level scales and the midtone width
/// are fixed by the card (not arms).
///
/// **Not frozen:** ``isFrozen`` is the one flag of ``DetailBandConstants`` and stays false until
/// the GPU cost lines of ADR-095.4 are measured on a quiet host and pass
/// (`DetailBandV2CostTests`). A change of any value is a new ``version`` (and a new kernel version).
public struct DetailBandPyramidConstants: Sendable, Hashable {
    /// 2: OP-DETAIL-BAND-2 (`DetailBandValues.version` 2).
    public let version: Int
    /// k_t = textureGain · texture / 100; σ_t and τ_t in EV (τ gates positive Texture only, C-25).
    public let textureGain: Double
    public let textureSigma: Double
    public let textureGate: Double
    /// k_c = clarityGain · clarity / 100; σ_c in EV; τ_c (0: no gate).
    public let clarityGain: Double
    public let claritySigma: Double
    public let clarityGate: Double
    /// The level scales ς_t = texturePixels / referenceLongEdge and ς_c2 = clarityPixels /
    /// referenceLongEdge: texture on levels 0–2 and clarity on levels 3–5 at the reference size.
    public let referenceLongEdge: Double
    public let texturePixels: Double
    public let clarityPixels: Double
    /// The half-width in EV of Clarity's midtone weight bump(g; 0, w) on the level's local mean.
    public let midtoneWidth: Double

    public init(version: Int, textureGain: Double, textureSigma: Double, textureGate: Double, clarityGain: Double, claritySigma: Double,
                clarityGate: Double, referenceLongEdge: Double, texturePixels: Double, clarityPixels: Double, midtoneWidth: Double) {
        self.version = version
        self.textureGain = textureGain
        self.textureSigma = textureSigma
        self.textureGate = textureGate
        self.clarityGain = clarityGain
        self.claritySigma = claritySigma
        self.clarityGate = clarityGate
        self.referenceLongEdge = referenceLongEdge
        self.texturePixels = texturePixels
        self.clarityPixels = clarityPixels
        self.midtoneWidth = midtoneWidth
    }

    /// ADR-095.2: texture T-g0.8-s0.25-t0.04, clarity C-g0.4-s0.4-t0; ς_t = 4/6960, ς_c2 = 32/6960, w = 3.
    public static let selected = DetailBandPyramidConstants(
        version: 2, textureGain: 0.8, textureSigma: 0.25, textureGate: 0.04, clarityGain: 0.4, claritySigma: 0.4, clarityGate: 0,
        referenceLongEdge: 6960, texturePixels: 4, clarityPixels: 32, midtoneWidth: 3
    )

    /// **The constants this build renders version 2 with.**
    public static let current = selected

    /// False until the cost lines of ADR-095.4 pass (the one flag of ``DetailBandConstants``).
    public static var isFrozen: Bool { DetailBandConstants.isFrozen }

    /// The weights (w_t(ℓ), w_c(ℓ)) of levels 0…``DetailBandPyramid/maximumLevel`` for a render
    /// frame of this long edge: with ς_ℓ = 2^ℓ / longEdge, a = log2(ς_ℓ/ς_t), b = log2(ς_ℓ/ς_c2),
    /// w_t = 1 − S(a) and w_c = S(a)·(1 − S(b)) (S = smoothstep on [0, 1], clamped).
    public func levelWeights(renderLongEdge: Int) -> [(texture: Double, clarity: Double)] {
        let textureScale = texturePixels / referenceLongEdge
        let clarityScale = clarityPixels / referenceLongEdge
        return (0...DetailBandPyramid.maximumLevel).map { level in
            let scale = Double(1 << level) / Double(max(1, renderLongEdge))
            let a = BasicToneCurve.smoothstep(log2(scale / textureScale))
            let b = BasicToneCurve.smoothstep(log2(scale / clarityScale))
            return (1 - a, a * (1 - b))
        }
    }
}

// MARK: - The pyramid's kernels

/// The fixed parts of OP-DETAIL-BAND-2's pyramid: the 5-tap binomial w = [1, 4, 6, 4, 1]/16
/// (Burt–Adelson), the equivalent kernels of every level, the half-sample mirror, the 64-pixel
/// alignment and the dependency radius.
///
/// **Equivalent kernels** (1D, offsets from the level-0 position 2^ℓ·p of sample p):
/// - K_ℓ, with G_ℓ(p) = Σ_u K_ℓ(u)·L(2^ℓ p + u): K_0 = δ, K_{ℓ+1}(u) = Σ_m w(m)·K_ℓ(u − 2^ℓ m);
///   half-width 2^(ℓ+1) − 2;
/// - E_ℓ^φ, with EXPAND(G_{ℓ+1})(p) = Σ_u E_ℓ^φ(u)·L(2^ℓ p + u) for p ≡ φ (mod 2):
///   E_ℓ^φ(u) = Σ_{m ≡ φ} 2·w(m)·K_{ℓ+1}(u + 2^ℓ m); half-width 6·2^ℓ − 2 (phase 0).
///
/// In 2D the Laplacian coefficient of an image f at sample p is
/// `Lap_ℓ[f](p) = Σ_{u,v} (K_ℓ(u)·K_ℓ(v) − E_ℓ^{φy}(u)·E_ℓ^{φx}(v))·f(2^ℓ p + (u, v))` (u rows, v columns).
/// All weights are dyadic rationals, exact in Float64.
public enum DetailBandPyramid {
    /// The deepest level any frame uses (w_c is 0 beyond level 10 up to a 65,535 px long edge).
    public static let maximumLevel = 11
    /// Band and tile origins are multiples of this (2^(ℓmax + 1) at the 6960 px reference).
    public static let alignment = 64
    /// The binomial taps w(−2…2).
    public static let taps: [Double] = [1.0 / 16, 4.0 / 16, 6.0 / 16, 4.0 / 16, 1.0 / 16]

    /// One level's equivalent kernels, stored on the union support `[−radius, radius]`.
    public struct LevelKernel: Sendable {
        public let level: Int
        /// The union half-width R_ℓ = 6·2^ℓ − 2.
        public let radius: Int
        /// K_ℓ's half-width 2^(ℓ+1) − 2.
        public let gaussianRadius: Int
        /// K_ℓ, E_ℓ^0 and E_ℓ^1 at index u + radius.
        public let gaussian: [Double]
        public let expand: [[Double]]
        /// The half-width of the nonzero support of K_ℓ and E_ℓ^φ together, per phase (the
        /// window of a sample of phase φ; phase 1 is narrower).
        public let phaseRadius: [Int]

        public func k(_ u: Int) -> Double { gaussian[u + radius] }
        public func e(_ phase: Int, _ u: Int) -> Double { expand[phase][u + radius] }
    }

    /// K_ℓ for ℓ = 0…maximumLevel + 1 as (half-width, values at u + half-width).
    private static let gaussians: [(radius: Int, values: [Double])] = {
        var out: [(radius: Int, values: [Double])] = [(0, [1])]
        for level in 0...maximumLevel {
            let previous = out[level]
            let step = 1 << level
            let radius = previous.radius + 2 * step
            var values = [Double](repeating: 0, count: 2 * radius + 1)
            for u in -radius...radius {
                var total = 0.0
                for m in -2...2 {
                    let source = u - step * m
                    if abs(source) <= previous.radius { total += taps[m + 2] * previous.values[source + previous.radius] }
                }
                values[u + radius] = total
            }
            out.append((radius, values))
        }
        return out
    }()

    /// Every level's kernels (0…maximumLevel).
    public static let kernels: [LevelKernel] = (0...maximumLevel).map { level in
        let step = 1 << level
        let next = gaussians[level + 1]
        let radius = 6 * step - 2
        let own = gaussians[level]
        var gaussian = [Double](repeating: 0, count: 2 * radius + 1)
        for u in -own.radius...own.radius { gaussian[u + radius] = own.values[u + own.radius] }
        var expand = [[Double]](repeating: [Double](repeating: 0, count: 2 * radius + 1), count: 2)
        for phase in 0..<2 {
            for u in -radius...radius {
                var total = 0.0
                for m in -2...2 where (m - phase) & 1 == 0 {
                    let source = u + step * m
                    if abs(source) <= next.radius { total += 2 * taps[m + 2] * next.values[source + next.radius] }
                }
                expand[phase][u + radius] = total
            }
        }
        let phaseRadius = (0..<2).map { phase in
            (0...radius).last { u in gaussian[radius + u] != 0 || gaussian[radius - u] != 0
                || expand[phase][radius + u] != 0 || expand[phase][radius - u] != 0 } ?? 0
        }
        return LevelKernel(level: level, radius: radius, gaussianRadius: own.radius, gaussian: gaussian, expand: expand,
                           phaseRadius: phaseRadius)
    }

    /// The half-sample mirror, repeated (index −1 → 0, n → n − 1, period 2n).
    @inline(__always)
    public static func mirror(_ index: Int, _ count: Int) -> Int {
        let period = 2 * count
        var m = index % period
        if m < 0 { m += period }
        return m < count ? m : period - 1 - m
    }

    @inline(__always) static func floorDiv(_ a: Int, _ b: Int) -> Int { a >= 0 ? a / b : -((-a + b - 1) / b) }
    @inline(__always) static func ceilDiv(_ a: Int, _ b: Int) -> Int { -floorDiv(-a, b) }

    /// The level-0 reach of a top level ℓmax: the collapse reach 2·(2^ℓ − 1) plus the window
    /// half-width 6·2^ℓ − 2, i.e. 8·2^ℓ − 4 (252 px for ℓ = 5).
    public static func reach(topLevel: Int) -> Int { 8 * (1 << topLevel) - 4 }

    /// The deepest level with a nonzero weight for either control at this render long edge.
    public static func topLevel(renderLongEdge: Int, constants: DetailBandPyramidConstants = .current) -> Int {
        let weights = constants.levelWeights(renderLongEdge: renderLongEdge)
        return weights.indices.last { weights[$0].texture > 0 || weights[$0].clarity > 0 } ?? 0
    }

    /// **R_dep**: the dependency radius of a frame with both controls on, rounded up to the
    /// 64-pixel alignment (ADR-095.3): 256 px up to a 6960 px long edge (ℓmax 5), 512 px above it
    /// (ℓmax 6, to 13,920 px), and so on. A band whose origin is a multiple of ``alignment`` and
    /// that reads R_dep rows beyond its own on each side (clipped to the frame) equals the whole
    /// frame (T-TILE).
    public static func dependencyRadius(renderLongEdge: Int, constants: DetailBandPyramidConstants = .current) -> Int {
        let reach = reach(topLevel: topLevel(renderLongEdge: renderLongEdge, constants: constants))
        return (reach + alignment - 1) / alignment * alignment
    }
}

// MARK: - The CPU reference

/// OP-DETAIL-BAND-2 (`detailBand` v2; ADR-095.1): the Float64 CPU reference and the uniforms of
/// the GPU kernels. Its independent check is the E-DB card-2 prototype (`proto/llf3.py`, vectors in
/// `Tests/Fixtures/detailband-v2/llf3-vectors.json`) and the verifier oracles `s14_detailband.py`
/// and `s14_oracle.swift`.
///
/// **Domain** (as v1). The stage input (after exposure), extended linear Rec.2020, in
/// `L = log2(max(Y, F)/0.18)`.
///
/// **Pyramid.** Burt–Adelson with w = [1, 4, 6, 4, 1]/16, level-ℓ samples at level-0 positions 2^ℓ·p
/// **anchored at the frame's top-left** (frame coordinates, top-down rows), L extended once at level
/// 0 by the half-sample mirror (``DetailBandPyramid/mirror(_:_:)``) at the borders of the working
/// image (the frame's for a whole frame). See ``DetailBandPyramid`` for the equivalent kernels.
///
/// **Equation (exact local-Laplacian form).** For every level ℓ with a nonzero weight and every
/// level-ℓ sample p, with g = G_ℓ[L](p):
/// `D_ℓ(p) = k_t·w_t(ℓ)·Lap_ℓ[c_t(L − g)](p) + k_c·w_c(ℓ)·bump(g; 0, 3)·Lap_ℓ[c_c(L − g)](p)`,
/// with the Tukey remaps `ψ_σ(d) = d·(1 − (d/σ)²)²` for |d| < σ (else 0) and the gate
/// `γ_τ(a) = S((a − τ)/τ)`: `c_t = ψ_{σt}·γ_{τt}(|d|)` for Texture > 0, `ψ_{σt}` for Texture < 0;
/// `c_c` likewise with τ_c (0: no gate). `ΔL` is the collapse `R_ℓmax = D_ℓmax`,
/// `R_ℓ = D_ℓ + EXPAND(R_{ℓ+1})`, `ΔL = R_0`. Flat fields are the identity and no edge inverts
/// (remap slope ≥ 0.36, ≥ 0.2 for negative settings).
///
/// **Output** (rule G, ADR-086.1, and A′, ADR-090.1, unchanged from v1):
/// ``DetailBandOperator/changed(_:_:_:delta:)``.
///
/// **Bands** (T-TILE): ``apply(rgb:width:height:placement:rows:)`` computes any rows of a window;
/// a band window holding the band's rows ± ``DetailBandPyramid/dependencyRadius(renderLongEdge:constants:)``
/// (clipped to the frame), with 64-aligned band origins, equals the whole frame bit for bit (every
/// value is a fixed sum, in a fixed order, of the same frame pixels).
///
/// **Evaluation.** ``Evaluation/exact`` is the definition and the default. ``Evaluation/coarseStart(levels:)``
/// is the ADR-095.4 shortcut behind a switch (`DevelopGraph.detailBandEvaluation`): level ℓ's
/// remap is evaluated on the Gaussian level s = max(0, ℓ − levels) instead of level 0
/// (`Lap_ℓ[c(L − g)] ≈ Lap_{ℓ−s}[c(G_s[L] − g)]` on the level-s grid). It may replace the exact
/// sum only within 0.005 EV on B1–B3 and B4 ΔE00 p99 ≤ 0.5 (`DetailBandV2ShortcutTests`).
///
/// No pixel match with Lightroom is claimed (ADR-046.1).
public struct DetailBandPyramidOperator: Sendable {
    public enum Evaluation: Sendable, Hashable, CustomStringConvertible {
        case exact
        /// Level ℓ evaluated on Gaussian level max(0, ℓ − levels); levels ≥ 1.
        case coarseStart(levels: Int)

        /// The level whose samples level ℓ's remap reads.
        public func sourceLevel(_ level: Int) -> Int {
            switch self {
            case .exact: 0
            case .coarseStart(let levels): max(0, level - max(1, levels))
            }
        }

        public var description: String {
            switch self {
            case .exact: "exact"
            case .coarseStart(let levels): "coarseStart(\(levels))"
            }
        }
    }

    public typealias Placement = DetailBandOperator.Placement

    public let values: DetailBandValues
    public let constants: DetailBandPyramidConstants
    public let renderLongEdge: Int
    public let evaluation: Evaluation
    /// k_t and k_c.
    public let textureGain: Double
    public let clarityGain: Double
    /// (w_t(ℓ), w_c(ℓ)) for ℓ = 0…maximumLevel.
    public let weights: [(texture: Double, clarity: Double)]
    /// The levels with a nonzero term for these values, ascending (empty: identity).
    public let levels: [Int]

    public init(_ values: DetailBandValues, renderLongEdge: Int, constants: DetailBandPyramidConstants = .current,
                evaluation: Evaluation = .exact) {
        self.values = values
        self.constants = constants
        self.renderLongEdge = renderLongEdge
        self.evaluation = evaluation
        textureGain = constants.textureGain * Double(values.texture) / 100
        clarityGain = constants.clarityGain * Double(values.clarity) / 100
        let weights = constants.levelWeights(renderLongEdge: renderLongEdge)
        self.weights = weights
        let texture = values.texture != 0, clarity = values.clarity != 0
        levels = weights.indices.filter { (texture && weights[$0].texture > 0) || (clarity && weights[$0].clarity > 0) }
    }

    /// ℓmax of these values (nil: identity).
    public var topLevel: Int? { levels.last }

    /// The level-0 reach of these values: 8·2^ℓmax − 4 (0 at identity). Never more than
    /// ``DetailBandPyramid/dependencyRadius(renderLongEdge:constants:)``.
    public var reach: Int { topLevel.map { DetailBandPyramid.reach(topLevel: $0) } ?? 0 }

    /// The texture remap: gated for positive Texture (C-25).
    var textureRemap: Remap { Remap(sigma: constants.textureSigma, gate: values.texture > 0 ? constants.textureGate : 0) }
    var clarityRemap: Remap { Remap(sigma: constants.claritySigma, gate: values.clarity > 0 ? constants.clarityGate : 0) }

    /// `c(d) = ψ_σ(d)·γ_τ(|d|)` (γ ≡ 1 when τ = 0).
    struct Remap: Sendable {
        let inverseSigma: Double
        let gate: Double
        let inverseGate: Double

        init(sigma: Double, gate: Double) {
            inverseSigma = 1 / sigma
            self.gate = gate
            inverseGate = gate > 0 ? 1 / gate : 0
        }

        @inline(__always)
        func callAsFunction(_ d: Double) -> Double {
            let x = d * inverseSigma
            guard abs(x) < 1 else { return 0 }
            let t = 1 - x * x
            let psi = d * t * t
            guard gate > 0 else { return psi }
            return psi * BasicToneCurve.smoothstep((abs(d) - gate) * inverseGate)
        }
    }

    /// The remap c(d) of one control (for tests and the oracle comparison).
    public func remap(_ field: DetailBandField, _ d: Double) -> Double {
        field == .texture ? textureRemap(d) : clarityRemap(d)
    }

    /// A rectangular grid of values at absolute indices (rows y0…, columns x0…).
    struct Grid {
        let y0: Int
        let x0: Int
        let height: Int
        let width: Int
        var values: [Double]

        init(y0: Int, x0: Int, height: Int, width: Int, values: [Double]? = nil) {
            self.y0 = y0
            self.x0 = x0
            self.height = height
            self.width = width
            self.values = values ?? [Double](repeating: 0, count: max(0, height * width))
        }

        @inline(__always) subscript(y: Int, x: Int) -> Double { values[(y - y0) * width + (x - x0)] }
    }

    /// The inclusive index range of a level's samples that the collapse needs for the level-0
    /// range [lo, hi].
    static func sampleRanges(lo: Int, hi: Int, top: Int) -> [(lo: Int, hi: Int)] {
        var ranges = [(lo: lo, hi: hi)]
        if top > 0 {
            for level in 0..<top {
                let previous = ranges[level]
                ranges.append((DetailBandPyramid.ceilDiv(previous.lo - 2, 2), DetailBandPyramid.floorDiv(previous.hi + 2, 2)))
            }
        }
        return ranges
    }

    /// G_s at the level-s indices `rows` × `columns` of the extended plane (separable K_s,
    /// columns first, then rows; ascending tap order).
    static func gaussian(_ extended: Grid, level: Int, rows: ClosedRange<Int>, columns: ClosedRange<Int>) -> Grid {
        let kernel = DetailBandPyramid.kernels[level]
        let step = 1 << level, radius = kernel.gaussianRadius
        let first = step * rows.lowerBound - radius, last = step * rows.upperBound + radius
        var horizontal = Grid(y0: first, x0: columns.lowerBound, height: last - first + 1, width: columns.count)
        for y in first...last {
            for x in columns {
                var total = 0.0
                for v in -radius...radius { total += kernel.k(v) * extended[y, step * x + v] }
                horizontal.values[(y - first) * horizontal.width + (x - columns.lowerBound)] = total
            }
        }
        var out = Grid(y0: rows.lowerBound, x0: columns.lowerBound, height: rows.count, width: columns.count)
        for y in rows {
            for x in columns {
                var total = 0.0
                for u in -radius...radius { total += kernel.k(u) * horizontal[step * y + u, x] }
                out.values[(y - rows.lowerBound) * out.width + (x - columns.lowerBound)] = total
            }
        }
        return out
    }

    /// EXPAND along columns (`alongX`) or rows of a coarse grid onto the fine index range.
    static func expand(_ coarse: Grid, alongX: Bool, fine: ClosedRange<Int>) -> Grid {
        var out = alongX ? Grid(y0: coarse.y0, x0: fine.lowerBound, height: coarse.height, width: fine.count)
            : Grid(y0: fine.lowerBound, x0: coarse.x0, height: fine.count, width: coarse.width)
        for q in fine {
            for m in -2...2 where (q - m) & 1 == 0 {
                let j = (q - m) / 2
                let weight = 2 * DetailBandPyramid.taps[m + 2]
                if alongX {
                    precondition(j >= coarse.x0 && j < coarse.x0 + coarse.width, "the coarse level lacks column \(j)")
                    for y in 0..<coarse.height { out.values[y * out.width + (q - fine.lowerBound)] += weight * coarse.values[y * coarse.width + (j - coarse.x0)] }
                } else {
                    precondition(j >= coarse.y0 && j < coarse.y0 + coarse.height, "the coarse level lacks row \(j)")
                    for x in 0..<coarse.width { out.values[(q - fine.lowerBound) * out.width + x] += weight * coarse.values[(j - coarse.y0) * coarse.width + x] }
                }
            }
        }
        return out
    }

    /// ΔL at the window rows `rows` (all columns) of a plane of L (row-major, `width × height`)
    /// whose top-left sits at `placement.originX, originY` in the frame. The window's own edges
    /// are mirrored (exact at the frame's borders; at a window edge inside the frame, exact only
    /// when the rows ± ``reach`` lie inside the window, as in a band with its R_dep halo).
    public func deltaL(logLuminance plane: [Double], width: Int, height: Int, placement: Placement, rows: Range<Int>) -> [Double] {
        precondition(plane.count == width * height && rows.lowerBound >= 0 && rows.upperBound <= height, "rows of the window")
        guard let top = topLevel, !rows.isEmpty else { return [Double](repeating: 0, count: rows.count * width) }
        let ox = placement.originX, oy = placement.originY
        let ys = Self.sampleRanges(lo: oy + rows.lowerBound, hi: oy + rows.upperBound - 1, top: top)
        let xs = Self.sampleRanges(lo: ox, hi: ox + width - 1, top: top)
        // The extended plane (frame coordinates) every level reads.
        var ey0 = ys[0].lo, ey1 = ys[0].hi, ex0 = xs[0].lo, ex1 = xs[0].hi
        for level in levels {
            let step = 1 << level, radius = DetailBandPyramid.kernels[level].radius
            ey0 = min(ey0, step * ys[level].lo - radius); ey1 = max(ey1, step * ys[level].hi + radius)
            ex0 = min(ex0, step * xs[level].lo - radius); ex1 = max(ex1, step * xs[level].hi + radius)
        }
        var extended = Grid(y0: ey0, x0: ex0, height: ey1 - ey0 + 1, width: ex1 - ex0 + 1)
        let columnIndex = (ex0...ex1).map { DetailBandPyramid.mirror($0 - ox, width) }
        for y in ey0...ey1 {
            let source = DetailBandPyramid.mirror(y - oy, height) * width
            let base = (y - ey0) * extended.width
            for (i, column) in columnIndex.enumerated() { extended.values[base + i] = plane[source + column] }
        }
        // D_ℓ per level (zero where a level between has no term).
        var details: [Int: Grid] = [:]
        for level in levels {
            details[level] = detail(level: level, extended: extended, rows: ys[level].lo...ys[level].hi, columns: xs[level].lo...xs[level].hi)
        }
        // Collapse.
        var residual = details[top] ?? Grid(y0: ys[top].lo, x0: xs[top].lo, height: ys[top].hi - ys[top].lo + 1, width: xs[top].hi - xs[top].lo + 1)
        if top > 0 {
            for level in stride(from: top - 1, through: 0, by: -1) {
                let alongX = Self.expand(residual, alongX: true, fine: xs[level].lo...xs[level].hi)
                var expanded = Self.expand(alongX, alongX: false, fine: ys[level].lo...ys[level].hi)
                if let own = details[level] {
                    for index in expanded.values.indices { expanded.values[index] = own.values[index] + expanded.values[index] }
                }
                residual = expanded
            }
        }
        return residual.values
    }

    /// D_ℓ at the level-ℓ samples `rows × columns` (rows in parallel; each sample one fixed-order sum).
    func detail(level: Int, extended: Grid, rows: ClosedRange<Int>, columns: ClosedRange<Int>) -> Grid {
        let source = evaluation.sourceLevel(level)
        let kernelLevel = level - source
        let kernel = DetailBandPyramid.kernels[kernelLevel]
        let step = 1 << kernelLevel
        let g = Self.gaussian(extended, level: level, rows: rows, columns: columns)
        // The plane the remap reads: L itself (exact) or G_s over the windows (coarse start).
        let plane: Grid
        if source == 0 {
            plane = extended
        } else {
            plane = Self.gaussian(extended, level: source, rows: (step * rows.lowerBound - kernel.radius)...(step * rows.upperBound + kernel.radius),
                                  columns: (step * columns.lowerBound - kernel.radius)...(step * columns.upperBound + kernel.radius))
        }
        let kt = textureGain * weights[level].texture, kc = clarityGain * weights[level].clarity
        let texture = textureRemap, clarity = clarityRemap
        let midtone = constants.midtoneWidth
        var out = Grid(y0: rows.lowerBound, x0: columns.lowerBound, height: rows.count, width: columns.count)
        let width = columns.count
        out.values.withUnsafeMutableBufferPointer { output in
            let base = BandOutputPointer(output.baseAddress!)
            DispatchQueue.concurrentPerform(iterations: rows.count) { row in
                let py = rows.lowerBound + row
                let phaseY = py & 1
                let radiusY = kernel.phaseRadius[phaseY]
                for column in 0..<width {
                    let px = columns.lowerBound + column
                    let phaseX = px & 1
                    let radiusX = kernel.phaseRadius[phaseX]
                    let mean = g[py, px]
                    var sumT = 0.0, sumC = 0.0
                    for u in -radiusY...radiusY {
                        let ku = kernel.k(u), eu = kernel.e(phaseY, u)
                        let y = step * py + u
                        var kT = 0.0, eT = 0.0, kC = 0.0, eC = 0.0
                        for v in -radiusX...radiusX {
                            let d = plane[y, step * px + v] - mean
                            let kv = kernel.k(v), ev = kernel.e(phaseX, v)
                            if kt != 0 {
                                let c = texture(d)
                                kT += kv * c; eT += ev * c
                            }
                            if kc != 0 {
                                let c = clarity(d)
                                kC += kv * c; eC += ev * c
                            }
                        }
                        sumT += ku * kT - eu * eT
                        sumC += ku * kC - eu * eC
                    }
                    var value = 0.0
                    if kt != 0 { value += kt * sumT }
                    if kc != 0 { value += kc * DetailBandOperator.bump(mean, width: midtone) * sumC }
                    base.pointer[row * width + column] = value
                }
            }
        }
        return out
    }

    /// One band's (or the whole image's) result.
    public struct Output: Sendable {
        public let width: Int
        public let rows: Range<Int>
        public let logLuminance: [Double]
        public let delta: [Double]
        public let outputLogLuminance: [Double]
        /// Linear Rec.2020 RGB, three values per pixel.
        public let rgb: [Double]
    }

    /// The operator on the window rows `rows` of an RGB window (three values per pixel, `width ×
    /// height`) whose top-left is at `placement`'s origin in the frame (default: the window is the
    /// frame and every row is computed).
    public func apply(rgb window: [Double], width: Int, height: Int, placement: Placement? = nil, rows: Range<Int>? = nil) -> Output {
        precondition(window.count == width * height * 3, "three values per pixel")
        let rows = rows ?? 0..<height
        let placement = placement ?? Placement(frameWidth: width, frameHeight: height)
        var plane = [Double](repeating: 0, count: width * height)
        for index in plane.indices {
            plane[index] = DetailBandOperator.logLuminance(window[index * 3], window[index * 3 + 1], window[index * 3 + 2])
        }
        let delta = deltaL(logLuminance: plane, width: width, height: height, placement: placement, rows: rows)
        let count = rows.count * width
        var logIn = [Double](repeating: 0, count: count), logOut = [Double](repeating: 0, count: count)
        var out = [Double](repeating: 0, count: count * 3)
        for index in 0..<count {
            let source = rows.lowerBound * width + index
            logIn[index] = plane[source]
            logOut[index] = plane[source] + delta[index]
            let changed = DetailBandOperator.changed(window[source * 3], window[source * 3 + 1], window[source * 3 + 2], delta: delta[index])
            out[index * 3] = changed.r
            out[index * 3 + 1] = changed.g
            out[index * 3 + 2] = changed.b
        }
        return Output(width: width, rows: rows, logLuminance: logIn, delta: delta, outputLogLuminance: logOut, rgb: out)
    }
}

/// Moves the output pointer into `concurrentPerform`'s closure: every iteration writes its own row
/// of samples, so no two iterations touch the same memory.
struct BandOutputPointer: @unchecked Sendable {
    let pointer: UnsafeMutablePointer<Double>
    init(_ pointer: UnsafeMutablePointer<Double>) { self.pointer = pointer }
}
