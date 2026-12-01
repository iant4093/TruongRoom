import Foundation
import Testing
// Testable: the invariant checker's own test builds `ParsedRecipe` values the decoder never returns.
@testable import PhotoParsers

/// The invariants of a recipe the strict decoder accepted, for `whiteBalance` v1 (S08): at most
/// one, first in the operation list, only under graph 2 or later, mode `custom` or `auto`, an
/// integer temperature in 2000…50000 and an integer tint in −150…150. Used by the seeded mutation
/// test (T4) and mirrored by the libFuzzer target `FuzzRecipeDecoder`.
enum S08RecipeInvariants {
    static func violations(_ parsed: ParsedRecipe) -> Int {
        var violations = 0
        var balances = 0
        for (index, operation) in parsed.operations.enumerated() {
            guard case .whiteBalance(let mode, let temperature, let tint) = operation else { continue }
            balances += 1
            if index != 0 { violations += 1 }
            if parsed.graphVersion < 2 { violations += 1 }
            if mode != "custom", mode != "auto" { violations += 1 }
            if !(2000...50000).contains(temperature) || !(-150...150).contains(tint) { violations += 1 }
        }
        if balances > 1 { violations += 1 }
        return violations
    }
}

/// U-REC (parser half), WB-F5 and WB-F6 (S08 brief section 2; operator sheet 0.6 and 1.2):
/// `whiteBalance` v1 with its exact key set, the two modes, integer and range checks, its place
/// in the canonical order, the graph gate, and the fixtures and fuzz seeds.
@Suite("S08 RecipeDecoder: whiteBalance v1")
struct S08RecipeDecoderTests {
    static let asset = RecipeDecoderTests.asset
    static let exposure = S09RecipeDecoderTests.exposure
    static let tone = S09RecipeDecoderTests.tone()

    static func balance(_ params: String = #"{"mode":"custom","temperature":5300,"tint":16}"#, version: String = "1") -> String {
        #"{"id":"whiteBalance","params":\#(params),"version":\#(version)}"#
    }

    func decode(_ operations: String, graph: String = "3") throws -> ParsedRecipe {
        try RecipeDecoder.decode(RecipeDecoderTests.recipe(operations: "[\(operations)]", graph: graph), expectedAssetID: Self.asset)
    }

    func failure(_ operations: String, graph: String = "3") -> ParseFailure? {
        do {
            _ = try decode(operations, graph: graph)
            return nil
        } catch {
            return (error as Any) as? ParseFailure
        }
    }

    // MARK: Accepted

