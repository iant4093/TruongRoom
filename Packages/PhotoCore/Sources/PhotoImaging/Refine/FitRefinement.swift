import CoreGraphics
import CoreImage
import Foundation
import Metal
import os
import PhotoContracts
import PhotoDomain

/// One refined fit frame (S09b; ADR-063 item 1): the graph output of a finer source resampled to
/// the view's frame size, kept as RGBA float32 in extended linear Rec.2020, top-down. The display
/// transform, the Option clipping map and the `J` overlay are applied on top of it at
/// presentation; they are never part of it.
final class RefinedFrame: Sendable {
    let key: RefinedFrameKey
    /// `height × width × 4` float32, top-down.
    let pixels: Data
    /// The full-resolution size of the frame the view shows: the oriented image, or with a
    /// geometry node (S16, S16b) the output frame O (cropped, turned).
    let fullWidth: Int
    let fullHeight: Int
    /// Seconds the refinement took (decode or materialization, graph and resample).
    let seconds: Double
    /// ADR-140 (packet P3b-2): the frame's scene stage ran its oracle form (no scene data for this source; plan §5.3), so the
    /// presented frame carries ``FrameApproximation/sceneStageFallback`` like the fast frame. False without a scene-stage node.
    let sceneFallback: Bool

    init(key: RefinedFrameKey, pixels: Data, fullWidth: Int, fullHeight: Int, seconds: Double, sceneFallback: Bool = false) {
        self.key = key
        self.pixels = pixels
        self.fullWidth = fullWidth
        self.fullHeight = fullHeight
        self.seconds = seconds
        self.sceneFallback = sceneFallback
    }

    var width: Int { key.width }
    var height: Int { key.height }
    var byteCount: Int { pixels.count }

    /// The frame as a Core Image image in the working space (extent at the origin).
    var image: CIImage {
        CIImage(bitmapData: pixels, bytesPerRow: width * 16, size: CGSize(width: width, height: height), format: .RGBAf,
                colorSpace: WorkingSpaces.linearRec2020)
    }
}

/// The reconstructible cache of refined fit frames, in memory, least recently used first out.
/// Key: decode, recipe hash, graph version, frame size and tier (``RefinedFrameKey``). It is
/// bounded in bytes (the policy's seed), emptied by the S07 eviction step, by a memory warning
/// and when the session resets; it is never authoritative and never written to disk (the disk
/// preview cache holds 8-bit display-encoded files, which cannot carry the linear values the
/// clipping maps need).
final class RefinedFrameCache: Sendable {
    private struct State {
        var frames: [RefinedFrameKey: RefinedFrame] = [:]
        /// Least recently used first.
        var order: [RefinedFrameKey] = []
        var bytes = 0
        var hits = 0
        var inserts = 0
        var evictions = 0
    }

    private let state = Protected(State())

    var isEmpty: Bool { state.withLock { $0.frames.isEmpty } }

    func contains(_ key: RefinedFrameKey) -> Bool {
        state.withLock { $0.frames[key] != nil }
    }

    func lookup(_ key: RefinedFrameKey) -> RefinedFrame? {
        state.withLock { state in
            guard let frame = state.frames[key] else { return nil }
            state.order.removeAll { $0 == key }
            state.order.append(key)
            state.hits += 1
            return frame
        }
    }

    /// The finest cached frame of this decode, recipe, graph version and size (`key`'s own tier
    /// is ignored): `full`, else `fit2x`.
    func best(_ key: RefinedFrameKey) -> RefinedFrame? {
        lookup(key.with(tier: .full)) ?? lookup(key.with(tier: .fit2x))
    }

    /// Inserts a frame, then drops the least recently used frames until the cache fits
    /// `limitBytes` (the newest frame always stays, even alone above the limit).
    func insert(_ frame: RefinedFrame, limitBytes: Int) {
        state.withLock { state in
            if let old = state.frames[frame.key] {
                state.bytes -= old.byteCount
                state.order.removeAll { $0 == frame.key }
            }
            state.frames[frame.key] = frame
            state.order.append(frame.key)
            state.bytes += frame.byteCount
            state.inserts += 1
            while state.bytes > limitBytes, state.order.count > 1 {
                let oldest = state.order.removeFirst()
                if let dropped = state.frames.removeValue(forKey: oldest) {
                    state.bytes -= dropped.byteCount
                    state.evictions += 1
                }
            }
        }
    }

    func removeAll() {
        state.withLock { state in
            state.evictions += state.frames.count
            state.frames = [:]
            state.order = []
            state.bytes = 0
        }
    }

    var counts: (entries: Int, bytes: Int, hits: Int, inserts: Int, evictions: Int) {
        state.withLock { ($0.frames.count, $0.bytes, $0.hits, $0.inserts, $0.evictions) }
    }
}

/// The engine's refinement state: the cache, the one serial queue the graph bands are read and
/// resampled on (so two refinements never run at once inside the engine either), and counters.
final class FitRefineState: Sendable {
    struct Counters {
        var completed: [RenderTier: Int] = [:]
        var cancelled = 0
        var refused = 0
        var running = 0
        var peakRunning = 0
        var lastSeconds: Double?
        var lastTier: RenderTier?
        var lastCancelSeconds: Double?
        /// Seconds per megapixel of the last completed refinement of each tier (this session).
        var secondsPerMegapixel: [RenderTier: Double] = [:]
    }

