/// The RDF container kind of an array value. A `seq` is ordered; a `bag` is not (it is never
/// treated as a sequence, document 32); an `alt` holds alternatives (language alternatives carry
/// `xml:lang`).
public enum XMPArrayKind: String, Sendable, Hashable {
    case seq
    case bag
    case alt
}

/// One RDF/XMP property value with its exact lexical text.
public indirect enum XMPValue: Sendable, Hashable {
    case scalar(String)
    case array(XMPArrayKind, [XMPArrayItem])
    /// Fields in document order. The same name can appear twice (attribute and element form, or
    /// both placements on an `rdf:li`); the classifier resolves duplicates, never the reader.
    case structure([XMPProperty])

    /// True for an empty string, an array without items and a structure without fields.
    public var isEmpty: Bool {
        switch self {
        case .scalar(let text): text.isEmpty
        case .array(_, let items): items.isEmpty
        case .structure(let fields): fields.isEmpty
        }
    }

    public var shapeName: String {
        switch self {
        case .scalar: "text"
        case .array(.seq, _): "rdf:Seq"
        case .array(.bag, _): "rdf:Bag"
        case .array(.alt, _): "rdf:Alt"
        case .structure: "structure"
        }
    }
}

public struct XMPArrayItem: Sendable, Hashable {
    public let value: XMPValue
    /// `xml:lang` of the item, when present.
    public let language: String?

    public init(value: XMPValue, language: String?) {
        self.value = value
        self.language = language
    }
}

public struct XMPProperty: Sendable, Hashable {
    public enum Form: String, Sendable, Hashable {
        case attribute
        case element
    }

    public let name: XMPName
    /// The prefix as written (diagnostics only).
    public let prefix: String
    public let value: XMPValue
    public let form: Form

    public init(name: XMPName, prefix: String, value: XMPValue, form: Form) {
        self.name = name
        self.prefix = prefix
        self.value = value
        self.form = form
    }
}

/// Every property of the packet's top-level `rdf:Description` elements, merged in document order
/// (duplicates across them are kept for the classifier).
public struct XMPPropertySet: Sendable, Hashable {
    public let properties: [XMPProperty]
    public let descriptionCount: Int
    /// `x:xmptk` of `x:xmpmeta`, when present (provenance only).
    public let toolkit: String?

    public init(properties: [XMPProperty], descriptionCount: Int, toolkit: String?) {
        self.properties = properties
        self.descriptionCount = descriptionCount
        self.toolkit = toolkit
    }

    public func properties(in namespace: String) -> [XMPProperty] {
        properties.filter { $0.name.namespace == namespace }
    }
}

/// Reads the RDF forms XMP uses (S22 brief section 3 items 3–4; documents 22, 32, 36) from an
/// ``XMPDocument``:
///
/// - the root is `x:xmpmeta` holding one `rdf:RDF`, or a bare `rdf:RDF`; its children are
///   `rdf:Description` elements, merged;
/// - a property is an attribute of a Description (scalar) or a child element: text (scalar),
///   `rdf:resource` (scalar URI), `rdf:parseType="Resource"` (structure), a nested
///   `rdf:Description` (structure), property attributes on an empty element (structure), or one
///   `rdf:Seq` / `rdf:Bag` / `rdf:Alt` of `rdf:li` items (array). Attribute and element forms of a
///   scalar are equivalent;
/// - **placement rule**: an `rdf:li` (or property element) may carry fields both as its own
///   attributes and on its nested `rdf:Description`; both are read into one structure, because the
///   placement of correction and mask properties is observed, not specified (document 36);
/// - `rdf:Seq` order is kept, `rdf:Bag` is marked unordered, `rdf:Alt` items keep every `xml:lang`.
///
/// Anything else (typed nodes, `parseType` Literal/Collection, mixed content, qualifiers) is a
/// ``ParseFailure``: `unsupported` for RDF this reader does not implement, `malformed` for
/// structures that are not RDF/XMP at all.
public enum RDFPropertyReader {
    public static func read(_ document: XMPDocument) throws(ParseFailure) -> XMPPropertySet {
        let root = document.root
        let rdf: XMPElement
        var toolkit: String?
        if root.name == XMPName(XMPNamespace.meta, "xmpmeta") {
            toolkit = root.attribute(XMPNamespace.meta, "xmptk")
            let candidates = root.children.filter { $0.name == XMPName(XMPNamespace.rdf, "RDF") }
            guard candidates.count == 1 else {
                throw ParseFailure(.malformed, "x:xmpmeta must hold exactly one rdf:RDF (found \(candidates.count))")
            }
            rdf = candidates[0]
        } else if root.name == XMPName(XMPNamespace.rdf, "RDF") {
            rdf = root
        } else {
            throw ParseFailure(.unsupported, "not an XMP packet: the root is neither x:xmpmeta nor rdf:RDF")
        }
        guard rdf.hasOnlyWhitespaceText else { throw ParseFailure(.malformed, "text directly inside rdf:RDF") }
        var properties: [XMPProperty] = []
        for description in rdf.children {
            guard description.name == XMPName(XMPNamespace.rdf, "Description") else {
                throw ParseFailure(.unsupported, "typed RDF nodes are not supported (only rdf:Description)")
            }
            properties += try fields(of: description)
        }
        return XMPPropertySet(properties: properties, descriptionCount: rdf.children.count, toolkit: toolkit)
    }

