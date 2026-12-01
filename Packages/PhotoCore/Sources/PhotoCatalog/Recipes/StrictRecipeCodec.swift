import Foundation
import PhotoContracts
import PhotoDomain
import PhotoParsers

/// The production ``RecipeCodec``: PhotoParsers' strict recipe decoder mapped to Domain values
/// (S05 brief section 4.4). PhotoParsers depends on no project module, so the mapping lives
/// here, beside the only writer of recipe rows.
///
/// Errors: at write (`.write`) every rejection is `invalidInput` (nothing is written); at read
/// (`.read`) an unsupported operation, version or feature is `unsupportedOperation` (rendering
/// is blocked and the bytes are kept), anything else `integrityFailure`.
///
/// **Graph v3 slots (G3; `GraphRegistry`).** Every decoded operation is checked against the
/// registry before it is mapped: an operation whose row is not marked available in this build
/// is refused **here**, the single place every stored or about-to-be-stored recipe passes —
/// `unsupportedOperation` at read (Develop shows "not rendered", export refuses the photo, the
/// bytes are kept) and `invalidInput` at write. The parser already reports a declared
/// operation it has no parameter parser for as unsupported; this gate also covers a slice
/// whose parser has merged while its slot is still switched off. Nothing is ever skipped.
///
/// **Highlights and Shadows (S09b, ADR-063 item 3).** Every field of `basicTone` v1 is mapped
/// and rendered; the earlier refusal of a non-zero Highlights or Shadows value (ADR-058.2) is
/// gone. The recipe format did not change.
///
/// **Noise reduction (S13).** `noiseReduction` v1 reserves Luminance Detail, Color Detail and
/// Color Smoothness: a value other than the default for one of them is refused here
/// (`unsupportedOperation` at read, `invalidInput` at write). Whether a file's decoder can apply
/// Luminance noise reduction (decoder 8 only, ADR-060 item 2) is a per-photo question answered
/// where the decode configuration is resolved, not here.
///
/// **Dehaze (ADR-130).** `dehaze` version 1 is mapped with its recorded version (card 5's
/// approximation, labelled "approximate — not matching Lightroom"); a later version this build does
/// not render stays unsupported (the parser has no case for it).
public struct StrictRecipeCodec: RecipeCodec {
    public init() {}

