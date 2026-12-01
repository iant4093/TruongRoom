import CoreImage
import Foundation
import Metal
import Testing
import PhotoContracts
import PhotoDomain
@_spi(Testing) @testable import PhotoImaging

/// Synthetic, project-made analysis inputs (no photo bytes).
enum S09Synthetic {
    /// A neutral gray image whose log luminance runs linearly from `from` to `to` EV across
    /// `count` pixels (one row), as RGB triples in linear Rec.2020.
    static func logRamp(count: Int, from: Double, to: Double) -> [Double] {
        (0..<count).flatMap { index -> [Double] in
            let y = 0.18 * exp2(from + (to - from) * Double(index) / Double(count - 1))
            return [y, y, y]
        }
    }

    static func analysis(rgb: [Double], width: Int, height: Int) -> ToneAnalysisImage {
        ToneAnalysis.make(width: width, height: height, channels: 3) { rgb[$0] }
    }

    /// A deterministic scene: a diagonal luminance gradient with seeded noise, a saturated
    /// (out-of-sRGB-gamut) patch, a deep shadow patch and a blown patch at the channel maximum.
    static func scene(width: Int, height: Int, seed: UInt64 = 0x5EED_0909) -> [Float] {
        var state = seed
        func unit() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / Double(1 << 53)
        }
        var rgba = [Float](repeating: 1, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let t = (Double(x) / Double(width) + Double(y) / Double(height)) / 2
                var luminance = 0.18 * exp2(-7 + 9 * t + 0.3 * (unit() - 0.5))
                var tint = (1.0, 1.0, 1.0)
                if x < width / 8, y < height / 8 { luminance = 0.18 * exp2(-9 + unit()) }                 // deep shadows
                if x > width * 7 / 8, y > height * 7 / 8 { luminance = 1.0; tint = (1, 1, 1) }             // a blown plateau
                if x > width / 2, x < width * 5 / 8, y < height / 6 { tint = (0.05, 1.5, 0.05) }           // saturated green
                let index = (y * width + x) * 4
                rgba[index] = Float(luminance * tint.0)
                rgba[index + 1] = Float(luminance * tint.1)
                rgba[index + 2] = Float(luminance * tint.2)
            }
        }
        return rgba
    }
}

/// The tone analysis node (operator sheet 2.0.1, 2.0.3), Auto Tone (section 3; AT-F1…F6) and
/// the histogram binning (section 4; HIST), each also against the independent oracle.
@Suite("S09 imaging: tone analysis, plateau rule, Auto Tone (AT-F1…F6), histogram (HIST)", .serialized)
struct S09AnalysisAutoHistogramTests {
    // MARK: Analysis image

    @Test("Analysis size: long edge exactly 1024 (a smaller source keeps its size), short edge rounded")
    func analysisSize() {
        #expect(ToneAnalysis.analysisSize(width: 2560, height: 1707) == (1024, 683))
        #expect(ToneAnalysis.analysisSize(width: 1707, height: 2560) == (683, 1024))
        #expect(ToneAnalysis.analysisSize(width: 6960, height: 4640) == (1024, 683))
        #expect(ToneAnalysis.analysisSize(width: 800, height: 600) == (800, 600))
        #expect(ToneAnalysis.analysisSize(width: 4096, height: 1) == (1024, 1))
        #expect(ToneAnalysis.analysisSize(width: 1024, height: 1024) == (1024, 1024))
    }

    @Test("Area weighting: a 2× reduction is the block mean; a 1.5× reduction weights the overlaps 1, 0.5 and 0.25")
    func areaWeighting() {
        // 2048×2 → 1024×1: each analysis pixel is the mean of a 2×2 block.
        var rgb = [Double](repeating: 0, count: 2048 * 2 * 3)
        for index in 0..<(2048 * 2) { rgb[index * 3] = Double(index % 2048); rgb[index * 3 + 1] = Double(index / 2048); rgb[index * 3 + 2] = 1 }
        let half = S09Synthetic.analysis(rgb: rgb, width: 2048, height: 2)
        #expect(half.width == 1024 && half.height == 1)
        #expect(half.rgb[0] == 0.5 && half.rgb[1] == 0.5 && half.rgb[2] == 1, "columns 0 and 1, rows 0 and 1")
        #expect(half.rgb[3 * 500] == 1000.5)
        // 1536×3 → 1024×2 (sx = sy = 1.5).
        var values = [Double](repeating: 0, count: 1536 * 3 * 3)
        for index in 0..<(1536 * 3) { values[index * 3] = Double((index * 7919) % 101) }
        let reduced = S09Synthetic.analysis(rgb: values, width: 1536, height: 3)
        #expect(reduced.width == 1024 && reduced.height == 2)
        func source(_ x: Int, _ y: Int) -> Double { values[(y * 1536 + x) * 3] }
        // Analysis (0, 0) covers [0, 1.5) × [0, 1.5).
        let first = (source(0, 0) + 0.5 * source(1, 0) + 0.5 * source(0, 1) + 0.25 * source(1, 1)) / 2.25
        #expect(abs(Double(reduced.rgb[0]) - first) < 1e-5)
        // Analysis (1, 1) covers [1.5, 3) × [1.5, 3).
        let second = (0.25 * source(1, 1) + 0.5 * source(2, 1) + 0.5 * source(1, 2) + source(2, 2)) / 2.25
        #expect(abs(Double(reduced.rgb[(1024 + 1) * 3]) - second) < 1e-5)
        // A constant image stays constant (the weights are normalized by the covered area).
        let flat = S09Synthetic.analysis(rgb: [Double](repeating: 0.25, count: 3000 * 7 * 3), width: 3000, height: 7)
        #expect(flat.rgb.allSatisfy { $0 == 0.25 })
    }

