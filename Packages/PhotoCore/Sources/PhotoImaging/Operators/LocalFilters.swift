import CoreGraphics
import CoreImage
import Foundation
import PhotoDomain

/// **The local-filter infrastructure** (S10–S15 operator sheet section 0.9; brief section 3):
/// the rules every neighbourhood operator shares, built by S13 for sharpening and reused by S14
/// (Clarity and Texture) and S15 (grain). An operator that reads neighbours takes its frame, its
/// scaled radii, its border rule and its halo from here; it never invents its own.
///
/// **Scale.** Radii are stored in source pixels and scaled by the render scale `s` (surface
/// pixels per source pixel): `σ_render = max(0.5, σ_src · s)` and
/// `r_render = max(r_min, round(r_src · s))`. At 100 % and in exports `s = 1` and the filter is
/// exact. Below that (the fit surface, a drag preview) the render is a **declared
/// approximation**: the label is ``reducedResolutionLabel``.
///
/// **Borders.** Gaussian kernels are normalized, truncated at `⌈3σ⌉` and use the half-sample
/// mirror (index −1 → 0, n → n − 1) at **image** borders. Box filters are normalized by the count
/// of in-image pixels. Nothing is ever mirrored or renormalized at a tile or band border.
///
/// **Halo.** A band or tile reads this many rows beyond its own on each side (clamped at the
/// image border): sharpening `⌈3σ⌉ + 2`, a guided filter of radius r `2r + 1`, grain
/// `⌈3σ_eff⌉ + 1`. With the halo present a band's result equals the whole frame's: bit for bit in
/// the CPU reference here (T-TILE), and within one half-precision ulp on the GPU.
public enum LocalFilters {
    /// The smallest Gaussian σ a render uses, in render pixels.
    public static let minimumSigma = 0.5
    /// The label of a local filter rendered below 100 % (document 28; operator sheet 0.9).
    public static let reducedResolutionLabel = "Reduced-resolution preview"

    // MARK: Scaled radii

    /// `max(0.5, σ_src · s)`.
    public static func renderSigma(sourceSigma: Double, scale: Double) -> Double {
        max(minimumSigma, sourceSigma * scale)
    }

    /// `max(r_min, round(r_src · s))` (half away from zero).
    public static func renderRadius(sourceRadius: Int, scale: Double, minimum: Int = 1) -> Int {
        max(minimum, Int((Double(sourceRadius) * scale).rounded(.toNearestOrAwayFromZero)))
    }

    // MARK: Gaussian

    /// `⌈3σ⌉`: where the Gaussian is truncated.
    public static func gaussianRadius(sigma: Double) -> Int {
        Int((3 * sigma).rounded(.up))
    }

    /// The normalized weights `w[0…r]` (`w[k]` is the weight of offsets ±k); `w[0] + 2 Σ w[1…] = 1`.
    public static func gaussianWeights(sigma: Double) -> [Double] {
        let radius = gaussianRadius(sigma: sigma)
        let raw = (0...radius).map { exp(-Double($0 * $0) / (2 * sigma * sigma)) }
        let total = raw[0] + 2 * raw.dropFirst().reduce(0, +)
        return raw.map { $0 / total }
    }

    /// The half-sample mirror of an index into `0..<count` (repeated for an axis shorter than the reach).
    public static func mirror(_ index: Int, _ count: Int) -> Int {
        var i = index
        while i < 0 || i >= count {
            i = i < 0 ? -1 - i : 2 * count - 1 - i
        }
        return i
    }

    // MARK: Halo rows

    /// Sharpening (OP-SHARPEN-BASELINE-1): the Gaussian, the centered difference of its result and
    /// the fine term: `⌈3σ⌉ + 2`.
    public static func sharpenHalo(sigma: Double) -> Int { gaussianRadius(sigma: sigma) + 2 }
    /// A guided filter of radius `r` (two box passes; S14): `2r + 1`.
    public static func guidedFilterHalo(radius: Int) -> Int { 2 * radius + 1 }
    /// Grain (S15): `⌈3σ_eff⌉ + 1`.
    public static func grainHalo(effectiveSigma: Double) -> Int { gaussianRadius(sigma: effectiveSigma) + 1 }

    // MARK: Row windows (bands with their halo)

    /// Rows `[firstRow, firstRow + rowCount)` of a single-channel plane of an image that is
    /// `imageHeight` rows tall: the whole plane, or one band with its halo rows.
    public struct RowWindow: Sendable {
        public let width: Int
        public let imageHeight: Int
        public let firstRow: Int
        public let rowCount: Int
        /// `rowCount × width` values, row-major from the window's first row.
        public var values: [Double]

