import Foundation

/// One user edit, independent of how it is persisted (S05 brief section 2.1). S05 has
/// Exposure; operator slices add cases (S09: one Basic tone field, and Auto Tone); S05a adds
/// metadata patches through the same command, acknowledgement and undo machinery.
public enum EditPatch: Sendable, Hashable {
    case setExposure(ExposureValue)
    /// S09: one `basicTone` field; the other four come from the predicted head, so gestures on
    /// different rows that queue behind each other compose (brief section 3).
    case setTone(ToneField, Int)
    /// S09: Auto Tone (`⌘U`): Exposure and all five tone fields in **one** revision.
    case applyAutoTone(ExposureValue, BasicToneValues)
    /// S08: the whole white balance (an explicit temperature and tint, or `.asShot`, which removes
    /// the operation), with why it changed (a row, the picker, Auto, "As Shot"). The controller
    /// builds it from the values it shows (the predicted head's, plus the live gesture), so
    /// gestures on the two rows that queue behind each other compose.
    case setWhiteBalance(WhiteBalanceSetting, WhiteBalanceChange)
    /// S13: one `sharpen` field (Radius in tenths of a pixel); the other three come from the
    /// predicted head, so gestures on different rows that queue behind each other compose.
    case setSharpen(SharpenField, Int)
    /// S13: one `noiseReduction` field; the other five come from the predicted head.
    case setNoiseReduction(NoiseReductionField, Int)
    /// S14: one `detailBand` field (Clarity or Texture); the other comes from the predicted head,
    /// so gestures on the two rows that queue behind each other compose.
    case setDetailBand(DetailBandField, Int)
    /// ADR-130: the Dehaze amount (approximate — not matching Lightroom); the recorded operation
    /// version is kept (``DehazeValues/with(amount:)``).
    case setDehaze(Int)
    /// S10: one Presence field (Saturation or Vibrance); the other comes from the predicted head.
    case setPresence(PresenceField, Int)
    /// S10: one band of one color mixer field ("Orange Saturation"); every other value comes
    /// from the predicted head.
    case setMixer(MixerField, HueBand, Int)
    /// S10: one mixer field's eight values back to 0 in one revision (the tab header's Reset).
    case resetMixer(MixerField)
    /// S10: the treatment (`V`): Color ↔ Black & White. The mixer values are kept.
    case setTreatment(MixerMode)
    /// S10: one drag of the Targeted Adjustment Tool: the one or two bands under the sampled
    /// hue, in one revision ("Targeted: Orange Saturation").
    case applyTargeted(TargetedMixerChange)
    /// S11: the whole knot list of one point curve ("Tone Curve", "Red Channel Curve"); every
    /// other curve and the parametric values come from the predicted head.
    case setToneCurve(CurveKind, [CurveKnot])
    /// S11: one parametric field (a region value or a split); the others come from the predicted head.
    case setParametric(ParametricField, Int)
    /// S11: one drag of the Targeted Adjustment Tool in the tone curve mode: the master curve's
    /// whole knot list (a knot moved, or inserted and moved), in one revision.
    case applyTargetedCurve([CurveKnot])
    /// S12: one color grading field (a range's hue, saturation or luminance; Balance; Blending);
    /// every other value comes from the predicted head.
    case setGrade(GradeField, Int)
    /// S15: one post-crop vignette field; the other four come from the predicted head.
    case setVignette(VignetteField, Int)
    /// S15: one grain field; the other two come from the predicted head. `seed` is the
    /// new-operation seed (`GrainSeed.newOperation(for:)`, ADR-103): the edit that first creates the
    /// grain operation stores it (at grain version 4); a head that already has a seed keeps its own
    /// seed and version.
    case setGrain(GrainField, Int, seed: UInt32?)
    /// S16: one committed crop session (the crop tool from entry to Done/Return/R): the whole
    /// `crop` operation as the session left it, named by what the session did.
    case setCrop(CropValues, CropStep)
    /// S16: ⌘] (+1) / ⌘[ (−1) outside the crop tool: one quarter turn of the displayed image,
    /// relative to the predicted head (so queued turns compose).
    case rotateQuarter(Int)
    /// S16: Photo ▸ Flip Horizontal / Flip Vertical outside the crop tool, relative to the head.
    case flip(CropFlipAxis)
    /// S16: Reset Crop (⌥⌘R): every crop field back to its default (rectangle, angle, aspect,
    /// turns and flip). Constrain, the per-photo flag, is kept (ADR-067; ``CropValues/cleared``).
    case resetCrop
    /// S16b: one Transform slider gesture: the field's new value, relative to the predicted head
    /// (gestures on different rows that queue behind each other compose). With `source` (the
    /// oriented source size) and the crop's Constrain on (the per-photo flag, off by default:
    /// ADR-067), the crop is refitted to the new warp in the same revision; with it off the crop is
    /// kept (``PerspectiveEditing/resolvedCrop(_:perspective:lens:source:)``, under the recipe's lens geometry too); without
    /// `source` the crop is kept (only a patch built without the photo's size, never submitted).
    case setPerspective(PerspectiveField, Int, source: GeometrySourceSize?)
    /// S16b: Reset Transform: every perspective field back to its default, the crop refitted the
    /// same way.
    case resetPerspective(source: GeometrySourceSize?)
    /// S22a: the supported settings of a develop preset, applied as a delta (absent settings stay
    /// untouched). One click is one command and one history step.
    case applyPreset(PresetApplication)
    /// S17b: one Lens Corrections edit (enable, assignment, amount or manual control; `edit.lens`).
    case lens(LensEdit)
    /// S18b: the camera profile chosen in the Profile menu (Apple native, or a look this copy can
    /// render), with the name the history step shows; or "Use Apple Native" on a photo whose look
    /// is missing. One command, one revision (`edit.cameraLook`).
    case setCameraLook(CameraLookSelection)

