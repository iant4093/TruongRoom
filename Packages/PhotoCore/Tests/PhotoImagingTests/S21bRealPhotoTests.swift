import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import Metal
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging

/// S21b tests on real photos through the real render engine (explicit corpus only, NOT RUN
/// otherwise; HEAVY in phase 2, one at a time under the heavy lease):
///
/// - B1 at the render: every resize mode gives exactly the planned size, landscape and portrait;
/// - the identity bypass: a size that leaves the photo alone gives S06's raster, byte for byte;
/// - I21-3 (DIAG-05, export half): a resized, sharpened export right after an Option-diagnostic
///   Develop frame is byte-identical to one without;
/// - B5: a Develop frame is the same before and after a resized, sharpened export;
/// - a geometry sanity check of the resized raster against CoreGraphics' own downscale (this is
///   **not** the operator's reference: V162 in the real-use run is; it catches flips, shifts and
///   band seams);
/// - cancellation between the stage's bands;
/// - M21-4 (`TR_S21B_MEASURE=1`): time and peak footprint of the stage at 2048, 4000 and full size.
@Suite("S21b real-photo output stage (B1, B5, I21-3, M21-4; explicit corpus only)", .serialized)
struct S21bRealPhotoTests {
    static let enabled = corpusFolder != nil && photoImagingMetallib != nil
    static let measure = ProcessInfo.processInfo.environment["TR_S21B_MEASURE"] == "1" && enabled

    struct Rendered: Sendable {
        let bytes: Data
        let width: Int
        let height: Int
        let stage: OutputStagePlan?
        let stageMilliseconds: [String: Int]
        let bands: Int
        let providerMilliseconds: Int
        let graphMilliseconds: Int
    }

    static func engine() throws -> DevelopRenderEngine {
        try DevelopRenderEngine(configuration: DevelopRenderEngine.Configuration(kernelLibraryURL: photoImagingMetallib),
                                digester: TestDigester(), diskCache: nil)
    }

