import CoreImage
import Foundation
import PhotoDomain
import Testing
@_spi(Testing) @testable import PhotoImaging

/// Writes a JSON evidence file of packet P4 when `TR_ADR140_P4_EVIDENCE` names a folder (Git-ignored Evidence/).
func writeADR140P4Evidence(_ name: String, _ object: Any) {
    guard let folder = ProcessInfo.processInfo.environment["TR_ADR140_P4_EVIDENCE"], !folder.isEmpty,
          JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return }
    let url = URL(fileURLWithPath: folder, isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    try? data.write(to: url.appending(path: name))
}

/// The V5-PC golden (`Tests/Fixtures/adr140/v5pc-golden.json`, generated from the frozen `vpc.py` on synthetic inputs).
struct V5PCGolden {
    struct Curve {
        let name: String
        let values: ToneCurveValues
        /// Curve key → the frozen LUT at `lutIndices` (0…255 axis).
        let lutAt: [CurveKind: [Double]]
        let knots: [CurveKind: [CurveKnot]]
        /// One output per `rgb` row (linear ProPhoto; float32 widened to float64).
        let out: [Oklab.Vector]
    }

    static let keys: [String: CurveKind] = [
        "ToneCurvePV2012": .master, "ToneCurvePV2012Red": .red, "ToneCurvePV2012Green": .green, "ToneCurvePV2012Blue": .blue,
    ]

    let arm: String
    let lutIndices: [Int]
    let transferX: [Double]
    let transferEncoded: [Double]
    let transferDecoded: [Double]
    let rgb: [Oklab.Vector]
    let curves: [Curve]
    let frozenSources: [String: String]

    static func load() throws -> V5PCGolden {
        let url = repositoryRoot.appending(path: "Tests/Fixtures/adr140/v5pc-golden.json")
        let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        func vectors(_ any: Any?) throws -> [Oklab.Vector] {
            try #require(any as? [[Double]]).map { Oklab.Vector($0[0], $0[1], $0[2]) }
        }
        let transfer = try #require(json["transfer"] as? [String: [Double]])
        var curves: [Curve] = []
        for entry in try #require(json["curves"] as? [[String: Any]]) {
            var knots: [CurveKind: [CurveKnot]] = [:]
            for (key, pairs) in try #require(entry["points"] as? [String: [[Int]]]) {
                knots[try #require(keys[key])] = pairs.map { CurveKnot(x: $0[0], y: $0[1]) }
            }
            var lutAt: [CurveKind: [Double]] = [:]
            for (key, samples) in try #require(entry["lutAt"] as? [String: [Double]]) { lutAt[try #require(keys[key])] = samples }
            let identity = ToneCurveValues.identityKnots
            let values = try ToneCurveValues(master: knots[.master] ?? identity, red: knots[.red] ?? identity,
                                             green: knots[.green] ?? identity, blue: knots[.blue] ?? identity)
            curves.append(Curve(name: try #require(entry["curve"] as? String), values: values, lutAt: lutAt, knots: knots,
                                out: try vectors(entry["out"])))
        }
        return V5PCGolden(
            arm: try #require(json["arm"] as? String), lutIndices: try #require(json["lutIndices"] as? [Int]),
            transferX: try #require(transfer["x"]), transferEncoded: try #require(transfer["encoded"]),
            transferDecoded: try #require(transfer["decoded"]), rgb: try vectors(json["rgb"]), curves: curves,
            frozenSources: try #require(json["frozenSources"] as? [String: String])
        )
    }
}

/// ADR-140 packet P4, A-U1 for `toneCurve` version 2 (V5-PC; ADR-120 item 9; plan §3.3, §7.2): the Float64 CPU
/// reference reproduces the frozen arm's goldens within 1e-7; the constants are the generated table's; the
/// version-1 parametric stage is unchanged; the composite curve is hue-preserving and runs before the channel
/// curves (O1); the table has 4,081 samples. GPU parity is in ``ADR140ToneCurveV2GPUTests``.
@Suite("ADR-140 P4: toneCurve v2 (V5-PC) CPU reference against the frozen goldens")
struct ADR140ToneCurveV2Tests {
    static let bound = 1e-7

