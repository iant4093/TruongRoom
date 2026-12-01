import Foundation
import PhotoParsers
import Testing

/// The invariants of a decoded `crop` v1 operation (S16 brief section 1), written without the
/// decoder's own checks. Used by the golden, seed and mutation tests here and mirrored by the
/// libFuzzer target `FuzzRecipeDecoder`.
enum S16RecipeInvariants {
    static func greatestCommonDivisor(_ a: Int, _ b: Int) -> Int {
        var x = a, y = b
        while y != 0 { (x, y) = (y, x % y) }
        return x
    }

    static func violations(_ parsed: ParsedRecipe) -> Int {
        var violations = 0
        var crops = 0
        for (index, operation) in parsed.operations.enumerated() {
            guard case .crop(let crop) = operation else { continue }
            crops += 1
            if parsed.graphVersion < 3 { violations += 1 }
            // Of the operations this build reads, crop is the last in the canonical order.
            if index != parsed.operations.count - 1 { violations += 1 }
            if !(crop.left >= 0 && crop.left < crop.right && crop.right <= 1_000_000) { violations += 1 }
            if !(crop.top >= 0 && crop.top < crop.bottom && crop.bottom <= 1_000_000) { violations += 1 }
            if abs(crop.angleHundredths) > 4500 { violations += 1 }
            if !(0...3).contains(crop.quarterTurns) { violations += 1 }
            if case .ratio(let width, let height) = crop.aspect {
                if !(1...9999).contains(width) || !(1...9999).contains(height) || greatestCommonDivisor(width, height) != 1 { violations += 1 }
            }
            let isDefault = crop.left == 0 && crop.top == 0 && crop.right == 1_000_000 && crop.bottom == 1_000_000 && crop.angleHundredths == 0
                && crop.aspect == .original && crop.quarterTurns == 0 && !crop.flipH && !crop.constrain
            if isDefault { violations += 1 }
        }
        if crops > 1 { violations += 1 }
        return violations
    }
}

/// The S16 fixtures written by Tests/Fixtures/recipes/make_recipe_fixtures.py, independently of
/// the Swift decoder.
struct S16ParserGolden: Decodable {
    struct Values: Decodable {
        let left: Int
        let top: Int
        let right: Int
        let bottom: Int
        let angleHundredths: Int
        /// "free", "original" or "WxH".
        let aspect: String
        let quarterTurns: Int
        let flipH: Bool
        let constrain: Bool

        var parsed: ParsedCrop {
            let parsedAspect: ParsedCrop.Aspect
            switch aspect {
            case "free": parsedAspect = .free
            case "original": parsedAspect = .original
            default:
                let terms = aspect.split(separator: "x").compactMap { Int($0) }
                parsedAspect = .ratio(width: terms[0], height: terms[1])
            }
            return ParsedCrop(left: left, top: top, right: right, bottom: bottom, angleHundredths: angleHundredths, aspect: parsedAspect,
                              quarterTurns: quarterTurns, flipH: flipH, constrain: constrain)
        }
    }

    struct Recipe: Decodable {
        let name: String
        let bytes: String
        let crop: Values
        let exposureHundredths: Int
        let withTone: Bool
    }

    struct Seed: Decodable {
        let bytes: String
        let parser: String
    }

    struct Seeds: Decodable {
        let seeds: [String: Seed]
    }

    let asset: String
    let recipes: [Recipe]

    static func load() throws -> S16ParserGolden {
        try JSONDecoder().decode(S16ParserGolden.self, from: Data(contentsOf: S09RecipeDecoderTests.fixtureURL("recipes/s16-golden.json")))
    }

    static func seeds() throws -> [String: Seed] {
        try JSONDecoder().decode(Seeds.self, from: Data(contentsOf: S09RecipeDecoderTests.fixtureURL("recipes/s16-seed-expect.json"))).seeds
    }
}

/// P-1 (parser half): `crop` v1 from untrusted recipe bytes. Exactly nine keys; edges that are
/// exact millionths with left < right and top < bottom; an angle that is an exact hundredth
/// within ±45°; an aspect that is "free", "original" or a reduced ratio; quarter turns 0…3;
/// booleans; never every field at its default; graph 3 only; last in the canonical order of the
/// operations this build reads.
@Suite("S16 RecipeDecoder: crop v1")
struct S16CropDecoderTests {
    static let asset = RecipeDecoderTests.asset

