import CoreGraphics
import Foundation
import ImageIO
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging

/// Batch B1-J (ADR-096 item 3): XMP is authoritative and complete; a JPEG's and a TIFF's IPTC-IIM is
/// best effort within its dataset bounds and its container, never an over-bound or cut entry, and
/// the item's one line says what IIM left out. The files are read back twice: by ImageIO (XMP) and
/// by this file's own IIM reader (JPEG APP13 / TIFF tag 33723 bytes), which checks every dataset
/// length against its bound and the keyword list against the prefix rule.
@Suite("B1-J IPTC-IIM limits through the real JPEG and TIFF encoders", .serialized)
struct B1JIPTCIIMLimitTests {
    static let all = ExportMetadataSettings(policy: .allSupported, keywords: true, ratingLabel: false, excludeLocation: false)
    /// IIM 4.2 record 2 bounds, written out again here (2:25 keywords 64 each, 2:100 three bytes).
    static let bounds: [Int: Int] = [5: 64, 25: 64, 80: 32, 90: 32, 92: 32, 95: 32, 100: 3, 101: 64, 116: 128, 120: 2000]

    // MARK: An independent IIM reader

    struct IIM {
        var datasets: [(record: Int, number: Int, value: Data)] = []
        var problems: [String] = []
        var app13Segments = 0
        var hasPhotoshopTag = false
        /// A TIFF's tag 700 (XMP) bytes, IFD 0's tags in order and its next-IFD pointer.
        var tiffXMP: Data?
        var tiffTags: [Int] = []
        var tiffNextIFD = 0
        func values(_ number: Int) -> [String] { datasets.filter { $0.record == 2 && $0.number == number }.map { String(decoding: $0.value, as: UTF8.self) } }
        var byteCount: Int { datasets.reduce(0) { $0 + 5 + $1.value.count } }
    }

    static func parseIIM(_ bytes: [UInt8], into result: inout IIM) {
        var index = 0
        while index < bytes.count {
            guard index + 5 <= bytes.count, bytes[index] == 0x1C else { result.problems.append("no tag marker at \(index)"); return }
            let length = Int(bytes[index + 3]) << 8 | Int(bytes[index + 4])
            guard length & 0x8000 == 0 else { result.problems.append("extended dataset at \(index)"); return }
            guard index + 5 + length <= bytes.count else { result.problems.append("dataset \(bytes[index + 1]):\(bytes[index + 2]) cut"); return }
            result.datasets.append((Int(bytes[index + 1]), Int(bytes[index + 2]), Data(bytes[(index + 5)..<(index + 5 + length)])))
            index += 5 + length
        }
    }

    /// Every APP13 segment of a JPEG; the Photoshop block's 8BIM resource 0x0404.
    static func jpegIIM(_ data: Data) -> IIM {
        var result = IIM()
        let bytes = [UInt8](data)
        var index = 2
        var block: [UInt8] = []
        while index + 4 <= bytes.count, bytes[index] == 0xFF, bytes[index + 1] != 0xDA {
            let length = Int(bytes[index + 2]) << 8 | Int(bytes[index + 3])
            guard length >= 2, index + 2 + length <= bytes.count else { result.problems.append("segment cut"); break }
            let payload = Array(bytes[(index + 4)..<(index + 2 + length)])
            if bytes[index + 1] == 0xED {
                result.app13Segments += 1
                guard payload.starts(with: Array("Photoshop 3.0".utf8) + [0]) else { result.problems.append("APP13 without signature"); break }
                block += payload.dropFirst(14)
            }
            index += 2 + length
        }
        var offset = 0
        while offset + 12 <= block.count {
            guard Array(block[offset..<(offset + 4)]) == Array("8BIM".utf8) else { result.problems.append("no 8BIM at \(offset)"); break }
            let identifier = Int(block[offset + 4]) << 8 | Int(block[offset + 5])
            offset += 7 + Int(block[offset + 6])
            offset += offset % 2
            guard offset + 4 <= block.count else { result.problems.append("resource header cut"); break }
            let size = Int(block[offset]) << 24 | Int(block[offset + 1]) << 16 | Int(block[offset + 2]) << 8 | Int(block[offset + 3])
            offset += 4
            guard offset + size <= block.count else { result.problems.append("resource 0x\(String(identifier, radix: 16)) cut"); break }
            if identifier == 0x0404 { parseIIM(Array(block[offset..<(offset + size)]), into: &result) }
            offset += size + size % 2
        }
        return result
    }

