import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoApplication

/// The catalog side of the import-defaults step with some photos marked as "import-time state
/// from a Lightroom catalog import" (PhotoCatalog's `ImportDefaultsTargetQueries.lightroomState`
/// on the real store): they stay pending targets, flagged, and never count as untouched.
final class B1ILightroomStateCatalog: ImportDefaultsTargetReading, ImportDefaultsStepStore, @unchecked Sendable {
    let base: B1HImportDefaultsCatalog
    private let lock = NSLock()
    private var lightroom: Set<VariantID> = []

    init(_ base: B1HImportDefaultsCatalog) { self.base = base }

    func markImportedFromLightroom(_ photos: [VariantID]) { lock.withLock { lightroom.formUnion(photos) } }

    func importDefaultsPending(importedBy job: JobID) async throws -> ImportDefaultsPending {
        let pending = try await base.importDefaultsPending(importedBy: job)
        let flagged = lock.withLock { lightroom }.intersection(pending.variants).subtracting(pending.removed)
        // Every photo of these tests is still at its baseline, so each flagged one was counted as untouched.
        return ImportDefaultsPending(variants: pending.variants, untouchedCount: max(0, pending.untouchedCount - flagged.count),
                                     removed: pending.removed, importedFromLightroom: flagged)
    }

    func unfinishedImportDefaults() async throws -> [UnfinishedImportDefaults] { try await base.unfinishedImportDefaults() }
    func pendingImportDefaultsSteps() async throws -> [ImportDefaultsStepRequest] { try await base.pendingImportDefaultsSteps() }
    func recordImportDefaultsStep(job: JobID, parts: ImportDefaultsParts) async throws { try await base.recordImportDefaultsStep(job: job, parts: parts) }

    @discardableResult
    func settleImportDefaultsStep(job: JobID) async throws -> ImportDefaultsStepState? {
        // The base settles on its own untouched count; a job whose only pending photos are Lightroom's has nothing left to do.
        if let state = base.state(job), state != .pending { return state }
        if try await importDefaultsPending(importedBy: job).untouchedCount == 0, try await unfinishedImportDefaults().allSatisfy({ $0.importJob != job }) {
            return base.settleAsNothingLeft(job)
        }
        return try await base.settleImportDefaultsStep(job: job)
    }
}

extension B1HImportDefaultsCatalog {
    /// Settles a pending fact as the catalog does when nothing is left to do: `finished` when the job
    /// has an import-defaults item, else `notNeeded`.
    func settleAsNothingLeft(_ job: JobID) -> ImportDefaultsStepState {
        let reached = steps().contains { !$0.items.isEmpty }
        return forceState(job, reached ? .finished : .notNeeded)
    }
}

/// Batch B1-I, decided work B (ADR-083, ADR-072): a photo whose import-time develop state came from a
/// Lightroom catalog import never gets the lens or camera defaults on top of it. The durable fact of
/// a Lightroom import job is `notNeeded` (written by the catalog in the job's first transaction;
/// `S23bLightroomImportStoreTests`), so no step is started for it; should such a photo still be
/// among an import job's pending photos, the step records it `skipped` (`importedFromLightroom`)
/// and never changes it. At the command level, over the in-memory store of batch B1-H's tests.
@Suite("Batch B1-I application: the import-defaults step and Lightroom state", .serialized)
struct B1IImportDefaultsLightroomTests {
    typealias H = B1HImportDefaultsStepTests
    typealias Sync = S20aSyncServiceTests

    @Test("the reason token")
    func reason() {
        #expect(ImportDefaultsScope.importedFromLightroomReason == "importedFromLightroom")
        #expect(ImportDefaultsPending(variants: [], untouchedCount: 0).importedFromLightroom.isEmpty, "an older reader's value has none")
    }

    @MainActor
    @Test("a photo whose state is Lightroom's gets a skipped item (importedFromLightroom) and is never changed; the others get their defaults")
    func skippedWithItsReason() async throws {
        let store = FakeEditStore()
        let photos = Sync.photos(store, 3)
        let service = await Sync.ready(store)
        let importJob = JobID()
        let base = B1HImportDefaultsCatalog(store)
        base.add(importJob, photos)
        let catalog = B1ILightroomStateCatalog(base)
        catalog.markImportedFromLightroom([photos[1]])
        let job = H.job(service)

        let batch = try #require(await job.startImportDefaults(job: importJob, lens: false, reader: catalog))
        #expect(await S05EditServiceTests.waitUntil { !job.isRunning && service.pendingCount == 0 })
        #expect(store.items(of: batch).map(\.variantID) == photos, "every pending photo gets an item: the batch reaches its frozen count")
        #expect(store.items(of: batch).map(\.status) == [.applied, .skipped, .applied])
        #expect(store.allRecordedItems.filter { $0.status == .skipped }.map(\.reason) == [ImportDefaultsScope.importedFromLightroomReason])
        #expect(photos.map { store.exposure($0) } == [30, 0, 30], "Lightroom's state is never given the defaults on top")
        #expect(store.headLabel(photos[1]) != "Import Defaults")
        #expect(store.libraryLists.undo == [batch], "one Library undo entry")
    }

    @MainActor
    @Test("a job whose pending photos are all Lightroom's starts no batch and changes nothing; its fact is settled as not needed")
    func nothingToDo() async throws {
        let store = FakeEditStore()
        let photos = Sync.photos(store, 2)
        let service = await Sync.ready(store)
        let importJob = JobID()
        let base = B1HImportDefaultsCatalog(store)
        base.add(importJob, photos)
        let catalog = B1ILightroomStateCatalog(base)
        catalog.markImportedFromLightroom(photos)
        let job = H.job(service)

        #expect(await job.startImportDefaults(job: importJob, lens: false, reader: catalog) == nil)
        #expect(base.steps().isEmpty && photos.map { store.exposure($0) } == [0, 0])
        #expect(base.state(importJob) == .notNeeded)
        // At the next open nothing starts either.
        #expect(await job.resumeInterrupted(lens: false, reader: catalog) == nil)
        #expect(base.steps().isEmpty && photos.map { store.exposure($0) } == [0, 0])
    }
}
