import Foundation
import PhotoDomain

/// OP-PRESENCE-1 version 1: the CPU reference (Float64) of Saturation and Vibrance and the
/// uniforms of the GPU kernel `trPresence` (S10–S15 operator sheets sections 1.1 and 1.2, with
/// the C¹ Vibrance form of C-8).
///
/// **Domain.** The pinned Oklab (``Oklab``) of the working image after Basic tone. No formula
/// here claims Lightroom equivalence.
///
/// **Stages**, per pixel, at constant Oklab L and hue h:
/// 1. Saturation: `C₁ = C · (1 + s/100)`. At −100 the pixel is exactly neutral.
/// 2. Vibrance: `C₂ = C₁ · (1 + k · (1 − S(C₁ / 0.25)))`, `k = (v/100) · p(h)`, with the skin
///    protection `p(h) = 1 − 0.5 · bump(Δh(h, 50°); 0, 25°)`. For `C₁ ≥ 0.25` Vibrance changes
///    nothing; `dC₂/dC₁ ≥ 0.3125` for `k ≤ 1` and `≥ 0` for `k = −1` (build-time tests).
///
/// Alpha is unchanged and nothing is clamped: an out-of-gamut result has negative channels,
/// which flow on and show in the clipping views (no gamut mapping inside the graph, C-19). A
/// gray input is unchanged for every value. At 0 / 0 the operation has no node.
public struct PresenceOperator: Sendable, Hashable {
    /// Vibrance has no effect at or above this chroma.
    public static let vibranceChroma = ColorConstantsTable.presenceVibranceChroma
    /// The skin protection: center hue, half width (degrees) and depth (tune).
    public static let skinHue = ColorConstantsTable.presenceSkinHue
    public static let skinWidth = ColorConstantsTable.presenceSkinWidth
    public static let skinDepth = ColorConstantsTable.presenceSkinDepth

    /// `s / 100`.
    public let saturation: Double
    /// `v / 100`.
    public let vibrance: Double

    public init(_ values: PresenceValues) {
        saturation = Double(values.saturation) / 100
        vibrance = Double(values.vibrance) / 100
    }

    /// `p(h)`: 0.5 at 50°, 1 at 25° or more from it.
    public static func skinProtection(hue: Double) -> Double {
        1 - skinDepth * Oklab.bump(Oklab.hueDelta(hue, skinHue), center: 0, width: skinWidth)
    }

    /// The factor the chroma `C` of a pixel at `hue` is multiplied by: `C₂ / C`.
    public func chromaScale(chroma: Double, hue: Double) -> Double {
        let c1 = chroma * (1 + saturation)
        let k = vibrance * Self.skinProtection(hue: hue)
        return (1 + saturation) * (1 + k * (1 - Oklab.smoothstep(c1 / Self.vibranceChroma)))
    }

    /// `C → C₂` at a hue.
    public func chroma(_ chroma: Double, hue: Double) -> Double {
        chroma * chromaScale(chroma: chroma, hue: hue)
    }

    /// One pixel (extended linear Rec.2020).
    public func apply(_ rgb: Oklab.Vector) -> Oklab.Vector {
        let lab = Oklab.lab(fromRGB: rgb)
        let scale = chromaScale(chroma: Oklab.chroma(lab), hue: Oklab.hue(lab))
        return Oklab.rgb(fromLab: Oklab.Vector(lab.x, lab.y * scale, lab.z * scale))
    }

    /// The uniform of `trPresence` (float32): `(s/100, v/100, 0, 0)`.
    public var kernelParameters: [Float] { [Float(saturation), Float(vibrance), 0, 0] }
}
