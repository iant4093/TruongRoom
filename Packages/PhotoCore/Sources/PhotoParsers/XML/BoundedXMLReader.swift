import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// The bounded XML front end for every XML format the app reads from outside (S17a: the Lensfun
/// database and Adobe LCP lens profiles; S22 extends it for XMP; brief C17-11: one reader).
///
/// Policy (documents 22 and 26): UTF-8 only; at most 8 MiB, depth 96, 100,000 elements and
/// 4 MiB of text (character data, CDATA and attribute values together). Document type
/// declarations, entity declarations and every entity reference other than the five predefined
/// ones and numeric character references are rejected **before** an XML parser sees the bytes,
/// so entity expansion and external entities cannot happen. A format may allow one exact
/// external DOCTYPE line (the Lensfun files carry one); it is never loaded.
///
/// Namespaces are resolved here, not by `XMLParser`, so macOS (Foundation) and Linux
/// (FoundationXML, the libFuzzer build) behave identically. A prefix that shadows an outer
/// binding takes the inner binding inside that element only.
///
/// The result is a value tree. A failure is always a typed ``ParseFailure`` whose reason is a
/// fixed phrase plus numbers (never input text); there is no partial result.
public struct BoundedXMLLimits: Sendable, Hashable {
    public var maximumBytes: Int
    public var maximumDepth: Int
    public var maximumElements: Int
    public var maximumTextBytes: Int
    public var maximumAttributesPerElement: Int
    public var maximumAttributeValueBytes: Int
    public var maximumNameBytes: Int

    public init(
        maximumBytes: Int = 8 << 20, maximumDepth: Int = 96, maximumElements: Int = 100_000, maximumTextBytes: Int = 4 << 20,
        maximumAttributesPerElement: Int = 64, maximumAttributeValueBytes: Int = 64 << 10, maximumNameBytes: Int = 256
    ) {
        self.maximumBytes = maximumBytes
        self.maximumDepth = maximumDepth
        self.maximumElements = maximumElements
        self.maximumTextBytes = maximumTextBytes
        self.maximumAttributesPerElement = maximumAttributesPerElement
        self.maximumAttributeValueBytes = maximumAttributeValueBytes
        self.maximumNameBytes = maximumNameBytes
    }

    /// The document 26 limits.
    public static let standard = BoundedXMLLimits()
}

/// Whether a document type declaration is accepted.
public enum BoundedXMLDoctypePolicy: Sendable, Hashable {
    /// Any `<!DOCTYPE` is rejected.
    case forbidden
    /// Exactly one declaration whose whitespace-collapsed text equals this string is accepted
    /// (no internal subset). It is never loaded: external entities stay off.
    case exactly(String)
}

public struct BoundedXMLAttribute: Sendable, Hashable {
    /// Namespace URI; empty for an unprefixed attribute.
    public let namespace: String
    /// Local name.
    public let name: String
    public let value: String
}

public struct BoundedXMLElement: Sendable, Hashable {
    /// Namespace URI; empty when the element has no namespace.
    public let namespace: String
    /// Local name.
    public let name: String
    /// Attributes without the `xmlns` declarations, sorted by qualified name.
    public internal(set) var attributes: [BoundedXMLAttribute]
    public internal(set) var children: [BoundedXMLElement]
    /// The element's own character data and CDATA, concatenated in document order (text of
    /// child elements is not included).
    public internal(set) var text: String
    /// 1-based line of the start tag (diagnostics only).
    public let line: Int

    public func attribute(_ name: String, namespace: String = "") -> String? {
        attributes.first { $0.name == name && $0.namespace == namespace }?.value
    }

    public func children(named name: String, namespace: String = "") -> [BoundedXMLElement] {
        children.filter { $0.name == name && $0.namespace == namespace }
    }

    /// True when the element's own text is empty or only XML whitespace.
    public var hasOnlyWhitespaceText: Bool {
        text.utf8.allSatisfy { $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D }
    }
}

/// Runs one parse inside an autorelease pool on Apple platforms (a plain call elsewhere).
/// `XMLParser` autoreleases per document; without a pool a loop of parses peaked at 456 MB in
/// the Q15 lab. Every top-level lens parser calls this itself, so a caller cannot forget it.
public func withParsePool<T>(_ body: () throws(ParseFailure) -> T) throws(ParseFailure) -> T {
    #if canImport(ObjectiveC)
    var outcome: Result<T, ParseFailure>?
    autoreleasepool {
        do throws(ParseFailure) {
            outcome = .success(try body())
        } catch {
            outcome = .failure(error)
        }
    }
    guard let outcome else { throw ParseFailure(.malformed, "the parse did not run") }
    return try outcome.get()
    #else
    return try body()
    #endif
}

