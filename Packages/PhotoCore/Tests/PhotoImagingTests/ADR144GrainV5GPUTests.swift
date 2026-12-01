import CoreImage
import Foundation
import Metal
import Testing
import PhotoContracts
import PhotoDomain
@_spi(Testing) @testable import PhotoImaging

/// ADR-144 packet P4: grain v5 on the GPU (operator level; graph-level tests with `GrainValues` version 5 arrive at the
/// integration packet):
/// - A-U2: blur-mix + field + gain against `grain-golden.json` within 1e-4 linear, in the export AND the Develop contexts;
///   Size 75/100 against the Float64 reference in both field summation forms (the DoG identity decision);
/// - the GPU field equals its float32 CPU twin bit for bit (and the CPU fallback gives the same bits);
/// - A-U6 on the GPU: flat black exactly 0, no NaN/Inf; Amount 0 adds no node;
/// - A-U7: whole vs 512-row bands vs 97x61 tiles vs separate region graphs (with blur halos) bit-identical in the export
///   context; re-import gives the same bytes;
/// - A-U8: every v5 intermediate (field, blur passes, gain output) read back from the Develop (half working format) context
///   equals the export context's bits; the field's processor format stays float32; kernel loads at rgbHandoffFormat;
/// - ruling Q1: the lattice bytes of a 32 MP export render and of a 100 % region render (measured from the processor).
@Suite("ADR-144 grain v5 (GPU): A-U2 golden in export and Develop, field = twin, A-U6, A-U7 tiling, A-U8 precision, lattice memory", .serialized)
struct ADR144GrainV5GPUTests {
    static let seed = GrainSeed.lightroomLike
    static var renderContext: MetalRenderContext { S04ExposureAndKernelTests.renderContext }

