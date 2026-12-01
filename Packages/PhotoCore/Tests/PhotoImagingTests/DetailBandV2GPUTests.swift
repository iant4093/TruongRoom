import CoreGraphics
import CoreImage
import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@_spi(Testing) @testable import PhotoImaging

/// OP-DETAIL-BAND-2 (`detailBand` v2, ADR-095) on the GPU: the Core Image kernels against the
/// Float64 CPU reference (T-PREC, float32 export path and half-float graph path), whole frame
/// against 64-aligned 512-row bands (T-TILE, bit for bit), the region of interest within R_dep,
/// the graph's version dispatch (v1 stays renderable) and the engine (v2 needs no analysis).
/// The kernel library comes from Scripts/test-unit.sh.
@Suite("detailBand v2 (GPU): kernels against the CPU reference, bands, ROI, graph versions, engine", .serialized)
struct DetailBandV2GPUTests {
    static func values(texture: Int = 0, clarity: Int = 0) throws -> DetailBandValues {
        try DetailBandValues(texture: texture, clarity: clarity, version: 2)
    }

    static func local(_ image: CIImage, frame: DetailBandOperator.Placement) -> LocalFilterContext {
        LocalFilterContext(frame: LocalFilterFrame(scale: 1, extent: image.extent, frameWidth: frame.frameWidth, frameHeight: frame.frameHeight,
                                                   originX: frame.originX, originY: frame.originY))
    }

    @Test("T-PREC: the v2 kernels against the CPU reference: |ΔL′| ≤ 1e-3 EV (float32 export path) and ≤ 2e-3 EV (half-float graph path); frames 2560–9600, regions at odd origins")
    func kernelAgainstCPU() throws {
        let kernels = try S13DetailOperatorTests.kernels()
        let width = 80, height = 60
        let rgb = S14DetailBandOperatorTests.structured(width: width, height: height, seed: 0x9E92)
        let image = Pixels.image(S13Image.rgba(rgb), width: width, colorSpace: WorkingSpaces.linearRec2020)
        let context = S04ExposureAndKernelTests.renderContext
        var report: [String: Double] = [:]
        // Diagnosis (TR_DBV2_DIAG=1): per-pixel input L, CPU ΔL and the GPU's output L per case and context.
        let diagnose = ProcessInfo.processInfo.environment["TR_DBV2_DIAG"] == "1"
        var dump: [String: Any] = [:]
        let cases: [(Int, Int, DetailBandOperator.Placement)] = [
            (50, 0, .init(frameWidth: 6960, frameHeight: height)), (-100, 0, .init(frameWidth: 2560, frameHeight: height)),
            (0, 100, .init(frameWidth: 2560, frameHeight: 1707)), (100, 100, .init(frameWidth: 6960, frameHeight: 4640)),
            (40, -60, .init(frameWidth: 6960, frameHeight: 4640, originX: 3000, originY: 2000)),
            (11, -12, .init(frameWidth: 2560, frameHeight: 1707, originX: 1201, originY: 803)),
            (-100, 100, .init(frameWidth: 9600, frameHeight: 6400, originX: 4101, originY: 3057)),
        ]
        for (texture, clarity, frame) in cases {
            let values = try Self.values(texture: texture, clarity: clarity)
            let cpu = DetailBandPyramidOperator(values, renderLongEdge: max(frame.frameWidth, frame.frameHeight))
                .apply(rgb: rgb, width: width, height: height, placement: frame)
            let output = try DevelopGraph.applyDetailBandV2(values, to: image, local: Self.local(image, frame: frame), kernels: kernels)
            for (name, graphContext, bound) in [("float", context.exportGraphContext, 1e-3), ("half", context.graphContext, 2e-3)] {
                let gpu = Pixels.renderFloat(output, context: graphContext, width: width, height: height, colorSpace: WorkingSpaces.linearRec2020)
                var worst = 0.0
                var gpuL = [Double](repeating: 0, count: width * height)
                for pixel in 0..<(width * height) {
                    let l = DetailBandOperator.logLuminance(Double(gpu[pixel * 4]), Double(gpu[pixel * 4 + 1]), Double(gpu[pixel * 4 + 2]))
                    gpuL[pixel] = l
                    worst = max(worst, abs(l - cpu.outputLogLuminance[pixel]))
                    #expect(gpu[pixel * 4 + 3] == 1, "alpha unchanged")
                }
                if diagnose {
                    let key = "t\(texture)-c\(clarity)-\(frame.frameWidth)x\(frame.frameHeight)+\(frame.originX),\(frame.originY)"
                    dump[key + "-" + name] = ["gpuL": gpuL, "cpuL": cpu.outputLogLuminance, "cpuDelta": cpu.delta,
                                              "inputL": cpu.logLuminance, "width": width, "height": height]
                }
                #expect(worst <= bound, "t\(texture) c\(clarity) frame \(frame.frameWidth)×\(frame.frameHeight)+\(frame.originX),\(frame.originY) \(name): \(worst) EV")
                report["\(name)-t\(texture)-c\(clarity)-\(frame.frameWidth)+\(frame.originX),\(frame.originY)"] = worst
            }
            let effect = cpu.delta.map(abs).max() ?? 0
            #expect(effect > 1e-4, "the case exercises the operator (max |ΔL| \(effect))")
        }
        writeS14Evidence("v2-T-PREC.json", report)
        if diagnose { writeS14Evidence("v2-T-PREC-diag.json", dump) }
    }

