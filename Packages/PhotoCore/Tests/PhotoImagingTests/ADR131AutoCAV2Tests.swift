import Foundation
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging
import Testing

/// ADR-131's synthetic CA chart, generated here from the formulas of
/// `Tests/Fixtures/s17c/make_autoca_v2_lab_fixture.py` (which records the E-CA-3 lab estimator's own results on it):
/// discs and rotated squares (one per 48 px cell, soft logistic edges), known lateral CA per channel with the lab's
/// forward model C(x) = base(x − D(x)), D(x) = (x − M)(c1 + c3 ρ²) + t, channel gains, and demosaic-like noise (mostly
/// common to the three channels). Optionally the top half is a featureless sky gradient (`halfFlat`), or the whole
/// frame is (`content` false). Project-made and synthetic.
struct ADR131Chart: Sendable {
    static let width = 6000
    static let height = 4000
    static let cell = 48.0
    static let edge = 0.7
    static let radius = (minimum: 6.0, maximum: 28.0)
    static let gains = [0.8, 1.0, 1.3]
    static let noise = (common: 0.0104, channel: 0.0024)

    /// (c1, c3, tx, ty) of red and blue.
    let red: [Double]
    let blue: [Double]
    var halfFlat = false
    var content = true

    static var halfDiagonal: Double { (Double(width * width + height * height)).squareRoot() / 2 }

    static func logistic(_ z: Double) -> Double { 0.5 * (1 + tanh(z / 2)) }

    /// The fixture's 32-bit cell hash in [0, 1) (wrapping 64-bit products, as numpy's uint64).
    static func cellHash(_ cx: Int64, _ cy: Int64, _ k: UInt64) -> Double {
        let a = UInt64(bitPattern: cx + 100_000) &* 2_654_435_761
        let b = UInt64(bitPattern: cy + 100_000) &* 2_246_822_519
        var v = (a ^ b ^ (k * 3_266_489_917 + 374_761_393)) & 0xFFFF_FFFF
        v = ((v ^ (v >> 15)) &* 2_246_822_519) & 0xFFFF_FFFF
        v = ((v ^ (v >> 13)) &* 3_266_489_917) & 0xFFFF_FFFF
        v ^= v >> 16
        return Double(v) / 4_294_967_296
    }

    /// The fixture's pixel noise in [−0.5, 0.5] (k 0: common to the channels).
    static func pixelNoise(_ i: Int, _ j: Int, _ k: UInt64) -> Double {
        var v = (UInt64(i) &* 73_856_093) ^ (UInt64(j) &* 19_349_663) ^ (k * 83_492_791 + 1)
        v = ((v ^ (v >> 13)) &* 0x5BD1_E995) & 0xFFFF_FFFF
        v ^= v >> 15
        return Double(v) / 4_294_967_295 - 0.5
    }

    struct Shape {
        let x: Double, y: Double, r: Double, value: Double, square: Bool, cos: Double, sin: Double
    }

    static func shape(_ cx: Int64, _ cy: Int64) -> Shape {
        let angle = cellHash(cx, cy, 6) * Double.pi / 2
        return Shape(x: (Double(cx) + cellHash(cx, cy, 1)) * cell, y: (Double(cy) + cellHash(cx, cy, 2)) * cell,
                     r: radius.minimum + (radius.maximum - radius.minimum) * cellHash(cx, cy, 3), value: 0.05 + 0.85 * cellHash(cx, cy, 4),
                     square: cellHash(cx, cy, 5) < 0.5, cos: Foundation.cos(angle), sin: Foundation.sin(angle))
    }

    /// The green scene at (x, y): the 3 × 3 neighbouring cells' shapes over 0.5, in cell order.
    static func scene(_ x: Double, _ y: Double, shapes: (Int64, Int64) -> Shape) -> Double {
        var value = 0.5
        let bx = Int64((x / cell).rounded(.down)), by = Int64((y / cell).rounded(.down))
        for dy in -1...1 {
            for dx in -1...1 {
                let s = shapes(bx + Int64(dx), by + Int64(dy))
                let ex = x - s.x, ey = y - s.y
                let u = s.cos * ex + s.sin * ey, w = -s.sin * ex + s.cos * ey
                let distance = s.square ? max(abs(u), abs(w)) - s.r : (ex * ex + ey * ey).squareRoot() - s.r
                let alpha = logistic(-distance / edge)
                value = value * (1 - alpha) + s.value * alpha
            }
        }
        return value
    }