        public init(width: Int, imageHeight: Int, firstRow: Int, rowCount: Int, values: [Double]) {
            precondition(width > 0 && imageHeight > 0 && rowCount > 0 && firstRow >= 0 && firstRow + rowCount <= imageHeight
                && values.count == width * rowCount, "a row window must lie inside its image")
            self.width = width
            self.imageHeight = imageHeight
            self.firstRow = firstRow
            self.rowCount = rowCount
            self.values = values
        }

        /// The whole plane as one window.
        public init(plane: [Double], width: Int, height: Int) {
            self.init(width: width, imageHeight: height, firstRow: 0, rowCount: height, values: plane)
        }

        public var rows: Range<Int> { firstRow..<(firstRow + rowCount) }

        /// The offset of image row `y` (mirrored at the **image** border) in ``values``. A row the
        /// window does not hold is a missing halo row: a programming error, never a silent clamp.
        public func offset(ofRow y: Int) -> Int {
            let row = LocalFilters.mirror(y, imageHeight)
            precondition(rows.contains(row), "row \(row) is outside the window \(rows): the band lacks its halo rows")
            return (row - firstRow) * width
        }

        /// The rows `range` widened by `halo` on each side and clamped to the image.
        public static func rowsNeeded(for range: Range<Int>, halo: Int, imageHeight: Int) -> Range<Int> {
            max(0, range.lowerBound - halo)..<min(imageHeight, range.upperBound + halo)
        }
    }

    /// The separable Gaussian of a window (rows first, then columns), for the image rows
    /// `outputRows`. The window must hold `outputRows` widened by `⌈3σ⌉` (clamped to the image).
    /// Every output value is a fixed sum in a fixed order, so the result for a row does not
    /// depend on which window supplied it.
    public static func gaussian(_ window: RowWindow, sigma: Double, outputRows: Range<Int>) -> RowWindow {
        let weights = gaussianWeights(sigma: sigma)
        let radius = weights.count - 1
        let width = window.width
        // Rows first: every row of the window.
        var horizontal = [Double](repeating: 0, count: window.values.count)
        for row in 0..<window.rowCount {
            let base = row * width
            for x in 0..<width {
                var total = 0.0
                for k in -radius...radius {
                    total += weights[abs(k)] * window.values[base + mirror(x + k, width)]
                }
                horizontal[base + x] = total
            }
        }
        let rows = RowWindow(width: width, imageHeight: window.imageHeight, firstRow: window.firstRow, rowCount: window.rowCount,
                             values: horizontal)
        var out = [Double](repeating: 0, count: outputRows.count * width)
        for (index, y) in outputRows.enumerated() {
            // The offsets of the 2r + 1 contributing rows (mirrored at the image border).
            let offsets = (-radius...radius).map { rows.offset(ofRow: y + $0) }
            for x in 0..<width {
                var total = 0.0
                for (tap, offset) in offsets.enumerated() {
                    total += weights[abs(tap - radius)] * horizontal[offset + x]
                }
                out[index * width + x] = total
            }
        }
        return RowWindow(width: width, imageHeight: window.imageHeight, firstRow: outputRows.lowerBound, rowCount: outputRows.count,
                         values: out)
    }

    /// The separable Gaussian of a whole plane.
    public static func gaussian(_ plane: [Double], width: Int, height: Int, sigma: Double) -> [Double] {
        gaussian(RowWindow(plane: plane, width: width, height: height), sigma: sigma, outputRows: 0..<height).values
    }

    /// The box mean of radius `radius` of a whole plane, normalized by the count of in-image
    /// pixels (no mirror): the border rule of the guided filters (S14).
    public static func boxMean(_ plane: [Double], width: Int, height: Int, radius: Int) -> [Double] {
        var horizontal = [Double](repeating: 0, count: plane.count)
        for y in 0..<height {
            for x in 0..<width {
                var total = 0.0
                for k in max(0, x - radius)...min(width - 1, x + radius) { total += plane[y * width + k] }
                horizontal[y * width + x] = total
            }
        }
        var out = [Double](repeating: 0, count: plane.count)
        for y in 0..<height {
            let rows = max(0, y - radius)...min(height - 1, y + radius)
            for x in 0..<width {
                var total = 0.0
                for row in rows { total += horizontal[row * width + x] }
                let columns = min(width - 1, x + radius) - max(0, x - radius) + 1
                out[y * width + x] = total / Double(columns * rows.count)
            }
        }
        return out
    }
}

