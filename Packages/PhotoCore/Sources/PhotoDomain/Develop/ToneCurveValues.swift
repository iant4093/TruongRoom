import Foundation

/// The four point curves of `toneCurve` v1 (S10–S15 operator sheet 2.1): the master curve, applied
/// to all three channels, then one curve per channel. The raw value is the key in recipe bytes.
public enum CurveKind: String, Sendable, Hashable, CaseIterable, Codable {
    case master
    case red
    case green
    case blue

    /// "RGB", "Red", "Green", "Blue" (the channel popup).
    public var channelLabel: String {
        switch self {
        case .master: "RGB"
        case .red: "Red"
        case .green: "Green"
        case .blue: "Blue"
        }
    }

    /// The history label of an edit of this curve: "Tone Curve", "Red Channel Curve", … (menus
    /// read "Undo Tone Curve").
    public var historyLabel: String {
        switch self {
        case .master: "Tone Curve"
        case .red: "Red Channel Curve"
        case .green: "Green Channel Curve"
        case .blue: "Blue Channel Curve"
        }
    }

    /// The three per-channel curves in the order they are applied.
    public static let channels: [CurveKind] = [.red, .green, .blue]
}

/// One knot of a point curve: integers 0…255 on both axes (Lightroom's numbers,
/// `crs:ToneCurvePV2012…`; x is the input and y the output, in the curve's encoded domain).
public struct CurveKnot: Sendable, Hashable, CustomStringConvertible {
    public static let minimum = 0
    public static let maximum = 255

    public let x: Int
    public let y: Int

    /// Each coordinate is clamped to 0…255.
    public init(x: Int, y: Int) {
        self.x = min(max(x, Self.minimum), Self.maximum)
        self.y = min(max(y, Self.minimum), Self.maximum)
    }

    public var description: String { "(\(x), \(y))" }
}

/// One of the seven integers of the parametric curve (operator sheet 2.2): the four region
/// values and the three splits between the regions.
public enum ParametricField: String, Sendable, Hashable, CaseIterable, Codable {
    case shadows
    case darks
    case lights
    case highlights
    case shadowSplit
    case midtoneSplit
    case highlightSplit

    /// The four region values in panel order (as Lightroom lists them: Highlights first).
    public static let regions: [ParametricField] = [.highlights, .lights, .darks, .shadows]
    /// The three splits in ascending order (their index is the index in `splits`).
    public static let splits: [ParametricField] = [.shadowSplit, .midtoneSplit, .highlightSplit]

    public var isSplit: Bool { splitIndex != nil }

    /// 0, 1 or 2 for a split; nil for a region value.
    public var splitIndex: Int? {
        switch self {
        case .shadowSplit: 0
        case .midtoneSplit: 1
        case .highlightSplit: 2
        case .shadows, .darks, .lights, .highlights: nil
        }
    }

    /// The row title: "Highlights", "Lights", "Darks", "Shadows"; "Shadow Split", "Midtone
    /// Split", "Highlight Split".
    public var label: String {
        switch self {
        case .shadows: "Shadows"
        case .darks: "Darks"
        case .lights: "Lights"
        case .highlights: "Highlights"
        case .shadowSplit: "Shadow Split"
        case .midtoneSplit: "Midtone Split"
        case .highlightSplit: "Highlight Split"
        }
    }

    /// The history label: "Curve Highlights", "Curve Shadow Split", … (the Basic panel already
    /// has steps named "Highlights" and "Shadows").
    public var historyLabel: String { "Curve \(label)" }

    /// `curve.param.shadows` for a region value, `curve.split.shadow` for a split (accessibility
    /// ids `develop.curve.param.shadows`, `develop.curve.split.shadow`).
    public var controlID: String {
        switch self {
        case .shadows, .darks, .lights, .highlights: "curve.param.\(rawValue)"
        case .shadowSplit: "curve.split.shadow"
        case .midtoneSplit: "curve.split.midtone"
        case .highlightSplit: "curve.split.highlight"
        }
    }

    /// The value the field has when nothing was set: 0 for a region, 25 / 50 / 75 for the splits.
    public var defaultValue: Int {
        splitIndex.map { ParametricCurveValues.defaultSplits[$0] } ?? 0
    }
}

