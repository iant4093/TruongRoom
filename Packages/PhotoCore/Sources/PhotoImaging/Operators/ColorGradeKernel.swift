import CoreImage
import Foundation
import PhotoDomain

/// The executor of the S12 graph node (OP-GRADE-1) through the Core Image kernel `trColorGrade`
/// (`Shaders/TRGradeKernels.ci.metal`). A missing kernel library is an error
/// (`resourceUnavailable`), never a skipped operation.
extension DevelopGraph {
    static let colorGradeKernelUnavailable = "the color grading kernel is unavailable"

    /// OP-GRADE-1 v1: `trColorGrade` with the pivot and half widths, the four resolved chroma
    /// offsets and the four lightness offsets (``ColorGradeOperator/kernelParameters``).
    static func applyColorGrade(_ values: ColorGradeValues, to image: CIImage, kernels: PhotoImagingKernels?) throws(PhotoError) -> CIImage {
        guard let kernels else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: colorGradeKernelUnavailable)
        }
        let p = ColorGradeOperator(values).kernelParameters
        let arguments: [Any] = [image, vector(p.tone), vector(p.chroma0), vector(p.chroma1), vector(p.luminance)]
        guard let output = kernels.colorGrade.apply(extent: image.extent, arguments: arguments) else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the color grading kernel could not be applied")
        }
        return output
    }
}