    static func knots(_ pairs: [(Int, Int)]) -> [CurveKnot] { pairs.map { CurveKnot(x: $0.0, y: $0.1) } }

    /// Deterministic pixels: extended linear Rec.2020 (negatives, headroom, grays).
    static func pixels(count: Int, seed: UInt64) -> [Oklab.Vector] {
        var state = seed
        func next() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double(state >> 11) / Double(1 << 53)
        }
        return (0..<count).map { index in
            switch index % 7 {
            case 0: let g = exp2(-14 + 15 * next()); return Oklab.Vector(g, g, g)
            case 1: return Oklab.Vector(next() * 1.6 - 0.2, next() * 1.6 - 0.2, next() * 1.6 - 0.2)
            default: return Oklab.Vector(exp2(-12 + 12.6 * next()), exp2(-12 + 12.6 * next()), exp2(-12 + 12.6 * next()))
            }
        }
    }

    @Test("Constants: the domain's numbers are the generated V5-PC table's (arm sRGB / natural / O1, ≥ 4,081 samples); the matrices are the ProPhoto export's")
    func constants() throws {
        typealias T = ToneProcessV3Tables.V5PC
        #expect(T.selectedArm == "sRGB/natural/O1")
        #expect(try V5PCGolden.load().arm == T.selectedArm)
        #expect(CurveLUTV2.sampleCount == T.lutSamples && CurveLUTV2.sampleCount >= 4081)
        #expect(CurveLUTV2.step == 1.0 / 16 && T.lutDomainLow == 0 && T.lutDomainHigh == 255)
        #expect(CurveV2Domain.linearLimit == T.srgbLinearLimit && CurveV2Domain.linearSlope == T.srgbLinearSlope)
        #expect(CurveV2Domain.scale == T.srgbScale && CurveV2Domain.offset == T.srgbOffset && CurveV2Domain.gamma == T.srgbGamma)
        #expect(CurveV2Domain.decodeLimit == T.srgbDecodeLimit)
        let analytic = AnalyticOutputMatrix.rec2020ToProPhoto
        let inverse = AnalyticOutputMatrix.inverse(analytic)
        let y = AnalyticOutputMatrix.rgbToXYZ(AnalyticOutputMatrix.romm, white: AnalyticOutputMatrix.d50)[1]
        for i in 0..<3 {
            for j in 0..<3 {
                #expect(abs(CurveV2Domain.rec2020ToProPhoto[i][j] - analytic[i][j]) <= 1e-15)
                #expect(abs(CurveV2Domain.proPhotoToRec2020[i][j] - inverse[i][j]) <= 1e-15)
            }
            // White stays white: every row sums to 1.
            #expect(abs(CurveV2Domain.rec2020ToProPhoto[i].reduce(0, +) - 1) <= 1e-12)
        }
        let w = CurveV2Domain.proPhotoLuminance
        #expect(abs(w.red - y[0]) <= 1e-15 && abs(w.green - y[1]) <= 1e-15 && abs(w.blue - y[2]) <= 1e-15)
    }

    @Test("Golden transfer: the sRGB encode and decode at 64 values within 1e-12 (Float64)")
    func transfer() throws {
        let golden = try V5PCGolden.load()
        var worst = 0.0
        for (index, x) in golden.transferX.enumerated() {
            worst = max(worst, abs(CurveV2Domain.encode(min(max(x, 0), 1)) - golden.transferEncoded[index]))
            worst = max(worst, abs(CurveV2Domain.decode(x) - golden.transferDecoded[index]))
        }
        #expect(worst <= 1e-12, "transfer worst \(worst)")
    }

    @Test("Golden LUTs: every curve's natural-spline table at 103 sample indices within 1e-7 of the frozen lut (0…255 axis)")
    func luts() throws {
        let golden = try V5PCGolden.load()
        var report: [String: Double] = [:]
        for curve in golden.curves {
            for (kind, expected) in curve.lutAt {
                let knots = try #require(curve.knots[kind])
                let table = try #require(CurveLUTV2(knots))
                #expect(table.samples.count == 4081)
                var worst = 0.0
                for (position, index) in golden.lutIndices.enumerated() {
                    worst = max(worst, abs(table.samples[index] - expected[position]))
                }
                #expect(worst <= Self.bound, "\(curve.name) \(kind): \(worst)")
                report["\(curve.name)/\(kind.rawValue)"] = worst
            }
        }
        writeADR140P4Evidence("A-U1-lut-golden.json", ["worstAbsolute255": report, "bound": Self.bound, "indices": golden.lutIndices.count])
    }

    @Test("Golden pixels (A-U1): 8 curves × 300 ProPhoto pixels (ramp, negatives, headroom, equal channels) within 1e-7 of the frozen apply")
    func goldenPixels() throws {
        let golden = try V5PCGolden.load()
        var report: [[String: Any]] = []
        var overall = 0.0
        for curve in golden.curves {
            let op = ToneCurveV2Operator(curve.values, cache: CurveLUTV2Cache())
            var worst = 0.0
            for (index, rgb) in golden.rgb.enumerated() {
                let got = ToneCurveV2Operator.pointStage(proPhoto: rgb, composite: op.composite, channels: op.channels)
                let want = curve.out[index]
                worst = max(worst, abs(got.x - want.x), abs(got.y - want.y), abs(got.z - want.z))
            }
            #expect(worst <= Self.bound, "\(curve.name): worst \(worst)")
            overall = max(overall, worst)
            report.append(["curve": curve.name, "worstAbsolute": worst, "pixels": golden.rgb.count])
        }
        writeADR140P4Evidence("A-U1-pixel-golden.json", [
            "curves": report, "worstAbsolute": overall, "bound": Self.bound, "frozenSources": golden.frozenSources,
            "note": "golden outputs are the frozen float32 widened to float64; the reference is Float64",
        ])
    }

    @Test("Natural spline: through every knot, zero curvature at the ends, C1 at interior knots; two knots a straight line; identity table is the axis")
    func spline() throws {
        let sets = [
            Self.knots([(0, 20), (64, 70), (192, 200), (255, 250)]), Self.knots([(0, 0), (128, 120), (255, 230)]),
            Self.knots([(0, 8), (40, 30), (90, 85), (150, 160), (210, 225), (255, 252)]),
            Self.knots([(0, 0), (1, 255), (255, 255)]),
        ]
        for knots in sets {
            let curve = try #require(NaturalPointCurve(knots))
            #expect(curve.secondDerivatives.first == 0 && curve.secondDerivatives.last == 0)
            for knot in knots where knot.y > 0 && knot.y < 255 {
                #expect(abs(curve(Double(knot.x)) - Double(knot.y)) <= 1e-9, "\(knots) at \(knot)")
            }
            for knot in knots.dropFirst().dropLast() {
                let x = Double(knot.x), h = 1e-6
                let left = (curve(x) - curve(x - h)) / h, right = (curve(x + h) - curve(x)) / h
                if (0...255).contains(curve(x - h)) && (0...255).contains(curve(x + h)) && curve(x) > 0 && curve(x) < 255 {
                    #expect(abs(left - right) <= 1e-3, "slope continuity at \(knot): \(left) vs \(right)")
                }
            }
            for x in stride(from: 0.0, through: 255, by: 0.37) { #expect((0...255).contains(curve(x))) }
        }
        let line = try #require(NaturalPointCurve(Self.knots([(0, 25), (255, 235)])))
        #expect(abs(line(127.5) - 130) <= 1e-12 && line.secondDerivatives == [0, 0])
        for index in stride(from: 0, to: 4081, by: 17) {
            #expect(CurveLUTV2.identity.samples[index] == Double(index) / 16)
        }
        #expect(NaturalPointCurve(Self.knots([(0, 0), (255, 255), (128, 128)])) == nil && CurveLUTV2([]) == nil)
    }

    @Test("Hue preservation and order O1: a composite curve keeps grays gray and the encoded (mid − min)/(max − min); channel curves follow it")
    func huePreservingThenChannels() throws {
        let s = Self.knots([(0, 15), (60, 55), (190, 200), (255, 255)])
        let composite = try ToneCurveValues(master: s)
        let op = ToneCurveV2Operator(composite, cache: CurveLUTV2Cache())
        for p in Self.pixels(count: 700, seed: 0xADE1_4004) {
            let q = Oklab.multiply(ToneCurveV2Operator.toProPhoto, p)
            let out = ToneCurveV2Operator.pointStage(proPhoto: q, composite: op.composite, channels: op.channels)
            let enc = [q.x, q.y, q.z].map { CurveV2Domain.encode(min(max($0, 0), 1)) }
            let encOut = [out.x, out.y, out.z].map { CurveV2Domain.encode(min(max($0, 0), 1)) }
            let span = enc.max()! - enc.min()!, spanOut = encOut.max()! - encOut.min()!
            if span <= 1e-12 {
                #expect(spanOut <= 1e-9, "a gray stays gray")
            } else if span > 1e-3, spanOut > 1e-3 {
                let mid = enc.sorted()[1], midOut = encOut.sorted()[1]
                #expect(abs((mid - enc.min()!) / span - (midOut - encOut.min()!) / spanOut) <= 1e-9)
            }
        }
        // O1: channels after the composite, never before.
        let red = Self.knots([(0, 0), (90, 100), (255, 255)])
        let both = ToneCurveV2Operator(try ToneCurveValues(master: s, red: red), cache: CurveLUTV2Cache())
        let compositeTable = try #require(CurveLUTV2(s)), redTable = try #require(CurveLUTV2(red))
        let pixel = Oklab.Vector(0.3, 0.12, 0.05)
        let o1 = ToneCurveV2Operator.pointStage(proPhoto: pixel, composite: compositeTable, channels: [nil, nil, nil])
        let expected = ToneCurveV2Operator.pointStage(proPhoto: o1, composite: nil, channels: [redTable, nil, nil])
        let got = ToneCurveV2Operator.pointStage(proPhoto: pixel, composite: both.composite, channels: both.channels)
        #expect(abs(got.x - expected.x) <= 1e-12 && abs(got.y - expected.y) <= 1e-12 && abs(got.z - expected.z) <= 1e-12)
        let o2a = ToneCurveV2Operator.pointStage(proPhoto: pixel, composite: nil, channels: [redTable, nil, nil])
        let o2 = ToneCurveV2Operator.pointStage(proPhoto: o2a, composite: compositeTable, channels: [nil, nil, nil])
        #expect(abs(got.x - o2.x) > 1e-4, "O2 differs here, so the check discriminates")
    }

    @Test("Parametric stage unchanged: v2 with identity point curves is v1 bit for bit (no clip); with a point curve it is the point stage after v1's parametric curve")
    func parametricStage() throws {
        let regions: [[Int]] = [[30, -20, 10, 40], [100, -100, 100, -100], [0, 0, 0, -35]]
        for region in regions {
            let parametric = try ParametricCurveValues(shadows: region[0], darks: region[1], lights: region[2], highlights: region[3])
            let only = try ToneCurveValues(parametric: parametric)
            let v1 = ToneCurveOperator(only)
            let v2 = ToneCurveV2Operator(only, cache: CurveLUTV2Cache())
            #expect(v2.hasParametricStage && !v2.hasPointStage)
            for p in Self.pixels(count: 350, seed: 0xADE1_4005) {
                let a = v1.apply(p), b = v2.apply(p)
                #expect(a.x.bitPattern == b.x.bitPattern && a.y.bitPattern == b.y.bitPattern && a.z.bitPattern == b.z.bitPattern)
            }
            let s = Self.knots([(0, 8), (40, 30), (90, 85), (150, 160), (210, 225), (255, 252)])
            let withCurve = ToneCurveV2Operator(try ToneCurveValues(master: s, parametric: parametric), cache: CurveLUTV2Cache())
            for p in Self.pixels(count: 140, seed: 0xADE1_4006) {
                let staged = Oklab.multiply(ToneCurveV2Operator.fromProPhoto, ToneCurveV2Operator.pointStage(
                    proPhoto: Oklab.multiply(ToneCurveV2Operator.toProPhoto, v1.apply(p)), composite: withCurve.composite,
                    channels: withCurve.channels))
                let got = withCurve.apply(p)
                #expect(got == staged)
            }
        }
        // Nothing to do: the input is returned as it is.
        let none = ToneCurveV2Operator(.identity, cache: CurveLUTV2Cache())
        #expect(!none.hasParametricStage && !none.hasPointStage)
        let p = Oklab.Vector(-0.2, 1.7, 0.3)
        #expect(none.apply(p) == p)
    }

    @Test("Float32 emulation of the kernel within 2e-5 of the Float64 reference (and the same identity rules)")
    func emulation() throws {
        let golden = try V5PCGolden.load()
        var worst = 0.0
        for curve in golden.curves {
            for withParametric in [false, true] {
                var values = curve.values
                if withParametric { values = values.with(parametric: try ParametricCurveValues(shadows: 25, darks: -10, highlights: 30)) }
                let op = ToneCurveV2Operator(values, cache: CurveLUTV2Cache())
                let p = op.kernelParameters()
                for pixel in Self.pixels(count: 2000, seed: 0xADE1_4007) {
                    let want = op.apply(pixel)
                    let got = op.applyTables(SIMD3<Float>(Float(pixel.x), Float(pixel.y), Float(pixel.z)), parameters: p)
                    for c in 0..<3 {
                        let error = abs(Double(got[c]) - want[c]) / max(1, abs(want[c]))
                        worst = max(worst, error)
                    }
                }
            }
        }
        #expect(worst <= 2e-5, "emulation worst \(worst)")
        writeADR140P4Evidence("emulation-vs-reference.json", ["worst": worst, "bound": 2e-5])
    }

    @Test("Table cache: bounded, least recently used out; identical knots share one table")
    func cache() throws {
        let cache = CurveLUTV2Cache(capacity: 2)
        let a = Self.knots([(0, 10), (255, 245)]), b = Self.knots([(0, 0), (128, 140), (255, 255)]), c = Self.knots([(0, 5), (255, 250)])
        _ = cache.baked(a); _ = cache.baked(b); _ = cache.baked(a); _ = cache.baked(c)
        let stats = cache.statistics
        #expect(stats.bakes == 3 && stats.hits == 1 && stats.entries == 2)
        _ = cache.baked(a)
        #expect(cache.statistics.hits == 2, "a was used most recently before c, so b left first")
    }

    @Test("Texels: hi + lo is each Float32 sample; the table image is 4,081 × 1")
    func texels() throws {
        let table = try #require(CurveLUTV2(Self.knots([(0, 20), (64, 70), (192, 200), (255, 250)])))
        let texels = table.texels()
        for index in 0..<table.gpuSamples.count {
            #expect(texels[index * 4] + texels[index * 4 + 1] == table.gpuSamples[index])
            #expect(Float(Float16(texels[index * 4])) == texels[index * 4])
        }
        #expect(table.image().extent == CGRect(x: 0, y: 0, width: 4081, height: 1))
    }

    @Test("A missing kernel is an error, never a skipped curve or version 1's kernel")
    func missingKernel() throws {
        let image = Pixels.image([0.2, 0.3, 0.4, 1], width: 1, colorSpace: WorkingSpaces.linearRec2020)
        let values = try ToneCurveValues(master: Self.knots([(0, 20), (255, 240)]))
        let error = caughtPhotoError { _ = try DevelopGraph.applyToneCurveV2(values, to: image, kernels: nil) }
        #expect(error?.code == .resourceUnavailable && error?.safeDiagnostic == DevelopGraph.curveV2KernelUnavailable)
    }
}
