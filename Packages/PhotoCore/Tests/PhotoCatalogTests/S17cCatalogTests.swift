import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import PhotoParsers
import Testing
@testable import PhotoCatalog

/// S17c catalog half: the strict codec maps `caAuto` v1 (read and write), the parser's documented
/// statuses and storage bound are the Domain's, and every golden and fuzz seed has its listed codec
/// outcome. Remove Chromatic Aberration edits are ordinary `edit.lens` revisions on the existing
/// schema (no migration; S17c adds none).
@Suite("S17c catalog: caAuto recipes", .serialized)
struct S17cCatalogTests {
    struct Golden: Decodable {
        struct Recipe: Decodable {
            let name: String
            let bytes: String
            let kinds: [String]
            let pending: Bool
            let renders: Bool
        }

        let asset: String
        let statuses: [String]
        let storageBound: Double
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
        try JSONDecoder().decode(Golden.self, from: S09CatalogTests.fixture("recipes/s17c-golden.json"))
    }

    @Test("Parity: the parser's statuses and storage bound are the Domain's; caAuto is available")
    func parity() {
        #expect(RecipeDecoder.caAutoStatuses == Set(CAAutoStatus.allCases.map(\.rawValue)))
        #expect(RecipeDecoder.caAutoCoefficientBound == CAAutoResolution.storageBound)
        // ADR-131: versions 1 (kept for recorded recipes) and 2 (new operations); the parser's translation bound is the Domain's.
        #expect(RecipeDecoder.parsedOperationVersions["caAuto"] == [1, 2] && GraphRegistry.isAvailable(.caAuto))
        #expect(Set((RecipeDecoder.parsedOperationVersions["caAuto"] ?? []).map { Int($0) }) == CAAutoValues.renderableVersions)
        #expect(RecipeDecoder.caAutoTranslationBound == CAAutoResolution.translationStorageBound)
    }

    @Test("Every golden caAuto recipe decodes, re-encodes to its bytes and passes the write gate; pending and render follow the rule")
    func goldenRecipes() throws {
        let golden = try Self.golden()
        let asset = try AssetID(string: golden.asset)
        let codec = StrictRecipeCodec()
        #expect(golden.recipes.count >= 16 && golden.storageBound == CAAutoResolution.storageBound)
        for fixture in golden.recipes {
            let bytes = Data(fixture.bytes.utf8)
            let recipe = try codec.decode(bytes, ownerAssetID: asset, context: .read)
            #expect(recipe.operationKinds.map(\.rawValue) == fixture.kinds && recipe.graphVersion == 3, "\(fixture.name)")
            #expect(recipe.caAuto.needsEstimate == fixture.pending && recipe.caAuto.rendersCorrection == fixture.renders, "\(fixture.name)")
            #expect(try RecipeEncoder.encode(recipe) == bytes, "\(fixture.name): decode → re-encode is the identity")
            #expect(try codec.encodeForWrite(recipe) == bytes, "\(fixture.name)")
            #expect(try codec.decode(bytes, ownerAssetID: asset, context: .write) == recipe, "\(fixture.name): the write context accepts it")
            // ADR-100.1: the recorded version is kept (a v1 golden stays v1 and has no translation).
            #expect(recipe.caAuto.version == (fixture.name.hasPrefix("v2-") ? 2 : 1), "\(fixture.name)")
            if recipe.caAuto.version == 1 { #expect(!(recipe.caAuto.resolved?.hasTranslation ?? false), "\(fixture.name)") }
        }
    }

    @Test("Every S17c fuzz seed maps to its listed codec outcome at read; at write only a clean recipe passes")
    func seedOutcomes() throws {
        let expectations = try JSONDecoder().decode(Seeds.self, from: S09CatalogTests.fixture("recipes/s17c-seed-expect.json"))
        let asset = try AssetID(string: expectations.asset)
        let codec = StrictRecipeCodec()
        #expect(expectations.seeds.count >= 41)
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

    @Test("The codec refuses caAuto under graph 2 and round-trips the app's own encodings (pending, estimated, off with an estimate)")
    func writeGate() throws {
        let asset = try AssetID(string: try Self.golden().asset)
        let codec = StrictRecipeCodec()
        let estimate = try CAAutoResolution(status: .estimated, c1R: 0.00031, c3R: 0.00019, c1B: -0.00029, c3B: -0.00021)
        let older = DevelopRecipe(sourceAssetID: asset, providerConfig: .pinned(providerID: "apple.cirawfilter", decoderVersion: "9"), exposure: .zero,
                                  graphVersion: 2, caAuto: .defaultForNewPhotos)
        #expect(older.disallowedOperationKinds == [.caAuto])
        #expect(caughtPhotoError { _ = try codec.encodeForWrite(older) }?.code == .invalidInput)
        // ADR-131: v2 (with translations) and the v1 encodings a recorded recipe keeps.
        let v2 = try CAAutoResolution(status: .estimated, c1R: 0.00031, c3R: 0.00019, c1B: -0.00029, c3B: -0.00021, txR: 0.06, tyR: -0.04,
                                      txB: -0.58, tyB: -0.33)
        let v1 = try CAAutoResolution(status: .estimated, c1R: 0.00031, c3R: 0.00019, c1B: -0.00029, c3B: -0.00021, version: 1)
        for values in [CAAutoValues.defaultForNewPhotos, CAAutoValues(enabled: true, resolved: estimate), CAAutoValues(enabled: false, resolved: estimate),
                       CAAutoValues(enabled: true, resolved: .notApplied(.rejectedResidual)), CAAutoValues(enabled: true, resolved: v2),
                       CAAutoValues(enabled: true, resolved: v1), CAAutoValues(enabled: true, version: 1),
                       CAAutoValues(enabled: true, resolved: .notApplied(.skippedLowEdges, version: 1))] {
            let recipe = older.upgradedToCurrentGraph().with(caAuto: values)
            let bytes = try codec.encodeForWrite(recipe)
            #expect(try codec.decode(bytes, ownerAssetID: asset, context: .write) == recipe, "\(values)")
        }
    }
}