    public func decode(_ bytes: Data, ownerAssetID: AssetID, context: RecipeDecodeContext) throws(PhotoError) -> DevelopRecipe {
        let parsed: ParsedRecipe
        do {
            parsed = try RecipeDecoder.decode([UInt8](bytes), expectedAssetID: ownerAssetID.description)
        } catch {
            throw Self.map((error as Any) as? ParseFailure, context: context)
        }
        var provider: RecipeProviderConfig
        switch parsed.providerConfig {
        case .providerDefault(let kind):
            provider = RecipeProviderConfig(kind: kind, decoderSelection: RecipeProviderConfig.providerDefault)
        case .pinned(let kind, let providerID, let decoderVersion):
            provider = .pinned(kind: kind, providerID: providerID, decoderVersion: decoderVersion)
        case .rendered(let providerID, let version):
            provider = .rendered(providerID: providerID, version: version)
        }
        // ADR-101: the recorded built-in lens correction (absent on every recipe written before it).
        if let builtIn = parsed.builtInLensCorrection {
            provider = provider.with(builtInLensCorrection: BuiltInLensCorrection(enabled: builtIn.enabled, policy: builtIn.policy, rule: builtIn.rule))
        }
        var exposure = ExposureValue.zero
        var tone = BasicToneValues.identity
        var whiteBalance = WhiteBalanceSetting.asShot
        var noiseReduction = NoiseReductionValues.defaults
        var sharpen = SharpenValues.defaults
        var detailBand = DetailBandValues.identity
        var presence = PresenceValues.identity
        var colorMixer = ColorMixerValues.identity
        var toneCurve = ToneCurveValues.identity
        var colorGrade = ColorGradeValues.identity
        var vignette = VignetteValues.identity
        var grain = GrainValues.identity
        var crop = CropValues.identity
        var perspective = PerspectiveValues.identity
        var lensProfile = LensProfileValues.identity
        var lensManual = LensManualValues.identity
        var caAuto = CAAutoValues.identity
        var cameraLook = CameraLookValues.identity
        var defringe = DefringeValues.identity
        var dehaze = DehazeValues.identity
        for (index, operation) in parsed.operations.enumerated() {
            try Self.requireAvailable(operationID: operation.id, context: context)
            // A slice that fills a slot adds its mapping here.
            switch operation {
            case .exposure(let hundredths):
                exposure = try ExposureValue(hundredths: hundredths)
            case .basicTone(let contrast, let highlights, let shadows, let whites, let blacks):
                // ADR-144: the recorded version is kept (1: OP-TONE-BASIC-1, 2: T10 Whites/Blacks); a version this build
                // does not render is unsupported (read) or refused (write), never rendered as another version.
                let version = parsed.operationVersion(at: index)
                try Self.requireRenderable(BasicToneValues.operationID, version: version, in: BasicToneValues.renderableVersions, context: context)
                tone = try BasicToneValues(contrast: contrast, highlights: highlights, shadows: shadows, whites: whites, blacks: blacks,
                                           version: version)
            case .whiteBalance(let mode, let temperature, let tint):
                guard let parsedMode = WhiteBalanceMode(rawValue: mode) else {
                    throw Self.map(ParseFailure(.malformed, "whiteBalance mode is not custom or auto"), context: context)
                }
                whiteBalance = try WhiteBalanceSetting(mode: parsedMode, temperature: temperature, tint: tint)
            case .noiseReduction(let luminance, let luminanceDetail, let luminanceContrast, let color, let colorDetail, let colorSmoothness):
                noiseReduction = try NoiseReductionValues(
                    luminance: luminance, luminanceDetail: luminanceDetail, luminanceContrast: luminanceContrast, color: color,
                    colorDetail: colorDetail, colorSmoothness: colorSmoothness
                )
            case .sharpen(let amount, let radiusTenths, let detail, let masking):
                sharpen = try SharpenValues(amount: amount, radiusTenths: radiusTenths, detail: detail, masking: masking)
            case .detailBand(let clarity, let texture, let version):
                // ADR-095.3: the recorded version renders (1: OP-DETAIL-BAND-1, 2: OP-DETAIL-BAND-2).
                detailBand = try DetailBandValues(texture: texture, clarity: clarity, version: version)
            case .presence(let saturation, let vibrance):
                // ADR-144: the recorded version is kept (1: OP-PRESENCE-1, 2: vibrance v2), as for basicTone above.
                let version = parsed.operationVersion(at: index)
                try Self.requireRenderable(PresenceValues.operationID, version: version, in: PresenceValues.renderableVersions, context: context)
                presence = try PresenceValues(saturation: saturation, vibrance: vibrance, version: version)
            case .colorMixer(let mode, let hue, let saturation, let luminance, let gray):
                guard let treatment = MixerMode(rawValue: mode) else {
                    throw Self.map(ParseFailure(.malformed, "colorMixer mode is not color or grayscale"), context: context)
                }
                colorMixer = try ColorMixerValues(mode: treatment, hue: hue, saturation: saturation, luminance: luminance, gray: gray)
            case .toneCurve(let curve):
                // ADR-140: the recorded version is kept (1: S11's curves, 2: V5-PC); a version this build does not
                // render is unsupported (read) or refused (write), never rendered as another version.
                let version = parsed.operationVersion(at: index)
                try Self.requireRenderable(ToneCurveValues.operationID, version: version, in: ToneCurveValues.renderableVersions, context: context)
                toneCurve = try Self.toneCurveValues(curve, version: version)
            case .colorGrade(let shadows, let midtones, let highlights, let global, let balance, let blending):
                colorGrade = try ColorGradeValues(
                    shadows: try Self.gradeRange(shadows), midtones: try Self.gradeRange(midtones), highlights: try Self.gradeRange(highlights),
                    global: try Self.gradeRange(global), balance: balance, blending: blending
                )
            case .postCropVignette(let amount, let midpoint, let roundness, let feather, let highlights, let styleName):
                guard let style = VignetteStyle(rawValue: styleName) else {
                    throw Self.map(ParseFailure(.malformed, "postCropVignette style is not a declared style"), context: context)
                }
                // ADR-140: the recorded version is kept (1: OP-VIGNETTE-PC-1, 2: VG-1), as for the tone curve above.
                let version = parsed.operationVersion(at: index)
                try Self.requireRenderable(VignetteValues.operationID, version: version, in: VignetteValues.renderableVersions, context: context)
                vignette = try VignetteValues(amount: amount, midpoint: midpoint, roundness: roundness, feather: feather,
                                              highlights: highlights, style: style, version: version)
            case .grain(let amount, let size, let roughness, let seed, let version):
                // ADR-103: the recorded version is kept (1 renders OP-GRAIN-1, 4 grain v4; ADR-144: 5 G12). ADR-144: a version
                // this build does not render (5 with ProcessBump2 off) is unsupported on read and refused on write.
                try Self.requireRenderable(GrainValues.operationID, version: version, in: GrainValues.renderableVersions, context: context)
                grain = try GrainValues(amount: amount, size: size, roughness: roughness, seed: seed, version: version)
            case .perspective(let parsed):
                perspective = try Self.perspectiveValues(parsed)
            case .crop(let parsed):
                crop = try Self.cropValues(parsed)
            case .lensProfile(let parsed):
                lensProfile = try Self.lensProfileValues(parsed)
            case .lensManual(let distortion, let amount, let midpoint):
                lensManual = try LensManualValues(distortion: distortion, vignettingAmount: amount, vignettingMidpoint: midpoint)
            case .caAuto(let parsed):
                caAuto = try Self.caAutoValues(parsed)
            case .cameraLook(let id, let version, let sha256):
                // S18a: the reference only. Whether this copy has the look's bytes is a render-time
                // dependency question (`missingProfile`), never a reason to drop the operation.
                cameraLook = CameraLookValues(look: try CameraLookReference(id: id, version: version, sha256: try SHA256Digest(hex: sha256)))
            case .defringe(let parsed):
                // S17d: the Domain initializer validates the ranges and the windows again.
                defringe = try DefringeValues(
                    purpleAmount: parsed.purpleAmount, purpleHueLo: parsed.purpleHueLo, purpleHueHi: parsed.purpleHueHi,
                    greenAmount: parsed.greenAmount, greenHueLo: parsed.greenHueLo, greenHueHi: parsed.greenHueHi
                )
            case .dehaze(let amount, let version):
                // ADR-130: the recorded version is kept (ADR-100.1: a later Dehaze never changes this render).
                dehaze = try DehazeValues(amount: amount, version: version)
            }
        }
        // S13: Luminance Detail, Color Detail and Color Smoothness are reserved fields of
        // `noiseReduction` v1 with no method in this build (ADR-058 item 3, ADR-053 item 1): a
        // non-default value is refused here like Highlights and Shadows, never rendered as the default.
        if noiseReduction.usesUnavailableFields {
            switch context {
            case .write:
                throw PhotoError(.invalidInput, safeDiagnostic: "recipe rejected: \(NoiseReductionValues.unavailableFieldsDiagnostic)")
            case .read:
                throw PhotoError(.unsupportedOperation, safeDiagnostic: "recipe needs a newer build: \(NoiseReductionValues.unavailableFieldsDiagnostic)")
            }
        }
        // S15 (U-10, ADR-053 item 4): only the Highlight Priority vignette style is rendered. A recipe
        // that carries Color Priority or Paint Overlay is refused here like the fields above: never
        // rendered as if it were Highlight Priority, and never written by the app.
        if vignette.usesUnsupportedStyle {
            switch context {
            case .write:
                throw PhotoError(.invalidInput, safeDiagnostic: "recipe rejected: \(VignetteValues.unsupportedStyleDiagnostic)")
            case .read:
                throw PhotoError(.unsupportedOperation, safeDiagnostic: "recipe needs a newer build: \(VignetteValues.unsupportedStyleDiagnostic)")
            }
        }
        var artifacts: [AcceptedArtifactReference] = []
        for reference in parsed.acceptedArtifacts {
            artifacts.append(AcceptedArtifactReference(
                hash: try SHA256Digest(hex: reference.hashHex), role: reference.role, formatID: reference.formatID,
                formatVersion: reference.formatVersion
            ))
        }
        return DevelopRecipe(
            sourceAssetID: ownerAssetID, providerConfig: provider, exposure: exposure, acceptedArtifacts: artifacts, basicTone: tone,
            presence: presence, colorMixer: colorMixer, toneCurve: toneCurve, colorGrade: colorGrade, postCropVignette: vignette, grain: grain,
            graphVersion: parsed.graphVersion, whiteBalance: whiteBalance, noiseReduction: noiseReduction, sharpen: sharpen,
            detailBand: detailBand, crop: crop, perspective: perspective, lensProfile: lensProfile, lensManual: lensManual,
            caAuto: caAuto, cameraLook: cameraLook, defringe: defringe, dehaze: dehaze
        )
    }

