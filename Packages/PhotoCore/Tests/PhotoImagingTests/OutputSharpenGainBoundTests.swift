import Foundation
import Metal
import Testing
import PhotoDomain
@testable import PhotoImaging

/// batch-b1d's OP-OUTPUT-SHARPEN-1 at 522fdee1 (rule G at the threshold, one gain for all three channels), before ADR-090.1.
/// Kept in the test target only, as GB-1's comparison: every in-band pixel must give exactly these values.
enum B1DOutputSharpenRule {
    static func perceptualLuminance(_ red: Float, _ green: Float, _ blue: Float) -> Float {
        let weights = OutputSharpenParameters.luminanceWeights
        let luminance = Float(weights.red) * red + Float(weights.green) * green + Float(weights.blue) * blue
        return powf(max(luminance, 0), Float(1 / OutputSharpenParameters.gamma))
    }

    /// The whole image sharpened (522fdee1's `OutputSharpenReference.sharpen` with `rows = 0..<height`).
    static func sharpen(_ image: FloatImage, parameters: OutputSharpenParameters) -> FloatImage {
        let weights = OutputSharpenReference.gaussianWeights(sigma: parameters.sigma)
        let radius = parameters.radius
        let width = image.width, height = image.height, channels = image.channels
        let amount = Float(parameters.amount)
        let gamma = Float(OutputSharpenParameters.gamma)
        let minimum = Float(OutputSharpenParameters.minimumLuminance)
        let maximumGain = Float(OutputSharpenParameters.maximumGain)
        let haloRows = height + 2 * radius
        var blurredHorizontal = [Float](repeating: 0, count: haloRows * width)
        var luminance = [Float](repeating: 0, count: width)
        for haloIndex in 0..<haloRows {
            let y = OutputSharpenReference.mirror(haloIndex - radius, height)
            for x in 0..<width {
                luminance[x] = perceptualLuminance(image[x, y, 0], image[x, y, 1], image[x, y, 2])
            }
            for x in 0..<width {
                var sum: Float = 0
                for k in -radius...radius {
                    sum += weights[k + radius] * luminance[OutputSharpenReference.mirror(x + k, width)]
                }
                blurredHorizontal[haloIndex * width + x] = sum
            }
        }
        var output = FloatImage(width: width, height: height, channels: channels)
        for y in 0..<height {
            for x in 0..<width {
                var blurred: Float = 0
                for k in -radius...radius {
                    blurred += weights[k + radius] * blurredHorizontal[(y + radius + k) * width + x]
                }
                let red = image[x, y, 0], green = image[x, y, 1], blue = image[x, y, 2]
                let centre = max(perceptualLuminance(red, green, blue), minimum)
                let target = max(0, centre + amount * (centre - blurred))
                let gain = min(max(powf(target / centre, gamma), 0), maximumGain)
                output[x, y, 0] = red * gain
                output[x, y, 1] = green * gain
                output[x, y, 2] = blue * gain
                for channel in 3..<channels { output[x, y, channel] = image[x, y, channel] }
            }
        }
        return output
    }
}