    let cache = RefinedFrameCache()
    let queue = DispatchQueue(label: "app.truongroom.imaging.refine", qos: .userInitiated)
    let counters = Protected(Counters())
    /// Tests only: runs just before a `full` refinement that does not retain its surface releases
    /// it (to replace the surface in between, as a 100 % view could). Nil in the app.
    let beforeFullRelease = Protected<(@Sendable () -> Void)?>(nil)
    static let signposts = OSSignposter(subsystem: "app.truongroom.TruongRoom", category: "refine")

    func fill(_ statistics: inout RenderStatistics) {
        let cache = self.cache.counts
        let counters = self.counters.withLock { $0 }
        statistics.refinedFrames = cache.entries
        statistics.refinedFrameBytes = cache.bytes
        statistics.refinedFrameHits = cache.hits
        statistics.refinesFull = counters.completed[.full] ?? 0
        statistics.refinesFit2x = counters.completed[.fit2x] ?? 0
        statistics.refinesCancelled = counters.cancelled
        statistics.refinesRefused = counters.refused
        statistics.peakConcurrentRefines = counters.peakRunning
        statistics.lastRefineSeconds = counters.lastSeconds
        statistics.lastRefineTier = counters.lastTier?.rawValue
        statistics.lastRefineCancelSeconds = counters.lastCancelSeconds
    }
}

/// Moves a Core Image image across a `@Sendable` boundary: CIImage is immutable.
struct UncheckedCIImage: @unchecked Sendable {
    let image: CIImage
    init(_ image: CIImage) { self.image = image }
}

/// One side-by-side part of a refinement band: columns `[x, x + width)` of the graph output,
/// from its own image (the whole band, or one export tile of a geometry node).
struct RefineBandPart: Sendable {
    let x: Int
    let width: Int
    let image: UncheckedCIImage
}

/// Top-down rows `[row, row + rows)` of the graph output a refinement reads at once.
struct RefineBand: Sendable {
    let row: Int
    let rows: Int
    let parts: [RefineBandPart]
}

/// Refine on settle (S09b; ADR-063 item 1).
///
/// A slider gesture renders the fit view from the fit surface (`RenderTier.fast`), as before.
/// When the gesture settles, ``refineFit(_:policy:)`` renders the same recipe from a finer
/// source and resamples it to the view's frame size with the export resampler:
///
/// - **`full`**: the existing full-resolution path of the 100 % view (`materializeFull`:
///   512-row provider bands as heavy-lane jobs under the S04 admission rule and the S07 policy,
///   cancelled within one band), then the same graph in 512-row bands through the export graph
///   context (float32, linear Rec.2020), then OP-RESIZE-1 (``ViewResampleStream``). Graph and
///   resampler are the export's. The provider stage is the 100 % view's banded half-float
///   surface, not the export's whole-frame float render; that difference is the seam measurement
///   D4-4 and is part of what phase 2 measures (ADR-063 item 2).
/// - **`fit2x`**: when the whole image is not admitted at full resolution (size class or
///   memory) or the time budget rules it out: one decode at twice the fit scale, never in the
///   fit LRU and never evicting, then the same graph and resampler. Still a labeled
///   approximation.
/// - otherwise nothing: the fast frame stays on screen with its label.
///
/// The refined frame goes into ``RefinedFrameCache``; `render(_:)` then presents it for every
/// request of the same recipe and frame size, with the Option map or the `J` overlay applied on
/// top, so a diagnostic never forces another refinement. Nothing here blocks an edit commit:
/// the durable path never waits for a frame.
extension DevelopRenderEngine {
    /// The surface key of a request's source (the fit LRU's key: source, orientation, decode
    /// configuration). Integration with S08 and S13: the configuration is the one resolved for
    /// the request's provider overrides (its white balance and provider noise reduction), the
    /// same key as the fast frame's surface (`input(for:)`), so a refined frame is never keyed
    /// by, or decoded with, the As-Shot configuration of an overridden recipe.
    func refineSurfaceKey(_ request: RenderRequest) -> MaterializedPreviewCache.Key {
        fitKey(request.source, overrides: request.values.providerOverrides)
    }

    /// The refined-frame key of a fit request at `tier`, with the source size it is refined from
    /// (`fullWidth × fullHeight`: what the refinement decodes) and the size of the frame the view
    /// shows (`shownWidth × shownHeight`); nil when the request is not a fit view or the fit
    /// surface is gone.
    ///
    /// Batch B1-C integration with S16 and S16b: the fit view shows the graph's output frame, so
    /// the refined frame has the fit size of **that** frame (the crop's aspect, exchanged by a
    /// quarter turn), exactly as the fast frame (`shownFrame`) and the export. Sized by the source
    /// frame, the settled view of a cropped or turned photo would have been the output squeezed
    /// into the uncropped photo's shape.
    func refinedKey(for request: RenderRequest, tier: RenderTier)
        -> (key: RefinedFrameKey, fullWidth: Int, fullHeight: Int, fitLongEdge: Int, shownWidth: Int, shownHeight: Int)? {
        guard request.view.zoom == .fit else { return nil }
        let surfaceKey = refineSurfaceKey(request)
        guard let fit = fitCache.lookup(surfaceKey) else { return nil }
        // S17b (batch B1-H): every geometry operation of the values (the lens part keeps the frame's size).
        let shown = GeometryPlan.shownSize(values: request.values, sourceWidth: fit.lease.fullWidth, sourceHeight: fit.lease.fullHeight)
        let size = ViewGeometry.fitFrameSize(
            imageWidth: shown.width, imageHeight: shown.height,
            canvasWidth: request.view.fitCanvasWidth, canvasHeight: request.view.fitCanvasHeight
        )
        let key = RefinedFrameKey(
            sourceHash: request.source.sourceHash, orientation: request.source.orientation.rawValue, configHash: surfaceKey.configHash,
            recipeHash: request.recipeHash, graphVersion: DevelopGraph.version, kernelVersion: PhotoImagingKernels.kernelVersion,
            width: size.width, height: size.height, tier: tier
        )
        return (key, fit.lease.fullWidth, fit.lease.fullHeight, max(fit.lease.descriptor.width, fit.lease.descriptor.height),
                shown.width, shown.height)
    }

