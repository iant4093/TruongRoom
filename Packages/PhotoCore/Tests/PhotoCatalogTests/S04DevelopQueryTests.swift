import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// S04's only catalog access: the read-only Develop source query (brief section 9). It
/// returns the head revision's exact recipe bytes and hash, the asset's identity and
/// declared facts and the primary location's verified size/time, and writes nothing.
@Suite("S04 catalog: read-only Develop source query", .serialized)
struct S04DevelopQueryTests {
    @Test("developSource returns the registered facts and head recipe; unknown variants are nil; nothing is written")
    func developSource() async throws {
        let workspace = try TestWorkspace("s04-develop-query")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        let store = try await createCatalog(in: paths, lease: lease)
        let job = try await S03.startJob(store, workspace: workspace)
        let items = try await S03.discoverAndRun(store, job, paths: ["a/IMG_0001.CR3"])
        let registration = try S03.registration(items[0], job: job, workspace: workspace, byteLength: 12_345)
        _ = try await store.commitImportResults(job: job.id, generation: 0, results: [.imported(registration)])

        let query = try #require(store.developQuery)
        let countsBefore = try await store.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT (SELECT count(*) FROM commands) + (SELECT count(*) FROM revisions) + (SELECT count(*) FROM history_events)")
        }
        let record = try #require(try await query.developSource(for: registration.variantID))
        #expect(record.variantID == registration.variantID && record.assetID == registration.assetID)
        #expect(record.sourceHash == registration.sourceHash)
        #expect(record.rootID == registration.locationRootID && record.relativePath == "a/IMG_0001.CR3")
        #expect(record.orientation == 1 && record.declaredWidth == 6960 && record.declaredHeight == 4640)
        #expect(record.verifiedSize == 12_345 && record.verifiedModificationNanoseconds == 1)
        #expect(record.availability == .available)
        #expect(record.headRevisionID == registration.revisionID)
        #expect(record.headRecipe == registration.recipe && record.headRecipeHash == registration.recipeHash)
        #expect(record.model == "Canon EOS R7" && record.isTierACamera)
        // S05: the head is strictly decoded; every S03 head is the providerDefault baseline.
        #expect(record.recipe == DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: record.assetID), exposure: .zero))
        #expect(record.recipeFailure == nil && record.generation == .initial)
        #expect(try await query.developSource(for: VariantID()) == nil)

        let countsAfter = try await store.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT (SELECT count(*) FROM commands) + (SELECT count(*) FROM revisions) + (SELECT count(*) FROM history_events)")
        }
        #expect(countsBefore == countsAfter, "S04 reads only")

        // The grid descriptor now carries the identity of a rendered preview (D4-14).
        let descriptor = try #require(try await store.variantDescriptors(for: [registration.variantID]).first)
        #expect(descriptor.sourceHash == registration.sourceHash && descriptor.headRecipeHash == registration.recipeHash)
        try await store.close()
    }
}