    static func crop(
        angle: String = "0", aspect: String = #""original""#, bottom: String = "1", constrain: String = "false", flipH: String = "false",
        left: String = "0", quarterTurns: String = "1", right: String = "1", top: String = "0", version: String = "1", extra: String = ""
    ) -> String {
        #"{"id":"crop","params":{"angle":\#(angle),"aspect":\#(aspect),"bottom":\#(bottom),"constrain":\#(constrain),"flipH":\#(flipH),"#
            + #""left":\#(left),"quarterTurns":\#(quarterTurns),"right":\#(right),"top":\#(top)\#(extra)},"version":\#(version)}"#
    }

    func outcome(_ operations: String, graph: String = "3") -> (kind: String, reason: String?, crop: ParsedCrop?) {
        do {
            let parsed = try RecipeDecoder.decode(RecipeDecoderTests.recipe(operations: "[\(operations)]", graph: graph), expectedAssetID: Self.asset)
            var found: ParsedCrop?
            for case .crop(let crop) in parsed.operations { found = crop }
            #expect(S16RecipeInvariants.violations(parsed) == 0 && G3RecipeInvariants.violations(parsed) == 0, "\(operations)")
            return ("ok", nil, found)
        } catch {
            let failure = (error as Any) as? ParseFailure
            return (failure?.kind.rawValue ?? "other", failure?.reason, nil)
        }
    }

    // MARK: Accepted

