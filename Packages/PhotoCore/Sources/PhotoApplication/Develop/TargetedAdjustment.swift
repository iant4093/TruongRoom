import Foundation
import PhotoContracts
import PhotoDomain

extension DevelopControl {
    /// The control's value in the operation values Develop shows.
    public func value(in values: DevelopValues) -> Int {
        switch self {
        case .exposure: values.exposure.hundredths
        case .tone(let field): values.basicTone[field]
        case .presence(let field): values.presence[field]
        case .mixer(let field, let band): values.colorMixer[field, band]
        // Rehearsal: the S08/S13/S14 controls, as `value(in recipe:)` reads them (As Shot has no number: 0).
        case .whiteBalance(let field): (field == .temperature ? values.whiteBalance.temperature : values.whiteBalance.tint) ?? 0
        case .sharpen(let field): values.sharpen[field]
        case .noiseReduction(let field): values.noiseReduction[field]
        case .detailBand(let field): values.detailBand[field]
        case .dehaze: values.dehaze.amount
        case .parametric(let field): values.toneCurve.parametric[field]
        case .grade(let field): values.colorGrade[field]
        case .vignette(let field): values.postCropVignette[field]
        case .grain(let field): values.grain[field]
        case .perspective(let field): values.perspective[field]
        case .lensScale(let field): values.lensProfile.scales[field]
        case .lensManual(let field): values.lensManual[field]
        case .defringe(let field): values.defringe[field]
        }
    }

    /// The same values with this control set to `value` (clamped to the control's range).
    public func setting(_ value: Int, in values: DevelopValues) -> DevelopValues {
        var result = values
        switch self {
        case .exposure: result.exposure = .clamping(hundredths: value)
        case .tone(let field): result.basicTone = values.basicTone.with(field, value)
        case .presence(let field): result.presence = values.presence.with(field, value)
        case .mixer(let field, let band): result.colorMixer = values.colorMixer.with(field, band, value)
        // Rehearsal: the S08/S13/S14 controls, as their patches set them (a white balance number keeps
        // the other number; the result is always custom, as `patch(_:companion:)` makes it).
        case .whiteBalance(let field):
            result.whiteBalance = .clamping(
                mode: .custom,
                temperature: field == .temperature ? value : (values.whiteBalance.temperature ?? WhiteBalanceSetting.temperatureRange.lowerBound),
                tint: field == .tint ? value : (values.whiteBalance.tint ?? 0)
            )
        case .sharpen(let field): result.sharpen = values.sharpen.with(field, value)
        case .noiseReduction(let field): result.noiseReduction = values.noiseReduction.with(field, value)
        case .detailBand(let field): result.detailBand = values.detailBand.with(field, value)
        case .dehaze: result.dehaze = values.dehaze.with(amount: value)
        case .parametric(let field): result.toneCurve = values.toneCurve.with(field, value)
        case .grade(let field): result.colorGrade = values.colorGrade.with(field, value)
        case .vignette(let field): result.postCropVignette = values.postCropVignette.with(field, value)
        // S15: without a variant no seed can be offered (`setting(_:in:variantID:)` is the row's path).
        case .grain(let field): result.grain = values.grain.with(field, value, seed: nil)
        // Rehearsal (S16b): the field only; the crop refit needs the source size (Develop does it).
        case .perspective(let field): result.perspective = values.perspective.with(field, value)
        // S17b: the lens rows (a crop refit, when Constrain is on, needs the source size: Develop does it).
        case .lensScale(let field): result.lensProfile = values.lensProfile.with(field, value)
        case .lensManual(let field): result.lensManual = values.lensManual.with(field, value)
        // S17d: a hue endpoint is clamped to the colour's other endpoint, as the command applies it.
        case .defringe(let field): result.defringe = values.defringe.with(field, value)
        }
        return result
    }

    /// The S10 rows: the two Presence rows (Vibrance, Saturation) and the 32 color mixer rows.
    public static let presenceRows: [DevelopControl] = PresenceField.displayOrder.map { DevelopControl.presence($0) }
    public static let mixerRows: [DevelopControl] = MixerField.allCases.flatMap { field in
        HueBand.allCases.map { DevelopControl.mixer(field, $0) }
    }
    /// The S11 rows: the four region values of the parametric curve in panel order.
    public static let parametricRows: [DevelopControl] = ParametricField.regions.map { DevelopControl.parametric($0) }
}

