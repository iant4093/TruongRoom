import Foundation
import Testing
import PhotoApplication
import PhotoContracts
import PhotoDomain

/// Items carried into S07 phase 2 from the S06 re-check, and the S07 side of ADR-079.
///
/// - **G3**: in the "Stopped (cancel not saved)" state nothing still says the job runs: the
///   accessibility value, the items' text and the toolbar text show the stopped state.
/// - **ADR-079 item 2**: one export item may use up to 5 GiB while it holds the heavy lease; the
///   3 GiB budget of every other class is unchanged; the export's own render does not read as
///   memory pressure; estimates of different camera models and precisions are never mixed.
/// (G2, the first-item need of an unseen camera model, is PhotoImagingTests' `firstItemNeedNeverUndershoots`.)
@Suite("S07 carried items: G3 stopped state, ADR-079 export budget in the scheduler")
struct S07CarriedItemsTests {
    static func job(_ state: ExportJobState, pending: Int = 2, promoting: Int = 1, succeeded: Int = 0, id: JobID = JobID()) -> ExportJobSummary {
        ExportJobSummary(
            jobID: id, state: state, generation: 0, enqueueSequence: 1, format: .jpeg, destinationRootID: OutputRootID(),
            destinationName: "Out", targetCount: pending + promoting + succeeded,
            counts: ExportItemCounts(byState: [.pending: pending, .promoting: promoting, .succeeded: succeeded]), errorCode: nil, retryCount: 0
        )
    }

    // MARK: G3

