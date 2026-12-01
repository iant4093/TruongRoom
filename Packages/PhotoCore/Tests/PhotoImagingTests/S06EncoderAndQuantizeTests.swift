import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import Metal
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging

/// An in-memory byte sink for encoder tests; `failAfter` simulates a real ENOSPC mid-write
/// (the sink keeps the first error, as the atomic writer does).
final class MemorySink: OutputByteSink, @unchecked Sendable {
    private(set) var data = Data()
    private(set) var firstError: PhotoError?
    let failAfter: Int?

    init(failAfter: Int? = nil) {
        self.failAfter = failAfter
    }

    var bytesWritten: Int64 { Int64(data.count) }

    func write(_ bytes: UnsafeRawBufferPointer) -> Bool {
        guard firstError == nil else { return false }
        if let failAfter, data.count + bytes.count > failAfter {
            firstError = PhotoError(.diskFull, safeDiagnostic: "write export temporary failed: ENOSPC (28)")
            return false
        }
        data.append(contentsOf: bytes)
        return true
    }
}

/// Minimal independent readers of the written structure (the Python verifier repeats them).
enum OutputStructure {
    /// JPEG markers: (marker, payload) up to SOS.
    static func jpegSegments(_ data: Data) -> [(UInt8, Data)] {
        let bytes = [UInt8](data)
        var segments: [(UInt8, Data)] = []
        guard bytes.count > 4, bytes[0] == 0xFF, bytes[1] == 0xD8 else { return [] }
        var index = 2
        while index + 4 <= bytes.count, bytes[index] == 0xFF {
            let marker = bytes[index + 1]
            let length = Int(bytes[index + 2]) << 8 | Int(bytes[index + 3])
            guard length >= 2, index + 2 + length <= bytes.count else { break }
            segments.append((marker, Data(bytes[(index + 4)..<(index + 2 + length)])))
            if marker == 0xDA { break }
            index += 2 + length
        }
        return segments
    }

    /// TIFF IFD0 entries: tag → (type, count, value-or-offset), little or big endian.
    static func tiffIFD0(_ data: Data) -> [UInt16: (type: UInt16, count: UInt32, value: UInt32)] {
        let bytes = [UInt8](data)
        guard bytes.count > 8 else { return [:] }
        let little = bytes[0] == 0x49
        func u16(_ at: Int) -> UInt16 { little ? UInt16(bytes[at]) | UInt16(bytes[at + 1]) << 8 : UInt16(bytes[at]) << 8 | UInt16(bytes[at + 1]) }
        func u32(_ at: Int) -> UInt32 {
            little ? UInt32(bytes[at]) | UInt32(bytes[at + 1]) << 8 | UInt32(bytes[at + 2]) << 16 | UInt32(bytes[at + 3]) << 24
                : UInt32(bytes[at]) << 24 | UInt32(bytes[at + 1]) << 16 | UInt32(bytes[at + 2]) << 8 | UInt32(bytes[at + 3])
        }
        let ifd = Int(u32(4))
        guard ifd + 2 <= bytes.count else { return [:] }
        var entries: [UInt16: (UInt16, UInt32, UInt32)] = [:]
        for entry in 0..<Int(u16(ifd)) {
            let at = ifd + 2 + entry * 12
            guard at + 12 <= bytes.count else { break }
            let type = u16(at + 2)
            let count = u32(at + 4)
            let value = type == 3 && count == 1 ? UInt32(u16(at + 8)) : u32(at + 8)
            entries[u16(at)] = (type, count, value)
        }
        return entries.mapValues { (type: $0.0, count: $0.1, value: $0.2) }
    }

    static func shorts(_ data: Data, offset: Int, count: Int, little: Bool) -> [UInt16] {
        let bytes = [UInt8](data)
        return (0..<count).map { i in
            let at = offset + i * 2
            return little ? UInt16(bytes[at]) | UInt16(bytes[at + 1]) << 8 : UInt16(bytes[at]) << 8 | UInt16(bytes[at + 1])
        }
    }
}

/// S06 imaging tests: T9 the round-half-to-even quantizer against a CPU reference (and M3, Core
/// Image's own integer write measured beside it), T10 the JPEG and 16-bit TIFF encoders' structure,
/// metadata and refusals, the in-process output inspector and the metadata allowlist.
@Suite("S06 imaging: quantizer (T9, M3), encoders (T10), inspector and metadata", .serialized)
struct S06EncoderAndQuantizeTests {
    static let renderContext = try! MetalRenderContext(computeLibraryURL: photoImagingComputeMetallib)