public enum BoundedXMLReader {
    static let xmlNamespace = "http://www.w3.org/XML/1998/namespace"
    static let xmlnsNamespace = "http://www.w3.org/2000/xmlns/"

    /// Parses one complete document into a bounded tree.
    public static func parse(
        _ bytes: [UInt8], limits: BoundedXMLLimits = .standard, doctype: BoundedXMLDoctypePolicy = .forbidden
    ) throws(ParseFailure) -> BoundedXMLElement {
        try withParsePool { () throws(ParseFailure) -> BoundedXMLElement in
            let clean = try prescan(bytes, limits: limits, doctype: doctype)
            let builder = BoundedXMLTreeBuilder(limits: limits)
            let parser = XMLParser(data: Data(clean))
            parser.shouldProcessNamespaces = false
            parser.shouldReportNamespacePrefixes = false
            parser.shouldResolveExternalEntities = false
            parser.delegate = builder
            let finished = parser.parse()
            if let failure = builder.failure { throw failure }
            guard finished, builder.openElements.isEmpty, let root = builder.root else {
                throw ParseFailure(.malformed, "not well-formed XML near line \(parser.lineNumber)")
            }
            return root
        }
    }

    public static func parse(
        _ data: Data, limits: BoundedXMLLimits = .standard, doctype: BoundedXMLDoctypePolicy = .forbidden
    ) throws(ParseFailure) -> BoundedXMLElement {
        // The size check comes first, so an oversized file is never copied.
        guard data.count <= limits.maximumBytes else {
            throw ParseFailure(.limitExceeded, "input is \(data.count) bytes; at most \(limits.maximumBytes) allowed")
        }
        return try parse([UInt8](data), limits: limits, doctype: doctype)
    }

    // MARK: Byte-level checks before any XML parser runs

    /// Size, encoding and markup-declaration checks. Returns the bytes without a UTF-8 byte
    /// order mark.
    static func prescan(_ input: [UInt8], limits: BoundedXMLLimits, doctype: BoundedXMLDoctypePolicy) throws(ParseFailure) -> [UInt8] {
        guard input.count <= limits.maximumBytes else {
            throw ParseFailure(.limitExceeded, "input is \(input.count) bytes; at most \(limits.maximumBytes) allowed")
        }
        guard !input.isEmpty else { throw ParseFailure(.malformed, "empty input") }
        if input.count >= 2, (input[0] == 0xFE && input[1] == 0xFF) || (input[0] == 0xFF && input[1] == 0xFE) {
            throw ParseFailure(.unsupported, "UTF-16 or UTF-32 text; only UTF-8 is read", offset: 0)
        }
        var bytes = input
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF { bytes.removeFirst(3) }
        if let zero = bytes.firstIndex(of: 0) {
            throw ParseFailure(.unsupported, "NUL byte; only UTF-8 text is read", offset: zero)
        }
        try UTF8Validation.validate(bytes)
        try checkDeclaredEncoding(bytes)

        var doctypes = 0
        var index = 0
        let count = bytes.count
        while index < count {
            let byte = bytes[index]
            if byte == 0x3C { // <
                if starts(bytes, at: index, with: "<!--") {
                    guard let end = find(bytes, "-->", from: index + 4) else {
                        throw ParseFailure(.malformed, "unterminated comment", offset: index)
                    }
                    index = end + 3
                    continue
                }
                if starts(bytes, at: index, with: "<![CDATA[") {
                    guard let end = find(bytes, "]]>", from: index + 9) else {
                        throw ParseFailure(.malformed, "unterminated CDATA section", offset: index)
                    }
                    index = end + 3
                    continue
                }
                if starts(bytes, at: index, with: "<?") {
                    guard let end = find(bytes, "?>", from: index + 2) else {
                        throw ParseFailure(.malformed, "unterminated processing instruction", offset: index)
                    }
                    index = end + 2
                    continue
                }
                if starts(bytes, at: index, with: "<!ENTITY") {
                    throw ParseFailure(.malformed, "entity declarations are not allowed", offset: index)
                }
                if starts(bytes, at: index, with: "<!ATTLIST") || starts(bytes, at: index, with: "<!ELEMENT")
                    || starts(bytes, at: index, with: "<!NOTATION") {
                    throw ParseFailure(.malformed, "markup declarations are not allowed", offset: index)
                }
                if starts(bytes, at: index, with: "<!DOCTYPE") {
                    doctypes += 1
                    guard doctypes == 1, case .exactly(let allowed) = doctype, let end = bytes[index...].firstIndex(of: 0x3E) else {
                        throw ParseFailure(.malformed, "document type declarations are not allowed", offset: index)
                    }
                    let words = bytes[index...end].split(whereSeparator: { $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D })
                    let collapsed = words.map { String(decoding: $0, as: UTF8.self) }.joined(separator: " ")
                    guard collapsed == allowed else {
                        throw ParseFailure(.malformed, "document type declarations are not allowed", offset: index)
                    }
                    index = end + 1
                    continue
                }
                if index + 1 < count, bytes[index + 1] != 0x2F, bytes[index + 1] != 0x21 { // a start tag
                    try checkReservedNamespaceDeclarations(bytes, startTagAt: index)
                }
            } else if byte == 0x26 { // &
                index = try endOfAllowedReference(bytes, at: index)
                continue
            }
            index += 1
        }
        return bytes
    }

