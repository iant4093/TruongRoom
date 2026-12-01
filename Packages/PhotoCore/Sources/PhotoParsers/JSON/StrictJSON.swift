/// A strict RFC 8259 JSON parser for untrusted bytes (S05 brief section 4.4; document 30:
/// "Reject nonfinite numbers, duplicate JSON keys … before DB insertion"; document 26 GAP-26).
///
/// Unlike Foundation's decoders it:
/// - accepts only well-formed UTF-8 (no overlong forms, no encoded surrogates, nothing above
///   U+10FFFF) and no byte order mark;
/// - rejects duplicate object keys (compared byte for byte, as RFC 8259 and Python compare
///   code points), lone surrogate escapes, unescaped control characters, leading zeros,
///   `NaN`/`Infinity` tokens, numbers that overflow binary64, integers outside Int64 and any
///   byte after the value;
/// - enforces a size, nesting depth and value-count limit before work grows with the input.
///
/// It keeps member order and each number's exact text, so a caller can check the bytes it was
/// given rather than a re-encoding. Foundation only; it builds on Linux for libFuzzer.
public struct StrictJSONLimits: Sendable, Hashable {
    public var maximumBytes: Int
    public var maximumDepth: Int
    public var maximumValues: Int
    public var maximumNumberLength: Int

    public init(maximumBytes: Int = 1 << 20, maximumDepth: Int = 32, maximumValues: Int = 10_000, maximumNumberLength: Int = 64) {
        self.maximumBytes = maximumBytes
        self.maximumDepth = maximumDepth
        self.maximumValues = maximumValues
        self.maximumNumberLength = maximumNumberLength
    }

    /// Recipe v1 limits (document 30: ≤1 MiB; S05 brief: depth ≤32, ≤10,000 values).
    public static let recipe = StrictJSONLimits()
}

/// A finite JSON number with its exact source text.
public struct StrictJSONNumber: Sendable, Hashable {
    public let text: String
    public let value: Double
    /// No fraction and no exponent in the source text.
    public let isInteger: Bool

    /// The integer value when the text is an integer (always within Int64; the parser
    /// rejects larger integers).
    public var int64: Int64? { isInteger ? Int64(text) : nil }
}

/// An object's members in document order (keys are unique).
public struct StrictJSONObject: Sendable, Hashable {
    public struct Member: Sendable, Hashable {
        public let key: String
        public let value: StrictJSONValue
    }

    public let members: [Member]

    public subscript(key: String) -> StrictJSONValue? {
        let wanted = Array(key.utf8)
        return members.first { Array($0.key.utf8) == wanted }?.value
    }

    public var keys: [String] { members.map(\.key) }
}

public indirect enum StrictJSONValue: Sendable, Hashable {
    case null
    case bool(Bool)
    case number(StrictJSONNumber)
    case string(String)
    case array([StrictJSONValue])
    case object(StrictJSONObject)

    /// A short type name for diagnostics (never the value).
    public var typeName: String {
        switch self {
        case .null: "null"
        case .bool: "boolean"
        case .number: "number"
        case .string: "string"
        case .array: "array"
        case .object: "object"
        }
    }
}

public enum StrictJSON {
    /// Parses one complete JSON document.
    public static func parse(_ bytes: [UInt8], limits: StrictJSONLimits = .recipe) throws(ParseFailure) -> StrictJSONValue {
        guard bytes.count <= limits.maximumBytes else {
            throw ParseFailure(.limitExceeded, "input is \(bytes.count) bytes; at most \(limits.maximumBytes) allowed")
        }
        guard !bytes.isEmpty else { throw ParseFailure(.malformed, "empty input") }
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
            throw ParseFailure(.malformed, "byte order mark", offset: 0)
        }
        try UTF8Validation.validate(bytes)
        var parser = Parser(bytes: bytes, limits: limits)
        return try parser.parseDocument()
    }
}

