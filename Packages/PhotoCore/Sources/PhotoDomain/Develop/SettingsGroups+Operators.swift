import Foundation

// The settings-group rows of every operation of the Beta 1 graph (INT-3; S20 brief section 2.1;
// ADR-051 item 5). One ``OperationSettings`` entry per operation that ``GraphRegistry`` marks
// available, each slice's rows in one block. Groups and titles follow Lightroom Classic's Copy
// Settings checklist as recalled (Treatment & Profile · White Balance · Basic Tone: Exposure,
// Contrast, Highlights, Shadows, White Clipping, Black Clipping · Tone Curve · Clarity · Texture ·
// Dehaze · Color: Saturation, Vibrance, Color Adjustments · Color Grading · Sharpening · Noise
// Reduction: Luminance, Color · Transform · Effects: Post-Crop Vignetting, Grain · Crop); the
// keymap/reference pass verifies them against Lightroom (unverified until then).
//
// A field assigns exactly its own parameter from the source (absolute assignment). Rules:
// - White Balance and Noise Reduction are RAW-only: a rendered destination (JPEG, HEIC, TIFF,
//   PNG) is noted `rawOnly` (ADR-047, C19-15). Luminance noise reduction other than its default is
//   noted `luminanceDecoder` on a destination whose pinned decoder cannot apply it (ADR-060 item 2).
// - Grain copied onto a photo without grain takes the destination's own seed
//   (``SettingsMergeContext/destinationGrainSeed``), never the source's, when the caller knows it.
// - Crop is unchecked by default (ADR-051 item 5, U20-5).
// - Versioned operations (ADR-115 area review EF finding 11): a field is copied field by field only
//   between equal operation versions. When the versions differ, an operation whose numbers change
//   meaning between versions (Transform v1/v2: Rotate's sign, Aspect and X/Y units) is taken whole
//   from the source, at the source's version (``PerspectiveValues/assigning(_:from:)``); an
//   operation whose numbers keep their meaning (grain v1/v4: Lightroom's numbers in both) keeps the
//   destination's version and seed, as any edit does (ADR-103.1, ADR-100.1). A new versioned
//   operator states which of the two it is here and in `INT3SettingsRegistryTests`:
//   - post-crop vignette v1/v2 and tone curve v1/v2 (ADR-140 Q5): numbers keep their meaning, the destination keeps
//     its version (the vignette style row passes the destination's version);
//   - presence v1/v2 and basicTone v1/v2 (ADR-144; Lightroom's numbers at both versions) and grain v1/v4/v5 (ADR-144
//     adds v5): numbers keep their meaning, the destination keeps its version (grain also its seed). A destination
//     without the operation creates it at the current version (``PresenceValues/algorithmVersion``,
//     ``BasicToneValues/algorithmVersion``, ``GrainValues/algorithmVersion``), as any first edit does.

extension SettingsItemID {
    /// Treatment & Profile ▸ Treatment (Color / Black & White).
    public static let treatment = SettingsItemID("treatment")
    /// White Balance (mode, temperature and tint as one setting: As Shot removes the operation).
    public static let whiteBalance = SettingsItemID("whiteBalance")
    /// Basic Tone ▸ Contrast, Highlights, Shadows, White Clipping, Black Clipping.
    public static func tone(_ field: ToneField) -> SettingsItemID { SettingsItemID("basicTone.\(field.rawValue)") }
    public static let toneCurve = SettingsItemID("toneCurve")
    public static let clarity = SettingsItemID("clarity")
    public static let texture = SettingsItemID("texture")
    /// ADR-130: Dehaze (a top-level row of its own, as in Lightroom).
    public static let dehaze = SettingsItemID("dehaze")
    /// Color ▸ Saturation, Vibrance, Color Adjustments (the HSL mixer and the B&W mix).
    public static let saturation = SettingsItemID("color.saturation")
    public static let vibrance = SettingsItemID("color.vibrance")
    public static let colorAdjustments = SettingsItemID("color.adjustments")
    public static let colorGrading = SettingsItemID("colorGrading")
    public static let sharpening = SettingsItemID("sharpening")
    /// Noise Reduction ▸ Luminance, Color.
    public static let noiseLuminance = SettingsItemID("noiseReduction.luminance")
    public static let noiseColor = SettingsItemID("noiseReduction.color")
    public static let transform = SettingsItemID("transform")
    /// Effects ▸ Post-Crop Vignetting, Grain.
    public static let postCropVignetting = SettingsItemID("effects.postCropVignetting")
    public static let grain = SettingsItemID("effects.grain")
    public static let crop = SettingsItemID("crop")
}

