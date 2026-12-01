import Foundation

/// What OP-AUTO-1 measured (operator sheet section 3). Evidence and ledgers only: none of it
/// enters a recipe. Counts are analysis-image pixels.
public struct AutoToneReport: Sendable, Hashable, Encodable {
    public let analysisWidth: Int
    public let analysisHeight: Int
    /// Pixels the statistics use (not provider-clipped).
    public let includedPixels: Int
    /// Pixels excluded by the provider-clip plateau rule (counted, never used).
    public let clippedPixels: Int
    /// The trimmed mean M of the 25th–75th percentiles of L0 (EV relative to middle gray).
    public let trimmedMeanEV: Double
    /// P99.5 and P0.5 of L′ at the chosen values.
    public let whitePointEV: Double
    public let blackPointEV: Double
    /// The Whites or Blacks search stopped at its clipping cap (excess over the photo's own
    /// baseline above 0.1 % of the included pixels) instead of its target.
    public let whitesCapped: Bool
    public let blacksCapped: Bool
    /// Fractions of the included pixels with any linear-sRGB channel ≥ 1 (or ≤ 0) before Auto
    /// (the baseline: untouched photos already contain such pixels, E-T0) and after it.
    public let highlightClipBaseline: Double
    public let highlightClipAfter: Double
    public let shadowClipBaseline: Double
    public let shadowClipAfter: Double

    public init(
        analysisWidth: Int, analysisHeight: Int, includedPixels: Int, clippedPixels: Int, trimmedMeanEV: Double, whitePointEV: Double,
        blackPointEV: Double, whitesCapped: Bool, blacksCapped: Bool, highlightClipBaseline: Double, highlightClipAfter: Double,
        shadowClipBaseline: Double, shadowClipAfter: Double
    ) {
        self.analysisWidth = analysisWidth
        self.analysisHeight = analysisHeight
        self.includedPixels = includedPixels
        self.clippedPixels = clippedPixels
        self.trimmedMeanEV = trimmedMeanEV
        self.whitePointEV = whitePointEV
        self.blackPointEV = blackPointEV
        self.whitesCapped = whitesCapped
        self.blacksCapped = blacksCapped
        self.highlightClipBaseline = highlightClipBaseline
        self.highlightClipAfter = highlightClipAfter
        self.shadowClipBaseline = shadowClipBaseline
        self.shadowClipAfter = shadowClipAfter
    }
}

/// The values Auto Tone (`⌘U`, OP-AUTO-1 algorithm 1) computed for one photo: Exposure plus
/// the five Basic tone fields, committed as **one** revision ("Auto Tone").
///
/// - Contrast is always 0 (operator sheet section 3 step 4).
/// - Highlights and Shadows come from the bright and dark pixel fractions (operator sheet
///   section 3 steps 2 and 3; S09b). They are 0 when those fractions are small.
/// - The analysis runs on the current decode with Exposure and Basic tone at identity, so
///   running Auto on its own result returns the same values and creates no revision (C-8).
/// - The constants are the conservative proposal defaults (ADR-046 item 3); they are frozen
///   only after the measured E-AUTO checks.
/// - Auto Tone targets use v1 Whites/Blacks maths (ADR-144 D-W2). ``tone`` carries a new operation's version; a photo's
///   existing `basicTone` keeps its own (``keepingVersion(of:)``, ruling Q5).
public struct AutoToneResult: Sendable, Hashable {
    /// Provenance recorded in the command intent as `autoToneAlgorithm`; never in the recipe.
    public static let algorithmVersion = 1

    public let exposure: ExposureValue
    public let tone: BasicToneValues
    public let report: AutoToneReport

    public init(exposure: ExposureValue, tone: BasicToneValues, report: AutoToneReport) {
        self.exposure = exposure
        self.tone = tone
        self.report = report
    }

    /// ADR-144 (ruling Q5, D-W2): the result for a photo whose current `basicTone` is `existing`. An existing operation
    /// keeps its version (Auto Tone is an edit: version 1 stays version 1, renders with version 1's Whites/Blacks); on a
    /// photo without the operation, Auto creates it at ``BasicToneValues/algorithmVersion``. The five numbers are the
    /// solver's either way (Auto Tone targets use v1 Whites/Blacks maths).
    public func keepingVersion(of existing: BasicToneValues) -> AutoToneResult {
        AutoToneResult(exposure: exposure, tone: existing.replacingValues(with: tone), report: report)
    }
}

/// One 256-bin RGB histogram of a presented frame's final graph output (operator sheet
/// section 4): `e = sRGB_OETF(clamp(v, 0, 1))`, `bin = min(255, ⌊256·e⌋)` of the linear-sRGB
/// values. Clip counts are taken separately on the unclamped values (`v ≤ 0`, `v ≥ 1`), so a
/// value exactly 0 or 1 counts as clipped. Display state only: never in a recipe or an export.
public struct HistogramData: Sendable, Hashable {
    public static let binCount = 256
    public static let domainLabel = "SDR output (sRGB)"

    /// 256 counts per channel.
    public let red: [Int]
    public let green: [Int]
    public let blue: [Int]
    public let sampleCount: Int
    /// Samples with the channel ≥ 1 (R, G, B) and ≤ 0 (R, G, B).
    public let highlightClipped: [Int]
    public let shadowClipped: [Int]
    /// Samples with any channel ≥ 1 / ≤ 0 (what the `J` overlay colors).
    public let highlightClippedPixels: Int
    public let shadowClippedPixels: Int
    /// Non-finite channel values met while binning (binned as 0; expected 0).
    public let nonFiniteSamples: Int
    public let width: Int
    public let height: Int

    public init(
        red: [Int], green: [Int], blue: [Int], sampleCount: Int, highlightClipped: [Int], shadowClipped: [Int],
        highlightClippedPixels: Int, shadowClippedPixels: Int, nonFiniteSamples: Int, width: Int, height: Int
    ) {
        self.red = red
        self.green = green
        self.blue = blue
        self.sampleCount = sampleCount
        self.highlightClipped = highlightClipped
        self.shadowClipped = shadowClipped
        self.highlightClippedPixels = highlightClippedPixels
        self.shadowClippedPixels = shadowClippedPixels
        self.nonFiniteSamples = nonFiniteSamples
        self.width = width
        self.height = height
    }

    public var hasHighlightClipping: Bool { highlightClippedPixels > 0 }
    public var hasShadowClipping: Bool { shadowClippedPixels > 0 }

    /// "RGB", "RG", "B", … or "none": which channels clip (the triangle's color and the
    /// histogram's accessibility value).
    public static func channelNames(_ counts: [Int]) -> String {
        let names = zip(["R", "G", "B"], counts).filter { $0.1 > 0 }.map(\.0).joined()
        return names.isEmpty ? "none" : names
    }
}
