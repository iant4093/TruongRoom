import CoreImage
import Foundation
import PhotoDomain

/// ADR-144 item 1(a): `presence` version 2 (vibrance v2). The CPU reference (Float64) and the uniforms of the GPU kernel
/// `trPresenceV2` (`Shaders/TRPresenceV2Kernels.ci.metal`). Plan: TestWork/adr144-plan/PLAN.md §3.1; port spec:
/// research/vibrance.md §1–3.
///
/// **Vibrance > 0** is the frozen lab model VP-b's positive branch (VP-b⁺, `frozen_vib7.json`), a pointwise HSV-power
/// form in **linear ProPhoto** (ROMM, D50). The working image (extended linear Rec.2020) goes to ProPhoto through
/// ``CurveV2Domain/rec2020ToProPhoto`` (the analytic export matrix, as toneCurve v2) and back through
/// ``CurveV2Domain/proPhotoToRec2020``. Per pixel, with `x′ = (v/100)^gp`:
/// - HSV of the ProPhoto value (ties in r, g, b order; `s` clipped to [0, 1]); the skin bump
///   `B(h) = 1 − v_dp·(1 − S(dist/v_wb))`, `dist` the circular distance to `v_hs`; the periodic linear hue gain `G(h)`
///   over the nodes at 0, 60, …, 300;
/// - `Vt = v_V0p·(1 − s)^v_ep·B·G`, `s₂ = 1 − (1 − s)^exp(x′·Vt)`, rebuilt at the same hue and value by the closed form
///   `out_c = V − (s₂/s)(V − c)` (equal to the lab's `hsv_to_rgb` for `m ≥ 0`);
/// - the luminance re-anchor `out ← out·(Y₀/max(Y₁, 1e-12))^v_mup` when `Y₁ > 1e-9`, with `YW` at the lab's digits
///   (not ``CurveV2Domain/proPhotoLuminance``). Nothing is clamped: the output may exceed 1.
///
/// **D-V2 (declared deviation, outside the lab's domain; ruling Q3):** a pixel whose ProPhoto value has a negative
/// channel or no positive channel passes unchanged (the lab would clamp the negative channel to 0, or return NaN when
/// `Y₀ < 0`). The rule is continuous at the boundary (at `m = 0`: `s = 1`, `s₂ = 1`, out = in). A neutral pixel
/// (`s = 0`) is unchanged too. ``isOutsideLabDomain(proPhoto:)`` reports the first case, for the real-photo count (FR-V3).
///
/// **D-V1 (composition, declared untested against Lightroom; ruling Q2):** at Vibrance > 0 the order is VP-b⁺, then
/// v1's Saturation stage (``PresenceOperator`` with Vibrance 0) in the slot of the lab's own Saturation stage, so VP-b⁺
/// always sees an image at Saturation 0 as in its fit. At Vibrance ≤ 0 version 2 is version 1 exactly (same maths, same
/// kernel, same uniforms).
public struct PresenceV2Operator: Sendable, Hashable {
    typealias Table = ProcessBump2Tables.Vibrance

    /// The values (Saturation and Vibrance, −100…100).
    public let values: PresenceValues
    /// `x′ = (v/100)^gp` for Vibrance > 0, else 0 (VP-b⁺ is not applied).
    public let slider: Double

    public init(_ values: PresenceValues) {
        self.values = values
        slider = Self.slider(vibrance: values.vibrance)
    }

    /// `x′ = (v/100)^gp` (0 for v ≤ 0).
    public static func slider(vibrance: Int) -> Double {
        vibrance > 0 ? pow(Double(vibrance) / 100, Table.gp) : 0
    }

    /// Whether VP-b⁺ runs (Vibrance > 0). Otherwise the operation is version 1's.
    public var usesVibrancePositive: Bool { values.vibrance > 0 }

    /// The v1 operator these values render with at Vibrance ≤ 0.
    public var versionOne: PresenceOperator { PresenceOperator(values) }

    /// v1's Saturation stage (Vibrance 0), applied after VP-b⁺ at Vibrance > 0; nil at Saturation 0.
    public var saturationStage: PresenceOperator? {
        values.saturation == 0 ? nil : PresenceOperator(values.with(.vibrance, 0))
    }

