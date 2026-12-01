import CoreGraphics
import CoreImage
import Foundation
import Metal
import Testing
import PhotoContracts
import PhotoDomain
@_spi(Testing) @testable import PhotoImaging

/// S09b (ADR-063 item 1): refine on settle in the engine. The refined frame is the graph output
/// of a finer source resampled to the view with the export resampler; `render` presents it for
/// every request of the same recipe and frame size, with display state on top.
@Suite("S09b imaging: refined fit frames (cache, render hook, resample to view, fallbacks, cancellation)", .serialized)
struct S09bFitRefinementTests {
    static func engine(bandRows: Int = 512) throws -> DevelopRenderEngine {
        var configuration = DevelopRenderEngine.Configuration(kernelLibraryURL: photoImagingMetallib)
        configuration.bandRows = bandRows
        // ADR-091 item 5: not a memory test (a fixed footprint).
        return try DevelopRenderEngine(configuration: configuration, digester: TestDigester(), diskCache: nil,
                                       footprint: ScriptedFootprint.small())
    }

    static func source(_ byte: UInt8) -> RawSourceHandle {
        RawSourceHandle(url: URL(fileURLWithPath: "/synthetic/s09b-\(byte)"), sourceHash: TestDigester().sha256(of: Data([0xB0, byte])),
                        orientation: .up, declaredWidth: 640, declaredHeight: 426, cameraModel: nil)
    }

    static func request(
        _ source: RawSourceHandle, recipe: String = "r", values: DevelopValues = .identity, canvas: (Int, Int) = (320, 213),
        zoom: ZoomLevel = .fit, diagnostic: DiagnosticKind = .none, clipIndicators: Bool = false, variant: VariantID = VariantID()
    ) -> RenderRequest {
        RenderRequest(
            variantID: variant, generation: 1, source: source, values: values,
            recipeHash: TestDigester().sha256(of: Data(recipe.utf8)), quality: .fit,
            view: ViewTransform(zoom: zoom, center: .center, canvasPixelWidth: canvas.0, canvasPixelHeight: canvas.1),
            region: nil, diagnostic: diagnostic, clipIndicators: clipIndicators, display: .sRGBFallback, inputTimestamp: nil
        )
    }

    /// A refined frame of one constant linear value, inserted as tests need it.
    static func constantFrame(_ key: RefinedFrameKey, value: Float, fullWidth: Int = 640, fullHeight: Int = 426) -> RefinedFrame {
        var pixels = [Float](repeating: value, count: key.width * key.height * 4)
        for pixel in 0..<(key.width * key.height) { pixels[pixel * 4 + 3] = 1 }
        return RefinedFrame(key: key, pixels: pixels.withUnsafeBufferPointer { Data(buffer: $0) }, fullWidth: fullWidth, fullHeight: fullHeight,
                            seconds: 0.5)
    }

    static func centerPixel(_ frame: PresentationFrame) -> [Float] {
        let pixels = readTexture(frame.texture)
        let index = ((frame.texture.height / 2) * frame.texture.width + frame.texture.width / 2) * 4
        return (0..<3).map { Float(pixels[index + $0]) }
    }

    // MARK: The cache

