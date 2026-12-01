import Foundation
import Metal
import PhotoDomain

/// Heavy-lane priority (S04 brief section 4.3): active fit, then active full-resolution
/// bands, then one export item (S06; S07 ranks `userJob.export` there), then prefetch, then
/// one background preview-build item (S07, ADR-044: the lowest). A running native call is
/// never preempted. S07's ``JobClass`` carries the same order (``JobClass/heavyRank``);
/// `MemoryPressureLevel` moved to `Scheduling/SchedulingTypes.swift` (S07 brief 2.3).
public enum DecodePriority: Int, Sendable, Hashable, Comparable {
    case activeFit = 0
    case activeFull = 1
    case export = 2
    case prefetch = 3
    /// S07: `bulk.previewBuild`, after every other class.
    case previewBuild = 4

    public static func < (lhs: DecodePriority, rhs: DecodePriority) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Where a frame's pixels lie on the canvas.
public enum FramePlacement: Sendable, Hashable {
    /// Fit: the whole oriented image scaled to fit the canvas, centered.
    case centered
    /// 100%: exactly this oriented full-resolution region, one source pixel per device pixel.
    case region(PixelRect)
}

/// One render of the active photo's recipe (document 20 `render`; never commits edits).
public struct RenderRequest: Sendable, Hashable {
    public let requestID: UUID
    public let variantID: VariantID
    public let generation: Int64
    /// Issue order: the coordinator never lets an older request replace a newer one.
    public let sequence: UInt64
    public let source: RawSourceHandle
    /// The operation values to render (G3: the one carrier; an operation at identity has no
    /// node). The frame's identity is `recipeHash`, never these values.
    public let values: DevelopValues
    public let recipeHash: SHA256Digest
    /// `.fit` (from the fit surface) or `.full` (from the full-resolution surface).
    public let quality: RenderQuality
    public let view: ViewTransform
    /// For 100%: the requested region (visible plus margin) in oriented full-resolution pixels.
    public let region: PixelRect?
    public let diagnostic: DiagnosticKind
    /// S09: draw the persistent clipping indicators (`J`) on the frame. Ignored while a
    /// diagnostic is active (the Option map takes precedence). Display state only.
    public let clipIndicators: Bool
    public let display: DisplaySpace
    /// The input event's timestamp (seconds since boot, `NSEvent.timestamp`) for the
    /// input-to-frame ledgers; nil for renders no input caused.
    public let inputTimestamp: TimeInterval?
    /// S08: `.providerDrag` while a gesture on a provider-stage control (Temperature, Tint) is
    /// live: the renderer may then answer with the drag preview (``ProviderDragStrategy``).
    public let interaction: RenderInteraction
    /// S20d: the pane the frame is for (`.before` only for Develop's Before pane). Echoed in the
    /// frame's identity, so the presenter never shows a Before frame as After (or the reverse).
    public let role: FrameRole
    /// S20d: one before/after comparison session (nil outside before/after): the Before and After
    /// requests of one session share it. Ledger and evidence only; not part of the identity.
    public let pairID: UUID?

    public init(
        requestID: UUID = UUID(), variantID: VariantID, generation: Int64, sequence: UInt64 = 0, source: RawSourceHandle,
        values: DevelopValues,
        recipeHash: SHA256Digest, quality: RenderQuality, view: ViewTransform, region: PixelRect?, diagnostic: DiagnosticKind,
        clipIndicators: Bool = false, display: DisplaySpace, inputTimestamp: TimeInterval?,
        interaction: RenderInteraction = .settled, role: FrameRole = .after, pairID: UUID? = nil
    ) {
        self.requestID = requestID
        self.variantID = variantID
        self.generation = generation
        self.sequence = sequence
        self.source = source
        self.values = values
        self.recipeHash = recipeHash
        self.quality = quality
        self.view = view
        self.region = region
        self.diagnostic = diagnostic
        self.clipIndicators = clipIndicators && !diagnostic.isActive
        self.display = display
        self.inputTimestamp = inputTimestamp
        self.interaction = interaction
        self.role = role
        self.pairID = pairID
    }

