/// A photo's XMP sidecar read once at import (S22b; S22 brief section 9; WF-21; lab sidecar-read
/// spec sections 2–5). The bytes go through S22a's strict reader (`XMPReader`, the document 26 XML
/// limits: UTF-8, 8 MiB, depth 96, 100,000 nodes, no DTD or entity) and RDF property reader **once**;
/// the same property set gives
/// - the Camera Raw settings, classified in sidecar context (``CRSClassifierCore``: a document
///   without `PresetType` is a photo sidecar, never a preset), and
/// - the metadata rows a sidecar may carry (``SidecarMetadataFields``): `xmp:Rating`,
///   `xmp:Label`, `dc:subject`, `lr:hierarchicalSubject` and `tiff:Orientation`.
///
/// Portable (Foundation only) and fuzzed on Linux (`FuzzXMPSidecar`). Nothing here knows an
/// operator, a label set or a catalog; what a value *does* is decided by PhotoInterchange and the
/// import. A bad metadata value is typed as a problem, never guessed: it does not invalidate the
/// develop settings, and the develop settings' problems do not invalidate it.
public enum SidecarReader {
    /// Most keyword entries read from one sidecar (`dc:subject` or `lr:hierarchicalSubject`).
    public static let maximumKeywordEntries = 4096
    /// Most UTF-8 bytes of one keyword entry or of the label text.
    public static let maximumTextBytes = 1024
    /// Most levels of one `lr:hierarchicalSubject` path (`A|B|C` has three).
    public static let maximumKeywordDepth = 32

    public static func read(_ bytes: [UInt8], limits: XMPLimits = .standard) throws(ParseFailure) -> SidecarDocument {
        let document = try XMPReader.parse(bytes, limits: limits)
        let properties = try RDFPropertyReader.read(document)
        return SidecarDocument(
            settings: CRSClassifierCore.classify(properties, context: .sidecar), metadata: metadata(properties),
            byteCount: document.byteCount, hasByteOrderMark: document.hasByteOrderMark
        )
    }

    /// The metadata rows of a property set (top-level properties of the packet's descriptions).
    public static func metadata(_ properties: XMPPropertySet) -> SidecarMetadataFields {
        func values(_ namespace: String, _ local: String) -> [XMPValue] {
            properties.properties.filter { $0.name.namespace == namespace && $0.name.local == local }.map(\.value)
        }
        return SidecarMetadataFields(
            rating: integer(values(XMPNamespace.xmp, "Rating"), range: -1...5),
            label: label(values(XMPNamespace.xmp, "Label")),
            subjects: flatKeywords(values(XMPNamespace.dublinCore, "subject")),
            hierarchicalSubjects: hierarchicalKeywords(values(XMPNamespace.lightroom, "hierarchicalSubject")),
            orientation: integer(values(XMPNamespace.tiff, "Orientation"), range: 1...8),
            title: languageText(values(XMPNamespace.dublinCore, "title")),
            caption: languageText(values(XMPNamespace.dublinCore, "description")),
            creator: joinedNames(values(XMPNamespace.dublinCore, "creator")),
            copyright: languageText(values(XMPNamespace.dublinCore, "rights"))
        )
    }

    /// Batch B1-H (orchestrator decision 9): the most UTF-8 bytes of one descriptive text read here
    /// (the catalog's own bound for a descriptive field decides what is stored).
    public static let maximumDescriptiveBytes = 8192

