/// The strict decoder and the canonical writer of Library filter-rule format version 1 (S19 brief
/// section 2.6; S19a). A rule is stored outside the program (a UI preference in S19a, a smart
/// collection row from S19b, a Lightroom import from S23), so its bytes are untrusted.
///
///     {"match":"all"|"any"|"none","rules":[<node>,…],"v":1}
///     <node> = {"field":…,"op":…,"value":…}  |  {"group":{"match":…,"rules":[…]}}
///
/// Bounds: ≤ 64 KiB, group depth ≤ 4 (the root is 1), ≤ 64 nodes, texts of 1…256 Unicode scalars
/// without control characters, lists of 1…64 distinct values (texts are distinct up to canonical
/// equivalence: a precomposed and a decomposed spelling of one name are a duplicate).
///
/// | field | op | value |
/// |---|---|---|
/// | `pick` | `==` | `"picked"`, `"unflagged"`, `"rejected"` |
/// | `rating` | `==`, `>=`, `<=` | integer 0…5 |
/// | `colorLabel` | `in` | list of `"none"`, `"red"`, `"yellow"`, `"green"`, `"blue"`, `"purple"` |
/// | `edited` | `==` | boolean |
/// | `availability` | `in` | list of `"available"`, `"offline"`, `"missing"`, `"changed"` |
/// | `fileType` | `in` | list of `"RAW"`, `"DNG"`, `"JPEG"`, `"HEIF"`, `"TIFF"`, `"PNG"` |
/// | `camera`, `lens` | `==` / `in` / `empty` | text / list of texts / boolean |
/// | `iso` | `between` | `[lower, upper]` integers 0…100,000,000 |
/// | `focalLength` | `between` | `[lower, upper]` finite numbers 0…100,000 |
/// | `captureTime` | `between` | `[lower, upper]` integer floating-local milliseconds, years 1…9999 |
/// | `text` | `contains`, `startsWith` | `{"scope":[…],"text":…}`, scope ⊆ `camera`, `filename`, `lens`, `title`, `caption`, `keywords` |
/// | `keyword` | `anyOf`, `allOf`, `noneOf` / `empty` (`notEmpty`) | list of 1…64 lowercase UUIDs / boolean (`notEmpty true` reads as `empty false`) |
/// | `virtualCopy` | `==` | boolean (S20c: true = a virtual copy, false = a master) |
///
/// Failure kinds: a version other than 1, an unknown field, an unknown operator of a known
/// field, an unknown text scope and the reserved names of later slices (`collection`,
/// `folder`, `captureTime inLast`, the `unsupported` node) are `.unsupported`: the rule needs a
/// newer build and is never partly evaluated. Everything else that is wrong is `.malformed` or
/// `.limitExceeded`.
public struct ParsedLibraryRule: Sendable, Hashable {
    /// "all", "any" or "none".
    public let match: String
    public let rules: [ParsedLibraryRuleNode]

    public init(match: String, rules: [ParsedLibraryRuleNode]) {
        self.match = match
        self.rules = rules
    }
}

public indirect enum ParsedLibraryRuleNode: Sendable, Hashable {
    case condition(ParsedLibraryCondition)
    case group(ParsedLibraryRule)
}

public enum ParsedLibraryName: Sendable, Hashable {
    case equals(String)
    case anyOf([String])
    case empty(Bool)
}

/// A validated condition: every token is one of the documented values.
public enum ParsedLibraryCondition: Sendable, Hashable {
    case pick(String)
    case rating(op: String, stars: Int)
    case colorLabel([String])
    case edited(Bool)
    case availability([String])
    case fileType([String])
    /// `field` is "camera" or "lens".
    case name(field: String, ParsedLibraryName)
    case iso(lower: Int, upper: Int)
    case focalLength(lower: Double, upper: Double)
    case captureTime(lower: Int64, upper: Int64)
    case text(op: String, text: String, scope: [String])
    /// S19c: `op` is "anyOf", "allOf" or "noneOf"; `ids` are lowercase UUID texts.
    case keyword(op: String, ids: [String])
    /// S19c: `keyword empty`.
    case keywordEmpty(Bool)
    /// S20c.
    case virtualCopy(Bool)
}