    static func kernels() throws -> PhotoImagingKernels {
        let kernels = try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib))
        let grain = try #require(kernels.grainV5, "the library carries the grain v5 kernels")
        try #require(grain.field != nil, "the compute library carries trGrainV5Horizontal/Vertical")
        return kernels
    }

    /// A linear Rec.2020 RGBAf image (alpha 1) from row-major RGB values, row 0 at the top, extent at the origin.
    static func image(_ rgb: [Double], width: Int, height: Int) -> CIImage {
        var rgba = [Float](repeating: 1, count: width * height * 4)
        for index in 0..<(width * height) { for c in 0..<3 { rgba[index * 4 + c] = Float(rgb[index * 3 + c]) } }
        let data = rgba.withUnsafeBufferPointer { Data(buffer: $0) }
        return CIImage(bitmapData: data, bytesPerRow: width * 16, size: CGSize(width: width, height: height), format: .RGBAf, colorSpace: nil)
    }

    /// RGBA float32 of `bounds` (row 0 at the top).
    static func render(_ image: CIImage, _ context: CIContext, bounds: CGRect? = nil) -> [Float] {
        let rect = bounds ?? image.extent
        let width = Int(rect.width), height = Int(rect.height)
        var out = [Float](repeating: .nan, count: width * height * 4)
        out.withUnsafeMutableBytes { raw in
            context.render(image, toBitmap: raw.baseAddress!, rowBytes: width * 16, bounds: rect, format: .RGBAf, colorSpace: nil)
        }
        return out
    }

    static func rgb(_ rgba: [Float]) -> [Double] {
        var out: [Double] = []
        out.reserveCapacity(rgba.count / 4 * 3)
        for index in 0..<(rgba.count / 4) { for c in 0..<3 { out.append(Double(rgba[index * 4 + c])) } }
        return out
    }

    static func maxDifference(_ a: [Double], _ b: [Double]) -> Double {
        zip(a, b).map { abs($0 - $1) }.max() ?? .infinity
    }

    /// The largest difference over pixels outside D-G2's reading mask (`excluded[pixel]`: a reference gain-stage input channel
    /// in (0, ε]; the golden is the unmodified reference).
    static func maxDifference(_ a: [Double], _ b: [Double], excluding excluded: [Bool]) -> Double {
        var worst = 0.0
        for pixel in 0..<excluded.count where !excluded[pixel] {
            for c in 0..<3 { worst = max(worst, abs(a[pixel * 3 + c] - b[pixel * 3 + c])) }
        }
        return worst
    }

    static func grain(_ image: CIImage, _ model: GrainV5Model, frame: EffectsFrame, kernels: PhotoImagingKernels,
                      form: GrainFieldV5Float32Plan.Form = GrainFieldV5Float32Plan.productForm) throws -> CIImage {
        try DevelopGraph.applyGrainV5(model, seed: seed, to: image, frame: frame, kernels: kernels, fieldForm: form)
    }

    // MARK: A-U2

    @Test("A-U2: every golden apply tile and the 96x96 region cases (real-neighbour halo, mirror at the frame only) within 1e-4 linear in the export and the Develop contexts",
          .enabled(if: photoImagingMetallib != nil))
    func goldenGPU() throws {
        let kernels = try Self.kernels()
        var worst = (export: 0.0, develop: 0.0, betweenContexts: 0.0)
        var rows: [[String: Any]] = []
        for entry in GrainV5Golden.applies {
            let model = GrainV5Golden.model(entry)
            let input = try GrainV5Golden.input(try #require(entry["input"] as? String))
            let expected = try GrainV5Golden.doubles(entry["output"])
            let frame = EffectsFrame.whole(imageWidth: input.size, imageHeight: input.size)
            let output = try Self.grain(Self.image(input.values, width: input.size, height: input.size), model, frame: frame, kernels: kernels)
            let exported = Self.rgb(Self.render(output, Self.renderContext.exportGraphContext))
            let developed = Self.rgb(Self.render(output, Self.renderContext.graphContext))
            // D-G2: read on pixels outside the reading mask; the unrestricted difference is reported.
            let mask = ADR144GrainV5Tests.excludedByDG2(input.values, width: input.size, height: input.size, model: model)
            let e = Self.maxDifference(exported, expected, excluding: mask), d = Self.maxDifference(developed, expected, excluding: mask)
            #expect(e <= 1e-4 && d <= 1e-4, "\(model) \(entry["input"] ?? ""): export \(e), Develop \(d)")
            worst = (max(worst.export, e), max(worst.develop, d), max(worst.betweenContexts, Self.maxDifference(exported, developed)))
            rows.append(["case": "\(model.amount)/\(model.size)/\(model.roughness) \(entry["input"] ?? "")", "export": e, "develop": d,
                         "excludedPixels": mask.filter { $0 }.count, "exportUnrestricted": Self.maxDifference(exported, expected)])
        }
        let frameValues = try GrainV5Golden.regionFrame()
        for entry in GrainV5Golden.regionCases {
            let model = GrainV5Golden.model(entry)
            let x0 = entry["x0"] as! Int, y0 = entry["y0"] as! Int, width = entry["width"] as! Int, height = entry["height"] as! Int
            let expected = try GrainV5Golden.doubles(entry["output"])
            let halo = model.blurHalo
            // The region with exactly r_b real pixels around it (clipped to the frame), as its own image and graph.
            let left = max(0, x0 - halo), top = max(0, y0 - halo), right = min(96, x0 + width + halo), bottom = min(96, y0 + height + halo)
            var part: [Double] = []
            for row in top..<bottom { part += frameValues[((row * 96 + left) * 3)..<((row * 96 + right) * 3)] }
            let frame = EffectsFrame.whole(imageWidth: 96, imageHeight: 96).at(originX: left, originY: top)
            let output = try Self.grain(Self.image(part, width: right - left, height: bottom - top), model, frame: frame, kernels: kernels)
            let extent = CGRect(x: x0 - left, y: (bottom - top) - (y0 - top) - height, width: width, height: height)
            let wholeMask = ADR144GrainV5Tests.excludedByDG2(frameValues, width: 96, height: 96, model: model)
            var mask: [Bool] = []
            for row in y0..<(y0 + height) { mask += wholeMask[(row * 96 + x0)..<(row * 96 + x0 + width)] }
            for (name, context) in [("export", Self.renderContext.exportGraphContext), ("Develop", Self.renderContext.graphContext)] {
                let values = Self.rgb(Self.render(output, context, bounds: extent))
                let error = Self.maxDifference(values, expected, excluding: mask)
                #expect(error <= 1e-4, "region \(model) \(name): \(error)")
                if name == "export" { worst.export = max(worst.export, error) } else { worst.develop = max(worst.develop, error) }
                rows.append(["case": "region \(model.amount)/\(model.size)/\(model.roughness)", name: error, "excludedPixels": mask.filter { $0 }.count,
                             name + "Unrestricted": Self.maxDifference(values, expected)])
            }
        }
        writeADR144GrainEvidence("A-U2-golden-gpu.json", ["worstExport": worst.export, "worstDevelop": worst.develop,
                                                          "worstDevelopVsExport": worst.betweenContexts, "tolerance": 1e-4, "cases": rows,
                                                          "fieldForm": GrainFieldV5Float32Plan.productForm.rawValue])
    }

    /// A 64 x 64 frame with a dark left part (the region formula's pattern), where the deep-shadow gain is steepest.
    static func darkBright(_ n: Int = 64) -> [Double] {
        var values = [Double](repeating: 0, count: n * n * 3)
        for y in 0..<n { for x in 0..<n { for c in 0..<3 {
            var v = Double((7 * x + 13 * y + 29 * c) % 64) / 64 * 0.75
            if x < n / 2 { v *= 0.0625 }
            if x < 6 && y < 6 { v = 0 }
            values[(y * n + x) * 3 + c] = v
        } } }
        return values
    }

    @Test("A-U2 at Size 75/100 (the DoG decision): GPU vs the Float64 reference in both field summation forms; the product's form within 1e-4 linear in both contexts",
          .enabled(if: photoImagingMetallib != nil))
    func largeSizeForms() throws {
        let kernels = try Self.kernels()
        let n = 64, input = Self.darkBright(n)
        var report: [[String: Any]] = []
        var worstProduct = 0.0
        for model in [GrainV5Model(amount: 40, size: 75, roughness: 50), GrainV5Model(amount: 50, size: 100, roughness: 65),
                      GrainV5Model(amount: 50, size: 100, roughness: 50), GrainV5Model(amount: 100, size: 100, roughness: 100),
                      GrainV5Model(amount: 100, size: 75, roughness: 0), GrainV5Model(amount: 30, size: 47, roughness: 65)] {
            let expected = GrainV5Blur.render(input, width: n, height: n, model: model, seed: Self.seed)
            let frame = EffectsFrame.whole(imageWidth: n, imageHeight: n)
            let spec = GrainFieldSpec(seed: Self.seed, size: model.size, roughness: model.roughness, frame: frame, version: 5)
            let fieldReference = GrainFieldV5.values(spec, plan: model.plan, x: 0, y: 0, width: n, height: n)
            var row: [String: Any] = ["case": "\(model.amount)/\(model.size)/\(model.roughness)", "n0": model.plan.n0]
            for form in [GrainFieldV5Float32Plan.Form.difference, .identity] {
                let output = try Self.grain(Self.image(input, width: n, height: n), model, frame: frame, kernels: kernels, form: form)
                let e = Self.maxDifference(Self.rgb(Self.render(output, Self.renderContext.exportGraphContext)), expected)
                let d = Self.maxDifference(Self.rgb(Self.render(output, Self.renderContext.graphContext)), expected)
                let field = try DevelopGraph.grainFieldImageV5(spec, plan: model.plan, extent: CGRect(x: 0, y: 0, width: n, height: n), frame: frame,
                                                               gpu: kernels.grainV5?.field, form: form)
                let f = Self.render(field, Self.renderContext.exportGraphContext)
                let fieldError = (0..<(n * n)).map { abs(Double(f[$0 * 4]) - fieldReference[$0]) }.max() ?? .infinity
                row[form.rawValue] = ["export": e, "develop": d, "fieldAbs": fieldError]
                if form == GrainFieldV5Float32Plan.productForm {
                    worstProduct = max(worstProduct, e, d)
                    #expect(e <= 1e-4 && d <= 1e-4, "\(model) \(form): export \(e), Develop \(d)")
                }
            }
            report.append(row)
        }
        writeADR144GrainEvidence("A-U2-large-size-forms.json", ["productForm": GrainFieldV5Float32Plan.productForm.rawValue, "worstProduct": worstProduct,
                                                                "tolerance": 1e-4, "cases": report])
    }

    // MARK: Field: GPU = twin

    @Test("The GPU field equals its float32 CPU twin bit for bit (identity region, fit, crop, +7.5° with turns and flip; both forms); the CPU fallback gives the same bits; the Develop context reads back the same float32 bits",
          .enabled(if: photoImagingMetallib != nil))
    func gpuFieldEqualsTwin() throws {
        let kernels = try Self.kernels()
        let gpu = try #require(kernels.grainV5?.field)
        let cases: [(String, EffectsFrame, Int, Int)] = [
            ("identity full region", EffectsFrame(sourceWidth: 6960, sourceHeight: 4640, outputWidth: 6960, outputHeight: 4640, originX: 1003, originY: 707), 47, 65),
            ("identity at the corner (lattice beyond the frame)", EffectsFrame.whole(imageWidth: 6960, imageHeight: 4640), 100, 65),
            ("fit 0.368, Size 18", EffectsFrame.whole(imageWidth: 2561, imageHeight: 1707, sourceWidth: 6960, sourceHeight: 4640).at(originX: 311, originY: 97), 18, 36),
            ("60% crop full, Size 100", ADR103GrainV4Tests.centredCrop(originX: 1500, originY: 900), 100, 100),
            ("+7.5° full, 1 turn + flip, Size 28", ADR103GrainV4Tests.angledFrame(turns: 1, flip: true, originX: 2000, originY: 3001), 28, 55),
            ("+7.5° fit, 3 turns, Size 75", ADR103GrainV4Tests.angledFrame(turns: 3, scale: 0.368, originX: 131, originY: 517), 75, 50),
        ]
        let width = 301, height = 203
        var report: [[String: Any]] = []
        for (name, frame, size, roughness) in cases {
            let plan = GrainV5Model(amount: 30, size: size, roughness: roughness).plan
            let spec = GrainFieldSpec(seed: Self.seed, size: size, roughness: roughness, frame: frame, version: 5)
            let extent = CGRect(x: 0, y: 0, width: width, height: height)
            for form in [GrainFieldV5Float32Plan.Form.difference, .identity] {
                let twin = GrainFieldV5Float.values(spec, plan: GrainFieldV5Float32Plan(plan, spec: spec, form: form), x: frame.originX, y: frame.originY,
                                                    width: width, height: height)
                let before = GrainFieldV5Processor.statistics.withLock { $0 }
                let field = try DevelopGraph.grainFieldImageV5(spec, plan: plan, extent: extent, frame: frame, gpu: gpu, form: form)
                let exported = Self.render(field, Self.renderContext.exportGraphContext)
                let developed = Self.render(field, Self.renderContext.graphContext)
                let after = GrainFieldV5Processor.statistics.withLock { $0 }
                #expect(after.gpu >= before.gpu + 2 && after.cpu == before.cpu, "\(name): generated on the GPU in both contexts")
                let e = stride(from: 0, to: exported.count, by: 4).map { exported[$0] }
                let d = stride(from: 0, to: developed.count, by: 4).map { developed[$0] }
                let differing = zip(e, twin).filter { $0.bitPattern != $1.bitPattern }.count
                #expect(differing == 0, "\(name) \(form): \(differing) values differ from the twin")
                #expect(d.map(\.bitPattern) == e.map(\.bitPattern), "\(name) \(form): Develop reads back the export's float32 bits")
                if form == GrainFieldV5Float32Plan.productForm {
                    let cpuBefore = GrainFieldV5Processor.statistics.withLock { $0.cpu }
                    let fallback = Self.render(try DevelopGraph.grainFieldImageV5(spec, plan: plan, extent: extent, frame: frame, gpu: nil, form: form),
                                               Self.renderContext.exportGraphContext)
                    #expect(GrainFieldV5Processor.statistics.withLock { $0.cpu } > cpuBefore, "\(name): the fallback ran on the CPU")
                    #expect(stride(from: 0, to: fallback.count, by: 4).map { fallback[$0].bitPattern } == twin.map(\.bitPattern), "\(name): CPU fallback")
                    let reference = GrainFieldV5.values(spec, plan: plan, x: frame.originX, y: frame.originY, width: width, height: height)
                    report.append(["case": name, "values": twin.count, "differing": differing,
                                   "twinVsFloat64": zip(twin, reference).map { abs(Double($0) - $1) }.max() ?? 0])
                }
            }
        }
        writeADR144GrainEvidence("field-gpu-equals-twin.json", ["cases": report])
    }

    // MARK: A-U6 on the GPU, identity

    @Test("A-U6 (GPU): flat black stays exactly 0 for every golden case in both contexts; no NaN/Inf on extreme inputs; Amount 0 adds no node",
          .enabled(if: photoImagingMetallib != nil))
    func safetyGPU() throws {
        let kernels = try Self.kernels()
        var extreme: [Double] = []
        for value in [1e3, -1e3, 1e-30, -1e-30, 0, 0.5, -0.25, 64, 1e-12, 3.0e4] { extreme += [value, value, value] }
        extreme += [1e3, 0, -1e3, -0.5, 2, 1e-30, 0.18, -1e-30, 1e3]
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        while extreme.count < 32 * 32 * 3 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            extreme.append(Double(state >> 11) * 0x1p-53 * 10 - 2)
        }
        let frame = EffectsFrame.whole(imageWidth: 32, imageHeight: 32)
        var cases = 0
        for entry in GrainV5Golden.plans {
            let model = GrainV5Golden.model(entry)
            let black = try Self.grain(Self.image([Double](repeating: 0, count: 32 * 32 * 3), width: 32, height: 32), model, frame: frame, kernels: kernels)
            for context in [Self.renderContext.exportGraphContext, Self.renderContext.graphContext] {
                let out = Self.render(black, context)
                #expect(stride(from: 0, to: out.count, by: 4).allSatisfy { out[$0] == 0 && out[$0 + 1] == 0 && out[$0 + 2] == 0 }, "flat black \(model)")
                let wild = Self.render(try Self.grain(Self.image(extreme, width: 32, height: 32), model, frame: frame, kernels: kernels), context)
                #expect(wild.allSatisfy { $0.isFinite }, "NaN/Inf at \(model)")
            }
            cases += 1
        }
        let input = Self.image(Self.darkBright(16), width: 16, height: 16)
        let identity = try Self.grain(input, GrainV5Model(amount: 0, size: 100, roughness: 50), frame: .whole(imageWidth: 16, imageHeight: 16), kernels: kernels)
        #expect(identity === input, "Amount 0: no node")
        writeADR144GrainEvidence("safety-gpu.json", ["flatBlackCases": cases, "finite": true, "amountZeroNoNode": true])
    }

    // MARK: A-U7

    /// A synthetic photo-like image (positive, textured), `width × height`.
    static func texture(width: Int, height: Int) -> [Double] {
        var values = [Double](repeating: 0, count: width * height * 3)
        for y in 0..<height { for x in 0..<width { for c in 0..<3 {
            let base = 0.02 + 0.6 * (0.5 + 0.5 * sin(Double(x) / 17.3 + Double(c))) * (0.5 + 0.5 * cos(Double(y) / 23.1 - Double(c) / 2))
            values[(y * width + x) * 3 + c] = (x / 40 + y / 40) % 3 == 0 ? 0.004 * base : base + 0.05 * sin(Double(x * 13 + y * 7 + c * 5))
        } } }
        return values
    }

    @Test("A-U7 (export context): whole vs 512-row bands vs 97x61 tiles vs separate region graphs with r_b halos (bands as the tiled export cuts them) are bit-identical; re-import gives the same bytes",
          .enabled(if: photoImagingMetallib != nil))
    func tilingGPU() throws {
        let kernels = try Self.kernels()
        let width = 640, height = 1100
        let values = Self.texture(width: width, height: height)
        let full = Self.image(values, width: width, height: height)
        let frame = EffectsFrame.whole(imageWidth: width, imageHeight: height)
        let context = Self.renderContext.exportGraphContext
        var report: [[String: Any]] = []
        for model in [GrainV5Model(amount: 30, size: 47, roughness: 65), GrainV5Model(amount: 100, size: 100, roughness: 100),
                      GrainV5Model(amount: 15, size: 18, roughness: 36)] {
            let output = try Self.grain(full, model, frame: frame, kernels: kernels)
            let whole = Self.render(output, context)
            func tiled(_ rows: Int, _ columns: Int) -> [Float] {
                var out = [Float](repeating: .nan, count: width * height * 4)
                var top = 0
                while top < height {
                    let h = min(rows, height - top)
                    var left = 0
                    while left < width {
                        let w = min(columns, width - left)
                        let tile = Self.render(output, context, bounds: CGRect(x: left, y: height - top - h, width: w, height: h))
                        for row in 0..<h { for k in 0..<(w * 4) { out[((top + row) * width + left) * 4 + k] = tile[row * w * 4 + k] } }
                        left += w
                    }
                    top += h
                }
                return out
            }
            #expect(tiled(512, width).map(\.bitPattern) == whole.map(\.bitPattern), "\(model): bands of one render")
            #expect(tiled(61, 97).map(\.bitPattern) == whole.map(\.bitPattern), "\(model): tiles of one render")
            // Separate graphs: a window of the source with r_b real pixels around it (clipped to the frame), the frame's origin.
            let halo = model.blurHalo
            func separate(_ x: Int, _ y: Int, _ w: Int, _ h: Int) throws -> [Float] {
                let left = max(0, x - halo), top = max(0, y - halo), right = min(width, x + w + halo), bottom = min(height, y + h + halo)
                var part: [Double] = []
                for row in top..<bottom { part += values[((row * width + left) * 3)..<((row * width + right) * 3)] }
                let image = Self.image(part, width: right - left, height: bottom - top)
                let out = try Self.grain(image, model, frame: frame.at(originX: left, originY: top), kernels: kernels)
                return Self.render(out, context, bounds: CGRect(x: x - left, y: (bottom - top) - (y - top) - h, width: w, height: h))
            }
            func expected(_ x: Int, _ y: Int, _ w: Int, _ h: Int) -> [Float] {
                var out: [Float] = []
                for row in y..<(y + h) { out += whole[((row * width + x) * 4)..<((row * width + x + w) * 4)] }
                return out
            }
            var regions = 0
            for (x, y, w, h) in [(0, 0, 640, 512), (0, 512, 640, 512), (0, 1024, 640, 76), (101, 333, 197, 367), (0, 0, 97, 61), (543, 1039, 97, 61),
                                 (300, 600, 1, 1)] {
                #expect(try separate(x, y, w, h).map(\.bitPattern) == expected(x, y, w, h).map(\.bitPattern), "\(model): region (\(x), \(y), \(w), \(h))")
                regions += 1
            }
            // Re-import / virtual copy: a new image, model and graph from the same values give the same bytes.
            let again = try Self.grain(Self.image(values, width: width, height: height), GrainV5Model(amount: model.amount, size: model.size, roughness: model.roughness),
                                       frame: EffectsFrame.whole(imageWidth: width, imageHeight: height), kernels: kernels)
            #expect(Self.render(again, context).map(\.bitPattern) == whole.map(\.bitPattern), "\(model): re-import")
            report.append(["case": "\(model.amount)/\(model.size)/\(model.roughness)", "blurHalo": halo, "separateRegions": regions, "differing": 0])
        }
        writeADR144GrainEvidence("A-U7-tiling-gpu.json", ["cases": report])
    }

    // MARK: D-G2 on the GPU

    /// Float32 Rec.2020 inputs whose ProPhoto channels, computed exactly as `trGrainApplyV5` does (float32 uniforms,
    /// `fma(r.z, c.z, fma(r.y, c.y, r.x * c.x))`), are all at most `target`, with channel 0 exactly `target` when one is found
    /// near the analytic inverse (a search of ±12 float32 steps per component).
    static func inputs(proPhoto target: Float, count: Int) -> (rgb: [Float], exactHits: Int) {
        let r2p = CurveV2Domain.rec2020ToProPhoto.map { $0.map { Float($0) } }
        func pro(_ c: [Float]) -> [Float] {
            r2p.map { m in (m[0] * c[0]).addingProduct(m[1], c[1]).addingProduct(m[2], c[2]) }
        }
        let base = GrainOperatorV5.multiply(CurveV2Domain.proPhotoToRec2020, (Double(target), Double(target), Double(target)))
        var found: [Float] = []
        var hits = 0
        var seed: UInt64 = 0x2545_F491_4F6C_DD1D
        for _ in 0..<count {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let jitter = count > 1 ? Int(seed >> 59) - 16 : 0   // vary the starting point per pixel
            var best: [Float]?
            search: for dr in -12...12 {
                for dg in -12...12 {
                    for db in -12...12 {
                        func step(_ v: Double, _ k: Int) -> Float {
                            var f = Float(v)
                            for _ in 0..<abs(k) { f = k > 0 ? f.nextUp : f.nextDown }
                            return f
                        }
                        let c = [step(base.0, dr + jitter), step(base.1, dg), step(base.2, db)]
                        let p = pro(c)
                        if p.allSatisfy({ $0 <= target }) && p[0] == target && p.allSatisfy({ $0 > 0 }) { best = c; break search }
                    }
                }
            }
            if let best { found += best; hits += 1 } else {
                // Fall back to the analytic inverse scaled just below the target (every channel ≤ ε).
                found += [Float(base.0 * 0.999), Float(base.1 * 0.999), Float(base.2 * 0.999)]
            }
        }
        return (found, hits)
    }

    @Test("D-G2 (GPU): channels at ε (computed exactly as the kernel does) pass unchanged; at ε·(1 + 2⁻²⁰) the gain applies and matches the Float64 reference within 1e-4; flat black stays 0",
          .enabled(if: photoImagingMetallib != nil))
    func epsilonGPU() throws {
        let kernels = try Self.kernels()
        let epsilon = Float(GrainV5Model.gainEpsilon)
        #expect(Double(epsilon) == GrainV5Model.gainEpsilon)
        let n = 16
        let one = Self.inputs(proPhoto: epsilon, count: 1)
        #expect(one.exactHits == 1, "found an input whose kernel-computed ProPhoto channel 0 is exactly ε (the others ≤ ε)")
        let at = (rgb: (0..<(n * n)).flatMap { _ in one.rgb }, exactHits: one.exactHits)
        let aboveTarget = epsilon * (1 + 0x1p-20)
        let above = GrainOperatorV5.multiply(CurveV2Domain.proPhotoToRec2020, (Double(aboveTarget), Double(aboveTarget), Double(aboveTarget)))
        let aboveRGB = (0..<(n * n)).flatMap { _ in [Float(above.0), Float(above.1), Float(above.2)] }
        let frame = EffectsFrame.whole(imageWidth: n, imageHeight: n)
        var rows: [[String: Any]] = []
        for model in [GrainV5Model(amount: 30, size: 18, roughness: 35), GrainV5Model(amount: 25, size: 0, roughness: 0),
                      GrainV5Model(amount: 15, size: 18, roughness: 36), GrainV5Model(amount: 50, size: 100, roughness: 50)] {
            // At ε (no blur-mix: its float32 accumulation is the declared residue D-G2 does not cover): the gain does not
            // apply; the output is the ProPhoto round trip of the input, never lifted (a gain at c = ε would move it by
            // orders of magnitude more than the round trip's rounding).
            if model.blurHalo == 0 {
                let atImage = Self.image(at.rgb.map(Double.init), width: n, height: n)
                for context in [Self.renderContext.exportGraphContext, Self.renderContext.graphContext] {
                    let out = Self.rgb(Self.render(try Self.grain(atImage, model, frame: frame, kernels: kernels), context))
                    let lift = zip(out, at.rgb.map(Double.init)).map { abs($0 - $1) }.max() ?? .infinity
                    #expect(lift <= 1e-12, "\(model) at ε: moved by \(lift)")
                    rows.append(["case": "\(model.amount)/\(model.size)/\(model.roughness) at eps", "maxChange": lift])
                }
            }
            // Above ε: the gain applies; the GPU matches the Float64 reference on the same float32 inputs.
            let aboveImage = Self.image(aboveRGB.map(Double.init), width: n, height: n)
            let reference = GrainV5Blur.render(aboveRGB.map(Double.init), width: n, height: n, model: model, seed: Self.seed)
            for context in [Self.renderContext.exportGraphContext, Self.renderContext.graphContext] {
                let out = Self.rgb(Self.render(try Self.grain(aboveImage, model, frame: frame, kernels: kernels), context))
                let moved = zip(out, aboveRGB.map(Double.init)).map { abs($0 - $1) }.max() ?? 0
                let error = Self.maxDifference(out, reference)
                // Pass-through would move it by the round trip's rounding only (≤ 1e-12, as at ε); the knee (V_k > 0) makes the
                // gain small there, so the bar is relative to ε.
                #expect(moved > 1e-2 * Double(epsilon), "\(model) above ε: the gain applies (moved \(moved))")
                #expect(error <= 1e-4, "\(model) above ε: GPU vs Float64 \(error)")
                rows.append(["case": "\(model.amount)/\(model.size)/\(model.roughness) above eps", "maxChange": moved, "vsFloat64": error])
            }
            let black = Self.render(try Self.grain(Self.image([Double](repeating: 0, count: n * n * 3), width: n, height: n), model, frame: frame,
                                                   kernels: kernels), Self.renderContext.exportGraphContext)
            #expect(stride(from: 0, to: black.count, by: 4).allSatisfy { black[$0] == 0 && black[$0 + 1] == 0 && black[$0 + 2] == 0 })
        }
        writeADR144GrainEvidence("D-G2-epsilon-gpu.json", ["exactHits": at.exactHits, "pixels": n * n, "cases": rows])
    }

    // MARK: A-U8

    @Test("A-U8 precision: every grain v5 intermediate (field, blur horizontal pass, blur-mix, gain output) read back from the Develop (half working format) context equals the export context's float32 bits; loads at rgbHandoffFormat; the field processor is float32",
          .enabled(if: photoImagingMetallib != nil))
    func precisionDevelop() throws {
        let kernels = try Self.kernels()
        let grain = try #require(kernels.grainV5)
        #expect(GrainFieldV5Processor.outputFormat == .Rf, "the field processor's output is one float32 channel (a processor keeps it float32)")
        // Kernel loads of the grain v5 sources: each at rgbHandoffFormat (the ADR-143 guard scans all sources; this pins ours).
        let source = try String(contentsOf: repositoryRoot.appending(path: "Packages/PhotoCore/Sources/PhotoImaging/Operators/GrainV5.swift"), encoding: .utf8)
        for function in ["trGrainApplyV5", "trGrainV5BlurH", "trGrainV5BlurV"] {
            #expect(source.contains("functionName: \"\(function)\"") && source.components(separatedBy: "functionName: \"\(function)\"").count == 2,
                    "\(function) loaded once")
        }
        #expect(source.components(separatedBy: "outputPixelFormat: PhotoImagingKernels.rgbHandoffFormat").count - 1 == 3)
        let n = 96, values = Self.darkBright(n)
        let input = Self.image(values, width: n, height: n)
        let frame = EffectsFrame.whole(imageWidth: n, imageHeight: n)
        var report: [[String: Any]] = []
        for model in [GrainV5Model(amount: 30, size: 47, roughness: 65), GrainV5Model(amount: 100, size: 100, roughness: 100), GrainV5Model(amount: 15, size: 18, roughness: 36)] {
            let plan = model.plan
            let spec = GrainFieldSpec(seed: Self.seed, size: model.size, roughness: model.roughness, frame: frame, version: 5)
            var stages: [(String, CIImage)] = [
                ("field", try DevelopGraph.grainFieldImageV5(spec, plan: plan, extent: input.extent, frame: frame, gpu: grain.field)),
                ("output", try Self.grain(input, model, frame: frame, kernels: kernels)),
            ]
            if let passes = try DevelopGraph.grainV5BlurPasses(input, plan: plan, frame: frame, kernels: grain) {
                stages += [("blur horizontal", passes.horizontal), ("blur-mix", passes.mixed)]
                // The blur-mix against its Float64 reference (float32 rounding only).
                let reference = GrainV5Blur.mix(values, width: n, height: n, plan: plan)
                let error = Self.maxDifference(Self.rgb(Self.render(passes.mixed, Self.renderContext.graphContext)), reference)
                #expect(error <= 1e-6, "\(model): blur-mix vs Float64 \(error)")
            }
            for (name, image) in stages {
                let exported = Self.render(image, Self.renderContext.exportGraphContext)
                let developed = Self.render(image, Self.renderContext.graphContext)
                let differing = zip(exported, developed).filter { $0.bitPattern != $1.bitPattern }.count
                #expect(differing == 0, "\(model) \(name): \(differing) values differ between Develop and export")
                // A half store would leave at most 11 significant bits: count values that need more (float32 really held).
                let wide = exported.filter { $0.isFinite && $0 != 0 && Float(Float16($0)) != $0 }.count
                report.append(["case": "\(model.amount)/\(model.size)/\(model.roughness)", "stage": name, "differing": differing, "valuesBeyondHalf": wide])
                #expect(wide > 0 || name == "none", "\(model) \(name): values carry more than half precision")
            }
        }
        writeADR144GrainEvidence("A-U8-precision.json", ["stages": report])
    }

    // MARK: Ruling Q1 measurement

    @Test("Ruling Q1 (measured): lattice bytes of the field requests of a 32 MP export render and of a 100 % region render",
          .enabled(if: photoImagingMetallib != nil))
    func latticeMemoryMeasured() throws {
        let kernels = try Self.kernels()
        let gpu = try #require(kernels.grainV5?.field)
        var report: [[String: Any]] = []
        let r7 = EffectsFrame.whole(imageWidth: 6960, imageHeight: 4640)
        let margin = ViewGeometry.panMargin + ViewGeometry.outputOperatorHalo + ViewGeometry.grainV5BlurHaloBound
        let cases: [(String, EffectsFrame, Int, Int)] = [
            ("32 MP export (6960x4640, whole frame)", r7, 6960, 4640),
            ("100 % region (2560x1600 canvas + pan margin + halo)", r7.at(originX: 2000, originY: 1500), 2560 + 2 * margin, 1600 + 2 * margin),
        ]
        for (name, frame, width, height) in cases {
            let model = GrainV5Model(amount: 50, size: 100, roughness: 65)
            let spec = GrainFieldSpec(seed: Self.seed, size: model.size, roughness: model.roughness, frame: frame, version: 5)
            let field = try DevelopGraph.grainFieldImageV5(spec, plan: model.plan, extent: CGRect(x: 0, y: 0, width: width, height: height), frame: frame, gpu: gpu)
            GrainFieldV5Processor.statistics.withLock { $0 = GrainFieldV5Processor.Statistics() }
            var out = [Float](repeating: 0, count: width * height)
            let started = Date()
            out.withUnsafeMutableBytes { raw in
                Self.renderContext.exportGraphContext.render(field, toBitmap: raw.baseAddress!, rowBytes: width * 4, bounds: field.extent, format: .Rf, colorSpace: nil)
            }
            let seconds = Date().timeIntervalSince(started)
            let statistics = GrainFieldV5Processor.statistics.withLock { $0 }
            #expect(statistics.gpu >= 1 && out.allSatisfy { $0.isFinite })
            report.append(["case": name, "pixels": width * height, "requests": statistics.gpu + statistics.cpu, "largestRequestPixels": statistics.largestRegionPixels,
                           "largestLatticeBytes": statistics.largestLatticeBytes, "largestLatticeMiB": Double(statistics.largestLatticeBytes) / 1_048_576,
                           "totalLatticeBytes": statistics.totalLatticeBytes, "seconds": seconds, "note": "timing report-only (shared Mac)"])
        }
        writeADR144GrainEvidence("lattice-memory-measured.json", ["cases": report])
    }
}