    /// `render(_:)`'s first step: when a refined frame of exactly this recipe and frame size is
    /// cached, the request is presented from it (the finest tier), with the request's diagnostic
    /// or clipping indicators on top. Nil → the fast path.
    func renderRefinedIfCached(_ request: RenderRequest, started: TimeInterval) async throws -> PresentationFrame? {
        // Integration with S13 and S17d (batch B1-J: one check for every operator view): a sharpening
        // view (DIAG-02) or a Defringe view is built from the operator's own buffers on the working
        // surface, not from a finished frame, so it always takes the fast path. Only the clipping maps
        // and the `J` overlay are applied on top of a cached refined frame.
        guard !request.diagnostic.isOperatorView else { return nil }
        guard request.view.zoom == .fit, !refine.cache.isEmpty, let located = refinedKey(for: request, tier: .full),
              let refined = refine.cache.best(located.key)
        else { return nil }
        // Batch B1-C integration with S16: a refined frame is the graph output composed over the
        // fill color already. A clipping map or the `J` overlay on top of it would mark the fill
        // (linear white) as clipped highlights; the fast path composes after them, so they never
        // mark the fill. A request for one of them on a frame that has fill takes the fast path.
        if request.diagnostic.isActive || request.clipIndicators {
            // S17b (batch B1-H): a lens distortion can leave fill too (its plan is part of the same node).
            let plan = GeometryPlan(values: request.values, sourceWidth: located.fullWidth, sourceHeight: located.fullHeight)
            if !plan.isRenderIdentity, !plan.isOpaque { return nil }
        }
        var working = refined.image
        if request.diagnostic.isActive {
            guard let kernels else {
                throw kernelError ?? PhotoError(.resourceUnavailable, safeDiagnostic: "the clipping diagnostic is unavailable")
            }
            guard let map = DevelopGraph.clippingDiagnostic(working, kernels: kernels, shadow: request.diagnostic.isShadow) else {
                throw PhotoError(.resourceUnavailable, safeDiagnostic: "the clipping diagnostic could not be built")
            }
            working = map
        } else if request.clipIndicators {
            guard let kernels else {
                throw kernelError ?? PhotoError(.resourceUnavailable, safeDiagnostic: "the clipping indicators are unavailable")
            }
            guard let overlaid = DevelopGraph.clippingOverlay(working, kernels: kernels) else {
                throw PhotoError(.resourceUnavailable, safeDiagnostic: "the clipping indicators could not be built")
            }
            working = overlaid
        }
        let texture = try pool.checkout(width: refined.width, height: refined.height)
        let milliseconds = try await context.renderGraph(
            working, from: CGRect(x: 0, y: 0, width: refined.width, height: refined.height), into: texture,
            colorSpace: displayColorSpace(request.display), clamped: true
        )
        let displayScale = ViewGeometry.fitScale(
            imageWidth: refined.fullWidth, imageHeight: refined.fullHeight,
            canvasWidth: request.view.fitCanvasWidth, canvasHeight: request.view.fitCanvasHeight
        )
        return PresentationFrame(
            identity: FrameIdentity(
                variantID: request.variantID, generation: request.generation, recipeHash: request.recipeHash,
                diagnostic: request.diagnostic, displaySpaceID: request.display.identifier, quality: .fit,
                clipIndicators: request.clipIndicators,
                // ADR-140: a refined frame whose scene stage ran its oracle form keeps the fast frame's label.
                approximation: refined.sceneFallback ? .sceneStageFallback : .none, role: request.role
            ),
            requestID: request.requestID, texture: texture, placement: .centered, imageWidth: refined.fullWidth,
            imageHeight: refined.fullHeight, displayScale: displayScale, inputTimestamp: request.inputTimestamp,
            completedTimestamp: MetalRenderContext.now(),
            renderMilliseconds: max(milliseconds, (MetalRenderContext.now() - started) * 1000),
            approximation: refined.sceneFallback
                ? refined.key.tier.fitApproximation.map { "\($0); \(Self.sceneFallbackLabel)" } ?? Self.sceneFallbackLabel
                : refined.key.tier.fitApproximation,
            tier: refined.key.tier, recycle: pool.recycler
        )
    }

    // MARK: Refinement

