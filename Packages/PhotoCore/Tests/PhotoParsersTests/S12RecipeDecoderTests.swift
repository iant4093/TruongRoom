import Foundation
import Testing
// Testable: the invariant checker's own test builds `ParsedRecipe` values directly.
@testable import PhotoParsers

/// The invariants of a recipe the strict decoder accepted, for the S12 operation (`colorGrade`
/// v1, graph 3 only). Used by the seeded mutation test (T4) and mirrored by the libFuzzer target
/// `FuzzRecipeDecoder`.
enum S12RecipeInvariants {
    static func violations(_ parsed: ParsedRecipe) -> Int {
        var violations = 0
        var grades = 0
        for operation in parsed.operations {
            guard case .colorGrade(let shadows, let midtones, let highlights, let global, let balance, let blending) = operation else { continue }
            if parsed.graphVersion < 3 { violations += 1 }
            let ranges = [shadows, midtones, highlights, global]
            if ranges.contains(where: { !(0...359).contains($0.hue) }) { violations += 1 }
            if ranges.contains(where: { !(0...100).contains($0.saturation) }) { violations += 1 }
            if ranges.contains(where: { abs($0.luminance) > 100 }) { violations += 1 }
            if abs(balance) > 100 || !(0...100).contains(blending) { violations += 1 }
            if ranges.allSatisfy(\.isDefault), balance == 0, blending == 50 { violations += 1 }
            grades += 1
        }
        if grades > 1 { violations += 1 }
        return violations
    }
}

/// U-REC3 (parser half) for S12: `colorGrade` v1 with its exact key sets (the operation's and
/// each range's), integer and range checks, the all-defaults rule with Blending 50, the graph-3
/// gate and the canonical order; the golden recipes and every S12 fuzz seed.
@Suite("S12 RecipeDecoder: colorGrade v1")
struct S12RecipeDecoderTests {
    static let asset = RecipeDecoderTests.asset
    static let zero = #"{"hue":0,"lum":0,"sat":0}"#

    static func range(_ hue: Int = 0, _ sat: Int = 0, _ lum: Int = 0) -> String {
        #"{"hue":\#(hue),"lum":\#(lum),"sat":\#(sat)}"#
    }

    static func params(shadows: String = zero, midtones: String = zero, highlights: String = zero, global: String = zero,
                       balance: String = "0", blending: String = "50") -> String {
        #"{"balance":\#(balance),"blending":\#(blending),"global":\#(global),"highlights":\#(highlights),"midtones":\#(midtones),"shadows":\#(shadows)}"#
    }

    /// The operator sheet's fixture: shadows (220, 20, 0), highlights (40, 25, 0), balance +20, blending 50.
    static let sheet = params(shadows: range(220, 20), highlights: range(40, 25), balance: "20")

    static func grade(_ params: String = sheet, version: String = "1") -> String {
        #"{"id":"colorGrade","params":\#(params),"version":\#(version)}"#
    }