    /// Namespaces in XML 1.0, section 3 (reserved prefixes and namespace names), checked on the
    /// raw bytes of one start tag: `xmlns:xmlns` is never declared; `xml` is bound only to the
    /// XML namespace and no other prefix (nor the default namespace) to it; nothing is bound to
    /// the `xmlns` namespace name. The byte-level check is needed because Foundation's
    /// `XMLParser` (libxml2) reports these declarations as namespace errors of its own, drops
    /// them and goes on: the delegate never sees the attribute, so the tree builder's guard
    /// alone would accept the document. One pass over the tag, no allocation beyond the
    /// decoded value of an `xmlns` attribute. A tag this scan cannot tokenize is left to the
    /// parser, which refuses it as not well-formed.
    private static func checkReservedNamespaceDeclarations(_ bytes: [UInt8], startTagAt start: Int) throws(ParseFailure) {
        let count = bytes.count
        func isNameEnd(_ byte: UInt8) -> Bool { isSpace(byte) || byte == 0x3D || byte == 0x3E || byte == 0x2F }
        var index = start + 1
        while index < count, !isNameEnd(bytes[index]) { index += 1 } // the element name
        while index < count {
            while index < count, isSpace(bytes[index]) { index += 1 }
            guard index < count, bytes[index] != 0x3E, bytes[index] != 0x2F else { return }
            let nameStart = index
            while index < count, !isNameEnd(bytes[index]) { index += 1 }
            let name = bytes[nameStart..<index]
            while index < count, isSpace(bytes[index]) { index += 1 }
            guard index < count, bytes[index] == 0x3D, !name.isEmpty else { return }
            index += 1
            while index < count, isSpace(bytes[index]) { index += 1 }
            guard index < count, bytes[index] == 0x22 || bytes[index] == 0x27 else { return }
            let quote = bytes[index]
            let valueStart = index + 1
            guard let valueEnd = bytes[valueStart...].firstIndex(of: quote) else { return }
            index = valueEnd + 1
            let isDefault = name.elementsEqual("xmlns".utf8)
            guard isDefault || name.starts(with: "xmlns:".utf8) else { continue }
            let prefix = isDefault ? bytes[nameStart..<nameStart] : name.dropFirst(6)
            let value = decodedAttributeValue(bytes[valueStart..<valueEnd])
            let bindsXML = value.elementsEqual(xmlNamespace.utf8)
            guard !prefix.elementsEqual("xmlns".utf8), !value.elementsEqual(xmlnsNamespace.utf8),
                  prefix.elementsEqual("xml".utf8) == bindsXML
            else { throw ParseFailure(.malformed, "invalid namespace declaration", offset: nameStart) }
        }
    }

