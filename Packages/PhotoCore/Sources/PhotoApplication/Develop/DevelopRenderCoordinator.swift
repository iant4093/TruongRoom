import Foundation
import PhotoContracts
import PhotoDomain

/// What the coordinator reports to the main actor. Every event carries the variant and
/// presentation generation it belongs to; the presenter drops anything stale.
public enum DevelopEvent: Sendable {
    /// Availability or inspection result of the active photo.
    case sourceState(variantID: VariantID, generation: Int64, state: DevelopSourceState, inspection: SourceInspection?, handle: RawSourceHandle?)
    /// A placeholder frame (embedded camera preview or cached rendered preview).
    case placeholder(PresentationFrame)
    /// The fit surface exists: the controller issues the render of its current state.
    case fitReady(variantID: VariantID, generation: Int64, descriptor: BufferDescriptor)
    case frame(request: RenderRequest, frame: PresentationFrame)
    case renderFailed(request: RenderRequest, error: PhotoError)
    /// A pending request was replaced by a newer one before it started.
    case superseded(request: RenderRequest)
    case fullResolution(variantID: VariantID, generation: Int64, status: FullResolutionStatus)
    case fullResolutionFailed(variantID: VariantID, generation: Int64, error: PhotoError)
    /// A neighbor's fit surface was materialized in advance.
    case prefetched(variantID: VariantID, descriptor: BufferDescriptor, seconds: Double)
    /// ADR-091: the active photo's decode waits for memory on the heavy lane (Develop shows
    /// "Waiting for memory…"), or that wait ended. Apply only a `wait.sequence` newer than the last.
    case memoryWait(variantID: VariantID, generation: Int64, wait: MemoryAdmissionWait)
    /// ADR-091: the active photo's decode failed for TruongRoom's own memory limit after the
    /// bounded wait. Delivered right before the `.sourceState` that reports the failure.
    case memoryFailed(variantID: VariantID, generation: Int64, error: PhotoError)
}

/// Why prefetch is paused (S04 brief 4.3: slider gestures and memory warnings).
public enum PrefetchPause: String, Sendable, Hashable {
    case gesture
    case memoryWarning
    case fullResolution
}

/// Neighbor selection and timing (S04 brief 4.3): the two neighbors (next, then previous)
/// in displayed order, fit only, 250 ms after the last navigation with no pending active
/// work, never while paused.
public enum PrefetchPolicy {
    public static let idleDelay: Duration = .milliseconds(250)
    public static let neighborCount = 2

    public static func neighbors(of active: VariantID, in order: DisplayedOrder) -> [VariantID] {
        guard let index = order.index(of: active) else { return [] }
        var result: [VariantID] = []
        if index + 1 < order.count { result.append(order.ids[index + 1]) }
        if index > 0 { result.append(order.ids[index - 1]) }
        return result
    }
}

/// S07 latency experiments (brief 5.3, E4), off by default and enabled only for profiling runs
/// under the UI-test guard; a change is adopted only with evidence.
public struct DevelopRenderExperiments: Sendable, Hashable {
    /// E4: start the pending render when the GPU completes, before the frame is delivered to the
    /// main actor (still ≤ 2 command buffers). Default: deliver, then start (S04).
    public var startPendingBeforeDelivery: Bool

    public init(startPendingBeforeDelivery: Bool = false) {
        self.startPendingBeforeDelivery = startPendingBeforeDelivery
    }
}

/// Lane I's state for `app-metrics.jsonl` (renders in flight and pending), readable from any thread.
public final class RenderPipelineGauge: Sendable {
    private let state = LockedState((inFlight: 0, pending: 0, started: 0, superseded: 0))

    public init() {}

    func update(inFlight: Bool, pending: Bool) {
        state.withLock { state in
            state.inFlight = inFlight ? 1 : 0
            state.pending = pending ? 1 : 0
        }
    }

    func noteStarted() { state.withLock { $0.started += 1 } }
    func noteSuperseded() { state.withLock { $0.superseded += 1 } }

    public func snapshot() -> (inFlight: Int, pending: Int, started: Int, superseded: Int) {
        state.withLock { $0 }
    }
}

/// Everything the coordinator needs to open the active photo.
public struct DevelopOpenContext: Sendable, Hashable {
    public let generation: Int64
    /// The operation values Develop shows (the predicted head's; G3: the one carrier).
    public let values: DevelopValues
    public let view: ViewTransform
    public let display: DisplaySpace
    public let catalogID: CatalogID?
    public let inputTimestamp: TimeInterval?

    public init(generation: Int64, values: DevelopValues, view: ViewTransform, display: DisplaySpace,
                catalogID: CatalogID?, inputTimestamp: TimeInterval?) {
        self.generation = generation
        self.values = values
        self.view = view
        self.display = display
        self.catalogID = catalogID
        self.inputTimestamp = inputTimestamp
    }
}

