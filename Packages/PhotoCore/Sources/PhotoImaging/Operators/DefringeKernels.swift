import CoreGraphics
import CoreImage
import Foundation
import PhotoDomain

/// The Core Image kernels of `Shaders/TRDefringeKernels.ci.metal` (S17d), loaded with the rest of
/// the kernel library. Nil when the library has no S17d section: a defringe node then fails with a
/// typed error and the other kernels keep working.
///
/// `@unchecked Sendable`: kernel objects are immutable after loading.
struct DefringeKernels: @unchecked Sendable {
    /// The edge measure g of the packed J plane, packed.
    let edge: CIKernel
    /// One direction of the window maximum of a packed plane.
    let maximum: CIKernel
    /// OP-DEFRINGE-1: the output, or one colour's selection field.
    let apply: CIColorKernel

    init?(metallibData data: Data) {
        guard let edge = try? CIKernel(functionName: "trDefringeEdge", fromMetalLibraryData: data),
              let maximum = try? CIKernel(functionName: "trDefringeMaximum", fromMetalLibraryData: data),
              let apply = try? CIColorKernel(functionName: "trDefringe", fromMetalLibraryData: data, outputPixelFormat: PhotoImagingKernels.rgbHandoffFormat)
        else { return nil }
        self.edge = edge
        self.maximum = maximum
        self.apply = apply
    }
}

/// The executor of the defringe graph node and its diagnostic branch (OP-DEFRINGE-1 v1, a candidate
/// until E-DF). A missing kernel library or an unusable frame is an error, never a skipped operation.
extension DevelopGraph {
    static let defringeKernelsUnavailable = "the defringe kernels are unavailable"

    /// The render scale of the defringe stage's input: render pixels per full-resolution output
    /// pixel, from the frame the walker carries (after a geometry node the output frame O of this
    /// render; without one the caller's frame). Nil frame: the scale the caller's local-filter
    /// context declares for the working image, else the image holds the whole photo at its own size
    /// (scale 1; an export surface).
    static func defringeScale(frame: EffectsFrame?, local: LocalFilterContext? = nil) -> Double {
        guard let frame, frame.isValid, frame.frameWidth > 0 else {
            // No frame: the scale of the working image when a local-filter caller declared it, else 1.
            return local?.frame.scale ?? 1
        }
        return Double(frame.cropPixelWidth) / frame.frameWidth
    }

