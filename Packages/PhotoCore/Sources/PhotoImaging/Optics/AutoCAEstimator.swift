import Foundation
import PhotoDomain

// ADR-131 item 3: OP-CA-AUTO-1 v2 — the current estimator of automatic lateral chromatic aberration.
// It is the E-CA-3 lab's recommended candidate "Cv(Av+G1)" (the private feasibility lab// e-ca3-2026-11-07/RUN-REPORT.md §5; `tools/calib.py` and `tools/candidates.py`), ported step for step:
//
// 1. **Layout.** A 12 × 8 grid over the oriented full-resolution source S: tile centres at
//    ((b + ½) W / 12, (a + ½) H / 8), without the tiles whose centre lies nearer than ρ 0.3 to the image
//    centre M; each a 192² core plus an 8 px margin, clamped inside the frame (≈ 80 tiles).
// 2. **Content gate.** A tile is usable only when its structure ratio s2 ≥ 0.25: s2 is the 90th percentile of
//    |∇G| after a Gaussian blur (σ 2 px, radius 8, reflected edges) divided by the 90th percentile of |∇G|
//    unblurred, both over the core (central differences, linear-interpolated quantiles). Demosaiced pixel
//    noise (featureless sky) reads about 0.10–0.12; real edges read 0.3 and more.
// 3. **Per tile and channel c ∈ {R, B}:** the core pixels whose |∇G̃| is in the tile's top 10 % (any
//    direction), G̃ and C̃ tile-normalized (zero mean, unit variance over the core); a 2-D Gauss-Newton shift
//    v = (dx, dy) minimizing Σ w (C̃(x + v) − G̃(x))², w = |∇G̃| (20 iterations, each component within
//    ±4 source px, converged when the step is below 1e-4 px). Confident when it converged, ≥ 40 pixels,
//    the smaller eigenvalue of the normal matrix over Σ w ≥ 0.02, the aligned residual ≤ 0.9 and no
//    component pinned at ±4. The tile's position is the w-weighted mean of its selected pixel centres.
// 4. **Model per channel:** D_c(x) = (x − M)(c1 + c3 ρ²) + t, ρ = |x − M| / h, h = hypot(W, H) / 2, fitted to
//    both components of the gated confident tiles by weighted least squares with Huber IRLS (weights start
//    at 1; 3 iterations; k = 1.345 · MAD of the 2n residuals, no 1.4826 factor). Accepted with ≥ 16 gated
//    confident tiles, residual RMS ≤ 0.3 px, |c1|, |c3| ≤ 0.002 and |t| ≤ 1 px. **Each channel is accepted on
//    its own**; an accepted channel whose largest shift (max over ρ ∈ [0, 1] of |h ρ (c1 + c3 ρ²)|, plus |t|)
//    is below 0.05 px renders nothing.
// 5. **Quadrant guard on content tiles only.** The tiles of the corrected channels are pooled per image
//    quadrant (by their position); a quadrant with ≥ 3 is judged. The correction is scaled by the largest
//    s ∈ {1, 0.95, …, 0.05} for which no judged quadrant has median |v − s D(x)| > median |v| + 0.05 px; if none,
//    nothing is applied (`rejected:residual`).
//
// Pure CPU work, Float64 accumulation, a fixed order of operations: the same tiles give the same numbers,
// bit for bit, on every run. Every constant is *(tune)* behind ``AutoCAConstants``; changing one bumps
// ``AutoCAConstants/version`` and so every v2 cache key. The fit-scale arm (Develop's labelled stand-in)
// runs the same steps on the ≤ 2048 px analysis image; the lab did not validate it at that scale.

/// The constants of OP-CA-AUTO-1 v2 (*tune*: E-CA-3's values). One value type, so a test or a lab
/// harness can vary them without touching the algorithm.
public struct AutoCAConstants: Sendable, Hashable {
    /// Bumped whenever a constant changes (part of every v2 estimate's cache key).
    public static let version = 2
    public static let current = AutoCAConstants()
    /// The arm the settled view and export use (``AutoCAArm/selected``).
    public static let selectedArm: AutoCAArm = AutoCAArm.selected

