/// A strict, bounded parser of Lua 5.1 **table constructors as data** (S23a; Q12 parser
/// specification; document 05: "tables, strings with escapes, numbers, booleans, nil; max depth
/// 32, max 8 MiB, no code execution"). Lightroom Classic stores develop settings, history steps,
/// snapshots, smart-collection rules and image properties in this form.
///
/// It never executes, evaluates or loads Lua. The accepted grammar is:
///
///     document = ws [ name ws "=" ws ] table ws EOF
///     table    = "{" ws [ field { ws sep ws field } [ ws sep ] ] ws "}"
///     sep      = "," | ";"
///     field    = "[" ws key ws "]" ws "=" ws value | name ws "=" ws value | value
///     key      = string | integral number (|n| ≤ 2^53)
///     value    = table | string | number | "true" | "false" | "nil"
///     string   = double- or single-quoted, with the Lua 5.1 escapes
///                \a \b \f \n \r \t \v \\ \" \' \<newline> \ddd (ddd ≤ 255)
///     number   = [ "-" ] ( digits [ "." { digit } ] | "." digits ) [ ("e"|"E") ["+"|"-"] digits ]
///     ws       = space, tab, CR, LF, form feed, vertical tab
///
/// Everything else is rejected with a typed ``ParseFailure`` whose reason is a fixed phrase and
/// whose offset is a byte position; a reason never contains input text:
/// - `unsupported`: comments, long brackets, `return`, any identifier value other than
///   true/false/nil (calls, `function`, `math.huge`, `nan`), hexadecimal numbers, escapes outside
///   the Lua 5.1 set (`\x`, `\z`, `\u{…}`), non-integral numeric keys, integers beyond 2^53;
/// - `malformed`: operators and concatenation, unary plus, `\ddd` above 255, a raw newline in a
///   string, a byte order mark, a decoded string that is not UTF-8, duplicate keys (including an
///   implicit index colliding with an explicit `[n]`), a number that overflows binary64, reserved
///   words as keys, bytes after the table, empty input;
/// - `limitExceeded`: any ``LuaTableLimits`` bound.
///
/// Deliberately stricter than Lua where Lightroom has no reason to emit the form: a reserved
/// word is never accepted as the top-level name, and whitespace after a unary minus is rejected.
/// Foundation-free; it builds on Linux for libFuzzer (document 26).
public enum LuaTableParser {
    /// Parses one complete document.
    public static func parse(_ bytes: [UInt8], limits: LuaTableLimits = .catalog) throws(ParseFailure) -> LuaDocument {
        guard bytes.count <= limits.maximumBytes else {
            throw ParseFailure(.limitExceeded, "input is \(bytes.count) bytes; at most \(limits.maximumBytes) allowed")
        }
        guard !bytes.isEmpty else { throw ParseFailure(.malformed, "empty input") }
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
            throw ParseFailure(.malformed, "byte order mark", offset: 0)
        }
        var parser = Parser(bytes: bytes, limits: limits)
        return try parser.parseDocument()
    }
}

private enum Byte {
    static let quote = UInt8(ascii: "\"")
    static let apostrophe = UInt8(ascii: "'")
    static let backslash = UInt8(ascii: "\\")
    static let openBrace = UInt8(ascii: "{")
    static let closeBrace = UInt8(ascii: "}")
    static let openBracket = UInt8(ascii: "[")
    static let closeBracket = UInt8(ascii: "]")
    static let equals = UInt8(ascii: "=")
    static let comma = UInt8(ascii: ",")
    static let semicolon = UInt8(ascii: ";")
    static let minus = UInt8(ascii: "-")
    static let plus = UInt8(ascii: "+")
    static let dot = UInt8(ascii: ".")
    static let zero = UInt8(ascii: "0")
    static let nine = UInt8(ascii: "9")
    static let lineFeed: UInt8 = 0x0A
    static let carriageReturn: UInt8 = 0x0D

    static func isDigit(_ byte: UInt8) -> Bool { byte >= zero && byte <= nine }

