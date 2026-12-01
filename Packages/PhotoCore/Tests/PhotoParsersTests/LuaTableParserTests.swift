import Foundation
import PhotoParsers
import Testing

/// S23a: the strict Lua-table data parser (Q12 parser specification; document 05). Every seed's
/// expected outcome, every rejected form with its fixed reason phrase, every limit at and over
/// its bound, the data model, and the round-trip property over generated tables.
@Suite("LuaTableParser")
struct LuaTableParserTests {
    static let seedFolder = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Tests/Fixtures/fuzz-seeds/lua", directoryHint: .isDirectory)

    static func failure(_ text: String, limits: LuaTableLimits = .catalog) -> ParseFailure? {
        failure(Array(text.utf8), limits: limits)
    }

    static func failure(_ bytes: [UInt8], limits: LuaTableLimits = .catalog) -> ParseFailure? {
        do {
            _ = try LuaTableParser.parse(bytes, limits: limits)
            return nil
        } catch {
            return (error as Any) as? ParseFailure
        }
    }

    static func parse(_ text: String) throws -> LuaDocument {
        try LuaTableParser.parse(Array(text.utf8))
    }

    // MARK: Seeds

    @Test("All 50 committed seeds end in their expect.json outcome")
    func seeds() throws {
        let data = try Data(contentsOf: Self.seedFolder.appending(path: "expect.json"))
        let expectations = try #require(try JSONSerialization.jsonObject(with: data) as? [String: [String: Any]])
        #expect(expectations.count == 50)
        var outcomes: [String: Int] = [:]
        for (name, entry) in expectations.sorted(by: { $0.key < $1.key }) {
            let bytes = [UInt8](try Data(contentsOf: Self.seedFolder.appending(path: name)))
            #expect(bytes.count == entry["bytes"] as? Int, "\(name): size")
            let outcome = Self.failure(bytes)?.kind.rawValue ?? "ok"
            #expect(outcome == entry["expect"] as? String, "\(name): \(outcome)")
            outcomes[outcome, default: 0] += 1
        }
        #expect(outcomes["ok"] == 20, "\(outcomes)")
    }

    // MARK: Accepted forms and the data model

    @Test("Names, bracketed keys, positional items, mixed tables, both separators and a trailing separator")
    func structure() throws {
        let document = try Self.parse("s = {\n\t{ criteria = \"rating\", operation = \">=\", value = 3, },\n\tcombine = \"intersect\";\n\t[\"x-default\"] = true,\n\t[7] = nil,\n}\n")
        #expect(document.name == "s")
        #expect(document.table.array.count == 1)
        #expect(document.table.fields.map(\.key) == [.name("combine"), .name("x-default"), .integer(7)])
        #expect(document.table["combine"] == .string("intersect"))
        #expect(document.table["x-default"] == .bool(true))
        #expect(document.table[index: 7] == LuaValue.nil, "nil is kept so the key is visible")
        let rule = try #require(document.table[index: 1]?.tableValue)
        #expect(rule["value"]?.numberValue?.int64 == 3)
        #expect(rule["missing"] == nil)
        #expect(document.table[index: 2] == nil)

        let bare = try Self.parse("{ 1, 2, 3; 4, }")
        #expect(bare.name == nil)
        #expect(bare.table.array.count == 4 && bare.table.fields.isEmpty)
        #expect(try Self.parse("properties = {\n}\n").name == "properties")
        #expect(try Self.parse(" \t\r\n\u{0B}\u{0C}s={a=1}\n").table["a"]?.numberValue?.value == 1)
        #expect(try Self.parse("s = { LensBlur = {  }, }").table["LensBlur"]?.tableValue?.isEmpty == true)
        // `["a"]` and `a` are one key; `["1"]` and `[1]` are two.
        #expect(try Self.parse("s = { [\"1\"] = \"text\", [1] = \"number\" }").table.fields.count == 2)
        #expect(try Self.parse("s = { true, false, nil }").table.array == [.bool(true), .bool(false), .nil])
    }

