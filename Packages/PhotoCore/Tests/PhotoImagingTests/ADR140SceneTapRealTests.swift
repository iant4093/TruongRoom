import CoreGraphics
import CoreImage
import Foundation
import Metal
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging

/// Captures the image CIRAWFilter hands to its `linearSpaceFilter` (the scene-linear "hook" image of tone v5
/// RUN-REPORT §1; the lab tool `e-tone-v5-2026-11-13/tools/decv5.swift` does the same) and returns it unchanged.
final class ADR140HookCapture: CIFilter {
    @objc dynamic var inputImage: CIImage?
    var captured: CIImage?
    override var outputImage: CIImage? {
        captured = inputImage
        return inputImage
    }
}

/// Shared real-file helpers of the ADR-140 P3a tests (public corpus clones only: `--s03-corpus`; never `~/Pictures`).
enum ADR140SceneTapReal {
    static let renderContext = try! MetalRenderContext(computeLibraryURL: photoImagingComputeMetallib)
    static let provider = CIRAWFilterProvider(renderContext: renderContext)
    static let digester = TestDigester()

    struct Prepared {
        let url: URL
        let handle: RawSourceHandle
        let config: DecodeConfig
        let hash: SHA256Digest
        let scene: SceneTapConfiguration
    }

    /// Inspection, render configuration (provider default decoder, every control at its read-back default plus
    /// `overrides`) and its scene tap. nil when the file has no scene tap (decoder other than 8).
    static func prepare(_ url: URL, overrides: ProviderOverrides = .none) throws -> Prepared? {
        let handle = try S04OrientationAndRealPhotoTests.handle(url)
        let inspection = provider.inspect(handle)
        guard inspection.decodability.isDecodable else { return nil }
        let config = try DecodeConfig(sourceHash: handle.sourceHash, inspection: inspection, decoderSelection: "providerDefault",
                                      osRawIdentity: OSRawIdentity.current, orientation: handle.orientation.rawValue).applying(overrides)
        let hash = digester.sha256(of: try config.encoded())
        guard let scene = SceneTap.configuration(for: config, configHash: hash, digester: digester) else { return nil }
        return Prepared(url: url, handle: handle, config: config, hash: hash, scene: scene)
    }

    /// The oriented hook image of the **render** configuration at `scale` (our orientation transform and floor, as
    /// ``CIRAWFilterProvider/orientedOutput(_:orientation:scale:)``).
    static func orientedHook(_ p: Prepared, scale: Double) throws -> CIImage {
        let filter = try provider.configuredFilter(p.handle, config: p.config)
        let hook = ADR140HookCapture()
        filter.linearSpaceFilter = hook
        filter.scaleFactor = Float(min(1, scale))
        let output = try #require(filter.outputImage)
        _ = output.extent
        let captured = try #require(hook.captured)
        let oriented = ImageOrientation.apply(p.handle.orientation, to: captured)
        let width = oriented.extent.width.rounded(.down), height = oriented.extent.height.rounded(.down)
        return oriented.cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
    }

    /// The oriented scene-tap image at `scale` (the provider's own path for the scene-tap configuration).
    static func sceneImage(_ p: Prepared, scale: Double) throws -> CIImage {
        try provider.orientedOutput(provider.configuredFilter(p.handle, config: p.scene.config), orientation: p.handle.orientation, scale: scale)
    }

    static func fitScale(_ p: Prepared, longEdge: Int) throws -> Double {
        try CIRAWFilterProvider.fitScale(provider.configuredFilter(p.handle, config: p.config), longEdge: longEdge)
    }

