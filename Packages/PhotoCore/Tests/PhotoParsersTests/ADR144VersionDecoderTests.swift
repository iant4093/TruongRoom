import Foundation
import Testing
@testable import PhotoParsers

/// ADR-144 packet P1 (A-U3, parser half; PLAN §4): `presence` and `basicTone` versions 1 and 2, and `grain` versions 1, 4
/// and 5, have the same parameters. The strict decoder reads all of them in every state of ``ProcessBump2`` (a static
/// table, as ADR-140 made it) and records presence/basicTone versions in `ParsedRecipe.operationVersions` (grain carries
/// its version in the operation too); presence 3, basicTone 3 and grain 6 are unsupported. Whether version 2 / 5 renders
/// is the catalog codec's decision (ADR144VersionCodecTests). Fixtures: Tests/Fixtures/recipes/adr144-golden.json and
/// adr144-seed-expect.json (make_recipe_fixtures.py `adr144_fixtures`).
@Suite("ADR-144 strict decoder: presence/basicTone versions 1 and 2, grain 1, 4 and 5")
struct ADR144VersionDecoderTests {
    struct Golden: Decodable {
        struct Fixture: Decodable {
            let name: String
            let bytes: String
            let versions: [String: Int]
        }

        let asset: String
        let recipes: [Fixture]
    }

    struct Seeds: Decodable {
        struct Outcome: Decodable {
            let bytes: String
            let parser: String
        }

        let asset: String
        let seeds: [String: Outcome]
    }

    static func golden() throws -> Golden {
        try JSONDecoder().decode(Golden.self, from: Data(contentsOf: S09RecipeDecoderTests.fixtureURL("recipes/adr144-golden.json")))
    }

    func decode(_ operations: String, graph: String = "3") throws -> ParsedRecipe {
        try RecipeDecoder.decode(RecipeDecoderTests.recipe(operations: "[\(operations)]", graph: graph), expectedAssetID: RecipeDecoderTests.asset)
    }

    func failure(_ operations: String, graph: String = "3") -> ParseFailure? {
        do {
            _ = try decode(operations, graph: graph)
            return nil
        } catch {
            return (error as Any) as? ParseFailure
        }
    }

    @Test("The version table: basicTone [1, 2], presence [1, 2], grain [1, 4, 5]; every other ADR-140 entry unchanged")
    func versionTable() {
        #expect(RecipeDecoder.parsedOperationVersions["basicTone"] == [1, 2])
        #expect(RecipeDecoder.parsedOperationVersions["presence"] == [1, 2])
        #expect(RecipeDecoder.parsedOperationVersions["grain"] == [1, 4, 5])
        #expect(RecipeDecoder.parsedOperationVersions["postCropVignette"] == [1, 2] && RecipeDecoder.parsedOperationVersions["toneCurve"] == [1, 2])
        #expect(RecipeDecoder.parsedOperationVersions["colorMixer"] == [1] && RecipeDecoder.parsedOperationVersions["exposure"] == [1])
    }

