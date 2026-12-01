import Foundation
import PhotoParsers
import Testing

/// S21a: the bounded HEIF/AVIF `meta` reader (`ISOBMFFImageReader`) that the export's in-process
/// output check uses to read the coded bit depth, the chroma format, the color declaration and
/// rotation boxes of every HEIC and AVIF it writes.
///
/// The committed seeds (Tests/Fixtures/fuzz-seeds/isobmff, synthetic, built box by box by
/// Tests/Fuzz/make_isobmff_seeds.py) come with `expect.json`, written by the **independent Python
/// reader** of the verifier. The Swift reader must report the same facts for every valid seed and
/// reject every hostile one with a typed ``ParseFailure``: the two implementations check each other.
@Suite("S21a ISOBMFF image facts (HEIC/AVIF meta box)")
struct ISOBMFFImageFactsTests {
    static let folder = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Tests/Fixtures/fuzz-seeds/isobmff", directoryHint: .isDirectory)

    static func seed(_ name: String) throws -> [UInt8] {
        [UInt8](try Data(contentsOf: folder.appending(path: name)))
    }

    static func expectations() throws -> [String: Any] {
        let data = try Data(contentsOf: folder.appending(path: "expect.json"))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    static func facts(_ bytes: [UInt8]) throws(ParseFailure) -> ISOBMFFImageFacts {
        try ISOBMFFImageReader.facts(prefix: bytes, fileLength: bytes.count)
    }

    @Test("Every committed seed: the Swift reader agrees with the independent Python reader's expect.json (facts, or a typed rejection)")
    func seedsAgreeWithThePythonReader() throws {
        let expected = try Self.expectations()
        #expect(expected.count >= 19)
        var accepted = 0, rejected = 0
        for (name, value) in expected.sorted(by: { $0.key < $1.key }) {
            let bytes = try Self.seed(name)
            if value as? String == "reject" {
                #expect(throws: ParseFailure.self, "\(name) must be rejected") { _ = try Self.facts(bytes) }
                rejected += 1
                continue
            }
            let want = try #require(value as? [String: Any], "\(name)")
            let got = try Self.facts(bytes)
            accepted += 1
            #expect(got.majorBrand == want["majorBrand"] as? String, "\(name)")
            #expect(got.primaryItemType == want["primaryItemType"] as? String, "\(name)")
            #expect(got.width == want["width"] as? Int && got.height == want["height"] as? Int, "\(name)")
            #expect(got.channelBits == want["channelBits"] as? [Int], "\(name)")
            #expect(got.codec == want["codec"] as? String, "\(name)")
            #expect(got.codecBitDepths == want["codecBitDepths"] as? [Int], "\(name)")
            #expect(got.chromaFormats == want["chromaFormats"] as? [String], "\(name)")
            #expect(got.iccProfileCount == want["iccProfileCount"] as? Int, "\(name)")
            let nclx = (want["nclx"] as? [[Any]] ?? []).map { ($0[0] as? Int ?? -1, $0[1] as? Int ?? -1, $0[2] as? Int ?? -1, $0[3] as? Bool ?? false) }
            #expect(got.nclx.count == nclx.count, "\(name)")
            for (index, triple) in got.nclx.enumerated() where index < nclx.count {
                #expect(triple.primaries == nclx[index].0 && triple.transfer == nclx[index].1 && triple.matrix == nclx[index].2
                    && triple.fullRange == nclx[index].3, "\(name)")
            }
            #expect(got.rotations == want["rotations"] as? [Int], "\(name)")
            #expect(got.mirrorCount == want["mirrorCount"] as? Int, "\(name)")
            #expect(got.exifItemCount == want["exifItemCount"] as? Int && got.xmpItemCount == want["xmpItemCount"] as? Int, "\(name)")
            #expect(got.itemCount == want["itemCount"] as? Int, "\(name)")
            #expect(got.streamBitDepth == want["streamBitDepth"] as? Int, "\(name)")
        }
        #expect(accepted >= 9 && rejected >= 10)
    }

