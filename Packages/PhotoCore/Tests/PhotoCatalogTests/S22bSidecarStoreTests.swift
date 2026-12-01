import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import PhotoParsers
import Testing
@testable import PhotoCatalog

/// S22b store tests (S22 brief section 9; migration v12; A11–A13): a RAW's sidecar result is
/// committed with its registration in one transaction — the baseline recipe with the sidecar's
/// values, the history label "Imported settings from sidecar", flag/rating/label and keywords on
/// the same baseline revision, the `sidecar_reads` row and the retained bytes — and the report
/// (rows, summary, CSV) and the ADR-073 lens query read it back. Every scenario that writes ends
/// with the independent verifier. The real app is SidecarImportRealUseTests.
@Suite("S22b sidecar reads in the catalog", .serialized)
struct S22bSidecarStoreTests {
    static func record(
        outcome: SidecarOutcome, sha: SHA256Digest?, bytes: [UInt8]?, metadata: SidecarMetadataDecision = .none, reason: SidecarNotAppliedReason? = nil,
        lens: Bool = false, sidecarOrdinal: Int64? = nil, graphVersion: UInt32 = BaselineRecipe.graphVersion
    ) throws -> SidecarReadRecord {
        var report = SidecarReadReport(sidecarFileName: "IMG_1.xmp", outcome: outcome, tableVersion: "crs-fields/1 crs-map/1")
        report.sidecarSHA256 = sha
        report.sidecarSize = bytes.map { Int64($0.count) }
        report.processVersion = "15.4"
        report.reason = reason?.rawValue
        // A sidecar with lens settings applied its lens switch too (LensProfileEnable), in a graph-3 recipe.
        report.applied = outcome.appliesDevelopSettings ? ["Exposure2012"] + (lens ? ["LensProfileEnable"] : []) : []
        report.deferred = outcome == .partial ? ["WhiteBalance (S08)"] : []
        report.rating = metadata.metadata.map { $0.pick == .rejected ? -1 : $0.rating.stars }
        report.label = metadata.metadata?.colorLabel == .green ? "Approved" : nil
        report.labelSlot = metadata.metadata?.colorLabel == .green ? .green : nil
        report.lensSettings = lens
        var retained: RetainedSidecar?
        if let bytes, let sha {
            retained = RetainedSidecar(compressed: Data(try BoundedZlib.deflate(bytes)), decodedLength: bytes.count, sha256: sha)
        }
        return SidecarReadRecord(
            sidecarOrdinal: sidecarOrdinal, report: report, counts: SidecarCounts(report), metadata: metadata, retained: retained,
            recipeGraphVersion: lens ? DevelopRecipe.currentGraphVersion : graphVersion
        )
    }