    public func refineFit(_ request: RenderRequest, policy: FitRefinePolicy) async throws -> FitRefineOutcome {
        let started = MetalRenderContext.now()
        guard policy.isEnabled, request.view.zoom == .fit else {
            return FitRefineOutcome(frame: nil, report: FitRefineReport(
                tier: .fast, attempts: [], seconds: 0, width: 0, height: 0, bands: 0, footprintBytes: MetalRenderContext.physicalFootprint()
            ))
        }
        guard let located = refinedKey(for: request, tier: .full), let base = cachedInspection(for: request.source),
              base.config != nil
        else {
            throw PhotoError(.resourceUnavailable, retryability: .transient, safeDiagnostic: "the fit surface is not materialized")
        }
        // Integration with S08 and S13: every refine decode (full resolution and 2× fit) uses the
        // decode configuration resolved for the request's provider overrides, exactly as the fast
        // frame and the export do. A provider that cannot apply them refuses (`unsupportedOperation`).
        let inspection = try resolvedInspection(base, overrides: request.values.providerOverrides)
        // The graph must be able to render these values at all (the same check as export).
        try DevelopGraph.preflight(request.values, kernels: kernels, kernelError: kernelError, looks: cameraLooks)
        // S17c: a refined frame is exact, so a pending automatic CA without the selected estimate is
        // not refined: the fast frame stays, labelled, until the estimate exists.
        if let pending = autoCAValues(request.values, source: request.source).approximation {
            return FitRefineOutcome(frame: nil, report: FitRefineReport(
                tier: .fast, attempts: [FitRefineAttempt(tier: .full, outcome: "skipped:\(pending.rawValue)")], seconds: MetalRenderContext.now() - started,
                width: 0, height: 0, bands: 0, footprintBytes: MetalRenderContext.physicalFootprint()
            ))
        }

        let facts = FitRefineFacts(
            fullWidth: located.fullWidth, fullHeight: located.fullHeight, fitLongEdge: located.fitLongEdge,
            observedSecondsPerMegapixel: refine.counters.withLock { $0.secondsPerMegapixel }
        )
        var attempts: [FitRefineAttempt] = []
        func report(_ tier: RenderTier, bands: Int) -> FitRefineReport {
            FitRefineReport(
                tier: tier, attempts: attempts, seconds: MetalRenderContext.now() - started, width: located.key.width,
                height: located.key.height, bands: bands, footprintBytes: MetalRenderContext.physicalFootprint()
            )
        }
        for tier in policy.candidates {
            let key = located.key.with(tier: tier)
            if refine.cache.contains(key) {
                attempts.append(FitRefineAttempt(tier: tier, outcome: "cached"))
                return FitRefineOutcome(frame: try await render(request), report: report(tier, bands: 0))
            }
            if let skip = policy.skip(tier, facts: facts) {
                attempts.append(FitRefineAttempt(tier: tier, outcome: "skipped:\(skip.rawValue)"))
                continue
            }
            let tierStarted = MetalRenderContext.now()
            let interval = FitRefineState.signposts.beginInterval("refine", "\(tier.rawValue)")
            noteRefineBegan()
            defer { FitRefineState.signposts.endInterval("refine", interval) }
            do {
                let result = try await refinedPixels(request, tier: tier, inspection: inspection, policy: policy,
                                                     width: key.width, height: key.height)
                let seconds = MetalRenderContext.now() - tierStarted
                refine.cache.insert(
                    RefinedFrame(key: key, pixels: result.pixels, fullWidth: located.shownWidth, fullHeight: located.shownHeight, seconds: seconds,
                                 sceneFallback: result.sceneFallback),
                    limitBytes: policy.refinedCacheLimitBytes
                )
                let megapixels = policy.megapixels(tier, facts: facts)
                refine.counters.withLock { counters in
                    counters.running -= 1
                    counters.completed[tier, default: 0] += 1
                    counters.lastSeconds = seconds
                    counters.lastTier = tier
                    if megapixels > 0 { counters.secondsPerMegapixel[tier] = seconds / megapixels }
                }
                attempts.append(FitRefineAttempt(tier: tier, outcome: "rendered", seconds: seconds))
                return FitRefineOutcome(frame: try await render(request), report: report(tier, bands: result.bands))
            } catch {
                let typed = error as? PhotoError
                let cancelled = typed?.code == .cancelled || error is CancellationError || Task.isCancelled
                refine.counters.withLock { counters in
                    counters.running -= 1
                    if cancelled {
                        counters.cancelled += 1
                        counters.lastCancelSeconds = MetalRenderContext.now() - tierStarted
                    } else {
                        counters.refused += 1
                    }
                }
                if cancelled { throw PhotoErrorBridge.cancelled() }
                // Not admitted (memory, size) or not renderable now: the next, coarser tier.
                attempts.append(FitRefineAttempt(tier: tier, outcome: "refused:\(typed?.code.rawValue ?? "error")",
                                                 seconds: MetalRenderContext.now() - tierStarted))
            }
        }
        // No finer tier: the fast frame stays on screen, with its label.
        return FitRefineOutcome(frame: nil, report: report(.fast, bands: 0))
    }

    private func noteRefineBegan() {
        refine.counters.withLock { counters in
            counters.running += 1
            counters.peakRunning = max(counters.peakRunning, counters.running)
        }
    }

