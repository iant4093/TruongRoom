import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import PhotoContracts
import PhotoDomain
import Testing
@_spi(Testing) @testable import PhotoImaging

/// S16 imaging, GPU half: `trGeometryResample`, `trComposeFill` and `trCoveragePremultiply`
/// through the graph, against the Float64 CPU reference and the independent oracle's fixtures
/// (G-5, G-7), the 100 % region path against the export tile path (G-5 second half), and the
/// node order with exposure and tone. Needs the kernel library (Scripts/test-unit.sh builds it);
/// the real-crop test needs the corpus and is NOT RUN without it.
@Suite("S16 imaging (GPU): geometry kernel vs CPU reference and oracle, tile = region", .serialized)
struct S16GeometryKernelTests {
    static let context = S04ExposureAndKernelTests.rawContext

    static func kernels() throws -> PhotoImagingKernels {
        let url = try #require(photoImagingMetallib, "run through Scripts/test-unit.sh (it builds PhotoImaging.metallib)")
        let kernels = try PhotoImagingKernels(metallibURL: url)
        _ = try #require(kernels.geometry, "the kernel library has no S16 geometry section")
        return kernels
    }

    /// An RGB raster (or a region of it) as an RGBAf image with α = 1, no color management.
    static func image(_ raster: GeometryRaster, region: PixelRect? = nil) -> CIImage {
        let rect = region ?? PixelRect(x: 0, y: 0, width: raster.width, height: raster.height)
        var rgba: [Float] = []
        rgba.reserveCapacity(rect.width * rect.height * 4)
        for y in rect.y..<rect.maxY {
            for x in rect.x..<rect.maxX {
                for channel in 0..<3 { rgba.append(Float(raster.clamped(x, y, channel))) }
                rgba.append(1)
            }
        }
        return Pixels.image(rgba, width: rect.width, colorSpace: nil)
    }

    /// `rect` (top-down pixels of an output `outputHeight` rows high) of `image` as RGBA floats, rows top-down.
    static func render(_ image: CIImage, rect: PixelRect, outputHeight: Int) -> [Float] {
        var out = [Float](repeating: .nan, count: rect.width * rect.height * 4)
        out.withUnsafeMutableBytes { raw in
            context.render(image, toBitmap: raw.baseAddress!, rowBytes: rect.width * 16,
                           bounds: CGRect(x: rect.x, y: outputHeight - rect.maxY, width: rect.width, height: rect.height), format: .RGBAf, colorSpace: nil)
        }
        return out
    }

    /// The brief's G-5 tolerance: 2⁻¹¹ relative plus one half-float ulp.
    static func briefTolerance(_ reference: Double) -> Double {
        abs(reference) / 2048 + Double(Float16(reference).ulp)
    }

    /// The rule the orchestrator accepted for phase 1 ("the brief's relative tolerance plus 4e-4 of
    /// the local tap range, … with the count beyond the brief's alone reported"; S16 brief,
    /// "Orchestrator decisions on S16 phase 1"): the float32 kernel's sample position could differ
    /// from the Float64 map by up to 2e-4 px. Since the batch B1-C lease pass the kernel multiplies
    /// its matrix exactly (position within 1e-6 px, ``S16GeometryReferenceTests/kernelPrecision()``)
    /// and the S16 and S16b tests assert the brief's tolerance ALONE (`beyondBrief == 0`); this term
    /// is kept only as the outer bound of S16's `beyondTolerance` count.
    static let positionAllowance = 4e-4

    struct Comparison: CustomStringConvertible {
        var worstColor = 0.0
        var worstAlpha = 0.0
        var compared = 0
        /// Beyond the brief's tolerance plus the position allowance (asserted to be 0).
        var beyondTolerance = 0
        /// Beyond the brief's relative tolerance alone (reported).
        var beyondBrief = 0

        /// Compares RGBA floats of the output rectangle `rect` with the reference's color and
        /// coverage; `source` and `plan` give the local range of the taps of each pixel.
        mutating func add(_ rgba: [Float], reference: GeometryReference.Output, source: GeometryRaster, plan: GeometryPlan, rect: PixelRect) {
            let width = reference.color.width
            let affine = plan.affine(surfaceWidth: source.width, surfaceHeight: source.height)
            for y in 0..<rect.height {
                for x in 0..<rect.width {
                    let pixel = (rect.y + y) * width + rect.x + x
                    let point = affine.source(GeometryPoint(x: Double(rect.x + x) + 0.5, y: Double(rect.y + y) + 0.5))
                    let baseX = Int((point.x - 0.5).rounded(.down)), baseY = Int((point.y - 0.5).rounded(.down))
                    for channel in 0..<3 {
                        var low = Double.infinity, high = -Double.infinity
                        for j in -1...2 {
                            for i in -1...2 {
                                let value = source.clamped(baseX + i, baseY + j, channel)
                                low = min(low, value)
                                high = max(high, value)
                            }
                        }
                        let expected = reference.color.samples[pixel * 3 + channel]
                        let difference = abs(Double(rgba[(y * rect.width + x) * 4 + channel]) - expected)
                        let brief = S16GeometryKernelTests.briefTolerance(expected)
                        worstColor = max(worstColor, difference)
                        compared += 1
                        if difference > brief { beyondBrief += 1 }
                        if !(difference <= brief + S16GeometryKernelTests.positionAllowance * (high - low)) { beyondTolerance += 1 }
                    }
                    worstAlpha = max(worstAlpha, abs(Double(rgba[(y * rect.width + x) * 4 + 3]) - reference.alpha[pixel]))
                }
            }
        }