    static let sidecarBytes = Array("<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"><!-- synthetic sidecar --></x:xmpmeta>".utf8)
    /// A12's sidecar (batch B1-H): the bytes state what its record says was applied — Exposure +0.50 and a lens-correction
    /// field — because the verifier's independent XML oracle (V-SC2, V-SC2b, V-SC6) reads the retained bytes.
    static let appliedSidecarBytes = Array((
        "<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"><rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\">"
        + "<rdf:Description rdf:about=\"\" xmlns:crs=\"http://ns.adobe.com/camera-raw-settings/1.0/\" crs:ProcessVersion=\"15.4\" "
        + "crs:Exposure2012=\"+0.50\" crs:LensProfileEnable=\"1\"/></rdf:RDF></x:xmpmeta>"
    ).utf8)

    /// A registration whose baseline recipe carries Exposure +0.50 (the sidecar's value) and, when the record says the
    /// sidecar had lens settings, the sidecar's lens switch (LensProfileEnable 1: enabled, no profile, nothing resolved),
    /// as an import keeps it since batch B1-H decision 2. Lease 12 2026-11-14: A12 had failed V-SC2b since the verifier
    /// was aligned to that decision on 2026-11-03 (dcef32e6), because this hand-built baseline left the switch out.
    static func sidecarRegistration(
        _ item: PendingImportItem, job: S03.Job, workspace: TestWorkspace, record: SidecarReadRecord
    ) throws -> ImportRegistration {
        var registration = try S03.registration(item, job: job, workspace: workspace)
        let baseline = BaselineRecipe(sourceAssetID: registration.assetID)
        let recipe = DevelopRecipe(
            sourceAssetID: baseline.sourceAssetID, providerConfig: baseline.providerConfig, exposure: try ExposureValue(validating: 0.5),
            graphVersion: record.report.lensSettings ? DevelopRecipe.currentGraphVersion : BaselineRecipe.graphVersion,
            lensProfile: record.report.lensSettings ? try LensProfileValues(enabled: true, profile: nil, resolved: nil) : .identity
        )
        let bytes = try RecipeEncoder.encode(recipe)
        let intent = ImportRegistrationIntent(
            jobID: job.id, ordinal: item.ordinal, mode: job.intent.mode, sourceHash: registration.sourceHash, locationKey: registration.locationFacts.locationKey,
            sidecarHash: record.report.sidecarSHA256
        )
        let fresh = ImportRegistration(
            ordinal: registration.ordinal, commandID: registration.commandID, intent: intent, intentBytes: try CanonicalJSON.encode(intent),
            assetID: registration.assetID, variantID: registration.variantID, revisionID: registration.revisionID,
            historyEventID: registration.historyEventID, locationID: registration.locationID, locationRootID: registration.locationRootID,
            locationRelativePath: registration.locationRelativePath, locationFacts: registration.locationFacts, sourceHash: registration.sourceHash,
            sourceLocationKey: registration.sourceLocationKey, metadata: registration.metadata, metadataJSON: registration.metadataJSON,
            recipe: record.report.outcome.appliesDevelopSettings ? bytes : registration.recipe,
            recipeHash: record.report.outcome.appliesDevelopSettings ? try S03.sha256(bytes, workspace: workspace) : registration.recipeHash,
            transferDetail: registration.transferDetail
        )
        registration = fresh
        registration.sidecarRead = record
        return registration
    }

    // MARK: Migration v12

    @Test("A new catalog is at the current schema with the sidecar tables (retained bytes in the one retained-interchange store); the sidecar store exists")
    func freshCatalog() async throws {
        let (c, _, _) = try await S19dImportOptionsStoreTests.catalogWithJob("s22b-fresh", paths: [("DCIM/IMG_1.CR3", .raw)])
        defer { c.workspace.remove() }
        // Batch B1-I: later migrations follow v12 (S23b v13 moves retained sidecars into `retained_interchange`).
        #expect(CurrentSchema.version >= V12SidecarReadSchema.version)
        #expect(c.store.sidecarStore != nil)
        // (Two expectations: `await` cannot be on the right of && — its operand is a synchronous autoclosure.)
        #expect(try await S05.count(c.store, "sidecar_reads") == 0)
        #expect(try await S05.count(c.store, "retained_interchange") == 0)
        let tables = try await c.store.pool.read { db in try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'") }
        #expect(!tables.contains("retained_sidecars"), "v13 dropped v12's table after moving its rows")
        try await c.store.close()
    }

    @Test("A v12 step that fails leaves schema 11 and no S22b table")
    func failedMigration() async throws {
        let workspace = try TestWorkspace("s22b-migrate-fail")
        defer { workspace.remove() }
        let (paths, _) = try workspace.makePackage("Fail")
        try loadFixture("v8-populated.sql", into: paths)
        let queue = try DatabaseQueue(path: paths.databaseURL.path(percentEncoded: false))
        struct InjectedFailure: Error {}
        let failing = CatalogSchema(migrations: [
            CatalogSchema.v1Migration(), CatalogSchema.v2Migration(), CatalogSchema.v3Migration(), CatalogSchema.v4Migration(),
            CatalogSchema.v5Migration(), CatalogSchema.v6Migration(), CatalogSchema.v7Migration(), CatalogSchema.v8Migration(),
            CatalogSchema.v9Migration(), CatalogSchema.v10Migration(), CatalogSchema.v11Migration(),
            CatalogSchema.v12Migration(failureInjection: { _ in throw InjectedFailure() }),
        ])
        #expect(throws: (any Error).self) { try failing.makeMigrator(bootstrap: nil).migrate(queue) }
        let state = try await queue.read { db -> (Int64, String) in
            (try Int64.fetchOne(db, sql: "SELECT schema_version FROM catalog_info") ?? -1, try SchemaSnapshot.render(db))
        }
        try queue.close()
        #expect(state.0 == 11 && !state.1.contains("sidecar_reads") && !state.1.contains("retained_sidecars"))
    }

    // MARK: Registration with a sidecar (A12)

    @Test("A12: the sidecar baseline, its label, flag/rating/label and keywords on one revision; the row and retained bytes; replay")
    func registrationWithSidecar() async throws {
        let (c, job, pending) = try await S19dImportOptionsStoreTests.catalogWithJob(
            "s22b-register", paths: [("DCIM/IMG_1.CR3", .raw), ("DCIM/IMG_1.xmp", .sidecar)]
        )
        defer { c.workspace.remove() }
        let sha = try SHA256Digest(bytes: ParserSHA256.digest(Self.appliedSidecarBytes))
        let marks = PhotoMetadata(pick: .unflagged, rating: try Rating(3), colorLabel: .green)
        let record = try Self.record(
            outcome: .partial, sha: sha, bytes: Self.appliedSidecarBytes,
            metadata: SidecarMetadataDecision(metadata: marks, keywordPaths: [["Places", "Europe", "France"], ["Animals", "Birds"]]), lens: true,
            sidecarOrdinal: pending[1].ordinal
        )
        let registration = try Self.sidecarRegistration(pending[0], job: job, workspace: c.workspace, record: record)
        let first = try await c.store.commitImportResults(job: job.id, generation: 0, results: [.imported(registration)])
        #expect(first.count == 1 && first[0].replayed == false)
        let replay = try await c.store.commitImportResults(job: job.id, generation: 0, results: [.imported(registration)])
        #expect(replay.first?.replayed == true, "a retry with the same command replays")
        #expect(try await S05.count(c.store, "sidecar_reads") == 1)
        #expect(try await S05.count(c.store, "retained_interchange", where: "source = 'xmpSidecar' AND role = 'sidecar' AND position = 0") == 1)
        #expect(try await S05.count(c.store, "retained_interchange") == 1, "one sidecar, one retained row")
        #expect(try await S05.count(c.store, "history_events", where: "action = 'import' AND label = 'Imported settings from sidecar'") == 1)
        #expect(try await S05.count(c.store, "revisions", where: "parent_revision IS NULL AND rating = 3 AND color_label = 'green' AND pick = 0") == 1)
        #expect(try await S05.count(c.store, "keywords") == 5, "Places, Europe, France, Animals, Birds")
        #expect(try await S05.count(c.store, "keywords", where: "parent_id IS NULL") == 2)
        let stored = try await c.store.pool.read { db in try Data.fetchOne(db, sql: "SELECT recipe FROM revisions WHERE parent_revision IS NULL") }
        #expect(stored == registration.recipe, "the baseline is the sidecar's recipe")

        let retained = try #require(try await c.store.retainedSidecar(variant: registration.variantID))
        #expect(retained.bytes == Data(Self.appliedSidecarBytes) && retained.sha256 == sha)
        let rows = try await c.store.sidecarReportRows(job: job.id, after: nil, limit: 10)
        #expect(rows.count == 1 && rows[0].row.fileName == "IMG_1.CR3" && rows[0].row.outcome == .partial && rows[0].row.counts.deferred == 1)
        #expect(rows[0].row.rating == 3 && rows[0].row.lensSettings && !rows[0].row.copyDiffers)
        let summary = try #require(try await c.store.sidecarSummary(job: job.id))
        #expect(summary.sidecarsFound == 1 && summary.count(.partial) == 1 && summary.photosWithLensSettings == 1)
        #expect(try await c.store.variantsWithSidecarLensSettings(among: [registration.variantID, VariantID()]) == [registration.variantID])

        // The copied (or re-hashed) companion: equal bytes → no mismatch; a different hash → reported.
        let key = S03.digest(seed: 4242)
        let intent = SidecarAttachmentIntent(jobID: job.id, ordinal: pending[1].ordinal, assetID: registration.assetID, kind: .xmp, sourceHash: sha, locationKey: key)
        let attachment = SidecarAttachment(
            ordinal: pending[1].ordinal, commandID: pending[1].commandID, intent: intent, intentBytes: try CanonicalJSON.encode(intent),
            sidecarID: SidecarID(), assetID: registration.assetID, kind: .xmp, rootID: job.source.rootID, relativePath: "DCIM/IMG_1.xmp",
            facts: SourceReadFacts(byteLength: Int64(Self.appliedSidecarBytes.count), modificationNanoseconds: 1, volumeUUID: "TEST-VOLUME", locationKey: key, contentHash: sha),
            sourceHash: sha, sourceLocationKey: key, transferDetail: "referenced"
        )
        _ = try await c.store.commitImportResults(job: job.id, generation: 0, results: [.attachedSidecar(attachment)])
        #expect(try await c.store.sidecarReportRows(job: job.id, after: nil, limit: 10).first?.row.copyDiffers == false)

        let csv = SidecarImportReportCSV.render(rows.map(\.row))
        #expect(csv.hasPrefix(SidecarImportReportCSV.header.joined(separator: ",") + "\r\n"))
        #expect(!csv.contains("DCIM/"), "file names only, never paths")
        try await c.store.completeImportJob(job: job.id, generation: 0)
        try await S19dImportOptionsStoreTests.expectVerified(c)
    }

    @Test("A not-applied sidecar: the neutral baseline labeled Import, no retained bytes, the reason stored; metadata kept when it is the photo's")
    func notApplied() async throws {
        let (c, job, pending) = try await S19dImportOptionsStoreTests.catalogWithJob("s22b-not-applied", paths: [("DCIM/IMG_2.CR3", .raw)])
        defer { c.workspace.remove() }
        let sha = try SHA256Digest(bytes: ParserSHA256.digest(Self.sidecarBytes))
        let record = try Self.record(
            outcome: .notApplied, sha: sha, bytes: Self.sidecarBytes, metadata: SidecarMetadataDecision(metadata: PhotoMetadata(pick: .rejected)),
            reason: .processVersionUnsupported
        )
        let registration = try Self.sidecarRegistration(pending[0], job: job, workspace: c.workspace, record: record)
        _ = try await c.store.commitImportResults(job: job.id, generation: 0, results: [.imported(registration)])
        #expect(try await S05.count(c.store, "history_events", where: "action = 'import' AND label = 'Import'") == 1)
        #expect(try await S05.count(c.store, "revisions", where: "parent_revision IS NULL AND pick = -1 AND rating = 0") == 1)
        #expect(try await S05.count(c.store, "sidecar_reads", where: "outcome = 'notApplied' AND reason = 'processVersionUnsupported'") == 1)
        let summary = try #require(try await c.store.sidecarSummary(job: job.id))
        #expect(summary.notAppliedByReason == ["processVersionUnsupported": 1])
        try await c.store.completeImportJob(job: job.id, generation: 0)
        try await S19dImportOptionsStoreTests.expectVerified(c)
    }

    @Test("Retained bytes that are not the bytes the report names roll the whole chunk back")
    func retainedMismatch() async throws {
        let (c, job, pending) = try await S19dImportOptionsStoreTests.catalogWithJob("s22b-mismatch", paths: [("DCIM/IMG_3.CR3", .raw)])
        defer { c.workspace.remove() }
        let wrong = try SHA256Digest(bytes: ParserSHA256.digest(Array("other".utf8)))
        var report = SidecarReadReport(sidecarFileName: "IMG_3.xmp", outcome: .metadataOnly, tableVersion: "t")
        report.sidecarSHA256 = wrong
        let retained = RetainedSidecar(compressed: Data(try BoundedZlib.deflate(Self.sidecarBytes)), decodedLength: Self.sidecarBytes.count, sha256: wrong)
        let record = SidecarReadRecord(sidecarOrdinal: nil, report: report, counts: SidecarCounts(), metadata: .none, retained: retained)
        let registration = try Self.sidecarRegistration(pending[0], job: job, workspace: c.workspace, record: record)
        await #expect(throws: PhotoError.self) {
            _ = try await c.store.commitImportResults(job: job.id, generation: 0, results: [.imported(registration)])
        }
        #expect(try await S05.count(c.store, "assets") == 0)
        #expect(try await S05.count(c.store, "sidecar_reads") == 0)
        try await c.store.close()
    }

    @Test("sidecar_reads and the retained sidecar bytes (retained_interchange) are append-only")
    func immutable() async throws {
        let (c, job, pending) = try await S19dImportOptionsStoreTests.catalogWithJob("s22b-immutable", paths: [("DCIM/IMG_4.CR3", .raw)])
        defer { c.workspace.remove() }
        let sha = try SHA256Digest(bytes: ParserSHA256.digest(Self.sidecarBytes))
        let registration = try Self.sidecarRegistration(
            pending[0], job: job, workspace: c.workspace, record: try Self.record(outcome: .fully, sha: sha, bytes: Self.sidecarBytes)
        )
        _ = try await c.store.commitImportResults(job: job.id, generation: 0, results: [.imported(registration)])
        for sql in ["UPDATE sidecar_reads SET rating = 5", "DELETE FROM sidecar_reads", "UPDATE retained_interchange SET decoded_length = 1", "DELETE FROM retained_interchange"] {
            await #expect(throws: (any Error).self, "\(sql)") { try await c.store.pool.write { db in try db.execute(sql: sql) } }
        }
        try await c.store.close()
    }
}
