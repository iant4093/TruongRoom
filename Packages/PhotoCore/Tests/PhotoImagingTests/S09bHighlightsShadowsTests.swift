import CoreImage
import Foundation
import Metal
import Testing
import PhotoDomain
@_spi(Testing) @testable import PhotoImaging

/// S09b (ADR-063 item 3): Highlights and Shadows as the global curve (operator sheet 2.2 and 2.3
/// with the base layer B = L; ADR-060 item 1). The CPU reference against the sheet's printed
/// values and the independent oracle, the build-time slope grid over all five fields, and the
/// GPU kernel against the CPU reference.
@Suite("S09b imaging: Highlights and Shadows (global curve), five-field slope grid", .serialized)
struct S09bHighlightsShadowsTests {
    static func curve(contrast: Int = 0, highlights: Int = 0, shadows: Int = 0, whites: Int = 0, blacks: Int = 0) throws -> BasicToneCurve {
        try BasicToneCurve(try BasicToneValues(contrast: contrast, highlights: highlights, shadows: shadows, whites: whites, blacks: blacks, version: 1))
    }

    static let gray = BasicToneCurve.middleGray

    // MARK: T-FIX

    @Test("T-FIX: every flat-image Highlights and Shadows value printed in the operator sheet (2.2, 2.3, 2.6), to half its last digit")
    func sheetFixtures() throws {
        let rows: [(String, Double, Double, Double)] = try [
            ("highlights L=1.5 h=−100 → L′", Self.curve(highlights: -100).logStages(1.5), 0.875, 1e-12),
            ("highlights L=1.5 h=−100 → Y′", Self.curve(highlights: -100).luminanceMap(Self.gray * exp2(1.5)), 0.330121, 5e-7),
            ("highlights L=1.5 h=+100 → L′", Self.curve(highlights: 100).logStages(1.5), 2.125, 1e-12),
            ("highlights L=1.5 h=+100 → Y′", Self.curve(highlights: 100).luminanceMap(Self.gray * exp2(1.5)), 0.785166, 5e-7),
            ("highlights L=3 h=−100 → L′", Self.curve(highlights: -100).logStages(3), 1.75, 1e-12),
            ("highlights L=3 h=−100 → Y′", Self.curve(highlights: -100).luminanceMap(Self.gray * 8), 0.605445, 5e-7),
            ("highlights Y=1 h=−100 → L′", Self.curve(highlights: -100).logStages(BasicToneCurve.logLuminance(1)), 1.3258, 5e-5),
            ("highlights Y=1 h=−100 → Y′", Self.curve(highlights: -100).luminanceMap(1), 0.451198, 5e-7),
            ("highlights L=0 h=+100 → 0", Self.curve(highlights: 100).logStages(0), 0, 1e-15),
            ("highlights L=−2 h=−100 unchanged", Self.curve(highlights: -100).logStages(-2), -2, 1e-15),
            ("shadows L=−2.25 s=+100 → L′", Self.curve(shadows: 100).logStages(-2.25), -1.5, 1e-12),
            ("shadows L=−2.25 s=+100 → Y′", Self.curve(shadows: 100).luminanceMap(Self.gray * exp2(-2.25)), 0.0636396, 5e-8),
            ("shadows L=−4 s=+100 → L′", Self.curve(shadows: 100).logStages(-4), -2.5, 1e-12),
            ("shadows L=−4 s=+100 → Y′", Self.curve(shadows: 100).luminanceMap(Self.gray * exp2(-4)), 0.0318198, 5e-8),
            ("shadows L=−6 s=−100 → L′", Self.curve(shadows: -100).logStages(-6), -7.5, 1e-12),
            ("shadows L=−6 s=−100 → Y′", Self.curve(shadows: -100).luminanceMap(Self.gray * exp2(-6)), 0.000994369, 5e-10),
            ("shadows L=−0.5 s=+100 unchanged", Self.curve(shadows: 100).logStages(-0.5), -0.5, 1e-15),
            ("shadows L=0 s=+100 unchanged", Self.curve(shadows: 100).logStages(0), 0, 1e-15),
        ]
        var report: [[String: Any]] = []
        for (name, got, expected, tolerance) in rows {
            #expect(abs(got - expected) <= tolerance, "\(name): got \(got), sheet \(expected)")
            report.append(["name": name, "got": got, "sheet": expected, "tolerance": tolerance])
        }
        // The stage order: Highlights, then Shadows, then Contrast, Whites, Blacks.
        let both = try Self.curve(highlights: -40, shadows: 60)
        #expect(both.highlightsShadowsStage(1.2) == both.shadowsStage(both.highlightsStage(1.2)))
        #expect(both.logStages(-3) == both.blacksLiftStage(both.whitesStage(both.contrastStage(both.highlightsShadowsStage(-3)))))
        // Single-term slopes of the sheet: 0.375 (Highlights −100 at L = 1.5) and 0.357 (Shadows +100 at L = −2.25).
        let h = try Self.curve(highlights: -100), s = try Self.curve(shadows: 100)
        #expect(abs((h.highlightsStage(1.5 + 1e-6) - h.highlightsStage(1.5 - 1e-6)) / 2e-6 - 0.375) < 1e-6)
        #expect(abs((s.shadowsStage(-2.25 + 1e-6) - s.shadowsStage(-2.25 - 1e-6)) / 2e-6 - (1 - 1.5 * 1.5 / 3.5)) < 1e-6)
        writeS09Evidence("S09b-T-FIX-highlights-shadows.json", ["rows": report])
    }