        var description: String {
            "compared \(compared), worst color \(worstColor), worst alpha \(worstAlpha), beyond tolerance \(beyondTolerance), beyond the brief's alone \(beyondBrief)"
        }
    }

    // MARK: Review of the samples beyond the brief's tolerance alone (phase 2)

    /// `trGeometryResample`'s 4 × 4 sum in float32 at the kernel's own tap and fraction, in the kernel's order
    /// (weights from the fraction, rows of four, then the column of four). The GPU may fuse a multiply-add.
    static func kernelSum32(_ source: GeometryRaster, tapX: Float, tapY: Float, fx: Float, fy: Float, channel: Int) -> Float {
        let wx = CatmullRom.weights(fx), wy = CatmullRom.weights(fy)
        var total: Float = 0
        for j in 0..<4 {
            var line: Float = 0
            for i in 0..<4 { line += wx[i] * Float(source.clamped(Int(tapX) - 1 + i, Int(tapY) - 1 + j, channel)) }
            total += wy[j] * line
        }
        return total
    }

    /// One record per sample beyond the brief's tolerance alone (at most `limit`), for the phase-2 review the
    /// orchestrator's decision on S16 phase 1 asks for: where it is, what the brief allows there, and which part
    /// of the float32 kernel accounts for the difference —
    /// `positionPx` the kernel's sample position against the Float64 map; `fromPosition` what that moves the
    /// Float64 reference by; `fromArithmetic` the float32 sum against the Float64 sum at the kernel's own
    /// position; `gpuVersusModel` the GPU value against that float32 model of the kernel. `exact` is the
    /// Float64 map (nil: fill), `kernel` the kernel's float32 tap and fraction for an output pixel center.
    static func beyondBriefRecords(
        _ rgba: [Float], reference: GeometryReference.Output, source: GeometryRaster, rect: PixelRect, path: String, limit: Int = 400,
        exact: (GeometryPoint) -> GeometryPoint?, kernel: (Float, Float) -> (tapX: Float, tapY: Float, fx: Float, fy: Float)?
    ) -> [[String: Any]] {
        var records: [[String: Any]] = []
        let width = reference.color.width
        for y in 0..<rect.height {
            for x in 0..<rect.width {
                let pixel = (rect.y + y) * width + rect.x + x
                guard reference.alpha[pixel] > 0 else { continue }
                for channel in 0..<3 {
                    let expected = reference.color.samples[pixel * 3 + channel]
                    let got = Double(rgba[(y * rect.width + x) * 4 + channel])
                    let brief = briefTolerance(expected)
                    guard abs(got - expected) > brief, records.count < limit else { continue }
                    let q = GeometryPoint(x: Double(rect.x + x) + 0.5, y: Double(rect.y + y) + 0.5)
                    guard let point = exact(q), let k = kernel(Float(q.x), Float(q.y)) else { continue }
                    let kx = Double(k.tapX) + Double(k.fx) + 0.5, ky = Double(k.tapY) + Double(k.fy) + 0.5
                    let atKernel = GeometryReference.sample(source, at: GeometryPoint(x: kx, y: ky))[channel]
                    let model = Double(kernelSum32(source, tapX: k.tapX, tapY: k.tapY, fx: k.fx, fy: k.fy, channel: channel))
                    let baseX = Int((point.x - 0.5).rounded(.down)), baseY = Int((point.y - 0.5).rounded(.down))
                    var low = Double.infinity, high = -Double.infinity
                    for j in -1...2 { for i in -1...2 { let v = source.clamped(baseX + i, baseY + j, channel); low = min(low, v); high = max(high, v) } }
                    let clampedTap = baseX - 1 < 0 || baseY - 1 < 0 || baseX + 2 > source.width - 1 || baseY + 2 > source.height - 1
                    records.append([
                        "path": path, "outputX": rect.x + x, "outputY": rect.y + y, "channel": channel, "sourceX": point.x, "sourceY": point.y,
                        "expected": expected, "got": got, "difference": abs(got - expected), "briefTolerance": brief,
                        "tapLow": low, "tapHigh": high, "aTapIsClamped": clampedTap, "coverage": reference.alpha[pixel],
                        "positionPx": max(abs(kx - point.x), abs(ky - point.y)), "fromPosition": abs(atKernel - expected),
                        "fromArithmetic": abs(model - atKernel), "gpuVersusModel": abs(got - model),
                        "sameCellAsExact": Int(k.tapX) == baseX && Int(k.tapY) == baseY,
                    ])
                }
            }
        }
        return records
    }

    // MARK: Fixtures