/// Well-formed UTF-8 per Unicode table 3-7.
enum UTF8Validation {
    static func validate(_ bytes: [UInt8]) throws(ParseFailure) {
        var index = 0
        let count = bytes.count
        func continuation(_ offset: Int, _ range: ClosedRange<UInt8> = 0x80...0xBF) -> Bool {
            index + offset < count && range.contains(bytes[index + offset])
        }
        while index < count {
            let lead = bytes[index]
            let length: Int
            switch lead {
            case 0x00...0x7F:
                length = 1
            case 0xC2...0xDF:
                guard continuation(1) else { throw ParseFailure(.malformed, "invalid UTF-8", offset: index) }
                length = 2
            case 0xE0:
                guard continuation(1, 0xA0...0xBF), continuation(2) else { throw ParseFailure(.malformed, "invalid UTF-8", offset: index) }
                length = 3
            case 0xE1...0xEC, 0xEE...0xEF:
                guard continuation(1), continuation(2) else { throw ParseFailure(.malformed, "invalid UTF-8", offset: index) }
                length = 3
            case 0xED:
                guard continuation(1, 0x80...0x9F), continuation(2) else { throw ParseFailure(.malformed, "invalid UTF-8 (surrogate)", offset: index) }
                length = 3
            case 0xF0:
                guard continuation(1, 0x90...0xBF), continuation(2), continuation(3) else { throw ParseFailure(.malformed, "invalid UTF-8", offset: index) }
                length = 4
            case 0xF1...0xF3:
                guard continuation(1), continuation(2), continuation(3) else { throw ParseFailure(.malformed, "invalid UTF-8", offset: index) }
                length = 4
            case 0xF4:
                guard continuation(1, 0x80...0x8F), continuation(2), continuation(3) else { throw ParseFailure(.malformed, "invalid UTF-8", offset: index) }
                length = 4
            default:
                throw ParseFailure(.malformed, "invalid UTF-8 lead byte", offset: index)
            }
            index += length
        }
    }
}

private struct Parser {
    let bytes: [UInt8]
    let limits: StrictJSONLimits
    var index = 0
    var depth = 0
    var values = 0

    init(bytes: [UInt8], limits: StrictJSONLimits) {
        self.bytes = bytes
        self.limits = limits
    }

    private static let quote = UInt8(ascii: "\"")
    private static let backslash = UInt8(ascii: "\\")

    var peek: UInt8? { index < bytes.count ? bytes[index] : nil }

    mutating func skipWhitespace() {
        while let byte = peek, byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D {
            index += 1
        }
    }

    mutating func parseDocument() throws(ParseFailure) -> StrictJSONValue {
        skipWhitespace()
        let value = try parseValue()
        skipWhitespace()
        guard index == bytes.count else {
            throw ParseFailure(.malformed, "trailing bytes after the JSON value", offset: index)
        }
        return value
    }

    mutating func parseValue() throws(ParseFailure) -> StrictJSONValue {
        values += 1
        guard values <= limits.maximumValues else {
            throw ParseFailure(.limitExceeded, "more than \(limits.maximumValues) values", offset: index)
        }
        guard let byte = peek else { throw ParseFailure(.malformed, "unexpected end of input", offset: index) }
        switch byte {
        case UInt8(ascii: "{"):
            return try parseObject()
        case UInt8(ascii: "["):
            return try parseArray()
        case Self.quote:
            return .string(try parseString())
        case UInt8(ascii: "t"):
            try expectLiteral("true")
            return .bool(true)
        case UInt8(ascii: "f"):
            try expectLiteral("false")
            return .bool(false)
        case UInt8(ascii: "n"):
            try expectLiteral("null")
            return .null
        case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"):
            return .number(try parseNumber())
        default:
            throw ParseFailure(.malformed, "unexpected byte", offset: index)
        }
    }

    mutating func expectLiteral(_ literal: StaticString) throws(ParseFailure) {
        let start = index
        let expected = literal.withUTF8Buffer { Array($0) }
        guard index + expected.count <= bytes.count, Array(bytes[index..<(index + expected.count)]) == expected else {
            throw ParseFailure(.malformed, "invalid literal", offset: start)
        }
        index += expected.count
    }

    mutating func enter() throws(ParseFailure) {
        depth += 1
        guard depth <= limits.maximumDepth else {
            throw ParseFailure(.limitExceeded, "nesting deeper than \(limits.maximumDepth)", offset: index)
        }
    }

