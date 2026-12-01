import CoreGraphics
import CoreImage
import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@_spi(Testing) @testable import PhotoImaging

/// batch-b1a's pixel rules at affa3d7b (ADR-086 form L for sharpen, rule G for detailBand), before
/// ADR-090.1. Kept in the test target only, as GB-1's comparison: every in-band pixel must give
/// exactly these values.
enum B1APixelRule {
    static func sharpen(_ r: Double, _ g: Double, _ b: Double, root j: Double, delta: Double) -> (r: Double, g: Double, b: Double) {
        let y = SharpenOperator.luminance(r, g, b)
        let target = j + delta
        let out = target * target * target
        guard y > SharpenOperator.luminanceFloor else {
            let low = SharpenOperator.floorRoot + delta
            let gain = max(low * low * low, 0) / SharpenOperator.luminanceFloor
            let offset = out - gain * y
            return (r * gain + offset, g * gain + offset, b * gain + offset)
        }
        let ratio = max(out, 0) / y
        let offset = min(out, 0)
        return (r * ratio + offset, g * ratio + offset, b * ratio + offset)
    }

    static func detailBand(_ r: Double, _ g: Double, _ b: Double, delta: Double) -> (r: Double, g: Double, b: Double) {
        let ratio = exp2(delta)
        return (r * ratio, g * ratio, b * ratio)
    }
}

/// ADR-090.1 (resolving ADR-086 item 6): sharpen's and detailBand's chroma gain is bounded by rule
/// A′ with ρ = 16 (``PixelChromaBound``). The predeclared checks of the gain-bound design §5
/// (`TestWork/plans-2026-10-17/gain-bound-design.md`), with their pass lines fixed before any
/// result existed (never relaxed):
/// - **GB-1** in-band identity: every pixel in gamut or with `m ≤ 16·Y_c` gives exactly
///   batch-b1a's values — CPU (Float64, 10⁶ random pixels plus primaries and secondaries) and GPU
///   (float32 export and half-float preview contexts, against the parent kernel library);
///   **0 differing values**.
/// - **GB-2** continuity at `m = 16·Y_c`: pairs 1e-9 apart (relative) step by at most the analytic
///   slope × the separation × 1.01 plus 16 ulps.
/// - **GB-3** the bound, out of band: `max|c′| ≤ m + 16·|Λ⁺(Y_c) − Y_c|` (times 1 + 1e-12 for
///   rounding); the luminance error within T-PREC's lines.
/// - **GB-4** preview against export at the floor band: sharpen ≤ 2e-5, Texture +60 ≤ 1e-5. A miss
///   alone does not block A′ (it is recorded as the declared preview approximation).
/// GB-5 (full-resolution real extremes), GB-6 and GB-7 run elsewhere (the lease pass).
@Suite("ADR-090.1: the chroma-gain bound of sharpen and detailBand (rule A′, ρ = 16): GB-1 … GB-4", .serialized)
struct GainBoundTests {
    typealias RGB = (r: Double, g: Double, b: Double)
    typealias Generator = ADR086FloorRuleTests.Generator

    static let floorY = BasicToneCurve.floor
    static let rho = PixelChromaBound.rho
    static let weights = BasicToneCurve.luminanceWeights

    /// The kernel library built from batch-b1a at affa3d7b (`Scripts/compile-metal.sh` on that tree): GB-1's GPU comparison.
    static let parentMetallib: URL? = ProcessInfo.processInfo.environment["TR_GAINBOUND_PARENT_METALLIB"].flatMap {
        $0.isEmpty ? nil : URL(fileURLWithPath: $0)
    }

    static func luminance(_ p: RGB) -> Double { BasicToneCurve.luminance(p.r, p.g, p.b) }

    /// `m = max|c_i|`, `c = RGB − Y`.
    static func largestChroma(_ p: RGB) -> Double {
        let y = luminance(p)
        return max(abs(p.r - y), abs(p.g - y), abs(p.b - y))
    }

    static func inBand(_ p: RGB, margin: Double = 1) -> Bool {
        largestChroma(p) <= rho * max(luminance(p), floorY) * margin
    }

    static func isInGamut(_ p: RGB) -> Bool { p.r >= 0 && p.g >= 0 && p.b >= 0 }