/// ADR-090.1 (last sentence; ADR-086.6's B1-D item): output sharpening applies one gain `g` to the whole pixel, so the
/// chroma of a dark out-of-gamut pixel took `g` too (up to 8; GB-3 failed on 28–112k E-T0 pixels after Saturation +100,
/// `TestWork/gainbound/gb_output_sharpen.out.txt`). It now takes rule A′ with ρ = 16 (``PixelChromaBound``;
/// ``OutputSharpenReference/applyGain(_:_:_:gain:)`` and `trOutputSharpen`). The predeclared checks of the gain-bound
/// design §5 (`TestWork/plans-2026-10-17/gain-bound-design.md`), lines fixed before any result (never relaxed), with the
/// operator's own new luminance `g·Y` and chroma gain `g`:
/// - **GB-1** in-band identity: every pixel in gamut or with `m ≤ 16·Y_c` gives exactly batch-b1d's values, CPU
///   (10⁶ random pixels plus primaries and secondaries; whole images at three settings) and GPU (against the parent
///   compute library); **0 differing values**.
/// - **GB-2** continuity at `m = 16·Y_c`: pairs 1e-9 apart (relative) step by at most
///   `(max(g, 1)·Δm + g·|ΔY|)·1.01 + 16 ulps` (the slope includes the operator's own luminance change `g·Y`).
/// - **GB-3** the bound, out of band: `max|c′| ≤ (m + 16·|g·Y_c − Y_c|)·(1 + 1e-12)` (the factor multiplies the whole
///   bound); the luminance within T-PREC's sharpen line (|ΔJ| ≤ 2e-4, `J = cbrt Y`).
///
/// GB-2 and GB-3 are asserted on the rule's code evaluated in Double (`applyGain<Double>`, the same generic code the
/// app runs as `applyGain<Float>`). The float32 evaluation's figures against the same lines are recorded in the evidence
/// and not asserted: float32 output rounding alone exceeds a 1e-12 relative margin on a bound that A′ meets with
/// equality when `g > 1` (reported to the orchestrator; `TestWork/gainbound-output/gb_output_cpu.out.txt`).
@Suite("ADR-090.1: the chroma-gain bound of output sharpening (rule A′, ρ = 16): GB-1, GB-2, GB-3", .serialized)
struct OutputSharpenGainBoundTests {
    typealias RGB = (r: Double, g: Double, b: Double)
    typealias Generator = ADR086FloorRuleTests.Generator

    static let floorY = BasicToneCurve.floor
    static let rho = PixelChromaBound.rho
    static let weights = OutputSharpenParameters.luminanceWeights

    /// The compute kernel library (`PhotoImagingCompute.metallib`) built from batch-b1d at 522fdee1 by
    /// `Scripts/compile-metal.sh` on that tree: GB-1's GPU comparison.
    static let parentComputeMetallib: URL? = ProcessInfo.processInfo.environment["TR_GAINBOUND_OUTPUT_PARENT_METALLIB"].flatMap {
        $0.isEmpty ? nil : URL(fileURLWithPath: $0)
    }

    /// The three settings of `gb_output_sharpen.py`: Screen/High, Matte/High, Glossy/Standard.
    static let settings: [(name: String, medium: ExportSharpeningMedium, amount: ExportSharpeningAmount)] = [
        ("Screen/High", .screen, .high), ("Matte/High", .matte, .high), ("Glossy/Standard", .glossy, .standard),
    ]

    /// `Y = LUMA·RGB` in Double, the same expression as `linearLuminance<Double>`.
    static func luminance(_ p: RGB) -> Double { weights.red * p.r + weights.green * p.g + weights.blue * p.b }

    /// `m = max|c_i|`, `c = RGB − Y`.
    static func largestChroma(_ p: RGB) -> Double {
        let y = luminance(p)
        return max(abs(p.r - y), abs(p.g - y), abs(p.b - y))
    }

    static func inBand(_ p: RGB, margin: Double = 1) -> Bool {
        largestChroma(p) <= rho * max(luminance(p), floorY) * margin
    }

    /// The band test of `applyGain<Float>` itself (float32 Y, c, m and Y_c).
    static func inBand32(_ red: Float, _ green: Float, _ blue: Float) -> Bool {
        let y = OutputSharpenReference.linearLuminance(red, green, blue)
        let m = max(abs(red - y), max(abs(green - y), abs(blue - y)))
        return !(m > Float(rho) * max(y, Float(floorY)))
    }

    static func double(_ p: (Float, Float, Float)) -> RGB { (Double(p.0), Double(p.1), Double(p.2)) }

    static func differing(_ a: (Float, Float, Float), _ b: (Float, Float, Float)) -> Int {
        (a.0.bitPattern == b.0.bitPattern ? 0 : 1) + (a.1.bitPattern == b.1.bitPattern ? 0 : 1) + (a.2.bitPattern == b.2.bitPattern ? 0 : 1)
    }

    static func gaussian(_ random: inout Generator) -> Double {
        (-2 * log(1 - random.next())).squareRoot() * cos(2 * Double.pi * random.next())
    }

    /// A chroma direction with zero luminance (`LUMA·v = 0`) and `max|v_i| = 1`.
    static func direction(_ random: inout Generator) -> RGB {
        let v: RGB = (gaussian(&random), gaussian(&random), gaussian(&random))
        let y = luminance(v)
        let k: RGB = (v.r - y, v.g - y, v.b - y)
        let largest = max(abs(k.r), abs(k.g), abs(k.b))
        return (k.r / largest, k.g / largest, k.b / largest)
    }

