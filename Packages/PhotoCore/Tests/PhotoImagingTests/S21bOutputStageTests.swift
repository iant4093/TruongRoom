import CoreGraphics
import Foundation
import ImageIO
import Metal
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging

let s21bEvidence: URL? = ProcessInfo.processInfo.environment["TR_S21B_EVIDENCE"].flatMap {
    $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true)
}

/// Writes a JSON evidence file when `TR_S21B_EVIDENCE` is set.
func writeS21bEvidence(_ name: String, _ object: Any) {
    guard let s21bEvidence, JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return }
    try? FileManager.default.createDirectory(at: s21bEvidence, withIntermediateDirectories: true)
    try? data.write(to: s21bEvidence.appending(path: name))
}

/// One golden vector of `Tests/Fixtures/resample` (written by make_resample_fixtures.py: Pillow's
/// float-mode Lanczos and the independent numpy reference; see its header for the layout).
struct OutputStageGolden {
    static let folder = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Tests/Fixtures/resample", directoryHint: .isDirectory)

    static let resizeNames = [
        "resize-down-64x48-to-23x17", "resize-quarter-64x48-to-16x12", "resize-up-37x29-to-64x50", "resize-row-100x1-to-37x1",
        "resize-hdr-step-48x48-to-18x18", "resize-vertical-only-48x32-to-48x16", "resize-near-identity-31x31-to-30x30",
        "resize-negative-40x30-to-13x10",
    ]
    static let sharpenNames = [
        "sharpen-screen-standard-32x24", "sharpen-matte-high-edge-32x24", "sharpen-glossy-low-17x5", "sharpen-matte-high-3x2",
        "sharpen-screen-high-extremes-16x16",
    ]

    let name: String
    let kind: Int
    let input: FloatImage
    let outputSize: OutputPixelSize
    let sigma: Double
    let amount: Double
    /// Resize: [Pillow (plain Lanczos), numpy reference with the V1 clamp]. Sharpen: [numpy reference].
    let expected: [FloatImage]

    init(_ name: String) throws {
        self.name = name
        let data = try Data(contentsOf: Self.folder.appending(path: name + ".bin"))
        func u32(_ offset: Int) -> Int { Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }.littleEndian) }
        func f64(_ offset: Int) -> Double {
            Double(bitPattern: data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self) }.littleEndian)
        }
        try #require(data.count >= 52 && data.prefix(4) == Data("TRRS".utf8) && u32(4) == 1, "\(name) is a version 1 golden file")
        kind = u32(8)
        let width = u32(12), height = u32(16), channels = u32(20)
        outputSize = OutputPixelSize(width: u32(24), height: u32(28))
        sigma = f64(32)
        amount = f64(40)
        let arrays = u32(48)
        var offset = 52
        func floats(_ count: Int) throws -> [Float] {
            try #require(offset + count * 4 <= data.count, "\(name) is truncated")
            let values = (0..<count).map { index in
                Float(bitPattern: data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset + index * 4, as: UInt32.self) }.littleEndian)
            }
            offset += count * 4
            return values
        }
        input = FloatImage(width: width, height: height, channels: channels, samples: try floats(width * height * channels))
        var outputs: [FloatImage] = []
        for _ in 1..<arrays {
            outputs.append(FloatImage(width: outputSize.width, height: outputSize.height, channels: channels,
                                      samples: try floats(outputSize.pixels * channels)))
        }
        expected = outputs
        try #require(offset == data.count, "\(name) has trailing bytes")
    }

    /// max |a − b| relative to the image peak (at least 1): the tolerance definition of T21-6/T21-7.
    static func peakRelativeDifference(_ a: FloatImage, _ b: FloatImage, peak: Float) -> Double {
        guard a.width == b.width, a.height == b.height, a.channels == b.channels else { return .infinity }
        var worst = 0.0
        for index in a.samples.indices {
            let difference = abs(Double(a.samples[index]) - Double(b.samples[index]))
            if difference.isNaN { return .infinity }
            worst = max(worst, difference)
        }
        return worst / Double(max(1, peak))
    }

    static func peak(_ image: FloatImage) -> Float { image.samples.reduce(0) { max($0, abs($1)) } }

    /// An RGBA image from a plane (distinct channels, alpha 1) for the kernels, which take RGBA.
    static func rgba(_ plane: FloatImage) -> FloatImage {
        precondition(plane.channels == 1)
        var samples = [Float](repeating: 1, count: plane.width * plane.height * 4)
        for index in 0..<(plane.width * plane.height) {
            let value = plane.samples[index]
            samples[index * 4] = value
            samples[index * 4 + 1] = 0.5 * value + 0.1
            samples[index * 4 + 2] = 1 - value
        }
        return FloatImage(width: plane.width, height: plane.height, channels: 4, samples: samples)
    }

    /// RGB → RGBA with alpha 1.
    static func withAlpha(_ image: FloatImage) -> FloatImage {
        precondition(image.channels == 3)
        var samples = [Float](repeating: 1, count: image.width * image.height * 4)
        for index in 0..<(image.width * image.height) {
            for channel in 0..<3 { samples[index * 4 + channel] = image.samples[index * 3 + channel] }
        }
        return FloatImage(width: image.width, height: image.height, channels: 4, samples: samples)
    }
}

