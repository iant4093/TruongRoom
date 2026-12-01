import Foundation
import PhotoParsers
import Testing

/// S23b: the Lightroom smart-collection rule converter and the floating-local date arithmetic.
/// Every committed seed (Tests/Fixtures/fuzz-seeds/smartrule, written by
/// Tests/Fuzz/make_smart_rule_seeds.py with its expected outcome and, for converted seeds, the
/// canonical rule bytes computed independently in Python), the never-broadened rule, the bounds,
/// and 50,000 seeded mutations (the macOS half of FuzzSmartRule).
@Suite("S23b smart-rule converter")
struct S23bSmartRuleConverterTests {
    static let folder = LuaTableParserTests.seedFolder.deletingLastPathComponent().appending(path: "smartrule", directoryHint: .isDirectory)

    static func json(_ name: String) throws -> [String: Any] {
        let data = try Data(contentsOf: folder.appending(path: name))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    static func seedNames() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        return names.filter { $0.hasSuffix(".lua") }.sorted()
    }

    @Test("every committed seed converts to its expected outcome and, when converted, to the independently computed bytes")
    func seeds() throws {
        let expect = try Self.json("expect.json")
        let rules = try Self.json("expect-rules.json")
        let names = Self.seedNames()
        #expect(names.count == 30, "the 30 committed smart-rule seeds")
        for name in names {
            let bytes = [UInt8](try Data(contentsOf: Self.folder.appending(path: name)))
            let wanted = try #require(expect[name] as? String, "\(name) has an expectation")
            do {
                let conversion = try LightroomSmartRuleConverter.convert(bytes)
                switch conversion.outcome {
                case .converted:
                    #expect(wanted == "converted", "\(name)")
                    let rule = try #require(conversion.rule)
                    let encoded = String(decoding: LibraryRuleWriter.encode(rule), as: UTF8.self)
                    #expect(encoded == rules[name] as? String, "\(name): \(encoded)")
                    // The strict decoder accepts it and it round-trips.
                    let decoded = try LibraryRuleDecoder.decode(LibraryRuleWriter.encode(rule))
                    #expect(LibraryRuleWriter.encode(decoded) == LibraryRuleWriter.encode(rule))
                case .unsupported:
                    #expect(wanted == "unsupported", "\(name): \(conversion.unsupportedItems)")
                    #expect(conversion.rule == nil)
                    #expect(!conversion.unsupportedItems.isEmpty)
                }
            } catch {
                let kind = ((error as Any) as? ParseFailure)?.kind.rawValue ?? "?"
                #expect(wanted == kind || wanted == "\(kind)-parse", "\(name): \(kind)")
            }
        }
    }

    @Test("an inexpressible criterion makes the whole rule unsupported: an intersect is never broadened")
    func neverBroadened() throws {
        let text = """
            s = {
            \t{ criteria = "rating", operation = ">=", value = 3, },
            \t{ criteria = "captureTime", operation = "inLast", value = 30, },
            \tcombine = "intersect",
            }
            """
        let conversion = try LightroomSmartRuleConverter.convert(Array(text.utf8))
        #expect(conversion.outcome == .unsupported)
        #expect(conversion.rule == nil)
        #expect(conversion.unsupportedItems == ["captureTime inLast"])
        #expect(conversion.ruleCount == 2)
        // The rule an unsupported collection stores matches nothing.
        #expect(String(decoding: LibraryRuleWriter.encode(LightroomSmartRuleConverter.matchesNothing), as: UTF8.self) == #"{"match":"any","rules":[],"v":1}"#)
        _ = try LibraryRuleDecoder.decode(LibraryRuleWriter.encode(LightroomSmartRuleConverter.matchesNothing))
    }