    static func same(_ a: RGB, _ b: RGB) -> Int {
        (a.r.bitPattern == b.r.bitPattern ? 0 : 1) + (a.g.bitPattern == b.g.bitPattern ? 0 : 1) + (a.b.bitPattern == b.b.bitPattern ? 0 : 1)
    }

    static func gaussian(_ random: inout Generator) -> Double {
        (-2 * log(1 - random.next())).squareRoot() * cos(2 * Double.pi * random.next())
    }

    /// A chroma direction with zero luminance (`LUMA·v = 0`) and `max|v_i| = 1`.
    static func direction(_ random: inout Generator) -> RGB {
        let v = (gaussian(&random), gaussian(&random), gaussian(&random))
        let y = BasicToneCurve.luminance(v.0, v.1, v.2)
        let k = (v.0 - y, v.1 - y, v.2 - y)
        let largest = max(abs(k.0), abs(k.1), abs(k.2))
        return (k.0 / largest, k.1 / largest, k.2 / largest)
    }

    /// Pure blue's chroma direction, `e_b − 0.0593·(1, 1, 1)`, scaled to `max|v_i| = 1`.
    static let blueDirection: RGB = (-weights.blue / (1 - weights.blue), -weights.blue / (1 - weights.blue), 1)

    /// The three primaries and three secondaries at luminance `y` (each channel 0 or equal).
    static func primariesAndSecondaries(_ y: Double) -> [RGB] {
        let colours: [RGB] = [(1, 0, 0), (0, 1, 0), (0, 0, 1), (1, 1, 0), (1, 0, 1), (0, 1, 1)]
        return colours.map { c in
            let scale = y / BasicToneCurve.luminance(c.r, c.g, c.b)
            return (c.r * scale, c.g * scale, c.b * scale)
        }
    }

    /// GB-1's pixels: Y log-uniform in [2⁻³⁰, 4]; half in gamut (random non-negative channels, a third of them
    /// with one or two channels exactly 0), half with a random zero-luminance chroma of size `m ≤ 16·Y_c`
    /// (a tenth of those within 1e-6 of the boundary); then the primaries and secondaries at 241 luminances.
    static func inBandPixels(count: Int, seed: UInt64) -> [RGB] {
        var random = Generator(state: seed)
        var pixels: [RGB] = []
        pixels.reserveCapacity(count + 241 * 6 + 2)
        while pixels.count < count {
            let y = exp2(-30 + 32 * random.next())
            if random.next() < 0.5 {
                var w = (random.next(), random.next(), random.next())
                let zeros = random.next()
                if zeros < 1.0 / 6 { w.0 = 0 } else if zeros < 2.0 / 6 { w.2 = 0 } else if zeros < 2.5 / 6 { w.0 = 0; w.1 = 0 }
                let luma = BasicToneCurve.luminance(w.0, w.1, w.2)
                guard luma > 0 else { continue }
                pixels.append((w.0 * y / luma, w.1 * y / luma, w.2 * y / luma))
            } else {
                let v = direction(&random)
                let u = random.next() < 0.1 ? 1 - 1e-6 * random.next() : random.next()
                let m = rho * max(y, floorY) * u
                let p: RGB = (y + m * v.r, y + m * v.g, y + m * v.b)
                if inBand(p) { pixels.append(p) }
            }
        }
        for step in 0...240 { pixels += primariesAndSecondaries(exp2(-30 + Double(step) * 32 / 240)) }
        pixels += [(0, 0, 0), (floorY, floorY, floorY)]
        return pixels
    }

    // MARK: GB-1 (CPU)