    /// Pure blue's chroma direction, `e_b − 0.0593·(1, 1, 1)`, scaled to `max|v_i| = 1`.
    static let blueDirection: RGB = (-weights.blue / (1 - weights.blue), -weights.blue / (1 - weights.blue), 1)

    /// The three primaries and three secondaries at luminance `y`.
    static func primariesAndSecondaries(_ y: Double) -> [RGB] {
        let colours: [RGB] = [(1, 0, 0), (0, 1, 0), (0, 0, 1), (1, 1, 0), (1, 0, 1), (0, 1, 1)]
        return colours.map { c in
            let scale = y / luminance(c)
            return (c.r * scale, c.g * scale, c.b * scale)
        }
    }

    /// GB-1's pixels as float32: Y log-uniform in [2⁻³⁰, 4]; half in gamut (a third of them with one or two channels
    /// exactly 0), half with a random zero-luminance chroma of size `m ≤ 16·Y_c` (a tenth within 1e-6 of the boundary),
    /// kept when `applyGain<Float>` classes them in band; then the primaries and secondaries at 241 luminances, black
    /// and a gray at F.
    static func inBandPixels(count: Int, seed: UInt64) -> [(Float, Float, Float)] {
        var random = Generator(state: seed)
        var pixels: [(Float, Float, Float)] = []
        pixels.reserveCapacity(count + 241 * 6 + 2)
        func rounded(_ p: RGB) -> (Float, Float, Float) { (Float(p.r), Float(p.g), Float(p.b)) }
        while pixels.count < count {
            let y = exp2(-30 + 32 * random.next())
            if random.next() < 0.5 {
                var w: RGB = (random.next(), random.next(), random.next())
                let zeros = random.next()
                if zeros < 1.0 / 6 { w.r = 0 } else if zeros < 2.0 / 6 { w.b = 0 } else if zeros < 2.5 / 6 { w.r = 0; w.g = 0 }
                let luma = luminance(w)
                guard luma > 0 else { continue }
                pixels.append(rounded((w.r * y / luma, w.g * y / luma, w.b * y / luma)))
            } else {
                let v = direction(&random)
                let u = random.next() < 0.1 ? 1 - 1e-6 * random.next() : random.next()
                let m = rho * max(y, floorY) * u
                let p = rounded((y + m * v.r, y + m * v.g, y + m * v.b))
                if inBand32(p.0, p.1, p.2) { pixels.append(p) }
            }
        }
        for step in 0...240 { pixels += primariesAndSecondaries(exp2(-30 + Double(step) * 32 / 240)).map(rounded) }
        pixels += [(0, 0, 0), (Float(floorY), Float(floorY), Float(floorY))]
        return pixels
    }

    /// An RGB (or RGBA, alpha 1) image of the last `width × height` pixels.
    static func image(_ pixels: [(Float, Float, Float)], width: Int, height: Int, channels: Int) -> FloatImage {
        var image = FloatImage(width: width, height: height, channels: channels, repeating: 1)
        for (index, p) in pixels.suffix(width * height).enumerated() {
            image[index % width, index / width, 0] = p.0
            image[index % width, index / width, 1] = p.1
            image[index % width, index / width, 2] = p.2
        }
        return image
    }

    // MARK: GB-1 (CPU)

