import Foundation

/// The operators of the export output stage (S21b; S21 brief section 3, document 29 OP-OUTPUT-1).
/// The stage runs in linear light after the single processing graph and before the destination
/// transform and the encoder: resize, then output sharpening (then, with S21c, the watermark).
/// It never runs in Develop or in any preview.
public enum OutputOperators {
    /// Separable Lanczos-3 in linear light, horizontal pass then vertical pass.
    public static let resize = "OP-RESIZE-1"
    /// The anti-ringing variant chosen by experiment E-RS1 (2026-10-02, predeclared rule): after
    /// each pass every sample is raised to the minimum of its main-lobe source taps, so a dark
    /// halo can never go below its surroundings. The bright side is not clamped.
    public static let resizeAntiRinging = "V1"
    /// Unsharp mask on a perceptual luminance at output resolution (constants v1, E-OS1).
    public static let sharpen = "OP-OUTPUT-SHARPEN-1"
    /// S21c: the text or image mark, composited over the sharpened output in linear working RGB
    /// before the destination transform (C21-9).
    public static let watermark = "OP-WATERMARK-1"

    /// "OP-RESIZE-1/V1" (recorded in each item's provenance).
    public static var resizeIdentity: String { "\(resize)/\(resizeAntiRinging)" }
}

/// The limits of the output stage in this build.
public enum ExportResizeLimits {
    /// A side of the output (the float output surface is one Metal texture).
    public static let maximumSide = ExportLimits.maximumDimension
    /// Megapixel targets (1 MP = 1,000,000 px, ADR-052 item 4): up to the largest output one side
    /// limit allows, ⌊16,384² / 10⁶⌋ = 268 MP (a target a photo's aspect cannot reach within
    /// 16,384 px a side is refused per photo as `sideOverLimit`).
    ///
    /// ADR-115 area review D-3 (2026-11-02): the output has **no megapixel limit** of its own any
    /// more. S21b's 62 MP output cap predated ADR-102 (exports of any size): it refused, for
    /// example, a 102 MP medium-format file downsized to 90.8 MP although the same file exported at
    /// its own size, and although the item's estimate (which counts the stage's surfaces of the
    /// output size) fitted the budget. The output is now bounded only by 16,384 px a side (one
    /// Metal texture per stage surface), 4× enlargement, and the item's estimate at admission.
    public static let maximumMegapixels = ExportLimits.maximumDimension * ExportLimits.maximumDimension / 1_000_000
    /// Enlarging is offered up to 4× linear.
    public static let maximumEnlargement = 4
    /// Percent targets (4× linear).
    public static let maximumPercent = 400
    /// Values keep at most this many fraction digits, so every size is exact integer arithmetic.
    public static let fractionDigits = 4
    static let valueScale = 10_000
    public static let ppiRange = 1...9600
}

/// Why a photo cannot be exported at the requested size. Never silently reduced.
public enum ResizeRefusal: Error, Sendable, Hashable {
    case enlargementOverLimit
    case sideOverLimit
    case invalidSettings
    /// ADR-128 item 1 (Beta 1 stopgap): ImageIO writes AVIF as a 512 × 512 4:2:0 grid, and MIAF
    /// §7.3.11.4.2 requires that grid's output width and height to be even; other readers (libavif)
    /// refuse a file with an odd edge. Such an AVIF output is refused, never resized or padded.
    /// HEIC is not affected (ADR-128 item 3).
    case avifOddEdge

    public var message: String {
        switch self {
        case .enlargementOverLimit: "Enlarging more than \(ExportResizeLimits.maximumEnlargement)× is not offered"
        case .sideOverLimit: "The result would be wider or taller than 16,384 px, the limit of this build"
        case .invalidSettings: "The size settings are not valid"
        case .avifOddEdge: Self.avifOddEdgeReason
        }
    }

    /// ADR-128's stated reason, word for word.
    public static let avifOddEdgeReason = "AVIF needs even width and height; choose a size with even edges or another format"
}

extension ExportFormat {
    /// ADR-128: why an output of this final pixel size (after crop, orientation and resize) cannot
    /// be written in this format, or nil. Only AVIF refuses an odd edge; HEIC and every other
    /// format accept any size.
    public func outputSizeRefusal(_ size: OutputPixelSize) -> ResizeRefusal? {
        switch self {
        case .avif where !size.width.isMultiple(of: 2) || !size.height.isMultiple(of: 2): .avifOddEdge
        default: nil
        }
    }
}