    // Layout.
    public var gridColumns = 12
    public var gridRows = 8
    /// Tiles whose centre is nearer than this ρ are not used (no lateral CA there to measure).
    public var minimumTileRho = 0.3
    /// The core of a full-resolution tile (source px); a margin is added on every side.
    public var tileSize = 192
    public var tileMargin = 8

    // Content gate (E-CA-3: fixed from noise statistics before the candidate runs).
    public var structureGate = 0.25
    public var structureSigma = 2.0
    /// scipy's `truncate = 4`: radius = Int(4 σ + 0.5).
    public var structureTruncate = 4.0
    public var structureQuantile = 0.90

    // Per tile.
    public var gradientQuantile = 0.90
    /// Each shift component is searched within ± this many full-resolution source pixels.
    public var maxShift = 4.0
    public var gaussNewtonIterations = 20
    /// Stop when a step is below this (full-resolution px).
    public var convergence = 1e-4
    public var minimumEdgePixels = 40
    /// The smaller eigenvalue of Σ w J Jᵀ / Σ w must be at least this (normalized units per tile px²).
    public var minimumEigenvalue = 0.02
    public var maximumAlignedResidual = 0.9

    // Fit.
    public var huberIterations = 3
    public var huberK = 1.345
    public var minimumGatedTiles = 16
    public var maximumResidualRMS = 0.3
    public var coefficientBound = AutoCABounds.coefficient
    /// The largest accepted |t| (source px).
    public var translationBound = AutoCABounds.translation
    public var negligibleCornerShift = 0.05

    // Guard.
    public var guardTolerance = 0.05
    public var guardMinimumTiles = 3
    public var guardStep = 0.05

    // Fit-scale arm (Develop's labelled stand-in; not lab-validated).
    public var fitLongEdge = 2048
    public var fitTileSize = 96
    public var fitTileMargin = 8

    public init() {}
}

/// One channel's 2-D shift in one tile (source px).
public struct AutoCAVectorShift: Sendable, Hashable {
    /// The channel's feature lies at x + (dx, dy) when green's lies at x (source px, y down).
    public let dx: Double
    public let dy: Double
    /// The w-weighted mean position of the selected pixel centres in S.
    public let x: Double
    public let y: Double
    public let selectedPixels: Int
    public let minimumEigenvalue: Double
    public let alignedResidual: Double
    public let confident: Bool
}

/// One tile's measurements.
public struct AutoCATileMeasurement: Sendable, Hashable {
    /// s2 of the tile's green (content gate).
    public let structureRatio: Double
    public let red: AutoCAVectorShift?
    public let blue: AutoCAVectorShift?

    public func shift(red isRed: Bool) -> AutoCAVectorShift? { isRed ? red : blue }
}

/// One channel's v2 fit.
public struct AutoCATranslationFit: Sendable, Hashable {
    public let c1: Double
    public let c3: Double
    public let tx: Double
    public let ty: Double
    /// Gated confident tiles used.
    public let tiles: Int
    public let residualRMS: Double
    public let status: CAAutoStatus
    /// Accepted with a shift that is not negligible: the channel is corrected.
    public let corrects: Bool

    static func notFitted(_ tiles: Int, _ status: CAAutoStatus = .skippedLowEdges) -> AutoCATranslationFit {
        AutoCATranslationFit(c1: 0, c3: 0, tx: 0, ty: 0, tiles: tiles, residualRMS: 0, status: status, corrects: false)
    }

    /// D(x) at a source position for a frame of half-diagonal `h` and centre `center`.
    func displacement(x: Double, y: Double, center: (x: Double, y: Double), halfDiagonal h: Double) -> (dx: Double, dy: Double) {
        let ex = x - center.x, ey = y - center.y
        let s = c1 + c3 * (ex * ex + ey * ey) / (h * h)
        return (ex * s + tx, ey * s + ty)
    }
}

/// The v2 estimate of a set of tiles.
public struct AutoCAEstimateResult: Sendable, Hashable {
    public let resolution: CAAutoResolution
    public let red: AutoCATranslationFit
    public let blue: AutoCATranslationFit
    /// The guard's scale (1: the fit unchanged; 0: refused; nil: nothing to guard).
    public let guardScale: Double?
    public let measurements: [AutoCATileMeasurement]

    public var fits: [AutoCATranslationFit] { [red, blue] }
}

public enum AutoCAEstimator {
    // MARK: Layout