    @Test("G-5, G-7: the GPU node equals the oracle's fixtures: color, coverage, the white compose; a pure turn or flip is bit-exact",
          .enabled(if: photoImagingMetallib != nil))
    func fixtures() throws {
        let kernels = try Self.kernels()
        let fixtures = try S16ImagingFixtures.load()
        var rows: [[String: Any]] = []
        for fixture in fixtures.resample {
            let crop = try fixture.crop.values
            let values = DevelopValues(crop: crop)
            let whole = PixelRect(x: 0, y: 0, width: fixture.width, height: fixture.height)
            let staged = try DevelopGraph.applyStages(values, to: Self.image(fixture.raster), surface: nil, anchor: nil, kernels: kernels)
            #expect(staged.outputSize?.width == fixture.width && staged.outputSize?.height == fixture.height, "\(fixture.name)")
            #expect(staged.plan?.isOpaque == fixture.opaque && (staged.coverage == nil) == fixture.opaque, "\(fixture.name)")
            #expect(staged.image.extent == CGRect(x: 0, y: 0, width: fixture.width, height: fixture.height), "\(fixture.name)")
            let node = Self.render(staged.image, rect: whole, outputHeight: fixture.height)
            let composed = Self.render(try DevelopGraph.apply(values, to: Self.image(fixture.raster), kernels: kernels), rect: whole, outputHeight: fixture.height)
            var worstColor = 0.0, worstAlpha = 0.0, worstComposed = 0.0
            for pixel in 0..<(fixture.width * fixture.height) {
                for channel in 0..<3 {
                    worstColor = max(worstColor, abs(Double(node[pixel * 4 + channel]) - fixture.color[pixel * 3 + channel]))
                    worstComposed = max(worstComposed, abs(Double(composed[pixel * 4 + channel]) - fixture.composed[pixel * 3 + channel]))
                }
                worstAlpha = max(worstAlpha, abs(Double(node[pixel * 4 + 3]) - fixture.alpha[pixel]))
                #expect(composed[pixel * 4 + 3] == 1, "\(fixture.name): the composed output is opaque")
            }
            #expect(worstColor <= 1e-4 && worstAlpha <= 1e-4 && worstComposed <= 1e-4, "\(fixture.name): \(worstColor) \(worstAlpha) \(worstComposed)")
            if fixture.opaque {
                #expect((0..<(fixture.width * fixture.height)).allSatisfy { node[$0 * 4 + 3] == 1 }, "\(fixture.name): α is exactly 1")
            }
            if crop.isFullFrame, crop.angleHundredths == 0 {
                let exact = (0..<(fixture.width * fixture.height)).allSatisfy { pixel in
                    (0..<3).allSatisfy { node[pixel * 4 + $0].bitPattern == Float(fixture.color[pixel * 3 + $0]).bitPattern }
                }
                #expect(exact, "\(fixture.name): a permutation of the texels, bit for bit")
            }
            rows.append(["case": fixture.name, "worstColor": worstColor, "worstAlpha": worstAlpha, "worstComposed": worstComposed])
        }
        writeS16Evidence("G-5-gpu-vs-oracle-fixtures.json", ["rows": rows, "tolerance": 1e-4])
    }

