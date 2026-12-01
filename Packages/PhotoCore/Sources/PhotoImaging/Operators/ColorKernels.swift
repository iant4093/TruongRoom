import CoreImage
import Foundation
import PhotoDomain

/// The executors of the S10 graph nodes (OP-PRESENCE-1, OP-HSL-1) through the Core Image kernels
/// `trPresence` and `trColorMixer` (`Shaders/TRColorKernels.ci.metal`). A missing kernel
/// library is an error (`resourceUnavailable`), never a skipped operation.
extension DevelopGraph {
    static let colorKernelsUnavailable = "the color kernels are unavailable"

    /// OP-PRESENCE-1 v1: `trPresence` with `p = (s/100, v/100, 0, 0)`.
    static func applyPresence(_ values: PresenceValues, to image: CIImage, kernels: PhotoImagingKernels?) throws(PhotoError) -> CIImage {
        guard let kernels else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: colorKernelsUnavailable)
        }
        let p = PresenceOperator(values).kernelParameters
        guard let output = kernels.presence.apply(extent: image.extent, arguments: [image, vector(p)]) else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the Presence kernel could not be applied")
        }
        return output
    }

    /// OP-HSL-1 v1: `trColorMixer` with the sign-resolved hue deltas (degrees), saturation and
    /// lightness gains for bands 0–3 and 4–7, and the mode.
    static func applyColorMixer(_ values: ColorMixerValues, to image: CIImage, kernels: PhotoImagingKernels?) throws(PhotoError) -> CIImage {
        guard let kernels else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: colorKernelsUnavailable)
        }
        let p = ColorMixerOperator(values).kernelParameters
        let arguments: [Any] = [
            image, vector(p.hue0), vector(p.hue1), vector(p.saturation0), vector(p.saturation1), vector(p.lightness0), vector(p.lightness1),
            NSNumber(value: p.mode),
        ]
        guard let output = kernels.colorMixer.apply(extent: image.extent, arguments: arguments) else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the color mixer kernel could not be applied")
        }
        return output
    }

    /// A float4 uniform from four values.
    static func vector(_ values: [Float]) -> CIVector {
        CIVector(x: CGFloat(values[0]), y: CGFloat(values[1]), z: CGFloat(values[2]), w: CGFloat(values[3]))
    }
}