    public var presentation: PresentationState {
        PresentationState(variantID: variantID, generation: generation, recipeHash: recipeHash, diagnostic: diagnostic,
                          displaySpaceID: display.identifier, clipIndicators: clipIndicators, role: role)
    }
}

/// A placeholder frame (embedded camera preview or a disk-cached rendered preview).
public struct PlaceholderRequest: Sendable, Hashable {
    public let variantID: VariantID
    public let generation: Int64
    public let url: URL
    public let orientation: ExifOrientation
    /// The oriented image size the placeholder stands for (metadata-declared, C-6), so a
    /// 100% placeholder lines up with the later full-resolution frame.
    public let imageWidth: Int
    public let imageHeight: Int
    public let sourceHash: SHA256Digest?
    /// The head revision's recipe hash: a cached preview is used only for exactly it (EV 0).
    public let headRecipeHash: SHA256Digest
    public let catalogID: CatalogID?
    public let view: ViewTransform
    public let diagnostic: DiagnosticKind
    public let display: DisplaySpace
    public let inputTimestamp: TimeInterval?
    /// S20d: the pane the placeholder is for (echoed in its identity).
    public let role: FrameRole

    public init(
        variantID: VariantID, generation: Int64, url: URL, orientation: ExifOrientation, imageWidth: Int, imageHeight: Int,
        sourceHash: SHA256Digest?, headRecipeHash: SHA256Digest, catalogID: CatalogID?, view: ViewTransform,
        diagnostic: DiagnosticKind, display: DisplaySpace, inputTimestamp: TimeInterval?, role: FrameRole = .after
    ) {
        self.variantID = variantID
        self.generation = generation
        self.url = url
        self.orientation = orientation
        self.imageWidth = max(1, imageWidth)
        self.imageHeight = max(1, imageHeight)
        self.sourceHash = sourceHash
        self.headRecipeHash = headRecipeHash
        self.catalogID = catalogID
        self.view = view
        self.diagnostic = diagnostic
        self.display = display
        self.inputTimestamp = inputTimestamp
        self.role = role
    }
}

/// A presentable frame: a top-down RGBA16Float texture in the display color space.
///
/// `@unchecked Sendable`: the texture is written once by the renderer, whose command
/// buffer has completed before the frame is handed out, and is only read afterwards (blit
/// to the drawable). The object recycles its texture into the renderer's pool when the
/// last reference goes away; the canvas keeps a reference inside every draw command
/// buffer's completion handler, so storage is never reused while the GPU still reads it.
public final class PresentationFrame: @unchecked Sendable {
    public let identity: FrameIdentity
    public let requestID: UUID
    public let texture: any MTLTexture
    public let placement: FramePlacement
    /// The oriented full-resolution image size.
    public let imageWidth: Int
    public let imageHeight: Int
    /// Device pixels per oriented full-resolution pixel of this frame.
    public let displayScale: Double
    public let inputTimestamp: TimeInterval?
    /// Seconds since boot when the GPU finished rendering it.
    public let completedTimestamp: TimeInterval
    public let renderMilliseconds: Double
    /// A declared interaction approximation, e.g. "upsampled fit while 100% updates" or
    /// "banded 100% (seams measured)"; nil when the frame is the accurate render.
    public let approximation: String?
    /// S09b (ADR-063 item 1): which source produced a fit-view frame — the fast fit-scale render,
    /// or a refinement after the edit settled (`fit2x`, `full`). It is a fact about the frame,
    /// recorded in the ledger; it is not part of the presentation identity (a refined frame
    /// replaces the fast frame of the same identity). `fast` for 100 % frames and placeholders.
    public let tier: RenderTier
    private let recycle: (@Sendable (any MTLTexture) -> Void)?

    public init(
        identity: FrameIdentity, requestID: UUID, texture: any MTLTexture, placement: FramePlacement, imageWidth: Int,
        imageHeight: Int, displayScale: Double, inputTimestamp: TimeInterval?, completedTimestamp: TimeInterval,
        renderMilliseconds: Double, approximation: String?, tier: RenderTier = .fast, recycle: (@Sendable (any MTLTexture) -> Void)?
    ) {
        self.identity = identity
        self.requestID = requestID
        self.texture = texture
        self.placement = placement
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.displayScale = displayScale
        self.inputTimestamp = inputTimestamp
        self.completedTimestamp = completedTimestamp
        self.renderMilliseconds = renderMilliseconds
        self.approximation = approximation
        self.tier = tier
        self.recycle = recycle
    }

