import Foundation

/// A native value of one preset setting (INT-3). Every setting of a ``PresetRecipeDelta`` is one
/// of these, under a native field path of ``PresetFieldTable``.
public enum PresetSettingValue: Sendable, Hashable, CustomStringConvertible {
    /// An integer in the field's own stored units (Exposure in hundredths of an EV, Radius in
    /// tenths of a pixel, Rotate/X/Y of the Transform in tenths).
    case integer(Int)
    /// A point curve's knots.
    case knots([CurveKnot])
    /// The three parametric splits, set together.
    case splits([Int])
    /// A categorical value (the mixer treatment `color`/`grayscale`, the vignette style, the
    /// crop's Constrain flag `on`/`off`).
    case token(String)
    /// The white balance as one setting: As Shot (the operation removed) or explicit.
    case whiteBalance(WhiteBalanceSetting)
    /// A crop rectangle and straighten angle in the photo's displayed frame, without turns (a
    /// Lightroom preset's crop; never stored in a native preset).
    case crop(CropValues)

    public var description: String {
        switch self {
        case .integer(let value): "\(value)"
        case .knots(let knots): knots.map(\.description).joined()
        case .splits(let splits): splits.map(String.init).joined(separator: "/")
        case .token(let token): token
        case .whiteBalance(let setting): setting.description
        case .crop(let crop): crop.description
        }
    }
}

/// What a field accepts.
public enum PresetValueKind: Sendable, Hashable {
    case integer(ClosedRange<Int>)
    case knots
    case splits
    case token([String])
    case whiteBalance
    case crop
}

/// What applying a delta needs beyond the values themselves.
public struct PresetApplyContext: Sendable, Hashable {
    /// The seed grain takes on a photo that has none (ADR-103: the fixed seed of a new grain v4 operation).
    public let grainSeed: UInt32?
    /// The photo's oriented source size: a Transform refits a crop whose Constrain is on.
    public let geometrySource: GeometrySourceSize?

    public init(grainSeed: UInt32? = nil, geometrySource: GeometrySourceSize? = nil) {
        self.grainSeed = grainSeed
        self.geometrySource = geometrySource
    }
}

/// One native preset setting: a parameter of one operation, how it is read from the operation
/// values and set into them, and the settings-registry field it belongs to.
public struct PresetField: Sendable {
    /// `basicTone.contrast`, `colorMixer.hue.red`, `toneCurve.parametric.splits`: the native field
    /// path (the S20a `operationID.paramKey` form, one level finer where a registry field holds
    /// several values, such as the eight bands of a mixer array).
    public let path: String
    /// "Contrast", "Red Hue", "Curve Shadows".
    public let title: String
    public let operation: String
    public let version: Int
    /// The settings-registry field the setting belongs to (`colorMixer.hue` for `colorMixer.hue.red`).
    public let registryPath: SettingsFieldPath
    public let kind: PresetValueKind
    public let defaultValue: PresetSettingValue
    /// False for a setting only an imported Lightroom preset carries (the crop): a native preset
    /// never stores it and New Preset never offers it.
    public let storable: Bool
    /// False for a setting a Lightroom-format export never writes in this build because its
    /// mapping is unverified (the Transform: E-PERSP). New Preset leaves such rows unchecked by
    /// default, so the default preset can be exported completely; the user may still check them.
    public var exportable: Bool { storable && operation != PerspectiveValues.operationID }
    let read: @Sendable (DevelopValues) -> PresetSettingValue
    let apply: @Sendable (PresetSettingValue, inout DevelopValues, PresetApplyContext) -> Void

    /// The value this setting has in `values`.
    public func value(in values: DevelopValues) -> PresetSettingValue { read(values) }

    public func isDefault(_ value: PresetSettingValue) -> Bool { value == defaultValue }

    /// Whether the value is one this field stores (type and range).
    public func accepts(_ value: PresetSettingValue) -> Bool {
        switch (kind, value) {
        case (.integer(let range), .integer(let number)): range.contains(number)
        case (.knots, .knots(let knots)): ToneCurveValues.isValid(knots)
        case (.splits, .splits(let splits)): ParametricCurveValues.areValidSplits(splits)
        case (.token(let tokens), .token(let token)): tokens.contains(token)
        case (.whiteBalance, .whiteBalance): true
        case (.crop, .crop): true
        default: false
        }
    }
}

