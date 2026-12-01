import Foundation
import PhotoDomain

/// One full-resolution render of a frozen recipe for export (S06 brief section 3). It has no
/// diagnostic, view, zoom or display field, so the Option clipping map cannot reach an export
/// structurally (docs/28:58 DIAG-05).
public struct ExportRenderRequest: Sendable, Hashable {
    public let source: RawSourceHandle
    public let inspection: SourceInspection
    /// The frozen recipe (strictly decoded). The renderer applies `recipe.values`, every
    /// operation of the recipe, through the same graph as the preview.
    public let recipe: DevelopRecipe
    /// The raster depth: 8, or 16 (16-bit outputs and the 10-bit HEIC/AVIF outputs ImageIO reduces).
    /// It alone selects the provider precision (ADR-079): every raster above 8 bits, so 16-bit
    /// TIFF/PNG/JPEG XL and 10-bit HEIC/AVIF, renders at full float.
    public let bitDepth: Int
    public var renderPrecision: ExportRenderPrecision { ExportRenderPrecision(outputBitDepth: bitDepth) }
    /// The output encoding the graph bands are rendered into (S21a; sRGB in S06). Out-of-gamut
    /// values are clipped per channel, as in S06.
    public let colorEncoding: OutputColorEncoding
    /// S21b: the frozen size choice. The renderer computes the output size from the size the
    /// provider actually returns; a photo that keeps its size takes the S06 path untouched.
    public let resize: ExportResizeSettings
    /// S21b: output sharpening after resize (None bypasses it exactly).
    public let sharpening: ExportSharpeningSettings
    /// S21c: the mark to composite after sharpening (frozen spec, resolved text, verified image
    /// bytes); nil draws nothing. It is never a recipe field and never reaches Develop.
    public let watermark: WatermarkRenderInput?

    public init(source: RawSourceHandle, inspection: SourceInspection, recipe: DevelopRecipe, bitDepth: Int,
                colorEncoding: OutputColorEncoding = .srgb, resize: ExportResizeSettings = .original,
                sharpening: ExportSharpeningSettings = .off, watermark: WatermarkRenderInput? = nil) {
        self.watermark = watermark
        self.source = source
        self.inspection = inspection
        self.recipe = recipe
        self.bitDepth = bitDepth
        self.colorEncoding = colorEncoding
        self.resize = resize
        self.sharpening = sharpening
    }
}

/// The result of one export render: the quantized raster and what produced it.
public struct ExportRenderOutcome: Sendable {
    public let raster: OutputRaster
    public let providerID: String
    /// The decoder actually used (a `providerDefault` recipe resolves it at render time).
    public let decoderVersion: String
    public let graphVersion: UInt32
    public let providerMilliseconds: Int
    public let graphMilliseconds: Int
    public let bands: Int
    /// Bytes of the float32 whole-frame surface (released before this returns).
    public let surfaceBytes: Int
    /// The physical footprint observed right after the provider render (informational; the
    /// external 0.25 s sampler is the peak oracle).
    public let footprintAfterProvider: Int
    /// The provider render's working precision (ADR-079: chosen from the request's bit depth).
    public let renderPrecision: ExportRenderPrecision
    /// The physical footprint when this item's render began (review F1: consecutive items must
    /// start from the same footprint; measured in-process, at the first instruction of the render).
    public let footprintAtStart: Int
    /// S21b: what the output stage did (nil: the photo took the S06 path, no resize, no sharpening).
    public let outputStage: OutputStagePlan?
    /// S21b: milliseconds of the stage's parts ("resize", "sharpen", "transform"); empty on the S06 path.
    /// S21c adds "watermark" (building the mark's layer).
    public let outputStageMilliseconds: [String: Int]
    /// S21c: what the mark drawn was (nil without a watermark).
    public let watermark: WatermarkProvenance?
    /// ADR-102: the path the item rendered through (whole-frame, or window by window).
    public let renderPath: ExportRenderPath
    /// ADR-102: provider windows rendered (0 on the whole-frame path, which renders one).
    public let windows: Int
    /// ADR-140 (plan §5.5): how the item's scene stage rendered: `sceneTap/1` (with the scene tap) or `sceneStage/oracle`
    /// (the labelled oracle form, no scene data); nil when the recipe has no scene-stage node (every version-1 recipe).
    public var sceneStage: String?

