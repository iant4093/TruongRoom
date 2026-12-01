import CoreGraphics
import CoreImage
import Foundation
import Metal
import PhotoContracts
import PhotoDomain

/// OP-WB-1 in the render engine (S08): white balance is a **provider-stage** operation. It has
/// no graph node and no kernel; it is the `overrides` of the decode configuration, so:
///
/// - the settled render of a recipe uses the fit surface decoded with that recipe's overrides
///   (`fitKey(_:overrides:)`); another white balance is another surface key, and the previous
///   surface stays in the LRU for undo;
/// - a drag on Temperature or Tint is answered by the drag preview (``ProviderDragStrategy``)
///   until the exact surface exists;
/// - export, background previews and stored previews resolve the same overrides or refuse.
///
/// S13 (provider noise reduction) reuses everything here unchanged: its values become entries
/// of the same `ProviderOverrides`.

/// The engine's provider-stage state (one lock): resolved inspections, the drag session and
/// evidence counters.
struct ProviderStageState {
    struct ResolvedKey: Hashable {
        let baseConfigHash: SHA256Digest
        let overrides: ProviderOverrides
    }

    /// Base configuration hash and overrides → the inspection with the overridden
    /// configuration and its hash (bounded; reconstructible).
    var resolved: [ResolvedKey: SourceInspection] = [:]
    /// The live drag's provider objects. nil while a lane job is using them, and after the
    /// drag ended.
    var session: ProviderDragSession?
    /// Increases when a drag ends: a drag tick that was queued before the end is dropped
    /// without a decode, and a job that finishes after it does not put its session back.
    var epoch: UInt64 = 0
    var dragDecodes = 0
    var sessionsEnded = 0
    var picks = 0
}

extension DevelopRenderEngine {
    static let resolvedInspectionLimit = 256

    // MARK: Resolved inspections

    public func resolvedInspection(_ inspection: SourceInspection, overrides: ProviderOverrides) throws -> SourceInspection {
        guard let base = inspection.config, let baseHash = inspection.configHash else {
            guard overrides.isEmpty else {
                throw PhotoError(.unsupportedFormat, safeDiagnostic: "this RAW cannot be decoded by the provider")
            }
            return inspection
        }
        if overrides == base.overrides { return inspection }
        let key = ProviderStageState.ResolvedKey(baseConfigHash: baseHash, overrides: overrides)
        if let cached = providerStage.withLock({ $0.resolved[key] }) { return cached }
        // Refused here when the provider did not report the control (a rendered file has no
        // kelvin white balance): `unsupportedOperation`, never a decode without the override.
        let config = try base.applying(overrides)
        let hash = digester.sha256(of: try config.encoded())
        let resolved = SourceInspection(
            inspection: inspection.inspection, config: config, configHash: hash,
            declaredSizeMismatch: inspection.declaredSizeMismatch, orientationMismatch: inspection.orientationMismatch
        )
        providerStage.withLock { state in
            if state.resolved.count >= Self.resolvedInspectionLimit { state.resolved.removeAll() }
            state.resolved[key] = resolved
        }
        return resolved
    }

    // MARK: The drag preview (E-WB-DRAG; the strategy is `configuration.providerDragStrategy`)