    /// Tag 33723 of a classic TIFF's IFD 0 (and whether tag 34377 exists).
    static func tiffIIM(_ data: Data) -> IIM {
        var result = IIM()
        let b = [UInt8](data)
        let little = b[0] == 0x49
        func u16(_ o: Int) -> Int { little ? Int(b[o]) | Int(b[o + 1]) << 8 : Int(b[o]) << 8 | Int(b[o + 1]) }
        func u32(_ o: Int) -> Int {
            little ? Int(b[o]) | Int(b[o + 1]) << 8 | Int(b[o + 2]) << 16 | Int(b[o + 3]) << 24
                : Int(b[o]) << 24 | Int(b[o + 1]) << 16 | Int(b[o + 2]) << 8 | Int(b[o + 3])
        }
        let ifd = u32(4)
        result.tiffNextIFD = u32(ifd + 2 + 12 * u16(ifd))
        for entry in 0..<u16(ifd) {
            let at = ifd + 2 + 12 * entry
            let tag = u16(at), count = u32(at + 4)
            result.tiffTags.append(tag)
            if tag == 34_377 { result.hasPhotoshopTag = true }
            if tag == 700, count > 4, u32(at + 8) + count <= b.count { result.tiffXMP = Data(b[u32(at + 8)..<(u32(at + 8) + count)]) }
            guard tag == 33_723 else { continue }
            let offset = count <= 4 ? at + 8 : u32(at + 8)
            guard offset + count <= b.count else { result.problems.append("tag 33723 out of the file"); continue }
            parseIIM(Array(b[offset..<(offset + count)]), into: &result)
        }
        return result
    }

    static func iim(_ data: Data, _ format: ExportFormat) -> IIM { format == .jpeg ? jpegIIM(data) : tiffIIM(data) }

    /// Every record 2 dataset within its bound, never cut, well formed.
    static func overBound(_ iim: IIM) -> [String] {
        iim.problems + iim.datasets.compactMap { item in
            guard item.record == 2, let bound = bounds[item.number], item.value.count > bound else { return nil }
            return "2:\(item.number) holds \(item.value.count) bytes (bound \(bound))"
        }
    }

    static func xmp(_ data: Data) throws -> CGImageMetadata {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        return try #require(CGImageSourceCopyMetadataAtIndex(source, 0, nil))
    }

    static func evidence(_ name: String, _ data: Data) {
        guard let s21eEvidence else { return }
        try? FileManager.default.createDirectory(at: s21eEvidence, withIntermediateDirectories: true)
        try? data.write(to: s21eEvidence.appending(path: name))
    }

    /// The catalog's values over the original's capture fields.
    static func metadata(_ overrides: [DescriptiveField: String], keywords: [String] = [], paths: [String] = []) -> OutputMetadata {
        S21aSupport.capture().applying(ExportDescriptive(overrides: overrides, keywords: ExportKeywordList(flat: keywords, hierarchical: paths)),
                                       settings: Self.all)
    }

    /// `count` distinct keywords of exactly `bytes` UTF-8 bytes; with `wide`, mostly 3-byte characters.
    static func keywords(_ count: Int, bytes: Int, wide: Bool = false) -> [String] {
        (0..<count).map { index in
            let head = String(format: "k%04d-", index)
            let rest = bytes - head.utf8.count
            return head + (wide ? String(repeating: "京", count: rest / 3) + String(repeating: "x", count: rest % 3) : String(repeating: "x", count: rest))
        }
    }

    // MARK: The plan