/// The modes of the Targeted Adjustment Tool (S10–S15 operator sheets 1.5 and 2.3; keys ⌥⇧⌘H /
/// S / L / G for the color mixer and, since S11, ⌥⇧⌘T for the tone curve; exit ⌥⇧⌘N or Escape).
public enum TargetedMode: String, Sendable, Hashable, CaseIterable {
    case hue
    case saturation
    case luminance
    case grayMix
    /// S11: a drag moves a knot of the master point curve (``TargetedCurveTracker``).
    case toneCurve

    /// The four color mixer modes.
    public static let mixerModes: [TargetedMode] = [.hue, .saturation, .luminance, .grayMix]

    /// The mixer field a drag changes; nil for the tone curve mode.
    public var field: MixerField? {
        switch self {
        case .hue: .hue
        case .saturation: .saturation
        case .luminance: .luminance
        case .grayMix: .gray
        case .toneCurve: nil
        }
    }

    /// The graph stage whose input the tool samples at mouse-down.
    public var stage: GraphSlot { self == .toneCurve ? .toneCurve : .colorMixer }

    public init(field: MixerField) {
        switch field {
        case .hue: self = .hue
        case .saturation: self = .saturation
        case .luminance: self = .luminance
        case .gray: self = .grayMix
        }
    }

    /// The treatment in which the mode changes pixels. A mixer mode of the other treatment is
    /// not offered: its values would be stored but inert. Nil for the tone curve mode, which
    /// works in both treatments.
    public var treatment: MixerMode? { field?.mode }

    /// "Targeted Hue", "Targeted Saturation", "Targeted Luminance", "Targeted B&W Mix", "Targeted Tone Curve".
    public var label: String { "Targeted \(field?.label ?? "Tone Curve")" }

    /// The title of the mode's item in View ▸ Target Adjustment.
    public var menuTitle: String {
        switch self {
        case .hue, .saturation, .luminance: field?.label ?? ""
        case .grayMix: "Black & White Mix"
        case .toneCurve: "Tone Curve"
        }
    }

    /// The token of the mode in ledgers: "targeted.hue", "targeted.sat", "targeted.lum",
    /// "targeted.gray", "targeted.curve".
    public var controlID: String { "targeted.\(field?.token ?? "curve")" }

    /// The key of `⌥⇧⌘<key>` (Lightroom recall; to be verified).
    public var key: String {
        switch self {
        case .hue: "h"
        case .saturation: "s"
        case .luminance: "l"
        case .grayMix: "g"
        case .toneCurve: "t"
        }
    }
}

/// The Targeted Adjustment Tool's state machine for the color mixer (operator sheet 1.5), pure
/// and main-actor-free so it is tested without a window:
///
/// - **Mode**: off, or one of ``TargetedMode``. Entering or leaving a mode is display state
///   (never an edit, never Saving…). A plain click without a drag does nothing.
/// - **Sample** (mouse-down): the 5×5 mean of the color mixer's **input** at the point, as
///   Oklab hue, chroma and band weights (the render service's ``StageSample``). Chroma below
///   0.02 is a neutral area: no gesture ("Neutral area — no color to adjust").
/// - **Drag**: `Δv = round(−Δy / 2)` slider units for Δy in points (up increases); Shift is one
///   tenth. A modifier change mid-drag rebases nothing visible, because the delta accumulates
///   per event at the speed that is current for that event.
/// - **Update**: every band with weight > 0 at the sampled hue gets
///   `clamp(round(start + Δv · w / max w), −100, 100)`: the dominant band moves 1:1, its
///   neighbor proportionally.
/// - **History**: one gesture, one revision, labeled after the dominant band ("Targeted: Orange
///   Saturation"); a drag that ends on its starting values makes none; Escape restores them.
public struct TargetedAdjustmentTracker: Sendable, Hashable {
    /// Below this sampled chroma the area is neutral and the tool does nothing.
    public static let minimumChroma = 0.02
    /// Points of vertical drag per slider unit (tune).
    public static let pointsPerUnit = 2.0
    /// The Shift (fine) factor (document 28).
    public static let fineFactor = 0.1
    public static let neutralNotice = "Neutral area — no color to adjust"

    public struct Drag: Sendable, Hashable {
        public let gestureID: GestureID
        public let variantID: VariantID
        public let baseHeadRevisionID: RevisionID
        public let mode: TargetedMode
        /// The mixer field the drag changes (the mode's).
        public let field: MixerField
        /// The sampled Oklab hue (degrees) and chroma of the mixer input.
        public let hue: Double
        public let chroma: Double
        /// The eight band weights at the sampled hue.
        public let weights: [Double]
        public let dominant: HueBand
        /// The field's eight values at mouse-down.
        public let start: [Int]
        /// Slider units accumulated so far (before rounding).
        public fileprivate(set) var accumulated: Double
        /// The field's eight values now.
        public fileprivate(set) var current: [Int]
        public fileprivate(set) var updates: Int