/// The frame a local filter runs in: the pixel space of the working image it is applied to.
public struct LocalFilterFrame: Sendable {
    /// Surface pixels per source pixel: 1 at 100 % and in exports, below 1 for the fit surface
    /// and a drag preview.
    public let scale: Double
    /// The working image's extent in Core Image coordinates: where the filter mirrors.
    public let extent: CGRect
    /// False when the working image is only a region of the frame (a partial 100 % surface of a
    /// very large photo): its edges that are not image borders are mirrored all the same, so the
    /// outermost halo pixels there are inexact. They lie in the pan margin, 512 px outside the view.
    public let coversWholeImage: Bool
    /// S14: the whole frame's size in render pixels (the oriented full-resolution size times
    /// `scale`) and the top-left of this working image inside it. A whole-frame image is the frame
    /// itself (origin 0, 0). Clarity's analysis coefficients are placed in these coordinates, and
    /// Texture's radius follows the frame's long edge (operator sheet 5.1).
    public let frameWidth: Int
    public let frameHeight: Int
    public let originX: Int
    public let originY: Int

    public init(scale: Double, extent: CGRect, coversWholeImage: Bool = true, frameWidth: Int? = nil, frameHeight: Int? = nil,
                originX: Int = 0, originY: Int = 0) {
        self.scale = scale
        self.extent = extent
        self.coversWholeImage = coversWholeImage
        self.frameWidth = frameWidth ?? Int(extent.width.rounded())
        self.frameHeight = frameHeight ?? Int(extent.height.rounded())
        self.originX = originX
        self.originY = originY
    }

    /// S14: the long edge of the whole frame in render pixels.
    public var renderLongEdge: Int { max(frameWidth, frameHeight) }

    /// A local filter here is a declared approximation (scaled radii).
    public var isReducedResolution: Bool { scale < 1 }

    /// The frame of a materialized surface: `1 / resolutionScale`, the surface's own pixel rectangle.
    public init(surface descriptor: BufferDescriptor, fullWidth: Int, fullHeight: Int) {
        let scale = descriptor.resolutionScale > 0 ? min(1, 1 / descriptor.resolutionScale) : 1
        let whole = descriptor.regionOriginX == 0 && descriptor.regionOriginY == 0
            && (scale < 1 || (descriptor.width == fullWidth && descriptor.height == fullHeight))
        // S14: a whole surface is the frame; a region of the full-resolution image sits at its
        // origin inside the full frame (scale 1).
        let frameWidth = whole ? descriptor.width : Int((Double(fullWidth) * scale).rounded())
        let frameHeight = whole ? descriptor.height : Int((Double(fullHeight) * scale).rounded())
        self.init(scale: scale, extent: CGRect(x: 0, y: 0, width: descriptor.width, height: descriptor.height), coversWholeImage: whole,
                  frameWidth: frameWidth, frameHeight: frameHeight,
                  originX: whole ? 0 : Int((Double(descriptor.regionOriginX) * scale).rounded()),
                  originY: whole ? 0 : Int((Double(descriptor.regionOriginY) * scale).rounded()))
    }
}

/// What the graph needs besides the operation values to run a local operator: the frame of the
/// working image and, for sharpening with Masking above 0, the frame's mask threshold (a
/// whole-frame statistic the caller computes or finds before the render:
/// ``SharpenMaskThreshold``). A graph with no local operator needs none.
///
/// S14: with Clarity not 0, the analysis node's clarity coefficients of the decode
/// (``ClarityCoefficients``; operator sheet 0.8), found or computed by the caller before the
/// render. The detail-band node refuses to run without them (`invalidInput`).
public struct LocalFilterContext: Sendable {
    public let frame: LocalFilterFrame
    public let sharpenThreshold: SharpenMaskThreshold?
    public let clarity: ClarityCoefficients?
    /// ADR-130: with Dehaze not 0, the analysis fields of the dehaze slot's own input (``DehazeAnalysis``), found or
    /// computed by the caller before the render. The dehaze node refuses to run without them (`invalidInput`).
    public let dehaze: DehazeAnalysis?
    /// ADR-144 (basicTone version 2): with a Whites value not 0, the Whites anchor resolved for the render's values from
    /// the analysis node (``WhitesAnchor``; the same for fit, 100 %, every export tile and the Option-key views). The
    /// T10 Whites stage refuses to run without it (`invalidInput`).
    public let whitesAnchor: WhitesAnchor?

    public init(frame: LocalFilterFrame, sharpenThreshold: SharpenMaskThreshold? = nil, clarity: ClarityCoefficients? = nil,
                dehaze: DehazeAnalysis? = nil, whitesAnchor: WhitesAnchor? = nil) {
        self.frame = frame
        self.sharpenThreshold = sharpenThreshold
        self.clarity = clarity
        self.dehaze = dehaze
        self.whitesAnchor = whitesAnchor
    }

    /// S14: the same context with the decode's clarity coefficients.
    public func adding(clarity: ClarityCoefficients?) -> LocalFilterContext {
        LocalFilterContext(frame: frame, sharpenThreshold: sharpenThreshold, clarity: clarity, dehaze: dehaze, whitesAnchor: whitesAnchor)
    }

