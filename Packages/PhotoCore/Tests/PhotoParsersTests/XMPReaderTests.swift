import Foundation
import PhotoParsers
import Testing

/// S22a A1: the strict XMP reader. Limits at and over each bound, encodings, DTD and entity
/// refusal, CDATA, prefix renaming and shadowing, the RDF property forms, both correction
/// placements, language alternatives, ordered and unordered containers, and every committed
/// hostile vector against its hand-stated verdict (`Tests/Fixtures/xmp/MANIFEST.json`).
@Suite("S22a XMP reader")
struct XMPReaderTests {
    static let crs = XMPNamespace.cameraRaw

    static func properties(_ bytes: [UInt8]) throws -> XMPPropertySet {
        try RDFPropertyReader.read(try XMPReader.parse(bytes))
    }

    static func scalar(_ set: XMPPropertySet, _ local: String) -> [String] {
        set.properties.compactMap { property in
            guard property.name == XMPName(crs, local), case .scalar(let text) = property.value else { return nil }
            return text
        }
    }

    // MARK: Limits

    @Test("Size: exactly the byte limit parses; one byte more is limitExceeded before any parsing")
    func byteLimit() throws {
        let bytes = XMPBuilder.packet([("Exposure2012", "+0.50")])
        #expect(XMPBuilder.failure(bytes, limits: XMPLimits(maximumBytes: bytes.count)) == nil)
        let over = XMPBuilder.failure(bytes, limits: XMPLimits(maximumBytes: bytes.count - 1))
        #expect(over?.kind == .limitExceeded)
        let huge = [UInt8](repeating: 0x20, count: (8 << 20) + 1)
        #expect(XMPBuilder.failure(huge)?.kind == .limitExceeded, "8 MiB + 1 under the standard limits")
        #expect(XMPBuilder.failure([])?.kind == .malformed, "empty input")
    }

    @Test("Depth: 96 nested elements parse; the 97th is limitExceeded")
    func depthLimit() {
        func nested(_ depth: Int) -> [UInt8] {
            Array((String(repeating: "<a>", count: depth) + String(repeating: "</a>", count: depth)).utf8)
        }
        #expect(XMPBuilder.failure(nested(96)) == nil)
        #expect(XMPBuilder.failure(nested(97))?.kind == .limitExceeded)
        #expect(XMPBuilder.failure(nested(3), limits: XMPLimits(maximumDepth: 3)) == nil)
        #expect(XMPBuilder.failure(nested(4), limits: XMPLimits(maximumDepth: 3))?.kind == .limitExceeded)
    }

    @Test("Nodes: elements plus attributes are counted; 100,000 parse and 100,001 are limitExceeded")
    func nodeLimit() {
        func flat(_ children: Int) -> [UInt8] {
            Array(("<a>" + String(repeating: "<b/>", count: children) + "</a>").utf8)
        }
        #expect(XMPBuilder.failure(flat(99_999)) == nil, "root + 99,999 children = 100,000 nodes")
        #expect(XMPBuilder.failure(flat(100_000))?.kind == .limitExceeded)
        let attributes = Array("<a p=\"1\" q=\"2\"><b r=\"3\"/></a>".utf8)
        #expect(XMPBuilder.failure(attributes, limits: XMPLimits(maximumNodes: 5)) == nil, "2 elements + 3 attributes")
        #expect(XMPBuilder.failure(attributes, limits: XMPLimits(maximumNodes: 4))?.kind == .limitExceeded)
    }

    @Test("Text: character data, CDATA and attribute values are counted together; 4 MiB parses and one byte more is limitExceeded")
    func textLimit() {
        let exact = Array(("<a>" + String(repeating: "t", count: 4 << 20) + "</a>").utf8)
        #expect(XMPBuilder.failure(exact) == nil)
        let over = Array(("<a>" + String(repeating: "t", count: (4 << 20) + 1) + "</a>").utf8)
        #expect(XMPBuilder.failure(over)?.kind == .limitExceeded)
        let mixed = Array("<a v=\"1234\">56<![CDATA[78]]></a>".utf8)
        #expect(XMPBuilder.failure(mixed, limits: XMPLimits(maximumTextBytes: 8)) == nil)
        #expect(XMPBuilder.failure(mixed, limits: XMPLimits(maximumTextBytes: 7))?.kind == .limitExceeded)
    }

    // MARK: Encoding