    @Test("G-7: fill is exactly linear white where coverage is 0; the premultiplied statistics image is (α·rgb, α)",
          .enabled(if: photoImagingMetallib != nil))
    func fillAndStatistics() throws {
        let kernels = try Self.kernels()
        let source = s16Texture(width: 64, height: 48)
        let values = DevelopValues(crop: try CropValues(angleHundredths: 1000, constrain: false))
        let plan = GeometryPlan(crop: values.crop, sourceWidth: 64, sourceHeight: 48)
        let reference = GeometryReference.resample(source, plan: plan)
        let whole = PixelRect(x: 0, y: 0, width: 64, height: 48)
        let staged = try DevelopGraph.applyStages(values, to: Self.image(source), surface: nil, anchor: nil, kernels: kernels)
        let composed = Self.render(try DevelopGraph.composed(staged, kernels: kernels), rect: whole, outputHeight: 48)
        let premultiplied = Self.render(try #require(DevelopGraph.coveragePremultiplied(staged, kernels: kernels)), rect: whole, outputHeight: 48)
        var white = 0
        let affine = plan.affine
        for pixel in 0..<(64 * 48) {
            let alpha = reference.alpha[pixel]
            let center = GeometryPoint(x: Double(pixel % 64) + 0.5, y: Double(pixel / 64) + 0.5)
            let distance = GeometryPlan.coverageDistance(source: affine.source(center), affine: affine, surfaceWidth: 64, surfaceHeight: 48)
            // Clearly outside (not within float32 noise of the ramp's end): exactly the fill.
            if distance < -0.51 {
                white += 1
                #expect(composed[pixel * 4] == 1 && composed[pixel * 4 + 1] == 1 && composed[pixel * 4 + 2] == 1 && composed[pixel * 4 + 3] == 1)
                #expect(premultiplied[pixel * 4] == 0 && premultiplied[pixel * 4 + 3] == 0)
            }
            #expect(abs(Double(premultiplied[pixel * 4 + 3]) - alpha) <= 1e-4)
            for channel in 0..<3 {
                #expect(abs(Double(premultiplied[pixel * 4 + channel]) - alpha * reference.color.samples[pixel * 3 + channel]) <= 2e-4)
            }
        }
        #expect(white > 50)
        // Compose after a later stage (the J overlay, an Option map): the coverage still comes from the node.
        let replaced = CIImage(color: CIColor(red: 0.25, green: 0.5, blue: 0.75)).cropped(to: staged.image.extent)
        let shown = Self.render(try DevelopGraph.composed(staged, color: replaced, kernels: kernels), rect: whole, outputHeight: 48)
        for pixel in stride(from: 0, to: 64 * 48, by: 7) {
            let alpha = reference.alpha[pixel]
            #expect(abs(Double(shown[pixel * 4]) - (alpha * 0.25 + (1 - alpha))) <= 2e-4, "pixel \(pixel)")
        }
        // An opaque plan has no coverage image and no compose stage.
        let inside = DevelopValues(crop: CropEditing.setAngle(1000, in: CropValues.identity.with(constrain: true), sourceWidth: 64, sourceHeight: 48))
        let opaque = try DevelopGraph.applyStages(inside, to: Self.image(source), surface: nil, anchor: nil, kernels: kernels)
        #expect(opaque.coverage == nil && DevelopGraph.coveragePremultiplied(opaque, kernels: kernels) == nil)
        #expect(try DevelopGraph.composed(opaque, kernels: kernels) === opaque.image)
    }

    // MARK: Engine statistics under fill

    @Test("Engine: under a rotation with fill the histogram counts covered pixels only, and the J indicators never mark the fill",
          .enabled(if: photoImagingMetallib != nil))
    func engineHistogramAndIndicatorsUnderFill() async throws {
        let engine = try S09AnalysisAutoHistogramTests.engine()
        defer { engine.shutdown() }
        let source = S09AnalysisAutoHistogramTests.source(116)
        _ = try engine.materializeTestPattern(for: source, width: 640, height: 426)
        func request(_ values: DevelopValues, _ name: String, clipIndicators: Bool = false) -> RenderRequest {
            RenderRequest(variantID: VariantID(), generation: 1, source: source, values: values,
                          recipeHash: TestDigester().sha256(of: Data(name.utf8)), quality: .fit,
                          view: ViewTransform(zoom: .fit, center: .center, canvasPixelWidth: 640, canvasPixelHeight: 426), region: nil,
                          diagnostic: .none, clipIndicators: clipIndicators, display: .sRGBFallback, inputTimestamp: nil)
        }
        let turned = try CropValues(angleHundredths: 1000, constrain: false)
        let plan = GeometryPlan(crop: turned, sourceWidth: 640, sourceHeight: 426)
        #expect(!plan.isOpaque && plan.outputWidth == 640 && plan.outputHeight == 426)

        // The histogram: the readback is 512 × 340; exactly the pixels whose coverage is at least one half count.
        let whole = try #require(await engine.histogram(request(DevelopValues(), "plain")))
        #expect(whole.sampleCount == 512 * 340 && whole.sampleCount == whole.width * whole.height)
        let filled = try #require(await engine.histogram(request(DevelopValues(crop: turned), "turned")))
        #expect(filled.width == 512 && filled.height == 340)
        // The Float64 plan's coverage at the readback's sample positions (nearest sampling of the 640 × 426 output).
        var covered = 0, ramp = 0
        for y in 0..<340 {
            for x in 0..<512 {
                let alpha = plan.coverage(outputX: min(639, Int((Double(x) + 0.5) * 640 / 512)), outputY: min(425, Int((Double(y) + 0.5) * 426 / 340)))
                if alpha >= 0.5 { covered += 1 }
                if alpha > 0.02, alpha < 0.98 { ramp += 1 }
            }
        }
        #expect(covered < 512 * 340 * 95 / 100 && covered > 512 * 340 * 3 / 4, "the fixture has fill: \(covered)")
        #expect(abs(filled.sampleCount - covered) <= ramp, "counted \(filled.sampleCount), covered \(covered) (± the \(ramp) ramp pixels)")
        #expect(filled.sampleCount < 512 * 340, "the white fill is not part of the photo")
        // The fill is white; were it counted, every fill pixel would be highlight-clipped in all three channels.
        #expect(filled.highlightClippedPixels <= whole.highlightClippedPixels, "\(filled.highlightClippedPixels) vs \(whole.highlightClippedPixels)")

        // The hosted test's order (batch B1-C: it counted every readback pixel there): the frame with the J indicators is
        // rendered first, on a canvas of another size, and the histogram of that same request is asked for afterwards.
        let hostedView = ViewTransform(zoom: .fit, center: .center, canvasPixelWidth: 800, canvasPixelHeight: 600)
        let hosted = RenderRequest(variantID: VariantID(), generation: 1, source: source, values: DevelopValues(crop: turned),
                                   recipeHash: TestDigester().sha256(of: Data("overlay".utf8)), quality: .fit, view: hostedView, region: nil,
                                   diagnostic: .none, clipIndicators: true, display: .sRGBFallback, inputTimestamp: nil)
        _ = try await engine.render(hosted)
        let afterRender = try #require(await engine.histogram(hosted))
        #expect(afterRender.sampleCount == filled.sampleCount, "after the J frame of the same request: \(afterRender.sampleCount) vs \(filled.sampleCount)")

        // J: the dark recipe crushes part of the pattern (shadow clipping, blue). Fill stays white — never blue or red —
        // and the blue fraction of the covered pixels is the histogram's shadow-clipped fraction.
        let dark = DevelopValues(exposure: .clamping(hundredths: -500), basicTone: try BasicToneValues(contrast: 100, blacks: -100, version: 1), crop: turned)
        let frame = try await engine.render(request(dark, "dark-j", clipIndicators: true))
        #expect(frame.identity.clipIndicators && frame.imageWidth == 640 && frame.imageHeight == 426)
        let pixels = readTexture(frame.texture).map { Float($0) }
        let histogram = try #require(await engine.histogram(request(dark, "dark-j", clipIndicators: true)))
        #expect(histogram.sampleCount == filled.sampleCount, "the same coverage whatever the recipe: \(histogram.sampleCount) vs \(filled.sampleCount)")
        var blueCovered = 0, coveredPixels = 0, fillPixels = 0, fillNotWhite = 0
        let width = frame.texture.width, height = frame.texture.height
        #expect(width == 640 && height == 426, "the frame is the canvas: \(width) × \(height)")
        for y in 0..<height {
            for x in 0..<width {
                let alpha = plan.coverage(outputX: x, outputY: y)
                let r = pixels[(y * width + x) * 4], g = pixels[(y * width + x) * 4 + 1], b = pixels[(y * width + x) * 4 + 2]
                if alpha == 0 {
                    fillPixels += 1
                    if !(abs(r - 1) < 0.004 && abs(g - 1) < 0.004 && abs(b - 1) < 0.004) { fillNotWhite += 1 }
                } else if alpha == 1 {
                    coveredPixels += 1
                    if r < 0.02, abs(g - 0.4) < 0.02, abs(b - 1) < 0.02 { blueCovered += 1 }
                }
            }
        }
        #expect(fillPixels > 5000 && fillNotWhite == 0, "\(fillNotWhite) of \(fillPixels) fill pixels are not white under J")
        let blueFraction = Double(blueCovered) / Double(coveredPixels)
        let clippedFraction = Double(histogram.shadowClippedPixels) / Double(histogram.sampleCount)
        #expect(clippedFraction > 0.005 && abs(blueFraction - clippedFraction) < 0.02, "blue \(blueFraction) vs clipped \(clippedFraction)")
        writeS16Evidence("histogram-and-indicators-under-fill.json", [
            "readback": [512, 340], "coveredByPlan": covered, "rampPixels": ramp, "counted": filled.sampleCount,
            "fillPixelsInFrame": fillPixels, "fillPixelsNotWhiteUnderJ": fillNotWhite, "blueFractionOfCovered": blueFraction,
            "shadowClippedFractionOfHistogram": clippedFraction,
        ])
    }

    // MARK: Node order

    @Test("Exposure and tone run before the geometry node: the result equals resampling the already adjusted image",
          .enabled(if: photoImagingMetallib != nil))
    func nodeOrder() throws {
        let kernels = try Self.kernels()
        let source = s16Texture(width: 48, height: 32)
        let crop = try CropValues(left: 100_000, top: 150_000, right: 800_000, bottom: 900_000, angleHundredths: 172, aspect: .free, dihedral: .turns(1))
        let exposure = ExposureValue.clamping(hundredths: 100)
        let together = try DevelopGraph.apply(DevelopValues(exposure: exposure, crop: crop), to: Self.image(source), execution: .kernel, kernels: kernels)
        var doubled = source
        doubled.samples = doubled.samples.map { $0 * 2 }
        let plan = GeometryPlan(crop: crop, sourceWidth: 48, sourceHeight: 32)
        let reference = GeometryReference.resample(doubled, plan: plan)
        let whole = PixelRect(x: 0, y: 0, width: plan.outputWidth, height: plan.outputHeight)
        var comparison = Comparison()
        comparison.add(Self.render(together, rect: whole, outputHeight: plan.outputHeight), reference: reference, source: doubled, plan: plan, rect: whole)
        #expect(comparison.compared > 0 && comparison.beyondTolerance == 0 && comparison.beyondBrief == 0, "\(comparison)")
        // With tone as well: the same as tone on the source, then the node alone.
        let tone = try BasicToneValues(contrast: 20, whites: 10, version: 1)
        let all = try DevelopGraph.apply(DevelopValues(exposure: exposure, basicTone: tone, crop: crop), to: Self.image(source), kernels: kernels)
        let toned = try DevelopGraph.apply(DevelopValues(exposure: exposure, basicTone: tone), to: Self.image(source), kernels: kernels)
        let tonedPixels = Self.render(toned, rect: PixelRect(x: 0, y: 0, width: 48, height: 32), outputHeight: 32)
        var tonedRaster = GeometryRaster(width: 48, height: 32, channels: 3)
        for pixel in 0..<(48 * 32) { for channel in 0..<3 { tonedRaster.samples[pixel * 3 + channel] = Double(tonedPixels[pixel * 4 + channel]) } }
        var second = Comparison()
        second.add(Self.render(all, rect: whole, outputHeight: plan.outputHeight), reference: GeometryReference.resample(tonedRaster, plan: plan),
                   source: tonedRaster, plan: plan, rect: whole)
        #expect(second.compared > 0 && second.beyondTolerance == 0, "\(second)")
    }

    // MARK: 100 % region = export tile

    static func compareTileAndRegion(_ source: GeometryRaster, crop: CropValues, tileSize: Int, kernels: PhotoImagingKernels) throws -> [String: Any] {
        let values = DevelopValues(crop: crop)
        let plan = GeometryPlan(crop: crop, sourceWidth: source.width, sourceHeight: source.height)
        let reference = GeometryReference.resample(source, plan: plan)
        let wholeImage = image(source)
        var tileComparison = Comparison(), regionComparison = Comparison()
        var worstBetween = 0.0
        var tiles = 0
        var beyondBrief: [[String: Any]] = []
        let affine = plan.affine(surfaceWidth: source.width, surfaceHeight: source.height)
        let bands = GeometryExportTiling.bands(outputWidth: plan.outputWidth, outputHeight: plan.outputHeight, tile: tileSize, bandRows: tileSize)
        for band in bands {
            for tile in band {
                // Export: the whole surface, the map anchored at the tile's center.
                let export = try DevelopGraph.applyStages(values, to: wholeImage, surface: nil, anchor: GeometryExportTiling.anchor(of: tile), kernels: kernels)
                let exported = render(export.image, rect: tile, outputHeight: plan.outputHeight)
                // 100 %: only the source region the tile needs, the map anchored elsewhere (a view center).
                let bounds = plan.sourceBounds(ofOutput: tile, halo: 2)
                guard !bounds.isEmpty else { continue }
                let surface = GeometrySurface(sourceWidth: source.width, sourceHeight: source.height, surfaceWidth: source.width,
                                              surfaceHeight: source.height, originX: bounds.x, originY: bounds.y, imageWidth: bounds.width,
                                              imageHeight: bounds.height)
                let viewAnchor = GeometryPoint(x: Double(tile.x + tile.width / 3), y: Double(tile.y + tile.height / 4))
                let region = try DevelopGraph.applyStages(values, to: image(source, region: bounds), surface: surface, anchor: viewAnchor, kernels: kernels)
                let viewed = render(region.image, rect: tile, outputHeight: plan.outputHeight)
                tileComparison.add(exported, reference: reference, source: source, plan: plan, rect: tile)
                regionComparison.add(viewed, reference: reference, source: source, plan: plan, rect: tile)
                for (path, pixels, anchor) in [("export tile", exported, GeometryExportTiling.anchor(of: tile)), ("100 % region", viewed, viewAnchor)] {
                    let uniforms = GeometryKernelUniforms(affine: affine, anchor: anchor, outputHeight: plan.outputHeight, surfaceWidth: source.width,
                                                          surfaceHeight: source.height, imageOriginX: 0, imageOriginY: 0, imageHeight: source.height,
                                                          opaque: plan.isOpaque)
                    beyondBrief += beyondBriefRecords(pixels, reference: reference, source: source, rect: tile, path: path, limit: 120,
                                                      exact: { affine.source($0) }, kernel: { uniforms.kernelSample(outputX: $0, outputY: $1) })
                }
                for (a, b) in zip(exported, viewed) { worstBetween = max(worstBetween, abs(Double(a) - Double(b))) }
                tiles += 1
            }
        }
        #expect(tiles > 0 && tileComparison.beyondTolerance == 0 && regionComparison.beyondTolerance == 0, "\(crop): \(tileComparison) \(regionComparison)")
        // The brief's tolerance alone is the gate (batch B1-C lease pass): since the kernel's matrix is split into an
        // exactly multiplied part and a remainder, no sample needs the position allowance.
        #expect(tileComparison.beyondBrief == 0 && regionComparison.beyondBrief == 0,
                "\(crop): beyond the brief's tolerance alone: export \(tileComparison.beyondBrief), region \(regionComparison.beyondBrief) of \(tileComparison.compared)")
        #expect(tileComparison.worstAlpha <= 1e-3 && regionComparison.worstAlpha <= 1e-3, "\(crop)")
        return ["crop": crop.description, "tiles": tiles, "samples": tileComparison.compared,
                "exportWorstColor": tileComparison.worstColor, "regionWorstColor": regionComparison.worstColor,
                "exportWorstAlpha": tileComparison.worstAlpha, "regionWorstAlpha": regionComparison.worstAlpha,
                "exportBeyondBriefTolerance": tileComparison.beyondBrief, "regionBeyondBriefTolerance": regionComparison.beyondBrief,
                "worstBetweenTileAndRegion": worstBetween, "beyondBriefSamples": beyondBrief]
    }