/// The table of every setting a develop preset can hold in this build (INT-3; S22a "only
/// operations that exist in this build"; S22c native presets), one block per operator slice. A
/// slice that adds an operation adds its fields here, its rows to the settings registry, its
/// import converters and export encoders (PhotoInterchange) and its capability; the
/// "How to add an operator" checklist on ``GraphRegistry`` lists them.
///
/// Field order is the application order (the canonical recipe order of the operations).
public enum PresetFieldTable {
    public static let all: [PresetField] = whiteBalanceAndNoise + lens + exposureAndTone + presenceAndMixer + curves + grading + detail
        + lateralCA + geometry + defringe + effects

    private static let index: [String: PresetField] = Dictionary(uniqueKeysWithValues: all.map { ($0.path, $0) })

    public static func field(_ path: String) -> PresetField? { index[path] }

    /// The fields a native preset may store, in table order.
    public static var storable: [PresetField] { all.filter(\.storable) }

    /// The fields of one settings-registry field path.
    public static func fields(of registryPath: SettingsFieldPath) -> [PresetField] {
        all.filter { $0.registryPath == registryPath }
    }

    // MARK: Paths

    public static let exposurePath = "exposure.ev"
    public static let whiteBalancePath = "whiteBalance.setting"
    public static let mixerModePath = "colorMixer.mode"
    public static let splitsPath = "toneCurve.parametric.splits"
    public static let vignetteStylePath = "postCropVignette.style"
    public static let cropPath = "crop.geometry"
    public static let cropConstrainPath = "crop.constrain"
    /// ADR-130: Dehaze (approximate — not matching Lightroom).
    public static let dehazePath = "\(DehazeValues.operationID).amount"

    public static func tonePath(_ field: ToneField) -> String { "\(BasicToneValues.operationID).\(field.rawValue)" }
    public static func detailBandPath(_ field: DetailBandField) -> String { "\(DetailBandValues.operationID).\(field.recipeKey)" }
    public static func presencePath(_ field: PresenceField) -> String { "\(PresenceValues.operationID).\(field.rawValue)" }
    public static func mixerPath(_ field: MixerField, _ band: HueBand) -> String { "\(ColorMixerValues.operationID).\(field.rawValue).\(band.name)" }
    public static func curvePath(_ kind: CurveKind) -> String { "\(ToneCurveValues.operationID).\(kind.rawValue)" }
    public static func parametricPath(_ field: ParametricField) -> String { "\(ToneCurveValues.operationID).parametric.\(field.rawValue)" }
    public static func gradePath(_ field: GradeField) -> String { "\(ColorGradeValues.operationID).\(field.token)" }
    public static func sharpenPath(_ field: SharpenField) -> String { "\(SharpenValues.operationID).\(field.recipeKey)" }
    public static func noisePath(_ field: NoiseReductionField) -> String { "\(NoiseReductionValues.operationID).\(field.rawValue)" }
    public static func vignettePath(_ field: VignetteField) -> String { "\(VignetteValues.operationID).\(field.rawValue)" }
    public static func grainPath(_ field: GrainField) -> String { "\(GrainValues.operationID).\(field.rawValue)" }
    public static func perspectivePath(_ field: PerspectiveField) -> String { "\(PerspectiveValues.operationID).\(field.rawValue)" }
    /// S17b (batch B1-H): Enable Profile Corrections, the three profile amounts and the Manual tab.
    public static let lensEnablePath = "\(LensProfileValues.operationID).enable"
    public static func lensScalePath(_ field: LensScaleField) -> String { "\(LensProfileValues.operationID).scales.\(field.rawValue)" }
    public static func lensManualPath(_ field: LensManualField) -> String {
        switch field {
        case .distortion: "\(LensManualValues.operationID).distortion"
        case .vignettingAmount: "\(LensManualValues.operationID).vignetting.amount"
        case .vignettingMidpoint: "\(LensManualValues.operationID).vignetting.midpoint"
        }
    }
    /// S17c: Remove Chromatic Aberration (the switch only; each photo keeps its own estimate).
    public static let caAutoEnabledPath = "\(CAAutoValues.operationID).enabled"
    /// S17d (batch B1-J): one Defringe number, `defringe.purpleAmount` … `defringe.greenHueHi`.
    public static func defringePath(_ field: DefringeField) -> String { "\(DefringeValues.operationID).\(field.recipeKey)" }

