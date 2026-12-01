import CoreImage
import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging

/// S07 imaging units (brief section 7): the heavy lane delegates its choice to the injected
/// `HeavyAdmissionPolicy` (admit, drop, wait and re-evaluate on wake), keeps one job at a time,
/// passes the descriptor (class from the priority, promote/demote included) and turns
/// `isCancelled` on when the policy asks the job to yield; the preview cache's awaited write never
/// drops, and its quota stop never evicts a leased preview or one created since the job started.
/// The real `WorkScheduler` is PhotoApplicationTests' (this target may not import it); the
/// DurabilityHost's `schedule-mix` runs both together on real photos.
@Suite("S07 imaging: policy-driven heavy lane, awaited preview writes, quota stop", .serialized)
struct S07LaneAndCacheTests {
    /// A scriptable policy: a decision closure over the queue, recording every call.
    final class RecordingPolicy: HeavyAdmissionPolicy, @unchecked Sendable {
        private let lock = NSLock()
        var decide: ([QueuedHeavyJob]) -> AdmissionDecision
        private(set) var granted: [(id: UInt64, jobClass: JobClass)] = []
        private(set) var removed: [(id: UInt64, reason: String)] = []
        private(set) var enqueuedClasses: [JobClass] = []
        private(set) var running = 0
        private(set) var maxRunning = 0
        var yieldRequested = false
        private var wake: (@Sendable () -> Void)?

        init(decide: @escaping ([QueuedHeavyJob]) -> AdmissionDecision) {
            self.decide = decide
        }

        func setDecide(_ value: @escaping ([QueuedHeavyJob]) -> AdmissionDecision) {
            lock.withLock { decide = value }
        }

        func wakeLane() { lock.withLock { wake }?() }

        func currentContext() -> AdmissionContext { AdmissionContext(footprintBytes: 0, pressure: .normal, now: MetalRenderContext.now()) }
        func refine(_ descriptor: HeavyJobDescriptor) -> HeavyJobDescriptor { descriptor }
        func select(_ queued: [QueuedHeavyJob], running: ResourceGrant?, context: AdmissionContext) -> AdmissionDecision {
            lock.withLock { decide }(queued)
        }
        func grant(_ job: QueuedHeavyJob, reason: AdmissionReason, context: AdmissionContext) -> ResourceGrant {
            lock.withLock {
                granted.append((job.id, job.descriptor.jobClass))
                running += 1
                maxRunning = max(maxRunning, running)
            }
            return ResourceGrant(jobID: job.id, descriptor: job.descriptor, reason: reason, enqueuedAt: job.enqueuedAt, grantedAt: context.now,
                                 footprintAtGrant: 0)
        }
        func complete(_ grant: ResourceGrant, outcome: HeavyJobOutcome, now: TimeInterval) { lock.withLock { running -= 1 } }
        func enqueued(_ job: QueuedHeavyJob) { lock.withLock { enqueuedClasses.append(job.descriptor.jobClass) } }
        private(set) var classChanges: [(id: UInt64, from: JobClass, to: JobClass)] = []
        func reclassified(_ job: QueuedHeavyJob, from previous: JobClass, now: TimeInterval) {
            lock.withLock { classChanges.append((job.id, previous, job.descriptor.jobClass)) }
        }
        var changes: [(id: UInt64, from: JobClass, to: JobClass)] { lock.withLock { classChanges } }
        func removedBeforeStart(_ job: QueuedHeavyJob, reason: String, now: TimeInterval) { lock.withLock { removed.append((job.id, reason)) } }
        func shouldYield(_ grant: ResourceGrant) -> Bool { lock.withLock { yieldRequested } }
        func attachLane(wake: @escaping @Sendable () -> Void) { lock.withLock { self.wake = wake } }

        var grantedClasses: [JobClass] { lock.withLock { granted.map(\.jobClass) } }
        var removedReasons: [String] { lock.withLock { removed.map(\.reason) } }
        var peak: Int { lock.withLock { maxRunning } }
    }

    /// The S04 rule as a policy (min rank, then FIFO).
    static func priorityOrder(_ queued: [QueuedHeavyJob]) -> AdmissionDecision {
        let head = queued.min { ($0.descriptor.jobClass.heavyRank, $0.id) < ($1.descriptor.jobClass.heavyRank, $1.id) }!
        return .admit(id: head.id, reason: .priority)
    }

