import Foundation
import PhotoParsers
import Testing

/// S19a: the strict decoder and the canonical writer of Library filter-rule format version 1
/// (S19 brief sections 2.6 and 6.1: "strict round trip and rejections (version, depth, size,
/// unknown fields, NaN)"). The Domain mapping and the SQL compiler are tested in PhotoCatalog.
@Suite("S19a LibraryRuleDecoder")
struct S19aRuleDecoderTests {
    static func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }

    static func rule(_ rules: String, match: String = "all", version: String = "1") -> [UInt8] {
        bytes(#"{"match":"\#(match)","rules":[\#(rules)],"v":\#(version)}"#)
    }

    func failure(_ input: [UInt8]) -> ParseFailure? {
        do {
            _ = try LibraryRuleDecoder.decode(input)
            return nil
        } catch {
            return (error as Any) as? ParseFailure
        }
    }

    /// One condition of every evaluated field and operator.
    static let everyCondition = [
        #"{"field":"pick","op":"==","value":"picked"}"#,
        #"{"field":"rating","op":">=","value":3}"#,
        #"{"field":"rating","op":"==","value":0}"#,
        #"{"field":"rating","op":"<=","value":5}"#,
        #"{"field":"colorLabel","op":"in","value":["blue","none","red"]}"#,
        #"{"field":"edited","op":"==","value":true}"#,
        #"{"field":"availability","op":"in","value":["changed","missing","offline"]}"#,
        #"{"field":"fileType","op":"in","value":["DNG","RAW"]}"#,
        #"{"field":"camera","op":"==","value":"Canon EOS R7"}"#,
        #"{"field":"camera","op":"in","value":["Canon EOS R10","Canon EOS R7"]}"#,
        #"{"field":"lens","op":"empty","value":true}"#,
        #"{"field":"iso","op":"between","value":[100,6400]}"#,
        #"{"field":"focalLength","op":"between","value":[35.5,100]}"#,
        #"{"field":"captureTime","op":"between","value":[1750000000000,1750086399999]}"#,
        #"{"field":"text","op":"contains","value":{"scope":["camera","filename","lens"],"text":"0042"}}"#,
        #"{"field":"text","op":"startsWith","value":{"scope":["filename"],"text":"IMG_"}}"#,
    ]

    @Test("Every evaluated field and operator decodes, and the canonical writer reproduces the bytes")
    func acceptsEveryConditionAndRoundTrips() throws {
        let input = Self.rule(Self.everyCondition.joined(separator: ","))
        let parsed = try LibraryRuleDecoder.decode(input)
        #expect(parsed.match == "all")
        #expect(parsed.rules.count == Self.everyCondition.count)
        #expect(parsed.rules[0] == .condition(.pick("picked")))
        #expect(parsed.rules[1] == .condition(.rating(op: ">=", stars: 3)))
        #expect(parsed.rules[10] == .condition(.name(field: "lens", .empty(true))))
        #expect(parsed.rules[12] == .condition(.focalLength(lower: 35.5, upper: 100)))
        #expect(parsed.rules[14] == .condition(.text(op: "contains", text: "0042", scope: ["camera", "filename", "lens"])))
        // The input above is written canonically (sorted keys and lists, no spaces).
        #expect(LibraryRuleWriter.encode(parsed) == input)
    }

    @Test("Groups nest to depth 4; empty groups are valid; none and any are kept")
    func groups() throws {
        let nested = #"{"group":{"match":"any","rules":[{"field":"pick","op":"==","value":"picked"},{"group":{"match":"none","rules":[{"group":{"match":"all","rules":[]}}]}}]}}"#
        let parsed = try LibraryRuleDecoder.decode(Self.rule(nested))
        guard case .group(let anyGroup) = parsed.rules[0], case .group(let noneGroup) = anyGroup.rules[1],
              case .group(let innermost) = noneGroup.rules[0]
        else {
            Issue.record("the groups did not decode as groups")
            return
        }
        #expect(anyGroup.match == "any" && noneGroup.match == "none" && innermost.match == "all" && innermost.rules.isEmpty)
        #expect(LibraryRuleWriter.encode(parsed) == Self.rule(nested))
        let empty = try LibraryRuleDecoder.decode(Self.rule(""))
        #expect(empty.rules.isEmpty)
    }

    @Test("Any key and list order is accepted; the writer puts them in canonical order")
    func nonCanonicalInputIsCanonicalized() throws {
        let loose = Self.bytes(#"""
            { "v": 1, "rules": [ {"value": ["red", "blue"], "op": "in", "field": "colorLabel"},
              {"op": "contains", "value": {"text": "a\"b\\c", "scope": ["lens", "camera"]}, "field": "text"} ], "match": "all" }
            """#)
        let parsed = try LibraryRuleDecoder.decode(loose)
        let canonical = LibraryRuleWriter.encode(parsed)
        #expect(String(decoding: canonical, as: UTF8.self)
            == #"{"match":"all","rules":[{"field":"colorLabel","op":"in","value":["blue","red"]},{"field":"text","op":"contains","value":{"scope":["camera","lens"],"text":"a\"b\\c"}}],"v":1}"#)
        #expect(try LibraryRuleDecoder.decode(canonical) == LibraryRuleWriter.canonical(parsed))
        #expect(LibraryRuleWriter.encode(try LibraryRuleDecoder.decode(canonical)) == canonical, "canonical bytes are a fixed point")
    }

    @Test("A newer version, an unknown field, operator or scope and the reserved names need a newer build (never partly evaluated)")
    func unsupported() {
        let cases: [[UInt8]] = [
            Self.rule("", version: "2"),
            Self.rule(#"{"field":"aperture","op":"==","value":2.8}"#),
            Self.rule(#"{"field":"rating","op":"!=","value":3}"#),
            Self.rule(#"{"field":"pick","op":"in","value":["picked"]}"#),
            // S19c defined `keyword` (its tests are S19cDescriptiveDecoderTests); an operator it does not have stays unsupported.
            Self.rule(#"{"field":"keyword","op":"under","value":["0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0"]}"#),
            Self.rule(#"{"field":"collection","op":"in","value":["0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0"]}"#),
            Self.rule(#"{"field":"folder","op":"in","value":["x"]}"#),
            Self.rule(#"{"field":"captureTime","op":"inLast","value":{"n":7,"unit":"days"}}"#),
            // S19c defined the scopes `title`, `caption` and `keywords`; a scope no slice defines stays unsupported.
            Self.rule(#"{"field":"text","op":"contains","value":{"scope":["location"],"text":"x"}}"#),
            Self.rule(#"{"field":"text","op":"contains","value":{"scope":["everything"],"text":"x"}}"#),
            Self.rule(#"{"unsupported":{"source":"lightroom","criterion":"touchTime"}}"#),
            Self.rule(#"{"group":{"match":"any","rules":[{"field":"collection","op":"in","value":["0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0"]}]}}"#),
        ]
        for input in cases {
            #expect(failure(input)?.kind == .unsupported, "\(String(decoding: input, as: UTF8.self))")
        }
    }

    @Test("Wrong structure, types, values, duplicates and control characters are malformed")
    func malformed() {
        let cases: [String] = [
            "[]", "{}", #"{"match":"all","rules":[]}"#, #"{"match":"all","rules":[],"v":0}"#, #"{"match":"all","rules":[],"v":1.5}"#,
            #"{"match":"all","rules":[],"v":"1"}"#, #"{"match":"some","rules":[],"v":1}"#, #"{"match":"all","rules":{},"v":1}"#,
            #"{"match":"all","rules":[],"v":1,"extra":true}"#, #"{"match":"all","match":"any","rules":[],"v":1}"#,
            #"{"match":"all","rules":[1],"v":1}"#,
            #"{"match":"all","rules":[{"field":"rating","op":">="}],"v":1}"#,
            #"{"match":"all","rules":[{"field":"rating","op":">=","value":3,"note":"x"}],"v":1}"#,
            #"{"match":"all","rules":[{"field":"rating","op":">=","value":6}],"v":1}"#,
            #"{"match":"all","rules":[{"field":"rating","op":">=","value":-1}],"v":1}"#,
            #"{"match":"all","rules":[{"field":"rating","op":">=","value":2.5}],"v":1}"#,
            #"{"match":"all","rules":[{"field":"rating","op":">=","value":"3"}],"v":1}"#,
            #"{"match":"all","rules":[{"field":"rating","op":">=","value":NaN}],"v":1}"#,
            #"{"match":"all","rules":[{"field":"pick","op":"==","value":"flagged"}],"v":1}"#,
            #"{"match":"all","rules":[{"field":"colorLabel","op":"in","value":[]}],"v":1}"#,
            #"{"match":"all","rules":[{"field":"colorLabel","op":"in","value":["red","red"]}],"v":1}"#,
            #"{"match":"all","rules":[{"field":"colorLabel","op":"in","value":["orange"]}],"v":1}"#,
            #"{"match":"all","rules":[{"field":"colorLabel","op":"in","value":"red"}],"v":1}"#,
            #"{"match":"all","rules":[{"field":"edited","op":"==","value":1}],"v":1}"#,
            #"{"match":"all","rules":[{"field":"fileType","op":"in","value":["raw"]}],"v":1}"#,
            #"{"match":"all","rules":[{"field":"camera","op":"==","value":""}],"v":1}"#,
            #"{"match":"all","rules":[{"field":"camera","op":"==","value":"a\u0000b"}],"v":1}"#,
            #"{"match":"all","rules":[{"field":"camera","op":"in","value":["a","a"]}],"v":1}"#,
            #"{"match":"all","rules":[{"field":"lens","op":"empty","value":"yes"}],"v":1}"#,
            #"{"match":"all","rules":[{"field":"iso","op":"between","value":[6400,100]}],"v":1}"#,
            #"{"match":"all","rules":[{"field":"iso","op":"between","value":[100]}],"v":1}"#,
            #"{"match":"all","rules":[{"field":"iso","op":"between","value":[100.5,200]}],"v":1}"#,
            #"{"match":"all","rules":[{"field":"focalLength","op":"between","value":[-1,10]}],"v":1}"#,
            #"{"match":"all","rules":[{"field":"focalLength","op":"between","value":[1,1e9]}],"v":1}"#,
            #"{"match":"all","rules":[{"field":"captureTime","op":"between","value":[0,999999999999999999]}],"v":1}"#,
            #"{"match":"all","rules":[{"field":"text","op":"contains","value":"0042"}],"v":1}"#,
            #"{"match":"all","rules":[{"field":"text","op":"contains","value":{"scope":[],"text":"x"}}],"v":1}"#,
            #"{"match":"all","rules":[{"field":"text","op":"contains","value":{"scope":["lens","lens"],"text":"x"}}],"v":1}"#,
            #"{"match":"all","rules":[{"field":"text","op":"contains","value":{"scope":["lens"],"text":""}}],"v":1}"#,
            #"{"match":"all","rules":[{"field":"text","op":"contains","value":{"scope":["lens"],"text":"a\u007fb"}}],"v":1}"#,
            #"{"match":"all","rules":[{"group":{"match":"all","rules":[]},"field":"x"}],"v":1}"#,
            #"{"match":"all","rules":[{"group":{"match":"all","rules":[],"v":1}}],"v":1}"#,
            #"{"match":"all","rules":[{"group":[]}],"v":1}"#,
            #"{"match":"all","rules":[],"v":1} x"#,
        ]
        for text in cases {
            #expect(failure(Self.bytes(text))?.kind == .malformed, "\(text)")
        }
    }

    @Test("Canonically equivalent spellings are one name: a precomposed and a decomposed spelling in one list are a duplicate")
    func canonicalEquivalence() throws {
        #expect(failure(Self.rule(#"{"field":"lens","op":"in","value":["Lumi\u00e8re","Lumie\u0300re"]}"#))?.kind == .malformed)
        #expect(failure(Self.rule(#"{"field":"camera","op":"in","value":["Caf\u00e9","Cafe\u0301 2"]}"#)) == nil, "different names")
        // A decomposed text is kept as written (matching binds both forms; the bytes are not rewritten).
        let parsed = try LibraryRuleDecoder.decode(Self.rule(#"{"field":"text","op":"contains","value":{"scope":["filename"],"text":"Cafe\u0301"}}"#))
        guard case .condition(.text(_, let text, _)) = parsed.rules[0] else {
            Issue.record("a text rule")
            return
        }
        #expect(Array(text.unicodeScalars).map(\.value) == [0x43, 0x61, 0x66, 0x65, 0x301])
    }

    @Test("Depth 5, 65 rules, 65 list values, a 257-character text and more than 64 KiB exceed the limits")
    func limits() {
        func nest(_ depth: Int) -> [UInt8] {
            var text = ""
            for _ in 1..<depth { text += #"{"group":{"match":"all","rules":["# }
            for _ in 1..<depth { text += "]}}" }
            return Self.rule(text)
        }
        #expect(failure(nest(4)) == nil)
        #expect(failure(nest(5))?.kind == .limitExceeded)

        let one = #"{"field":"edited","op":"==","value":true}"#
        #expect(failure(Self.rule(Array(repeating: one, count: 64).joined(separator: ","))) == nil)
        #expect(failure(Self.rule(Array(repeating: one, count: 65).joined(separator: ",")))?.kind == .limitExceeded)
        // A nested group counts as a rule too.
        let group = #"{"group":{"match":"all","rules":[\#(Array(repeating: one, count: 63).joined(separator: ","))]}}"#
        #expect(failure(Self.rule(group)) == nil)
        #expect(failure(Self.rule(group + "," + one))?.kind == .limitExceeded)

        let names = (0..<65).map { #""Camera \#($0)""# }
        #expect(failure(Self.rule(#"{"field":"camera","op":"in","value":[\#(names.prefix(64).joined(separator: ","))]}"#)) == nil)
        #expect(failure(Self.rule(#"{"field":"camera","op":"in","value":[\#(names.joined(separator: ","))]}"#))?.kind == .malformed)

        let long = String(repeating: "é", count: 256)
        #expect(failure(Self.rule(#"{"field":"lens","op":"==","value":"\#(long)"}"#)) == nil)
        #expect(failure(Self.rule(#"{"field":"lens","op":"==","value":"\#(long)x"}"#))?.kind == .malformed)

        let padded = Self.rule(one) + [UInt8](repeating: 0x20, count: LibraryRuleDecoder.maximumByteCount)
        #expect(failure(padded)?.kind == .limitExceeded)
        #expect(failure(Self.bytes(String(repeating: "[", count: 64)))?.kind == .limitExceeded)
    }

    @Test("Numbers keep their value through the writer: whole numbers without a fraction, others shortest round-trip")
    func numbers() throws {
        // Through the public writer (its number formatting is internal).
        func written(_ lower: Double, _ upper: Double) -> String {
            let rule = ParsedLibraryRule(match: "all", rules: [.condition(.focalLength(lower: lower, upper: upper))])
            return String(decoding: LibraryRuleWriter.encode(rule), as: UTF8.self)
        }
        #expect(written(35, 35.5).contains(#""value":[35,35.5]"#))
        #expect(written(0, 100_000).contains(#""value":[0,100000]"#))
        for text in ["[0.1,0.30000000000000004]", "[1e-7,2.5e3]", "[35.0,35.00]", "[-0,0]"] {
            let parsed = try LibraryRuleDecoder.decode(Self.rule(#"{"field":"focalLength","op":"between","value":\#(text)}"#))
            let again = try LibraryRuleDecoder.decode(LibraryRuleWriter.encode(parsed))
            #expect(again == parsed, "\(text)")
        }
    }

    @Test("The committed fuzz seeds have the outcomes their manifest declares")
    func seeds() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Tests/Fixtures/fuzz-seeds/library-rule", directoryHint: .isDirectory)
        let expectations = try #require(
            try JSONSerialization.jsonObject(with: Data(contentsOf: root.appending(path: "expect.json"))) as? [String: String]
        )
        #expect(expectations.count >= 12)
        for (name, expected) in expectations.sorted(by: { $0.key < $1.key }) {
            let input = [UInt8](try Data(contentsOf: root.appending(path: name)))
            let outcome = failure(input).map { "reject:\($0.kind.rawValue)" } ?? "accept"
            #expect(outcome == expected, "\(name)")
        }
    }
}
