import CoreImage
import Foundation
import PhotoDomain

// ADR-140: the scene stage's node values, its scene-tap input, its kernels and its executor (packet P0's scaffold, filled by
// packet P3c). The stage multiplies its input per linear-ProPhoto channel by VG-1's ratio R (plan §2, §3.1); the CPU
// reference is SceneVignette.swift, the kernels Shaders/TRSceneKernels.ci.metal. Which graph line compiles a scene-stage
// node, and which renders pass the scene tap, belong to the render plumbing (packets P1/P3b/P5).

/// The values of one scene-stage node: the version-2 post-crop vignette (VG-1), the recipe's exposure in hundredths of an EV
/// (R carries 2^E inside, DESIGN §5.5), and the crop, perspective and lens values whose output frame O the vignette is
/// defined on (the stage runs before the geometry node, so it maps each pixel S → O, lens distortion included;
/// ``SceneForwardMap``).
public struct SceneStageValues: Sendable, Hashable {
    public let vignette: VignetteValues
    public let exposureHundredths: Int
    public let crop: CropValues
    public let perspective: PerspectiveValues
    public let lens: LensCorrectionValues

    public init(vignette: VignetteValues, exposureHundredths: Int, crop: CropValues = .identity, perspective: PerspectiveValues = .identity,
                lens: LensCorrectionValues = .identity) {
        self.vignette = vignette
        self.exposureHundredths = exposureHundredths
        self.crop = crop
        self.perspective = perspective
        self.lens = lens
    }

    /// E in EV.
    public var exposure: Double { Double(exposureHundredths) / 100 }
}

/// The scene tap X₀ paired with the working image: a second output of the recipe's own decode configuration (boost 0, gamut
/// mapping off), oriented and scaled like the render, in the working image's pixel space and extent (plan §5.1–§5.2).
/// X₀ = `hi` + `lo`: a half-float surface (Develop) passes `lo` nil (its values are exactly half), a float32 materialization
/// (export) passes the pair hi = half(v), lo = v − hi, because Core Image hands an image to a kernel's sampler at half
/// precision. A reconstructible cache, never authoritative; `identity` is the decode identity plus `sceneTap/1`
/// (plan §5.5). Without it a scene-stage node takes the labelled oracle form (plan §5.3), never a silent skip.
public struct SceneStageInput {
    public let hi: CIImage
    public let lo: CIImage?
    public let identity: String

    public init(hi: CIImage, lo: CIImage?, identity: String) {
        self.hi = hi
        self.lo = lo
        self.identity = identity
    }
}

/// The scene stage's Core Image kernels (`Shaders/TRSceneKernels.ci.metal`); nil when the library has no ADR-140 section
/// (a scene-stage node then fails with a typed error; the other kernels keep working).
struct SceneStageKernels: Sendable {
    /// VG-1 ratio form (with the scene tap).
    let sceneVignette: CIKernel
    /// VG-1 oracle form (no scene data).
    let sceneVignetteOracle: CIKernel

    /// ADR-143: loaded with ``PhotoImagingKernels/rgbHandoffFormat``, so the stage's scene-linear RGB output stays float32 in
    /// the Develop (half) context too (a default-format kernel's output is stored at the context's working format). Each
    /// function is loaded with this one format only.
    init?(metallibData data: Data) {
        guard let ratio = try? CIKernel(functionName: "trSceneVignette", fromMetalLibraryData: data, outputPixelFormat: PhotoImagingKernels.rgbHandoffFormat),
              let oracle = try? CIKernel(functionName: "trSceneVignetteOracle", fromMetalLibraryData: data,
                                         outputPixelFormat: PhotoImagingKernels.rgbHandoffFormat)
        else { return nil }
        sceneVignette = ratio
        sceneVignetteOracle = oracle
    }
}

/// The diagnostic of a scene-stage node this build cannot render.
let sceneStageUnavailable = "the scene stage (ADR-140 post-crop vignette version 2) is not available in this build"

/// The kernel arguments of one scene-stage node, all from the CPU reference's constants (Float32).
struct SceneStageUniforms {
    let toProPhoto: [[Float]]
    let toRec2020: [[Float]]
    let source: [[Float]]
    let forward: [[Float]]
    let gridScale: [Float]
    let gridSize: [Float]
    let gridTexels: [Float]
    let gridWidth: Int
    let gridHeight: Int
    let scene: [Float]
    let shape: [Float]
    let dark: [Float]
    let bright: [Float]
    let limits: [Float]
    let lTexels: [Float]
    let featherTexels: [Float]