    /// An attribute value as the parser will see it: the predefined and numeric character
    /// references replaced (the prescan allows no others) and literal white space as spaces.
    /// A reference this cannot decode stays as written; the caller only compares the result
    /// with two fixed namespace names.
    private static func decodedAttributeValue(_ raw: ArraySlice<UInt8>) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(raw.count)
        var index = raw.startIndex
        while index < raw.endIndex {
            let byte = raw[index]
            if byte == 0x26, let semicolon = raw[index...].prefix(12).firstIndex(of: 0x3B) {
                let name = raw[(index + 1)..<semicolon]
                var scalar: UInt32?
                if name.first == 0x23 {
                    let hex = name.dropFirst().first == 0x78
                    let digits = String(decoding: name.dropFirst(hex ? 2 : 1), as: UTF8.self)
                    scalar = UInt32(digits, radix: hex ? 16 : 10)
                } else if name.elementsEqual("amp".utf8) { scalar = 0x26
                } else if name.elementsEqual("lt".utf8) { scalar = 0x3C
                } else if name.elementsEqual("gt".utf8) { scalar = 0x3E
                } else if name.elementsEqual("quot".utf8) { scalar = 0x22
                } else if name.elementsEqual("apos".utf8) { scalar = 0x27 }
                if let scalar, let unicode = Unicode.Scalar(scalar) {
                    out.append(contentsOf: Array(String(Character(unicode)).utf8))
                    index = semicolon + 1
                    continue
                }
            }
            out.append(isSpace(byte) ? 0x20 : byte)
            index += 1
        }
        return out
    }

    /// An XML declaration may name only UTF-8.
    private static func checkDeclaredEncoding(_ bytes: [UInt8]) throws(ParseFailure) {
        guard starts(bytes, at: 0, with: "<?xml"), bytes.count > 5, isSpace(bytes[5]) || bytes[5] == 0x3F else { return }
        guard let end = find(bytes, "?>", from: 5) else { throw ParseFailure(.malformed, "unterminated XML declaration", offset: 0) }
        guard end <= 512 else { throw ParseFailure(.malformed, "XML declaration is too long", offset: 0) }
        let declaration = bytes[5..<end].map { $0 >= 0x41 && $0 <= 0x5A ? $0 + 32 : $0 }
        guard let key = find(Array(declaration), "encoding", from: 0) else { return }
        var cursor = key + 8
        while cursor < declaration.count, isSpace(declaration[cursor]) { cursor += 1 }
        guard cursor < declaration.count, declaration[cursor] == 0x3D else {
            throw ParseFailure(.malformed, "XML declaration encoding has no value", offset: 0)
        }
        cursor += 1
        while cursor < declaration.count, isSpace(declaration[cursor]) { cursor += 1 }
        guard cursor < declaration.count, declaration[cursor] == 0x22 || declaration[cursor] == 0x27 else {
            throw ParseFailure(.malformed, "XML declaration encoding has no value", offset: 0)
        }
        let quote = declaration[cursor]
        let value = declaration[(cursor + 1)...].prefix { $0 != quote }
        guard value.elementsEqual("utf-8".utf8) || value.elementsEqual("utf8".utf8) else {
            throw ParseFailure(.unsupported, "declared encoding is not UTF-8", offset: 0)
        }
    }

    /// `&amp;`, `&lt;`, `&gt;`, `&quot;`, `&apos;`, `&#123;` or `&#x1F;`; returns the index after `;`.
    private static func endOfAllowedReference(_ bytes: [UInt8], at index: Int) throws(ParseFailure) -> Int {
        let limit = min(bytes.count, index + 12)
        guard let semicolon = bytes[(index + 1)..<limit].firstIndex(of: 0x3B), semicolon > index + 1 else {
            throw ParseFailure(.malformed, "entity references are not allowed", offset: index)
        }
        let name = bytes[(index + 1)..<semicolon]
        let allowed: Bool
        if name.first == 0x23 { // #
            let digits = name.dropFirst()
            if digits.first == 0x78 { // x
                let hex = digits.dropFirst()
                allowed = !hex.isEmpty && hex.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x46) || ($0 >= 0x61 && $0 <= 0x66) }
            } else {
                allowed = !digits.isEmpty && digits.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
            }
        } else {
            allowed = ["amp", "lt", "gt", "quot", "apos"].contains { name.elementsEqual($0.utf8) }
        }
        guard allowed else { throw ParseFailure(.malformed, "entity references are not allowed", offset: index) }
        return semicolon + 1
    }

    private static func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    private static func starts(_ bytes: [UInt8], at index: Int, with literal: StaticString) -> Bool {
        let length = literal.utf8CodeUnitCount
        guard index + length <= bytes.count else { return false }
        return literal.withUTF8Buffer { pattern in
            for offset in 0..<length where bytes[index + offset] != pattern[offset] { return false }
            return true
        }
    }

    private static func find(_ bytes: [UInt8], _ literal: StaticString, from start: Int) -> Int? {
        let length = literal.utf8CodeUnitCount
        guard start >= 0, bytes.count >= length else { return nil }
        var index = start
        let last = bytes.count - length
        while index <= last {
            if starts(bytes, at: index, with: literal) { return index }
            index += 1
        }
        return nil
    }
}