    static func angles() throws -> [CropValues] {
        [
            try CropValues(left: 103_000, top: 151_000, right: 797_000, bottom: 903_000, aspect: .free),
            try CropValues(angleHundredths: 50, constrain: false),
            try CropValues(left: 100_000, top: 150_000, right: 800_000, bottom: 900_000, angleHundredths: 172, aspect: .free, dihedral: .turns(1)),
            try CropValues(angleHundredths: -1300, dihedral: .turns(2, flipH: true), constrain: false),
            try CropValues(left: 200_000, top: 200_000, right: 700_000, bottom: 800_000, angleHundredths: 4500, aspect: .free, constrain: false),
        ]
    }

    @Test("G-5: export tiles and 100 % regions (a source region with its own origin, another anchor) both equal the CPU reference at θ ∈ {0, 0.5, 1.72, −13, 45}",
          .enabled(if: photoImagingMetallib != nil))
    func tileEqualsRegion() throws {
        let kernels = try Self.kernels()
        let source = s16Texture(width: 400, height: 280)
        var rows: [[String: Any]] = []
        for crop in try Self.angles() {
            rows.append(try Self.compareTileAndRegion(source, crop: crop, tileSize: 96, kernels: kernels))
        }
        writeS16Evidence("G-5-tile-equals-region-synthetic.json", ["rows": rows, "tolerance": "the brief's alone: 2^-11 relative + one half-float ulp (asserted: beyondBrief == 0); beyondTolerance adds the phase-1 allowance of 4e-4 of the local tap range"])
    }

