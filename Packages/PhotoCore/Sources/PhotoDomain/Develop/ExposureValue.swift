import Foundation

/// The OP-EXPOSURE-1 parameter (document 29): EV in [−5, +5], default 0, quantized to
/// 0.01 EV so the recipe bytes are deterministic (S04 brief section 4.2).
///
/// The value is held as an integer number of hundredths. `linearScale` is `exp2(EV)`
/// computed once on the CPU in Double and rounded once to Float; the GPU then performs a
/// single float multiply per color channel (D4-3). There is no clamp: negative and
/// above-one working values keep their sign and headroom.
public struct ExposureValue: Sendable, Hashable, Comparable, CustomStringConvertible {
    public static let operationID = "exposure"
    public static let algorithmVersion = 1
    public static let minimumHundredths = -500
    public static let maximumHundredths = 500
    /// Ordinary keyboard step, 0.1 EV (document 29; ADR-039).
    public static let keyboardStepHundredths = 10
    /// Fine step, 0.01 EV (Shift+arrow; ADR-039).
    public static let fineStepHundredths = 1
    public static let zero = ExposureValue(unchecked: 0)

    /// EV × 100.
    public let hundredths: Int

    private init(unchecked hundredths: Int) {
        self.hundredths = hundredths
    }

    /// An exact number of hundredths within ±500; anything else is `invalidInput`.
    public init(hundredths: Int) throws(PhotoError) {
        guard (Self.minimumHundredths...Self.maximumHundredths).contains(hundredths) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "exposure \(hundredths)/100 EV is outside -5...+5")
        }
        self.hundredths = hundredths
    }

    /// Validation before any graph execution (documents 26/29): NaN, ±∞ and |EV| > 5 are
    /// rejected with `invalidInput`; a valid value is rounded to the nearest 0.01 EV.
    public init(validating ev: Double) throws(PhotoError) {
        guard ev.isFinite else {
            throw PhotoError(.invalidInput, safeDiagnostic: "exposure is not a finite number")
        }
        guard abs(ev) <= 5 else {
            throw PhotoError(.invalidInput, safeDiagnostic: "exposure is outside -5...+5 EV")
        }
        try self.init(hundredths: Int((ev * 100).rounded(.toNearestOrAwayFromZero)))
    }

    /// The UI's clamping constructor: a finite value is clamped to ±5 EV and quantized;
    /// a non-finite value has no exposure (nil).
    public static func clamped(_ ev: Double) -> ExposureValue? {
        guard ev.isFinite else { return nil }
        let bounded = min(max(ev, -5), 5)
        return ExposureValue(unchecked: Int((bounded * 100).rounded(.toNearestOrAwayFromZero)))
    }

    /// Clamped arithmetic in hundredths (keyboard steps, drags).
    public func adding(hundredths delta: Int) -> ExposureValue {
        ExposureValue(unchecked: min(max(hundredths &+ delta, Self.minimumHundredths), Self.maximumHundredths))
    }

    public static func clamping(hundredths: Int) -> ExposureValue {
        ExposureValue(unchecked: min(max(hundredths, minimumHundredths), maximumHundredths))
    }

    public var ev: Double { Double(hundredths) / 100 }
    /// Zero is identity: the exposure node is removed from the graph (document 29).
    public var isIdentity: Bool { hundredths == 0 }
    /// `exp2(EV)` in Double, rounded once to Float.
    public var linearScale: Float { Float(exp2(ev)) }

    /// "+0.37", "0.00", "-1.50" (ASCII sign; monospaced digits in the UI).
    public var displayText: String {
        let magnitude = abs(hundredths)
        let fraction = magnitude % 100
        let body = "\(magnitude / 100).\(fraction < 10 ? "0" : "")\(fraction)"
        if hundredths > 0 { return "+" + body }
        if hundredths < 0 { return "-" + body }
        return body
    }

    /// "+0.37 EV" (VoiceOver value; the canvas and ledgers use the same text).
    public var accessibilityText: String { displayText + " EV" }
    public var description: String { accessibilityText }

    /// Parses typed text: optional sign (`+`, `-` or `−`), digits, optional `.` with one or
    /// two digits, optional trailing "EV". Out-of-range values clamp to ±5; anything else
    /// is nil (the field restores the previous value).
    public static func parse(_ text: String) -> ExposureValue? {
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.lowercased().hasSuffix("ev") {
            body = String(body.dropLast(2)).trimmingCharacters(in: .whitespaces)
        }
        body = body.replacingOccurrences(of: "\u{2212}", with: "-")
        var negative = false
        if let first = body.first, first == "+" || first == "-" {
            negative = first == "-"
            body.removeFirst()
        }
        let parts = body.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard let integerPart = parts.first, parts.count <= 2 else { return nil }
        let fractionPart = parts.count == 2 ? parts[1] : ""
        let digits = CharacterSet(charactersIn: "0123456789")
        guard !(integerPart.isEmpty && fractionPart.isEmpty), integerPart.count <= 3,
              integerPart.unicodeScalars.allSatisfy(digits.contains),
              fractionPart.count <= 2, fractionPart.unicodeScalars.allSatisfy(digits.contains),
              !(parts.count == 2 && fractionPart.isEmpty)
        else { return nil }
        let whole = Int(integerPart) ?? 0
        var fraction = Int(fractionPart) ?? 0
        if fractionPart.count == 1 { fraction *= 10 }
        let magnitude = whole * 100 + fraction
        return clamping(hundredths: negative ? -magnitude : magnitude)
    }

    public static func < (lhs: ExposureValue, rhs: ExposureValue) -> Bool { lhs.hundredths < rhs.hundredths }
}
