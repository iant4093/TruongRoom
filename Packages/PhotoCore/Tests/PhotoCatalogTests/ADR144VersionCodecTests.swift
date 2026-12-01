import Foundation
import PhotoContracts
@_spi(Testing) import PhotoDomain
import Testing
@testable import PhotoCatalog

/// ADR-144 packet P1 (A-U3, codec half; PLAN §4): the strict codec maps the recorded `presence`, `basicTone` and `grain`
/// versions through `requireRenderable` (grain moved to it). ``ProcessBump2`` off (the shipped state until packet P5):
/// presence/basicTone version 2 and grain version 5 are unsupported on read (`unsupportedOperation`, "needs a newer
/// build") and refused on write; version 1 (grain 1 and 4) round trips byte for byte. Switch on (task-local override):
/// versions 2 / 5 decode, keep their version and re-encode byte for byte. Presence 3, basicTone 3 and grain 6 are
/// unsupported in both states. Fixtures: Tests/Fixtures/recipes/adr144-golden.json, adr144-seed-expect.json.
@Suite("ADR-144 codec: recorded versions of presence, basicTone and grain")
struct ADR144VersionCodecTests {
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
            #expect(read == nil && write == nil, "\(label): \(String(describing: read)) \(String(describing: write))")
            let recipe = try codec.decode(bytes, ownerAssetID: asset, context: .read)
            if let versions {
                if let presence = versions["presence"] { #expect(recipe.presence.version == presence, "\(label)") }
                if let tone = versions["basicTone"] { #expect(recipe.basicTone.version == tone, "\(label)") }
                if let grain = versions["grain"] { #expect(recipe.grain.version == grain, "\(label)") }
            }
            #expect(try RecipeEncoder.encode(recipe) == bytes, "\(label): decode → re-encode is the identity")
            #expect(try codec.encodeForWrite(recipe) == bytes, "\(label): passes the write-time gate")
        case "unsupported":
            #expect(read?.code == .unsupportedOperation, "\(label): \(String(describing: read))")
            #expect(write?.code == .invalidInput, "\(label)")
        case "integrity":
            #expect(read?.code == .integrityFailure, "\(label)")
            #expect(write?.code == .invalidInput, "\(label)")
        default:
            Issue.record("\(label): unknown expectation \(expected)")
        }
    }

    @Test("Golden recipes: switch off (versions 2 / 5 unsupported, 1 / 4 byte for byte) and switch on (versions kept)")
    func golden() throws {
        let golden = try JSONDecoder().decode(Golden.self, from: S09CatalogTests.fixture("recipes/adr144-golden.json"))
        let asset = try AssetID(string: golden.asset)
        #expect(golden.recipes.count == 13)
        // The fixture's "codec" column is the switch-off outcome (the state shipped until P5, and the reversal state).
        try ProcessBump2.$testOverride.withValue(false) {
            for fixture in golden.recipes {
                try Self.check(Data(fixture.bytes.utf8), asset: asset, expected: fixture.codec, versions: fixture.versions, label: "\(fixture.name) off")
            }
        }
        for fixture in golden.recipes {
            try Self.check(Data(fixture.bytes.utf8), asset: asset, expected: ProcessBump2.shipped ? fixture.codecSwitchOn : fixture.codec,
                           versions: fixture.versions, label: "\(fixture.name) shipped")
        }
        try ProcessBump2.$testOverride.withValue(true) {
            for fixture in golden.recipes {
                try Self.check(Data(fixture.bytes.utf8), asset: asset, expected: fixture.codecSwitchOn, versions: fixture.versions,
                               label: "\(fixture.name) switch on")
            }
        }
        // With the switch off the refusal names the operation and version (grain included: requireRenderable, not invalidInput).
        try ProcessBump2.$testOverride.withValue(false) {
            for (name, operation, version) in [("presence-v2", "presence", 2), ("basicTone-v2", "basicTone", 2), ("grain-v5", "grain", 5)] {
                let fixture = try #require(golden.recipes.first { $0.name == name })
                let read = caughtPhotoError { _ = try StrictRecipeCodec().decode(Data(fixture.bytes.utf8), ownerAssetID: asset, context: .read) }
                #expect(read?.code == .unsupportedOperation, "\(name)")
                #expect(read?.safeDiagnostic.contains("\(operation) version \(version) is not rendered by this build") == true, "\(name)")
            }
        }
    }

    @Test("Every ADR-144 fuzz seed maps to its listed codec outcome, switch off, shipped and on")
    func seedOutcomes() throws {
        let expectations = try JSONDecoder().decode(Seeds.self, from: S09CatalogTests.fixture("recipes/adr144-seed-expect.json"))
        let asset = try AssetID(string: expectations.asset)
        #expect(expectations.seeds.count == 16)
        for (name, outcome) in expectations.seeds.sorted(by: { $0.key < $1.key }) {
            let bytes = try S09CatalogTests.fixture("fuzz-seeds/recipe/\(name)")
            try ProcessBump2.$testOverride.withValue(false) {
                try Self.check(bytes, asset: asset, expected: outcome.codec, versions: nil, label: "\(name) off")
            }
            try Self.check(bytes, asset: asset, expected: ProcessBump2.shipped ? outcome.codecSwitchOn : outcome.codec, versions: nil,
                           label: "\(name) shipped")
            try ProcessBump2.$testOverride.withValue(true) {
                try Self.check(bytes, asset: asset, expected: outcome.codecSwitchOn, versions: nil, label: "\(name) switch on")
            }
        }
    }

    @Test("Switch off: the app never writes version 2 / 5 (such a value cannot be built, and one made switched on fails the gate)")
    func neverWritten() throws {
        let asset = AssetID()
        // A pinned graph-3 recipe the write gate accepts (as ADR103GrainCatalogTests), built in the state it is used in: values
        // at identity carry the current version, and the gate compares the decoded recipe with the given one.
        let base = { try S05.recipe(asset: asset, hundredths: 10).upgradedToCurrentGraph() }
        let made = try ProcessBump2.$testOverride.withValue(true) {
            let base = try base()
            return (base.with(presence: PresenceValues.identity.with(.vibrance, 12)),
             base.with(basicTone: BasicToneValues.identity.with(.whites, 9)),
             base.with(grain: GrainValues.identity.with(.amount, 15, seed: GrainSeed.lightroomLike)))
        }
        #expect(made.0.presence.version == 2 && made.1.basicTone.version == 2 && made.2.grain.version == 5)
        try ProcessBump2.$testOverride.withValue(false) {
            #expect(caughtPhotoError { _ = try PresenceValues(vibrance: 12, version: 2) }?.code == .invalidInput)
            #expect(caughtPhotoError { _ = try BasicToneValues(whites: 9, version: 2) }?.code == .invalidInput)
            #expect(caughtPhotoError { _ = try GrainValues(amount: 15, seed: GrainSeed.lightroomLike, version: 5) }?.code == .invalidInput)
            for recipe in [made.0, made.1, made.2] {
                #expect(caughtPhotoError { _ = try StrictRecipeCodec().encodeForWrite(recipe) }?.code == .invalidInput)
            }
            // A new operation made switched off records versions 1 / 1 / 4 and passes the gate.
            let fresh = try base().with(presence: PresenceValues.identity.with(.vibrance, 12)).with(basicTone: BasicToneValues.identity.with(.whites, 9))
                .with(grain: GrainValues.identity.with(.amount, 15, seed: GrainSeed.lightroomLike))
            let bytes = try StrictRecipeCodec().encodeForWrite(fresh)
            let text = String(decoding: bytes, as: UTF8.self)
            #expect(text.contains(#""whites":9},"version":1"#) && text.contains(#""vibrance":12},"version":1"#) && text.contains(#""size":25},"version":4"#))
        }
        // Switched on, the same values pass the gate and round trip at their versions.
        try ProcessBump2.$testOverride.withValue(true) {
            for recipe in [made.0, made.1, made.2] {
                let bytes = try StrictRecipeCodec().encodeForWrite(recipe)
                #expect(try StrictRecipeCodec().decode(bytes, ownerAssetID: asset, context: .read) == recipe)
            }
        }
    }
}