    @Test("Cache: keyed by recipe, graph version, size and tier; the finest tier wins; bounded in bytes, least recently used first out")
    func cache() throws {
        let cache = RefinedFrameCache()
        #expect(cache.isEmpty)
        func digest(_ byte: UInt8) throws -> SHA256Digest { try SHA256Digest(bytes: [UInt8](repeating: byte, count: 32)) }
        func key(recipe: UInt8, width: Int = 10, tier: RenderTier = .full, graph: UInt32 = 3, kernel: Int = 3) throws -> RefinedFrameKey {
            RefinedFrameKey(sourceHash: try digest(1), orientation: 1, configHash: try digest(2), recipeHash: try digest(recipe),
                            graphVersion: graph, kernelVersion: kernel, width: width, height: 10, tier: tier)
        }
        let a = try key(recipe: 3)
        cache.insert(Self.constantFrame(a, value: 0.1), limitBytes: 1 << 20)
        #expect(cache.contains(a) && cache.lookup(a)?.byteCount == 10 * 10 * 16 && !cache.isEmpty)
        // Another recipe, size, graph version or tier is another entry.
        #expect(try !cache.contains(key(recipe: 4)) && !cache.contains(key(recipe: 3, width: 11)))
        #expect(try !cache.contains(key(recipe: 3, graph: 4)) && !cache.contains(a.with(tier: .fit2x)))
        // B1-A review item 10: another kernel version is another entry (and `with(tier:)` keeps it).
        #expect(try !cache.contains(key(recipe: 3, kernel: 4)) && a.with(tier: .fit2x).kernelVersion == a.kernelVersion)
        // The finest tier of a recipe and size is the one presented.
        let coarse = try key(recipe: 5, tier: .fit2x)
        cache.insert(Self.constantFrame(coarse, value: 0.2), limitBytes: 1 << 20)
        #expect(cache.best(coarse.with(tier: .full))?.key.tier == .fit2x, "2× when there is no full frame")
        cache.insert(Self.constantFrame(coarse.with(tier: .full), value: 0.3), limitBytes: 1 << 20)
        #expect(cache.best(coarse)?.key.tier == .full && cache.best(coarse.with(tier: .fast))?.key.tier == .full)
        // The byte bound: three 1,600-byte frames under a 3,300-byte limit keep the two most recent.
        let limited = RefinedFrameCache()
        let keys = try (10...12).map { try key(recipe: UInt8($0)) }
        for (index, entry) in keys.enumerated() { limited.insert(Self.constantFrame(entry, value: Float(index)), limitBytes: 3300) }
        #expect(!limited.contains(keys[0]) && limited.contains(keys[1]) && limited.contains(keys[2]))
        #expect(limited.counts.entries == 2 && limited.counts.bytes == 3200 && limited.counts.evictions == 1)
        // A lookup makes an entry recent: the other one goes next.
        _ = limited.lookup(keys[1])
        limited.insert(Self.constantFrame(try key(recipe: 13), value: 9), limitBytes: 3300)
        #expect(limited.contains(keys[1]) && !limited.contains(keys[2]))
        // The newest frame stays even alone above the limit; replacing a key does not double count.
        limited.insert(Self.constantFrame(try key(recipe: 14), value: 9), limitBytes: 10)
        #expect(try limited.counts.entries == 1 && limited.contains(key(recipe: 14)))
        limited.insert(Self.constantFrame(try key(recipe: 14), value: 8), limitBytes: 10)
        #expect(limited.counts.entries == 1 && limited.counts.bytes == 1600)
        limited.removeAll()
        #expect(limited.isEmpty && limited.counts.bytes == 0)
    }

    // MARK: Resample to the view against the CPU reference

    @Test("The refined frame equals the export-path raster downsampled: graph output of a synthetic source, banded, against the CPU reference")
    func resampleEqualsReference() async throws {
        let width = 203, height = 157, toWidth = 61, toHeight = 47
        let source = S09bViewResamplerTests.noise(width: width, height: height, seed: 77)
        let image = Pixels.image(source, width: width, colorSpace: WorkingSpaces.linearRec2020)
        let exposure = ExposureValue.clamping(hundredths: 37)
        let working = try DevelopGraph.apply(DevelopValues(exposure: exposure), to: image)
        // The CPU side: the exposure multiply in float32 (the graph's node), then OP-RESIZE-1 on the whole frame.
        var scaled = source
        let scale = exposure.linearScale
        for pixel in 0..<(width * height) {
            for channel in 0..<3 { scaled[pixel * 4 + channel] *= scale }
        }
        let reference = DevelopRenderEngine.referenceResample(scaled, width: width, height: height, toWidth: toWidth, toHeight: toHeight)
        var results: [[Float]] = []
        for bandRows in [16, 512] {
            let engine = try Self.engine(bandRows: bandRows)
            defer { engine.shutdown() }
            let result = try await engine.resampleToView(working, sourceWidth: width, sourceHeight: height, width: toWidth, height: toHeight,
                                                         retaining: nil)
            #expect(result.bands == (height + bandRows - 1) / bandRows, "one band per \(bandRows) rows")
            #expect(result.pixels.count == toWidth * toHeight * 16)
            let pixels = result.pixels.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            var worst = 0.0
            for (a, b) in zip(pixels, reference) { worst = max(worst, Double(abs(a - b)) / Double(max(1, abs(b)))) }
            // The multiply and the readback are float32; the resample is the same arithmetic.
            #expect(worst <= 1e-5, "band \(bandRows): worst relative difference \(worst)")
            results.append(pixels)
        }
        #expect(results[0] == results[1], "the band size does not change a bit")
        writeS09Evidence("S09b-refined-equals-reference.json", ["source": "\(width)x\(height)", "view": "\(toWidth)x\(toHeight)", "tolerance": 1e-5])
    }