    deinit {
        recycle?(texture)
    }
}

/// What one refinement of the fit view produced (S09b): the refined frame, or nil when no finer
/// tier was admitted and the fast frame stays on screen with its label; and what was tried.
public struct FitRefineOutcome: Sendable {
    public let frame: PresentationFrame?
    public let report: FitRefineReport

    public init(frame: PresentationFrame?, report: FitRefineReport) {
        self.frame = frame
        self.report = report
    }
}

/// Full-resolution materialization progress for the active photo.
public struct FullResolutionStatus: Sendable, Hashable {
    /// The region being materialized (the whole image when admitted, else visible ± margin).
    public let region: PixelRect
    public let bandsDone: Int
    public let bandsTotal: Int
    /// Every band intersecting the requested visible region is materialized.
    public let visibleReady: Bool
    /// Seconds from request to visible bands ready.
    public let visibleSeconds: Double?

    public init(region: PixelRect, bandsDone: Int, bandsTotal: Int, visibleReady: Bool, visibleSeconds: Double?) {
        self.region = region
        self.bandsDone = bandsDone
        self.bandsTotal = bandsTotal
        self.visibleReady = visibleReady
        self.visibleSeconds = visibleSeconds
    }
}

/// 5×5-mean samples of a settled frame at fixed normalized source points (uitest ledgers
/// only; brief section 6). `working` is linear Rec.2020 after the graph (every operation of the
/// request's values; never the diagnostic map or the `J` overlay); `presentation` is the display-encoded
/// value read back from the frame texture.
public struct FrameSample: Sendable, Hashable, Encodable {
    public let u: Double
    public let v: Double
    /// Center pixel in the working (fit or full) surface.
    public let workingX: Int
    public let workingY: Int
    public let working: [Float]
    /// Center pixel in the frame texture, when inside it.
    public let presentationX: Int?
    public let presentationY: Int?
    public let presentation: [Float]?

    public init(u: Double, v: Double, workingX: Int, workingY: Int, working: [Float], presentationX: Int?, presentationY: Int?, presentation: [Float]?) {
        self.u = u
        self.v = v
        self.workingX = workingX
        self.workingY = workingY
        self.working = working
        self.presentationX = presentationX
        self.presentationY = presentationY
        self.presentation = presentation
    }
}

public struct FrameSamples: Sendable, Hashable, Encodable {
    /// "fit" or "full"; the working surface's size and scale (full pixels per surface pixel).
    public let surface: String
    public let surfaceWidth: Int
    public let surfaceHeight: Int
    public let surfaceScale: Double
    public let decoderVersion: String?
    /// The frame's display scale (frame pixels per full-resolution pixel), so an oracle can
    /// place its own rendering with the same geometry rather than estimating it.
    public let displayScale: Double?
    public let points: [FrameSample]
    /// Whole-image frames only: 16×16 RGB block means of the presented frame (row-major
    /// from the top-left), so an oracle can check the whole frame's geometry, not 9 points.
    public let presentationGrid: [[Float]]?

    public init(surface: String, surfaceWidth: Int, surfaceHeight: Int, surfaceScale: Double, decoderVersion: String?,
                displayScale: Double? = nil, points: [FrameSample], presentationGrid: [[Float]]? = nil) {
        self.surface = surface
        self.surfaceWidth = surfaceWidth
        self.surfaceHeight = surfaceHeight
        self.surfaceScale = surfaceScale
        self.decoderVersion = decoderVersion
        self.displayScale = displayScale
        self.points = points
        self.presentationGrid = presentationGrid
    }
}

/// S10: the input of one graph stage at one point of the image (the Targeted Adjustment Tool's
/// sample, S10–S15 operator sheet 1.5): the 5×5 mean of the working surface (fit or full, as the
/// request's frame), rendered for exactly that region of the request's values with only the
/// nodes before the stage, never a full re-render. The Oklab facts are the pinned Oklab of the
/// mean (`hue` in degrees, [0, 360); `bandWeights` red … magenta, at most two non-zero).
public struct StageSample: Sendable, Hashable {
    public let point: NormalizedPoint
    /// "fit" or "full".
    public let surface: String
    public let workingX: Int
    public let workingY: Int
    /// Extended linear Rec.2020.
    public let rgb: [Double]
    /// (L, a, b).
    public let oklab: [Double]
    public let hue: Double
    public let chroma: Double
    public let bandWeights: [Double]

