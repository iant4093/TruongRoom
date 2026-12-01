import Foundation

/// Source size classes of document 07 (GAP-05): every performance number is reported by class.
public enum SourceSizeClass: String, Sendable, Hashable, Codable, CaseIterable {
    case upTo26MP = "le26MP"
    case from26To36MP = "26to36MP"
    case from36To62MP = "36to62MP"
    case above62MP = "gt62MP"

    public init(pixels: Int) {
        switch pixels {
        case ...26_000_000: self = .upTo26MP
        case ...36_000_000: self = .from26To36MP
        case ...62_000_000: self = .from36To62MP
        default: self = .above62MP
        }
    }
}

/// The resource estimate of one heavy job, in the shape of S07's `ResourceEstimate`
/// (S07 brief 2.4: resident, scratch, retained, disk, GPU). S07's `EstimateBook` refines it
/// from observed peaks; S06 supplies the seed.
public struct ExportResourceEstimate: Sendable, Hashable, Codable {
    public let residentBytes: Int
    public let scratchBytes: Int
    public let retainedBytes: Int
    public let diskBytes: Int64
    public let gpu: Bool

    public init(residentBytes: Int, scratchBytes: Int, retainedBytes: Int, diskBytes: Int64, gpu: Bool) {
        self.residentBytes = residentBytes
        self.scratchBytes = scratchBytes
        self.retainedBytes = retainedBytes
        self.diskBytes = diskBytes
        self.gpu = gpu
    }
}

/// How an export item is rendered (C6-3; ADR-102, ``ExportRenderPlanner``).
public enum ExportRenderPath: String, Sendable, Hashable, Codable {
    /// One whole-frame provider render into a float32 surface, then the graph in 512-row bands.
    case wholeFrame
    /// ADR-102: the provider image rendered window by window (one window per output band or tile,
    /// with the graph's halo) and the same graph rendered per band from each window
    /// (``ExportTiledPath``); for sources the whole-frame path cannot hold.
    case tiled
    /// Refused: no path fits this Mac's export budget (`resourceUnavailable`, with the reason).
    case refused
}

/// Hook (G) of the S06 brief section 2.5: everything S07's `HeavyJobDescriptor` needs about one
/// export item, the lease and admission unit (`userJob.export`, one item per heavy lease).
public struct ExportItemDescriptor: Sendable, Hashable {
    /// Phase-wise seeds per native pixel (S06 brief 3.3), the float32 surface apart. The decode
    /// transient was first seeded from one low-ISO R7 file (44 B/px, EXP-009). Measured 2026-10-04
    /// (review F1; one whole-frame render per process, half float): R7 39–67 B/px from ISO 100 to
    /// 25600, A7C II 65 at ISO 3200–6400, D7200 79 at ISO 25600, K-3 III 89 and R10 98 at ISO
    /// 10000–12800, R50 106 at ISO 12800. The seed covers the R7 at every ISO and mid-ISO bodies;
    /// the render engine replaces it per camera model with what it observes (`ExportNeedBook`).
    public static let decodeBytesPerPixel = 72
    public static let floatSurfaceBytesPerPixel = 16
    /// What a full-float provider render adds to the decode transient (ADR-079): +0.87 GB lifetime
    /// footprint on 32.5 MP R7 TIFFs against half float (Evidence/2026-10-03-S06/
    /// provider-precision-experiment.json), rounded up per native pixel.
    public static let fullFloatDecodeExtraBytesPerPixel = 28
    /// G2 (S06 re-check, done in S07 phase 2): the largest decode transient measured on any body,
    /// per native pixel and render precision, the float surface apart (R50 at ISO 12800: 106 B/px
    /// half float, 118 B/px full float; Evidence/2026-10-03-S06/f1-fixes/f1-diagnosis.json). A camera
    /// model the engine has not exported in this launch is admitted on this, never on the smaller
    /// general seed, so its first item cannot overshoot the export budget.
    public static func largestMeasuredDecodeBytesPerPixel(_ precision: ExportRenderPrecision) -> Int {
        precision == .fullFloat ? 118 : 106
    }

    /// Bodies whose own largest decode transient was measured over their ISO range (same evidence):
    /// their first item is admitted on that measurement plus `measuredModelMarginPercent`, like an
    /// observed need. Only the core-scope body is listed (R7, ISO 100–25600: 67 half, 87 full).
    /// ADR-111 (2026-11-01): every export renders at full float, so every output depth is admitted on
    /// the full-float figures (the half-float entries only key earlier observations). Re-measured
    /// for 8-bit JPEG at full float, heavy recipe (sharpening + Clarity + Texture), whole frame, one
    /// item per process (ADR-092), peak above the start footprint: R7 ISO 100 70 B/px, ISO 6400 111
    /// (≤ (87 + 16) × 1.15 = 118), D850 45.4 MP 116 and A7R IV 60.2 MP 88 (≤ 118 + 16 = 134, the
    /// unmeasured-model seed); each equal to its 16-bit TIFF within 0.01 GiB, all inside 12 GiB
    /// (4.98 GiB at most). So no seed changes; 8-bit items now take the full-float rows (ADR-102:
    /// a ~102 MP 8-bit item now tiles, as the 16-bit one did).
    public static let measuredModelDecodeBytesPerPixel: [String: [ExportRenderPrecision: Int]] = [
        "Canon EOS R7": [.halfFloat: 67, .fullFloat: 87],
    ]
    public static let measuredModelMarginPercent = 115