/// Builds the bounded tree from `XMLParser` callbacks. Used synchronously by one parse.
final class BoundedXMLTreeBuilder: NSObject, XMLParserDelegate {
    let limits: BoundedXMLLimits
    private(set) var root: BoundedXMLElement?
    private(set) var openElements: [BoundedXMLElement] = []
    private(set) var failure: ParseFailure?
    /// Prefix → namespace URI in scope, one entry per open element ("" is the default namespace).
    private var scopes: [[String: String]] = [["xml": BoundedXMLReader.xmlNamespace]]
    private var elementCount = 0
    private var textBytes = 0

    init(limits: BoundedXMLLimits) {
        self.limits = limits
    }

    private func fail(_ parser: XMLParser, _ kind: ParseFailure.Kind, _ reason: String) {
        if failure == nil { failure = ParseFailure(kind, reason) }
        parser.abortParsing()
    }

    /// (namespace, local name) of a qualified name, or nil for an unbound prefix or empty part.
    private func resolve(_ qualified: String, in scope: [String: String], isAttribute: Bool) -> (String, String)? {
        guard let colon = qualified.firstIndex(of: ":") else {
            // Unprefixed attributes have no namespace; unprefixed elements take the default one.
            return (isAttribute ? "" : (scope[""] ?? ""), qualified)
        }
        let prefix = String(qualified[..<colon])
        let local = String(qualified[qualified.index(after: colon)...])
        guard !prefix.isEmpty, !local.isEmpty, !local.contains(":"), let namespace = scope[prefix] else { return nil }
        return (namespace, local)
    }

    func parser(
        _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        guard failure == nil else { return }
        elementCount += 1
        guard elementCount <= limits.maximumElements else {
            return fail(parser, .limitExceeded, "more than \(limits.maximumElements) elements")
        }
        guard openElements.count < limits.maximumDepth else {
            return fail(parser, .limitExceeded, "nesting deeper than \(limits.maximumDepth)")
        }
        guard elementName.utf8.count <= limits.maximumNameBytes else {
            return fail(parser, .limitExceeded, "a name longer than \(limits.maximumNameBytes) bytes")
        }
        guard attributeDict.count <= limits.maximumAttributesPerElement else {
            return fail(parser, .limitExceeded, "more than \(limits.maximumAttributesPerElement) attributes on one element")
        }
        var scope = scopes[scopes.count - 1]
        // Dictionary order is unspecified: sort for a deterministic result.
        let names = attributeDict.keys.sorted()
        for name in names {
            let value = attributeDict[name] ?? ""
            guard name.utf8.count <= limits.maximumNameBytes else {
                return fail(parser, .limitExceeded, "a name longer than \(limits.maximumNameBytes) bytes")
            }
            guard value.utf8.count <= limits.maximumAttributeValueBytes else {
                return fail(parser, .limitExceeded, "an attribute value longer than \(limits.maximumAttributeValueBytes) bytes")
            }
            textBytes += value.utf8.count
            if name == "xmlns" {
                scope[""] = value
            } else if name.hasPrefix("xmlns:") {
                let prefix = String(name.dropFirst(6))
                // Namespaces in XML 1.0: a prefix cannot be undeclared, and xml/xmlns are reserved.
                guard !prefix.isEmpty, !value.isEmpty, prefix != "xmlns", value != BoundedXMLReader.xmlnsNamespace,
                      (prefix == "xml") == (value == BoundedXMLReader.xmlNamespace)
                else { return fail(parser, .malformed, "invalid namespace declaration near line \(parser.lineNumber)") }
                scope[prefix] = value
            }
        }
        guard textBytes <= limits.maximumTextBytes else {
            return fail(parser, .limitExceeded, "more than \(limits.maximumTextBytes) bytes of text")
        }
        guard let (namespace, local) = resolve(elementName, in: scope, isAttribute: false) else {
            return fail(parser, .malformed, "unbound namespace prefix near line \(parser.lineNumber)")
        }
        var element = BoundedXMLElement(namespace: namespace, name: local, attributes: [], children: [], text: "", line: parser.lineNumber)
        for name in names where name != "xmlns" && !name.hasPrefix("xmlns:") {
            guard let (attributeNamespace, attributeLocal) = resolve(name, in: scope, isAttribute: true) else {
                return fail(parser, .malformed, "unbound namespace prefix near line \(parser.lineNumber)")
            }
            // Two prefixes bound to one namespace must not give the same attribute twice.
            guard !element.attributes.contains(where: { $0.namespace == attributeNamespace && $0.name == attributeLocal }) else {
                return fail(parser, .malformed, "duplicate attribute near line \(parser.lineNumber)")
            }
            element.attributes.append(BoundedXMLAttribute(namespace: attributeNamespace, name: attributeLocal, value: attributeDict[name] ?? ""))
        }
        guard root == nil || !openElements.isEmpty else {
            return fail(parser, .malformed, "more than one root element")
        }
        openElements.append(element)
        scopes.append(scope)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        guard failure == nil else { return }
        guard let finished = openElements.popLast() else {
            return fail(parser, .malformed, "unbalanced end tag near line \(parser.lineNumber)")
        }
        scopes.removeLast()
        if openElements.isEmpty {
            root = finished
        } else {
            openElements[openElements.count - 1].children.append(finished)
        }
    }

