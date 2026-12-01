/// Strict decoders and canonical writers of the descriptive-metadata formats, version 1 (S19c; S19
/// brief section 2.4). Their bytes are stored in the catalog (`descriptive_sets.body`,
/// `metadata_templates.body`, `definition_ops.payload`, `keywords.synonyms`, command intents) and
/// read back later, possibly from a catalog another build or a restore wrote, so they are
/// untrusted. Foundation-free: it builds on Linux for libFuzzer.
///
///     set / template body   {"fields":{"<field>":{"value":"…"},…},"keywords":["<uuid>",…],"v":1}
///     patch                 {"addKeywords":[…],"clear":["<field>",…],"removeKeywords":[…],"set":{"<field>":"…",…},"v":1}
///     keyword changes       {"changes":[{"after":<state>,"before":<state>|null},…],"v":1}
///     <state>               {"deleted":bool,"exportParents":bool,"exportSynonyms":bool,"id":"<uuid>","includeOnExport":bool,
///                            "isPerson":bool,"name":"…","parent":"<uuid>"|null,"synonyms":["…",…]}
///     synonyms              ["…",…]
///
/// `<field>` is one of `caption`, `city`, `copyright`, `country`, `creator`, `state`,
/// `sublocation`, `title`. `<uuid>` is the lowercase hyphenated 36-character form.
///
/// Bounds: a set or template body ≤ 64 KiB with ≤ 512 keywords; a patch ≤ 256 KiB with ≤ 512 added
/// and ≤ 4096 removed keywords; field texts ≤ 2000 Unicode scalars without control characters (a
/// line feed is allowed in `caption` only); names and synonyms 1…256 scalars without control
/// characters; ≤ 64 synonyms (≤ 16 KiB as JSON); keyword changes ≤ 1 MiB with ≤ 4096 changes.
///
/// Failure kinds: a version other than 1 and an unknown field name are `.unsupported` (the bytes
/// need a newer build and are never partly applied); everything else that is wrong is
/// `.malformed` or `.limitExceeded`. The decoders accept any key and list order; the writers
/// produce the one canonical form (keys and lists in byte order, no whitespace), so equal values
/// have equal bytes and one SHA-256. A caller that needs canonical stored bytes compares the
/// writer's output of what it decoded with the bytes it read.
public struct ParsedDescriptiveField: Sendable, Hashable {
    public let name: String
    public let value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

public struct ParsedDescriptiveSet: Sendable, Hashable {
    public let fields: [ParsedDescriptiveField]
    public let keywords: [String]

    public init(fields: [ParsedDescriptiveField], keywords: [String]) {
        self.fields = fields
        self.keywords = keywords
    }
}

public struct ParsedDescriptivePatch: Sendable, Hashable {
    public let set: [ParsedDescriptiveField]
    public let clear: [String]
    public let addKeywords: [String]
    public let removeKeywords: [String]

    public init(set: [ParsedDescriptiveField], clear: [String], addKeywords: [String], removeKeywords: [String]) {
        self.set = set
        self.clear = clear
        self.addKeywords = addKeywords
        self.removeKeywords = removeKeywords
    }
}

public struct ParsedKeywordState: Sendable, Hashable {
    public let id: String
    public let parent: String?
    public let name: String
    public let synonyms: [String]
    public let includeOnExport: Bool
    public let exportParents: Bool
    public let exportSynonyms: Bool
    public let isPerson: Bool
    public let deleted: Bool

    public init(
        id: String, parent: String?, name: String, synonyms: [String], includeOnExport: Bool, exportParents: Bool, exportSynonyms: Bool,
        isPerson: Bool, deleted: Bool
    ) {
        self.id = id
        self.parent = parent
        self.name = name
        self.synonyms = synonyms
        self.includeOnExport = includeOnExport
        self.exportParents = exportParents
        self.exportSynonyms = exportSynonyms
        self.isPerson = isPerson
        self.deleted = deleted
    }
}

public struct ParsedKeywordChange: Sendable, Hashable {
    public let before: ParsedKeywordState?
    public let after: ParsedKeywordState

    public init(before: ParsedKeywordState?, after: ParsedKeywordState) {
        self.before = before
        self.after = after
    }
}

public enum DescriptiveSetDecoder {
    public static let supportedVersion: Int64 = 1
    public static let maximumSetBytes = 64 * 1024
    public static let maximumPatchBytes = 256 * 1024
    public static let maximumChangesBytes = 1024 * 1024
    public static let maximumSynonymsBytes = 16 * 1024
    public static let maximumKeywords = 512
    public static let maximumRemovedKeywords = 4096
    public static let maximumChanges = 4096
    public static let maximumTextScalars = 2000
    public static let maximumNameScalars = 256
    public static let maximumSynonyms = 64