    /// The need (peak above the starting footprint) to assume for the first item of a camera model
    /// in this launch: the provider phase (decode transient + float surface) at the model's measured
    /// maximum plus the margin, or at the largest measurement of any body for an unmeasured model.
    public static func firstItemNeed(model: String?, precision: ExportRenderPrecision, pixels: Int) -> Int {
        let pixels = max(0, pixels)
        if let model, let measured = measuredModelDecodeBytesPerPixel[model]?[precision] {
            return pixels * (measured + floatSurfaceBytesPerPixel) * measuredModelMarginPercent / 100
        }
        return pixels * (largestMeasuredDecodeBytesPerPixel(precision) + floatSurfaceBytesPerPixel)
    }
    public static let graphBandRows = ExportLimits.bandRows

    /// Batch B1-D: what the operators of batches A to C use inside an export item besides the float
    /// surface, as **seeds** (not measured; the lease pass measures an item with Masking, Clarity,
    /// Texture and grain on against the 5 GiB export budget, ADR-079). The descriptor does not see
    /// the recipe, so they are counted for every item.
    /// - S14 Clarity: the analysis of the FIT surface of the same decode configuration, decoded
    ///   before the full-resolution surface exists and dropped again (its own short phase: the
    ///   decode transient and float surface of at most this many pixels, a 2560 px long edge);
    public static let clarityFitSeedPixels = 2560 * 1920
    /// - S13 sharpening: the whole-frame mask statistic, read back in bands, and the halo rows Core
    ///   Image keeps around a band (S14's Clarity and Texture likewise); S15 grain: the field of one
    ///   band, generated from the stored seed (an export keeps no field tiles). Four more graph bands.
    public static let localOperatorSeedBands = 4

    public let jobID: JobID
    public let itemID: Int64
    public let attempt: Int
    /// Oriented native pixel size (cached inspection, else the catalog's declared size).
    public let width: Int
    public let height: Int
    public let sizeClass: SourceSizeClass
    public let formatID: String
    public let bitDepth: Int
    /// The provider render precision this output needs (ADR-079; follows `bitDepth`).
    public let renderPrecision: ExportRenderPrecision
    /// The camera model (catalog metadata), the key of the observed-need estimate (review F1).
    public let cameraModel: String?
    /// Batch B1-E: the source is a rendered file (S19d-1: JPEG, HEIC/HEIF, TIFF, PNG; the recipe's
    /// provider configuration). Its EXIF names the same camera model as that body's RAW files, but
    /// its decode needs far less, so rendered items are another population for the observed-need
    /// estimates: what a JPEG needed never lowers the need a RAW of the same camera is admitted on.
    public let renderedSource: Bool
    public let encoderIdentity: String
    /// Encoder effort (JPEG XL 1…7, ADR-038; nil for the other encoders).
    public let effort: Int?
    /// ADR-102: the path this item renders through (``ExportRenderPlanner``, static figures only).
    public let renderPath: ExportRenderPath
    /// The provider render is one native call that cannot be interrupted (flagged on the grant).
    public let hasNoninterruptibleStage: Bool
    /// The estimate of the item's path (the tiled estimate for a tiled item, else the whole-frame one).
    public let estimate: ExportResourceEstimate
    /// S21b: the size of the output after resize (the source size when the photo keeps its size).
    /// INT-1: with a geometry node, the size after crop, turns and perspective, then resize.
    public let outputWidth: Int
    public let outputHeight: Int
    /// Batch B1-D: the item runs the output stage (a resize, output sharpening or a watermark that
    /// is not the identity). Such items are another population for the observed-need estimates
    /// (S06 review F1, S07): their peak can lie in the stage's surfaces, which follow the output size.
    public let hasOutputStage: Bool
    /// INT-1: the output frame O of the recipe's geometry node (crop, straighten, quarter turns,
    /// flip, perspective), which the output stage receives; nil without a geometry node.
    public let geometryFrame: OutputPixelSize?

