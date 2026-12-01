import PhotoDomain
import PhotoParsers

/// The converters from typed external values to native parameters (S22 brief section 6, "preset
/// (delta) mode": absent → untouched; value → convert, validate, set the parameter). INT-3: every
/// row of an operator the Beta 1 graph renders has one, following each operator's sheet mapping
/// notes (S08–S09 sheet 8, S10–S15 sheet 8, S16/S16b briefs). Each target is a
/// ``PresetFieldTable`` path.
///
/// - Numbers are Lightroom's own (the operators use Lightroom's ranges), so most rows copy the
///   integer; a value outside this build's range is *unsupported*, never clamped silently.
/// - `Exposure2012` is quantized to 0.01 EV and `SharpenRadius` to 0.1 px, with a note.
/// - White balance: `As Shot` (the field's explicit reset) removes the operation; `Custom` with
///   `Temperature` and `Tint` sets them on Apple's scale (C-15: structural, appearance differs).
///   `Temperature`/`Tint` without `WhiteBalance` are read as Custom (classifier: unverified).
/// - Curves: the points are authoritative and replace the whole channel; `ToneCurveName2012` is a
///   label (applied as nothing). The three parametric splits are one setting.
/// - Grading goes through ``ColorGradeXMP`` (S12): `SplitToning*` is the current storage of the
///   shadow and highlight wheels; a hue of 360 is 0.
/// - Vignette style 1 (Highlight Priority) is the only style; 2 and 3 are unsupported.
/// - Noise reduction fields without a provider control (Luminance Detail, Color Detail, Color
///   Smoothness) convert only at their default 50 (this build keeps them there).
/// - Crop goes through ``CropXMPMapping/presetCrop(_:)`` (Lightroom's numbers; turned into the photo's
///   frame under hypothesis H4, measured in E-LRP batch 1, when the photo's size is known, and in its
///   unrotated sensor frame, H5 from E-LRP batch 2, when its orientation is known too) and
///   Transform through ``PerspectiveXMPMapping`` (units and signs unverified; a non-zero
///   `PerspectiveUpright` makes every Transform field unsupported).
///
/// The mapping is structural (document 32 level 2). Document 26 states it: "Imported Adobe
/// exposure is only structurally mapped until visual qualification establishes the upstream/
/// process context." No claim is made that the result looks as it does in Lightroom.
public enum PresetApplyPlan {
    /// Rows this build can convert, with a note when the conversion changed the number.
    public struct Converted: Sendable, Hashable {
        public let delta: PresetRecipeDelta
        /// A fixed phrase when the value was quantized or is a label, else empty.
        public let note: String

        public init(delta: PresetRecipeDelta, note: String = "") {
            self.delta = delta
            self.note = note
        }
    }

    /// What one field converts to.
    public enum Conversion: Sendable, Hashable {
        case converted(Converted)
        /// The value has no counterpart in this build (the reason is a fixed phrase).
        case unsupported(String)
        /// The row has no converter in this build.
        case noConverter
    }

    public static let exposureRowID = "FT-037"

    enum Phrase {
        /// A Transform field at its neutral value (0; Scale 100): applied, and exact under any sign or unit convention.
        static let perspectiveNeutral = "at its neutral value: sets no Transform on this axis (exact whatever the signs and units)"
        static let outOfRange = "the value is outside this build's range for the setting"
        static let customNeedsBoth = "a Custom white balance needs both Temperature and Tint"
        static let whiteBalanceValue = "this white balance has no counterpart in this build"
        static let curveLabel = "a label only; the curve points are applied"
        static let invalidCurve = "the curve points are not a valid curve"
        static let splitsTogether = "the three parametric splits are applied together and must all be given"
        static let splitsOrder = "the parametric splits must be strictly increasing within 1…99"
        static let keptAtDefault = "this build keeps it at its default 50"
        static let partOfSetting = "applied as part of one setting"
        static let notANumber = "the value is not a number"
        static let cropUnverified = "crop mapping unverified (Lightroom's crop convention, hypothesis H5)"
        static let constrainValue = "the value is not 0, 1, True or False"
        static let lensSetup = "the lens setup is reported; each photo keeps its own profile"
        static let lensSetupValue = "this lens profile setup has no counterpart in this build"
    }

    // MARK: Row tables

