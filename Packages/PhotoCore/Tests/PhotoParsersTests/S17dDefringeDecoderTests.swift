import Foundation
import PhotoParsers
import Testing

/// The invariants of a decoded `defringe` v1 operation (S17d), written without the decoder's own
/// checks; mirrored by the libFuzzer target `FuzzRecipeDecoder`.
enum S17dRecipeInvariants {
    static func violations(_ parsed: ParsedRecipe) -> Int {
        var violations = 0, count = 0, effectsBefore = 0
        for operation in parsed.operations {
            switch operation {
            case .defringe(let defringe):
                count += 1
                // Graph 3 only; after the geometry contributors (the canonical order puts it after
                // crop) and before the two effects.
                if parsed.graphVersion < 3 || effectsBefore > 0 { violations += 1 }
                if !(0...20).contains(defringe.purpleAmount) || !(0...20).contains(defringe.greenAmount) { violations += 1 }
                for hue in [defringe.purpleHueLo, defringe.purpleHueHi, defringe.greenHueLo, defringe.greenHueHi] where !(0...100).contains(hue) {
                    violations += 1
                }
                if defringe.purpleHueLo > defringe.purpleHueHi || defringe.greenHueLo > defringe.greenHueHi { violations += 1 }
                if [defringe.purpleAmount, defringe.purpleHueLo, defringe.purpleHueHi, defringe.greenAmount, defringe.greenHueLo, defringe.greenHueHi]
                    == [0, 30, 70, 0, 40, 60] { violations += 1 }
            case .postCropVignette, .grain:
                effectsBefore += 1
            default:
                // Every other operation sits before defringe.
                if count > 0 { violations += 1 }
            }
        }
        if count > 1 { violations += 1 }
        return violations
    }
}

/// Tests/Fixtures/recipes/s17d-golden.json and s17d-seed-expect.json (make_recipe_fixtures.py).
struct S17dParserGolden: Decodable {
    struct Params: Decodable, Hashable {
        let purpleAmount: Int
        let purpleHueLo: Int
        let purpleHueHi: Int
        let greenAmount: Int
        let greenHueLo: Int
        let greenHueHi: Int
    }

    struct Recipe: Decodable {
        let name: String
        let bytes: String
        let kinds: [String]
        let defringe: Params
    }

    struct Seed: Decodable {
        let bytes: String
        let parser: String
    }

    struct Seeds: Decodable {
        let seeds: [String: Seed]
    }

    let asset: String
    let defaults: Params
    let recipes: [Recipe]

    static func load() throws -> S17dParserGolden {
        try JSONDecoder().decode(S17dParserGolden.self, from: Data(contentsOf: S09RecipeDecoderTests.fixtureURL("recipes/s17d-golden.json")))
    }

    static func seeds() throws -> [String: Seed] {
        try JSONDecoder().decode(Seeds.self, from: Data(contentsOf: S09RecipeDecoderTests.fixtureURL("recipes/s17d-seed-expect.json"))).seeds
    }
}

/// S17d parser: `defringe` v1 from untrusted recipe bytes — exactly the six integers, amounts 0…20,
/// hue endpoints 0…100 with each colour's HueLo not above its HueHi; every field at its default is
/// malformed (no operation).
@Suite("S17d RecipeDecoder: defringe v1")
struct S17dDefringeDecoderTests {
    static let asset = RecipeDecoderTests.asset

    func outcome(_ operations: String, graph: String = "3") -> (kind: String, reason: String?, parsed: ParsedRecipe?) {
        do {
            let parsed = try RecipeDecoder.decode(RecipeDecoderTests.recipe(operations: "[\(operations)]", graph: graph), expectedAssetID: Self.asset)
            return ("ok", nil, parsed)
        } catch {
            let failure = (error as Any) as? ParseFailure
            return (failure?.kind.rawValue ?? "other", failure?.reason, nil)
        }
    }

    /// The six numbers of a decoded operation, in the rows' order (the struct has no public initializer).
    static func numbers(_ parsed: ParsedDefringe) -> [Int] {
        [parsed.purpleAmount, parsed.purpleHueLo, parsed.purpleHueHi, parsed.greenAmount, parsed.greenHueLo, parsed.greenHueHi]
    }

    static func defringe(_ params: String, version: String = "1") -> String {
        #"{"id":"defringe","params":\#(params),"version":\#(version)}"#
    }

    /// The six fields with some changed (the default text otherwise), keys in sorted order.
    static func params(purpleAmount: String = "0", purpleHueLo: String = "30", purpleHueHi: String = "70", greenAmount: String = "0",
                       greenHueLo: String = "40", greenHueHi: String = "60") -> String {
        #"{"greenAmount":\#(greenAmount),"greenHueHi":\#(greenHueHi),"greenHueLo":\#(greenHueLo),"purpleAmount":\#(purpleAmount),"purpleHueHi":\#(purpleHueHi),"purpleHueLo":\#(purpleHueLo)}"#
    }