    // MARK: G-5 with a lens map (batch B1-H follow-up, lens-df)

    /// S16's synthetic texture evaluated at absolute source texels of a `width × height` frame (the frame itself is
    /// too large to hold in Float64; tests build only the source region a tile reads).
    static func textureValue(x: Int, y: Int, channel: Int, width: Int, height: Int) -> Double {
        switch channel {
        case 0: 0.1 + 0.8 * Double(x) / Double(width) + Double((x / 3 + y / 5) % 2) * 0.25
        case 1: 0.5 + 0.2 * sin(Double(x) * 0.37) * cos(Double(y) * 0.23) + 0.3 * Double(y) / Double(height)
        default: (x * 7 + y * 13) % 31 == 0 ? 1.6 : 0.05 + 0.6 * Double((x + 2 * y) % 17) / 17
        }
    }

    static func textureRegion(_ region: PixelRect, width: Int, height: Int) -> GeometryRaster {
        var samples: [Double] = []
        samples.reserveCapacity(region.width * region.height * 3)
        for y in region.y..<region.maxY {
            for x in region.x..<region.maxX {
                for channel in 0..<3 { samples.append(textureValue(x: x, y: y, channel: channel, width: width, height: height)) }
            }
        }
        return GeometryRaster(width: region.width, height: region.height, channels: 3, samples: samples)
    }

