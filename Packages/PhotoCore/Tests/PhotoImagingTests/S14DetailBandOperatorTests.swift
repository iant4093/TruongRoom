import CoreGraphics
import CoreImage
import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@_spi(Testing) @testable import PhotoImaging

let s14Evidence: URL? = ProcessInfo.processInfo.environment["TR_S14_EVIDENCE"].flatMap {
    $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true)
}

/// Writes a JSON evidence file when `Scripts/test-unit.sh --s14-evidence <dir>` was given.
func writeS14Evidence(_ name: String, _ object: Any) {
    guard let s14Evidence, JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return }
    try? FileManager.default.createDirectory(at: s14Evidence, withIntermediateDirectories: true)
    try? data.write(to: s14Evidence.appending(path: name))
}

/// The independent S14 oracle (Tests/IndependentVerifier/s14_detailband.py): standard-library Python,
/// Float64, no code shared with PhotoImaging; run in its own process.
enum S14Oracle {
    static let script = repositoryRoot.appending(path: "Tests/IndependentVerifier/s14_detailband.py").path(percentEncoded: false)

    static func call(_ arguments: [String], spec: [String: Any]? = nil) throws -> [String: Any] {
        var all = [script] + arguments
        var specURL: URL?
        if let spec {
            let url = FileManager.default.temporaryDirectory.appending(path: "s14-spec-\(UUID().uuidString).json")
            try JSONSerialization.data(withJSONObject: spec).write(to: url)
            all.append(url.path(percentEncoded: false))
            specURL = url
        }
        defer { if let specURL { try? FileManager.default.removeItem(at: specURL) } }
        let result = try S09Oracle.run("/usr/bin/python3", ["-B"] + all)
        guard result.status == 0, let object = try JSONSerialization.jsonObject(with: result.stdout) as? [String: Any] else {
            throw S09Oracle.Unavailable(description: "s14_detailband.py \(arguments) exit \(result.status): \(result.stderr.suffix(400))")
        }
        return object
    }

    static func doubles(_ value: Any?) -> [Double] { (value as? [NSNumber])?.map(\.doubleValue) ?? [] }
    static func double(_ value: Any?) -> Double { (value as? NSNumber)?.doubleValue ?? .nan }
}

/// OP-DETAIL-BAND-1 (S14): the CPU reference against the operator sheet's printed values and the
/// independent oracle (FIX), bands with their halo against the whole frame (T-TILE, CPU bit for bit
/// and GPU), the analysis node v2 (T-AN2), the GPU kernels against the CPU reference (T-PREC), the
/// graph node and its refusals (T-ID), and the analysis in the render engine.
@Suite("S14 imaging: Clarity and Texture, the analysis node v2, bands, kernels, graph and engine", .serialized)
struct S14DetailBandOperatorTests {
    /// Version-1 values: this suite is OP-DETAIL-BAND-1's (version 2 is `DetailBandV2Tests`).
    static func band(texture: Int = 0, clarity: Int = 0) throws -> DetailBandValues {
        try DetailBandValues(texture: texture, clarity: clarity, version: 1)
    }

    /// The same fields at version 1 (`with` keeps the version; this only guards against a value that went through identity).
    static func versionOne(_ values: DetailBandValues) -> DetailBandValues {
        (try? DetailBandValues(texture: values.texture, clarity: values.clarity, version: 1)) ?? .identity
    }

    /// The sheet's check fixed r_c = 6 and r_m = 2 whatever the signal length; the oracle scales the
    /// fractions the same way (`sheet_constants`).
    static func sheetConstants(length: Int) -> DetailBandConstants {
        let sheet = DetailBandConstants.sheet
        return DetailBandConstants(
            version: sheet.version, clarityRadiusFraction: 6.0 / Double(length), clarityEpsilon: sheet.clarityEpsilon,
            midRadiusFraction: 2.0 / Double(length), midRadiusMinimum: sheet.midRadiusMinimum, textureEpsilon: sheet.textureEpsilon,
            noiseGate: sheet.noiseGate, clarityGain: sheet.clarityGain, textureGain: sheet.textureGain, midtoneWidth: sheet.midtoneWidth
        )
    }

    /// A gray image whose L equals `levels` (Y = 0.18·2^L on every channel).
    static func gray(_ levels: [Double]) -> [Double] {
        levels.flatMap { level -> [Double] in
            let y = 0.18 * exp2(level)
            return [y, y, y]
        }
    }