    @Test("T-TILE (GPU): v2 rendered whole equals 512-row bands bit for bit (float32 export path; a region at (2048, 1000) of a 6960 px frame, ℓmax 5)")
    func gpuBands() throws {
        let kernels = try S13DetailOperatorTests.kernels()
        let width = 96, height = 1300
        let rgb = S14DetailBandOperatorTests.structured(width: width, height: height, seed: 0x7124)
        let image = Pixels.image(S13Image.rgba(rgb), width: width, colorSpace: WorkingSpaces.linearRec2020)
        let frame = DetailBandOperator.Placement(frameWidth: 6960, frameHeight: 4640, originX: 2048, originY: 1000)
        let output = try DevelopGraph.applyDetailBandV2(try Self.values(texture: 100, clarity: -70), to: image,
                                                        local: Self.local(image, frame: frame), kernels: kernels)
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
        writeS14Evidence("v2-T-TILE-gpu.json", ["width": width, "height": height, "bandRows": 512, "differingValues": differing])
    }

    @Test("ROI: a 64-aligned 512-row band of a 6960×4640 frame reads at most R_dep = 256 rows beyond its own (512 at 9600 px); mirrored reads stay in the image")
    func regionOfInterest() throws {
        let kernels = try S13DetailOperatorTests.kernels()
        for (width, height, radius) in [(6960, 4640, 256), (9600, 6400, 512), (2560, 1707, 128)] {
            #expect(DetailBandPyramid.dependencyRadius(renderLongEdge: max(width, height)) == radius)
            let image = CIImage(color: CIColor(red: 0.2, green: 0.3, blue: 0.1, alpha: 1)).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
            let frame = DetailBandOperator.Placement(frameWidth: width, frameHeight: height)
            let output = try DevelopGraph.applyDetailBandV2(try Self.values(texture: 100, clarity: 100), to: image,
                                                            local: Self.local(image, frame: frame), kernels: kernels)
            for firstRow in [0, 512, 1024, height - 512 - (height % 512 == 0 ? 0 : height % 512)] {
                #expect(firstRow % DetailBandPyramid.alignment == 0)
                // Top-down rows [firstRow, firstRow + 512) are Core Image y [height − firstRow − 512, height − firstRow).
                let band = CGRect(x: 0, y: height - firstRow - 512, width: width, height: 512)
                let roi = output.regionOfInterest(for: image, in: band)
                let allowed = band.insetBy(dx: -CGFloat(radius), dy: -CGFloat(radius)).intersection(image.extent)
                #expect(allowed.contains(roi.intersection(image.extent)) && roi.contains(band), "\(width) band \(firstRow): \(roi)")
            }
        }
    }