    @Test("A UTF-8 byte order mark is accepted and recorded; UTF-16 and UTF-32 are unsupported with the reason 'encoding'")
    func encodings() throws {
        let plain = XMPBuilder.packet([("Exposure2012", "+0.50")])
        #expect(try XMPReader.parse(plain).hasByteOrderMark == false)
        var marked: [UInt8] = [0xEF, 0xBB, 0xBF]
        marked.append(contentsOf: plain)
        #expect(try XMPReader.parse(marked).hasByteOrderMark)
        let text = String(decoding: plain, as: UTF8.self)
        func encoded(_ mark: [UInt8], _ encoding: String.Encoding) -> [UInt8] {
            var bytes = mark
            bytes.append(contentsOf: text.data(using: encoding) ?? Data())
            return bytes
        }
        func declared(_ declaration: String) -> [UInt8] {
            var bytes = Array(declaration.utf8)
            bytes.append(contentsOf: plain)
            return bytes
        }
        var candidates: [[UInt8]] = []
        candidates.append(encoded([0xFF, 0xFE], .utf16LittleEndian))
        candidates.append(encoded([0xFE, 0xFF], .utf16BigEndian))
        candidates.append(encoded([], .utf16LittleEndian))
        candidates.append(encoded([], .utf16BigEndian))
        candidates.append(encoded([0xFF, 0xFE, 0x00, 0x00], .utf32LittleEndian))
        candidates.append(encoded([0x00, 0x00, 0xFE, 0xFF], .utf32BigEndian))
        candidates.append(declared("<?xml version=\"1.0\" encoding=\"UTF-16\"?>"))
        candidates.append(declared("<?xml version='1.0' encoding='ISO-8859-1'?>"))
        for candidate in candidates {
            let failure = XMPBuilder.failure(candidate)
            #expect(failure?.kind == .unsupported, "\(String(describing: failure))")
            #expect(failure?.reason.hasPrefix("encoding") == true)
        }
        #expect(XMPBuilder.failure(declared("<?xml version=\"1.0\" encoding=\"utf-8\"?>")) == nil, "utf-8 in any letter case")
        var withNUL = plain
        withNUL.append(0x00)
        #expect(XMPBuilder.failure(withNUL)?.kind == .malformed, "a NUL byte")
        var overlong = Array("<a>".utf8)
        overlong.append(contentsOf: [0xC0, 0xAF])
        overlong.append(contentsOf: Array("</a>".utf8))
        #expect(XMPBuilder.failure(overlong)?.kind == .malformed, "overlong UTF-8")
    }

    // MARK: Declarations

    @Test("DOCTYPE, ENTITY and every other <! declaration are refused before parsing; the same text in a comment, CDATA or instruction is not")
    func declarations() throws {
        let body = String(decoding: XMPBuilder.packet([("Exposure2012", "+0.50")]), as: UTF8.self)
        for hostile in [
            "<!DOCTYPE x [<!ENTITY a \"b\">]>" + body,
            "<!DOCTYPE x SYSTEM \"http://example.invalid/x.dtd\">" + body,
            "<!doctype x>" + body,
            body.replacingOccurrences(of: "<rdf:RDF", with: "<!ENTITY a \"b\"><rdf:RDF"),
            body.replacingOccurrences(of: "<rdf:RDF", with: "<!ELEMENT a ANY><rdf:RDF"),
            "<!-- unterminated comment hides nothing --><!DOCTYPE x>" + body,
        ] {
            let failure = XMPBuilder.failure(Array(hostile.utf8))
            #expect(failure?.kind == .unsupported, "\(String(describing: failure))")
        }
        let harmless = body
            .replacingOccurrences(of: "<rdf:RDF", with: "<!-- <!DOCTYPE in a comment --><?pi <!ENTITY in an instruction ?><rdf:RDF")
            .replacingOccurrences(of: "</rdf:Description>", with: "<crs:Copyright><![CDATA[<!DOCTYPE in CDATA]]></crs:Copyright></rdf:Description>")
        let set = try Self.properties(Array(harmless.utf8))
        #expect(Self.scalar(set, "Copyright") == ["<!DOCTYPE in CDATA"])
        #expect(Self.scalar(set, "Exposure2012") == ["+0.50"])
    }

