import CoreGraphics
import CoreImage
import Foundation
import PhotoDomain

// MARK: - Constants (E-DB)

/// **The constants of OP-DETAIL-BAND-1 v1, behind one type** (S10–S15 operator sheet 5.1; brief
/// row S14). Every number the operator reads comes from here; nothing outside this type may
/// assume one. They are the sheet's values, several marked *(tune)*: **E-DB steps 1–3 have not
/// run** (only step 0, crop selection, has: lab `q06-e-db-step0-2026-10-02`), so none is frozen.
/// Phase 2 (`Evidence/2026-10-02-S14/phase2-measurements.md`) sets ``current`` from E-DB's
/// selected arm, with its before/after evidence, and changes ``version``; no caller changes.
///
/// A change of any value changes ``version``, which is part of the clarity analysis key and of
/// the kernel uniforms, so a cached coefficient set of other constants is never reused.
public struct DetailBandConstants: Sendable, Hashable {
    /// 1: the operator sheet's values.
    public let version: Int
    /// Clarity's base radius as a fraction of the analysis image's long edge: r_c = round(0.006 · 1024) = 6 *(E-DB arm r_c)*.
    public let clarityRadiusFraction: Double
    /// ε_c in EV² for the clarity base B_c and the mid base B_mc *(E-DB arm ε_c)*.
    public let clarityEpsilon: Double
    /// Texture's radius as a fraction of the render frame's long edge: r_m = max(2, round(0.0012 · longEdge)) *(tune; E-DB arm r_m)*.
    public let midRadiusFraction: Double
    public let midRadiusMinimum: Int
    /// ε_m in EV² for the texture base B_m *(tune; E-DB arm ε_m)*.
    public let textureEpsilon: Double
    /// τ in EV, the noise gate of positive Texture *(tune; E-DB arm τ)*.
    public let noiseGate: Double
    /// k_c = clarityGain · clarity / 100 and k_t = textureGain · texture / 100.
    public let clarityGain: Double
    public let textureGain: Double
    /// The half-width in EV of Clarity's midtone weight bump(B_c; 0, w).
    public let midtoneWidth: Double

    public init(version: Int, clarityRadiusFraction: Double, clarityEpsilon: Double, midRadiusFraction: Double, midRadiusMinimum: Int,
                textureEpsilon: Double, noiseGate: Double, clarityGain: Double, textureGain: Double, midtoneWidth: Double) {
        self.version = version
        self.clarityRadiusFraction = clarityRadiusFraction
        self.clarityEpsilon = clarityEpsilon
        self.midRadiusFraction = midRadiusFraction
        self.midRadiusMinimum = midRadiusMinimum
        self.textureEpsilon = textureEpsilon
        self.noiseGate = noiseGate
        self.clarityGain = clarityGain
        self.textureGain = textureGain
        self.midtoneWidth = midtoneWidth
    }

    /// The operator sheet's values (section 5.1).
    public static let sheet = DetailBandConstants(
        version: 1, clarityRadiusFraction: 0.006, clarityEpsilon: 0.01, midRadiusFraction: 0.0012, midRadiusMinimum: 2,
        textureEpsilon: 0.02, noiseGate: 0.02, clarityGain: 0.6, textureGain: 0.8, midtoneWidth: 3
    )

    /// **The constants this build renders with.** Phase 2 sets them from E-DB here, and only here.
    public static let current = sheet

    /// False until E-DB's predeclared gates select an arm and the orchestrator freezes it.
    public static let isFrozen = false

    /// r_c for an analysis image of this long edge: `max(1, round(fraction · longEdge))` (6 at 1024).
    public func clarityRadius(analysisLongEdge: Int) -> Int {
        max(1, Int((clarityRadiusFraction * Double(analysisLongEdge)).rounded(.toNearestOrAwayFromZero)))
    }

    /// r_m for a render frame of this long edge: `max(2, round(fraction · longEdge))` (8 at 6960, 3 at 2560, 2 at 1024).
    public func midRadius(renderLongEdge: Int) -> Int {
        max(midRadiusMinimum, Int((midRadiusFraction * Double(renderLongEdge)).rounded(.toNearestOrAwayFromZero)))
    }
}

// MARK: - Clarity coefficients (analysis node v2)

