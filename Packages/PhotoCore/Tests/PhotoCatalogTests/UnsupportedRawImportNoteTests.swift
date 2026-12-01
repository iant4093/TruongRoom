import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// ADR-098 results item 8: a RAW Apple's RAW engine cannot decode is catalogued (Lightroom imports it with its
/// own decoder) as an Unsupported RAW. The imported item carries the note as its outcome code, and the import
/// report lists it with the items that were not imported; other imported items are not listed.
@Suite("Unsupported RAW import note (ADR-098 item 8)", .serialized)
struct UnsupportedRawImportNoteTests {
    @Test("An imported Unsupported RAW is catalogued, recorded with its note and listed in the report; the verifier passes")
    func importedWithNote() async throws {
        let workspace = try TestWorkspace("adr098-unsupported-raw")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage()
        let catalogID = CatalogID()
        let store = try await createCatalog(in: paths, lease: lease, id: catalogID)
        let job = try await S03.startJob(store, workspace: workspace)
        let items = try await S03.discoverAndRun(store, job, paths: ["a/IMG_0001.CR3", "tierc/HMNOTE1LTE.dng", "notes.txt"])
        let plain = try S03.registration(items[0], job: job, workspace: workspace)
        var unsupported = try S03.registration(items[1], job: job, workspace: workspace)
        unsupported.noteCode = .unsupportedRAW
        _ = try await store.commitImportResults(job: job.id, generation: 0, results: [
            .imported(plain), .imported(unsupported),
            .outcome(ImportItemOutcome(ordinal: 2, state: .unsupported, code: "unsupportedFormat", detail: "notAPhoto")),
        ])
        try await store.completeImportJob(job: job.id, generation: 0)

        let summary = try #require(try await store.importJobSummary(job: job.id))
        #expect(summary.counts[.imported] == 2 && summary.counts[.unsupported] == 1, "the Unsupported RAW is catalogued (imported)")
        let rows = try await store.importReportRows(job: job.id, limit: 100)
        #expect(rows.map(\.relativePath) == ["tierc/HMNOTE1LTE.dng", "notes.txt"], "the plain import is not listed")
        let noted = try #require(rows.first)
        #expect(noted.state == .imported && noted.outcomeCode == ImportNoteCode.unsupportedRAW.rawValue && noted.outcomeDetail == "referenced")
        let stored = try await store.pool.read { db in
            try Row.fetchAll(db, sql: "SELECT ordinal, state, outcome_code FROM import_items ORDER BY ordinal").map {
                "\($0["ordinal"] as Int64) \($0["state"] as String) \(($0["outcome_code"] as String?) ?? "NULL")"
            }
        }
        #expect(stored == ["0 imported NULL", "1 imported unsupportedRAW", "2 unsupported unsupportedFormat"])
        try await store.close()

        // The independent catalog verifier accepts an imported item with a note.
        try JSONSerialization.data(withJSONObject: ["catalogID": catalogID.description, "format": "app.truongroom.catalog", "layoutVersion": 1])
            .write(to: paths.manifestURL)
        let verifier = repositoryRoot.appending(path: "Tests/IndependentVerifier/verify_catalog.py").path(percentEncoded: false)
        let result = try runProcess("/usr/bin/python3", [verifier, "--package", paths.packageURL.path(percentEncoded: false), "--no-active-jobs", "--expect-assets", "2"])
        let report = try JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any]
        #expect(report?["result"] as? String == "PASS", "verifier: \(result.output.suffix(1500))")
    }
}
