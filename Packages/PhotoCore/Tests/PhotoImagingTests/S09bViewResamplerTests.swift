import Foundation
import Testing
import PhotoDomain
@_spi(Testing) @testable import PhotoImaging

/// S09b: the refined fit frame's resampler is OP-RESIZE-1 (the export path's: Lanczos-3 in linear
/// light, horizontal then vertical, anti-ringing V1). These tests pin it against vectors computed
/// independently in Python from the specification (Tests/Fixtures/resample/
/// make_view_resample_fixtures.py), and prove that the banded stream gives the whole-frame bits.
@Suite("S09b imaging: the view resampler (OP-RESIZE-1) and its banded stream")
struct S09bViewResamplerTests {
    struct Fixture: Decodable {
        struct Sample: Decodable {
            let first: Int32
            let count: Int32
            let mainFirst: Int32
            let mainCount: Int32
            let weights: [Float]
        }

        struct Taps: Decodable {
            let inputSize: Int
            let outputSize: Int
            let tapCount: Int
            let samples: [Sample]
        }

        struct Image: Decodable {
            let name: String
            let width: Int
            let height: Int
            let toWidth: Int
            let toHeight: Int
            let source: [Float]
            let expected: [Float]
        }

        let `operator`: String
        let antiRinging: String
        let taps: [Taps]
        let images: [Image]
    }

    static func fixture() throws -> Fixture {
        let url = repositoryRoot.appending(path: "Tests/Fixtures/resample/s09b-view-resample.json")
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }

    @Test("Taps: first index, count, main lobe and float32 weights equal the independent reference for every size pair")
    func taps() throws {
        let fixture = try Self.fixture()
        #expect(fixture.operator == "OP-RESIZE-1" && fixture.antiRinging == "V1" && fixture.taps.count >= 8)
        for expected in fixture.taps {
            let axis = ViewResampleAxis(inputSize: expected.inputSize, outputSize: expected.outputSize)
            let name = "\(expected.inputSize)→\(expected.outputSize)"
            #expect(axis.tapCount == expected.tapCount, "\(name)")
            #expect(axis.first == expected.samples.map(\.first) && axis.count == expected.samples.map(\.count), "\(name)")
            #expect(axis.mainFirst == expected.samples.map(\.mainFirst) && axis.mainCount == expected.samples.map(\.mainCount), "\(name)")
            for (index, sample) in expected.samples.enumerated() {
                let ours = Array(axis.weights[(index * axis.tapCount)..<(index * axis.tapCount + Int(sample.count))])
                #expect(ours == sample.weights, "\(name) sample \(index): bit-equal float32 weights")
                // Unused columns are 0; the weights sum to 1; the main lobe is not empty.
                let rest = axis.weights[(index * axis.tapCount + Int(sample.count))..<((index + 1) * axis.tapCount)]
                #expect(rest.allSatisfy { $0 == 0 } && abs(ours.reduce(Float(0), +) - 1) < 1e-5 && sample.mainCount >= 1, "\(name) sample \(index)")
                #expect(axis.end(index) <= expected.inputSize && Int(sample.count) <= axis.tapCount)
            }
            #expect(axis.isIdentity == (expected.inputSize == expected.outputSize))
        }
    }