/// The parametric part of `toneCurve` v1 (OP-CURVE-PARAM-1; operator sheet 2.2): four region
/// values (Lightroom's numbers, −100…+100, default 0: `crs:ParametricShadows` …) and three
/// splits (1…99, strictly increasing, default 25 / 50 / 75: `crs:ParametricShadowSplit` …).
///
/// The recipe accepts any strictly increasing splits. The editor keeps a gap of at least
/// ``editorSplitGap`` between two splits (``with(_:_:)``); a stored recipe with a smaller gap is
/// read as it is.
public struct ParametricCurveValues: Sendable, Hashable, CustomStringConvertible {
    public static let minimum = -100
    public static let maximum = 100
    public static let minimumSplit = 1
    public static let maximumSplit = 99
    public static let defaultSplits = [25, 50, 75]
    /// The least distance the editor leaves between two splits (tune; Lightroom's own limit is
    /// unverified).
    public static let editorSplitGap = 5
    public static let keyboardStep = 5
    public static let fineStep = 1

    public static let identity = ParametricCurveValues(unchecked: 0, 0, 0, 0, splits: defaultSplits)

    public let shadows: Int
    public let darks: Int
    public let lights: Int
    public let highlights: Int
    /// Three values, strictly increasing, each 1…99.
    public let splits: [Int]

    private init(unchecked shadows: Int, _ darks: Int, _ lights: Int, _ highlights: Int, splits: [Int]) {
        self.shadows = shadows
        self.darks = darks
        self.lights = lights
        self.highlights = highlights
        self.splits = splits
    }

    /// Validation before any graph execution: a region value outside −100…100, or splits that
    /// are not three strictly increasing values in 1…99, are `invalidInput`.
    public init(shadows: Int = 0, darks: Int = 0, lights: Int = 0, highlights: Int = 0,
                splits: [Int] = ParametricCurveValues.defaultSplits) throws(PhotoError) {
        for (field, value) in [(ParametricField.shadows, shadows), (.darks, darks), (.lights, lights), (.highlights, highlights)] {
            guard (Self.minimum...Self.maximum).contains(value) else {
                throw PhotoError(.invalidInput, safeDiagnostic: "parametric \(field.rawValue) \(value) is outside -100...100")
            }
        }
        guard Self.areValidSplits(splits) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "parametric splits must be three strictly increasing values in 1...99")
        }
        self.init(unchecked: shadows, darks, lights, highlights, splits: splits)
    }

    /// Three values in 1…99, strictly increasing.
    public static func areValidSplits(_ splits: [Int]) -> Bool {
        splits.count == 3 && splits.allSatisfy { (minimumSplit...maximumSplit).contains($0) } && splits[0] < splits[1] && splits[1] < splits[2]
    }

    public static func clamp(_ value: Int) -> Int { min(max(value, minimum), maximum) }

    public subscript(field: ParametricField) -> Int {
        switch field {
        case .shadows: shadows
        case .darks: darks
        case .lights: lights
        case .highlights: highlights
        case .shadowSplit: splits[0]
        case .midtoneSplit: splits[1]
        case .highlightSplit: splits[2]
        }
    }

    /// The range a split may take in the editor: at least ``editorSplitGap`` from each neighbor
    /// and within 1…99. When the stored neighbors are closer than that (an imported recipe), the
    /// range only keeps the splits strictly increasing (it may then hold just the current
    /// value). Nil for an index that is not 0, 1 or 2.
    public func editorRange(ofSplit index: Int) -> ClosedRange<Int>? {
        guard (0..<3).contains(index) else { return nil }
        func bounds(gap: Int) -> (Int, Int) {
            let lower = index == 0 ? Self.minimumSplit : splits[index - 1] + gap
            let upper = index == 2 ? Self.maximumSplit : splits[index + 1] - gap
            return (lower, upper)
        }
        let wide = bounds(gap: Self.editorSplitGap)
        if wide.0 <= wide.1 { return wide.0...wide.1 }
        let tight = bounds(gap: 1)
        return tight.0 <= tight.1 ? tight.0...tight.1 : nil
    }

    /// The same values with one field changed. A region value is clamped to −100…100; a split
    /// is clamped to ``editorRange(ofSplit:)``, so the result is always valid.
    public func with(_ field: ParametricField, _ value: Int) -> ParametricCurveValues {
        if let index = field.splitIndex {
            guard let range = editorRange(ofSplit: index) else { return self }
            var next = splits
            next[index] = min(max(value, range.lowerBound), range.upperBound)
            return ParametricCurveValues(unchecked: shadows, darks, lights, highlights, splits: next)
        }
        let clamped = Self.clamp(value)
        return ParametricCurveValues(
            unchecked: field == .shadows ? clamped : shadows, field == .darks ? clamped : darks, field == .lights ? clamped : lights,
            field == .highlights ? clamped : highlights, splits: splits
        )
    }

    /// Every region value 0: the parametric curve is the identity whatever the splits are.
    public var isRenderIdentity: Bool { shadows == 0 && darks == 0 && lights == 0 && highlights == 0 }

    public var description: String {
        "shadows \(shadows), darks \(darks), lights \(lights), highlights \(highlights), splits \(splits)"
    }
}