    static func isNameStart(_ byte: UInt8) -> Bool {
        (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z")) || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
            || byte == UInt8(ascii: "_")
    }

    static func isNameCharacter(_ byte: UInt8) -> Bool { isNameStart(byte) || isDigit(byte) }

    /// Space, tab, LF, vertical tab, form feed, CR.
    static func isWhitespace(_ byte: UInt8) -> Bool { byte == 0x20 || (byte >= 0x09 && byte <= 0x0D) }

    static func startsNumber(_ byte: UInt8) -> Bool { isDigit(byte) || byte == minus || byte == plus || byte == dot }
}

/// A key as the parser compares it: byte for byte for strings (Lua compares strings by bytes;
/// Swift's `String ==` would treat canonically equivalent spellings as one key).
private enum SeenKey: Hashable {
    case bytes([UInt8])
    case integer(Int64)
}

private struct Parser {
    let bytes: [UInt8]
    let limits: LuaTableLimits
    var index = 0
    var values = 0

    /// 2^53: the largest magnitude at which every integer is exact in binary64.
    static let exactIntegerLimit: Int64 = 1 << 53

    static let reservedWords: Set<[UInt8]> = Set([
        "and", "break", "do", "else", "elseif", "end", "false", "for", "function", "if", "in", "local", "nil", "not", "or",
        "repeat", "return", "then", "true", "until", "while",
    ].map { Array($0.utf8) })

    static let literalTrue = Array("true".utf8)
    static let literalFalse = Array("false".utf8)
    static let literalNil = Array("nil".utf8)
    static let literalReturn = Array("return".utf8)

    init(bytes: [UInt8], limits: LuaTableLimits) {
        self.bytes = bytes
        self.limits = limits
    }

    var peek: UInt8? { index < bytes.count ? bytes[index] : nil }

    func byte(at position: Int) -> UInt8? { position < bytes.count ? bytes[position] : nil }

    /// Skips whitespace. A comment (`--`) is rejected here, wherever whitespace may appear.
    mutating func skipWhitespace() throws(ParseFailure) {
        while index < bytes.count {
            let current = bytes[index]
            if Byte.isWhitespace(current) {
                index += 1
            } else if current == Byte.minus, byte(at: index + 1) == Byte.minus {
                throw ParseFailure(.unsupported, "comment", offset: index)
            } else {
                return
            }
        }
    }

    mutating func countValue() throws(ParseFailure) {
        values += 1
        guard values <= limits.maximumValues else {
            throw ParseFailure(.limitExceeded, "more than \(limits.maximumValues) values", offset: index)
        }
    }

    mutating func parseDocument() throws(ParseFailure) -> LuaDocument {
        try skipWhitespace()
        var name: String?
        if let first = peek, Byte.isNameStart(first) {
            let start = index
            let nameBytes = try parseName()
            if nameBytes == Self.literalReturn {
                throw ParseFailure(.unsupported, "return statement", offset: start)
            }
            try skipWhitespace()
            guard peek == Byte.equals else { throw ParseFailure(.malformed, "expected =", offset: index) }
            guard !Self.reservedWords.contains(nameBytes) else {
                throw ParseFailure(.malformed, "reserved word as key", offset: start)
            }
            index += 1
            try skipWhitespace()
            name = String(decoding: nameBytes, as: UTF8.self)
        }
        guard peek == Byte.openBrace else { throw ParseFailure(.malformed, "expected table", offset: index) }
        try countValue()
        let table = try parseTable(depth: 1)
        try skipWhitespace()
        guard index == bytes.count else { throw ParseFailure(.malformed, "bytes after table", offset: index) }
        return LuaDocument(name: name, table: table)
    }

    /// An identifier at `index` (the caller checked its first byte).
    mutating func parseName() throws(ParseFailure) -> [UInt8] {
        let start = index
        while index < bytes.count, Byte.isNameCharacter(bytes[index]) { index += 1 }
        guard index - start <= limits.maximumNameLength else {
            throw ParseFailure(.limitExceeded, "name longer than \(limits.maximumNameLength) bytes", offset: start)
        }
        return Array(bytes[start..<index])
    }

