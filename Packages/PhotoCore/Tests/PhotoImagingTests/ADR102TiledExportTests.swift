import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import Metal
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging

/// ADR-102 (user, 2026-10-24): exports of any size through the tiled full-resolution path.
///
/// - Halo: every spatial operator's declared halo covers what Core Image's own region-of-interest
///   walk says a band or tile reads (the windows are planned from that walk).
/// - Identity (ADR-102.3): with the same provider pixels (windows cut from one whole-frame
///   surface), the tiled graph equals the whole-frame graph **bit for bit**, for every operator of
///   the build and their combinations, at 8 and 16 bits, with full-width bands and with columns.
///   Windows rendered by the provider are measured against the whole frame and reported.
/// - Real files (explicit lists only; NOT RUN otherwise): the same matrix on public ≤ 36 MP files
///   (`TR_ADR102_IDENTITY_FILES`), and production exports of large public files with the item's
///   footprint (`TR_ADR102_LARGE_FILES`, run with `--filter ADR102LargeExportTests` in its own
///   process, ADR-091.5).
@Suite("ADR-102 tiled export: halos, identity, routing", .serialized)
struct ADR102TiledExportTests {
    static func engine() throws -> DevelopRenderEngine {
        try DevelopRenderEngine(configuration: DevelopRenderEngine.Configuration(kernelLibraryURL: photoImagingMetallib),
                                digester: TestDigester(), diskCache: nil)
    }

    // MARK: Recipes of the identity matrix (every operator of this build, alone and together)

    static func recipes() throws -> [(String, DevelopValues)] {
        [
            ("identity", DevelopValues()),
            ("exposure+0.5", DevelopValues(exposure: try ExposureValue(hundredths: 50))),
            ("basicTone", DevelopValues(basicTone: try BasicToneValues(contrast: 30, highlights: -40, shadows: 35, whites: 10, blacks: -10))),
            ("sharpen r1.0", DevelopValues(sharpen: try SharpenValues(amount: 80, radiusTenths: 10, detail: 25, masking: 0))),
            ("sharpen r3.0 masking40", DevelopValues(sharpen: try SharpenValues(amount: 120, radiusTenths: 30, detail: 60, masking: 40))),
            // detailBand v1 (OP-DETAIL-BAND-1, recipes that recorded it) and v2 (ADR-095, new edits): both qualified.
            ("clarity+40", DevelopValues(detailBand: try DetailBandValues(texture: 0, clarity: 40, version: 1))),
            ("texture+60", DevelopValues(detailBand: try DetailBandValues(texture: 60, clarity: 0, version: 1))),
            ("clarity-30 texture-20", DevelopValues(detailBand: try DetailBandValues(texture: -20, clarity: -30, version: 1))),
            ("v2 clarity+40", DevelopValues(detailBand: try DetailBandValues(texture: 0, clarity: 40, version: 2))),
            ("v2 texture+60", DevelopValues(detailBand: try DetailBandValues(texture: 60, clarity: 0, version: 2))),
            ("v2 clarity-30 texture-20", DevelopValues(detailBand: try DetailBandValues(texture: -20, clarity: -30, version: 2))),
            // Batch B1-B: Presence, the tone curve, the post-crop vignette and grain (seeded field).
            ("presence+curve", DevelopValues(
                presence: try PresenceValues(saturation: 25, vibrance: 40),
                toneCurve: try ToneCurveValues(parametric: try ParametricCurveValues(shadows: 20, darks: -10, lights: 15, highlights: -25))
            )),
            ("vignette+grain", DevelopValues(
                postCropVignette: try VignetteValues(amount: -40, midpoint: 40, roundness: 10, feather: 60),
                grain: try GrainValues(amount: 45, size: 30, roughness: 60, seed: 0x5452_4731)
            )),
            // Batch B1-C: geometry (S16 crop + straighten + quarter turn; S16b perspective), rendered in
            // S16's output tiles in both paths.
            ("crop+angle", DevelopValues(crop: try CropValues(left: 60_000, top: 40_000, right: 930_000, bottom: 970_000, angleHundredths: 735,
                                                               aspect: .original, dihedral: .turns(1, flipH: false), constrain: false))),
            ("perspective", DevelopValues(sharpen: try SharpenValues(amount: 70, radiusTenths: 12, detail: 30, masking: 0),
                                          perspective: try PerspectiveValues(vertical: 25, horizontal: -15, rotateTenths: 12, aspect: 0))),
            // Batch B1-H: S17b manual lens distortion (part of the geometry resample) and optical
            // vignetting (a gain by position), with sharpening before them.
            ("lens manual", DevelopValues(sharpen: try SharpenValues(amount: 60, radiusTenths: 10, detail: 25, masking: 0),
                                          lensManual: try LensManualValues(distortion: 35, vignettingAmount: 40, vignettingMidpoint: 40))),
            // Batch B1-J: defringe (S17d) reads `r + 1` beyond its pixels on the output frame. While
            // Defringe is inert (ADR-096, `DefringeAvailability.isEnabled` off) it is no graph node and
            // this row renders as the sharpening alone; its declared halo is in place for R1.
            ("defringe+sharpen", DevelopValues(
                sharpen: try SharpenValues(amount: 60, radiusTenths: 10, detail: 25, masking: 0),
                defringe: try DefringeValues(purpleAmount: 12, purpleHueLo: 30, purpleHueHi: 70, greenAmount: 8, greenHueLo: 40, greenHueHi: 60)
            )),
            ("all", DevelopValues(
                exposure: try ExposureValue(hundredths: -30),
                basicTone: try BasicToneValues(contrast: 20, highlights: -60, shadows: 40, whites: -5, blacks: 5),
                sharpen: try SharpenValues(amount: 90, radiusTenths: 15, detail: 40, masking: 25),
                detailBand: try DetailBandValues(texture: 35, clarity: 25),
                presence: try PresenceValues(saturation: -10, vibrance: 20),
                postCropVignette: try VignetteValues(amount: 30, midpoint: 50),
                grain: try GrainValues(amount: 25, size: 25, roughness: 50, seed: 0x5452_4731)
            )),
        ]
    }

    static func recipe(_ values: DevelopValues) -> DevelopRecipe {
        DevelopRecipe(sourceAssetID: AssetID(), providerConfig: BaselineRecipe(sourceAssetID: AssetID()).providerConfig,
                      exposure: values.exposure, basicTone: values.basicTone, presence: values.presence, colorMixer: values.colorMixer,
                      toneCurve: values.toneCurve, colorGrade: values.colorGrade, postCropVignette: values.postCropVignette,
                      grain: values.grain, sharpen: values.sharpen, detailBand: values.detailBand, crop: values.crop,
                      perspective: values.perspective, lensProfile: values.lensProfile, lensManual: values.lensManual, caAuto: values.caAuto,
                      cameraLook: values.cameraLook, defringe: values.defringe)
    }

