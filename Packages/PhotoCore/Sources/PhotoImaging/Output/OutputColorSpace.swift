import CoreGraphics
import Foundation
import PhotoDomain
import PhotoParsers

/// The Core Graphics spaces of the export encodings (S21 brief 2.3; ADR-052 item 1):
///
/// | Encoding | CGColorSpace | Transfer curve |
/// |---|---|---|
/// | `srgb` | `sRGB` (IEC61966-2.1) | sRGB |
/// | `displayP3` | `displayP3` | sRGB |
/// | `adobeRGB1998` | rendered linear Rec.2020; analytic matrix + exact 563/256 in our quantizer; tagged `adobeRGB1998` | gamma 563/256 (ADR-112) |
/// | `rec2020-bt709` | rendered into `itur_2020`, tagged with ``Rec2020Gamma24Profile`` (ICC formats) | gamma 2.4 (as decoded by macOS; ADR-110) |
/// | `rec2020-srgb` | `itur_2020_sRGBGamma` (JPEG XL, ADR-038 item 3) | sRGB |
/// | `prophoto` | rendered linear Rec.2020; analytic matrix (Bradford to D50) + the stored gamma 1.8 in our quantizer; tagged ``ProPhotoGamma18Profile`` | gamma 1.8 (ADR-112 item 5, ADR-113) |
///
/// The graph bands are rendered by Core Image from the linear Rec.2020 working space straight into
/// the chosen space (the S06 path with another destination), clamped per channel.
///
/// ADR-110: for `rec2020-bt709` the space Core Image renders into (``renderSpace(_:)``,
/// `itur_2020`: a pure 1/2.4 power) and the space the output image is tagged with
/// (``cgColorSpace(_:)``, TruongRoom's Rec.2020 gamma 2.4 profile) differ, because the profile
/// `itur_2020` serializes declares the BT.709 curve, which literal ICC readers apply and macOS does
/// not. The enum's raw value keeps its stored name.
///
/// ADR-112: Core Image renders the Adobe RGB (1998) space (and any profile with its `curv` gamma
/// 563/256) with gamma 2.2, which ColorSync also decodes it as, while Adobe's engine, lcms and the
/// verifier read 563/256 = 2.19921875 literally. ADR-112 item 5: Core Image/ColorSync's own linear
/// Rec.2020 → Adobe RGB (and → ProPhoto) matrix is up to 2.8e-5 (3.7e-4 for ProPhoto) off the
/// analytic one (s15Fixed16 colorants), which near a channel's 0 moves a 16-bit code by up to
/// 350 (curve slopes are unbounded there). So Adobe RGB and ProPhoto bands are rendered as
/// **unclamped linear Rec.2020** (the graph's working space, no Core Image conversion), and the
/// export quantizer applies the **analytic** matrix (``AnalyticOutputMatrix``, double precision,
/// from the published primaries and white), the clamp and the profile's exact curve (Adobe RGB
/// 563/256; ProPhoto, ADR-113, the pure gamma 1.8 TruongRoom's ProPhoto profile stores). Adobe RGB
/// keeps the standard Adobe RGB (1998) tag; ProPhoto is tagged with ``ProPhotoGamma18Profile``
/// (macOS's ROMM RGB profile has a discontinuous toe). Every other encoding renders into and is
/// tagged with the same space, encoded by Core Image.
enum OutputColorSpaces {
    static let adobeRGB1998 = CGColorSpace(name: CGColorSpace.adobeRGB1998)!
    static let rec2020BT709 = CGColorSpace(name: CGColorSpace.itur_2020)!
    static let rec2020SRGB = CGColorSpace(name: CGColorSpace.itur_2020_sRGBGamma)!

    /// How the export bands of an encoding are rendered and quantized.
    static func renderSpace(_ encoding: OutputColorEncoding) -> ExportBandSpace {
        switch encoding {
        case .rec2020BT709: ExportBandSpace(colorSpace: rec2020BT709)
        case .adobeRGB1998:
            ExportBandSpace(colorSpace: WorkingSpaces.linearRec2020, clamped: false,
                            encode: QuantizeEncode(matrix: AnalyticOutputMatrix.rec2020ToAdobeRGB, curve: .gamma(563.0 / 256.0)))
        case .prophoto:
            // ADR-113: exactly the gamma TruongRoom's ProPhoto profile stores (pure power, no toe).
            ExportBandSpace(colorSpace: WorkingSpaces.linearRec2020, clamped: false,
                            encode: QuantizeEncode(matrix: AnalyticOutputMatrix.rec2020ToProPhoto,
                                                   curve: .gamma(ProPhotoGamma18Profile.storedGamma)))
        default: ExportBandSpace(colorSpace: cgColorSpace(encoding))
        }
    }