    /// INT-1: the tile intermediates of S16's tiled geometry render, as a seed: the largest source
    /// box one 512 × 512 output tile reads at scale 1 under any rotation (⌈512·√2⌉ = 725 px on a
    /// side at 45°, plus two Catmull-Rom taps and a pixel on each side: 732), float32 RGBA, times
    /// the two intermediates Core Image may hold (S16's `GeometryExportTiling.Estimate`). A
    /// perspective that zooms out reads larger boxes; phase 2 measures the real peak.
    public static let geometryTileIntermediateBytes = 2 * 732 * 732 * 16
    /// ADR-102: the item's output-stage plan (nil without one; the tiled path's stage limits use it).
    public let outputStagePlan: OutputStagePlan?
    /// The settings' resize gives no valid output for this source (S21b): refused for that reason.
    public let outputStageRefused: Bool
    /// ADR-102: both paths' estimates (the planner compares them; tests and evidence report them).
    public let wholeFrameEstimate: ExportResourceEstimate
    public let tiledEstimate: ExportResourceEstimate
    /// ADR-140 (packet P3b-2): the item decodes the scene tap X₀ too (a recipe with a scene-stage node from a RAW: one more
    /// whole-frame float32 surface, about 520 MB for an R7, or one more window per tiled window). Its own population for the
    /// observed-need estimates. A RAW whose decoder has no scene data renders the oracle form and needs less (conservative).
    public let sceneSurface: Bool
    /// ADR-144 (packet P4): the recipe renders grain v5 (its float32 field and lattice; with the blur-mix, the blur's float32
    /// intermediate too). Seeds until A-H6 measures them (``GrainV5ExportLoad``).
    public let grainV5: GrainV5ExportLoad

    /// ADR-144 (packet P4): what grain v5 adds inside the graph phase, per pixel of the graph's frame (seeds; A-H6 measures):
    /// the field image (4 B, float32), the lattice of both octaves (8 B per lattice pixel, about the region a render asks for)
    /// and its horizontal-sum planes (counted within the lattice figure's rounding), plus with the blur-mix the horizontal
    /// pass's RGBAf intermediate (16 B). Never float16 (ADR-144 item 3(c)).
    public enum GrainV5ExportLoad: Sendable, Hashable {
        case none
        case field
        case fieldAndBlur

        public var bytesPerPixel: Int {
            switch self {
            case .none: 0
            case .field: 12
            case .fieldAndBlur: 28
            }
        }
    }

    /// ADR-144: the grain v5 load of `values` (version 5 with Amount > 0; the blur-mix when Size > 30 too).
    public static func grainV5Load(_ values: DevelopValues) -> GrainV5ExportLoad {
        let grain = values.grain
        guard grain.version == 5, grain.amount > 0 else { return .none }
        return grain.size > 30 ? .fieldAndBlur : .field
    }

    /// ADR-140 (packet P5): what a scene-stage export adds to the admitted need, in bytes. P3b-2 measured an R7 scene
    /// export at about +1,140 MiB peak (report-only, under shared load) against the one float32 surface of X₀ it first
    /// added (about 493 MiB); the likely cause is the shared provider context holding both decodes until the item ends.
    /// P5 raises the estimate to cover the measurement instead of releasing the context early (a provider change that
    /// needs its own measurement): ``sceneSurfaceFactor`` surfaces, about 1,232 MiB for an R7.
    public static let sceneSurfaceFactor = 2.5
    public static func sceneSurfaceBytes(pixels: Int) -> Int { Int(Double(max(0, pixels) * floatSurfaceBytesPerPixel) * sceneSurfaceFactor) }

    /// ADR-140: whether `values` render a scene-stage node (a version-2 post-crop vignette that is not the identity; the
    /// render graph's compile rule, DevelopGraph). Only such items decode the scene tap.
    public static func needsSceneSurface(_ values: DevelopValues) -> Bool {
        values.postCropVignette.version == 2 && !values.postCropVignette.isRenderIdentity
    }