    /// Batch B1-D: the output encoding and the output stage (resize, output sharpening) of a render.
    struct OutputOptions {
        var colorEncoding: OutputColorEncoding = .srgb
        var resize: ExportResizeSettings = .original
        var sharpening: ExportSharpeningSettings = .off
        var label = ""
    }

    static func outputVariants() -> [OutputOptions] {
        [
            OutputOptions(colorEncoding: .displayP3, label: "P3"),
            OutputOptions(colorEncoding: .prophoto, label: "ProPhoto"),
            // ADR-110: Rec.2020 renders into itur_2020 (tagged with TruongRoom's gamma 2.4 profile).
            OutputOptions(colorEncoding: .rec2020BT709, label: "Rec2020"),
            // ADR-112: Adobe RGB renders linear and is encoded 563/256 by the quantizer (same kernel on both paths).
            OutputOptions(colorEncoding: .adobeRGB1998, label: "AdobeRGB"),
            OutputOptions(resize: ExportResizeSettings(mode: .percent, a: Decimal(55), b: nil, unit: .px, dontEnlarge: true, ppi: 240),
                          sharpening: ExportSharpeningSettings(medium: .screen, amount: .high), label: "resize55+sharpen"),
            OutputOptions(sharpening: ExportSharpeningSettings(medium: .glossy, amount: .standard), label: "sharpen-only"),
        ]
    }

    struct Rendered {
        let bytes: [UInt8]
        let path: ExportRenderPath
        let windows: Int
        let width: Int
        let height: Int
        var seconds = 0.0
    }

    /// One export render of `url` with `values` (no encode), forced through `route` (nil: the planner).
    static func render(_ engine: DevelopRenderEngine, _ url: URL, _ values: DevelopValues, bitDepth: Int,
                       route: ExportPathOverride?, output: OutputOptions = OutputOptions()) async throws -> Rendered {
        engine.exportPathOverride.withLock { $0 = route }
        defer { engine.exportPathOverride.withLock { $0 = nil } }
        let t0 = Date()
        let handle = try S04OrientationAndRealPhotoTests.handle(url)
        let inspection = try await engine.inspectForExport(handle)
        let request = ExportRenderRequest(source: handle, inspection: inspection, recipe: recipe(values), bitDepth: bitDepth,
                                          colorEncoding: output.colorEncoding, resize: output.resize, sharpening: output.sharpening)
        let started = Date()
        if ProcessInfo.processInfo.environment["TR_ADR102_TRACE"] != nil { FileHandle.standardError.write(Data("ADR102 trace: prepare \(started.timeIntervalSince(t0))\n".utf8)) }
        var rendered = try await engine.withExportLease { lease -> Rendered in
            let outcome = try lease.render(request) { _ in }
            // One memcpy (an element-wise copy is slow in debug builds).
            let source = outcome.raster.bytes
            let bytes = [UInt8](unsafeUninitializedCapacity: source.count) { buffer, count in
                if let base = source.baseAddress, source.count > 0 { memcpy(buffer.baseAddress!, base, source.count) }
                count = source.count
            }
            return Rendered(bytes: bytes, path: outcome.renderPath, windows: outcome.windows,
                            width: outcome.raster.width, height: outcome.raster.height)
        }
        rendered.seconds = Date().timeIntervalSince(started)
        if ProcessInfo.processInfo.environment["TR_ADR102_TRACE"] != nil { FileHandle.standardError.write(Data("ADR102 trace: render \(rendered.seconds)\n".utf8)) }
        return rendered
    }

    /// Differing samples and the largest code difference of two packed rasters.
    static func compare(_ a: Rendered, _ b: Rendered, bitDepth: Int) -> (samples: Int, differing: Int, maxCodes: Int) {
        guard a.bytes.count == b.bytes.count else { return (0, -1, -1) }
        let samples = bitDepth == 16 ? a.bytes.count / 2 : a.bytes.count
        // Identical rasters (the common case) are found with one memcmp (the loops below are slow in debug builds).
        let same = a.bytes.withUnsafeBytes { x in b.bytes.withUnsafeBytes { y in memcmp(x.baseAddress!, y.baseAddress!, x.count) == 0 } }
        if same { return (samples, 0, 0) }
        var differing = 0, maxCodes = 0
        a.bytes.withUnsafeBufferPointer { x in
            b.bytes.withUnsafeBufferPointer { y in
                if bitDepth == 16 {
                    x.withMemoryRebound(to: UInt16.self) { x16 in
                        y.withMemoryRebound(to: UInt16.self) { y16 in
                            for index in 0..<x16.count where x16[index] != y16[index] {
                                differing += 1
                                maxCodes = max(maxCodes, abs(Int(x16[index]) - Int(y16[index])))
                            }
                        }
                    }
                } else {
                    for index in 0..<x.count where x[index] != y[index] {
                        differing += 1
                        maxCodes = max(maxCodes, abs(Int(x[index]) - Int(y[index])))
                    }
                }
            }
        }
        return (samples, differing, maxCodes)
    }

    // MARK: Routing and admission (engine)

