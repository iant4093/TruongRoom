import CoreGraphics
import CoreImage
import Foundation
import Metal
import PhotoContracts
import PhotoDomain

/// **The sharpening analysis node** (S13; ADR-062 item 3, ADR-063): the mask threshold `θ_f` of
/// ``SharpenMaskPolicy`` is a statistic of a whole frame, so it is computed once per frame state
/// before the render that needs it, cached, and handed to the graph in a `LocalFilterContext`.
/// It is needed only while Masking is above 0.
///
/// **What it depends on, all in the cache key** (``SharpenAnalysisKey``): the decode (source,
/// decoder, provider overrides: the configuration hash), the frame it was taken over (its size
/// in render pixels, which fixes the render scale), every operation before the sharpen stage
/// (the upstream values), the radius (σ) and the policy version. Amount, Detail and Masking do
/// not change it.
///
/// **Which frame.** The reference is the full-resolution frame (ADR-063): a 100 % render and an
/// export use the statistic of the whole frame at scale 1. A fit render uses the statistic of
/// its own fit-scale frame, consistently with its scaled radius; that is part of the fit view's
/// declared approximation. A 100 % render whose full-resolution statistic is not known yet uses
/// the fit statistic per source pixel as a labeled estimate (`FrameApproximation.maskStatistic`)
/// until ``DevelopRenderEngine/refineSharpenAnalysis(_:)`` has computed the real one.
///
/// **Not measured yet** (phase 2): the cost of the statistic at fit and at full resolution, how
/// far the fit and full-resolution statistics differ, and the cost for photos too large for a
/// whole full-resolution surface (there the estimate stays, labeled).
struct SharpenAnalysisKey: Hashable, Sendable {
    let configHash: SHA256Digest
    /// The frame the statistic was taken over, in render pixels.
    let frameWidth: Int
    let frameHeight: Int
    /// Every operation value with sharpening reset to its defaults: the operations before the
    /// sharpen stage decide its input. Batch B1-B integration with S15: the stages after sharpening
    /// that exist in this build (the post-crop vignette and grain) are reset too. They cannot
    /// change the stage's input, and keying on them would make every tick of an Effects drag miss
    /// the cache while Masking is above 0 (a whole-frame readback per tick at fit, the labeled
    /// estimate again at 100 %). Batch B1-C integration with S16 and S16b: the geometry slot
    /// (crop, straighten, turns, flip, perspective) comes after sharpening too, and the statistic
    /// is taken on the pre-geometry frame (the source frame S, which a crop never changes), so the
    /// crop and the perspective are reset as well: an Angle or Transform drag, a turn or a crop
    /// commit reuses the frame's statistic.
    ///
    /// ADR-140 (packet P3b-2): a version-2 post-crop vignette renders in the scene stage, **before** sharpening, on the output
    /// frame its crop and perspective define, so with a scene-stage node the vignette, the crop and the perspective stay in
    /// the key.
    let upstream: DevelopValues
    let radiusTenths: Int
    let policy: SharpenMaskPolicy
    /// ADR-140: the identity of the scene tap the statistic's stage input read (``SceneStageInput/identity``); nil when the
    /// values have no scene-stage node or it ran its oracle form, so a statistic taken in the oracle form is never reused
    /// for a render with the scene tap.
    let scene: String?

    init(configHash: SHA256Digest, frameWidth: Int, frameHeight: Int, values: DevelopValues, policy: SharpenMaskPolicy = .candidate,
         scene: SceneStageInput? = nil) {
        self.configHash = configHash
        self.frameWidth = frameWidth
        self.frameHeight = frameHeight
        var upstream = values
        upstream.sharpen = .defaults
        upstream.grain = .identity
        if !DevelopRenderEngine.needsSceneTap(values) {
            upstream.postCropVignette = .identity
            upstream.crop = .identity
            upstream.perspective = .identity
        }
        self.scene = DevelopRenderEngine.needsSceneTap(values) ? scene?.identity : nil
        self.upstream = upstream
        radiusTenths = values.sharpen.radiusTenths
        self.policy = policy
    }
}

