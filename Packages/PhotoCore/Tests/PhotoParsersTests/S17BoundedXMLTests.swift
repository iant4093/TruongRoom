import Foundation
@testable import PhotoParsers
import Testing

/// Fixture folders and helpers shared by the S17a parser suites.
enum S17Fixtures {
    static let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    static func seed(_ folder: String, _ name: String) throws -> [UInt8] {
        let url = repositoryRoot.appending(path: "Tests/Fixtures/fuzz-seeds/\(folder)/\(name)", directoryHint: .notDirectory)
        return [UInt8](try Data(contentsOf: url))
    }

    static func seedText(_ folder: String, _ name: String) throws -> String {
        String(decoding: try seed(folder, name), as: UTF8.self)
    }

    /// The pinned Lensfun database: `TR_LENS_DATABASE` (set by Scripts/test-unit.sh and
    /// Scripts/test-fuzz.sh after Scripts/fetch-lens-database.sh verified it), else the
    /// repository's committed copy (`Resources/LensDatabase`).
    static let pinnedDatabase: URL? = {
        let named = ProcessInfo.processInfo.environment["TR_LENS_DATABASE"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
        let folder = named ?? repositoryRoot.appending(path: "Resources/LensDatabase/lensfun-bbd4332a", directoryHint: .isDirectory)
        return FileManager.default.fileExists(atPath: folder.appending(path: "mil-canon.xml").path(percentEncoded: false)) ? folder : nil
    }()

    static func failure(_ body: () throws(ParseFailure) -> Void) -> ParseFailure? {
        do throws(ParseFailure) {
            try body()
            return nil
        } catch {
            return error
        }
    }
}

/// L-4 (bounds) and the reader's namespace, CDATA and declaration rules (S17a brief section 1;
/// documents 22 and 26).
@Suite("S17a BoundedXMLReader")
struct S17BoundedXMLTests {
    func parse(_ text: String, limits: BoundedXMLLimits = .standard, doctype: BoundedXMLDoctypePolicy = .forbidden) throws(ParseFailure) -> BoundedXMLElement {
        try BoundedXMLReader.parse(Array(text.utf8), limits: limits, doctype: doctype)
    }

    func failure(_ text: String, limits: BoundedXMLLimits = .standard, doctype: BoundedXMLDoctypePolicy = .forbidden) -> ParseFailure? {
        S17Fixtures.failure { () throws(ParseFailure) in _ = try parse(text, limits: limits, doctype: doctype) }
    }

    func failure(bytes: [UInt8]) -> ParseFailure? {
        S17Fixtures.failure { () throws(ParseFailure) in _ = try BoundedXMLReader.parse(bytes) }
    }

    @Test("A well-formed document becomes a value tree with resolved namespaces, sorted attributes and its own text")
    func tree() throws {
        let root = try parse("""
            <?xml version="1.0" encoding="UTF-8"?>
            <!-- a comment with a bare & and <!DOCTYPE inside is only a comment -->
            <a:root xmlns:a="urn:a" xmlns="urn:default" a:z="1" b="2" a:y="3">
              <child>one<![CDATA[ <two> & ]]>three &amp; &#65;&#x42;</child>
              <a:child/>
              <?target data & more?>
            </a:root>
            """)
        #expect(root.namespace == "urn:a" && root.name == "root")
        #expect(root.attributes.map(\.name) == ["y", "z", "b"], "sorted by qualified name: a:y, a:z, b")
        #expect(root.attribute("b") == "2" && root.attribute("z", namespace: "urn:a") == "1" && root.attribute("z") == nil,
                "unprefixed attributes have no namespace; prefixed ones have theirs")
        #expect(root.children.count == 2)
        #expect(root.children[0].namespace == "urn:default" && root.children[0].name == "child", "the default namespace applies to elements")
        #expect(root.children[0].text == "one <two> & three & AB", "character data, CDATA and character references in order")
        #expect(root.children[1].namespace == "urn:a")
        #expect(root.hasOnlyWhitespaceText)
        #expect(root.children(named: "child", namespace: "urn:a").count == 1)
        #expect(root.line >= 1 && root.children[0].line >= root.line, "line numbers are diagnostics only")
    }