    @Test("GB-1 (CPU): every in-band pixel (in gamut, or m ≤ 16·Y_c) gives exactly batch-b1d's values — 10⁶ random pixels with random gains in [0, 8], primaries and secondaries, and 512 × 512 in-band images at Screen/High, Matte/High, Glossy/Standard; 0 differing values")
    func gb1InBandIdentityCPU() throws {
        let pixels = Self.inBandPixels(count: 1_000_000, seed: 0x6B05_0001)
        var random = Generator(state: 0x6B05_0002)
        var differing = 0, inGamut = 0, inGamutOutOfBand = 0, worstInGamutRatio = 0.0
        for (index, p) in pixels.enumerated() {
            if p.0 >= 0 && p.1 >= 0 && p.2 >= 0 {
                inGamut += 1
                let y = Self.luminance(Self.double(p))
                if y > 0 { worstInGamutRatio = max(worstInGamutRatio, Self.largestChroma(Self.double(p)) / max(y, Self.floorY)) }
                if !Self.inBand32(p.0, p.1, p.2) { inGamutOutOfBand += 1 }
            }
            let gain: Float = index < 3 ? [Float(0), 1, 8][index] : Float(8 * random.next())
            differing += Self.differing(OutputSharpenReference.applyGain(p.0, p.1, p.2, gain: gain), (p.0 * gain, p.1 * gain, p.2 * gain))
        }
        // The derivation behind ρ = 16 in float32: no in-gamut pixel is out of band (pure blue: m/Y = 15.863).
        #expect(inGamutOutOfBand == 0, "\(inGamutOutOfBand) in-gamut pixels are out of band in float32")
        #expect(worstInGamutRatio <= 1 / Self.weights.blue - 1 + 1e-9, "largest in-gamut m/Y_c \(worstInGamutRatio)")
        #expect(differing == 0, "pixel rule: \(differing) values differ from batch-b1d")
        // The whole operator (the gain from the neighbourhood, then the pixel rule) on in-band images.
        let side = 512
        let input = Self.image(pixels, width: side, height: side, channels: 3)
        var rows: [[String: Any]] = []
        for setting in Self.settings {
            let parameters = try #require(ExportSharpeningSettings(medium: setting.medium, amount: setting.amount).parameters)
            let now = OutputSharpenReference.sharpen(input, parameters: parameters)
            let before = B1DOutputSharpenRule.sharpen(input, parameters: parameters)
            let count = zip(now.samples, before.samples).reduce(0) { $0 + ($1.0.bitPattern == $1.1.bitPattern ? 0 : 1) }
            #expect(count == 0, "\(setting.name): \(count) values differ from batch-b1d's operator")
            rows.append(["setting": setting.name, "differingValues": count])
        }
        writeS21bEvidence("GB-1-output-cpu.json", ["pixels": pixels.count, "inGamut": inGamut, "inGamutOutOfBand": inGamutOutOfBand,
                                                    "largestInGamutChromaRatio": worstInGamutRatio, "pixelRuleDifferingValues": differing,
                                                    "images": rows, "imageSide": side, "line": "0 differing values"] as [String: Any])
    }

    // MARK: GB-2

