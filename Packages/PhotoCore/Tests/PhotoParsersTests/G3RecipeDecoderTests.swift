import Foundation
import PhotoParsers
import Testing

/// The invariants of a recipe the strict decoder accepted, for graph v3 (G3): every decoded
/// operation is a declared kind this build has a parameter parser for, in the canonical order,
/// each at most once, and an operation of the recipe's own graph version. Used by the seeded
/// mutation test (T4) and mirrored by the libFuzzer target `FuzzRecipeDecoder`.
enum G3RecipeInvariants {
    static func violations(_ parsed: ParsedRecipe) -> Int {
        var violations = 0
        var last = -1
        for operation in parsed.operations {
            guard let declared = RecipeOperationTable.entry(operation.id) else {
                violations += 1
                continue
            }
            if declared.order <= last { violations += 1 }
            last = max(last, declared.order)
            if declared.firstGraphVersion > Int64(parsed.graphVersion) { violations += 1 }
            if RecipeDecoder.parsedOperationVersions[operation.id] == nil { violations += 1 }
        }
        return violations
    }
}

/// The G3 fixtures written by Tests/Fixtures/recipes/make_recipe_fixtures.py, independently of
/// the Swift tables.
struct G3ParserGolden: Decodable {
    struct Kind: Decodable {
        let id: String
        let since: Int64
        let available: Bool
    }

    struct Reserved: Decodable {
        let kind: String
        /// The operation element alone, compact JSON.
        let operation: String
        /// A complete graph-3 recipe carrying only that operation.
        let bytes: String
        let parser: String
        let reason: String
    }

    /// The sample of a kind a slice has filled since G3 (it decodes).
    struct Filled: Decodable {
        let kind: String
        let operation: String
        let bytes: String
        let parser: String
    }

    struct Seed: Decodable {
        let bytes: String
        let parser: String
    }

    struct Seeds: Decodable {
        let seeds: [String: Seed]
    }

    let asset: String
    let kinds: [Kind]
    let reserved: [Reserved]
    let filled: [Filled]
    let recipes: [S09RecipeDecoderTests.Golden.Fixture]

    static func load() throws -> G3ParserGolden {
        try JSONDecoder().decode(G3ParserGolden.self, from: Data(contentsOf: S09RecipeDecoderTests.fixtureURL("recipes/g3-golden.json")))
    }

    static func seeds() throws -> [String: Seed] {
        try JSONDecoder().decode(Seeds.self, from: Data(contentsOf: S09RecipeDecoderTests.fixtureURL("recipes/g3-seed-expect.json"))).seeds
    }
}

/// G3 (parser half): graph v3 declares twenty operation kinds. The strict decoder accepts graph
/// 1, 2 and 3, gates each operation by the recipe's graph version, enforces the canonical array
/// order, and reports every declared operation this build has no parser for as **unsupported**
/// — it neither crashes on it nor lets it pass.
@Suite("G3 RecipeDecoder: graph v3 slots, canonical order, reserved operations")
struct G3RecipeDecoderTests {
    static let asset = RecipeDecoderTests.asset
    /// The canonical recipe array order with each kind's first graph version, by hand.
    static let canonical: [(id: String, since: Int64)] = [
        ("whiteBalance", 2), ("noiseReduction", 3), ("lensProfile", 3), ("lensManual", 3), ("cameraLook", 3), ("exposure", 1),
        ("dehaze", 3), ("detailBand", 3), ("basicTone", 2), ("presence", 3), ("toneCurve", 3), ("colorMixer", 3),
        ("colorGrade", 3), ("sharpen", 3), ("caAuto", 3), ("perspective", 3), ("crop", 3), ("defringe", 3),
        ("postCropVignette", 3), ("grain", 3),
    ]
    /// The operations this build reads. A slice that fills a slot adds its id here.
    static let implemented: Set<String> = ["whiteBalance", "noiseReduction", "exposure", "detailBand", "basicTone", "sharpen", "presence",
                                           "toneCurve", "colorMixer", "colorGrade", "postCropVignette", "grain", "crop", "perspective",
                                           "lensProfile", "lensManual", "caAuto", "cameraLook", "defringe", "dehaze"]
    static let exposure = S09RecipeDecoderTests.exposure
    static let tone = S09RecipeDecoderTests.tone()
    static let whiteBalance = #"{"id":"whiteBalance","params":{"mode":"custom","temperature":5300,"tint":16},"version":1}"#
    // S13: the samples their G3 seeds keep.
    static let noiseReduction = #"{"id":"noiseReduction","params":{"color":25,"colorDetail":50,"colorSmoothness":50,"luminance":20,"luminanceContrast":0,"luminanceDetail":50},"version":1}"#
    static let sharpen = #"{"id":"sharpen","params":{"amount":40,"detail":25,"masking":0,"radiusTenths":10},"version":1}"#
    // S14: the sample its G3 seed keeps.
    static let detailBand = #"{"id":"detailBand","params":{"clarity":-12,"texture":11},"version":1}"#

