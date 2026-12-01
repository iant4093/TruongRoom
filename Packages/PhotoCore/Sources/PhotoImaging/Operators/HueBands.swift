import Foundation
import PhotoDomain

/// The eight hue bands of OP-HSL-1 (S10–S15 operator sheets section 1.3, with the corrections
/// C-3 and C-4): pinned Oklab band centers, the raised-cosine weights between neighboring
/// centers, and the direction-specific hue bounds. Float64; the mixer kernel repeats the weight
/// formula in float32 with the same centers and gaps (from the one constants table).
///
/// S12 (grading) reuses the centers for its Lightroom-hue → Oklab anchor table.
public enum HueBands {
    /// Oklab hue of the band centers in degrees, red … magenta (the hue of the sRGB HSV colors
    /// at 0°, 30°, 60°, 120°, 180°, 240°, 270° and 300°).
    public static let centers: [Double] = ColorConstantsTable.bandCenters

    /// `gaps[i]`: degrees from center `i` to the next center (the last wraps to red).
    public static let gaps: [Double] = centers.indices.map { index -> Double in
        var gap = centers[(index + 1) % centers.count] - centers[index]
        if gap < 0 { gap += 360 }
        return gap
    }

    /// The largest hue shift of band `i` for a positive value: `min(30°, 0.3 · gap to the next
    /// center)` (tune).
    public static let hueUp: [Double] = gaps.map { min(ColorConstantsTable.mixerHueLimit, ColorConstantsTable.mixerHueFraction * $0) }

    /// For a negative value: `min(30°, 0.3 · gap from the previous center)` (tune).
    public static let hueDown: [Double] = centers.indices.map { index in
        min(ColorConstantsTable.mixerHueLimit, ColorConstantsTable.mixerHueFraction * gaps[(index + centers.count - 1) % centers.count])
    }

    /// The two bands around a hue and their weights (`lowerWeight + upperWeight = 1`).
    public struct Segment: Sendable, Hashable {
        public let lower: Int
        public let upper: Int
        public let lowerWeight: Double
        public let upperWeight: Double
    }

    /// For `h` between centers `c_i` and `c_{i+1}` with `t = Δ(h − c_i) / gap_i`:
    /// `w_i = cos²(πt/2)`, `w_{i+1} = sin²(πt/2)`, every other weight 0 (a C¹ partition of unity).
    public static func segment(hue: Double) -> Segment {
        let count = centers.count
        for index in 0..<count {
            var distance = (hue - centers[index]).truncatingRemainder(dividingBy: 360)
            if distance < 0 { distance += 360 }
            let t = distance / gaps[index]
            if t <= 1 {
                let cosine = cos(Double.pi * t / 2)
                let lowerWeight = cosine * cosine
                return Segment(lower: index, upper: (index + 1) % count, lowerWeight: lowerWeight, upperWeight: 1 - lowerWeight)
            }
        }
        // Unreachable for a finite hue (the segments cover the circle); a non-finite hue gets red.
        return Segment(lower: 0, upper: 1, lowerWeight: 1, upperWeight: 0)
    }

    /// The eight weights at a hue (at most two are non-zero).
    public static func weights(hue: Double) -> [Double] {
        let found = segment(hue: hue)
        var weights = [Double](repeating: 0, count: centers.count)
        weights[found.lower] += found.lowerWeight
        weights[found.upper] += found.upperWeight
        return weights
    }

    /// The band with the larger weight at a hue (the lower band on a tie).
    public static func dominantBand(hue: Double) -> HueBand {
        let found = segment(hue: hue)
        return HueBand(rawValue: found.upperWeight > found.lowerWeight ? found.upper : found.lower) ?? .red
    }

    /// `δ_i = (hue_i / 100) · U_i` for a positive value, `· D_i` for a negative one, in degrees.
    public static func hueDeltas(_ hue: [Int]) -> [Double] {
        hue.enumerated().map { index, value in
            Double(value) / 100 * (value >= 0 ? hueUp[index] : hueDown[index])
        }
    }

    /// `Σ w_i · values_i` at a hue.
    public static func blend(_ values: [Double], hue: Double) -> Double {
        let found = segment(hue: hue)
        return found.lowerWeight * values[found.lower] + found.upperWeight * values[found.upper]
    }
}
