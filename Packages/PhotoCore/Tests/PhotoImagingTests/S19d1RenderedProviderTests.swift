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

/// The synthetic fixtures of Tests/Fixtures/rendered and what their generator (stdlib Python,
/// its own arithmetic) says about them: an independent reference for every test below.
enum RenderedFixtures {
    static let folder = repositoryRoot.appending(path: "Tests/Fixtures/rendered", directoryHint: .isDirectory)

    struct Expected: Decodable {
        struct Sample: Decodable {
            let x: Int
            let y: Int
            let patch: String
        }

        struct Layout: Decodable {
            let width: Int
            let height: Int
            let samples: [Sample]
        }

        struct File: Decodable {
            let decodability: String
            let format: String
            let bytes: Int
            let bits: Int?
            let tagged: Bool?
            let notes: [String]?
            let profile: String?
            let primaries: String?
            let orientation: Int?
            let lossy: Bool?
            let gray: Bool?
            let bomb: Bool?
            let images: Int?
            let pixels: Int?
        }

        let width: Int
        let height: Int
        let patches: [String: [Int]]
        let patchCenters: [String: [Int]]
        let linearRec2020: [String: [String: [Double]]]
        let orientations: [String: Layout]
        let files: [String: File]
    }

    static let expected: Expected = try! JSONDecoder().decode(Expected.self, from: Data(contentsOf: folder.appending(path: "expected.json")))

    static func url(_ name: String) -> URL { folder.appending(path: name) }

    /// Decodable, non-bomb fixtures in a stable order.
    static var decodable: [(name: String, file: Expected.File)] {
        expected.files.filter { $0.value.decodability == "decodable" }.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }

    /// The expected linear Rec.2020 value of a patch for a file's primaries ("srgb" or "p3").
    static func linear(_ patch: String, primaries: String?) -> [Double] {
        expected.linearRec2020[primaries ?? "srgb"]![patch]!
    }

    /// The patch whose expected color is nearest to `rgb`.
    static func nearestPatch(_ rgb: [Double], primaries: String?) -> String {
        expected.patches.keys.min { a, b in distance(rgb, linear(a, primaries: primaries)) < distance(rgb, linear(b, primaries: primaries)) }!
    }

    static func distance(_ a: [Double], _ b: [Double]) -> Double {
        zip(a, b).reduce(0) { $0 + ($1.0 - $1.1) * ($1.0 - $1.1) }
    }

    /// A per-run folder under TestWork (never the fixtures folder) for mutated copies.
    static func scratch(_ name: String) throws -> URL {
        let folder = repositoryRoot.appending(path: "TestWork/S19d1/package-tests/\(name)-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
}

/// The same generator as PhotoParsersTests' mutation suite (fixed seeds, reproducible).
struct RenderedTestRNG: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// One mutation: bit flips, byte sets, a truncation, a duplicated slice or a 4-byte big value.
    mutating func mutate(_ input: [UInt8]) -> [UInt8] {
        var bytes = input
        for _ in 0..<(1 + Int(next() % 3)) where !bytes.isEmpty {
            let position = Int(next() % UInt64(bytes.count))
            switch next() % 6 {
            case 0: bytes[position] ^= UInt8(1 << (next() % 8))
            case 1: bytes[position] = UInt8(truncatingIfNeeded: next())
            case 2: bytes = Array(bytes.prefix(max(1, position)))
            case 3:
                let end = min(bytes.count, position + 1 + Int(next() % 24))
                bytes.insert(contentsOf: bytes[position..<end], at: end)
            case 4:
                // Large declared numbers (sizes, counts, offsets) in either byte order.
                let patterns: [[UInt8]] = [[0xFF, 0xFF, 0xFF, 0x7F], [0x7F, 0xFF, 0xFF, 0xFF], [0x00, 0x00, 0x40, 0x00], [0x00, 0x40, 0x00, 0x00]]
                let pattern = patterns[Int(next() % UInt64(patterns.count))]
                for (offset, byte) in pattern.enumerated() where position + offset < bytes.count { bytes[position + offset] = byte }
            default: bytes.remove(at: position)
            }
        }
        return bytes
    }
}

/// S19d-1 header-only behavior (no GPU): inspection of every fixture, the provider registry's
/// kind probe, import metadata, file previews and the decompression-bomb refusals.
@Suite("S19d-1 rendered provider: inspection, kinds, previews, bombs (header only)", .serialized)
struct S19d1RenderedInspectionTests {
    static let expected = RenderedFixtures.expected
    static let rawFixture = repositoryRoot.appending(path: "Tests/Fixtures/orientation/orientation-1.dng")
    static let refusedReasons: Set<RawUnsupportedReason> = [.renderedInvalidSize, .renderedUndecodable, .renderedTooManyPixels]