    func outcome(_ operations: String, graph: String = "3") -> (kind: String, reason: String?, parsed: ParsedRecipe?) {
        do {
            let parsed = try RecipeDecoder.decode(RecipeDecoderTests.recipe(operations: "[\(operations)]", graph: graph), expectedAssetID: Self.asset)
            return ("ok", nil, parsed)
        } catch {
            let failure = (error as Any) as? ParseFailure
            return (failure?.kind.rawValue ?? "other", failure?.reason, nil)
        }
    }

    /// One valid operation element per kind: the reserved samples of the fixture, and the two
    /// implemented operations.
    static func samples() throws -> [String: String] {
        var samples = ["exposure": exposure, "basicTone": tone, "whiteBalance": whiteBalance, "noiseReduction": noiseReduction,
                       "sharpen": sharpen, "detailBand": detailBand]
        let golden = try G3ParserGolden.load()
        for reserved in golden.reserved { samples[reserved.kind] = reserved.operation }
        for filled in golden.filled { samples[filled.kind] = filled.operation }
        return samples
    }

    // MARK: The table

    @Test("The decoder's table declares the twenty kinds in the canonical order with their first graph versions")
    func table() throws {
        #expect(RecipeOperationTable.entries.map(\.id) == Self.canonical.map { $0.id })
        #expect(RecipeOperationTable.entries.map(\.firstGraphVersion) == Self.canonical.map { $0.since })
        #expect(RecipeOperationTable.entries.map(\.order) == Array(0..<20))
        #expect(RecipeOperationTable.graphVersions == [1, 2, 3] && RecipeDecoder.supportedGraphVersions == [1, 2, 3])
        for (index, row) in Self.canonical.enumerated() {
            #expect(RecipeOperationTable.entry(row.id)?.order == index && RecipeDecoder.graphSlot(row.id) == index, "\(row.id)")
        }
        #expect(RecipeOperationTable.entry("contrast") == nil && RecipeOperationTable.entry("") == nil
            && RecipeOperationTable.entry("Exposure") == nil)
        #expect(Set(RecipeDecoder.parsedOperationVersions.keys) == Self.implemented)
        #expect(RecipeDecoder.parsedOperationVersions["exposure"] == [1] && RecipeDecoder.parsedOperationVersions["basicTone"] == [1, 2]
            && RecipeDecoder.parsedOperationVersions["whiteBalance"] == [1] && RecipeDecoder.parsedOperationVersions["noiseReduction"] == [1]
            && RecipeDecoder.parsedOperationVersions["sharpen"] == [1])
        #expect(RecipeDecoder.parsedOperationVersions["exposure"] == [1] && RecipeDecoder.parsedOperationVersions["basicTone"] == [1, 2],
                "ADR-144: basicTone version 2 (T10 Whites/Blacks) has version 1's parameters")
        #expect(RecipeDecoder.parsedOperationVersions["presence"] == [1, 2] && RecipeDecoder.parsedOperationVersions["colorMixer"] == [1],
                "ADR-144: presence version 2 (vibrance v2) has version 1's parameters")
        #expect(RecipeDecoder.parsedOperationVersions["toneCurve"] == [1, 2], "ADR-140: version 2 (V5-PC) has version 1's parameters")
        #expect(RecipeDecoder.parsedOperationVersions["colorGrade"] == [1], "S12")
        #expect(RecipeDecoder.parsedOperationVersions["postCropVignette"] == [1, 2] && RecipeDecoder.parsedOperationVersions["grain"] == [1, 4, 5],
                "ADR-103: grain v4; ADR-140: vignette version 2 (VG-1); ADR-144: grain v5 (G12)")
        #expect(RecipeDecoder.parsedOperationVersions["crop"] == [1], "S16")
        #expect(RecipeDecoder.parsedOperationVersions["perspective"] == [1, 2], "S16b; version 2 is ADR-099.3's OP-PERSPECTIVE-2")
        #expect(RecipeDecoder.parsedOperationVersions["lensProfile"] == [1] && RecipeDecoder.parsedOperationVersions["lensManual"] == [1], "S17b")
        #expect(RecipeDecoder.parsedOperationVersions["caAuto"] == [1, 2], "S17c; ADR-131 version 2")
        // The fixture generator's hand-written list agrees.
        let golden = try G3ParserGolden.load()
        #expect(golden.kinds.map(\.id) == Self.canonical.map { $0.id } && golden.kinds.map(\.since) == Self.canonical.map { $0.since })
        #expect(Set(golden.kinds.filter(\.available).map(\.id)) == Self.implemented)
        #expect(golden.reserved.map(\.kind) == Self.canonical.map { $0.id }.filter { !Self.implemented.contains($0) })
        #expect(Set(golden.filled.map(\.kind)) == Self.implemented.subtracting(["exposure", "basicTone"]))
    }

    // MARK: Graph-version gating

    @Test("Graph 1, 2 and 3 decode; 4 does not; an empty graph-3 recipe is a recipe")
    func graphVersions() throws {
        for graph in ["1", "2", "3"] {
            let parsed = try RecipeDecoder.decode(RecipeDecoderTests.recipe(graph: graph), expectedAssetID: Self.asset)
            #expect(parsed.graphVersion == UInt32(graph) && parsed.operations.isEmpty)
        }
        #expect(outcome("", graph: "4").kind == "unsupported")
        #expect(outcome("", graph: "4").reason == "graph version 4 is not supported (this build renders 1, 2 and 3)")
        #expect(outcome("", graph: "0").kind == "malformed" && outcome("", graph: "3.0").kind == "malformed")
        #expect(outcome(Self.exposure + "," + Self.tone).parsed?.operations
            == [.exposure(hundredths: 37), .basicTone(contrast: 12, highlights: 0, shadows: 0, whites: 9, blacks: -5)])
    }

    @Test("Gating matrix: every kind under graph 1, 2 and 3 is malformed (not of that graph), unsupported (declared, not available) or decoded")
    func gatingMatrix() throws {
        let samples = try Self.samples()
        #expect(samples.count == 20)
        for row in Self.canonical {
            let operation = try #require(samples[row.id])
            for graph in [Int64(1), 2, 3] {
                let observed = outcome(operation, graph: "\(graph)")
                if graph < row.since {
                    #expect(observed.kind == "malformed", "\(row.id) under graph \(graph)")
                    #expect(observed.reason == "\(row.id) is not an operation of graph \(graph)", "\(row.id) under graph \(graph)")
                } else if Self.implemented.contains(row.id) {
                    #expect(observed.kind == "ok" && observed.parsed?.operations.map(\.id) == [row.id], "\(row.id) under graph \(graph)")
                } else {
                    #expect(observed.kind == "unsupported", "\(row.id) under graph \(graph): never passes, never crashes")
                    #expect(observed.reason == "operation \(row.id) version 1 is not available in this build", "\(row.id) under graph \(graph)")
                }
            }
        }
    }

    // MARK: Reserved operations

    @Test("Golden: every reserved kind's sample recipe decodes to 'unsupported in this build' with its exact reason")
    func reservedGoldens() throws {
        let golden = try G3ParserGolden.load()
        // S08 made whiteBalance available; S13 noiseReduction and sharpen; S14 detailBand; S10 presence and colorMixer; S11/S12/S15; S16 crop (rehearsal: S16's
        // `availableSamples` field is S10's `filled`).
        #expect(golden.reserved.count == 20 - Self.implemented.count)
        // A kind a slice has filled decodes: its sample recipe is a recipe.
        for filled in golden.filled {
            let parsed = try RecipeDecoder.decode(Array(filled.bytes.utf8), expectedAssetID: golden.asset)
            #expect(parsed.operations.map(\.id) == [filled.kind] && filled.parser == "ok", "\(filled.kind)")
        }
        for reserved in golden.reserved {
            do {
                _ = try RecipeDecoder.decode(Array(reserved.bytes.utf8), expectedAssetID: golden.asset)
                Issue.record("\(reserved.kind) decoded: a reserved operation must never pass")
            } catch {
                let failure = (error as Any) as? ParseFailure
                #expect(failure?.kind == .unsupported && reserved.parser == "unsupported", "\(reserved.kind)")
                #expect(failure?.reason == reserved.reason, "\(reserved.kind)")
            }
        }
    }

    @Test("A reserved operation's parameters are never read: any params value is unsupported; a missing key is malformed")
    func reservedParametersUnread() {
        for row in Self.canonical where !Self.implemented.contains(row.id) {
            for params in ["5", "null", "[]", "{}", "\"x\"", "true", #"{"nested":{"deep":[1,2,{"k":null}]}}"#] {
                let observed = outcome(#"{"id":"\#(row.id)","params":\#(params),"version":1}"#)
                #expect(observed.kind == "unsupported", "\(row.id) with params \(params)")
            }
            // Later versions of a reserved kind are unsupported too; the element's own shape is still checked.
            #expect(outcome(#"{"id":"\#(row.id)","params":{},"version":2}"#).kind == "unsupported", "\(row.id) v2")
            #expect(outcome(#"{"id":"\#(row.id)","params":{},"version":9007199254740993}"#).kind == "unsupported", "\(row.id) large version")
            #expect(outcome(#"{"id":"\#(row.id)","params":{},"version":0}"#).kind == "malformed", "\(row.id) v0")
            #expect(outcome(#"{"id":"\#(row.id)","version":1}"#).kind == "malformed", "\(row.id) without params")
            #expect(outcome(#"{"id":"\#(row.id)","params":{},"version":1,"extra":1}"#).kind == "malformed", "\(row.id) extra key")
        }
    }

    // MARK: Canonical order

    @Test("Order, exhaustively: every ordered pair of the twenty kinds is malformed unless it follows the canonical order")
    func everyPair() throws {
        let samples = try Self.samples()
        let ids = Self.canonical.map { $0.id }
        func pair(_ a: String, _ b: String) throws -> String {
            let first = try #require(samples[a])
            let second = try #require(samples[b])
            return first + "," + second
        }
        var malformed = 0
        for (first, a) in ids.enumerated() {
            for (second, b) in ids.enumerated() {
                let operations = try pair(a, b)
                let observed = outcome(operations)
                if first < second {
                    let bothImplemented = Self.implemented.contains(a) && Self.implemented.contains(b)
                    #expect(observed.kind == (bothImplemented ? "ok" : "unsupported"), "\(a), \(b)")
                } else {
                    malformed += 1
                    #expect(observed.kind == "malformed", "\(a), \(b)")
                    #expect(observed.reason == (first == second ? "\(a) appears twice" : "operations are not in the graph order"), "\(a), \(b)")
                }
            }
        }
        #expect(malformed == 210)
        // The fixed sub-orders the sheets name (C16-1, C17-1).
        for (a, b) in [("crop", "perspective"), ("cameraLook", "lensProfile"), ("defringe", "crop"), ("basicTone", "dehaze")] {
            let reversed = try pair(a, b)
            #expect(outcome(reversed).kind == "malformed", "\(a), \(b)")
        }
        // S17d made defringe available: the four are implemented and in order.
        let geometry = try pair("caAuto", "perspective") + "," + pair("crop", "defringe")
        #expect(outcome(geometry).kind == "ok")
    }

    @Test("Order, property: 2,000 random operation lists are malformed unless sorted and duplicate-free, then unsupported unless all implemented")
    func orderProperty() throws {
        let samples = try Self.samples()
        let ids = Self.canonical.map { $0.id }
        let position = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($0.element, $0.offset) })
        var rng = SplitMix64(seed: 0x6733_0003)
        var seen: [String: Int] = [:]
        for _ in 0..<2000 {
            // Half of the lists are drawn already sorted, so that the accepted branches are reached.
            var list = (0..<Int(rng.next() % 6)).map { _ in ids[Int(rng.next() % 20)] }
            if rng.next() % 2 == 0 { list = Array(Set(list)).sorted { position[$0]! < position[$1]! } }
            if rng.next() % 4 == 0 { list = list.filter { Self.implemented.contains($0) } }
            var elements: [String] = []
            for id in list {
                let sample = try #require(samples[id])
                elements.append(sample)
            }
            let observed = outcome(elements.joined(separator: ","))
            // The rule, stated without the decoder's loop: the list must equal its own sorted,
            // duplicate-free form.
            let canonicalForm = Array(Set(list)).sorted { position[$0]! < position[$1]! }
            let expected: String
            if list != canonicalForm {
                expected = "malformed"
            } else if !list.allSatisfy({ Self.implemented.contains($0) }) {
                expected = "unsupported"
            } else {
                expected = "ok"
            }
            #expect(observed.kind == expected, "\(list)")
            if let parsed = observed.parsed {
                #expect(parsed.operations.map(\.id) == list && G3RecipeInvariants.violations(parsed) == 0, "\(list)")
            }
            seen[expected, default: 0] += 1
        }
        // ADR-130: no declared kind is reserved any more, so a sorted list is never unsupported.
        let reservedLeft = Self.canonical.contains { !Self.implemented.contains($0.id) }
        #expect(seen["malformed", default: 0] > 100 && (!reservedLeft || seen["unsupported", default: 0] > 100) && seen["ok", default: 0] > 100,
                "\(seen)")
    }

    @Test("Within operations a structural fault anywhere wins over unsupported")
    func malformedWins() throws {
        let samples = try Self.samples()
        let presence = try #require(samples["presence"])
        // Every declared kind is available since ADR-130 (dehaze v1): the unsupported operation used here is a later
        // dehaze version (2), whose parameters are never read.
        let look = try #require(samples["cameraLook"])
        let dehaze = #"{"id":"dehaze","params":{"amount":4},"version":2}"#
        let defringe = try #require(samples["defringe"])
        let whiteBalance = try #require(samples["whiteBalance"])
        let unknown = #"{"id":"pointColor","params":{},"version":1}"#
        let badTone = S09RecipeDecoderTests.tone(#"{"blacks":0,"contrast":101,"highlights":0,"shadows":0,"whites":0}"#)
        let zeroExposure = #"{"id":"exposure","params":{"ev":0},"version":1}"#
        // Unsupported alone, or followed by valid implemented operations: unsupported.
        #expect(outcome(Self.exposure + "," + dehaze + "," + Self.tone).kind == "unsupported")
        #expect(outcome(look + "," + Self.exposure + "," + Self.tone).kind == "ok", "all three are implemented since S18a")
        #expect(outcome(Self.noiseReduction + "," + Self.exposure + "," + Self.tone + "," + Self.sharpen).kind == "ok", "all four are implemented since S13")
        #expect(outcome(whiteBalance + "," + Self.exposure + "," + Self.tone).kind == "ok", "all three are implemented since S08")
        #expect(outcome(unknown).kind == "unsupported" && outcome(unknown + "," + Self.exposure).kind == "unsupported")
        #expect(outcome(unknown).reason == "operation pointColor version 1 is not supported")
        // The first unsupported operation is the one reported.
        #expect(outcome(dehaze + "," + defringe).reason == "operation dehaze version 2 is not available in this build")
        #expect(outcome(whiteBalance + "," + dehaze).reason == "operation dehaze version 2 is not available in this build")
        // A fault after an unsupported operation is still found.
        #expect(outcome(zeroExposure + "," + dehaze).kind == "malformed" && outcome(dehaze + "," + badTone).kind == "malformed")
        #expect(outcome(unknown + "," + Self.exposure + "," + badTone).kind == "malformed")
        #expect(outcome(presence + "," + Self.tone).kind == "malformed", "basicTone after presence is out of order")
        #expect(outcome(dehaze + "," + presence + "," + presence).kind == "malformed")
        #expect(outcome(presence + #",{"id":"grain","version":1}"#).kind == "malformed")
        #expect(outcome(presence + ",7").kind == "malformed")
        // The graph gate is structural: a graph-3 operation in a graph-2 recipe is malformed even beside an unsupported one.
        #expect(outcome(whiteBalance + "," + presence, graph: "2").kind == "malformed")
        #expect(outcome(whiteBalance, graph: "2").kind == "ok", "graph 2 declares whiteBalance, and S08 reads it")
        #expect(outcome(dehaze, graph: "3").kind == "unsupported")
        #expect(outcome(look, graph: "3").kind == "ok" && outcome(look, graph: "2").kind == "malformed", "S18a reads the look; graph 2 does not declare it")
        let lensProfile = try #require(samples["lensProfile"])
        let lensManual = try #require(samples["lensManual"])
        #expect(outcome(lensProfile, graph: "3").kind == "ok" && outcome(lensManual, graph: "3").kind == "ok", "S17b reads both")
        #expect(outcome(Self.noiseReduction, graph: "3").kind == "ok" && outcome(Self.sharpen, graph: "3").kind == "ok", "S13 reads both")
    }

    // MARK: Fixtures

    @Test("U-REC (graph 3): every golden graph-3 recipe decodes to exactly its recorded content")
    func goldenRecipes() throws {
        let golden = try G3ParserGolden.load()
        #expect(golden.recipes.count >= 5)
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
            #expect(parsed.operations == expected, "\(fixture.name)")
            #expect(G3RecipeInvariants.violations(parsed) == 0 && S09RecipeInvariants.violations(parsed) == 0, "\(fixture.name)")
        }
    }

    @Test("Every G3 fuzz seed (19–49) is the committed file and has its listed outcome (ok, malformed or unsupported)")
    func seedOutcomes() throws {
        let seeds = try G3ParserGolden.seeds()
        #expect(seeds.count == 31)
        for (name, seed) in seeds.sorted(by: { $0.key < $1.key }) {
            let committed = try Data(contentsOf: S09RecipeDecoderTests.fixtureURL("fuzz-seeds/recipe/\(name)"))
            #expect(committed == Data(seed.bytes.utf8), "\(name): the seed file is the fixture's bytes")
            let observed: String
            do {
                let parsed = try RecipeDecoder.decode([UInt8](committed), expectedAssetID: Self.asset)
                observed = "ok"
                #expect(G3RecipeInvariants.violations(parsed) == 0, "\(name)")
            } catch {
                observed = ((error as Any) as? ParseFailure)?.kind.rawValue ?? "other"
            }
            #expect(observed == seed.parser, "\(name)")
        }
        // One seed per reserved kind; a kind filled after G3 keeps its seed, without "-unavailable".
        let reserved = Self.canonical.map { $0.id }.filter { !Self.implemented.contains($0) }
        for kind in reserved {
            #expect(seeds.keys.contains { $0.hasSuffix("-graph3-\(kind)-unavailable.json") }, "\(kind)")
        }
        #expect(seeds["21-graph3-whiteBalance.json"]?.parser == "ok")
        #expect(seeds["22-graph3-noiseReduction.json"]?.parser == "ok" && seeds["32-graph3-sharpen.json"]?.parser == "ok", "S13")
    }
}