    /// The working input of a drag tick: an exact provider render with the request's overrides
    /// at the strategy's reduced scale. nil when the request has no override or its exact fit
    /// surface already exists (the accurate path then renders it).
    ///
    /// One heavy-lane job per coalesced tick (the coordinator keeps one render in flight and one
    /// pending), admitted like a fit decode: the S07 policy sees an `interactive.activeFit` job
    /// of the same request key for the whole drag, and S04's in-job admission runs before the
    /// first (cold) decode of a session. The frame is never inserted in the fit LRU. A tick that
    /// is still queued when the drag ends (`endProviderDrag`) is cancelled: no stale decode.
    func providerDragInput(for request: RenderRequest) async throws -> Input? {
        let overrides = request.values.providerOverrides
        guard !overrides.isEmpty, let base = cachedInspection(for: request.source), let baseConfig = base.config,
              let baseHash = base.configHash
        else { return nil }
        let resolved = try resolvedInspection(base, overrides: overrides)
        guard let config = resolved.config, let configHash = resolved.configHash else { return nil }
        if fitCache.contains(Self.fitKey(request.source, configHash: configHash)) { return nil }

        let strategy = configuration.providerDragStrategy
        let source = request.source
        let nativeWidth = base.inspection.nativeWidth
        let nativeHeight = base.inspection.nativeHeight
        let oriented = source.orientation.orientedSize(width: nativeWidth, height: nativeHeight)
        let frame = ViewGeometry.fitFrameSize(
            imageWidth: oriented.width, imageHeight: oriented.height, canvasWidth: request.view.canvasPixelWidth,
            canvasHeight: request.view.canvasPixelHeight
        )
        let scale = strategy.scale(canvasLongEdge: max(frame.width, frame.height), nativeLongEdge: max(nativeWidth, nativeHeight))
        let pixels = nativeWidth * nativeHeight
        let sessionKey = Self.fitKey(source, configHash: baseHash)
        let job = jobDescriptor(.fitDecode, priority: .activeFit, pixels: pixels,
                                requestKey: "drag-" + String(source.sourceHash.hex.prefix(12)))
        let provider = self.provider
        let stage = providerStage
        let draft = strategy.draftMode
        // The drag this tick belongs to (read before the job is queued).
        let epoch = stage.withLock { $0.epoch }
        let lease: SurfaceLease = try await lane.run(priority: DecodePriority.activeFit.rawValue, descriptor: job) { [weak self] isCancelled in
            if isCancelled() { throw PhotoErrorBridge.cancelled() }
            // The session leaves the box while this job uses it (one lane job at a time). A tick
            // whose drag ended while it was queued is dropped here, before any decode.
            let taken = stage.withLock { state -> (live: Bool, session: ProviderDragSession?) in
                guard state.epoch == epoch else { return (false, nil) }
                let session = state.session
                state.session = nil
                return (true, session)
            }
            guard taken.live else { throw PhotoErrorBridge.cancelled() }
            let existing = taken.session
            let reusable = existing?.key == sessionKey ? existing : nil
            // A new session is a cold decode: S04's admission (evict first, refuse rather than swap).
            // ADR-091: a drag tick never waits for memory (a newer tick replaces it); it is refused
            // at once with the typed memory error.
            let large = reusable == nil
                ? (try self?.admit(pixels: pixels, priority: .activeFit, waitsForMemory: false, sourceHash: source.sourceHash) ?? false)
                : false
            defer { if large { self?.endLargeAdmission() } }
            let session = try reusable ?? provider.makeDragSession(source, base: baseConfig, key: sessionKey)
            let interval = Self.decodeSignposts.beginInterval("providerDragDecode")
            defer { Self.decodeSignposts.endInterval("providerDragDecode", interval) }
            let lease = try provider.decodeDragFrame(source, session: session, config: config, configHash: configHash, scale: scale, draft: draft)
            stage.withLock { state in
                state.dragDecodes += 1
                if state.epoch == epoch {
                    state.session = session // the drag is still live: the next tick reuses it
                } else {
                    state.sessionsEnded += 1 // the drag ended meanwhile: released with this job
                }
            }
            return lease
        }
        return Input(image: context.topDownImage(lease.texture), lease: lease, isFull: false, isDragPreview: true)
    }

    public func endProviderDrag() {
        let ended: ProviderDragSession? = providerStage.withLock { state in
            let session = state.session
            state.session = nil
            state.epoch &+= 1
            if session != nil { state.sessionsEnded += 1 }
            return session
        }
        // Dropping the session releases its filter and its provider context (Core Image keeps
        // decode buffers with the context that rendered them).
        if ended != nil {
            Self.decodeSignposts.emitEvent("providerDragEnded")
            // ADR-091: the drag session's decode buffers are released.
            admissionWaiter.wake()
        }
    }

    // MARK: The white balance selector (operator sheet 1.3, candidate P1; ADR-058 item 4)