    /// `bitDepth` is the output's depth (8, 10 or 16; nil: the format's default); the raster of a
    /// 10-bit output is 16-bit. `effort` is the JPEG XL effort (≤ 7, ADR-038). `outputStage` is the
    /// photo's resize and sharpening plan (S21b; nil: the S06 path); `encoderResidentBytes` and
    /// `outputEstimateBytes` are then for the output size. `geometryFrame` (INT-1) is the output
    /// frame of the recipe's geometry node (nil without one); `outputStage` then starts from it.
    public init(
        jobID: JobID, itemID: Int64, attempt: Int, width: Int, height: Int, format: ExportFormat, encoderIdentity: String,
        encoderResidentBytes: Int, outputEstimateBytes: Int64, cameraModel: String? = nil, bitDepth: Int? = nil, effort: Int? = nil,
        outputStage: OutputStagePlan? = nil, outputStageRefused: Bool = false, watermarkAssetPixels: Int = 0, renderedSource: Bool = false,
        geometryFrame: OutputPixelSize? = nil, sceneSurface: Bool = false, grainV5: GrainV5ExportLoad = .none
    ) {
        self.grainV5 = grainV5
        // A rendered file has no scene data (its scene stage takes the oracle form on the render itself).
        self.sceneSurface = sceneSurface && !renderedSource
        self.cameraModel = cameraModel
        self.renderedSource = renderedSource
        outputWidth = outputStage?.outputSize.width ?? geometryFrame?.width ?? width
        outputHeight = outputStage?.outputSize.height ?? geometryFrame?.height ?? height
        hasOutputStage = !(outputStage?.isIdentity ?? true)
        self.geometryFrame = geometryFrame
        outputStagePlan = hasOutputStage ? outputStage : nil
        self.outputStageRefused = outputStageRefused
        self.jobID = jobID
        self.itemID = itemID
        self.attempt = attempt
        self.width = width
        self.height = height
        let pixels = width * height
        sizeClass = SourceSizeClass(pixels: pixels)
        formatID = format.rawValue
        let depth = bitDepth ?? format.defaultBitDepth
        self.bitDepth = depth
        // ADR-079: one function decides the provider precision from the output depth, so the 16-bit
        // TIFF/PNG/JPEG XL and the 10-bit HEIC/AVIF outputs (S21a) all render at full float.
        renderPrecision = ExportRenderPrecision(outputBitDepth: depth)
        self.encoderIdentity = encoderIdentity
        self.effort = effort
        hasNoninterruptibleStage = true
        // ADR-102: no megapixel ceiling; the planner picks whole-frame where it fits, else tiles.
        let whole = Self.estimate(width: width, height: height, bitDepth: depth, encoderResidentBytes: encoderResidentBytes,
                                  outputEstimateBytes: outputEstimateBytes, outputStage: outputStage, watermarkAssetPixels: watermarkAssetPixels,
                                  geometryFrame: geometryFrame, sceneSurface: self.sceneSurface, grainV5: grainV5)
        let tiled = Self.tiledEstimate(width: width, height: height, bitDepth: depth, encoderResidentBytes: encoderResidentBytes,
                                       outputEstimateBytes: outputEstimateBytes, outputStage: outputStage, watermarkAssetPixels: watermarkAssetPixels,
                                       sceneSurface: self.sceneSurface, grainV5: grainV5)
        wholeFrameEstimate = whole
        tiledEstimate = tiled
        let planned = ExportRenderPlanner.path(
            width: width, height: height,
            wholeFrameNeed: Self.wholeFrameNeed(whole, model: cameraModel, precision: renderPrecision, pixels: max(0, pixels),
                                                sceneSurface: self.sceneSurface),
            tiledNeed: Self.tiledNeed(tiled)
        )
        renderPath = outputStageRefused || (planned == .tiled && !Self.tiledStageFits(outputStage: outputStage))
            ? .refused : planned
        estimate = renderPath == .tiled ? tiled : whole
    }

    /// The descriptor of one item of a job with `settings`. S21b: the settings' resize and output
    /// sharpening give the item's output-stage plan (a refused size makes the render path
    /// `refused`); the encoder figures must be for the output size. INT-1: `geometryFrame` is the
    /// recipe's output frame after geometry (``ExportFrame``; nil without a geometry node), and
    /// the resize applies to it (Lightroom: the dimensions refer to the cropped image).
    public init(
        jobID: JobID, itemID: Int64, attempt: Int, width: Int, height: Int, settings: ExportSettings, encoderIdentity: String,
        encoderResidentBytes: Int, outputEstimateBytes: Int64, cameraModel: String? = nil, renderedSource: Bool = false,
        geometryFrame: OutputPixelSize? = nil, sceneSurface: Bool = false, grainV5: GrainV5ExportLoad = .none
    ) {
        var plan: OutputStagePlan?
        var refused = false
        let frame = geometryFrame ?? OutputPixelSize(width: width, height: height)
        if frame.width > 0, frame.height > 0 {
            switch settings.outputStagePlan(sourceWidth: frame.width, sourceHeight: frame.height) {
            case .success(let value): plan = value.isIdentity ? nil : value
            case .failure: refused = true
            }
        }
        self.init(jobID: jobID, itemID: itemID, attempt: attempt, width: width, height: height, format: settings.format,
                  encoderIdentity: encoderIdentity, encoderResidentBytes: encoderResidentBytes, outputEstimateBytes: outputEstimateBytes,
                  cameraModel: cameraModel, bitDepth: settings.bitDepth, effort: settings.effort, outputStage: plan,
                  outputStageRefused: refused,
                  watermarkAssetPixels: settings.watermark?.spec.image.map { $0.width * $0.height } ?? 0,
                  renderedSource: renderedSource, geometryFrame: geometryFrame, sceneSurface: sceneSurface, grainV5: grainV5)
    }

