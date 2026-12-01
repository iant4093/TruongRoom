import Foundation
import PhotoParsers

/// Evaluates interpolated Lensfun terms on one image: where a corrected output pixel samples
/// the source, per channel, and the devignetting gain (document 29 OP-LENS-1 with the Q15
/// corrections; S17 brief section 4). Written from the documented formulas; no Lensfun code.
///
/// **S17a uses this only for numbers:** Lensfun's published regression vectors (acceptance L-1),
/// the independent formula checks and the resolved terms in the Lens Corrections details. No
/// pixel is corrected in S17a; S17b connects it to the geometry resample.
///
/// Models (they map an *undistorted* radius to the *distorted* one):
/// - poly3: r_d = r_u (1 − k1 + k1 r_u²); poly5: r_d = r_u (1 + k1 r_u² + k2 r_u⁴);
///   ptlens: r_d = r_u (a r_u³ + b r_u² + c r_u + 1 − a − b − c).
/// - lateral CA, for red and blue on the distorted green point: linear r_d = k r_u; poly3
///   r_d = r_u (b r_u² + c r_u + v).
/// - vignetting pa: corrected = observed ÷ (1 + k1 r² + k2 r⁴ + k3 r⁶).
///
/// Normalization:
/// - the internal unit is the real focal length: pixel × normScale, with
///   normScale = 43.2666 ÷ image crop ÷ hypot(W, H) ÷ real focal;
/// - the centre is ((W − 1)/2, (H − 1)/2) plus the lens `<center>` offset × min(W − 1, H − 1)/2;
/// - the distortion and CA models are defined with r = 1 at half the **short** side of the
///   calibration sensor; pa vignetting with r = 1 at its half-**diagonal**. Terms are rescaled by
///   s = real focal ÷ that length in millimetres: ptlens a′ = a s³/d⁴, b′ = b s²/d³, c′ = c s/d²
///   with d = 1 − a − b − c; poly3 k1′ = k1 s²/d³ with d = 1 − k1; poly5 k1 s², k2 s⁴; poly3 CA
///   c s and b s²; pa k1 s², k2 s⁴, k3 s⁶.
/// - order: distortion first, then lateral CA on the distorted coordinates.
///
/// The centre offset is in the sensor's landscape frame; rotating it for EXIF orientation
/// (C17-10) belongs to S17b's graph hookup.
public struct LensfunEvaluator: Sendable {
    public let width: Int
    public let height: Int
    public let realFocal: Double
    public let normScale: Double
    /// The optical centre in normalized units.
    public let centerX: Double
    public let centerY: Double
    public let calibrationCrop: Double
    public let aspectRatio: Double

    private var distortionModel = LensfunDistortionModel.none
    private var distortionTerms: [Double] = []
    private var tcaModel = LensfunTCAModel.none
    private var tcaTerms: [Double] = []
    private var vignettingTerms: [Double]?

    /// - Parameters:
    ///   - realFocal: the interpolated distortion's real focal length, or the nominal focal
    ///     length when the lens has no distortion data.
    ///   - imageCrop: crop factor of the photo's camera.
    public init(lens: LensfunLens, realFocal: Double, imageCrop: Double, width: Int, height: Int) {
        self.width = width
        self.height = height
        self.realFocal = realFocal
        calibrationCrop = lens.cropFactor
        aspectRatio = lens.aspectRatio
        let lastColumn = Double(max(width, 2) - 1)
        let lastRow = Double(max(height, 2) - 1)
        let diagonal = ((lastColumn + 1) * (lastColumn + 1) + (lastRow + 1) * (lastRow + 1)).squareRoot()
        normScale = LensfunInterpolation.fullFrameDiagonal / imageCrop / diagonal / realFocal
        let shorter = min(lastColumn, lastRow)
        centerX = (lastColumn / 2 + shorter / 2 * lens.centerX) * normScale
        centerY = (lastRow / 2 + shorter / 2 * lens.centerY) * normScale
    }

    /// Real focal ÷ half the short side of the calibration sensor (millimetres).
    var shortSideScale: Double {
        realFocal / (LensfunInterpolation.fullFrameDiagonal / calibrationCrop / (aspectRatio * aspectRatio + 1).squareRoot() / 2)
    }

