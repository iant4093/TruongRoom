import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import PhotoParsers
import Testing
@testable import PhotoCatalog

/// S17d catalog half: the strict codec maps `defringe` v1 (read and write), the parser's defaults
/// and ranges are the Domain's, and every golden and fuzz seed has its listed codec outcome. Defringe
/// edits are ordinary `edit.lens` revisions on the existing schema (no migration; S17d adds none).
@Suite("S17d catalog: defringe recipes", .serialized)
struct S17dCatalogTests {
    struct Golden: Decodable {
        struct Params: Decodable {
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
            let renders: Bool
        }

        let asset: String
        let recipes: [Recipe]
    }

    struct Seeds: Decodable {
        struct Seed: Decodable {
            let codec: String
        }

        let asset: String
        let seeds: [String: Seed]
    }

    static func golden() throws -> Golden {
        try JSONDecoder().decode(Golden.self, from: S09CatalogTests.fixture("recipes/s17d-golden.json"))
    }

    @Test("Parity: the parser's defaults and ranges are the Domain's; defringe is available and mirrored in the decoder's table")
    func parity() throws {
        let defaults = RecipeDecoder.defringeDefaults
        let fromParser = try DefringeValues(purpleAmount: defaults.purpleAmount, purpleHueLo: defaults.purpleHueLo, purpleHueHi: defaults.purpleHueHi,
                                            greenAmount: defaults.greenAmount, greenHueLo: defaults.greenHueLo, greenHueHi: defaults.greenHueHi)
        #expect(fromParser == DefringeValues.identity)
        #expect(RecipeDecoder.defringeKeys == Set(DefringeField.allCases.map(\.recipeKey)))
        #expect(Int(RecipeDecoder.defringeAmountMaximum) == DefringeField.purpleAmount.range.upperBound
            && Int(RecipeDecoder.defringeHueMaximum) == DefringeField.purpleHueHi.range.upperBound)
        #expect(RecipeDecoder.parsedOperationVersions["defringe"] == [Int64(DefringeValues.algorithmVersion)] && GraphRegistry.isAvailable(.defringe))
        let entry = try #require(RecipeOperationTable.entry("defringe"))
        #expect(entry.order == RecipeOperationKind.defringe.canonicalOrder
            && UInt32(entry.firstGraphVersion) == GraphRegistry.entry(for: .defringe).firstGraphVersion)
    }

    @Test("Every golden defringe recipe decodes to its values, re-encodes to its bytes and passes the write gate")
    func goldenRecipes() throws {
        let golden = try Self.golden()
        let asset = try AssetID(string: golden.asset)
        let codec = StrictRecipeCodec()
        #expect(golden.recipes.count >= 9)
        for fixture in golden.recipes {
            let bytes = Data(fixture.bytes.utf8)
            let recipe = try codec.decode(bytes, ownerAssetID: asset, context: .read)
            let expected = try DefringeValues(
                purpleAmount: fixture.defringe.purpleAmount, purpleHueLo: fixture.defringe.purpleHueLo, purpleHueHi: fixture.defringe.purpleHueHi,
                greenAmount: fixture.defringe.greenAmount, greenHueLo: fixture.defringe.greenHueLo, greenHueHi: fixture.defringe.greenHueHi
            )
            #expect(recipe.defringe == expected && recipe.operationKinds.map(\.rawValue) == fixture.kinds && recipe.graphVersion == 3, "\(fixture.name)")
            #expect(recipe.defringe.isRenderIdentity == !fixture.renders, "\(fixture.name)")
            let reencoded = try RecipeEncoder.encode(recipe)
            #expect(reencoded == bytes, "\(fixture.name): decode → re-encode is the identity")
            let written = try codec.encodeForWrite(recipe)
            #expect(written == bytes, "\(fixture.name)")
            let again = try codec.decode(bytes, ownerAssetID: asset, context: .write)
            #expect(again == recipe, "\(fixture.name): the write context accepts it")
        }
    }

    @Test("Every S17d fuzz seed maps to its listed codec outcome at read; at write only a clean recipe passes")
    func seedOutcomes() throws {
        let expectations = try JSONDecoder().decode(Seeds.self, from: S09CatalogTests.fixture("recipes/s17d-seed-expect.json"))
        let asset = try AssetID(string: expectations.asset)
        let codec = StrictRecipeCodec()
        #expect(expectations.seeds.count >= 30)
        for (name, seed) in expectations.seeds.sorted(by: { $0.key < $1.key }) {
            let bytes = try S09CatalogTests.fixture("fuzz-seeds/recipe/\(name)")
            let error = caughtPhotoError { _ = try codec.decode(bytes, ownerAssetID: asset, context: .read) }
            switch seed.codec {
            case "ok": #expect(error == nil, "\(name)")
            case "unsupported": #expect(error?.code == .unsupportedOperation, "\(name)")
            case "integrity": #expect(error?.code == .integrityFailure, "\(name)")
            default: Issue.record("\(name): unknown expectation \(seed.codec)")
            }
            let write = caughtPhotoError { _ = try codec.decode(bytes, ownerAssetID: asset, context: .write) }
            #expect((write == nil) == (seed.codec == "ok"), "\(name)")
        }
    }

    @Test("The codec refuses defringe under graph 2 and round-trips the app's own encodings (an amount, a window only, a sampled window)")
    func writeGate() throws {
        let asset = try AssetID(string: try Self.golden().asset)
        let codec = StrictRecipeCodec()
        let older = DevelopRecipe(sourceAssetID: asset, providerConfig: .pinned(providerID: "apple.cirawfilter", decoderVersion: "9"), exposure: .zero,
                                  graphVersion: 2, defringe: try DefringeValues(purpleAmount: 5))
        #expect(older.disallowedOperationKinds == [.defringe])
        #expect(caughtPhotoError { _ = try codec.encodeForWrite(older) }?.code == .invalidInput)
        let cases = [try DefringeValues(purpleAmount: 5), try DefringeValues(purpleHueLo: 42, purpleHueHi: 62),
                     try DefringeValues(purpleAmount: 5, purpleHueLo: 42, purpleHueHi: 62, greenAmount: 20, greenHueLo: 0, greenHueHi: 100)]
        for values in cases {
            let recipe = older.upgradedToCurrentGraph().with(defringe: values)
            let bytes = try codec.encodeForWrite(recipe)
            let decoded = try codec.decode(bytes, ownerAssetID: asset, context: .write)
            #expect(decoded == recipe, "\(values)")
        }
        // Every field at its default writes no operation at all.
        let none = older.upgradedToCurrentGraph().with(defringe: .identity)
        let bytes = try codec.encodeForWrite(none)
        #expect(!String(decoding: bytes, as: UTF8.self).contains("defringe"))
    }
}