    /// ADR-102: the path of an item of this size, depth and camera model (what the initializer
    /// sets; the row check before a job uses it).
    public static func renderPath(width: Int, height: Int, bitDepth: Int, cameraModel: String?, encoderResidentBytes: Int,
                                  outputEstimateBytes: Int64, outputStage: OutputStagePlan? = nil, watermarkAssetPixels: Int = 0) -> ExportRenderPath {
        let precision = ExportRenderPrecision(outputBitDepth: bitDepth)
        let whole = estimate(width: width, height: height, bitDepth: bitDepth, encoderResidentBytes: encoderResidentBytes,
                             outputEstimateBytes: outputEstimateBytes, outputStage: outputStage, watermarkAssetPixels: watermarkAssetPixels)
        let tiled = tiledEstimate(width: width, height: height, bitDepth: bitDepth, encoderResidentBytes: encoderResidentBytes,
                                  outputEstimateBytes: outputEstimateBytes, outputStage: outputStage, watermarkAssetPixels: watermarkAssetPixels)
        let planned = ExportRenderPlanner.path(
            width: width, height: height,
            wholeFrameNeed: wholeFrameNeed(whole, model: cameraModel, precision: precision, pixels: max(0, width) * max(0, height)),
            tiledNeed: tiledNeed(tiled)
        )
        return planned == .tiled && !tiledStageFits(outputStage: outputStage) ? .refused : planned
    }

    /// ADR-102 × S21b/S21c: the output stage (resize, output sharpening, watermark) holds its own
    /// surfaces of the output width × the stage input's height and of the output size, and reads
    /// bands of the stage input's full width, so a tiled item with a stage needs every one of them
    /// within one Metal texture (16,384 px a side); without a stage there is no such limit.
    ///
    /// The stage input is ``OutputStagePlan/sourceSize``: the oriented source without a geometry
    /// node, the geometry node's output frame O with one (INT-1: crop, straighten, turns,
    /// perspective, lens distortion), whose graph is rendered in S16's 512 × 512 output tiles from
    /// provider windows of their source boxes. ADR-115 area review D-4 (2026-11-02): the check
    /// tested the provider source's size, so a crop that brought the frame within 16,384 px was
    /// still refused. Without a geometry node the limit is real (the stage reads full-width source
    /// bands): a source wider or taller than 16,384 px exports with a stage only when cropped within it.
    public static func tiledStageFits(outputStage: OutputStagePlan?) -> Bool {
        guard let outputStage, !outputStage.isIdentity else { return true }
        let limit = ExportLimits.maximumDimension
        let input = outputStage.sourceSize, output = outputStage.outputSize
        return input.width <= limit && input.height <= limit && output.width <= limit && output.height <= limit
    }

    /// ADR-102: the whole-frame need the planner compares with the budget: what admission assumes
    /// for a camera model's first item in a launch (its measured provider phase plus the margin, or
    /// the largest measurement of any body), never below the phase seed. Static: the same for every
    /// launch.
    /// ADR-140: with `sceneSurface` the first-item need gains the scene tap's float surface (held with the provider surface).
    public static func wholeFrameNeed(_ estimate: ExportResourceEstimate, model: String?, precision: ExportRenderPrecision, pixels: Int,
                                      sceneSurface: Bool = false) -> Int {
        max(estimate.residentBytes + estimate.scratchBytes,
            firstItemNeed(model: model, precision: precision, pixels: pixels) + (sceneSurface ? sceneSurfaceBytes(pixels: pixels) : 0))
    }

    /// ADR-102: the tiled need the planner compares with the budget (the tiled phase seed).
    public static func tiledNeed(_ estimate: ExportResourceEstimate) -> Int {
        estimate.residentBytes + estimate.scratchBytes
    }