    /// The 12 × 8 grid (``AutoCAConstants``) over a `width × height` frame with tiles of `core` px plus
    /// `margin`: row by row from the top-left, without the tiles whose centre ρ is below the minimum,
    /// clamped inside the frame. Empty when the frame is smaller than one tile.
    public static func gridTileRects(width: Int, height: Int, core: Int, margin: Int, constants: AutoCAConstants = .current) -> [AutoCATileRect] {
        let side = core + 2 * margin
        guard width >= side, height >= side, constants.gridColumns > 0, constants.gridRows > 0 else { return [] }
        let w = Double(width), h = Double(height)
        let half = (w * w + h * h).squareRoot() / 2
        var rects: [AutoCATileRect] = []
        for a in 0..<constants.gridRows {
            for b in 0..<constants.gridColumns {
                let cx = (Double(b) + 0.5) * w / Double(constants.gridColumns), cy = (Double(a) + 0.5) * h / Double(constants.gridRows)
                let dx = cx - w / 2, dy = cy - h / 2
                guard (dx * dx + dy * dy).squareRoot() / half >= constants.minimumTileRho else { continue }
                let x = Int(min(max(cx - Double(side) / 2, 0), Double(width - side)).rounded(.down))
                let y = Int(min(max(cy - Double(side) / 2, 0), Double(height - side)).rounded(.down))
                rects.append(AutoCATileRect(x: x, y: y, width: side, height: side, margin: margin))
            }
        }
        return rects
    }

    /// The full-resolution arm's tiles on the oriented source.
    public static func gridTileRects(sourceWidth: Int, sourceHeight: Int, constants: AutoCAConstants = .current) -> [AutoCATileRect] {
        gridTileRects(width: sourceWidth, height: sourceHeight, core: constants.tileSize, margin: constants.tileMargin, constants: constants)
    }

    /// The fit-scale arm's tiles on the analysis image.
    public static func fitTileRects(analysisWidth: Int, analysisHeight: Int, constants: AutoCAConstants = .current) -> [AutoCATileRect] {
        gridTileRects(width: analysisWidth, height: analysisHeight, core: constants.fitTileSize, margin: constants.fitTileMargin, constants: constants)
    }

    /// The analysis size of a fit surface (long edge ≤ `fitLongEdge`), as v1.
    public static func fitAnalysisSize(width: Int, height: Int, constants: AutoCAConstants = .current) -> (width: Int, height: Int) {
        var v1 = AutoCAConstantsV1()
        v1.fitLongEdge = constants.fitLongEdge
        return AutoCAEstimatorV1.fitAnalysisSize(width: width, height: height, constants: v1)
    }

    // MARK: The estimate

    /// The estimate of these tiles of a `sourceWidth × sourceHeight` oriented source. Throws only
    /// `cancelled` (checked between tiles).
    public static func estimate(
        tiles: [AutoCATile], sourceWidth: Int, sourceHeight: Int, constants: AutoCAConstants = .current,
        isCancelled: () -> Bool = { false }
    ) throws(PhotoError) -> AutoCAEstimateResult {
        let w = Double(max(1, sourceWidth)), h = Double(max(1, sourceHeight))
        let center = (x: w / 2, y: h / 2)
        let half = (w * w + h * h).squareRoot() / 2
        var measurements: [AutoCATileMeasurement] = []
        measurements.reserveCapacity(tiles.count)
        for tile in tiles {
            if isCancelled() { throw PhotoError(.cancelled, safeDiagnostic: "the chromatic aberration estimate was cancelled") }
            measurements.append(measure(tile, center: center, constants: constants))
        }
        return estimate(measurements: measurements, sourceWidth: sourceWidth, sourceHeight: sourceHeight, constants: constants, halfDiagonal: half)
    }

    /// Steps 4 and 5 on measured tiles (a test can feed measurements directly).
    public static func estimate(
        measurements: [AutoCATileMeasurement], sourceWidth: Int, sourceHeight: Int, constants: AutoCAConstants = .current
    ) -> AutoCAEstimateResult {
        let w = Double(max(1, sourceWidth)), h = Double(max(1, sourceHeight))
        return estimate(measurements: measurements, sourceWidth: sourceWidth, sourceHeight: sourceHeight, constants: constants,
                        halfDiagonal: (w * w + h * h).squareRoot() / 2)
    }