    // MARK: Construction

    private static func integer(
        _ path: String, _ title: String, operation: String, version: Int, registry: String, range: ClosedRange<Int>, default value: Int,
        read: @escaping @Sendable (DevelopValues) -> Int, apply: @escaping @Sendable (Int, inout DevelopValues, PresetApplyContext) -> Void
    ) -> PresetField {
        PresetField(
            path: path, title: title, operation: operation, version: version,
            registryPath: SettingsFieldPath(operationID: operation, paramKey: registry), kind: .integer(range), defaultValue: .integer(value),
            storable: true, read: { .integer(read($0)) },
            apply: { setting, values, context in
                guard case .integer(let number) = setting, range.contains(number) else { return }
                apply(number, &values, context)
            }
        )
    }

    // MARK: S08 white balance, S13 noise reduction (provider stage)

    private static let whiteBalanceAndNoise: [PresetField] = [
        PresetField(
            path: whiteBalancePath, title: "White Balance", operation: WhiteBalanceSetting.operationID, version: WhiteBalanceSetting.algorithmVersion,
            registryPath: SettingsFieldPath(operationID: WhiteBalanceSetting.operationID, paramKey: "setting"), kind: .whiteBalance,
            defaultValue: .whiteBalance(.asShot), storable: true, read: { .whiteBalance($0.whiteBalance) },
            apply: { setting, values, _ in
                guard case .whiteBalance(let whiteBalance) = setting else { return }
                values.whiteBalance = whiteBalance
            }
        ),
    ] + NoiseReductionField.displayOrder.map { field in
        integer(
            noisePath(field), field.historyLabel, operation: NoiseReductionValues.operationID, version: NoiseReductionValues.algorithmVersion,
            registry: field.rawValue, range: NoiseReductionValues.range, default: field.defaultValue, read: { $0.noiseReduction[field] },
            apply: { number, values, _ in values.noiseReduction = values.noiseReduction.with(field, number) }
        )
    }

    // MARK: S17b lens corrections (vignetting stage), S17c automatic lateral CA (geometry stage)

    /// The lens settings a preset may hold (INT-3's pattern, batch B1-H; structural, unverified
    /// units). **A preset never carries a profile**: not its name, file, digest or resolved terms
    /// (nothing derived from an imported LCP or from the Lensfun database is a preset setting,
    /// ADR-031 item 5); Enable switches the photo's own assignment, and the amounts and the Manual
    /// controls are plain numbers. The registry field of the amounts is `lensProfile.scales`, of
    /// the two vignetting controls `lensManual.vignetting`.
    private static let lens: [PresetField] = [
        integer(
            lensEnablePath, "Enable Profile Corrections", operation: LensProfileValues.operationID, version: LensProfileValues.algorithmVersion,
            registry: "enable", range: 0...1, default: 0, read: { $0.lensProfile.enabled ? 1 : 0 },
            apply: { number, values, _ in values.lensProfile = values.lensProfile.with(enabled: number == 1) }
        ),
    ] + [LensScaleField.distortion, .vignetting, .tca].map { field in
        integer(
            lensScalePath(field), field.historyLabel, operation: LensProfileValues.operationID, version: LensProfileValues.algorithmVersion,
            registry: "scales", range: LensScaleField.range, default: LensScaleField.defaultValue, read: { $0.lensProfile.scales[field] },
            apply: { number, values, _ in values.lensProfile = values.lensProfile.with(field, number) }
        )
    } + LensManualField.allCases.map { field in
        integer(
            lensManualPath(field), field.historyLabel, operation: LensManualValues.operationID, version: LensManualValues.algorithmVersion,
            registry: field == .distortion ? "distortion" : "vignetting", range: field.range, default: field.defaultValue,
            read: { $0.lensManual[field] },
            apply: { number, values, _ in values.lensManual = values.lensManual.with(field, number) }
        )
    }