/// Clarity's base-layer coefficients (ā_c, b̄_c) of one decode: the guided filter of the analysis
/// image's L0 with itself as the guide, radius r_c and ε_c (operator sheet 5.1 and 0.8; S89 2.0.2
/// conventions: box means normalized by the count of in-image pixels, Float64 accumulation,
/// Float32 storage). Exposure-equivariant: a render applies them as
/// `B_c = ā↑·(L_in − E) + b̄↑ + E`, so they never re-run for an exposure or tone change, only when
/// the decode changes. Deterministic, reconstructible, never authoritative.
public struct ClarityCoefficients: Sendable, Hashable {
    /// The analysis image's size (long edge 1024, or the source's own size when smaller).
    public let width: Int
    public let height: Int
    public let radius: Int
    public let epsilon: Double
    public let constantsVersion: Int
    /// ā_c and b̄_c, row-major from the top-left.
    public let a: [Float]
    public let b: [Float]

    public init(width: Int, height: Int, radius: Int, epsilon: Double, constantsVersion: Int, a: [Float], b: [Float]) {
        precondition(width > 0 && height > 0 && a.count == width * height && b.count == width * height, "one coefficient pair per pixel")
        self.width = width
        self.height = height
        self.radius = radius
        self.epsilon = epsilon
        self.constantsVersion = constantsVersion
        self.a = a
        self.b = b
    }

    /// The coefficients of an L0 plane (row-major, `width × height`).
    public static func make(logLuminance: [Float], width: Int, height: Int, constants: DetailBandConstants = .current) -> ClarityCoefficients {
        let radius = constants.clarityRadius(analysisLongEdge: max(width, height))
        let plane = logLuminance.map { Double($0) }
        let bases = DetailBandOperator.guidedCoefficients(plane, width: width, height: height, radius: radius,
                                                          epsilon: constants.clarityEpsilon)
        return ClarityCoefficients(width: width, height: height, radius: radius, epsilon: constants.clarityEpsilon,
                                   constantsVersion: constants.version, a: bases.a.map { Float($0) }, b: bases.b.map { Float($0) })
    }

    /// The coefficients of the analysis image of a decode.
    public static func make(_ analysis: ToneAnalysisImage, constants: DetailBandConstants = .current) -> ClarityCoefficients {
        make(logLuminance: analysis.logLuminance, width: analysis.width, height: analysis.height, constants: constants)
    }

    /// (ā↑, b̄↑) at the centre of render pixel (x, y) of a frame `frameWidth × frameHeight` (top-down
    /// rows): bilinear between analysis pixel centres ((i + 0.5)/W_a, (j + 0.5)/H_a) in normalized
    /// frame coordinates, clamped to the edge (S89 2.0.2).
    public func sample(frameX x: Int, frameY y: Int, frameWidth: Int, frameHeight: Int) -> (a: Double, b: Double) {
        let u = (Double(x) + 0.5) * Double(width) / Double(frameWidth) - 0.5
        let v = (Double(y) + 0.5) * Double(height) / Double(frameHeight) - 0.5
        let i = Int(u.rounded(.down)), j = Int(v.rounded(.down))
        let fx = u - Double(i), fy = v - Double(j)
        let i0 = min(max(i, 0), width - 1), i1 = min(max(i + 1, 0), width - 1)
        let j0 = min(max(j, 0), height - 1), j1 = min(max(j + 1, 0), height - 1)
        func value(_ plane: [Float]) -> Double {
            let top = Double(plane[j0 * width + i0]) * (1 - fx) + Double(plane[j0 * width + i1]) * fx
            let bottom = Double(plane[j1 * width + i0]) * (1 - fx) + Double(plane[j1 * width + i1]) * fx
            return top * (1 - fy) + bottom * fy
        }
        return (value(a), value(b))
    }
}

// MARK: - The CPU reference

