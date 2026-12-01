import Foundation
import PhotoDomain
import PhotoParsers

/// Resolves a user-imported Adobe LCP for one shot (S17 brief section 4 "LCP sub-profile
/// selection", proposed; Adobe leaves the choice to the application). Written from Adobe's camera
/// model report and the brief; the independent oracle (`s17_oracle.py lcp-resolve`) implements the
/// same rule and `Tests/Fixtures/lens/lcp-expected.json` pins it.
///
/// - **Geometry (distortion, lateral CA):** among the sub-profiles that carry the component, for
///   each focal length the one with the **largest focus distance** (missing = 0), ties broken by
///   the aperture nearest f/8 (APEX 6), then the smaller APEX, then file order. Every number is
///   interpolated **linearly in focal length** between the two bracketing focal lengths; outside the
///   calibrated range the nearest is used and flagged (never extrapolated).
/// - **Vignetting:** for each focal length, at its largest focus distance, linearly in **APEX**
///   aperture between the shot's bracketing apertures (a shot within 1e-4 APEX of a calibrated
///   aperture uses it exactly; LCPs store APEX to six decimals), then linearly in focal length.
/// - A chromatic or vignette model without a focal length or image centre inherits it from the
///   sub-profile's PerspectiveModel.
/// - `calibCrop` is the file's SensorFormatFactor (missing: the photo's crop, flag
///   `lcpSensorUnknown`); `calibAspect` the first recorded calibration frame's long ÷ short side
///   (else 1.5). Every LCP resolution carries `lcpConventionUnverified` (C17-4: the per-axis centre
///   and focal × the longer side were observed on the user's own profiles only).
public enum LCPEvaluator {
    public static let apexSnap = 1e-4
    /// APEX of f/8.
    public static let preferredApex = 6.0

    public struct Calibration: Sendable, Hashable {
        public let calibCrop: Double
        public let calibAspect: Double
        public let sensorUnknown: Bool
    }

    public static func calibration(_ profile: LCPProfile, imageCrop: Double) -> Calibration {
        let aspect = profile.calibrationImageSize.map { size -> Double in
            let long = Double(max(size.width, size.height)), short = Double(min(size.width, size.height))
            return short > 0 ? long / short : 1.5
        } ?? 1.5
        if let factor = profile.sensorFormatFactor, factor.isFinite, factor > 0 {
            return Calibration(calibCrop: factor, calibAspect: aspect, sensorUnknown: false)
        }
        return Calibration(calibCrop: imageCrop, calibAspect: aspect, sensorUnknown: true)
    }

    /// The resolution for one shot; `focal` must be known (the caller decides the focal source).
    public static func resolve(
        _ profile: LCPProfile, focal: Double, fNumber: Double?, imageCrop: Double, orientation: ExifOrientation
    ) throws(PhotoError) -> LensProfileResolution {
        var flags: Set<LensResolutionFlag> = [.lcpConventionUnverified]
        let calibration = calibration(profile, imageCrop: imageCrop)
        if calibration.sensorUnknown { flags.insert(.lcpSensorUnknown) }
        let rectilinear = profile.subProfiles.filter { $0.geometryKind != .fisheye }
        if rectilinear.isEmpty { flags.insert(.unsupportedModel) }

        // Distortion.
        var distortion: LensDistortionTerms?
        let geometric = rectilinear.filter { $0.usableForDistortion && $0.geometry != nil }
        if let (sample, outside) = geometrySample(geometric, focal: focal, numbers: { sub in
            guard let model = sub.geometry, let numbers = acmNumbers(model, inherit: nil, termCount: 5) else { return nil }
            return numbers
        }) {
            if outside { flags.insert(.distortionOutsideCalibratedRange) }
            distortion = .acm(try acmModel(sample, termCount: 5))
        }

        // Lateral chromatic aberration (both chromatic models needed).
        var tca: LensTCATerms?
        let chromatic = rectilinear.filter(\.usableForChromaticAberration)
        if let (sample, outside) = geometrySample(chromatic, focal: focal, numbers: { sub in
            guard let red = sub.chromaticRedGreen, let blue = sub.chromaticBlueGreen,
                  let r = acmNumbers(red, inherit: sub.geometry, termCount: 5), let b = acmNumbers(blue, inherit: sub.geometry, termCount: 5)
            else { return nil }
            return r + [red.scaleFactor] + b + [blue.scaleFactor]
        }) {
            if outside { flags.insert(.chromaticAberrationOutsideCalibratedRange) }
            let red = Array(sample[0..<9]), blue = Array(sample[10..<19])
            tca = .acm(
                red: try LensACMChromatic(model: try acmModel(red, termCount: 5), scale: sample[9]),
                blue: try LensACMChromatic(model: try acmModel(blue, termCount: 5), scale: sample[19])
            )
        }

        // Vignetting.
        var vignetting: LensVignettingTerms?
        let vignetted = rectilinear.filter { $0.usableForVignetting }
        if !vignetted.isEmpty {
            if let fNumber, fNumber > 0 {
                if let (sample, outside) = vignettingSample(vignetted, focal: focal, apex: 2 * log2(fNumber)) {
                    if outside { flags.insert(.vignettingOutsideCalibratedRange) }
                    vignetting = .acm(try acmModel(sample, termCount: 3))
                }
            } else {
                flags.insert(.noAperture)
            }
        }
        if distortion == nil, tca == nil, vignetting == nil, !rectilinear.isEmpty { flags.insert(.unsupportedModel) }
        return try LensProfileResolution(
            distortion: distortion, tca: tca, vignetting: vignetting, flags: Array(flags), imageCrop: imageCrop, orientation: orientation,
            realFocal: focal
        )
    }

