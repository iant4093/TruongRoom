import Foundation

/// **The chroma-gain bound of the ratio-preserving local operators** (ADR-090.1, resolving
/// ADR-086 item 6; design `TestWork/plans-2026-10-17/gain-bound-design.md` §2 and §4): rule A′
/// with `ρ = 16`, shared by sharpen (``SharpenOperator/changed(_:_:_:root:delta:)``) and
/// detailBand (``DetailBandOperator/changed(_:_:_:delta:)``). The GPU kernels
/// `trDetailSharpen` and `trDetailBandApply` carry the same lines with the literal `16.0`.
///
/// Both operators have the form `RGB′ = Y′·(1,1,1) + G·c`, with `Y = LUMA·RGB`, the chroma
/// `c = RGB − Y` (`LUMA·c = 0`), `Y_c = max(Y, F)` and `F = 2⁻²⁰`; sharpen's chroma gain
/// `G = max(Λ(Y_c), 0)/Y_c` grows without bound as `Y → 0`. With `m = max|c_i|`:
/// - `m ≤ ρ·Y_c` (in band): the operator's existing result, computed by its existing code
///   (bit identity is a property of the code path, not of the algebra);
/// - `m > ρ·Y_c` (out of band): `RGB′ = Y′ + (1 + β·(G − 1))·c` with `β = ρ·Y_c/m < 1`.
///
/// **Why ρ = 16.** For a pixel with every working-space (Rec.2020) channel ≥ 0, the largest
/// chroma for its luminance is that of pure blue: `m ≤ (1/0.0593 − 1)·Y = 15.863·Y`. So every
/// in-gamut pixel is in band (a 0.86 % margin for rounding) and keeps today's result exactly, at
/// any luminance; only chroma no real colour can have at that luminance (dark out-of-gamut
/// pixels) is pulled toward unchanged, in proportion to how implausible it is. Any ρ ≥ 15.863
/// keeps in-gamut identity; a larger value only weakens the bound, so ρ is not a tuning value.
///
/// **What it promises.** The luminance `Y′` is unchanged (exactly the operator's own). The two
/// branches meet at `m = ρ·Y_c` (continuous). Out of band the output chroma is
/// `m + ρ·(max(Λ(Y_c), 0) − Y_c)`: it grows by at most ρ times the luminance change and never
/// changes sign (`1 + β·(G − 1) ≥ 1 − β > 0`). As `m/Y_c → ∞` the change becomes luminance-only.
public enum PixelChromaBound {
    /// ρ: the largest chroma-to-luminance ratio `m/Y_c` that keeps the operator's own gain.
    public static let rho = 16.0

    /// `β = ρ·Y_c/m` when the pixel is out of band (`m > ρ·Y_c`), `nil` when it is in band and
    /// must take the operator's existing code path. `y` is the pixel's luminance `LUMA·RGB`.
    @inline(__always)
    public static func blend(_ r: Double, _ g: Double, _ b: Double, luminance y: Double) -> Double? {
        let floored = max(y, BasicToneCurve.floor)
        let m = max(abs(r - y), abs(g - y), abs(b - y))
        guard m > rho * floored else { return nil }
        return rho * floored / m
    }

    /// The out-of-band result `Y′ + (1 + β·(G − 1))·(RGB − Y)` for the operator's new luminance
    /// `Y′`, its chroma gain `G` and `β` from ``blend(_:_:_:luminance:)``.
    @inline(__always)
    public static func bounded(_ r: Double, _ g: Double, _ b: Double, luminance y: Double, newLuminance: Double, gain: Double,
                               blend beta: Double) -> (r: Double, g: Double, b: Double) {
        let chromaGain = 1 + beta * (gain - 1)
        return (newLuminance + chromaGain * (r - y), newLuminance + chromaGain * (g - y), newLuminance + chromaGain * (b - y))
    }
}