    public func pickWhiteBalance(_ source: RawSourceHandle, overrides: ProviderOverrides, at point: NormalizedPoint) async throws -> WhiteBalancePick {
        guard let base = cachedInspection(for: source), base.config != nil else {
            throw PhotoError(.resourceUnavailable, retryability: .transient, safeDiagnostic: "the photo is not inspected yet")
        }
        if let reason = base.inspection.whiteBalanceSupport.reason {
            throw PhotoError(.unsupportedOperation, retryability: .permanent, safeDiagnostic: reason)
        }
        let resolved = try resolvedInspection(base, overrides: overrides)
        guard let config = resolved.config, let fit = fitCache.lookup(Self.fitKey(source, configHash: resolved.configHash)) else {
            throw PhotoError(.resourceUnavailable, retryability: .transient, safeDiagnostic: "the fit surface is not materialized")
        }
        providerStage.withLock { $0.picks += 1 }
        guard (0...1).contains(point.x), (0...1).contains(point.y) else { return .rejected(.outsideImage, patch: nil) }
        let lease = fit.lease
        let centerX = min(lease.fullWidth - 1, max(0, Int((point.x * Double(lease.fullWidth)).rounded(.down))))
        let centerY = min(lease.fullHeight - 1, max(0, Int((point.y * Double(lease.fullHeight)).rounded(.down))))
        // The clip plateau of the current decode (operator sheet 2.0.3), from its analysis image.
        let analysis = try await toneAnalysis(for: source, overrides: overrides)
        let patch = WhiteBalancePatchSampler.measure(
            surface: lease.texture, resolutionScale: lease.descriptor.resolutionScale, centerX: centerX, centerY: centerY,
            patchSourcePixels: configuration.pickerPatchSourcePixels, thresholds: WhiteBalancePatchSampler.plateauThresholds(analysis)
        )
        // The app rejects (E-WB-API: the provider does not).
        if patch.clippedSamples > 0 { return .rejected(.clipped, patch: patch) }
        if patch.luminance < WhiteBalancePatchSampler.minimumLuminance { return .rejected(.tooDark, patch: patch) }

        // The coordinate conversion (ADR-058 item 4): oriented full-resolution pixel → the native,
        // unoriented pixel the provider's `neutralLocation` is expressed in.
        let native = source.orientation.sourcePixel(
            orientedX: centerX, orientedY: centerY, sourceWidth: base.inspection.nativeWidth, sourceHeight: base.inspection.nativeHeight
        )
        let provider = self.provider
        let block = configuration.pickerPatchSourcePixels
        let pixels = base.inspection.nativeWidth * base.inspection.nativeHeight
        let job = jobDescriptor(.inspect, priority: .activeFit, pixels: pixels, requestKey: "pick-" + String(source.sourceHash.hex.prefix(12)))
        let neutral: WhiteBalanceNeutral = try await lane.run(priority: DecodePriority.activeFit.rawValue, descriptor: job) { _ in
            let interval = Self.decodeSignposts.beginInterval("neutralReadback")
            defer { Self.decodeSignposts.endInterval("neutralReadback", interval) }
            let values = try provider.neutralReadback(source, config: config, nativeX: native.x, nativeY: native.y, patchSourcePixels: block)
            return WhiteBalanceNeutral(temperature: values.temperature, tint: values.tint)
        }
        return .neutral(temperature: neutral.temperature, tint: neutral.tint, patch: patch)
    }
}

struct WhiteBalanceNeutral: Sendable {
    let temperature: Double
    let tint: Double
}

/// The picker's patch measurement (operator sheet 1.3 "Sample" and "Rejection"; C-9, C-10): the
/// source-pixel square around the picked pixel, area-weighted on the materialized fit surface of
/// the current decode (document 20 pixel centers), with the provider-clip plateau test of
/// section 2.0.3. CPU only; a few dozen samples.
public enum WhiteBalancePatchSampler {
    /// The patch edge in source pixels (5×5, docs/29 OP-WB-1).
    public static let patchSourcePixels = 5
    /// Rule (b): a patch darker than 0.18·2⁻⁷ is "Too dark to measure".
    public static let minimumLuminance = 0.18 / 128

    /// Per channel: `(1 − 2⁻⁸)·M_c` when the channel is plateau-clipped in the analysis image of
    /// the decode, else nil (no sample of that channel counts as clipped).
    public static func plateauThresholds(_ analysis: ToneAnalysisImage) -> [Double?] {
        (0..<3).map { channel in
            analysis.plateauChannels[channel] ? Double(analysis.channelMaxima[channel]) * (1 - ToneAnalysisImage.plateauTolerance) : nil
        }
    }

