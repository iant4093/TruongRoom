import CoreImage
import Foundation
import PhotoDomain

/// Where the optical vignetting correction runs (S17 brief section 4, **E-VIG**; graph v3's
/// `lensVignette` slot). The one switch between the two routes; everything else reads it.
///
/// - **Route B** (`gainOnMaterializedSurface`): a pointwise gain on the materialized linear surface,
///   after Apple's rendering and before `[look]` and `exposure`. No re-decode while dragging; works
///   for every provider. Exact when the provider's output scales linearly with exposure over the
///   corner-gain range (E-VIG step 1: max deviation ≤ 0.05 EV on unclipped pixels, 0…+2 EV).
/// - **Route A** (`providerLinearSpace`): the same gain as CIRAWFilter's `linearSpaceFilter`, before
///   Apple's tone. It changes the decode, so it is a provider-stage setting that must be recorded in
///   the decode configuration (``LensVignetteDecode``; dragging then re-decodes like white balance).
///   Phase 1 builds the filter and the record; wiring the record into `DecodeConfig` and the
///   provider's `configuredFilter` is done only if E-VIG selects A (it changes shared decode code and
///   every cache key of photos with lens vignetting, so it is not wired speculatively).
///
/// **E-VIG has not run** (phase 1). Route B is selected provisionally; the measurement and its
/// predeclared gates are in `Evidence/2026-10-03-S17b/phase2-measurements.md`. If step 1 fails,
/// switch ``selected`` to A (final render) — the brief's "B as the labeled drag approximation" is
/// then the provider drag path. Under B the analysis node still reads the uncorrected surface; the
/// move to `analysisVersion` 3 (C17-2) is part of the E-VIG decision and is not made here.
public enum LensVignettingRoute: String, Sendable, Hashable, CaseIterable {
    case gainOnMaterializedSurface = "B"
    case providerLinearSpace = "A"

    /// The route of this build (provisional until E-VIG).
    public static let selected: LensVignettingRoute = .gainOnMaterializedSurface

    public var label: String {
        switch self {
        case .gainOnMaterializedSurface: "gain on the materialized surface (route B)"
        case .providerLinearSpace: "provider linear space (route A)"
        }
    }
}

/// The vignetting kernel (`trLensVignette`, `Shaders/TROpticsKernels.ci.metal`); nil when the
/// library has no S17b section (a vignetting node then fails with a typed error).
public struct LensVignettingKernels: Sendable {
    let gain: CIColorKernel

    init?(metallibData data: Data) {
        guard let gain = try? CIColorKernel(functionName: "trLensVignette", fromMetalLibraryData: data, outputPixelFormat: PhotoImagingKernels.rgbHandoffFormat) else { return nil }
        self.gain = gain
    }
}

/// The float32 uniforms of `trLensVignette` (see the kernel's comment): the surface → S mapping
/// and the profile and manual models of ``LensVignetteModel`` (Float64 there; float32 here, so a
/// test can bound the difference: the gain is smooth, the error stays below 1e-5 relative).
public struct LensVignetteUniforms: Sendable, Hashable {
    public let place: [Float]
    public let scale: [Float]
    public let profileCenter: [Float]
    public let profileTerms: [Float]
    public let profileExtra: [Float]
    public let manualCenter: [Float]
    public let manualExtra: [Float]

    /// - `model`: on the full-resolution source S.
    /// - `extentMinX/Y`: the input image's extent origin (Core Image, bottom-left).
    /// - `surface`: which part of the source the image holds and at what scale.
    public init(model: LensVignetteModel, surface: GeometrySurface, extentMinX: Double, extentMinY: Double) {
        let sx = Double(surface.surfaceWidth) / Double(max(1, surface.sourceWidth))
        let sy = Double(surface.surfaceHeight) / Double(max(1, surface.sourceHeight))
        place = [Float(extentMinX), Float(extentMinY), Float(surface.imageHeight), 0]
        scale = [Float(surface.originX), Float(surface.originY), Float(1 / sx), Float(1 / sy)]
        if let profile = model.profile {
            profileCenter = [Float(profile.normalization.center.x), Float(profile.normalization.center.y), Float(profile.normalization.scaleX),
                             Float(profile.normalization.scaleY)]
            profileTerms = [Float(profile.a1), Float(profile.a2), Float(profile.a3), profile.clampsRadius ? 1 : 0]
            profileExtra = [Float(profile.strength), 1, Float(LensVignetteModel.minimumDenominator), 0]
        } else {
            profileCenter = [0, 0, 0, 0]
            profileTerms = [0, 0, 0, 0]
            profileExtra = [0, 0, Float(LensVignetteModel.minimumDenominator), 0]
        }
        if let manual = model.manual {
            manualCenter = [Float(manual.center.x), Float(manual.center.y), Float(manual.inverseHalfDiagonal), Float(manual.cornerEV)]
            manualExtra = [Float(manual.exponent), 1, 0, 0]
        } else {
            manualCenter = [0, 0, 0, 0]
            manualExtra = [0, 0, 0, 0]
        }
    }