/// Reason tokens of the rows' applicability rules (`commands.result` notes `row:reason`).
public enum SettingsApplicabilityReason {
    /// The destination is a rendered file: no kelvin white balance, no provider noise reduction.
    public static let rawOnly = "rawOnly"
    /// Luminance noise reduction on a destination whose pinned decoder cannot apply it.
    public static let luminanceDecoder = "luminanceDecoder"
}

extension OperationSettings {
    /// The rows of the Beta 1 build, one entry per available operation of graph v3.
    public static let beta1: [OperationSettings] = [
        .whiteBalance, .exposure, .basicTone, .detailBand, .dehaze, .presence, .colorMixer, .toneCurve, .colorGrade, .sharpen, .noiseReduction,
        .perspective, .postCropVignette, .grain, .crop,
        // S17b (batch B1-H): the lens operations' rows (`LensSettingsRows.swift`).
        // S17c: the Chromatic Aberration row (`.caAuto`) between them (Lightroom's row order).
        // S17d (batch B1-J): the Defringe row (`DefringeSettingsRows.swift`) directly after Chromatic Aberration.
        .lensProfile, .caAuto, .defringe, .lensManual,
        // S18b (batch B1-J): the camera profile row "Profile" in Treatment & Profile (`CameraLookSettingsRows.swift`).
        .cameraLook,
    ]

    // MARK: Rules

    private static let rawOnly = SettingsApplicability.rule { context in
        context.destinationIsRendered ? SettingsApplicabilityReason.rawOnly : nil
    }

    private static let luminanceRule = SettingsApplicability.rule { context in
        if context.destinationIsRendered { return SettingsApplicabilityReason.rawOnly }
        // A value other than the default needs a decoder that applies the control (decoder 8,
        // ADR-060 item 2). An unpinned destination is pinned to its own decoder at commit;
        // phase 2 re-checks that pin (the merge does not know it yet).
        guard let source = context.source, source.noiseReduction.luminance != NoiseReductionField.luminance.defaultValue,
              let decoder = context.destination?.providerConfig.decoderVersion
        else { return nil }
        return ProviderOverrides.Control.luminanceNoiseReductionAmount.isApplicable(decoderVersion: decoder)
            ? nil : SettingsApplicabilityReason.luminanceDecoder
    }

    private static func path(_ operation: String, _ key: String) -> SettingsFieldPath {
        SettingsFieldPath(operationID: operation, paramKey: key)
    }

    // MARK: S08 — White Balance

    /// OP-WB-1: one row; As Shot assigns "no operation".
    public static let whiteBalance = OperationSettings(
        operationID: WhiteBalanceSetting.operationID, recipeProperties: ["whiteBalance"],
        items: [
            SettingsItem(
                id: .whiteBalance, group: .whiteBalance, title: "White Balance",
                fields: [
                    SettingsField(
                        path: path(WhiteBalanceSetting.operationID, "setting"), read: { .token($0.whiteBalance.description) },
                        assign: { source, destination in destination.with(whiteBalance: source.whiteBalance) }
                    ),
                ],
                applicability: rawOnly
            ),
        ]
    )

    // MARK: S09 — Basic Tone

    /// OP-TONE-BASIC-1: one row per field, as Lightroom lists them (Whites and Blacks are
    /// "White Clipping" and "Black Clipping" in its checklist).
    public static let basicTone = OperationSettings(
        operationID: BasicToneValues.operationID, recipeProperties: ["basicTone"],
        items: ToneField.allCases.map { field in
            SettingsItem(
                id: .tone(field), group: .basicTone, title: toneTitle(field),
                fields: [
                    SettingsField(
                        path: path(BasicToneValues.operationID, field.rawValue), read: { .integer($0.basicTone[field]) },
                        assign: { source, destination in destination.with(basicTone: destination.basicTone.with(field, source.basicTone[field])) }
                    ),
                ]
            )
        }
    )

