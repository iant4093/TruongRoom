import Foundation
import Testing
// Testable: the invariant checker's own test builds `ParsedRecipe` values the decoder never returns.
@testable import PhotoParsers

/// The invariants of a recipe the strict decoder accepted, for `noiseReduction` v1 and `sharpen` v1
/// (S13): each at most once, only under graph 3, noiseReduction before exposure and basicTone,
/// sharpen after them, every field an integer in its range, never every field at its default. Used
/// by the seeded mutation test (T4) and mirrored by the libFuzzer target `FuzzRecipeDecoder`.
enum S13RecipeInvariants {
    static func violations(_ parsed: ParsedRecipe) -> Int {
        var violations = 0
        var reductions = 0, sharpens = 0, laterThanNoise = 0
        for operation in parsed.operations {
            switch operation {
            case .noiseReduction(let luminance, let luminanceDetail, let luminanceContrast, let color, let colorDetail, let colorSmoothness):
                let fields = [luminance, luminanceDetail, luminanceContrast, color, colorDetail, colorSmoothness]
                if parsed.graphVersion < 3 { violations += 1 }
                if laterThanNoise > 0 || sharpens > 0 { violations += 1 }
                if !fields.allSatisfy({ (0...100).contains($0) }) || fields == RecipeDecoder.noiseReductionDefaults { violations += 1 }
                reductions += 1
            case .sharpen(let amount, let radiusTenths, let detail, let masking):
                if parsed.graphVersion < 3 { violations += 1 }
                if !(0...150).contains(amount) || !(5...30).contains(radiusTenths) || !(0...100).contains(detail) || !(0...100).contains(masking) {
                    violations += 1
                }
                if [amount, radiusTenths, detail, masking] == RecipeDecoder.sharpenDefaults { violations += 1 }
                sharpens += 1
            case .postCropVignette, .grain, .crop, .perspective, .caAuto, .defringe:
                // Rehearsal: S15's operations come after sharpen (S17c: caAuto too; S17d: defringe too).
                laterThanNoise += 1
            case .exposure, .basicTone, .presence, .colorMixer, .toneCurve, .colorGrade, .lensProfile, .lensManual, .cameraLook, .dehaze:
                // S10's presence and colorMixer (rehearsal) sit after noiseReduction and before sharpen too; S17b's lens operations too.
                laterThanNoise += 1
                if sharpens > 0 { violations += 1 }
            case .whiteBalance:
                if reductions > 0 || sharpens > 0 { violations += 1 }
            case .detailBand:
                // S14: its own invariants are S14RecipeInvariants; here only its place (before sharpen).
                laterThanNoise += 1
                if sharpens > 0 { violations += 1 }
            }
        }
        if reductions > 1 || sharpens > 1 { violations += 1 }
        return violations
    }
}

/// U-REC (parser half) for S13 (operator sheet 0.10; brief section 4): `sharpen` v1 and
/// `noiseReduction` v1 with their exact key sets, integer and range checks, "all defaults is no
/// operation", the reserved noise-reduction fields read like the others (the codec refuses them),
/// their places in the canonical order, the graph gate, the goldens and the fuzz seeds.
@Suite("S13 RecipeDecoder: sharpen v1 and noiseReduction v1")
struct S13RecipeDecoderTests {
    static let asset = RecipeDecoderTests.asset
    static let exposure = S09RecipeDecoderTests.exposure
    static let tone = S09RecipeDecoderTests.tone()
    static let balance = #"{"id":"whiteBalance","params":{"mode":"custom","temperature":5300,"tint":16},"version":1}"#

    static func sharpen(_ params: String = #"{"amount":40,"detail":25,"masking":0,"radiusTenths":10}"#, version: String = "1") -> String {
        #"{"id":"sharpen","params":\#(params),"version":\#(version)}"#
    }

    static func noise(_ params: String = #"{"color":60,"colorDetail":50,"colorSmoothness":50,"luminance":0,"luminanceContrast":0,"luminanceDetail":50}"#,
                      version: String = "1") -> String {
        #"{"id":"noiseReduction","params":\#(params),"version":\#(version)}"#
    }

