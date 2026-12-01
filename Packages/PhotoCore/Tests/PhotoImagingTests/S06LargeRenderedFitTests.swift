import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import Metal
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging

/// ADR-129 (S06 ADR102-RU2-develop): the settled fit of a rendered file with a side above the Metal
/// texture limit (16,384) is OP-RESIZE-1 on the CPU, banded and parallel, and equals
/// ``ResampleReference`` bit for bit. The 240 MP S06 TIFF's fit never arrived in 903 s (B1-J lease
/// 12); these tests generate their own 16-bit ProPhoto RGB TIFFs in a temporary folder and delete them.
@Suite("S06 ADR-129: the fit of a rendered file wider than 16,384 px (GPU)", .serialized)
struct S06LargeRenderedFitTests {
    static let renderContext = try! MetalRenderContext(computeLibraryURL: photoImagingComputeMetallib)
    static let provider = ImageIORenderedProvider(renderContext: renderContext)

    /// A 16-bit ProPhoto RGB TIFF (no alpha) of `width × height`: a smooth gradient with a
    /// deterministic hash texture, so every tap of the resampler sees distinct values.
    static func writeTIFF(width: Int, height: Int, to url: URL) throws {
        let bytesPerRow = width * 6
        let data = UnsafeMutableRawPointer.allocate(byteCount: bytesPerRow * height, alignment: 64)
        defer { data.deallocate() }
        let address = Int(bitPattern: data.bindMemory(to: UInt16.self, capacity: width * height * 3))
        DispatchQueue.concurrentPerform(iterations: 32) { part in
            let samples = UnsafeMutablePointer<UInt16>(bitPattern: address)!
            let rows = (height + 31) / 32
            for y in (part * rows)..<min(height, (part + 1) * rows) {
                let row = samples + y * width * 3
                for x in 0..<width {
                    var hash = UInt32(truncatingIfNeeded: x &* 73_856_093) ^ UInt32(truncatingIfNeeded: y &* 19_349_663)
                    hash = (hash ^ (hash >> 13)) &* 0x5BD1_E995
                    let base = UInt32(x * 40_000 / width + y * 20_000 / height)
                    row[x * 3] = UInt16(truncatingIfNeeded: base + (hash & 0x0FFF))
                    row[x * 3 + 1] = UInt16(truncatingIfNeeded: base / 2 + ((hash >> 12) & 0x1FFF))
                    row[x * 3 + 2] = UInt16(truncatingIfNeeded: 60_000 - base + ((hash >> 20) & 0x0FFF))
                }
            }
        }
        let provider = try #require(CGDataProvider(dataInfo: nil, data: data, size: bytesPerRow * height) { _, _, _ in })
        let space = try #require(CGColorSpace(name: CGColorSpace.rommrgb))
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
        let image = try #require(CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 48, bytesPerRow: bytesPerRow,
                                         space: space, bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: false,
                                         intent: .defaultIntent))
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.tiff" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination), "the synthetic TIFF was written")
    }

    static func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "s06-large-fit-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Samples the process's physical footprint every 20 ms while `body` runs; returns its peak.
    static func peakFootprint<T>(_ body: () throws -> T) rethrows -> (T, Int) {
        let peak = Protected(MetalRenderContext.physicalFootprint())
        let running = Protected(true)
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            while running.withLock({ $0 }) {
                let now = MetalRenderContext.physicalFootprint()
                peak.withLock { $0 = max($0, now) }
                Thread.sleep(forTimeInterval: 0.02)
            }
            done.signal()
        }
        defer { running.withLock { $0 = false }; done.wait() }
        let result = try body()
        let now = MetalRenderContext.physicalFootprint()
        peak.withLock { $0 = max($0, now) }
        return (result, peak.withLock { $0 })
    }

    static func seconds(since start: ContinuousClock.Instant) -> Double {
        let elapsed = ContinuousClock.now - start
        return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) * 1e-18
    }

    /// The oriented full-resolution image as float32 linear Rec.2020 rows, top-down: the same
    /// bands, context and format as the fit's CPU resample reads (the reference's input).
    static func floatRows(_ image: CIImage) -> [Float] {
        let width = Int(image.extent.width), height = Int(image.extent.height)
        let context = renderContext.makeEphemeralProviderContext(precision: .fullFloat)
        var pixels = [Float](repeating: 0, count: width * height * 4)
        var row = 0
        while row < height {
            let rows = min(ImageIORenderedProvider.fitBandRows, height - row)
            pixels.withUnsafeMutableBytes { raw in
                context.render(image, toBitmap: raw.baseAddress! + row * width * 16, rowBytes: width * 16,
                               bounds: CGRect(x: 0, y: height - row - rows, width: width, height: rows), format: .RGBAf,
                               colorSpace: WorkingSpaces.linearRec2020)
            }
            row += rows
        }
        return pixels
    }

    /// The working image of ImageIO's own bitmap of `url` (its first image, as ImageIO hands it back), without
    /// ``ImageIORenderedProvider/decodedInMemory(_:)``: the input the provider used before ADR-129.
    static func imageIOImage(_ url: URL, orientation: ExifOrientation) throws -> CIImage {
        let source = try #require(RenderedHeaderReader.makeSource(url))
        let header = try #require(RenderedHeaderReader.header(of: source, fileURL: url))
        let bitmap = try #require(CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary))
        return try provider.workingImage(bitmap, header: header, orientation: orientation)
    }

    static func fitSize(width: Int, height: Int, longEdge: Int) -> (Int, Int) {
        width >= height
            ? (longEdge, max(1, Int((Double(height) * Double(longEdge) / Double(width)).rounded())))
            : (max(1, Int((Double(width) * Double(longEdge) / Double(height)).rounded())), longEdge)
    }

    @Test("ADR-129: a 17,000 × 2,000 16-bit TIFF's fit (2,560) arrives within the 120 s hang guard and equals ResampleReference bit for bit",
          .enabled(if: photoImagingMetallib != nil))
    func largeFitArrivesAndEqualsReference() throws {
        let (sourceWidth, sourceHeight, longEdge) = (17_000, 2_000, 2_560)
        let folder = try Self.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "large-\(sourceWidth)x\(sourceHeight).tif")
        try Self.writeTIFF(width: sourceWidth, height: sourceHeight, to: url)
        let handle = try S04OrientationAndRealPhotoTests.handle(url)
        let inspection = Self.provider.inspect(handle)
        #expect(inspection.decodability == .decodable && inspection.nativeWidth == sourceWidth)
        let (config, hash) = S04OrientationAndRealPhotoTests.config(handle, inspection)

        // (a) The fit, end to end (decode, float bands, both passes, the half-float surface), timed.
        let baseline = MetalRenderContext.physicalFootprint()
        let start = ContinuousClock.now
        let (lease, peak) = try Self.peakFootprint {
            try Self.provider.decodeFit(handle, config: config, configHash: hash, longEdge: longEdge)
        }
        let fitSeconds = Self.seconds(since: start)
        let (width, height) = Self.fitSize(width: sourceWidth, height: sourceHeight, longEdge: longEdge)
        print("ADR-129 large fit \(sourceWidth)x\(sourceHeight) -> \(lease.descriptor.width)x\(lease.descriptor.height): "
              + "\(String(format: "%.2f", fitSeconds)) s, peak footprint \(peak >> 20) MiB (baseline \(baseline >> 20) MiB)")
        #expect(lease.descriptor.width == width && lease.descriptor.height == height)
        #expect(fitSeconds < 120, "hang guard: the fit took \(fitSeconds) s")
        #expect(peak - baseline < ExportLimits.editingMemoryBudgetBytes, "peak footprint growth \(peak - baseline) bytes")
        let surface = readTexture(lease.texture)

        // (b) The reference: ImageIO's own bitmap (as decoded before ADR-129) in the same float32 bands, resampled whole by
        // ResampleReference.
        let image = try Self.imageIOImage(url, orientation: handle.orientation)
        let reference = ResampleReference.resize(FloatImage(width: sourceWidth, height: sourceHeight, channels: 4, samples: Self.floatRows(image)),
                                                 to: OutputPixelSize(width: width, height: height))
        var mismatches = 0
        var worst: Float = 0
        for index in surface.indices {
            let expected: Float16 = index % 4 == 3 ? 1 : Float16(reference.samples[index])
            if surface[index] != expected {
                mismatches += 1
                worst = max(worst, abs(Float(surface[index]) - Float(expected)))
            }
        }
        print("ADR-129 large fit parity against ResampleReference: \(mismatches) of \(surface.count) half-float samples differ (worst \(worst))")
        #expect(mismatches == 0, "the fit surface equals Float16(ResampleReference) exactly; worst \(worst)")
    }

    @Test("ADR-129: the provider's full-resolution image renders exactly ImageIO's own bitmap (float32, every decodable fixture; TIFF and PNG through the in-memory decode)",
          .enabled(if: photoImagingMetallib != nil))
    func inMemoryDecodeEqualsImageIO() throws {
        var compared = 0, inMemory = 0
        var excluded: [String] = []
        for (name, _) in RenderedFixtures.decodable {
            let url = RenderedFixtures.url(name)
            let handle = try S19d1RenderedDecodeTests.handle(name)
            let (config, _) = S04OrientationAndRealPhotoTests.config(handle, Self.provider.inspect(handle))
            let ours = Self.floatRows(try Self.provider.fullResolutionImage(handle, config: config))
            let imageIO = Self.floatRows(try Self.imageIOImage(url, orientation: handle.orientation))
            #expect(ours.count == imageIO.count && ours == imageIO, "\(name): \(zip(ours, imageIO).filter { $0 != $1 }.count) samples differ")
            compared += 1
            let source = try #require(RenderedHeaderReader.makeSource(url))
            let header = try #require(RenderedHeaderReader.header(of: source, fileURL: url))
            if ImageIORenderedProvider.decodesInMemory(header.format) {
                inMemory += 1
            } else {
                // Why JPEG and HEIF keep ImageIO's bitmap: the in-memory bytes would render differently.
                let bitmap = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
                let copied = Self.floatRows(try Self.provider.workingImage(ImageIORenderedProvider.decodedInMemory(bitmap), header: header,
                                                                            orientation: handle.orientation))
                let worst = zip(copied, imageIO).map { abs($0 - $1) }.max() ?? 0
                excluded.append("\(name) (\(header.format.rawValue)): \(zip(copied, imageIO).filter { $0 != $1 }.count) samples would differ, worst \(worst)")
            }
        }
        print("ADR-129 full-resolution image equals ImageIO's bitmap on \(compared) fixtures (\(inMemory) decoded in memory); kept as ImageIO's bitmap:\n"
              + excluded.joined(separator: "\n"))
        #expect(compared >= 20 && inMemory >= 10)
    }

    /// The measurement behind ADR-129's diagnosis: where the time of a large rendered fit goes
    /// (decode, Core Image float bands, horizontal pass, vertical pass). Report only; enabled by
    /// `TR_S06_FIT_MEASURE=<width>x<height>` (the S06 file is 19008x12672).
    @Test("ADR-129 measurement: the phases of a large rendered fit (report only)",
          .enabled(if: photoImagingMetallib != nil && ProcessInfo.processInfo.environment["TR_S06_FIT_MEASURE"] != nil))
    func measurePhases() throws {
        let size = try #require(ProcessInfo.processInfo.environment["TR_S06_FIT_MEASURE"]).split(separator: "x").compactMap { Int($0) }
        let (sourceWidth, sourceHeight, longEdge) = (size[0], size[1], 2_560)
        let folder = try Self.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "measure-\(sourceWidth)x\(sourceHeight).tif")
        var clock = ContinuousClock.now
        try Self.writeTIFF(width: sourceWidth, height: sourceHeight, to: url)
        print("ADR-129 measure: wrote \(sourceWidth)x\(sourceHeight) 16-bit TIFF in \(String(format: "%.1f", Self.seconds(since: clock))) s")
        let handle = try S04OrientationAndRealPhotoTests.handle(url)
        let (config, hash) = S04OrientationAndRealPhotoTests.config(handle, Self.provider.inspect(handle))
        let (width, height) = Self.fitSize(width: sourceWidth, height: sourceHeight, longEdge: longEdge)

        let baseline = MetalRenderContext.physicalFootprint()
        clock = ContinuousClock.now
        let (_, peak) = try Self.peakFootprint {
            try Self.provider.decodeFit(handle, config: config, configHash: hash, longEdge: longEdge)
        }
        print("ADR-129 measure \(sourceWidth)x\(sourceHeight): decodeFit end to end \(String(format: "%.2f", Self.seconds(since: clock))) s, "
              + "peak footprint \(peak >> 20) MiB (baseline \(baseline >> 20) MiB)")
        #expect(peak - baseline < ExportLimits.editingMemoryBudgetBytes, "peak footprint growth \(peak - baseline) bytes")

        clock = ContinuousClock.now
        var image: CIImage? = try Self.provider.fullResolutionImage(handle, config: config)
        let decode = Self.seconds(since: clock)
        let context = Self.renderContext.makeEphemeralProviderContext(precision: .fullFloat)
        let bandRows = ImageIORenderedProvider.fitBandRows
        var scratch = [Float](repeating: 0, count: sourceWidth * bandRows * 4)
        let axis = ViewResampleAxis(inputSize: sourceWidth, outputSize: width)
        var middle = [Float](repeating: 0, count: width * bandRows * 4)
        var stream = ViewResampleStream(sourceWidth: sourceWidth, sourceHeight: sourceHeight, width: width, height: height)
        var (render, horizontal, append) = (0.0, 0.0, 0.0)
        var row = 0
        var firstBand = ""
        while row < sourceHeight, let full = image {
            let rows = min(bandRows, sourceHeight - row)
            clock = ContinuousClock.now
            scratch.withUnsafeMutableBytes { raw in
                context.render(full, toBitmap: raw.baseAddress!, rowBytes: sourceWidth * 16,
                               bounds: CGRect(x: 0, y: sourceHeight - row - rows, width: sourceWidth, height: rows), format: .RGBAf,
                               colorSpace: WorkingSpaces.linearRec2020)
            }
            render += Self.seconds(since: clock)
            clock = ContinuousClock.now
            scratch.withUnsafeBufferPointer { source in
                middle.withUnsafeMutableBufferPointer { ViewResampler.horizontal(source, rows: rows, axis: axis, into: $0) }
            }
            horizontal += Self.seconds(since: clock)
            clock = ContinuousClock.now
            scratch.withUnsafeBufferPointer { stream.append(rows: UnsafeBufferPointer(rebasing: $0[0..<(rows * sourceWidth * 4)]), count: rows) }
            append += Self.seconds(since: clock)
            if row == 0 { firstBand = String(format: "first band: render %.2f s, horizontal %.2f s, append %.2f s", render, horizontal, append) }
            row += rows
        }
        image = nil
        #expect(stream.isComplete)
        print("ADR-129 measure \(sourceWidth)x\(sourceHeight) -> \(width)x\(height), \((sourceHeight + bandRows - 1) / bandRows) bands of \(bandRows) rows: "
              + String(format: "decode %.2f s; Core Image float bands %.2f s; horizontal pass %.2f s; stream append (horizontal again + vertical) %.2f s "
                       + "=> vertical and bookkeeping about %.2f s", decode, render, horizontal, append, append - horizontal) + "; " + firstBand)
    }
}
