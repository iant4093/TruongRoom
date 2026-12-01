import CoreImage
import Foundation
import Metal
import Testing
import PhotoContracts
import PhotoDomain
@_spi(Testing) @testable import PhotoImaging

let s11Evidence: URL? = ProcessInfo.processInfo.environment["TR_S11_EVIDENCE"].flatMap {
    $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true)
}

/// Writes a JSON evidence file when `--s11-evidence` was given.
func writeS11Evidence(_ name: String, _ object: Any) {
    guard let s11Evidence, JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return }
    try? FileManager.default.createDirectory(at: s11Evidence, withIntermediateDirectories: true)
    try? data.write(to: s11Evidence.appending(path: name))
}

/// The independent S11 oracle (Tests/IndependentVerifier/s11_curve.py): standard-library Python,
/// Float64, no code shared with PhotoDomain or PhotoImaging; run in its own process.
enum S11Oracle {
    static let script = repositoryRoot.appending(path: "Tests/IndependentVerifier/s11_curve.py").path(percentEncoded: false)

    static func call(_ arguments: [String], spec: [String: Any]? = nil) throws -> [String: Any] {
        var all = [script] + arguments
        var specURL: URL?
        if let spec {
            let url = FileManager.default.temporaryDirectory.appending(path: "s11-spec-\(UUID().uuidString).json")
            try JSONSerialization.data(withJSONObject: spec).write(to: url)
            all.append(url.path(percentEncoded: false))
            specURL = url
        }
        defer { if let specURL { try? FileManager.default.removeItem(at: specURL) } }
        let result = try S09Oracle.run("/usr/bin/python3", all)
        guard result.status == 0, let object = try JSONSerialization.jsonObject(with: result.stdout) as? [String: Any] else {
            throw S09Oracle.Unavailable(description: "s11_curve.py \(arguments) exit \(result.status): \(result.stderr.suffix(400))")
        }
        return object
    }

    static func doubles(_ value: Any?) -> [Double] { (value as? [NSNumber])?.map(\.doubleValue) ?? [] }
}

/// OP-CURVE-PARAM-1 and OP-CURVE-1 (S11): TR-C, the point curves and the parametric curve
/// against the operator sheet's printed values and the independent oracle (FIX), the build-time
/// monotonicity and range facts (MONO), neutral invariance (NEUT), the 16,384-sample tables
/// against the Float64 curves (T-LUT, CPU and GPU), identity (T-ID), the graph node, bands
/// (T-TILE), the bounded table cache and the engine's frames and stage sample.
@Suite("S11 imaging: TR-C, Hermite and parametric curves (FIX, MONO, NEUT, T-LUT, T-ID, T-TILE), the table cache, the engine", .serialized)
struct S11CurveOperatorTests {
    static func knots(_ pairs: [(Int, Int)]) -> [CurveKnot] { pairs.map { CurveKnot(x: $0.0, y: $0.1) } }
    static let k2 = knots([(0, 0), (64, 40), (192, 215), (255, 255)])
    static let k3 = knots([(0, 255), (255, 0)])
    static let k4 = knots([(0, 0), (128, 255), (255, 0)])
    static let k5 = knots([(0, 10), (40, 36), (128, 130), (200, 212), (255, 245)])
    static let x1 = knots([(0, 0), (127, 0), (128, 255), (255, 255)])
    static let redS = knots([(0, 0), (70, 58), (190, 204), (255, 255)])
    static let green = knots([(0, 4), (128, 124), (255, 250)])
    static let blue = knots([(0, 12), (96, 100), (200, 196), (255, 240)])

