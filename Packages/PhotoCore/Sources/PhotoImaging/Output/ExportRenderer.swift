import CoreGraphics
import CoreImage
import Foundation
import Metal
import PhotoContracts
import PhotoDomain

/// The render-for-export path (S06 brief section 3; C6-3/C6-4), on the one heavy lane:
///
/// 1. **whole-frame provider render**: the same configured provider (decoder, every control,
///    S08: with the recipe's provider overrides, i.e. its white balance; orientation `up`, draft
///    off) and our orientation transform at scale 1, rendered once in
///    Core Image's default working space (F1) through a short-lived provider context — half
///    float for 8-bit outputs, float32 above 8 bits (ADR-079, `ExportRenderPrecision`) — into a
///    private **RGBA32Float** surface tagged extended linear Rec.2020, which is then dropped. It is
///    ONE Core Image task into one whole-frame texture, never split into strips or bands: Apple's
///    decoder output depends on how a render is split (review R1, measured up to ~7,000 16-bit
///    levels on high-ISO files), and the V66 oracle renders the same way;
/// 2. **graph in 512-row bands**: `DevelopGraph.apply` on the surface (the same graph version as
///    Develop: exposure, then Basic tone, S09), each band rendered through `exportGraphContext` (linear Rec.2020, `RGBAf`) into
///    a float band in the **output encoding's space** (sRGB IEC61966-2.1 in S06; S21a: Display P3,
///    Adobe RGB (1998), Rec. 2020 with the curve the format needs, or ProPhoto RGB, S21 brief
///    2.3), clamped per channel, undithered (Develop's display clip);
///    exposure is pointwise, so bands are exact (no halo, docs/20); S13: sharpening reads its halo
///    rows from the whole surface and its mask threshold from the whole frame (`exportLocalContext`);
///    S14: Clarity and Texture read their halo (2·r_m) the same way, and Clarity the analysis of the
///    fit surface of the same decode configuration (`exportClarity`);
///    batch B1-B: Presence, the tone curve (its tables are whole in every band), the color mixer and
///    color grading are pointwise, so their bands are exact; the post-crop vignette and grain (S15)
///    are functions of the pixel's place in the whole output frame (`EffectsFrame.whole`), and the
///    grain field is generated band by band from the stored seed (its tiles are not kept);
/// 3. **our own quantizer** (`trQuantizeRGB`): clamp, × (2ⁿ − 1), round half to even, packed RGB
///    without alpha into a shared Metal buffer, in the same command buffer as its band;
/// 4. the surface is released before the raster is returned for encoding.
///
/// **With a geometry node (S16)** step 2 renders 512 × 512 **output tiles** instead of full-width
/// bands (`GeometryExportTiling`): each tile is the same graph with the geometry map evaluated at
/// the tile's center, Core Image reads only the tile's source bounding box plus two taps, the
/// tiles of a 512-row band fill the same float band, and step 3 quantizes that band. The raster
/// has the output frame's size (crop, then quarter turns), written upright (orientation 1).
///
/// **With an output stage (S21b/S21c; INT-1)** — resize, output sharpening or a watermark — the
/// stage takes the full graph output after geometry: the same bands or tiles are rendered linear
/// and unclamped and feed the stage's horizontal pass (OutputStage.swift), so a cropped, rotated
/// or perspective-corrected photo is resized, sharpened and watermarked like any other. Resize
/// targets and the mark's placement are of the cropped output frame.
///
/// Every band is one command buffer through the shared `InFlightGate(limit: 2)` and the same
/// queue, so Develop frames interleave. The request has no diagnostic, view or display field
/// (DIAG-05).
///
/// **ADR-102 (any size).** The path above is the **whole-frame** path, the reference; every source
/// that fits it takes it (`ExportRenderPlanner`: both sides within one 16,384 px surface and the
/// whole-frame need below the item budget, ADR-106: 12 GiB). A larger source takes the **tiled** path
/// (TiledExportRenderer.swift; PhotoDomain's `ExportTiledPath`): the same provider image rendered
/// window by window, each output band rendered from the same graph on its window. Only a source no
/// tiling fits is refused, with the reason. The tiled graph is bit-identical to the whole-frame graph
/// on the same provider pixels; Apple's decoder is not region-independent (C6-3), which is why a
/// source that fits whole-frame never tiles.
extension DevelopRenderEngine: ExportRenderService {
    public func inspectForExport(_ source: RawSourceHandle) async throws -> SourceInspection {
        try await inspect(source, decoderSelection: RecipeProviderConfig.providerDefault, priority: .export)
    }

