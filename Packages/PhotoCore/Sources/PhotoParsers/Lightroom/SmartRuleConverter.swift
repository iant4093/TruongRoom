/// Converts a Lightroom smart-collection rule table into TruongRoom's Library rule tree, format 1
/// (S23b; S23 brief section 3 "Smart rules"; the S19 rule model). Portable: the output is the
/// rule decoder's own parsed tree (``ParsedLibraryRule``), so PhotoParsers needs no project
/// module; the catalog encodes and validates it with the strict codec before it is stored.
///
/// Observed form (Q12): `s = { { criteria = "rating", operation = ">=", value = 3, }, combine =
/// "intersect", }`; a nested group is an item without `criteria` that holds items of its own.
/// `combine` intersect/union/exclude → match all/any/none (missing → all).
///
/// **Never broadened.** A rule this build cannot express exactly (a relative date, a criterion
/// we have no field for, an operator with other semantics) makes the *whole* conversion
/// ``LightroomSmartRuleConversion/Outcome/unsupported``: dropping one criterion of an
/// "intersect" group would match more photos than Lightroom does. The caller then stores a rule
/// that matches nothing and reports the collection (S23 brief section 3: "non-evaluable and
/// reported").
///
/// Every mapping below is **structural and unverified** (ADR-049.5): it follows the criterion
/// names and operators observed in the Q12 catalogs (rating `>=`, labelColor `==`, captureTime
/// `inLast`, touchTime `inLast`, fileFormat `==`, keywords `empty`) and recalled Lightroom
/// behavior. `labelColor` 1 = red is observed once; 2…5 (yellow, green, blue, purple) are
/// recalled. Text operators of Lightroom match words; ours match substrings: `any`/`all`/
/// `noneOf` become groups of `contains` per word (structural).
public struct LightroomSmartRuleConversion: Sendable, Hashable {
    public enum Outcome: String, Sendable, Hashable {
        /// Every criterion has an exact counterpart; ``rule`` holds the tree.
        case converted
        /// At least one criterion (or the shape) cannot be expressed; ``rule`` is nil.
        case unsupported
    }

    public let outcome: Outcome
    public let rule: ParsedLibraryRule?
    /// `criteria operation` of every item that was not expressible (bounded, first seen first),
    /// or a fixed shape reason (`tooComplex`, `noRules`, `unreadableItem`).
    public let unsupportedItems: [String]
    /// Rules (criteria items) read, at any depth.
    public let ruleCount: Int

    public init(outcome: Outcome, rule: ParsedLibraryRule?, unsupportedItems: [String], ruleCount: Int) {
        self.outcome = outcome
        self.rule = rule
        self.unsupportedItems = unsupportedItems
        self.ruleCount = ruleCount
    }
}

public enum LightroomSmartRuleConverter {
    /// At most this many unsupported items are listed (the rest are counted only).
    public static let maximumListedItems = 32
    /// A listed item is cut to this many bytes.
    public static let maximumItemBytes = 64
    /// The label slots of `labelColor` values 1…5 (1 observed; 2…5 recalled, unverified).
    public static let labelColorSlots = ["red", "yellow", "green", "blue", "purple"]
    /// Lightroom `fileFormat` values with an exact file-type counterpart.
    public static let fileFormats: [String: String] = ["RAW": "RAW", "DNG": "DNG", "JPG": "JPEG", "JPEG": "JPEG", "TIFF": "TIFF", "PNG": "PNG",
                                                        "HEIC": "HEIF", "HEIF": "HEIF"]

    /// Parses (bounded, ``LuaTableLimits/catalog``) and converts. A parse failure is thrown: the
    /// caller reports the collection as unreadable.
    public static func convert(_ bytes: [UInt8], limits: LuaTableLimits = .catalog) throws(ParseFailure) -> LightroomSmartRuleConversion {
        let document = try LuaTableParser.parse(bytes, limits: limits)
        guard document.name == LightroomDevelopSettings.documentName else {
            throw ParseFailure(.malformed, "unexpected top-level name", offset: 0)
        }
        return convert(document.table)
    }

