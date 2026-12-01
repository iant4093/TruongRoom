import Foundation
import PhotoDomain

/// A CPU float image, row-major and interleaved (the reference implementations and their tests).
struct FloatImage: Sendable, Equatable {
    let width: Int
    let height: Int
    let channels: Int
    var samples: [Float]

    init(width: Int, height: Int, channels: Int, samples: [Float]) {
        precondition(width > 0 && height > 0 && channels > 0 && samples.count == width * height * channels, "float image shape")
        self.width = width
        self.height = height
        self.channels = channels
        self.samples = samples
    }

    init(width: Int, height: Int, channels: Int, repeating value: Float = 0) {
        self.init(width: width, height: height, channels: channels, samples: [Float](repeating: value, count: width * height * channels))
    }

    @inline(__always) func index(_ x: Int, _ y: Int, _ channel: Int) -> Int { (y * width + x) * channels + channel }

    subscript(x: Int, y: Int, channel: Int) -> Float {
        get { samples[index(x, y, channel)] }
        set { samples[index(x, y, channel)] = newValue }
    }

    /// Rows `range` as an image of their own.
    func rows(_ range: Range<Int>) -> FloatImage {
        FloatImage(width: width, height: range.count, channels: channels,
                   samples: Array(samples[(range.lowerBound * width * channels)..<(range.upperBound * width * channels)]))
    }
}

/// The CPU reference of OP-RESIZE-1 (S21 brief 3.2): the definition the Metal kernels
/// `trResampleLanczos3H` / `trResampleLanczos3V` must match to 1e-5 (relative to the image peak,
/// at least 1), and the code the Pillow golden vectors are checked against (T21-6).
///
/// Horizontal pass first, then vertical; each pass accumulates in double with the float32 weights
/// of ``LanczosAxisPlan``, stores float32, then applies the V1 anti-ringing clamp (never below the
/// minimum of the main-lobe taps). Every channel is processed alike. A pass whose size does not
/// change is skipped exactly. Rows are independent in the horizontal pass and columns in the
/// vertical pass, so processing in bands gives the same bits as the whole frame.
enum ResampleReference {
    /// The whole operator: `image` resized to `size`.
    static func resize(_ image: FloatImage, to size: OutputPixelSize, antiRinging: Bool = true) -> FloatImage {
        let middle = horizontal(image, plan: LanczosAxisPlan(inputSize: image.width, outputSize: size.width), antiRinging: antiRinging)
        return vertical(middle, plan: LanczosAxisPlan(inputSize: image.height, outputSize: size.height), antiRinging: antiRinging)
    }

    /// The horizontal pass. `antiRinging` false gives the plain Lanczos sum (the Pillow oracle).
    static func horizontal(_ image: FloatImage, plan: LanczosAxisPlan, antiRinging: Bool = true) -> FloatImage {
        precondition(plan.inputSize == image.width, "horizontal plan does not match the image")
        if plan.isIdentity { return image }
        let channels = image.channels
        var output = FloatImage(width: plan.outputSize, height: image.height, channels: channels)
        image.samples.withUnsafeBufferPointer { source in
            output.samples.withUnsafeMutableBufferPointer { destination in
                for y in 0..<image.height {
                    let rowStart = y * image.width * channels
                    for x in 0..<plan.outputSize {
                        let bound = plan.bounds[x]
                        let first = Int(bound.x), count = Int(bound.y), mainFirst = Int(bound.z), mainEnd = Int(bound.z + bound.w)
                        let weightStart = x * plan.tapCount
                        for channel in 0..<channels {
                            var sum = 0.0
                            var low = Float.infinity
                            for tap in 0..<count {
                                let value = source[rowStart + (first + tap) * channels + channel]
                                sum += Double(value) * Double(plan.weights[weightStart + tap])
                                if tap >= mainFirst, tap < mainEnd, value < low { low = value }
                            }
                            let result = Float(sum)
                            destination[(y * plan.outputSize + x) * channels + channel] = antiRinging ? max(result, low) : result
                        }
                    }
                }
            }
        }
        return output
    }

    /// The vertical pass.
    static func vertical(_ image: FloatImage, plan: LanczosAxisPlan, antiRinging: Bool = true) -> FloatImage {
        precondition(plan.inputSize == image.height, "vertical plan does not match the image")
        if plan.isIdentity { return image }
        let channels = image.channels
        let width = image.width
        var output = FloatImage(width: width, height: plan.outputSize, channels: channels)
        image.samples.withUnsafeBufferPointer { source in
            output.samples.withUnsafeMutableBufferPointer { destination in
                for y in 0..<plan.outputSize {
                    let bound = plan.bounds[y]
                    let first = Int(bound.x), count = Int(bound.y), mainFirst = Int(bound.z), mainEnd = Int(bound.z + bound.w)
                    let weightStart = y * plan.tapCount
                    for x in 0..<width {
                        for channel in 0..<channels {
                            var sum = 0.0
                            var low = Float.infinity
                            for tap in 0..<count {
                                let value = source[((first + tap) * width + x) * channels + channel]
                                sum += Double(value) * Double(plan.weights[weightStart + tap])
                                if tap >= mainFirst, tap < mainEnd, value < low { low = value }
                            }
                            let result = Float(sum)
                            destination[(y * width + x) * channels + channel] = antiRinging ? max(result, low) : result
                        }
                    }
                }
            }
        }
        return output
    }
}