public enum LibraryRuleDecoder {
    public static let supportedVersion: Int64 = 1
    public static let maximumByteCount = 64 * 1024
    public static let maximumDepth = 4
    public static let maximumNodes = 64
    public static let maximumTextScalars = 256
    public static let maximumListCount = 64
    public static let maximumISO: Int64 = 100_000_000
    public static let maximumFocalLength = 100_000.0
    public static let minimumCaptureTime: Int64 = -62_135_596_800_000
    public static let maximumCaptureTime: Int64 = 253_402_300_799_999

    public static let matches: Set<String> = ["all", "any", "none"]
    public static let picks: Set<String> = ["picked", "unflagged", "rejected"]
    public static let ratingOperators: Set<String> = ["==", ">=", "<="]
    public static let colorLabels: Set<String> = ["none", "red", "yellow", "green", "blue", "purple"]
    public static let availabilities: Set<String> = ["available", "offline", "missing", "changed"]
    public static let fileTypes: Set<String> = ["RAW", "DNG", "JPEG", "HEIF", "TIFF", "PNG"]
    public static let textOperators: Set<String> = ["contains", "startsWith"]
    /// S19c adds `title`, `caption` and `keywords` (descriptive metadata).
    public static let textScopes: Set<String> = ["camera", "filename", "lens", "title", "caption", "keywords"]
    /// Names the brief gives to later slices: recognized, not evaluated ("needs a newer build").
    public static let reservedFields: Set<String> = ["collection", "folder"]
    public static let keywordListOperators: Set<String> = ["anyOf", "allOf", "noneOf"]

    /// JSON nesting of a depth-4 rule: three levels per group plus a value object and its list.
    static let jsonLimits = StrictJSONLimits(maximumBytes: maximumByteCount, maximumDepth: 16, maximumValues: 10_000, maximumNumberLength: 64)

    public static func decode(_ bytes: [UInt8]) throws(ParseFailure) -> ParsedLibraryRule {
        let document = try StrictJSON.parse(bytes, limits: jsonLimits)
        guard case .object(let root) = document else { throw ParseFailure(.malformed, "a filter rule must be a JSON object") }
        guard case .number(let versionNumber) = root["v"], let version = versionNumber.int64, version >= 1 else {
            throw ParseFailure(.malformed, "filter rule version must be a positive integer")
        }
        guard version == supportedVersion else {
            throw ParseFailure(.unsupported, "filter rule version \(version) is not supported (this build reads 1)")
        }
        try requireKeys(root, ["match", "rules", "v"], context: "filter rule")
        var nodes = 0
        return try group(root, depth: 1, nodes: &nodes)
    }

    // MARK: Structure

    static func group(_ object: StrictJSONObject, depth: Int, nodes: inout Int) throws(ParseFailure) -> ParsedLibraryRule {
        guard depth <= maximumDepth else { throw ParseFailure(.limitExceeded, "filter rule is nested deeper than \(maximumDepth)") }
        guard case .string(let match) = object["match"], matches.contains(match) else {
            throw ParseFailure(.malformed, "match must be all, any or none")
        }
        guard case .array(let elements) = object["rules"] else { throw ParseFailure(.malformed, "rules must be an array") }
        var rules: [ParsedLibraryRuleNode] = []
        for element in elements {
            nodes += 1
            guard nodes <= maximumNodes else { throw ParseFailure(.limitExceeded, "more than \(maximumNodes) rules") }
            guard case .object(let node) = element else { throw ParseFailure(.malformed, "a rule must be an object") }
            if node["group"] != nil {
                try requireKeys(node, ["group"], context: "group rule")
                guard case .object(let nested) = node["group"] else { throw ParseFailure(.malformed, "group must be an object") }
                try requireKeys(nested, ["match", "rules"], context: "group")
                rules.append(.group(try group(nested, depth: depth + 1, nodes: &nodes)))
            } else if node["unsupported"] != nil {
                throw ParseFailure(.unsupported, "the rule holds a criterion this build cannot evaluate")
            } else {
                try requireKeys(node, ["field", "op", "value"], context: "rule")
                rules.append(.condition(try condition(node)))
            }
        }
        return ParsedLibraryRule(match: match, rules: rules)
    }

