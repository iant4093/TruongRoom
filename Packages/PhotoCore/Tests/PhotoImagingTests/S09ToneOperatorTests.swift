import CoreImage
import Foundation
import Metal
import Testing
import PhotoDomain
@_spi(Testing) @testable import PhotoImaging

let s09Evidence: URL? = ProcessInfo.processInfo.environment["TR_S09_EVIDENCE"].flatMap {
    $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true)
}

/// Writes a JSON evidence file when `--s09-evidence` was given.
func writeS09Evidence(_ name: String, _ object: Any) {
    guard let s09Evidence, JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return }
    try? FileManager.default.createDirectory(at: s09Evidence, withIntermediateDirectories: true)
    try? data.write(to: s09Evidence.appending(path: name))
}

/// The independent S09 oracle (Tests/IndependentVerifier/s09_oracle.swift): a separate program
/// that shares no code with PhotoImaging. It is compiled once per test run with
/// `xcrun swiftc -O` into the temporary folder and run in its own process.
enum S09Oracle {
    struct Unavailable: Error, CustomStringConvertible {
        let description: String
    }

    static let source = repositoryRoot.appending(path: "Tests/IndependentVerifier/s09_oracle.swift")

    static let binary: Result<URL, Unavailable> = {
        let folder = FileManager.default.temporaryDirectory.appending(path: "s09-oracle-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let output = folder.appending(path: "s09_oracle")
            let result = try S09Oracle.run(
                "/usr/bin/xcrun", ["swiftc", "-O", "-o", output.path(percentEncoded: false), S09Oracle.source.path(percentEncoded: false)]
            )
            guard result.status == 0 else { return .failure(Unavailable(description: "swiftc exit \(result.status): \(result.stderr.suffix(400))")) }
            return .success(output)
        } catch {
            return .failure(Unavailable(description: "could not build the oracle: \(error)"))
        }
    }()

    static func run(_ executable: String, _ arguments: [String]) throws -> (status: Int32, stdout: Data, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let errors = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, data, String(decoding: errors, as: UTF8.self))
    }

    /// Runs one mode; `spec` (when given) is written to a temporary JSON file.
    static func call(_ mode: String, spec: [String: Any]? = nil) throws -> [String: Any] {
        let binary = try binary.get()
        var arguments = [mode]
        var specURL: URL?
        if let spec {
            let url = FileManager.default.temporaryDirectory.appending(path: "s09-spec-\(UUID().uuidString).json")
            try JSONSerialization.data(withJSONObject: spec).write(to: url)
            arguments.append(url.path(percentEncoded: false))
            specURL = url
        }
        defer { if let specURL { try? FileManager.default.removeItem(at: specURL) } }
        let result = try run(binary.path(percentEncoded: false), arguments)
        guard result.status == 0, let object = try JSONSerialization.jsonObject(with: result.stdout) as? [String: Any] else {
            throw Unavailable(description: "oracle \(mode) exit \(result.status): \(result.stderr.suffix(400))")
        }
        return object
    }
}

/// OP-TONE-BASIC-1 v1 (Contrast, Whites, Blacks): the CPU reference against the operator
/// sheet's printed values and against the independent oracle (T-FIX), the build-time slope
/// grid (T-MONO), middle gray, ratio and floor rules (T-GRAY, T-RATIO, T-FLOOR), identity
/// (T-ID), the Highlights/Shadows refusal (ADR-058.2), the GPU kernel against the CPU
/// reference (T-PREC) and whole frame versus bands (T-TILE).
@Suite("S09 imaging: Basic tone operator (T-FIX, T-MONO, T-GRAY, T-RATIO, T-FLOOR, T-ID, T-PREC, T-TILE)", .serialized)
struct S09ToneOperatorTests {
    static func curve(contrast: Int = 0, whites: Int = 0, blacks: Int = 0) throws -> BasicToneCurve {
        try BasicToneCurve(try BasicToneValues(contrast: contrast, whites: whites, blacks: blacks, version: 1))
    }

    static let gray = BasicToneCurve.middleGray

    // MARK: T-FIX

