import Foundation
import os
import Testing
import PhotoApplication
import PhotoContracts
import PhotoDomain

/// The background preview-build job (S07 brief section 3; ADR-044) with in-memory fakes: the import
/// scope walk builds the 1024 and 256 px previews of every head; existing previews are skipped
/// (idempotent); a relaunch resumes the walk with no duplicate write; the quota stops the job
/// ("Preview cache full (N of M)") without writing; cancel is terminal and its in-flight result is
/// discarded; Pause is persisted and is not a cancel; unsupported originals are skipped, never
/// retried; held work waits for the scheduler.
@Suite("S07 background preview building (fakes)", .serialized)
struct S07PreviewBuildTests {
    final class Harness: @unchecked Sendable {
        let gates: Gates
        let files: MemoryFileSystem
        let memory: MemoryPreviewStore
        let renderer: FakePreviewRenderer
        let sessions: CatalogSessionController
        let resolver: SourceRootResolver
        let coordinator: PreviewBuildCoordinator
        let sourceRoot: SourceRootID
        let policy: S07Policy?
        let progress = ProgressLog()

        init(sharing previous: Harness? = nil, scheduler: S07Policy? = nil) {
            gates = previous?.gates ?? Gates()
            files = previous?.files ?? MemoryFileSystem()
            memory = previous?.memory ?? MemoryPreviewStore()
            renderer = previous?.renderer ?? FakePreviewRenderer(gates: gates)
            sourceRoot = previous?.sourceRoot ?? SourceRootID()
            policy = scheduler
            sessions = CatalogSessionController(packageAccess: FakePackageAccess(log: CallLog()), storeFactory: PreviewStoreFactory(memory: memory))
            resolver = SourceRootResolver(sessions: sessions, sourceAccess: FakeSourceAccess())
            coordinator = PreviewBuildCoordinator(
                sessions: sessions, resolver: resolver,
                services: PreviewBuildCoordinator.Services(renderer: renderer, fileAccess: files, digester: FakeDigester(),
                                                           scheduler: scheduler?.scheduler, enabled: true)
            )
        }

        func open() async throws {
            _ = try await sessions.createCatalog(at: URL(fileURLWithPath: "/fake/S07.trcat", isDirectory: true))
            await resolver.register(rootID: sourceRoot, url: URL(fileURLWithPath: "/src", isDirectory: true))
            let stream = await coordinator.events()
            let log = progress
            Task { for await event in stream { log.append(event) } }
        }

        /// `count` imported photos of one import job (head recipes at EV 0).
        func importPhotos(_ count: Int, importJob: JobID = JobID(), open: Bool = false) throws -> (JobID, [VariantID]) {
            var variants: [VariantID] = []
            for index in 0..<count {
                let data = Data("raw-\(index)-\(importJob)".utf8)
                files.put("/src/IMG_\(index)_\(importJob.description.prefix(4)).CR3", data)
                let asset = AssetID()
                let variant = VariantID()
                let recipe = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero)
                let bytes = try recipe.encoded()
                let record = DevelopSourceRecord(
                    variantID: variant, assetID: asset, sourceHash: FakeDigester.digest(data), rootID: sourceRoot,
                    relativePath: "IMG_\(index)_\(importJob.description.prefix(4)).CR3", orientation: 1, declaredWidth: 6960,
                    declaredHeight: 4640, verifiedSize: Int64(data.count), verifiedModificationNanoseconds: 1, availability: .available,
                    headRevisionID: RevisionID(), headRecipe: bytes, headRecipeHash: FakeDigester.digest(bytes), make: "Canon",
                    model: "Canon EOS R7", recipe: recipe
                )
                memory.state.withLock { $0.records[variant] = record }
                variants.append(variant)
            }
            let registered = variants
            memory.state.withLock { $0.imports[importJob] = (registered, open) }
            return (importJob, registered)
        }