/// S21b imaging tests on synthetic data (S21 brief 6.2): T21-6 the resample CPU reference against
/// Pillow's float-mode Lanczos (the stored golden vectors) and the Metal kernels against the CPU
/// reference; T21-7 the sharpening reference (identity at None, the halo bound, the chroma ratio)
/// and its kernels; banded runs against whole-frame runs, bit for bit; and the resolution written
/// by every encoder. Tolerance (stated; the brief says "1e-5"): max |Δ| ≤ 1e-5 × max(1, peak).
@Suite("S21b imaging: OP-RESIZE-1 and OP-OUTPUT-SHARPEN-1 references and kernels (T21-6, T21-7), resolution tags", .serialized)
struct S21bOutputStageTests {
    static let tolerance = 1e-5
    static let renderContext = try! MetalRenderContext(computeLibraryURL: photoImagingComputeMetallib)

    // MARK: T21-6, taps

    @Test("T21-6: the Lanczos-3 taps: support 3 / min(s, 1), weights sum to 1, taps stay inside the image, the main lobe is never empty, equal sizes are the identity")
    func taps() {
        for (input, output) in [(64, 23), (64, 16), (37, 64), (100, 37), (6960, 2048), (4640, 1365), (31, 30), (5, 1), (1, 5), (16_384, 3)] {
            let plan = LanczosAxisPlan(inputSize: input, outputSize: output)
            let scale = max(Double(input) / Double(output), 1)
            #expect(plan.tapCount == Int((3 * scale).rounded(.up)) * 2 + 1, "\(input)→\(output)")
            #expect(plan.bounds.count == output && plan.weights.count == output * plan.tapCount && !plan.isIdentity)
            for index in 0..<output {
                let bound = plan.bounds[index]
                let first = Int(bound.x), count = Int(bound.y), mainFirst = Int(bound.z), mainCount = Int(bound.w)
                #expect(first >= 0 && count >= 1 && first + count <= input && count <= plan.tapCount, "\(input)→\(output) sample \(index)")
                #expect(mainCount >= 1 && mainFirst >= 0 && mainFirst + mainCount <= count, "the main lobe is inside the taps")
                let row = plan.weights[(index * plan.tapCount)..<((index + 1) * plan.tapCount)]
                #expect(abs(row.reduce(0) { $0 + Double($1) } - 1) < 1e-6, "weights sum to 1")
                #expect(row.dropFirst(count).allSatisfy { $0 == 0 }, "unused columns are 0")
            }
        }
        #expect(LanczosAxisPlan(inputSize: 48, outputSize: 48).isIdentity)
        // Hand check, 4 → 2 (scale 2, support 6, 13 columns): sample 0 has centre 1 and takes all
        // four source samples; the kernel is symmetric, so samples 0 and 1 mirror each other.
        let small = LanczosAxisPlan(inputSize: 4, outputSize: 2)
        #expect(small.tapCount == 13 && small.bounds[0] == SIMD4<Int32>(0, 4, 0, 3) && small.bounds[1] == SIMD4<Int32>(0, 4, 1, 3))
        for tap in 0..<4 { #expect(abs(small.weights[tap] - small.weights[13 + 3 - tap]) < 1e-7) }
        #expect(LanczosAxisPlan.lanczos(0) == 1 && LanczosAxisPlan.lanczos(3) == 0 && LanczosAxisPlan.lanczos(-3) != 0
                && abs(LanczosAxisPlan.lanczos(1)) < 1e-15, "L(0) = 1; zero crossings at the integers; the support is [−3, 3)")
    }

