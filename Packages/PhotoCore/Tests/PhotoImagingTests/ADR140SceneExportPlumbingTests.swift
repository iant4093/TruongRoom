import CoreGraphics
import CoreImage
import Foundation
import Metal
import Testing
import PhotoContracts
@_spi(Testing) import PhotoDomain
@_spi(Testing) @testable import PhotoImaging

// ADR-140 packet P3b-2 (export-side render plumbing; plan TestWork/tone-slice-plan-2026-11-14/PLAN.md §5.2, §7.4, §8 A-H3).
// The export and refinement parts of the scene plumbing. They are kept beside ADR140ScenePlumbingTests.swift (P3b-1's
// compile and Develop parts) so the two packets never edit one file at once.
//
// Real-file tests use public corpus clones only (`--s03-corpus`; NOT RUN otherwise), never the user's photo folders.

/// Shared helpers of the P3b-2 tests.
enum ADR140Export {
    static let enabled = corpusFolder != nil && photoImagingMetallib != nil && photoImagingComputeMetallib != nil

    static func engine() throws -> DevelopRenderEngine {
        // ADR-091 item 5: not a memory test (a fixed footprint), so earlier suites' residue never refuses a decode.
        try DevelopRenderEngine(configuration: DevelopRenderEngine.Configuration(kernelLibraryURL: photoImagingMetallib),
                                digester: TestDigester(), diskCache: nil, footprint: ScriptedFootprint.small())
    }

    /// The public R7 file of the lab's hook grid (orientation 1).
    static func r7() throws -> URL {
        try #require(S04OrientationAndRealPhotoTests.corpusFiles(["r7"]).first { $0.lastPathComponent == "pb-canon_eos_r7_05.cr3" })
    }

    /// The user's real vignette setting (−9/42/70) and the plan's floor setting (−30/45/72), at version 2.
    static func version2(_ vignette: (Int, Int, Int) = (-30, 45, 72), exposure: Int = 30) throws -> DevelopValues {
        DevelopValues(exposure: .clamping(hundredths: exposure),
                      postCropVignette: try VignetteValues(amount: vignette.0, midpoint: vignette.1, roundness: 0, feather: vignette.2, version: 2))
    }

    struct Rendered {
        let bytes: [UInt8]
        let path: ExportRenderPath
        let sceneStage: String?
        let width: Int
        let height: Int
        let peakAboveStart: Int
        let seconds: Double
    }

    /// One export render (no encode), forced through `route` (nil: the planner); the item's peak footprint above its start
    /// is sampled every 20 ms (report-only, ADR-106).
    static func render(_ engine: DevelopRenderEngine, _ handle: RawSourceHandle, recipe: DevelopRecipe, bitDepth: Int, route: ExportPathOverride?,
                       output: ADR102TiledExportTests.OutputOptions = .init()) async throws -> Rendered {
        engine.exportPathOverride.withLock { $0 = route }
        defer { engine.exportPathOverride.withLock { $0 = nil } }
        let inspection = try await engine.inspectForExport(handle)
        let request = ExportRenderRequest(source: handle, inspection: inspection, recipe: recipe, bitDepth: bitDepth,
                                          colorEncoding: output.colorEncoding, resize: output.resize, sharpening: output.sharpening)
        let started = Date()
        return try await engine.withExportLease { lease -> Rendered in
            let observer = ExportPeakObserver()
            let outcome = try lease.render(request) { _ in }
            let peak = observer.stop()
            let source = outcome.raster.bytes
            let bytes = [UInt8](unsafeUninitializedCapacity: source.count) { buffer, count in
                if let base = source.baseAddress, source.count > 0 { memcpy(buffer.baseAddress!, base, source.count) }
                count = source.count
            }
            return Rendered(bytes: bytes, path: outcome.renderPath, sceneStage: outcome.sceneStage, width: outcome.raster.width,
                            height: outcome.raster.height, peakAboveStart: peak, seconds: Date().timeIntervalSince(started))
        }
    }

    static func compare(_ a: Rendered, _ b: Rendered, bitDepth: Int) -> (samples: Int, differing: Int, maxCodes: Int) {
        ADR102TiledExportTests.compare(
            ADR102TiledExportTests.Rendered(bytes: a.bytes, path: a.path, windows: 0, width: a.width, height: a.height),
            ADR102TiledExportTests.Rendered(bytes: b.bytes, path: b.path, windows: 0, width: b.width, height: b.height), bitDepth: bitDepth
        )
    }

