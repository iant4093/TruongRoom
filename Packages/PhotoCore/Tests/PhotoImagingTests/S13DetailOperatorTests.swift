import CoreGraphics
import CoreImage
import Foundation
import Metal
import Testing
import PhotoContracts
import PhotoDomain
@_spi(Testing) @testable import PhotoImaging

let s13Evidence: URL? = ProcessInfo.processInfo.environment["TR_S13_EVIDENCE"].flatMap {
    $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true)
}

/// Writes a JSON evidence file when `Scripts/test-unit.sh --s13-evidence <dir>` was given.
func writeS13Evidence(_ name: String, _ object: Any) {
    guard let s13Evidence, JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return }
    try? FileManager.default.createDirectory(at: s13Evidence, withIntermediateDirectories: true)
    try? data.write(to: s13Evidence.appending(path: name))
}

/// The independent S13 oracle (Tests/IndependentVerifier/s13_detail.py): standard-library Python,
/// Float64, no code shared with PhotoImaging; run in its own process.
enum S13Oracle {
    static let script = repositoryRoot.appending(path: "Tests/IndependentVerifier/s13_detail.py").path(percentEncoded: false)

    static func call(_ arguments: [String], spec: [String: Any]? = nil) throws -> [String: Any] {
        var all = [script] + arguments
        var specURL: URL?
        if let spec {
            let url = FileManager.default.temporaryDirectory.appending(path: "s13-spec-\(UUID().uuidString).json")
            try JSONSerialization.data(withJSONObject: spec).write(to: url)
            all.append(url.path(percentEncoded: false))
            specURL = url
        }
        defer { if let specURL { try? FileManager.default.removeItem(at: specURL) } }
        let result = try S09Oracle.run("/usr/bin/python3", ["-B"] + all)
        guard result.status == 0, let object = try JSONSerialization.jsonObject(with: result.stdout) as? [String: Any] else {
            throw S09Oracle.Unavailable(description: "s13_detail.py \(arguments) exit \(result.status): \(result.stderr.suffix(400))")
        }
        return object
    }

    static func doubles(_ value: Any?) -> [Double] { (value as? [NSNumber])?.map(\.doubleValue) ?? [] }
    static func double(_ value: Any?) -> Double { (value as? NSNumber)?.doubleValue ?? .nan }
}

/// The oracle's deterministic image (its `lcg_image`): a 64-bit LCG, the upper 53 bits as a unit double.
enum S13Image {
    static func lcg(seed: UInt64, width: Int, height: Int) -> [Double] {
        var state = seed
        return (0..<(width * height * 3)).map { _ in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double((state >> 11) & ((1 << 53) - 1)) / Double(UInt64(1) << 53)
        }
    }

    /// A neutral image whose J equals `plane` (Y = J³ on all three channels).
    static func gray(_ plane: [Double]) -> [Double] {
        plane.flatMap { value -> [Double] in
            let y = value * value * value
            return [y, y, y]
        }
    }

    /// RGBA Float32 for Core Image (alpha 1).
    static func rgba(_ rgb: [Double]) -> [Float] {
        stride(from: 0, to: rgb.count, by: 3).flatMap { [Float(rgb[$0]), Float(rgb[$0 + 1]), Float(rgb[$0 + 2]), 1] }
    }

    /// A log-uniform test image on about [−8, +2] EV around middle gray with smooth structure,
    /// edges and noise (so masking has something to separate).
    static func structured(width: Int, height: Int, seed: UInt64) -> [Double] {
        let noise = lcg(seed: seed, width: width, height: height)
        var out = [Double](repeating: 0, count: width * height * 3)
        for y in 0..<height {
            for x in 0..<width {
                let edge = (x / 9 + y / 13) % 2 == 0 ? 1.0 : 0.25
                let ramp = 0.18 * exp2(-6 + 6 * Double(x) / Double(max(1, width - 1)))
                for channel in 0..<3 {
                    let index = (y * width + x) * 3 + channel
                    out[index] = ramp * edge * (1 + 0.08 * (noise[index] - 0.5)) * [1.1, 1.0, 0.85][channel]
                }
            }
        }
        return out
    }
}

/// OP-SHARPEN-BASELINE-1 and the local-filter infrastructure (S13): the CPU reference against the
/// operator sheet's printed values and the independent oracle (FIX), bands with their halo
/// against the whole frame (T-TILE, CPU bit for bit and GPU), the masking policy (the ADR-062.3
/// candidate), the exact rank selection of the mask statistic, the GPU kernels against the CPU
/// reference (T-PREC), the Option views against the operator's own fields (DIAG-02 truth), the
/// graph node and the analysis node in the render engine, and, on real files (explicit corpus
/// only; NOT RUN otherwise), the provider noise reduction (NR-F1, NR-F2, the decoder rule).
@Suite("S13 imaging: sharpening, local filters, mask statistic, DIAG-02, provider noise reduction", .serialized)
struct S13DetailOperatorTests {
    typealias Real = S04OrientationAndRealPhotoTests

    static func sharpen(_ amount: Int, _ radius: Int, _ detail: Int, _ masking: Int) throws -> SharpenValues {
        try SharpenValues(amount: amount, radiusTenths: radius, detail: detail, masking: masking)
    }

    static func luminance(_ rgb: [Double], _ pixel: Int) -> Double {
        SharpenOperator.luminance(rgb[pixel * 3], rgb[pixel * 3 + 1], rgb[pixel * 3 + 2])
    }

    // MARK: FIX: the operator sheet and the independent oracle