/// The parameters of `toneCurve` v1 (OP-CURVE-PARAM-1 then OP-CURVE-1; operator sheets 0.10, 2.1,
/// 2.2): four point curves, each a plain list of integer knots, and the parametric curve.
///
/// **Knot lists.** 2…64 knots, x strictly increasing, the first x 0 and the last x 255, any y in
/// 0…255. A list that breaks a rule is refused (`invalidInput`), never reordered or repaired.
/// The default is the identity `[(0, 0), (255, 255)]`. The values are Lightroom's integers
/// (`crs:ToneCurvePV2012`, `…Red`, `…Green`, `…Blue`), so a preset's curve fills a list as it is
/// (S22). No pixel match with Lightroom is claimed: the interpolation between the knots is this
/// project's (``PointCurve``).
///
/// **Order.** Per channel, in the curve's encoded domain (``TransferTRC``): the parametric curve,
/// then the master curve, then the channel's own curve.
///
/// **Recipe identity and render identity differ (operator sheet 0.6).** The operation is in the
/// recipe when any stored value differs from its default, so splits moved while every region
/// value is 0 survive a reopen. Its graph node exists only when it changes pixels: a point curve
/// that is not the identity, or a region value that is not 0.
///
/// **Versions (ADR-140, under ADR-100.1; version lines owned by packet P1).** Version 1 is OP-CURVE-PARAM-1 then
/// OP-CURVE-1 (S11). Version 2 keeps version 1's parametric stage and replaces the point curves by V5-PC (tone v5
/// lane, PERCEPTUAL-MATCH, ADR-120 item 9). Both have the same parameters. **The recorded version is kept**, as for
/// `grain`, `perspective` and `postCropVignette`: decoded values carry their version and every edit keeps it; only
/// the edit that creates the operation records ``algorithmVersion``, because values at recipe identity always carry
/// it. ``ToneProcessV3/isEnabled`` decides whether version 2 exists.
public struct ToneCurveValues: Sendable, Hashable, CustomStringConvertible {
    public static let operationID = "toneCurve"
    /// The version new operations record: 2 (V5-PC) when ``ToneProcessV3/isEnabled``, else 1.
    public static var algorithmVersion: Int { ToneProcessV3.isEnabled ? 2 : legacyVersion }
    /// S11's curves, kept for the recipes that recorded them.
    public static let legacyVersion = 1
    /// The versions this build renders (version 2 only with ``ToneProcessV3/isEnabled``).
    public static var renderableVersions: Set<Int> { ToneProcessV3.isEnabled ? [1, 2] : [1] }
    public static let minimumKnots = 2
    public static let maximumKnots = 64
    public static let identityKnots = [CurveKnot(x: 0, y: 0), CurveKnot(x: 255, y: 255)]

    /// Every curve the identity and the parametric curve at its defaults, at ``algorithmVersion`` (computed: it follows
    /// ``ToneProcessV3``).
    public static var identity: ToneCurveValues {
        ToneCurveValues(unchecked: identityKnots, red: identityKnots, green: identityKnots, blue: identityKnots, parametric: .identity,
                        version: algorithmVersion)
    }

    public let master: [CurveKnot]
    public let red: [CurveKnot]
    public let green: [CurveKnot]
    public let blue: [CurveKnot]
    public let parametric: ParametricCurveValues
    /// The operation version that renders these values (1 or 2; ``algorithmVersion`` at recipe identity).
    public let version: Int