    public func admitExport(_ descriptor: ExportItemDescriptor) -> ExportAdmission {
        // ADR-102: no megapixel ceiling. The item takes the whole-frame path where it fits, else the
        // tiled path; it is refused, with the reason, only when no path fits the budget.
        let plan = exportPlan(descriptor)
        guard plan.path != .refused else {
            return .refused(PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: plan.refusal ?? "too large to export"))
        }
        // ADR-079/ADR-106: one export item may use up to its budget (12 GiB) while it holds the heavy lane.
        let budget = configuration.exportMemoryBudgetBytes
        let need = plan.need
        guard need < budget else {
            return .refused(PhotoError(
                .resourceUnavailable, retryability: .permanent,
                safeDiagnostic: "the export estimate \(need) exceeds the memory budget"
            ))
        }
        var footprint = footprintReader.physicalFootprint()
        if footprint + need <= budget {
            return .admitted
        }
        // Interim admission (S06 brief 3.3): evict unleased fit surfaces and the texture pool,
        // pause prefetch, then check again. Never swaps through (docs/07:77).
        exportAdmissionPause.withLock { $0 = true }
        fitCache.evictUnleased()
        pool.removeAll()
        footprint = footprintReader.physicalFootprint()
        if footprint + need <= budget { return .admitted }
        return .wait(footprintBytes: footprint, estimateBytes: need)
    }

    /// What one export item is assumed to need above its starting footprint, and whether that was
    /// observed in this launch: the general seed, the first-item need of an unseen camera model
    /// (G2), or what this session measured for the model and precision plus 15 % (review F1: high-ISO
    /// files of some bodies need far more than the seed). When the margin alone would put an already
    /// exported size over the budget, the observed need itself is used. The SP0 admission and the
    /// heavy-lane descriptor (S07) both use this value.
    func exportNeed(_ descriptor: ExportItemDescriptor) -> (bytes: Int, observed: Bool) {
        let plan = exportPlan(descriptor)
        return (plan.need, plan.observed)
    }

    /// ADR-102: one item's path and need. **The path is the descriptor's and nothing else**
    /// (``ExportRenderPlanner``: static figures — size, depth, camera model table, seeds — the same
    /// in every launch), so an item's pixels never depend on what this session exported before
    /// (B1-A review, 2026-10-31: the earlier run-time demotion to tiled is removed). What this launch
    /// observed only refines the **need** admission waits on, per path population (tiled items are
    /// their own); an observed need still at or over the budget without the margin refuses the item
    /// with that reason (it never switches path).
    struct ExportItemPlan: Sendable, Hashable {
        let path: ExportRenderPath
        let need: Int
        let observed: Bool
        var refusal: String?
    }

    func exportPlan(_ descriptor: ExportItemDescriptor) -> ExportItemPlan {
        let pixels = descriptor.width * descriptor.height
        let budget = configuration.exportMemoryBudgetBytes
        let model = descriptor.cameraModel, precision = descriptor.renderPrecision
        // Batch B1-D: an item with an output stage (resize, output sharpening, watermark) has its own
        // observations and never goes below its own seed (the stage surfaces follow the output size).
        // ADR-102: tiled items are their own population as well.
        let stage = descriptor.hasOutputStage
        // Batch B1-E: an item whose source is a rendered file (S19d-1) is observed apart from the RAW
        // files of the camera its EXIF names.
        let rendered = descriptor.renderedSource
        // ADR-140: an item that decodes the scene tap is its own population too (one more float surface or window).
        let scene = descriptor.sceneSurface
        func observedRefusal(_ need: Int) -> String {
            "this camera's \(descriptor.renderPath.rawValue) exports needed about \(need / (1 << 20)) MiB in this session for "
                + "\(descriptor.width)x\(descriptor.height), more than the \(budget / (1 << 20)) MiB an export may use"
        }
        switch descriptor.renderPath {
        case .refused where descriptor.outputStageRefused:
            return ExportItemPlan(path: .refused, need: ExportItemDescriptor.tiledNeed(descriptor.tiledEstimate), observed: false,
                                  refusal: "the export's size settings give no output this build can make for \(descriptor.width)x\(descriptor.height)")
        case .refused:
            // ADR-115 D-2: the descriptor's static plan refuses against the planning limit (the item
            // budget less the app's allowance and the interactive reserve); the reason names that limit.
            return ExportItemPlan(path: .refused, need: ExportItemDescriptor.tiledNeed(descriptor.tiledEstimate), observed: false,
                                  refusal: ExportRenderPlanner.refusalReason(width: descriptor.width, height: descriptor.height,
                                                                            tiledNeed: ExportItemDescriptor.tiledNeed(descriptor.tiledEstimate),
                                                                            budget: ExportRenderPlanner.planningLimit(), stage: stage))
        case .tiled:
            let seed = ExportItemDescriptor.tiledNeed(descriptor.tiledEstimate)
            var need = exportNeedBook.need(model: model, precision: precision, pixels: pixels, seed: seed, stage: stage, rendered: rendered, tiled: true,
                                           scene: scene)
            let observed = exportNeedBook.observedNeed(model: model, precision: precision, pixels: pixels, stage: stage, rendered: rendered, tiled: true,
                                                       scene: scene)
            if need >= budget, let observed { need = stage ? max(observed, seed) : observed }
            guard need < budget else {
                return ExportItemPlan(path: .refused, need: need, observed: observed != nil,
                                      refusal: observed == nil
                                          ? ExportRenderPlanner.refusalReason(width: descriptor.width, height: descriptor.height, tiledNeed: need,
                                                                              budget: budget, stage: stage)
                                          : observedRefusal(need))
            }
            return ExportItemPlan(path: .tiled, need: need, observed: observed != nil)
        case .wholeFrame:
            let seed = ExportItemDescriptor.tiledNeed(descriptor.wholeFrameEstimate)
            var need = exportNeedBook.need(model: model, precision: precision, pixels: pixels, seed: seed, stage: stage, rendered: rendered,
                                           scene: scene)
            let observed = exportNeedBook.observedNeed(model: model, precision: precision, pixels: pixels, stage: stage, rendered: rendered,
                                                       scene: scene)
            if need >= budget, let observed { need = stage ? max(observed, seed) : observed }
            guard need < budget else {
                return ExportItemPlan(path: .refused, need: need, observed: observed != nil,
                                      refusal: observed == nil ? "the export estimate \(need) exceeds the memory budget" : observedRefusal(need))
            }
            return ExportItemPlan(path: .wholeFrame, need: need, observed: observed != nil)
        }
    }

    public func endExportAdmission() {
        exportAdmissionPause.withLock { $0 = false }
    }

    public func withExportLease<T: Sendable>(_ body: @escaping @Sendable (any ExportLeaseContext) throws -> T) async throws -> T {
        try await runExportLease(descriptor: nil, path: nil, body)
    }

    /// S07 (hook G): the item's lease admitted by the policy with its descriptor (`userJob.export`,
    /// S06's estimate refined from observed peaks, the noninterruptible provider render flagged).
    public func withExportLease<T: Sendable>(
        for item: ExportItemDescriptor, _ body: @escaping @Sendable (any ExportLeaseContext) throws -> T
    ) async throws -> T {
        // ADR-102: the render takes the path admission planned for this item.
        let path = exportPlan(item).path
        return try await runExportLease(descriptor: exportLaneDescriptor(for: item), path: path, body)
    }

    /// The lane's estimate is the admission's need (one authority for the fit, the need book); an
    /// unseen model is unobserved, so the policy runs its first item in isolation. The SP0 boundary
    /// (`WorkScheduler.exportBoundary`) applies the lane's own fit test to this same descriptor.
    public func exportLaneDescriptor(for item: ExportItemDescriptor) -> HeavyJobDescriptor {
        var descriptor = HeavyJobDescriptor.export(item)
        let plan = exportPlan(item)
        descriptor.estimate = ResourceEstimate(residentBytes: plan.need, diskBytes: item.estimate.diskBytes, gpu: item.estimate.gpu,
                                               observed: plan.observed)
        // ADR-102: a tiled item is its own estimate population.
        descriptor.estimateVariant = HeavyJobDescriptor.exportVariant(model: item.cameraModel, precision: item.renderPrecision,
                                                                     tiled: plan.path == .tiled)
            + (item.sceneSurface ? ExportNeedBook.sceneSuffix : "")
        return descriptor
    }

    /// One export item as one heavy-lane job (the same body with or without a policy descriptor).
    private func runExportLease<T: Sendable>(
        descriptor: HeavyJobDescriptor?, path: ExportRenderPath?, _ body: @escaping @Sendable (any ExportLeaseContext) throws -> T
    ) async throws -> T {
        try await lane.run(priority: DecodePriority.export.rawValue, descriptor: descriptor) { [self] isCancelled in
            // The lease lives only for this lane job, so the lane's flag never really escapes.
            try withoutActuallyEscaping(isCancelled) { flag in
                // Review R4: the item's memory is returned before the lane runs anything else.
                // Core Image and ImageIO autorelease on this (non-run-loop) thread, so the item
                // gets its own pool; the export graph context's caches are cleared after it.
                let leaseStartFootprint = MetalRenderContext.physicalFootprint()
                defer { releaseExportMemory(itemStartFootprint: leaseStartFootprint) }
                // The item's real need (peak above its starting footprint) feeds the estimate of
                // the next items of the same camera model (review F1).
                let observer = ExportPeakObserver()
                defer {
                    let peak = observer.stop()
                    exportNeedBook.record(peakAboveStart: peak, item: exportItemFacts.withLock { facts in
                        defer { facts = nil }
                        return facts
                    })
                }
                return try autoreleasepool {
                    try body(ExportLease(engine: self, isCancelled: flag, path: path))
                }
            }
        }
    }

    /// After every export item (review R4): drops the export graph context's cached Metal
    /// resources and returns freed malloc pages, so the next Develop decode starts from the
    /// pre-export footprint instead of the item's residue.
    /// `itemStartFootprint` is the footprint when the item's lease began (batch B1-D, prep risk 2).
    func releaseExportMemory(itemStartFootprint: Int? = nil) {
        context.exportGraphContext.clearCaches()
        let surfaces = exportItemGPUBytes.withLock { bytes -> Int in
            defer { bytes = 0 }
            return bytes
        }
        let before = MetalRenderContext.physicalFootprint()
        if let flush = context.queue.makeCommandBuffer() {
            flush.commit()
            flush.waitUntilCompleted()
        }
        malloc_zone_pressure_relief(nil, 0)
        // Metal returns an item's surfaces on its own schedule: measured 10–490 ms after the last
        // reference went (the float surface plus the output buffer, 0.6–0.8 GB), which made
        // consecutive items start from different footprints and stack on each other. The lane
        // waits for that drop (bounded) before it takes the next job.
        guard surfaces > 0 else { return }
        let started = MetalRenderContext.now()
        let deadline = started + Self.exportReleaseWaitSeconds
        // The counted surfaces include ones the item already emptied (`setPurgeableState(.empty)` as soon as each was done
        // with: the provider surface after the last graph band, the stage's output surface and Y′ plane after the transform).
        // Metal often returns those before `before` is read, so "85 % of the counted bytes below `before`" could not be
        // reached and the lane waited its whole bound (M21-4, batch B1-D: 5 of 16 stage items). The wait also ends when
        // the footprint is back within review F1's flat band above where the item started, which is what the next item
        // needs; when the surfaces are still resident the counted drop is the nearer goal, as before. The bound is unchanged.
        var target = before - surfaces * 85 / 100
        if let itemStartFootprint { target = max(target, itemStartFootprint + ExportLimits.flatBaselineBandBytes) }
        while MetalRenderContext.physicalFootprint() > target, MetalRenderContext.now() < deadline {
            usleep(5_000)
        }
        let waited = MetalRenderContext.now() - started
        exportReleaseStatistics.withLock { statistics in
            statistics.items += 1
            statistics.totalSeconds += waited
            statistics.maximumSeconds = max(statistics.maximumSeconds, waited)
            if MetalRenderContext.physicalFootprint() > target { statistics.timeouts += 1 }
        }
    }

    /// The longest the lane waits for an item's surfaces to leave the footprint (review F1).
    static let exportReleaseWaitSeconds = 0.75

    /// Steps 1–4 above; blocking, on the heavy lane only.
    /// `path` (ADR-102) is the path admission planned for the item; nil (a lease without a
    /// descriptor) plans it here from the provider's size with the same static rule.
    func renderForExport(
        _ request: ExportRenderRequest, path: ExportRenderPath? = nil, isCancelled: @Sendable () -> Bool,
        safePoint: (ExportSafePoint) throws -> Void
    ) throws -> ExportRenderOutcome {
        let footprintAtStart = MetalRenderContext.physicalFootprint()
        guard let quantize = context.quantizeRGB else {
            throw context.computeUnavailable ?? MetalRenderContext.unavailable("the export quantizer kernel is missing")
        }
        guard request.bitDepth == 8 || request.bitDepth == 16 else {
            throw PhotoError(.unsupportedOperation, safeDiagnostic: "export bit depth \(request.bitDepth) is not supported")
        }
        guard request.inspection.config != nil else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "this RAW cannot be decoded by the provider")
        }
        let recipe = request.recipe
        // S04b: an inspection of a pinned decoder that is not offered carries no configuration.
        if let unavailable = request.inspection.unavailableDecoder {
            throw PhotoError(.unsupportedOperation, safeDiagnostic: "RAW decoder \(unavailable) unavailable")
        }
        // S08 (C-12): the export decodes with the same configuration as Develop's settled frame:
        // the inspection resolved for the recipe's provider overrides (its white balance). A
        // provider that cannot apply them refuses here (`unsupportedOperation`), before any
        // render; an export never renders a recipe without one of its operations.
        let resolved = try resolvedInspection(request.inspection, overrides: recipe.values.providerOverrides)
        // S17b: never a double correction — a lens profile component the decoder applied (or may
        // have applied: a rendered file) is refused before any render (S17 brief section 7).
        try LensCorrectionGuard.check(recipe.values, inspection: resolved)
        // S18a: a look that is not for this source (a rendered file, another camera, another provider)
        // is refused before any render; an item whose look is missing is refused by the graph preflight below.
        try CameraLookGuard.check(recipe.values, inspection: resolved.inspection, cameraModel: request.source.cameraModel, looks: cameraLooks)
        guard let config = resolved.config else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "this RAW cannot be decoded by the provider")
        }
        if recipe.providerConfig.isPinned,
           recipe.providerConfig.providerID != config.providerID || recipe.providerConfig.decoderVersion != config.decoderVersion {
            throw PhotoError(
                .unsupportedOperation,
                safeDiagnostic: "RAW decoder \(recipe.providerConfig.decoderVersion ?? "?") unavailable"
            )
        }
        guard recipe.acceptedArtifacts.isEmpty else {
            throw PhotoError(.unsupportedOperation, safeDiagnostic: "the recipe has accepted artifacts that S06 cannot apply")
        }
        // S19d-1: a rendered recipe is exported by the rendered provider and a camera RAW recipe
        // by a RAW provider; a recipe and a file that disagree are never exported.
        guard recipe.providerConfig.isRendered == (config.providerID == ImageIORenderedProvider.identifier) else {
            // The same diagnostic as ExportCoordinator.providerKindMismatchDiagnostic (its remedy text keys on it).
            throw PhotoError(.integrityFailure, safeDiagnostic: "the recipe's provider kind does not match the file")
        }
        // S17c: a pending automatic CA (on, nothing stored yet) is resolved here with the same estimate
        // Develop shows (the store's, else computed now on the As-Shot decode): an export never
        // renders a recipe without its CA removal, and never a different estimate than Develop's.
        let values = try exportAutoCAValues(recipe.values, source: request.source, inspection: request.inspection, isCancelled: isCancelled)
        // S09 (C-12): export renders every operation of the recipe or refuses it, before the
        // provider render, never skipped. The per-operation checks are the graph's (G3).
        try DevelopGraph.preflight(values, kernels: kernels, kernelError: kernelError, looks: cameraLooks)
        // S14: Clarity's coefficients are the analysis of the FIT surface of this decode
        // configuration, as in Develop (operator sheet 0.8): found, or decoded and analyzed here,
        // before the full-resolution surface is allocated (that fit surface is then dropped).
        // S18a: analysis node v3 — the look is part of the analysis input (A3 = Look(Vig(A0))).
        let clarity = try exportClarity(values: values, source: request.source, inspection: resolved, isCancelled: isCancelled)
        // ADR-130: Dehaze's fields likewise come from the fit surface's analysis image (times the exposure gain).
        let dehaze = try exportDehaze(values: values, source: request.source, inspection: resolved, isCancelled: isCancelled)
        // ADR-144: basicTone v2's Whites anchor likewise comes from the fit surface's analysis (the one Develop shows), so the
        // whole-frame path and every tile read the same scalar.
        let whitesAnchor = try exportWhitesAnchor(values: values, source: request.source, inspection: resolved, isCancelled: isCancelled)
        if isCancelled() { throw PhotoErrorBridge.cancelled() }

        // 1. Whole-frame provider render, at the precision the output's bit depth needs (ADR-079).
        let precision = request.renderPrecision
        let renderedSource = request.recipe.providerConfig.isRendered
        exportItemFacts.withLock {
            $0 = ExportNeedBook.Item(model: request.source.cameraModel, precision: precision, pixels: 0, rendered: renderedSource)
        }
        let providerStart = MetalRenderContext.now()
        // S19d-1: the provider the inspection recorded (the RAW adapter or the ImageIO rendered
        // provider); the rest of the path (graph, bands, quantizer) is the same for both.
        guard let provider = registry.provider(id: config.providerID) else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "no provider is registered for this decode configuration")
        }
        let full = try provider.fullResolutionImage(request.source, config: config)
        let width = Int(full.extent.width)
        let height = Int(full.extent.height)
        // ADR-102: no megapixel ceiling. A source the whole-frame path cannot hold renders tiled.
        let route = try exportRoute(planned: path, width: width, height: height, bitDepth: request.bitDepth, model: request.source.cameraModel)
        // ADR-140 (packet P3b-2; plan §5.2): a recipe with a scene-stage node gets the scene tap X₀ of its own decode
        // configuration (boost 0, gamut mapping off), decoded with y₀ and cut at y₀'s rectangles; a source without scene data
        // (a rendered file, a decoder other than 8) renders the labelled oracle form. A version-1 recipe decodes no scene.
        let needsScene = Self.needsSceneTap(values)
        let sceneConfig = needsScene ? sceneTapConfiguration(resolved) : nil
        let sceneStage: String? = needsScene ? (sceneConfig == nil ? SceneTap.provenanceOracle : SceneTap.provenanceSceneTap) : nil
        if sceneConfig != nil { Self.exportSceneTapDecodes.withLock { $0 += 1 } }
        func labelled(_ outcome: ExportRenderOutcome) -> ExportRenderOutcome {
            var outcome = outcome
            outcome.sceneStage = sceneStage
            return outcome
        }
        // S16: a geometry node changes the output frame and is rendered in output tiles. S16b: a
        // perspective is part of the same node.
        // S17b: the lens operations' distortion and lateral CA are part of the same plan (hook 5);
        // S17c: `values` carries the resolved automatic CA.
        let plan = GeometryPlan(values: values, sourceWidth: width, sourceHeight: height)
        // S21b: a resize or output sharpening runs the linear output stage (OutputStage.swift). A
        // photo that keeps its size with no sharpening is the identity and takes the S06 path
        // below, untouched (S21 brief 3.1). S21c: so does a watermark (composited in the stage).
        // It is planned here and run after the local context below, with the whole graph (every
        // operator of batches A to C), never Exposure alone.
        // INT-1: the stage takes the full graph output after geometry, so every size rule is of
        // the output frame O (crop, turns, perspective): resize targets refer to the cropped image
        // (Lightroom) and the mark is placed on the final output.
        let frame = exportFrame(plan)
        let stagePlan = try outputStagePlan(for: request, width: frame.width, height: frame.height)
        // Batch B1-D: an item with an output stage is another population for the need book (its
        // peak can lie in the stage's own surfaces, which depend on the output size, not on the
        // camera's decode), so it is observed and admitted under its own key. Batch B1-G: that
        // holds with a geometry node too; the need stays per SOURCE pixel (the provider phase is
        // of the source whatever the crop), and a stage item never goes below its own seed.
        // ADR-102: a tiled item is its own population as well.
        exportItemFacts.withLock {
            $0 = ExportNeedBook.Item(model: request.source.cameraModel, precision: precision, pixels: width * height,
                                     stage: !stagePlan.isIdentity, rendered: renderedSource, tiled: route.isTiled, scene: sceneConfig != nil)
        }
        if case .tiled(let bandRows, let maximumColumns, fromSurface: false) = route {
            // ADR-140: the scene tap's own provider image (the same configured provider with the scene tap's controls), its
            // windows rendered at y₀'s window rectangles through the item's one provider context.
            var sceneSource: TiledSceneSource?
            if let sceneConfig {
                guard let image = try provider.sceneTapSource?.sceneTapFullResolutionImage(request.source, scene: sceneConfig),
                      image.extent == full.extent else {
                    throw PhotoError(.unsupportedFormat, safeDiagnostic: "the provider produced no scene tap registered with the render")
                }
                sceneSource = TiledSceneSource(image: image, surface: nil, configuration: sceneConfig)
            }
            return labelled(try renderTiledExport(
                request, values: values, full: full, config: config, clarity: clarity, dehaze: dehaze, whitesAnchor: whitesAnchor,
                quantize: quantize, bandRows: bandRows,
                maximumColumns: maximumColumns, stagePlan: stagePlan, footprintAtStart: footprintAtStart, scene: sceneSource,
                inStrips: provider.rendersFullResolutionInStrips, isCancelled: isCancelled, safePoint: safePoint
            ))
        }
        var surface: (any MTLTexture)? = try context.makeFloatTexture(width: width, height: height)
        exportItemGPUBytes.withLock { $0 += width * height * ExportItemDescriptor.floatSurfaceBytesPerPixel }
        // ADR-140: the whole-frame scene tap X₀ (float32, the same size: one more surface, ExportItemDescriptor's scene seed).
        var sceneSurface: (any MTLTexture)?
        if sceneConfig != nil {
            sceneSurface = try context.makeFloatTexture(width: width, height: height)
            exportItemGPUBytes.withLock { $0 += width * height * ExportItemDescriptor.floatSurfaceBytesPerPixel }
        }
        defer {
            _ = surface?.setPurgeableState(.empty) // also on a cancel or an error (review F1)
            surface = nil
            _ = sceneSurface?.setPurgeableState(.empty)
            sceneSurface = nil
        }
        try autoreleasepool {
            let providerContext = context.makeEphemeralProviderContext(precision: precision)
            if let sceneConfig, let sceneTarget = sceneSurface {
                try renderWholeFrameWithSceneTap(request.source, provider: provider, config: config, configHash: resolved.configHash,
                                                 scene: sceneConfig, render: surface!, sceneTarget: sceneTarget, providerContext: providerContext)
            } else {
                try context.renderProviderFloat(full, into: surface!, context: providerContext, inStrips: provider.rendersFullResolutionInStrips)
            }
        }
        let scene = sceneConfig.flatMap { configuration in
            sceneSurface.map { SceneTap.floatInput(context.topDownImage($0), scene: configuration) }
        }
        let providerMilliseconds = Int((MetalRenderContext.now() - providerStart) * 1000)
        let footprintAfterProvider = MetalRenderContext.physicalFootprint()
        if isCancelled() { throw PhotoErrorBridge.cancelled() }
        try safePoint(.afterProviderRender)


        // 2./3. Graph in bands, each quantized into the shared output buffer.
        let graphStart = MetalRenderContext.now()
        // Basic tone (Contrast, Whites, Blacks) is pointwise with global constants, so its bands
        // are exact with no halo. S13: sharpening is a local operator at scale 1; Core Image
        // supplies each band's halo rows (⌈3σ⌉ + 2) from the whole surface through the kernels'
        // regions of interest, and its mask threshold is the statistic of the WHOLE frame, read
        // back here before the first band (never per band; never an estimate).
        if case .tiled(let bandRows, let maximumColumns, fromSurface: true) = route {
            // ADR-102.3 identity qualification (tests only): the tiled graph on windows of this surface.
            return labelled(try renderTiledExport(
                request, values: values, full: full, config: config, clarity: clarity, dehaze: dehaze, whitesAnchor: whitesAnchor,
                quantize: quantize, bandRows: bandRows,
                maximumColumns: maximumColumns, stagePlan: stagePlan, footprintAtStart: footprintAtStart, surface: surface,
                providerMilliseconds: providerMilliseconds,
                scene: sceneConfig.flatMap { configuration in sceneSurface.map { TiledSceneSource(image: nil, surface: $0, configuration: configuration) } },
                isCancelled: isCancelled, safePoint: safePoint
            ))
        }
        // S15: the post-crop vignette and grain are functions of the pixel's place in the output frame
        // (the whole full-resolution image here), so a band reads exactly what the whole frame would.
        // The grain field is generated band by band from the stored seed; its tiles are not kept.
        // S14: Clarity and Texture are local operators at scale 1 too: Core Image supplies each band's
        // halo rows (2·r_m) through their kernels' regions of interest.
        // INT-1: the surface's Core Image wrapper lives only inside this pool, so nothing but
        // `surface` keeps the provider surface alive and the output stage can release it after
        // its step 1 (the stage's memory phases, ExportItemDescriptor.estimate).
        let local = try autoreleasepool {
            try exportLocalContext(values: values, image: context.topDownImage(surface!), clarity: clarity, dehaze: dehaze,
                                   whitesAnchor: whitesAnchor, scene: scene, isCancelled: isCancelled)
        }
        if isCancelled() { throw PhotoErrorBridge.cancelled() }
        if !stagePlan.isIdentity {
            let staged = try renderThroughOutputStage(
                OutputStageTarget(request), plan: stagePlan, surface: &surface, quantize: quantize,
                input: outputStageInput(values, plan: plan, local: local, scene: { _ in scene }),
                isCancelled: isCancelled, safePoint: safePoint
            )
            return labelled(ExportRenderOutcome(
                raster: staged.raster, providerID: config.providerID, decoderVersion: config.decoderVersion,
                graphVersion: DevelopGraph.version, providerMilliseconds: providerMilliseconds, graphMilliseconds: staged.graphMilliseconds,
                bands: staged.bands, surfaceBytes: width * height * 16, footprintAfterProvider: footprintAfterProvider,
                renderPrecision: precision, footprintAtStart: footprintAtStart,
                outputStage: stagePlan, outputStageMilliseconds: staged.stageMilliseconds, watermark: staged.watermark
            ))
        }
        // (Rehearsal: the geometry tiles run after the local context, which the S13/S14 stages
        // before the geometry slot need in every tile.)
        if !plan.isRenderIdentity {
            return labelled(try renderGeometryTiles(
                request, values: values, plan: plan, surface: &surface, quantize: quantize, config: config, providerMilliseconds: providerMilliseconds,
                footprintAfterProvider: footprintAfterProvider, graphStart: graphStart, local: local, scene: scene, precision: precision,
                footprintAtStart: footprintAtStart, isCancelled: isCancelled, safePoint: safePoint
            ))
        }
        let working = try DevelopGraph.apply(
            values, to: context.topDownImage(surface!),
            execution: configuration.exposureExecution, kernels: kernels, local: local,
            frame: EffectsFrame.whole(imageWidth: width, imageHeight: height), storeGrainField: false, looks: cameraLooks, scene: scene
        )
        let outputSpace = OutputColorSpaces.renderSpace(request.colorEncoding)
        let bytesPerSample = request.bitDepth / 8
        let rowBytes = width * OutputRaster.channels * bytesPerSample
        guard let buffer = context.device.makeBuffer(length: rowBytes * height, options: .storageModeShared) else {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "could not allocate the \(width)x\(height) output raster")
        }
        exportItemGPUBytes.withLock { $0 += rowBytes * height }
        var bands = 0
        var row = 0
        var scratches: [Int: any MTLTexture] = [:]
        defer { for band in scratches.values { _ = band.setPurgeableState(.empty) } }
        while row < height {
            if isCancelled() { throw PhotoErrorBridge.cancelled() }
            try safePoint(.betweenBands(bands))
            let rows = min(ExportLimits.bandRows, height - row)
            let band: any MTLTexture
            if let existing = scratches[rows] {
                band = existing
            } else {
                band = try context.makeFloatTexture(width: width, height: rows)
                scratches[rows] = band
            }
            try context.renderExportBand(
                working, imageHeight: height, firstRow: row, rows: rows, band: band, quantize: quantize, output: buffer,
                rowBytes: rowBytes, bitDepth: request.bitDepth, colorSpace: outputSpace
            )
            row += rows
            bands += 1
        }
        let graphMilliseconds = Int((MetalRenderContext.now() - graphStart) * 1000)
        let surfaceBytes = width * height * 16
        // Review F1: the surfaces are emptied as soon as the item is done with them (the float
        // surface here, the bands on return, the output buffer when its raster is released).
        _ = surface?.setPurgeableState(.empty)
        surface = nil
        _ = sceneSurface?.setPurgeableState(.empty)
        sceneSurface = nil
        let raster = OutputRaster(
            width: width, height: height, bitsPerSample: request.bitDepth, rowBytes: rowBytes,
            bytes: UnsafeMutableRawBufferPointer(start: buffer.contents(), count: rowBytes * height), owner: PurgedOnRelease(buffer),
            colorEncoding: request.colorEncoding
        )
        return labelled(ExportRenderOutcome(
            raster: raster, providerID: config.providerID, decoderVersion: config.decoderVersion, graphVersion: DevelopGraph.version,
            providerMilliseconds: providerMilliseconds, graphMilliseconds: graphMilliseconds, bands: bands, surfaceBytes: surfaceBytes,
            footprintAfterProvider: footprintAfterProvider, renderPrecision: precision, footprintAtStart: footprintAtStart
        ))
    }

    /// ADR-140 (tests and reports): export items of this process that decoded the scene tap X₀ (a version-1 recipe never does).
    static let exportSceneTapDecodes = Protected(0)

    /// ADR-140 (packet P3b-2): step 1 for a recipe with a scene-stage node: y₀ into `render` and X₀ into `sceneTarget`, both
    /// whole-frame float32 renders through the item's one provider context. The RAW adapter decodes both from **one**
    /// configured filter (``CIRAWFilterProvider/renderWholeFrameWithSceneTap(_:config:configHash:scene:render:renderScene:)``);
    /// another scene-tap source (a test double) decodes X₀ separately. Never a split render (S06).
    func renderWholeFrameWithSceneTap(
        _ source: RawSourceHandle, provider: any SurfaceProvider, config: DecodeConfig, configHash: SHA256Digest?, scene: SceneTapConfiguration,
        render: any MTLTexture, sceneTarget: any MTLTexture, providerContext: CIContext
    ) throws {
        if let raw = provider as? CIRAWFilterProvider, let configHash {
            try raw.renderWholeFrameWithSceneTap(
                source, config: config, configHash: configHash, scene: scene,
                render: { try context.renderProviderFloat($0, into: render, context: providerContext) },
                renderScene: { try context.renderProviderFloat($0, into: sceneTarget, context: providerContext) }
            )
            return
        }
        let full = try provider.fullResolutionImage(source, config: config)
        guard let image = try provider.sceneTapSource?.sceneTapFullResolutionImage(source, scene: scene), image.extent == full.extent else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "the provider produced no scene tap registered with the render")
        }
        try context.renderProviderFloat(full, into: render, context: providerContext, inStrips: provider.rendersFullResolutionInStrips)
        try context.renderProviderFloat(image, into: sceneTarget, context: providerContext, inStrips: provider.rendersFullResolutionInStrips)
    }

    /// Steps 2–4 with a geometry node (S16): the output frame in 512 × 512 tiles. Cancellation
    /// and the safe points act between bands, as in the band path, and also between tiles.
    ///
    /// Batch B1-C integration with the export item accounting of S06/S07 phase 2 (review F1,
    /// ADR-079), which this path was written before: the outcome reports the item's render
    /// precision and starting footprint; the output buffer counts toward the item's surfaces (the
    /// lane waits for them to leave the footprint before the next job); the float surface, the
    /// band scratches and the output buffer are emptied as soon as the item is done with them,
    /// exactly as in the band path.
    private func renderGeometryTiles(
        _ request: ExportRenderRequest, values: DevelopValues, plan: GeometryPlan, surface: inout (any MTLTexture)?, quantize: any MTLComputePipelineState,
        config: DecodeConfig, providerMilliseconds: Int, footprintAfterProvider: Int, graphStart: TimeInterval,
        local: LocalFilterContext?, scene: SceneStageInput? = nil, precision: ExportRenderPrecision, footprintAtStart: Int,
        isCancelled: @Sendable () -> Bool, safePoint: (ExportSafePoint) throws -> Void
    ) throws -> ExportRenderOutcome {
        guard let source = surface else {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "the export surface is missing")
        }
        let width = plan.outputWidth, height = plan.outputHeight
        guard width >= 1, height >= 1, width <= ExportLimits.maximumDimension, height <= ExportLimits.maximumDimension else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent,
                             safeDiagnostic: "\(width)x\(height) is too large to export on this Mac in this build")
        }
        // Rehearsal (S16 x S21a): the tiles are rendered into the output encoding's space too.
        let outputSpace = OutputColorSpaces.renderSpace(request.colorEncoding)
        let sourceImage = context.topDownImage(source)
        let frame = GeometrySurface.whole(imageWidth: plan.sourceWidth, imageHeight: plan.sourceHeight)
        let bytesPerSample = request.bitDepth / 8
        let rowBytes = width * OutputRaster.channels * bytesPerSample
        guard let buffer = context.device.makeBuffer(length: rowBytes * height, options: .storageModeShared) else {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "could not allocate the \(width)x\(height) output raster")
        }
        exportItemGPUBytes.withLock { $0 += rowBytes * height }
        var bands = 0
        var scratches: [Int: any MTLTexture] = [:]
        defer { for band in scratches.values { _ = band.setPurgeableState(.empty) } }
        for tiles in GeometryExportTiling.bands(outputWidth: width, outputHeight: height) {
            guard let first = tiles.first else { continue }
            if isCancelled() { throw PhotoErrorBridge.cancelled() }
            try safePoint(.betweenBands(bands))
            let rows = first.height
            let band: any MTLTexture
            if let existing = scratches[rows] {
                band = existing
            } else {
                band = try context.makeFloatTexture(width: width, height: rows)
                scratches[rows] = band
            }
            for tile in tiles {
                if isCancelled() { throw PhotoErrorBridge.cancelled() }
                // The same graph as the preview, with the geometry map evaluated at this tile's center.
                let image = try exportGeometryTile(values, image: sourceImage, surface: frame, tile: tile, local: local, scene: scene)
                try autoreleasepool {
                    try context.renderExportTile(image, outputHeight: height, tile: tile, band: band, colorSpace: outputSpace)
                }
            }
            try context.quantizeExportBand(band, rows: rows, firstRow: first.y, quantize: quantize, output: buffer, rowBytes: rowBytes,
                                           bitDepth: request.bitDepth, colorSpace: outputSpace)
            bands += 1
        }
        let graphMilliseconds = Int((MetalRenderContext.now() - graphStart) * 1000)
        let surfaceBytes = plan.sourceWidth * plan.sourceHeight * 16
        // Review F1, as in the band path: the float surface is emptied here, the bands on return,
        // the output buffer when its raster is released.
        _ = surface?.setPurgeableState(.empty)
        surface = nil
        let raster = OutputRaster(
            width: width, height: height, bitsPerSample: request.bitDepth, rowBytes: rowBytes,
            bytes: UnsafeMutableRawBufferPointer(start: buffer.contents(), count: rowBytes * height), owner: PurgedOnRelease(buffer),
            colorEncoding: request.colorEncoding
        )
        return ExportRenderOutcome(
            raster: raster, providerID: config.providerID, decoderVersion: config.decoderVersion, graphVersion: DevelopGraph.version,
            providerMilliseconds: providerMilliseconds, graphMilliseconds: graphMilliseconds, bands: bands, surfaceBytes: surfaceBytes,
            footprintAfterProvider: footprintAfterProvider, renderPrecision: precision, footprintAtStart: footprintAtStart
        )
    }
}