    // MARK: Numbers of one model: focalX, focalY, centerX, centerY, terms…

    /// The model's numbers, inheriting a missing focal length or centre from `inherit` (the
    /// sub-profile's PerspectiveModel); nil when no focal length is known.
    static func acmNumbers(_ model: LCPModel, inherit: LCPModel?, termCount: Int) -> [Double]? {
        guard let fx = model.focalLengthX ?? inherit?.focalLengthX, let fy = model.focalLengthY ?? inherit?.focalLengthY ?? model.focalLengthX
        else { return nil }
        let terms: [Double] = termCount == 3 ? model.vignette : model.radial + model.tangential
        guard terms.count == termCount else { return nil }
        return [fx, fy, model.imageXCenter, model.imageYCenter] + terms
    }

    static func acmModel(_ numbers: [Double], termCount: Int) throws(PhotoError) -> LensACMModel {
        try LensACMModel(focalX: numbers[0], focalY: numbers[1], centerX: numbers[2], centerY: numbers[3], terms: Array(numbers[4..<(4 + termCount)]),
                         termCount: termCount)
    }

    // MARK: Selection

    /// The geometry rule: one sub-profile per focal length, then linear in focal length.
    static func geometrySample(
        _ subs: [LCPSubProfile], focal: Double, numbers: (LCPSubProfile) -> [Double]?
    ) -> (numbers: [Double], outside: Bool)? {
        var byFocal: [Double: (sub: LCPSubProfile, numbers: [Double], index: Int)] = [:]
        for (index, sub) in subs.enumerated() {
            guard let f = sub.focalLength, let values = numbers(sub) else { continue }
            if let current = byFocal[f] {
                if prefers(sub, index, over: current.sub, current.index) { byFocal[f] = (sub, values, index) }
            } else {
                byFocal[f] = (sub, values, index)
            }
        }
        let points = byFocal.map { (focal: $0.key, numbers: $0.value.numbers) }
        return linear(points, at: focal)
    }

    /// Largest focus distance first, then the APEX nearest f/8, then the smaller APEX, then file order.
    static func prefers(_ a: LCPSubProfile, _ ai: Int, over b: LCPSubProfile, _ bi: Int) -> Bool {
        let da = a.focusDistance ?? 0, db = b.focusDistance ?? 0
        if da != db { return da > db }
        let aa = a.apertureValueAPEX ?? .infinity, ab = b.apertureValueAPEX ?? .infinity
        let na = abs(aa - preferredApex), nb = abs(ab - preferredApex)
        if na != nb { return na < nb }
        if aa != ab { return aa < ab }
        return ai < bi
    }

    /// The vignetting rule: per focal length, at its largest focus distance, linear in APEX; then
    /// linear in focal length.
    static func vignettingSample(_ subs: [LCPSubProfile], focal: Double, apex: Double) -> (numbers: [Double], outside: Bool)? {
        var groups: [Double: [LCPSubProfile]] = [:]
        for sub in subs { if let f = sub.focalLength { groups[f, default: []].append(sub) } }
        var outsideAny = false
        var perFocal: [(focal: Double, numbers: [Double])] = []
        for (f, group) in groups {
            let farthest = group.map { $0.focusDistance ?? 0 }.max() ?? 0
            var points: [(focal: Double, numbers: [Double])] = []
            var seen = Set<Double>()
            for sub in group where (sub.focusDistance ?? 0) == farthest {
                guard let av = sub.apertureValueAPEX, let model = sub.vignette, let values = acmNumbers(model, inherit: sub.geometry, termCount: 3),
                      !seen.contains(av)
                else { continue }
                seen.insert(av)
                points.append((av, values))
            }
            // Snap a shot within 1e-4 APEX of a calibrated aperture.
            let target = points.first(where: { abs($0.focal - apex) <= apexSnap })?.focal ?? apex
            guard let (values, outside) = linear(points, at: target) else { continue }
            outsideAny = outsideAny || outside
            perFocal.append((f, values))
        }
        guard let (values, outside) = linear(perFocal, at: focal) else { return nil }
        return (values, outside || outsideAny)
    }

    /// Piecewise-linear interpolation of number lists keyed by one coordinate; the nearest end
    /// outside the range (flagged).
    static func linear(_ points: [(focal: Double, numbers: [Double])], at x: Double) -> (numbers: [Double], outside: Bool)? {
        let sorted = points.sorted { $0.focal < $1.focal }
        guard let first = sorted.first, let last = sorted.last else { return nil }
        if x < first.focal { return (first.numbers, true) }
        if x > last.focal { return (last.numbers, true) }
        for index in sorted.indices {
            let point = sorted[index]
            if point.focal == x { return (point.numbers, false) }
            if index + 1 < sorted.count, sorted[index + 1].focal > x {
                let next = sorted[index + 1]
                let t = (x - point.focal) / (next.focal - point.focal)
                return (zip(point.numbers, next.numbers).map { $0 + ($1 - $0) * t }, false)
            }
        }
        return (last.numbers, false)
    }
}