        /// The change the drag stands for now; nil while every value equals its start.
        public var change: TargetedMixerChange? {
            let moved = HueBand.allCases.filter { current[$0.rawValue] != start[$0.rawValue] }
            guard !moved.isEmpty else { return nil }
            return TargetedMixerChange(field: field, dominant: dominant,
                                       values: moved.map { MixerBandValue(band: $0, value: current[$0.rawValue]) })
        }

        /// `round(accumulated)`.
        public var deltaUnits: Int { Int(accumulated.rounded(.toNearestOrAwayFromZero)) }
    }

    public enum BeginOutcome: Sendable, Hashable {
        /// A drag began.
        case began(Drag)
        /// The sampled area is neutral (chroma < 0.02): nothing begins.
        case neutral
        /// No mode is active, or the sample is unusable.
        case ignored
    }

    public private(set) var mode: TargetedMode?
    public private(set) var drag: Drag?

    public init() {}

    /// Enters a mode (ending nothing: the caller ends a live drag first).
    public mutating func enter(_ mode: TargetedMode) {
        self.mode = mode
    }

    /// Leaves the tool. A live drag is abandoned; its starting values are returned so the
    /// caller restores them.
    @discardableResult
    public mutating func exit() -> (mode: TargetedMode, field: MixerField, start: [Int])? {
        let cancelled = cancel()
        mode = nil
        return cancelled
    }

    /// The band with the largest weight (the lower band on a tie).
    public static func dominantBand(weights: [Double]) -> HueBand {
        var best = 0
        for index in weights.indices where weights[index] > weights[best] { best = index }
        return HueBand(rawValue: best) ?? .red
    }

    /// The values a drag of `delta` slider units sets (operator sheet 1.5 "Update").
    public static func values(start: [Int], weights: [Double], delta: Int) -> [Int] {
        guard start.count == HueBand.count, weights.count == HueBand.count, let top = weights.max(), top > 0 else { return start }
        var result = start
        for index in weights.indices where weights[index] > 0 {
            let moved = (Double(start[index]) + Double(delta) * weights[index] / top).rounded(.toNearestOrAwayFromZero)
            result[index] = ColorMixerValues.clamp(Int(moved))
        }
        return result
    }

    /// The slider units of a vertical pointer movement of `points` (positive = down).
    public static func units(forPoints points: Double, fine: Bool) -> Double {
        -points / pointsPerUnit * (fine ? fineFactor : 1)
    }

    /// Mouse-down with the sample of the mixer's input and the field's current values.
    public mutating func begin(
        sample: StageSample, values: ColorMixerValues, variantID: VariantID, baseHeadRevisionID: RevisionID
    ) -> BeginOutcome {
        // The tone curve mode has its own tracker (``TargetedCurveTracker``).
        guard let mode, let field = mode.field, drag == nil, sample.bandWeights.count == HueBand.count, sample.chroma.isFinite,
              sample.hue.isFinite
        else {
            return .ignored
        }
        guard sample.chroma >= Self.minimumChroma else { return .neutral }
        let start = values[field]
        let began = Drag(
            gestureID: GestureID(), variantID: variantID, baseHeadRevisionID: baseHeadRevisionID, mode: mode, field: field, hue: sample.hue,
            chroma: sample.chroma, weights: sample.bandWeights, dominant: Self.dominantBand(weights: sample.bandWeights), start: start,
            accumulated: 0, current: start, updates: 0
        )
        drag = began
        return .began(began)
    }

    /// The pointer moved by `points` vertically since the last event (positive = down). Returns
    /// the field's new values when they changed.
    public mutating func move(byPoints points: Double, fine: Bool) -> [Int]? {
        guard var live = drag else { return nil }
        live.accumulated += Self.units(forPoints: points, fine: fine)
        let next = Self.values(start: live.start, weights: live.weights, delta: live.deltaUnits)
        let changed = next != live.current
        live.current = next
        if changed { live.updates += 1 }
        drag = live
        return changed ? next : nil
    }

    /// Mouse-up: the drag's change (nil when it ended on its starting values) and its identity.
    public mutating func end() -> (drag: Drag, change: TargetedMixerChange?)? {
        guard let live = drag else { return nil }
        drag = nil
        return (live, live.change)
    }

