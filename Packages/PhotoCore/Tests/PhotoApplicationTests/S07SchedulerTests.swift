import Foundation
import os
import Testing
import PhotoApplication
import PhotoContracts
import PhotoDomain

/// S07 scheduler policy (brief section 7, unit tests; injected clock and footprint): the exact
/// docs/26:66 fairness rule (streak reset, 2 s age boost, a user job that does not fit is not
/// admitted, one count per user-visible request), equivalence with S04's `min(priority, id)` on
/// 10k seeded queues, the fit test (soft 2 GB rule for background work), isolation for unknown
/// estimates, EstimateBook refinement, holds (gesture, 1 s idle, exports first), pressure levels
/// and their effects, the log the verifier replays, and the file lane.
@Suite("S07 scheduler policy")
struct S07SchedulerTests {
    static let gib = 1 << 30
    static let exportEstimate = ResourceEstimate(residentBytes: 1_950_000_000, scratchBytes: 16 << 20, observed: true)

    // MARK: Fairness (docs/26:66)

    @Test("Four interactive admissions make the queued export next (fairness.streak); the streak then resets")
    func streakAdmitsUserJob() {
        let p = S07Policy()
        p.footprint.set(400 << 20)
        var queue = [p.job(100, .userExport, estimate: Self.exportEstimate)]
        for index in 0..<4 {
            queue.append(p.job(UInt64(index + 1), .activeFit, key: "open-\(index)"))
            let admitted = p.admit(queue)
            #expect(admitted?.job.descriptor.jobClass == .activeFit && admitted?.reason == .priority)
            queue.removeAll { $0.id == admitted?.job.id }
        }
        queue.append(p.job(5, .activeFit, key: "open-4"))
        let fair = p.admit(queue)
        #expect(fair?.job.id == 100 && fair?.reason == .fairnessStreak, "the export goes after four interactive submissions")
        queue.removeAll { $0.id == 100 }
        #expect(p.scheduler.heavySnapshot().interactiveStreak == 0, "the streak reset")
        #expect(p.admit(queue)?.job.id == 5, "interactive work continues")
    }

    @Test("A user job queued for 2.0 s is admitted before interactive work (fairness.age); before 2 s it waits")
    func ageBoost() {
        let p = S07Policy()
        let early = [p.job(10, .userExport, age: 1.9, estimate: Self.exportEstimate), p.job(1, .activeFit, key: "a")]
        #expect(p.admit(early)?.job.id == 1)
        let late = [p.job(10, .userExport, age: 2.0, estimate: Self.exportEstimate), p.job(2, .activeFit, key: "b")]
        let admitted = p.admit(late)
        #expect(admitted?.job.id == 10 && admitted?.reason == .fairnessAge)
    }

    @Test("A user job that does not fit is not admitted; interactive work runs; the decline is logged with noFit")
    func userJobThatDoesNotFit() {
        let p = S07Policy()
        // 3.2 GiB + the 1.97 GB estimate + the reserve is over the 5 GiB export budget (ADR-079 item 2).
        p.footprint.set(Int(3.2 * Double(Self.gib)))
        let queue = [p.job(10, .userExport, age: 5, estimate: Self.exportEstimate), p.job(1, .activeFit, key: "a")]
        let admitted = p.admit(queue)
        #expect(admitted?.job.id == 1, "the fitting interactive job runs instead")
        let alone = p.scheduler.select([p.job(11, .userExport, age: 5, estimate: Self.exportEstimate)], running: nil, context: p.context)
        #expect(alone == .wait(reason: .noFit, headID: 11))
        #expect(p.sink.named("decline").contains { $0.reason == "noFit" && $0.id == 11 })
        #expect(p.evictions.withLock { $0 } >= 1, "one eviction request before declining")
    }