    // MARK: T21-6, CPU reference against the golden vectors

    @Test("ADR-089 item 2: the independent linear-light Lanczos-3 reference of the resize sanity check equals Pillow 12.3.0's float-mode Lanczos on every golden vector (≤ 1e-5 of the peak)",
          arguments: OutputStageGolden.resizeNames)
    func independentReferenceMatchesPillow(name: String) throws {
        let golden = try OutputStageGolden(name)
        let plane = golden.input, out = golden.outputSize
        let wx = LinearLightLanczosReference.weights(inSize: plane.width, outSize: out.width)
        let wy = LinearLightLanczosReference.weights(inSize: plane.height, outSize: out.height)
        var horizontal = [Double](repeating: 0, count: plane.height * out.width)
        for y in 0..<plane.height {
            for i in 0..<out.width {
                var sum = 0.0
                for j in 0..<plane.width { sum += Double(wx[i * plane.width + j]) * Double(plane.samples[y * plane.width + j]) }
                horizontal[y * out.width + i] = Double(Float(sum))
            }
        }
        var worst = 0.0
        for row in 0..<out.height {
            for i in 0..<out.width {
                var sum = 0.0
                for y in 0..<plane.height { sum += Double(wy[row * plane.height + y]) * horizontal[y * out.width + i] }
                worst = max(worst, abs(Double(Float(sum)) - Double(golden.expected[0].samples[row * out.width + i])))
            }
        }
        let peak = Double(max(1, OutputStageGolden.peak(plane)))
        #expect(worst / peak <= Self.tolerance, "\(name): \(worst / peak)")
    }

    @Test("T21-6 (B2): the CPU reference without the clamp equals Pillow 12.3.0's float-mode Lanczos, and with the V1 clamp equals the independent numpy reference, on every golden vector",
          arguments: OutputStageGolden.resizeNames)
    func resampleMatchesGoldenVectors(name: String) throws {
        let golden = try OutputStageGolden(name)
        #expect(golden.kind == 1 && golden.expected.count == 2)
        let peak = OutputStageGolden.peak(golden.input)
        let plain = ResampleReference.resize(golden.input, to: golden.outputSize, antiRinging: false)
        let pillowDifference = OutputStageGolden.peakRelativeDifference(plain, golden.expected[0], peak: peak)
        #expect(pillowDifference <= Self.tolerance, "\(name): Pillow agreement \(pillowDifference)")
        let clamped = ResampleReference.resize(golden.input, to: golden.outputSize)
        let numpyDifference = OutputStageGolden.peakRelativeDifference(clamped, golden.expected[1], peak: peak)
        #expect(numpyDifference <= Self.tolerance, "\(name): numpy V1 agreement \(numpyDifference)")
        writeS21bEvidence("T21-6-\(name).json", ["pillowPeakRelative": pillowDifference, "numpyV1PeakRelative": numpyDifference, "peak": Double(peak)])
    }