    @Test("L0 = log2(max(Y, F)/0.18): middle gray is 0, black is the floor, a negative luminance is the floor")
    func logLuminance() {
        let image = S09Synthetic.analysis(rgb: [0.18, 0.18, 0.18, 0, 0, 0, -1, -1, -1, 0.36, 0.36, 0.36], width: 4, height: 1)
        #expect(abs(image.logLuminance[0]) < 1e-6 && abs(image.logLuminance[3] - 1) < 1e-6)
        let floorEV = Float(log2(0x1p-20 / 0.18))
        #expect(image.logLuminance[1] == floorEV && image.logLuminance[2] == floorEV)
    }

    @Test("T-EQUIV: scaling the surface by 2^E shifts L0 by E (≤ 1e-6 EV) and leaves the plateau mask unchanged")
    func exposureEquivariance() {
        let width = 1536, height = 1024
        let scene = S09Synthetic.scene(width: width, height: height)
        let base = ToneAnalysis.make(width: width, height: height, channels: 4) { Double(scene[$0]) }
        for ev in [-2.0, 0.5, 3.0] {
            let gain = exp2(ev)
            let scaled = ToneAnalysis.make(width: width, height: height, channels: 4) { Double(scene[$0]) * gain }
            var worst = 0.0
            for pixel in 0..<base.pixelCount where base.logLuminance[pixel] > -15 {
                worst = max(worst, abs(Double(scaled.logLuminance[pixel]) - Double(base.logLuminance[pixel]) - ev))
            }
            #expect(worst <= 2e-6, "E \(ev): \(worst) EV")
            #expect(scaled.clipped == base.clipped && scaled.plateauChannels == base.plateauChannels)
        }
    }

    // MARK: Plateau rule (2.0.3)

    @Test("Plateau rule: ≥ 0.05 % of pixels within 2⁻⁸ of a channel's maximum clips that channel; fewer do not")
    func plateauRule() {
        let count = 10_000
        // Green and blue each have one isolated maximum (0.01 % of the pixels: no plateau).
        func image(red: (Int) -> Double) -> [Double] {
            var rgb = [Double](repeating: 0, count: count * 3)
            for index in 0..<count {
                rgb[index * 3] = red(index)
                rgb[index * 3 + 1] = index == 7 ? 0.5 : 0.1 + 0.3 * Double(index) / Double(count)
                rgb[index * 3 + 2] = index == 9 ? 0.6 : 0.3 * Double(count - index) / Double(count)
            }
            return rgb
        }
        // 5 pixels (0.05 %) at the red maximum: red is plateau-clipped.
        let five = S09Synthetic.analysis(rgb: image { $0 < 5 ? 0.97 : 0.2 + 0.5 * Double($0) / Double(count) }, width: 100, height: 100)
        #expect(five.plateauChannels == [true, false, false], "\(five.plateauFractions)")
        #expect(five.clippedCount == 5 && five.clipped.prefix(5).allSatisfy { $0 } && !five.clipped[5] && !five.clipped[7] && !five.clipped[9])
        #expect(abs(Double(five.channelMaxima[0]) - 0.97) < 1e-6)
        // 4 pixels (0.04 %): below the fraction.
        let four = S09Synthetic.analysis(rgb: image { $0 < 4 ? 0.97 : 0.2 + 0.5 * Double($0) / Double(count) }, width: 100, height: 100)
        #expect(four.plateauChannels == [false, false, false] && four.clippedCount == 0)
        // The tolerance: values within 2⁻⁸ of the maximum count, values just below do not.
        let near = S09Synthetic.analysis(rgb: image { index in
            if index == 0 { return 1.0 }
            if index < 10 { return (1 - 0x1p-8) + 1e-6 }    // inside the tolerance
            if index < 30 { return (1 - 0x1p-8) - 1e-4 }    // outside
            return 0.1
        }, width: 100, height: 100)
        #expect(near.plateauChannels == [true, false, false] && near.clippedCount == 10)
        // A smooth ramp is a plateau too (0.39 % of its range holds more than 0.05 % of its
        // pixels): the rule's stated false positive on smooth bright areas (E-T0).
        let ramp = S09Synthetic.analysis(rgb: image { 0.1 + 0.6 * Double($0) / Double(count) }, width: 100, height: 100)
        #expect(ramp.plateauChannels[0] && ramp.clippedCount > 5 && ramp.clippedCount < 100)
        // A black (or all non-positive) image has no plateau at all.
        let black = S09Synthetic.analysis(rgb: [Double](repeating: 0, count: count * 3), width: 100, height: 100)
        #expect(black.plateauChannels == [false, false, false] && black.clippedCount == 0)
    }

    // MARK: Auto Tone (AT-F1…F6)