    @Test("G3: a running job whose cancel could not be saved reads state=stopped stage=none, \"Stopped (cancel not saved)\", items \"Stopped\"")
    func stoppedCancelNotSaved() {
        let job = Self.job(.running)
        let overlay = ExportJobPresentation.overlay(job, cancelling: false, cancelNotSaved: true)
        #expect(overlay == .cancelNotSaved)
        let value = ExportJobPresentation.accessibilityValue(job, overlay: overlay, stage: .rendering)
        #expect(value.contains(" state=stopped ") && value.contains(" stage=none "), "\(value)")
        #expect(!value.contains("running") && !value.contains("rendering"))
        #expect(value.hasPrefix("job=\(job.jobID) ") && value.contains(" done=0 ") && value.contains(" pending=2 ") && value.contains(" total=3 "))
        #expect(ExportJobPresentation.stateText(job, overlay: overlay, stage: .saving) == "Stopped (cancel not saved)")
        #expect(ExportJobPresentation.itemText(state: .promoting, outcomeDetail: nil, jobState: .running, overlay: overlay) == "Stopped",
                "the first item no longer says Saving")
        #expect(ExportJobPresentation.itemText(state: .pending, outcomeDetail: nil, jobState: .running, overlay: overlay) == "Stopped")
        #expect(ExportJobPresentation.itemText(state: .succeeded, outcomeDetail: nil, jobState: .running, overlay: overlay) == "Done",
                "finished items keep their outcome")
        #expect(ExportJobPresentation.toolbarText(jobs: [job], cancelNotSaved: [job.jobID]) == "Export stopped 0/3 (cancel not saved)")
        // The same for a job the catalog still records as queued.
        let queued = Self.job(.queued, pending: 3, promoting: 0)
        let queuedOverlay = ExportJobPresentation.overlay(queued, cancelling: false, cancelNotSaved: true)
        #expect(ExportJobPresentation.accessibilityValue(queued, overlay: queuedOverlay, stage: nil).contains(" state=stopped "))
        #expect(ExportJobPresentation.toolbarText(jobs: [queued], cancelNotSaved: [queued.jobID])?.hasPrefix("Export stopped ") == true)
    }

    @Test("G3: the other states are unchanged (running shows its stage, cancelling wins while the cancel is being saved, closed jobs have no overlay)")
    func otherStatesUnchanged() {
        let job = Self.job(.running, pending: 8, promoting: 0, succeeded: 4)
        let none = ExportJobPresentation.overlay(job, cancelling: false, cancelNotSaved: false)
        let value = ExportJobPresentation.accessibilityValue(job, overlay: none, stage: .encoding)
        #expect(value.contains(" state=running ") && value.contains(" stage=encoding ") && value.hasSuffix(" error=none"))
        #expect(ExportJobPresentation.stateText(job, overlay: none, stage: .encoding) == "Encoding")
        #expect(ExportJobPresentation.stateText(job, overlay: none, stage: nil) == "Running")
        #expect(ExportJobPresentation.itemText(state: .promoting, outcomeDetail: nil, jobState: .running, overlay: none) == "Saving")
        #expect(ExportJobPresentation.itemText(state: .pending, outcomeDetail: nil, jobState: .running, overlay: none) == "Waiting")
        #expect(ExportJobPresentation.itemText(state: .pending, outcomeDetail: nil, jobState: .queued, overlay: none) == "Pending")
        #expect(ExportJobPresentation.itemText(state: .failed, outcomeDetail: "offline", jobState: .running, overlay: none) == "offline")
        #expect(ExportJobPresentation.toolbarText(jobs: [job], cancelNotSaved: []) == "Exporting 4/12")
        let cancelling = ExportJobPresentation.overlay(job, cancelling: true, cancelNotSaved: true)
        #expect(cancelling == .cancelling && ExportJobPresentation.stateText(job, overlay: cancelling, stage: .encoding) == "Cancelling…")
        #expect(ExportJobPresentation.accessibilityValue(job, overlay: cancelling, stage: .encoding).contains(" state=cancelling "))
        for state in [ExportJobState.interrupted, .cancelled, .completed, .failed] {
            let closed = Self.job(state)
            #expect(ExportJobPresentation.overlay(closed, cancelling: true, cancelNotSaved: true) == .none, "\(state)")
            #expect(ExportJobPresentation.accessibilityValue(closed, overlay: .none, stage: .saving).contains(" state=\(state.rawValue) "))
        }
        #expect(ExportJobPresentation.stateText(Self.job(.cancelled), overlay: .none, stage: nil) == "Cancelled")
        #expect(ExportJobPresentation.toolbarText(jobs: [Self.job(.completed)], cancelNotSaved: []) == nil)
    }

    // MARK: ADR-079 item 2 in the scheduler

    @Test("ADR-079: an export item fits under 5 GiB; every other class keeps 3 GiB")
    func exportBudget() {
        // ADR-106: the defaults are 12 GiB for an export item and 8 GiB for everything else; the
        // mechanism is checked at the ADR-079 figures (kept as the performance-phase targets).
        #expect(AdmissionBudget().exportBudgetBytes == 12 << 30 && AdmissionBudget().budgetBytes == 8 << 30, "ADR-106")
        let budget = AdmissionBudget(budgetBytes: ExportLimits.performancePhaseEditingBudgetBytes,
                                     exportBudgetBytes: ExportLimits.performancePhaseExportBudgetBytes)
        let governor = ResourceGovernor(budget: budget)
        // A full-size R7 16-bit item measured at about 3.6–4.2 GB lifetime peak (ADR-079).
        let estimate = ResourceEstimate(residentBytes: 3_850_000_000, observed: true)
        let export = HeavyJobDescriptor(jobClass: .userExport, kind: .exportItem, estimate: estimate, noninterruptible: true)
        #expect(governor.verdict(export, footprint: 900 << 20) == .fits, "0.94 + 3.85 + 0.07 GB ≤ 5 GiB")
        #expect(!governor.verdict(export, footprint: 1_500_000_000).fits, "over 5 GiB: waits")
        let limit = ExportLimits.performancePhaseExportBudgetBytes - estimate.peakBytes - (64 << 20)
        #expect(governor.verdict(export, footprint: limit) == .fits && !governor.verdict(export, footprint: limit + 1).fits)
        let bulk = HeavyJobDescriptor(jobClass: .bulkPreviewBuild, kind: .previewDecode, estimate: estimate, noninterruptible: true)
        #expect(!governor.verdict(bulk, footprint: 100 << 20).fits, "3.85 GB never fits the 3 GiB budget of other classes")
    }

    @Test("ADR-079: while an export item holds the lease its own footprint is not memory pressure; after it the 3 GiB thresholds are back")
    func exportLeaseIsNotPressure() {
        let p = S07Policy()
        let job = p.job(1, .userExport, estimate: ResourceEstimate(residentBytes: 3_500_000_000, observed: true), kind: .exportItem)
        p.footprint.set(800 << 20)
        let grant = p.scheduler.grant(job, reason: .priority, context: p.context)
        p.footprint.set(4_200_000_000)   // 3.9 GiB: over the 2.9 GiB critical threshold of the 3 GiB budget
        p.scheduler.tick()
        #expect(p.pressure.effective == .normal, "inside the export item's 5 GiB budget")
        p.footprint.set(Int(4.95 * Double(1 << 30)))
        p.scheduler.tick()
        #expect(p.pressure.effective == .critical, "within 100 MiB of the export budget")
        p.footprint.set(900 << 20)
        p.scheduler.complete(grant, outcome: .completed, now: p.clock.now)
        p.clock.advance(2.1)
        p.scheduler.tick()
        p.clock.advance(2.1)
        p.scheduler.tick()
        #expect(p.pressure.effective == .normal)
        p.footprint.set(Int(2.95 * Double(1 << 30)))
        p.scheduler.tick()
        #expect(p.pressure.effective == .critical, "no export lease: the 3 GiB thresholds apply again")
    }

    @Test("Estimates are kept per camera model and precision (export variant): one body's peak never becomes another's estimate")
    func exportVariantKeys() {
        let book = EstimateBook(osBuild: "B", providerVersion: "P")
        let p = S07Policy(estimates: book)
        func descriptor(_ model: String, _ precision: ExportRenderPrecision) -> HeavyJobDescriptor {
            HeavyJobDescriptor(jobClass: .userExport, kind: .exportItem, sizeClass: .upTo26MP,
                               estimate: ResourceEstimate(residentBytes: 2_000_000_000, observed: false), noninterruptible: true,
                               estimateVariant: HeavyJobDescriptor.exportVariant(model: model, precision: precision))
        }
        let r50 = descriptor("Canon EOS R50", .fullFloat)
        #expect(!p.scheduler.refine(r50).estimate.observed)
        book.record(book.key(for: r50), observedDelta: 3_200_000_000, estimate: r50.estimate)
        let refined = p.scheduler.refine(r50)
        #expect(refined.estimate.observed && abs(refined.estimate.residentBytes - 3_520_000_000) <= 1, "observed × 1.1 (rounded up)")
        #expect(p.scheduler.refine(descriptor("Canon EOS R50", .halfFloat)).estimate == r50.estimate, "another precision: untouched")
        #expect(p.scheduler.refine(descriptor("Canon EOS R7", .fullFloat)).estimate == r50.estimate, "another model: untouched")
        #expect(book.key(for: r50).description.hasSuffix("|Canon EOS R50|fullFloat"))
        #expect(book.key(.fitDecode, sizeClass: .upTo26MP).description == "fitDecode|le26MP|B|P", "kinds without a variant keep their key")
    }

    @Test("The admit line carries the footprint the fit test used (re-read after an eviction request), so the replay recomputes the same verdict")
    func admitLogsDecisionFootprint() {
        let p = S07Policy()
        p.footprint.set(900 << 20)
        let lane = p.context                       // what the lane read before `select`
        // The eviction handler frees memory: the governor then sees 500 MiB.
        let footprint = p.footprint
        p.scheduler.setEvictionHandler { footprint.set(500 << 20) }
        let job = p.job(7, .userExport, estimate: ResourceEstimate(residentBytes: 1_000_000_000, observed: false), kind: .exportItem)
        guard case .admit(let id, let reason) = p.scheduler.select([job], running: nil, context: lane) else {
            Issue.record("not admitted")
            return
        }
        #expect(id == 7 && reason == .isolation)
        let grant = p.scheduler.grant(job, reason: reason, context: lane)
        #expect(grant.footprintAtGrant == 500 << 20, "not the pre-eviction 900 MiB")
        #expect(p.sink.named("admit").last?.footprint == 500 << 20)
        p.scheduler.complete(grant, outcome: .completed, now: p.clock.now)
    }

    @Test("The SP0 export boundary: critical pressure waits; otherwise the engine's admission, then the lane's own 5 GiB fit test (lease 10)")
    func exportBoundaryDefersToTheEngine() {
        let p = S07Policy()
        let item = ExportItemDescriptor(jobID: JobID(), itemID: 0, attempt: 0, width: 6960, height: 4640, format: .tiff,
                                        encoderIdentity: "fake", encoderResidentBytes: 0, outputEstimateBytes: 1, cameraModel: "Canon EOS R7")
        // Over 3 GiB with the item's estimate, but inside the lane's 5 GiB export fit test (need + 64 MiB reserve):
        // the boundary applies no 3 GiB test. (Before lease 10 this used 2 GB, which the lane itself declines —
        // the gap that hung S06 RU-1; ExportFitAuthorityTests pins it.)
        var lane = p.scheduler.refine(HeavyJobDescriptor.export(item))
        lane.jobClass = .userExport
        let footprint = ExportLimits.performancePhaseExportBudgetBytes - lane.estimate.peakBytes - AdmissionBudget.standard.reserveInteractiveBytes
        #expect(footprint + lane.estimate.peakBytes > ExportLimits.performancePhaseEditingBudgetBytes)
        p.footprint.set(footprint)
        #expect(p.scheduler.exportBoundary(item, interim: { _ in .admitted }) == .admitted, "no second fit test against 3 GiB")
        #expect(p.scheduler.exportBoundary(item, interim: { _ in .wait(footprintBytes: 1, estimateBytes: 2) }) == .wait(footprintBytes: 1, estimateBytes: 2))
        // Warning: an item whose need was never observed (an isolation job) waits at the boundary, visibly;
        // once its camera model and precision have an observed need it goes on to the engine's admission.
        p.pressure.simulate(.warning)
        if case .wait = p.scheduler.exportBoundary(item, interim: { _ in .admitted }) {} else { Issue.record("an unobserved item waits at warning") }
        #expect(p.sink.named("decline").last?.detail?["safePoint"] == "SP0" && p.sink.named("decline").last?.estimateObserved == false)
        let descriptor = HeavyJobDescriptor.export(item)
        p.estimates.record(p.estimates.key(for: descriptor), observedDelta: 3_000_000_000, estimate: descriptor.estimate)
        #expect(p.scheduler.exportBoundary(item, interim: { _ in .admitted }) == .admitted, "observed: the export continues at warning if it fits")
        p.pressure.simulate(.critical)
        if case .wait = p.scheduler.exportBoundary(item, interim: { _ in .admitted }) {} else { Issue.record("critical must wait") }
    }

    @Test("A background admission right after the 1 s idle window is preceded by its `resume` in the log (no admission inside a logged hold)")
    func resumeIsLoggedBeforeTheAdmissionItAllows() {
        let p = S07Policy()
        let bulk = p.job(1, .bulkPreviewBuild, estimate: ResourceEstimate(residentBytes: 100, observed: true), kind: .previewDecode)
        p.scheduler.noteInteraction(.navigation)
        #expect(p.sink.named("pause").count == 1)
        #expect(p.scheduler.select([bulk], running: nil, context: p.context) == .wait(reason: .paused, headID: 1))
        // 1.0005 s later: the hold has run out, the scheduled expiry (1.01 s) has not logged it yet.
        p.clock.advance(1.0005)
        #expect(p.admit([bulk])?.job.id == 1)
        let events = p.sink.all.map(\.event)
        let resume = events.lastIndex(of: "resume"), admit = events.lastIndex(of: "admit")
        #expect(resume != nil && admit != nil && resume! < admit!, "\(events)")
        #expect(p.sink.named("admit").last?.holds == [])
    }

    @Test("Review F1: a queued job that changes class (the lane's demote or promote) changes in the policy's queue and is logged")
    func reclassificationIsFollowed() {
        let p = S07Policy()
        let estimate = ResourceEstimate(residentBytes: 100, observed: true)
        let decode = p.job(1, .activeFit, estimate: estimate, kind: .fitDecode)
        let export = p.job(2, .userExport, estimate: estimate, kind: .exportItem)
        p.scheduler.enqueued(decode)
        p.scheduler.enqueued(export)
        // The user navigated away: the lane demotes the abandoned active decode to a prefetch.
        p.clock.advance(0.2)
        let demoted = p.job(1, .nearbyPrefetch, age: 0.2, estimate: estimate, kind: .fitDecode)
        p.scheduler.reclassified(demoted, from: .activeFit, now: p.clock.now)
        let change = p.sink.named("reclassify").last
        #expect(change?.id == 1 && change?.jobClass == JobClass.nearbyPrefetch.rawValue && change?.rank == JobClass.nearbyPrefetch.heavyRank)
        #expect(change?.detail?["from"] == JobClass.activeFit.rawValue)
        // The export goes first by priority, and the admission's logged queue shows job 1 as the prefetch
        // it is now (the replay's S4 saw an active fit passed over before this fix).
        guard case .admit(let id, let reason) = p.scheduler.select([demoted, export], running: nil, context: p.context) else {
            Issue.record("not admitted")
            return
        }
        #expect(id == 2 && reason == .priority)
        let grant = p.scheduler.grant(export, reason: reason, context: p.context)
        let logged = p.sink.named("admit").last?.queue?.first { $0.id == 1 }
        #expect(logged?.jobClass == JobClass.nearbyPrefetch.rawValue, "\(String(describing: logged))")
        p.scheduler.complete(grant, outcome: .completed, now: p.clock.now)
        // Wanted again: promoted back, logged again; a job the policy does not hold is ignored.
        let promoted = p.job(1, .activeFit, age: 0.2, estimate: estimate, kind: .fitDecode)
        p.scheduler.reclassified(promoted, from: .nearbyPrefetch, now: p.clock.now)
        #expect(p.sink.named("reclassify").count == 2 && p.sink.named("reclassify").last?.jobClass == JobClass.activeFit.rawValue)
        p.scheduler.reclassified(p.job(99, .activeFit), from: .nearbyPrefetch, now: p.clock.now)
        #expect(p.sink.named("reclassify").count == 2)
    }
}