    @Test("The plan: values within their bounds pass whole and say nothing; a value over its bound is XMP only and named once; keywords are the longest prefix within 64 bytes each and the container")
    func plan() {
        let normal = Self.metadata([.title: "Dusk", .city: "Kyoto"], keywords: ["Japan", "Kyoto"])
        let within = IPTCIIM.plan(normal, capacity: ExportDescriptiveLimits.maximumJPEGIIMBytes)
        #expect(within.note == nil && within.keywords == ["Japan", "Kyoto"] && within.omitted.isEmpty)
        #expect(within.datasets.map(\.number) == [5, 25, 25, 90], "dataset number order: \(within.datasets.map(\.number))")
        // Fields over their bounds.
        let long = Self.metadata([.title: String(repeating: "t", count: 65), .creator: String(repeating: "c", count: 33),
                                  .caption: String(repeating: "京", count: 700), .city: "Kyoto"])
        let fields = IPTCIIM.plan(long, capacity: nil)
        #expect(fields.omitted == [.title, .creator, .caption] && fields.datasets.map(\.number) == [90])
        #expect(fields.note == "IPTC title, caption, creator not written (too long); full values in XMP")
        // A keyword over 64 bytes at index 2: the two before it.
        let long64 = String(repeating: "k", count: 65)
        let stopped = IPTCIIM.plan(Self.metadata([:], keywords: ["a", "b", long64, "d"]), capacity: nil)
        #expect(stopped.keywords == ["a", "b"] && stopped.keywordTotal == 4 && stopped.keywordTooLong)
        #expect(stopped.note == "IPTC keywords limited to 2; full list in XMP")
        let none = IPTCIIM.plan(Self.metadata([.title: String(repeating: "t", count: 65)], keywords: [long64, "b"]), capacity: nil)
        #expect(none.keywords.isEmpty && none.note == "IPTC title, keywords not written (too long); full values in XMP")
        // The container: 1,024 keywords of 64 bytes, 69 bytes each in IIM, after the 15-byte envelope.
        let many = Self.metadata([:], keywords: Self.keywords(1024, bytes: 64))
        let jpeg = IPTCIIM.plan(many, capacity: ExportDescriptiveLimits.maximumJPEGIIMBytes)
        #expect(jpeg.keywords.count == (65_478 - 15) / 69 && jpeg.keywords.count == 948 && jpeg.byteCount <= 65_478)
        #expect(jpeg.note == "IPTC keywords limited to 948; full list in XMP")
        let tiff = IPTCIIM.plan(many, capacity: nil)
        #expect(tiff.keywords.count == 1024 && tiff.note == nil)
        // An original's country code over three bytes is XMP only too.
        var source = S21aSupport.capture()
        source.extended = OutputExtendedMetadata()
        source.extended?.iptc = OutputIPTC(country: "Japan", countryCode: "JPNX")
        source.extended?.carryOverIIMBoundsInXMPOnly()
        #expect(source.extended?.xmpOnly?.countryCode == "JPNX" && source.extended?.iptc?.countryCode == nil)
        #expect(IPTCIIM.plan(source, capacity: nil).note == "IPTC country code not written (too long); full values in XMP")
        // Nothing to say under the default policy.
        #expect(IPTCIIM.plan(S21aSupport.capture(), capacity: nil) == IPTCIIMPlan())
    }

    // MARK: Long values

    @Test("Long title, caption, creator, copyright and location text: in JPEG and TIFF no IIM dataset is over its bound or cut, those fields have no IIM dataset, XMP holds every value whole, and the item's one line names them",
          arguments: [ExportFormat.jpeg, .tiff])
    func longValues(_ format: ExportFormat) throws {
        let values: [DescriptiveField: String] = [
            .title: "A title that is longer than sixty-four bytes: 京都の夕暮れ、鴨川のほとりで",   // 88 bytes
            .caption: String(repeating: "京", count: 700),                                     // 2,100 bytes
            .creator: "Ada Lovelace Photography Studio GmbH",                                  // 36
            .copyright: String(repeating: "©", count: 65),                                     // 130
            .sublocation: String(repeating: "s", count: 33), .city: String(repeating: "京", count: 11), .state: String(repeating: "p", count: 33),
            .country: String(repeating: "n", count: 65),
        ]
        let metadata = Self.metadata(values, keywords: ["Kyoto", "Japan"])
        let (data, facts) = try S21aSupport.encode(ExportSettings(format: format).with(metadata: Self.all), metadata: metadata)
        Self.evidence("b1j-iim-long-values.\(format.fileExtension)", data)
        let iim = Self.iim(data, format)
        #expect(Self.overBound(iim).isEmpty, "\(format): \(Self.overBound(iim))")
        let numbers = Set(iim.datasets.filter { $0.record == 2 }.map(\.number))
        #expect(numbers.isDisjoint(with: [5, 80, 90, 92, 95, 101, 116, 120]), "\(format): \(numbers.sorted())")
        #expect(iim.values(25) == ["Kyoto", "Japan"], "\(format): the keywords fit")
        #expect(!iim.hasPhotoshopTag)
        if format == .tiff {
            // The values are in tag 700 itself (ImageIO's merged reading could also come from IIM).
            let packet = String(decoding: iim.tiffXMP ?? Data(), as: UTF8.self)
            #expect(packet.contains(values[.title]!) && packet.contains(values[.caption]!) && packet.contains(values[.state]!), "tag 700: \(packet.count) bytes")
        }
        let xmp = try Self.xmp(data)
        #expect(S21eEncoderMetadataTests.xmpList(xmp, "dc:title") == [values[.title]!])
        #expect(S21eEncoderMetadataTests.xmpList(xmp, "dc:description") == [values[.caption]!])
        #expect(S21eEncoderMetadataTests.xmpList(xmp, "dc:creator") == [values[.creator]!])
        #expect(S21eEncoderMetadataTests.xmpList(xmp, "dc:rights") == [values[.copyright]!])
        #expect(S21eEncoderMetadataTests.xmpString(xmp, "photoshop:City") == values[.city])
        #expect(S21eEncoderMetadataTests.xmpString(xmp, "photoshop:State") == values[.state])
        #expect(S21eEncoderMetadataTests.xmpString(xmp, "photoshop:Country") == values[.country])
        #expect(S21eEncoderMetadataTests.xmpString(xmp, "Iptc4xmpCore:Location") == values[.sublocation])
        #expect(S21eEncoderMetadataTests.xmpList(xmp, "dc:subject").sorted() == ["Japan", "Kyoto"])
        #expect(facts.iptcNote == "IPTC title, caption, creator, copyright, sublocation, city, state, country not written (too long); full values in XMP")
        let inspection = try S21aSupport.inspect(data, format)
        #expect(inspection.failedCheck(expectedWidth: 64, expectedHeight: 48, settings: ExportSettings(format: format).with(metadata: Self.all)) == nil)
        writeS21eEvidence("b1j-iim-long-values-\(format.rawValue).json", [
            "bytes": data.count, "iimDatasets": iim.datasets.map { "\($0.record):\($0.number)/\($0.value.count)" }, "note": facts.iptcNote ?? "",
        ])
    }

