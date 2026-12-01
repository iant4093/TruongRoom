import CoreGraphics
import CoreImage
import Foundation
import PhotoDomain
import Testing
@testable import PhotoImaging

let s16Evidence: URL? = ProcessInfo.processInfo.environment["TR_S16_EVIDENCE"].flatMap {
    $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true)
}

/// Writes a JSON evidence file when `--s16-evidence` was given.
func writeS16Evidence(_ name: String, _ object: Any) {
    guard let s16Evidence, JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return }
    try? FileManager.default.createDirectory(at: s16Evidence, withIntermediateDirectories: true)
    try? data.write(to: s16Evidence.appending(path: name))
}

/// The part of Tests/Fixtures/geometry/geometry-fixtures.json the imaging tests read (written
/// by make_geometry_fixtures.py from the independent oracle s16_oracle.py).
struct S16ImagingFixtures: Decodable {
    struct Crop: Decodable {
        let left: Double
        let top: Double
        let right: Double
        let bottom: Double
        let angle: Double
        let aspect: CropAspect
        let quarterTurns: Int
        let flipH: Bool
        let constrain: Bool

        enum CodingKeys: String, CodingKey {
            case left, top, right, bottom, angle, aspect, quarterTurns, flipH, constrain
        }

        struct Ratio: Decodable {
            let w: Int
            let h: Int
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            left = try container.decode(Double.self, forKey: .left)
            top = try container.decode(Double.self, forKey: .top)
            right = try container.decode(Double.self, forKey: .right)
            bottom = try container.decode(Double.self, forKey: .bottom)
            angle = try container.decode(Double.self, forKey: .angle)
            quarterTurns = try container.decode(Int.self, forKey: .quarterTurns)
            flipH = try container.decode(Bool.self, forKey: .flipH)
            constrain = try container.decode(Bool.self, forKey: .constrain)
            if let text = try? container.decode(String.self, forKey: .aspect) {
                aspect = text == "free" ? .free : .original
            } else {
                let ratio = try container.decode(Ratio.self, forKey: .aspect)
                aspect = .ratio(width: ratio.w, height: ratio.h)
            }
        }

        var values: CropValues {
            get throws {
                func units(_ fraction: Double) -> Int { Int((fraction * 1_000_000).rounded(.toNearestOrAwayFromZero)) }
                return try CropValues(
                    left: units(left), top: units(top), right: units(right), bottom: units(bottom),
                    angleHundredths: Int((angle * 100).rounded(.toNearestOrAwayFromZero)), aspect: aspect,
                    dihedral: DihedralTransform(quarterTurns: quarterTurns, flipH: flipH), constrain: constrain
                )
            }
        }
    }

    struct Weights: Decodable {
        let f: Double
        let weights: [Double]
    }

    struct Resample: Decodable {
        let name: String
        let crop: Crop
        let sourceWidth: Int
        let sourceHeight: Int
        let source: [Double]
        let width: Int
        let height: Int
        let opaque: Bool
        let color: [Double]
        let alpha: [Double]
        let composed: [Double]

        var raster: GeometryRaster { GeometryRaster(width: sourceWidth, height: sourceHeight, channels: 3, samples: source) }
    }

    let weights: [Weights]
    let resample: [Resample]

    static func load(filePath: String = #filePath) throws -> S16ImagingFixtures {
        let url = URL(fileURLWithPath: filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Tests/Fixtures/geometry/geometry-fixtures.json")
        return try JSONDecoder().decode(S16ImagingFixtures.self, from: Data(contentsOf: url))
    }
}

/// A deterministic textured raster (smooth gradients plus a fine checker and a few extended
/// values), so resampling errors show up in every channel.
func s16Texture(width: Int, height: Int) -> GeometryRaster {
    var samples: [Double] = []
    samples.reserveCapacity(width * height * 3)
    for y in 0..<height {
        for x in 0..<width {
            let checker = Double((x / 3 + y / 5) % 2) * 0.25
            let wave = 0.2 * sin(Double(x) * 0.37) * cos(Double(y) * 0.23)
            samples.append(0.1 + 0.8 * Double(x) / Double(width) + checker)
            samples.append(0.5 + wave + 0.3 * Double(y) / Double(height))
            samples.append((x * 7 + y * 13) % 31 == 0 ? 1.6 : 0.05 + 0.6 * Double((x + 2 * y) % 17) / 17)
        }
    }
    return GeometryRaster(width: width, height: height, channels: 3, samples: samples)
}

/// S16 imaging, CPU half: Catmull-Rom (G-3), the Float64 reference of the geometry node against
/// the independent oracle (G-5 CPU side, G-7), the step response and zone plate (G-6), the
/// float32 kernel's precision argument, the graph's geometry slot (G-1), export tiling (C16-11),
/// the coverage-weighted histogram and the labeled camera-preview approximation.
@Suite("S16 imaging (CPU): Catmull-Rom, reference vs oracle, graph slot, tiling, approximation")
struct S16GeometryReferenceTests {
    let fixtures = try! S16ImagingFixtures.load()

    // MARK: G-3