    /// The history label of the step ("Exposure", "Contrast", "Auto Tone"); menus read
    /// "Undo Exposure".
    public var historyLabel: String {
        switch self {
        case .setExposure: "Exposure"
        case .setTone(let field, _): field.label
        case .applyAutoTone: "Auto Tone"
        case .setWhiteBalance(_, let change): change.historyLabel
        case .setSharpen(let field, _): field.historyLabel
        case .setNoiseReduction(let field, _): field.historyLabel
        case .setDetailBand(let field, _): field.historyLabel
        case .setDehaze: DehazeStatus.label
        case .setPresence(let field, _): field.label
        case .setMixer(let field, let band, _): field.label(band)
        case .resetMixer(let field): ColorEditLabels.reset(field)
        case .setTreatment(let mode): ColorEditLabels.treatment(mode)
        case .applyTargeted(let change): change.label
        case .setToneCurve(let kind, _): kind.historyLabel
        case .setParametric(let field, _): field.historyLabel
        case .applyTargetedCurve: CurveEditLabels.targeted
        case .setGrade(let field, _): field.label
        case .setVignette(let field, _): field.historyLabel
        case .setGrain(let field, _, _): field.historyLabel
        case .setCrop(_, let step): step.label
        case .rotateQuarter(let turns): turns >= 0 ? CropStep.rotateRight.label : CropStep.rotateLeft.label
        case .flip(let axis): axis == .horizontal ? CropStep.flipHorizontal.label : CropStep.flipVertical.label
        case .resetCrop: CropStep.reset.label
        case .setPerspective(let field, _, _): PerspectiveStep.field(field).label
        case .resetPerspective: PerspectiveStep.reset.label
        case .applyPreset(let application): application.historyLabel
        case .lens(let edit): edit.label
        case .setCameraLook(let selection): selection.historyLabel
        }
    }

    /// The `commands.kind` of the edit (verifier V39 lists the same set).
    public var commandKind: String {
        switch self {
        case .setExposure: EditCommandKind.exposure
        case .setTone: EditCommandKind.tone
        case .applyAutoTone: EditCommandKind.autoTone
        case .setWhiteBalance: EditCommandKind.whiteBalance
        case .setSharpen: EditCommandKind.detail
        case .setNoiseReduction: EditCommandKind.noise
        case .setDetailBand: EditCommandKind.detailBand
        case .setDehaze: EditCommandKind.dehaze
        case .setPresence: EditCommandKind.presence
        case .setMixer, .resetMixer, .applyTargeted: EditCommandKind.mixer
        case .setTreatment: EditCommandKind.treatment
        case .setToneCurve, .setParametric, .applyTargetedCurve: EditCommandKind.curve
        case .setGrade: EditCommandKind.grade
        case .setVignette: EditCommandKind.vignette
        case .setGrain: EditCommandKind.grain
        case .setCrop, .rotateQuarter, .flip, .resetCrop: EditCommandKind.geometry
        // S16b: the Transform sliders are geometry edits too (no new command kind).
        case .setPerspective, .resetPerspective: EditCommandKind.geometry
        case .applyPreset: EditCommandKind.applyPreset
        case .lens: EditCommandKind.lens
        case .setCameraLook: EditCommandKind.cameraLook
        }
    }

    /// The exposure the patch sets, when it sets one (ledger evidence; S22a, extended at integration).
    public var exposure: ExposureValue? {
        switch self {
        case .setExposure(let value): value
        case .applyAutoTone(let value, _): value
        case .applyPreset(let application): application.delta.exposure
        default: nil
        }
    }

    /// Provenance for the command intent (`autoToneAlgorithm`); never part of the recipe.
    public var autoToneAlgorithm: Int? {
        if case .applyAutoTone = self { return AutoToneResult.algorithmVersion }
        return nil
    }

    /// S08: provenance for the command intent of an Auto white balance command
    /// (`autoWhiteBalanceAlgorithm`); never part of the recipe. No code path creates such a
    /// command in this build (ADR-046 item 4).
    public var autoWhiteBalanceAlgorithm: Int? {
        if case .setWhiteBalance(_, .auto) = self { return WhiteBalanceFeatures.autoAlgorithmVersion }
        return nil
    }

    /// The recipe after the patch.
    public func applied(to recipe: DevelopRecipe) -> DevelopRecipe {
        switch self {
        case .setExposure(let value): recipe.with(exposure: value)
        case .setTone(let field, let value): recipe.with(basicTone: recipe.basicTone.with(field, value))
        // ADR-144 (ruling Q5): Auto Tone is an edit; an existing basicTone keeps its version (a new one: `tone`'s).
        case .applyAutoTone(let exposure, let tone): recipe.with(exposure: exposure).with(basicTone: recipe.basicTone.replacingValues(with: tone))
        case .setWhiteBalance(let setting, _): recipe.with(whiteBalance: setting)
        case .setSharpen(let field, let value): recipe.with(sharpen: recipe.sharpen.with(field, value))
        case .setNoiseReduction(let field, let value): recipe.with(noiseReduction: recipe.noiseReduction.with(field, value))
        case .setDetailBand(let field, let value): recipe.with(detailBand: recipe.detailBand.with(field, value))
        case .setDehaze(let value): recipe.with(dehaze: recipe.dehaze.with(amount: value))
        case .setPresence(let field, let value): recipe.with(presence: recipe.presence.with(field, value))
        case .setMixer(let field, let band, let value): recipe.with(colorMixer: recipe.colorMixer.with(field, band, value))
        case .resetMixer(let field): recipe.with(colorMixer: recipe.colorMixer.resetting(field))
        case .setTreatment(let mode): recipe.with(colorMixer: recipe.colorMixer.with(mode: mode))
        case .applyTargeted(let change): recipe.with(colorMixer: recipe.colorMixer.applying(change))
        case .setToneCurve(let kind, let knots): recipe.with(toneCurve: recipe.toneCurve.with(kind, knots: knots))
        case .setParametric(let field, let value): recipe.with(toneCurve: recipe.toneCurve.with(field, value))
        case .applyTargetedCurve(let knots): recipe.with(toneCurve: recipe.toneCurve.with(.master, knots: knots))
        case .setGrade(let field, let value): recipe.with(colorGrade: recipe.colorGrade.with(field, value))
        case .setVignette(let field, let value): recipe.with(postCropVignette: recipe.postCropVignette.with(field, value))
        case .setGrain(let field, let value, let seed): recipe.with(grain: recipe.grain.with(field, value, seed: seed))
        case .setCrop(let crop, _): recipe.with(crop: crop)
        case .rotateQuarter(let turns):
            recipe.with(crop: recipe.crop.with(dihedral: recipe.crop.dihedral.followed(by: .turns(turns))))
        case .flip(let axis):
            recipe.with(crop: axis == .horizontal ? recipe.crop.flippedHorizontally() : recipe.crop.flippedVertically())
        case .resetCrop: recipe.with(crop: recipe.crop.cleared)
        case .setPerspective(let field, let value, let source):
            Self.withPerspective(recipe.perspective.with(field, value), on: recipe, source: source)
        case .resetPerspective(let source):
            Self.withPerspective(.identity, on: recipe, source: source)
        // S22a: the supported settings of a develop preset, applied as a delta.
        case .applyPreset(let application): application.applied(to: recipe)
        case .lens(let edit): edit.applied(to: recipe)
        case .setCameraLook(let selection): recipe.with(cameraLook: selection.values)
        }
    }