    /// Integer rows that set one integer field: row ID → native path.
    static let integerRows: [String: String] = {
        var rows: [String: String] = [
            "FT-038": PresetFieldTable.tonePath(.contrast), "FT-039": PresetFieldTable.tonePath(.highlights),
            "FT-040": PresetFieldTable.tonePath(.shadows), "FT-041": PresetFieldTable.tonePath(.whites),
            "FT-042": PresetFieldTable.tonePath(.blacks),
            "FT-044": PresetFieldTable.detailBandPath(.texture), "FT-045": PresetFieldTable.detailBandPath(.clarity),
            "FT-047": PresetFieldTable.presencePath(.vibrance), "FT-048": PresetFieldTable.presencePath(.saturation),
            "FT-076": PresetFieldTable.parametricPath(.shadows), "FT-077": PresetFieldTable.parametricPath(.darks),
            "FT-078": PresetFieldTable.parametricPath(.lights), "FT-079": PresetFieldTable.parametricPath(.highlights),
            "FT-131": PresetFieldTable.sharpenPath(.amount), "FT-133": PresetFieldTable.sharpenPath(.detail),
            "FT-134": PresetFieldTable.sharpenPath(.masking),
            "FT-135": PresetFieldTable.noisePath(.luminance), "FT-137": PresetFieldTable.noisePath(.luminanceContrast),
            "FT-138": PresetFieldTable.noisePath(.color),
            "FT-141": PresetFieldTable.vignettePath(.amount), "FT-142": PresetFieldTable.vignettePath(.midpoint),
            "FT-143": PresetFieldTable.vignettePath(.feather), "FT-144": PresetFieldTable.vignettePath(.roundness),
            "FT-145": PresetFieldTable.vignettePath(.highlights),
            "FT-148": PresetFieldTable.grainPath(.amount), "FT-149": PresetFieldTable.grainPath(.size),
            "FT-150": PresetFieldTable.grainPath(.roughness),
            // S17b (batch B1-H; OP-LENS-1, structural, unverified units): Enable Profile Corrections
            // (a 0/1 flag), the three profile amounts (0…200) and the Manual tab. A preset never
            // carries a profile: its name, file, digest (FT-167…170) are metadata rows without a
            // converter, and nothing of an imported LCP or of the lens database is read or written.
            "FT-165": PresetFieldTable.lensEnablePath,
            "FT-171": PresetFieldTable.lensScalePath(.distortion), "FT-172": PresetFieldTable.lensScalePath(.vignetting),
            "FT-173": PresetFieldTable.lensScalePath(.tca),
            "FT-174": PresetFieldTable.lensManualPath(.distortion), "FT-175": PresetFieldTable.lensManualPath(.vignettingAmount),
            "FT-176": PresetFieldTable.lensManualPath(.vignettingMidpoint),
            // S17c: Remove Chromatic Aberration (`crs:AutoLateralCA`, a 0/1 flag): the switch only.
            "FT-177": PresetFieldTable.caAutoEnabledPath,
        ]
        // S17d (batch B1-J; OP-DEFRINGE-1, a candidate until E-DF; structural, unverified units): the six
        // `crs:Defringe*` numbers FT-186…191 (`DefringeXMPMapping.rowID`), each one integer field; a
        // preset's windows are set whole when the delta is applied.
        for field in DefringeField.allCases { rows[DefringeXMPMapping.rowID(field)] = PresetFieldTable.defringePath(field) }
        // HSL and B&W mix: FT-083… in field order (hue, saturation, luminance, gray), bands red … magenta.
        for (fieldIndex, field) in [MixerField.hue, .saturation, .luminance, .gray].enumerated() {
            for band in HueBand.allCases {
                rows["FT-" + threeDigits(83 + fieldIndex * HueBand.count + band.rawValue)] = PresetFieldTable.mixerPath(field, band)
            }
        }
        return rows
    }()

    /// Noise-reduction rows whose field has no provider control: row ID → field.
    static let unavailableNoiseRows: [String: NoiseReductionField] = ["FT-136": .luminanceDetail, "FT-139": .colorDetail, "FT-140": .colorSmoothness]