    @Test("The committed fixtures are the generator's files (32 generated and 2 HEIC files, with their recorded sizes)")
    func fixturesPresent() throws {
        #expect(Self.expected.files.count == 34 && Self.expected.width == 64 && Self.expected.height == 32)
        for (name, file) in Self.expected.files {
            let size = try FileManager.default.attributesOfItem(atPath: RenderedFixtures.url(name).path(percentEncoded: false))[.size] as? Int
            #expect(size == file.bytes, "\(name)")
            if file.bomb == true { #expect(file.bytes < 64 * 1024, "\(name) is a tiny file") }
        }
    }

    @Test("Inspection of every fixture: Supported, or Unsupported with exactly the generator's reason; depth, profile, notes and image count")
    func inspection() throws {
        for (name, file) in Self.expected.files.sorted(by: { $0.key < $1.key }) {
            let result = RenderedSourceInspector.inspect(RenderedFixtures.url(name))
            let contract = ImageIORenderedProvider.inspection(result)
            #expect(contract.providerID == "imageio-rendered" && contract.isRenderedSource && contract.decodability == result.decodability, "\(name)")
            switch file.decodability {
            case "decodable":
                let header = try #require(result.header, "\(name)")
                #expect(result.decodability == .decodable, "\(name): \(result.decodability)")
                #expect(header.pixelWidth == 64 && header.pixelHeight == 32 && header.format.rawValue == file.format, "\(name)")
                #expect(header.bitsPerComponent == file.bits, "\(name) depth \(header.bitsPerComponent)")
                #expect(header.colorModel == (file.gray == true ? "Gray" : "RGB"), "\(name) model \(header.colorModel ?? "nil")")
                if let tagged = file.tagged { #expect(header.isUntagged == !tagged, "\(name) profile \(header.profileName ?? "nil")") }
                if let profile = file.profile { #expect(header.profileName == profile, "\(name)") }
                #expect(header.orientation == (file.orientation ?? 1), "\(name)")
                #expect(header.imageCount == (file.images ?? 1), "\(name)")
                #expect(contract.rendered?.notes.map(\.rawValue) == (file.notes ?? []), "\(name) notes \(contract.rendered?.notes ?? [])")
                #expect(contract.supportedDecoderVersions == ["1"] && contract.defaultDecoderVersion == "1", "\(name)")
                #expect(contract.nativeWidth == 64 && contract.nativeHeight == 32 && contract.providerOrientation == header.orientation, "\(name)")
                #expect(contract.control("renderedAssumedSRGB")?.value == (header.isUntagged ? 1 : 0), "\(name)")
                #expect(contract.control("renderedBitsPerComponent")?.value == Double(header.bitsPerComponent), "\(name)")
            case "refused":
                guard case .unsupported(let reason) = result.decodability else {
                    Issue.record("\(name) must not be decodable")
                    continue
                }
                #expect(Self.refusedReasons.contains(reason), "\(name): \(reason)")
                #expect(contract.supportedDecoderVersions.isEmpty && contract.controls.isEmpty, "\(name)")
            default:
                let reason = try #require(RawUnsupportedReason(rawValue: file.decodability), "\(name): unknown expectation")
                #expect(result.decodability == .unsupported(reason), "\(name): \(result.decodability)")
                #expect(reason.isRenderedReason && contract.supportedDecoderVersions.isEmpty && contract.controls.isEmpty, "\(name)")
                if let pixels = file.pixels { #expect(result.header?.pixelCount == pixels, "\(name)") }
            }
        }
        // A file ImageIO reads no type from.
        let scratch = try RenderedFixtures.scratch("inspect")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let text = scratch.appending(path: "notes.jpg")
        try Data("not an image".utf8).write(to: text)
        let unreadable = RenderedSourceInspector.inspect(text)
        #expect(unreadable.header == nil && unreadable.decodability == .unsupported(.renderedUndecodable))
        #expect(RenderedSourceInspector.inspect(scratch.appending(path: "missing.png")).decodability == .unsupported(.renderedUndecodable))
    }

    @Test("Limits are checked on the real header: the pixel cap and the memory estimate refuse ordinary small files when set low")
    func injectedLimits() {
        let file = RenderedFixtures.url("rgb16-srgb.png") // 64 × 32, 16-bit: 2048 pixels, estimate 32768 bytes
        #expect(RenderedSourceInspector.inspect(file, limits: RenderedLimits(maximumPixels: 2047, memoryCeilingBytes: 1 << 30)).decodability
            == .unsupported(.renderedTooManyPixels))
        #expect(RenderedSourceInspector.inspect(file, limits: RenderedLimits(maximumPixels: 2048, memoryCeilingBytes: 32_767)).decodability
            == .unsupported(.renderedOverMemoryEstimate))
        #expect(RenderedSourceInspector.inspect(file, limits: RenderedLimits(maximumPixels: 2048, memoryCeilingBytes: 32_768)).decodability == .decodable)
        #expect(RenderedSourceInspector.inspect(file, limits: RenderedLimits(maximumDimension: 63, memoryCeilingBytes: 1 << 30)).decodability
            == .unsupported(.renderedInvalidSize))
        let standard = RenderedSourceInspector.standardLimits
        #expect(standard.maximumPixels == 268_435_456 && standard.memoryCeilingBytes == (8 << 30) - (512 << 20) /* ADR-106: the 8 GiB editing budget less the refusal margin */)
    }

    @Test("Provider selection is by the type ImageIO reads, never the extension: rendered, camera RAW, unknown")
    func kindProbe() throws {
        for (name, _) in Self.expected.files {
            #expect(SourceKindProbe.kind(of: RenderedFixtures.url(name)) == .rendered, "\(name)")
        }
        #expect(SourceKindProbe.kind(of: Self.rawFixture) == .raw, "the synthetic DNG is a camera RAW type")
        let scratch = try RenderedFixtures.scratch("kind")
        defer { try? FileManager.default.removeItem(at: scratch) }
        // A JPEG named like a RAW file is still a rendered file; a RAW named .jpg is still RAW.
        let jpegNamedRaw = scratch.appending(path: "IMG_0001.CR3")
        try FileManager.default.copyItem(at: RenderedFixtures.url("rgb8-untagged.jpg"), to: jpegNamedRaw)
        #expect(SourceKindProbe.kind(of: jpegNamedRaw) == .rendered)
        let rawNamedJPEG = scratch.appending(path: "IMG_0002.jpg")
        try FileManager.default.copyItem(at: Self.rawFixture, to: rawNamedJPEG)
        #expect(SourceKindProbe.kind(of: rawNamedJPEG) == .raw)
        let text = scratch.appending(path: "notes.CR3")
        try Data("not a raw".utf8).write(to: text)
        // ImageIO reads no image type from text (or only guesses one from the name): never "rendered",
        // so such a file keeps going to the RAW provider's Tier C state as before.
        #expect(SourceKindProbe.kind(of: text) != .rendered)
        #expect(SourceKindProbe.kind(ofTypeIdentifier: nil) == .unknown)
        #expect(SourceKindProbe.kind(ofTypeIdentifier: "com.canon.cr3-raw-image") == .raw)
        #expect(SourceKindProbe.kind(ofTypeIdentifier: "com.adobe.raw-image") == .raw)
        #expect(SourceKindProbe.kind(ofTypeIdentifier: "public.heic") == .rendered)
        #expect(SourceKindProbe.kind(ofTypeIdentifier: "com.example.not-a-registered-type") == .rendered)
    }

    @Test("Import metadata: JPEG, TIFF and PNG are photos of kind rendered when ImageIO reads a size, whatever Develop will say; RAW stays RAW")
    func importMetadata() throws {
        let reader = ImageIOMetadataReader()
        func photo(_ name: String) -> SourceImageMetadata? {
            if case .photo(let metadata) = reader.readMetadata(at: RenderedFixtures.url(name)) { return metadata }
            return nil
        }
        let png = try #require(photo("rgb8-srgb.png"))
        #expect(png.mediaKind == .rendered && png.width == 64 && png.height == 32 && png.typeIdentifier == "public.png" && png.orientation == 1)
        #expect(png.captureTime == nil && png.model == nil)
        #expect(photo("orientation-6.tif")?.orientation == 6 && photo("rgb8-srgb-orientation-6.jpg")?.orientation == 6)
        #expect(photo("rgb8-untagged.jpg")?.typeIdentifier == "public.jpeg" && photo("rgb16-srgb.tif")?.typeIdentifier == "public.tiff")
        #expect(photo("rgb8-p3.heic")?.typeIdentifier == "public.heic" && photo("rgb8-p3.heic")?.mediaKind == .rendered)
        // Unsupported-in-Develop variants are still imported (S19 brief 5.5: like a Tier C RAW).
        for name in ["cmyk8.jpg", "cmyk8.tif", "rgba8-alpha.png", "indexed8.png", "float32.tif", "bomb-20000x20000-1bit.png", "bomb-20000x20000-1bit.tif"] {
            #expect(photo(name)?.mediaKind == .rendered, "\(name)")
        }
        #expect(photo("bomb-20000x20000-1bit.png")?.width == 20_000)
        // A header that declares a size ImageIO does not report is not a photo at all.
        for name in ["bomb-60000x60000-nodata.png", "bomb-50000x50000-nodata.tif"] {
            let result = reader.readMetadata(at: RenderedFixtures.url(name))
            #expect(result == .unsupported(.invalidDimensions) || result == .unsupported(.unreadable), "\(name): \(result)")
        }
        guard case .photo(let raw) = reader.readMetadata(at: Self.rawFixture) else {
            Issue.record("the synthetic DNG must still import as RAW")
            return
        }
        #expect(raw.mediaKind == .raw)
    }

    @Test("File previews: a bounded upright ImageIO thumbnail labeled 'file preview' for rendered files, also CMYK and transparent ones; none for a bomb; RAW keeps its camera preview")
    func filePreviews() throws {
        let reader = FilePreviewReader()
        let plain = reader.preview(at: RenderedFixtures.url("rgb8-srgb.png"), maxPixelSize: 512)
        #expect(plain.kind == .filePreview && plain.image?.width == 64 && plain.image?.height == 32, "never upscaled")
        let small = reader.preview(at: RenderedFixtures.url("rgb16-srgb.tif"), maxPixelSize: 32)
        #expect(small.image.map { max($0.width, $0.height) } == 32, "bounded by maxPixelSize")
        let rotated = reader.preview(at: RenderedFixtures.url("orientation-6.tif"), maxPixelSize: 512)
        #expect(rotated.image?.width == 32 && rotated.image?.height == 64, "the grid preview is upright (ImageIO's transform, as for RAW)")
        for name in ["cmyk8.jpg", "cmyk8.tif", "indexed8.png", "rgba8-alpha.png", "float32.tif"] {
            let preview = reader.preview(at: RenderedFixtures.url(name), maxPixelSize: 512)
            let image = try #require(preview.image, "\(name) has a labeled file preview")
            #expect(preview.kind == .filePreview && image.width == 64 && image.height == 32, "\(name)")
            if name != "rgba8-alpha.png", name != "float32.tif" {
                #expect(image.colorSpace?.model == .rgb && image.bitsPerComponent == 8, "\(name): \(String(describing: image.colorSpace?.model))")
            }
        }
        let before = MetalRenderContext.physicalFootprint()
        for (name, file) in Self.expected.files where file.bomb == true {
            let preview = reader.preview(at: RenderedFixtures.url(name), maxPixelSize: 512)
            #expect(preview.kind == .filePreview && preview.image == nil, "\(name): never decoded")
            #expect(!RenderedSourceInspector.inspect(RenderedFixtures.url(name)).decodability.isDecodable, "\(name)")
        }
        let grown = MetalRenderContext.physicalFootprint() - before
        #expect(grown < 64 << 20, "inspecting and previewing the bombs grew the footprint by \(grown) bytes")
        let raw = reader.preview(at: Self.rawFixture, maxPixelSize: 512)
        #expect(raw.kind == .cameraPreview)
        let missing = reader.preview(at: RenderedFixtures.folder.appending(path: "does-not-exist.jpg"), maxPixelSize: 512)
        #expect(missing.kind == .cameraPreview && missing.image == nil)
    }

    /// ADR-093.2/.3: the CC0 Xiaomi HM NOTE 1LTE DNG (raw.pixls.us 3974, Git-ignored lab download, SHA-256 checked by
    /// Scripts/test-unit.sh before it sets `TR_S19D1_REAL_DNG`).
    static let realDNG = ProcessInfo.processInfo.environment["TR_S19D1_REAL_DNG"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }

    @Test("A real camera DNG (CC0 phone DNG) is classified RAW on every path: kind, DNGVersion in IFD0, camera preview, import metadata",
          .enabled(if: realDNG != nil, "needs TR_S19D1_REAL_DNG (NOT RUN otherwise)"))
    func realDNGIsRaw() throws {
        let url = try #require(Self.realDNG)
        #expect(SourceKindProbe.kind(of: url) == .raw)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let head = try #require(try handle.read(upToCount: 1 << 20))
        #expect(TIFFDNGProbe.hasDNGVersion([UInt8](head)), "a real DNG carries DNGVersion in IFD0")
        #expect(FilePreviewReader().preview(at: url, maxPixelSize: 512).kind == .cameraPreview)
        // Import takes the RAW path and the file imports (B1-E follow-up, fix list item 2). ImageIO types it a camera RAW
        // but declares no size (measured on macOS 27.0.1: its RAW engine does not decode this phone's DNG, and neither
        // does CIRAWFilter: native size 0, decoder "None"), so the size is the provider's native size when it has one, else
        // the one the DNG's IFDs declare: ImageWidth × ImageLength of IFD0, 4208 × 3120 (ExifTool 13, read independently;
        // no DefaultCropSize). It then imports like a Tier C RAW; Develop's own inspection decides whether it renders.
        let result = ImageIOMetadataReader().readMetadata(at: url)
        guard case .photo(let metadata) = result else {
            Issue.record("the real DNG must import as a photo: \(result)")
            return
        }
        #expect(metadata.mediaKind == .raw && metadata.typeIdentifier == SourceKindProbe.dngTypeIdentifier)
        let native = CIRAWFilter(imageURL: url)?.nativeSize ?? .zero
        if native.width >= 1, native.height >= 1 {
            #expect(metadata.width == Int(native.width.rounded()) && metadata.height == Int(native.height.rounded()), "the provider's size")
            #expect(metadata.sizeSource == .rawProvider)
        } else {
            #expect(metadata.width == 4208 && metadata.height == 3120, "\(metadata.width) x \(metadata.height)")
            // ADR-098 item 8: Apple's engine declares no size, so the photo is catalogued as an Unsupported RAW.
            #expect(metadata.sizeSource == .dngDeclared && metadata.sizeSource.appleCannotDecode)
        }
        #expect(metadata.make == "Xiaomi" && metadata.model == "HM NOTE 1LTE")
    }

    @Test("A camera RAW whose ImageIO properties declare no size takes the fallback size; a rendered file never does; none stays refused")
    func rawSizeFallbackMapping() throws {
        let properties: [CFString: Any] = [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Xiaomi"] as [CFString: Any]]
        typealias Fallback = ImageIOMetadataReader.RawFallbackSize
        let raw = ImageIOMetadataReader.metadata(from: properties, typeIdentifier: SourceKindProbe.dngTypeIdentifier) {
            Fallback(width: 4208, height: 3120, source: .dngDeclared)
        }
        guard case .photo(let metadata) = raw else {
            Issue.record("\(raw)")
            return
        }
        #expect(metadata.width == 4208 && metadata.height == 3120 && metadata.mediaKind == .raw && metadata.make == "Xiaomi")
        #expect(metadata.sizeSource == .dngDeclared, "ADR-098 item 8: where the size came from is kept")
        let provider = ImageIOMetadataReader.metadata(from: properties, typeIdentifier: SourceKindProbe.dngTypeIdentifier) {
            Fallback(width: 4208, height: 3120, source: .rawProvider)
        }
        if case .photo(let m) = provider { #expect(m.sizeSource == .rawProvider) } else { Issue.record("\(provider)") }
        #expect(ImageIOMetadataReader.metadata(from: properties, typeIdentifier: "com.canon.cr2-raw-image") { nil } == .unsupported(.invalidDimensions))
        #expect(ImageIOMetadataReader.metadata(from: properties, typeIdentifier: SourceKindProbe.dngTypeIdentifier) {
            Fallback(width: 0, height: 10, source: .dngDeclared)
        } == .unsupported(.invalidDimensions), "the fallback size is checked like a declared one")
        var asked = false
        let rendered = ImageIOMetadataReader.metadata(from: properties, typeIdentifier: "public.png", mediaKind: .rendered) {
            asked = true
            return Fallback(width: 64, height: 32, source: .dngDeclared)
        }
        #expect(rendered == .unsupported(.invalidDimensions) && !asked, "a rendered file keeps ImageIO's size rule")
        var declared = properties
        declared[kCGImagePropertyPixelWidth] = 6000
        declared[kCGImagePropertyPixelHeight] = 4000
        let sized = ImageIOMetadataReader.metadata(from: declared, typeIdentifier: SourceKindProbe.dngTypeIdentifier) {
            asked = true
            return Fallback(width: 1, height: 1, source: .dngDeclared)
        }
        if case .photo(let m) = sized { #expect(m.width == 6000 && m.height == 4000 && !asked && m.sizeSource == .imageIO) } else { Issue.record("\(sized)") }
        // The provider route on real files: the project-made DNG fixture (decoded by CIRAWFilter) has the provider's size;
        // a file the provider cannot read has none. (CIRAWFilter also opens rendered files such as PNG and reports their size;
        // the reader asks it only for a camera RAW type, see the mapping above.)
        let fixture = ImageIOMetadataReader.rawSizeWithoutImageIO(url: Self.rawFixture, typeIdentifier: SourceKindProbe.dngTypeIdentifier)
        #expect(fixture?.width == 256 && fixture?.height == 192 && fixture?.source == .rawProvider, "\(String(describing: fixture))")
        let scratch = try RenderedFixtures.scratch("raw-size")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let text = scratch.appending(path: "notes.dng")
        try Data("not a raw".utf8).write(to: text)
        #expect(ImageIOMetadataReader.rawSizeWithoutImageIO(url: text, typeIdentifier: SourceKindProbe.dngTypeIdentifier) == nil)
    }

    @Test("Mutation (header only): 3,000 seeded mutants of the small fixtures are inspected, read as metadata and previewed without a crash, within a bounded footprint")
    func headerMutations() throws {
        let scratch = try RenderedFixtures.scratch("mutate-header")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let seeds = try ["rgb8-srgb.png", "rgb16-srgb.png", "indexed8.png", "rgba8-alpha.png", "rgb8-untagged.tif", "two-pages.tif", "cmyk8.tif",
                         "rgb8-untagged.jpg", "rgb8-p3.jpg", "rgb8-srgb-orientation-6.jpg", "cmyk8.jpg", "bomb-50000x50000-nodata.tif"]
            .map { (name: $0, bytes: [UInt8](try Data(contentsOf: RenderedFixtures.url($0)))) }
        // Tight limits: a mutant that declares a large image is refused before any decode.
        let limits = RenderedLimits(maximumPixels: 1 << 20, memoryCeilingBytes: 64 << 20)
        let previews = FilePreviewReader(limits: limits)
        let metadata = ImageIOMetadataReader()
        var rng = RenderedTestRNG(state: 0x19D1_0001)
        let baseline = MetalRenderContext.physicalFootprint()
        var peak = baseline
        var tally = (decodable: 0, unsupported: 0, previews: 0, photos: 0)
        for iteration in 0..<3000 {
            let seed = seeds[iteration % seeds.count]
            let file = scratch.appending(path: "m-\(iteration % 8).\((seed.name as NSString).pathExtension)")
            try Data(rng.mutate(seed.bytes)).write(to: file)
            let result = RenderedSourceInspector.inspect(file, limits: limits)
            if result.decodability.isDecodable {
                tally.decodable += 1
                let header = try #require(result.header)
                #expect(header.pixelCount <= limits.maximumPixels && header.pixelWidth >= 1 && header.pixelHeight >= 1)
            } else {
                tally.unsupported += 1
            }
            let preview = previews.preview(at: file, maxPixelSize: 64)
            if let image = preview.image {
                tally.previews += 1
                #expect(max(image.width, image.height) <= 64)
            }
            if case .photo(let photo) = metadata.readMetadata(at: file) {
                tally.photos += 1
                #expect(SourceImageMetadata.dimensionsAreValid(width: photo.width, height: photo.height))
            }
            if iteration % 50 == 0 { peak = max(peak, MetalRenderContext.physicalFootprint()) }
        }
        peak = max(peak, MetalRenderContext.physicalFootprint())
        print("S19d-1 header mutations \(tally) footprint growth \(peak - baseline) bytes")
        #expect(tally.decodable > 0 && tally.unsupported > 0, "\(tally)")
        #expect(peak - baseline < 256 << 20, "footprint grew by \(peak - baseline) bytes")
    }
}

/// S19d-1 decodes (GPU; needs the kernel libraries from Scripts/test-unit.sh): color through
/// the embedded profile or assumed sRGB against the generator's reference, our orientation
/// transform, the bounded fit, the admitted full decode, refusals before decode, mutations
/// at the provider boundary, and the engine's registry, preview keys and export path.
@Suite("S19d-1 rendered provider: decode, color, orientation, export (GPU)", .serialized)
struct S19d1RenderedDecodeTests {
    static let expected = RenderedFixtures.expected
    static let renderContext = try! MetalRenderContext(computeLibraryURL: photoImagingComputeMetallib)
    static let provider = ImageIORenderedProvider(renderContext: renderContext)

    struct Decoded {
        let lease: SurfaceLease
        let pixels: [Float16]

        func rgb(_ x: Int, _ y: Int) -> [Double] {
            let index = (y * lease.descriptor.width + x) * 4
            return [Double(pixels[index]), Double(pixels[index + 1]), Double(pixels[index + 2])]
        }
    }

    /// A handle with the file's own orientation, or `orientation` when given (the catalog value).
    static func handle(_ name: String, orientation: Int? = nil) throws -> RawSourceHandle {
        let base = try S04OrientationAndRealPhotoTests.handle(RenderedFixtures.url(name))
        guard let orientation else { return base }
        return RawSourceHandle(url: base.url, sourceHash: base.sourceHash, orientation: ExifOrientation(normalizing: orientation),
                               declaredWidth: base.declaredWidth, declaredHeight: base.declaredHeight, cameraModel: nil)
    }

    static func fit(_ name: String, longEdge: Int = 2560, orientation: Int? = nil, provider: ImageIORenderedProvider = provider) throws -> Decoded {
        let source = try Self.handle(name, orientation: orientation)
        let inspection = provider.inspect(source)
        let (config, hash) = S04OrientationAndRealPhotoTests.config(source, inspection)
        let lease = try provider.decodeFit(source, config: config, configHash: hash, longEdge: longEdge)
        return Decoded(lease: lease, pixels: readTexture(lease.texture))
    }

    /// Lossless 8-bit and 16-bit files, the ICC conversion and the half-float surface; a JPEG adds about one level.
    static func tolerance(_ file: RenderedFixtures.Expected.File) -> Double { file.lossy == true ? 0.02 : 0.004 }

    @Test("Fit decode of every supported fixture: the patch colors equal the generator's linear Rec.2020 reference (sRGB, assumed sRGB, or the embedded P3 profile); alpha is 1; nothing is upscaled",
          .enabled(if: photoImagingMetallib != nil))
    func fitColors() throws {
        var rows: [String] = []
        for (name, file) in RenderedFixtures.decodable where file.orientation == nil {
            let decoded = try Self.fit(name)
            let d = decoded.lease.descriptor
            #expect(d.width == 64 && d.height == 32 && d.resolutionScale == 1, "\(name): \(d.width)x\(d.height) scale \(d.resolutionScale)")
            #expect(d.domain == .renderedFileLinear && d.storage == .rgba16Float && d.primaries == .bt2020 && d.transfer == .linear && d.alpha == .opaqueOne)
            #expect(decoded.lease.fullWidth == 64 && decoded.lease.fullHeight == 32)
            #expect(stride(from: 3, to: decoded.pixels.count, by: 4).allSatisfy { decoded.pixels[$0] == 1 }, "\(name): opaque alpha")
            var worst = 0.0
            for (patch, center) in Self.expected.patchCenters {
                let actual = decoded.rgb(center[0], center[1])
                if file.gray == true {
                    // A gray file: neutral pixels, ordered like the patches' luminance; white is 1.
                    #expect(abs(actual[0] - actual[1]) < 0.004 && abs(actual[1] - actual[2]) < 0.004, "\(name) \(patch) is neutral: \(actual)")
                    if patch == "white" { #expect(abs(actual[0] - 1) < 0.01, "\(name) white \(actual)") }
                    continue
                }
                let reference = RenderedFixtures.linear(patch, primaries: file.primaries)
                let error = zip(actual, reference).map { abs($0 - $1) }.max() ?? 1
                worst = max(worst, error)
                #expect(error <= Self.tolerance(file), "\(name) \(patch): \(actual) vs \(reference)")
            }
            rows.append("\(name): max error \(String(format: "%.5f", worst))")
        }
        print("S19d-1 fit colors\n" + rows.joined(separator: "\n"))
        // The P3 profile is really applied: its red is far from the sRGB reading of the same numbers.
        let p3Red = RenderedFixtures.linear("red", primaries: "p3"), srgbRed = RenderedFixtures.linear("red", primaries: "srgb")
        #expect(abs(p3Red[0] - srgbRed[0]) > 0.05)
    }

    @Test("The fit is bounded (the full decode resampled, ADR-093.1): a 32-pixel long edge gives a 32×16 surface at scale 2 with the same colors",
          .enabled(if: photoImagingMetallib != nil))
    func boundedFit() throws {
        for name in ["rgb8-srgb.png", "rgb16-srgb.tif", "rgb8-p3.jpg", "rgb8-p3.heic"] {
            let file = try #require(Self.expected.files[name])
            let decoded = try Self.fit(name, longEdge: 32)
            let d = decoded.lease.descriptor
            #expect(d.width == 32 && d.height == 16 && d.resolutionScale == 2, "\(name): \(d.width)x\(d.height) scale \(d.resolutionScale)")
            #expect(decoded.lease.fullWidth == 64 && decoded.lease.fullHeight == 32)
            for (patch, center) in Self.expected.patchCenters where patch != "white" {
                let actual = decoded.rgb(center[0] / 2, center[1] / 2)
                let reference = RenderedFixtures.linear(patch, primaries: file.primaries)
                #expect(RenderedFixtures.distance(actual, reference).squareRoot() <= Self.tolerance(file) * 2, "\(name) \(patch): \(actual) vs \(reference)")
            }
        }
    }

    @Test("Orientation 1…8: our transform shows every quadrant and the landmark where the EXIF definition puts them; the catalog value wins over the file's",
          .enabled(if: photoImagingMetallib != nil))
    func orientations() throws {
        func check(_ name: String, orientation: Int, catalogOverride: Int? = nil) throws {
            let layout = try #require(Self.expected.orientations["\(catalogOverride ?? orientation)"])
            let decoded = try Self.fit(name, orientation: catalogOverride)
            #expect(decoded.lease.descriptor.width == layout.width && decoded.lease.descriptor.height == layout.height, "\(name)")
            #expect(decoded.lease.fullWidth == layout.width && decoded.lease.fullHeight == layout.height, "\(name)")
            for sample in layout.samples {
                let patch = RenderedFixtures.nearestPatch(decoded.rgb(sample.x, sample.y), primaries: nil)
                #expect(patch == sample.patch, "\(name) at (\(sample.x), \(sample.y)): \(patch), expected \(sample.patch)")
            }
        }
        for orientation in 1...8 {
            try check("orientation-\(orientation).tif", orientation: orientation)
        }
        try check("rgb8-srgb-orientation-6.jpg", orientation: 6)
        // The catalog's orientation is the one our transform applies (D4-13), whatever the file says.
        try check("orientation-6.tif", orientation: 6, catalogOverride: 1)
        try check("rgb8-srgb.png", orientation: 1, catalogOverride: 8)
        let handle = try Self.handle("orientation-6.tif", orientation: 1)
        #expect(Self.provider.inspect(handle).providerOrientation == 6, "the mismatch is reported by the inspection")
    }

    @Test("Full resolution: the 16-bit TIFF and PNG decode once at their depth and render in bands; the result equals the reference and the fit",
          .enabled(if: photoImagingMetallib != nil))
    func fullResolution() throws {
        for name in ["rgb16-srgb.tif", "rgb16-srgb.png", "rgb8-p3.png", "rgb8-untagged.jpg"] {
            let file = try #require(Self.expected.files[name])
            let handle = try Self.handle(name)
            let (config, hash) = S04OrientationAndRealPhotoTests.config(handle, Self.provider.inspect(handle))
            let region = PixelRect(x: 0, y: 0, width: 64, height: 32)
            let lease = try #require(try Self.provider.decode(
                handle, config: config, configHash: hash, target: .fullBands(rows: 8, region: region, visible: PixelRect(x: 0, y: 16, width: 64, height: 16)),
                isCancelled: { false }
            ) as? SurfaceLease)
            let full = Decoded(lease: lease, pixels: readTexture(lease.texture))
            #expect(lease.descriptor.resolutionScale == 1 && lease.descriptor.domain == .renderedFileLinear && lease.fullWidth == 64)
            let fit = try Self.fit(name)
            for (patch, center) in Self.expected.patchCenters {
                let actual = full.rgb(center[0], center[1])
                let reference = RenderedFixtures.linear(patch, primaries: file.primaries)
                #expect(zip(actual, reference).allSatisfy { abs($0 - $1) <= Self.tolerance(file) }, "\(name) \(patch): \(actual) vs \(reference)")
                let fitValue = fit.rgb(center[0], center[1])
                #expect(zip(actual, fitValue).allSatisfy { abs($0 - $1) <= 0.002 }, "\(name) \(patch): full equals fit at 1:1: \(actual) vs \(fitValue)")
            }
            // A cancelled band request stops with the typed cancellation.
            #expect(throws: PhotoError.self) {
                _ = try Self.provider.decode(handle, config: config, configHash: hash,
                                             target: .fullBands(rows: 8, region: region, visible: region), isCancelled: { true })
            }
        }
    }