    /// S16b: the recipe with a new perspective and its crop resolved for it.
    static func withPerspective(_ perspective: PerspectiveValues, on recipe: DevelopRecipe, source: GeometrySourceSize?) -> DevelopRecipe {
        recipe.with(perspective: perspective)
            .with(crop: PerspectiveEditing.resolvedCrop(recipe.crop, perspective: perspective, lens: recipe.values.lens, source: source))
    }

    /// True when the patch would give a value to a field this build cannot render (S13:
    /// Luminance Detail, Color Detail or Color Smoothness of the noise reduction): such a patch is
    /// refused before any command exists. (Highlights and Shadows render since S09b.)
    public func setsUnavailableField(on recipe: DevelopRecipe) -> Bool {
        applied(to: recipe).noiseReduction.usesUnavailableFields
    }
}

extension EditPatch: Encodable {
    enum CodingKeys: String, CodingKey {
        case setExposure, setTone, applyAutoTone, setWhiteBalance, setSharpen, setNoiseReduction, setDetailBand, setDehaze
        case setPresence, setMixer, resetMixer, setTreatment, applyTargeted
        case setToneCurve, setParametric, applyTargetedCurve
        case setGrade
        case setVignette, setGrain
        case setCrop, rotateQuarter, flip, resetCrop
        case setPerspective, resetPerspective
        case applyPreset
        case lens
        case setCameraLook
    }

    /// S16b: `{"setPerspective":{"field":"vertical","source":{"h":4640,"w":6960},"value":-24}}`
    /// (`source` null when the patch carries no size).
    private struct PerspectivePayload: Encodable {
        let field: PerspectiveField
        let source: GeometrySourceSize?
        let value: Int

        enum CodingKeys: String, CodingKey {
            case field, source, value
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(field, forKey: .field)
            try container.encode(source, forKey: .source)
            try container.encode(value, forKey: .value)
        }
    }

    private struct ResetPerspectivePayload: Encodable {
        let source: GeometrySourceSize?

        enum CodingKeys: String, CodingKey {
            case source
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(source, forKey: .source)
        }
    }

    /// S16: the crop as written in the recipe (`{"crop":{…the nine params…},"step":"straighten"}`).
    private struct CropPayload: Encodable {
        let crop: CropOperationElement.Parameters
        let step: CropStep
    }

    private struct TurnsPayload: Encodable {
        let turns: Int
    }

    private struct FlipPayload: Encodable {
        let axis: CropFlipAxis
    }

    private struct EmptyPayload: Encodable {}

    /// ADR-130: `{"setDehaze":{"value":-25}}`.
    private struct ValuePayload: Encodable {
        let value: Int
    }

    private struct ExposurePayload: Encodable {
        let hundredths: Int
    }

    private struct TonePayload: Encodable {
        let field: String
        let value: Int
    }

    private struct AutoTonePayload: Encodable {
        let blacks: Int
        let contrast: Int
        let exposureHundredths: Int
        let highlights: Int
        let shadows: Int
        let whites: Int
    }

    /// S08: `mode` is "asShot" (no numbers), "custom" or "auto" (with both numbers).
    private struct WhiteBalancePayload: Encodable {
        let change: String
        let mode: String
        let temperature: Int?
        let tint: Int?
    }

    private struct MixerPayload: Encodable {
        let band: String
        let field: String
        let value: Int
    }

    private struct MixerFieldPayload: Encodable {
        let field: String
    }

    private struct TreatmentPayload: Encodable {
        let mode: String
    }

    private struct TargetedPayload: Encodable {
        struct Band: Encodable {
            let band: String
            let value: Int
        }

        let dominant: String
        let field: String
        let values: [Band]
    }

    private struct CurvePayload: Encodable {
        let kind: String
        let knots: [[Int]]
    }

    private struct TargetedCurvePayload: Encodable {
        let knots: [[Int]]
    }

    private struct GrainPayload: Encodable {
        let field: String
        /// The new-operation seed the patch offers (absent when the caller had none to offer).
        let seed: UInt32?
        let value: Int
    }

