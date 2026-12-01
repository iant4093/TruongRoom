import CoreGraphics
import CoreImage
import Foundation

/// The color spaces of the S04 graph (document 20; S04 brief 2.4, F1/D4-7):
/// - provider stage: Core Image's default working space (extended linear sRGB) for every
///   CIRAWFilter render, then stored as extended linear Rec.2020;
/// - graph stage: extended linear Rec.2020 working space, RGBA16Float surfaces;
/// - display: the screen's color space (SDR); disk previews: 8-bit Display P3.
enum WorkingSpaces {
    static let linearRec2020 = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)!
    static let linearSRGB = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    static let displayP3 = CGColorSpace(name: CGColorSpace.displayP3)!

    /// The graph's working space identifier (buffer descriptors, cache keys).
    static let graphWorkingSpaceID = "extended-linear-rec2020"

    /// Linear BT.2020 → linear BT.709/sRGB primaries, D65 (rows R, G, B). Used by the
    /// clipping diagnostic (document 28: flags after the sRGB output transform, before any
    /// clamp; the sRGB transfer is monotonic with f(0)=0, f(1)=1, so thresholding the linear
    /// values is equivalent). Derived from the published primaries; the independent Python
    /// oracle (Tests/Fixtures/diagnostics) derives it again from the chromaticities.
    static let rec2020ToLinearSRGB: [[Float]] = [
        [1.660491002, -0.587641139, -0.072849863],
        [-0.124550475, 1.132899897, -0.008349423],
        [-0.018150763, -0.100578898, 1.118729661],
    ]

    /// Linear BT.709/sRGB → linear BT.2020 primaries, D65 (rows R, G, B): the inverse of
    /// ``rec2020ToLinearSRGB`` (ITU-R BT.2087). Used to express the `J` overlay's display colors
    /// in the working space.
    static let linearSRGBToRec2020: [[Float]] = [
        [0.627403896, 0.329283038, 0.043313066],
        [0.069097289, 0.919540395, 0.011362316],
        [0.016391439, 0.088013308, 0.895595253],
    ]

    /// The `J` overlay colors as linear sRGB (ADR-046 item 2; to be verified against Lightroom):
    /// highlights opaque red (sRGB 1, 0, 0); shadows opaque blue (sRGB 0, 0.4, 1), whose green is
    /// the sRGB EOTF of 0.4.
    static let clipHighlightLinearSRGB: [Float] = [1, 0, 0]
    static let clipShadowLinearSRGB: [Float] = [0, 0.13286832, 1]

    /// A display color space from ICC data, or sRGB when none is given.
    static func displaySpace(iccData: Data?) -> CGColorSpace {
        if let iccData, let space = CGColorSpace(iccData: iccData as CFData) { return space }
        return sRGB
    }
}