/// The pixel size of an output.
public struct OutputPixelSize: Sendable, Hashable, CustomStringConvertible {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    public var pixels: Int { width * height }
    public var description: String { "\(width)x\(height)" }
}

extension ExportResizeMode {
    public var title: String {
        switch self {
        case .none: "Original size"
        case .longEdge: "Long edge"
        case .shortEdge: "Short edge"
        case .widthHeight: "Width & height"
        case .dimensions: "Dimensions"
        case .megapixels: "Megapixels"
        case .percent: "Percentage"
        }
    }

    /// The mode takes a second value (`b`).
    public var hasSecondValue: Bool { self == .widthHeight || self == .dimensions }
    /// The values are lengths, so px, inches and centimetres apply.
    public var hasUnit: Bool { self == .longEdge || self == .shortEdge || self == .widthHeight || self == .dimensions }

    /// What the panel starts a mode with.
    public var defaultValues: (a: Decimal?, b: Decimal?) {
        switch self {
        case .none: (nil, nil)
        case .longEdge: (2048, nil)
        case .shortEdge: (1080, nil)
        case .widthHeight: (1920, 1080)
        case .dimensions: (3000, 2000)
        case .megapixels: (8, nil)
        case .percent: (50, nil)
        }
    }
}

extension ExportResizeUnit {
    public var title: String {
        switch self {
        case .px: "pixels"
        case .in: "inches"
        case .cm: "centimetres"
        }
    }

    public var symbol: String { rawValue }
}

extension ExportResizeSettings {
    // MARK: Exact arithmetic

    /// `value × 10,000` as a whole number, or nil when the value is not positive, has more than
    /// four fraction digits or is absurdly large. A difference below 10⁻⁶ of a step is taken as
    /// the whole number: a value that went through a binary floating-point JSON reader (33.3333 →
    /// 33.33330000000000004) is still the value that was written.
    static func scaled(_ value: Decimal?) -> Int? {
        guard let value, value > 0, value <= 1_000_000 else { return nil }
        var product = value * Decimal(ExportResizeLimits.valueScale)
        var rounded = Decimal()
        NSDecimalRound(&rounded, &product, 0, .plain)
        let difference = rounded > product ? rounded - product : product - rounded
        guard difference <= Decimal(sign: .plus, exponent: -6, significand: 1), rounded > 0 else { return nil }
        return NSDecimalNumber(decimal: rounded).intValue
    }

    /// A decoded value as the four-decimal value that was written (a JSON reader that goes through
    /// binary floating point returns 33.33330000000000004 for 33.3333); anything else is kept as it is
    /// and judged by ``validationProblem()``. Stored settings therefore encode back to their own bytes.
    public static func snapped(_ value: Decimal) -> Decimal {
        guard let whole = scaled(value) else { return value }
        return Decimal(whole) / Decimal(ExportResizeLimits.valueScale)
    }

    /// ⌊numerator/denominator + ½⌋ for non-negative integers.
    static func roundHalfUp(_ numerator: Int, _ denominator: Int) -> Int {
        (2 * numerator + denominator) / (2 * denominator)
    }

    /// ⌊√value⌋.
    static func integerSquareRoot(_ value: Int) -> Int {
        guard value > 0 else { return 0 }
        var root = Int(Double(value).squareRoot())
        while root * root > value { root -= 1 }
        while (root + 1) * (root + 1) <= value { root += 1 }
        return root
    }

    /// A length in this unit as whole pixels at `ppi`, rounded half up, at least 1 (1 in = `ppi`
    /// px; 1 cm = `ppi`/2.54 px).
    func pixels(_ value: Decimal?) -> Int? {
        guard let scaledValue = Self.scaled(value) else { return nil }
        let scale = ExportResizeLimits.valueScale
        let pixels: Int
        switch unit {
        case .px: pixels = Self.roundHalfUp(scaledValue, scale)
        case .in: pixels = Self.roundHalfUp(scaledValue * ppi, scale)
        case .cm: pixels = Self.roundHalfUp(scaledValue * ppi * 100, 254 * scale)
        }
        return max(1, pixels)
    }

    // MARK: Validation