    static func toneTitle(_ field: ToneField) -> String {
        switch field {
        case .whites: "White Clipping"
        case .blacks: "Black Clipping"
        default: field.label
        }
    }

    // MARK: S14 — Clarity, Texture

    /// OP-DETAIL-BAND-1: Clarity and Texture are top-level rows of their own in Lightroom.
    public static let detailBand = OperationSettings(
        operationID: DetailBandValues.operationID, recipeProperties: ["detailBand"],
        items: [(DetailBandField.clarity, SettingsItemID.clarity, SettingsGroupID.clarity), (.texture, .texture, .texture)].map { field, id, group in
            SettingsItem(
                id: id, group: group, title: field.label,
                fields: [
                    SettingsField(
                        path: path(DetailBandValues.operationID, field.recipeKey), read: { .integer($0.detailBand[field]) },
                        assign: { source, destination in
                            destination.with(detailBand: destination.detailBand.with(field, source.detailBand[field]))
                        }
                    ),
                ]
            )
        }
    )

    // MARK: ADR-130 — Dehaze

    /// `dehaze`: one top-level row. Versioned operation: the amount is Lightroom's number in every
    /// version, so it is copied as a field and the destination keeps its own recorded version (as
    /// grain, ADR-100.1); a destination without Dehaze takes the version new values record.
    public static let dehaze = OperationSettings(
        operationID: DehazeValues.operationID, recipeProperties: ["dehaze"],
        items: [
            SettingsItem(
                id: .dehaze, group: .dehaze, title: DehazeStatus.label,
                fields: [
                    SettingsField(
                        path: path(DehazeValues.operationID, "amount"), read: { .integer($0.dehaze.amount) },
                        assign: { source, destination in destination.with(dehaze: destination.dehaze.with(amount: source.dehaze.amount)) }
                    ),
                ]
            ),
        ]
    )

    // MARK: S10 — Color: Saturation, Vibrance

    public static let presence = OperationSettings(
        operationID: PresenceValues.operationID, recipeProperties: ["presence"],
        items: [(PresenceField.saturation, SettingsItemID.saturation), (.vibrance, .vibrance)].map { field, id in
            SettingsItem(
                id: id, group: .color, title: field.label,
                fields: [
                    SettingsField(
                        path: path(PresenceValues.operationID, field.rawValue), read: { .integer($0.presence[field]) },
                        assign: { source, destination in destination.with(presence: destination.presence.with(field, source.presence[field])) }
                    ),
                ]
            )
        }
    )

    // MARK: S10 — Treatment; Color ▸ Color Adjustments

    /// OP-HSL-1: the treatment (Treatment & Profile) and the four band arrays (Color ▸ Color
    /// Adjustments: HSL and the B&W mix, which Lightroom's one checkbox covers).
    public static let colorMixer = OperationSettings(
        operationID: ColorMixerValues.operationID, recipeProperties: ["colorMixer"],
        items: [
            SettingsItem(
                id: .treatment, group: .treatmentProfile, title: "Treatment (Color / Black & White)",
                fields: [
                    SettingsField(
                        path: path(ColorMixerValues.operationID, "mode"), read: { .token($0.colorMixer.mode.rawValue) },
                        assign: { source, destination in destination.with(colorMixer: destination.colorMixer.with(mode: source.colorMixer.mode)) }
                    ),
                ]
            ),
            SettingsItem(
                id: .colorAdjustments, group: .color, title: "Color Adjustments",
                fields: MixerField.allCases.map { field in
                    SettingsField(
                        path: path(ColorMixerValues.operationID, field.rawValue),
                        read: { .token($0.colorMixer[field].map(String.init).joined(separator: ",")) },
                        assign: { source, destination in
                            destination.with(colorMixer: destination.colorMixer.with(field, values: source.colorMixer[field]))
                        }
                    )
                }
            ),
        ]
    )

