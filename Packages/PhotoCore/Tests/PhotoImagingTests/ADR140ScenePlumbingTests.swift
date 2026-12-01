import CoreImage
import Foundation
import PhotoContracts
@_spi(Testing) import PhotoDomain
import Testing
@_spi(Testing) @testable import PhotoImaging

/// ADR-140 packet P3b, A-U5's compile lines: a version-2 post-crop vignette compiles to a `.sceneStage` node (with the
/// exposure and the crop, perspective and lens values of its output frame) and to no `.postCropVignette` node; a version-1
/// vignette compiles exactly as before, with the switch off and on. Plan: TestWork/tone-slice-plan-2026-11-14/PLAN.md §2.1.
@Suite("ADR-140 P3b compile: version-2 vignette → sceneStage node; version 1 unchanged")
struct ADR140SceneCompileTests {
    static func recipes(version: Int) throws -> [DevelopValues] {
        let user = try VignetteValues(amount: -9, midpoint: 42, roundness: 0, feather: 70, version: version)
        let strong = try VignetteValues(amount: -30, midpoint: 45, roundness: 30, feather: 72, highlights: 20, version: version)
        let crop = try CropValues(left: 100_000, top: 50_000, right: 800_000, bottom: 950_000, angleHundredths: 150)
        return try [user, strong].flatMap { vignette in
            try [ExposureValue.zero, .clamping(hundredths: 120)].flatMap { exposure in
                [
                    DevelopValues(exposure: exposure, basicTone: try BasicToneValues(contrast: 12, whites: 9), postCropVignette: vignette),
                    DevelopValues(exposure: exposure, postCropVignette: vignette, crop: crop),
                ]
            }
        }
    }

    /// The node list of `values` as the slot table defined it before P3b: the version-1 vignette in the postCropVignette
    /// slot and nothing in the sceneStage slot; every other slot as compiled.
    static func expectedVersion1(_ values: DevelopValues) -> [DevelopGraph.Node?] {
        DevelopGraph.compile(values).map { slot in
            switch slot.slot {
            case .sceneStage: nil
            case .postCropVignette: values.postCropVignette.isRenderIdentity ? nil : .postCropVignette(values.postCropVignette)
            default: slot.node
            }
        }
    }

    @Test("Version 1 compiles unchanged, with ToneProcessV3 off and on")
    func version1Unchanged() throws {
        for enabled in [false, true] {
            try ToneProcessV3.$testOverride.withValue(enabled) {
                for values in try Self.recipes(version: 1) {
                    let compiled = DevelopGraph.compile(values)
                    #expect(compiled.map(\.slot) == GraphSlot.allCases)
                    #expect(compiled.map(\.node) == Self.expectedVersion1(values))
                    #expect(compiled[GraphSlot.sceneStage.rawValue].node == nil)
                    #expect(compiled[GraphSlot.postCropVignette.rawValue].node == .postCropVignette(values.postCropVignette))
                    #expect(!DevelopGraph.nodes(values).contains { if case .sceneStage = $0 { true } else { false } })
                }
            }
        }
    }