    /// S17d (batch B1-J; INT-3's pattern, re-made from S17d's `DefringePresetDelta` rows; structural,
    /// unverified units; OP-DEFRINGE-1 is a candidate until E-DF): the six Defringe numbers, after the
    /// geometry stage (the canonical order). The registry field of a colour's three numbers is
    /// `defringe.purple` / `defringe.green`. Each number alone sets its field as a drag of that row
    /// does (a hue endpoint is clamped to the colour's other endpoint); a delta that sets several
    /// numbers then sets each colour's window **as a whole** (``PresetRecipeDelta/applied(to:geometrySource:)``
    /// with ``DefringePresetDelta``), so a preset's window is never cut by the photo's old one.
    private static let defringe: [PresetField] = DefringeField.displayOrder.map { field in
        integer(
            defringePath(field), "Defringe \(field.label)", operation: DefringeValues.operationID, version: DefringeValues.algorithmVersion,
            registry: field.color.rawValue, range: field.range, default: field.defaultValue, read: { $0.defringe[field] },
            apply: { number, values, _ in values.defringe = values.defringe.with(field, number) }
        )
    }

    /// S17c: the switch of OP-CA-AUTO-1. A photo's estimate is never a preset setting.
    private static let lateralCA: [PresetField] = [
        integer(
            caAutoEnabledPath, LensEditLabels.removeChromaticAberration, operation: CAAutoValues.operationID, version: CAAutoValues.algorithmVersion,
            registry: "enabled", range: 0...1, default: 0, read: { $0.caAuto.enabled ? 1 : 0 },
            apply: { number, values, _ in values.caAuto = values.caAuto.with(enabled: number == 1) }
        ),
    ]

    // MARK: S04 exposure, S14 Clarity/Texture, S09 Basic tone

    private static let exposureAndTone: [PresetField] = [
        integer(
            exposurePath, "Exposure", operation: ExposureValue.operationID, version: ExposureValue.algorithmVersion, registry: "ev",
            range: ExposureValue.minimumHundredths...ExposureValue.maximumHundredths, default: 0, read: { $0.exposure.hundredths },
            apply: { number, values, _ in if let exposure = try? ExposureValue(hundredths: number) { values.exposure = exposure } }
        ),
    ] + DetailBandField.displayOrder.map { field in
        integer(
            detailBandPath(field), field.label, operation: DetailBandValues.operationID, version: DetailBandValues.algorithmVersion,
            registry: field.recipeKey, range: DetailBandValues.range, default: 0, read: { $0.detailBand[field] },
            apply: { number, values, _ in values.detailBand = values.detailBand.with(field, number) }
        )
    } + [
        // ADR-130: Dehaze after Clarity (Lightroom's Presence order); the recorded version is kept.
        integer(
            dehazePath, DehazeStatus.label, operation: DehazeValues.operationID, version: DehazeValues.algorithmVersion,
            registry: "amount", range: DehazeValues.range, default: 0, read: { $0.dehaze.amount },
            apply: { number, values, _ in values.dehaze = values.dehaze.with(amount: number) }
        ),
    ] + ToneField.allCases.map { field in
        integer(
            tonePath(field), field.label, operation: BasicToneValues.operationID, version: BasicToneValues.algorithmVersion,
            registry: field.rawValue, range: BasicToneValues.minimum...BasicToneValues.maximum, default: 0, read: { $0.basicTone[field] },
            apply: { number, values, _ in values.basicTone = values.basicTone.with(field, number) }
        )
    }

    // MARK: S10 presence, treatment and mixer