    private func append(_ parser: XMLParser, text: String) {
        guard failure == nil else { return }
        textBytes += text.utf8.count
        guard textBytes <= limits.maximumTextBytes else {
            return fail(parser, .limitExceeded, "more than \(limits.maximumTextBytes) bytes of text")
        }
        guard !openElements.isEmpty else {
            // Only whitespace may appear outside the root element.
            if !text.utf8.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D }) {
                fail(parser, .malformed, "text outside the root element")
            }
            return
        }
        openElements[openElements.count - 1].text += text
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        append(parser, text: string)
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        guard failure == nil else { return }
        guard let text = String(data: CDATABlock, encoding: .utf8) else {
            return fail(parser, .malformed, "CDATA is not UTF-8")
        }
        append(parser, text: text)
    }

    // The byte-level scan already rejected every declaration; these are a second barrier.
    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
        fail(parser, .malformed, "entity declarations are not allowed")
    }

    func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) {
        fail(parser, .malformed, "entity declarations are not allowed")
    }

    func parser(
        _ parser: XMLParser, foundUnparsedEntityDeclarationWithName name: String, publicID: String?, systemID: String?,
        notationName: String?
    ) {
        fail(parser, .malformed, "entity declarations are not allowed")
    }

    func parser(_ parser: XMLParser, foundNotationDeclarationWithName name: String, publicID: String?, systemID: String?) {
        fail(parser, .malformed, "markup declarations are not allowed")
    }

    func parser(_ parser: XMLParser, foundElementDeclarationWithName elementName: String, model: String) {
        fail(parser, .malformed, "markup declarations are not allowed")
    }

    func parser(
        _ parser: XMLParser, foundAttributeDeclarationWithName attributeName: String, forElement elementName: String, type: String?,
        defaultValue: String?
    ) {
        fail(parser, .malformed, "markup declarations are not allowed")
    }

    func parser(_ parser: XMLParser, resolveExternalEntityName name: String, systemID: String?) -> Data? {
        fail(parser, .malformed, "entity references are not allowed")
        return nil
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
        if failure == nil { failure = ParseFailure(.malformed, "not well-formed XML near line \(parser.lineNumber)") }
    }
}

/// Strict decimal numbers shared by the lens formats: ASCII digits, sign, point and exponent
/// only (no hexadecimal floats, `nan` or `inf` spellings), at most 64 bytes, finite.
enum LensNumber {
    static func parse(_ text: String) -> Double? {
        let trimmed = text.utf8.drop { $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D }
        var end = trimmed.endIndex
        while end > trimmed.startIndex {
            let previous = trimmed.index(before: end)
            let byte = trimmed[previous]
            guard byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D else { break }
            end = previous
        }
        let body = trimmed[trimmed.startIndex..<end]
        guard !body.isEmpty, body.count <= 64,
              body.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2E || $0 == 0x2D || $0 == 0x2B || $0 == 0x65 || $0 == 0x45 }),
              let value = Double(String(decoding: body, as: UTF8.self)), value.isFinite
        else { return nil }
        return value
    }
}
