import CoreImage
import Foundation
import Metal
import PhotoContracts
import PhotoDomain

/// S17c: OP-CA-AUTO-1 in the renderer — the analysis node's automatic lateral-CA estimate (S17 brief
/// section 6; ADR-063).
///
/// **Where the estimate comes from.** It is made on the **As-Shot** decode of the source (the
/// inspection's own configuration, never the recipe's white-balance or noise-reduction overrides),
/// before any TruongRoom operation, so it measures the photo's own misregistration and is the same
/// number for every recipe of the source:
/// - arm B (``AutoCAArm/ringTiles``, the provisional selection): the 48 ring tiles decoded at full
///   resolution as regions (the full-resolution reference of ADR-063, so the settled fit view and
///   the export agree by construction);
/// - arm A (``AutoCAArm/fitScale``): the ≤ 2048 px analysis image of the fit surface. While arm B
///   is selected, Develop computes arm A first (cheap: the fit surface is already in memory), and a
///   frame rendered with it is labelled ``FrameApproximation/autoCAFitEstimate``.
///
/// **Where it is used.** A recipe stores `caAuto.resolved` at its next commit; until then a pending
/// `caAuto` (on, nothing stored) is filled at render time from the store (``AutoCAEstimateStore``):
/// - Develop frames, the histogram and the refined fit: the selected arm's estimate when the store
///   has it; else the fit-scale estimate (labelled); else no lateral-CA removal, labelled
///   ``FrameApproximation/autoCAPending``. Develop asks for the estimate on open (utility lane,
///   cancellable when the photo changes), never as a background job over the library;
/// - export: the selected arm's estimate, computed inside the export lease when the store has none
///   (never a pending frame: an export never lacks an operation of its recipe);
/// - stored previews (Develop's accurate frame, the background preview build): the selected arm's
///   estimate when the store has it, else the preview is rendered without it (phase-1 question
///   Q-S17c-3: the brief forbids a background estimate over the library).
///
/// **Versions (ADR-131 with ADR-100.1).** Every estimate is for one `caAuto` operation version: a
/// pending v2 operation (every new photo) uses ``AutoCAEstimator`` (v2: gated 12 × 8 grid, 2-D tile
/// shifts, radial + translation, guard); a pending v1 operation (a recipe recorded before v2, not yet
/// updated to the current process) uses the frozen ``AutoCAEstimatorV1``, so its render is unchanged.
/// The store keys and the fill both carry the version; a result never fills an operation of the other.
extension DevelopRenderEngine {
    /// The As-Shot inspection of a source (the decode the estimate is made on), or nil before it
    /// was inspected.
    func autoCAKey(_ source: RawSourceHandle, inspection: SourceInspection?, arm: AutoCAArm,
                   version: Int = CAAutoValues.algorithmVersion) -> AutoCAEstimateKey? {
        guard let inspection, let configHash = inspection.configHash, CAAutoValues.renderableVersions.contains(version) else { return nil }
        return AutoCAEstimateKey(sourceHash: source.sourceHash, configHash: configHash, arm: arm, algorithmVersion: version)
    }

    public func cachedAutoCAEstimate(for source: RawSourceHandle, version: Int) -> AutoCAEstimate? {
        autoCAKey(source, inspection: cachedInspection(for: source), arm: AutoCAConstants.selectedArm, version: version).flatMap(autoCAStore.lookup)
    }

    /// The fit-scale estimate (arm A) when the store has it.
    func cachedFitScaleAutoCA(for source: RawSourceHandle, version: Int) -> AutoCAEstimate? {
        autoCAKey(source, inspection: cachedInspection(for: source), arm: .fitScale, version: version).flatMap(autoCAStore.lookup)
    }

    /// One arm's estimate: found, or computed on the heavy lane (one per key at a time).
    public func estimateAutoCA(_ source: RawSourceHandle, arm: AutoCAArm, version: Int, priority: DecodePriority) async throws -> AutoCAEstimate {
        guard let inspection = cachedInspection(for: source), let key = autoCAKey(source, inspection: inspection, arm: arm, version: version) else {
            throw PhotoError(.resourceUnavailable, retryability: .transient, safeDiagnostic: "the photo is not inspected yet")
        }
        if let found = autoCAStore.lookup(key) { return found }
        let pixels = inspection.inspection.nativeWidth * inspection.inspection.nativeHeight
        let job = jobDescriptor(.autoCAEstimate, priority: priority, pixels: arm == .ringTiles ? pixels : 0,
                                requestKey: "autoCA-" + String(source.sourceHash.hex.prefix(12)))
        let lane = self.lane
        let task: Task<AutoCAEstimate, Error> = autoCAInflight.withLock { inflight in
            if let existing = inflight[key] { return existing }
            let created = Task<AutoCAEstimate, Error> { [weak self] in
                guard let engine = self else { throw PhotoErrorBridge.cancelled() }
                return try await lane.run(priority: priority.rawValue, descriptor: job) { isCancelled in
                    let interval = Self.decodeSignposts.beginInterval("autoCAEstimate", "\(arm.rawValue) v\(version)")
                    defer { Self.decodeSignposts.endInterval("autoCAEstimate", interval) }
                    return try engine.computeAutoCA(source, inspection: inspection, arm: arm, version: version, isCancelled: isCancelled)
                }
            }
            inflight[key] = created
            return created
        }
        do {
            let estimate = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            autoCAStore.insert(estimate, for: key)
            autoCAInflight.withLock { $0[key] = nil }
            return estimate
        } catch {
            autoCAInflight.withLock { $0[key] = nil }
            throw error
        }
    }