    /// Converts the top-level rule table (its items and `combine`).
    public static func convert(_ table: LuaTable) -> LightroomSmartRuleConversion {
        var state = State()
        let root = state.group(table)
        if state.ruleCount == 0, state.unsupported.isEmpty {
            state.note("noRules")
        }
        if state.unsupported.isEmpty, let root {
            let candidate = LibraryRuleWriter.canonical(root)
            if depth(candidate) <= LibraryRuleDecoder.maximumDepth, nodeCount(candidate) <= LibraryRuleDecoder.maximumNodes {
                return LightroomSmartRuleConversion(outcome: .converted, rule: candidate, unsupportedItems: [], ruleCount: state.ruleCount)
            }
            state.note("tooComplex")
        }
        return LightroomSmartRuleConversion(outcome: .unsupported, rule: nil, unsupportedItems: state.unsupported, ruleCount: state.ruleCount)
    }

    /// The rule that matches no photo (`any` of nothing): what an unsupported or unreadable
    /// Lightroom rule is stored as, so the collection is never broadened.
    public static let matchesNothing = ParsedLibraryRule(match: "any", rules: [])

    // MARK: Bounds

    static func depth(_ rule: ParsedLibraryRule) -> Int {
        var deepest = 0
        for node in rule.rules {
            if case .group(let nested) = node { deepest = max(deepest, depth(nested)) }
        }
        return deepest + 1
    }

    static func nodeCount(_ rule: ParsedLibraryRule) -> Int {
        var count = 0
        for node in rule.rules {
            count += 1
            if case .group(let nested) = node { count += nodeCount(nested) }
        }
        return count
    }

    // MARK: The walk

    struct State {
        var ruleCount = 0
        var unsupported: [String] = []
        var unsupportedTotal = 0

        mutating func note(_ item: String) {
            unsupportedTotal += 1
            guard unsupported.count < LightroomSmartRuleConverter.maximumListedItems else { return }
            var bytes = Array(item.utf8)
            if bytes.count > LightroomSmartRuleConverter.maximumItemBytes { bytes = Array(bytes.prefix(LightroomSmartRuleConverter.maximumItemBytes)) }
            let text = String(decoding: bytes, as: UTF8.self)
            if !unsupported.contains(text) { unsupported.append(text) }
        }

        /// One group (the parser bounds the depth to 32, so the recursion is bounded too).
        mutating func group(_ table: LuaTable) -> ParsedLibraryRule? {
            let match: String
            switch table["combine"] {
            case nil, .some(.nil): match = "all"
            case .some(.string("intersect")): match = "all"
            case .some(.string("union")): match = "any"
            case .some(.string("exclude")): match = "none"
            default:
                note("combine")
                return nil
            }
            var nodes: [ParsedLibraryRuleNode] = []
            for item in table.array {
                guard let entry = item.tableValue else {
                    note("unreadableItem")
                    continue
                }
                if entry["criteria"] != nil {
                    ruleCount += 1
                    if let node = condition(entry) { nodes.append(node) }
                } else if !entry.array.isEmpty {
                    if let nested = group(entry) { nodes.append(.group(nested)) }
                } else {
                    note("unreadableItem")
                }
            }
            return ParsedLibraryRule(match: match, rules: nodes)
        }

        /// One `{criteria, operation, value[, value2]}` item, or nil (noted) when it has no exact
        /// counterpart.
        mutating func condition(_ entry: LuaTable) -> ParsedLibraryRuleNode? {
            guard let criteria = entry["criteria"]?.stringValue, let operation = entry["operation"]?.stringValue else {
                note("unreadableItem")
                return nil
            }
            let converted = LightroomSmartRuleConverter.node(criteria: criteria, operation: operation, value: entry["value"], value2: entry["value2"])
            if converted == nil { note(criteria + " " + operation) }
            return converted
        }
    }

    // MARK: One criterion

