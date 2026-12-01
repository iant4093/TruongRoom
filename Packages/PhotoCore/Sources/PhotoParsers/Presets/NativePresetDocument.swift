/// The stored form of a **native** develop-preset version (S22c; ADR-059: presets the user makes
/// with New Preset… or Update with Current Settings are `native` versions of the shared preset
/// library). It is the "separate native preset representation" of document 12: the preset's
/// settings keyed by native field path (`exposure.ev`, the `operationID.paramKey` form of the
/// S20a settings-group registry), not by Camera Raw field. Lightroom-format files are written
/// from it on export (PhotoInterchange `XMPPresetWriter`), and only for settings that have an
/// export encoder and a supported mapping; this file itself is never offered as a
/// Lightroom-compatible preset (document 32: a private namespace never stands in for one).
///
/// It is stored like an imported preset, content-addressed under `sources/<sha256>.xmp`, and is
/// read at every launch, so it is parsed strictly (document 26 GAP-26) by the same bounded XMP
/// reader as imported presets, has a canonical writer that round-trips, a Linux libFuzzer target
/// (`FuzzNativePresetDocument`) and seeded mutation tests on macOS.
///
/// ```xml
/// <x:xmpmeta xmlns:x="adobe:ns:meta/">
///  <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
///   <rdf:Description rdf:about=""
///     xmlns:trp="http://ns.truongroom.app/develop-preset/1.0/"
///     trp:FormatVersion="1"
///     trp:PresetUUID="<32 uppercase hex: the crs:UUID an export carries>"
///     trp:VersionID="<lowercase hyphenated UUID: the library version>"
///     trp:exposure.ev="+0.37"/>
///  </rdf:RDF>
/// </x:xmpmeta>
/// ```
///
/// Rules (anything else is a typed ``ParseFailure``): one `rdf:Description`; no `x:xmptk`; every
/// property in the `trp` namespace; `FormatVersion` exactly `1` (another number is
/// `unsupported`); `PresetUUID` 32 uppercase hex digits; `VersionID` a lowercase hyphenated UUID;
/// 1…512 settings, each named by a field path at most once, whose value is printable ASCII text
/// of 1…64 bytes or an `rdf:Seq` of 1…64 such items of at most 16 bytes. What a path means and
/// which values it accepts is PhotoInterchange's native field table; an unknown path is kept and
/// reported there (a preset made by a newer TruongRoom), never guessed.
public struct NativePresetDocument: Sendable, Hashable {
    public static let namespace = "http://ns.truongroom.app/develop-preset/1.0/"
    public static let prefix = "trp"
    public static let formatVersion = 1
    public static let maximumSettings = 512
    public static let maximumPathBytes = 64
    public static let maximumScalarBytes = 64
    public static let maximumSequenceItems = 64
    public static let maximumItemBytes = 16
    /// The bounds of the stored bytes: 1 MiB, depth 16, 20,000 nodes, 512 KiB of text.
    public static let limits = XMPLimits(maximumBytes: 1 << 20, maximumDepth: 16, maximumNodes: 20_000, maximumTextBytes: 512 << 10)

    static let metadataNames: Set<String> = ["FormatVersion", "PresetUUID", "VersionID"]

    public let presetUUID: String
    public let versionID: String
    /// Sorted by path (byte order), each path once.
    public let settings: [NativePresetSetting]

    /// Validates every rule above and sorts the settings.
    public init(presetUUID: String, versionID: String, settings: [NativePresetSetting]) throws(ParseFailure) {
        guard Self.isExportUUID(presetUUID) else { throw ParseFailure(.malformed, "PresetUUID must be 32 uppercase hex digits") }
        guard RecipeDecoder.isLowercaseUUID(versionID) else { throw ParseFailure(.malformed, "VersionID must be a lowercase hyphenated UUID") }
        guard !settings.isEmpty else { throw ParseFailure(.malformed, "a native preset has at least one setting") }
        guard settings.count <= Self.maximumSettings else { throw ParseFailure(.limitExceeded, "more than \(Self.maximumSettings) settings") }
        let sorted = settings.sorted { Array($0.path.utf8).lexicographicallyPrecedes(Array($1.path.utf8)) }
        for (index, setting) in sorted.enumerated() {
            guard Self.isFieldPath(setting.path) else { throw ParseFailure(.malformed, "setting \(index + 1) has an invalid field path") }
            if index > 0, sorted[index - 1].path == setting.path {
                throw ParseFailure(.malformed, "a field path is set more than once")
            }
            try Self.validate(setting.value, index: index + 1)
        }
        self.presetUUID = presetUUID
        self.versionID = versionID
        self.settings = sorted
    }