    public init(point: NormalizedPoint, surface: String, workingX: Int, workingY: Int, rgb: [Double], oklab: [Double], hue: Double,
                chroma: Double, bandWeights: [Double]) {
        self.point = point
        self.surface = surface
        self.workingX = workingX
        self.workingY = workingY
        self.rgb = rgb
        self.oklab = oklab
        self.hue = hue
        self.chroma = chroma
        self.bandWeights = bandWeights
    }
}

/// Counters for evidence (RU-8) and the memory bounds.
public struct RenderStatistics: Sendable, Hashable, Encodable {
    public var fitCacheBytes: Int = 0
    public var fitCacheEntries: Int = 0
    public var fitCacheLimitBytes: Int = 0
    public var pinnedEntries: Int = 0
    public var fullSurfaceBytes: Int = 0
    public var presentationPoolTextures: Int = 0
    public var diskCacheBytes: Int64 = 0
    public var diskCacheQuotaBytes: Int64 = 0
    public var fitDecodes: Int = 0
    public var prefetchDecodes: Int = 0
    public var fullBandsRendered: Int = 0
    public var evictions: Int = 0
    public var droppedDiskWrites: Int = 0
    public var lastBandCancelSeconds: Double?
    public var peakInFlightCommandBuffers: Int = 0
    /// Pre-decode admission (S04 review): evictions before a decode, declined prefetches,
    /// refused decodes and the footprint measured after the last admission eviction.
    public var admissionEvictions: Int = 0
    public var admissionDeclinedPrefetches: Int = 0
    public var admissionRefusals: Int = 0
    public var lastAdmissionFootprintBytes: Int = 0
    /// ADR-091: active decodes that waited for memory on the heavy lane, and how each wait ended
    /// (admitted, cancelled by a newer open or edit, or failed after the bound), with the last and
    /// longest wait in seconds.
    public var admissionWaits: Int = 0
    public var admissionWaitsAdmitted: Int = 0
    public var admissionWaitsCancelled: Int = 0
    public var admissionWaitTimeouts: Int = 0
    public var lastAdmissionWaitSeconds: Double = 0
    public var maxAdmissionWaitSeconds: Double = 0
    /// S07 metrics: command buffers in flight now, writes pending/awaited on the preview-cache
    /// writer, and heavy-lane jobs waiting.
    public var inFlightCommandBuffers: Int = 0
    public var diskPendingWrites: Int = 0
    public var diskAwaitedWrites: Int = 0
    public var lanePending: Int = 0
    /// S09: tone analysis images computed and served from the 8-entry cache this session, the
    /// entries held now, and histograms computed.
    public var toneAnalysesComputed: Int = 0
    public var toneAnalysisCacheHits: Int = 0
    public var toneAnalysisCacheEntries: Int = 0
    public var histogramsComputed: Int = 0
    /// S09b: refined fit frames held now (count, bytes) and served from the cache, refinements
    /// completed per tier, cancelled and refused this session, the most that ran at once (must
    /// stay 1), and the last refinement's seconds, tier and cancel latency.
    public var refinedFrames: Int = 0
    public var refinedFrameBytes: Int = 0
    public var refinedFrameHits: Int = 0
    public var refinesFull: Int = 0
    public var refinesFit2x: Int = 0
    public var refinesCancelled: Int = 0
    public var refinesRefused: Int = 0
    public var peakConcurrentRefines: Int = 0
    public var lastRefineSeconds: Double?
    public var lastRefineTier: String?
    public var lastRefineCancelSeconds: Double?
    /// S09b: full-resolution surfaces released because the refinement that was rendering them was
    /// cancelled or failed before the last band (the partial surface is freed at once).
    public var fullSurfacesReleasedOnFailure: Int = 0
    /// S08: provider drag-preview decodes this session, drag sessions ended (their provider
    /// context released), fit decodes with a provider override (a settled white balance), and
    /// white-balance picks answered (accepted or rejected).
    public var providerDragDecodes: Int = 0
    public var providerDragSessionsEnded: Int = 0
    public var overrideFitDecodes: Int = 0
    public var whiteBalancePicks: Int = 0
    /// S08 review: fit decodes issued again because the shared in-flight decode a caller joined
    /// had been given up by its last other caller (undo, then redo within one decode).
    public var fitDecodeReissues: Int = 0
    /// S13: sharpening mask thresholds computed and served from the analysis cache this session,
    /// 100 % frames rendered with the fit estimate, the last statistic's wall time and sample
    /// count (the phase-2 cost measurement), and the same for exports.
    public var sharpenThresholdsComputed: Int = 0
    public var sharpenThresholdCacheHits: Int = 0
    public var sharpenThresholdEstimates: Int = 0
    public var lastSharpenThresholdMilliseconds: Double = 0
    public var lastSharpenThresholdSamples: Int = 0
    public var sharpenExportThresholds: Int = 0
    public var lastSharpenExportThresholdMilliseconds: Double = 0
    /// S14: Clarity's analysis coefficients computed and served from the store this session, the
    /// last computation's wall time, and exports that had to decode a fit surface to analyze it
    /// (with the last export analysis's wall time): the phase-2 cost measurement.
    public var clarityAnalysesComputed: Int = 0
    public var clarityAnalysisCacheHits: Int = 0
    public var lastClarityAnalysisMilliseconds: Double = 0
    public var clarityExportFitDecodes: Int = 0
    public var lastClarityExportMilliseconds: Double = 0