    @Test("Routing: the planned path is taken; whole-frame for a source wider than 16,384 px tiles; no plan uses the static rule")
    func routing() throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        #expect(try engine.exportRoute(planned: .wholeFrame, width: 6960, height: 4640, bitDepth: 8, model: nil) == .wholeFrame)
        #expect(try engine.exportRoute(planned: .tiled, width: 6960, height: 4640, bitDepth: 8, model: nil)
            == .tiled(bandRows: 512, maximumColumns: nil, fromSurface: false))
        #expect(try engine.exportRoute(planned: .wholeFrame, width: 17_000, height: 96, bitDepth: 8, model: nil).isTiled)
        #expect(try engine.exportRoute(planned: nil, width: 6960, height: 4640, bitDepth: 16, model: nil) == .wholeFrame)
        #expect(try engine.exportRoute(planned: nil, width: 11_648, height: 8_736, bitDepth: 16, model: nil).isTiled)
        #expect(throws: PhotoError.self) { try engine.exportRoute(planned: .refused, width: 6960, height: 4640, bitDepth: 8, model: nil) }
        #expect(throws: PhotoError.self) { try engine.exportRoute(planned: nil, width: 70_000, height: 10, bitDepth: 8, model: nil) }
    }

    @Test("Admission: whole-frame where it fits (ADR-106: 12 GiB), tiled for a 102 MP 16-bit item, tiled items their own need-book population; observations change the need, never the path")
    func admissionPlans() throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        func item(_ width: Int, _ height: Int, _ format: ExportFormat, _ model: String) -> ExportItemDescriptor {
            ExportItemDescriptor(jobID: JobID(), itemID: 1, attempt: 0, width: width, height: height, format: format, encoderIdentity: "t",
                                 encoderResidentBytes: 0, outputEstimateBytes: 0, cameraModel: model)
        }
        let r7 = engine.exportPlan(item(6960, 4640, .tiff, "Canon EOS R7"))
        #expect(r7.path == .wholeFrame)
        // ADR-106 (12 GiB per item): a 45 MP 16-bit item fits whole-frame; a 102 MP 16-bit item tiles.
        let d850 = engine.exportPlan(item(8256, 5504, .tiff, "NIKON D850"))
        #expect(d850.path == .wholeFrame && d850.need < ExportLimits.exportMemoryBudgetBytes)
        // The real-use sources of test12 (public 45.4 MP D850, 60.2 MP A7R IV; JPEG and 16-bit TIFF)
        // plan whole-frame at ADR-106's budget: test12 and ADR102-RU1 expect that path for them.
        for (width, height, model) in [(8256, 5504, "NIKON D850"), (9504, 6336, "ILCE-7RM4")] {
            for format in [ExportFormat.jpeg, .tiff] {
                let plan = engine.exportPlan(item(width, height, format, model))
                #expect(plan.path == .wholeFrame && plan.need < ExportLimits.exportMemoryBudgetBytes, "\(model) \(format): \(plan)")
            }
        }
        // ADR-111: an 8-bit item renders at full float too, so a 102 MP JPEG now tiles as the 16-bit one
        // does (at half float its whole-frame first-item need, 122 B/px, fitted 12 GiB; at 134 B/px it does not).
        let gfxJPEG = engine.exportPlan(item(11_648, 8_736, .jpeg, "GFX100"))
        #expect(gfxJPEG.path == .tiled && gfxJPEG.need < ExportLimits.exportMemoryBudgetBytes, "\(gfxJPEG)")
        let gfx = engine.exportPlan(item(11_648, 8_736, .tiff, "GFX100"))
        #expect(gfx.path == .tiled && gfx.need < ExportLimits.exportMemoryBudgetBytes)
        // The lane descriptor carries the plan's need and the tiled population.
        let lane = engine.exportLaneDescriptor(for: item(11_648, 8_736, .tiff, "GFX100"))
        #expect(lane.estimateVariant == HeavyJobDescriptor.exportVariant(model: "GFX100", precision: .fullFloat, tiled: true))
        #expect(lane.estimate.residentBytes == engine.exportPlan(item(11_648, 8_736, .tiff, "GFX100")).need)
        // A tiled item's observation never lowers (or raises) a whole-frame item of the same model.
        engine.exportNeedBook.record(peakAboveStart: 1 << 20, item: ExportNeedBook.Item(model: "Canon EOS R7", precision: .fullFloat,
                                                                                        pixels: 1_000_000, tiled: true))
        #expect(engine.exportNeedBook.observedBytesPerPixel(model: "Canon EOS R7", precision: .fullFloat) == nil)
        // B1-A review: the path is the descriptor's whatever this session observed. Observations of
        // every population change only the need; a whole-frame model observed over the budget is
        // refused with that reason, never switched to tiled (its pixels never depend on the session).
        let oddItem = item(6000, 5000, .jpeg, "Odd body")
        #expect(engine.exportPlan(oddItem).path == oddItem.renderPath)
        engine.exportNeedBook.record(peakAboveStart: 1 << 30, item: ExportNeedBook.Item(model: "Odd body", precision: .fullFloat,
                                                                                        pixels: 30_000_000, tiled: true))
        engine.exportNeedBook.record(peakAboveStart: 2 << 30, item: ExportNeedBook.Item(model: "Odd body", precision: .fullFloat,
                                                                                        pixels: 30_000_000))
        #expect(engine.exportPlan(oddItem).path == .wholeFrame, "an observation within the budget changes the need only")
        engine.exportNeedBook.record(peakAboveStart: 13 << 30, item: ExportNeedBook.Item(model: "Odd body", precision: .fullFloat,
                                                                                         pixels: 30_000_000))
        let odd = engine.exportPlan(oddItem)
        #expect(odd.path == .refused && odd.refusal?.contains("in this session") == true)
        guard case .refused = engine.admitExport(oddItem) else {
            Issue.record("an observed whole-frame need over the budget is refused, never tiled")
            return
        }
        // Over many sizes and both depths the plan's path is the descriptor's or a refusal, never another path.
        for (width, height) in [(6000, 4000), (8256, 5504), (11_648, 8_736), (17_000, 2_000)] {
            for format in [ExportFormat.jpeg, .tiff] {
                let probe = item(width, height, format, "Odd body")
                #expect([probe.renderPath, .refused].contains(engine.exportPlan(probe).path), "\(width)x\(height) \(format)")
            }
        }
        // Nothing fits: refused with the reason.
        guard case .refused(let error) = engine.admitExport(item(60_000, 60_000, .tiff, "Odd body")) else {
            Issue.record("a 3.6 GP item must be refused")
            return
        }
        #expect(error.safeDiagnostic.contains("even in tiles"))
    }

    @Test("Tiled items are their own estimate population (never mixed with whole-frame observations)")
    func tiledVariant() {
        let whole = HeavyJobDescriptor.exportVariant(model: "NIKON D850", precision: .fullFloat)
        let tiled = HeavyJobDescriptor.exportVariant(model: "NIKON D850", precision: .fullFloat, tiled: true)
        #expect(whole != tiled && tiled.hasSuffix("|tiled"))
        let item = ExportItemDescriptor(jobID: JobID(), itemID: 0, attempt: 0, width: 17_000, height: 2_000, format: .jpeg, encoderIdentity: "t",
                                        encoderResidentBytes: 0, outputEstimateBytes: 0, cameraModel: "NIKON D850")
        #expect(item.renderPath == .tiled && HeavyJobDescriptor.export(item).estimateVariant == tiled)
    }

    // MARK: Declared halos against Core Image's regions of interest

    @Test("Declared halo per spatial operator covers Core Image's region of interest of every band and tile (interior, edges, corners)",
          .enabled(if: photoImagingMetallib != nil))
    func declaredHalosCoverRegionsOfInterest() throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        let width = 3000, height = 2000
        let full = PixelRect(x: 0, y: 0, width: width, height: height)
        let constants = DetailBandConstants.current
        let clarity = ClarityCoefficients(width: 64, height: 43, radius: 6, epsilon: constants.clarityEpsilon, constantsVersion: constants.version,
                                          a: [Float](repeating: 1, count: 64 * 43), b: [Float](repeating: 0, count: 64 * 43))
        let local = LocalFilterContext(frame: LocalFilterFrame(scale: 1, extent: CGRect(x: 0, y: 0, width: width, height: height)),
                                       sharpenThreshold: SharpenMaskThreshold(value: 0.01, reference: .frame, samples: 1), clarity: clarity)
        var cases = try Self.recipes()
        for radius in [5, 10, 20, 30] {
            cases.append(("sharpen r\(radius)", DevelopValues(sharpen: try SharpenValues(amount: 100, radiusTenths: radius, detail: 100, masking: 50))))
        }
        let tiles = [PixelRect(x: 1000, y: 700, width: 512, height: 512), PixelRect(x: 0, y: 0, width: width, height: 512),
                     PixelRect(x: 0, y: 1536, width: width, height: 464), PixelRect(x: 2744, y: 1700, width: 256, height: 300)]
        var rows: [[String: Any]] = []
        for (name, values) in cases {
            // ADR-144 P5: a basicTone-version-2 Whites stage needs its anchor (the engine resolves it; a pointwise scalar, so
            // any value matching the recipe's H/S/C and exposure leaves the region of interest unchanged).
            let tone = values.basicTone
            let local = local.adding(whitesAnchor: WhitesAnchorBlocks.isNeeded(values)
                ? WhitesAnchor(value: -0.2, exposureHundredths: values.exposure.hundredths, highlights: tone.highlights, shadows: tone.shadows,
                               contrast: tone.contrast, blockCount: 1) : nil)
            let declared = DevelopRenderEngine.declaredExportHalo(values, imageWidth: width, imageHeight: height)
            let spatial = DevelopGraph.nodes(values).contains { node in
                switch node {
                case .sharpen, .detailBand, .geometry: true
                default: false
                }
            }
            #expect(spatial == (declared > 0), "\(name): a declared halo exactly for spatial operators")
            // Batch B1-C: with a geometry node the tiles are OUTPUT tiles (S16's 512 × 512, map at the
            // tile's center) and the declared halo is around the tile's source box by the plan.
            let geometry = GeometryPlan(values: values, sourceWidth: width, sourceHeight: height)
            let outputTiles = geometry.isRenderIdentity ? tiles
                : GeometryExportTiling.bands(outputWidth: geometry.outputWidth, outputHeight: geometry.outputHeight).flatMap { $0 }
                    .enumerated().filter { $0.offset % 7 == 0 }.map(\.element)
            let surface = GeometrySurface.whole(imageWidth: width, imageHeight: height)
            for tile in outputTiles {
                let found = try ExportWindows.window(for: tile, imageWidth: width, imageHeight: height,
                                                     outputHeight: geometry.isRenderIdentity ? height : geometry.outputHeight, declaredHalo: 0) { source in
                    if geometry.isRenderIdentity {
                        return try DevelopGraph.apply(values, to: source, execution: engine.configuration.exposureExecution, kernels: engine.kernels,
                                                      local: local)
                    }
                    let staged = try DevelopGraph.applyStages(values, to: source, surface: surface, anchor: GeometryExportTiling.anchor(of: tile),
                                                              execution: engine.configuration.exposureExecution, kernels: engine.kernels, local: local)
                    return try DevelopGraph.composed(staged, kernels: engine.kernels)
                }
                // With a geometry node the tile's source box by the plan, widened by the declared halo,
                // must hold the walk's region of interest.
                let around = geometry.isRenderIdentity ? tile : geometry.sourceBounds(ofOutput: tile)
                guard let roi = found.regionOfInterest else {
                    #expect(!geometry.isRenderIdentity && around.intersection(full).isEmpty, "\(name) \(tile): no region of interest")
                    rows.append(["recipe": name, "tile": "\(tile)", "declaredHalo": declared, "roi": "none (fill only)"])
                    continue
                }
                let allowed = ExportWindows.expanded(around, by: declared).intersection(full)
                #expect(allowed.contains(roi), "\(name) \(tile): ROI \(roi) exceeds the declared halo \(declared) (\(allowed))")
                if geometry.isRenderIdentity {
                    #expect(roi.contains(tile), "\(name) \(tile): ROI \(roi) covers the tile")
                    if spatial, tile.x > 100, tile.maxX < width - 100 {
                        #expect(roi.width > tile.width, "\(name): the walk sees the operator's reach")
                    }
                }
                rows.append(["recipe": name, "tile": "\(tile)", "declaredHalo": declared, "roi": "\(roi)", "sourceBox": "\(around)"])
            }
        }
        writeADR102Evidence("halo-roi.json", ["imageWidth": width, "imageHeight": height, "rows": rows])
    }

    // MARK: Identity (synthetic source)

    @Test("ADR-102.3 identity: windows of one whole-frame surface give the whole-frame raster bit for bit — every operator, 8 and 16 bits, full-width bands and columns",
          .enabled(if: photoImagingMetallib != nil))
    func identitySynthetic() async throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        let url = try ADR102Fixture.linearDNG(width: 1_100, height: 820, seed: 7)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var rows: [[String: Any]] = []
        for (name, values) in try Self.recipes() {
            for bitDepth in [8, 16] {
                let whole = try await Self.render(engine, url, values, bitDepth: bitDepth, route: .wholeFrame)
                #expect(whole.path == .wholeFrame)
                for (label, route) in [("bands128", ExportPathOverride.tiledFromSurface(bandRows: 128, maximumColumns: nil)),
                                       ("tiles96x200", .tiledFromSurface(bandRows: 96, maximumColumns: 200)),
                                       ("provider-bands128", .tiledFromProvider(bandRows: 128, maximumColumns: nil)),
                                       ("provider-tiles96x200", .tiledFromProvider(bandRows: 96, maximumColumns: 200))] {
                    let tiled = try await Self.render(engine, url, values, bitDepth: bitDepth, route: route)
                    #expect(tiled.path == .tiled && tiled.width == whole.width && tiled.height == whole.height)
                    let compared = Date()
                    let result = Self.compare(whole, tiled, bitDepth: bitDepth)
                    if ProcessInfo.processInfo.environment["TR_ADR102_TRACE"] != nil { FileHandle.standardError.write(Data("ADR102 trace: compare \(Date().timeIntervalSince(compared))\n".utf8)) }
                    if label.hasPrefix("provider") {
                        // Windows rendered by the provider: measured (the decoder may depend on the region).
                        rows.append(["recipe": name, "bits": bitDepth, "route": label, "differing": result.differing,
                                     "samples": result.samples, "maxCodes": result.maxCodes, "windows": tiled.windows,
                                     "seconds": tiled.seconds, "wholeSeconds": whole.seconds])
                    } else {
                        #expect(result.differing == 0, "\(name) \(bitDepth)-bit \(label): \(result.differing) samples differ (max \(result.maxCodes) codes)")
                        rows.append(["recipe": name, "bits": bitDepth, "route": label, "differing": result.differing, "samples": result.samples,
                                     "identical": result.differing == 0, "windows": tiled.windows, "seconds": tiled.seconds,
                                     "wholeSeconds": whole.seconds])
                    }
                }
            }
        }
        // Batch B1-D: the output encodings and the output stage, on the combined recipe.
        let all = try #require(try Self.recipes().last?.1)
        // INT-1 (batch B1-G): the output stage after a geometry node (a turned, straightened crop).
        let cropped = try #require(try Self.recipes().first { $0.0 == "crop+angle" }?.1)
        var cases = Self.outputVariants().map { (all, $0) }
        for output in Self.outputVariants() where output.label.contains("sharpen") {
            var labelled = output
            labelled.label = "crop+angle + " + output.label
            cases.append((cropped, labelled))
        }
        for (recipeValues, output) in cases {
            let all = recipeValues
            for bitDepth in [8, 16] {
                let whole = try await Self.render(engine, url, all, bitDepth: bitDepth, route: .wholeFrame, output: output)
                for (label, route) in [("bands128", ExportPathOverride.tiledFromSurface(bandRows: 128, maximumColumns: nil)),
                                       ("provider-bands128", .tiledFromProvider(bandRows: 128, maximumColumns: nil))] {
                    let tiled = try await Self.render(engine, url, all, bitDepth: bitDepth, route: route, output: output)
                    #expect(tiled.width == whole.width && tiled.height == whole.height, "\(output.label)")
                    let result = Self.compare(whole, tiled, bitDepth: bitDepth)
                    if !label.hasPrefix("provider") {
                        #expect(result.differing == 0, "all + \(output.label) \(bitDepth)-bit \(label): \(result.differing) differ (max \(result.maxCodes))")
                    }
                    rows.append(["recipe": output.label.hasPrefix("crop") ? output.label : "all + " + output.label, "bits": bitDepth, "route": label, "differing": result.differing,
                                 "samples": result.samples, "maxCodes": result.maxCodes, "windows": tiled.windows])
                }
            }
        }
        writeADR102Evidence("identity-synthetic.json", ["source": "project-made LinearRaw DNG 1100x820", "rows": rows])
    }

    @Test("ADR-102.3 identity with a camera look (B1-J, S18a): surface bands and tiles give the whole-frame raster bit for bit",
          .enabled(if: photoImagingMetallib != nil))
    func identityCameraLook() async throws {
        let lookStore = S18CameraLookImagingTests.store()
        var configuration = DevelopRenderEngine.Configuration(kernelLibraryURL: photoImagingMetallib)
        configuration.cameraLookStore = lookStore
        let engine = try DevelopRenderEngine(configuration: configuration, digester: TestDigester(), diskCache: nil)
        defer { engine.shutdown() }
        // The synthetic test looks apply to "Canon EOS R7" (Tests/Fixtures/camera-looks); the
        // project-made pixels are tagged with that model so the export's look guard admits them.
        let url = try ADR102Fixture.linearDNG(width: 1_100, height: 820, seed: 11, camera: ("Canon", "Canon EOS R7"))
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let look = CameraLookValues(look: try S18CameraLookImagingTests.reference(lookStore, id: "test.synthetic.a", version: 1))
        let values = DevelopValues(
            exposure: try ExposureValue(hundredths: 20), sharpen: try SharpenValues(amount: 70, radiusTenths: 12, detail: 30, masking: 10),
            detailBand: try DetailBandValues(texture: 20, clarity: 15), cameraLook: look
        )
        for bitDepth in [8, 16] {
            let whole = try await Self.render(engine, url, values, bitDepth: bitDepth, route: .wholeFrame)
            for (label, route) in [("bands128", ExportPathOverride.tiledFromSurface(bandRows: 128, maximumColumns: nil)),
                                   ("tiles96x200", .tiledFromSurface(bandRows: 96, maximumColumns: 200))] {
                let tiled = try await Self.render(engine, url, values, bitDepth: bitDepth, route: route)
                let result = Self.compare(whole, tiled, bitDepth: bitDepth)
                #expect(tiled.path == .tiled && result.differing == 0,
                        "look \(bitDepth)-bit \(label): \(result.differing) samples differ (max \(result.maxCodes) codes)")
            }
        }
        #expect(engine.cameraLooks.counts.builds >= 1, "the look was rendered")
    }

    @Test("A source wider than 16,384 px exports tiled from the provider: columns, the full size, no seam step at the column joins",
          .enabled(if: photoImagingMetallib != nil))
    func widerThanASurface() async throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        let url = try ADR102Fixture.linearDNG(width: 17_000, height: 160, seed: 11)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let values = DevelopValues(sharpen: try SharpenValues(amount: 80, radiusTenths: 10, detail: 25, masking: 20),
                                   detailBand: try DetailBandValues(texture: 30, clarity: 0))
        let rendered = try await Self.render(engine, url, values, bitDepth: 8, route: nil)
        #expect(rendered.path == .tiled && rendered.width == 17_000 && rendered.height == 160)
        let plan = ExportTilePlan(width: 17_000, height: 160)
        #expect(plan.columnWidths.count >= 3 && rendered.windows >= plan.tileCount)
        // The joins between columns are not steps: the mean absolute difference across each join
        // stays within the image's own neighbouring-column differences.
        func column(_ x: Int) -> [Int] { (0..<160).flatMap { y in (0..<3).map { Int(rendered.bytes[(y * 17_000 + x) * 3 + $0]) } } }
        func meanDifference(_ x: Int) -> Double { zip(column(x), column(x + 1)).map { Double(abs($0 - $1)) }.reduce(0, +) / Double(160 * 3) }
        var x = 0
        var typical: [Double] = []
        for offset in stride(from: 50, to: 16_900, by: 211) { typical.append(meanDifference(offset)) }
        let bound = (typical.max() ?? 0) + 1
        for width in plan.columnWidths.dropLast() {
            x += width
            #expect(meanDifference(x - 1) <= bound, "join at \(x): \(meanDifference(x - 1)) vs neighbours ≤ \(bound)")
        }
    }

    // MARK: Identity and measurement on real files (explicit lists only)

    static let identityFiles: [URL] = ProcessInfo.processInfo.environment["TR_ADR102_IDENTITY_FILES"].map {
        $0.split(separator: ":").map { URL(fileURLWithPath: String($0)) }
    } ?? []

    @Test("ADR-102.3 identity on real ≤ 36 MP files: surface windows bit-identical; provider windows measured against the whole frame",
          .enabled(if: !identityFiles.isEmpty && photoImagingMetallib != nil))
    func identityRealFiles() async throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        let all = try Self.recipes()
        let chosen = all.filter { ["identity", "sharpen r3.0 masking40", "clarity+40", "vignette+grain", "crop+angle", "all"].contains($0.0) }
        var rows: [[String: Any]] = []
        for url in Self.identityFiles {
            let handle = try S04OrientationAndRealPhotoTests.handle(url)
            for (name, values) in chosen {
                for bitDepth in [8, 16] {
                    let whole = try await Self.render(engine, url, values, bitDepth: bitDepth, route: .wholeFrame)
                    for (label, route) in [("surface-bands512", ExportPathOverride.tiledFromSurface(bandRows: 512, maximumColumns: nil)),
                                           ("surface-tiles512x2048", .tiledFromSurface(bandRows: 512, maximumColumns: 2048)),
                                           ("provider-bands512", .tiledFromProvider(bandRows: 512, maximumColumns: nil))] {
                        let tiled = try await Self.render(engine, url, values, bitDepth: bitDepth, route: route)
                        let result = Self.compare(whole, tiled, bitDepth: bitDepth)
                        if label.hasPrefix("surface") {
                            #expect(result.differing == 0, "\(url.lastPathComponent) \(name) \(bitDepth)-bit \(label): \(result.differing) differ")
                        }
                        rows.append(["file": url.lastPathComponent, "camera": handle.cameraModel ?? "?", "width": whole.width, "height": whole.height,
                                     "recipe": name, "bits": bitDepth, "route": label, "samples": result.samples, "differing": result.differing,
                                     "fractionDiffering": Double(result.differing) / Double(max(1, result.samples)), "maxCodes": result.maxCodes,
                                     "windows": tiled.windows])
                    }
                }
            }
        }
        writeADR102Evidence("identity-real.json", ["rows": rows])
    }
}