    @Test("With Basic tone (all five fields): the refined frame is the tone curve at source resolution, then the resample — not the curve of the resampled image",
          .enabled(if: photoImagingMetallib != nil))
    func resampleWithTone() async throws {
        let width = 160, height = 120, toWidth = 40, toHeight = 30
        // A high-contrast texture, so that curve-then-average differs visibly from average-then-curve.
        var source = S09bViewResamplerTests.noise(width: width, height: height, seed: 5)
        for index in stride(from: 0, to: source.count, by: 4) {
            let bright = (index / 4) % 2 == 0
            for channel in 0..<3 { source[index + channel] = bright ? 0.9 + 0.1 * source[index + channel] : 0.02 + 0.01 * abs(source[index + channel]) }
        }
        let tone = try BasicToneValues(contrast: 100, highlights: -100, shadows: 100, whites: 30, blacks: -20, version: 1)
        let curve = try BasicToneCurve(tone)
        let engine = try Self.engine(bandRows: 32)
        defer { engine.shutdown() }
        let kernels = try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib))
        let image = Pixels.image(source, width: width, colorSpace: WorkingSpaces.linearRec2020)
        let working = try DevelopGraph.apply(DevelopValues(basicTone: tone), to: image, kernels: kernels)
        let result = try await engine.resampleToView(working, sourceWidth: width, sourceHeight: height, width: toWidth, height: toHeight, retaining: nil)
        let pixels = result.pixels.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        // Curve at source resolution (CPU reference), then resample.
        var toned = source
        for pixel in 0..<(width * height) {
            let out = curve.apply(Double(source[pixel * 4]), Double(source[pixel * 4 + 1]), Double(source[pixel * 4 + 2]))
            toned[pixel * 4] = Float(out.r); toned[pixel * 4 + 1] = Float(out.g); toned[pixel * 4 + 2] = Float(out.b)
        }
        let curveFirst = DevelopRenderEngine.referenceResample(toned, width: width, height: height, toWidth: toWidth, toHeight: toHeight)
        // The fast path's order: resample, then the curve.
        let small = DevelopRenderEngine.referenceResample(source, width: width, height: height, toWidth: toWidth, toHeight: toHeight)
        var worstRefined = 0.0, worstFast = 0.0
        for pixel in 0..<(toWidth * toHeight) {
            let after = curve.apply(Double(small[pixel * 4]), Double(small[pixel * 4 + 1]), Double(small[pixel * 4 + 2]))
            for (channel, fast) in [after.r, after.g, after.b].enumerated() {
                let expected = Double(curveFirst[pixel * 4 + channel])
                let bound = max(abs(expected), 0.01)
                worstRefined = max(worstRefined, abs(Double(pixels[pixel * 4 + channel]) - expected) / bound)
                worstFast = max(worstFast, abs(fast - expected) / bound)
            }
        }
        // GPU tone against the CPU reference is within 1e-3 EV per pixel (T-PREC); the resample is
        // linear with weights of both signs, so the bound on the result is a few times that.
        #expect(worstRefined <= 5e-3, "refined against curve-then-resample: \(worstRefined)")
        #expect(worstFast >= 0.05, "the other order differs by far more on this texture (\(worstFast)): the reason for refining")
        writeS09Evidence("S09b-refined-tone-order.json", ["worstRefined": worstRefined, "worstOtherOrder": worstFast])
    }

    // MARK: The render hook

    @Test("render: a cached refined frame of exactly the recipe and frame size is presented (tier recorded); anything else is the fast frame",
          .enabled(if: photoImagingMetallib != nil))
    func renderHook() async throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        let source = Self.source(1)
        _ = try engine.materializeTestPattern(for: source, width: 640, height: 426)
        let request = Self.request(source)
        // Nothing cached: the fast tier, declared as an approximation.
        let fast = try await engine.render(request)
        #expect(fast.tier == .fast && fast.approximation == RenderTier.fast.fitApproximation && fast.identity.quality == .fit)
        #expect(fast.texture.width == 320 && fast.texture.height == 213)

        let located = try #require(engine.refinedKey(for: request, tier: .full))
        #expect(located.key.width == 320 && located.key.height == 213 && located.key.graphVersion == DevelopGraph.version)
        #expect(located.key.kernelVersion == PhotoImagingKernels.kernelVersion, "the kernels that render it are part of the key")
        #expect(located.fullWidth == 640 && located.fitLongEdge == 640)
        engine.refine.cache.insert(Self.constantFrame(located.key.with(tier: .fit2x), value: 0.05), limitBytes: 1 << 30)
        let finer = try await engine.render(request)
        #expect(finer.tier == .fit2x && finer.approximation == RenderTier.fit2x.fitApproximation, "2× is still labeled")
        engine.refine.cache.insert(Self.constantFrame(located.key, value: 0.25), limitBytes: 1 << 30)
        let refined = try await engine.render(request)
        #expect(refined.tier == .full && refined.approximation == nil, "the accurate tier carries no approximation tag")
        // The same identity and geometry as the fast frame: it replaces it without a jump.
        #expect(refined.identity == fast.identity && refined.requestID == request.requestID)
        #expect(refined.texture.width == fast.texture.width && refined.texture.height == fast.texture.height)
        #expect(refined.placement == fast.placement && refined.displayScale == fast.displayScale)
        #expect(refined.imageWidth == fast.imageWidth && refined.imageHeight == fast.imageHeight)
        // Its pixels are the refined source's (linear 0.25 → sRGB 0.537), not the test pattern's.
        let center = Self.centerPixel(refined)
        #expect(center.allSatisfy { abs($0 - 0.5371) < 0.01 }, "\(center)")
        #expect(Self.centerPixel(fast) != center)

        // Another recipe, another frame size, 100 %: no refined frame.
        #expect(try await engine.render(Self.request(source, recipe: "other")).tier == .fast)
        #expect(try await engine.render(Self.request(source, canvas: (321, 214))).tier == .fast)
        // Another variant or generation of the same recipe and size uses the same refined source.
        #expect(try await engine.render(Self.request(source, variant: VariantID())).tier == .full)

        let statistics = engine.statistics()
        #expect(statistics.refinedFrames == 2 && statistics.refinedFrameBytes == 2 * 320 * 213 * 16 && statistics.refinedFrameHits >= 3)

        // Reconstructible: a memory warning and the S07 eviction step empty the cache; the fast frame returns.
        engine.handleMemoryPressure(.warning)
        #expect(engine.refine.cache.isEmpty)
        _ = try engine.materializeTestPattern(for: source, width: 640, height: 426)
        #expect(try await engine.render(request).tier == .fast)
        engine.refine.cache.insert(Self.constantFrame(located.key, value: 0.25), limitBytes: 1 << 30)
        engine.evictReconstructibleCaches()
        #expect(engine.refine.cache.isEmpty)
        engine.refine.cache.insert(Self.constantFrame(located.key, value: 0.25), limitBytes: 1 << 30)
        engine.resetSession()
        #expect(engine.refine.cache.isEmpty)
    }

    @Test("Display state is applied on top of the refined frame: the Option maps and the J overlay need no second refinement",
          .enabled(if: photoImagingMetallib != nil))
    func diagnosticsOnTop() async throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        let source = Self.source(2)
        _ = try engine.materializeTestPattern(for: source, width: 640, height: 426)
        let plain = Self.request(source)
        let located = try #require(engine.refinedKey(for: plain, tier: .full))
        // A refined frame that is clipped everywhere (linear 2.0).
        engine.refine.cache.insert(Self.constantFrame(located.key, value: 2.0), limitBytes: 1 << 30)
        let map = try await engine.render(Self.request(source, diagnostic: .highlightClipping(controlID: "tone.highlights", gestureID: UUID())))
        #expect(map.tier == .full && map.identity.diagnostic.isActive)
        #expect(Self.centerPixel(map).allSatisfy { abs($0 - 1) < 0.02 }, "all three channels clip: white in the highlight map")
        let overlaid = try await engine.render(Self.request(source, clipIndicators: true))
        #expect(overlaid.tier == .full && overlaid.identity.clipIndicators)
        let red = Self.centerPixel(overlaid)
        #expect(abs(red[0] - 1) < 0.02 && red[1] < 0.02 && red[2] < 0.02, "the J overlay marks the clipped refined pixels: \(red)")
        // A dark refined frame: the shadow map of a frame at linear 0 is black (all three channels ≤ 0).
        engine.refine.cache.insert(Self.constantFrame(located.key, value: 0), limitBytes: 1 << 30)
        let shadow = try await engine.render(Self.request(source, diagnostic: .shadowClipping(controlID: "tone.shadows", gestureID: UUID())))
        #expect(shadow.tier == .full && Self.centerPixel(shadow).allSatisfy { abs($0) < 0.02 })
        #expect(engine.statistics().refinesFull == 0 && engine.statistics().refinesFit2x == 0, "nothing was refined again")
        // Integration with S13: a sharpening view is never answered from the cached refined frame
        // (it would be a clipping map under a sharpening identity); it takes the fast path.
        for view in SharpenDiagnosticView.allCases {
            let request = Self.request(source, diagnostic: .sharpening(view, controlID: "sharpen.masking", gestureID: UUID()))
            let answeredFromCache = try await engine.renderRefinedIfCached(request, started: 0) != nil
            #expect(!answeredFromCache, "\(view.rawValue)")
        }
    }

    @Test("Samples of a refined frame come from its refined source and name the tier; a fast frame's samples are the fit surface's",
          .enabled(if: photoImagingMetallib != nil))
    func samples() async throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        let source = Self.source(3)
        _ = try engine.materializeTestPattern(for: source, width: 640, height: 426)
        let request = Self.request(source)
        let fast = try await engine.render(request)
        let fastSamples = try #require(await engine.sample(fast, request: request, points: [.center]))
        #expect(fastSamples.surface == "fit" && fastSamples.surfaceWidth == 640)
        let located = try #require(engine.refinedKey(for: request, tier: .full))
        engine.refine.cache.insert(Self.constantFrame(located.key, value: 0.25), limitBytes: 1 << 30)
        let refined = try await engine.render(request)
        let samples = try #require(await engine.sample(refined, request: request, points: [.center, NormalizedPoint(x: 0.25, y: 0.75)]))
        #expect(samples.surface == "refined-full" && samples.surfaceWidth == 320 && samples.surfaceHeight == 213)
        #expect(abs(samples.surfaceScale - 2) < 1e-9 && samples.points.count == 2 && samples.presentationGrid?.count == 256)
        for point in samples.points {
            #expect(point.working.allSatisfy { abs($0 - 0.25) < 1e-6 }, "the refined linear value: \(point.working)")
            #expect(point.presentation?.allSatisfy { abs($0 - 0.5371) < 0.01 } == true, "its display encoding: \(String(describing: point.presentation))")
        }
    }

    // MARK: refineFit: fallbacks and honest outcomes

    @Test("refineFit: a tier that cannot run is refused or skipped and recorded; with no finer tier the fast frame stays; a cached tier is served",
          .enabled(if: photoImagingMetallib != nil))
    func fallbacks() async throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        let source = Self.source(4)
        _ = try engine.materializeTestPattern(for: source, width: 640, height: 426)
        let request = Self.request(source)
        // The synthetic source has no file: the full tier is refused when its provider image is
        // asked for; a 2× decode would add nothing to a 640 px image and is skipped.
        let outcome = try await engine.refineFit(request, policy: .seed)
        #expect(outcome.frame == nil && outcome.report.tier == .fast, "no finer tier: the fast frame stays, labeled")
        #expect(outcome.report.attempts.map(\.tier) == [.full, .fit2x])
        #expect(outcome.report.attempts[0].outcome.hasPrefix("refused:") && outcome.report.attempts[1].outcome == "skipped:notFiner",
                "\(outcome.report.attempts)")
        #expect(outcome.report.width == 320 && outcome.report.height == 213 && outcome.report.bands == 0)
        let statistics = engine.statistics()
        #expect(statistics.refinesRefused == 1 && statistics.refinesFull == 0 && statistics.refinesCancelled == 0)
        #expect(statistics.peakConcurrentRefines == 1)
        #expect(try await engine.render(request).tier == .fast)

        // Switched off, or not the fit view: nothing is attempted.
        let off = try await engine.refineFit(request, policy: .disabled)
        #expect(off.frame == nil && off.report.attempts.isEmpty && off.report.tier == .fast)
        let zoomed = try await engine.refineFit(Self.request(source, zoom: .actualPixels), policy: .seed)
        #expect(zoomed.frame == nil && zoomed.report.attempts.isEmpty)
        // The S04 size rule in the policy: a rule that does not admit the image skips the full tier.
        let strict = try await engine.refineFit(request, policy: FitRefinePolicy(fullSurfaceAdmissionBytes: 1000))
        #expect(strict.report.attempts.map(\.outcome) == ["skipped:sizeClassNotAdmitted", "skipped:notFiner"])

        // A cached tier is served without rendering it again.
        let located = try #require(engine.refinedKey(for: request, tier: .full))
        engine.refine.cache.insert(Self.constantFrame(located.key, value: 0.25), limitBytes: 1 << 30)
        let cached = try await engine.refineFit(request, policy: .seed)
        #expect(cached.frame?.tier == .full && cached.report.tier == .full && cached.report.attempts.map(\.outcome) == ["cached"])
        #expect(cached.report.bands == 0)

        // Without a fit surface there is nothing to refine: a transient error, never a wrong frame.
        let stranger = Self.request(Self.source(99))
        do {
            _ = try await engine.refineFit(stranger, policy: .seed)
            Issue.record("refineFit must not succeed without a fit surface")
        } catch {
            #expect((error as? PhotoError)?.code == .resourceUnavailable && (error as? PhotoError)?.retryability == .transient)
        }
    }

    // MARK: Cancellation

    @Test("Cancellation: the cancel flag is checked before every band; a cancelled resample throws `cancelled` and leaves nothing behind",
          .enabled(if: photoImagingMetallib != nil))
    func cancellation() async throws {
        let engine = try Self.engine(bandRows: 1)
        defer { engine.shutdown() }
        let width = 64, height = 400
        let source = S09bViewResamplerTests.noise(width: width, height: height, seed: 3)
        let working = UncheckedCIImage(Pixels.image(source, width: width, colorSpace: WorkingSpaces.linearRec2020))
        let task = Task {
            try await engine.resampleToView(working.image, sourceWidth: width, sourceHeight: height, width: 16, height: 100, retaining: nil)
        }
        // Cancelled before it starts: the handler sets the flag first, so no band is read.
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("a cancelled resample must not return a frame")
        } catch {
            #expect((error as? PhotoError)?.code == .cancelled, "\(error)")
        }
        // The queue is free again: the next resample completes with all 400 one-row bands.
        let result = try await engine.resampleToView(working.image, sourceWidth: width, sourceHeight: height, width: 16, height: 100, retaining: nil)
        #expect(result.bands == 400 && result.pixels.count == 16 * 100 * 16)
    }

    // MARK: Real photo (phase 2; measurement only)

    @Test("M-R (real R7 file; measurement, no threshold): the settled fit frame against the independent export-path raster resampled to the view",
          .enabled(if: corpusFolder != nil && photoImagingMetallib != nil), .timeLimit(.minutes(20)))
    func realPhotoAgainstExportPath() async throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        let url = try #require(S04OrientationAndRealPhotoTests.corpusFiles(["r7"]).first)
        let handle = try S04OrientationAndRealPhotoTests.handle(url)
        let inspection = try await engine.inspect(handle, decoderSelection: RecipeProviderConfig.providerDefault, priority: .activeFit)
        _ = try await engine.materializeFit(handle, inspection: inspection, priority: .activeFit)
        let recipes: [(String, Int, BasicToneValues)] = [
            ("identity", 0, .identity),
            ("contrast+100", 0, try BasicToneValues(contrast: 100, version: 1)),
            ("highlights-100", 0, try BasicToneValues(highlights: -100, version: 1)),
            ("shadows+100", 0, try BasicToneValues(shadows: 100, version: 1)),
        ]
        var rows: [[String: Any]] = []
        for (name, hundredths, tone) in recipes {
            let values = DevelopValues(exposure: .clamping(hundredths: hundredths), basicTone: tone)
            let request = Self.request(handle, recipe: "m-r-\(name)", values: values, canvas: (1600, 1200))
            let fastStarted = MetalRenderContext.now()
            _ = try await engine.render(request)
            let fastSeconds = MetalRenderContext.now() - fastStarted
            let outcome = try await engine.refineFit(request, policy: .seed)
            let refined = try #require(engine.refinedFramePixels(for: request), "\(name): \(outcome.report.attempts)")
            #expect(outcome.frame?.tier == refined.tier && refined.width == outcome.report.width && refined.height == outcome.report.height)

            // The independent export-path raster: the oracle's whole-frame float render with the
            // same exposure and tone, streamed through the CPU reference resampler.
            let out = FileManager.default.temporaryDirectory.appending(path: "s09b-mr-\(UUID().uuidString)").path(percentEncoded: false)
            defer {
                try? FileManager.default.removeItem(atPath: out + ".f32")
                try? FileManager.default.removeItem(atPath: out + ".json")
            }
            let header = try S09Oracle.call("export", spec: [
                "file": url.path(percentEncoded: false), "orientation": handle.orientation.rawValue,
                "decoder": inspection.config?.decoderVersion ?? "", "out": out, "ev": Double(hundredths) / 100,
                "contrast": tone.contrast, "highlights": tone.highlights, "shadows": tone.shadows, "whites": tone.whites, "blacks": tone.blacks,
            ])
            let width = try #require((header["width"] as? NSNumber)?.intValue), height = try #require((header["height"] as? NSNumber)?.intValue)
            var stream = ViewResampleStream(sourceWidth: width, sourceHeight: height, width: refined.width, height: refined.height)
            let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: out + ".f32"))
            defer { try? file.close() }
            let chunkRows = 256
            var rgba = [Float](repeating: 1, count: width * chunkRows * 4)
            var row = 0
            while row < height {
                let rows = min(chunkRows, height - row)
                let data = try #require(try file.read(upToCount: rows * width * 12))
                #expect(data.count == rows * width * 12)
                data.withUnsafeBytes { raw in
                    let rgb = raw.bindMemory(to: Float.self)
                    for pixel in 0..<(rows * width) {
                        rgba[pixel * 4] = rgb[pixel * 3]; rgba[pixel * 4 + 1] = rgb[pixel * 3 + 1]; rgba[pixel * 4 + 2] = rgb[pixel * 3 + 2]
                    }
                }
                rgba.withUnsafeBufferPointer { stream.append(rows: UnsafeBufferPointer(rebasing: $0[0..<(rows * width * 4)]), count: rows) }
                row += rows
            }
            #expect(stream.isComplete)
            // Luminance difference in EV between the settled frame and the export-path reference.
            var errors: [Double] = []
            errors.reserveCapacity(refined.width * refined.height)
            for pixel in 0..<(refined.width * refined.height) {
                let ours = BasicToneCurve.luminance(Double(refined.pixels[pixel * 4]), Double(refined.pixels[pixel * 4 + 1]), Double(refined.pixels[pixel * 4 + 2]))
                let theirs = BasicToneCurve.luminance(Double(stream.output[pixel * 4]), Double(stream.output[pixel * 4 + 1]), Double(stream.output[pixel * 4 + 2]))
                if ours > 1e-3, theirs > 1e-3 { errors.append(abs(log2(ours / theirs))) }
            }
            errors.sort()
            func percentile(_ p: Double) -> Double { errors.isEmpty ? .nan : errors[min(errors.count - 1, Int(p * Double(errors.count)))] }
            rows.append([
                "recipe": name, "tier": refined.tier.rawValue, "frame": "\(refined.width)x\(refined.height)", "source": "\(width)x\(height)",
                "fastSeconds": fastSeconds, "refineSeconds": outcome.report.seconds, "bands": outcome.report.bands,
                "attempts": outcome.report.attempts.map { ["tier": $0.tier.rawValue, "outcome": $0.outcome, "seconds": $0.seconds ?? -1] as [String: Any] },
                "footprintBytes": outcome.report.footprintBytes, "comparedPixels": errors.count,
                "luminanceErrorEV": ["p50": percentile(0.5), "p99": percentile(0.99), "max": errors.last ?? .nan],
            ])
        }
        // Report only (ADR-063 item 2): the numbers go to the evidence file; no pass threshold exists.
        writeS09Evidence("S09b-M-R-settled-frame-vs-export-path.json", [
            "file": url.lastPathComponent, "rows": rows,
            "note": "measurement only; the provider stage of the refined frame is the banded half-float 100% surface, the reference's is a whole-frame float render",
        ])
        #expect(rows.count == recipes.count)
    }
}