    /// The refined linear frame of one tier: the finer source, the graph, the resample.
    ///
    /// ADR-140 (packet P3b-2; plan §5.2 "full-res X₀ like y₀"): a recipe with a scene-stage node refines with the scene tap
    /// of the same source surface: the 100 % surface's X₀ in the same bands (P3b-1's ``markSceneWanted(_:)`` before the
    /// materialization, ``wholeFullSceneSurface(for:)`` after it) for `full`, the y₀/X₀ pair of one filter for `fit2x`.
    /// A source without scene data refines in the labelled oracle form (`sceneFallback`).
    private func refinedPixels(
        _ request: RenderRequest, tier: RenderTier, inspection: SourceInspection, policy: FitRefinePolicy, width: Int, height: Int
    ) async throws -> (pixels: Data, bands: Int, sceneFallback: Bool) {
        let lease: SurfaceLease
        let sceneConfiguration = Self.needsSceneTap(request.values) ? sceneTapConfiguration(inspection) : nil
        let sceneFallback = Self.needsSceneTap(request.values) && sceneConfiguration == nil
        var scene: (lease: SurfaceLease, input: SceneStageInput)?
        switch tier {
        case .full:
            if sceneConfiguration != nil { markSceneWanted(request.source) }
            let surface = try await refineFullSurface(request.source, inspection: inspection, needsScene: sceneConfiguration != nil)
            lease = surface.lease
            if let sceneConfiguration {
                guard let full = wholeFullSceneSurface(for: Self.fitKey(request.source, configHash: inspection.configHash)),
                      full.configuration == sceneConfiguration, full.lease.descriptor.width == lease.descriptor.width,
                      full.lease.descriptor.height == lease.descriptor.height
                else {
                    // Released or replaced meanwhile: the next, coarser tier (never the oracle form for a source with scene data).
                    throw PhotoError(.resourceUnavailable, retryability: .transient, safeDiagnostic: "the full-resolution scene tap is not materialized")
                }
                scene = (full.lease, SceneStageInput(hi: context.topDownImage(full.lease.texture), lo: nil, identity: full.configuration.identity))
            }
            // B1-A review item 2: after a refinement that does not retain its surface, only the
            // surface it used is released (by its materialization token), never a newer one a 100 %
            // view or another refinement made meanwhile.
            if !policy.retainFullSurface {
                let result = try await graphAndResample(request, tier: tier, lease: lease, scene: scene, width: width, height: height)
                refine.beforeFullRelease.withLock { $0 }?()
                releaseFullResolution(onlyToken: surface.token)
                return (result.pixels, result.bands, sceneFallback)
            }
        case .fit2x:
            let scaled = try await refineScaledSurface(request.source, inspection: inspection, factor: policy.fit2xFactor, scene: sceneConfiguration)
            lease = scaled.lease
            if let sceneConfiguration, let sceneLease = scaled.scene {
                scene = (sceneLease, SceneTap.floatInput(context.topDownImage(sceneLease.texture), scene: sceneConfiguration))
            }
        case .fast:
            throw PhotoError(.invalidInput, safeDiagnostic: "the fast tier is not a refinement")
        }
        let result = try await graphAndResample(request, tier: tier, lease: lease, scene: scene, width: width, height: height)
        return (result.pixels, result.bands, sceneFallback)
    }