    @Test("operators map exactly or not at all", arguments: [
        ("rating", ">", "4", #"{"field":"rating","op":">=","value":5}"#),
        ("rating", ">", "5", nil),
        ("rating", "<", "0", nil),
        ("pick", "!=", "1", #"{"group":{"match":"none","rules":[{"field":"pick","op":"==","value":"picked"}]}}"#),
        ("labelColor", "==", "5", #"{"field":"colorLabel","op":"in","value":["purple"]}"#),
        ("labelColor", "==", "0", #"{"field":"colorLabel","op":"in","value":["none"]}"#),
        ("isoSpeedRating", "<", "100", #"{"field":"iso","op":"between","value":[0,99]}"#),
        ("focalLength", ">=", "35", #"{"field":"focalLength","op":"between","value":[35,100000]}"#),
        ("focalLength", "<", "35", nil),
        ("fileFormat", "!=", "\"JPG\"", #"{"group":{"match":"none","rules":[{"field":"fileType","op":"in","value":["JPEG"]}]}}"#),
        ("keywords", "notEmpty", nil, #"{"field":"keyword","op":"empty","value":false}"#),
        ("lens", "empty", nil, #"{"field":"lens","op":"empty","value":true}"#),
        ("camera", "any", "\"EOS\"", #"{"field":"text","op":"contains","value":{"scope":["camera"],"text":"EOS"}}"#),
        ("keywords", "noneOf", "\"tree\"", #"{"group":{"match":"none","rules":[{"field":"text","op":"contains","value":{"scope":["keywords"],"text":"tree"}}]}}"#),
        ("keywords", "endsWith", "\"x\"", nil),
        ("touchTime", "inLast", "7", nil),
    ] as [(String, String, String?, String?)])
    func operators(_ criteria: String, _ operation: String, _ value: String?, _ expected: String?) throws {
        let item = "{ criteria = \"\(criteria)\", operation = \"\(operation)\"" + (value.map { ", value = \($0)" } ?? "") + ", }"
        let conversion = try LightroomSmartRuleConverter.convert(Array("s = { \(item), combine = \"intersect\", }".utf8))
        if let expected {
            let rule = try #require(conversion.rule, "\(criteria) \(operation)")
            #expect(String(decoding: LibraryRuleWriter.encode(rule), as: UTF8.self) == #"{"match":"all","rules":["# + expected + #"],"v":1}"#)
        } else {
            #expect(conversion.outcome == .unsupported, "\(criteria) \(operation)")
        }
    }

    @Test("capture dates: whole floating-local days; impossible dates are refused")
    func dates() {
        #expect(LightroomDates.dayStart("1970-01-01") == 0)
        #expect(LightroomDates.dayStart("1970-01-02T10:00:00") == LightroomDates.millisecondsPerDay)
        #expect(LightroomDates.dayStart("2000-02-29") == 11_016 * LightroomDates.millisecondsPerDay)
        #expect(LightroomDates.dayStart("2001-02-29") == nil)
        #expect(LightroomDates.dayStart("0001-01-01") == -62_135_596_800_000)
        #expect(LightroomDates.dayStart("9999-12-31")! + LightroomDates.millisecondsPerDay - 1 == 253_402_300_799_999)
        #expect(LightroomDates.dayStart("2026-13-01") == nil)
        #expect(LightroomDates.dayStart("2026-1-01") == nil)
        #expect(LightroomDates.floatingMilliseconds("2026-01-02T03:04:05.67") == LightroomDates.dayStart("2026-01-02")! + 11_045_670)
        #expect(LightroomDates.floatingMilliseconds("2026-01-02T03:04:05+09:00") == LightroomDates.dayStart("2026-01-02")! + 11_045_000)
        #expect(LightroomDates.floatingMilliseconds("2026-01-02T03:04Z") == LightroomDates.dayStart("2026-01-02")! + 11_040_000)
        #expect(LightroomDates.floatingMilliseconds("2026-01-02T25:00:00") == nil)
        #expect(LightroomDates.floatingMilliseconds("2026-01-02T03:04:05 junk") == nil)
    }

    @Test("FuzzSmartRule's macOS half: 50,000 seeded mutations end in a typed failure, an unsupported rule, or a rule the strict decoder accepts")
    func mutations() {
        let corpus = Self.seedNames().compactMap { try? [UInt8](Data(contentsOf: Self.folder.appending(path: $0))) } + LuaMutationTests.seeds("lua")
        #expect(corpus.count >= 79)
        var violations = 0
        var converted = 0
        let tally = LuaMutationTests.run(seed: 0x5EED_23B1, corpus: corpus) { input in
            do {
                let conversion = try LightroomSmartRuleConverter.convert(input)
                if let rule = conversion.rule {
                    converted += 1
                    let encoded = LibraryRuleWriter.encode(rule)
                    if encoded.count > LibraryRuleDecoder.maximumByteCount { violations += 1 }
                    if let decoded = try? LibraryRuleDecoder.decode(encoded) {
                        if LibraryRuleWriter.encode(decoded) != encoded { violations += 1 }
                    } else {
                        violations += 1
                    }
                } else if conversion.outcome == .converted {
                    violations += 1
                }
                return nil
            } catch {
                return (error as Any) as? ParseFailure
            }
        }
        print("T4 SmartRuleConverter \(tally) converted=\(converted)")
        #expect(violations == 0)
        #expect(converted > 0)
        #expect(tally.iterations >= ParserMutationTests.iterations || tally.seconds >= 59, "\(tally)")
    }
}