    /// RGB float32 of `rect` (top-left origin, in the image's pixel grid) of `image`, rendered through a float32 context
    /// into extended linear Rec.2020 (the lab tool's context and space).
    static func renderFloat(_ image: CIImage, rect: PixelRect, context: CIContext) -> [Float] {
        var rgba = [Float](repeating: 0, count: rect.width * rect.height * 4)
        let bounds = CGRect(x: rect.x, y: Int(image.extent.height) - rect.maxY, width: rect.width, height: rect.height)
        rgba.withUnsafeMutableBytes {
            context.render(image, toBitmap: $0.baseAddress!, rowBytes: rect.width * 16, bounds: bounds, format: .RGBAf, colorSpace: WorkingSpaces.linearRec2020)
        }
        var rgb = [Float](repeating: 0, count: rect.width * rect.height * 3)
        for i in 0..<(rect.width * rect.height) {
            rgb[3 * i] = rgba[4 * i]; rgb[3 * i + 1] = rgba[4 * i + 1]; rgb[3 * i + 2] = rgba[4 * i + 2]
        }
        return rgb
    }

    static func floatContext() -> CIContext {
        CIContext(options: [.workingFormat: CIFormat.RGBAf, .cacheIntermediates: false])
    }

    struct Difference: Codable {
        var maxAbs: Double
        var meanAbs: Double
        var p99Abs: Double
        var samples: Int
        var maxValue: Double
    }

    static func difference(_ a: [Float], _ b: [Float]) -> Difference {
        precondition(a.count == b.count)
        var diffs = [Float](repeating: 0, count: a.count)
        var sum = 0.0, maxAbs: Float = 0, maxValue: Float = 0
        for i in 0..<a.count {
            let d = abs(a[i] - b[i])
            diffs[i] = d.isFinite ? d : .infinity
            sum += Double(diffs[i]); maxAbs = max(maxAbs, diffs[i]); maxValue = max(maxValue, max(a[i], b[i]))
        }
        diffs.sort()
        let p99 = diffs.isEmpty ? 0 : diffs[min(diffs.count - 1, Int(Double(diffs.count) * 0.99))]
        return Difference(maxAbs: Double(maxAbs), meanAbs: sum / Double(max(1, a.count)), p99Abs: Double(p99), samples: a.count,
                          maxValue: Double(maxValue))
    }

    /// Rec.2020 luminance, log2, of an RGBA16Float surface read back (top-down).
    static func logLuminance(_ texture: any MTLTexture) -> [Double] {
        let pixels = readTexture(texture)
        return (0..<(texture.width * texture.height)).map { i in
            let y = 0.2627 * Double(pixels[4 * i]) + 0.6780 * Double(pixels[4 * i + 1]) + 0.0593 * Double(pixels[4 * i + 2])
            return log2(max(y, 1.0 / 65_536))
        }
    }

    /// Pearson correlation of `a` and `b` shifted by (dx, dy) over the central window that stays inside both.
    static func correlation(_ a: [Double], _ b: [Double], width: Int, height: Int, dx: Int, dy: Int, margin: Int) -> Double {
        var sa = 0.0, sb = 0.0, saa = 0.0, sbb = 0.0, sab = 0.0, n = 0.0
        for y in margin..<(height - margin) {
            for x in margin..<(width - margin) {
                let va = a[y * width + x], vb = b[(y + dy) * width + (x + dx)]
                sa += va; sb += vb; saa += va * va; sbb += vb * vb; sab += va * vb; n += 1
            }
        }
        let cov = sab / n - sa / n * sb / n
        return cov / ((saa / n - sa * sa / n / n).squareRoot() * (sbb / n - sb * sb / n / n).squareRoot())
    }