    static func field(_ p: [Double], _ x: Double, _ y: Double) -> (dx: Double, dy: Double) {
        let ex = x - Double(width) / 2, ey = y - Double(height) / 2
        let s = p[0] + p[1] * (ex * ex + ey * ey) / (halfDiagonal * halfDiagonal)
        return (ex * s + p[2], ey * s + p[3])
    }

    /// One full-resolution tile (scale 1). The shapes it can touch are computed once.
    func tile(_ rect: AutoCATileRect) -> AutoCATile {
        let x0 = Int64((Double(rect.x - 8) / Self.cell).rounded(.down)) - 1, y0 = Int64((Double(rect.y - 8) / Self.cell).rounded(.down)) - 1
        let x1 = Int64((Double(rect.x + rect.width + 8) / Self.cell).rounded(.down)) + 1
        let y1 = Int64((Double(rect.y + rect.height + 8) / Self.cell).rounded(.down)) + 1
        let columns = Int(x1 - x0 + 1)
        var cache: [Shape] = []
        cache.reserveCapacity(columns * Int(y1 - y0 + 1))
        for cy in y0...y1 { for cx in x0...x1 { cache.append(Self.shape(cx, cy)) } }
        let shapes = cache
        let lookup: (Int64, Int64) -> Shape = { cx, cy in shapes[Int(cy - y0) * columns + Int(cx - x0)] }
        let count = rect.width * rect.height
        var planes = [[Float]](repeating: [Float](repeating: 0, count: count), count: 3)
        for j in 0..<rect.height {
            for i in 0..<rect.width {
                let pi = rect.x + i, pj = rect.y + j
                let x = Double(pi) + 0.5, y = Double(pj) + 0.5
                let common = Self.noise.common * Self.pixelNoise(pi, pj, 0)
                for (k, p) in [red, [], blue].enumerated() {
                    var sx = x, sy = y
                    if !p.isEmpty {
                        let d = Self.field(p, x, y)
                        sx = x - d.dx
                        sy = y - d.dy
                    }
                    var v = content ? Self.scene(sx, sy, shapes: lookup) : 0
                    if (halfFlat && y < Double(Self.height) / 2) || !content { v = 0.6 + 0.1 * y / Double(Self.height) }
                    planes[k][j * rect.width + i] = Float(Self.gains[k] * v + common + Self.noise.channel * Self.pixelNoise(pi, pj, UInt64(k + 1)))
                }
            }
        }
        return AutoCATile(width: rect.width, height: rect.height, red: planes[0], green: planes[1], blue: planes[2], originX: Double(rect.x),
                          originY: Double(rect.y), margin: rect.margin)
    }
}

/// `Tests/Fixtures/s17c/autoca-v2-lab.json`.
struct ADR131LabFixture: Decodable {
    struct Channel: Decodable {
        let c1: Double?
        let c3: Double?
        let tx: Double?
        let ty: Double?
        let rms: Double?
        let n: Int?
        let status: String?
        let corrects: Bool
    }

    struct Tile0: Decodable {
        struct Shift: Decodable {
            let dx: Double
            let dy: Double
            let x: Double
            let y: Double
            let confident: Bool
        }

        let rect: [Int]
        let vR: Shift?
    }

    struct Case: Decodable {
        let red: [Double]
        let blue: [Double]
        let halfFlat: Bool
        let content: Bool
        let gatedTiles: Int
        let s2: [Double]
        let status: String
        let guardScale: Double?
        let channels: [String: Channel]
        let truthError: [String: Double]
        let tile0: Tile0
    }

    struct StructureCase: Decodable {
        let value: Double
    }

    struct FitCase: Decodable {
        struct Expected: Decodable {
            let c1: Double
            let c3: Double
            let tx: Double
            let ty: Double
            let rms: Double
            let status: String
        }

        let shifts: [[Double]]
        let expected: Expected
    }

    let size: [Int]
    let gridRects: [String: [[Int]]]
    let cases: [String: Case]
    let structureRatioCase: StructureCase
    let fitCase: FitCase