    @Test("GB-1 (CPU): every in-band pixel (in gamut, or m ≤ 16·Y_c) gives exactly batch-b1a's values in both operators — 10⁶ random pixels with Y in [2⁻³⁰, 4], primaries and secondaries; 0 differing values")
    func gb1InBandIdentityCPU() throws {
        let pixels = Self.inBandPixels(count: 1_000_000, seed: 0x6B01_0001)
        var random = Generator(state: 0x6B01_0002)
        var differingSharpen = 0, differingBand = 0, inGamut = 0, inGamutOutOfBand = 0, worstInGamutRatio = 0.0
        for p in pixels {
            if Self.isInGamut(p) {
                inGamut += 1
                let y = Self.luminance(p)
                if y > 0 { worstInGamutRatio = max(worstInGamutRatio, Self.largestChroma(p) / max(y, Self.floorY)) }
                if !Self.inBand(p) { inGamutOutOfBand += 1 }
            }
            let j = cbrt(SharpenOperator.luminance(p.r, p.g, p.b))
            let delta = (random.next() - 0.5) * 0.4                    // δ in [−0.2, 0.2] J
            differingSharpen += Self.same(SharpenOperator.changed(p.r, p.g, p.b, root: j, delta: delta),
                                          B1APixelRule.sharpen(p.r, p.g, p.b, root: j, delta: delta))
            let deltaL = (random.next() - 0.5) * 16                    // ΔL in [−8, 8] EV
            differingBand += Self.same(DetailBandOperator.changed(p.r, p.g, p.b, delta: deltaL), B1APixelRule.detailBand(p.r, p.g, p.b, delta: deltaL))
        }
        // The derivation behind ρ = 16: no in-gamut pixel has m > 15.863·Y (pure blue).
        #expect(inGamutOutOfBand == 0, "\(inGamutOutOfBand) in-gamut pixels are out of band")
        #expect(worstInGamutRatio <= 1 / Self.weights.blue - 1 + 1e-9, "largest in-gamut m/Y_c \(worstInGamutRatio)")
        #expect(differingSharpen == 0, "sharpen: \(differingSharpen) values differ from batch-b1a")
        #expect(differingBand == 0, "detailBand: \(differingBand) values differ from batch-b1a")
        writeS13Evidence("GB-1-cpu.json", ["pixels": pixels.count, "inGamut": inGamut, "inGamutOutOfBand": inGamutOutOfBand,
                                           "largestInGamutChromaRatio": worstInGamutRatio, "sharpenDifferingValues": differingSharpen,
                                           "detailBandDifferingValues": differingBand, "line": "0 differing values"] as [String: Any])
    }

    // MARK: GB-2

