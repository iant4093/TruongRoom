import Foundation
import Testing
// Testable: the invariant checker's own test builds `ParsedRecipe` values directly.
@testable import PhotoParsers

/// The invariants of a recipe the strict decoder accepted, for the S11 operation (`toneCurve` v1,
/// graph 3 only). Used by the seeded mutation test (T4) and mirrored by the libFuzzer target
/// `FuzzRecipeDecoder`.
enum S11RecipeInvariants {
    static func violations(_ parsed: ParsedRecipe) -> Int {
        var violations = 0
        var curves = 0
        for operation in parsed.operations {
            guard case .toneCurve(let curve) = operation else { continue }
            curves += 1
            if parsed.graphVersion < 3 { violations += 1 }
            for knots in curve.curves {
                if knots.count < 2 || knots.count > 64 { violations += 1 }
                if knots.contains(where: { !(0...255).contains($0.x) || !(0...255).contains($0.y) }) { violations += 1 }
                if knots.first?.x != 0 || knots.last?.x != 255 { violations += 1 }
                if zip(knots, knots.dropFirst()).contains(where: { $0.x >= $1.x }) { violations += 1 }
            }
            if [curve.shadows, curve.darks, curve.lights, curve.highlights].contains(where: { abs($0) > 100 }) { violations += 1 }
            let splits = curve.splits
            if splits.count != 3 || splits.contains(where: { !(1...99).contains($0) }) || zip(splits, splits.dropFirst()).contains(where: { $0 >= $1 }) {
                violations += 1
            }
            if curve.isAllDefault { violations += 1 }
        }
        if curves > 1 { violations += 1 }
        return violations
    }
}

/// U-REC3 (parser half) for S11: `toneCurve` v1 with its exact key sets, the knot list rules
/// (2…64 knots, integers 0…255, x from 0 to 255 strictly increasing, nothing reordered), the
/// parametric values and splits, the graph-3 gate and the canonical order; the golden recipes
/// and every S11 fuzz seed.
@Suite("S11 RecipeDecoder: toneCurve v1")
struct S11RecipeDecoderTests {
    static let asset = RecipeDecoderTests.asset
    static let identity = "[[0,0],[255,255]]"
    static let k5 = "[[0,10],[40,36],[128,130],[200,212],[255,245]]"
    static let defaultParametric = #"{"darks":0,"highlights":0,"lights":0,"shadows":0,"splits":[25,50,75]}"#

    static func params(master: String = identity, red: String = identity, green: String = identity, blue: String = identity,
                       parametric: String = defaultParametric) -> String {
        #"{"blue":\#(blue),"green":\#(green),"master":\#(master),"parametric":\#(parametric),"red":\#(red)}"#
    }

    static func curve(_ params: String = params(master: k5), version: String = "1") -> String {
        #"{"id":"toneCurve","params":\#(params),"version":\#(version)}"#
    }

    static func knots(_ pairs: [(Int, Int)]) -> [ParsedToneCurve.Knot] { pairs.map { ParsedToneCurve.Knot(x: $0.0, y: $0.1) } }
    static let identityKnots = knots([(0, 0), (255, 255)])
    static let k5Knots = knots([(0, 10), (40, 36), (128, 130), (200, 212), (255, 245)])

