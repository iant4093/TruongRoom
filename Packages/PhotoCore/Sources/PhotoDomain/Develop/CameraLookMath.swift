import Foundation

// OP-LOOK-1 v1 as Float64 functions (S18 operator sheet sections 0 and 1). They are here, beside
// the values, because three layers need exactly the same definition: PhotoImaging measures its
// kernel against them and evaluates the analysis node v3 with them, the look store builds its
// textures from the same tables, and the independent Python reader is compared with them fixture
// by fixture. Nothing here claims colour accuracy or equality with any other raw converter.

/// The numbers of one camera look as the evaluator needs them (the look file's `matrix`,
/// `toneCurve` and `residual`; operator sheet section 2).
///
/// **Precision (operator sheet section 1, "Precision contract").** The two tables are stored as
/// Float32 (they are bound as Float32 textures). The matrix is kept in Float64 for the CPU
/// reference, so that rows summing to 1 keep neutrals neutral far below one Float32 ulp.
public struct CameraLookTables: Sendable, Hashable {
    public enum ToneMode: String, Sendable, Hashable, CaseIterable {
        /// The same tone table on each encoded channel.
        case perChannel
        /// The tone table on luminance, applied with the ratio-preserving rule (rule G; ADR-086).
        case luminance
    }

    /// The tone table's sample count on [0, 1].
    public static let toneSamples = 1025
    /// The residual table sizes OP-LOOK-1 v1 implements.
    public static let residualSizes: Set<Int> = [9, 17, 33]

    /// Row-major 3×3 on linear Rec.2020 RGB.
    public let matrix: [Double]
    public let toneMode: ToneMode
    /// `toneSamples` values; first 0, last 1.
    public let tone: [Float]
    /// N of the N³ residual table.
    public let residualSize: Int
    /// Node index `(r·N + g)·N + b`, three values (ΔR, ΔG, ΔB) per node, in encoded units.
    public let residual: [Float]

    /// Shape checks only (counts and finiteness). The look file's numeric rules (row sums,
    /// monotonicity, the fold check) are the bounded reader's, in PhotoParsers; a table that did
    /// not come through it is refused there, never here.
    public init(matrix: [Double], toneMode: ToneMode, tone: [Float], residualSize: Int, residual: [Float]) throws(PhotoError) {
        guard matrix.count == 9, matrix.allSatisfy(\.isFinite) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "a camera look matrix has 9 finite numbers")
        }
        guard tone.count == Self.toneSamples, tone.allSatisfy(\.isFinite) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "a camera look tone table has 1025 finite samples")
        }
        guard Self.residualSizes.contains(residualSize) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "a camera look residual table is 9, 17 or 33 nodes per axis")
        }
        guard residual.count == residualSize * residualSize * residualSize * 3, residual.allSatisfy(\.isFinite) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "a camera look residual table has the wrong number of values")
        }
        self.matrix = matrix
        self.toneMode = toneMode
        self.tone = tone
        self.residualSize = residualSize
        self.residual = residual
    }
}

/// **The CPU reference of OP-LOOK-1 v1** (pointwise; halo 0; tile-exact): matrix → tone table →
/// residual table with tetrahedral interpolation, in the pinned TR-C domain on Rec.2020 primaries.
///
///     w  = M·v                                          (linear Rec.2020)
///     t  = T̃(E(w))            per channel               (toneMode perChannel)
///          E(w′), w′ = ratio-preserving Λ = D∘T̃∘E on Y  (toneMode luminance)
///     u  = t + R̃(clamp(t, 0, 1))                        (tetrahedral)
///     v′ = D(u)                                         (no clamp; alpha untouched)
///
/// Every step is defined on the whole real line (operator sheet section 0): outside [0, 1] the
/// tone table continues with slope 1 and the residual of the clamped point is added, so the map
/// is continuous. A non-finite input channel is passed through unchanged for that pixel (the
/// reference never traps on a surface value).
public enum CameraLookEvaluator {
    /// F = 2⁻²⁰, the luminance floor of the ratio-preserving rule (S10–S15 operator sheet 0.2).
    public static let luminanceFloor = 0x1p-20