/// OP-DETAIL-BAND-1 version 1 (`detailBand`; operator sheet 5.1 with C-16, C-23, C-24, C-25): the
/// Float64 CPU reference and the uniforms of the GPU kernel.
///
/// **Domain.** The stage input (after exposure; dehaze is unavailable, so nothing sits between),
/// extended linear Rec.2020, in log luminance `L = log2(max(Y, F)/0.18)` (EV, as the sheet's ε and
/// τ). The operator sheet's §0.2 also defines J = cbrt(Y) (C-21), but §5.1 specifies this
/// operator in L, with ε in EV² and τ in EV; the sheet is followed here.
///
/// **Bases** (guided filters on L, guide = input, box means over in-image pixels):
/// - `B_c` = Clarity's base from the analysis node (``ClarityCoefficients``), upsampled:
///   `ā_c↑·(L − E) + b̄_c↑ + E`;
/// - `B_mc` = GF(L, r_m, ε_c) and `B_m` = GF(L, r_m, ε_m) at render resolution, sharing their box
///   means of L and L², with `r_m = max(2, round(0.0012 · renderLongEdge))`.
///
/// **Bands and equation.** `M = B_mc − B_c`, `T = L − B_m`;
/// `L′ = L + k_c·bump(B_c; 0, 3)·M + k_t·γ·T`, `k_c = 0.6·clarity/100`, `k_t = 0.8·texture/100`,
/// `γ = S((|T| − τ)/τ)` for texture > 0, else 1; `bump(x; 0, w) = 1 − S(|x|/w)`.
///
/// **Ratio-preserving change** (§0.3), written with `ΔL = L′ − L` so an unchanged pixel is exact:
/// `RGB′ = RGB·2^ΔL` for every pixel (ADR-086 rule G: `L` is that of `max(Y, F)`, so a pixel at or
/// below the floor takes the gain of the floor). **Chroma-gain bound** (ADR-090.1,
/// ``PixelChromaBound``): a pixel whose chroma `m = max|RGB − Y|` exceeds `16·Y_c` keeps the
/// luminance `2^ΔL·Y` and takes the chroma gain `1 + β·(2^ΔL − 1)`, `β = 16·Y_c/m` (every in-gamut
/// pixel is in band and bit-identical). Alpha is unchanged; nothing is clamped.
///
/// **Halo.** A band reads `2·r_m + 1` rows beyond its own (C-16: two box passes); Clarity's base
/// adds none (coefficient upsampling). With the halo, a band equals the whole frame bit for bit
/// here (T-TILE): every box value is a fixed sum in a fixed order of the same in-image pixels.
///
/// No pixel match with Lightroom is claimed for any value (ADR-046.1).
public struct DetailBandOperator: Sendable {
    public let values: DetailBandValues
    public let constants: DetailBandConstants
    /// k_c and k_t.
    public let clarityGain: Double
    public let textureGain: Double
    /// r_m in render pixels.
    public let midRadius: Int
    /// E in EV (the exposure before this stage).
    public let exposure: Double

    public init(_ values: DetailBandValues, renderLongEdge: Int, exposure: ExposureValue = .zero,
                constants: DetailBandConstants = .current) {
        self.values = values
        self.constants = constants
        clarityGain = constants.clarityGain * Double(values.clarity) / 100
        textureGain = constants.textureGain * Double(values.texture) / 100
        midRadius = constants.midRadius(renderLongEdge: renderLongEdge)
        self.exposure = exposure.ev
    }

    /// The rows a band reads beyond its own on each side: `2·r_m + 1`.
    public var halo: Int { LocalFilters.guidedFilterHalo(radius: midRadius) }
    /// The noise gate applies to positive Texture only (C-25).
    public var gatesTexture: Bool { values.texture > 0 }

    /// Where a window's pixels sit in the whole render frame (for Clarity's coefficient upsampling).
    public struct Placement: Sendable, Hashable {
        public let frameWidth: Int
        public let frameHeight: Int
        public let originX: Int
        public let originY: Int

        public init(frameWidth: Int, frameHeight: Int, originX: Int = 0, originY: Int = 0) {
            self.frameWidth = frameWidth
            self.frameHeight = frameHeight
            self.originX = originX
            self.originY = originY
        }
    }

    /// One band's result and its fields (row-major from `rows.lowerBound`).
    public struct Output: Sendable {
        public let width: Int
        public let rows: Range<Int>
        public let logLuminance: [Double]
        public let outputLogLuminance: [Double]
        /// B_c, M, T and γ (zero where their term is off).
        public let clarityBase: [Double]
        public let mid: [Double]
        public let texture: [Double]
        public let gate: [Double]
        /// Linear Rec.2020 RGB, three values per pixel.
        public let rgb: [Double]
    }

    public static func logLuminance(_ r: Double, _ g: Double, _ b: Double) -> Double {
        BasicToneCurve.logLuminance(BasicToneCurve.luminance(r, g, b))
    }