    /// Escape during a drag: the drag is abandoned; the field's starting values are returned.
    @discardableResult
    public mutating func cancel() -> (mode: TargetedMode, field: MixerField, start: [Int])? {
        guard let live = drag else { return nil }
        drag = nil
        return (live.mode, live.field, live.start)
    }
}

/// The axis a targeted tone-curve drag reads and the curve on which it places a knot (ADR-140 packet P4): the
/// tone curve operation's own version decides it, so a version-2 operation is read on version 2's axis.
/// - ``version1``: TR-C of the working (Rec.2020) luminance; a knot is inserted on the shape-preserving Hermite
///   curve (``PointCurve``). Unchanged since S11.
/// - ``version2``: V5-PC's axis (``CurveV2Domain/encodedLuminance(rgb:)``: ProPhoto clipped to [0, 1], ROMM
///   luminance, sRGB-encoded); a knot is inserted on the natural cubic spline (``NaturalPointCurve``), the curve
///   version 2 renders, so inserting it alone changes no pixel by more than the knot's rounding to an integer.
public enum TargetedCurveAxis: Sendable, Hashable {
    case version1
    case version2

    /// The axis of a tone curve operation recorded at `curveVersion` (version 2 and later read version 2's axis).
    public init(curveVersion: Int) {
        self = curveVersion >= 2 ? .version2 : .version1
    }

    /// The axis of the tone curve operation `curve` (its recorded version).
    public init(_ curve: ToneCurveValues) {
        self.init(curveVersion: curve.version)
    }

    /// `"v1"` or `"v2"`, for ledgers.
    public var token: String { self == .version2 ? "v2" : "v1" }
}

/// The Targeted Adjustment Tool's state machine for the tone curve mode (S11; operator sheet 2.3;
/// ADR-053 item 4: the tool moves point-curve points), pure and main-actor-free like the mixer's:
///
/// - **Sample** (mouse-down): the 5×5 mean of the tone curve's **input** at the point (the render
///   service's ``StageSample``). `x_s = clamp(E(Y_s), 0, 1)` with `Y` the working luminance
///   (0.2627 R + 0.6780 G + 0.0593 B) and `E` TR-C; `xi = round(255 · x_s)`.
/// - **Target**: the knot of the **master** curve nearest `xi` when it lies within
///   ``nearestKnotDistance``; else a knot inserted at `(xi, round(255 · f(x_s)))`, on the curve,
///   as part of the same gesture; with 64 knots already, the nearest knot whatever its distance.
/// - **Drag**: `y = clamp(y₀ + Δv, 0, 255)`, `Δv = round(−Δy / 2)` for Δy in points (up raises);
///   Shift is one tenth. x never changes.
/// - **Axis** (ADR-140): for a version-2 operation the sample is read on ``TargetedCurveAxis/version2`` and a
///   knot is inserted on the natural spline; version 1 is unchanged (the default).
/// - **History**: one gesture, one revision ("Tone Curve (targeted)"). A drag that ends on its
///   starting y makes none and leaves the curve as it was (an inserted knot is dropped); Escape
///   does the same. A plain click does nothing.
public struct TargetedCurveTracker: Sendable, Hashable {
    /// A knot within this many units of the sampled tone is moved; farther away, one is inserted.
    public static let nearestKnotDistance = 6

    public struct Drag: Sendable, Hashable {
        public let gestureID: GestureID
        public let variantID: VariantID
        public let baseHeadRevisionID: RevisionID
        /// The sampled tone in the curve's encoded domain, `x_s`, and `xi = round(255 · x_s)`.
        public let sampleX: Double
        public let targetX: Int
        /// The master curve before the gesture.
        public let original: [CurveKnot]
        /// The master curve at mouse-down: `original`, plus the inserted knot when one was inserted.
        public let start: [CurveKnot]
        /// The knot the drag moves (an index into `start` and `current`).
        public let index: Int
        public let inserted: Bool
        /// The axis the sample was read on (the operation's version at mouse-down).
        public let axis: TargetedCurveAxis
        /// Slider units accumulated so far (before rounding).
        public fileprivate(set) var accumulated: Double
        public fileprivate(set) var current: [CurveKnot]
        public fileprivate(set) var updates: Int

        /// `round(accumulated)`.
        public var deltaUnits: Int { Int(accumulated.rounded(.toNearestOrAwayFromZero)) }

        /// True once the knot's y differs from its y at mouse-down.
        public var hasMoved: Bool { current[index].y != start[index].y }

        /// The master curve the drag stands for now: `current` once the knot has moved, else the
        /// curve as it was before the gesture.
        public var knots: [CurveKnot] { hasMoved ? current : original }
    }