    /// The exact counterpart of one Lightroom criterion, or nil.
    static func node(criteria: String, operation: String, value: LuaValue?, value2: LuaValue?) -> ParsedLibraryRuleNode? {
        switch criteria {
        case "rating": return rating(operation, value)
        case "pick": return pick(operation, value)
        case "labelColor": return labelColor(operation, value)
        case "keywords": return text(operation, value, scope: "keywords", keywordEmpty: true)
        case "filename": return text(operation, value, scope: "filename", keywordEmpty: false)
        case "title": return text(operation, value, scope: "title", keywordEmpty: false)
        case "caption": return text(operation, value, scope: "caption", keywordEmpty: false)
        case "camera": return name(operation, value, field: "camera", scope: "camera")
        case "lens": return name(operation, value, field: "lens", scope: "lens")
        case "isoSpeedRating": return iso(operation, value, value2)
        case "focalLength": return focalLength(operation, value, value2)
        case "fileFormat": return fileFormat(operation, value)
        case "captureTime": return captureTime(operation, value, value2)
        default: return nil
        }
    }

    static func integer(_ value: LuaValue?) -> Int? {
        guard let number = value?.numberValue, number.value.isFinite, number.value == number.value.rounded(), abs(number.value) < 1e15 else {
            return nil
        }
        return Int(number.value)
    }

    static func not(_ node: ParsedLibraryRuleNode) -> ParsedLibraryRuleNode {
        .group(ParsedLibraryRule(match: "none", rules: [node]))
    }

    static func rating(_ operation: String, _ value: LuaValue?) -> ParsedLibraryRuleNode? {
        guard let stars = integer(value), (0...5).contains(stars) else { return nil }
        func make(_ op: String, _ count: Int) -> ParsedLibraryRuleNode? {
            (0...5).contains(count) ? .condition(.rating(op: op, stars: count)) : nil
        }
        switch operation {
        case "==": return make("==", stars)
        case ">=": return make(">=", stars)
        case "<=": return make("<=", stars)
        case ">": return make(">=", stars + 1)
        case "<": return make("<=", stars - 1)
        case "!=": return make("==", stars).map(not)
        default: return nil
        }
    }

    static func pick(_ operation: String, _ value: LuaValue?) -> ParsedLibraryRuleNode? {
        let name: String
        switch integer(value) {
        case 1: name = "picked"
        case 0: name = "unflagged"
        case -1: name = "rejected"
        default: return nil
        }
        switch operation {
        case "==": return .condition(.pick(name))
        case "!=": return not(.condition(.pick(name)))
        default: return nil
        }
    }

    static func labelColor(_ operation: String, _ value: LuaValue?) -> ParsedLibraryRuleNode? {
        let slot: String
        if let number = integer(value) {
            switch number {
            case 0: slot = "none"
            case 1...5: slot = labelColorSlots[number - 1]
            default: return nil
            }
        } else if let text = value?.stringValue?.lowercased(), text == "none" || labelColorSlots.contains(text) {
            slot = text
        } else {
            return nil
        }
        switch operation {
        case "==": return .condition(.colorLabel([slot]))
        case "!=": return not(.condition(.colorLabel([slot])))
        default: return nil
        }
    }

    /// The words of a text criterion: split on white space, each a valid rule text, 1…64 words.
    static func words(_ value: LuaValue?) -> [String]? {
        guard let text = value?.stringValue else { return nil }
        let parts = text.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" }).map(String.init)
        guard !parts.isEmpty, parts.count <= LibraryRuleDecoder.maximumListCount, parts.allSatisfy(LibraryRuleDecoder.isValidText) else { return nil }
        return parts
    }

    static func text(_ operation: String, _ value: LuaValue?, scope: String, keywordEmpty: Bool) -> ParsedLibraryRuleNode? {
        if keywordEmpty {
            if operation == "empty" { return .condition(.keywordEmpty(true)) }
            if operation == "notEmpty" { return .condition(.keywordEmpty(false)) }
        }
        let match: String
        switch operation {
        case "any": match = "any"
        case "all": match = "all"
        case "noneOf": match = "none"
        case "beginsWith":
            guard let text = value?.stringValue, LibraryRuleDecoder.isValidText(text) else { return nil }
            return .condition(.text(op: "startsWith", text: text, scope: [scope]))
        default:
            return nil
        }
        guard let words = words(value) else { return nil }
        let conditions = words.map { ParsedLibraryRuleNode.condition(.text(op: "contains", text: $0, scope: [scope])) }
        if conditions.count == 1, match != "none" { return conditions[0] }
        return .group(ParsedLibraryRule(match: match, rules: conditions))
    }

