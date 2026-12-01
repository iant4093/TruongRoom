import CoreGraphics
import CoreImage
import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@_spi(Testing) @testable import PhotoImaging

/// The sub-floor rules as they were before ADR-086 (S08–S09 operator sheet §0.3: the ratio rule
/// above F, an additive neutral shift at or below it). Kept in the test target only, as the
/// comparison for "bit-identical above the floor" and for the size of the old step.
enum SheetFloorRule {
    static func basicTone(_ curve: BasicToneCurve, _ r: Double, _ g: Double, _ b: Double) -> (r: Double, g: Double, b: Double) {
        let y = BasicToneCurve.luminance(r, g, b)
        guard y > BasicToneCurve.floor else {
            let shift = curve.luminanceMap(BasicToneCurve.floor) - BasicToneCurve.floor
            return (r + shift, g + shift, b + shift)
        }
        let out = curve.luminanceMap(y)
        let ratio = max(out, 0) / y
        let offset = min(out, 0)
        return (r * ratio + offset, g * ratio + offset, b * ratio + offset)
    }

    static func detailBand(_ r: Double, _ g: Double, _ b: Double, delta: Double) -> (r: Double, g: Double, b: Double) {
        let ratio = exp2(delta)
        guard BasicToneCurve.luminance(r, g, b) > BasicToneCurve.floor else {
            let shift = BasicToneCurve.floor * (ratio - 1)
            return (r + shift, g + shift, b + shift)
        }
        return (r * ratio, g * ratio, b * ratio)
    }

    static func sharpen(_ r: Double, _ g: Double, _ b: Double, root j: Double, delta: Double) -> (r: Double, g: Double, b: Double) {
        let y = SharpenOperator.luminance(r, g, b)
        guard y > SharpenOperator.luminanceFloor else {
            let low = SharpenOperator.floorRoot + delta
            let shift = low * low * low - SharpenOperator.luminanceFloor
            return (r + shift, g + shift, b + shift)
        }
        let target = j + delta
        let out = target * target * target
        let ratio = max(out, 0) / y
        let offset = min(out, 0)
        return (r * ratio + offset, g * ratio + offset, b * ratio + offset)
    }

    /// The old `trBasicTone` uniform `p1.y`: the additive floor shift `T(F) − F`.
    static func basicToneShift(_ curve: BasicToneCurve) -> Double { curve.luminanceMap(BasicToneCurve.floor) - BasicToneCurve.floor }
}

/// ADR-086: one continuous luminance-floor rule. basicTone and detailBand use rule G
/// (`Y_c = max(Y, F); t = Λ(Y_c); RGB′ = RGB·max(t, 0)/Y_c + min(t, 0)`), sharpen form L (below
/// the floor the chroma gain is `max(Λ(F), 0)/F` and the luminance stays exactly `(cbrt(Y) + δ)³`).
/// What the rule promises is tested on the Float64 references; the kernels are measured against
/// them at and around the floor in the float32 (export) and half-float (preview) contexts.
/// Since ADR-090.1 sharpen and detailBand also bound their chroma gain (rule A′, ρ = 16,
/// ``PixelChromaBound``; its own tests are `GainBoundTests`): a pixel whose chroma exceeds
/// `16·Y_c` takes `1 + β·(G − 1)` instead of `G`. The straddling pairs below with chroma
/// 1e-3, 4e-4 or 0.30 at `Y ≈ F` are such pixels, so their expected steps and chroma gains are
/// A′'s; the in-band chroma (2e-7, 3e-7) keeps the ADR-086 expectations unchanged.
@Suite("ADR-086: the continuous luminance-floor rule (rule G; form L for sharpen)", .serialized)
struct ADR086FloorRuleTests {
    static let floorY = BasicToneCurve.floor
    static let weights = (r: 0.2627, g: 0.6780, b: 0.0593)