    /// `bytes[index]` is `{`.
    mutating func parseTable(depth: Int) throws(ParseFailure) -> LuaTable {
        guard depth <= limits.maximumDepth else {
            throw ParseFailure(.limitExceeded, "nesting deeper than \(limits.maximumDepth)", offset: index)
        }
        index += 1
        var array: [LuaValue] = []
        var fields: [LuaTable.Field] = []
        var seen = Set<SeenKey>()
        while true {
            try skipWhitespace()
            guard let current = peek else { throw ParseFailure(.malformed, "unterminated table", offset: index) }
            if current == Byte.closeBrace {
                index += 1
                break
            }
            let start = index
            var key: (key: LuaKey, identity: SeenKey)?
            if current == Byte.openBracket, !isLongBracket(at: index) {
                key = try parseBracketedKey(start: start)
            } else if Byte.isNameStart(current) {
                // `name =` is a keyed field; a bare name is a positional true/false/nil (or an
                // unsupported identifier, rejected by parseValue).
                let nameBytes = try parseName()
                try skipWhitespace()
                if peek == Byte.equals, byte(at: index + 1) != Byte.equals {
                    guard !Self.reservedWords.contains(nameBytes) else {
                        throw ParseFailure(.malformed, "reserved word as key", offset: start)
                    }
                    index += 1
                    key = (key: LuaKey.name(String(decoding: nameBytes, as: UTF8.self)), identity: SeenKey.bytes(nameBytes))
                } else {
                    index = start
                }
            }
            let value = try parseValue(depth: depth)
            if let key {
                guard seen.insert(key.identity).inserted else { throw ParseFailure(.malformed, "duplicate key", offset: start) }
                fields.append(LuaTable.Field(key: key.key, value: value))
            } else {
                array.append(value)
                guard seen.insert(.integer(Int64(array.count))).inserted else {
                    throw ParseFailure(.malformed, "duplicate key", offset: start)
                }
            }
            try skipWhitespace()
            guard let next = peek else { throw ParseFailure(.malformed, "unterminated table", offset: index) }
            if next == Byte.comma || next == Byte.semicolon {
                index += 1
                continue
            }
            if next == Byte.closeBrace { continue }
            throw ParseFailure(.malformed, "expected , ; or }", offset: index)
        }
        return LuaTable(array: array, fields: fields)
    }

    /// `[[` or `[=` starts a Lua long bracket, which is rejected as a value.
    func isLongBracket(at position: Int) -> Bool {
        guard let next = byte(at: position + 1) else { return false }
        return next == Byte.openBracket || next == Byte.equals
    }

    /// `[ key ] =` with `bytes[index]` at `[`; leaves `index` after the `=`.
    mutating func parseBracketedKey(start: Int) throws(ParseFailure) -> (key: LuaKey, identity: SeenKey) {
        index += 1
        try skipWhitespace()
        guard let first = peek else { throw ParseFailure(.malformed, "bad bracketed key", offset: start) }
        let key: (key: LuaKey, identity: SeenKey)
        if first == Byte.quote || first == Byte.apostrophe {
            let string = try parseString()
            key = (key: LuaKey.name(string.text), identity: SeenKey.bytes(string.bytes))
        } else if Byte.startsNumber(first) {
            let number = try parseNumber()
            let integer: Int64
            if let exact = number.int64 {
                integer = exact
            } else {
                // `[1.0]` and `[1e2]` are integral in Lua; `[1.5]` is not a supported key.
                let limit = Double(Self.exactIntegerLimit)
                guard number.value == number.value.rounded(.towardZero), abs(number.value) <= limit else {
                    throw ParseFailure(.unsupported, "non-integer numeric key", offset: start)
                }
                integer = Int64(number.value)
            }
            key = (key: LuaKey.integer(integer), identity: SeenKey.integer(integer))
        } else {
            throw ParseFailure(.malformed, "bad bracketed key", offset: start)
        }
        try skipWhitespace()
        guard peek == Byte.closeBracket else { throw ParseFailure(.malformed, "expected ]", offset: index) }
        index += 1
        try skipWhitespace()
        guard peek == Byte.equals else { throw ParseFailure(.malformed, "expected =", offset: index) }
        index += 1
        return key
    }