    static func writeEvidence(_ name: String, _ object: Any) {
        guard let dir = ProcessInfo.processInfo.environment["TR_ADR140_P3B2_EVIDENCE"], !dir.isEmpty else { return }
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .prettyPrinted]) {
            try? data.write(to: URL(fileURLWithPath: dir).appending(path: name))
        }
    }

    /// A shared rgba32Float texture holding `rgba` (top-down rows).
    static func floatTexture(_ device: any MTLDevice, _ rgba: [Float], width: Int, height: Int) throws -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: width, height: height, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .shared
        let texture = try #require(device.makeTexture(descriptor: descriptor))
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: rgba, bytesPerRow: width * 16)
        return texture
    }

    /// The whole float32 texture's RGBA (shared storage only; private textures are blitted first).
    static func readFloat(_ texture: any MTLTexture, context: MetalRenderContext) throws -> [Float] {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: texture.width, height: texture.height, mipmapped: false)
        descriptor.storageMode = .shared
        let shared = try #require(context.device.makeTexture(descriptor: descriptor))
        let buffer = try #require(context.queue.makeCommandBuffer())
        let blit = try #require(buffer.makeBlitCommandEncoder())
        blit.copy(from: texture, to: shared)
        blit.endEncoding()
        buffer.commit()
        buffer.waitUntilCompleted()
        var out = [Float](repeating: 0, count: texture.width * texture.height * 4)
        out.withUnsafeMutableBytes {
            shared.getBytes($0.baseAddress!, bytesPerRow: texture.width * 16, from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
        }
        _ = shared.setPurgeableState(.empty)
        return out
    }
}

@Suite("ADR-140 P3b-2 export and refine: the scene tap in export, tiles, admission, provenance, refinement, previews", .serialized)
struct ADR140SceneExportPlumbingTests {
    typealias H = ADR140Export

    // MARK: Pure and synthetic