    @Test("OP-RESIZE-1 anti-ringing (V1, E-RS1): no output sample is below the minimum of the source (the 0.02 → 16 step keeps its dark side at 0.02); the bright side is not clamped; a constant stays constant")
    func antiRinging() throws {
        let golden = try OutputStageGolden("resize-hdr-step-48x48-to-18x18")
        let plain = ResampleReference.resize(golden.input, to: golden.outputSize, antiRinging: false)
        let clamped = ResampleReference.resize(golden.input, to: golden.outputSize)
        let sourceMinimum = try #require(golden.input.samples.min())
        #expect(try #require(plain.samples.min()) < 0, "plain Lanczos undershoots below zero next to a 16.0 highlight")
        #expect(try #require(clamped.samples.min()) >= sourceMinimum, "V1 never goes below the darkest source sample")
        #expect(try #require(clamped.samples.max()) > 16, "the bright side keeps Lanczos's overshoot (V1 clamps the lower bound only)")
        let constant = FloatImage(width: 40, height: 30, channels: 3, repeating: 0.5)
        let resized = ResampleReference.resize(constant, to: OutputPixelSize(width: 13, height: 11))
        #expect(resized.samples.allSatisfy { abs($0 - 0.5) <= 1e-6 })
        // Equal size is the exact identity (both passes are skipped).
        #expect(ResampleReference.resize(golden.input, to: OutputPixelSize(width: 48, height: 48)) == golden.input)
    }

    @Test("Banding (CPU reference): the horizontal pass of any band of rows equals those rows of the whole-frame pass, bit for bit")
    func referenceBandsAreExact() throws {
        let golden = try OutputStageGolden("resize-down-64x48-to-23x17")
        let plan = LanczosAxisPlan(inputSize: 64, outputSize: 23)
        let whole = ResampleReference.horizontal(golden.input, plan: plan)
        for band in [0..<7, 7..<20, 20..<48, 47..<48] {
            #expect(ResampleReference.horizontal(golden.input.rows(band), plan: plan) == whole.rows(band), "rows \(band)")
        }
    }

    // MARK: T21-7, sharpening reference

    @Test("T21-7: the sharpening CPU reference (float32) equals the independent numpy reference (float64) on every golden vector",
          arguments: OutputStageGolden.sharpenNames)
    func sharpenMatchesGoldenVectors(name: String) throws {
        let golden = try OutputStageGolden(name)
        #expect(golden.kind == 2 && golden.expected.count == 1)
        let parameters = OutputSharpenParameters(sigma: golden.sigma, amount: golden.amount)
        let ours = OutputSharpenReference.sharpen(golden.input, parameters: parameters)
        let finite = ours.samples.allSatisfy { $0.isFinite }
        #expect(finite, "no NaN or Inf")
        let difference = OutputStageGolden.peakRelativeDifference(ours, golden.expected[0], peak: OutputStageGolden.peak(golden.input))
        #expect(difference <= Self.tolerance, "\(name): \(difference)")
        // Bands with their halo equal the whole frame bit for bit.
        var stitched: [Float] = []
        var row = 0
        while row < golden.input.height {
            let rows = min(3, golden.input.height - row)
            stitched += OutputSharpenReference.sharpen(golden.input, parameters: parameters, rows: row..<(row + rows)).samples
            row += rows
        }
        #expect(stitched == ours.samples, "\(name): 3-row bands equal the whole frame")
        writeS21bEvidence("T21-7-\(name).json", ["numpyPeakRelative": difference])
    }

    @Test("T21-7: Gaussian weights are normalized and cut at ⌈3σ⌉; the mirror repeats the edge sample; None has no parameters (the stage is bypassed)")
    func sharpenPieces() {
        for (sigma, radius) in [(0.5, 2), (0.8, 3), (1.0, 3)] {
            let weights = OutputSharpenReference.gaussianWeights(sigma: sigma)
            #expect(weights.count == 2 * radius + 1 && abs(weights.reduce(0) { $0 + Double($1) } - 1) < 1e-6)
            #expect(weights[radius] == weights.max() && zip(weights, weights.reversed()).allSatisfy { $0 == $1 }, "symmetric, peak in the middle")
        }
        #expect((-4...8).map { OutputSharpenReference.mirror($0, 5) } == [3, 2, 1, 0, 0, 1, 2, 3, 4, 4, 3, 2, 1])
        #expect((-3...3).map { OutputSharpenReference.mirror($0, 1) } == [0, 0, 0, 0, 0, 0, 0], "a 1-pixel axis mirrors onto itself")
        #expect(ExportSharpeningSettings.off.parameters == nil)
    }