    static func condition(_ node: StrictJSONObject) throws(ParseFailure) -> ParsedLibraryCondition {
        guard case .string(let field) = node["field"] else { throw ParseFailure(.malformed, "field must be a string") }
        guard case .string(let op) = node["op"] else { throw ParseFailure(.malformed, "op must be a string") }
        guard let value = node["value"] else { throw ParseFailure(.malformed, "value is missing") }
        switch field {
        case "pick":
            try requireOperator(op, ["=="], field: "pick")
            guard case .string(let pick) = value, picks.contains(pick) else {
                throw ParseFailure(.malformed, "pick value must be picked, unflagged or rejected")
            }
            return .pick(pick)
        case "rating":
            try requireOperator(op, ratingOperators, field: "rating")
            guard case .number(let number) = value, let stars = number.int64, (0...5).contains(stars) else {
                throw ParseFailure(.malformed, "rating value must be an integer 0...5")
            }
            return .rating(op: op, stars: Int(stars))
        case "colorLabel":
            try requireOperator(op, ["in"], field: "colorLabel")
            return .colorLabel(try tokens(value, from: colorLabels, context: "colorLabel"))
        case "edited":
            try requireOperator(op, ["=="], field: "edited")
            guard case .bool(let edited) = value else { throw ParseFailure(.malformed, "edited value must be a boolean") }
            return .edited(edited)
        case "virtualCopy":
            try requireOperator(op, ["=="], field: "virtualCopy")
            guard case .bool(let copy) = value else { throw ParseFailure(.malformed, "virtualCopy value must be a boolean") }
            return .virtualCopy(copy)
        case "availability":
            try requireOperator(op, ["in"], field: "availability")
            return .availability(try tokens(value, from: availabilities, context: "availability"))
        case "fileType":
            try requireOperator(op, ["in"], field: "fileType")
            return .fileType(try tokens(value, from: fileTypes, context: "fileType"))
        case "camera", "lens":
            try requireOperator(op, ["==", "in", "empty"], field: "camera or lens")
            switch op {
            case "==":
                guard case .string(let text) = value, isValidText(text) else { throw ParseFailure(.malformed, "name must be a text of 1...256 characters") }
                return .name(field: field, .equals(text))
            case "in":
                return .name(field: field, .anyOf(try texts(value, context: "name list")))
            default:
                guard case .bool(let empty) = value else { throw ParseFailure(.malformed, "empty value must be a boolean") }
                return .name(field: field, .empty(empty))
            }
        case "iso":
            try requireOperator(op, ["between"], field: "iso")
            let bounds = try pair(value, context: "iso")
            guard let lower = bounds.0.int64, let upper = bounds.1.int64, lower >= 0, upper <= maximumISO, lower <= upper else {
                throw ParseFailure(.malformed, "iso bounds must be integers 0...\(maximumISO) in order")
            }
            return .iso(lower: Int(lower), upper: Int(upper))
        case "focalLength":
            try requireOperator(op, ["between"], field: "focalLength")
            let bounds = try pair(value, context: "focalLength")
            let lower = bounds.0.value
            let upper = bounds.1.value
            guard lower.isFinite, upper.isFinite, lower >= 0, upper <= maximumFocalLength, lower <= upper else {
                throw ParseFailure(.malformed, "focalLength bounds must be numbers 0...100000 in order")
            }
            return .focalLength(lower: lower, upper: upper)
        case "captureTime":
            if op == "inLast" { throw ParseFailure(.unsupported, "captureTime inLast needs a newer build") }
            try requireOperator(op, ["between"], field: "captureTime")
            let bounds = try pair(value, context: "captureTime")
            guard let lower = bounds.0.int64, let upper = bounds.1.int64, lower >= minimumCaptureTime, upper <= maximumCaptureTime,
                  lower <= upper
            else { throw ParseFailure(.malformed, "captureTime bounds must be integer milliseconds in order") }
            return .captureTime(lower: lower, upper: upper)
        case "text":
            try requireOperator(op, textOperators, field: "text")
            guard case .object(let object) = value else { throw ParseFailure(.malformed, "text value must be an object") }
            try requireKeys(object, ["scope", "text"], context: "text value")
            guard case .string(let text) = object["text"], isValidText(text) else {
                throw ParseFailure(.malformed, "text must be 1...256 characters without control characters")
            }
            guard case .array(let elements) = object["scope"], !elements.isEmpty, elements.count <= maximumListCount else {
                throw ParseFailure(.malformed, "text scope must be a list of 1...\(maximumListCount) names")
            }
            var scope: [String] = []
            for element in elements {
                guard case .string(let name) = element else { throw ParseFailure(.malformed, "a text scope must be a string") }
                guard textScopes.contains(name) else { throw ParseFailure(.unsupported, "unknown text scope") }
                guard !scope.contains(name) else { throw ParseFailure(.malformed, "duplicate text scope") }
                scope.append(name)
            }
            return .text(op: op, text: text, scope: scope)
        case "keyword":
            try requireOperator(op, keywordListOperators.union(["empty", "notEmpty"]), field: "keyword")
            if op == "empty" || op == "notEmpty" {
                guard case .bool(let flag) = value else { throw ParseFailure(.malformed, "keyword empty value must be a boolean") }
                // The brief's `notEmpty` is the same question asked the other way round.
                guard op == "empty" || flag else { throw ParseFailure(.malformed, "keyword notEmpty value must be true") }
                return .keywordEmpty(op == "empty" ? flag : false)
            }
            guard case .array(let elements) = value, !elements.isEmpty, elements.count <= maximumListCount else {
                throw ParseFailure(.malformed, "keyword value must be a list of 1...\(maximumListCount) IDs")
            }
            var ids: [String] = []
            for element in elements {
                guard case .string(let id) = element, DescriptiveSetDecoder.isIdentifier(id) else {
                    throw ParseFailure(.malformed, "a keyword ID must be a lowercase UUID")
                }
                guard !ids.contains(id) else { throw ParseFailure(.malformed, "keyword list holds a duplicate") }
                ids.append(id)
            }
            return .keyword(op: op, ids: ids)
        default:
            if reservedFields.contains(field) { throw ParseFailure(.unsupported, "a rule field needs a newer build") }
            throw ParseFailure(.unsupported, "unknown rule field")
        }
    }