    /// The field names of version 1, in byte order.
    public static let fieldNames: [String] = ["caption", "city", "copyright", "country", "creator", "state", "sublocation", "title"]
    static let fieldNameSet = Set(fieldNames)

    static let setLimits = StrictJSONLimits(maximumBytes: maximumSetBytes, maximumDepth: 8, maximumValues: 2048, maximumNumberLength: 32)
    static let patchLimits = StrictJSONLimits(maximumBytes: maximumPatchBytes, maximumDepth: 8, maximumValues: 8192, maximumNumberLength: 32)
    static let changesLimits = StrictJSONLimits(maximumBytes: maximumChangesBytes, maximumDepth: 8, maximumValues: 600_000, maximumNumberLength: 32)
    static let synonymsLimits = StrictJSONLimits(maximumBytes: maximumSynonymsBytes, maximumDepth: 2, maximumValues: 128, maximumNumberLength: 32)

    // MARK: Set and template body

    public static func decodeSet(_ bytes: [UInt8]) throws(ParseFailure) -> ParsedDescriptiveSet {
        let root = try rootObject(bytes, limits: setLimits, what: "descriptive set")
        try requireKeys(root, ["fields", "keywords", "v"], context: "descriptive set")
        guard case .object(let fieldObject) = root["fields"] else { throw ParseFailure(.malformed, "fields must be an object") }
        var fields: [ParsedDescriptiveField] = []
        for member in fieldObject.members {
            try requireField(member.key)
            guard case .object(let wrapper) = member.value else { throw ParseFailure(.malformed, "a field must be an object") }
            try requireKeys(wrapper, ["value"], context: "field")
            guard case .string(let value) = wrapper["value"], isValidText(value, lineBreaks: member.key == "caption") else {
                throw ParseFailure(.malformed, "a field value must be a text of at most \(maximumTextScalars) characters")
            }
            fields.append(ParsedDescriptiveField(name: member.key, value: value))
        }
        let keywords = try identifiers(root["keywords"], maximum: maximumKeywords, context: "keywords")
        return ParsedDescriptiveSet(fields: fields, keywords: keywords)
    }

    // MARK: Patch

    public static func decodePatch(_ bytes: [UInt8]) throws(ParseFailure) -> ParsedDescriptivePatch {
        let root = try rootObject(bytes, limits: patchLimits, what: "descriptive change")
        try requireKeys(root, ["addKeywords", "clear", "removeKeywords", "set", "v"], context: "descriptive change")
        guard case .object(let setObject) = root["set"] else { throw ParseFailure(.malformed, "set must be an object") }
        var set: [ParsedDescriptiveField] = []
        for member in setObject.members {
            try requireField(member.key)
            guard case .string(let value) = member.value, isValidText(value, lineBreaks: member.key == "caption") else {
                throw ParseFailure(.malformed, "a set value must be a text of at most \(maximumTextScalars) characters")
            }
            set.append(ParsedDescriptiveField(name: member.key, value: value))
        }
        guard case .array(let clearElements) = root["clear"], clearElements.count <= fieldNames.count else {
            throw ParseFailure(.malformed, "clear must be a list of field names")
        }
        var clear: [String] = []
        for element in clearElements {
            guard case .string(let name) = element else { throw ParseFailure(.malformed, "a cleared field must be a string") }
            try requireField(name)
            guard !clear.contains(name) else { throw ParseFailure(.malformed, "a field is cleared twice") }
            guard !set.contains(where: { $0.name == name }) else { throw ParseFailure(.malformed, "a field is both set and cleared") }
            clear.append(name)
        }
        let added = try identifiers(root["addKeywords"], maximum: maximumKeywords, context: "addKeywords")
        let removed = try identifiers(root["removeKeywords"], maximum: maximumRemovedKeywords, context: "removeKeywords")
        let addedSet = Set(added)
        guard !removed.contains(where: { addedSet.contains($0) }) else {
            throw ParseFailure(.malformed, "a keyword is both added and removed")
        }
        guard !(set.isEmpty && clear.isEmpty && added.isEmpty && removed.isEmpty) else {
            throw ParseFailure(.malformed, "an empty descriptive change")
        }
        return ParsedDescriptivePatch(set: set, clear: clear, addKeywords: added, removeKeywords: removed)
    }