    static func parsed(master: [ParsedToneCurve.Knot] = identityKnots, red: [ParsedToneCurve.Knot] = identityKnots,
                       green: [ParsedToneCurve.Knot] = identityKnots, blue: [ParsedToneCurve.Knot] = identityKnots, shadows: Int = 0,
                       darks: Int = 0, lights: Int = 0, highlights: Int = 0, splits: [Int] = [25, 50, 75]) -> ParsedToneCurve {
        ParsedToneCurve(master: master, red: red, green: green, blue: blue, shadows: shadows, darks: darks, lights: lights,
                        highlights: highlights, splits: splits)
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

    // MARK: toneCurve v1

    @Test("toneCurve v1 decodes: a master curve, channel curves, any y, a non-monotone curve, 64 knots, parametric values, moved splits alone (0.6)")
    func toneCurve() throws {
        #expect(try decode(Self.curve()).operations == [.toneCurve(Self.parsed(master: Self.k5Knots))])
        let channels = Self.curve(Self.params(red: "[[0,0],[70,58],[190,204],[255,255]]", green: "[[0,4],[128,124],[255,250]]", blue: Self.k5))
        #expect(try decode(channels).operations == [.toneCurve(Self.parsed(
            red: Self.knots([(0, 0), (70, 58), (190, 204), (255, 255)]), green: Self.knots([(0, 4), (128, 124), (255, 250)]), blue: Self.k5Knots
        ))])
        let inverted = Self.curve(Self.params(master: "[[0,255],[255,0]]", red: "[[0,0],[128,255],[255,0]]"))
        #expect(try decode(inverted).operations == [.toneCurve(Self.parsed(
            master: Self.knots([(0, 255), (255, 0)]), red: Self.knots([(0, 0), (128, 255), (255, 0)])
        ))], "any y at the ends, and a non-monotone curve")
        let step = Self.curve(Self.params(master: "[[0,0],[127,0],[128,255],[255,255]]"))
        #expect(try decode(step).operations.count == 1, "knots one unit apart")
        let longest = "[[0,0]," + (1...62).map { "[\(4 * $0),\(4 * $0)]" }.joined(separator: ",") + ",[255,255]]"
        if case .toneCurve(let curve)? = try decode(Self.curve(Self.params(master: longest))).operations.first {
            #expect(curve.master.count == 64 && curve.master[1] == ParsedToneCurve.Knot(x: 4, y: 4))
        } else {
            Issue.record("the 64-knot curve did not decode")
        }
        let parametric = Self.curve(Self.params(parametric: #"{"darks":100,"highlights":100,"lights":-100,"shadows":-100,"splits":[1,2,99]}"#))
        #expect(try decode(parametric).operations == [.toneCurve(Self.parsed(shadows: -100, darks: 100, lights: -100, highlights: 100, splits: [1, 2, 99]))])
        // Moved splits with every region value 0 are stored (recipe identity), though nothing renders.
        let splitsOnly = Self.curve(Self.params(parametric: #"{"darks":0,"highlights":0,"lights":0,"shadows":0,"splits":[20,45,80]}"#))
        #expect(try decode(splitsOnly).operations == [.toneCurve(Self.parsed(splits: [20, 45, 80]))])
        // The parser reads members by key; the writer's re-encode gate requires the sorted spelling.
        let reordered = #"{"red":\#(Self.identity),"master":\#(Self.k5),"parametric":\#(Self.defaultParametric),"green":\#(Self.identity),"blue":\#(Self.identity)}"#
        #expect(try decode(Self.curve(reordered)).operations == [.toneCurve(Self.parsed(master: Self.k5Knots))])
        let all = S09RecipeDecoderTests.exposure + "," + S09RecipeDecoderTests.tone() + "," + S10RecipeDecoderTests.presence() + "," + Self.curve()
            + "," + S10RecipeDecoderTests.mixer()
        #expect(try decode(all).operations.map(\.id) == ["exposure", "basicTone", "presence", "toneCurve", "colorMixer"])
        #expect(RecipeDecoder.toneCurveKeys == ["blue", "green", "master", "parametric", "red"])
        #expect(RecipeDecoder.toneCurveParametricKeys == ["darks", "highlights", "lights", "shadows", "splits"])
        #expect(RecipeDecoder.graphSlot("toneCurve") == 10 && RecipeDecoder.parsedOperationVersions["toneCurve"] == [1, 2], "ADR-140: version 2")
        #expect(RecipeDecoder.toneCurveMaximumKnots == 64 && RecipeDecoder.toneCurveMinimumKnots == 2 && RecipeDecoder.toneCurveDefaultSplits == [25, 50, 75])
    }

    @Test("Knot list rejections: counts, ends, duplicate or decreasing x (never reordered), ranges, non-integers, shapes")
    func knotRejections() {
        let sixtyFive = "[[0,0]," + (1...63).map { "[\($0),\($0)]" }.joined(separator: ",") + ",[255,255]]"
        let cases: [(String, String, String?)] = [
            ("[]", "empty", "toneCurve master must have at least 2 knots"),
            ("[[0,0]]", "one knot", "toneCurve master must have at least 2 knots"),
            (sixtyFive, "65 knots", "toneCurve master must have at most 64 knots"),
            ("[[1,0],[255,255]]", "does not start at 0", "toneCurve master must start at x 0"),
            ("[[0,0],[254,255]]", "does not end at 255", "toneCurve master must end at x 255"),
            ("[[0,0],[128,100],[128,140],[255,255]]", "duplicate x", "toneCurve master x values must be strictly increasing"),
            ("[[0,0],[160,100],[128,140],[255,255]]", "decreasing x", "toneCurve master x values must be strictly increasing"),
            ("[[255,255],[0,0]]", "reversed", "toneCurve master x values must be strictly increasing"),
            ("[[0,0],[128,256],[255,255]]", "y above range", "toneCurve master has a coordinate outside 0...255"),
            ("[[0,-1],[255,255]]", "y below range", "toneCurve master has a coordinate outside 0...255"),
            ("[[0,0],[256,255]]", "x above range", "toneCurve master has a coordinate outside 0...255"),
            ("[[0,0],[127.5,128],[255,255]]", "fraction", "toneCurve master knot must be a list of two integers"),
            ("[[0,0],[128.0,128],[255,255]]", "integer spelled as a fraction", nil),
            ("[[0,0],[1e2,128],[255,255]]", "exponent", nil),
            (#"[[0,0],["128",128],[255,255]]"#, "string coordinate", nil),
            ("[[0,0],[null,128],[255,255]]", "null coordinate", nil),
            ("[[0,0,0],[255,255]]", "three numbers", "toneCurve master knot must be a list of two integers"),
            ("[[0],[255,255]]", "one number", nil),
            ("[[],[255,255]]", "empty knot", nil),
            ("[0,255]", "numbers instead of knots", nil),
            (#"[{"x":0,"y":0},{"x":255,"y":255}]"#, "objects instead of knots", nil),
            (#""linear""#, "a string for a list", "toneCurve master must be an array"),
            ("5", "a number for a list", nil),
            ("null", "null for a list", nil),
            ("[[0,0],[9223372036854775807,255]]", "Int64 max", nil),
        ]
        for (list, name, reason) in cases {
            let observed = failure(Self.curve(Self.params(master: list)))
            #expect(observed?.kind == .malformed, "\(name)")
            if let reason { #expect(observed?.reason == reason, "\(name)") }
            // The same rule for a channel curve.
            #expect(failure(Self.curve(Self.params(master: Self.k5, blue: list)))?.kind == .malformed, "\(name) in blue")
        }
    }

    @Test("Parameter rejections: every value at its default, key sets, parametric ranges and non-integers, splits, a later version")
    func parameterRejections() {
        func parametric(_ body: String) -> String { Self.curve(Self.params(master: Self.k5, parametric: body)) }
        let cases: [(String, String)] = [
            (Self.curve(Self.params()), "every value at its default"),
            (Self.curve(#"{"blue":\#(Self.identity),"green":\#(Self.identity),"master":\#(Self.k5),"parametric":\#(Self.defaultParametric)}"#), "missing red"),
            (Self.curve(#"{"blue":\#(Self.identity),"green":\#(Self.identity),"master":\#(Self.k5),"red":\#(Self.identity)}"#), "missing parametric"),
            (Self.curve(#"{"blue":\#(Self.identity),"green":\#(Self.identity),"luminance":\#(Self.identity),"master":\#(Self.k5),"parametric":\#(Self.defaultParametric),"red":\#(Self.identity)}"#),
             "extra key"),
            (Self.curve("{}"), "no keys"),
            (Self.curve("[]"), "array"),
            (Self.curve("null"), "null"),
            (parametric(#"{"darks":0,"highlights":0,"lights":0,"shadows":0}"#), "missing splits"),
            (parametric(#"{"darks":0,"highlights":0,"lights":0,"midtones":0,"shadows":0,"splits":[25,50,75]}"#), "extra parametric key"),
            (parametric(#"{"darks":0,"highlights":101,"lights":0,"shadows":0,"splits":[25,50,75]}"#), "region above range"),
            (parametric(#"{"darks":-101,"highlights":0,"lights":0,"shadows":0,"splits":[25,50,75]}"#), "region below range"),
            (parametric(#"{"darks":0.5,"highlights":0,"lights":0,"shadows":0,"splits":[25,50,75]}"#), "region fraction"),
            (parametric(#"{"darks":"1","highlights":0,"lights":0,"shadows":0,"splits":[25,50,75]}"#), "region string"),
            (parametric(#"{"darks":0,"highlights":0,"lights":0,"shadows":0,"splits":[25,75]}"#), "two splits"),
            (parametric(#"{"darks":0,"highlights":0,"lights":0,"shadows":0,"splits":[20,40,60,80]}"#), "four splits"),
            (parametric(#"{"darks":0,"highlights":0,"lights":0,"shadows":0,"splits":[25,50,50]}"#), "equal splits"),
            (parametric(#"{"darks":0,"highlights":0,"lights":0,"shadows":0,"splits":[75,50,25]}"#), "decreasing splits"),
            (parametric(#"{"darks":0,"highlights":0,"lights":0,"shadows":0,"splits":[0,50,75]}"#), "split 0"),
            (parametric(#"{"darks":0,"highlights":0,"lights":0,"shadows":0,"splits":[25,50,100]}"#), "split 100"),
            (parametric(#"{"darks":0,"highlights":0,"lights":0,"shadows":0,"splits":[25,50.5,75]}"#), "split fraction"),
            (parametric(#"{"darks":0,"highlights":0,"lights":0,"shadows":0,"splits":25}"#), "splits not a list"),
            (parametric("[0,0,0,0]"), "parametric not an object"),
        ]
        for (operation, name) in cases {
            #expect(failure(operation)?.kind == .malformed, "\(name)")
        }
        #expect(failure(Self.curve(Self.params()))?.reason == "toneCurve with every value at its default is encoded as no operation")
        // ADR-140: version 2 (V5-PC) is declared with version 1's parameters; the later version is 3.
        #expect(failure(Self.curve(version: "3"))?.kind == .unsupported, "a later toneCurve version needs a newer build")
        #expect(failure(Self.curve(version: "3"))?.reason == "operation toneCurve version 3 is not available in this build")
        #expect(failure(Self.curve(version: "0"))?.kind == .malformed)
        #expect(failure(#"{"id":"toneCurve","params":\#(Self.params(master: Self.k5)),"version":1,"x":1}"#)?.kind == .malformed)
    }

    // MARK: Graph gate and order

    @Test("Graph gate and order: toneCurve is an operation of graph 3 only, after presence and before colorMixer, at most once")
    func graphGateAndOrder() throws {
        for graph in ["1", "2"] {
            #expect(failure(Self.curve(), graph: graph)?.kind == .malformed, "toneCurve under graph \(graph)")
            #expect(failure(Self.curve(), graph: graph)?.reason == "toneCurve is not an operation of graph \(graph)")
        }
        #expect(failure(Self.curve(), graph: "3") == nil)
        let presence = S10RecipeDecoderTests.presence(), mixer = S10RecipeDecoderTests.mixer()
        #expect(try decode(presence + "," + Self.curve() + "," + mixer).operations.count == 3)
        #expect(failure(Self.curve() + "," + presence)?.reason == "operations are not in the graph order")
        #expect(failure(mixer + "," + Self.curve())?.reason == "operations are not in the graph order")
        #expect(failure(Self.curve() + "," + S09RecipeDecoderTests.tone())?.reason == "operations are not in the graph order")
        #expect(failure(Self.curve() + "," + Self.curve())?.reason == "toneCurve appears twice")
        // A duplicate is malformed even when the second one has a version nobody knows.
        #expect(failure(Self.curve() + "," + Self.curve(version: "9"))?.kind == .malformed)
        // A still-unavailable kind after it is unsupported, never skipped; a fault in the curve next to it still wins.
        // Batch B1-J: S17d and S18a made defringe and cameraLook available and dehaze precedes this operation, so no reserved
        // kind comes after it any more: the later unsupported operation is a version this build does not parse (grain v2).
        let reserved = #"{"id":"grain","params":{},"version":2}"#
        #expect(failure(Self.curve() + "," + reserved)?.reason == "operation grain version 2 is not available in this build")
        #expect(failure(Self.curve(Self.params()) + "," + reserved)?.kind == .malformed)
    }

    // MARK: Fixtures

    struct Golden: Decodable {
        struct Curve: Decodable {
            let master: [[Int]]
            let red: [[Int]]
            let green: [[Int]]
            let blue: [[Int]]
            let parametric: [Int]
            let splits: [Int]
        }

        struct Fixture: Decodable {
            let name: String
            let bytes: String
            let graphVersion: UInt32
            let curve: Curve
            let kinds: [String]
        }

        let asset: String
        let recipes: [Fixture]
    }

    @Test("U-REC3: every golden S11 recipe decodes to exactly its recorded curve, in the canonical order")
    func goldenRecipes() throws {
        let golden = try JSONDecoder().decode(Golden.self, from: Data(contentsOf: S09RecipeDecoderTests.fixtureURL("recipes/s11-golden.json")))
        #expect(golden.recipes.count >= 14)
        func knots(_ pairs: [[Int]]) -> [ParsedToneCurve.Knot] { pairs.map { ParsedToneCurve.Knot(x: $0[0], y: $0[1]) } }
        for fixture in golden.recipes {
            let parsed = try RecipeDecoder.decode(Array(fixture.bytes.utf8), expectedAssetID: golden.asset)
            #expect(parsed.graphVersion == 3 && fixture.graphVersion == 3, "\(fixture.name)")
            #expect(parsed.operations.map(\.id) == fixture.kinds, "\(fixture.name)")
            let expected = ParsedToneCurve(
                master: knots(fixture.curve.master), red: knots(fixture.curve.red), green: knots(fixture.curve.green), blue: knots(fixture.curve.blue),
                shadows: fixture.curve.parametric[0], darks: fixture.curve.parametric[1], lights: fixture.curve.parametric[2],
                highlights: fixture.curve.parametric[3], splits: fixture.curve.splits
            )
            let decoded = parsed.operations.compactMap { operation -> ParsedToneCurve? in
                if case .toneCurve(let curve) = operation { return curve }
                return nil
            }
            #expect(decoded == [expected], "\(fixture.name)")
            #expect(S11RecipeInvariants.violations(parsed) == 0 && S10RecipeInvariants.violations(parsed) == 0
                && G3RecipeInvariants.violations(parsed) == 0 && S09RecipeInvariants.violations(parsed) == 0, "\(fixture.name)")
        }
    }

    @Test("Every S11 fuzz seed is the committed file and has its listed outcome (ok, malformed or unsupported)")
    func seedOutcomes() throws {
        let expectations = try JSONDecoder().decode(
            S10RecipeDecoderTests.SeedExpectations.self, from: Data(contentsOf: S09RecipeDecoderTests.fixtureURL("recipes/s11-seed-expect.json"))
        )
        #expect(expectations.seeds.count == 41 && expectations.seeds.keys.allSatisfy { $0.hasPrefix("s11-") })
        var outcomes: [String: Int] = [:]
        for (name, seed) in expectations.seeds.sorted(by: { $0.key < $1.key }) {
            let committed = try Data(contentsOf: S09RecipeDecoderTests.fixtureURL("fuzz-seeds/recipe/\(name)"))
            #expect(committed == Data(seed.bytes.utf8), "\(name): the seed file is the fixture's bytes")
            let observed: String
            do {
                let parsed = try RecipeDecoder.decode([UInt8](committed), expectedAssetID: Self.asset)
                observed = "ok"
                #expect(S11RecipeInvariants.violations(parsed) == 0 && S10RecipeInvariants.violations(parsed) == 0
                    && G3RecipeInvariants.violations(parsed) == 0, "\(name)")
            } catch {
                observed = ((error as Any) as? ParseFailure)?.kind.rawValue ?? "other"
            }
            #expect(observed == seed.parser, "\(name)")
            outcomes[observed, default: 0] += 1
        }
        #expect(outcomes["ok", default: 0] == 7 && outcomes["malformed", default: 0] == 32 && outcomes["unsupported", default: 0] == 2, "\(outcomes)")
    }

    @Test("The invariant checker itself: it finds a graph, count, end, order, range, split, identity and duplicate violation")
    func invariantsFindFaults() {
        func recipe(_ operations: [ParsedOperation], graph: UInt32 = 3) -> ParsedRecipe {
            ParsedRecipe(schemaVersion: 1, graphVersion: graph, sourceAssetID: Self.asset, providerConfig: .providerDefault(kind: "cameraRaw"),
                         operations: operations, acceptedArtifacts: [])
        }
        let good = ParsedOperation.toneCurve(Self.parsed(master: Self.k5Knots))
        #expect(S11RecipeInvariants.violations(recipe([good])) == 0)
        #expect(S11RecipeInvariants.violations(recipe([.presence(saturation: 1, vibrance: 0), good])) == 0)
        #expect(S11RecipeInvariants.violations(recipe([good], graph: 2)) == 1)
        #expect(S11RecipeInvariants.violations(recipe([good, good])) == 1, "duplicate")
        #expect(S11RecipeInvariants.violations(recipe([.toneCurve(Self.parsed())])) == 1, "every value at its default")
        #expect(S11RecipeInvariants.violations(recipe([.toneCurve(Self.parsed(master: Self.knots([(0, 0)])))])) >= 1, "one knot")
        #expect(S11RecipeInvariants.violations(recipe([.toneCurve(Self.parsed(master: Self.knots([(1, 0), (255, 255)])))])) == 1, "start")
        #expect(S11RecipeInvariants.violations(recipe([.toneCurve(Self.parsed(red: Self.knots([(0, 0), (254, 255)])))])) == 1, "end")
        #expect(S11RecipeInvariants.violations(recipe([.toneCurve(Self.parsed(green: Self.knots([(0, 0), (9, 1), (9, 2), (255, 255)])))])) == 1, "order")
        #expect(S11RecipeInvariants.violations(recipe([.toneCurve(Self.parsed(blue: Self.knots([(0, 0), (9, 256), (255, 255)])))])) == 1, "range")
        #expect(S11RecipeInvariants.violations(recipe([.toneCurve(Self.parsed(shadows: 101))])) == 1)
        #expect(S11RecipeInvariants.violations(recipe([.toneCurve(Self.parsed(master: Self.k5Knots, splits: [25, 50]))])) == 1)
        #expect(S11RecipeInvariants.violations(recipe([.toneCurve(Self.parsed(master: Self.k5Knots, splits: [50, 50, 75]))])) == 1)
        #expect(S11RecipeInvariants.violations(recipe([.toneCurve(Self.parsed(master: Self.k5Knots, splits: [0, 50, 75]))])) == 1)
        // The parsed value's own default test.
        #expect(Self.parsed().isAllDefault && !Self.parsed(splits: [20, 50, 75]).isAllDefault && !Self.parsed(highlights: 1).isAllDefault)
        #expect(!Self.parsed(green: Self.k5Knots).isAllDefault && Self.parsed(master: Self.k5Knots).curves.count == 4)
    }
}