    @Test("T21-7 (E-OS1 checks in Swift): on ideal steps the Y′ overshoot and undershoot stay within 1.05·a·step, the R/G ratio is unchanged (≤ 1e-4), gains stay in [0, 8], a constant is unchanged",
          arguments: [ExportSharpeningMedium.screen, .glossy, .matte], ExportSharpeningAmount.allCases)
    func sharpenProperties(medium: ExportSharpeningMedium, amount: ExportSharpeningAmount) throws {
        let parameters = try #require(ExportSharpeningSettings(medium: medium, amount: amount).parameters)
        let tint: [Float] = [1.0, 0.8, 0.6]
        for (low, high) in [(Float(pow(0.30, 2.2)), Float(pow(0.70, 2.2))), (Float(pow(0.05, 2.2)), Float(pow(0.95, 2.2))), (0.02, 16.0)] {
            for vertical in [true, false] {
                var image = FloatImage(width: 32, height: 32, channels: 3)
                for y in 0..<32 {
                    for x in 0..<32 {
                        let value = (vertical ? x : y) >= 16 ? high : low
                        for channel in 0..<3 { image[x, y, channel] = value * tint[channel] }
                    }
                }
                let output = OutputSharpenReference.sharpen(image, parameters: parameters)
                let y0 = OutputSharpenReference.perceptualLuminance(low * tint[0], low * tint[1], low * tint[2])
                let y1 = OutputSharpenReference.perceptualLuminance(high * tint[0], high * tint[1], high * tint[2])
                let bound = Float(1.05 * parameters.amount) * (y1 - y0) + 1e-5
                var minimum = Float.infinity, maximum = -Float.infinity
                for y in 0..<32 {
                    for x in 0..<32 {
                        let red = output[x, y, 0], green = output[x, y, 1], blue = output[x, y, 2]
                        #expect(red.isFinite && green.isFinite && blue.isFinite)
                        let luminance = OutputSharpenReference.perceptualLuminance(red, green, blue)
                        minimum = min(minimum, luminance)
                        maximum = max(maximum, luminance)
                        #expect(red >= 0 && red <= 8 * image[x, y, 0] * 1.000_001, "gain in [0, 8]")
                        if green > 0, image[x, y, 1] >= 0.01 {
                            #expect(abs(Double(red) / Double(green) - Double(tint[0]) / Double(tint[1])) <= 1e-4, "R/G unchanged")
                        }
                    }
                }
                #expect(maximum - y1 <= bound && y0 - minimum <= bound, "\(medium) \(amount) \(low)→\(high): halo within 1.05·a·step")
                #expect(maximum > y1, "an edge is actually sharpened")
            }
        }
        let constant = FloatImage(width: 9, height: 7, channels: 3, repeating: 0.5)
        #expect(OutputSharpenReference.sharpen(constant, parameters: parameters).samples.allSatisfy { abs($0 - 0.5) <= 1e-6 })
    }

    /// ADR-086.6: two 9 × 9 images whose centre pixel is pure blue with Y′ = 1e-4·(1 ∓ 1e-4), in a field of `field`.
    static func thresholdPair(field: Float) -> (below: FloatImage, above: FloatImage, blue: (Float, Float)) {
        // Y′ = (0.0593·b)^(1/2.2) for a pure blue pixel, so b = (Y′)^2.2 / 0.0593 (exact enough in float32).
        func blue(_ yPrime: Double) -> Float { Float(pow(yPrime, 2.2) / OutputSharpenParameters.luminanceWeights.blue) }
        let threshold = OutputSharpenParameters.minimumLuminance
        let values = (blue(threshold * (1 - 1e-4)), blue(threshold * (1 + 1e-4)))
        func image(_ value: Float) -> FloatImage {
            var image = FloatImage(width: 9, height: 9, channels: 3, repeating: field)
            image[4, 4, 0] = 0; image[4, 4, 1] = 0; image[4, 4, 2] = value
            return image
        }
        return (image(values.0), image(values.1), values)
    }