    @Test("Strings: both quotes, every Lua 5.1 escape, backslash-newline in all four forms, UTF-8")
    func strings() throws {
        let escapes = try Self.parse("s = { a = \"\\a\\b\\f\\n\\r\\t\\v\\\\\\\"\\'\", b = \"\\065\\066\\0670\\0\", c = 'q\"q' }")
        #expect(escapes.table["a"]?.stringValue == "\u{07}\u{08}\u{0C}\n\r\t\u{0B}\\\"'")
        #expect(escapes.table["b"]?.stringValue == "AB\u{43}0\u{00}", "\\ddd takes at most three digits")
        #expect(escapes.table["c"]?.stringValue == "q\"q")
        for newline in ["\n", "\r", "\r\n", "\n\r"] {
            let document = try Self.parse("s = { a = \"line\\\(newline)next\" }")
            #expect(document.table["a"]?.stringValue == "line\nnext", "backslash + \(Array(newline.utf8)) decodes to LF")
        }
        let unicode = try Self.parse("s = { Copyright = \"\u{00A9} \u{65E5}\u{672C} \u{1F4F7}\" }")
        #expect(unicode.table["Copyright"]?.stringValue == "\u{00A9} \u{65E5}\u{672C} \u{1F4F7}")
        #expect(Self.failure("s = { a = \"\\255\" }")?.reason == "string is not UTF-8", "a lone 0xFF byte is not UTF-8")
        #expect(try Self.parse("s = { a = \"\\195\\169\" }").table["a"]?.stringValue == "\u{00E9}", "decimal escapes may spell UTF-8")
    }

    @Test("Numbers keep their source text; integers are exact up to 2^53")
    func numbers() throws {
        let document = try Self.parse("s = { 0, -0, 1.5, -1.5, .5, 5., 1e10, 1E-10, -2.5e+3, 1.2e-05, 9007199254740992, -9007199254740992, 007 }")
        let numbers = document.table.array.compactMap(\.numberValue)
        #expect(numbers.map(\.text) == ["0", "-0", "1.5", "-1.5", ".5", "5.", "1e10", "1E-10", "-2.5e+3", "1.2e-05", "9007199254740992", "-9007199254740992", "007"])
        #expect(numbers.map(\.value) == [0, 0, 1.5, -1.5, 0.5, 5, 1e10, 1e-10, -2500, 1.2e-05, 9_007_199_254_740_992, -9_007_199_254_740_992, 7])
        #expect(numbers.map(\.isInteger) == [true, true, false, false, false, false, false, false, false, false, true, true, true])
        #expect(numbers[10].int64 == 1 << 53)
        #expect(numbers[2].int64 == nil)
        // Integral non-integer tokens are accepted as keys, as in Lua (1.0 and 1e2 are 1 and 100).
        #expect(try Self.parse("s = { [1.0] = \"a\", [1e2] = \"b\", [-3] = \"c\" }").table.fields.map(\.key) == [.integer(1), .integer(100), .integer(-3)])
    }

    // MARK: Rejections