    mutating func parseObject() throws(ParseFailure) -> StrictJSONValue {
        try enter()
        index += 1
        var members: [StrictJSONObject.Member] = []
        var seen = Set<[UInt8]>()
        skipWhitespace()
        if peek == UInt8(ascii: "}") {
            index += 1
            depth -= 1
            return .object(StrictJSONObject(members: []))
        }
        while true {
            skipWhitespace()
            guard peek == Self.quote else { throw ParseFailure(.malformed, "object key must be a string", offset: index) }
            let keyOffset = index
            let key = try parseString()
            guard seen.insert(Array(key.utf8)).inserted else {
                throw ParseFailure(.malformed, "duplicate object key", offset: keyOffset)
            }
            skipWhitespace()
            guard peek == UInt8(ascii: ":") else { throw ParseFailure(.malformed, "expected ':' after an object key", offset: index) }
            index += 1
            skipWhitespace()
            let value = try parseValue()
            members.append(StrictJSONObject.Member(key: key, value: value))
            skipWhitespace()
            guard let next = peek else { throw ParseFailure(.malformed, "unterminated object", offset: index) }
            if next == UInt8(ascii: ",") {
                index += 1
                continue
            }
            if next == UInt8(ascii: "}") {
                index += 1
                break
            }
            throw ParseFailure(.malformed, "expected ',' or '}' in an object", offset: index)
        }
        depth -= 1
        return .object(StrictJSONObject(members: members))
    }

    mutating func parseArray() throws(ParseFailure) -> StrictJSONValue {
        try enter()
        index += 1
        var elements: [StrictJSONValue] = []
        skipWhitespace()
        if peek == UInt8(ascii: "]") {
            index += 1
            depth -= 1
            return .array([])
        }
        while true {
            skipWhitespace()
            elements.append(try parseValue())
            skipWhitespace()
            guard let next = peek else { throw ParseFailure(.malformed, "unterminated array", offset: index) }
            if next == UInt8(ascii: ",") {
                index += 1
                continue
            }
            if next == UInt8(ascii: "]") {
                index += 1
                break
            }
            throw ParseFailure(.malformed, "expected ',' or ']' in an array", offset: index)
        }
        depth -= 1
        return .array(elements)
    }

    mutating func parseString() throws(ParseFailure) -> String {
        let start = index
        index += 1
        var scalars = String.UnicodeScalarView()
        while true {
            guard index < bytes.count else { throw ParseFailure(.malformed, "unterminated string", offset: start) }
            let byte = bytes[index]
            if byte == Self.quote {
                index += 1
                return String(scalars)
            }
            if byte == Self.backslash {
                scalars.append(try parseEscape())
                continue
            }
            if byte < 0x20 {
                throw ParseFailure(.malformed, "unescaped control character in a string", offset: index)
            }
            if byte < 0x80 {
                scalars.append(Unicode.Scalar(byte))
                index += 1
                continue
            }
            // Multi-byte sequence; the whole input was validated as UTF-8 beforehand.
            let value: UInt32
            let length: Int
            switch byte {
            case 0xC2...0xDF:
                value = UInt32(byte & 0x1F) << 6 | UInt32(bytes[index + 1] & 0x3F)
                length = 2
            case 0xE0...0xEF:
                value = UInt32(byte & 0x0F) << 12 | UInt32(bytes[index + 1] & 0x3F) << 6 | UInt32(bytes[index + 2] & 0x3F)
                length = 3
            default:
                value = UInt32(byte & 0x07) << 18 | UInt32(bytes[index + 1] & 0x3F) << 12
                    | UInt32(bytes[index + 2] & 0x3F) << 6 | UInt32(bytes[index + 3] & 0x3F)
                length = 4
            }
            guard let scalar = Unicode.Scalar(value) else { throw ParseFailure(.malformed, "invalid code point", offset: index) }
            scalars.append(scalar)
            index += length
        }
    }