    /// `dc:title`, `dc:description`, `dc:rights`: a language alternative (`rdf:Alt`); the
    /// `x-default` item, else the first; a plain string is that text. Empty is absent.
    static func languageText(_ values: [XMPValue]) -> SidecarReading<String> {
        switch single(values) {
        case .absent: return .absent
        case .invalid(let problem): return .invalid(problem)
        case .value(let value):
            let text: String
            switch value {
            case .scalar(let plain):
                text = plain
            case .array(_, let items):
                guard items.count <= maximumKeywordEntries else { return .invalid(.outOfRange) }
                guard let chosen = items.first(where: { $0.language?.lowercased() == "x-default" }) ?? items.first else { return .absent }
                guard case .scalar(let item) = chosen.value else { return .invalid(.wrongShape) }
                text = item
            case .structure:
                return .invalid(.wrongShape)
            }
            if text.isEmpty { return .absent }
            guard text.utf8.count <= maximumDescriptiveBytes else { return .invalid(.outOfRange) }
            return .value(text)
        }
    }

    /// `dc:creator`: an ordered list of names (`rdf:Seq`), joined with ", "; a plain string is one name.
    static func joinedNames(_ values: [XMPValue]) -> SidecarReading<String> {
        switch single(values) {
        case .absent: return .absent
        case .invalid(let problem): return .invalid(problem)
        case .value(let value):
            guard let items = textItems(value) else { return .invalid(.wrongShape) }
            guard items.count <= maximumKeywordEntries else { return .invalid(.outOfRange) }
            let text = items.filter { !$0.isEmpty }.joined(separator: ", ")
            if text.isEmpty { return .absent }
            guard text.utf8.count <= maximumDescriptiveBytes else { return .invalid(.outOfRange) }
            return .value(text)
        }
    }

    // MARK: Fields

    /// One value from every assignment: identical assignments collapse, different ones conflict.
    private static func single(_ values: [XMPValue]) -> SidecarReading<XMPValue> {
        guard let first = values.first else { return .absent }
        for other in values.dropFirst() where other != first {
            return .invalid(.conflictingDuplicate)
        }
        return .value(first)
    }

    static func integer(_ values: [XMPValue], range: ClosedRange<Int>) -> SidecarReading<Int> {
        switch single(values) {
        case .absent: return .absent
        case .invalid(let problem): return .invalid(problem)
        case .value(let value):
            guard case .scalar(let text) = value else { return .invalid(.wrongShape) }
            guard let number = CRSClassifierCore.parseInteger(text) else { return .invalid(.notAnInteger) }
            guard range.contains(number) else { return .invalid(.outOfRange) }
            return .value(number)
        }
    }

    static func label(_ values: [XMPValue]) -> SidecarReading<String> {
        switch single(values) {
        case .absent: return .absent
        case .invalid(let problem): return .invalid(problem)
        case .value(let value):
            guard case .scalar(let text) = value else { return .invalid(.wrongShape) }
            // An empty label is "no label" in every label set.
            if text.isEmpty { return .absent }
            guard text.utf8.count <= maximumTextBytes, !containsControl(text) else { return .invalid(.outOfRange) }
            return .value(text)
        }
    }

    /// `dc:subject`: an `rdf:Bag` (or `rdf:Seq`) of text items; a plain string is one item.
    static func flatKeywords(_ values: [XMPValue]) -> SidecarReading<[String]> {
        switch single(values) {
        case .absent: return .absent
        case .invalid(let problem): return .invalid(problem)
        case .value(let value):
            guard let items = textItems(value) else { return .invalid(.wrongShape) }
            guard items.count <= maximumKeywordEntries else { return .invalid(.outOfRange) }
            for item in items where item.isEmpty || item.utf8.count > maximumTextBytes || containsControl(item) {
                return .invalid(.outOfRange)
            }
            return .value(items)
        }
    }

    /// `lr:hierarchicalSubject`: text items `Parent|Child|Leaf`; an empty level is invalid.
    static func hierarchicalKeywords(_ values: [XMPValue]) -> SidecarReading<[[String]]> {
        switch flatKeywords(values) {
        case .absent: return .absent
        case .invalid(let problem): return .invalid(problem)
        case .value(let items):
            var paths: [[String]] = []
            for item in items {
                let levels = item.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
                guard levels.count <= maximumKeywordDepth, !levels.contains(where: \.isEmpty) else { return .invalid(.wrongShape) }
                paths.append(levels)
            }
            return .value(paths)
        }
    }