    @Test("GB-2: continuity at m = 16·Y_c — pairs 1e-9 apart step by at most (max(g, 1)·Δm + g·|ΔY|)·1.01 + 16 ulps (applyGain<Double>; g ∈ {0, 0.25, 0.5, 1, 1.5, 3, 8}); the float32 evaluation is recorded")
    func gb2ContinuityAtTheBand() throws {
        var random = Generator(state: 0x6B05_0201)
        var directions: [RGB] = [Self.blueDirection]
        for _ in 0..<32 { directions.append(Self.direction(&random)) }
        let luminances = [-1e-6, 0, 1e-7, 0.5 * Self.floorY, Self.floorY, 2 * Self.floorY, 1e-5, 1e-4, 1e-3, 0.01, 0.1, 1, 4]
        let gains = [0.0, 0.25, 0.5, 1.0, 1.5, 3.0, 8.0]
        var checked = 0, worstRatio = 0.0
        var checked32 = 0, above32 = 0, worstRatio32 = 0.0
        for y in luminances {
            let floored = max(y, Self.floorY)
            for v in directions {
                // m = 16·Y_c·(1 ∓ 5e-10): the first pixel in band, the second out of it.
                let pair = [1 - 5e-10, 1 + 5e-10].map { factor -> RGB in
                    let m = Self.rho * floored * factor
                    return (y + m * v.r, y + m * v.g, y + m * v.b)
                }
                guard Self.inBand(pair[0]), !Self.inBand(pair[1]) else { continue }
                let separation = Self.largestChroma(pair[1]) - Self.largestChroma(pair[0])
                let lumaStep = abs(Self.luminance(pair[1]) - Self.luminance(pair[0]))
                // float32: the adjacent pair m = 16·Y_c·(1 + k·2⁻²³) at which applyGain<Float>'s band test flips.
                var pair32: [(Float, Float, Float)]?
                var previous: (Float, Float, Float)?
                for k in -256...256 {
                    let m = Self.rho * floored * (1 + Double(k) * 0x1p-23)
                    let p = (Float(y + m * v.r), Float(y + m * v.g), Float(y + m * v.b))
                    if let last = previous, Self.inBand32(last.0, last.1, last.2), !Self.inBand32(p.0, p.1, p.2) { pair32 = [last, p]; break }
                    previous = p
                }
                for g in gains {
                    // Along a fixed chroma direction a channel moves by g·v_i per unit of m in band and by v_i out of band
                    // (β·m is constant there); plus the operator's own luminance change g·Y between the pair.
                    let outputs = pair.map { p in OutputSharpenReference.applyGain(p.r, p.g, p.b, gain: g) }
                    let step = max(abs(outputs[0].0 - outputs[1].0), abs(outputs[0].1 - outputs[1].1), abs(outputs[0].2 - outputs[1].2))
                    let size = max(abs(outputs[0].0), abs(outputs[0].1), abs(outputs[0].2))
                    let bound = (max(g, 1) * separation + g * lumaStep) * 1.01 + 16 * size.ulp
                    #expect(step <= bound, "Y \(y), g \(g), direction \(v): step \(step), bound \(bound)")
                    worstRatio = max(worstRatio, step / bound)
                    checked += 1
                    if let pair32 {
                        let gain = Float(g)
                        let o = pair32.map { p in OutputSharpenReference.applyGain(p.0, p.1, p.2, gain: gain) }
                        let step32 = max(abs(Double(o[0].0) - Double(o[1].0)), abs(Double(o[0].1) - Double(o[1].1)), abs(Double(o[0].2) - Double(o[1].2)))
                        let size32 = max(abs(o[0].0), abs(o[0].1), abs(o[0].2))
                        let p0 = Self.double(pair32[0]), p1 = Self.double(pair32[1])
                        let bound32 = (max(g, 1) * abs(Self.largestChroma(p1) - Self.largestChroma(p0)) + g * abs(Self.luminance(p1) - Self.luminance(p0))) * 1.01
                            + 16 * Double(size32.ulp)
                        if step32 > bound32 { above32 += 1 }
                        worstRatio32 = max(worstRatio32, step32 / bound32)
                        checked32 += 1
                    }
                }
            }
        }
        #expect(checked >= luminances.count * 30 * gains.count, "pairs checked: \(checked)")
        writeS21bEvidence("GB-2-output.json", ["pairsChecked": checked, "worstStepOverBound": worstRatio,
                                               "float32": ["pairsChecked": checked32, "aboveTheLine": above32, "worstStepOverBound": worstRatio32,
                                                           "asserted": false] as [String: Any]] as [String: Any])
    }

    // MARK: GB-3