    @Test("T-FIX: every flat-image value printed in the operator sheet (2.1, 2.4, 2.5), to half its last digit")
    func sheetFixtures() throws {
        let rows: [(String, Double, Double, Double)] = try [
            ("contrast L=1 c=+100 → L′", Self.curve(contrast: 100).logStages(1), 1.45083, 5e-6),
            ("contrast Y=0.36 c=+100 → Y′", Self.curve(contrast: 100).luminanceMap(0.36), 0.492056, 5e-7),
            ("contrast L=−1 c=+100 → L′", Self.curve(contrast: 100).logStages(-1), -1.50523, 5e-6),
            ("contrast Y=0.09 c=+100 → Y′", Self.curve(contrast: 100).luminanceMap(0.09), 0.0634091, 5e-8),
            ("contrast Y=1 c=+100 → Y′", Self.curve(contrast: 100).luminanceMap(1), 1.64543, 5e-6),
            ("contrast Y=1 c=−100 → Y′", Self.curve(contrast: -100).luminanceMap(1), 0.719961, 5e-7),
            ("contrast Y=0.18·2⁻⁶ c=+100 → Y′", Self.curve(contrast: 100).luminanceMap(Self.gray * exp2(-6)), 0.00077092, 5e-9),
            ("whites L=2.5 w=+100 → L′", Self.curve(whites: 100).logStages(2.5), 3.0, 1e-12),
            ("whites L=2.5 w=+100 → Y′", Self.curve(whites: 100).luminanceMap(Self.gray * exp2(2.5)), 1.44, 1e-9),
            ("whites L=4 w=−100 → L′", Self.curve(whites: -100).logStages(4), 3.0, 1e-12),
            ("whites Y=1 w=−100 → Y′", Self.curve(whites: -100).luminanceMap(1), 0.713524, 5e-7),
            ("whites L=1 any w → 1", Self.curve(whites: 100).logStages(1), 1.0, 1e-12),
            ("blacks L=−4.5 b=+100 → L′", Self.curve(blacks: 100).logStages(-4.5), -4.0, 1e-12),
            ("blacks L=−4.5 b=+100 → Y′", Self.curve(blacks: 100).luminanceMap(Self.gray * exp2(-4.5)), 0.01125, 1e-9),
            ("blacks L=−7 b=+100 → L′", Self.curve(blacks: 100).logStages(-7), -6.0, 1e-12),
            ("blacks Y₁=0.0028125 b=−100 → Y′", Self.curve(blacks: -100).blackPointStage(0.0028125), 1.2085e-4, 5e-9),
            ("blacks Y₁=0.0028125 b=−50 → Y′", Self.curve(blacks: -50).blackPointStage(0.0028125), 0.00162598, 5e-9),
            ("blacks Y₁=0.0225 b=−100 unchanged", Self.curve(blacks: -100).blackPointStage(0.0225), 0.0225, 1e-15),
            ("blacks Y₁=0.0027 b=−100 crushed", Self.curve(blacks: -100).blackPointStage(0.0027), -7.2e-7, 1e-7),
            // ADR-086 rule G (before: the shift T(F) − F = −0.0028125): at Y = 0 the pixel is the neutral
            // T(F) = F − β(1 − S(F/(8β))) = −0.0028125 + 2⁻²⁰ + 1.5e-11 for β = 0.0028125.
            ("blacks Y=0 b=−100 → the neutral T(F)", Self.curve(blacks: -100).apply(0, 0, 0).r, -0.00281154631, 5e-11),
        ]
        var report: [[String: Any]] = []
        for (name, got, expected, tolerance) in rows {
            #expect(abs(got - expected) <= tolerance, "\(name): got \(got), sheet \(expected)")
            report.append(["name": name, "got": got, "sheet": expected, "tolerance": tolerance])
        }
        #expect(try abs(Self.curve(contrast: 100).contrastGainMinusOne - (exp2(0.6) - 1)) < 1e-15)
        #expect(abs(BasicToneCurve.whiteEV - log2(1 / 0.18)) < 1e-15)
        writeS09Evidence("T-FIX-sheet-fixtures.json", ["rows": report])
    }

    @Test("T-FIX: the independent oracle reproduces the sheet's values itself (its selftest)")
    func oracleSelftest() throws {
        let result = try S09Oracle.call("selftest")
        #expect(result["result"] as? String == "PASS", "\(result)")
        #expect((result["checks"] as? [[String: Any]])?.count ?? 0 >= 24)
    }