    private static func textItems(_ value: XMPValue) -> [String]? {
        switch value {
        case .scalar(let text):
            return text.isEmpty ? [] : [text]
        case .array(_, let items):
            var texts: [String] = []
            for item in items {
                guard case .scalar(let text) = item.value else { return nil }
                texts.append(text)
            }
            return texts
        case .structure:
            return nil
        }
    }

    private static func containsControl(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }
}

extension XMPNamespace {
    /// Lightroom's own namespace (`lr:hierarchicalSubject`).
    public static let lightroom = "http://ns.adobe.com/lightroom/1.0/"
}

/// One metadata value of a sidecar: absent, read, or invalid with the reason (never guessed).
public enum SidecarReading<Value: Sendable & Hashable>: Sendable, Hashable {
    case absent
    case value(Value)
    case invalid(CRSFieldProblem)

    public var value: Value? {
        if case .value(let value) = self { return value }
        return nil
    }

    public var problem: CRSFieldProblem? {
        if case .invalid(let problem) = self { return problem }
        return nil
    }
}

/// The non-Camera-Raw rows a photo sidecar may carry (S22 brief section 9 item 5; field table
/// rows FT-164, FT-247…FT-249 plus `lr:hierarchicalSubject`).
public struct SidecarMetadataFields: Sendable, Hashable {
    /// `xmp:Rating`, −1…5 (−1 is Bridge's "reject", mapped by the import).
    public let rating: SidecarReading<Int>
    /// `xmp:Label`, the label *text* (its slot depends on the label set it was written with).
    public let label: SidecarReading<String>
    /// `dc:subject`, flat keyword names.
    public let subjects: SidecarReading<[String]>
    /// `lr:hierarchicalSubject`, keyword paths (root first).
    public let hierarchicalSubjects: SidecarReading<[[String]]>
    /// `tiff:Orientation`, 1…8.
    public let orientation: SidecarReading<Int>
    /// Batch B1-H (decision 9): `dc:title`, `dc:description` (the caption), `dc:creator` (names
    /// joined with ", ") and `dc:rights` (the copyright), as text.
    public let title: SidecarReading<String>
    public let caption: SidecarReading<String>
    public let creator: SidecarReading<String>
    public let copyright: SidecarReading<String>

    public init(
        rating: SidecarReading<Int>, label: SidecarReading<String>, subjects: SidecarReading<[String]>,
        hierarchicalSubjects: SidecarReading<[[String]]>, orientation: SidecarReading<Int>,
        title: SidecarReading<String> = .absent, caption: SidecarReading<String> = .absent, creator: SidecarReading<String> = .absent,
        copyright: SidecarReading<String> = .absent
    ) {
        self.title = title
        self.caption = caption
        self.creator = creator
        self.copyright = copyright
        self.rating = rating
        self.label = label
        self.subjects = subjects
        self.hierarchicalSubjects = hierarchicalSubjects
        self.orientation = orientation
    }

    public static let none = SidecarMetadataFields(
        rating: .absent, label: .absent, subjects: .absent, hierarchicalSubjects: .absent, orientation: .absent
    )
}

/// A sidecar read once: its classified Camera Raw settings and its metadata rows.
public struct SidecarDocument: Sendable, Hashable {
    public let settings: CRSClassifiedDocument
    public let metadata: SidecarMetadataFields
    public let byteCount: Int
    public let hasByteOrderMark: Bool

    public init(settings: CRSClassifiedDocument, metadata: SidecarMetadataFields, byteCount: Int, hasByteOrderMark: Bool) {
        self.settings = settings
        self.metadata = metadata
        self.byteCount = byteCount
        self.hasByteOrderMark = hasByteOrderMark
    }

    /// `crs:RawFileName`, when present and valid.
    public var rawFileName: String? {
        settings.field("RawFileName")?.text
    }
}