    @Test("The lane asks the policy at each admission point; one job at a time; descriptor classes follow the priority")
    func laneDelegates() async throws {
        let policy = RecordingPolicy(decide: Self.priorityOrder)
        let lane = HeavyLane(name: "test.s07.lane", policy: policy)
        defer { lane.stop() }
        let order = Protected<[String]>([])
        let release = DispatchSemaphore(value: 0)
        let blocker = Task { try await lane.run(priority: 0) { _ in release.wait(); order.withLock { $0.append("blocker") } } }
        try await Task.sleep(for: .milliseconds(50))
        let bulk = Task {
            try await lane.run(priority: DecodePriority.previewBuild.rawValue,
                               descriptor: HeavyJobDescriptor(jobClass: .bulkPreviewBuild, kind: .previewDecode, estimate: .negligible,
                                                              noninterruptible: true)) { _ in order.withLock { $0.append("bulk") } }
        }
        let export = Task { try await lane.run(priority: DecodePriority.export.rawValue) { _ in order.withLock { $0.append("export") } } }
        let fit = Task { try await lane.run(priority: DecodePriority.activeFit.rawValue) { _ in order.withLock { $0.append("fit") } } }
        try await Task.sleep(for: .milliseconds(50))
        release.signal()
        _ = try await (blocker.value, bulk.value, export.value, fit.value)
        #expect(order.withLock { $0 } == ["blocker", "fit", "export", "bulk"])
        #expect(policy.peak == 1, "never two heavy leases")
        #expect(policy.grantedClasses == [.activeFit, .activeFit, .userExport, .bulkPreviewBuild])
    }

    @Test("wait: nothing runs until the policy changes its mind and wakes the lane; drop: the caller receives cancelled")
    func waitAndDrop() async throws {
        let policy = RecordingPolicy(decide: { _ in .wait(reason: .paused, headID: nil) })
        let lane = HeavyLane(name: "test.s07.wait", policy: policy)
        defer { lane.stop() }
        let ran = Protected(false)
        let job = Task { try await lane.run(priority: DecodePriority.previewBuild.rawValue) { _ in ran.withLock { $0 = true } } }
        try await Task.sleep(for: .milliseconds(400))
        #expect(!ran.withLock { $0 }, "held while the policy says wait (re-evaluated every 250 ms)")
        policy.setDecide(Self.priorityOrder)
        policy.wakeLane()
        try await job.value
        #expect(ran.withLock { $0 })

        policy.setDecide { queued in .drop(id: queued[0].id, reason: .pressure) }
        let dropped = Task { try await lane.run(priority: DecodePriority.prefetch.rawValue) { _ in 1 } }
        let error = await #expect(throws: PhotoError.self) { try await dropped.value }
        #expect(error?.code == .cancelled && policy.removedReasons.contains("pressure"))
    }

    @Test("isCancelled turns true when the policy asks a running job to yield (critical pressure on bulk work)")
    func yieldRequest() async throws {
        let policy = RecordingPolicy(decide: Self.priorityOrder)
        let lane = HeavyLane(name: "test.s07.yield", policy: policy)
        defer { lane.stop() }
        let observed = try await lane.run(priority: DecodePriority.previewBuild.rawValue) { isCancelled -> (Bool, Bool) in
            let before = isCancelled()
            policy.yieldRequested = true
            return (before, isCancelled())
        }
        #expect(observed.0 == false && observed.1 == true)
    }

    @Test("Promotion moves a queued job's class with its priority (an active request for a prefetch's surface)")
    func promotionUpdatesClass() async throws {
        let policy = RecordingPolicy(decide: Self.priorityOrder)
        let lane = HeavyLane(name: "test.s07.promote", policy: policy)
        defer { lane.stop() }
        let release = DispatchSemaphore(value: 0)
        let blocker = Task { try await lane.run(priority: 0) { _ in release.wait() } }
        try await Task.sleep(for: .milliseconds(50))
        let ticket = LaneTicket()
        let prefetch = Task { try await lane.run(priority: DecodePriority.prefetch.rawValue, ticket: ticket) { _ in 1 } }
        try await Task.sleep(for: .milliseconds(30))
        lane.promote(ticket, to: DecodePriority.activeFit.rawValue)
        release.signal()
        _ = try await (blocker.value, prefetch.value)
        #expect(policy.grantedClasses == [.activeFit, .activeFit], "the promoted job ran as an active fit")
        #expect(policy.changes.map(\.from) == [.nearbyPrefetch] && policy.changes.map(\.to) == [.activeFit], "the policy was told")
    }