    @Test("What the export check reads: depth 8 and 10, 4:2:0, ICC versus unspecified nclx, a rotation, a mirror, a tiled primary item")
    func factsForTheOutputCheck() throws {
        let p3 = try Self.facts(Self.seed("01-avif-8bit-p3-icc.bin"))
        #expect(p3.majorBrand == "avif" && p3.primaryItemType == "grid" && p3.width == 6960 && p3.height == 4640)
        #expect(p3.streamBitDepth == 8 && p3.chroma == "4:2:0" && p3.iccProfileCount == 1 && p3.nclx.isEmpty && p3.rotationOrMirror == 0)
        #expect(p3.iccProfileBytes == 132)
        let ten = try Self.facts(Self.seed("02-avif-10bit-rec2020-icc.bin"))
        #expect(ten.streamBitDepth == 10 && ten.xmpItemCount == 1 && ten.exifItemCount == 1)
        let srgb = try Self.facts(Self.seed("03-avif-srgb-unspecified-nclx.bin"))
        #expect(srgb.iccProfileCount == 0 && srgb.nclx == [ISOBMFFImageFacts.NCLX(primaries: 2, transfer: 2, matrix: 6, fullRange: true)],
                "ImageIO's sRGB AVIF: unspecified CICP and no profile (ADR-038)")
        let heic = try Self.facts(Self.seed("05-heic-10bit-single-item.bin"))
        #expect(heic.codec == "hvcC" && heic.streamBitDepth == 10 && heic.primaryItemType == "hvc1")
        #expect(try Self.facts(Self.seed("06-heic-rotated.bin")).rotationOrMirror == 3, "a rotation box is a finding for an export")
        #expect(try Self.facts(Self.seed("07-avif-mirrored-no-exif.bin")).rotationOrMirror == 1)
    }

    @Test("A depth the file does not state consistently is nil, never a guess: mixed codec depths, or pixi that disagrees with the codec")
    func inconsistentDepth() throws {
        var facts = try Self.facts(Self.seed("01-avif-8bit-p3-icc.bin"))
        #expect(facts.streamBitDepth == 8)
        facts.codecBitDepths = [8, 10]
        #expect(facts.streamBitDepth == nil)
        facts.codecBitDepths = [10]
        #expect(facts.streamBitDepth == nil, "pixi says 8, the codec says 10")
        facts.channelBits = []
        #expect(facts.streamBitDepth == 10, "without pixi the codec record decides")
        facts.chromaFormats = ["4:2:0", "4:4:4"]
        #expect(facts.chroma == nil)
    }

    @Test("Only the prefix is needed: mdat may lie beyond it; a meta box that does not end within the prefix is limitExceeded")
    func prefixOnly() throws {
        let whole = try Self.seed("04-heic-8bit-grid.bin")
        let metaEnd = whole.count - 72 // the 64-byte fake mdat and its 8-byte header
        let prefix = Array(whole[0..<metaEnd])
        let fromPrefix = try ISOBMFFImageReader.facts(prefix: prefix, fileLength: whole.count)
        let fromWhole = try Self.facts(whole)
        #expect(fromPrefix == fromWhole)
        let cut = Array(whole[0..<(metaEnd - 10)])
        let failure = #expect(throws: ParseFailure.self) { _ = try ISOBMFFImageReader.facts(prefix: cut, fileLength: whole.count) }
        #expect(failure?.kind == .limitExceeded)
        #expect(throws: ParseFailure.self) { _ = try ISOBMFFImageReader.facts(prefix: whole, fileLength: whole.count - 1) }
        let big = [UInt8](repeating: 0, count: ISOBMFFImageReader.maximumPrefixBytes + 1)
        let oversize = #expect(throws: ParseFailure.self) { _ = try ISOBMFFImageReader.facts(prefix: big, fileLength: big.count) }
        #expect(oversize?.kind == .limitExceeded)
    }

    @Test("Every truncation of every valid seed is a value or a typed failure (no trap, no read past the input)")
    func truncations() throws {
        var outcomes = (accepted: 0, rejected: 0)
        for name in ["01-avif-8bit-p3-icc.bin", "04-heic-8bit-grid.bin", "05-heic-10bit-single-item.bin", "09-avif-no-pixi-two-colr.bin"] {
            let bytes = try Self.seed(name)
            for length in 0...bytes.count {
                do {
                    _ = try ISOBMFFImageReader.facts(prefix: Array(bytes[0..<length]), fileLength: length)
                    outcomes.accepted += 1
                } catch {
                    outcomes.rejected += 1
                }
            }
        }
        #expect(outcomes.accepted >= 4 && outcomes.rejected > 1000, "\(outcomes)")
    }

    @Test("T4 (S21a): 50,000 seeded mutations of the HEIF/AVIF seeds end in facts that keep their invariants or a typed failure")
    func mutations() throws {
        let corpus = try (try Self.expectations()).keys.sorted().map { try Self.seed($0) }.filter { !$0.isEmpty }
        var violations = 0
        let tally = ParserMutationTests.run(seed: 0x5EED_0021, corpus: corpus) { input in
            do {
                let facts = try ISOBMFFImageReader.facts(prefix: input, fileLength: input.count)
                // av1C states 8, 10 or 12; hvcC states 8 + a 3-bit field (8…15, all legal HEVC depths).
                if facts.codecBitDepths.contains(where: { !(8...15).contains($0) }) { violations += 1 }
                if facts.rotations.contains(where: { !(0...3).contains($0) }) { violations += 1 }
                if facts.iccProfileCount < 0 || facts.itemCount > ISOBMFFImageReader.maximumItems { violations += 1 }
                if facts.majorBrand.utf8.count != 4 { violations += 1 }
                return nil
            } catch {
                return (error as Any) as? ParseFailure
            }
        }
        print("T4 ISOBMFFImageReader \(tally)")
        #expect(violations == 0)
        #expect(tally.iterations >= ParserMutationTests.iterations || tally.seconds >= 59, "\(tally)")
        #expect(tally.rejected.values.reduce(0, +) > 0 && tally.accepted > 0, "the mutations reach both outcomes: \(tally)")
    }
}