    /// One pixel (extended linear Rec.2020).
    public func apply(_ rgb: Oklab.Vector) -> Oklab.Vector {
        guard usesVibrancePositive else {
            // Version 1 exactly; at 0 / 0 the graph has no node, and the v1 maths is the identity only up to rounding.
            return values.isRenderIdentity ? rgb : versionOne.apply(rgb)
        }
        let vibrant = Self.vibrancePositive(rec2020: rgb, slider: slider)
        return saturationStage?.apply(vibrant) ?? vibrant
    }

    // MARK: VP-b⁺

    /// Inside the lab's domain: every ProPhoto channel ≥ 0 and the maximum > 0 (then `Y₀ = YW·rgb > 0`, every YW entry
    /// being positive). False for a non-finite value.
    public static func isInsideLabDomain(proPhoto p: Oklab.Vector) -> Bool {
        min(p.x, p.y, p.z) >= 0 && max(p.x, p.y, p.z) > 0 && p.x.isFinite && p.y.isFinite && p.z.isFinite
    }

    /// D-V2 / ruling Q3: the pixel passes unchanged because its ProPhoto value has a negative channel, or no positive
    /// channel (equivalently `Y ≤ 0` once no channel is negative), or is not finite.
    public static func isOutsideLabDomain(proPhoto p: Oklab.Vector) -> Bool { !isInsideLabDomain(proPhoto: p) }

    /// ``isOutsideLabDomain(proPhoto:)`` for a working-space (linear Rec.2020) pixel, converted as the operator does.
    public static func isOutsideLabDomain(rec2020 rgb: Oklab.Vector) -> Bool {
        isOutsideLabDomain(proPhoto: toProPhoto(rgb))
    }

    /// VP-b⁺ on a linear ProPhoto pixel (the lab's own domain; the golden compares here). Returns the input itself when
    /// `slider ≤ 0`, outside the lab domain (D-V2) or for a neutral pixel.
    public static func vibrancePositive(proPhoto p: Oklab.Vector, slider: Double) -> Oklab.Vector {
        changed(proPhoto: p, slider: slider) ?? p
    }

    /// VP-b⁺ on a working-space pixel: Rec.2020 → ProPhoto → VP-b⁺ → Rec.2020; an unchanged pixel is returned bit for bit.
    public static func vibrancePositive(rec2020 rgb: Oklab.Vector, slider: Double) -> Oklab.Vector {
        guard let out = changed(proPhoto: toProPhoto(rgb), slider: slider) else { return rgb }
        return fromProPhoto(out)
    }

    /// The model, or nil when the pixel is unchanged (slider ≤ 0, outside the lab domain, or `s = 0`).
    static func changed(proPhoto p: Oklab.Vector, slider xp: Double) -> Oklab.Vector? {
        guard xp > 0, isInsideLabDomain(proPhoto: p) else { return nil }
        let r = p.x, g = p.y, b = p.z
        let mx = max(r, g, b), mn = min(r, g, b), d = mx - mn
        guard d > 0 else { return nil }
        // cv2lib.hsv: ties resolve in r, g, b order; Python's floor modulo.
        var h: Double
        if mx == r {
            h = pyMod((g - b) / d, 6)
        } else if mx == g {
            h = (b - r) / d + 2
        } else {
            h = (r - g) / d + 4
        }
        h = pyMod(h * 60, 360)
        let s = min(max(d / mx, 0), 1)
        let strength = Table.vV0p * pow(1 - s, Table.vEp) * skinBump(hue: h) * hueGain(hue: h)
        let s2 = 1 - pow(1 - s, exp(xp * strength))
        let ratio = s2 / s
        var out = Oklab.Vector(mx - ratio * (mx - r), mx - ratio * (mx - g), mx - ratio * (mx - b))
        let w = Table.luminanceWeights
        let y0 = r * w[0] + g * w[1] + b * w[2]
        let y1 = out.x * w[0] + out.y * w[1] + out.z * w[2]
        if y1 > Table.yThreshold {
            out *= pow(y0 / max(y1, Table.yFloor), Table.vMup)
        }
        return out
    }

    /// `B(h) = 1 − v_dp·(1 − S(dist/v_wb))`, `dist = |((h − v_hs + 180) mod 360) − 180|`.
    public static func skinBump(hue h: Double) -> Double {
        let dist = abs(pyMod(h - Table.vHs + 180, 360) - 180)
        return 1 - Table.vDp * (1 - smoothstep(dist / Table.vWb))
    }

