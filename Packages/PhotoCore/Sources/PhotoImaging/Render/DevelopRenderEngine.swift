import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import Metal
import os
import PhotoContracts
import PhotoDomain

/// The S04 Develop renderer (implements `DevelopRenderService`): CIRAWFilter inspection and
/// materialization on the heavy lane, the immutable fit-surface LRU, full-resolution bands,
/// graph v1 on the GPU, placeholder frames and the rendered-preview disk cache.
///
/// Concurrency (S04 brief section 4.3; documents 20/26):
/// - one heavy lane thread for every CIRAWFilter call, priority active fit > active full
///   band > prefetch, never preempted;
/// - one Metal command queue shared by both Core Image contexts and the canvas;
/// - at most two command buffers in flight (`MetalRenderContext.gate`);
/// - no main-actor work, no `waitUntilCompleted` outside the heavy lane.
///
/// `@unchecked Sendable`: all mutable state is in `Protected` boxes; framework objects that
/// are not thread-safe (CIRAWFilter, CIFilter) never leave the lane job that creates them.
public final class DevelopRenderEngine: DevelopRenderService, RenderDeviceProvider, @unchecked Sendable {
    public struct Configuration: Sendable {
        public var kernelLibraryURL: URL?
        public var fitLongEdge: Int = 2560
        public var fitCacheLimitBytes: Int = MaterializedPreviewCache.defaultLimitBytes
        /// A full-resolution surface is admitted for the whole image only up to this size
        /// (R7: 258 MB); larger classes materialize the visible region ± margin (brief 3.1).
        public var fullSurfaceAdmissionBytes: Int = 300_000_000
        public var bandRows: Int = 512
        /// Pre-decode admission (S04 review; S07 owns general admission): sources above this
        /// many native pixels (45 MP Tier B bodies) evict unleased surfaces first and are never
        /// prefetched (every decode uses a short-lived Core Image context).
        public var largeSourcePixels: Int = AdmissionBudget.standard.largeSourcePixels
        /// The physical-footprint limit (document 26's 3 GiB; ADR-106: 8 GiB for now). S07: the
        /// admission constants come from the shared ``AdmissionBudget`` ("same constants").
        public var memoryBudgetBytes: Int = AdmissionBudget.standard.budgetBytes
        /// One export item's budget while it holds the heavy lane (ADR-079 item 2; ADR-106: 12 GiB); only
        /// `admitExport` uses it, every other path keeps `memoryBudgetBytes`.
        public var exportMemoryBudgetBytes: Int = ExportLimits.exportMemoryBudgetBytes
        /// Peak footprint a cold fit decode adds per native pixel: 27.5 B measured for a
        /// 45.4 MP NIKON D850 (fit-decode-peak.json), rounded up.
        public var decodeBytesPerNativePixel: Int = AdmissionBudget.standard.decodeBytesPerNativePixel
        /// No decode starts when, after eviction, less than this is left under the budget.
        public var admissionRefusalMarginBytes: Int = AdmissionBudget.standard.refusalMarginBytes
        /// ADR-091 item 2: how long an active fit or full-resolution decode waits on the heavy lane
        /// for memory after eviction before it fails with a transient error.
        public var admissionWaitSeconds: Double = 10
        /// ADR-091: while waiting, admission is re-checked at least this often even without a
        /// wake (memory that Core Image or Metal returns on its own schedule has no event).
        public var admissionRecheckSeconds: Double = 0.25
        /// ADR-143: the exposure node runs as `trExposure` (it names ``PhotoImagingKernels/rgbHandoffFormat``); a
        /// built-in CIColorMatrix cannot name an output format, so in the half-float Develop context its output was
        /// stored as half before a following kernel (detail band, Dehaze) read it (ΔE00 up to 0.17 against export).
        /// The two executions give the same float32 result (S04 B1: "the kernel fallback path gives the same exact
        /// result as CIColorMatrix"), so exports are unchanged.
        public var exposureExecution: DevelopGraph.ExposureExecution = .kernel
        /// Thumbnail and preview sizes written after an accurate EV 0 render (docs 20/34).
        public var storedPreviewLongEdges: [Int] = [2560, 1024, 256]
        /// S08: what the canvas shows during a drag on a provider-stage control (Temperature,
        /// Tint). The one place the E-WB-DRAG arm is chosen; callers never name it.
        public var providerDragStrategy: ProviderDragStrategy = .selected
        /// S08: the white balance selector's patch edge in source pixels (operator sheet 1.3).
        public var pickerPatchSourcePixels: Int = WhiteBalancePatchSampler.patchSourcePixels
        /// S04b: **test only** (the composition root sets it under the UI-test guard only): the
        /// provider reports this simulated decoder offer, as an OS update that changes a camera's
        /// default decoder would. Nil in every normal launch.
        public var decoderOfferSimulation: DecoderOfferSimulation?
        /// S18a: the camera looks this copy of the app can render (the bundled manifest and, under the
        /// UI-test guard only, a test-launch folder: ADR-083 item 2). The composition root supplies it;
        /// the default has no look, so only Apple native renders.
        public var cameraLookStore: CameraLookStore = .empty

        /// The bundled compute kernels (PhotoImagingCompute.metallib); by default next to the
        /// Core Image kernel library, where Scripts/compile-metal.sh writes it.
        public var computeLibraryURL: URL?
        /// S17c: the folder in the app's Caches for automatic lateral-CA estimates (nil: memory only).
        public var autoCACacheDirectory: URL?

        public init(kernelLibraryURL: URL?, computeLibraryURL: URL? = nil) {
            self.kernelLibraryURL = kernelLibraryURL
            self.computeLibraryURL = computeLibraryURL
                ?? kernelLibraryURL?.deletingLastPathComponent().appending(path: MetalRenderContext.computeLibraryName)
        }
    }

    public let configuration: Configuration
    let context: MetalRenderContext
    let provider: CIRAWFilterProvider
    /// S19d-1 (ADR-047): the RAW adapter and the ImageIO rendered provider behind one registry.
    /// Inspection picks the provider by the file's ImageIO type; decodes by the recorded ID.
    let registry: SourceProviderRegistry
    let lane: HeavyLane
    /// The S07 heavy-admission policy (nil: the S04 lane rule, tests and the durability host).
    let policy: (any HeavyAdmissionPolicy)?
    /// ADR-091 item 5: this process's footprint for every admission decision (the real
    /// `proc_pid_rusage` reader by default; tests that are not about memory inject a fake).
    /// Measurements and evidence keep reading the real footprint.
    let footprintReader: any ProcessFootprintReader
    /// ADR-091 item 2: where an active decode waits for memory, and who hears about it.
    let admissionWaiter: MemoryAdmissionWaiter
    static let decodeSignposts = OSSignposter(subsystem: "app.truongroom.TruongRoom", category: "decode")
    static let renderSignposts = OSSignposter(subsystem: "app.truongroom.TruongRoom", category: "render")
    let fitCache: MaterializedPreviewCache
    let pool: PresentationTexturePool
    let kernels: PhotoImagingKernels?
    /// Why the kernels are unavailable (the diagnostic then reports itself unavailable).
    public let kernelError: PhotoError?
    let diskCache: RenderedPreviewDiskCache?
    let digester: any ContentDigester
    private let previewReader = FilePreviewReader()
    private let placeholderQueue = DispatchQueue(label: "app.truongroom.imaging.placeholders", qos: .userInitiated)
    /// S09: histogram readbacks and binning (utility; one at a time).
    private let histogramQueue = DispatchQueue(label: "app.truongroom.imaging.histogram", qos: .utility)
    /// S09: the 8-entry LRU of tone analysis images (reconstructible).
    let analysisCache = ToneAnalysisCache()
    /// S09b: refined fit frames, the refinement queue and counters (Refine/FitRefinement.swift).
    let refine = FitRefineState()
    /// S08: resolved (overridden) inspections, the drag-preview session and their counters
    /// (`Operators/WhiteBalance.swift`).
    let providerStage = Protected(ProviderStageState())
    /// S13: the sharpening mask statistic's cache, queue and counters (`Operators/SharpenAnalysis.swift`).
    let sharpenAnalysis = SharpenAnalysisStore()
    /// S14: Clarity's analysis coefficients (analysis node v2; `Operators/DetailBandAnalysis.swift`).
    let clarityAnalysis = ClarityAnalysisStore()
    /// ADR-130: Dehaze's analysis fields, keyed by the slot input (`Operators/DehazeGraph.swift`).
    let dehazeAnalysisStore = DehazeAnalysisStore()
    /// ADR-144: the Whites anchor's blocks (analysis kind `.whitesAnchor`; `Operators/WhitesAnchor.swift`).
    let whitesAnchors = WhitesAnchorStore()
    /// S17c: automatic lateral-CA estimates (`Cache/AnalysisCache.swift`, `Optics/AutoCARendering.swift`).
    let autoCAStore: AutoCAEstimateStore
    let autoCAInflight = Protected([AutoCAEstimateKey: Task<AutoCAEstimate, Error>]())

    /// One shared in-flight fit decode and the callers waiting for it (S08 review, phase-2 item 1).
    private struct InflightFit {
        let task: Task<SurfaceLease, Error>
        let ticket: LaneTicket
        var priority: DecodePriority
        var interest = SharedDecodeInterest()
        /// Set when the last waiting caller gave the decode up (its task was cancelled). A caller
        /// that joined afterwards and receives `cancelled` issues the decode again.
        let abandoned = Protected(false)
    }

    /// How often one `materializeFit` call issues an abandoned shared decode again.
    static let fitDecodeReissueLimit = 2
    /// S18a: the look store and the look textures built from it (`Operators/CameraLook.swift`), passed
    /// to every graph call. A recipe's look is served only by the exact bytes it names.
    public let cameraLooks: CameraLookRenderResources

    private struct FullState {
        let key: MaterializedPreviewCache.Key
        let token: UUID
        let lease: SurfaceLease
        let region: PixelRect
        /// ADR-140 (P3b-1): the scene tap X₀ of the same region, bands and token (nil: no recipe asked for it).
        var scene: (lease: SurfaceLease, configuration: SceneTapConfiguration)? = nil
        let bandsTotal: Int
        var bandsDone = 0
        var visibleReady = false
        var visibleSeconds: Double?
        var remaining: Task<Void, Never>?
    }

    private struct State {
        var inspections: [MaterializedPreviewCache.Key: SourceInspection] = [:]
        /// S04b: the inspections of pinned decoders that are offered but not the default (and of
        /// pins found unavailable), per source, orientation and version.
        var pinnedInspections: [PinnedDecoderInspection.Key: SourceInspection] = [:]
        /// ADR-101: inspections whose configuration carries a recipe's recorded built-in lens correction,
        /// per base configuration hash and value (bounded; reconstructible).
        var builtInInspections: [BuiltInLensKey: SourceInspection] = [:]
        var inflightFit: [MaterializedPreviewCache.Key: InflightFit] = [:]
        var full: FullState?
        var fullCancelRequestedAt: TimeInterval?
        /// Full-resolution bands executing on the lane right now (0 or 1: one lane).
        var bandsRunning = 0
        /// A large decode was admitted and is running: prefetches are declined meanwhile.
        var admissionPause = false
        var displaySpaces: [String: CGColorSpace] = [:]
        var statistics = RenderStatistics()
        /// ADR-140 (P3b-1): sources a render needed the scene tap for (their next fit and 100 % decodes produce X₀ too;
        /// bounded, reconstructible) and the scene-tap fit decodes in flight.
        var sceneWanted: Set<SHA256Digest> = []
        var inflightScene: [MaterializedPreviewCache.Key: Task<SurfaceLease, Error>] = [:]
        var sceneStatistics = SceneTapStatistics()
    }

    /// ADR-140 (P3b-1, A-H4): the scene tap's lifecycle counters (engine-internal; tests and reports read them).
    struct SceneTapStatistics: Sendable, Hashable {
        /// Fit decodes of X₀ alone (y₀ was cached) and fit decodes of the y₀/X₀ pair from one filter.
        var sceneFitDecodes = 0
        var pairFitDecodes = 0
        /// Full-resolution X₀ bands rendered.
        var sceneFullBands = 0
        /// Frames rendered with a scene-stage node: with the scene tap, and in the oracle form.
        var framesWithSceneTap = 0
        var fallbackFrames = 0
    }

    var sceneTapStatistics: SceneTapStatistics { state.withLock { $0.sceneStatistics } }

    private let state = Protected(State())
    /// S06 interim export admission (brief 3.3): while an export job had to evict to fit, prefetch
    /// is declined (until the job ends, `endExportAdmission`). S07 replaces this with its policy.
    let exportAdmissionPause = Protected(false)
    /// Bytes of Metal surfaces the current export item allocated (review F1: the lane waits for
    /// them to leave the footprint after the item).
    let exportItemGPUBytes = Protected(0)
    /// Observed export need per camera model (review F1) and the item being rendered.
    let exportNeedBook = ExportNeedBook()
    let exportItemFacts = Protected<ExportNeedBook.Item?>(nil)
    /// ADR-102 identity qualification only (tests): forces an export render's path. Nil in production.
    let exportPathOverride = Protected<ExportPathOverride?>(nil)
    /// How long the lane waited for released export surfaces (instrumentation; M5 records it).
    struct ExportReleaseStatistics: Sendable {
        var items = 0
        var totalSeconds = 0.0
        var maximumSeconds = 0.0
        var timeouts = 0
    }
    let exportReleaseStatistics = Protected(ExportReleaseStatistics())

    public init(
        configuration: Configuration, digester: any ContentDigester, diskCache: RenderedPreviewDiskCache?,
        policy: (any HeavyAdmissionPolicy)? = nil, footprint: any ProcessFootprintReader = RusageFootprintReader()
    ) throws(PhotoError) {
        self.configuration = configuration
        self.policy = policy
        cameraLooks = CameraLookRenderResources(store: configuration.cameraLookStore)
        footprintReader = footprint
        let waiter = MemoryAdmissionWaiter()
        admissionWaiter = waiter
        // A policy wake (pressure, holds, estimates) and a cancelled job's task wake a decode
        // waiting for memory too (ADR-091 item 2).
        lane = HeavyLane(name: "app.truongroom.imaging.heavy", policy: policy, notify: { waiter.wake() })
        self.digester = digester
        self.diskCache = diskCache
        context = try MetalRenderContext(computeLibraryURL: configuration.computeLibraryURL)
        registry = SourceProviderRegistry(renderContext: context, simulation: configuration.decoderOfferSimulation)
        provider = registry.raw
        fitCache = MaterializedPreviewCache(limitBytes: configuration.fitCacheLimitBytes)
        autoCAStore = AutoCAEstimateStore(directory: configuration.autoCACacheDirectory)
        pool = PresentationTexturePool(context: context)
        if let url = configuration.kernelLibraryURL {
            do {
                kernels = try PhotoImagingKernels(metallibURL: url)
                kernelError = nil
            } catch {
                kernels = nil
                kernelError = error
            }
        } else {
            kernels = nil
            kernelError = PhotoError(.resourceUnavailable, safeDiagnostic: "no imaging kernel library was supplied")
        }
    }

    public var metalDevice: any MTLDevice { context.device }
    public var commandQueue: any MTLCommandQueue { context.queue }
    public var rawProvider: any RawProvider { provider }

    /// Stops the heavy lane thread (tests).
    public func shutdown() {
        lane.stop()
    }

    /// S07: the policy's eviction step (isolation, or a job that does not fit yet): unleased fit
    /// surfaces and pooled presentation textures, the same as S04's admission eviction.
    public func evictReconstructibleCaches() {
        fitCache.evictUnleased()
        pool.removeAll()
        refine.cache.removeAll()
        state.withLock { $0.statistics.admissionEvictions += 1 }
        Self.decodeSignposts.emitEvent("evictReconstructible")
        admissionWaiter.wake()
    }