    /// `{"setExposure":{"hundredths":37}}`, `{"setTone":{"field":"contrast","value":12}}`,
    /// `{"applyAutoTone":{"blacks":…,"contrast":0,"exposureHundredths":…,…}}` or
    /// `{"setWhiteBalance":{"change":"temperature","mode":"custom","temperature":5300,"tint":16}}`
    /// (`{"change":"asShot","mode":"asShot"}` when the operation is removed) inside a command intent.
    /// S13: `{"setSharpen":{"field":"radiusTenths","value":12}}` and
    /// `{"setNoiseReduction":{"field":"color","value":60}}` (the field is the recipe's own key).
    /// S14: `{"setDetailBand":{"field":"texture","value":50}}`.
    /// S10: `{"setPresence":{"field":"vibrance","value":11}}`,
    /// `{"setMixer":{"band":"orange","field":"saturation","value":-20}}`, `{"resetMixer":{"field":"hue"}}`,
    /// `{"setTreatment":{"mode":"grayscale"}}` and
    /// `{"applyTargeted":{"dominant":"orange","field":"saturation","values":[{"band":"red","value":5},{"band":"orange","value":20}]}}`.
    /// S11: `{"setToneCurve":{"kind":"master","knots":[[0,0],[128,140],[255,255]]}}`,
    /// `{"setParametric":{"field":"shadows","value":-20}}` and `{"applyTargetedCurve":{"knots":[[0,0],[97,88],[255,255]]}}`.
    /// S12: `{"setGrade":{"field":"shadows.hue","value":220}}` (fields `<range>.<hue|sat|lum>`, `balance`, `blending`).
    /// S15: `{"setVignette":{"field":"amount","value":-30}}` and
    /// `{"setGrain":{"field":"amount","seed":1653368407,"value":25}}`.
    /// S22a: `{"applyPreset":{…}}`.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .setExposure(let value):
            try container.encode(ExposurePayload(hundredths: value.hundredths), forKey: .setExposure)
        case .setTone(let field, let value):
            try container.encode(TonePayload(field: field.rawValue, value: value), forKey: .setTone)
        case .applyAutoTone(let exposure, let tone):
            try container.encode(
                AutoTonePayload(blacks: tone.blacks, contrast: tone.contrast, exposureHundredths: exposure.hundredths,
                                highlights: tone.highlights, shadows: tone.shadows, whites: tone.whites),
                forKey: .applyAutoTone
            )
        case .setWhiteBalance(let setting, let change):
            try container.encode(
                WhiteBalancePayload(change: change.rawValue, mode: setting.mode?.rawValue ?? "asShot",
                                    temperature: setting.temperature, tint: setting.tint),
                forKey: .setWhiteBalance
            )
        case .setSharpen(let field, let value):
            try container.encode(TonePayload(field: field.recipeKey, value: value), forKey: .setSharpen)
        case .setNoiseReduction(let field, let value):
            try container.encode(TonePayload(field: field.rawValue, value: value), forKey: .setNoiseReduction)
        case .setDetailBand(let field, let value):
            try container.encode(TonePayload(field: field.recipeKey, value: value), forKey: .setDetailBand)
        case .setDehaze(let value):
            try container.encode(ValuePayload(value: value), forKey: .setDehaze)
        case .setPresence(let field, let value):
            try container.encode(TonePayload(field: field.rawValue, value: value), forKey: .setPresence)
        case .setMixer(let field, let band, let value):
            try container.encode(MixerPayload(band: band.name, field: field.rawValue, value: value), forKey: .setMixer)
        case .resetMixer(let field):
            try container.encode(MixerFieldPayload(field: field.rawValue), forKey: .resetMixer)
        case .setTreatment(let mode):
            try container.encode(TreatmentPayload(mode: mode.rawValue), forKey: .setTreatment)
        case .applyTargeted(let change):
            try container.encode(
                TargetedPayload(dominant: change.dominant.name, field: change.field.rawValue,
                                values: change.values.map { TargetedPayload.Band(band: $0.band.name, value: $0.value) }),
                forKey: .applyTargeted
            )
        case .setToneCurve(let kind, let knots):
            try container.encode(CurvePayload(kind: kind.rawValue, knots: ToneCurveOperationElement.pairs(knots)), forKey: .setToneCurve)
        case .setParametric(let field, let value):
            try container.encode(TonePayload(field: field.rawValue, value: value), forKey: .setParametric)
        case .applyTargetedCurve(let knots):
            try container.encode(TargetedCurvePayload(knots: ToneCurveOperationElement.pairs(knots)), forKey: .applyTargetedCurve)
        case .setGrade(let field, let value):
            try container.encode(TonePayload(field: field.token, value: value), forKey: .setGrade)
        case .setVignette(let field, let value):
            try container.encode(TonePayload(field: field.rawValue, value: value), forKey: .setVignette)
        case .setGrain(let field, let value, let seed):
            try container.encode(GrainPayload(field: field.rawValue, seed: seed, value: value), forKey: .setGrain)
        case .setCrop(let crop, let step):
            try container.encode(CropPayload(crop: CropOperationElement.Parameters(crop: crop), step: step), forKey: .setCrop)
        case .rotateQuarter(let turns):
            try container.encode(TurnsPayload(turns: turns), forKey: .rotateQuarter)
        case .flip(let axis):
            try container.encode(FlipPayload(axis: axis), forKey: .flip)
        case .resetCrop:
            try container.encode(EmptyPayload(), forKey: .resetCrop)
        case .setPerspective(let field, let value, let source):
            try container.encode(PerspectivePayload(field: field, source: source, value: value), forKey: .setPerspective)
        case .resetPerspective(let source):
            try container.encode(ResetPerspectivePayload(source: source), forKey: .resetPerspective)
        case .applyPreset(let application):
            try container.encode(application, forKey: .applyPreset)
        case .lens(let edit):
            try container.encode(edit, forKey: .lens)
        case .setCameraLook(let selection):
            try container.encode(selection, forKey: .setCameraLook)
        }
    }
}

/// The axis of Photo ▸ Flip Horizontal / Flip Vertical (S16).
public enum CropFlipAxis: String, Sendable, Hashable, Codable, CaseIterable {
    case horizontal
    case vertical
}