    private init(unchecked master: [CurveKnot], red: [CurveKnot], green: [CurveKnot], blue: [CurveKnot], parametric: ParametricCurveValues,
                 version: Int) {
        self.master = master
        self.red = red
        self.green = green
        self.blue = blue
        self.parametric = parametric
        // No operation, nothing to version: values at recipe identity always carry the current version.
        let isDefault = [master, red, green, blue].allSatisfy { $0 == Self.identityKnots } && parametric == .identity
        self.version = isDefault ? Self.algorithmVersion : version
    }

    /// Validation before any graph execution: every knot list must satisfy ``knotFault(_:)``, and the version must be
    /// one this build renders (else `invalidInput`).
    public init(master: [CurveKnot] = ToneCurveValues.identityKnots, red: [CurveKnot] = ToneCurveValues.identityKnots,
                green: [CurveKnot] = ToneCurveValues.identityKnots, blue: [CurveKnot] = ToneCurveValues.identityKnots,
                parametric: ParametricCurveValues = .identity, version: Int = ToneCurveValues.algorithmVersion) throws(PhotoError) {
        for (kind, knots) in [(CurveKind.master, master), (.red, red), (.green, green), (.blue, blue)] {
            if let fault = Self.knotFault(knots) {
                throw PhotoError(.invalidInput, safeDiagnostic: "toneCurve \(kind.rawValue) \(fault)")
            }
        }
        guard Self.renderableVersions.contains(version) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "toneCurve version \(version) is not rendered by this build")
        }
        self.init(unchecked: master, red: red, green: green, blue: blue, parametric: parametric, version: version)
    }

    /// Why a knot list is not a point curve, or nil when it is one: 2…64 knots, the first x 0,
    /// the last x 255, x strictly increasing. (A ``CurveKnot`` is always within 0…255.)
    public static func knotFault(_ knots: [CurveKnot]) -> String? {
        guard knots.count >= minimumKnots else { return "has fewer than \(minimumKnots) knots" }
        guard knots.count <= maximumKnots else { return "has more than \(maximumKnots) knots" }
        guard knots[0].x == CurveKnot.minimum else { return "does not start at x 0" }
        guard knots[knots.count - 1].x == CurveKnot.maximum else { return "does not end at x 255" }
        for index in 1..<knots.count where knots[index].x <= knots[index - 1].x {
            return "has x values that are not strictly increasing"
        }
        return nil
    }

    public static func isValid(_ knots: [CurveKnot]) -> Bool { knotFault(knots) == nil }

    /// The knots of one curve.
    public subscript(kind: CurveKind) -> [CurveKnot] {
        switch kind {
        case .master: master
        case .red: red
        case .green: green
        case .blue: blue
        }
    }

    /// The same values with one curve's knots replaced. A list that is not a point curve leaves
    /// the values unchanged (nothing is repaired).
    public func with(_ kind: CurveKind, knots: [CurveKnot]) -> ToneCurveValues {
        guard Self.isValid(knots) else { return self }
        return ToneCurveValues(
            unchecked: kind == .master ? knots : master, red: kind == .red ? knots : red, green: kind == .green ? knots : green,
            blue: kind == .blue ? knots : blue, parametric: parametric, version: version
        )
    }

    /// The same values with another parametric curve. Every edit keeps `self`'s version (from recipe identity, which
    /// carries ``algorithmVersion``, it is the edit that creates the operation).
    public func with(parametric: ParametricCurveValues) -> ToneCurveValues {
        ToneCurveValues(unchecked: master, red: red, green: green, blue: blue, parametric: parametric, version: version)
    }

    /// ADR-140 with ADR-100.1: the same curves at the current version (Update to Current Process). Values without an
    /// operation are returned unchanged.
    public var atCurrentProcess: ToneCurveValues {
        guard !isRecipeIdentity else { return self }
        return ToneCurveValues(unchecked: master, red: red, green: green, blue: blue, parametric: parametric, version: Self.algorithmVersion)
    }

    /// A stored operation that is not at the current version.
    public var needsProcessUpdate: Bool { !isRecipeIdentity && version != Self.algorithmVersion }

    /// The same values with one parametric field changed (clamped; see ``ParametricCurveValues/with(_:_:)``).
    public func with(_ field: ParametricField, _ value: Int) -> ToneCurveValues {
        with(parametric: parametric.with(field, value))
    }

    /// Whether one curve is the identity `[(0, 0), (255, 255)]`.
    public func isIdentity(_ kind: CurveKind) -> Bool { self[kind] == Self.identityKnots }

    /// Every stored value at its default: the operation is absent from the recipe.
    public var isRecipeIdentity: Bool { self == .identity }

    /// No graph node: all four point curves are the identity and every region value is 0
    /// (moved splits are stored but change nothing then).
    public var isRenderIdentity: Bool {
        CurveKind.allCases.allSatisfy(isIdentity) && parametric.isRenderIdentity
    }

    public var description: String {
        let base = "master \(master), red \(red), green \(green), blue \(blue), parametric (\(parametric))"
        return version == Self.legacyVersion ? base : base + ", version \(version)"
    }
}