    /// ADR-102: the tiled path's memory by phase (seeds until measured; the largest phase, not the sum):
    /// - analysis (S14 Clarity): unchanged — the fit decode of at most a 2560 px long edge, before
    ///   any window (``ExportTiledPath/clarityFitPixels``);
    /// - windows: the share that scales with the whole source (``ExportTiledPath/decodeBytesPerPixel(_:)``)
    ///   + ``ExportTiledPath/graphOverheadBytes`` + one window texture (the widest tile and
    ///   ``ExportTiledPath/estimateHalo`` on each side) + the tile's float band and the local
    ///   operators' bands (S13 statistic and halo, S14 halo; four, as the whole-frame seed) + the
    ///   packed output raster, which every band is quantized into;
    /// - encode: raster + the encoder's own estimate;
    /// - verify: one full decode of the output.
    /// Scratch is the tile's float band (as the whole-frame path's scratch is one band); nothing is
    /// retained; disk is the output.
    ///
    /// With an output stage (S21b/S21c) the windows feed the stage's horizontal pass instead of the
    /// raster: the windows phase holds the stage's intermediate (output width × source height) in
    /// place of the raster, and the stage's own phases follow, as in ``estimate(width:height:bitDepth:encoderResidentBytes:outputEstimateBytes:outputStage:watermarkAssetPixels:)``.
    ///
    /// ADR-140 (`sceneSurface`): the scene tap's provider image is decoded beside the render's (its share of the decode once
    /// more) and every window has its X₀ window of the same rectangle (one more window texture).
    public static func tiledEstimate(width: Int, height: Int, bitDepth: Int, encoderResidentBytes: Int,
                                     outputEstimateBytes: Int64, outputStage: OutputStagePlan? = nil,
                                     watermarkAssetPixels: Int = 0, sceneSurface: Bool = false,
                                     grainV5: GrainV5ExportLoad = .none) -> ExportResourceEstimate {
        let pixels = max(0, width) * max(0, height)
        let precision = ExportRenderPrecision(outputBitDepth: bitDepth)
        let bytesPerSample = bitDepth > 8 ? 2 : 1
        let plan = ExportTilePlan(width: width, height: height)
        let tileWidth = plan.maximumTileWidth
        let rows = min(ExportTiledPath.bandRows, max(0, height))
        let window = ExportTiledPath.windowBytes(columns: tileWidth, rows: rows, halo: ExportTiledPath.estimateHalo) * (sceneSurface ? 2 : 1)
        let band = tileWidth * rows * 16
        // ADR-144: grain v5's buffers for one window (the tile and the estimate halo on each side).
        let localBands = ExportTiledPath.localOperatorBands * tileWidth * rows * 16
            + grainV5.bytesPerPixel * (tileWidth + 2 * ExportTiledPath.estimateHalo) * (rows + 2 * ExportTiledPath.estimateHalo)
        let raster = pixels * 3 * bytesPerSample
        let decode = pixels * ExportTiledPath.decodeBytesPerPixel(precision) * (sceneSurface ? 2 : 1)
        let analysis = min(pixels, ExportTiledPath.clarityFitPixels) * (decodeBytesPerPixel
            + (precision == .fullFloat ? fullFloatDecodeExtraBytesPerPixel : 0) + floatSurfaceBytesPerPixel)
        guard let outputStage, !outputStage.isIdentity else {
            let windows = decode + window + localBands + raster + ExportTiledPath.graphOverheadBytes
            let encode = raster + encoderResidentBytes
            let verify = pixels * 4 * bytesPerSample
            return ExportResourceEstimate(
                residentBytes: max(analysis, windows, encode, verify), scratchBytes: band, retainedBytes: 0, diskBytes: outputEstimateBytes,
                gpu: true
            )
        }
        let output = outputStage.outputSize
        let outputSurface = output.pixels * floatSurfaceBytesPerPixel
        let intermediate = outputStage.resizes ? output.width * max(0, height) * floatSurfaceBytesPerPixel : outputSurface
        let outputBand = output.width * graphBandRows * 16
        let outputRaster = output.pixels * 3 * bytesPerSample
        let luminance = outputStage.sharpening == nil ? 0 : output.pixels * 4
        let windows = decode + window + localBands + intermediate + ExportTiledPath.graphOverheadBytes
        let vertical = outputStage.resizes ? intermediate + outputSurface : 0
        var watermarkBytes = 0
        if outputStage.watermark {
            let short = min(output.width, output.height)
            let layerRows = min(output.height, (short * 35 + 99) / 100)
            watermarkBytes = outputBand + output.width * layerRows * floatSurfaceBytesPerPixel
                + max(0, watermarkAssetPixels) * floatSurfaceBytesPerPixel
        }
        let transform = outputSurface + luminance + (outputStage.sharpening == nil ? 1 : 2) * outputBand + outputRaster + watermarkBytes
        let encode = outputRaster + encoderResidentBytes
        let verify = output.pixels * 4 * bytesPerSample
        return ExportResourceEstimate(
            residentBytes: max(analysis, windows, vertical, transform, max(encode, verify)), scratchBytes: max(band, outputBand),
            retainedBytes: 0, diskBytes: outputEstimateBytes, gpu: true
        )
    }