/// `history_events.action` values (S05 brief section 3.1).
public enum HistoryAction: String, Sendable, Hashable, CaseIterable, Codable {
    case importBaseline = "import"
    case edit
    case undo
    case redo
    case recover
    case snapshotApply = "snapshot.apply"
    /// S05a: a flag/rating/label change (one item of a `metadata.set` batch). The new revision
    /// copies the base's recipe bytes and changes exactly one metadata field.
    case metadata
    /// S20c: the first event of a virtual copy. Its revision has no parent: the copy's history
    /// starts here (snapshots and history are not copied); `before` is NULL as for `import`.
    case variantCreate = "variant.create"

    /// Actions that create a new revision whose parent is the current head; each clears the
    /// variant's redo stack in the same transaction (the branch point).
    public var createsRevision: Bool {
        switch self {
        case .edit, .recover, .snapshotApply, .metadata: true
        case .importBaseline, .undo, .redo, .variantCreate: false
        }
    }
}

/// `commands.kind` values written by S05 (verifier V39 lists the same set).
public enum EditCommandKind {
    public static let exposure = "edit.exposure"
    /// S09: one Basic tone field (Contrast, Whites, Blacks; Highlights and Shadows when available).
    public static let tone = "edit.tone"
    /// S09: Auto Tone (Exposure plus the tone fields in one revision).
    public static let autoTone = "edit.autoTone"
    /// S08: the white balance (a row gesture, the picker, "As Shot"; Auto when it ships).
    public static let whiteBalance = "edit.whiteBalance"
    /// S13: one sharpening field (brief section 5: `edit.detail`).
    public static let detail = "edit.detail"
    /// S13: one noise-reduction field (`edit.noise`).
    public static let noise = "edit.noise"
    /// S14: one Clarity or Texture field (brief section 5: `edit.detailBand`).
    public static let detailBand = "edit.detailBand"
    /// ADR-130: the Dehaze amount (approximate — not matching Lightroom).
    public static let dehaze = "edit.dehaze"
    /// S10: one Presence field (Saturation, Vibrance).
    public static let presence = "edit.presence"
    /// S10: the color mixer: one band of one field, a field reset, or a targeted drag.
    public static let mixer = "edit.mixer"
    /// S10: the treatment toggle (`V`).
    public static let treatment = "edit.treatment"
    /// S11: the tone curve: one point curve's knots, one parametric field, or a targeted drag.
    public static let curve = "edit.curve"
    /// S12: one color grading field.
    public static let grade = "edit.grade"
    /// S15: one post-crop vignette field.
    public static let vignette = "edit.vignette"
    /// S15: one grain field (the first one also stores the seed).
    public static let grain = "edit.grain"
    /// S16: one crop session, a quarter turn, a flip or Reset Crop (one revision each).
    public static let geometry = "edit.geometry"
    public static let undo = "edit.undo"
    public static let redo = "edit.redo"
    public static let recover = "edit.recover"
    public static let discardCheckpoint = "edit.discardCheckpoint"
    public static let snapshotCreate = "snapshot.create"
    public static let snapshotApply = "snapshot.apply"
    public static let snapshotDelete = "snapshot.delete"
    /// A revision with accepted artifacts committed by the test-only DurabilityHost.
    public static let artifacts = "edit.artifacts"
    /// S05a: one chunk (≤500 targets) of a flag/rating/label batch.
    public static let metadataSet = "metadata.set"
    /// S05a: one chunk of a Library ⌘Z / ⇧⌘Z of a whole batch (generic over batch kinds).
    public static let batchUndo = "batch.undo"
    public static let batchRedo = "batch.redo"
    /// S04b: one chunk of a decoder upgrade (Develop's command on the active photo, or a Library
    /// batch): a new revision per changed photo whose recipe differs from its base only in the
    /// pinned decoder.
    public static let decoderUpgrade = "decoder.upgrade"
    /// S20b (ADR-051 item 2): a click on a History-panel step. One user command, one transaction:
    /// it records k consecutive `undo` (or `redo`) events exactly as k ⌘Z (⇧⌘Z) would. Its own
    /// row carries the whole intent and the final head; it is written last, so its sequence is
    /// the highest of the move.
    public static let historyMove = "edit.historyMove"
    /// S20b: one step of a history move. `history_events` allows one event per variant and
    /// command (`UNIQUE(variant_id, command_id)`, `UNIQUE(variant_id, sequence)`, schema v1), so
    /// each of the k events has its own command row and sequence, written in the move's
    /// transaction and named in the move's intent.
    public static let historyMoveStep = "edit.historyMove.step"
    /// S20b: a snapshot's name changed (no head move, no history event).
    public static let snapshotRename = "snapshot.rename"
    /// S20b: "Update with Current Settings": the snapshot is replaced by one of the same name
    /// that pins the current head (a pin is immutable, so delete + create in one transaction).
    public static let snapshotUpdate = "snapshot.update"
    /// S20a (ADR-051 item 1): one chunk of a develop batch (Paste, Paste from Previous, Sync,
    /// Reset, Auto Tone on each photo). The kinds are ``DevelopBatchKind``'s raw values; each
    /// applied item is one `edit` revision of its photo, and the batch is one Library undo entry.
    public static let developBatchKinds: Set<String> = Set(DevelopBatchKind.allCases.map(\.rawValue))
    /// S22a: one develop preset applied to one photo (one new revision; the intent names the
    /// preset version by the SHA-256 of its imported bytes). A Develop edit (``developEdits``),
    /// not a develop batch (INT-2).
    public static let applyPreset = "develop.applyPreset"
    /// S17b: one Lens Corrections edit (Enable Profile Corrections, a lens assignment, an amount or
    /// a Manual control; S17 brief section 5 `edit.lens`).
    public static let lens = "edit.lens"
    /// S18b: the camera profile (the Profile menu, or "Use Apple Native" on a missing look).
    public static let cameraLook = "edit.cameraLook"