    @Test("ADR-093.1: the fit's two OP-RESIZE-1 paths agree (export kernels and the CPU stream, 1e-5 of the peak); a side above 16,384 takes the CPU stream",
          .enabled(if: photoImagingMetallib != nil))
    func fitResamplePaths() throws {
        let handle = try Self.handle("rgb16-srgb.tif")
        let (config, _) = S04OrientationAndRealPhotoTests.config(handle, Self.provider.inspect(handle))
        let image = try Self.provider.fullResolutionImage(handle, config: config)
        for (width, height) in [(25, 10), (32, 16), (64, 7), (13, 32)] {
            let gpu = try Self.provider.resampleOnGPU(image, sourceWidth: 64, sourceHeight: 32, width: width, height: height)
            let cpu = try Self.provider.resampleOnCPU(image, sourceWidth: 64, sourceHeight: 32, width: width, height: height)
            let peak = Double(cpu.map { abs($0) }.max() ?? 1)
            let worst = zip(gpu, cpu).map { Double(abs($0 - $1)) }.max() ?? 1
            #expect(gpu.count == width * height * 4 && worst <= 1e-5 * peak, "\(width)x\(height): \(worst) of peak \(peak)")
        }
        // 16,400 × 6 of one color (working space) resampled to 2,560 × 1 through resampleFull: the CPU stream, the color kept.
        let color = CIImage(color: CIColor(red: 0.25, green: 0.5, blue: 0.125, alpha: 1, colorSpace: WorkingSpaces.linearRec2020)!)
            .cropped(to: CGRect(x: 0, y: 0, width: 16_400, height: 6))
        let texture = try Self.renderContext.makeSurfaceTexture(width: 2560, height: 1)
        try Self.provider.resampleFull(color, width: 2560, height: 1, into: texture)
        let pixels = readTexture(texture)
        for x in stride(from: 0, to: 2560, by: 97) {
            let rgb = [Double(pixels[x * 4]), Double(pixels[x * 4 + 1]), Double(pixels[x * 4 + 2])]
            #expect(zip(rgb, [0.25, 0.5, 0.125]).allSatisfy { abs($0 - $1) <= 0.001 }, "x \(x): \(rgb)")
        }
    }

