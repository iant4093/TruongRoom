import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import PhotoParsers
import Testing
@testable import PhotoCatalog

/// ADR-144 F1 for the S23 Lightroom-catalog import in the real catalog: a photo placed on an online asset whose baseline
/// and snapshots are pinned (the pin in each command's intent, the OS RAW identity in the photo's result), an offline
/// master and its virtual copy recorded `baselinePinUnresolved`, committed through `commitLightroomWindow`, with the
/// independent verifier's V-L21 (and V146: no snapshot drops its parent's pin) passing; a photo intent that names a pin
/// over an unpinned recipe fails V-L21.
@Suite("ADR-144 F1: Lightroom import pins in the catalog", .serialized)
struct F1LightroomPinStoreTests {
    typealias S23 = S23bLightroomImportStoreTests
    static let pin = ImportBaselinePin(providerID: "apple.cirawfilter", decoderVersion: "8")
    static let osBuild = "26A-F1-TEST"

    static func recipe(_ asset: AssetID, hundredths: Int, pinned: Bool) throws -> (Data, SHA256Digest) {
        var recipe = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero)
        if hundredths != 0 { recipe = recipe.with(exposure: try ExposureValue(hundredths: hundredths)) }
        if pinned { recipe = recipe.pinning(providerID: pin.providerID, decoderVersion: pin.decoderVersion) }
        let bytes = try recipe.encoded()
        return (bytes, try S23.digest([UInt8](bytes)))
    }

    /// A photo placed on the catalog's (online) S03 asset: baseline +0.30, a snapshot with settings and a neutral one, all
    /// pinned. `intentPinOnly`: the recipe is left unpinned while the intent names the pin (the corruption case).
    static func onlinePhoto(_ f: S23.Fixture, intentPinOnly: Bool = false) throws -> LightroomPhotoCommit {
        let asset = f.catalog.photos[0].assetID
        let variant = VariantID()
        let (baseline, baselineHash) = try recipe(asset, hundredths: 30, pinned: !intentPinOnly)
        var snapshots: [LightroomSnapshotCommit] = []
        var retained = [try S23.retained("s = { Exposure2012 = 0.30, }\n", owner: variant.uuid, role: .developSettings)]
        for (index, hundredths) in [-20, 0].enumerated() {
            let (bytes, hash) = try recipe(asset, hundredths: hundredths, pinned: !intentPinOnly)
            let snapshotID = SnapshotID()
            var snapshot = LightroomSnapshotCommit(commandID: CommandID(), snapshotID: snapshotID, revisionID: RevisionID(), name: "Snap \(index + 1)",
                                                   recipe: bytes, recipeHash: hash, lrSnapshotID: Int64(index + 1))
            snapshot.pin = intentPinOnly ? nil : Self.pin
            snapshots.append(snapshot)
            retained.append(try S23.retained("s = { }\n", owner: snapshotID.uuid, role: .snapshotSettings))
        }
        var photo = LightroomPhotoCommit(
            commandID: CommandID(), lrIDLocal: 151, lrGlobalID: "G-151",
            placement: .existingAsset(assetID: asset, preferredLabel: "Lightroom", fileName: "IMG_0001.CR3"),
            variantID: variant, revisionID: RevisionID(), historyEventID: HistoryEventID(), recipe: baseline, recipeHash: baselineHash, pick: .unflagged,
            rating: try Rating(2), colorLabel: .none, fields: [:], lrKeywordIDs: [], memberships: [], history: [], snapshots: snapshots,
            retained: retained, outcome: .fully, reportJSON: try CanonicalJSON.encode(LightroomPhotoReport(outcome: .fully))
        )
        photo.baselinePin = Self.pin
        photo.osRawIdentity = Self.osBuild
        return photo
    }

    @Test("Online pinned (baseline, snapshot with settings, neutral snapshot keeping the pin), offline master and virtual copy unresolved: V-L21 passes")
    func pinnedAndUnresolved() async throws {
        let f = try await S23.started("f1-lr-pins")
        defer { f.catalog.workspace.remove() }
        let store = f.catalog.store
        var summary = try #require(try await store.lightroomImportSummary(importID: f.importID))
        var master = try S23.masterCommit(f, lr: 101, global: "G-101", hundredths: 35, snapshot: false)
        master.baselinePinUnresolved = true
        let online = try Self.onlinePhoto(f)
        _ = try await store.commitLightroomWindow(LightroomImportWindow(
            importID: f.importID, jobID: f.jobID, generation: summary.generation, commandID: CommandID(), pass: .masters, photos: [master, online],
            skipped: [], lastIDLocal: 151
        ))
        guard case .newAsset(let masterAsset, _, _, _, _, _, _) = master.placement else {
            Issue.record("the master is a new asset")
            return
        }
        summary = try await store.advanceLightroomPhase(S23.command(summary), to: .copies)
        var copy = try S23.copyCommit(f, masterGlobal: "G-101", masterAsset: masterAsset, lr: 160, global: "G-160")
        copy.baselinePinUnresolved = true
        _ = try await store.commitLightroomWindow(LightroomImportWindow(
            importID: f.importID, jobID: f.jobID, generation: summary.generation, commandID: CommandID(), pass: .copies, photos: [copy],
            skipped: [], lastIDLocal: 160
        ))
        let rows = try await store.pool.read { db in
            try Row.fetchAll(db, sql: "SELECT kind, intent, result FROM commands WHERE kind IN ('lightroom.import.photo', 'lightroom.import.snapshot')")
                .map { (String.fromDatabaseValue($0[0])!, Data.fromDatabaseValue($0[1])!, Data.fromDatabaseValue($0[2])!) }
        }
        let intents = rows.map { String(decoding: $0.1, as: UTF8.self) }
        #expect(intents.filter { $0.contains("\"baselinePin\":{") }.count == 3, "the online baseline and its two snapshots")
        #expect(intents.filter { $0.contains("\"baselinePinUnresolved\":true") }.count == 2, "the offline master and its copy")
        let results = rows.filter { $0.0 == "lightroom.import.photo" }.map { String(decoding: $0.2, as: UTF8.self) }
        #expect(results.filter { $0.contains("\"osRawIdentity\":\"\(Self.osBuild)\"") }.count == 1, "only the pinned photo's result")
        try await S20cVariantStoreTests.expectVerified(f.catalog)
    }

    @Test("A photo intent that names a pin over an unpinned recipe fails V-L21")
    func intentPinOverUnpinnedRecipe() async throws {
        let f = try await S23.started("f1-lr-disagree")
        defer { f.catalog.workspace.remove() }
        let store = f.catalog.store
        let summary = try #require(try await store.lightroomImportSummary(importID: f.importID))
        _ = try await store.commitLightroomWindow(LightroomImportWindow(
            importID: f.importID, jobID: f.jobID, generation: summary.generation, commandID: CommandID(), pass: .masters,
            photos: [try Self.onlinePhoto(f, intentPinOnly: true)], skipped: [], lastIDLocal: 151
        ))
        try await store.close()
        let verification = try S05.verify(f.catalog.paths)
        #expect(!verification.passed && verification.failed.contains("V-L21-lightroom-import-pins"), "failed: \(verification.failed)")
    }
}