    /// The 1D signal through the operator with the sheet's radii (analysis = the signal itself).
    static func signal(_ levels: [Double], texture: Int, clarity: Int) throws -> [Double] {
        let constants = sheetConstants(length: levels.count)
        let values = try band(texture: texture, clarity: clarity)
        let coefficients = clarity == 0 ? nil
            : ClarityCoefficients.make(logLuminance: levels.map { Float($0) }, width: levels.count, height: 1, constants: constants)
        let operation = DetailBandOperator(values, renderLongEdge: levels.count, constants: constants)
        return operation.apply(rgb: gray(levels), width: levels.count, height: 1, clarity: coefficients).outputLogLuminance
    }

    static func amplitude(_ values: ArraySlice<Double>) -> Double { ((values.max() ?? 0) - (values.min() ?? 0)) / 2 }

    /// A structured linear Rec.2020 test image: a log ramp, blocky edges of 0.25–2 EV, fine texture and noise.
    static func structured(width: Int, height: Int, seed: UInt64) -> [Double] {
        let noise = S13Image.lcg(seed: seed, width: width, height: height)
        var out = [Double](repeating: 0, count: width * height * 3)
        for y in 0..<height {
            for x in 0..<width {
                let block = (x / 11 + y / 7) % 3
                let edge = [0.0, 1.0, -1.25][block]
                let ramp = -5 + 7 * Double(x) / Double(max(1, width - 1))
                let fine = 0.06 * sin(Double(x) * 2.1) * cos(Double(y) * 1.7)
                for channel in 0..<3 {
                    let index = (y * width + x) * 3 + channel
                    out[index] = 0.18 * exp2(ramp + edge + fine + 0.04 * (noise[index] - 0.5)) * [1.08, 1.0, 0.9][channel]
                }
            }
        }
        return out
    }

    static func logPlane(_ rgb: [Double], width: Int, height: Int) -> [Float] {
        (0..<(width * height)).map { Float(DetailBandOperator.logLuminance(rgb[$0 * 3], rgb[$0 * 3 + 1], rgb[$0 * 3 + 2])) }
    }

    // MARK: FIX: the operator sheet and the independent oracle

    @Test("FIX: the sheet's 1D fixtures (step edges ±0.504965771, sine amplitudes 0.1319/0.0681/0.1179, noise 0.0216/0.0250/0.0090, overshoots); the oracle agrees to 1e-9")
    func sheetFixtures() throws {
        let oracle = try S14Oracle.call(["fixtures"])
        let width = 1024
        let step = (0..<width).map { $0 < 512 ? -0.5 : 0.5 }
        let clarityStep = try Self.signal(step, texture: 0, clarity: 100)
        // Float32 coefficient storage (S89 2.0.2) moves the 9-digit sheet value by about 5e-9.
        #expect(abs(clarityStep[511] + 0.504965771) < 5e-7 && abs(clarityStep[512] - 0.504965771) < 5e-7, "\(clarityStep[511]) \(clarityStep[512])")
        let edges = try #require(oracle["clarityStep"] as? [String: Any])
        #expect(abs(clarityStep[511] - S14Oracle.double(edges["at511"])) < 1e-9 && abs(clarityStep[512] - S14Oracle.double(edges["at512"])) < 1e-9)
        let flat = try Self.signal([Double](repeating: 0.7, count: width), texture: 100, clarity: 100)
        let flatDeviation = flat.map { abs($0 - 0.7) }.max() ?? .infinity
        #expect(flatDeviation <= 1e-7, "flat identity with Float32 coefficients: \(flatDeviation)")
        #expect(abs(flatDeviation - S14Oracle.double(oracle["flatMaxDeviation"])) < 1e-12)
        let sine12 = (0..<width).map { 0.1 * sin(2 * Double.pi * Double($0) / 12) }
        let sine = try #require(oracle["sine12"] as? [String: Any])
        for (texture, clarity, key, sheet) in [(100, 0, "texturePlus", 0.1319), (-100, 0, "textureMinus", 0.0681), (0, 100, "clarityPlus", 0.1179)] {
            let measured = Self.amplitude(try Self.signal(sine12, texture: texture, clarity: clarity)[300..<400])
            #expect(abs(measured - sheet) < 5e-4, "\(key): \(measured) (sheet \(sheet))")
            #expect(abs(measured - S14Oracle.double(sine[key])) < 1e-9, "\(key) vs the oracle")
        }
        // The overshoot table (operator sheet 5.1, measured row): fractions of the step.
        var overshoots: [[String: Double]] = []
        for row in try #require(oracle["overshoots"] as? [[String: Any]]) {
            let height = S14Oracle.double(row["step"])
            let clarity = (row["clarity"] as? Int) ?? 0, texture = (row["texture"] as? Int) ?? 0
            let levels = (0..<width).map { $0 < 512 ? -height / 2 : height / 2 }
            let out = try Self.signal(levels, texture: texture, clarity: clarity)
            let overshoot = max((out.max() ?? 0) - height / 2, -height / 2 - (out.min() ?? 0))
            #expect(abs(overshoot - S14Oracle.double(row["overshoot"])) < 1e-9, "step \(height) c\(clarity) t\(texture)")
            overshoots.append(["step": height, "clarity": Double(clarity), "texture": Double(texture), "fraction": overshoot / height])
        }
        let sheetOvershoot: [String: Double] = ["0.5/c": 0.020, "1.0/c": 0.0054, "2.0/c": 0.0011, "0.5/t": 0.093, "1.0/t": 0.029, "2.0/t": 0]
        for row in overshoots where (row["clarity"] == 0) != (row["texture"] == 0) {
            let key = String(format: "%.1f/%@", row["step"] ?? 0, row["texture"] == 0 ? "c" : "t")
            if let sheet = sheetOvershoot[key] { #expect(abs((row["fraction"] ?? .nan) - sheet) < 1.5e-3, "\(key)") }
        }
        writeS14Evidence("FIX-sheet.json", ["clarityStep511": clarityStep[511], "clarityStep512": clarityStep[512], "flatDeviation": flatDeviation,
                                            "overshoots": overshoots])
    }