    @Test("Prefix shadowing: an inner binding applies inside its element only; the default namespace can be undeclared")
    func prefixShadowing() throws {
        let root = try parse("""
            <p:a xmlns:p="urn:outer" xmlns="urn:d"><p:b xmlns:p="urn:inner" p:k="v"><p:c/><plain xmlns=""/></p:b><p:d/><e/></p:a>
            """)
        let b = root.children[0]
        #expect(root.namespace == "urn:outer" && b.namespace == "urn:inner" && b.children[0].namespace == "urn:inner")
        #expect(b.attributes == [BoundedXMLAttribute(namespace: "urn:inner", name: "k", value: "v")])
        #expect(b.children[1].namespace.isEmpty && b.children[1].name == "plain", "xmlns=\"\" removes the default namespace")
        #expect(root.children[1].namespace == "urn:outer", "the outer binding is back after the inner element")
        #expect(root.children[2].namespace == "urn:d")
        #expect(failure("<a xmlns:p='urn:1' xmlns:q='urn:1' p:x='1' q:x='2'/>")?.kind == .malformed, "one attribute through two prefixes")
        #expect(failure("<p:a/>")?.kind == .malformed, "an unbound prefix")
        #expect(failure("<a p:b='1'/>")?.kind == .malformed)
        #expect(failure("<a xmlns:p=''><p:b/></a>")?.kind == .malformed, "a prefix cannot be undeclared")
        #expect(failure("<a xmlns:xml='urn:other'/>")?.kind == .malformed, "the xml prefix is reserved: \(String(describing: failure("<a xmlns:xml='urn:other'/>")))")
        #expect(failure("<a xmlns:xmlns='urn:other'/>")?.kind == .malformed, "\(String(describing: failure("<a xmlns:xmlns='urn:other'/>")))")
        let xml = try parse("<a xml:lang='en'/>")
        #expect(xml.attribute("lang", namespace: "http://www.w3.org/XML/1998/namespace") == "en")
        // The other reserved bindings (Namespaces in XML 1.0, section 3). Foundation's parser drops each of these
        // declarations without telling the delegate, so the byte-level prescan refuses them.
        let xmlName = "http://www.w3.org/XML/1998/namespace", xmlnsName = "http://www.w3.org/2000/xmlns/"
        for document in [
            "<a xmlns:p='\(xmlName)'/>", "<a xmlns='\(xmlName)'/>", "<a xmlns:p='\(xmlnsName)'/>", "<a xmlns='\(xmlnsName)'/>",
            "<a xmlns:xml='\(xmlnsName)'/>", "<a><b k=\"1\"\n\txmlns:xml = \"urn:other\"/></a>", "<a k='>' xmlns:xmlns='urn:other'/>",
            "<a xmlns:p='&#x68;ttp://www.w3.org/XML/1998/namespace'/>", "<a xmlns:p='http://www.w3.org/2000/xmlns&#47;'/>",
            "<a xmlns:xmlns='\(xmlnsName)'/>", "<a xmlns:xmlns='\(xmlName)'/>",
        ] {
            let refused = failure(document)
            #expect(refused?.kind == .malformed && refused?.reason == "invalid namespace declaration", "\(document): \(String(describing: refused))")
        }
        // Not declarations: the same text in a value, in character data, a comment, CDATA or a processing instruction;
        // and the one allowed declaration of the xml prefix.
        for document in [
            "<a k=\"xmlns:xml='urn:other'\"/>", "<a>xmlns:xml='urn:other'</a>", "<a><!-- <b xmlns:xml='urn:other'/> --></a>",
            "<a><![CDATA[<b xmlns:xmlns='urn:other'/>]]></a>", "<a><?pi <b xmlns:xml='urn:other'/> ?></a>",
            "<a xmlns:xml='\(xmlName)' xml:lang='en'/>", "<a xmlnsx='\(xmlName)' xmlns:xmlx='urn:other'/>",
        ] {
            #expect(failure(document) == nil, "\(document): \(String(describing: failure(document)))")
        }
    }