    @Test("The graph: v2 values compile to a detailBand node and render without an analysis; v1 values keep OP-DETAIL-BAND-1 (Clarity still needs its coefficients); identity is a bypass")
    func graphVersions() throws {
        let kernels = try S13DetailOperatorTests.kernels()
        let width = 64, height = 48
        let rgb = S14DetailBandOperatorTests.structured(width: width, height: height, seed: 0x6A6A)
        let image = Pixels.image(S13Image.rgba(rgb), width: width, colorSpace: WorkingSpaces.linearRec2020)
        let frame = DetailBandOperator.Placement(frameWidth: 2560, frameHeight: 1707, originX: 640, originY: 448)
        let local = Self.local(image, frame: frame)
        let v2 = DevelopValues(exposure: .clamping(hundredths: 37), detailBand: try Self.values(texture: 30, clarity: 40))
        #expect(DevelopGraph.nodes(v2) == [.exposure(hundredths: 37), .detailBand(v2.detailBand)])
        let rendered = try DevelopGraph.apply(v2, to: image, kernels: kernels, local: local)
        let exposed = DevelopGraph.apply(exposure: v2.exposure, to: image)
        let direct = try DevelopGraph.applyDetailBandV2(v2.detailBand, to: exposed, local: local, kernels: kernels)
        let context = S04ExposureAndKernelTests.renderContext.exportGraphContext
        let a = Pixels.renderFloat(rendered, context: context, width: width, height: height, colorSpace: WorkingSpaces.linearRec2020)
        let b = Pixels.renderFloat(direct, context: context, width: width, height: height, colorSpace: WorkingSpaces.linearRec2020)
        #expect(zip(a, b).allSatisfy { $0.bitPattern == $1.bitPattern }, "the graph runs v2 on the exposure output")
        let v1 = DevelopValues(detailBand: try DetailBandValues(texture: 30, clarity: 40, version: 1))
        #expect(caughtPhotoError { _ = try DevelopGraph.apply(v1, to: image, kernels: kernels, local: local) }?.code == .invalidInput,
                "v1 Clarity without the analysis coefficients is still refused")
        let v1Texture = DevelopValues(detailBand: try DetailBandValues(texture: 30, version: 1))
        let v2Texture = DevelopValues(detailBand: try Self.values(texture: 30))
        let one = Pixels.renderFloat(try DevelopGraph.apply(v1Texture, to: image, kernels: kernels, local: local), context: context,
                                     width: width, height: height, colorSpace: WorkingSpaces.linearRec2020)
        let two = Pixels.renderFloat(try DevelopGraph.apply(v2Texture, to: image, kernels: kernels, local: local), context: context,
                                     width: width, height: height, colorSpace: WorkingSpaces.linearRec2020)
        #expect(zip(one, two).contains { $0 != $1 }, "versions 1 and 2 are different operators")
        #expect(try DevelopGraph.apply(DevelopValues(detailBand: .identity), to: image, kernels: kernels, local: local) === image)
        #expect(caughtPhotoError { _ = try DevelopGraph.apply(v2Texture, to: image, kernels: kernels) }?.code == .invalidInput,
                "no frame: never rendered at a guessed scale")
        #expect(caughtPhotoError { _ = try DevelopGraph.apply(v2Texture, to: image, kernels: nil, local: local) }?.code == .resourceUnavailable)
    }

    @Test("Engine: v2 Clarity and Texture render with no analysis (none computed); a v1 recipe's Clarity still computes it once")
    func engineNeedsNoAnalysis() async throws {
        _ = try S13DetailOperatorTests.kernels()
        let engine = try S13DetailOperatorTests.engine()
        defer { engine.shutdown() }
        let source = S08WhiteBalanceTests.source(43)
        _ = try engine.materializeTestPattern(for: source, width: 640, height: 426)
        var values = DevelopValues(detailBand: try Self.values(texture: 50, clarity: -20))
        let first = try await engine.render(S13DetailOperatorTests.request(source, values: values))
        #expect(first.identity.isExact)
        values.detailBand = values.detailBand.with(.clarity, 60)
        _ = try await engine.render(S13DetailOperatorTests.request(source, values: values))
        #expect(engine.statistics().clarityAnalysesComputed == 0, "version 2 never requests the clarity coefficients")
        values.detailBand = try DetailBandValues(texture: 50, clarity: -20, version: 1)
        _ = try await engine.render(S13DetailOperatorTests.request(source, values: values))
        #expect(engine.statistics().clarityAnalysesComputed == 1, "a version-1 recipe keeps OP-DETAIL-BAND-1")
        values.detailBand = values.detailBand.with(.clarity, 35)
        #expect(values.detailBand.version == 1, "an edit keeps version 1")
        _ = try await engine.render(S13DetailOperatorTests.request(source, values: values))
        #expect(engine.statistics().clarityAnalysesComputed == 1, "the edited v1 recipe still renders OP-DETAIL-BAND-1 (analysis reused)")
    }
}