    @Test("Each rejected form has its typed kind and fixed reason", arguments: [
        ("", "malformed: empty input"),
        ("\u{FEFF}s = { }", "malformed: byte order mark"),
        ("s = 1", "malformed: expected table"),
        ("x", "malformed: expected ="),
        ("s { }", "malformed: expected ="),
        ("local s = { }", "malformed: expected ="),
        ("nil = { }", "malformed: reserved word as key"),
        ("s = { a = 1, ", "malformed: unterminated table"),
        ("s = { a = 1", "malformed: unterminated table"),
        ("s = { a = 1 b = 2 }", "malformed: expected , ; or }"),
        ("s = { a = 1,, b = 2 }", "malformed: unexpected byte"),
        ("s = { a = \"x\" .. \"y\" }", "malformed: expected , ; or }"),
        ("s = { a = ", "malformed: unexpected end of input"),
        ("s = { a = \"x }", "malformed: unterminated string"),
        ("s = { a = \"x\ny\" }", "malformed: newline in string"),
        ("s = { a = \"x\\", "malformed: unterminated escape"),
        ("s = { a = \"\\256\" }", "malformed: decimal escape above 255"),
        ("s = { a = \"\\x41\" }", "unsupported: escape outside Lua 5.1 set"),
        ("s = { a = \"\\z\" }", "unsupported: escape outside Lua 5.1 set"),
        ("s = { a = \"\\u{41}\" }", "unsupported: escape outside Lua 5.1 set"),
        ("s = { a = +1 }", "malformed: unary plus"),
        ("s = { a = - 1 }", "malformed: bad number"),
        ("s = { a = 1.2.3 }", "malformed: bad number"),
        ("s = { a = 12abc }", "malformed: bad number"),
        ("s = { a = . }", "malformed: bad number"),
        ("s = { a = 1e }", "malformed: bad exponent"),
        ("s = { a = 1e+ }", "malformed: bad exponent"),
        ("s = { a = 0x10 }", "unsupported: hexadecimal number"),
        ("s = { a = -0X1 }", "unsupported: hexadecimal number"),
        ("s = { 9007199254740993 }", "unsupported: integer beyond 2^53"),
        ("s = { -9007199254740993 }", "unsupported: integer beyond 2^53"),
        ("s = { 99999999999999999999999999 }", "unsupported: integer beyond 2^53"),
        ("s = { a = 1e999 }", "malformed: number overflows binary64"),
        ("s = { [1.5] = 1 }", "unsupported: non-integer numeric key"),
        ("s = { [1e300] = 1 }", "unsupported: non-integer numeric key"),
        ("s = { [true] = 1 }", "malformed: bad bracketed key"),
        ("s = { [", "malformed: bad bracketed key"),
        ("s = { [1 = 2 }", "malformed: expected ]"),
        ("s = { [1] 2 }", "malformed: expected ="),
        ("s = { a = 1, a = 2 }", "malformed: duplicate key"),
        ("s = { a = 1, [\"a\"] = 2 }", "malformed: duplicate key"),
        ("s = { 10, [1] = 20 }", "malformed: duplicate key"),
        ("s = { [2] = 20, 10, 30 }", "malformed: duplicate key"),
        ("s = { [1] = 1, [1.0] = 2 }", "malformed: duplicate key"),
        ("s = { end = 1 }", "malformed: reserved word as key"),
        ("s = { -- c\n a = 1 }", "unsupported: comment"),
        ("-- c\ns = { }", "unsupported: comment"),
        ("s = { } -- c", "unsupported: comment"),
        ("s = { a = [[x]] }", "unsupported: long string"),
        ("s = { a = [==[x]==] }", "unsupported: long string"),
        ("return { a = 1 }", "unsupported: return statement"),
        ("s = { a = function() end }", "unsupported: expression or identifier value"),
        ("s = { a = os.execute(\"x\") }", "unsupported: expression or identifier value"),
        ("s = { a = math.huge }", "unsupported: expression or identifier value"),
        ("s = { a = nan }", "unsupported: expression or identifier value"),
        ("s = { a = b }", "unsupported: expression or identifier value"),
        ("s = { a == 1 }", "unsupported: expression or identifier value"),
        ("s = { } x", "malformed: bytes after table"),
        ("s = { } { }", "malformed: bytes after table"),
        ("s = { a = # }", "malformed: unexpected byte"),
        ("s = { a = [1] }", "malformed: unexpected byte"),
    ])
    func rejection(_ text: String, _ expected: String) {
        let failure = Self.failure(text)
        #expect(failure.map { "\($0.kind.rawValue): \($0.reason)" } == expected)
        #expect(failure?.offset != nil || text.isEmpty, "an offset accompanies every positional failure")
    }

    @Test("Invalid UTF-8 inside a string is rejected; a reason never contains input text")
    func utf8AndReasons() {
        #expect(Self.failure([UInt8]("s = { a = \"".utf8) + [0xC3, 0x28] + [UInt8]("\" }".utf8))?.reason == "string is not UTF-8")
        #expect(Self.failure([UInt8]("s = { a = \"".utf8) + [0xED, 0xA0, 0x80] + [UInt8]("\" }".utf8))?.kind == .malformed, "encoded surrogate")
        // Raw non-UTF-8 bytes outside strings are never copied into a reason.
        let secret = "SECRETVALUE"
        for text in ["s = { \(secret) }", "s = { a = \"\(secret)", "s = { \(secret) = = }", "\(secret)"] {
            let failure = Self.failure(text)
            #expect(failure != nil)
            #expect(failure?.description.contains(secret) == false)
        }
    }

    // MARK: Limits