    /// noiseReduction params with these fields changed from Lightroom's defaults.
    static func noiseParams(_ changes: [String: String] = [:]) -> String {
        var fields = ["color": "25", "colorDetail": "50", "colorSmoothness": "50", "luminance": "0", "luminanceContrast": "0", "luminanceDetail": "50"]
        for (key, value) in changes { fields[key] = value }
        return "{" + fields.keys.sorted().map { "\"\($0)\":\(fields[$0]!)" }.joined(separator: ",") + "}"
    }

    /// sharpen params with these fields changed from the defaults.
    static func sharpenParams(_ changes: [String: String] = [:]) -> String {
        var fields = ["amount": "0", "detail": "25", "masking": "0", "radiusTenths": "10"]
        for (key, value) in changes { fields[key] = value }
        return "{" + fields.keys.sorted().map { "\"\($0)\":\(fields[$0]!)" }.joined(separator: ",") + "}"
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

    @Test("sharpen v1 decodes: typical values, both range ends, a stored Radius with Amount 0; any key order")
    func sharpenAccepted() throws {
        #expect(try decode(Self.sharpen()).operations == [.sharpen(amount: 40, radiusTenths: 10, detail: 25, masking: 0)])
        #expect(try decode(Self.sharpen(Self.sharpenParams(["amount": "60", "radiusTenths": "12", "detail": "36", "masking": "30"]))).operations
            == [.sharpen(amount: 60, radiusTenths: 12, detail: 36, masking: 30)])
        #expect(try decode(Self.sharpen(Self.sharpenParams(["amount": "150", "radiusTenths": "30", "detail": "100", "masking": "100"]))).operations
            == [.sharpen(amount: 150, radiusTenths: 30, detail: 100, masking: 100)])
        #expect(try decode(Self.sharpen(Self.sharpenParams(["radiusTenths": "5", "detail": "0"]))).operations
            == [.sharpen(amount: 0, radiusTenths: 5, detail: 0, masking: 0)], "recipe identity is not render identity (operator sheet 0.6)")
        #expect(try decode(Self.sharpen(#"{"radiusTenths":10,"masking":0,"detail":25,"amount":40}"#)).operations
            == [.sharpen(amount: 40, radiusTenths: 10, detail: 25, masking: 0)])
        #expect(RecipeDecoder.parsedOperationVersions["sharpen"] == [1])
        #expect(RecipeDecoder.sharpenKeys == ["amount", "detail", "masking", "radiusTenths"] && RecipeDecoder.sharpenDefaults == [0, 10, 25, 0])
        #expect(RecipeDecoder.sharpenAmountRange == 0...150 && RecipeDecoder.sharpenRadiusTenthsRange == 5...30 && RecipeDecoder.sharpenPercentRange == 0...100)
    }

    @Test("noiseReduction v1 decodes: Color, Luminance, Contrast, Color 0, the reserved fields too (the codec decides about them)")
    func noiseAccepted() throws {
        #expect(try decode(Self.noise()).operations
            == [.noiseReduction(luminance: 0, luminanceDetail: 50, luminanceContrast: 0, color: 60, colorDetail: 50, colorSmoothness: 50)])
        #expect(try decode(Self.noise(Self.noiseParams(["luminance": "40", "luminanceContrast": "20"]))).operations
            == [.noiseReduction(luminance: 40, luminanceDetail: 50, luminanceContrast: 20, color: 25, colorDetail: 50, colorSmoothness: 50)])
        #expect(try decode(Self.noise(Self.noiseParams(["color": "0"]))).operations
            == [.noiseReduction(luminance: 0, luminanceDetail: 50, luminanceContrast: 0, color: 0, colorDetail: 50, colorSmoothness: 50)])
        #expect(try decode(Self.noise(Self.noiseParams(["luminanceDetail": "60"]))).operations
            == [.noiseReduction(luminance: 0, luminanceDetail: 60, luminanceContrast: 0, color: 25, colorDetail: 50, colorSmoothness: 50)],
                "a reserved field is read like the others")
        #expect(RecipeDecoder.parsedOperationVersions["noiseReduction"] == [1] && RecipeDecoder.noiseReductionDefaults == [0, 50, 0, 25, 50, 50])
        #expect(RecipeDecoder.noiseReductionKeys == ["color", "colorDetail", "colorSmoothness", "luminance", "luminanceContrast", "luminanceDetail"])
    }

    // MARK: Rejections

    @Test("sharpen rejections: all defaults, out of range, non-integer, wrong key set or type are malformed; a later version is unsupported")
    func sharpenRejections() {
        let cases: [(String, String)] = [
            (Self.sharpenParams(), "every field at its default is no operation"),
            (Self.sharpenParams(["amount": "151"]), "amount above 150"),
            (Self.sharpenParams(["amount": "-1"]), "negative amount"),
            (Self.sharpenParams(["amount": "40", "radiusTenths": "4"]), "radius below 0.5 px"),
            (Self.sharpenParams(["amount": "40", "radiusTenths": "31"]), "radius above 3.0 px"),
            (Self.sharpenParams(["amount": "40", "detail": "101"]), "detail above 100"),
            (Self.sharpenParams(["amount": "40", "masking": "101"]), "masking above 100"),
            (Self.sharpenParams(["amount": "40.5"]), "fractional amount"),
            (Self.sharpenParams(["amount": "40.0"]), "integer spelled as a fraction"),
            (Self.sharpenParams(["amount": "4e1"]), "exponent"),
            (Self.sharpenParams(["amount": "\"40\""]), "string"),
            (Self.sharpenParams(["amount": "true"]), "boolean"),
            (Self.sharpenParams(["amount": "null"]), "null"),
            (#"{"amount":40,"detail":25,"masking":0}"#, "missing radiusTenths"),
            (#"{"amount":40,"detail":25,"masking":0,"radiusTenths":10,"radius":1}"#, "an extra key"),
            (#"{"amount":40,"detail":25,"masking":0,"radius":1.0}"#, "radius in pixels instead of tenths"),
            (#"{}"#, "no keys"),
            (#"[40,10,25,0]"#, "array"),
            (#"null"#, "null params"),
            (Self.sharpenParams(["amount": "9223372036854775807"]), "Int64 max"),
        ]
        for (params, name) in cases {
            #expect(failure(Self.sharpen(params))?.kind == .malformed, "\(name)")
        }
        #expect(failure(Self.sharpen(Self.sharpenParams()))?.reason == "sharpen with every field at its default is encoded as no operation")
        #expect(failure(Self.sharpen(Self.sharpenParams(["amount": "151"])))?.reason == "sharpen amount is outside 0...150")
        #expect(failure(Self.sharpen(Self.sharpenParams(["amount": "40", "radiusTenths": "4"])))?.reason == "sharpen radiusTenths is outside 5...30")
        #expect(failure(Self.sharpen(Self.sharpenParams(["amount": "40.5"])))?.reason == "sharpen amount must be an integer")
        #expect(failure(Self.sharpen(version: "2"))?.kind == .unsupported)
        #expect(failure(Self.sharpen(version: "2"))?.reason == "operation sharpen version 2 is not available in this build")
        #expect(failure(#"{"id":"sharpen","version":1}"#)?.kind == .malformed, "no params key")
    }

    @Test("noiseReduction rejections: all defaults, out of range, non-integer, wrong key set or type are malformed")
    func noiseRejections() {
        let cases: [(String, String)] = [
            (Self.noiseParams(), "every field at its default is no operation"),
            (Self.noiseParams(["color": "101"]), "above 100"),
            (Self.noiseParams(["luminance": "-1"]), "negative"),
            (Self.noiseParams(["colorSmoothness": "100.5"]), "fraction"),
            (Self.noiseParams(["color": "\"60\""]), "string"),
            (Self.noiseParams(["luminanceContrast": "null"]), "null"),
            (#"{"color":60,"colorDetail":50,"luminance":0,"luminanceContrast":0,"luminanceDetail":50}"#, "missing colorSmoothness"),
            (#"{"color":60,"colorDetail":50,"colorSmoothness":50,"luminance":0,"luminanceContrast":0,"luminanceDetail":50,"amount":60}"#, "extra key"),
            (#"{"colorNoiseReduction":60}"#, "an XMP name instead of the recipe's"),
            (#"[60]"#, "array"),
        ]
        for (params, name) in cases {
            #expect(failure(Self.noise(params))?.kind == .malformed, "\(name)")
        }
        #expect(failure(Self.noise(Self.noiseParams()))?.reason == "noiseReduction with every field at its default is encoded as no operation")
        #expect(failure(Self.noise(Self.noiseParams(["color": "101"])))?.reason == "noiseReduction color is outside 0...100")
        #expect(failure(Self.noise(version: "2"))?.kind == .unsupported)
    }

    @Test("Order, duplicates and the graph gate: noiseReduction after whiteBalance and before exposure, sharpen after basicTone, once each, graph 3 only")
    func orderAndGate() throws {
        #expect(try decode(Self.balance + "," + Self.noise() + "," + Self.exposure + "," + Self.tone + "," + Self.sharpen()).operations.map(\.id)
            == ["whiteBalance", "noiseReduction", "exposure", "basicTone", "sharpen"])
        #expect(failure(Self.noise() + "," + Self.balance)?.reason == "operations are not in the graph order")
        #expect(failure(Self.exposure + "," + Self.noise())?.reason == "operations are not in the graph order")
        #expect(failure(Self.sharpen() + "," + Self.tone)?.reason == "operations are not in the graph order")
        #expect(failure(Self.sharpen() + "," + Self.sharpen())?.reason == "sharpen appears twice")
        #expect(failure(Self.noise() + "," + Self.noise())?.reason == "noiseReduction appears twice")
        #expect(failure(Self.sharpen(), graph: "2")?.reason == "sharpen is not an operation of graph 2")
        #expect(failure(Self.noise(), graph: "1")?.reason == "noiseReduction is not an operation of graph 1")
        // A malformed S13 operation wins over a later unsupported one; a valid one does not hide it.
        // Batch B1-J: S17d and S18a made defringe and cameraLook available and dehaze precedes this operation, so no reserved
        // kind comes after it any more: the later unsupported operation is a version this build does not parse (grain v2).
        let later = #"{"id":"grain","params":{},"version":2}"#
        #expect(failure(Self.sharpen(Self.sharpenParams(["amount": "200"])) + "," + later)?.kind == .malformed)
        #expect(failure(Self.sharpen() + "," + later)?.reason == "operation grain version 2 is not available in this build")
        // S17b made lensProfile available: the still-reserved kind after noiseReduction is cameraLook (S18).
        // S18a made cameraLook available: the still-reserved kind after noiseReduction used here is dehaze.
        #expect(failure(Self.noise() + #",{"id":"dehaze","params":{},"version":2}"#)?.kind == .unsupported)
    }

    // MARK: Fixtures

    struct Golden: Decodable {
        struct Fixture: Decodable {
            let name: String
            let bytes: String
            let graphVersion: UInt32
            let exposureHundredths: Int
            let tone: S09RecipeDecoderTests.Golden.Tone
            let sharpen: [String: Int]?
            let noiseReduction: [String: Int]?
            let codec: String
        }

        let asset: String
        let fixtures: [Fixture]
    }

    @Test("U-REC: every S13 golden recipe decodes to exactly its recorded sharpening and noise reduction")
    func goldenRecipes() throws {
        let golden = try JSONDecoder().decode(Golden.self, from: Data(contentsOf: S09RecipeDecoderTests.fixtureURL("recipes/s13-golden.json")))
        #expect(golden.fixtures.count >= 15)
        for fixture in golden.fixtures {
            let parsed = try RecipeDecoder.decode(Array(fixture.bytes.utf8), expectedAssetID: golden.asset)
            #expect(parsed.graphVersion == fixture.graphVersion, "\(fixture.name)")
            var sharpen: ParsedOperation?
            var noise: ParsedOperation?
            for operation in parsed.operations {
                if case .sharpen = operation { sharpen = operation }
                if case .noiseReduction = operation { noise = operation }
            }
            if let s = fixture.sharpen {
                #expect(sharpen == .sharpen(amount: s["amount"] ?? -1, radiusTenths: s["radiusTenths"] ?? -1, detail: s["detail"] ?? -1,
                                            masking: s["masking"] ?? -1), "\(fixture.name)")
            } else {
                #expect(sharpen == nil, "\(fixture.name)")
            }
            if let n = fixture.noiseReduction {
                #expect(noise == .noiseReduction(luminance: n["luminance"] ?? -1, luminanceDetail: n["luminanceDetail"] ?? -1,
                                                 luminanceContrast: n["luminanceContrast"] ?? -1, color: n["color"] ?? -1,
                                                 colorDetail: n["colorDetail"] ?? -1, colorSmoothness: n["colorSmoothness"] ?? -1), "\(fixture.name)")
            } else {
                #expect(noise == nil, "\(fixture.name)")
            }
            #expect(S13RecipeInvariants.violations(parsed) == 0 && G3RecipeInvariants.violations(parsed) == 0
                && S09RecipeInvariants.violations(parsed) == 0 && S08RecipeInvariants.violations(parsed) == 0, "\(fixture.name)")
        }
    }

    struct SeedExpectations: Decodable {
        struct Seed: Decodable {
            let bytes: String
            let parser: String
            let codec: String
        }

        let seeds: [String: Seed]
    }

    @Test("Every S13 fuzz seed (s13-01…37) is the committed file and has its listed parser outcome")
    func seedOutcomes() throws {
        let expectations = try JSONDecoder().decode(SeedExpectations.self, from: Data(contentsOf: S09RecipeDecoderTests.fixtureURL("recipes/s13-seed-expect.json")))
        #expect(expectations.seeds.count == 37 && expectations.seeds.keys.allSatisfy { $0.hasPrefix("s13-") })
        var outcomes: [String: Int] = [:]
        for (name, seed) in expectations.seeds.sorted(by: { $0.key < $1.key }) {
            let committed = try Data(contentsOf: S09RecipeDecoderTests.fixtureURL("fuzz-seeds/recipe/\(name)"))
            #expect(committed == Data(seed.bytes.utf8), "\(name): the seed file is the fixture's bytes")
            let observed: String
            do {
                let parsed = try RecipeDecoder.decode([UInt8](committed), expectedAssetID: Self.asset)
                observed = "ok"
                #expect(S13RecipeInvariants.violations(parsed) == 0 && G3RecipeInvariants.violations(parsed) == 0, "\(name)")
            } catch {
                observed = ((error as Any) as? ParseFailure)?.kind.rawValue ?? "other"
            }
            #expect(observed == seed.parser, "\(name)")
            outcomes[observed, default: 0] += 1
        }
        #expect(outcomes["ok", default: 0] >= 8 && outcomes["malformed", default: 0] >= 20 && outcomes["unsupported", default: 0] >= 3, "\(outcomes)")
    }

    @Test("The invariant checker itself objects to what the decoder must never return")
    func invariantChecker() {
        func recipe(_ operations: [ParsedOperation], graph: UInt32 = 3) -> ParsedRecipe {
            ParsedRecipe(schemaVersion: 1, graphVersion: graph, sourceAssetID: Self.asset, providerConfig: .providerDefault(kind: "cameraRaw"),
                         operations: operations, acceptedArtifacts: [])
        }
        let sharpen = ParsedOperation.sharpen(amount: 40, radiusTenths: 10, detail: 25, masking: 0)
        let noise = ParsedOperation.noiseReduction(luminance: 0, luminanceDetail: 50, luminanceContrast: 0, color: 60, colorDetail: 50, colorSmoothness: 50)
        #expect(S13RecipeInvariants.violations(recipe([noise, .exposure(hundredths: 37), sharpen])) == 0)
        #expect(S13RecipeInvariants.violations(recipe([sharpen, .exposure(hundredths: 37)])) > 0, "sharpen before exposure")
        #expect(S13RecipeInvariants.violations(recipe([.exposure(hundredths: 37), noise])) > 0, "noise after exposure")
        #expect(S13RecipeInvariants.violations(recipe([sharpen, sharpen])) > 0, "twice")
        #expect(S13RecipeInvariants.violations(recipe([sharpen], graph: 2)) > 0, "graph 2")
        #expect(S13RecipeInvariants.violations(recipe([.sharpen(amount: 0, radiusTenths: 10, detail: 25, masking: 0)])) > 0, "all defaults")
        #expect(S13RecipeInvariants.violations(recipe([.sharpen(amount: 40, radiusTenths: 4, detail: 25, masking: 0)])) > 0, "radius range")
        #expect(S13RecipeInvariants.violations(recipe([.noiseReduction(luminance: 0, luminanceDetail: 50, luminanceContrast: 0, color: 25,
                                                                       colorDetail: 50, colorSmoothness: 50)])) > 0, "all defaults")
        #expect(S13RecipeInvariants.violations(recipe([.noiseReduction(luminance: 101, luminanceDetail: 50, luminanceContrast: 0, color: 25,
                                                                       colorDetail: 50, colorSmoothness: 50)])) > 0, "range")
    }
}