    /// `G(h)`: periodic linear interpolation of the six hue gains at 0, 60, …, 300 degrees.
    public static func hueGain(hue h: Double) -> Double {
        let t = pyMod(h, 360) / 60
        let whole = t.rounded(.down)
        let i = ((Int(whole) % 6) + 6) % 6
        let f = t - whole
        let nodes = Table.hueGains
        return (1 - f) * nodes[i] + f * nodes[(i + 1) % 6]
    }

    /// `S(t) = t²(3 − 2t)` with `t` clamped to [0, 1].
    static func smoothstep(_ t: Double) -> Double {
        let c = min(max(t, 0), 1)
        return c * c * (3 - 2 * c)
    }

    /// numpy's `%` for floats (the result has the divisor's sign).
    static func pyMod(_ a: Double, _ b: Double) -> Double {
        var m = fmod(a, b)
        if m != 0, (m < 0) != (b < 0) { m += b }
        return m
    }

    static func toProPhoto(_ rgb: Oklab.Vector) -> Oklab.Vector {
        let p = CurveV2Domain.multiply(CurveV2Domain.rec2020ToProPhoto, (rgb.x, rgb.y, rgb.z))
        return Oklab.Vector(p.0, p.1, p.2)
    }

    static func fromProPhoto(_ p: Oklab.Vector) -> Oklab.Vector {
        let rgb = CurveV2Domain.multiply(CurveV2Domain.proPhotoToRec2020, (p.x, p.y, p.z))
        return Oklab.Vector(rgb.0, rgb.1, rgb.2)
    }

    // MARK: Kernel uniforms

    /// The uniforms of `trPresenceV2` (float32), in its argument order after the image:
    /// `p0…p2` the rows of Rec.2020 → ProPhoto, `q0…q2` the rows of ProPhoto → Rec.2020,
    /// `k0 = (x′, v_V0p, v_ep, v_dp)`, `k1 = (v_mup, v_hs, v_wb, 1e-9)`, `k2 = (hn0, hn1, hn2, hn3)`,
    /// `k3 = (hn4, hn5, 1e-12, 0)`, `yw = (YW, 0)`.
    public var kernelParameters: [[Float]] {
        func row(_ r: [Double]) -> [Float] { [Float(r[0]), Float(r[1]), Float(r[2]), 0] }
        let n = Table.hueGains, w = Table.luminanceWeights
        return CurveV2Domain.rec2020ToProPhoto.map(row) + CurveV2Domain.proPhotoToRec2020.map(row) + [
            [Float(slider), Float(Table.vV0p), Float(Table.vEp), Float(Table.vDp)],
            [Float(Table.vMup), Float(Table.vHs), Float(Table.vWb), Float(Table.yThreshold)],
            [Float(n[0]), Float(n[1]), Float(n[2]), Float(n[3])],
            [Float(n[4]), Float(n[5]), Float(Table.yFloor), 0],
            [Float(w[0]), Float(w[1]), Float(w[2]), 0],
        ]
    }
}

/// ADR-144: the executor of `presence` version 2 (PLAN §2, §3.1). Vibrance ≤ 0: version 1's executor with the same
/// values (`trPresence`, the same uniforms: byte-identical to a version-1 render). Vibrance > 0: `trPresenceV2` (VP-b⁺),
/// then, when Saturation ≠ 0, `trPresence` with Vibrance 0 (v1's Saturation stage).
extension DevelopGraph {
    /// The library this build loaded has no `trPresenceV2`.
    static let presenceV2Unavailable = "presence version 2 (vibrance v2) is not available in this build"

    static func applyPresenceV2(_ values: PresenceValues, to image: CIImage, kernels: PhotoImagingKernels?) throws(PhotoError) -> CIImage {
        let op = PresenceV2Operator(values)
        guard op.usesVibrancePositive else {
            return try applyPresence(values, to: image, kernels: kernels)
        }
        guard let kernels else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: colorKernelsUnavailable)
        }
        guard let kernel = kernels.presenceV2 else {
            throw PhotoError(.unsupportedOperation, retryability: .permanent, safeDiagnostic: presenceV2Unavailable)
        }
        let arguments: [Any] = [image] + op.kernelParameters.map(vector)
        guard let vibrant = kernel.apply(extent: image.extent, arguments: arguments) else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the presence version 2 kernel could not be applied")
        }
        guard values.saturation != 0 else { return vibrant }
        return try applyPresence(values.with(.vibrance, 0), to: vibrant, kernels: kernels)
    }
}