    public init() {}
}

/// The GPU objects the canvas presents with: the renderer's device and its single ordered
/// command queue (document 20: one queue for every render and presentation).
public protocol RenderDeviceProvider: AnyObject, Sendable {
    var metalDevice: any MTLDevice { get }
    var commandQueue: any MTLCommandQueue { get }
}

/// The imaging service Develop's coordinator drives (implemented by PhotoImaging).
/// Everything heavy runs on the imaging heavy lane or the GPU; nothing here blocks the
/// main actor. Frames are immutable; stale ones are rejected by the presenter.
/// ADR-091: an active fit or full-resolution decode waiting for memory on the heavy lane, as the
/// renderer reports it (one value per change; `sequence` orders them across thread hops).
public struct MemoryAdmissionWait: Sendable, Hashable {
    public enum Phase: String, Sendable, Hashable, Codable {
        /// The decode did not fit after eviction and waits (Develop shows "Waiting for memory…").
        case waiting
        /// The wait ended: the decode was admitted.
        case admitted
        /// The wait ended: the decode was cancelled (a newer open or edit) or demoted to prefetch.
        case cancelled
        /// The wait ended at its bound: the decode failed with a transient `memoryAdmission` error.
        case timedOut
    }

    /// The source being decoded (nil when the renderer does not know it).
    public let sourceHash: SHA256Digest?
    public let phase: Phase
    /// This process's physical footprint when the phase began.
    public let footprintBytes: Int
    /// The decode's own estimate.
    public let estimateBytes: Int
    /// Strictly increasing per renderer.
    public let sequence: UInt64

    public init(sourceHash: SHA256Digest?, phase: Phase, footprintBytes: Int, estimateBytes: Int, sequence: UInt64) {
        self.sourceHash = sourceHash
        self.phase = phase
        self.footprintBytes = footprintBytes
        self.estimateBytes = estimateBytes
        self.sequence = sequence
    }

    public var isWaiting: Bool { phase == .waiting }
}

public protocol DevelopRenderService: AnyObject, Sendable {
    /// Inspection plus the resolved configuration (heavy lane, active priority; cached per
    /// source for the session).
    func inspect(_ source: RawSourceHandle, decoderSelection: String, priority: DecodePriority) async throws -> SourceInspection
    func cachedInspection(for source: RawSourceHandle) -> SourceInspection?
    /// Materializes (or finds) the immutable fit surface.
    func materializeFit(_ source: RawSourceHandle, inspection: SourceInspection, priority: DecodePriority) async throws -> BufferDescriptor
    func hasFitSurface(for source: RawSourceHandle) -> Bool
    /// Materializes full resolution for the active photo in bands, visible first; returns
    /// once the visible bands exist (the rest continue as lower-priority lane jobs).
    func materializeFull(_ source: RawSourceHandle, inspection: SourceInspection, visible: PixelRect) async throws -> FullResolutionStatus
    func fullResolutionStatus() -> FullResolutionStatus?
    /// Cancels pending bands and frees the full-resolution surface after its last use.
    func releaseFullResolution()