    /// `bump(x; 0, w) = 1 − S(|x|/w)`.
    public static func bump(_ x: Double, width: Double) -> Double {
        1 - BasicToneCurve.smoothstep(abs(x) / width)
    }

    // MARK: Box means and guided filters (rows of a window)

    /// Horizontal box **sums** over the in-image columns `[x − r, x + r]` of every row of a
    /// row-major block of `rowCount` rows (`square`: of the squared values). Ascending order.
    static func horizontalSums(_ values: [Double], width: Int, rowCount: Int, radius: Int, square: Bool = false) -> [Double] {
        var out = [Double](repeating: 0, count: width * rowCount)
        for row in 0..<rowCount {
            let base = row * width
            for x in 0..<width {
                var total = 0.0
                for k in max(0, x - radius)...min(width - 1, x + radius) {
                    let value = values[base + k]
                    total += square ? value * value : value
                }
                out[base + x] = total
            }
        }
        return out
    }

    /// The box **means** at image rows `rows` from horizontal sums of the block of image rows
    /// `[firstRow, firstRow + rowCount)`: vertical sums over the in-image rows `[y − r, y + r]`,
    /// divided by the count of in-image pixels (the window must hold those rows: a missing halo row
    /// is a programming error, never a silent clamp).
    static func verticalMeans(_ sums: [Double], width: Int, imageHeight: Int, firstRow: Int, rowCount: Int, radius: Int,
                              rows: Range<Int>) -> [Double] {
        var out = [Double](repeating: 0, count: width * rows.count)
        for (index, y) in rows.enumerated() {
            let span = max(0, y - radius)...min(imageHeight - 1, y + radius)
            precondition(span.lowerBound >= firstRow && span.upperBound < firstRow + rowCount,
                         "rows \(span) are outside the block \(firstRow)..<\(firstRow + rowCount): the band lacks its halo rows")
            for x in 0..<width {
                var total = 0.0
                for row in span { total += sums[(row - firstRow) * width + x] }
                let columns = min(width - 1, x + radius) - max(0, x - radius) + 1
                out[index * width + x] = total / Double(columns * span.count)
            }
        }
        return out
    }

    /// The guided-filter coefficients (ā, b̄) of a whole plane with itself as the guide.
    static func guidedCoefficients(_ plane: [Double], width: Int, height: Int, radius: Int, epsilon: Double) -> (a: [Double], b: [Double]) {
        let mean = LocalFilters.boxMean(plane, width: width, height: height, radius: radius)
        let meanSquare = LocalFilters.boxMean(plane.map { $0 * $0 }, width: width, height: height, radius: radius)
        var a = [Double](repeating: 0, count: plane.count)
        var b = [Double](repeating: 0, count: plane.count)
        for index in 0..<plane.count {
            let variance = meanSquare[index] - mean[index] * mean[index]
            a[index] = variance / (variance + epsilon)
            b[index] = mean[index] * (1 - a[index])
        }
        return (LocalFilters.boxMean(a, width: width, height: height, radius: radius),
                LocalFilters.boxMean(b, width: width, height: height, radius: radius))
    }

