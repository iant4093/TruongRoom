import CoreImage
import Foundation
import Metal
import PhotoContracts
@_spi(Testing) import PhotoDomain
import Testing
@_spi(Testing) @testable import PhotoImaging

/// ADR-144 packet P3b: basicTone v2's Whites anchor reaches every render path by Clarity's route (the fit surface's
/// analysis node, kind `.whitesAnchor`): Develop fit, 100 %, the Option/Alt clipping and sharpening views, the clipping
/// indicators, the histogram, fit refinement, and export (whole frame and tiled, with the sharpening mask statistic).
/// The scalar is one value per (decode, values): fit, refinement and export read the same bits, and the tiled export
/// equals the whole-frame export bit for bit. Inputs are project-made (a synthetic LinearRaw DNG and the rendered
/// fixture JPEG); v2 values are built inside `ProcessBump2.$testOverride.withValue(true)`, and every render runs in that
/// task (export through `renderForExport` directly: the heavy lane's thread does not carry the task-local switch).
@Suite("ADR-144 P3b: the Whites anchor on every render path", .serialized)
struct ADR144BasicTonePlumbingTests {
    static let enabled = photoImagingMetallib != nil

    /// A v2 recipe with Whites ≠ 0 (and H/S/C, fused exposure, Blacks, sharpening with Masking for the statistic).
    static func values(version: Int = 2) throws -> DevelopValues {
        DevelopValues(exposure: .clamping(hundredths: 30),
                      basicTone: try BasicToneValues(contrast: 15, highlights: -20, shadows: 10, whites: 45, blacks: -25, version: version),
                      sharpen: try SharpenValues(amount: 70, radiusTenths: 10, detail: 25, masking: 30))
    }

    static func engine() throws -> DevelopRenderEngine { try S08WhiteBalanceTests.engine() }

    /// One export render (no encode) through `route`, in the calling task.
    static func export(_ engine: DevelopRenderEngine, _ handle: RawSourceHandle, _ inspection: SourceInspection, _ values: DevelopValues,
                       route: ExportPathOverride) throws -> (bytes: [UInt8], path: ExportRenderPath) {
        engine.exportPathOverride.withLock { $0 = route }
        defer {
            engine.exportPathOverride.withLock { $0 = nil }
            engine.releaseExportMemory()
        }
        let request = ExportRenderRequest(source: handle, inspection: inspection, recipe: ADR102TiledExportTests.recipe(values), bitDepth: 16,
                                          colorEncoding: .srgb, resize: .original, sharpening: .off)
        let outcome = try autoreleasepool { try engine.renderForExport(request, path: nil, isCancelled: { false }, safePoint: { _ in }) }
        let source = outcome.raster.bytes
        let bytes = [UInt8](unsafeUninitializedCapacity: source.count) { buffer, count in
            if let base = source.baseAddress, source.count > 0 { memcpy(buffer.baseAddress!, base, source.count) }
            count = source.count
        }
        return (bytes, outcome.renderPath)
    }

