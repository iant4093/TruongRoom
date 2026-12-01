import Foundation
import PhotoParsers
import Testing

/// S21c parser tests (S21 brief section 4, C6): the bounded PNG/JPEG header reader that judges a
/// user-chosen watermark image **before** any decode (decompression bombs, damaged and unsupported
/// files: always a typed failure, never a crash or an allocation in proportion to a declared
/// size), and the strict watermark-file decoder; each with seeded mutation runs (the T4 pattern;
/// libFuzzer targets FuzzRasterImageHeader and FuzzWatermarkFile run on Linux).
@Suite("S21c parsers: raster image header, watermark files", .serialized)
struct S21cWatermarkParserTests {
    static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Tests/Fixtures/watermark", directoryHint: .isDirectory)

    static func bytes(_ relative: String) throws -> [UInt8] {
        [UInt8](try Data(contentsOf: fixtures.appending(path: relative)))
    }

    static func failure(_ bytes: [UInt8], maximumPixels: Int = 64_000_000) -> ParseFailure? {
        do {
            _ = try RasterImageHeaderReader.header(bytes, maximumPixels: maximumPixels)
            return nil
        } catch {
            return (error as Any) as? ParseFailure
        }
    }

    // MARK: Raster headers

    @Test("Headers of the project-made images: size, depth, channels, alpha, ICC and sRGB facts")
    func goodHeaders() throws {
        let logo = try RasterImageHeaderReader.header(try Self.bytes("images/logo-400x120-alpha-ramp.png"), maximumPixels: 64_000_000)
        #expect(logo.format == .png && logo.width == 400 && logo.height == 120 && logo.bitDepth == 8 && logo.channels == 4 && logo.hasAlpha)
        #expect(!logo.hasICCProfile && !logo.declaresSRGB && !logo.interlaced && logo.orientation == 1)
        let wide = try RasterImageHeaderReader.header(try Self.bytes("images/logo16-64x32-rgba.png"), maximumPixels: 64_000_000)
        #expect(wide.bitDepth == 16 && wide.channels == 4 && wide.hasAlpha)
        let white = try RasterImageHeaderReader.header(try Self.bytes("images/white-100x100-opaque.png"), maximumPixels: 64_000_000)
        #expect(white.channels == 3 && !white.hasAlpha && white.width == 100)
        let p3 = try RasterImageHeaderReader.header(try Self.bytes("images/red-p3-64x64.png"), maximumPixels: 64_000_000)
        #expect(p3.hasICCProfile && !p3.declaresSRGB)
        let untagged = try RasterImageHeaderReader.header(try Self.bytes("images/red-untagged-64x64.png"), maximumPixels: 64_000_000)
        #expect(!untagged.hasICCProfile)
    }

    @Test("Hostile files are refused from the header with the right kind, before anything is decoded",
          arguments: [
            ("hostile/bomb-100000x100000.png", ParseFailure.Kind.limitExceeded),
            ("hostile/bomb-9000x9000.png", .limitExceeded),
            ("hostile/jpeg-bomb-65000x65000.jpg", .limitExceeded),
            ("hostile/truncated-ihdr.png", .malformed),
            ("hostile/bad-crc.png", .integrity),
            ("hostile/iend-before-idat.png", .malformed),
            ("hostile/unknown-critical.png", .unsupported),
            ("hostile/palette-without-plte.png", .malformed),
            ("hostile/not-an-image.gif", .unsupported),
            ("hostile/empty.png", .unsupported),
            ("hostile/jpeg-cmyk.jpg", .unsupported),
            ("hostile/jpeg-sos-before-sof.jpg", .malformed),
          ])
    func hostile(name: String, kind: ParseFailure.Kind) throws {
        let failure = Self.failure(try Self.bytes(name))
        #expect(failure?.kind == kind, "\(name): \(String(describing: failure))")
    }