    @Test("hi/lo: in the export (RGBAf) context a float32 X₀ as hi with lo nil gives the stage output of the hi = half(v), lo = v − hi pair, bit for bit",
          .enabled(if: photoImagingMetallib != nil && photoImagingComputeMetallib != nil))
    func floatInputEqualsSplitPair() throws {
        let context = try MetalRenderContext(computeLibraryURL: photoImagingComputeMetallib)
        let kernels = try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib))
        try #require(kernels.sceneStage != nil)
        let width = 96, height = 64
        var state: UInt64 = 0x5452_3142
        func next() -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Float(state >> 40) / Float(1 << 24)
        }
        var rendered = [Float](), scene = [Float](), hi = [Float](), lo = [Float]()
        for _ in 0..<(width * height) {
            for _ in 0..<3 {
                rendered.append(-0.02 + 1.62 * next())
                let v = -0.01 + 3.51 * next()
                let h = Float(Float16(v))
                scene.append(v); hi.append(h); lo.append(v - h)
                #expect(h + (v - h) == v)
            }
            rendered.append(1); scene.append(1); hi.append(1); lo.append(0)
        }
        let input = context.topDownImage(try H.floatTexture(context.device, rendered, width: width, height: height))
        let single = SceneStageInput(hi: context.topDownImage(try H.floatTexture(context.device, scene, width: width, height: height)), lo: nil,
                                     identity: "test/sceneTap/1")
        let pair = SceneStageInput(hi: context.topDownImage(try H.floatTexture(context.device, hi, width: width, height: height)),
                                   lo: context.topDownImage(try H.floatTexture(context.device, lo, width: width, height: height)),
                                   identity: "test/sceneTap/1")
        for (amount, midpoint, feather) in [(-30, 45, 72), (-9, 42, 70), (40, 50, 30), (-100, 0, 0)] {
            let values = SceneStageValues(vignette: try VignetteValues(amount: amount, midpoint: midpoint, feather: feather), exposureHundredths: 120)
            let a = Pixels.renderFloat(try DevelopGraph.applySceneStage(values, to: input, scene: single, frame: nil, kernels: kernels),
                                       context: context.exportGraphContext, width: width, height: height, colorSpace: WorkingSpaces.linearRec2020)
            let b = Pixels.renderFloat(try DevelopGraph.applySceneStage(values, to: input, scene: pair, frame: nil, kernels: kernels),
                                       context: context.exportGraphContext, width: width, height: height, colorSpace: WorkingSpaces.linearRec2020)
            #expect(a == b, "\(amount)/\(midpoint)/\(feather): \(zip(a, b).filter { $0 != $1 }.count) values differ")
            let oracle = Pixels.renderFloat(try DevelopGraph.applySceneStage(values, to: input, scene: nil, frame: nil, kernels: kernels),
                                            context: context.exportGraphContext, width: width, height: height, colorSpace: WorkingSpaces.linearRec2020)
            #expect(oracle != a, "the scene tap is read (the oracle form differs)")
        }
    }

    @Test("Admission: a scene item adds 2.5 float surfaces to the whole-frame phases (R7: 1,291.8 MB; P5 covers P3b-2's measured +1,140 MiB), raises the tiled window and decode share, and is its own population")
    func admissionEstimate() throws {
        func item(_ width: Int, _ height: Int, format: ExportFormat, scene: Bool, rendered: Bool = false) -> ExportItemDescriptor {
            let settings = ExportSettings(format: format)
            return ExportItemDescriptor(jobID: JobID(), itemID: 1, attempt: 0, width: width, height: height, settings: settings,
                                        encoderIdentity: "test", encoderResidentBytes: 64 << 20, outputEstimateBytes: 32 << 20,
                                        cameraModel: "Canon EOS R7", renderedSource: rendered, sceneSurface: scene)
        }
        let plain = item(6960, 4640, format: .tiff, scene: false), scene = item(6960, 4640, format: .tiff, scene: true)
        let surface = ExportItemDescriptor.sceneSurfaceBytes(pixels: 6960 * 4640)
        #expect(surface == 6960 * 4640 * 16 * 5 / 2 && surface == 1_291_776_000, "P5: ExportItemDescriptor.sceneSurfaceFactor 2.5")
        #expect(scene.sceneSurface && !plain.sceneSurface)
        #expect(scene.wholeFrameEstimate.residentBytes == plain.wholeFrameEstimate.residentBytes + surface,
                "\(scene.wholeFrameEstimate.residentBytes) vs \(plain.wholeFrameEstimate.residentBytes)")
        #expect(scene.tiledEstimate.residentBytes > plain.tiledEstimate.residentBytes)
        let precision = scene.renderPrecision
        #expect(ExportItemDescriptor.wholeFrameNeed(scene.wholeFrameEstimate, model: "Canon EOS R7", precision: precision, pixels: 6960 * 4640,
                                                    sceneSurface: true)
            >= ExportItemDescriptor.wholeFrameNeed(plain.wholeFrameEstimate, model: "Canon EOS R7", precision: precision, pixels: 6960 * 4640) + surface)
        #expect(scene.renderPath == .wholeFrame, "an R7 scene item still fits the whole-frame path (ADR-106: 12 GiB)")
        // A rendered file has no scene data: never a scene surface.
        #expect(!item(4000, 3000, format: .jpeg, scene: true, rendered: true).sceneSurface)
        // The coordinator's predicate is the graph's compile rule.
        try ToneProcessV3.$testOverride.withValue(true) {
            for values in [DevelopValues(), try H.version2(), try H.version2((0, 50, 50)),
                           DevelopValues(postCropVignette: try VignetteValues(amount: -30, midpoint: 45, feather: 72, version: 1))] {
                #expect(ExportItemDescriptor.needsSceneSurface(values) == DevelopRenderEngine.needsSceneTap(values))
            }
        }
        // The engine's need book keeps scene items apart: an observation of a plain item never lowers a scene item's need.
        let engine = try H.engine()
        defer { engine.shutdown() }
        let pixels = 6960 * 4640
        engine.exportNeedBook.record(peakAboveStart: 1 << 30, item: ExportNeedBook.Item(model: "Canon EOS R7", precision: precision, pixels: pixels))
        #expect(engine.exportNeedBook.observedBytesPerPixel(model: "Canon EOS R7", precision: precision, scene: true) == nil)
        #expect(engine.exportPlan(scene).need >= engine.exportPlan(plain).need)
        #expect(engine.exportLaneDescriptor(for: scene).estimateVariant != engine.exportLaneDescriptor(for: plain).estimateVariant)
        #expect(engine.exportLaneDescriptor(for: scene).estimateVariant?.hasSuffix(ExportNeedBook.sceneSuffix) == true)
    }

    @Test("Provenance: sceneTap/1 or sceneStage/oracle is recorded; without a scene-stage node the key is absent (version-1 bytes unchanged)")
    func provenanceKey() throws {
        func json(_ scene: String?) throws -> [String: Any] {
            let provenance = ExportProvenance(providerID: "apple.cirawfilter", decoderVersion: "8", decoderSelection: "providerDefault", osBuild: "x",
                                              graphVersion: 3, encoder: "e", iccSHA256: nil, chromaSubsampling: nil, renderPath: "wholeFrame",
                                              stageMilliseconds: [:], sceneStage: scene)
            return try #require(try JSONSerialization.jsonObject(with: try CanonicalJSON.encode(provenance)) as? [String: Any])
        }
        #expect(try json(nil)["sceneStage"] == nil)
        #expect(try json(SceneTap.provenanceSceneTap)["sceneStage"] as? String == "sceneTap/1")
        #expect(try json(SceneTap.provenanceOracle)["sceneStage"] as? String == "sceneStage/oracle")
    }

    @Test("Sharpen statistic key: version 1 ignores the vignette (after sharpening); version 2 keeps vignette, crop and perspective and the scene tap's identity")
    func sharpenAnalysisKey() throws {
        try ToneProcessV3.$testOverride.withValue(true) {
            let hash = TestDigester().sha256(of: Data("k".utf8))
            func key(_ values: DevelopValues, scene: String? = nil) -> SharpenAnalysisKey {
                let input = scene.map { SceneStageInput(hi: CIImage.empty(), lo: nil, identity: $0) }
                return SharpenAnalysisKey(configHash: hash, frameWidth: 100, frameHeight: 80, values: values, scene: input)
            }
            let v1a = DevelopValues(postCropVignette: try VignetteValues(amount: -30, midpoint: 45, feather: 72, version: 1))
            let v1b = DevelopValues(postCropVignette: try VignetteValues(amount: -9, midpoint: 42, feather: 70, version: 1))
            #expect(key(v1a) == key(v1b) && key(v1a) == key(DevelopValues()))
            #expect(key(v1a, scene: "x") == key(v1a), "no scene-stage node: the scene identity is not part of the key")
            let v2a = try H.version2((-30, 45, 72)), v2b = try H.version2((-9, 42, 70))
            #expect(key(v2a) != key(v2b))
            #expect(key(v2a, scene: "s/sceneTap/1") != key(v2a), "a statistic of the oracle form is never reused with the scene tap")
            var cropped = v2a
            cropped.crop = try CropValues(left: 100_000, top: 50_000, right: 800_000, bottom: 950_000, angleHundredths: 150)
            #expect(key(cropped) != key(v2a))
        }
    }

    @Test("A rendered file has no scene data: export renders the oracle form, labelled sceneStage/oracle; tiled from the surface equals whole-frame",
          .enabled(if: photoImagingMetallib != nil && photoImagingComputeMetallib != nil))
    func renderedOracleExport() async throws {
        try await ToneProcessV3.$testOverride.withValue(true) {
            let engine = try H.engine()
            defer { engine.shutdown() }
            let handle = try S04OrientationAndRealPhotoTests.handle(RenderedFixtures.url("rgb8-exif-srgb.jpg"))
            let values = try H.version2()
            let recipe = DevelopRecipe(sourceAssetID: AssetID(), providerConfig: .rendered(),
                                       exposure: values.exposure, postCropVignette: values.postCropVignette)
            let before = DevelopRenderEngine.exportSceneTapDecodes.withLock { $0 }
            for bits in [8, 16] {
                let whole = try await H.render(engine, handle, recipe: recipe, bitDepth: bits, route: .wholeFrame)
                #expect(whole.sceneStage == SceneTap.provenanceOracle)
                let tiled = try await H.render(engine, handle, recipe: recipe, bitDepth: bits, route: .tiledFromSurface(bandRows: 64, maximumColumns: 96))
                #expect(tiled.sceneStage == SceneTap.provenanceOracle && H.compare(whole, tiled, bitDepth: bits).differing == 0)
            }
            #expect(DevelopRenderEngine.exportSceneTapDecodes.withLock { $0 } == before, "no scene decode without scene data")
        }
    }

    // MARK: Real public R7 file (`--s03-corpus`)

    @Test("Whole-frame pair: y₀ and X₀ from one configured filter equal separate decodes bit for bit (half and float provider precision)",
          .enabled(if: H.enabled), .timeLimit(.minutes(10)))
    func wholeFramePairIdentity() throws {
        let url = try H.r7()
        let p = try #require(try ADR140SceneTapReal.prepare(url))
        let provider = ADR140SceneTapReal.provider
        let context = ADR140SceneTapReal.renderContext
        var rows: [[String: Any]] = []
        for precision in [ExportRenderPrecision.halfFloat, .fullFloat] {
            let full = try provider.fullResolutionImage(p.handle, config: p.config)
            let width = Int(full.extent.width), height = Int(full.extent.height)
            let y0 = try context.makeFloatTexture(width: width, height: height), x0 = try context.makeFloatTexture(width: width, height: height)
            defer { _ = y0.setPurgeableState(.empty); _ = x0.setPurgeableState(.empty) }
            try autoreleasepool {
                let shared = context.makeEphemeralProviderContext(precision: precision)
                try provider.renderWholeFrameWithSceneTap(
                    p.handle, config: p.config, configHash: p.hash, scene: p.scene,
                    render: { try context.renderProviderFloat($0, into: y0, context: shared) },
                    renderScene: { try context.renderProviderFloat($0, into: x0, context: shared) }
                )
            }
            let pairRender = try H.readFloat(y0, context: context), pairScene = try H.readFloat(x0, context: context)
            // Separate decodes, each through its own short-lived context (the export's v1 route and P3a's scene image).
            try autoreleasepool {
                try context.renderProviderFloat(full, into: y0, context: context.makeEphemeralProviderContext(precision: precision))
            }
            try autoreleasepool {
                let scene = try #require(try provider.sceneTapFullResolutionImage(p.handle, scene: p.scene))
                try context.renderProviderFloat(scene, into: x0, context: context.makeEphemeralProviderContext(precision: precision))
            }
            let renderEqual = pairRender == (try H.readFloat(y0, context: context))
            let sceneEqual = pairScene == (try H.readFloat(x0, context: context))
            #expect(renderEqual && sceneEqual, "\(precision): render \(renderEqual) scene \(sceneEqual)")
            #expect(pairRender != pairScene, "X₀ is not y₀")
            rows.append(["precision": "\(precision)", "renderBitIdentical": renderEqual, "sceneBitIdentical": sceneEqual, "size": [width, height]])
        }
        H.writeEvidence("whole-frame-pair-identity.json", ["file": url.lastPathComponent, "rows": rows])
    }

    @Test("A-H3 export: version-2 tiled (windows of the whole-frame y₀/X₀ surfaces) equals whole-frame bit for bit; provenance sceneTap/1; version 1 decodes no scene",
          .enabled(if: H.enabled), .timeLimit(.minutes(40)))
    func exportTiledEqualsWhole() async throws {
        try await ToneProcessV3.$testOverride.withValue(true) {
            let engine = try H.engine()
            defer { engine.shutdown() }
            let url = try H.r7()
            let handle = try S04OrientationAndRealPhotoTests.handle(url)
            var rows: [[String: Any]] = []
            let base = try H.version2((-30, 45, 72))
            var masked = base
            masked.sharpen = try SharpenValues(amount: 90, radiusTenths: 15, detail: 40, masking: 25)
            masked.basicTone = try BasicToneValues(contrast: 12, highlights: -40, shadows: 30, whites: 9, blacks: -5)
            var cropped = try H.version2((-9, 42, 70))
            cropped.crop = try CropValues(left: 60_000, top: 40_000, right: 930_000, bottom: 970_000, angleHundredths: 735,
                                          aspect: .original, dihedral: .turns(1, flipH: false), constrain: false)
            var cases: [(String, DevelopValues, ADR102TiledExportTests.OutputOptions)] = [
                ("v2 -30/45/72", base, .init()),
                ("v2 +sharpen masking 25 +tone", masked, .init()),
                ("v2 -9/42/70 crop+angle", cropped, .init()),
            ]
            cases.append(("v2 masked + resize55+sharpen", masked,
                          .init(resize: ExportResizeSettings(mode: .percent, a: Decimal(55), b: nil, unit: .px, dontEnlarge: true, ppi: 240),
                                sharpening: ExportSharpeningSettings(medium: .screen, amount: .high), label: "resize55+sharpen")))
            for (name, values, output) in cases {
                let recipe = ADR102TiledExportTests.recipe(values)
                for bits in name.hasPrefix("v2 -30") ? [8, 16] : [16] {
                    let whole = try await H.render(engine, handle, recipe: recipe, bitDepth: bits, route: .wholeFrame, output: output)
                    #expect(whole.sceneStage == SceneTap.provenanceSceneTap && whole.path == .wholeFrame)
                    var row: [String: Any] = ["recipe": name, "bits": bits, "wholePeakAboveStartMiB": whole.peakAboveStart >> 20,
                                              "wholeSeconds": whole.seconds]
                    for (label, route) in [("bands512", ExportPathOverride.tiledFromSurface(bandRows: 512, maximumColumns: nil)),
                                           ("tiles384x1500", .tiledFromSurface(bandRows: 384, maximumColumns: 1500))] {
                        let tiled = try await H.render(engine, handle, recipe: recipe, bitDepth: bits, route: route, output: output)
                        let result = H.compare(whole, tiled, bitDepth: bits)
                        #expect(tiled.sceneStage == SceneTap.provenanceSceneTap && tiled.path == .tiled)
                        #expect(result.differing == 0, "\(name) \(bits)-bit \(label): \(result.differing) of \(result.samples) differ (max \(result.maxCodes))")
                        row[label] = ["differing": result.differing, "samples": result.samples]
                    }
                    if name.hasPrefix("v2 -30") {
                        // Production tiled windows (the provider renders each window; C6-3: measured, not required to be identical).
                        let provider = try await H.render(engine, handle, recipe: recipe, bitDepth: bits,
                                                          route: .tiledFromProvider(bandRows: 512, maximumColumns: nil))
                        let result = H.compare(whole, provider, bitDepth: bits)
                        #expect(provider.sceneStage == SceneTap.provenanceSceneTap)
                        row["providerTiled"] = ["differing": result.differing, "samples": result.samples, "maxCodes": result.maxCodes,
                                                "peakAboveStartMiB": provider.peakAboveStart >> 20]
                    }
                    rows.append(row)
                }
            }
            // Version 1 (the same vignette numbers at version 1): no scene stage, no scene decode, no provenance key.
            let before = DevelopRenderEngine.exportSceneTapDecodes.withLock { $0 }
            let v1 = DevelopValues(exposure: .clamping(hundredths: 30), postCropVignette: try VignetteValues(amount: -30, midpoint: 45, feather: 72, version: 1))
            let plain = try await H.render(engine, handle, recipe: ADR102TiledExportTests.recipe(v1), bitDepth: 16, route: .wholeFrame)
            #expect(plain.sceneStage == nil)
            #expect(DevelopRenderEngine.exportSceneTapDecodes.withLock { $0 } == before, "version 1 decodes no scene")
            rows.append(["recipe": "v1 -30/45/72", "bits": 16, "wholePeakAboveStartMiB": plain.peakAboveStart >> 20, "wholeSeconds": plain.seconds])
            H.writeEvidence("a-h3-export-tiled-vs-whole.json", [
                "file": url.lastPathComponent, "rows": rows,
                "note": "peaks are report-only (ADR-106), sampled every 20 ms in a test process that holds other suites' residue",
            ])
        }
    }

    @Test("A-H3 refine: the settled fit frame of a version-2 recipe matches the export path at that size as closely as version 1 does (relative line 0.002 EV p99)",
          .enabled(if: H.enabled), .timeLimit(.minutes(20)))
    func refineMatchesExport() async throws {
        try await ToneProcessV3.$testOverride.withValue(true) {
            let engine = try H.engine()
            defer { engine.shutdown() }
            let url = try H.r7()
            let handle = try S04OrientationAndRealPhotoTests.handle(url)
            let base = try await engine.inspect(handle, decoderSelection: RecipeProviderConfig.providerDefault, priority: .activeFit)
            _ = try await engine.materializeFit(handle, inspection: base, priority: .activeFit)
            let config = try #require(base.config), hash = try #require(base.configHash)
            let scene = try #require(engine.sceneTapConfiguration(base))
            // The export path's float reference: the whole-frame y₀/X₀ pair, the graph through the export graph context.
            let raw = ADR140SceneTapReal.provider, context = engine.context
            let full = try raw.fullResolutionImage(handle, config: config)
            let width = Int(full.extent.width), height = Int(full.extent.height)
            let y0 = try context.makeFloatTexture(width: width, height: height), x0 = try context.makeFloatTexture(width: width, height: height)
            defer { _ = y0.setPurgeableState(.empty); _ = x0.setPurgeableState(.empty) }
            try autoreleasepool {
                let shared = context.makeEphemeralProviderContext(precision: .fullFloat)
                try raw.renderWholeFrameWithSceneTap(handle, config: config, configHash: hash, scene: scene,
                                                     render: { try context.renderProviderFloat($0, into: y0, context: shared) },
                                                     renderScene: { try context.renderProviderFloat($0, into: x0, context: shared) })
            }
            var rows: [[String: Any]] = []
            var p99: [String: Double] = [:]
            for (name, values) in [("v1 identity vignette", DevelopValues(exposure: .clamping(hundredths: 30))),
                                   ("v2 -30/45/72", try H.version2((-30, 45, 72))), ("v2 -9/42/70", try H.version2((-9, 42, 70)))] {
                let request = S09bFitRefinementTests.request(handle, recipe: "adr140-p3b2-\(name)", values: values, canvas: (1600, 1200))
                _ = try await engine.render(request)
                let outcome = try await engine.refineFit(request, policy: .seed)
                let refined = try #require(engine.refinedFramePixels(for: request), "\(name): \(outcome.report.attempts)")
                let reference = try engine.graphAndResampleForTesting(values, y0: y0, scene: DevelopRenderEngine.needsSceneTap(values)
                    ? SceneTap.floatInput(context.topDownImage(x0), scene: scene) : nil, width: refined.width, height: refined.height)
                var errors: [Double] = []
                for pixel in 0..<(refined.width * refined.height) {
                    let ours = BasicToneCurve.luminance(Double(refined.pixels[pixel * 4]), Double(refined.pixels[pixel * 4 + 1]), Double(refined.pixels[pixel * 4 + 2]))
                    let theirs = BasicToneCurve.luminance(Double(reference[pixel * 4]), Double(reference[pixel * 4 + 1]), Double(reference[pixel * 4 + 2]))
                    if ours > 1e-3, theirs > 1e-3 { errors.append(abs(log2(ours / theirs))) }
                }
                errors.sort()
                func percentile(_ q: Double) -> Double { errors.isEmpty ? .nan : errors[min(errors.count - 1, Int(q * Double(errors.count)))] }
                p99[name] = percentile(0.99)
                rows.append(["recipe": name, "tier": refined.tier.rawValue, "frame": "\(refined.width)x\(refined.height)",
                             "attempts": outcome.report.attempts.map { "\($0.tier.rawValue):\($0.outcome)" },
                             "errorEV": ["p50": percentile(0.5), "p99": percentile(0.99), "max": errors.last ?? .nan]])
                #expect(outcome.frame?.identity.approximation != .sceneStageFallback, "\(name): a decoder-8 R7 refines with the scene tap")
            }
            let line = try #require(p99["v1 identity vignette"]) + 0.002
            for name in ["v2 -30/45/72", "v2 -9/42/70"] {
                #expect(try #require(p99[name]) <= line, "\(name): p99 \(p99[name] ?? .nan) EV against the version-1 line \(line)")
            }
            H.writeEvidence("a-h3-refine-vs-export.json", ["file": url.lastPathComponent, "rows": rows, "lineEV": line])
            engine.releaseFullResolution()
        }
    }

    @Test("Previews: a version-2 head is built with the real X₀ (decoded at build time, registered with the surface); version 1 and rendered files decode none",
          .enabled(if: H.enabled), .timeLimit(.minutes(10)))
    func previewBuildSceneTap() async throws {
        try await ToneProcessV3.$testOverride.withValue(true) {
            let engine = try H.engine()
            defer { engine.shutdown() }
            let handle = try S04OrientationAndRealPhotoTests.handle(try H.r7())
            let inspection = try await engine.inspectForPreview(handle, requestKey: "p3b2")
            let surface = try #require(try await engine.decodeForPreview(handle, inspection: inspection, longEdge: 1024, requestKey: "p3b2")
                as? PreviewSurfaceLease)
            let values = try H.version2()
            let scene = try #require(try await engine.previewSceneTap(surface, values: values, requestKey: "p3b2"))
            #expect(scene.lease.descriptor.width == surface.lease.descriptor.width && scene.lease.descriptor.height == surface.lease.descriptor.height
                && scene.lease.descriptor.domain == .providerSceneLinear)
            #expect(scene.input.identity == engine.sceneTapConfiguration(inspection)?.identity)
            // The preview's graph reads it: with X₀ the image differs from the oracle form.
            let withTap = ADR140SceneDevelopLifecycleTests.readback(try engine.composedGraph(values, lease: surface.lease, scene: scene.input), engine: engine)
            let oracle = ADR140SceneDevelopLifecycleTests.readback(try engine.composedGraph(values, lease: surface.lease), engine: engine)
            #expect(zip(withTap, oracle).contains { abs($0 - $1) > 1e-4 })
            let v1 = DevelopValues(postCropVignette: try VignetteValues(amount: -30, midpoint: 45, feather: 72, version: 1))
            #expect(try await engine.previewSceneTap(surface, values: v1, requestKey: "p3b2") == nil)
            let rendered = try S04OrientationAndRealPhotoTests.handle(RenderedFixtures.url("rgb8-exif-srgb.jpg"))
            let renderedInspection = try await engine.inspectForPreview(rendered, requestKey: "p3b2r")
            let renderedSurface = try #require(try await engine.decodeForPreview(rendered, inspection: renderedInspection, longEdge: 512,
                                                                                 requestKey: "p3b2r") as? PreviewSurfaceLease)
            #expect(try await engine.previewSceneTap(renderedSurface, values: values, requestKey: "p3b2r") == nil)
        }
    }
}

