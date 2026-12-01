import CoreGraphics
import CoreImage
import Foundation
import PhotoDomain

/// The geometry kernels of `Shaders/TRKernels.ci.metal` (the delimited S16 section). They are
/// loaded separately from the S04/S09 kernels, so a kernel library without them leaves those
/// working and makes only a geometry node fail with a typed error (never a skipped crop).
public struct GeometryKernels: Sendable {
    let resample: CIKernel
    let composeFill: CIColorKernel
    let premultiply: CIColorKernel

    init?(metallibData data: Data) {
        guard let resample = try? CIKernel(functionName: "trGeometryResample", fromMetalLibraryData: data, outputPixelFormat: PhotoImagingKernels.rgbHandoffFormat),
              let composeFill = try? CIColorKernel(functionName: "trComposeFill", fromMetalLibraryData: data, outputPixelFormat: PhotoImagingKernels.rgbHandoffFormat),
              let premultiply = try? CIColorKernel(functionName: "trCoveragePremultiply", fromMetalLibraryData: data)
        else { return nil }
        self.resample = resample
        self.composeFill = composeFill
        self.premultiply = premultiply
    }
}

/// The pixel space of the image a render feeds to the geometry node: which part of the source
/// it holds and at what scale.
public struct GeometrySurface: Sendable, Hashable {
    /// The oriented full-resolution source size (frame S), for the plan's sizes.
    public let sourceWidth: Int
    public let sourceHeight: Int
    /// The whole source at the image's scale, in surface pixels (taps clamp to it).
    public let surfaceWidth: Int
    public let surfaceHeight: Int
    /// The image's first texel in the surface (0, 0 unless the image is a region).
    public let originX: Int
    public let originY: Int
    public let imageWidth: Int
    public let imageHeight: Int

    public init(sourceWidth: Int, sourceHeight: Int, surfaceWidth: Int, surfaceHeight: Int, originX: Int, originY: Int, imageWidth: Int, imageHeight: Int) {
        self.sourceWidth = sourceWidth
        self.sourceHeight = sourceHeight
        self.surfaceWidth = surfaceWidth
        self.surfaceHeight = surfaceHeight
        self.originX = originX
        self.originY = originY
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
    }

    /// An image that holds the whole source (a fit surface, an export surface, a preview decode).
    /// Without a known full size the image's own size stands for it (exact for export, where the
    /// image is the full-resolution source).
    public static func whole(imageWidth: Int, imageHeight: Int, sourceWidth: Int? = nil, sourceHeight: Int? = nil) -> GeometrySurface {
        GeometrySurface(sourceWidth: sourceWidth ?? imageWidth, sourceHeight: sourceHeight ?? imageHeight, surfaceWidth: imageWidth,
                        surfaceHeight: imageHeight, originX: 0, originY: 0, imageWidth: imageWidth, imageHeight: imageHeight)
    }

    /// A buffer of the render engine: the fit surface (the whole source at its scale) or a
    /// full-resolution surface (the whole source, or the region `descriptor` names).
    public static func buffer(_ descriptor: BufferDescriptor, isFullResolution: Bool, fullWidth: Int, fullHeight: Int) -> GeometrySurface {
        if isFullResolution {
            return GeometrySurface(sourceWidth: fullWidth, sourceHeight: fullHeight, surfaceWidth: fullWidth, surfaceHeight: fullHeight,
                                   originX: descriptor.regionOriginX, originY: descriptor.regionOriginY, imageWidth: descriptor.width,
                                   imageHeight: descriptor.height)
        }
        return whole(imageWidth: descriptor.width, imageHeight: descriptor.height, sourceWidth: fullWidth, sourceHeight: fullHeight)
    }

    /// The plan of these crop (and, S16b, perspective; S17b, lens) values on this surface's source.
    public func plan(for crop: CropValues, perspective: PerspectiveValues = .identity, lens: LensCorrectionValues = .identity) -> GeometryPlan {
        GeometryPlan(crop: crop, perspective: perspective, lens: lens, sourceWidth: sourceWidth, sourceHeight: sourceHeight)
    }
}