    /// The guided-filter bases `B = ā·L + b̄` at image rows `rows`, one per regularizer, from a
    /// window of L that holds `rows` widened by `2r` (clamped to the image). The box means of L
    /// and L² are shared.
    static func guidedBases(_ window: LocalFilters.RowWindow, radius: Int, epsilons: [Double], rows: Range<Int>) -> [[Double]] {
        let width = window.width, height = window.imageHeight
        let inner = LocalFilters.RowWindow.rowsNeeded(for: rows, halo: radius, imageHeight: height)
        let sums = horizontalSums(window.values, width: width, rowCount: window.rowCount, radius: radius)
        let squareSums = horizontalSums(window.values, width: width, rowCount: window.rowCount, radius: radius, square: true)
        let mean = verticalMeans(sums, width: width, imageHeight: height, firstRow: window.firstRow, rowCount: window.rowCount,
                                 radius: radius, rows: inner)
        let meanSquare = verticalMeans(squareSums, width: width, imageHeight: height, firstRow: window.firstRow,
                                       rowCount: window.rowCount, radius: radius, rows: inner)
        return epsilons.map { epsilon in
            var a = [Double](repeating: 0, count: mean.count)
            var b = [Double](repeating: 0, count: mean.count)
            for index in 0..<mean.count {
                let variance = meanSquare[index] - mean[index] * mean[index]
                a[index] = variance / (variance + epsilon)
                b[index] = mean[index] * (1 - a[index])
            }
            let aSums = horizontalSums(a, width: width, rowCount: inner.count, radius: radius)
            let bSums = horizontalSums(b, width: width, rowCount: inner.count, radius: radius)
            let aMean = verticalMeans(aSums, width: width, imageHeight: height, firstRow: inner.lowerBound, rowCount: inner.count,
                                      radius: radius, rows: rows)
            let bMean = verticalMeans(bSums, width: width, imageHeight: height, firstRow: inner.lowerBound, rowCount: inner.count,
                                      radius: radius, rows: rows)
            var base = [Double](repeating: 0, count: rows.count * width)
            for (index, y) in rows.enumerated() {
                let source = window.offset(ofRow: y)
                for x in 0..<width {
                    base[index * width + x] = aMean[index * width + x] * window.values[source + x] + bMean[index * width + x]
                }
            }
            return base
        }
    }

    // MARK: Apply

    /// The operator on the image rows `rows` of a window of RGB rows (three values per pixel;
    /// image rows `[firstRow, firstRow + rowCount)`) that holds them and their ``halo``.
    /// `clarity` is required when Clarity is not 0; `placement` puts the window in its frame.
    public func apply(rgb window: [Double], width: Int, imageHeight: Int, firstRow: Int, rowCount: Int, rows: Range<Int>,
                      clarity: ClarityCoefficients?, placement: Placement) -> Output {
        precondition(window.count == width * rowCount * 3, "three values per pixel")
        precondition(values.clarity == 0 || clarity != nil, "Clarity needs the analysis node's coefficients")
        var plane = [Double](repeating: 0, count: width * rowCount)
        for index in 0..<(width * rowCount) {
            plane[index] = Self.logLuminance(window[index * 3], window[index * 3 + 1], window[index * 3 + 2])
        }
        let logWindow = LocalFilters.RowWindow(width: width, imageHeight: imageHeight, firstRow: firstRow, rowCount: rowCount, values: plane)
        var epsilons: [Double] = []
        if values.clarity != 0 { epsilons.append(constants.clarityEpsilon) }
        if values.texture != 0 { epsilons.append(constants.textureEpsilon) }
        let bases = Self.guidedBases(logWindow, radius: midRadius, epsilons: epsilons, rows: rows)
        let midBase = values.clarity != 0 ? bases[0] : nil
        let textureBase = values.texture != 0 ? bases[bases.count - 1] : nil
        let count = rows.count * width
        var logIn = [Double](repeating: 0, count: count)
        var logOut = [Double](repeating: 0, count: count)
        var clarityBase = [Double](repeating: 0, count: count)
        var mid = [Double](repeating: 0, count: count)
        var textureBand = [Double](repeating: 0, count: count)
        var gate = [Double](repeating: 1, count: count)
        var out = [Double](repeating: 0, count: count * 3)
        let tau = constants.noiseGate
        for (index, y) in rows.enumerated() {
            let source = logWindow.offset(ofRow: y)
            for x in 0..<width {
                let pixel = index * width + x
                let l = logWindow.values[source + x]
                var delta = 0.0
                if let midBase {
                    // B1-A review item 14: Clarity is never skipped silently for want of its coefficients
                    // (the precondition above already refuses it; this keeps the branch from hiding it).
                    guard let clarity else { preconditionFailure("Clarity needs the analysis node's coefficients") }
                    let coefficient = clarity.sample(frameX: placement.originX + x, frameY: placement.originY + y,
                                                     frameWidth: placement.frameWidth, frameHeight: placement.frameHeight)
                    let base = coefficient.a * (l - exposure) + coefficient.b + exposure
                    let band = midBase[pixel] - base
                    clarityBase[pixel] = base
                    mid[pixel] = band
                    delta += clarityGain * Self.bump(base, width: constants.midtoneWidth) * band
                }
                if let textureBase {
                    let band = l - textureBase[pixel]
                    let gamma = gatesTexture ? BasicToneCurve.smoothstep((abs(band) - tau) / tau) : 1
                    textureBand[pixel] = band
                    gate[pixel] = gamma
                    delta += textureGain * gamma * band
                }
                logIn[pixel] = l
                logOut[pixel] = l + delta
                let changed = Self.changed(window[(y - firstRow) * width * 3 + x * 3], window[(y - firstRow) * width * 3 + x * 3 + 1],
                                           window[(y - firstRow) * width * 3 + x * 3 + 2], delta: delta)
                out[pixel * 3] = changed.r
                out[pixel * 3 + 1] = changed.g
                out[pixel * 3 + 2] = changed.b
            }
        }
        return Output(width: width, rows: rows, logLuminance: logIn, outputLogLuminance: logOut, clarityBase: clarityBase, mid: mid,
                      texture: textureBand, gate: gate, rgb: out)
    }