    // MARK: Keyword changes and synonyms

    public static func decodeKeywordChanges(_ bytes: [UInt8]) throws(ParseFailure) -> [ParsedKeywordChange] {
        let root = try rootObject(bytes, limits: changesLimits, what: "keyword changes")
        try requireKeys(root, ["changes", "v"], context: "keyword changes")
        guard case .array(let elements) = root["changes"], !elements.isEmpty else {
            throw ParseFailure(.malformed, "changes must be a non-empty list")
        }
        guard elements.count <= maximumChanges else { throw ParseFailure(.limitExceeded, "more than \(maximumChanges) keyword changes") }
        var changes: [ParsedKeywordChange] = []
        var seen = Set<String>()
        for element in elements {
            guard case .object(let object) = element else { throw ParseFailure(.malformed, "a keyword change must be an object") }
            try requireKeys(object, ["after", "before"], context: "keyword change")
            guard case .object(let afterObject) = object["after"] else { throw ParseFailure(.malformed, "after must be an object") }
            let after = try state(afterObject)
            var before: ParsedKeywordState?
            switch object["before"] {
            case .null?:
                before = nil
            case .object(let beforeObject)?:
                let parsed = try state(beforeObject)
                guard parsed.id == after.id else { throw ParseFailure(.malformed, "before and after name different keywords") }
                before = parsed
            default:
                throw ParseFailure(.malformed, "before must be an object or null")
            }
            guard seen.insert(after.id).inserted else { throw ParseFailure(.malformed, "a keyword is changed twice") }
            changes.append(ParsedKeywordChange(before: before, after: after))
        }
        return changes
    }

    static func state(_ object: StrictJSONObject) throws(ParseFailure) -> ParsedKeywordState {
        try requireKeys(
            object, ["deleted", "exportParents", "exportSynonyms", "id", "includeOnExport", "isPerson", "name", "parent", "synonyms"],
            context: "keyword state"
        )
        guard case .string(let id) = object["id"], isIdentifier(id) else { throw ParseFailure(.malformed, "keyword id must be a UUID") }
        var parent: String?
        switch object["parent"] {
        case .null?:
            parent = nil
        case .string(let text)?:
            guard isIdentifier(text), text != id else { throw ParseFailure(.malformed, "keyword parent must be another UUID") }
            parent = text
        default:
            throw ParseFailure(.malformed, "keyword parent must be a UUID or null")
        }
        guard case .string(let name) = object["name"], isValidName(name) else {
            throw ParseFailure(.malformed, "keyword name must be 1...\(maximumNameScalars) characters")
        }
        guard let synonymsValue = object["synonyms"] else { throw ParseFailure(.malformed, "synonyms is missing") }
        let synonyms = try synonymList(synonymsValue)
        guard case .bool(let includeOnExport) = object["includeOnExport"], case .bool(let exportParents) = object["exportParents"],
              case .bool(let exportSynonyms) = object["exportSynonyms"], case .bool(let isPerson) = object["isPerson"],
              case .bool(let deleted) = object["deleted"]
        else { throw ParseFailure(.malformed, "keyword flags must be booleans") }
        return ParsedKeywordState(
            id: id, parent: parent, name: name, synonyms: synonyms, includeOnExport: includeOnExport, exportParents: exportParents,
            exportSynonyms: exportSynonyms, isPerson: isPerson, deleted: deleted
        )
    }

    /// `keywords.synonyms`: a JSON array of ≤ 64 distinct names.
    public static func decodeSynonyms(_ bytes: [UInt8]) throws(ParseFailure) -> [String] {
        try synonymList(try StrictJSON.parse(bytes, limits: synonymsLimits))
    }

    static func synonymList(_ value: StrictJSONValue) throws(ParseFailure) -> [String] {
        guard case .array(let elements) = value else { throw ParseFailure(.malformed, "synonyms must be a list") }
        guard elements.count <= maximumSynonyms else { throw ParseFailure(.limitExceeded, "more than \(maximumSynonyms) synonyms") }
        var result: [String] = []
        for element in elements {
            guard case .string(let name) = element, isValidName(name) else {
                throw ParseFailure(.malformed, "a synonym must be 1...\(maximumNameScalars) characters")
            }
            guard !result.contains(name) else { throw ParseFailure(.malformed, "a synonym is listed twice") }
            result.append(name)
        }
        return result
    }