    /// The surface pixels a patch touches and the overlap of each with the patch, along one axis:
    /// the source interval `[center − ⌊n/2⌋, center − ⌊n/2⌋ + n)` clipped to the image, divided
    /// by `resolutionScale` (source pixels per surface pixel).
    public static func span(center: Int, patchSourcePixels: Int, resolutionScale: Double, limit: Int) -> (first: Int, weights: [Double]) {
        let scale = max(resolutionScale, .leastNonzeroMagnitude)
        let low = Double(center - patchSourcePixels / 2) / scale
        let high = Double(center - patchSourcePixels / 2 + patchSourcePixels) / scale
        let from = min(max(low, 0), Double(limit))
        let to = min(max(high, from), Double(limit))
        guard to > from else { return (min(max(Int(from), 0), max(limit - 1, 0)), [1]) }
        return ToneAnalysis.span(from: from, to: to, limit: limit)
    }

    /// Measures a patch from samples of a `width × height` surface. `sample(x, y)` returns the
    /// linear Rec.2020 (R, G, B) of surface pixel (x, y), upper-left origin.
    public static func measure(
        width: Int, height: Int, resolutionScale: Double, centerX: Int, centerY: Int, patchSourcePixels: Int = patchSourcePixels,
        thresholds: [Double?], sample: (Int, Int) -> (Double, Double, Double)
    ) -> WhiteBalancePatch {
        let columns = span(center: centerX, patchSourcePixels: patchSourcePixels, resolutionScale: resolutionScale, limit: width)
        let rows = span(center: centerY, patchSourcePixels: patchSourcePixels, resolutionScale: resolutionScale, limit: height)
        var sum = (0.0, 0.0, 0.0)
        var area = 0.0
        var samples = 0
        var clipped = 0
        for (rowOffset, rowWeight) in rows.weights.enumerated() {
            for (columnOffset, columnWeight) in columns.weights.enumerated() {
                let weight = rowWeight * columnWeight
                guard weight > 0 else { continue }
                let value = sample(columns.first + columnOffset, rows.first + rowOffset)
                sum.0 += weight * value.0
                sum.1 += weight * value.1
                sum.2 += weight * value.2
                area += weight
                samples += 1
                let channels = [value.0, value.1, value.2]
                // Rule (a): any channel of any sample in the provider-clip plateau.
                if (0..<3).contains(where: { channel in thresholds[channel].map { channels[channel] >= $0 } ?? false }) { clipped += 1 }
            }
        }
        let mean = area > 0 ? [sum.0 / area, sum.1 / area, sum.2 / area] : [0, 0, 0]
        let luminance = 0.2627 * mean[0] + 0.6780 * mean[1] + 0.0593 * mean[2]
        return WhiteBalancePatch(centerX: centerX, centerY: centerY, mean: mean, luminance: luminance, samples: samples, clippedSamples: clipped)
    }

    /// The same on a top-down RGBA16Float surface (CPU-readable, `.shared` storage): only the
    /// patch's own pixels are read back.
    static func measure(
        surface texture: any MTLTexture, resolutionScale: Double, centerX: Int, centerY: Int, patchSourcePixels: Int, thresholds: [Double?]
    ) -> WhiteBalancePatch {
        let columns = span(center: centerX, patchSourcePixels: patchSourcePixels, resolutionScale: resolutionScale, limit: texture.width)
        let rows = span(center: centerY, patchSourcePixels: patchSourcePixels, resolutionScale: resolutionScale, limit: texture.height)
        let regionWidth = columns.weights.count
        let regionHeight = rows.weights.count
        var half = [Float16](repeating: 0, count: regionWidth * regionHeight * 4)
        half.withUnsafeMutableBytes { raw in
            texture.getBytes(raw.baseAddress!, bytesPerRow: regionWidth * 8,
                             from: MTLRegionMake2D(columns.first, rows.first, regionWidth, regionHeight), mipmapLevel: 0)
        }
        return measure(
            width: texture.width, height: texture.height, resolutionScale: resolutionScale, centerX: centerX, centerY: centerY,
            patchSourcePixels: patchSourcePixels, thresholds: thresholds
        ) { x, y in
            let index = ((y - rows.first) * regionWidth + (x - columns.first)) * 4
            return (Double(half[index]), Double(half[index + 1]), Double(half[index + 2]))
        }
    }
}