    @Test("Every limit is accepted at its bound and rejected one past it")
    func limits() {
        let small = LuaTableLimits(maximumBytes: 64, maximumDepth: 3, maximumValues: 5, maximumStringBytes: 4, maximumNumberLength: 6, maximumNameLength: 5)
        // Bytes: exactly 64 is accepted; 65 is refused before any parsing.
        let padded = "s = { }" + String(repeating: " ", count: 57)
        #expect(padded.utf8.count == 64 && Self.failure(padded, limits: small) == nil)
        #expect(Self.failure(padded + " ", limits: small)?.kind == .limitExceeded)
        #expect(Self.failure(padded + " ", limits: small)?.reason == "input is 65 bytes; at most 64 allowed")
        // Depth: the top-level table is depth 1.
        #expect(Self.failure("s = {{{}}}", limits: small) == nil)
        #expect(Self.failure("s = {{{{}}}}", limits: small)?.reason == "nesting deeper than 3")
        #expect(Self.failure("s = " + String(repeating: "{ ", count: 32) + String(repeating: "}", count: 32)) == nil)
        #expect(Self.failure("s = " + String(repeating: "{ ", count: 33) + String(repeating: "}", count: 33))?.kind == .limitExceeded)
        // Values: the top-level table counts as one; keys do not count.
        #expect(Self.failure("s = { 1, 2, 3, a = 4 }", limits: small) == nil)
        #expect(Self.failure("s = { 1, 2, 3, 4, 5 }", limits: small)?.reason == "more than 5 values")
        // Strings (decoded bytes), numbers and names.
        #expect(Self.failure("s = { \"abcd\" }", limits: small) == nil)
        #expect(Self.failure("s = { \"abcde\" }", limits: small)?.reason == "string longer than 4 bytes")
        #expect(Self.failure("s = { \"\\065\\066\\067\\068\\069\" }", limits: small)?.kind == .limitExceeded, "escapes count as decoded bytes")
        #expect(Self.failure("s = { [\"abcde\"] = 1 }", limits: small)?.kind == .limitExceeded, "string keys are bounded too")
        #expect(Self.failure("s = { 123456 }", limits: small) == nil)
        #expect(Self.failure("s = { 1234567 }", limits: small)?.reason == "number longer than 6 bytes")
        #expect(Self.failure("s = { abcde = 1 }", limits: small) == nil)
        #expect(Self.failure("s = { abcdef = 1 }", limits: small)?.reason == "name longer than 5 bytes")
        #expect(Self.failure("abcdef = { }", limits: small)?.kind == .limitExceeded)
        // The catalog defaults (Q12 specification section 5).
        #expect(LuaTableLimits.catalog == LuaTableLimits(maximumBytes: 8_388_608, maximumDepth: 32, maximumValues: 1_000_000, maximumStringBytes: 1_048_576, maximumNumberLength: 64, maximumNameLength: 256))
    }

    @Test("A table with many values stays within the value limit and never recurses per item")
    func wideTable() throws {
        let items = (0..<50_000).map { "\($0)" }.joined(separator: ", ")
        let document = try LuaTableParser.parse(Array("s = { \(items) }".utf8))
        #expect(document.table.array.count == 50_000)
        var limited = LuaTableLimits.catalog
        limited.maximumValues = 50_000
        #expect(Self.failure("s = { \(items) }", limits: limited)?.kind == .limitExceeded, "50,000 items plus the table itself")
    }

    // MARK: Round trip

    /// A Lightroom-style serializer (`key = value,` one per line, `{  }` for an empty table,
    /// `%q`-style strings, `%.6g`-style numbers); test-only, the app never writes Lua.
    static func serialize(_ value: LuaValue, depth: Int = 1) -> String {
        switch value {
        case .nil: return "nil"
        case .bool(let flag): return flag ? "true" : "false"
        case .number(let number): return number.text
        case .string(let text):
            var out = "\""
            for scalar in text.unicodeScalars {
                switch scalar {
                case "\"": out += "\\\""
                case "\\": out += "\\\\"
                case "\n": out += "\\\n"
                case "\r": out += "\\r"
                case "\0": out += "\\000"
                default: out.unicodeScalars.append(scalar)
                }
            }
            return out + "\""
        case .table(let table):
            if table.isEmpty { return "{  }" }
            let indent = String(repeating: "\t", count: depth)
            var out = "{\n"
            for item in table.array { out += "\(indent)\(serialize(item, depth: depth + 1)),\n" }
            for field in table.fields {
                let key: String
                switch field.key {
                case .name(let name): key = isIdentifier(name) ? name : "[\(serialize(.string(name)))]"
                case .integer(let index): key = "[\(index)]"
                }
                out += "\(indent)\(key) = \(serialize(field.value, depth: depth + 1)),\n"
            }
            return out + String(repeating: "\t", count: depth - 1) + "}"
        }
    }

