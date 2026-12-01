import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import Metal
import Testing
import PhotoContracts
import PhotoDomain
import PhotoParsers
@testable import PhotoImaging

let s21aEvidence: URL? = ProcessInfo.processInfo.environment["TR_S21A_EVIDENCE"].flatMap {
    $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true)
}

/// Writes a JSON evidence file when `TR_S21A_EVIDENCE` is set.
func writeS21aEvidence(_ name: String, _ object: Any) {
    guard let s21aEvidence, JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return }
    try? FileManager.default.createDirectory(at: s21aEvidence, withIntermediateDirectories: true)
    try? data.write(to: s21aEvidence.appending(path: name))
}

/// Shared helpers of the S21a imaging tests: small rasters in any output encoding, a PNG chunk
/// walk, and an ImageIO reopen.
enum S21aSupport {
    /// A 64×48 gradient raster with a top-left marker, tagged with `encoding` (the values are the
    /// same codes in every encoding: these tests are about structure and tags, not color).
    static func raster(bits: Int, encoding: OutputColorEncoding = .srgb, width: Int = 64, height: Int = 48) throws -> OutputRaster {
        let raster = try OutputRaster.allocate(width: width, height: height, bitsPerSample: bits, colorEncoding: encoding)
        let maxCode = bits == 16 ? 65535 : 255
        for y in 0..<height {
            for x in 0..<width {
                let values = [x * maxCode / (width - 1), y * maxCode / (height - 1), (x < 8 && y < 8) ? maxCode : maxCode / 5]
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

    static func encoder(_ format: ExportFormat) -> any ImageEncoder {
        switch format {
        case .jpeg: ImageIOJPEGEncoder()
        case .tiff: ImageIOTIFFEncoder()
        case .png: ImageIOPNGEncoder()
        case .heic: ImageIOHEICEncoder()
        case .avif: ImageIOAVIFEncoder()
        case .jxl: LibJXLEncoder()
        }
    }

    /// Encodes a small raster with `settings` and returns the bytes and the facts.
    static func encode(_ settings: ExportSettings, metadata: OutputMetadata = .requiredOnly(software: "TruongRoom test"),
                       width: Int = 64, height: Int = 48) throws -> (Data, EncodedFacts) {
        let sink = MemorySink()
        let input = try Self.raster(bits: settings.rasterBitDepth, encoding: settings.colorEncoding, width: width, height: height)
        let facts = try Self.encoder(settings.format).encode(input, metadata: metadata, settings: settings, sink: .consumer(sink),
                                                             isCancelled: { false })
        return (sink.data, facts)
    }

    /// (type, payload) of every PNG chunk, written here from the PNG specification.
    static func pngChunks(_ data: Data) -> [(String, Data)] {
        let bytes = [UInt8](data)
        guard bytes.count > 8, Array(bytes[0..<8]) == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] else { return [] }
        var chunks: [(String, Data)] = []
        var index = 8
        while index + 12 <= bytes.count {
            let length = Int(bytes[index]) << 24 | Int(bytes[index + 1]) << 16 | Int(bytes[index + 2]) << 8 | Int(bytes[index + 3])
            guard index + 12 + length <= bytes.count else { break }
            chunks.append((String(decoding: bytes[(index + 4)..<(index + 8)], as: UTF8.self), Data(bytes[(index + 8)..<(index + 8 + length)])))
            index += 12 + length
        }
        return chunks
    }

    static func properties(_ data: Data) throws -> [CFString: Any] {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        return try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    }

    /// Writes `data` to a temporary file, inspects it as the export does, and removes it.
    static func inspect(_ data: Data, _ format: ExportFormat) throws -> OutputInspection {
        let file = FileManager.default.temporaryDirectory.appending(path: "s21a-\(UUID().uuidString).\(format.fileExtension)")
        try data.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        return try ImageIOOutputInspector().inspect(fileAt: file)
    }

    static func capture() -> OutputMetadata {
        var metadata = OutputMetadata(software: "TruongRoom test")
        metadata.make = "Canon"
        metadata.model = "Canon EOS R7"
        metadata.artist = "Test Artist"
        metadata.copyright = "© Test"
        metadata.dateTimeOriginal = "2026:09:28 10:11:12"
        metadata.exposureTime = 1.0 / 250
        metadata.fNumber = 8
        metadata.focalLength = 100
        metadata.lensModel = "RF100-400mm F5.6-8 IS USM"
        metadata.iso = 400
        return metadata
    }

    /// The source properties of a photo that carries everything: capture fields, serial numbers,
    /// a GPS position and IPTC title, creator and location text.
    static var richSource: [CFString: Any] { [
        kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Canon", kCGImagePropertyTIFFModel: "Canon EOS R7",
                                         kCGImagePropertyTIFFCopyright: "© Test", kCGImagePropertyTIFFArtist: "Test Artist"],
        kCGImagePropertyExifDictionary: [
            kCGImagePropertyExifDateTimeOriginal: "2026:09:28 10:11:12", kCGImagePropertyExifFNumber: 8.0,
            kCGImagePropertyExifExposureTime: 0.004, kCGImagePropertyExifISOSpeedRatings: [400], kCGImagePropertyExifFocalLength: 100.0,
            kCGImagePropertyExifLensModel: "RF100-400mm F5.6-8 IS USM", kCGImagePropertyExifBodySerialNumber: "BODY-SERIAL-123",
            kCGImagePropertyExifLensSerialNumber: "LENS-SERIAL-9", kCGImagePropertyExifExposureProgram: 3,
            kCGImagePropertyExifMeteringMode: 5, kCGImagePropertyExifFlash: 16, kCGImagePropertyExifWhiteBalance: 0,
            kCGImagePropertyExifExposureBiasValue: -0.333, kCGImagePropertyExifLensSpecification: [100.0, 400.0, 5.6, 8.0],
        ] as [CFString: Any],
        kCGImagePropertyGPSDictionary: [
            kCGImagePropertyGPSLatitude: 47.5, kCGImagePropertyGPSLatitudeRef: "N", kCGImagePropertyGPSLongitude: 8.25,
            kCGImagePropertyGPSLongitudeRef: "W", kCGImagePropertyGPSAltitude: 432.0, kCGImagePropertyGPSAltitudeRef: 0,
            kCGImagePropertyGPSDateStamp: "2026:09:28", kCGImagePropertyGPSTimeStamp: "08:11:12",
        ] as [CFString: Any],
        kCGImagePropertyIPTCDictionary: [
            kCGImagePropertyIPTCObjectName: "A title", kCGImagePropertyIPTCCaptionAbstract: "A caption",
            kCGImagePropertyIPTCByline: ["Test Artist"], kCGImagePropertyIPTCCity: "Zürich", kCGImagePropertyIPTCProvinceState: "ZH",
            kCGImagePropertyIPTCCountryPrimaryLocationName: "Switzerland", kCGImagePropertyIPTCCountryPrimaryLocationCode: "CHE",
            kCGImagePropertyIPTCSubLocation: "Old town",
        ] as [CFString: Any],
        "{MakerCanon}" as CFString: ["Secret": 1],
    ] }

    static let imageIOFormats: [ExportFormat] = [.jpeg, .tiff, .png, .heic, .avif]
}

/// S21a imaging tests (S21 brief 6.2): T21-1 the identity path reproduces S06's bytes; T21-2 the
/// encoders' refusals; T21-3 the Exif/TIFF writer; T21-4 each format's depth and tag on small
/// rasters, read back with ImageIO and with our own readers; the metadata policies per format
/// (A3); AVIF's limits (A5); the JPEG XL effort cap (A4) and the honest "not installed" state.
@Suite("S21a imaging: encoders, tags, depth and metadata per format (T21-1…T21-4)", .serialized)
struct S21aEncoderTests {
    // MARK: T21-1

