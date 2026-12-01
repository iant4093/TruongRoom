import Foundation
import PhotoParsers

/// Interpolation of Lensfun calibration samples to one shot's focal length, aperture and focus
/// distance (document 29 OP-LENS-1, "Q15 corrections"; S17 brief section 4). Written from the
/// documented behaviour; no Lensfun (LGPL-3.0) code is used. Double precision throughout.
///
/// - **Calibration-set gate:** a lens's calibration is usable only when
///   image crop ÷ calibration crop ≥ 0.96.
/// - **Distortion and lateral CA:** a cubic Hermite spline across focal length through the two
///   nearest samples on each side, with central-difference tangents (one-sided at the ends).
///   Terms follow the 1/f law: each term is multiplied by its sample's focal length before
///   interpolating and divided by the target focal length afterwards (the first two lateral-CA
///   terms, the linear scales, are not).
/// - **Vignetting:** inverse-distance weighting with power 3.5 over (focal normalized to the
///   lens's range, 4 ÷ aperture, 0.1 ÷ distance). A sample closer than 1e-4 is used as it is;
///   if the nearest sample is farther than 1 there is no vignetting data for the shot.
/// - **No extrapolation:** outside the calibrated focal range the nearest sample is used and
///   the result is flagged. Lensfun clamps silently; this project always reports it.
/// - Samples of a second model on the same lens are ignored (counted in the note).
public enum LensfunInterpolation {
    /// Diagonal of the 36 × 24 mm frame (43.2666 mm).
    public static let fullFrameDiagonal = (36.0 * 36.0 + 24.0 * 24.0).squareRoot()
    public static let minimumCropRatio = 0.96
    /// The focus distance assumed when the file records none (far focus), in metres.
    public static let assumedFocusDistance = 1000.0

    public struct Note: Sendable, Hashable {
        public var outsideCalibratedRange = false
        public var ignoredOtherModelSamples = 0
    }

    public enum VignettingResult: Sendable, Hashable {
        case sample(LensfunVignetting, Note)
        /// The lens has vignetting data, but none near this focal length, aperture and distance.
        case noNearbySample
        /// The lens has no vignetting data, or the shot has no aperture or distance.
        case unavailable
    }

    public static func cropUsable(calibrationCrop: Double, imageCrop: Double) -> Bool {
        calibrationCrop > 0 && imageCrop / calibrationCrop >= minimumCropRatio
    }

    // MARK: Distortion

    public static func distortion(_ lens: LensfunLens, focal: Double) -> (LensfunDistortion, Note)? {
        var note = Note()
        var samples: [LensfunDistortion] = []
        for sample in lens.distortion where sample.model != .none {
            if let first = samples.first, first.model != sample.model {
                note.ignoredOtherModelSamples += 1
            } else {
                samples.append(sample)
            }
        }
        guard let model = samples.first?.model else { return nil }
        switch bracket(samples, focal: focal, key: \.focal) {
        case .exact(let sample):
            return (sample, note)
        case .clamped(let sample):
            note.outsideCalibratedRange = true
            return (sample, note)
        case .between(let outerAbove, let above, let below, let outerBelow):
            let t = (focal - above.focal) / (below.focal - above.focal)
            var result = LensfunDistortion()
            result.model = model
            result.focal = focal
            result.realFocal = hermite(outerAbove?.realFocal, above.realFocal, below.realFocal, outerBelow?.realFocal, t)
            result.realFocalMeasured = above.realFocalMeasured && below.realFocalMeasured
            for index in result.terms.indices {
                // poly3, poly5 and ptlens terms scale with 1/f.
                result.terms[index] = hermite(
                    outerAbove.map { $0.terms[index] * $0.focal }, above.terms[index] * above.focal,
                    below.terms[index] * below.focal, outerBelow.map { $0.terms[index] * $0.focal }, t
                ) / focal
            }
            return (result, note)
        }
    }

    // MARK: Lateral chromatic aberration

    public static func tca(_ lens: LensfunLens, focal: Double) -> (LensfunTCA, Note)? {
        var note = Note()
        var samples: [LensfunTCA] = []
        for sample in lens.tca where sample.model != .none {
            if let first = samples.first, first.model != sample.model {
                note.ignoredOtherModelSamples += 1
            } else {
                samples.append(sample)
            }
        }
        guard let model = samples.first?.model else { return nil }
        switch bracket(samples, focal: focal, key: \.focal) {
        case .exact(let sample):
            return (sample, note)
        case .clamped(let sample):
            note.outsideCalibratedRange = true
            return (sample, note)
        case .between(let outerAbove, let above, let below, let outerBelow):
            let t = (focal - above.focal) / (below.focal - above.focal)
            var result = LensfunTCA()
            result.model = model
            result.focal = focal
            for index in result.terms.indices {
                // The first two terms are the linear scales (no focal scaling); the others follow 1/f.
                let scaled = index >= 2
                func value(_ sample: LensfunTCA) -> Double { scaled ? sample.terms[index] * sample.focal : sample.terms[index] }
                let interpolated = hermite(outerAbove.map(value), value(above), value(below), outerBelow.map(value), t)
                result.terms[index] = scaled ? interpolated / focal : interpolated
            }
            return (result, note)
        }
    }

