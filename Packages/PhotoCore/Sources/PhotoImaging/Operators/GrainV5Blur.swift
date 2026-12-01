import CoreImage
import Foundation
import PhotoDomain

/// Grain v5's blur-mix (G12, `grain_u.blur_rgb` and `GrainOp.apply`): for Size > 30 and Amount > 0, before the grain,
/// `rgb ← (1 − w_b)·rgb + w_b·G_σb ∗ rgb`, per channel in linear Rec.2020 (the graph's working space), a separable
/// Gaussian with `gauss_taps(σ_b)` (`r_b = ⌈3σ_b⌉ + 1 ≤ 15`), horizontal pass first.
///
/// Borders: real neighbours inside the output frame; numpy's `symmetric` mirror (the edge pixel repeated: `x[−1] = x[0]`)
/// only at the **output frame's** edges, never at a tile, band or region edge (those need a halo of `r_b` real pixels:
/// ``GrainV5Model/blurHalo``). On a reduced surface (step > 1) the blur runs at `σ_b/step` render pixels (D-G1).
public enum GrainV5Blur {
    /// numpy `symmetric` padding index for any distance (period 2N): `−1 → 0`, `N → N − 1`.
    public static func mirror(_ index: Int, _ count: Int) -> Int {
        let period = 2 * count
        let m = ((index % period) + period) % period
        return m < count ? m : period - 1 - m
    }

    /// The Float64 reference of `blur_rgb` on a whole frame (`rgb` row-major, 3 values per pixel): numpy-`symmetric` pad
    /// by r on both axes, the horizontal pass over every padded row, then the vertical pass; taps ascending.
    public static func blur(_ rgb: [Double], width: Int, height: Int, taps: [Double]) -> [Double] {
        let r = (taps.count - 1) / 2
        let paddedHeight = height + 2 * r
        var horizontal = [Double](repeating: 0, count: paddedHeight * width * 3)
        for pr in 0..<paddedHeight {
            let source = mirror(pr - r, height)
            for x in 0..<width {
                for c in 0..<3 {
                    var sum = 0.0
                    for j in 0..<taps.count { sum += taps[j] * rgb[(source * width + mirror(x + j - r, width)) * 3 + c] }
                    horizontal[(pr * width + x) * 3 + c] = sum
                }
            }
        }
        var output = [Double](repeating: 0, count: width * height * 3)
        for y in 0..<height {
            for x in 0..<width {
                for c in 0..<3 {
                    var sum = 0.0
                    for j in 0..<taps.count { sum += taps[j] * horizontal[((y + j) * width + x) * 3 + c] }
                    output[(y * width + x) * 3 + c] = sum
                }
            }
        }
        return output
    }

    /// The Float64 reference of the mix on a whole frame: `(1 − w_b)·rgb + w_b·blur(rgb)` (the input when w_b = 0).
    public static func mix(_ rgb: [Double], width: Int, height: Int, plan: GrainV5Plan) -> [Double] {
        guard plan.blurWeight > 0 else { return rgb }
        let blurred = blur(rgb, width: width, height: height, taps: GrainV5Model.gaussianTaps(sigma: plan.blurSigma))
        let w = plan.blurWeight
        return zip(rgb, blurred).map { (1 - w) * $0 + w * $1 }
    }

    /// The Float64 reference of the whole operator on a whole frame (`rgb` linear Rec.2020, the frame `width × height`
    /// at full resolution, lattice at absolute frame pixels): blur-mix, field, gain. Amount 0 returns the input.
    public static func render(_ rgb: [Double], width: Int, height: Int, model: GrainV5Model, seed: UInt32) -> [Double] {
        guard !model.isIdentity else { return rgb }
        let plan = model.plan
        let mixed = mix(rgb, width: width, height: height, plan: plan)
        let spec = GrainFieldSpec(seed: seed, size: model.size, roughness: model.roughness, frame: .whole(imageWidth: width, imageHeight: height), version: 5)
        let field = GrainFieldV5.values(spec, plan: plan, x: 0, y: 0, width: width, height: height)
        let operation = GrainOperatorV5(plan)
        var output = [Double](repeating: 0, count: mixed.count)
        for index in 0..<(width * height) {
            let out = operation.apply((mixed[index * 3], mixed[index * 3 + 1], mixed[index * 3 + 2]), unboundedField: field[index])
            (output[index * 3], output[index * 3 + 1], output[index * 3 + 2]) = out
        }
        return output
    }
}