    static func load() throws -> ADR131LabFixture {
        try JSONDecoder().decode(ADR131LabFixture.self, from: Data(contentsOf: repositoryRoot.appending(path: "Tests/Fixtures/s17c/autoca-v2-lab.json")))
    }
}

/// ADR-131: OP-CA-AUTO-1 v2 — the gated 2-D estimator with radial + translation per channel and the content-tile guard.
/// The synthetic charts have known CA (translation only, radial + translation, half-frame featureless): the ground-truth
/// error must be under 0.01 px, as the E-CA-3 lab measured; the port must agree with the lab's own results.
@Suite("ADR-131 automatic CA v2: estimator, lab port, kernel translation, cache versions")
struct ADR131AutoCAV2Tests {
    static let regionFractions = [0.1, 0.3, 0.5, 0.7, 0.9]

    /// The lab's metric: max over the 24 region centres (5 × 5 fractions without the centre; `rows` filters fy) of
    /// |D_true − D_estimated| for one channel.
    static func truthError(_ resolution: CAAutoResolution, red: Bool, truth: [Double], rows: [Double] = regionFractions) -> Double {
        let model = AutoLateralCAModel(resolution, sourceWidth: ADR131Chart.width, sourceHeight: ADR131Chart.height)
        var worst = 0.0
        for fy in rows {
            for fx in regionFractions where !(fx == 0.5 && fy == 0.5) {
                let x = fx * Double(ADR131Chart.width), y = fy * Double(ADR131Chart.height)
                let mapped = model.channelPoints(green: GeometryPoint(x: x, y: y))
                let estimate = red ? mapped.red : mapped.blue
                let t = ADR131Chart.field(truth, x, y)
                worst = max(worst, ((estimate.x - x - t.dx) * (estimate.x - x - t.dx) + (estimate.y - y - t.dy) * (estimate.y - y - t.dy)).squareRoot())
            }
        }
        return worst
    }

    static func measure(_ chart: ADR131Chart) throws -> AutoCAEstimateResult {
        let rects = AutoCAEstimator.gridTileRects(sourceWidth: ADR131Chart.width, sourceHeight: ADR131Chart.height)
        return try AutoCAEstimator.estimate(tiles: rects.map(chart.tile), sourceWidth: ADR131Chart.width, sourceHeight: ADR131Chart.height)
    }

    // MARK: The port's building blocks against the lab

    @Test("Layout: the 12 × 8 grid without ρ < 0.3 equals the lab's rects (6000 × 4000 and an R7 frame)")
    func layout() throws {
        let lab = try ADR131LabFixture.load()
        for (size, rects) in lab.gridRects {
            let parts = size.split(separator: "x").compactMap { Int($0) }
            let mine = AutoCAEstimator.gridTileRects(sourceWidth: parts[0], sourceHeight: parts[1]).map { [$0.x, $0.y, $0.width, $0.height] }
            #expect(mine == rects, "\(size)")
        }
        #expect(AutoCAEstimator.gridTileRects(sourceWidth: 6000, sourceHeight: 4000).count == 80)
        #expect(AutoCAEstimator.gridTileRects(sourceWidth: 200, sourceHeight: 4000).isEmpty, "a frame narrower than one tile has none")
        #expect(AutoCAConstants.version == 2 && AutoCAConstantsV1.version == 1)
    }

    @Test("The structure ratio s2 equals the lab's (scipy blur, numpy gradient and quantile) on a fixed plane")
    func structureRatio() throws {
        let lab = try ADR131LabFixture.load()
        var plane = [Float](repeating: 0, count: 48 * 48)
        // The plane is evaluated in Float64 and stored as Float (the lab's is Float64): the tolerance covers the rounding.
        for j in 0..<48 {
            for i in 0..<48 {
                let x = Double(i), y = Double(j)
                plane[j * 48 + i] = Float(0.5 + 0.3 * sin(0.37 * x + 0.11 * y * y / 7) + 0.05 * cos(1.3 * x * y / 17))
            }
        }
        let s2 = AutoCAEstimator.structureRatio(plane, width: 48, height: 48, margin: 8)
        #expect(abs(s2 - lab.structureRatioCase.value) < 1e-5, "\(s2) vs \(lab.structureRatioCase.value)")
        #expect(abs(AutoCAEstimator.quantile([4, 1, 3, 2], 0.9) - 3.7) < 1e-12 && AutoCAEstimator.quantile([5], 0.9) == 5)
        // A blur preserves a constant and sums to 1.
        let flat = AutoCAEstimator.gaussianBlur([Double](repeating: 0.25, count: 20 * 20), width: 20, height: 20, sigma: 2, truncate: 4)
        #expect(flat.allSatisfy { abs($0 - 0.25) < 1e-15 })
    }