    static func estimate(
        measurements: [AutoCATileMeasurement], sourceWidth: Int, sourceHeight: Int, constants: AutoCAConstants, halfDiagonal half: Double
    ) -> AutoCAEstimateResult {
        let w = Double(max(1, sourceWidth)), h = Double(max(1, sourceHeight))
        let center = (x: w / 2, y: h / 2)
        func rows(_ red: Bool) -> [AutoCAVectorShift] {
            measurements.compactMap { m in
                guard m.structureRatio >= constants.structureGate, let shift = m.shift(red: red), shift.confident else { return nil }
                return shift
            }
        }
        var red = fit(rows(true), center: center, halfDiagonal: half, constants: constants)
        var blue = fit(rows(false), center: center, halfDiagonal: half, constants: constants)
        guard red.corrects || blue.corrects else {
            return AutoCAEstimateResult(resolution: combine(red, blue), red: red, blue: blue, guardScale: nil, measurements: measurements)
        }
        let scale = guardScale(measurements, red: red, blue: blue, center: center, halfDiagonal: half, sourceWidth: w, sourceHeight: h,
                               constants: constants)
        guard scale > 0 else {
            return AutoCAEstimateResult(resolution: .notApplied(.rejectedResidual, version: 2), red: red, blue: blue, guardScale: 0, measurements: measurements)
        }
        if scale < 1 {
            red = red.scaled(scale)
            blue = blue.scaled(scale)
        }
        return AutoCAEstimateResult(resolution: combine(red, blue), red: red, blue: blue, guardScale: scale, measurements: measurements)
    }

    /// One resolution from the two channel fits: estimated when either channel is accepted (a channel
    /// that does not correct stores 0); otherwise the first failing reason in the order skipped:lowEdges,
    /// rejected:bounds, rejected:residual.
    static func combine(_ red: AutoCATranslationFit, _ blue: AutoCATranslationFit) -> CAAutoResolution {
        if red.status == .estimated || blue.status == .estimated {
            func numbers(_ fit: AutoCATranslationFit) -> (Double, Double, Double, Double) {
                fit.corrects ? (fit.c1, fit.c3, fit.tx, fit.ty) : (0, 0, 0, 0)
            }
            let r = numbers(red), b = numbers(blue)
            if let resolution = try? CAAutoResolution(status: .estimated, c1R: r.0, c3R: r.1, c1B: b.0, c3B: b.1, txR: r.2, tyR: r.3, txB: b.2,
                                                      tyB: b.3, version: 2) {
                return resolution
            }
        }
        for status in [CAAutoStatus.skippedLowEdges, .rejectedBounds, .rejectedResidual] where red.status == status || blue.status == status {
            return .notApplied(status, version: 2)
        }
        return .notApplied(.skippedLowEdges, version: 2)
    }

    // MARK: Step 2: the content gate

    /// s2 of a plane over the tile's core (see the file comment). 0 when the unblurred quantile is 0.
    public static func structureRatio(_ plane: [Float], width: Int, height: Int, margin: Int, constants: AutoCAConstants = .current) -> Double {
        let m = max(1, margin)
        guard width > 2 * m, height > 2 * m else { return 0 }
        let values = plane.map(Double.init)
        let blurred = gaussianBlur(values, width: width, height: height, sigma: constants.structureSigma, truncate: constants.structureTruncate)
        var raw: [Double] = [], smooth: [Double] = []
        raw.reserveCapacity((width - 2 * m) * (height - 2 * m))
        smooth.reserveCapacity(raw.capacity)
        for j in m..<(height - m) {
            for i in m..<(width - m) {
                let index = j * width + i
                let gx = (values[index + 1] - values[index - 1]) / 2, gy = (values[index + width] - values[index - width]) / 2
                raw.append((gx * gx + gy * gy).squareRoot())
                let sx = (blurred[index + 1] - blurred[index - 1]) / 2, sy = (blurred[index + width] - blurred[index - width]) / 2
                smooth.append((sx * sx + sy * sy).squareRoot())
            }
        }
        let q = quantile(raw, constants.structureQuantile)
        return q > 0 ? quantile(smooth, constants.structureQuantile) / q : 0
    }

