import Foundation

/// The pinned, normalized Oklab of the working space (S10–S15 operator sheets section 0.4;
/// ADR-053 item 5; it corrects document 29's card, C-6). Float64: this is the CPU reference
/// the GPU kernels (`trOklabFromRGB`, `trOklabToRGB` in `Shaders/TRColorKernels.ci.metal`) are
/// measured against (T-OK: ≤ 2×10⁻⁴ in each Oklab coordinate).
///
/// - Extended linear Rec.2020 → LMS: Ottosson's M1 times the BT.2020 RGB → XYZ matrix, **each
///   row divided by its sum**, so (1, 1, 1) maps to LMS (1, 1, 1) exactly.
/// - LMS′ = the sign-preserving cube root, so negative (out-of-gamut) values round-trip.
/// - LMS′ → Lab: Ottosson's M2 with the b row's residual sum absorbed into its middle
///   coefficient, so a neutral pixel has a = b = 0 (to about 4×10⁻¹⁶).
/// - The inverses are the exact matrix inverses, computed here once in Float64.
///
/// The numbers come from `ColorConstantsTable` (generated from the one table
/// `Shaders/TRColorConstants.table`, which also generates the kernels' constants). The hue is
/// `atan2(b, a)` in degrees, [0, 360); the chroma is `√(a² + b²)`.
///
/// S12 (grading) and S15 (grain on Oklab L) reuse this type and the two kernel helpers.
public enum Oklab {
    public typealias Vector = SIMD3<Double>
    /// Three rows.
    public typealias Matrix = [Vector]

    public static let rgbToLMS: Matrix = [
        row(ColorConstantsTable.oklabM1Row0), row(ColorConstantsTable.oklabM1Row1), row(ColorConstantsTable.oklabM1Row2),
    ]
    public static let lmsPrimeToLab: Matrix = [
        row(ColorConstantsTable.oklabM2Row0), row(ColorConstantsTable.oklabM2Row1), row(ColorConstantsTable.oklabM2Row2),
    ]
    public static let lmsToRGB: Matrix = inverse(rgbToLMS)
    public static let labToLMSPrime: Matrix = inverse(lmsPrimeToLab)

    static func row(_ values: [Double]) -> Vector {
        precondition(values.count == 3, "a matrix row of the color constants table has three values")
        return Vector(values[0], values[1], values[2])
    }

    /// `m · v` (rows of `m` dotted with `v`, each sum taken left to right).
    public static func multiply(_ m: Matrix, _ v: Vector) -> Vector {
        Vector(
            m[0].x * v.x + m[0].y * v.y + m[0].z * v.z,
            m[1].x * v.x + m[1].y * v.y + m[1].z * v.z,
            m[2].x * v.x + m[2].y * v.y + m[2].z * v.z
        )
    }

    /// The inverse of a 3×3 matrix (adjugate over determinant).
    public static func inverse(_ m: Matrix) -> Matrix {
        let a = m[0].x, b = m[0].y, c = m[0].z
        let d = m[1].x, e = m[1].y, f = m[1].z
        let g = m[2].x, h = m[2].y, i = m[2].z
        let determinant = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g)
        return [
            Vector((e * i - f * h) / determinant, (c * h - b * i) / determinant, (b * f - c * e) / determinant),
            Vector((f * g - d * i) / determinant, (a * i - c * g) / determinant, (c * d - a * f) / determinant),
            Vector((d * h - e * g) / determinant, (b * g - a * h) / determinant, (a * e - b * d) / determinant),
        ]
    }

    /// Working RGB (extended linear Rec.2020) → (L, a, b).
    public static func lab(fromRGB rgb: Vector) -> Vector {
        let lms = multiply(rgbToLMS, rgb)
        return multiply(lmsPrimeToLab, Vector(cbrt(lms.x), cbrt(lms.y), cbrt(lms.z)))
    }

    /// (L, a, b) → working RGB. Nothing is clamped: out-of-gamut colors give negative channels,
    /// which flow on (no gamut mapping inside the graph, C-19).
    public static func rgb(fromLab lab: Vector) -> Vector {
        let root = multiply(labToLMSPrime, lab)
        return multiply(lmsToRGB, Vector(root.x * root.x * root.x, root.y * root.y * root.y, root.z * root.z * root.z))
    }

    /// The Oklab hue in degrees, [0, 360). A neutral pixel (a = b = 0) has hue 0.
    public static func hue(_ lab: Vector) -> Double {
        var degrees = atan2(lab.z, lab.y) * 180 / Double.pi
        if degrees < 0 { degrees += 360 }
        if degrees >= 360 { degrees -= 360 }
        return degrees
    }

    public static func chroma(_ lab: Vector) -> Double {
        (lab.y * lab.y + lab.z * lab.z).squareRoot()
    }

    /// The circular hue difference `h1 − h2` in degrees, in [−180, 180) (operator sheet 0.2).
    public static func hueDelta(_ h1: Double, _ h2: Double) -> Double {
        var wrapped = (h1 - h2 + 540).truncatingRemainder(dividingBy: 360)
        if wrapped < 0 { wrapped += 360 }
        return wrapped - 180
    }

    /// `S(t) = t²(3 − 2t)`, `t` clamped to [0, 1] (operator sheet 0.2).
    public static func smoothstep(_ t: Double) -> Double {
        let x = min(max(t, 0), 1)
        return x * x * (3 - 2 * x)
    }

    /// `bump(x; c, w) = 1 − S(|x − c| / w)`: 1 at `c`, 0 for `|x − c| ≥ w` (operator sheet 0.2, C-2).
    public static func bump(_ x: Double, center: Double, width: Double) -> Double {
        1 - smoothstep(abs(x - center) / width)
    }
}