    @Test("Declarations: any DOCTYPE, entity declaration or non-predefined entity reference is rejected before parsing")
    func declarations() {
        #expect(failure("<!DOCTYPE a><a/>")?.reason == "document type declarations are not allowed")
        #expect(failure("<!DOCTYPE a [<!ENTITY x \"y\">]><a>&x;</a>")?.kind == .malformed)
        #expect(failure("<a><!ENTITY x 'y'></a>")?.reason == "entity declarations are not allowed")
        #expect(failure("<a><!ELEMENT b ANY></a>")?.reason == "markup declarations are not allowed")
        #expect(failure("<a><!ATTLIST b c CDATA 'd'></a>")?.reason == "markup declarations are not allowed")
        #expect(failure("<a>&xxe;</a>")?.reason == "entity references are not allowed")
        #expect(failure("<a b='&xxe;'/>")?.reason == "entity references are not allowed")
        #expect(failure("<a>& b</a>")?.reason == "entity references are not allowed")
        #expect(failure("<a>&#x;</a>")?.kind == .malformed && failure("<a>&#;</a>")?.kind == .malformed)
        // The billion-laughs shape never reaches a parser.
        let laughs = "<!DOCTYPE lolz [<!ENTITY lol \"lol\"><!ENTITY lol2 \"&lol;&lol;&lol;&lol;\">]><lolz>&lol2;</lolz>"
        #expect(failure(laughs)?.kind == .malformed)
        // An external DTD reference is accepted only as the one exact line the policy names, and never twice.
        let allowed = "<!DOCTYPE lensdatabase SYSTEM \"lensfun-database.dtd\">"
        #expect(failure(allowed + "<lensdatabase/>", doctype: .exactly(allowed)) == nil)
        #expect(failure("<!DOCTYPE   lensdatabase\n SYSTEM\t\"lensfun-database.dtd\">\n<lensdatabase/>", doctype: .exactly(allowed)) == nil, "whitespace is collapsed")
        #expect(failure("<!DOCTYPE lensdatabase SYSTEM \"http://example.invalid/x.dtd\"><lensdatabase/>", doctype: .exactly(allowed))?.kind == .malformed)
        #expect(failure(allowed + allowed + "<lensdatabase/>", doctype: .exactly(allowed))?.kind == .malformed)
        #expect(failure("<!DOCTYPE lensdatabase SYSTEM \"lensfun-database.dtd\" [<!ENTITY a 'b'>]><lensdatabase/>", doctype: .exactly(allowed))?.kind == .malformed)
        #expect(failure(allowed + "<lensdatabase/>")?.kind == .malformed, "forbidden by default")
    }

    @Test("Encoding: UTF-8 only; a UTF-8 byte order mark is accepted; UTF-16, NUL bytes, ill-formed UTF-8 and other declared encodings are typed rejections")
    func encoding() {
        #expect(failure(bytes: [0xEF, 0xBB, 0xBF] + Array("<a/>".utf8)) == nil)
        #expect(failure(bytes: [0xFF, 0xFE, 0x3C, 0x00, 0x61, 0x00])?.kind == .unsupported)
        #expect(failure(bytes: [0xFE, 0xFF, 0x00, 0x3C])?.kind == .unsupported)
        #expect(failure(bytes: Array("<a>".utf8) + [0x00] + Array("</a>".utf8))?.kind == .unsupported)
        #expect(failure(bytes: Array("<a>".utf8) + [0xC0, 0xAF] + Array("</a>".utf8))?.kind == .malformed)
        #expect(failure("<?xml version=\"1.0\" encoding=\"ISO-8859-1\"?><a/>")?.reason == "declared encoding is not UTF-8")
        #expect(failure("<?xml version='1.0' encoding='utf-8'?><a/>") == nil)
        #expect(failure("<?xml version=\"1.0\" encoding = \"UTF-8\" standalone=\"yes\"?><a/>") == nil)
        #expect(failure("<?xml version=\"1.0\"?><a/>") == nil)
        #expect(failure(bytes: [])?.reason == "empty input")
        // An XMP packet wrapper: the byte order mark inside the processing instruction is text.
        #expect(failure("<?xpacket begin=\"\u{FEFF}\" id=\"W5M0MpCehiHzreSzNTczkc9d\"?>\n<a/>\n<?xpacket end=\"w\"?>") == nil)
    }

    @Test("Malformed documents are typed rejections with no partial tree")
    func malformed() {
        for text in ["<a>", "<a></b>", "<a/><b/>", "text<a/>", "<a/>text", "<a b=1/>", "<a b='1' b='2'/>", "<a><!-- unterminated</a>",
                     "<a><![CDATA[unterminated</a>", "<?pi unterminated", "</a>", "<a", "<a>\u{01}</a>"] {
            let result = failure(text)
            #expect(result?.kind == .malformed, "\(text): \(String(describing: result))")
        }
    }