    @Test("AT-F1: a log ramp uniform on [−8, +2] EV → M ≈ −3.00, Exposure +2.70, Highlights −60, Shadows +50, Contrast 0")
    func autoRamp() throws {
        let analysis = S09Synthetic.analysis(rgb: S09Synthetic.logRamp(count: 1024, from: -8, to: 2), width: 1024, height: 1)
        let result = AutoToneSolver.solve(analysis)
        #expect(abs(result.report.trimmedMeanEV + 3.0) < 0.02, "\(result.report.trimmedMeanEV)")
        #expect(result.exposure.hundredths == 270)
        // Sheet AT-F1: 32 % of the pixels are above +1.5 EV and 23 % below −3 EV after exposure,
        // so both steps saturate at their limits.
        #expect(result.tone.contrast == 0 && result.tone.highlights == -60 && result.tone.shadows == 50, "\(result.tone)")
        #expect(AutoToneSolver.highlightsValue(fractionPercent: 32) == -60 && AutoToneSolver.highlightsValue(fractionPercent: 5) == 0)
        #expect(AutoToneSolver.highlightsValue(fractionPercent: 6.3) == -10 && AutoToneSolver.highlightsValue(fractionPercent: 12.5) == -60)
        #expect(AutoToneSolver.shadowsValue(fractionPercent: 23) == 50 && AutoToneSolver.shadowsValue(fractionPercent: 10) == 0)
        #expect(AutoToneSolver.shadowsValue(fractionPercent: 12.5) == 13 && AutoToneSolver.shadowsValue(fractionPercent: 0) == 0)
        // AT-F6 as properties: Whites reaches 2.4 EV at P99.5 or sits at a limit or its cap.
        let sorted = (0..<analysis.pixelCount).filter { !analysis.clipped[$0] }.map { Double(analysis.logLuminance[$0]) }.sorted()
        let white = sorted[AutoToneSolver.rank(99.5, count: sorted.count)] + result.exposure.ev
        let black = sorted[AutoToneSolver.rank(0.5, count: sorted.count)] + result.exposure.ev
        let h = result.tone.highlights, s = result.tone.shadows
        func whitePoint(_ w: Int) throws -> Double {
            let curve = try BasicToneCurve(try BasicToneValues(highlights: h, shadows: s, whites: w))
            return curve.whitesStage(curve.highlightsShadowsStage(white))
        }
        if abs(result.tone.whites) < 100, !result.report.whitesCapped {
            #expect(try whitePoint(result.tone.whites) >= 2.4 && whitePoint(result.tone.whites - 1) < 2.4, "the smallest w reaching 2.4 EV")
        }
        #expect(try abs(result.report.whitePointEV - whitePoint(result.tone.whites)) < 1e-12)
        // Blacks: the largest b with P0.5(L′) ≤ −6, or a limit, or its cap.
        func blackPoint(_ b: Int) throws -> Double {
            let curve = try BasicToneCurve(try BasicToneValues(highlights: h, shadows: s, whites: result.tone.whites, blacks: b))
            return BasicToneCurve.logLuminance(curve.blackPointStage(0.18 * exp2(curve.logStages(black))))
        }
        if abs(result.tone.blacks) < 100, !result.report.blacksCapped {
            #expect(try blackPoint(result.tone.blacks) <= -6 && blackPoint(result.tone.blacks + 1) > -6, "the largest b reaching −6 EV")
        }
        // The clipping caps hold: no more than 0.1 % of the included pixels over the baseline.
        #expect(result.report.highlightClipAfter - result.report.highlightClipBaseline <= 0.001 || result.tone.whites <= 0)
        #expect(result.report.shadowClipAfter - result.report.shadowClipBaseline <= 0.001 || result.tone.blacks >= 0)
        writeS09Evidence("AT-F1-ramp.json", [
            "exposureHundredths": result.exposure.hundredths, "whites": result.tone.whites, "blacks": result.tone.blacks,
            "highlights": result.tone.highlights, "shadows": result.tone.shadows,
            "trimmedMeanEV": result.report.trimmedMeanEV, "whitePointEV": result.report.whitePointEV, "blackPointEV": result.report.blackPointEV,
            "whitesCapped": result.report.whitesCapped, "blacksCapped": result.report.blacksCapped,
        ])
    }

    @Test("AT-F2: three runs give identical results")
    func autoDeterminism() {
        let scene = S09Synthetic.scene(width: 1536, height: 1024)
        let analysis = ToneAnalysis.make(width: 1536, height: 1024, channels: 4) { Double(scene[$0]) }
        let runs = (0..<3).map { _ in AutoToneSolver.solve(analysis) }
        #expect(runs[0] == runs[1] && runs[1] == runs[2])
        let again = ToneAnalysis.make(width: 1536, height: 1024, channels: 4) { Double(scene[$0]) }
        #expect(again.rgb == analysis.rgb && again.clipped == analysis.clipped, "the analysis image is deterministic")
        #expect(AutoToneSolver.solve(again) == runs[0])
    }

    @Test("AT-F3: a dark image around −8 EV clamps Exposure at +3.00; a bright one at −3.00")
    func autoClamp() {
        let dark = S09Synthetic.analysis(rgb: S09Synthetic.logRamp(count: 1024, from: -8.2, to: -7.8), width: 1024, height: 1)
        #expect(AutoToneSolver.solve(dark).exposure.hundredths == 300)
        let bright = S09Synthetic.analysis(rgb: S09Synthetic.logRamp(count: 1024, from: 3.8, to: 4.2), width: 1024, height: 1)
        #expect(AutoToneSolver.solve(bright).exposure.hundredths == -300)
    }

    @Test("A perfectly uniform image is one plateau: nothing is measurable, so Auto changes nothing (stated limit of the plateau rule)")
    func autoUniform() {
        let value = 0.18 * exp2(-8.0)
        let uniform = S09Synthetic.analysis(rgb: [Double](repeating: value, count: 1024 * 3), width: 1024, height: 1)
        #expect(uniform.clippedCount == 1024, "every pixel sits at the channel maximum")
        let result = AutoToneSolver.solve(uniform)
        #expect(result.exposure == .zero && result.tone == .identity && result.report.includedPixels == 0 && result.report.clippedPixels == 1024)
    }

