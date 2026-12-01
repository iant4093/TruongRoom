import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import Metal
import Testing
import PhotoContracts
import PhotoDomain
@_spi(Testing) @testable import PhotoImaging

/// ADR-147 (F2): the duplicated-region check (DH, `TestWork/f1f2-2026-11-24/F2-ACCEPTANCE.md`), reusable by any test that
/// holds an image and, ideally, its reference. An axis is cut into k equal parts of ⌊n/k⌋ lines anchored at 0; for every
/// pair of parts, a line (a row for the x axis, a column for the y axis) counts when the output's two parts are equal sample
/// for sample (the first three channels) while the reference's are not. Without a reference a line counts when the output's
/// two parts are equal and not one constant value. DH passes when nothing counts.
enum DuplicatedRegionCheck {
    struct Finding: Equatable, CustomStringConvertible, Sendable {
        let axis: String
        let parts: Int
        let first: Int
        let second: Int
        let lines: Int
        var description: String { "\(axis)-axis \(parts) parts: part \(first) == part \(second) on \(lines) lines" }
    }

    /// `output` and `reference`: top-down rows of `width × height` pixels, `stride` samples per pixel.
    static func findings<T: Equatable>(_ output: UnsafeBufferPointer<T>, reference: UnsafeBufferPointer<T>?, width: Int, height: Int,
                                       stride: Int, parts: ClosedRange<Int> = 2...4) -> [Finding] {
        precondition(output.count >= width * height * stride && (reference?.count ?? Int.max) >= width * height * stride)
        func sample(_ image: UnsafeBufferPointer<T>, _ x: Int, _ y: Int, _ c: Int) -> T { image[(y * width + x) * stride + c] }
        // Along x: row y, columns [a, a + length) and [b, b + length).
        func rowEqual(_ image: UnsafeBufferPointer<T>, _ y: Int, _ a: Int, _ b: Int, _ length: Int) -> Bool {
            for t in 0..<length { for c in 0..<3 where sample(image, a + t, y, c) != sample(image, b + t, y, c) { return false } }
            return true
        }
        func columnEqual(_ image: UnsafeBufferPointer<T>, _ x: Int, _ a: Int, _ b: Int, _ length: Int) -> Bool {
            for t in 0..<length { for c in 0..<3 where sample(image, x, a + t, c) != sample(image, x, b + t, c) { return false } }
            return true
        }
        func rowConstant(_ y: Int, _ a: Int, _ length: Int) -> Bool {
            for t in 0..<length { for c in 0..<3 where sample(output, a + t, y, c) != sample(output, a, y, c) { return false } }
            return true
        }
        func columnConstant(_ x: Int, _ a: Int, _ length: Int) -> Bool {
            for t in 0..<length { for c in 0..<3 where sample(output, x, a + t, c) != sample(output, x, a, c) { return false } }
            return true
        }
        var result: [Finding] = []
        for k in parts {
            let lengthX = width / k, lengthY = height / k
            for i in 0..<k {
                for j in (i + 1)..<k {
                    if lengthX > 0 {
                        var lines = 0
                        for y in 0..<height where rowEqual(output, y, i * lengthX, j * lengthX, lengthX) {
                            if let reference {
                                if !rowEqual(reference, y, i * lengthX, j * lengthX, lengthX) { lines += 1 }
                            } else if !rowConstant(y, i * lengthX, lengthX) {
                                lines += 1
                            }
                        }
                        if lines > 0 { result.append(Finding(axis: "x", parts: k, first: i, second: j, lines: lines)) }
                    }
                    if lengthY > 0 {
                        var lines = 0
                        for x in 0..<width where columnEqual(output, x, i * lengthY, j * lengthY, lengthY) {
                            if let reference {
                                if !columnEqual(reference, x, i * lengthY, j * lengthY, lengthY) { lines += 1 }
                            } else if !columnConstant(x, i * lengthY, lengthY) {
                                lines += 1
                            }
                        }
                        if lines > 0 { result.append(Finding(axis: "y", parts: k, first: i, second: j, lines: lines)) }
                    }
                }
            }
        }
        return result
    }
}

