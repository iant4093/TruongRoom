import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// The strict, bounded XMP reader (S22 brief section 3; documents 22, 26, 32 and 36): bytes →
/// ``XMPPreflight`` → Foundation `XMLParser` → a namespace-expanded ``XMPDocument``.
///
/// - `XMLParser` runs with namespace processing and prefix reporting on and external entity
///   resolution off. Elements arrive namespace-resolved; attributes do not, so the builder keeps a
///   prefix-scope stack from the mapping callbacks and expands every attribute itself. Prefix
///   renaming and shadowing therefore change nothing (document 26).
/// - Depth, node count (elements plus attributes) and accumulated text are bounded while the tree
///   is built; exceeding a bound aborts the parse with `limitExceeded`.
/// - Character data and CDATA are concatenated per element in document order. `<?xpacket?>`
///   wrappers are recorded. Comments are dropped.
/// - The first parser error ends the parse: Foundation's parser runs libxml2 in its recovering
///   mode, and nothing after an error is read here.
/// - Every failure is a ``ParseFailure`` with a fixed phrase and numbers only, never input text.
/// - On macOS each parse runs inside an autorelease pool (the Q15 lab measured Foundation's XML
///   parser retaining memory across many documents without one).
///
/// The original bytes are never changed or re-serialized here; the caller keeps them.
public enum XMPReader {
    public static func parse(_ bytes: [UInt8], limits: XMPLimits = .standard) throws(ParseFailure) -> XMPDocument {
        let preflight = try XMPPreflight.check(bytes, limits: limits)
        let outcome: Result<XMPDocument, ParseFailure> = withParserPool {
            XMPTreeBuilder(limits: limits).build(bytes, preflight: preflight)
        }
        return try outcome.get()
    }
}

@inline(__always)
private func withParserPool<Value>(_ body: () -> Value) -> Value {
    #if canImport(ObjectiveC)
    return autoreleasepool(invoking: body)
    #else
    return body()
    #endif
}

/// The `XMLParser` delegate. One instance parses one document on one thread.
private final class XMPTreeBuilder: NSObject, XMLParserDelegate {
    private struct Pending {
        let name: XMPName
        let prefix: String
        let attributes: [XMPAttribute]
        var children: [XMPElement] = []
        var text = ""
    }

    private let limits: XMPLimits
    private var stack: [Pending] = []
    private var root: XMPElement?
    /// prefix → the URIs bound to it, innermost last.
    private var prefixes: [String: [String]] = [:]
    private var failure: ParseFailure?
    private var elementCount = 0
    private var attributeCount = 0
    private var textBytes = 0
    private var packetHeader = false
    private var packetTrailer = false

    init(limits: XMPLimits) {
        self.limits = limits
        super.init()
    }

    func build(_ bytes: [UInt8], preflight: XMPPreflight.Result) -> Result<XMPDocument, ParseFailure> {
        let parser = XMLParser(data: Data(bytes))
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = true
        parser.shouldResolveExternalEntities = false
        #if canImport(ObjectiveC)
        parser.externalEntityResolvingPolicy = .never
        #endif
        parser.delegate = self
        let finished = parser.parse()
        let line = parser.lineNumber
        parser.delegate = nil
        if let failure { return .failure(failure) }
        guard finished, stack.isEmpty, let root else {
            return .failure(ParseFailure(.malformed, "XML is not well formed (line \(max(line, 0)))"))
        }
        return .success(XMPDocument(
            root: root, hasByteOrderMark: preflight.hasByteOrderMark, hasPacketHeader: packetHeader, hasPacketTrailer: packetTrailer,
            elementCount: elementCount, attributeCount: attributeCount, textByteCount: textBytes, byteCount: bytes.count
        ))
    }

    private func fail(_ failure: ParseFailure, _ parser: XMLParser) {
        if self.failure == nil { self.failure = failure }
        parser.abortParsing()
    }

    private func addText(_ string: String, _ parser: XMLParser) {
        guard failure == nil, !stack.isEmpty else { return }
        textBytes += string.utf8.count
        guard textBytes <= limits.maximumTextBytes else {
            return fail(ParseFailure(.limitExceeded, "more than \(limits.maximumTextBytes) bytes of text"), parser)
        }
        stack[stack.count - 1].text += string
    }

    // MARK: Namespace scopes

    func parser(_ parser: XMLParser, didStartMappingPrefix prefix: String, toURI namespaceURI: String) {
        prefixes[prefix, default: []].append(namespaceURI)
    }

    func parser(_ parser: XMLParser, didEndMappingPrefix prefix: String) {
        guard var bound = prefixes[prefix], !bound.isEmpty else { return }
        bound.removeLast()
        prefixes[prefix] = bound.isEmpty ? nil : bound
    }