    static func curve(_ knots: [CurveKnot]) throws -> PointCurve { try #require(PointCurve(knots)) }

    static func values(master: [CurveKnot] = ToneCurveValues.identityKnots, red: [CurveKnot] = ToneCurveValues.identityKnots,
                       green: [CurveKnot] = ToneCurveValues.identityKnots, blue: [CurveKnot] = ToneCurveValues.identityKnots,
                       regions: [Int] = [0, 0, 0, 0], splits: [Int] = [25, 50, 75]) throws -> ToneCurveValues {
        try ToneCurveValues(master: master, red: red, green: green, blue: blue,
                            parametric: try ParametricCurveValues(shadows: regions[0], darks: regions[1], lights: regions[2],
                                                                  highlights: regions[3], splits: splits),
                            // OP-CURVE-1 is version 1: stated since ADR-140 P5 (new curves record version 2, V5-PC, whose own
                            // suites are ADR140ToneCurveV2*).
                            version: 1)
    }

    /// The largest |table(x) − f(x)| over every sample and `subdivisions` points inside each interval of [lower, upper].
    static func tableError(_ table: CurveLUT, _ function: (Double) -> Double, subdivisions: Int = 7, lower: Double = 0,
                           upper: Double = 1) -> (error: Double, at: Double) {
        let last = Double(table.samples.count - 1)
        var worst = 0.0, at = 0.0
        let first = Int((lower * last).rounded(.down)), end = Int((upper * last).rounded(.up))
        for index in max(0, first)..<min(table.samples.count - 1, end) {
            for step in 0...subdivisions {
                let x = Float((Double(index) + Double(step) / Double(subdivisions + 1)) / last)
                let error = abs(Double(table(x)) - function(Double(x)))
                if error > worst {
                    worst = error
                    at = Double(x)
                }
            }
        }
        return (worst, at)
    }

    /// The shared stages as the GPU computes them (the analytic Float32 parametric curve, then the
    /// master table) against the Float64 `master(parametric(x))` at the same Float32 x: `subdivisions`
    /// points inside each table interval, or, with `jitter`, one random point per interval.
    static func firstStageError(_ values: ToneCurveValues, cache: CurveLUTCache, subdivisions: Int = 7,
                                jitter: UInt64? = nil, lower: Double = 0, upper: Double = 1) -> (error: Double, at: Double) {
        let curve = ToneCurveOperator(values)
        let tables = curve.tables(cache: cache)
        let parameters = curve.kernelParameters(tables)
        var rng = S10Random(state: jitter ?? 0)
        let last = Double(CurveLUT.sampleCount - 1)
        let points = jitter == nil ? subdivisions + 1 : 1
        let first = max(0, Int((lower * last).rounded(.down))), end = min(CurveLUT.sampleCount - 1, Int((upper * last).rounded(.up)))
        var worst = 0.0, at = 0.0
        for index in first..<end {
            for step in 0..<points {
                let offset = jitter == nil ? Double(step) / Double(points) : rng.unit()
                let x = Float((Double(index) + offset) / last)
                let got = curve.masterStageThroughTables(x, tables: tables, parameters: parameters)
                let error = abs(Double(got) - curve.function.masterStage(Double(x)))
                if error > worst {
                    worst = error
                    at = Double(x)
                }
            }
        }
        return (worst, at)
    }

    /// The parametric fixtures of the sheet (2.2) and the extremes: (shadows, darks, lights, highlights), splits.
    static let parametricFixtures: [([Int], [Int])] = [
        ([100, 0, 0, 0], [25, 50, 75]), ([0, 0, 0, -100], [25, 50, 75]), ([30, -20, 10, 40], [25, 50, 75]),
        ([-100, -100, 100, -100], [25, 50, 75]), ([100, -100, 100, -100], [10, 15, 20]), ([-100, 100, -100, 100], [1, 2, 3]),
        ([100, 100, 100, 100], [97, 98, 99]),
    ]

    // MARK: FIX — TR-C (operator sheet 0.5)

    @Test("TR-C: k = 12.919990891366 so the pieces meet at 0.040449907483; the toe and the power branch continue; round trip")
    func transfer() {
        #expect(abs(TransferTRC.toeSlope - 12.919990891366) <= 5e-13 && abs(TransferTRC.breakEncoded - 0.040449907483) <= 5e-13)
        #expect(abs(TransferTRC.toeSlope * TransferTRC.breakLinear - TransferTRC.breakEncoded) <= 1e-17, "the pieces meet exactly")
        #expect(12.92 * TransferTRC.breakLinear > TransferTRC.breakEncoded, "the standard 12.92 would fold")
        #expect(TransferTRC.encode(0) == 0 && abs(TransferTRC.encode(1) - 1) <= 1e-15)
        #expect(TransferTRC.encode(-0.01) == -0.01 * TransferTRC.toeSlope && TransferTRC.decode(-0.1) == -0.1 / TransferTRC.toeSlope)
        #expect(TransferTRC.encode(4) > 1.5 && abs(TransferTRC.decode(TransferTRC.encode(4)) - 4) <= 1e-14, "headroom continues the power branch")
        var worst = 0.0
        var previous = TransferTRC.encode(-0.2)
        var folds = 0
        for step in 1...14000 {
            let v = -0.2 + Double(step) * 1e-4
            let e = TransferTRC.encode(v)
            if e <= previous { folds += 1 }
            previous = e
            worst = max(worst, abs(TransferTRC.decode(e) - v) / max(abs(v), 1e-6))
        }
        #expect(folds == 0 && worst <= 5e-15, "strictly increasing; relative round-trip error \(worst)")
        let weights = TransferTRC.luminanceWeights
        #expect(weights.red == 0.2627 && weights.green == 0.6780 && weights.blue == 0.0593)
    }

    // MARK: FIX — point curves (operator sheet 2.1)

    @Test("FIX K1–K5: tangents and values at the sheet's points (Float64, within 5e-10 of the nine printed digits)")
    func pointCurveFixtures() throws {
        // K1: the identity has no node.
        let identityValues = try Self.values()
        #expect(identityValues.isRenderIdentity && DevelopGraph.nodes(DevelopValues(toneCurve: identityValues)).isEmpty)
        let k2 = try Self.curve(Self.k2)
        for (got, expected) in zip(k2.tangents, [0.625, 0.99609375, 1.001054067, 0.634920635]) { #expect(abs(got - expected) <= 5e-10) }
        for (x, expected) in [(0.25, 0.155889019), (0.5, 0.496646660), (0.75, 0.840174038), (-0.1, -0.0625), (1.25, 1.158730159)] {
            #expect(abs(k2(x) - expected) <= 5e-10, "K2 f(\(x)) = \(k2(x))")
        }
        let k3 = try Self.curve(Self.k3)
        for x in [0.0, 0.1, 0.5, 0.9, 1.0] { #expect(abs(k3(x) - (1 - x)) <= 1e-15, "K3 f(\(x))") }
        #expect(abs(k3(1.25) + 0.25) <= 1e-15)
        let k4 = try Self.curve(Self.k4)
        #expect(k4.tangents[1] == 0, "tangent 0 at the peak")
        for (x, expected) in [(0.25, 0.622556694), (0.5, 0.999969542), (0.75, 0.627458685)] {
            #expect(abs(k4(x) - expected) <= 5e-10, "K4 f(\(x)) = \(k4(x))")
        }
        #expect((0...4000).allSatisfy { k4(Double($0) / 4000) <= 1 }, "never above 1")
        let k5 = try Self.curve(Self.k5)
        for (x, expected) in [(0.0, 0.039215686), (0.5, 0.507638596), (1.0, 0.960784314), (-0.1, -0.025784314)] {
            #expect(abs(k5(x) - expected) <= 5e-10, "K5 f(\(x)) = \(k5(x))")
        }
        #expect(k5.startValue == 10.0 / 255 && k5.endValue == 245.0 / 255 && k5.startSlope == k5.tangents[0] && k5.endSlope == k5.tangents[4])
        // The identity list is the identity function.
        let identity = PointCurve.identity
        for x in [-0.5, 0.0, 0.3, 1.0, 2.0] { #expect(abs(identity(x) - x) <= 1e-15) }
        writeS11Evidence("FIX-point-curves.json", [
            "K2": [k2(0.25), k2(0.5), k2(0.75), k2(-0.1), k2(1.25)], "K3": [k3(1.25)], "K4": [k4(0.25), k4(0.5), k4(0.75)],
            "K5": [k5(0), k5(0.5), k5(1), k5(-0.1)], "tolerance": 5e-10,
        ])
    }

    @Test("FIX parametric (defaults 25/50/75): Shadows +100, Highlights −100, the mixed set; the ends are exact; identity outside [0, 1]")
    func parametricFixtures() throws {
        func curve(_ regions: [Int], splits: [Int] = [25, 50, 75]) throws -> ParametricCurve {
            ParametricCurve(try ParametricCurveValues(shadows: regions[0], darks: regions[1], lights: regions[2], highlights: regions[3], splits: splits))
        }
        let shadows = try curve([100, 0, 0, 0])
        for (x, expected) in [(0.125, 0.167524211), (0.1875, 0.244198948), (0.25, 0.292524211), (0.5, 0.5)] {
            #expect(abs(shadows(x) - expected) <= 5e-10, "Shadows +100 y(\(x)) = \(shadows(x))")
        }
        let highlights = try curve([0, 0, 0, -100])
        for (x, expected) in [(0.75, 0.707475789), (0.875, 0.832475789)] { #expect(abs(highlights(x) - expected) <= 5e-10) }
        let mixed = try curve([30, -20, 10, 40])
        #expect(abs(mixed(0.5) - 0.49622007) <= 5e-9 && abs(mixed(0.875) - 0.892009685) <= 5e-10)
        let darks = try curve([0, 100, 0, 0])
        #expect(abs(shadows(0.1875) - 0.1875 - 0.0567) <= 5e-5 && abs(darks(0.375) - 0.375 - 0.0756) <= 5e-5, "peak lifts")
        for regions in [[100, 100, 100, 100], [-100, -100, -100, -100], [30, -20, 10, 40]] {
            for splits in [[25, 50, 75], [1, 2, 3], [97, 98, 99]] {
                let c = try curve(regions, splits: splits)
                #expect(c(0) == 0 && c(1) == 1 && c(-0.3) == -0.3 && c(1.7) == 1.7 && c.slope(at: -1) == 1 && c.slope(at: 2) == 1)
            }
        }
        let flat = try curve([0, 0, 0, 0])
        #expect(flat.isIdentity && !shadows.isIdentity && abs(ParametricCurve.kappa - 0.475 / Double.pi) <= 1e-18)
        // The regions (operator sheet 2.2).
        let regions = try curve([1, 1, 1, 1], splits: [20, 50, 80]).regions
        #expect(regions.map(\.lower) == [0, 0.1, 0.35, 0.65] && regions.map(\.upper) == [0.35, 0.65, 0.9, 1])
    }

    @Test("FIX against the independent oracle: tangents and values of 40 random curves and 24 parametric settings agree within 1e-12")
    func oracleAgreement() throws {
        var rng = S10Random(state: 0x5117_0002)
        var worst = 0.0
        let xs = (0...40).map { Double($0) / 40 * 1.4 - 0.2 }
        for index in 0..<40 {
            let count = 2 + Int(rng.next() % 9)
            var interior = Set<Int>()
            while interior.count < count - 2 { interior.insert(1 + Int(rng.next() % 254)) }
            let positions = [0] + interior.sorted() + [255]
            let knots = positions.map { CurveKnot(x: $0, y: Int(rng.next() % 256)) }
            let curve = try Self.curve(knots)
            let expected = try S11Oracle.call(["curve"], spec: ["knots": ToneCurveOperationElement.pairs(knots), "xs": xs])
            let tangents = S11Oracle.doubles(expected["tangents"]), values = S11Oracle.doubles(expected["values"])
            #expect(tangents.count == knots.count && values.count == xs.count, "case \(index)")
            for (got, want) in zip(curve.tangents, tangents) { worst = max(worst, abs(got - want)) }
            for (x, want) in zip(xs, values) { worst = max(worst, abs(curve(x) - want)) }
        }
        #expect(worst <= 1e-12, "point curves: worst \(worst)")
        var parametricWorst = 0.0
        for regions in [[100, 0, 0, 0], [0, -100, 0, 0], [0, 0, 100, 0], [0, 0, 0, -100], [30, -20, 10, 40], [-100, 100, -100, 100]] {
            for splits in [[25, 50, 75], [1, 2, 3], [10, 15, 20], [5, 90, 95]] {
                let curve = ParametricCurve(try ParametricCurveValues(shadows: regions[0], darks: regions[1], lights: regions[2], highlights: regions[3],
                                                                      splits: splits))
                let expected = try S11Oracle.call(["curve"], spec: ["parametric": regions, "splits": splits, "xs": xs])
                for (x, want) in zip(xs, S11Oracle.doubles(expected["values"])) { parametricWorst = max(parametricWorst, abs(curve(x) - want)) }
                for (x, want) in zip(xs, S11Oracle.doubles(expected["slopes"])) { parametricWorst = max(parametricWorst, abs(curve.slope(at: x) - want)) }
            }
        }
        #expect(parametricWorst <= 1e-12, "parametric: worst \(parametricWorst)")
        // The oracle reproduces the sheet's printed values itself.
        let selftest = try S11Oracle.call(["selftest"])
        #expect(selftest["result"] as? String == "PASS", "s11_curve.py selftest")
        writeS11Evidence("FIX-oracle.json", ["pointCurveWorst": worst, "parametricWorst": parametricWorst, "tolerance": 1e-12])
    }

    @Test("FIX pixels: the operator against the oracle on 200 random extended pixels and 6 settings (Float64, relative 1e-12)")
    func pixelOracle() throws {
        var rng = S10Random(state: 0x5117_0003)
        let settings: [ToneCurveValues] = [
            try Self.values(master: Self.k5), try Self.values(red: Self.redS, green: Self.green, blue: Self.blue),
            try Self.values(master: Self.k2, blue: Self.blue, regions: [0, -20, 0, 0]), try Self.values(regions: [30, -20, 10, 40]),
            try Self.values(master: Self.k3, red: Self.k4), try Self.values(master: Self.x1, regions: [0, -100, 100, 0]),
        ]
        var worst = 0.0
        for (index, values) in settings.enumerated() {
            let pixels = (0..<200).map { _ in [rng.unit() * 1.6 - 0.2, rng.unit() * 1.6 - 0.2, rng.unit() * 4] }
            let cases: [[String: Any]] = pixels.enumerated().map { offset, rgb in
                ["name": "\(offset)", "rgb": rgb, "master": ToneCurveOperationElement.pairs(values.master),
                 "red": ToneCurveOperationElement.pairs(values.red), "green": ToneCurveOperationElement.pairs(values.green),
                 "blue": ToneCurveOperationElement.pairs(values.blue),
                 "parametric": [values.parametric.shadows, values.parametric.darks, values.parametric.lights, values.parametric.highlights],
                 "splits": values.parametric.splits]
            }
            let expected = try S11Oracle.call(["math"], spec: ["cases": cases])
            let results = try #require(expected["cases"] as? [[String: Any]])
            let curve = ToneCurveOperator(values)
            for (rgb, result) in zip(pixels, results) {
                let got = curve.apply(Oklab.Vector(rgb[0], rgb[1], rgb[2]))
                let want = S11Oracle.doubles(result["rgb"])
                for channel in 0..<3 {
                    worst = max(worst, abs(got[channel] - want[channel]) / max(1, abs(want[channel])))
                }
            }
            #expect(worst <= 1e-12, "setting \(index): \(worst)")
        }
        writeS11Evidence("FIX-pixels.json", ["worstRelative": worst, "settings": settings.count, "pixels": 200])
    }

    // MARK: MONO (build-time facts, never runtime rejections)

    @Test("MONO: the parametric curve's slope is ≥ 0.05 over 7 split sets × 5⁴ values; the oracle's grid agrees")
    func parametricMonotone() throws {
        let splitSets = [[25, 50, 75], [1, 2, 3], [97, 98, 99], [1, 50, 99], [10, 15, 20], [40, 50, 60], [5, 90, 95]]
        let steps = [-100, -50, 0, 50, 100]
        var least = Double.infinity, greatest = -Double.infinity
        for splits in splitSets {
            for a in steps { for b in steps { for c in steps { for d in steps {
                let curve = ParametricCurve(try ParametricCurveValues(shadows: a, darks: b, lights: c, highlights: d, splits: splits))
                for step in 1..<2000 {
                    let slope = curve.slope(at: Double(step) / 2000)
                    least = min(least, slope)
                    greatest = max(greatest, slope)
                }
            } } } }
        }
        #expect(least >= 0.05 - 1e-12 && greatest <= 1.95 + 1e-12, "least \(least), greatest \(greatest)")
        let grid = try S11Oracle.call(["grid"])
        let oracleLeast = ((grid["parametricMinimumSlope"] as? [String: Any])?["slope"] as? NSNumber)?.doubleValue ?? -1
        #expect(abs(oracleLeast - least) <= 1e-9, "the oracle's least slope \(oracleLeast)")
        #expect((grid["monotoneViolations"] as? NSNumber)?.intValue == 0 && (grid["intervalRangeViolations"] as? NSNumber)?.intValue == 0)
        #expect((grid["transferFolds"] as? NSNumber)?.intValue == 0)
        writeS11Evidence("MONO-parametric.json", ["leastSlope": least, "greatestSlope": greatest, "combinations": splitSets.count * 625,
                                                  "oracle": grid])
    }

    @Test("MONO: 20,000 random monotone knot sets give monotone curves; 20,000 random knot sets stay within each interval's knots")
    func pointCurveMonotone() throws {
        var rng = S10Random(state: 0x5117_0004)
        func randomKnots(monotone: Bool) -> [CurveKnot] {
            let count = 2 + Int(rng.next() % 11)
            var interior = Set<Int>()
            while interior.count < count - 2 { interior.insert(1 + Int(rng.next() % 254)) }
            let xs = [0] + interior.sorted() + [255]
            var ys = xs.map { _ in Int(rng.next() % 256) }
            if monotone { ys.sort(); if rng.next() % 5 == 0 { ys.reverse() } }
            return zip(xs, ys).map { CurveKnot(x: $0, y: $1) }
        }
        var violations = 0, overshoots = 0
        for _ in 0..<20000 {
            let knots = randomKnots(monotone: true)
            let curve = try Self.curve(knots)
            let direction: Double = knots[knots.count - 1].y >= knots[0].y ? 1 : -1
            var previous = curve(0)
            for step in 1...96 {
                let value = curve(Double(step) / 96)
                if (value - previous) * direction < -1e-12 { violations += 1; break }
                previous = value
            }
        }
        for _ in 0..<20000 {
            let knots = randomKnots(monotone: false)
            let curve = try Self.curve(knots)
            var bad = false
            for (a, b) in zip(knots, knots.dropFirst()) {
                let lower = Double(min(a.y, b.y)) / 255, upper = Double(max(a.y, b.y)) / 255
                for step in 0...8 {
                    let value = curve((Double(a.x) + Double(b.x - a.x) * Double(step) / 8) / 255)
                    if value < lower - 1e-12 || value > upper + 1e-12 { bad = true }
                }
            }
            if bad { overshoots += 1 }
        }
        #expect(violations == 0 && overshoots == 0, "monotone violations \(violations), interval overshoots \(overshoots)")
        writeS11Evidence("MONO-point-curves.json", ["monotoneSets": 20000, "violations": violations, "randomSets": 20000, "overshoots": overshoots])
    }

    // MARK: NEUT

    @Test("NEUT: identity curves leave every pixel unchanged bit for bit; a master-only curve keeps grays gray")
    func neutral() throws {
        let identity = ToneCurveOperator(.identity)
        let splitsOnly = ToneCurveOperator(ToneCurveValues.identity.with(.midtoneSplit, 60))
        for rgb in [Oklab.Vector(0.18, 0.18, 0.18), Oklab.Vector(-0.02, 0.4, 3.5), Oklab.Vector(0, 0, 0), Oklab.Vector(1, 0.5, 0.25)] {
            #expect(identity.apply(rgb) == rgb && splitsOnly.apply(rgb) == rgb)
            #expect(identity.applyTables(SIMD3<Float>(Float(rgb.x), Float(rgb.y), Float(rgb.z)), tables: identity.tables())
                == SIMD3<Float>(Float(rgb.x), Float(rgb.y), Float(rgb.z)))
        }
        let master = ToneCurveOperator(try Self.values(master: Self.k5, regions: [30, -20, 10, 40]))
        var worst = 0.0
        for gray in [-0.01, 0.0005, 0.02, 0.18, 0.5, 1.0, 2.5] {
            let out = master.apply(Oklab.Vector(gray, gray, gray))
            worst = max(worst, max(abs(out.x - out.y), abs(out.y - out.z)))
        }
        #expect(worst == 0, "the same function on three equal channels")
        // A channel whose stages are all identity is untouched while the others change.
        let redOnly = ToneCurveOperator(try Self.values(red: Self.redS))
        let changed = redOnly.apply(Oklab.Vector(0.3, 0.2, 0.1))
        #expect(changed.y == 0.2 && changed.z == 0.1 && changed.x != 0.3)
    }

    // MARK: T-LUT (CPU: the kernel's Float32 arithmetic on the baked tables)

    @Test("T-LUT: 16,384 samples (never 4,096); every sheet curve and the one-unit step within 2e-4 of the Float64 curve")
    func tableBound() throws {
        #expect(CurveLUT.sampleCount == 16_384)
        var report: [[String: Any]] = []
        for (name, knots) in [("K2", Self.k2), ("K3", Self.k3), ("K4", Self.k4), ("K5", Self.k5), ("X1", Self.x1), ("red", Self.redS),
                              ("green", Self.green), ("blue", Self.blue)] {
            let curve = try Self.curve(knots)
            let table = CurveLUT(curve)
            #expect(table.samples.count == 16_384 && table.samples[0] == Float(curve(0)) && table.samples[16_383] == Float(curve(1)))
            let (error, at) = Self.tableError(table, { curve($0) })
            #expect(error <= 2e-4, "\(name): \(error) at \(at)")
            // Outside [0, 1] the extension is analytic.
            for x: Float in [-0.5, -0.01, 1.01, 2] {
                #expect(abs(Double(table(x)) - curve(Double(x))) <= 2e-6 * max(1, abs(curve(Double(x)))), "\(name) at \(x)")
            }
            report.append(["curve": name, "error": error, "at": at])
        }
        // Why not 4,096: knots one unit apart are 2.54e-3 away (operator sheet 2.1; lab E-CURVE).
        let step = try Self.curve(Self.x1)
        let coarse = Self.tableError(CurveLUT(step, count: 4096), { step($0) }).error
        #expect(coarse > 2e-3 && coarse < 3e-3, "4,096 samples: \(coarse)")
        let fine = Self.tableError(CurveLUT(step), { step($0) }).error
        #expect(fine > 1.6e-4 && fine <= 1.8e-4, "16,384 samples: \(fine)")
        // The oracle measures the same table independently.
        let oracle = try S11Oracle.call(["lut"], spec: ["master": ToneCurveOperationElement.pairs(Self.x1)])
        let oracleError = ((oracle["masterAlone"] as? [String: Any])?["error"] as? NSNumber)?.doubleValue ?? -1
        #expect(abs(oracleError - fine) <= 2e-6, "oracle \(oracleError) vs \(fine)")
        writeS11Evidence("T-LUT-sheet-curves.json", ["curves": report, "x1With4096": coarse, "x1With16384": fine, "bound": 2e-4])
    }

    @Test("T-LUT property: 300 random knot sets (2–12 knots, any y) within 2e-4")
    func tableProperty() throws {
        var rng = S10Random(state: 0x5117_0005)
        var worst = 0.0
        for _ in 0..<300 {
            let count = 2 + Int(rng.next() % 11)
            var interior = Set<Int>()
            while interior.count < count - 2 { interior.insert(1 + Int(rng.next() % 254)) }
            let knots = ([0] + interior.sorted() + [255]).map { CurveKnot(x: $0, y: Int(rng.next() % 256)) }
            let curve = try Self.curve(knots)
            worst = max(worst, Self.tableError(CurveLUT(curve), { curve($0) }, subdivisions: 3).error)
        }
        #expect(worst <= 2e-4, "random point curves: \(worst)")
        writeS11Evidence("T-LUT-property.json", ["randomPointCurves": 300, "worst": worst, "bound": 2e-4])
    }

    @Test("T-LUT first stage: the analytic parametric curve, then the master table, within 2e-4 for every sheet curve × every parametric fixture")
    func firstStageSheet() throws {
        let cache = CurveLUTCache(capacity: 8)
        var report: [[String: Any]] = []
        var worst = 0.0
        for (name, master) in [("identity", ToneCurveValues.identityKnots), ("K2", Self.k2), ("K3", Self.k3), ("K4", Self.k4), ("K5", Self.k5),
                               ("X1", Self.x1)] {
            for (regions, splits) in Self.parametricFixtures {
                let values = try Self.values(master: master, regions: regions, splits: splits)
                let (error, at) = Self.firstStageError(values, cache: cache)
                #expect(error <= 2e-4, "\(name) after \(regions) / \(splits): \(error) at \(at)")
                worst = max(worst, error)
                report.append(["master": name, "parametric": regions, "splits": splits, "error": error, "at": at])
            }
        }
        // The parametric curve alone (no table) is within about 10⁻⁷.
        let regionsOnly = Self.firstStageError(try Self.values(regions: [-100, 100, -100, 100], splits: [1, 2, 3]), cache: cache).error
        #expect(regionsOnly <= 1e-6, "the analytic Float32 parametric curve: \(regionsOnly)")
        writeS11Evidence("T-LUT-first-stage-sheet.json", ["combinations": report, "worst": worst, "bound": 2e-4])
    }

    @Test("T-LUT first stage: the steepened one-unit step (X1 under Darks −100 / Lights +100) holds 2e-4; the rejected single table did not")
    func firstStageCorner() throws {
        // A step one unit wide at 127/128 under the parametric curve's steepest setting at 0.5 (slope 1.95). Composed into
        // one table the step is 1.95× narrower in the table's input and the interpolation missed it by 6.70e-4. With the
        // parametric curve analytic the master table sees the step at its own width: 1.75e-4 plus ≈ 10⁻⁷ of Float32
        // arithmetic before the table, times the step's slope.
        let values = try Self.values(master: Self.x1, regions: [-100, -100, 100, -100])
        let (error, at) = Self.firstStageError(values, cache: CurveLUTCache(capacity: 4), subdivisions: 15, lower: 0.49, upper: 0.51)
        #expect(error <= 2e-4, "X1 after Darks −100 / Lights +100: \(error) at \(at)")
        let oracle = try S11Oracle.call(["lut"], spec: ["master": ToneCurveOperationElement.pairs(Self.x1), "parametric": [-100, -100, 100, -100]])
        func oracleError(_ key: String) -> Double { ((oracle[key] as? [String: Any])?["error"] as? NSNumber)?.doubleValue ?? -1 }
        #expect(oracleError("parametricThenMasterTable") <= 2e-4 && abs(oracleError("parametricThenMasterTable") - error) <= 5e-6,
                "the oracle measures the same stage independently: \(oracleError("parametricThenMasterTable")) vs \(error)")
        #expect(oracleError("composedTableRejected") > 6e-4, "why the parametric curve is not baked into the master table")
        writeS11Evidence("T-LUT-first-stage-corner.json", ["error": error, "at": at, "oracle": oracleError("parametricThenMasterTable"),
                                                           "rejectedSingleTable": oracleError("composedTableRejected"), "bound": 2e-4])
    }

    @Test("T-LUT first stage: 2,000 random master curves (10% one-unit steps) with random region values and splits within 2e-4")
    func firstStageRandom() throws {
        var rng = S10Random(state: 0x5117_000A)
        let cache = CurveLUTCache(capacity: 8)
        var worst = 0.0
        var worstCase: [String: Any] = [:]
        for index in 0..<2000 {
            let knots: [CurveKnot]
            if rng.next() % 10 == 0 {
                let x = 1 + Int(rng.next() % 253)
                knots = Self.knots([(0, 0), (x, 0), (x + 1, 255), (255, 255)])
            } else {
                let count = 2 + Int(rng.next() % 11)
                var interior = Set<Int>()
                while interior.count < count - 2 { interior.insert(1 + Int(rng.next() % 254)) }
                knots = ([0] + interior.sorted() + [255]).map { CurveKnot(x: $0, y: Int(rng.next() % 256)) }
            }
            var regions = (0..<4).map { _ -> Int in
                switch rng.next() % 4 {
                case 0: -100
                case 1: 100
                case 2: Int(rng.next() % 201) - 100
                default: 0
                }
            }
            if regions.allSatisfy({ $0 == 0 }) { regions[2] = 100 }
            var splitSet = Set<Int>()
            while splitSet.count < 3 { splitSet.insert(1 + Int(rng.next() % 99)) }
            let splits = splitSet.sorted()
            let values = try Self.values(master: knots, regions: regions, splits: splits)
            let (error, at) = Self.firstStageError(values, cache: cache, jitter: rng.next())
            if error > worst {
                worst = error
                worstCase = ["case": index, "master": ToneCurveOperationElement.pairs(knots), "parametric": regions, "splits": splits, "at": at]
            }
        }
        #expect(worst <= 2e-4, "random first stages: \(worst) \(worstCase)")
        writeS11Evidence("T-LUT-first-stage-random.json", ["curves": 2000, "worst": worst, "worstCase": worstCase, "bound": 2e-4])
    }

    @Test("Texels: hi + lo is each Float32 sample exactly; with lo stored as half it is within 1e-7 of the sample")
    func texels() throws {
        let table = CurveLUT(try Self.curve(Self.k5))
        let texels = table.texels()
        #expect(texels.count == 16_384 * 4)
        var worstHalf: Float = 0
        for index in stride(from: 0, to: 16_384, by: 7) {
            let hi = texels[index * 4], lo = texels[index * 4 + 1]
            #expect(hi + lo == table.samples[index] && Float(Float16(hi)) == hi && texels[index * 4 + 2] == 0 && texels[index * 4 + 3] == 1)
            worstHalf = max(worstHalf, abs(hi + Float(Float16(lo)) - table.samples[index]))
        }
        #expect(worstHalf <= 1e-7, "a half-float copy of the table: \(worstHalf)")
        let image = table.image()
        #expect(image.extent == CGRect(x: 0, y: 0, width: 16_384, height: 1))
        #expect(table.ends == [table.startValue, table.startSlope, table.endValue, table.endSlope])
    }

    // MARK: The table cache

    @Test("The table cache: keyed by the curve parameters, bounded, least recently used out; one knot drag bakes one table")
    func tableCache() throws {
        let cache = CurveLUTCache(capacity: 3)
        let first = cache.baked(CurveLUTKey(Self.k5))
        #expect(cache.statistics.bakes == 1 && cache.statistics.hits == 0 && cache.statistics.entries == 1)
        let again = cache.baked(CurveLUTKey(Self.k5))
        #expect(again.table == first.table && cache.statistics.hits == 1 && cache.statistics.bakes == 1, "equal knots, the same table")
        _ = cache.baked(CurveLUTKey(Self.k2))
        _ = cache.baked(CurveLUTKey(Self.k4))
        #expect(cache.statistics.entries == 3 && cache.statistics.bakes == 3)
        _ = cache.baked(CurveLUTKey(Self.k5))           // k5 becomes the most recent
        _ = cache.baked(CurveLUTKey(Self.redS))         // evicts the least recent: k2
        #expect(cache.statistics.entries == 3)
        let bakes = cache.statistics.bakes
        _ = cache.baked(CurveLUTKey(Self.k5))
        #expect(cache.statistics.bakes == bakes, "k5 stayed")
        _ = cache.baked(CurveLUTKey(Self.k2))
        #expect(cache.statistics.bakes == bakes + 1, "k2 was evicted and is baked again")
        cache.removeAll()
        #expect(cache.statistics.entries == 0)
        // The operator asks for four tables; a change of one curve bakes one table.
        let shared = CurveLUTCache(capacity: CurveLUTCache.capacity)
        let values = try Self.values(master: Self.k5, red: Self.redS, green: Self.green, blue: Self.blue)
        _ = ToneCurveOperator(values).tables(cache: shared)
        #expect(shared.statistics.bakes == 4)
        _ = ToneCurveOperator(values.with(.red, knots: Self.k2)).tables(cache: shared)
        #expect(shared.statistics.bakes == 5 && shared.statistics.hits == 3)
        // The parametric curve is no table: region values and splits bake nothing.
        _ = ToneCurveOperator(values.with(.red, knots: Self.k2).with(.shadows, 40).with(.midtoneSplit, 60)).tables(cache: shared)
        #expect(shared.statistics.bakes == 5 && shared.statistics.hits == 7)
        // The same knots on the master and on a channel are one table.
        _ = ToneCurveOperator(try Self.values(master: Self.green, green: Self.green)).tables(cache: shared)
        #expect(shared.statistics.bakes == 6, "green's table serves the master too; one identity table serves red and blue")
        #expect(CurveLUTCache.capacity == 16, "about 5 MB at most")
    }

    @Test("Kernel uniforms: the stage flags, each table's ends, the parametric regions and the transfer's constants from the one definition")
    func kernelParameters() throws {
        let values = try Self.values(master: Self.k5, blue: Self.blue)
        let curve = ToneCurveOperator(values)
        let cache = CurveLUTCache(capacity: 8)
        let p = curve.kernelParameters(curve.tables(cache: cache))
        #expect(p.stages == [1, 0, 0, 1])
        let k5 = try Self.curve(Self.k5)
        #expect(p.endsMaster == [Float(k5.startValue), Float(k5.startSlope), Float(k5.endValue), Float(k5.endSlope)])
        #expect(p.endsRed == [0, 1, 1, 1], "the identity table's ends")
        #expect(p.transferA == [Float(TransferTRC.toeSlope), Float(0.0031308), Float(TransferTRC.breakEncoded), 16_383])
        #expect(TransferTRC.scale == 1.055 && TransferTRC.offset == 0.055 && TransferTRC.gamma == 2.4)
        #expect(p.transferB == [Float(TransferTRC.scale), Float(TransferTRC.offset), Float(TransferTRC.gamma), Float(1 / TransferTRC.gamma)])
        #expect(p.regionAmount == [0, 0, 0, 0], "no region value: the parametric curve is no stage")
        // Region values alone: no table is read; the parametric curve's uniforms carry it.
        let regions = ToneCurveOperator(try Self.values(regions: [0, 0, 0, -50]))
        let r = regions.kernelParameters(regions.tables(cache: cache))
        #expect(r.stages == [0, 0, 0, 0] && regions.function.hasParametricStage && regions.function.touches(channel: 1))
        let parametric = ParametricCurve(try ParametricCurveValues(highlights: -50))
        #expect(r.regionLower == parametric.regions.map { Float($0.lower) } && r.regionUpper == parametric.regions.map { Float($0.upper) })
        #expect(r.regionFrequency == parametric.regions.map { Float(2 * Double.pi / $0.width) })
        #expect(r.regionAmount[0...2] == [0, 0, 0] && r.regionAmount[3] == Float(-0.5 * ParametricCurve.kappa * 0.375 * 0.5))
        // The Float32 parametric curve is the Float64 one to about 10⁻⁷, and the identity outside (0, 1).
        for x: Float in [0.3, 0.6, 0.7, 0.8, 0.9, 0.99] {
            #expect(abs(Double(ToneCurveOperator.parametric(x, r)) - parametric(Double(x))) <= 2e-7, "at \(x)")
        }
        #expect(ToneCurveOperator.parametric(-0.25, r) == -0.25 && ToneCurveOperator.parametric(1.5, r) == 1.5)
        // Moved splits alone: every amount 0, so the kernel never evaluates a region.
        let splits = ToneCurveOperator(ToneCurveValues.identity.with(.midtoneSplit, 60))
        #expect(splits.kernelParameters(splits.tables(cache: cache)).regionAmount == [0, 0, 0, 0] && !splits.function.touches(channel: 0))
        // The shader takes every number from these uniforms: no constant of the sheet is typed in it.
        let shader = try String(contentsOf: repositoryRoot.appending(path: "Packages/PhotoCore/Sources/PhotoImaging/Shaders/TRCurveKernels.ci.metal"),
                                encoding: .utf8)
        let code = shader.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        for literal in ["12.9", "0.0031", "0.0404", "1.055", "0.055", "2.4", "16383", "16384"] {
            #expect(!code.contains(literal), "\(literal) is typed in the shader instead of coming from the uniforms")
        }
    }

    // MARK: T-ID and the graph node

    /// A render request whose recipe hash depends on every value the graph renders (the S10
    /// helper's hash leaves the tone curve out, so two curves would share a frame identity).
    static func request(_ source: RawSourceHandle, _ values: DevelopValues) -> RenderRequest {
        let text = "\(values.exposure.hundredths)|\(values.basicTone)|\(values.presence)|\(values.colorMixer)|\(values.toneCurve)"
        return RenderRequest(
            variantID: VariantID(), generation: 1, source: source, values: values, recipeHash: TestDigester().sha256(of: Data(text.utf8)),
            quality: .fit, view: ViewTransform(zoom: .fit, center: .center, canvasPixelWidth: 640, canvasPixelHeight: 426), region: nil,
            diagnostic: .none, display: .sRGBFallback, inputTimestamp: nil
        )
    }

    /// dD/de, the slope of TR-C's inverse at an encoded value.
    static func decodeSlope(_ encoded: Double) -> Double {
        encoded <= TransferTRC.breakEncoded
            ? 1 / TransferTRC.toeSlope
            : TransferTRC.gamma / TransferTRC.scale * pow((encoded + TransferTRC.offset) / TransferTRC.scale, TransferTRC.gamma - 1)
    }

    @Test("T-ID: render identity has no node and returns the input object; the node sits between presence and the mixer; a missing kernel is an error")
    func identityAndNodes() throws {
        let curve = try Self.values(master: Self.k5)
        #expect(DevelopGraph.nodes(DevelopValues(toneCurve: curve)) == [.toneCurve(curve)])
        let presence = try PresenceValues(vibrance: 11), mixer = ColorMixerValues.identity.with(.saturation, .orange, -20)
        let all = DevelopValues(exposure: .clamping(hundredths: 37), basicTone: try BasicToneValues(contrast: 12), presence: presence,
                                colorMixer: mixer, toneCurve: curve)
        #expect(DevelopGraph.nodes(all) == [.exposure(hundredths: 37), .basicTone(try BasicToneValues(contrast: 12)), .presence(presence),
                                            .toneCurve(curve), .colorMixer(mixer)])
        #expect(DevelopGraph.compile(all)[GraphSlot.toneCurve.rawValue].node == .toneCurve(curve))
        // Recipe identity is not render identity: moved splits alone have no node.
        let splitsOnly = ToneCurveValues.identity.with(.midtoneSplit, 60)
        #expect(DevelopGraph.nodes(DevelopValues(toneCurve: splitsOnly)).isEmpty && !DevelopValues(toneCurve: splitsOnly).isIdentity)
        let input: [Float] = [0.02, 0.1, 0.3, 1, 1.4, 0.9, 0.2, 1, -0.125, 0, 2047, 1]
        let image = Pixels.image(input, width: 3, colorSpace: WorkingSpaces.linearRec2020)
        #expect(try DevelopGraph.apply(DevelopValues(toneCurve: splitsOnly), to: image) === image)
        #expect(try DevelopGraph.apply(DevelopValues(toneCurve: .identity), to: image) === image)
        // Without the kernel library a tone curve node is an error, never a skip.
        #expect(caughtPhotoError { _ = try DevelopGraph.apply(DevelopValues(toneCurve: curve), to: image, kernels: nil) }?.code == .resourceUnavailable)
        #expect(caughtPhotoError { try DevelopGraph.preflight(DevelopValues(toneCurve: curve), kernels: nil) }?.code == .resourceUnavailable)
        #expect(caughtPhotoError { try DevelopGraph.preflight(DevelopValues(toneCurve: splitsOnly), kernels: nil) } == nil)
        // `before:` the tone curve: its input has every earlier node and not the curve.
        #expect(try DevelopGraph.apply(DevelopValues(toneCurve: curve), to: image, kernels: nil, before: .toneCurve) === image)
        #expect(try DevelopGraph.apply(DevelopValues(colorMixer: mixer, toneCurve: curve), to: image, kernels: nil, before: .toneCurve) === image)
        #expect(PhotoImagingKernels.kernelVersion == 10, "ADR-144 P5 (after ADR-140 on ADR-143's 9, ADR-143's 8 and detailBand v2's 7)")
    }

    // MARK: T-LUT (GPU)

    /// `count` pixels over [−0.2, 1.4] per channel (log-uniform near black, so the toe is sampled), with neutrals.
    static func pixels(count: Int, seed: UInt64) -> [Float] {
        var rng = S10Random(state: seed)
        var rgba = [Float](repeating: 1, count: count * 4)
        for pixel in 0..<count {
            for channel in 0..<3 {
                let u = rng.unit()
                let value = pixel % 5 == 0 ? exp2(-14 * u) : (pixel % 7 == 0 ? -0.2 * u : 1.4 * u)
                rgba[pixel * 4 + channel] = Float(value)
            }
            if pixel % 16 == 1 { rgba[pixel * 4 + 1] = rgba[pixel * 4]; rgba[pixel * 4 + 2] = rgba[pixel * 4] }
        }
        return rgba
    }

    static let gpuSettings: [(String, ToneCurveValues)] = [
        ("K5 master", try! values(master: k5)),
        ("K2 master, regions", try! values(master: k2, regions: [30, -20, 10, 40])),
        ("channels", try! values(red: redS, green: green, blue: blue)),
        ("everything", try! values(master: k5, red: redS, green: green, blue: blue, regions: [0, -20, 0, 15])),
        ("inverted and peak", try! values(master: k3, red: k4)),
        ("regions only, tight splits", try! values(regions: [100, -100, 100, -100], splits: [10, 15, 20])),
    ]

    @Test("T-LUT (GPU): trToneCurve against its Float32 emulation and, in the encoded domain, within 2e-4 of the Float64 curves on 10⁶ pixels",
          .enabled(if: photoImagingMetallib != nil))
    func gpuPrecision() throws {
        let kernels = try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib))
        let width = 1000, height = 1000
        let input = Self.pixels(count: width * height, seed: 0x5117_0006)
        let image = Pixels.image(input, width: width, colorSpace: WorkingSpaces.linearRec2020)
        var report: [[String: Any]] = []
        for (name, values) in Self.gpuSettings {
            let output = Pixels.renderFloat(try DevelopGraph.apply(DevelopValues(toneCurve: values), to: image, kernels: kernels),
                                            context: S04ExposureAndKernelTests.floatContext, width: width, height: height,
                                            colorSpace: WorkingSpaces.linearRec2020)
            let curve = ToneCurveOperator(values)
            let tables = curve.tables()
            let parameters = curve.kernelParameters(tables)
            var worstEmulation = 0.0, worstEncoded = 0.0, alphaChanged = 0
            for pixel in 0..<(width * height) {
                let index = pixel * 4
                let rgb = SIMD3<Float>(input[index], input[index + 1], input[index + 2])
                let emulated = curve.applyTables(rgb, tables: tables, parameters: parameters)
                for channel in 0..<3 {
                    let got = Double(output[index + channel])
                    worstEmulation = max(worstEmulation, abs(got - Double(emulated[channel])) / max(1, abs(Double(emulated[channel]))))
                    if curve.function.touches(channel: channel) {
                        let analytic = curve.function.encoded(TransferTRC.encode(Double(rgb[channel])), channel: channel)
                        worstEncoded = max(worstEncoded, abs(TransferTRC.encode(got) - analytic))
                    } else {
                        #expect(output[index + channel] == input[index + channel], "an untouched channel is returned bit for bit")
                    }
                }
                if output[index + 3] != input[index + 3] { alphaChanged += 1 }
            }
            #expect(worstEmulation <= 1e-5, "\(name): GPU against its emulation \(worstEmulation)")
            // T-LUT is 2e-4 in the encoded domain (brief section 8); the Float32 transfer in and out adds about 1e-6 here.
            #expect(worstEncoded <= 2e-4, "\(name): encoded error \(worstEncoded)")
            #expect(alphaChanged == 0, "alpha passes through")
            report.append(["setting": name, "worstAgainstEmulationRelative": worstEmulation, "worstEncoded": worstEncoded])
        }
        writeS11Evidence("T-LUT-gpu.json", ["settings": report, "pixels": width * height, "bound": 2e-4,
                                            "note": "measured after the Float32 transfer in and out of the encoded domain"])
    }

    @Test("Table orientation and texel centers on the GPU: a ramp through K2 (not symmetric) follows the emulation at 16,384 points",
          .enabled(if: photoImagingMetallib != nil))
    func gpuRamp() throws {
        let kernels = try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib))
        let width = 16_384
        var input = [Float](repeating: 1, count: width * 4)
        for index in 0..<width {
            // Linear values whose encoded value runs over [0, 1]; each lies between two table samples.
            let encoded = (Double(index) + 0.37) / Double(width)
            input[index * 4] = Float(TransferTRC.decode(encoded))
            input[index * 4 + 1] = input[index * 4]
            input[index * 4 + 2] = input[index * 4]
        }
        let values = try Self.values(master: Self.k2)
        let image = Pixels.image(input, width: width, colorSpace: WorkingSpaces.linearRec2020)
        let output = Pixels.renderFloat(try DevelopGraph.apply(DevelopValues(toneCurve: values), to: image, kernels: kernels),
                                        context: S04ExposureAndKernelTests.floatContext, width: width, colorSpace: WorkingSpaces.linearRec2020)
        let curve = ToneCurveOperator(values)
        let tables = curve.tables()
        let parameters = curve.kernelParameters(tables)
        var worst = 0.0
        for index in 0..<width {
            let emulated = curve.applyTables(SIMD3<Float>(input[index * 4], input[index * 4 + 1], input[index * 4 + 2]), tables: tables,
                                             parameters: parameters)
            worst = max(worst, abs(Double(output[index * 4]) - Double(emulated.x)))
        }
        #expect(worst <= 1e-5, "a flipped or shifted table would be far off: \(worst)")
    }

    @Test("NEUT (GPU) and the half-float path: grays stay gray; the stored half output holds the bound plus one half ulp",
          .enabled(if: photoImagingMetallib != nil))
    func halfPath() async throws {
        let kernels = try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib))
        var raw = Self.pixels(count: 4096, seed: 0x5117_0007)
        for pixel in 0..<64 {
            let gray = Float(0.18 * exp2(Double(pixel) / 8 - 5))
            raw[pixel * 4] = gray; raw[pixel * 4 + 1] = gray; raw[pixel * 4 + 2] = gray
        }
        let input = raw.map { Float(Float16($0)) }
        let width = input.count / 4
        let image = Pixels.halfImage(input, width: width, colorSpace: WorkingSpaces.linearRec2020)
        var worst = 0.0
        for (name, values) in Self.gpuSettings {
            let applied = try DevelopGraph.apply(DevelopValues(toneCurve: values), to: image, kernels: kernels)
            let texture = try S04ExposureAndKernelTests.renderContext.makeSurfaceTexture(width: width, height: 1)
            _ = try await S04ExposureAndKernelTests.renderContext.renderGraph(
                applied, from: CGRect(x: 0, y: 0, width: width, height: 1), into: texture, colorSpace: WorkingSpaces.linearRec2020, clamped: false
            )
            let output = readTexture(texture).map { Float($0) }
            let curve = ToneCurveOperator(values)
            for pixel in 0..<width {
                let index = pixel * 4
                let rgb = [Double(input[index]), Double(input[index + 1]), Double(input[index + 2])]
                let expected = curve.apply(Oklab.Vector(rgb[0], rgb[1], rgb[2]))
                if pixel < 64, values.isIdentity(.red), values.isIdentity(.green), values.isIdentity(.blue) {
                    // NEUT: the same curve on three equal channels.
                    #expect(output[index] == output[index + 1] && output[index + 1] == output[index + 2], "\(name): gray pixel \(pixel)")
                }
                for (channel, want) in [expected.x, expected.y, expected.z].enumerated() {
                    let ulp = Double(Float(Float16(Float(want)).ulp))
                    // 2.2e-4 in the encoded domain (T-LUT plus the Float32 transfer) is D′(e) times that in linear terms.
                    let encoded = curve.function.encoded(TransferTRC.encode(rgb[channel]), channel: channel)
                    let bound = 2.2e-4 * Self.decodeSlope(encoded) + ulp + 1e-7
                    let error = abs(Double(output[index + channel]) - want)
                    worst = max(worst, error / bound)
                    #expect(error <= bound, "\(name): pixel \(pixel) channel \(channel): \(output[index + channel]) vs \(want)")
                }
            }
        }
        writeS11Evidence("T-LUT-half-path.json", ["worstOverBound": worst, "pixels": width])
    }

    // MARK: T-TILE

    @Test("T-TILE: the tone curve rendered whole equals the same image rendered in 512-row bands, bit for bit (pointwise, halo 0)",
          .enabled(if: photoImagingMetallib != nil))
    func tiles() throws {
        let kernels = try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib))
        let width = 64, height = 1300
        let rgba = Self.pixels(count: width * height, seed: 0x5117_0008)
        let image = Pixels.image(rgba, width: width, colorSpace: WorkingSpaces.linearRec2020)
        let values = DevelopValues(exposure: .clamping(hundredths: 33), basicTone: try BasicToneValues(contrast: 35),
                                   presence: try PresenceValues(vibrance: 40), colorMixer: ColorMixerValues.identity.with(.hue, .orange, 60),
                                   toneCurve: try Self.values(master: Self.k5, blue: Self.blue, regions: [0, -20, 0, 15]))
        let applied = try DevelopGraph.apply(values, to: image, kernels: kernels)
        let context = S04ExposureAndKernelTests.renderContext.exportGraphContext
        let whole = Pixels.renderFloat(applied, context: context, width: width, height: height, colorSpace: WorkingSpaces.linearRec2020)
        var banded = [Float](repeating: .nan, count: width * height * 4)
        var top = 0
        while top < height {
            let rows = min(512, height - top)
            let bounds = CGRect(x: 0, y: height - top - rows, width: width, height: rows)
            banded.withUnsafeMutableBytes { raw in
                context.render(applied, toBitmap: raw.baseAddress! + top * width * 16, rowBytes: width * 16, bounds: bounds,
                               format: .RGBAf, colorSpace: WorkingSpaces.linearRec2020)
            }
            top += rows
        }
        var differing = 0
        for index in 0..<whole.count where whole[index].bitPattern != banded[index].bitPattern { differing += 1 }
        #expect(differing == 0, "\(differing) of \(whole.count) values differ between the whole frame and 512-row bands")
        writeS11Evidence("T-TILE-bands.json", ["width": width, "height": height, "bandRows": 512, "differingValues": differing])
    }

    // MARK: The engine: render and the targeted tool's stage sample

    @Test("Engine: a curve changes the frame; moved splits alone render like no curve; the curve's stage sample is the presence output",
          .enabled(if: photoImagingMetallib != nil))
    func engine() async throws {
        let engine = try S09AnalysisAutoHistogramTests.engine()
        defer { engine.shutdown() }
        let source = S09AnalysisAutoHistogramTests.source(51)
        _ = try engine.materializeTestPattern(for: source, width: 640, height: 426)
        let plain = readTexture(try await engine.render(Self.request(source, .identity)).texture)
        let curved = readTexture(try await engine.render(Self.request(source, DevelopValues(toneCurve: try Self.values(master: Self.k5)))).texture)
        #expect(plain != curved, "the curve changed the frame")
        let splits = readTexture(try await engine.render(Self.request(source, DevelopValues(toneCurve: ToneCurveValues.identity.with(.midtoneSplit, 60)))).texture)
        #expect(splits == plain, "moved splits alone render exactly like no curve")
        // The tone curve stage's input is the graph's output for the same values without the curve and what follows it.
        let before = DevelopValues(exposure: .clamping(hundredths: 50), basicTone: try BasicToneValues(contrast: 20),
                                   presence: try PresenceValues(saturation: 20, vibrance: 30))
        var full = before
        full.toneCurve = try Self.values(master: Self.k5, red: Self.redS)
        full.colorMixer = ColorMixerValues.identity.with(.luminance, .blue, -40)
        let point = NormalizedPoint(x: 0.4, y: 0.6)
        let request = Self.request(source, before)
        let frame = try await engine.render(request)
        let reference = try #require(await engine.sample(frame, request: request, points: [point])?.points.first)
        let sample = try #require(await engine.sampleStageInput(Self.request(source, full), stage: .toneCurve, at: point))
        #expect(sample.surface == "fit" && sample.workingX == reference.workingX && sample.workingY == reference.workingY)
        for channel in 0..<3 {
            #expect(abs(sample.rgb[channel] - Double(reference.working[channel])) <= 1e-6 * max(1, abs(sample.rgb[channel])), "channel \(channel)")
        }
        // The targeted tool turns it into a tone.
        let tone = try #require(TargetedCurveSample.encodedLuminance(sample.rgb))
        #expect(tone >= 0 && tone <= 1)
        // The mixer's input now includes the curve.
        let mixerInput = try #require(await engine.sampleStageInput(Self.request(source, full), stage: .colorMixer, at: point))
        #expect(mixerInput.rgb != sample.rgb)
    }
}

/// The targeted tool's tone of a sample, recomputed here from the sheet (operator sheet 2.3):
/// `clamp(E(0.2627 R + 0.6780 G + 0.0593 B), 0, 1)`.
enum TargetedCurveSample {
    static func encodedLuminance(_ rgb: [Double]) -> Double? {
        guard rgb.count == 3 else { return nil }
        return min(max(TransferTRC.encode(0.2627 * rgb[0] + 0.6780 * rgb[1] + 0.0593 * rgb[2]), 0), 1)
    }
}