    @Test("ADR-086.6: the output-sharpening gain is continuous across the Y′ = 1e-4 threshold (rule G; the gain was 1 below and up to 8 just above); black stays black",
          arguments: [ExportSharpeningMedium.screen, .glossy, .matte], ExportSharpeningAmount.allCases)
    func sharpenThresholdIsContinuous(medium: ExportSharpeningMedium, amount: ExportSharpeningAmount) throws {
        let parameters = try #require(ExportSharpeningSettings(medium: medium, amount: amount).parameters)
        for field: Float in [0, 1e-9, 0.18] {
            let pair = Self.thresholdPair(field: field)
            #expect(OutputSharpenReference.perceptualLuminance(0, 0, pair.blue.0) < Float(OutputSharpenParameters.minimumLuminance))
            #expect(OutputSharpenReference.perceptualLuminance(0, 0, pair.blue.1) >= Float(OutputSharpenParameters.minimumLuminance))
            let gainBelow = OutputSharpenReference.sharpen(pair.below, parameters: parameters)[4, 4, 2] / pair.blue.0
            let gainAbove = OutputSharpenReference.sharpen(pair.above, parameters: parameters)[4, 4, 2] / pair.blue.1
            #expect(gainBelow >= 0 && gainBelow <= 8 && gainAbove >= 0 && gainAbove <= 8)
            // The input pair differs by 2e-4 in Y′; a continuous gain moves by about that much, the earlier step by up to 7.
            #expect(abs(gainAbove - gainBelow) <= 1e-3, "\(medium) \(amount) field \(field): gain \(gainBelow) below, \(gainAbove) above")
        }
        let black = FloatImage(width: 9, height: 9, channels: 3, repeating: 0)
        #expect(OutputSharpenReference.sharpen(black, parameters: parameters).samples.allSatisfy { $0 == 0 }, "black stays black")
    }

    // MARK: T21-6 / T21-7, Metal kernels against the CPU references

    @Test("The compute library carries the five output-stage kernels (trResampleLanczos3H/V, trOutputSharpenLumaH, trOutputSharpen; S21c's trWatermarkOver)",
          .enabled(if: photoImagingComputeMetallib != nil))
    func kernelsArePresent() {
        let pipelines = Self.renderContext.outputStage
        #expect(pipelines.resampleHorizontal != nil && pipelines.resampleVertical != nil)
        #expect(pipelines.sharpenLuminance != nil && pipelines.sharpen != nil)
        #expect(pipelines.watermarkOver != nil)
        // Batch B1-D: S21b wrote four; S21c added the watermark kernel to the same pipeline set.
        #expect(OutputStagePipelines.kernelNames.count == 5)
    }

    @Test("T21-6: the Metal resample kernels equal the CPU reference (≤ 1e-5 of the peak); banded dispatch equals whole-frame dispatch bit for bit; alpha stays 1 within float rounding",
          .enabled(if: photoImagingComputeMetallib != nil), arguments: OutputStageGolden.resizeNames)
    func kernelsResample(name: String) throws {
        let golden = try OutputStageGolden(name)
        let image = OutputStageGolden.rgba(golden.input)
        let reference = ResampleReference.resize(image, to: golden.outputSize)
        let whole = try Self.renderContext.resizeForTesting(image, to: golden.outputSize, bandRows: 16_384)
        let banded = try Self.renderContext.resizeForTesting(image, to: golden.outputSize, bandRows: 5)
        let difference = OutputStageGolden.peakRelativeDifference(whole, reference, peak: OutputStageGolden.peak(image))
        #expect(difference <= Self.tolerance, "\(name): GPU vs CPU \(difference)")
        #expect(banded == whole, "\(name): 5-row bands equal the whole frame bit for bit")
        // The kernels sum in float32, and V1 clamps only the lower side: alpha is 1 within a few ulp.
        #expect(stride(from: 3, to: whole.samples.count, by: 4).allSatisfy { abs(whole.samples[$0] - 1) <= 1e-6 }, "alpha stays 1")
        writeS21bEvidence("T21-6-gpu-\(name).json", ["gpuVsCPUPeakRelative": difference, "bandedIdentical": banded == whole])
    }