/// What export items of each camera model really needed in this session (review F1): the
/// largest observed peak above the item's starting footprint, per native pixel, keyed by camera
/// model and render precision. Admission uses it (with a margin) instead of the seed once a model
/// has been seen, so a body whose high-ISO files need more than the seed makes later items wait or
/// evict instead of overshooting. S07's `EstimateBook` replaces this.
final class ExportNeedBook: @unchecked Sendable {
    struct Item: Sendable {
        let model: String?
        let precision: ExportRenderPrecision
        let pixels: Int
        /// Batch B1-D: the item ran the output stage (S21b/S21c); observed apart from plain items.
        var stage = false
        /// Batch B1-E: the source is a rendered file (S19d-1); observed apart from the RAW files of
        /// the camera model its EXIF names.
        var rendered = false
        // Batch B1-J: a looked item (S18a) and a defringed item (S17d) are NOT their own populations.
        // The look is pointwise (one Core Image kernel per band or tile, no working surface of its
        // own; its tables — at most 33³ RGBA Float32, 575 KB — are built once per look by
        // `CameraLookRenderResources` and held across items). Defringe adds a 4-row halo and a few
        // single-band intermediates per band or tile, inside the band budget the stage already
        // has. Both are measured at the lease pass (M-LOOK-NEED, M-DF-NEED): a looked or defringed
        // item whose peak exceeds its population's observed need by more than the 15 % margin
        // makes them populations of their own (a FAIL to report, never a silent budget change).
        /// ADR-102: the item rendered tiled (its own population: a fraction of a whole-frame need).
        var tiled = false
        /// ADR-140: the item decoded the scene tap X₀ too (its own population: one more float surface, or window, per item).
        var scene = false
    }

