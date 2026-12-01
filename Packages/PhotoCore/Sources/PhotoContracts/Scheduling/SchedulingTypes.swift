import Foundation
import PhotoDomain

/// The process's memory-pressure level (document 26 "UI, command and render flow"). Moved here
/// from `RenderService.swift` (S07 brief 2.3): one ``MemoryPressureLevel`` is published by the
/// central `MemoryPressureCoordinator`, which merges the OS signal, the soft footprint level and
/// (UI-test launches only, labeled) a simulated level (S07 brief 2.5; ADR-044 item 3).
public enum MemoryPressureLevel: String, Sendable, Hashable, Codable, Comparable, CaseIterable {
    case normal
    /// Evict unleased materialized surfaces, pause prefetch and background preview building.
    case warning
    /// Also drop the neighbors' leases; admit no new heavy job except a fitting active fit.
    case critical

    public var rank: Int {
        switch self {
        case .normal: 0
        case .warning: 1
        case .critical: 2
        }
    }

    public static func < (lhs: MemoryPressureLevel, rhs: MemoryPressureLevel) -> Bool { lhs.rank < rhs.rank }
}

/// The executors S07 puts behind one policy and one ledger (S07 brief 2.1). Only `heavy` holds
/// the heavy lease; the others are counted and reported.
public enum SchedulerLane: String, Sendable, Hashable, Codable, CaseIterable {
    /// One thread, exactly one running job (the heavy lease): CIRAWFilter, full-resolution
    /// bands, export render + encode + verify, preview-build decodes.
    case heavy = "H"
    /// Serial file I/O (import discovery, hash, copy, registration reads; export finalize).
    case file = "F"
    /// Library thumbnail decodes (2 slots, LIFO).
    case thumbnail = "T"
    /// Interactive graph renders (1 in flight, 1 pending; ≤ 2 command buffers in the GPU gate).
    case interactive = "I"
    /// The rendered-preview disk-cache writer (1 pending write).
    case diskWriter = "W"
    /// The catalog writer (GRDB's serial writer; not scheduled by S07, C7-11).
    case catalog = "C"
}

/// Job classes, highest priority first for the heavy lane (S07 brief 2.2; docs/23:48), plus the
/// file-lane classes, which never hold the heavy lease (C7-2).
public enum JobClass: String, Sendable, Hashable, Codable, CaseIterable {
    /// The active photo's inspection and fit decode.
    case activeFit = "interactive.activeFit"
    /// The active photo's 100 % bands (one user-visible request however many bands, C7-3).
    case activeFull = "interactive.activeFull"
    /// One export item per lease (S06 hook F).
    case userExport = "userJob.export"
    /// Two neighbors, fit only, after 250 ms idle.
    case nearbyPrefetch = "nearby.prefetch"
    /// One background preview-build item per lease (ADR-044).
    case bulkPreviewBuild = "bulk.previewBuild"
    /// Lane F: import discovery and items.
    case fileImport = "io.import"
    /// Lane F: export finalize (flush, accept point, rename, folder flush; S06 hook I).
    case fileExportFinalize = "io.exportFinalize"
    /// Backup copy and verification I/O (its own worker; reported, never paused by S07).
    case fileBackup = "io.backup"
    /// Develop's light file checks (stat, resolve; its own worker, C7-15).
    case fileDevelop = "io.develop"
    /// Any other dedicated blocking worker (restore, migration, storage cleanup, export source checks).
    case fileOther = "io.other"

    public var lane: SchedulerLane {
        switch self {
        case .activeFit, .activeFull, .userExport, .nearbyPrefetch, .bulkPreviewBuild: .heavy
        case .fileImport, .fileExportFinalize, .fileBackup, .fileDevelop, .fileOther: .file
        }
    }

    /// Heavy-lane order: equal to the S04 lane priority values for the classes S04 had, so the
    /// policy makes the S04 choice when no user or bulk job is queued (S07 brief 2.7).
    public var heavyRank: Int {
        switch self {
        case .activeFit: 0
        case .activeFull: 1
        case .userExport: 2
        case .nearbyPrefetch: 3
        case .bulkPreviewBuild: 4
        case .fileImport, .fileExportFinalize, .fileBackup, .fileDevelop, .fileOther: 100
        }
    }