    mutating func parseValue(depth: Int) throws(ParseFailure) -> LuaValue {
        try skipWhitespace()
        guard let current = peek else { throw ParseFailure(.malformed, "unexpected end of input", offset: index) }
        try countValue()
        if current == Byte.openBrace {
            return .table(try parseTable(depth: depth + 1))
        }
        if current == Byte.quote || current == Byte.apostrophe {
            return .string(try parseString().text)
        }
        if current == Byte.openBracket, isLongBracket(at: index) {
            throw ParseFailure(.unsupported, "long string", offset: index)
        }
        if Byte.startsNumber(current) {
            return .number(try parseNumber())
        }
        if Byte.isNameStart(current) {
            let start = index
            let word = try parseName()
            if word == Self.literalTrue { return .bool(true) }
            if word == Self.literalFalse { return .bool(false) }
            if word == Self.literalNil { return .nil }
            throw ParseFailure(.unsupported, "expression or identifier value", offset: start)
        }
        throw ParseFailure(.malformed, "unexpected byte", offset: index)
    }

    /// A quoted string at `index`. Returns the decoded bytes too, for byte-wise key comparison.
    mutating func parseString() throws(ParseFailure) -> (text: String, bytes: [UInt8]) {
        let start = index
        let delimiter = bytes[index]
        index += 1
        var decoded: [UInt8] = []
        while true {
            guard index < bytes.count else { throw ParseFailure(.malformed, "unterminated string", offset: start) }
            let current = bytes[index]
            if current == delimiter {
                index += 1
                break
            }
            if current == Byte.lineFeed || current == Byte.carriageReturn {
                throw ParseFailure(.malformed, "newline in string", offset: index)
            }
            if current == Byte.backslash {
                decoded.append(try parseEscape())
            } else {
                decoded.append(current)
                index += 1
            }
            guard decoded.count <= limits.maximumStringBytes else {
                throw ParseFailure(.limitExceeded, "string longer than \(limits.maximumStringBytes) bytes", offset: start)
            }
        }
        do {
            try UTF8Validation.validate(decoded)
        } catch {
            throw ParseFailure(.malformed, "string is not UTF-8", offset: start)
        }
        return (String(decoding: decoded, as: UTF8.self), decoded)
    }

    /// One escape with `bytes[index]` at the backslash; returns the decoded byte.
    mutating func parseEscape() throws(ParseFailure) -> UInt8 {
        let start = index
        index += 1
        guard index < bytes.count else { throw ParseFailure(.malformed, "unterminated escape", offset: start) }
        let code = bytes[index]
        switch code {
        case UInt8(ascii: "a"): index += 1; return 0x07
        case UInt8(ascii: "b"): index += 1; return 0x08
        case UInt8(ascii: "f"): index += 1; return 0x0C
        case UInt8(ascii: "n"): index += 1; return 0x0A
        case UInt8(ascii: "r"): index += 1; return 0x0D
        case UInt8(ascii: "t"): index += 1; return 0x09
        case UInt8(ascii: "v"): index += 1; return 0x0B
        case Byte.backslash, Byte.quote, Byte.apostrophe: index += 1; return code
        case Byte.lineFeed:
            // The Lua 5.1 `%q` form: a backslash followed by a real newline (LF, CR, CRLF or
            // LFCR) decodes to LF.
            index += 1
            if peek == Byte.carriageReturn { index += 1 }
            return Byte.lineFeed
        case Byte.carriageReturn:
            index += 1
            if peek == Byte.lineFeed { index += 1 }
            return Byte.lineFeed
        case Byte.zero...Byte.nine:
            var value = 0
            var digits = 0
            while digits < 3, let digit = peek, Byte.isDigit(digit) {
                value = value * 10 + Int(digit - Byte.zero)
                index += 1
                digits += 1
            }
            guard value <= 255 else { throw ParseFailure(.malformed, "decimal escape above 255", offset: start) }
            return UInt8(value)
        default:
            throw ParseFailure(.unsupported, "escape outside Lua 5.1 set", offset: start)
        }
    }