    // MARK: Helpers

    static func requireOperator(_ op: String, _ allowed: Set<String>, field: String) throws(ParseFailure) {
        guard allowed.contains(op) else { throw ParseFailure(.unsupported, "unknown operator for \(field)") }
    }

    static func requireKeys(_ object: StrictJSONObject, _ expected: Set<String>, context: String) throws(ParseFailure) {
        let keys = Set(object.keys)
        guard keys == expected else {
            let missing = expected.subtracting(keys).count
            let extra = keys.subtracting(expected).count
            throw ParseFailure(.malformed, "\(context) has \(missing) missing and \(extra) unknown keys")
        }
    }

    /// A list of 1…64 distinct tokens of `allowed`, in the order given.
    static func tokens(_ value: StrictJSONValue, from allowed: Set<String>, context: String) throws(ParseFailure) -> [String] {
        guard case .array(let elements) = value, !elements.isEmpty, elements.count <= maximumListCount else {
            throw ParseFailure(.malformed, "\(context) value must be a list of 1...\(maximumListCount) values")
        }
        var result: [String] = []
        for element in elements {
            guard case .string(let token) = element, allowed.contains(token) else {
                throw ParseFailure(.malformed, "\(context) list holds an unknown value")
            }
            guard !result.contains(token) else { throw ParseFailure(.malformed, "\(context) list holds a duplicate") }
            result.append(token)
        }
        return result
    }