    // MARK: Many keywords

    @Test("1,024 keywords of 64 bytes: a JPEG's IIM holds the longest prefix one APP13 segment takes (948, in order, whole) and its line says so; a TIFF's holds all 1,024 and says nothing; XMP holds all 1,024 in both",
          arguments: [(ExportFormat.jpeg, false), (.tiff, false), (.jpeg, true), (.tiff, true)])
    func manyKeywords(_ format: ExportFormat, _ wide: Bool) throws {
        let list = Self.keywords(1024, bytes: 64, wide: wide)
        #expect(list.allSatisfy { $0.utf8.count == 64 } && Set(list).count == 1024)
        let metadata = Self.metadata([.title: "Dusk"], keywords: list, paths: ["Places|Kyoto"])
        #expect(metadata.catalogNotWritten.isEmpty, "within the export's keyword bounds")
        let (data, facts) = try S21aSupport.encode(ExportSettings(format: format).with(metadata: Self.all), metadata: metadata)
        Self.evidence("b1j-iim-1024-keywords\(wide ? "-wide" : "").\(format.fileExtension)", data)
        let iim = Self.iim(data, format)
        #expect(Self.overBound(iim).isEmpty, "\(format): \(Self.overBound(iim))")
        let written = iim.values(25)
        let expected = format == .jpeg ? 948 : 1024
        #expect(written == Array(list.prefix(expected)), "\(format): \(written.count) IIM keywords, a prefix of the list in order")
        #expect(iim.values(5) == ["Dusk"])
        // The plan's size model is the block ImageIO wrote, byte for byte.
        let plan = IPTCIIM.plan(metadata, capacity: format == .jpeg ? ExportDescriptiveLimits.maximumJPEGIIMBytes : nil)
        #expect(iim.byteCount == plan.byteCount, "\(format): \(iim.byteCount) bytes in the file, \(plan.byteCount) planned")
        if format == .jpeg {
            #expect(iim.app13Segments == 1 && iim.byteCount <= ExportDescriptiveLimits.maximumJPEGIIMBytes, "\(iim.app13Segments) segments, \(iim.byteCount) bytes")
            #expect(facts.iptcNote == "IPTC keywords limited to 948; full list in XMP")
        } else {
            #expect(facts.iptcNote == nil)
        }
        let xmp = try Self.xmp(data)
        let subject = S21eEncoderMetadataTests.xmpList(xmp, "dc:subject")
        #expect(subject.count == 1024 && Set(subject) == Set(list), "\(format): dc:subject holds \(subject.count)")
        writeS21eEvidence("b1j-iim-1024-keywords\(wide ? "-wide" : "")-\(format.rawValue).json", [
            "bytes": data.count, "iimKeywords": written.count, "iimBytes": iim.byteCount, "app13Segments": iim.app13Segments,
            "xmpSubject": subject.count, "note": facts.iptcNote ?? "",
        ])
    }