extension DevelopGraph {
    /// The graph's output before the final compose (S16 brief section 2 step 7): the stages up to
    /// and after the geometry node act on unpremultiplied RGB; `coverage` is the geometry node's
    /// own output (its alpha is the coverage) when some output pixel is not fully covered.
    public struct StagedImage {
        public let image: CIImage
        /// Nil when there is no geometry node or every output pixel is fully covered.
        public let coverage: CIImage?
        /// The plan of the geometry node, nil when the slot is absent.
        public let plan: GeometryPlan?
        /// The size of the geometry node's output in its own pixels; nil without a geometry node
        /// (the image then has the input's pixel space).
        public let outputSize: (width: Int, height: Int)?
        /// S17d: the frame of `image` for the crop-relative and output-frame stages as the walker
        /// left it (after a geometry node: the output frame O of this render; else the caller's
        /// frame). Nil when no frame was given and there is no geometry node.
        public var effectsFrame: EffectsFrame? = nil
    }

    /// OP-CROP-GEOM-1 v1: the single inverse-mapped resample (`trGeometryResample`). The output
    /// image has its extent at the origin and the size
    /// ``GeometryPlan/surfaceOutputSize(surfaceWidth:surfaceHeight:)``; `anchor` (an output pixel,
    /// by default the output's center) is where the map is evaluated in Float64 (see the kernel).
    /// S16b: a perspective homography is hook 4 of the same resample (`Perspective.swift`).
    /// S17b: the lens operations' distortion and lateral CA are hook 5 of the same resample
    /// (`LensHook.swift`); their vignetting runs earlier, in the `lensVignette` slot.
    static func applyGeometry(
        _ crop: CropValues, perspective: PerspectiveValues = .identity, lens: LensCorrectionValues = .identity, to image: CIImage,
        surface: GeometrySurface, anchor: GeometryPoint?, kernels: PhotoImagingKernels?
    ) throws(PhotoError) -> (image: CIImage, plan: GeometryPlan, width: Int, height: Int) {
        guard let geometry = kernels?.geometry else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the geometry kernel is unavailable")
        }
        let plan = GeometryPlan(crop: crop, perspective: perspective, lens: lens, sourceWidth: surface.sourceWidth, sourceHeight: surface.sourceHeight)
        let size = plan.surfaceOutputSize(surfaceWidth: surface.surfaceWidth, surfaceHeight: surface.surfaceHeight)
        let affine = plan.affine(surfaceWidth: surface.surfaceWidth, surfaceHeight: surface.surfaceHeight)
        let center = GeometryPoint(x: Double(size.width / 2), y: Double(size.height / 2))
        var uniforms: GeometryKernelUniforms
        var roi: CIKernelROICallback
        if let matrix = plan.projective(surfaceWidth: surface.surfaceWidth, surfaceHeight: surface.surfaceHeight) {
            uniforms = GeometryKernelUniforms(
                projective: matrix, anchor: anchor ?? center, outputWidth: size.width, outputHeight: size.height,
                surfaceWidth: surface.surfaceWidth, surfaceHeight: surface.surfaceHeight, imageOriginX: surface.originX,
                imageOriginY: surface.originY, imageHeight: surface.imageHeight, opaque: plan.isOpaque
            )
            roi = Self.projectiveROI(matrix: matrix, outputHeight: size.height, surface: surface)
        } else {
            uniforms = GeometryKernelUniforms(
                affine: affine, anchor: anchor ?? center, outputHeight: size.height, surfaceWidth: surface.surfaceWidth,
                surfaceHeight: surface.surfaceHeight, imageOriginX: surface.originX, imageOriginY: surface.originY,
                imageHeight: surface.imageHeight, opaque: plan.isOpaque
            )
            roi = Self.geometryROI(affine: affine, outputHeight: size.height, surface: surface)
        }
        if plan.hooks.hasLens {
            uniforms = uniforms.withLens(plan: plan, surfaceWidth: surface.surfaceWidth, surfaceHeight: surface.surfaceHeight)
            roi = Self.lensROI(plan: plan, outputHeight: size.height, surface: surface)
        }
        func vector(_ values: [Float]) -> CIVector {
            CIVector(x: CGFloat(values[0]), y: CGFloat(values[1]), z: CGFloat(values[2]), w: CGFloat(values[3]))
        }
        // The input sits with its extent at the origin; texels are read at their centers with
        // nearest sampling (integer reads; no hardware filtering).
        let origin = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        let output = geometry.resample.apply(
            extent: CGRect(x: 0, y: 0, width: size.width, height: size.height), roiCallback: roi,
            arguments: [origin.samplingNearest(), vector(uniforms.m), vector(uniforms.anchor), vector(uniforms.frac), vector(uniforms.bounds),
                        vector(uniforms.effectiveExtra), vector(uniforms.persp), vector(uniforms.edges), vector(uniforms.mlo),
                        vector(uniforms.hlo)] as [Any] + (uniforms.lensVectors + uniforms.lensLowVectors).map { $0 as Any }
        )
        guard let output else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the geometry kernel could not be applied")
        }
        return (output, plan, size.width, size.height)
    }

    /// The input region (Core Image coordinates of the input image, origin bottom-left) that the
    /// taps of an output rectangle read: the mapped corners' bounding box, two taps and one more
    /// texel on each side, clamped to the source (taps clamp to its edge texels).
    static func geometryROI(affine: GeometryAffine, outputHeight: Int, surface: GeometrySurface) -> CIKernelROICallback {
        let height = Double(outputHeight)
        let surfaceWidth = Double(surface.surfaceWidth), surfaceHeight = Double(surface.surfaceHeight)
        let originX = Double(surface.originX), originY = Double(surface.originY), imageHeight = Double(surface.imageHeight)
        return { _, rect in
            let top = height - Double(rect.maxY), bottom = height - Double(rect.minY)
            var minX = Double.infinity, minY = Double.infinity, maxX = -Double.infinity, maxY = -Double.infinity
            for (x, y) in [(Double(rect.minX), top), (Double(rect.maxX), top), (Double(rect.minX), bottom), (Double(rect.maxX), bottom)] {
                let source = affine.source(GeometryPoint(x: x, y: y))
                minX = min(minX, source.x); maxX = max(maxX, source.x)
                minY = min(minY, source.y); maxY = max(maxY, source.y)
            }
            guard minX.isFinite, minY.isFinite, maxX.isFinite, maxY.isFinite else { return .null }
            let left = min(max((minX - 0.5).rounded(.down) - 2, 0), surfaceWidth - 1)
            let right = min(max((maxX - 0.5).rounded(.down) + 3, 0), surfaceWidth - 1)
            let upper = min(max((minY - 0.5).rounded(.down) - 2, 0), surfaceHeight - 1)
            let lower = min(max((maxY - 0.5).rounded(.down) + 3, 0), surfaceHeight - 1)
            // Surface rows [upper, lower] are image rows from the top; Core Image counts from the bottom.
            return CGRect(x: left - originX, y: imageHeight - (lower - originY) - 1, width: right - left + 1, height: lower - upper + 1)
        }
    }

    /// The final output compose over the fill color (linear white; ADR-054 item 3). `color` is the
    /// image to show (the staged image, or it with the `J` overlay or an Option map); the coverage
    /// comes from the geometry node. Without uncovered pixels `color` itself is returned.
    static func composed(_ staged: StagedImage, color: CIImage? = nil, kernels: PhotoImagingKernels?) throws(PhotoError) -> CIImage {
        let shown = color ?? staged.image
        guard let coverage = staged.coverage else { return shown }
        guard let geometry = kernels?.geometry else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the geometry kernel is unavailable")
        }
        let fill = GeometryFill.linearWhite
        let vector = CIVector(x: CGFloat(fill[0]), y: CGFloat(fill[1]), z: CGFloat(fill[2]), w: 1)
        guard let output = geometry.composeFill.apply(extent: staged.image.extent, arguments: [shown, coverage, vector]) else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the fill compose could not be applied")
        }
        return output
    }

    /// For statistics: the staged image as premultiplied `(α·rgb, α)`, or nil when every output
    /// pixel is covered (the staged image is then opaque already).
    static func coveragePremultiplied(_ staged: StagedImage, kernels: PhotoImagingKernels?) -> CIImage? {
        guard let coverage = staged.coverage, let geometry = kernels?.geometry else { return nil }
        return geometry.premultiply.apply(extent: staged.image.extent, arguments: [staged.image, coverage])
    }
}
