import CoreImage
import Foundation
@_spi(Testing) import PhotoDomain
import Testing
@_spi(Testing) @testable import PhotoImaging

/// ADR-144 packet P3 (PLAN §8.1) on the GPU for `basicTone` v2: A-U2 (`trBasicToneT10` vs the golden within 1e-3 EV
/// per channel, relative (2^0.001 − 1) where the reference ≤ 0, in the export and the Develop contexts), A-U5
/// (version 2 at W = B = 0 byte-identical to version 1 with the same H/S/C, exposure fused or not), A-U6's GPU part
/// (ramp monotone, F-ID, finite on extremes), the Whites anchor's route (one anchor for every tile; refused when
/// missing), and the Option/Alt Whites/Blacks clipping views reading the version-2 graph output.
@Suite("ADR-144 P3: basicTone v2 GPU (A-U2, A-U5, A-U6, tiles, clipping views)", .serialized)
struct ADR144BasicToneGPUTests {
    static let evBound = 1e-3
    static let relativeBound = exp2(0.001) - 1

    static func kernels() throws -> PhotoImagingKernels {
        try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib))
    }

    static var renderContext: MetalRenderContext { S04ExposureAndKernelTests.renderContext }
    static var contexts: [(String, CIContext)] {
        [("export", renderContext.exportGraphContext), ("develop", renderContext.graphContext)]
    }

    static func rgba(_ pixels: [SIMD3<Float>]) -> [Float] {
        pixels.flatMap { [$0.x, $0.y, $0.z, 1] }
    }

    static func render(_ image: CIImage, _ context: CIContext, width: Int, height: Int = 1) -> [Float] {
        Pixels.renderFloat(image, context: context, width: width, height: height, colorSpace: WorkingSpaces.linearRec2020)
    }

    /// |log2 out − log2 ref| for ref > 0 (∞ when out ≤ 0), else |out − ref| / |ref| in units of (2^0.001 − 1).
    static func error(_ out: Float, _ ref: Float) -> Double {
        let o = Double(out), r = Double(ref)
        if r > 0 { return o > 0 ? abs(log2(o / r)) : .infinity }
        if r == 0 { return o == 0 ? 0 : .infinity }
        return abs(o - r) / abs(r) / relativeBound * evBound
    }

    static let identity3: [[Float]] = [[1, 0, 0], [0, 1, 0], [0, 0, 1]]

    @Test("The library's trBasicToneT10 loads at rgbHandoffFormat; the offset image puts the Whites row at y 1.5 and Blacks at 0.5",
          .enabled(if: photoImagingMetallib != nil))
    func kernelAndTable() throws {
        #expect(try Self.kernels().basicToneT10 != nil)
        let p = BasicToneT10.kernelParameters(whites: 37, blacks: -61, anchor: -0.2)
        let table = BasicToneT10.offsetImage(p)
        #expect(table.extent == CGRect(x: 0, y: 0, width: 220, height: 2))
        // The row at y in [1, 2) (sampled at 1.5) is the Whites table, the row at [0, 1) the Blacks table; hi + lo is exact.
        for (y, offsets) in [(1, p.whitesOffsets), (0, p.blacksOffsets)] {
            let row = table.cropped(to: CGRect(x: 0, y: y, width: 220, height: 1)).transformed(by: CGAffineTransform(translationX: 0, y: CGFloat(-y)))
            let texels = Pixels.renderFloat(row, context: S04ExposureAndKernelTests.floatContext, width: 220, colorSpace: nil)
            var mismatches = 0
            for index in 0..<220 {
                let value: Float = texels[index * 4] + texels[index * 4 + 1]
                if value != offsets[index] { mismatches += 1 }
            }
            #expect(mismatches == 0, "row y \(y)")
        }
        #expect(BasicToneT10.whitesRowY == 1.5 && BasicToneT10.blacksRowY == 0.5)
    }

    @Test("A-U2 (P-G GPU): trBasicToneT10 on every golden case within 1e-3 EV per channel (relative 2^0.001 - 1 where ref <= 0), export and Develop contexts",
          .enabled(if: photoImagingMetallib != nil))
    func goldens() throws {
        let kernels = try Self.kernels()
        let kernel = try #require(kernels.basicToneT10)
        let golden = try T10Golden.load()
        var report: [[String: Any]] = []
        var worst: [String: Double] = [:]
        for (contextName, context) in Self.contexts {
            var contextWorst = 0.0
            for item in golden.allCases() {
                var p = BasicToneT10.kernelParameters(whites: item.control == .whites ? item.amount : 0,
                                                      blacks: item.control == .blacks ? item.amount : 0, anchor: item.anchor)
                // The golden is in linear ProPhoto: the kernel's domain matrices set to identity (the conversion is
                // checked separately against the Float64 stage).
                p.toProPhoto = Self.identity3
                p.fromProPhoto = Self.identity3
                let width = item.pixels.count
                let image = Pixels.image(Self.rgba(item.pixels), width: width, colorSpace: WorkingSpaces.linearRec2020)
                let output = Self.render(try DevelopGraph.applyBasicToneT10Kernel(p, to: image, kernel: kernel), context, width: width)
                var caseWorst = 0.0, worstAt = ""
                for (index, want) in item.output.enumerated() {
                    for c in 0..<3 {
                        let e = Self.error(output[index * 4 + c], want[c])
                        if e > caseWorst { caseWorst = e; worstAt = "pixel \(item.pixels[index]) channel \(c): \(output[index * 4 + c]) vs \(want[c])" }
                    }
                    #expect(output[index * 4 + 3] == 1)
                }
                #expect(caseWorst <= Self.evBound, "\(contextName) \(item.name): \(caseWorst) EV at \(worstAt)")
                contextWorst = max(contextWorst, caseWorst)
                report.append(["context": contextName, "case": item.name, "worstEV": caseWorst])
            }
            worst[contextName] = contextWorst
            print("A-U2 T10 GPU \(contextName): \(golden.allCases().count) cases, worst \(contextWorst) EV")
        }
        writeADR144P3Evidence("A-U2-gpu-goldens.json", ["cases": report, "worstEV": worst, "boundEV": Self.evBound])
    }

    /// Random linear Rec.2020 colours whose ProPhoto image is positive, plus neutrals and brights.
    static func colours(count: Int, seed: UInt64) -> [SIMD3<Float>] {
        var generator = ADR144P3Random(seed)
        var result: [SIMD3<Float>] = []
        while result.count < count {
            let scale = exp2(-14 + 18 * generator.unit())
            let pp = SIMD3(scale * (0.05 + generator.unit()), scale * (0.05 + generator.unit()), scale * (0.05 + generator.unit()))
            let rgb = BasicToneT10.apply(BasicToneT10.proPhotoToRec2020, pp)
            result.append(SIMD3(Float(rgb.x), Float(rgb.y), Float(rgb.z)))
        }
        return result
    }

    @Test("A-U2 (executor, Rec.2020): applyBasicToneV2's T10 vs the Float64 stage within 1e-3 EV on the channels >= 1e-3 of the pixel's largest, export and Develop",
          .enabled(if: photoImagingMetallib != nil))
    func executorParity() throws {
        let kernels = try Self.kernels()
        let pixels = Self.colours(count: 4096, seed: 0xADE1_4452)
        let width = 64
        let image = Pixels.image(Self.rgba(pixels), width: width, colorSpace: WorkingSpaces.linearRec2020)
        var report: [[String: Any]] = []
        try ProcessBump2.$testOverride.withValue(true) {
            for (w, b, a) in [(100, 0, -0.2), (-100, 0, 1.0), (30, 0, -2.0), (0, -100, 0.0), (0, 100, 0.0), (0, -25, 0.0), (60, -40, -0.5), (-75, 75, 0.3)] {
                let tone = try BasicToneValues(whites: w, blacks: b, version: 2)
                let anchor = WhitesAnchor(value: a, exposureHundredths: 0, highlights: 0, shadows: 0, contrast: 0, blockCount: 1)
                let local = LocalFilterContext(frame: LocalFilterFrame(scale: 1, extent: image.extent), whitesAnchor: anchor)
                let staged = try DevelopGraph.applyBasicToneV2(tone, exposure: .zero, to: image, local: local, kernels: kernels)
                for (contextName, context) in Self.contexts {
                    let output = Self.render(staged, context, width: width, height: pixels.count / width)
                    var worst = 0.0, worstSmall = 0.0
                    for (index, pixel) in pixels.enumerated() {
                        let want = BasicToneT10.stage(SIMD3(Double(pixel.x), Double(pixel.y), Double(pixel.z)), whites: w, blacks: b, anchor: a)
                        let largest = max(abs(want.x), abs(want.y), abs(want.z))
                        for c in 0..<3 {
                            let e = Self.error(output[index * 4 + c], Float(want[c]))
                            if abs(want[c]) >= 1e-3 * largest { worst = max(worst, e) } else { worstSmall = max(worstSmall, e) }
                        }
                    }
                    #expect(worst <= Self.evBound, "\(contextName) W\(w) B\(b): \(worst) EV")
                    report.append(["context": contextName, "whites": w, "blacks": b, "anchor": a, "worstEV": worst,
                                   "worstSmallChannelsEV_reportOnly": worstSmall.isFinite ? worstSmall : -1])
                }
            }
        }
        writeADR144P3Evidence("A-U2-executor-rec2020.json", ["settings": report])
    }

    // MARK: A-U5

    static func randomImage(width: Int, height: Int, seed: UInt64) -> (CIImage, [Float]) {
        var generator = ADR144P3Random(seed)
        var rgba = [Float](repeating: 1, count: width * height * 4)
        for pixel in 0..<(width * height) {
            let scale = exp2(-10 + 11 * generator.unit())
            for c in 0..<3 { rgba[pixel * 4 + c] = Float(scale * (generator.unit() * 1.1 - 0.05)) }
            rgba[pixel * 4 + 3] = Float(pixel % 5) / 4
        }
        return (Pixels.image(rgba, width: width, colorSpace: WorkingSpaces.linearRec2020), rgba)
    }

    @Test("A-U5: v2 with W = B = 0 renders byte-identically to v1 with the same H/S/C (graph level, exposure fused and not, export and Develop); identity has no node",
          .enabled(if: photoImagingMetallib != nil))
    func identityToV1() throws {
        let kernels = try Self.kernels()
        let (image, _) = Self.randomImage(width: 96, height: 64, seed: 0xADE1_4455)
        try ProcessBump2.$testOverride.withValue(true) {
            for (h, s, c) in [(-40, 30, 20), (0, 0, 55), (100, -100, -100), (12, 0, 0)] {
                for exposure in [ExposureValue.zero, .clamping(hundredths: 137), .clamping(hundredths: -260)] {
                    let v1 = DevelopValues(exposure: exposure, basicTone: try BasicToneValues(contrast: c, highlights: h, shadows: s, version: 1))
                    let v2 = DevelopValues(exposure: exposure, basicTone: try BasicToneValues(contrast: c, highlights: h, shadows: s, version: 2))
                    #expect(v2.basicTone.version == 2)
                    let out1 = try DevelopGraph.apply(v1, to: image, kernels: kernels)
                    let out2 = try DevelopGraph.apply(v2, to: image, kernels: kernels)
                    for (name, context) in Self.contexts {
                        let a = Self.render(out1, context, width: 96, height: 64), b = Self.render(out2, context, width: 96, height: 64)
                        #expect(zip(a, b).allSatisfy { $0.bitPattern == $1.bitPattern }, "\(name) H\(h) S\(s) C\(c) EV\(exposure.hundredths)")
                    }
                }
            }
            // Not fused (a node between exposure and tone is not needed: the plain tone case with exposure 0).
            let tone2 = try BasicToneValues(contrast: 25, highlights: -30, version: 2)
            let tone1 = try BasicToneValues(contrast: 25, highlights: -30, version: 1)
            let plain1 = try DevelopGraph.applyBasicTone(tone1, exposure: .zero, to: image, kernels: kernels)
            let plain2 = try DevelopGraph.applyBasicToneV2(tone2, exposure: .zero, to: image, local: nil, kernels: kernels)
            let a = Self.render(plain1, Self.renderContext.exportGraphContext, width: 96, height: 64)
            let b = Self.render(plain2, Self.renderContext.exportGraphContext, width: 96, height: 64)
            #expect(zip(a, b).allSatisfy { $0.bitPattern == $1.bitPattern })
            // Slider 0: no node; Blacks alone needs no anchor; H = S = C = 0 with W = B = 0 is identity.
            let zero2 = try BasicToneValues(version: 2)
            let whites5 = try BasicToneValues(whites: 5, version: 2)
            func hasTone(_ values: DevelopValues) -> Bool {
                DevelopGraph.nodes(values).contains { node in
                    if case .basicTone = node { return true }
                    return false
                }
            }
            #expect(zero2.isIdentity)
            #expect(!hasTone(DevelopValues(basicTone: zero2)))
            #expect(hasTone(DevelopValues(basicTone: whites5)))
            _ = try DevelopGraph.apply(DevelopValues(basicTone: try BasicToneValues(blacks: -30, version: 2)), to: image, kernels: kernels)
        }
    }

    @Test("H = S = C = 0: the exposure takes its own node path (bit-identical to the exposure node), then T10; Whites without an anchor or with another anchor is refused",
          .enabled(if: photoImagingMetallib != nil))
    func exposurePathAndRefusals() throws {
        let kernels = try Self.kernels()
        let (image, _) = Self.randomImage(width: 64, height: 32, seed: 0xADE1_4456)
        try ProcessBump2.$testOverride.withValue(true) {
            let exposure = ExposureValue.clamping(hundredths: 85)
            let tone = try BasicToneValues(blacks: -45, version: 2)
            let fused = try DevelopGraph.apply(DevelopValues(exposure: exposure, basicTone: tone), to: image, kernels: kernels)
            let separate = try DevelopGraph.applyBasicToneV2(tone, exposure: .zero, to: DevelopGraph.apply(exposure: exposure, to: image, kernels: kernels),
                                                             local: nil, kernels: kernels)
            let a = Self.render(fused, Self.renderContext.exportGraphContext, width: 64, height: 32)
            let b = Self.render(separate, Self.renderContext.exportGraphContext, width: 64, height: 32)
            #expect(zip(a, b).allSatisfy { $0.bitPattern == $1.bitPattern })
            let whites = try BasicToneValues(contrast: 10, whites: 40, version: 2)
            let missing = caughtPhotoError { _ = try DevelopGraph.apply(DevelopValues(exposure: exposure, basicTone: whites), to: image, kernels: kernels) }
            #expect(missing?.code == .invalidInput && missing?.safeDiagnostic == DevelopGraph.whitesAnchorMissing)
            let frame = LocalFilterFrame(scale: 1, extent: image.extent)
            let other = WhitesAnchor(value: -0.3, exposureHundredths: 85, highlights: 0, shadows: 0, contrast: 0, blockCount: 1)
            let mismatch = caughtPhotoError {
                _ = try DevelopGraph.apply(DevelopValues(exposure: exposure, basicTone: whites), to: image, kernels: kernels,
                                           local: LocalFilterContext(frame: frame, whitesAnchor: other))
            }
            #expect(mismatch?.code == .invalidInput && mismatch?.safeDiagnostic == DevelopGraph.whitesAnchorMismatch)
            let right = WhitesAnchor(value: -0.3, exposureHundredths: 85, highlights: 0, shadows: 0, contrast: 10, blockCount: 1)
            _ = try DevelopGraph.apply(DevelopValues(exposure: exposure, basicTone: whites), to: image, kernels: kernels,
                                       local: LocalFilterContext(frame: frame, whitesAnchor: right))
            // The anchor survives the context's other additions.
            let context = LocalFilterContext(frame: frame).adding(whitesAnchor: right).adding(clarity: nil).adding(dehaze: nil)
            #expect(context.whitesAnchor == right)
            // Without the T10 kernel library: typed errors, never a silent v1 render.
            #expect(caughtPhotoError { _ = try DevelopGraph.applyBasicToneV2(whites, exposure: .zero, to: image, local: nil, kernels: nil) }?.code
                == .resourceUnavailable)
        }
    }

    // MARK: A-U6 (GPU part)

    static let rampValues: [Float] = [0] + stride(from: -24.0, through: 6.0, by: 0.05).map { Float(exp2($0)) }

    @Test("A-U6 (GPU): neutral ramp monotone (output Y non-decreasing within Float32 noise) for s = -100...+100 per control and (W, B) in {-100, 0, +100}^2 + 100 seeded pairs, both contexts; no NaN/Inf",
          .enabled(if: photoImagingMetallib != nil))
    func rampMonotone() throws {
        let kernels = try Self.kernels()
        let kernel = try #require(kernels.basicToneT10)
        let width = Self.rampValues.count
        let image = Pixels.image(Self.rgba(Self.rampValues.map { SIMD3(repeating: $0) }), width: width, colorSpace: WorkingSpaces.linearRec2020)
        var settings: [(Int, Int, Double)] = []
        for s in -100...100 where s != 0 { settings.append((s, 0, -0.2)); settings.append((0, s, 0)) }
        for w in [-100, 0, 100] { for b in [-100, 0, 100] where w != 0 || b != 0 { settings.append((w, b, -0.2)) } }
        var generator = ADR144P3Random(0xADE1_4466)
        for _ in 0..<100 { settings.append((Int(generator.next() % 201) - 100, Int(generator.next() % 201) - 100, -0.2)) }
        let row = BasicToneT10.rec2020ToXYZ50[1].map { Float($0) }
        var failures: [String] = []
        for (contextName, context) in Self.contexts {
            for (w, b, a) in settings where w != 0 || b != 0 {
                let p = BasicToneT10.kernelParameters(whites: w, blacks: b, anchor: a)
                let output = Self.render(try DevelopGraph.applyBasicToneT10Kernel(p, to: image, kernel: kernel), context, width: width)
                var previous: Float = -.infinity
                for index in 0..<width {
                    let rgb = (output[index * 4], output[index * 4 + 1], output[index * 4 + 2])
                    guard rgb.0.isFinite && rgb.1.isFinite && rgb.2.isFinite else { failures.append("\(contextName) W\(w) B\(b): non-finite"); break }
                    let y = row[0] * rgb.0 + row[1] * rgb.1 + row[2] * rgb.2
                    if y < previous - 4e-6 * abs(previous) {
                        failures.append("\(contextName) W\(w) B\(b) at \(index): \(y) < \(previous)")
                        break
                    }
                    previous = y
                }
            }
        }
        #expect(failures.isEmpty, "\(failures.prefix(8))")
        writeADR144P3Evidence("A-U6-gpu-ramp.json", ["settings": settings.count, "failures": failures])
    }

    @Test("A-U6 (GPU): no NaN or Inf on extreme inputs (±1e3, 1e-30, negatives, zero) for every model, both contexts",
          .enabled(if: photoImagingMetallib != nil))
    func extremes() throws {
        let kernels = try Self.kernels()
        let kernel = try #require(kernels.basicToneT10)
        let values: [Float] = [1e3, -1e3, 1e-30, -1e-30, 0, -0.5, 64, 1e-7, 2]
        var pixels: [SIMD3<Float>] = []
        for r in values { for g in values { for b in values { pixels.append(SIMD3(r, g, b)) } } }
        let image = Pixels.image(Self.rgba(pixels), width: pixels.count, colorSpace: WorkingSpaces.linearRec2020)
        var nonFinite = 0
        for (_, context) in Self.contexts {
            for (w, b) in [(100, 0), (-100, 0), (0, 100), (0, -100), (100, -100), (-100, 100), (1, 1), (-1, -1)] {
                let p = BasicToneT10.kernelParameters(whites: w, blacks: b, anchor: -0.2)
                let output = Self.render(try DevelopGraph.applyBasicToneT10Kernel(p, to: image, kernel: kernel), context, width: pixels.count)
                nonFinite += output.filter { !$0.isFinite }.count
            }
        }
        #expect(nonFinite == 0)
    }

    @Test("A-U6 (GPU): s = ±1 where Y < 2^-12, the Y-ratio models apply exactly the F-ID gain (within Float32) and P-RGB never lifts",
          .enabled(if: photoImagingMetallib != nil))
    func fIdAtOne() throws {
        let kernels = try Self.kernels()
        let kernel = try #require(kernels.basicToneT10)
        var generator = ADR144P3Random(0xADE1_4468)
        var pixels: [SIMD3<Float>] = []
        while pixels.count < 512 {
            let scale = exp2(-24 + 11.9 * generator.unit())
            let p = SIMD3(Float(scale * generator.unit()), Float(scale * generator.unit()), Float(scale * generator.unit()))
            if BasicToneT10.yFloat32(p) < Float(0x1p-12), BasicToneT10.yFloat32(p) > 0 { pixels.append(p) }
        }
        let image = Pixels.image(Self.rgba(pixels), width: pixels.count, colorSpace: WorkingSpaces.linearRec2020)
        for (contextName, context) in Self.contexts {
            for (w, b, a) in [(-1, 0, -0.2), (0, 1, 0.0), (0, -1, 0.0)] {
                var p = BasicToneT10.kernelParameters(whites: w, blacks: b, anchor: a)
                p.toProPhoto = Self.identity3
                p.fromProPhoto = Self.identity3
                let output = Self.render(try DevelopGraph.applyBasicToneT10Kernel(p, to: image, kernel: kernel), context, width: pixels.count)
                let control: BasicToneT10.Control = w != 0 ? .whites : .blacks
                let s = w != 0 ? w : b
                let gain = BasicToneT10.f(0x1p-12, anchor: a, offsets: BasicToneT10.offsets(control, s)) / 0x1p-12
                for (index, pixel) in pixels.enumerated() {
                    for c in 0..<3 where pixel[c] > 0 {
                        let ratio = Double(output[index * 4 + c]) / Double(pixel[c])
                        if BasicToneT10.model(control, sign: s) == .yRatio {
                            #expect(abs(ratio - gain) <= 2e-4 * gain, "\(contextName) \(control) \(s): \(ratio) vs \(gain)")
                        } else {
                            #expect(ratio <= 1 + 1e-6, "\(contextName) \(control) \(s): lift \(ratio)")
                        }
                    }
                }
            }
        }
    }

    // MARK: The anchor's route: one anchor, every tile

    @Test("Tiles: a v2 recipe (H/S/C, fused exposure, Whites with its anchor, Blacks) renders whole vs 97x61 tiles bit-identically (export context)",
          .enabled(if: photoImagingMetallib != nil))
    func tiles() throws {
        let kernels = try Self.kernels()
        let width = 300, height = 200
        let (image, _) = Self.randomImage(width: width, height: height, seed: 0xADE1_4457)
        try ProcessBump2.$testOverride.withValue(true) {
            let values = DevelopValues(exposure: .clamping(hundredths: 50),
                                       basicTone: try BasicToneValues(contrast: 15, highlights: -20, shadows: 10, whites: 60, blacks: -40, version: 2))
            // The anchor from a synthetic analysis of the same frame (as the engine resolves it: blocks, then the values).
            let analysis = ADR144BasicToneT10Tests.analysisImage(width: 1024, height: 683, seed: 0xADE1_4458)
            let anchor = try #require(WhitesAnchorBlocks.make(analysis).anchor(for: values))
            let local = LocalFilterContext(frame: LocalFilterFrame(scale: 1, extent: image.extent), whitesAnchor: anchor)
            let output = try DevelopGraph.apply(values, to: image, kernels: kernels, local: local)
            let context = Self.renderContext.exportGraphContext
            let whole = Self.render(output, context, width: width, height: height)
            var mismatches = 0
            for y0 in stride(from: 0, to: height, by: 61) {
                for x0 in stride(from: 0, to: width, by: 97) {
                    let w = min(97, width - x0), h = min(61, height - y0)
                    let tile = output.cropped(to: CGRect(x: x0, y: y0, width: w, height: h))
                        .transformed(by: CGAffineTransform(translationX: CGFloat(-x0), y: CGFloat(-y0)))
                    let pixels = Self.render(tile, context, width: w, height: h)
                    // Render rows are top-down; Core Image's y is bottom-up.
                    for row in 0..<h {
                        for column in 0..<w {
                            let wholeRow = height - 1 - (y0 + (h - 1 - row))
                            for c in 0..<4 where pixels[(row * w + column) * 4 + c].bitPattern
                                != whole[(wholeRow * width + x0 + column) * 4 + c].bitPattern {
                                mismatches += 1
                            }
                        }
                    }
                }
            }
            #expect(mismatches == 0)
        }
    }

    // MARK: Option/Alt clipping views (document 28)

    @Test("Option/Alt Whites and Blacks views: the clipping map of a v2 recipe is the map of T10's output (not v1's), from the graph output",
          .enabled(if: photoImagingMetallib != nil))
    func clippingViews() throws {
        let kernels = try Self.kernels()
        // A neutral ramp crossing white and black: Rec.2020 grays from 2^-14 to 2^1, and a few negatives.
        let grays: [Float] = [-0.01, -1e-4] + stride(from: -14.0, through: 1.0, by: 0.01).map { Float(exp2($0)) }
        let width = grays.count
        let image = Pixels.image(Self.rgba(grays.map { SIMD3(repeating: $0) }), width: width, colorSpace: WorkingSpaces.linearRec2020)
        let toSRGB = WorkingSpaces.rec2020ToLinearSRGB
        func flags(_ rgb: SIMD3<Double>, shadow: Bool) -> Bool {
            let v = (0..<3).map { Double(toSRGB[$0][0]) * rgb.x + Double(toSRGB[$0][1]) * rgb.y + Double(toSRGB[$0][2]) * rgb.z }
            return shadow ? v.contains { $0 <= 0 } : v.contains { $0 >= 1 }
        }
        var report: [String: Any] = [:]
        try ProcessBump2.$testOverride.withValue(true) {
            for (field, amount, shadow, mustDiffer) in [(ToneField.whites, 100, false, true), (.whites, -60, false, false),
                                                        (.blacks, -100, true, true), (.blacks, 70, true, false)] {
                let v2 = try BasicToneValues.identity.with(field, amount).withVersion(2)
                let v1 = try BasicToneValues.identity.with(field, amount).withVersion(1)
                let anchor = WhitesAnchor(value: -0.2, exposureHundredths: 0, highlights: 0, shadows: 0, contrast: 0, blockCount: 1)
                let local = LocalFilterContext(frame: LocalFilterFrame(scale: 1, extent: image.extent), whitesAnchor: anchor)
                let graph2 = try DevelopGraph.apply(DevelopValues(basicTone: v2), to: image, kernels: kernels, local: local)
                let graph1 = try DevelopGraph.apply(DevelopValues(basicTone: v1), to: image, kernels: kernels, local: local)
                let map2 = try #require(DevelopGraph.clippingDiagnostic(graph2, kernels: kernels, shadow: shadow))
                let map1 = try #require(DevelopGraph.clippingDiagnostic(graph1, kernels: kernels, shadow: shadow))
                let context = Self.renderContext.exportGraphContext
                let read2 = Pixels.renderFloat(map2, context: context, width: width, colorSpace: WorkingSpaces.sRGB)
                let read1 = Pixels.renderFloat(map1, context: context, width: width, colorSpace: WorkingSpaces.sRGB)
                // A pixel is flagged when its map is not the "unclipped" colour (black in the highlight view, white in the shadow view).
                func flagged(_ read: [Float], _ index: Int) -> Bool {
                    let rgb = (read[index * 4], read[index * 4 + 1], read[index * 4 + 2])
                    return shadow ? !(rgb.0 > 0.5 && rgb.1 > 0.5 && rgb.2 > 0.5) : (rgb.0 > 0.5 || rgb.1 > 0.5 || rgb.2 > 0.5)
                }
                var disagreeV2 = 0, differFromV1 = 0, borderline = 0
                for (index, gray) in grays.enumerated() {
                    let rgb = SIMD3<Double>(repeating: Double(gray))
                    let want2 = BasicToneT10.stage(rgb, whites: v2.whites, blacks: v2.blacks, anchor: -0.2)
                    // Values within 1e-4 of a threshold may round either way on the GPU.
                    let near = (0..<3).contains { row in
                        let v = Double(toSRGB[row][0]) * want2.x + Double(toSRGB[row][1]) * want2.y + Double(toSRGB[row][2]) * want2.z
                        return shadow ? abs(v) < 1e-9 : abs(v - 1) < 1e-4
                    }
                    if near { borderline += 1; continue }
                    if flagged(read2, index) != flags(want2, shadow: shadow) { disagreeV2 += 1 }
                    if flagged(read2, index) != flagged(read1, index) { differFromV1 += 1 }
                }
                #expect(disagreeV2 == 0, "\(field) \(amount): the map follows T10's output")
                #expect(!mustDiffer || differFromV1 > 0, "\(field) \(amount): the v2 map differs from v1's on this ramp")
                report["\(field) \(amount)"] = ["disagreeWithT10": disagreeV2, "differFromV1": differFromV1, "borderline": borderline]
            }
        }
        writeADR144P3Evidence("clipping-views.json", report)
    }
}

extension BasicToneValues {
    /// Test helper: the same values at another version.
    func withVersion(_ version: Int) throws -> BasicToneValues {
        try BasicToneValues(contrast: contrast, highlights: highlights, shadows: shadows, whites: whites, blacks: blacks, version: version)
    }
}