extension DevelopRenderEngine {
    /// Tests (P3b-2): the export path's graph on a whole-frame float y₀ (and X₀), read through the export graph context in
    /// 512-row bands and resampled to `width × height` with OP-RESIZE-1, as the refined frame is (no geometry node).
    func graphAndResampleForTesting(_ values: DevelopValues, y0: any MTLTexture, scene: SceneStageInput?, width: Int, height: Int) throws -> [Float] {
        let image = context.topDownImage(y0)
        let local = try exportLocalContext(values: values, image: image, scene: scene, isCancelled: { false })
        let working = try DevelopGraph.apply(values, to: image, execution: configuration.exposureExecution, kernels: kernels, local: local,
                                             frame: EffectsFrame.whole(imageWidth: y0.width, imageHeight: y0.height), looks: cameraLooks, scene: scene)
        var stream = ViewResampleStream(sourceWidth: y0.width, sourceHeight: y0.height, width: width, height: height)
        let rows = 512
        var scratch = [Float](repeating: 0, count: y0.width * rows * 4)
        var row = 0
        while row < y0.height {
            let count = min(rows, y0.height - row)
            scratch.withUnsafeMutableBytes { raw in
                context.exportGraphContext.render(working, toBitmap: raw.baseAddress!, rowBytes: y0.width * 16,
                                                  bounds: CGRect(x: 0, y: y0.height - row - count, width: y0.width, height: count), format: .RGBAf,
                                                  colorSpace: WorkingSpaces.linearRec2020)
            }
            scratch.withUnsafeBufferPointer { stream.append(rows: UnsafeBufferPointer(rebasing: $0[0..<(count * y0.width * 4)]), count: count) }
            row += count
        }
        return stream.output
    }
}
