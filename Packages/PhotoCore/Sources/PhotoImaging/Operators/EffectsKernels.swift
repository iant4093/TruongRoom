import CoreImage
import Foundation
import PhotoDomain

/// The executors of the S15 graph nodes (OP-VIGNETTE-PC-1, OP-GRAIN-1) through the Core Image
/// kernels `trVignette` and `trGrainApply` (`Shaders/TREffectsKernels.ci.metal`). A missing
/// kernel library is an error (`resourceUnavailable`), never a skipped operation.
///
/// Both stages are crop-relative: they take the render's ``EffectsFrame``. Without one, the
/// image is taken to hold the whole oriented photo at its own size (an uncropped
/// full-resolution image: what export renders in this build).
extension DevelopGraph {
    static let effectsKernelsUnavailable = "the effects kernels are unavailable"

    /// The frame of an image a caller gave no frame for: the whole photo at the image's size.
    static func defaultEffectsFrame(for image: CIImage) -> EffectsFrame {
        EffectsFrame.whole(imageWidth: max(1, Int(image.extent.width.rounded())), imageHeight: max(1, Int(image.extent.height.rounded())))
    }

    /// OP-VIGNETTE-PC-1 v1 (Highlight Priority): `trVignette` at the destination coordinate.
    static func applyVignette(
        _ values: VignetteValues, to image: CIImage, frame: EffectsFrame?, kernels: PhotoImagingKernels?
    ) throws(PhotoError) -> CIImage {
        guard !values.usesUnsupportedStyle else {
            throw PhotoError(.unsupportedOperation, retryability: .permanent, safeDiagnostic: VignetteValues.unsupportedStyleDiagnostic)
        }
        guard let kernels else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: effectsKernelsUnavailable)
        }
        let frame = frame ?? defaultEffectsFrame(for: image)
        guard frame.isValid, !image.extent.isInfinite else {
            throw PhotoError(.invalidInput, retryability: .permanent, safeDiagnostic: "the vignette has no usable output frame")
        }
        let p = VignetteOperator(values).kernelParameters(
            frame: frame, extentMinX: Double(image.extent.minX), extentMinY: Double(image.extent.minY), extentHeight: Double(image.extent.height)
        )
        let arguments: [Any] = [image, vector(p.geometry), vector(p.shape), vector(p.falloff), vector(p.tone), vector(p.luma)]
        guard let output = kernels.vignette.apply(extent: image.extent, arguments: arguments) else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the vignette kernel could not be applied")
        }
        return output
    }

    /// `grain` at its recorded version: the cached field image of this render, then the version's
    /// amplitude kernel (version 1: `trGrainApply` on Oklab L; version 4, ADR-103: `trGrainApplyV4`
    /// in `V = Y^(1/γ)`). `storeField` is false for export (its tiles are not kept, so it never evicts
    /// the preview's). The field is a function of the pixel's absolute place in the output frame, so
    /// any band, tile or region of a render reads exactly the whole render's values.
    static func applyGrain(
        _ values: GrainValues, to image: CIImage, frame: EffectsFrame?, kernels: PhotoImagingKernels?, storeField: Bool = true
    ) throws(PhotoError) -> CIImage {
        guard let kernels else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: effectsKernelsUnavailable)
        }
        guard let seed = values.seed else {
            throw PhotoError(.invalidInput, retryability: .permanent, safeDiagnostic: "grain has no stored seed")
        }
        let frame = frame ?? defaultEffectsFrame(for: image)
        guard frame.isValid, !image.extent.isInfinite else {
            throw PhotoError(.invalidInput, retryability: .permanent, safeDiagnostic: "grain has no usable output frame")
        }
        let spec = GrainFieldSpec(seed: seed, size: values.size, roughness: values.roughness, frame: frame, version: values.version)
        let field: CIImage
        do {
            if values.version == GrainValues.v4Version {
                // ADR-103 follow-up: v4's unbounded field, generated for each region on the GPU (or by its bit-identical CPU twin).
                field = try grainFieldImageV4(spec, extent: image.extent, frame: frame, kernels: kernels)
            } else {
                let request = GrainFieldRequest(spec: spec, originX: frame.originX, originY: frame.originY, extentMinX: Int(image.extent.minX.rounded()),
                                                extentMaxY: Int(image.extent.maxY.rounded()), store: storeField)
                field = try GrainFieldProcessor.apply(withExtent: image.extent, inputs: nil, arguments: [GrainFieldProcessor.requestKey: request])
            }
        } catch {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the grain field could not be built")
        }
        let output: CIImage?
        switch values.version {
        case GrainValues.legacyVersion:
            output = kernels.grainApply.apply(extent: image.extent, arguments: [image, field, vector(GrainOperator(values).kernelParameters)])
        case GrainValues.v4Version:
            output = kernels.grainApplyV4.apply(extent: image.extent, arguments: [image, field, vector(GrainOperatorV4(values).kernelParameters),
                                                                                   vector(GrainOperatorV4.kernelLuminance)])
        default:
            throw PhotoError(.unsupportedOperation, retryability: .permanent, safeDiagnostic: "grain version \(values.version) is not rendered by this build")
        }
        guard let output else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the grain kernel could not be applied")
        }
        return output
    }

    /// The field image of grain v4 for an image of `extent` at `frame`'s place: one float32 channel, the unbounded `F`.
    static func grainFieldImageV4(_ spec: GrainFieldSpec, extent: CGRect, frame: EffectsFrame, kernels: PhotoImagingKernels?) throws -> CIImage {
        let request = GrainFieldV4Request(spec: spec, originX: frame.originX, originY: frame.originY, extentMinX: Int(extent.minX.rounded()),
                                          extentMaxY: Int(extent.maxY.rounded()), gpu: kernels?.grainFieldV4)
        return try GrainFieldV4Processor.apply(withExtent: extent, inputs: nil, arguments: [GrainFieldV4Processor.requestKey: request])
    }
}