    /// The operator on a whole image (the frame itself unless `placement` says otherwise).
    public func apply(rgb: [Double], width: Int, height: Int, clarity: ClarityCoefficients?, placement: Placement? = nil) -> Output {
        apply(rgb: rgb, width: width, imageHeight: height, firstRow: 0, rowCount: height, rows: 0..<height, clarity: clarity,
              placement: placement ?? Placement(frameWidth: width, frameHeight: height))
    }

    /// One pixel: the ratio-preserving change for `ΔL` (§0.3 with ADR-086 rule G). The luminance
    /// map is `Λ(Y_c) = Y_c·2^ΔL` with `Y_c = max(Y, F)` (`ΔL` is computed from `L` of `Y_c`), so
    /// `RGB′ = RGB·max(Λ, 0)/Y_c + min(Λ, 0) = RGB·2^ΔL` for every pixel: above the floor the
    /// ratio rule unchanged, at or below it the gain of the floor (no additive shift). That is the
    /// in-band result; a pixel whose chroma `m = max|RGB − Y|` exceeds `16·Y_c` (ADR-090.1,
    /// ``PixelChromaBound``) keeps the luminance `2^ΔL·Y` and takes the chroma gain
    /// `1 + β·(2^ΔL − 1)`, `β = 16·Y_c/m`. That branch is taken first, so the in-band line is
    /// exactly the code before ADR-090.
    public static func changed(_ r: Double, _ g: Double, _ b: Double, delta: Double) -> (r: Double, g: Double, b: Double) {
        let ratio = exp2(delta)
        let y = BasicToneCurve.luminance(r, g, b)
        if let beta = PixelChromaBound.blend(r, g, b, luminance: y) {
            return PixelChromaBound.bounded(r, g, b, luminance: y, newLuminance: ratio * y, gain: ratio, blend: beta)
        }
        return (r * ratio, g * ratio, b * ratio)
    }

    // MARK: GPU uniforms

    /// The uniforms of `trDetailBandApply` (float32):
    /// `p0 = (k_c, k_t, τ, E)`, `p1 = (F, gate, w, 0)` (`gate` 1 for positive Texture),
    /// `map = (s_x, o_x, s_y, o_y)`: the analysis coordinate of a working pixel centre `c` (Core
    /// Image coordinates) is `(c.x·s_x + o_x, c.y·s_y + o_y)`; `size = (W_a, H_a, 0, 0)`.
    public func kernelParameters(extent: CGRect, placement: Placement, clarity: ClarityCoefficients?)
        -> (p0: [Float], p1: [Float], map: [Float], size: [Float]) {
        var map: [Float] = [0, 0, 0, 0]
        var size: [Float] = [1, 1, 0, 0]
        if let clarity {
            let sx = Double(clarity.width) / Double(placement.frameWidth)
            let sy = Double(clarity.height) / Double(placement.frameHeight)
            // Core Image rows run bottom-up: the working image's bottom edge sits
            // frameHeight − originY − height above the frame's bottom edge.
            let bottom = Double(placement.frameHeight - placement.originY) - Double(extent.height)
            map = [Float(sx), Float((Double(placement.originX) - Double(extent.minX)) * sx),
                   Float(sy), Float((bottom - Double(extent.minY)) * sy)]
            size = [Float(clarity.width), Float(clarity.height), 0, 0]
        }
        return (
            [Float(clarityGain), Float(textureGain), Float(constants.noiseGate), Float(exposure)],
            [Float(BasicToneCurve.floor), gatesTexture ? 1 : 0, Float(constants.midtoneWidth), 0],
            map, size
        )
    }
}

