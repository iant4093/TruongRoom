import CoreImage
import Foundation
import Metal
import Testing
import PhotoContracts
import PhotoDomain
@_spi(Testing) @testable import PhotoImaging

let s12Evidence: URL? = ProcessInfo.processInfo.environment["TR_S12_EVIDENCE"].flatMap {
    $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true)
}

/// Writes a JSON evidence file when `--s12-evidence` was given.
func writeS12Evidence(_ name: String, _ object: Any) {
    guard let s12Evidence, JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return }
    try? FileManager.default.createDirectory(at: s12Evidence, withIntermediateDirectories: true)
    try? data.write(to: s12Evidence.appending(path: name))
}

/// The independent S12 oracle (Tests/IndependentVerifier/s12_grade.py): standard-library Python,
/// Float64, no code shared with PhotoImaging; run in its own process.
enum S12Oracle {
    static let script = repositoryRoot.appending(path: "Tests/IndependentVerifier/s12_grade.py").path(percentEncoded: false)

    static func call(_ arguments: [String], spec: [String: Any]? = nil) throws -> [String: Any] {
        var all = ["-B", script] + arguments
        var specURL: URL?
        if let spec {
            let url = FileManager.default.temporaryDirectory.appending(path: "s12-spec-\(UUID().uuidString).json")
            try JSONSerialization.data(withJSONObject: spec).write(to: url)
            all.append(url.path(percentEncoded: false))
            specURL = url
        }
        defer { if let specURL { try? FileManager.default.removeItem(at: specURL) } }
        let result = try S09Oracle.run("/usr/bin/python3", all)
        guard result.status == 0, let object = try JSONSerialization.jsonObject(with: result.stdout) as? [String: Any] else {
            throw S09Oracle.Unavailable(description: "s12_grade.py \(arguments) exit \(result.status): \(result.stderr.suffix(400))")
        }
        return object
    }

    static func doubles(_ value: Any?) -> [Double] { (value as? [NSNumber])?.map(\.doubleValue) ?? [] }
    static func double(_ value: Any?) -> Double { (value as? NSNumber)?.doubleValue ?? .nan }

    /// The oracle's spelling of grade values: `{"shadows":[hue,sat,lum],…,"balance","blending"}`.
    static func spec(_ values: ColorGradeValues) -> [String: Any] {
        var out: [String: Any] = ["balance": values.balance, "blending": values.blending]
        for range in GradeRange.allCases {
            out[range.rawValue] = [values[range].hue, values[range].saturation, values[range].luminance]
        }
        return out
    }
}

/// OP-GRADE-1 (S12): the CPU reference against the operator sheet's printed values and the
/// independent oracle (FIX), the Lightroom hue → Oklab anchor map, the tonal weights as a
/// partition of unity, the Balance direction, the luminance slope (MONO), neutral preservation
/// (NEUT), black protection, identity and the graph node (T-ID), the GPU kernel against the CPU
/// reference (T-OK), bands (T-TILE) and the engine.
@Suite("S12 imaging: color grading (FIX, hue map, partition, MONO, NEUT, T-ID, T-OK, T-TILE), engine", .serialized)
struct S12GradeOperatorTests {
    typealias Vector = Oklab.Vector

    static let pixel = Vector(0.30, 0.18, 0.06)

    static func range(_ hue: Int = 0, _ saturation: Int = 0, _ luminance: Int = 0) throws -> GradeRangeValues {
        try GradeRangeValues(hue: hue, saturation: saturation, luminance: luminance)
    }

    /// The operator sheet's fixture: shadows (220, 20, 0), highlights (40, 25, 0), balance +20, blending 50.
    static func sheetFixture() throws -> ColorGradeValues {
        try ColorGradeValues(shadows: try range(220, 20), highlights: try range(40, 25), balance: 20, blending: 50)
    }

    static func near(_ a: Vector, _ b: Vector, _ tolerance: Double) -> Bool {
        abs(a.x - b.x) <= tolerance && abs(a.y - b.y) <= tolerance && abs(a.z - b.z) <= tolerance
    }

    /// A deterministic set of grade values covering every field (never the identity).
    static func randomValues(_ rng: inout S10Random) throws -> ColorGradeValues {
        func integer(_ low: Int, _ high: Int) -> Int { low + Int(rng.next() % UInt64(high - low + 1)) }
        var ranges: [GradeRangeValues] = []
        for _ in 0..<4 {
            // About one range in four has no tint, one in three no luminance.
            let saturation = rng.next() % 4 == 0 ? 0 : integer(1, 100)
            let luminance = rng.next() % 3 == 0 ? 0 : integer(-100, 100)
            ranges.append(try range(integer(0, 359), saturation, luminance))
        }
        return try ColorGradeValues(shadows: ranges[0], midtones: ranges[1], highlights: ranges[2], global: ranges[3],
                                    balance: integer(-100, 100), blending: integer(0, 100))
    }

    // MARK: The one constants table

    @Test("One table: the grading constants are the table's; the kernel takes its numbers from the generated header")
    func constantsTable() throws {
        let generator = repositoryRoot.appending(path: "Scripts/gen-color-constants.sh").path(percentEncoded: false)
        let check = try S09Oracle.run("/bin/zsh", [generator, "--check-swift"])
        #expect(check.status == 0, "ColorConstants.generated.swift is stale: \(check.stderr)")
        let header = FileManager.default.temporaryDirectory.appending(path: "s12-constants-\(UUID().uuidString).h")
        defer { try? FileManager.default.removeItem(at: header) }
        let made = try S09Oracle.run("/bin/zsh", [generator, "--metal", header.path(percentEncoded: false)])
        #expect(made.status == 0, "\(made.stderr)")
        let text = try String(contentsOf: header, encoding: .utf8)
        func numbers(_ name: String) throws -> [Double] {
            let line = try #require(text.split(separator: "\n").first { $0.hasPrefix("#define \(name) ") }, "\(name) is not in the header")
            return line.dropFirst("#define \(name) ".count).split(whereSeparator: { !"0123456789.-e".contains($0) }).compactMap { Double($0) }
        }
        let beta = try numbers("TR_GRADE_TONE_BETA"), black = try numbers("TR_GRADE_BLACK_WIDTH")
        #expect(beta == [ColorGradeOperator.beta] && black == [ColorGradeOperator.blackWidth])
        let anchors = try numbers("TR_GRADE_HUE_ANCHORS")
        #expect(anchors == GradeHueMap.lightroomAnchors && anchors == [0, 30, 60, 120, 180, 240, 270, 300])
        // The sheet's numbers (section 3).
        #expect(ColorGradeOperator.beta == 0.1 && ColorGradeOperator.chromaGain == 0.08 && ColorGradeOperator.blackWidth == 0.15)
        #expect(ColorGradeOperator.luminanceGain == 0.1 && ColorGradeOperator.balanceCenter == 0.5 && ColorGradeOperator.balanceShift == 0.25)
        #expect(ColorGradeOperator.blendingFloor == 0.05 && ColorGradeOperator.widthScale == 0.5)
        #expect(abs(ColorGradeOperator.luminanceHalfWidth - 0.5) <= 1e-15, "the luminance weights use Blending 100")
        // The kernel types none of them: every decimal literal in its code is 1.0.
        let shader = try String(contentsOf: repositoryRoot.appending(path: "Packages/PhotoCore/Sources/PhotoImaging/Shaders/TRGradeKernels.ci.metal"),
                                encoding: .utf8)
        let code = shader.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        for literal in ["0.08", "0.15", "0.25", "0.05", "0.1", "0.5", "29.23", "360"] {
            #expect(!code.contains(literal), "\(literal) is typed in the shader instead of coming from the table or a uniform")
        }
        #expect(code.contains("TR_GRADE_TONE_BETA") && code.contains("TR_GRADE_BLACK_WIDTH") && code.contains("trOklabFromRGB"))
        // It is part of the one translation unit, after the color kernels it depends on.
        let root = try String(contentsOf: repositoryRoot.appending(path: "Packages/PhotoCore/Sources/PhotoImaging/Shaders/TRKernels.ci.metal"),
                              encoding: .utf8)
        let colorInclude = try #require(root.range(of: #"#include "TRColorKernels.ci.metal""#))
        let gradeInclude = try #require(root.range(of: #"#include "TRGradeKernels.ci.metal""#))
        #expect(colorInclude.upperBound <= gradeInclude.lowerBound)
    }