    @Test("One 100 % materialization counts once however many bands it takes (C7-3); prefetch never counts")
    func requestCountsOnce() {
        let p = S07Policy()
        for band in 0..<10 { p.admit([p.job(UInt64(band + 1), .activeFull, key: "full-1")]) }
        #expect(p.scheduler.heavySnapshot().interactiveStreak == 1)
        p.admit([p.job(50, .activeFit, key: "open-x")])
        p.admit([p.job(51, .activeFit, key: "open-x")])
        #expect(p.scheduler.heavySnapshot().interactiveStreak == 2, "inspect + fit decode of one open count once")
        p.admit([p.job(60, .nearbyPrefetch, key: "open-y")])
        #expect(p.scheduler.heavySnapshot().interactiveStreak == 0, "any non-interactive admission resets the streak")
    }

    @Test("With no user or bulk job queued, the policy makes S04's min(priority, id) choice on 10,000 seeded queues")
    func legacyEquivalence() {
        let p = S07Policy()
        p.footprint.set(300 << 20)
        var rng = SplitMix(seed: 0x5007_2026)
        let classes: [JobClass] = [.activeFit, .activeFull, .nearbyPrefetch]
        for round in 0..<10_000 {
            let count = 1 + Int(rng.next() % 8)
            var jobs: [QueuedHeavyJob] = []
            var used: Set<UInt64> = []
            for _ in 0..<count {
                var id = rng.next() % 10_000 + 1
                while used.contains(id) { id += 1 }
                used.insert(id)
                let jobClass = classes[Int(rng.next() % 3)]
                jobs.append(p.job(id, jobClass, key: "k\(rng.next() % 4)"))
            }
            let expected = jobs.min { ($0.descriptor.jobClass.heavyRank, $0.id) < ($1.descriptor.jobClass.heavyRank, $1.id) }!.id
            guard case .admit(let id, _) = p.scheduler.select(jobs, running: nil, context: p.context) else {
                Issue.record("round \(round): nothing admitted")
                return
            }
            #expect(id == expected, "round \(round)")
            if id != expected { return }
        }
    }

    @Test("Within a non-interactive class a later job never passes the head of its class (FIFO)")
    func fifoWithinClass() {
        let p = S07Policy()
        let queue = [p.job(7, .userExport, estimate: Self.exportEstimate), p.job(3, .userExport, estimate: Self.exportEstimate)]
        #expect(p.admit(queue)?.job.id == 3)
    }

    // MARK: Fit, background, isolation

    @Test("Background work needs footprint ≤ the 2 GB normal-edit target: prefetch is dropped, bulk waits")
    func softTargetForBackground() {
        let p = S07Policy()
        p.footprint.set(2_100_000_000)
        let prefetch = p.scheduler.select([p.job(1, .nearbyPrefetch)], running: nil, context: p.context)
        #expect(prefetch == .drop(id: 1, reason: .noFit))
        let bulk = p.scheduler.select([p.job(2, .bulkPreviewBuild, estimate: ResourceEstimate(residentBytes: 100, observed: true))],
                                      running: nil, context: p.context)
        #expect(bulk == .wait(reason: .noFit, headID: 2))
        p.footprint.set(900 << 20)
        #expect(p.admit([p.job(3, .bulkPreviewBuild, estimate: ResourceEstimate(residentBytes: 100, observed: true))])?.job.id == 3)
    }

    @Test("The governor's fit: footprint + resident + scratch + interactive reserve ≤ budget − admission margin")
    func governorArithmetic() {
        let governor = ResourceGovernor(budget: S07Policy.performancePhaseBudget)
        let descriptor = HeavyJobDescriptor(jobClass: .userExport, kind: .exportItem, estimate: Self.exportEstimate, noninterruptible: true)
        let limit = ExportLimits.performancePhaseExportBudgetBytes   // an export item's budget at the fakes' performance-phase figures (ADR-079 item 2); other classes: S07CarriedItemsTests.exportBudget
        let fitting = limit - Self.exportEstimate.peakBytes - (64 << 20)
        #expect(governor.verdict(descriptor, footprint: fitting) == .fits)
        #expect(!governor.verdict(descriptor, footprint: fitting + 1).fits)
        let interactive = HeavyJobDescriptor(jobClass: .activeFit, kind: .fitDecode, estimate: Self.exportEstimate, noninterruptible: true)
        #expect(governor.verdict(interactive, footprint: limit) == .fits, "interactive jobs keep S04's in-job admission")
    }

