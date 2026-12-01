import Foundation
import Testing
@testable import PhotoApplication
import PhotoContracts
import PhotoDomain

/// B1-A lease 10 (2026-10-24, lease 12's S06 rerun on batch-b1a 10c7e0a0, test01_RU1_exportN): the engine's
/// interim admission (`footprint + need ≤ 5 GiB`) admitted a TIFF16 item at SP0 that the heavy lane's
/// governor (`footprint + need + 64 MiB reserve ≤ 5 GiB`) then declined `noFit` 881 times; the item sat
/// in the lane for 35 min with its row on "Checking source". These tests pin the fix: one fit authority
/// (the boundary asks the lane's own test) and "Waiting for memory" whenever the item waits (ADR-091 item 3).
@Suite("B1-A lease 10: one export fit authority at SP0 and in the lane; Waiting for memory while waiting")
struct ExportFitAuthorityTests {
    static let budget = S07Policy.performancePhaseBudget.exportBudgetBytes // the fakes' figures (ADR-106 note in S07Fakes)
    static let reserve = AdmissionBudget.standard.reserveInteractiveBytes

    static func item(_ itemID: Int64 = 0, job: JobID = JobID()) -> ExportItemDescriptor {
        ExportItemDescriptor(jobID: job, itemID: itemID, attempt: 0, width: 6960, height: 4640, format: .tiff,
                             encoderIdentity: "fake", encoderResidentBytes: 0, outputEstimateBytes: 1, cameraModel: "Canon EOS R7")
    }

    /// What the lane submits and decides on: the lane descriptor, refined as the lane refines it, class userJob.export.
    static func laneNeed(_ p: S07Policy, _ item: ExportItemDescriptor) -> Int {
        var lane = p.scheduler.refine(HeavyJobDescriptor.export(item))
        lane.jobClass = .userExport
        return lane.estimate.peakBytes
    }

    /// The engine's interim rule as it stands (DevelopRenderEngine.admitExport): no interactive reserve.
    static func engineRule(_ p: S07Policy, need: Int) -> @Sendable (ExportItemDescriptor) -> ExportAdmission {
        let reader = p.footprint
        return { _ in
            let footprint = reader.physicalFootprint()
            return footprint + need <= budget ? .admitted : .wait(footprintBytes: footprint, estimateBytes: need)
        }
    }