    /// T̃: the tone table with its extension. For e ∈ [0, 1] piecewise linear between the samples;
    /// outside, `T̃(clamp(e)) + (e − clamp(e))`.
    public static func tone(_ encoded: Double, table: [Float]) -> Double {
        guard encoded.isFinite else { return encoded }
        let clamped = min(max(encoded, 0), 1)
        let position = clamped * Double(table.count - 1)
        let index = min(Int(position.rounded(.down)), table.count - 2)
        let fraction = position - Double(index)
        return Double(table[index]) * (1 - fraction) + Double(table[index + 1]) * fraction + (encoded - clamped)
    }

    /// R̃: tetrahedral interpolation of the N³ node table at a point of the unit cube (clamped
    /// here). The six tetrahedra are chosen by the sort order of the fractional coordinates, ties
    /// resolved r ≥ g ≥ b first, so the neutral diagonal reads only its two diagonal nodes.
    public static func residual(_ point: (Double, Double, Double), tables: CameraLookTables) -> (Double, Double, Double) {
        let n = tables.residualSize
        func split(_ value: Double) -> (index: Int, fraction: Double) {
            let scaled = min(max(value, 0), 1) * Double(n - 1)
            let index = min(Int(scaled.rounded(.down)), n - 2)
            return (index, scaled - Double(index))
        }
        let (i, r) = split(point.0)
        let (j, g) = split(point.1)
        let (k, b) = split(point.2)
        let values = tables.residual
        func node(_ dr: Int, _ dg: Int, _ db: Int) -> (Double, Double, Double) {
            let base = (((i + dr) * n + (j + dg)) * n + (k + db)) * 3
            return (Double(values[base]), Double(values[base + 1]), Double(values[base + 2]))
        }
        let c000 = node(0, 0, 0), c111 = node(1, 1, 1)
        // c000 + x·(a − c000) + y·(b − a) + z·(c111 − b), where a and b are the two middle corners
        // of the tetrahedron and (x, y, z) the fractions in descending order.
        func blend(_ x: Double, _ a: (Double, Double, Double), _ y: Double, _ b: (Double, Double, Double), _ z: Double)
            -> (Double, Double, Double) {
            (c000.0 + x * (a.0 - c000.0) + y * (b.0 - a.0) + z * (c111.0 - b.0),
             c000.1 + x * (a.1 - c000.1) + y * (b.1 - a.1) + z * (c111.1 - b.1),
             c000.2 + x * (a.2 - c000.2) + y * (b.2 - a.2) + z * (c111.2 - b.2))
        }
        if r >= g {
            if g >= b { return blend(r, node(1, 0, 0), g, node(1, 1, 0), b) }       // r ≥ g ≥ b
            if r >= b { return blend(r, node(1, 0, 0), b, node(1, 0, 1), g) }       // r ≥ b > g
            return blend(b, node(0, 0, 1), r, node(1, 0, 1), g)                     // b > r ≥ g
        }
        if b >= g { return blend(b, node(0, 0, 1), g, node(0, 1, 1), r) }           // b ≥ g > r
        if b >= r { return blend(g, node(0, 1, 0), b, node(0, 1, 1), r) }           // g > b ≥ r
        return blend(g, node(0, 1, 0), r, node(1, 1, 0), b)                         // g > r > b
    }

    /// The luminance mode at or below the floor (Y ≤ F): **rule G** (ADR-086; the binding
    /// correction of the operator sheet). For every Y the luminance mode is
    ///
    ///     Y_c = max(Y, F);  t = Λ(Y_c);  RGB′ = RGB · max(t, 0) / Y_c + min(t, 0)
    ///
    /// and this function is its Y ≤ F case (Y_c = F): the gain used just above the floor goes on
    /// below it, instead of the former shift. Above the floor nothing changed (the caller's branch
    /// is the same expression with Y_c = Y, bit for bit). The rule is continuous at Y = F for
    /// every pixel, keeps neutrals neutral, maps black to exactly 0 (Λ(F) > 0 for every valid tone
    /// table) and keeps the sign of a negative luminance.
    ///
    /// **This is the one place the floor rule lives in the reference**; the kernel has the same
    /// single function, `trLookFloorBranch`, and the Python oracle `luminance_floor_branch`.
    public static func luminanceFloorBranch(_ w: (Double, Double, Double), lambda: (Double) -> Double) -> (Double, Double, Double) {
        let target = lambda(luminanceFloor)
        let gain = max(target, 0) / luminanceFloor
        let lift = min(target, 0)
        return (w.0 * gain + lift, w.1 * gain + lift, w.2 * gain + lift)
    }