    /// The Float64 reference of the node with a lens map (no homography) for the output rectangle `rect`, from a raster that
    /// holds only the source region `region` of a full-resolution surface: statement for statement
    /// ``GeometryReference/resample(_:plan:)``'s lens branch (the green map, the channel positions, Catmull-Rom per channel,
    /// the lens coverage rule), the positions shifted by the region's origin. Taps stay inside the region (it is
    /// ``GeometryPlan/sourceBounds(ofOutput:halo:)`` of `rect`) or clamp at an edge it shares with the source.
    static func lensReference(_ raster: GeometryRaster, region: PixelRect, plan: GeometryPlan, rect: PixelRect) -> GeometryReference.Output {
        var color = GeometryRaster(width: rect.width, height: rect.height, channels: 3)
        var alpha = [Double](repeating: 1, count: rect.width * rect.height)
        let affine = plan.affine(surfaceWidth: plan.sourceWidth, surfaceHeight: plan.sourceHeight)
        let scales = plan.lensEdgeScales(surfaceWidth: plan.sourceWidth, surfaceHeight: plan.sourceHeight)
        func shifted(_ p: GeometryPoint) -> GeometryPoint { GeometryPoint(x: p.x - Double(region.x), y: p.y - Double(region.y)) }
        for y in 0..<rect.height {
            for x in 0..<rect.width {
                let q = GeometryPoint(x: Double(rect.x + x) + 0.5, y: Double(rect.y + y) + 0.5)
                let green = plan.hooks.distorted(affine.source(q), scaleX: 1, scaleY: 1)
                let points = plan.hooks.channelPoints(green: green, scaleX: 1, scaleY: 1)
                let red = GeometryReference.sample(raster, at: shifted(points.red)), middle = GeometryReference.sample(raster, at: shifted(points.green))
                let blue = GeometryReference.sample(raster, at: shifted(points.blue))
                let index = (y * rect.width + x) * 3
                color.samples[index] = red[0]
                color.samples[index + 1] = middle[1]
                color.samples[index + 2] = blue[2]
                if !plan.isOpaque {
                    alpha[y * rect.width + x] = GeometryPlan.lensCoverage(source: green, edgeScaleX: scales.x, edgeScaleY: scales.y,
                                                                          surfaceWidth: Double(plan.sourceWidth), surfaceHeight: Double(plan.sourceHeight))
                }
            }
        }
        return GeometryReference.Output(color: color, alpha: alpha)
    }

    /// The lens cases of the GPU test: profile distortion with Lensfun poly3 TCA (the 17-40 fixture), Adobe's camera model
    /// (distortion and TCA with tangential terms), manual + profile on a portrait frame (orientation 6), and S17c's
    /// estimate (mode 8) with the 17-40's distortion, and (ADR-131) the v2 estimate with its channel translations on the real
    /// Metal kernel. The vignetting of a fixture is not part of the geometry node.
    static func lensG5Cases() throws -> [S16GeometryReferenceTests.LensPrecisionCase] {
        let all = try S16GeometryReferenceTests.lensPrecisionCases()
        return ["tca-poly3", "acm-r7-k", "orientation-6-center", "auto-ca-mode-8+distortion", "auto-ca-v2-mode-8+translation+distortion"]
            .compactMap { name in all.first { $0.name == name } }
    }