    /// Counts toward the fairness streak (one per user-visible request, C7-3).
    public var isInteractive: Bool { self == .activeFit || self == .activeFull }
    /// Ages toward the 2 s fairness boost (docs/26:66). Background previews never do (C7-4).
    public var isExplicitUserJob: Bool { self == .userExport }
    /// Paused at memory warning; needs `footprint ≤ normal-edit target` to be admitted.
    public var isBackground: Bool { self == .nearbyPrefetch || self == .bulkPreviewBuild }

    /// The class of a legacy heavy-lane priority value (S04 call sites without a descriptor).
    public init(priority: Int) {
        switch priority {
        case ...0: self = .activeFit
        case 1: self = .activeFull
        case 2: self = .userExport
        case 3: self = .nearbyPrefetch
        default: self = .bulkPreviewBuild
        }
    }

    public init(_ priority: DecodePriority) {
        self.init(priority: priority.rawValue)
    }
}

/// What one heavy job does (EstimateBook keys, signposts and the decision log).
public enum HeavyJobKind: String, Sendable, Hashable, Codable, CaseIterable {
    case inspect
    case fitDecode
    /// Full-resolution preparation (admission and the lazy provider image).
    case fullPrepare
    case fullBand
    case exportItem
    case previewInspect
    case previewDecode
    /// S17c: one automatic lateral-CA estimate (OP-CA-AUTO-1): the full-resolution ring tiles decoded
    /// as regions (E-CA arm B) or the fit surface analyzed (arm A), then the CPU fit.
    case autoCAEstimate
    /// A heavy-lane job submitted without a descriptor (tests, legacy call sites).
    case other
}

/// The resources one heavy job may need at its peak (S07 brief 2.4; docs/26:68). Bytes are a
/// physical-footprint delta over the footprint at grant time.
public struct ResourceEstimate: Sendable, Hashable, Codable {
    public var residentBytes: Int
    public var scratchBytes: Int
    public var retainedBytes: Int
    public var diskBytes: Int64
    public var gpu: Bool
    /// True when the value comes from an observed peak for this kind and size class (a measured
    /// seed or an `EstimateBook` observation). False → the job runs in isolation (docs/26:68).
    public var observed: Bool

    public init(residentBytes: Int, scratchBytes: Int = 0, retainedBytes: Int = 0, diskBytes: Int64 = 0, gpu: Bool = true,
                observed: Bool) {
        self.residentBytes = max(0, residentBytes)
        self.scratchBytes = max(0, scratchBytes)
        self.retainedBytes = max(0, retainedBytes)
        self.diskBytes = max(0, diskBytes)
        self.gpu = gpu
        self.observed = observed
    }

    /// No measurable demand (legacy descriptors, tests).
    public static let negligible = ResourceEstimate(residentBytes: 0, gpu: false, observed: true)

    /// Resident plus scratch: the peak delta the fit test adds to the current footprint.
    public var peakBytes: Int { residentBytes + scratchBytes }

    // MARK: Seeds (S07 brief 2.4, measured where stated)