    // MARK: The Lightroom hue → Oklab hue map (C-12)

    @Test("Hue map: nine anchors on the band centers, strictly increasing, periodic; the sheet's examples; the oracle on all 360 hues")
    func hueMap() throws {
        #expect(GradeHueMap.anchors.count == 9 && GradeHueMap.oklabAnchors == HueBands.centers)
        let expected: [(Double, Double)] = [(0, 29.23), (30, 52.77), (60, 109.79), (120, 142.51), (180, 194.81), (240, 264.06), (270, 293.77),
                                            (300, 328.35), (360, 389.23)]
        for (anchor, pair) in zip(GradeHueMap.anchors, expected) {
            #expect(anchor.lightroom == pair.0 && abs(anchor.oklab - pair.1) <= 1e-12)
        }
        for (hue, oklab) in expected.dropLast() {
            #expect(abs(GradeHueMap.oklabHue(lightroomHue: hue) - oklab) <= 1e-12, "anchor \(hue)")
        }
        // The sheet's examples: 47 → 85.08°, 215 → 235.21°, 0 → 29.23°.
        #expect(abs(GradeHueMap.oklabHue(lightroomHue: 47) - 85.08) <= 0.005 && abs(GradeHueMap.oklabHue(lightroomHue: 215) - 235.21) <= 0.005)
        #expect(abs(GradeHueMap.oklabHue(lightroomHue: 0) - 29.23) <= 1e-12)
        // Strictly increasing around the circle (unwrapped), on a 0.1° wheel: neighboring hues never swap.
        var previous = GradeHueMap.oklabHue(lightroomHue: 0)
        var least = Double.infinity, greatest = -Double.infinity
        for step in 1...3600 {
            var current = GradeHueMap.oklabHue(lightroomHue: Double(step) / 10)
            while current < previous - 180 { current += 360 }
            let slope = (current - previous) / 0.1
            least = min(least, slope)
            greatest = max(greatest, slope)
            previous = current
        }
        #expect(least > 0.54 && greatest < 1.91, "slopes \(least) … \(greatest)")
        #expect(abs(previous - (GradeHueMap.oklabHue(lightroomHue: 0) + 360)) <= 1e-9, "one full turn maps to one full turn")
        // Periodic, and always in [0, 360).
        for hue in [-720.0, -30, -0.5, 359.5, 360, 400, 1080.25] {
            let mapped = GradeHueMap.oklabHue(lightroomHue: hue)
            let reduced = GradeHueMap.oklabHue(lightroomHue: hue - 360 * (hue / 360).rounded(.down))
            #expect(mapped >= 0 && mapped < 360 && abs(mapped - reduced) <= 1e-9, "\(hue)")
        }
        // Lightroom's green and magenta land on the green and magenta band centers, not on Oklab 120° and 300°.
        #expect(abs(GradeHueMap.oklabHue(lightroomHue: 120) - HueBands.centers[HueBand.green.rawValue]) <= 1e-12)
        #expect(abs(GradeHueMap.oklabHue(lightroomHue: 300) - HueBands.centers[HueBand.magenta.rawValue]) <= 1e-12)
        // The independent oracle, on every integer hue.
        // (one call: 90 cases, four ranges each, saturation 0, so only the hue map is exercised).
        let hueCases: [[String: Any]] = (0..<90).map { index in
            ["rgb": [0.18, 0.18, 0.18], "shadows": [4 * index, 0, 0], "midtones": [4 * index + 1, 0, 0], "highlights": [4 * index + 2, 0, 0],
             "global": [4 * index + 3, 0, 0]]
        }
        let hueResults = try #require(try S12Oracle.call(["math"], spec: ["cases": hueCases])["results"] as? [[String: Any]])
        #expect(hueResults.count == 90)
        var worst = 0.0, compared = 0
        for (index, result) in hueResults.enumerated() {
            let hues = try #require(result["oklabHues"] as? [String: NSNumber])
            for (offset, range) in GradeRange.allCases.enumerated() {
                let oracle = try #require(hues[range.rawValue]).doubleValue
                worst = max(worst, abs(oracle - GradeHueMap.oklabHue(lightroomHue: Double(4 * index + offset))))
                compared += 1
            }
        }
        #expect(worst <= 1e-9 && compared == 360, "\(worst) over \(compared) hues")
        let single = S12Oracle.double(try S12Oracle.call(["huemap", "47"])["oklabHue"])
        #expect(abs(single - GradeHueMap.oklabHue(lightroomHue: 47)) <= 1e-9)
        let facts = try S12Oracle.call(["grid"])
        #expect(abs(S12Oracle.double(facts["hueMapMinimumSlope"]) - least) <= 1e-6 && abs(S12Oracle.double(facts["hueMapMaximumSlope"]) - greatest) <= 1e-6)
        writeS12Evidence("HUE-map.json", ["minimumSlope": least, "maximumSlope": greatest, "worstAgainstOracle": worst,
                                          "status": "structural; unverified against Lightroom (Q-10)"])
    }

    // MARK: FIX (the sheet's fixtures and the oracle)

