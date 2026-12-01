import CoreGraphics
import CoreImage
import Foundation
import Metal
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging

/// ADR-140 packet P3a, the one HEAVY measurement step (report-only, ADR-106): fit and full-resolution decode time and
/// footprint of y₀ and of the scene tap X₀, the one-filter pair route of the plan's mitigation (§11 risk 1) at both
/// sizes with its bit identity, and (for the lab's public R7 file) the full-resolution scene tap against the lab's
/// `decv5` hook grid (plan §7.5).
///
/// Runs only with `TR_ADR140_P3A_MEASURE=1` and `TR_ADR140_P3A_FILE=<one public RAW>` (one file per `swift test`
/// process, so the kernel's lifetime maximum belongs to that file), under the heavy lease; otherwise NOT RUN.
/// Evidence: `TR_ADR140_P3A_EVIDENCE`. `TR_ADR140_P3A_LAB_HOOK=<lab work/v5/vxh_A_hook0>` (without extension) adds the
/// lab-grid comparison; the lab decoded with Color NR 0 (its job's `cnr`), so the comparison's configuration carries
/// the Color noise-reduction override 0.
@Suite("ADR-140 P3a measurement: scene-tap decode time and footprint (heavy; TR_ADR140_P3A_MEASURE)", .serialized)
struct ADR140SceneTapMeasurementTests {
    static let environment = ProcessInfo.processInfo.environment
    static let file = environment["TR_ADR140_P3A_FILE"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
    static let enabled = environment["TR_ADR140_P3A_MEASURE"] == "1" && file != nil && photoImagingComputeMetallib != nil
    static let fitLongEdge = 2560
    static let bandRows = 512

    /// Times `body` and samples the footprint at 4 Hz (S06's sampler) while it runs.
    static func measure<T>(_ name: String, rows: inout [[String: Any]], _ body: () throws -> T) rethrows -> T {
        let before = MetalRenderContext.physicalFootprint()
        let start = Date()
        let (result, peak) = try S06MeasurementTests.sampled(body)
        let seconds = Date().timeIntervalSince(start)
        rows.append(["step": name, "seconds": seconds, "footprintBefore": before, "sampledPeak": peak,
                     "sampledPeakAboveBefore": peak - before, "lifetimeMaximumAfter": RusageFootprintReader().lifetimeMaximumFootprint()])
        return result
    }

    /// True when the two textures hold the same bytes (row by row, no whole-image copy).
    static func identical(_ a: any MTLTexture, _ b: any MTLTexture) -> Bool {
        guard a.width == b.width, a.height == b.height else { return false }
        var ra = [UInt8](repeating: 0, count: a.width * 8), rb = ra
        for y in 0..<a.height {
            let region = MTLRegionMake2D(0, y, a.width, 1)
            ra.withUnsafeMutableBytes { a.getBytes($0.baseAddress!, bytesPerRow: a.width * 8, from: region, mipmapLevel: 0) }
            rb.withUnsafeMutableBytes { b.getBytes($0.baseAddress!, bytesPerRow: b.width * 8, from: region, mipmapLevel: 0) }
            if ra != rb { return false }
        }
        return true
    }

    @Test("P3a measurement on one file: fit and full y₀ / X₀, the one-filter pair at both sizes, the lab hook grid",
          .enabled(if: enabled))
    func measureOneFile() throws {
        let url = try #require(Self.file)
        let baseline = MetalRenderContext.physicalFootprint()
        let p = try #require(try ADR140SceneTapReal.prepare(url), "no scene tap for this file (decoder other than 8)")
        let provider = ADR140SceneTapReal.provider
        var steps: [[String: Any]] = []
        var result: [String: Any] = ["file": url.lastPathComponent, "camera": p.handle.cameraModel ?? "?",
                                     "declared": [p.handle.declaredWidth, p.handle.declaredHeight],
                                     "orientation": p.handle.orientation.rawValue, "decoder": p.config.decoderVersion,
                                     "osRawIdentity": p.config.osRawIdentity, "lensCorrection": p.config.effectiveLensCorrection.enabled,
                                     "processFootprintAtStart": baseline, "fitLongEdge": Self.fitLongEdge, "bandRows": Self.bandRows]

        // Fit: y₀, X₀, then the one-filter pair (spike) and its identity with the separate decodes.
        do {
            let y0: SurfaceLease = try Self.measure("fit y0 (decodeFit)", rows: &steps) {
                try provider.decodeFit(p.handle, config: p.config, configHash: p.hash, longEdge: Self.fitLongEdge)
            }
            let x0Optional: SurfaceLease? = try Self.measure("fit X0 (decodeSceneTapFit)", rows: &steps) {
                try provider.decodeSceneTapFit(p.handle, scene: p.scene, longEdge: Self.fitLongEdge, ephemeralContext: true)
            }
            let x0 = try #require(x0Optional)
            let pair: (render: SurfaceLease, scene: SurfaceLease) = try Self.measure("fit pair (one filter, one context)", rows: &steps) {
                try provider.decodeFitWithSceneTap(p.handle, config: p.config, configHash: p.hash, scene: p.scene, longEdge: Self.fitLongEdge)
            }
            result["fitSize"] = [y0.descriptor.width, y0.descriptor.height]
            result["fitPairBitIdentical"] = ["render": Self.identical(pair.render.texture, y0.texture),
                                             "scene": Self.identical(pair.scene.texture, x0.texture)]
        }

        // Full resolution, banded as Develop's 100 % path (whole image).
        do {
            let full = try provider.fullResolutionImage(p.handle, config: p.config)
            let whole = PixelRect(x: 0, y: 0, width: Int(full.extent.width), height: Int(full.extent.height))
            result["fullSize"] = [whole.width, whole.height]
            let fullY0Optional: SurfaceLease? = try Self.measure("full y0 (decode fullBands)", rows: &steps) {
                try provider.decode(p.handle, config: p.config, configHash: p.hash,
                                    target: .fullBands(rows: Self.bandRows, region: whole, visible: whole), isCancelled: { false }) as? SurfaceLease
            }
            let fullX0Optional: SurfaceLease? = try Self.measure("full X0 (decodeSceneTap fullBands)", rows: &steps) {
                try provider.decodeSceneTap(p.handle, scene: p.scene, target: .fullBands(rows: Self.bandRows, region: whole, visible: whole),
                                            isCancelled: { false })
            }
            let fullY0 = try #require(fullY0Optional), fullX0 = try #require(fullX0Optional)
            // Spike at full size: one configured filter and one short-lived context for both, reconfigured between.
            let fullPair: (render: any MTLTexture, scene: any MTLTexture) = try Self.measure("full pair (one filter, one context)", rows: &steps) {
                try Self.fullPair(p, whole: whole)
            }
            result["fullPairBitIdentical"] = ["render": Self.identical(fullPair.render, fullY0.texture),
                                              "scene": Self.identical(fullPair.scene, fullX0.texture)]
        }

        // Plan §7.5 real-data golden: the full-resolution scene tap's 3 × 3 block means against the lab's hook grid.
        if let lab = Self.environment["TR_ADR140_P3A_LAB_HOOK"], !lab.isEmpty, p.handle.orientation == .up {
            result["labHookGrid"] = try Self.labGrid(url: url, labStem: lab, steps: &steps)
        }
        result["steps"] = steps
        result["processLifetimeMaximum"] = RusageFootprintReader().lifetimeMaximumFootprint()
        result["note"] = "report-only (ADR-106); in-process 4 Hz sampler and the kernel lifetime maximum of this one-file process"
        // Identity is reported here; ADR140SceneTapRealTests asserts it at the fit size.
        ADR140SceneTapReal.writeEvidence("measure-\(url.deletingPathExtension().lastPathComponent).json", result)
    }

    /// The spike's full-size route: one configured filter and one short-lived provider context; y₀ rendered in bands, the
    /// scene-tap controls set on the same filter, X₀ rendered in bands through the same context.
    static func fullPair(_ p: ADR140SceneTapReal.Prepared, whole: PixelRect) throws -> (render: any MTLTexture, scene: any MTLTexture) {
        let provider = ADR140SceneTapReal.provider
        let context = ADR140SceneTapReal.renderContext
        return try autoreleasepool {
            let filter = try provider.configuredFilter(p.handle, config: p.config)
            let ephemeral = context.makeEphemeralProviderContext()
            func renderWhole(_ image: CIImage) throws -> any MTLTexture {
                let texture = try context.makeSurfaceTexture(width: whole.width, height: whole.height)
                for band in CIRAWFilterProvider.bandOrder(region: whole, visible: whole, rows: bandRows) {
                    try context.renderBand(image, imageHeight: whole.height, band: band, region: whole, into: texture, context: ephemeral)
                }
                return texture
            }
            let rendered = try renderWhole(try provider.orientedOutput(filter, orientation: p.handle.orientation, scale: 1))
            provider.applySceneTapControls(filter, scene: p.scene.config)
            let scene = try renderWhole(try provider.orientedOutput(filter, orientation: p.handle.orientation, scale: 1))
            return (rendered, scene)
        }
    }

    /// The lab's grid (`<stem>.hook.bin`: float32 RGB, 3 × 3 block means of the full-resolution hook image, top-down; size
    /// in `<stem>.json`) against the same block means of our full-resolution scene tap with Color NR 0, rendered in
    /// 384-row strips (the lab tool's form).
    ///
    /// The lab tool renders through `CIContext(options: [.cacheIntermediates: false])`, whose default working format is
    /// half float (RGBAh, read back as 2056 on this host; P3a control/context probe, Evidence/2026-11-14-ADR140/p3a). The
    /// plan §7.5 line is therefore judged on our scene tap rendered through **that** context; the float32 rendering is
    /// reported beside it (it differs from the half-format one in about 0.3 % of grid cells, up to 6e-3, through Core
    /// Image's half intermediates inside the provider pipeline, not through the scene tap).
    static func labGrid(url: URL, labStem: String, steps: inout [[String: Any]]) throws -> [String: Any] {
        let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: labStem + ".json"))) as? [String: Any])
        let hookInfo = try #require(json["hook"] as? [String: Any])
        let gw = try #require(hookInfo["width"] as? Int), gh = try #require(hookInfo["height"] as? Int)
        let labData = try Data(contentsOf: URL(fileURLWithPath: labStem + ".hook.bin"))
        #expect(labData.count == gw * gh * 3 * 4)
        let labGrid: [Float] = labData.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        var cnr0 = ProviderOverrides()
        cnr0[.colorNoiseReductionAmount] = 0
        let p = try #require(try ADR140SceneTapReal.prepare(url, overrides: cnr0))
        #expect(p.scene.config.effectiveValue("colorNoiseReductionAmount") == 0)
        let labContext = CIContext(options: [.cacheIntermediates: false])
        let ours: [Float] = try measure("lab grid: full X0, lab context strips + 3x3 means", rows: &steps) {
            try grid3(p, context: labContext, gw: gw, gh: gh)
        }
        let oursFloat: [Float] = try measure("lab grid: full X0, float32 context strips + 3x3 means", rows: &steps) {
            try grid3(p, context: ADR140SceneTapReal.floatContext(), gw: gw, gh: gh)
        }
        let d = ADR140SceneTapReal.difference(ours, labGrid)
        let dFloat = ADR140SceneTapReal.difference(oursFloat, labGrid)
        #expect(d.maxAbs <= 1e-4, "plan §7.5: the scene tap equals the lab's decv5 hook grid at ≤ 1e-4 (max |Δ| \(d.maxAbs))")
        let overFloat = zip(oursFloat, labGrid).filter { abs($0.0 - $0.1) > 1e-4 }.count
        if let dir = environment["TR_ADR140_P3A_EVIDENCE"], !dir.isEmpty {
            try? oursFloat.withUnsafeBufferPointer { Data(buffer: $0) }.write(to: URL(fileURLWithPath: dir).appending(path: "ours-sceneTap-grid3-\(gw)x\(gh).bin"))
            try? ours.withUnsafeBufferPointer { Data(buffer: $0) }.write(to: URL(fileURLWithPath: dir).appending(path: "ours-sceneTap-grid3-labctx-\(gw)x\(gh).bin"))
        }
        return ["labStem": (labStem as NSString).lastPathComponent, "gridSize": [gw, gh], "tolerance": 1e-4,
                "labContextWorkingFormat": labContext.workingFormat.rawValue,
                "labContext": ["maxAbs": d.maxAbs, "meanAbs": d.meanAbs, "p99Abs": d.p99Abs, "maxValue": d.maxValue, "pass": d.maxAbs <= 1e-4],
                "float32Context": ["maxAbs": dFloat.maxAbs, "meanAbs": dFloat.meanAbs, "p99Abs": dFloat.p99Abs, "samplesOverTolerance": overFloat,
                                   "note": "report-only: Core Image half intermediates in the lab's context"],
                "labDecoder": json["decoderVersion"] as? String ?? "?", "colorNoiseReductionOverride": 0]
    }

    /// 3 × 3 block means of the full-resolution scene tap of `p`, rendered in 384-row strips through `context`.
    static func grid3(_ p: ADR140SceneTapReal.Prepared, context: CIContext, gw: Int, gh: Int) throws -> [Float] {
        let image = try ADR140SceneTapReal.provider.fullResolutionImage(p.handle, config: p.scene.config)
        let w = Int(image.extent.width), h = Int(image.extent.height)
        #expect(w / 3 == gw && h / 3 == gh)
        var grid = [Float](repeating: 0, count: gw * gh * 3)
        var r0 = 0
        while r0 < gh {
            let r1 = min(gh, r0 + 128)
            let strip = ADR140SceneTapReal.renderFloat(image, rect: PixelRect(x: 0, y: 3 * r0, width: w, height: 3 * (r1 - r0)), context: context)
            for gy in r0..<r1 {
                for gx in 0..<gw {
                    var s: (Float, Float, Float) = (0, 0, 0)
                    for dy in 0..<3 {
                        for dx in 0..<3 {
                            let i = 3 * ((3 * (gy - r0) + dy) * w + 3 * gx + dx)
                            s.0 += strip[i]; s.1 += strip[i + 1]; s.2 += strip[i + 2]
                        }
                    }
                    let o = 3 * (gy * gw + gx)
                    grid[o] = s.0 / 9; grid[o + 1] = s.1 / 9; grid[o + 2] = s.2 / 9
                }
            }
            r0 = r1
        }
        return grid
    }
}