    @Test("The 25 MP file passes the 64 MP header ceiling (the store's 16 MP working limit refuses it); a JPEG's Exif orientation is read")
    func limitsAndOrientation() throws {
        let large = try RasterImageHeaderReader.header(try Self.bytes("hostile/large-5000x5000.png"), maximumPixels: 64_000_000)
        #expect(large.width == 5000 && large.height == 5000)
        #expect(Self.failure(try Self.bytes("hostile/large-5000x5000.png"), maximumPixels: 16_777_216)?.kind == .limitExceeded)
        let rotated = try RasterImageHeaderReader.header(try Self.bytes("hostile/jpeg-orientation-6.jpg"), maximumPixels: 64_000_000)
        #expect(rotated.format == .jpeg && rotated.orientation == 6 && rotated.width == 64 && rotated.height == 48 && rotated.channels == 3)
    }

    @Test("Overflowing sides: a PNG declaring 2^31 − 1 × 2^31 − 1 is limitExceeded (64-bit arithmetic), one over 2^31 − 1 is malformed")
    func overflow() throws {
        func png(width: UInt32, height: UInt32) -> [UInt8] {
            var ihdr: [UInt8] = []
            for value in [width, height] { ihdr += [UInt8(value >> 24), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)] }
            ihdr += [8, 2, 0, 0, 0]
            let type = Array("IHDR".utf8)
            let crc = Self.crc(type + ihdr)
            var bytes: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13] + type + ihdr
            bytes += [UInt8(crc >> 24), UInt8((crc >> 16) & 0xFF), UInt8((crc >> 8) & 0xFF), UInt8(crc & 0xFF)]
            let idat = Array("IDAT".utf8)
            let idatCRC = Self.crc(idat)
            bytes += [0, 0, 0, 0] + idat + [UInt8(idatCRC >> 24), UInt8((idatCRC >> 16) & 0xFF), UInt8((idatCRC >> 8) & 0xFF), UInt8(idatCRC & 0xFF)]
            return bytes
        }
        #expect(Self.failure(png(width: 0x7FFF_FFFF, height: 0x7FFF_FFFF))?.kind == .limitExceeded)
        #expect(Self.failure(png(width: 0x8000_0000, height: 1))?.kind == .malformed)
        #expect(Self.failure(png(width: 0, height: 1))?.kind == .malformed)
        #expect(Self.failure(png(width: 64, height: 48)) == nil)
    }

    static func crc(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = (crc & 1) != 0 ? 0xEDB8_8320 ^ (crc >> 1) : crc >> 1 }
        }
        return crc ^ 0xFFFF_FFFF
    }

    @Test("Mutations: 50,000 seeded mutations of the PNG and JPEG fixtures end in a header that keeps its invariants or a typed failure; nothing is allowed past 64 MP")
    func headerMutations() throws {
        let names = ["images/logo16-64x32-rgba.png", "images/white-100x100-opaque.png", "images/red-p3-64x64.png",
                     "hostile/jpeg-orientation-6.jpg", "hostile/large-5000x5000.png", "hostile/unknown-critical.png", "hostile/bad-crc.png"]
        let corpus = try names.map(Self.bytes)
        var violations = 0
        let tally = ParserMutationTests.run(seed: 0x5EED_21C1, corpus: corpus) { input in
            do {
                let header = try RasterImageHeaderReader.header(input, maximumPixels: 64_000_000)
                if header.width < 1 || header.height < 1 || header.width * header.height > 64_000_000 { violations += 1 }
                if ![1, 2, 4, 8, 12, 16].contains(header.bitDepth) || !(1...4).contains(header.channels) { violations += 1 }
                if !(1...8).contains(header.orientation) || (header.format == .jpeg && header.hasAlpha) { violations += 1 }
                return nil
            } catch {
                return (error as Any) as? ParseFailure
            }
        }
        print("T4 RasterImageHeader \(tally)")
        #expect(violations == 0, "\(violations) accepted headers broke an invariant")
        #expect(tally.iterations >= ParserMutationTests.iterations || tally.seconds >= 59, "\(tally)")
        #expect(tally.accepted > 0 && tally.rejected.values.reduce(0, +) > 0, "\(tally)")
    }

    // MARK: Watermark files

    static let validFile = #"{"id":"0f3c2a1e-5b6d-4c7e-8f90-a1b2c3d4e5f6","name":"Copyright","schema":1,"spec":{"anchor":"bottomRight","#
        + ##""color":"#FFFFFF","fontFamily":null,"fontWeight":"regular","image":null,"insetXPermille":20,"insetYPermille":20,"kind":"text","##
        + #""opacity":60,"rotation":0,"schema":1,"shadow":false,"sizePermille":30,"text":"© {year} {copyright}"}}"#

    @Test("Watermark files: the schema 1 shape decodes; a newer schema is unsupported; unknown or missing keys, wrong types, bad ids and oversize input are refused")
    func watermarkFiles() throws {
        let parsed = try WatermarkFileDecoder.decode(Array(Self.validFile.utf8))
        #expect(parsed.id == "0f3c2a1e-5b6d-4c7e-8f90-a1b2c3d4e5f6" && parsed.name == "Copyright")
        #expect(parsed.spec.kind == "text" && parsed.spec.text == "© {year} {copyright}" && parsed.spec.fontFamily == nil)
        #expect(parsed.spec.sizePermille == 30 && parsed.spec.opacity == 60 && parsed.spec.anchor == "bottomRight" && parsed.spec.image == nil)
        let image = Self.validFile.replacingOccurrences(of: #""image":null"#, with: #""image":{"format":"png","height":120,"sha256":"\#(String(repeating: "b", count: 64))","width":400}"#)
        #expect(try WatermarkFileDecoder.decode(Array(image.utf8)).spec.image?.width == 400)
        func kind(_ text: String) -> ParseFailure.Kind? {
            do {
                _ = try WatermarkFileDecoder.decode(Array(text.utf8))
                return nil
            } catch {
                return ((error as Any) as? ParseFailure)?.kind
            }
        }
        #expect(kind(Self.validFile.replacingOccurrences(of: #""schema":1,"spec""#, with: #""schema":2,"spec""#)) == .unsupported)
        #expect(kind(Self.validFile.replacingOccurrences(of: #""name":"Copyright","#, with: "")) == .malformed)
        #expect(kind(Self.validFile.replacingOccurrences(of: #""name":"Copyright","#, with: #""name":"Copyright","extra":1,"#)) == .malformed)
        #expect(kind(Self.validFile.replacingOccurrences(of: #""opacity":60"#, with: #""opacity":"60""#)) == .malformed)
        #expect(kind(Self.validFile.replacingOccurrences(of: #""opacity":60"#, with: #""opacity":60.5"#)) == .malformed)
        #expect(kind(Self.validFile.replacingOccurrences(of: "0f3c2a1e", with: "0F3C2A1E")) == .malformed)
        #expect(kind(Self.validFile.replacingOccurrences(of: #""shadow":false"#, with: #""shadow":0"#)) == .malformed)
        #expect(kind(Self.validFile.replacingOccurrences(of: #""name":"Copyright""#, with: #""name":"\#(String(repeating: "n", count: 200))""#)) == .limitExceeded)
        #expect(kind(Self.validFile + String(repeating: " ", count: 300 * 1024)) == .limitExceeded)
        #expect(kind("[]") == .malformed && kind("") == .malformed)
        #expect(kind(Self.validFile.replacingOccurrences(of: #""kind":"text","#, with: #""kind":"text","kind":"image","#)) == .malformed,
                "duplicate keys are refused by strict JSON")
    }

    @Test("Watermark-file mutations: 50,000 seeded mutations end in a parsed file that keeps its invariants or a typed failure")
    func watermarkFileMutations() {
        let corpus = [Array(Self.validFile.utf8)] + ParserMutationTests.seeds("watermark-file")
        var violations = 0
        let tally = ParserMutationTests.run(seed: 0x5EED_21C2, corpus: corpus) { input in
            do {
                let parsed = try WatermarkFileDecoder.decode(input)
                if parsed.id.utf8.count != 36 || parsed.name.unicodeScalars.count > 128 { violations += 1 }
                if (parsed.spec.text?.unicodeScalars.count ?? 0) > 1024 || parsed.spec.sizePermille < 0 { violations += 1 }
                return nil
            } catch {
                return (error as Any) as? ParseFailure
            }
        }
        print("T4 WatermarkFileDecoder \(tally)")
        #expect(violations == 0)
        #expect(tally.iterations >= ParserMutationTests.iterations || tally.seconds >= 59, "\(tally)")
        #expect(tally.rejected.values.reduce(0, +) > 0, "\(tally)")
    }
}