    static func name(_ operation: String, _ value: LuaValue?, field: String, scope: String) -> ParsedLibraryRuleNode? {
        switch operation {
        case "empty": return .condition(.name(field: field, .empty(true)))
        case "notEmpty": return .condition(.name(field: field, .empty(false)))
        case "==", "!=":
            guard let text = value?.stringValue, LibraryRuleDecoder.isValidText(text) else { return nil }
            let equal = ParsedLibraryRuleNode.condition(.name(field: field, .equals(text)))
            return operation == "==" ? equal : not(equal)
        default:
            return text(operation, value, scope: scope, keywordEmpty: false)
        }
    }

    static func iso(_ operation: String, _ value: LuaValue?, _ value2: LuaValue?) -> ParsedLibraryRuleNode? {
        let maximum = Int(LibraryRuleDecoder.maximumISO)
        guard let first = integer(value), (0...maximum).contains(first) else { return nil }
        func make(_ lower: Int, _ upper: Int) -> ParsedLibraryRuleNode? {
            lower >= 0 && upper <= maximum && lower <= upper ? .condition(.iso(lower: lower, upper: upper)) : nil
        }
        switch operation {
        case "==": return make(first, first)
        case ">=": return make(first, maximum)
        case "<=": return make(0, first)
        case ">": return make(first + 1, maximum)
        case "<": return make(0, first - 1)
        case "!=": return make(first, first).map(not)
        case "in":
            guard let second = integer(value2) else { return nil }
            return make(min(first, second), max(first, second))
        default: return nil
        }
    }

    static func focalLength(_ operation: String, _ value: LuaValue?, _ value2: LuaValue?) -> ParsedLibraryRuleNode? {
        let maximum = LibraryRuleDecoder.maximumFocalLength
        guard let first = value?.numberValue?.value, first.isFinite, first >= 0, first <= maximum else { return nil }
        func make(_ lower: Double, _ upper: Double) -> ParsedLibraryRuleNode? {
            lower >= 0 && upper <= maximum && lower <= upper ? .condition(.focalLength(lower: lower, upper: upper)) : nil
        }
        switch operation {
        case "==": return make(first, first)
        case ">=": return make(first, maximum)
        case "<=": return make(0, first)
        case "!=": return make(first, first).map(not)
        case "in":
            guard let second = value2?.numberValue?.value, second.isFinite else { return nil }
            return make(min(first, second), max(first, second))
        default: return nil   // `>` and `<` are exclusive bounds of a real number: no exact counterpart.
        }
    }

    static func fileFormat(_ operation: String, _ value: LuaValue?) -> ParsedLibraryRuleNode? {
        guard let text = value?.stringValue, let type = fileFormats[text.uppercased()] else { return nil }
        let condition = ParsedLibraryRuleNode.condition(.fileType([type]))
        switch operation {
        case "==": return condition
        case "!=": return not(condition)
        default: return nil
        }
    }

    /// Capture dates: whole calendar days in floating local time (S03 C-9). Relative ranges
    /// (`inLast`, `today`, …) depend on the day the rule runs and have no counterpart.
    static func captureTime(_ operation: String, _ value: LuaValue?, _ value2: LuaValue?) -> ParsedLibraryRuleNode? {
        let lowest = LibraryRuleDecoder.minimumCaptureTime
        let highest = LibraryRuleDecoder.maximumCaptureTime
        guard let day = value?.stringValue.flatMap(LightroomDates.dayStart) else { return nil }
        let dayEnd = day + LightroomDates.millisecondsPerDay - 1
        func make(_ lower: Int64, _ upper: Int64) -> ParsedLibraryRuleNode? {
            lower >= lowest && upper <= highest && lower <= upper ? .condition(.captureTime(lower: lower, upper: upper)) : nil
        }
        switch operation {
        case "==": return make(day, dayEnd)
        case ">=": return make(day, highest)
        case "<=": return make(lowest, dayEnd)
        case ">": return make(dayEnd + 1, highest)
        case "<": return make(lowest, day - 1)
        case "!=": return make(day, dayEnd).map(not)
        case "in":
            guard let second = value2?.stringValue.flatMap(LightroomDates.dayStart) else { return nil }
            return make(min(day, second), max(day, second) + LightroomDates.millisecondsPerDay - 1)
        default: return nil
        }
    }
}