    static let whiteBalanceRows: Set<String> = ["FT-029", "FT-030", "FT-031"]
    static let curveRows: [String: CurveKind] = ["FT-072": .master, "FT-073": .red, "FT-074": .green, "FT-075": .blue]
    static let splitRows = ["FT-080", "FT-081", "FT-082"]
    static let splitNames = ["ParametricShadowSplit", "ParametricMidtoneSplit", "ParametricHighlightSplit"]
    static let mixerModeRows: Set<String> = ["FT-115", "FT-116"]
    static let gradeRows: Set<String> = Set(ColorGradeXMP.rows.map(\.fieldTableID))
    static let cropGeometryRows = ["FT-152", "FT-153", "FT-154", "FT-155", "FT-156", "FT-157"]
    static let cropConstrainRow = "FT-159"
    static let perspectiveRows: [String: PerspectiveField] = [
        "FT-192": .vertical, "FT-193": .horizontal, "FT-194": .rotate, "FT-195": .scale, "FT-196": .aspect, "FT-197": .x, "FT-198": .y,
    ]
    /// S17b: `crs:LensProfileSetup` (LensDefaults, Auto or Custom). Import only and report only: a
    /// preset never assigns a profile, so the row converts to no setting and is never exported.
    static let lensSetupRow = "FT-166"
    static let lensSetupValues: Set<String> = ["LensDefaults", "Auto", "Custom"]
    /// ADR-130: `crs:Dehaze` (FT-046), applied with the "approximate — not matching Lightroom" note.
    static let dehazeRowID = "FT-046"
    static let otherRows: Set<String> = [exposureRowID, "FT-071", "FT-132", "FT-146", lensSetupRow, dehazeRowID]

    static func threeDigits(_ number: Int) -> String {
        number < 10 ? "00\(number)" : (number < 100 ? "0\(number)" : "\(number)")
    }

    /// Whether a converter exists for the row.
    public static func hasConverter(rowID: String) -> Bool {
        integerRows[rowID] != nil || unavailableNoiseRows[rowID] != nil || whiteBalanceRows.contains(rowID) || curveRows[rowID] != nil
            || splitRows.contains(rowID) || mixerModeRows.contains(rowID) || gradeRows.contains(rowID) || cropGeometryRows.contains(rowID)
            || rowID == cropConstrainRow || perspectiveRows[rowID] != nil || otherRows.contains(rowID)
    }

    // MARK: Conversion

    /// The native value of one field read alone (a document of that one field), or nil when it
    /// does not convert. Fields that depend on others (white balance, splits, crop) need
    /// ``conversion(of:in:)``.
    public static func convert(_ field: CRSField) -> Converted? {
        let document = CRSClassifiedDocument(
            documentClass: .developPreset, processVersion: .current, requiresRGBTables: false, fields: [field], corrections: [],
            foreignPropertyCount: 0, toolkit: nil
        )
        if case .converted(let converted) = conversion(of: field, in: document) { return converted }
        return nil
    }

    /// What one field of a document converts to.
    public static func conversion(of field: CRSField, in document: CRSClassifiedDocument) -> Conversion {
        guard field.problem == nil, let rowID = field.rowID, hasConverter(rowID: rowID) else { return .noConverter }
        if let path = integerRows[rowID] { return integer(field, path: path) }
        if let noise = unavailableNoiseRows[rowID] { return unavailableNoise(field, noise) }
        if whiteBalanceRows.contains(rowID) { return whiteBalance(field, in: document) }
        if let kind = curveRows[rowID] { return curve(field, kind) }
        if splitRows.contains(rowID) { return splits(field, rowID: rowID, in: document) }
        if mixerModeRows.contains(rowID) { return mixerMode(field) }
        if gradeRows.contains(rowID) { return grade(field) }
        if cropGeometryRows.contains(rowID) { return cropGeometry(rowID: rowID, in: document) }
        if rowID == cropConstrainRow { return cropConstrain(field) }
        if let perspective = perspectiveRows[rowID] { return self.perspective(field, perspective, in: document) }
        switch rowID {
        case exposureRowID:
            guard let number = field.value?.number, let exposure = try? ExposureValue(validating: number) else { return .unsupported(Phrase.outOfRange) }
            let exact = abs(number * 100 - Double(exposure.hundredths)) < 1e-9
            return .converted(Converted(delta: PresetRecipeDelta(exposure: exposure), note: exact ? "" : "rounded to the nearest 0.01 EV"))
        case dehazeRowID:
            // ADR-130 item 2: the value applies (Lightroom's number), with the approximation named in the report.
            guard case .integer(let number)? = field.value else { return .unsupported(Phrase.outOfRange) }
            return setting(PresetFieldTable.dehazePath, .integer(number), note: number == 0 ? "" : DehazeStatus.importedNote)
        case "FT-071":
            return .converted(Converted(delta: .empty, note: Phrase.curveLabel))
        case lensSetupRow:
            guard let text = field.text, lensSetupValues.contains(text) else { return .unsupported(Phrase.lensSetupValue) }
            return .converted(Converted(delta: .empty, note: Phrase.lensSetup))
        case "FT-132":
            guard let number = field.value?.number, number.isFinite else { return .unsupported(Phrase.notANumber) }
            let tenths = Int((number * 10).rounded(.toNearestOrAwayFromZero))
            let exact = abs(number * 10 - Double(tenths)) < 1e-9
            return setting(PresetFieldTable.sharpenPath(.radius), .integer(tenths), note: exact ? "" : "rounded to the nearest 0.1 px")
        case "FT-146":
            guard case .integer(let style)? = field.value else { return .unsupported(Phrase.outOfRange) }
            guard style == 1 else { return .unsupported(VignetteValues.unsupportedStyleDiagnostic) }
            return setting(PresetFieldTable.vignetteStylePath, .token(VignetteStyle.highlightPriority.rawValue))
        default:
            return .noConverter
        }
    }