    // MARK: S11 — Tone Curve

    /// OP-CURVE-PARAM-1 and OP-CURVE-1: one row, every curve and the parametric curve.
    public static let toneCurve = OperationSettings(
        operationID: ToneCurveValues.operationID, recipeProperties: ["toneCurve"],
        items: [
            SettingsItem(
                id: .toneCurve, group: .toneCurve, title: "Tone Curve",
                fields: CurveKind.allCases.map { kind in
                    SettingsField(
                        path: path(ToneCurveValues.operationID, kind.rawValue),
                        read: { .token($0.toneCurve[kind].map(\.description).joined()) },
                        assign: { source, destination in
                            destination.with(toneCurve: destination.toneCurve.with(kind, knots: source.toneCurve[kind]))
                        }
                    )
                } + [
                    SettingsField(
                        path: path(ToneCurveValues.operationID, "parametric"), read: { .token($0.toneCurve.parametric.description) },
                        assign: { source, destination in
                            destination.with(toneCurve: destination.toneCurve.with(parametric: source.toneCurve.parametric))
                        }
                    ),
                ]
            ),
        ]
    )

    // MARK: S12 — Color Grading

    /// OP-GRADE-1: one row (Lightroom's Color Grading checkbox, legacy split toning included).
    public static let colorGrade = OperationSettings(
        operationID: ColorGradeValues.operationID, recipeProperties: ["colorGrade"],
        items: [
            SettingsItem(
                id: .colorGrading, group: .colorGrading, title: "Color Grading",
                fields: GradeRange.allCases.map { range in
                    SettingsField(
                        path: path(ColorGradeValues.operationID, range.rawValue),
                        read: { recipe in .token(GradeComponent.allCases.map { "\(recipe.colorGrade[range][$0])" }.joined(separator: ",")) },
                        assign: { source, destination in
                            let grade = GradeComponent.allCases.reduce(destination.colorGrade) { values, component in
                                values.with(.range(range, component), source.colorGrade[range][component])
                            }
                            return destination.with(colorGrade: grade)
                        }
                    )
                } + [GradeField.balance, .blending].map { field in
                    SettingsField(
                        path: path(ColorGradeValues.operationID, field.token), read: { .integer($0.colorGrade[field]) },
                        assign: { source, destination in
                            destination.with(colorGrade: destination.colorGrade.with(field, source.colorGrade[field]))
                        }
                    )
                }
            ),
        ]
    )

    // MARK: S13 — Sharpening, Noise Reduction

    /// OP-SHARPEN-BASELINE-1: one row with Amount, Radius, Detail and Masking.
    public static let sharpen = OperationSettings(
        operationID: SharpenValues.operationID, recipeProperties: ["sharpen"],
        items: [
            SettingsItem(
                id: .sharpening, group: .sharpening, title: "Sharpening",
                fields: SharpenField.displayOrder.map { field in
                    SettingsField(
                        path: path(SharpenValues.operationID, field.recipeKey), read: { .integer($0.sharpen[field]) },
                        assign: { source, destination in destination.with(sharpen: destination.sharpen.with(field, source.sharpen[field])) }
                    )
                }
            ),
        ]
    )

    /// OP-NR-CONV-1 (provider stage): Luminance (Luminance, Detail, Contrast) and Color (Color,
    /// Detail, Smoothness). The fields without a provider control are always their defaults, so
    /// copying them never changes anything.
    public static let noiseReduction = OperationSettings(
        operationID: NoiseReductionValues.operationID, recipeProperties: ["noiseReduction"],
        items: [
            (SettingsItemID.noiseLuminance, "Luminance", [NoiseReductionField.luminance, .luminanceDetail, .luminanceContrast], luminanceRule),
            (SettingsItemID.noiseColor, "Color", [NoiseReductionField.color, .colorDetail, .colorSmoothness], rawOnly),
        ].map { id, title, fields, rule in
            SettingsItem(
                id: id, group: .noiseReduction, title: title,
                fields: fields.map { field in
                    SettingsField(
                        path: path(NoiseReductionValues.operationID, field.rawValue), read: { .integer($0.noiseReduction[field]) },
                        assign: { source, destination in
                            destination.with(noiseReduction: destination.noiseReduction.with(field, source.noiseReduction[field]))
                        }
                    )
                },
                applicability: rule
            )
        }
    )