    /// What the kernel computes at a destination coordinate (Core Image, pixel centre), in
    /// float32, statement for statement (tests compare it with the Float64 model).
    public func kernelGain(destinationX: Float, destinationY: Float) -> Float {
        let xs = destinationX - place[0] + scale[0]
        let ys = place[2] - (destinationY - place[1]) + scale[1]
        let px = xs * scale[2], py = ys * scale[3]
        var gain: Float = 1
        if profileExtra[1] > 0.5 {
            let nx = (px - profileCenter[0]) * profileCenter[2], ny = (py - profileCenter[1]) * profileCenter[3]
            var r2 = nx * nx + ny * ny
            if profileTerms[3] > 0.5 { r2 = min(r2, 1) }
            let denominator = max(1 + r2 * (profileTerms[0] + r2 * (profileTerms[1] + r2 * profileTerms[2])), profileExtra[2])
            gain = pow(1 / denominator, profileExtra[0])
        }
        if manualExtra[1] > 0.5 {
            let qx = (px - manualCenter[0]) * manualCenter[2], qy = (py - manualCenter[1]) * manualCenter[2]
            let rho = (qx * qx + qy * qy).squareRoot()
            gain *= exp2(manualCenter[3] * pow(rho, manualExtra[0]))
        }
        return gain
    }

    var vectors: [CIVector] {
        [place, scale, profileCenter, profileTerms, profileExtra, manualCenter, manualExtra].map {
            CIVector(x: CGFloat($0[0]), y: CGFloat($0[1]), z: CGFloat($0[2]), w: CGFloat($0[3]))
        }
    }
}

extension GeometrySurface {
    /// The place of a working image described by a local filter frame (S13/S14): the whole frame at
    /// `scale` surface pixels per source pixel, this image at its origin inside it.
    init(localFrame frame: LocalFilterFrame, image: CIImage) {
        let scale = frame.scale > 0 ? frame.scale : 1
        self.init(
            sourceWidth: max(1, Int((Double(frame.frameWidth) / scale).rounded())), sourceHeight: max(1, Int((Double(frame.frameHeight) / scale).rounded())),
            surfaceWidth: frame.frameWidth, surfaceHeight: frame.frameHeight, originX: frame.originX, originY: frame.originY,
            imageWidth: Int(image.extent.width.rounded()), imageHeight: Int(image.extent.height.rounded())
        )
    }
}

extension DevelopGraph {
    /// Route B of the `lensVignette` slot: `rgb × gain(p)` at each pixel, alpha unchanged, no clamp.
    /// `surface` says where the image sits in S (nil: the image holds the whole source at its own size).
    static func applyLensVignette(
        _ lens: LensCorrectionValues, to image: CIImage, surface: GeometrySurface?, kernels: PhotoImagingKernels?
    ) throws(PhotoError) -> CIImage {
        let place = surface ?? GeometrySurface.whole(imageWidth: Int(image.extent.width), imageHeight: Int(image.extent.height))
        guard let map = lens.opticalMap(sourceWidth: place.sourceWidth, sourceHeight: place.sourceHeight), !map.vignette.isIdentity else {
            return image
        }
        guard let kernel = kernels?.lensVignetting else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: lensVignettingKernelUnavailable)
        }
        let uniforms = LensVignetteUniforms(model: map.vignette, surface: place, extentMinX: image.extent.minX, extentMinY: image.extent.minY)
        guard let output = kernel.gain.apply(extent: image.extent, arguments: [image as Any] + uniforms.vectors.map { $0 as Any }) else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the lens vignetting kernel could not be applied")
        }
        return output
    }

    static let lensVignettingKernelUnavailable = "the lens vignetting kernel is unavailable"
}