    @Test("whiteBalance v1 decodes alone, before exposure and tone, in both modes, at the range ends, under graph 2 and 3")
    func accepted() throws {
        #expect(try decode(Self.balance()).operations == [.whiteBalance(mode: "custom", temperature: 5300, tint: 16)])
        #expect(try decode(Self.balance() + "," + Self.exposure + "," + Self.tone).operations == [
            .whiteBalance(mode: "custom", temperature: 5300, tint: 16), .exposure(hundredths: 37),
            .basicTone(contrast: 12, highlights: 0, shadows: 0, whites: 9, blacks: -5),
        ])
        #expect(try decode(Self.balance(#"{"mode":"auto","temperature":4850,"tint":-9}"#)).operations
            == [.whiteBalance(mode: "auto", temperature: 4850, tint: -9)])
        #expect(try decode(Self.balance(#"{"mode":"custom","temperature":2000,"tint":-150}"#)).operations
            == [.whiteBalance(mode: "custom", temperature: 2000, tint: -150)])
        #expect(try decode(Self.balance(#"{"mode":"custom","temperature":50000,"tint":150}"#)).operations
            == [.whiteBalance(mode: "custom", temperature: 50000, tint: 150)])
        #expect(try decode(Self.balance(#"{"mode":"custom","temperature":6500,"tint":0}"#)).operations
            == [.whiteBalance(mode: "custom", temperature: 6500, tint: 0)], "tint 0 is a value, not identity")
        #expect(try decode(Self.balance(), graph: "2").operations.map(\.id) == ["whiteBalance"], "graph 2 declares it (C-11)")
        // Key order in the bytes does not matter to the parser (the writer's self-consistency gate fixes it).
        #expect(try decode(Self.balance(#"{"tint":16,"temperature":5300,"mode":"custom"}"#)).operations
            == [.whiteBalance(mode: "custom", temperature: 5300, tint: 16)])
        #expect(RecipeDecoder.parsedOperationVersions["whiteBalance"] == [1])
        #expect(RecipeDecoder.whiteBalanceKeys == ["mode", "temperature", "tint"] && RecipeDecoder.whiteBalanceModes == ["custom", "auto"])
        #expect(RecipeDecoder.whiteBalanceTemperatureRange == 2000...50000 && RecipeDecoder.whiteBalanceTintRange == -150...150)
    }

    // MARK: WB-F6: rejections

    @Test("WB-F6: non-integer, out-of-range, mode asShot or unknown, wrong key set and wrong types are malformed")
    func rejections() {
        let cases: [(String, String)] = [
            (#"{"mode":"asShot","temperature":5300,"tint":16}"#, "As Shot is encoded as no operation"),
            (#"{"mode":"daylight","temperature":5300,"tint":16}"#, "a preset mode is not part of version 1"),
            (#"{"mode":"Custom","temperature":5300,"tint":16}"#, "case matters"),
            (#"{"mode":"","temperature":5300,"tint":16}"#, "empty mode"),
            (#"{"mode":1,"temperature":5300,"tint":16}"#, "numeric mode"),
            (#"{"mode":null,"temperature":5300,"tint":16}"#, "null mode"),
            (#"{"mode":"custom","temperature":1999,"tint":16}"#, "below 2000 K"),
            (#"{"mode":"custom","temperature":50001,"tint":16}"#, "above 50000 K"),
            (#"{"mode":"custom","temperature":0,"tint":16}"#, "zero kelvin"),
            (#"{"mode":"custom","temperature":-5300,"tint":16}"#, "negative kelvin"),
            (#"{"mode":"custom","temperature":5300,"tint":151}"#, "tint above range"),
            (#"{"mode":"custom","temperature":5300,"tint":-151}"#, "tint below range"),
            (#"{"mode":"custom","temperature":5300.5,"tint":16}"#, "fractional temperature"),
            (#"{"mode":"custom","temperature":5300.0,"tint":16}"#, "integer spelled as a fraction"),
            (#"{"mode":"custom","temperature":5.3e3,"tint":16}"#, "exponent"),
            (#"{"mode":"custom","temperature":5300,"tint":16.25}"#, "fractional tint"),
            (#"{"mode":"custom","temperature":"5300","tint":16}"#, "string temperature"),
            (#"{"mode":"custom","temperature":5300,"tint":"16"}"#, "string tint"),
            (#"{"mode":"custom","temperature":true,"tint":16}"#, "boolean"),
            (#"{"mode":"custom","temperature":null,"tint":16}"#, "null"),
            (#"{"mode":"custom","temperature":5300}"#, "missing tint"),
            (#"{"mode":"custom","tint":16}"#, "missing temperature"),
            (#"{"temperature":5300,"tint":16}"#, "missing mode"),
            (#"{"mode":"custom","temperature":5300,"tint":16,"x":0.33,"y":0.35}"#, "extra keys"),
            (#"{"mode":"custom","temperature":5300,"tint":16,"neutralChromaticity":[0.33,0.35]}"#, "an extra provider key"),
            (#"{}"#, "no keys"),
            (#"["custom",5300,16]"#, "array"),
            (#""custom""#, "string"),
            (#"null"#, "null params"),
            (#"{"mode":"custom","temperature":9223372036854775807,"tint":16}"#, "Int64 max"),
            (#"{"mode":"custom","temperature":5300,"tint":-9223372036854775808}"#, "Int64 min"),
        ]
        for (params, name) in cases {
            #expect(failure(Self.balance(params))?.kind == .malformed, "\(name)")
        }
        #expect(failure(Self.balance(#"{"mode":"asShot","temperature":5300,"tint":16}"#))?.reason == "whiteBalance As Shot is encoded as no operation")
        #expect(failure(Self.balance(#"{"mode":"custom","temperature":1999,"tint":16}"#))?.reason == "whiteBalance temperature is outside 2000...50000")
        #expect(failure(Self.balance(#"{"mode":"custom","temperature":5300,"tint":151}"#))?.reason == "whiteBalance tint is outside -150...150")
        #expect(failure(Self.balance(#"{"mode":"custom","temperature":5300.5,"tint":16}"#))?.reason == "whiteBalance temperature must be an integer")
        #expect(failure(Self.balance(version: "2"))?.kind == .unsupported, "a later whiteBalance version needs a newer build")
        #expect(failure(Self.balance(version: "2"))?.reason == "operation whiteBalance version 2 is not available in this build")
        #expect(failure(Self.balance(version: "0"))?.kind == .malformed)
        #expect(failure(#"{"id":"whiteBalance","params":{"mode":"custom","temperature":5300,"tint":16},"version":1,"x":1}"#)?.kind == .malformed)
        #expect(failure(#"{"id":"whiteBalance","version":1}"#)?.kind == .malformed, "no params key")
    }

    @Test("Order, duplicates and the graph gate: first in the list, once, never under graph 1")
    func orderAndGate() {
        #expect(failure(Self.exposure + "," + Self.balance())?.reason == "operations are not in the graph order")
        #expect(failure(Self.tone + "," + Self.balance())?.reason == "operations are not in the graph order")
        #expect(failure(Self.balance() + "," + Self.balance())?.reason == "whiteBalance appears twice")
        #expect(failure(Self.balance() + "," + Self.balance(#"{"mode":"auto","temperature":4850,"tint":9}"#))?.kind == .malformed)
        #expect(failure(Self.balance() + "," + Self.balance(version: "9"))?.kind == .malformed, "a duplicate with an unknown version is still a duplicate")
        #expect(failure(Self.balance(), graph: "1")?.reason == "whiteBalance is not an operation of graph 1")
        // A malformed white balance wins over a later unsupported operation; a valid one does not hide it.
        // Batch B1-J: S17d and S18a made defringe and cameraLook available and dehaze precedes this operation, so no reserved
        // kind comes after it any more: the later unsupported operation is a version this build does not parse (grain v2).
        let reserved = #"{"id":"grain","params":{},"version":2}"#
        #expect(failure(Self.balance(#"{"mode":"custom","temperature":1,"tint":0}"#) + "," + reserved)?.kind == .malformed)
        #expect(failure(Self.balance() + "," + reserved)?.kind == .unsupported)
        #expect(failure(Self.balance() + "," + reserved)?.reason == "operation grain version 2 is not available in this build")
    }

    // MARK: Fixtures

    struct Golden: Decodable {
        struct Balance: Decodable {
            let mode: String
            let temperature: Int
            let tint: Int
        }

        struct Fixture: Decodable {
            let name: String
            let bytes: String
            let graphVersion: UInt32
            let exposureHundredths: Int
            let tone: S09RecipeDecoderTests.Golden.Tone
            let whiteBalance: Balance?
        }

        let asset: String
        let fixtures: [Fixture]
    }

    @Test("U-REC: every S08 golden recipe decodes to exactly its recorded content, white balance first")
    func goldenRecipes() throws {
        let golden = try JSONDecoder().decode(Golden.self, from: Data(contentsOf: S09RecipeDecoderTests.fixtureURL("recipes/s08-golden.json")))
        #expect(golden.fixtures.count >= 10)
        for fixture in golden.fixtures {
            let parsed = try RecipeDecoder.decode(Array(fixture.bytes.utf8), expectedAssetID: golden.asset)
            #expect(parsed.graphVersion == fixture.graphVersion, "\(fixture.name)")
            var expected: [ParsedOperation] = []
            if let balance = fixture.whiteBalance {
                expected.append(.whiteBalance(mode: balance.mode, temperature: balance.temperature, tint: balance.tint))
            }
            if fixture.exposureHundredths != 0 { expected.append(.exposure(hundredths: fixture.exposureHundredths)) }
            let tone = fixture.tone
            if [tone.contrast, tone.highlights, tone.shadows, tone.whites, tone.blacks].contains(where: { $0 != 0 }) {
                expected.append(.basicTone(contrast: tone.contrast, highlights: tone.highlights, shadows: tone.shadows, whites: tone.whites,
                                           blacks: tone.blacks))
            }
            #expect(parsed.operations == expected, "\(fixture.name)")
            #expect(S08RecipeInvariants.violations(parsed) == 0 && G3RecipeInvariants.violations(parsed) == 0
                && S09RecipeInvariants.violations(parsed) == 0, "\(fixture.name)")
        }
    }

    struct SeedExpectations: Decodable {
        struct Seed: Decodable {
            let bytes: String
            let parser: String
        }

        let seeds: [String: Seed]
    }

    @Test("Every S08 fuzz seed is the committed file and has its listed outcome (ok, malformed or unsupported)")
    func seedOutcomes() throws {
        let expectations = try JSONDecoder().decode(SeedExpectations.self, from: Data(contentsOf: S09RecipeDecoderTests.fixtureURL("recipes/s08-seed-expect.json")))
        #expect(expectations.seeds.count == 20)
        var outcomes: [String: Int] = [:]
        for (name, seed) in expectations.seeds.sorted(by: { $0.key < $1.key }) {
            let committed = try Data(contentsOf: S09RecipeDecoderTests.fixtureURL("fuzz-seeds/recipe/\(name)"))
            #expect(committed == Data(seed.bytes.utf8), "\(name): the seed file is the fixture's bytes")
            let observed: String
            do {
                let parsed = try RecipeDecoder.decode([UInt8](committed), expectedAssetID: Self.asset)
                observed = "ok"
                #expect(S08RecipeInvariants.violations(parsed) == 0 && G3RecipeInvariants.violations(parsed) == 0, "\(name)")
            } catch {
                observed = ((error as Any) as? ParseFailure)?.kind.rawValue ?? "other"
            }
            #expect(observed == seed.parser, "\(name)")
            outcomes[observed, default: 0] += 1
        }
        #expect(outcomes["ok", default: 0] >= 5 && outcomes["malformed", default: 0] >= 10 && outcomes["unsupported", default: 0] >= 2, "\(outcomes)")
    }

    @Test("The invariant checker itself objects to what the decoder must never return")
    func invariantChecker() {
        func recipe(_ operations: [ParsedOperation], graph: UInt32 = 3) -> ParsedRecipe {
            ParsedRecipe(schemaVersion: 1, graphVersion: graph, sourceAssetID: Self.asset, providerConfig: .providerDefault(kind: "cameraRaw"),
                         operations: operations, acceptedArtifacts: [])
        }
        let good = ParsedOperation.whiteBalance(mode: "custom", temperature: 5300, tint: 16)
        #expect(S08RecipeInvariants.violations(recipe([good])) == 0)
        #expect(S08RecipeInvariants.violations(recipe([good, .exposure(hundredths: 37)])) == 0)
        #expect(S08RecipeInvariants.violations(recipe([.exposure(hundredths: 37), good])) > 0, "not first")
        #expect(S08RecipeInvariants.violations(recipe([good, good])) > 0, "twice")
        #expect(S08RecipeInvariants.violations(recipe([good], graph: 1)) > 0, "graph 1")
        #expect(S08RecipeInvariants.violations(recipe([.whiteBalance(mode: "asShot", temperature: 5300, tint: 16)])) > 0)
        #expect(S08RecipeInvariants.violations(recipe([.whiteBalance(mode: "custom", temperature: 1999, tint: 16)])) > 0)
        #expect(S08RecipeInvariants.violations(recipe([.whiteBalance(mode: "custom", temperature: 5300, tint: 151)])) > 0)
        #expect(S09RecipeInvariants.violations(recipe([.exposure(hundredths: 37), good])) > 0, "the S09 checker sees the order too")
    }
}