    /// The public files the tests use from the corpus clone: the R7 file of the lab's hook grid (pb-canon_eos_r7_05,
    /// orientation 1), the first R7 file with another orientation, and the first non-Canon decoder-8 body with Apple's
    /// built-in lens correction supported and on (Tier B; registration under the provider's own geometric correction).
    static var files: (landscape: URL?, rotated: URL?, tierB: URL?) {
        let r7 = S04OrientationAndRealPhotoTests.corpusFiles(["r7"])
        let landscape = r7.first { $0.lastPathComponent == "pb-canon_eos_r7_05.cr3" }
        let rotated = r7.first { url in (try? S04OrientationAndRealPhotoTests.handle(url).orientation).map { $0 != .up } ?? false }
        let tierB = S04OrientationAndRealPhotoTests.corpusFiles(["portrait", "highiso"]).first { url in
            guard let handle = try? S04OrientationAndRealPhotoTests.handle(url), handle.cameraModel?.hasPrefix("Canon") == false,
                  handle.declaredWidth * handle.declaredHeight <= 36_000_000 else { return false }
            let inspection = provider.inspect(handle)
            return inspection.decodability.isDecodable && inspection.readBackDecoderVersion == "8"
                && inspection.lensCorrection.supported && inspection.lensCorrection.enabled
        }
        return (landscape, rotated, tierB)
    }

    static func writeEvidence(_ name: String, _ object: Any) {
        guard let dir = ProcessInfo.processInfo.environment["TR_ADR140_P3A_EVIDENCE"], !dir.isEmpty else { return }
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .prettyPrinted]) {
            try? data.write(to: URL(fileURLWithPath: dir).appending(path: name))
        }
    }
}

/// ADR-140 packet P3a on real public files (`--s03-corpus`; otherwise skipped and reported NOT RUN): hook equality
/// (plan §7.5, in-process form), registration of X₀ with y₀, and the one-filter route's identity (the plan's
/// mitigation spike, §11 risk 1).
@Suite("ADR-140 scene tap on real files: hook equality, registration with y₀, one-filter pair", .serialized)
struct ADR140SceneTapRealTests {
    static let enabled = corpusFolder != nil && photoImagingComputeMetallib != nil
    /// The equality line of plan §7.5 (ADR-137.7: a tolerance, not bytes).
    static let hookTolerance = 1e-4
    static let fitLongEdge = 2560

    static func cases() -> [URL] {
        let f = ADR140SceneTapReal.files
        return [f.landscape, f.rotated, f.tierB].compactMap { $0 }
    }