    public static let all: Set<String> = Set([
        exposure, undo, redo, recover, discardCheckpoint, snapshotCreate, snapshotApply, snapshotDelete, artifacts,
        metadataSet, batchUndo, batchRedo, tone, autoTone, whiteBalance, detail, noise, detailBand, dehaze, decoderUpgrade,
        presence, mixer, treatment,
        curve,
        grade,
        vignette, grain,
        geometry,
        historyMove, historyMoveStep, snapshotRename, snapshotUpdate, applyPreset,
        lens,
        cameraLook,
    ]).union(developBatchKinds)

    /// The kinds of a Develop edit that creates one revision from one gesture or command: exactly
    /// the ``EditPatch/commandKind`` values. INT-2 (orchestrator decision 2026-10-03, rehearsal item
    /// 9): `develop.applyPreset` is one of them although its token starts with `develop.` — it is
    /// one photo's edit with one history step, undone by ⌘Z like a slider, a valid Copy/Sync source
    /// revision and a `changedSince` change for a batch; it is never a develop *batch* kind
    /// (``developBatchKinds``), and nothing may classify kinds by their prefix.
    public static let developEdits: Set<String> = [exposure, tone, autoTone, whiteBalance, detail, noise, detailBand, dehaze, presence, mixer,
                                                   treatment, curve, grade, vignette, grain, geometry, applyPreset, lens, cameraLook]
}

/// History labels (document 02: menus name the step).
public enum HistoryLabels {
    /// The import baseline's event label (written by the import registration).
    public static let importBaseline = "Import"
    /// The label of an edit whose creating event cannot be found (never expected; V35 checks).
    public static let unknownStep = "Edit"
    /// A gesture restored after a crash (ADR-040 item 2).
    public static func recovered(_ label: String) -> String { "Recovered \(label) (not saved before quit)" }
    /// An edit kept for recovery after a save failure and restored in the same session (S05
    /// review note a: it was never "not saved before quit").
    public static func restoredKept(_ label: String) -> String { "Recovered \(label) (kept after a save failure)" }
    public static func undo(_ label: String) -> String { "Undo \(label)" }
    public static func redo(_ label: String) -> String { "Redo \(label)" }
    public static func snapshotApply(_ name: String) -> String { "Apply Snapshot \(name)" }