    @Test("A keyword over 64 bytes in the list: JPEG and TIFF IIM carry the keywords before it, whole; XMP carries the whole list; one line says how many",
          arguments: [ExportFormat.jpeg, .tiff])
    func keywordOverBound(_ format: ExportFormat) throws {
        let long = "a keyword that is longer than the sixty-four bytes IPTC-IIM allows"      // 66 bytes
        let list = ["Kyoto", "Japan", long, "Night"]
        let metadata = Self.metadata([:], keywords: list)
        #expect(metadata.catalogNotes == [ExportDescriptiveLimits.keywordsXMPOnlyNote] && metadata.extended?.xmpOnly?.keywords == list)
        let (data, facts) = try S21aSupport.encode(ExportSettings(format: format).with(metadata: Self.all), metadata: metadata)
        let iim = Self.iim(data, format)
        #expect(Self.overBound(iim).isEmpty && iim.values(25) == ["Kyoto", "Japan"], "\(format): \(iim.values(25))")
        let subject = S21eEncoderMetadataTests.xmpList(try Self.xmp(data), "dc:subject")
        #expect(subject.sorted() == list.sorted())
        #expect(facts.iptcNote == "IPTC keywords limited to 2; full list in XMP")
    }

    // MARK: Unchanged where nothing is cut

    @Test("Nothing over a bound: the JPEG's and TIFF's IPTC dictionaries are the ones before the rule, their IIM holds every value, and no line is written; an output without descriptive XMP is S21a's call (no packet of ours, no IIM step)",
          arguments: [ExportFormat.jpeg, .tiff])
    func normalCaseUnchanged(_ format: ExportFormat) throws {
        let metadata = Self.metadata([.title: "Dusk — 京都", .caption: "Evening", .creator: "Ada", .copyright: "© 2026", .city: "Kyoto"],
                                     keywords: ["Japan", "Kyoto", "京都"], paths: ["Places|Japan|Kyoto"])
        let plan = IPTCIIM.plan(metadata, capacity: format == .jpeg ? ExportDescriptiveLimits.maximumJPEGIIMBytes : nil)
        #expect(plan.note == nil && plan.omitted.isEmpty && plan.keywords == ["Japan", "Kyoto", "京都"])
        let properties = ImageIOEncoding.destinationProperties(metadata, quality: format == .jpeg ? 0.9 : nil, ppi: 240)
        #expect((IPTCIIM.limiting(properties, to: plan) as NSDictionary).isEqual(to: properties as [AnyHashable: Any]))
        let (data, facts) = try S21aSupport.encode(ExportSettings(format: format).with(metadata: Self.all), metadata: metadata)
        #expect(facts.iptcNote == nil)
        let iim = Self.iim(data, format)
        let found = iim.datasets.filter { $0.record == 2 && $0.number != 0 }.map { "\($0.number)=\(String(decoding: $0.value, as: UTF8.self))" }.sorted()
        #expect(found == ["116=© 2026", "120=Evening", "25=Japan", "25=Kyoto", "25=京都", "5=Dusk — 京都", "80=Ada", "90=Kyoto"], "\(format): \(found)")
        // No descriptive XMP (the original's short values only): no packet of ours, the IIM rule changes nothing.
        var plain = S21aSupport.capture()
        plain.extended = OutputExtendedMetadata()
        plain.extended?.iptc = OutputIPTC(title: "File title", creators: ["Test Artist"], city: "Nara", country: "Japan", countryCode: "JPN")
        let plainPacket = try OutputXMP.tiffPacket(plain)
        let plainSegments = try OutputXMP.jpegSegments(plain)
        #expect(!OutputXMP.carriesDescriptiveXMP(plain) && plainPacket == nil && plainSegments == nil)
        let plainProperties = ImageIOEncoding.destinationProperties(plain, quality: nil, ppi: 240)
        let plainPlan = IPTCIIM.plan(plain, capacity: ExportDescriptiveLimits.maximumJPEGIIMBytes)
        #expect(plainPlan.note == nil && (IPTCIIM.limiting(plainProperties, to: plainPlan) as NSDictionary).isEqual(to: plainProperties as [AnyHashable: Any]))
    }

    // MARK: The TIFF packet