    @Test("Hook equality at the fit scale: X₀ equals the oriented linearSpaceFilter input of y₀'s own decode (≤ 1e-4)",
          .enabled(if: enabled))
    func hookEqualityFit() throws {
        let f = ADR140SceneTapReal.files
        let files = [f.landscape, f.rotated, f.tierB].compactMap { $0 }
        #expect(files.count == 3, "the corpus clone lacks one of the three P3a files: \(files.map(\.lastPathComponent))")
        var rows: [[String: Any]] = []
        for url in files {
            let p = try #require(try ADR140SceneTapReal.prepare(url), "no scene tap for \(url.lastPathComponent)")
            let scale = try ADR140SceneTapReal.fitScale(p, longEdge: Self.fitLongEdge)
            let hook = try ADR140SceneTapReal.orientedHook(p, scale: scale)
            let scene = try ADR140SceneTapReal.sceneImage(p, scale: scale)
            #expect(hook.extent == scene.extent, "\(url.lastPathComponent): hook \(hook.extent) scene \(scene.extent)")
            let rect = PixelRect(x: 0, y: 0, width: Int(scene.extent.width), height: Int(scene.extent.height))
            let context = ADR140SceneTapReal.floatContext()
            let d = ADR140SceneTapReal.difference(ADR140SceneTapReal.renderFloat(hook, rect: rect, context: context),
                                                  ADR140SceneTapReal.renderFloat(scene, rect: rect, context: context))
            // Plan §7.5 is a Canon R7 line; another body (Apple's own lens correction on) is reported.
            let isR7 = p.handle.cameraModel == "Canon EOS R7"
            if isR7 { #expect(d.maxAbs <= Self.hookTolerance, "\(url.lastPathComponent): max |Δ| \(d.maxAbs)") }
            #expect(d.maxValue > 1.0 || url != f.landscape, "the scene tap is unclipped (sensor clip above 1)")
            rows.append(["file": url.lastPathComponent, "orientation": p.handle.orientation.rawValue, "scale": scale,
                         "width": rect.width, "height": rect.height, "maxAbs": d.maxAbs, "meanAbs": d.meanAbs, "p99Abs": d.p99Abs,
                         "maxValue": d.maxValue, "camera": p.handle.cameraModel ?? "?",
                         "lensCorrection": p.config.effectiveLensCorrection.enabled, "asserted": isR7])
        }
        ADR140SceneTapReal.writeEvidence("hook-equality-fit.json", ["tolerance": Self.hookTolerance, "rows": rows])
    }

    @Test("Hook equality at full resolution on a 512 × 512 region of each file (≤ 1e-4)", .enabled(if: enabled))
    func hookEqualityFullRegion() throws {
        var rows: [[String: Any]] = []
        for url in Self.cases() {
            let p = try #require(try ADR140SceneTapReal.prepare(url))
            let hook = try ADR140SceneTapReal.orientedHook(p, scale: 1)
            let scene = try ADR140SceneTapReal.sceneImage(p, scale: 1)
            #expect(hook.extent == scene.extent)
            let w = Int(scene.extent.width), h = Int(scene.extent.height)
            let rect = PixelRect(x: w / 2 - 256, y: h / 3 - 256, width: 512, height: 512)
            let context = ADR140SceneTapReal.floatContext()
            let d = ADR140SceneTapReal.difference(ADR140SceneTapReal.renderFloat(hook, rect: rect, context: context),
                                                  ADR140SceneTapReal.renderFloat(scene, rect: rect, context: context))
            if p.handle.cameraModel == "Canon EOS R7" { #expect(d.maxAbs <= Self.hookTolerance, "\(url.lastPathComponent): max |Δ| \(d.maxAbs)") }
            rows.append(["file": url.lastPathComponent, "camera": p.handle.cameraModel ?? "?", "region": [rect.x, rect.y, rect.width, rect.height], "maxAbs": d.maxAbs,
                         "meanAbs": d.meanAbs, "p99Abs": d.p99Abs, "maxValue": d.maxValue])
        }
        ADR140SceneTapReal.writeEvidence("hook-equality-full-region.json", ["tolerance": Self.hookTolerance, "rows": rows])
    }

    @Test("Registration: X₀'s fit surface has y₀'s size, scale and full size, and their log-luminance correlates best at zero shift",
          .enabled(if: enabled))
    func registration() throws {
        var rows: [[String: Any]] = []
        for url in Self.cases() {
            let p = try #require(try ADR140SceneTapReal.prepare(url))
            let provider = ADR140SceneTapReal.provider
            let y0 = try provider.decodeFit(p.handle, config: p.config, configHash: p.hash, longEdge: 1024)
            let x0 = try #require(try provider.decodeSceneTapFit(p.handle, scene: p.scene, longEdge: 1024, ephemeralContext: true))
            let a = y0.descriptor, b = x0.descriptor
            #expect(a.width == b.width && a.height == b.height && a.resolutionScale == b.resolutionScale
                && y0.fullWidth == x0.fullWidth && y0.fullHeight == x0.fullHeight && a.regionOriginX == b.regionOriginX
                && a.regionOriginY == b.regionOriginY && a.orientationApplied && b.orientationApplied)
            #expect(b.sourceConfigHash == p.scene.hash && a.sourceConfigHash == p.hash && b.storageOwner == SceneTap.storageOwner)
            #expect(a.domain == .providerRenderedLinear && b.domain == .providerSceneLinear)
            #expect(a.storage == b.storage && a.primaries == b.primaries && a.transfer == b.transfer && a.range == b.range
                && a.origin == b.origin && a.coordinateSpaceVersion == b.coordinateSpaceVersion)
            let la = ADR140SceneTapReal.logLuminance(y0.texture), lb = ADR140SceneTapReal.logLuminance(x0.texture)
            var best = (dx: 99, dy: 99, r: -2.0)
            var grid: [[Double]] = []
            for dy in -2...2 {
                var row: [Double] = []
                for dx in -2...2 {
                    let r = ADR140SceneTapReal.correlation(la, lb, width: a.width, height: a.height, dx: dx, dy: dy, margin: 8)
                    row.append(r)
                    if r > best.r { best = (dx, dy, r) }
                }
                grid.append(row)
            }
            #expect(best.dx == 0 && best.dy == 0, "\(url.lastPathComponent): best shift (\(best.dx), \(best.dy))")
            // The surfaces are not equal: X₀ is the unboosted scene, y₀ Apple's rendering (a real second output).
            #expect(grid[2][2] < 0.99999)
            rows.append(["file": url.lastPathComponent, "orientation": p.handle.orientation.rawValue, "width": a.width, "height": a.height,
                         "resolutionScale": a.resolutionScale, "correlation5x5": grid, "zeroShift": grid[2][2]])
        }
        ADR140SceneTapReal.writeEvidence("registration.json", ["rows": rows])
    }