    /// The first problem of these settings as (field, reason), or nil. Sizes that depend on a
    /// photo (an enlargement over 4×, a side over 16,384 px) are judged per photo by
    /// ``outputSize(sourceWidth:sourceHeight:)``.
    public func validationProblem() -> (field: String, reason: String)? {
        guard ExportResizeLimits.ppiRange.contains(ppi) else { return ("ppi", "must be 1…9600") }
        switch mode {
        case .none:
            if a != nil || b != nil { return ("a", "original size takes no value") }
            return nil
        case .longEdge, .shortEdge, .widthHeight, .dimensions:
            guard let first = pixels(a) else { return ("a", "needs a size above 0 with at most 4 decimals") }
            guard first <= ExportResizeLimits.maximumSide else { return ("a", "is over 16,384 px") }
            if mode.hasSecondValue {
                guard let second = pixels(b) else { return ("b", "needs a size above 0 with at most 4 decimals") }
                guard second <= ExportResizeLimits.maximumSide else { return ("b", "is over 16,384 px") }
            } else if b != nil {
                return ("b", "\(mode.title) takes one value")
            }
            return nil
        case .megapixels:
            guard unit == .px else { return ("unit", "megapixels have no unit") }
            guard b == nil else { return ("b", "megapixels take one value") }
            guard let value = Self.scaled(a), value <= ExportResizeLimits.maximumMegapixels * ExportResizeLimits.valueScale else {
                return ("a", "needs 0.0001…\(ExportResizeLimits.maximumMegapixels) megapixels")
            }
            return nil
        case .percent:
            guard unit == .px else { return ("unit", "a percentage has no unit") }
            guard b == nil else { return ("b", "a percentage takes one value") }
            guard let value = Self.scaled(a), value <= ExportResizeLimits.maximumPercent * ExportResizeLimits.valueScale else {
                return ("a", "needs 0.0001…400 percent")
            }
            return nil
        }
    }

    /// The same settings with the fields a mode does not use reset (the panel's values), so equal
    /// choices always hash equally: no values at original size, one value where a mode takes one,
    /// pixels where a mode has no unit.
    public func normalized() -> ExportResizeSettings {
        ExportResizeSettings(
            mode: mode, a: mode == .none ? nil : a, b: mode.hasSecondValue ? b : nil, unit: mode.hasUnit ? unit : .px,
            dontEnlarge: dontEnlarge, ppi: ppi
        )
    }

    // MARK: Target size (S21 brief 3.2)