    /// Separable Gaussian blur, weights exp(−x² / 2σ²) normalized over |x| ≤ Int(truncate σ + 0.5), rows
    /// first then columns, reflected edges (`d c b a | a b c d`): scipy's `gaussian_filter` default.
    static func gaussianBlur(_ plane: [Double], width: Int, height: Int, sigma: Double, truncate: Double) -> [Double] {
        let radius = Int(truncate * sigma + 0.5)
        var kernel = (-radius...radius).map { exp(-0.5 * Double($0 * $0) / (sigma * sigma)) }
        let total = kernel.reduce(0, +)
        kernel = kernel.map { $0 / total }
        func reflect(_ index: Int, _ count: Int) -> Int {
            var k = index
            // Repeated reflection (only needed when the radius exceeds the size).
            while k < 0 || k >= count {
                if k < 0 { k = -k - 1 }
                if k >= count { k = 2 * count - k - 1 }
            }
            return k
        }
        // Along axis 0 (rows: the vertical direction), then axis 1, as scipy orders the axes.
        var vertical = [Double](repeating: 0, count: plane.count)
        for j in 0..<height {
            for i in 0..<width {
                var sum = 0.0
                for (t, weight) in kernel.enumerated() {
                    sum += weight * plane[reflect(j + t - radius, height) * width + i]
                }
                vertical[j * width + i] = sum
            }
        }
        var out = [Double](repeating: 0, count: plane.count)
        for j in 0..<height {
            let row = j * width
            for i in 0..<width {
                var sum = 0.0
                for (t, weight) in kernel.enumerated() {
                    sum += weight * vertical[row + reflect(i + t - radius, width)]
                }
                out[row + i] = sum
            }
        }
        return out
    }

    /// numpy's default (linear) quantile.
    static func quantile(_ values: [Double], _ q: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let position = q * Double(sorted.count - 1)
        let lower = Int(position.rounded(.down))
        let upper = min(lower + 1, sorted.count - 1)
        return sorted[lower] + (sorted[upper] - sorted[lower]) * (position - Double(lower))
    }

    // MARK: Step 3: the 2-D tile shift

    /// The tile's gate value and its red and blue shifts (nil: not measurable).
    static func measure(_ tile: AutoCATile, center: (x: Double, y: Double), constants: AutoCAConstants) -> AutoCATileMeasurement {
        let s2 = structureRatio(tile.green, width: tile.width, height: tile.height, margin: tile.margin, constants: constants)
        guard let selection = select(tile, center: center, constants: constants) else {
            return AutoCATileMeasurement(structureRatio: s2, red: nil, blue: nil)
        }
        return AutoCATileMeasurement(structureRatio: s2, red: vectorShift(tile, channel: tile.red, selection: selection, constants: constants),
                                     blue: vectorShift(tile, channel: tile.blue, selection: selection, constants: constants))
    }

    struct Selection {
        var indices: [Int] = []
        var weights: [Double] = []
        /// Pixel centres in S.
        var positions: [(x: Double, y: Double)] = []
        var green: [Double] = []
    }

    /// The core pixels of the tile's top gradient quantile (any direction), with the normalized green.
    static func select(_ tile: AutoCATile, center: (x: Double, y: Double), constants: AutoCAConstants) -> Selection? {
        guard let green = AutoCAEstimatorV1.normalized(tile.green, tile: tile) else { return nil }
        let m = max(1, tile.margin)
        guard tile.width > 2 * m, tile.height > 2 * m else { return nil }
        var candidates: [(index: Int, magnitude: Double)] = []
        candidates.reserveCapacity((tile.width - 2 * m) * (tile.height - 2 * m))
        for j in m..<(tile.height - m) {
            for i in m..<(tile.width - m) {
                let index = j * tile.width + i
                let gx = (green[index + 1] - green[index - 1]) / 2
                let gy = (green[index + tile.width] - green[index - tile.width]) / 2
                candidates.append((index, (gx * gx + gy * gy).squareRoot()))
            }
        }
        guard !candidates.isEmpty else { return nil }
        let sorted = candidates.map(\.magnitude).sorted()
        let position = min(sorted.count - 1, max(0, Int((constants.gradientQuantile * Double(sorted.count)).rounded(.down))))
        let threshold = sorted[position]
        var selection = Selection()
        selection.green = green
        for candidate in candidates where candidate.magnitude >= threshold && candidate.magnitude > 1e-9 {
            let i = candidate.index % tile.width, j = candidate.index / tile.width
            let px = tile.originX + (Double(i) + 0.5) * tile.scaleX, py = tile.originY + (Double(j) + 0.5) * tile.scaleY
            let dx = px - center.x, dy = py - center.y
            guard (dx * dx + dy * dy).squareRoot() >= 1 else { continue }
            selection.indices.append(candidate.index)
            selection.weights.append(candidate.magnitude)
            selection.positions.append((px, py))
        }
        return selection
    }