/// Develop's render coordinator (S04 brief section 4.3; document 26), local until S07's
/// shared scheduler:
/// - opening a photo: availability and change checks (no decode of a changed, offline or
///   missing original), then memory fit → disk "Cached preview" (the head) → embedded camera
///   preview → inspection → fit materialization → the accurate frame;
/// - rendering: one request in flight and **one pending** (a newer request replaces the
///   pending one); the GPU bound of two command buffers is the service's;
/// - prefetch of two neighbors after 250 ms idle, paused during gestures, memory warnings
///   and full-resolution work, cancelled on every photo switch;
/// - full resolution for the active photo only;
/// - S08: provider-stage operations (white balance): every materialization uses the inspection
///   resolved for the shown values' provider overrides; a change of them re-materializes
///   (``materialize(_:generation:)``) while the last frame stays on screen, and a superseded
///   re-materialization is cancelled.
/// It never reads the catalog (the main actor passes the records) and never commits edits.
///
/// S20d (S20 brief section 6.1, "one viewer, three hosts"): the Library loupe and Develop's Before
/// pane each run their own coordinator with this same contract (one request in flight, one pending,
/// newer replaces older). Its `role` is stamped on its placeholders. A coordinator created with
/// `sharesActiveSurfaces` (the Before pane, which shows Develop's active photo beside Develop's own
/// coordinator) leaves the service's shared state to Develop: it never pins surfaces, never enters or
/// releases full resolution, never ends a provider drag, never forwards memory pressure and never
/// resets the session. ``close()`` stops a viewer's work without resetting the shared service.
public actor DevelopRenderCoordinator {
    public typealias Resolve = @Sendable (SourceRootID, String) async throws -> URL
    public typealias Deliver = @MainActor @Sendable (DevelopEvent) -> Void
    /// S23c: the promoted artifact file of a kept Smart Preview in the open catalog, or nil.
    public typealias ProxyResolve = @Sendable (SHA256Digest) async -> URL?

    private let service: any DevelopRenderService
    private let resolve: Resolve
    private let fileAccess: any ImportFileAccess
    private let deliver: Deliver
    /// Its own light file worker (stat and resolve only), kept separate from lane F (C7-15).
    private let worker = BlockingWorker(label: "app.truongroom.develop.files", jobClass: .fileDevelop)
    private let experiments: DevelopRenderExperiments
    /// Lane I (S07 metrics).
    public nonisolated let gauge = RenderPipelineGauge()
    /// S20d: the pane this coordinator renders for (stamped on its placeholders).
    public nonisolated let role: FrameRole
    /// S20d: a companion of Develop's own coordinator on the same active photo (the Before pane).
    public nonisolated let sharesActiveSurfaces: Bool

    private var activeTask: Task<Void, Never>?
    /// `inspection` is the base one (read-back defaults; the As-Shot values the rows show).
    private var active: (record: DevelopSourceRecord, generation: Int64, handle: RawSourceHandle?, inspection: SourceInspection?)?
    /// S08: the provider overrides of the values Develop shows (the open's, then the latest
    /// `materialize`), and the re-materialization for them.
    private var activeOverrides = ProviderOverrides.none
    private var overrideTask: Task<Void, Never>?
    private var renderInFlight = false
    private var pendingRender: RenderRequest?
    private var lastStartedSequence: UInt64 = 0
    private var fullTask: Task<Void, Never>?
    private var prefetchTask: Task<Void, Never>?
    private var neighbors: [DevelopSourceRecord] = []
    private var paused: Set<PrefetchPause> = []
    private var criticalMemory = false
    /// Resolved URLs only (no bookmark round trip when returning to a neighbor). The file's
    /// availability, size and modification time are checked again before every decode:
    /// a file changed or taken offline mid-session is reported as such, never decoded under
    /// its import-time hash (S04 review).
    private var resolvedURLs: [VariantID: URL] = [:]
    /// The last handle that passed the checks (for storing previews of a frame just shown).
    private var checkedHandles: [VariantID: RawSourceHandle] = [:]
    /// S23c: resolves a kept Smart Preview (an offline Lightroom original's proxy) to its file.
    private var proxyResolve: ProxyResolve?

    /// S23c (ADR-054.2; docs/20 PROXY-1): set by the composition root; without it an offline
    /// Lightroom original is shown offline even when its Smart Preview was kept.
    public func setProxyResolver(_ resolve: @escaping ProxyResolve) {
        proxyResolve = resolve
    }

    /// The decoder block of ``pinnedDecoderBlock(_:_:)``, except on a Lightroom Smart Preview proxy:
    /// the proxy is a DNG of the photo, not the original, so neither the original's pin (edits on a
    /// proxy do not pin, S23 brief section 8) nor its rendered/RAW kind applies to it.
    func decoderBlock(_ record: DevelopSourceRecord, _ recipe: DevelopRecipe, _ inspection: SourceInspection) -> DevelopSourceState? {
        if record.lightroomOffline?.hasProxy == true { return nil }
        return Self.pinnedDecoderBlock(recipe, inspection)
    }

    /// ADR-091: the renderer's memory-wait reports are forwarded (registered with the first open,
    /// removed with the coordinator; other coordinators of the same renderer keep their own
    /// registration, batch B1-G) and the newest one forwarded so far.
    private var memoryObserverID: UUID?
    private var lastMemoryWaitSequence: UInt64 = 0

    public init(
        service: any DevelopRenderService, resolve: @escaping Resolve, fileAccess: any ImportFileAccess, deliver: @escaping Deliver,
        experiments: DevelopRenderExperiments = DevelopRenderExperiments(), role: FrameRole = .after, sharesActiveSurfaces: Bool = false
    ) {
        self.service = service
        self.resolve = resolve
        self.fileAccess = fileAccess
        self.deliver = deliver
        self.experiments = experiments
        self.role = role
        self.sharesActiveSurfaces = sharesActiveSurfaces
    }

    // MARK: Active photo

    /// Opens `record` as the active photo for presentation generation `context.generation`.
    /// Cancels the previous open, its full-resolution work and every prefetch.
    public func open(_ record: DevelopSourceRecord, context: DevelopOpenContext) {
        activeTask?.cancel()
        prefetchTask?.cancel()
        prefetchTask = nil
        overrideTask?.cancel()
        overrideTask = nil
        if !sharesActiveSurfaces { service.endProviderDrag() }
        leaveFullResolution()
        pendingRender = nil
        active = (record, context.generation, nil, nil)
        activeOverrides = context.values.providerOverrides
        pinSurfaces()
        observeMemoryWaits()
        activeTask = Task { [weak self] in
            await self?.runOpen(record, context: context)
        }
    }

    private func runOpen(_ record: DevelopSourceRecord, context: DevelopOpenContext) async {
        let variant = record.variantID
        let generation = context.generation
        func report(_ state: DevelopSourceState, _ inspection: SourceInspection? = nil, _ handle: RawSourceHandle? = nil) async {
            await deliver(.sourceState(variantID: variant, generation: generation, state: state, inspection: inspection, handle: handle))
        }
        let checked = await check(record)
        guard !Task.isCancelled, isActive(variant, generation) else { return }
        let handle: RawSourceHandle
        switch checked {
        case .failure(let failure):
            await report(failure.state)
            return
        case .success(let resolved):
            handle = resolved
        }
        // A head the strict decoder rejected blocks rendering; its bytes stay untouched.
        guard let headRecipe = record.recipe else {
            await report(.unknownRecipe)
            return
        }
        active?.handle = handle
        pinSurfaces()

        // 1. Memory: the fit surface and inspection are already here (S08: the surface of the
        // shown values' provider overrides).
        let overrides = context.values.providerOverrides
        if service.hasFitSurface(for: handle, overrides: overrides), let inspection = service.cachedInspection(for: handle),
           let resolved = try? service.resolvedInspection(inspection, overrides: overrides) {
            active?.inspection = inspection
            if let blocked = decoderBlock(record, headRecipe, inspection) {
                await report(blocked, inspection, handle)
                return
            }
            await report(.decodable, inspection, handle)
            if let descriptor = try? await service.materializeFit(handle, inspection: resolved, priority: .activeFit) {
                await deliver(.fitReady(variantID: variant, generation: generation, descriptor: descriptor))
            }
            schedulePrefetch()
            return
        }
        await report(.loading, nil, handle)

        // 2./3. Placeholders: the cached rendered preview of exactly the head (EV 0 only),
        // else the embedded camera preview.
        let placeholder = PlaceholderRequest(
            variantID: variant, generation: generation, url: handle.url, orientation: handle.orientation,
            imageWidth: handle.orientation.orientedSize(width: record.declaredWidth, height: record.declaredHeight).width,
            imageHeight: handle.orientation.orientedSize(width: record.declaredWidth, height: record.declaredHeight).height,
            sourceHash: handle.sourceHash, headRecipeHash: record.headRecipeHash, catalogID: context.catalogID,
            view: context.view, diagnostic: .none, display: context.display, inputTimestamp: context.inputTimestamp, role: role
        )
        var shownPlaceholder = false
        // S16: the cached preview of a head with a geometry node shows its output frame (crop,
        // turns), so its placeholder stands for that frame's size, not the source's.
        let headPlan = GeometryPlan(values: headRecipe.values, sourceWidth: placeholder.imageWidth, sourceHeight: placeholder.imageHeight)
        let cachedPlaceholder = headPlan.isRenderIdentity ? placeholder : PlaceholderRequest(
            variantID: variant, generation: generation, url: handle.url, orientation: handle.orientation,
            imageWidth: headPlan.outputWidth, imageHeight: headPlan.outputHeight, sourceHash: handle.sourceHash,
            headRecipeHash: record.headRecipeHash, catalogID: context.catalogID, view: context.view, diagnostic: .none,
            display: context.display, inputTimestamp: context.inputTimestamp, role: role
        )
        // The cached preview is keyed by the head recipe hash (every operation value included).
        if context.values == headRecipe.values,
           let cached = try? await service.renderCachedPreview(cachedPlaceholder) {
            guard !Task.isCancelled else { return }
            await deliver(.placeholder(cached))
            shownPlaceholder = true
        }
        // A RAW file's embedded camera preview, or a rendered (JPEG/HEIC/TIFF/PNG) file's bounded
        // ImageIO thumbnail ("file preview"; none over the pixel or memory limits). ADR-093.1: a
        // rendered file's settled fit is its full decode, which takes long for a large file, so the
        // file preview is its immediate placeholder (ADR-115 review E/F finding 6). Both are
        // `.embedded` placeholders: labeled, never a render of the recipe, never stored as a preview.
        // An unsupported rendered file (CMYK, alpha…) keeps this labeled preview (S19d-1).
        if !shownPlaceholder, let embedded = try? await service.renderEmbeddedPreview(placeholder) {
            guard !Task.isCancelled else { return }
            await deliver(.placeholder(embedded))
        }
        guard !Task.isCancelled, isActive(variant, generation) else { return }

        // 4. Inspection (Tier C → explicit unsupported state, never a black frame).
        let inspection: SourceInspection
        do {
            inspection = try await service.inspect(handle, decoderSelection: RecipeProviderConfig.providerDefault, priority: .activeFit)
        } catch {
            guard !Task.isCancelled else { return }
            await report(await failureState(record, error: error, unsupportedIfEmpty: false), nil, handle)
            return
        }
        guard !Task.isCancelled, isActive(variant, generation) else { return }
        active?.inspection = inspection
        if case .unsupported(let reason) = inspection.inspection.decodability {
            // Its labeled preview (camera or file) was asked for above, before the inspection.
            await report(.unsupported(reason), inspection, handle)
            schedulePrefetch()
            return
        }
        if let blocked = decoderBlock(record, headRecipe, inspection) {
            await report(blocked, inspection, handle)
            schedulePrefetch()
            return
        }
        await report(.loading, inspection, handle)

        // 5. The accurate fit surface (S08: decoded with the shown values' provider overrides;
        // a provider that cannot apply them refuses: `unsupportedOperation`, never As Shot).
        do {
            let resolved = try service.resolvedInspection(inspection, overrides: overrides)
            let descriptor = try await service.materializeFit(handle, inspection: resolved, priority: .activeFit)
            guard !Task.isCancelled, isActive(variant, generation) else { return }
            await report(.decodable, inspection, handle)
            await deliver(.fitReady(variantID: variant, generation: generation, descriptor: descriptor))
        } catch {
            guard !Task.isCancelled else { return }
            await reportMemoryFailure(error, variant: variant, generation: generation)
            await report(await failureState(record, error: error, unsupportedIfEmpty: true), inspection, handle)
        }
        schedulePrefetch()
    }

    // MARK: Memory admission (ADR-091)

    private func observeMemoryWaits() {
        guard memoryObserverID == nil else { return }
        // Called on the heavy lane thread: only hands the value to this actor.
        memoryObserverID = service.addMemoryAdmissionObserver { [weak self] wait in
            Task { await self?.memoryWaitChanged(wait) }
        }
    }

    deinit {
        if let memoryObserverID { service.removeMemoryAdmissionObserver(memoryObserverID) }
    }

    /// Forwards a wait of the active photo's decode to Develop (older reports are dropped: the
    /// hops from the lane thread may arrive out of order).
    private func memoryWaitChanged(_ wait: MemoryAdmissionWait) async {
        guard wait.sequence > lastMemoryWaitSequence else { return }
        lastMemoryWaitSequence = wait.sequence
        guard let active, wait.sourceHash == nil || wait.sourceHash == active.record.sourceHash else { return }
        await deliver(.memoryWait(variantID: active.record.variantID, generation: active.generation, wait: wait))
    }

    /// The decode failed for TruongRoom's memory limit (after the bounded wait): Develop is told
    /// before the failed state, so its status names the limit and it can re-open once later.
    private func reportMemoryFailure(_ error: any Error, variant: VariantID, generation: Int64) async {
        guard let typed = error as? PhotoError, typed.memoryAdmission != nil else { return }
        await deliver(.memoryFailed(variantID: variant, generation: generation, error: typed))
    }

    /// S08: the shown values' provider overrides changed (a white balance gesture ended, a typed
    /// value, a reset, the picker, undo/redo across a white balance step). The fit surface of
    /// the new decode configuration is materialized (a cache hit for a recent value, else a
    /// decode at active priority after the file is checked again), then `.fitReady` asks for
    /// the accurate frame; the controller keeps the last frame on screen meanwhile. A newer call
    /// cancels this one: its decode never starts if it has not (a running native call finishes
    /// and stays in the LRU).
    public func materialize(_ values: DevelopValues, generation: Int64) {
        let overrides = values.providerOverrides
        guard let active, active.generation <= generation, let handle = active.handle, let inspection = active.inspection,
              inspection.config != nil
        else { return }
        activeOverrides = overrides
        overrideTask?.cancel()
        let record = active.record
        let variant = record.variantID
        let service = self.service
        let deliver = self.deliver
        overrideTask = Task { [weak self] in
            if let self, case .failure(let failure) = await self.check(record) {
                guard !Task.isCancelled else { return }
                await deliver(.sourceState(variantID: variant, generation: generation, state: failure.state, inspection: nil, handle: nil))
                return
            }
            do {
                let resolved = try service.resolvedInspection(inspection, overrides: overrides)
                let descriptor = try await service.materializeFit(handle, inspection: resolved, priority: .activeFit)
                guard !Task.isCancelled else { return }
                await deliver(.fitReady(variantID: variant, generation: generation, descriptor: descriptor))
            } catch {
                guard !Task.isCancelled, let self else { return }
                await self.reportMemoryFailure(error, variant: variant, generation: generation)
                let state = await self.failureState(record, error: error, unsupportedIfEmpty: false)
                await deliver(.sourceState(variantID: variant, generation: generation, state: state, inspection: nil, handle: nil))
            }
        }
    }

    /// S08: the gesture on a provider-stage control ended: a drag tick still pending is dropped
    /// (the accurate frame of the final value follows through ``materialize(_:generation:)``),
    /// and the drag preview's provider objects are released.
    public func endProviderDrag() {
        if let pending = pendingRender, pending.interaction == .providerDrag {
            pendingRender = nil
            gauge.noteSuperseded()
            gauge.update(inFlight: renderInFlight, pending: false)
            let deliver = self.deliver
            Task { await deliver(.superseded(request: pending)) }
        }
        if !sharesActiveSurfaces { service.endProviderDrag() }
    }

    /// D4-2 (S05; S04b): a recipe that pins a decoder renders with exactly that decoder. The
    /// handle carries the pin (``check(_:)``), so the service's inspection is the pinned one: the
    /// default inspection when the pin is the provider's default, the pinned decoder's own
    /// inspection when it is offered but not the default, and an inspection without a
    /// configuration (`unavailableDecoder`) when it is not offered. Rendering is blocked only in
    /// that last case ("Edited with Apple RAW decoder <v>, which this macOS no longer offers", with
    /// the upgrade command); there is never a silent fallback to another decoder (WF-05). The
    /// configuration check stays as a backstop (an inspection resolved for another recipe).
    ///
    /// S19d-1: a recipe and the provider that inspected the file must be of the same kind (a
    /// rendered recipe with the rendered provider, a camera RAW recipe with a RAW provider).
    /// Import writes the baseline from the same ImageIO type, so a mismatch means the catalog
    /// and the file disagree: rendering is blocked as an integrity failure, never guessed. This
    /// is checked first: a pinned camera RAW recipe on a rendered file is a mismatch, not an
    /// unavailable decoder.
    public static func pinnedDecoderBlock(_ recipe: DevelopRecipe, _ inspection: SourceInspection) -> DevelopSourceState? {
        if inspection.inspection.decodability.isDecodable, recipe.providerConfig.isRendered != inspection.inspection.isRenderedSource {
            return .failed(.integrityFailure)
        }
        guard recipe.providerConfig.isPinned, let pinned = recipe.providerConfig.decoderVersion else { return nil }
        if let unavailable = inspection.unavailableDecoder { return .decoderUnavailable(version: unavailable) }
        guard let config = inspection.config else { return nil }
        if recipe.providerConfig.providerID == config.providerID, pinned == config.decoderVersion { return nil }
        return .decoderUnavailable(version: pinned)
    }

    /// S04b: the decoder state of each record for the Library's "Update to Current Apple RAW
    /// Decoder…" plan: availability checks and an inspection with the record's pin (at prefetch
    /// priority, one at a time; cached inspections answer at once). A record that is unpinned,
    /// already on its file's default, unavailable or not decodable has no candidate (nil).
    /// `isCancelled` stops between records.
    public func decoderUpgradeCandidates(
        for records: [DevelopSourceRecord], isCancelled: @Sendable () -> Bool = { false }
    ) async -> [VariantID: DecoderUpgradeCandidate] {
        var result: [VariantID: DecoderUpgradeCandidate] = [:]
        for record in records {
            guard !isCancelled(), !Task.isCancelled else { break }
            guard let recipe = record.recipe, recipe.providerConfig.isPinned else { continue }
            guard case .success(let handle) = await check(record) else { continue }
            guard let inspection = try? await service.inspect(handle, decoderSelection: RecipeProviderConfig.providerDefault,
                                                               priority: .prefetch)
            else { continue }
            if let candidate = DecoderUpgradeCandidate.make(recipe.providerConfig, inspection: inspection.inspection) {
                result[record.variantID] = candidate
            }
        }
        return result
    }

    private func isActive(_ variant: VariantID, _ generation: Int64) -> Bool {
        active?.record.variantID == variant && active?.generation == generation
    }

    /// Availability and change checks before any decode (S04 brief 2.6): an original whose
    /// size or modification time differs from what import verified is not rendered; an
    /// unreachable root is offline; a missing file is missing.
    private func check(_ record: DevelopSourceRecord) async -> Result<RawSourceHandle, CheckFailure> {
        // S23c: an offline Lightroom original renders its kept Smart Preview, a hash-named read-only
        // artifact of the open catalog (its own source hash keys every cache, never the original's).
        if record.availability == .offline, let offline = record.lightroomOffline {
            guard let proxy = offline.smartPreview, let proxyResolve, let url = await proxyResolve(proxy.hash) else {
                return .failure(CheckFailure(.offline))
            }
            let fileAccess = self.fileAccess
            let facts = try? await worker.run { try fileAccess.readFacts(of: url, hashContent: false, isCancelled: { false }) }
            guard let facts, facts.byteLength == proxy.byteLength else { return .failure(CheckFailure(.failed(.integrityFailure))) }
            let handle = RawSourceHandle(
                url: url, sourceHash: proxy.hash, orientation: ExifOrientation(normalizing: record.orientation),
                declaredWidth: offline.proxyWidth, declaredHeight: offline.proxyHeight, cameraModel: record.model
            )
            if checkedHandles.count > 4096 { checkedHandles.removeAll() }
            checkedHandles[record.variantID] = handle
            return .success(handle)
        }
        switch record.availability {
        case .available: break
        case .offline: return .failure(CheckFailure(.offline))
        case .missing: return .failure(CheckFailure(.missing))
        case .changed: return .failure(CheckFailure(.changed))
        }
        guard let sourceHash = record.sourceHash else {
            return .failure(CheckFailure(.failed(.integrityFailure)))
        }
        let url: URL
        if let known = resolvedURLs[record.variantID] {
            url = known
        } else {
            do {
                url = try await resolve(record.rootID, record.relativePath)
            } catch {
                return .failure(CheckFailure(.offline))
            }
            if resolvedURLs.count > 4096 { resolvedURLs.removeAll() }
            resolvedURLs[record.variantID] = url
        }
        let fileAccess = self.fileAccess
        let facts: SourceReadFacts
        do {
            facts = try await worker.run { try fileAccess.readFacts(of: url, hashContent: false, isCancelled: { false }) }
        } catch {
            let code = (error as? PhotoError)?.code
            if code == .permissionDenied { return .failure(CheckFailure(.offline)) }
            // An absent root folder, or one now on a different volume than the import
            // recorded (a detached disk leaves an empty mount point), is offline; a file
            // missing inside a present root on its volume is missing.
            let depth = record.relativePath.split(separator: "/", omittingEmptySubsequences: true).count
            var root = url
            for _ in 0..<max(depth, 1) { root = root.deletingLastPathComponent() }
            let rootURL = root
            let expectedVolume = record.volumeUUID
            let reachable = (try? await worker.run { () -> Bool in
                guard FileManager.default.fileExists(atPath: rootURL.path(percentEncoded: false)) else { return false }
                guard let expectedVolume else { return true }
                let volume = try? rootURL.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
                return volume == expectedVolume
            }) ?? false
            return .failure(CheckFailure(reachable ? .missing : .offline))
        }
        if facts.byteLength != record.verifiedSize
            || (record.verifiedModificationNanoseconds != nil && facts.modificationNanoseconds != record.verifiedModificationNanoseconds) {
            return .failure(CheckFailure(.changed))
        }
        // S04b: the handle carries the head recipe's decoder pin, so every inspection, decode and
        // render of this photo resolves that decoder (``DecoderSelection``).
        let handle = RawSourceHandle(
            url: url, sourceHash: sourceHash, orientation: ExifOrientation(normalizing: record.orientation),
            declaredWidth: record.declaredWidth, declaredHeight: record.declaredHeight, cameraModel: record.model,
            decoderPin: DecoderPin(record.recipe?.providerConfig),
            builtInLensCorrection: record.recipe?.providerConfig.builtInLensCorrection?.enabled
        )
        if checkedHandles.count > 4096 { checkedHandles.removeAll() }
        checkedHandles[record.variantID] = handle
        return .success(handle)
    }

    /// The state for a failed inspection or decode: when the file is no longer available or
    /// has changed since the checks, that is the state (never a false "Unsupported RAW");
    /// otherwise the provider's typed failure.
    private func failureState(_ record: DevelopSourceRecord, error: any Error, unsupportedIfEmpty: Bool) async -> DevelopSourceState {
        if case .failure(let failure) = await check(record) { return failure.state }
        let code = (error as? PhotoError)?.code ?? .ioFailure
        guard unsupportedIfEmpty, code == .unsupportedFormat else { return .failed(code) }
        // A rendered file whose decode produced nothing is "can't be read as an image", never
        // a false "Unsupported RAW" (S19d-1).
        return .unsupported(record.recipe?.providerConfig.isRendered == true ? .renderedUndecodable : .emptyOutput)
    }

    struct CheckFailure: Error {
        let state: DevelopSourceState
        init(_ state: DevelopSourceState) { self.state = state }
    }

    // MARK: Rendering (one in flight, one pending)

    public func render(_ request: RenderRequest) {
        // Arrival order between tasks is not guaranteed: never let an older request replace
        // a newer one (pending or started).
        guard request.sequence == 0 || request.sequence > lastStartedSequence else {
            Task { await deliver(.superseded(request: request)) }
            return
        }
        if renderInFlight {
            if let pending = pendingRender, pending.sequence > request.sequence, request.sequence != 0 {
                Task { await deliver(.superseded(request: request)) }
                return
            }
            if let replaced = pendingRender {
                gauge.noteSuperseded()
                Task { await deliver(.superseded(request: replaced)) }
            }
            pendingRender = request
            gauge.update(inFlight: true, pending: true)
            return
        }
        start(request)
    }

    private func start(_ request: RenderRequest) {
        renderInFlight = true
        lastStartedSequence = max(lastStartedSequence, request.sequence)
        gauge.noteStarted()
        gauge.update(inFlight: true, pending: pendingRender != nil)
        let service = self.service
        let deliver = self.deliver
        let early = experiments.startPendingBeforeDelivery
        Task { [weak self] in
            let event: DevelopEvent
            do {
                let frame = try await service.render(request)
                event = .frame(request: request, frame: frame)
            } catch {
                let typed = error as? PhotoError ?? PhotoError(.resourceUnavailable, safeDiagnostic: "render failed")
                event = .renderFailed(request: request, error: typed)
            }
            if early {
                // E4: the next render starts at GPU completion, before the main-actor hop.
                await self?.renderFinished()
                await deliver(event)
            } else {
                await deliver(event)
                await self?.renderFinished()
            }
        }
    }

    private func renderFinished() {
        renderInFlight = false
        gauge.update(inFlight: false, pending: pendingRender != nil)
        if let next = pendingRender {
            pendingRender = nil
            start(next)
        }
    }

    /// After an accurate fit render of exactly the Saved head: write the disk preview and
    /// thumbnails (with the head's operation values; keyed by the head recipe hash, D4-14).
    public func storePreviews(record: DevelopSourceRecord, catalogID: CatalogID?) {
        guard let recipe = record.recipe, let handle = checkedHandles[record.variantID],
              let inspection = service.cachedInspection(for: handle), decoderBlock(record, recipe, inspection) == nil
        else { return }
        service.storeRenderedPreviews(
            source: handle, inspection: inspection, headRecipeHash: record.headRecipeHash, values: recipe.values,
            catalogID: catalogID
        )
    }

    // MARK: Full resolution (100%)

    /// Materializes the active photo at full resolution, visible bands first.
    public func enterFullResolution(generation: Int64, visible: PixelRect) {
        // S20d: a companion never owns the service's one full-resolution surface.
        guard !sharesActiveSurfaces else { return }
        fullTask?.cancel()
        // S08: the full-resolution surface of the shown values' provider overrides.
        guard let active, active.generation <= generation, let handle = active.handle, let base = active.inspection,
              base.config != nil, let inspection = try? service.resolvedInspection(base, overrides: activeOverrides)
        else { return }
        let variant = active.record.variantID
        let service = self.service
        let deliver = self.deliver
        paused.insert(.fullResolution)
        prefetchTask?.cancel()
        let record = active.record
        fullTask = Task { [weak self] in
            // The file is checked again first: 100% may be requested long after the open.
            if let self, case .failure(let failure) = await self.check(record) {
                guard !Task.isCancelled else { return }
                await deliver(.sourceState(variantID: variant, generation: generation, state: failure.state, inspection: nil, handle: nil))
                return
            }
            do {
                let status = try await service.materializeFull(handle, inspection: inspection, visible: visible)
                guard !Task.isCancelled else { return }
                await deliver(.fullResolution(variantID: variant, generation: generation, status: status))
            } catch {
                guard !Task.isCancelled else { return }
                let typed = error as? PhotoError ?? PhotoError(.resourceUnavailable, safeDiagnostic: "full-resolution render failed")
                await deliver(.fullResolutionFailed(variantID: variant, generation: generation, error: typed))
            }
        }
    }

    /// Back to fit (or another photo): pending bands are cancelled and the surface freed.
    public func leaveFullResolution() {
        fullTask?.cancel()
        fullTask = nil
        if !sharesActiveSurfaces { service.releaseFullResolution() }
        if paused.remove(.fullResolution) != nil { schedulePrefetch() }
    }

    // MARK: Prefetch

    /// The active photo's neighbors in displayed order (records read by the main actor).
    public func setNeighbors(_ records: [DevelopSourceRecord]) {
        neighbors = Array(records.prefix(PrefetchPolicy.neighborCount))
        pinSurfaces()
        schedulePrefetch()
    }

    public func setPaused(_ reason: PrefetchPause, _ isPaused: Bool) {
        if isPaused {
            paused.insert(reason)
            prefetchTask?.cancel()
            prefetchTask = nil
        } else if paused.remove(reason) != nil {
            schedulePrefetch()
        }
    }

    public func memoryPressure(_ level: MemoryPressureLevel) {
        switch level {
        case .normal:
            criticalMemory = false
            setPaused(.memoryWarning, false)
        case .warning:
            setPaused(.memoryWarning, true)
        case .critical:
            criticalMemory = true
            setPaused(.memoryWarning, true)
        }
        pinSurfaces()
        if !sharesActiveSurfaces { service.handleMemoryPressure(level) }
    }

    /// S20d: pins this coordinator's active photo and neighbors again (another viewer pinned its
    /// own while this one's workspace was hidden). A companion pins nothing.
    public func reassertPins() {
        pinSurfaces()
    }

    private func pinSurfaces() {
        guard !sharesActiveSurfaces else { return }
        var hashes: Set<SHA256Digest> = []
        if let hash = active?.record.sourceHash { hashes.insert(hash) }
        if !criticalMemory {
            for record in neighbors { if let hash = record.sourceHash { hashes.insert(hash) } }
        }
        service.pinSurfaces(for: hashes)
    }

    private func schedulePrefetch() {
        prefetchTask?.cancel()
        guard paused.isEmpty, !neighbors.isEmpty, activeTask != nil else { return }
        let targets = neighbors
        let generation = active?.generation
        prefetchTask = Task { [weak self] in
            try? await Task.sleep(for: PrefetchPolicy.idleDelay)
            for record in targets {
                guard !Task.isCancelled, let self else { return }
                await self.prefetch(record, generation: generation)
            }
        }
    }

    private func prefetch(_ record: DevelopSourceRecord, generation: Int64?) async {
        guard paused.isEmpty, !renderInFlight, pendingRender == nil, active?.generation == generation else { return }
        guard case .success(let handle) = await check(record), !Task.isCancelled else { return }
        guard let recipe = record.recipe else { return }
        // S08: the neighbor's own head white balance (its provider overrides).
        let overrides = recipe.values.providerOverrides
        if service.hasFitSurface(for: handle, overrides: overrides) { return }
        let started = ContinuousClock.now
        do {
            let inspection = try await service.inspect(handle, decoderSelection: RecipeProviderConfig.providerDefault, priority: .prefetch)
            guard inspection.inspection.decodability.isDecodable, !Task.isCancelled else { return }
            // S04b: a neighbor whose pinned decoder is not offered is never decoded (it would need
            // the upgrade command first).
            guard Self.pinnedDecoderBlock(recipe, inspection) == nil else { return }
            let resolved = try service.resolvedInspection(inspection, overrides: overrides)
            let descriptor = try await service.materializeFit(handle, inspection: resolved, priority: .prefetch)
            let elapsed = ContinuousClock.now - started
            let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            await deliver(.prefetched(variantID: record.variantID, descriptor: descriptor, seconds: seconds))
        } catch {
            return
        }
    }

    // MARK: Session

    /// The catalog closed or changed: forget every handle and surface.
    public func reset() {
        activeTask?.cancel()
        activeTask = nil
        overrideTask?.cancel()
        overrideTask = nil
        activeOverrides = .none
        prefetchTask?.cancel()
        prefetchTask = nil
        leaveFullResolution()
        pendingRender = nil
        active = nil
        neighbors = []
        resolvedURLs = [:]
        checkedHandles = [:]
        if !sharesActiveSurfaces { service.resetSession() }
    }

    /// S20d: a viewer was hidden or closed: its open, re-materialization, prefetch and pending render
    /// stop, a full-resolution surface it owns is released, and its active photo is forgotten. The
    /// service's session (caches, other viewers' surfaces) is kept: unlike ``reset()``.
    public func close() {
        activeTask?.cancel()
        activeTask = nil
        overrideTask?.cancel()
        overrideTask = nil
        activeOverrides = .none
        prefetchTask?.cancel()
        prefetchTask = nil
        neighbors = []
        if fullTask != nil || paused.contains(.fullResolution) { leaveFullResolution() }
        if let pending = pendingRender {
            pendingRender = nil
            gauge.noteSuperseded()
            gauge.update(inFlight: renderInFlight, pending: false)
            let deliver = self.deliver
            Task { await deliver(.superseded(request: pending)) }
        }
        active = nil
    }
}
