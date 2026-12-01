import Foundation
import Testing
@testable import PhotoParsers

/// ADR-140 packet P1 (A-U3, parser half): `postCropVignette` and `toneCurve` versions 1 and 2 have the same parameters;
/// the strict decoder reads both and records each element's version in `ParsedRecipe.operationVersions`; version 3 is
/// unsupported. Whether version 2 renders is the catalog codec's decision (ADR140CodecTests). Fixtures:
/// Tests/Fixtures/recipes/adr140-golden.json and adr140-seed-expect.json (make_recipe_fixtures.py).
@Suite("ADR-140 strict decoder: vignette and tone curve versions 1 and 2")
struct ADR140RecipeDecoderTests {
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

    @Test("The version table reads postCropVignette and toneCurve versions 1 and 2; every other entry is unchanged")
    func versionTable() {
        #expect(RecipeDecoder.parsedOperationVersions["postCropVignette"] == [1, 2])
        #expect(RecipeDecoder.parsedOperationVersions["toneCurve"] == [1, 2])
        // ADR-144 widened basicTone (1, 2) and grain (1, 4, 5); ADR144VersionDecoderTests checks them.
        #expect(RecipeDecoder.parsedOperationVersions["basicTone"] == [1, 2] && RecipeDecoder.parsedOperationVersions["whiteBalance"] == [1])
        #expect(RecipeDecoder.parsedOperationVersions["grain"] == [1, 4, 5] && RecipeDecoder.parsedOperationVersions["perspective"] == [1, 2])
    }

    @Test("Every golden recipe decodes; each element's recorded version is in operationVersions, in operation order")
    func goldenVersions() throws {
        let golden = try JSONDecoder().decode(Golden.self, from: Data(contentsOf: S09RecipeDecoderTests.fixtureURL("recipes/adr140-golden.json")))
        #expect(golden.recipes.count == 8)
        for fixture in golden.recipes {
            let parsed = try RecipeDecoder.decode(Array(fixture.bytes.utf8), expectedAssetID: golden.asset)
            #expect(parsed.operationVersions.count == parsed.operations.count, "\(fixture.name)")
            for (index, operation) in parsed.operations.enumerated() {
                let expected = fixture.versions[operation.id] ?? (operation.id == "grain" ? parsed.operationVersion(at: index) : 1)
                #expect(parsed.operationVersion(at: index) == expected, "\(fixture.name) \(operation.id)")
            }
            #expect(S15RecipeInvariants.violations(parsed) == 0 && G3RecipeInvariants.violations(parsed) == 0, "\(fixture.name)")
        }
    }

    @Test("The same parameters at versions 1 and 2 parse to the same operation; only the recorded version differs")
    func sameParameters() throws {
        let golden = try JSONDecoder().decode(Golden.self, from: Data(contentsOf: S09RecipeDecoderTests.fixtureURL("recipes/adr140-golden.json")))
        func parsed(_ name: String) throws -> ParsedRecipe {
            let fixture = try #require(golden.recipes.first { $0.name == name })
            return try RecipeDecoder.decode(Array(fixture.bytes.utf8), expectedAssetID: golden.asset)
        }
        for kind in ["vignette", "curve"] {
            let one = try parsed("\(kind)-v1"), two = try parsed("\(kind)-v2")
            #expect(one.operations == two.operations && one.operationVersions == [1] && two.operationVersions == [2], "\(kind)")
        }
        // A value built without the decoder reads every version as 1.
        let built = ParsedRecipe(schemaVersion: 1, graphVersion: 3, sourceAssetID: golden.asset, providerConfig: .providerDefault(kind: "cameraRaw"),
                                 operations: try parsed("vignette-v2").operations, acceptedArtifacts: [])
        #expect(built.operationVersions.isEmpty && built.operationVersion(at: 0) == 1 && built.operationVersion(at: 9) == 1)
    }

    @Test("Every ADR-140 fuzz seed is the committed file and has its listed parser outcome")
    func seedOutcomes() throws {
        let expectations = try JSONDecoder().decode(Seeds.self, from: Data(contentsOf: S09RecipeDecoderTests.fixtureURL("recipes/adr140-seed-expect.json")))
        #expect(expectations.seeds.count == 12 && expectations.seeds.keys.allSatisfy { $0.hasPrefix("adr140-") })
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
        #expect(outcomes == ["ok": 4, "malformed": 6, "unsupported": 2], "\(outcomes)")
    }
}