    @Test("<?name?> without data is refused on bytes alone, wherever it appears; an instruction with data is not")
    func instructionsWithoutData() throws {
        let body = String(decoding: XMPBuilder.packet([("Exposure2012", "+0.50")]), as: UTF8.self)
        // Found by FuzzXMPReader on Linux: swift-corelibs-foundation's XMLParser reads the missing
        // data pointer of `<?name?>`. The preflight refuses it on every platform, with one verdict.
        for instruction in ["<?tr?>", "<?xpacket?>", "<??>", "<?a-b.c?>", "<?xpacketCopyright-?>"] {
            for hostile in [instruction + body, body.replacingOccurrences(of: "<rdf:RDF", with: instruction + "<rdf:RDF"), body + instruction] {
                let failure = XMPBuilder.failure(Array(hostile.utf8))
                #expect(failure?.kind == .unsupported, "\(instruction): \(String(describing: failure))")
                #expect(failure?.reason == "a processing instruction without data is not allowed", "a fixed phrase without input text")
            }
        }
        #expect(XMPBuilder.failure(Array("<?xpacketCopyright-?>\n<r:xm xmlns:8x=\"adobe:ns\"".utf8))?.kind == .unsupported, "the fuzzer's input")
        // A damaged XML declaration followed by one (the fuzzer's second input): refused on bytes, before any parser.
        #expect(XMPBuilder.failure(Array("<?xml veRequiresRG\" n>\n<?tr-vector?>\n<x:xmml><".utf8))?.kind == .unsupported)
        for instruction in ["<?tr data?>", "<?tr ?>", "<?tr\n?>", "<?tr\t?>", "<?xpacket begin=\"\" id=\"W5M0MpCehiHzreSzNTczkc9d\"?>", "<!-- <?tr ?> -->"] {
            let harmless = body.replacingOccurrences(of: "<rdf:RDF", with: instruction + "<rdf:RDF")
            #expect(XMPBuilder.failure(Array(harmless.utf8)) == nil, "\(instruction)")
        }
        // The rule is on bytes alone: the same sequence inside a comment or a CDATA section is refused too.
        #expect(XMPBuilder.failure(Array(body.replacingOccurrences(of: "<rdf:RDF", with: "<!-- <?tr?> --><rdf:RDF").utf8))?.kind == .unsupported)
        let text = body.replacingOccurrences(of: "</rdf:Description>", with: "<crs:Copyright><![CDATA[<?tr?>]]></crs:Copyright></rdf:Description>")
        #expect(XMPBuilder.failure(Array(text.utf8))?.kind == .unsupported)
        let escaped = body.replacingOccurrences(of: "</rdf:Description>", with: "<crs:Copyright>&lt;?tr?&gt;</crs:Copyright></rdf:Description>")
        #expect(Self.scalar(try Self.properties(Array(escaped.utf8)), "Copyright") == ["<?tr?>"], "escaped text is only text")
        // An unterminated instruction is not well formed (reported by the parser, not here).
        #expect(XMPBuilder.failure(Array((body + "<?tr").utf8))?.kind == .malformed)
        #expect(XMPBuilder.failure(Array((body + "<?tr data").utf8))?.kind == .malformed)

        // The scan is one pass: a megabyte of `<?` without an end is refused as XML, quickly.
        let many = [UInt8](repeating: UInt8(ascii: "<"), count: 1) + Array(String(repeating: "<?", count: 500_000).utf8)
        let clock = ContinuousClock()
        let started = clock.now
        #expect(XMPBuilder.failure(many) != nil)
        #expect(clock.now - started < .seconds(5), "the preflight is linear in the input")
    }

    // MARK: Tree

    @Test("Character data and CDATA are concatenated in order; predefined entities are resolved; comments are dropped")
    func textAndCDATA() throws {
        let document = try XMPReader.parse(Array("<a>one<![CDATA[<two>&]]>&amp;thr<!-- gone -->ee</a>".utf8))
        #expect(document.root.text == "one<two>&&three")
        #expect(document.elementCount == 1 && document.attributeCount == 0)
    }

    @Test("The xpacket wrapper is recorded and the toolkit is read from x:xmpmeta")
    func packetWrapper() throws {
        let bytes = try XMPFixtures.bytes("presets/tv-01-exposure-only.xmp")
        let document = try XMPReader.parse(bytes)
        #expect(document.hasPacketHeader && document.hasPacketTrailer)
        #expect(try RDFPropertyReader.read(document).toolkit == "TruongRoom synthetic test vector")
        #expect(try XMPReader.parse(XMPBuilder.packet()).hasPacketHeader == false)
    }