/// Lightroom date and time texts as floating-local milliseconds (S03 C-9: the wall-clock time,
/// with any offset ignored). Pure arithmetic; no calendar or time-zone database.
public enum LightroomDates {
    public static let millisecondsPerDay: Int64 = 86_400_000

    /// `YYYY-MM-DD` (optionally followed by `T…` or a space and a time, ignored here) → the
    /// start of that day, or nil.
    public static func dayStart(_ text: String) -> Int64? {
        let bytes = Array(text.utf8)
        guard bytes.count >= 10, bytes.count <= 64, bytes[4] == UInt8(ascii: "-"), bytes[7] == UInt8(ascii: "-") else { return nil }
        guard let year = digits(bytes[0..<4]), let month = digits(bytes[5..<7]), let day = digits(bytes[8..<10]) else { return nil }
        if bytes.count > 10, bytes[10] != UInt8(ascii: "T"), bytes[10] != UInt8(ascii: " ") { return nil }
        guard let days = daysFromCivil(year: year, month: month, day: day) else { return nil }
        return days * millisecondsPerDay
    }

    /// `YYYY-MM-DDTHH:MM[:SS[.fff…]]` with an optional `Z` or `±HH:MM` suffix (ignored: floating
    /// local time) → milliseconds, or nil. A date alone is its day's start.
    public static func floatingMilliseconds(_ text: String) -> Int64? {
        let bytes = Array(text.utf8)
        guard let day = dayStart(text) else { return nil }
        guard bytes.count > 10 else { return day }
        var index = 11
        func two() -> Int? {
            guard index + 2 <= bytes.count, let value = digits(bytes[index..<(index + 2)]) else { return nil }
            index += 2
            return value
        }
        guard let hour = two(), hour <= 23, index < bytes.count, bytes[index] == UInt8(ascii: ":") else { return nil }
        index += 1
        guard let minute = two(), minute <= 59 else { return nil }
        var second = 0
        var millisecond = 0
        if index < bytes.count, bytes[index] == UInt8(ascii: ":") {
            index += 1
            guard let value = two(), value <= 60 else { return nil }
            second = min(value, 59)
            if index < bytes.count, bytes[index] == UInt8(ascii: ".") {
                index += 1
                var scale = 100
                var read = 0
                while index < bytes.count, bytes[index] >= 0x30, bytes[index] <= 0x39 {
                    if read < 3 { millisecond += Int(bytes[index] - 0x30) * scale; scale /= 10 }
                    read += 1
                    index += 1
                }
                guard read >= 1, read <= 9 else { return nil }
            }
        }
        // The rest must be empty, `Z`, or a `±HH:MM` / `±HHMM` offset.
        let rest = bytes[index...]
        if !rest.isEmpty {
            let valid = rest.elementsEqual([UInt8(ascii: "Z")])
                || ((rest.first == UInt8(ascii: "+") || rest.first == UInt8(ascii: "-")) && (rest.count == 6 || rest.count == 5)
                    && rest.dropFirst().allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || $0 == UInt8(ascii: ":") })
            guard valid else { return nil }
        }
        return day + Int64(hour) * 3_600_000 + Int64(minute) * 60_000 + Int64(second) * 1000 + Int64(millisecond)
    }

    static func digits(_ slice: ArraySlice<UInt8>) -> Int? {
        var value = 0
        for byte in slice {
            guard byte >= 0x30, byte <= 0x39 else { return nil }
            value = value * 10 + Int(byte - 0x30)
        }
        return value
    }

    /// Days since 1970-01-01 of a proleptic Gregorian date in 0001…9999 (Howard Hinnant's
    /// days-from-civil), or nil for an impossible date.
    static func daysFromCivil(year: Int, month: Int, day: Int) -> Int64? {
        guard (1...9999).contains(year), (1...12).contains(month), day >= 1 else { return nil }
        let leap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
        let lengths = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard day <= lengths[month - 1] else { return nil }
        let y = Int64(month <= 2 ? year - 1 : year)
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let m = Int64(month)
        let doy = (153 * (m > 2 ? m - 3 : m + 9) + 2) / 5 + Int64(day) - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }
}