    /// The output size of a `sourceWidth` × `sourceHeight` photo (oriented, after crop), in exact
    /// integer arithmetic:
    ///
    /// - long edge L: s = L / long; short edge S: s = S / short;
    /// - width & height (fit inside W × H): s = min(W / w, H / h);
    /// - dimensions (orientation-free): s = min(max(A, B) / long, min(A, B) / short);
    /// - megapixels M: s = √(M · 10⁶ / (w · h)); percentage p: s = p / 100.
    ///
    /// With Don't enlarge, s ≥ 1 leaves the photo at its own size. Otherwise the constrained side
    /// is exact and the other is ⌊d · s + ½⌋, at least 1 and never above its bound; megapixels
    /// floor both sides, so w · h ≤ M · 10⁶; a percentage rounds both. Enlarging beyond 4× or a
    /// side over 16,384 px is refused, never reduced (ADR-115 D-3: no output megapixel limit).
    public func outputSize(sourceWidth: Int, sourceHeight: Int) -> Result<OutputPixelSize, ResizeRefusal> {
        let source = OutputPixelSize(width: sourceWidth, height: sourceHeight)
        guard sourceWidth > 0, sourceHeight > 0 else { return .failure(.invalidSettings) }
        if mode == .none { return .success(source) }
        guard validationProblem() == nil else { return .failure(.invalidSettings) }
        let landscape = sourceWidth >= sourceHeight
        let long = max(sourceWidth, sourceHeight), short = min(sourceWidth, sourceHeight)
        let limit = ExportResizeLimits.maximumEnlargement
        func oriented(long: Int, short: Int) -> OutputPixelSize {
            landscape ? OutputPixelSize(width: long, height: short) : OutputPixelSize(width: short, height: long)
        }
        func bounded(_ value: Int, _ upper: Int? = nil) -> Int {
            let lower = max(1, value)
            return upper.map { min(lower, $0) } ?? lower
        }
        let result: OutputPixelSize
        switch mode {
        case .none:
            return .success(source)
        case .longEdge:
            guard let bound = pixels(a) else { return .failure(.invalidSettings) }
            if bound >= long, dontEnlarge { return .success(source) }
            guard bound <= limit * long else { return .failure(.enlargementOverLimit) }
            result = oriented(long: bound, short: bounded(Self.roundHalfUp(short * bound, long), bound))
        case .shortEdge:
            guard let bound = pixels(a) else { return .failure(.invalidSettings) }
            if bound >= short, dontEnlarge { return .success(source) }
            guard bound <= limit * short else { return .failure(.enlargementOverLimit) }
            result = oriented(long: bounded(Self.roundHalfUp(long * bound, short)), short: bound)
        case .widthHeight:
            guard let boxWidth = pixels(a), let boxHeight = pixels(b) else { return .failure(.invalidSettings) }
            if boxWidth * sourceHeight <= boxHeight * sourceWidth {
                // The width constrains: s = W / w.
                if boxWidth >= sourceWidth, dontEnlarge { return .success(source) }
                guard boxWidth <= limit * sourceWidth else { return .failure(.enlargementOverLimit) }
                result = OutputPixelSize(width: boxWidth, height: bounded(Self.roundHalfUp(sourceHeight * boxWidth, sourceWidth), boxHeight))
            } else {
                if boxHeight >= sourceHeight, dontEnlarge { return .success(source) }
                guard boxHeight <= limit * sourceHeight else { return .failure(.enlargementOverLimit) }
                result = OutputPixelSize(width: bounded(Self.roundHalfUp(sourceWidth * boxHeight, sourceHeight), boxWidth), height: boxHeight)
            }
        case .dimensions:
            guard let first = pixels(a), let second = pixels(b) else { return .failure(.invalidSettings) }
            let boxLong = max(first, second), boxShort = min(first, second)
            if boxLong * short <= boxShort * long {
                if boxLong >= long, dontEnlarge { return .success(source) }
                guard boxLong <= limit * long else { return .failure(.enlargementOverLimit) }
                result = oriented(long: boxLong, short: bounded(Self.roundHalfUp(short * boxLong, long), boxShort))
            } else {
                if boxShort >= short, dontEnlarge { return .success(source) }
                guard boxShort <= limit * short else { return .failure(.enlargementOverLimit) }
                result = oriented(long: bounded(Self.roundHalfUp(long * boxShort, short), boxLong), short: boxShort)
            }
        case .megapixels:
            guard let scaledValue = Self.scaled(a) else { return .failure(.invalidSettings) }
            // M · 10⁶ px = (M · 10⁴) · 100.
            let target = scaledValue * 100
            let pixels = sourceWidth * sourceHeight
            if target >= pixels, dontEnlarge { return .success(source) }
            guard target <= limit * limit * pixels else { return .failure(.enlargementOverLimit) }
            result = OutputPixelSize(
                width: bounded(Self.integerSquareRoot(target * sourceWidth / sourceHeight)),
                height: bounded(Self.integerSquareRoot(target * sourceHeight / sourceWidth))
            )
        case .percent:
            guard let scaledValue = Self.scaled(a) else { return .failure(.invalidSettings) }
            let whole = 100 * ExportResizeLimits.valueScale
            if scaledValue >= whole, dontEnlarge { return .success(source) }
            guard scaledValue <= limit * whole else { return .failure(.enlargementOverLimit) }
            result = OutputPixelSize(
                width: bounded(Self.roundHalfUp(sourceWidth * scaledValue, whole)),
                height: bounded(Self.roundHalfUp(sourceHeight * scaledValue, whole))
            )
        }
        guard result.width <= ExportResizeLimits.maximumSide, result.height <= ExportResizeLimits.maximumSide else {
            return .failure(.sideOverLimit)
        }
        return .success(result)
    }

    // MARK: Text

    /// "Original size", "Long edge 2048 px", "Width & height 1920 × 1080 px", "8 MP", "50%".
    public var summary: String {
        func text(_ value: Decimal?) -> String { value.map { NSDecimalNumber(decimal: $0).stringValue } ?? "?" }
        switch mode {
        case .none: return "Original size"
        case .longEdge, .shortEdge: return "\(mode.title) \(text(a)) \(unit.symbol)"
        case .widthHeight, .dimensions: return "\(mode.title) \(text(a)) × \(text(b)) \(unit.symbol)"
        case .megapixels: return "\(text(a)) MP"
        case .percent: return "\(text(a))%"
        }
    }
}

// MARK: Output sharpening (OP-OUTPUT-SHARPEN-1, constants v1)

/// The numbers of one output-sharpening choice: the Gaussian σ (output px) and the amount.
public struct OutputSharpenParameters: Sendable, Hashable {
    public let sigma: Double
    public let amount: Double

    public init(sigma: Double, amount: Double) {
        self.sigma = sigma
        self.amount = amount
    }

    /// The kernel is cut at ⌈3σ⌉ px: the halo of the operator in output pixels.
    public var radius: Int { Int((3 * sigma).rounded(.up)) }