    @Test("G-3: Catmull-Rom weights equal the oracle's kernel; partition of unity; a sample on a texel center copies the texel")
    func weights() {
        #expect(fixtures.weights.count == 16)
        for fixture in fixtures.weights {
            let weights = CatmullRom.weights(fixture.f)
            for index in 0..<4 { #expect(abs(weights[index] - fixture.weights[index]) <= 1e-12, "f = \(fixture.f), tap \(index)") }
            let direct = [CatmullRom.kernel(fixture.f + 1), CatmullRom.kernel(fixture.f), CatmullRom.kernel(fixture.f - 1), CatmullRom.kernel(fixture.f - 2)]
            for index in 0..<4 { #expect(abs(weights[index] - direct[index]) <= 1e-12) }
            let single = CatmullRom.weights(Float(fixture.f))
            for index in 0..<4 { #expect(abs(Double(single[index]) - weights[index]) <= 1e-6, "float32 weights") }
        }
        for step in 0...1000 {
            let f = Double(step) / 1000
            #expect(abs(CatmullRom.weights(f).reduce(0, +) - 1) <= 1e-12)
        }
        #expect(CatmullRom.weights(0.0) == [0, 1, 0, 0] && CatmullRom.weights(Float(0)) == [0, 1, 0, 0], "exactly, in both precisions")
        #expect(CatmullRom.kernel(0) == 1 && CatmullRom.kernel(1) == 0 && CatmullRom.kernel(2) == 0 && CatmullRom.kernel(-1.5) == CatmullRom.kernel(1.5))
        #expect(CatmullRom.kernel(2.5) == 0 && CatmullRom.kernel(-7) == 0)
    }

    @Test("G-3: integer positions copy texels exactly, a linear ramp is reproduced, an impulse gives the kernel, edges clamp")
    func sampling() {
        let texture = s16Texture(width: 16, height: 12)
        for (x, y) in [(0, 0), (5, 7), (15, 11), (8, 0)] {
            let value = GeometryReference.sample(texture, at: GeometryPoint(x: Double(x) + 0.5, y: Double(y) + 0.5))
            for channel in 0..<3 { #expect(value[channel] == texture.clamped(x, y, channel), "texel \(x),\(y)") }
        }
        // A ramp a + bx + cy is reproduced away from the edges (Catmull-Rom has linear precision).
        var ramp = GeometryRaster(width: 20, height: 20, channels: 1)
        for y in 0..<20 { for x in 0..<20 { ramp.samples[y * 20 + x] = 0.25 + 0.03 * (Double(x) + 0.5) - 0.02 * (Double(y) + 0.5) } }
        for (x, y) in [(5.3, 7.9), (10.0, 10.0), (2.01, 16.99), (12.75, 3.125)] {
            let value = GeometryReference.sample(ramp, at: GeometryPoint(x: x, y: y))[0]
            #expect(abs(value - (0.25 + 0.03 * x - 0.02 * y)) <= 1e-12, "at \(x),\(y)")
        }
        // An impulse at texel (8, 8): the response at offset (dx, dy) is k(dx)·k(dy).
        var impulse = GeometryRaster(width: 17, height: 17, channels: 1)
        impulse.samples[8 * 17 + 8] = 1
        for (dx, dy) in [(0.0, 0.0), (0.4, -0.7), (1.3, 0.2), (-1.9, 1.5), (2.1, 0.0)] {
            let value = GeometryReference.sample(impulse, at: GeometryPoint(x: 8.5 + dx, y: 8.5 + dy))[0]
            #expect(abs(value - CatmullRom.kernel(dx) * CatmullRom.kernel(dy)) <= 1e-12, "offset \(dx),\(dy)")
        }
        // Outside the raster every tap is the edge texel.
        let outside = GeometryReference.sample(texture, at: GeometryPoint(x: -40, y: -40))
        for channel in 0..<3 { #expect(abs(outside[channel] - texture.clamped(0, 0, channel)) <= 1e-12) }
        #expect(GeometryReference.sample(texture, at: GeometryPoint(x: .nan, y: 3)) == [0, 0, 0], "no trap on a non-finite position")
        #expect(GeometryReference.sample(texture, at: GeometryPoint(x: .infinity, y: 3)) == [0, 0, 0])
    }

    // MARK: G-5 (CPU side), G-7

    @Test("G-5 (CPU), G-7: the Float64 reference equals the independent oracle on every fixture: color, coverage and the white compose")
    func referenceAgainstOracle() throws {
        #expect(fixtures.resample.count >= 11)
        for fixture in fixtures.resample {
            let plan = GeometryPlan(crop: try fixture.crop.values, sourceWidth: fixture.sourceWidth, sourceHeight: fixture.sourceHeight)
            let output = GeometryReference.resample(fixture.raster, plan: plan)
            #expect(output.color.width == fixture.width && output.color.height == fixture.height, "\(fixture.name)")
            #expect(output.color.samples.count == fixture.color.count && output.alpha.count == fixture.alpha.count, "\(fixture.name)")
            var worstColor = 0.0, worstAlpha = 0.0, worstComposed = 0.0
            for (found, expected) in zip(output.color.samples, fixture.color) { worstColor = max(worstColor, abs(found - expected)) }
            for (found, expected) in zip(output.alpha, fixture.alpha) { worstAlpha = max(worstAlpha, abs(found - expected)) }
            let composed = GeometryReference.composed(output)
            for (found, expected) in zip(composed.samples, fixture.composed) { worstComposed = max(worstComposed, abs(found - expected)) }
            #expect(worstColor <= 1e-9 && worstAlpha <= 1e-9 && worstComposed <= 1e-9, "\(fixture.name): \(worstColor) \(worstAlpha) \(worstComposed)")
            if fixture.opaque {
                #expect(output.alpha.allSatisfy { $0 == 1 } && composed.samples == output.color.samples, "\(fixture.name): no fill, no ramp")
            }
            if plan.crop.isFullFrame, plan.crop.angleHundredths == 0 {
                // A pure turn or flip is a permutation of the texels, bit for bit.
                let permuted = plan.crop.dihedral.apply(Array(0..<(fixture.sourceWidth * fixture.sourceHeight)), width: fixture.sourceWidth,
                                                        height: fixture.sourceHeight)
                for (pixel, source) in permuted.pixels.enumerated() {
                    for channel in 0..<3 {
                        #expect(output.color.samples[pixel * 3 + channel] == fixture.source[source * 3 + channel], "\(fixture.name) pixel \(pixel)")
                    }
                }
            }
        }
    }

    @Test("G-7: uncovered output is exactly the fill; the ramp is one output pixel wide; RGB under α = 0 never reaches the composed result")
    func fillAndRamp() throws {
        let source = s16Texture(width: 64, height: 48)
        let plan = GeometryPlan(crop: try CropValues(angleHundredths: 1000, constrain: false), sourceWidth: 64, sourceHeight: 48)
        let output = GeometryReference.resample(source, plan: plan)
        let composed = GeometryReference.composed(output)
        var uncovered = 0, ramp = 0, covered = 0
        for pixel in 0..<(output.color.width * output.color.height) {
            let alpha = output.alpha[pixel]
            if alpha == 0 {
                uncovered += 1
                for channel in 0..<3 { #expect(composed.samples[pixel * 3 + channel] == 1, "white, exactly") }
            } else if alpha == 1 {
                covered += 1
                for channel in 0..<3 { #expect(composed.samples[pixel * 3 + channel] == output.color.samples[pixel * 3 + channel]) }
            } else {
                ramp += 1
            }
        }
        #expect(uncovered > 50 && covered > 1500 && ramp > 20, "\(uncovered) \(covered) \(ramp)")
        // Down the first column the top edge of the photo is crossed almost at a right angle
        // (cos 10°), so the coverage goes from 0 to 1 within one or two pixels: the ramp is one
        // output pixel wide measured across the edge.
        let alphas = (0..<12).map { output.alpha[$0 * output.color.width] }
        let partial = alphas.filter { $0 > 0 && $0 < 1 }.count
        #expect(alphas.first == 0 && alphas.last == 1 && partial >= 1 && partial <= 2, "\(alphas)")
        // A different color under α = 0 changes nothing: poison the source corners' clamp region.
        var poisoned = output
        for pixel in 0..<poisoned.alpha.count where poisoned.alpha[pixel] == 0 {
            for channel in 0..<3 { poisoned.color.samples[pixel * 3 + channel] = 1e30 }
        }
        #expect(GeometryReference.composed(poisoned) == composed)
        #expect(GeometryFill.linearWhite == [1, 1, 1])
    }

    // MARK: G-6

    @Test("G-6: step response overshoot ≤ 8 % of the step (analytic 7.4 %) at 1.72°, 45° and scale 1.107; zone plate error reported")
    func stepAndZonePlate() {
        let size = 96
        var step = GeometryRaster(width: size, height: size, channels: 1)
        for y in 0..<size { for x in (size / 2)..<size { step.samples[y * size + x] = 1 } }
        let radius = Double(size) / 2
        func zone(_ x: Double, _ y: Double, _ maximum: Double) -> Double {
            0.5 + 0.5 * cos(Double.pi * maximum * ((x - radius) * (x - radius) + (y - radius) * (y - radius)) / radius)
        }
        var plates: [Double: GeometryRaster] = [:]
        for maximum in [0.25, 0.5] {
            var plate = GeometryRaster(width: size, height: size, channels: 1)
            for y in 0..<size { for x in 0..<size { plate.samples[y * size + x] = zone(Double(x) + 0.5, Double(y) + 0.5, maximum) } }
            plates[maximum] = plate
        }
        var rows: [[String: Any]] = []
        for (degrees, scale) in [(1.72, 1.0), (45.0, 1.0), (1.72, 1.107), (45.0, 1.107)] {
            let cosine = cos(degrees * .pi / 180), sine = sin(degrees * .pi / 180)
            var undershoot = 0.0, overshoot = 0.0
            var squared = [0.25: 0.0, 0.5: 0.0]
            var count = 0
            let window = 40
            for y in 0..<window {
                for x in 0..<window {
                    let dx = (Double(x) + 0.5 - Double(window) / 2) * scale, dy = (Double(y) + 0.5 - Double(window) / 2) * scale
                    for phase in [0.0, 0.13, 0.29, 0.5, 0.83] {
                        let point = GeometryPoint(x: radius + phase + cosine * dx - sine * dy, y: radius + 0.37 + sine * dx + cosine * dy)
                        let value = GeometryReference.sample(step, at: point)[0]
                        undershoot = max(undershoot, -value)
                        overshoot = max(overshoot, value - 1)
                    }
                    let point = GeometryPoint(x: radius + cosine * dx - sine * dy, y: radius + sine * dx + cosine * dy)
                    for maximum in [0.25, 0.5] {
                        let difference = GeometryReference.sample(plates[maximum]!, at: point)[0] - zone(point.x, point.y, maximum)
                        squared[maximum]! += difference * difference
                    }
                    count += 1
                }
            }
            let half = (squared[0.25]! / Double(count)).squareRoot(), nyquist = (squared[0.5]! / Double(count)).squareRoot()
            #expect(undershoot <= 0.08 && overshoot <= 0.08, "\(degrees)° × \(scale): \(undershoot) \(overshoot)")
            #expect(undershoot >= 0.05, "the ringing is the analytic 2/27, not hidden by a different kernel")
            // Regression bounds around the values the independent oracle's kernel gives.
            #expect(half <= 0.01 && nyquist <= 0.08, "\(degrees)° × \(scale): rms \(half) \(nyquist)")
            rows.append(["degrees": degrees, "scale": scale, "stepUndershoot": undershoot, "stepOvershoot": overshoot,
                         "zonePlateRMSHalfNyquist": half, "zonePlateRMSNyquist": nyquist])
        }
        writeS16Evidence("G-6-step-and-zone-plate.json", ["rows": rows, "analyticStepUndershoot": 2.0 / 27.0,
                                                           "note": "CPU Float64 reference of the kernel; scale 1.107 is the S17 local scale (hooks are identity in S16)"])
    }

    // MARK: The float32 kernel's precision argument

    @Test("The kernel's float32 arithmetic stays within 2e-4 px of the Float64 map across a 512 px tile at R7 size (anchored per tile); with lens maps (hook 5) every channel within 1e-6 px")
    func kernelPrecision() throws {
        let crops = [
            try CropValues(angleHundredths: 172, constrain: false),
            try CropValues(left: 100_000, top: 150_000, right: 800_000, bottom: 900_000, angleHundredths: -1300, aspect: .free, dihedral: .turns(1)),
            try CropValues(angleHundredths: 4500, dihedral: .turns(2, flipH: true), constrain: false),
        ]
        var worst = 0.0
        for crop in crops {
            let plan = GeometryPlan(crop: crop, sourceWidth: 6960, sourceHeight: 4640)
            let affine = plan.affine
            let bands = GeometryExportTiling.bands(outputWidth: plan.outputWidth, outputHeight: plan.outputHeight)
            for tile in [bands[0][0], bands[bands.count / 2][bands[0].count / 2], bands[bands.count - 1][bands[0].count - 1]] {
                let uniforms = GeometryKernelUniforms(
                    affine: affine, anchor: GeometryExportTiling.anchor(of: tile), outputHeight: plan.outputHeight, surfaceWidth: 6960,
                    surfaceHeight: 4640, imageOriginX: 0, imageOriginY: 0, imageHeight: 4640, opaque: plan.isOpaque
                )
                #expect(uniforms.anchor.allSatisfy { $0 == $0.rounded() }, "the anchor and its base texel are integers, exact in float32")
                #expect(uniforms.frac[0] >= 0 && uniforms.frac[0] <= 1 && uniforms.frac[1] >= 0 && uniforms.frac[1] <= 1)
                for y in stride(from: tile.y, to: tile.maxY, by: 37) {
                    for x in stride(from: tile.x, to: tile.maxX, by: 37) {
                        let kernel = uniforms.kernelSample(outputX: Float(x) + 0.5, outputY: Float(y) + 0.5)
                        let exact = affine.source(GeometryPoint(x: Double(x) + 0.5, y: Double(y) + 0.5))
                        let kernelX = Double(kernel.tapX) + Double(kernel.fx) + 0.5, kernelY = Double(kernel.tapY) + Double(kernel.fy) + 0.5
                        worst = max(worst, abs(kernelX - exact.x), abs(kernelY - exact.y))
                        #expect(kernel.fx >= 0 && kernel.fx <= 1 && kernel.fy >= 0 && kernel.fy <= 1)
                    }
                }
            }
        }
        #expect(worst < 2e-4, "\(worst) px")
        // The split matrix (exact products; batch B1-C): a few float32 ulps of one pixel, not an ulp of the offset.
        #expect(worst < 1e-6, "\(worst) px")
        // Without the anchor the same arithmetic at 7,000 px would be an order worse: the reason for it.
        let plan = GeometryPlan(crop: crops[0], sourceWidth: 6960, sourceHeight: 4640)
        let far = GeometryKernelUniforms(affine: plan.affine, anchor: GeometryPoint(x: 0, y: 0), outputHeight: plan.outputHeight, surfaceWidth: 6960,
                                         surfaceHeight: 4640, imageOriginX: 0, imageOriginY: 0, imageHeight: 4640, opaque: false)
        let sample = far.kernelSample(outputX: 6959.5, outputY: 4639.5)
        let exact = plan.affine.source(GeometryPoint(x: 6959.5, y: 4639.5))
        let farError = max(abs(Double(sample.tapX) + Double(sample.fx) + 0.5 - exact.x), abs(Double(sample.tapY) + Double(sample.fy) + 0.5 - exact.y))
        #expect(farError < 4e-3, "still under the brief's 1e-3 px order, but \(farError) px; tiles and views anchor near themselves")
        // Batch B1-H follow-up (lens-df): the same crops and tiles with hook 5 — the S17b fixtures' lens maps, S17c's
        // mode 8 (alone and with a profile distortion) and one lens + perspective case — every channel against the
        // Float64 map (`plan.sourcePoint`, `plan.hooks.channelPoints`). The line is B1-C's: under 1e-6 px.
        var worstLens = 0.0
        var lensRows: [[String: Any]] = []
        for lensCase in try Self.lensPrecisionCases() {
            var caseWorst = 0.0, compared = 0, fill = 0
            for crop in crops {
                let plan = GeometryPlan(crop: crop, perspective: lensCase.perspective, lens: lensCase.lens, sourceWidth: lensCase.width,
                                        sourceHeight: lensCase.height)
                #expect(plan.hooks.hasLens, "\(lensCase.name): a lens map")
                let bands = GeometryExportTiling.bands(outputWidth: plan.outputWidth, outputHeight: plan.outputHeight)
                for tile in [bands[0][0], bands[bands.count / 2][bands[0].count / 2], bands[bands.count - 1][bands[0].count - 1]] {
                    let uniforms = Self.lensKernelUniforms(plan: plan, anchor: GeometryExportTiling.anchor(of: tile))
                    for y in stride(from: tile.y, to: tile.maxY, by: 37) {
                        for x in stride(from: tile.x, to: tile.maxX, by: 37) {
                            let q = GeometryPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)
                            let green = plan.sourcePoint(output: q)
                            let model = Self.lensKernelPositions(uniforms, outputX: Float(x) + 0.5, outputY: Float(y) + 0.5)
                            guard green.x.isFinite, green.y.isFinite else {
                                #expect(model == nil, "\(lensCase.name): the kernel writes fill where the map is behind the camera")
                                fill += 1
                                continue
                            }
                            let model3 = try #require(model, "\(lensCase.name): the kernel samples where the map is finite (\(x), \(y))")
                            let truth = plan.hooks.channelPoints(green: green)
                            for (mine, exact) in zip(model3, [truth.red, truth.green, truth.blue]) {
                                caseWorst = max(caseWorst, abs(mine.x - exact.x), abs(mine.y - exact.y))
                            }
                            compared += 1
                        }
                    }
                }
            }
            #expect(compared > 100, "\(lensCase.name): \(compared) points")
            worstLens = max(worstLens, caseWorst)
            lensRows.append(["case": lensCase.name, "worstPixels": caseWorst, "compared": compared, "fill": fill])
            // B1-C's line, every channel, every case.
            #expect(caseWorst < 1e-6, "\(lensCase.name): \(caseWorst) px")
        }
        writeS16Evidence("kernel-precision.json", ["worstTileAnchoredPixels": worst, "originAnchoredAt7000Pixels": farError,
                                                   "lens": ["worstPixels": worstLens, "line": 1e-6, "rows": lensRows]])
    }

    /// The hook-5 cases of the precision test: S17b's fixtures (`lens-fixtures.json`), S17c's estimate (mode 8, alone
    /// and with a profile distortion) and the 17-40 fixture with TCA under a homography.
    struct LensPrecisionCase {
        let name: String
        let lens: LensCorrectionValues
        let perspective: PerspectiveValues
        let width: Int
        let height: Int
    }

    static func lensPrecisionCases() throws -> [LensPrecisionCase] {
        let root = try S17bLensImagingTests.json("lens-fixtures.json")
        let cases = try #require(root["cases"] as? [[String: Any]])
        var result: [LensPrecisionCase] = []
        func fixture(_ id: String) throws -> (LensCorrectionValues, Int, Int) {
            let object = try #require(cases.first { $0["id"] as? String == id })
            return (try S17bLensImagingTests.lens(object), Int(try S17bLensParams.number(object["width"])), Int(try S17bLensParams.number(object["height"])))
        }
        for id in ["ptlens-40mm-r7", "tca-poly3", "acm-r7-k", "acm-r7-o6", "manual-distortion+100", "orientation-6-center"] {
            let (lens, width, height) = try fixture(id)
            result.append(LensPrecisionCase(name: id, lens: lens, perspective: .identity, width: width, height: height))
        }
        // S17c (S17cAutoCAEstimatorTests.kernelPrecision): the estimate alone and with the synthetic 17-40's distortion.
        let estimate = try CAAutoResolution(status: .estimated, c1R: 0.0019, c3R: -0.0012, c1B: -0.0016, c3B: 0.0018)
        let reference = try LensProfileReference(calibAspect: 1.5, calibCrop: 1.6, key: "Synthetic|Synthetic 17-40", mountRelation: .native,
                                                 name: "Synthetic 17-40", source: .lensfun, sourceVersion: String(repeating: "0", count: 40))
        let resolution = try LensProfileResolution(centerX: 0.08, centerY: -0.05, distortion: .ptlens(a: -0.00254, b: 0.02191, c: -0.00049),
                                                   tca: .linear(red: 1.0003, blue: 0.9997), vignetting: nil, flags: [], imageCrop: 1.613,
                                                   orientation: .up, realFocal: 40)
        let profile = try LensProfileValues(enabled: true, profile: reference, resolved: resolution)
        result.append(LensPrecisionCase(name: "auto-ca-mode-8", lens: LensCorrectionValues(caAuto: CAAutoValues(enabled: true, resolved: estimate)),
                                        perspective: .identity, width: 6960, height: 4640))
        result.append(LensPrecisionCase(name: "auto-ca-mode-8+distortion",
                                        lens: LensCorrectionValues(profile: profile, caAuto: CAAutoValues(enabled: true, resolved: estimate)),
                                        perspective: .identity, width: 6960, height: 4640))
        // ADR-131 (OP-CA-AUTO-1 v2): mode 8 with the channel translations (R1.zw, B0.xy), alone and with the distortion.
        let translated = try CAAutoResolution(status: .estimated, c1R: 0.0019, c3R: -0.0012, c1B: -0.0016, c3B: 0.0018, txR: 0.83, tyR: -0.41,
                                              txB: -0.58, tyB: 0.97)
        result.append(LensPrecisionCase(name: "auto-ca-v2-mode-8+translation",
                                        lens: LensCorrectionValues(caAuto: CAAutoValues(enabled: true, resolved: translated)),
                                        perspective: .identity, width: 6960, height: 4640))
        result.append(LensPrecisionCase(name: "auto-ca-v2-mode-8+translation+distortion",
                                        lens: LensCorrectionValues(profile: profile, caAuto: CAAutoValues(enabled: true, resolved: translated)),
                                        perspective: .identity, width: 6960, height: 4640))
        // Hook 4 then hook 5: S16b's precision homography with the 17-40 fixture's distortion and TCA.
        let (tca, width, height) = try fixture("tca-poly3")
        let perspective = try PerspectiveValues(vertical: -60, horizontal: 35, rotateTenths: 25, aspect: 20, scale: 120, xTenths: -125, yTenths: 80)
        result.append(LensPrecisionCase(name: "tca-poly3+perspective", lens: tca, perspective: perspective, width: width, height: height))
        return result
    }

    /// The kernel's uniforms for `plan` on its full-resolution source, anchored at `anchor` (affine or projective, then hook 5).
    static func lensKernelUniforms(plan: GeometryPlan, anchor: GeometryPoint) -> GeometryKernelUniforms {
        let base: GeometryKernelUniforms
        if let matrix = plan.projective {
            base = GeometryKernelUniforms(projective: matrix, anchor: anchor, outputWidth: plan.outputWidth, outputHeight: plan.outputHeight,
                                          surfaceWidth: plan.sourceWidth, surfaceHeight: plan.sourceHeight, imageOriginX: 0, imageOriginY: 0,
                                          imageHeight: plan.sourceHeight, opaque: plan.isOpaque)
        } else {
            base = GeometryKernelUniforms(affine: plan.affine, anchor: anchor, outputHeight: plan.outputHeight, surfaceWidth: plan.sourceWidth,
                                          surfaceHeight: plan.sourceHeight, imageOriginX: 0, imageOriginY: 0, imageHeight: plan.sourceHeight,
                                          opaque: plan.isOpaque)
        }
        return base.withLens(plan: plan, surfaceWidth: plan.sourceWidth, surfaceHeight: plan.sourceHeight)
    }

    /// The kernel model's red, green and blue sample positions (surface pixels) for an output pixel centre; nil: fill.
    /// ``GeometryKernelUniforms/resampleModel(outputX:outputY:)`` is `trGeometryResample` statement for statement.
    static func lensKernelPositions(_ uniforms: GeometryKernelUniforms, outputX: Float, outputY: Float) -> [GeometryPoint]? {
        guard let sample = uniforms.resampleModel(outputX: outputX, outputY: outputY) else { return nil }
        return [sample.red, sample.green, sample.blue].map {
            GeometryPoint(x: Double($0.tapX) + Double($0.fx) + 0.5, y: Double($0.tapY) + Double($0.fy) + 0.5)
        }
    }

    // MARK: G-1 and the graph slot

    @Test("G-1: identity and tool-state-only crops compile to no node and return the input object; a crop compiles to one geometry node, last")
    func graphSlot() throws {
        let image = Pixels.image([0.1, 0.2, 0.3, 1, 0.4, 0.5, 0.6, 1], width: 2, colorSpace: nil)
        let toolState = [CropValues.identity, try CropValues(aspect: .ratio(width: 4, height: 5)), try CropValues(aspect: .free, constrain: false)]
        for crop in toolState {
            let values = DevelopValues(crop: crop)
            #expect(DevelopGraph.nodes(values).isEmpty && DevelopGraph.compile(values).allSatisfy { $0.node == nil })
            #expect(try DevelopGraph.apply(values, to: image) === image, "an exact bypass: bytes equal the pre-S16 render")
            let staged = try DevelopGraph.applyStages(values, to: image, surface: nil, anchor: nil)
            #expect(staged.image === image && staged.coverage == nil && staged.plan == nil && staged.outputSize == nil)
            #expect(caughtPhotoError { try DevelopGraph.preflight(values, kernels: nil) }?.code == nil)
        }
        let crop = try CropValues(angleHundredths: 172, dihedral: .turns(1))
        let tone = try BasicToneValues(contrast: 12)
        let values = DevelopValues(exposure: .clamping(hundredths: 37), basicTone: tone, crop: crop)
        #expect(DevelopGraph.nodes(values) == [.exposure(hundredths: 37), .basicTone(tone), .geometry(crop)])
        let compiled = DevelopGraph.compile(values)
        #expect(compiled[GraphSlot.geometry.rawValue].slot == .geometry && compiled[GraphSlot.geometry.rawValue].node == .geometry(crop))
        #expect(compiled.filter { $0.node != nil }.map(\.slot) == [.exposure, .basicTone, .geometry])
        // Never a skipped crop: without the geometry kernels the render and the preflight fail, typed.
        let onlyCrop = DevelopValues(crop: crop)
        #expect(caughtPhotoError { _ = try DevelopGraph.apply(onlyCrop, to: image) }?.code == .resourceUnavailable)
        #expect(caughtPhotoError { try DevelopGraph.preflight(onlyCrop, kernels: nil) }?.code == .resourceUnavailable)
        let custom = PhotoError(.unsupportedOperation, safeDiagnostic: "custom")
        let refused = caughtPhotoError { try DevelopGraph.preflight(onlyCrop, kernels: nil, kernelError: custom) }
        #expect(refused?.code == .unsupportedOperation && refused?.safeDiagnostic == "custom", "the caller's own error is thrown")
    }

    @Test("Surfaces: a whole image, a fit buffer and a 100 % region describe the same source to the plan")
    func surfaces() throws {
        let whole = GeometrySurface.whole(imageWidth: 6960, imageHeight: 4640)
        #expect(whole.sourceWidth == 6960 && whole.surfaceWidth == 6960 && whole.originX == 0 && whole.imageHeight == 4640)
        let fit = GeometrySurface.whole(imageWidth: 1740, imageHeight: 1160, sourceWidth: 6960, sourceHeight: 4640)
        #expect(fit.sourceWidth == 6960 && fit.surfaceWidth == 1740 && fit.imageWidth == 1740)
        let crop = try CropValues(left: 250_000, top: 250_000, right: 750_000, bottom: 750_000, aspect: .free, dihedral: .turns(1))
        let plan = fit.plan(for: crop)
        #expect(plan.outputWidth == 2320 && plan.outputHeight == 3480, "the plan is in full-resolution pixels")
        let fitSize = plan.surfaceOutputSize(surfaceWidth: fit.surfaceWidth, surfaceHeight: fit.surfaceHeight)
        #expect(fitSize.width == 580 && fitSize.height == 870, "the fit render writes the crop at the fit surface's scale")
    }

    // MARK: Export tiling (C16-11)

    @Test("Export tiling: 512 × 512 output tiles partition the output band by band; the R7 graph-phase estimate is under 0.8 GB")
    func exportTiling() throws {
        #expect(GeometryExportTiling.tileSize == 512 && ExportLimits.bandRows == 512)
        for (width, height) in [(6663, 4442), (512, 512), (513, 1), (1, 1025), (4640, 6960)] {
            let bands = GeometryExportTiling.bands(outputWidth: width, outputHeight: height)
            #expect(bands.count == (height + 511) / 512, "\(width)x\(height)")
            var area = 0, nextRow = 0
            for band in bands {
                #expect(band.count == (width + 511) / 512)
                var nextColumn = 0
                for tile in band {
                    #expect(tile.x == nextColumn && tile.y == nextRow && tile.width <= 512 && tile.height <= 512 && tile.height == band[0].height)
                    nextColumn += tile.width
                    area += tile.width * tile.height
                    let anchor = GeometryExportTiling.anchor(of: tile)
                    #expect(anchor.x == anchor.x.rounded() && Int(anchor.x) >= tile.x && Int(anchor.x) <= tile.maxX
                        && Int(anchor.y) >= tile.y && Int(anchor.y) <= tile.maxY)
                }
                #expect(nextColumn == width)
                nextRow += band[0].height
            }
            #expect(nextRow == height && area == width * height)
        }
        #expect(GeometryExportTiling.bands(outputWidth: 0, outputHeight: 10).isEmpty)

        var rows: [[String: Any]] = []
        for (name, crop) in [
            ("turn", try CropValues(dihedral: .turns(1))),
            ("straighten-1.72", CropEditing.setAngle(172, in: CropValues.identity.with(constrain: true), sourceWidth: 6960, sourceHeight: 4640)),
            ("rotate-45-fill", try CropValues(angleHundredths: 4500, constrain: false)),
        ] {
            let plan = GeometryPlan(crop: crop, sourceWidth: 6960, sourceHeight: 4640)
            let estimate = GeometryExportTiling.estimate(plan: plan, bitDepth: 16)
            #expect(estimate.surfaceBytes == 6960 * 4640 * 16 && estimate.rasterBytes == plan.outputWidth * plan.outputHeight * 6)
            #expect(estimate.bandBytes == plan.outputWidth * 512 * 16)
            #expect(estimate.tileIntermediateBytes <= 20_000_000, "\(name): \(estimate.largestTileSource)")
            #expect(estimate.graphPhaseBytes < 800_000_000, "\(name): \(estimate.graphPhaseBytes)")
            #expect(estimate.largestTileSource.width <= 740 && estimate.largestTileSource.height <= 740, "a tile never needs a full-width band")
            rows.append(["case": name, "surfaceBytes": estimate.surfaceBytes, "rasterBytes": estimate.rasterBytes, "bandBytes": estimate.bandBytes,
                         "tileIntermediateBytes": estimate.tileIntermediateBytes, "graphPhaseBytes": estimate.graphPhaseBytes,
                         "largestTileSource": estimate.largestTileSource.description])
        }
        let eightBit = GeometryExportTiling.estimate(plan: GeometryPlan(crop: try CropValues(dihedral: .turns(1)), sourceWidth: 6960, sourceHeight: 4640), bitDepth: 8)
        #expect(eightBit.rasterBytes == 6960 * 4640 * 3)
        writeS16Evidence("export-tile-estimate.json", ["rows": rows, "status": "estimate; the measurement is phase 2"])
    }

    // MARK: Histogram and thumbnails

    @Test("The histogram counts covered pixels only (α ≥ ½), with their own colors: the white fill is not part of the photo")
    func coverageWeightedHistogram() {
        // Premultiplied (α·rgb, α): one covered mid-gray pixel, one half-covered, one uncovered, one barely covered.
        let rgba: [Float] = [0.18, 0.18, 0.18, 1, 0.09, 0.09, 0.09, 0.5, 0, 0, 0, 0, 0.018, 0.018, 0.018, 0.1]
        let weighted = HistogramBinner.histogram(rgba: rgba, width: 4, height: 1, coverageWeighted: true)
        #expect(weighted.sampleCount == 2 && weighted.red.reduce(0, +) == 2)
        #expect(weighted.red[HistogramBinner.bin(0.18)] == 2, "the half-covered pixel is binned at its own color, not at half of it")
        #expect(weighted.shadowClippedPixels == 0 && weighted.highlightClippedPixels == 0, "uncovered pixels are neither black nor white")
        let plain = HistogramBinner.histogram(rgba: rgba, width: 4, height: 1)
        #expect(plain.sampleCount == 4 && plain.shadowClippedPixels == 1, "the default is unchanged")
    }

    static func bitmap(width: Int, height: Int, _ color: (Int, Int) -> (UInt8, UInt8, UInt8)) throws -> CGImage {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let value = color(x, y)
                bytes[(y * width + x) * 4] = value.0
                bytes[(y * width + x) * 4 + 1] = value.1
                bytes[(y * width + x) * 4 + 2] = value.2
            }
        }
        let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        return try #require(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
                                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider, decode: nil,
                                    shouldInterpolate: false, intent: .defaultIntent))
    }

    static func pixels(_ image: CGImage) throws -> [UInt8] {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        try bytes.withUnsafeMutableBytes { raw in
            let context = try #require(CGContext(data: raw.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                                                 bytesPerRow: image.width * 4, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return bytes
    }

    @Test("Thumbnails: the camera-preview tier applies turns, flip, crop and angle as a labeled approximation, never the unrotated frame")
    func previewApproximation() throws {
        #expect(GeometryPreviewApproximation.label == "camera preview, crop approximated")
        // Four flat quadrants: red (top-left), green (top-right), blue (bottom-left), gray (bottom-right).
        let quadrants = try Self.bitmap(width: 40, height: 20) { x, y in
            x < 20 ? (y < 10 ? (220, 30, 30) : (30, 30, 220)) : (y < 10 ? (30, 200, 30) : (128, 128, 128))
        }
        #expect(GeometryPreviewApproximation.apply(.identity, to: quadrants) === quadrants)
        #expect(GeometryPreviewApproximation.apply(try CropValues(aspect: .free, constrain: false), to: quadrants) === quadrants, "tool state changes no pixel")
        func color(_ image: CGImage, _ bytes: [UInt8], _ x: Int, _ y: Int) -> [Int] {
            (0..<3).map { Int(bytes[(y * image.width + x) * 4 + $0]) }
        }
        func isNear(_ a: [Int], _ b: [Int]) -> Bool { zip(a, b).allSatisfy { abs($0 - $1) <= 6 } }
        // One clockwise quarter turn: 20 × 40, the blue quadrant (bottom-left) is now at the top-left.
        let turned = try #require(GeometryPreviewApproximation.apply(try CropValues(dihedral: .turns(1)), to: quadrants))
        let turnedBytes = try Self.pixels(turned)
        #expect(turned.width == 20 && turned.height == 40)
        #expect(isNear(color(turned, turnedBytes, 5, 10), [30, 30, 220]) && isNear(color(turned, turnedBytes, 15, 10), [220, 30, 30]))
        #expect(isNear(color(turned, turnedBytes, 5, 30), [128, 128, 128]) && isNear(color(turned, turnedBytes, 15, 30), [30, 200, 30]))
        // A horizontal flip exchanges left and right.
        let flipped = try #require(GeometryPreviewApproximation.apply(try CropValues(dihedral: .turns(0, flipH: true)), to: quadrants))
        let flippedBytes = try Self.pixels(flipped)
        #expect(flipped.width == 40 && isNear(color(flipped, flippedBytes, 5, 5), [30, 200, 30]) && isNear(color(flipped, flippedBytes, 35, 15), [30, 30, 220]))
        // A crop of the right half keeps only green and gray.
        let cropped = try #require(GeometryPreviewApproximation.apply(try CropValues(left: 500_000, aspect: .free), to: quadrants))
        let croppedBytes = try Self.pixels(cropped)
        #expect(cropped.width == 20 && cropped.height == 20)
        #expect(isNear(color(cropped, croppedBytes, 10, 4), [30, 200, 30]) && isNear(color(cropped, croppedBytes, 10, 16), [128, 128, 128]))
        // A rotation without Constrain shows white in the corners and the photo in the middle.
        let rotated = try #require(GeometryPreviewApproximation.apply(try CropValues(angleHundredths: 2000, constrain: false), to: quadrants))
        let rotatedBytes = try Self.pixels(rotated)
        #expect(rotated.width == 40 && rotated.height == 20 && isNear(color(rotated, rotatedBytes, 0, 0), [255, 255, 255]))
        #expect(isNear(color(rotated, rotatedBytes, 39, 19), [255, 255, 255]) && !isNear(color(rotated, rotatedBytes, 12, 8), [255, 255, 255]))
    }
}
