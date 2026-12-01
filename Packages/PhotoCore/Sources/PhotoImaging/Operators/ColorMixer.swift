import Foundation
import PhotoDomain

/// OP-HSL-1 version 1: the CPU reference (Float64) of the HSL color mixer and of the Black &
/// White treatment with its mixer, and the uniforms of the GPU kernel `trColorMixer` (S10–S15
/// operator sheets sections 1.3 and 1.4, with the corrections C-3, C-4, C-5 and C-7).
///
/// **Domain.** The pinned Oklab (``Oklab``) of the working image after the tone curve slot. No
/// formula here claims Lightroom equivalence.
///
/// With the band weights `w_i` at the **input** hue `h` (``HueBands``) and the neutral ramp
/// `n = S(C / 0.04)`:
/// - Hue: `h′ = h + n · Σ w_i · δ_i`, `δ_i = (hue_i/100) · U_i` (positive) or `· D_i`
///   (negative), `U_i, D_i = min(30°, 0.3 · gap)` toward the next or from the previous center.
///   The map never folds: `dh′/dh ≥ 1 − 0.3π ≈ 0.0575`. It can stretch: up to 2.22× for one band
///   (Red −100; Orange +100 is 2.14×) and 3.36× for combinations (ADR-060 item 3; build-time tests).
/// - Saturation: `g = Σ w_i · sat_i/100`; `C′ = C · (1 + g · (g > 0 ? n : 1))` (the ramp
///   protects only boosts).
/// - Luminance: `L′ = L · (1 + 0.3 · n · Σ w_i · lum_i/100)`.
/// - Black & White: `L_g = L · (1 + 0.3 · n · Σ w_i · gray_i/100)`, output `(L_g, 0, 0)`.
///
/// Alpha is unchanged and nothing is clamped. A gray input is unchanged in both treatments.
/// In Black & White the hue, saturation and luminance values are stored but inert; in Color
/// the B&W mix is (operator sheet 0.6). Color with hue = saturation = luminance = 0 has no node.
///
/// E-HSL (ADR-060 item 3): the fold check passed; whether Luminance ±100 and the hue stretch
/// are acceptable awaits a visual review. The constants are the sheet's and are not tuned here.
public struct ColorMixerOperator: Sendable, Hashable {
    public static let neutralChroma = ColorConstantsTable.mixerNeutralChroma
    public static let luminanceGain = ColorConstantsTable.mixerLuminanceGain

    public let mode: MixerMode
    /// `δ_i` in degrees (all 0 in Black & White).
    public let hueDeltas: [Double]
    /// `sat_i / 100` (all 0 in Black & White).
    public let saturation: [Double]
    /// `lum_i / 100` in Color, `gray_i / 100` in Black & White.
    public let lightness: [Double]

    public init(_ values: ColorMixerValues) {
        mode = values.mode
        switch values.mode {
        case .color:
            hueDeltas = HueBands.hueDeltas(values.hue)
            saturation = values.saturation.map { Double($0) / 100 }
            lightness = values.luminance.map { Double($0) / 100 }
        case .grayscale:
            hueDeltas = [Double](repeating: 0, count: HueBand.count)
            saturation = [Double](repeating: 0, count: HueBand.count)
            lightness = values.gray.map { Double($0) / 100 }
        }
    }

    /// `n = S(C / 0.04)`.
    public static func neutralRamp(chroma: Double) -> Double {
        Oklab.smoothstep(chroma / neutralChroma)
    }

    /// `h′ − h` in degrees for a pixel of hue `hue` at ramp `n`.
    public func hueShift(hue: Double, ramp: Double = 1) -> Double {
        ramp * HueBands.blend(hueDeltas, hue: hue)
    }

    /// `C′ / C` for a pixel of hue `hue` at ramp `n`.
    public func chromaScale(hue: Double, ramp: Double) -> Double {
        let gain = HueBands.blend(saturation, hue: hue)
        return 1 + gain * (gain > 0 ? ramp : 1)
    }

    /// `L′ / L` (Color: luminance; Black & White: the mix) for a pixel of hue `hue` at ramp `n`.
    public func lightnessScale(hue: Double, ramp: Double) -> Double {
        1 + Self.luminanceGain * ramp * HueBands.blend(lightness, hue: hue)
    }

    /// One pixel (extended linear Rec.2020).
    public func apply(_ rgb: Oklab.Vector) -> Oklab.Vector {
        let lab = Oklab.lab(fromRGB: rgb)
        let chroma = Oklab.chroma(lab)
        let hue = Oklab.hue(lab)
        let ramp = Self.neutralRamp(chroma: chroma)
        let lightness = lab.x * lightnessScale(hue: hue, ramp: ramp)
        if mode == .grayscale {
            // Black & White is neutral by construction: one value in the three channels. Through the Oklab
            // matrices the channels of (L′, 0, 0) agree only to a few ulps (the rows do not sum to exactly the
            // same number), so the output is the gray that has their luminance.
            let converted = Oklab.rgb(fromLab: Oklab.Vector(lightness, 0, 0))
            let gray = BasicToneCurve.luminance(converted.x, converted.y, converted.z)
            return Oklab.Vector(gray, gray, gray)
        }
        let scale = chromaScale(hue: hue, ramp: ramp)
        let angle = hueShift(hue: hue, ramp: ramp) * Double.pi / 180
        let cosine = cos(angle), sine = sin(angle)
        return Oklab.rgb(fromLab: Oklab.Vector(
            lightness, (lab.y * cosine - lab.z * sine) * scale, (lab.y * sine + lab.z * cosine) * scale
        ))
    }

    /// The uniforms of `trColorMixer` (float32): hue deltas in degrees for bands 0–3 and 4–7,
    /// saturation gains for 0–3 and 4–7, lightness gains for 0–3 and 4–7, and the mode
    /// (0 Color, 1 Black & White).
    public struct KernelParameters: Sendable, Hashable {
        public let hue0: [Float]
        public let hue1: [Float]
        public let saturation0: [Float]
        public let saturation1: [Float]
        public let lightness0: [Float]
        public let lightness1: [Float]
        public let mode: Float
    }

    public var kernelParameters: KernelParameters {
        func half(_ values: [Double], _ start: Int) -> [Float] { (start..<(start + 4)).map { Float(values[$0]) } }
        return KernelParameters(
            hue0: half(hueDeltas, 0), hue1: half(hueDeltas, 4), saturation0: half(saturation, 0), saturation1: half(saturation, 4),
            lightness0: half(lightness, 0), lightness1: half(lightness, 4), mode: mode == .grayscale ? 1 : 0
        )
    }
}