    func render(_ request: RenderRequest) async throws -> PresentationFrame
    /// The camera's embedded preview (≤2560 px), labeled as such; nil when none exists.
    func renderEmbeddedPreview(_ request: PlaceholderRequest) async throws -> PresentationFrame?
    /// A disk-cached rendered preview of exactly the head recipe; nil on a miss.
    func renderCachedPreview(_ request: PlaceholderRequest) async throws -> PresentationFrame?
    /// After an accurate fit render of exactly the Saved head recipe: writes the 2560 px
    /// preview and the 256/1024 px grid thumbnails as HEIC with every operation of the head
    /// applied (`values` are the head recipe's; S05: heads may carry edits), keyed by the head
    /// recipe hash (dropped when the writer is busy). A preview is never written without an
    /// operation of its recipe.
    func storeRenderedPreviews(
        source: RawSourceHandle, inspection: SourceInspection, headRecipeHash: SHA256Digest, values: DevelopValues, catalogID: CatalogID?
    )
    /// S09: the histogram of the final graph output of `request`'s recipe values on the whole
    /// image (fit surface, ≤ 512 px readback; never the diagnostic map or the `J` overlay). Nil
    /// when the surface is not materialized or the readback failed.
    func histogram(_ request: RenderRequest) async -> HistogramData?
    /// S09: OP-AUTO-1 on the analysis image of the source's current decode (exposure and tone
    /// at identity). Throws `resourceUnavailable` (transient) when the fit surface is not
    /// materialized.
    func autoTone(_ source: RawSourceHandle) async throws -> AutoToneResult
    /// S09b (ADR-063 item 1): renders the fit view of `request` again from a finer source (the
    /// policy's tiers, finest first) and returns the refined frame, which replaces the fast frame
    /// of the same presentation identity. Returns no frame when no finer tier is admitted (the
    /// fast frame stays, labeled). Cancellable within one band; throws `cancelled` then.
    func refineFit(_ request: RenderRequest, policy: FitRefinePolicy) async throws -> FitRefineOutcome

    // MARK: Provider-stage operations (S08: white balance; S13: provider noise reduction)

    /// `inspection` with these provider overrides applied to its decode configuration (the new
    /// configuration and its hash). Empty overrides return `inspection` itself. Throws
    /// `unsupportedOperation` when the source's provider cannot apply one of them: never skipped.
    /// Every materialization and render of a recipe uses the inspection resolved for that
    /// recipe's `values.providerOverrides`.
    func resolvedInspection(_ inspection: SourceInspection, overrides: ProviderOverrides) throws -> SourceInspection
    /// Whether the fit surface of the source decoded with these overrides is materialized.
    func hasFitSurface(for source: RawSourceHandle, overrides: ProviderOverrides) -> Bool
    /// OP-AUTO-1 on the analysis image of the decode with these overrides (C-8: Auto Tone
    /// analyzes the current white balance, with exposure and tone at identity).
    func autoTone(_ source: RawSourceHandle, overrides: ProviderOverrides) async throws -> AutoToneResult
    /// S18a (analysis node v3): OP-AUTO-1 on the analysis image of the decode with these values'
    /// provider overrides, **after their camera look** (exposure and tone at identity). A look this
    /// copy cannot load throws `missingProfile`.
    func autoTone(_ source: RawSourceHandle, values: DevelopValues) async throws -> AutoToneResult
    /// The white balance selector (operator sheet 1.3, P1): measures the 5×5 source-pixel patch
    /// at `point` on the fit surface of the current decode, rejects a clipped or too dark patch,
    /// and otherwise asks the provider for its neutral at that location (heavy lane; no render).
    /// Throws `resourceUnavailable` (transient) when the fit surface is not materialized and
    /// `unsupportedOperation` when the provider has no white balance.
    func pickWhiteBalance(_ source: RawSourceHandle, overrides: ProviderOverrides, at point: NormalizedPoint) async throws -> WhiteBalancePick
    /// The gesture on a provider-stage control ended (or the photo changed): the drag preview's
    /// provider objects and their decode buffers are released.
    func endProviderDrag()

    // MARK: Local operators (S13: sharpening)