extension DevelopGraph {
    /// Up to 32 taps (r ≤ 15) as eight float4 uniforms.
    static func grainV5TapVectors(_ taps: [Double]) -> [CIVector] {
        var padded = taps.map { Float($0) }
        padded += [Float](repeating: 0, count: 32 - padded.count)
        return (0..<8).map { vector(Array(padded[(4 * $0)..<(4 * $0 + 4)])) }
    }

    /// The blur-mix of grain v5 on the GPU (`trGrainV5BlurH`, then `trGrainV5BlurV` with the mix), both passes at
    /// ``PhotoImagingKernels/rgbHandoffFormat`` (the inter-pass image is RGBAf in Develop too). The input when inactive.
    /// Each pass reads `r` real pixels beyond its own through its region of interest; the mirror sits at the output frame's
    /// edges only (uniforms from `frame` and the image's extent).
    static func grainV5BlurMix(_ image: CIImage, plan: GrainV5Plan, frame: EffectsFrame, kernels: GrainV5Kernels) throws(PhotoError) -> CIImage {
        try grainV5BlurPasses(image, plan: plan, frame: frame, kernels: kernels)?.mixed ?? image
    }

    /// Both passes' images (the horizontal pass and the mixed output); nil when the blur-mix is inactive.
    static func grainV5BlurPasses(_ image: CIImage, plan: GrainV5Plan, frame: EffectsFrame, kernels: GrainV5Kernels) throws(PhotoError)
        -> (horizontal: CIImage, mixed: CIImage)? {
        guard plan.blurWeight > 0 else { return nil }
        // The output frame's axes: with a quarter turn, its x axis is the crop frame's y axis.
        let swaps = frame.dihedral.swapsAxes
        let tapsH = plan.blurTaps(step: swaps ? frame.stepY : frame.stepX), tapsV = plan.blurTaps(step: swaps ? frame.stepX : frame.stepY)
        guard tapsH.count <= 32, tapsV.count <= 32 else {
            throw PhotoError(.invalidInput, retryability: .permanent, safeDiagnostic: "the grain blur is wider than its kernel allows")
        }
        let rH = (tapsH.count - 1) / 2, rV = (tapsV.count - 1) / 2
        let extent = image.extent
        let minX = Int(extent.minX.rounded()), maxY = Int(extent.maxY.rounded())
        // Output-frame column of a pixel: floor(x) + (originX − minX); row (top-down): (originY + maxY − 1) − floor(y).
        let geometryH = CIVector(x: CGFloat(frame.originX - minX), y: CGFloat(frame.outputWidth), z: CGFloat(rH), w: 0)
        let geometryV = CIVector(x: CGFloat(frame.originY + maxY - 1), y: CGFloat(frame.outputHeight), z: CGFloat(rV), w: 0)
        let weights = vector([Float(plan.blurWeight), Float(1 - plan.blurWeight), 0, 0])
        guard let horizontal = kernels.blurHorizontal.apply(
                extent: extent, roiCallback: { _, rect in rect.insetBy(dx: CGFloat(-rH), dy: 0) },
                arguments: [image, geometryH] + grainV5TapVectors(tapsH)),
              let mixed = kernels.blurVertical.apply(
                extent: extent, roiCallback: { index, rect in index == 0 ? rect.insetBy(dx: 0, dy: CGFloat(-rV)) : rect },
                arguments: [horizontal, image, geometryV, weights] + grainV5TapVectors(tapsV))
        else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the grain blur kernel could not be applied")
        }
        return (horizontal, mixed)
    }
}