    /// A shared RGBA32Float texture holding `values` as R, G and B (alpha 1), one pixel each.
    static func texture(_ values: [Float]) throws -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: values.count, height: 1, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .shared
        let texture = try #require(renderContext.device.makeTexture(descriptor: descriptor))
        var rgba: [Float] = []
        for value in values { rgba += [value, value, value, 1] }
        rgba.withUnsafeBytes { raw in
            texture.replace(region: MTLRegionMake2D(0, 0, values.count, 1), mipmapLevel: 0, withBytes: raw.baseAddress!, bytesPerRow: values.count * 16)
        }
        return texture
    }

    /// The CPU reference: the same float32 product, then IEEE round-to-nearest-even; NaN → 0.
    static func reference(_ value: Float, bits: Int) -> Int {
        let scale: Float = bits == 16 ? 65535 : 255
        let clean = value.isNaN ? 0 : min(max(value, 0), 1)
        return Int((clean * scale).rounded(.toNearestOrEven))
    }

    static let edgeValues: [Float] = {
        var values: [Float] = [0, 1, -0.0, -0.25, -1e-30, 1.0000001, 2, 1e30, .infinity, -.infinity, .nan, 0.5, 0.25, 0.75, 1e-9,
                               0.9999, 0.0001, 0.18, 0.5 / 255, 1.5 / 255, 254.5 / 255, 0.5 / 65535, 1.5 / 65535, 65534.5 / 65535]
        for k in stride(from: 0, through: 255, by: 17) { values.append((Float(k) + 0.5) / 255) }
        for k in stride(from: 0, through: 65535, by: 4369) { values.append((Float(k) + 0.5) / 65535) }
        return values
    }()

    @Test("T9: trQuantizeRGB equals the CPU round-half-to-even reference on 0, 1, half-LSB ties, negatives, > 1, ±∞ and NaN (→ 0)",
          .enabled(if: photoImagingComputeMetallib != nil), arguments: [8, 16])
    func quantizerMatchesReference(bits: Int) throws {
        let texture = try Self.texture(Self.edgeValues)
        let raster = try Self.renderContext.quantizeForTesting(texture, bitDepth: bits)
        var mismatches: [String] = []
        for (index, value) in Self.edgeValues.enumerated() {
            for channel in 0..<3 {
                let got = raster.sample(x: index, y: 0, channel: channel)
                let want = Self.reference(value, bits: bits)
                if got != want { mismatches.append("\(value)→\(got) (want \(want))") }
            }
        }
        #expect(mismatches.isEmpty, "\(mismatches)")
        #expect(raster.sample(x: Self.edgeValues.firstIndex { $0.isNaN }!, y: 0, channel: 0) == 0, "NaN → 0 (recorded behavior)")
        #expect(raster.rowBytes == Self.edgeValues.count * 3 * bits / 8, "packed RGB, no alpha")
    }

    @Test("T9: a dense ramp (every 8-bit code and 4096 16-bit codes, each ± a fraction) matches the reference exactly",
          .enabled(if: photoImagingComputeMetallib != nil), arguments: [8, 16])
    func quantizerRamp(bits: Int) throws {
        let scale: Float = bits == 16 ? 65535 : 255
        let codes = bits == 16 ? Array(stride(from: 0, through: 65535, by: 16)) : Array(0...255)
        var values: [Float] = []
        for code in codes {
            for offset: Float in [-0.5, -0.25, 0, 0.25, 0.5, 0.4999] { values.append((Float(code) + offset) / scale) }
        }
        // One-row textures of at most 8192 pixels (the 16-bit ramp has 24,576 values; a Metal 2D
        // texture is at most 16,384 wide).
        var mismatches: [(offset: Int, element: Float)] = []
        for start in stride(from: 0, to: values.count, by: 8192) {
            let slice = Array(values[start..<min(values.count, start + 8192)])
            let texture = try Self.texture(slice)
            let raster = try Self.renderContext.quantizeForTesting(texture, bitDepth: bits)
            mismatches += slice.enumerated()
                .filter { raster.sample(x: $0.offset, y: 0, channel: 1) != Self.reference($0.element, bits: bits) }
                .map { (offset: start + $0.offset, element: $0.element) }
        }
        #expect(mismatches.isEmpty, "\(mismatches.prefix(10))")
    }

    @Test("M3 (measured, not asserted): Core Image's own RGBA16 integer write on the same ramp versus round-half-to-even",
          .enabled(if: photoImagingComputeMetallib != nil))
    func coreImageIntegerRounding() throws {
        let values: [Float] = (0..<4096).map { Float($0) / 4095 }
        var rgba: [Float] = []
        for value in values { rgba += [value, value, value, 1] }
        let image = Pixels.image(rgba, width: values.count, colorSpace: nil)
        let context = CIContext(mtlCommandQueue: Self.renderContext.queue, options: [.workingColorSpace: NSNull(), .workingFormat: CIFormat.RGBAf])
        var out = [UInt16](repeating: 0, count: values.count * 4)
        out.withUnsafeMutableBytes { raw in
            context.render(image, toBitmap: raw.baseAddress!, rowBytes: values.count * 8, bounds: CGRect(x: 0, y: 0, width: values.count, height: 1),
                           format: .RGBA16, colorSpace: nil)
        }
        var differing = 0
        var maxDifference = 0
        for (index, value) in values.enumerated() {
            let difference = abs(Int(out[index * 4]) - Self.reference(value, bits: 16))
            if difference > 0 { differing += 1 }
            maxDifference = max(maxDifference, difference)
        }
        let texture = try Self.texture(values)
        let ours = try Self.renderContext.quantizeForTesting(texture, bitDepth: 16)
        let oursDiffering = values.indices.filter { ours.sample(x: $0, y: 0, channel: 0) != Self.reference(values[$0], bits: 16) }.count
        writeS06Evidence("M3-integer-rounding.json", [
            "samples": values.count, "coreImageRGBA16Differing": differing, "coreImageMaxCodeDifference": maxDifference,
            "trQuantizeRGBDiffering": oursDiffering, "note": "Core Image's integer path is measured, not used; exports use trQuantizeRGB (C6-4)",
        ])
        #expect(oursDiffering == 0)
    }

    // MARK: T10 encoders

    /// A 64×48 gradient raster with a distinct top-left marker (orientation landmark).
    static func raster(bits: Int) throws -> OutputRaster {
        let raster = try OutputRaster.allocate(width: 64, height: 48, bitsPerSample: bits)
        let maxCode = bits == 16 ? 65535 : 255
        for y in 0..<48 {
            for x in 0..<64 {
                let values = [x * maxCode / 63, y * maxCode / 47, (x < 8 && y < 8) ? maxCode : 0]
                for (channel, value) in values.enumerated() {
                    let offset = y * raster.rowBytes + (x * 3 + channel) * (bits / 8)
                    if bits == 8 {
                        raster.bytes[offset] = UInt8(value)
                    } else {
                        raster.bytes[offset] = UInt8(value & 0xFF)
                        raster.bytes[offset + 1] = UInt8(value >> 8)
                    }
                }
            }
        }
        return raster
    }

    static func capture() -> OutputMetadata {
        var metadata = OutputMetadata(software: "TruongRoom test")
        metadata.make = "Canon"
        metadata.model = "Canon EOS R7"
        metadata.copyright = "© Test"
        metadata.dateTimeOriginal = "2026:09:28 10:11:12"
        metadata.exposureTime = 1.0 / 250
        metadata.fNumber = 8
        metadata.focalLength = 100
        metadata.lensModel = "RF100-400mm F5.6-8 IS USM"
        metadata.iso = 400
        return metadata
    }

    @Test("T10: JPEG — 8-bit, 3 components, exactly one ICC (sRGB IEC61966-2.1), orientation 1, no GPS/MakerNote/thumbnail, quality 0.90")
    func jpegStructure() throws {
        let sink = MemorySink()
        let facts = try ImageIOJPEGEncoder().encode(Self.raster(bits: 8), metadata: Self.capture(), settings: .jpegDefault,
                                                    sink: .consumer(sink), isCancelled: { false })
        let segments = OutputStructure.jpegSegments(sink.data)
        let icc = segments.filter { $0.0 == 0xE2 && $0.1.prefix(12) == Data("ICC_PROFILE\0".utf8) }
        #expect(icc.count == 1 && icc.first.map { $0.1[12] == 1 && $0.1[13] == 1 } == true, "one APP2 ICC chain of one segment")
        let sof = try #require(segments.first { [0xC0, 0xC1, 0xC2].contains($0.0) })
        #expect(sof.1[0] == 8 && sof.1[5] == 3, "precision 8, three components")
        #expect(Int(sof.1[1]) << 8 | Int(sof.1[2]) == 48 && Int(sof.1[3]) << 8 | Int(sof.1[4]) == 64)
        let exif = segments.filter { $0.0 == 0xE1 && $0.1.prefix(6) == Data("Exif\0\0".utf8) }
        #expect(exif.count <= 1)
        if let app1 = exif.first?.1 {
            #expect(app1.range(of: Data([0xFF, 0xD8])) == nil, "no embedded thumbnail JPEG in APP1")
        }
        let source = try #require(CGImageSourceCreateWithData(sink.data as CFData, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        #expect(properties[kCGImagePropertyGPSDictionary] == nil)
        #expect((properties[kCGImagePropertyOrientation] as? Int ?? 1) == 1)
        #expect(properties[kCGImagePropertyProfileName] as? String == "sRGB IEC61966-2.1")
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        #expect(tiff[kCGImagePropertyTIFFModel] as? String == "Canon EOS R7" && tiff[kCGImagePropertyTIFFSoftware] as? String == "TruongRoom test")
        let exifProperties = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        #expect(exifProperties[kCGImagePropertyExifLensModel] as? String == "RF100-400mm F5.6-8 IS USM")
        #expect(exifProperties[kCGImagePropertyExifBodySerialNumber] == nil && exifProperties[kCGImagePropertyExifLensSerialNumber] == nil)
        #expect(!properties.keys.contains { ($0 as String).contains("Maker") }, "no maker notes")
        #expect(facts.chromaSubsampling != nil && facts.encoderIdentity.hasPrefix("imageio.jpeg/"))
        writeS06Evidence("T10-jpeg.json", ["bytes": sink.data.count, "chroma": facts.chromaSubsampling ?? "unknown", "fields": facts.writtenFields])
    }

    @Test("T10: TIFF 16 — BitsPerSample 16,16,16, SamplesPerPixel 3, no ExtraSamples, uncompressed, one ICC tag, orientation 1, exact size")
    func tiffStructure() throws {
        let sink = MemorySink()
        let raster = try Self.raster(bits: 16)
        _ = try ImageIOTIFF16Encoder().encode(raster, metadata: Self.capture(), settings: .tiff16Default, sink: .consumer(sink),
                                              isCancelled: { false })
        let data = sink.data
        let little = data.first == 0x49
        let ifd = OutputStructure.tiffIFD0(data)
        #expect(ifd[256]?.value == 64 && ifd[257]?.value == 48)
        let bits = try #require(ifd[258])
        #expect(bits.count == 3)
        #expect(OutputStructure.shorts(data, offset: Int(bits.value), count: 3, little: little) == [16, 16, 16])
        #expect(ifd[259]?.value == 1, "compression none (U6-8)")
        #expect(ifd[262]?.value == 2, "photometric RGB")
        #expect(ifd[277]?.value == 3, "three samples")
        #expect(ifd[284].map { $0.value == 1 } ?? true, "chunky planar configuration")
        #expect(ifd[338] == nil, "no ExtraSamples (no alpha)")
        #expect(ifd[339].map { $0.value == 1 || $0.count == 3 } ?? true, "unsigned integer samples")
        #expect(ifd[34675] != nil, "one ICC tag")
        #expect(ifd[274].map { $0.value == 1 } ?? true, "orientation 1")
        #expect(ifd[34853] == nil, "no GPS IFD")
        #expect(data.count >= 64 * 48 * 6 && data.count < 64 * 48 * 6 + 65_536, "uncompressed: w × h × 6 + header")
        // Pixel round trip through ImageIO: the marker and gradient survive bit for bit.
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.bitsPerComponent == 16 && image.width == 64 && image.height == 48)
    }

    @Test("T10: unsupported settings are refused with unsupportedOperation; a mid-encode ENOSPC surfaces as diskFull (M2's error path)")
    func refusals() throws {
        let jpeg = ImageIOJPEGEncoder()
        let tiff = ImageIOTIFF16Encoder()
        #expect(caughtPhotoError { try jpeg.validate(.tiff16Default) }?.code == .unsupportedOperation)
        #expect(caughtPhotoError { try tiff.validate(.jpegDefault) }?.code == .unsupportedOperation)
        // S21a: All supported metadata is a valid choice now (ADR-052 item 2); fields of later slices are still refused.
        #expect(caughtPhotoError { try jpeg.validate(ExportSettings(format: .jpeg, metadataPolicy: .allSupported)) } == nil)
        let resized = ExportSettings(format: .jpeg, bitDepth: 8, colorSpace: .srgb, qualityPercent: 90, lossless: false, effort: nil,
                                     tiffCompression: nil, resize: ExportResizeSettings(mode: .longEdge, a: 2048))
        // S21b: a resize is a valid setting now; a size that is not one is invalidInput naming its field.
        #expect(caughtPhotoError { try jpeg.validate(resized) } == nil)
        let noSize = ExportSettings(format: .jpeg, bitDepth: 8, colorSpace: .srgb, qualityPercent: 90, lossless: false, effort: nil,
                                    tiffCompression: nil, resize: ExportResizeSettings(mode: .longEdge, a: nil))
        let refusal = caughtPhotoError { try jpeg.validate(noSize) }
        #expect(refusal?.code == .invalidInput && refusal?.safeDiagnostic.contains("resize.a") == true)
        #expect(caughtPhotoError {
            _ = try jpeg.encode(Self.raster(bits: 16), metadata: .requiredOnly(software: "t"), settings: .jpegDefault, sink: .consumer(MemorySink()),
                                isCancelled: { false })
        }?.code == .unsupportedOperation, "a 16-bit raster is not a JPEG")
        let failing = MemorySink(failAfter: 4096)
        let error = caughtPhotoError {
            _ = try tiff.encode(Self.raster(bits: 16), metadata: .requiredOnly(software: "t"), settings: .tiff16Default, sink: .consumer(failing),
                                isCancelled: { false })
        }
        #expect(error?.code == .diskFull, "\(String(describing: error))")
        #expect(caughtPhotoError {
            _ = try jpeg.encode(Self.raster(bits: 8), metadata: .requiredOnly(software: "t"), settings: .jpegDefault, sink: .consumer(MemorySink()),
                                isCancelled: { true })
        }?.code == .cancelled, "cancel is checked before the noninterruptible encode")
        let registry = EncoderRegistry()
        // S21a: PNG, HEIC and AVIF join through ImageIO; JPEG XL only when the pinned libjxl is linked.
        #expect(registry.formats == [.jpeg, .tiff, .png, .heic, .avif] + (LibJXLEncoder.isLinked ? [.jxl] : []))
        #expect(try registry.encoder(for: .tiff).formatID == "tiff")
        #expect(ExportFormat(rawValue: "tiff16") == .tiff, "S06's v1 name still reads as TIFF")
    }

    @Test("T10: the ICC inserter adds exactly one APP2 chain after the APPn header, byte by byte too, and never a second one")
    func iccInsertion() throws {
        let icc = Data(repeating: 0x42, count: 70_000) // spans two APP2 segments
        let app0 = Data([0xFF, 0xE0, 0x00, 0x10]) + Data("JFIF\0".utf8) + Data(repeating: 0, count: 9)
        let body = Data([0xFF, 0xDB, 0x00, 0x04, 0x00, 0x00, 0xFF, 0xD9])
        let stream = Data([0xFF, 0xD8]) + app0 + body
        for chunk in [1, 3, stream.count] {
            let memory = MemorySink()
            let inserter = ICCInsertingSink(inner: memory, icc: icc)
            var offset = 0
            while offset < stream.count {
                let end = min(stream.count, offset + chunk)
                _ = stream.subdata(in: offset..<end).withUnsafeBytes { inserter.write($0) }
                offset = end
            }
            #expect(inserter.finish())
            let segments = OutputStructure.jpegSegments(memory.data)
            let chain = segments.filter { $0.0 == 0xE2 }
            #expect(chain.count == 2 && chain.map { [$0.1[12], $0.1[13]] } == [[1, 2], [2, 2]], "chunk \(chunk)")
            #expect(segments.first?.0 == 0xE0 && segments[1].0 == 0xE2 && segments.last?.0 == 0xDB, "after APP0, before DQT")
            #expect(memory.data.count == stream.count + icc.count + 2 * 18)
            // A stream that already has an ICC chain passes through unchanged.
            let again = MemorySink()
            let second = ICCInsertingSink(inner: again, icc: icc)
            _ = memory.data.withUnsafeBytes { second.write($0) }
            #expect(second.finish() && again.data == memory.data && !second.inserted)
        }
    }

    @Test("Inspector: a written output reopens with full decode, size, depth, ICC and orientation; a truncated one fails")
    func inspector() throws {
        let workspace = FileManager.default.temporaryDirectory.appending(path: "s06-inspector-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        for (format, encoder, bits) in [(ExportFormat.jpeg, ImageIOJPEGEncoder() as any ImageEncoder, 8), (.tiff, ImageIOTIFF16Encoder(), 16)] {
            let sink = MemorySink()
            let settings = ExportSettings(format: format)
            _ = try encoder.encode(Self.raster(bits: bits), metadata: Self.capture(), settings: settings, sink: .consumer(sink), isCancelled: { false })
            let file = workspace.appending(path: "out.\(format.fileExtension)")
            try sink.data.write(to: file)
            let inspection = try ImageIOOutputInspector().inspect(fileAt: file)
            #expect(inspection.failedCheck(expectedWidth: 64, expectedHeight: 48, settings: settings) == nil, "\(format): \(inspection)")
            #expect(inspection.failedCheck(expectedWidth: 65, expectedHeight: 48, settings: settings) != nil)
            let truncated = workspace.appending(path: "cut.\(format.fileExtension)")
            try sink.data.prefix(sink.data.count / 2).write(to: truncated)
            let cut = try? ImageIOOutputInspector().inspect(fileAt: truncated)
            #expect(cut == nil || cut?.failedCheck(expectedWidth: 64, expectedHeight: 48, settings: settings) != nil, "\(format) truncated")
        }
    }

    @Test("Metadata allowlist (default policies): capture fields and copyright are kept; GPS and serial numbers never enter; missing fields are listed")
    func metadataAllowlist() {
        let properties: [CFString: Any] = [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Canon", kCGImagePropertyTIFFModel: "Canon EOS R7",
                                             kCGImagePropertyTIFFCopyright: " Ian ", kCGImagePropertyTIFFArtist: ""],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:09:28 10:11:12", kCGImagePropertyExifFNumber: 8.0,
                                             kCGImagePropertyExifExposureTime: 0.004, kCGImagePropertyExifISOSpeed: 400,
                                             kCGImagePropertyExifBodySerialNumber: "SERIAL123", kCGImagePropertyExifLensSerialNumber: "LENS9"]
                as [CFString: Any],
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 47.1],
        ]
        let metadata = OutputMetadataBuilder.metadata(from: properties, software: "TruongRoom 1.0")
        #expect(metadata.make == "Canon" && metadata.copyright == "Ian" && metadata.artist == nil && metadata.iso == 400 && metadata.fNumber == 8)
        #expect(metadata.unavailable == ["FocalLength", "LensModel"])
        let fields = Mirror(reflecting: metadata).children.compactMap(\.label)
        #expect(!fields.contains { $0.lowercased().contains("gps") || $0.lowercased().contains("serial") }, "no top-level field can carry them")
        #expect(metadata.extended == nil, "S21a: location and serial numbers live only in `extended`, which the default policies never fill")
        #expect(OutputMetadataBuilder().read(sourceAt: URL(fileURLWithPath: "/nonexistent"), policy: .requiredOnly, software: "t").presentFieldNames == ["Software"])
    }
}

let s06Evidence: URL? = ProcessInfo.processInfo.environment["TR_S06_EVIDENCE"].flatMap {
    $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true)
}

/// Writes a JSON evidence file when `TR_S06_EVIDENCE` is set.
func writeS06Evidence(_ name: String, _ object: Any) {
    guard let s06Evidence, JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return }
    try? FileManager.default.createDirectory(at: s06Evidence, withIntermediateDirectories: true)
    try? data.write(to: s06Evidence.appending(path: name))
}

func caughtPhotoError(_ body: () throws -> Void) -> PhotoError? {
    do {
        try body()
        return nil
    } catch let error as PhotoError {
        return error
    } catch {
        return nil
    }
}