    mutating func parseEscape() throws(ParseFailure) -> Unicode.Scalar {
        let start = index
        guard index + 1 < bytes.count else { throw ParseFailure(.malformed, "unterminated escape", offset: start) }
        let code = bytes[index + 1]
        index += 2
        switch code {
        case Self.quote: return "\""
        case Self.backslash: return "\\"
        case UInt8(ascii: "/"): return "/"
        case UInt8(ascii: "b"): return "\u{08}"
        case UInt8(ascii: "f"): return "\u{0C}"
        case UInt8(ascii: "n"): return "\n"
        case UInt8(ascii: "r"): return "\r"
        case UInt8(ascii: "t"): return "\t"
        case UInt8(ascii: "u"):
            let unit = try hex4()
            switch unit {
            case 0xD800...0xDBFF:
                guard index + 1 < bytes.count, bytes[index] == Self.backslash, bytes[index + 1] == UInt8(ascii: "u") else {
                    throw ParseFailure(.malformed, "lone high surrogate escape", offset: start)
                }
                index += 2
                let low = try hex4()
                guard (0xDC00...0xDFFF).contains(low) else {
                    throw ParseFailure(.malformed, "high surrogate not followed by a low surrogate", offset: start)
                }
                let value = 0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00)
                guard let scalar = Unicode.Scalar(value) else { throw ParseFailure(.malformed, "invalid surrogate pair", offset: start) }
                return scalar
            case 0xDC00...0xDFFF:
                throw ParseFailure(.malformed, "lone low surrogate escape", offset: start)
            default:
                guard let scalar = Unicode.Scalar(unit) else { throw ParseFailure(.malformed, "invalid escape", offset: start) }
                return scalar
            }
        default:
            throw ParseFailure(.malformed, "invalid escape character", offset: start)
        }
    }

    mutating func hex4() throws(ParseFailure) -> UInt32 {
        guard index + 4 <= bytes.count else { throw ParseFailure(.malformed, "truncated \\u escape", offset: index) }
        var value: UInt32 = 0
        for offset in 0..<4 {
            let byte = bytes[index + offset]
            let digit: UInt32
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): digit = UInt32(byte - UInt8(ascii: "0"))
            case UInt8(ascii: "a")...UInt8(ascii: "f"): digit = UInt32(byte - UInt8(ascii: "a") + 10)
            case UInt8(ascii: "A")...UInt8(ascii: "F"): digit = UInt32(byte - UInt8(ascii: "A") + 10)
            default: throw ParseFailure(.malformed, "invalid hex digit in \\u escape", offset: index + offset)
            }
            value = value << 4 | digit
        }
        index += 4
        return value
    }

    static func isDigit(_ byte: UInt8?) -> Bool {
        guard let byte else { return false }
        return byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")
    }

    mutating func parseNumber() throws(ParseFailure) -> StrictJSONNumber {
        let start = index
        var isInteger = true
        if peek == UInt8(ascii: "-") { index += 1 }
        guard Self.isDigit(peek) else { throw ParseFailure(.malformed, "a number needs a digit", offset: index) }
        if peek == UInt8(ascii: "0") {
            index += 1
            if Self.isDigit(peek) { throw ParseFailure(.malformed, "leading zero in a number", offset: start) }
        } else {
            while Self.isDigit(peek) { index += 1 }
        }
        if peek == UInt8(ascii: ".") {
            isInteger = false
            index += 1
            guard Self.isDigit(peek) else { throw ParseFailure(.malformed, "a fraction needs a digit", offset: index) }
            while Self.isDigit(peek) { index += 1 }
        }
        if peek == UInt8(ascii: "e") || peek == UInt8(ascii: "E") {
            isInteger = false
            index += 1
            if peek == UInt8(ascii: "+") || peek == UInt8(ascii: "-") { index += 1 }
            guard Self.isDigit(peek) else { throw ParseFailure(.malformed, "an exponent needs a digit", offset: index) }
            while Self.isDigit(peek) { index += 1 }
        }
        guard index - start <= limits.maximumNumberLength else {
            throw ParseFailure(.limitExceeded, "number longer than \(limits.maximumNumberLength) characters", offset: start)
        }
        let text = String(decoding: bytes[start..<index], as: UTF8.self)
        guard let value = Double(text), value.isFinite else {
            throw ParseFailure(.limitExceeded, "number is not a finite binary64 value", offset: start)
        }
        if isInteger, Int64(text) == nil {
            throw ParseFailure(.limitExceeded, "integer outside the 64-bit range", offset: start)
        }
        return StrictJSONNumber(text: text, value: value, isInteger: isInteger)
    }
}