    /// S13: computes the full-resolution frame's sharpening mask statistic for a 100 % request
    /// whose frame was rendered with the fit estimate (`FrameApproximation.maskStatistic`). True
    /// when it is now available: the caller renders the same state again and gets the exact
    /// frame. False when it cannot be computed (nothing to refine, the surface is gone or is only
    /// a region of the frame, or a newer refinement replaced this one). It never decodes and
    /// never occupies the render slot.
    func refineSharpenAnalysis(_ request: RenderRequest) async -> Bool
    /// S10: the 5×5-mean input of `stage` at `point` for the request's values (the Targeted
    /// Adjustment Tool's sample). Nil when the surface is not materialized, the point lies within
    /// two pixels of the edge, or the render failed.
    /// S17d: for a stage after the geometry slot (the fringe eyedropper: `.defringe`) `point` is
    /// normalized in the **output frame** (the shown, cropped and turned frame), and the sample is
    /// that stage's input there; for every earlier stage it is normalized in the oriented source.
    func sampleStageInput(_ request: RenderRequest, stage: GraphSlot, at point: NormalizedPoint) async -> StageSample?

    // MARK: Automatic lateral CA (S17c: OP-CA-AUTO-1)

    /// S17c: the source's automatic lateral-CA estimate of the selected E-CA arm when the renderer
    /// has it (memory or the Caches store), else nil. Never computes anything. ADR-131: `version` is
    /// the `caAuto` operation version the estimate is for (1: the frozen v1 estimator, kept for
    /// pending v1 recipes; 2: the current one); versions never cross.
    func cachedAutoCAEstimate(for source: RawSourceHandle, version: Int) -> AutoCAEstimate?
    /// S17c: computes (or finds) one arm's estimate: a pure function of the source, its pinned
    /// decoder, the OS RAW identity and the `caAuto` `version`, made on the As-Shot decode of the source (white
    /// balance and noise reduction never change it). Runs on the heavy lane at `priority`;
    /// cancellable between tiles. Develop asks for it on open (never a background job over the
    /// library): the fit-scale arm first when ``AutoCAArm/selected`` is the ring tiles (a labelled
    /// fast frame), then the selected arm; export computes the selected arm when a pending recipe
    /// meets no stored estimate.
    func estimateAutoCA(_ source: RawSourceHandle, arm: AutoCAArm, version: Int, priority: DecodePriority) async throws -> AutoCAEstimate

    /// Surfaces for these sources are leased and never evicted (active + two neighbors).
    func pinSurfaces(for sourceHashes: Set<SHA256Digest>)
    func handleMemoryPressure(_ level: MemoryPressureLevel)
    /// Settled-frame samples for the uitest ledgers.
    func sample(_ frame: PresentationFrame, request: RenderRequest, points: [NormalizedPoint]) async -> FrameSamples?
    func statistics() -> RenderStatistics
    /// Forget session state (catalog closed); in-flight work completes and is discarded.
    func resetSession()
    /// ADR-091: `observer` receives every change of an active decode's memory wait until
    /// ``removeMemoryAdmissionObserver(_:)`` is called with the returned registration. Several observers
    /// may be registered at once (batch B1-G: Develop, the Library loupe and the Before pane share one
    /// renderer, each with its own coordinator). It is called on the heavy lane thread and must only hand
    /// the value on (no blocking).
    func addMemoryAdmissionObserver(_ observer: @escaping @Sendable (MemoryAdmissionWait) -> Void) -> UUID
    func removeMemoryAdmissionObserver(_ id: UUID)
}

extension DevelopRenderService {
    public func histogram(_ request: RenderRequest) async -> HistogramData? { nil }

    public func autoTone(_ source: RawSourceHandle) async throws -> AutoToneResult {
        throw PhotoError(.unsupportedOperation, safeDiagnostic: "this render service has no Auto Tone")
    }

    /// A service without refinement keeps the fast frame.
    public func refineFit(_ request: RenderRequest, policy: FitRefinePolicy) async throws -> FitRefineOutcome {
        FitRefineOutcome(frame: nil, report: FitRefineReport(tier: .fast, attempts: [], seconds: 0, width: 0, height: 0, bands: 0,
                                                             footprintBytes: 0))
    }

    // S08 defaults: a service without provider-stage support (test doubles) applies no override.

