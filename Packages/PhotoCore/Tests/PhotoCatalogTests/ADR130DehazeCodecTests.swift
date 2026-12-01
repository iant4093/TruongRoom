import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// ADR-130 catalog half: the strict codec maps `dehaze` v1 with its recorded version and re-encodes it byte for byte; a
/// later version is refused (unsupported at read, invalid at write), never rendered as version 1 or as amount 0; every
/// committed recipe fixture of the earlier slices still decodes to no Dehaze (process-version isolation, ADR-100.1).
@Suite("ADR-130 catalog: dehaze v1 codec round trip, later versions refused, older recipes unchanged")
struct ADR130DehazeCodecTests {
    static func bytes(asset: AssetID, operations: String) -> Data {
        Data(("{\"acceptedArtifacts\":[],\"graphVersion\":3,\"maskRoots\":[],\"operations\":[\(operations)],\"profileDependencies\":[],"
            + "\"providerConfig\":{\"decoderSelection\":\"pinned\",\"decoderVersion\":\"8\",\"kind\":\"cameraRaw\",\"providerID\":\"apple.cirawfilter\"},"
            + "\"schemaVersion\":1,\"sourceAssetID\":\"\(asset.description)\"}").utf8)
    }

    @Test("Round trip: decode → re-encode is the identity for Dehaze alone, at both ends, and between exposure and detailBand")
    func roundTrip() throws {
        let asset = AssetID()
        let codec = StrictRecipeCodec()
        for operations in [
            #"{"id":"dehaze","params":{"amount":16},"version":1}"#,
            #"{"id":"dehaze","params":{"amount":-100},"version":1}"#,
            #"{"id":"dehaze","params":{"amount":100},"version":1}"#,
            #"{"id":"exposure","params":{"ev":0.37},"version":1},{"id":"dehaze","params":{"amount":-25},"version":1},{"id":"detailBand","params":{"clarity":8,"texture":11},"version":1}"#,
        ] {
            let data = Self.bytes(asset: asset, operations: operations)
            let recipe = try codec.decode(data, ownerAssetID: asset, context: .read)
            #expect(recipe.dehaze.version == 1 && recipe.dehaze.amount != 0, "\(operations)")
            #expect(try RecipeEncoder.encode(recipe) == data, "\(operations): decode → re-encode is the identity")
            #expect(try codec.encodeForWrite(recipe) == data, "\(operations): passes the write-time gate")
            #expect(try codec.decode(data, ownerAssetID: asset, context: .write) == recipe)
        }
        #expect(caughtPhotoError { try StrictRecipeCodec.requireAvailable(operationID: "dehaze", context: .write) } == nil)
    }

    @Test("A later Dehaze version is refused whole (unsupported at read, invalid at write); a malformed one is an integrity failure")
    func refusals() throws {
        let asset = AssetID()
        let codec = StrictRecipeCodec()
        let later = Self.bytes(asset: asset, operations: #"{"id":"dehaze","params":{"amount":16},"version":2}"#)
        let read = caughtPhotoError { _ = try codec.decode(later, ownerAssetID: asset, context: .read) }
        #expect(read?.code == .unsupportedOperation && read?.safeDiagnostic.contains("operation dehaze version 2 is not available in this build") == true)
        #expect(caughtPhotoError { _ = try codec.decode(later, ownerAssetID: asset, context: .write) }?.code == .invalidInput)
        for params in [#"{"amount":0}"#, #"{"amount":101}"#, #"{"amount":12.5}"#, #"{"amount":"4"}"#, #"{}"#, #"{"amount":4,"x":1}"#] {
            let data = Self.bytes(asset: asset, operations: #"{"id":"dehaze","params":\#(params),"version":1}"#)
            #expect(caughtPhotoError { _ = try codec.decode(data, ownerAssetID: asset, context: .read) }?.code == .integrityFailure, "\(params)")
        }
        let order = Self.bytes(asset: asset, operations: #"{"id":"detailBand","params":{"clarity":8,"texture":11},"version":1},{"id":"dehaze","params":{"amount":4},"version":1}"#)
        #expect(caughtPhotoError { _ = try codec.decode(order, ownerAssetID: asset, context: .read) }?.code == .integrityFailure, "dehaze after detailBand")
    }

    @Test("Process-version isolation: every committed golden recipe of the earlier slices decodes to no Dehaze")
    func olderRecipesUnchanged() throws {
        struct Golden: Decodable {
            struct Fixture: Decodable {
                let name: String
                let bytes: String
                let codec: String?
            }
            let asset: String
            let fixtures: [Fixture]?
            let recipes: [Fixture]?
        }
        let codec = StrictRecipeCodec()
        var checked = 0
        for file in ["s09", "g3", "s08", "s13", "s14", "s10", "s11", "s12", "s15", "s16", "s16b", "s17b", "s17c", "s17d"] {
            guard let data = try? S09CatalogTests.fixture("recipes/\(file)-golden.json"),
                  let golden = try? JSONDecoder().decode(Golden.self, from: data) else { continue }
            let asset = try AssetID(string: golden.asset)
            for fixture in (golden.fixtures ?? []) + (golden.recipes ?? []) where fixture.codec == nil || fixture.codec == "ok" {
                let bytes = Data(fixture.bytes.utf8)
                guard let recipe = try? codec.decode(bytes, ownerAssetID: asset, context: .read) else { continue }
                // Each file's own U-REC test already checks its bytes; here: no Dehaze appears, so no dehaze node ever renders.
                #expect(recipe.dehaze == .identity && !recipe.operationKinds.contains(.dehaze), "\(file) \(fixture.name)")
                checked += 1
            }
        }
        #expect(checked > 20, "\(checked) recipes checked")
    }
}