    init(_ values: SceneStageValues, forward map: SceneForwardMap) {
        let op = SceneVignetteOperator(values.vignette)
        let scene = ToneProcessV3Tables.Scene.self, vg = ToneProcessV3Tables.VG1.self
        func rows(_ m: [[Double]]) -> [[Float]] { m.map { [Float($0[0]), Float($0[1]), Float($0[2]), 0] } }
        toProPhoto = rows(SceneColor.rec2020ToProPhoto)
        toRec2020 = rows(SceneColor.prophotoToRec2020)
        let rows = map.rows
        source = rows.source
        forward = rows.output
        gridScale = rows.gridScale
        gridSize = rows.gridSize
        if let grid = map.displacement {
            gridTexels = grid.texels
            gridWidth = grid.columns
            gridHeight = grid.rows
        } else {
            gridTexels = [0, 0, 0, 0]
            gridWidth = 1
            gridHeight = 1
        }
        self.scene = [Float(exp2(scene.kappa)), Float(scene.b), Float(scene.beta), Float(exp2(values.exposure))]
        let radius = op.radiusShape(width: Double(map.outputWidth), height: Double(map.outputHeight))
        shape = [radius.superellipse ? 1 : 0, Float(radius.parameter), Float(op.gamma), Float(op.amount < 0 ? -1 : op.amount > 0 ? 1 : 0)]
        let highlightsOn = op.highlights > 0 && op.style != 3
        dark = [Float(op.k), Float(highlightsOn ? op.highlights / 100 * vg.highlightsAh : 0), Float(vg.highlightsS0), Float(1 / vg.highlightsDs)]
        let c = op.amount > 0 ? vg.brightC100 * pow(op.amount / 100, vg.brightEta) : 0
        bright = [Float(c), Float(vg.brightAlpha), Float(vg.brightSW), Float(0.98 * vg.brightSW)]
        limits = [Float(SceneVignetteOperator.gainFloor), Float(SceneVignetteOperator.blackLimit), Float(SceneResponse.knotS[0]),
                  Float(SceneResponse.logFloor)]
        lTexels = Self.texels(SceneResponse.knotL)
        featherTexels = Self.texels(op.featherTable)
    }

    /// `(hi, lo, 0, 1)` per value: hi rounded to half precision, lo = value − hi (the S11/S18 table convention).
    static func texels(_ values: [Double]) -> [Float] {
        var out = [Float](repeating: 0, count: values.count * 4)
        for (index, value) in values.enumerated() {
            let single = Float(value), high = Float(Float16(single))
            out[index * 4] = high
            out[index * 4 + 1] = single - high
            out[index * 4 + 3] = 1
        }
        return out
    }
}

extension DevelopGraph {
    /// The scene stage's executor: `out = in × R` per linear-ProPhoto channel (plan §2). With `scene` the ratio form
    /// (`trSceneVignette`); without it the labelled oracle form (`trSceneVignetteOracle`, plan §5.3; the frame label is the
    /// caller's, ``FrameApproximation/sceneStageFallback``). `frame` is the stage image's pixel space before the geometry
    /// node (nil: the image is the whole source at its own size). Amount 0 never reaches here (no node). Color Priority and
    /// Paint Overlay are refused (ADR-140 Q6).
    static func applySceneStage(
        _ values: SceneStageValues, to image: CIImage, scene: SceneStageInput?, frame: EffectsFrame?, kernels: PhotoImagingKernels?
    ) throws(PhotoError) -> CIImage {
        guard !values.vignette.usesUnsupportedStyle else {
            throw PhotoError(.unsupportedOperation, retryability: .permanent, safeDiagnostic: VignetteValues.unsupportedStyleDiagnostic)
        }
        guard let stage = kernels?.sceneStage else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: sceneStageUnavailable)
        }
        guard !image.extent.isInfinite, !image.extent.isEmpty else {
            throw PhotoError(.invalidInput, retryability: .permanent, safeDiagnostic: "the scene stage has no usable image extent")
        }
        let frame = frame ?? defaultEffectsFrame(for: image)
        guard frame.isValid,
              let map = SceneForwardMap(crop: values.crop, perspective: values.perspective, lens: values.lens, frame: frame, extent: image.extent)
        else {
            throw PhotoError(.invalidInput, retryability: .permanent, safeDiagnostic: "the scene stage has no usable output frame")
        }
        let u = SceneStageUniforms(values, forward: map)
        func vector(_ v: [Float]) -> CIVector { CIVector(x: CGFloat(v[0]), y: CGFloat(v[1]), z: CGFloat(v[2]), w: CGFloat(v[3])) }
        let lTable = CameraLookTextures.image(u.lTexels, width: u.lTexels.count / 4, height: 1)
        let feather = CameraLookTextures.image(u.featherTexels, width: u.featherTexels.count / 4, height: 1)
        let grid = CameraLookTextures.image(u.gridTexels, width: u.gridWidth, height: u.gridHeight)
        let tables = CGRect(x: 0, y: 0, width: max(81, u.gridWidth), height: max(1, u.gridHeight))
        let common: [Any] = (u.toProPhoto + u.toRec2020 + u.source + u.forward).map(vector)
            + [u.gridScale, u.gridSize, u.scene, u.shape, u.dark, u.bright, u.limits].map(vector)
        let output: CIImage?
        if let scene {
            let lo = scene.lo ?? CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0)).cropped(to: image.extent)
            // Pointwise: each output pixel reads the stage input and X₀ at itself, and the tables at fixed texels.
            output = stage.sceneVignette.apply(
                extent: image.extent, roiCallback: { index, rect in index <= 2 ? rect : tables },
                arguments: [image, scene.hi.samplingNearest(), lo.samplingNearest(), lTable, feather, grid] + common
            )
        } else {
            output = stage.sceneVignetteOracle.apply(
                extent: image.extent, roiCallback: { index, rect in index == 0 ? rect : tables },
                arguments: [image, lTable, feather, grid] + common
            )
        }
        guard let output else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the scene-stage kernel could not be applied")
        }
        return output
    }
}