/// Exact nearest-rank selection among non-negative Float32 samples in two streaming passes and
/// 512 KiB: the first pass counts by the upper 16 bits of the bit pattern (which orders
/// non-negative floats), the second by the lower 16 bits inside the bin that holds the rank.
struct FloatRankSelector {
    private var coarse = [UInt32](repeating: 0, count: 1 << 16)
    private var fine = [UInt32](repeating: 0, count: 1 << 16)
    private(set) var count = 0
    private var bin: UInt32?
    private var rankInBin = 0

    /// Negative values (the edge measure has none) and −0 count as 0; non-finite ones are left out.
    private static func bits(_ value: Float) -> UInt32? {
        guard value.isFinite else { return nil }
        return (value > 0 ? value : 0).bitPattern
    }

    /// First pass.
    mutating func count(_ values: UnsafeBufferPointer<Float>) {
        for value in values {
            guard let bits = Self.bits(value) else { continue }
            coarse[Int(bits >> 16)] += 1
            count += 1
        }
    }

    /// After the first pass: fixes the bin of the sample with this 1-based rank. False with no sample.
    mutating func select(rank: Int) -> Bool {
        guard count > 0 else { return false }
        var remaining = min(max(rank, 1), count)
        for index in 0..<coarse.count where coarse[index] > 0 {
            if remaining <= Int(coarse[index]) {
                bin = UInt32(index)
                rankInBin = remaining
                return true
            }
            remaining -= Int(coarse[index])
        }
        return false
    }

    /// Second pass (the same samples again).
    mutating func refine(_ values: UnsafeBufferPointer<Float>) {
        guard let bin else { return }
        for value in values {
            guard let bits = Self.bits(value), bits >> 16 == bin else { continue }
            fine[Int(bits & 0xFFFF)] += 1
        }
    }

    /// The selected sample, exactly.
    var result: Float? {
        guard let bin else { return nil }
        var remaining = rankInBin
        for index in 0..<fine.count where fine[index] > 0 {
            if remaining <= Int(fine[index]) { return Float(bitPattern: (bin << 16) | UInt32(index)) }
            remaining -= Int(fine[index])
        }
        return nil
    }
}

/// The engine's sharpening analysis state: a small LRU of thresholds, the queue the statistic is
/// read back on, the generation of the latest full-resolution refinement and evidence counters.
final class SharpenAnalysisStore: @unchecked Sendable {
    static let capacity = 16

    struct Counts: Sendable {
        var computed = 0
        var hits = 0
        var estimates = 0
        var lastMilliseconds = 0.0
        var lastSamples = 0
        var exports = 0
        var lastExportMilliseconds = 0.0
        var lastExportSamples = 0
    }

    private struct State {
        var entries: [SharpenAnalysisKey: (threshold: SharpenMaskThreshold, lastUse: UInt64)] = [:]
        var tick: UInt64 = 0
        var refineGeneration: UInt64 = 0
        var counts = Counts()
    }

    /// Readbacks and selection (one at a time; never the main actor, never the heavy lane).
    let queue = DispatchQueue(label: "app.truongroom.imaging.sharpenAnalysis", qos: .userInitiated)
    private let state = Protected(State())

    func lookup(_ key: SharpenAnalysisKey) -> SharpenMaskThreshold? {
        state.withLock { state in
            guard var entry = state.entries[key] else { return nil }
            state.tick += 1
            state.counts.hits += 1
            entry.lastUse = state.tick
            state.entries[key] = entry
            return entry.threshold
        }
    }

    func insert(_ threshold: SharpenMaskThreshold, for key: SharpenAnalysisKey, milliseconds: Double) {
        state.withLock { state in
            state.tick += 1
            state.counts.computed += 1
            state.counts.lastMilliseconds = milliseconds
            state.counts.lastSamples = threshold.samples
            state.entries[key] = (threshold, state.tick)
            while state.entries.count > Self.capacity, let oldest = state.entries.min(by: { $0.value.lastUse < $1.value.lastUse }) {
                state.entries[oldest.key] = nil
            }
        }
    }