    /// ADR-130: the same context with Dehaze's analysis fields.
    public func adding(dehaze: DehazeAnalysis?) -> LocalFilterContext {
        LocalFilterContext(frame: frame, sharpenThreshold: sharpenThreshold, clarity: clarity, dehaze: dehaze, whitesAnchor: whitesAnchor)
    }

    /// ADR-144: the same context with the Whites anchor of the render's values.
    public func adding(whitesAnchor: WhitesAnchor?) -> LocalFilterContext {
        LocalFilterContext(frame: frame, sharpenThreshold: sharpenThreshold, clarity: clarity, dehaze: dehaze, whitesAnchor: whitesAnchor)
    }
}

/// The Core Image kernels of `Shaders/TRDetailKernels.ci.metal` (S13), loaded with the rest of
/// the kernel library. The separable Gaussian on a packed single-channel plane is the shared
/// local filter; the others are sharpening's.
///
/// `@unchecked Sendable`: kernel objects are immutable after loading.
struct DetailKernels: @unchecked Sendable {
    /// `J = cbrt(Y)` of a working image as a packed plane.
    let luminanceRoot: CIColorKernel
    /// One direction of the mirrored, truncated Gaussian on a packed plane.
    let blur: CIKernel
    /// OP-SHARPEN-BASELINE-1: the output, or its eligibility or response field.
    let sharpen: CIKernel
    /// The edge measure g of a packed blurred plane (the mask statistic's input).
    let edge: CIKernel
    /// (Y, Y, Y) of a working image (the Amount view).
    let luminanceGray: CIColorKernel
    /// A packed plane's value in all three channels (tests and readbacks).
    let unpack: CIColorKernel

    init(metalLibraryData data: Data) throws {
        luminanceRoot = try CIColorKernel(functionName: "trDetailLuminanceRoot", fromMetalLibraryData: data)
        blur = try CIKernel(functionName: "trDetailBlur", fromMetalLibraryData: data)
        sharpen = try CIKernel(functionName: "trDetailSharpen", fromMetalLibraryData: data, outputPixelFormat: PhotoImagingKernels.rgbHandoffFormat)
        edge = try CIKernel(functionName: "trDetailEdge", fromMetalLibraryData: data)
        luminanceGray = try CIColorKernel(functionName: "trDetailLuminanceGray", fromMetalLibraryData: data, outputPixelFormat: PhotoImagingKernels.rgbHandoffFormat)
        unpack = try CIColorKernel(functionName: "trDetailUnpack", fromMetalLibraryData: data)
    }
}

extension DevelopGraph {
    /// The most Gaussian weights `trDetailBlur` takes (`⌈3σ⌉ ≤ 11`; sharpening needs at most 9).
    static let maximumBlurWeights = 12

    /// `(minX, minY, maxX, maxY)` of an extent, the mirror rectangle of the detail kernels.
    static func boundsVector(_ extent: CGRect) -> CIVector {
        CIVector(x: extent.minX, y: extent.minY, z: extent.maxX, w: extent.maxY)
    }

    /// The separable Gaussian of a packed plane on the GPU: rows, then columns, mirrored at
    /// `extent` (the image border), exactly as ``LocalFilters/gaussian(_:sigma:outputRows:)``.
    /// The region of interest of each pass is the output widened by `⌈3σ⌉` in its direction,
    /// so Core Image supplies the halo of every tile or band by itself.
    static func packedGaussian(_ packed: CIImage, sigma: Double, extent: CGRect, kernels: DetailKernels) throws(PhotoError) -> CIImage {
        let weights = LocalFilters.gaussianWeights(sigma: sigma)
        guard weights.count <= maximumBlurWeights else {
            throw PhotoError(.invalidInput, safeDiagnostic: "a Gaussian of sigma \(sigma) is wider than the local-filter kernel")
        }
        let radius = weights.count - 1
        let padded = weights.map { Float($0) } + [Float](repeating: 0, count: maximumBlurWeights - weights.count)
        let vectors = stride(from: 0, to: maximumBlurWeights, by: 4).map {
            CIVector(x: CGFloat(padded[$0]), y: CGFloat(padded[$0 + 1]), z: CGFloat(padded[$0 + 2]), w: CGFloat(padded[$0 + 3]))
        }
        let bounds = boundsVector(extent)
        let reach = CGFloat(radius)
        func pass(_ input: CIImage, dx: CGFloat, dy: CGFloat) -> CIImage? {
            kernels.blur.apply(
                extent: extent,
                roiCallback: { _, rect in rect.insetBy(dx: -reach * dx, dy: -reach * dy) },
                arguments: [input.samplingNearest(), bounds, CIVector(x: dx, y: dy), NSNumber(value: radius), vectors[0], vectors[1], vectors[2]]
            )
        }
        guard let rows = pass(packed, dx: 1, dy: 0), let columns = pass(rows, dx: 0, dy: 1) else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the local-filter kernel could not be applied")
        }
        return columns
    }
}