        func waitFor(_ phase: PreviewBuildProgress.Phase, job: JobID? = nil, timeout: TimeInterval = 10) async -> PreviewBuildProgress? {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                let current = await coordinator.currentProgress
                if current.phase == phase, job == nil || current.jobID == job { return current }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return nil
        }
    }

    final class ProgressLog: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [PreviewBuildEvent] = []
        func append(_ event: PreviewBuildEvent) { lock.withLock { events.append(event) } }
        var items: [PreviewItemOutcome] {
            lock.withLock { events.compactMap { if case .item(_, _, let outcome, _, _) = $0 { return outcome } else { return nil } } }
        }
        var totals: [Int] {
            lock.withLock { events.compactMap { if case .progress(let value) = $0, value.phase == .building { return value.total } else { return nil } } }
        }
        var built: Set<VariantID> {
            lock.withLock { events.reduce(into: Set<VariantID>()) { if case .built(let ids) = $1 { $0.formUnion(ids) } } }
        }
    }

    @Test("An import's committed chunk builds 1024 and 256 px previews of every head; the job completes; progress counts")
    func importScopeBuilds() async throws {
        let h = Harness()
        try await h.open()
        let (job, variants) = try h.importPhotos(5)
        await h.coordinator.importCommitted(job)
        let done = await h.waitFor(.completed)
        #expect(done?.done == 5 && done?.total == 5 && done?.built == 5)
        #expect(h.renderer.fileCount == 10, "two sizes per photo (ADR-044: 1024 and 256 only)")
        let summary = try #require(try await h.memory.previewBuildJob(forImport: job))
        #expect(summary.state == .completed && summary.intent.longEdges == [1024, 256])
        try await Task.sleep(for: .milliseconds(50))
        #expect(h.progress.built == Set(variants))
    }

    @Test("The total follows an import that is still committing chunks (the footer never stays at the first chunk's size)")
    func totalFollowsTheImport() async throws {
        let h = Harness()
        try await h.open()
        let (job, first) = try h.importPhotos(2, open: true)
        h.gates.arm("decode")
        await h.coordinator.importCommitted(job)
        #expect(h.gates.waitUntilReached("decode"))
        #expect(await h.coordinator.currentProgress.total == 2)
        // The import commits three more photos while the first item is being built.
        let more = try h.importPhotos(3).1
        h.memory.state.withLock { $0.imports[job] = (first + more, false) }
        await h.coordinator.importCommitted(job)
        h.gates.release("decode")
        let done = await h.waitFor(.completed)
        #expect(done?.total == 5 && done?.done == 5)
        try await Task.sleep(for: .milliseconds(50))
        let totals = h.progress.totals
        #expect(totals.contains(5) && totals.last == 5, "the footer was told the new total while building: \(totals)")
    }

    @Test("Existing previews are skipped without a decode (idempotent: the same heads asked for again build nothing)")
    func idempotent() async throws {
        let h = Harness()
        try await h.open()
        let (job, _) = try h.importPhotos(3)
        await h.coordinator.importCommitted(job)
        _ = await h.waitFor(.completed)
        let decodes = h.renderer.decodes
        // A selection over the same photos: everything exists.
        let all = h.memory.state.withLock { Array($0.records.keys) }
        let selection = try await h.coordinator.buildPreviews(for: all)
        let done = await h.waitFor(.completed, job: selection)
        #expect(done?.done == 3 && done?.built == 0)
        #expect(h.renderer.decodes == decodes, "no second decode")
        #expect(h.renderer.maxWritesPerKey == 1)
    }

    @Test("A relaunch resumes the walk: no duplicate writes, no lost intent (crash resume)")
    func crashResume() async throws {
        let h = Harness()
        try await h.open()
        let (job, _) = try h.importPhotos(6)
        h.gates.arm("write")
        await h.coordinator.importCommitted(job)
        #expect(h.gates.waitUntilReached("write"))
        // "Crash": a new process over the same catalog and cache; the old one never writes again.
        let relaunch = Harness(sharing: h)
        try await relaunch.open()
        await relaunch.coordinator.reconcileAfterOpen()
        let done = await relaunch.waitFor(.completed)
        #expect(done?.total == 6)
        h.gates.release("write")
        try await Task.sleep(for: .milliseconds(100))
        #expect(h.renderer.fileCount == 12 && h.renderer.maxWritesPerKey == 1, "file count = distinct keys")
    }

    @Test("The quota stops the job (\"Preview cache full (N of M)\"); nothing more is written; Retry resumes")
    func quotaStop() async throws {
        let h = Harness()
        try await h.open()
        h.renderer.state.withLock { $0.fullAfterFiles = 4 }
        let (job, _) = try h.importPhotos(5)
        await h.coordinator.importCommitted(job)
        let full = await h.waitFor(.cacheFull)
        #expect(full?.done == 2 && full?.total == 5)
        #expect(full?.text == "Preview cache full (2 of 5)")
        let summary = try #require(try await h.memory.previewBuildJob(forImport: job))
        #expect(summary.state == .failed && summary.errorCode == PreviewBuildLimits.cacheFullCode)
        #expect(h.renderer.fileCount == 4)
        h.renderer.state.withLock { $0.fullAfterFiles = nil }
        try await h.coordinator.retry()
        let done = await h.waitFor(.completed)
        #expect(done != nil && h.renderer.fileCount == 10 && h.renderer.maxWritesPerKey == 1)
    }

    @Test("Cancel is terminal: the in-flight result is discarded, the generation moved, and the import never resurrects it")
    func cancelIsTerminal() async throws {
        let h = Harness()
        try await h.open()
        let (job, _) = try h.importPhotos(4, open: true)
        h.gates.arm("write")
        await h.coordinator.importCommitted(job)
        #expect(h.gates.waitUntilReached("write"))
        let before = try #require(try await h.memory.previewBuildJob(forImport: job))
        let started = Date()
        try await h.coordinator.cancel()
        #expect(Date().timeIntervalSince(started) < 0.25, "acknowledged at once (< 250 ms)")
        h.gates.release("write")
        let cancelled = await h.waitFor(.cancelled)
        #expect(cancelled != nil)
        let after = try #require(try await h.memory.previewBuildJob(forImport: job))
        #expect(after.state == .cancelled && after.generation == before.generation + 1)
        // The released write runs on its own task: wait for it to see the cancel (bounded).
        let deadline = Date().addingTimeInterval(5)
        while h.renderer.state.withLock({ $0.discarded }) == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(h.renderer.fileCount == 0 && h.renderer.state.withLock { $0.discarded } == 1, "no result after the cancel")
        await h.coordinator.importCommitted(job)
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await h.memory.previewBuildJob(forImport: job)?.state == .cancelled, "never resurrected (docs/17:33)")
    }

    @Test("Pause is persisted and is not a cancel: the job keeps its state; Resume finishes it")
    func pauseIsNotCancel() async throws {
        let h = Harness()
        try await h.open()
        let (job, _) = try h.importPhotos(4)
        h.gates.arm("decode")
        await h.coordinator.importCommitted(job)
        #expect(h.gates.waitUntilReached("decode"))
        try await h.coordinator.pause()
        h.gates.release("decode")
        let paused = await h.waitFor(.paused)
        #expect(paused != nil)
        let summary = try #require(try await h.memory.previewBuildJob(forImport: job))
        #expect(summary.userPaused && summary.state != .cancelled)
        try await h.coordinator.resume()
        let done = await h.waitFor(.completed)
        #expect(done?.done == 4 && h.renderer.maxWritesPerKey == 1)
    }

    @Test("Unsupported (Tier C) and changed originals are skipped with an outcome, never retried")
    func skippedOutcomes() async throws {
        let h = Harness()
        try await h.open()
        let (job, variants) = try h.importPhotos(3)
        let records = h.memory.state.withLock { state in variants.compactMap { state.records[$0] } }
        h.renderer.state.withLock { $0.unsupported.insert(records[0].sourceHash!) }
        h.files.put("/src/" + records[1].relativePath, Data("changed".utf8))
        await h.coordinator.importCommitted(job)
        let done = await h.waitFor(.completed)
        #expect(done?.done == 3 && done?.skipped == 2 && done?.built == 1)
        try await Task.sleep(for: .milliseconds(50))
        #expect(h.progress.items.filter { $0 == .unsupported }.count == 1 && h.progress.items.filter { $0 == .unavailable }.count == 1)
        #expect(h.renderer.state.withLock { $0.inspections } == 2, "the changed original is never inspected or decoded")
    }

    @Test("While the scheduler holds bulk work (an edit gesture), the item waits between stages and shows why")
    func waitsWhileHeld() async throws {
        let policy = S07Policy()
        let h = Harness(scheduler: policy)
        try await h.open()
        let (job, _) = try h.importPhotos(2)
        policy.scheduler.setGestureActive(true)
        await h.coordinator.importCommitted(job)
        let waiting = await h.waitFor(.waiting)
        #expect(waiting?.waitReason == "editing" && h.renderer.decodes == 0)
        policy.scheduler.setGestureActive(false)
        policy.clock.advance(1.1)
        let done = await h.waitFor(.completed)
        #expect(done?.built == 2)
    }

    @Test("A clean close leaves unfinished jobs interrupted; the next open resumes them on its own")
    func closeAndReopen() async throws {
        let h = Harness()
        try await h.open()
        let (job, _) = try h.importPhotos(3)
        h.gates.arm("decode")
        await h.coordinator.importCommitted(job)
        #expect(h.gates.waitUntilReached("decode"))
        let stopping = Task { await h.coordinator.stopForClose() }
        try await Task.sleep(for: .milliseconds(50))
        h.gates.release("decode")
        await stopping.value
        #expect(try await h.memory.previewBuildJob(forImport: job)?.state == .interrupted)
        await h.coordinator.reconcileAfterOpen()
        let done = await h.waitFor(.completed)
        #expect(done?.total == 3 && h.renderer.fileCount == 6)
    }
}