    @Test("Review F1: demote and promote tell the policy the new class of the queued job; a change that keeps the class tells nothing")
    func classChangesReachThePolicy() async throws {
        let policy = RecordingPolicy(decide: Self.priorityOrder)
        let lane = HeavyLane(name: "test.s07.reclass", policy: policy)
        defer { lane.stop() }
        let release = DispatchSemaphore(value: 0)
        let blocker = Task { try await lane.run(priority: 0) { _ in release.wait() } }
        try await Task.sleep(for: .milliseconds(50))
        let ticket = LaneTicket()
        let order = Protected<[String]>([])
        let abandoned = Task { try await lane.run(priority: DecodePriority.activeFit.rawValue, ticket: ticket) { _ in order.withLock { $0.append("abandoned") } } }
        try await Task.sleep(for: .milliseconds(30))
        lane.demote(ticket, to: DecodePriority.prefetch.rawValue)
        lane.demote(ticket, to: DecodePriority.prefetch.rawValue)       // already a prefetch: nothing to tell
        lane.promote(ticket, to: DecodePriority.prefetch.rawValue)      // not a raise: nothing to tell
        let export = Task { try await lane.run(priority: DecodePriority.export.rawValue) { _ in order.withLock { $0.append("export") } } }
        try await Task.sleep(for: .milliseconds(30))
        #expect(policy.changes.count == 1 && policy.changes.first?.from == .activeFit && policy.changes.first?.to == .nearbyPrefetch)
        release.signal()
        _ = try await (blocker.value, abandoned.value, export.value)
        #expect(order.withLock { $0 } == ["export", "abandoned"], "the demoted decode runs after the export")
        #expect(policy.grantedClasses == [.activeFit, .userExport, .nearbyPrefetch])
    }

    // MARK: Preview cache (S07 brief section 3)