    /// A list of 1…64 distinct texts, in the order given.
    static func texts(_ value: StrictJSONValue, context: String) throws(ParseFailure) -> [String] {
        guard case .array(let elements) = value, !elements.isEmpty, elements.count <= maximumListCount else {
            throw ParseFailure(.malformed, "\(context) must hold 1...\(maximumListCount) values")
        }
        var result: [String] = []
        for element in elements {
            guard case .string(let text) = element, isValidText(text) else {
                throw ParseFailure(.malformed, "\(context) holds an invalid text")
            }
            // String equality (canonical equivalence), so two spellings of one text are a duplicate.
            guard !result.contains(text) else { throw ParseFailure(.malformed, "\(context) holds a duplicate") }
            result.append(text)
        }
        return result
    }

    static func pair(_ value: StrictJSONValue, context: String) throws(ParseFailure) -> (StrictJSONNumber, StrictJSONNumber) {
        guard case .array(let elements) = value, elements.count == 2, case .number(let lower) = elements[0],
              case .number(let upper) = elements[1]
        else { throw ParseFailure(.malformed, "\(context) value must be a list of two numbers") }
        return (lower, upper)
    }

    /// 1…256 Unicode scalars, none of them a C0 control or DEL.
    public static func isValidText(_ text: String) -> Bool {
        var count = 0
        for scalar in text.unicodeScalars {
            count += 1
            if count > maximumTextScalars || scalar.value < 0x20 || scalar.value == 0x7F { return false }
        }
        return count >= 1
    }
}