    // MARK: Structures

    /// The property attributes of an element: everything outside the RDF and XML namespaces.
    /// `rdf:about`, `rdf:ID`, `rdf:nodeID`, an unqualified `about` and `xml:lang` are not properties.
    private static func attributeFields(of element: XMPElement) throws(ParseFailure) -> [XMPProperty] {
        var result: [XMPProperty] = []
        for attribute in element.attributes {
            switch attribute.name.namespace {
            case XMPNamespace.rdf:
                guard ["about", "ID", "nodeID", "parseType", "resource"].contains(attribute.name.local) else {
                    throw ParseFailure(.unsupported, "RDF attribute form is not supported")
                }
            case XMPNamespace.xml:
                continue
            case "":
                guard attribute.name.local == "about" else {
                    throw ParseFailure(.malformed, "unqualified attribute on an RDF element")
                }
            default:
                result.append(XMPProperty(name: attribute.name, prefix: attribute.prefix, value: .scalar(attribute.value), form: .attribute))
            }
        }
        return result
    }

    /// Attributes and child property elements of an `rdf:Description` (or of an element read as one).
    private static func fields(of description: XMPElement) throws(ParseFailure) -> [XMPProperty] {
        guard description.hasOnlyWhitespaceText else {
            throw ParseFailure(.malformed, "text directly inside a structure")
        }
        var result = try attributeFields(of: description)
        for child in description.children {
            guard child.name.namespace != XMPNamespace.rdf else {
                throw ParseFailure(.unsupported, "RDF element form is not supported inside a structure")
            }
            guard !child.name.namespace.isEmpty else { throw ParseFailure(.malformed, "property element without a namespace") }
            let childValue = try value(of: child)
            result.append(XMPProperty(name: child.name, prefix: child.prefix, value: childValue, form: .element))
        }
        return result
    }

    // MARK: Values

    /// The value of a property element or of an `rdf:li`.
    private static func value(of element: XMPElement) throws(ParseFailure) -> XMPValue {
        if let parseType = element.attribute(XMPNamespace.rdf, "parseType") {
            guard parseType == "Resource" else { throw ParseFailure(.unsupported, "rdf:parseType other than Resource is not supported") }
            let members = try fields(of: element)
            return .structure(members)
        }
        if let resource = element.attribute(XMPNamespace.rdf, "resource") {
            guard element.children.isEmpty, element.hasOnlyWhitespaceText else {
                throw ParseFailure(.malformed, "rdf:resource with content")
            }
            return .scalar(resource)
        }
        let own = try attributeFields(of: element)
        if element.children.isEmpty {
            if own.isEmpty { return .scalar(element.text) }
            guard element.hasOnlyWhitespaceText else {
                throw ParseFailure(.unsupported, "a property with both attributes and text (qualifiers) is not supported")
            }
            return .structure(own)
        }
        guard element.hasOnlyWhitespaceText else { throw ParseFailure(.malformed, "mixed text and elements in a property") }
        guard element.children.count == 1 else {
            throw ParseFailure(.malformed, "a property element must hold one container or one rdf:Description")
        }
        let child = element.children[0]
        guard child.name.namespace == XMPNamespace.rdf else {
            throw ParseFailure(.malformed, "a property element holds another property without rdf:parseType")
        }
        switch child.name.local {
        case "Description":
            // Placement rule: the element's own attributes and its nested Description are one structure.
            let nested = try fields(of: child)
            return .structure(own + nested)
        case "Seq", "Bag", "Alt":
            guard own.isEmpty else { throw ParseFailure(.unsupported, "attributes on an array property are not supported") }
            let kind: XMPArrayKind = child.name.local == "Seq" ? .seq : (child.name.local == "Bag" ? .bag : .alt)
            let members = try items(of: child)
            return .array(kind, members)
        default:
            throw ParseFailure(.unsupported, "RDF element form is not supported")
        }
    }

    private static func items(of container: XMPElement) throws(ParseFailure) -> [XMPArrayItem] {
        guard container.hasOnlyWhitespaceText else { throw ParseFailure(.malformed, "text directly inside an RDF container") }
        var result: [XMPArrayItem] = []
        result.reserveCapacity(container.children.count)
        for item in container.children {
            guard item.name == XMPName(XMPNamespace.rdf, "li") else {
                throw ParseFailure(.malformed, "an RDF container may hold only rdf:li items")
            }
            let itemValue = try value(of: item)
            result.append(XMPArrayItem(value: itemValue, language: item.attribute(XMPNamespace.xml, "lang")))
        }
        return result
    }
}