    /// Steps 1–3: the encoded output `u` of one linear Rec.2020 pixel (the value the GPU tolerance
    /// is stated in: ≤ 2×10⁻⁴ per channel plus one half-precision ulp on the stored channel).
    public static func encoded(_ pixel: (Double, Double, Double), tables: CameraLookTables) -> (Double, Double, Double) {
        let m = tables.matrix
        let w = (m[0] * pixel.0 + m[1] * pixel.1 + m[2] * pixel.2,
                 m[3] * pixel.0 + m[4] * pixel.1 + m[5] * pixel.2,
                 m[6] * pixel.0 + m[7] * pixel.1 + m[8] * pixel.2)
        guard w.0.isFinite, w.1.isFinite, w.2.isFinite else {
            return (TransferTRC.encode(pixel.0), TransferTRC.encode(pixel.1), TransferTRC.encode(pixel.2))
        }
        let t: (Double, Double, Double)
        switch tables.toneMode {
        case .perChannel:
            t = (tone(TransferTRC.encode(w.0), table: tables.tone), tone(TransferTRC.encode(w.1), table: tables.tone),
                 tone(TransferTRC.encode(w.2), table: tables.tone))
        case .luminance:
            let weights = TransferTRC.luminanceWeights
            let y = weights.red * w.0 + weights.green * w.1 + weights.blue * w.2
            func lambda(_ value: Double) -> Double { TransferTRC.decode(tone(TransferTRC.encode(value), table: tables.tone)) }
            let mapped: (Double, Double, Double)
            if y > luminanceFloor {
                let target = lambda(y)
                let gain = max(target, 0) / y
                let lift = min(target, 0)
                mapped = (w.0 * gain + lift, w.1 * gain + lift, w.2 * gain + lift)
            } else {
                mapped = luminanceFloorBranch(w, lambda: lambda)
            }
            t = (TransferTRC.encode(mapped.0), TransferTRC.encode(mapped.1), TransferTRC.encode(mapped.2))
        }
        let delta = residual(t, tables: tables)
        return (t.0 + delta.0, t.1 + delta.1, t.2 + delta.2)
    }

    /// OP-LOOK-1 v1 on one linear Rec.2020 pixel (alpha is the caller's and is never touched).
    public static func apply(_ pixel: (Double, Double, Double), tables: CameraLookTables) -> (Double, Double, Double) {
        guard pixel.0.isFinite, pixel.1.isFinite, pixel.2.isFinite else { return pixel }
        let u = encoded(pixel, tables: tables)
        return (TransferTRC.decode(u.0), TransferTRC.decode(u.1), TransferTRC.decode(u.2))
    }

    /// OP-LOOK-1 v1 on interleaved Float32 RGB samples (three per pixel; the analysis image):
    /// evaluated in Float64 per pixel and stored as Float32. The result depends on each pixel
    /// alone, so any split into tiles gives the same bytes (T-LK-TILE).
    public static func apply(rgb: [Float], tables: CameraLookTables) -> [Float] {
        precondition(rgb.count % 3 == 0, "interleaved RGB has three values per pixel")
        var output = [Float](repeating: 0, count: rgb.count)
        var index = 0
        while index < rgb.count {
            let mapped = apply((Double(rgb[index]), Double(rgb[index + 1]), Double(rgb[index + 2])), tables: tables)
            output[index] = Float(mapped.0)
            output[index + 1] = Float(mapped.1)
            output[index + 2] = Float(mapped.2)
            index += 3
        }
        return output
    }
}
