/// The bounds of one XMP document (documents 22 and 26: "UTF-8, 8 MiB, depth 96, 100k nodes, 4 MiB
/// text, no DTD/external entities"). Size is checked before any parsing; depth, node count and
/// accumulated text are checked while the tree is built, and exceeding one aborts the parse.
public struct XMPLimits: Sendable, Hashable {
    public var maximumBytes: Int
    public var maximumDepth: Int
    /// Elements plus attributes.
    public var maximumNodes: Int
    /// UTF-8 bytes of character data, CDATA and attribute values together.
    public var maximumTextBytes: Int

    public init(maximumBytes: Int = 8 << 20, maximumDepth: Int = 96, maximumNodes: Int = 100_000, maximumTextBytes: Int = 4 << 20) {
        self.maximumBytes = maximumBytes
        self.maximumDepth = maximumDepth
        self.maximumNodes = maximumNodes
        self.maximumTextBytes = maximumTextBytes
    }

    public static let standard = XMPLimits()
}

/// Namespace URIs the reader and the field table name. Matching always uses the URI and the
/// local name; a prefix is kept only for diagnostics (documents 22, 32, 36).
public enum XMPNamespace {
    public static let rdf = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
    public static let xml = "http://www.w3.org/XML/1998/namespace"
    public static let meta = "adobe:ns:meta/"
    public static let cameraRaw = "http://ns.adobe.com/camera-raw-settings/1.0/"
    public static let xmp = "http://ns.adobe.com/xap/1.0/"
    public static let dublinCore = "http://purl.org/dc/elements/1.1/"
    public static let tiff = "http://ns.adobe.com/tiff/1.0/"
}

/// A namespace-expanded name: (namespace URI, local name). An empty namespace means none.
public struct XMPName: Sendable, Hashable, CustomStringConvertible {
    public let namespace: String
    public let local: String

    public init(_ namespace: String, _ local: String) {
        self.namespace = namespace
        self.local = local
    }

    public var description: String { namespace.isEmpty ? local : "{\(namespace)}\(local)" }
}

public struct XMPAttribute: Sendable, Hashable {
    public let name: XMPName
    /// The prefix as written (diagnostics only; never used for matching).
    public let prefix: String
    public let value: String

    public init(name: XMPName, prefix: String, value: String) {
        self.name = name
        self.prefix = prefix
        self.value = value
    }
}

/// One element of the namespace-expanded tree. `text` is the character data and CDATA directly
/// inside this element, concatenated in document order. Attributes are sorted by (namespace,
/// local name), so the tree does not depend on dictionary order.
public struct XMPElement: Sendable, Hashable {
    public let name: XMPName
    public let prefix: String
    public let attributes: [XMPAttribute]
    public let children: [XMPElement]
    public let text: String

    public init(name: XMPName, prefix: String, attributes: [XMPAttribute], children: [XMPElement], text: String) {
        self.name = name
        self.prefix = prefix
        self.attributes = attributes
        self.children = children
        self.text = text
    }

    public func attribute(_ namespace: String, _ local: String) -> String? {
        attributes.first { $0.name.namespace == namespace && $0.name.local == local }?.value
    }

    /// True when `text` holds only XML whitespace (pretty-printing between child elements).
    public var hasOnlyWhitespaceText: Bool {
        text.unicodeScalars.allSatisfy { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" }
    }
}

/// A parsed document: the tree plus what the reader recorded on the way. The original bytes are
/// kept by the caller (the registry stores them unchanged with their SHA-256).
public struct XMPDocument: Sendable, Hashable {
    public let root: XMPElement
    /// The input started with a UTF-8 byte order mark (accepted and recorded).
    public let hasByteOrderMark: Bool
    /// `<?xpacket begin=…?>` and `<?xpacket end=…?>` processing instructions were present.
    public let hasPacketHeader: Bool
    public let hasPacketTrailer: Bool
    public let elementCount: Int
    public let attributeCount: Int
    public let textByteCount: Int
    public let byteCount: Int

    public init(
        root: XMPElement, hasByteOrderMark: Bool, hasPacketHeader: Bool, hasPacketTrailer: Bool, elementCount: Int, attributeCount: Int,
        textByteCount: Int, byteCount: Int
    ) {
        self.root = root
        self.hasByteOrderMark = hasByteOrderMark
        self.hasPacketHeader = hasPacketHeader
        self.hasPacketTrailer = hasPacketTrailer
        self.elementCount = elementCount
        self.attributeCount = attributeCount
        self.textByteCount = textByteCount
        self.byteCount = byteCount
    }
}