    @Test("Export: whole frame vs tiled (surface bands, surface tiles) bit-identical for a v2 Whites recipe with a mask statistic; provider windows reported; v2 differs from v1",
          .enabled(if: enabled))
    func exportWholeVersusTiled() async throws {
        try await ProcessBump2.$testOverride.withValue(true) {
            let engine = try ADR102TiledExportTests.engine()
            defer { engine.shutdown() }
            let url = try ADR102Fixture.linearDNG(width: 900, height: 600, seed: 31)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            let handle = try S04OrientationAndRealPhotoTests.handle(url)
            let inspection = try await engine.inspectForExport(handle)
            let values = try Self.values()
            let whole = try Self.export(engine, handle, inspection, values, route: .wholeFrame)
            #expect(whole.path == .wholeFrame)
            var rows: [[String: Any]] = []
            for (label, route) in [("bands128", ExportPathOverride.tiledFromSurface(bandRows: 128, maximumColumns: nil)),
                                   ("tiles96x200", .tiledFromSurface(bandRows: 96, maximumColumns: 200)),
                                   ("provider-tiles96x200", .tiledFromProvider(bandRows: 96, maximumColumns: 200))] {
                let tiled = try Self.export(engine, handle, inspection, values, route: route)
                #expect(tiled.path == .tiled && tiled.bytes.count == whole.bytes.count)
                let differing = zip(whole.bytes, tiled.bytes).filter { $0 != $1 }.count
                if !label.hasPrefix("provider") { #expect(differing == 0, "\(label): \(differing) bytes differ") }
                rows.append(["route": label, "differingBytes": differing, "bytes": whole.bytes.count])
            }
            // The blocks were computed once; each export item without the fit surface in memory decodes one (as Clarity's).
            #expect(engine.whitesAnchors.counts.computed == 1 && engine.whitesAnchors.counts.exportFitDecodes == 4)
            let v1 = try Self.export(engine, handle, inspection, try Self.values(version: 1), route: .wholeFrame)
            #expect(v1.bytes != whole.bytes, "T10 ran: version 2 differs from version 1")
            writeADR144P3Evidence("P3b-export-identity.json", ["rows": rows])
        }
    }

    @Test("One anchor: Develop's fit context, the 100 %/refinement resolver and export (with and without the fit surface in memory) read the same scalar bits",
          .enabled(if: enabled))
    func sameScalar() async throws {
        try await ProcessBump2.$testOverride.withValue(true) {
            let engine = try Self.engine()
            defer { engine.shutdown() }
            let url = try ADR102Fixture.linearDNG(width: 900, height: 600, seed: 32)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            let handle = try S04OrientationAndRealPhotoTests.handle(url)
            let base = try await engine.inspect(handle, decoderSelection: RecipeProviderConfig.providerDefault, priority: .activeFit)
            _ = try await engine.materializeFit(handle, inspection: base, priority: .activeFit)
            let values = try Self.values()
            let request = S08WhiteBalanceTests.request(handle, values: values, canvas: (450, 300))
            _ = try await engine.render(request)
            let fitResolved = try await engine.fitWhitesAnchorIfNeeded(request)
            let fit = try #require(fitResolved)
            #expect(fit.exposureHundredths == 30 && fit.highlights == -20 && fit.shadows == 10 && fit.contrast == 15 && fit.value.isFinite)
            let input = try engine.input(for: request)
            let local = try await engine.localContext(for: request, input: input)
            #expect(local.context.whitesAnchor == fit, "the fit render's context")
            let exportInspection = try await engine.inspectForExport(handle)
            let resolved = try engine.resolvedInspection(exportInspection, overrides: values.providerOverrides)
            let exportedResolved = try engine.exportWhitesAnchor(values: values, source: handle, inspection: resolved, isCancelled: { false })
            let exported = try #require(exportedResolved)
            #expect(exported.value.bitPattern == fit.value.bitPattern, "export \(exported.value) vs fit \(fit.value)")
            #expect(engine.whitesAnchors.counts.exportFitDecodes == 0, "export used the fit surface in memory")
            // A fresh engine: export decodes its own fit surface and gets the same bits.
            let fresh = try Self.engine()
            defer { fresh.shutdown() }
            let freshInspection = try await fresh.inspectForExport(handle)
            let freshResolved = try fresh.resolvedInspection(freshInspection, overrides: values.providerOverrides)
            let decodedResolved = try fresh.exportWhitesAnchor(values: values, source: handle, inspection: freshResolved, isCancelled: { false })
            let decoded = try #require(decodedResolved)
            #expect(decoded.value.bitPattern == fit.value.bitPattern && fresh.whitesAnchors.counts.exportFitDecodes == 1)
            // Only a version-2 Whites value needs it; another exposure gives another scalar from the same blocks.
            let blacksOnly = DevelopValues(basicTone: try BasicToneValues(blacks: -30, version: 2))
            let none = try await engine.fitWhitesAnchorIfNeeded(S08WhiteBalanceTests.request(handle, values: blacksOnly))
            #expect(none == nil)
            var brighter = values
            brighter.exposure = .clamping(hundredths: 130)
            let shiftedResolved = try await engine.fitWhitesAnchorIfNeeded(S08WhiteBalanceTests.request(handle, values: brighter))
            let shifted = try #require(shiftedResolved)
            #expect(shifted.value != fit.value && engine.whitesAnchors.counts.computed == 1, "one blocks computation per decode")
            writeADR144P3Evidence("P3b-same-scalar.json", ["fit": fit.value, "export": exported.value, "exportDecoded": decoded.value,
                                                           "blocks": fit.blockCount])
        }
    }

    @Test("Every Develop path renders a v2 Whites recipe: fit, Option/Alt highlight and shadow maps, sharpening mask view, clip indicators, histogram, 100 %, fit refinement (full tier); a rendered JPEG too",
          .enabled(if: enabled))
    func everyPathRenders() async throws {
        try await ProcessBump2.$testOverride.withValue(true) {
            let engine = try Self.engine()
            defer { engine.shutdown() }
            let url = try ADR102Fixture.linearDNG(width: 900, height: 600, seed: 33)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            let handle = try S04OrientationAndRealPhotoTests.handle(url)
            let base = try await engine.inspect(handle, decoderSelection: RecipeProviderConfig.providerDefault, priority: .activeFit)
            _ = try await engine.materializeFit(handle, inspection: base, priority: .activeFit)
            let values = try Self.values()
            let request = S08WhiteBalanceTests.request(handle, values: values, canvas: (450, 300))
            func with(_ diagnostic: DiagnosticKind, clip: Bool = false) -> RenderRequest {
                RenderRequest(variantID: request.variantID, generation: 2, source: handle, values: values, recipeHash: request.recipeHash,
                              quality: .fit, view: request.view, region: nil, diagnostic: diagnostic, clipIndicators: clip, display: .sRGBFallback,
                              inputTimestamp: nil)
            }
            let fitFrame = try await engine.render(request)
            #expect(fitFrame.texture.width == 450)
            _ = try await engine.render(with(.highlightClipping(controlID: "tone.whites", gestureID: UUID())))
            _ = try await engine.render(with(.shadowClipping(controlID: "tone.blacks", gestureID: UUID())))
            _ = try await engine.render(with(.sharpening(.mask, controlID: "sharpen.masking", gestureID: UUID())))
            _ = try await engine.render(with(.none, clip: true))
            let histogram = await engine.histogram(request)
            #expect(histogram != nil)
            // 100 %.
            let region = PixelRect(x: 200, y: 150, width: 400, height: 300)
            _ = try await engine.materializeFull(handle, inspection: base, visible: region)
            let full = RenderRequest(
                variantID: request.variantID, generation: 3, source: handle, values: values, recipeHash: request.recipeHash, quality: .full,
                view: ViewTransform(zoom: .actualPixels, center: .center, canvasPixelWidth: 400, canvasPixelHeight: 300),
                region: region, diagnostic: .none, display: .sRGBFallback, inputTimestamp: nil
            )
            let fullFrame = try await engine.render(full)
            #expect(fullFrame.identity.quality == .full)
            engine.releaseFullResolution()
            // Fit refinement: the full tier renders with export's local context (the same anchor).
            let outcome = try await engine.refineFit(request, policy: .seed)
            #expect(outcome.report.tier == .full && outcome.frame != nil, "\(outcome.report.attempts)")
            // A rendered (non-RAW) source: its fit surface comes from the rendered provider and is analysed the same way.
            let jpeg = try S04OrientationAndRealPhotoTests.handle(RenderedFixtures.url("rgb8-exif-srgb.jpg"))
            let jpegBase = try await engine.inspect(jpeg, decoderSelection: RecipeProviderConfig.providerDefault, priority: .activeFit)
            _ = try await engine.materializeFit(jpeg, inspection: jpegBase, priority: .activeFit)
            let jpegFrame = try await engine.render(S08WhiteBalanceTests.request(jpeg, values: values, canvas: (256, 256)))
            #expect(jpegFrame.texture.width > 0)
            let jpegAnchor = try await engine.fitWhitesAnchorIfNeeded(S08WhiteBalanceTests.request(jpeg, values: values))
            #expect(jpegAnchor != nil)
        }
    }
}