/// ADR-102 real large-file exports with the item's footprint (public files only; explicit list;
/// own process: `--filter ADR102LargeExportTests`). Each file is exported as JPEG and as 16-bit
/// TIFF through the production planner (the lease with the item's descriptor), encoded and
/// reopened; the footprint is sampled every 5 ms from before the lease to after the encode.
@Suite("ADR-102 large real exports (explicit list; own process)", .serialized)
struct ADR102LargeExportTests {
    static let files: [URL] = ProcessInfo.processInfo.environment["TR_ADR102_LARGE_FILES"].map {
        $0.split(separator: ":").map { URL(fileURLWithPath: String($0)) }
    } ?? []
    /// Measurement knobs (lab only): `TR_ADR102_RECIPE=identity` renders the identity recipe instead
    /// of sharpening + Clarity + Texture; `TR_ADR102_BAND_ROWS=n` forces tiled bands of n rows;
    /// `TR_ADR102_FORMATS=jpeg|tiff16|both`.
    static let environment = ProcessInfo.processInfo.environment

    /// `TR_ADR102_SYNTHETIC=WxH[,WxH…]` adds project-made Bayer DNGs of those sizes (medium-format
    /// memory probe while no public file of that size is in the lab).
    static let synthetic: [(Int, Int)] = (environment["TR_ADR102_SYNTHETIC"] ?? "").split(separator: ",").compactMap { size in
        let parts = size.split(separator: "x").compactMap { Int($0) }
        return parts.count == 2 ? (parts[0], parts[1]) : nil
    }