    @Test("One-filter pair (spike): y₀ and X₀ from one configured filter equal the separate decodes bit for bit",
          .enabled(if: enabled))
    func oneFilterPairIdentity() throws {
        var rows: [[String: Any]] = []
        for url in Self.cases() {
            let p = try #require(try ADR140SceneTapReal.prepare(url))
            let provider = ADR140SceneTapReal.provider
            let y0 = try provider.decodeFit(p.handle, config: p.config, configHash: p.hash, longEdge: Self.fitLongEdge)
            let x0 = try #require(try provider.decodeSceneTapFit(p.handle, scene: p.scene, longEdge: Self.fitLongEdge, ephemeralContext: true))
            let pair = try provider.decodeFitWithSceneTap(p.handle, config: p.config, configHash: p.hash, scene: p.scene, longEdge: Self.fitLongEdge)
            #expect(pair.render.descriptor == y0.descriptor && pair.scene.descriptor == x0.descriptor)
            let renderEqual = readTexture(pair.render.texture) == readTexture(y0.texture)
            let sceneEqual = readTexture(pair.scene.texture) == readTexture(x0.texture)
            #expect(renderEqual && sceneEqual, "\(url.lastPathComponent): render \(renderEqual) scene \(sceneEqual)")
            rows.append(["file": url.lastPathComponent, "renderBitIdentical": renderEqual, "sceneBitIdentical": sceneEqual])
        }
        ADR140SceneTapReal.writeEvidence("one-filter-identity.json", ["rows": rows])
    }

    @Test("Full resolution: X₀'s bands carry the scene-tap hash, owner and region; the full X₀ image has y₀'s extent",
          .enabled(if: enabled))
    func fullBandsRegion() throws {
        let url = try #require(ADR140SceneTapReal.files.landscape)
        let p = try #require(try ADR140SceneTapReal.prepare(url))
        let provider = ADR140SceneTapReal.provider
        let full = try provider.fullResolutionImage(p.handle, config: p.scene.config)
        let region = PixelRect(x: Int(full.extent.width) / 2, y: 1024, width: 768, height: 640)
        let lease = try #require(try provider.decodeSceneTap(p.handle, scene: p.scene,
                                                             target: .fullBands(rows: 256, region: region, visible: region), isCancelled: { false }))
        #expect(lease.descriptor.regionOriginX == region.x && lease.descriptor.regionOriginY == region.y
            && lease.descriptor.sourceConfigHash == p.scene.hash && lease.descriptor.storageOwner == SceneTap.storageOwner
            && lease.descriptor.domain == .providerSceneLinear)
        let image = try #require(try provider.sceneTapFullResolutionImage(p.handle, scene: p.scene))
        #expect(image.extent == full.extent)
        #expect(try provider.fullResolutionImage(p.handle, config: p.config).extent == full.extent)
    }
}
