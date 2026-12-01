import Foundation
import PhotoDomain
import PhotoParsers

/// Turns a selected profile into the recipe's assignment (S17 brief sections 3–5): the profile
/// reference and the **resolved** terms at the photo's own focal length, aperture and orientation.
/// Pure: the database, the imported profile and the shot values are its inputs.
///
/// Lensfun (bundled, pinned): the raw database terms interpolated by ``LensfunInterpolation``
/// (cubic Hermite across focal length for distortion and lateral CA; inverse-distance weighting
/// for vignetting; never extrapolated, flagged outside the calibrated range); far focus (1000 m) is
/// assumed and flagged when the file has no distance (ImageIO exposes none for CR3).
/// Imported LCP: ``LCPEvaluator``.
public enum LensProfileResolver {
    /// The profile key of a Lensfun lens: `maker|model` (the database's primary names). This is the
    /// key of the **first** database entry with these names; see ``lensfunKey(_:entry:)``.
    public static func lensfunKey(_ lens: LensfunLens) -> String { "\(lens.primaryMaker)|\(lens.primaryModel)" }

    /// B1 review F2: the pinned database holds about 94 `maker|model` pairs twice (for example two
    /// calibrations of one lens on different sensors). Each entry keeps its own identity: entry `n`
    /// (1-based, database order, among the entries with the same `maker|model`) has the key
    /// `maker|model` for n = 1, as before, and `maker|model#n` for n ≥ 2. The matcher's candidate IDs
    /// carry the same suffix. No Lensfun model name contains `#`.
    public static func lensfunKey(_ lens: LensfunLens, entry: Int) -> String { lensfunKey(lens) + entrySuffix(entry) }

    /// `""` for the first entry with a `maker|model`, `#n` for the n-th (n ≥ 2).
    public static func entrySuffix(_ entry: Int) -> String { entry >= 2 ? "#\(entry)" : "" }

    /// The entry number of `lens` among the database entries with its `maker|model` (1 when it is
    /// the only one, or not in `database`).
    public static func lensfunEntry(_ lens: LensfunLens, in database: LensfunDatabase) -> Int {
        let key = lensfunKey(lens)
        var entry = 0
        for other in database.lenses where lensfunKey(other) == key {
            entry += 1
            if other == lens { return entry }
        }
        return 1
    }