// MARK: - GPU executor

/// The Core Image kernels of `Shaders/TRDetailBandKernels.ci.metal` (S14), loaded with the rest
/// of the kernel library. `@unchecked Sendable`: kernel objects are immutable after loading.
struct DetailBandKernels: @unchecked Sendable {
    /// L = log2(max(Y, F)/0.18) of a working image as a packed plane.
    let logLuminance: CIColorKernel
    /// The horizontal box mean of a packed plane (or of its square) over in-image columns.
    let boxRows: CIKernel
    /// The horizontal box mean of a guided-filter coefficient (a or b) computed from μ and E[L²].
    let coefficientRows: CIKernel
    /// The vertical box mean of a packed plane over in-image rows.
    let boxColumns: CIKernel
    /// OP-DETAIL-BAND-1: the output.
    let apply: CIKernel

    init(metalLibraryData data: Data) throws {
        logLuminance = try CIColorKernel(functionName: "trBandLog", fromMetalLibraryData: data)
        boxRows = try CIKernel(functionName: "trBandBoxRows", fromMetalLibraryData: data)
        coefficientRows = try CIKernel(functionName: "trBandCoefficientRows", fromMetalLibraryData: data)
        boxColumns = try CIKernel(functionName: "trBandBoxColumns", fromMetalLibraryData: data)
        apply = try CIKernel(functionName: "trDetailBandApply", fromMetalLibraryData: data, outputPixelFormat: PhotoImagingKernels.rgbHandoffFormat)
    }
}

extension DevelopGraph {
    static let detailBandKernelsUnavailable = "the Clarity and Texture kernels are unavailable"
    /// The largest r_m the box kernels take (r_m is 8 at 6960 px; 64 covers a 53,000 px edge).
    static let maximumBandRadius = 64

    /// A packed coefficient image (hi, lo, 0, 1) of an analysis-resolution plane, float32, no
    /// color management: hi is the value rounded to half precision, lo the remainder.
    static func packedCoefficientImage(_ values: [Float], width: Int, height: Int) -> CIImage {
        var data = [Float](repeating: 0, count: width * height * 4)
        for index in 0..<values.count {
            let value = values[index]
            let high = Float(Float16(value))
            data[index * 4] = high
            data[index * 4 + 1] = value - high
            data[index * 4 + 3] = 1
        }
        let bytes = data.withUnsafeBytes { Data($0) }
        return CIImage(bitmapData: bytes, bytesPerRow: width * 16, size: CGSize(width: width, height: height), format: .RGBAf,
                       colorSpace: nil)
    }

    /// The placement of a local-filter frame (for the CPU reference and the kernel uniforms).
    static func detailBandPlacement(_ frame: LocalFilterFrame) -> DetailBandOperator.Placement {
        DetailBandOperator.Placement(frameWidth: frame.frameWidth, frameHeight: frame.frameHeight, originX: frame.originX,
                                     originY: frame.originY)
    }