    public enum BeginOutcome: Sendable, Hashable {
        case began(Drag)
        /// The sample is unusable.
        case ignored
    }

    public private(set) var drag: Drag?

    public init() {}

    /// `x_s`: the encoded luminance of a sample of the tone curve's input, clamped to [0, 1].
    public static func encodedLuminance(rgb: [Double], axis: TargetedCurveAxis = .version1) -> Double? {
        if axis == .version2 { return CurveV2Domain.encodedLuminance(rgb: rgb) }
        guard rgb.count == 3, rgb.allSatisfy(\.isFinite) else { return nil }
        let weights = TransferTRC.luminanceWeights
        let luminance = weights.red * rgb[0] + weights.green * rgb[1] + weights.blue * rgb[2]
        return min(max(TransferTRC.encode(luminance), 0), 1)
    }

    /// The knot a drag at encoded tone `sampleX` moves: the curve at mouse-down, the knot's
    /// index and whether it was inserted. Nil when the list is not a point curve.
    public static func target(
        sampleX: Double, in knots: [CurveKnot], axis: TargetedCurveAxis = .version1
    ) -> (knots: [CurveKnot], index: Int, inserted: Bool)? {
        guard let curve = PointCurve(knots), let natural = NaturalPointCurve(knots) else { return nil }
        let x = Int((sampleX * Double(CurveKnot.maximum)).rounded(.toNearestOrAwayFromZero))
        // The nearest knot (the lower one on a tie).
        var nearest = 0
        for index in knots.indices where abs(knots[index].x - x) < abs(knots[nearest].x - x) { nearest = index }
        if abs(knots[nearest].x - x) <= nearestKnotDistance || knots.count >= ToneCurveValues.maximumKnots {
            return (knots, nearest, false)
        }
        // The knot goes on the curve the operation renders: version 1's Hermite on [0, 1], version 2's natural
        // spline on the 0…255 axis.
        let onCurve = axis == .version2 ? natural(sampleX * Double(CurveKnot.maximum)) : curve(sampleX) * Double(CurveKnot.maximum)
        let y = Int(onCurve.rounded(.toNearestOrAwayFromZero))
        guard let inserted = CurveEditing.inserting(CurveKnot(x: x, y: y), into: knots) else { return (knots, nearest, false) }
        return (inserted.knots, inserted.index, true)
    }

    /// Mouse-down with the sample of the tone curve's input, the master curve's knots and the axis of the
    /// operation's version (``TargetedCurveAxis/init(curveVersion:)``; version 1 when omitted).
    public mutating func begin(
        sample: StageSample, master: [CurveKnot], axis: TargetedCurveAxis = .version1, variantID: VariantID,
        baseHeadRevisionID: RevisionID
    ) -> BeginOutcome {
        guard drag == nil, let sampleX = Self.encodedLuminance(rgb: sample.rgb, axis: axis),
              let target = Self.target(sampleX: sampleX, in: master, axis: axis)
        else { return .ignored }
        let began = Drag(
            gestureID: GestureID(), variantID: variantID, baseHeadRevisionID: baseHeadRevisionID, sampleX: sampleX,
            targetX: target.knots[target.index].x, original: master, start: target.knots, index: target.index, inserted: target.inserted,
            axis: axis, accumulated: 0, current: target.knots, updates: 0
        )
        drag = began
        return .began(began)
    }

    /// The pointer moved by `points` vertically since the last event (positive = down). Returns
    /// the master curve's new knots when they changed.
    public mutating func move(byPoints points: Double, fine: Bool) -> [CurveKnot]? {
        guard var live = drag else { return nil }
        let before = live.knots
        live.accumulated += TargetedAdjustmentTracker.units(forPoints: points, fine: fine)
        var next = live.start
        next[live.index] = CurveKnot(x: live.start[live.index].x, y: live.start[live.index].y + live.deltaUnits)
        live.current = next
        let after = live.knots
        if after != before { live.updates += 1 }
        drag = live
        return after != before ? after : nil
    }

    /// Mouse-up: the drag and the knots it sets (nil when the knot ended on its starting y).
    public mutating func end() -> (drag: Drag, knots: [CurveKnot]?)? {
        guard let live = drag else { return nil }
        drag = nil
        return (live, live.hasMoved ? live.current : nil)
    }

    /// Escape during a drag: the drag is abandoned; the master curve before the gesture is returned.
    @discardableResult
    public mutating func cancel() -> [CurveKnot]? {
        guard let live = drag else { return nil }
        drag = nil
        return live.original
    }
}