    private static let presenceAndMixer: [PresetField] = [PresenceField.vibrance, .saturation].map { field in
        integer(
            presencePath(field), field.label, operation: PresenceValues.operationID, version: PresenceValues.algorithmVersion,
            registry: field.rawValue, range: PresenceValues.minimum...PresenceValues.maximum, default: 0, read: { $0.presence[field] },
            apply: { number, values, _ in values.presence = values.presence.with(field, number) }
        )
    } + [
        PresetField(
            path: mixerModePath, title: "Treatment", operation: ColorMixerValues.operationID, version: ColorMixerValues.algorithmVersion,
            registryPath: SettingsFieldPath(operationID: ColorMixerValues.operationID, paramKey: "mode"),
            kind: .token(MixerMode.allCases.map(\.rawValue)), defaultValue: .token(MixerMode.color.rawValue), storable: true,
            read: { .token($0.colorMixer.mode.rawValue) },
            apply: { setting, values, _ in
                guard case .token(let token) = setting, let mode = MixerMode(rawValue: token) else { return }
                values.colorMixer = values.colorMixer.with(mode: mode)
            }
        ),
    ] + MixerField.allCases.flatMap { field in
        HueBand.allCases.map { band in
            integer(
                mixerPath(field, band), field.label(band), operation: ColorMixerValues.operationID, version: ColorMixerValues.algorithmVersion,
                registry: field.rawValue, range: ColorMixerValues.minimum...ColorMixerValues.maximum, default: 0,
                read: { $0.colorMixer[field, band] },
                apply: { number, values, _ in values.colorMixer = values.colorMixer.with(field, band, number) }
            )
        }
    }

    // MARK: S11 curves

    private static let curves: [PresetField] = [ParametricField.shadows, .darks, .lights, .highlights].map { field in
        integer(
            parametricPath(field), field.historyLabel, operation: ToneCurveValues.operationID, version: ToneCurveValues.algorithmVersion,
            registry: "parametric", range: ParametricCurveValues.minimum...ParametricCurveValues.maximum, default: 0,
            read: { $0.toneCurve.parametric[field] },
            apply: { number, values, _ in values.toneCurve = values.toneCurve.with(field, number) }
        )
    } + [
        PresetField(
            path: splitsPath, title: "Curve Splits", operation: ToneCurveValues.operationID, version: ToneCurveValues.algorithmVersion,
            registryPath: SettingsFieldPath(operationID: ToneCurveValues.operationID, paramKey: "parametric"), kind: .splits,
            defaultValue: .splits(ParametricCurveValues.defaultSplits), storable: true, read: { .splits($0.toneCurve.parametric.splits) },
            apply: { setting, values, _ in
                let current = values.toneCurve.parametric
                guard case .splits(let splits) = setting,
                      let parametric = try? ParametricCurveValues(
                          shadows: current.shadows, darks: current.darks, lights: current.lights, highlights: current.highlights, splits: splits
                      )
                else { return }
                values.toneCurve = values.toneCurve.with(parametric: parametric)
            }
        ),
    ] + CurveKind.allCases.map { kind in
        PresetField(
            path: curvePath(kind), title: kind.historyLabel, operation: ToneCurveValues.operationID, version: ToneCurveValues.algorithmVersion,
            registryPath: SettingsFieldPath(operationID: ToneCurveValues.operationID, paramKey: kind.rawValue), kind: .knots,
            defaultValue: .knots(ToneCurveValues.identityKnots), storable: true, read: { .knots($0.toneCurve[kind]) },
            apply: { setting, values, _ in
                guard case .knots(let knots) = setting, ToneCurveValues.isValid(knots) else { return }
                values.toneCurve = values.toneCurve.with(kind, knots: knots)
            }
        )
    }

    // MARK: S12 grading

    private static let grading: [PresetField] = GradeField.allFields.map { field in
        let registry: String
        if case .range(let range, _) = field { registry = range.rawValue } else { registry = field.token }
        return integer(
            gradePath(field), field.label, operation: ColorGradeValues.operationID, version: ColorGradeValues.algorithmVersion,
            registry: registry, range: field.minimum...field.maximum, default: field.defaultValue, read: { $0.colorGrade[field] },
            apply: { number, values, _ in values.colorGrade = values.colorGrade.with(field, number) }
        )
    }

    // MARK: S13 sharpening