    /// 2-D Gauss-Newton for one channel (shifts in tile px, reported in source px).
    static func vectorShift(_ tile: AutoCATile, channel: [Float], selection: Selection, constants: AutoCAConstants) -> AutoCAVectorShift? {
        guard selection.indices.count >= constants.minimumEdgePixels, tile.width >= 2, tile.height >= 2,
              let plane = AutoCAEstimatorV1.normalized(channel, tile: tile) else { return nil }
        let boundX = constants.maxShift / tile.scaleX, boundY = constants.maxShift / tile.scaleY
        let width = tile.width, height = tile.height
        func sample(_ x: Double, _ y: Double) -> Double { AutoCAEstimatorV1.bilinear(plane, width: width, height: height, x: x, y: y) }
        var d = (x: 0.0, y: 0.0)
        var converged = false
        var a = (xx: 0.0, xy: 0.0, yy: 0.0)
        var weightSum = 0.0
        for weight in selection.weights { weightSum += weight }
        for _ in 0..<max(1, constants.gaussNewtonIterations) {
            var axx = 0.0, axy = 0.0, ayy = 0.0, bx = 0.0, by = 0.0
            for (k, index) in selection.indices.enumerated() {
                let x = Double(index % width) + d.x, y = Double(index / width) + d.y
                let value = sample(x, y)
                let jx = sample(x + 0.5, y) - sample(x - 0.5, y)
                let jy = sample(x, y + 0.5) - sample(x, y - 0.5)
                let error = value - selection.green[index]
                let w = selection.weights[k]
                axx += w * jx * jx
                axy += w * jx * jy
                ayy += w * jy * jy
                bx += w * jx * error
                by += w * jy * error
            }
            a = (axx, axy, ayy)
            let determinant = axx * ayy - axy * axy
            guard determinant > 1e-12 else { return nil }
            let stepX = -(ayy * bx - axy * by) / determinant
            let stepY = -(axx * by - axy * bx) / determinant
            d = (min(max(d.x + stepX, -boundX), boundX), min(max(d.y + stepY, -boundY), boundY))
            let sx = stepX * tile.scaleX, sy = stepY * tile.scaleY
            if (sx * sx + sy * sy).squareRoot() < constants.convergence {
                converged = true
                break
            }
        }
        var sse = 0.0, px = 0.0, py = 0.0
        for (k, index) in selection.indices.enumerated() {
            let error = sample(Double(index % width) + d.x, Double(index / width) + d.y) - selection.green[index]
            let w = selection.weights[k]
            sse += w * error * error
            px += w * selection.positions[k].x
            py += w * selection.positions[k].y
        }
        let residual = weightSum > 0 ? (sse / weightSum).squareRoot() : .infinity
        // The smaller eigenvalue of the last normal matrix over Σ w.
        let xx = a.xx / weightSum, xy = a.xy / weightSum, yy = a.yy / weightSum
        let mean = (xx + yy) / 2, spread = (((xx - yy) / 2) * ((xx - yy) / 2) + xy * xy).squareRoot()
        let eigenvalue = mean - spread
        let pinned = abs(d.x) >= boundX * (1 - 1e-6) || abs(d.y) >= boundY * (1 - 1e-6)
        let confident = converged && eigenvalue >= constants.minimumEigenvalue && residual <= constants.maximumAlignedResidual && !pinned
        return AutoCAVectorShift(dx: d.x * tile.scaleX, dy: d.y * tile.scaleY, x: px / weightSum, y: py / weightSum,
                                 selectedPixels: selection.indices.count, minimumEigenvalue: eigenvalue, alignedResidual: residual,
                                 confident: confident)
    }

    // MARK: Step 4: the per-channel fit