    /// The space the output image is tagged with (its embedded ICC profile).
    static func cgColorSpace(_ encoding: OutputColorEncoding) -> CGColorSpace {
        switch encoding {
        case .srgb: WorkingSpaces.sRGB
        case .displayP3: WorkingSpaces.displayP3
        case .adobeRGB1998: adobeRGB1998
        case .rec2020BT709: Rec2020Gamma24Profile.colorSpace
        case .rec2020SRGB: rec2020SRGB
        case .prophoto: ProPhotoGamma18Profile.colorSpace
        }
    }

    /// The ICC profile Core Graphics serializes for the encoding's space.
    static func iccData(_ encoding: OutputColorEncoding) -> Data? {
        switch encoding {
        case .rec2020BT709: Rec2020Gamma24Profile.data
        case .prophoto: ProPhotoGamma18Profile.data
        default: cgColorSpace(encoding).copyICCData() as Data?
        }
    }

    /// SHA-256 (lowercase hex) of that profile, recorded in provenance.
    static func iccSHA256Hex(_ encoding: OutputColorEncoding) -> String? {
        guard let data = iccData(encoding) else { return nil }
        return (try? SHA256Digest(bytes: ParserSHA256.digest([UInt8](data))))?.hex
    }

    /// The ICC description ImageIO reports as `ProfileName` for a file tagged with the space
    /// (observed: S06 for sRGB, Q17 for Display P3 and Rec. 2020; the others are checked by the
    /// independent verifier from the profile's own `desc` tag, never from this text).
    static func cgName(_ encoding: OutputColorEncoding) -> String? {
        cgColorSpace(encoding).name as String?
    }
}

/// ADR-112 item 5: the Core Image destination of an export band and what the quantizer does with
/// it. Core Image encodes into `colorSpace` (clamped) unless `encode` is set: then the band is
/// unclamped linear Rec.2020 and the kernel applies `encode` (matrix, clamp, curve).
struct ExportBandSpace {
    let colorSpace: CGColorSpace
    var clamped = true
    var encode: QuantizeEncode? = nil

    static let srgb = ExportBandSpace(colorSpace: WorkingSpaces.sRGB)
}

/// The quantizer's own output encoding (ADR-112): linear Rec.2020 → output RGB by `matrix` (rows),
/// clamp to [0, 1], then the curve.
struct QuantizeEncode {
    enum Curve {
        /// e = v^(1/g).
        case gamma(Double)
        /// The inverse of ICC parametric type 3 (Y = (aX + b)^g for X ≥ d, Y = cX below):
        /// X = Y / c for Y < c·d, else (Y^(1/g) − b) / a.
        case parametric3(g: Double, a: Double, b: Double, c: Double, d: Double)
    }

    let matrix: [[Double]]
    let curve: Curve

    /// The kernel's argument (TRCompute.metal `TRQuantizeEncode`): three matrix rows, the curve
    /// (1/g, a, b, c), the knee c·d, and the mode (0 none, 1 gamma, 2 parametric type 3).
    struct Arguments {
        var row0: SIMD4<Float>
        var row1: SIMD4<Float>
        var row2: SIMD4<Float>
        var curve: SIMD4<Float>
        var knee: Float
        var mode: UInt32
        var pad0: UInt32 = 0
        var pad1: UInt32 = 0

        static let none = Arguments(row0: [1, 0, 0, 0], row1: [0, 1, 0, 0], row2: [0, 0, 1, 0], curve: .zero, knee: 0, mode: 0)
    }

    var arguments: Arguments {
        func row(_ index: Int) -> SIMD4<Float> { SIMD4(Float(matrix[index][0]), Float(matrix[index][1]), Float(matrix[index][2]), 0) }
        switch curve {
        case .gamma(let g):
            return Arguments(row0: row(0), row1: row(1), row2: row(2), curve: SIMD4(Float(1 / g), 1, 0, 1), knee: 0, mode: 1)
        case .parametric3(let g, let a, let b, let c, let d):
            return Arguments(row0: row(0), row1: row(1), row2: row(2), curve: SIMD4(Float(1 / g), Float(a), Float(b), Float(c)),
                             knee: Float(c * d), mode: 2)
        }
    }
}