    // MARK: Helpers

    static func rootObject(_ bytes: [UInt8], limits: StrictJSONLimits, what: String) throws(ParseFailure) -> StrictJSONObject {
        let document = try StrictJSON.parse(bytes, limits: limits)
        guard case .object(let root) = document else { throw ParseFailure(.malformed, "a \(what) must be a JSON object") }
        guard case .number(let versionNumber) = root["v"], let version = versionNumber.int64, version >= 1 else {
            throw ParseFailure(.malformed, "\(what) version must be a positive integer")
        }
        guard version == supportedVersion else {
            throw ParseFailure(.unsupported, "\(what) version \(version) is not supported (this build reads 1)")
        }
        return root
    }

    static func requireKeys(_ object: StrictJSONObject, _ expected: Set<String>, context: String) throws(ParseFailure) {
        let keys = Set(object.keys)
        guard keys == expected else {
            let missing = expected.subtracting(keys).count
            let extra = keys.subtracting(expected).count
            throw ParseFailure(.malformed, "\(context) has \(missing) missing and \(extra) unknown keys")
        }
    }

    static func requireField(_ name: String) throws(ParseFailure) {
        guard fieldNameSet.contains(name) else { throw ParseFailure(.unsupported, "a metadata field needs a newer build") }
    }

    /// A list of ≤ `maximum` distinct UUID texts, in the order given.
    static func identifiers(_ value: StrictJSONValue?, maximum: Int, context: String) throws(ParseFailure) -> [String] {
        guard case .array(let elements) = value else { throw ParseFailure(.malformed, "\(context) must be a list") }
        guard elements.count <= maximum else { throw ParseFailure(.limitExceeded, "\(context) holds more than \(maximum) keywords") }
        var result: [String] = []
        var seen = Set<String>()
        result.reserveCapacity(elements.count)
        for element in elements {
            guard case .string(let text) = element, isIdentifier(text) else {
                throw ParseFailure(.malformed, "\(context) holds a value that is not a lowercase UUID")
            }
            guard seen.insert(text).inserted else { throw ParseFailure(.malformed, "\(context) holds a duplicate") }
            result.append(text)
        }
        return result
    }

    /// The lowercase hyphenated 36-character UUID form (8-4-4-4-12 hexadecimal digits).
    public static func isIdentifier(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard bytes.count == 36 else { return false }
        for (index, byte) in bytes.enumerated() {
            switch index {
            case 8, 13, 18, 23:
                if byte != UInt8(ascii: "-") { return false }
            default:
                let digit = (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte)
                if !digit { return false }
            }
        }
        return true
    }

    /// ≤ 2000 Unicode scalars, no C0 control or DEL; a line feed only where `lineBreaks`.
    public static func isValidText(_ text: String, lineBreaks: Bool) -> Bool {
        var count = 0
        for scalar in text.unicodeScalars {
            count += 1
            if count > maximumTextScalars { return false }
            if scalar.value == 0x0A {
                if !lineBreaks { return false }
            } else if scalar.value < 0x20 || scalar.value == 0x7F {
                return false
            }
        }
        return true
    }

    /// 1…256 Unicode scalars, none of them a C0 control or DEL.
    public static func isValidName(_ text: String) -> Bool {
        var count = 0
        for scalar in text.unicodeScalars {
            count += 1
            if count > maximumNameScalars || scalar.value < 0x20 || scalar.value == 0x7F { return false }
        }
        return count >= 1
    }
}

/// Writes the descriptive formats in their canonical form: object keys and lists in byte order, no
/// whitespace. This is the only form the app stores.
public enum DescriptiveSetWriter {
    public static func encodeSet(_ set: ParsedDescriptiveSet) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(128)
        out += Array("{\"fields\":{".utf8)
        var first = true
        for field in sortedFields(set.fields) {
            if !first { out.append(UInt8(ascii: ",")) }
            first = false
            LibraryRuleWriter.appendString(field.name, into: &out)
            out += Array(":{\"value\":".utf8)
            LibraryRuleWriter.appendString(field.value, into: &out)
            out.append(UInt8(ascii: "}"))
        }
        out += Array("},\"keywords\":".utf8)
        appendStrings(set.keywords, sorted: true, into: &out)
        out += Array(",\"v\":1}".utf8)
        return out
    }