    // MARK: Export (S22c)

    /// The Camera Raw rows an export writes for a native path, in row order (empty: none).
    public static func exportRows(for path: String) -> [String] {
        exportRowsByPath[path] ?? []
    }

    private static let exportRowsByPath: [String: [String]] = {
        var rows: [String: [String]] = [:]
        for (rowID, path) in integerRows { rows[path] = [rowID] }
        for (rowID, field) in unavailableNoiseRows { rows[PresetFieldTable.noisePath(field)] = [rowID] }
        for (rowID, kind) in curveRows { rows[PresetFieldTable.curvePath(kind)] = [rowID] }
        for row in ColorGradeXMP.rows { rows[PresetFieldTable.gradePath(row.field)] = [row.fieldTableID] }
        for (rowID, field) in perspectiveRows { rows[PresetFieldTable.perspectivePath(field)] = [rowID] }
        rows[PresetFieldTable.exposurePath] = [exposureRowID]
        rows[PresetFieldTable.dehazePath] = [dehazeRowID]
        rows[PresetFieldTable.whiteBalancePath] = ["FT-029", "FT-030", "FT-031"]
        rows[PresetFieldTable.splitsPath] = splitRows
        rows[PresetFieldTable.mixerModePath] = ["FT-115"]
        rows[PresetFieldTable.sharpenPath(.radius)] = ["FT-132"]
        rows[PresetFieldTable.vignetteStylePath] = ["FT-146"]
        rows[PresetFieldTable.cropPath] = cropGeometryRows
        rows[PresetFieldTable.cropConstrainPath] = [cropConstrainRow]
        return rows
    }()

    /// The typed Camera Raw values a native value is written as (row ID, value), or nil when it
    /// cannot be written in Lightroom's format: an Auto white balance (our Auto is not
    /// Lightroom's), a Transform or a crop (their mappings are unverified: E-PERSP, E-XMP-CROP).
    public static func exportValues(path: String, value: PresetSettingValue) -> [(rowID: String, value: CRSTypedValue)]? {
        let rows = exportRows(for: path)
        guard !rows.isEmpty, let field = PresetFieldTable.field(path), field.accepts(value) else { return nil }
        switch (field.operation, value) {
        case (PerspectiveValues.operationID, _), (CropValues.operationID, _):
            return nil
        case (_, .whiteBalance(let setting)):
            guard let mode = setting.mode else { return [("FT-029", .text("As Shot"))] }
            guard mode == .custom, let temperature = setting.temperature, let tint = setting.tint else { return nil }
            return [("FT-029", .text("Custom")), ("FT-030", .integer(temperature)), ("FT-031", .integer(tint))]
        case (_, .integer(let number)):
            switch path {
            case PresetFieldTable.exposurePath: return [(exposureRowID, .decimal(Double(number) / 100))]
            case PresetFieldTable.sharpenPath(.radius): return [("FT-132", .decimal(Double(number) / 10))]
            default: return rows.count == 1 ? [(rows[0], .integer(number))] : nil
            }
        case (_, .knots(let knots)):
            return rows.count == 1 ? [(rows[0], .curve(knots.map { CRSCurvePoint(x: $0.x, y: $0.y) }))] : nil
        case (_, .splits(let splits)):
            return splits.count == rows.count ? zip(rows, splits).map { ($0, CRSTypedValue.integer($1)) } : nil
        case (_, .token(let token)):
            switch path {
            case PresetFieldTable.mixerModePath: return [("FT-115", .boolean(token == MixerMode.grayscale.rawValue))]
            case PresetFieldTable.vignetteStylePath: return token == VignetteStyle.highlightPriority.rawValue ? [("FT-146", .integer(1))] : nil
            default: return nil
            }
        case (_, .crop):
            return nil
        }
    }