    private static let detail: [PresetField] = SharpenField.displayOrder.map { field in
        integer(
            sharpenPath(field), field.historyLabel, operation: SharpenValues.operationID, version: SharpenValues.algorithmVersion,
            registry: field.recipeKey, range: field.range, default: field.defaultValue, read: { $0.sharpen[field] },
            apply: { number, values, _ in values.sharpen = values.sharpen.with(field, number) }
        )
    }

    // MARK: S16b Transform, S16 crop (import only)

    private static let geometry: [PresetField] = PerspectiveField.displayOrder.map { field in
        integer(
            perspectivePath(field), field.historyLabel, operation: PerspectiveValues.operationID, version: PerspectiveValues.algorithmVersion,
            registry: field.rawValue, range: field.minimum...field.maximum, default: field.defaultValue, read: { $0.perspective[field] },
            apply: { number, values, _ in
                values.perspective = values.perspective.base(forFieldVersion: PerspectiveValues.algorithmVersion).with(field, number)
            }
        )
    } + [
        PresetField(
            path: cropPath, title: "Crop", operation: CropValues.operationID, version: CropValues.algorithmVersion,
            registryPath: SettingsFieldPath(operationID: CropValues.operationID, paramKey: "geometry"), kind: .crop,
            defaultValue: .crop(.identity), storable: false, read: { .crop($0.crop) },
            apply: { setting, values, context in
                guard case .crop(let crop) = setting else { return }
                // ADR-099.2a: with the photo's size a turned crop is converted from Lightroom's corners (H4), in the
                // unrotated sensor frame when the orientation is known too (H5, E-LRP batch 2).
                values.crop = CropXMPMapping.applyingPresetCrop(crop, onto: values.crop, source: context.geometrySource)
            }
        ),
        PresetField(
            path: cropConstrainPath, title: "Crop Constrain", operation: CropValues.operationID, version: CropValues.algorithmVersion,
            registryPath: SettingsFieldPath(operationID: CropValues.operationID, paramKey: "geometry"), kind: .token(["on", "off"]),
            defaultValue: .token("off"), storable: false, read: { .token($0.crop.constrain ? "on" : "off") },
            apply: { setting, values, _ in
                guard case .token(let token) = setting else { return }
                values.crop = values.crop.with(constrain: token == "on")
            }
        ),
    ]

    // MARK: S15 effects

    private static let effects: [PresetField] = VignetteField.displayOrder.map { field in
        integer(
            vignettePath(field), field.historyLabel, operation: VignetteValues.operationID, version: VignetteValues.algorithmVersion,
            registry: field.rawValue, range: field.minimum...field.maximum, default: field.defaultValue, read: { $0.postCropVignette[field] },
            apply: { number, values, _ in values.postCropVignette = values.postCropVignette.with(field, number) }
        )
    } + [
        PresetField(
            path: vignetteStylePath, title: "Vignette Style", operation: VignetteValues.operationID, version: VignetteValues.algorithmVersion,
            registryPath: SettingsFieldPath(operationID: VignetteValues.operationID, paramKey: "style"),
            kind: .token([VignetteStyle.highlightPriority.rawValue]), defaultValue: .token(VignetteStyle.highlightPriority.rawValue),
            storable: true, read: { .token($0.postCropVignette.style.rawValue) },
            apply: { setting, values, _ in
                let current = values.postCropVignette
                guard case .token(let token) = setting, let style = VignetteStyle(rawValue: token), style.isSupported,
                      let styled = try? VignetteValues(
                          amount: current.amount, midpoint: current.midpoint, roundness: current.roundness, feather: current.feather,
                          highlights: current.highlights, style: style, version: current.version
                      )
                else { return }
                values.postCropVignette = styled
            }
        ),
    ] + GrainField.displayOrder.map { field in
        integer(
            grainPath(field), field.historyLabel, operation: GrainValues.operationID, version: GrainValues.algorithmVersion,
            registry: field.rawValue, range: GrainValues.minimum...GrainValues.maximum, default: field.defaultValue, read: { $0.grain[field] },
            apply: { number, values, context in values.grain = values.grain.with(field, number, seed: context.grainSeed) }
        )
    }
}