    @Test("The per-channel Huber fit equals the lab's (c1, c3, tx, ty, RMS) on fixed 2-D shifts with outliers")
    func fitPort() throws {
        let lab = try ADR131LabFixture.load()
        let shifts = lab.fitCase.shifts.map {
            AutoCAVectorShift(dx: $0[2], dy: $0[3], x: $0[0], y: $0[1], selectedPixels: 100, minimumEigenvalue: 1, alignedResidual: 0, confident: true)
        }
        let fit = AutoCAEstimator.fit(shifts, center: (3000, 2000), halfDiagonal: ADR131Chart.halfDiagonal)
        let e = lab.fitCase.expected
        #expect(fit.status.rawValue == e.status && fit.tiles == shifts.count)
        #expect(abs(fit.c1 - e.c1) <= 1e-12 && abs(fit.c3 - e.c3) <= 1e-12, "\(fit)")
        #expect(abs(fit.tx - e.tx) <= 1e-9 && abs(fit.ty - e.ty) <= 1e-9 && abs(fit.residualRMS - e.rms) <= 1e-9, "\(fit)")
        // Fewer than 16 gated confident tiles: skipped.
        #expect(AutoCAEstimator.fit(Array(shifts.prefix(15)), center: (3000, 2000), halfDiagonal: ADR131Chart.halfDiagonal).status == .skippedLowEdges)
        // A translation beyond 1 px is rejected:bounds.
        let far = shifts.map { AutoCAVectorShift(dx: $0.dx + 1.2, dy: $0.dy, x: $0.x, y: $0.y, selectedPixels: 100, minimumEigenvalue: 1, alignedResidual: 0,
                                                  confident: true) }
        #expect(AutoCAEstimator.fit(far, center: (3000, 2000), halfDiagonal: ADR131Chart.halfDiagonal).status == .rejectedBounds)
    }

    // MARK: The synthetic charts (known CA)

    @Test("Synthetic charts: ground-truth error < 0.01 px (translation only, radial + translation, radial, half-frame featureless); the port agrees with the lab",
          arguments: ["translation", "radialTranslation", "radial", "halfFlat"])
    func syntheticCharts(_ name: String) throws {
        let lab = try ADR131LabFixture.load()
        let expected = try #require(lab.cases[name])
        let chart = ADR131Chart(red: expected.red, blue: expected.blue, halfFlat: expected.halfFlat, content: expected.content)
        let result = try Self.measure(chart)
        let resolution = result.resolution
        #expect(resolution.status == .estimated && resolution.version == 2 && resolution.rendersCorrection, "\(name): \(result.fits)")
        // Ground truth over the content regions (the half-flat chart: the bottom rows, as the lab measured).
        let rows = expected.halfFlat ? [0.7, 0.9] : Self.regionFractions
        let red = Self.truthError(resolution, red: true, truth: expected.red, rows: rows)
        let blue = Self.truthError(resolution, red: false, truth: expected.blue, rows: rows)
        #expect(red < 0.01 && blue < 0.01, "\(name): ground-truth error red \(red) px, blue \(blue) px (lab \(expected.truthError)); \(result.fits)")
        // The port agrees with the lab's own estimator on the same chart: the gate, the guard and the fitted field.
        #expect(result.measurements.filter { $0.structureRatio >= AutoCAConstants.current.structureGate }.count == expected.gatedTiles, "\(name)")
        let s2Drift = zip(result.measurements.map(\.structureRatio), expected.s2).map { abs($0 - $1) }.max() ?? .infinity
        #expect(s2Drift < 1e-3, "\(name): s2 differs from the lab's by \(s2Drift)")
        #expect(result.guardScale == expected.guardScale, "\(name)")
        for (key, fit) in [("R", result.red), ("B", result.blue)] {
            let channel = try #require(expected.channels[key])
            #expect(fit.corrects == channel.corrects && fit.status.rawValue == channel.status && fit.tiles == channel.n, "\(name) \(key): \(fit)")
            let labModel = try CAAutoResolution(status: .estimated, c1R: channel.c1 ?? 0, c3R: channel.c3 ?? 0, txR: channel.tx ?? 0, tyR: channel.ty ?? 0)
            let mine = try CAAutoResolution(status: .estimated, c1R: fit.c1, c3R: fit.c3, txR: fit.tx, tyR: fit.ty)
            var drift = 0.0
            for fy in Self.regionFractions {
                for fx in Self.regionFractions {
                    let g = GeometryPoint(x: fx * 6000, y: fy * 4000)
                    let a = AutoLateralCAModel(labModel, sourceWidth: 6000, sourceHeight: 4000).channelPoints(green: g).red
                    let b = AutoLateralCAModel(mine, sourceWidth: 6000, sourceHeight: 4000).channelPoints(green: g).red
                    drift = max(drift, abs(a.x - b.x), abs(a.y - b.y))
                }
            }
            #expect(drift < 1e-3, "\(name) \(key): the field differs from the lab's by \(drift) px")
        }
        // The first tile's 2-D shift (red) equals the lab's.
        if let labShift = expected.tile0.vR, let mine = result.measurements.first?.red {
            #expect(abs(mine.dx - labShift.dx) < 1e-4 && abs(mine.dy - labShift.dy) < 1e-4 && mine.confident == labShift.confident, "\(name): \(mine)")
            #expect(abs(mine.x - labShift.x) < 1e-3 && abs(mine.y - labShift.y) < 1e-3)
        }
    }