    @Test("T-RATIO and the floor test with Highlights and Shadows (sheet 2.6); T-GRAY for every five-field combination in steps of 50")
    func ratioFloorGray() throws {
        // RGB (0.30, 0.18, 0.06), h = −100: Y 0.204408 → Y′ 0.202511; every channel by the same factor.
        let toned = try Self.curve(highlights: -100).apply(0.30, 0.18, 0.06)
        #expect(abs(BasicToneCurve.luminance(0.30, 0.18, 0.06) - 0.204408) < 5e-7)
        #expect(abs(BasicToneCurve.luminance(toned.r, toned.g, toned.b) - 0.202511) < 5e-7)
        #expect(abs(toned.r / 0.30 - toned.g / 0.18) < 1e-12 && abs(toned.b / 0.06 - toned.g / 0.18) < 1e-12)
        #expect(abs(toned.r / 0.30 - 0.990719) < 2e-6, "the sheet prints 0.990718; Float64 gives 0.9907195")
        // ADR-086 rule G: a pixel below the floor takes the gain of the floor on every channel. Shadows +100
        // lifts L(F) = −17.5 EV by the constant 1.5 EV: T(F) = F·2^1.5 = F + 1.7437e-6 (the sheet's number), so
        // the gain is 2^1.5 = 2.8284271247 (before ADR-086: every channel + 1.7437e-6).
        let lifted = try Self.curve(shadows: 100).apply(-0.01, 0.002, 0.001)
        #expect(abs(lifted.r / -0.01 - 2.8284271247) < 5e-10 && abs(lifted.g / 0.002 - lifted.r / -0.01) < 1e-12
            && abs(lifted.b / 0.001 - lifted.r / -0.01) < 1e-12)
        #expect(try abs(Self.curve(shadows: 100).luminanceMap(BasicToneCurve.floor) - BasicToneCurve.floor - 1.7437e-6) < 5e-11)
        // Middle gray is a fixed point of all five stages.
        var worst = 0.0
        let values = [-100, -50, 0, 50, 100]
        for h in values { for s in values { for c in values { for w in values { for b in values {
            let curve = try Self.curve(contrast: c, highlights: h, shadows: s, whites: w, blacks: b)
            worst = max(worst, abs(curve.luminanceMap(Self.gray) - Self.gray))
        } } } } }
        #expect(worst <= 1e-15, "\(worst)")
    }

    // MARK: T-MONO (build-time; never a runtime rejection)

    /// The minimum finite-difference slope of L → L′ over every five-field combination in steps
    /// of `step` (Blacks ≥ 0; a negative Blacks acts after the log stages with slope ≥ 1) and
    /// `points` values of L on [−12, 8].
    static func minimumSlope(step: Int, points: Int) throws -> (slope: Double, at: [Int], combinations: Int) {
        let values = Array(stride(from: -100, through: 100, by: step))
        let delta = 20.0 / Double(points - 1)
        var worst = Double.infinity
        var at: [Int] = []
        var combinations = 0
        for h in values {
            for s in values {
                for c in values {
                    for w in values {
                        for b in values where b >= 0 {
                            combinations += 1
                            let curve = try Self.curve(contrast: c, highlights: h, shadows: s, whites: w, blacks: b)
                            var previous = curve.logStages(-12)
                            for index in 1..<points {
                                let current = curve.logStages(-12 + Double(index) * delta)
                                let slope = (current - previous) / delta
                                if slope < worst {
                                    worst = slope
                                    at = [h, s, c, w, b]
                                }
                                previous = current
                            }
                        }
                    }
                }
            }
        }
        return (worst, at, combinations)
    }

    @Test("T-MONO: dL′/dL ≥ 0.2 over the 9⁵ five-field grid × 4,001 L points; the minimum is the sheet's 0.2512 at (h −100, s +100, c −100, w −100)",
          .timeLimit(.minutes(15)))
    func fiveFieldSlopeGrid() throws {
        let grid = try Self.minimumSlope(step: 25, points: 4001)
        #expect(grid.combinations == 9 * 9 * 9 * 9 * 5)
        #expect(grid.slope >= 0.2, "minimum slope \(grid.slope) at \(grid.at)")
        #expect(abs(grid.slope - 0.2512) < 1e-4, "the operator sheet's minimum (2.6): \(grid.slope)")
        #expect(Array(grid.at.prefix(4)) == [-100, 100, -100, -100], "\(grid.at)")
        // The independent oracle finds the same minimum on the same grid.
        let oracle = try S09Oracle.call("grid", spec: ["step": 25, "points": 4001, "reserved": true])
        let oracleSlope = try #require((oracle["minimumSlope"] as? NSNumber)?.doubleValue)
        #expect(abs(oracleSlope - grid.slope) < 1e-9, "oracle \(oracleSlope), reference \(grid.slope)")
        writeS09Evidence("S09b-T-MONO-five-field-grid.json", [
            "minimumSlope": grid.slope, "at": grid.at, "oracleMinimumSlope": oracleSlope, "threshold": 0.2, "sheet": 0.2512,
            "grid": "9 x 9 x 9 x 9 x 5 x 4001",
        ])
    }

    // MARK: Oracle agreement

    @Test("T-FIX: the CPU reference agrees with the independent oracle to 1e-9 on 5² Highlights/Shadows × 3³ other values × 15 pixels")
    func oracleAgreement() throws {
        var cases: [[String: Any]] = []
        var expectations: [(BasicToneCurve, [Double])] = []
        for h in [-100, -37, 0, 50, 100] {
            for s in [-100, -50, 0, 18, 100] {
                for c in [-60, 0, 100] {
                    for w in [-100, 0, 40] {
                        for b in [-100, 0, 100] {
                            let curve = try Self.curve(contrast: c, highlights: h, shadows: s, whites: w, blacks: b)
                            for pixel in S09ToneOperatorTests.agreementPixels {
                                cases.append(["name": "h\(h) s\(s) c\(c) w\(w) b\(b)", "ev": 0, "contrast": c, "highlights": h, "shadows": s,
                                              "whites": w, "blacks": b, "rgb": pixel])
                                expectations.append((curve, pixel))
                            }
                        }
                    }
                }
            }
        }
        let result = try S09Oracle.call("math", spec: ["cases": cases])
        let rows = try #require(result["cases"] as? [[String: Any]])
        #expect(rows.count == cases.count)
        var worst = 0.0
        var mismatches = 0
        for (row, expectation) in zip(rows, expectations) {
            let oracle = (row["rgb"] as? [NSNumber])?.map(\.doubleValue) ?? []
            let (curve, pixel) = expectation
            let ours = curve == S09ToneOperatorTests.identityCurve
                ? (pixel[0], pixel[1], pixel[2]) : curve.apply(pixel[0], pixel[1], pixel[2])
            for (a, b) in zip([ours.0, ours.1, ours.2], oracle) {
                let error = abs(a - b) / max(1, abs(b))
                worst = max(worst, error)
                if error > 1e-9 { mismatches += 1 }
            }
        }
        #expect(mismatches == 0, "worst relative error \(worst)")
        writeS09Evidence("S09b-T-FIX-oracle-agreement.json", ["cases": cases.count, "worstError": worst, "tolerance": 1e-9])
    }

    // MARK: GPU

    static let precisionTones: [(Int, Int, Int, Int, Int)] = [
        // (contrast, highlights, shadows, whites, blacks)
        (0, -100, 0, 0, 0), (0, 100, 0, 0, 0), (0, 0, 100, 0, 0), (0, 0, -100, 0, 0), (0, -60, 50, 0, 0),
        (-100, -100, 100, -100, 0), (100, 100, -100, 100, 100), (24, -30, 18, 9, -5), (0, 37, -12, 0, -100),
    ]

    @Test("T-PREC: trBasicTone with Highlights and Shadows (float32) is within 1e-3 EV of the CPU reference on L ∈ [−12, +8]")
    func gpuPrecision() throws {
        let url = try #require(photoImagingMetallib, "run through Scripts/test-unit.sh (it builds PhotoImaging.metallib)")
        let kernels = try PhotoImagingKernels(metallibURL: url)
        let input = S09ToneOperatorTests.precisionPixels()
        let width = input.count / 4
        let image = Pixels.image(input, width: width, colorSpace: WorkingSpaces.linearRec2020)
        var report: [[String: Any]] = []
        for hundredths in [0, 137, -250] {
            let exposure = ExposureValue.clamping(hundredths: hundredths)
            let scale = Double(exposure.linearScale)
            for (c, h, s, w, b) in Self.precisionTones {
                let tone = try BasicToneValues(contrast: c, highlights: h, shadows: s, whites: w, blacks: b, version: 1)
                let curve = try BasicToneCurve(tone)
                let output = Pixels.renderFloat(
                    try DevelopGraph.apply(DevelopValues(exposure: exposure, basicTone: tone), to: image, kernels: kernels),
                    context: S04ExposureAndKernelTests.floatContext, width: width, colorSpace: WorkingSpaces.linearRec2020
                )
                var worstEV = 0.0, worstAbsolute = 0.0
                for pixel in 0..<width {
                    let index = pixel * 4
                    let cpu = curve.apply(Double(input[index] * Float(scale)), Double(input[index + 1] * Float(scale)), Double(input[index + 2] * Float(scale)))
                    let error = S09ToneOperatorTests.toneError(gpu: output, index: index, cpu: cpu)
                    worstEV = max(worstEV, error.ev)
                    if BasicToneCurve.luminance(cpu.r, cpu.g, cpu.b) <= 1e-5 { worstAbsolute = max(worstAbsolute, error.absolute) }
                    #expect(output[index + 3] == input[index + 3], "alpha passes through")
                }
                #expect(worstEV <= 1e-3, "EV \(exposure.ev) tone \(tone): \(worstEV) EV")
                #expect(worstAbsolute <= 2e-6, "EV \(exposure.ev) tone \(tone): \(worstAbsolute) near zero")
                report.append(["ev": exposure.ev, "contrast": c, "highlights": h, "shadows": s, "whites": w, "blacks": b,
                               "worstEV": worstEV, "worstAbsoluteNearZero": worstAbsolute])
            }
        }
        writeS09Evidence("S09b-T-PREC-gpu-vs-cpu-float.json", ["cases": report, "toleranceEV": 1e-3, "pixels": width])
    }

    @Test("Earlier recipes are unchanged: with Highlights and Shadows at 0 the kernel uniforms and the output are those of S09")
    func zeroIsTheEarlierOperator() throws {
        let tone = try BasicToneValues(contrast: 24, whites: 9, blacks: -5, version: 1)
        let curve = try BasicToneCurve(tone)
        #expect(curve.highlights == 0 && curve.shadows == 0)
        for l in stride(from: -12.0, through: 8.0, by: 0.125) {
            #expect(curve.highlightsShadowsStage(l) == l, "exactly the identity at h = s = 0")
        }
        let parameters = curve.kernelParameters(exposureScale: 1)
        #expect(parameters.p1[2] == 0 && parameters.p1[3] == 0)
    }
}