    func noteEstimate() {
        state.withLock { $0.counts.estimates += 1 }
    }

    func noteExport(milliseconds: Double, samples: Int) {
        state.withLock { state in
            state.counts.exports += 1
            state.counts.lastExportMilliseconds = milliseconds
            state.counts.lastExportSamples = samples
        }
    }

    /// A new refinement starts: any older one stops at its next band.
    func beginRefine() -> UInt64 {
        state.withLock { state in
            state.refineGeneration &+= 1
            return state.refineGeneration
        }
    }

    func isCurrentRefine(_ generation: UInt64) -> Bool {
        state.withLock { $0.refineGeneration == generation }
    }

    func removeAll() {
        state.withLock { state in
            state.entries = [:]
            state.refineGeneration &+= 1
        }
    }

    var counts: Counts { state.withLock { $0.counts } }
    var entryCount: Int { state.withLock { $0.entries.count } }
}

enum SharpenAnalysis {
    /// Frames up to this many samples are read back once and kept for the second pass; larger
    /// ones are rendered twice in bands, so memory stays bounded (a 512-row band of a 7,000 px
    /// frame is 14 MB).
    static let inMemorySamples = 6_000_000
    static let bandRows = 512

    /// `θ_f` of an edge-measure image (gray, extent `extent`): the policy's nearest-rank
    /// percentile over the frame's interior, read back as float32 in bands. Blocking.
    static func measure(
        edge: CIImage, extent: CGRect, policy: SharpenMaskPolicy, context: CIContext, gate: InFlightGate,
        inMemorySamples: Int = SharpenAnalysis.inMemorySamples, isCancelled: () -> Bool = { false }
    ) throws -> (value: Double, samples: Int) {
        try measure(edgeForBand: { _ in edge }, extent: extent, policy: policy, context: context, gate: gate,
                    inMemorySamples: inMemorySamples, isCancelled: isCancelled)
    }

    /// ADR-102: the same statistic when the edge measure is built per band (the tiled export path
    /// builds it on the provider window that holds each band's region of interest). `edgeForBand`
    /// gets the band's rectangle (Core Image coordinates) and returns an image whose pixels in that
    /// rectangle are the edge measure; it is called outside the in-flight gate.
    /// `maximumColumns` splits each band into column pieces of at most that width (a source wider
    /// than one texture); the pieces are rendered into the same band buffer, so the samples and
    /// their order are the band's.
    static func measure(
        edgeForBand: (CGRect) throws -> CIImage, extent: CGRect, policy: SharpenMaskPolicy, context: CIContext, gate: InFlightGate,
        inMemorySamples: Int = SharpenAnalysis.inMemorySamples, maximumColumns: Int = .max, isCancelled: () -> Bool = { false }
    ) throws -> (value: Double, samples: Int) {
        let width = Int(extent.width.rounded(.down))
        let height = Int(extent.height.rounded(.down))
        guard width > 0, height > 0 else { return (0, 0) }
        let region = policy.interior(width: width, height: height)
        let columns = region.columns.count
        // Core Image rows run bottom-up: top-down rows [r0, r1) are y in [height − r1, height − r0).
        let interior = CGRect(x: extent.minX + CGFloat(region.columns.lowerBound), y: extent.minY + CGFloat(height - region.rows.upperBound),
                              width: CGFloat(columns), height: CGFloat(region.rows.count))
        let total = columns * region.rows.count
        let keep = total <= inMemorySamples
        var selector = FloatRankSelector()
        var kept: [Float] = []
        if keep { kept.reserveCapacity(total) }
        var band = [Float](repeating: 0, count: columns * min(bandRows, region.rows.count))

        func forEachBand(_ body: (UnsafeBufferPointer<Float>) -> Void) throws {
            var first = 0
            while first < region.rows.count {
                if isCancelled() { throw PhotoErrorBridge.cancelled() }
                let rows = min(bandRows, region.rows.count - first)
                let piece = max(1, min(columns, maximumColumns))
                var column = 0
                while column < columns {
                    let pieceColumns = min(piece, columns - column)
                    let rect = CGRect(x: interior.minX + CGFloat(column), y: interior.minY + CGFloat(first), width: CGFloat(pieceColumns),
                                      height: CGFloat(rows))
                    let edge = try edgeForBand(rect)
                    gate.acquireBlocking()
                    band.withUnsafeMutableBytes { raw in
                        context.render(edge, toBitmap: raw.baseAddress! + column * MemoryLayout<Float>.size,
                                       rowBytes: columns * MemoryLayout<Float>.size, bounds: rect, format: .Rf, colorSpace: nil)
                    }
                    gate.release()
                    column += pieceColumns
                }
                band.withUnsafeBufferPointer { buffer in
                    body(UnsafeBufferPointer(rebasing: buffer[0..<(columns * rows)]))
                }
                first += rows
            }
        }

        try forEachBand { samples in
            selector.count(samples)
            if keep { kept.append(contentsOf: samples) }
        }
        guard selector.select(rank: policy.rank(count: selector.count)) else { return (0, 0) }
        if keep {
            kept.withUnsafeBufferPointer { selector.refine($0) }
        } else {
            try forEachBand { selector.refine($0) }
        }
        return (Double(selector.result ?? 0), selector.count)
    }
}