    @Test("No CA: an estimate of nothing stores 0 (renders nothing); a featureless frame is skipped; ungated, the sky ruins the half-flat fit")
    func noCAFeaturelessAndGate() throws {
        let lab = try ADR131LabFixture.load()
        let none = try #require(lab.cases["none"])
        let clean = try Self.measure(ADR131Chart(red: none.red, blue: none.blue))
        #expect(clean.resolution.status == .estimated && !clean.resolution.rendersCorrection, "\(clean.fits)")
        #expect(!clean.red.corrects && !clean.blue.corrects && clean.guardScale == nil)
        let featureless = try #require(lab.cases["featureless"])
        let flat = try Self.measure(ADR131Chart(red: featureless.red, blue: featureless.blue, content: false))
        #expect(flat.resolution.status == .skippedLowEdges && flat.measurements.allSatisfy { $0.structureRatio < 0.25 }, "\(flat.fits)")
        // The gate is what makes the half-flat chart right (E-CA-3 §4.2: the sky's noise-pinned zeros pull the fit down).
        let half = try #require(lab.cases["halfFlat"])
        let gated = try Self.measure(ADR131Chart(red: half.red, blue: half.blue, halfFlat: true))
        var ungated = AutoCAConstants()
        ungated.structureGate = 0
        let wrong = AutoCAEstimator.estimate(measurements: gated.measurements, sourceWidth: 6000, sourceHeight: 4000, constants: ungated)
        let error = Self.truthError(wrong.resolution, red: true, truth: half.red, rows: [0.7, 0.9])
        #expect(error > 0.05, "without the gate the content-region error is \(error) px")
    }

