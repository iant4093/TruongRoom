import CoreGraphics
import Foundation
import PhotoDomain
import PhotoParsers

/// ADR-113: TruongRoom's ProPhoto RGB (gamma 1.8) ICC profile, project-made (MIT), embedded in every
/// ProPhoto export (16-bit TIFF, PNG and JPEG XL).
///
/// Why: macOS 27's "ROMM RGB: ISO 22028-2:2013" profile has a defective parametric type-3 curve
/// (g 1.8, c 1/16, d 1/512 on the encoded side): its toe ends at 1/8192 linear while the power
/// branch starts at 1.37e-5, so the curve is discontinuous, 16-bit codes 129–438 are never written
/// and values at the knee land on either side (S21a V162, 311 codes). Lightroom Classic writes
/// ProPhoto with a pure gamma 1.8 and no toe (Kodak's "ProPhoto RGB" v2, `curv` gamma; observed in
/// E-LRP exports); this profile has the same curve. No Kodak, Adobe or Apple bytes are copied.
///
/// Generation parameters (``ProjectICCProfile`` layout; the numbers are colorimetry):
/// - colorants `rXYZ gXYZ bXYZ`: the ROMM RGB primaries (ISO 22028-2) R (0.7347, 0.2653),
///   G (0.1596, 0.8404), B (0.0366, 0.0001) with the D50 white (0.3457, 0.3585), Bradford-adapted
///   to the ICC PCS illuminant (0.9642, 1.0, 0.8249) — S21a's V160 construction — in s15Fixed16;
/// - media white `wtpt` = the PCS illuminant; `chad` = that Bradford matrix (near the identity);
/// - `rTRC gTRC bTRC`: one `para` function type 0 with g = 1.8 in s15Fixed16, 117965/65536 =
///   1.8000030517578125. Chosen over a single-entry `curv` (u8Fixed8 cannot hold 1.8: 461/256 =
///   1.80078125) because it is the nominal ROMM gamma to 3e-6 and V160 checks |g − 1.8| ≤ 0.01; the
///   export quantizer encodes with exactly this stored value (``storedGamma``), which literal ICC
///   readers invert (V162);
/// - `desc` "TruongRoom ProPhoto RGB (gamma 1.8)", `cprt` "TruongRoom project, MIT License",
///   creation date 2026-11-01; SHA-256 ``sha256Hex``.
///
/// ColorSync note (measured 2026-11-01): Apple's colour management decodes any pure-gamma 1.8
/// profile (this one, or a `curv` 461/256 one like Kodak's) with a slope-limited linear segment of
/// slope 1/16 below about 1/32 encoded, so macOS apps show the deepest shadows (8-bit codes below
/// about 8) slightly brighter than literal readers; Lightroom's own ProPhoto files decode the same
/// way on macOS.
enum ProPhotoGamma18Profile {
    static let description = "TruongRoom ProPhoto RGB (gamma 1.8)"
    static let copyright = "TruongRoom project, MIT License"
    static let gamma = ProjectICCProfile.s15Fixed16(1.8)
    /// The gamma the profile stores, exactly (the quantizer encodes with its inverse).
    static let storedGamma = Double(gamma) / 65536

    static let pcsWhite = [0.9642, 1.0, 0.8249]
    /// ROMM RGB → XYZ (D50 white), Bradford-adapted to the PCS illuminant (V160's expected colorants).
    static let adaptation: AnalyticOutputMatrix.Matrix = {
        let bradford = AnalyticOutputMatrix.bradford
        let source = AnalyticOutputMatrix.apply(bradford, AnalyticOutputMatrix.xyz(AnalyticOutputMatrix.d50))
        let target = AnalyticOutputMatrix.apply(bradford, pcsWhite)
        let scale: AnalyticOutputMatrix.Matrix = (0..<3).map { i in (0..<3).map { $0 == i ? target[i] / source[i] : 0 } }
        return AnalyticOutputMatrix.multiply(AnalyticOutputMatrix.inverse(bradford), AnalyticOutputMatrix.multiply(scale, bradford))
    }()
    static let colorants: AnalyticOutputMatrix.Matrix = AnalyticOutputMatrix.multiply(
        adaptation, AnalyticOutputMatrix.rgbToXYZ(AnalyticOutputMatrix.romm, white: AnalyticOutputMatrix.d50)
    )

    /// The profile's bytes.
    static let data: Data = {
        func column(_ index: Int) -> [Int32] { (0..<3).map { ProjectICCProfile.s15Fixed16(colorants[$0][index]) } }
        return ProjectICCProfile.build(
            description: description, copyright: copyright, date: (2026, 11, 1), mediaWhite: pcsWhite.map(ProjectICCProfile.s15Fixed16),
            red: column(0), green: column(1), blue: column(2), adaptation: adaptation.flatMap { $0.map(ProjectICCProfile.s15Fixed16) },
            gamma: gamma
        )
    }()

    /// SHA-256 (lowercase hex) of ``data``, recorded in provenance and pinned by the tests.
    static let sha256Hex: String = (try? SHA256Digest(bytes: ParserSHA256.digest([UInt8](data))))?.hex ?? ""

    /// The Core Graphics space over ``data``: the tag of every ProPhoto output image.
    static let colorSpace: CGColorSpace = CGColorSpace(iccData: data as CFData)!
}
