import Foundation
import PhotoParsers
import Testing

/// The invariants of a decoded `caAuto` v1 or v2 operation (S17c; ADR-131), written without the decoder's own
/// checks; mirrored by the libFuzzer target `FuzzRecipeDecoder`.
enum S17cRecipeInvariants {
    static let statuses: Set<String> = ["estimated", "skipped:lowEdges", "rejected:bounds", "rejected:residual"]

    static func violations(_ parsed: ParsedRecipe) -> Int {
        var violations = 0, count = 0, geometryAfter = 0
        for operation in parsed.operations {
            switch operation {
            case .caAuto(let ca):
                count += 1
                if parsed.graphVersion < 3 || geometryAfter > 0 { violations += 1 }
                if !ca.enabled && ca.resolved == nil { violations += 1 }
                if let resolved = ca.resolved {
                    if !statuses.contains(resolved.status) { violations += 1 }
                    let numbers = [resolved.c1R, resolved.c3R, resolved.c1B, resolved.c3B]
                    if numbers.contains(where: { !$0.isFinite || abs($0) > 0.01 }) { violations += 1 }
                    if resolved.status != "estimated" && numbers.contains(where: { $0 != 0 }) { violations += 1 }
                    // ADR-131: translations within ±4 px, only in an estimated v2 result.
                    let translations = [resolved.txR, resolved.tyR, resolved.txB, resolved.tyB]
                    if translations.contains(where: { !$0.isFinite || abs($0) > 4 }) { violations += 1 }
                    if (ca.version < 2 || resolved.status != "estimated") && translations.contains(where: { $0 != 0 }) { violations += 1 }
                }
                if ![1, 2].contains(ca.version) { violations += 1 }
            case .perspective, .crop:
                geometryAfter += 1
            default:
                break
            }
        }
        if count > 1 { violations += 1 }
        return violations
    }
}

/// Tests/Fixtures/recipes/s17c-golden.json and s17c-seed-expect.json (make_recipe_fixtures.py).
struct S17cParserGolden: Decodable {
    struct Resolved: Decodable {
        let status: String
        let c1R: Double?
        let c3R: Double?
        let c1B: Double?
        let c3B: Double?
        let txR: Double?
        let tyR: Double?
        let txB: Double?
        let tyB: Double?
    }

    struct Params: Decodable {
        let enabled: Bool
        let resolved: Resolved?
        let version: Int
    }

    struct Recipe: Decodable {
        let name: String
        let bytes: String
        let kinds: [String]
        let caAuto: Params
    }

    struct Seed: Decodable {
        let bytes: String
        let parser: String
    }

    struct Seeds: Decodable {
        let seeds: [String: Seed]
    }

    let asset: String
    let statuses: [String]
    let recipes: [Recipe]

    static func load() throws -> S17cParserGolden {
        try JSONDecoder().decode(S17cParserGolden.self, from: Data(contentsOf: S09RecipeDecoderTests.fixtureURL("recipes/s17c-golden.json")))
    }

    static func seeds() throws -> [String: Seed] {
        try JSONDecoder().decode(Seeds.self, from: Data(contentsOf: S09RecipeDecoderTests.fixtureURL("recipes/s17c-seed-expect.json"))).seeds
    }
}

/// S17c parser: `caAuto` v1 from untrusted recipe bytes — exactly `{enabled, resolved}`, `resolved`
/// null, `{c1B, c1R, c3B, c3R, status: "estimated"}` or `{status}` of a skipped or rejected estimate;
/// off with nothing stored is malformed; coefficients finite within the storage bound.
@Suite("S17c RecipeDecoder: caAuto v1")
struct S17cAutoCADecoderTests {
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

    static func ca(_ params: String, version: String = "1") -> String {
        #"{"id":"caAuto","params":\#(params),"version":\#(version)}"#
    }