    public init(
        raster: OutputRaster, providerID: String, decoderVersion: String, graphVersion: UInt32, providerMilliseconds: Int,
        graphMilliseconds: Int, bands: Int, surfaceBytes: Int, footprintAfterProvider: Int, renderPrecision: ExportRenderPrecision,
        footprintAtStart: Int, outputStage: OutputStagePlan? = nil, outputStageMilliseconds: [String: Int] = [:],
        watermark: WatermarkProvenance? = nil, renderPath: ExportRenderPath = .wholeFrame, windows: Int = 0
    ) {
        self.watermark = watermark
        self.outputStage = outputStage
        self.outputStageMilliseconds = outputStageMilliseconds
        self.renderPath = renderPath
        self.windows = windows
        self.raster = raster
        self.providerID = providerID
        self.decoderVersion = decoderVersion
        self.graphVersion = graphVersion
        self.providerMilliseconds = providerMilliseconds
        self.graphMilliseconds = graphMilliseconds
        self.bands = bands
        self.surfaceBytes = surfaceBytes
        self.footprintAfterProvider = footprintAfterProvider
        self.renderPrecision = renderPrecision
        self.footprintAtStart = footprintAtStart
    }
}

/// What the item may do inside its heavy lease (hook F: the item is the lease unit). Every
/// call blocks the heavy lane thread; `safePoint` is called at SP2 and at every SP3.k (between
/// graph bands) and may throw `cancelled` there, after which the surface is released.
public protocol ExportLeaseContext: AnyObject, Sendable {
    func render(_ request: ExportRenderRequest, safePoint: (ExportSafePoint) throws -> Void) throws -> ExportRenderOutcome
    /// Lifetime-maximum physical footprint of this process (kernel `ri_lifetime_max_phys_footprint`).
    var lifetimeMaximumFootprint: Int { get }
}

/// The interim admission's answer (S06 brief 3.3; replaced by S07's `HeavyAdmissionPolicy`).
public enum ExportAdmission: Sendable, Hashable {
    case admitted
    /// Not now: the item waits at SP0 ("Waiting for memory"), re-checked every 2 s and when
    /// Develop releases its 100% surface. Never a timeout failure; the user can cancel.
    case wait(footprintBytes: Int, estimateBytes: Int)
    /// Never on this Mac in this build (too large): `resourceUnavailable`.
    case refused(PhotoError)
}

/// The imaging side of export (implemented by PhotoImaging's render engine, which owns the one
/// heavy lane). The lease runs at `DecodePriority.export`, between the active 100% bands and
/// prefetch (S07 ranks it so); a running native call is never preempted.
public protocol ExportRenderService: AnyObject, Sendable {
    /// Provider inspection (cached per source for the session), on the heavy lane.
    func inspectForExport(_ source: RawSourceHandle) async throws -> SourceInspection
    /// The interim admission: evicts unleased fit surfaces and the texture pool and pauses
    /// prefetch before answering `wait`.
    func admitExport(_ descriptor: ExportItemDescriptor) -> ExportAdmission
    /// Runs `body` as one heavy-lane job at export priority (render → quantize → encode →
    /// verify for one item). Task cancellation before it starts removes it (`cancelled`).
    func withExportLease<T: Sendable>(_ body: @escaping @Sendable (any ExportLeaseContext) throws -> T) async throws -> T
    /// S07 (hook G): the same lease, admitted by the heavy-admission policy with the item's
    /// descriptor (class `userJob.export`, its estimate, the noninterruptible flag). Services
    /// without a policy run the plain lease.
    func withExportLease<T: Sendable>(
        for descriptor: ExportItemDescriptor, _ body: @escaping @Sendable (any ExportLeaseContext) throws -> T
    ) async throws -> T
    /// Ends the interim admission's prefetch pause (the export job finished or stopped).
    func endExportAdmission()
    /// The heavy-lane descriptor `withExportLease(for:)` submits for this item (its estimate is the
    /// admission's need). The SP0 boundary asks the lane's fit test with exactly this descriptor.
    func exportLaneDescriptor(for item: ExportItemDescriptor) -> HeavyJobDescriptor
}

extension ExportRenderService {
    public func exportLaneDescriptor(for item: ExportItemDescriptor) -> HeavyJobDescriptor {
        HeavyJobDescriptor.export(item)
    }

    public func withExportLease<T: Sendable>(
        for descriptor: ExportItemDescriptor, _ body: @escaping @Sendable (any ExportLeaseContext) throws -> T
    ) async throws -> T {
        try await withExportLease(body)
    }
}