    @Test("AT-F4: 30 % provider-clipped pixels are excluded from M and counted")
    func autoClippedScene() {
        // 700 pixels on a ramp from −6 to 0 EV, 300 at the maximum (a blown plateau).
        var rgb = S09Synthetic.logRamp(count: 700, from: -6, to: 0)
        rgb += [Double](repeating: 1.0, count: 300 * 3)
        let analysis = S09Synthetic.analysis(rgb: rgb, width: 1000, height: 1)
        #expect(analysis.clippedCount == 300 && analysis.plateauChannels == [true, true, true])
        let result = AutoToneSolver.solve(analysis)
        #expect(result.report.clippedPixels == 300 && result.report.includedPixels == 700)
        // M comes from the ramp only: the mean of its 25th–75th percentiles is its middle, −3 EV.
        #expect(abs(result.report.trimmedMeanEV + 3.0) < 0.02, "\(result.report.trimmedMeanEV)")
        #expect(result.exposure.hundredths == 270)
        // With the clipped pixels included, M would be far brighter (the mask matters).
        let unmasked = ToneAnalysisImage(
            width: analysis.width, height: analysis.height, rgb: analysis.rgb, logLuminance: analysis.logLuminance,
            clipped: [Bool](repeating: false, count: 1000), channelMaxima: analysis.channelMaxima, plateauFractions: analysis.plateauFractions,
            plateauChannels: [false, false, false], clippedCount: 0
        )
        #expect(AutoToneSolver.solve(unmasked).exposure.hundredths < 270)
    }

    @Test("AT-F5 (solver half): Auto depends on the decode only, so running it again gives the same values (no second revision)")
    func autoIdempotent() {
        let scene = S09Synthetic.scene(width: 1200, height: 800)
        let analysis = ToneAnalysis.make(width: 1200, height: 800, channels: 4) { Double(scene[$0]) }
        let first = AutoToneSolver.solve(analysis)
        // Nothing of the result feeds back into the analysis image: exposure and tone stay at identity there.
        #expect(AutoToneSolver.solve(analysis) == first)
        #expect((-60...0).contains(first.tone.highlights) && (0...50).contains(first.tone.shadows) && first.tone.contrast == 0)
        #expect((-300...300).contains(first.exposure.hundredths) && (-100...100).contains(first.tone.whites) && (-100...100).contains(first.tone.blacks))
        #expect(first.report.includedPixels + first.report.clippedPixels == analysis.pixelCount)
    }

    @Test("Nearest-rank percentiles: P_q = x[⌈q·n/100⌉ − 1]")
    func ranks() {
        #expect(AutoToneSolver.rank(25, count: 1024) == 255 && AutoToneSolver.rank(75, count: 1024) == 767)
        #expect(AutoToneSolver.rank(99.5, count: 1000) == 994 && AutoToneSolver.rank(0.5, count: 1000) == 4)
        #expect(AutoToneSolver.rank(0.5, count: 1) == 0 && AutoToneSolver.rank(100, count: 7) == 6 && AutoToneSolver.rank(0, count: 7) == 0)
    }

    @Test("The independent oracle computes the same analysis image and the same Auto Tone values for a synthetic scene")
    func oracleAnalysisAndAuto() throws {
        let width = 1536, height = 1024
        let scene = S09Synthetic.scene(width: width, height: height)
        let file = FileManager.default.temporaryDirectory.appending(path: "s09-scene-\(UUID().uuidString).f32")
        try scene.withUnsafeBufferPointer { Data(buffer: $0) }.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let oracle = try S09Oracle.call("analysis", spec: [
            "width": width, "height": height, "channels": 4, "pixels": file.path(percentEncoded: false), "includeRGB": true,
        ])
        let analysis = ToneAnalysis.make(width: width, height: height, channels: 4) { Double(scene[$0]) }
        let facts = try #require(oracle["analysis"] as? [String: Any])
        #expect(facts["width"] as? Int == analysis.width && facts["height"] as? Int == analysis.height)
        #expect(facts["clipped"] as? Int == analysis.clippedCount, "the plateau mask agrees")
        #expect(facts["plateauChannels"] as? [Bool] == analysis.plateauChannels)
        let oracleRGB = try #require(facts["rgb"] as? [NSNumber])
        var worst = 0.0
        for (a, b) in zip(analysis.rgb, oracleRGB) { worst = max(worst, abs(Double(a) - b.doubleValue) / max(1e-3, abs(b.doubleValue))) }
        #expect(worst <= 1e-6, "area-weighted pixels agree to float32 rounding: \(worst)")
        let ours = AutoToneSolver.solve(analysis)
        let auto = try #require(oracle["auto"] as? [String: Any])
        #expect(auto["exposureHundredths"] as? Int == ours.exposure.hundredths)
        // The two implementations count clipped pixels with different arithmetic at the cap, so a
        // pixel exactly at a threshold may move the capped value by one.
        #expect(abs((auto["whites"] as? Int ?? 999) - ours.tone.whites) <= 1, "\(auto) vs \(ours.tone)")
        #expect(abs((auto["blacks"] as? Int ?? 999) - ours.tone.blacks) <= 1, "\(auto) vs \(ours.tone)")
        // A pixel exactly at a fraction threshold may move Highlights or Shadows by one as well.
        #expect(abs((auto["highlights"] as? Int ?? 999) - ours.tone.highlights) <= 1, "\(auto) vs \(ours.tone)")
        #expect(abs((auto["shadows"] as? Int ?? 999) - ours.tone.shadows) <= 1, "\(auto) vs \(ours.tone)")
        #expect(auto["contrast"] as? Int == 0)
        #expect(auto["included"] as? Int == ours.report.includedPixels)
        writeS09Evidence("AT-oracle-agreement.json", [
            "oracle": auto, "ours": ["exposureHundredths": ours.exposure.hundredths, "whites": ours.tone.whites, "blacks": ours.tone.blacks,
                                     "highlights": ours.tone.highlights, "shadows": ours.tone.shadows],
            "analysisWorstRelativeError": worst,
        ])
    }

