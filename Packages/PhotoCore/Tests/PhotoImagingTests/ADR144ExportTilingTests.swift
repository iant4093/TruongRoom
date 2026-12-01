import CoreImage
import Foundation
import Testing
import PhotoContracts
@_spi(Testing) import PhotoDomain
@_spi(Testing) @testable import PhotoImaging

/// ADR-144 packet P5 (PLAN §8.1 A-U7 at engine level, §8.2 A-H3's tiling half; item 3(c) "identical output under any
/// tiling"): the export lease path renders a grain-version-5 recipe tiled exactly as whole-frame. P4b checked the window
/// step through `DevelopGraph.apply` only, because the engine's preflight runs outside a test's task-local switch; with
/// ``ProcessBump2`` shipped the engine renders version 5 itself, so here the real `withExportLease` render runs on the
/// whole-frame path and on the tiled path with windows of the one whole-frame surface (ADR-102.3's identity route), with
/// 512-row bands, 128-row bands and odd 61×97 tiles, at 16 and 8 bits. The same for a recipe with all three process-bump-2
/// operators (presence v2, basicTone v2 with the Whites anchor the engine resolves, grain v5 with the blur-mix). Provider
/// windows (production tiled path, decoder-dependent) are measured and reported, never required to be identical (C6-3).
///
/// Source: ADR-102's project-made LinearRaw DNG (1100 × 820, synthetic pattern); the public R7 runs with `--s03-corpus`
/// (NOT RUN otherwise), 16-bit, 512-row bands.
@Suite("ADR-144 P5: grain v5 tiled export through the engine's export lease equals whole-frame bit for bit", .serialized)
struct ADR144ExportTilingTests {
    static func grain(_ amount: Int, _ size: Int, _ roughness: Int) throws -> GrainValues {
        try GrainValues(amount: amount, size: size, roughness: roughness, seed: GrainSeed.lightroomLike)
    }

    /// The recipes: grain v5 alone (blur-mix 30/47/65 and 100/100/100; field only 15/18/36), and the combined process-bump-2
    /// recipe (presence v2 Vibrance +30, basicTone v2 with Whites/Blacks and H/S/C, exposure, grain v5 30/47/65).
    static func recipes() throws -> [(String, DevelopValues)] {
        [
            ("grain v5 30/47/65", DevelopValues(exposure: try ExposureValue(hundredths: 20), grain: try grain(30, 47, 65))),
            ("grain v5 100/100/100", DevelopValues(grain: try grain(100, 100, 100))),
            ("grain v5 15/18/36", DevelopValues(grain: try grain(15, 18, 36))),
            ("process bump 2 combined", DevelopValues(
                exposure: try ExposureValue(hundredths: 30),
                basicTone: try BasicToneValues(contrast: 15, highlights: -20, shadows: 10, whites: 30, blacks: -30),
                presence: try PresenceValues(saturation: 0, vibrance: 30),
                grain: try grain(30, 47, 65)
            )),
        ]
    }