    @Test("GB-2: continuity at m = 16·Y_c — pairs 1e-9 apart step by at most (max(G, 1) × Δm + |ΔY′|) × 1.01 + 16 ulps (both operators; δ ∈ {±0.05, ±0.01, 0.15}, ΔL ∈ {±3, ±0.25})")
    func gb2ContinuityAtTheBand() throws {
        var random = Generator(state: 0x6B02_0001)
        var directions: [RGB] = [Self.blueDirection]
        for _ in 0..<32 { directions.append(Self.direction(&random)) }
        let luminances = [-1e-6, 0, 1e-7, 0.5 * Self.floorY, Self.floorY, 2 * Self.floorY, 1e-5, 1e-4, 1e-3, 0.01, 0.1, 1, 4]
        var checked = 0, worstRatio = 0.0
        // Report only (the orchestrator's other reading of GB-2: the analytic slope WITHOUT the operator's own luminance
        // change between the pair). The asserted line is the one above, with it.
        var beyondWithoutLuminance = 0, worstRatioWithoutLuminance = 0.0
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
                for delta in [0.05, -0.05, 0.01, -0.01, 0.15] {
                    let outputs = pair.map { p -> RGB in
                        SharpenOperator.changed(p.r, p.g, p.b, root: cbrt(SharpenOperator.luminance(p.r, p.g, p.b)), delta: delta)
                    }
                    // Along a fixed chroma direction a channel moves by G·v_i per unit of m in band and by v_i out of band
                    // (β·m is constant there), with G = max((cbrt(Y_c) + δ)³, 0)/Y_c; plus the operator's own luminance
                    // change Y′ = (cbrt(Y) + δ)³ between the pair (Y is fixed up to rounding, but at Y = 0 the cube root
                    // turns a 2e-22 rounding of Y into a visible change of Y′; that term is batch-b1a's, unchanged).
                    let gain = max(pow(cbrt(floored) + delta, 3), 0) / floored
                    let lifted = pair.map { p in pow(cbrt(SharpenOperator.luminance(p.r, p.g, p.b)) + delta, 3) }
                    let step = ADR086FloorRuleTests.distance(outputs[0], outputs[1])
                    let size = max(abs(outputs[0].r), abs(outputs[0].g), abs(outputs[0].b))
                    let bound = (max(gain, 1) * separation + abs(lifted[1] - lifted[0])) * 1.01 + 16 * size.ulp
                    #expect(step <= bound, "sharpen Y \(y), δ \(delta), direction \(v): step \(step), bound \(bound)")
                    worstRatio = max(worstRatio, step / bound)
                    let slopeOnly = max(gain, 1) * separation * 1.01 + 16 * size.ulp
                    if step > slopeOnly { beyondWithoutLuminance += 1 }
                    worstRatioWithoutLuminance = max(worstRatioWithoutLuminance, step / slopeOnly)
                    checked += 1
                }
                for deltaL in [3.0, -3.0, 0.25, -0.25] {
                    let outputs = pair.map { p in DetailBandOperator.changed(p.r, p.g, p.b, delta: deltaL) }
                    let gain = exp2(deltaL)
                    let luminances = pair.map { p in BasicToneCurve.luminance(p.r, p.g, p.b) }
                    let step = ADR086FloorRuleTests.distance(outputs[0], outputs[1])
                    let size = max(abs(outputs[0].r), abs(outputs[0].g), abs(outputs[0].b))
                    let bound = (max(gain, 1) * separation + gain * abs(luminances[1] - luminances[0])) * 1.01 + 16 * size.ulp
                    #expect(step <= bound, "detailBand Y \(y), ΔL \(deltaL), direction \(v): step \(step), bound \(bound)")
                    worstRatio = max(worstRatio, step / bound)
                    let slopeOnly = max(gain, 1) * separation * 1.01 + 16 * size.ulp
                    if step > slopeOnly { beyondWithoutLuminance += 1 }
                    worstRatioWithoutLuminance = max(worstRatioWithoutLuminance, step / slopeOnly)
                    checked += 1
                }
            }
        }
        #expect(checked >= luminances.count * 30 * 9, "pairs checked: \(checked)")
        writeS13Evidence("GB-2.json", ["pairsChecked": checked, "worstStepOverBound": worstRatio,
                                       "otherReadingSlopeWithoutLuminanceChange": ["pairsBeyond": beyondWithoutLuminance,
                                                                                   "worstStepOverBound": worstRatioWithoutLuminance]] as [String: Any])
    }

    // MARK: GB-3

    @Test("GB-3: out of band the chroma is at most m + 16·|Λ⁺(Y_c) − Y_c| and the luminance is the operator's own (T-PREC's lines) — 10⁶ random out-of-band pixels and the ADR's dark blue")
    func gb3Bound() throws {
        var random = Generator(state: 0x6B03_0001)
        var pixels: [RGB] = []
        while pixels.count < 1_000_000 {
            let y = random.next() < 0.05 ? -exp2(-30 + 20 * random.next()) : exp2(-30 + 32 * random.next())
            let v = random.next() < 0.1 ? Self.blueDirection : Self.direction(&random)
            // m/Y_c up to 1.6e6, but no channel beyond 64 (far outside any working-space value; beyond it the Double
            // rounding of measuring Y from the channels, not the rule, would dominate T-PREC's |ΔJ|).
            let m = min(Self.rho * max(y, Self.floorY) * pow(10, 5 * random.next()), 64)
            let p: RGB = (y + m * v.r, y + m * v.g, y + m * v.b)
            if !Self.inBand(p) { pixels.append(p) }
        }
        // The ADR's case: a chroma of blue 0.30 (m = 0.30·0.9407) at Y = F … 1e-3.
        for y in [Self.floorY, 2 * Self.floorY, 1e-5, 1e-4, 1e-3] {
            pixels.append((y - 0.30 * Self.weights.blue, y - 0.30 * Self.weights.blue, y + 0.30 * (1 - Self.weights.blue)))
        }
        var sharpenFailures = 0, bandFailures = 0, lumaFailures = 0, worstOverBound = 0.0, worstJ = 0.0, worstL = 0.0
        var literalReadingExceeded = 0
        func chromaOf(_ p: RGB) -> Double { Self.largestChroma(p) }
        for (index, p) in pixels.enumerated() {
            let y = Self.luminance(p), floored = max(y, Self.floorY), m = chromaOf(p)
            let j = cbrt(y)
            let delta = [0.15, 0.05, 0.01, -0.01, -0.05][index % 5] * (index % 7 == 0 ? 1 : random.next() * 2)
            // Sharpen: Λ(Y_c) = (cbrt(Y_c) + δ)³.
            let sharpened = SharpenOperator.changed(p.r, p.g, p.b, root: j, delta: delta)
            let lift = max(pow(cbrt(floored) + delta, 3), 0) - floored
            let sharpenBound = m + Self.rho * abs(lift)
            let sharpenChroma = chromaOf(sharpened)
            if sharpenChroma > sharpenBound * (1 + 1e-12) { sharpenFailures += 1 }
            if sharpenChroma > m + Self.rho * abs(lift) * (1 + 1e-12) { literalReadingExceeded += 1 }
            worstOverBound = max(worstOverBound, sharpenChroma / sharpenBound)
            // T-PREC (sharpen): |ΔJ| ≤ 2e-4 against J′ = J + δ.
            let errorJ = abs(cbrt(Self.luminance(sharpened)) - (j + delta))
            worstJ = max(worstJ, errorJ)
            if errorJ > 2e-4 { lumaFailures += 1 }
            // detailBand: Λ(Y_c) = 2^ΔL·Y_c.
            let deltaL = [3.0, -3.0, 0.25, -0.25, 8.0][index % 5]
            let banded = DetailBandOperator.changed(p.r, p.g, p.b, delta: deltaL)
            let bandBound = m + Self.rho * abs(exp2(deltaL) * floored - floored)
            let bandChroma = chromaOf(banded)
            if bandChroma > bandBound * (1 + 1e-12) { bandFailures += 1 }
            if bandChroma > m + Self.rho * abs(exp2(deltaL) * floored - floored) * (1 + 1e-12) { literalReadingExceeded += 1 }
            worstOverBound = max(worstOverBound, bandChroma / bandBound)
            // T-PREC (detailBand): ΔL′ ≤ 1e-3 EV, i.e. the output luminance is 2^ΔL·Y (log of max(·, F)).
            let errorL = abs(log2(max(Self.luminance(banded), Self.floorY)) - log2(max(exp2(deltaL) * y, Self.floorY)))
            worstL = max(worstL, errorL)
            if errorL > 1e-3 { lumaFailures += 1 }
        }
        #expect(sharpenFailures == 0, "sharpen: \(sharpenFailures) pixels above the bound")
        #expect(bandFailures == 0, "detailBand: \(bandFailures) pixels above the bound")
        #expect(lumaFailures == 0, "\(lumaFailures) luminance errors beyond T-PREC (worst |ΔJ| \(worstJ), |ΔL′| \(worstL) EV)")
        // The ADR's single pixel: δ = +0.05 J on blue 0.30 at Y = F gives 63.4 under batch-b1a and about 0.286 under A′.
        let adr = pixels[pixels.count - 5]
        let before = B1APixelRule.sharpen(adr.r, adr.g, adr.b, root: cbrt(Self.luminance(adr)), delta: 0.05)
        let after = SharpenOperator.changed(adr.r, adr.g, adr.b, root: cbrt(Self.luminance(adr)), delta: 0.05)
        let peakBefore = max(abs(before.r), abs(before.g), abs(before.b)), peakAfter = max(abs(after.r), abs(after.g), abs(after.b))
        #expect(peakBefore > 60 && peakAfter < 0.29, "the ADR's pixel: batch-b1a \(peakBefore), A′ \(peakAfter)")
        writeS13Evidence("GB-3.json", ["pixels": pixels.count, "sharpenAboveBound": sharpenFailures, "detailBandAboveBound": bandFailures,
                                       "worstChromaOverBound": worstOverBound, "worstSharpenDeltaJ": worstJ, "worstDetailBandDeltaLEV": worstL,
                                       "exceedingTheBoundWithTheRelativeFactorOnTheSecondTermOnly": literalReadingExceeded,
                                       "adrPixel": ["batchB1A": peakBefore, "aPrime": peakAfter]] as [String: Any])
    }

    // MARK: GPU (the kernel library from Scripts/test-unit.sh)

    static func sharpenGraph(_ values: SharpenValues, kernels: PhotoImagingKernels) -> (CIImage) throws -> CIImage {
        { image in try DevelopGraph.applySharpen(values, to: image, local: S13DetailOperatorTests.local(image, threshold: nil), kernels: kernels) }
    }

    static func bandGraph(_ values: DetailBandValues, width: Int, height: Int, kernels: PhotoImagingKernels) -> (CIImage) throws -> CIImage {
        let frame = DetailBandOperator.Placement(frameWidth: width, frameHeight: height)
        return { image in
            try DevelopGraph.applyDetailBand(values, exposure: .zero, to: image, local: S14DetailBandOperatorTests.local(image, clarity: nil, frame: frame),
                                             kernels: kernels)
        }
    }

    /// Export (float32 input, float32 graph context) and preview (half-float input, the half-float graph context) of `graph`
    /// on an RGBA image, as Float32 values (the preview's are its half values).
    static func exportAndPreview(_ graph: (CIImage) throws -> CIImage, rgba: [Float], width: Int, height: Int) throws -> (export: [Float], preview: [Float16]) {
        let context = S04ExposureAndKernelTests.renderContext
        let floatImage = Pixels.image(rgba, width: width, colorSpace: WorkingSpaces.linearRec2020)
        let halfImage = Pixels.halfImage(rgba, width: width, colorSpace: WorkingSpaces.linearRec2020)
        let exported = Pixels.renderFloat(try graph(floatImage), context: context.exportGraphContext, width: width, height: height,
                                          colorSpace: WorkingSpaces.linearRec2020)
        let preview = Pixels.renderHalf(try graph(halfImage), context: context.graphContext, width: width, height: height,
                                        colorSpace: WorkingSpaces.linearRec2020)
        return (exported, preview)
    }

    @Test("GB-1 (GPU): on in-band pixels the new trDetailSharpen and trDetailBandApply give exactly the batch-b1a kernels' values, float32 export and half-float preview contexts; 0 differing values",
          .enabled(if: photoImagingMetallib != nil && GainBoundTests.parentMetallib != nil))
    func gb1InBandIdentityGPU() throws {
        let url = try #require(photoImagingMetallib)
        let parentURL = try #require(Self.parentMetallib, "TR_GAINBOUND_PARENT_METALLIB = PhotoImaging.metallib built from affa3d7b")
        recordGatedRun("GB-1-gpu")  // B1-A review item 13: Scripts/test-unit.sh reports this test NOT RUN without the marker
        let kernels = try PhotoImagingKernels(metallibURL: url)
        let parent = try PhotoImagingKernels(metallibURL: parentURL)
        let width = 1000, height = 1000
        // 998,552 random in-band pixels, then the primaries and secondaries at 241 luminances, black and a gray at F.
        let pixels = Self.inBandPixels(count: width * height - 241 * 6 - 2, seed: 0x6B01_6001)
        try #require(pixels.count == width * height)
        let rgba: [Float] = pixels.flatMap { pixel -> [Float] in [Float(pixel.r), Float(pixel.g), Float(pixel.b), 1] }
        // The comparison set: pixels in band as the kernel sees them — after the float32 (export) or half (preview) input
        // quantisation, in gamut or with m ≤ 16·Y_c·(1 − 1e-3) (a margin for the kernel's float32 arithmetic).
        func quantisedInBand(_ quantise: (Float) -> Double) -> [Bool] {
            (0..<(width * height)).map { index in
                let p: RGB = (quantise(rgba[index * 4]), quantise(rgba[index * 4 + 1]), quantise(rgba[index * 4 + 2]))
                return Self.isInGamut(p) || Self.inBand(p, margin: 1 - 1e-3)
            }
        }
        let exportSet = quantisedInBand { Double($0) }
        let previewSet = quantisedInBand { Double(Float(Float16($0))) }
        var rows: [[String: Any]] = []
        var total = 0
        let cases: [(String, (PhotoImagingKernels) throws -> (CIImage) throws -> CIImage)] = [
            ("sharpen 150/1.0/25/0", { k in Self.sharpenGraph(try SharpenValues(amount: 150, radiusTenths: 10, detail: 25, masking: 0), kernels: k) }),
            ("sharpen 60/1.2/25/0", { k in Self.sharpenGraph(try SharpenValues(amount: 60, radiusTenths: 12, detail: 25, masking: 0), kernels: k) }),
            ("texture +100", { k in Self.bandGraph(try DetailBandValues(texture: 100, clarity: 0, version: 1), width: width, height: height, kernels: k) }),
            ("texture −100", { k in Self.bandGraph(try DetailBandValues(texture: -100, clarity: 0, version: 1), width: width, height: height, kernels: k) }),
        ]
        for (name, make) in cases {
            let now = try Self.exportAndPreview(try make(kernels), rgba: rgba, width: width, height: height)
            let before = try Self.exportAndPreview(try make(parent), rgba: rgba, width: width, height: height)
            var differingExport = 0, differingPreview = 0
            for index in 0..<(width * height) {
                for channel in 0..<4 {
                    if exportSet[index], now.export[index * 4 + channel].bitPattern != before.export[index * 4 + channel].bitPattern { differingExport += 1 }
                    if previewSet[index], now.preview[index * 4 + channel].bitPattern != before.preview[index * 4 + channel].bitPattern { differingPreview += 1 }
                }
            }
            #expect(differingExport == 0, "\(name): \(differingExport) float32 export values differ from batch-b1a's kernel")
            #expect(differingPreview == 0, "\(name): \(differingPreview) half-float preview values differ from batch-b1a's kernel")
            total += differingExport + differingPreview
            rows.append(["case": name, "exportDifferingValues": differingExport, "previewDifferingValues": differingPreview])
        }
        writeS13Evidence("GB-1-gpu.json", ["pixels": width * height, "exportComparisonPixels": exportSet.filter { $0 }.count,
                                           "previewComparisonPixels": previewSet.filter { $0 }.count, "rows": rows,
                                           "parentLibrary": parentURL.path(percentEncoded: false), "differingValues": total,
                                           "line": "0 differing values"] as [String: Any])
    }

    /// GB-4's second fixture: a seeded rebuild of the B1-A sighting (48 × 32; Y within F·[0.9, 1.1]; a random zero-luminance
    /// chroma direction with max|v_i| = 1, scaled by a size uniform in [0, 3.5e-3]), as Float32-representable values.
    static func sightingRebuild(width: Int = 48, height: Int = 32) -> [Double] {
        var random = Generator(state: 0x6B04_0001)
        var rgb: [Double] = []
        for _ in 0..<(width * height) {
            let y = floorY * (0.9 + 0.2 * random.next())
            let v = direction(&random)
            let size = 3.5e-3 * random.next()
            rgb += [Double(Float(y + size * v.r)), Double(Float(y + size * v.g)), Double(Float(y + size * v.b))]
        }
        return rgb
    }

    @Test("GB-4: preview against export at the floor band (the 512 floor-band pixels as 32 × 16, and a seeded 48 × 32 rebuild of the B1-A sighting): sharpen 100/1.0/25 ≤ 2e-5, Texture +60 ≤ 1e-5",
          .enabled(if: photoImagingMetallib != nil))
    func gb4FloorBandParity() throws {
        let url = try #require(photoImagingMetallib)
        let kernels = try PhotoImagingKernels(metallibURL: url)
        let band = Array(ADR086FloorRuleTests.floorBandPixels().prefix(512 * 4))
        let rebuild = S13Image.rgba(Self.sightingRebuild())
        let fixtures: [(String, [Float], Int, Int)] = [("floorBandPixels 32 × 16", band, 32, 16), ("B1-A sighting rebuild 48 × 32", rebuild, 48, 32)]
        var rows: [[String: Any]] = []
        for (fixture, rgba, width, height) in fixtures {
            let cases: [(String, Double, (CIImage) throws -> CIImage)] = [
                ("sharpen 100/1.0/25/0", 2e-5, Self.sharpenGraph(try SharpenValues(amount: 100, radiusTenths: 10, detail: 25, masking: 0), kernels: kernels)),
                ("texture +60", 1e-5, Self.bandGraph(try DetailBandValues(texture: 60, clarity: 0, version: 1), width: width, height: height, kernels: kernels)),
            ]
            for (name, line, graph) in cases {
                let rendered = try Self.exportAndPreview(graph, rgba: rgba, width: width, height: height)
                var worst = 0.0
                for pixel in 0..<(width * height) {
                    for channel in 0..<3 {
                        worst = max(worst, abs(Double(rendered.preview[pixel * 4 + channel]) - Double(rendered.export[pixel * 4 + channel])))
                    }
                }
                // A miss alone does not block A′ (ADR-090.1): it is recorded as the declared preview approximation at
                // the floor band and reported to the orchestrator. The line is never raised.
                #expect(worst <= line, "GB-4 \(fixture), \(name): preview against export \(worst), line \(line)")
                rows.append(["fixture": fixture, "case": name, "previewVersusExportWorst": worst, "line": line])
            }
        }
        writeS13Evidence("GB-4.json", ["rows": rows] as [String: Any])
    }

    // MARK: GB-3 on the kernels (recorded, not asserted: ADR-090.5)

    @Test("GB-3 on the GPU, RECORDED ONLY (ADR-090.5): out-of-band pixels through the new kernels, float32 export and half preview; the bound with the operator's Λ read back from the output luminance",
          .enabled(if: photoImagingMetallib != nil))
    func gb3OnTheKernelsRecorded() throws {
        let kernels = try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib))
        let width = 1000, height = 1000
        var random = Generator(state: 0x6B03_0002)
        var pixels: [RGB] = []
        while pixels.count < width * height {
            let y = random.next() < 0.05 ? -exp2(-30 + 20 * random.next()) : exp2(-30 + 32 * random.next())
            let v = random.next() < 0.1 ? Self.blueDirection : Self.direction(&random)
            let m = min(Self.rho * max(y, Self.floorY) * pow(10, 5 * random.next()), 64)
            let p: RGB = (y + m * v.r, y + m * v.g, y + m * v.b)
            if !Self.inBand(p) { pixels.append(p) }
        }
        let rgba: [Float] = pixels.flatMap { pixel -> [Float] in [Float(pixel.r), Float(pixel.g), Float(pixel.b), 1] }
        let cases: [(String, Bool, (CIImage) throws -> CIImage)] = [
            ("sharpen 150/1.0/25/0", true, Self.sharpenGraph(try SharpenValues(amount: 150, radiusTenths: 10, detail: 25, masking: 0), kernels: kernels)),
            ("sharpen 60/1.2/25/0", true, Self.sharpenGraph(try SharpenValues(amount: 60, radiusTenths: 12, detail: 25, masking: 0), kernels: kernels)),
            ("texture +100", false, Self.bandGraph(try DetailBandValues(texture: 100, clarity: 0, version: 1), width: width, height: height, kernels: kernels)),
            ("texture −100", false, Self.bandGraph(try DetailBandValues(texture: -100, clarity: 0, version: 1), width: width, height: height, kernels: kernels)),
        ]
        var rows: [[String: Any]] = []
        for (name, isSharpen, graph) in cases {
            let rendered = try Self.exportAndPreview(graph, rgba: rgba, width: width, height: height)
            for (context, output, quantise) in [("export float32", rendered.export.map { Double($0) }, { (v: Float) in Double(v) }),
                                                ("preview half", rendered.preview.map { Double(Float($0)) }, { (v: Float) in Double(Float(Float16(v))) })] {
                var above = 0, judged = 0, unreadable = 0, worst = 0.0
                for index in 0..<(width * height) {
                    let p: RGB = (quantise(rgba[index * 4]), quantise(rgba[index * 4 + 1]), quantise(rgba[index * 4 + 2]))
                    let out: RGB = (output[index * 4], output[index * 4 + 1], output[index * 4 + 2])
                    guard [out.r, out.g, out.b].allSatisfy(\.isFinite) else { unreadable += 1; continue }
                    let y = Self.luminance(p), floored = max(y, Self.floorY), m = Self.largestChroma(p)
                    let yOut = Self.luminance(out)
                    let lift: Double
                    if isSharpen {
                        // Form L keeps the luminance: Y_out = (cbrt(Y) + δ)³, so δ = cbrt(Y_out) − cbrt(Y).
                        let delta = cbrt(yOut) - cbrt(y)
                        lift = max(pow(cbrt(floored) + delta, 3), 0) - floored
                    } else {
                        // detailBand: Y_out = 2^ΔL·Y; readable only where both are clearly positive.
                        guard y > Self.floorY, yOut > 0 else { unreadable += 1; continue }
                        lift = (yOut / y) * floored - floored
                    }
                    let bound = (m + Self.rho * abs(lift)) * (1 + 1e-12)
                    let chroma = Self.largestChroma(out)
                    judged += 1
                    if chroma > bound { above += 1 }
                    worst = max(worst, chroma / bound)
                }
                rows.append(["case": name, "context": context, "pixelsJudged": judged, "aboveTheBound": above, "worstChromaOverBound": worst,
                             "notReadable": unreadable])
            }
        }
        writeS13Evidence("GB-3-kernels-recorded.json", ["pixels": width * height, "rows": rows,
                                                         "note": "ADR-090.5: recorded, not asserted; Λ read back from the output luminance"] as [String: Any])
    }
}