    @Test("GB-3: out of band the chroma is at most (m + 16·|g·Y_c − Y_c|)·(1 + 1e-12) and the luminance is g·Y (T-PREC's |ΔJ| ≤ 2e-4) — applyGain<Double> on 10⁶ random out-of-band pixels with gains in [0, 8] and the ADR's dark blue; the float32 evaluation is recorded")
    func gb3Bound() throws {
        var random = Generator(state: 0x6B05_0301)
        var pixels: [RGB] = []
        while pixels.count < 1_000_000 {
            let y = random.next() < 0.05 ? -exp2(-30 + 20 * random.next()) : exp2(-30 + 32 * random.next())
            let v = random.next() < 0.1 ? Self.blueDirection : Self.direction(&random)
            // m/Y_c up to 1.6e6, no channel beyond 64 (far outside any working-space value).
            let m = min(Self.rho * max(y, Self.floorY) * pow(10, 5 * random.next()), 64)
            let p: RGB = (y + m * v.r, y + m * v.g, y + m * v.b)
            if !Self.inBand(p) { pixels.append(p) }
        }
        // The ADR's case: a chroma of blue 0.30 at Y = F … 1e-3.
        let adr = [Self.floorY, 2 * Self.floorY, 1e-5, 1e-4, 1e-3].map { y -> RGB in
            (y - 0.30 * Self.weights.blue, y - 0.30 * Self.weights.blue, y + 0.30 * (1 - Self.weights.blue))
        }
        pixels += adr
        var failures = 0, lumaFailures = 0, worstOverBound = 0.0, worstJ = 0.0
        var above32 = 0, worstOverBound32 = 0.0
        for (index, p) in pixels.enumerated() {
            let g = index % 7 == 0 ? [0.0, 1.0, 8.0][index % 3] : 8 * random.next()
            let y = Self.luminance(p), floored = max(y, Self.floorY), m = Self.largestChroma(p)
            let out = OutputSharpenReference.applyGain(p.r, p.g, p.b, gain: g)
            let bound = m + Self.rho * abs(g * floored - floored)
            let chroma = Self.largestChroma((out.0, out.1, out.2))
            if chroma > bound * (1 + 1e-12) { failures += 1 }
            worstOverBound = max(worstOverBound, chroma / bound)
            // T-PREC (sharpen's line): |ΔJ| ≤ 2e-4 between the output luminance and g·Y, J = cbrt.
            let errorJ = abs(cbrt(Self.luminance((out.0, out.1, out.2))) - cbrt(g * y))
            worstJ = max(worstJ, errorJ)
            if errorJ > 2e-4 { lumaFailures += 1 }
            // The float32 evaluation of the same code on the float32 rounding of the pixel (recorded).
            let p32 = (Float(p.r), Float(p.g), Float(p.b)), g32 = Float(g)
            let q = Self.double(p32)
            if !Self.inBand(q) {
                let qFloored = max(Self.luminance(q), Self.floorY)
                let qBound = Self.largestChroma(q) + Self.rho * abs(Double(g32) * qFloored - qFloored)
                let qChroma = Self.largestChroma(Self.double(OutputSharpenReference.applyGain(p32.0, p32.1, p32.2, gain: g32)))
                if qChroma > qBound * (1 + 1e-12) { above32 += 1 }
                worstOverBound32 = max(worstOverBound32, qChroma / qBound)
            }
        }
        #expect(failures == 0, "\(failures) pixels above the bound")
        #expect(lumaFailures == 0, "\(lumaFailures) luminance errors beyond T-PREC (worst |ΔJ| \(worstJ))")
        // The ADR's single pixel at Y = F with the largest gain 8: batch-b1d's one gain gives 2.26, A′ about 0.282.
        let pixel = adr[0]
        let before = (pixel.r * 8, pixel.g * 8, pixel.b * 8)
        let after = OutputSharpenReference.applyGain(pixel.r, pixel.g, pixel.b, gain: 8.0)
        let peakBefore = max(abs(before.0), abs(before.1), abs(before.2)), peakAfter = max(abs(after.0), abs(after.1), abs(after.2))
        #expect(peakBefore > 2.2 && peakAfter < 0.29, "the ADR's pixel at g = 8: batch-b1d \(peakBefore), A′ \(peakAfter)")
        writeS21bEvidence("GB-3-output.json", ["pixels": pixels.count, "aboveBound": failures, "worstChromaOverBound": worstOverBound,
                                               "worstDeltaJ": worstJ, "adrPixelGain8": ["batchB1D": peakBefore, "aPrime": peakAfter],
                                               "float32": ["aboveTheLine": above32, "worstChromaOverBound": worstOverBound32, "asserted": false] as [String: Any]]
                           as [String: Any])
    }

    // MARK: GPU (the compute library from Scripts/test-unit.sh)