    /// Margin over the largest observed need (files of one body differ: ISO, detail).
    static let marginPercent = 115

    private let observed = Protected([String: Double]())

    private static func key(_ model: String?, _ precision: ExportRenderPrecision, stage: Bool = false, rendered: Bool = false,
                            tiled: Bool = false, scene: Bool = false) -> String {
        HeavyJobDescriptor.exportVariant(model: model, precision: precision, stage: stage, rendered: rendered, tiled: tiled)
            + (scene ? Self.sceneSuffix : "")
    }

    /// ADR-140: the population suffix of items that decoded the scene tap (the lane's estimate variant carries it too).
    static let sceneSuffix = "/sceneTap"


    /// Items below this many pixels measure mostly the export's fixed overhead (decoder, surfaces, encoder state): their peak
    /// is spread over this many pixels instead, so a tiny file never sets a per-pixel need that refuses every larger one
    /// (S19d-1 campaign: two 2,048 px rendered items peaked ~119 MB above start, ~58 KB/px, and refused 1536 x 1024 JPEGs at
    /// a "100,116 MiB" need; the order of the job decided it). Every population (RAW, rendered, stage, tiled) is learned so.
    static let minimumLearningPixels = 1 << 20

    func record(peakAboveStart bytes: Int, item: Item?) {
        guard let item, item.pixels > 0, bytes > 0 else { return }
        let perPixel = Double(bytes) / Double(max(item.pixels, Self.minimumLearningPixels))
        let key = Self.key(item.model, item.precision, stage: item.stage, rendered: item.rendered, tiled: item.tiled, scene: item.scene)
        observed.withLock { $0[key] = max($0[key] ?? 0, perPixel) }
    }

