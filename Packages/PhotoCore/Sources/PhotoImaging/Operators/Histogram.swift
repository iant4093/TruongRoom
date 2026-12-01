import Foundation
import PhotoDomain

/// Bins a readback of the final graph output for the histogram (S08/S09 operator sheet
/// section 4; S04 brief D4-10). Input: Float32 RGBA in **linear sRGB** (extended: values below
/// 0 and above 1 are kept), any row order.
///
/// - Bins: `e = sRGB_OETF(clamp(v, 0, 1))`, `bin = min(255, ⌊256·e⌋)`, 256 bins per channel;
///   so the bin edges are at `e = k/256`, `v = 0` lands in bin 0 and `v = 1` in bin 255.
/// - Clip counts are taken on the unclamped values: `v ≥ 1` (highlight) and `v ≤ 0` (shadow),
///   per channel and per pixel (any channel), the same thresholds as `trClipFlags`.
/// - A non-finite value is counted in `nonFiniteSamples`, binned as 0 and not counted as clipped.
/// The OETF is evaluated in Float64 from the Float32 sample, so an independent implementation
/// in another language reproduces the counts exactly.
public enum HistogramBinner {
    /// The sRGB (IEC 61966-2-1) opto-electronic transfer function on [0, 1].
    public static func sRGBEncode(_ linear: Double) -> Double {
        linear <= 0.0031308 ? 12.92 * linear : 1.055 * pow(linear, 1 / 2.4) - 0.055
    }

    public static func bin(_ value: Float) -> Int {
        let clamped = min(max(Double(value), 0), 1)
        return min(HistogramData.binCount - 1, Int((Double(HistogramData.binCount) * sRGBEncode(clamped)).rounded(.down)))
    }

    ///
    /// `coverageWeighted` (S16): the readback is premultiplied `(α·rgb, α)` from a render whose
    /// geometry node left uncovered output. The fill is not part of the photo, so a pixel counts
    /// only when its coverage is at least one half (the integer form of "weight pixels by α"),
    /// with its color divided by α; `sampleCount` is then the number of counted pixels.
    public static func histogram(rgba: [Float], width: Int, height: Int, coverageWeighted: Bool = false) -> HistogramData {
        precondition(rgba.count >= width * height * 4, "the readback is smaller than its declared size")
        var bins = [[Int]](repeating: [Int](repeating: 0, count: HistogramData.binCount), count: 3)
        var high = [0, 0, 0], low = [0, 0, 0]
        var highPixels = 0, lowPixels = 0, nonFinite = 0
        var counted = 0
        for pixel in 0..<(width * height) {
            var anyHigh = false, anyLow = false
            let alpha = coverageWeighted ? rgba[pixel * 4 + 3] : 1
            if coverageWeighted, !(alpha >= 0.5) { continue }
            counted += 1
            for channel in 0..<3 {
                let value = coverageWeighted ? rgba[pixel * 4 + channel] / alpha : rgba[pixel * 4 + channel]
                guard value.isFinite else {
                    nonFinite += 1
                    bins[channel][0] += 1
                    continue
                }
                bins[channel][bin(value)] += 1
                if value >= 1 {
                    high[channel] += 1
                    anyHigh = true
                }
                if value <= 0 {
                    low[channel] += 1
                    anyLow = true
                }
            }
            if anyHigh { highPixels += 1 }
            if anyLow { lowPixels += 1 }
        }
        return HistogramData(
            red: bins[0], green: bins[1], blue: bins[2], sampleCount: counted, highlightClipped: high, shadowClipped: low,
            highlightClippedPixels: highPixels, shadowClippedPixels: lowPixels, nonFiniteSamples: nonFinite, width: width, height: height
        )
    }

    /// The readback size of a working image: its long edge reduced to at most 512 px.
    public static let maximumLongEdge = 512

    public static func readbackSize(width: Int, height: Int) -> (width: Int, height: Int) {
        let long = max(width, height)
        guard long > maximumLongEdge else { return (max(1, width), max(1, height)) }
        let scale = Double(maximumLongEdge) / Double(long)
        return (max(1, Int((Double(width) * scale).rounded(.down))), max(1, Int((Double(height) * scale).rounded(.down))))
    }
}
