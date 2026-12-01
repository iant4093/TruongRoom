import Foundation
import PhotoParsers
import Testing

/// S19c: the strict decoders and canonical writers of descriptive sets and template bodies,
/// patches, keyword changes and synonym lists, and the `keyword` field of the Library rule format
/// (S19 brief sections 2.4, 2.6 and 6.1). The Domain mapping and the catalog are tested in
/// PhotoCatalog; coverage-guided fuzzing of the same entry points runs on Linux
/// (`FuzzDescriptiveSetDecoder`), and the seeded mutation test below is its macOS complement.
@Suite("S19c DescriptiveSetDecoder and the keyword rule")
struct S19cDescriptiveDecoderTests {
    static let a = "0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0"
    static let b = "00000000-0000-4000-8000-000000000001"

    static func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }

    /// "accept", or "reject:<kind>" of the typed failure.
    static func outcome<Value>(_ decode: () throws -> Value) -> String {
        do {
            _ = try decode()
            return "accept"
        } catch {
            return "reject:\(((error as Any) as? ParseFailure)?.kind.rawValue ?? "untyped")"
        }
    }

    static var seedFolder: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Tests/Fixtures/fuzz-seeds/descriptive", directoryHint: .isDirectory)
    }

    @Test("A set decodes from any key and list order and is written in one canonical form with its hash-stable bytes")
    func setRoundTrip() throws {
        let loose = Self.bytes(#"{ "v": 1, "keywords": ["\#(Self.a)", "\#(Self.b)"], "fields": { "title": {"value": "Kamo"}, "caption": {"value": "one\ntwo \"q\" \\ 写真"} } }"#)
        let parsed = try DescriptiveSetDecoder.decodeSet(loose)
        #expect(parsed.fields.map(\.name) == ["title", "caption"] && parsed.keywords == [Self.a, Self.b])
        let canonical = DescriptiveSetWriter.encodeSet(parsed)
        #expect(String(decoding: canonical, as: UTF8.self)
            == #"{"fields":{"caption":{"value":"one\u000atwo \"q\" \\ 写真"},"title":{"value":"Kamo"}},"keywords":["\#(Self.b)","\#(Self.a)"],"v":1}"#)
        let again = try DescriptiveSetDecoder.decodeSet(canonical)
        #expect(again == DescriptiveSetWriter.canonical(parsed) && DescriptiveSetWriter.encodeSet(again) == canonical, "a fixed point")
        // The empty set is well-formed bytes (the catalog stores NULL instead of a row).
        #expect(String(decoding: DescriptiveSetWriter.encodeSet(ParsedDescriptiveSet(fields: [], keywords: [])), as: UTF8.self) == #"{"fields":{},"keywords":[],"v":1}"#)
        // An explicitly empty value is kept.
        let empty = try DescriptiveSetDecoder.decodeSet(Self.bytes(#"{"fields":{"title":{"value":""}},"keywords":[],"v":1}"#))
        #expect(empty.fields == [ParsedDescriptiveField(name: "title", value: "")])
    }

    @Test("A patch: sets, clears, added and removed keywords in canonical order; contradictions and the empty patch are refused")
    func patchRoundTrip() throws {
        let loose = Self.bytes(#"{"v":1,"set":{"title":"T","caption":"C"},"removeKeywords":["\#(Self.a)"],"clear":["state","city"],"addKeywords":["\#(Self.b)"]}"#)
        let parsed = try DescriptiveSetDecoder.decodePatch(loose)
        let canonical = DescriptiveSetWriter.encodePatch(parsed)
        #expect(String(decoding: canonical, as: UTF8.self)
            == #"{"addKeywords":["\#(Self.b)"],"clear":["city","state"],"removeKeywords":["\#(Self.a)"],"set":{"caption":"C","title":"T"},"v":1}"#)
        #expect(try DescriptiveSetDecoder.decodePatch(canonical) == DescriptiveSetWriter.canonical(parsed))
        let cases: [(String, String)] = [
            (#"{"addKeywords":[],"clear":[],"removeKeywords":[],"set":{},"v":1}"#, "reject:malformed"),
            (#"{"addKeywords":[],"clear":["title"],"removeKeywords":[],"set":{"title":"x"},"v":1}"#, "reject:malformed"),
            (#"{"addKeywords":["\#(Self.a)"],"clear":[],"removeKeywords":["\#(Self.a)"],"set":{},"v":1}"#, "reject:malformed"),
            (#"{"addKeywords":[],"clear":["title","title"],"removeKeywords":[],"set":{},"v":1}"#, "reject:malformed"),
            (#"{"addKeywords":[],"clear":["headline"],"removeKeywords":[],"set":{},"v":1}"#, "reject:unsupported"),
            (#"{"addKeywords":[],"clear":[],"removeKeywords":[],"set":{"title":"x"},"v":3}"#, "reject:unsupported"),
            (#"{"addKeywords":[],"clear":[],"removeKeywords":[],"set":{"title":"x"},"extra":1,"v":1}"#, "reject:malformed"),
            (#"{"addKeywords":[],"clear":[],"removeKeywords":[],"set":{"title":"a\u0001b"},"v":1}"#, "reject:malformed"),
            (#"{"addKeywords":[],"clear":[],"removeKeywords":[],"set":{"caption":"a\u000ab"},"v":1}"#, "accept"),
        ]
        for (text, expected) in cases {
            #expect(Self.outcome { try DescriptiveSetDecoder.decodePatch(Self.bytes(text)) } == expected, "\(text)")
        }
    }

    @Test("Bounds: 512 keywords, 2000 scalars per text, 64 synonyms, UUIDs lowercase; a line break only in the caption")
    func bounds() {
        func set(_ fields: String, _ keywords: String = "") -> [UInt8] { Self.bytes(#"{"fields":{\#(fields)},"keywords":[\#(keywords)],"v":1}"#) }
        let text2000 = String(repeating: "x", count: 2000)
        #expect(Self.outcome { try DescriptiveSetDecoder.decodeSet(set(#""caption":{"value":"\#(text2000)"}"#)) } == "accept")
        #expect(Self.outcome { try DescriptiveSetDecoder.decodeSet(set(#""caption":{"value":"\#(text2000)x"}"#)) } == "reject:malformed")
        #expect(Self.outcome { try DescriptiveSetDecoder.decodeSet(set(#""title":{"value":"a\nb"}"#)) } == "reject:malformed")
        #expect(Self.outcome { try DescriptiveSetDecoder.decodeSet(set(#""title":{"value":1}"#)) } == "reject:malformed")
        #expect(Self.outcome { try DescriptiveSetDecoder.decodeSet(set(#""title":{"value":"x","more":1}"#)) } == "reject:malformed")
        #expect(Self.outcome { try DescriptiveSetDecoder.decodeSet(set("", #""0E1D2C3B-4A59-4687-9786-A5B4C3D2E1F0""#)) } == "reject:malformed")
        #expect(Self.outcome { try DescriptiveSetDecoder.decodeSet(set("", #""not-a-uuid""#)) } == "reject:malformed")
        let ids = (0..<513).map { String(format: "\"00000000-0000-4000-8000-%012d\"", $0) }
        #expect(Self.outcome { try DescriptiveSetDecoder.decodeSet(set("", ids.prefix(512).joined(separator: ","))) } == "accept")
        #expect(Self.outcome { try DescriptiveSetDecoder.decodeSet(set("", ids.joined(separator: ","))) } == "reject:limitExceeded")
        #expect(Self.outcome { try DescriptiveSetDecoder.decodeSet([UInt8](repeating: 0x20, count: 70_000)) } == "reject:limitExceeded")
        #expect(DescriptiveSetDecoder.isIdentifier(Self.a) && !DescriptiveSetDecoder.isIdentifier(Self.a.uppercased()) && !DescriptiveSetDecoder.isIdentifier(""))
        #expect(DescriptiveSetDecoder.fieldNames == DescriptiveSetDecoder.fieldNames.sorted() && DescriptiveSetDecoder.fieldNames.count == 8)
        #expect(Self.outcome { try DescriptiveSetDecoder.decodeSynonyms(Self.bytes(#"["Nippon","日本"]"#)) } == "accept")
        #expect(Self.outcome { try DescriptiveSetDecoder.decodeSynonyms(Self.bytes(#"["a",""]"#)) } == "reject:malformed")
        #expect(Self.outcome { try DescriptiveSetDecoder.decodeSynonyms(Self.bytes(#"{"a":1}"#)) } == "reject:malformed")
    }

    @Test("Keyword changes: before may be null (a create); a keyword cannot be its own parent or change twice; the writer keeps the order")
    func keywordChanges() throws {
        func state(_ id: String, _ name: String, parent: String = "null", deleted: Bool = false) -> String {
            #"{"deleted":\#(deleted),"exportParents":true,"exportSynonyms":true,"id":"\#(id)","includeOnExport":true,"isPerson":false,"name":"\#(name)","parent":\#(parent),"synonyms":["Nippon"]}"#
        }
        let text = #"{"changes":[{"after":\#(state(Self.b, "Places")),"before":null},{"after":\#(state(Self.a, "Japan", parent: "\"\(Self.b)\"", deleted: true)),"before":\#(state(Self.a, "Japan", parent: "\"\(Self.b)\""))}],"v":1}"#
        let changes = try DescriptiveSetDecoder.decodeKeywordChanges(Self.bytes(text))
        #expect(changes.count == 2 && changes[0].before == nil && changes[0].after.name == "Places" && changes[0].after.parent == nil)
        #expect(changes[1].after.deleted && changes[1].before?.deleted == false && changes[1].after.parent == Self.b && changes[1].after.synonyms == ["Nippon"])
        #expect(DescriptiveSetWriter.encodeKeywordChanges(changes) == Self.bytes(text), "the input above is canonical")
        let selfParent = #"{"changes":[{"after":\#(state(Self.a, "Loop", parent: "\"\(Self.a)\"")),"before":null}],"v":1}"#
        let twice = #"{"changes":[{"after":\#(state(Self.a, "A")),"before":null},{"after":\#(state(Self.a, "B")),"before":null}],"v":1}"#
        let mismatched = #"{"changes":[{"after":\#(state(Self.a, "A")),"before":\#(state(Self.b, "A"))}],"v":1}"#
        for rejected in [selfParent, twice, mismatched, #"{"changes":[],"v":1}"#, #"{"changes":[{"after":null,"before":null}],"v":1}"#] {
            #expect(Self.outcome { try DescriptiveSetDecoder.decodeKeywordChanges(Self.bytes(rejected)) } == "reject:malformed", "\(rejected.prefix(80))")
        }
        #expect(DescriptiveSetDecoder.decodeSynonymsRoundTrip(["Nippon", "日本"]))
    }

    @Test("The committed descriptive seeds have the expected outcomes for their format")
    func seeds() throws {
        let root = Self.seedFolder
        let expectations = try #require(
            try JSONSerialization.jsonObject(with: Data(contentsOf: root.appending(path: "expect.json"))) as? [String: String]
        )
        #expect(expectations.count >= 24)
        for (name, expected) in expectations.sorted(by: { $0.key < $1.key }) {
            let input = [UInt8](try Data(contentsOf: root.appending(path: name)))
            let parts = expected.split(separator: ":", maxSplits: 1).map(String.init)
            let outcome: String
            switch parts[0] {
            case "set": outcome = Self.outcome { try DescriptiveSetDecoder.decodeSet(input) }
            case "patch": outcome = Self.outcome { try DescriptiveSetDecoder.decodePatch(input) }
            case "changes": outcome = Self.outcome { try DescriptiveSetDecoder.decodeKeywordChanges(input) }
            case "synonyms": outcome = Self.outcome { try DescriptiveSetDecoder.decodeSynonyms(input) }
            default: outcome = "unknown format"
            }
            #expect(outcome == parts[1], "\(name)")
        }
    }

    @Test("The keyword rule: anyOf, allOf, noneOf with lowercase UUIDs; empty with a boolean; notEmpty true reads as empty false")
    func keywordRule() throws {
        func rule(_ condition: String) -> [UInt8] { Self.bytes(#"{"match":"all","rules":[\#(condition)],"v":1}"#) }
        let parsed = try LibraryRuleDecoder.decode(rule(
            #"{"field":"keyword","op":"anyOf","value":["\#(Self.a)","\#(Self.b)"]},{"field":"keyword","op":"allOf","value":["\#(Self.a)"]},"#
                + #"{"field":"keyword","op":"noneOf","value":["\#(Self.b)"]},{"field":"keyword","op":"empty","value":true},{"field":"keyword","op":"notEmpty","value":true}"#
        ))
        #expect(parsed.rules == [
            .condition(.keyword(op: "anyOf", ids: [Self.a, Self.b])), .condition(.keyword(op: "allOf", ids: [Self.a])),
            .condition(.keyword(op: "noneOf", ids: [Self.b])), .condition(.keywordEmpty(true)), .condition(.keywordEmpty(false)),
        ])
        let canonical = LibraryRuleWriter.encode(parsed)
        #expect(String(decoding: canonical, as: UTF8.self).contains(#"{"field":"keyword","op":"anyOf","value":["\#(Self.b)","\#(Self.a)"]}"#), "IDs in byte order")
        #expect(String(decoding: canonical, as: UTF8.self).hasSuffix(#"{"field":"keyword","op":"empty","value":true},{"field":"keyword","op":"empty","value":false}],"v":1}"#))
        #expect(try LibraryRuleDecoder.decode(canonical) == LibraryRuleWriter.canonical(parsed))
        let rejected: [(String, ParseFailure.Kind)] = [
            (#"{"field":"keyword","op":"anyOf","value":[]}"#, .malformed),
            (#"{"field":"keyword","op":"anyOf","value":["\#(Self.a)","\#(Self.a)"]}"#, .malformed),
            (#"{"field":"keyword","op":"anyOf","value":["\#(Self.a.uppercased())"]}"#, .malformed),
            (#"{"field":"keyword","op":"anyOf","value":"\#(Self.a)"}"#, .malformed),
            (#"{"field":"keyword","op":"empty","value":"yes"}"#, .malformed),
            (#"{"field":"keyword","op":"notEmpty","value":false}"#, .malformed),
            (#"{"field":"keyword","op":"under","value":["\#(Self.a)"]}"#, .unsupported),
        ]
        for (condition, kind) in rejected {
            do {
                _ = try LibraryRuleDecoder.decode(rule(condition))
                Issue.record("accepted \(condition)")
            } catch {
                #expect(((error as Any) as? ParseFailure)?.kind == kind, "\(condition)")
            }
        }
    }

    @Test("The text scopes title, caption and keywords are read (no longer reserved) and written in byte order with the others")
    func descriptiveTextScopes() throws {
        let input = Self.bytes(
            #"{"match":"all","rules":[{"field":"text","op":"contains","value":{"scope":["title","keywords","caption","filename"],"text":"Kyoto"}}],"v":1}"#
        )
        let parsed = try LibraryRuleDecoder.decode(input)
        #expect(parsed.rules == [.condition(.text(op: "contains", text: "Kyoto", scope: ["title", "keywords", "caption", "filename"]))])
        let canonical = LibraryRuleWriter.encode(parsed)
        #expect(String(decoding: canonical, as: UTF8.self)
            == #"{"match":"all","rules":[{"field":"text","op":"contains","value":{"scope":["caption","filename","keywords","title"],"text":"Kyoto"}}],"v":1}"#)
        #expect(try LibraryRuleDecoder.decode(canonical) == LibraryRuleWriter.canonical(parsed))
        // A scope no slice defines still needs a newer build; a scope named twice is malformed.
        for (scope, kind) in [(#"["title","location"]"#, ParseFailure.Kind.unsupported), (#"["caption","caption"]"#, .malformed)] {
            do {
                _ = try LibraryRuleDecoder.decode(Self.bytes(
                    #"{"match":"all","rules":[{"field":"text","op":"contains","value":{"scope":\#(scope),"text":"x"}}],"v":1}"#
                ))
                Issue.record("accepted \(scope)")
            } catch {
                #expect(((error as Any) as? ParseFailure)?.kind == kind, "\(scope)")
            }
        }
    }

    @Test("50,000 seeded mutations of the descriptive seeds end in values that keep their bounds and round-trip, or a typed failure")
    func mutations() {
        var corpus = ParserMutationTests.seeds("descriptive").filter { !$0.starts(with: Array("{\n".utf8)) }
        if corpus.isEmpty { corpus = [Self.bytes(#"{"fields":{"title":{"value":"x"}},"keywords":[],"v":1}"#)] }
        var violations = 0
        let tally = ParserMutationTests.run(seed: 0x5EED_019C, corpus: corpus) { input in
            var failure: ParseFailure?
            var accepted = false
            do {
                let set = try DescriptiveSetDecoder.decodeSet(input)
                accepted = true
                let canonical = DescriptiveSetWriter.encodeSet(set)
                let again = try? DescriptiveSetDecoder.decodeSet(canonical)
                if set.keywords.count > DescriptiveSetDecoder.maximumKeywords || again != DescriptiveSetWriter.canonical(set)
                    || again.map({ DescriptiveSetWriter.encodeSet($0) }) != canonical { violations += 1 }
            } catch {
                failure = (error as Any) as? ParseFailure
            }
            do {
                let patch = try DescriptiveSetDecoder.decodePatch(input)
                accepted = true
                let canonical = DescriptiveSetWriter.encodePatch(patch)
                if (try? DescriptiveSetDecoder.decodePatch(canonical)) != DescriptiveSetWriter.canonical(patch) { violations += 1 }
            } catch {
                failure = failure ?? ((error as Any) as? ParseFailure)
            }
            do {
                let changes = try DescriptiveSetDecoder.decodeKeywordChanges(input)
                accepted = true
                if (try? DescriptiveSetDecoder.decodeKeywordChanges(DescriptiveSetWriter.encodeKeywordChanges(changes))) != changes { violations += 1 }
            } catch {
                failure = failure ?? ((error as Any) as? ParseFailure)
            }
            do {
                let synonyms = try DescriptiveSetDecoder.decodeSynonyms(input)
                accepted = true
                if (try? DescriptiveSetDecoder.decodeSynonyms(DescriptiveSetWriter.encodeSynonyms(synonyms))) != synonyms { violations += 1 }
            } catch {
                failure = failure ?? ((error as Any) as? ParseFailure)
            }
            return accepted ? nil : failure
        }
        print("T4 DescriptiveSetDecoder \(tally)")
        #expect(violations == 0)
        #expect(tally.iterations >= ParserMutationTests.iterations || tally.seconds >= 59, "\(tally)")
        #expect(tally.accepted > 0 && tally.rejected.values.reduce(0, +) > 0, "the mutations reach both outcomes: \(tally)")
    }
}

extension DescriptiveSetDecoder {
    /// The synonym writer's output decodes to the same list.
    static func decodeSynonymsRoundTrip(_ synonyms: [String]) -> Bool {
        (try? decodeSynonyms(DescriptiveSetWriter.encodeSynonyms(synonyms))) == synonyms
    }
}