    @Test("FIX: the sheet's impulse (0.660094972 / 0.475796377), overshoots (0.036 / 0.060 / 0.195), constant identity; the oracle agrees to 1e-9")
    func sheetFixtures() throws {
        let oracle = try S13Oracle.call(["fixtures"])
        // The impulse: a 21×5 J = 0.5 field with column 10 at 0.6; a = 1, σ = 1, d = 0, m = 0.
        var line = [Double](repeating: 0.5, count: 21 * 5)
        for y in 0..<5 { line[y * 21 + 10] = 0.6 }
        let impulse = SharpenOperator(try Self.sharpen(100, 10, 0, 0)).apply(rgb: S13Image.gray(line), width: 21, height: 5)
        let centre = impulse.sharpenedRoot[2 * 21 + 10], neighbour = impulse.sharpenedRoot[2 * 21 + 9]
        #expect(abs(centre - 0.660094972) < 5e-10 && abs(neighbour - 0.475796377) < 5e-10, "\(centre) \(neighbour)")
        #expect(abs(impulse.fields.response[2 * 21 + 10] - 0.060094972) < 5e-10)
        let fixtures = try #require(oracle["impulse"] as? [String: Any])
        #expect(abs(centre - S13Oracle.double(fixtures["centre"])) < 1e-9 && abs(neighbour - S13Oracle.double(fixtures["neighbour"])) < 1e-9)
        // The 0.4 → 0.7 J step (operator sheet 4.1 endpoints; d = 0).
        let sheet: [String: Double] = ["40/10": 0.036, "60/12": 0.060, "150/30": 0.195]
        for row in try #require(oracle["overshoots"] as? [[String: Any]]) {
            let amount = (row["amount"] as? Int) ?? -1, radius = (row["radiusTenths"] as? Int) ?? -1
            let plane = ([Double](repeating: 0.4, count: 40) + [Double](repeating: 0.7, count: 40)) + ([Double](repeating: 0.4, count: 40)
                + [Double](repeating: 0.7, count: 40)) + ([Double](repeating: 0.4, count: 40) + [Double](repeating: 0.7, count: 40))
            let output = SharpenOperator(try Self.sharpen(amount, radius, 0, 0)).apply(rgb: S13Image.gray(plane), width: 80, height: 3)
            let row1 = Array(output.sharpenedRoot[80..<160])
            let overshoot = (row1.max() ?? 0) - 0.7, undershoot = 0.4 - (row1.min() ?? 0)
            #expect(abs(overshoot - S13Oracle.double(row["overshoot"])) < 1e-9 && abs(undershoot - S13Oracle.double(row["undershoot"])) < 1e-9)
            #expect(abs(overshoot - (sheet["\(amount)/\(radius)"] ?? .nan)) < 5e-4, "sheet overshoot \(amount)/\(radius): \(overshoot)")
        }
        // Constant J is unchanged whatever the parameters (no halo without structure).
        let constant = SharpenOperator(try Self.sharpen(150, 30, 100, 0)).apply(rgb: S13Image.gray([Double](repeating: 0.37, count: 64)), width: 8, height: 8)
        #expect(constant.sharpenedRoot.allSatisfy { abs($0 - 0.37) < 1e-14 })
        writeS13Evidence("FIX-sheet.json", ["impulseCentre": centre, "impulseNeighbour": neighbour,
                                            "oracleConstantDeviation": S13Oracle.double(oracle["constantMaxDeviation"])])
    }

    @Test("FIX: Gaussian weights, render σ, radius and halo, eligibility, ranks and the anchored mapping equal the oracle's")
    func tables() throws {
        let oracle = try S13Oracle.call(["fixtures"])
        for (key, weights) in try #require(oracle["weights"] as? [String: [NSNumber]]) {
            let swift = LocalFilters.gaussianWeights(sigma: try #require(Double(key)))
            #expect(swift.count == weights.count && zip(swift, weights).allSatisfy { abs($0 - $1.doubleValue) < 1e-15 }, "σ \(key)")
        }
        for row in try #require(oracle["sigma"] as? [[String: Any]]) {
            let tenths = (row["radiusTenths"] as? Int) ?? 0
            let scale = S13Oracle.double(row["scale"])
            let operation = SharpenOperator(try SharpenValues(amount: 40, radiusTenths: tenths), scale: scale)
            #expect(operation.sigma == S13Oracle.double(row["sigma"]) && operation.radius == (row["radius"] as? Int)
                && operation.halo == (row["halo"] as? Int), "tenths \(tenths) scale \(scale)")
        }
        let policy = SharpenMaskPolicy.candidate
        for row in try #require(oracle["eligibility"] as? [[String: Any]]) {
            let e = policy.eligibility(edge: S13Oracle.double(row["g"]), threshold: S13Oracle.double(row["theta"]),
                                       masking: S13Oracle.double(row["masking"]) / 100)
            #expect(abs(e - S13Oracle.double(row["e"])) < 1e-12, "\(row)")
        }
        for row in try #require(oracle["ranks"] as? [[String: Any]]) {
            #expect(policy.rank(count: (row["count"] as? Int) ?? 0) == (row["rank"] as? Int), "\(row)")
        }
        for row in try #require(oracle["mapping"] as? [[String: Any]]) {
            let mapped = NoiseReductionMapping.providerValue((row["value"] as? Int) ?? -1, defaultValue: (row["default"] as? Int) ?? -1,
                                                             readBack: S13Oracle.double(row["p0"]))
            #expect(abs(mapped - S13Oracle.double(row["provider"])) < 1e-15, "\(row)")
        }
    }

    @Test("FIX: a 40×36 pseudo-random image at 60/1.2/36/30: θ_f, the edge measure, e, R and the output equal the oracle's to 1e-9")
    func randomCase() throws {
        let oracle = try #require(try S13Oracle.call(["fixtures"])["random"] as? [String: Any])
        let rgb = S13Image.lcg(seed: 13, width: 40, height: 36)
        let output = SharpenOperator(try Self.sharpen(60, 12, 36, 30)).apply(rgb: rgb, width: 40, height: 36)
        #expect(abs(output.threshold - S13Oracle.double(oracle["theta"])) < 1e-12, "θ_f \(output.threshold)")
        for (name, swift) in [("edge", output.fields.edge), ("response", output.fields.response), ("eligibility", output.eligibility), ("rgb", output.rgb)] {
            let expected = S13Oracle.doubles(oracle[name])
            #expect(expected.count == swift.count, "\(name)")
            let worst = zip(swift, expected).map { abs($0 - $1) }.max() ?? .infinity
            #expect(worst < 1e-9, "\(name): \(worst)")
        }
        // The case exercises the mask: some pixels are protected, some eligible, some in between.
        #expect(output.eligibility.contains { $0 == 0 } || output.eligibility.contains { $0 < 0.5 })
        #expect(output.eligibility.contains { $0 == 1 } && output.eligibility.contains { $0 > 0 && $0 < 1 })
    }

    @Test("FIX: arbitrary parameters and scales agree with the oracle (12 cases on a structured 48×40 image)")
    func oracleCases() throws {
        let rgb = S13Image.structured(width: 48, height: 40, seed: 0x5130)
        let cases: [(Int, Int, Int, Int, Double)] = [
            (40, 10, 25, 0, 1), (60, 12, 36, 30, 1), (150, 30, 100, 100, 1), (150, 5, 0, 100, 1), (1, 10, 25, 50, 1), (100, 20, 50, 0, 0.5),
            (80, 30, 0, 60, 0.3678), (120, 15, 75, 15, 1), (60, 12, 36, 30, 0.3678), (150, 30, 100, 1, 1), (25, 7, 10, 99, 1), (0, 10, 25, 30, 1),
        ]
        var worst = 0.0
        for (amount, radius, detail, masking, scale) in cases {
            let values = try Self.sharpen(amount, radius, detail, masking)
            let swift = SharpenOperator(values, scale: scale).apply(rgb: rgb, width: 48, height: 40)
            let oracle = try S13Oracle.call(["case"], spec: ["width": 48, "height": 40, "rgb": rgb, "amount": amount, "radiusTenths": radius,
                                                             "detail": detail, "masking": masking, "scale": scale,
                                                             "fields": ["theta", "rgb", "eligibility", "response"]])
            #expect(abs(swift.threshold - S13Oracle.double(oracle["theta"])) < 1e-12 || masking == 0)
            for (name, values) in [("rgb", swift.rgb), ("eligibility", swift.eligibility), ("response", swift.fields.response)] {
                let difference = zip(values, S13Oracle.doubles(oracle[name])).map { abs($0 - $1) }.max() ?? .infinity
                worst = max(worst, difference)
                #expect(difference < 1e-9, "\(amount)/\(radius)/\(detail)/\(masking) at \(scale): \(name) \(difference)")
            }
        }
        writeS13Evidence("FIX-oracle-cases.json", ["cases": cases.count, "worstAbsolute": worst])
    }

    // MARK: Local filters

    @Test("Local filters: half-sample mirror, normalized weights, scaled radii, halos, box means normalized by in-image counts")
    func localFilters() {
        #expect((-3...8).map { LocalFilters.mirror($0, 5) } == [2, 1, 0, 0, 1, 2, 3, 4, 4, 3, 2, 1])
        #expect(LocalFilters.mirror(-7, 3) == 0 && LocalFilters.mirror(9, 3) == 2, "folded again on a short axis")
        for sigma in [0.5, 0.75, 1.0, 1.2, 2.0, 3.0] {
            let weights = LocalFilters.gaussianWeights(sigma: sigma)
            #expect(weights.count == Int((3 * sigma).rounded(.up)) + 1)
            #expect(abs(weights[0] + 2 * weights.dropFirst().reduce(0, +) - 1) < 1e-15)
            #expect(zip(weights, weights.dropFirst()).allSatisfy { $0 > $1 }, "decreasing")
        }
        #expect(LocalFilters.renderSigma(sourceSigma: 1.0, scale: 0.3678) == 0.5 && LocalFilters.renderSigma(sourceSigma: 3, scale: 0.5) == 1.5)
        #expect(LocalFilters.renderRadius(sourceRadius: 6, scale: 0.25) == 2 && LocalFilters.renderRadius(sourceRadius: 1, scale: 0.1) == 1)
        #expect(LocalFilters.sharpenHalo(sigma: 3) == 11 && LocalFilters.sharpenHalo(sigma: 1) == 5 && LocalFilters.guidedFilterHalo(radius: 6) == 13
            && LocalFilters.grainHalo(effectiveSigma: 1.2) == 5)
        // Box means against a brute-force sum over the in-image window.
        let width = 11, height = 7
        let plane = S13Image.lcg(seed: 77, width: width, height: height).prefix(width * height).map { $0 }
        let box = LocalFilters.boxMean(plane, width: width, height: height, radius: 2)
        for y in 0..<height {
            for x in 0..<width {
                var total = 0.0, count = 0.0
                for yy in max(0, y - 2)...min(height - 1, y + 2) {
                    for xx in max(0, x - 2)...min(width - 1, x + 2) {
                        total += plane[yy * width + xx]
                        count += 1
                    }
                }
                #expect(abs(box[y * width + x] - total / count) < 1e-14)
            }
        }
        // The frame of a surface: its scale and whether it is the whole image.
        let hash = TestDigester().sha256(of: Data([1]))
        let fit = LocalFilterFrame(surface: BufferDescriptor(width: 2560, height: 1707, bytesPerRow: 2560 * 8, sourceConfigHash: hash,
                                                             resolutionScale: 6960.0 / 2560.0, storageOwner: "test"), fullWidth: 6960, fullHeight: 4640)
        #expect(abs(fit.scale - 2560.0 / 6960.0) < 1e-15 && fit.isReducedResolution && fit.coversWholeImage)
        let region = LocalFilterFrame(surface: BufferDescriptor(width: 3000, height: 2000, bytesPerRow: 3000 * 8, sourceConfigHash: hash,
                                                                resolutionScale: 1, regionOriginX: 512, regionOriginY: 300, storageOwner: "test"),
                                      fullWidth: 8256, fullHeight: 5504)
        #expect(region.scale == 1 && !region.isReducedResolution && !region.coversWholeImage)
        #expect(LocalFilters.reducedResolutionLabel == "Reduced-resolution preview")
    }

    @Test("T-TILE (CPU): bands that read only their rows plus the declared halo equal the whole frame bit for bit (output, e, R)")
    func cpuBands() throws {
        let width = 37, height = 70
        let rgb = S13Image.structured(width: width, height: height, seed: 0x7117)
        var report: [[String: Any]] = []
        for (values, scale) in [(try Self.sharpen(150, 30, 60, 40), 1.0), (try Self.sharpen(60, 12, 36, 30), 1.0), (try Self.sharpen(100, 10, 0, 0), 0.5),
                                (try Self.sharpen(40, 5, 100, 100), 1.0)] {
            let operation = SharpenOperator(values, scale: scale)
            let whole = operation.apply(rgb: rgb, width: width, height: height)
            var differing = 0
            for bandRows in [1, 7, 16, 33] {
                var first = 0
                while first < height {
                    let rows = first..<min(height, first + bandRows)
                    let window = LocalFilters.RowWindow.rowsNeeded(for: rows, halo: operation.halo, imageHeight: height)
                    let slice = Array(rgb[(window.lowerBound * width * 3)..<(window.upperBound * width * 3)])
                    // θ_f is the FRAME's statistic, never a band's.
                    let band = operation.apply(rgb: slice, width: width, imageHeight: height, firstRow: window.lowerBound, rowCount: window.count,
                                               rows: rows, threshold: whole.threshold)
                    for (offset, y) in rows.enumerated() {
                        for x in 0..<width {
                            let pixel = y * width + x, local = offset * width + x
                            if band.eligibility[local].bitPattern != whole.eligibility[pixel].bitPattern
                                || band.fields.response[local].bitPattern != whole.fields.response[pixel].bitPattern { differing += 1 }
                            for channel in 0..<3 where band.rgb[local * 3 + channel].bitPattern != whole.rgb[pixel * 3 + channel].bitPattern {
                                differing += 1
                            }
                        }
                    }
                    first = rows.upperBound
                }
            }
            #expect(differing == 0, "\(values) at \(scale): \(differing) values differ")
            report.append(["values": "\(values)", "scale": scale, "halo": operation.halo, "differing": differing])
        }
        writeS13Evidence("T-TILE-cpu.json", ["cases": report])
    }

    // MARK: The masking rule (ADR-062.3 candidate)

    @Test("Masking policy: nearest rank in integers, the 16 px border left out, e continuous in m and monotone in g, scale invariance of J")
    func maskPolicy() throws {
        let policy = SharpenMaskPolicy.candidate
        #expect(policy.version == 1 && policy.percentileNumerator == 95 && policy.percentileDenominator == 100 && policy.widthDivisor == 3
            && policy.borderExclusion == 16 && !SharpenMaskPolicy.isFrozen)
        #expect(policy.rank(count: 1) == 1 && policy.rank(count: 20) == 19 && policy.rank(count: 21) == 20 && policy.rank(count: 0) == 1)
        #expect(policy.interior(width: 64, height: 40).columns == 16..<48 && policy.interior(width: 64, height: 40).rows == 16..<24)
        #expect(policy.interior(width: 32, height: 40).columns == 0..<32, "a frame at most 32 px wide is used whole")
        // A 40×40 frame whose interior (8×8) holds 1…64 and whose border holds 1000: θ = 61 (rank 61 of 64).
        var edge = [Double](repeating: 1000, count: 40 * 40)
        var value = 1.0
        for y in 16..<24 { for x in 16..<24 { edge[y * 40 + x] = value; value += 1 } }
        #expect(policy.threshold(edge: edge, width: 40, height: 40).value == 61 && policy.threshold(edge: edge, width: 40, height: 40).samples == 64)
        edge[16 * 40 + 16] = .nan
        #expect(policy.threshold(edge: edge, width: 40, height: 40).samples == 63, "non-finite samples are left out")
        // e: 1 at m = 0; at m = 1, 1 for g ≥ θ and 0 for g ≤ ⅔θ; continuous (≤ 0.0045 per 0.001 of m); monotone in g.
        let theta = 0.03
        for g in stride(from: 0.0, through: 0.1, by: 0.0025) {
            #expect(policy.eligibility(edge: g, threshold: theta, masking: 0) == 1)
            var previous = policy.eligibility(edge: g, threshold: theta, masking: 0)
            for step in 1...1000 {
                let e = policy.eligibility(edge: g, threshold: theta, masking: Double(step) / 1000)
                #expect(abs(e - previous) <= 0.0045 + 1e-12)
                previous = e
            }
        }
        #expect(policy.eligibility(edge: theta, threshold: theta, masking: 1) == 1 && policy.eligibility(edge: 2 * theta / 3, threshold: theta, masking: 1) < 1e-15)
        for m in [0.2, 0.5, 1.0] {
            let series = stride(from: 0.0, through: 0.1, by: 0.001).map { policy.eligibility(edge: $0, threshold: theta, masking: m) }
            #expect(zip(series, series.dropFirst()).allSatisfy { $0 <= $1 }, "monotone in g at m \(m)")
        }
        #expect(policy.eligibility(edge: 0.5, threshold: 0, masking: 1) == 1, "θ = 0 (a flat frame): every pixel eligible")
        // Exposure before the cube root scales J, g and θ_f together: the mask does not change (card E-SHARP-b).
        let rgb = S13Image.structured(width: 48, height: 48, seed: 0x5CA1)
        let operation = SharpenOperator(try Self.sharpen(60, 12, 36, 60))
        let base = operation.apply(rgb: rgb, width: 48, height: 48)
        let brighter = operation.apply(rgb: rgb.map { $0 * exp2(0.9) }, width: 48, height: 48)
        #expect(abs(brighter.threshold / base.threshold - exp2(0.3)) < 1e-9)
        #expect(zip(base.eligibility, brighter.eligibility).allSatisfy { abs($0 - $1) < 1e-9 })
    }

    @Test("The rank selection is exact: two streaming passes equal sorting, with ties, zeros, −0 and non-finite values")
    func rankSelection() {
        var generator = S13Random(state: 0x5131)
        for trial in 0..<40 {
            let count = [1, 2, 7, 64, 1000, 65_537][trial % 6] + trial
            var values: [Float] = (0..<count).map { _ in
                let unit = Float(generator.unit())
                switch generator.next() % 10 {
                case 0: return 0
                case 1: return -0.0
                case 2: return 0.5 // ties
                case 3: return .nan
                case 4: return unit * 1e-30 // subnormal territory
                default: return unit * Float(generator.next() % 4 + 1)
                }
            }
            if trial % 7 == 0 { values.append(.infinity) }
            let finite = values.filter(\.isFinite).map { $0 > 0 ? $0 : 0 }.sorted()
            let rank = SharpenMaskPolicy.candidate.rank(count: finite.count)
            var selector = FloatRankSelector()
            values.withUnsafeBufferPointer { selector.count($0) }
            guard !finite.isEmpty else {
                let selected = selector.select(rank: rank)
                #expect(!selected)
                continue
            }
            #expect(selector.count == finite.count && selector.select(rank: rank))
            // The second pass in two pieces (as bands deliver it).
            let half = values.count / 2
            values[..<half].withUnsafeBufferPointer { selector.refine($0) }
            values[half...].withUnsafeBufferPointer { selector.refine($0) }
            #expect(selector.result == finite[rank - 1], "trial \(trial): \(String(describing: selector.result)) vs \(finite[rank - 1])")
        }
        var empty = FloatRankSelector()
        #expect(!empty.select(rank: 1) && empty.result == nil)
    }

    @Test("DIAG-02 truth (CPU): the views are the operator's own fields; J′ − J = a·e·R exactly as applied; Amount 0 still has e and R")
    func diagnosticFieldsCPU() throws {
        let rgb = S13Image.structured(width: 40, height: 40, seed: 0xD1A6)
        let output = SharpenOperator(try Self.sharpen(80, 15, 40, 50)).apply(rgb: rgb, width: 40, height: 40)
        for pixel in 0..<(40 * 40) {
            let delta = output.sharpenedRoot[pixel] - output.fields.root[pixel]
            #expect(abs(delta - 0.8 * output.eligibility[pixel] * output.fields.response[pixel]) < 1e-15)
            #expect(output.maskView[pixel] == output.eligibility[pixel])
            #expect(output.responseView[pixel] == min(max(0.5 + 4 * output.fields.response[pixel], 0), 1))
            #expect(abs(output.amountView[pixel] - Self.luminance(output.rgb, pixel)) < 1e-15)
        }
        // Amount 0: the output is the input, but the eligibility and response are the same fields.
        let zero = SharpenOperator(try Self.sharpen(0, 15, 40, 50)).apply(rgb: rgb, width: 40, height: 40, threshold: output.threshold)
        #expect(zero.eligibility == output.eligibility && zero.fields.response == output.fields.response)
        #expect(zip(zero.rgb, rgb).allSatisfy { abs($0 - $1) <= 1e-15 * max(1, abs($1)) })
        // Radius and Detail change the response through the actual kernels (never the mask image).
        let wider = SharpenOperator(try Self.sharpen(80, 25, 40, 50)).apply(rgb: rgb, width: 40, height: 40)
        let finer = SharpenOperator(try Self.sharpen(80, 15, 90, 50)).apply(rgb: rgb, width: 40, height: 40)
        #expect(wider.fields.response != output.fields.response && finer.fields.response != output.fields.response)
        #expect(finer.eligibility == output.eligibility, "Detail does not change the mask (same σ and threshold)")
    }

    // MARK: GPU (the kernel library from Scripts/test-unit.sh)

    static func kernels() throws -> PhotoImagingKernels {
        try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib, "run through Scripts/test-unit.sh (it builds PhotoImaging.metallib)"))
    }

    static func local(_ image: CIImage, threshold: Double?, scale: Double = 1) -> LocalFilterContext {
        LocalFilterContext(frame: LocalFilterFrame(scale: scale, extent: image.extent),
                           sharpenThreshold: threshold.map { SharpenMaskThreshold(value: $0, reference: .frame) })
    }

    @Test("Packed planes: J and its Gaussian on the GPU equal the CPU reference (float32 path ≤ 2e-6; half-float graph path ≤ 2e-5)")
    func packedGaussianGPU() throws {
        let kernels = try Self.kernels()
        let width = 64, height = 48
        let rgb = S13Image.structured(width: width, height: height, seed: 0xB10B)
        let image = Pixels.image(S13Image.rgba(rgb), width: width, colorSpace: WorkingSpaces.linearRec2020)
        let rootCPU = (0..<(width * height)).map { cbrt(Self.luminance(rgb, $0)) }
        let context = S04ExposureAndKernelTests.renderContext
        var report: [String: Double] = [:]
        for sigma in [0.5, 1.0, 1.84, 3.0] {
            let cpu = LocalFilters.gaussian(rootCPU, width: width, height: height, sigma: sigma)
            let root = try #require(kernels.detail.luminanceRoot.apply(extent: image.extent, arguments: [image]))
            let blurred = try DevelopGraph.packedGaussian(root, sigma: sigma, extent: image.extent, kernels: kernels.detail)
            let shown = try #require(kernels.detail.unpack.apply(extent: image.extent, arguments: [blurred]))
            for (name, graphContext, bound) in [("float", context.exportGraphContext, 2e-6), ("half", context.graphContext, 2e-5)] {
                let gpu = Pixels.renderFloat(shown, context: graphContext, width: width, height: height, colorSpace: nil)
                let worst = (0..<(width * height)).map { abs(Double(gpu[$0 * 4]) - cpu[$0]) }.max() ?? .infinity
                #expect(worst <= bound, "σ \(sigma) \(name): \(worst)")
                report["\(name)-sigma-\(sigma)"] = worst
            }
        }
        writeS13Evidence("T-PREC-packed-gaussian.json", report)
    }

    @Test("T-PREC: the sharpen kernel against the CPU reference: |ΔJ| ≤ 2e-4 over 10 parameter sets and two scales")
    func sharpenGPU() throws {
        let kernels = try Self.kernels()
        let width = 72, height = 56
        let rgb = S13Image.structured(width: width, height: height, seed: 0x5EAD)
        let image = Pixels.image(S13Image.rgba(rgb), width: width, colorSpace: WorkingSpaces.linearRec2020)
        let context = S04ExposureAndKernelTests.renderContext.exportGraphContext
        var worstOverall = 0.0
        for (values, scale) in [(try Self.sharpen(40, 10, 25, 0), 1.0), (try Self.sharpen(60, 12, 36, 30), 1.0), (try Self.sharpen(150, 30, 100, 100), 1.0),
                                (try Self.sharpen(150, 5, 0, 0), 1.0), (try Self.sharpen(1, 10, 25, 50), 1.0), (try Self.sharpen(100, 20, 50, 70), 0.5),
                                (try Self.sharpen(60, 12, 36, 30), 2560.0 / 6960.0), (try Self.sharpen(120, 15, 75, 15), 1.0),
                                (try Self.sharpen(80, 30, 0, 100), 1.0), (try Self.sharpen(25, 7, 10, 99), 1.0)] {
            let operation = SharpenOperator(values, scale: scale)
            let cpu = operation.apply(rgb: rgb, width: width, height: height)
            let output = try DevelopGraph.applySharpen(values, to: image, local: Self.local(image, threshold: cpu.threshold, scale: scale), kernels: kernels)
            let gpu = Pixels.renderFloat(output, context: context, width: width, height: height, colorSpace: WorkingSpaces.linearRec2020)
            var worst = 0.0
            for pixel in 0..<(width * height) {
                let y = 0.2627 * Double(gpu[pixel * 4]) + 0.6780 * Double(gpu[pixel * 4 + 1]) + 0.0593 * Double(gpu[pixel * 4 + 2])
                worst = max(worst, abs(cbrt(y) - cpu.sharpenedRoot[pixel]))
                #expect(gpu[pixel * 4 + 3] == 1, "alpha unchanged")
            }
            #expect(worst <= 2e-4, "\(values) at scale \(scale): \(worst)")
            worstOverall = max(worstOverall, worst)
        }
        writeS13Evidence("T-PREC-sharpen.json", ["worstJ": worstOverall, "boundJ": 2e-4])
    }

    @Test("DIAG-02 truth (GPU): the Masking, Radius/Detail and Amount views equal the operator's fields within 1/255 as displayed")
    func diagnosticViewsGPU() throws {
        let kernels = try Self.kernels()
        let width = 64, height = 48
        let rgb = S13Image.structured(width: width, height: height, seed: 0xD1A2)
        let image = Pixels.image(S13Image.rgba(rgb), width: width, colorSpace: WorkingSpaces.linearRec2020)
        let context = S04ExposureAndKernelTests.renderContext.exportGraphContext
        var report: [String: Double] = [:]
        for values in [try Self.sharpen(60, 12, 36, 30), try Self.sharpen(0, 20, 80, 60), try Self.sharpen(150, 30, 100, 100)] {
            let cpu = SharpenOperator(values).apply(rgb: rgb, width: width, height: height)
            let develop = DevelopValues(sharpen: values)
            let local = Self.local(image, threshold: cpu.threshold)
            for view in SharpenDiagnosticView.allCases {
                let shown = try DevelopGraph.sharpenDiagnostic(view, values: develop, input: image, kernels: kernels, local: local)
                let displayed = Pixels.renderFloat(shown, context: context, width: width, height: height, colorSpace: WorkingSpaces.sRGB)
                var worst = 0.0
                for pixel in 0..<(width * height) {
                    let expected: Double
                    switch view {
                    case .mask: expected = cpu.maskView[pixel]
                    case .response: expected = cpu.responseView[pixel]
                    case .amount:
                        let y = cpu.amountView[pixel]
                        guard y > 0.002, y < 0.95 else { continue }
                        expected = HistogramBinner.sRGBEncode(y)
                    }
                    for channel in 0..<3 { worst = max(worst, abs(Double(displayed[pixel * 4 + channel]) - expected)) }
                }
                #expect(worst <= 1.0 / 255, "\(view) at \(values): \(worst)")
                report["\(view.rawValue)-\(values.amount)-\(values.radiusTenths)-\(values.detail)-\(values.masking)"] = worst
            }
        }
        writeS13Evidence("DIAG-02-gpu-views.json", report)
    }

    @Test("T-TILE (GPU): the sharpened frame rendered whole equals it rendered in 512-row bands, bit for bit (float32 export path)")
    func gpuBands() throws {
        let kernels = try Self.kernels()
        let width = 96, height = 1300
        let rgb = S13Image.structured(width: width, height: height, seed: 0x7113)
        let image = Pixels.image(S13Image.rgba(rgb), width: width, colorSpace: WorkingSpaces.linearRec2020)
        let values = try Self.sharpen(150, 30, 60, 40)
        let theta = SharpenOperator(values).frameThreshold(rgb: rgb, width: width, height: height).value
        let output = try DevelopGraph.applySharpen(values, to: image, local: Self.local(image, threshold: theta), kernels: kernels)
        let context = S04ExposureAndKernelTests.renderContext.exportGraphContext
        let whole = Pixels.renderFloat(output, context: context, width: width, height: height, colorSpace: WorkingSpaces.linearRec2020)
        var banded = [Float](repeating: .nan, count: width * height * 4)
        var top = 0
        while top < height {
            let rows = min(512, height - top)
            banded.withUnsafeMutableBytes { raw in
                context.render(output, toBitmap: raw.baseAddress! + top * width * 16, rowBytes: width * 16,
                               bounds: CGRect(x: 0, y: height - top - rows, width: width, height: rows), format: .RGBAf,
                               colorSpace: WorkingSpaces.linearRec2020)
            }
            top += rows
        }
        let differing = zip(whole, banded).filter { $0.bitPattern != $1.bitPattern }.count
        #expect(differing == 0, "\(differing) values differ between the whole frame and 512-row bands")
        writeS13Evidence("T-TILE-gpu.json", ["width": width, "height": height, "bandRows": 512, "differingValues": differing, "halo": LocalFilters.sharpenHalo(sigma: 3)])
    }

    @Test("The mask statistic on the GPU: the edge-measure readback gives the CPU θ_f (≤ 1e-5 relative), in one pass or two")
    func gpuStatistic() throws {
        let kernels = try Self.kernels()
        let width = 160, height = 120
        let rgb = S13Image.structured(width: width, height: height, seed: 0x7E7A)
        let image = Pixels.image(S13Image.rgba(rgb), width: width, colorSpace: WorkingSpaces.linearRec2020)
        let context = S04ExposureAndKernelTests.renderContext
        for (values, scale) in [(try Self.sharpen(60, 12, 36, 30), 1.0), (try Self.sharpen(60, 30, 0, 100), 1.0), (try Self.sharpen(60, 10, 25, 30), 0.3678)] {
            let cpu = SharpenOperator(values, scale: scale).frameThreshold(rgb: rgb, width: width, height: height)
            let frame = LocalFilterFrame(scale: scale, extent: image.extent)
            let edge = try DevelopGraph.sharpenEdgeMeasure(image, values: values, frame: frame, kernels: kernels)
            for limit in [SharpenAnalysis.inMemorySamples, 0] {
                for graphContext in [context.exportGraphContext, context.graphContext] {
                    let measured = try SharpenAnalysis.measure(edge: edge, extent: image.extent, policy: .candidate, context: graphContext, gate: context.gate,
                                                               inMemorySamples: limit)
                    #expect(measured.samples == cpu.samples, "the interior")
                    #expect(abs(measured.value - cpu.value) <= 1e-5 * max(cpu.value, 1e-3), "\(values) at \(scale): \(measured.value) vs \(cpu.value)")
                }
            }
        }
    }

    @Test("The graph: a sharpen node only at Amount above 0, in its slot; `before: .sharpen` stops before it; refusals are typed, never skips")
    func graphNode() throws {
        let stored = try SharpenValues(radiusTenths: 15, masking: 40)
        #expect(DevelopGraph.nodes(DevelopValues(sharpen: stored)).isEmpty, "recipe identity is not render identity")
        let active = try Self.sharpen(60, 12, 36, 30)
        let values = DevelopValues(exposure: .clamping(hundredths: 37), sharpen: active)
        #expect(DevelopGraph.nodes(values) == [.exposure(hundredths: 37), .sharpen(active)])
        #expect(DevelopGraph.compile(values)[GraphSlot.sharpen.rawValue].node == .sharpen(active))
        #expect(DevelopGraph.nodes(DevelopValues(noiseReduction: try NoiseReductionValues(color: 60))).isEmpty, "noise reduction is a decode override")
        let image = Pixels.image([0.1, 0.2, 0.3, 1, 0.4, 0.4, 0.4, 1], width: 2, colorSpace: WorkingSpaces.linearRec2020)
        // T-ID: no node, the input object itself.
        #expect(try DevelopGraph.apply(DevelopValues(sharpen: stored), to: image) === image)
        // Without the kernels, the frame or the threshold: typed refusals.
        #expect(caughtPhotoError { _ = try DevelopGraph.apply(DevelopValues(sharpen: active), to: image, kernels: nil, local: Self.local(image, threshold: 0.1)) }?.code
            == .resourceUnavailable)
        #expect(caughtPhotoError { try DevelopGraph.preflight(DevelopValues(sharpen: active), kernels: nil) }?.code == .resourceUnavailable)
        #expect(caughtPhotoError { try DevelopGraph.preflight(DevelopValues(sharpen: stored), kernels: nil) } == nil)
        if photoImagingMetallib != nil {
            let kernels = try Self.kernels()
            #expect(caughtPhotoError { _ = try DevelopGraph.apply(DevelopValues(sharpen: active), to: image, kernels: kernels) }?.code == .invalidInput,
                    "no frame: never rendered at a guessed scale")
            #expect(caughtPhotoError { _ = try DevelopGraph.apply(DevelopValues(sharpen: active), to: image, kernels: kernels,
                                                                   local: Self.local(image, threshold: nil)) }?.code == .invalidInput,
                    "Masking without the frame's threshold: never unmasked")
            let unmasked = try Self.sharpen(60, 12, 36, 0)
            #expect(caughtPhotoError { _ = try DevelopGraph.apply(DevelopValues(sharpen: unmasked), to: image, kernels: kernels,
                                                                   local: Self.local(image, threshold: nil)) } == nil, "Masking 0 needs no threshold")
            // `before: .sharpen` returns the stage input: the exposure only.
            let stage = try DevelopGraph.apply(values, to: image, kernels: kernels, local: Self.local(image, threshold: 0.1), before: .sharpen)
            let pixels = Pixels.renderFloat(stage, context: S04ExposureAndKernelTests.renderContext.exportGraphContext, width: 2, colorSpace: nil)
            #expect(abs(Double(pixels[0]) - 0.1 * ExposureValue.clamping(hundredths: 37).linearScale.double) < 1e-6)
        }
        #expect(PhotoImagingKernels.kernelVersion == 10, "ADR-144 P5 (after ADR-140 on ADR-143's 9, ADR-143's 8 and detailBand v2's 7)")
    }

    // MARK: The engine (synthetic test pattern; kernel library required)

    static func engine() throws -> DevelopRenderEngine {
        // ADR-091 item 5: not a memory test (a fixed footprint; S14 uses this engine too).
        try DevelopRenderEngine(configuration: DevelopRenderEngine.Configuration(kernelLibraryURL: photoImagingMetallib), digester: TestDigester(),
                                diskCache: nil, footprint: ScriptedFootprint.small())
    }

    static func request(_ source: RawSourceHandle, values: DevelopValues, diagnostic: DiagnosticKind = .none, zoom: ZoomLevel = .fit) -> RenderRequest {
        RenderRequest(
            variantID: VariantID(), generation: 1, source: source, values: values, recipeHash: TestDigester().sha256(of: Data("\(values)".utf8)),
            quality: .fit, view: ViewTransform(zoom: zoom, center: .center, canvasPixelWidth: 640, canvasPixelHeight: 480), region: nil,
            diagnostic: diagnostic, display: .sRGBFallback, inputTimestamp: nil
        )
    }

    @Test("Engine: the analysis node computes θ_f once per frame state (upstream values, radius, scale); Amount, Detail, Masking reuse it")
    func engineAnalysis() async throws {
        _ = try Self.kernels()
        let engine = try Self.engine()
        defer { engine.shutdown() }
        let source = S08WhiteBalanceTests.source(31)
        _ = try engine.materializeTestPattern(for: source, width: 640, height: 426)
        var values = DevelopValues(sharpen: try Self.sharpen(60, 12, 36, 30))
        let first = try await engine.render(Self.request(source, values: values))
        #expect(first.identity.isExact && first.identity.approximation == .none)
        #expect(engine.statistics().sharpenThresholdsComputed == 1)
        // Amount, Detail and Masking do not change the statistic.
        for field in [SharpenField.amount, .detail, .masking] {
            values.sharpen = values.sharpen.with(field, values.sharpen[field] + 10)
            _ = try await engine.render(Self.request(source, values: values))
        }
        #expect(engine.statistics().sharpenThresholdsComputed == 1 && engine.statistics().sharpenThresholdCacheHits >= 3)
        // The radius and an upstream value do.
        values.sharpen = values.sharpen.with(.radius, 20)
        _ = try await engine.render(Self.request(source, values: values))
        values.exposure = .clamping(hundredths: 50)
        _ = try await engine.render(Self.request(source, values: values))
        #expect(engine.statistics().sharpenThresholdsComputed == 3)
        // Masking 0 needs none.
        values.sharpen = values.sharpen.with(.masking, 0)
        values.exposure = .clamping(hundredths: -50)
        _ = try await engine.render(Self.request(source, values: values))
        #expect(engine.statistics().sharpenThresholdsComputed == 3)
        // The views: every one renders, with its identity; the mask view needs θ even at Amount 0.
        let zero = DevelopValues(sharpen: try Self.sharpen(0, 12, 36, 30))
        for view in SharpenDiagnosticView.allCases {
            let kind = view.kind(controlID: "sharpen.amount", gestureID: UUID())
            let frame = try await engine.render(Self.request(source, values: zero, diagnostic: kind))
            #expect(frame.identity.diagnostic == kind)
        }
        // A fit request has nothing to refine; the histogram follows the sharpened output.
        #expect(!(await engine.refineSharpenAnalysis(Self.request(source, values: values))))
        #expect(await engine.histogram(Self.request(source, values: DevelopValues(sharpen: try Self.sharpen(60, 12, 36, 30)))) != nil)
        writeS13Evidence("engine-analysis.json", ["computed": engine.statistics().sharpenThresholdsComputed,
                                                  "hits": engine.statistics().sharpenThresholdCacheHits,
                                                  "lastMilliseconds": engine.statistics().lastSharpenThresholdMilliseconds,
                                                  "lastSamples": engine.statistics().lastSharpenThresholdSamples])
    }

    // MARK: Provider noise reduction on real files (explicit corpus only; NOT RUN otherwise)

    /// The R7 files and the high-ISO files of the corpus, the named lab files first when present.
    static func noiseFiles(_ limit: Int) -> [URL] {
        let all = Real.corpusFiles(["highiso", "r7"])
        let named = all.filter { $0.lastPathComponent.contains("48666") || $0.lastPathComponent.contains("54192") }
        return Array((named + all.filter { !named.contains($0) }).prefix(limit))
    }

    /// Full-resolution pixels of the centered 512 × 512 crop decoded with `config` (linear Rec.2020).
    static func crop(_ handle: RawSourceHandle, _ config: DecodeConfig) throws -> (rgba: [Float], width: Int, height: Int) {
        let full = try Real.provider.fullResolutionImage(handle, config: config)
        let width = min(512, Int(full.extent.width)), height = min(512, Int(full.extent.height))
        let rect = CGRect(x: (full.extent.width - CGFloat(width)) / 2, y: (full.extent.height - CGFloat(height)) / 2, width: CGFloat(width),
                          height: CGFloat(height)).integral
        var out = [Float](repeating: 0, count: width * height * 4)
        out.withUnsafeMutableBytes { raw in
            Real.renderContext.providerContext.render(full, toBitmap: raw.baseAddress!, rowBytes: width * 16, bounds: rect, format: .RGBAf,
                                                      colorSpace: WorkingSpaces.linearRec2020)
        }
        return (out, width, height)
    }

    /// The 8 flattest 32 × 32 windows of a crop (lowest mean gradient of the σ = 2 Gaussian of J).
    static func flatPatches(_ rgba: [Float], width: Int, height: Int) -> [(x: Int, y: Int)] {
        let root = (0..<(width * height)).map { cbrt(0.2627 * Double(rgba[$0 * 4]) + 0.6780 * Double(rgba[$0 * 4 + 1]) + 0.0593 * Double(rgba[$0 * 4 + 2])) }
        let smooth = LocalFilters.gaussian(root, width: width, height: height, sigma: 2)
        var windows: [(x: Int, y: Int, score: Double)] = []
        for y in stride(from: 0, through: height - 32, by: 32) {
            for x in stride(from: 0, through: width - 32, by: 32) {
                var total = 0.0
                for yy in y..<(y + 31) {
                    for xx in x..<(x + 31) {
                        total += abs(smooth[yy * width + xx + 1] - smooth[yy * width + xx]) + abs(smooth[(yy + 1) * width + xx] - smooth[yy * width + xx])
                    }
                }
                windows.append((x, y, total))
            }
        }
        return windows.sorted { $0.score < $1.score }.prefix(8).map { ($0.x, $0.y) }
    }

    /// σ of Oklab L (luminance) or √(var a + var b) (color) inside one patch.
    static func patchSigma(_ rgba: [Float], width: Int, patch: (x: Int, y: Int), chroma: Bool) -> Double {
        var values: [(Double, Double, Double)] = []
        for y in patch.y..<(patch.y + 32) {
            for x in patch.x..<(patch.x + 32) {
                let index = (y * width + x) * 4
                values.append(S08Oklab.lab(Double(rgba[index]), Double(rgba[index + 1]), Double(rgba[index + 2])))
            }
        }
        func variance(_ series: [Double]) -> Double {
            let mean = series.reduce(0, +) / Double(series.count)
            return series.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(series.count)
        }
        return chroma ? (variance(values.map(\.1)) + variance(values.map(\.2))).squareRoot() : variance(values.map(\.0)).squareRoot()
    }

    @Test("NR-F1: at its defaults noise reduction is no override; an override equal to the default decodes the identical pixels",
          .enabled(if: corpusFolder != nil))
    func nrDefaults() throws {
        var rows: [[String: Any]] = []
        for url in Self.noiseFiles(3) {
            let handle = try Real.handle(url)
            let inspection = Real.provider.inspect(handle)
            let (base, _) = Real.config(handle, inspection)
            #expect(DevelopValues(noiseReduction: .defaults).providerOverrides.isEmpty)
            var atDefault = ProviderOverrides.none
            atDefault[.colorNoiseReductionAmount] = 25
            atDefault[.contrastAmount] = 0
            if inspection.supports(.luminanceNoiseReductionAmount) { atDefault[.luminanceNoiseReductionAmount] = 0 }
            let anchored = try base.applying(atDefault)
            for control in atDefault.controls {
                #expect(anchored.effectiveValue(control.rawValue) == base.effectiveValue(control.rawValue), "\(url.lastPathComponent) \(control)")
            }
            let plain = try Self.crop(handle, base), same = try Self.crop(handle, anchored)
            let differing = zip(plain.rgba, same.rgba).filter { $0.bitPattern != $1.bitPattern }.count
            #expect(differing == 0, "\(url.lastPathComponent): \(differing) values differ")
            rows.append(["file": url.lastPathComponent, "decoder": inspection.defaultDecoderVersion, "differing": differing,
                         "readBack": ["color": base.effectiveValue("colorNoiseReductionAmount") ?? -1,
                                      "luminance": base.effectiveValue("luminanceNoiseReductionAmount") ?? -1,
                                      "contrast": base.effectiveValue("contrastAmount") ?? -1]])
        }
        writeS13Evidence("NR-F1-defaults.json", ["files": rows])
    }

    /// NR-F2. Color: the provider's colour noise reduction does nearly all its work between 0 and the default 25 (σ falls
    /// to 3-28 % of σ at 0 on every flat patch of the corpus); above the default the residual on a 32 × 32 patch is mostly
    /// the scene's own chroma structure (the two halves of a patch differ by a median 1-84 %), and Apple's NR moves it a
    /// little either way (2026-11-14, slider steps of 5: −25.5 % … +7.1 % of the patch's own σ, at most 0.59 % of σ at 0).
    /// So a rise is judged against the noise the control acts on: every patch falls to ≤ 50 % of σ at 0 by the default,
    /// and no step 25→50→75→100 raises it by more than 1 % of σ at 0. Luminance keeps the per-step 2 % rule.
    @Test("NR-F2: flat-patch noise does not rise over Color (σ at 25 ≤ 50 % of σ at 0; each step above 25 rises ≤ 1 % of σ at 0, every patch) and, on decoder 8, Luminance 0/25/50/75/100 (≤ 2 % per step on ≥ 95 % of patches)",
          .enabled(if: corpusFolder != nil))
    func nrMonotone() throws {
        var pooled = (color: (monotone: 0, total: 0), luminance: (monotone: 0, total: 0))
        var rows: [[String: Any]] = []
        for url in Self.noiseFiles(4) {
            let handle = try Real.handle(url)
            let inspection = Real.provider.inspect(handle)
            let (base, _) = Real.config(handle, inspection)
            let reference = try Self.crop(handle, base)
            let patches = Self.flatPatches(reference.rgba, width: reference.width, height: reference.height)
            for (field, chroma) in [(NoiseReductionField.color, true), (.luminance, false)] {
                guard inspection.noiseReductionSupport(field).isSupported else {
                    rows.append(["file": url.lastPathComponent, "field": field.rawValue, "skipped": inspection.noiseReductionSupport(field).reason ?? ""])
                    continue
                }
                var series: [[Double]] = []
                for value in [0, 25, 50, 75, 100] {
                    let values = DevelopValues(noiseReduction: NoiseReductionValues.defaults.with(field, value))
                    let crop = try Self.crop(handle, try base.applying(values.providerOverrides))
                    series.append(patches.map { Self.patchSigma(crop.rgba, width: crop.width, patch: $0, chroma: chroma) })
                }
                var monotone = 0
                if chroma {
                    // series: Color 0, 25, 50, 75, 100. The rule above, per patch.
                    for patch in patches.indices {
                        let atZero = series[0][patch]
                        let reduced = series[1][patch] <= 0.5 * atZero
                        let noRise = (1..<(series.count - 1)).allSatisfy { series[$0 + 1][patch] - series[$0][patch] <= 0.01 * atZero }
                        if reduced && noRise { monotone += 1 }
                    }
                } else {
                    for patch in patches.indices where zip(series, series.dropFirst()).allSatisfy({ $1[patch] <= 1.02 * $0[patch] }) { monotone += 1 }
                }
                if field == .color { pooled.color.monotone += monotone; pooled.color.total += patches.count } else {
                    pooled.luminance.monotone += monotone
                    pooled.luminance.total += patches.count
                }
                rows.append(["file": url.lastPathComponent, "decoder": inspection.defaultDecoderVersion, "field": field.rawValue,
                             "monotone": monotone, "patches": patches.count, "sigma": series])
            }
        }
        if pooled.color.total > 0 {
            #expect(pooled.color.monotone == pooled.color.total, "color: \(pooled.color.monotone) of \(pooled.color.total) patches meet the rule")
        }
        if pooled.luminance.total > 0 {
            #expect(Double(pooled.luminance.monotone) >= 0.95 * Double(pooled.luminance.total),
                    "luminance: \(pooled.luminance.monotone) of \(pooled.luminance.total) patches monotone")
        }
        writeS13Evidence("NR-F2-monotone.json", ["files": rows, "pooled": ["color": [pooled.color.monotone, pooled.color.total],
                                                                         "luminance": [pooled.luminance.monotone, pooled.luminance.total]]])
    }

    @Test("The decoder rule on real files: Luminance is offered exactly when the decoder read back is 8; the drag session sets the mapped values",
          .enabled(if: corpusFolder != nil))
    func nrDecoderRule() throws {
        var decoders: [String: Int] = [:]
        for url in Real.corpusFiles(["r7", "highiso", "portrait"]).prefix(40) {
            guard let handle = try? Real.handle(url) else { continue }
            let inspection = Real.provider.inspect(handle)
            guard inspection.decodability.isDecodable else { continue }
            decoders[inspection.defaultDecoderVersion, default: 0] += 1
            #expect(inspection.noiseReductionSupport(.luminance).isSupported == (inspection.defaultDecoderVersion == "8"), "\(url.lastPathComponent)")
        }
        // The reused drag-session filter receives the same provider values as a fresh configured one.
        if let url = Self.noiseFiles(1).first {
            let handle = try Real.handle(url)
            let inspection = Real.provider.inspect(handle)
            let (base, _) = Real.config(handle, inspection)
            let config = try base.applying(DevelopValues(noiseReduction: try NoiseReductionValues(luminanceContrast: 30, color: 70)).providerOverrides)
            let fresh = try Real.provider.configuredFilter(handle, config: config)
            let reused = try Real.provider.configuredFilter(handle, config: base)
            Real.provider.applyOverridableControls(reused, config: config)
            #expect(fresh.colorNoiseReductionAmount == reused.colorNoiseReductionAmount && fresh.contrastAmount == reused.contrastAmount)
            #expect(abs(Double(fresh.colorNoiseReductionAmount) - (config.effectiveValue("colorNoiseReductionAmount") ?? -1)) < 1e-6)
        }
        writeS13Evidence("NR-decoders.json", ["decoders": decoders])
    }
}

private extension Float {
    var double: Double { Double(self) }
}

/// A small deterministic generator (SplitMix64) for the selection tests.
struct S13Random {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Uniform in [0, 1).
    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
}