    /// The seed of a heavy job kind for a source of `pixels` native pixels (PhotoImaging builds
    /// descriptors with it; the policy refines it from observed peaks):
    /// - fit and preview decodes: 28 B per native pixel (27.5 B measured, D850 45.4 MP; observed);
    /// - full-resolution band: 715 MB peak measured for the R7 (≈ 22 B/px; observed for the R7 class);
    /// - inspection: a header parse inside the fit-decode measurement (64 MiB allowance);
    /// - export items come from S06's descriptor (unobserved until the first measured item).
    public static func seed(_ kind: HeavyJobKind, pixels: Int, budget: AdmissionBudget = .standard) -> ResourceEstimate {
        let pixels = max(0, pixels)
        switch kind {
        case .inspect, .previewInspect:
            return ResourceEstimate(residentBytes: 64 << 20, gpu: false, observed: true)
        case .fitDecode, .previewDecode:
            return ResourceEstimate(residentBytes: pixels * budget.decodeBytesPerNativePixel, gpu: true, observed: true)
        case .fullPrepare:
            return ResourceEstimate(residentBytes: 0, gpu: false, observed: true)
        case .fullBand:
            let r7Class = SourceSizeClass(pixels: pixels) == .from26To36MP
            return ResourceEstimate(residentBytes: pixels * 22, gpu: true, observed: r7Class)
        case .exportItem:
            return ResourceEstimate(residentBytes: 0, gpu: true, observed: false)
        case .autoCAEstimate:
            // S17c: unmeasured (E-CA records time and footprint in phase 2): not observed, so the
            // policy runs it in isolation until an observation exists (docs/26:68).
            return ResourceEstimate(residentBytes: 64 << 20, gpu: true, observed: false)
        case .other:
            return .negligible
        }
    }

    /// S06's export estimate (hook G) as a scheduling seed (unobserved until measured).
    public static func exportSeed(_ item: ExportItemDescriptor) -> ResourceEstimate {
        ResourceEstimate(
            residentBytes: item.estimate.residentBytes, scratchBytes: item.estimate.scratchBytes, retainedBytes: item.estimate.retainedBytes,
            diskBytes: item.estimate.diskBytes, gpu: item.estimate.gpu, observed: false
        )
    }
}

/// The identity of one estimate in the `EstimateBook` (kind, size class, OS build, provider).
public struct EstimateKey: Sendable, Hashable, Codable, CustomStringConvertible {
    public let kind: HeavyJobKind
    public let sizeClass: SourceSizeClass?
    public let osBuild: String
    public let providerVersion: String
    /// What else the need depends on (export: camera model and render precision; S06 measured
    /// 39–118 B per pixel across bodies and precisions). Nil for kinds without one.
    public let variant: String?

    public init(kind: HeavyJobKind, sizeClass: SourceSizeClass?, osBuild: String, providerVersion: String, variant: String? = nil) {
        self.kind = kind
        self.sizeClass = sizeClass
        self.osBuild = osBuild
        self.providerVersion = providerVersion
        self.variant = variant
    }

    public var description: String {
        "\(kind.rawValue)|\(sizeClass?.rawValue ?? "any")|\(osBuild)|\(providerVersion)" + (variant.map { "|\($0)" } ?? "")
    }
}

/// Everything the policy needs about one heavy job (S07 brief 2.3). Never a path: `job8` is an
/// opaque 8-character identity (a job ID or a source-hash prefix) for the logs.
public struct HeavyJobDescriptor: Sendable, Hashable {
    public var jobClass: JobClass
    public let kind: HeavyJobKind
    public let sizeClass: SourceSizeClass?
    public var estimate: ResourceEstimate
    /// The job is one native call that cannot stop part-way (flagged on the grant, docs/23:39).
    public let noninterruptible: Bool
    /// The user-visible request this job belongs to (an open's source, a 100 % materialization):
    /// consecutive interactive jobs with the same key count once toward the streak (C7-3).
    public let requestKey: String?
    public let job8: String
    /// The estimate's variant (``EstimateKey/variant``): export items carry `model|precision`.
    public var estimateVariant: String?

    public init(jobClass: JobClass, kind: HeavyJobKind, sizeClass: SourceSizeClass? = nil, estimate: ResourceEstimate,
                noninterruptible: Bool, requestKey: String? = nil, job8: String = "", estimateVariant: String? = nil) {
        self.jobClass = jobClass
        self.kind = kind
        self.sizeClass = sizeClass
        self.estimate = estimate
        self.noninterruptible = noninterruptible
        self.requestKey = requestKey
        self.job8 = String(job8.prefix(8))
        self.estimateVariant = estimateVariant
    }

