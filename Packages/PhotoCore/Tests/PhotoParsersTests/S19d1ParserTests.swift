import Foundation
import PhotoParsers
import Testing

/// S19d-1 parsers (ADR-047): the rendered provider configuration in the strict recipe decoder,
/// and the bounded JPEG color-tag scanner behind the "untagged, assumed sRGB" label.
@Suite("S19d-1 parsers: rendered recipe configuration, JPEG color tags")
struct S19d1ParserTests {
    static let renderedFixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Tests/Fixtures/rendered", directoryHint: .isDirectory)

    static func fixture(_ name: String) throws -> [UInt8] {
        [UInt8](try Data(contentsOf: renderedFixtures.appending(path: name)))
    }

    func recipeFailure(_ provider: String) -> ParseFailure? {
        do {
            _ = try RecipeDecoder.decode(RecipeDecoderTests.recipe(provider: provider), expectedAssetID: RecipeDecoderTests.asset)
            return nil
        } catch {
            return (error as Any) as? ParseFailure
        }
    }

    @Test("providerConfig {provider: imageio-rendered, version: 1} decodes; another provider or version is unsupported; other shapes are malformed")
    func renderedProviderConfig() throws {
        let parsed = try RecipeDecoder.decode(RecipeDecoderTests.recipe(provider: #"{"provider":"imageio-rendered","version":1}"#),
                                              expectedAssetID: RecipeDecoderTests.asset)
        #expect(parsed.providerConfig == .rendered(provider: "imageio-rendered", version: 1) && parsed.operations.isEmpty)
        let edited = try RecipeDecoder.decode(RecipeDecoderTests.recipe(
            operations: #"[{"id":"exposure","params":{"ev":1},"version":1}]"#, provider: #"{"provider":"imageio-rendered","version":1}"#
        ))
        #expect(edited.operations == [.exposure(hundredths: 100)] && edited.providerConfig == .rendered(provider: "imageio-rendered", version: 1))
        #expect(RecipeDecoder.renderedProviderID == "imageio-rendered" && RecipeDecoder.renderedProviderVersion == 1)

        #expect(recipeFailure(#"{"provider":"imageio-rendered","version":2}"#)?.kind == .unsupported, "a newer provider version needs a newer build")
        #expect(recipeFailure(#"{"provider":"other-provider","version":1}"#)?.kind == .unsupported)
        #expect(recipeFailure(#"{"provider":"imageio-rendered"}"#)?.kind == .malformed)
        #expect(recipeFailure(#"{"provider":"imageio-rendered","version":0}"#)?.kind == .malformed)
        #expect(recipeFailure(#"{"provider":"imageio-rendered","version":1.5}"#)?.kind == .malformed)
        #expect(recipeFailure(#"{"provider":"imageio-rendered","version":"1"}"#)?.kind == .malformed)
        #expect(recipeFailure(#"{"provider":7,"version":1}"#)?.kind == .malformed)
        #expect(recipeFailure(#"{"provider":"imageio rendered","version":1}"#)?.kind == .malformed, "not a token")
        #expect(recipeFailure(#"{"provider":"imageio-rendered","version":1,"kind":"cameraRaw"}"#)?.kind == .malformed, "mixed shapes")
        #expect(recipeFailure(#"{"decoderSelection":"providerDefault","kind":"cameraRaw","provider":"imageio-rendered","version":1}"#)?.kind == .malformed)
        #expect(recipeFailure(#"{"version":1}"#)?.kind == .malformed, "no provider and no decoder selection")
    }

    @Test("JPEG color tags of the synthetic fixtures: untagged, ICC, Exif ColorSpace, Exif orientation + ICC, gray, Adobe CMYK")
    func jpegColorTags() throws {
        let untagged = try JPEGColorTagScanner.scan(Self.fixture("rgb8-untagged.jpg"))
        #expect(untagged.isUntagged && untagged.headerComplete && !untagged.hasICCProfile && untagged.exifColorSpace == nil)
        #expect(untagged.segmentCount == 5, "APP0, DQT, SOF0 and two DHT segments before the scan: \(untagged.segmentCount)")
        let icc = try JPEGColorTagScanner.scan(Self.fixture("rgb8-p3.jpg"))
        #expect(icc.hasICCProfile && !icc.isUntagged && icc.headerComplete)
        let exif = try JPEGColorTagScanner.scan(Self.fixture("rgb8-exif-srgb.jpg"))
        #expect(exif.exifColorSpace == 1 && !exif.hasICCProfile && !exif.isUntagged)
        let oriented = try JPEGColorTagScanner.scan(Self.fixture("rgb8-srgb-orientation-6.jpg"))
        #expect(oriented.hasICCProfile && oriented.exifColorSpace == nil, "its Exif block has an orientation and no ColorSpace")
        #expect(try JPEGColorTagScanner.scan(Self.fixture("gray8.jpg")).isUntagged)
        #expect(try JPEGColorTagScanner.scan(Self.fixture("cmyk8.jpg")).isUntagged, "an Adobe marker is not a color space")
    }

    func scanFailure(_ bytes: [UInt8]) -> ParseFailure? {
        do {
            _ = try JPEGColorTagScanner.scan(bytes)
            return nil
        } catch {
            return (error as Any) as? ParseFailure
        }
    }

    @Test("Scanner edges: a prefix is incomplete, not an error; non-JPEG, a stray byte and a short length are malformed; big-endian Exif is read")
    func scannerEdges() throws {
        let file = try Self.fixture("rgb8-p3.jpg")
        for count in [2, 3, 4, 5, 20, 40, 200] {
            let prefix = try JPEGColorTagScanner.scan(Array(file.prefix(count)))
            #expect(!prefix.headerComplete && !prefix.isUntagged, "a \(count)-byte prefix never claims 'untagged'")
        }
        #expect(scanFailure([])?.kind == .malformed)
        #expect(scanFailure([0xFF])?.kind == .malformed)
        #expect(scanFailure(try Self.fixture("rgb8-srgb.png"))?.kind == .malformed, "a PNG is not a JPEG")
        #expect(scanFailure([0xFF, 0xD8, 0x00, 0x10])?.kind == .malformed, "a byte that is not a marker")
        #expect(scanFailure([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x01, 0x00])?.kind == .malformed, "segment length 1")
        #expect(scanFailure([0xFF, 0xD8, 0xFF, 0xD8])?.kind == .malformed, "a second start-of-image")
        // Fill bytes before a marker code, restart markers and EOI.
        let minimal = try JPEGColorTagScanner.scan([0xFF, 0xD8, 0xFF, 0xFF, 0xFF, 0xD0, 0xFF, 0x01, 0xFF, 0xD9])
        #expect(minimal.headerComplete && minimal.isUntagged && minimal.segmentCount == 0)
        // A big-endian Exif block: IFD0 → Exif IFD (0x8769) → ColorSpace (0xA001) = 65535 (uncalibrated).
        var exif: [UInt8] = Array("Exif".utf8) + [0, 0] + [0x4D, 0x4D, 0x00, 0x2A, 0, 0, 0, 8]
        exif += [0, 1, 0x87, 0x69, 0, 4, 0, 0, 0, 1, 0, 0, 0, 26, 0, 0, 0, 0]
        exif += [0, 1, 0xA0, 0x01, 0, 3, 0, 0, 0, 1, 0xFF, 0xFF, 0, 0, 0, 0, 0, 0]
        let segment: [UInt8] = [0xFF, 0xE1, UInt8((exif.count + 2) >> 8), UInt8((exif.count + 2) & 0xFF)] + exif
        let tags = try JPEGColorTagScanner.scan([0xFF, 0xD8] + segment + [0xFF, 0xDA])
        #expect(tags.exifColorSpace == 65535 && !tags.isUntagged && tags.headerComplete && tags.segmentCount == 1)
        // The Exif IFD pointer outside the segment: no color space, no trap.
        var broken = exif
        broken[6 + 8 + 2 + 8 + 3] = 0xF0
        let brokenSegment: [UInt8] = [0xFF, 0xE1, UInt8((broken.count + 2) >> 8), UInt8((broken.count + 2) & 0xFF)] + broken
        #expect(try JPEGColorTagScanner.scan([0xFF, 0xD8] + brokenSegment + [0xFF, 0xDA]).exifColorSpace == nil)
        // The segment cap.
        var many: [UInt8] = [0xFF, 0xD8]
        for _ in 0...JPEGColorTagScanner.maximumSegments { many += [0xFF, 0xFE, 0x00, 0x02] }
        #expect(scanFailure(many)?.kind == .limitExceeded)
    }
}

extension ParserMutationTests {
    @Test("JPEGColorTagScanner: 50,000 seeded mutations of JPEG headers end in tags or a typed failure")
    func jpegColorTagScanner() throws {
        var corpus = Self.seeds("jpeg")
        if corpus.isEmpty { corpus = [[0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x04, 0x4A, 0x46, 0xFF, 0xDA]] }
        var violations = 0
        let tally = Self.run(seed: 0x5EED_0019, corpus: corpus) { input in
            do {
                let tags = try JPEGColorTagScanner.scan(input)
                if tags.segmentCount > JPEGColorTagScanner.maximumSegments { violations += 1 }
                if tags.isUntagged, tags.hasICCProfile || tags.exifColorSpace != nil || !tags.headerComplete { violations += 1 }
                if let space = tags.exifColorSpace, !(0...65535).contains(space) { violations += 1 }
                if input.count < 2 || input[0] != 0xFF || input[1] != 0xD8 { violations += 1 }
                return nil
            } catch {
                return (error as Any) as? ParseFailure
            }
        }
        print("T4 JPEGColorTagScanner \(tally)")
        #expect(violations == 0)
        #expect(tally.iterations >= Self.iterations || tally.seconds >= 59, "\(tally)")
        #expect(tally.accepted > 0 && tally.rejected.values.reduce(0, +) > 0, "\(tally)")
    }
}