    @Test("Version 2 compiles to a sceneStage node with exposure, crop, perspective and lens, and no postCropVignette node")
    func version2SceneStage() throws {
        try ToneProcessV3.$testOverride.withValue(true) {
            for values in try Self.recipes(version: 2) {
                let compiled = DevelopGraph.compile(values)
                let expected = SceneStageValues(vignette: values.postCropVignette, exposureHundredths: values.exposure.hundredths,
                                                crop: values.crop, perspective: values.perspective, lens: values.lens)
                #expect(compiled[GraphSlot.sceneStage.rawValue].node == .sceneStage(expected))
                #expect(compiled[GraphSlot.postCropVignette.rawValue].node == nil)
                // Every other slot is what the same recipe compiles to with the vignette removed.
                var without = values
                without.postCropVignette = .identity
                let others = DevelopGraph.compile(without)
                for (a, b) in zip(compiled, others) where a.slot != .sceneStage && a.slot != .postCropVignette {
                    #expect(a.node == b.node, "\(a.slot)")
                }
                // The scene stage runs right after the exposure (and before every rendered-value control).
                let nodes = DevelopGraph.nodes(values)
                let stageIndex = try #require(nodes.firstIndex { if case .sceneStage = $0 { true } else { false } })
                if !values.exposure.isIdentity { #expect(stageIndex == 1 && nodes[0] == .exposure(hundredths: values.exposure.hundredths)) }
                else { #expect(stageIndex == 0) }
            }
            // Amount 0 at version 2: no node in either slot (exact bypass, A-U7).
            let zero = try VignetteValues(amount: 0, midpoint: 42, roundness: 0, feather: 70, version: 2)
            let compiled = DevelopGraph.compile(DevelopValues(exposure: .clamping(hundredths: 50), postCropVignette: zero))
            #expect(compiled[GraphSlot.sceneStage.rawValue].node == nil && compiled[GraphSlot.postCropVignette.rawValue].node == nil)
        }
    }
}

/// ADR-140 packet P3b-1, A-H4's Develop part on a real public R7 file (`--s03-corpus`; NOT RUN otherwise) and a rendered
/// fixture: X₀ is decoded only for a recipe with a scene-stage node, from the same decode configuration as y₀ and paired with
/// it in the fit LRU (evicted with it), the y₀/X₀ pair comes from one filter once the source wants X₀, the 100 % surface
/// gets X₀ in its own bands, and a source without scene data renders the labelled oracle form with no decode.
@Suite("ADR-140 P3b-1 Develop: scene-tap lifecycle in the render engine", .serialized)
struct ADR140SceneDevelopLifecycleTests {
    typealias S08 = S08WhiteBalanceTests
    static let enabled = corpusFolder != nil && photoImagingMetallib != nil

    static func r7() throws -> RawSourceHandle {
        let url = try #require(S04OrientationAndRealPhotoTests.corpusFiles(["r7"]).first { $0.lastPathComponent == "pb-canon_eos_r7_05.cr3" })
        return try S04OrientationAndRealPhotoTests.handle(url)
    }

    static func version2() throws -> DevelopValues {
        DevelopValues(exposure: .clamping(hundredths: 30), postCropVignette: try VignetteValues(amount: -30, midpoint: 45, roundness: 0, feather: 72, version: 2))
    }

    static func sceneEntries(_ engine: DevelopRenderEngine) -> Int { engine.fitCache.sceneTapStatistics.entries }

    @Test("Version 1: no scene decode, no scene surface, no scene label", .enabled(if: enabled))
    func version1NoSceneDecode() async throws {
        let engine = try S08.engine()
        defer { engine.shutdown() }
        let handle = try Self.r7()
        let base = try await engine.inspect(handle, decoderSelection: RecipeProviderConfig.providerDefault, priority: .activeFit)
        _ = try await engine.materializeFit(handle, inspection: base, priority: .activeFit)
        let v1 = DevelopValues(exposure: .clamping(hundredths: 30), postCropVignette: try VignetteValues(amount: -9, midpoint: 42, roundness: 0, feather: 70, version: 1))
        let frame = try await engine.render(S08.request(handle, values: v1))
        #expect(frame.identity.approximation == .none)
        #expect(engine.sceneTapStatistics == DevelopRenderEngine.SceneTapStatistics(), "the ledger counter of scene decodes is 0")
        #expect(Self.sceneEntries(engine) == 0)
    }

    @Test("Version 2: X₀ decoded once, paired and evicted with y₀; the next decode of y₀ brings X₀ from one filter", .enabled(if: enabled))
    func version2Lifecycle() async throws {
        try await ToneProcessV3.$testOverride.withValue(true) {
            let engine = try S08.engine()
            defer { engine.shutdown() }
            let handle = try Self.r7()
            let base = try await engine.inspect(handle, decoderSelection: RecipeProviderConfig.providerDefault, priority: .activeFit)
            _ = try await engine.materializeFit(handle, inspection: base, priority: .activeFit)
            let values = try Self.version2()
            let first = try await engine.render(S08.request(handle, values: values))
            #expect(first.identity.approximation == .none && first.approximation?.contains(DevelopRenderEngine.sceneFallbackLabel) != true)
            var stats = engine.sceneTapStatistics
            #expect(stats.sceneFitDecodes == 1 && stats.pairFitDecodes == 0 && stats.framesWithSceneTap == 1 && stats.fallbackFrames == 0)
            #expect(Self.sceneEntries(engine) == 1)
            // The scene surface: the scene-tap configuration of y₀'s own configuration, y₀'s size, its own domain and owner.
            let scene = try #require(engine.sceneTapConfiguration(base))
            let lease = try #require(engine.fitCache.lookup(SceneTap.cacheKey(handle, scene: scene))?.lease)
            let fit = try #require(engine.fitCache.lookup(DevelopRenderEngine.fitKey(handle, configHash: base.configHash))?.lease)
            #expect(lease.descriptor.width == fit.descriptor.width && lease.descriptor.height == fit.descriptor.height
                && lease.descriptor.domain == .providerSceneLinear && lease.descriptor.sourceConfigHash == scene.hash
                && scene.renderConfigHash == base.configHash)
            // A second frame, the histogram and samples reuse it: no new decode.
            _ = try await engine.render(S08.request(handle, values: values))
            _ = await engine.histogram(S08.request(handle, values: values))
            stats = engine.sceneTapStatistics
            #expect(stats.sceneFitDecodes == 1 && stats.framesWithSceneTap == 2)
            // The scene stage changes the frame: the same recipe without its scene tap (the oracle form) renders differently.
            let withTap = try engine.composedGraph(values, lease: fit, scene: SceneStageInput(hi: engine.context.topDownImage(lease.texture), lo: nil, identity: scene.identity))
            let oracle = try engine.composedGraph(values, lease: fit)
            let a = ADR140SceneDevelopLifecycleTests.readback(withTap, engine: engine), b = ADR140SceneDevelopLifecycleTests.readback(oracle, engine: engine)
            #expect(a.count == b.count && zip(a, b).contains { abs($0 - $1) > 1e-4 })
            // Memory pressure: unleased entries go, the pair together.
            engine.fitCache.evictUnleased()
            #expect(Self.sceneEntries(engine) == 0 && !engine.fitCache.contains(DevelopRenderEngine.fitKey(handle, configHash: base.configHash)))
            // The source wants X₀ now: its next fit decode is the one-filter pair.
            _ = try await engine.materializeFit(handle, inspection: base, priority: .activeFit)
            stats = engine.sceneTapStatistics
            #expect(stats.pairFitDecodes == 1 && stats.sceneFitDecodes == 1 && Self.sceneEntries(engine) == 1)
            _ = try await engine.render(S08.request(handle, values: values))
            #expect(engine.sceneTapStatistics.sceneFitDecodes == 1, "the pair's X₀ is used")
        }
    }

    @Test("100 %: the full surface of a source that wants X₀ carries X₀ in its own bands; 100 % frames use it", .enabled(if: enabled))
    func fullResolution() async throws {
        try await ToneProcessV3.$testOverride.withValue(true) {
            let engine = try S08.engine()
            defer { engine.shutdown() }
            let handle = try Self.r7()
            let base = try await engine.inspect(handle, decoderSelection: RecipeProviderConfig.providerDefault, priority: .activeFit)
            _ = try await engine.materializeFit(handle, inspection: base, priority: .activeFit)
            let values = try Self.version2()
            _ = try await engine.render(S08.request(handle, values: values))
            let region = PixelRect(x: 3000, y: 2000, width: 600, height: 400)
            _ = try await engine.materializeFull(handle, inspection: base, visible: region)
            #expect(engine.sceneTapStatistics.sceneFullBands > 0)
            var request = S08.request(handle, values: values)
            request = RenderRequest(
                variantID: request.variantID, generation: 2, source: handle, values: values, recipeHash: request.recipeHash, quality: .full,
                view: ViewTransform(zoom: .actualPixels, center: NormalizedPoint(x: 0.474, y: 0.474), canvasPixelWidth: 600, canvasPixelHeight: 400),
                region: region, diagnostic: .none, display: .sRGBFallback, inputTimestamp: nil
            )
            let frame = try await engine.render(request)
            #expect(frame.identity.quality == .full && frame.identity.approximation == .none)
            engine.releaseFullResolution()
        }
    }

    @Test("A rendered file has no scene data: the oracle form, labelled, and no decode", .enabled(if: photoImagingMetallib != nil))
    func renderedFallback() async throws {
        try await ToneProcessV3.$testOverride.withValue(true) {
            let engine = try S08.engine()
            defer { engine.shutdown() }
            let handle = try S04OrientationAndRealPhotoTests.handle(RenderedFixtures.url("rgb8-exif-srgb.jpg"))
            let base = try await engine.inspect(handle, decoderSelection: RecipeProviderConfig.providerDefault, priority: .activeFit)
            #expect(engine.sceneTapConfiguration(base) == nil)
            _ = try await engine.materializeFit(handle, inspection: base, priority: .activeFit)
            let frame = try await engine.render(S08.request(handle, values: try Self.version2(), canvas: (256, 256)))
            #expect(frame.identity.approximation == .sceneStageFallback && !frame.identity.isExact)
            #expect(frame.approximation?.contains(DevelopRenderEngine.sceneFallbackLabel) == true)
            let stats = engine.sceneTapStatistics
            #expect(stats.fallbackFrames == 1 && stats.sceneFitDecodes == 0 && stats.pairFitDecodes == 0 && Self.sceneEntries(engine) == 0)
        }
    }

    static func readback(_ image: CIImage, engine: DevelopRenderEngine) -> [Float] {
        let extent = image.extent.intersection(CGRect(x: 0, y: 0, width: 256, height: 256))
        var out = [Float](repeating: 0, count: Int(extent.width * extent.height) * 4)
        out.withUnsafeMutableBytes {
            engine.context.graphContext.render(image, toBitmap: $0.baseAddress!, rowBytes: Int(extent.width) * 16, bounds: extent, format: .RGBAf,
                                               colorSpace: WorkingSpaces.linearRec2020)
        }
        return out
    }
}