    public static func encodePatch(_ patch: ParsedDescriptivePatch) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(128)
        out += Array("{\"addKeywords\":".utf8)
        appendStrings(patch.addKeywords, sorted: true, into: &out)
        out += Array(",\"clear\":".utf8)
        appendStrings(patch.clear, sorted: true, into: &out)
        out += Array(",\"removeKeywords\":".utf8)
        appendStrings(patch.removeKeywords, sorted: true, into: &out)
        out += Array(",\"set\":{".utf8)
        var first = true
        for field in sortedFields(patch.set) {
            if !first { out.append(UInt8(ascii: ",")) }
            first = false
            LibraryRuleWriter.appendString(field.name, into: &out)
            out.append(UInt8(ascii: ":"))
            LibraryRuleWriter.appendString(field.value, into: &out)
        }
        out += Array("},\"v\":1}".utf8)
        return out
    }

    /// Changes in the order given (a command's own order: parents before children).
    public static func encodeKeywordChanges(_ changes: [ParsedKeywordChange]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(256 * max(1, changes.count))
        out += Array("{\"changes\":[".utf8)
        var first = true
        for change in changes {
            if !first { out.append(UInt8(ascii: ",")) }
            first = false
            out += Array("{\"after\":".utf8)
            appendState(change.after, into: &out)
            out += Array(",\"before\":".utf8)
            if let before = change.before {
                appendState(before, into: &out)
            } else {
                out += Array("null".utf8)
            }
            out.append(UInt8(ascii: "}"))
        }
        out += Array("],\"v\":1}".utf8)
        return out
    }

    /// `keywords.synonyms`, in the order given (the user's order is kept).
    public static func encodeSynonyms(_ synonyms: [String]) -> [UInt8] {
        var out: [UInt8] = []
        appendStrings(synonyms, sorted: false, into: &out)
        return out
    }

    private static func appendState(_ state: ParsedKeywordState, into out: inout [UInt8]) {
        func flag(_ value: Bool) -> [UInt8] { Array((value ? "true" : "false").utf8) }
        out += Array("{\"deleted\":".utf8) + flag(state.deleted)
        out += Array(",\"exportParents\":".utf8) + flag(state.exportParents)
        out += Array(",\"exportSynonyms\":".utf8) + flag(state.exportSynonyms)
        out += Array(",\"id\":".utf8)
        LibraryRuleWriter.appendString(state.id, into: &out)
        out += Array(",\"includeOnExport\":".utf8) + flag(state.includeOnExport)
        out += Array(",\"isPerson\":".utf8) + flag(state.isPerson)
        out += Array(",\"name\":".utf8)
        LibraryRuleWriter.appendString(state.name, into: &out)
        out += Array(",\"parent\":".utf8)
        if let parent = state.parent {
            LibraryRuleWriter.appendString(parent, into: &out)
        } else {
            out += Array("null".utf8)
        }
        out += Array(",\"synonyms\":".utf8)
        appendStrings(state.synonyms, sorted: false, into: &out)
        out.append(UInt8(ascii: "}"))
    }

    private static func sortedFields(_ fields: [ParsedDescriptiveField]) -> [ParsedDescriptiveField] {
        fields.sorted { Array($0.name.utf8).lexicographicallyPrecedes(Array($1.name.utf8)) }
    }

    private static func appendStrings(_ values: [String], sorted: Bool, into out: inout [UInt8]) {
        let ordered = sorted ? values.sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) } : values
        out.append(UInt8(ascii: "["))
        var first = true
        for value in ordered {
            if !first { out.append(UInt8(ascii: ",")) }
            first = false
            LibraryRuleWriter.appendString(value, into: &out)
        }
        out.append(UInt8(ascii: "]"))
    }

    /// The same set with fields and keywords in canonical order (what a decode of ``encodeSet(_:)`` returns).
    public static func canonical(_ set: ParsedDescriptiveSet) -> ParsedDescriptiveSet {
        ParsedDescriptiveSet(
            fields: sortedFields(set.fields),
            keywords: set.keywords.sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }
        )
    }

    /// The same patch with every list in canonical order.
    public static func canonical(_ patch: ParsedDescriptivePatch) -> ParsedDescriptivePatch {
        func order(_ values: [String]) -> [String] {
            values.sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }
        }
        return ParsedDescriptivePatch(
            set: sortedFields(patch.set), clear: order(patch.clear), addKeywords: order(patch.addKeywords),
            removeKeywords: order(patch.removeKeywords)
        )
    }
}