    @Test("The 64 MiB gap: inside the window the engine admits, the lane declines, and SP0 now waits (logged noFit at SP0)")
    func reproducesTheGap() {
        let p = S07Policy()
        let item = Self.item()
        let need = Self.laneNeed(p, item)
        #expect(need > 0 && need < Self.budget)
        let engine = Self.engineRule(p, need: need)
        let windowLow = Self.budget - need - Self.reserve   // the highest footprint the lane still admits
        let windowHigh = Self.budget - need                 // the highest footprint the engine still admits
        #expect(windowHigh - windowLow == 64 << 20, "the gap is the lane's 64 MiB interactive reserve")
        for footprint in [windowLow + 1, windowLow + (32 << 20), windowHigh - 5_090_000, windowHigh] {
            p.footprint.set(footprint)
            #expect(engine(item) == .admitted, "the engine's own rule admits at \(footprint)")
            var lane = p.scheduler.refine(HeavyJobDescriptor.export(item))
            lane.jobClass = .userExport
            #expect(!ResourceGovernor(budget: S07Policy.performancePhaseBudget).verdict(lane, footprint: footprint).fits, "the lane declines at \(footprint)")
            let answer = p.scheduler.exportBoundary(item, interim: engine, laneDescriptor: { HeavyJobDescriptor.export($0) })
            if case .wait = answer {} else { Issue.record("SP0 must wait inside the window (footprint \(footprint)), got \(answer)") }
        }
        let decline = p.sink.named("decline").last
        #expect(decline?.reason == DeclineReason.noFit.rawValue && decline?.detail?["safePoint"] == "SP0")
        p.footprint.set(windowLow)
        #expect(p.scheduler.exportBoundary(item, interim: engine, laneDescriptor: { HeavyJobDescriptor.export($0) }) == .admitted,
                "at the lane's own limit both admit")
    }

    @Test("Parity across the window: SP0 admits exactly when the lane's fit test admits (1 MiB steps)")
    func parityAcrossTheWindow() {
        let p = S07Policy()
        let item = Self.item()
        let need = Self.laneNeed(p, item)
        let engine = Self.engineRule(p, need: need)
        var lane = p.scheduler.refine(HeavyJobDescriptor.export(item))
        lane.jobClass = .userExport
        let start = Self.budget - need - (128 << 20)
        var footprint = start
        var checked = 0
        while footprint <= Self.budget - need + (64 << 20) {
            p.footprint.set(footprint)
            let boundaryAdmits = p.scheduler.exportBoundary(item, interim: engine, laneDescriptor: { HeavyJobDescriptor.export($0) }) == .admitted
            let laneAdmits = ResourceGovernor(budget: S07Policy.performancePhaseBudget).verdict(lane, footprint: footprint).fits
            #expect(boundaryAdmits == laneAdmits, "footprint \(footprint): SP0 \(boundaryAdmits), lane \(laneAdmits)")
            footprint += 1 << 20
            checked += 1
        }
        #expect(checked == 193, "128 MiB below to 64 MiB above the engine's limit, both ends included")
    }

    @Test("The shared computation: AdmissionBudget.nonInteractiveFit is what the governor answers")
    func sharedComputation() {
        let budget = S07Policy.performancePhaseBudget
        let governor = ResourceGovernor(budget: budget)
        for (footprint, peak) in [(900 << 20, 4_387_300_000), (1 << 30, 1 << 30), (0, budget.exportBudgetBytes)] {
            let descriptor = HeavyJobDescriptor(jobClass: .userExport, kind: .exportItem, estimate: ResourceEstimate(residentBytes: peak, observed: true),
                                                noninterruptible: true)
            let fit = budget.nonInteractiveFit(footprint: footprint, peakBytes: peak, jobClass: .userExport)
            #expect(governor.verdict(descriptor, footprint: footprint).fits == fit.fits)
            #expect(fit.needBytes == footprint + peak + budget.reserveInteractiveBytes && fit.limitBytes == budget.exportBudgetBytes - budget.admissionMarginBytes)
        }
    }

    @Test("The lane reports an export head declined for memory, and clears it when the item is admitted")
    func laneWaitingFlag() {
        let p = S07Policy()
        let item = Self.item()
        let need = Self.laneNeed(p, item)
        var lane = p.scheduler.refine(HeavyJobDescriptor.export(item))
        lane.jobClass = .userExport
        lane.estimate = ResourceEstimate(residentBytes: need, observed: true)
        let job = QueuedHeavyJob(id: 1, descriptor: lane, enqueuedAt: p.clock.now)
        p.footprint.set(Self.budget - need - (1 << 20))   // inside the window: the lane declines
        #expect(!p.scheduler.exportWaitingForMemory)
        if case .wait(let reason, _) = p.scheduler.select([job], running: nil, context: p.context) {
            #expect(reason == .noFit)
        } else {
            Issue.record("the lane must decline inside the window")
        }
        #expect(p.scheduler.exportWaitingForMemory, "the coordinator can show Waiting for memory")
        p.footprint.set(Self.budget - need - Self.reserve - (1 << 20))
        guard case .admit(let id, let reason) = p.scheduler.select([job], running: nil, context: p.context) else {
            Issue.record("the lane must admit below the window")
            return
        }
        #expect(id == 1)
        let grant = p.scheduler.grant(job, reason: reason, context: p.context)
        #expect(!p.scheduler.exportWaitingForMemory, "cleared on admission")
        p.scheduler.complete(grant, outcome: .completed, now: p.clock.now)
    }

    @Test("Coordinator: an item held at SP0 inside the window shows Waiting for memory, never renders, and cancel ends the wait")
    func coordinatorWaitsVisiblyAndCancels() async throws {
        let p = S07Policy()
        let need = Self.laneNeed(p, Self.item())
        p.footprint.set(Self.budget - need - (8 << 20))   // the engine would admit; the lane would not; the evictor frees nothing
        let engine = Self.engineRule(p, need: need)
        let scheduler = p.scheduler
        let h = S06CoordinatorTests.Harness(admission: { item in
            scheduler.exportBoundary(item, interim: engine, laneDescriptor: { _ in
                var lane = HeavyJobDescriptor.export(Self.item())
                lane.estimate = ResourceEstimate(residentBytes: need, observed: true)
                return lane
            })
        })
        try await h.open()
        let photo = try h.photo(0)
        let job = try await h.queue([photo], format: .tiff).jobID
        try await h.waitFor { h.events.stages.contains(.waitingForMemory) }
        try await Task.sleep(for: .milliseconds(300))
        #expect(h.renderer.renders == 0, "nothing is rendered while the item waits")
        _ = try await h.coordinator.cancel(job)
        try await h.settle(job, timeout: 30)
        let state = h.memory.items(job).first?.state
        #expect(state == .cancelled, "cancel ends the wait: \(String(describing: state))")
        #expect(h.renderer.renders == 0)
    }

    @Test("Coordinator: while the heavy lane declines the item for memory the row says Waiting for memory, then Rendering")
    func coordinatorShowsLaneWait() async throws {
        let p = S07Policy()
        let item = Self.item()
        let need = Self.laneNeed(p, item)
        var lane = p.scheduler.refine(HeavyJobDescriptor.export(item))
        lane.jobClass = .userExport
        lane.estimate = ResourceEstimate(residentBytes: need, observed: true)
        let h = S06CoordinatorTests.Harness(admission: { _ in .admitted }, scheduler: p.scheduler)
        try await h.open()
        let photo = try h.photo(0)
        h.gates.arm("lease")                                   // the item reaches the lane and waits there
        p.footprint.set(Self.budget - need - (1 << 20))
        _ = p.scheduler.select([QueuedHeavyJob(id: 1, descriptor: lane, enqueuedAt: p.clock.now)], running: nil, context: p.context)
        #expect(p.scheduler.exportWaitingForMemory)
        let job = try await h.queue([photo], format: .tiff).jobID
        #expect(h.gates.waitUntilReached("lease"))
        try await h.waitFor { h.events.stages.contains(.waitingForMemory) }
        h.gates.release("lease")
        try await h.settle(job, timeout: 30)
        let stages = h.events.stages
        let waited = try #require(stages.lastIndex(of: .waitingForMemory))
        let rendered = try #require(stages.lastIndex(of: .rendering))
        #expect(waited < rendered, "Waiting for memory, then Rendering — never back after Rendering: \(stages)")
        #expect(h.memory.items(job).first?.state == .succeeded)
    }
}