    @Test("G-5 with a lens map: export-tile and 100 % region anchors on full-resolution R7 frames equal the CPU reference within the brief's tolerance alone, every channel",
          .enabled(if: photoImagingMetallib != nil))
    func lensTiles() throws {
        let kernels = try Self.kernels()
        // The region reference is GeometryReference.resample's lens branch: bit for bit on a whole small frame.
        let small = try #require(try Self.lensG5Cases().first)
        let smallPlan = GeometryPlan(crop: .identity, lens: small.lens, sourceWidth: 120, sourceHeight: 80)
        let smallSource = Self.textureRegion(PixelRect(x: 0, y: 0, width: 120, height: 80), width: 120, height: 80)
        let whole = GeometryReference.resample(smallSource, plan: smallPlan)
        let mine = Self.lensReference(smallSource, region: PixelRect(x: 0, y: 0, width: 120, height: 80), plan: smallPlan,
                                      rect: PixelRect(x: 0, y: 0, width: smallPlan.outputWidth, height: smallPlan.outputHeight))
        #expect(whole == mine, "the region reference is the CPU reference")

        var rows: [[String: Any]] = []
        var totalBeyond = 0, totalCompared = 0, worstColorAll = 0.0
        for lensCase in try Self.lensG5Cases() {
            let width = lensCase.width, height = lensCase.height
            let plan = GeometryPlan(crop: .identity, lens: lensCase.lens, sourceWidth: width, sourceHeight: height)
            #expect(plan.hooks.hasLens && plan.projective == nil, "\(lensCase.name)")
            let bands = GeometryExportTiling.bands(outputWidth: plan.outputWidth, outputHeight: plan.outputHeight)
            let tiles = [bands[0][0], bands[bands.count / 2][bands[0].count / 2], bands[bands.count - 1][bands[0].count - 1]]
            for tile in tiles {
                let region = plan.sourceBounds(ofOutput: tile, halo: 2)
                let raster = Self.textureRegion(region, width: width, height: height)
                let reference = Self.lensReference(raster, region: region, plan: plan, rect: tile)
                let surface = GeometrySurface(sourceWidth: width, sourceHeight: height, surfaceWidth: width, surfaceHeight: height, originX: region.x,
                                              originY: region.y, imageWidth: region.width, imageHeight: region.height)
                let exportAnchor = GeometryExportTiling.anchor(of: tile)
                let viewAnchor = GeometryPoint(x: Double(tile.x + tile.width / 3), y: Double(tile.y + tile.height / 4))
                var rendered: [[Float]] = []
                for (path, anchor) in [("export tile", exportAnchor), ("100 % region", viewAnchor)] {
                    let node = try DevelopGraph.applyGeometry(.identity, lens: lensCase.lens, to: Self.image(raster), surface: surface, anchor: anchor,
                                                              kernels: kernels)
                    #expect(node.width == plan.outputWidth && node.height == plan.outputHeight)
                    let pixels = Self.render(node.image, rect: tile, outputHeight: node.height)
                    rendered.append(pixels)
                    var worstColor = 0.0, worstAlpha = 0.0, beyondBrief = 0, compared = 0
                    var records: [[String: Any]] = []
                    for pixel in 0..<(tile.width * tile.height) {
                        for channel in 0..<3 {
                            let expected = reference.color.samples[pixel * 3 + channel]
                            let difference = abs(Double(pixels[pixel * 4 + channel]) - expected)
                            worstColor = max(worstColor, difference)
                            compared += 1
                            if difference > Self.briefTolerance(expected) {
                                beyondBrief += 1
                                if records.count < 20 {
                                    records.append(["outputX": tile.x + pixel % tile.width, "outputY": tile.y + pixel / tile.width, "channel": channel,
                                                    "expected": expected, "got": Double(pixels[pixel * 4 + channel]), "difference": difference,
                                                    "briefTolerance": Self.briefTolerance(expected)])
                                }
                            }
                        }
                        worstAlpha = max(worstAlpha, abs(Double(pixels[pixel * 4 + 3]) - reference.alpha[pixel]))
                    }
                    // The brief's tolerance alone (as B1-C asserts for S16 and S16b), and S16's coverage line.
                    #expect(beyondBrief == 0, "\(lensCase.name) \(path) \(tile): \(beyondBrief) of \(compared) beyond the brief's tolerance; worst \(worstColor)")
                    #expect(worstAlpha <= 1e-3, "\(lensCase.name) \(path) \(tile): coverage \(worstAlpha)")
                    totalBeyond += beyondBrief
                    totalCompared += compared
                    worstColorAll = max(worstColorAll, worstColor)
                    rows.append(["case": lensCase.name, "path": path, "tile": [tile.x, tile.y, tile.width, tile.height], "anchor": [anchor.x, anchor.y],
                                 "region": [region.x, region.y, region.width, region.height], "compared": compared, "worstColor": worstColor,
                                 "worstAlpha": worstAlpha, "beyondBriefTolerance": beyondBrief, "beyondBriefSamples": records])
                }
                var between = 0.0
                for (a, b) in zip(rendered[0], rendered[1]) { between = max(between, abs(Double(a) - Double(b))) }
                rows[rows.count - 1]["worstBetweenTileAndRegion"] = between
            }
        }
        writeS16Evidence("G-5-lens-tiles.json", [
            "rows": rows, "compared": totalCompared, "beyondBriefTolerance": totalBeyond, "worstColor": worstColorAll,
            "tolerance": "the brief's alone: 2^-11 relative + one half-float ulp (asserted: beyondBrief == 0); coverage within 1e-3",
            "content": "S16's synthetic texture on full-resolution frames (6960 x 4640, 4640 x 6960); the input image is the source region the tile reads",
        ])
    }

    /// The camera's embedded preview of a real file as an RGB raster in 0…1 (display-encoded
    /// values; the test needs real image content, not its colorimetry).
    static func previewRaster(_ url: URL, width: Int, height: Int) -> GeometryRaster? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageIfAbsent: true, kCGImageSourceThumbnailMaxPixelSize: 2048,
                                        kCGImageSourceCreateThumbnailWithTransform: true]
        guard let preview = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary), preview.width >= width, preview.height >= height,
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var bytes = [UInt8](repeating: 0, count: preview.width * preview.height * 4)
        let drawn = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: preview.width, height: preview.height, bitsPerComponent: 8,
                                          bytesPerRow: preview.width * 4, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.draw(preview, in: CGRect(x: 0, y: 0, width: preview.width, height: preview.height))
            return true
        }
        guard drawn else { return nil }
        let originX = (preview.width - width) / 2, originY = (preview.height - height) / 2
        var samples: [Double] = []
        samples.reserveCapacity(width * height * 3)
        for y in 0..<height {
            for x in 0..<width {
                let index = ((originY + y) * preview.width + originX + x) * 4
                for channel in 0..<3 { samples.append(Double(bytes[index + channel]) / 255) }
            }
        }
        return GeometryRaster(width: width, height: height, channels: 3, samples: samples)
    }

    @Test("G-5 on real R7 crops: GPU equals the CPU reference within 2⁻¹¹ relative + one half ulp; the 100 % region equals the export tile",
          .enabled(if: corpusFolder != nil && photoImagingMetallib != nil))
    func realCrops() throws {
        let kernels = try Self.kernels()
        let files = S04OrientationAndRealPhotoTests.corpusFiles(["r7", "user"]).filter { $0.pathExtension.uppercased() == "CR3" }
        var rows: [[String: Any]] = []
        for url in files.prefix(3) {
            guard let raster = Self.previewRaster(url, width: 720, height: 480) else { continue }
            for crop in try Self.angles() {
                var row = try Self.compareTileAndRegion(raster, crop: crop, tileSize: 256, kernels: kernels)
                // Private file names stay out of evidence: the row names the file by its position only.
                row["file"] = rows.count / 5
                rows.append(row)
            }
        }
        #expect(rows.count >= 5, "at least one real R7 file with an embedded preview of 720 × 480 or more")
        writeS16Evidence("G-5-real-crops.json", ["rows": rows, "content": "720 × 480 center crops of real R7 embedded previews",
                                                 "tolerance": "the brief's alone: 2^-11 relative + one half-float ulp (asserted: beyondBrief == 0); beyondTolerance adds the phase-1 allowance of 4e-4 of the local tap range"])
    }
}