    /// Resident memory is the largest phase, not the sum (S06 brief 3.3):
    /// - analysis (batch B1-D seed, S14): the fit decode Clarity's coefficients come from, before
    ///   the provider phase (never larger than it);
    /// - provider: decode transient (+ the full-float extra above 8 bits, ADR-079) + float surface;
    /// - graph: float surface + output raster + one float band + the local operators' bands
    ///   (batch B1-D seed: S13 statistic and halo, S14 halo, S15 grain field);
    /// - encode: output raster + the encoder's own estimate;
    /// - verify: one full decode of the output (≤ the raster at RGBA).
    /// Scratch is one graph band (w × 512 × 16 B); nothing is retained; disk is the output.
    ///
    /// S21b, with an output stage (S21 brief 3.1; seeds until M21-4 measures them), the graph phase
    /// becomes three, and the raster, the encoder and the verify decode are of the **output** size:
    /// - graph + horizontal pass: provider surface + intermediate (output width × source height × 16 B,
    ///   or the output surface when the size does not change) + one source band + the local
    ///   operators' bands;
    /// - vertical pass: intermediate + output surface (output pixels × 16 B);
    /// - sharpening + transform: output surface + the Y′ plane (4 B per output pixel, when
    ///   sharpening) + two output bands (one without sharpening) + the output raster.
    ///
    /// S21c, with a watermark: one more output band (the composited band), the mark's float layer
    /// (bounded by the output width × 35 % of the short edge, the largest a 25 % em line with its
    /// margin can be) and, for an image mark, the image decoded to linear float (16 B per pixel),
    /// all during the transform phase.
    ///
    /// INT-1, with a geometry node (`geometryFrame`, the output frame O): the provider phase and the
    /// whole-source float surface are unchanged (the surface is of the oriented source), but the
    /// graph runs in S16's 512 × 512 output tiles: its band is one **frame** band (frame width ×
    /// 512 × 16 B) plus the tile intermediates (``geometryTileIntermediateBytes``); the output
    /// stage starts from the frame (`outputStage.sourceSize` is the frame), so the intermediate is
    /// output width × **frame** height × 16 B. Without a stage the raster, encode and verify phases
    /// are of the frame. Without a geometry node every figure is the one above, unchanged.
    ///
    /// ADR-140 (`sceneSurface`): the scene tap X₀ is a second whole-frame float32 surface, decoded with the provider surface
    /// and held with it through the graph phases (``sceneSurfaceBytes(pixels:)`` more in the provider and graph phases; P5: 2.5
    /// float surfaces, R7 about 1,292 MB, covering P3b-2's measured peak).
    public static func estimate(
        width: Int, height: Int, bitDepth: Int, encoderResidentBytes: Int, outputEstimateBytes: Int64, outputStage: OutputStagePlan? = nil,
        watermarkAssetPixels: Int = 0, geometryFrame: OutputPixelSize? = nil, sceneSurface: Bool = false,
        grainV5: GrainV5ExportLoad = .none
    ) -> ExportResourceEstimate {
        let pixels = max(0, width) * max(0, height)
        let surface = pixels * floatSurfaceBytesPerPixel + (sceneSurface ? sceneSurfaceBytes(pixels: pixels) : 0)
        let bytesPerSample = bitDepth > 8 ? 2 : 1
        // ADR-079: outputs above 8 bits render at full float, which adds to the decode transient. The
        // provider render is of the SOURCE size with or without an output stage (S21b) or a geometry
        // node (INT-1).
        let decode = decodeBytesPerPixel
            + (ExportRenderPrecision(outputBitDepth: bitDepth) == .fullFloat ? fullFloatDecodeExtraBytesPerPixel : 0)
        let provider = pixels * decode + surface
        // Batch B1-D seeds for the operators of batches A to C (see `clarityFitSeedPixels`). The
        // operators before the geometry node work on the source (the sharpening statistic is of the
        // whole source frame), so their bands stay source bands with a geometry node too (batch
        // B1-G: a crop never lowers this seed).
        let analysis = min(pixels, clarityFitSeedPixels) * (decode + floatSurfaceBytesPerPixel)
        // The graph's output: the oriented source, or the geometry frame rendered in tiles.
        let frame = geometryFrame.map { OutputPixelSize(width: max(0, $0.width), height: max(0, $0.height)) }
            ?? OutputPixelSize(width: max(0, width), height: max(0, height))
        // ADR-144: grain v5's float32 buffers run on the graph's frame (with the local operators' bands in the graph phase).
        let localBands = localOperatorSeedBands * max(0, width) * graphBandRows * 16 + grainV5.bytesPerPixel * frame.pixels
        let tiles = geometryFrame == nil ? 0 : geometryTileIntermediateBytes
        guard let outputStage, !outputStage.isIdentity else {
            let band = frame.width * graphBandRows * 16
            let raster = frame.pixels * 3 * bytesPerSample
            let graph = surface + raster + band + localBands + tiles
            let encode = raster + encoderResidentBytes
            let verify = frame.pixels * 4 * bytesPerSample
            return ExportResourceEstimate(
                residentBytes: max(max(provider, analysis), graph, encode, verify), scratchBytes: band, retainedBytes: 0,
                diskBytes: outputEstimateBytes, gpu: true
            )
        }
        // The stage's input is the graph output (S21b: the source; INT-1: the geometry frame).
        let input = outputStage.sourceSize
        let band = max(0, input.width) * graphBandRows * 16
        let output = outputStage.outputSize
        let outputSurface = output.pixels * floatSurfaceBytesPerPixel
        let intermediate = outputStage.resizes ? output.width * max(0, input.height) * floatSurfaceBytesPerPixel : outputSurface
        let outputBand = output.width * graphBandRows * 16
        let raster = output.pixels * 3 * bytesPerSample
        let luminance = outputStage.sharpening == nil ? 0 : output.pixels * 4
        let graph = surface + intermediate + band + localBands + tiles
        let vertical = outputStage.resizes ? intermediate + outputSurface : 0
        var watermarkBytes = 0
        if outputStage.watermark {
            let short = min(output.width, output.height)
            let layerRows = min(output.height, (short * 35 + 99) / 100)
            watermarkBytes = outputBand + output.width * layerRows * floatSurfaceBytesPerPixel
                + max(0, watermarkAssetPixels) * floatSurfaceBytesPerPixel
        }
        let transform = outputSurface + luminance + (outputStage.sharpening == nil ? 1 : 2) * outputBand + raster + watermarkBytes
        let encode = raster + encoderResidentBytes
        let verify = output.pixels * 4 * bytesPerSample
        return ExportResourceEstimate(
            residentBytes: max(max(provider, analysis), graph, vertical, transform, max(encode, verify)), scratchBytes: max(band, outputBand),
            retainedBytes: 0, diskBytes: outputEstimateBytes, gpu: true
        )
    }