    @Test("FIX: noise σ 0.02 (4096 samples, the sheet's radii): Clarity +100 → 0.0216, Texture +100 → 0.0250, Texture −100 → 0.0090; equal to the oracle's")
    func noiseFixtures() throws {
        let oracle = try S14Oracle.call(["fixtures"])
        let expected = try #require(oracle["noise"] as? [String: Any])
        // The oracle's noise sequence (Python's random.Random(3).gauss) cannot be regenerated here;
        // the Swift side checks the same statistic on its own Gaussian noise against the sheet's bounds.
        var state: UInt64 = 0x5114_0003
        func uniform() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return (Double(state >> 11) + 0.5) / Double(UInt64(1) << 53)
        }
        let noise = (0..<4096).map { _ in 0.02 * sqrt(-2 * log(uniform())) * cos(2 * Double.pi * uniform()) }
        func sd(_ values: [Double]) -> Double {
            let mean = values.reduce(0, +) / Double(values.count)
            return sqrt(values.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(values.count))
        }
        let input = sd(noise)
        for (texture, clarity, key, sheet) in [(0, 100, "clarityPlus", 0.0216), (100, 0, "texturePlus", 0.0250), (-100, 0, "textureMinus", 0.0090)] {
            let ratio = sd(try Self.signal(noise, texture: texture, clarity: clarity)) / input
            let oracleRatio = S14Oracle.double(expected[key]) / S14Oracle.double(expected["input"])
            #expect(abs(ratio - sheet / 0.0201) < 0.12, "\(key): ratio \(ratio) (sheet \(sheet / 0.0201))")
            #expect(abs(ratio - oracleRatio) < 0.06, "\(key): ratio \(ratio) vs the oracle's \(oracleRatio)")
        }
    }

    @Test("FIX: 2D images through the operator equal the oracle's to 1e-9 (texture, clarity, exposure, a region of a larger frame)")
    func oracleCases() throws {
        let width = 37, height = 29
        let rgb = Self.structured(width: width, height: height, seed: 0x5140_0001)
        let log0 = Self.logPlane(rgb, width: width, height: height)
        // The analysis: an L0 plane of another size (the fit analysis is coarser than a 100 % region).
        let analysisWidth = 19, analysisHeight = 13
        let analysisPlane = (0..<(analysisWidth * analysisHeight)).map { index -> Float in
            let x = index % analysisWidth, y = index / analysisWidth
            return log0[min(height - 1, y * height / analysisHeight) * width + min(width - 1, x * width / analysisWidth)]
        }
        let cases: [(texture: Int, clarity: Int, ev: Double, frame: DetailBandOperator.Placement, longEdge: Int)] = [
            (50, 0, 0, .init(frameWidth: width, frameHeight: height), 6960),
            (-100, 0, 0, .init(frameWidth: width, frameHeight: height), 2560),
            (0, -20, 0, .init(frameWidth: width, frameHeight: height), 2560),
            (100, 100, 0.37, .init(frameWidth: width, frameHeight: height), 6960),
            (11, -12, -1.5, .init(frameWidth: 400, frameHeight: 300, originX: 120, originY: 77), 400),
            (-37, 64, 2.0, .init(frameWidth: 90, frameHeight: 61, originX: 40, originY: 20), 9000),
        ]
        var worst = 0.0
        for item in cases {
            let values = try Self.band(texture: item.texture, clarity: item.clarity)
            let coefficients = item.clarity == 0 ? nil
                : ClarityCoefficients.make(logLuminance: analysisPlane, width: analysisWidth, height: analysisHeight)
            let operation = DetailBandOperator(values, renderLongEdge: item.longEdge, exposure: .clamping(hundredths: Int((item.ev * 100).rounded())))
            let cpu = operation.apply(rgb: rgb, width: width, height: height, clarity: coefficients, placement: item.frame)
            var spec: [String: Any] = [
                "width": width, "height": height, "rgb": rgb, "texture": item.texture, "clarity": item.clarity, "exposureEV": item.ev,
                "frame": ["width": item.frame.frameWidth, "height": item.frame.frameHeight, "originX": item.frame.originX,
                          "originY": item.frame.originY],
                "renderLongEdge": item.longEdge,
            ]
            if item.clarity != 0 {
                spec["analysis"] = ["width": analysisWidth, "height": analysisHeight, "logLuminance": analysisPlane.map { Double($0) }]
            }
            let oracle = try S14Oracle.call(["case"], spec: spec)
            #expect(Int(S14Oracle.double(oracle["midRadius"])) == operation.midRadius)
            let expected = S14Oracle.doubles(oracle["rgb"]), expectedLog = S14Oracle.doubles(oracle["Lout"])
            #expect(expected.count == cpu.rgb.count && expectedLog.count == cpu.outputLogLuminance.count)
            for index in 0..<min(expected.count, cpu.rgb.count) {
                let difference = abs(expected[index] - cpu.rgb[index]) / max(abs(expected[index]), 1e-6)
                worst = max(worst, difference)
            }
            for index in 0..<min(expectedLog.count, cpu.outputLogLuminance.count) {
                worst = max(worst, abs(expectedLog[index] - cpu.outputLogLuminance[index]))
            }
            if let coefficients, let analysis = oracle["analysis"] as? [String: Any] {
                // Float32 for Float32: the oracle prints float32 values, and JSONSerialization reads some of
                // their decimal texts a few Double ulps off (measured: -0.059549517929553986 arrives as
                // …965), so the comparison is made in the coefficients' own type, bit for bit.
                #expect(S14Oracle.doubles(analysis["a"]).map { Float($0) } == coefficients.a, "the clarity coefficients are the oracle's, Float32 for Float32")
                #expect(S14Oracle.doubles(analysis["b"]).map { Float($0) } == coefficients.b)
            }
        }
        #expect(worst <= 1e-9, "worst difference against the oracle \(worst)")
        writeS14Evidence("FIX-oracle-cases.json", ["cases": cases.count, "worst": worst])
    }

    @Test("Constants behind one type: the sheet's values, not frozen; radii 6 at 1024, r_m 8 at 6960, 3 at 2560, 2 at 1024; halo 2·r_m + 1")
    func constantsAndRadii() throws {
        let constants = DetailBandConstants.current
        #expect(constants == .sheet && !DetailBandConstants.isFrozen && constants.version == 1)
        #expect(constants.clarityEpsilon == 0.01 && constants.textureEpsilon == 0.02 && constants.noiseGate == 0.02)
        #expect(constants.clarityGain == 0.6 && constants.textureGain == 0.8 && constants.midtoneWidth == 3)
        #expect(constants.clarityRadius(analysisLongEdge: 1024) == 6 && constants.clarityRadius(analysisLongEdge: 100) == 1)
        #expect(constants.midRadius(renderLongEdge: 6960) == 8 && constants.midRadius(renderLongEdge: 2560) == 3)
        #expect(constants.midRadius(renderLongEdge: 1024) == 2 && constants.midRadius(renderLongEdge: 4592) == 6)
        let operation = DetailBandOperator(try Self.band(texture: 100, clarity: -100), renderLongEdge: 6960)
        #expect(operation.halo == 17 && operation.textureGain == 0.8 && operation.clarityGain == -0.6 && operation.gatesTexture)
        #expect(!DetailBandOperator(try Self.band(texture: -1), renderLongEdge: 6960).gatesTexture, "C-25: the gate is for positive Texture only")
        #expect(LocalFilters.guidedFilterHalo(radius: 8) == 17)
    }

    // MARK: T-TILE (CPU)

    @Test("T-TILE (CPU): 512-row bands that read only their rows plus 2·r_m + 1 halo rows equal the whole frame bit for bit")
    func cpuBands() throws {
        let width = 41, height = 1100
        let rgb = Self.structured(width: width, height: height, seed: 0x7117)
        let coefficients = ClarityCoefficients.make(logLuminance: Self.logPlane(rgb, width: width, height: height), width: width, height: height)
        var differing = 0
        for values in [try Self.band(texture: 100, clarity: 0), try Self.band(texture: -60, clarity: 45), try Self.band(texture: 0, clarity: -100)] {
            let operation = DetailBandOperator(values, renderLongEdge: 6960, exposure: .clamping(hundredths: 25))
            let whole = operation.apply(rgb: rgb, width: width, height: height, clarity: coefficients)
            var top = 0
            while top < height {
                let rows = top..<min(height, top + 512)
                let needed = LocalFilters.RowWindow.rowsNeeded(for: rows, halo: operation.halo, imageHeight: height)
                let window = Array(rgb[(needed.lowerBound * width * 3)..<(needed.upperBound * width * 3)])
                let band = operation.apply(rgb: window, width: width, imageHeight: height, firstRow: needed.lowerBound, rowCount: needed.count,
                                           rows: rows, clarity: coefficients, placement: .init(frameWidth: width, frameHeight: height))
                let reference = Array(whole.rgb[(rows.lowerBound * width * 3)..<(rows.upperBound * width * 3)])
                differing += zip(reference, band.rgb).filter { $0.bitPattern != $1.bitPattern }.count
                top = rows.upperBound
            }
        }
        #expect(differing == 0, "\(differing) values differ between the whole frame and its bands")
        writeS14Evidence("T-TILE-cpu.json", ["width": width, "height": height, "bandRows": 512, "halo": 17, "differingValues": differing])
    }

    // MARK: Analysis node v2

    @Test("T-AN2: a tone-only analysis node v2 is S09's v1 analysis byte for byte; adding Clarity leaves the tone content unchanged")
    func analysisNodeV2() throws {
        let width = 300, height = 200
        let rgb = Self.structured(width: width, height: height, seed: 0xA2A2)
        let rgba = (0..<(width * height)).flatMap { [rgb[$0 * 3], rgb[$0 * 3 + 1], rgb[$0 * 3 + 2], 1.0] }
        let v1 = ToneAnalysis.make(width: width, height: height, channels: 4) { rgba[$0] }
        let toneOnly = AnalysisNode.make(width: width, height: height, channels: 4, kinds: [.tone]) { rgba[$0] }
        let withClarity = AnalysisNode.make(width: width, height: height, channels: 4, kinds: [.tone, .clarity]) { rgba[$0] }
        #expect(AnalysisNode.version == 3, "S18a: analysis node v3 reads after the camera look; with no look its content is v2's")
        #expect(toneOnly.tone.contentBytes == v1.contentBytes, "T-AN2: tone-only v2 equals v1")
        #expect(withClarity.tone.contentBytes == v1.contentBytes, "a coefficient kind never changes the tone content")
        #expect(toneOnly.clarity == nil && toneOnly.kinds == [.tone] && withClarity.kinds == [.tone, .clarity])
        let clarity = try #require(withClarity.clarity)
        #expect(clarity == ClarityCoefficients.make(v1), "deterministic: the same input gives the same coefficients")
        #expect(clarity.width == v1.width && clarity.height == v1.height && clarity.radius == DetailBandConstants.current.clarityRadius(analysisLongEdge: 300))
        // ADR-130: Dehaze's fields are its own analysis (DehazeAnalysis, keyed by its slot input), not a kind of this node.
        #expect(!AnalysisCoefficientKind.allCases.map(\.rawValue).contains("dehaze"))
        writeS14Evidence("T-AN2.json", ["toneBytes": v1.contentBytes.count, "equal": toneOnly.tone.contentBytes == v1.contentBytes])
    }

    @Test("T-AN2 equivariance: with the pre-exposure coefficients B_c(E) − E is unchanged (≤ 1e-6); Texture alone scales the output by 2^E")
    func equivariance() throws {
        let width = 31, height = 23
        let rgb = Self.structured(width: width, height: height, seed: 0xE0E0)
        let coefficients = ClarityCoefficients.make(logLuminance: Self.logPlane(rgb, width: width, height: height), width: width, height: height)
        let values = try Self.band(texture: 40, clarity: -30)
        let base = DetailBandOperator(values, renderLongEdge: 2560).apply(rgb: rgb, width: width, height: height, clarity: coefficients)
        for hundredths in [130, -270] {
            let exposure = ExposureValue.clamping(hundredths: hundredths)
            let lifted = rgb.map { $0 * Double(exposure.linearScale) }
            let output = DetailBandOperator(values, renderLongEdge: 2560, exposure: exposure)
                .apply(rgb: lifted, width: width, height: height, clarity: coefficients)
            let shift = zip(output.clarityBase, base.clarityBase).map { abs($0 - exposure.ev - $1) }.max() ?? .infinity
            #expect(shift <= 1e-6, "B_c at \(exposure.ev) EV: \(shift)")
            let textureOnly = try Self.band(texture: 40)
            let a = DetailBandOperator(textureOnly, renderLongEdge: 2560).apply(rgb: rgb, width: width, height: height, clarity: nil)
            let b = DetailBandOperator(textureOnly, renderLongEdge: 2560, exposure: exposure).apply(rgb: lifted, width: width, height: height, clarity: nil)
            let relative = zip(b.rgb, a.rgb).map { abs($0 / Double(exposure.linearScale) - $1) / max(abs($1), 1e-12) }.max() ?? .infinity
            #expect(relative <= 1e-9, "Texture output equivariance at \(exposure.ev) EV: \(relative)")
        }
    }

    @Test("NEUT and the floor: grays stay gray; an unchanged L is an exact bypass; at or below F the pixel takes the gain of the floor (ADR-086)")
    func neutralityAndFloor() throws {
        let width = 24, height = 18
        let levels = (0..<(width * height)).map { -3 + 0.01 * Double(($0 * 37) % 400) }
        let rgb = Self.gray(levels)
        let coefficients = ClarityCoefficients.make(logLuminance: levels.map { Float($0) }, width: width, height: height)
        let output = DetailBandOperator(try Self.band(texture: 80, clarity: 60), renderLongEdge: 2560)
            .apply(rgb: rgb, width: width, height: height, clarity: coefficients)
        let spread = (0..<(width * height)).map { pixel in
            let channels = output.rgb[(pixel * 3)..<(pixel * 3 + 3)]
            return (channels.max() ?? 0) - (channels.min() ?? 0)
        }.max() ?? .infinity
        #expect(spread <= 1e-15, "gray spread \(spread)")
        #expect(DetailBandOperator.changed(0.3, 0.2, 0.1, delta: 0) == (0.3, 0.2, 0.1), "ΔL = 0 is exact")
        // ADR-086 rule G: at or below F the pixel takes the gain of the floor, 2^ΔL = 2 here (before: every
        // channel + F·(2^ΔL − 1) = + F). Black stays exactly 0 and a neutral stays neutral.
        let floored = DetailBandOperator.changed(-1e-7, 0, 1e-7, delta: 1)
        #expect(abs(floored.r - (-2e-7)) < 1e-21 && floored.g == 0 && abs(floored.b - 2e-7) < 1e-21)
        #expect(DetailBandOperator.changed(0, 0, 0, delta: 3) == (0, 0, 0))
        let gray = DetailBandOperator.changed(3e-7, 3e-7, 3e-7, delta: 0.5)
        #expect(gray.r == gray.g && gray.g == gray.b && abs(gray.r - 3e-7 * 2.0.squareRoot()) < 1e-21)
    }

    // MARK: GPU (the kernel library from Scripts/test-unit.sh)

    static func local(_ image: CIImage, clarity: ClarityCoefficients?, scale: Double = 1, frame: DetailBandOperator.Placement? = nil) -> LocalFilterContext {
        let frame = frame ?? .init(frameWidth: Int(image.extent.width), frameHeight: Int(image.extent.height))
        return LocalFilterContext(frame: LocalFilterFrame(scale: scale, extent: image.extent, frameWidth: frame.frameWidth, frameHeight: frame.frameHeight,
                                                          originX: frame.originX, originY: frame.originY), clarity: clarity)
    }

    @Test("T-PREC: the detail-band kernel against the CPU reference: |ΔL′| ≤ 1e-3 EV (float32 export path) and ≤ 2e-3 EV (half-float graph path)")
    func kernelAgainstCPU() throws {
        let kernels = try S13DetailOperatorTests.kernels()
        let width = 80, height = 60
        let rgb = Self.structured(width: width, height: height, seed: 0x9E9E)
        let image = Pixels.image(S13Image.rgba(rgb), width: width, colorSpace: WorkingSpaces.linearRec2020)
        let coefficients = ClarityCoefficients.make(logLuminance: Self.logPlane(rgb, width: width, height: height), width: width, height: height)
        let context = S04ExposureAndKernelTests.renderContext
        var report: [String: Double] = [:]
        // (texture, clarity, the frame the image sits in). r_m follows the frame's long edge (2 at 80 px,
        // 3 at 2560, 8 at 6960, 12 at 9600); Clarity's coefficients are placed in the frame.
        let cases: [(Int, Int, DetailBandOperator.Placement)] = [
            (50, 0, .init(frameWidth: 6960, frameHeight: height)), (-100, 0, .init(frameWidth: 2560, frameHeight: height)),
            (0, 100, .init(frameWidth: width, frameHeight: height)), (40, -60, .init(frameWidth: width, frameHeight: height)),
            (-100, 100, .init(frameWidth: width, frameHeight: height)), (0, -20, .init(frameWidth: 2560, frameHeight: 1707)),
            (11, -12, .init(frameWidth: 2560, frameHeight: 1707, originX: 1200, originY: 800)),
            (-60, 80, .init(frameWidth: 9600, frameHeight: 6400, originX: 4101, originY: 3057)),
        ]
        for (texture, clarity, frame) in cases {
            let values = try Self.band(texture: texture, clarity: clarity)
            let operation = DetailBandOperator(values, renderLongEdge: max(frame.frameWidth, frame.frameHeight))
            let cpu = operation.apply(rgb: rgb, width: width, height: height, clarity: clarity == 0 ? nil : coefficients, placement: frame)
            let output = try DevelopGraph.applyDetailBand(values, exposure: .zero, to: image,
                                                          local: Self.local(image, clarity: clarity == 0 ? nil : coefficients, frame: frame),
                                                          kernels: kernels)
            for (name, graphContext, bound) in [("float", context.exportGraphContext, 1e-3), ("half", context.graphContext, 2e-3)] {
                let gpu = Pixels.renderFloat(output, context: graphContext, width: width, height: height, colorSpace: WorkingSpaces.linearRec2020)
                var worst = 0.0
                for pixel in 0..<(width * height) {
                    let l = DetailBandOperator.logLuminance(Double(gpu[pixel * 4]), Double(gpu[pixel * 4 + 1]), Double(gpu[pixel * 4 + 2]))
                    worst = max(worst, abs(l - cpu.outputLogLuminance[pixel]))
                    #expect(gpu[pixel * 4 + 3] == 1, "alpha unchanged")
                }
                #expect(worst <= bound, "t\(texture) c\(clarity) r_m \(operation.midRadius) \(name): \(worst) EV")
                report["\(name)-t\(texture)-c\(clarity)-r\(operation.midRadius)"] = worst
            }
        }
        writeS14Evidence("T-PREC-detailband.json", report)
    }

    @Test("T-TILE (GPU): Clarity and Texture rendered whole equal 512-row bands bit for bit (float32 export path)")
    func gpuBands() throws {
        let kernels = try S13DetailOperatorTests.kernels()
        let width = 96, height = 1300
        let rgb = Self.structured(width: width, height: height, seed: 0x7114)
        let image = Pixels.image(S13Image.rgba(rgb), width: width, colorSpace: WorkingSpaces.linearRec2020)
        let coefficients = ClarityCoefficients.make(logLuminance: Self.logPlane(rgb, width: width, height: height), width: width, height: height)
        let output = try DevelopGraph.applyDetailBand(try Self.band(texture: 100, clarity: -70), exposure: .clamping(hundredths: 40), to: image,
                                                      local: Self.local(image, clarity: coefficients), kernels: kernels)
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
        writeS14Evidence("T-TILE-gpu.json", ["width": width, "height": height, "bandRows": 512, "differingValues": differing])
    }

    // MARK: The graph

    @Test("The graph: a detailBand node in its slot between exposure and basicTone (ending their fusion); identity is a bypass; refusals are typed")
    func graphNode() throws {
        let values = DevelopValues(exposure: .clamping(hundredths: 37), basicTone: try BasicToneValues(contrast: 12),
                                   detailBand: try Self.band(texture: 11, clarity: -12))
        #expect(DevelopGraph.nodes(values) == [.exposure(hundredths: 37), .detailBand(values.detailBand), .basicTone(values.basicTone)])
        #expect(DevelopGraph.compile(values)[GraphSlot.detailBand.rawValue].node == .detailBand(values.detailBand))
        #expect(DevelopGraph.compile(values)[GraphSlot.dehaze.rawValue].node == nil, "Dehaze at 0 compiles to no node")
        #expect(DevelopGraph.nodes(DevelopValues(detailBand: .identity)).isEmpty)
        let image = Pixels.image([0.1, 0.2, 0.3, 1, 0.4, 0.4, 0.4, 1], width: 2, colorSpace: WorkingSpaces.linearRec2020)
        #expect(try DevelopGraph.apply(DevelopValues(detailBand: .identity), to: image) === image, "T-ID: no node, the input object")
        let texture = DevelopValues(detailBand: try Self.band(texture: 50))
        let clarity = DevelopValues(detailBand: try Self.band(clarity: 50))
        #expect(caughtPhotoError { try DevelopGraph.preflight(texture, kernels: nil) }?.code == .resourceUnavailable)
        #expect(caughtPhotoError { try DevelopGraph.preflight(DevelopValues(detailBand: .identity), kernels: nil) } == nil)
        #expect(caughtPhotoError { _ = try DevelopGraph.apply(texture, to: image, kernels: nil, local: Self.local(image, clarity: nil)) }?.code
            == .resourceUnavailable)
        if photoImagingMetallib != nil {
            let kernels = try S13DetailOperatorTests.kernels()
            #expect(caughtPhotoError { _ = try DevelopGraph.apply(texture, to: image, kernels: kernels) }?.code == .invalidInput,
                    "no frame: never rendered at a guessed scale")
            #expect(caughtPhotoError { _ = try DevelopGraph.apply(texture, to: image, kernels: kernels, local: Self.local(image, clarity: nil)) } == nil,
                    "Texture alone needs no analysis")
            #expect(caughtPhotoError { _ = try DevelopGraph.apply(clarity, to: image, kernels: kernels, local: Self.local(image, clarity: nil)) }?.code
                == .invalidInput, "Clarity without the analysis coefficients: never rendered without its base")
            // `before: .basicTone` includes the detail band; `before: .detailBand` is the exposure output.
            let stage = try DevelopGraph.apply(values, to: image, kernels: kernels, local: Self.local(image, clarity: nil), before: .detailBand)
            let pixels = Pixels.renderFloat(stage, context: S04ExposureAndKernelTests.renderContext.exportGraphContext, width: 2, colorSpace: nil)
            #expect(abs(Double(pixels[0]) - 0.1 * Double(ExposureValue.clamping(hundredths: 37).linearScale)) < 1e-6)
        }
    }

    // MARK: The engine (synthetic test pattern; kernel library required)

    @Test("Engine: Clarity's analysis runs once per decode and surface; exposure, Texture and Clarity changes reuse it; Texture alone needs none")
    func engineAnalysis() async throws {
        _ = try S13DetailOperatorTests.kernels()
        let engine = try S13DetailOperatorTests.engine()
        defer { engine.shutdown() }
        let source = S08WhiteBalanceTests.source(41)
        _ = try engine.materializeTestPattern(for: source, width: 640, height: 426)
        var values = DevelopValues(detailBand: try Self.band(texture: 50))
        let first = try await engine.render(S13DetailOperatorTests.request(source, values: values))
        #expect(first.identity.isExact && engine.statistics().clarityAnalysesComputed == 0, "Texture alone: no analysis")
        values.detailBand = try Self.band(texture: 50, clarity: -20)
        _ = try await engine.render(S13DetailOperatorTests.request(source, values: values))
        #expect(engine.statistics().clarityAnalysesComputed == 1)
        for change in [{ (v: inout DevelopValues) in v.exposure = .clamping(hundredths: 80) },
                       { (v: inout DevelopValues) in v.detailBand = Self.versionOne(v.detailBand.with(.clarity, 60)) },
                       { (v: inout DevelopValues) in v.detailBand = Self.versionOne(v.detailBand.with(.texture, -30)) }] {
            change(&values)
            _ = try await engine.render(S13DetailOperatorTests.request(source, values: values))
        }
        #expect(engine.statistics().clarityAnalysesComputed == 1 && engine.statistics().clarityAnalysisCacheHits >= 3)
        // With sharpening Masking on top, the mask statistic sees the same stage input (Clarity included).
        values.sharpen = try SharpenValues(amount: 60, radiusTenths: 12, detail: 36, masking: 30)
        _ = try await engine.render(S13DetailOperatorTests.request(source, values: values))
        #expect(await engine.histogram(S13DetailOperatorTests.request(source, values: values)) != nil)
        // Memory pressure drops the analysis; it is recomputed on demand (reconstructible).
        engine.handleMemoryPressure(.critical)
        _ = try engine.materializeTestPattern(for: source, width: 640, height: 426)
        _ = try await engine.render(S13DetailOperatorTests.request(source, values: values))
        #expect(engine.statistics().clarityAnalysesComputed == 2)
        writeS14Evidence("engine-analysis.json", ["computed": engine.statistics().clarityAnalysesComputed,
                                                  "hits": engine.statistics().clarityAnalysisCacheHits,
                                                  "lastMilliseconds": engine.statistics().lastClarityAnalysisMilliseconds])
    }
}