    /// The descriptor of an export item (S06 hook G): class `userJob.export`, S06's estimate as
    /// the seed, the noninterruptible provider render flagged.
    public static func export(_ item: ExportItemDescriptor) -> HeavyJobDescriptor {
        HeavyJobDescriptor(jobClass: .userExport, kind: .exportItem, sizeClass: item.sizeClass, estimate: .exportSeed(item),
                           noninterruptible: item.hasNoninterruptibleStage, requestKey: nil, job8: item.jobID.description,
                           estimateVariant: exportVariant(model: item.cameraModel, precision: item.renderPrecision,
                                                          stage: item.hasOutputStage, rendered: item.renderedSource,
                                                          tiled: item.renderPath == .tiled))
    }

    /// The estimate variant of an export item: the need differs per camera model and render
    /// precision (S06 review F1), so observations are never mixed across them. Batch B1-D: items
    /// that run the output stage (S21b resize and output sharpening, S21c watermark) are a variant
    /// of their own, so a plain export is never judged by what an enlargement needed, nor the reverse.
    /// Batch B1-E: so are items whose source is a rendered file (S19d-1): a JPEG names the camera
    /// of that body's RAW files and needs far less than they do.
    /// ADR-102: a tiled item is its own population too (its need is a fraction of a whole-frame item's).
    public static func exportVariant(model: String?, precision: ExportRenderPrecision, stage: Bool = false, rendered: Bool = false,
                                     tiled: Bool = false) -> String {
        "\(model ?? "unknown")|\(precision.rawValue)" + (rendered ? "|rendered" : "") + (stage ? "|stage" : "") + (tiled ? "|tiled" : "")
    }

    /// A heavy-lane job submitted with only a priority value (S04 call sites, tests).
    public static func legacy(priority: Int) -> HeavyJobDescriptor {
        HeavyJobDescriptor(jobClass: JobClass(priority: priority), kind: .other, estimate: .negligible, noninterruptible: true)
    }
}

/// One job waiting on the heavy lane.
public struct QueuedHeavyJob: Sendable, Hashable {
    /// The lane's job identity (FIFO order within a class).
    public let id: UInt64
    public let descriptor: HeavyJobDescriptor
    /// Seconds since boot (`CLOCK_UPTIME_RAW`) when it was enqueued.
    public let enqueuedAt: TimeInterval

    public init(id: UInt64, descriptor: HeavyJobDescriptor, enqueuedAt: TimeInterval) {
        self.id = id
        self.descriptor = descriptor
        self.enqueuedAt = enqueuedAt
    }
}

/// Why a job was admitted (logged on every `admit`; the verifier replays the rule from it).
public enum AdmissionReason: String, Sendable, Hashable, Codable {
    case priority
    case fairnessStreak = "fairness.streak"
    case fairnessAge = "fairness.age"
    case isolation
}

/// Why nothing (or a given job) was admitted.
public enum DeclineReason: String, Sendable, Hashable, Codable {
    case noFit
    case paused
    case pressure
    case isolation
}

/// The policy's answer at one heavy admission point (S07 brief 2.2).
public enum AdmissionDecision: Sendable, Hashable {
    /// Run this job now.
    case admit(id: UInt64, reason: AdmissionReason)
    /// Remove this job without running it (a prefetch that cannot run now: S04's declined
    /// prefetch). Its caller receives `cancelled`.
    case drop(id: UInt64, reason: DeclineReason)
    /// Admit nothing; re-evaluate when a lease is released, a hold or pressure changes, or 250 ms pass.
    case wait(reason: DeclineReason, headID: UInt64?)
}

/// The inputs of one decision besides the queue (injected in tests).
public struct AdmissionContext: Sendable, Hashable {
    public let footprintBytes: Int
    public let pressure: MemoryPressureLevel
    /// Seconds since boot.
    public let now: TimeInterval

    public init(footprintBytes: Int, pressure: MemoryPressureLevel, now: TimeInterval) {
        self.footprintBytes = footprintBytes
        self.pressure = pressure
        self.now = now
    }
}

/// The heavy lease of one admitted job (held until its closure returns; never preempted).
public struct ResourceGrant: Sendable, Hashable {
    public let jobID: UInt64
    public let descriptor: HeavyJobDescriptor
    public let reason: AdmissionReason
    public let enqueuedAt: TimeInterval
    public let grantedAt: TimeInterval
    public let footprintAtGrant: Int

