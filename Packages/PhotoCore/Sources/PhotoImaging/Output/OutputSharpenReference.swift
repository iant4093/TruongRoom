import Foundation
import PhotoDomain

/// The CPU reference of OP-OUTPUT-SHARPEN-1 (S21 brief 3.3; constants v1, E-OS1): an unsharp mask
/// on a perceptual luminance, applied to each pixel's linear RGB as one gain, at output resolution
/// after the resize. It is separate from capture sharpening (OP-SHARPEN-BASELINE-1) and never runs
/// in Develop or in a preview. The Metal kernels `trOutputSharpenLumaH` and `trOutputSharpen`
/// must match it to 1e-5 (relative to the image peak, at least 1).
///
///     Y  = 0.2627 R + 0.6780 G + 0.0593 B          (linear Rec. 2020)
///     Y′ = max(Y, 0)^(1/2.2)
///     D  = Y′ − G_σ ∗ Y′      separable Gaussian, |k| ≤ ⌈3σ⌉, normalized; borders mirrored with the
///                             edge sample repeated (index −k → k − 1)
///     Y′c = max(Y′, 1e-4)
///     Y′n = max(0, Y′c + a·(Y′c − G_σ ∗ Y′))
///     RGB ← RGB · clamp((Y′n / Y′c)^2.2, 0, 8)
///
/// The threshold follows ADR-086 rule G (ADR-086.6, batch B1-D): below Y′ = 1e-4 the gain is the
/// above-threshold formula evaluated at the clamped centre Y′c, so the gain is continuous across the
/// threshold (it was 1 below and up to 0 … 8 just above, a step of the pixel's whole value). At and
/// above the threshold Y′c = Y′ and every result is bit-identical to the earlier rule. Black stays
/// black and neutrals stay neutral; the gain stays in [0, 8].
///
/// **Chroma-gain bound** (ADR-090.1, rule A′ of ``PixelChromaBound`` with ρ = 16): the gain `g`
/// above is applied to the whole pixel, so its chroma `c = RGB − Y` takes `g` too. With
/// `m = max|c_i|` and `Y_c = max(Y, F)`, `F = 2⁻²⁰` (``BasicToneCurve/floor``):
///
///     m ≤ 16·Y_c:  RGB ← RGB · g                                   (in band: the line above, unchanged)
///     m > 16·Y_c:  RGB ← g·Y + (1 + β·(g − 1))·c,  β = 16·Y_c / m  (out of band)
///
/// The luminance is `g·Y` in both branches (the operator's own change); out of band the chroma
/// grows by at most 16·|g·Y_c − Y_c| and keeps its sign. Every in-gamut pixel (all channels ≥ 0)
/// has `m ≤ 15.863·Y`, so it is in band and its result is bit-identical to the rule without the
/// bound; only chroma no real colour can have at that luminance (dark, out of gamut, e.g. after a
/// strong look matrix and Saturation +100) is pulled toward unchanged. Y, c, m and β are float32
/// in the order written in ``applyGain(_:_:_:gain:)``.
///
/// σ is the medium's radius (Screen 0.5, Glossy 0.8, Matte 1.0 px) and `a` the amount (Low 0.25,
/// Standard 0.45, High 0.70). All arithmetic is float32, in the order written here. A fourth
/// channel (alpha) is copied. The halo is ⌈3σ⌉ output rows, so a band needs that many rows above
/// and below it; the mirror only applies at the true image borders.
enum OutputSharpenReference {
    /// The 2·⌈3σ⌉ + 1 Gaussian weights: computed in double, normalized to sum 1, stored as float32.
    static func gaussianWeights(sigma: Double) -> [Float] {
        let radius = Int((3 * sigma).rounded(.up))
        let raw = (-radius...radius).map { exp(-Double($0 * $0) / (2 * sigma * sigma)) }
        let total = raw.reduce(0, +)
        return raw.map { Float($0 / total) }
    }

    /// The mirrored index: −k → k − 1 and size − 1 + k → size − k (period 2·size).
    @inline(__always) static func mirror(_ index: Int, _ size: Int) -> Int {
        let period = 2 * size
        var wrapped = index % period
        if wrapped < 0 { wrapped += period }
        return wrapped >= size ? period - 1 - wrapped : wrapped
    }

    /// The linear luminance `Y = 0.2627 R + 0.6780 G + 0.0593 B` (in float32 the same value
    /// ``perceptualLuminance(_:_:_:)`` raises to 1/2.2).
    @inline(__always) static func linearLuminance<T: BinaryFloatingPoint>(_ red: T, _ green: T, _ blue: T) -> T {
        let weights = OutputSharpenParameters.luminanceWeights
        return T(weights.red) * red + T(weights.green) * green + T(weights.blue) * blue
    }