    @Test("Golden: every S16 golden recipe decodes to exactly its recorded crop, after exposure and basicTone")
    func goldenRecipes() throws {
        let golden = try S16ParserGolden.load()
        #expect(golden.recipes.count >= 13 && golden.asset == Self.asset)
        for fixture in golden.recipes {
            let parsed = try RecipeDecoder.decode(Array(fixture.bytes.utf8), expectedAssetID: golden.asset)
            var expected: [ParsedOperation] = []
            if fixture.exposureHundredths != 0 { expected.append(.exposure(hundredths: fixture.exposureHundredths)) }
            if fixture.withTone { expected.append(.basicTone(contrast: 12, highlights: 0, shadows: 0, whites: 0, blacks: 0)) }
            expected.append(.crop(fixture.crop.parsed))
            #expect(parsed.graphVersion == 3 && parsed.operations == expected, "\(fixture.name)")
            #expect(S16RecipeInvariants.violations(parsed) == 0 && G3RecipeInvariants.violations(parsed) == 0
                && S09RecipeInvariants.violations(parsed) == 0, "\(fixture.name)")
        }
    }

    @Test("Fields: every value of each field decodes to itself; tool-state fields alone make a crop")
    func fields() {
        #expect(RecipeDecoder.cropKeys.count == 9 && RecipeDecoder.cropUnits == 1_000_000 && RecipeDecoder.parsedOperationVersions["crop"] == [1])
        let turned = outcome(Self.crop())
        #expect(turned.kind == "ok")
        #expect(turned.crop == ParsedCrop(left: 0, top: 0, right: 1_000_000, bottom: 1_000_000, angleHundredths: 0, aspect: .original,
                                          quarterTurns: 1, flipH: false, constrain: false))
        for turns in 0...3 {
            #expect(outcome(Self.crop(flipH: "true", quarterTurns: "\(turns)")).crop?.quarterTurns == turns)
        }
        #expect(outcome(Self.crop(flipH: "true", quarterTurns: "0")).crop?.flipH == true)
        #expect(outcome(Self.crop(constrain: "true", quarterTurns: "0")).crop?.constrain == true, "constrain on alone (ADR-067: the default is off)")
        #expect(outcome(Self.crop(aspect: #""free""#, quarterTurns: "0")).crop?.aspect == .free, "aspect alone")
        #expect(outcome(Self.crop(aspect: #"{"h":5,"w":4}"#, quarterTurns: "0")).crop?.aspect == .ratio(width: 4, height: 5))
        #expect(outcome(Self.crop(aspect: #"{"h":1,"w":9999}"#)).crop?.aspect == .ratio(width: 9999, height: 1))
        #expect(outcome(Self.crop(angle: "45")).crop?.angleHundredths == 4500 && outcome(Self.crop(angle: "-45")).crop?.angleHundredths == -4500)
        #expect(outcome(Self.crop(angle: "0.01", quarterTurns: "0")).crop?.angleHundredths == 1)
        let rect = outcome(Self.crop(bottom: "0.999999", left: "1e-06", quarterTurns: "0", right: "0.5", top: "0.25")).crop
        #expect(rect?.left == 1 && rect?.top == 250_000 && rect?.right == 500_000 && rect?.bottom == 999_999)
        // After exposure and basicTone; with them in any other order it is malformed.
        let exposure = S09RecipeDecoderTests.exposure, tone = S09RecipeDecoderTests.tone()
        #expect(outcome(exposure + "," + tone + "," + Self.crop()).kind == "ok")
        #expect(outcome(Self.crop() + "," + exposure).reason == "operations are not in the graph order")
        #expect(outcome(tone + "," + Self.crop() + "," + Self.crop()).reason == "crop appears twice")
    }

    @Test("Exactness: every hundredth of a degree and sampled millionths decode to their integers as the encoder prints them; values between are malformed")
    func exactValues() {
        for hundredths in -4500...4500 {
            let text = "\(Double(hundredths) / 100)"
            #expect(outcome(Self.crop(angle: text)).crop?.angleHundredths == hundredths, "\(text)")
        }
        var rng = SplitMix64(seed: 0x5116_0001)
        var units = [0, 1, 2, 5, 10, 333_333, 500_000, 999_998, 999_999]
        for _ in 0..<2000 { units.append(Int(rng.next() % 1_000_000)) }
        for unit in units {
            let text = "\(Double(unit) / 1_000_000)"
            #expect(outcome(Self.crop(top: text)).crop?.top == unit, "\(text)")
            let between = "\((Double(unit) + 0.5) / 1_000_000)"
            let observed = outcome(Self.crop(top: between))
            #expect(observed.kind == "malformed" && observed.reason == "crop top is not an exact multiple of 0.000001", "\(between)")
        }
        #expect(outcome(Self.crop(right: "1.0")).kind == "ok", "the value decides, not the spelling (the catalog codec requires canonical bytes)")
    }

    // MARK: Rejected

    @Test("Malformed: each rule has its own reason; a later version is unsupported; graph 1 and 2 have no crop")
    func rejected() {
        let cases: [(String, String, String)] = [
            (Self.crop(quarterTurns: "0"), "malformed", "crop with every field at its default is encoded as no operation"),
            (Self.crop(left: "0.5", right: "0.5"), "malformed", "crop left is not less than right"),
            (Self.crop(left: "0.6", right: "0.4"), "malformed", "crop left is not less than right"),
            (Self.crop(bottom: "0.1", top: "0.9"), "malformed", "crop top is not less than bottom"),
            (Self.crop(right: "1.000001"), "malformed", "crop right is outside 0...1"),
            (Self.crop(left: "-0.000001"), "malformed", "crop left is outside 0...1"),
            (Self.crop(left: "0.1234567"), "malformed", "crop left is not an exact multiple of 0.000001"),
            (Self.crop(left: #""0.1""#), "malformed", "crop left must be a number"),
            (Self.crop(bottom: "null"), "malformed", "crop bottom must be a number"),
            (Self.crop(angle: "45.01"), "malformed", "crop angle is outside -45...+45 degrees"),
            (Self.crop(angle: "-90"), "malformed", "crop angle is outside -45...+45 degrees"),
            (Self.crop(angle: "1.725"), "malformed", "crop angle is not an exact multiple of 0.01 degrees"),
            (Self.crop(angle: #""1""#), "malformed", "crop angle must be a number"),
            (Self.crop(aspect: #""square""#), "malformed", #"crop aspect must be "free", "original" or {h, w}"#),
            (Self.crop(aspect: "1.5"), "malformed", #"crop aspect must be "free", "original" or {h, w}"#),
            (Self.crop(aspect: #"{"h":0,"w":1}"#), "malformed", "crop aspect terms are outside 1...9999"),
            (Self.crop(aspect: #"{"h":1,"w":10000}"#), "malformed", "crop aspect terms are outside 1...9999"),
            (Self.crop(aspect: #"{"h":4,"w":6}"#), "malformed", "crop aspect is not reduced"),
            (Self.crop(aspect: #"{"h":2.5,"w":3}"#), "malformed", "crop aspect terms must be integers"),
            (Self.crop(aspect: #"{"h":2,"w":3,"x":1}"#), "malformed", "crop aspect has 0 missing and 1 unknown keys"),
            (Self.crop(aspect: #"{"w":3}"#), "malformed", "crop aspect has 1 missing and 0 unknown keys"),
            (Self.crop(quarterTurns: "4"), "malformed", "crop quarterTurns must be an integer 0...3"),
            (Self.crop(quarterTurns: "-1"), "malformed", "crop quarterTurns must be an integer 0...3"),
            (Self.crop(quarterTurns: "1.0"), "malformed", "crop quarterTurns must be an integer 0...3"),
            (Self.crop(flipH: "1"), "malformed", "crop flipH must be a boolean"),
            (Self.crop(constrain: "null"), "malformed", "crop constrain must be a boolean"),
            (Self.crop(extra: #","perspective":0"#), "malformed", "crop params has 0 missing and 1 unknown keys"),
            (#"{"id":"crop","params":{"angle":0},"version":1}"#, "malformed", "crop params has 8 missing and 0 unknown keys"),
            (#"{"id":"crop","params":[0,0,1,1],"version":1}"#, "malformed", "crop params must be an object"),
            (Self.crop(version: "2"), "unsupported", "operation crop version 2 is not available in this build"),
        ]
        for (operation, kind, reason) in cases {
            let observed = outcome(operation)
            #expect(observed.kind == kind && observed.reason == reason, "\(operation): \(observed)")
        }
        #expect(outcome(Self.crop(right: "1e400")).kind == "limitExceeded", "a number that overflows binary64 never reaches the crop parser")
        for graph in ["1", "2"] {
            let observed = outcome(Self.crop(), graph: graph)
            #expect(observed.kind == "malformed" && observed.reason == "crop is not an operation of graph \(graph)")
        }
    }

    // MARK: Seeds and mutation

    @Test("Every S16 fuzz seed (s16-01…33) is the committed file and has its listed outcome")
    func seedOutcomes() throws {
        let seeds = try S16ParserGolden.seeds()
        #expect(seeds.count == 33)
        var counts: [String: Int] = [:]
        for (name, seed) in seeds.sorted(by: { $0.key < $1.key }) {
            let committed = try Data(contentsOf: S09RecipeDecoderTests.fixtureURL("fuzz-seeds/recipe/\(name)"))
            #expect(committed == Data(seed.bytes.utf8), "\(name): the seed file is the fixture's bytes")
            let observed: String
            do {
                let parsed = try RecipeDecoder.decode([UInt8](committed), expectedAssetID: Self.asset)
                observed = "ok"
                #expect(S16RecipeInvariants.violations(parsed) == 0 && G3RecipeInvariants.violations(parsed) == 0, "\(name)")
            } catch {
                observed = ((error as Any) as? ParseFailure)?.kind.rawValue ?? "other"
            }
            #expect(observed == seed.parser, "\(name)")
            counts[observed, default: 0] += 1
        }
        #expect(counts == ["ok": 4, "malformed": 27, "limitExceeded": 1, "unsupported": 1], "\(counts)")
    }

    @Test("T4 (crop): 50,000 seeded mutations of the crop seeds end in a recipe that keeps the crop invariants or a typed failure")
    func mutations() throws {
        let names = try S16ParserGolden.seeds().keys.sorted()
        var corpus: [[UInt8]] = []
        for name in names {
            corpus.append([UInt8](try Data(contentsOf: S09RecipeDecoderTests.fixtureURL("fuzz-seeds/recipe/\(name)"))))
        }
        var violations = 0, crops = 0
        let tally = ParserMutationTests.run(seed: 0x5EED_0016, corpus: corpus) { input in
            do {
                let parsed = try RecipeDecoder.decode(input)
                violations += S16RecipeInvariants.violations(parsed) + G3RecipeInvariants.violations(parsed) + S09RecipeInvariants.violations(parsed)
                crops += parsed.operations.contains(where: { $0.id == "crop" }) ? 1 : 0
                return nil
            } catch {
                return (error as Any) as? ParseFailure
            }
        }
        print("T4 RecipeDecoder (crop seeds) \(tally) crops=\(crops)")
        #expect(violations == 0, "\(tally)")
        #expect(tally.iterations >= ParserMutationTests.iterations || tally.seconds >= 59, "\(tally)")
        #expect(tally.rejected.values.reduce(0, +) > 0 && tally.accepted > 0 && crops > 0, "the mutations reach both outcomes: \(tally)")
    }
}
