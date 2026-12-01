import Foundation
import os
import PhotoApplication
import PhotoContracts

/// Thread-safe numbers the main actor publishes for the sampler (thumbnail lane T).
final class ThumbnailGauge: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (inFlight: 0, queued: 0, cacheBytes: 0, decodes: 0))

    func update(inFlight: Int, queued: Int, cacheBytes: Int, decodes: Int) {
        state.withLock { $0 = (inFlight, queued, cacheBytes, decodes) }
    }

    func snapshot() -> (inFlight: Int, queued: Int, cacheBytes: Int, decodes: Int) {
        state.withLock { $0 }
    }
}

/// `app-metrics.jsonl` at 1 Hz (S07 brief 4.2; docs/35:23, C7-6), **only** under the UI-test
/// guard, next to `frames.jsonl` and `scheduler.jsonl`. Every line carries the kernel's lifetime
/// maximum footprint and the in-app sampler's interval maximum since the previous line (the
/// external 0.25 s `footprint_sampler.py` stays the peak oracle: 1 Hz alone missed a 3.30 GB peak,
/// docs/14:31). The harness's own `metrics.jsonl` keeps its name; the verifier checks that the
/// app's lifetime maximum ≤ the external one.
///
/// `@unchecked Sendable`: the handle, the timer and the previous I/O counters are used only on
/// the sampler's serial queue.
final class AppMetricsSampler: @unchecked Sendable {
    struct Sources: Sendable {
        let footprint: any ProcessFootprintReader
        let scheduler: WorkScheduler
        let pressure: MemoryPressureCoordinator
        let render: any DevelopRenderService
        let thumbnails: ThumbnailGauge
        let interactive: RenderPipelineGauge
        let thumbnailCacheLimitBytes: Int
    }

    private let queue = DispatchQueue(label: "app.truongroom.metrics", qos: .utility)
    private let handle: FileHandle
    private let sources: Sources
    private let encoder = JSONEncoder()
    private var timer: (any DispatchSourceTimer)?

    init(folder: URL, sources: Sources) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "app-metrics.jsonl", directoryHint: .notDirectory)
        if !FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) {
            FileManager.default.createFile(atPath: file.path(percentEncoded: false), contents: nil)
        }
        handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        self.sources = sources
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
    }

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in self?.sample() }
        timer.resume()
        self.timer = timer
    }

    func flush() {
        queue.sync { try? handle.synchronize() }
    }

    // MARK: One line

    struct Line: Encodable {
        struct Pressure: Encodable {
            let os: String
            let soft: String
            let simulated: String?
            let effective: String
        }

        struct Lanes: Encodable {
            struct Thumbnail: Encodable { let inFlight: Int; let queued: Int }
            struct Interactive: Encodable { let inFlight: Int; let pending: Int; let started: Int; let superseded: Int }
            struct Writer: Encodable { let pending: Int; let dropped: Int; let awaited: Int }
            struct Catalog: Encodable { let queued: Int; let queueAgeMs: Double; let maxQueueAgeMs: Double }
            let H: HeavyLaneSnapshot
            let F: [FileLaneSnapshot]
            let T: Thumbnail
            let I: Interactive
            let W: Writer
            let C: Catalog
        }

        struct GPU: Encodable { let inFlightBuffers: Int; let peakInFlight: Int }
        struct Leases: Encodable { let fitPinned: Int; let fullSurfaceBytes: Int; let poolFree: Int }
        struct Caches: Encodable {
            let fitBytes: Int
            let fitLimitBytes: Int
            let thumbBytes: Int
            let thumbLimitBytes: Int
            let diskBytes: Int64
            let diskQuota: Int64
        }
        struct IO: Encodable { let bytesRead: UInt64; let bytesWritten: UInt64 }

        let t: Double
        let wall: Double
        let physFootprint: Int
        let lifetimeMaxPhysFootprint: Int
        /// The in-app 4 Hz sampler's maximum since the previous line (never null here).
        let intervalMaxSinceLast: Int
        let intervalMaxSource: String
        /// `ri_interval_max_phys_footprint` as the kernel reports it (no public reset, C7-14).
        let kernelIntervalMax: Int
        let pressure: Pressure
        let thermalState: String
        let lowPower: Bool
        let lanes: Lanes
        let gpu: GPU
        let leases: Leases
        let caches: Caches
        let io: IO
        let jobs: [JobProgressSnapshot]
        let estimates: Int
    }

    private func sample() {
        let s = sources
        let now = SchedulerClock.now()
        let footprint = s.footprint.physicalFootprint()
        let intervalMax = max(s.scheduler.takeMetricsIntervalMaximum(), footprint)
        let pressure = s.pressure.snapshot()
        let stats = s.render.statistics()
        let thumbs = s.thumbnails.snapshot()
        let interactive = s.interactive.snapshot()
        let commits = CommitQueueGauge.shared.snapshot(now: now)
        let io = s.footprint.diskIO()
        let line = Line(
            t: now, wall: Date().timeIntervalSince1970, physFootprint: footprint,
            lifetimeMaxPhysFootprint: s.footprint.lifetimeMaximumFootprint(), intervalMaxSinceLast: intervalMax,
            intervalMaxSource: "in-app 4 Hz sampler", kernelIntervalMax: s.footprint.kernelIntervalMaximumFootprint(),
            pressure: Line.Pressure(os: pressure.os.rawValue, soft: pressure.soft.rawValue, simulated: pressure.simulated?.rawValue,
                                    effective: pressure.effective.rawValue),
            thermalState: Self.thermal(ProcessInfo.processInfo.thermalState), lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
            lanes: Line.Lanes(
                H: s.scheduler.heavySnapshot(), F: FileLane.registered().map { $0.snapshot(now: now) },
                T: .init(inFlight: thumbs.inFlight, queued: thumbs.queued),
                I: .init(inFlight: interactive.inFlight, pending: interactive.pending, started: interactive.started,
                         superseded: interactive.superseded),
                W: .init(pending: stats.diskPendingWrites, dropped: stats.droppedDiskWrites, awaited: stats.diskAwaitedWrites),
                C: .init(queued: commits.queued, queueAgeMs: commits.oldestAgeMs, maxQueueAgeMs: commits.maxAgeMs)
            ),
            gpu: Line.GPU(inFlightBuffers: stats.inFlightCommandBuffers, peakInFlight: stats.peakInFlightCommandBuffers),
            leases: Line.Leases(fitPinned: stats.pinnedEntries, fullSurfaceBytes: stats.fullSurfaceBytes, poolFree: stats.presentationPoolTextures),
            caches: Line.Caches(fitBytes: stats.fitCacheBytes, fitLimitBytes: stats.fitCacheLimitBytes, thumbBytes: thumbs.cacheBytes,
                                thumbLimitBytes: s.thumbnailCacheLimitBytes, diskBytes: stats.diskCacheBytes, diskQuota: stats.diskCacheQuotaBytes),
            io: Line.IO(bytesRead: io.bytesRead, bytesWritten: io.bytesWritten),
            jobs: s.scheduler.jobSnapshots(), estimates: s.scheduler.estimates.snapshot().count
        )
        guard var data = try? encoder.encode(line) else { return }
        data.append(0x0a)
        try? handle.write(contentsOf: data)
    }

    static func thermal(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }
}