/// The encoder element of one `toneCurve` operation, at the values' own version (a version-1 recipe re-encodes as
/// version 1, byte for byte):
/// `{"id":"toneCurve","params":{"blue":[[0,0],[255,255]],"green":[[0,0],[255,255]],"master":[[0,10],[40,36],[128,130],[200,212],[255,245]],"parametric":{"darks":0,"highlights":0,"lights":0,"shadows":0,"splits":[25,50,75]},"red":[[0,0],[255,255]]},"version":1}`.
/// All five keys (and the five keys of `parametric`) are always present; the strict decoder
/// requires exactly them.
public struct ToneCurveOperationElement: Sendable, Hashable, Encodable {
    public let curve: ToneCurveValues

    public init(_ curve: ToneCurveValues) {
        self.curve = curve
    }

    enum CodingKeys: String, CodingKey {
        case id, params, version
    }

    private struct Parametric: Encodable {
        let darks: Int
        let highlights: Int
        let lights: Int
        let shadows: Int
        let splits: [Int]
    }

    private struct Parameters: Encodable {
        let blue: [[Int]]
        let green: [[Int]]
        let master: [[Int]]
        let parametric: Parametric
        let red: [[Int]]
    }

    /// `[[x, y], …]`.
    public static func pairs(_ knots: [CurveKnot]) -> [[Int]] { knots.map { [$0.x, $0.y] } }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(ToneCurveValues.operationID, forKey: .id)
        let parametric = curve.parametric
        try container.encode(
            Parameters(
                blue: Self.pairs(curve.blue), green: Self.pairs(curve.green), master: Self.pairs(curve.master),
                parametric: Parametric(darks: parametric.darks, highlights: parametric.highlights, lights: parametric.lights,
                                       shadows: parametric.shadows, splits: parametric.splits),
                red: Self.pairs(curve.red)
            ),
            forKey: .params
        )
        try container.encode(curve.version, forKey: .version)
    }
}

/// History labels of the S11 edits, and the label of a recovered gesture (launch recovery names
/// the recovered step from the checkpointed recipe, which stores no label).
public enum CurveEditLabels {
    /// One drag of the Targeted Adjustment Tool in the tone curve mode.
    public static let targeted = "Tone Curve (targeted)"

    /// The label of the gesture that changed only the tone curve from `base` to `recipe`; nil
    /// when it changed several unrelated things:
    /// - one point curve: its name ("Tone Curve", "Red Channel Curve");
    /// - one parametric field: its name ("Curve Highlights", "Curve Midtone Split").
    public static func gestureLabel(from base: DevelopRecipe, to recipe: DevelopRecipe) -> String? {
        let curves = CurveKind.allCases.filter { base.toneCurve[$0] != recipe.toneCurve[$0] }
        let fields = ParametricField.allCases.filter { base.toneCurve.parametric[$0] != recipe.toneCurve.parametric[$0] }
        if curves.count == 1, fields.isEmpty { return curves[0].historyLabel }
        if curves.isEmpty, fields.count == 1 { return fields[0].historyLabel }
        return nil
    }
}

// MARK: - toneCurve version 2: the V5-PC point-curve math (ADR-140 packet P4; ADR-120 item 9)

