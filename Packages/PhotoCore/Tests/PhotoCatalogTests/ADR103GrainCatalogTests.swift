import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// ADR-103 catalog half: a stored version-1 grain recipe reads back as version 1 and re-encodes byte for byte
/// (its look is unchanged until Update to Current Process); a new grain operation is written as version 4 with the
/// fixed seed and reads back the same.
@Suite("ADR-103 catalog: grain v1 bytes kept, grain v4 written and read back")
struct ADR103GrainCatalogTests {
    @Test("A version-1 grain recipe (S15's golden bytes) decodes at version 1 with its seed and re-encodes byte for byte")
    func legacyBytes() throws {
        let codec = StrictRecipeCodec()
        let bytes = try S09CatalogTests.fixture("fuzz-seeds/recipe/s15-06-grain.json")
        let asset = try AssetID(string: "0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0")
        let recipe = try codec.decode(bytes, ownerAssetID: asset, context: .read)
        #expect(recipe.grain.version == 1 && recipe.grain.seed == 1_653_368_407 && recipe.grain.amount == 10)
        #expect(try codec.encodeForWrite(recipe) == bytes, "the stored bytes are kept")
        // An edit keeps the version and the seed.
        let edited = recipe.with(grain: recipe.grain.with(.size, 40, seed: GrainSeed.lightroomLike))
        #expect(edited.grain.version == 1 && edited.grain.seed == 1_653_368_407)
        #expect(String(decoding: try codec.encodeForWrite(edited), as: UTF8.self).contains(#""seed":1653368407,"size":40},"version":1}"#))
    }

    @Test("A new grain operation is written as version 4 with the fixed seed and reads back equal")
    func currentBytes() throws {
        let codec = StrictRecipeCodec()
        let asset = AssetID()
        let base = try S05.recipe(asset: asset, hundredths: 10).upgradedToCurrentGraph()
        let grained = base.with(grain: base.grain.with(.amount, 30, seed: GrainSeed.newOperation(for: VariantID())))
        let bytes = try codec.encodeForWrite(grained)
        #expect(String(decoding: bytes, as: UTF8.self).contains(#"{"id":"grain","params":{"amount":30,"roughness":50,"seed":1414678321,"size":25},"version":\#(GrainValues.algorithmVersion)}"#))
        let read = try codec.decode(bytes, ownerAssetID: asset, context: .write)
        // ADR-144: the current version (4; 5 with ProcessBump2).
        #expect(read == grained && read.grain.version == GrainValues.algorithmVersion && read.grain.seed == GrainSeed.lightroomLike)
    }
}