/// The outcome of resolving the local-filter context of one render.
struct ResolvedLocalContext: Sendable {
    let context: LocalFilterContext
    /// The mask threshold is the fit-scale estimate (a 100 % frame before its refinement).
    let estimated: Bool
}

extension DevelopRenderEngine {
    /// The local-filter frame of a materialized surface.
    static func localFrame(_ lease: SurfaceLease) -> LocalFilterFrame {
        LocalFilterFrame(surface: lease.descriptor, fullWidth: lease.fullWidth, fullHeight: lease.fullHeight)
    }

    private static func analysisKey(_ lease: SurfaceLease, values: DevelopValues, scene: SceneStageInput?) -> SharpenAnalysisKey {
        SharpenAnalysisKey(configHash: lease.descriptor.sourceConfigHash, frameWidth: lease.descriptor.width,
                           frameHeight: lease.descriptor.height, values: values, scene: scene)
    }

    /// The edge-measure image of the sharpen stage's input for these values on `image`. S14: the
    /// stage input includes Clarity and Texture, so Clarity's coefficients come along.
    /// ADR-130: the stage input includes Dehaze too, so its analysis fields come along.
    /// ADR-140: `scene` is X₀ registered with `image` (the scene stage precedes sharpening; nil: its oracle form).
    /// ADR-144: the stage input includes basicTone v2's T10 Whites, so its anchor (`whitesAnchor`) comes along.
    private func sharpenEdge(values: DevelopValues, image: CIImage, frame: LocalFilterFrame, clarity: ClarityCoefficients? = nil,
                             dehaze: DehazeAnalysis? = nil, whitesAnchor: WhitesAnchor? = nil, scene: SceneStageInput? = nil) throws -> CIImage {
        let local = LocalFilterContext(frame: frame, clarity: clarity, dehaze: dehaze, whitesAnchor: whitesAnchor)
        let stage = try DevelopGraph.apply(values, to: image, execution: configuration.exposureExecution, kernels: kernels,
                                           local: local, before: .sharpen,
                                           looks: cameraLooks, scene: scene)
        return try DevelopGraph.sharpenEdgeMeasure(stage, values: values.sharpen, frame: frame, kernels: kernels)
    }