    /// The blocking estimate (heavy lane only): reads the arm's tiles from the As-Shot decode and fits
    /// with the estimator of `version`.
    func computeAutoCA(
        _ source: RawSourceHandle, inspection: SourceInspection, arm: AutoCAArm, version: Int = CAAutoValues.algorithmVersion,
        isCancelled: @Sendable () -> Bool
    ) throws -> AutoCAEstimate {
        let legacy = version == CAAutoValues.legacyVersion
        guard let config = inspection.config, let configHash = inspection.configHash else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "this RAW cannot be decoded by the provider")
        }
        guard let provider = registry.provider(id: config.providerID) else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "no provider is registered for this decode configuration")
        }
        let started = MetalRenderContext.now()
        let constantsV1 = AutoCAConstantsV1.current
        let constants = AutoCAConstants.current
        var tiles: [AutoCATile] = []
        let sourceWidth: Int, sourceHeight: Int
        switch arm {
        case .ringTiles:
            let pixels = inspection.inspection.nativeWidth * inspection.inspection.nativeHeight
            let large = try admit(pixels: pixels, priority: .activeFull)
            defer { if large { endLargeAdmission() } }
            let full = try provider.fullResolutionImage(source, config: config)
            sourceWidth = Int(full.extent.width)
            sourceHeight = Int(full.extent.height)
            let rects = legacy
                ? AutoCAEstimatorV1.ringTileRects(sourceWidth: sourceWidth, sourceHeight: sourceHeight, constants: constantsV1)
                : AutoCAEstimator.gridTileRects(sourceWidth: sourceWidth, sourceHeight: sourceHeight, constants: constants)
            let bandContext = context.makeEphemeralProviderContext()
            var texture: (any MTLTexture)?
            for rect in rects {
                if isCancelled() { throw PhotoErrorBridge.cancelled() }
                if texture == nil || texture?.width != rect.width || texture?.height != rect.height {
                    texture = try context.makeSurfaceTexture(width: rect.width, height: rect.height)
                }
                guard let texture else { continue }
                let region = PixelRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
                try autoreleasepool {
                    try context.renderBand(full, imageHeight: sourceHeight, band: region, region: region, into: texture, context: bandContext,
                                           isolatedStrips: provider.rendersFullResolutionInStrips)
                }
                tiles.append(Self.autoCATile(texture, rect: rect, imageWidth: rect.width, originX: rect.x, originY: rect.y))
            }
        case .fitScale:
            let fitLease: SurfaceLease
            if let fit = fitCache.lookup(Self.fitKey(source, configHash: configHash)) {
                fitLease = fit.lease
            } else {
                if isCancelled() { throw PhotoErrorBridge.cancelled() }
                fitLease = try provider.decodeFit(source, config: config, configHash: configHash, longEdge: configuration.fitLongEdge,
                                                  ephemeralContext: true)
            }
            sourceWidth = fitLease.fullWidth
            sourceHeight = fitLease.fullHeight
            let texture = fitLease.texture
            let width = texture.width, height = texture.height
            var half = [Float16](repeating: 0, count: width * height * 4)
            half.withUnsafeMutableBytes { raw in
                texture.getBytes(raw.baseAddress!, bytesPerRow: width * 8, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            }
            let floats = half.map(Float.init)
            let size = legacy
                ? AutoCAEstimatorV1.fitAnalysisSize(width: width, height: height, constants: constantsV1)
                : AutoCAEstimator.fitAnalysisSize(width: width, height: height, constants: constants)
            let analysis = floats.withUnsafeBufferPointer {
                AutoCAEstimatorV1.downsample($0, width: width, height: height, channels: 4, to: size)
            }
            let scaleX = Double(sourceWidth) / Double(size.width), scaleY = Double(sourceHeight) / Double(size.height)
            let rects = legacy
                ? AutoCAEstimatorV1.fitTileRects(analysisWidth: size.width, analysisHeight: size.height, constants: constantsV1)
                : AutoCAEstimator.fitTileRects(analysisWidth: size.width, analysisHeight: size.height, constants: constants)
            analysis.withUnsafeBufferPointer { buffer in
                for rect in rects {
                    tiles.append(AutoCATile.cut(rect, from: buffer, imageWidth: size.width, channels: 3, scaleX: scaleX, scaleY: scaleY))
                }
            }
        }
        if legacy {
            let result = try AutoCAEstimatorV1.estimate(tiles: tiles, sourceWidth: sourceWidth, sourceHeight: sourceHeight, constants: constantsV1,
                                                        isCancelled: isCancelled)
            return AutoCAEstimate(
                resolution: result.resolution, arm: arm, confidentTiles: result.fits.map(\.confidentTiles), residualRMS: result.fits.map(\.residualRMS),
                milliseconds: (MetalRenderContext.now() - started) * 1000
            )
        }
        let result = try AutoCAEstimator.estimate(tiles: tiles, sourceWidth: sourceWidth, sourceHeight: sourceHeight, constants: constants,
                                                  isCancelled: isCancelled)
        return AutoCAEstimate(
            resolution: result.resolution, arm: arm, confidentTiles: result.fits.map(\.tiles), residualRMS: result.fits.map(\.residualRMS),
            milliseconds: (MetalRenderContext.now() - started) * 1000
        )
    }

    /// One RGBA16Float tile texture as planar Float RGB.
    static func autoCATile(_ texture: any MTLTexture, rect: AutoCATileRect, imageWidth: Int, originX: Int, originY: Int) -> AutoCATile {
        let width = rect.width, height = rect.height
        var half = [Float16](repeating: 0, count: width * height * 4)
        half.withUnsafeMutableBytes { raw in
            texture.getBytes(raw.baseAddress!, bytesPerRow: width * 8, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        let floats = half.map(Float.init)
        return floats.withUnsafeBufferPointer { buffer in
            AutoCATile.cut(AutoCATileRect(x: 0, y: 0, width: width, height: height, margin: rect.margin), from: buffer, imageWidth: width,
                           channels: 4).moved(originX: Double(originX), originY: Double(originY))
        }
    }

    // MARK: Values for a render

    /// The values a render uses: a pending `caAuto` filled with the store's estimate, and the label
    /// of the frame when it is not the exact one (nil: exact).
    func autoCAValues(_ values: DevelopValues, source: RawSourceHandle) -> (values: DevelopValues, approximation: FrameApproximation?) {
        guard values.caAuto.needsEstimate else { return (values, nil) }
        var filled = values
        let version = values.caAuto.version
        if let selected = cachedAutoCAEstimate(for: source, version: version) {
            filled.caAuto = values.caAuto.filling(selected.resolution)
            return (filled, nil)
        }
        if AutoCAConstants.selectedArm != .fitScale, let fit = cachedFitScaleAutoCA(for: source, version: version) {
            filled.caAuto = values.caAuto.filling(fit.resolution)
            return (filled, .autoCAFitEstimate)
        }
        return (values, .autoCAPending)
    }

    /// The label text of a frame whose lateral-CA removal is not the exact one.
    static func autoCALabel(_ approximation: FrameApproximation) -> String? {
        switch approximation {
        case .autoCAPending: "chromatic aberration not removed yet (estimating)"
        case .autoCAFitEstimate: "chromatic aberration removed with the fit-scale estimate (full-resolution estimate running)"
        default: nil
        }
    }

    /// For an export (blocking; inside the export lease): a pending `caAuto` filled with the
    /// selected arm's estimate, found or computed now on the As-Shot decode. Never pending.
    func exportAutoCAValues(_ values: DevelopValues, source: RawSourceHandle, inspection: SourceInspection,
                            isCancelled: @Sendable () -> Bool) throws -> DevelopValues {
        guard values.caAuto.needsEstimate else { return values }
        let version = values.caAuto.version
        guard let key = autoCAKey(source, inspection: inspection, arm: AutoCAConstants.selectedArm, version: version) else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "this RAW cannot be decoded by the provider")
        }
        let estimate: AutoCAEstimate
        if let found = autoCAStore.lookup(key) {
            estimate = found
        } else {
            estimate = try computeAutoCA(source, inspection: inspection, arm: AutoCAConstants.selectedArm, version: version, isCancelled: isCancelled)
            autoCAStore.insert(estimate, for: key)
        }
        var filled = values
        filled.caAuto = values.caAuto.filling(estimate.resolution)
        return filled
    }
}

extension AutoCATile {
    /// The same pixels placed at another origin in S (scale 1).
    func moved(originX: Double, originY: Double) -> AutoCATile {
        AutoCATile(width: width, height: height, red: red, green: green, blue: blue, originX: originX, originY: originY, scaleX: scaleX,
                   scaleY: scaleY, margin: margin)
    }
}