    public func setting(_ path: String) -> CRSEncodedValue? {
        settings.first { $0.path == path }?.value
    }

    /// One line per setting (`path`, a tab, `s:` text or `q:` items joined by `|`), used only to
    /// hash "the same settings" (the library's typed hash). Not an interchange format.
    public var canonicalSettingsText: String {
        settings.map { setting in
            switch setting.value {
            case .scalar(let text): setting.path + "\ts:" + text
            case .sequence(let items): setting.path + "\tq:" + items.joined(separator: "|")
            }
        }.joined(separator: "\n")
    }

    // MARK: Grammar

    /// 32 uppercase hex digits (the form of `crs:UUID` in Lightroom-format presets).
    public static func isExportUUID(_ text: String) -> Bool {
        text.utf8.count == 32 && text.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x46) }
    }

    /// `operationID.paramKey[.more]`: 1…64 bytes, at least two `.`-separated segments, the first
    /// starting with a lowercase ASCII letter, every segment non-empty ASCII letters and digits.
    /// Such a path is also a valid XML local name.
    public static func isFieldPath(_ path: String) -> Bool {
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty, bytes.count <= maximumPathBytes, bytes[0] >= 0x61, bytes[0] <= 0x7A else { return false }
        let segments = bytes.split(separator: 0x2E, omittingEmptySubsequences: false)
        guard segments.count >= 2 else { return false }
        for segment in segments {
            guard !segment.isEmpty else { return false }
            for byte in segment {
                let isLetter = (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
                let isDigit = byte >= 0x30 && byte <= 0x39
                guard isLetter || isDigit else { return false }
            }
        }
        return true
    }

    static func isPrintableASCII(_ text: String, maximumBytes: Int) -> Bool {
        let bytes = Array(text.utf8)
        return !bytes.isEmpty && bytes.count <= maximumBytes && bytes.allSatisfy { $0 >= 0x20 && $0 <= 0x7E }
    }

    private static func validate(_ value: CRSEncodedValue, index: Int) throws(ParseFailure) {
        switch value {
        case .scalar(let text):
            guard isPrintableASCII(text, maximumBytes: maximumScalarBytes) else {
                throw ParseFailure(.malformed, "setting \(index) is not printable ASCII text of 1...\(maximumScalarBytes) bytes")
            }
        case .sequence(let items):
            guard !items.isEmpty, items.count <= maximumSequenceItems else {
                throw ParseFailure(.limitExceeded, "setting \(index) does not hold 1...\(maximumSequenceItems) items")
            }
            for item in items where !isPrintableASCII(item, maximumBytes: maximumItemBytes) {
                throw ParseFailure(.malformed, "an item of setting \(index) is not printable ASCII text of 1...\(maximumItemBytes) bytes")
            }
        }
    }
}

public struct NativePresetSetting: Sendable, Hashable {
    public let path: String
    public let value: CRSEncodedValue

    public init(path: String, value: CRSEncodedValue) {
        self.path = path
        self.value = value
    }
}