    // MARK: Vignetting

    public static func vignetting(_ lens: LensfunLens, focal: Double, aperture: Double, distance: Double) -> VignettingResult {
        guard aperture > 0, distance > 0 else { return .unavailable }
        var note = Note()
        var model = LensfunVignettingModel.none
        var weighted = [0.0, 0.0, 0.0]
        var totalWeight = 0.0
        var nearest = Double.greatestFiniteMagnitude
        var focals: [Double] = []
        var apertures: [Double] = []
        var distances: [Double] = []
        let focalSpan = lens.maxFocal - lens.minFocal

        for sample in lens.vignetting where sample.model != .none {
            if model == .none {
                model = sample.model
            } else if sample.model != model {
                note.ignoredOtherModelSamples += 1
                continue
            }
            guard sample.aperture > 0, sample.distance > 0 else { continue }
            focals.append(sample.focal)
            apertures.append(sample.aperture)
            distances.append(sample.distance)
            var focalA = focal - lens.minFocal
            var focalB = sample.focal - lens.minFocal
            if focalSpan != 0 {
                focalA /= focalSpan
                focalB /= focalSpan
            }
            let apertureDelta = 4 / sample.aperture - 4 / aperture
            let distanceDelta = 0.1 / sample.distance - 0.1 / distance
            let separation = ((focalB - focalA) * (focalB - focalA) + apertureDelta * apertureDelta + distanceDelta * distanceDelta).squareRoot()
            if separation < 0.0001 { return .sample(sample, note) }
            nearest = min(nearest, separation)
            let weight = 1 / pow(separation, 3.5)
            for index in 0..<3 { weighted[index] += weight * sample.terms[index] }
            totalWeight += weight
        }
        guard model != .none, !focals.isEmpty else { return .unavailable }
        guard nearest <= 1, totalWeight > 0 else { return .noNearbySample }
        var result = LensfunVignetting()
        result.model = model
        result.focal = focal
        result.aperture = aperture
        result.distance = distance
        result.terms = weighted.map { $0 / totalWeight }
        func outside(_ values: [Double], _ value: Double) -> Bool {
            guard let low = values.min(), let high = values.max() else { return false }
            return value < low || value > high
        }
        note.outsideCalibratedRange = outside(focals, focal) || outside(apertures, aperture) || outside(distances, distance)
        return .sample(result, note)
    }

    // MARK: Spline pieces

    enum Bracket<Sample> {
        case exact(Sample)
        /// The target is outside the samples: the nearest one.
        case clamped(Sample)
        /// `above` is the nearest sample with a longer focal length and `below` the nearest
        /// shorter one; the outer samples are the next ones on each side.
        case between(outerAbove: Sample?, above: Sample, below: Sample, outerBelow: Sample?)
    }

    /// `samples` must not be empty.
    static func bracket<Sample>(_ samples: [Sample], focal: Double, key: (Sample) -> Double) -> Bracket<Sample> {
        var above: [Sample] = []
        var below: [Sample] = []
        for sample in samples {
            let sampleFocal = key(sample)
            if sampleFocal == focal { return .exact(sample) }
            if sampleFocal > focal { above.append(sample) } else { below.append(sample) }
        }
        above.sort { key($0) < key($1) }   // nearest longer focal first
        below.sort { key($0) > key($1) }   // nearest shorter focal first
        guard let nearestAbove = above.first else { return .clamped(below[0]) }
        guard let nearestBelow = below.first else { return .clamped(nearestAbove) }
        return .between(
            outerAbove: above.count > 1 ? above[1] : nil, above: nearestAbove, below: nearestBelow,
            outerBelow: below.count > 1 ? below[1] : nil
        )
    }

    /// Cubic Hermite from `y2` (t = 0) to `y3` (t = 1). The tangents are central differences
    /// through the outer points, or the one-sided difference when an outer point is missing.
    /// As documented for the reference, the samples' uneven spacing is not taken into account.
    static func hermite(_ y1: Double?, _ y2: Double, _ y3: Double, _ y4: Double?, _ t: Double) -> Double {
        let tangent2 = y1.map { (y3 - $0) * 0.5 } ?? (y3 - y2)
        let tangent3 = y4.map { ($0 - y2) * 0.5 } ?? (y3 - y2)
        let t2 = t * t
        let t3 = t2 * t
        return (2 * t3 - 3 * t2 + 1) * y2 + (t3 - 2 * t2 + t) * tangent2 + (-2 * t3 + 3 * t2) * y3 + (t3 - t2) * tangent3
    }
}