    /// `M` of the stage input as a packed plane: J, its edge measure, then the window maximum in
    /// rows and in columns. The regions of interest widen the output by 1 (the centered
    /// difference) and by `r` in each maximum's direction, so Core Image supplies the halo
    /// (`r + 1`) of every tile or band by itself. Borders mirror at `image.extent`.
    static func defringeEdgeMaximum(_ image: CIImage, radius: Int, detail: DetailKernels, kernels: DefringeKernels) throws(PhotoError) -> CIImage {
        guard !image.extent.isInfinite, !image.extent.isEmpty else {
            throw PhotoError(.invalidInput, safeDiagnostic: "defringe needs a working image with a finite extent")
        }
        let extent = image.extent
        let bounds = boundsVector(extent)
        guard let root = detail.luminanceRoot.apply(extent: extent, arguments: [image]),
              let edge = kernels.edge.apply(
                  extent: extent, roiCallback: { _, rect in rect.insetBy(dx: -1, dy: -1) },
                  arguments: [root.samplingNearest(), bounds]
              )
        else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the defringe kernel could not be applied")
        }
        let reach = CGFloat(radius)
        func pass(_ input: CIImage, dx: CGFloat, dy: CGFloat) -> CIImage? {
            kernels.maximum.apply(
                extent: extent,
                roiCallback: { _, rect in rect.insetBy(dx: -reach * dx, dy: -reach * dy) },
                arguments: [input.samplingNearest(), bounds, CIVector(x: dx, y: dy), NSNumber(value: radius)]
            )
        }
        guard let rows = pass(edge, dx: 1, dy: 0), let columns = pass(rows, dx: 0, dy: 1) else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the defringe kernel could not be applied")
        }
        return columns
    }

    /// OP-DEFRINGE-1 v1 on the stage input: the defringed image (`mode` `.output`), or one colour's
    /// selection field as display gray (`.purpleField`, `.greenField`), all from one kernel and the
    /// same planes. `frame` gives the render scale (``defringeScale(frame:)``).
    static func applyDefringe(
        _ values: DefringeValues, to image: CIImage, frame: EffectsFrame?, local: LocalFilterContext? = nil, kernels: PhotoImagingKernels?,
        mode: DefringeOperator.KernelMode = .output
    ) throws(PhotoError) -> CIImage {
        guard let kernels, let defringe = kernels.defringe else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: defringeKernelsUnavailable)
        }
        let scale = defringeScale(frame: frame, local: local)
        guard scale.isFinite, scale > 0 else {
            throw PhotoError(.invalidInput, retryability: .permanent, safeDiagnostic: "defringe has no usable output frame")
        }
        let operation = DefringeOperator(values, scale: scale)
        guard operation.radius <= DefringeOperator.maximumRadius else {
            throw PhotoError(.invalidInput, retryability: .permanent,
                             safeDiagnostic: "a defringe window of radius \(operation.radius) is wider than the defringe kernel")
        }
        let maxima = try defringeEdgeMaximum(image, radius: operation.radius, detail: kernels.detail, kernels: defringe)
        let parameters = operation.kernelParameters(mode: mode)
        let output = defringe.apply.apply(
            extent: image.extent,
            arguments: [image, maxima, vector(parameters.purple), vector(parameters.green), vector(parameters.p0), vector(parameters.p1)]
        )
        guard let output else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the defringe kernel could not be applied")
        }
        return output
    }

    /// The Option view of a Defringe row (document 28; S17 brief section 11) for these values on
    /// the graph's input image: the selection field `w_h·w_e·w_c` of the row's colour as display
    /// gray, shown directly (an sRGB code value, no photo tone curve).
    ///
    /// It is computed from the defringe stage's **actual input** (every node before the defringe
    /// slot, the geometry node included, so it stays on the right photo pixels under a crop, a
    /// rotation or a lens correction) with the actual kernel, also while the amount is 0 (when the
    /// graph itself has no defringe node). Pixels the geometry node leaves uncovered are black
    /// (nothing is treated outside the photo), so the result carries no coverage to compose.
    static func defringeDiagnostic(
        _ view: DefringeDiagnosticView, values: DevelopValues, input: CIImage, surface: GeometrySurface?, anchor: GeometryPoint?,
        execution: ExposureExecution = .kernel, kernels: PhotoImagingKernels?, local: LocalFilterContext?, frame: EffectsFrame?,
        looks: CameraLookRenderResources? = nil
    ) throws(PhotoError) -> StagedImage {
        guard let kernels else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: defringeKernelsUnavailable)
        }
        let staged = try applyStages(values, to: input, surface: surface, anchor: anchor, execution: execution, kernels: kernels, local: local,
                                     before: .defringe, frame: frame, storeGrainField: false,
                                     // Batch B1-J: a looked photo's defringe input includes its camera look (S18a).
                                     looks: looks)
        let field = try applyDefringe(values.defringe, to: staged.image, frame: staged.effectsFrame ?? frame, local: local, kernels: kernels,
                                      mode: DefringeOperator.KernelMode(view))
        // A display gray meant as an sRGB code value: tell Core Image so, and the display transform
        // shows exactly it (as the sharpening mask and the clipping maps do).
        guard let shown = field.matchedToWorkingSpace(from: WorkingSpaces.sRGB) else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the defringe view could not be built")
        }
        return StagedImage(image: shown, coverage: nil, plan: staged.plan, outputSize: staged.outputSize, effectsFrame: staged.effectsFrame)
    }
}