    @Test("Whole images: the resize equals the independent reference bit for bit (downscale, one axis only, identity, upscale, a step with headroom)")
    func images() throws {
        let fixture = try Self.fixture()
        #expect(fixture.images.count >= 7)
        for image in fixture.images {
            let ours = ViewResampler.resize(image.source, width: image.width, height: image.height, toWidth: image.toWidth, toHeight: image.toHeight)
            #expect(ours.count == image.expected.count, "\(image.name)")
            var worst: Float = 0
            for (a, b) in zip(ours, image.expected) { worst = max(worst, abs(a - b)) }
            #expect(worst == 0, "\(image.name): worst difference \(worst)")
            #expect(DevelopRenderEngine.referenceResample(image.source, width: image.width, height: image.height, toWidth: image.toWidth,
                                                          toHeight: image.toHeight) == ours)
        }
    }

    /// A deterministic RGBA float image with headroom and negatives.
    static func noise(width: Int, height: Int, seed: UInt64) -> [Float] {
        var state = seed
        var pixels = [Float](repeating: 1, count: width * height * 4)
        for pixel in 0..<(width * height) {
            for channel in 0..<3 {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                pixels[pixel * 4 + channel] = Float(state >> 40) / Float(1 << 24) * 2.4 - 0.2
            }
        }
        return pixels
    }

    @Test("Banded stream: any band size gives the whole-frame bits, and only a window of rows is held")
    func bandedEqualsWhole() {
        for (width, height, toWidth, toHeight) in [(97, 211, 31, 67), (64, 512, 21, 100), (50, 40, 50, 13), (33, 90, 11, 90), (20, 15, 45, 37)] {
            let source = Self.noise(width: width, height: height, seed: UInt64(width * 1000 + height))
            let whole = ViewResampler.resize(source, width: width, height: height, toWidth: toWidth, toHeight: toHeight)
            for bandRows in [1, 7, 64, 512] {
                var stream = ViewResampleStream(sourceWidth: width, sourceHeight: height, width: toWidth, height: toHeight)
                var row = 0
                source.withUnsafeBufferPointer { buffer in
                    while row < height {
                        let rows = min(bandRows, height - row)
                        let slice = UnsafeBufferPointer(rebasing: buffer[(row * width * 4)..<((row + rows) * width * 4)])
                        stream.append(rows: slice, count: rows)
                        row += rows
                        #expect(stream.receivedRows == row)
                    }
                }
                #expect(stream.isComplete && stream.writtenRows == toHeight, "\(width)x\(height) band \(bandRows)")
                #expect(stream.output == whole, "\(width)x\(height)→\(toWidth)x\(toHeight) band \(bandRows): bit-identical to the whole frame")
            }
            #expect(ViewResampleStream.windowRows(sourceHeight: height, height: toHeight, bandRows: 512)
                == ViewResampleAxis(inputSize: height, outputSize: toHeight).tapCount + 512)
        }
    }

    @Test("Properties: a constant stays the constant, alpha is 1, a dark halo never goes below its surroundings, the bright side may overshoot")
    func properties() {
        // A constant image, including headroom and a negative value.
        for value in [Float(0.18), 3.5, -0.02] {
            var source = [Float](repeating: value, count: 40 * 30 * 4)
            for pixel in 0..<(40 * 30) { source[pixel * 4 + 3] = 0.25 }
            let resized = ViewResampler.resize(source, width: 40, height: 30, toWidth: 13, toHeight: 9)
            for pixel in 0..<(13 * 9) {
                for channel in 0..<3 { #expect(abs(resized[pixel * 4 + channel] - value) <= abs(value) * 2e-6, "\(value)") }
                #expect(resized[pixel * 4 + 3] == 1, "alpha is written as 1")
            }
        }
        // A step from 0.02 to 4.0: Lanczos alone would undershoot on the dark side; V1 clamps it.
        var step = [Float](repeating: 1, count: 60 * 8 * 4)
        for y in 0..<8 {
            for x in 0..<60 {
                for channel in 0..<3 { step[(y * 60 + x) * 4 + channel] = x < 30 ? 0.02 : 4.0 }
            }
        }
        let resized = ViewResampler.resize(step, width: 60, height: 8, toWidth: 17, toHeight: 3)
        let reds = stride(from: 0, to: resized.count, by: 4).map { resized[$0] }
        #expect(reds.min() == 0.02, "never below the darker neighbour: \(reds.min() ?? -1)")
        #expect((reds.max() ?? 0) > 4.0, "the bright side is not clamped (V1): \(reds.max() ?? 0)")
        // Upscaling a ramp keeps it monotonic along x.
        var ramp = [Float](repeating: 1, count: 8 * 2 * 4)
        for y in 0..<2 { for x in 0..<8 { for channel in 0..<3 { ramp[(y * 8 + x) * 4 + channel] = Float(x) / 7 } } }
        let up = ViewResampler.resize(ramp, width: 8, height: 2, toWidth: 29, toHeight: 2)
        for x in 1..<29 { #expect(up[x * 4] >= up[(x - 1) * 4] - 1e-6, "x \(x)") }
    }

    // MARK: Integration parity with S21b (merge rehearsal)

    @Test("Parity: the view resampler's taps are S21b's LanczosAxisPlan, and its resize equals ResampleReference on RGB (alpha is 1)")
    func parityWithExportResampler() {
        for (input, output) in [(4000, 1366), (6960, 1600), (37, 37), (8, 29), (1366, 1365), (5, 2)] {
            let plan = LanczosAxisPlan(inputSize: input, outputSize: output)
            let axis = ViewResampleAxis(inputSize: input, outputSize: output)
            #expect(axis.tapCount == plan.tapCount && axis.weights == plan.weights, "\(input)→\(output)")
            #expect(axis.first == plan.bounds.map(\.x) && axis.count == plan.bounds.map(\.y)
                    && axis.mainFirst == plan.bounds.map(\.z) && axis.mainCount == plan.bounds.map(\.w), "\(input)→\(output)")
        }
        var generator = SystemRandomNumberGenerator()
        for (width, height, toWidth, toHeight) in [(23, 17, 9, 7), (16, 16, 16, 5), (7, 9, 15, 12)] {
            var samples = [Float](repeating: 1, count: width * height * 4)
            for index in samples.indices where index % 4 != 3 { samples[index] = Float.random(in: 0...1, using: &generator) }
            let view = ViewResampler.resize(samples, width: width, height: height, toWidth: toWidth, toHeight: toHeight)
            let reference = ResampleReference.resize(FloatImage(width: width, height: height, channels: 4, samples: samples),
                                                     to: OutputPixelSize(width: toWidth, height: toHeight))
            for index in view.indices where index % 4 != 3 {
                #expect(view[index] == reference.samples[index], "sample \(index) of \(width)x\(height)→\(toWidth)x\(toHeight)")
            }
        }
    }
}