    func decodeError(_ body: () throws -> Void) -> PhotoErrorCode? {
        do {
            try body()
            return nil
        } catch {
            return (error as? PhotoError)?.code ?? .ioFailure
        }
    }

    @Test("Decompression bombs: refused at inspection and again at decode, before any pixel is requested; the footprint stays bounded",
          .enabled(if: photoImagingMetallib != nil))
    func bombsNeverDecode() throws {
        let good = try Self.handle("rgb8-srgb.png")
        let (config, hash) = S04OrientationAndRealPhotoTests.config(good, Self.provider.inspect(good))
        let before = MetalRenderContext.physicalFootprint()
        for (name, file) in Self.expected.files.sorted(by: { $0.key < $1.key }) where file.bomb == true {
            let url = RenderedFixtures.url(name)
            let handle = RawSourceHandle(url: url, sourceHash: good.sourceHash, orientation: .up, declaredWidth: 20_000, declaredHeight: 20_000, cameraModel: nil)
            let inspection = Self.provider.inspect(handle)
            #expect(!inspection.decodability.isDecodable && inspection.controls.isEmpty, "\(name)")
            // Even with a decode configuration forged from a good file, every decode path refuses first.
            #expect(decodeError { _ = try Self.provider.decodeFit(handle, config: config, configHash: hash, longEdge: 2560) } == .unsupportedFormat, "\(name) fit")
            #expect(decodeError { _ = try Self.provider.fullResolutionImage(handle, config: config) } == .unsupportedFormat, "\(name) full")
            #expect(decodeError {
                _ = try Self.provider.decode(handle, config: config, configHash: hash, target: .fit(longEdge: 256), isCancelled: { false })
            } == .unsupportedFormat, "\(name) contract decode")
        }
        let grown = MetalRenderContext.physicalFootprint() - before
        print("S19d-1 bombs: footprint growth \(grown) bytes")
        #expect(grown < 64 << 20, "refusing the bombs grew the footprint by \(grown) bytes (a decode of one would need hundreds of megabytes)")
    }

    @Test("Unsupported and mismatched sources never decode: CMYK, alpha, indexed and float throw unsupportedFormat; a changed profile or a RAW configuration is refused",
          .enabled(if: photoImagingMetallib != nil))
    func refusals() throws {
        let good = try Self.handle("rgb8-srgb.png")
        let (config, hash) = S04OrientationAndRealPhotoTests.config(good, Self.provider.inspect(good))
        for name in ["cmyk8.jpg", "cmyk8.tif", "rgba8-alpha.png", "rgba8-opaque-alpha.png", "indexed8.png", "float32.tif", "rgba8-alpha.tif"] {
            let handle = RawSourceHandle(url: RenderedFixtures.url(name), sourceHash: good.sourceHash, orientation: .up, declaredWidth: 64,
                                         declaredHeight: 32, cameraModel: nil)
            #expect(decodeError { _ = try Self.provider.decodeFit(handle, config: config, configHash: hash, longEdge: 2560) } == .unsupportedFormat, "\(name)")
        }
        // The tagged file's configuration on an untagged file (as if the file had been replaced): refused, not guessed.
        let untagged = try Self.handle("rgb8-untagged.png")
        #expect(decodeError { _ = try Self.provider.decodeFit(untagged, config: config, configHash: hash, longEdge: 2560) } == .sourceUnavailable)
        let deep = try Self.handle("rgb16-srgb.png")
        #expect(decodeError { _ = try Self.provider.decodeFit(deep, config: config, configHash: hash, longEdge: 2560) } == .sourceUnavailable)
        // A configuration of another provider is never accepted.
        let rawInspection = RawInspection(
            providerID: "apple.cirawfilter", supportedDecoderVersions: ["8"], defaultDecoderVersion: "8", nativeWidth: 64, nativeHeight: 32,
            providerOrientation: 1, cameraModelListed: nil, controls: [], lensCorrection: LensCorrectionState(supported: false, enabled: false),
            decodability: .decodable
        )
        let (rawConfig, rawHash) = S04OrientationAndRealPhotoTests.config(good, rawInspection)
        #expect(decodeError { _ = try Self.provider.decodeFit(good, config: rawConfig, configHash: rawHash, longEdge: 2560) } == .unsupportedFormat)
        // A vanished file.
        let missing = RawSourceHandle(url: RenderedFixtures.folder.appending(path: "gone.png"), sourceHash: good.sourceHash, orientation: .up,
                                      declaredWidth: 64, declaredHeight: 32, cameraModel: nil)
        #expect(decodeError { _ = try Self.provider.decodeFit(missing, config: config, configHash: hash, longEdge: 2560) } == .unsupportedFormat)
    }

    @Test("Mutation at the provider boundary: 600 seeded mutants are inspected and, when Supported, decoded; every outcome is a surface within bounds or a typed PhotoError; memory stays bounded",
          .enabled(if: photoImagingMetallib != nil))
    func decodeMutations() throws {
        let scratch = try RenderedFixtures.scratch("mutate-decode")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let seeds = try ["rgb8-srgb.png", "rgb16-srgb.png", "rgb8-untagged.tif", "rgb16-srgb.tif", "orientation-5.tif", "two-pages.tif",
                         "rgb8-untagged.jpg", "rgb8-p3.jpg", "gray8.jpg", "gray8.png", "rgb8-srgb.heic", "rgb8-p3.heic"]
            .map { (name: $0, bytes: [UInt8](try Data(contentsOf: RenderedFixtures.url($0)))) }
        // Tight limits: a mutant that declares more than a megapixel is refused before decoding.
        let limits = RenderedLimits(maximumPixels: 1 << 20, memoryCeilingBytes: 64 << 20)
        let provider = ImageIORenderedProvider(renderContext: Self.renderContext, limits: limits)
        var rng = RenderedTestRNG(state: 0x19D1_0002)
        let hash = try SHA256Digest(bytes: [UInt8](repeating: 9, count: 32))
        let baseline = MetalRenderContext.physicalFootprint()
        var peak = baseline
        var tally = (surfaces: 0, typedErrors: 0, unsupported: 0)
        for iteration in 0..<600 {
            let seed = seeds[iteration % seeds.count]
            let file = scratch.appending(path: "d-\(iteration % 4).\((seed.name as NSString).pathExtension)")
            try Data(rng.mutate(seed.bytes)).write(to: file)
            let handle = RawSourceHandle(url: file, sourceHash: hash, orientation: ExifOrientation(normalizing: 1 + iteration % 8), declaredWidth: 64,
                                         declaredHeight: 32, cameraModel: nil)
            let inspection = provider.inspect(handle)
            guard inspection.decodability.isDecodable else {
                tally.unsupported += 1
                continue
            }
            #expect(inspection.nativeWidth * inspection.nativeHeight <= limits.maximumPixels)
            let config = DecodeConfig(sourceHash: hash, inspection: inspection, decoderSelection: "providerDefault",
                                      osRawIdentity: OSRawIdentity.current, orientation: handle.orientation.rawValue)
            do {
                let lease = try autoreleasepool { try provider.decodeFit(handle, config: config, configHash: hash, longEdge: 64) }
                tally.surfaces += 1
                #expect(max(lease.descriptor.width, lease.descriptor.height) <= 64 && min(lease.descriptor.width, lease.descriptor.height) >= 1)
                #expect(lease.descriptor.resolutionScale >= 1)
            } catch {
                tally.typedErrors += 1
                #expect(error is PhotoError, "a decode failure is always typed: \(error)")
            }
            if iteration % 20 == 0 { peak = max(peak, MetalRenderContext.physicalFootprint()) }
        }
        peak = max(peak, MetalRenderContext.physicalFootprint())
        print("S19d-1 decode mutations \(tally) footprint growth \(peak - baseline) bytes")
        #expect(tally.surfaces > 0 && tally.unsupported > 0, "\(tally)")
        #expect(peak - baseline < 512 << 20, "footprint grew by \(peak - baseline) bytes")
    }

    /// The opt-in decode-memory measurement (HEAVY; phase 2 under the heavy lease only):
    /// `TR_S19D1_LARGE` names `large-16000x16000-gray8.png` made by
    /// `Tests/Fixtures/rendered/make_rendered_fixtures.py --measure <TestWork folder>`.
    static let largeFile = ProcessInfo.processInfo.environment["TR_S19D1_LARGE"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }

    @Test("M1 (measurement): the fit decode of a 256-megapixel file just under the pixel cap stays under the 3 GiB footprint budget",
          .enabled(if: photoImagingMetallib != nil && largeFile != nil, "needs TR_S19D1_LARGE (NOT RUN otherwise; HEAVY)"))
    func largeDecodeFootprint() throws {
        let url = try #require(Self.largeFile)
        let handle = RawSourceHandle(url: url, sourceHash: try SHA256Digest(bytes: [UInt8](repeating: 3, count: 32)), orientation: .up,
                                     declaredWidth: 16_000, declaredHeight: 16_000, cameraModel: nil)
        let inspection = Self.provider.inspect(handle)
        #expect(inspection.decodability == .decodable && inspection.nativeWidth * inspection.nativeHeight == 256_000_000)
        let estimate = RenderedLimits.decodeEstimateBytes(pixels: 256_000_000, bitsPerComponent: 8)
        let (config, hash) = S04OrientationAndRealPhotoTests.config(handle, inspection)
        let before = MetalRenderContext.physicalFootprint()
        let lifetimeBefore = MetalRenderContext.lifetimeMaximumFootprint()
        let started = MetalRenderContext.now()
        let lease = try autoreleasepool { try Self.provider.decodeFit(handle, config: config, configHash: hash, longEdge: 2560) }
        let seconds = MetalRenderContext.now() - started
        let after = MetalRenderContext.physicalFootprint()
        let lifetimeAfter = MetalRenderContext.lifetimeMaximumFootprint()
        print("S19d-1 M1 large decode: \(lease.descriptor.width)x\(lease.descriptor.height) in \(String(format: "%.2f", seconds)) s; "
            + "footprint before \(before), after \(after), lifetime max before \(lifetimeBefore), after \(lifetimeAfter); seed estimate \(estimate)")
        #expect(lease.descriptor.width == 2560 && lease.descriptor.height == 2560)
        #expect(lifetimeAfter < ExportLimits.editingMemoryBudgetBytes, "the process's lifetime-maximum footprint \(lifetimeAfter) is over the editing budget (ADR-106: 8 GiB)")
        // The seed estimate is unmeasured; this run records whether it covers the observed growth.
        if lifetimeAfter > lifetimeBefore {
            #expect(lifetimeAfter - before <= estimate, "observed growth \(lifetimeAfter - before) exceeds the seed estimate \(estimate)")
        }
    }

    /// ADR-093.1 cost (measurement, no budget): `TR_S19D1_FIT_TIMING` names one large rendered file (a 24 MP JPEG made
    /// in TestWork); the fit decode at the engine's 2,560-pixel long edge is timed on it and on the small fixtures.
    static let timingFile = ProcessInfo.processInfo.environment["TR_S19D1_FIT_TIMING"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }

    @Test("M2 (measurement): fit-decode time at a 2,560-pixel long edge on the fixtures and one large JPEG (median of 5 after one warm-up)",
          .enabled(if: photoImagingMetallib != nil && timingFile != nil, "needs TR_S19D1_FIT_TIMING (NOT RUN otherwise)"))
    func fitDecodeTiming() throws {
        let url = try #require(Self.timingFile)
        func median(_ handle: RawSourceHandle, longEdge: Int = 2560) throws -> (Double, Int, Int) {
            let (config, hash) = S04OrientationAndRealPhotoTests.config(handle, Self.provider.inspect(handle))
            var seconds: [Double] = []
            var size = (0, 0)
            for run in 0..<6 {
                let started = MetalRenderContext.now()
                let lease = try autoreleasepool { try Self.provider.decodeFit(handle, config: config, configHash: hash, longEdge: longEdge) }
                if run > 0 { seconds.append(MetalRenderContext.now() - started) }
                size = (lease.descriptor.width, lease.descriptor.height)
            }
            return (seconds.sorted()[seconds.count / 2], size.0, size.1)
        }
        var rows: [String] = []
        for name in ["rgb8-srgb.png", "rgb16-srgb.tif", "rgb8-untagged.jpg", "rgb8-p3.jpg", "rgb8-p3.heic"] {
            let (s, w, h) = try median(try Self.handle(name))
            rows.append("\(name) \(w)x\(h): \(String(format: "%.2f", s * 1000)) ms")
        }
        let large = try S04OrientationAndRealPhotoTests.handle(url)
        let before = MetalRenderContext.lifetimeMaximumFootprint()
        let (s, w, h) = try median(large)
        rows.append("\(url.lastPathComponent) \(large.declaredWidth)x\(large.declaredHeight) -> \(w)x\(h): \(String(format: "%.1f", s * 1000)) ms; "
            + "lifetime max footprint \(before) -> \(MetalRenderContext.lifetimeMaximumFootprint())")
        // The same file at its own size: the decode and the provider render without the resample.
        let (sNative, wNative, hNative) = try median(large, longEdge: max(large.declaredWidth, large.declaredHeight))
        rows.append("\(url.lastPathComponent) at its own size \(wNative)x\(hNative): \(String(format: "%.1f", sNative * 1000)) ms")
        print("S19d-1 M2 fit-decode timing (median of 5)\n" + rows.joined(separator: "\n"))
    }

    // MARK: Engine: registry, preview keys, the same graph and the export path

    static func engine() throws -> DevelopRenderEngine {
        try DevelopRenderEngine(configuration: DevelopRenderEngine.Configuration(kernelLibraryURL: photoImagingMetallib),
                                digester: TestDigester(), diskCache: nil)
    }

    static func srgbEOTF(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
    static func srgbOETF(_ v: Double) -> Double { v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1 / 2.4) - 0.055 }

    @Test("The engine picks the provider by the file's type; cache keys carry the provider ID; a rendered file renders through the same graph",
          .enabled(if: photoImagingMetallib != nil))
    func engineRegistryAndKeys() async throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        let png = try Self.handle("rgb8-srgb.png")
        let inspection = try await engine.inspect(png, decoderSelection: RecipeProviderConfig.providerDefault, priority: .activeFit)
        #expect(inspection.inspection.providerID == "imageio-rendered" && inspection.config?.providerID == "imageio-rendered")
        #expect(inspection.config?.decoderVersion == "1" && inspection.config?.osRawIdentity == OSRawIdentity.current)
        #expect(!inspection.declaredSizeMismatch && !inspection.orientationMismatch)
        let dng = try S04OrientationAndRealPhotoTests.handle(S19d1RenderedInspectionTests.rawFixture)
        let rawInspection = try await engine.inspect(dng, decoderSelection: RecipeProviderConfig.providerDefault, priority: .activeFit)
        #expect(rawInspection.inspection.providerID == CIRAWFilterProvider.identifier, "a camera RAW type still goes to the RAW adapter")
        let cmyk = try await engine.inspect(try Self.handle("cmyk8.jpg"), decoderSelection: RecipeProviderConfig.providerDefault, priority: .activeFit)
        #expect(cmyk.inspection.decodability == .unsupported(.renderedCMYK) && cmyk.config == nil)

        // Different decode configurations for a tagged and an untagged copy of the same pixels.
        let untagged = try await engine.inspect(try Self.handle("rgb8-untagged.png"), decoderSelection: RecipeProviderConfig.providerDefault, priority: .activeFit)
        #expect(untagged.config?.control("renderedAssumedSRGB")?.value == 1 && inspection.config?.control("renderedAssumedSRGB")?.value == 0)

        // Preview keys: the provider ID and its policy version are part of every key.
        let recipeHash = try SHA256Digest(bytes: [UInt8](repeating: 5, count: 32))
        let renderedKey = engine.previewKey(catalogID: nil, sourceHash: png.sourceHash, recipeHash: recipeHash, longEdge: 1024, providerConfig: .rendered())
        let rawKey = engine.previewKey(catalogID: nil, sourceHash: png.sourceHash, recipeHash: recipeHash, longEdge: 1024, providerConfig: RecipeProviderConfig())
        #expect(renderedKey.providerID == "imageio-rendered" && renderedKey.adapterPolicyVersion == 1 && renderedKey.osRawIdentity == OSRawIdentity.current)
        #expect(rawKey.providerID == CIRAWFilterProvider.identifier && rawKey != renderedKey && rawKey.canonicalText != renderedKey.canonicalText)
        #expect(rawKey == engine.previewKey(catalogID: nil, sourceHash: png.sourceHash, recipeHash: recipeHash, longEdge: 1024))
        let candidates = engine.candidatePreviewKeys(catalogID: nil, sourceHash: png.sourceHash, recipeHash: recipeHash, longEdge: 1024)
        #expect(candidates == [rawKey, renderedKey], "hash-only lookups try each provider's key, RAW first")

        // The fit surface, then a frame through the same graph as RAW (Exposure +1).
        let descriptor = try await engine.materializeFit(png, inspection: inspection, priority: .activeFit)
        #expect(descriptor.width == 64 && descriptor.height == 32 && descriptor.domain == .renderedFileLinear && engine.hasFitSurface(for: png))
        let request = RenderRequest(
            variantID: VariantID(), generation: 1, source: png, values: DevelopValues(exposure: try ExposureValue(hundredths: 100)),
            recipeHash: recipeHash, quality: .fit,
            view: ViewTransform(zoom: .fit, center: .center, canvasPixelWidth: 640, canvasPixelHeight: 320), region: nil, diagnostic: .none,
            display: .sRGBFallback, inputTimestamp: nil
        )
        let frame = try await engine.render(request)
        // Batch B1-E: since S09b every fit frame from the fit surface is the fast tier and says so
        // (ADR-063), for a rendered file as for a RAW.
        #expect(frame.identity.quality == .fit && frame.imageWidth == 64 && frame.imageHeight == 32)
        #expect(frame.approximation == RenderTier.fast.fitApproximation && frame.identity.approximation == .none)
        // 100%: the whole 64 × 32 image is one admitted surface.
        let full = try await engine.materializeFull(png, inspection: inspection, visible: PixelRect(x: 0, y: 0, width: 64, height: 32))
        #expect(full.visibleReady && full.region == PixelRect(x: 0, y: 0, width: 64, height: 32))
        engine.releaseFullResolution()
        // An unsupported source has no configuration: materializing is refused, typed.
        await #expect(throws: PhotoError.self) { _ = try await engine.materializeFit(try Self.handle("cmyk8.jpg"), inspection: cmyk, priority: .activeFit) }
    }

    @Test("Export of a rendered source goes through the same graph: 16-bit and 8-bit rasters of the PNG, TIFF and JPEG at EV 0 and +1 equal the sRGB reference",
          .enabled(if: photoImagingMetallib != nil))
    func exportThroughTheGraph() async throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        var rows: [String] = []
        for name in ["rgb8-srgb.png", "rgb16-srgb.tif", "rgb8-untagged.jpg", "orientation-6.tif", "rgb8-srgb.heic"] {
            let file = try #require(Self.expected.files[name])
            let handle = try Self.handle(name)
            let inspection = try await engine.inspectForExport(handle)
            let layout = try #require(Self.expected.orientations["\(file.orientation ?? 1)"])
            for (ev, depth) in [(0, 16), (100, 16), (100, 8), (-100, 16)] {
                let recipe = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: AssetID(), providerConfig: .rendered()),
                                           exposure: try ExposureValue(hundredths: ev))
                let request = ExportRenderRequest(source: handle, inspection: inspection, recipe: recipe, bitDepth: depth)
                let samples: [(String, [Double])] = try await engine.withExportLease { lease in
                    let outcome = try lease.render(request) { _ in }
                    let raster = outcome.raster
                    #expect(raster.width == layout.width && raster.height == layout.height && outcome.providerID == "imageio-rendered")
                    #expect(outcome.decoderVersion == "1" && outcome.graphVersion == DevelopGraph.version)
                    return layout.samples.prefix(4).map { sample in
                        let bytesPerSample = depth / 8
                        let offset = sample.y * raster.rowBytes + sample.x * 3 * bytesPerSample
                        let values = (0..<3).map { channel -> Double in
                            let at = offset + channel * bytesPerSample
                            return depth == 8 ? Double(raster.bytes[at]) / 255 : Double(UInt16(raster.bytes[at]) | UInt16(raster.bytes[at + 1]) << 8) / 65535
                        }
                        return (sample.patch, values)
                    }
                }
                let gain = pow(2.0, Double(ev) / 100)
                var worst = 0.0
                for (patch, actual) in samples {
                    // The reference, written here: sRGB decode, linear gain, clip to [0, 1], sRGB encode.
                    let source = try #require(Self.expected.patches[patch])
                    let reference = source.map { Self.srgbOETF(min(1, max(0, Self.srgbEOTF(Double($0) / 255) * gain))) }
                    let error = zip(actual, reference).map { abs($0 - $1) }.max() ?? 1
                    worst = max(worst, error)
                    let tolerance = (file.lossy == true ? 0.012 : 0.003) + (depth == 8 ? 0.5 / 255 : 0)
                    #expect(error <= tolerance, "\(name) EV \(Double(ev) / 100) \(depth)-bit \(patch): \(actual) vs \(reference)")
                }
                rows.append("\(name) EV \(Double(ev) / 100) \(depth)-bit: max error \(String(format: "%.5f", worst))")
            }
        }
        print("S19d-1 export\n" + rows.joined(separator: "\n"))
        // A RAW-pinned recipe on a rendered source is refused (the recipe and the provider disagree).
        let handle = try Self.handle("rgb8-srgb.png")
        let inspection = try await engine.inspectForExport(handle)
        let pinned = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: AssetID()), exposure: .zero).pinning(providerID: "apple.cirawfilter", decoderVersion: "8")
        await #expect(throws: PhotoError.self) {
            _ = try await engine.withExportLease { lease in
                try lease.render(ExportRenderRequest(source: handle, inspection: inspection, recipe: pinned, bitDepth: 8)) { _ in }.raster.width
            }
        }
    }
}