    /// Observed bytes per pixel for a model and precision, or nil (never exported in this session).
    /// `stage`: items that ran the output stage (their own population).
    /// `rendered`: items whose source is a rendered file (their own population as well).
    /// `tiled` (ADR-102): items that rendered tiled (their own population as well).
    func observedBytesPerPixel(model: String?, precision: ExportRenderPrecision, stage: Bool = false, rendered: Bool = false,
                               tiled: Bool = false, scene: Bool = false) -> Double? {
        observed.withLock { $0[Self.key(model, precision, stage: stage, rendered: rendered, tiled: tiled, scene: scene)] }
    }

    /// The need to admit on: what this model and precision needed in this launch plus the margin,
    /// or, for a model not exported yet (G2), the larger of the general seed and
    /// ``ExportItemDescriptor/firstItemNeed(model:precision:pixels:)`` (the model's measured maximum,
    /// else the largest measurement of any body), so a first item never undershoots.
    ///
    /// An item with an output stage (`stage`) never goes below its seed: its stage surfaces follow
    /// the output size, so what another output size of the same camera needed is only a lower bound.
    ///
    /// A rendered-file item (`rendered`) not observed yet is admitted on the same first-item need
    /// as a RAW of that model (no smaller figure has been measured for rendered files).
    /// ADR-102: a tiled item not observed yet is admitted on its own (tiled) seed: the first-item
    /// figures are of the whole-frame provider render, which a tiled item never makes.
    /// ADR-140: a scene-tap item (`scene`) not observed yet adds its X₀ surface to the first-item need
    /// (``ExportItemDescriptor/sceneSurfaceBytes(pixels:)``).
    func need(model: String?, precision: ExportRenderPrecision, pixels: Int, seed: Int, stage: Bool = false, rendered: Bool = false,
              tiled: Bool = false, scene: Bool = false) -> Int {
        guard let perPixel = observedBytesPerPixel(model: model, precision: precision, stage: stage, rendered: rendered, tiled: tiled,
                                                   scene: scene) else {
            return tiled ? seed : max(seed, ExportItemDescriptor.firstItemNeed(model: model, precision: precision, pixels: pixels)
                + (scene ? ExportItemDescriptor.sceneSurfaceBytes(pixels: pixels) : 0))
        }
        let observed = Int(perPixel * Double(pixels)) * Self.marginPercent / 100
        return stage ? max(seed, observed) : observed
    }