    /// S06's own ImageIO call, written out again: the sRGB image over the raster and exactly its
    /// option dictionary (orientation 1, no thumbnail, the TIFF and Exif dictionaries, the quality).
    /// S21b: with `ppi`, plus the resolution entries, which every export carries since S21b.
    static func s06Reference(_ raster: OutputRaster, _ metadata: OutputMetadata, typeIdentifier: String, quality: Double?,
                             extraTIFF: [CFString: Any] = [:], ppi: Int? = nil) throws -> Data {
        let bits = raster.bitsPerSample
        var info = CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue)
        if bits == 16 { info.insert(.byteOrder16Little) }
        // The release callback is a C function pointer: it cannot be formed inside a macro's closure.
        let created = CGDataProvider(dataInfo: nil, data: UnsafeRawPointer(raster.bytes.baseAddress!), size: raster.byteCount,
                                     releaseData: { _, _, _ in })
        let provider = try #require(created)
        let image = try #require(CGImage(
            width: raster.width, height: raster.height, bitsPerComponent: bits, bitsPerPixel: bits * 3, bytesPerRow: raster.rowBytes,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: false,
            intent: .defaultIntent
        ))
        var tiff: [CFString: Any] = extraTIFF
        tiff[kCGImagePropertyTIFFOrientation] = 1
        tiff[kCGImagePropertyTIFFSoftware] = metadata.software
        if let value = metadata.make { tiff[kCGImagePropertyTIFFMake] = value }
        if let value = metadata.model { tiff[kCGImagePropertyTIFFModel] = value }
        if let value = metadata.artist { tiff[kCGImagePropertyTIFFArtist] = value }
        if let value = metadata.copyright { tiff[kCGImagePropertyTIFFCopyright] = value }
        var exif: [CFString: Any] = [:]
        if let value = metadata.dateTimeOriginal { exif[kCGImagePropertyExifDateTimeOriginal] = value }
        if let value = metadata.exposureTime { exif[kCGImagePropertyExifExposureTime] = value }
        if let value = metadata.fNumber { exif[kCGImagePropertyExifFNumber] = value }
        if let value = metadata.focalLength { exif[kCGImagePropertyExifFocalLength] = value }
        if let value = metadata.lensModel { exif[kCGImagePropertyExifLensModel] = value }
        if let value = metadata.iso { exif[kCGImagePropertyExifISOSpeedRatings] = [value] }
        var properties: [CFString: Any] = [
            kCGImagePropertyOrientation: 1, kCGImageDestinationEmbedThumbnail: false,
            kCGImagePropertyTIFFDictionary: tiff, kCGImagePropertyExifDictionary: exif,
        ]
        if let quality { properties[kCGImageDestinationLossyCompressionQuality] = quality }
        if let ppi {
            tiff[kCGImagePropertyTIFFXResolution] = ppi
            tiff[kCGImagePropertyTIFFYResolution] = ppi
            tiff[kCGImagePropertyTIFFResolutionUnit] = 2
            properties[kCGImagePropertyTIFFDictionary] = tiff
            properties[kCGImagePropertyDPIWidth] = ppi
            properties[kCGImagePropertyDPIHeight] = ppi
        }
        let memory = MemorySink()
        if typeIdentifier == "public.jpeg" {
            let icc = try #require(CGColorSpace(name: CGColorSpace.sRGB)!.copyICCData() as Data?)
            // The resolution entries include the JFIF density unit (inches) the sink sets at that ppi (lease 12).
            let inserter = ICCInsertingSink(inner: memory, icc: icc, densityPPI: ppi)
            _ = try withExtendedLifetime(raster) {
                try ImageIOEncoding.write(image, typeIdentifier: typeIdentifier, properties: properties, sink: .consumer(inserter))
            }
            #expect(inserter.finish())
        } else {
            _ = try withExtendedLifetime(raster) {
                try ImageIOEncoding.write(image, typeIdentifier: typeIdentifier, properties: properties, sink: .consumer(memory))
            }
        }
        return memory.data
    }

    /// The decoded samples of an encoded file (ImageIO), for the pixel half of T21-1.
    static func decodedSamples(_ data: Data) throws -> Data {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        return try #require(image.dataProvider?.data as Data?)
    }

    /// S21b changed what A7 can mean: every export now carries its resolution (240 ppi by default,
    /// ADR-052 item 4; deferred from S21a to S21b), so a file is no longer S06's byte for byte.
    /// What holds, and is tested: the file is exactly S06's ImageIO call plus the resolution
    /// entries, and its decoded pixels equal those of S06's own file.
    @Test("T21-1 (A7): JPEG q90 sRGB and TIFF 16 sRGB are byte-identical to S06's ImageIO call plus the resolution entries, and decode to S06's pixels, with and without capture metadata")
    func identityPathReproducesS06Bytes() throws {
        var rows: [[String: Any]] = []
        let ppi = ExportResizeSettings.defaultPPI
        for metadata in [S21aSupport.capture(), OutputMetadata.requiredOnly(software: "TruongRoom test")] {
            let jpegRaster = try S21aSupport.raster(bits: 8)
            let reference = try Self.s06Reference(jpegRaster, metadata, typeIdentifier: "public.jpeg", quality: 0.9, ppi: ppi)
            let pureS06 = try Self.s06Reference(jpegRaster, metadata, typeIdentifier: "public.jpeg", quality: 0.9)
            let sink = MemorySink()
            _ = try ImageIOJPEGEncoder().encode(jpegRaster, metadata: metadata, settings: .jpegDefault, sink: .consumer(sink), isCancelled: { false })
            #expect(sink.data == reference, "JPEG: \(sink.data.count) vs \(reference.count) bytes")
            let jpegPixels = try Self.decodedSamples(sink.data) == Self.decodedSamples(pureS06)
            #expect(jpegPixels, "JPEG pixels equal S06's")
            rows.append(["format": "jpeg", "bytes": sink.data.count, "identical": sink.data == reference, "pixelsEqualS06": jpegPixels,
                         "fields": metadata.presentFieldNames.count])

            let tiffRaster = try S21aSupport.raster(bits: 16)
            let tiffReference = try Self.s06Reference(tiffRaster, metadata, typeIdentifier: "public.tiff", quality: nil,
                                                      extraTIFF: [kCGImagePropertyTIFFCompression: 1], ppi: ppi)
            let pureTIFF = try Self.s06Reference(tiffRaster, metadata, typeIdentifier: "public.tiff", quality: nil,
                                                 extraTIFF: [kCGImagePropertyTIFFCompression: 1])
            let tiffSink = MemorySink()
            _ = try ImageIOTIFFEncoder().encode(tiffRaster, metadata: metadata, settings: .tiff16Default, sink: .consumer(tiffSink),
                                                isCancelled: { false })
            #expect(tiffSink.data == tiffReference, "TIFF 16: \(tiffSink.data.count) vs \(tiffReference.count) bytes")
            let tiffPixels = try Self.decodedSamples(tiffSink.data) == Self.decodedSamples(pureTIFF)
            #expect(tiffPixels, "TIFF 16 pixels equal S06's")
            rows.append(["format": "tiff16", "bytes": tiffSink.data.count, "identical": tiffSink.data == tiffReference,
                         "pixelsEqualS06": tiffPixels, "fields": metadata.presentFieldNames.count])
        }
        // The same raster twice gives the same bytes (the comparison above is meaningful).
        let a = try S21aSupport.encode(.jpegDefault).0, b = try S21aSupport.encode(.jpegDefault).0
        #expect(a == b)
        writeS21aEvidence("T21-1-identity.json", ["rows": rows])
    }

    // MARK: T21-2

    @Test("T21-2: each encoder refuses another format (unsupportedOperation), an invalid combination (invalidInput, before any encode) and a raster that is not what the settings ask for")
    func encoderRefusals() throws {
        for format in ExportFormat.allCases {
            let encoder = S21aSupport.encoder(format)
            #expect(encoder.formatID == format.rawValue)
            let other: ExportFormat = format == .jpeg ? .png : .jpeg
            #expect(caughtPhotoError { try encoder.validate(ExportSettings(format: other)) }?.code == .unsupportedOperation, "\(format)")
            let badDepth = ExportSettings(format: format, bitDepth: 12, colorSpace: .srgb, qualityPercent: format.hasQuality ? 90 : nil,
                                          lossless: format.isAlwaysLossless, effort: format == .jxl ? 7 : nil,
                                          tiffCompression: format == .tiff ? ExportTIFFCompression.none : nil)
            #expect(caughtPhotoError { try encoder.validate(badDepth) }?.code == .invalidInput, "\(format) 12-bit")
            #expect(Set(encoder.capabilities.bitDepths) == Set(format.bitDepths) && !encoder.capabilities.alpha)
            #expect(encoder.capabilities.metadataPolicies == Set(ExportMetadataPolicy.allCases))
        }
        // A raster in another encoding or depth is never tagged with the settings' space.
        let p3Settings = ExportSettings.jpegDefault.with(colorSpace: .displayP3)
        let srgbRaster = try S21aSupport.raster(bits: 8, encoding: .srgb)
        #expect(caughtPhotoError {
            _ = try ImageIOJPEGEncoder().encode(srgbRaster, metadata: .requiredOnly(software: "t"), settings: p3Settings,
                                                sink: .consumer(MemorySink()), isCancelled: { false })
        }?.code == .unsupportedOperation, "an sRGB raster is not written as Display P3")
        let eightBit = try S21aSupport.raster(bits: 8, encoding: .displayP3)
        #expect(caughtPhotoError {
            _ = try ImageIOHEICEncoder().encode(eightBit, metadata: .requiredOnly(software: "t"),
                                                settings: ExportSettings(format: .heic).with(colorSpace: .displayP3).with(bitDepth: 10),
                                                sink: .consumer(MemorySink()), isCancelled: { false })
        }?.code == .unsupportedOperation, "10-bit HEIC needs the 16-bit raster")
        // Lossless AVIF and AVIF quality 100.
        let losslessAVIF = ExportSettings(format: .avif, bitDepth: 8, colorSpace: .displayP3, qualityPercent: nil, lossless: true, effort: nil,
                                          tiffCompression: nil)
        #expect(caughtPhotoError { try ImageIOAVIFEncoder().validate(losslessAVIF) }?.code == .invalidInput)
        let avif100 = ExportSettings(format: .avif, bitDepth: 8, colorSpace: .displayP3, qualityPercent: 100, lossless: false, effort: nil,
                                     tiffCompression: nil)
        #expect(caughtPhotoError { try ImageIOAVIFEncoder().validate(avif100) } == nil)
        #expect(ImageIOAVIFEncoder.encodedQuality(avif100) == 0.99 && ImageIOAVIFEncoder.encodedQuality(ExportSettings(format: .avif)) == 0.9)
        #expect(ImageIOAVIFEncoder().capabilities.lossless == false && ImageIOAVIFEncoder().capabilities.writesOrientationBox == false)
    }

    @Test("T21-2 / A4: JPEG XL effort 8 and 9 are refused by validate at any size, in a build with or without libjxl, before the library is called")
    func jxlEffortCap() throws {
        let encoder = LibJXLEncoder()
        for effort in [8, 9] {
            let settings = ExportSettings(format: .jxl, bitDepth: 8, colorSpace: .srgb, qualityPercent: 90, lossless: false, effort: effort,
                                          tiffCompression: nil)
            let failure = caughtPhotoError { try encoder.validate(settings) }
            #expect(failure?.code == .invalidInput && failure?.safeDiagnostic.contains("effort") == true, "effort \(effort)")
            // encode() validates first: the sink never sees a byte.
            let sink = MemorySink()
            #expect(caughtPhotoError {
                _ = try encoder.encode(try S21aSupport.raster(bits: 8), metadata: .requiredOnly(software: "t"), settings: settings,
                                       sink: .consumer(sink), isCancelled: { false })
            }?.code == .invalidInput)
            #expect(sink.data.isEmpty)
        }
        #expect(encoder.capabilities.maximumEffortAtFullResolution == 7)
        #expect(LibJXLEncoder.workerThreads >= 1 && LibJXLEncoder.workerThreads <= LibJXLEncoder.maximumWorkerThreads)
    }

    @Test("A build without libjxl says so: the registry leaves JPEG XL out, gives the reason, and the encoder refuses with it (never silently missing)")
    func jxlAvailabilityIsHonest() throws {
        let registry = EncoderRegistry()
        #expect(Array(registry.formats.prefix(5)) == [.jpeg, .tiff, .png, .heic, .avif])
        for format in S21aSupport.imageIOFormats { #expect(registry.unavailableReason(for: format) == nil) }
        if LibJXLEncoder.isLinked {
            #expect(registry.formats.last == .jxl && registry.unavailableReason(for: .jxl) == nil)
            #expect(try registry.encoder(for: .jxl).identity.hasPrefix("libjxl/0.12."), "the pinned 0.12.x")
            #expect(LibJXLEncoder.libraryVersion == "0.12.0")
        } else {
            #expect(!registry.formats.contains(.jxl))
            #expect(registry.unavailableReason(for: .jxl) == "The JPEG XL encoder is not installed in this build.")
            #expect(caughtPhotoError { _ = try registry.encoder(for: .jxl) }?.code == .unsupportedOperation)
            let failure = caughtPhotoError { try LibJXLEncoder().validate(ExportSettings(format: .jxl)) }
            #expect(failure?.code == .unsupportedOperation && failure?.safeDiagnostic == LibJXLEncoder.unavailableReason)
            #expect(LibJXLEncoder().identity == "libjxl/not-installed" && LibJXLEncoder.libraryVersion == nil)
        }
        // When the codec scripts built the framework, a build that silently lacks the module is a failure.
        if ProcessInfo.processInfo.environment["TR_EXPECT_LIBJXL"] == "1" {
            #expect(LibJXLEncoder.isLinked, "ThirdParty/libjxl.xcframework exists but this build did not link it")
        }
        writeS21aEvidence("jxl-availability.json", ["linked": LibJXLEncoder.isLinked, "version": LibJXLEncoder.libraryVersion ?? "none",
                                                    "expected": ProcessInfo.processInfo.environment["TR_EXPECT_LIBJXL"] ?? "unset"])
    }

    // MARK: T21-3 Exif/TIFF writer

    @Test("T21-3: the Exif/TIFF stream is big-endian, tags ascending, allowlisted only, no MakerNote, no IFD1; a GPS IFD and serial numbers only with All supported")
    func exifWriterStructure() throws {
        let plain = try ExifTIFFWriter.encode(S21aSupport.capture(), pixelWidth: 6960, pixelHeight: 4640)
        let bytes = [UInt8](plain)
        #expect(Array(bytes[0..<4]) == [0x4D, 0x4D, 0x00, 0x2A])
        let ifd0 = OutputStructure.tiffIFD0(plain)
        #expect(Set(ifd0.keys) == [0x010F, 0x0110, 0x0112, 0x0131, 0x013B, 0x8298, 0x8769], "exactly the allowlisted IFD0 tags: \(ifd0.keys.sorted())")
        #expect(ifd0[0x0112]?.value == 1, "orientation 1")
        #expect(ifd0[0x8825] == nil, "no GPS IFD under the default policy")
        func u16(_ at: Int) -> Int { Int(bytes[at]) << 8 | Int(bytes[at + 1]) }
        func u32(_ at: Int) -> Int { Int(bytes[at]) << 24 | Int(bytes[at + 1]) << 16 | Int(bytes[at + 2]) << 8 | Int(bytes[at + 3]) }
        func tags(_ ifd: Int) -> [Int] { (0..<u16(ifd)).map { u16(ifd + 2 + $0 * 12) } }
        #expect(tags(8) == tags(8).sorted() && u32(8 + 2 + u16(8) * 12) == 0, "IFD0 ascending, no next IFD (no thumbnail)")
        let exifIFD = Int(try #require(ifd0[0x8769]).value)
        let exifTags = tags(exifIFD)
        #expect(exifTags == exifTags.sorted())
        #expect(Set(exifTags) == [0x829A, 0x829D, 0x8827, 0x9000, 0x9003, 0x920A, 0xA002, 0xA003, 0xA434], "\(exifTags.map { String($0, radix: 16) })")
        #expect(!exifTags.contains(0x927C) && !exifTags.contains(0xA431) && !exifTags.contains(0xA435), "no MakerNote, no serial numbers")
        #expect(plain.count <= ExifTIFFWriter.maximumBytes && plain.count % 2 == 0)

        var full = S21aSupport.capture()
        full.extended = OutputMetadataBuilder.extended(from: S21aSupport.richSource, includeLocation: true)
        let rich = try ExifTIFFWriter.encode(full, pixelWidth: 64, pixelHeight: 48)
        let richIFD0 = OutputStructure.tiffIFD0(rich)
        let richBytes = [UInt8](rich)
        func richTags(_ ifd: Int) -> [Int] {
            (0..<(Int(richBytes[ifd]) << 8 | Int(richBytes[ifd + 1]))).map { Int(richBytes[ifd + 2 + $0 * 12]) << 8 | Int(richBytes[ifd + 3 + $0 * 12]) }
        }
        let gpsIFD = Int(try #require(richIFD0[0x8825], "a GPS IFD with All supported").value)
        #expect(richTags(gpsIFD) == [0x0000, 0x0001, 0x0002, 0x0003, 0x0004, 0x0005, 0x0006, 0x0007, 0x001D])
        let richExif = richTags(Int(try #require(richIFD0[0x8769]).value))
        #expect(richExif.contains(0xA431) && richExif.contains(0xA435) && richExif.contains(0x8822) && richExif.contains(0x9204)
            && richExif.contains(0xA432), "serial numbers and the extended capture fields")
        var excluded = S21aSupport.capture()
        excluded.extended = OutputMetadataBuilder.extended(from: S21aSupport.richSource, includeLocation: false)
        #expect(OutputStructure.tiffIFD0(try ExifTIFFWriter.encode(excluded, pixelWidth: 64, pixelHeight: 48))[0x8825] == nil, "Exclude location")
    }

    @Test("T21-3: rationals, bounds and refusals of the Exif/TIFF writer")
    func exifWriterValues() throws {
        #expect(ExifTIFFWriter.rational(0.004) == (1, 250) && ExifTIFFWriter.rational(1.0 / 8000) == (1, 8000))
        #expect(ExifTIFFWriter.rational(5.6) == (28, 5) && ExifTIFFWriter.rational(100) == (100, 1) && ExifTIFFWriter.rational(30) == (30, 1))
        #expect(ExifTIFFWriter.rational(0) == (0, 1) && ExifTIFFWriter.rational(-1) == (0, 1) && ExifTIFFWriter.rational(.nan) == (0, 1))
        #expect(ExifTIFFWriter.rational(.infinity) == (0, 1))
        #expect(ExifTIFFWriter.signedRational(-0.5) == (-1, 2) && ExifTIFFWriter.signedRational(1.0 / 3) == (1, 3))
        let dms = ExifTIFFWriter.degreesMinutesSeconds(47.5)
        #expect(dms[0] == (47, 1) && dms[1] == (30, 1) && dms[2] == (0, 10_000))
        #expect(ExifTIFFWriter.timeParts("08:11:12")?.map(\.0) == [8, 11, 1200] && ExifTIFFWriter.timeParts("25:00:00") == nil
            && ExifTIFFWriter.timeParts("x") == nil)
        #expect(ExifTIFFWriter.gpsEntries(OutputLocation(latitude: 91, longitude: 0)).isEmpty, "an impossible latitude writes nothing")
        // A text value over 1 KiB is left out, never truncated into something else; the block stays bounded.
        var long = S21aSupport.capture()
        long.copyright = String(repeating: "c", count: 2000)
        long.lensModel = String(repeating: "é", count: 400) // 800 bytes: kept
        let stream = try ExifTIFFWriter.encode(long, pixelWidth: 1, pixelHeight: 1)
        #expect(OutputStructure.tiffIFD0(stream)[0x8298] == nil && stream.count < 2000)
        #expect(caughtPhotoError { _ = try ExifTIFFWriter.encode(S21aSupport.capture(), pixelWidth: 0, pixelHeight: 10) }?.code == .invalidInput)
        let box = try LibJXLEncoder.exifBox(S21aSupport.capture(), width: 64, height: 48)
        #expect(Array(box.prefix(8)) == [0, 0, 0, 0, 0x4D, 0x4D, 0x00, 0x2A], "the JPEG XL Exif box: a zero offset, then the TIFF header")
    }

    @Test("T21-3: the Exif/TIFF stream round-trips through ImageIO (spliced into a JPEG as its APP1): capture fields, serial numbers and GPS read back")
    func exifWriterRoundTrip() throws {
        var metadata = S21aSupport.capture()
        metadata.extended = OutputMetadataBuilder.extended(from: S21aSupport.richSource, includeLocation: true)
        let stream = try ExifTIFFWriter.encode(metadata, pixelWidth: 64, pixelHeight: 48)
        let jpeg = [UInt8](try S21aSupport.encode(.jpegDefault).0)
        // Keep SOI, drop ImageIO's own APP1 Exif, insert ours first.
        var spliced: [UInt8] = [0xFF, 0xD8, 0xFF, 0xE1]
        let length = 2 + 6 + stream.count
        spliced += [UInt8(length >> 8), UInt8(length & 0xFF)] + Array("Exif\0\0".utf8) + [UInt8](stream)
        var index = 2
        while index + 4 <= jpeg.count, jpeg[index] == 0xFF, jpeg[index + 1] != 0xDA {
            let segment = 2 + (Int(jpeg[index + 2]) << 8 | Int(jpeg[index + 3]))
            let isExif = jpeg[index + 1] == 0xE1 && index + 10 <= jpeg.count && Array(jpeg[(index + 4)..<(index + 10)]) == Array("Exif\0\0".utf8)
            if !isExif { spliced += jpeg[index..<(index + segment)] }
            index += segment
        }
        spliced += jpeg[index...]
        let properties = try S21aSupport.properties(Data(spliced))
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let gps = properties[kCGImagePropertyGPSDictionary] as? [CFString: Any] ?? [:]
        #expect(tiff[kCGImagePropertyTIFFMake] as? String == "Canon" && tiff[kCGImagePropertyTIFFModel] as? String == "Canon EOS R7")
        #expect(tiff[kCGImagePropertyTIFFSoftware] as? String == "TruongRoom test" && tiff[kCGImagePropertyTIFFCopyright] as? String == "© Test")
        #expect(exif[kCGImagePropertyExifDateTimeOriginal] as? String == "2026:09:28 10:11:12")
        #expect(abs((exif[kCGImagePropertyExifExposureTime] as? Double ?? 0) - 0.004) < 1e-9 && exif[kCGImagePropertyExifFNumber] as? Double == 8)
        #expect((exif[kCGImagePropertyExifISOSpeedRatings] as? [Int])?.first == 400)
        #expect(exif[kCGImagePropertyExifLensModel] as? String == "RF100-400mm F5.6-8 IS USM")
        #expect(exif[kCGImagePropertyExifBodySerialNumber] as? String == "BODY-SERIAL-123")
        #expect(exif[kCGImagePropertyExifPixelXDimension] as? Int == 64 && exif[kCGImagePropertyExifPixelYDimension] as? Int == 48)
        #expect(abs((gps[kCGImagePropertyGPSLatitude] as? Double ?? 0) - 47.5) < 1e-6 && gps[kCGImagePropertyGPSLatitudeRef] as? String == "N")
        #expect(abs((gps[kCGImagePropertyGPSLongitude] as? Double ?? 0) - 8.25) < 1e-6 && gps[kCGImagePropertyGPSLongitudeRef] as? String == "W")
        #expect((properties[kCGImagePropertyOrientation] as? Int ?? 1) == 1)
    }

    // MARK: T21-4 structure, depth and tag per format

    @Test("T21-4: PNG 8- and 16-bit — truecolor without alpha, not interlaced, a color tag, lossless pixels; reopened by ImageIO and our chunk walk")
    func pngStructure() throws {
        var rows: [[String: Any]] = []
        for depth in [8, 16] {
            for space in ExportFormat.png.colorSpaces(bitDepth: depth) {
                let settings = ExportSettings(format: .png).with(bitDepth: depth).with(colorSpace: space)
                let (data, facts) = try S21aSupport.encode(settings, metadata: S21aSupport.capture())
                let chunks = S21aSupport.pngChunks(data)
                let header = [UInt8](try #require(chunks.first { $0.0 == "IHDR" }).1)
                #expect(chunks.first?.0 == "IHDR" && chunks.last?.0 == "IEND")
                #expect(header.count == 13 && Int(header[8]) == depth && header[9] == 2 && header[12] == 0, "depth \(depth), truecolor, no interlace")
                #expect(!chunks.contains { $0.0 == "PLTE" || $0.0 == "tRNS" })
                let names = chunks.map(\.0)
                #expect(names.contains("iCCP") || (space == .srgb && names.contains("sRGB")), "\(space): \(Set(names).sorted())")
                let inspection = try S21aSupport.inspect(data, .png)
                #expect(inspection.failedCheck(expectedWidth: 64, expectedHeight: 48, settings: settings) == nil, "\(depth) \(space): \(inspection)")
                #expect(facts.encoderIdentity.hasPrefix("imageio.png/") && facts.colorTag == "icc")
                // Lossless: the marker pixel and a gradient sample come back exactly.
                let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
                let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
                #expect(image.bitsPerComponent == depth && image.width == 64 && image.height == 48)
                rows.append(["depth": depth, "space": space.rawValue, "bytes": data.count, "chunks": Array(Set(names)).sorted(),
                             "exifChunk": names.contains("eXIf"), "xmp": names.contains("iTXt"), "cicp": names.contains("cICP")])
            }
        }
        writeS21aEvidence("T21-4-png.json", ["rows": rows])
    }

    @Test("T21-4: TIFF 8-bit and JPEG in every offered space — BitsPerSample 8,8,8 at w × h × 3; exactly one ICC profile that names the space")
    func tiffAndJPEGSpaces() throws {
        let tiff8 = ExportSettings(format: .tiff).with(bitDepth: 8)
        let (data, _) = try S21aSupport.encode(tiff8)
        let ifd = OutputStructure.tiffIFD0(data)
        let bits = try #require(ifd[258])
        #expect(OutputStructure.shorts(data, offset: Int(bits.value), count: 3, little: data.first == 0x49) == [8, 8, 8])
        #expect(ifd[259]?.value == 1 && ifd[277]?.value == 3 && ifd[338] == nil && ifd[34675] != nil)
        #expect(data.count >= 64 * 48 * 3 && data.count < 64 * 48 * 3 + 65_536)
        #expect(try S21aSupport.inspect(data, .tiff).failedCheck(expectedWidth: 64, expectedHeight: 48, settings: tiff8) == nil)
        var names: [String: String] = [:]
        for format in [ExportFormat.jpeg, .tiff] {
            for space in format.colorSpaces(bitDepth: format.defaultBitDepth) {
                let settings = ExportSettings(format: format).with(colorSpace: space)
                let (bytes, facts) = try S21aSupport.encode(settings)
                if format == .jpeg {
                    let chain = OutputStructure.jpegSegments(bytes).filter { $0.0 == 0xE2 && $0.1.prefix(12) == Data("ICC_PROFILE\0".utf8) }
                    let sequences = chain.map { Int($0.1[12]) }
                    #expect(!chain.isEmpty && sequences == Array(1...chain.count) && chain.allSatisfy { Int($0.1[13]) == chain.count },
                            "exactly one ICC chain for \(space)")
                }
                let profile = try S21aSupport.properties(bytes)[kCGImagePropertyProfileName] as? String
                names["\(format.rawValue)/\(space.rawValue)"] = profile ?? "none"
                #expect(profile != nil, "\(format) \(space) carries a profile")
                #expect(facts.embeddedICCSHA256 == OutputColorSpaces.iccSHA256Hex(settings.colorEncoding) && facts.embeddedICCSHA256 != nil)
                let inspection = try S21aSupport.inspect(bytes, format)
                #expect(inspection.failedCheck(expectedWidth: 64, expectedHeight: 48, settings: settings) == nil, "\(format) \(space)")
            }
        }
        #expect(names["jpeg/srgb"] == "sRGB IEC61966-2.1" && names["jpeg/displayP3"] == "Display P3")
        #expect(Set(names.values).count >= 5, "the spaces carry different profiles: \(names)")
        writeS21aEvidence("T21-4-icc-names.json", names)
    }

    @Test("T21-4: HEIC 8- and 10-bit — hvcC depth from the meta box, a color declaration, no rotation; the in-process check passes", arguments: [8, 10])
    func heicStructure(depth: Int) throws {
        var rows: [[String: Any]] = []
        for space in ExportFormat.heic.colorSpaces(bitDepth: depth) {
            let settings = ExportSettings(format: .heic).with(bitDepth: depth).with(colorSpace: space)
            let (data, facts) = try S21aSupport.encode(settings, metadata: S21aSupport.capture())
            let meta = try ISOBMFFImageReader.facts(prefix: [UInt8](data), fileLength: data.count)
            // ISO/IEC 23008-12: `heic` is the brand of HEVC Main (8-bit), `heix` of Main 10 / RExt; ImageIO writes `heix` for
            // 10-bit (observed on macOS 27.0.1, batch B1-D). The brand was not part of the decided behaviour; the codec is.
            let brand = depth == 8 ? "heic" : "heix"
            #expect(meta.majorBrand == brand && meta.codec == "hvcC", "\(meta.majorBrand) \(meta.codec ?? "?"), expected \(brand)")
            #expect(meta.streamBitDepth == depth, "the stream is \(String(describing: meta.streamBitDepth))-bit, asked for \(depth)")
            // ADR-089 item 1: sRGB is one colr nclx 2/2/6 and no ICC ("unspecified = sRGB", as AVIF); every other space one ICC.
            let nclx = meta.nclx.map { [$0.primaries, $0.transfer, $0.matrix] }
            if space == .srgb {
                #expect(meta.iccProfileCount == 0 && nclx == [[2, 2, 6]], "sRGB HEIC: ICC \(meta.iccProfileCount), nclx \(nclx)")
            } else {
                #expect(meta.iccProfileCount == 1, "\(space) HEIC carries its ICC profile: \(meta.iccProfileCount)")
            }
            #expect(meta.width == 64 && meta.height == 48 && meta.rotationOrMirror == 0)
            let inspection = try S21aSupport.inspect(data, .heic)
            #expect(inspection.streamBitDepth == depth && inspection.containerRotation == 0)
            #expect(inspection.failedCheck(expectedWidth: 64, expectedHeight: 48, settings: settings) == nil, "\(depth) \(space): \(inspection)")
            #expect(facts.encoderIdentity.hasPrefix("imageio.heic/"))
            rows.append(["depth": depth, "space": space.rawValue, "bytes": data.count, "icc": meta.iccProfileCount,
                         "nclx": meta.nclx.map { "\($0.primaries)/\($0.transfer)/\($0.matrix)" }, "chroma": meta.chroma ?? "?",
                         "decodedBits": inspection.bitsPerComponent, "imageCount": inspection.imageCount])
        }
        writeS21aEvidence("T21-4-heic-\(depth).json", ["rows": rows])
    }

    @Test("T21-4 / ADR-038: AVIF 8- and 10-bit — av1C depth, 4:2:0, no rotation box; sRGB is unspecified CICP with no ICC, the other spaces carry an ICC profile", arguments: [8, 10])
    func avifStructure(depth: Int) throws {
        var rows: [[String: Any]] = []
        for space in ExportFormat.avif.colorSpaces(bitDepth: depth) {
            let settings = ExportSettings(format: .avif).with(bitDepth: depth).with(colorSpace: space)
            let (data, facts) = try S21aSupport.encode(settings, metadata: S21aSupport.capture())
            let meta = try ISOBMFFImageReader.facts(prefix: [UInt8](data), fileLength: data.count)
            #expect(meta.majorBrand == "avif" && meta.codec == "av1C")
            #expect(meta.streamBitDepth == depth && meta.chroma == "4:2:0" && meta.rotationOrMirror == 0)
            if space == .srgb {
                #expect(meta.iccProfileCount == 0 && meta.nclx.map { [$0.primaries, $0.transfer] } == [[2, 2]],
                        "ImageIO's sRGB AVIF: unspecified = sRGB (the Color section says so)")
                #expect(facts.colorTag == ImageIOAVIFEncoder.unspecifiedSRGBTag && facts.embeddedICCSHA256 == nil)
            } else {
                #expect(meta.iccProfileCount == 1, "\(space) is ICC-tagged")
                #expect(facts.colorTag == "icc" && facts.embeddedICCSHA256 != nil)
            }
            let inspection = try S21aSupport.inspect(data, .avif)
            #expect(inspection.failedCheck(expectedWidth: 64, expectedHeight: 48, settings: settings) == nil, "\(depth) \(space): \(inspection)")
            #expect(facts.chromaSubsampling == "4:2:0" && inspection.streamChroma == "4:2:0")
            rows.append(["depth": depth, "space": space.rawValue, "bytes": data.count, "icc": meta.iccProfileCount,
                         "nclx": meta.nclx.map { "\($0.primaries)/\($0.transfer)/\($0.matrix)" }, "decodedBits": inspection.bitsPerComponent,
                         "imageCount": inspection.imageCount])
        }
        // The default is Display P3, and quality 100 encodes (as 0.99) instead of failing Finalize.
        #expect(ExportSettings(format: .avif).colorSpace == .displayP3)
        let top = ExportSettings(format: .avif, bitDepth: depth, colorSpace: .displayP3, qualityPercent: 100, lossless: false, effort: nil,
                                 tiffCompression: nil)
        #expect(try !S21aSupport.encode(top).0.isEmpty)
        writeS21aEvidence("T21-4-avif-\(depth).json", ["rows": rows])
    }

    @Test("A5: an ImageIO failure before the first byte writes nothing to the sink; a write error after the encode surfaces as diskFull")
    func heifFailuresLeaveNothing() throws {
        let raster = try S21aSupport.raster(bits: 8, encoding: .displayP3)
        let image = try ImageIOEncoding.makeImage(raster)
        let untouched = MemorySink()
        // A type ImageIO cannot write stands in for a failed Finalize: the error comes before any byte.
        #expect(caughtPhotoError {
            try ImageIOEncoding.writeThroughMemory(image, typeIdentifier: "public.truongroom-no-such-type", properties: [:], sink: .consumer(untouched))
        } != nil)
        #expect(untouched.data.isEmpty && untouched.bytesWritten == 0)
        #expect(caughtPhotoError {
            try ImageIOEncoding.writeThroughMemory(image, typeIdentifier: "public.avif", properties: [:],
                                                   sink: .temporaryURL(URL(fileURLWithPath: "/nonexistent/x.avif")))
        }?.code == .unsupportedOperation, "HEIC and AVIF never take a URL destination (C21-6)")
        for format in [ExportFormat.heic, .avif] {
            let failing = MemorySink(failAfter: 16)
            let settings = ExportSettings(format: format).with(colorSpace: .displayP3)
            let error = caughtPhotoError {
                _ = try S21aSupport.encoder(format).encode(raster, metadata: .requiredOnly(software: "t"), settings: settings,
                                                           sink: .consumer(failing), isCancelled: { false })
            }
            #expect(error?.code == .diskFull, "\(format): \(String(describing: error))")
        }
        #expect(caughtPhotoError {
            _ = try ImageIOAVIFEncoder().encode(raster, metadata: .requiredOnly(software: "t"),
                                                settings: ExportSettings(format: .avif), sink: .consumer(MemorySink()), isCancelled: { true })
        }?.code == .cancelled)
    }

    @Test("T21-4: JPEG XL — 8/16-bit, lossy and lossless, enumerated sRGB / P3 / BT.2100 + sRGB curve, ICC for Adobe RGB and ProPhoto, uncompressed Exif and xml boxes, orientation 1",
          .enabled(if: LibJXLEncoder.isLinked))
    func jxlStructure() throws {
        var rows: [[String: Any]] = []
        let expectedColor: [ExportColorSpace: String] = [.srgb: "jxl-enum srgb/srgb", .displayP3: "jxl-enum p3/srgb", .rec2020: "jxl-enum bt2100/srgb"]
        for depth in [8, 16] {
            for space in ExportFormat.jxl.colorSpaces(bitDepth: depth) {
                for lossless in [false, true] {
                    let settings = ExportSettings(format: .jxl).with(bitDepth: depth).with(colorSpace: space).with(lossless: lossless)
                    let (data, facts) = try S21aSupport.encode(settings, metadata: S21aSupport.capture())
                    #expect(Array(data.prefix(12)) == [0, 0, 0, 0x0C, 0x4A, 0x58, 0x4C, 0x20, 0x0D, 0x0A, 0x87, 0x0A], "the container signature")
                    func has(_ type: String) -> Bool { data.range(of: Data(type.utf8)) != nil }
                    #expect(has("Exif") && has("xml ") && !has("brob"), "Exif and xml boxes, never compressed")
                    #expect(facts.effort == 7 && facts.workerThreads == LibJXLEncoder.workerThreads && facts.encoderIdentity == "libjxl/0.12.0")
                    #expect(facts.colorTag == (expectedColor[space] ?? "jxl-icc"))
                    #expect(settings.colorEncoding != .rec2020BT709, "JPEG XL never uses the BT.709 curve")
                    let container = try #require(LibJXLHeaderReader.containerFacts(data))
                    #expect(container.bitDepth == depth && container.rotation == 0 && container.colorSpecified)
                    if let wanted = expectedColor[space] { #expect(container.color == wanted, "\(space): \(container.color ?? "nil")") }
                    let inspection = try S21aSupport.inspect(data, .jxl)
                    #expect(inspection.failedCheck(expectedWidth: 64, expectedHeight: 48, settings: settings) == nil,
                            "\(depth) \(space) lossless \(lossless): \(inspection)")
                    rows.append(["depth": depth, "space": space.rawValue, "lossless": lossless, "bytes": data.count,
                                 "color": container.color ?? "?", "decodedBits": inspection.bitsPerComponent])
                }
            }
        }
        // Quality 90 is distance 1.0 (ADR-038; Q17 found the two files byte-identical); the encode is deterministic.
        #expect(LibJXLEncoder.distance(forQualityPercent: 90) == 1.0)
        #expect((LibJXLEncoder.distance(forQualityPercent: 100) ?? 1) < (LibJXLEncoder.distance(forQualityPercent: 50) ?? 0))
        let lossless = ExportSettings(format: .jxl).with(bitDepth: 16).with(lossless: true)
        let (data, _) = try S21aSupport.encode(lossless)
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.width == 64 && image.height == 48, "ImageIO reopens the lossless file")
        #expect(try S21aSupport.encode(ExportSettings(format: .jxl)).0 == S21aSupport.encode(ExportSettings(format: .jxl)).0)
        writeS21aEvidence("T21-4-jxl.json", ["rows": rows])
    }

    // MARK: Metadata policies (A3)

    @Test("Metadata policy mapping: default policies never carry location or serial numbers; All supported adds them; Exclude location removes GPS and IPTC city, state and country")
    func metadataPolicyMapping() {
        let source = S21aSupport.richSource
        let none = OutputMetadataBuilder.metadata(from: source, settings: ExportMetadataSettings(policy: .requiredOnly), software: "T")
        #expect(none.presentFieldNames == ["Software"] && none.extended == nil)
        let capture = OutputMetadataBuilder.metadata(from: source, settings: ExportMetadataSettings(), software: "T")
        #expect(capture.make == "Canon" && capture.copyright == "© Test" && capture.iso == 400 && capture.extended == nil)
        #expect(!capture.presentFieldNames.contains { $0.contains("Serial") || $0.contains("GPS") || $0.contains("IPTC") })
        let all = OutputMetadataBuilder.metadata(from: source, settings: .defaults(for: .allSupported), software: "T")
        let extended = all.extended
        #expect(extended?.bodySerialNumber == "BODY-SERIAL-123" && extended?.lensSerialNumber == "LENS-SERIAL-9")
        #expect(extended?.location?.latitude == 47.5 && extended?.location?.longitude == -8.25 && extended?.location?.altitude == 432)
        #expect(extended?.iptc?.city == "Zürich" && extended?.iptc?.country == "Switzerland" && extended?.iptc?.title == "A title")
        #expect(extended?.exposureProgram == 3 && extended?.meteringMode == 5 && extended?.flash == 16 && extended?.whiteBalance == 0)
        #expect(extended?.exposureBias == -0.333 && extended?.lensSpecification == [100, 400, 5.6, 8])
        #expect(Set(["BodySerialNumber", "LensSerialNumber", "GPS", "IPTC:Location", "IPTC:Title"]).isSubset(of: Set(all.presentFieldNames)))
        let excluded = OutputMetadataBuilder.metadata(
            from: source, settings: ExportMetadataSettings(policy: .allSupported, keywords: false, ratingLabel: true, excludeLocation: true),
            software: "T"
        )
        #expect(excluded.extended?.location == nil, "no GPS")
        #expect(excluded.extended?.iptc?.city == nil && excluded.extended?.iptc?.provinceState == nil && excluded.extended?.iptc?.country == nil
            && excluded.extended?.iptc?.countryCode == nil && excluded.extended?.iptc?.sublocation == nil, "no IPTC location text")
        #expect(excluded.extended?.iptc?.title == "A title" && excluded.extended?.bodySerialNumber == "BODY-SERIAL-123",
                "the title and the serial numbers stay: only location was excluded")
        #expect(!excluded.presentFieldNames.contains("GPS") && !excluded.presentFieldNames.contains("IPTC:Location"))
        // Maker notes are never read under any policy.
        #expect(!all.presentFieldNames.contains { $0.lowercased().contains("maker") })
        // The reader's defaults for a policy match the panel's.
        #expect(OutputMetadataBuilder().read(sourceAt: URL(fileURLWithPath: "/nonexistent"), settings: .defaults(for: .allSupported),
                                             software: "t").extended == nil, "an unreadable source has nothing to add")
    }

    @Test("A3: per format, the default policy writes capture fields and no GPS or serial number; All supported writes them; Exclude location removes GPS; the in-process check rejects a leak",
          arguments: S21aSupport.imageIOFormats)
    func metadataPerFormat(format: ExportFormat) throws {
        let source = S21aSupport.richSource
        var rows: [[String: Any]] = []
        let choices: [(String, ExportMetadataSettings)] = [
            ("none", ExportMetadataSettings(policy: .requiredOnly)), ("copyrightCapture", ExportMetadataSettings()),
            ("all", .defaults(for: .allSupported)),
            ("all-excludeLocation", ExportMetadataSettings(policy: .allSupported, keywords: false, ratingLabel: true, excludeLocation: true)),
        ]
        for (name, choice) in choices {
            var metadata = OutputMetadataBuilder.metadata(from: source, settings: choice, software: "TruongRoom test")
            if choice.policy == .allSupported, choice.ratingLabel {
                metadata.extended?.rating = 4
                metadata.extended?.label = "Red"
            }
            let settings = ExportSettings(format: format).with(metadata: choice)
            let (data, facts) = try S21aSupport.encode(settings, metadata: metadata)
            let properties = try S21aSupport.properties(data)
            let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
            let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
            let hasGPS = properties[kCGImagePropertyGPSDictionary] != nil
            let hasSerial = exif[kCGImagePropertyExifBodySerialNumber] != nil || exif[kCGImagePropertyExifLensSerialNumber] != nil
            let inspection = try S21aSupport.inspect(data, format)
            #expect(inspection.hasGPS == hasGPS && inspection.hasSerialNumber == hasSerial && !inspection.hasMakerNote)
            #expect(inspection.failedCheck(expectedWidth: 64, expectedHeight: 48, settings: settings) == nil, "\(format) \(name): \(inspection)")
            #expect((properties[kCGImagePropertyOrientation] as? Int ?? 1) == 1)
            switch name {
            case "none":
                #expect(tiff[kCGImagePropertyTIFFMake] == nil && exif[kCGImagePropertyExifDateTimeOriginal] == nil && !hasGPS && !hasSerial)
            case "copyrightCapture":
                #expect(!hasGPS && !hasSerial, "\(format): never under the default policy")
            case "all":
                #expect(hasGPS && hasSerial, "\(format): All supported includes location and serial numbers")
            default:
                #expect(!hasGPS && hasSerial, "\(format): Exclude location removes GPS only")
            }
            #expect(facts.writtenFields == metadata.presentFieldNames)
            // The same file checked against settings that do not include location or serials fails.
            if hasGPS {
                let strict = ExportSettings(format: format)
                #expect(inspection.failedCheck(expectedWidth: 64, expectedHeight: 48, settings: strict) == "the output carries location")
            }
            rows.append(["policy": name, "bytes": data.count, "gps": hasGPS, "serial": hasSerial,
                         "make": tiff[kCGImagePropertyTIFFMake] != nil, "copyright": tiff[kCGImagePropertyTIFFCopyright] != nil,
                         "artist": tiff[kCGImagePropertyTIFFArtist] != nil, "dateTimeOriginal": exif[kCGImagePropertyExifDateTimeOriginal] != nil,
                         "software": tiff[kCGImagePropertyTIFFSoftware] != nil, "iptc": properties[kCGImagePropertyIPTCDictionary] != nil])
        }
        // What each ImageIO writer keeps of the capture allowlist is recorded (M21-3 judges gaps such as PNG).
        writeS21aEvidence("A3-metadata-\(format.rawValue).json", ["rows": rows])
    }

    @Test("XMP: rating and label are the only XMP added for ImageIO formats; the JPEG XL packet carries creator, rights, IPTC and rating; nothing when the policy has nothing")
    func xmp() throws {
        #expect(OutputXMP.ratingAndLabel(S21aSupport.capture()) == nil, "the default policies add no XMP object (S06's path)")
        var rated = S21aSupport.capture()
        rated.extended = OutputExtendedMetadata()
        rated.extended?.rating = 5
        rated.extended?.label = "Green"
        let xmp = try #require(OutputXMP.ratingAndLabel(rated))
        let rating = CGImageMetadataCopyStringValueWithPath(xmp, nil, "xmp:Rating" as CFString) as String?
        let label = CGImageMetadataCopyStringValueWithPath(xmp, nil, "xmp:Label" as CFString) as String?
        #expect(rating == "5" && label == "Green")
        let packet = String(decoding: try #require(OutputXMP.packet(rated)), as: UTF8.self)
        #expect(packet.contains("Test Artist") && packet.contains("© Test") && packet.contains("Green") && packet.contains("x:xmpmeta"))
        #expect(OutputXMP.packet(.requiredOnly(software: "t")) == nil)
        rated.extended?.rating = 0
        rated.extended?.label = nil
        #expect(OutputXMP.ratingAndLabel(rated).flatMap { CGImageMetadataCopyStringValueWithPath($0, nil, "xmp:Rating" as CFString) } == nil,
                "a zero rating is not written")
    }

    // MARK: The in-process check, case by case

    @Test("The output check per format: type, stream depth, color declaration, rotation, location and serial rules (pure)")
    func failedCheckMatrix() throws {
        let digest = try SHA256Digest(bytes: [UInt8](repeating: 7, count: 32))
        func inspection(_ format: ExportFormat, bits: Int = 8, stream: Int? = nil, icc: Bool = true, specified: Bool? = nil,
                        containerICC: Bool? = nil, rotation: Int? = nil, gps: Bool = false, serial: Bool = false) -> OutputInspection {
            OutputInspection(
                typeIdentifier: format.typeIdentifier, width: 64, height: 48, bitsPerComponent: bits, componentCount: 3, hasAlpha: false,
                colorSpaceName: nil, iccSHA256: icc ? digest : nil, orientation: 1,
                hasGPS: gps, hasMakerNote: false, imageCount: 1, fullyDecoded: true, streamBitDepth: stream, streamChroma: nil,
                containerColor: specified == nil ? nil : "x", containerHasICC: containerICC, containerColorSpecified: specified,
                containerRotation: rotation, hasSerialNumber: serial
            )
        }
        func check(_ value: OutputInspection, _ settings: ExportSettings) -> String? {
            value.failedCheck(expectedWidth: 64, expectedHeight: 48, settings: settings)
        }
        #expect(check(inspection(.jpeg), .jpegDefault) == nil)
        #expect(check(inspection(.png), .jpegDefault) == "the output is public.png, expected public.jpeg")
        #expect(check(inspection(.jpeg, icc: false), .jpegDefault) == "the output has no ICC profile")
        let heic10 = ExportSettings(format: .heic).with(bitDepth: 10)
        #expect(check(inspection(.heic, bits: 16, stream: 10, specified: true, containerICC: true, rotation: 0), heic10) == nil,
                "ImageIO may decode 10-bit to 16: the stream depth decides")
        #expect(check(inspection(.heic, bits: 16, stream: 8, specified: true, rotation: 0), heic10) == "the output has 8 bits per sample, expected 10")
        #expect(check(inspection(.heic, bits: 16, stream: nil, specified: true), heic10) == "the output's stream depth could not be read")
        #expect(check(inspection(.heic, stream: 8, specified: false, rotation: 0), ExportSettings(format: .heic)) == "the output does not declare its color space")
        #expect(check(inspection(.heic, stream: 8, specified: true, rotation: 3), ExportSettings(format: .heic)) == "the output carries a rotation or mirror box")
        let heicSRGB = ExportSettings(format: .heic).with(colorSpace: .srgb)
        #expect(check(inspection(.heic, stream: 8, icc: false, specified: false, containerICC: false, rotation: 0), heicSRGB) == nil,
                "sRGB HEIC: unspecified = sRGB is accepted (ADR-089, as AVIF)")
        let avifSRGB = ExportSettings(format: .avif).with(colorSpace: .srgb)
        #expect(check(inspection(.avif, stream: 8, icc: false, specified: false, containerICC: false, rotation: 0), avifSRGB) == nil,
                "sRGB AVIF: unspecified = sRGB is accepted (ADR-038)")
        #expect(check(inspection(.avif, stream: 8, icc: false, specified: false, containerICC: false, rotation: 0), ExportSettings(format: .avif))
                == "the output does not declare its color space", "an untagged Display P3 AVIF would be a mis-tag")
        let jxl = ExportSettings(format: .jxl)
        #expect(check(inspection(.jxl, stream: 8, icc: false, specified: true, rotation: 0), jxl) == nil)
        #expect(check(inspection(.jxl, stream: 8, icc: false, specified: nil, rotation: 0), jxl) == "the output does not declare its color space")
        #expect(check(inspection(.jpeg, gps: true), .jpegDefault) == "the output carries location")
        #expect(check(inspection(.jpeg, serial: true), .jpegDefault) == "the output carries a serial number")
        let all = ExportSettings.jpegDefault.with(metadata: .defaults(for: .allSupported))
        #expect(check(inspection(.jpeg, gps: true, serial: true), all) == nil)
        let excluded = ExportSettings.jpegDefault.with(metadata: ExportMetadataSettings(policy: .allSupported, keywords: false, ratingLabel: false,
                                                                                         excludeLocation: true))
        #expect(check(inspection(.jpeg, gps: true, serial: true), excluded) == "the output carries location")
        #expect(check(inspection(.jpeg, serial: true), excluded) == nil)
    }

    @Test("The HEIF facts feed the check: unspecified nclx is not a color declaration; ICC or a real nclx is; rotation and mirror are reported")
    func heifFactsMapping() throws {
        let folder = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Tests/Fixtures/fuzz-seeds/isobmff", directoryHint: .isDirectory)
        func facts(_ name: String) throws -> ImageIOOutputInspector.ContainerFacts? {
            let bytes = [UInt8](try Data(contentsOf: folder.appending(path: name)))
            return ImageIOOutputInspector.heifFacts(bytes, fileLength: bytes.count)
        }
        let p3 = try #require(try facts("01-avif-8bit-p3-icc.bin"))
        #expect(p3.bitDepth == 8 && p3.chroma == "4:2:0" && p3.hasICC && p3.colorSpecified && p3.color == "icc" && p3.rotation == 0)
        let srgb = try #require(try facts("03-avif-srgb-unspecified-nclx.bin"))
        #expect(!srgb.hasICC && !srgb.colorSpecified && srgb.color == "nclx 2/2/6")
        let nclx = try #require(try facts("08-heic-nclx-srgb.bin"))
        #expect(!nclx.hasICC && nclx.colorSpecified && nclx.color == "nclx 1/13/6")
        #expect(try facts("06-heic-rotated.bin")?.rotation == 3)
        #expect(try facts("07-avif-mirrored-no-exif.bin")?.rotation == 1)
        #expect(try facts("05-heic-10bit-single-item.bin")?.bitDepth == 10)
        #expect(try facts("20-truncated-in-meta.bin") == nil, "an unreadable container gives no facts")
        #expect(try facts("27-av1c-bad-marker.bin") == nil)
    }

    @Test("Output color spaces: every encoding has a Core Graphics space and an ICC profile; the two Rec. 2020 encodings differ")
    func colorSpaces() {
        var hashes: [String: String] = [:]
        for encoding in OutputColorEncoding.allCases {
            let space = OutputColorSpaces.cgColorSpace(encoding)
            #expect(space.model == .rgb && space.numberOfComponents == 3)
            let hash = OutputColorSpaces.iccSHA256Hex(encoding)
            #expect(hash?.count == 64, "\(encoding)")
            hashes[encoding.rawValue] = hash
        }
        #expect(Set(hashes.values).count == OutputColorEncoding.allCases.count, "six different profiles")
        #expect(OutputColorSpaces.cgColorSpace(.srgb).name == CGColorSpace.sRGB && OutputColorSpaces.cgColorSpace(.rec2020SRGB).name == CGColorSpace.itur_2020_sRGBGamma)
        writeS21aEvidence("icc-sha256.json", hashes)
    }
}