    /// The deltas of several converted fields merged (later members win; rows are distinct).
    public static func merged(_ deltas: [PresetRecipeDelta]) -> PresetRecipeDelta {
        PresetRecipeDelta.merged(deltas)
    }

    // MARK: Converters

    static func setting(_ path: String, _ value: PresetSettingValue, note: String = "") -> Conversion {
        guard let field = PresetFieldTable.field(path), field.accepts(value) else { return .unsupported(Phrase.outOfRange) }
        return .converted(Converted(delta: PresetRecipeDelta(settings: [path: value]), note: note))
    }

    static func integer(_ field: CRSField, path: String) -> Conversion {
        guard case .integer(let number)? = field.value else { return .unsupported(Phrase.outOfRange) }
        return setting(path, .integer(number))
    }

    static func unavailableNoise(_ field: CRSField, _ noise: NoiseReductionField) -> Conversion {
        guard case .integer(let number)? = field.value else { return .unsupported(Phrase.outOfRange) }
        guard number == noise.defaultValue else { return .unsupported(noise.unavailableReason ?? Phrase.outOfRange) }
        return setting(PresetFieldTable.noisePath(noise), .integer(number), note: Phrase.keptAtDefault)
    }

    static func whiteBalance(_ field: CRSField, in document: CRSClassifiedDocument) -> Conversion {
        let mode = document.field("WhiteBalance")
        func custom() -> WhiteBalanceSetting? {
            guard case .integer(let temperature)? = document.field("Temperature")?.value, case .integer(let tint)? = document.field("Tint")?.value
            else { return nil }
            return try? WhiteBalanceSetting(mode: .custom, temperature: temperature, tint: tint)
        }
        switch field.name {
        case "WhiteBalance":
            switch field.text {
            case "As Shot": return setting(PresetFieldTable.whiteBalancePath, .whiteBalance(.asShot))
            case "Custom":
                guard let setting = custom() else { return .unsupported(Phrase.customNeedsBoth) }
                return self.setting(PresetFieldTable.whiteBalancePath, .whiteBalance(setting))
            default: return .unsupported(Phrase.whiteBalanceValue)
            }
        default:
            // Temperature or Tint: under Custom the WhiteBalance field carries the setting; without
            // WhiteBalance, Temperature carries it (read as Custom).
            guard let setting = custom() else { return .unsupported(Phrase.customNeedsBoth) }
            if mode == nil, field.name == "Temperature" { return self.setting(PresetFieldTable.whiteBalancePath, .whiteBalance(setting)) }
            return .converted(Converted(delta: .empty, note: Phrase.partOfSetting))
        }
    }

    static func curve(_ field: CRSField, _ kind: CurveKind) -> Conversion {
        guard case .curve(let points)? = field.value else { return .unsupported(Phrase.invalidCurve) }
        let knots = points.map { CurveKnot(x: $0.x, y: $0.y) }
        guard ToneCurveValues.isValid(knots) else { return .unsupported(Phrase.invalidCurve) }
        return setting(PresetFieldTable.curvePath(kind), .knots(knots))
    }

    static func splits(_ field: CRSField, rowID: String, in document: CRSClassifiedDocument) -> Conversion {
        var splits: [Int] = []
        for name in splitNames {
            guard case .integer(let value)? = document.field(name)?.value, document.field(name)?.problem == nil else {
                return .unsupported(Phrase.splitsTogether)
            }
            splits.append(value)
        }
        guard ParametricCurveValues.areValidSplits(splits) else { return .unsupported(Phrase.splitsOrder) }
        guard rowID == splitRows[0] else { return .converted(Converted(delta: .empty, note: Phrase.partOfSetting)) }
        return setting(PresetFieldTable.splitsPath, .splits(splits))
    }