/// The point-curve domain of `toneCurve` version 2 (V5-PC, PERCEPTUAL-MATCH under ADR-120 item 9; plan
/// `TestWork/tone-slice-plan-2026-11-14/PLAN.md` §3.3). It is here, beside the values, for the same reason as
/// version 1's ``TransferTRC`` and ``PointCurve``: PhotoImaging bakes its tables from it, and the Targeted
/// Adjustment Tool reads its axis and places a knot with it. The numbers are the frozen arm's (`vpc.py` `enc`,
/// `dec`; `Tests/Fixtures/adr140/tables.json` `v5pc`); a PhotoImaging test checks them against the generated
/// table `ToneProcessV3Tables.V5PC`.
///
/// - **Space:** linear ProPhoto (ROMM RGB, D50), converted from the working linear Rec.2020 with the analytic
///   matrix of the ProPhoto export (ADR-112 item 5: Bradford D65 → D50), so the curve sees the same numbers a
///   ProPhoto export writes. Values are clipped to [0, 1] before encoding (the frozen arm; Lightroom's pre-curve
///   values never exceed 1). This clip is disclosed: headroom and out-of-gamut values do not survive a version-2
///   point curve.
/// - **Transfer:** the standard sRGB curve with the published slope 12.92 (not TR-C's corrected toe), as frozen.
/// - **Axis:** encoded × 255, the axis of Lightroom's integer knots.
public enum CurveV2Domain {
    public static let linearLimit = 0.0031308
    public static let linearSlope = 12.92
    public static let scale = 1.055
    public static let offset = 0.055
    public static let gamma = 2.4
    public static let decodeLimit = 0.04045

    /// Linear → encoded (`vpc.enc`, 'sRGB'), for a value already clipped to [0, 1].
    public static func encode(_ value: Double) -> Double {
        value <= linearLimit ? linearSlope * value : scale * pow(max(value, 1e-12), 1 / gamma) - offset
    }

    /// Encoded → linear (`vpc.dec`, 'sRGB').
    public static func decode(_ encoded: Double) -> Double {
        encoded <= decodeLimit ? encoded / linearSlope : pow((max(encoded, 0) + offset) / scale, gamma)
    }

    /// Linear Rec.2020 (D65) → linear ProPhoto (D50), rows. Equal to PhotoImaging's analytic export matrix
    /// (`AnalyticOutputMatrix.rec2020ToProPhoto`, computed from the published chromaticities); a test holds the
    /// two within 1e-15.
    public static let rec2020ToProPhoto: [[Double]] = [
        [0.8351932494374542, 0.04886530848171704, 0.11594144208082875],
        [0.05403457268220891, 0.9289098956999434, 0.01705553161784776],
        [-0.002342038970725353, 0.03633215316169458, 0.966009885809031],
    ]

    /// The inverse, rows.
    public static let proPhotoToRec2020: [[Double]] = [
        [1.2006506475735401, -0.0575637188383258, -0.14308692873521414],
        [-0.06994344512182153, 1.0806279530976564, -0.010684507975834832],
        [0.0055415235871868924, -0.04078256066973625, 1.0352410370825493],
    ]

    /// The luminance row of ROMM RGB (Y of XYZ D50 per ProPhoto channel), for the Targeted Adjustment Tool's axis.
    public static let proPhotoLuminance = (red: 0.28807112822929337, green: 0.7118432178101014, blue: 8.565396060525902e-05)

    /// `m · v` with each row's sum taken left to right.
    public static func multiply(_ m: [[Double]], _ v: (Double, Double, Double)) -> (Double, Double, Double) {
        (m[0][0] * v.0 + m[0][1] * v.1 + m[0][2] * v.2,
         m[1][0] * v.0 + m[1][1] * v.1 + m[1][2] * v.2,
         m[2][0] * v.0 + m[2][1] * v.1 + m[2][2] * v.2)
    }

    /// The tone the Targeted Adjustment Tool reads for a version-2 curve from a sample of the curve's input
    /// (linear Rec.2020): the ProPhoto channels clipped to [0, 1], their ROMM luminance, encoded; in [0, 1]. Nil
    /// for a sample that is not three finite numbers. This axis is the product's choice (Lightroom's own reading
    /// point is unmeasured), the version-2 analogue of version 1's encoded Rec.2020 luminance.
    public static func encodedLuminance(rgb: [Double]) -> Double? {
        guard rgb.count == 3, rgb.allSatisfy(\.isFinite) else { return nil }
        let p = multiply(rec2020ToProPhoto, (rgb[0], rgb[1], rgb[2]))
        func clip(_ x: Double) -> Double { min(max(x, 0), 1) }
        let w = proPhotoLuminance
        let luminance = w.red * clip(p.0) + w.green * clip(p.1) + w.blue * clip(p.2)
        return min(max(encode(clip(luminance)), 0), 1)
    }
}