    @Test("GB-1 (GPU): on in-band pixels the new trOutputSharpen gives exactly the batch-b1d kernel's values (1000 × 1000, Screen/High, Matte/High, Glossy/Standard); 0 differing values",
          .enabled(if: photoImagingComputeMetallib != nil && OutputSharpenGainBoundTests.parentComputeMetallib != nil))
    func gb1InBandIdentityGPU() throws {
        let parentURL = try #require(Self.parentComputeMetallib, "TR_GAINBOUND_OUTPUT_PARENT_METALLIB = PhotoImagingCompute.metallib built from 522fdee1")
        let context = S21bOutputStageTests.renderContext
        let parent = try MetalRenderContext(computeLibraryURL: parentURL)
        let width = 1000, height = 1000
        let pixels = Self.inBandPixels(count: width * height, seed: 0x6B05_6001)
        let input = Self.image(pixels, width: width, height: height, channels: 4)
        // The comparison set: in gamut, or in band with a margin for the kernel's float32 arithmetic (Metal may contract).
        let compared = (0..<(width * height)).map { index -> Bool in
            let p: RGB = (Double(input.samples[index * 4]), Double(input.samples[index * 4 + 1]), Double(input.samples[index * 4 + 2]))
            return (p.r >= 0 && p.g >= 0 && p.b >= 0) || Self.inBand(p, margin: 1 - 1e-3)
        }
        var rows: [[String: Any]] = []
        var total = 0
        for setting in Self.settings {
            let parameters = try #require(ExportSharpeningSettings(medium: setting.medium, amount: setting.amount).parameters)
            let now = try context.sharpenForTesting(input, parameters: parameters, bandRows: 16_384)
            let before = try parent.sharpenForTesting(input, parameters: parameters, bandRows: 16_384)
            var count = 0
            for index in 0..<(width * height) where compared[index] {
                for channel in 0..<4 where now.samples[index * 4 + channel].bitPattern != before.samples[index * 4 + channel].bitPattern { count += 1 }
            }
            #expect(count == 0, "\(setting.name): \(count) values differ from batch-b1d's kernel")
            total += count
            rows.append(["setting": setting.name, "differingValues": count])
        }
        writeS21bEvidence("GB-1-output-gpu.json", ["pixels": width * height, "comparisonPixels": compared.filter { $0 }.count, "rows": rows,
                                                    "parentLibrary": parentURL.path(percentEncoded: false), "differingValues": total,
                                                    "line": "0 differing values"] as [String: Any])
    }

    @Test("ADR-090.1: on out-of-band pixels the Metal kernel equals the CPU reference (T21-7's ≤ 1e-5 of the peak); banded dispatch equals whole-frame dispatch bit for bit",
          .enabled(if: photoImagingComputeMetallib != nil))
    func kernelOutOfBandMatchesReference() throws {
        var random = Generator(state: 0x6B05_7001)
        let width = 64, height = 48
        var image = FloatImage(width: width, height: height, channels: 4, repeating: 1)
        var outOfBand = 0
        for y in 0..<height {
            for x in 0..<width {
                // Dark out-of-gamut chroma (m/Y_c from 16 to 1.6e5, at most 4) beside ordinary in-gamut pixels.
                let luminance = exp2(-24 + 22 * random.next())
                let p: RGB
                if random.next() < 0.6 {
                    let v = random.next() < 0.2 ? Self.blueDirection : Self.direction(&random)
                    let m = min(Self.rho * max(luminance, Self.floorY) * pow(10, 4 * random.next()), 4)
                    p = (luminance + m * v.r, luminance + m * v.g, luminance + m * v.b)
                } else {
                    p = (luminance * 2 * random.next(), luminance * 2 * random.next(), luminance * 2 * random.next())
                }
                image[x, y, 0] = Float(p.r); image[x, y, 1] = Float(p.g); image[x, y, 2] = Float(p.b)
                if !Self.inBand32(image[x, y, 0], image[x, y, 1], image[x, y, 2]) { outOfBand += 1 }
            }
        }
        #expect(outOfBand > width * height / 3, "out-of-band pixels: \(outOfBand)")
        var rows: [[String: Any]] = []
        for setting in Self.settings {
            let parameters = try #require(ExportSharpeningSettings(medium: setting.medium, amount: setting.amount).parameters)
            let reference = OutputSharpenReference.sharpen(image, parameters: parameters)
            let whole = try S21bOutputStageTests.renderContext.sharpenForTesting(image, parameters: parameters, bandRows: 16_384)
            let banded = try S21bOutputStageTests.renderContext.sharpenForTesting(image, parameters: parameters, bandRows: 7)
            let difference = OutputStageGolden.peakRelativeDifference(whole, reference, peak: OutputStageGolden.peak(image))
            #expect(difference <= S21bOutputStageTests.tolerance, "\(setting.name): GPU vs CPU \(difference)")
            #expect(banded == whole, "\(setting.name): 7-row bands equal the whole frame bit for bit")
            rows.append(["setting": setting.name, "gpuVsCPUPeakRelative": difference, "bandedIdentical": banded == whole])
        }
        writeS21bEvidence("GB-output-kernel-out-of-band.json", ["pixels": width * height, "outOfBand": outOfBand, "rows": rows] as [String: Any])
    }
}