    public func resolvedInspection(_ inspection: SourceInspection, overrides: ProviderOverrides) throws -> SourceInspection {
        guard overrides.isEmpty else {
            throw overrides.refusedBy(DecodeConfig.overrideUnsupportedDiagnostic)
        }
        return inspection
    }

    public func hasFitSurface(for source: RawSourceHandle, overrides: ProviderOverrides) -> Bool {
        overrides.isEmpty && hasFitSurface(for: source)
    }

    /// A service without camera looks (test doubles) analyzes Apple native only.
    public func autoTone(_ source: RawSourceHandle, values: DevelopValues) async throws -> AutoToneResult {
        guard values.cameraLook.isIdentity else {
            throw PhotoError(.unsupportedOperation, safeDiagnostic: "this render service has no camera looks")
        }
        return try await autoTone(source, overrides: values.providerOverrides)
    }

    public func autoTone(_ source: RawSourceHandle, overrides: ProviderOverrides) async throws -> AutoToneResult {
        guard overrides.isEmpty else {
            throw PhotoError(.unsupportedOperation, safeDiagnostic: "this render service has no provider overrides")
        }
        return try await autoTone(source)
    }

    public func pickWhiteBalance(_ source: RawSourceHandle, overrides: ProviderOverrides, at point: NormalizedPoint) async throws -> WhiteBalancePick {
        throw PhotoError(.unsupportedOperation, safeDiagnostic: "this render service has no white balance selector")
    }

    public func endProviderDrag() {}

    // S17c defaults: a service without automatic CA (test doubles) never has an estimate, so a
    // pending `caAuto` renders no lateral-CA removal, labelled `autoCAPending`.
    public func cachedAutoCAEstimate(for source: RawSourceHandle, version: Int) -> AutoCAEstimate? { nil }

    public func estimateAutoCA(_ source: RawSourceHandle, arm: AutoCAArm, version: Int, priority: DecodePriority) async throws -> AutoCAEstimate {
        throw PhotoError(.unsupportedOperation, safeDiagnostic: "this render service has no automatic chromatic aberration estimate")
    }

    /// The current `caAuto` version's cached estimate (``CAAutoValues/algorithmVersion``).
    public func cachedAutoCAEstimate(for source: RawSourceHandle) -> AutoCAEstimate? {
        cachedAutoCAEstimate(for: source, version: CAAutoValues.algorithmVersion)
    }

    /// One arm's estimate for the current `caAuto` version.
    public func estimateAutoCA(_ source: RawSourceHandle, arm: AutoCAArm, priority: DecodePriority) async throws -> AutoCAEstimate {
        try await estimateAutoCA(source, arm: arm, version: CAAutoValues.algorithmVersion, priority: priority)
    }

    /// S17c: the selected arm's estimate (current version).
    public func estimateAutoCA(_ source: RawSourceHandle, priority: DecodePriority) async throws -> AutoCAEstimate {
        try await estimateAutoCA(source, arm: AutoCAArm.selected, version: CAAutoValues.algorithmVersion, priority: priority)
    }

    // S13 default: a service without the sharpening analysis has nothing to refine.
    public func refineSharpenAnalysis(_ request: RenderRequest) async -> Bool { false }

    public func sampleStageInput(_ request: RenderRequest, stage: GraphSlot, at point: NormalizedPoint) async -> StageSample? { nil }

    // ADR-091 default: a service that never waits for memory reports nothing.
    public func addMemoryAdmissionObserver(_ observer: @escaping @Sendable (MemoryAdmissionWait) -> Void) -> UUID { UUID() }
    public func removeMemoryAdmissionObserver(_ id: UUID) {}
}

extension PresentationFrame {
    /// A blank `width × height` RGBA16Float texture on the system's default Metal device, or nil
    /// without one: for a frame that carries no rendered pixels (the application layer's tests,
    /// which may not import Metal themselves; the dependency rules keep Metal out of that target).
    public static func blankTexture(width: Int, height: Int) -> (any MTLTexture)? {
        guard width > 0, height > 0, let device = MTLCreateSystemDefaultDevice() else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        return device.makeTexture(descriptor: descriptor)
    }

    /// Whether this Mac has a Metal device (``blankTexture(width:height:)`` can succeed).
    public static var hasMetalDevice: Bool { MTLCreateSystemDefaultDevice() != nil }
}