    /// The luminance weights of linear Rec. 2020 (the working space).
    public static let luminanceWeights: (red: Double, green: Double, blue: Double) = (0.2627, 0.6780, 0.0593)
    /// The perceptual exponent: Y′ = max(Y, 0)^(1/2.2).
    public static let gamma = 2.2
    /// The centre Y′ is clamped to at least this value before the gain is computed (ADR-086.6, rule G).
    public static let minimumLuminance = 1e-4
    /// The largest gain a pixel can receive.
    public static let maximumGain = 8.0
}

extension ExportSharpeningMedium {
    public var title: String {
        switch self {
        case .none: "None"
        case .screen: "Screen"
        case .matte: "Matte paper"
        case .glossy: "Glossy paper"
        }
    }

    /// The radius by medium (C21-7): Screen 0.5, Glossy 0.8, Matte 1.0 output px, used as σ.
    public var sigma: Double? {
        switch self {
        case .none: nil
        case .screen: 0.5
        case .glossy: 0.8
        case .matte: 1.0
        }
    }
}

extension ExportSharpeningAmount {
    public var title: String {
        switch self {
        case .low: "Low"
        case .standard: "Standard"
        case .high: "High"
        }
    }

    /// The amount by strength (C21-7): Low 0.25, Standard 0.45, High 0.70.
    public var amount: Double {
        switch self {
        case .low: 0.25
        case .standard: 0.45
        case .high: 0.70
        }
    }
}

extension ExportSharpeningSettings {
    /// σ and amount, or nil for None (the stage is bypassed exactly).
    public var parameters: OutputSharpenParameters? {
        medium.sigma.map { OutputSharpenParameters(sigma: $0, amount: amount.amount) }
    }

    /// None always carries the default amount, so equal choices hash equally.
    public func normalized() -> ExportSharpeningSettings {
        medium == .none ? .off : self
    }

    /// "None", "Screen, Standard".
    public var summary: String { medium == .none ? "None" : "\(medium.title), \(amount.title)" }
}

/// What the output stage does to one photo: the size it renders, the sharpening it applies and
/// (S21c) whether a watermark is drawn. `nil` operations mean the S06 path runs untouched (S21
/// brief 3.1: identity bypasses the stage).
public struct OutputStagePlan: Sendable, Hashable {
    public let sourceSize: OutputPixelSize
    public let outputSize: OutputPixelSize
    public let sharpening: OutputSharpenParameters?
    /// S21c: a watermark is composited after sharpening (OP-WATERMARK-1).
    public let watermark: Bool

    public init(sourceSize: OutputPixelSize, outputSize: OutputPixelSize, sharpening: OutputSharpenParameters?, watermark: Bool = false) {
        self.sourceSize = sourceSize
        self.outputSize = outputSize
        self.sharpening = sharpening
        self.watermark = watermark
    }

    public var resizes: Bool { sourceSize != outputSize }
    /// No resize, no sharpening and no watermark: the render takes S06's exact path.
    public var isIdentity: Bool { !resizes && sharpening == nil && !watermark }

    /// The operators applied, for provenance: ["OP-RESIZE-1/V1", "OP-OUTPUT-SHARPEN-1", "OP-WATERMARK-1"].
    public var operators: [String] {
        var names: [String] = []
        if resizes { names.append(OutputOperators.resizeIdentity) }
        if sharpening != nil { names.append(OutputOperators.sharpen) }
        if watermark { names.append(OutputOperators.watermark) }
        return names
    }
}

extension ExportSettings {
    /// The output size of a photo of this oriented size (after crop) under these settings, or why
    /// it is refused: the resize's refusals, then the format's (ADR-128: an AVIF output with an odd
    /// edge). Every planner (preflight rows, fan-out, the item run) asks this, never `resize` alone.
    public func outputSize(sourceWidth: Int, sourceHeight: Int) -> Result<OutputPixelSize, ResizeRefusal> {
        resize.outputSize(sourceWidth: sourceWidth, sourceHeight: sourceHeight).flatMap { size in
            format.outputSizeRefusal(size).map { .failure($0) } ?? .success(size)
        }
    }

    /// The output-stage plan of a photo of this oriented size, or why it is refused.
    public func outputStagePlan(sourceWidth: Int, sourceHeight: Int) -> Result<OutputStagePlan, ResizeRefusal> {
        outputSize(sourceWidth: sourceWidth, sourceHeight: sourceHeight).map {
            OutputStagePlan(sourceSize: OutputPixelSize(width: sourceWidth, height: sourceHeight), outputSize: $0,
                            sharpening: sharpening.parameters, watermark: watermark != nil)
        }
    }
}