    public init(jobID: UInt64, descriptor: HeavyJobDescriptor, reason: AdmissionReason, enqueuedAt: TimeInterval, grantedAt: TimeInterval,
                footprintAtGrant: Int) {
        self.jobID = jobID
        self.descriptor = descriptor
        self.reason = reason
        self.enqueuedAt = enqueuedAt
        self.grantedAt = grantedAt
        self.footprintAtGrant = footprintAtGrant
    }

    public var waitSeconds: Double { max(0, grantedAt - enqueuedAt) }
}

/// How a heavy job's closure ended.
public enum HeavyJobOutcome: String, Sendable, Hashable, Codable {
    case completed
    case cancelled
    case failed
}

/// The heavy-admission policy (S07 brief 2.3, C7-5): implemented by PhotoApplication's
/// `WorkScheduler`, called by PhotoImaging's heavy lane. Synchronous and lock-based, because the
/// lane thread calls it under its own `NSCondition` (lock order: lane, then policy; the policy
/// never calls back into the lane while holding its own lock).
public protocol HeavyAdmissionPolicy: AnyObject, Sendable {
    /// The footprint, pressure and time of a decision made now.
    func currentContext() -> AdmissionContext
    /// The decision at one admission point. Side effects are limited to bookkeeping, logging and
    /// (for an isolation job that does not fit yet) one eviction request.
    func select(_ queued: [QueuedHeavyJob], running: ResourceGrant?, context: AdmissionContext) -> AdmissionDecision
    /// The descriptor with its estimate refined from observed peaks (called once at enqueue).
    func refine(_ descriptor: HeavyJobDescriptor) -> HeavyJobDescriptor
    /// Records the admission chosen by `select` (streak, signposts, interval maximum) and returns the grant.
    func grant(_ job: QueuedHeavyJob, reason: AdmissionReason, context: AdmissionContext) -> ResourceGrant
    /// The grant's closure returned (observed footprint delta, estimate refinement, `estimateExceeded`).
    func complete(_ grant: ResourceGrant, outcome: HeavyJobOutcome, now: TimeInterval)
    func enqueued(_ job: QueuedHeavyJob)
    /// A queued job that has not started changed class (the lane's promote or demote: an abandoned
    /// active decode becomes a prefetch, a prefetch that is wanted now becomes active). `job` carries
    /// the new class. The policy's own queue and its decision log must follow (review F1: the log
    /// listed abandoned decodes as active).
    func reclassified(_ job: QueuedHeavyJob, from previous: JobClass, now: TimeInterval)
    /// A queued job left the lane without running (task cancelled, or dropped by `select`).
    func removedBeforeStart(_ job: QueuedHeavyJob, reason: String, now: TimeInterval)
    /// Cooperative cancellation requested by the policy (critical pressure: prefetch and bulk
    /// work stop at their next safe point, S07 brief 2.5).
    func shouldYield(_ grant: ResourceGrant) -> Bool
    /// The lane registers how to wake it (a hold, pressure or estimate changed).
    func attachLane(wake: @escaping @Sendable () -> Void)
}

/// This process's physical footprint (`proc_pid_rusage` RUSAGE_INFO_V4; implemented by
/// PhotoImaging, injected so tests can script it).
public protocol ProcessFootprintReader: Sendable {
    /// `ri_phys_footprint`.
    func physicalFootprint() -> Int
    /// `ri_lifetime_max_phys_footprint`.
    func lifetimeMaximumFootprint() -> Int
    /// `ri_interval_max_phys_footprint`. The macOS 27 SDK exposes no public reset of the interval
    /// (C7-14, phase-1 check: no `proc_reset_footprint_interval` in the public headers), so the
    /// in-app 4 Hz sampler takes the per-job maximum; this value is recorded as is.
    func kernelIntervalMaximumFootprint() -> Int
    /// `ri_diskio_bytesread` / `ri_diskio_byteswritten`.
    func diskIO() -> (bytesRead: UInt64, bytesWritten: UInt64)
}