    /// The stored key split into `maker|model` and its entry number (1 without a `#n` suffix).
    public static func splitLensfunKey(_ key: String) -> (key: String, entry: Int) {
        guard let hash = key.lastIndex(of: "#") else { return (key, 1) }
        let digits = key[key.index(after: hash)...]
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }), let entry = Int(digits), entry >= 2 else { return (key, 1) }
        return (String(key[..<hash]), entry)
    }

    /// The database entry a stored Lensfun key names (``lensfunKey(_:entry:)``), with its entry
    /// number; nil when the database has no such entry.
    public static func lensfunLens(forKey stored: String, in database: LensfunDatabase) -> (lens: LensfunLens, entry: Int)? {
        let (key, wanted) = splitLensfunKey(stored)
        var entry = 0
        for lens in database.lenses where lensfunKey(lens) == key {
            entry += 1
            if entry == wanted { return (lens, entry) }
        }
        return nil
    }

    /// The profile key of an imported LCP: `userLCP|<sha256>`.
    public static func lcpKey(sha256: String) -> String { "userLCP|\(sha256)" }

    /// "Sigma 17-40mm F1.8 DC | Art 025" (the model when it already starts with the maker).
    public static func displayName(_ lens: LensfunLens) -> String {
        let maker = lens.primaryMaker, model = lens.primaryModel
        guard !maker.isEmpty, !model.lowercased().hasPrefix(maker.lowercased()) else { return model }
        return "\(maker) \(model)"
    }

    /// The shot values a resolution uses and where they came from.
    public struct Shot: Sendable, Hashable {
        public var focal: Double?
        public var focalSource: LensValueSource
        public var fNumber: Double?
        public var apertureSource: LensValueSource
        public var distance: Double?

        public init(focal: Double?, focalSource: LensValueSource, fNumber: Double?, apertureSource: LensValueSource, distance: Double? = nil) {
            self.focal = focal
            self.focalSource = focal == nil ? .none : focalSource
            self.fNumber = fNumber
            self.apertureSource = fNumber == nil ? .none : apertureSource
            self.distance = distance
        }

        /// The file's own values (Exif), as an exact match uses them.
        public static func exif(_ shot: LensShotIdentity) -> Shot {
            Shot(focal: shot.focalLength, focalSource: .exif, fNumber: shot.fNumber, apertureSource: .exif)
        }

        var parameters: LensShotParameters? {
            try? LensShotParameters(focalMM: focal, focalSource: focalSource, fNumber: fNumber, apertureSource: apertureSource, distanceM: distance)
        }
    }

    // MARK: Lensfun

    /// `entry`: the lens's entry number among the database entries with its `maker|model`
    /// (``lensfunEntry(_:in:)``); it names the stored key (``lensfunKey(_:entry:)``).
    public static func lensfunAssignment(
        lens: LensfunLens, entry: Int = 1, mountRelation: LensMountRelation, sourceVersion: String, imageCrop: Double, orientation: ExifOrientation,
        shot requested: Shot, selection: LensSelection
    ) -> LensAssignment? {
        guard let reference = try? LensProfileReference(
            calibAspect: min(max(lens.aspectRatio, 0.25), 4), calibCrop: lens.cropFactor, key: lensfunKey(lens, entry: entry), mountRelation: mountRelation,
            name: displayName(lens), source: .lensfun, sourceVersion: sourceVersion
        ) else { return nil }
        var shot = requested
        var flags: [LensResolutionFlag] = []
        if shot.focal == nil, lens.minFocal > 0, lens.minFocal == lens.maxFocal {
            shot.focal = lens.minFocal
            shot.focalSource = requested.focalSource == .none ? .manual : requested.focalSource
            flags.append(.focalFromProfile)
        }
        guard let parameters = shot.parameters else { return nil }
        guard let focal = shot.focal else {
            return LensAssignment(profile: reference, resolved: nil, selection: selection, shot: parameters)
        }
        var distortion: LensDistortionTerms?
        var realFocal = focal
        if CorrectionStatusRules.usesUnsupportedModel(lens, .distortion) {
            flags.append(.unsupportedModel)
        } else if let (sample, note) = LensfunInterpolation.distortion(lens, focal: focal) {
            if note.outsideCalibratedRange { flags.append(.distortionOutsideCalibratedRange) }
            if sample.realFocal > 0, sample.realFocal.isFinite { realFocal = sample.realFocal }
            switch sample.model {
            case .poly3: distortion = .poly3(k1: sample.terms[0])
            case .poly5: distortion = .poly5(k1: sample.terms[0], k2: sample.terms[1])
            case .ptlens:
                if 1 - sample.terms[0] - sample.terms[1] - sample.terms[2] != 0 {
                    distortion = .ptlens(a: sample.terms[0], b: sample.terms[1], c: sample.terms[2])
                } else {
                    flags.append(.unsupportedModel)
                }
            case .none, .acm: flags.append(.unsupportedModel)
            }
        }
        var tca: LensTCATerms?
        if CorrectionStatusRules.usesUnsupportedModel(lens, .chromaticAberration) {
            flags.append(.unsupportedModel)
        } else if let (sample, note) = LensfunInterpolation.tca(lens, focal: focal) {
            if note.outsideCalibratedRange { flags.append(.chromaticAberrationOutsideCalibratedRange) }
            switch sample.model {
            case .linear: tca = .linear(red: sample.terms[0], blue: sample.terms[1])
            case .poly3: tca = .poly3(Array(sample.terms.prefix(6)))
            case .none, .acm: flags.append(.unsupportedModel)
            }
        }
        var vignetting: LensVignettingTerms?
        if CorrectionStatusRules.usesUnsupportedModel(lens, .vignetting) {
            flags.append(.unsupportedModel)
        } else if lens.vignetting.contains(where: { $0.model != .none }) {
            if let aperture = shot.fNumber, aperture > 0 {
                let distance = shot.distance ?? LensfunInterpolation.assumedFocusDistance
                if shot.distance == nil { flags.append(.focusDistanceAssumed) }
                switch LensfunInterpolation.vignetting(lens, focal: focal, aperture: aperture, distance: distance) {
                case .sample(let sample, let note):
                    if note.outsideCalibratedRange { flags.append(.vignettingOutsideCalibratedRange) }
                    vignetting = .pa(k1: sample.terms[0], k2: sample.terms[1], k3: sample.terms[2])
                case .noNearbySample:
                    flags.append(.vignettingNoNearbySample)
                case .unavailable:
                    break
                }
            } else {
                flags.append(.noAperture)
            }
        }
        let resolved = try? LensProfileResolution(
            centerX: lens.centerX, centerY: lens.centerY, distortion: distortion, tca: tca, vignetting: vignetting, flags: flags,
            imageCrop: imageCrop, orientation: orientation, realFocal: realFocal
        )
        return LensAssignment(profile: reference, resolved: resolved, selection: selection, shot: parameters)
    }

    // MARK: Imported LCP

    public static func lcpAssignment(
        _ imported: ImportedLensProfile, mountRelation: LensMountRelation, imageCrop: Double, orientation: ExifOrientation, shot requested: Shot,
        selection: LensSelection
    ) -> LensAssignment? {
        let calibration = LCPEvaluator.calibration(imported.profile, imageCrop: imageCrop)
        let name = imported.profile.displayLensName.isEmpty ? "Imported lens profile" : String(imported.profile.displayLensName.prefix(200))
        guard let reference = try? LensProfileReference(
            calibAspect: min(max(calibration.calibAspect, 0.25), 4), calibCrop: calibration.calibCrop, key: lcpKey(sha256: imported.fileHash),
            mountRelation: mountRelation, name: name, source: .userLCP, sourceVersion: imported.fileHash
        ) else { return nil }
        var shot = requested
        let focals = imported.profile.focalLengths
        if shot.focal == nil, focals.count == 1 {
            shot.focal = focals[0]
            shot.focalSource = requested.focalSource == .none ? .manual : requested.focalSource
        }
        guard let parameters = shot.parameters else { return nil }
        guard let focal = shot.focal else { return LensAssignment(profile: reference, resolved: nil, selection: selection, shot: parameters) }
        var resolved = try? LCPEvaluator.resolve(imported.profile, focal: focal, fNumber: shot.fNumber, imageCrop: imageCrop, orientation: orientation)
        if requested.focal == nil, focals.count == 1, let current = resolved {
            resolved = try? LensProfileResolution(
                centerX: current.centerX, centerY: current.centerY, distortion: current.distortion, tca: current.tca, vignetting: current.vignetting,
                flags: current.flags + [.focalFromProfile], imageCrop: current.imageCrop, orientation: current.orientation,
                realFocal: current.realFocal
            )
        }
        return LensAssignment(profile: reference, resolved: resolved, selection: selection, shot: parameters)
    }
}

/// Shared model checks of the status builder and the resolver.
enum CorrectionStatusRules {
    /// The adobe camera model ("acm") entries of the Lensfun format are not evaluated by this build.
    static func usesUnsupportedModel(_ lens: LensfunLens, _ component: LensComponent) -> Bool {
        switch component {
        case .distortion: lens.distortion.first { $0.model != .none }?.model == .acm
        case .chromaticAberration: lens.tca.first { $0.model != .none }?.model == .acm
        case .vignetting: lens.vignetting.first { $0.model != .none }?.model == .acm
        }
    }
}