    /// The heavy-lane descriptor of one job (S07 brief 2.3): class from the priority, the kind's
    /// seed estimate (refined by the policy), and the user-visible request it belongs to (C7-3).
    func jobDescriptor(_ kind: HeavyJobKind, priority: DecodePriority, pixels: Int, requestKey: String?) -> HeavyJobDescriptor {
        let budget = AdmissionBudget(
            budgetBytes: configuration.memoryBudgetBytes, refusalMarginBytes: configuration.admissionRefusalMarginBytes,
            decodeBytesPerNativePixel: configuration.decodeBytesPerNativePixel, largeSourcePixels: configuration.largeSourcePixels
        )
        return HeavyJobDescriptor(
            jobClass: JobClass(priority), kind: kind, sizeClass: pixels > 0 ? SourceSizeClass(pixels: pixels) : nil,
            estimate: .seed(kind, pixels: pixels, budget: budget), noninterruptible: true, requestKey: requestKey, job8: requestKey ?? ""
        )
    }

    /// The request key of an open of `source` (its inspection and fit decode count once).
    static func openRequestKey(_ source: RawSourceHandle) -> String {
        "open-" + String(source.sourceHash.hex.prefix(12))
    }

    /// Inspections are found by source and orientation (they produce the configuration). S04b:
    /// this is the default inspection; a handle's pin selects from it (``cachedInspection(for:)``).
    static func inspectionKey(_ source: RawSourceHandle) -> MaterializedPreviewCache.Key {
        MaterializedPreviewCache.Key(sourceHash: source.sourceHash, orientation: source.orientation.rawValue)
    }

    /// Surfaces are found by source, orientation and decode configuration hash.
    static func fitKey(_ source: RawSourceHandle, configHash: SHA256Digest?) -> MaterializedPreviewCache.Key {
        MaterializedPreviewCache.Key(sourceHash: source.sourceHash, orientation: source.orientation.rawValue, configHash: configHash)
    }

    private func fitKey(_ source: RawSourceHandle) -> MaterializedPreviewCache.Key {
        // S04b: a pinned decoder that is not offered (or not inspected yet) has no surface.
        guard let configHash = cachedInspection(for: source)?.configHash else {
            return MaterializedPreviewCache.Key(sourceHash: source.sourceHash, orientation: -1)
        }
        return Self.fitKey(source, configHash: configHash)
    }

    /// S08: the surface key of the source decoded with these provider overrides (the hash of
    /// the resolved configuration). With no override it is the As-Shot key above. A provider
    /// that cannot apply the overrides has no such surface: the key then matches nothing.
    func fitKey(_ source: RawSourceHandle, overrides: ProviderOverrides) -> MaterializedPreviewCache.Key {
        guard !overrides.isEmpty else { return fitKey(source) }
        guard let base = cachedInspection(for: source), let resolved = try? resolvedInspection(base, overrides: overrides) else {
            return MaterializedPreviewCache.Key(sourceHash: source.sourceHash, orientation: -1)
        }
        return Self.fitKey(source, configHash: resolved.configHash)
    }

    // MARK: Inspection

    /// S04b: the inspection that renders `source` with its handle's decoder pin
    /// (``PinnedDecoderInspection``): the default one, the pinned decoder's own, or the
    /// unavailable one; nil until inspected.
    ///
    /// ADR-101: the handle's recorded built-in lens correction (from the recipe it renders) is applied
    /// on top (``applyingBuiltInLensCorrection(_:value:)``): its own configuration, hash and surfaces.
    public func cachedInspection(for source: RawSourceHandle) -> SourceInspection? {
        pinResolvedCachedInspection(for: source).map { applyingBuiltInLensCorrection($0, value: source.builtInLensCorrection) }
    }

    /// The cached inspection that renders `source` with its decoder pin (before ADR-101's recorded value).
    private func pinResolvedCachedInspection(for source: RawSourceHandle) -> SourceInspection? {
        state.withLock { state in
            guard let base = state.inspections[Self.inspectionKey(source)] else { return nil }
            switch PinnedDecoderInspection.resolve(base: base, pin: source.decoderPin) {
            case .ready(let inspection): return inspection
            case .needsPinned(let version): return state.pinnedInspections[PinnedDecoderInspection.key(source, version: version)]
            }
        }
    }

    /// The inspection that renders `source` (S04b: with its handle's decoder pin). The default
    /// inspection first (cached per source); then, for a pinned decoder that is offered but not
    /// the default, the provider's inspection of that decoder (one more heavy-lane job, cached).
    public func inspect(_ source: RawSourceHandle, decoderSelection: String, priority: DecodePriority) async throws -> SourceInspection {
        if let cached = cachedInspection(for: source) { return cached }
        let base = try await inspectDefault(source.unpinned, decoderSelection: decoderSelection, priority: priority)
        guard case .needsPinned(let version) = PinnedDecoderInspection.resolve(base: base, pin: source.decoderPin) else {
            return cachedInspection(for: source) ?? applyingBuiltInLensCorrection(base, value: source.builtInLensCorrection)
        }
        // The provider that made the default inspection (S19d-1: a rendered file has one decoder,
        // so only a camera RAW recipe's pin gets here; the registry keeps the rule in one place).
        let provider: any SurfaceProvider = registry.provider(id: base.inspection.providerID) ?? self.provider
        let kind: HeavyJobKind = priority == .previewBuild ? .previewInspect : .inspect
        let job = jobDescriptor(kind, priority: priority, pixels: source.declaredWidth * source.declaredHeight,
                                requestKey: Self.openRequestKey(source))
        let raw = try await lane.run(priority: priority.rawValue, descriptor: job) { _ -> RawInspection? in
            let interval = Self.decodeSignposts.beginInterval("inspectPinned")
            defer { Self.decodeSignposts.endInterval("inspectPinned", interval) }
            return provider.inspect(source, decoderVersion: version)
        }
        let result = try PinnedDecoderInspection.sourceInspection(raw, version: version, base: base) { inspection in
            try makeSourceInspection(inspection, source: source, decoderSelection: RecipeProviderConfig.pinnedSelection)
        }
        state.withLock { state in
            if state.pinnedInspections.count > 1024 { state.pinnedInspections.removeAll() }
            state.pinnedInspections[PinnedDecoderInspection.key(source, version: version)] = result
        }
        return applyingBuiltInLensCorrection(result, value: source.builtInLensCorrection)
    }

    /// ADR-101: the key of an inspection with a recorded built-in lens correction.
    struct BuiltInLensKey: Hashable {
        let baseConfigHash: SHA256Digest
        let value: Bool
    }

    /// ADR-101: `inspection` with the recipe's recorded built-in lens correction in its configuration
    /// (``DecodeConfig/with(builtInLensCorrection:)``) and that configuration's own hash, so its surfaces
    /// are keyed apart from the provider default's. nil `value` (a recipe recorded none), an inspection
    /// without a configuration (undecodable, an unavailable pin) or a rendered file: unchanged.
    func applyingBuiltInLensCorrection(_ inspection: SourceInspection, value: Bool?) -> SourceInspection {
        guard let value, let config = inspection.config, let baseHash = inspection.configHash,
              config.providerID != ImageIORenderedProvider.identifier
        else { return inspection }
        let key = BuiltInLensKey(baseConfigHash: baseHash, value: value)
        if let cached = state.withLock({ $0.builtInInspections[key] }) { return cached }
        let derived = config.with(builtInLensCorrection: value)
        // The base configuration encoded (it has a hash); one Boolean more cannot make it fail. Should it
        // ever, the photo is undecodable (visible), never decoded without its recorded value.
        let hash = (try? derived.encoded()).map { digester.sha256(of: $0) }
        let result = SourceInspection(
            inspection: inspection.inspection, config: hash == nil ? nil : derived, configHash: hash,
            declaredSizeMismatch: inspection.declaredSizeMismatch, orientationMismatch: inspection.orientationMismatch,
            unavailableDecoder: inspection.unavailableDecoder
        )
        state.withLock { state in
            if state.builtInInspections.count > 4096 { state.builtInInspections.removeAll() }
            state.builtInInspections[key] = result
        }
        return result
    }

    /// The default inspection of a source (S04; the handle's pin is ignored).
    private func inspectDefault(_ source: RawSourceHandle, decoderSelection: String, priority: DecodePriority) async throws -> SourceInspection {
        if let cached = state.withLock({ $0.inspections[Self.inspectionKey(source)] }) { return cached }
        let registry = self.registry
        let kind: HeavyJobKind = priority == .previewBuild ? .previewInspect : .inspect
        let job = jobDescriptor(kind, priority: priority, pixels: source.declaredWidth * source.declaredHeight,
                             requestKey: Self.openRequestKey(source))
        let inspection = try await lane.run(priority: priority.rawValue, descriptor: job) { _ in
            let interval = Self.decodeSignposts.beginInterval("inspect")
            defer { Self.decodeSignposts.endInterval("inspect", interval) }
            // RAW or rendered, by the type ImageIO reads from the file (header only).
            return registry.inspect(source)
        }
        let result = try makeSourceInspection(inspection, source: source, decoderSelection: decoderSelection)
        state.withLock { state in
            if state.inspections.count > 4096 { state.inspections.removeAll() }
            state.inspections[Self.inspectionKey(source)] = result
        }
        return result
    }

    func makeSourceInspection(_ inspection: RawInspection, source: RawSourceHandle, decoderSelection: String) throws -> SourceInspection {
        guard inspection.decodability.isDecodable else {
            return SourceInspection(inspection: inspection, config: nil, configHash: nil, declaredSizeMismatch: false, orientationMismatch: false)
        }
        let config = DecodeConfig(
            sourceHash: source.sourceHash, inspection: inspection, decoderSelection: decoderSelection,
            osRawIdentity: OSRawIdentity.current, orientation: source.orientation.rawValue
        )
        let hash = digester.sha256(of: try config.encoded())
        return SourceInspection(
            inspection: inspection, config: config, configHash: hash,
            declaredSizeMismatch: inspection.nativeWidth != source.declaredWidth || inspection.nativeHeight != source.declaredHeight,
            orientationMismatch: inspection.providerOrientation != source.orientation.rawValue
        )
    }

    // MARK: Fit surfaces

    public func hasFitSurface(for source: RawSourceHandle) -> Bool {
        fitCache.contains(fitKey(source))
    }

    public func hasFitSurface(for source: RawSourceHandle, overrides: ProviderOverrides) -> Bool {
        fitCache.contains(fitKey(source, overrides: overrides))
    }