    static let agreementValues = [-100, -50, -5, 0, 5, 50, 100]
    static let agreementPixels: [[Double]] = [
        [0.18, 0.18, 0.18], [0.36, 0.36, 0.36], [0.09, 0.09, 0.09], [1, 1, 1], [0.0028125, 0.0028125, 0.0028125],
        [0.0027, 0.0027, 0.0027], [0.30, 0.18, 0.06], [1.4, 0.9, 0.2], [0.02, 0.1, 0.3], [4.0, 3.5, 3.0],
        [0, 0, 0], [-0.01, 0.002, 0.001], [1e-7, 1e-7, 1e-7], [0.9, -0.05, 0.4], [2047, 2047, 2047],
    ]

    @Test("T-FIX: the CPU reference agrees with the independent oracle to 1e-9 on 7³ slider combinations × 15 pixels")
    func oracleAgreement() throws {
        var cases: [[String: Any]] = []
        var expectations: [(BasicToneCurve, [Double])] = []
        for c in Self.agreementValues {
            for w in Self.agreementValues {
                for b in Self.agreementValues {
                    let curve = try Self.curve(contrast: c, whites: w, blacks: b)
                    for pixel in Self.agreementPixels {
                        cases.append(["name": "c\(c) w\(w) b\(b)", "ev": 0, "contrast": c, "whites": w, "blacks": b, "rgb": pixel])
                        expectations.append((curve, pixel))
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
            // Identity is no node at all (the oracle's `develop` and the graph both bypass).
            let ours = curve == S09ToneOperatorTests.identityCurve
                ? (pixel[0], pixel[1], pixel[2]) : curve.apply(pixel[0], pixel[1], pixel[2])
            for (a, b) in zip([ours.0, ours.1, ours.2], oracle) {
                let error = abs(a - b) / max(1, abs(b))
                worst = max(worst, error)
                if error > 1e-9 { mismatches += 1 }
            }
        }
        #expect(mismatches == 0, "worst relative error \(worst)")
        writeS09Evidence("T-FIX-oracle-agreement.json", ["cases": cases.count, "worstError": worst, "tolerance": 1e-9])
    }

    static let identityCurve = try! BasicToneCurve(.identity)

    // MARK: T-MONO (build-time; never a runtime rejection)

    /// The minimum finite-difference slope of L → L′ over a grid of slider values and
    /// `points` values of L on [−12, 8].
    static func minimumSlope(step: Int, points: Int) throws -> (slope: Double, at: [Int]) {
        let values = Array(stride(from: -100, through: 100, by: step))
        let delta = 20.0 / Double(points - 1)
        var worst = Double.infinity
        var at: [Int] = []
        for c in values {
            for w in values {
                for b in values where b >= 0 {
                    let curve = try Self.curve(contrast: c, whites: w, blacks: b)
                    var previous = curve.logStages(-12)
                    for index in 1..<points {
                        let current = curve.logStages(-12 + Double(index) * delta)
                        let slope = (current - previous) / delta
                        if slope < worst {
                            worst = slope
                            at = [c, w, b]
                        }
                        previous = current
                    }
                }
            }
        }
        return (worst, at)
    }

    @Test("T-MONO: dL′/dL ≥ 0.2 over the 9×9×5 grid of Contrast, Whites, Blacks ≥ 0 × 4,001 L points; the black point's slope is ≥ 1")
    func slopeGrid() throws {
        let production = try Self.minimumSlope(step: 25, points: 4001)
        #expect(production.slope >= 0.2, "minimum slope \(production.slope) at \(production.at)")
        // Analytic bounds of the three stages: Contrast ≥ min(1, k) = 2^−0.6, Whites ≥ 0.5, Blacks ≥ 0.5.
        #expect(production.slope >= exp2(-0.6) * 0.5 * 0.5 - 1e-6)
        // Negative Blacks: Y′ grows at least as fast as Y₁ (dY′/dY₁ = 1 + S′/8 ≥ 1).
        var blackPointMinimum = Double.infinity
        for b in stride(from: -100, to: 0, by: 25) {
            let curve = try Self.curve(blacks: b)
            var previous = curve.blackPointStage(0)
            for index in 1...4000 {
                let current = curve.blackPointStage(Double(index) * 0.05 / 4000)
                blackPointMinimum = min(blackPointMinimum, (current - previous) / (0.05 / 4000))
                previous = current
            }
        }
        #expect(blackPointMinimum >= 1 - 1e-9, "\(blackPointMinimum)")
        // The independent oracle finds the same minimum on the same grid.
        let oracle = try S09Oracle.call("grid", spec: ["step": 25, "points": 4001, "reserved": false])
        let oracleSlope = try #require((oracle["minimumSlope"] as? NSNumber)?.doubleValue)
        #expect(abs(oracleSlope - production.slope) < 1e-9, "oracle \(oracleSlope), reference \(production.slope)")
        #expect(((oracle["blackPointMinimumSlope"] as? NSNumber)?.doubleValue ?? 0) >= 1 - 1e-9)
        writeS09Evidence("T-MONO-slope-grid.json", [
            "minimumSlope": production.slope, "at": production.at, "oracleMinimumSlope": oracleSlope,
            "blackPointMinimumSlope": blackPointMinimum, "threshold": 0.2, "grid": "9 x 9 x 5 x 4001",
        ])
    }

    @Test("T-MONO (oracle, five fields): the sheet's 9⁵ grid with Highlights and Shadows stays ≥ 0.2; the minimum is 0.2512",
          .timeLimit(.minutes(10)))
    func fiveFieldSlopeGridOracle() throws {
        // S09b: Highlights and Shadows are the global curve (B = L), so this grid is the production
        // operator's. The CPU reference's own grid is S09bHighlightsShadowsTests.
        let oracle = try S09Oracle.call("grid", spec: ["step": 25, "points": 4001, "reserved": true])
        let slope = try #require((oracle["minimumSlope"] as? NSNumber)?.doubleValue)
        #expect(slope >= 0.2, "\(oracle)")
        #expect(abs(slope - 0.2512) < 1e-3, "the sheet's worst case (h −100, s +100, c −100, w −100): \(oracle)")
        #expect((oracle["combinations"] as? NSNumber)?.intValue == 9 * 9 * 9 * 9 * 5)
        writeS09Evidence("T-MONO-five-field-grid-oracle.json", oracle)
    }

    // MARK: T-GRAY, T-RATIO, T-FLOOR

    @Test("T-GRAY: Y = 0.18 maps to 0.18 for every combination of Contrast, Whites and Blacks in steps of 25")
    func middleGray() throws {
        var worst = 0.0
        for c in stride(from: -100, through: 100, by: 25) {
            for w in stride(from: -100, through: 100, by: 25) {
                for b in stride(from: -100, through: 100, by: 25) {
                    let curve = try Self.curve(contrast: c, whites: w, blacks: b)
                    worst = max(worst, abs(curve.luminanceMap(Self.gray) - Self.gray))
                    let pixel = curve.apply(Self.gray, Self.gray, Self.gray)
                    worst = max(worst, abs(pixel.r - Self.gray), abs(pixel.g - Self.gray), abs(pixel.b - Self.gray))
                }
            }
        }
        #expect(worst <= 1e-15, "\(worst)")
    }

    @Test("T-RATIO: every channel scales by the same factor; a crushed pixel becomes neutral non-positive")
    func ratioPreservation() throws {
        let curve = try Self.curve(contrast: 40, whites: -30, blacks: 20)
        let pixel = curve.apply(0.30, 0.18, 0.06)
        let y = BasicToneCurve.luminance(0.30, 0.18, 0.06)
        let factor = curve.luminanceMap(y) / y
        #expect(abs(pixel.r - 0.30 * factor) < 1e-15 && abs(pixel.g - 0.18 * factor) < 1e-15 && abs(pixel.b - 0.06 * factor) < 1e-15)
        #expect(abs(BasicToneCurve.luminance(pixel.r, pixel.g, pixel.b) - curve.luminanceMap(y)) < 1e-15, "the output luminance is T(Y)")
        // A saturated dark pixel driven below the black point: all three channels equal and ≤ 0.
        let crush = try Self.curve(blacks: -100)
        let dark = crush.apply(0.004, 0.0015, 0.0005)
        #expect(BasicToneCurve.luminance(0.004, 0.0015, 0.0005) < 0.0027)
        #expect(dark.r == dark.g && dark.g == dark.b && dark.r <= 0)
        // Above the knee (Y₁ ≥ 8β) negative Blacks change nothing.
        let untouched = crush.apply(0.05, 0.03, 0.02)
        #expect(untouched.r == 0.05 && untouched.g == 0.03 && untouched.b == 0.02)
    }

    @Test("T-FLOOR (ADR-086 rule G): a pixel at or below F = 2⁻²⁰ (zero or negative luminance) takes the gain of the floor, max(T(F), 0)/F, and the neutral min(T(F), 0)")
    func floorBranch() throws {
        #expect(BasicToneCurve.floor == 0x1p-20)
        let lift = try Self.curve(blacks: 100)
        // Blacks +100 lifts the floor by one stop: T(F) = 2F, so the gain of the floor is 2
        // (before ADR-086: every channel + (T(F) − F) = + F).
        #expect(abs(lift.luminanceMap(BasicToneCurve.floor) - 2 * BasicToneCurve.floor) < 1e-18)
        let negative = lift.apply(-0.01, 0.002, 0.001)
        #expect(BasicToneCurve.luminance(-0.01, 0.002, 0.001) < 0)
        #expect(abs(negative.r - (-0.02)) < 1e-15 && abs(negative.g - 0.004) < 1e-15 && abs(negative.b - 0.002) < 1e-15)
        // The two branches meet at Y = F for a neutral pixel.
        let f = BasicToneCurve.floor
        for curve in [try Self.curve(contrast: 100), try Self.curve(blacks: -100), try Self.curve(contrast: -60, whites: 40, blacks: 100)] {
            let below = curve.apply(f, f, f)
            let above = curve.apply(f.nextUp, f.nextUp, f.nextUp)
            #expect(abs(below.r - above.r) < 1e-12)
            #expect(abs(below.r - curve.luminanceMap(f)) < 1e-18)
        }
        // Black with Blacks −100 is crushed to the neutral T(F) = −β + F + β·S(F/(8β)) = −0.00281154631 on every
        // channel (ADR-086 rule G; before, black was shifted by T(F) − F = −β = −0.0028125).
        let crush = try Self.curve(blacks: -100).apply(0, 0, 0)
        #expect(abs(crush.r + 0.00281154631) < 5e-11 && crush.r == crush.g && crush.g == crush.b)
    }

    // MARK: T-ID and the refusals

    @Test("T-ID: all five values 0 → no tone node, the S04 path, the input image itself at EV 0")
    func identity() throws {
        #expect(DevelopGraph.nodes(DevelopValues(exposure: .zero, basicTone: .identity)).isEmpty)
        #expect(DevelopGraph.nodes(DevelopValues(exposure: .clamping(hundredths: 37), basicTone: .identity)) == [.exposure(hundredths: 37)])
        let tone = try BasicToneValues(contrast: 12, version: 1)
        #expect(DevelopGraph.nodes(DevelopValues(exposure: .clamping(hundredths: 37), basicTone: tone)) == [.exposure(hundredths: 37), .basicTone(tone)])
        #expect(DevelopGraph.nodes(DevelopValues(exposure: .zero, basicTone: tone)) == [.basicTone(tone)])
        // The slot list and the graph version are G3's (G3GraphSlotTests); here: exposure runs
        // before Basic tone, and white balance (available since S08) is a provider-stage operation:
        // it never adds a graph node.
        #expect(DevelopGraph.Slot.exposure < DevelopGraph.Slot.basicTone && DevelopGraph.Slot.providerDecode < DevelopGraph.Slot.exposure)
        #expect(GraphRegistry.isAvailable(.whiteBalance) && GraphRegistry.isAvailable(.exposure) && GraphRegistry.isAvailable(.basicTone))
        let balanced = DevelopValues(exposure: .clamping(hundredths: 37), whiteBalance: .clamping(temperature: 5300, tint: 16))
        #expect(DevelopGraph.nodes(balanced) == [.exposure(hundredths: 37)])

        let input: [Float] = [0.02, 0.1, 0.3, 1, 1.4, 0.9, 0.2, 1, -0.125, 0, 2047, 1]
        let image = Pixels.image(input, width: 3, colorSpace: WorkingSpaces.linearRec2020)
        // No kernels are needed (or touched) for an identity tone.
        #expect(try DevelopGraph.apply(DevelopValues(exposure: .zero, basicTone: .identity), to: image) === image)
        let exposure = ExposureValue.clamping(hundredths: -137)
        let v2 = Pixels.renderFloat(try DevelopGraph.apply(DevelopValues(exposure: exposure, basicTone: .identity), to: image),
                                    context: S04ExposureAndKernelTests.floatContext, width: 3, colorSpace: WorkingSpaces.linearRec2020)
        let v1 = Pixels.renderFloat(DevelopGraph.apply(exposure: exposure, to: image),
                                    context: S04ExposureAndKernelTests.floatContext, width: 3, colorSpace: WorkingSpaces.linearRec2020)
        #expect(zip(v1, v2).allSatisfy { $0.bitPattern == $1.bitPattern }, "a v1 recipe renders bit-identically under the current graph")
    }

    @Test("A missing kernel is an error, never a skip (Highlights and Shadows included: they are tone nodes since S09b)")
    func refusals() throws {
        let image = Pixels.image([0.18, 0.18, 0.18, 1], width: 1, colorSpace: WorkingSpaces.linearRec2020)
        for field in ToneField.allCases {
            let tone = BasicToneValues.identity.with(field, 25)
            #expect(caughtPhotoError { _ = try BasicToneCurve(tone) } == nil, "\(field) has a curve")
            let error = caughtPhotoError { _ = try DevelopGraph.apply(DevelopValues(exposure: .zero, basicTone: tone), to: image, kernels: nil) }
            #expect(error?.code == .resourceUnavailable, "\(field): no kernel library, the tone operation is not skipped")
        }
    }

    @Test("Kernel uniforms: p0 = (2^EV, k − 1, w/100, b/100 lift), p1 = (β, 0, h/100, s/100)")
    func kernelParameters() throws {
        let lift = try Self.curve(contrast: 50, whites: -20, blacks: 40).kernelParameters(exposureScale: 2)
        #expect(lift.p0 == [2, Float(exp2(0.6 * Double(50) / 100) - 1), Float(Double(-20) / 100), Float(Double(40) / 100)])
        #expect(lift.p1[0] == 0 && lift.p1[2] == 0 && lift.p1[3] == 0, "no black point for Blacks ≥ 0; Highlights and Shadows are 0")
        let local = try BasicToneCurve(try BasicToneValues(highlights: -30, shadows: 18, version: 1)).kernelParameters(exposureScale: 1)
        #expect(local.p0 == [1, 0, 0, 0] && local.p1[2] == Float(-0.3) && local.p1[3] == Float(0.18))
        let crush = try Self.curve(blacks: -100)
        let parameters = crush.kernelParameters(exposureScale: 1)
        // ADR-086: p1.y (the additive floor shift before) is no longer read by the kernel and is 0.
        #expect(parameters.p0 == [1, 0, 0, 0] && parameters.p1[0] == Float(0.0028125) && parameters.p1[1] == 0)
        #expect(lift.p1[1] == 0 && local.p1[1] == 0)
    }

    // MARK: T-PREC (GPU versus CPU)

    static let precisionTones: [(Int, Int, Int)] = [
        (100, 0, 0), (-100, 0, 0), (0, 100, 0), (0, -100, 0), (0, 0, 100), (0, 0, -100), (24, 9, -5), (-100, 100, 100), (100, -100, -100),
    ]

    /// A row of pixels with log luminance on [−12, +8] EV in steps of 1/16, neutral and colored,
    /// plus zero, a negative-luminance pixel and one below the floor.
    static func precisionPixels() -> [Float] {
        var rgba: [Float] = []
        for step in 0...320 {
            let y = Float(0.18 * exp2(-12 + Double(step) / 16))
            rgba += [y, y, y, 1]
            rgba += [y * 1.6, y * 0.9, y * 0.25, 1]
        }
        rgba += [0, 0, 0, 1, -0.01, 0.002, 0.001, 1, 5e-7, 5e-7, 5e-7, 1]
        return rgba
    }

    /// The index of the sub-floor test pixel (−0.01, 0.002, 0.001) in `precisionPixels()` (the second to last).
    static func subFloorTestPixel(width: Int) -> Int { width - 2 }

    /// |L′gpu − L′cpu| in EV where both luminances are above the floor, else the absolute difference.
    static func toneError(gpu: [Float], index: Int, cpu: (r: Double, g: Double, b: Double)) -> (ev: Double, absolute: Double) {
        let gpuY = BasicToneCurve.luminance(Double(gpu[index]), Double(gpu[index + 1]), Double(gpu[index + 2]))
        let cpuY = BasicToneCurve.luminance(cpu.r, cpu.g, cpu.b)
        let absolute = max(abs(Double(gpu[index]) - cpu.r), abs(Double(gpu[index + 1]) - cpu.g), abs(Double(gpu[index + 2]) - cpu.b))
        guard gpuY > 1e-5, cpuY > 1e-5 else { return (0, absolute) }
        return (abs(log2(gpuY / cpuY)), absolute)
    }

    @Test("T-PREC: trBasicTone (float32) is within 1e-3 EV of the CPU reference on L ∈ [−12, +8], with and without exposure")
    func gpuPrecision() throws {
        let url = try #require(photoImagingMetallib, "run through Scripts/test-unit.sh (it builds PhotoImaging.metallib)")
        let kernels = try PhotoImagingKernels(metallibURL: url)
        let input = Self.precisionPixels()
        let width = input.count / 4
        let image = Pixels.image(input, width: width, colorSpace: WorkingSpaces.linearRec2020)
        var report: [[String: Any]] = []
        for hundredths in [0, 137, -250] {
            let exposure = ExposureValue.clamping(hundredths: hundredths)
            let scale = Double(exposure.linearScale)
            for (c, w, b) in Self.precisionTones {
                let tone = try BasicToneValues(contrast: c, whites: w, blacks: b, version: 1)
                let curve = try BasicToneCurve(tone)
                let output = Pixels.renderFloat(try DevelopGraph.apply(DevelopValues(exposure: exposure, basicTone: tone), to: image, kernels: kernels),
                                                context: S04ExposureAndKernelTests.floatContext, width: width, colorSpace: WorkingSpaces.linearRec2020)
                var worstEV = 0.0, worstAbsolute = 0.0
                for pixel in 0..<width {
                    let index = pixel * 4
                    // The kernel multiplies in float32 first, exactly like the exposure node.
                    let cpu = curve.apply(Double(input[index] * Float(scale)), Double(input[index + 1] * Float(scale)), Double(input[index + 2] * Float(scale)))
                    let error = Self.toneError(gpu: output, index: index, cpu: cpu)
                    worstEV = max(worstEV, error.ev)
                    let cpuY = BasicToneCurve.luminance(cpu.r, cpu.g, cpu.b)
                    // ADR-086 item 5: the sub-floor test pixel (−0.01, 0.002, 0.001) is scaled by the gain of the
                    // floor. Where that gain is positive and leaves it a (negative) luminance beyond the near-zero
                    // limit, it is held to T-PREC's relative bound (1e-3 EV on the luminance), like a pixel above
                    // the floor; with a gain of 0 (crushed: the neutral T(F)) the absolute bound stays.
                    if pixel == Self.subFloorTestPixel(width: width), curve.luminanceMap(BasicToneCurve.floor) > 0, cpuY < -1e-5 {
                        let gpuY = BasicToneCurve.luminance(Double(output[index]), Double(output[index + 1]), Double(output[index + 2]))
                        worstEV = max(worstEV, gpuY < 0 ? abs(log2(gpuY / cpuY)) : .infinity)
                    } else if cpuY <= 1e-5 {
                        // Near zero output (crushed or below the floor) the bound is absolute.
                        worstAbsolute = max(worstAbsolute, error.absolute)
                    }
                    #expect(output[index + 3] == input[index + 3], "alpha passes through")
                }
                #expect(worstEV <= 1e-3, "EV \(exposure.ev) tone \(tone): \(worstEV) EV")
                #expect(worstAbsolute <= 2e-6, "EV \(exposure.ev) tone \(tone): \(worstAbsolute) near zero")
                report.append(["ev": exposure.ev, "contrast": c, "whites": w, "blacks": b, "worstEV": worstEV, "worstAbsoluteNearZero": worstAbsolute])
            }
        }
        writeS09Evidence("T-PREC-gpu-vs-cpu-float.json", ["cases": report, "toleranceEV": 1e-3, "pixels": width])
    }

    @Test("T-PREC: through the app's half-float graph path the bound holds plus one half-precision ulp")
    func gpuPrecisionHalf() async throws {
        let url = try #require(photoImagingMetallib, "run through Scripts/test-unit.sh (it builds PhotoImaging.metallib)")
        let kernels = try PhotoImagingKernels(metallibURL: url)
        // Stored as the fit surface stores it: half floats.
        let input = Self.precisionPixels().map { Float(Float16($0)) }
        let width = input.count / 4
        let image = Pixels.halfImage(input, width: width, colorSpace: WorkingSpaces.linearRec2020)
        var worst = 0.0
        for (c, w, b) in Self.precisionTones {
            let tone = try BasicToneValues(contrast: c, whites: w, blacks: b, version: 1)
            let curve = try BasicToneCurve(tone)
            let exposure = ExposureValue.clamping(hundredths: 50)
            let applied = try DevelopGraph.apply(DevelopValues(exposure: exposure, basicTone: tone), to: image, kernels: kernels)
            let texture = try S04ExposureAndKernelTests.renderContext.makeSurfaceTexture(width: width, height: 1)
            _ = try await S04ExposureAndKernelTests.renderContext.renderGraph(
                applied, from: CGRect(x: 0, y: 0, width: width, height: 1), into: texture, colorSpace: WorkingSpaces.linearRec2020, clamped: false
            )
            let output = readTexture(texture).map { Float($0) }
            for pixel in 0..<width {
                let index = pixel * 4
                let scale = exposure.linearScale
                let cpu = curve.apply(Double(input[index] * scale), Double(input[index + 1] * scale), Double(input[index + 2] * scale))
                for (channel, expected) in [cpu.r, cpu.g, cpu.b].enumerated() {
                    // 1e-3 EV as a relative bound (2^0.001 − 1), plus one half ulp of the stored value.
                    let bound = abs(expected) * (exp2(1e-3) - 1) + Double(Float(Float16(Float(expected)).ulp)) + 2e-6
                    let error = abs(Double(output[index + channel]) - expected)
                    worst = max(worst, error / bound)
                    #expect(error <= bound, "tone \(tone) pixel \(pixel) channel \(channel): \(output[index + channel]) vs \(expected)")
                }
            }
        }
        writeS09Evidence("T-PREC-gpu-vs-cpu-half.json", ["worstErrorOverBound": worst, "pixels": width])
    }

    // MARK: T-TILE

    @Test("T-TILE: the tone pass rendered whole equals the same image rendered in 512-row bands, bit for bit")
    func tiles() throws {
        let url = try #require(photoImagingMetallib, "run through Scripts/test-unit.sh (it builds PhotoImaging.metallib)")
        let kernels = try PhotoImagingKernels(metallibURL: url)
        let width = 64, height = 1300
        var rgba = [Float](repeating: 1, count: width * height * 4)
        var state: UInt64 = 0x5EED_0909
        for pixel in 0..<(width * height) {
            for channel in 0..<3 {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                // Log-uniform on about [−12, +4] EV around middle gray, with a few negatives.
                let unit = Double(state >> 11) / Double(1 << 53)
                rgba[pixel * 4 + channel] = Float(0.18 * exp2(-12 + 16 * unit)) * (pixel % 97 == 0 && channel == 2 ? -1 : 1)
            }
        }
        let image = Pixels.image(rgba, width: width, colorSpace: WorkingSpaces.linearRec2020)
        let tone = try BasicToneValues(contrast: 35, whites: -20, blacks: -60, version: 1)
        let applied = try DevelopGraph.apply(DevelopValues(exposure: .clamping(hundredths: 33), basicTone: tone), to: image, kernels: kernels)
        let context = S04ExposureAndKernelTests.renderContext.exportGraphContext
        let whole = Pixels.renderFloat(applied, context: context, width: width, height: height, colorSpace: WorkingSpaces.linearRec2020)
        var banded = [Float](repeating: .nan, count: width * height * 4)
        var top = 0
        while top < height {
            let rows = min(512, height - top)
            // Core Image rows are bottom-up; a bitmap is written top row first.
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
        writeS09Evidence("T-TILE-bands.json", ["width": width, "height": height, "bandRows": 512, "differingValues": differing])
    }
}