    /// The graph on a refinement source, then the resample to the view. ADR-140: `scene` is X₀ registered with `lease`
    /// (kept alive with it until the last band; nil: a scene-stage node's oracle form).
    private func graphAndResample(
        _ request: RenderRequest, tier: RenderTier, lease: SurfaceLease, scene sceneSurface: (lease: SurfaceLease, input: SceneStageInput)?,
        width: Int, height: Int
    ) async throws -> (pixels: Data, bands: Int) {
        let scene = sceneSurface?.input
        defer { withExtendedLifetime(sceneSurface?.lease) {} }
        try Task.checkCancellation()
        // Integration with S13: a local operator (sharpening) refuses to run without the
        // frame of its working image. The full tier is the export's frame (scale 1), so it gets
        // export's local context, mask threshold of the whole frame included (ADR-063: the settled
        // fit view equals the export at that size). The fit2x tier passes none: with sharpening
        // active (or Clarity/Texture, S14) it is refused like any other unrenderable tier and the next one is tried (a frame
        // and threshold for the scaled surface is S13/S09b phase-2 work).
        let image = context.topDownImage(lease.texture)
        // S17c: the exact estimate (refineFit refuses a pending one before any tier is rendered).
        let values = autoCAValues(request.values, source: request.source).values
        // S14: Clarity's coefficients are the fit surface's (as for 100 % and export renders).
        var local: LocalFilterContext?
        if tier == .full {
            let clarity = try await fitClarityIfNeeded(request)
            // ADR-130: and Dehaze's fields (the fit surface's, as for 100 % and export).
            let dehaze = try await fitDehazeIfNeeded(request)
            // ADR-144: and basicTone v2's Whites anchor (the fit surface's analysis, the scalar export uses).
            let whitesAnchor = try await fitWhitesAnchorIfNeeded(request)
            local = try exportLocalContext(values: values, image: image, clarity: clarity, dehaze: dehaze, whitesAnchor: whitesAnchor, scene: scene,
                                           isCancelled: { Task.isCancelled })
        }
        // Rehearsal integration with S15: the post-crop vignette and grain need the image's place in
        // the output frame (the whole photo at full resolution, or the scaled fit2x surface).
        let frame = EffectsFrame.buffer(lease.descriptor, isFullResolution: tier == .full, fullWidth: lease.fullWidth,
                                        fullHeight: lease.fullHeight)
        // Batch B1-C integration with S16 and S16b (ADR-063: the settled fit view is the export at
        // that size). With a geometry node the graph output is the output frame O (cropped, turned,
        // warped), and it is rendered as the export renders it: in the export's 512 × 512 output
        // tiles, the geometry map evaluated at each tile's center, on the surface's real place in
        // the source (the plan's sizes are the full-resolution source's, also for the fit2x
        // surface; the walker's default would take a scaled surface for the source itself, which
        // moves the output's rounding and the grain lattice). The resample then reads the output's
        // size, not the source surface's.
        let surface = GeometrySurface.buffer(lease.descriptor, isFullResolution: tier == .full, fullWidth: lease.fullWidth,
                                             fullHeight: lease.fullHeight)
        // S17b (batch B1-H): the lens operations' distortion and lateral CA are part of the same plan;
        // S17c: `values` carries the pending automatic CA resolved for this source.
        let plan = surface.plan(for: values.crop, perspective: values.perspective, lens: values.lens)
        let result: (pixels: Data, bands: Int)
        if plan.isRenderIdentity {
            let working = try DevelopGraph.apply(
                values, to: image, execution: configuration.exposureExecution, kernels: kernels, local: local, frame: frame,
                looks: cameraLooks, scene: scene
            )
            result = try await resampleToView(
                working, sourceWidth: Int(working.extent.width.rounded()), sourceHeight: Int(working.extent.height.rounded()),
                width: width, height: height, retaining: lease
            )
        } else {
            let output = plan.surfaceOutputSize(surfaceWidth: surface.surfaceWidth, surfaceHeight: surface.surfaceHeight)
            var bands: [RefineBand] = []
            for tiles in GeometryExportTiling.bands(outputWidth: output.width, outputHeight: output.height) {
                guard let first = tiles.first else { continue }
                var parts: [RefineBandPart] = []
                for tile in tiles {
                    let staged = try DevelopGraph.applyStages(
                        values, to: image, surface: surface, anchor: GeometryExportTiling.anchor(of: tile),
                        execution: configuration.exposureExecution, kernels: kernels, local: local, frame: frame, looks: cameraLooks,
                        scene: scene
                    )
                    let composed = try DevelopGraph.composed(staged, kernels: kernels)
                    parts.append(RefineBandPart(x: tile.x, width: tile.width, image: UncheckedCIImage(composed)))
                }
                bands.append(RefineBand(row: first.y, rows: first.height, parts: parts))
            }
            result = try await resampleToView(
                bands: bands, sourceWidth: output.width, sourceHeight: output.height, width: width, height: height, retaining: lease
            )
        }
        // B1-A review item 2: the full tier's surface is released by the caller (by its token).
        return result
    }

    /// The whole image at full resolution through the 100 % view's path. It never evicts: when
    /// the estimate does not fit under the memory budget as things are, the tier is refused.
    /// ADR-140: with `needsScene` a whole surface without its X₀ is not reused (the materialization renders both).
    private func refineFullSurface(_ source: RawSourceHandle, inspection: SourceInspection, needsScene: Bool = false) async throws
        -> (lease: SurfaceLease, token: UUID) {
        let surfaceKey = Self.fitKey(source, configHash: inspection.configHash)
        if let complete = wholeFullSurface(for: surfaceKey), !needsScene || wholeFullSceneSurface(for: surfaceKey) != nil { return complete }
        let pixels = inspection.inspection.nativeWidth * inspection.inspection.nativeHeight
        let estimate = pixels * configuration.decodeBytesPerNativePixel
        guard footprintReader.physicalFootprint() + estimate <= configuration.memoryBudgetBytes else {
            throw PhotoError(.resourceUnavailable, retryability: .transient,
                             safeDiagnostic: "not enough memory to refine this view at full resolution now")
        }
        let oriented = source.orientation.orientedSize(width: inspection.inspection.nativeWidth, height: inspection.inspection.nativeHeight)
        // Larger than any image: `materializeFull` intersects it with the provider's real bounds,
        // so every band counts as visible and all of them are rendered before it returns.
        let whole = PixelRect(x: 0, y: 0, width: oriented.width + 64, height: oriented.height + 64)
        // A cancelled (or failed) refinement releases its partly rendered surface at once.
        _ = try await materializeFull(source, inspection: inspection, visible: whole, releaseOnFailure: true, waitsForMemory: false)
        guard let surface = wholeFullSurface(for: surfaceKey) else {
            // Released or replaced meanwhile (another photo, a zoom, memory pressure).
            throw PhotoErrorBridge.cancelled()
        }
        return surface
    }