/// Writes a parsed rule as its canonical bytes: object keys in byte order, no whitespace, lists
/// in the byte order of their values, whole numbers without a fraction. Equal rules have equal
/// bytes (and so one SHA-256). The decoder accepts any key and list order; this is the only
/// form the app writes.
public enum LibraryRuleWriter {
    public static func encode(_ rule: ParsedLibraryRule) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(256)
        appendGroup(rule, into: &out, version: true)
        return out
    }

    private static func appendGroup(_ group: ParsedLibraryRule, into out: inout [UInt8], version: Bool) {
        out += Array("{\"match\":".utf8)
        appendString(group.match, into: &out)
        out += Array(",\"rules\":[".utf8)
        var first = true
        for node in group.rules {
            if !first { out.append(UInt8(ascii: ",")) }
            first = false
            switch node {
            case .group(let nested):
                out += Array("{\"group\":".utf8)
                appendGroup(nested, into: &out, version: false)
                out.append(UInt8(ascii: "}"))
            case .condition(let condition):
                appendCondition(condition, into: &out)
            }
        }
        out.append(UInt8(ascii: "]"))
        if version { out += Array(",\"v\":1".utf8) }
        out.append(UInt8(ascii: "}"))
    }

    private static func appendHead(_ field: String, _ op: String, into out: inout [UInt8]) {
        out += Array("{\"field\":".utf8)
        appendString(field, into: &out)
        out += Array(",\"op\":".utf8)
        appendString(op, into: &out)
        out += Array(",\"value\":".utf8)
    }

    private static func appendCondition(_ condition: ParsedLibraryCondition, into out: inout [UInt8]) {
        switch condition {
        case .pick(let pick):
            appendHead("pick", "==", into: &out)
            appendString(pick, into: &out)
        case .rating(let op, let stars):
            appendHead("rating", op, into: &out)
            out += Array(String(stars).utf8)
        case .colorLabel(let labels):
            appendHead("colorLabel", "in", into: &out)
            appendStrings(labels, into: &out)
        case .edited(let edited):
            appendHead("edited", "==", into: &out)
            out += Array((edited ? "true" : "false").utf8)
        case .virtualCopy(let copy):
            appendHead("virtualCopy", "==", into: &out)
            out += Array((copy ? "true" : "false").utf8)
        case .availability(let values):
            appendHead("availability", "in", into: &out)
            appendStrings(values, into: &out)
        case .fileType(let types):
            appendHead("fileType", "in", into: &out)
            appendStrings(types, into: &out)
        case .name(let field, let name):
            switch name {
            case .equals(let text):
                appendHead(field, "==", into: &out)
                appendString(text, into: &out)
            case .anyOf(let texts):
                appendHead(field, "in", into: &out)
                appendStrings(texts, into: &out)
            case .empty(let empty):
                appendHead(field, "empty", into: &out)
                out += Array((empty ? "true" : "false").utf8)
            }
        case .iso(let lower, let upper):
            appendHead("iso", "between", into: &out)
            out += Array("[\(lower),\(upper)]".utf8)
        case .focalLength(let lower, let upper):
            appendHead("focalLength", "between", into: &out)
            out += Array("[\(number(lower)),\(number(upper))]".utf8)
        case .captureTime(let lower, let upper):
            appendHead("captureTime", "between", into: &out)
            out += Array("[\(lower),\(upper)]".utf8)
        case .text(let op, let text, let scope):
            appendHead("text", op, into: &out)
            out += Array("{\"scope\":".utf8)
            appendStrings(scope, into: &out)
            out += Array(",\"text\":".utf8)
            appendString(text, into: &out)
            out.append(UInt8(ascii: "}"))
        case .keyword(let op, let ids):
            appendHead("keyword", op, into: &out)
            appendStrings(ids, into: &out)
        case .keywordEmpty(let empty):
            appendHead("keyword", "empty", into: &out)
            out += Array((empty ? "true" : "false").utf8)
        }
        out.append(UInt8(ascii: "}"))
    }

    /// A whole number is written without a fraction ("35"), anything else as Swift's shortest
    /// round-trip text ("35.5"); the decoder bounds the value to finite 0…100,000.
    static func number(_ value: Double) -> String {
        if value == value.rounded(), value.magnitude < 1e15 { return String(Int64(value)) }
        return "\(value)"
    }

    private static func appendStrings(_ values: [String], into out: inout [UInt8]) {
        let sorted = values.sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }
        out.append(UInt8(ascii: "["))
        var first = true
        for value in sorted {
            if !first { out.append(UInt8(ascii: ",")) }
            first = false
            appendString(value, into: &out)
        }
        out.append(UInt8(ascii: "]"))
    }

    /// RFC 8259 string: only `"`, `\` and control characters are escaped; everything else is
    /// its UTF-8 bytes.
    static func appendString(_ text: String, into out: inout [UInt8]) {
        let digits = Array("0123456789abcdef".utf8)
        out.append(UInt8(ascii: "\""))
        for byte in text.utf8 {
            switch byte {
            case UInt8(ascii: "\""):
                out += [UInt8(ascii: "\\"), UInt8(ascii: "\"")]
            case UInt8(ascii: "\\"):
                out += [UInt8(ascii: "\\"), UInt8(ascii: "\\")]
            case 0x00...0x1F:
                out += Array("\\u00".utf8)
                out.append(digits[Int(byte >> 4)])
                out.append(digits[Int(byte & 0x0F)])
            default:
                out.append(byte)
            }
        }
        out.append(UInt8(ascii: "\""))
    }

    /// The same rule with every list in canonical order (what a decode of ``encode(_:)`` returns).
    public static func canonical(_ rule: ParsedLibraryRule) -> ParsedLibraryRule {
        func order(_ values: [String]) -> [String] {
            values.sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }
        }
        var rules: [ParsedLibraryRuleNode] = []
        for node in rule.rules {
            switch node {
            case .group(let nested):
                rules.append(.group(canonical(nested)))
            case .condition(let condition):
                switch condition {
                case .colorLabel(let values): rules.append(.condition(.colorLabel(order(values))))
                case .availability(let values): rules.append(.condition(.availability(order(values))))
                case .fileType(let values): rules.append(.condition(.fileType(order(values))))
                case .name(let field, .anyOf(let values)): rules.append(.condition(.name(field: field, .anyOf(order(values)))))
                case .text(let op, let text, let scope): rules.append(.condition(.text(op: op, text: text, scope: order(scope))))
                case .keyword(let op, let ids): rules.append(.condition(.keyword(op: op, ids: order(ids))))
                default: rules.append(.condition(condition))
                }
            }
        }
        return ParsedLibraryRule(match: rule.match, rules: rules)
    }
}