    @Test("An unobserved estimate runs in isolation (eviction requested; prefetch dropped and bulk held meanwhile); none at warning")
    func isolation() {
        let p = S07Policy()
        let unknown = ResourceEstimate(residentBytes: 1_000_000_000, observed: false)
        let context = p.context
        guard case .admit(let id, let reason) = p.scheduler.select([p.job(9, .userExport, estimate: unknown)], running: nil, context: context) else {
            Issue.record("not admitted")
            return
        }
        #expect(id == 9 && reason == .isolation && p.evictions.withLock { $0 } == 1)
        let grant = p.scheduler.grant(p.job(9, .userExport, estimate: unknown), reason: .isolation, context: context)
        #expect(p.scheduler.select([p.job(10, .nearbyPrefetch)], running: grant, context: p.context) == .drop(id: 10, reason: .isolation))
        #expect(p.scheduler.bulkHoldReasons().contains(.isolation))
        p.scheduler.complete(grant, outcome: .completed, now: p.clock.now)
        #expect(!p.scheduler.bulkHoldReasons().contains(.isolation))
        p.pressure.simulate(.warning)
        p.clock.advance(5)
        #expect(p.scheduler.select([p.job(11, .userExport, age: 5, estimate: unknown)], running: nil, context: p.context)
            == .wait(reason: .pressure, headID: 11), "no isolation job at warning")
    }

    // MARK: Estimates

    @Test("EstimateBook: max(seed, observed × 1.1); observed once recorded; persisted on growth; estimateExceeded logged")
    func estimateBook() {
        let persisted = PersistBox()
        let book = EstimateBook(osBuild: "B", providerVersion: "P", persist: { persisted.store($0) })
        let key = book.key(.exportItem, sizeClass: .from26To36MP)
        let seed = ResourceEstimate(residentBytes: 1_000_000_000, observed: false)
        #expect(book.estimate(for: key, seed: seed) == seed)
        #expect(book.record(key, observedDelta: 1_200_000_000, estimate: seed), "1.2 GB > the 1.0 GB estimate: exceeded")
        let refined = book.estimate(for: key, seed: seed)
        #expect(refined.observed && refined.residentBytes == 1_320_000_000)
        #expect(!book.record(key, observedDelta: 800_000_000, estimate: refined))
        #expect(persisted.count == 1, "persisted only when the maximum grew")
        let reloaded = EstimateBook(osBuild: "B", providerVersion: "P", persisted: persisted.last)
        #expect(reloaded.estimate(for: key, seed: seed).residentBytes == 1_320_000_000, "reconstructible mirror reloads")

        let p = S07Policy(estimates: book)
        let small = ResourceEstimate(residentBytes: 100 << 20, observed: true)
        let job = p.job(1, .bulkPreviewBuild, estimate: small, kind: .previewDecode)
        p.footprint.set(500 << 20)
        let grant = p.scheduler.grant(job, reason: .priority, context: p.context)
        p.footprint.set(900 << 20)
        p.scheduler.tick()
        p.footprint.set(600 << 20)
        p.scheduler.complete(grant, outcome: .completed, now: p.clock.now)
        let complete = p.sink.named("complete").last
        #expect(complete?.observedDelta == 400 << 20, "interval max (sampled) − footprint at grant")
        #expect(p.sink.named("estimateExceeded").count == 1)
    }

    // MARK: Holds (ADR-044 item 2)

    @Test("Background previews wait during a gesture and for 1.0 s after it; navigation extends; exports first")
    func bulkHolds() {
        let p = S07Policy()
        let bulk = p.job(1, .bulkPreviewBuild, estimate: ResourceEstimate(residentBytes: 100, observed: true))
        p.scheduler.setGestureActive(true)
        #expect(p.scheduler.select([bulk], running: nil, context: p.context) == .wait(reason: .paused, headID: 1))
        p.scheduler.setGestureActive(false)
        p.clock.advance(0.9)
        #expect(p.scheduler.bulkHoldReasons() == [.gesture], "still held 0.9 s after the gesture")
        p.clock.advance(0.2)
        #expect(p.scheduler.bulkHoldReasons().isEmpty, "released 1.0 s after the last input")
        p.scheduler.noteInteraction(.navigation)
        #expect(p.scheduler.bulkHoldReasons() == [.navigation])
        p.clock.advance(1.01)
        p.scheduler.setExportJobRunning("job-1", running: true)
        #expect(p.scheduler.bulkHoldReasons() == [.exportFirst])
        let queue = [bulk, p.job(2, .userExport, estimate: Self.exportEstimate)]
        #expect(p.admit(queue)?.job.id == 2, "export before preview building")
        p.scheduler.setExportJobRunning("job-1", running: false)
        #expect(p.admit([bulk])?.job.id == 1)
        let events = p.sink.all.map(\.event)
        #expect(events.contains("pause") && events.contains("resume"), "hold windows are logged for the verifier")
    }

    // MARK: Pressure (S07 brief 2.5)

    @Test("Warning drops prefetch and holds bulk; critical admits only an active fit and asks background work to yield")
    func pressureEffects() {
        let p = S07Policy()
        p.pressure.simulate(.warning)
        #expect(p.scheduler.select([p.job(1, .nearbyPrefetch)], running: nil, context: p.context) == .drop(id: 1, reason: .pressure))
        #expect(p.scheduler.bulkHoldReasons().contains(.memory))
        p.pressure.simulate(.critical)
        let context = p.context
        #expect(context.pressure == .critical)
        #expect(p.scheduler.select([p.job(2, .activeFull, key: "f")], running: nil, context: context) == .wait(reason: .pressure, headID: 2))
        #expect(p.scheduler.select([p.job(3, .userExport, age: 9, estimate: Self.exportEstimate)], running: nil, context: context)
            == .wait(reason: .pressure, headID: 3))
        #expect(p.admit([p.job(4, .activeFit, key: "o")])?.job.id == 4, "the one exception: an active fit")
        let bulkGrant = p.scheduler.grant(p.job(5, .bulkPreviewBuild), reason: .priority, context: context)
        #expect(p.scheduler.shouldYield(bulkGrant), "cooperative cancel requested at the next safe point")
        let pressureEvents = p.sink.named("pressure")
        #expect(pressureEvents.contains { $0.simulated == true && $0.pressure == "critical" }, "labeled simulated")
    }

    @Test("The SP0 export boundary waits at critical pressure (\"Waiting for memory\") and asks the interim admission otherwise")
    func exportBoundary() throws {
        let p = S07Policy()
        let item = ExportItemDescriptor(jobID: JobID(), itemID: 0, attempt: 0, width: 6960, height: 4640, format: .jpeg,
                                        encoderIdentity: "fake", encoderResidentBytes: 0, outputEstimateBytes: 1)
        let interimCalls = Counter()
        let interim: (ExportItemDescriptor) -> ExportAdmission = { _ in interimCalls.add(); return .admitted }
        #expect(p.scheduler.exportBoundary(item, interim: interim) == .admitted)
        p.pressure.simulate(.critical)
        if case .wait = p.scheduler.exportBoundary(item, interim: interim) {} else { Issue.record("critical must wait") }
        #expect(interimCalls.value == 1, "the interim admission is not asked at critical pressure")
    }

    @Test("Pressure state machine: rises at once; falls after 2 s at the lower level; normal needs footprint < 2.25 GiB")
    func pressureHysteresis() {
        let clock = S07Clock()
        let pressure = MemoryPressureCoordinator(thresholds: S07Policy.performancePhaseThresholds, clock: clock.function)
        let changes = ChangeLog()
        pressure.addObserver { changes.append($0) }
        pressure.osEvent(.warning)
        #expect(pressure.effective == .warning)
        pressure.osEvent(.normal)
        #expect(pressure.effective == .warning, "no fall before 2 s")
        clock.advance(1.0)
        pressure.observeFootprint(1 << 30)
        #expect(pressure.effective == .warning)
        clock.advance(1.1)
        pressure.observeFootprint(1 << 30)
        #expect(pressure.effective == .normal)
        pressure.observeFootprint(Int(2.95 * Double(Self.gib)))
        #expect(pressure.effective == .critical, "soft level from the footprint")
        clock.advance(3)
        pressure.observeFootprint(Int(2.4 * Double(Self.gib)))
        clock.advance(2.1)
        pressure.observeFootprint(Int(2.4 * Double(Self.gib)))
        #expect(pressure.effective == .warning, "2.4 GiB is not under 2.25 GiB: down to warning only")
        clock.advance(2.1)
        pressure.observeFootprint(Int(2.0 * Double(Self.gib)))
        clock.advance(2.1)
        pressure.observeFootprint(Int(2.0 * Double(Self.gib)))
        #expect(pressure.effective == .normal)
        pressure.simulate(.critical)
        #expect(pressure.effective == .critical && changes.all.last?.simulated == .critical, "simulated input, labeled")
        #expect(changes.all.count >= 5)
    }

    // MARK: Job progress and lanes

    @Test("Progress snapshots reconcile: total = pending + running + succeeded + failed + cancelled (+ skipped)")
    func progressReconciliation() {
        var counts = ImportOutcomeCounts()
        counts.byState = [.pending: 3, .imported: 5, .duplicate: 1, .transferError: 2, .cancelled: 1]
        let summary = ImportJobSummary(jobID: JobID(), state: .running, generation: 1, mode: .add, duplicatePolicy: .skipSuspectedDuplicates,
                                       discoveryComplete: true, counts: counts, sourceName: "src", clonedCount: 0)
        #expect(JobProgressSnapshot.importJob(summary).reconciles)
        let snapshot = JobProgressSnapshot(id8: "abcdefgh", kind: "previewBuild", state: "building", total: 10, pending: 4, running: 1,
                                           succeeded: 3, failed: 0, cancelled: 0, skipped: 2)
        #expect(snapshot.reconciles)
    }

    @Test("A file lane is serial and FIFO, reports queue age per class, and is listed for the metrics")
    func fileLane() async throws {
        let lane = FileLane(label: "test.lane.\(UUID().uuidString)", defaultClass: .fileImport)
        let order = OrderLog()
        async let first: Void = lane.run(.fileImport) { Thread.sleep(forTimeInterval: 0.05); order.append(1) }
        try await Task.sleep(for: .milliseconds(10))
        async let second: Void = lane.run(.fileExportFinalize) { order.append(2) }
        _ = try await (first, second)
        #expect(order.all == [1, 2])
        let snapshot = lane.snapshot()
        #expect(snapshot.completed == 2 && snapshot.queued == 0 && snapshot.maxWaitMsByClass["io.exportFinalize"] != nil)
        #expect(FileLane.registered().contains { $0 === lane })
        let worker = BlockingWorker(label: "test.worker", jobClass: .fileBackup)
        #expect(try await worker.run { 7 } == 7, "BlockingWorker keeps its API")
    }
}

// MARK: Helpers

struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

final class PersistBox: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Data] = []
    func store(_ data: Data) { lock.withLock { values.append(data) } }
    var count: Int { lock.withLock { values.count } }
    var last: Data? { lock.withLock { values.last } }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

final class ChangeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var changes: [MemoryPressureCoordinator.Change] = []
    func append(_ change: MemoryPressureCoordinator.Change) { lock.withLock { changes.append(change) } }
    var all: [MemoryPressureCoordinator.Change] { lock.withLock { changes } }
}

final class OrderLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [Int] = []
    func append(_ value: Int) { lock.withLock { entries.append(value) } }
    var all: [Int] { lock.withLock { entries } }
}