    /// One decode at `factor` × the fit long edge, as a heavy-lane job of the active photo. Like
    /// background preview decodes it never evicts and is never inserted in the fit LRU.
    /// ADR-140: with `scene` the same job decodes y₀ and X₀ from one configured filter (P3a's pair route, bit-identical to two
    /// decodes); neither surface enters the fit LRU.
    private func refineScaledSurface(_ source: RawSourceHandle, inspection: SourceInspection, factor: Int, scene: SceneTapConfiguration? = nil)
        async throws -> (lease: SurfaceLease, scene: SurfaceLease?) {
        guard let config = inspection.config, let configHash = inspection.configHash else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "this RAW cannot be decoded by the provider")
        }
        let pixels = inspection.inspection.nativeWidth * inspection.inspection.nativeHeight
        let longEdge = configuration.fitLongEdge * factor
        let job = jobDescriptor(.fitDecode, priority: .activeFull, pixels: pixels,
                                requestKey: "refine-" + String(source.sourceHash.hex.prefix(12)))
        // S19d-1: the provider that made this decode configuration (a rendered file is refined
        // through the rendered provider, never through the RAW adapter).
        guard let provider = registry.provider(id: config.providerID) else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "no provider is registered for this decode configuration")
        }
        let budget = configuration.memoryBudgetBytes
        let estimate = pixels * configuration.decodeBytesPerNativePixel
        let reader = footprintReader
        return try await lane.run(priority: DecodePriority.activeFull.rawValue, descriptor: job) { isCancelled in
            if isCancelled() { throw PhotoErrorBridge.cancelled() }
            if reader.physicalFootprint() + estimate > budget {
                throw PhotoError(.resourceUnavailable, retryability: .transient, safeDiagnostic: "not enough memory to refine this view now")
            }
            let interval = Self.decodeSignposts.beginInterval("refineDecode")
            defer { Self.decodeSignposts.endInterval("refineDecode", interval) }
            if let scene {
                guard let raw = provider as? CIRAWFilterProvider else {
                    throw PhotoError(.unsupportedFormat, safeDiagnostic: "no provider can decode the scene tap")
                }
                let pair = try raw.decodeFitWithSceneTap(source, config: config, configHash: configHash, scene: scene, longEdge: longEdge)
                return (pair.render, pair.scene)
            }
            return (try provider.decodeFit(source, config: config, configHash: configHash, longEdge: longEdge, ephemeralContext: true), nil)
        }
    }

    /// The graph output read in `bandRows`-row bands (float32, linear Rec.2020, through the
    /// export graph context) and resampled to `width × height` with OP-RESIZE-1. The cancel flag
    /// is checked before every band; the source surface is retained until the last band.
    func resampleToView(
        _ working: CIImage, sourceWidth: Int, sourceHeight: Int, width: Int, height: Int, retaining lease: SurfaceLease?
    ) async throws -> (pixels: Data, bands: Int) {
        let bandRows = max(1, configuration.bandRows)
        let image = UncheckedCIImage(working)
        var bands: [RefineBand] = []
        var row = 0
        while row < sourceHeight {
            let rows = min(bandRows, sourceHeight - row)
            bands.append(RefineBand(row: row, rows: rows, parts: [RefineBandPart(x: 0, width: sourceWidth, image: image)]))
            row += rows
        }
        return try await resampleToView(bands: bands, sourceWidth: sourceWidth, sourceHeight: sourceHeight, width: width, height: height,
                                        retaining: lease)
    }

    /// The same for an output given band by band, each band in parts side by side (batch B1-C:
    /// the export's output tiles of a geometry node, each with its own image, whose geometry map
    /// is evaluated at that tile's center). The bands follow each other from row 0 and cover the
    /// whole height; the parts of a band cover its whole width. The cancel flag is checked before
    /// every part.
    func resampleToView(
        bands: [RefineBand], sourceWidth: Int, sourceHeight: Int, width: Int, height: Int, retaining lease: SurfaceLease?
    ) async throws -> (pixels: Data, bands: Int) {
        let cancelled = Protected(false)
        let graph = UncheckedContext(context.exportGraphContext)
        let gate = context.gate
        let queue = refine.queue
        let tallest = bands.map(\.rows).max() ?? 0
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(pixels: Data, bands: Int), any Error>) in
                queue.async {
                    var stream = ViewResampleStream(sourceWidth: sourceWidth, sourceHeight: sourceHeight, width: width, height: height)
                    // One row more than the tallest band: a part that starts at column x is written
                    // from `x` texels into the buffer with the band's row stride.
                    var scratch = [Float](repeating: 0, count: sourceWidth * (tallest + 1) * ViewResampler.channels)
                    var count = 0
                    for band in bands {
                        let rows = band.rows
                        let interval = FitRefineState.signposts.beginInterval("band", "\(band.row)")
                        for part in band.parts {
                            if cancelled.withLock({ $0 }) {
                                FitRefineState.signposts.endInterval("band", interval)
                                continuation.resume(throwing: PhotoErrorBridge.cancelled())
                                return
                            }
                            // Top-down rows [row, row + rows) in Core Image coordinates (origin bottom-left).
                            let rect = CGRect(x: part.x, y: sourceHeight - band.row - rows, width: part.width, height: rows)
                            let offset = part.x * 16
                            gate.acquireBlocking()
                            scratch.withUnsafeMutableBytes { raw in
                                graph.context.render(part.image.image, toBitmap: raw.baseAddress! + offset, rowBytes: sourceWidth * 16,
                                                     bounds: rect, format: .RGBAf, colorSpace: WorkingSpaces.linearRec2020)
                            }
                            gate.release()
                        }
                        scratch.withUnsafeBufferPointer { buffer in
                            stream.append(rows: UnsafeBufferPointer(rebasing: buffer[0..<(rows * sourceWidth * ViewResampler.channels)]),
                                          count: rows)
                        }
                        FitRefineState.signposts.endInterval("band", interval)
                        count += 1
                    }
                    _ = lease // the source surface outlives the last band
                    let data = stream.output.withUnsafeBufferPointer { Data(buffer: $0) }
                    continuation.resume(returning: (data, count))
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    // MARK: Samples of a refined frame (uitest ledgers)

    /// `sample(_:request:points:)` for a refined frame: `working` is the refined linear frame
    /// itself (5×5 means at the frame pixel), so `working` and `presentation` describe the same
    /// pixels. `surface` names the tier ("refined-full", "refined-fit2x"), and the surface size
    /// is the frame's. Nil when the frame is a fast frame or its refined source is no longer cached.
    func sampleRefined(_ frame: PresentationFrame, request: RenderRequest, points: [NormalizedPoint]) async -> FrameSamples? {
        guard frame.tier.isRefined, let located = refinedKey(for: request, tier: frame.tier),
              let refined = refine.cache.lookup(located.key)
        else { return nil }
        let width = refined.width, height = refined.height
        let frameTexture = UncheckedTexture(frame.texture)
        let decoder = cachedInspection(for: request.source)?.config?.decoderVersion
        let displayScale = frame.displayScale
        let pixels = refined.pixels
        let surfaceScale = Double(refined.fullWidth) / Double(max(1, width))
        return await withCheckedContinuation { continuation in
            refine.queue.async {
                var samples: [FrameSample] = []
                pixels.withUnsafeBytes { raw in
                    let values = raw.bindMemory(to: Float.self)
                    for point in points {
                        let x = Int((point.x * Double(width)).rounded(.down))
                        let y = Int((point.y * Double(height)).rounded(.down))
                        guard x >= 2, y >= 2, x < width - 2, y < height - 2 else { continue }
                        var sums = [Double](repeating: 0, count: 3)
                        for dy in -2...2 {
                            for dx in -2...2 {
                                let index = ((y + dy) * width + (x + dx)) * 4
                                for channel in 0..<3 { sums[channel] += Double(values[index + channel]) }
                            }
                        }
                        var presentation: [Float]?
                        if x < frameTexture.texture.width - 2, y < frameTexture.texture.height - 2 {
                            var half = [Float16](repeating: 0, count: 5 * 5 * 4)
                            half.withUnsafeMutableBytes { bytes in
                                frameTexture.texture.getBytes(bytes.baseAddress!, bytesPerRow: 5 * 8,
                                                              from: MTLRegionMake2D(x - 2, y - 2, 5, 5), mipmapLevel: 0)
                            }
                            presentation = Self.mean(half.map { Float($0) }, channels: 3)
                        }
                        samples.append(FrameSample(
                            u: point.x, v: point.y, workingX: x, workingY: y, working: sums.map { Float($0 / 25) },
                            presentationX: presentation == nil ? nil : x, presentationY: presentation == nil ? nil : y,
                            presentation: presentation
                        ))
                    }
                }
                continuation.resume(returning: FrameSamples(
                    surface: "refined-\(refined.key.tier.rawValue)", surfaceWidth: width, surfaceHeight: height, surfaceScale: surfaceScale,
                    decoderVersion: decoder, displayScale: displayScale, points: samples,
                    presentationGrid: Self.blockMeans(frameTexture.texture, blocks: 16)
                ))
            }
        }
    }

    /// Tests and the durability host: the cached refined frame's linear pixels for a request
    /// (RGBA float32, top-down), or nil.
    @_spi(Testing) public func refinedFramePixels(for request: RenderRequest) -> (width: Int, height: Int, tier: RenderTier, pixels: [Float])? {
        guard let located = refinedKey(for: request, tier: .full), let refined = refine.cache.best(located.key) else { return nil }
        let pixels = refined.pixels.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        return (refined.width, refined.height, refined.key.tier, pixels)
    }

    /// Tests (hosted integration, where the engine's internals are not visible): caches a refined
    /// frame of one constant linear value for `request`'s recipe and frame size at `tier`, as if a
    /// refinement had produced it. False when the request is not a fit view or has no fit surface.
    @_spi(Testing) public func cacheRefinedFrameForTesting(_ request: RenderRequest, tier: RenderTier, value: Float) -> Bool {
        guard tier.isRefined, let located = refinedKey(for: request, tier: tier) else { return false }
        var pixels = [Float](repeating: value, count: located.key.width * located.key.height * 4)
        for pixel in 0..<(located.key.width * located.key.height) { pixels[pixel * 4 + 3] = 1 }
        refine.cache.insert(
            RefinedFrame(key: located.key, pixels: pixels.withUnsafeBufferPointer { Data(buffer: $0) }, fullWidth: located.shownWidth,
                         fullHeight: located.shownHeight, seconds: 0),
            limitBytes: FitRefinePolicy.seed.refinedCacheLimitBytes
        )
        return true
    }

    /// Tests: the CPU reference of the refined frame of a source image (RGBA float32, top-down):
    /// OP-RESIZE-1 of the whole image at once.
    @_spi(Testing) public static func referenceResample(_ source: [Float], width: Int, height: Int, toWidth: Int, toHeight: Int) -> [Float] {
        ViewResampler.resize(source, width: width, height: height, toWidth: toWidth, toHeight: toHeight)
    }
}