    @Test("Limits: 8 MiB, depth 96, 100,000 elements, 4 MiB of text, attribute count, attribute value and name lengths")
    func limits() {
        let standard = BoundedXMLLimits.standard
        #expect(standard.maximumBytes == 8 << 20 && standard.maximumDepth == 96 && standard.maximumElements == 100_000
            && standard.maximumTextBytes == 4 << 20)
        // Size: checked before anything else, for both entry points.
        let oversize = [UInt8](repeating: 0x20, count: (8 << 20) + 1)
        #expect(failure(bytes: oversize)?.kind == .limitExceeded)
        let oversizeData = S17Fixtures.failure { () throws(ParseFailure) in _ = try BoundedXMLReader.parse(Data(count: (8 << 20) + 1)) }
        #expect(oversizeData?.kind == .limitExceeded)
        // Depth 96 parses; 97 does not.
        func nested(_ depth: Int) -> String { String(repeating: "<a>", count: depth) + String(repeating: "</a>", count: depth) }
        #expect(failure(nested(96)) == nil)
        #expect(failure(nested(97))?.reason == "nesting deeper than 96")
        // Elements: 100,000 parse; one more does not.
        let many = "<r>" + String(repeating: "<a/>", count: 99_999) + "</r>"
        #expect(failure(many) == nil)
        #expect(failure("<r>" + String(repeating: "<a/>", count: 100_000) + "</r>")?.reason == "more than 100000 elements")
        // Text: character data, CDATA and attribute values count together.
        let megabyte = String(repeating: "y", count: 1 << 20)
        #expect(failure("<r>\(megabyte)<![CDATA[\(megabyte)]]>\(megabyte)\(megabyte)</r>") == nil, "exactly 4 MiB")
        #expect(failure("<r>\(megabyte)<![CDATA[\(megabyte)]]>\(megabyte)\(megabyte)z</r>")?.reason == "more than 4194304 bytes of text")
        let small = BoundedXMLLimits(maximumTextBytes: 64, maximumAttributesPerElement: 2, maximumAttributeValueBytes: 16, maximumNameBytes: 8)
        #expect(failure("<r a='1' b='2' c='3'/>", limits: small)?.reason == "more than 2 attributes on one element")
        #expect(failure("<r a='\(String(repeating: "v", count: 17))'/>", limits: small)?.reason == "an attribute value longer than 16 bytes")
        #expect(failure("<abcdefghi/>", limits: small)?.reason == "a name longer than 8 bytes")
        #expect(failure("<r abcdefghi='1'/>", limits: small)?.reason == "a name longer than 8 bytes")
        #expect(failure("<r a='\(String(repeating: "v", count: 16))' b='\(String(repeating: "v", count: 16))'><c d='\(String(repeating: "v", count: 16))'>\(String(repeating: "t", count: 17))</c></r>", limits: small)?.reason == "more than 64 bytes of text")
    }

    @Test("A failure never names input text; withParsePool returns the value or rethrows the typed failure")
    func failuresAndPool() throws {
        let secret = "SECRET-NAME-12345"
        for text in ["<\(secret)>", "<a \(secret)='1' \(secret)='2'/>", "<a>&\(secret.prefix(6));</a>", "<p:\(secret)/>"] {
            let result = try #require(failure(text))
            #expect(!result.reason.contains("SECRET") && !result.description.contains("SECRET"), "\(result)")
        }
        let pooled = try withParsePool { () throws(ParseFailure) -> Int in 42 }
        #expect(pooled == 42)
        let thrown = S17Fixtures.failure { () throws(ParseFailure) in
            try withParsePool { () throws(ParseFailure) -> Void in throw ParseFailure(.integrity, "from the body") }
        }
        #expect(thrown == ParseFailure(.integrity, "from the body"))
    }

    @Test("Strict decimals: finite ASCII decimals only")
    func numbers() {
        #expect(LensNumber.parse("1.613") == 1.613 && LensNumber.parse(" -0.5e-3\n") == -0.0005 && LensNumber.parse("+7") == 7 && LensNumber.parse(".5") == 0.5)
        for text in ["", " ", "nan", "NaN", "inf", "-infinity", "1e999", "0x1p3", "1,5", "1 2", "1.2.3", "--1", "e5", "١٢", String(repeating: "1", count: 65)] {
            #expect(LensNumber.parse(text) == nil, "\(text)")
        }
    }
}