    struct Generator {
        var state: UInt64
        mutating func next() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double(state >> 11) / Double(1 << 53)
        }
    }

    static func curves() throws -> [(name: String, values: BasicToneValues, curve: BasicToneCurve)] {
        try [
            ("identity", BasicToneValues.identity), ("contrast +100", BasicToneValues(contrast: 100, version: 1)),
            ("blacks −5", BasicToneValues(blacks: -5, version: 1)), ("blacks −100", BasicToneValues(blacks: -100, version: 1)),
            ("blacks +100", BasicToneValues(blacks: 100, version: 1)), ("shadows +100, blacks +100", BasicToneValues(shadows: 100, blacks: 100, version: 1)),
            ("contrast −60, whites +40, shadows −100", BasicToneValues(contrast: -60, shadows: -100, whites: 40, version: 1)),
        ].map { ($0.0, $0.1, try BasicToneCurve($0.1)) }
    }

    /// A chroma vector with zero luminance: `(kr, kg, kb)` with `kg` solved from the weights.
    static func chroma(_ kr: Double, _ kb: Double) -> (r: Double, g: Double, b: Double) {
        (kr, -(weights.r * kr + weights.b * kb) / weights.g, kb)
    }

    /// The review's shadow-noise chroma (1e-3), a saturated dark blue (0.30) and a small in-gamut chroma.
    static let chromas = [chroma(1e-3, 7e-4), chroma(0, 0.30), chroma(-2e-7, 3e-7)]

    static func pixel(_ y: Double, _ k: (r: Double, g: Double, b: Double)) -> (r: Double, g: Double, b: Double) { (y + k.r, y + k.g, y + k.b) }

    static func luminance(_ p: (r: Double, g: Double, b: Double)) -> Double { BasicToneCurve.luminance(p.r, p.g, p.b) }

    static func distance(_ a: (r: Double, g: Double, b: Double), _ b: (r: Double, g: Double, b: Double)) -> Double {
        max(abs(a.r - b.r), abs(a.g - b.g), abs(a.b - b.b))
    }

    /// A pair of pixels of one chroma whose luminances straddle F (below ≤ F < above), about 2e-6·F apart.
    static func straddle(_ k: (r: Double, g: Double, b: Double)) throws -> (below: (r: Double, g: Double, b: Double), above: (r: Double, g: Double, b: Double)) {
        let below = pixel(floorY * (1 - 1e-6), k), above = pixel(floorY * (1 + 1e-6), k)
        try #require(luminance(below) <= floorY && luminance(above) > floorY, "the pair straddles F")
        return (below, above)
    }

    // MARK: Rule G on basicTone

    @Test("basicTone, above the floor: bit-identical to the pre-ADR-086 rule on 20,000 random pixels per curve (negative channels included)")
    func basicToneAboveFloorBitIdentical() throws {
        var random = Generator(state: 0xAD86_0001)
        var pixels: [(Double, Double, Double)] = []
        while pixels.count < 20_000 {
            let y = exp2(-20 + 24 * random.next())       // 2⁻²⁰ … 16
            let k = Self.chroma((random.next() - 0.5) * 2 * y * 3, (random.next() - 0.5) * 2 * y * 3)
            let p = Self.pixel(y, k)
            if BasicToneCurve.luminance(p.r, p.g, p.b) > Self.floorY { pixels.append(p) }
        }
        for (name, _, curve) in try Self.curves() {
            var differing = 0
            for p in pixels where curve.apply(p.0, p.1, p.2) != SheetFloorRule.basicTone(curve, p.0, p.1, p.2) { differing += 1 }
            #expect(differing == 0, "\(name): \(differing) pixels differ above the floor")
        }
    }

    @Test("basicTone, continuity at Y = F: a coloured pair straddling F differs by no more than the two smooth sides allow; the old rule stepped by (g − 1)(c − F)")
    func basicToneContinuity() throws {
        for (name, _, curve) in try Self.curves() {
            let atFloor = curve.luminanceMap(Self.floorY)
            let gain = max(atFloor, 0) / Self.floorY
            // T′(F) from the map itself, one-sided above F.
            let slope = abs(curve.luminanceMap(Self.floorY * (1 + 1e-6)) - atFloor) / (Self.floorY * 1e-6)
            for k in Self.chromas {
                let pair = try Self.straddle(k)
                let step = Self.distance(curve.apply(pair.below.r, pair.below.g, pair.below.b), curve.apply(pair.above.r, pair.above.g, pair.above.b))
                // With the chroma k = c − Y fixed, a channel is g·(Y + k) + min(T(F), 0) below (slope g) and
                // (Y + k)·max(T, 0)/Y + min(T, 0) above (slope at most T′·(1 + |k|/F) + |k|·g/F). One per cent
                // and a few ulps of the output for rounding.
                let kMax = max(abs(k.r), abs(k.g), abs(k.b))
                let dy = Self.luminance(pair.above) - Self.luminance(pair.below)
                let bound = dy * (slope * (1 + kMax / Self.floorY) + kMax * gain / Self.floorY + gain) * 1.01
                    + 16 * (gain * kMax + abs(atFloor)).ulp
                #expect(step <= bound, "\(name), chroma \(kMax): step \(step), bound \(bound)")
                // The rule it replaces: the step is (g − 1)·(c − F) on the channel with the largest chroma.
                let old = Self.distance(SheetFloorRule.basicTone(curve, pair.below.r, pair.below.g, pair.below.b),
                                        SheetFloorRule.basicTone(curve, pair.above.r, pair.above.g, pair.above.b))
                if abs(gain - 1) * kMax > 100 * bound {
                    #expect(old > bound && abs(old - abs(gain - 1) * kMax) <= 0.01 * abs(gain - 1) * kMax + bound, "\(name): old step \(old)")
                }
            }
        }
        // The ADR's example: Blacks −5 (g = 0), dark blue 0.30: the old rule stepped by the whole chroma.
        let crush = try BasicToneCurve(BasicToneValues(blacks: -5, version: 1))
        let blue = try Self.straddle(Self.chroma(0, 0.30))
        let oldStep = Self.distance(SheetFloorRule.basicTone(crush, blue.below.r, blue.below.g, blue.below.b),
                                    SheetFloorRule.basicTone(crush, blue.above.r, blue.above.g, blue.above.b))
        let newStep = Self.distance(crush.apply(blue.below.r, blue.below.g, blue.below.b), crush.apply(blue.above.r, blue.above.g, blue.above.b))
        #expect(abs(oldStep - 0.30) < 1e-3 && newStep < 1e-9, "old \(oldStep), new \(newStep)")
    }

    @Test("basicTone, at or below the floor: neutrals stay neutral; black stays exactly 0 when T(F) ≥ 0 and is the neutral T(F) otherwise; a negative luminance keeps its sign")
    func basicTonePromises() throws {
        for (name, _, curve) in try Self.curves() {
            let atFloor = curve.luminanceMap(Self.floorY)
            let gain = max(atFloor, 0) / Self.floorY, neutral = min(atFloor, 0)
            for y in [-1e-3, -1e-7, 0, 1e-9, 5e-7, Self.floorY] {
                let out = curve.apply(y, y, y)
                #expect(out.r == out.g && out.g == out.b, "\(name): gray \(y) → \(out)")
                #expect(abs(out.r - (y * gain + neutral)) <= 4 * abs(y * gain + neutral).ulp, "\(name): gray \(y)")
            }
            let black = curve.apply(0, 0, 0)
            if atFloor >= 0 {
                #expect(black == (0, 0, 0), "\(name): black \(black)")
            } else {
                #expect(black == (atFloor, atFloor, atFloor), "\(name): black is the neutral T(F)")
            }
            // A negative luminance: scaled by the gain when it is positive (the sign is kept), the neutral
            // T(F) ≤ 0 when the floor is crushed.
            let negative = curve.apply(-0.01, 0.002, 0.001)
            let y = BasicToneCurve.luminance(negative.r, negative.g, negative.b)
            let expected = BasicToneCurve.luminance(-0.01, 0.002, 0.001) * gain + neutral
            #expect(y <= 0 && abs(y - expected) <= 1e-12 * max(abs(expected), 1e-6), "\(name): Y′ \(y), rule \(expected)")
            if gain > 0 { #expect(y < 0, "\(name): the sign of a negative luminance is kept") }
            // Monotone in Y below the floor for a fixed chroma (rule L made basicTone a constant there).
            let k = Self.chromas[0]
            let lower = curve.apply(-2e-3 + k.r, -2e-3 + k.g, -2e-3 + k.b), upper = curve.apply(-1e-3 + k.r, -1e-3 + k.g, -1e-3 + k.b)
            #expect(Self.luminance(lower) <= Self.luminance(upper), "\(name): monotone below the floor")
        }
    }

    // MARK: Rule G on detailBand

    @Test("detailBand: bit-identical above the floor; at or below it the gain of the floor (continuous, neutral, black 0, sign kept); out-of-band chroma continuous under A′")
    func detailBandRule() throws {
        var random = Generator(state: 0xAD86_0014)
        var differing = 0
        for _ in 0..<20_000 {
            let y = exp2(-19.99 + 24 * random.next())
            let k = Self.chroma((random.next() - 0.5) * 6 * y, (random.next() - 0.5) * 6 * y)
            let p = Self.pixel(y, k), delta = (random.next() - 0.5) * 8
            guard Self.luminance(p) > Self.floorY else { continue }
            if DetailBandOperator.changed(p.r, p.g, p.b, delta: delta) != SheetFloorRule.detailBand(p.r, p.g, p.b, delta: delta) { differing += 1 }
        }
        #expect(differing == 0, "\(differing) pixels differ above the floor")
        for delta in [0.25, 3.0, -8.0] {
            let gain = exp2(delta)
            for k in Self.chromas {
                let pair = try Self.straddle(k)
                let step = Self.distance(DetailBandOperator.changed(pair.below.r, pair.below.g, pair.below.b, delta: delta),
                                         DetailBandOperator.changed(pair.above.r, pair.above.g, pair.above.b, delta: delta))
                // In band (m ≤ 16·F) both sides are RGB·2^ΔL: the pair differs by its own distance times the gain.
                // Out of band (ADR-090.1, A′) a channel is 2^ΔL·Y + k + 16·(k/m)·(2^ΔL − 1)·Y_c with the chroma k
                // fixed: slope at most 2^ΔL + 16·|2^ΔL − 1| (Y_c = F below the floor, Y above it).
                let kMax = max(abs(k.r), abs(k.g), abs(k.b))
                let slope = kMax > PixelChromaBound.rho * Self.floorY ? gain + PixelChromaBound.rho * abs(gain - 1) : gain
                let bound = Self.distance(pair.below, pair.above) * slope * 1.01 + 4 * (max(gain, 1) * 0.31).ulp
                #expect(step <= bound, "ΔL \(delta): step \(step), bound \(bound)")
                let old = Self.distance(SheetFloorRule.detailBand(pair.below.r, pair.below.g, pair.below.b, delta: delta),
                                        SheetFloorRule.detailBand(pair.above.r, pair.above.g, pair.above.b, delta: delta))
                if abs(gain - 1) * kMax > 100 * bound { #expect(old > bound, "ΔL \(delta): the old step \(old)") }
            }
            #expect(DetailBandOperator.changed(0, 0, 0, delta: delta) == (0, 0, 0), "black stays exactly 0")
            let gray = DetailBandOperator.changed(4e-7, 4e-7, 4e-7, delta: delta)
            #expect(gray.r == gray.g && gray.g == gray.b)
            let negative = DetailBandOperator.changed(-0.01, 0.002, 0.001, delta: delta)
            #expect(BasicToneCurve.luminance(negative.r, negative.g, negative.b) < 0, "the sign of a negative luminance is kept")
        }
    }

    // MARK: Form L on sharpen

    @Test("sharpen (form L): bit-identical above the floor; below it the chroma takes the gain of the floor (A′'s 1 + β(G − 1) when out of band) and the luminance is exactly (cbrt(Y) + δ)³; continuous at Y = F; neutrals stay neutral")
    func sharpenRule() throws {
        var random = Generator(state: 0xAD86_0013)
        var differing = 0
        for _ in 0..<20_000 {
            let y = exp2(-19.99 + 24 * random.next())
            let k = Self.chroma((random.next() - 0.5) * 6 * y, (random.next() - 0.5) * 6 * y)
            let p = Self.pixel(y, k), delta = (random.next() - 0.5) * 0.3
            let luminance = SharpenOperator.luminance(p.r, p.g, p.b)
            guard luminance > SharpenOperator.luminanceFloor else { continue }
            let j = cbrt(luminance)
            if SharpenOperator.changed(p.r, p.g, p.b, root: j, delta: delta) != SheetFloorRule.sharpen(p.r, p.g, p.b, root: j, delta: delta) { differing += 1 }
        }
        #expect(differing == 0, "\(differing) pixels differ above the floor")

        let floorRoot = SharpenOperator.floorRoot
        func changed(_ p: (r: Double, g: Double, b: Double), _ delta: Double) -> (r: Double, g: Double, b: Double) {
            SharpenOperator.changed(p.r, p.g, p.b, root: cbrt(SharpenOperator.luminance(p.r, p.g, p.b)), delta: delta)
        }
        for delta in [0.05, 0.01, -0.004, -0.02] {
            let atFloor = pow(floorRoot + delta, 3)
            let gain = max(atFloor, 0) / Self.floorY
            for k in [Self.chroma(4e-4, -3e-4), Self.chroma(-2e-7, 3e-7)] {
                let pair = try Self.straddle(k)
                let step = Self.distance(changed(pair.below, delta), changed(pair.above, delta))
                // Λ′(F) = (1 + δ/cbrt(F))². In band (m ≤ 16·F): below k·g + Λ(Y) (slope Λ′), above
                // (Y + k)·max(Λ, 0)/Y + min(Λ, 0) (slope at most Λ′·(1 + |k|/F) + |k|·g/F). Out of band (ADR-090.1,
                // A′): a channel is Λ(Y) + k + 16·(k/m)·(max(Λ(Y_c), 0) − Y_c), slope at most Λ′ + 16·(Λ′ + 1).
                // One per cent and a few ulps for rounding.
                let kMax = max(abs(k.r), abs(k.g), abs(k.b))
                let outOfBand = kMax > PixelChromaBound.rho * Self.floorY
                let derivative = pow(1 + delta / floorRoot, 2)
                let slope = outOfBand ? derivative + PixelChromaBound.rho * (derivative + 1)
                    : derivative * (1 + kMax / Self.floorY) + kMax * gain / Self.floorY
                let dy = Self.luminance(pair.above) - Self.luminance(pair.below)
                let bound = dy * slope * 1.01 + 16 * (max(gain, 1) * kMax + abs(atFloor)).ulp
                #expect(step <= bound, "δ \(delta), chroma \(kMax): step \(step), bound \(bound)")
                let old = Self.distance(SheetFloorRule.sharpen(pair.below.r, pair.below.g, pair.below.b, root: cbrt(Self.luminance(pair.below)), delta: delta),
                                        SheetFloorRule.sharpen(pair.above.r, pair.above.g, pair.above.b, root: cbrt(Self.luminance(pair.above)), delta: delta))
                if abs(gain - 1) * kMax > 100 * bound { #expect(old > bound, "δ \(delta): the old step \(old)") }
                // Below the floor the luminance is exactly Λ(Y) and the chroma is scaled by the gain of the floor g
                // (in band), or by A′'s 1 + β·(g − 1), β = 16·F/m (out of band; Y_c = F here).
                for y in [-3e-7, 0, 4e-7] {
                    let input = Self.pixel(y, k)
                    let inputY = SharpenOperator.luminance(input.r, input.g, input.b)
                    let out = changed(input, delta)
                    let outY = SharpenOperator.luminance(out.r, out.g, out.b)
                    let wanted = pow(cbrt(inputY) + delta, 3)
                    let m = max(abs(input.r - inputY), abs(input.g - inputY), abs(input.b - inputY))
                    let chromaGain = outOfBand ? 1 + PixelChromaBound.rho * Self.floorY / m * (gain - 1) : gain
                    #expect(abs(outY - wanted) <= 1e-12 * max(abs(wanted), gain * kMax) + 1e-18, "δ \(delta), Y \(y): Y′ \(outY), Λ(Y) \(wanted)")
                    #expect(abs((out.r - outY) - chromaGain * (input.r - inputY)) <= 1e-12 * max(chromaGain * kMax, 1e-12),
                            "δ \(delta), Y \(y): the chroma takes the gain \(chromaGain)")
                }
            }
            let gray = changed((3e-7, 3e-7, 3e-7), delta)
            #expect(abs(gray.r - gray.g) <= 4 * abs(gray.g).ulp && abs(gray.g - gray.b) <= 4 * abs(gray.g).ulp, "δ \(delta): a neutral stays neutral: \(gray)")
        }
        // δ = 0 changes nothing below the floor either (to rounding: the gain is cbrt(F)³/F).
        let same = changed((-0.01, 0.002, 0.001), 0)
        #expect(abs(same.r + 0.01) < 1e-15 && abs(same.g - 0.002) < 1e-15 && abs(same.b - 0.001) < 1e-15)
    }

    // MARK: The kernels at and around the floor (float32 export context and half-float preview context)

    /// 512 pixels with luminance within ±10 % of F (chroma from none to 3.5e-3, the bound E-T0 recorded for
    /// sub-floor provider pixels), then black, the negative-luminance test pixel, a sub-floor gray and a
    /// negative gray.
    static func floorBandPixels() -> [Float] {
        var random = Generator(state: 0xAD86_F100)
        var rgba: [Float] = []
        for index in 0..<512 {
            let y = floorY * (0.9 + 0.2 * random.next())
            let size = [0, 1e-7, 1e-5, 1e-3, 3.5e-3][index % 5]
            let k = chroma((random.next() - 0.5) * 2 * size, (random.next() - 0.5) * 2 * size)
            rgba += [Float(y + k.r), Float(y + k.g), Float(y + k.b), 1]
        }
        rgba += [0, 0, 0, 1, -0.01, 0.002, 0.001, 1, 5e-7, 5e-7, 5e-7, 1, -2e-4, -2e-4, -2e-4, 1]
        return rgba
    }

    static let parentMetallib: URL? = ProcessInfo.processInfo.environment["TR_ADR086_PARENT_METALLIB"].flatMap {
        $0.isEmpty ? nil : URL(fileURLWithPath: $0)
    }

    static func vector(_ values: [Float]) -> CIVector {
        CIVector(x: CGFloat(values[0]), y: CGFloat(values[1]), z: CGFloat(values[2]), w: CGFloat(values[3]))
    }

    static func renderHalfGraph(_ image: CIImage, width: Int, height: Int = 1) async throws -> [Float] {
        let texture = try S04ExposureAndKernelTests.renderContext.makeSurfaceTexture(width: width, height: height)
        _ = try await S04ExposureAndKernelTests.renderContext.renderGraph(
            image, from: CGRect(x: 0, y: 0, width: width, height: height), into: texture, colorSpace: WorkingSpaces.linearRec2020, clamped: false
        )
        return readTexture(texture).map { Float($0) }
    }

    @Test("trBasicTone at and around the floor: float32 and half-float against the reference (T-PREC's bounds), and preview against export on pixels within ±10 % of F",
          .enabled(if: photoImagingMetallib != nil))
    func basicToneKernelAroundFloor() async throws {
        let url = try #require(photoImagingMetallib)
        let kernels = try PhotoImagingKernels(metallibURL: url)
        let parent = try Self.parentMetallib.map { try CIColorKernel(functionName: "trBasicTone", fromMetalLibraryData: Data(contentsOf: $0)) }
        if parent != nil { recordGatedRun("ADR086-parent-basicTone") }  // B1-A review item 13
        let input = Self.floorBandPixels()
        let half = input.map { Float(Float16($0)) }
        let width = input.count / 4
        let floatImage = Pixels.image(input, width: width, colorSpace: WorkingSpaces.linearRec2020)
        let halfImage = Pixels.halfImage(input, width: width, colorSpace: WorkingSpaces.linearRec2020)
        let relative = exp2(1e-3) - 1       // T-PREC's 1e-3 EV as a relative bound
        var rows: [[String: Any]] = []
        for (name, tone, curve) in try Self.curves() {
            let values = DevelopValues(basicTone: tone)
            let exported = Pixels.renderFloat(try DevelopGraph.apply(values, to: floatImage, kernels: kernels),
                                              context: S04ExposureAndKernelTests.floatContext, width: width, colorSpace: WorkingSpaces.linearRec2020)
            let preview = try await Self.renderHalfGraph(try DevelopGraph.apply(values, to: halfImage, kernels: kernels), width: width)
            var worstFloat = 0.0, worstFloatOverBound = 0.0, worstHalfOverBound = 0.0, worstPreviewExport = 0.0, sides = 0
            for pixel in 0..<width {
                let index = pixel * 4
                let cpu = curve.apply(Double(input[index]), Double(input[index + 1]), Double(input[index + 2]))
                let cpuHalf = curve.apply(Double(half[index]), Double(half[index + 1]), Double(half[index + 2]))
                let yFloat = BasicToneCurve.luminance(Double(input[index]), Double(input[index + 1]), Double(input[index + 2]))
                let yHalf = BasicToneCurve.luminance(Double(half[index]), Double(half[index + 1]), Double(half[index + 2]))
                if pixel < 512, (yFloat > Self.floorY) != (yHalf > Self.floorY) { sides += 1 }
                for (channel, expected) in [cpu.r, cpu.g, cpu.b].enumerated() {
                    // float32: the relative bound, and the absolute near-zero bound (2e-6), both T-PREC's.
                    let error = abs(Double(exported[index + channel]) - expected)
                    let bound = abs(expected) * relative + 2e-6
                    worstFloat = max(worstFloat, error)
                    worstFloatOverBound = max(worstFloatOverBound, error / bound)
                    #expect(error <= bound, "\(name) float32 pixel \(pixel) channel \(channel): \(exported[index + channel]) vs \(expected)")
                    if pixel < 512 { worstPreviewExport = max(worstPreviewExport, abs(Double(preview[index + channel]) - Double(exported[index + channel]))) }
                }
                for (channel, expected) in [cpuHalf.r, cpuHalf.g, cpuHalf.b].enumerated() {
                    // half float: T-PREC's half bound (relative, one half ulp of the stored value, 2e-6).
                    let error = abs(Double(preview[index + channel]) - expected)
                    let bound = abs(expected) * relative + Double(Float(Float16(Float(expected)).ulp)) + 2e-6
                    worstHalfOverBound = max(worstHalfOverBound, error / bound)
                    #expect(error <= bound, "\(name) half pixel \(pixel) channel \(channel): \(preview[index + channel]) vs \(expected)")
                }
            }
            var row: [String: Any] = ["curve": name, "gainAtFloor": max(curve.luminanceMap(Self.floorY), 0) / Self.floorY,
                                      "float32WorstAbsolute": worstFloat, "float32WorstErrorOverBound": worstFloatOverBound,
                                      "halfWorstErrorOverBound": worstHalfOverBound, "previewVersusExportWorst": worstPreviewExport,
                                      "pixelsOnDifferentSidesOfF": sides]
            if let parent {
                // The parent commit's kernel with its own uniforms (p1.y = T(F) − F): the same measurement before the change.
                let parameters = curve.kernelParameters(exposureScale: 1)
                var p1 = parameters.p1
                p1[1] = Float(SheetFloorRule.basicToneShift(curve))
                func old(_ image: CIImage) throws -> CIImage {
                    try #require(parent.apply(extent: image.extent, arguments: [image, Self.vector(parameters.p0), Self.vector(p1)]))
                }
                let oldExported = Pixels.renderFloat(try old(floatImage), context: S04ExposureAndKernelTests.floatContext, width: width,
                                                     colorSpace: WorkingSpaces.linearRec2020)
                let oldPreview = try await Self.renderHalfGraph(try old(halfImage), width: width)
                var worstOld = 0.0
                for index in 0..<(512 * 4) where index % 4 != 3 { worstOld = max(worstOld, abs(Double(oldPreview[index]) - Double(oldExported[index]))) }
                row["previewVersusExportWorstBefore"] = worstOld
            }
            rows.append(row)
        }
        writeS09Evidence("ADR-086-basicTone-kernel-around-floor.json", [
            "pixels": "512 with Y within ±10 % of F (chroma 0 … 3.5e-3), black, (−0.01, 0.002, 0.001), a sub-floor gray, a negative gray",
            "parentKernel": Self.parentMetallib?.lastPathComponent ?? "not run (TR_ADR086_PARENT_METALLIB not set)", "rows": rows,
        ])
    }

    /// A 48 × 32 image whose luminances lie within ±10 % of F with chroma up to 3.5e-3 (three values per pixel).
    static func floorBandImage(width: Int = 48, height: Int = 32) -> [Double] {
        var random = Generator(state: 0xAD86_F200)
        var rgb: [Double] = []
        for index in 0..<(width * height) {
            let y = floorY * (0.9 + 0.2 * random.next())
            let size = [1e-6, 1e-4, 3.5e-3][index % 3]
            let k = chroma((random.next() - 0.5) * 2 * size, (random.next() - 0.5) * 2 * size)
            rgb += [Double(Float(y + k.r)), Double(Float(y + k.g)), Double(Float(y + k.b))]
        }
        return rgb
    }

    @Test("trDetailSharpen and trDetailBandApply around the floor: float32 against the reference, and preview against export (GB-4: sharpen ≤ 2e-5, Texture +60 ≤ 1e-5; the parent kernel measured too when given)",
          .enabled(if: photoImagingMetallib != nil))
    func localKernelsAroundFloor() throws {
        let url = try #require(photoImagingMetallib)
        let width = 48, height = 32
        let rgb = Self.floorBandImage(width: width, height: height)
        let rgba = S13Image.rgba(rgb)
        let floatImage = Pixels.image(rgba, width: width, colorSpace: WorkingSpaces.linearRec2020)
        let halfImage = Pixels.halfImage(rgba, width: width, colorSpace: WorkingSpaces.linearRec2020)
        let halfRGB = rgb.map { Double(Float(Float16(Float($0)))) }
        let context = S04ExposureAndKernelTests.renderContext
        let sharpen = try SharpenValues(amount: 100, radiusTenths: 10, detail: 25, masking: 0)
        let band = try DetailBandValues(texture: 60, clarity: 0, version: 1)
        let frame = DetailBandOperator.Placement(frameWidth: width, frameHeight: height)
        let sharpenCPU = SharpenOperator(sharpen, scale: 1).apply(rgb: rgb, width: width, height: height).rgb
        let bandCPU = DetailBandOperator(band, renderLongEdge: width).apply(rgb: rgb, width: width, height: height, clarity: nil, placement: frame).rgb
        var sides = 0
        for pixel in 0..<(width * height) {
            let above = BasicToneCurve.luminance(rgb[pixel * 3], rgb[pixel * 3 + 1], rgb[pixel * 3 + 2]) > Self.floorY
            let aboveHalf = BasicToneCurve.luminance(halfRGB[pixel * 3], halfRGB[pixel * 3 + 1], halfRGB[pixel * 3 + 2]) > Self.floorY
            if above != aboveHalf { sides += 1 }
        }
        var report: [String: Any] = ["image": "48 × 32, Y within ±10 % of F, chroma up to 3.5e-3", "pixelsOnDifferentSidesOfFInHalf": sides]
        func measure(_ library: URL, _ label: String) throws {
            let kernels = try PhotoImagingKernels(metallibURL: library)
            let sharpenGraph: (CIImage) throws -> CIImage = { image in
                try DevelopGraph.applySharpen(sharpen, to: image, local: S13DetailOperatorTests.local(image, threshold: nil), kernels: kernels)
            }
            let bandGraph: (CIImage) throws -> CIImage = { image in
                try DevelopGraph.applyDetailBand(band, exposure: .zero, to: image,
                                                 local: S14DetailBandOperatorTests.local(image, clarity: nil, frame: frame), kernels: kernels)
            }
            let cases: [(String, [Double], (CIImage) throws -> CIImage)] = [("sharpen 100/1.0/25/0", sharpenCPU, sharpenGraph),
                                                                             ("texture +60", bandCPU, bandGraph)]
            for (name, cpu, graph) in cases {
                let exported = Pixels.renderFloat(try graph(floatImage), context: context.exportGraphContext, width: width, height: height,
                                                  colorSpace: WorkingSpaces.linearRec2020)
                let preview = Pixels.renderHalf(try graph(halfImage), context: context.graphContext, width: width, height: height,
                                                colorSpace: WorkingSpaces.linearRec2020).map { Float($0) }
                var worstReference = 0.0, worstPreviewExport = 0.0, largest = 0.0
                for pixel in 0..<(width * height) {
                    for channel in 0..<3 {
                        worstReference = max(worstReference, abs(Double(exported[pixel * 4 + channel]) - cpu[pixel * 3 + channel]))
                        worstPreviewExport = max(worstPreviewExport, abs(Double(preview[pixel * 4 + channel]) - Double(exported[pixel * 4 + channel])))
                        largest = max(largest, abs(cpu[pixel * 3 + channel]))
                    }
                }
                report["\(label): \(name)"] = ["float32VersusReferenceWorst": worstReference, "previewVersusExportWorst": worstPreviewExport,
                                               "largestReferenceChannel": largest]
                if label == "after" {
                    // The float32 kernel follows the new reference: T-PREC's relative bound on the largest channel
                    // of this image plus its absolute near-zero bound (the pixels sit at the floor).
                    #expect(worstReference <= largest * (exp2(1e-3) - 1) + 2e-6, "\(name): \(worstReference) against the reference (largest channel \(largest))")
                    // GB-4 (ADR-090.1; gain-bound design §5, fixed before any result): preview against export at the floor
                    // band. A miss alone does not block A′: it is recorded as the declared preview approximation and
                    // reported to the orchestrator; the line itself is never raised.
                    let line = name.hasPrefix("sharpen") ? 2e-5 : 1e-5
                    #expect(worstPreviewExport <= line, "GB-4 \(name): preview against export \(worstPreviewExport), line \(line)")
                }
            }
        }
        try measure(url, "after")
        if let parent = Self.parentMetallib {
            try measure(parent, "before (parent kernel; the reference is the new rule)")
            recordGatedRun("ADR086-parent-local-kernels")  // B1-A review item 13
        }
        writeS09Evidence("ADR-086-local-kernels-around-floor.json", report)
    }
}