    @Test("Prefix text is never used for matching: a renamed prefix reads identically, and a shadowed prefix resolves per scope")
    func prefixRenamingAndShadowing() throws {
        let standard = try Self.properties(XMPBuilder.packet([("Exposure2012", "+0.50")]))
        let renamed = try Self.properties(XMPBuilder.packet([("Exposure2012", "+0.50")], prefix: "zz"))
        #expect(standard.properties.map(\.name) == renamed.properties.map(\.name))
        #expect(renamed.properties.first?.prefix == "zz")

        // `p` is Camera Raw on the Description, another namespace inside <p:Inner>, Camera Raw again after it.
        let text = "<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"><r:RDF xmlns:r=\"\(XMPNamespace.rdf)\">"
            + "<r:Description xmlns:p=\"\(Self.crs)\" p:Exposure2012=\"+0.25\">"
            + "<p:Inner xmlns:p=\"http://example.invalid/other/\" p:flag=\"1\"/>"
            + "<p:Contrast2012>+10</p:Contrast2012>"
            + "</r:Description></r:RDF></x:xmpmeta>"
        let set = try Self.properties(Array(text.utf8))
        #expect(Self.scalar(set, "Exposure2012") == ["+0.25"])
        #expect(Self.scalar(set, "Contrast2012") == ["+10"])
        let inner = try #require(set.properties.first { $0.name.local == "Inner" })
        #expect(inner.name.namespace == "http://example.invalid/other/")
        guard case .structure(let fields) = inner.value else {
            Issue.record("the shadowed element's attribute is a structure field")
            return
        }
        #expect(fields.map(\.name) == [XMPName("http://example.invalid/other/", "flag")])
    }

    @Test("Two prefixes bound to one namespace that repeat an attribute, and an unbound prefix, are malformed")
    func attributeNamespaceErrors() {
        let duplicate = "<a xmlns:p=\"urn:one\" xmlns:q=\"urn:one\" p:k=\"1\" q:k=\"2\"/>"
        #expect(XMPBuilder.failure(Array(duplicate.utf8))?.kind == .malformed)
        #expect(XMPBuilder.failure(Array("<a p:k=\"1\"/>".utf8))?.kind == .malformed)
    }

    // MARK: RDF forms

    @Test("Attribute form and element form of a scalar are the same property; Descriptions are merged")
    func scalarForms() throws {
        let attribute = try Self.properties(XMPBuilder.packet([("Exposure2012", "+0.50")]))
        let element = try Self.properties(XMPBuilder.packet(elements: "<crs:Exposure2012>+0.50</crs:Exposure2012>"))
        #expect(Self.scalar(attribute, "Exposure2012") == Self.scalar(element, "Exposure2012"))
        #expect(attribute.properties.first?.form == .attribute && element.properties.first?.form == .element)
        let two = "<rdf:RDF xmlns:rdf=\"\(XMPNamespace.rdf)\" xmlns:crs=\"\(Self.crs)\">"
            + "<rdf:Description crs:Exposure2012=\"+0.50\"/><rdf:Description crs:Contrast2012=\"+10\"/></rdf:RDF>"
        let merged = try Self.properties(Array(two.utf8))
        #expect(merged.descriptionCount == 2 && merged.properties.count == 2, "a bare rdf:RDF root is accepted")
    }