/// ADR-112 item 5: linear Rec.2020 (D65) → output RGB matrices computed in double precision from
/// the published chromaticities, exactly as S21a's V162 oracle builds them: RGB → XYZ with the
/// primaries scaled so RGB (1, 1, 1) is the white, Bradford adaptation D65 → D50 for ProPhoto
/// (ROMM RGB's white), then the inverse of the target's RGB → XYZ.
/// - Rec.2020 (ITU-R BT.2020): R (0.708, 0.292), G (0.170, 0.797), B (0.131, 0.046), D65 (0.3127, 0.3290);
/// - Adobe RGB (1998): R (0.640, 0.330), G (0.210, 0.710), B (0.150, 0.060), D65;
/// - ROMM RGB (ISO 22028-2): R (0.7347, 0.2653), G (0.1596, 0.8404), B (0.0366, 0.0001), D50 (0.3457, 0.3585).
enum AnalyticOutputMatrix {
    typealias Matrix = [[Double]]
    static let d65 = (0.3127, 0.3290), d50 = (0.3457, 0.3585)
    static let rec2020 = [(0.708, 0.292), (0.170, 0.797), (0.131, 0.046)]
    static let adobe = [(0.640, 0.330), (0.210, 0.710), (0.150, 0.060)]
    static let romm = [(0.7347, 0.2653), (0.1596, 0.8404), (0.0366, 0.0001)]
    static let bradford: Matrix = [[0.8951, 0.2664, -0.1614], [-0.7502, 1.7135, 0.0367], [0.0389, -0.0685, 1.0296]]

    static let rec2020ToAdobeRGB: Matrix = multiply(inverse(rgbToXYZ(adobe, white: d65)), rgbToXYZ(rec2020, white: d65))
    static let rec2020ToProPhoto: Matrix = {
        let source = apply(bradford, xyz(d65)), target = apply(bradford, xyz(d50))
        let scale: Matrix = (0..<3).map { i in (0..<3).map { $0 == i ? target[i] / source[i] : 0 } }
        let adapt = multiply(inverse(bradford), multiply(scale, bradford))
        return multiply(inverse(rgbToXYZ(romm, white: d50)), multiply(adapt, rgbToXYZ(rec2020, white: d65)))
    }()

    static func xyz(_ xy: (Double, Double)) -> [Double] {
        let z: Double = (1 - xy.0 - xy.1) / xy.1
        return [xy.0 / xy.1, 1, z]
    }
    static func dot(_ x: [Double], _ y: [Double]) -> Double {
        let first: Double = x[0] * y[0]
        let second: Double = x[1] * y[1]
        let third: Double = x[2] * y[2]
        return first + second + third
    }
    static func apply(_ m: Matrix, _ v: [Double]) -> [Double] { m.map { dot($0, v) } }
    static func multiply(_ a: Matrix, _ b: Matrix) -> Matrix {
        let columns: Matrix = (0..<3).map { j in [b[0][j], b[1][j], b[2][j]] }
        return a.map { row in columns.map { dot(row, $0) } }
    }
    static func inverse(_ m: Matrix) -> Matrix {
        let (a, b, c) = (m[0][0], m[0][1], m[0][2]), (d, e, f) = (m[1][0], m[1][1], m[1][2]), (g, h, i) = (m[2][0], m[2][1], m[2][2])
        let m00: Double = e * i - f * h, m01: Double = c * h - b * i, m02: Double = b * f - c * e
        let m10: Double = f * g - d * i, m11: Double = a * i - c * g, m12: Double = c * d - a * f
        let m20: Double = d * h - e * g, m21: Double = b * g - a * h, m22: Double = a * e - b * d
        let det: Double = a * m00 + b * m10 + c * m20
        return [[m00 / det, m01 / det, m02 / det], [m10 / det, m11 / det, m12 / det], [m20 / det, m21 / det, m22 / det]]
    }
    static func rgbToXYZ(_ primaries: [(Double, Double)], white: (Double, Double)) -> Matrix {
        let m: Matrix = (0..<3).map { i in primaries.map { xyz($0)[i] } }
        let scale = apply(inverse(m), xyz(white))
        return (0..<3).map { i in (0..<3).map { j in m[i][j] * scale[j] } }
    }
}