    @Test("The table: defringe is declared at graph 3 after crop and before postCropVignette, with a version-1 parser")
    func table() throws {
        let entry = try #require(RecipeOperationTable.entry("defringe"))
        let crop = try #require(RecipeOperationTable.entry("crop")), vignette = try #require(RecipeOperationTable.entry("postCropVignette"))
        #expect(entry.firstGraphVersion == 3 && entry.order == crop.order + 1 && entry.order + 1 == vignette.order)
        #expect(RecipeDecoder.parsedOperationVersions["defringe"] == [1])
        #expect(RecipeDecoder.defringeKeys == ["greenAmount", "greenHueHi", "greenHueLo", "purpleAmount", "purpleHueHi", "purpleHueLo"])
        #expect(Self.numbers(RecipeDecoder.defringeDefaults) == [0, 30, 70, 0, 40, 60])
        #expect(RecipeDecoder.defringeAmountMaximum == 20 && RecipeDecoder.defringeHueMaximum == 100)
    }

    @Test("Goldens decode to exactly their recorded values, in the canonical order")
    func goldens() throws {
        let golden = try S17dParserGolden.load()
        #expect(golden.recipes.count >= 9)
        let defaults = RecipeDecoder.defringeDefaults
        #expect(golden.defaults == S17dParserGolden.Params(
            purpleAmount: defaults.purpleAmount, purpleHueLo: defaults.purpleHueLo, purpleHueHi: defaults.purpleHueHi,
            greenAmount: defaults.greenAmount, greenHueLo: defaults.greenHueLo, greenHueHi: defaults.greenHueHi
        ), "the generator's defaults are the decoder's")
        for fixture in golden.recipes {
            let parsed = try RecipeDecoder.decode(Array(fixture.bytes.utf8), expectedAssetID: golden.asset)
            #expect(parsed.operations.map(\.id) == fixture.kinds, "\(fixture.name)")
            var seen = false
            for operation in parsed.operations {
                guard case .defringe(let decoded) = operation else { continue }
                seen = true
                let wanted = [fixture.defringe.purpleAmount, fixture.defringe.purpleHueLo, fixture.defringe.purpleHueHi,
                              fixture.defringe.greenAmount, fixture.defringe.greenHueLo, fixture.defringe.greenHueHi]
                #expect(Self.numbers(decoded) == wanted, "\(fixture.name)")
            }
            #expect(seen, "\(fixture.name)")
            #expect(S17dRecipeInvariants.violations(parsed) == 0 && G3RecipeInvariants.violations(parsed) == 0, "\(fixture.name)")
        }
    }

    @Test("Seeds: each s17d seed's outcome is the fixture's, and the file is the fixture's bytes")
    func seeds() throws {
        let seeds = try S17dParserGolden.seeds()
        #expect(seeds.count >= 30 && seeds.keys.allSatisfy { $0.hasPrefix("s17d-") })
        #expect(seeds.values.filter { $0.parser != "ok" }.count >= 20, "at least 20 rejections")
        for (name, seed) in seeds.sorted(by: { $0.key < $1.key }) {
            let committed = try Data(contentsOf: S09RecipeDecoderTests.fixtureURL("fuzz-seeds/recipe/\(name)"))
            #expect(committed == Data(seed.bytes.utf8), "\(name): the seed file is the fixture's bytes")
            let kind: String
            do {
                let parsed = try RecipeDecoder.decode([UInt8](committed), expectedAssetID: Self.asset)
                #expect(S17dRecipeInvariants.violations(parsed) == 0, "\(name)")
                kind = "ok"
            } catch {
                kind = ((error as Any) as? ParseFailure)?.kind.rawValue ?? "other"
            }
            #expect(kind == seed.parser, "\(name): \(kind) vs \(seed.parser)")
        }
    }

    @Test("Every in-range value of every field decodes; one step outside each range is malformed")
    func ranges() {
        for amount in 0...20 {
            guard amount != 0 else { continue }
            #expect(outcome(Self.defringe(Self.params(purpleAmount: "\(amount)"))).kind == "ok", "purple \(amount)")
            #expect(outcome(Self.defringe(Self.params(greenAmount: "\(amount)"))).kind == "ok", "green \(amount)")
        }
        for hue in stride(from: 0, through: 100, by: 5) {
            // A window [hue, 100] and [0, hue] for each colour (never all defaults: the amount is 1).
            #expect(outcome(Self.defringe(Self.params(purpleAmount: "1", purpleHueLo: "\(hue)", purpleHueHi: "100"))).kind == "ok", "purple lo \(hue)")
            #expect(outcome(Self.defringe(Self.params(purpleAmount: "1", purpleHueLo: "0", purpleHueHi: "\(hue)"))).kind == "ok", "purple hi \(hue)")
            #expect(outcome(Self.defringe(Self.params(greenAmount: "1", greenHueLo: "\(hue)", greenHueHi: "100"))).kind == "ok", "green lo \(hue)")
            #expect(outcome(Self.defringe(Self.params(greenAmount: "1", greenHueLo: "0", greenHueHi: "\(hue)"))).kind == "ok", "green hi \(hue)")
        }
        for bad in [
            Self.params(purpleAmount: "21"), Self.params(purpleAmount: "-1"), Self.params(greenAmount: "21"), Self.params(greenAmount: "-1"),
            Self.params(purpleAmount: "1", purpleHueHi: "101"), Self.params(purpleAmount: "1", purpleHueLo: "-1"),
            Self.params(greenAmount: "1", greenHueHi: "101"), Self.params(greenAmount: "1", greenHueLo: "-1"),
        ] {
            #expect(outcome(Self.defringe(bad)).kind == "malformed", "\(bad)")
        }
    }

    @Test("Rejections: identity, inverted windows, types, keys, order, graph, duplicates, versions")
    func rejections() {
        #expect(outcome(Self.defringe(Self.params(purpleAmount: "5"))).kind == "ok")
        #expect(outcome(Self.defringe(Self.params(purpleHueLo: "42", purpleHueHi: "62"))).kind == "ok", "a moved window with both amounts 0 is stored")
        #expect(outcome(Self.defringe(Self.params(purpleAmount: "3", purpleHueLo: "50", purpleHueHi: "50"))).kind == "ok", "equal endpoints")
        #expect(outcome(Self.defringe(Self.params())).reason == "defringe with every field at its default is encoded as no operation")
        #expect(outcome(Self.defringe(Self.params(purpleAmount: "5", purpleHueLo: "71"))).reason
            == "a defringe hue window has its low endpoint above its high endpoint")
        #expect(outcome(Self.defringe(Self.params(greenAmount: "5", greenHueHi: "39"))).kind == "malformed")
        for bad in [
            Self.params(purpleAmount: "2.5"), Self.params(purpleAmount: "\"5\""), Self.params(purpleAmount: "true"), Self.params(purpleAmount: "null"),
            Self.params(purpleAmount: "5", greenHueLo: "40.5"), Self.params(purpleAmount: "1e1"), Self.params(purpleAmount: "5.0"),
            #"{"greenAmount":0,"greenHueLo":40,"purpleAmount":5,"purpleHueHi":70,"purpleHueLo":30}"#,
            #"{"greenAmount":0,"greenHueHi":60,"greenHueLo":40,"purpleAmount":5,"purpleHueHi":70,"purpleHueLo":30,"radius":3}"#,
            #"[5,30,70,0,40,60]"#, "5", "null", "{}",
        ] {
            #expect(outcome(Self.defringe(bad)).kind == "malformed", "\(bad)")
        }
        // (A number written with a fraction or an exponent is not an integer under the strict JSON rule: "1e1" and "5.0" above.)
        // Graph gate, order and duplicates: after crop, before postCropVignette.
        let valid = Self.defringe(Self.params(purpleAmount: "5"))
        #expect(outcome(valid, graph: "2").kind == "malformed" && outcome(valid, graph: "1").kind == "malformed")
        #expect(outcome(valid + "," + valid).kind == "malformed")
        let crop = #"{"id":"crop","params":{"angle":0,"aspect":"free","bottom":0.9,"constrain":false,"flipH":false,"left":0.1,"quarterTurns":0,"right":0.9,"top":0.1},"version":1}"#
        #expect(outcome(crop + "," + valid).kind == "ok")
        #expect(outcome(valid + "," + crop).kind == "malformed")
        let vignette = #"{"id":"postCropVignette","params":{"amount":-30,"feather":50,"highlights":0,"midpoint":50,"roundness":0,"style":"highlightPriority"},"version":1}"#
        #expect(outcome(valid + "," + vignette).kind == "ok")
        #expect(outcome(vignette + "," + valid).kind == "malformed")
        // A later version is unsupported, never read; a reserved kind before it keeps the recipe unsupported.
        #expect(outcome(Self.defringe(#"{"anything":1}"#, version: "2")).kind == "unsupported")
        let dehaze = #"{"id":"dehaze","params":{"amount":4},"version":2}"#
        #expect(outcome(dehaze + "," + valid).kind == "unsupported")
        #expect(outcome(dehaze + "," + Self.defringe(Self.params(purpleAmount: "21"))).kind == "malformed", "the parameters are still checked")
    }
}
