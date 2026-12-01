import Foundation
import PhotoContracts
@_spi(Testing) import PhotoDomain
import Testing
@testable import PhotoCatalog

/// ADR-140 packet P1 (A-U3, codec half): the strict codec maps the recorded `postCropVignette` and `toneCurve` version.
/// Shipped (``ToneProcessV3`` off): a version-2 recipe is unsupported on read and refused on write, and version 1 round
/// trips byte for byte. Switch on (task-local override): version 2 decodes, keeps its version and re-encodes byte for
/// byte. Version 3 is unsupported in both states. Fixtures: Tests/Fixtures/recipes/adr140-golden.json, adr140-seed-expect.json.
@Suite("ADR-140 codec: recorded versions of the vignette and the tone curve")
struct ADR140CodecTests {
    struct Golden: Decodable {
        struct Fixture: Decodable {
            let name: String
            let bytes: String
            let versions: [String: Int]
            let codec: String
            let codecSwitchOn: String
        }

        let asset: String
        let recipes: [Fixture]
    }

    struct Seeds: Decodable {
        struct Outcome: Decodable {
            let codec: String
            let codecSwitchOn: String
        }

        let asset: String
        let seeds: [String: Outcome]
    }

    /// Checks one recipe's codec outcome in the current state of the switch.
    static func check(_ bytes: Data, asset: AssetID, expected: String, versions: [String: Int]?, label: String) throws {
        let codec = StrictRecipeCodec()
        let read = caughtPhotoError { _ = try codec.decode(bytes, ownerAssetID: asset, context: .read) }
        let write = caughtPhotoError { _ = try codec.decode(bytes, ownerAssetID: asset, context: .write) }
        switch expected {
        case "ok":
            #expect(read == nil && write == nil, "\(label)")
            let recipe = try codec.decode(bytes, ownerAssetID: asset, context: .read)
            if let versions {
                if let vignette = versions["postCropVignette"] { #expect(recipe.postCropVignette.version == vignette, "\(label)") }
                if let curve = versions["toneCurve"] { #expect(recipe.toneCurve.version == curve, "\(label)") }
            }
            #expect(try RecipeEncoder.encode(recipe) == bytes, "\(label): decode → re-encode is the identity")
            #expect(try codec.encodeForWrite(recipe) == bytes, "\(label): passes the write-time gate")
        case "unsupported":
            #expect(read?.code == .unsupportedOperation, "\(label)")
            #expect(write?.code == .invalidInput, "\(label)")
        case "integrity":
            #expect(read?.code == .integrityFailure, "\(label)")
            #expect(write?.code == .invalidInput, "\(label)")
        default:
            Issue.record("\(label): unknown expectation \(expected)")
        }
    }

    @Test("Golden recipes: switch off (version 2 unsupported, version 1 byte for byte) and switch on, the shipped state (version 2 kept)")
    func golden() throws {
        let golden = try JSONDecoder().decode(Golden.self, from: S09CatalogTests.fixture("recipes/adr140-golden.json"))
        let asset = try AssetID(string: golden.asset)
        #expect(golden.recipes.count == 8 && ToneProcessV3.shipped)
        // The fixture's "codec" column is the switch-off outcome (the reversal state, ADR-140 item 9).
        try ToneProcessV3.$testOverride.withValue(false) {
            for fixture in golden.recipes {
                try Self.check(Data(fixture.bytes.utf8), asset: asset, expected: fixture.codec, versions: fixture.versions, label: "\(fixture.name) off")
            }
        }
        for fixture in golden.recipes {
            try Self.check(Data(fixture.bytes.utf8), asset: asset, expected: fixture.codecSwitchOn, versions: fixture.versions, label: "\(fixture.name) shipped")
        }
        try ToneProcessV3.$testOverride.withValue(true) {
            for fixture in golden.recipes {
                try Self.check(Data(fixture.bytes.utf8), asset: asset, expected: fixture.codecSwitchOn, versions: fixture.versions,
                               label: "\(fixture.name) switch on")
            }
        }
        // With the switch off the refusal names the version, not a generic parser failure.
        let v2 = try #require(golden.recipes.first { $0.name == "vignette-v2" })
        let read = ToneProcessV3.$testOverride.withValue(false) {
            caughtPhotoError { _ = try StrictRecipeCodec().decode(Data(v2.bytes.utf8), ownerAssetID: asset, context: .read) }
        }
        #expect(read?.safeDiagnostic.contains("postCropVignette version 2 is not rendered by this build") == true)
    }

    @Test("Every ADR-140 fuzz seed maps to its listed codec outcome, switch off and on (shipped)")
    func seedOutcomes() throws {
        let expectations = try JSONDecoder().decode(Seeds.self, from: S09CatalogTests.fixture("recipes/adr140-seed-expect.json"))
        let asset = try AssetID(string: expectations.asset)
        #expect(expectations.seeds.count == 12)
        for (name, outcome) in expectations.seeds.sorted(by: { $0.key < $1.key }) {
            let bytes = try S09CatalogTests.fixture("fuzz-seeds/recipe/\(name)")
            try ToneProcessV3.$testOverride.withValue(false) {
                try Self.check(bytes, asset: asset, expected: outcome.codec, versions: nil, label: "\(name) off")
            }
            try Self.check(bytes, asset: asset, expected: outcome.codecSwitchOn, versions: nil, label: "\(name) shipped")
            try ToneProcessV3.$testOverride.withValue(true) {
                try Self.check(bytes, asset: asset, expected: outcome.codecSwitchOn, versions: nil, label: "\(name) switch on")
            }
        }
    }

    @Test("Switch off: the app never writes version 2 (a version-2 value cannot be built, so no recipe carries one)")
    func neverWritten() throws {
        try ToneProcessV3.$testOverride.withValue(false) { try Self.offWriteGate() }
    }

    static func offWriteGate() throws {
        #expect(!ToneProcessV3.isEnabled)
        #expect(caughtPhotoError { _ = try VignetteValues(amount: -9, version: 2) }?.code == .invalidInput)
        let master = [CurveKnot(x: 0, y: 20), CurveKnot(x: 255, y: 250)]
        #expect(caughtPhotoError { _ = try ToneCurveValues(master: master, version: 2) }?.code == .invalidInput)
        // Values made with the switch on cannot pass the shipped write gate.
        let asset = try AssetID(string: "0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0")
        let recipe = ToneProcessV3.$testOverride.withValue(true) {
            DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero).upgradedToCurrentGraph()
                .with(postCropVignette: VignetteValues.identity.with(.amount, -9))
        }
        #expect(recipe.postCropVignette.version == 2)
        #expect(caughtPhotoError { _ = try StrictRecipeCodec().encodeForWrite(recipe) }?.code == .invalidInput)
    }
}