    // MARK: Elements and text

    func parser(
        _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        guard failure == nil else { return }
        guard stack.count < limits.maximumDepth else {
            return fail(ParseFailure(.limitExceeded, "nesting deeper than \(limits.maximumDepth)"), parser)
        }
        elementCount += 1
        attributeCount += attributeDict.count
        guard elementCount + attributeCount <= limits.maximumNodes else {
            return fail(ParseFailure(.limitExceeded, "more than \(limits.maximumNodes) nodes"), parser)
        }
        var attributes: [XMPAttribute] = []
        attributes.reserveCapacity(attributeDict.count)
        var seen = Set<XMPName>()
        for (key, value) in attributeDict {
            textBytes += value.utf8.count
            let parts = key.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            let prefix = parts.count == 2 ? String(parts[0]) : ""
            let local = parts.count == 2 ? String(parts[1]) : key
            // A namespace declaration reported as an attribute: the mapping callbacks own those.
            if key == "xmlns" || prefix == "xmlns" { continue }
            let namespace: String
            if prefix.isEmpty {
                namespace = ""
            } else if prefix == "xml" {
                namespace = XMPNamespace.xml
            } else if let bound = prefixes[prefix]?.last {
                namespace = bound
            } else {
                return fail(ParseFailure(.malformed, "attribute with an unbound namespace prefix"), parser)
            }
            let name = XMPName(namespace, local)
            guard seen.insert(name).inserted else {
                return fail(ParseFailure(.malformed, "duplicate attribute after namespace expansion"), parser)
            }
            attributes.append(XMPAttribute(name: name, prefix: prefix, value: value))
        }
        guard textBytes <= limits.maximumTextBytes else {
            return fail(ParseFailure(.limitExceeded, "more than \(limits.maximumTextBytes) bytes of text"), parser)
        }
        attributes.sort { ($0.name.namespace, $0.name.local) < ($1.name.namespace, $1.name.local) }
        let qualified = qName ?? elementName
        let qualifiedParts = qualified.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let prefix = qualifiedParts.count == 2 ? String(qualifiedParts[0]) : ""
        stack.append(Pending(name: XMPName(namespaceURI ?? "", elementName), prefix: prefix, attributes: attributes))
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        guard failure == nil, let done = stack.popLast() else { return }
        let element = XMPElement(name: done.name, prefix: done.prefix, attributes: done.attributes, children: done.children, text: done.text)
        if stack.isEmpty {
            root = element
        } else {
            stack[stack.count - 1].children.append(element)
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        addText(string, parser)
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        guard let string = String(data: CDATABlock, encoding: .utf8) else {
            return fail(ParseFailure(.malformed, "CDATA is not UTF-8"), parser)
        }
        addText(string, parser)
    }

    func parser(_ parser: XMLParser, foundProcessingInstructionWithTarget target: String, data: String?) {
        guard target == "xpacket", let data else { return }
        if data.contains("begin=") { packetHeader = true }
        if data.contains("end=") { packetTrailer = true }
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
        // The parser's own message can quote input, so only the line number is kept.
        // Foundation's parser recovers after an error and would keep reading (and calling back);
        // a strict reader stops at the first one. `abortParsing` reports itself here again, which
        // the guard ignores.
        guard failure == nil else { return }
        failure = ParseFailure(.malformed, "XML is not well formed (line \(max(parser.lineNumber, 0)))")
        parser.abortParsing()
    }

    // MARK: Declarations (already refused by the preflight; refused again here)

    private func refuseDeclaration(_ parser: XMLParser) {
        fail(ParseFailure(.unsupported, "document type and entity declarations are not allowed"), parser)
    }

    func parser(_ parser: XMLParser, foundNotationDeclarationWithName name: String, publicID: String?, systemID: String?) {
        refuseDeclaration(parser)
    }

    func parser(
        _ parser: XMLParser, foundUnparsedEntityDeclarationWithName name: String, publicID: String?, systemID: String?, notationName: String?
    ) {
        refuseDeclaration(parser)
    }

    func parser(
        _ parser: XMLParser, foundAttributeDeclarationWithName attributeName: String, forElement elementName: String, type: String?,
        defaultValue: String?
    ) {
        refuseDeclaration(parser)
    }

    func parser(_ parser: XMLParser, foundElementDeclarationWithName elementName: String, model: String) {
        refuseDeclaration(parser)
    }

    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
        refuseDeclaration(parser)
    }

    func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) {
        refuseDeclaration(parser)
    }

    func parser(_ parser: XMLParser, resolveExternalEntityName name: String, systemID: String?) -> Data? {
        refuseDeclaration(parser)
        return nil
    }
}