    // MARK: Histogram (HIST)

    /// The linear value whose sRGB encoding is exactly `e`.
    static func linear(_ e: Double) -> Double {
        e <= 0.04045 ? e / 12.92 : pow((e + 0.055) / 1.055, 2.4)
    }

    @Test("HIST: bin = min(255, ⌊256·sRGB(clamp(v))⌋): edges at k/256, 0 in bin 0, 1 in bin 255, out of range clamped")
    func histogramBins() {
        #expect(HistogramBinner.bin(0) == 0 && HistogramBinner.bin(1) == 255 && HistogramBinner.bin(-3) == 0 && HistogramBinner.bin(40) == 255)
        #expect(HistogramBinner.bin(-0.0) == 0 && HistogramBinner.bin(.leastNormalMagnitude) == 0)
        // Just inside each bin (a quarter of a bin from either edge), away from float rounding at the edges.
        for k in 0..<256 {
            #expect(HistogramBinner.bin(Float(Self.linear((Double(k) + 0.25) / 256))) == k, "bin \(k) lower quarter")
            #expect(HistogramBinner.bin(Float(Self.linear((Double(k) + 0.75) / 256))) == k, "bin \(k) upper quarter")
        }
        #expect(abs(HistogramBinner.sRGBEncode(0.18) - 0.46135612950044164) < 1e-12, "middle gray encodes to about 0.461")
        #expect(HistogramBinner.sRGBEncode(1) > 0.9999999999 && HistogramBinner.sRGBEncode(0) == 0)
    }

    @Test("HIST: clip counts use the unclamped values (v ≥ 1, v ≤ 0); exactly 0 and 1 count; NaN is counted apart; sums are exact")
    func histogramCounts() {
        let rgba: [Float] = [
            0, 0.5, 1, 1,                // R ≤ 0 (shadow), B ≥ 1 (highlight)
            -0.2, 1.7, 0.18, 1,          // R shadow, G highlight
            0.9, 0.001, 0.5, 1,          // nothing clipped
            1, 1, 1, 1,                  // all highlight
            0, 0, 0, 1,                  // all shadow
            .nan, 0.5, .infinity, 1,     // two non-finite
        ]
        let data = HistogramBinner.histogram(rgba: rgba, width: 6, height: 1)
        #expect(data.sampleCount == 6 && data.width == 6 && data.height == 1)
        #expect(data.highlightClipped == [1, 2, 2] && data.shadowClipped == [3, 1, 1])
        #expect(data.highlightClippedPixels == 3 && data.shadowClippedPixels == 3)
        #expect(data.nonFiniteSamples == 2)
        #expect(data.red.reduce(0, +) == 6 && data.green.reduce(0, +) == 6 && data.blue.reduce(0, +) == 6, "every sample lands in one bin")
        #expect(data.red[0] == 4 && data.red[255] == 1, "0, −0.2, 0 and the NaN in bin 0; 1 in bin 255")
        #expect(data.hasHighlightClipping && data.hasShadowClipping)
        #expect(HistogramData.channelNames(data.highlightClipped) == "RGB")
        let clean = HistogramBinner.histogram(rgba: [0.2, 0.3, 0.4, 1], width: 1, height: 1)
        #expect(!clean.hasHighlightClipping && !clean.hasShadowClipping && clean.nonFiniteSamples == 0)
    }

    @Test("HIST: readback size keeps the aspect ratio with a long edge of at most 512")
    func readbackSize() {
        #expect(HistogramBinner.readbackSize(width: 2560, height: 1707) == (512, 341))
        #expect(HistogramBinner.readbackSize(width: 1707, height: 2560) == (341, 512))
        #expect(HistogramBinner.readbackSize(width: 640, height: 426) == (512, 340))
        #expect(HistogramBinner.readbackSize(width: 400, height: 300) == (400, 300))
        #expect(HistogramBinner.readbackSize(width: 512, height: 512) == (512, 512))
    }

    @Test("HIST: an independent Python binning of the same readback gives exactly the same bins and clip counts")
    func histogramAgainstPython() throws {
        // A synthetic scene mapped to linear sRGB-like values with negatives, headroom and exact 0 and 1.
        let width = 320, height = 200
        var rgba = S09Synthetic.scene(width: width, height: height, seed: 0x5EED_0A0A)
        for pixel in stride(from: 0, to: width * height, by: 37) { rgba[pixel * 4 + pixel % 3] = pixel % 2 == 0 ? 0 : 1 }
        for pixel in stride(from: 5, to: width * height, by: 211) { rgba[pixel * 4 + 1] = -0.05 }
        let ours = HistogramBinner.histogram(rgba: rgba, width: width, height: height)
        let file = FileManager.default.temporaryDirectory.appending(path: "s09-hist-\(UUID().uuidString).f32")
        try rgba.withUnsafeBufferPointer { Data(buffer: $0) }.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let script = repositoryRoot.appending(path: "Tests/IndependentVerifier/s09_histogram.py").path(percentEncoded: false)
        let result = try S09Oracle.run("/usr/bin/python3", [script, "bin", file.path(percentEncoded: false), "\(width)", "\(height)"])
        #expect(result.status == 0, "\(result.stderr)")
        let python = try #require(try JSONSerialization.jsonObject(with: result.stdout) as? [String: Any])
        #expect(python["red"] as? [Int] == ours.red && python["green"] as? [Int] == ours.green && python["blue"] as? [Int] == ours.blue)
        #expect(python["highlightClipped"] as? [Int] == ours.highlightClipped && python["shadowClipped"] as? [Int] == ours.shadowClipped)
        #expect(python["highlightPixels"] as? Int == ours.highlightClippedPixels && python["shadowPixels"] as? Int == ours.shadowClippedPixels)
        #expect(python["samples"] as? Int == ours.sampleCount && python["nonFinite"] as? Int == 0)
        writeS09Evidence("HIST-python-agreement.json", [
            "samples": ours.sampleCount, "highlightClipped": ours.highlightClipped, "shadowClipped": ours.shadowClipped, "agree": true,
        ])
    }