    /// D(x) = (x − M)(c1 + c3 ρ²) + t on both components, Huber IRLS, and the channel's acceptance.
    public static func fit(_ shifts: [AutoCAVectorShift], center: (x: Double, y: Double), halfDiagonal h: Double,
                           constants: AutoCAConstants = .current) -> AutoCATranslationFit {
        guard shifts.count >= constants.minimumGatedTiles else { return .notFitted(shifts.count) }
        // Rows: the dx equations, then the dy equations; parameters (c1, c3, tx, ty).
        var design: [[Double]] = [], observed: [Double] = []
        for s in shifts {
            let x = s.x - center.x, y = s.y - center.y, r2 = (x * x + y * y) / (h * h)
            design.append([x, x * r2, 1, 0])
            observed.append(s.dx)
        }
        for s in shifts {
            let x = s.x - center.x, y = s.y - center.y, r2 = (x * x + y * y) / (h * h)
            design.append([y, y * r2, 0, 1])
            observed.append(s.dy)
        }
        guard let solved = huberLeastSquares(design, observed, constants: constants) else { return .notFitted(shifts.count) }
        let p = solved.parameters
        let c1 = p[0], c3 = p[1], tx = p[2], ty = p[3]
        let translation = (tx * tx + ty * ty).squareRoot()
        let status: CAAutoStatus
        if !(c1.isFinite && c3.isFinite && tx.isFinite && ty.isFinite) || abs(c1) > constants.coefficientBound || abs(c3) > constants.coefficientBound
            || translation > constants.translationBound {
            status = .rejectedBounds
        } else if solved.rms > constants.maximumResidualRMS {
            status = .rejectedResidual
        } else {
            status = .estimated
        }
        let corrects = status == .estimated && radialMaximum(c1: c1, c3: c3, halfDiagonal: h) + translation >= constants.negligibleCornerShift
        return AutoCATranslationFit(c1: c1, c3: c3, tx: tx, ty: ty, tiles: shifts.count, residualRMS: solved.rms, status: status, corrects: corrects)
    }

    /// Weighted least squares with Huber IRLS as the lab's `huber_wls`: weights start at 1; each
    /// iteration k = 1.345 · median |r − median r|; a singular normal matrix (|det| ≤ 1e-12 · max(1, Π diag))
    /// stops (nil at the start). The RMS uses the last weights.
    static func huberLeastSquares(_ design: [[Double]], _ observed: [Double], constants: AutoCAConstants)
        -> (parameters: [Double], rms: Double)? {
        let n = design.first?.count ?? 0
        guard n > 0, design.count == observed.count else { return nil }
        var weights = [Double](repeating: 1, count: observed.count)
        func solve(_ weights: [Double]) -> [Double]? {
            var matrix = [[Double]](repeating: [Double](repeating: 0, count: n), count: n)
            var vector = [Double](repeating: 0, count: n)
            for (row, values) in design.enumerated() {
                let w = weights[row]
                for a in 0..<n {
                    vector[a] += w * values[a] * observed[row]
                    for b in 0..<n { matrix[a][b] += w * values[a] * values[b] }
                }
            }
            var diagonal = 1.0
            for a in 0..<n { diagonal *= matrix[a][a] }
            return gaussianSolve(matrix, vector, singularBelow: 1e-12 * max(1, diagonal))
        }
        guard var parameters = solve(weights) else { return nil }
        func residuals(_ p: [Double]) -> [Double] {
            design.enumerated().map { row, values in
                var predicted = 0.0
                for a in 0..<n { predicted += values[a] * p[a] }
                return observed[row] - predicted
            }
        }
        for _ in 0..<constants.huberIterations {
            let r = residuals(parameters)
            let center = AutoCAEstimatorV1.median(r)
            let k = constants.huberK * AutoCAEstimatorV1.median(r.map { abs($0 - center) })
            weights = r.map { value in k > 0 && abs(value) > k ? k / max(abs(value), Double.leastNormalMagnitude) : 1 }
            guard let next = solve(weights) else { break }
            parameters = next
        }
        let r = residuals(parameters)
        var sse = 0.0, sw = 0.0
        for (index, value) in r.enumerated() {
            sse += weights[index] * value * value
            sw += weights[index]
        }
        return (parameters, sw > 0 ? (sse / sw).squareRoot() : 0)
    }