    /// The label of the gesture that turned `base` into `recipe` (launch recovery names the
    /// recovered step from the checkpointed recipe, which stores no label): "Exposure" when only
    /// the exposure differs, a tone field's label when exactly that field differs, else "Edit".
    /// S08: when only the white balance differs, "Temperature" or "Tint" if exactly that number
    /// differs between two explicit settings, else "White Balance" (from As Shot the recipe
    /// alone cannot say which row moved).
    /// S13: when only one sharpening or one noise-reduction field differs, that field's label
    /// ("Sharpening Amount", "Color Noise Reduction"); several of them, or with anything else, "Edit".
    /// S14: when only Clarity or only Texture differs, "Clarity" or "Texture"; with anything
    /// else, "Edit" (checked first, so no later rule names a Clarity step "Exposure").
    /// S16: the crop step ("Crop", "Straighten", …) when only the crop differs, else "Edit".
    /// S16b: when the perspective differs (the crop may differ with it), "Transform <field>" for one
    /// field, "Reset Transform" for a return to identity, else "Transform".
    public static func gestureLabel(from base: DevelopRecipe, to recipe: DevelopRecipe) -> String {
        // S17c: an automatic CA estimate stored with this commit (pending → estimated, the switch
        // unchanged) is not a gesture: the label names what the user changed.
        if base.caAuto.needsEstimate, recipe.caAuto.enabled, recipe.caAuto.resolved != nil {
            return gestureLabel(from: base.with(caAuto: recipe.caAuto), to: recipe)
        }
        if base.detailBand != recipe.detailBand {
            var rest = base.values
            rest.detailBand = recipe.detailBand
            guard rest == recipe.values else { return "Edit" }
            let changed = DetailBandField.allCases.filter { base.detailBand[$0] != recipe.detailBand[$0] }
            return changed.count == 1 ? changed[0].historyLabel : "Edit"
        }
        // ADR-130: only the Dehaze amount differs: "Dehaze"; with anything else, "Edit".
        if base.dehaze != recipe.dehaze {
            var rest = base.values
            rest.dehaze = recipe.dehaze
            return rest == recipe.values ? DehazeStatus.label : "Edit"
        }
        if base.sharpen != recipe.sharpen || base.noiseReduction != recipe.noiseReduction {
            var rest = base.values
            rest.sharpen = recipe.sharpen
            rest.noiseReduction = recipe.noiseReduction
            guard rest == recipe.values else { return "Edit" }
            let sharpened = SharpenField.allCases.filter { base.sharpen[$0] != recipe.sharpen[$0] }
            let denoised = NoiseReductionField.allCases.filter { base.noiseReduction[$0] != recipe.noiseReduction[$0] }
            if sharpened.count == 1, denoised.isEmpty { return sharpened[0].historyLabel }
            if denoised.count == 1, sharpened.isEmpty { return denoised[0].historyLabel }
            return "Edit"
        }
        if base.whiteBalance != recipe.whiteBalance {
            guard base.exposure == recipe.exposure, base.basicTone == recipe.basicTone else { return "Edit" }
            if let before = base.whiteBalance.explicit, let after = recipe.whiteBalance.explicit {
                if before.tint == after.tint, before.temperature != after.temperature { return WhiteBalanceField.temperature.label }
                if before.temperature == after.temperature, before.tint != after.tint { return WhiteBalanceField.tint.label }
            }
            return "White Balance"
        }
        // S12: a gesture on a color grading row ("Shadows Hue"); with anything else changed too, "Edit".
        if base.colorGrade != recipe.colorGrade {
            var expected = base.values
            expected.colorGrade = recipe.colorGrade
            return (expected == recipe.values ? ColorGradeLabels.gestureLabel(from: base.colorGrade, to: recipe.colorGrade) : nil) ?? "Edit"
        }
        // S15: a gesture on a vignette or grain row ("Vignette Amount", "Grain Size"); with anything
        // else changed too, "Edit".
        if base.postCropVignette != recipe.postCropVignette || base.grain != recipe.grain {
            return EffectsEditLabels.gestureLabel(from: base, to: recipe) ?? "Edit"
        }
        // S10: a gesture on a Presence row, a mixer row or the targeted tool ("Vibrance",
        // "Orange Saturation", "Targeted: Orange Saturation"); with anything else changed too, "Edit".
        // (Rehearsal: "anything else" now covers every value, not only exposure and Basic tone.)
        // S11: a gesture on the curve editor, a parametric row or a split ("Tone Curve", "Red
        // Channel Curve", "Curve Highlights"); with anything else changed too, "Edit".
        if base.toneCurve != recipe.toneCurve {
            var rest = base.values
            rest.toneCurve = recipe.toneCurve
            let othersUnchanged = rest == recipe.values
            return (othersUnchanged ? CurveEditLabels.gestureLabel(from: base, to: recipe) : nil) ?? "Edit"
        }
        if base.presence != recipe.presence || base.colorMixer != recipe.colorMixer {
            var rest = base.values
            rest.presence = recipe.presence
            rest.colorMixer = recipe.colorMixer
            let othersUnchanged = rest == recipe.values
            return (othersUnchanged ? ColorEditLabels.gestureLabel(from: base, to: recipe) : nil) ?? "Edit"
        }
        // S18b: the profile alone ("Profile: Apple native", or "Profile" for a look: the recipe has no
        // display name); with anything else changed too, "Edit".
        if base.cameraLook != recipe.cameraLook {
            var rest = base.values
            rest.cameraLook = recipe.cameraLook
            return rest == recipe.values ? CameraLookText.recoveredLabel(to: recipe.cameraLook) : "Edit"
        }
        // S17b: a Lens Corrections edit may also refit the crop (Constrain on), so the lens
        // operations are asked before the crop; anything else changed too, "Edit".
        // S17d: Defringe is a Lens Corrections edit too (`edit.lens`).
        if base.lensProfile != recipe.lensProfile || base.lensManual != recipe.lensManual || base.caAuto != recipe.caAuto
            || base.defringe != recipe.defringe {
            var rest = base.values
            rest.lensProfile = recipe.lensProfile
            rest.lensManual = recipe.lensManual
            rest.caAuto = recipe.caAuto
            rest.defringe = recipe.defringe
            rest.crop = recipe.crop
            return rest == recipe.values ? LensEditLabels.gestureLabel(from: base, to: recipe) : "Edit"
        }
        // S16b: a Transform gesture may also refit the crop, so the perspective is asked first
        // (rehearsal: "anything else" compares every value other than the perspective and the crop).
        if base.perspective != recipe.perspective {
            var rest = base.values
            rest.perspective = recipe.perspective
            rest.crop = recipe.crop
            guard rest == recipe.values else { return "Edit" }
            let changed = PerspectiveField.allCases.filter { base.perspective[$0] != recipe.perspective[$0] }
            if changed.count == 1 { return PerspectiveStep.field(changed[0]).label }
            return recipe.perspective.isIdentity ? PerspectiveStep.reset.label : "Transform"
        }
        // S16 (rehearsal: "only the crop" compares every other value).
        if base.crop != recipe.crop {
            var rest = base.values
            rest.crop = recipe.crop
            return rest == recipe.values ? CropStep.classify(from: base.crop, to: recipe.crop).label : "Edit"
        }
        let changed = ToneField.allCases.filter { base.basicTone[$0] != recipe.basicTone[$0] }
        if changed.isEmpty { return EditPatch.setExposure(recipe.exposure).historyLabel }
        if changed.count == 1, base.exposure == recipe.exposure { return changed[0].label }
        return "Edit"
    }
}

/// One step ⌘Z or ⇧⌘Z would take: the target revision and the label of the step.
public struct HistoryStep: Sendable, Hashable {
    public let target: RevisionID
    public let label: String

    public init(target: RevisionID, label: String) {
        self.target = target
        self.label = label
    }
}

/// A variant's persisted head and its undo/redo neighbors (S05 brief section 3.1):
/// undo goes to `parent(head)`; redo pops the top of `redo_entries`.
public struct VariantHistoryState: Sendable, Hashable {
    public let variantID: VariantID
    public let assetID: AssetID
    public let head: RevisionID
    public let generation: VariantGeneration
    public let headSequence: CommandSequence
    public let headRecipe: Data
    public let headRecipeHash: SHA256Digest
    public let undo: HistoryStep?
    public let redo: HistoryStep?
    /// The head revision's flag, rating and label (S05a).
    public let headMetadata: PhotoMetadata

    public init(
        variantID: VariantID, assetID: AssetID, head: RevisionID, generation: VariantGeneration, headSequence: CommandSequence,
        headRecipe: Data, headRecipeHash: SHA256Digest, undo: HistoryStep?, redo: HistoryStep?, headMetadata: PhotoMetadata = .unmarked
    ) {
        self.variantID = variantID
        self.assetID = assetID
        self.head = head
        self.generation = generation
        self.headSequence = headSequence
        self.headRecipe = headRecipe
        self.headRecipeHash = headRecipeHash
        self.undo = undo
        self.redo = redo
        self.headMetadata = headMetadata
    }
}

// MARK: - History and Snapshots panels (S20b)

