import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import PhotoParsers
import Testing
@testable import PhotoCatalog

/// ADR-144 F1 in the real catalog: a sidecar baseline pinned at import is committed with its registration — the pinned
/// recipe on the parentless revision, the pin in the command's intent and the OS RAW identity in its result (the
/// provenance an edit records) — and a retry replays it. The independent verifier's V-SC11 passes on it, on a pre-F1
/// (legacy, unpinned) baseline and on an unresolved one, and fails when the recipe and the intent disagree.
@Suite("ADR-144 F1: sidecar baseline pins in the catalog", .serialized)
struct F1SidecarPinStoreTests {
    /// Exposure +0.50 only (the verifier's independent XML oracle reads these retained bytes).
    static let sidecarBytes = Array((
        "<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"><rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\">"
        + "<rdf:Description rdf:about=\"\" xmlns:crs=\"http://ns.adobe.com/camera-raw-settings/1.0/\" crs:ProcessVersion=\"15.4\" "
        + "crs:Exposure2012=\"+0.50\"/></rdf:RDF></x:xmpmeta>"
    ).utf8)
    static let pin = ImportBaselinePin(providerID: "apple.cirawfilter", decoderVersion: "8")
    static let osBuild = "26A-F1-TEST"

    enum Shape { case pinned, legacy, unresolved, intentDisagrees }

    static func registration(_ item: PendingImportItem, job: S03.Job, workspace: TestWorkspace, shape: Shape) throws -> ImportRegistration {
        let base = try S03.registration(item, job: job, workspace: workspace)
        let sha = try SHA256Digest(bytes: ParserSHA256.digest(Self.sidecarBytes))
        let record = try S22bSidecarStoreTests.record(outcome: .fully, sha: sha, bytes: Self.sidecarBytes)
        var recipe = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: base.assetID), exposure: try ExposureValue(validating: 0.5))
        if shape == .pinned { recipe = recipe.pinning(providerID: Self.pin.providerID, decoderVersion: Self.pin.decoderVersion) }
        let bytes = try RecipeEncoder.encode(recipe)
        let intent = ImportRegistrationIntent(
            jobID: job.id, ordinal: item.ordinal, mode: job.intent.mode, sourceHash: base.sourceHash, locationKey: base.locationFacts.locationKey,
            sidecarHash: sha, baselinePin: shape == .pinned || shape == .intentDisagrees ? Self.pin : nil,
            baselinePinUnresolved: shape == .unresolved ? true : nil
        )
        var registration = ImportRegistration(
            ordinal: base.ordinal, commandID: base.commandID, intent: intent, intentBytes: try CanonicalJSON.encode(intent), assetID: base.assetID,
            variantID: base.variantID, revisionID: base.revisionID, historyEventID: base.historyEventID, locationID: base.locationID,
            locationRootID: base.locationRootID, locationRelativePath: base.locationRelativePath, locationFacts: base.locationFacts,
            sourceHash: base.sourceHash, sourceLocationKey: base.sourceLocationKey, metadata: base.metadata, metadataJSON: base.metadataJSON,
            recipe: bytes, recipeHash: try S03.sha256(bytes, workspace: workspace), transferDetail: base.transferDetail
        )
        registration.sidecarRead = record
        if intent.baselinePin != nil { registration.baselineProvenance = CommandProvenance(osRawIdentity: Self.osBuild) }
        return registration
    }

    @Test("Pinned at import: recipe, intent and result (OS identity) committed together; a retry replays; the verifier passes (V-SC11)")
    func pinnedRegistration() async throws {
        let (c, job, pending) = try await S19dImportOptionsStoreTests.catalogWithJob(
            "f1-pinned", paths: [("DCIM/IMG_1.CR3", .raw)]
        )
        defer { c.workspace.remove() }
        let registration = try Self.registration(pending[0], job: job, workspace: c.workspace, shape: .pinned)
        let first = try await c.store.commitImportResults(job: job.id, generation: 0, results: [.imported(registration)])
        #expect(first.first?.replayed == false && first.first?.result.osRawIdentity == Self.osBuild)
        let replay = try await c.store.commitImportResults(job: job.id, generation: 0, results: [.imported(registration)])
        #expect(replay.first?.replayed == true && replay.first?.result.osRawIdentity == Self.osBuild, "the recorded result replays with its provenance")
        let (recipe, result) = try await c.store.pool.read { db in
            (try Data.fetchOne(db, sql: "SELECT recipe FROM revisions WHERE parent_revision IS NULL"),
             try Data.fetchOne(db, sql: "SELECT result FROM commands WHERE kind = 'import.registerAsset'"))
        }
        #expect(recipe == registration.recipe)
        let resultBytes = try #require(result)
        let stored = try #require(try JSONSerialization.jsonObject(with: resultBytes) as? [String: Any])
        #expect(stored["osRawIdentity"] as? String == Self.osBuild)
        try await c.store.completeImportJob(job: job.id, generation: 0)
        try await S19dImportOptionsStoreTests.expectVerified(c)
    }

    @Test("A pre-F1 (legacy) unpinned sidecar baseline and an unresolved one pass; the result of an unpinned one has no OS identity")
    func legacyAndUnresolved() async throws {
        let (c, job, pending) = try await S19dImportOptionsStoreTests.catalogWithJob(
            "f1-legacy", paths: [("DCIM/IMG_1.CR3", .raw), ("DCIM/IMG_2.CR3", .raw)]
        )
        defer { c.workspace.remove() }
        let legacy = try Self.registration(pending[0], job: job, workspace: c.workspace, shape: .legacy)
        let unresolved = try Self.registration(pending[1], job: job, workspace: c.workspace, shape: .unresolved)
        let acks = try await c.store.commitImportResults(job: job.id, generation: 0, results: [.imported(legacy), .imported(unresolved)])
        #expect(acks.count == 2 && acks.allSatisfy { $0.result.osRawIdentity == nil })
        try await c.store.completeImportJob(job: job.id, generation: 0)
        try await S19dImportOptionsStoreTests.expectVerified(c)
    }

    @Test("An intent that names a pin over an unpinned recipe fails V-SC11 (never a silent pass)")
    func disagreementFails() async throws {
        let (c, job, pending) = try await S19dImportOptionsStoreTests.catalogWithJob("f1-disagree", paths: [("DCIM/IMG_1.CR3", .raw)])
        defer { c.workspace.remove() }
        let registration = try Self.registration(pending[0], job: job, workspace: c.workspace, shape: .intentDisagrees)
        _ = try await c.store.commitImportResults(job: job.id, generation: 0, results: [.imported(registration)])
        try await c.store.completeImportJob(job: job.id, generation: 0)
        try await c.store.close()
        let verification = try S05.verify(c.paths)
        #expect(!verification.passed && verification.failed.contains("V-SC11-sidecar-baseline-pin"),
                "failed: \(verification.failed)")
    }
}