    /// Gaussian elimination with partial pivoting; nil when |det| ≤ `singularBelow`.
    static func gaussianSolve(_ matrix: [[Double]], _ vector: [Double], singularBelow limit: Double) -> [Double]? {
        let n = vector.count
        var a = matrix, b = vector
        var determinant = 1.0
        for column in 0..<n {
            var pivot = column
            for row in (column + 1)..<max(column + 1, n) where abs(a[row][column]) > abs(a[pivot][column]) { pivot = row }
            if pivot != column {
                a.swapAt(pivot, column)
                b.swapAt(pivot, column)
                determinant = -determinant
            }
            determinant *= a[column][column]
            guard a[column][column] != 0 else { return nil }
            for row in (column + 1)..<max(column + 1, n) {
                let factor = a[row][column] / a[column][column]
                guard factor != 0 else { continue }
                for k in column..<n { a[row][k] -= factor * a[column][k] }
                b[row] -= factor * b[column]
            }
        }
        guard abs(determinant) > limit, determinant.isFinite else { return nil }
        var x = [Double](repeating: 0, count: n)
        for row in stride(from: n - 1, through: 0, by: -1) {
            var sum = b[row]
            for k in (row + 1)..<max(row + 1, n) { sum -= a[row][k] * x[k] }
            x[row] = sum / a[row][row]
        }
        return x
    }

    /// max over ρ ∈ [0, 1] (101 samples) of |h ρ (c1 + c3 ρ²)|.
    static func radialMaximum(c1: Double, c3: Double, halfDiagonal h: Double) -> Double {
        (0...100).map { index -> Double in
            let rho = Double(index) / 100
            return abs(h * rho * (c1 + c3 * rho * rho))
        }.max() ?? 0
    }

    // MARK: Step 5: the quadrant guard

    /// The largest scale in {1, 1 − step, …} that leaves no judged quadrant worse; 0 when none does.
    static func guardScale(
        _ measurements: [AutoCATileMeasurement], red: AutoCATranslationFit, blue: AutoCATranslationFit, center: (x: Double, y: Double),
        halfDiagonal h: Double, sourceWidth w: Double, sourceHeight hgt: Double, constants: AutoCAConstants
    ) -> Double {
        // Quadrants 0 topLeft, 1 topRight, 2 bottomLeft, 3 bottomRight: (v, D(x)) of every corrected channel's content tile.
        var quadrants = [[(vx: Double, vy: Double, px: Double, py: Double)]](repeating: [], count: 4)
        for m in measurements where m.structureRatio >= constants.structureGate {
            for (isRed, fit) in [(true, red), (false, blue)] where fit.corrects {
                guard let shift = m.shift(red: isRed), shift.confident else { continue }
                let quadrant = (shift.y < hgt / 2 ? 0 : 2) + (shift.x < w / 2 ? 0 : 1)
                let d = fit.displacement(x: shift.x, y: shift.y, center: center, halfDiagonal: h)
                quadrants[quadrant].append((shift.dx, shift.dy, d.dx, d.dy))
            }
        }
        func worse(_ s: Double) -> Bool {
            for rows in quadrants where rows.count >= constants.guardMinimumTiles {
                let before = AutoCAEstimatorV1.median(rows.map { ($0.vx * $0.vx + $0.vy * $0.vy).squareRoot() })
                let after = AutoCAEstimatorV1.median(rows.map { row -> Double in
                    let ex = row.vx - s * row.px, ey = row.vy - s * row.py
                    return (ex * ex + ey * ey).squareRoot()
                })
                if after > before + constants.guardTolerance { return true }
            }
            return false
        }
        // Integer steps of the scale (1, 0.95, …) so the sequence is exact.
        let steps = max(1, Int((1 / constants.guardStep).rounded()))
        var k = steps
        while k > 0, worse(Double(k) / Double(steps)) { k -= 1 }
        return Double(k) / Double(steps)
    }
}

extension AutoCATranslationFit {
    /// The same channel with its correction scaled by the guard (D is linear in the parameters).
    func scaled(_ s: Double) -> AutoCATranslationFit {
        guard corrects else { return self }
        return AutoCATranslationFit(c1: s * c1, c3: s * c3, tx: s * tx, ty: s * ty, tiles: tiles, residualRMS: residualRMS, status: status,
                                    corrects: corrects)
    }
}
