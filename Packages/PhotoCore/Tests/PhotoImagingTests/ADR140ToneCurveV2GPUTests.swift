import CoreImage
import Foundation
import Metal
@_spi(Testing) import PhotoDomain
import Testing
@_spi(Testing) @testable import PhotoImaging

/// ADR-140 packet P4, A-U2 for `toneCurve` version 2 (plan §7.3–§7.4): `trToneCurveV2` on the GPU against the
/// Float64 CPU reference (|Δ| ≤ 2e-5 absolute for values ≤ 1, relative above), against its own Float32 emulation,
/// on the half-float path (≤ 1 code at 8 bits), whole frame against 512-row bands bit for bit, the version-1
/// parametric stage bit-identical to `trToneCurve`, alpha untouched.
@Suite("ADR-140 P4: toneCurve v2 (V5-PC) GPU parity, tiles, half-float path", .serialized)
struct ADR140ToneCurveV2GPUTests {
    static let bound = 2e-5

    static func knots(_ pairs: [(Int, Int)]) -> [CurveKnot] { pairs.map { CurveKnot(x: $0.0, y: $0.1) } }

    /// The golden curves, each also with a version-1 parametric stage, and a parametric-only setting.
    static func settings() throws -> [(String, ToneCurveValues)] {
        let parametric = try ParametricCurveValues(shadows: 25, darks: -10, lights: 0, highlights: 30)
        var result: [(String, ToneCurveValues)] = []
        for curve in try V5PCGolden.load().curves where curve.name != "N0-neutral" {
            result.append((curve.name, curve.values))
            result.append((curve.name + " + parametric", curve.values.with(parametric: parametric)))
        }
        result.append(("parametric only", try ToneCurveValues(parametric: parametric)))
        result.append(("all four curves", try ToneCurveValues(
            master: knots([(0, 8), (40, 30), (90, 85), (150, 160), (210, 225), (255, 252)]),
            red: knots([(0, 0), (70, 58), (190, 204), (255, 255)]), green: knots([(0, 4), (128, 124), (255, 250)]),
            blue: knots([(0, 12), (96, 100), (200, 196), (255, 240)]))))
        return result
    }

    /// Report-only (no pass line): a one-unit knot step, where the table's slope (up to 255× on the encoded axis)
    /// amplifies the Float32 rounding of the encoded input; the 2e-5 line is predeclared for the settings above.
    static func reportOnlySettings() throws -> [(String, ToneCurveValues)] {
        [("steep one-unit step", try ToneCurveValues(master: knots([(0, 0), (127, 0), (128, 255), (255, 255)])))]
    }

    /// RGBA Float32 pixels in extended linear Rec.2020, alpha varied.
    static func rgba(count: Int, seed: UInt64) -> [Float] {
        let pixels = ADR140ToneCurveV2Tests.pixels(count: count, seed: seed)
        var out = [Float](repeating: 0, count: count * 4)
        for (index, p) in pixels.enumerated() {
            out[index * 4] = Float(p.x); out[index * 4 + 1] = Float(p.y); out[index * 4 + 2] = Float(p.z)
            out[index * 4 + 3] = Float(index % 5) / 4
        }
        return out
    }