/// One point curve of `toneCurve` version 2 (V5-PC, `vpc.py` `lut`): a **natural cubic spline** through the
/// stored integer knots on the 0…255 axis (second derivative 0 at both ends), evaluated at the input clamped to
/// the knots' range and clipped to [0, 255]. Two knots are a straight line. This replaces version 1's
/// shape-preserving Hermite (``PointCurve``) for version-2 operations only; version 1 is unchanged.
public struct NaturalPointCurve: Sendable, Hashable {
    /// The stored integers as Float64 (x strictly increasing from 0 to 255).
    public let xs: [Double]
    public let ys: [Double]
    /// The second derivative at each knot (0 at both ends; all 0 for two knots).
    public let secondDerivatives: [Double]

    /// Nil when the list is not a point curve (``ToneCurveValues/knotFault(_:)``).
    public init?(_ knots: [CurveKnot]) {
        guard ToneCurveValues.isValid(knots) else { return nil }
        xs = knots.map { Double($0.x) }
        ys = knots.map { Double($0.y) }
        secondDerivatives = Self.naturalSecondDerivatives(xs: xs, ys: ys)
    }

    /// The tridiagonal system of the natural spline, solved by the Thomas algorithm (diagonally dominant):
    /// `h₍ᵢ₋₁₎ Mᵢ₋₁ + 2 (h₍ᵢ₋₁₎ + hᵢ) Mᵢ + hᵢ Mᵢ₊₁ = 6 (dᵢ − dᵢ₋₁)`, `M₀ = Mₙ₋₁ = 0`.
    static func naturalSecondDerivatives(xs: [Double], ys: [Double]) -> [Double] {
        let n = xs.count
        var m = [Double](repeating: 0, count: n)
        guard n > 2 else { return m }
        let inner = n - 2
        var diagonal = [Double](repeating: 0, count: inner)
        var upper = [Double](repeating: 0, count: inner)
        var right = [Double](repeating: 0, count: inner)
        for row in 0..<inner {
            let i = row + 1
            let h0 = xs[i] - xs[i - 1], h1 = xs[i + 1] - xs[i]
            diagonal[row] = 2 * (h0 + h1)
            upper[row] = h1
            right[row] = 6 * ((ys[i + 1] - ys[i]) / h1 - (ys[i] - ys[i - 1]) / h0)
        }
        // Forward sweep; the sub-diagonal of row r is h₍r₎ = xs[r + 1] − xs[r].
        if inner > 1 {
            for row in 1..<inner {
                let lower = xs[row + 1] - xs[row]
                let factor = lower / diagonal[row - 1]
                diagonal[row] -= factor * upper[row - 1]
                right[row] -= factor * right[row - 1]
            }
        }
        var solution = [Double](repeating: 0, count: inner)
        for row in stride(from: inner - 1, through: 0, by: -1) {
            let next = row + 1 < inner ? solution[row + 1] : 0
            solution[row] = (right[row] - upper[row] * next) / diagonal[row]
        }
        for row in 0..<inner { m[row + 1] = solution[row] }
        return m
    }

    /// The curve at `x` on the 0…255 axis: the spline at `x` clamped to [first x, last x], clipped to [0, 255]
    /// (two knots: the straight line, unclipped, as `np.interp`).
    public func callAsFunction(_ x: Double) -> Double {
        let count = xs.count
        let clamped = min(max(x, xs[0]), xs[count - 1])
        var lower = 0
        var upper = count - 1
        while upper - lower > 1 {
            let middle = (lower + upper) / 2
            if xs[middle] <= clamped { lower = middle } else { upper = middle }
        }
        let h = xs[lower + 1] - xs[lower]
        let t = clamped - xs[lower]
        if count == 2 {
            return ys[0] + (ys[1] - ys[0]) / h * t
        }
        let m0 = secondDerivatives[lower], m1 = secondDerivatives[lower + 1]
        let slope = (ys[lower + 1] - ys[lower]) / h - h * (2 * m0 + m1) / 6
        let value = ys[lower] + t * (slope + t * (m0 / 2 + t * (m1 - m0) / (6 * h)))
        return min(max(value, Double(CurveKnot.minimum)), Double(CurveKnot.maximum))
    }
}