    /// The observed need without the margin (admission falls back to it when the margin alone
    /// would put a size that has already been exported over the budget).
    func observedNeed(model: String?, precision: ExportRenderPrecision, pixels: Int, stage: Bool = false, rendered: Bool = false,
                      tiled: Bool = false, scene: Bool = false) -> Int? {
        observedBytesPerPixel(model: model, precision: precision, stage: stage, rendered: rendered, tiled: tiled, scene: scene)
            .map { Int($0 * Double(pixels)) }
    }
}

/// Samples this process's physical footprint every 20 ms while one export item runs and reports
/// the peak above the footprint at the start.
final class ExportPeakObserver: @unchecked Sendable {
    private let start = MetalRenderContext.physicalFootprint()
    private let peak: Protected<Int>
    private let stopped = Protected(false)
    private let done = DispatchSemaphore(value: 0)

    init() {
        peak = Protected(start)
        let thread = Thread { [peak, stopped, done] in
            while !stopped.withLock({ $0 }) {
                let now = MetalRenderContext.physicalFootprint()
                peak.withLock { $0 = max($0, now) }
                usleep(20_000)
            }
            done.signal()
        }
        thread.name = "app.truongroom.export.peak"
        thread.qualityOfService = .utility
        thread.start()
    }

    /// Stops sampling; the peak above the starting footprint (≥ 0).
    func stop() -> Int {
        stopped.withLock { $0 = true }
        done.wait()
        let now = MetalRenderContext.physicalFootprint()
        return max(0, peak.withLock { max($0, now) } - start)
    }
}