    /// The disk estimate of one output at a format's defaults (S06 brief 4.3).
    public static func outputEstimateBytes(width: Int, height: Int, format: ExportFormat) -> Int64 {
        outputEstimateBytes(width: width, height: height, settings: ExportSettings(format: format))
    }

    /// The disk estimate of one output (S06 brief 4.3; S21 brief 5.6), with a 64 KiB allowance for the
    /// header, the color tag and metadata:
    /// - TIFF uncompressed: exactly w × h × 3 × bytes per sample;
    /// - PNG: the uncompressed size (an upper bound for photographs until M21-1 measures it);
    /// - JPEG: 1.3 × the measured R7 q0.90 size per pixel; HEIC, AVIF and lossy JPEG XL: that figure
    ///   times the largest measured Q17 ratio;
    /// - JPEG XL lossless: the measured (16-bit) or seeded (8-bit) bytes per pixel.
    /// The lossy figures are for quality 90; a higher quality can exceed them (the destination's
    /// reserve and the disk-full stop cover that).
    public static func outputEstimateBytes(width: Int, height: Int, settings: ExportSettings) -> Int64 {
        let pixels = Double(max(0, width)) * Double(max(0, height))
        let allowance: Int64 = 65_536
        let wide = settings.bitDepth > 8
        let perPixel: Double
        switch settings.format {
        case .tiff, .png: perPixel = wide ? 6 : 3
        case .jpeg: perPixel = ExportLimits.jpegEstimateBytesPerPixel
        case .heic: perPixel = ExportLimits.jpegEstimateBytesPerPixel * (wide ? ExportLimits.heicToJPEGRatio.tenBit : ExportLimits.heicToJPEGRatio.eightBit)
        case .avif: perPixel = ExportLimits.jpegEstimateBytesPerPixel * (wide ? ExportLimits.avifToJPEGRatio.tenBit : ExportLimits.avifToJPEGRatio.eightBit)
        case .jxl:
            perPixel = settings.lossless
                ? (wide ? ExportLimits.jxlLosslessBytesPerPixel.sixteenBit : ExportLimits.jxlLosslessBytesPerPixel.eightBit)
                : ExportLimits.jpegEstimateBytesPerPixel * ExportLimits.jxlLossyToJPEGRatio
        }
        return Int64((pixels * perPixel).rounded(.up)) + allowance
    }
}

/// The safe points of one export item (S06 brief section 2.5, hooks F and H). Admission and
/// pressure pausing act only at `itemBoundary` (SP0); cancellation acts at every point. The
/// provider render (between SP1 and SP2) and the ImageIO encode (between SP4 and SP5) are
/// noninterruptible native calls. `acceptPoint` (SP7) is the generation compare-and-set in the
/// catalog: after it the item completes.
public enum ExportSafePoint: Sendable, Hashable, CustomStringConvertible {
    case itemBoundary              // SP0
    case afterSourceCheck          // SP1
    case afterProviderRender       // SP2
    case betweenBands(Int)         // SP3.k
    case beforeEncode              // SP4
    case afterVerify               // SP5: the heavy lease is released here
    case beforeAcceptPoint         // SP6 (lane F)
    case acceptPoint               // SP7 (the CAS)

    public var description: String {
        switch self {
        case .itemBoundary: "SP0"
        case .afterSourceCheck: "SP1"
        case .afterProviderRender: "SP2"
        case .betweenBands(let band): "SP3.\(band)"
        case .beforeEncode: "SP4"
        case .afterVerify: "SP5"
        case .beforeAcceptPoint: "SP6"
        case .acceptPoint: "SP7"
        }
    }
}
