import Foundation
import Testing
// Testable: the invariant checker's own test builds `ParsedRecipe` values directly.
@testable import PhotoParsers

/// The invariants of a recipe the strict decoder accepted, for the S15 operations
/// (`postCropVignette` v1 and `grain` v1, graph 3 only). Used by the seeded mutation test (T4)
/// and mirrored by the libFuzzer target `FuzzRecipeDecoder`.
enum S15RecipeInvariants {
    static let styles = ["highlightPriority", "colorPriority", "paintOverlay"]

    static func violations(_ parsed: ParsedRecipe) -> Int {
        var violations = 0
        var vignettes = 0, grains = 0
        for operation in parsed.operations {
            switch operation {
            case .postCropVignette(let amount, let midpoint, let roundness, let feather, let highlights, let style):
                if parsed.graphVersion < 3 { violations += 1 }
                if abs(amount) > 100 || abs(roundness) > 100 { violations += 1 }
                if [midpoint, feather, highlights].contains(where: { !(0...100).contains($0) }) { violations += 1 }
                if !styles.contains(style) { violations += 1 }
                if amount == 0, midpoint == 50, roundness == 0, feather == 50, highlights == 0, style == "highlightPriority" { violations += 1 }
                if grains > 0 { violations += 1 } // graph order: the vignette before grain
                vignettes += 1
            case .grain(let amount, let size, let roughness, _, let version):
                if parsed.graphVersion < 3 { violations += 1 }
                if ![1, 4, 5].contains(version) { violations += 1 } // ADR-103: versions 1 and 4; ADR-144: 5
                if [amount, size, roughness].contains(where: { !(0...100).contains($0) }) { violations += 1 }
                grains += 1
            // Rehearsal: every other operation sits before the two S15 operations.
            case .exposure, .basicTone, .presence, .colorMixer, .whiteBalance, .noiseReduction, .detailBand, .sharpen, .toneCurve, .colorGrade, .crop, .perspective,
                 .lensProfile, .lensManual, .caAuto, .cameraLook, .defringe, .dehaze:
                if vignettes > 0 || grains > 0 { violations += 1 } // the two S15 operations are last
            }
        }
        if vignettes > 1 || grains > 1 { violations += 1 }
        return violations
    }
}

/// U-REC3 (parser half) for S15: `postCropVignette` v1 and `grain` v1 with their exact key sets,
/// integer and per-field range checks, the three declared vignette styles, the UInt32 seed, the
/// graph-3 gate and the canonical order; the golden recipes and every S15 fuzz seed.
@Suite("S15 RecipeDecoder: postCropVignette v1 and grain v1")
struct S15RecipeDecoderTests {
    static let asset = RecipeDecoderTests.asset

    static func vignetteParams(amount: String = "-30", feather: String = "50", highlights: String = "0", midpoint: String = "50",
                               roundness: String = "0", style: String = #""highlightPriority""#) -> String {
        #"{"amount":\#(amount),"feather":\#(feather),"highlights":\#(highlights),"midpoint":\#(midpoint),"roundness":\#(roundness),"style":\#(style)}"#
    }

    static func vignette(_ params: String = vignetteParams(), version: String = "1") -> String {
        #"{"id":"postCropVignette","params":\#(params),"version":\#(version)}"#
    }

    static func grainParams(amount: String = "25", roughness: String = "50", seed: String = "1653368407", size: String = "25") -> String {
        #"{"amount":\#(amount),"roughness":\#(roughness),"seed":\#(seed),"size":\#(size)}"#
    }