    /// Real focal ÷ half the diagonal of the calibration sensor (millimetres).
    var diagonalScale: Double {
        realFocal / (LensfunInterpolation.fullFrameDiagonal / calibrationCrop / 2)
    }

    /// Returns false for a model this build does not evaluate (acm).
    @discardableResult
    public mutating func setDistortion(_ sample: LensfunDistortion) -> Bool {
        let s = shortSideScale
        var terms = sample.terms
        switch sample.model {
        case .poly3:
            let d = 1 - terms[0]
            terms[0] *= s * s / (d * d * d)
        case .poly5:
            terms[0] *= s * s
            terms[1] *= s * s * s * s
        case .ptlens:
            let d = 1 - terms[0] - terms[1] - terms[2]
            terms[0] *= s * s * s / (d * d * d * d)
            terms[1] *= s * s / (d * d * d)
            terms[2] *= s / (d * d)
        case .none, .acm:
            return false
        }
        guard terms.allSatisfy(\.isFinite) else { return false }
        distortionModel = sample.model
        distortionTerms = terms
        return true
    }

    @discardableResult
    public mutating func setTCA(_ sample: LensfunTCA) -> Bool {
        var terms = sample.terms
        switch sample.model {
        case .linear:
            break
        case .poly3:
            let s = shortSideScale
            terms[2] *= s
            terms[3] *= s
            terms[4] *= s * s
            terms[5] *= s * s
        case .none, .acm:
            return false
        }
        tcaModel = sample.model
        tcaTerms = terms
        return true
    }

    @discardableResult
    public mutating func setVignetting(_ sample: LensfunVignetting) -> Bool {
        guard sample.model == .pa else { return false }
        let s = diagonalScale
        let s2 = s * s
        vignettingTerms = [sample.terms[0] * s2, sample.terms[1] * s2 * s2, sample.terms[2] * s2 * s2 * s2]
        return true
    }

    public struct ChannelCoordinates: Sendable, Hashable {
        public var redX: Double
        public var redY: Double
        public var greenX: Double
        public var greenY: Double
        public var blueX: Double
        public var blueY: Double
    }

    /// The source positions (pixels) that the corrected output pixel (x, y) samples.
    public func sourceCoordinates(x: Double, y: Double) -> ChannelCoordinates {
        var px = x * normScale - centerX
        var py = y * normScale - centerY
        if distortionModel != .none {
            let r2 = px * px + py * py
            let factor: Double
            switch distortionModel {
            case .poly3: factor = 1 + distortionTerms[0] * r2
            case .poly5: factor = 1 + distortionTerms[0] * r2 + distortionTerms[1] * r2 * r2
            case .ptlens:
                let r = r2.squareRoot()
                factor = distortionTerms[0] * r2 * r + distortionTerms[1] * r2 + distortionTerms[2] * r + 1
            case .none, .acm: factor = 1
            }
            px *= factor
            py *= factor
        }
        var redX = px, redY = py, blueX = px, blueY = py
        switch tcaModel {
        case .linear:
            redX = px * tcaTerms[0]
            redY = py * tcaTerms[0]
            blueX = px * tcaTerms[1]
            blueY = py * tcaTerms[1]
        case .poly3:
            let r2 = px * px + py * py
            let r = r2.squareRoot()
            let red = tcaTerms[4] * r2 + tcaTerms[2] * r + tcaTerms[0]
            let blue = tcaTerms[5] * r2 + tcaTerms[3] * r + tcaTerms[1]
            redX = px * red
            redY = py * red
            blueX = px * blue
            blueY = py * blue
        case .none, .acm:
            break
        }
        func pixel(_ value: Double, _ center: Double) -> Double { (value + center) / normScale }
        return ChannelCoordinates(
            redX: pixel(redX, centerX), redY: pixel(redY, centerY), greenX: pixel(px, centerX), greenY: pixel(py, centerY),
            blueX: pixel(blueX, centerX), blueY: pixel(blueY, centerY)
        )
    }

    /// The multiplicative devignetting gain at pixel (x, y); 1 when no vignetting is set.
    public func devignettingGain(x: Double, y: Double) -> Double {
        guard let terms = vignettingTerms else { return 1 }
        let px = x * normScale - centerX
        let py = y * normScale - centerY
        let r2 = px * px + py * py
        return 1 / (1 + terms[0] * r2 + terms[1] * r2 * r2 + terms[2] * r2 * r2 * r2)
    }
}