    /// `θ_f` of one whole surface for these values (the frame's own statistic): found in the
    /// analysis cache, else read back on the analysis queue and cached.
    /// ADR-140: `scene` is X₀ paired with `lease` (``cachedSceneInput(_:pairedWith:)``; nil: the oracle form), part of the key.
    /// ADR-144: `whitesAnchor` is the anchor of `values` (resolved for the decode of `lease`; the key's values and decode fix it).
    func frameThreshold(values: DevelopValues, lease: SurfaceLease, clarity: ClarityCoefficients? = nil, dehaze: DehazeAnalysis? = nil,
                        whitesAnchor: WhitesAnchor? = nil, scene: SceneStageInput? = nil,
                        isCancelled: @escaping @Sendable () -> Bool = { false }) async throws -> SharpenMaskThreshold {
        let key = Self.analysisKey(lease, values: values, scene: scene)
        if let cached = sharpenAnalysis.lookup(key) { return cached }
        let frame = Self.localFrame(lease)
        let edge = try sharpenEdge(values: values, image: context.topDownImage(lease.texture), frame: frame, clarity: clarity, dehaze: dehaze,
                                   whitesAnchor: whitesAnchor, scene: scene)
        let extent = frame.extent
        let graphContext = context.graphContext
        let gate = context.gate
        let store = sharpenAnalysis
        let started = MetalRenderContext.now()
        let measured: (value: Double, samples: Int) = try await withCheckedThrowingContinuation { continuation in
            store.queue.async {
                let interval = Self.renderSignposts.beginInterval("sharpenThreshold")
                defer { Self.renderSignposts.endInterval("sharpenThreshold", interval) }
                do {
                    let result = try SharpenAnalysis.measure(edge: edge, extent: extent, policy: key.policy, context: graphContext, gate: gate,
                                                             isCancelled: isCancelled)
                    _ = lease // the surface outlives the readback
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        let threshold = SharpenMaskThreshold(value: measured.value, reference: .frame, policyVersion: key.policy.version,
                                             samples: measured.samples)
        store.insert(threshold, for: key, milliseconds: (MetalRenderContext.now() - started) * 1000)
        return threshold
    }

    /// The local-filter context of a render of `values` on one whole surface (the fit surface, a
    /// drag preview, a background preview): its frame and, when Masking needs it, its own statistic.
    ///
    /// S14: with Clarity not 0, the surface's own clarity coefficients, or `provided` when the caller
    /// already resolved them (computed first, so the sharpening statistic sees the same stage input
    /// as the render).
    /// ADR-130: likewise Dehaze's analysis fields (`dehaze provided`), else the surface's own.
    ///
    /// ADR-140: `scene` is X₀ paired with `lease` (nil: a scene-stage node's oracle form), which the statistic's stage input reads.
    /// ADR-144: likewise the Whites anchor of basicTone v2 (`whitesAnchor provided`), else the surface's own analysis.
    func frameContext(values: DevelopValues, lease: SurfaceLease, view: SharpenDiagnosticView? = nil,
                      clarity provided: ClarityCoefficients?? = nil, dehaze providedDehaze: DehazeAnalysis?? = nil,
                      whitesAnchor providedAnchor: WhitesAnchor?? = nil,
                      scene: SceneStageInput? = nil) async throws -> LocalFilterContext {
        let frame = Self.localFrame(lease)
        let clarity: ClarityCoefficients?
        if let provided {
            clarity = provided
        } else {
            clarity = try await clarityIfNeeded(values, lease: lease)
        }
        let dehaze: DehazeAnalysis?
        if let providedDehaze {
            dehaze = providedDehaze
        } else {
            dehaze = try await dehazeIfNeeded(values, lease: lease)
        }
        let whitesAnchor: WhitesAnchor?
        if let providedAnchor {
            whitesAnchor = providedAnchor
        } else {
            whitesAnchor = try await whitesAnchorIfNeeded(values, lease: lease)
        }
        guard SharpenOperator.needsThreshold(values.sharpen, view: view) else {
            return LocalFilterContext(frame: frame, clarity: clarity, dehaze: dehaze, whitesAnchor: whitesAnchor)
        }
        return LocalFilterContext(frame: frame, sharpenThreshold: try await frameThreshold(values: values, lease: lease, clarity: clarity, dehaze: dehaze,
                                                                                           whitesAnchor: whitesAnchor, scene: scene),
                                  clarity: clarity, dehaze: dehaze, whitesAnchor: whitesAnchor)
    }

    /// The same without computing anything: nil when a needed threshold is not in the cache
    /// (a caller that cannot wait then does not render: never a render without the mask).
    /// ADR-140: `scene` as in ``frameContext(values:lease:view:clarity:dehaze:scene:)`` (the threshold's key carries it).
    func cachedFrameContext(values: DevelopValues, lease: SurfaceLease, scene: SceneStageInput? = nil) -> LocalFilterContext? {
        let frame = Self.localFrame(lease)
        // S14: Clarity's coefficients too, from the store only.
        guard let clarity = cachedClarity(values, lease: lease) else { return nil }
        // ADR-130: Dehaze's fields too, from the store only.
        guard let dehaze = cachedDehaze(values, lease: lease) else { return nil }
        // ADR-144: the Whites anchor's blocks too, from the store only.
        guard let whitesAnchor = cachedWhitesAnchor(values, lease: lease) else { return nil }
        guard SharpenOperator.needsThreshold(values.sharpen, view: nil) else {
            return LocalFilterContext(frame: frame, clarity: clarity, dehaze: dehaze, whitesAnchor: whitesAnchor)
        }
        guard let threshold = sharpenAnalysis.lookup(Self.analysisKey(lease, values: values, scene: scene)) else { return nil }
        return LocalFilterContext(frame: frame, sharpenThreshold: threshold, clarity: clarity, dehaze: dehaze, whitesAnchor: whitesAnchor)
    }

    /// The key of the full-resolution frame's statistic for a 100 % input.
    private static func fullFrameKey(_ lease: SurfaceLease, values: DevelopValues, scene: SceneStageInput?) -> SharpenAnalysisKey {
        SharpenAnalysisKey(configHash: lease.descriptor.sourceConfigHash, frameWidth: lease.fullWidth, frameHeight: lease.fullHeight,
                           values: values, scene: scene)
    }

    /// ADR-140 (packet P3b-2): the scene tap the mask statistic of a render on `input` reads: the render's own X₀ (P3b-1's
    /// ``sceneInput(for:input:)``, which the render then reuses: the fit X₀ is materialized once, a 100 % input's is its
    /// surface's), nil when the values have no scene-stage node or no statistic is needed, or for a drag preview (oracle).
    func thresholdScene(_ request: RenderRequest, input: Input, view: SharpenDiagnosticView?) async throws -> SceneStageInput? {
        guard Self.needsSceneTap(request.values), SharpenOperator.needsThreshold(request.values.sharpen, view: view) else { return nil }
        return try await sceneInput(for: request, input: input).input
    }

    /// The local-filter context of one render request on its input surface.
    /// - Fit and drag-preview inputs: the frame's own statistic (``frameContext(values:lease:view:)``).
    /// - A 100 % input: the full-resolution frame's statistic when the analysis has it; else the
    ///   fit frame's statistic per source pixel, as a declared estimate (`estimated`), which
    ///   ``refineSharpenAnalysis(_:)`` replaces.
    func localContext(for request: RenderRequest, input: Input) async throws -> ResolvedLocalContext {
        let view = request.diagnostic.sharpenView
        guard input.isFull else {
            // S14: Clarity's coefficients per input kind (a drag preview reuses the source's latest).
            let clarity = try await inputClarity(request, input: input)
            // ADR-130: Dehaze's fields per input kind, as Clarity's.
            let dehaze = try await inputDehaze(request, input: input)
            // ADR-144: the Whites anchor per input kind, as Clarity's.
            let whitesAnchor = try await inputWhitesAnchor(request, input: input)
            // ADR-140: the statistic reads the same X₀ as the render.
            let scene = try await thresholdScene(request, input: input, view: view)
            return ResolvedLocalContext(context: try await frameContext(values: request.values, lease: input.lease, view: view, clarity: clarity,
                                                                        dehaze: dehaze, whitesAnchor: whitesAnchor, scene: scene),
                                        estimated: false)
        }
        let frame = Self.localFrame(input.lease)
        // S14: a 100 % frame's Clarity reads the fit surface's coefficients (one analysis per decode).
        let clarity = try await fitClarityIfNeeded(request)
        // ADR-130: and Dehaze the fit surface's fields (one analysis per slot input).
        let dehaze = try await fitDehazeIfNeeded(request)
        // ADR-144: and the Whites anchor the fit surface's analysis (one anchor per decode and values).
        let whitesAnchor = try await fitWhitesAnchorIfNeeded(request)
        guard SharpenOperator.needsThreshold(request.values.sharpen, view: view) else {
            return ResolvedLocalContext(context: LocalFilterContext(frame: frame, clarity: clarity, dehaze: dehaze, whitesAnchor: whitesAnchor),
                                        estimated: false)
        }
        // ADR-140: the full frame's statistic is keyed by the 100 % surface's own X₀.
        let fullScene = try await thresholdScene(request, input: input, view: view)
        if let exact = sharpenAnalysis.lookup(Self.fullFrameKey(input.lease, values: request.values, scene: fullScene)) {
            return ResolvedLocalContext(context: LocalFilterContext(frame: frame, sharpenThreshold: exact, clarity: clarity, dehaze: dehaze,
                                                                    whitesAnchor: whitesAnchor),
                                        estimated: false)
        }
        guard let fit = fitCache.lookup(fitKey(request.source, overrides: request.values.providerOverrides)) else {
            throw PhotoError(.resourceUnavailable, retryability: .transient, safeDiagnostic: "the fit surface is not materialized")
        }
        // ADR-140: the fit frame's statistic reads the fit X₀ (cached with the fit surface; never decoded here).
        let fitScene = Self.needsSceneTap(request.values) ? cachedSceneInput(request.source, pairedWith: fit.lease) : nil
        let fitThreshold = try await frameThreshold(values: request.values, lease: fit.lease, clarity: clarity, dehaze: dehaze,
                                                    whitesAnchor: whitesAnchor, scene: fitScene)
        // g is J per render pixel: the fit frame's statistic per source pixel is θ_fit · s_fit.
        let estimate = SharpenMaskThreshold(value: fitThreshold.value * Self.localFrame(fit.lease).scale, reference: .fitEstimate,
                                            policyVersion: fitThreshold.policyVersion)
        sharpenAnalysis.noteEstimate()
        return ResolvedLocalContext(context: LocalFilterContext(frame: frame, sharpenThreshold: estimate, clarity: clarity, dehaze: dehaze,
                                                                whitesAnchor: whitesAnchor),
                                    estimated: true)
    }

    /// Computes the full-resolution frame's mask statistic for a 100 % request whose frame used
    /// the fit estimate. True when the statistic is now in the analysis cache (the caller then
    /// renders again and gets the exact frame); false when it cannot be computed here: the
    /// request needs none, the full-resolution surface is gone or is only a region of the frame
    /// (photos too large for a whole surface: the estimate stays, labeled), or a newer refinement
    /// or a release replaced this one.
    ///
    /// It waits (at most 30 s, in 100 ms steps) until every band of the whole frame is
    /// materialized, then reads the edge measure back in bands on the analysis queue. It never
    /// decodes and never occupies the render slot, so drags stay responsive meanwhile.
    public func refineSharpenAnalysis(_ request: RenderRequest) async -> Bool {
        guard request.quality == .full, SharpenOperator.needsThreshold(request.values.sharpen, view: request.diagnostic.sharpenView)
        else { return false }
        let store = sharpenAnalysis
        let generation = store.beginRefine()
        for _ in 0..<300 {
            guard store.isCurrentRefine(generation), !Task.isCancelled else { return false }
            guard let input = try? self.input(for: request), input.isFull, let status = fullResolutionStatus() else { return false }
            let lease = input.lease
            // ADR-140: the 100 % surface's own X₀ (nil without a scene-stage node).
            let scene = Self.needsSceneTap(request.values) ? cachedSceneInput(request.source, pairedWith: lease) : nil
            let key = Self.fullFrameKey(lease, values: request.values, scene: scene)
            if store.lookup(key) != nil { return true }
            let whole = status.region == PixelRect(x: 0, y: 0, width: lease.fullWidth, height: lease.fullHeight)
                && lease.descriptor.width == lease.fullWidth && lease.descriptor.height == lease.fullHeight
            guard whole else { return false }
            if status.bandsDone >= status.bandsTotal {
                let cancelled: @Sendable () -> Bool = { !store.isCurrentRefine(generation) }
                // S14: the stage input includes Clarity, whose coefficients are the fit surface's
                // (nil when Clarity is 0; a failure to get them ends the refinement).
                let clarity: ClarityCoefficients?
                let dehaze: DehazeAnalysis?
                let whitesAnchor: WhitesAnchor?
                do {
                    clarity = try await fitClarityIfNeeded(request)
                    dehaze = try await fitDehazeIfNeeded(request)
                    whitesAnchor = try await fitWhitesAnchorIfNeeded(request)
                } catch {
                    return false
                }
                guard let threshold = try? await frameThreshold(values: request.values, lease: lease, clarity: clarity, dehaze: dehaze,
                                                                whitesAnchor: whitesAnchor, scene: scene, isCancelled: cancelled)
                else { return false }
                return store.isCurrentRefine(generation) && threshold.reference == .frame
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    /// The local-filter context of an export (scale 1, the whole frame): when Masking needs it,
    /// the statistic of the full-resolution frame, read back in bands through the export graph
    /// context before the first output band. Blocking; heavy lane only. Never an estimate.
    ///
    /// S14: `clarity` is the export's Clarity coefficients (``exportClarity(values:source:inspection:isCancelled:)``),
    /// nil when Clarity is 0; the context carries them to the graph and to the sharpening statistic.
    /// ADR-130: `dehaze` is the export's Dehaze fields (``exportDehaze(values:source:inspection:isCancelled:)``), nil when 0.
    /// ADR-140: `scene` is the export's X₀ registered with `image` (nil: a scene-stage node's oracle form).
    /// ADR-144: `whitesAnchor` is the export's Whites anchor (``exportWhitesAnchor(values:source:inspection:isCancelled:)``: the fit
    /// surface's analysis, as Develop's), nil without a version-2 Whites value.
    func exportLocalContext(values: DevelopValues, image: CIImage, clarity: ClarityCoefficients? = nil, dehaze: DehazeAnalysis? = nil,
                            whitesAnchor: WhitesAnchor? = nil, scene: SceneStageInput? = nil,
                            isCancelled: @Sendable () -> Bool) throws -> LocalFilterContext {
        let frame = LocalFilterFrame(scale: 1, extent: image.extent)
        guard SharpenOperator.needsThreshold(values.sharpen, view: nil) else {
            return LocalFilterContext(frame: frame, clarity: clarity, dehaze: dehaze, whitesAnchor: whitesAnchor)
        }
        let started = MetalRenderContext.now()
        let edge = try sharpenEdge(values: values, image: image, frame: frame, clarity: clarity, dehaze: dehaze, whitesAnchor: whitesAnchor,
                                   scene: scene)
        let policy = SharpenMaskPolicy.candidate
        let measured = try SharpenAnalysis.measure(edge: edge, extent: frame.extent, policy: policy, context: context.exportGraphContext,
                                                   gate: context.gate, isCancelled: isCancelled)
        sharpenAnalysis.noteExport(milliseconds: (MetalRenderContext.now() - started) * 1000, samples: measured.samples)
        return LocalFilterContext(frame: frame, sharpenThreshold: SharpenMaskThreshold(
            value: measured.value, reference: .frame, policyVersion: policy.version, samples: measured.samples
        ), clarity: clarity, dehaze: dehaze, whitesAnchor: whitesAnchor)
    }
}