/// The admission constants shared by the S04 in-job admission and S07's governor ("same
/// constants", S07 brief 2.7), so they cannot drift apart.
public struct AdmissionBudget: Sendable, Hashable, Codable {
    /// The physical-footprint limit (document 26: FAIL above 3 GiB; ADR-106: 8 GiB for now).
    public var budgetBytes: Int
    /// S04: an active decode is refused when, after eviction, less than this is left under the budget.
    public var refusalMarginBytes: Int
    /// The normal-edit target (docs/07: ≤ 2 GB): background work never starts above it.
    public var normalEditTargetBytes: Int
    /// S04: peak footprint a cold fit decode adds per native pixel (27.5 B measured, D850).
    public var decodeBytesPerNativePixel: Int
    /// S04: sources above this evict first and are never prefetched.
    public var largeSourcePixels: Int
    /// Room kept for the interactive lane while a non-interactive job runs (two presentation
    /// frames of a large canvas). The active fit surface is already part of the footprint.
    public var reserveInteractiveBytes: Int
    /// Extra margin on a non-interactive admission. 0 by design: estimates already carry 10 %
    /// over the observed peak, and S06's interim admission had none (deviation from the brief's
    /// proposed 512 MiB, recorded in the S07 report).
    public var admissionMarginBytes: Int
    /// ADR-079 item 2: one export item may use up to its own budget while it holds the heavy lease
    /// (no other heavy work runs then; ADR-106: 12 GiB, was 5). Every other class keeps
    /// `budgetBytes` (ADR-106: 8 GiB, was 3).
    public var exportBudgetBytes: Int

    public init(budgetBytes: Int = ExportLimits.editingMemoryBudgetBytes, refusalMarginBytes: Int = 512 << 20, normalEditTargetBytes: Int = 2_000_000_000,
                decodeBytesPerNativePixel: Int = 28, largeSourcePixels: Int = 40_000_000, reserveInteractiveBytes: Int = 64 << 20,
                admissionMarginBytes: Int = 0, exportBudgetBytes: Int = ExportLimits.exportMemoryBudgetBytes) {
        self.budgetBytes = budgetBytes
        self.refusalMarginBytes = refusalMarginBytes
        self.normalEditTargetBytes = normalEditTargetBytes
        self.decodeBytesPerNativePixel = decodeBytesPerNativePixel
        self.largeSourcePixels = largeSourcePixels
        self.reserveInteractiveBytes = reserveInteractiveBytes
        self.admissionMarginBytes = admissionMarginBytes
        self.exportBudgetBytes = exportBudgetBytes
    }

    /// The footprint limit of one job class (ADR-079; ADR-106: exports 12 GiB, everything else 8 GiB).
    public func budgetBytes(for jobClass: JobClass) -> Int {
        jobClass == .userExport ? exportBudgetBytes : budgetBytes
    }

    /// The one fit computation of every non-interactive heavy admission (S07 brief 2.4):
    ///
    ///     fits ⇔ footprint + peak + reserveInteractive ≤ budget(jobClass) − admissionMargin
    ///
    /// Used by the heavy-lane policy (`ResourceGovernor`) and, for an export item, by the SP0 boundary
    /// before the item enters the lane (B1-A lease 10, 2026-10-24): the engine's interim admission
    /// (`footprint + need ≤ 5 GiB`, no reserve) admitted an item the lane then declined `noFit` for 35
    /// min, 5 MB over inside a 64 MiB window, with no "Waiting for memory" on the row.
    public func nonInteractiveFit(footprint: Int, peakBytes: Int, jobClass: JobClass) -> NonInteractiveFit {
        let need = footprint + peakBytes + reserveInteractiveBytes
        let limit = budgetBytes(for: jobClass) - admissionMarginBytes
        return NonInteractiveFit(fits: need <= limit, needBytes: need, limitBytes: limit)
    }

    public static let standard = AdmissionBudget()
}

/// The answer of ``AdmissionBudget/nonInteractiveFit(footprint:peakBytes:jobClass:)``.
public struct NonInteractiveFit: Sendable, Hashable {
    public let fits: Bool
    public let needBytes: Int
    public let limitBytes: Int
}