/// ADR-147 (F2): every render the product makes of a rendered source's full-resolution image is right at sizes where one
/// Core Image task over ADR-129's in-memory bitmap is not (a copied half of the frame on 16-bit sources of about 20 MP and
/// more). Lines: `TestWork/f1f2-2026-11-24/F2-ACCEPTANCE.md` A-F2-1(a) and A-F2-4. Synthetic ramps made here (R by column,
/// G by row, B 0.5, TruongRoom's ProPhoto profile), written to a temporary folder and deleted.
///
/// Cost (M3 Max, Debug): the normal suite runs the 16-bit 6960 × 4640, 4640 × 6960 and 5000 × 4000 ramps; the largest test
/// holds about 2 GB (two float32 surfaces and their shared read-backs). `TR_F2_SWEEP=1` adds the rest of the size set
/// (up to 12000 × 8000, about 6 GB): run it alone under the lab lease.
@Suite("ADR-147 F2: rendered sources render right at every size (GPU)", .serialized)
struct ADR147RenderedStripTests {
    static let renderContext = try! MetalRenderContext(computeLibraryURL: photoImagingComputeMetallib)
    static let provider = ImageIORenderedProvider(renderContext: renderContext)
    static let rawAdapter = SourceProviderRegistry(renderContext: renderContext).raw
    static let sweep = ProcessInfo.processInfo.environment["TR_F2_SWEEP"] == "1"

    enum Kind: String, Sendable { case tiff16, tiff8, png16 }

    struct Ramp: Sendable, CustomStringConvertible {
        let width: Int
        let height: Int
        let kind: Kind
        var description: String { "\(kind.rawValue) \(width)x\(height)" }
        var maximum: Double { kind == .tiff8 ? 255 : 65535 }
        func code(_ index: Int, of count: Int) -> Int { Int(((0.05 + 0.9 * Double(index) / Double(count - 1)) * maximum).rounded()) }
        var blue: Int { Int((0.5 * maximum).rounded()) }
    }

    static let normal = [Ramp(width: 6960, height: 4640, kind: .tiff16), Ramp(width: 4640, height: 6960, kind: .tiff16),
                         Ramp(width: 5000, height: 4000, kind: .tiff16)]
    static let rest = [Ramp(width: 4096, height: 3900, kind: .tiff16), Ramp(width: 4096, height: 4096, kind: .tiff16),
                       Ramp(width: 4200, height: 4200, kind: .tiff16), Ramp(width: 5472, height: 3648, kind: .tiff16),
                       Ramp(width: 12000, height: 8000, kind: .tiff16), Ramp(width: 6960, height: 4640, kind: .tiff8),
                       Ramp(width: 6000, height: 6000, kind: .tiff8), Ramp(width: 10000, height: 7000, kind: .tiff8),
                       Ramp(width: 6960, height: 4640, kind: .png16)]

    // MARK: Files