    @Test("T21-7: the Metal sharpening kernels equal the CPU reference (≤ 1e-5 of the peak); banded dispatch equals whole-frame dispatch bit for bit; alpha is copied",
          .enabled(if: photoImagingComputeMetallib != nil), arguments: OutputStageGolden.sharpenNames)
    func kernelsSharpen(name: String) throws {
        let golden = try OutputStageGolden(name)
        let image = OutputStageGolden.withAlpha(golden.input)
        let parameters = OutputSharpenParameters(sigma: golden.sigma, amount: golden.amount)
        let reference = OutputSharpenReference.sharpen(image, parameters: parameters)
        let whole = try Self.renderContext.sharpenForTesting(image, parameters: parameters, bandRows: 16_384)
        let banded = try Self.renderContext.sharpenForTesting(image, parameters: parameters, bandRows: 3)
        let difference = OutputStageGolden.peakRelativeDifference(whole, reference, peak: OutputStageGolden.peak(image))
        #expect(difference <= Self.tolerance, "\(name): GPU vs CPU \(difference)")
        #expect(banded == whole, "\(name): 3-row bands equal the whole frame bit for bit")
        #expect(stride(from: 3, to: whole.samples.count, by: 4).allSatisfy { whole.samples[$0] == 1 })
        writeS21bEvidence("T21-7-gpu-\(name).json", ["gpuVsCPUPeakRelative": difference, "bandedIdentical": banded == whole])
    }

    @Test("ADR-086.6: the Metal sharpening kernel is continuous across the Y′ = 1e-4 threshold and equals the CPU reference there",
          .enabled(if: photoImagingComputeMetallib != nil), arguments: [ExportSharpeningMedium.screen, .matte])
    func kernelsSharpenThreshold(medium: ExportSharpeningMedium) throws {
        let parameters = try #require(ExportSharpeningSettings(medium: medium, amount: .high).parameters)
        for field: Float in [0, 1e-9, 0.18] {
            let pair = Self.thresholdPair(field: field)
            var gains: [Float] = []
            for (image, value) in [(pair.below, pair.blue.0), (pair.above, pair.blue.1)] {
                let rgba = OutputStageGolden.withAlpha(image)
                let gpu = try Self.renderContext.sharpenForTesting(rgba, parameters: parameters, bandRows: 16_384)
                let cpu = OutputSharpenReference.sharpen(rgba, parameters: parameters)
                let difference = OutputStageGolden.peakRelativeDifference(gpu, cpu, peak: OutputStageGolden.peak(rgba))
                #expect(difference <= Self.tolerance, "\(medium) field \(field): GPU vs CPU \(difference)")
                gains.append(gpu[4, 4, 2] / value)
            }
            #expect(abs(gains[1] - gains[0]) <= 1e-3, "\(medium) field \(field): GPU gain \(gains[0]) below, \(gains[1]) above")
        }
    }

    // MARK: Resolution (ppi) written by every encoder (V167's unit half)

    static func settings(_ format: ExportFormat, ppi: Int) -> ExportSettings {
        ExportSettings(format: format).with(resize: ExportResizeSettings(mode: .none, ppi: ppi))
    }

