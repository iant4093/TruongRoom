import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import Metal
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging

/// S06 integration tests on real photos (brief section 6.3; explicit corpus only, NOT RUN otherwise;
/// HEAVY in phase 2): I1 full-size JPEG and 16-bit TIFF of real R7 files (RAW, C-RAW, a portrait) at
/// EV −1, 0 and +0.5 reopen at the oriented size with one ICC and the right depth; I2 the real
/// orientation set exports upright (the export's coarse grid correlates best, of all 8
/// orientations, with ImageIO's own transformed camera preview); I3 DIAG-05's export half: an export
/// rendered right after an Option-diagnostic Develop frame is byte-identical to one without.
/// I4 (enqueue → kill → reconcile on a real catalog) runs in the DurabilityHost (drive_exports.py).
@Suite("S06 real-photo exports (I1–I3; explicit corpus only)", .serialized)
struct S06RealPhotoExportTests {
    static let orientationFolder = ProcessInfo.processInfo.environment["TR_S06_ORIENTATION_REAL"].flatMap {
        $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true)
    }

    static func engine() throws -> DevelopRenderEngine {
        try DevelopRenderEngine(configuration: DevelopRenderEngine.Configuration(kernelLibraryURL: photoImagingMetallib),
                                digester: TestDigester(), diskCache: nil)
    }

    /// Render + encode one export into a temporary file; returns the file and the raster's SHA-256 surrogate.
    static func export(_ engine: DevelopRenderEngine, _ url: URL, ev: Int, format: ExportFormat) async throws -> (URL, Data) {
        let handle = try S04OrientationAndRealPhotoTests.handle(url)
        let inspection = try await engine.inspectForExport(handle)
        let recipe = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: AssetID()), exposure: try ExposureValue(hundredths: ev))
        let file = FileManager.default.temporaryDirectory.appending(path: "s06-i1-\(UUID().uuidString).\(format.fileExtension)")
        let bytes: Data = try await engine.withExportLease { lease -> Data in
            let outcome = try lease.render(ExportRenderRequest(source: handle, inspection: inspection, recipe: recipe, bitDepth: format.defaultBitDepth)) { _ in }
            // ADR-079: a real render picks its provider precision from the output depth.
            #expect(outcome.renderPrecision == .fullFloat, "\(format): ADR-111")
            let sink = MemorySink()
            let encoder: any ImageEncoder = format == .jpeg ? ImageIOJPEGEncoder() : ImageIOTIFF16Encoder()
            _ = try encoder.encode(outcome.raster, metadata: OutputMetadataBuilder().read(sourceAt: url, policy: .copyrightAndCapture, software: "I1"),
                                   settings: ExportSettings(format: format), sink: .consumer(sink), isCancelled: { false })
            return sink.data
        }
        try bytes.write(to: file)
        return (file, bytes)
    }

    @Test("I1: real R7 RAW, C-RAW and a portrait at EV −1, 0, +0.5 as JPEG and TIFF 16: oriented size, one ICC, depth, upright",
          .enabled(if: corpusFolder != nil && photoImagingMetallib != nil))
    func i1RealExports() async throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        let user = S04OrientationAndRealPhotoTests.corpusFiles(["user"]).filter { $0.pathExtension.uppercased() == "CR3" }
        let r7 = S04OrientationAndRealPhotoTests.corpusFiles(["r7"])
        let portrait = (user + r7).first { url in
            guard let handle = try? S04OrientationAndRealPhotoTests.handle(url) else { return false }
            return handle.orientation.swapsAxes
        }
        let files = Array(([user.first, r7.first, portrait] as [URL?]).compactMap { $0 }.prefix(3))
        #expect(files.count >= 2, "R7 files are needed")
        var rows: [[String: Any]] = []
        for url in files {
            let handle = try S04OrientationAndRealPhotoTests.handle(url)
            let oriented = handle.orientation.orientedSize(width: handle.declaredWidth, height: handle.declaredHeight)
            for (ev, format) in [(-100, ExportFormat.jpeg), (0, .tiff), (50, .jpeg), (50, .tiff)] {
                let (file, bytes) = try await Self.export(engine, url, ev: ev, format: format)
                defer { try? FileManager.default.removeItem(at: file) }
                let inspection = try ImageIOOutputInspector().inspect(fileAt: file)
                let failed = inspection.failedCheck(expectedWidth: oriented.width, expectedHeight: oriented.height, settings: ExportSettings(format: format))
                #expect(failed == nil, "\(format) EV \(ev): \(failed ?? "")")
                rows.append(["camera": handle.cameraModel ?? "?", "orientation": handle.orientation.rawValue, "format": format.rawValue, "ev": ev,
                             "bytes": bytes.count, "width": inspection.width, "height": inspection.height, "bits": inspection.bitsPerComponent])
            }
        }
        writeS06Evidence("I1-real-exports.json", ["rows": rows])
    }

    @Test("I2: the real orientation set exports upright (best correlation with ImageIO's transformed camera preview is the identity)",
          .enabled(if: orientationFolder != nil && photoImagingMetallib != nil))
    func i2Orientation() async throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        let folder = try #require(Self.orientationFolder)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { !$0.hasDirectoryPath }
        var rows: [[String: Any]] = []
        for url in files.sorted(by: { $0.path < $1.path }) {
            guard let handle = try? S04OrientationAndRealPhotoTests.handle(url) else { continue }
            let (file, _) = try await Self.export(engine, url, ev: 0, format: .jpeg)
            defer { try? FileManager.default.removeItem(at: file) }
            let exported = try #require(Self.grid(file, transform: false))
            let preview = try #require(Self.grid(url, transform: true))
            var scores: [Int: Double] = [:]
            for candidate in 1...8 { scores[candidate] = Self.correlation(Self.orient(exported, candidate), preview) }
            let best = scores.max { $0.value < $1.value }?.key
            rows.append(["orientation": handle.orientation.rawValue, "best": best ?? 0, "identityScore": scores[1] ?? 0])
            #expect(best == 1, "\(url.lastPathComponent): the export is upright (orientation \(handle.orientation.rawValue))")
        }
        writeS06Evidence("I2-orientation.json", ["rows": rows])
        #expect(!rows.isEmpty)
    }

    @Test("I3 (DIAG-05, export half): an export right after an Option-diagnostic Develop frame is byte-identical to one without",
          .enabled(if: corpusFolder != nil && photoImagingMetallib != nil))
    func i3DiagnosticNeverLeaks() async throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        let url = try #require(S04OrientationAndRealPhotoTests.corpusFiles(["r7"]).first)
        let (first, a) = try await Self.export(engine, url, ev: 30, format: .tiff)
        try? FileManager.default.removeItem(at: first)
        // A Develop frame with the clipping diagnostic active on the same engine and source.
        let handle = try S04OrientationAndRealPhotoTests.handle(url)
        let inspection = try await engine.inspect(handle, decoderSelection: RecipeProviderConfig.providerDefault, priority: .activeFit)
        _ = try await engine.materializeFit(handle, inspection: inspection, priority: .activeFit)
        let request = RenderRequest(
            variantID: VariantID(), generation: 1, source: handle, values: DevelopValues(exposure: try ExposureValue(hundredths: 30)), recipeHash: try SHA256Digest(bytes: [UInt8](repeating: 3, count: 32)),
            quality: .fit, view: ViewTransform(zoom: .fit, center: .center, canvasPixelWidth: 1200, canvasPixelHeight: 800), region: nil,
            diagnostic: .highlightClipping(controlID: "exposure", gestureID: UUID()), display: .sRGBFallback, inputTimestamp: nil
        )
        _ = try await engine.render(request)
        let (second, b) = try await Self.export(engine, url, ev: 30, format: .tiff)
        try? FileManager.default.removeItem(at: second)
        #expect(a == b, "identical encoded bytes: the diagnostic cannot reach an export")
    }

    // MARK: Helpers

    /// A 32×32 luminance grid of an image file (optionally ImageIO-transformed by its orientation).
    static func grid(_ url: URL, transform: Bool) -> [Double]? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 256,
                  kCGImageSourceCreateThumbnailWithTransform: transform,
              ] as CFDictionary)
        else { return nil }
        let size = 32
        var pixels = [UInt8](repeating: 0, count: size * size)
        guard let context = CGContext(data: &pixels, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        return pixels.map(Double.init)
    }

    /// The 32×32 grid under EXIF orientation `orientation` (row-major, top-left origin).
    static func orient(_ grid: [Double], _ orientation: Int) -> [Double] {
        let n = 32
        let o = ExifOrientation(normalizing: orientation)
        var out = [Double](repeating: 0, count: n * n)
        for y in 0..<n {
            for x in 0..<n {
                let source = o.sourcePixel(orientedX: x, orientedY: y, sourceWidth: n, sourceHeight: n)
                out[y * n + x] = grid[source.y * n + source.x]
            }
        }
        return out
    }

    static func correlation(_ a: [Double], _ b: [Double]) -> Double {
        let ma = a.reduce(0, +) / Double(a.count)
        let mb = b.reduce(0, +) / Double(b.count)
        var num = 0.0, da = 0.0, db = 0.0
        for i in a.indices {
            num += (a[i] - ma) * (b[i] - mb)
            da += (a[i] - ma) * (a[i] - ma)
            db += (b[i] - mb) * (b[i] - mb)
        }
        return num / max(1e-9, (da * db).squareRoot())
    }
}