/// Route A: the same gain as CIRAWFilter's `linearSpaceFilter` (before Apple's tone). The image
/// the provider hands the filter is in the **sensor** frame (unoriented) at the decode's scale; the
/// model is therefore built for the sensor (orientation `up`, sensor size) and placed by the image's
/// own extent. Whether the provider's linear image is exactly that (frame, scale, extent origin) is
/// E-VIG step 0, measured before the route can be selected.
public final class LensVignetteLinearFilter: CIFilter, @unchecked Sendable {
    @objc public dynamic var inputImage: CIImage?
    private let model: LensVignetteModel
    private let sensorWidth: Int
    private let sensorHeight: Int
    private let kernel: LensVignettingKernels

    public init?(values: LensCorrectionValues, sensorWidth: Int, sensorHeight: Int, kernels: PhotoImagingKernels?) {
        guard let kernel = kernels?.lensVignetting,
              let sensorValues = LensVignetteLinearFilter.sensorFrame(values),
              let map = sensorValues.opticalMap(sourceWidth: sensorWidth, sourceHeight: sensorHeight), !map.vignette.isIdentity
        else { return nil }
        model = map.vignette
        self.sensorWidth = sensorWidth
        self.sensorHeight = sensorHeight
        self.kernel = kernel
        super.init()
    }

    required init?(coder: NSCoder) { nil }

    /// The values with the resolution carried to the sensor frame (orientation `up`).
    static func sensorFrame(_ values: LensCorrectionValues) -> LensCorrectionValues? {
        guard let resolved = values.profile.resolved else { return values }
        guard let sensor = try? LensProfileResolution(
            centerX: resolved.centerX, centerY: resolved.centerY, distortion: resolved.distortion, tca: resolved.tca, vignetting: resolved.vignetting,
            flags: resolved.flags, imageCrop: resolved.imageCrop, orientation: .up, realFocal: resolved.realFocal
        ), let profile = try? LensProfileValues(
            enabled: values.profile.enabled, profile: values.profile.profile, resolved: sensor, scales: values.profile.scales,
            selection: values.profile.selection, shot: values.profile.shot
        ) else { return nil }
        return LensCorrectionValues(profile: profile, manual: values.manual)
    }

    public override var outputImage: CIImage? {
        guard let inputImage else { return nil }
        let extent = inputImage.extent
        guard extent.width > 0, extent.height > 0, !extent.isInfinite else { return inputImage }
        let surface = GeometrySurface(
            sourceWidth: sensorWidth, sourceHeight: sensorHeight, surfaceWidth: Int(extent.width.rounded()), surfaceHeight: Int(extent.height.rounded()),
            originX: 0, originY: 0, imageWidth: Int(extent.width.rounded()), imageHeight: Int(extent.height.rounded())
        )
        let uniforms = LensVignetteUniforms(model: model, surface: surface, extentMinX: extent.minX, extentMinY: extent.minY)
        return kernel.gain.apply(extent: extent, arguments: [inputImage as Any] + uniforms.vectors.map { $0 as Any })
    }
}

/// Route A's record for the decode configuration: the lens operations whose vignetting the provider
/// applies. Encoded only when route A is selected (never under route B, so no existing
/// configuration hash changes). Not yet a `DecodeConfig` field (see ``LensVignettingRoute``).
public struct LensVignetteDecode: Sendable, Hashable, Encodable {
    public let values: LensCorrectionValues

    public init?(_ values: LensCorrectionValues) {
        guard !values.isVignettingIdentity else { return nil }
        self.values = values
    }

    enum CodingKeys: String, CodingKey {
        case manual, profile, route
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(LensManualOperationElement.Parameters(values.manual), forKey: .manual)
        try container.encode(LensProfileParameters(values.profile), forKey: .profile)
        try container.encode(LensVignettingRoute.providerLinearSpace.rawValue, forKey: .route)
    }
}