    @Test("Resolution: every ImageIO format carries the settings' ppi (240 by default, ADR-052), read back with ImageIO; the pixels do not depend on it",
          arguments: S21aSupport.imageIOFormats, [240, 300])
    func resolutionThroughImageIO(format: ExportFormat, ppi: Int) throws {
        let settings = Self.settings(format, ppi: ppi)
        #expect(settings.validationFailure() == nil)
        let (data, _) = try S21aSupport.encode(settings)
        let properties = try S21aSupport.properties(data)
        let width = (properties[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue
        let height = (properties[kCGImagePropertyDPIHeight] as? NSNumber)?.doubleValue
        // PNG stores pixels per metre as an integer (240 ppi = 9448.8 → 9449 px/m = 240.005 ppi).
        let slack = format == .png ? 0.02 : 0.001
        #expect(width.map { abs($0 - Double(ppi)) <= slack } == true && height.map { abs($0 - Double(ppi)) <= slack } == true,
                "\(format.title): DPI \(String(describing: width)) × \(String(describing: height)), expected \(ppi)")
        let other = try S21aSupport.encode(Self.settings(format, ppi: 72)).0
        if format.isAlwaysLossless {
            #expect(try S21aEncoderTests.decodedSamples(data) == S21aEncoderTests.decodedSamples(other), "resolution never changes a pixel")
        }
        writeS21bEvidence("resolution-\(format.rawValue)-\(ppi).json", ["dpiWidth": width ?? -1, "dpiHeight": height ?? -1, "bytes": data.count])
    }

    @Test("Resolution: a JPEG's APP0 JFIF density says inches (unit 1) at the settings' ppi, read from the bytes (lease 12: ImageIO wrote unit 0)",
          arguments: [240, 300])
    func jpegJFIFDensityUnitIsInches(ppi: Int) throws {
        let (data, _) = try S21aSupport.encode(Self.settings(.jpeg, ppi: ppi))
        let bytes = [UInt8](data)
        #expect(bytes.count > 18 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF && bytes[3] == 0xE0, "APP0 directly after SOI")
        #expect(Array(bytes[6..<11]) == Array("JFIF".utf8) + [0], "a JFIF APP0")
        #expect(bytes[13] == 1, "density unit: dots per inch (was \(bytes[13]))")
        #expect(Int(bytes[14]) << 8 | Int(bytes[15]) == ppi && Int(bytes[16]) << 8 | Int(bytes[17]) == ppi, "density = ppi on both axes")
        // The rewrite touches nothing else: a stream whose density is not the ppi is left alone.
        var other = Data(bytes)
        ICCInsertingSink.setJFIFDensityUnitToInches(&other, ppi: ppi + 1, within: other.count)
        #expect(other == data)
        var zero = Data(bytes)
        zero[13] = 0
        ICCInsertingSink.setJFIFDensityUnitToInches(&zero, ppi: ppi, within: zero.count)
        #expect(zero == data, "unit 0 at the ppi becomes 1; nothing else changes")
    }

    @Test("Resolution: the JPEG XL Exif stream carries XResolution, YResolution (ppi/1) and ResolutionUnit 2 in IFD0, tags ascending, and stays within its bounds")
    func resolutionInExifStream() throws {
        let stream = try ExifTIFFWriter.encode(S21aSupport.capture(), pixelWidth: 2048, pixelHeight: 1365, ppi: 300)
        let ifd = OutputStructure.tiffIFD0(stream)
        #expect(ifd[0x011A]?.type == 5 && ifd[0x011B]?.type == 5, "XResolution and YResolution are rationals")
        let unit = try #require(ifd[0x0128])
        // A big-endian SHORT sits in the first two bytes of the value field.
        #expect(unit.type == 3 && (unit.value == 2 || unit.value == 2 << 16), "ResolutionUnit 2 (inches)")
        func rational(_ tag: UInt16) throws -> (UInt32, UInt32) {
            let offset = Int(try #require(ifd[tag]).value)
            let bytes = [UInt8](stream)
            func u32(_ at: Int) -> UInt32 { UInt32(bytes[at]) << 24 | UInt32(bytes[at + 1]) << 16 | UInt32(bytes[at + 2]) << 8 | UInt32(bytes[at + 3]) }
            return (u32(offset), u32(offset + 4))
        }
        #expect(try rational(0x011A) == (300, 1) && rational(0x011B) == (300, 1))
        let without = try ExifTIFFWriter.encode(S21aSupport.capture(), pixelWidth: 2048, pixelHeight: 1365)
        #expect(OutputStructure.tiffIFD0(without)[0x011A] == nil, "no resolution without ppi (S21a's stream)")
        #expect(stream.count == without.count + 3 * 12 + 16, "three IFD entries and two out-of-line rationals")
        let box = try LibJXLEncoder.exifBox(S21aSupport.capture(), width: 2048, height: 1365, ppi: 240)
        #expect(box.prefix(4) == Data([0, 0, 0, 0]) && OutputStructure.tiffIFD0(Data(box.dropFirst(4)))[0x011A] != nil)
    }
}