    static func folder() throws -> URL {
        let folder = repositoryRoot.appending(path: "TestWork/S07/package-tests/disk-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// One write item (the encode closure is `@Sendable`; a closure literal inside a tuple is not inferred so).
    static func item(_ key: RenderedPreviewKey, _ encode: @escaping @Sendable () -> Data?) -> (key: RenderedPreviewKey, encode: @Sendable () -> Data?) {
        (key, encode)
    }

    static func key(_ n: UInt8, catalog: CatalogID, edge: Int = 1024) -> RenderedPreviewKey {
        RenderedPreviewKey(catalogID: catalog, sourceHash: TestDigester().sha256(of: Data([n])), recipeHash: TestDigester().sha256(of: Data([n, 7])),
                           osRawIdentity: "27A1", providerID: "apple.cirawfilter", adapterPolicyVersion: 1, graphVersion: 1, kernelVersion: 1, longEdge: edge)
    }

    @Test("An awaited write waits for the busy writer instead of dropping it (one pending write); opportunistic writes still drop")
    func awaitedWriteNeverDrops() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let catalog = CatalogID()
        let cache = RenderedPreviewDiskCache(root: folder, digester: TestDigester())
        let gate = DispatchSemaphore(value: 0)
        let slow: @Sendable () -> Data? = { gate.wait(); return Data(repeating: 1, count: 100) }
        #expect(cache.writeBatch([(Self.key(1, catalog: catalog), slow)], retaining: nil), "the opportunistic writer is busy now")
        let awaited = Task {
            await cache.writeBatchAwaiting([Self.item(Self.key(2, catalog: catalog)) { Data(repeating: 2, count: 200) }], retaining: nil,
                                           protectCreatedSince: Date(), isCurrent: { true })
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(!cache.write(Data([3]), for: Self.key(3, catalog: catalog)), "an opportunistic write while busy is dropped")
        gate.signal()
        let outcome = await awaited.value
        #expect(outcome == .written([200]))
        cache.drain()
        #expect(cache.contains(Self.key(1, catalog: catalog)) && cache.contains(Self.key(2, catalog: catalog)))
        #expect(cache.droppedWrites == 1 && cache.awaitedWriteCount == 1 && cache.pendingWriteCount == 0)
    }

    @Test("isCurrent false before a file → nothing more is written (no result after a cancel)")
    func discardedWhenNotCurrent() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let catalog = CatalogID()
        let cache = RenderedPreviewDiskCache(root: folder, digester: TestDigester())
        let outcome = await cache.writeBatchAwaiting([Self.item(Self.key(1, catalog: catalog)) { Data([1]) }], retaining: nil,
                                                     protectCreatedSince: Date(), isCurrent: { false })
        #expect(outcome == .discarded && !cache.contains(Self.key(1, catalog: catalog)))
    }

    @Test("Quota: the builder evicts only older unleased previews; when only its own (or leased) ones remain it stops: cacheFull, nothing written or evicted")
    func quotaStopWithoutSelfEviction() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let catalog = CatalogID()
        let cache = RenderedPreviewDiskCache(root: folder, quotaBytes: 10_000, digester: TestDigester())
        // An older preview (created before the job) may be evicted for the job.
        #expect(cache.write(Data(repeating: 9, count: 3000), for: Self.key(9, catalog: catalog)))
        cache.drain()
        try await Task.sleep(for: .milliseconds(20))
        let jobStart = Date()
        func put(_ n: UInt8) async -> PreviewWriteOutcome {
            await cache.writeBatchAwaiting([Self.item(Self.key(n, catalog: catalog)) { Data(repeating: n, count: 3000) }], retaining: nil,
                                           protectCreatedSince: jobStart, isCurrent: { true })
        }
        #expect(await put(1) == .written([3000]))
        #expect(await put(2) == .written([3000]))
        #expect(await put(3) == .written([3000]), "the older preview 9 is evicted to make room")
        #expect(!cache.contains(Self.key(9, catalog: catalog)))
        let before = cache.currentBytes()
        let full = await put(4)
        guard case .cacheFull(let bytes, let quota, let needed) = full else {
            Issue.record("expected cacheFull, got \(full)")
            return
        }
        #expect(bytes == before && quota == 10_000 && needed == 3000)
        #expect(cache.currentBytes() == before, "nothing evicted")
        for n in UInt8(1)...3 { #expect(cache.contains(Self.key(n, catalog: catalog)), "the job's own preview \(n) kept") }
        #expect(!cache.contains(Self.key(4, catalog: catalog)), "nothing written")
    }

    @Test("A leased preview is never evicted for the builder either")
    func leasedNeverEvicted() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let catalog = CatalogID()
        let cache = RenderedPreviewDiskCache(root: folder, quotaBytes: 6_000, digester: TestDigester())
        #expect(cache.write(Data(repeating: 9, count: 3000), for: Self.key(9, catalog: catalog)))
        cache.drain()
        cache.lease([Self.key(9, catalog: catalog)])
        try await Task.sleep(for: .milliseconds(20))
        let start = Date()
        let first = await cache.writeBatchAwaiting([Self.item(Self.key(1, catalog: catalog)) { Data(repeating: 1, count: 3000) }], retaining: nil,
                                                   protectCreatedSince: start, isCurrent: { true })
        #expect(first == .written([3000]))
        let second = await cache.writeBatchAwaiting([Self.item(Self.key(2, catalog: catalog)) { Data(repeating: 2, count: 3000) }], retaining: nil,
                                                    protectCreatedSince: start, isCurrent: { true })
        if case .cacheFull = second {} else { Issue.record("expected cacheFull: \(second)") }
        #expect(cache.contains(Self.key(9, catalog: catalog)), "leased: kept")
    }

    @Test("The footprint reader reports a positive footprint and a lifetime maximum at least as large")
    func footprintReader() {
        let reader = RusageFootprintReader()
        let now = reader.physicalFootprint()
        #expect(now > 0 && reader.lifetimeMaximumFootprint() >= now)
        #expect(reader.kernelIntervalMaximumFootprint() > 0)
    }
}