    public func materializeFit(_ source: RawSourceHandle, inspection: SourceInspection, priority: DecodePriority) async throws -> BufferDescriptor {
        let key = Self.fitKey(source, configHash: inspection.configHash)
        if let hit = fitCache.lookup(key) { return hit.lease.descriptor }
        guard let config = inspection.config, let configHash = inspection.configHash else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "this RAW cannot be decoded by the provider")
        }
        let longEdge = configuration.fitLongEdge
        guard let provider = registry.provider(id: config.providerID) else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "no provider is registered for this decode configuration")
        }
        let cache = fitCache
        let overridden = !config.overrides.isEmpty
        var reissues = 0
        while true {
            let (task, ticket, abandoned): (Task<SurfaceLease, Error>, LaneTicket, Protected<Bool>) = state.withLock { state in
                if var existing = state.inflightFit[key] {
                    // Join the shared decode: this caller's interest is counted, so another
                    // caller's cancel cannot take the decode away from it.
                    existing.interest.join(priority)
                    if priority < existing.priority { existing.priority = priority }
                    state.inflightFit[key] = existing
                    return (existing.task, existing.ticket, existing.abandoned)
                }
                let ticket = LaneTicket()
                let lane = self.lane
                let pixels = inspection.inspection.nativeWidth * inspection.inspection.nativeHeight
                let job = jobDescriptor(.fitDecode, priority: priority, pixels: pixels, requestKey: Self.openRequestKey(source))
                let task = Task<SurfaceLease, Error> { [weak self] in
                    let engine = self
                    return try await lane.run(priority: priority.rawValue, ticket: ticket, descriptor: job) { isCancelled in
                        // Admission runs on the lane, right before the decode (one decode at a time).
                        // ADR-091: an active decode that does not fit waits here; it stops waiting
                        // when cancelled or when its last active caller left (demoted to prefetch).
                        let large = try engine?.admit(
                            pixels: pixels, priority: priority, sourceHash: source.sourceHash, isCancelled: isCancelled,
                            currentPriority: { engine?.inflightFitPriority(key: key, ticket: ticket) }
                        ) ?? false
                        defer { if large { engine?.endLargeAdmission() } }
                        let interval = Self.decodeSignposts.beginInterval("fitDecode")
                        defer { Self.decodeSignposts.endInterval("fitDecode", interval) }
                        // ADR-140 (P3b-1): a source whose renders need the scene tap gets y₀ and X₀ from one configured
                        // filter (bit-identical to two decodes, P3a); X₀ enters the LRU paired with y₀'s key.
                        if let raw = provider as? CIRAWFilterProvider, let engine, let scene = engine.wantedSceneTap(source, inspection: inspection) {
                            let pair = try raw.decodeFitWithSceneTap(source, config: config, configHash: configHash, scene: scene, longEdge: longEdge)
                            cache.insertSceneTap(pair.scene, inspection: inspection, for: SceneTap.cacheKey(source, scene: scene), pairedWith: key)
                            engine.state.withLock { $0.sceneStatistics.pairFitDecodes += 1 }
                            return pair.render
                        }
                        return try provider.decodeFit(source, config: config, configHash: configHash, longEdge: longEdge, ephemeralContext: true)
                    }
                }
                var entry = InflightFit(task: task, ticket: ticket, priority: priority)
                entry.interest.join(priority)
                state.inflightFit[key] = entry
                return (task, ticket, entry.abandoned)
            }
            lane.promote(ticket, to: priority.rawValue)
            do {
                let lease = try await withTaskCancellationHandler {
                    try await task.value
                } onCancel: {
                    // Only a prefetch gives up shared work. An abandoned active decode (the user
                    // navigated away) still fills the cache, but at prefetch priority, so the new
                    // active photo's jobs go first; promotion restores it if it is wanted again.
                    // S08: a decode with a provider override that was superseded (a newer white
                    // balance was asked for) is given up too: a queued one never runs; a running
                    // native call finishes and its surface stays in the LRU (undo finds it).
                    // S08 review (phase 2): all of that only when no other caller still waits for
                    // this decode (`SharedDecodeInterest`).
                    self.leaveFitDecode(key: key, ticket: ticket, task: task, priority: priority,
                                        givesUpWhenAlone: priority == .prefetch || overridden)
                }
                cache.insert(lease, inspection: inspection, for: key)
                state.withLock { state in
                    if state.inflightFit[key]?.ticket === ticket { state.inflightFit[key] = nil }
                    if priority == .prefetch { state.statistics.prefetchDecodes += 1 } else { state.statistics.fitDecodes += 1 }
                    if overridden { state.statistics.overrideFitDecodes += 1 }
                }
                return lease.descriptor
            } catch {
                state.withLock { state in
                    if state.inflightFit[key]?.ticket === ticket { state.inflightFit[key] = nil }
                }
                // The shared decode was given up by its last other caller before this one joined
                // it (undo, then redo of the same white balance while the decode was still
                // queued): this caller still wants the surface, so the decode is issued again.
                // A cancel of this caller itself, a declined prefetch or a scheduler yield is not
                // this case and is thrown as before.
                if reissues < Self.fitDecodeReissueLimit, !Task.isCancelled, (error as? PhotoError)?.code == .cancelled,
                   abandoned.withLock({ $0 }) {
                    reissues += 1
                    state.withLock { $0.statistics.fitDecodeReissues += 1 }
                    if let hit = fitCache.lookup(key) { return hit.lease.descriptor }
                    continue
                }
                throw error
            }
        }
    }

    /// A caller of a shared fit decode stops waiting (its task was cancelled).
    private func leaveFitDecode(
        key: MaterializedPreviewCache.Key, ticket: LaneTicket, task: Task<SurfaceLease, Error>, priority: DecodePriority,
        givesUpWhenAlone: Bool
    ) {
        let decision: SharedDecodeInterest.Leave? = state.withLock { state in
            guard var entry = state.inflightFit[key], entry.ticket === ticket else { return nil }
            let decision = entry.interest.leave(priority, givesUpWhenAlone: givesUpWhenAlone, current: entry.priority)
            switch decision {
            case .kept(let demoteTo):
                if let demoteTo { entry.priority = demoteTo }
            case .abandon:
                entry.abandoned.withLock { $0 = true }
            case .demoteToPrefetch:
                entry.priority = .prefetch
            }
            state.inflightFit[key] = entry
            return decision
        }
        // ADR-091: a decode waiting for memory re-checks whether it is still wanted.
        if decision != nil { admissionWaiter.wake() }
        switch decision {
        case .abandon?:
            task.cancel()
        case .demoteToPrefetch?:
            lane.demote(ticket, to: DecodePriority.prefetch.rawValue)
        case .kept(let demoteTo)?:
            if let demoteTo { lane.demote(ticket, to: demoteTo.rawValue) }
        case nil:
            // The decode already ended or the engine was reset: nothing is waiting on this entry.
            break
        }
    }

    /// The current priority of the shared fit decode `ticket` (nil when it is no longer in flight):
    /// an active decode whose last active caller left is demoted to prefetch (ADR-091: it stops
    /// waiting for memory then, as a prefetch would be declined).
    func inflightFitPriority(key: MaterializedPreviewCache.Key, ticket: LaneTicket) -> DecodePriority? {
        state.withLock { state in
            guard let entry = state.inflightFit[key], entry.ticket === ticket else { return nil }
            return entry.priority
        }
    }

    /// Tests: the callers waiting for the shared in-flight fit decode of this source and
    /// inspection (0 when none is in flight).
    func fitDecodeWaiters(for source: RawSourceHandle, inspection: SourceInspection) -> Int {
        let key = Self.fitKey(source, configHash: inspection.configHash)
        return state.withLock { $0.inflightFit[key]?.interest.count ?? 0 }
    }

    /// Pre-decode admission (minimal guard; S07 owns general admission). Returns whether the
    /// source is large. A prefetch is declined for a large source, while an admitted large
    /// decode runs, or when the estimate does not fit (quietly cancelled; unchanged by ADR-091).
    /// An active decode first evicts unleased fit surfaces and pooled presentation textures; it
    /// starts when this process's footprint plus its own estimate (at least the refusal margin)
    /// fits the budget (ADR-091 item 4; ``admissionFits(footprint:estimate:)``).
    ///
    /// ADR-091 item 2: when it still does not fit, an active fit or full-resolution decode
    /// (`waitsForMemory`) **waits** on the heavy lane (``waitForMemory``) until it fits, is
    /// cancelled (`isCancelled`, or `currentPriority` reports a demotion to prefetch) or the bound
    /// passes; then it fails with a transient `memoryAdmission` error. Other callers (a drag
    /// tick's new session, refinement) are refused at once with the same typed error.
    func admit(
        pixels: Int, priority: DecodePriority, waitsForMemory: Bool = true, sourceHash: SHA256Digest? = nil,
        isCancelled: @Sendable () -> Bool = { false }, currentPriority: @Sendable () -> DecodePriority? = { nil }
    ) throws -> Bool {
        let large = pixels > configuration.largeSourcePixels
        let estimate = pixels * configuration.decodeBytesPerNativePixel
        var footprint = footprintReader.physicalFootprint()
        if priority == .prefetch {
            // Unchanged by ADR-091: a prefetch is declined when its own estimate does not fit.
            let fits = footprint + estimate <= configuration.memoryBudgetBytes
            let paused = state.withLock { $0.admissionPause } || exportAdmissionPause.withLock { $0 }
            if large || paused || !fits {
                state.withLock { $0.statistics.admissionDeclinedPrefetches += 1 }
                Self.decodeSignposts.emitEvent("prefetchDeclined")
                throw PhotoErrorBridge.cancelled()
            }
            return false
        }
        // ADR-091 item 4 (B1-A review item 8): the first check of an active decode is the same rule as
        // the one after eviction, refusal margin included; a small decode that would leave less than the
        // margin evicts (and then waits or is refused) instead of starting.
        if large || !admissionFits(footprint: footprint, estimate: estimate) {
            footprint = evictForAdmission()
            state.withLock { state in
                state.statistics.lastAdmissionFootprintBytes = footprint
                if large { state.admissionPause = true }
            }
            if !admissionFits(footprint: footprint, estimate: estimate) {
                do {
                    guard waitsForMemory else { throw refuseForMemory(footprint: footprint, estimate: estimate, waitedSeconds: 0) }
                    try waitForMemory(estimate: estimate, footprint: footprint, sourceHash: sourceHash, isCancelled: isCancelled,
                                      currentPriority: currentPriority)
                } catch {
                    if large { endLargeAdmission() }
                    throw error
                }
            }
        }
        return large
    }

    /// ADR-091 item 4: an active decode fits when the footprint after eviction plus its own
    /// estimate stays within the budget, and at least the refusal margin is left (the S04 rule,
    /// kept as the floor for small sources). Budget and margin are unchanged (ADR-088.2).
    func admissionFits(footprint: Int, estimate: Int) -> Bool {
        footprint + max(estimate, configuration.admissionRefusalMarginBytes) <= configuration.memoryBudgetBytes
    }

    /// The admission eviction (unleased fit surfaces, pooled presentation textures); returns the
    /// footprint measured after it.
    private func evictForAdmission() -> Int {
        fitCache.evictUnleased()
        pool.removeAll()
        state.withLock { $0.statistics.admissionEvictions += 1 }
        return footprintReader.physicalFootprint()
    }

    /// The typed refusal (ADR-091 items 2 and 4): transient, carrying the footprint at refusal,
    /// the decode's estimate and the budget, and saying it is TruongRoom's own limit.
    private func refuseForMemory(footprint: Int, estimate: Int, waitedSeconds: Double) -> PhotoError {
        let budget = configuration.memoryBudgetBytes
        state.withLock { state in
            state.statistics.admissionRefusals += 1
            state.statistics.lastAdmissionFootprintBytes = footprint
        }
        Self.decodeSignposts.emitEvent("admissionRefusal")
        let mebibyte = 1 << 20
        // Diagnostic only (lab, 2026-10-17): freed large malloc blocks stay in the footprint for a
        // while on macOS 27, so the live heap is recorded beside it.
        let liveHeap = MemoryAdmissionWaiter.liveHeapBytes()
        return PhotoError(
            .resourceUnavailable, detail: .memoryAdmission(footprintBytes: footprint, estimateBytes: estimate, budgetBytes: budget),
            retryability: .transient,
            safeDiagnostic: "TruongRoom memory limit: footprint \(footprint / mebibyte) MiB at refusal (live malloc heap "
                + "\(liveHeap / mebibyte) MiB) plus this decode's estimate \(estimate / mebibyte) MiB does not fit the "
                + "\(budget / mebibyte) MiB editing budget (waited " + String(format: "%.1f", waitedSeconds) + " s)"
        )
    }

    /// ADR-091 item 2: the active decode waits on the heavy lane thread (this job keeps the lane:
    /// one decode at a time) until it fits, is cancelled, or `admissionWaitSeconds` pass. Each
    /// wake (``MemoryAdmissionWaiter``) and each `admissionRecheckSeconds` it evicts what became
    /// unleased and measures again. Every phase is reported to the observer (Develop's
    /// "Waiting for memory…").
    private func waitForMemory(
        estimate: Int, footprint initial: Int, sourceHash: SHA256Digest?, isCancelled: @Sendable () -> Bool,
        currentPriority: @Sendable () -> DecodePriority?
    ) throws {
        let started = MetalRenderContext.now()
        let deadline = started + configuration.admissionWaitSeconds
        var footprint = initial
        let waiter = admissionWaiter
        state.withLock { $0.statistics.admissionWaits += 1 }
        Self.decodeSignposts.emitEvent("admissionWait")
        waiter.report(.waiting, sourceHash: sourceHash, footprintBytes: footprint, estimateBytes: estimate)
        func end(_ phase: MemoryAdmissionWait.Phase) {
            let seconds = MetalRenderContext.now() - started
            state.withLock { state in
                switch phase {
                case .admitted: state.statistics.admissionWaitsAdmitted += 1
                case .cancelled: state.statistics.admissionWaitsCancelled += 1
                case .timedOut: state.statistics.admissionWaitTimeouts += 1
                case .waiting: break
                }
                state.statistics.lastAdmissionWaitSeconds = seconds
                state.statistics.maxAdmissionWaitSeconds = max(state.statistics.maxAdmissionWaitSeconds, seconds)
            }
            waiter.report(phase, sourceHash: sourceHash, footprintBytes: footprint, estimateBytes: estimate)
        }
        var seen = waiter.wakeCount
        while true {
            if isCancelled() || currentPriority() == .prefetch {
                end(.cancelled)
                throw PhotoErrorBridge.cancelled()
            }
            let now = MetalRenderContext.now()
            if now >= deadline {
                end(.timedOut)
                throw refuseForMemory(footprint: footprint, estimate: estimate, waitedSeconds: now - started)
            }
            seen = waiter.wait(after: seen, until: min(deadline, now + configuration.admissionRecheckSeconds))
            if isCancelled() || currentPriority() == .prefetch { continue }
            // A released lease leaves surfaces unleased: evict them, then measure again.
            footprint = evictForAdmission()
            if admissionFits(footprint: footprint, estimate: estimate) {
                state.withLock { $0.statistics.lastAdmissionFootprintBytes = footprint }
                end(.admitted)
                return
            }
        }
    }

    /// The large decode that `admit` paused prefetch for has ended (ADR-091: a decode waiting
    /// for memory re-checks).
    func endLargeAdmission() {
        state.withLock { $0.admissionPause = false }
        admissionWaiter.wake()
    }

    /// ADR-091: see ``DevelopRenderService/addMemoryAdmissionObserver(_:)``.
    public func addMemoryAdmissionObserver(_ observer: @escaping @Sendable (MemoryAdmissionWait) -> Void) -> UUID {
        admissionWaiter.addObserver(observer)
    }

    public func removeMemoryAdmissionObserver(_ id: UUID) {
        admissionWaiter.removeObserver(id)
    }

    /// Tests and fixtures only (C2 stale-frame harness): materializes a deterministic
    /// gradient as the fit surface of `source` (oriented, linear Rec.2020, RGBA16Float) and
    /// caches a matching synthetic inspection, so the real graph, pool, gate and presenter
    /// path run without a RAW decode. Never called by the app: it is SPI (`@_spi(Testing)
    /// import PhotoImaging`), so production callers cannot reach it.
    @_spi(Testing) public func materializeTestPattern(for source: RawSourceHandle, width: Int, height: Int) throws -> SourceInspection {
        let raw = RawInspection(
            providerID: "test-pattern", supportedDecoderVersions: ["test"], defaultDecoderVersion: "test", nativeWidth: width,
            nativeHeight: height, providerOrientation: 1, cameraModelListed: nil, controls: [],
            lensCorrection: LensCorrectionState(supported: false, enabled: false), decodability: .decodable
        )
        let inspection = try makeSourceInspection(raw, source: source, decoderSelection: "test")
        let gradient = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0), "inputPoint1": CIVector(x: CGFloat(width), y: CGFloat(height)),
            "inputColor0": CIColor(red: 0.02, green: 0.1, blue: 0.3), "inputColor1": CIColor(red: 1.4, green: 0.9, blue: 0.2),
        ])?.outputImage?.cropped(to: CGRect(x: 0, y: 0, width: width, height: height)) ?? CIImage.empty()
        let texture = try context.makeSurfaceTexture(width: width, height: height)
        try context.renderProvider(gradient, into: texture)
        let descriptor = BufferDescriptor(
            width: width, height: height, bytesPerRow: width * 8, sourceConfigHash: inspection.configHash ?? source.sourceHash,
            resolutionScale: 1, storageOwner: "PhotoImaging.MaterializedPreviewCache(test pattern)"
        )
        fitCache.insert(SurfaceLease(texture: texture, descriptor: descriptor, fullWidth: width, fullHeight: height),
                        inspection: inspection, for: Self.fitKey(source, configHash: inspection.configHash))
        state.withLock { $0.inspections[Self.inspectionKey(source)] = inspection }
        return inspection
    }

    public func pinSurfaces(for sourceHashes: Set<SHA256Digest>) {
        fitCache.pin(sourceHashes)
        // ADR-091: a lease released (a neighbor left the leased set) may let a waiting decode in.
        admissionWaiter.wake()
    }

    public func handleMemoryPressure(_ level: MemoryPressureLevel) {
        // ADR-091: the effective level changed (it fell, or the evictions below freed memory): a
        // decode waiting for memory re-checks.
        defer { admissionWaiter.wake() }
        switch level {
        case .normal:
            return
        case .warning:
            fitCache.evictUnleased()
            pool.removeAll()
            analysisCache.removeAll()
            refine.cache.removeAll()
            endProviderDrag()
        case .critical:
            fitCache.evictUnleased()
            pool.removeAll()
            analysisCache.removeAll()
            refine.cache.removeAll()
            sharpenAnalysis.removeAll()
            clarityAnalysis.removeAll()
            dehazeAnalysisStore.removeAll()
            whitesAnchors.removeAll()
            autoCAStore.removeMemory()
            endProviderDrag()
            releaseFullResolution()
        }
    }

    // MARK: Full resolution (100%)

    public func fullResolutionStatus() -> FullResolutionStatus? {
        state.withLock { state in
            state.full.map {
                FullResolutionStatus(region: $0.region, bandsDone: $0.bandsDone, bandsTotal: $0.bandsTotal,
                                     visibleReady: $0.visibleReady, visibleSeconds: $0.visibleSeconds)
            }
        }
    }

    /// S09b: the full-resolution surface of `key` when it holds the whole image with every band
    /// rendered (the source of the `full` refinement tier), with the token of the materialization
    /// that made it (a refinement releases only that surface); nil otherwise.
    func wholeFullSurface(for key: MaterializedPreviewCache.Key) -> (lease: SurfaceLease, token: UUID)? {
        state.withLock { state in
            guard let full = state.full, full.key == key, full.visibleReady, full.bandsDone == full.bandsTotal,
                  full.region.x == 0, full.region.y == 0, full.region.width == full.lease.fullWidth,
                  full.region.height == full.lease.fullHeight
            else { return nil }
            return (full.lease, full.token)
        }
    }

    /// ADR-140: X₀ of the whole full-resolution surface ``wholeFullSurface(for:)`` returns (same token, region and bands;
    /// nil when that surface has none or is not whole and complete).
    func wholeFullSceneSurface(for key: MaterializedPreviewCache.Key) -> (lease: SurfaceLease, configuration: SceneTapConfiguration)? {
        guard let whole = wholeFullSurface(for: key) else { return nil }
        return state.withLock { state in
            guard let full = state.full, full.token == whole.token, let scene = full.scene else { return nil }
            return (scene.lease, scene.configuration)
        }
    }

    /// ADR-140: the scene-stage input paired with `lease` of `source` without decoding: X₀ of the 100 % surface when `lease`
    /// is that surface, else the cached fit X₀ when `lease` is the cached fit surface (for analyses that run the graph on a
    /// surface, e.g. the sharpening threshold). Nil: none cached (the stage then takes its oracle form).
    func cachedSceneInput(_ source: RawSourceHandle, pairedWith lease: SurfaceLease) -> SceneStageInput? {
        if let full = state.withLock({ state in state.full.flatMap { $0.lease === lease ? $0.scene : nil } }) {
            return SceneStageInput(hi: context.topDownImage(full.lease.texture), lo: nil, identity: full.configuration.identity)
        }
        let key = DevelopRenderEngine.fitKey(source, configHash: lease.descriptor.sourceConfigHash)
        guard let hit = fitCache.lookup(key), hit.lease === lease, let scene = sceneTapConfiguration(hit.inspection),
              let sceneLease = fitCache.lookup(SceneTap.cacheKey(source, scene: scene))?.lease,
              sceneLease.descriptor.width == lease.descriptor.width, sceneLease.descriptor.height == lease.descriptor.height
        else { return nil }
        return SceneStageInput(hi: context.topDownImage(sceneLease.texture), lo: nil, identity: scene.identity)
    }

    /// Tests only (B1-A review item 2): installs a whole, fully rendered full-resolution surface of
    /// `source` (the test pattern's decode configuration, constant linear `value`) as a
    /// materialization would, and returns its token. SPI, never called by the app.
    @_spi(Testing) public func installTestFullSurface(for source: RawSourceHandle, width: Int, height: Int, value: Float = 0.18) throws -> UUID {
        guard let inspection = cachedInspection(for: source) else {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "materialize the test pattern first")
        }
        let key = Self.fitKey(source, configHash: inspection.configHash)
        let texture = try context.makeSurfaceTexture(width: width, height: height)
        let color = CIImage(color: CIColor(red: CGFloat(value), green: CGFloat(value), blue: CGFloat(value)))
            .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        try context.renderProvider(color, into: texture)
        let descriptor = BufferDescriptor(
            width: width, height: height, bytesPerRow: width * 8, sourceConfigHash: inspection.configHash ?? source.sourceHash,
            resolutionScale: 1, storageOwner: "PhotoImaging.FullResolutionSurface(test)"
        )
        let lease = SurfaceLease(texture: texture, descriptor: descriptor, fullWidth: width, fullHeight: height)
        let token = UUID()
        state.withLock { state in
            var full = FullState(key: key, token: token, lease: lease, region: PixelRect(x: 0, y: 0, width: width, height: height),
                                 bandsTotal: 1)
            full.bandsDone = 1
            full.visibleReady = true
            state.full = full
        }
        return token
    }

    /// Tests only: the token of the current full-resolution surface (nil when none is held).
    @_spi(Testing) public func testFullSurfaceToken() -> UUID? {
        state.withLock { $0.full?.token }
    }

    public func releaseFullResolution() {
        releaseFullResolution(onlyToken: nil)
    }

    /// Releases the full-resolution surface; with a token, only when the surface is still the one
    /// that materialization created (a newer materialization's surface is never released by an
    /// older one that failed).
    func releaseFullResolution(onlyToken: UUID?) {
        let task: Task<Void, Never>? = state.withLock { state in
            guard let full = state.full, onlyToken == nil || full.token == onlyToken else { return nil }
            state.full = nil
            // Band cancel latency (budget ≤ 0.3 s) is the time until no band of the released
            // surface is executing: zero when none is running (a queued band is dropped
            // before it starts), else measured when the running band returns.
            if state.bandsRunning == 0 {
                state.statistics.lastBandCancelSeconds = 0
                state.fullCancelRequestedAt = nil
            } else {
                state.fullCancelRequestedAt = MetalRenderContext.now()
            }
            return full.remaining
        }
        task?.cancel()
        // ADR-091: the 100 % surface's lease is released.
        admissionWaiter.wake()
    }

    // MARK: ADR-140 scene tap (P3b-1)

    /// Whether `values` compile to a scene-stage node (a version-2 post-crop vignette that renders): only then is X₀ decoded.
    static func needsSceneTap(_ values: DevelopValues) -> Bool {
        DevelopGraph.compile(values).contains { $0.slot == .sceneStage && $0.node != nil }
    }

    /// The scene-tap configuration of an inspection's decode configuration: nil without scene data (a rendered file, a
    /// decoder other than 8, an undecodable source), so the scene stage takes its labelled oracle form.
    func sceneTapConfiguration(_ inspection: SourceInspection) -> SceneTapConfiguration? {
        guard let config = inspection.config, let hash = inspection.configHash, config.providerID == CIRAWFilterProvider.identifier,
              registry.provider(id: config.providerID)?.sceneTapSource != nil
        else { return nil }
        return SceneTap.configuration(for: config, configHash: hash, digester: digester)
    }

    /// The scene-tap configuration a decode of `source` should produce with y₀: the source's renders asked for X₀ and it is
    /// not cached yet.
    func wantedSceneTap(_ source: RawSourceHandle, inspection: SourceInspection) -> SceneTapConfiguration? {
        guard state.withLock({ $0.sceneWanted.contains(source.sourceHash) }), let scene = sceneTapConfiguration(inspection),
              !fitCache.contains(SceneTap.cacheKey(source, scene: scene))
        else { return nil }
        return scene
    }

    /// Records that renders of `source` need X₀: its next fit decode is the y₀/X₀ pair and its next 100 % (or refinement)
    /// materialization renders X₀ in the same bands. Callers that materialize for a recipe with a scene-stage node (the fit
    /// refinement, P3b-2) call it before ``materializeFull(_:inspection:visible:)``.
    func markSceneWanted(_ source: RawSourceHandle) {
        state.withLock { state in
            if state.sceneWanted.count > 4096 { state.sceneWanted.removeAll() }
            state.sceneWanted.insert(source.sourceHash)
        }
    }

    /// X₀ at the fit scale for a cached y₀ (`renderKey`): one lane job like a fit decode (admission, cancellation with its
    /// caller), shared by concurrent callers, inserted in the LRU paired with y₀.
    func materializeSceneFit(_ source: RawSourceHandle, inspection: SourceInspection, scene: SceneTapConfiguration,
                             renderKey: MaterializedPreviewCache.Key, priority: DecodePriority) async throws -> SurfaceLease {
        let key = SceneTap.cacheKey(source, scene: scene)
        if let hit = fitCache.lookup(key) { return hit.lease }
        guard let raw = registry.provider(id: CIRAWFilterProvider.identifier)?.sceneTapSource else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "no provider can decode the scene tap")
        }
        let longEdge = configuration.fitLongEdge
        let cache = fitCache
        let task: Task<SurfaceLease, Error> = state.withLock { state in
            if let existing = state.inflightScene[key] { return existing }
            let lane = self.lane
            let pixels = inspection.inspection.nativeWidth * inspection.inspection.nativeHeight
            let job = jobDescriptor(.fitDecode, priority: priority, pixels: pixels, requestKey: Self.openRequestKey(source))
            let task = Task<SurfaceLease, Error> { [weak self] in
                let engine = self
                let lease = try await lane.run(priority: priority.rawValue, descriptor: job) { isCancelled in
                    let large = try engine?.admit(pixels: pixels, priority: priority, sourceHash: source.sourceHash, isCancelled: isCancelled) ?? false
                    defer { if large { engine?.endLargeAdmission() } }
                    if isCancelled() { throw PhotoErrorBridge.cancelled() }
                    guard let lease = try raw.decodeSceneTapFit(source, scene: scene, longEdge: longEdge, ephemeralContext: true) else {
                        throw PhotoError(.unsupportedFormat, safeDiagnostic: "the provider produced no scene tap")
                    }
                    return lease
                }
                cache.insertSceneTap(lease, inspection: inspection, for: key, pairedWith: renderKey)
                engine?.state.withLock { $0.sceneStatistics.sceneFitDecodes += 1 }
                return lease
            }
            state.inflightScene[key] = task
            return task
        }
        defer { state.withLock { state in if state.inflightScene[key] == task { state.inflightScene[key] = nil } } }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    /// The scene-stage input of a request (nil, fallback true: the oracle form, labelled): the paired X₀ of the input's
    /// own surface (fit, or the 100 % region), never another surface's. A drag preview has none (the proxy is not
    /// re-decoded for the scene tap, plan §5.2).
    func sceneInput(for request: RenderRequest, input: Input) async throws -> (input: SceneStageInput?, fallback: Bool) {
        guard !input.isDragPreview else { return (nil, true) }
        let key = fitKey(request.source, overrides: request.values.providerOverrides)
        guard let inspection = fitCache.lookup(key)?.inspection ?? cachedInspection(for: request.source).flatMap({ base in
            try? resolvedInspection(base, overrides: request.values.providerOverrides)
        }), let scene = sceneTapConfiguration(inspection) else { return (nil, true) }
        markSceneWanted(request.source)
        let lease: SurfaceLease
        if input.isFull {
            guard let full = state.withLock({ $0.full?.scene }), full.configuration == scene,
                  full.lease.descriptor.width == input.lease.descriptor.width, full.lease.descriptor.height == input.lease.descriptor.height,
                  full.lease.descriptor.regionOriginX == input.lease.descriptor.regionOriginX,
                  full.lease.descriptor.regionOriginY == input.lease.descriptor.regionOriginY
            else { return (nil, true) }
            lease = full.lease
        } else {
            lease = try await materializeSceneFit(request.source, inspection: inspection, scene: scene, renderKey: key, priority: .activeFit)
        }
        guard lease.descriptor.width == input.lease.descriptor.width, lease.descriptor.height == input.lease.descriptor.height else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the scene tap is not registered with the render surface")
        }
        return (SceneStageInput(hi: context.topDownImage(lease.texture), lo: nil, identity: scene.identity), false)
    }

    /// The text of a frame whose scene stage ran its oracle form (plan §5.3).
    static let sceneFallbackLabel = "vignette approximate (no scene data)"

    public func materializeFull(_ source: RawSourceHandle, inspection: SourceInspection, visible requested: PixelRect) async throws -> FullResolutionStatus {
        try await materializeFull(source, inspection: inspection, visible: requested, releaseOnFailure: false, waitsForMemory: true)
    }

    /// `releaseOnFailure` (S09b refinement): when a visible band fails or is cancelled, the partly
    /// rendered surface is released at once instead of staying allocated until the next
    /// materialization or release (about 258 MB for a 32.3 MP photo). The 100 % view keeps its
    /// S04 behaviour (`false`). `waitsForMemory` (ADR-091 item 2): the 100 % view's decode waits
    /// for memory on the lane; refinement's is refused at once (it falls back to a coarser tier).
    func materializeFull(
        _ source: RawSourceHandle, inspection: SourceInspection, visible requested: PixelRect, releaseOnFailure: Bool,
        waitsForMemory: Bool
    ) async throws -> FullResolutionStatus {
        let key = Self.fitKey(source, configHash: inspection.configHash)
        guard let config = inspection.config, let configHash = inspection.configHash else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "this RAW cannot be decoded by the provider")
        }
        // ADR-140: a surface without the scene tap its source's renders need is materialized again (with X₀).
        let wantsScene = state.withLock { $0.sceneWanted.contains(source.sourceHash) } && sceneTapConfiguration(inspection) != nil
        if let status = state.withLock({ state -> FullResolutionStatus? in
            guard let full = state.full, full.key == key, full.region.contains(requested), full.visibleReady,
                  !(wantsScene && full.scene == nil) else { return nil }
            return FullResolutionStatus(region: full.region, bandsDone: full.bandsDone, bandsTotal: full.bandsTotal,
                                        visibleReady: true, visibleSeconds: full.visibleSeconds)
        }) { return status }
        releaseFullResolution()

        // Large sources (above `largeSourcePixels`): the admission eviction first. Every
        // materialization renders its bands through one short-lived Core Image context,
        // released with it (decode buffers stay with the context; see decodeFit).
        let pixels = inspection.inspection.nativeWidth * inspection.inspection.nativeHeight
        // One user-visible request however many bands it takes (C7-3): every job of this
        // materialization carries the same request key.
        let token = UUID()
        let requestKey = "full-" + String(token.uuidString.prefix(8)).lowercased()
        let prepare = jobDescriptor(.fullPrepare, priority: .activeFull, pixels: pixels, requestKey: requestKey)
        let sourceHash = source.sourceHash
        let large = try await lane.run(priority: DecodePriority.activeFull.rawValue, descriptor: prepare) { [weak self] isCancelled in
            try self?.admit(pixels: pixels, priority: .activeFull, waitsForMemory: waitsForMemory, sourceHash: sourceHash,
                            isCancelled: isCancelled) ?? false
        }
        defer { if large { endLargeAdmission() } }
        let bandContext: UncheckedContext? = UncheckedContext(context.makeEphemeralProviderContext())
        let started = MetalRenderContext.now()
        guard let provider = registry.provider(id: config.providerID) else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "no provider is registered for this decode configuration")
        }
        let full: CIImage = try await lane.run(priority: DecodePriority.activeFull.rawValue, descriptor: prepare) { _ in
            try provider.fullResolutionImage(source, config: config)
        }
        let isolatedStrips = provider.rendersFullResolutionInStrips
        let bandJob = jobDescriptor(.fullBand, priority: .activeFull, pixels: pixels, requestKey: requestKey)
        // Bounds from the provider's actual full-resolution output (oriented, floored).
        let imageWidth = Int(full.extent.width)
        let imageHeight = Int(full.extent.height)
        let bounds = PixelRect(x: 0, y: 0, width: imageWidth, height: imageHeight)
        let visible = requested.intersection(bounds)
        let admitted = imageWidth * imageHeight * 8 <= configuration.fullSurfaceAdmissionBytes
        let region = admitted ? bounds : PixelRect(
            x: visible.x - ViewGeometry.panMargin, y: visible.y - ViewGeometry.panMargin,
            width: visible.width + 2 * ViewGeometry.panMargin, height: visible.height + 2 * ViewGeometry.panMargin
        ).intersection(bounds)
        let texture = try context.makeSurfaceTexture(width: region.width, height: region.height)
        let descriptor = BufferDescriptor(
            width: region.width, height: region.height, bytesPerRow: region.width * 8, sourceConfigHash: configHash,
            resolutionScale: 1, regionOriginX: region.x, regionOriginY: region.y, storageOwner: "PhotoImaging.FullResolutionSurface",
            domain: provider.surfaceDomain
        )
        let lease = SurfaceLease(texture: texture, descriptor: descriptor, fullWidth: Int(full.extent.width), fullHeight: imageHeight)
        let bands = CIRAWFilterProvider.bandOrder(region: region, visible: visible, rows: configuration.bandRows)
        let visibleCount = bands.prefix { !$0.intersection(visible).isEmpty }.count
        // ADR-140 (P3b-1): a source whose renders need the scene tap gets X₀ of the same region in the same bands, through
        // the same band context, released and cancelled with y₀ (one FullState).
        var sceneFull: (image: CIImage, lease: SurfaceLease, configuration: SceneTapConfiguration)?
        if state.withLock({ $0.sceneWanted.contains(sourceHash) }), let scene = sceneTapConfiguration(inspection),
           let sceneSource = provider.sceneTapSource {
            let image: CIImage? = try await lane.run(priority: DecodePriority.activeFull.rawValue, descriptor: prepare) { _ in
                try sceneSource.sceneTapFullResolutionImage(source, scene: scene)
            }
            if let image, Int(image.extent.width) == imageWidth, Int(image.extent.height) == imageHeight {
                let sceneTexture = try context.makeSurfaceTexture(width: region.width, height: region.height)
                let sceneDescriptor = BufferDescriptor(
                    width: region.width, height: region.height, bytesPerRow: region.width * 8, sourceConfigHash: scene.hash,
                    resolutionScale: 1, regionOriginX: region.x, regionOriginY: region.y, storageOwner: SceneTap.storageOwner,
                    domain: .providerSceneLinear
                )
                sceneFull = (image, SurfaceLease(texture: sceneTexture, descriptor: sceneDescriptor, fullWidth: imageWidth, fullHeight: imageHeight), scene)
            }
        }
        let sceneBands = sceneFull
        state.withLock { state in
            state.full = FullState(key: key, token: token, lease: lease, region: region,
                                   scene: sceneBands.map { ($0.lease, $0.configuration) }, bandsTotal: bands.count)
            state.statistics.fullSurfaceBytes = lease.byteCount + (sceneBands?.lease.byteCount ?? 0)
        }
        do {
            for band in bands.prefix(visibleCount) {
                try await renderBand(full, imageHeight: imageHeight, band: band, region: region, lease: lease, token: token,
                                     bandContext: bandContext, job: bandJob, isolatedStrips: isolatedStrips)
                if let sceneBands {
                    try await renderBand(sceneBands.image, imageHeight: imageHeight, band: band, region: region, lease: sceneBands.lease,
                                         token: token, bandContext: bandContext, job: bandJob, sceneBand: true)
                }
            }
        } catch {
            if releaseOnFailure {
                releaseFullResolution(onlyToken: token)
                state.withLock { $0.statistics.fullSurfacesReleasedOnFailure += 1 }
            }
            throw error
        }
        let seconds = MetalRenderContext.now() - started
        let remainingBands = Array(bands.dropFirst(visibleCount))
        let remaining = Task { [weak self] in
            for band in remainingBands {
                guard let self, !Task.isCancelled else { return }
                do {
                    try await self.renderBand(full, imageHeight: imageHeight, band: band, region: region, lease: lease, token: token,
                                              bandContext: bandContext, job: bandJob, isolatedStrips: isolatedStrips)
                    if let sceneBands {
                        try await self.renderBand(sceneBands.image, imageHeight: imageHeight, band: band, region: region, lease: sceneBands.lease,
                                                  token: token, bandContext: bandContext, job: bandJob, sceneBand: true)
                    }
                } catch {
                    return
                }
            }
        }
        return state.withLock { state in
            guard state.full?.token == token else {
                remaining.cancel()
                return FullResolutionStatus(region: region, bandsDone: visibleCount, bandsTotal: bands.count, visibleReady: true, visibleSeconds: seconds)
            }
            state.full?.visibleReady = true
            state.full?.visibleSeconds = seconds
            state.full?.remaining = remaining
            return FullResolutionStatus(region: region, bandsDone: state.full?.bandsDone ?? visibleCount, bandsTotal: bands.count,
                                        visibleReady: true, visibleSeconds: seconds)
        }
    }

    /// One band as one lane job, so an active fit decode can run between bands. After a
    /// cancel request, the time until the running band returned is the measured band
    /// cancel latency (budget ≤ 0.3 s).
    /// ADR-140: `sceneBand` renders X₀'s band of the same region (counted apart; the band progress is y₀'s).
    /// ADR-147 (F2): `isolatedStrips` for a provider whose ``SurfaceProvider/rendersFullResolutionInStrips``.
    private func renderBand(_ full: CIImage, imageHeight: Int, band: PixelRect, region: PixelRect, lease: SurfaceLease, token: UUID,
                            bandContext: UncheckedContext? = nil, job: HeavyJobDescriptor? = nil, sceneBand: Bool = false,
                            isolatedStrips: Bool = false) async throws {
        let context = self.context
        let texture = UncheckedTexture(lease.texture)
        let isCurrent: @Sendable () -> Bool = { [weak self] in self?.state.withLock { $0.full?.token == token } ?? false }
        do {
            try await lane.run(priority: DecodePriority.activeFull.rawValue, descriptor: job) { [weak self] isCancelled in
                if isCancelled() || !isCurrent() { throw PhotoErrorBridge.cancelled() }
                let interval = Self.decodeSignposts.beginInterval("band", "\(band.y)")
                defer { Self.decodeSignposts.endInterval("band", interval) }
                self?.state.withLock { $0.bandsRunning += 1 }
                defer {
                    // The band has returned: a pending cancel request is measured here.
                    self?.state.withLock { state in
                        state.bandsRunning -= 1
                        if state.bandsRunning == 0, let requested = state.fullCancelRequestedAt {
                            state.statistics.lastBandCancelSeconds = MetalRenderContext.now() - requested
                            state.fullCancelRequestedAt = nil
                        }
                    }
                }
                try context.renderBand(full, imageHeight: imageHeight, band: band, region: region, into: texture.texture,
                                       context: bandContext?.context, isolatedStrips: isolatedStrips)
            }
        }
        let stillCurrent = state.withLock { state -> Bool in
            if sceneBand { state.sceneStatistics.sceneFullBands += 1 } else { state.statistics.fullBandsRendered += 1 }
            guard state.full?.token == token else { return false }
            if !sceneBand { state.full?.bandsDone += 1 }
            return true
        }
        if !stillCurrent { throw PhotoErrorBridge.cancelled() }
    }

    // MARK: Rendering

    func displayColorSpace(_ display: DisplaySpace) -> CGColorSpace {
        state.withLock { state in
            if let space = state.displaySpaces[display.identifier] { return space }
            let space = WorkingSpaces.displaySpace(iccData: display.iccData)
            state.displaySpaces[display.identifier] = space
            return space
        }
    }

    /// The working input of a request: the full-resolution surface (100%, when it covers
    /// the region) or the fit surface, as a Core Image image in its own pixel space.
    struct Input: Sendable {
        let image: CIImage
        let lease: SurfaceLease
        let isFull: Bool
        /// S08: a provider drag-preview surface (exact color, reduced resolution), not the
        /// materialized fit surface.
        var isDragPreview = false

        /// S15: where the image sits in the output frame (uncropped until S16: the fit surface is
        /// the whole photo at its scale, a full-resolution surface the whole photo or its region).
        var frame: EffectsFrame {
            EffectsFrame.buffer(lease.descriptor, isFullResolution: isFull, fullWidth: lease.fullWidth, fullHeight: lease.fullHeight)
        }
    }

    /// S08: the surface is the one decoded with the request's provider overrides (white
    /// balance); a recipe never renders from a surface of another configuration.
    func input(for request: RenderRequest) throws -> Input {
        let overrides = request.values.providerOverrides
        // A provider that cannot apply the overrides refuses, typed and permanent
        // (`unsupportedOperation`): never a render without the operation, never a retry loop.
        if !overrides.isEmpty, let base = cachedInspection(for: request.source) { _ = try resolvedInspection(base, overrides: overrides) }
        // S17b: never a double correction (S17 brief section 7): refused, typed and permanent. ADR-101: per
        // component, with the photo's effective built-in lens correction (its recorded value).
        if let base = cachedInspection(for: request.source) { try LensCorrectionGuard.check(request.values, inspection: base) }
        // S18a: a look that is not for this source is refused, typed and permanent; never rendered without it.
        if let base = cachedInspection(for: request.source) {
            try CameraLookGuard.check(request.values, inspection: base.inspection, cameraModel: request.source.cameraModel, looks: cameraLooks)
        }
        let key = fitKey(request.source, overrides: overrides)
        if request.quality == .full, let region = request.region {
            let values = request.values
            // ADR-140: a recipe with a scene-stage node renders 100 % only from a surface paired with its X₀ (else from
            // the fit surface, labelled as upsampled, while 100 % updates).
            let needsScene = Self.needsSceneTap(values)
            let full: SurfaceLease? = state.withLock { state in
                guard let full = state.full, full.key == key, full.visibleReady, !(needsScene && full.scene == nil) else { return nil }
                // S16: the request's region is in the shown (output) frame; the surface must hold the
                // source pixels its taps read (S16b: through the perspective as well).
                let plan = GeometryPlan(values: values, sourceWidth: full.lease.fullWidth, sourceHeight: full.lease.fullHeight)
                // S17d: and the halo of the operators after the geometry node (Defringe: r + 1 shown pixels),
                // so that on a region surface no pixel of the frame comes from a mirrored surface border.
                // ADR-144: plus grain v5's blur halo when the recipe's blur-mix is active (recipe-aware, ruling Q6).
                let needed = plan.sourceRegion(forFrame: region, outputHalo: ViewGeometry.outputOperatorHalo(for: values))
                return full.region.contains(needed) ? full.lease : nil
            }
            if let full {
                return Input(image: context.topDownImage(full.texture), lease: full, isFull: true)
            }
        }
        guard let fit = fitCache.lookup(key) else {
            throw PhotoError(.resourceUnavailable, retryability: .transient, safeDiagnostic: "the fit surface is not materialized")
        }
        return Input(image: context.topDownImage(fit.lease.texture), lease: fit.lease, isFull: false)
    }

    public func render(_ request: RenderRequest) async throws -> PresentationFrame {
        let started = MetalRenderContext.now()
        // S09b: a refined frame of exactly this recipe and frame size replaces the fast path.
        if let refined = try await renderRefinedIfCached(request, started: started) { return refined }
        // S08: a drag tick on a provider-stage control whose exact surface does not exist yet is
        // answered by the drag preview (nil: the surface exists, or the request has no override).
        let input: Input
        if request.interaction == .providerDrag, let drag = try await providerDragInput(for: request) {
            input = drag
        } else {
            input = try self.input(for: request)
        }
        // S13: the frame of the working surface (its render scale) and, when sharpening's Masking
        // needs it, the frame's mask threshold (found, or computed first; at 100 % an estimate
        // until the full-resolution statistic exists).
        let local = try await localContext(for: request, input: input)
        // S17c: a pending automatic CA (on, not stored yet) renders the store's estimate for this
        // source; without one the frame is labelled (never shown as the exact frame).
        let autoCA = autoCAValues(request.values, source: request.source)
        let values = autoCA.values
        // ADR-140 (P3b-1): the scene tap X₀ paired with this input (decoded only when the recipe has a scene-stage node);
        // without scene data the stage runs its oracle form and the frame is labelled.
        var scene: (input: SceneStageInput?, fallback: Bool) = (nil, false)
        if Self.needsSceneTap(values) {
            scene = try await sceneInput(for: request, input: input)
            state.withLock { state in
                if scene.fallback { state.sceneStatistics.fallbackFrames += 1 } else { state.sceneStatistics.framesWithSceneTap += 1 }
            }
        }
        // Graph v3; in this build its nodes are exposure, Clarity/Texture (S14), Basic tone, Presence,
        // the tone curve, the color mixer, color grading (S10–S12), sharpening (S13), the geometry
        // node (S16) and the post-crop vignette and grain (S15) (identity is exactly the S04 path).
        // A value the build cannot render or a missing kernel throws: never skipped.
        // S16: the stages up to the geometry node's output; the fill compose comes after the
        // display stages below (the Option map and the `J` overlay never mark the fill).
        // S13 (DIAG-02): the sharpening view of the same values, from the operator's own buffers.
        // Batch B1-C integration with S16 and S16b: the canvas, its viewport and the 100 % region
        // are those of the shown (output) frame, so every view is shown in that frame.
        // - Masking, Radius and Detail are built on the pre-geometry working surface (sharpening
        //   precedes the geometry slot) and then go through the SAME geometry node as the photo
        //   (``stagedDiagnostic(_:values:input:region:)``). The uncropped view in the shown frame
        //   would have been another shape at fit and another part of the photo at 100 %.
        // - Amount is the luminance of the final frame: the request's own staged graph (its
        //   geometry node, and the post-crop vignette and grain on their real frame), in gray.
        let staged: DevelopGraph.StagedImage
        if let view = request.diagnostic.sharpenView {
            let region = request.view.zoom == .actualPixels ? request.region : nil
            if view == .amount {
                let final = try stagedGraph(values, input: input, region: region, local: local.context, scene: scene.input)
                staged = DevelopGraph.StagedImage(image: try DevelopGraph.sharpenAmountView(of: final.image, kernels: kernels),
                                                  coverage: final.coverage, plan: final.plan, outputSize: final.outputSize)
            } else {
                let diagnostic = try DevelopGraph.sharpenDiagnostic(
                    view, values: values, input: input.image, execution: configuration.exposureExecution, kernels: kernels,
                    local: local.context, looks: cameraLooks
                )
                staged = try stagedDiagnostic(diagnostic, values: values, input: input, region: region)
            }
        } else if let view = request.diagnostic.defringeView {
            // S17d (document 28): the Defringe selection of the same values, from the operator's own
            // buffers on the defringe stage's actual input (after the geometry node, so the view
            // follows the crop and the lens corrections; the plan places it like the photo's frame).
            staged = try defringeDiagnostic(view, values: values, input: input,
                                            region: request.view.zoom == .actualPixels ? request.region : nil, local: local.context)
        } else {
            staged = try stagedGraph(values, input: input, region: request.view.zoom == .actualPixels ? request.region : nil, local: local.context,
                                     scene: scene.input)
        }
        var working = staged.image
        if request.diagnostic.isOperatorView {
            // The view is the frame: no clipping map, no `J` overlay on top of it.
        } else if request.diagnostic.isActive {
            guard let kernels else {
                throw kernelError ?? PhotoError(.resourceUnavailable, safeDiagnostic: "the clipping diagnostic is unavailable")
            }
            guard let map = DevelopGraph.clippingDiagnostic(working, kernels: kernels, shadow: request.diagnostic.isShadow) else {
                throw PhotoError(.resourceUnavailable, safeDiagnostic: "the clipping diagnostic could not be built")
            }
            working = map
        } else if request.clipIndicators {
            // The persistent indicators (`J`): display branch only, on the final graph output.
            guard let kernels else {
                throw kernelError ?? PhotoError(.resourceUnavailable, safeDiagnostic: "the clipping indicators are unavailable")
            }
            guard let overlaid = DevelopGraph.clippingOverlay(working, kernels: kernels) else {
                throw PhotoError(.resourceUnavailable, safeDiagnostic: "the clipping indicators could not be built")
            }
            working = overlaid
        }
        working = try DevelopGraph.composed(staged, color: working, kernels: kernels)
        // The shown frame: the source itself, or with a geometry node the output frame O (S16).
        let shown = Self.shownFrame(staged, surface: input.lease.descriptor, isFull: input.isFull, fullWidth: input.lease.fullWidth,
                                    fullHeight: input.lease.fullHeight)
        let fullWidth = shown.width
        let fullHeight = shown.height
        let placed = Self.place(
            working, surface: shown.descriptor, isFull: shown.isFull, view: request.view, region: request.region,
            fullWidth: fullWidth, fullHeight: fullHeight
        )
        let texture = try pool.checkout(width: placed.width, height: placed.height)
        let milliseconds = try await context.renderGraph(
            placed.image, from: placed.rect, into: texture, colorSpace: displayColorSpace(request.display), clamped: true
        )
        let quality: RenderQuality = input.isFull ? .full : .fit
        var approximation: String?
        if request.view.zoom == .actualPixels {
            approximation = input.isFull
                ? "banded 100% surface (512-row provider bands; seams measured, D4-4)"
                : "upsampled fit while 100% updates"
        } else {
            // S09b: the fit view from the fit surface is the fast tier, declared as such. S16: with a
            // geometry node the label also says the geometry was resampled on the fit surface.
            approximation = staged.plan != nil
                ? (RenderTier.fast.fitApproximation ?? "fit view") + "; geometry resampled on the fit surface"
                : RenderTier.fast.fitApproximation
        }
        if input.isDragPreview { approximation = configuration.providerDragStrategy.frameLabel }
        // S13: a 100 % frame whose sharpening mask threshold is the fit estimate says so.
        if local.estimated { approximation = Self.maskEstimateLabel }
        var frameApproximation: FrameApproximation = input.isDragPreview
            ? configuration.providerDragStrategy.approximation : (local.estimated ? .maskStatistic : .none)
        // S17c: a frame without the exact lateral-CA estimate says so (after the drag and mask labels,
        // which describe a coarser approximation of the same frame).
        if frameApproximation == .none, let pending = autoCA.approximation {
            frameApproximation = pending
            approximation = Self.autoCALabel(pending) ?? approximation
        }
        // ADR-140: the oracle form is declared. A drag preview keeps its provider-preview approximation (the canvas's
        // "Updating…" rests on it; it is the coarser approximation of the same frame) and names the oracle in its text.
        if scene.fallback {
            if !input.isDragPreview { frameApproximation = .sceneStageFallback }
            approximation = approximation.map { "\($0); \(Self.sceneFallbackLabel)" } ?? Self.sceneFallbackLabel
        }
        state.withLock { $0.statistics.peakInFlightCommandBuffers = context.gate.peak }
        return PresentationFrame(
            identity: FrameIdentity(
                variantID: request.variantID, generation: request.generation, recipeHash: request.recipeHash,
                diagnostic: request.diagnostic, displaySpaceID: request.display.identifier, quality: quality,
                clipIndicators: request.clipIndicators,
                approximation: frameApproximation, role: request.role
            ),
            requestID: request.requestID, texture: texture, placement: placed.placement, imageWidth: fullWidth,
            imageHeight: fullHeight, displayScale: placed.displayScale, inputTimestamp: request.inputTimestamp,
            completedTimestamp: MetalRenderContext.now(),
            renderMilliseconds: max(milliseconds, (MetalRenderContext.now() - started) * 1000),
            approximation: approximation, recycle: pool.recycler
        )
    }

    /// S13: the label of a 100 % frame whose sharpening mask uses the fit estimate.
    static let maskEstimateLabel = "sharpening mask threshold estimated from the fit preview (refined when the whole frame is analysed)"


    /// Graph v3 on a request's input without the final compose (S16). At 100 % from the
    /// full-resolution surface the geometry map is evaluated at the requested region's center.
    private func stagedGraph(
        _ values: DevelopValues, input: Input, region: PixelRect?, local: LocalFilterContext? = nil, scene: SceneStageInput? = nil
    ) throws -> DevelopGraph.StagedImage {
        let surface = GeometrySurface.buffer(input.lease.descriptor, isFullResolution: input.isFull, fullWidth: input.lease.fullWidth,
                                             fullHeight: input.lease.fullHeight)
        var anchor: GeometryPoint?
        if input.isFull, let region, !region.isEmpty {
            anchor = GeometryPoint(x: Double(region.x + region.width / 2), y: Double(region.y + region.height / 2))
        }
        // Rehearsal: S13/S14's local context and S15's effects frame ride along (the walker replaces
        // the effects frame with the output frame after a geometry node).
        return try DevelopGraph.applyStages(values, to: input.image, surface: surface, anchor: anchor,
                                            execution: configuration.exposureExecution, kernels: kernels, local: local, frame: input.frame,
                                            looks: cameraLooks, scene: scene)
    }

    /// A sharpening view (S13, DIAG-02) in the frame the canvas shows: the view image of the
    /// pre-geometry working surface, through the geometry node of `values` when they have one
    /// (the photo's own crop, angle, turns, flip, perspective and lens geometry, with the same
    /// surface and anchor as ``stagedGraph(_:input:region:local:)``); the view itself without one.
    /// Uncovered output is composed over the fill color like the photo's. B1 review F4: the guard and
    /// the node are the graph's own (`DevelopGraph.compile`'s geometry slot), lens included, so the
    /// view lies exactly over the lens-corrected photo (doc 28: the actual coverage).
    private func stagedDiagnostic(
        _ diagnostic: CIImage, values: DevelopValues, input: Input, region: PixelRect?
    ) throws -> DevelopGraph.StagedImage {
        guard !(values.crop.isRenderIdentity && values.perspective.isIdentity && values.lens.isGeometryIdentity) else {
            return DevelopGraph.StagedImage(image: diagnostic, coverage: nil, plan: nil, outputSize: nil)
        }
        let surface = GeometrySurface.buffer(input.lease.descriptor, isFullResolution: input.isFull, fullWidth: input.lease.fullWidth,
                                             fullHeight: input.lease.fullHeight)
        var anchor: GeometryPoint?
        if input.isFull, let region, !region.isEmpty {
            anchor = GeometryPoint(x: Double(region.x + region.width / 2), y: Double(region.y + region.height / 2))
        }
        let result = try DevelopGraph.applyGeometry(values.crop, perspective: values.perspective, lens: values.lens, to: diagnostic,
                                                    surface: surface, anchor: anchor, kernels: kernels)
        return DevelopGraph.StagedImage(image: result.image, coverage: result.plan.isOpaque ? nil : result.image, plan: result.plan,
                                        outputSize: (result.width, result.height))
    }

    /// S17d: the Defringe view of a request's input: `DevelopGraph.defringeDiagnostic` with the
    /// surface, anchor and frame ``stagedGraph(_:input:region:local:)`` uses, so the view sits on
    /// the same pixels as the photo's own frame.
    private func defringeDiagnostic(
        _ view: DefringeDiagnosticView, values: DevelopValues, input: Input, region: PixelRect?, local: LocalFilterContext?
    ) throws -> DevelopGraph.StagedImage {
        let surface = GeometrySurface.buffer(input.lease.descriptor, isFullResolution: input.isFull, fullWidth: input.lease.fullWidth,
                                             fullHeight: input.lease.fullHeight)
        var anchor: GeometryPoint?
        if input.isFull, let region, !region.isEmpty {
            anchor = GeometryPoint(x: Double(region.x + region.width / 2), y: Double(region.y + region.height / 2))
        }
        return try DevelopGraph.defringeDiagnostic(view, values: values, input: input.image, surface: surface, anchor: anchor,
                                                   execution: configuration.exposureExecution, kernels: kernels, local: local, frame: input.frame,
                                                   looks: cameraLooks)
    }

    /// S17d: ``sampleStageInput(_:stage:at:)`` for a stage after the geometry slot. `point` is
    /// normalized in the output frame (the shown frame). The nodes before `stage` run with the
    /// request's local context and frames, exactly as its frame was rendered; the 5×5 block around
    /// the point is read from the geometry node's output composed over the fill (a click on the
    /// fill samples a neutral). Nil when the point is within 2 pixels of the frame's border or the
    /// stage input cannot be rendered now.
    private func sampleOutputStageInput(_ request: RenderRequest, stage: GraphSlot, at point: NormalizedPoint) async -> StageSample? {
        guard let input = try? self.input(for: request), let local = try? await localContext(for: request, input: input) else { return nil }
        let values = autoCAValues(request.values, source: request.source).values
        let scene = Self.needsSceneTap(values) ? (try? await sceneInput(for: request, input: input))?.input : nil
        let descriptor = input.lease.descriptor
        let surface = GeometrySurface.buffer(descriptor, isFullResolution: input.isFull, fullWidth: input.lease.fullWidth,
                                             fullHeight: input.lease.fullHeight)
        var anchor: GeometryPoint?
        if input.isFull, request.view.zoom == .actualPixels, let region = request.region, !region.isEmpty {
            anchor = GeometryPoint(x: Double(region.x + region.width / 2), y: Double(region.y + region.height / 2))
        }
        guard let staged = try? DevelopGraph.applyStages(
            values, to: input.image, surface: surface, anchor: anchor, execution: configuration.exposureExecution, kernels: kernels,
            local: local.context, before: stage, frame: input.frame, storeGrainField: false,
            // Batch B1-J: the camera look before the sampled stage (S18a × S17d).
            looks: cameraLooks, scene: scene
        ), let working = try? DevelopGraph.composed(staged, kernels: kernels) else { return nil }
        let width: Int, height: Int, x: Int, y: Int
        if let size = staged.outputSize {
            // The geometry node's output: the whole output frame at this render's scale, at the origin.
            width = size.width
            height = size.height
            x = Int((point.x * Double(width)).rounded(.down))
            y = Int((point.y * Double(height)).rounded(.down))
        } else if input.isFull {
            width = descriptor.width
            height = descriptor.height
            x = Int((point.x * Double(input.lease.fullWidth)).rounded(.down)) - descriptor.regionOriginX
            y = Int((point.y * Double(input.lease.fullHeight)).rounded(.down)) - descriptor.regionOriginY
        } else {
            width = descriptor.width
            height = descriptor.height
            x = Int((point.x * Double(width)).rounded(.down))
            y = Int((point.y * Double(height)).rounded(.down))
        }
        guard x >= 2, y >= 2, x < width - 2, y < height - 2 else { return nil }
        let graphContext = context.graphContext
        let gate = context.gate
        let lease = input.lease
        let isFull = input.isFull
        let rgb: [Double] = await withCheckedContinuation { continuation in
            placeholderQueue.async {
                var buffer = [Float](repeating: 0, count: 5 * 5 * 4)
                // Core Image rows are bottom-up: the 5×5 block centered on (x, y) from the top.
                let rect = CGRect(x: x - 2, y: height - (y + 3), width: 5, height: 5)
                gate.acquireBlocking()
                buffer.withUnsafeMutableBytes { raw in
                    graphContext.render(working, toBitmap: raw.baseAddress!, rowBytes: 5 * 16, bounds: rect, format: .RGBAf,
                                        colorSpace: WorkingSpaces.linearRec2020)
                }
                gate.release()
                _ = lease // the surface outlives the readback
                continuation.resume(returning: Self.mean(buffer, channels: 3).map { Double($0) })
            }
        }
        guard rgb.count == 3, rgb.allSatisfy(\.isFinite) else { return nil }
        let lab = Oklab.lab(fromRGB: Oklab.Vector(rgb[0], rgb[1], rgb[2]))
        let hue = Oklab.hue(lab)
        return StageSample(
            point: point, surface: isFull ? "full" : "fit", workingX: x, workingY: y, rgb: rgb, oklab: [lab.x, lab.y, lab.z], hue: hue,
            chroma: Oklab.chroma(lab), bandWeights: HueBands.weights(hue: hue)
        )
    }

    /// Graph v3 with the final compose on a surface that holds the whole source (stored
    /// previews, background previews): the geometry plan uses the surface's own full size.
    /// ADR-140: `scene` is X₀ paired with `lease` (nil: the scene stage, if any, runs its oracle form).
    func composedGraph(_ values: DevelopValues, lease: SurfaceLease, local: LocalFilterContext? = nil, scene: SceneStageInput? = nil) throws -> CIImage {
        let input = Input(image: context.topDownImage(lease.texture), lease: lease, isFull: false)
        return try DevelopGraph.composed(try stagedGraph(values, input: input, region: nil, local: local, scene: scene), kernels: kernels)
    }

    /// ADR-140: the cached fit X₀ paired with the fit surface of `source` under `overrides` (no decode; nil when not cached
    /// or without scene data).
    func cachedFitSceneInput(_ source: RawSourceHandle, overrides: ProviderOverrides) -> SceneStageInput? {
        guard let hit = fitCache.lookup(fitKey(source, overrides: overrides)), let scene = sceneTapConfiguration(hit.inspection),
              let lease = fitCache.lookup(SceneTap.cacheKey(source, scene: scene))?.lease,
              lease.descriptor.width == hit.lease.descriptor.width, lease.descriptor.height == hit.lease.descriptor.height
        else { return nil }
        return SceneStageInput(hi: context.topDownImage(lease.texture), lo: nil, identity: scene.identity)
    }

    /// What a staged image shows and how ``place(_:surface:isFull:view:region:fullWidth:fullHeight:)``
    /// positions it: without a geometry node the input surface; with one, the output frame O,
    /// whose image starts at the origin at the surface's scale (a region surface's offset is
    /// already inside the node).
    static func shownFrame(
        _ staged: DevelopGraph.StagedImage, surface: BufferDescriptor, isFull: Bool, fullWidth: Int, fullHeight: Int
    ) -> (descriptor: BufferDescriptor, isFull: Bool, width: Int, height: Int) {
        guard let plan = staged.plan, let size = staged.outputSize else { return (surface, isFull, fullWidth, fullHeight) }
        let descriptor = BufferDescriptor(
            width: size.width, height: size.height, bytesPerRow: size.width * 8, sourceConfigHash: surface.sourceConfigHash,
            resolutionScale: Double(plan.outputWidth) / Double(max(1, size.width)), storageOwner: "PhotoImaging.GeometryOutput"
        )
        return (descriptor, false, plan.outputWidth, plan.outputHeight)
    }

    struct Placement {
        let image: CIImage
        let rect: CGRect
        let width: Int
        let height: Int
        let placement: FramePlacement
        let displayScale: Double
    }

    /// Positions a working image for the canvas. `surface` describes the image's pixel
    /// space: the fit surface (scale `resolutionScale`) or a full-resolution region.
    static func place(
        _ image: CIImage, surface: BufferDescriptor, isFull: Bool, view: ViewTransform, region: PixelRect?,
        fullWidth: Int, fullHeight: Int
    ) -> Placement {
        switch view.zoom {
        case .fit:
            // ADR-121 item 7: fitted inside the crop tool's inset (0 otherwise); the canvas centers it.
            let display = ViewGeometry.fitScale(imageWidth: fullWidth, imageHeight: fullHeight,
                                                canvasWidth: view.fitCanvasWidth, canvasHeight: view.fitCanvasHeight)
            let size = ViewGeometry.fitFrameSize(imageWidth: fullWidth, imageHeight: fullHeight,
                                                 canvasWidth: view.fitCanvasWidth, canvasHeight: view.fitCanvasHeight)
            let k = display * surface.resolutionScale
            let scaled = image.transformed(by: CGAffineTransform(scaleX: k, y: k))
            return Placement(image: scaled, rect: CGRect(x: 0, y: 0, width: size.width, height: size.height),
                             width: size.width, height: size.height, placement: .centered, displayScale: display)
        case .actualPixels:
            let wanted = region ?? ViewGeometry.requestRegion(view: view, imageWidth: fullWidth, imageHeight: fullHeight)
            // Into full-resolution Core Image space (origin bottom-left of the whole image).
            let positioned: CIImage
            if isFull {
                let y = fullHeight - surface.regionOriginY - surface.height
                positioned = image.transformed(by: CGAffineTransform(translationX: CGFloat(surface.regionOriginX), y: CGFloat(y)))
            } else {
                let k = surface.resolutionScale
                positioned = image.transformed(by: CGAffineTransform(scaleX: k, y: k))
            }
            let rect = CGRect(x: wanted.x, y: fullHeight - wanted.maxY, width: wanted.width, height: wanted.height)
            return Placement(image: positioned, rect: rect, width: max(1, wanted.width), height: max(1, wanted.height),
                             placement: .region(wanted), displayScale: 1)
        }
    }

    // MARK: Placeholders

    public func renderEmbeddedPreview(_ request: PlaceholderRequest) async throws -> PresentationFrame? {
        // A RAW file's embedded camera preview, or a rendered file's bounded ImageIO thumbnail
        // (S19d-1: made only within the pixel and memory limits; never a RAW decode).
        let reader = previewReader
        let url = request.url
        let preview: FilePreview = await withCheckedContinuation { continuation in
            placeholderQueue.async {
                continuation.resume(returning: reader.preview(at: url, maxPixelSize: 2560))
            }
        }
        guard let image = preview.image else { return nil }
        let approximation = preview.kind == .filePreview
            ? "file preview (ImageIO thumbnail, not the develop rendering)" : "camera preview (not the RAW rendering)"
        return try await renderPlaceholder(CIImage(cgImage: image), request: request, quality: .embedded, approximation: approximation)
    }

    public func renderCachedPreview(_ request: PlaceholderRequest) async throws -> PresentationFrame? {
        guard let diskCache, let sourceHash = request.sourceHash else { return nil }
        // Only hashes are known here: the keys of every provider are tried (see candidatePreviewKeys).
        let keys = candidatePreviewKeys(catalogID: request.catalogID, sourceHash: sourceHash, recipeHash: request.headRecipeHash, longEdge: 2560)
        let decoded: UncheckedImage? = await withCheckedContinuation { continuation in
            placeholderQueue.async {
                for key in keys {
                    guard let data = diskCache.read(key) else { continue }
                    guard let image = Self.decodeHEIC(data, maxPixelSize: nil) else {
                        diskCache.discard(key) // corrupt: deleted and re-rendered, never shown
                        continue
                    }
                    return continuation.resume(returning: UncheckedImage(image))
                }
                continuation.resume(returning: nil)
            }
        }
        guard let decoded else { return nil }
        return try await renderPlaceholder(CIImage(cgImage: decoded.image), request: request, quality: .cached,
                                           approximation: "cached rendered preview (8-bit Display P3)")
    }

    private func renderPlaceholder(_ image: CIImage, request: PlaceholderRequest, quality: RenderQuality, approximation: String) async throws -> PresentationFrame {
        let started = MetalRenderContext.now()
        let origin = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        let width = max(1, Int(origin.extent.width))
        let resolutionScale = Double(request.imageWidth) / Double(width)
        let descriptor = BufferDescriptor(width: width, height: max(1, Int(origin.extent.height)), bytesPerRow: width * 8,
                                          sourceConfigHash: try SHA256Digest(bytes: [UInt8](repeating: 0, count: 32)),
                                          resolutionScale: resolutionScale, storageOwner: "placeholder")
        let placed = Self.place(origin, surface: descriptor, isFull: false, view: request.view, region: nil,
                                fullWidth: request.imageWidth, fullHeight: request.imageHeight)
        let texture = try pool.checkout(width: placed.width, height: placed.height)
        let milliseconds = try await context.renderGraph(placed.image, from: placed.rect, into: texture,
                                                         colorSpace: displayColorSpace(request.display), clamped: true)
        return PresentationFrame(
            identity: FrameIdentity(variantID: request.variantID, generation: request.generation, recipeHash: nil,
                                    diagnostic: request.diagnostic, displaySpaceID: request.display.identifier, quality: quality,
                                    role: request.role),
            requestID: UUID(), texture: texture, placement: placed.placement, imageWidth: request.imageWidth,
            imageHeight: request.imageHeight, displayScale: placed.displayScale, inputTimestamp: request.inputTimestamp,
            completedTimestamp: MetalRenderContext.now(),
            renderMilliseconds: max(milliseconds, (MetalRenderContext.now() - started) * 1000),
            approximation: approximation, recycle: pool.recycler
        )
    }

    // MARK: Disk previews and grid thumbnails (D4-5, D4-14)

    /// The key of a camera RAW source's preview (the RAW adapter's identity).
    public func previewKey(catalogID: CatalogID?, sourceHash: SHA256Digest, recipeHash: SHA256Digest, longEdge: Int) -> RenderedPreviewKey {
        previewKey(catalogID: catalogID, sourceHash: sourceHash, recipeHash: recipeHash, longEdge: longEdge, provider: provider)
    }

    /// S19d-1: the key under the provider a recipe names (rendered files: `imageio-rendered`).
    public func previewKey(
        catalogID: CatalogID?, sourceHash: SHA256Digest, recipeHash: SHA256Digest, longEdge: Int, providerConfig: RecipeProviderConfig
    ) -> RenderedPreviewKey {
        previewKey(catalogID: catalogID, sourceHash: sourceHash, recipeHash: recipeHash, longEdge: longEdge,
                   provider: registry.provider(for: providerConfig))
    }

    /// Every cache key carries the provider's identifier, its policy version and the OS build.
    func previewKey(
        catalogID: CatalogID?, sourceHash: SHA256Digest, recipeHash: SHA256Digest, longEdge: Int, provider: any SurfaceProvider
    ) -> RenderedPreviewKey {
        RenderedPreviewKey(
            catalogID: catalogID, sourceHash: sourceHash, recipeHash: recipeHash, osRawIdentity: OSRawIdentity.current,
            providerID: provider.providerID, adapterPolicyVersion: provider.previewPolicyVersion,
            graphVersion: DevelopGraph.version, kernelVersion: PhotoImagingKernels.kernelVersion, longEdge: longEdge
        )
    }

    /// The keys a preview of (source, recipe) can have, one per provider, RAW first. Lookups
    /// that know only the two hashes (the grid and the cached placeholder) try each: a recipe
    /// hash covers its provider configuration, so at most one of them can exist.
    func candidatePreviewKeys(catalogID: CatalogID?, sourceHash: SHA256Digest, recipeHash: SHA256Digest, longEdge: Int) -> [RenderedPreviewKey] {
        registry.providers.map {
            previewKey(catalogID: catalogID, sourceHash: sourceHash, recipeHash: recipeHash, longEdge: longEdge, provider: $0)
        }
    }

    public func storeRenderedPreviews(
        source: RawSourceHandle, inspection: SourceInspection, headRecipeHash: SHA256Digest, values: DevelopValues, catalogID: CatalogID?
    ) {
        // S08: the surface decoded with the head's provider overrides (its white balance): a
        // preview is never written from a surface of another configuration.
        guard let diskCache, let resolved = try? resolvedInspection(inspection, overrides: values.providerOverrides),
              let fit = fitCache.lookup(Self.fitKey(source, configHash: resolved.configHash)) else { return }
        // Keyed by the provider that inspected the source (the test pattern has none: RAW key, as before).
        let provider: any SurfaceProvider = registry.provider(id: inspection.inspection.providerID) ?? self.provider
        let keys = configuration.storedPreviewLongEdges.map {
            previewKey(catalogID: catalogID, sourceHash: source.sourceHash, recipeHash: headRecipeHash, longEdge: $0, provider: provider)
        }
        if keys.allSatisfy(diskCache.contains) { return }
        // The same graph as the canvas (every operation value, no clamp) on the fit surface
        // (S05: a Saved head may carry edits; the key is that head's recipe hash). A head the
        // graph cannot render stores nothing: a preview never lacks an operation of its recipe.
        // S13: sharpening with Masking needs the frame's mask threshold; the accurate frame that
        // triggers this call computed it, so it is in the analysis cache (else nothing is stored).
        // S16: with a geometry node the previews show the output frame (cropped, turned).
        // S17c: a pending automatic CA uses the store's estimate (the accurate frame that triggers this
        // call had it, else that frame was labelled and this call does not happen for it).
        let filled = autoCAValues(values, source: source).values
        // ADR-140 (P3b-2, agreed with P3b-1): the cached X₀ of this fit surface, in the statistic's key and in the graph.
        let scene = Self.needsSceneTap(filled) ? cachedFitSceneInput(source, overrides: values.providerOverrides) : nil
        guard let local = cachedFrameContext(values: filled, lease: fit.lease, scene: scene),
              let image = try? composedGraph(filled, lease: fit.lease, local: local, scene: scene) else {
            state.withLock { $0.statistics.droppedDiskWrites += 1 }
            return
        }
        let graphContext = context.graphContext
        var items: [(key: RenderedPreviewKey, encode: @Sendable () -> Data?)] = []
        for (key, edge) in zip(keys, configuration.storedPreviewLongEdges) {
            let encode: @Sendable () -> Data? = {
                let long = max(image.extent.width, image.extent.height)
                let scale = min(1, CGFloat(edge) / long)
                let scaled = scale < 1 ? image.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) : image
                return graphContext.heifRepresentation(of: scaled, format: .RGBA8, colorSpace: WorkingSpaces.displayP3, options: [:])
            }
            items.append((key, encode))
        }
        let accepted = diskCache.writeBatch(items, retaining: fit.lease)
        if !accepted { state.withLock { $0.statistics.droppedDiskWrites += 1 } }
    }

    /// A rendered grid thumbnail for exactly this source and head recipe, or nil (the grid
    /// then keeps the camera preview). Called off the main thread by the thumbnail loader.
    public func renderedThumbnail(catalogID: CatalogID?, sourceHash: SHA256Digest, headRecipeHash: SHA256Digest, maxPixelSize: Int) -> CGImage? {
        guard let diskCache else { return nil }
        for key in candidatePreviewKeys(catalogID: catalogID, sourceHash: sourceHash, recipeHash: headRecipeHash, longEdge: 1024) {
            guard let data = diskCache.read(key) else { continue }
            guard let image = Self.decodeHEIC(data, maxPixelSize: maxPixelSize) else {
                diskCache.discard(key)
                continue
            }
            return image
        }
        return nil
    }

    static func decodeHEIC(_ data: Data, maxPixelSize: Int?) -> CGImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options), CGImageSourceGetCount(source) > 0 else { return nil }
        if let maxPixelSize {
            let thumbnail: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnail as CFDictionary)
        }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    // MARK: Samples (uitest ledgers)

    public func sample(_ frame: PresentationFrame, request: RenderRequest, points: [NormalizedPoint]) async -> FrameSamples? {
        // S09b: a refined frame is sampled from its own refined source.
        if frame.tier.isRefined { return await sampleRefined(frame, request: request, points: points) }
        guard let input = try? self.input(for: request),
              let local = try? await localContext(for: request, input: input),
              // S17c: the frame's own values (a pending CA filled from the store, as `render` does).
              // ADR-140: the frame's own scene tap (as `render` passes it).
              case let scene = Self.needsSceneTap(request.values) ? (try? await sceneInput(for: request, input: input))?.input : nil,
              let staged = try? stagedGraph(autoCAValues(request.values, source: request.source).values, input: input,
                                            region: request.view.zoom == .actualPixels ? request.region : nil, local: local.context,
                                            scene: scene),
              let working = try? DevelopGraph.composed(staged, kernels: kernels)
        else { return nil }
        // S16: with a geometry node the sample points are normalized in the shown (output) frame.
        let shown = Self.shownFrame(staged, surface: input.lease.descriptor, isFull: input.isFull, fullWidth: input.lease.fullWidth,
                                    fullHeight: input.lease.fullHeight)
        let hasGeometry = staged.plan != nil
        let descriptor = shown.descriptor
        let shownIsFull = shown.isFull
        let graphContext = context.graphContext
        let frameTexture = UncheckedTexture(frame.texture)
        let placement = frame.placement
        let fullWidth = shown.width
        let fullHeight = shown.height
        let displayScale = frame.displayScale
        let decoder = cachedInspection(for: request.source)?.config?.decoderVersion
        let result: FrameSamples? = await withCheckedContinuation { continuation in
            placeholderQueue.async {
                var samples: [FrameSample] = []
                for point in points {
                    // Working surface pixel (fit: normalized × surface size; full: full-res minus region origin).
                    let fx = Int((point.x * Double(fullWidth)).rounded(.down))
                    let fy = Int((point.y * Double(fullHeight)).rounded(.down))
                    let wx: Int
                    let wy: Int
                    if shownIsFull {
                        wx = fx - descriptor.regionOriginX
                        wy = fy - descriptor.regionOriginY
                    } else {
                        wx = Int((point.x * Double(descriptor.width)).rounded(.down))
                        wy = Int((point.y * Double(descriptor.height)).rounded(.down))
                    }
                    guard wx >= 2, wy >= 2, wx < descriptor.width - 2, wy < descriptor.height - 2 else { continue }
                    var buffer = [Float](repeating: 0, count: 5 * 5 * 4)
                    let rect = CGRect(x: wx - 2, y: descriptor.height - (wy + 3), width: 5, height: 5)
                    buffer.withUnsafeMutableBytes { raw in
                        graphContext.render(working, toBitmap: raw.baseAddress!, rowBytes: 5 * 16, bounds: rect,
                                            format: .RGBAf, colorSpace: WorkingSpaces.linearRec2020)
                    }
                    let workingMean = Self.mean(buffer, channels: 3)
                    // Presentation texture pixel.
                    var px: Int?
                    var py: Int?
                    switch placement {
                    case .centered:
                        px = Int((point.x * Double(frameTexture.texture.width)).rounded(.down))
                        py = Int((point.y * Double(frameTexture.texture.height)).rounded(.down))
                    case .region(let region):
                        px = fx - region.x
                        py = fy - region.y
                    }
                    var presentation: [Float]?
                    if let x = px, let y = py, x >= 2, y >= 2, x < frameTexture.texture.width - 2, y < frameTexture.texture.height - 2 {
                        var half = [Float16](repeating: 0, count: 5 * 5 * 4)
                        half.withUnsafeMutableBytes { raw in
                            frameTexture.texture.getBytes(raw.baseAddress!, bytesPerRow: 5 * 8,
                                                          from: MTLRegionMake2D(x - 2, y - 2, 5, 5), mipmapLevel: 0)
                        }
                        presentation = Self.mean(half.map { Float($0) }, channels: 3)
                    } else {
                        px = nil
                        py = nil
                    }
                    samples.append(FrameSample(u: point.x, v: point.y, workingX: wx, workingY: wy, working: workingMean,
                                               presentationX: px, presentationY: py, presentation: presentation))
                }
                // Whole-frame geometry check (B7): 16×16 block means of a whole-image frame.
                var grid: [[Float]]?
                if case .centered = placement {
                    grid = Self.blockMeans(frameTexture.texture, blocks: 16)
                }
                continuation.resume(returning: FrameSamples(
                    surface: (input.isFull ? "full" : "fit") + (hasGeometry ? "+geometry" : ""), surfaceWidth: descriptor.width,
                    surfaceHeight: descriptor.height,
                    surfaceScale: descriptor.resolutionScale, decoderVersion: decoder, displayScale: displayScale, points: samples,
                    presentationGrid: grid
                ))
            }
        }
        return result
    }

    /// S10: the Targeted Adjustment Tool's sample (operator sheet 1.5): the 5×5 mean of `stage`'s
    /// input at `point`, rendered for exactly that region of the request's values (only the nodes
    /// before the stage run), on the same working surface as the request's frame. One of the two
    /// in-flight command-buffer slots, like every other graph render; never on the main actor.
    ///
    /// Batch B1-B integration with S14 and S13: the stage's input can include a local operator
    /// (Clarity and Texture sit before every color stage; sharpening before the effects), which
    /// refuses to run without the frame of its working image. The sample therefore gets the same
    /// local context as the request's frame (found in the analysis caches after that frame was
    /// rendered); without it a photo with Clarity or Texture would have no targeted sample at all.
    /// S17d: for a stage **after the geometry slot** (the fringe eyedropper samples the defringe
    /// stage's input) `point` is normalized in the **output frame** (the shown frame), and the
    /// sample is the 5×5 mean of the geometry node's output there (``sampleOutputStageInput(_:stage:at:)``).
    public func sampleStageInput(_ request: RenderRequest, stage: GraphSlot, at point: NormalizedPoint) async -> StageSample? {
        if stage > .geometry { return await sampleOutputStageInput(request, stage: stage, at: point) }
        guard let input = try? self.input(for: request),
              let local = try? await localContext(for: request, input: input) else { return nil }
        let scene = Self.needsSceneTap(request.values) && stage > .sceneStage ? (try? await sceneInput(for: request, input: input))?.input : nil
        guard let working = try? DevelopGraph.apply(request.values, to: input.image, execution: configuration.exposureExecution,
                                                    kernels: kernels, local: local.context, before: stage, frame: input.frame,
                                                    surface: GeometrySurface.buffer(input.lease.descriptor, isFullResolution: input.isFull,
                                                                                    fullWidth: input.lease.fullWidth, fullHeight: input.lease.fullHeight),
                                                    looks: cameraLooks, scene: scene)
        else { return nil }
        let descriptor = input.lease.descriptor
        let x: Int
        let y: Int
        if input.isFull {
            x = Int((point.x * Double(input.lease.fullWidth)).rounded(.down)) - descriptor.regionOriginX
            y = Int((point.y * Double(input.lease.fullHeight)).rounded(.down)) - descriptor.regionOriginY
        } else {
            x = Int((point.x * Double(descriptor.width)).rounded(.down))
            y = Int((point.y * Double(descriptor.height)).rounded(.down))
        }
        guard x >= 2, y >= 2, x < descriptor.width - 2, y < descriptor.height - 2 else { return nil }
        let graphContext = context.graphContext
        let gate = context.gate
        let lease = input.lease
        let isFull = input.isFull
        let rgb: [Double] = await withCheckedContinuation { continuation in
            placeholderQueue.async {
                var buffer = [Float](repeating: 0, count: 5 * 5 * 4)
                // Core Image rows are bottom-up: the 5×5 block centered on (x, y) from the top.
                let rect = CGRect(x: x - 2, y: descriptor.height - (y + 3), width: 5, height: 5)
                gate.acquireBlocking()
                buffer.withUnsafeMutableBytes { raw in
                    graphContext.render(working, toBitmap: raw.baseAddress!, rowBytes: 5 * 16, bounds: rect, format: .RGBAf,
                                        colorSpace: WorkingSpaces.linearRec2020)
                }
                gate.release()
                _ = lease // the surface outlives the readback
                continuation.resume(returning: Self.mean(buffer, channels: 3).map { Double($0) })
            }
        }
        guard rgb.count == 3, rgb.allSatisfy(\.isFinite) else { return nil }
        let lab = Oklab.lab(fromRGB: Oklab.Vector(rgb[0], rgb[1], rgb[2]))
        let hue = Oklab.hue(lab)
        return StageSample(
            point: point, surface: isFull ? "full" : "fit", workingX: x, workingY: y, rgb: rgb, oklab: [lab.x, lab.y, lab.z], hue: hue,
            chroma: Oklab.chroma(lab), bandWeights: HueBands.weights(hue: hue)
        )
    }

    /// RGB means of `blocks`×`blocks` cells of a half texture, row-major from the top-left;
    /// cell (i, j) covers rows [i·H/blocks, (i+1)·H/blocks) and the same for columns.
    static func blockMeans(_ texture: any MTLTexture, blocks: Int) -> [[Float]] {
        let width = texture.width, height = texture.height
        var pixels = [Float16](repeating: 0, count: width * height * 4)
        pixels.withUnsafeMutableBytes { raw in
            texture.getBytes(raw.baseAddress!, bytesPerRow: width * 8, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        var sums = [[Double]](repeating: [0, 0, 0], count: blocks * blocks)
        var counts = [Double](repeating: 0, count: blocks * blocks)
        for y in 0..<height {
            let by = min(blocks - 1, y * blocks / height)
            for x in 0..<width {
                let cell = by * blocks + min(blocks - 1, x * blocks / width)
                let index = (y * width + x) * 4
                sums[cell][0] += Double(pixels[index]); sums[cell][1] += Double(pixels[index + 1]); sums[cell][2] += Double(pixels[index + 2])
                counts[cell] += 1
            }
        }
        return zip(sums, counts).map { sum, count in sum.map { Float($0 / max(1, count)) } }
    }

    static func mean(_ rgba: [Float], channels: Int) -> [Float] {
        let pixels = rgba.count / 4
        guard pixels > 0 else { return [] }
        return (0..<channels).map { channel in
            stride(from: channel, to: rgba.count, by: 4).reduce(Float(0)) { $0 + rgba[$1] } / Float(pixels)
        }
    }

    // MARK: Session

    public func statistics() -> RenderStatistics {
        let cache = fitCache.statistics
        var stats = state.withLock { $0.statistics }
        stats.fitCacheBytes = cache.bytes
        stats.fitCacheEntries = cache.entries
        stats.fitCacheLimitBytes = fitCache.limitBytes
        stats.pinnedEntries = cache.pinned
        stats.evictions = cache.evictions
        stats.presentationPoolTextures = pool.freeCount
        stats.fullSurfaceBytes = state.withLock { $0.full?.lease.byteCount ?? 0 }
        stats.peakInFlightCommandBuffers = context.gate.peak
        stats.inFlightCommandBuffers = context.gate.current
        if let diskCache {
            stats.diskCacheQuotaBytes = diskCache.quotaBytes
            stats.droppedDiskWrites += diskCache.droppedWrites
            stats.diskPendingWrites = diskCache.pendingWriteCount
            stats.diskAwaitedWrites = diskCache.awaitedWriteCount
            stats.diskCacheBytes = diskCache.knownBytes()
        }
        stats.lanePending = lane.pendingCount
        let analyses = analysisCache.counts
        stats.toneAnalysesComputed = analyses.computed
        stats.toneAnalysisCacheHits = analyses.hits
        stats.toneAnalysisCacheEntries = analyses.entries
        refine.fill(&stats)
        let stage = providerStage.withLock { ($0.dragDecodes, $0.sessionsEnded, $0.picks) }
        stats.providerDragDecodes = stage.0
        stats.providerDragSessionsEnded = stage.1
        stats.whiteBalancePicks = stage.2
        let sharpen = sharpenAnalysis.counts
        stats.sharpenThresholdsComputed = sharpen.computed
        stats.sharpenThresholdCacheHits = sharpen.hits
        stats.sharpenThresholdEstimates = sharpen.estimates
        stats.lastSharpenThresholdMilliseconds = sharpen.lastMilliseconds
        stats.lastSharpenThresholdSamples = sharpen.lastSamples
        stats.sharpenExportThresholds = sharpen.exports
        stats.lastSharpenExportThresholdMilliseconds = sharpen.lastExportMilliseconds
        let clarity = clarityAnalysis.counts
        stats.clarityAnalysesComputed = clarity.computed
        stats.clarityAnalysisCacheHits = clarity.hits
        stats.lastClarityAnalysisMilliseconds = clarity.lastMilliseconds
        stats.clarityExportFitDecodes = clarity.exportFitDecodes
        stats.lastClarityExportMilliseconds = clarity.lastExportMilliseconds
        return stats
    }

    /// Disk cache bytes (performs the bounded scan on first call; not on the main actor).
    public func diskCacheBytes() -> Int64 {
        diskCache?.currentBytes() ?? 0
    }

    public func resetSession() {
        releaseFullResolution()
        let inflight = state.withLock { state -> [Task<SurfaceLease, Error>] in
            let tasks = state.inflightFit.values.map { $0.task }
            state.inflightFit = [:]
            state.inspections = [:]
            state.pinnedInspections = [:]
            state.builtInInspections = [:]
            return tasks
        }
        inflight.forEach { $0.cancel() }
        fitCache.removeAll()
        pool.removeAll()
        analysisCache.removeAll()
        refine.cache.removeAll()
        sharpenAnalysis.removeAll()
        clarityAnalysis.removeAll()
        dehazeAnalysisStore.removeAll()
        whitesAnchors.removeAll()
        endProviderDrag()
        providerStage.withLock { $0.resolved = [:] }
    }

    // MARK: Tone analysis, Auto Tone and the histogram (S09)

    /// The analysis image of the source's current decode (operator sheet 2.0.1): found in the
    /// 8-entry cache by the materialized-surface key and the analysis version, else computed on
    /// the heavy lane (CPU) from the fit surface. It depends on the decode only (S08: so on the
    /// white balance, through the surface key), never on exposure or tone.
    ///
    /// S18a (analysis node v3): with a look the image is A3 = Look(Vig(A0)), keyed by the look's hash
    /// as well. A0 is found or computed as before (its own cache entry, shared by every look of the
    /// decode), then the CPU reference maps it once per (decode, look); a look change never decodes.
    ///
    /// Batch B1-J: S17b's route-B vignetting is the Vig of that definition (`lens`, one shared bump);
    /// the key gains its part. With neither a look nor a vignetting gain the image is A0 itself.
    func toneAnalysis(for source: RawSourceHandle, overrides: ProviderOverrides = .none, look: CameraLookReference? = nil,
                      lens: LensCorrectionValues? = nil) async throws -> ToneAnalysisImage {
        let surfaceKey = fitKey(source, overrides: overrides)
        let full = fitCache.lookup(surfaceKey).map { (width: $0.lease.fullWidth, height: $0.lease.fullHeight) }
        let vignetting = full.map { AnalysisNode.vignettingKey(lens, sourceWidth: $0.width, sourceHeight: $0.height) } ?? AnalysisNode.vignettingKeyNone
        guard look != nil || vignetting != AnalysisNode.vignettingKeyNone, let full else {
            return try await baseToneAnalysis(for: source, overrides: overrides)
        }
        let lookKey = ToneAnalysisCache.Key(surface: surfaceKey, version: ToneAnalysisImage.version, look: look?.sha256, vignetting: vignetting)
        if let cached = analysisCache.lookup(lookKey) { return cached }
        let tables = try look.map { try cameraLooks.tables(for: $0) }
        let base = try await baseToneAnalysis(for: source, overrides: overrides)
        let analysis: ToneAnalysisImage = try await lane.run(priority: DecodePriority.activeFit.rawValue) { _ in
            let interval = Self.decodeSignposts.beginInterval("lookAnalysis")
            defer { Self.decodeSignposts.endInterval("lookAnalysis", interval) }
            return ToneAnalysis.analysisInput(base, look: tables, vignetting: lens, sourceWidth: full.width, sourceHeight: full.height)
        }
        analysisCache.insert(analysis, for: lookKey)
        return analysis
    }

    /// A0: the analysis image of the materialized fit surface itself (analysis image v1, unchanged).
    func baseToneAnalysis(for source: RawSourceHandle, overrides: ProviderOverrides = .none) async throws -> ToneAnalysisImage {
        let surfaceKey = fitKey(source, overrides: overrides)
        let key = ToneAnalysisCache.Key(surface: surfaceKey, version: ToneAnalysisImage.version)
        if let cached = analysisCache.lookup(key) { return cached }
        guard let fit = fitCache.lookup(surfaceKey) else {
            throw PhotoError(.resourceUnavailable, retryability: .transient, safeDiagnostic: "the fit surface is not materialized")
        }
        let lease = fit.lease
        let analysis: ToneAnalysisImage = try await lane.run(priority: DecodePriority.activeFit.rawValue) { _ in
            let interval = Self.decodeSignposts.beginInterval("toneAnalysis")
            defer { Self.decodeSignposts.endInterval("toneAnalysis", interval) }
            return ToneAnalysis.make(surface: lease.texture)
        }
        analysisCache.insert(analysis, for: key)
        return analysis
    }

    public func autoTone(_ source: RawSourceHandle) async throws -> AutoToneResult {
        try await autoTone(source, overrides: .none)
    }

    /// S08 (C-8): Auto Tone analyzes the decode with the current white balance.
    public func autoTone(_ source: RawSourceHandle, overrides: ProviderOverrides) async throws -> AutoToneResult {
        try await autoTone(source, overrides: overrides, look: nil)
    }

    /// S18a (analysis node v3; docs/29: Auto Tone is defined on the current recipe up to the Basic
    /// stage): Auto Tone analyzes the decode with the current white balance **after the camera look**.
    ///
    /// ADR-144 (ruling Q5, D-W2): the result's `basicTone` keeps the version of the photo's existing operation
    /// (`values.basicTone`); on a photo without one it records the current version (``BasicToneValues/algorithmVersion``,
    /// read here in the caller's context: the solver runs detached). The numbers are the solver's either way.
    public func autoTone(_ source: RawSourceHandle, values: DevelopValues) async throws -> AutoToneResult {
        // Batch B1-J: after the route-B lens vignetting too (A3 = Look(Vig(A0))).
        let solved = try await autoTone(source, overrides: values.providerOverrides, look: values.cameraLook.look, lens: values.lens)
        guard values.basicTone.isIdentity else { return solved.keepingVersion(of: values.basicTone) }
        let tone = solved.tone
        let created = (try? BasicToneValues(contrast: tone.contrast, highlights: tone.highlights, shadows: tone.shadows, whites: tone.whites,
                                            blacks: tone.blacks)) ?? tone
        return AutoToneResult(exposure: solved.exposure, tone: created, report: solved.report)
    }

    private func autoTone(_ source: RawSourceHandle, overrides: ProviderOverrides, look: CameraLookReference?,
                          lens: LensCorrectionValues? = nil) async throws -> AutoToneResult {
        let analysis = try await toneAnalysis(for: source, overrides: overrides, look: look, lens: lens)
        // The searches are CPU work on about a megapixel: off the caller's actor and off the lane.
        return await Task.detached(priority: .userInitiated) { AutoToneSolver.solve(analysis) }.value
    }

    public func histogram(_ request: RenderRequest) async -> HistogramData? {
        // S17c: the histogram reads the same values as the frame (a pending CA filled from the store).
        let values = autoCAValues(request.values, source: request.source).values
        // ADR-140: the cached X₀ of this fit surface (the frame decoded it); never a decode for the histogram. P3b-2: the
        // statistic reads it too.
        let scene = Self.needsSceneTap(values) ? cachedFitSceneInput(request.source, overrides: request.values.providerOverrides) : nil
        guard let fit = fitCache.lookup(fitKey(request.source, overrides: request.values.providerOverrides)),
              let local = try? await frameContext(values: values, lease: fit.lease, scene: scene),
              let staged = try? stagedGraph(
                  values, input: Input(image: context.topDownImage(fit.lease.texture), lease: fit.lease, isFull: false), region: nil,
                  local: local, scene: scene
              )
        else { return nil }
        // S16: uncovered output (the fill) is not part of the photo: with a coverage image the
        // readback is premultiplied and the binner counts covered pixels only.
        let weighted = DevelopGraph.coveragePremultiplied(staged, kernels: kernels)
        guard staged.coverage == nil || weighted != nil else { return nil }
        let working = weighted ?? staged.image
        let coverageWeighted = weighted != nil
        let graphWidth = staged.outputSize?.width ?? fit.lease.descriptor.width
        let graphHeight = staged.outputSize?.height ?? fit.lease.descriptor.height
        let size = HistogramBinner.readbackSize(width: graphWidth, height: graphHeight)
        let scaleX = CGFloat(size.width) / CGFloat(graphWidth)
        let scaleY = CGFloat(size.height) / CGFloat(graphHeight)
        // Nearest sampling: every histogram sample is a real pixel of the graph output (an
        // averaging filter would hide small clipped areas).
        let scaled = scaleX < 1 || scaleY < 1
            ? working.samplingNearest().transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
            : working
        let graphContext = context.graphContext
        let gate = context.gate
        let lease = fit.lease
        let result: HistogramData? = await withCheckedContinuation { continuation in
            histogramQueue.async {
                var buffer = [Float](repeating: 0, count: size.width * size.height * 4)
                // One of the two in-flight command-buffer slots, like every other graph render.
                gate.acquireBlocking()
                buffer.withUnsafeMutableBytes { raw in
                    graphContext.render(scaled, toBitmap: raw.baseAddress!, rowBytes: size.width * 16,
                                        bounds: CGRect(x: 0, y: 0, width: size.width, height: size.height),
                                        format: .RGBAf, colorSpace: WorkingSpaces.linearSRGB)
                }
                gate.release()
                _ = lease // the surface outlives the readback
                continuation.resume(returning: HistogramBinner.histogram(rgba: buffer, width: size.width, height: size.height,
                                                                         coverageWeighted: coverageWeighted))
            }
        }
        if result != nil { state.withLock { $0.statistics.histogramsComputed += 1 } }
        return result
    }
}

/// Moves a fully decoded CGImage across a `@Sendable` boundary (CGImage is immutable).
struct UncheckedImage: @unchecked Sendable {
    let image: CGImage

    init(_ image: CGImage) {
        self.image = image
    }
}

/// Moves a Core Image context across a `@Sendable` boundary: CIContext is thread-safe.
struct UncheckedContext: @unchecked Sendable {
    let context: CIContext
    init(_ context: CIContext) { self.context = context }
}