    @Test("Goldens decode to exactly their recorded values, in the canonical order")
    func goldens() throws {
        let golden = try S17cParserGolden.load()
        #expect(golden.recipes.count >= 16 && Set(golden.statuses) == RecipeDecoder.caAutoStatuses)
        #expect(Set(golden.recipes.map(\.caAuto.version)) == [1, 2], "goldens of both versions")
        for fixture in golden.recipes {
            let parsed = try RecipeDecoder.decode(Array(fixture.bytes.utf8), expectedAssetID: golden.asset)
            #expect(parsed.operations.map(\.id) == fixture.kinds, "\(fixture.name)")
            var seen = false
            for operation in parsed.operations {
                guard case .caAuto(let ca) = operation else { continue }
                seen = true
                #expect(ca.enabled == fixture.caAuto.enabled && ca.version == fixture.caAuto.version, "\(fixture.name)")
                if let resolved = fixture.caAuto.resolved {
                    let decoded = try #require(ca.resolved, "\(fixture.name)")
                    #expect(decoded.status == resolved.status, "\(fixture.name)")
                    #expect(decoded.c1R == (resolved.c1R ?? 0) && decoded.c3R == (resolved.c3R ?? 0) && decoded.c1B == (resolved.c1B ?? 0)
                        && decoded.c3B == (resolved.c3B ?? 0), "\(fixture.name)")
                    #expect(decoded.txR == (resolved.txR ?? 0) && decoded.tyR == (resolved.tyR ?? 0) && decoded.txB == (resolved.txB ?? 0)
                        && decoded.tyB == (resolved.tyB ?? 0), "\(fixture.name): translations (0 in v1)")
                } else {
                    #expect(ca.resolved == nil, "\(fixture.name): pending")
                }
            }
            #expect(seen, "\(fixture.name)")
            #expect(S17cRecipeInvariants.violations(parsed) == 0 && G3RecipeInvariants.violations(parsed) == 0, "\(fixture.name)")
        }
    }

    @Test("Seeds: each s17c seed's outcome is the fixture's, and the file is the fixture's bytes")
    func seeds() throws {
        let seeds = try S17cParserGolden.seeds()
        #expect(seeds.count >= 41 && seeds.keys.allSatisfy { $0.hasPrefix("s17c-") })
        #expect(seeds.values.filter { $0.parser != "ok" }.count >= 24, "at least 24 rejections")
        for (name, seed) in seeds.sorted(by: { $0.key < $1.key }) {
            let committed = try Data(contentsOf: S09RecipeDecoderTests.fixtureURL("fuzz-seeds/recipe/\(name)"))
            #expect(committed == Data(seed.bytes.utf8), "\(name): the seed file is the fixture's bytes")
            let kind: String
            do {
                let parsed = try RecipeDecoder.decode([UInt8](committed), expectedAssetID: Self.asset)
                #expect(S17cRecipeInvariants.violations(parsed) == 0, "\(name)")
                kind = "ok"
            } catch {
                kind = ((error as Any) as? ParseFailure)?.kind.rawValue ?? "other"
            }
            #expect(kind == seed.parser, "\(name): \(kind) vs \(seed.parser)")
        }
    }

    @Test("Rejections: identity, unknown status, numbers without an estimate, bounds, types, keys, order, graph, versions")
    func rejections() {
        let estimated = #"{"c1B":-0.00029,"c1R":0.00031,"c3B":-0.00021,"c3R":0.00019,"status":"estimated"}"#
        #expect(outcome(Self.ca(#"{"enabled":true,"resolved":null}"#)).kind == "ok")
        #expect(outcome(Self.ca(#"{"enabled":true,"resolved":\#(estimated)}"#)).kind == "ok")
        #expect(outcome(Self.ca(#"{"enabled":false,"resolved":{"status":"rejected:residual"}}"#)).kind == "ok")
        #expect(outcome(Self.ca(#"{"enabled":false,"resolved":null}"#)).reason == "caAuto off without an estimate is encoded as no operation")
        for bad in [
            #"{"enabled":true,"resolved":{"status":"guessed"}}"#,
            #"{"enabled":true,"resolved":{"c1R":0.0001,"status":"skipped:lowEdges"}}"#,
            #"{"enabled":true,"resolved":{"c1B":0,"c1R":0.0101,"c3B":0,"c3R":0,"status":"estimated"}}"#,
            #"{"enabled":true,"resolved":{"c1B":0,"c1R":"0","c3B":0,"c3R":0,"status":"estimated"}}"#,
            #"{"enabled":true,"resolved":{"c1B":0,"c1R":0,"c3R":0,"status":"estimated"}}"#,
            #"{"enabled":true,"resolved":{"c1B":0,"c1R":0,"c3B":0,"c3R":0,"status":"estimated","arm":"ringTiles"}}"#,
            #"{"enabled":true,"resolved":[]}"#,
            #"{"enabled":1,"resolved":null}"#,
            #"{"enabled":true}"#,
            #"{"enabled":true,"resolved":null,"amount":100}"#,
            #"[]"#,
        ] {
            #expect(outcome(Self.ca(bad)).kind == "malformed", "\(bad)")
        }
        // Graph gate, order and duplicates (geometry sub-order: caAuto, perspective, crop).
        let pending = Self.ca(#"{"enabled":true,"resolved":null}"#)
        #expect(outcome(pending, graph: "2").kind == "malformed")
        #expect(outcome(pending + "," + pending).kind == "malformed")
        let perspective = #"{"id":"perspective","params":{"aspect":0,"horizontal":0,"rotate":0,"scale":100,"vertical":15,"x":0,"y":0},"version":1}"#
        #expect(outcome(pending + "," + perspective).kind == "ok")
        #expect(outcome(perspective + "," + pending).kind == "malformed")
        let manual = #"{"id":"lensManual","params":{"distortion":10,"vignetting":{"amount":0,"midpoint":50}},"version":1}"#
        #expect(outcome(manual + "," + pending).kind == "ok")
        #expect(outcome(pending + "," + manual).kind == "malformed")
        // A later version is unsupported, never read (ADR-131: version 2 decodes; 3 is the next).
        #expect(outcome(Self.ca(#"{"anything":1}"#, version: "3")).kind == "unsupported")
        #expect(outcome(Self.ca(#"{"anything":1}"#, version: "2")).kind == "malformed", "v2 is read: its params are checked")
        #expect(RecipeDecoder.caAutoKeys == ["enabled", "resolved"] && RecipeDecoder.caAutoCoefficientBound == 0.01)
        #expect(RecipeDecoder.caAutoTranslationBound == 4)
    }

    @Test("ADR-131 v2: an estimate carries exactly the four translations within ±4 px; v1 never carries them")
    func versionTwo() throws {
        let v2 = #"{"c1B":-0.00029,"c1R":0.00031,"c3B":-0.00021,"c3R":0.00019,"status":"estimated","txB":-0.58,"txR":0.06,"tyB":-0.33,"tyR":-0.04}"#
        let v1 = #"{"c1B":-0.00029,"c1R":0.00031,"c3B":-0.00021,"c3R":0.00019,"status":"estimated"}"#
        let ok = outcome(Self.ca(#"{"enabled":true,"resolved":\#(v2)}"#, version: "2"))
        #expect(ok.kind == "ok")
        guard case .caAuto(let ca)? = ok.parsed?.operations.first else { Issue.record("no caAuto"); return }
        #expect(ca.version == 2 && ca.resolved?.txB == -0.58 && ca.resolved?.tyB == -0.33 && ca.resolved?.txR == 0.06 && ca.resolved?.tyR == -0.04)
        // A v1 estimate decodes with zero translation and version 1.
        let legacy = outcome(Self.ca(#"{"enabled":true,"resolved":\#(v1)}"#))
        guard case .caAuto(let old)? = legacy.parsed?.operations.first else { Issue.record("no caAuto"); return }
        #expect(old.version == 1 && old.resolved?.txR == 0 && old.resolved?.tyB == 0)
        // Pending, skipped and rejected v2 results have v1's shape.
        #expect(outcome(Self.ca(#"{"enabled":true,"resolved":null}"#, version: "2")).kind == "ok")
        #expect(outcome(Self.ca(#"{"enabled":true,"resolved":{"status":"rejected:residual"}}"#, version: "2")).kind == "ok")
        #expect(outcome(Self.ca(#"{"enabled":true,"resolved":\#(v2.replacingOccurrences(of: "\"txR\":0.06", with: "\"txR\":4"))}"#, version: "2")).kind == "ok")
        for (bad, version) in [
            (#"{"enabled":true,"resolved":\#(v1)}"#, "2"),
            (#"{"enabled":true,"resolved":\#(v2)}"#, "1"),
            (#"{"enabled":true,"resolved":\#(v2.replacingOccurrences(of: "\"txB\":-0.58", with: "\"txB\":-4.01"))}"#, "2"),
            (#"{"enabled":true,"resolved":\#(v2.replacingOccurrences(of: "\"tyR\":-0.04", with: "\"tyR\":\"0\""))}"#, "2"),
            (#"{"enabled":true,"resolved":\#(v2.replacingOccurrences(of: ",\"tyR\":-0.04", with: ""))}"#, "2"),
            (#"{"enabled":true,"resolved":{"status":"skipped:lowEdges","txR":0.1}}"#, "2"),
            (#"{"enabled":false,"resolved":null}"#, "2"),
        ] {
            #expect(outcome(Self.ca(bad, version: version)).kind == "malformed", "v\(version) \(bad)")
        }
    }
}