    /// A number token at `index` (its first byte is a digit, `-`, `+` or `.`).
    mutating func parseNumber() throws(ParseFailure) -> LuaNumber {
        let start = index
        var cursor = index
        if bytes[cursor] == Byte.plus { throw ParseFailure(.malformed, "unary plus", offset: start) }
        let negative = bytes[cursor] == Byte.minus
        if negative { cursor += 1 }
        if byte(at: cursor) == Byte.zero, let marker = byte(at: cursor + 1), marker == UInt8(ascii: "x") || marker == UInt8(ascii: "X") {
            throw ParseFailure(.unsupported, "hexadecimal number", offset: start)
        }
        let integerStart = cursor
        while let digit = byte(at: cursor), Byte.isDigit(digit) { cursor += 1 }
        let integerEnd = cursor
        var fractionRange: Range<Int>?
        if byte(at: cursor) == Byte.dot {
            cursor += 1
            let fractionStart = cursor
            while let digit = byte(at: cursor), Byte.isDigit(digit) { cursor += 1 }
            fractionRange = fractionStart..<cursor
        }
        guard (integerEnd - integerStart) + (fractionRange?.count ?? 0) > 0 else {
            throw ParseFailure(.malformed, "bad number", offset: start)
        }
        var exponentRange: Range<Int>?
        if let marker = byte(at: cursor), marker == UInt8(ascii: "e") || marker == UInt8(ascii: "E") {
            cursor += 1
            let exponentStart = cursor
            if let sign = byte(at: cursor), sign == Byte.plus || sign == Byte.minus { cursor += 1 }
            let digitsStart = cursor
            while let digit = byte(at: cursor), Byte.isDigit(digit) { cursor += 1 }
            guard cursor > digitsStart else { throw ParseFailure(.malformed, "bad exponent", offset: start) }
            exponentRange = exponentStart..<cursor
        }
        if let following = byte(at: cursor), Byte.isNameCharacter(following) || following == Byte.dot {
            throw ParseFailure(.malformed, "bad number", offset: start)
        }
        guard cursor - start <= limits.maximumNumberLength else {
            throw ParseFailure(.limitExceeded, "number longer than \(limits.maximumNumberLength) bytes", offset: start)
        }
        index = cursor
        let text = String(decoding: bytes[start..<cursor], as: UTF8.self)
        if fractionRange == nil, exponentRange == nil {
            guard let exact = Int64(text), exact >= -Self.exactIntegerLimit, exact <= Self.exactIntegerLimit else {
                throw ParseFailure(.unsupported, "integer beyond 2^53", offset: start)
            }
            return LuaNumber(text: text, value: Double(exact), isInteger: true)
        }
        // A canonical spelling for the conversion: `.5` → `0.5`, `5.` → `5.0`.
        var canonical = negative ? "-" : ""
        canonical += integerEnd > integerStart ? String(decoding: bytes[integerStart..<integerEnd], as: UTF8.self) : "0"
        if let fractionRange {
            canonical += "."
            canonical += fractionRange.isEmpty ? "0" : String(decoding: bytes[fractionRange], as: UTF8.self)
        }
        if let exponentRange {
            canonical += "e"
            canonical += String(decoding: bytes[exponentRange], as: UTF8.self)
        }
        guard let value = Double(canonical), value.isFinite else {
            throw ParseFailure(.malformed, "number overflows binary64", offset: start)
        }
        return LuaNumber(text: text, value: value, isInteger: false)
    }
}