    @Test("Every golden recipe decodes; presence/basicTone record their version in operationVersions, grain in the operation too")
    func goldenVersions() throws {
        let golden = try Self.golden()
        #expect(golden.recipes.count == 13)
        for fixture in golden.recipes {
            let parsed = try RecipeDecoder.decode(Array(fixture.bytes.utf8), expectedAssetID: golden.asset)
            #expect(parsed.operationVersions.count == parsed.operations.count, "\(fixture.name)")
            for (index, operation) in parsed.operations.enumerated() {
                guard let expected = fixture.versions[operation.id] else { continue }
                #expect(parsed.operationVersion(at: index) == expected, "\(fixture.name) \(operation.id)")
                if case .grain(_, _, _, _, let version) = operation { #expect(version == expected, "\(fixture.name) grain") }
            }
            #expect(S09RecipeInvariants.violations(parsed) == 0 && S10RecipeInvariants.violations(parsed) == 0, "\(fixture.name)")
            #expect(S15RecipeInvariants.violations(parsed) == 0 && G3RecipeInvariants.violations(parsed) == 0, "\(fixture.name)")
        }
    }

    @Test("The same parameters at versions 1 and 2 (grain 4 and 5) parse to the same operation; only the recorded version differs")
    func sameParameters() throws {
        let tone = #"{"blacks":-5,"contrast":12,"highlights":-30,"shadows":18,"whites":9}"#
        let one = try decode(S09RecipeDecoderTests.tone(tone, version: "1")), two = try decode(S09RecipeDecoderTests.tone(tone, version: "2"))
        #expect(one.operations == two.operations && one.operationVersions == [1] && two.operationVersions == [2])
        let p1 = try decode(S10RecipeDecoderTests.presence(version: "1")), p2 = try decode(S10RecipeDecoderTests.presence(version: "2"))
        #expect(p1.operations == p2.operations && p1.operationVersions == [1] && p2.operationVersions == [2])
        let params = S15RecipeDecoderTests.grainParams(amount: "15", roughness: "36", seed: "1414678321", size: "18")
        let g4 = try decode(S15RecipeDecoderTests.grain(params, version: "4")), g5 = try decode(S15RecipeDecoderTests.grain(params, version: "5"))
        #expect(g5.operations == [.grain(amount: 15, size: 18, roughness: 36, seed: 1_414_678_321, version: 5)] && g5.operationVersions == [5])
        #expect(g4.operations == [.grain(amount: 15, size: 18, roughness: 36, seed: 1_414_678_321, version: 4)])
        // Version 2 keeps every rule of version 1 (key set, ranges, never all zero) and its place in the order.
        #expect(failure(S09RecipeDecoderTests.tone(#"{"blacks":0,"contrast":0,"highlights":0,"shadows":0,"whites":0}"#, version: "2"))?.kind == .malformed)
        #expect(failure(S09RecipeDecoderTests.tone(#"{"blacks":0,"contrast":101,"highlights":0,"shadows":0,"whites":0}"#, version: "2"))?.kind == .malformed)
        #expect(failure(S10RecipeDecoderTests.presence(#"{"saturation":0,"vibrance":0}"#, version: "2"))?.kind == .malformed)
        #expect(failure(S10RecipeDecoderTests.presence(#"{"saturation":0,"vibrance":11,"hue":1}"#, version: "2"))?.kind == .malformed)
        #expect(failure(S15RecipeDecoderTests.grain(S15RecipeDecoderTests.grainParams(amount: "101"), version: "5"))?.kind == .malformed)
        #expect(failure(S10RecipeDecoderTests.presence(version: "2") + "," + S09RecipeDecoderTests.tone(version: "2"))?.kind == .malformed, "order")
        #expect(failure(S10RecipeDecoderTests.presence(version: "2"), graph: "2")?.kind == .malformed, "presence is graph 3")
        #expect(try decode(S09RecipeDecoderTests.tone(version: "2"), graph: "2").operationVersions == [2], "basicTone exists from graph 2")
    }

    @Test("presence 3, basicTone 3 and grain 6 need a newer build")
    func laterVersions() {
        #expect(failure(S10RecipeDecoderTests.presence(version: "3"))?.reason == "operation presence version 3 is not available in this build")
        #expect(failure(S09RecipeDecoderTests.tone(version: "3"))?.reason == "operation basicTone version 3 is not available in this build")
        #expect(failure(S15RecipeDecoderTests.grain(version: "6"))?.reason == "operation grain version 6 is not available in this build")
        for version in ["3", "4", "99"] {
            #expect(failure(S10RecipeDecoderTests.presence(version: version))?.kind == .unsupported, "presence \(version)")
            #expect(failure(S09RecipeDecoderTests.tone(version: version))?.kind == .unsupported, "basicTone \(version)")
        }
        for version in ["2", "3", "6", "99"] {
            #expect(failure(S15RecipeDecoderTests.grain(version: version))?.kind == .unsupported, "grain \(version)")
        }
    }

    @Test("Every ADR-144 fuzz seed is the committed file and has its listed parser outcome")
    func seedOutcomes() throws {
        let expectations = try JSONDecoder().decode(Seeds.self, from: Data(contentsOf: S09RecipeDecoderTests.fixtureURL("recipes/adr144-seed-expect.json")))
        #expect(expectations.seeds.count == 16 && expectations.seeds.keys.allSatisfy { $0.hasPrefix("adr144-") })
        var outcomes: [String: Int] = [:]
        for (name, seed) in expectations.seeds.sorted(by: { $0.key < $1.key }) {
            let committed = try Data(contentsOf: S09RecipeDecoderTests.fixtureURL("fuzz-seeds/recipe/\(name)"))
            #expect(committed == Data(seed.bytes.utf8), "\(name): the seed file is the fixture's bytes")
            let observed: String
            do {
                let parsed = try RecipeDecoder.decode([UInt8](committed), expectedAssetID: expectations.asset)
                observed = "ok"
                #expect(S15RecipeInvariants.violations(parsed) == 0 && G3RecipeInvariants.violations(parsed) == 0, "\(name)")
            } catch {
                observed = ((error as Any) as? ParseFailure)?.kind.rawValue ?? "other"
            }
            #expect(observed == seed.parser, "\(name)")
            outcomes[observed, default: 0] += 1
        }
        #expect(outcomes == ["ok": 5, "malformed": 7, "unsupported": 4], "\(outcomes)")
    }
}