    @Test("Channels are accepted on their own; the guard (content tiles only) refuses a field that makes a quadrant worse")
    func perChannelAndGuard() throws {
        let h = ADR131Chart.halfDiagonal
        func shift(_ x: Double, _ y: Double, _ p: [Double], noise k: Int) -> AutoCAVectorShift {
            let d = ADR131Chart.field(p, x, y)
            return AutoCAVectorShift(dx: d.dx + 0.01 * sin(Double(k) * 1.7), dy: d.dy + 0.01 * cos(Double(k) * 2.3), x: x, y: y, selectedPixels: 100,
                                     minimumEigenvalue: 1, alignedResidual: 0, confident: true)
        }
        let rects = AutoCAEstimator.gridTileRects(sourceWidth: 6000, sourceHeight: 4000)
        let truth = [3e-4, 0, 0.2, -0.1]
        // Red measured everywhere; blue nowhere (no confident tile): red alone is corrected, blue stores 0.
        let redOnly = rects.enumerated().map { k, r in
            AutoCATileMeasurement(structureRatio: 0.6, red: shift(Double(r.x) + 104, Double(r.y) + 104, truth, noise: k), blue: nil)
        }
        let one = AutoCAEstimator.estimate(measurements: redOnly, sourceWidth: 6000, sourceHeight: 4000)
        #expect(one.resolution.status == .estimated && one.red.corrects && one.blue.status == .skippedLowEdges)
        #expect(one.resolution.c1B == 0 && one.resolution.txB == 0 && abs(one.resolution.txR - 0.2) < 0.01 && abs(one.resolution.c1R - 3e-4) < 1e-5)
        // Gated-out tiles never count: the same measurements below the gate are skipped.
        let sky = redOnly.map { AutoCATileMeasurement(structureRatio: 0.1, red: $0.red, blue: nil) }
        #expect(AutoCAEstimator.estimate(measurements: sky, sourceWidth: 6000, sourceHeight: 4000).resolution.status == .skippedLowEdges)
        // The top-left quadrant's content tiles measure 0 while the rest (each measured three times, so the zeros are
        // a tenth of the rows) carry a large radial field: the Huber fit follows the majority and is accepted, the
        // top-left gets worse by far more than 0.05 px at every scale, and nothing is applied.
        let strong = [1.2e-3, 0, 0, 0]
        #expect(h * 1.2e-3 > 4, "about 4.3 px at the corner")
        let mixed = rects.enumerated().flatMap { k, r -> [AutoCATileMeasurement] in
            let x = Double(r.x) + 104, y = Double(r.y) + 104
            let topLeft = x < 3000 && y < 2000
            return (0..<(topLeft ? 1 : 3)).map { copy in
                let s = shift(x, y, topLeft ? [0, 0, 0, 0] : strong, noise: 3 * k + copy)
                return AutoCATileMeasurement(structureRatio: 0.6, red: s, blue: s)
            }
        }
        let refused = AutoCAEstimator.estimate(measurements: mixed, sourceWidth: 6000, sourceHeight: 4000)
        #expect(refused.red.status == .estimated && refused.red.corrects, "the fit itself is accepted: \(refused.fits)")
        #expect(refused.guardScale == 0 && refused.resolution.status == .rejectedResidual && !refused.resolution.rendersCorrection,
                "\(refused.fits) guard \(String(describing: refused.guardScale))")
        // The same top-left tiles below the gate are not judged (featureless): the field is applied in full.
        let skyCorner = mixed.map { m -> AutoCATileMeasurement in
            guard let s = m.red, s.x < 3000, s.y < 2000 else { return m }
            return AutoCATileMeasurement(structureRatio: 0.1, red: s, blue: s)
        }
        let applied = AutoCAEstimator.estimate(measurements: skyCorner, sourceWidth: 6000, sourceHeight: 4000)
        #expect(applied.guardScale == 1 && applied.resolution.rendersCorrection, "\(applied.fits)")
    }

    @Test("Determinism: the same tiles give the same numbers twice; cancellation between tiles is typed")
    func determinism() throws {
        let chart = ADR131Chart(red: [2e-4, 1e-4, 0.3, -0.2], blue: [-2e-4, 0, -0.25, 0.35])
        let rects = Array(AutoCAEstimator.gridTileRects(sourceWidth: 6000, sourceHeight: 4000).prefix(24))
        let tiles = rects.map(chart.tile)
        let first = try AutoCAEstimator.estimate(tiles: tiles, sourceWidth: 6000, sourceHeight: 4000)
        let second = try AutoCAEstimator.estimate(tiles: tiles, sourceWidth: 6000, sourceHeight: 4000)
        #expect(first == second)
        #expect(throws: PhotoError.self) {
            _ = try AutoCAEstimator.estimate(tiles: tiles, sourceWidth: 6000, sourceHeight: 4000, isCancelled: { true })
        }
    }

    // MARK: The kernel (mode 8 with translation)

    @Test("Hook 5 mode 8 with a translation in float32 stays within 2e-3 px of the Float64 map; a v1 estimate leaves the slots 0")
    func kernelTranslation() throws {
        let width = 6960, height = 4640
        let estimate = try CAAutoResolution(status: .estimated, c1R: 0.0019, c3R: -0.0012, c1B: -0.0016, c3B: 0.0018, txR: 0.83, tyR: -0.41,
                                            txB: -0.58, tyB: 0.97)
        let plan = GeometryPlan(crop: .identity, lens: LensCorrectionValues(caAuto: CAAutoValues(enabled: true, resolved: estimate)), sourceWidth: width,
                                sourceHeight: height)
        // At a fit-scale surface the translation slots hold t in surface px (t · surface / source).
        let quarter = GeometryKernelUniforms(
            affine: plan.affine(surfaceWidth: 1740, surfaceHeight: 1160), anchor: GeometryPoint(x: 870, y: 580), outputHeight: 1160, surfaceWidth: 1740,
            surfaceHeight: 1160, imageOriginX: 0, imageOriginY: 0, imageHeight: 1160, opaque: false
        ).withLens(plan: plan, surfaceWidth: 1740, surfaceHeight: 1160)
        #expect(abs(Double(quarter.lens[26]) + Double(quarter.lensLow[26]) - 0.83 * 0.25) < 1e-12
            && abs(Double(quarter.lens[29]) + Double(quarter.lensLow[29]) - 0.97 * 0.25) < 1e-12)
        for scale in [1.0] {
            let sw = Int((Double(width) * scale).rounded()), sh = Int((Double(height) * scale).rounded())
            let affine = plan.affine(surfaceWidth: sw, surfaceHeight: sh)
            let anchor = GeometryPoint(x: Double(sw / 2), y: Double(sh / 2))
            let uniforms = GeometryKernelUniforms(
                affine: affine, anchor: anchor, outputHeight: sh, surfaceWidth: sw, surfaceHeight: sh, imageOriginX: 0, imageOriginY: 0,
                imageHeight: sh, opaque: false
            ).withLens(plan: plan, surfaceWidth: sw, surfaceHeight: sh)
            #expect(uniforms.lens[26] != 0 && uniforms.lens[29] != 0, "the translation slots carry the estimate")
            let sx = Double(sw) / Double(width), sy = Double(sh) / Double(height)
            var worst = 0.0
            for (fx, fy) in [(0.0, 0.0), (1.0, 0.0), (0.5, 0.5), (0.33, 1.0), (0.9, 0.2), (1.0, 1.0)] {
                let qx = (Double(sw) - 1) * fx + 0.5, qy = (Double(sh) - 1) * fy + 0.5
                let sample = uniforms.kernelSample(outputX: Float(qx), outputY: Float(qy))
                let u = (x: Float(sample.tapX - uniforms.anchor[2]) + sample.fx, y: Float(sample.tapY - uniforms.anchor[3]) + sample.fy)
                let offsets = uniforms.lensOffsets(u: u)
                let green = plan.sourcePoint(output: GeometryPoint(x: qx / sx, y: qy / sy))
                let channels = plan.hooks.channelPoints(green: green)
                func position(_ o: (x: Float, y: Float)) -> GeometryPoint {
                    GeometryPoint(x: (Double(uniforms.anchor[2]) + Double(o.x) + 0.5) / sx, y: (Double(uniforms.anchor[3]) + Double(o.y) + 0.5) / sy)
                }
                for (mine, truth) in [(position(offsets.green), channels.green), (position(offsets.red), channels.red), (position(offsets.blue), channels.blue)] {
                    worst = max(worst, abs(mine.x - truth.x) * sx, abs(mine.y - truth.y) * sy)
                }
            }
            #expect(worst <= 2e-3, "scale \(scale): worst \(worst) surface px")
        }
        // A v1 estimate (no translation) leaves the four slots 0, so the kernel runs v1's statements unchanged.
        let v1 = try CAAutoResolution(status: .estimated, c1R: 0.0019, c3R: -0.0012, c1B: -0.0016, c3B: 0.0018, version: 1)
        let v1Plan = GeometryPlan(crop: .identity, lens: LensCorrectionValues(caAuto: CAAutoValues(enabled: true, resolved: v1)), sourceWidth: width,
                                  sourceHeight: height)
        let v1Uniforms = GeometryKernelUniforms(
            affine: v1Plan.affine(surfaceWidth: width, surfaceHeight: height), anchor: GeometryPoint(x: 3480, y: 2320), outputHeight: height,
            surfaceWidth: width, surfaceHeight: height, imageOriginX: 0, imageOriginY: 0, imageHeight: height, opaque: false
        ).withLens(plan: v1Plan, surfaceWidth: width, surfaceHeight: height)
        #expect(Array(v1Uniforms.lens[26...29]) == [0, 0, 0, 0] && Array(v1Uniforms.lensLow[26...29]) == [0, 0, 0, 0])
        // The same coefficients stored as a v2 result without translation give the same uniforms (one map).
        let v2NoShift = try CAAutoResolution(status: .estimated, c1R: 0.0019, c3R: -0.0012, c1B: -0.0016, c3B: 0.0018)
        let v2Plan = GeometryPlan(crop: .identity, lens: LensCorrectionValues(caAuto: CAAutoValues(enabled: true, resolved: v2NoShift)), sourceWidth: width,
                                  sourceHeight: height)
        let v2Uniforms = GeometryKernelUniforms(
            affine: v2Plan.affine(surfaceWidth: width, surfaceHeight: height), anchor: GeometryPoint(x: 3480, y: 2320), outputHeight: height,
            surfaceWidth: width, surfaceHeight: height, imageOriginX: 0, imageOriginY: 0, imageHeight: height, opaque: false
        ).withLens(plan: v2Plan, surfaceWidth: width, surfaceHeight: height)
        #expect(v1Uniforms.lens == v2Uniforms.lens && v1Uniforms.lensLow == v2Uniforms.lensLow)
    }

    // MARK: The analysis cache keeps the versions apart

    @Test("Cache keys: v1 estimates keep their 1.1 files; v2 estimates (with translations) use 2.2; latest() is per version")
    func cacheVersions() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "adr131-cache-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try SHA256Digest(bytes: [UInt8](repeating: 3, count: 32))
        let config = try SHA256Digest(bytes: [UInt8](repeating: 5, count: 32))
        let v1Key = AutoCAEstimateKey(sourceHash: source, configHash: config, arm: .ringTiles, algorithmVersion: 1)
        let v2Key = AutoCAEstimateKey(sourceHash: source, configHash: config, arm: .ringTiles)
        #expect(v1Key.constantsVersion == 1 && v2Key.algorithmVersion == 2 && v2Key.constantsVersion == 2)
        #expect(v1Key.fileName.hasSuffix("-ringTiles-v1.1.json") && v2Key.fileName.hasSuffix("-ringTiles-v2.2.json"))
        let v1 = AutoCAEstimate(resolution: try CAAutoResolution(status: .estimated, c1R: 0.0003, version: 1), arm: .ringTiles, confidentTiles: [40, 40],
                                residualRMS: [0.05, 0.05], milliseconds: 10)
        let v2 = AutoCAEstimate(resolution: try CAAutoResolution(status: .estimated, c1R: 0.0003, txR: 0.12, tyB: -0.4), arm: .ringTiles,
                                confidentTiles: [70, 66], residualRMS: [0.03, 0.04], milliseconds: 12)
        let store = AutoCAEstimateStore(directory: folder)
        store.insert(v1, for: v1Key)
        store.insert(v2, for: v2Key)
        let relaunched = AutoCAEstimateStore(directory: folder)
        #expect(relaunched.lookup(v1Key) == v1 && relaunched.lookup(v2Key) == v2)
        #expect(store.latest(sourceHash: source, arm: .ringTiles, version: 1) == v1 && store.latest(sourceHash: source, arm: .ringTiles) == v2)
        // A v1 file holds no translation keys (byte-compatible with files written before v2); a v2 file holds all four.
        let v1Text = try String(contentsOf: folder.appending(path: v1Key.fileName), encoding: .utf8)
        let v2Text = try String(contentsOf: folder.appending(path: v2Key.fileName), encoding: .utf8)
        #expect(!v1Text.contains("txR") && v2Text.contains("\"txR\":0.12") && v2Text.contains("\"tyB\":-0.4"))
        // A v2 record without translations (damaged or foreign) is refused and removed.
        try Data(v1Text.replacingOccurrences(of: "\"algorithmVersion\":1", with: "\"algorithmVersion\":2")
            .replacingOccurrences(of: "\"constantsVersion\":1", with: "\"constantsVersion\":2").utf8).write(to: folder.appending(path: v2Key.fileName))
        #expect(AutoCAEstimateStore(directory: folder).lookup(v2Key) == nil)
    }
}