    static func grain(_ params: String = grainParams(), version: String = "1") -> String {
        #"{"id":"grain","params":\#(params),"version":\#(version)}"#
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

    // MARK: postCropVignette v1

    @Test("postCropVignette v1 decodes alone, at each field's range ends, stored at amount 0, and with each declared style")
    func vignette() throws {
        #expect(try decode(Self.vignette()).operations
            == [.postCropVignette(amount: -30, midpoint: 50, roundness: 0, feather: 50, highlights: 0, style: "highlightPriority")])
        let ends = Self.vignetteParams(amount: "100", feather: "100", highlights: "100", midpoint: "0", roundness: "-100")
        #expect(try decode(Self.vignette(ends)).operations
            == [.postCropVignette(amount: 100, midpoint: 0, roundness: -100, feather: 100, highlights: 100, style: "highlightPriority")])
        let stored = Self.vignetteParams(amount: "0", midpoint: "30")
        #expect(try decode(Self.vignette(stored)).operations
            == [.postCropVignette(amount: 0, midpoint: 30, roundness: 0, feather: 50, highlights: 0, style: "highlightPriority")],
                "stored at amount 0: recipe identity is not render identity")
        // The parser reads the three declared styles alike; whether a build renders one is the caller's decision.
        for style in ["colorPriority", "paintOverlay"] {
            let parsed = try decode(Self.vignette(Self.vignetteParams(style: "\"\(style)\"")))
            #expect(parsed.operations == [.postCropVignette(amount: -30, midpoint: 50, roundness: 0, feather: 50, highlights: 0, style: style)])
            let atDefaults = Self.vignetteParams(amount: "0", style: "\"\(style)\"")
            #expect(try decode(Self.vignette(atDefaults)).operations.count == 1, "another style is never the all-default operation")
        }
        #expect(RecipeDecoder.postCropVignetteKeys == ["amount", "feather", "highlights", "midpoint", "roundness", "style"])
        #expect(RecipeDecoder.postCropVignetteStyles == Set(S15RecipeInvariants.styles))
        #expect(RecipeDecoder.graphSlot("postCropVignette") == 18 && RecipeDecoder.graphSlot("grain") == 19)
    }

    @Test("postCropVignette rejections: all default, each field's range, non-integers, key set, style, later version")
    func vignetteRejections() {
        let cases: [(String, String)] = [
            (Self.vignetteParams(amount: "0"), "every field at its default"),
            (Self.vignetteParams(amount: "-101"), "amount below range"),
            (Self.vignetteParams(amount: "101"), "amount above range"),
            (Self.vignetteParams(midpoint: "-1"), "midpoint below 0"),
            (Self.vignetteParams(midpoint: "101"), "midpoint above range"),
            (Self.vignetteParams(roundness: "-101"), "roundness below range"),
            (Self.vignetteParams(feather: "-1"), "feather below 0"),
            (Self.vignetteParams(feather: "101"), "feather above range"),
            (Self.vignetteParams(highlights: "-1"), "highlights below 0"),
            (Self.vignetteParams(highlights: "0.5"), "fraction"),
            (Self.vignetteParams(amount: "-30.0"), "integer spelled as a fraction"),
            (Self.vignetteParams(amount: "-3e1"), "exponent"),
            (Self.vignetteParams(roundness: #""0""#), "string for a number"),
            (Self.vignetteParams(feather: "true"), "boolean"),
            (Self.vignetteParams(midpoint: "null"), "null"),
            (Self.vignetteParams(style: #""sepia""#), "an undeclared style"),
            (Self.vignetteParams(style: #""HighlightPriority""#), "style in another letter case"),
            (Self.vignetteParams(style: "1"), "style as Lightroom's number"),
            (Self.vignetteParams(style: "null"), "style null"),
            (#"{"amount":-30,"feather":50,"highlights":0,"midpoint":50,"roundness":0}"#, "missing style"),
            (#"{"amount":-30,"feather":50,"highlights":0,"midpoint":50,"style":"highlightPriority"}"#, "missing roundness"),
            (#"{"amount":-30,"color":0,"feather":50,"highlights":0,"midpoint":50,"roundness":0,"style":"highlightPriority"}"#, "extra key"),
            (#"{}"#, "no keys"),
            (#"[-30,50,0,50,0]"#, "array"),
            (#"-30"#, "number"),
            (Self.vignetteParams(amount: "-9223372036854775808"), "Int64 min"),
        ]
        for (params, name) in cases {
            #expect(failure(Self.vignette(params))?.kind == .malformed, "\(name)")
        }
        #expect(failure(Self.vignette(Self.vignetteParams(amount: "0")))?.reason
            == "postCropVignette with every field at its default is encoded as no operation")
        #expect(failure(Self.vignette(Self.vignetteParams(midpoint: "-1")))?.reason == "postCropVignette midpoint is outside 0...100")
        #expect(failure(Self.vignette(Self.vignetteParams(amount: "101")))?.reason == "postCropVignette amount is outside -100...100")
        #expect(failure(Self.vignette(Self.vignetteParams(style: #""sepia""#)))?.reason
            == "postCropVignette style is not highlightPriority, colorPriority or paintOverlay")
        // ADR-140: version 2 (VG-1) is declared with version 1's parameters; the later version is 3.
        #expect(failure(Self.vignette(version: "3"))?.kind == .unsupported, "a later version needs a newer build")
        #expect(failure(Self.vignette(version: "3"))?.reason == "operation postCropVignette version 3 is not available in this build")
    }

    // MARK: grain v1

    @Test("grain v1 decodes with its seed: the sheet's example, the seed's ends, and every field at its default")
    func grain() throws {
        let sheet = Self.grainParams(amount: "10", roughness: "38", seed: "1653368407", size: "20")
        #expect(try decode(Self.grain(sheet)).operations == [.grain(amount: 10, size: 20, roughness: 38, seed: 1_653_368_407)])
        #expect(try decode(Self.grain(Self.grainParams(seed: "0"))).operations == [.grain(amount: 25, size: 25, roughness: 50, seed: 0)])
        #expect(try decode(Self.grain(Self.grainParams(seed: "4294967295"))).operations
            == [.grain(amount: 25, size: 25, roughness: 50, seed: 4_294_967_295)])
        #expect(try decode(Self.grain(Self.grainParams(amount: "100", roughness: "100", size: "100"))).operations
            == [.grain(amount: 100, size: 100, roughness: 100, seed: 1_653_368_407)])
        // The operation is present exactly when it has a seed: every field at its default is a valid stored state.
        #expect(try decode(Self.grain(Self.grainParams(amount: "0"))).operations == [.grain(amount: 0, size: 25, roughness: 50, seed: 1_653_368_407)])
        #expect(RecipeDecoder.grainKeys == ["amount", "roughness", "seed", "size"] && RecipeDecoder.grainSeedMaximum == Int64(UInt32.max))
    }

    @Test("ADR-103: grain version 4 decodes with the same parameters and keeps its version; versions 2, 3 and 6 need a newer build")
    func grainVersion4() throws {
        let params = Self.grainParams(amount: "10", roughness: "38", seed: "1414678321", size: "20")
        #expect(try decode(Self.grain(params, version: "4")).operations == [.grain(amount: 10, size: 20, roughness: 38, seed: 1_414_678_321, version: 4)])
        #expect(try decode(Self.grain(params)).operations == [.grain(amount: 10, size: 20, roughness: 38, seed: 1_414_678_321, version: 1)])
        // ADR-144: version 5 (G12) is declared with the same parameters (ADR144VersionDecoderTests); 6 is the next unknown one.
        for later in ["2", "3", "6"] {
            #expect(failure(Self.grain(params, version: later))?.kind == .unsupported, "version \(later)")
            #expect(failure(Self.grain(params, version: later))?.reason == "operation grain version \(later) is not available in this build")
        }
        // The same checks as version 1: key set and ranges.
        #expect(failure(Self.grain(Self.grainParams(amount: "101"), version: "4"))?.kind == .malformed)
        #expect(failure(Self.grain(#"{"amount":10,"roughness":38,"size":20}"#, version: "4"))?.kind == .malformed)
    }

    @Test("grain rejections: ranges, non-integers, the seed outside UInt32 or not an integer, key set, later version")
    func grainRejections() {
        let cases: [(String, String)] = [
            (Self.grainParams(amount: "101"), "amount above range"),
            (Self.grainParams(amount: "-1"), "amount below 0"),
            (Self.grainParams(size: "-1"), "size below 0"),
            (Self.grainParams(size: "101"), "size above range"),
            (Self.grainParams(roughness: "37.5"), "fraction"),
            (Self.grainParams(roughness: "1e1"), "exponent"),
            (Self.grainParams(seed: "-1"), "negative seed"),
            (Self.grainParams(seed: "4294967296"), "seed 2^32"),
            (Self.grainParams(seed: "9223372036854775807"), "seed Int64 max"),
            (Self.grainParams(seed: "1.5"), "fractional seed"),
            (Self.grainParams(seed: #""1653368407""#), "seed as a string"),
            (Self.grainParams(seed: "null"), "null seed"),
            (#"{"amount":25,"roughness":50,"size":25}"#, "missing seed"),
            (#"{"amount":25,"frequency":38,"roughness":50,"seed":1,"size":25}"#, "extra key"),
            (#"{"amount":25,"frequency":38,"seed":1,"size":25}"#, "frequency instead of roughness"),
            (#"{}"#, "no keys"),
            (#"[25,25,50,1]"#, "array"),
        ]
        for (params, name) in cases {
            #expect(failure(Self.grain(params))?.kind == .malformed, "\(name)")
        }
        #expect(failure(Self.grain(Self.grainParams(seed: "4294967296")))?.reason == "grain seed is outside 0...4294967295")
        // An integer beyond 64 bits is refused by the JSON reader itself, before the seed rule.
        #expect(failure(Self.grain(Self.grainParams(seed: "18446744073709551616")))?.kind == .limitExceeded)
        #expect(failure(Self.grain(Self.grainParams(seed: "1.5")))?.reason == "grain seed must be an integer")
        #expect(failure(Self.grain(Self.grainParams(amount: "101")))?.reason == "grain amount is outside 0...100")
        #expect(failure(Self.grain(version: "2"))?.reason == "operation grain version 2 is not available in this build")
    }

    // MARK: Order, graph gate, structure before "unsupported"

    @Test("Canonical order: … colorMixer → postCropVignette → grain; any other order or a duplicate is malformed; graph 3 only")
    func orderAndGate() throws {
        let exposure = S09RecipeDecoderTests.exposure, tone = S09RecipeDecoderTests.tone()
        let all = [exposure, tone, S10RecipeDecoderTests.presence(), S10RecipeDecoderTests.mixer(), Self.vignette(), Self.grain()]
        #expect(try decode(all.joined(separator: ",")).operations.map(\.id)
            == ["exposure", "basicTone", "presence", "colorMixer", "postCropVignette", "grain"])
        #expect(failure(Self.grain() + "," + Self.vignette())?.reason == "operations are not in the graph order")
        #expect(failure(Self.vignette() + "," + exposure)?.reason == "operations are not in the graph order")
        #expect(failure(Self.grain() + "," + S10RecipeDecoderTests.mixer())?.reason == "operations are not in the graph order")
        #expect(failure(Self.vignette() + "," + Self.vignette())?.reason == "postCropVignette appears twice")
        #expect(failure(Self.grain() + "," + Self.grain())?.reason == "grain appears twice")
        for graph in ["1", "2"] {
            #expect(failure(Self.vignette(), graph: graph)?.reason == "postCropVignette is not an operation of graph \(graph)")
            #expect(failure(Self.grain(), graph: graph)?.reason == "grain is not an operation of graph \(graph)")
        }
    }

    @Test("A structural fault anywhere wins over a style the caller will refuse and over a reserved operation")
    func structureBeforeUnsupported() throws {
        let otherStyle = Self.vignette(Self.vignetteParams(style: #""colorPriority""#))
        // The style alone is not a parser failure …
        #expect(failure(otherStyle) == nil)
        // … so a malformed operation after it is reported as malformed.
        #expect(failure(otherStyle + "," + Self.grain(Self.grainParams(amount: "101")))?.kind == .malformed)
        // A reserved operation (dehaze has no parser; S17d made defringe available) before valid S15 operations: unsupported,
        // the S15 parameters still checked.
        let reserved = #"{"id":"dehaze","params":{"x":1},"version":2}"#
        #expect(failure(reserved + "," + Self.vignette() + "," + Self.grain())?.kind == .unsupported)
        #expect(failure(reserved + "," + Self.vignette() + "," + Self.grain(Self.grainParams(seed: "-1")))?.kind == .malformed)
    }

    // MARK: Goldens and seeds

    struct Golden: Decodable {
        struct Vignette: Decodable {
            let amount: Int
            let midpoint: Int
            let roundness: Int
            let feather: Int
            let highlights: Int
            let style: String
        }

        struct Grain: Decodable {
            let amount: Int
            let size: Int
            let roughness: Int
            let seed: UInt32?
        }

        struct Fixture: Decodable {
            let name: String
            let bytes: String
            let vignette: Vignette
            let grain: Grain
            let vignettePresent: Bool
            let grainPresent: Bool
            let kinds: [String]
        }

        let asset: String
        let recipes: [Fixture]
    }

    @Test("Golden: every S15 recipe decodes to exactly the operations the fixture lists")
    func goldens() throws {
        let golden = try JSONDecoder().decode(Golden.self, from: Data(contentsOf: S09RecipeDecoderTests.fixtureURL("recipes/s15-golden.json")))
        #expect(golden.recipes.count == 18)
        for fixture in golden.recipes {
            let parsed = try RecipeDecoder.decode(Array(fixture.bytes.utf8), expectedAssetID: golden.asset)
            #expect(parsed.graphVersion == 3 && parsed.operations.map(\.id) == fixture.kinds, "\(fixture.name)")
            let vignette = parsed.operations.first { $0.id == "postCropVignette" }
            let grain = parsed.operations.first { $0.id == "grain" }
            #expect((vignette != nil) == fixture.vignettePresent && (grain != nil) == fixture.grainPresent, "\(fixture.name)")
            if let vignette {
                let v = fixture.vignette
                #expect(vignette == .postCropVignette(amount: v.amount, midpoint: v.midpoint, roundness: v.roundness, feather: v.feather,
                                                      highlights: v.highlights, style: v.style), "\(fixture.name)")
            }
            if let grain, let seed = fixture.grain.seed {
                #expect(grain == .grain(amount: fixture.grain.amount, size: fixture.grain.size, roughness: fixture.grain.roughness, seed: seed),
                        "\(fixture.name)")
            }
            #expect(S15RecipeInvariants.violations(parsed) == 0 && S10RecipeInvariants.violations(parsed) == 0
                && G3RecipeInvariants.violations(parsed) == 0 && S09RecipeInvariants.violations(parsed) == 0, "\(fixture.name)")
        }
    }

    struct SeedExpectations: Decodable {
        struct Outcome: Decodable {
            let bytes: String
            let parser: String
        }

        let seeds: [String: Outcome]
    }

    @Test("Every S15 fuzz seed is the committed file and has its listed outcome (ok, malformed or unsupported)")
    func seedOutcomes() throws {
        let expectations = try JSONDecoder().decode(
            SeedExpectations.self, from: Data(contentsOf: S09RecipeDecoderTests.fixtureURL("recipes/s15-seed-expect.json"))
        )
        #expect(expectations.seeds.count == 38 && expectations.seeds.keys.allSatisfy { $0.hasPrefix("s15-") })
        var outcomes: [String: Int] = [:]
        for (name, seed) in expectations.seeds.sorted(by: { $0.key < $1.key }) {
            let committed = try Data(contentsOf: S09RecipeDecoderTests.fixtureURL("fuzz-seeds/recipe/\(name)"))
            #expect(committed == Data(seed.bytes.utf8), "\(name): the seed file is the fixture's bytes")
            let observed: String
            do {
                let parsed = try RecipeDecoder.decode([UInt8](committed), expectedAssetID: Self.asset)
                observed = "ok"
                #expect(S15RecipeInvariants.violations(parsed) == 0 && G3RecipeInvariants.violations(parsed) == 0, "\(name)")
            } catch {
                observed = ((error as Any) as? ParseFailure)?.kind.rawValue ?? "other"
            }
            #expect(observed == seed.parser, "\(name)")
            outcomes[observed, default: 0] += 1
        }
        #expect(outcomes["ok", default: 0] == 10 && outcomes["malformed", default: 0] == 25 && outcomes["unsupported", default: 0] == 3, "\(outcomes)")
    }

    @Test("The invariant checker itself: it finds a graph, range, style, identity, order and duplicate violation")
    func invariantsFindFaults() {
        func recipe(_ operations: [ParsedOperation], graph: UInt32 = 3) -> ParsedRecipe {
            ParsedRecipe(schemaVersion: 1, graphVersion: graph, sourceAssetID: Self.asset, providerConfig: .providerDefault(kind: "cameraRaw"),
                         operations: operations, acceptedArtifacts: [])
        }
        func vignette(amount: Int = -30, midpoint: Int = 50, style: String = "highlightPriority") -> ParsedOperation {
            .postCropVignette(amount: amount, midpoint: midpoint, roundness: 0, feather: 50, highlights: 0, style: style)
        }
        let grain = ParsedOperation.grain(amount: 25, size: 25, roughness: 50, seed: 1)
        #expect(S15RecipeInvariants.violations(recipe([vignette(), grain])) == 0)
        #expect(S15RecipeInvariants.violations(recipe([.grain(amount: 0, size: 25, roughness: 50, seed: 0)])) == 0, "defaults with a seed are valid")
        #expect(S15RecipeInvariants.violations(recipe([vignette()], graph: 2)) == 1)
        #expect(S15RecipeInvariants.violations(recipe([grain], graph: 1)) == 1)
        #expect(S15RecipeInvariants.violations(recipe([vignette(amount: 0)])) == 1, "all default")
        #expect(S15RecipeInvariants.violations(recipe([vignette(amount: -101)])) == 1)
        #expect(S15RecipeInvariants.violations(recipe([vignette(midpoint: -1)])) == 1)
        #expect(S15RecipeInvariants.violations(recipe([vignette(style: "sepia")])) == 1)
        #expect(S15RecipeInvariants.violations(recipe([.grain(amount: 101, size: 25, roughness: 50, seed: 1)])) == 1)
        #expect(S15RecipeInvariants.violations(recipe([grain, vignette()])) == 1, "order")
        #expect(S15RecipeInvariants.violations(recipe([grain, grain])) == 1, "duplicate")
        #expect(S15RecipeInvariants.violations(recipe([grain, .exposure(hundredths: 10)])) == 1, "an earlier operation after grain")
    }
}