    // MARK: S16b — Transform

    /// OP-PERSPECTIVE-1 candidate: the manual Transform sliders (Lightroom's "Transform
    /// Adjustments"; Upright does not exist in this build). A copied Transform refits a crop
    /// whose Constrain is on when the destination's source size is known (``SettingsMerge``).
    public static let perspective = OperationSettings(
        operationID: PerspectiveValues.operationID, recipeProperties: ["perspective"],
        items: [
            SettingsItem(
                id: .transform, group: .transform, title: "Transform",
                fields: PerspectiveField.displayOrder.map { field in
                    SettingsField(
                        path: path(PerspectiveValues.operationID, field.rawValue), read: { .integer($0.perspective[field]) },
                        assign: { source, destination in
                            destination.with(perspective: destination.perspective.assigning(field, from: source.perspective))
                        }
                    )
                }
            ),
        ]
    )

    // MARK: S15 — Effects

    /// OP-VIGNETTE-PC-1: one row with every field and the style.
    public static let postCropVignette = OperationSettings(
        operationID: VignetteValues.operationID, recipeProperties: ["postCropVignette"],
        items: [
            SettingsItem(
                id: .postCropVignetting, group: .effects, title: "Post-Crop Vignetting",
                fields: VignetteField.displayOrder.map { field in
                    SettingsField(
                        path: path(VignetteValues.operationID, field.rawValue), read: { .integer($0.postCropVignette[field]) },
                        assign: { source, destination in
                            destination.with(postCropVignette: destination.postCropVignette.with(field, source.postCropVignette[field]))
                        }
                    )
                } + [
                    SettingsField(
                        path: path(VignetteValues.operationID, "style"), read: { .token($0.postCropVignette.style.rawValue) },
                        assign: { source, destination in
                            let current = destination.postCropVignette
                            guard let styled = try? VignetteValues(
                                amount: current.amount, midpoint: current.midpoint, roundness: current.roundness, feather: current.feather,
                                highlights: current.highlights, style: source.postCropVignette.style, version: current.version
                            ) else { return destination }
                            return destination.with(postCropVignette: styled)
                        }
                    ),
                ]
            ),
        ]
    )

    /// Grain: Amount, Size and Roughness. A photo that has grain keeps its seed and version; on a
    /// photo without grain the copy creates a new operation: grain v4 with the fixed seed (ADR-103,
    /// Lightroom's rule), never the source's seed.
    public static let grain = OperationSettings(
        operationID: GrainValues.operationID, recipeProperties: ["grain"],
        items: [
            SettingsItem(
                id: .grain, group: .effects, title: "Grain",
                fields: GrainField.displayOrder.map { field in
                    SettingsField(
                        path: path(GrainValues.operationID, field.rawValue), read: { .integer($0.grain[field]) },
                        assignInContext: { source, destination, context in
                            let seed = context.destinationGrainSeed ?? GrainSeed.lightroomLike
                            return destination.with(grain: destination.grain.with(field, source.grain[field], seed: seed))
                        }
                    )
                }
            ),
        ]
    )

    // MARK: S16 — Crop

    /// OP-CROP-GEOM-1: one row (rectangle, straighten angle, aspect, quarter turns and flip, the
    /// Constrain flag), unchecked by default (ADR-051 item 5).
    public static let crop = OperationSettings(
        operationID: CropValues.operationID, recipeProperties: ["crop"],
        items: [
            SettingsItem(
                id: .crop, group: .crop, title: "Crop",
                fields: [
                    SettingsField(
                        path: path(CropValues.operationID, "geometry"), read: { .token($0.crop.description) },
                        assign: { source, destination in destination.with(crop: source.crop) }
                    ),
                ],
                defaultChecked: false
            ),
        ]
    )
}