    @Test("Tag 700 of a TIFF: added to IFD 0 (written again in tag order at the end, the old one zeroed) or replaced; the file still decodes, keeps its other tags and IIM, and ImageIO reads the packet")
    func tiffXMPTag() throws {
        let image = try ImageIOEncoding.makeImage(try S21aSupport.raster(bits: 16))
        func tiff(excludeXMP: Bool) throws -> NSMutableData {
            let data = NSMutableData()
            let destination = try #require(CGImageDestinationCreateWithData(data as CFMutableData, "public.tiff" as CFString, 1, nil))
            var properties: [CFString: Any] = [kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCObjectName: "Short"],
                                               kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFArtist: "Ada"]]
            if excludeXMP { properties[kCGImageMetadataShouldExcludeXMP] = true }
            CGImageDestinationAddImage(destination, image, properties as CFDictionary)
            #expect(CGImageDestinationFinalize(destination))
            return data
        }
        var metadata = OutputMetadata(software: "t")
        metadata.extended = OutputExtendedMetadata()
        metadata.extended?.xmpDescription = String(repeating: "𠀋", count: 2000)
        metadata.catalogFields = ["Caption"]
        let packet = try #require(try OutputXMP.tiffPacket(metadata))
        for exclude in [true, false] {
            let file = try tiff(excludeXMP: exclude)
            let before = Self.tiffIIM(file as Data)
            #expect(before.tiffXMP == nil || !exclude, "ImageIO wrote no tag 700 when told to exclude XMP")
            try IPTCIIM.setTIFFXMP(packet, in: MemoryOutputFile(data: file))
            let after = Self.tiffIIM(file as Data)
            #expect(after.tiffXMP == packet && after.values(5) == ["Short"] && after.problems.isEmpty)
            let source = try #require(CGImageSourceCreateWithData(file as CFData, nil))
            #expect(CGImageSourceCreateImageAtIndex(source, 0, nil) != nil, "decodes")
            let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
            #expect((properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[kCGImagePropertyTIFFArtist] as? String == "Ada")
            let xmp = try #require(CGImageSourceCopyMetadataAtIndex(source, 0, nil))
            #expect(S21eEncoderMetadataTests.xmpList(xmp, "dc:description") == [String(repeating: "𠀋", count: 2000)])
        }
        #expect(throws: PhotoError.self) { try IPTCIIM.setTIFFXMP(packet, in: MemoryOutputFile(data: NSMutableData(data: Data("not a tiff".utf8)))) }
    }

    /// A hand-built classic TIFF: IFD 0 with width, height, an old tag 700 and tag 33723, a non-zero
    /// next-IFD pointer to IFD 1 (one entry), in either byte order.
    static func handBuiltTIFF(little: Bool) -> Data {
        func u16(_ v: Int) -> [UInt8] { little ? [UInt8(v & 0xFF), UInt8(v >> 8)] : [UInt8(v >> 8), UInt8(v & 0xFF)] }
        func u32(_ v: Int) -> [UInt8] { let b = (0..<4).map { UInt8((v >> (8 * $0)) & 0xFF) }; return little ? b : b.reversed() }
        func entry(_ tag: Int, _ type: Int, _ count: Int, _ value: Int) -> [UInt8] {
            let inline = type == 3 && count == 1 ? (little ? u16(value) + [0, 0] : u16(value) + [0, 0]) : u32(value)
            return u16(tag) + u16(type) + u32(count) + inline
        }
        let oldXMP = Array("OLD-XMP-PACKET-SECRET".utf8)                      // 21 bytes at 8
        let iim: [UInt8] = [0x1C, 2, 5, 0, 4] + Array("Dusk".utf8)          // 9 bytes at 30
        let ifd0 = 40, entries = 4
        let ifd1 = ifd0 + 2 + 12 * entries + 4                                // 94
        var file: [UInt8] = (little ? [0x49, 0x49] : [0x4D, 0x4D]) + u16(42) + u32(ifd0)
        file += oldXMP + [0]                                                  // 8..<30
        file += iim + [0]                                                     // 30..<40
        file += u16(entries) + entry(256, 3, 1, 8) + entry(257, 3, 1, 6) + entry(700, 1, oldXMP.count, 8) + entry(33_723, 7, iim.count, 30)
        file += u32(ifd1)
        file += u16(1) + entry(254, 4, 1, 1) + u32(0)
        return Data(file)
    }

    @Test("setTIFFXMP on a hand-built TIFF in both byte orders, in memory and through a file handle: tag 700 replaced, the old packet and IFD zeroed, the other tags and the next-IFD pointer kept, tags in order",
          arguments: [true, false])
    func tiffXMPHandBuilt(_ little: Bool) throws {
        let packet = Data("<x:xmpmeta xmlns:x=\"adobe:ns:meta/\">new</x:xmpmeta>".utf8)
        let original = Self.handBuiltTIFF(little: little)
        let before = Self.tiffIIM(original)
        #expect(before.tiffTags == [256, 257, 700, 33_723] && before.tiffNextIFD == 94 && before.tiffXMP == Data("OLD-XMP-PACKET-SECRET".utf8))
        // In memory.
        let memory = NSMutableData(data: original)
        try IPTCIIM.setTIFFXMP(packet, in: MemoryOutputFile(data: memory))
        // Through a file handle (the URL destination's path).
        let url = FileManager.default.temporaryDirectory.appending(path: "b1j-tiff-\(UUID().uuidString).tif")
        try original.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let handle = try FileHandle(forUpdating: url)
        try IPTCIIM.setTIFFXMP(packet, in: HandleOutputFile(handle: handle))
        try handle.close()
        let onDisk = try Data(contentsOf: url)
        #expect(onDisk == memory as Data, "both backends write the same bytes")
        let after = Self.tiffIIM(onDisk)
        #expect(after.tiffTags == [256, 257, 700, 33_723] && after.tiffNextIFD == 94 && after.tiffXMP == packet, "\(after.tiffTags) \(after.tiffNextIFD)")
        #expect(after.values(5) == ["Dusk"] && after.problems.isEmpty, "the IIM tag still points at its block")
        #expect(onDisk.range(of: Data("OLD-XMP".utf8)) == nil, "the old packet is zeroed")
        #expect(onDisk.subdata(in: 40..<94).allSatisfy { $0 == 0 }, "the old IFD 0 is zeroed")
        #expect(onDisk.subdata(in: 0..<94) != original.subdata(in: 0..<94) && onDisk.subdata(in: 94..<original.count) == original.subdata(in: 94..<original.count),
                "IFD 1 untouched")
        #expect(after.tiffNextIFD == 94 && onDisk.count % 2 == 0)
    }

    /// A file that claims to be almost 4 GiB long: the bound is checked before any write.
    final class HugeFile: OutputFileEditing {
        let small: Data
        var writes = 0
        init(_ small: Data) { self.small = small }
        var length: Int { Int(UInt32.max) - 16 }
        func read(at offset: Int, count: Int) throws -> Data { small.subdata(in: offset..<(offset + count)) }
        func write(_ data: Data, at offset: Int) throws { writes += 1 }
    }

    @Test("setTIFFXMP refuses a file that would pass 4 GiB before writing anything")
    func tiffXMPFourGiB() {
        let huge = HugeFile(Self.handBuiltTIFF(little: true))
        #expect(throws: PhotoError.self) { try IPTCIIM.setTIFFXMP(Data(repeating: 0x20, count: 64), in: huge) }
        #expect(huge.writes == 0)
    }

    @Test("A TIFF to a URL destination gets its own XMP packet through the file handle path, and its IIM within bounds")
    func tiffURLDestination() throws {
        let metadata = Self.metadata([.title: String(repeating: "t", count: 65), .caption: "Evening"], keywords: ["Kyoto"])
        let url = FileManager.default.temporaryDirectory.appending(path: "b1j-url-\(UUID().uuidString).tif")
        defer { try? FileManager.default.removeItem(at: url) }
        let settings = ExportSettings(format: .tiff).with(metadata: Self.all)
        let raster = try S21aSupport.raster(bits: settings.rasterBitDepth)
        let facts = try ImageIOTIFFEncoder().encode(raster, metadata: metadata, settings: settings, sink: .temporaryURL(url), isCancelled: { false })
        let data = try Data(contentsOf: url)
        let iim = Self.tiffIIM(data)
        #expect(Self.overBound(iim).isEmpty && iim.values(5).isEmpty && iim.values(120) == ["Evening"] && iim.values(25) == ["Kyoto"])
        #expect(String(decoding: iim.tiffXMP ?? Data(), as: UTF8.self).contains(String(repeating: "t", count: 65)))
        #expect(facts.iptcNote == "IPTC title not written (too long); full values in XMP")
        #expect(CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) } != nil, "decodes")
    }

    // MARK: The JPEG check

    @Test("The JPEG's IIM block is checked against the plan after encoding: a block ImageIO cannot store (its APP13 length wraps) fails the item with \"metadata could not be written: IPTC-IIM\", never a corrupt APP13 shipped")
    func jpegBlockIsChecked() throws {
        let metadata = Self.metadata([:], keywords: Self.keywords(1024, bytes: 64))
        var encoder = ImageIOJPEGEncoder()
        encoder.iimCapacity = 70_000                                           // above what one APP13 segment holds
        let settings = ExportSettings(format: .jpeg).with(metadata: Self.all)
        let raster = try S21aSupport.raster(bits: 8)
        #expect {
            _ = try encoder.encode(raster, metadata: metadata, settings: settings, sink: .consumer(MemorySink()), isCancelled: { false })
        } throws: { error in
            (error as? PhotoError)?.safeDiagnostic == "metadata could not be written: IPTC-IIM"
        }
        // The header reader itself: a well-formed block, a cut dataset, a wrapped segment length, none.
        func header(_ app13: [UInt8], declared: Int? = nil) -> Data {
            let length = declared ?? app13.count + 2
            return Data([0xFF, 0xD8, 0xFF, 0xED, UInt8(length >> 8), UInt8(length & 0xFF)] + app13)
        }
        func photoshop(_ iim: [UInt8]) -> [UInt8] {
            let size = iim.count
            return Array("Photoshop 3.0".utf8) + [0] + Array("8BIM".utf8) + [0x04, 0x04, 0, 0, 0, 0, UInt8(size >> 8), UInt8(size & 0xFF)] + iim
                + (size % 2 == 1 ? [0] : [])
        }
        let good: [UInt8] = [0x1C, 1, 90, 0, 3, 0x1B, 0x25, 0x47, 0x1C, 2, 0, 0, 2, 0, 2, 0x1C, 2, 5, 0, 4] + Array("Dusk".utf8)
        let read = IPTCIIM.jpegBlock(inHeader: header(photoshop(good)))
        #expect(read.bytes == good.count && read.problem == nil)
        let cut = Array(good.dropLast(2))
        var cutBlock = photoshop(cut)
        cutBlock[13 + 1 + 4 + 2 + 2 + 3] = UInt8(good.count)                  // the resource claims the uncut size
        #expect(IPTCIIM.jpegBlock(inHeader: header(cutBlock)).problem != nil)
        #expect(IPTCIIM.jpegBlock(inHeader: header(photoshop(good), declared: 16)).problem != nil, "a wrapped segment length")
        let none = IPTCIIM.jpegBlock(inHeader: Data([0xFF, 0xD8]))
        #expect(none.bytes == nil && none.problem == nil)
        var plan = IPTCIIMPlan()
        plan.datasets = [.init(number: 5, value: "Dusk")]
        #expect(throws: Never.self) { try IPTCIIM.checkJPEG(header: header(photoshop(good)), plan: plan) }
        #expect(throws: PhotoError.self) { try IPTCIIM.checkJPEG(header: header(photoshop(good)), plan: IPTCIIMPlan()) }
        #expect(throws: PhotoError.self) { try IPTCIIM.checkJPEG(header: nil, plan: plan) }
        #expect(throws: Never.self) { try IPTCIIM.checkJPEG(header: header(photoshop([])), plan: IPTCIIMPlan()) }   // ImageIO's empty 0x0404
    }

    @Test("A caption or a creator alone (the XMP objects ImageIO's writers turn into IIM only): JPEG and TIFF carry it whole in their XMP packet and not in IIM",
          arguments: [ExportFormat.jpeg, .tiff])
    func captionOrCreatorAlone(_ format: ExportFormat) throws {
        for overrides in [[DescriptiveField.caption: String(repeating: "京", count: 700)], [.creator: String(repeating: "c", count: 40)]] {
            let metadata = Self.metadata(overrides)
            let (data, facts) = try S21aSupport.encode(ExportSettings(format: format).with(metadata: Self.all), metadata: metadata)
            let iim = Self.iim(data, format)
            #expect(Self.overBound(iim).isEmpty && iim.values(120).isEmpty && iim.values(80).isEmpty, "\(format): \(iim.datasets.map(\.number))")
            let xmp = try Self.xmp(data)
            let field = overrides.keys.first!
            #expect(S21eEncoderMetadataTests.xmpList(xmp, field == .caption ? "dc:description" : "dc:creator") == [overrides[field]!])
            #expect(facts.iptcNote == "IPTC \(field.rawValue) not written (too long); full values in XMP")
        }
    }

    // MARK: Formats without IIM

    @Test("PNG, HEIC and AVIF are unchanged by the rule: no line, and a keyword over 64 bytes still keeps the list out of their IPTC dictionary",
          arguments: [ExportFormat.png, .heic, .avif])
    func otherFormatsUnchanged(_ format: ExportFormat) throws {
        let long = String(repeating: "k", count: 65)
        let metadata = Self.metadata([.title: String(repeating: "t", count: 65)], keywords: ["a", long])
        let iptc = ImageIOEncoding.extendedDictionaries(metadata)[kCGImagePropertyIPTCDictionary] as? [CFString: Any]
        #expect(iptc?[kCGImagePropertyIPTCKeywords] == nil && iptc?[kCGImagePropertyIPTCObjectName] == nil)
        let (data, facts) = try S21aSupport.encode(ExportSettings(format: format).with(metadata: Self.all), metadata: metadata)
        #expect(facts.iptcNote == nil)
        let subject = S21eEncoderMetadataTests.xmpList(try Self.xmp(data), "dc:subject")
        #expect(subject.sorted() == ["a", long].sorted())
    }
}
