import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// Builders for the S05 store tests: a fresh v3 catalog with imported photos (through the S03
/// production registration path) and edit, undo/redo and checkpoint commands with real recipe
/// bytes. Hashes the verifier re-checks come from `/usr/bin/shasum` (this target may not
/// import CryptoKit, document 25).
enum S05 {
    static let pin = (providerID: "apple.cirawfilter", decoderVersion: "9")

    struct Catalog {
        let workspace: TestWorkspace
        let paths: CatalogPackagePaths
        let lease: TestLease
        let store: GRDBCatalogStore
        let photos: [ImportRegistration]

        var variants: [VariantID] { photos.map(\.variantID) }
    }

    /// A new catalog with `photos` imported photos (≤32).
    static func catalog(_ name: String, photos count: Int = 2) async throws -> Catalog {
        let workspace = try TestWorkspace(name)
        let (paths, lease) = try workspace.makePackage()
        let catalogID = CatalogID()
        let store = try await createCatalog(in: paths, lease: lease, id: catalogID)
        // The package manifest is PhotoFiles' job; the verifier's V02 layout needs it.
        try JSONSerialization.data(withJSONObject: ["catalogID": catalogID.description, "format": "app.truongroom.catalog", "layoutVersion": 1])
            .write(to: paths.manifestURL)
        let job = try await S03.startJob(store, workspace: workspace)
        let items = try await S03.discoverAndRun(store, job, paths: (0..<count).map { "s05/IMG_\($0).CR3" })
        var registrations: [ImportRegistration] = []
        for item in items {
            registrations.append(try S03.registration(item, job: job, workspace: workspace, captureTime: 1_750_000_000_000 + item.ordinal))
        }
        _ = try await store.commitImportResults(job: job.id, generation: 0, results: registrations.map { .imported($0) })
        try await store.completeImportJob(job: job.id, generation: 0)
        return Catalog(workspace: workspace, paths: paths, lease: lease, store: store, photos: registrations)
    }

    static func recipe(asset: AssetID, hundredths: Int, pinned: Bool = true) throws -> DevelopRecipe {
        let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero)
        let edited = base.with(exposure: try ExposureValue(hundredths: hundredths))
        return pinned ? edited.pinning(providerID: pin.providerID, decoderVersion: pin.decoderVersion) : edited
    }

    struct EditIntent: Encodable {
        let base: RevisionID
        let expectedGeneration: Int64
        let hundredths: Int
        let newRevision: RevisionID
        let variant: VariantID
    }

    /// An `edit.exposure` command on top of `base` at `generation`.
    static func edit(
        _ catalog: Catalog, photo: Int, base: RevisionID, generation: Int64, hundredths: Int,
        commandID: CommandID = CommandID(), newRevision: RevisionID = RevisionID(), gesture: GestureID? = nil,
        action: HistoryAction = .edit, recipeBytes: Data? = nil
    ) throws -> RevisionCommit {
        let registration = catalog.photos[photo]
        let bytes = try recipeBytes ?? RecipeEncoder.encode(recipe(asset: registration.assetID, hundredths: hundredths))
        let intent = try CanonicalJSON.encode(EditIntent(
            base: base, expectedGeneration: generation, hundredths: hundredths, newRevision: newRevision, variant: registration.variantID
        ))
        return RevisionCommit(
            commandID: commandID, kind: action == .recover ? EditCommandKind.recover : EditCommandKind.exposure, intent: intent,
            variantID: registration.variantID, baseRevisionID: base, expectedGeneration: try VariantGeneration(generation),
            newRevisionID: newRevision, historyEventID: HistoryEventID(), action: action,
            label: action == .recover ? HistoryLabels.recovered("Exposure") : "Exposure",
            recipe: bytes, recipeHash: try S03.sha256(bytes, workspace: catalog.workspace), completesGesture: gesture,
            provenance: CommandProvenance(osRawIdentity: "26A434")
        )
    }

    struct MoveIntent: Encodable {
        let direction: String
        let expectedGeneration: Int64
        let from: RevisionID
        let to: RevisionID
    }

    static func move(
        _ catalog: Catalog, photo: Int, _ direction: HeadMove.Direction, from: RevisionID, to: RevisionID, generation: Int64,
        commandID: CommandID = CommandID()
    ) throws -> HeadMove {
        HeadMove(
            commandID: commandID, direction: direction,
            intent: try CanonicalJSON.encode(MoveIntent(direction: direction.rawValue, expectedGeneration: generation, from: from, to: to)),
            variantID: catalog.photos[photo].variantID, from: from, to: to, expectedGeneration: try VariantGeneration(generation),
            historyEventID: HistoryEventID(), label: direction == .undo ? "Undo Exposure" : "Redo Exposure"
        )
    }

    /// Runs the independent verifier (python, read-only) on the catalog package.
    static func verify(_ paths: CatalogPackagePaths, extra: [String] = []) throws -> (passed: Bool, failed: [String], output: String) {
        let verifier = repositoryRoot.appending(path: "Tests/IndependentVerifier/verify_catalog.py").path(percentEncoded: false)
        let result = try runProcess("/usr/bin/python3", [verifier, "--package", paths.packageURL.path(percentEncoded: false), "--lock", "skip"] + extra)
        // A verifier that crashed prints a traceback, not a report: say so with its text (a bare JSON error hid it).
        guard let parsed = try? JSONSerialization.jsonObject(with: Data(result.output.utf8)) else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "verify_catalog.py printed no JSON report (exit \(result.status)): \(result.output.suffix(1500))")
        }
        let report = parsed as? [String: Any]
        let assertions = report?["assertions"] as? [[String: Any]] ?? []
        let failed = assertions.filter { $0["result"] as? String != "PASS" }.compactMap { $0["id"] as? String }
        return (report?["result"] as? String == "PASS", failed, result.output)
    }

    /// The verifier's failed assertions as compact JSON (batch B1-H: a test message names what failed, not the report's head).
    static func failedAssertions(_ output: String) -> String {
        guard let report = (try? JSONSerialization.jsonObject(with: Data(output.utf8))) as? [String: Any],
              let assertions = report["assertions"] as? [[String: Any]] else { return String(output.prefix(1500)) }
        let failed = assertions.filter { $0["result"] as? String != "PASS" }
        guard let data = try? JSONSerialization.data(withJSONObject: failed, options: [.sortedKeys]) else { return "\(failed)" }
        return String(String(decoding: data, as: UTF8.self).prefix(4000))
    }

    /// `count(*)` of a table (test-side SQL).
    static func count(_ store: GRDBCatalogStore, _ table: String, where condition: String = "1") async throws -> Int {
        try await store.pool.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM \(table) WHERE \(condition)") ?? -1 }
    }
}

/// Rehearsal integration: the current schema's facts for the migration and schema tests, so a
/// later migration does not edit every test (migrations are contiguous v1…vN since the merge).
extension CatalogSchema {
    /// Rehearsal: S19b-era spellings of S19c's `CurrentSchema` (TestSupport.swift), kept as aliases so
    /// there is one definition. `grdb_migrations` identifiers in text order, and the version record.
    static var currentIdentifiers: [String] { CurrentSchema.identifiers }
    static var currentVersions: [Int64] { CurrentSchema.versionRecord }
}