/// Keeps the packed output buffer alive for its raster and empties its storage when the raster
/// goes (after the encode), instead of waiting for Metal's deferred free (review F1).
final class PurgedOnRelease: @unchecked Sendable {
    private let buffer: any MTLBuffer
    init(_ buffer: any MTLBuffer) { self.buffer = buffer }
    deinit { _ = buffer.setPurgeableState(.empty) }
}

extension DevelopRenderEngine {
    /// INT-1: the size of the full graph output: the provider image without a geometry node, else
    /// the output frame O of the plan (the same figure as `ExportFrame` in PhotoDomain, from the
    /// size the provider actually returned).
    func exportFrame(_ plan: GeometryPlan) -> OutputPixelSize {
        plan.isRenderIdentity ? OutputPixelSize(width: plan.sourceWidth, height: plan.sourceHeight)
            : OutputPixelSize(width: plan.outputWidth, height: plan.outputHeight)
    }

    /// One export tile of a recipe with a geometry node: the whole Develop graph (the same one as
    /// the preview) on the provider image, with the geometry map evaluated at the tile's center,
    /// composed over the fill (S16, C16-11). Used by S16's tiled export and (INT-1) by the output
    /// stage's input, so both render exactly the same tiles.
    /// ADR-140: `scene` is the scene tap X₀ registered with `image` (nil: a scene-stage node takes its oracle form).
    func exportGeometryTile(
        _ values: DevelopValues, image: CIImage, surface: GeometrySurface, tile: PixelRect, local: LocalFilterContext?,
        scene: SceneStageInput? = nil
    ) throws -> CIImage {
        let staged = try DevelopGraph.applyStages(
            values, to: image, surface: surface, anchor: GeometryExportTiling.anchor(of: tile),
            execution: configuration.exposureExecution, kernels: kernels, local: local, storeGrainField: false,
            // Batch B1-J: the camera look node in every export geometry tile (S18a × INT-1/S16).
            looks: cameraLooks, scene: scene
        )
        return try DevelopGraph.composed(staged, kernels: kernels)
    }

    /// INT-1: what the output stage reads for these values on a provider surface of the plan's
    /// source size: the whole graph in full-width bands without a geometry node (S21b), else the
    /// graph's output frame in S16's tiles. Never a pre-geometry surface: the stage always takes
    /// the full graph output.
    /// ADR-140: `scene` gives the scene tap X₀ registered with a source image the stage passes (the whole-frame scene
    /// input, or the window source's X₀ of that window; nil: a scene-stage node takes its oracle form).
    func outputStageInput(_ values: DevelopValues, plan: GeometryPlan, local: LocalFilterContext?,
                          scene: @escaping (CIImage) -> SceneStageInput? = { _ in nil }) -> OutputStageInput {
        let width = plan.sourceWidth, height = plan.sourceHeight
        guard !plan.isRenderIdentity else {
            return .wholeFrame { [self] image in
                try DevelopGraph.apply(
                    values, to: image, execution: configuration.exposureExecution, kernels: kernels, local: local,
                    frame: EffectsFrame.whole(imageWidth: width, imageHeight: height), storeGrainField: false,
                    // Batch B1-J: the camera look node in the output stage's input (S18a × INT-1).
                    looks: cameraLooks, scene: scene(image)
                )
            }
        }
        let surface = GeometrySurface.whole(imageWidth: width, imageHeight: height)
        return .geometryTiles { [self] image, tile in
            try exportGeometryTile(values, image: image, surface: surface, tile: tile, local: local, scene: scene(image))
        }
    }
}

/// One item's heavy lease (hook F). Created inside the lane job; never escapes it.
final class ExportLease: ExportLeaseContext, @unchecked Sendable {
    private let engine: DevelopRenderEngine
    private let isCancelled: @Sendable () -> Bool
    /// ADR-102: the path admission planned (nil for a lease without a descriptor: the render plans it).
    private let path: ExportRenderPath?

    init(engine: DevelopRenderEngine, isCancelled: @escaping @Sendable () -> Bool, path: ExportRenderPath? = nil) {
        self.engine = engine
        self.isCancelled = isCancelled
        self.path = path
    }

    func render(_ request: ExportRenderRequest, safePoint: (ExportSafePoint) throws -> Void) throws -> ExportRenderOutcome {
        try engine.renderForExport(request, path: path, isCancelled: isCancelled, safePoint: safePoint)
    }

    var lifetimeMaximumFootprint: Int { MetalRenderContext.lifetimeMaximumFootprint() }
}