    @Test("rdf:Seq keeps its order, rdf:Bag is marked unordered, rdf:Alt keeps every xml:lang")
    func containers() throws {
        let elements = "<crs:ToneCurvePV2012><rdf:Seq><rdf:li>0, 0</rdf:li><rdf:li>255, 255</rdf:li></rdf:Seq></crs:ToneCurvePV2012>"
            + "<crs:FilterList><rdf:Bag><rdf:li>b</rdf:li><rdf:li>a</rdf:li></rdf:Bag></crs:FilterList>"
            + "<crs:Name><rdf:Alt><rdf:li xml:lang=\"x-default\">Test</rdf:li><rdf:li xml:lang=\"de-DE\">Probe</rdf:li></rdf:Alt></crs:Name>"
        let set = try Self.properties(XMPBuilder.packet(elements: elements))
        func value(_ local: String) -> XMPValue? { set.properties.first { $0.name.local == local }?.value }
        #expect(value("ToneCurvePV2012") == .array(.seq, [
            XMPArrayItem(value: .scalar("0, 0"), language: nil), XMPArrayItem(value: .scalar("255, 255"), language: nil),
        ]))
        #expect(value("FilterList") == .array(.bag, [
            XMPArrayItem(value: .scalar("b"), language: nil), XMPArrayItem(value: .scalar("a"), language: nil),
        ]))
        #expect(value("Name") == .array(.alt, [
            XMPArrayItem(value: .scalar("Test"), language: "x-default"), XMPArrayItem(value: .scalar("Probe"), language: "de-DE"),
        ]))
    }

    @Test("Placement rule: fields on an rdf:li, on its nested rdf:Description, with rdf:parseType=Resource, or on both, are one structure")
    func correctionPlacements() throws {
        func fields(_ li: String) throws -> [String: String] {
            let set = try Self.properties(XMPBuilder.packet(elements: "<crs:MaskGroupBasedCorrections><rdf:Seq>\(li)</rdf:Seq></crs:MaskGroupBasedCorrections>"))
            guard case .array(.seq, let items) = set.properties.first?.value, case .structure(let fields) = items.first?.value else {
                Issue.record("not a Seq of structures")
                return [:]
            }
            var result: [String: String] = [:]
            for field in fields {
                if case .scalar(let text) = field.value { result[field.name.local] = text }
            }
            return result
        }
        let expected = ["What": "Correction", "LocalExposure2012": "0.10"]
        #expect(try fields("<rdf:li crs:What=\"Correction\" crs:LocalExposure2012=\"0.10\"/>") == expected)
        #expect(try fields("<rdf:li><rdf:Description crs:What=\"Correction\" crs:LocalExposure2012=\"0.10\"/></rdf:li>") == expected)
        #expect(try fields("<rdf:li rdf:parseType=\"Resource\"><crs:What>Correction</crs:What><crs:LocalExposure2012>0.10</crs:LocalExposure2012></rdf:li>") == expected)
        #expect(try fields("<rdf:li crs:What=\"Correction\"><rdf:Description crs:LocalExposure2012=\"0.10\"/></rdf:li>") == expected)
    }

    @Test("RDF this reader does not implement is refused with a typed failure, never guessed")
    func unsupportedForms() {
        func kind(_ elements: String) -> ParseFailure.Kind? {
            do {
                _ = try Self.properties(XMPBuilder.packet(elements: elements))
                return nil
            } catch let failure as ParseFailure {
                return failure.kind
            } catch {
                return nil
            }
        }
        #expect(kind("<crs:Name rdf:parseType=\"Literal\"><b>x</b></crs:Name>") == .unsupported)
        #expect(kind("<crs:Name>text<crs:Inner>x</crs:Inner></crs:Name>") == .malformed, "mixed content")
        #expect(kind("<crs:Name><crs:Inner>x</crs:Inner></crs:Name>") == .malformed, "a nested property without parseType")
        #expect(kind("<crs:Name><rdf:Seq><crs:NotLi>x</crs:NotLi></rdf:Seq></crs:Name>") == .malformed)
        #expect(kind("<crs:Name crs:Qualifier=\"q\">text</crs:Name>") == .unsupported, "qualifiers")
        #expect(kind("<crs:Link rdf:resource=\"urn:x\"/>") == nil, "rdf:resource is a scalar")
        let typedNode = "<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"><rdf:RDF xmlns:rdf=\"\(XMPNamespace.rdf)\"><rdf:Bag/></rdf:RDF></x:xmpmeta>"
        #expect(XMPBuilder.classifyFailure(Array(typedNode.utf8))?.kind == .unsupported)
        #expect(XMPBuilder.classifyFailure(Array("<html/>".utf8))?.kind == .unsupported, "not an XMP packet")
    }

    // MARK: Committed hostile vectors

    @Test("Every committed hostile vector meets its stated verdict, and no failure text contains input text")
    func hostileVectors() throws {
        let vectors = try XMPFixtures.section("hostile")
        #expect(vectors.count >= 20)
        for (name, facts) in vectors.sorted(by: { $0.key < $1.key }) {
            let verdict = try #require(facts["verdict"] as? String)
            let bytes = try XMPFixtures.bytes("hostile/" + name)
            let failure = XMPBuilder.classifyFailure(bytes)
            if verdict.hasPrefix("reject:") {
                #expect(failure?.kind.rawValue == String(verdict.dropFirst(7)), "\(name): \(String(describing: failure))")
                #expect(failure?.reason.contains("TV ") != true && failure?.reason.contains("Hostile") != true, "\(name): reason quotes input")
            } else {
                #expect(failure == nil, "\(name): the reader accepts it (\(String(describing: failure)))")
                let document = try CRSClassifierCore.classify(bytes: bytes, context: .presetFile)
                #expect(document.isValid == (verdict == "ready"), "\(name): \(document.invalidFields.map(\.name))")
            }
        }
    }
}