    @Test("FIX: the sheet's fixtures (section 3) to its printed digits, and the independent oracle within 1e-9")
    func fixtures() throws {
        let fixture = ColorGradeOperator(try Self.sheetFixture())
        // Printed: L, the weights, and the outputs.
        let lightness = Oklab.lab(fromRGB: Vector(0.18, 0.18, 0.18)).x
        let weights = fixture.chromaWeights(lightness: lightness)
        #expect(abs(lightness - 0.564622) <= 5e-7)
        #expect(abs(weights.shadows - 0.087667) <= 5e-7 && abs(weights.midtones - 0.903371) <= 5e-7 && abs(weights.highlights - 0.008962) <= 5e-7)
        #expect(Self.near(fixture.apply(Vector(0.18, 0.18, 0.18)), Vector(0.1790137, 0.1802988, 0.1820106), 5e-8))
        #expect(Self.near(fixture.apply(Vector(0.02, 0.02, 0.02)), Vector(0.0171789, 0.020753, 0.0265657), 5e-8), "all shadows")
        #expect(Self.near(fixture.apply(Vector(0.7, 0.7, 0.7)), Vector(0.7329095, 0.6926343, 0.6145378), 5e-8), "all highlights")
        #expect(fixture.apply(Vector(0, 0, 0)) == Vector(0, 0, 0), "black stays black (q = 0)")
        let luminance = ColorGradeOperator(try ColorGradeValues(shadows: try Self.range(0, 0, 30), highlights: try Self.range(0, 0, -30),
                                                                balance: 0, blending: 100))
        let lifted = luminance.apply(Vector(0.18, 0.18, 0.18))
        #expect(Self.near(lifted, Vector(0.2022692, 0.2022692, 0.2022692), 5e-8), "luminance only")
        // The oracle, typed separately: the same cases and a colored pixel.
        let cases: [(String, Vector, ColorGradeValues)] = [
            ("gray 0.18", Vector(0.18, 0.18, 0.18), try Self.sheetFixture()),
            ("gray 0.02", Vector(0.02, 0.02, 0.02), try Self.sheetFixture()),
            ("gray 0.70", Vector(0.7, 0.7, 0.7), try Self.sheetFixture()),
            ("black", Vector(0, 0, 0), try Self.sheetFixture()),
            ("pixel", Self.pixel, try Self.sheetFixture()),
            ("luminance", Vector(0.18, 0.18, 0.18), try ColorGradeValues(shadows: try Self.range(0, 0, 30), highlights: try Self.range(0, 0, -30),
                                                                         blending: 100)),
            ("headroom", Vector(3.2, 2.9, 2.5), try Self.sheetFixture()),
            ("negative channel", Vector(0.4, -0.02, 0.1), try Self.sheetFixture()),
            ("all ranges", Self.pixel, try ColorGradeValues(shadows: try Self.range(220, 20, -8), midtones: try Self.range(30, 6, 4),
                                                            highlights: try Self.range(40, 25, 12), global: try Self.range(300, 3, -10),
                                                            balance: -30, blending: 30)),
        ]
        let spec: [String: Any] = ["cases": cases.map { name, rgb, values in
            var entry = S12Oracle.spec(values)
            entry["name"] = name
            entry["rgb"] = [rgb.x, rgb.y, rgb.z]
            return entry
        }]
        let results = try #require(try S12Oracle.call(["math"], spec: spec)["results"] as? [[String: Any]])
        #expect(results.count == cases.count)
        var worst = 0.0
        for ((name, rgb, values), result) in zip(cases, results) {
            let oracle = S12Oracle.doubles(result["rgb"])
            let cpu = ColorGradeOperator(values).apply(rgb)
            let error = max(abs(cpu.x - oracle[0]), abs(cpu.y - oracle[1]), abs(cpu.z - oracle[2]))
            worst = max(worst, error)
            #expect(oracle.count == 3 && error <= 1e-9, "\(name): \(cpu) vs \(oracle)")
            #expect((result["renderIdentity"] as? Bool) == values.isRenderIdentity && (result["recipeIdentity"] as? Bool) == values.isRecipeIdentity)
        }
        let selftest = try S09Oracle.run("/usr/bin/python3", ["-B", S12Oracle.script, "selftest"])
        #expect(selftest.status == 0, "the oracle's own check of the sheet's printed values: \(selftest.stderr.suffix(600))")
        writeS12Evidence("FIX-grade.json", ["cases": cases.count, "worstAgainstOracle": worst, "tolerance": 1e-9])
    }