    static let reserved: Set<String> = ["and", "break", "do", "else", "elseif", "end", "false", "for", "function", "if", "in", "local", "nil", "not", "or", "repeat", "return", "then", "true", "until", "while"]

    static func isIdentifier(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, first.isASCII, first == "_" || first.properties.isAlphabetic else { return false }
        return name.unicodeScalars.allSatisfy { $0.isASCII && ($0 == "_" || $0.properties.isAlphabetic || (Unicode.Scalar("0")...Unicode.Scalar("9")).contains($0)) } && !reserved.contains(name)
    }

    static let names = ["Exposure2012", "Contrast2012", "What", "CorrectionMasks", "x-default", "MaskSubType", "a", "_b", "Key With Space", "end", "caf\u{00E9}", "1st"]
    static let texts = ["", "As Shot", "Mask/Image", "quote \" backslash \\ newline \n return \r nul \0 end", "\u{00A9} \u{65E5}\u{672C}", "tab\tseparated", "'single'"]

    static func randomNumber(_ rng: inout SplitMix64) -> LuaNumber {
        switch rng.next() % 4 {
        case 0:
            let value = Int64(rng.next() % 2_000_001) - 1_000_000
            return LuaNumber(text: "\(value)", value: Double(value), isInteger: true)
        case 1:
            let value = Int64(rng.next() % (1 << 53))
            return LuaNumber(text: "\(value)", value: Double(value), isInteger: true)
        case 2:
            // Six fraction digits, as `%.6g` writes crop and local-correction values.
            let thousandths = Int64(rng.next() % 2_000_000) - 1_000_000
            let text = String(format: "%.6f", Double(thousandths) / 1_000_000)
            return LuaNumber(text: text, value: Double(text)!, isInteger: false)
        default:
            let text = ["1.2e-05", "-2.5e-05", "1e+20", "1E-10", "5.", ".5"][Int(rng.next() % 6)]
            let canonical = text == "5." ? "5.0" : text == ".5" ? "0.5" : text
            return LuaNumber(text: text, value: Double(canonical)!, isInteger: false)
        }
    }

    static func randomValue(_ rng: inout SplitMix64, depth: Int) -> LuaValue {
        switch rng.next() % (depth >= 6 ? 4 : 6) {
        case 0: return .bool(rng.next() % 2 == 0)
        case 1: return .number(randomNumber(&rng))
        case 2: return .string(texts[Int(rng.next() % UInt64(texts.count))])
        case 3: return rng.next() % 8 == 0 ? .nil : .number(randomNumber(&rng))
        default: return .table(randomTable(&rng, depth: depth + 1))
        }
    }

    static func randomTable(_ rng: inout SplitMix64, depth: Int) -> LuaTable {
        let positional = Int(rng.next() % 4)
        let array = (0..<positional).map { _ in randomValue(&rng, depth: depth) }
        var fields: [LuaTable.Field] = []
        var used = Set<String>()
        for _ in 0..<Int(rng.next() % 6) {
            if rng.next() % 6 == 0 {
                // An explicit integer key that cannot collide with an implicit index.
                let index = Int64(positional) + 1 + Int64(rng.next() % 1000)
                guard used.insert("#\(index)").inserted else { continue }
                fields.append(LuaTable.Field(key: .integer(index), value: randomValue(&rng, depth: depth)))
            } else {
                let name = names[Int(rng.next() % UInt64(names.count))]
                guard used.insert(name).inserted else { continue }
                fields.append(LuaTable.Field(key: .name(name), value: randomValue(&rng, depth: depth)))
            }
        }
        return LuaTable(array: array, fields: fields)
    }

    @Test("Round trip: 2,000 generated tables serialize Lightroom-style and parse back to the same tree")
    func roundTrip() throws {
        var rng = SplitMix64(seed: 0x5EED_23A2)
        var nested = 0
        for iteration in 0..<2000 {
            let table = Self.randomTable(&rng, depth: 1)
            let name: String? = iteration % 10 == 0 ? nil : (iteration % 3 == 0 ? "properties" : "s")
            let text = (name.map { "\($0) = " } ?? "") + Self.serialize(.table(table)) + "\n"
            let parsed = try LuaTableParser.parse(Array(text.utf8))
            #expect(parsed == LuaDocument(name: name, table: table), "iteration \(iteration)")
            if table.array.contains(where: { $0.tableValue != nil }) { nested += 1 }
        }
        #expect(nested > 100, "the generator reaches nested tables")
    }
}