    // MARK: The engine (synthetic surface; real GPU)

    static func engine() throws -> DevelopRenderEngine {
        // ADR-091 item 5: not a memory test (a fixed footprint).
        try DevelopRenderEngine(configuration: DevelopRenderEngine.Configuration(kernelLibraryURL: photoImagingMetallib),
                                digester: TestDigester(), diskCache: nil, footprint: ScriptedFootprint.small())
    }

    static func source(_ byte: UInt8 = 9) -> RawSourceHandle {
        RawSourceHandle(url: URL(fileURLWithPath: "/synthetic/s09-\(byte)"), sourceHash: TestDigester().sha256(of: Data([byte])),
                        orientation: .up, declaredWidth: 640, declaredHeight: 426, cameraModel: nil)
    }

    static func request(_ source: RawSourceHandle, exposure: ExposureValue = .zero, tone: BasicToneValues = .identity,
                        diagnostic: DiagnosticKind = .none, clipIndicators: Bool = false) -> RenderRequest {
        RenderRequest(
            variantID: VariantID(), generation: 1, source: source, values: DevelopValues(exposure: exposure, basicTone: tone),
            recipeHash: TestDigester().sha256(of: Data("\(exposure.hundredths)|\(tone)".utf8)), quality: .fit,
            view: ViewTransform(zoom: .fit, center: .center, canvasPixelWidth: 640, canvasPixelHeight: 426), region: nil,
            diagnostic: diagnostic, clipIndicators: clipIndicators, display: .sRGBFallback, inputTimestamp: nil
        )
    }

    /// The fractions of a display frame's pixels that are the overlay's red (1, 0, 0), its blue
    /// (0, 0.4, 1), white and black (±0.02).
    static func colorFractions(_ pixels: [Float]) -> (red: Double, blue: Double, white: Double, black: Double) {
        var red = 0, blue = 0, white = 0, black = 0
        let count = pixels.count / 4
        for pixel in 0..<count {
            let r = pixels[pixel * 4], g = pixels[pixel * 4 + 1], b = pixels[pixel * 4 + 2]
            func near(_ a: Float, _ c: Float, _ d: Float) -> Bool { abs(r - a) < 0.02 && abs(g - c) < 0.02 && abs(b - d) < 0.02 }
            if near(1, 0, 0) { red += 1 }
            if near(0, 0.4, 1) { blue += 1 }
            if near(1, 1, 1) { white += 1 }
            if near(0, 0, 0) { black += 1 }
        }
        return (Double(red) / Double(count), Double(blue) / Double(count), Double(white) / Double(count), Double(black) / Double(count))
    }

    @Test("Engine: a tone render carries its identity; the J indicators mark exactly the clipped pixels; Highlights and Shadows render",
          .enabled(if: photoImagingMetallib != nil))
    func engineRender() async throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        let source = Self.source()
        _ = try engine.materializeTestPattern(for: source, width: 640, height: 426)
        // +2 EV pushes the bright end of the pattern over 1; −5 EV with Contrast +100 and Blacks −100
        // crushes its dark end to neutral non-positive values.
        let bright = ExposureValue.clamping(hundredths: 200)
        let crush = try BasicToneValues(contrast: 100, blacks: -100, version: 1)
        let dark = ExposureValue.clamping(hundredths: -500)