    static func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "adr147-f2-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Writes `ramp` (no alpha, TruongRoom's ProPhoto profile) and returns its URL; the name is unique per ramp (the test
    /// handle's hash is derived from it).
    static func write(_ ramp: Ramp, in folder: URL) throws -> URL {
        let sixteen = ramp.kind != .tiff8
        let bytesPerSample = sixteen ? 2 : 1
        let bytesPerRow = ramp.width * 3 * bytesPerSample
        let data = UnsafeMutableRawPointer.allocate(byteCount: bytesPerRow * ramp.height, alignment: 64)
        defer { data.deallocate() }
        let red = (0..<ramp.width).map { ramp.code($0, of: ramp.width) }
        let green = (0..<ramp.height).map { ramp.code($0, of: ramp.height) }
        for y in 0..<ramp.height {
            for x in 0..<ramp.width {
                let values = [red[x], green[y], ramp.blue]
                for c in 0..<3 {
                    let offset = y * bytesPerRow + (x * 3 + c) * bytesPerSample
                    if sixteen {
                        data.storeBytes(of: UInt16(values[c]).littleEndian, toByteOffset: offset, as: UInt16.self)
                    } else {
                        data.storeBytes(of: UInt8(values[c]), toByteOffset: offset, as: UInt8.self)
                    }
                }
            }
        }
        let provider = try #require(CGDataProvider(dataInfo: nil, data: data, size: bytesPerRow * ramp.height) { _, _, _ in })
        let space = try #require(CGColorSpace(iccData: ProPhotoGamma18Profile.data as CFData))
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue | (sixteen ? CGBitmapInfo.byteOrder16Little.rawValue : 0))
        let image = try #require(CGImage(width: ramp.width, height: ramp.height, bitsPerComponent: 8 * bytesPerSample, bitsPerPixel: 24 * bytesPerSample,
                                         bytesPerRow: bytesPerRow, space: space, bitmapInfo: info, provider: provider, decode: nil,
                                         shouldInterpolate: false, intent: .defaultIntent))
        let url = folder.appending(path: "adr147-\(ramp.kind.rawValue)-\(ramp.width)x\(ramp.height).\(ramp.kind == .png16 ? "png" : "tif")")
        let type = ramp.kind == .png16 ? "public.png" : "public.tiff"
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, type as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination), "the ramp \(ramp) was written")
        return url
    }

    struct Source {
        let handle: RawSourceHandle
        let config: DecodeConfig
        let hash: SHA256Digest
        /// REF's image: ImageIO's own bitmap (no in-memory copy) through the provider's color management and orientation.
        let reference: CIImage
    }

    static func source(_ url: URL) throws -> Source {
        let handle = try S04OrientationAndRealPhotoTests.handle(url)
        let inspection = provider.inspect(handle)
        #expect(inspection.decodability == .decodable)
        let (config, hash) = S04OrientationAndRealPhotoTests.config(handle, inspection)
        let imageSource = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let header = try #require(RenderedHeaderReader.header(of: imageSource, fileURL: url))
        let bitmap = try #require(CGImageSourceCreateImageAtIndex(imageSource, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary))
        let reference = try provider.workingImage(bitmap, header: header, orientation: handle.orientation)
        return Source(handle: handle, config: config, hash: hash, reference: reference)
    }

    // MARK: GPU read-back

    /// A private float32 RGBA texture copied into a shared buffer (rows of `width × 16` bytes).
    static func readBack(_ texture: any MTLTexture, region: PixelRect? = nil) throws -> any MTLBuffer {
        let rect = region ?? PixelRect(x: 0, y: 0, width: texture.width, height: texture.height)
        let bytesPerPixel = texture.pixelFormat == .rgba32Float ? 16 : 8
        let length = rect.width * rect.height * bytesPerPixel
        let buffer = try #require(renderContext.device.makeBuffer(length: length, options: .storageModeShared))
        let commands = try #require(renderContext.queue.makeCommandBuffer())
        let blit = try #require(commands.makeBlitCommandEncoder())
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: rect.x, y: rect.y, z: 0),
                  sourceSize: MTLSize(width: rect.width, height: rect.height, depth: 1), to: buffer, destinationOffset: 0,
                  destinationBytesPerRow: rect.width * bytesPerPixel, destinationBytesPerImage: length)
        blit.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        return buffer
    }

    static func floats(_ buffer: any MTLBuffer) -> UnsafeBufferPointer<Float> {
        UnsafeBufferPointer(start: buffer.contents().bindMemory(to: Float.self, capacity: buffer.length / 4), count: buffer.length / 4)
    }

    static func halves(_ buffer: any MTLBuffer) -> UnsafeBufferPointer<Float16> {
        UnsafeBufferPointer(start: buffer.contents().bindMemory(to: Float16.self, capacity: buffer.length / 2), count: buffer.length / 2)
    }

    /// REF: `image` in one Core Image task into a float32 surface with a fresh provider context of `precision`'s working format.
    static func referenceSurface(_ image: CIImage, precision: ExportRenderPrecision) throws -> any MTLTexture {
        let texture = try renderContext.makeFloatTexture(width: Int(image.extent.width), height: Int(image.extent.height))
        try renderContext.renderProviderFloat(image, into: texture, context: renderContext.makeEphemeralProviderContext(precision: precision))
        return texture
    }

    /// The largest |a − b| over the RGB samples of two RGBA buffers of the same size.
    static func maximumDifference(_ a: UnsafeBufferPointer<Float>, _ b: UnsafeBufferPointer<Float>) -> Float {
        var worst: Float = 0
        for index in 0..<min(a.count, b.count) where index % 4 != 3 { worst = max(worst, abs(a[index] - b[index])) }
        return worst
    }

    /// REF valid: R non-decreasing along the middle row, G along the middle column.
    static func referenceValid(_ ref: UnsafeBufferPointer<Float>, width: Int, height: Int) -> Bool {
        let row = height / 2, column = width / 2
        for x in 1..<width where ref[(row * width + x) * 4] < ref[(row * width + x - 1) * 4] { return false }
        for y in 1..<height where ref[(y * width + column) * 4 + 1] < ref[((y - 1) * width + column) * 4 + 1] { return false }
        return true
    }

    // MARK: A-F2-1(a): the export's whole-frame provider surface and its tiled windows

    static func checkExportSurface(_ ramp: Ramp, in folder: URL) throws -> String {
        let url = try write(ramp, in: folder)
        defer { try? FileManager.default.removeItem(at: url) }
        let source = try source(url)
        let full = try provider.fullResolutionImage(source.handle, config: source.config)
        #expect(Int(full.extent.width) == ramp.width && Int(full.extent.height) == ramp.height)
        #expect(provider.rendersFullResolutionInStrips && !rawAdapter.rendersFullResolutionInStrips, "rendered: strips; RAW: one task (C6-3)")
        let reference = try referenceSurface(source.reference, precision: .fullFloat)
        defer { _ = reference.setPurgeableState(.empty) }
        let referenceBuffer = try readBack(reference)
        let ref = floats(referenceBuffer)
        guard referenceValid(ref, width: ramp.width, height: ramp.height) else {
            Issue.record("REF is not a valid ramp for \(ramp): NOT RUN"); return "\(ramp): REF invalid (NOT RUN)"
        }
        // The export's whole-frame surface, exactly as `renderForExport` makes it.
        let surface = try renderContext.makeFloatTexture(width: ramp.width, height: ramp.height)
        defer { _ = surface.setPurgeableState(.empty) }
        try autoreleasepool {
            try renderContext.renderProviderFloat(full, into: surface, context: renderContext.makeEphemeralProviderContext(precision: .fullFloat),
                                                  inStrips: provider.rendersFullResolutionInStrips)
        }
        let surfaceBuffer = try readBack(surface)
        let worst = maximumDifference(floats(surfaceBuffer), ref)
        let findings = DuplicatedRegionCheck.findings(floats(surfaceBuffer), reference: ref, width: ramp.width, height: ramp.height, stride: 4)
        #expect(worst == 0, "\(ramp): the export surface differs from REF by \(worst)")
        #expect(findings.isEmpty, "\(ramp): \(findings)")
        // The tiled route's windows: full-width windows of 512 rows plus a 256-row halo, at the top, the middle and the bottom.
        var windowWorst: Float = 0
        if ramp.width <= ExportLimits.maximumDimension {
            for y in [0, max(0, ramp.height / 2 - 512), max(0, ramp.height - 1024)] {
                let window = PixelRect(x: 0, y: y, width: ramp.width, height: min(1024, ramp.height - y))
                let texture = try renderContext.makeFloatTexture(width: window.width, height: window.height)
                defer { _ = texture.setPurgeableState(.empty) }
                try renderContext.renderProviderWindow(full, imageHeight: ramp.height, window: window, into: texture,
                                                       context: renderContext.makeEphemeralProviderContext(precision: .fullFloat),
                                                       inStrips: provider.rendersFullResolutionInStrips)
                let windowBuffer = try readBack(texture)
                let rows = UnsafeBufferPointer(rebasing: ref[(y * ramp.width * 4)..<((y + window.height) * ramp.width * 4)])
                windowWorst = max(windowWorst, maximumDifference(floats(windowBuffer), rows))
            }
            #expect(windowWorst == 0, "\(ramp): a tiled window differs from REF by \(windowWorst)")
        }
        // Canary (recorded, not asserted): one task over the in-memory bitmap, the construct ADR-147 stops using.
        try autoreleasepool {
            try renderContext.renderProviderFloat(full, into: surface, context: renderContext.makeEphemeralProviderContext(precision: .fullFloat))
        }
        let canaryBuffer = try readBack(surface)
        let canary = maximumDifference(floats(canaryBuffer), ref)
        let canaryFindings = DuplicatedRegionCheck.findings(floats(canaryBuffer), reference: ref, width: ramp.width, height: ramp.height, stride: 4,
                                                           parts: 2...2)
        return "\(ramp): export surface max |Δ| \(worst), DH \(findings.isEmpty ? "pass" : "\(findings)"), windows max |Δ| \(windowWorst); "
            + "canary one-task max |Δ| \(canary) \(canaryFindings.isEmpty ? "" : "\(canaryFindings)")"
    }

    @Test("A-F2-1(a): the export's whole-frame surface and tiled windows of 16-bit ramps equal ImageIO's own bitmap, no copied region",
          .enabled(if: photoImagingComputeMetallib != nil))
    func exportSurfaceNormal() throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        var rows: [String] = []
        for ramp in Self.normal { rows.append(try autoreleasepool { try Self.checkExportSurface(ramp, in: folder) }) }
        print("ADR-147 A-F2-1(a)\n" + rows.joined(separator: "\n"))
    }

    @Test("A-F2-1(a) sweep (TR_F2_SWEEP=1): the rest of the size set, 8-bit and PNG included",
          .enabled(if: photoImagingComputeMetallib != nil && sweep))
    func exportSurfaceSweep() throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        var rows: [String] = []
        for ramp in Self.rest { rows.append(try autoreleasepool { try Self.checkExportSurface(ramp, in: folder) }) }
        print("ADR-147 A-F2-1(a) sweep\n" + rows.joined(separator: "\n"))
    }

    // MARK: A-F2-1(a) end to end in the engine: whole-frame and tiled routes, 16-bit ProPhoto rasters

    @Test("A-F2-1(a): the engine's 16-bit ProPhoto export of the 6960 × 4640 ramp, whole-frame and tiled, is the ramp (≤ 8 codes, in place, DH)",
          .enabled(if: photoImagingMetallib != nil && photoImagingComputeMetallib != nil))
    func engineExport() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let ramp = Ramp(width: 6960, height: 4640, kind: .tiff16)
        let url = try Self.write(ramp, in: folder)
        let handle = try S04OrientationAndRealPhotoTests.handle(url)
        let engine = try S19d1RenderedDecodeTests.engine()
        defer { engine.shutdown() }
        let inspection = try await engine.inspectForExport(handle)
        let recipe = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: AssetID(), providerConfig: .rendered()), exposure: try ExposureValue(hundredths: 0))
        let red = (0..<ramp.width).map { ramp.code($0, of: ramp.width) }
        let green = (0..<ramp.height).map { ramp.code($0, of: ramp.height) }
        var rows: [String] = []
        for route in [ExportRouteForTesting.wholeFrame, .tiledFromProvider(bandRows: ExportTiledPath.bandRows, maximumColumns: nil)] {
            engine.setExportRouteForTesting(route)
            let request = ExportRenderRequest(source: handle, inspection: inspection, recipe: recipe, bitDepth: 16, colorEncoding: .prophoto)
            let result: (worst: Int, placement: Int, findings: [DuplicatedRegionCheck.Finding]) = try await engine.withExportLease { lease in
                let raster = try lease.render(request) { _ in }.raster
                #expect(raster.width == ramp.width && raster.height == ramp.height && raster.bitsPerSample == 16)
                let count = raster.width * raster.height * 3
                var samples = [UInt16](repeating: 0, count: count)
                for y in 0..<raster.height {
                    for x in 0..<(raster.width * 3) {
                        let at = y * raster.rowBytes + x * 2
                        samples[y * raster.width * 3 + x] = UInt16(raster.bytes[at]) | UInt16(raster.bytes[at + 1]) << 8
                    }
                }
                var worst = 0
                var columnMedian = [[Int]](repeating: [], count: raster.width)
                for y in 0..<raster.height {
                    for x in 0..<raster.width {
                        let expected = [red[x], green[y], ramp.blue]
                        for c in 0..<3 { worst = max(worst, abs(Int(samples[(y * raster.width + x) * 3 + c]) - expected[c])) }
                        if y % 16 == 0 { columnMedian[x].append(Int(samples[(y * raster.width + x) * 3])) }
                    }
                }
                var placement = 0
                for x in 0..<raster.width {
                    let median = columnMedian[x].sorted()[columnMedian[x].count / 2]
                    let column = (Double(median) / 65535 - 0.05) / 0.9 * Double(raster.width - 1)
                    placement = max(placement, Int(abs(column - Double(x)).rounded(.up)))
                }
                var source = [UInt16](repeating: 0, count: count)
                for y in 0..<raster.height { for x in 0..<raster.width {
                    source[(y * raster.width + x) * 3] = UInt16(red[x]); source[(y * raster.width + x) * 3 + 1] = UInt16(green[y])
                    source[(y * raster.width + x) * 3 + 2] = UInt16(ramp.blue)
                } }
                let findings = samples.withUnsafeBufferPointer { o in source.withUnsafeBufferPointer { r in
                    DuplicatedRegionCheck.findings(o, reference: r, width: raster.width, height: raster.height, stride: 3)
                } }
                return (worst, placement, findings)
            }
            #expect(result.worst <= 8, "\(route): a sample is \(result.worst) 16-bit codes from the ramp")
            #expect(result.placement <= 2, "\(route): a column's median R decodes \(result.placement) columns away")
            #expect(result.findings.isEmpty, "\(route): \(result.findings)")
            rows.append("\(route): max \(result.worst) codes, placement \(result.placement) columns, DH \(result.findings.isEmpty ? "pass" : "\(result.findings)")")
        }
        engine.setExportRouteForTesting(nil)
        print("ADR-147 engine export 16-bit ProPhoto 6960x4640\n" + rows.joined(separator: "\n"))
    }

    // MARK: A-F2-4: Develop full resolution, the native-size fit and the resampled fit

    /// Float16(REF) with the Develop provider context's (half) working format, round to nearest even.
    static func halfReference(_ source: Source) throws -> (any MTLBuffer, [Float16]) {
        let reference = try referenceSurface(source.reference, precision: .halfFloat)
        defer { _ = reference.setPurgeableState(.empty) }
        let buffer = try readBack(reference)
        let ref = floats(buffer)
        return (buffer, ref.map { Float16($0) })
    }

    static func compareHalf(_ texture: any MTLTexture, _ reference: [Float16], ramp: Ramp, label: String) throws -> String {
        let pixels = readTexture(texture)
        var differing = 0
        for index in 0..<pixels.count where index % 4 != 3 && pixels[index].bitPattern != reference[index].bitPattern { differing += 1 }
        let findings = pixels.withUnsafeBufferPointer { o in reference.withUnsafeBufferPointer { r in
            DuplicatedRegionCheck.findings(o, reference: r, width: ramp.width, height: ramp.height, stride: 4)
        } }
        #expect(differing == 0, "\(label) \(ramp): \(differing) samples differ from Float16(REF)")
        #expect(findings.isEmpty, "\(label) \(ramp): \(findings)")
        return "\(label) \(ramp): samples ≠ Float16(REF) \(differing), DH \(findings.isEmpty ? "pass" : "\(findings)")"
    }

    @Test("A-F2-4 (i)/(ii): Develop's full-resolution bands and the native-size fit decode (several 64 MiB strips) equal Float16(REF), no copied region",
          .enabled(if: photoImagingComputeMetallib != nil))
    func developAndNativeFit() throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        var rows: [String] = []
        for ramp in [Ramp(width: 6960, height: 4640, kind: .tiff16), Ramp(width: 4640, height: 6960, kind: .tiff16)] {
            try autoreleasepool {
                let url = try Self.write(ramp, in: folder)
                defer { try? FileManager.default.removeItem(at: url) }
                let source = try Self.source(url)
                let (_, reference) = try Self.halfReference(source)
                let whole = PixelRect(x: 0, y: 0, width: ramp.width, height: ramp.height)
                let lease = try Self.provider.decode(source.handle, config: source.config, configHash: source.hash,
                                                     target: .fullBands(rows: 512, region: whole, visible: whole), isCancelled: { false })
                let surface = try #require(lease as? SurfaceLease)
                rows.append(try Self.compareHalf(surface.texture, reference, ramp: ramp, label: "full-resolution bands"))
            }
        }
        // 4096 × 4096 is below the one-task size (it renders right in one task) but has four full 64 MiB strips.
        for ramp in [Ramp(width: 5000, height: 4000, kind: .tiff16), Ramp(width: 4096, height: 4096, kind: .tiff16)] { try autoreleasepool {
            let url = try Self.write(ramp, in: folder)
            defer { try? FileManager.default.removeItem(at: url) }
            let source = try Self.source(url)
            let (_, reference) = try Self.halfReference(source)
            // The fit2x refinement's long edge (2 × 2560): at least the file's, so the fit is the native-size render.
            let lease = try Self.provider.decodeFit(source.handle, config: source.config, configHash: source.hash, longEdge: 5120)
            #expect(lease.descriptor.width == ramp.width && lease.descriptor.height == ramp.height)
            rows.append(try Self.compareHalf(lease.texture, reference, ramp: ramp, label: "native-size fit (long edge 5120)"))
        } }
        print("ADR-147 A-F2-4\n" + rows.joined(separator: "\n"))
    }

    @Test("A-F2-4 (i): the engine's 100 % / refinement surface (materializeFull, whole image) of the 6960 × 4640 ramp equals Float16(REF)",
          .enabled(if: photoImagingMetallib != nil && photoImagingComputeMetallib != nil))
    func engineDevelopFull() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let ramp = Ramp(width: 6960, height: 4640, kind: .tiff16)
        let url = try Self.write(ramp, in: folder)
        let source = try Self.source(url)
        let (_, reference) = try Self.halfReference(source)
        let engine = try S19d1RenderedDecodeTests.engine()
        defer { engine.shutdown() }
        let inspection = try await engine.inspect(source.handle, decoderSelection: RecipeProviderConfig.providerDefault, priority: .activeFit)
        let whole = PixelRect(x: 0, y: 0, width: ramp.width + 64, height: ramp.height + 64)
        _ = try await engine.materializeFull(source.handle, inspection: inspection, visible: whole, releaseOnFailure: true, waitsForMemory: true)
        let surface = try #require(engine.wholeFullSurface(for: DevelopRenderEngine.fitKey(source.handle, configHash: inspection.configHash)))
        let row = try Self.compareHalf(surface.lease.texture, reference, ramp: ramp, label: "engine materializeFull")
        print("ADR-147 A-F2-4 (i) engine\n" + row)
    }

    @Test("A-F2-4 (iii): the 2560 fit of the 16-bit 6960 × 4640 ramp is monotone along both axes and has no copied region",
          .enabled(if: photoImagingComputeMetallib != nil))
    func resampledFit() throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let ramp = Ramp(width: 6960, height: 4640, kind: .tiff16)
        let url = try Self.write(ramp, in: folder)
        let source = try Self.source(url)
        let lease = try Self.provider.decodeFit(source.handle, config: source.config, configHash: source.hash, longEdge: 2560)
        let width = lease.descriptor.width, height = lease.descriptor.height
        #expect(width == 2560)
        let pixels = readTexture(lease.texture)
        var reversals = 0
        for y in 0..<height {
            for x in 4..<(width - 3) where Float(pixels[(y * width + x) * 4]) + 1e-3 < Float(pixels[(y * width + x - 1) * 4]) { reversals += 1 }
        }
        for x in 0..<width {
            for y in 4..<(height - 3) where Float(pixels[(y * width + x) * 4 + 1]) + 1e-3 < Float(pixels[((y - 1) * width + x) * 4 + 1]) { reversals += 1 }
        }
        let findings = pixels.withUnsafeBufferPointer { DuplicatedRegionCheck.findings($0, reference: nil, width: width, height: height, stride: 4) }
        #expect(reversals == 0, "the fit's ramp reverses on \(reversals) steps")
        #expect(findings.isEmpty, "\(findings)")
        print("ADR-147 A-F2-4 (iii) fit \(width)x\(height): reversals \(reversals), DH-noref \(findings.isEmpty ? "pass" : "\(findings)")")
    }

    // MARK: The check itself

    @Test("DH finds a copied half, third or quarter on either axis and ignores constant lines and differences the reference shares")
    func duplicatedRegionCheck() {
        let width = 12, height = 8
        func image(_ value: (Int, Int, Int) -> Float) -> [Float] {
            var out = [Float](repeating: 0, count: width * height * 4)
            for y in 0..<height { for x in 0..<width { for c in 0..<4 { out[(y * width + x) * 4 + c] = value(x, y, c) } } }
            return out
        }
        let ramp = image { x, y, c in c == 0 ? Float(x) : c == 1 ? Float(y) : 0.5 }
        let leftCopied = image { x, y, c in c == 0 ? Float(x < 6 ? x + 6 : x) : c == 1 ? Float(y) : 0.5 }
        let bottomCopied = image { x, y, c in c == 0 ? Float(x) : c == 1 ? Float(y >= 4 ? y - 4 : y) : 0.5 }
        let thirdCopied = image { x, y, c in c == 0 ? Float(x >= 8 ? x - 8 : x) : c == 1 ? Float(y) : 0.5 }
        let flat = image { _, _, _ in 0.25 }
        func run(_ o: [Float], _ r: [Float]?) -> [DuplicatedRegionCheck.Finding] {
            o.withUnsafeBufferPointer { op in
                if let r { return r.withUnsafeBufferPointer { DuplicatedRegionCheck.findings(op, reference: $0, width: width, height: height, stride: 4) } }
                return DuplicatedRegionCheck.findings(op, reference: nil, width: width, height: height, stride: 4)
            }
        }
        #expect(run(ramp, ramp).isEmpty && run(ramp, nil).isEmpty)
        #expect(run(leftCopied, ramp).contains(.init(axis: "x", parts: 2, first: 0, second: 1, lines: height)))
        #expect(run(bottomCopied, ramp).contains(.init(axis: "y", parts: 2, first: 0, second: 1, lines: width)))
        #expect(run(thirdCopied, ramp).contains(.init(axis: "x", parts: 3, first: 0, second: 2, lines: height)))
        #expect(run(leftCopied, nil).contains(.init(axis: "x", parts: 2, first: 0, second: 1, lines: height)))
        #expect(run(flat, nil).isEmpty, "constant lines are not copies")
        #expect(run(flat, flat).isEmpty, "a copy the reference shares does not count")
    }
}