    @Test("45–100 MP public files (and project-made medium-format mosaics) export through the planned path inside the item budget (ADR-106: 12 GiB); footprint recorded",
          .enabled(if: (!files.isEmpty || !synthetic.isEmpty) && photoImagingMetallib != nil))
    func largeExports() async throws {
        let engine = try ADR102TiledExportTests.engine()
        defer { engine.shutdown() }
        var rows: [[String: Any]] = []
        var made: [URL] = []
        defer { for url in made { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) } }
        for (width, height) in Self.synthetic { made.append(try ADR102Fixture.linearDNG(width: width, height: height, seed: 5, cfa: true)) }
        for url in Self.files + made {
            let handle = try S04OrientationAndRealPhotoTests.handle(url)
            let oriented = handle.orientation.orientedSize(width: handle.declaredWidth, height: handle.declaredHeight)
            let formats: [ExportFormat] = switch Self.environment["TR_ADR102_FORMATS"] {
            case "jpeg": [.jpeg]
            case "tiff16": [.tiff]
            default: [.jpeg, .tiff]
            }
            for format in formats {
                let inspection = try await engine.inspectForExport(handle)
                let encoder: any ImageEncoder = format == .jpeg ? ImageIOJPEGEncoder() : ImageIOTIFFEncoder()
                let settings = ExportSettings(format: format)
                let estimate = encoder.estimate(width: oriented.width, height: oriented.height, settings: settings)
                let item = ExportItemDescriptor(jobID: JobID(), itemID: 1, attempt: 0, width: oriented.width, height: oriented.height, format: format,
                                                encoderIdentity: encoder.identity, encoderResidentBytes: estimate.residentBytes,
                                                outputEstimateBytes: estimate.outputBytes, cameraModel: handle.cameraModel)
                let plan = engine.exportPlan(item)
                let values: DevelopValues = switch Self.environment["TR_ADR102_RECIPE"] {
                case "identity": DevelopValues()
                case "sharpen": DevelopValues(sharpen: try SharpenValues(amount: 60, radiusTenths: 10, detail: 25, masking: 20))
                case "sharpen-nomask": DevelopValues(sharpen: try SharpenValues(amount: 60, radiusTenths: 10, detail: 25, masking: 0))
                case "clarity": DevelopValues(detailBand: try DetailBandValues(texture: 0, clarity: 20))
                case "texture": DevelopValues(detailBand: try DetailBandValues(texture: 20, clarity: 0))
                default: DevelopValues(sharpen: try SharpenValues(amount: 60, radiusTenths: 10, detail: 25, masking: 20),
                                       detailBand: try DetailBandValues(texture: 20, clarity: 20))
                }
                if let rows = Self.environment["TR_ADR102_BAND_ROWS"].flatMap(Int.init) {
                    engine.exportPathOverride.withLock { $0 = .tiledFromProvider(bandRows: rows, maximumColumns: nil) }
                }
                defer { engine.exportPathOverride.withLock { $0 = nil } }
                let request = ExportRenderRequest(source: handle, inspection: inspection, recipe: ADR102TiledExportTests.recipe(values),
                                                  bitDepth: format.defaultBitDepth)
                let sampler = FootprintSampler()
                let file = FileManager.default.temporaryDirectory.appending(path: "adr102-\(UUID().uuidString).\(format.fileExtension)")
                defer { try? FileManager.default.removeItem(at: file) }
                let started = Date()
                let facts = try await engine.withExportLease(for: item) { lease -> [String: Int] in
                    let outcome = try lease.render(request) { _ in }
                    let afterRender = MetalRenderContext.physicalFootprint()
                    let sink = MemorySink()
                    _ = try encoder.encode(outcome.raster, metadata: OutputMetadata.requiredOnly(software: "ADR-102"), settings: settings,
                                           sink: .consumer(sink), isCancelled: { false })
                    try sink.data.write(to: file)
                    return ["tiled": outcome.renderPath == .tiled ? 1 : 0, "windows": outcome.windows, "bands": outcome.bands,
                            "providerMs": outcome.providerMilliseconds, "graphMs": outcome.graphMilliseconds,
                            "footprintAtStart": outcome.footprintAtStart, "footprintAfterProvider": outcome.footprintAfterProvider,
                            "footprintAfterRender": afterRender, "width": outcome.raster.width, "height": outcome.raster.height, "bytes": sink.data.count]
                }
                let peak = sampler.stop()
                let reopened = try ImageIOOutputInspector().inspect(fileAt: file)
                #expect(reopened.failedCheck(expectedWidth: oriented.width, expectedHeight: oriented.height, settings: settings) == nil)
                #expect(peak.peak < ExportLimits.exportMemoryBudgetBytes, "\(url.lastPathComponent) \(format): peak \(peak.peak)")
                var row: [String: Any] = facts
                row["renderPath"] = facts["tiled"] == 1 ? "tiled" : "wholeFrame"
                row["file"] = url.lastPathComponent
                row["camera"] = handle.cameraModel ?? "?"
                row["megapixels"] = Double(oriented.width * oriented.height) / 1e6
                row["format"] = format.rawValue
                row["plannedPath"] = plan.path.rawValue
                row["plannedNeed"] = plan.need
                row["wholeFrameNeed"] = ExportItemDescriptor.wholeFrameNeed(item.wholeFrameEstimate, model: handle.cameraModel,
                                                                             precision: item.renderPrecision, pixels: oriented.width * oriented.height)
                row["peakFootprint"] = peak.peak
                row["startFootprint"] = peak.start
                row["peakAboveStart"] = peak.peak - peak.start
                row["peakAboveStartBytesPerPixel"] = Double(peak.peak - peak.start) / Double(oriented.width * oriented.height)
                row["seconds"] = Date().timeIntervalSince(started)
                row["lifetimeMaximumFootprint"] = MetalRenderContext.lifetimeMaximumFootprint()
                rows.append(row)
            }
        }
        writeADR102Evidence(Self.environment["TR_ADR102_EVIDENCE_NAME"] ?? "large-exports.json", ["host": ProcessInfo.processInfo.hostName.isEmpty ? "?" : "reference Mac",
                                                   "budgetBytes": ExportLimits.exportMemoryBudgetBytes, "rows": rows])
    }
}