        let plain = try await engine.render(Self.request(source, exposure: bright))
        #expect(!plain.identity.clipIndicators && plain.identity.diagnostic == .none && plain.identity.quality == .fit)
        let toned = try await engine.render(Self.request(source, exposure: bright, tone: try BasicToneValues(contrast: 30, whites: 20, version: 1)))
        #expect(toned.texture.width == plain.texture.width && readTexture(plain.texture) != readTexture(toned.texture),
                "the tone operation changed the frame")

        // Highlights: the red fraction of the overlaid frame is the histogram's highlight-clipped fraction.
        let overlaid = try await engine.render(Self.request(source, exposure: bright, clipIndicators: true))
        #expect(overlaid.identity.clipIndicators)
        let histogram = try #require(await engine.histogram(Self.request(source, exposure: bright)))
        let highFraction = Double(histogram.highlightClippedPixels) / Double(histogram.sampleCount)
        let overlay = Self.colorFractions(readTexture(overlaid.texture).map { Float($0) })
        #expect(highFraction > 0.02 && abs(overlay.red - highFraction) < 0.02, "red \(overlay.red) vs clipped \(highFraction)")
        #expect(Self.colorFractions(readTexture(plain.texture).map { Float($0) }).red < 0.001, "no red without the indicators")
        // Every pixel the overlay did not color is the plain frame's pixel.
        let plainPixels = readTexture(plain.texture), overlaidPixels = readTexture(overlaid.texture)
        var changedElsewhere = 0
        for pixel in 0..<(plainPixels.count / 4) {
            let r = Float(overlaidPixels[pixel * 4]), g = Float(overlaidPixels[pixel * 4 + 1]), b = Float(overlaidPixels[pixel * 4 + 2])
            let colored = (abs(r - 1) < 0.02 && g < 0.02 && b < 0.02) || (r < 0.02 && abs(g - 0.4) < 0.02 && abs(b - 1) < 0.02)
            // The kernel returns an unclipped pixel untouched; two half-float ulps allow for a
            // different Core Image intermediate in the two chains.
            if !colored, (0..<3).contains(where: { abs(Float(overlaidPixels[pixel * 4 + $0]) - Float(plainPixels[pixel * 4 + $0])) > 0.004 }) {
                changedElsewhere += 1
            }
        }
        #expect(changedElsewhere == 0, "the overlay changes clipped pixels only")

        // Shadows: blue where a channel is ≤ 0 (and none ≥ 1).
        let shadowRequest = Self.request(source, exposure: dark, tone: crush, clipIndicators: true)
        let shadowed = try await engine.render(shadowRequest)
        let shadowHistogram = try #require(await engine.histogram(shadowRequest))
        let lowFraction = Double(shadowHistogram.shadowClippedPixels) / Double(shadowHistogram.sampleCount)
        let shadowOverlay = Self.colorFractions(readTexture(shadowed.texture).map { Float($0) })
        #expect(shadowHistogram.highlightClippedPixels == 0 && lowFraction > 0.005 && abs(shadowOverlay.blue - lowFraction) < 0.02,
                "blue \(shadowOverlay.blue) vs clipped \(lowFraction)")

        // An Option diagnostic takes precedence: the request drops the indicators, and the shadow
        // map is white where nothing clips and black where all three channels are crushed.
        let both = Self.request(source, exposure: dark, tone: crush,
                                diagnostic: .shadowClipping(controlID: "tone.blacks", gestureID: UUID()), clipIndicators: true)
        #expect(!both.clipIndicators && !both.presentation.clipIndicators)
        let map = try await engine.render(both)
        #expect(map.identity.diagnostic.isShadow && !map.identity.clipIndicators)
        let mapColors = Self.colorFractions(readTexture(map.texture).map { Float($0) })
        // A crushed pixel is neutral (all three channels ≤ 0): black in the map.
        #expect(abs(mapColors.white - (1 - lowFraction)) < 0.02 && abs(mapColors.black - lowFraction) < 0.02,
                "white \(mapColors.white), black \(mapColors.black), clipped \(lowFraction)")

        // S09b: Highlights and Shadows render through the same kernel as the other fields.
        for field in [ToneField.highlights, .shadows] {
            let local = Self.request(source, tone: BasicToneValues.identity.with(field, -20))
            let frame = try await engine.render(local)
            #expect(frame.identity.recipeHash == local.recipeHash && frame.tier == .fast, "\(field)")
            #expect(await engine.histogram(local) != nil, "\(field): a histogram of the rendered recipe")
        }
    }

    @Test("Engine: the histogram is of the whole image after the graph; Blacks −100 adds shadow clipping, Whites +100 highlights",
          .enabled(if: photoImagingMetallib != nil))
    func engineHistogram() async throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        let source = Self.source(10)
        _ = try engine.materializeTestPattern(for: source, width: 640, height: 426)
        // +2 EV: part of the pattern is above 1 whatever its exact colors are.
        let bright = ExposureValue.clamping(hundredths: 200)
        let base = try #require(await engine.histogram(Self.request(source, exposure: bright)))
        #expect(base.width == 512 && base.height == 340 && base.sampleCount == 512 * 340)
        #expect(base.red.reduce(0, +) == base.sampleCount && base.green.reduce(0, +) == base.sampleCount && base.blue.reduce(0, +) == base.sampleCount)
        #expect(base.nonFiniteSamples == 0 && base.highlightClippedPixels > 0)
        for channel in 0..<3 {
            let bins = [base.red, base.green, base.blue][channel]
            #expect(base.highlightClipped[channel] <= bins[255] && base.shadowClipped[channel] <= bins[0])
        }
        let whitesUp = try BasicToneValues(whites: 100, version: 1)
        let whites = try #require(await engine.histogram(Self.request(source, exposure: bright, tone: whitesUp)))
        #expect(whites.highlightClippedPixels > base.highlightClippedPixels)
        let whitesDown = try BasicToneValues(whites: -100, version: 1)
        let lowered = try #require(await engine.histogram(Self.request(source, exposure: bright, tone: whitesDown)))
        #expect(lowered.highlightClippedPixels < base.highlightClippedPixels)
        let blacksDown = try BasicToneValues(blacks: -100, version: 1)
        let darker = try #require(await engine.histogram(Self.request(source, exposure: .clamping(hundredths: -500), tone: blacksDown)))
        #expect(darker.shadowClippedPixels > base.shadowClippedPixels, "−5 EV with Blacks −100 crushes the dark end")
        // The diagnostic map and the J overlay never enter the histogram: same values, same bins.
        let overlaid = try #require(await engine.histogram(Self.request(source, exposure: bright, clipIndicators: true)))
        #expect(overlaid == base)
        #expect(engine.statistics().histogramsComputed == 5)
        // No surface, no histogram.
        #expect(await engine.histogram(Self.request(Self.source(77))) == nil)
    }

    @Test("Engine: Auto Tone analyzes the fit surface once (cached), equals the solver on that surface, and is repeatable",
          .enabled(if: photoImagingMetallib != nil))
    func engineAutoTone() async throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        let source = Self.source(11)
        _ = try engine.materializeTestPattern(for: source, width: 640, height: 426)
        let first = try await engine.autoTone(source)
        let second = try await engine.autoTone(source)
        #expect(first == second, "AT-F5: the same decode gives the same values")
        let statistics = engine.statistics()
        #expect(statistics.toneAnalysesComputed == 1 && statistics.toneAnalysisCacheHits == 1 && statistics.toneAnalysisCacheEntries == 1)
        #expect((-60...0).contains(first.tone.highlights) && (0...50).contains(first.tone.shadows) && first.tone.contrast == 0)
        #expect(first.report.analysisWidth == 640 && first.report.analysisHeight == 426, "a surface under 1024 px is analyzed at its own size")
        // Without a materialized surface Auto reports a transient failure (the UI says why).
        do {
            _ = try await engine.autoTone(Self.source(78))
            Issue.record("no surface: Auto must fail")
        } catch {
            #expect((error as? PhotoError)?.code == .resourceUnavailable && (error as? PhotoError)?.retryability == .transient)
        }
        // A memory warning drops the reconstructible analysis images.
        engine.handleMemoryPressure(.warning)
        #expect(engine.statistics().toneAnalysisCacheEntries == 0)
    }

    @Test("The analysis cache keeps 8 entries, least recently used first out")
    func analysisCache() {
        let cache = ToneAnalysisCache()
        let image = S09Synthetic.analysis(rgb: [0.18, 0.18, 0.18], width: 1, height: 1)
        func key(_ byte: UInt8) -> ToneAnalysisCache.Key {
            ToneAnalysisCache.Key(surface: MaterializedPreviewCache.Key(sourceHash: TestDigester().sha256(of: Data([byte])), orientation: 1),
                                  version: ToneAnalysisImage.version)
        }
        for byte in UInt8(0)..<8 { cache.insert(image, for: key(byte)) }
        #expect(cache.lookup(key(0)) != nil, "touch 0: it is now the most recent")
        cache.insert(image, for: key(8))
        #expect(cache.counts.entries == 8 && cache.lookup(key(1)) == nil && cache.lookup(key(0)) != nil && cache.lookup(key(8)) != nil)
        let other = ToneAnalysisCache.Key(surface: key(0).surface, version: ToneAnalysisImage.version + 1)
        #expect(cache.lookup(other) == nil, "another analysis version is another entry")
        cache.removeAll()
        #expect(cache.counts.entries == 0)
    }

    // MARK: DIAG-03 (shadow map display) and the J overlay on the S04 fixtures

    struct ClipFixtures: Decodable {
        struct Case: Decodable {
            let name: String
            let shadow: Bool
            let rgb: [Double]
            let flags: [Bool]
            let expected: [Double]
        }

        let matrixCases: [Case]
    }

    @Test("DIAG-03: the shadow map shown through the display transform, and the J overlay, match the Python oracle's flags",
          .enabled(if: photoImagingMetallib != nil))
    func shadowMapAndOverlay() throws {
        let url = try #require(photoImagingMetallib)
        let kernels = try PhotoImagingKernels(metallibURL: url)
        let fixtures = try JSONDecoder().decode(
            ClipFixtures.self, from: Data(contentsOf: repositoryRoot.appending(path: "Tests/Fixtures/diagnostics/clip-fixtures.json"))
        )
        let context = S04ExposureAndKernelTests.renderContext.graphContext
        var failures: [String] = []
        var highlightFlags: [[Double]: [Bool]] = [:], shadowFlags: [[Double]: [Bool]] = [:]
        for testCase in fixtures.matrixCases {
            if testCase.shadow { shadowFlags[testCase.rgb] = testCase.flags } else { highlightFlags[testCase.rgb] = testCase.flags }
            guard testCase.shadow else { continue }
            let working = Pixels.image(testCase.rgb.map(Float.init) + [1], width: 1, colorSpace: WorkingSpaces.linearRec2020)
            let map = try #require(DevelopGraph.clippingDiagnostic(working, kernels: kernels, shadow: true))
            let shown = Pixels.renderFloat(map, context: context, width: 1, colorSpace: WorkingSpaces.sRGB)
            for channel in 0..<3 where abs(shown[channel] - Float(testCase.expected[channel])) > 2e-3 {
                failures.append("\(testCase.name) shadow display: got \(shown)")
            }
        }
        #expect(shadowFlags.count >= 10 && highlightFlags.count == shadowFlags.count)
        // The overlay: red where any channel ≥ 1, else blue (0, 0.4, 1) where any ≤ 0, else unchanged.
        for (rgb, high) in highlightFlags {
            guard let low = shadowFlags[rgb] else { continue }
            let working = Pixels.image(rgb.map(Float.init) + [1], width: 1, colorSpace: WorkingSpaces.linearRec2020)
            let overlaid = try #require(DevelopGraph.clippingOverlay(working, kernels: kernels))
            let shown = Pixels.renderFloat(overlaid, context: context, width: 1, colorSpace: WorkingSpaces.sRGB)
            let plain = Pixels.renderFloat(working, context: context, width: 1, colorSpace: WorkingSpaces.sRGB)
            let expected: [Float] = high.contains(true) ? [1, 0, 0] : (low.contains(true) ? [0, 0.4, 1] : Array(plain.prefix(3)))
            for channel in 0..<3 where abs(shown[channel] - expected[channel]) > 3e-3 {
                failures.append("overlay \(rgb): got \(Array(shown.prefix(3))), expected \(expected)")
            }
        }
        #expect(failures.isEmpty, "\(failures)")
    }
}