    static func kernels() throws -> PhotoImagingKernels {
        try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib))
    }

    @Test("The library has trToneCurveV2", .enabled(if: photoImagingMetallib != nil))
    func kernelLoads() throws {
        #expect(try Self.kernels().toneCurveV2 != nil)
    }

    @Test("A-U2: GPU within 2e-5 of the Float64 reference (absolute ≤ 1, relative above) and within 1e-5 of its emulation on 262,144 pixels per setting",
          .enabled(if: photoImagingMetallib != nil))
    func gpuParity() throws {
        let kernels = try Self.kernels()
        let width = 512, height = 512
        let input = Self.rgba(count: width * height, seed: 0xADE1_4010)
        let image = Pixels.image(input, width: width, colorSpace: WorkingSpaces.linearRec2020)
        var report: [[String: Any]] = []
        var overall = 0.0
        let reportOnly = Set(try Self.reportOnlySettings().map { $0.0 })
        for (name, values) in try Self.settings() + Self.reportOnlySettings() {
            let cache = CurveLUTV2Cache()
            let output = Pixels.renderFloat(try DevelopGraph.applyToneCurveV2(values, to: image, kernels: kernels, cache: cache),
                                            context: S04ExposureAndKernelTests.floatContext, width: width, height: height,
                                            colorSpace: WorkingSpaces.linearRec2020)
            let op = ToneCurveV2Operator(values, cache: cache)
            let p = op.kernelParameters()
            var worstReference = 0.0, worstEmulation = 0.0, alphaChanged = 0, nonFinite = 0
            for pixel in 0..<(width * height) {
                let i = pixel * 4
                let rgb = SIMD3<Float>(input[i], input[i + 1], input[i + 2])
                let want = op.apply(Oklab.Vector(Double(rgb.x), Double(rgb.y), Double(rgb.z)))
                let emulated = op.applyTables(rgb, parameters: p)
                for c in 0..<3 {
                    let got = Double(output[i + c])
                    if !got.isFinite { nonFinite += 1; continue }
                    worstReference = max(worstReference, abs(got - want[c]) / max(1, abs(want[c])))
                    worstEmulation = max(worstEmulation, abs(got - Double(emulated[c])) / max(1, abs(Double(emulated[c]))))
                }
                if output[i + 3] != input[i + 3] { alphaChanged += 1 }
            }
            #expect(nonFinite == 0, "\(name): non-finite outputs")
            #expect(alphaChanged == 0, "\(name): alpha passes through")
            report.append(["setting": name, "worstVsReference": worstReference, "worstVsEmulation": worstEmulation,
                           "reportOnly": reportOnly.contains(name)])
            if reportOnly.contains(name) { continue }
            #expect(worstReference <= Self.bound, "\(name): GPU vs reference \(worstReference)")
            #expect(worstEmulation <= 1e-5, "\(name): GPU vs emulation \(worstEmulation)")
            overall = max(overall, worstReference)
        }
        writeADR140P4Evidence("A-U2-gpu-parity.json", ["settings": report, "worst": overall, "bound": Self.bound,
                                                      "pixelsPerSetting": width * height, "context": "float (RGBAf working format)"])
    }

    @Test("Table orientation and texel centers: a gray ramp through every table interval follows the reference within 2e-5",
          .enabled(if: photoImagingMetallib != nil))
    func ramp() throws {
        let kernels = try Self.kernels()
        let width = 4080 * 2
        var input = [Float](repeating: 1, count: width * 4)
        for index in 0..<width {
            // Encoded positions between two samples of the table, over the whole axis.
            let encoded = (Double(index) + 0.37) / Double(width)
            let gray = Float(CurveV2Domain.decode(encoded))
            input[index * 4] = gray; input[index * 4 + 1] = gray; input[index * 4 + 2] = gray
        }
        let image = Pixels.image(input, width: width, colorSpace: WorkingSpaces.linearRec2020)
        let values = try ToneCurveValues(master: Self.knots([(0, 20), (64, 70), (192, 200), (255, 250)]))
        let op = ToneCurveV2Operator(values, cache: CurveLUTV2Cache())
        let output = Pixels.renderFloat(try DevelopGraph.applyToneCurveV2(values, to: image, kernels: kernels),
                                        context: S04ExposureAndKernelTests.floatContext, width: width, colorSpace: WorkingSpaces.linearRec2020)
        var worst = 0.0
        for index in 0..<width {
            let g = Double(input[index * 4])
            let want = op.apply(Oklab.Vector(g, g, g))
            for c in 0..<3 { worst = max(worst, abs(Double(output[index * 4 + c]) - want[c])) }
        }
        #expect(worst <= Self.bound, "ramp worst \(worst)")
        writeADR140P4Evidence("A-U2-ramp.json", ["worst": worst, "pixels": width])
    }

    @Test("Parametric stage unchanged on the GPU: v2 with identity point curves equals trToneCurve bit for bit",
          .enabled(if: photoImagingMetallib != nil))
    func parametricMatchesV1() throws {
        let kernels = try Self.kernels()
        let width = 256, height = 64
        let input = Self.rgba(count: width * height, seed: 0xADE1_4011)
        let image = Pixels.image(input, width: width, colorSpace: WorkingSpaces.linearRec2020)
        for region in [[25, -10, 0, 30], [100, -100, 100, -100]] {
            let values = try ToneCurveValues(parametric: try ParametricCurveValues(
                shadows: region[0], darks: region[1], lights: region[2], highlights: region[3], splits: [10, 50, 80]))
            let v1 = Pixels.renderFloat(try DevelopGraph.applyToneCurve(values, to: image, kernels: kernels),
                                        context: S04ExposureAndKernelTests.floatContext, width: width, height: height,
                                        colorSpace: WorkingSpaces.linearRec2020)
            let v2 = Pixels.renderFloat(try DevelopGraph.applyToneCurveV2(values, to: image, kernels: kernels),
                                        context: S04ExposureAndKernelTests.floatContext, width: width, height: height,
                                        colorSpace: WorkingSpaces.linearRec2020)
            let differing = zip(v1, v2).filter { $0.bitPattern != $1.bitPattern }.count
            #expect(differing == 0, "\(region): \(differing) values differ from version 1")
        }
    }

    @Test("T-TILE: whole frame equals 512-row bands bit for bit in the export context (pointwise, halo 0)",
          .enabled(if: photoImagingMetallib != nil))
    func tiles() throws {
        let kernels = try Self.kernels()
        let width = 64, height = 1300
        let input = Self.rgba(count: width * height, seed: 0xADE1_4012)
        let image = Pixels.image(input, width: width, colorSpace: WorkingSpaces.linearRec2020)
        let values = try ToneCurveValues(
            master: Self.knots([(0, 15), (60, 55), (190, 200), (255, 255)]), green: Self.knots([(0, 0), (100, 95), (180, 185), (255, 255)]),
            parametric: try ParametricCurveValues(shadows: 20, highlights: -15))
        let applied = try DevelopGraph.applyToneCurveV2(values, to: image, kernels: kernels)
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
        writeADR140P4Evidence("T-TILE-bands.json", ["width": width, "height": height, "bandRows": 512, "differingValues": differing])
    }

    @Test("Graph dispatch: a version-2 toneCurve node renders through trToneCurveV2, a version-1 node through trToneCurve, bit for bit",
          .enabled(if: photoImagingMetallib != nil))
    func graphDispatch() throws {
        let kernels = try Self.kernels()
        let width = 128, height = 32
        let input = Self.rgba(count: width * height, seed: 0xADE1_4015)
        let image = Pixels.image(input, width: width, colorSpace: WorkingSpaces.linearRec2020)
        let master = Self.knots([(0, 20), (64, 70), (192, 200), (255, 250)])
        let parametric = try ParametricCurveValues(shadows: 15)
        func render(_ image: CIImage) -> [Float] {
            Pixels.renderFloat(image, context: S04ExposureAndKernelTests.floatContext, width: width, height: height,
                               colorSpace: WorkingSpaces.linearRec2020)
        }
        func same(_ a: [Float], _ b: [Float]) -> Bool { zip(a, b).allSatisfy { $0.bitPattern == $1.bitPattern } }
        let v1 = try ToneCurveValues(master: master, parametric: parametric, version: 1)
        #expect(v1.version == 1)
        let v1Graph = render(try DevelopGraph.apply(DevelopValues(toneCurve: v1), to: image, kernels: kernels))
        let v1Direct = render(try DevelopGraph.applyToneCurve(v1, to: image, kernels: kernels))
        #expect(same(v1Graph, v1Direct), "version 1 is S11's operator")
        let v2 = try ToneProcessV3.$testOverride.withValue(true) { try ToneCurveValues(master: master, parametric: parametric, version: 2) }
        #expect(v2.version == 2)
        let compiled = DevelopGraph.compile(DevelopValues(toneCurve: v2))
        #expect(compiled[GraphSlot.toneCurve.rawValue].node == .toneCurve(v2), "the same slot and node kind as version 1")
        let v2Graph = render(try DevelopGraph.apply(DevelopValues(toneCurve: v2), to: image, kernels: kernels))
        let v2Direct = render(try DevelopGraph.applyToneCurveV2(v2, to: image, kernels: kernels))
        #expect(same(v2Graph, v2Direct), "version 2 is V5-PC")
        #expect(!same(v2Graph, v1Graph), "the two versions render differently for the same knots")
        // Version 2 without the v2 kernel is an error, never version 1's kernel.
        let error = caughtPhotoError { _ = try DevelopGraph.applyToneCurveV2(v2, to: image, kernels: nil) }
        #expect(error?.code == .resourceUnavailable)
    }

    @Test("ADR-143: in the Develop (half) context the v2 output reaches the next kernel at float32: v2 then a v1 kernel agrees with the float32 export context within 2e-5",
          .enabled(if: photoImagingMetallib != nil))
    func developContextHandoff() throws {
        let kernels = try Self.kernels()
        let width = 256, height = 64
        let input = Self.rgba(count: width * height, seed: 0xADE1_4014)
        let image = Pixels.image(input, width: width, colorSpace: WorkingSpaces.linearRec2020)
        let values = try ToneCurveValues(master: Self.knots([(0, 20), (64, 70), (192, 200), (255, 250)]),
                                         red: Self.knots([(0, 0), (128, 140), (255, 255)]))
        let next = try ToneCurveValues(parametric: try ParametricCurveValues(shadows: 10, highlights: -10))
        let chained = try DevelopGraph.applyToneCurve(next, to: try DevelopGraph.applyToneCurveV2(values, to: image, kernels: kernels),
                                                      kernels: kernels)
        let context = S04ExposureAndKernelTests.renderContext
        let develop = Pixels.renderFloat(chained, context: context.graphContext, width: width, height: height,
                                         colorSpace: WorkingSpaces.linearRec2020)
        let export = Pixels.renderFloat(chained, context: context.exportGraphContext, width: width, height: height,
                                        colorSpace: WorkingSpaces.linearRec2020)
        var worst = 0.0
        for index in 0..<develop.count where index % 4 != 3 {
            worst = max(worst, abs(Double(develop[index]) - Double(export[index])) / max(1, abs(Double(export[index]))))
        }
        #expect(worst <= Self.bound, "Develop vs export context after one handoff: \(worst)")
        writeADR140P4Evidence("ADR143-develop-handoff.json", ["worstRelative": worst, "bound": Self.bound, "pixels": width * height])
    }

    @Test("Half-float path (preview context): within 1 code at 8 bits (sRGB-encoded, clipped) of the Float64 reference",
          .enabled(if: photoImagingMetallib != nil))
    func halfPath() async throws {
        let kernels = try Self.kernels()
        let raw = Self.rgba(count: 8192, seed: 0xADE1_4013)
        let input = raw.map { Float(Float16($0)) }
        let width = input.count / 4
        let image = Pixels.halfImage(input, width: width, colorSpace: WorkingSpaces.linearRec2020)
        func code(_ v: Double) -> Double { CurveV2Domain.encode(min(max(v, 0), 1)) * 255 }
        var worst = 0.0
        for (name, values) in try Self.settings() {
            let applied = try DevelopGraph.applyToneCurveV2(values, to: image, kernels: kernels)
            let texture = try S04ExposureAndKernelTests.renderContext.makeSurfaceTexture(width: width, height: 1)
            _ = try await S04ExposureAndKernelTests.renderContext.renderGraph(
                applied, from: CGRect(x: 0, y: 0, width: width, height: 1), into: texture, colorSpace: WorkingSpaces.linearRec2020, clamped: false
            )
            let output = readTexture(texture).map { Double($0) }
            let op = ToneCurveV2Operator(values)
            var worstHere = 0.0
            for pixel in 0..<width {
                let i = pixel * 4
                let want = op.apply(Oklab.Vector(Double(input[i]), Double(input[i + 1]), Double(input[i + 2])))
                for c in 0..<3 { worstHere = max(worstHere, abs(code(output[i + c]) - code(want[c]))) }
            }
            #expect(worstHere <= 1, "\(name): \(worstHere) codes")
            worst = max(worst, worstHere)
        }
        writeADR140P4Evidence("half-path-8bit.json", ["worstCodes": worst, "bound": 1, "pixels": width])
    }
}