extension MetalRenderContext {
    /// A private RGBA32Float texture (export surfaces and bands; never CPU-read).
    func makeFloatTexture(width: Int, height: Int) throws(PhotoError) -> any MTLTexture {
        guard width > 0, height > 0, width <= 16_384, height <= 16_384 else {
            throw PhotoError(.invalidInput, safeDiagnostic: "float surface \(width)x\(height) is outside 1...16384")
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: width, height: height, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        descriptor.storageMode = .private
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "could not allocate a \(width)x\(height) float surface")
        }
        return texture
    }

    /// The whole provider image (extent at the origin) into a float surface, stored as extended
    /// linear Rec.2020 (no rounding step: the destination is float32). Blocking; heavy lane only.
    /// ADR-147 (F2): `inStrips` (a provider whose ``SurfaceProvider/rendersFullResolutionInStrips``) renders it in row
    /// strips (``renderProviderStrips(_:imageHeight:rect:into:context:)``) instead of one task.
    func renderProviderFloat(_ image: CIImage, into texture: any MTLTexture, context: CIContext, inStrips: Bool = false) throws {
        if inStrips {
            let rect = PixelRect(x: 0, y: 0, width: Int(image.extent.width), height: Int(image.extent.height))
            try renderProviderStrips(image, imageHeight: rect.height, rect: rect, into: texture, context: context)
            return
        }
        gate.acquireBlocking()
        defer { gate.release() }
        guard let buffer = queue.makeCommandBuffer() else {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "could not create a command buffer")
        }
        let destination = Self.topDownDestination(texture, commandBuffer: buffer, colorSpace: WorkingSpaces.linearRec2020, clamped: false)
        do {
            _ = try context.startTask(toRender: image, from: image.extent, to: destination, at: .zero)
        } catch {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "the provider render could not be encoded")
        }
        buffer.commit()
        buffer.waitUntilCompleted()
        if buffer.status == .error {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "provider command buffer failed")
        }
    }

    /// The rows of a strip render of an image `width` pixels wide: as many as fit 64 MiB of float32 RGBA (the provider
    /// stage's strip size, ``encodeRoundedToHalf``), at least one.
    static func providerStripRows(width: Int) -> Int {
        max(1, (64 << 20) / (max(1, width) * 16))
    }

    /// ADR-147 (F2): top-down pixels `rect` of `image` (an image `imageHeight` rows tall) into `texture` (`rect`'s size),
    /// float32 extended linear Rec.2020, unclamped (``renderProviderFloat(_:into:context:inStrips:)``'s destination) as
    /// full-width strips of ``providerStripRows(width:)`` rows: each strip is one Core Image task into a scratch texture of
    /// exactly its size (a shorter strip in a taller flipped destination would land at its bottom) and is then copied to
    /// its rows. Per pixel the result equals one task over the whole rectangle on a source Core Image renders correctly
    /// (measured 0 difference on 16-bit and 8-bit ramps of 16–96 MP, `TestWork/f1f2-2026-11-24/f2/probe4.log`); on the
    /// rendered provider's in-memory bitmap (ADR-129) one task over a large rectangle is wrong (a copied half), each strip
    /// is not. One command buffer per strip, blocking; heavy lane only. The scratch textures (at most two sizes) are
    /// emptied before return.
    func renderProviderStrips(_ image: CIImage, imageHeight: Int, rect: PixelRect, into texture: any MTLTexture, context: CIContext) throws {
        guard rect.width > 0, rect.height > 0 else { return }
        let stripRows = min(rect.height, Self.providerStripRows(width: rect.width))
        var scratches: [Int: any MTLTexture] = [:]
        defer { for scratch in scratches.values { _ = scratch.setPurgeableState(.empty) } }
        var row = 0
        while row < rect.height {
            let rows = min(stripRows, rect.height - row)
            let scratch: any MTLTexture
            if let existing = scratches[rows] {
                scratch = existing
            } else {
                scratch = try makeFloatTexture(width: rect.width, height: rows)
                scratches[rows] = scratch
            }
            let strip = PixelRect(x: rect.x, y: rect.y + row, width: rect.width, height: rows)
            gate.acquireBlocking()
            defer { gate.release() }
            guard let buffer = queue.makeCommandBuffer() else {
                throw PhotoError(.resourceUnavailable, safeDiagnostic: "could not create a command buffer")
            }
            let destination = Self.topDownDestination(scratch, commandBuffer: buffer, colorSpace: WorkingSpaces.linearRec2020, clamped: false)
            do {
                _ = try context.startTask(toRender: image, from: ExportWindows.ciRect(strip, imageHeight: imageHeight), to: destination, at: .zero)
            } catch {
                throw PhotoError(.resourceUnavailable, safeDiagnostic: "a provider strip could not be encoded")
            }
            guard let blit = buffer.makeBlitCommandEncoder() else {
                throw PhotoError(.resourceUnavailable, safeDiagnostic: "could not encode a provider strip copy")
            }
            blit.copy(from: scratch, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: rect.width, height: rows, depth: 1), to: texture, destinationSlice: 0, destinationLevel: 0,
                      destinationOrigin: MTLOrigin(x: 0, y: row, z: 0))
            blit.endEncoding()
            buffer.commit()
            buffer.waitUntilCompleted()
            if buffer.status == .error {
                throw PhotoError(.resourceUnavailable, safeDiagnostic: "provider strip command buffer failed")
            }
            row += rows
        }
    }

    /// One graph band: top-down rows `[firstRow, firstRow + rows)` of `image` (Core Image
    /// coordinates, origin bottom-left, height `imageHeight`) into `band` in `colorSpace` (sRGB in
    /// S06), clamped, then quantized into `output` at row `firstRow`; one command buffer, blocking.
    func renderExportBand(
        _ image: CIImage, imageHeight: Int, firstRow: Int, rows: Int, band: any MTLTexture, quantize: any MTLComputePipelineState,
        output: any MTLBuffer, rowBytes: Int, bitDepth: Int, colorSpace: ExportBandSpace = .srgb
    ) throws {
        gate.acquireBlocking()
        defer { gate.release() }
        guard let buffer = queue.makeCommandBuffer() else {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "could not create a command buffer")
        }
        let width = band.width
        let rect = CGRect(x: 0, y: imageHeight - firstRow - rows, width: width, height: rows)
        let destination = Self.topDownDestination(band, commandBuffer: buffer, colorSpace: colorSpace.colorSpace, clamped: colorSpace.clamped)
        do {
            _ = try exportGraphContext.startTask(toRender: image, from: rect, to: destination, at: .zero)
        } catch {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "an export band could not be encoded")
        }
        guard let encoder = buffer.makeComputeCommandEncoder() else {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "could not encode the quantizer")
        }
        encodeQuantize(encoder, pipeline: quantize, source: band, rows: rows, firstRow: firstRow, output: output, rowBytes: rowBytes,
                       bitDepth: bitDepth, encode: colorSpace.encode?.arguments ?? .none)
        buffer.commit()
        buffer.waitUntilCompleted()
        if buffer.status == .error {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "export band command buffer failed")
        }
    }

    /// `encode` (ADR-112 item 5): `.none` for a band Core Image already encoded; otherwise the band is
    /// unclamped linear Rec.2020 and the kernel applies the analytic matrix, the clamp and the curve.
    func encodeQuantize(
        _ encoder: any MTLComputeCommandEncoder, pipeline: any MTLComputePipelineState, source: any MTLTexture, rows: Int, firstRow: Int,
        output: any MTLBuffer, rowBytes: Int, bitDepth: Int, encode: QuantizeEncode.Arguments = .none
    ) {
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(source, index: 0)
        encoder.setBuffer(output, offset: 0, index: 0)
        var geometry = SIMD4<UInt32>(UInt32(source.width), UInt32(rows), UInt32(firstRow), UInt32(bitDepth))
        encoder.setBytes(&geometry, length: MemoryLayout<SIMD4<UInt32>>.size, index: 1)
        var stride = UInt32(rowBytes)
        encoder.setBytes(&stride, length: MemoryLayout<UInt32>.size, index: 2)
        var arguments = encode
        encoder.setBytes(&arguments, length: MemoryLayout<QuantizeEncode.Arguments>.stride, index: 3)
        let threads = MTLSize(width: 16, height: 16, depth: 1)
        let groups = MTLSize(width: (source.width + 15) / 16, height: (rows + 15) / 16, depth: 1)
        encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: threads)
        encoder.endEncoding()
    }

    /// Test and measurement entry (T9, M3): quantizes a whole float texture (top-down, already
    /// display-encoded) into a new shared buffer with the export kernel. Blocking.
    func quantizeForTesting(_ texture: any MTLTexture, bitDepth: Int) throws -> OutputRaster {
        guard let quantize = quantizeRGB else { throw Self.unavailable("the export quantizer kernel is missing") }
        let rowBytes = texture.width * 3 * (bitDepth / 8)
        guard let output = device.makeBuffer(length: rowBytes * texture.height, options: .storageModeShared),
              let buffer = queue.makeCommandBuffer(), let encoder = buffer.makeComputeCommandEncoder()
        else { throw PhotoError(.resourceUnavailable, safeDiagnostic: "could not set up the quantizer test") }
        encodeQuantize(encoder, pipeline: quantize, source: texture, rows: texture.height, firstRow: 0, output: output, rowBytes: rowBytes,
                       bitDepth: bitDepth)
        buffer.commit()
        buffer.waitUntilCompleted()
        return OutputRaster(width: texture.width, height: texture.height, bitsPerSample: bitDepth, rowBytes: rowBytes,
                            bytes: UnsafeMutableRawBufferPointer(start: output.contents(), count: rowBytes * texture.height), owner: output)
    }

    /// The kernel's lifetime-maximum physical footprint of this process (`ri_lifetime_max_phys_footprint`).
    static func lifetimeMaximumFootprint() -> Int {
        var info = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        return rc == 0 ? Int(info.ri_lifetime_max_phys_footprint) : 0
    }
}