    static func parsed(_ hue: Int = 0, _ sat: Int = 0, _ lum: Int = 0) -> ParsedGradeRange {
        ParsedGradeRange(hue: hue, saturation: sat, luminance: lum)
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

    // MARK: colorGrade v1

    @Test("colorGrade v1 decodes: the sheet's fixture, the range ends, stored-but-inert values (0.6), any member order")
    func colorGrade() throws {
        #expect(try decode(Self.grade()).operations == [
            .colorGrade(shadows: Self.parsed(220, 20), midtones: Self.parsed(), highlights: Self.parsed(40, 25), global: Self.parsed(),
                        balance: 20, blending: 50),
        ])
        let ends = Self.params(shadows: Self.range(359, 100, -100), midtones: Self.range(0, 100, 100), highlights: Self.range(359, 0, 100),
                               global: Self.range(1, 1, -1), balance: "-100", blending: "0")
        #expect(try decode(Self.grade(ends)).operations == [
            .colorGrade(shadows: Self.parsed(359, 100, -100), midtones: Self.parsed(0, 100, 100), highlights: Self.parsed(359, 0, 100),
                        global: Self.parsed(1, 1, -1), balance: -100, blending: 0),
        ])
        // Stored without rendering: a hue at saturation 0, a Balance alone, a Blending alone.
        #expect(try decode(Self.grade(Self.params(shadows: Self.range(215)))).operations.count == 1, "a hue at saturation 0 is stored")
        #expect(try decode(Self.grade(Self.params(balance: "35"))).operations.count == 1, "a Balance alone is stored")
        #expect(try decode(Self.grade(Self.params(blending: "100"))).operations
            == [.colorGrade(shadows: Self.parsed(), midtones: Self.parsed(), highlights: Self.parsed(), global: Self.parsed(), balance: 0,
                            blending: 100)], "a Blending other than 50 is stored (an imported photo keeps its own)")
        #expect(try decode(Self.grade(Self.params(blending: "0"))).operations.count == 1, "Blending 0 is not the default")
        // The parser reads members by key (the writer's re-encode gate requires the sorted spelling).
        let unsorted = #"{"shadows":{"sat":20,"hue":220,"lum":0},"midtones":\#(Self.zero),"highlights":{"lum":0,"sat":25,"hue":40},"#
            + #""global":\#(Self.zero),"blending":50,"balance":20}"#
        let fromUnsorted = try decode(Self.grade(unsorted)).operations
        let fromSorted = try decode(Self.grade()).operations
        #expect(fromUnsorted == fromSorted)
        #expect(RecipeDecoder.colorGradeKeys == ["balance", "blending", "global", "highlights", "midtones", "shadows"])
        #expect(RecipeDecoder.colorGradeRangeKeys == ["hue", "lum", "sat"] && RecipeDecoder.colorGradeDefaultBlending == 50)
        #expect(RecipeDecoder.graphSlot("colorGrade") == 12 && RecipeDecoder.parsedOperationVersions["colorGrade"] == [1])
    }

    @Test("colorGrade rejections: every value at its default, ranges, non-integers, key sets, wrong types, later version")
    func rejections() {
        let good = Self.range(220, 20)
        let cases: [(String, String)] = [
            (Self.params(), "every value at its default (blending 50)"),
            (Self.params(shadows: Self.range(360, 20)), "hue 360"),
            (Self.params(shadows: Self.range(-1, 20)), "negative hue"),
            (Self.params(highlights: Self.range(40, 101)), "saturation above range"),
            (Self.params(midtones: Self.range(0, -1)), "negative saturation"),
            (Self.params(shadows: good, global: Self.range(0, 0, 101)), "luminance above range"),
            (Self.params(shadows: Self.range(220, 20, -101)), "luminance below range"),
            (Self.params(shadows: good, balance: "101"), "balance above range"),
            (Self.params(shadows: good, balance: "-101"), "balance below range"),
            (Self.params(shadows: good, blending: "101"), "blending above range"),
            (Self.params(shadows: good, blending: "-1"), "negative blending"),
            (Self.params(shadows: #"{"hue":220.5,"lum":0,"sat":20}"#), "fraction"),
            (Self.params(shadows: #"{"hue":220.0,"lum":0,"sat":20}"#), "integer spelled as a fraction"),
            (Self.params(shadows: #"{"hue":2.2e2,"lum":0,"sat":20}"#), "exponent"),
            (Self.params(shadows: #"{"hue":"220","lum":0,"sat":20}"#), "string"),
            (Self.params(shadows: #"{"hue":null,"lum":0,"sat":20}"#), "null"),
            (Self.params(shadows: #"{"hue":true,"lum":0,"sat":20}"#), "boolean"),
            (Self.params(shadows: good, balance: #""20""#), "balance as a string"),
            (Self.params(shadows: good, blending: "50.5"), "blending as a fraction"),
            (Self.params(shadows: #"{"hue":220,"sat":20}"#), "a range without lum"),
            (Self.params(shadows: #"{"chroma":3,"hue":220,"lum":0,"sat":20}"#), "a range with an extra key"),
            (Self.params(shadows: "[220,20,0]"), "a range as a list"),
            (Self.params(shadows: "220"), "a range as a number"),
            (Self.params(shadows: "null"), "a range as null"),
            (Self.params(shadows: "{}"), "a range with no keys"),
            (#"{"balance":20,"blending":50,"global":\#(Self.zero),"highlights":\#(Self.zero),"shadows":\#(good)}"#, "missing midtones"),
            (#"{"balance":20,"global":\#(Self.zero),"highlights":\#(Self.zero),"midtones":\#(Self.zero),"shadows":\#(good)}"#, "missing blending"),
            (#"{"balance":20,"blending":50,"global":\#(Self.zero),"highlights":\#(Self.zero),"midtones":\#(Self.zero),"shadows":\#(good),"wheel":1}"#,
             "extra key"),
            ("{}", "no keys"),
            ("[15,100]", "array"),
            ("15", "number"),
            (Self.params(shadows: #"{"hue":9223372036854775807,"lum":0,"sat":20}"#), "Int64 max"),
        ]
        for (params, name) in cases {
            #expect(failure(Self.grade(params))?.kind == .malformed, "\(name)")
        }
        #expect(failure(Self.grade(Self.params()))?.reason == "colorGrade with every value at its default is encoded as no operation")
        #expect(failure(Self.grade(Self.params(shadows: Self.range(360, 20))))?.reason == "colorGrade shadows hue is outside 0...359")
        #expect(failure(Self.grade(Self.params(shadows: good, blending: "101")))?.reason == "colorGrade blending is outside 0...100")
        // Blending 0 with everything else 0 is NOT the default (the default is 50): it decodes.
        #expect(failure(Self.grade(Self.params(blending: "0"))) == nil)
        #expect(failure(Self.grade(version: "2"))?.kind == .unsupported, "a later colorGrade version needs a newer build")
        #expect(failure(Self.grade(version: "2"))?.reason == "operation colorGrade version 2 is not available in this build")
        #expect(failure(Self.grade(version: "0"))?.kind == .malformed)
        #expect(failure(#"{"id":"colorGrade","params":\#(Self.sheet),"version":1,"x":1}"#)?.kind == .malformed)
    }

    // MARK: Graph gate and order

    @Test("Graph gate: colorGrade is an operation of graph 3 only; under graph 1 or 2 it is malformed")
    func graphGate() {
        for graph in ["1", "2"] {
            #expect(failure(Self.grade(), graph: graph)?.kind == .malformed, "colorGrade under graph \(graph)")
            #expect(failure(Self.grade(), graph: graph)?.reason == "colorGrade is not an operation of graph \(graph)")
        }
        #expect(failure(Self.grade(), graph: "3") == nil)
    }

    @Test("Canonical order: … presence → (toneCurve) → colorMixer → colorGrade → (sharpen); any other order or a duplicate is malformed")
    func orderAndDuplicates() throws {
        let exposure = S09RecipeDecoderTests.exposure, tone = S09RecipeDecoderTests.tone()
        let presence = S10RecipeDecoderTests.presence(), mixer = S10RecipeDecoderTests.mixer()
        #expect(try decode([exposure, tone, presence, mixer, Self.grade()].joined(separator: ",")).operations.map(\.id)
            == ["exposure", "basicTone", "presence", "colorMixer", "colorGrade"])
        #expect(failure(Self.grade() + "," + mixer)?.reason == "operations are not in the graph order")
        #expect(failure(Self.grade() + "," + presence)?.reason == "operations are not in the graph order")
        #expect(failure(Self.grade() + "," + exposure)?.reason == "operations are not in the graph order")
        #expect(failure(Self.grade() + "," + Self.grade())?.reason == "colorGrade appears twice")
        // A duplicate is malformed even when the second one has a version nobody knows.
        #expect(failure(Self.grade() + "," + Self.grade(version: "9"))?.kind == .malformed)
        // The sharpen slot after it is declared and still unavailable (S13): unsupported, never skipped; a
        // fault in the colorGrade operation next to it still wins.
        // Batch B1-J: S17d and S18a made defringe and cameraLook available and dehaze precedes this operation, so no reserved
        // kind comes after it any more: the later unsupported operation is a version this build does not parse (grain v2).
        let reserved = #"{"id":"grain","params":{},"version":2}"#
        #expect(failure(Self.grade() + "," + reserved)?.kind == .unsupported)
        #expect(failure(Self.grade() + "," + reserved)?.reason == "operation grain version 2 is not available in this build")
        #expect(failure(Self.grade(Self.params()) + "," + reserved)?.kind == .malformed)
    }

    // MARK: Fixtures

    struct Golden: Decodable {
        struct RangeValues: Decodable {
            let hue: Int
            let sat: Int
            let lum: Int

            var parsed: ParsedGradeRange { ParsedGradeRange(hue: hue, saturation: sat, luminance: lum) }
        }

        struct Grade: Decodable {
            let shadows: RangeValues
            let midtones: RangeValues
            let highlights: RangeValues
            let global: RangeValues
            let balance: Int
            let blending: Int
        }

        struct Fixture: Decodable {
            let name: String
            let bytes: String
            let graphVersion: UInt32
            let exposureHundredths: Int
            let tone: S09RecipeDecoderTests.Golden.Tone
            let presence: S10RecipeDecoderTests.Golden.Presence
            let mixer: S10RecipeDecoderTests.Golden.Mixer
            let grade: Grade
            let gradeNode: Bool
            let kinds: [String]
        }

        let asset: String
        let recipes: [Fixture]
    }

    @Test("U-REC3: every golden S12 recipe decodes to exactly its recorded content, in the canonical order")
    func goldenRecipes() throws {
        let golden = try JSONDecoder().decode(Golden.self, from: Data(contentsOf: S09RecipeDecoderTests.fixtureURL("recipes/s12-golden.json")))
        #expect(golden.recipes.count >= 12)
        let zeros = [Int](repeating: 0, count: 8)
        for fixture in golden.recipes {
            let parsed = try RecipeDecoder.decode(Array(fixture.bytes.utf8), expectedAssetID: golden.asset)
            #expect(parsed.graphVersion == 3 && fixture.graphVersion == 3, "\(fixture.name)")
            var expected: [ParsedOperation] = []
            if fixture.exposureHundredths != 0 { expected.append(.exposure(hundredths: fixture.exposureHundredths)) }
            let tone = fixture.tone
            if [tone.contrast, tone.highlights, tone.shadows, tone.whites, tone.blacks].contains(where: { $0 != 0 }) {
                expected.append(.basicTone(contrast: tone.contrast, highlights: tone.highlights, shadows: tone.shadows, whites: tone.whites,
                                           blacks: tone.blacks))
            }
            if fixture.presence.saturation != 0 || fixture.presence.vibrance != 0 {
                expected.append(.presence(saturation: fixture.presence.saturation, vibrance: fixture.presence.vibrance))
            }
            let mixer = fixture.mixer
            if mixer.mode != "color" || [mixer.hue, mixer.saturation, mixer.luminance, mixer.gray].contains(where: { $0 != zeros }) {
                expected.append(.colorMixer(mode: mixer.mode, hue: mixer.hue, saturation: mixer.saturation, luminance: mixer.luminance,
                                            gray: mixer.gray))
            }
            let grade = fixture.grade
            #expect(fixture.kinds.contains("colorGrade"), "\(fixture.name): every S12 golden carries the operation")
            expected.append(.colorGrade(shadows: grade.shadows.parsed, midtones: grade.midtones.parsed, highlights: grade.highlights.parsed,
                                        global: grade.global.parsed, balance: grade.balance, blending: grade.blending))
            #expect(parsed.operations == expected && parsed.operations.map(\.id) == fixture.kinds, "\(fixture.name)")
            #expect(S12RecipeInvariants.violations(parsed) == 0 && S10RecipeInvariants.violations(parsed) == 0
                && G3RecipeInvariants.violations(parsed) == 0 && S09RecipeInvariants.violations(parsed) == 0, "\(fixture.name)")
        }
        // The fixtures cover both sides of the recipe/render identity rule.
        #expect(golden.recipes.contains { !$0.gradeNode } && golden.recipes.contains { $0.gradeNode })
    }

    @Test("Every S12 fuzz seed is the committed file and has its listed outcome (ok, malformed or unsupported)")
    func seedOutcomes() throws {
        let expectations = try JSONDecoder().decode(
            S10RecipeDecoderTests.SeedExpectations.self, from: Data(contentsOf: S09RecipeDecoderTests.fixtureURL("recipes/s12-seed-expect.json"))
        )
        #expect(expectations.seeds.count == 29)
        var outcomes: [String: Int] = [:]
        for (name, seed) in expectations.seeds.sorted(by: { $0.key < $1.key }) {
            #expect(name.hasPrefix("s12-"), "\(name)")
            let committed = try Data(contentsOf: S09RecipeDecoderTests.fixtureURL("fuzz-seeds/recipe/\(name)"))
            #expect(committed == Data(seed.bytes.utf8), "\(name): the seed file is the fixture's bytes")
            let observed: String
            do {
                let parsed = try RecipeDecoder.decode([UInt8](committed), expectedAssetID: Self.asset)
                observed = "ok"
                #expect(S12RecipeInvariants.violations(parsed) == 0 && G3RecipeInvariants.violations(parsed) == 0, "\(name)")
            } catch {
                observed = ((error as Any) as? ParseFailure)?.kind.rawValue ?? "other"
            }
            #expect(observed == seed.parser, "\(name)")
            outcomes[observed, default: 0] += 1
        }
        #expect(outcomes["ok", default: 0] == 6 && outcomes["malformed", default: 0] == 21 && outcomes["unsupported", default: 0] == 2, "\(outcomes)")
    }

    @Test("The G3 sample of colorGrade (seed 31) decodes now that the slot is filled")
    func filledSample() throws {
        let committed = try Data(contentsOf: S09RecipeDecoderTests.fixtureURL("fuzz-seeds/recipe/31-graph3-colorGrade.json"))
        let parsed = try RecipeDecoder.decode([UInt8](committed), expectedAssetID: Self.asset)
        #expect(parsed.operations == [
            .colorGrade(shadows: Self.parsed(215, 5), midtones: Self.parsed(), highlights: Self.parsed(47, 5), global: Self.parsed(),
                        balance: 15, blending: 100),
        ])
    }

    @Test("The invariant checker itself: it finds a graph, range, identity and duplicate violation")
    func invariantsFindFaults() {
        func recipe(_ operations: [ParsedOperation], graph: UInt32 = 3) -> ParsedRecipe {
            ParsedRecipe(schemaVersion: 1, graphVersion: graph, sourceAssetID: Self.asset, providerConfig: .providerDefault(kind: "cameraRaw"),
                         operations: operations, acceptedArtifacts: [])
        }
        func grade(shadows: ParsedGradeRange = Self.parsed(220, 20), balance: Int = 0, blending: Int = 50) -> ParsedOperation {
            .colorGrade(shadows: shadows, midtones: Self.parsed(), highlights: Self.parsed(), global: Self.parsed(), balance: balance,
                        blending: blending)
        }
        #expect(S12RecipeInvariants.violations(recipe([grade()])) == 0)
        #expect(S12RecipeInvariants.violations(recipe([grade(shadows: Self.parsed(), blending: 100)])) == 0, "a stored Blending is not a default")
        #expect(S12RecipeInvariants.violations(recipe([grade()], graph: 2)) == 1)
        #expect(S12RecipeInvariants.violations(recipe([grade(shadows: Self.parsed())])) == 1, "every value at its default")
        #expect(S12RecipeInvariants.violations(recipe([grade(shadows: Self.parsed(360, 20))])) == 1)
        #expect(S12RecipeInvariants.violations(recipe([grade(shadows: Self.parsed(0, 101))])) == 1)
        #expect(S12RecipeInvariants.violations(recipe([grade(shadows: Self.parsed(0, 20, -101))])) == 1)
        #expect(S12RecipeInvariants.violations(recipe([grade(balance: 101)])) == 1)
        #expect(S12RecipeInvariants.violations(recipe([grade(blending: -1)])) == 1)
        #expect(S12RecipeInvariants.violations(recipe([grade(), grade()])) == 1, "duplicate")
    }
}
