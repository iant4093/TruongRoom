import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import Metal
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging

/// Reads a whole RGBA16Float texture back (top-down rows).
func readTexture(_ texture: any MTLTexture) -> [Float16] {
    var out = [Float16](repeating: 0, count: texture.width * texture.height * 4)
    out.withUnsafeMutableBytes { raw in
        texture.getBytes(raw.baseAddress!, bytesPerRow: texture.width * 8,
                         from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
    }
    return out
}

/// Per-cell mean of the red channel, thresholded halfway between the darkest and brightest
/// cell: the landmark mask as rows of "#"/".".
func cellMask(_ pixels: [Float16], width: Int, height: Int, cell: Int) -> [String] {
    let cols = width / cell, rows = height / cell
    var means = [[Float]](repeating: [Float](repeating: 0, count: cols), count: rows)
    for row in 0..<rows {
        for col in 0..<cols {
            var sum: Float = 0
            for y in (row * cell)..<((row + 1) * cell) {
                for x in (col * cell)..<((col + 1) * cell) { sum += Float(pixels[(y * width + x) * 4]) }
            }
            means[row][col] = sum / Float(cell * cell)
        }
    }
    let all = means.flatMap { $0 }
    let threshold = ((all.min() ?? 0) + (all.max() ?? 1)) / 2
    return means.map { row in String(row.map { $0 > threshold ? "#" : "." }) }
}

@Suite("S04 imaging: orientation fixtures (A2), real photos (A1, A4, A5, A7, B5, B6)", .serialized)
struct S04OrientationAndRealPhotoTests {
    static let renderContext = try! MetalRenderContext(computeLibraryURL: photoImagingComputeMetallib)
    static let provider = CIRAWFilterProvider(renderContext: renderContext)
    static let fixtureFolder = repositoryRoot.appending(path: "Tests/Fixtures/orientation", directoryHint: .isDirectory)

    struct Expected: Decodable {
        let storedWidth: Int
        let storedHeight: Int
        let cellSize: Int
        let dark: Double
        let bright: Double
        let stored: [String]
        let oriented: [String: [String]]
    }

    static func expected() throws -> Expected {
        try JSONDecoder().decode(Expected.self, from: Data(contentsOf: fixtureFolder.appending(path: "expected.json")))
    }

    /// Our orientation transform and the upper-left texture convention, end to end, on an
    /// in-memory copy of the stored landmark image (the §7.A2 fallback path; it runs always).
    @Test("A2: our transform + surface render maps the stored landmarks exactly as the EXIF definition, for 1…8")
    func orientationTransform() throws {
        let expected = try Self.expected()
        var rgba: [Float] = []
        for y in 0..<expected.storedHeight {
            let row = Array(expected.stored[y / expected.cellSize])
            for x in 0..<expected.storedWidth {
                let value = Float(row[x / expected.cellSize] == "#" ? expected.bright : expected.dark)
                rgba += [value, value, value, 1]
            }
        }
        // Core Image reads bitmap rows top-down (row 0 is the image's top, as CGImage does).
        let stored = Pixels.image(rgba, width: expected.storedWidth, colorSpace: WorkingSpaces.linearRec2020)
        for orientation in ExifOrientation.allCases {
            let oriented = ImageOrientation.apply(orientation, to: stored)
            let texture = try Self.renderContext.makeSurfaceTexture(width: Int(oriented.extent.width), height: Int(oriented.extent.height))
            try Self.renderContext.renderProvider(oriented, into: texture)
            let mask = cellMask(readTexture(texture), width: texture.width, height: texture.height, cell: expected.cellSize)
            #expect(mask == expected.oriented["\(orientation.rawValue)"], "orientation \(orientation.rawValue):\n\(mask.joined(separator: "\n"))")
        }
    }

    /// The same through CIRAWFilter with the project-made LinearRaw DNGs (provider set to
    /// "up", our transform applied). Whether CIRAWFilter accepts them is Q-D4-19: recorded.
    @Test("A2: the eight LinearRaw DNG fixtures through CIRAWFilter (provider up + our transform)")
    func orientationFixturesThroughProvider() throws {
        let expected = try Self.expected()
        var report: [[String: Any]] = []
        var accepted = 0
        for orientation in ExifOrientation.allCases {
            let url = Self.fixtureFolder.appending(path: "orientation-\(orientation.rawValue).dng")
            let data = try Data(contentsOf: url)
            let byURL = CIRAWFilter(imageURL: url)
            let byData = CIRAWFilter(imageData: data, identifierHint: "com.adobe.raw-image")
            var row: [String: Any] = ["orientation": orientation.rawValue, "acceptedByURL": byURL != nil, "acceptedByDataWithHint": byData != nil]
            if let filter = byURL ?? byData {
                row["providerOrientation"] = Int(filter.orientation.rawValue)
                row["decoders"] = filter.supportedDecoderVersions.map(\.rawValue)
                filter.orientation = .up
                guard let image = try? Self.provider.orientedOutput(filter, orientation: orientation, scale: 1) else {
                    // Q-D4-19 provider gap: the filter opens the fixture but renders nothing.
                    row["providerOutput"] = "empty"
                    report.append(row)
                    continue
                }
                let texture = try Self.renderContext.makeSurfaceTexture(width: Int(image.extent.width), height: Int(image.extent.height))
                try Self.renderContext.renderProvider(image, into: texture)
                let mask = cellMask(readTexture(texture), width: texture.width, height: texture.height, cell: expected.cellSize)
                let matches = mask == expected.oriented["\(orientation.rawValue)"]
                row["matches"] = matches
                #expect(matches, "orientation \(orientation.rawValue):\n\(mask.joined(separator: "\n"))")
                accepted += 1
            }
            report.append(row)
        }
        writeS04Evidence("A2-orientation-fixtures.json", ["cases": report, "providerAccepted": accepted])
        if accepted == 0 {
            // Recorded provider gap (Q-D4-19): the transform itself is covered by the test above.
            print("Q-D4-19: CIRAWFilter accepted none of the LinearRaw DNG fixtures")
        }
    }

    // MARK: Real photos (explicit corpus only; NOT RUN otherwise)

    static func corpusFiles(_ sets: [String]) -> [URL] {
        guard let corpusFolder else { return [] }
        var files: [URL] = []
        for set in sets {
            let folder = corpusFolder.appending(path: set, directoryHint: .isDirectory)
            guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { continue }
            for case let url as URL in enumerator where !url.hasDirectoryPath { files.append(url) }
        }
        return files.sorted { $0.path < $1.path }
    }

    static func handle(_ url: URL) throws -> RawSourceHandle {
        guard case .photo(let metadata) = ImageIOMetadataReader().readMetadata(at: url) else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "not a RAW photo")
        }
        let hash = try SHA256Digest(bytes: [UInt8](Data(url.lastPathComponent.utf8).prefix(32)) + [UInt8](repeating: 0, count: max(0, 32 - url.lastPathComponent.utf8.count)))
        return RawSourceHandle(url: url, sourceHash: hash, orientation: ExifOrientation(normalizing: metadata.orientation),
                               declaredWidth: metadata.width, declaredHeight: metadata.height, cameraModel: metadata.model)
    }

    static func config(_ handle: RawSourceHandle, _ inspection: RawInspection) -> (DecodeConfig, SHA256Digest) {
        let config = DecodeConfig(sourceHash: handle.sourceHash, inspection: inspection, decoderSelection: "providerDefault",
                                  osRawIdentity: OSRawIdentity.current, orientation: handle.orientation.rawValue)
        return (config, try! SHA256Digest(bytes: [UInt8](repeating: 1, count: 32)))
    }

    @Test("A1: a real R7 fit decode has every document 20 descriptor field; alpha is exactly 1", .enabled(if: corpusFolder != nil))
    func realDescriptor() throws {
        let r7 = try #require(Self.corpusFiles(["r7"]).first)
        let handle = try Self.handle(r7)
        let inspection = Self.provider.inspect(handle)
        #expect(inspection.decodability == .decodable)
        let (config, hash) = Self.config(handle, inspection)
        let lease = try Self.provider.decodeFit(handle, config: config, configHash: hash, longEdge: 2560)
        let d = lease.descriptor
        #expect(d.storage == .rgba16Float && d.planeCount == 1 && d.bytesPerRow == d.width * 8)
        #expect(d.primaries == .bt2020 && d.whitePoint == .d65 && d.transfer == .linear && d.range == .extended)
        #expect(d.domain == .providerRenderedLinear && d.alpha == .opaqueOne)
        #expect(d.origin == .upperLeft && d.orientationApplied && d.coordinateSpaceVersion == 1)
        #expect(max(d.width, d.height) == 2560 || max(d.width, d.height) == 2559, "long edge \(d.width)x\(d.height)")
        #expect(abs(d.resolutionScale - Double(max(lease.fullWidth, lease.fullHeight)) / Double(max(d.width, d.height))) < 0.01)
        #expect(d.sourceConfigHash == hash)
        let pixels = readTexture(lease.texture)
        #expect(stride(from: 3, to: pixels.count, by: 4 * 97).allSatisfy { pixels[$0] == 1 }, "opaque alpha")
        writeS04Evidence("A1-descriptor.json", [
            "width": d.width, "height": d.height, "resolutionScale": d.resolutionScale, "decoder": config.decoderVersion,
            "fullWidth": lease.fullWidth, "fullHeight": lease.fullHeight, "osRawIdentity": config.osRawIdentity,
        ])
    }

    @Test("A5 + Q-D4-17: provider native size vs metadata-declared size, and the default decoder, for every corpus file", .enabled(if: corpusFolder != nil))
    func sizesAndDecoders() throws {
        var rows: [[String: Any]] = []
        var mismatches = 0
        var defaultsTo9: [String] = []
        for url in Self.corpusFiles(["user", "r7", "highiso", "portrait"]) {
            guard let handle = try? Self.handle(url) else { continue }
            let inspection = Self.provider.inspect(handle)
            let mismatch = inspection.decodability.isDecodable
                && (inspection.nativeWidth != handle.declaredWidth || inspection.nativeHeight != handle.declaredHeight)
            if mismatch { mismatches += 1 }
            if inspection.defaultDecoderVersion.hasPrefix("9") { defaultsTo9.append(handle.cameraModel ?? "unknown") }
            rows.append([
                "camera": handle.cameraModel ?? "unknown", "declared": [handle.declaredWidth, handle.declaredHeight],
                "native": [inspection.nativeWidth, inspection.nativeHeight], "mismatch": mismatch,
                "defaultDecoder": inspection.defaultDecoderVersion, "offered": inspection.supportedDecoderVersions,
                "decodable": inspection.decodability.isDecodable, "providerOrientation": inspection.providerOrientation,
                "catalogOrientation": handle.orientation.rawValue, "lensCorrectionSupported": inspection.lensCorrection.supported,
                "lensCorrectionEnabled": inspection.lensCorrection.enabled,
            ])
        }
        writeS04Evidence("A5-sizes-and-decoders.json", ["files": rows, "sizeMismatches": mismatches, "defaultsToDecoder9": defaultsTo9])
        #expect(!rows.isEmpty)
        // Q-D4-17 (orchestrator): a body defaulting to decoder 9 stops the slice for a decision.
        #expect(defaultsTo9.isEmpty, "bodies defaulting to decoder 9: \(defaultsTo9) — stop and report (Q-D4-17)")
    }

    /// 64×64 gamma luma of a top-down linear surface.
    static func luma64(_ texture: any MTLTexture) -> [Double] {
        let pixels = readTexture(texture)
        var out = [Double](repeating: 0, count: 64 * 64)
        for gy in 0..<64 {
            for gx in 0..<64 {
                let x = min(texture.width - 1, (gx * texture.width) / 64 + texture.width / 128)
                let y = min(texture.height - 1, (gy * texture.height) / 64 + texture.height / 128)
                let index = (y * texture.width + x) * 4
                let luma = 0.2627 * Double(pixels[index]) + 0.678 * Double(pixels[index + 1]) + 0.0593 * Double(pixels[index + 2])
                out[gy * 64 + gx] = pow(max(0, luma), 1 / 2.2)
            }
        }
        return out
    }

    /// 64×64 luma of an sRGB CGImage (the ImageIO-oriented embedded preview).
    static func luma64(_ image: CGImage) -> [Double] {
        var bytes = [UInt8](repeating: 0, count: 64 * 64)
        let context = CGContext(data: &bytes, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 64,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: 64, height: 64))
        return bytes.map { Double($0) / 255 }
    }

    /// 64×64 box means (each cell averages every pixel whose top-down position falls in it)
    /// of gamma luma: unlike point samples, its cells map onto each other under the eight
    /// dihedral transforms up to a one-pixel boundary, so sensor noise averages out.
    static func boxLuma64(_ texture: any MTLTexture) -> [Double] {
        let pixels = readTexture(texture)
        var sums = [Double](repeating: 0, count: 64 * 64)
        var counts = [Double](repeating: 0, count: 64 * 64)
        for y in 0..<texture.height {
            let gy = min(63, y * 64 / texture.height)
            for x in 0..<texture.width {
                let gx = min(63, x * 64 / texture.width)
                let index = (y * texture.width + x) * 4
                let luma = 0.2627 * Double(pixels[index]) + 0.678 * Double(pixels[index + 1]) + 0.0593 * Double(pixels[index + 2])
                sums[gy * 64 + gx] += pow(max(0, luma), 1 / 2.2)
                counts[gy * 64 + gx] += 1
            }
        }
        return zip(sums, counts).map { $0 / max(1, $1) }
    }

    static func correlation(_ a: [Double], _ b: [Double]) -> Double {
        let ma = a.reduce(0, +) / Double(a.count), mb = b.reduce(0, +) / Double(b.count)
        var num = 0.0, da = 0.0, db = 0.0
        for (x, y) in zip(a, b) { num += (x - ma) * (y - mb); da += (x - ma) * (x - ma); db += (y - mb) * (y - mb) }
        return num / max(1e-12, (da * db).squareRoot())
    }

    @Test("A4: real rotated photos: our oriented render correlates best, of all 8 orientations, with the ImageIO-oriented camera preview", .enabled(if: corpusFolder != nil))
    func realRotatedPhotos() throws {
        var rows: [[String: Any]] = []
        var failures: [String] = []
        for url in Self.corpusFiles(["user", "r7", "highiso", "portrait"]) {
            guard let handle = try? Self.handle(url), handle.orientation != .up else { continue }
            let inspection = Self.provider.inspect(handle)
            guard inspection.decodability.isDecodable, let preview = EmbeddedPreviewReader().embeddedPreview(at: url, maxPixelSize: 512) else { continue }
            let (config, hash) = Self.config(handle, inspection)
            let lease = try Self.provider.decodeFit(handle, config: config, configHash: hash, longEdge: 1024)
            let ours = Self.luma64(lease.texture)
            let reference = Self.luma64(preview)
            // The 8 dihedral variants of our 64×64 grid (identity first).
            let scores = ExifOrientation.allCases.map { variant in
                Self.correlation(variant.orient(ours, width: 64, height: 64).pixels, reference)
            }
            let best = scores.indices.max { scores[$0] < scores[$1] }!
            rows.append(["camera": handle.cameraModel ?? "unknown", "orientation": handle.orientation.rawValue,
                         "aspectOK": (lease.descriptor.width > lease.descriptor.height) == (preview.width > preview.height),
                         "scores": scores, "bestIsIdentity": best == 0])
            if best != 0 || (lease.descriptor.width > lease.descriptor.height) != (preview.width > preview.height) {
                failures.append("\(handle.cameraModel ?? "?") orientation \(handle.orientation.rawValue): best \(best + 1)")
            }
        }
        writeS04Evidence("A4-rotated-photos.json", ["files": rows])
        #expect(!rows.isEmpty, "the corpus has rotated photos (the user's orientation-8 CR3)")
        #expect(failures.isEmpty, "\(failures)")
    }

    @Test("B5 (app-internal half): working values at EV scale by exactly exp2(EV) (ratio within 2^-10)", .enabled(if: corpusFolder != nil))
    func realExposureRatio() throws {
        let r7 = try #require(Self.corpusFiles(["r7"]).first)
        let handle = try Self.handle(r7)
        let inspection = Self.provider.inspect(handle)
        let (config, hash) = Self.config(handle, inspection)
        let lease = try Self.provider.decodeFit(handle, config: config, configHash: hash, longEdge: 2560)
        let base = Self.renderContext.topDownImage(lease.texture)
        let context = S04ExposureAndKernelTests.floatContext
        let points = ViewGeometry.samplePoints
        func means(_ image: CIImage) -> [[Float]] {
            points.map { point in
                let x = Int(point.x * Double(lease.texture.width)), y = Int(point.y * Double(lease.texture.height))
                let rect = CGRect(x: x - 2, y: lease.texture.height - (y + 3), width: 5, height: 5)
                var buffer = [Float](repeating: 0, count: 100)
                buffer.withUnsafeMutableBytes { raw in
                    context.render(image, toBitmap: raw.baseAddress!, rowBytes: 80, bounds: rect, format: .RGBAf, colorSpace: WorkingSpaces.linearRec2020)
                }
                return DevelopRenderEngine.mean(buffer, channels: 3)
            }
        }
        let zero = means(base)
        var rows: [[String: Any]] = []
        for ev in [-2.0, -0.5, 0.37, 1.5] {
            let exposure = try ExposureValue(validating: ev)
            let scaled = means(DevelopGraph.apply(exposure: exposure, to: base))
            var worst = 0.0
            for (a, b) in zip(zero.flatMap { $0 }, scaled.flatMap { $0 }) where a > 1e-3 {
                worst = max(worst, abs(Double(b) / Double(a) / exp2(ev) - 1))
            }
            #expect(worst <= 0x1p-10, "EV \(ev): worst relative ratio error \(worst)")
            rows.append(["ev": ev, "worstRelativeRatioError": worst])
        }
        writeS04Evidence("B5-ratio-internal.json", ["cases": rows])
    }

    @Test("B6: banded (512-row) 100% surfaces versus the whole frame on three R7 files: seams measured (D4-4)", .enabled(if: corpusFolder != nil))
    func bandSeams() throws {
        var rows: [[String: Any]] = []
        for url in Self.corpusFiles(["r7"]).prefix(3) {
            let handle = try Self.handle(url)
            let inspection = Self.provider.inspect(handle)
            let (config, hash) = Self.config(handle, inspection)
            let full = try Self.provider.fullResolutionImage(handle, config: config)
            let width = Int(full.extent.width), height = Int(full.extent.height)
            let whole = try Self.renderContext.makeSurfaceTexture(width: width, height: height)
            try Self.renderContext.renderProvider(full, into: whole)
            let region = PixelRect(x: 0, y: 0, width: width, height: height)
            let banded = try Self.provider.renderBands(full, region: region, visible: region, rows: 512, configHash: hash, isCancelled: { false })
            var maxDiff: Float = 0, maxNearSeam: Float = 0, differing = 0, total = 0
            var y = 0
            while y < height {
                let rowsInSlab = min(512, height - y)
                var a = [Float16](repeating: 0, count: width * rowsInSlab * 4)
                var b = a
                a.withUnsafeMutableBytes { whole.getBytes($0.baseAddress!, bytesPerRow: width * 8, from: MTLRegionMake2D(0, y, width, rowsInSlab), mipmapLevel: 0) }
                b.withUnsafeMutableBytes { banded.texture.getBytes($0.baseAddress!, bytesPerRow: width * 8, from: MTLRegionMake2D(0, y, width, rowsInSlab), mipmapLevel: 0) }
                for row in 0..<rowsInSlab {
                    let global = y + row
                    let nearSeam = global % 512 < 4 || global % 512 >= 508
                    for index in stride(from: row * width * 4, to: (row + 1) * width * 4, by: 1) where index % 4 != 3 {
                        let d = abs(Float(a[index]) - Float(b[index]))
                        total += 1
                        if d > 0 { differing += 1 }
                        maxDiff = max(maxDiff, d)
                        if nearSeam { maxNearSeam = max(maxNearSeam, d) }
                    }
                }
                y += rowsInSlab
            }
            rows.append(["camera": handle.cameraModel ?? "unknown", "width": width, "height": height,
                         "maxAbsDiff": Double(maxDiff), "maxAbsDiffWithin4RowsOfSeam": Double(maxNearSeam),
                         "fractionDiffering": Double(differing) / Double(max(1, total)), "decoder": config.decoderVersion])
        }
        writeS04Evidence("B6-band-seams.json", ["files": rows, "bandRows": 512,
                                                 "note": "declared approximation: banded provider rendering is not bit-identical for CR3 decoder 8 (D4-4)"])
        #expect(rows.count == 3)
    }

    /// Band cancel latency bound (doc 07: ≤ 0.3 s): a cancel waits for at most the band that
    /// is running, so the per-band render time on a typical 100% region (3600×2600 around the
    /// center, 512-row bands as the app uses) bounds it. Measured, not asserted.
    @Test("Band timing: per-band render seconds on a 100% region of three R7 files (cancel latency bound)", .enabled(if: corpusFolder != nil))
    func bandTiming() throws {
        var rows: [[String: Any]] = []
        var all: [Double] = []
        for url in Self.corpusFiles(["r7"]).prefix(3) {
            let handle = try Self.handle(url)
            let inspection = Self.provider.inspect(handle)
            let (config, _) = Self.config(handle, inspection)
            let full = try Self.provider.fullResolutionImage(handle, config: config)
            let width = Int(full.extent.width), height = Int(full.extent.height)
            let region = PixelRect(x: max(0, width / 2 - 1800), y: max(0, height / 2 - 1300), width: min(width, 3600), height: min(height, 2600))
            let texture = try Self.renderContext.makeSurfaceTexture(width: region.width, height: region.height)
            var seconds: [Double] = []
            for band in CIRAWFilterProvider.bandOrder(region: region, visible: region, rows: 512) {
                let start = MetalRenderContext.now()
                try Self.renderContext.renderBand(full, imageHeight: height, band: band, region: region, into: texture)
                seconds.append(MetalRenderContext.now() - start)
            }
            all += seconds
            rows.append(["camera": handle.cameraModel ?? "unknown", "region": [region.width, region.height], "bandSeconds": seconds])
        }
        let sorted = all.sorted()
        writeS04Evidence("band-timing.json", ["files": rows, "maxSeconds": sorted.last ?? -1,
                                              "p95Seconds": sorted.isEmpty ? -1 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))],
                                              "budgetSeconds": 0.3, "note": "measured; the first band of a file includes the decoder's setup"])
        #expect(!all.isEmpty)
    }

    /// Peak footprint added by one fit decode (kernel interval maximum, reset before each
    /// decode), for the largest corpus bodies and an R7, decoded as the app does (sources
    /// above 40 MP through a short-lived context): the basis of the pre-decode admission
    /// estimate. Measured, not asserted. (Exploration, same file set, shared long-lived
    /// context: 1.37 GB held after the D850, 2.27 GB after the R5m2; neither clearCaches,
    /// reclaimResources nor an autorelease pool returned it.)
    @Test("Memory: peak footprint added by a fit decode, largest bodies and an R7", .enabled(if: corpusFolder != nil))
    func fitDecodePeak() throws {
        func intervalMax() -> UInt64 {
            var info = rusage_info_v4()
            let rc = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
            }
            return rc == 0 ? info.ri_interval_max_phys_footprint : 0
        }
        func current() -> UInt64 {
            var info = rusage_info_v4()
            _ = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
            }
            return info.ri_phys_footprint
        }
        var rows: [[String: Any]] = []
        var files = Self.corpusFiles(["user", "r7", "highiso", "portrait"]).compactMap { url -> (URL, RawSourceHandle, RawInspection)? in
            guard let handle = try? Self.handle(url) else { return nil }
            let inspection = Self.provider.inspect(handle)
            guard inspection.decodability.isDecodable else { return nil }
            return (url, handle, inspection)
        }
        files.sort { $0.2.nativeWidth * $0.2.nativeHeight > $1.2.nativeWidth * $1.2.nativeHeight }
        let r7 = files.first { $0.1.cameraModel == "Canon EOS R7" }
        for (url, handle, inspection) in Array(files.prefix(3)) + (r7.map { [$0] } ?? []) {
            _ = url
            let (config, hash) = Self.config(handle, inspection)
            let before = current()
            _ = intervalMax() // resets the interval maximum
            var held: UInt64 = 0
            // As the app decodes it: sources above 40 MP through a short-lived context.
            let large = inspection.nativeWidth * inspection.nativeHeight > 40_000_000
            try autoreleasepool {
                var lease: SurfaceLease? = try Self.provider.decodeFit(handle, config: config, configHash: hash, longEdge: 2560,
                                                                       ephemeralContext: large)
                held = current()
                lease = nil
                _ = lease
            }
            let peak = intervalMax()
            let afterPool = current()
            Self.renderContext.providerContext.clearCaches()
            let afterClear = current()
            rows.append(["camera": handle.cameraModel ?? "unknown", "megapixels": Double(inspection.nativeWidth * inspection.nativeHeight) / 1e6,
                         "footprintBefore": before, "peakDuringDecode": peak, "peakAdded": Int64(peak) - Int64(before),
                         "heldInsidePool": held, "heldAfter": afterPool, "afterClearCaches": afterClear, "ephemeralContext": large, "bytesPerNativePixelAtPeak": Double(Int64(peak) - Int64(before)) / Double(inspection.nativeWidth * inspection.nativeHeight)])
        }
        writeS04Evidence("fit-decode-peak.json", ["files": rows, "tool": "proc_pid_rusage RUSAGE_INFO_V4 ri_interval_max_phys_footprint"])
        #expect(!rows.isEmpty)
    }

    @Test("A7(a): a truncated R7 clone is an explicit unsupported state or a typed decode error, never a black frame", .enabled(if: corpusFolder != nil))
    func truncatedRaw() throws {
        let r7 = try #require(Self.corpusFiles(["r7"]).first)
        let folder = repositoryRoot.appending(path: "TestWork/S04/package-tests/truncated-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let data = try Data(contentsOf: r7)
        let truncated = folder.appending(path: "truncated.CR3")
        try data.prefix(data.count * 6 / 10).write(to: truncated)
        var row: [String: Any] = ["bytes": data.count * 6 / 10]
        let handle = RawSourceHandle(url: truncated, sourceHash: try SHA256Digest(bytes: [UInt8](repeating: 9, count: 32)), orientation: .up,
                                     declaredWidth: 6960, declaredHeight: 4640, cameraModel: "Canon EOS R7")
        let inspection = Self.provider.inspect(handle)
        row["decodability"] = "\(inspection.decodability)"
        if inspection.decodability.isDecodable {
            let (config, hash) = Self.config(handle, inspection)
            do {
                let lease = try Self.provider.decodeFit(handle, config: config, configHash: hash, longEdge: 512)
                let pixels = readTexture(lease.texture)
                let values = stride(from: 0, to: pixels.count, by: 4).map { Double(pixels[$0]) }
                let mean = values.reduce(0, +) / Double(values.count)
                let spread = (values.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(values.count)).squareRoot()
                row["decoded"] = true
                row["mean"] = mean
                row["std"] = spread
                #expect(spread > 1e-3, "a decoded truncated file must not be a flat (black) frame")
            } catch {
                row["decodeError"] = (error as? PhotoError)?.code.rawValue ?? "\(error)"
            }
        }
        writeS04Evidence("A7a-truncated.json", row)
    }

    /// A2 real-provider coverage: eight disposable copies of one real DNG with IFD0
    /// Orientation 1…8 (Tests/Fixtures/orientation/make_real_orientation_copies.py, in
    /// TestWork; never committed). Each copy goes through the import metadata reader (the
    /// catalog orientation), CIRAWFilter with provider orientation "up" and our transform.
    /// Expected landmark mapping: the EXIF definition applied to the orientation-1 render;
    /// of all eight dihedral variants of that reference, the expected one must match best.
    @Test("A2 (real provider): a real DNG with Orientation 1…8 through CIRAWFilter + our transform maps as the EXIF definition",
          .enabled(if: ProcessInfo.processInfo.environment["TR_S04_ORIENTATION_DNGS"] != nil))
    func realProviderOrientations() throws {
        let folder = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["TR_S04_ORIENTATION_DNGS"]), isDirectory: true)
        func decode(_ orientation: Int) throws -> (handle: RawSourceHandle, inspection: RawInspection, lease: SurfaceLease) {
            let handle = try Self.handle(folder.appending(path: "orientation-\(orientation).dng"))
            let inspection = Self.provider.inspect(handle)
            let (config, hash) = Self.config(handle, inspection)
            let lease = try Self.provider.decodeFit(handle, config: config, configHash: hash, longEdge: 1024)
            return (handle, inspection, lease)
        }
        let reference = try decode(1)
        #expect(reference.handle.orientation == .up)
        let referenceGrid = Self.boxLuma64(reference.lease.texture)
        var rows: [[String: Any]] = []
        var failures: [String] = []
        for orientation in 1...8 {
            let result = try decode(orientation)
            let expectedOrientation = try #require(ExifOrientation(rawValue: orientation))
            let ours = Self.boxLuma64(result.lease.texture)
            let scores = ExifOrientation.allCases.map { variant in
                Self.correlation(variant.orient(referenceGrid, width: 64, height: 64).pixels, ours)
            }
            let best = ExifOrientation.allCases[scores.indices.max { scores[$0] < scores[$1] }!]
            let expectedGrid = expectedOrientation.orient(referenceGrid, width: 64, height: 64).pixels
            let meanAbs = zip(expectedGrid, ours).map { abs($0 - $1) }.reduce(0, +) / Double(ours.count)
            let swaps = [5, 6, 7, 8].contains(orientation)
            let sizeOK = swaps
                ? (result.lease.descriptor.width == reference.lease.descriptor.height && result.lease.descriptor.height == reference.lease.descriptor.width)
                : (result.lease.descriptor.width == reference.lease.descriptor.width && result.lease.descriptor.height == reference.lease.descriptor.height)
            rows.append([
                "orientation": orientation, "catalogOrientation": result.handle.orientation.rawValue,
                "providerReportedOrientation": result.inspection.providerOrientation,
                "surface": [result.lease.descriptor.width, result.lease.descriptor.height],
                "bestMatch": best.rawValue, "scores": scores, "meanAbsLumaDiffVsExpected": meanAbs, "sizeOK": sizeOK,
            ])
            if result.handle.orientation != expectedOrientation || best != expectedOrientation || !sizeOK || meanAbs > 0.01 {
                failures.append("orientation \(orientation): catalog \(result.handle.orientation.rawValue), best \(best.rawValue), size \(sizeOK), meanAbs \(meanAbs)")
            }
        }
        let manifest = (try? JSONSerialization.jsonObject(with: Data(contentsOf: folder.appending(path: "manifest.json")))) ?? [:]
        writeS04Evidence("A2-real-provider-orientations.json", ["rows": rows, "copies": manifest, "tolerance": "best of 8 = expected; mean |Δ| of 64×64 box-mean luma^(1/2.2) ≤ 0.01; dimensions swap for 5–8"])
        #expect(failures.isEmpty, "\(failures)")
    }

    @Test("A7(b): genuine Tier C samples (S100V CR2 and the review's SRW/RAF) are an explicit unsupported state", .enabled(if: ProcessInfo.processInfo.environment["TR_S04_TIER_C"] != nil))
    func genuineTierC() throws {
        let given = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["TR_S04_TIER_C"]))
        let urls: [URL]
        if given.hasDirectoryPath || (try? given.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            urls = try FileManager.default.contentsOfDirectory(at: given, includingPropertiesForKeys: nil)
                .filter { ["cr2", "srw", "raf", "dng", "gpr", "nef"].contains($0.pathExtension.lowercased()) }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        } else {
            urls = [given]
        }
        var rows: [[String: Any]] = []
        for url in urls {
            let handle = RawSourceHandle(url: url, sourceHash: try SHA256Digest(bytes: [UInt8](repeating: 3, count: 32)), orientation: .up,
                                         declaredWidth: 4000, declaredHeight: 3000, cameraModel: nil)
            let inspection = Self.provider.inspect(handle)
            let metadata = ImageIOMetadataReader().readMetadata(at: url)
            rows.append(["file": url.lastPathComponent, "decodability": "\(inspection.decodability)", "offered": inspection.supportedDecoderVersions,
                         "listed": inspection.cameraModelListed.map { $0 ? "yes" : "no" } ?? "unknown",
                         "importMetadata": "\(metadata)".prefix(160).description])
            #expect(!inspection.decodability.isDecodable, "\(url.lastPathComponent): \(inspection.decodability)")
        }
        writeS04Evidence("A7b-tier-c.json", ["samples": rows])
        #expect(!rows.isEmpty)
    }
}