    static func request(_ engine: DevelopRenderEngine, _ url: URL, ev: Int, settings: ExportSettings,
                        edit: (DevelopRecipe) throws -> DevelopRecipe = { $0 }) async throws -> ExportRenderRequest {
        let handle = try S04OrientationAndRealPhotoTests.handle(url)
        let inspection = try await engine.inspectForExport(handle)
        let recipe = try edit(DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: AssetID()), exposure: try ExposureValue(hundredths: ev)))
        return ExportRenderRequest(source: handle, inspection: inspection, recipe: recipe, bitDepth: settings.rasterBitDepth,
                                   colorEncoding: settings.colorEncoding, resize: settings.resize, sharpening: settings.sharpening)
    }

    /// One export render; the raster's bytes are copied out so the lease can end.
    static func render(_ engine: DevelopRenderEngine, _ url: URL, ev: Int = 0, settings: ExportSettings) async throws -> Rendered {
        let request = try await Self.request(engine, url, ev: ev, settings: settings)
        return try await engine.withExportLease { lease -> Rendered in
            let outcome = try lease.render(request) { _ in }
            let raster = outcome.raster
            return Rendered(bytes: Data(bytes: raster.bytes.baseAddress!, count: raster.byteCount), width: raster.width, height: raster.height,
                            stage: outcome.outputStage, stageMilliseconds: outcome.outputStageMilliseconds, bands: outcome.bands,
                            providerMilliseconds: outcome.providerMilliseconds, graphMilliseconds: outcome.graphMilliseconds)
        }
    }

    static func resize(_ mode: ExportResizeMode, _ a: Decimal? = nil, _ b: Decimal? = nil, dontEnlarge: Bool = true) -> ExportResizeSettings {
        ExportResizeSettings(mode: mode, a: a, b: b, unit: .px, dontEnlarge: dontEnlarge, ppi: 240)
    }

    static func files() -> [URL] {
        let r7 = S04OrientationAndRealPhotoTests.corpusFiles(["user", "r7"]).filter { $0.pathExtension.uppercased() == "CR3" }
        let landscape = r7.first { (try? S04OrientationAndRealPhotoTests.handle($0).orientation.swapsAxes) == false }
        let portrait = r7.first { (try? S04OrientationAndRealPhotoTests.handle($0).orientation.swapsAxes) == true }
        return [landscape, portrait].compactMap { $0 }
    }

    @Test("B1 at the render: every resize mode gives exactly the planned size on a landscape and a portrait R7 frame; the stage and its operators are reported",
          .enabled(if: enabled))
    func sizesOfEveryMode() async throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        let files = Self.files()
        #expect(!files.isEmpty, "R7 files are needed")
        let modes: [ExportResizeSettings] = [
            Self.resize(.longEdge, 2048), Self.resize(.shortEdge, 1080), Self.resize(.widthHeight, 1920, 1080),
            Self.resize(.dimensions, 3000, 2000), Self.resize(.megapixels, 2), Self.resize(.percent, 25),
        ]
        var rows: [[String: Any]] = []
        for url in files {
            let handle = try S04OrientationAndRealPhotoTests.handle(url)
            let oriented = handle.orientation.orientedSize(width: handle.declaredWidth, height: handle.declaredHeight)
            for resize in modes {
                let settings = ExportSettings.jpegDefault.with(resize: resize)
                let rendered = try await Self.render(engine, url, settings: settings)
                // The renderer plans from the size the provider actually returned; the preflight's
                // promise uses the declared size, so the two must be the same size (checked separately).
                let source = try #require(rendered.stage?.sourceSize, "\(resize.summary): the stage ran")
                let expected = try resize.outputSize(sourceWidth: source.width, sourceHeight: source.height).get()
                #expect(rendered.width == expected.width && rendered.height == expected.height,
                        "\(resize.summary): \(rendered.width)x\(rendered.height), expected \(expected)")
                #expect(rendered.bytes.count == expected.pixels * 3)
                #expect(rendered.stage?.operators == [OutputOperators.resizeIdentity] && rendered.stageMilliseconds["resize"] != nil)
                #expect(source == OutputPixelSize(width: oriented.width, height: oriented.height),
                        "the rendered size \(source) equals the declared oriented size \(oriented.width)x\(oriented.height) (else the panel's promise is off)")
                rows.append(["mode": resize.mode.rawValue, "source": "\(oriented.width)x\(oriented.height)", "output": "\(rendered.width)x\(rendered.height)",
                             "bands": rendered.bands, "graphMs": rendered.graphMilliseconds, "stageMs": rendered.stageMilliseconds])
            }
        }
        writeS21bEvidence("B1-render-sizes.json", ["rows": rows])
    }

    @Test("Identity bypass: Don't enlarge with a larger target, and sharpening None, give the S06 raster byte for byte and report no stage",
          .enabled(if: enabled))
    func identityIsTheS06Path() async throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        let url = try #require(Self.files().first)
        let plain = try await Self.render(engine, url, ev: 30, settings: .jpegDefault)
        let larger = try await Self.render(engine, url, ev: 30, settings: ExportSettings.jpegDefault.with(resize: Self.resize(.longEdge, 16_000)))
        #expect(plain.stage == nil && larger.stage == nil && plain.stageMilliseconds.isEmpty)
        #expect(plain.bytes == larger.bytes && plain.width == larger.width, "a photo that keeps its size takes S06's path")
        let whole = try await Self.render(engine, url, ev: 30, settings: ExportSettings.jpegDefault.with(resize: Self.resize(.percent, 100)))
        #expect(whole.bytes == plain.bytes, "100 % is the identity")
    }

    @Test("I21-3 (DIAG-05, export half): a resized and sharpened export right after an Option-diagnostic Develop frame is byte-identical to one without",
          .enabled(if: enabled))
    func diagnosticNeverLeaksIntoAStagedExport() async throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        let url = try #require(Self.files().first)
        let settings = ExportSettings(format: .tiff).with(resize: Self.resize(.longEdge, 2048))
            .with(sharpening: ExportSharpeningSettings(medium: .screen, amount: .standard))
        let first = try await Self.render(engine, url, ev: 30, settings: settings)
        let frame = try await Self.developFrame(engine, url, ev: 30, diagnostic: true)
        _ = frame
        let second = try await Self.render(engine, url, ev: 30, settings: settings)
        #expect(first.bytes == second.bytes, "the diagnostic cannot reach an export")
        #expect(first.stage?.operators == [OutputOperators.resizeIdentity, OutputOperators.sharpen])
        // Two runs of the same staged export are deterministic (the comparison above is meaningful).
        let third = try await Self.render(engine, url, ev: 30, settings: settings)
        #expect(third.bytes == first.bytes)
    }

    @Test("B5: a Develop fit frame is bit-identical before and after a resized, sharpened export (output sharpening never reaches Develop)",
          .enabled(if: enabled))
    func developFramesAreUnchangedByAnExport() async throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        let url = try #require(Self.files().first)
        let before = try await Self.developFrame(engine, url, ev: 30, diagnostic: false)
        let settings = ExportSettings.jpegDefault.with(resize: Self.resize(.longEdge, 2048))
            .with(sharpening: ExportSharpeningSettings(medium: .matte, amount: .high))
        let exported = try await Self.render(engine, url, ev: 30, settings: settings)
        #expect(exported.stage?.sharpening != nil)
        let after = try await Self.developFrame(engine, url, ev: 30, diagnostic: false)
        #expect(before.count > 0 && before == after, "the Develop frame did not change")
    }

    @Test("Geometry sanity (not the operator's reference): the resized raster is upright and seamless against an independent linear-light Lanczos-3 of the full-size raster (PSNR ≥ 28 dB; a flipped reference scores lower; ADR-089 item 2); CoreGraphics' gamma-space downscale is reported for information",
          .enabled(if: enabled))
    func geometryAgainstLinearLightLanczos() async throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        var rows: [[String: Any]] = []
        for url in Self.files() {
            let full = try await Self.render(engine, url, settings: .jpegDefault)
            let resized = try await Self.render(engine, url, settings: ExportSettings.jpegDefault.with(resize: Self.resize(.longEdge, 1024)))
            let reference = LinearLightLanczosReference.resize(full.bytes, width: full.width, height: full.height,
                                                               outWidth: resized.width, outHeight: resized.height)
            let flipped = LinearLightLanczosReference.flippedVertically(reference, width: resized.width, height: resized.height)
            let upright = Self.psnr(resized.bytes, reference)
            let upsideDown = Self.psnr(resized.bytes, flipped)
            // Information only (ADR-089): CoreGraphics resamples in gamma space with its own filter.
            let coreGraphics = Self.psnr(resized.bytes, try Self.coreGraphicsDownscale(full, width: resized.width, height: resized.height, flipped: false))
            #expect(upright >= 28 && upright > upsideDown + 3,
                    "\(resized.width)x\(resized.height): PSNR \(upright) dB upright, \(upsideDown) dB flipped (CoreGraphics \(coreGraphics) dB, information)")
            rows.append(["output": "\(resized.width)x\(resized.height)", "psnrUpright": upright, "psnrFlipped": upsideDown,
                         "psnrCoreGraphicsInformation": coreGraphics])
        }
        writeS21bEvidence("geometry-sanity.json", ["rows": rows, "reference": "LinearLightLanczosReference (independent, from the S21 brief 3.2; plain Lanczos-3 without the V1 clamp)",
                                                   "note": "CoreGraphics resamples in gamma space: its figure is information only (ADR-089 item 2)"])
        #expect(!rows.isEmpty)
    }

    @Test("Sharpened bands are the right bands (not the operator's reference): at long edge 2048 and at full size a sharpened raster differs from the unsharpened one, but only slightly everywhere (PSNR ≥ 22 dB in every 512-row band; a misplaced band scores far lower)",
          .enabled(if: enabled))
    func sharpenedBandsFollowTheImage() async throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        let url = try #require(Self.files().first)
        let sharpening = ExportSharpeningSettings(medium: .matte, amount: .high)
        var rows: [[String: Any]] = []
        for resize in [Self.resize(.longEdge, 2048), ExportResizeSettings.original] {
            let plain = try await Self.render(engine, url, settings: ExportSettings.jpegDefault.with(resize: resize))
            let sharpened = try await Self.render(engine, url, settings: ExportSettings.jpegDefault.with(resize: resize).with(sharpening: sharpening))
            #expect(plain.width == sharpened.width && plain.height == sharpened.height && plain.bytes != sharpened.bytes)
            // A band that showed another band's pixels (a stale or misplaced band) would score far below this.
            let rowBytes = plain.width * 3
            var worst = Double.infinity
            var first = 0
            while first < plain.height {
                let last = min(plain.height, first + 512)
                let range = (first * rowBytes)..<(last * rowBytes)
                worst = min(worst, Self.psnr(plain.bytes.subdata(in: range), sharpened.bytes.subdata(in: range)))
                first = last
            }
            #expect(worst >= 22, "\(sharpened.width)x\(sharpened.height): the worst band is \(worst) dB from the unsharpened raster")
            rows.append(["output": "\(sharpened.width)x\(sharpened.height)", "worstBandPSNR": worst.isFinite ? worst : 999, "bands": sharpened.bands])
        }
        writeS21bEvidence("sharpened-bands.json", ["rows": rows])
    }

    @Test("Cancellation between the stage's bands stops the render with `cancelled`; the next export still works", .enabled(if: enabled))
    func cancellationInsideTheStage() async throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        let url = try #require(Self.files().first)
        let settings = ExportSettings.jpegDefault.with(resize: Self.resize(.longEdge, 2048))
            .with(sharpening: ExportSharpeningSettings(medium: .screen, amount: .low))
        let request = try await Self.request(engine, url, ev: 0, settings: settings)
        for stopAt in [2, 11] {
            var caught: PhotoError?
            do {
                _ = try await engine.withExportLease { lease -> Int in
                    let outcome = try lease.render(request) { point in
                        if case .betweenBands(let band) = point, band == stopAt { throw PhotoErrorBridge.cancelled() }
                    }
                    return outcome.raster.width
                }
            } catch {
                caught = error as? PhotoError
            }
            #expect(caught?.code == .cancelled, "stopped at band \(stopAt)")
        }
        let after = try await Self.render(engine, url, settings: settings)
        #expect(after.width == 2048 || after.height == 2048)
    }

    @Test("M21-4 (B6): the stage's time and peak footprint at long edge 2048, 4000, full size and the 62 MP 16-bit enlargement with sharpening, and a full-size item with sharpening Masking, Clarity, Texture and grain; the process stays inside the 5 GiB export budget (ADR-079); the stage items' release waits are read",
          .enabled(if: measure))
    func m214StageMemoryAndTime() async throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        var rows: [[String: Any]] = []
        let sharpening = ExportSharpeningSettings(medium: .screen, amount: .standard)
        let variants: [(String, ExportSettings)] = [
            ("identity", .jpegDefault),
            ("long 2048", ExportSettings.jpegDefault.with(resize: Self.resize(.longEdge, 2048))),
            ("long 2048 + sharpen", ExportSettings.jpegDefault.with(resize: Self.resize(.longEdge, 2048)).with(sharpening: sharpening)),
            ("long 4000 + sharpen", ExportSettings.jpegDefault.with(resize: Self.resize(.longEdge, 4000)).with(sharpening: sharpening)),
            ("full size + sharpen", ExportSettings.jpegDefault.with(sharpening: sharpening)),
            ("full size + sharpen, 16-bit", ExportSettings(format: .tiff).with(sharpening: sharpening)),
            // Batch B1-D (PREP-REPORT section 10, decision 2): the 62 MP output limit is S21b's own; its 16-bit
            // enlargement must fit the unchanged 5 GiB export budget, or it is a FAIL and a product decision.
            ("62 MP enlargement + sharpen, 16-bit",
             ExportSettings(format: .tiff).with(resize: Self.resize(.megapixels, 62, dontEnlarge: false)).with(sharpening: sharpening)),
            // The estimate seeds of batches A-C (capture sharpening Masking, Clarity's analysis, grain): one heavy item.
            ("full size + sharpen, Masking/Clarity/Texture/grain", ExportSettings.jpegDefault.with(sharpening: sharpening)),
        ]
        let heavy: (DevelopRecipe) throws -> DevelopRecipe = { recipe in
            recipe.with(sharpen: try SharpenValues(amount: 60, radiusTenths: 10, detail: 25, masking: 50))
                .with(detailBand: try DetailBandValues(texture: 40, clarity: 40))
                .with(grain: try GrainValues(amount: 40, size: 25, roughness: 50, seed: 7))
        }
        for url in Self.files() {
            let handle = try S04OrientationAndRealPhotoTests.handle(url)
            let oriented = handle.orientation.orientedSize(width: handle.declaredWidth, height: handle.declaredHeight)
            for (label, settings) in variants {
                let request = try await Self.request(engine, url, ev: 0, settings: settings,
                                                     edit: label.contains("Masking") ? heavy : { $0 })
                let waitsBefore = engine.exportReleaseStatistics.withLock { $0 }
                let baseline = MetalRenderContext.physicalFootprint()
                let started = MetalRenderContext.now()
                let row = try await engine.withExportLease { lease -> SendableRow in
                    let (outcome, peak) = try S06MeasurementTests.sampled { try lease.render(request) { _ in } }
                    return SendableRow([
                        "output": "\(outcome.raster.width)x\(outcome.raster.height)", "providerMs": outcome.providerMilliseconds,
                        "graphMs": outcome.graphMilliseconds, "stageMs": outcome.outputStageMilliseconds, "bands": outcome.bands,
                        "sampledPeakFootprint": peak, "lifetimeMax": lease.lifetimeMaximumFootprint,
                    ])
                }.value
                var measured = row
                let descriptor = ExportItemDescriptor(jobID: JobID(), itemID: 0, attempt: 1, width: oriented.width, height: oriented.height,
                                                      settings: settings, encoderIdentity: "measure", encoderResidentBytes: 0, outputEstimateBytes: 0)
                let peak = measured["sampledPeakFootprint"] as? Int ?? 0
                measured["variant"] = label
                measured["source"] = "\(oriented.width)x\(oriented.height)"
                measured["baselineFootprint"] = baseline
                measured["peakDelta"] = peak - baseline
                measured["estimateResident"] = descriptor.estimate.residentBytes
                measured["wallSeconds"] = MetalRenderContext.now() - started
                // The item's wait for its surfaces to leave the footprint (PREP-REPORT risk 2: bounded at 0.75 s per item).
                let waitsAfter = engine.exportReleaseStatistics.withLock { $0 }
                measured["releaseWait"] = ["items": waitsAfter.items - waitsBefore.items, "seconds": waitsAfter.totalSeconds - waitsBefore.totalSeconds,
                                           "maximumSecondsSoFar": waitsAfter.maximumSeconds, "timeouts": waitsAfter.timeouts - waitsBefore.timeouts]
                // Batch B1-D: an export render is judged by the export budget (ADR-079), as S06's own
                // measurements are since its phase 2; the 3 GiB line is for everything else.
                #expect(peak <= ExportLimits.exportMemoryBudgetBytes, "\(label): the process footprint stays inside the 5 GiB export budget")
                rows.append(measured)
            }
        }
        let waits = engine.exportReleaseStatistics.withLock { $0 }
        writeS21bEvidence("M21-4-stage.json", [
            "releaseWaitTotal": ["items": waits.items, "totalSeconds": waits.totalSeconds, "maximumSeconds": waits.maximumSeconds,
                                 "timeouts": waits.timeouts],
            "rows": rows, "sampler": "in-process 4 Hz phys_footprint + kernel lifetime max (the external 0.25 s sampler of the real-use run is the peak oracle)",
            "budgetBytes": ExportLimits.exportMemoryBudgetBytes,
        ])
        #expect(!rows.isEmpty)
    }

    // MARK: Helpers

    /// The bytes of a Develop fit frame of `url` at `ev` (optionally with the clipping diagnostic).
    static func developFrame(_ engine: DevelopRenderEngine, _ url: URL, ev: Int, diagnostic: Bool) async throws -> Data {
        let handle = try S04OrientationAndRealPhotoTests.handle(url)
        let inspection = try await engine.inspect(handle, decoderSelection: RecipeProviderConfig.providerDefault, priority: .activeFit)
        _ = try await engine.materializeFit(handle, inspection: inspection, priority: .activeFit)
        let request = RenderRequest(
            variantID: VariantID(), generation: 1, source: handle, values: DevelopValues(exposure: try ExposureValue(hundredths: ev)),
            recipeHash: try SHA256Digest(bytes: [UInt8](repeating: 3, count: 32)), quality: .fit,
            view: ViewTransform(zoom: .fit, center: .center, canvasPixelWidth: 1200, canvasPixelHeight: 800), region: nil,
            diagnostic: diagnostic ? .highlightClipping(controlID: "exposure", gestureID: UUID()) : .none, display: .sRGBFallback, inputTimestamp: nil
        )
        let frame = try await engine.render(request)
        let texture = frame.texture
        try #require(texture.storageMode == .shared, "the presentation texture must be CPU-readable for this check")
        let bytesPerPixel: Int
        switch texture.pixelFormat {
        case .rgba16Float: bytesPerPixel = 8
        case .rgba32Float: bytesPerPixel = 16
        default: bytesPerPixel = 4
        }
        var data = Data(count: texture.width * texture.height * bytesPerPixel)
        data.withUnsafeMutableBytes { raw in
            texture.getBytes(raw.baseAddress!, bytesPerRow: texture.width * bytesPerPixel,
                             from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
        }
        return data
    }

    /// CoreGraphics' high-quality downscale of an 8-bit RGB raster, as packed RGB (optionally upside down).
    static func coreGraphicsDownscale(_ rendered: Rendered, width: Int, height: Int, flipped: Bool) throws -> Data {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let provider = try #require(CGDataProvider(data: rendered.bytes as CFData))
        let image = try #require(CGImage(
            width: rendered.width, height: rendered.height, bitsPerComponent: 8, bitsPerPixel: 24, bytesPerRow: rendered.width * 3, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: provider, decode: nil, shouldInterpolate: true,
            intent: .defaultIntent
        ))
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        try pixels.withUnsafeMutableBytes { raw in
            let context = try #require(CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                                 space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.interpolationQuality = .high
            if flipped {
                context.translateBy(x: 0, y: CGFloat(height))
                context.scaleBy(x: 1, y: -1)
            }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        var packed = Data(capacity: width * height * 3)
        for index in 0..<(width * height) { packed.append(contentsOf: pixels[(index * 4)..<(index * 4 + 3)]) }
        return packed
    }

    static func psnr(_ a: Data, _ b: Data) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var squares = 0.0
        a.withUnsafeBytes { first in
            b.withUnsafeBytes { second in
                for index in 0..<a.count {
                    let difference = Double(first[index]) - Double(second[index])
                    squares += difference * difference
                }
            }
        }
        let mse = squares / Double(a.count)
        return mse == 0 ? .infinity : 10 * log10(255 * 255 / mse)
    }
}