    static func mixerMode(_ field: CRSField) -> Conversion {
        let grayscale: Bool
        switch field.value {
        case .boolean(let flag)?: grayscale = flag
        case .text("Black & White")?: grayscale = true
        case .text("Color")?: grayscale = false
        default: return .unsupported(Phrase.outOfRange)
        }
        return setting(PresetFieldTable.mixerModePath, .token((grayscale ? MixerMode.grayscale : .color).rawValue))
    }

    static func grade(_ field: CRSField) -> Conversion {
        guard case .integer(let number)? = field.value, let gradeField = ColorGradeXMP.field(named: field.name) else {
            return .unsupported(Phrase.outOfRange)
        }
        let mapped = ColorGradeXMP.applying([field.name: number], to: .identity)
        if let rejection = mapped.rejected.first { return .unsupported(rejection.reason) }
        return setting(PresetFieldTable.gradePath(gradeField), .integer(mapped.values[gradeField]))
    }

    /// The crop of a document: every geometry row present converts to the one crop setting,
    /// carried by the first of them in row order.
    static func cropGeometry(rowID: String, in document: CRSClassifiedDocument) -> Conversion {
        func decimal(_ name: String) -> Double? { document.field(name)?.value?.number }
        let fields = LightroomCropFields(
            hasCrop: document.field("HasCrop")?.boolean, left: decimal("CropLeft"), top: decimal("CropTop"), right: decimal("CropRight"),
            bottom: decimal("CropBottom"), angle: decimal("CropAngle")
        )
        let carrier = cropGeometryRows.first { id in
            document.fields.contains { $0.rowID == id && $0.problem == nil }
        }
        guard rowID == carrier, let crop = CropXMPMapping.presetCrop(fields) else {
            return .converted(Converted(delta: .empty, note: Phrase.cropUnverified))
        }
        return setting(PresetFieldTable.cropPath, .crop(crop), note: Phrase.cropUnverified)
    }

    static func cropConstrain(_ field: CRSField) -> Conversion {
        var text = field.lexical
        if case .opaque(.scalar(let scalar))? = field.value { text = scalar }
        switch text {
        case "1", "True", "true": return setting(PresetFieldTable.cropConstrainPath, .token("on"), note: Phrase.cropUnverified)
        case "0", "False", "false": return setting(PresetFieldTable.cropConstrainPath, .token("off"), note: Phrase.cropUnverified)
        default: return .unsupported(Phrase.constrainValue)
        }
    }

    static func perspective(_ field: CRSField, _ perspective: PerspectiveField, in document: CRSClassifiedDocument) -> Conversion {
        if let upright = document.field("PerspectiveUpright")?.value?.number, upright != 0 {
            return .unsupported(PerspectiveXMPMapping.uprightNote)
        }
        guard let number = field.value?.number, number.isFinite else { return .unsupported(Phrase.notANumber) }
        var fields = LightroomPerspectiveFields()
        switch perspective {
        case .vertical: fields.vertical = number
        case .horizontal: fields.horizontal = number
        case .rotate: fields.rotate = number
        case .scale: fields.scale = number
        case .aspect: fields.aspect = number
        case .x: fields.x = number
        case .y: fields.y = number
        }
        guard let imported = PerspectiveXMPMapping.importPerspective(fields), !imported.uprightUnsupported else {
            return .unsupported(Phrase.notANumber)
        }
        // ADR-115 area review EF finding 5: an explicit neutral value is applied like any other (a preset with
        // Transform checked writes all seven fields, and Lightroom sets them), never skipped as inert.
        if number == Double(perspective.defaultValue) {
            return setting(PresetFieldTable.perspectivePath(perspective), .integer(perspective.defaultValue), note: Phrase.perspectiveNeutral)
        }
        // The mapping's first note is the general "unverified" sentence (the field carries the
        // unverified label); later notes say what was rounded or clamped.
        let note = ([PerspectiveXMPMapping.unverifiedLabel] + imported.notes.dropFirst()).joined(separator: "; ")
        return setting(PresetFieldTable.perspectivePath(perspective), .integer(imported.perspective[perspective]), note: note)
    }
}