/// Bounds of the History panel (S20 brief section 3.1; documents 14/17: a 500-step history).
public enum HistoryPanelLimits {
    /// Rows of the head's path per page (loaded on scroll).
    public static let pageSize = 200
    public static let maximumPageSize = 500
    /// Undone steps listed above the head (the ones nearest the head); the rest are counted.
    public static let maximumUndoneRows = 500
    /// Steps one click may move: one transaction with one command row, one event and one redo
    /// entry per step. A longer move is refused (`invalidInput`); ⌘Z still reaches every step.
    public static let maximumMoveSteps = 5_000
    /// A row carries its recipe bytes (for the value column) only up to this size.
    public static let maximumRowRecipeBytes = 16_384
}

/// Where a History-panel row is relative to the head.
public enum HistoryRowState: Sendable, Hashable {
    /// An undone step above the head (shown dimmed): `redoSteps` presses of ⇧⌘Z reach it.
    case undone(redoSteps: Int)
    /// The head.
    case current
    /// A step below the head: `undoSteps` presses of ⌘Z reach it.
    case past(undoSteps: Int)

    /// `undone`, `current` or `past` (accessibility values and ledgers).
    public var name: String {
        switch self {
        case .undone: "undone"
        case .current: "current"
        case .past: "past"
        }
    }

    /// Steps a click on the row moves the head (0 for the current row).
    public var distance: Int {
        switch self {
        case .undone(let steps), .past(let steps): steps
        case .current: 0
        }
    }
}

/// One row of the History panel: a revision on the head's path, or on the variant's redo
/// stack, with the label and action of the event that created it.
public struct HistoryRow: Sendable, Hashable, Identifiable {
    public let revisionID: RevisionID
    public let parentRevisionID: RevisionID?
    /// The sequence of the command that created the revision.
    public let sequence: CommandSequence
    /// `history_events.action` of the creating event (`import`, `edit`, `recover`,
    /// `snapshot.apply`, `metadata`, or an action a newer build wrote).
    public let actionName: String
    public let label: String
    public let state: HistoryRowState
    public let recipeHash: SHA256Digest
    /// The revision's flag, rating and label (a rating step shows them; ADR-041).
    public let metadata: PhotoMetadata
    /// The recipe bytes when small (``HistoryPanelLimits/maximumRowRecipeBytes``), for the
    /// value column; nil otherwise (the row then shows no value).
    public let recipe: Data?

    public init(
        revisionID: RevisionID, parentRevisionID: RevisionID?, sequence: CommandSequence, actionName: String, label: String,
        state: HistoryRowState, recipeHash: SHA256Digest, metadata: PhotoMetadata = .unmarked, recipe: Data? = nil
    ) {
        self.revisionID = revisionID
        self.parentRevisionID = parentRevisionID
        self.sequence = sequence
        self.actionName = actionName
        self.label = label
        self.state = state
        self.recipeHash = recipeHash
        self.metadata = metadata
        self.recipe = recipe
    }

    public var id: RevisionID { revisionID }
    /// The creating action when this build knows it.
    public var action: HistoryAction? { HistoryAction(rawValue: actionName) }
    /// A gesture restored after a crash (ADR-040 item 2): its own glyph and text in the panel.
    public var isRecovered: Bool { action == .recover }
}

/// Where the next page of the head's path starts.
public struct HistoryCursor: Sendable, Hashable {
    public let revisionID: RevisionID
    /// The undo distance of that revision from the head.
    public let depth: Int

    public init(revisionID: RevisionID, depth: Int) {
        self.revisionID = revisionID
        self.depth = depth
    }
}

/// One page of a variant's History panel, read in one transaction: the head, its generation,
/// the undone steps (first page only) and a run of the head's path, newest first.
public struct HistoryPage: Sendable, Hashable {
    public let variantID: VariantID
    public let assetID: AssetID
    public let head: RevisionID
    public let generation: VariantGeneration
    /// Undone steps, newest first: the last one is the next ⇧⌘Z. Empty on later pages.
    public let undone: [HistoryRow]
    /// Undone steps further from the head than ``HistoryPanelLimits/maximumUndoneRows``.
    public let hiddenUndoneCount: Int
    /// The head's path from this page's start, newest first.
    public let path: [HistoryRow]
    /// The start of the next page; nil when this page ends at the import baseline.
    public let next: HistoryCursor?

    public init(
        variantID: VariantID, assetID: AssetID, head: RevisionID, generation: VariantGeneration, undone: [HistoryRow],
        hiddenUndoneCount: Int, path: [HistoryRow], next: HistoryCursor?
    ) {
        self.variantID = variantID
        self.assetID = assetID
        self.head = head
        self.generation = generation
        self.undone = undone
        self.hiddenUndoneCount = hiddenUndoneCount
        self.path = path
        self.next = next
    }
}

/// Snapshot names (S20 brief section 3.2): 1…256 UTF-8 bytes after trimming; duplicates are
/// allowed; the default is the local date and time.
public enum SnapshotNames {
    public static let maximumByteCount = 256

    /// The trimmed name, or nil when it is empty or longer than 256 bytes.
    public static func normalized(_ name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maximumByteCount else { return nil }
        return trimmed
    }

    /// "2026-10-02 14.05.09" in `timeZone` (digits only, so it sorts by time under natural order).
    public static func defaultName(at date: Date, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        func two(_ value: Int?) -> String {
            let number = value ?? 0
            return number < 10 ? "0\(number)" : "\(number)"
        }
        return "\(parts.year ?? 0)-\(two(parts.month))-\(two(parts.day)) \(two(parts.hour)).\(two(parts.minute)).\(two(parts.second))"
    }

    /// Panel order: by name in natural order (digits compare as numbers, case-insensitive),
    /// ties by the snapshot's own sequence.
    public static func sorted<Item>(_ items: [Item], name: (Item) -> String, sequence: (Item) -> Int64) -> [Item] {
        items.sorted { first, second in
            switch name(first).compare(name(second), options: [.numeric, .caseInsensitive, .widthInsensitive]) {
            case .orderedAscending: return true
            case .orderedDescending: return false
            case .orderedSame: return sequence(first) < sequence(second)
            }
        }
    }
}