    @Test("Engine export lease: grain v5 (and the combined process-bump-2 recipe) tiled from the whole-frame surface equals whole-frame bit for bit (8 and 16 bits; 512- and 128-row bands, odd 61x97 tiles); provider windows measured",
          .enabled(if: photoImagingMetallib != nil && photoImagingComputeMetallib != nil))
    func engineTiledEqualsWhole() async throws {
        #expect(ProcessBump2.isEnabled, "ADR-144 P5: process bump 2 ships, so the engine renders version 5 itself")
        let engine = try ADR102TiledExportTests.engine()
        defer { engine.shutdown() }
        let url = try ADR102Fixture.linearDNG(width: 1_100, height: 820, seed: 0xA144)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var rows: [[String: Any]] = []
        for (name, values) in try Self.recipes() {
            #expect(values.grain.version == 5, "\(name): a new grain records version 5")
            if !values.presence.isRecipeIdentity { #expect(values.presence.version == 2 && values.basicTone.version == 2, "\(name)") }
            let halo = DevelopRenderEngine.declaredExportHalo(values, imageWidth: 1_100, imageHeight: 820)
            let blurHalo = GrainV5Model(amount: values.grain.amount, size: values.grain.size, roughness: values.grain.roughness).blurHalo
            #expect(halo >= blurHalo, "\(name): the declared export halo \(halo) covers the blur-mix (r_b \(blurHalo))")
            for bitDepth in [16, 8] {
                let whole = try await ADR102TiledExportTests.render(engine, url, values, bitDepth: bitDepth, route: .wholeFrame)
                #expect(whole.path == .wholeFrame)
                let again = try await ADR102TiledExportTests.render(engine, url, values, bitDepth: bitDepth, route: .wholeFrame)
                #expect(ADR102TiledExportTests.compare(whole, again, bitDepth: bitDepth).differing == 0, "\(name) \(bitDepth)-bit: deterministic")
                for (label, route) in [("bands512", ExportPathOverride.tiledFromSurface(bandRows: 512, maximumColumns: nil)),
                                       ("bands128", .tiledFromSurface(bandRows: 128, maximumColumns: nil)),
                                       ("tiles61x97", .tiledFromSurface(bandRows: 61, maximumColumns: 97)),
                                       ("provider-bands128", .tiledFromProvider(bandRows: 128, maximumColumns: nil))] {
                    let tiled = try await ADR102TiledExportTests.render(engine, url, values, bitDepth: bitDepth, route: route)
                    #expect(tiled.path == .tiled && tiled.width == whole.width && tiled.height == whole.height, "\(name) \(label)")
                    let result = ADR102TiledExportTests.compare(whole, tiled, bitDepth: bitDepth)
                    if !label.hasPrefix("provider") {
                        #expect(result.differing == 0, "\(name) \(bitDepth)-bit \(label): \(result.differing) samples differ (max \(result.maxCodes) codes)")
                    }
                    rows.append(["recipe": name, "bits": bitDepth, "route": label, "differing": result.differing, "samples": result.samples,
                                 "maxCodes": result.maxCodes, "windows": tiled.windows, "declaredHalo": halo, "blurHalo": blurHalo])
                }
            }
        }
        writeADR144GrainEvidence("engine-tiled-export.json", ["source": "project-made LinearRaw DNG 1100x820", "rows": rows,
                                                               "note": "provider-* rows measured only (C6-3)"])
    }

    @Test("Real public R7 (--s03-corpus): grain v5 30/47/65 16-bit export tiled from the whole-frame surface (512-row bands) equals whole-frame bit for bit",
          .enabled(if: corpusFolder != nil && photoImagingMetallib != nil && photoImagingComputeMetallib != nil))
    func realR7TiledEqualsWhole() async throws {
        let engine = try ADR140Export.engine()
        defer { engine.shutdown() }
        let url = try ADR140Export.r7()
        let values = DevelopValues(exposure: try ExposureValue(hundredths: 20), grain: try Self.grain(30, 47, 65))
        #expect(values.grain.version == 5)
        let whole = try await ADR102TiledExportTests.render(engine, url, values, bitDepth: 16, route: .wholeFrame)
        let tiled = try await ADR102TiledExportTests.render(engine, url, values, bitDepth: 16,
                                                            route: .tiledFromSurface(bandRows: 512, maximumColumns: nil))
        #expect(whole.path == .wholeFrame && tiled.path == .tiled)
        let result = ADR102TiledExportTests.compare(whole, tiled, bitDepth: 16)
        #expect(result.differing == 0, "R7 16-bit bands512: \(result.differing) samples differ (max \(result.maxCodes) codes)")
        writeADR144GrainEvidence("engine-tiled-export-r7.json", ["width": whole.width, "height": whole.height, "differing": result.differing,
                                                                  "samples": result.samples, "windows": tiled.windows,
                                                                  "wholeSeconds": whole.seconds, "tiledSeconds": tiled.seconds])
    }
}