    /// OP-DETAIL-BAND-1 v1 on the stage input. The box passes and the coefficient passes are
    /// separable kernels whose regions of interest widen the output by r_m in their direction, so
    /// Core Image supplies each tile's or band's halo (2·r_m in all) by itself; the image border
    /// is never mirrored (box means count in-image pixels). A missing kernel library, frame or
    /// clarity coefficient set is an error, never a skipped operation.
    static func applyDetailBand(
        _ values: DetailBandValues, exposure: ExposureValue, to image: CIImage, local: LocalFilterContext?,
        kernels: PhotoImagingKernels?, constants: DetailBandConstants = .current
    ) throws(PhotoError) -> CIImage {
        guard let band = kernels?.detailBand else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: detailBandKernelsUnavailable)
        }
        guard let local else {
            throw PhotoError(.invalidInput, safeDiagnostic: "Clarity and Texture need the frame of their working image (its render scale)")
        }
        guard !image.extent.isInfinite, !image.extent.isEmpty else {
            throw PhotoError(.invalidInput, safeDiagnostic: "Clarity and Texture need a working image with a finite extent")
        }
        let clarity: ClarityCoefficients?
        if values.clarity != 0 {
            guard let known = local.clarity, known.constantsVersion == constants.version else {
                throw PhotoError(.invalidInput, safeDiagnostic: "Clarity needs the analysis node's clarity coefficients of these constants")
            }
            clarity = known
        } else {
            clarity = nil
        }
        let operation = DetailBandOperator(values, renderLongEdge: local.frame.renderLongEdge, exposure: exposure, constants: constants)
        let radius = operation.midRadius
        guard radius <= maximumBandRadius else {
            throw PhotoError(.invalidInput, safeDiagnostic: "a Texture radius of \(radius) px is wider than the box kernel")
        }
        let extent = image.extent
        let bounds = boundsVector(extent)
        let reach = CGFloat(radius)
        let failed = PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the Clarity and Texture kernel could not be applied")
        guard let logPlane = band.logLuminance.apply(extent: extent, arguments: [image, NSNumber(value: Float(BasicToneCurve.floor))]) else {
            throw failed
        }
        func rows(_ input: CIImage, square: Bool) -> CIImage? {
            band.boxRows.apply(extent: extent, roiCallback: { _, rect in rect.insetBy(dx: -reach, dy: 0) },
                               arguments: [input.samplingNearest(), bounds, NSNumber(value: radius), NSNumber(value: square ? 1 : 0)])
        }
        func columns(_ input: CIImage?) -> CIImage? {
            guard let input else { return nil }
            return band.boxColumns.apply(extent: extent, roiCallback: { _, rect in rect.insetBy(dx: 0, dy: -reach) },
                                         arguments: [input.samplingNearest(), bounds, NSNumber(value: radius)])
        }
        guard let mean = columns(rows(logPlane, square: false)), let meanSquare = columns(rows(logPlane, square: true)) else { throw failed }
        func coefficient(_ epsilon: Double, b: Bool) -> CIImage? {
            columns(band.coefficientRows.apply(
                extent: extent, roiCallback: { _, rect in rect.insetBy(dx: -reach, dy: 0) },
                arguments: [mean.samplingNearest(), meanSquare.samplingNearest(), bounds, NSNumber(value: radius),
                            CIVector(x: CGFloat(epsilon), y: b ? 1 : 0, z: 0, w: 0)]
            ))
        }
        // An unused sampler gets a 1×1 placeholder that the kernel never reads.
        let placeholder = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1)).cropped(to: CGRect(x: 0, y: 0, width: 1, height: 1))
        var midA = placeholder, midB = placeholder, textureA = placeholder, textureB = placeholder
        var clarityA = placeholder, clarityB = placeholder
        if let clarity {
            guard let a = coefficient(constants.clarityEpsilon, b: false), let b = coefficient(constants.clarityEpsilon, b: true) else {
                throw failed
            }
            midA = a
            midB = b
            clarityA = packedCoefficientImage(clarity.a, width: clarity.width, height: clarity.height)
            clarityB = packedCoefficientImage(clarity.b, width: clarity.width, height: clarity.height)
        }
        if values.texture != 0 {
            guard let a = coefficient(constants.textureEpsilon, b: false), let b = coefficient(constants.textureEpsilon, b: true) else {
                throw failed
            }
            textureA = a
            textureB = b
        }
        let parameters = operation.kernelParameters(extent: extent, placement: detailBandPlacement(local.frame), clarity: clarity)
        func vector(_ values: [Float]) -> CIVector {
            CIVector(x: CGFloat(values[0]), y: CGFloat(values[1]), z: CGFloat(values[2]), w: CGFloat(values[3]))
        }
        let clarityExtent = clarityA.extent
        let unusedExtent = placeholder.extent
        let hasClarity = clarity != nil, hasTexture = values.texture != 0
        let output = band.apply.apply(
            extent: extent,
            roiCallback: { index, rect in
                switch index {
                case 0: rect
                case 1, 2: hasClarity ? clarityExtent : unusedExtent
                case 3, 4: hasClarity ? rect : unusedExtent
                default: hasTexture ? rect : unusedExtent
                }
            },
            arguments: [
                image.samplingNearest(), clarityA.samplingNearest(), clarityB.samplingNearest(), midA.samplingNearest(),
                midB.samplingNearest(), textureA.samplingNearest(), textureB.samplingNearest(),
                vector(parameters.p0), vector(parameters.p1), vector(parameters.map), vector(parameters.size),
            ]
        )
        guard let output else { throw failed }
        return output
    }
}