/// The process footprint sampled every 5 ms on its own thread.
final class FootprintSampler: @unchecked Sendable {
    private let state = Protected((peak: 0, stopped: false))
    private let done = DispatchSemaphore(value: 0)
    let start = MetalRenderContext.physicalFootprint()

    init() {
        state.withLock { $0.peak = start }
        let thread = Thread { [state, done] in
            while !state.withLock({ $0.stopped }) {
                let now = MetalRenderContext.physicalFootprint()
                state.withLock { $0.peak = max($0.peak, now) }
                usleep(5_000)
            }
            done.signal()
        }
        thread.start()
    }

    func stop() -> (start: Int, peak: Int) {
        state.withLock { $0.stopped = true }
        done.wait()
        return (start, state.withLock { max($0.peak, MetalRenderContext.physicalFootprint()) })
    }
}

let adr102Evidence: URL? = ProcessInfo.processInfo.environment["TR_ADR102_EVIDENCE"].flatMap {
    $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true)
}

func writeADR102Evidence(_ name: String, _ object: Any) {
    guard let adr102Evidence, JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return }
    try? FileManager.default.createDirectory(at: adr102Evidence, withIntermediateDirectories: true)
    try? data.write(to: adr102Evidence.appending(path: name))
}

/// Project-made test images (MIT; no third-party content): a minimal uncompressed LinearRaw DNG
/// (DNG 1.4, three 16-bit samples per pixel, camera space linear sRGB, D65), written the way
/// `Tests/Fixtures/orientation/make_orientation_dngs.py` writes its fixtures, at any size, with a
/// deterministic detailed pattern (gradients, fine texture, hard edges and lines) so that every
/// spatial operator has work to do.
enum ADR102Fixture {
    /// `camera`: the Make and Model tags (a camera look's applicability names a model; the
    /// fixture's pixels are project-made whatever it names).
    static func linearDNG(width: Int, height: Int, seed: UInt64, cfa: Bool = false,
                          camera: (make: String, model: String) = ("TruongRoom", "ADR-102 Fixture")) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "adr102-dng-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "synthetic-\(width)x\(height)\(cfa ? "-cfa" : "").dng")
        try data(width: width, height: height, seed: seed, cfa: cfa, camera: camera).write(to: url)
        return url
    }

    /// A Bayer (RGGB) mosaic of the same pattern, one 16-bit sample per pixel, with sensor-like
    /// noise: Apple's decoder demosaics and denoises it like a camera DNG (the large-source memory
    /// probe; medium-format sizes without a public file).
    static func mosaic(width: Int, height: Int, seed: UInt64) -> [UInt8] {
        let rgb = pixels(width: width, height: height, seed: seed)
        var bytes = [UInt8](repeating: 0, count: width * height * 2)
        var state = seed &* 0xD1B5_4A32_D192_ED03 | 1
        rgb.withUnsafeBufferPointer { source in
            bytes.withUnsafeMutableBufferPointer { out in
                for y in 0..<height {
                    for x in 0..<width {
                        let channel = (y % 2 == 0) ? (x % 2 == 0 ? 0 : 1) : (x % 2 == 0 ? 1 : 2)
                        let index = (y * width + x) * 6 + channel * 2
                        var value = Int(source[index]) | Int(source[index + 1]) << 8
                        state ^= state << 13; state ^= state >> 7; state ^= state << 17
                        value += Int(state % 1_201) - 600
                        let clamped = UInt16(max(0, min(65_535, value)))
                        out[(y * width + x) * 2] = UInt8(clamped & 0xFF)
                        out[(y * width + x) * 2 + 1] = UInt8(clamped >> 8)
                    }
                }
            }
        }
        return bytes
    }

    static func pixels(width: Int, height: Int, seed: UInt64) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: width * height * 6)
        var state = seed &* 0x9E37_79B9_7F4A_7C15 | 1
        func noise() -> Double {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return Double(state % 10_000) / 10_000 - 0.5
        }
        for y in 0..<height {
            for x in 0..<width {
                let fx = Double(x) / Double(max(1, width - 1)), fy = Double(y) / Double(max(1, height - 1))
                var base = 0.04 + 0.5 * fx * (0.4 + 0.6 * fy)
                if (x / 37 + y / 29) % 2 == 0 { base *= 1.6 }            // hard-edged blocks
                if x % 53 == 0 || y % 47 == 0 { base = 0.85 }             // one-pixel lines
                if abs(x - y * width / max(1, height)) < 2 { base = 0.02 } // a dark diagonal
                let texture = 0.04 * noise()
                let rgb = [base * 1.05 + texture, base + texture * 0.8, base * 0.9 + texture * 1.2]
                for c in 0..<3 {
                    let value = UInt16(max(0, min(65_535, (rgb[c] * 65_535).rounded())))
                    let index = (y * width + x) * 6 + c * 2
                    bytes[index] = UInt8(value & 0xFF)
                    bytes[index + 1] = UInt8(value >> 8)
                }
            }
        }
        return bytes
    }

    static func data(width: Int, height: Int, seed: UInt64, cfa: Bool = false,
                     camera: (make: String, model: String) = ("TruongRoom", "ADR-102 Fixture")) throws -> Data {
        let image = cfa ? mosaic(width: width, height: height, seed: seed) : pixels(width: width, height: height, seed: seed)
        let samples: UInt16 = cfa ? 1 : 3
        enum Kind: UInt16 { case byte = 1, ascii = 2, short = 3, long = 4, rational = 5, srational = 10 }
        struct Entry { let tag: UInt16; let kind: Kind; let count: UInt32; let payload: [UInt8] }
        func le16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8)] }
        func le32(_ v: UInt32) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8(v >> 24)] }
        func ascii(_ s: String) -> [UInt8] { Array(s.utf8) + [0] }
        func rational(_ n: UInt32, _ d: UInt32) -> [UInt8] { le32(n) + le32(d) }
        func srational(_ v: Double) -> [UInt8] { le32(UInt32(bitPattern: Int32((v * 10_000).rounded()))) + le32(10_000) }
        let xyzToSRGB = [3.2404542, -1.5371385, -0.4985314, -0.9692660, 1.8760108, 0.0415560, 0.0556434, -0.2040259, 1.0572252]
        var entries: [Entry] = [
            Entry(tag: 254, kind: .long, count: 1, payload: le32(0)),
            Entry(tag: 256, kind: .long, count: 1, payload: le32(UInt32(width))),
            Entry(tag: 257, kind: .long, count: 1, payload: le32(UInt32(height))),
            cfa ? Entry(tag: 258, kind: .short, count: 1, payload: le16(16))
                : Entry(tag: 258, kind: .short, count: 3, payload: le16(16) + le16(16) + le16(16)),
            Entry(tag: 259, kind: .short, count: 1, payload: le16(1)),
            Entry(tag: 262, kind: .short, count: 1, payload: le16(cfa ? 32_803 : 34_892)),
            Entry(tag: 271, kind: .ascii, count: UInt32(ascii(camera.make).count), payload: ascii(camera.make)),
            Entry(tag: 272, kind: .ascii, count: UInt32(ascii(camera.model).count), payload: ascii(camera.model)),
            Entry(tag: 273, kind: .long, count: 1, payload: le32(0)), // patched
            Entry(tag: 274, kind: .short, count: 1, payload: le16(1)),
            Entry(tag: 277, kind: .short, count: 1, payload: le16(samples)),
            Entry(tag: 278, kind: .long, count: 1, payload: le32(UInt32(height))),
            Entry(tag: 279, kind: .long, count: 1, payload: le32(UInt32(image.count))),
            Entry(tag: 284, kind: .short, count: 1, payload: le16(1)),
            Entry(tag: 305, kind: .ascii, count: UInt32(ascii("TruongRoom ADR102TiledExportTests 1").count),
                  payload: ascii("TruongRoom ADR102TiledExportTests 1")),
            Entry(tag: 34_665, kind: .long, count: 1, payload: le32(0)), // patched
            Entry(tag: 50_706, kind: .byte, count: 4, payload: [1, 4, 0, 0]),
            Entry(tag: 50_707, kind: .byte, count: 4, payload: [1, 1, 0, 0]),
            Entry(tag: 50_708, kind: .ascii, count: UInt32(ascii("TruongRoom ADR-102 Fixture").count), payload: ascii("TruongRoom ADR-102 Fixture")),
            Entry(tag: 50_713, kind: .short, count: 2, payload: le16(1) + le16(1)),
            cfa ? Entry(tag: 50_714, kind: .long, count: 1, payload: le32(0))
                : Entry(tag: 50_714, kind: .long, count: 3, payload: le32(0) + le32(0) + le32(0)),
            Entry(tag: 50_717, kind: .long, count: 1, payload: le32(65_535)),
            Entry(tag: 50_721, kind: .srational, count: 9, payload: xyzToSRGB.flatMap(srational)),
            Entry(tag: 50_728, kind: .rational, count: 3, payload: rational(1, 1) + rational(1, 1) + rational(1, 1)),
            Entry(tag: 50_778, kind: .short, count: 1, payload: le16(21)),
        ]
        if cfa {
            entries += [
                Entry(tag: 33_421, kind: .short, count: 2, payload: le16(2) + le16(2)),
                Entry(tag: 33_422, kind: .byte, count: 4, payload: [0, 1, 1, 2]),
                Entry(tag: 50_710, kind: .byte, count: 3, payload: [0, 1, 2]),
                Entry(tag: 50_711, kind: .short, count: 1, payload: le16(1)),
            ]
        }
        entries.sort { $0.tag < $1.tag }
        let exif: [Entry] = [
            Entry(tag: 33_434, kind: .rational, count: 1, payload: rational(1, 100)),
            Entry(tag: 33_437, kind: .rational, count: 1, payload: rational(4, 1)),
            Entry(tag: 34_855, kind: .short, count: 1, payload: le16(100)),
        ]
        // Layout: header, IFD0, IFD0's out-of-line values, the EXIF IFD and its values, then the strip.
        let ifdSize = 2 + entries.count * 12 + 4
        var extraOffset = 8 + ifdSize
        var extra: [UInt8] = []
        var offsets: [UInt16: Int] = [:]
        for entry in entries where entry.payload.count > 4 {
            if (extraOffset + extra.count) % 2 == 1 { extra.append(0) }
            offsets[entry.tag] = extraOffset + extra.count
            extra += entry.payload
        }
        if (extraOffset + extra.count) % 2 == 1 { extra.append(0) }
        let exifOffset = extraOffset + extra.count
        let exifSize = 2 + exif.count * 12 + 4
        var exifExtra: [UInt8] = []
        var exifOffsets: [UInt16: Int] = [:]
        for entry in exif where entry.payload.count > 4 {
            exifOffsets[entry.tag] = exifOffset + exifSize + exifExtra.count
            exifExtra += entry.payload
        }
        var stripOffset = exifOffset + exifSize + exifExtra.count
        if stripOffset % 2 == 1 { stripOffset += 1 }
        func record(_ entry: Entry, _ outOfLine: Int?) -> [UInt8] {
            var bytes = le16(entry.tag) + le16(entry.kind.rawValue) + le32(entry.count)
            if let outOfLine {
                bytes += le32(UInt32(outOfLine))
            } else {
                var payload = entry.payload
                if entry.tag == 273 { payload = le32(UInt32(stripOffset)) }
                if entry.tag == 34_665 { payload = le32(UInt32(exifOffset)) }
                bytes += payload + [UInt8](repeating: 0, count: 4 - payload.count)
            }
            return bytes
        }
        var file: [UInt8] = [0x49, 0x49] + le16(42) + le32(8)
        file += le16(UInt16(entries.count))
        for entry in entries { file += record(entry, offsets[entry.tag]) }
        file += le32(0)
        file += extra
        extraOffset = file.count
        precondition(file.count == exifOffset, "DNG layout")
        file += le16(UInt16(exif.count))
        for entry in exif { file += record(entry, exifOffsets[entry.tag]) }
        file += le32(0)
        file += exifExtra
        while file.count < stripOffset { file.append(0) }
        file += image
        return Data(file)
    }
}