    @inline(__always) static func perceptualLuminance(_ red: Float, _ green: Float, _ blue: Float) -> Float {
        powf(max(linearLuminance(red, green, blue), 0), Float(1 / OutputSharpenParameters.gamma))
    }

    /// The pixel's result for its gain `g` (ADR-090.1, rule A′ with ρ = ``PixelChromaBound/rho``):
    /// `RGB·g` when `m = max|RGB − Y| ≤ ρ·Y_c` (in band; exactly the expression without the
    /// bound), else `g·Y + (1 + β·(g − 1))·(RGB − Y)` with `β = ρ·Y_c/m`. The app runs it in
    /// float32 (`T = Float`, the arithmetic `trOutputSharpen` repeats); the tests also evaluate the
    /// same code in Double.
    @inline(__always) static func applyGain<T: BinaryFloatingPoint>(_ red: T, _ green: T, _ blue: T, gain: T) -> (T, T, T) {
        let luminance = linearLuminance(red, green, blue)
        let chromaRed = red - luminance, chromaGreen = green - luminance, chromaBlue = blue - luminance
        let largest = max(abs(chromaRed), max(abs(chromaGreen), abs(chromaBlue)))
        let floored = max(luminance, T(BasicToneCurve.floor))
        let rho = T(PixelChromaBound.rho)
        if largest > rho * floored {
            let chromaGain = 1 + (rho * floored / largest) * (gain - 1)
            let lifted = gain * luminance
            return (lifted + chromaGain * chromaRed, lifted + chromaGain * chromaGreen, lifted + chromaGain * chromaBlue)
        }
        return (red * gain, green * gain, blue * gain)
    }

    /// The whole image sharpened.
    static func sharpen(_ image: FloatImage, parameters: OutputSharpenParameters) -> FloatImage {
        sharpen(image, parameters: parameters, rows: 0..<image.height)
    }

    /// Rows `rows` of the sharpened image (an image of `rows.count` rows), reading `image` only
    /// within the halo. Stitching bands gives the whole-frame result bit for bit.
    static func sharpen(_ image: FloatImage, parameters: OutputSharpenParameters, rows: Range<Int>) -> FloatImage {
        precondition(image.channels >= 3 && rows.lowerBound >= 0 && rows.upperBound <= image.height, "sharpen input")
        let weights = gaussianWeights(sigma: parameters.sigma)
        let radius = parameters.radius
        let width = image.width, height = image.height, channels = image.channels
        let amount = Float(parameters.amount)
        let gamma = Float(OutputSharpenParameters.gamma)
        let minimum = Float(OutputSharpenParameters.minimumLuminance)
        let maximumGain = Float(OutputSharpenParameters.maximumGain)

        // Horizontally blurred Y′ of every row the vertical kernel reads (rows − radius … rows + radius).
        let haloRows = rows.count + 2 * radius
        var blurredHorizontal = [Float](repeating: 0, count: haloRows * width)
        var luminance = [Float](repeating: 0, count: width)
        for haloIndex in 0..<haloRows {
            let y = mirror(rows.lowerBound - radius + haloIndex, height)
            for x in 0..<width {
                luminance[x] = perceptualLuminance(image[x, y, 0], image[x, y, 1], image[x, y, 2])
            }
            for x in 0..<width {
                var sum: Float = 0
                for k in -radius...radius {
                    sum += weights[k + radius] * luminance[mirror(x + k, width)]
                }
                blurredHorizontal[haloIndex * width + x] = sum
            }
        }

        var output = FloatImage(width: width, height: rows.count, channels: channels)
        for (local, y) in rows.enumerated() {
            for x in 0..<width {
                var blurred: Float = 0
                for k in -radius...radius {
                    blurred += weights[k + radius] * blurredHorizontal[(local + radius + k) * width + x]
                }
                let red = image[x, y, 0], green = image[x, y, 1], blue = image[x, y, 2]
                // ADR-086.6: rule G at the threshold (no branch; Y′c = Y′ at and above it).
                let centre = max(perceptualLuminance(red, green, blue), minimum)
                let target = max(0, centre + amount * (centre - blurred))
                let gain = min(max(powf(target / centre, gamma), 0), maximumGain)
                // ADR-090.1: rule A′ (in band: RGB·gain, unchanged).
                let result = applyGain(red, green, blue, gain: gain)
                output[x, local, 0] = result.0
                output[x, local, 1] = result.1
                output[x, local, 2] = result.2
                for channel in 3..<channels { output[x, local, channel] = image[x, y, channel] }
            }
        }
        return output
    }
}