    @Test("FIX: 2,000 random pixels with random grade values agree with the independent oracle within 1e-9 of the pixel's scale")
    func oracleAgreement() throws {
        var rng = S10Random(state: 0x0C12_A001)
        var inputs: [(Vector, ColorGradeValues)] = []
        for index in 0..<2000 {
            let level = 4 * exp2(-12 * rng.unit())
            var rgb = Vector(level * rng.unit(), level * rng.unit(), level * rng.unit())
            if index % 10 == 0 { rgb = Vector(level, level, level) }
            if index % 37 == 0 { rgb.y = -0.1 * rgb.y }
            inputs.append((rgb, try Self.randomValues(&rng)))
        }
        let spec: [String: Any] = ["cases": inputs.map { rgb, values in
            var entry = S12Oracle.spec(values)
            entry["rgb"] = [rgb.x, rgb.y, rgb.z]
            return entry
        }]
        let results = try #require(try S12Oracle.call(["math"], spec: spec)["results"] as? [[String: Any]])
        #expect(results.count == inputs.count)
        var worst = 0.0
        for ((rgb, values), result) in zip(inputs, results) {
            let oracle = S12Oracle.doubles(result["rgb"])
            let operation = ColorGradeOperator(values)
            let cpu = operation.apply(rgb)
            let scale = max(1, abs(rgb.x), abs(rgb.y), abs(rgb.z))
            worst = max(worst, max(abs(cpu.x - oracle[0]), abs(cpu.y - oracle[1]), abs(cpu.z - oracle[2])) / scale)
            // The facts the output is built from agree too.
            let lab = Oklab.lab(fromRGB: rgb)
            let weights = operation.chromaWeights(lightness: lab.x), oracleWeights = S12Oracle.doubles(result["chromaWeights"])
            #expect(abs(weights.shadows - oracleWeights[0]) <= 1e-12 && abs(weights.midtones - oracleWeights[1]) <= 1e-12
                && abs(weights.highlights - oracleWeights[2]) <= 1e-12)
            #expect(abs(ColorGradeOperator.blackProtection(lightness: lab.x) - S12Oracle.double(result["blackProtection"])) <= 1e-12)
        }
        #expect(worst <= 1e-9, "\(worst)")
        writeS12Evidence("FIX-oracle-agreement.json", ["pixels": inputs.count, "worstRelative": worst, "tolerance": 1e-9])
    }

    // MARK: The XMP field mapping against the oracle's own mapping (structural; unverified against Lightroom)

    @Test("XMP-*: the field mapping agrees with the oracle's independently typed one on presets, catalog photos and bad values")
    func xmpAgainstOracle() throws {
        let cases: [(base: ColorGradeValues, settings: [String: Int])] = [
            // A split-toning preset on a photo that was never graded (Blending stays 50).
            (.identity, ["SplitToningShadowHue": 222, "SplitToningShadowSaturation": 4, "SplitToningHighlightHue": 44,
                         "SplitToningHighlightSaturation": 11, "SplitToningBalance": 25]),
            // The same preset on an imported photo with its own Blending and a midtone tint.
            (ColorGradeValues.identity.with(.blending, 100).with(.range(.midtones, .hue), 30).with(.range(.midtones, .saturation), 7),
             ["SplitToningShadowHue": 222, "SplitToningShadowSaturation": 4, "SplitToningBalance": -15]),
            // A catalog photo's full field set; a full turn; out-of-range values reported, never clamped.
            (.identity, ["ColorGradeBlending": 100, "ColorGradeGlobalLum": -10, "ColorGradeMidtoneHue": 30, "ColorGradeMidtoneSat": 6,
                         "ColorGradeMidtoneLum": 4, "ColorGradeShadowLum": -8, "ColorGradeHighlightLum": 12, "ColorGradeGlobalHue": 360,
                         "ColorGradeGlobalSat": 3, "SplitToningHighlightSaturation": 101, "SplitToningBalance": -101]),
        ]
        for (index, item) in cases.enumerated() {
            let swift = ColorGradeXMP.applying(item.settings, to: item.base)
            let oracle = try S12Oracle.call(["xmp"], spec: ["base": S12Oracle.spec(item.base), "settings": item.settings])
            let values = try #require(oracle["values"] as? [String: Any])
            #expect(NSDictionary(dictionary: values).isEqual(to: S12Oracle.spec(swift.values)), "case \(index): \(values) vs \(swift.values)")
            #expect((oracle["applied"] as? [String]) == swift.applied, "case \(index)")
            let rejected = (oracle["rejected"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
            #expect(rejected == swift.rejected.map(\.name), "case \(index)")
            // Export writes all fourteen names in the same order with the same values.
            let settings = (oracle["settings"] as? [[String: Any]] ?? []).map { ($0["name"] as? String ?? "", ($0["value"] as? NSNumber)?.intValue ?? -999) }
            let written = ColorGradeXMP.settings(of: swift.values).map { ($0.name, $0.value) }
            #expect(settings.count == 14 && settings.map { $0.0 } == written.map { $0.0 } && settings.map { $0.1 } == written.map { $0.1 },
                    "case \(index)")
            #expect((oracle["recipeIdentity"] as? Bool) == swift.values.isRecipeIdentity && (oracle["renderIdentity"] as? Bool) == swift.values.isRenderIdentity)
        }
        writeS12Evidence("XMP-mapping.json", ["cases": cases.count, "status": "structural; unverified against Lightroom (C-11, C-15, Q-10)"])
    }

    // MARK: Tonal weights: a partition of unity; Balance; black protection

    @Test("Partition: the three tonal weights are each in [0, 1], sum to 1 and w_M ≥ 0 for every lightness, Balance and Blending")
    func weightPartition() throws {
        var leastMidtone = Double.infinity, worstSum = 0.0
        var cases = 0, outOfRange = 0, notMonotone = 0
        for balance in stride(from: -100, through: 100, by: 10) {
            for blending in stride(from: 0, through: 100, by: 5) {
                let pivot = ColorGradeOperator.pivot(balance: balance), halfWidth = ColorGradeOperator.halfWidth(blending: blending)
                var previous: ColorGradeOperator.Weights?
                for step in -200...4400 {
                    let lightness = Double(step) / 4000
                    let w = ColorGradeOperator.weights(lightness: lightness, pivot: pivot, halfWidth: halfWidth)
                    leastMidtone = min(leastMidtone, w.midtones)
                    worstSum = max(worstSum, abs(w.shadows + w.midtones + w.highlights - 1))
                    if !(w.shadows >= 0 && w.shadows <= 1 && w.highlights >= 0 && w.highlights <= 1 && w.midtones <= 1) { outOfRange += 1 }
                    // Shadows never grow and highlights never shrink as the lightness rises.
                    if let previous, !(w.shadows <= previous.shadows && w.highlights >= previous.highlights) { notMonotone += 1 }
                    previous = w
                    cases += 1
                }
                // The ends: everything below the pivot band is shadows, everything above is highlights (headroom too).
                let low = ColorGradeOperator.weights(lightness: -0.5, pivot: pivot, halfWidth: halfWidth)
                let high = ColorGradeOperator.weights(lightness: 1.6, pivot: pivot, halfWidth: halfWidth)
                #expect(low.shadows == 1 && low.midtones == 0 && low.highlights == 0 && high.highlights == 1 && high.shadows == 0)
            }
        }
        #expect(outOfRange == 0 && notMonotone == 0, "\(outOfRange) weights outside [0, 1], \(notMonotone) not monotone in the lightness")
        #expect(leastMidtone >= -1e-15, "w_M ≥ 0 always, so no clamp is needed: \(leastMidtone)")
        #expect(worstSum <= 1e-15, "\(worstSum)")
        // The pivot and the width (sheet): m = 0.5 − 0.25·b/100; h = 0.5·(0.05 + 0.95·blend/100).
        #expect(ColorGradeOperator.pivot(balance: 0) == 0.5 && ColorGradeOperator.pivot(balance: 100) == 0.25 && ColorGradeOperator.pivot(balance: -100) == 0.75)
        #expect(abs(ColorGradeOperator.halfWidth(blending: 0) - 0.025) <= 1e-15 && abs(ColorGradeOperator.halfWidth(blending: 50) - 0.2625) <= 1e-15)
        #expect(abs(ColorGradeOperator.halfWidth(blending: 100) - 0.5) <= 1e-15)
        let oracle = try S12Oracle.call(["grid"])
        #expect(S12Oracle.double(oracle["minimumMidtoneWeight"]) >= -1e-15)
        // The oracle's weights on a few lightnesses.
        let lightnesses = [-0.1, 0, 0.1, 0.3, 0.45, 0.5, 0.564622, 0.7, 0.95, 1.2]
        let result = try S12Oracle.call(["weights"], spec: ["lightness": lightnesses, "balance": 20, "blending": 50])
        let rows = try #require(result["weights"] as? [[NSNumber]])
        for (lightness, row) in zip(lightnesses, rows) {
            let w = ColorGradeOperator.weights(lightness: lightness, pivot: ColorGradeOperator.pivot(balance: 20),
                                               halfWidth: ColorGradeOperator.halfWidth(blending: 50))
            #expect(abs(w.shadows - row[0].doubleValue) <= 1e-12 && abs(w.midtones - row[1].doubleValue) <= 1e-12
                && abs(w.highlights - row[2].doubleValue) <= 1e-12, "L \(lightness)")
        }
        writeS12Evidence("PARTITION-weights.json", ["cases": cases, "leastMidtoneWeight": leastMidtone, "worstSumError": worstSum])
    }

    @Test("Balance direction (C-11): a positive Balance grows the highlight share of a 0…1 lightness ramp (0.019 / 0.269 / 0.518)")
    func balanceDirection() throws {
        func share(_ balance: Int) -> Double {
            let pivot = ColorGradeOperator.pivot(balance: balance), halfWidth = ColorGradeOperator.halfWidth(blending: 50)
            let count = (0...1000).filter { ColorGradeOperator.weights(lightness: Double($0) / 1000, pivot: pivot, halfWidth: halfWidth).highlights > 0.5 }.count
            return Double(count) / 1001
        }
        let shares = [share(-100), share(-50), share(0), share(50), share(100)]
        #expect(zip(shares, shares.dropFirst()).allSatisfy { $0 < $1 }, "\(shares)")
        #expect(abs(shares[0] - 0.019) <= 0.002 && abs(shares[2] - 0.269) <= 0.002 && abs(shares[4] - 0.518) <= 0.002, "\(shares)")
        let oracle = try #require(try S12Oracle.call(["grid"])["highlightShare"] as? [String: NSNumber])
        #expect(abs((oracle["100"]?.doubleValue ?? 0) - shares[4]) <= 1e-12 && abs((oracle["-100"]?.doubleValue ?? 0) - shares[0]) <= 1e-12)
        // In pixels: with a highlight tint only, the same gray (0.5: lightness 0.79) is tinted fully at Balance +100,
        // partly at 0 and not at all at −100.
        func tint(_ balance: Int) throws -> Double {
            let operation = ColorGradeOperator(try ColorGradeValues(highlights: try Self.range(40, 100), balance: balance))
            return Oklab.chroma(Oklab.lab(fromRGB: operation.apply(Vector(0.5, 0.5, 0.5))))
        }
        let tints = [try tint(-100), try tint(0), try tint(100)]
        #expect(tints[0] <= 1e-12 && tints[1] > 0.01 && tints[2] > tints[1] && abs(tints[2] - 0.08) <= 1e-9, "\(tints)")
        writeS12Evidence("BALANCE-direction.json", ["highlightShareByBalance": ["-100": shares[0], "-50": shares[1], "0": shares[2], "50": shares[3],
                                                                                 "100": shares[4]],
                                                    "status": "documented by Adobe's help only; unverified against Lightroom (C-11)"])
    }

    @Test("Black protection (C-13): pure black stays exactly black for every tint; q rises smoothly to 1 at lightness 0.15")
    func blackProtection() throws {
        for hue in stride(from: 0, to: 360, by: 45) {
            for blending in [0, 50, 100] {
                let values = try ColorGradeValues(shadows: try Self.range(hue, 100), midtones: try Self.range(hue, 100),
                                                  highlights: try Self.range(hue, 100), global: try Self.range(hue, 100), balance: -100,
                                                  blending: blending)
                #expect(ColorGradeOperator(values).apply(Vector(0, 0, 0)) == Vector(0, 0, 0), "hue \(hue) blending \(blending)")
            }
        }
        #expect(ColorGradeOperator.blackProtection(lightness: 0) == 0 && ColorGradeOperator.blackProtection(lightness: -0.2) == 0)
        #expect(ColorGradeOperator.blackProtection(lightness: 0.15) == 1 && ColorGradeOperator.blackProtection(lightness: 2) == 1)
        #expect(abs(ColorGradeOperator.blackProtection(lightness: 0.075) - 0.5) <= 1e-15)
        var previous = 0.0
        for step in 1...150 {
            let q = ColorGradeOperator.blackProtection(lightness: Double(step) / 1000)
            #expect(q >= previous)
            previous = q
        }
        // The tint of a dark pixel shrinks with its lightness: a darker gray gets less chroma.
        let operation = ColorGradeOperator(try ColorGradeValues(shadows: try Self.range(220, 100)))
        var lastChroma = Double.infinity
        for gray in [0.01, 0.003, 0.001, 0.0003, 0.0001, 0.00001] {
            let chroma = Oklab.chroma(Oklab.lab(fromRGB: operation.apply(Vector(gray, gray, gray))))
            #expect(chroma < lastChroma, "gray \(gray)")
            lastChroma = chroma
        }
    }

    // MARK: MONO (luminance)

    @Test("MONO: dL′/dL ≥ 0.40 over luminance {−100…100}³ × global × Balance, whatever the Blending (C-14)")
    func luminanceMonotone() throws {
        var least = Double.infinity
        var leastAt = ""
        let levels = [-100, -50, 0, 50, 100]
        let step = 1.0 / 1000
        for shadows in levels {
            for midtones in levels {
                for highlights in levels {
                    for balance in levels {
                        let values = try ColorGradeValues(shadows: try Self.range(0, 0, shadows), midtones: try Self.range(0, 0, midtones),
                                                          highlights: try Self.range(0, 0, highlights), balance: balance, blending: 0)
                        let operation = ColorGradeOperator(values)
                        var previous = operation.lightness(-0.05)
                        for index in 1...1150 {
                            let lightness = -0.05 + Double(index) * step
                            let current = operation.lightness(lightness)
                            let slope = (current - previous) / step
                            if slope < least {
                                least = slope
                                leastAt = "lum (\(shadows), \(midtones), \(highlights)) balance \(balance) at L \(lightness)"
                            }
                            previous = current
                        }
                    }
                }
            }
        }
        #expect(least >= 0.40 - 1e-9, "least slope \(least) at \(leastAt)")
        let oracle = try S12Oracle.call(["grid"])
        #expect(S12Oracle.double(oracle["luminanceMinimumSlope"]) >= 0.40 - 1e-12 && abs(S12Oracle.double(oracle["luminanceMinimumSlope"]) - least) <= 2e-3,
                "oracle \(S12Oracle.double(oracle["luminanceMinimumSlope"])) vs \(least)")
        // The Blending slider does not change the luminance (fixed-width weights), and the global luminance is a constant offset.
        let base = try ColorGradeValues(shadows: try Self.range(0, 0, 60), highlights: try Self.range(0, 0, -80), balance: 15, blending: 0)
        for lightness in [0.0, 0.2, 0.45, 0.5, 0.62, 0.9, 1.3] {
            let reference = ColorGradeOperator(base).lightness(lightness)
            for blending in [1, 50, 100] {
                #expect(ColorGradeOperator(base.with(.blending, blending)).lightness(lightness) == reference, "blending \(blending)")
            }
            let withGlobal = ColorGradeOperator(base.with(.range(.global, .luminance), 40)).lightness(lightness)
            #expect(abs(withGlobal - reference - 0.04) <= 1e-15, "global +40 is +0.04")
        }
        writeS12Evidence("MONO-luminance.json", ["leastSlope": least, "at": leastAt, "threshold": 0.40,
                                                 "oracleLeastSlope": S12Oracle.double(oracle["luminanceMinimumSlope"])])
    }

    // MARK: NEUT and T-ID

    @Test("NEUT: with every saturation 0 a gray stays gray for every luminance, Balance and Blending; a colored pixel keeps its (a, b)")
    func neutrals() throws {
        var worstNeutral = 0.0, worstChroma = 0.0
        var rng = S10Random(state: 0x0C12_A002)
        for gray in [0.0005, 0.02, 0.18, 0.5, 1.0, 4.0] {
            for _ in 0..<40 {
                let luminance = (0..<4).map { _ in Int(rng.next() % 201) - 100 }
                // Hues are set (and inert): saturation is 0 everywhere.
                let values = try ColorGradeValues(
                    shadows: try Self.range(Int(rng.next() % 360), 0, luminance[0]), midtones: try Self.range(Int(rng.next() % 360), 0, luminance[1]),
                    highlights: try Self.range(Int(rng.next() % 360), 0, luminance[2]), global: try Self.range(Int(rng.next() % 360), 0, luminance[3]),
                    balance: Int(rng.next() % 201) - 100, blending: Int(rng.next() % 101)
                )
                let operation = ColorGradeOperator(values)
                let output = operation.apply(Vector(gray, gray, gray))
                let scale = max(1, abs(output.x))
                worstNeutral = max(worstNeutral, max(abs(output.x - output.y), abs(output.y - output.z)) / scale)
                let lab = Oklab.lab(fromRGB: output)
                worstChroma = max(worstChroma, Oklab.chroma(lab))
                // A colored pixel: lightness moves, (a, b) do not.
                let before = Oklab.lab(fromRGB: Self.pixel), after = Oklab.lab(fromRGB: operation.apply(Self.pixel))
                #expect(abs(after.y - before.y) <= 1e-12 && abs(after.z - before.z) <= 1e-12)
                #expect(abs(after.x - operation.lightness(before.x)) <= 1e-12)
            }
        }
        #expect(worstNeutral <= 1e-12, "\(worstNeutral)")
        #expect(worstChroma <= 1e-12, "\(worstChroma)")
        // A hue alone, a Balance alone, a Blending alone: the operator itself is the identity on every pixel.
        for stored in [ColorGradeValues.identity.with(.range(.shadows, .hue), 215), ColorGradeValues.identity.with(.balance, 35),
                       ColorGradeValues.identity.with(.blending, 100)] {
            let output = ColorGradeOperator(stored).apply(Self.pixel)
            #expect(Self.near(output, Self.pixel, 1e-13) && stored.isRenderIdentity, "\(stored)")
        }
        writeS12Evidence("NEUT-cpu.json", ["worstChannelSpread": worstNeutral, "worstChroma": worstChroma, "tolerance": 1e-12])
    }

    @Test("T-ID: render identity has no node and returns the input object; the node runs after the mixer; a missing kernel is an error, never a skip")
    func identityAndNodes() throws {
        let grade = try Self.sheetFixture()
        let mixer = ColorMixerValues.identity.with(.saturation, .orange, -20)
        let presence = try PresenceValues(vibrance: 11, version: 1)
        let tone = try BasicToneValues(contrast: 12, version: 1)
        #expect(DevelopGraph.nodes(DevelopValues(colorGrade: grade)) == [.colorGrade(grade)])
        let all = DevelopValues(exposure: .clamping(hundredths: 37), basicTone: tone, presence: presence, colorMixer: mixer, colorGrade: grade)
        #expect(DevelopGraph.nodes(all) == [.exposure(hundredths: 37), .basicTone(tone), .presence(presence), .colorMixer(mixer), .colorGrade(grade)])
        let compiled = DevelopGraph.compile(all)
        #expect(compiled[GraphSlot.colorGrade.rawValue].slot == .colorGrade && compiled[GraphSlot.colorGrade.rawValue].node == .colorGrade(grade))
        #expect(compiled[GraphSlot.sharpen.rawValue].node == nil && GraphSlot.colorMixer < GraphSlot.colorGrade && GraphSlot.colorGrade < GraphSlot.sharpen)
        #expect(GraphRegistry.isAvailable(.colorGrade))
        // Recipe identity is not render identity: stored hues, Balance and Blending have no node.
        let stored = ColorGradeValues.identity.with(.range(.shadows, .hue), 215).with(.balance, 35).with(.blending, 100)
        #expect(DevelopGraph.nodes(DevelopValues(colorGrade: stored)).isEmpty && !DevelopValues(colorGrade: stored).isIdentity)
        let luminanceOnly = ColorGradeValues.identity.with(.range(.global, .luminance), -10)
        #expect(DevelopGraph.nodes(DevelopValues(colorGrade: luminanceOnly)) == [.colorGrade(luminanceOnly)], "a luminance alone renders")

        let input: [Float] = [0.02, 0.1, 0.3, 1, 1.4, 0.9, 0.2, 1, -0.125, 0, 2047, 1]
        let image = Pixels.image(input, width: 3, colorSpace: WorkingSpaces.linearRec2020)
        // No kernels are needed (or touched) at render identity: the input object itself comes back.
        #expect(try DevelopGraph.apply(DevelopValues(colorGrade: stored), to: image) === image)
        #expect(try DevelopGraph.apply(DevelopValues(colorGrade: .identity), to: image) === image)
        // Without the kernel library a grading node is an error.
        for values in [DevelopValues(colorGrade: grade), DevelopValues(colorGrade: luminanceOnly)] {
            #expect(caughtPhotoError { _ = try DevelopGraph.apply(values, to: image, kernels: nil) }?.code == .resourceUnavailable)
            #expect(caughtPhotoError { try DevelopGraph.preflight(values, kernels: nil) }?.code == .resourceUnavailable)
        }
        #expect(caughtPhotoError { try DevelopGraph.preflight(DevelopValues(colorGrade: stored), kernels: nil) } == nil)
        let supplied = PhotoError(.resourceUnavailable, safeDiagnostic: "no imaging kernel library was supplied")
        #expect(caughtPhotoError { try DevelopGraph.preflight(DevelopValues(colorGrade: grade), kernels: nil, kernelError: supplied) }?.safeDiagnostic
            == "no imaging kernel library was supplied")
        // `before:` stops the walk at the slot: the grading's input has the mixer and not the grading.
        #expect(try DevelopGraph.apply(DevelopValues(colorGrade: grade), to: image, kernels: nil, before: .colorGrade) === image)
        #expect(caughtPhotoError { _ = try DevelopGraph.apply(DevelopValues(colorMixer: mixer, colorGrade: grade), to: image, kernels: nil,
                                                              before: .colorGrade) }?.code == .resourceUnavailable, "the mixer node still runs")
    }

    @Test("Kernel uniforms: the pivot and half widths, the resolved chroma offsets (zero at saturation 0), the lightness offsets")
    func kernelParameters() throws {
        let values = try ColorGradeValues(shadows: try Self.range(220, 20, 30), midtones: try Self.range(100, 0, -50),
                                          highlights: try Self.range(40, 25), global: try Self.range(0, 10, 100), balance: 20, blending: 50)
        let operation = ColorGradeOperator(values)
        let p = operation.kernelParameters
        #expect(p.tone == [Float(0.45), Float(0.2625), Float(0.5), 0])
        #expect(p.luminance == [Float(0.03), Float(-0.05), 0, Float(0.1)])
        func offset(_ hue: Double, _ saturation: Double) -> [Float] {
            let theta = GradeHueMap.oklabHue(lightroomHue: hue) * Double.pi / 180
            return [Float(saturation / 100 * 0.08 * cos(theta)), Float(saturation / 100 * 0.08 * sin(theta))]
        }
        #expect(p.chroma0 == offset(220, 20) + [0, 0], "midtones have a hue and no saturation: exactly zero")
        #expect(p.chroma1 == offset(40, 25) + offset(0, 10))
        #expect(operation.chromaOffsets.count == 4 && operation.luminanceOffsets.count == 4)
        // A full-saturation offset has the radius 0.08 at the mapped angle.
        let full = ColorGradeOperator.chromaOffset(hue: 120, saturation: 100)
        #expect(abs((full.x * full.x + full.y * full.y).squareRoot() - 0.08) <= 1e-15)
        var degrees = atan2(full.y, full.x) * 180 / Double.pi
        if degrees < 0 { degrees += 360 }
        #expect(abs(degrees - 142.51) <= 1e-9, "Lightroom's green is the green band center")
    }

    // MARK: T-OK (GPU versus CPU)

    static let precisionSettings: [(GradeRangeValuesSpec, GradeRangeValuesSpec, GradeRangeValuesSpec, GradeRangeValuesSpec, Int, Int)] = [
        ((220, 20, 0), (0, 0, 0), (40, 25, 0), (0, 0, 0), 20, 50),
        ((215, 5, 0), (0, 0, 0), (47, 5, 0), (0, 0, 0), 15, 100),
        ((0, 100, 0), (120, 100, 0), (240, 100, 0), (300, 100, 0), 0, 50),
        ((359, 100, -100), (0, 100, 100), (359, 100, 100), (180, 100, -100), -100, 0),
        ((60, 100, 100), (180, 100, -100), (300, 100, -100), (30, 100, 100), 100, 100),
        ((0, 0, 100), (0, 0, -100), (0, 0, 100), (0, 0, 0), 0, 0),
        ((0, 0, 0), (0, 0, 0), (0, 0, 0), (0, 0, -10), 0, 50),
        ((222, 4, 0), (0, 0, 0), (44, 11, 0), (0, 0, 0), 25, 100),
        ((220, 20, -8), (30, 6, 4), (40, 25, 12), (300, 3, -10), -30, 30),
    ]
    typealias GradeRangeValuesSpec = (Int, Int, Int)

    static func values(_ setting: (GradeRangeValuesSpec, GradeRangeValuesSpec, GradeRangeValuesSpec, GradeRangeValuesSpec, Int, Int)) throws
        -> ColorGradeValues {
        try ColorGradeValues(
            shadows: try range(setting.0.0, setting.0.1, setting.0.2), midtones: try range(setting.1.0, setting.1.1, setting.1.2),
            highlights: try range(setting.2.0, setting.2.1, setting.2.2), global: try range(setting.3.0, setting.3.1, setting.3.2),
            balance: setting.4, blending: setting.5
        )
    }

    /// The GPU output's distance from the CPU reference in Oklab (each converted with the Float64
    /// transform), so the figure covers the kernel's forward transform, its math and its inverse.
    static func oklabError(_ gpu: Vector, _ cpu: Vector) -> Double {
        let a = Oklab.lab(fromRGB: gpu), b = Oklab.lab(fromRGB: cpu)
        return max(abs(a.x - b.x), abs(a.y - b.y), abs(a.z - b.z))
    }

    @Test("T-OK: trColorGrade (float32) against the CPU reference on 250,000 non-negative extended RGB per setting",
          .enabled(if: photoImagingMetallib != nil))
    func operatorPrecision() throws {
        let kernels = try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib))
        let width = 500, height = 500
        let input = S10ColorOperatorTests.precisionPixels(count: width * height, seed: 0x0C12_B002, negatives: false)
        let image = Pixels.image(input, width: width, colorSpace: WorkingSpaces.linearRec2020)
        var report: [[String: Any]] = []
        for setting in Self.precisionSettings {
            let values = try Self.values(setting)
            let output = Pixels.renderFloat(try DevelopGraph.apply(DevelopValues(colorGrade: values), to: image, kernels: kernels),
                                            context: S04ExposureAndKernelTests.floatContext, width: width, height: height,
                                            colorSpace: WorkingSpaces.linearRec2020)
            let operation = ColorGradeOperator(values)
            var worst = 0.0, worstOverBound = 0.0, worstOklab = 0.0
            for pixel in 0..<(width * height) {
                let index = pixel * 4
                let cpu = operation.apply(Vector(Double(input[index]), Double(input[index + 1]), Double(input[index + 2])))
                let gpu = Vector(Double(output[index]), Double(output[index + 1]), Double(output[index + 2]))
                let error = max(abs(gpu.x - cpu.x), abs(gpu.y - cpu.y), abs(gpu.z - cpu.z))
                worst = max(worst, error)
                worstOverBound = max(worstOverBound, error / S10ColorOperatorTests.rgbBound(cpu))
                // Oklab is reported where its cube root is well conditioned (no LMS component near zero).
                let lms = Oklab.multiply(Oklab.rgbToLMS, cpu)
                if min(lms.x, lms.y, lms.z) > 1e-3 * max(1, abs(cpu.x), abs(cpu.y), abs(cpu.z)) {
                    worstOklab = max(worstOklab, Self.oklabError(gpu, cpu))
                }
                if pixel < 8 { #expect(output[index + 3] == input[index + 3], "alpha passes through") }
            }
            #expect(worstOverBound <= 1, "\(values): \(worstOverBound) × the RGB bound")
            report.append(["values": values.description, "worstAbsolute": worst, "worstOverBound": worstOverBound, "worstOklab": worstOklab])
        }
        writeS12Evidence("T-OK-grade-float.json", [
            "settings": report, "pixels": width * height, "boundRGB": "2e-3 · max(|rgb′|, 1e-3) (the gate, as in S10)",
            "worstOklabNote": "reported, not gated: the output's Oklab error where every LMS component is above 1e-3 of the pixel's scale; "
                + "the contract's figure is 2e-4",
        ])
    }

    @Test("NEUT (GPU) and the half-float path: with no tint grays stay neutral within one half-precision ulp; the graph path holds the bound plus one ulp",
          .enabled(if: photoImagingMetallib != nil))
    func halfPath() async throws {
        let kernels = try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib))
        // Stored as the fit surface stores it: half floats. The first 64 pixels are neutral.
        var raw = S10ColorOperatorTests.precisionPixels(count: 4096, seed: 0x0C12_B003, negatives: false)
        for pixel in 0..<64 {
            let gray = Float(0.18 * exp2(Double(pixel) / 8 - 5))
            raw[pixel * 4] = gray; raw[pixel * 4 + 1] = gray; raw[pixel * 4 + 2] = gray
        }
        let input = raw.map { Float(Float16($0)) }
        let width = input.count / 4
        let image = Pixels.halfImage(input, width: width, colorSpace: WorkingSpaces.linearRec2020)
        var worstNeutral = 0.0, worst = 0.0
        for setting in Self.precisionSettings {
            let values = try Self.values(setting)
            let tinted = GradeRange.allCases.contains { values[$0].saturation != 0 }
            let applied = try DevelopGraph.apply(DevelopValues(colorGrade: values), to: image, kernels: kernels)
            let texture = try S04ExposureAndKernelTests.renderContext.makeSurfaceTexture(width: width, height: 1)
            _ = try await S04ExposureAndKernelTests.renderContext.renderGraph(
                applied, from: CGRect(x: 0, y: 0, width: width, height: 1), into: texture, colorSpace: WorkingSpaces.linearRec2020, clamped: false
            )
            let output = readTexture(texture).map { Float($0) }
            let operation = ColorGradeOperator(values)
            for pixel in 0..<width {
                let index = pixel * 4
                let cpu = operation.apply(Vector(Double(input[index]), Double(input[index + 1]), Double(input[index + 2])))
                for (channel, expected) in [cpu.x, cpu.y, cpu.z].enumerated() {
                    let ulp = Double(Float(Float16(Float(expected)).ulp))
                    let error = abs(Double(output[index + channel]) - expected)
                    if pixel < 64, !tinted {
                        // NEUT: without a tint a neutral stays neutral within one half-precision ulp of the stored channel.
                        worstNeutral = max(worstNeutral, error / ulp)
                        #expect(error <= ulp, "\(values) gray pixel \(pixel) channel \(channel): \(output[index + channel]) vs \(expected)")
                    } else {
                        worst = max(worst, error / (S10ColorOperatorTests.rgbBound(cpu) + ulp))
                        #expect(error <= S10ColorOperatorTests.rgbBound(cpu) + ulp, "\(values) pixel \(pixel) channel \(channel): \(output[index + channel]) vs \(expected)")
                    }
                }
            }
        }
        writeS12Evidence("T-OK-half-path.json", ["worstNeutralOverUlp": worstNeutral, "worstOverBound": worst, "pixels": width])
    }

    @Test("Black on the GPU: a zero pixel stays exactly zero under a full tint (float and half paths)",
          .enabled(if: photoImagingMetallib != nil))
    func blackOnGPU() throws {
        let kernels = try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib))
        let values = try ColorGradeValues(shadows: try Self.range(220, 100), global: try Self.range(40, 100), balance: -100, blending: 0)
        let input: [Float] = [0, 0, 0, 1, 0.18, 0.18, 0.18, 1]
        let image = Pixels.image(input, width: 2, colorSpace: WorkingSpaces.linearRec2020)
        let output = Pixels.renderFloat(try DevelopGraph.apply(DevelopValues(colorGrade: values), to: image, kernels: kernels),
                                        context: S04ExposureAndKernelTests.floatContext, width: 2, colorSpace: WorkingSpaces.linearRec2020)
        #expect(output[0] == 0 && output[1] == 0 && output[2] == 0 && output[3] == 1, "\(Array(output.prefix(4)))")
        #expect(output[4] != output[5] || output[5] != output[6], "the gray beside it is tinted")
    }

    // MARK: T-TILE

    @Test("T-TILE: the whole graph with grading rendered whole equals the same image rendered in 512-row bands, bit for bit (pointwise, halo 0)",
          .enabled(if: photoImagingMetallib != nil))
    func tiles() throws {
        let kernels = try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib))
        let width = 64, height = 1300
        let rgba = S10ColorOperatorTests.precisionPixels(count: width * height, seed: 0x0C12_B004, negatives: true)
        let image = Pixels.image(rgba, width: width, colorSpace: WorkingSpaces.linearRec2020)
        let values = DevelopValues(
            exposure: .clamping(hundredths: 33), basicTone: try BasicToneValues(contrast: 35, whites: -20, version: 1),
            presence: try PresenceValues(saturation: -3, vibrance: 40, version: 1), colorMixer: ColorMixerValues.identity.with(.hue, .orange, 60),
            colorGrade: try Self.values(Self.precisionSettings[8])
        )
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
        writeS12Evidence("T-TILE-bands.json", ["width": width, "height": height, "bandRows": 512, "differingValues": differing])
    }

    // MARK: The engine: render and the stage input

    static func request(_ source: RawSourceHandle, _ values: DevelopValues) -> RenderRequest {
        RenderRequest(
            variantID: VariantID(), generation: 1, source: source, values: values,
            recipeHash: TestDigester().sha256(of: Data("\(values.exposure.hundredths)|\(values.basicTone)|\(values.presence)|\(values.colorMixer)|\(values.colorGrade)".utf8)),
            quality: .fit, view: ViewTransform(zoom: .fit, center: .center, canvasPixelWidth: 640, canvasPixelHeight: 426), region: nil,
            diagnostic: .none, display: .sRGBFallback, inputTimestamp: nil
        )
    }

    @Test("Engine: grading changes the frame; a stored-but-inert grading renders exactly like none; grading tones a Black & White frame",
          .enabled(if: photoImagingMetallib != nil))
    func engineRender() async throws {
        let engine = try S09AnalysisAutoHistogramTests.engine()
        defer { engine.shutdown() }
        let source = S09AnalysisAutoHistogramTests.source(52)
        _ = try engine.materializeTestPattern(for: source, width: 640, height: 426)
        let plain = readTexture(try await engine.render(Self.request(source, .identity)).texture)
        let graded = readTexture(try await engine.render(Self.request(source, DevelopValues(colorGrade: try Self.sheetFixture()))).texture)
        #expect(plain != graded, "the grading changed the frame")
        let storedValues = ColorGradeValues.identity.with(.range(.shadows, .hue), 215).with(.balance, 35).with(.blending, 100)
        let stored = readTexture(try await engine.render(Self.request(source, DevelopValues(colorGrade: storedValues))).texture)
        #expect(stored == plain, "hues, a Balance and a Blending without any saturation or luminance render exactly like no grading")
        // After the mixer: a Black & White frame is neutral, and the grading tints it.
        let grayscale = ColorMixerValues.identity.with(mode: .grayscale)
        let gray = readTexture(try await engine.render(Self.request(source, DevelopValues(colorMixer: grayscale))).texture)
        let strong = try ColorGradeValues(shadows: try Self.range(220, 60), highlights: try Self.range(40, 60), global: try Self.range(300, 30))
        let toned = readTexture(try await engine.render(Self.request(source, DevelopValues(colorMixer: grayscale, colorGrade: strong))).texture)
        var graySpread: Float = 0, tonedSpread: Float = 0
        for pixel in stride(from: 0, to: gray.count / 4, by: 97) {
            let neutral = (0..<3).map { Float(gray[pixel * 4 + $0]) }, tinted = (0..<3).map { Float(toned[pixel * 4 + $0]) }
            graySpread = max(graySpread, (neutral.max() ?? 0) - (neutral.min() ?? 0))
            tonedSpread = max(tonedSpread, (tinted.max() ?? 0) - (tinted.min() ?? 0))
        }
        #expect(graySpread <= 2.0 / 255 && tonedSpread > 4.0 / 255, "neutral \(graySpread), toned \(tonedSpread)")
        // The histogram is of the same graph output: it changes with the grading.
        let before = try #require(await engine.histogram(Self.request(source, .identity)))
        let after = try #require(await engine.histogram(Self.request(source, DevelopValues(colorGrade: try Self.sheetFixture()))))
        #expect(before.red != after.red || before.blue != after.blue)
    }

    @Test("Engine: the grading stage's input is the graph's output without the grading (the mixer included)",
          .enabled(if: photoImagingMetallib != nil))
    func stageInput() async throws {
        let engine = try S09AnalysisAutoHistogramTests.engine()
        defer { engine.shutdown() }
        let source = S09AnalysisAutoHistogramTests.source(53)
        _ = try engine.materializeTestPattern(for: source, width: 640, height: 426)
        let before = DevelopValues(exposure: .clamping(hundredths: 50), basicTone: try BasicToneValues(contrast: 20, version: 1),
                                   presence: try PresenceValues(saturation: 20, version: 1), colorMixer: ColorMixerValues.identity.with(.saturation, .blue, -60))
        var full = before
        // A global luminance too, so the grading changes every pixel (a tint alone leaves black unchanged).
        full.colorGrade = try Self.sheetFixture().with(.range(.global, .luminance), 30)
        let point = NormalizedPoint(x: 0.4, y: 0.6)
        let request = Self.request(source, before)
        let frame = try await engine.render(request)
        let reference = try #require(await engine.sample(frame, request: request, points: [point])?.points.first)
        let sample = try #require(await engine.sampleStageInput(Self.request(source, full), stage: .colorGrade, at: point))
        for channel in 0..<3 {
            #expect(abs(sample.rgb[channel] - Double(reference.working[channel])) <= 1e-6 * max(1, abs(sample.rgb[channel])), "channel \(channel)")
        }
        // The full frame's working sample is that input graded. The 5×5 mean of the graded pixels equals the grading of
        // the mean only on a flat patch, so here the two are only required to differ.
        let fullRequest = Self.request(source, full)
        let fullFrame = try await engine.render(fullRequest)
        let graded = try #require(await engine.sample(fullFrame, request: fullRequest, points: [point])?.points.first)
        #expect((0..<3).contains { abs(Double(graded.working[$0]) - sample.rgb[$0]) > 1e-5 }, "the grading changed the working sample")
    }
}