    /// S17c: the parsed `caAuto` v1 or (ADR-131) v2 as Domain values (the Domain initializer validates again).
    /// The recorded version is kept (ADR-100.1): a v1 operation decodes with translation 0 and renders as before.
    static func caAutoValues(_ parsed: ParsedCAAuto) throws(PhotoError) -> CAAutoValues {
        guard CAAutoValues.renderableVersions.contains(parsed.version) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "caAuto version \(parsed.version) is not rendered by this build")
        }
        guard let resolved = parsed.resolved else { return CAAutoValues(enabled: parsed.enabled, version: parsed.version) }
        guard let status = CAAutoStatus(rawValue: resolved.status) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "caAuto status is not known")
        }
        let resolution = try CAAutoResolution(status: status, c1R: resolved.c1R, c3R: resolved.c3R, c1B: resolved.c1B, c3B: resolved.c3B,
                                              txR: resolved.txR, tyR: resolved.tyR, txB: resolved.txB, tyB: resolved.tyB, version: parsed.version)
        return CAAutoValues(enabled: parsed.enabled, resolved: resolution)
    }

    /// S17b: the parsed `lensProfile` v1 as Domain values (the Domain initializers validate again).
    static func lensProfileValues(_ parsed: ParsedLensProfile) throws(PhotoError) -> LensProfileValues {
        func token<T: RawRepresentable>(_ text: String, _ type: T.Type) throws(PhotoError) -> T where T.RawValue == String {
            guard let value = T(rawValue: text) else { throw PhotoError(.invalidInput, safeDiagnostic: "lensProfile token is not known") }
            return value
        }
        var reference: LensProfileReference?
        if let profile = parsed.profile {
            reference = try LensProfileReference(
                calibAspect: profile.calibAspect, calibCrop: profile.calibCrop, key: profile.key,
                mountRelation: try token(profile.mountRelation, LensMountRelation.self), name: profile.name,
                source: try token(profile.source, LensProfileSourceID.self), sourceVersion: profile.sourceVersion
            )
        }
        func acm(_ model: ParsedLensProfile.ACM, count: Int) throws(PhotoError) -> LensACMModel {
            try LensACMModel(focalX: model.focal[0], focalY: model.focal[1], centerX: model.imageCenter[0], centerY: model.imageCenter[1],
                             terms: model.terms, termCount: count)
        }
        var resolution: LensProfileResolution?
        if let resolved = parsed.resolved {
            var distortion: LensDistortionTerms?
            switch resolved.distortion {
            case .lensfun(let model, let terms)?:
                switch model {
                case "poly3": distortion = .poly3(k1: terms[0])
                case "poly5": distortion = .poly5(k1: terms[0], k2: terms[1])
                default: distortion = .ptlens(a: terms[0], b: terms[1], c: terms[2])
                }
            case .acm(let model)?: distortion = .acm(try acm(model, count: 5))
            case nil: distortion = nil
            }
            var tca: LensTCATerms?
            switch resolved.tca {
            case .lensfun(let model, let terms)?: tca = model == "linear" ? .linear(red: terms[0], blue: terms[1]) : .poly3(terms)
            case .acm(let red, let blue)?:
                tca = .acm(red: try LensACMChromatic(model: try acm(red, count: 5), scale: red.scale ?? 1),
                           blue: try LensACMChromatic(model: try acm(blue, count: 5), scale: blue.scale ?? 1))
            case nil: tca = nil
            }
            var vignetting: LensVignettingTerms?
            switch resolved.vignetting {
            case .pa(let terms)?: vignetting = .pa(k1: terms[0], k2: terms[1], k3: terms[2])
            case .acm(let model)?: vignetting = .acm(try acm(model, count: 3))
            case nil: vignetting = nil
            }
            var flags: [LensResolutionFlag] = []
            for flag in resolved.flags { flags.append(try token(flag, LensResolutionFlag.self)) }
            guard let orientation = ExifOrientation(rawValue: resolved.orientation) else {
                throw PhotoError(.invalidInput, safeDiagnostic: "lensProfile orientation is not 1...8")
            }
            resolution = try LensProfileResolution(
                centerX: resolved.center[0], centerY: resolved.center[1], distortion: distortion, tca: tca, vignetting: vignetting, flags: flags,
                imageCrop: resolved.imageCrop, orientation: orientation, realFocal: resolved.realFocal
            )
        }
        return try LensProfileValues(
            enabled: parsed.enable, profile: reference, resolved: resolution,
            scales: try LensComponentScales(distortion: parsed.scales.distortion, tca: parsed.scales.tca, vignetting: parsed.scales.vignetting),
            selection: try LensSelection(mode: try token(parsed.selectionMode, LensSelectionMode.self), ruleID: parsed.ruleID),
            shot: try LensShotParameters(
                focalMM: parsed.focalMM, focalSource: try token(parsed.focalSource, LensValueSource.self), fNumber: parsed.fNumber,
                apertureSource: try token(parsed.apertureSource, LensValueSource.self), distanceM: parsed.distanceM
            )
        )
    }

    /// S16b: the parsed `perspective` as Domain values (the parser already enforced every range); the
    /// recorded version renders (ADR-099.3: 1 is OP-PERSPECTIVE-1, 2 is OP-PERSPECTIVE-2).
    static func perspectiveValues(_ parsed: ParsedPerspective) throws(PhotoError) -> PerspectiveValues {
        try PerspectiveValues(
            vertical: parsed.vertical, horizontal: parsed.horizontal, rotateTenths: parsed.rotateTenths, aspect: parsed.aspect, scale: parsed.scale,
            xTenths: parsed.xTenths, yTenths: parsed.yTenths, version: parsed.version
        )
    }

    /// S16: the parsed `crop` v1 as Domain values (the parser already enforced every range).
    static func cropValues(_ parsed: ParsedCrop) throws(PhotoError) -> CropValues {
        let aspect: CropAspect = switch parsed.aspect {
        case .free: .free
        case .original: .original
        case .ratio(let width, let height): .ratio(width: width, height: height)
        }
        return try CropValues(
            left: parsed.left, top: parsed.top, right: parsed.right, bottom: parsed.bottom, angleHundredths: parsed.angleHundredths,
            aspect: aspect, dihedral: DihedralTransform(quarterTurns: parsed.quarterTurns, flipH: parsed.flipH), constrain: parsed.constrain
        )
    }

    /// S11: the decoded `toneCurve` (version 1 or 2, ADR-140) as Domain values (the Domain initializers validate again).
    static func toneCurveValues(_ curve: ParsedToneCurve, version: Int = 1) throws(PhotoError) -> ToneCurveValues {
        func knots(_ list: [ParsedToneCurve.Knot]) -> [CurveKnot] { list.map { CurveKnot(x: $0.x, y: $0.y) } }
        return try ToneCurveValues(
            master: knots(curve.master), red: knots(curve.red), green: knots(curve.green), blue: knots(curve.blue),
            parametric: try ParametricCurveValues(shadows: curve.shadows, darks: curve.darks, lights: curve.lights,
                                                  highlights: curve.highlights, splits: curve.splits),
            version: version
        )
    }

    /// ADR-140: an operation version the parser reads but this build does not render (version 2 while
    /// `ToneProcessV3.isEnabled` is off; ADR-144: presence/basicTone 2 and grain 5 while `ProcessBump2.isEnabled` is off)
    /// is unsupported on read and refused on write, like an unavailable operation.
    static func requireRenderable(_ operationID: String, version: Int, in renderable: Set<Int>, context: RecipeDecodeContext) throws(PhotoError) {
        guard !renderable.contains(version) else { return }
        let reason = "operation \(operationID) version \(version) is not rendered by this build"
        switch context {
        case .write: throw PhotoError(.invalidInput, safeDiagnostic: "recipe rejected: \(reason)")
        case .read: throw PhotoError(.unsupportedOperation, safeDiagnostic: "recipe needs a newer build: \(reason)")
        }
    }

    /// S12: one decoded range of `colorGrade` as Domain values.
    static func gradeRange(_ range: ParsedGradeRange) throws(PhotoError) -> GradeRangeValues {
        try GradeRangeValues(hue: range.hue, saturation: range.saturation, luminance: range.luminance)
    }

    /// The registry gate: the operation must have a row that is marked available in this build.
    static func requireAvailable(operationID: String, context: RecipeDecodeContext) throws(PhotoError) {
        if let entry = GraphRegistry.entry(operationID: operationID), entry.isAvailable { return }
        let reason = "operation \(operationID) is not available in this build"
        switch context {
        case .write:
            throw PhotoError(.invalidInput, safeDiagnostic: "recipe rejected: \(reason)")
        case .read:
            throw PhotoError(.unsupportedOperation, safeDiagnostic: "recipe needs a newer build: \(reason)")
        }
    }

    static func map(_ failure: ParseFailure?, context: RecipeDecodeContext) -> PhotoError {
        let reason = failure?.description ?? "unknown parser failure"
        switch context {
        case .write:
            return PhotoError(.invalidInput, safeDiagnostic: "recipe rejected by the strict decoder: \(reason)")
        case .read:
            if failure?.kind == .unsupported {
                return PhotoError(.unsupportedOperation, safeDiagnostic: "recipe needs a newer build: \(reason)")
            }
            return PhotoError(.integrityFailure, safeDiagnostic: "stored recipe rejected by the strict decoder: \(reason)")
        }
    }
}
