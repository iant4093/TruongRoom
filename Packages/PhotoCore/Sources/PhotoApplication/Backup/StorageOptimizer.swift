import Foundation
import PhotoContracts
import PhotoDomain

/// Promoted-orphan GC (S05b brief section 5; document 30): mark R fresh in one writer access,
/// inventory `artifacts/`, plan with the 24 h grace (``StorageGCPlanner``), then re-check every
/// candidate under the writer and unlink it there, so no commit can come to reference a file
/// between the check and the unlink. Runs at writable open, after a successful backup and on
/// Catalog ▸ Optimize Catalog Storage…, **only when the edit committer is drained with no
/// failure outstanding** (the caller passes the in-memory hashes, or does not call).
///
/// Never swept: a registered row whose file is missing (reported as an integrity failure),
/// `staging/`, `recovery/` and unexpected entries (reported only).
public actor StorageOptimizer {
    let sweeper: any ArtifactSweeping
    let worker = BlockingWorker(label: "app.truongroom.storage")
    private var running = false

    public init(sweeper: any ArtifactSweeping) {
        self.sweeper = sweeper
    }

    public func optimize(
        store: any BackupCatalogStore, package: CatalogPackagePaths, active: Set<SHA256Digest>, now: Date = Date(),
        grace: TimeInterval = StorageGCPlanner.grace
    ) async throws -> StorageGCReport {
        guard !running else { throw PhotoError(.resourceUnavailable, safeDiagnostic: "storage cleanup is already running") }
        running = true
        defer { running = false }
        let mark = try await store.storageMark()
        let sweeper = self.sweeper
        let inventory = try await worker.run { try sweeper.promotedFiles(in: package) }
        let plan = StorageGCPlanner.plan(
            files: inventory.files, mark: StorageGCPlanner.Mark(registered: Set(mark.registered.keys), pinned: mark.pinned, active: active),
            now: now, grace: grace
        )
        var report = StorageGCReport(
            keptYoung: plan.keptYoung, keptPinned: plan.keptPinned, keptReferenced: plan.keptReferenced, keptActive: plan.keptActive,
            unexpected: inventory.unexpected, missing: plan.missing.count
        )
        guard !plan.candidates.isEmpty else { return report }
        let sizes = Dictionary(uniqueKeysWithValues: inventory.files.map { ($0.hash, $0.byteLength) })
        // Review F2: each file's age is re-checked right before its unlink, inside the writer
        // transaction that re-checked the rows; a file refreshed since the plan is kept.
        let cutoff = now.addingTimeInterval(-grace)
        let outcome = try await store.sweepUnreferenced(plan.candidates, active: active) { hash in
            try sweeper.removePromoted(hash, in: package, notModifiedSince: cutoff)
        }
        report.removed = outcome.removed.count
        report.bytes = outcome.removed.reduce(Int64(0)) { $0 + (sizes[$1] ?? 0) }
        report.keptOnRecheck = outcome.keptOnRecheck.count
        report.failures = outcome.failures
        return report
    }
}