public enum NativePresetDocumentParser {
    /// Bytes → the strict XMP reader → RDF properties → a validated document.
    public static func parse(_ bytes: [UInt8]) throws(ParseFailure) -> NativePresetDocument {
        let document = try XMPReader.parse(bytes, limits: NativePresetDocument.limits)
        let properties = try RDFPropertyReader.read(document)
        guard properties.descriptionCount == 1 else { throw ParseFailure(.malformed, "a native preset has exactly one rdf:Description") }
        guard properties.toolkit == nil else { throw ParseFailure(.malformed, "a native preset has no x:xmptk") }
        var presetUUID: String?
        var versionID: String?
        var format: String?
        var settings: [NativePresetSetting] = []
        var seen = Set<String>()
        for property in properties.properties {
            guard property.name.namespace == NativePresetDocument.namespace else {
                throw ParseFailure(.malformed, "a property outside the native preset namespace")
            }
            let name = property.name.local
            guard seen.insert(name).inserted else { throw ParseFailure(.malformed, "a property is set more than once") }
            if NativePresetDocument.metadataNames.contains(name) {
                guard case .scalar(let text) = property.value else { throw ParseFailure(.malformed, "\(name) must be text") }
                switch name {
                case "FormatVersion": format = text
                case "PresetUUID": presetUUID = text
                default: versionID = text
                }
                continue
            }
            guard NativePresetDocument.isFieldPath(name) else { throw ParseFailure(.malformed, "a property that is not a field path") }
            switch property.value {
            case .scalar(let text):
                settings.append(NativePresetSetting(path: name, value: .scalar(text)))
            case .array(.seq, let items):
                var texts: [String] = []
                for item in items {
                    guard case .scalar(let text) = item.value, item.language == nil else {
                        throw ParseFailure(.malformed, "a sequence item must be plain text")
                    }
                    texts.append(text)
                }
                settings.append(NativePresetSetting(path: name, value: .sequence(texts)))
            default:
                throw ParseFailure(.malformed, "a setting must be text or an rdf:Seq")
            }
            guard settings.count <= NativePresetDocument.maximumSettings else {
                throw ParseFailure(.limitExceeded, "more than \(NativePresetDocument.maximumSettings) settings")
            }
        }
        guard let format else { throw ParseFailure(.malformed, "FormatVersion is missing") }
        guard format == String(NativePresetDocument.formatVersion) else {
            let digits = !format.isEmpty && format.utf8.count <= 9 && format.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
            throw digits ? ParseFailure(.unsupported, "a newer native preset format") : ParseFailure(.malformed, "FormatVersion is not a number")
        }
        guard let presetUUID else { throw ParseFailure(.malformed, "PresetUUID is missing") }
        guard let versionID else { throw ParseFailure(.malformed, "VersionID is missing") }
        return try NativePresetDocument(presetUUID: presetUUID, versionID: versionID, settings: settings)
    }
}

public enum NativePresetDocumentWriter {
    /// The canonical bytes: UTF-8, LF line ends, attributes in byte order of their local names,
    /// then one element per sequence setting in path order. A document that passed
    /// ``NativePresetDocument/init(presetUUID:versionID:settings:)`` always parses back equal.
    public static func encode(_ document: NativePresetDocument) -> [UInt8] {
        let p = NativePresetDocument.prefix
        var attributes: [(String, String)] = [
            ("FormatVersion", String(NativePresetDocument.formatVersion)), ("PresetUUID", document.presetUUID), ("VersionID", document.versionID),
        ]
        var elements: [(String, [String])] = []
        for setting in document.settings {
            switch setting.value {
            case .scalar(let text): attributes.append((setting.path, text))
            case .sequence(let items): elements.append((setting.path, items))
            }
        }
        attributes.sort { Array($0.0.utf8).lexicographicallyPrecedes(Array($1.0.utf8)) }
        var text = "<x:xmpmeta xmlns:x=\"adobe:ns:meta/\">\n"
        text += " <rdf:RDF xmlns:rdf=\"\(XMPNamespace.rdf)\">\n"
        text += "  <rdf:Description rdf:about=\"\"\n    xmlns:\(p)=\"\(NativePresetDocument.namespace)\""
        for (name, value) in attributes {
            text += "\n    \(p):\(name)=\"\(XMLText.attribute(value))\""
        }
        if elements.isEmpty {
            text += "/>\n"
        } else {
            text += ">\n"
            for (name, items) in elements {
                text += "   <\(p):\(name)>\n    <rdf:Seq>\n"
                for item in items { text += "     <rdf:li>\(XMLText.element(item))</rdf:li>\n" }
                text += "    </rdf:Seq>\n   </\(p):\(name)>\n"
            }
            text += "  </rdf:Description>\n"
        }
        text += " </rdf:RDF>\n</x:xmpmeta>\n"
        return Array(text.utf8)
    }
}

/// XML 1.0 text escaping for the project's XMP writers.
public enum XMLText {
    /// Whether a scalar may appear in an XML 1.0 document at all (the `Char` production).
    public static func isXMLCharacter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x9, 0xA, 0xD, 0x20...0xD7FF, 0xE000...0xFFFD, 0x10000...0x10FFFF: true
        default: false
        }
    }

    /// Whether every scalar may appear in an XML 1.0 document.
    public static func isWritable(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy(isXMLCharacter)
    }

    /// An attribute value between double quotes: `&`, `<`, `>`, `"` and the three white-space
    /// controls are written as references, so attribute-value normalization cannot change them.
    public static func attribute(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\"": result += "&quot;"
            case "\t": result += "&#x9;"
            case "\n": result += "&#xA;"
            case "\r": result += "&#xD;"
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    /// Element character data: `&`, `<`, `>` and carriage return as references.
    public static func element(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\r": result += "&#xD;"
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }
}
