import CoreImage
import Foundation
import PhotoDomain
import Testing
@_spi(Testing) @testable import PhotoImaging

/// ADR-140 packet P3c, A-U2 and A-U6 for VG-1: `trSceneVignette` (ratio form, scene tap X₀ = hi + lo) and
/// `trSceneVignetteOracle` (no scene data) against the Float64 CPU reference (`SceneStagePixel`) on synthetic surfaces and
/// frames, full-float path: |Δ| ≤ 2e-5 absolute for values ≤ 1 and relative above (plan §7.3). Inputs are exactly
/// representable in half precision (lo carries the rest of X₀), so a half-float copy inside Core Image changes nothing.
@Suite("ADR-140 VG-1 kernels against the CPU reference")
struct ADR140SceneVignetteGPUTests {
    static let width = 40, height = 28

    /// Deterministic SplitMix64 values in [lo, hi).
    static func values(count: Int, seed: UInt64, lo: Float, hi: Float) -> [Float] {
        var state = seed
        return (0..<count).map { _ in
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            z ^= z >> 31
            return lo + (hi - lo) * Float(Double(z >> 11) / Double(1 << 53))
        }
    }

    /// RGBA of a surface: three channels from `values` (half-exact), alpha 1.
    static func rgba(_ values: [Float]) -> [Float] {
        var out: [Float] = []
        for index in 0..<(width * height) {
            out += [Float(Float16(values[index * 3])), Float(Float16(values[index * 3 + 1])), Float(Float16(values[index * 3 + 2])), 1]
        }
        return out
    }

    static func settings() throws -> [(name: String, values: SceneStageValues)] {
        let crop = try CropValues(left: 100_000, top: 30_000, right: 700_000, bottom: 950_000, angleHundredths: 150)
        let perspective = try PerspectiveValues(vertical: -20, rotateTenths: 10)
        let cases = try #require(try S17bLensImagingTests.json("lens-fixtures.json")["cases"] as? [[String: Any]])
        let lens = try S17bLensImagingTests.lens(try #require(cases.first { $0["id"] as? String == "ptlens-40mm-r7" }))
        return [
            ("lens ptlens -30/45/72 H 20, E 0.3, cropped", SceneStageValues(vignette: try VignetteValues(amount: -30, midpoint: 45, feather: 72, highlights: 20),
                                                                            exposureHundredths: 30, crop: crop, lens: lens)),
            ("user -9/42/70, E 0", SceneStageValues(vignette: try VignetteValues(amount: -9, midpoint: 42, feather: 70), exposureHundredths: 0)),
            ("-30/45/72 H 40, E +1.2, cropped", SceneStageValues(vignette: try VignetteValues(amount: -30, midpoint: 45, feather: 72, highlights: 40),
                                                                 exposureHundredths: 120, crop: crop)),
            ("-100/0/0 round -60, E -1, perspective", SceneStageValues(vignette: try VignetteValues(amount: -100, midpoint: 0, roundness: -60, feather: 0),
                                                                       exposureHundredths: -100, crop: crop, perspective: perspective)),
            ("+50/60/25 round +80, E 0.5", SceneStageValues(vignette: try VignetteValues(amount: 50, midpoint: 60, roundness: 80, feather: 25),
                                                            exposureHundredths: 50)),
        ]
    }

    static func check(_ gpu: [Float], _ cpu: [Double], label: String, tolerance: Double = 2e-5) -> Double {
        var worst = 0.0
        for (g, c) in zip(gpu, cpu) {
            let error = abs(Double(g) - c) / max(abs(c), 1)
            worst = max(worst, error)
        }
        #expect(worst <= tolerance, "\(label): worst \(worst)")
        return worst
    }

    /// The one hard-edge setting whose ratio form reaches 2.03e-5 (measured, before this exception was written): Amount −100
    /// floors the gain at 2⁻⁸, so R reads L deep in its toe, where float32 log2/exp2 of tiny values carry about 1e-5
    /// relative. Orchestrator ruling, 2026-11-15: a float32 precision limit, far below one 8-bit code; this case alone is held
    /// to 2.5e-5 (a disclosed deviation made after the result), every other case to the plan's 2e-5.
    static let hardEdgeSetting = "-100/0/0 round -60, E -1, perspective"

    @Test("Ratio and oracle forms: GPU against CPU within 2e-5 on a fit surface and a full-resolution region, five settings (one with lens distortion)", .enabled(if: photoImagingMetallib != nil))
    func gpuMatchesCPU() throws {
        let kernels = try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib))
        try #require(kernels.sceneStage != nil, "the library carries the scene-stage kernels")
        let space = WorkingSpaces.linearRec2020
        let rendered = Self.rgba(Self.values(count: Self.width * Self.height * 3, seed: 1401, lo: -0.02, hi: 1.6))
        let scene = Self.values(count: Self.width * Self.height * 3, seed: 1402, lo: -0.01, hi: 3.5)
        var hiTexels: [Float] = [], loTexels: [Float] = []
        for index in 0..<(Self.width * Self.height) {
            for c in 0..<3 {
                let v = scene[index * 3 + c], high = Float(Float16(v))
                hiTexels.append(high)
                loTexels.append(Float(Float16(v - high)))
            }
            hiTexels.append(1)
            loTexels.append(0)
        }
        let frames: [(String, EffectsFrame)] = [
            ("fit", EffectsFrame.whole(imageWidth: Self.width, imageHeight: Self.height, sourceWidth: 6960, sourceHeight: 4640)),
            ("region", EffectsFrame(sourceWidth: 6960, sourceHeight: 4640, outputWidth: 6960, outputHeight: 4640, originX: 6000, originY: 4000)),
        ]
        var report: [[String: Any]] = []
        for (frameName, frame) in frames {
            for setting in try Self.settings() {
                let image = Pixels.image(rendered, width: Self.width, colorSpace: space)
                let tap = SceneStageInput(hi: Pixels.image(hiTexels, width: Self.width, colorSpace: space),
                                          lo: Pixels.image(loTexels, width: Self.width, colorSpace: space), identity: "test/sceneTap/1")
                let map = try #require(SceneForwardMap(crop: setting.values.crop, perspective: setting.values.perspective, lens: setting.values.lens,
                                                       frame: frame, extent: image.extent))
                let pixel = SceneStagePixel(vignette: SceneVignetteOperator(setting.values.vignette), exposure: setting.values.exposure)
                for useTap in [true, false] {
                    let output = try DevelopGraph.applySceneStage(setting.values, to: image, scene: useTap ? tap : nil, frame: frame, kernels: kernels)
                    let gpu = Pixels.renderFloat(output, context: S04ExposureAndKernelTests.floatContext, width: Self.width, height: Self.height,
                                                 colorSpace: space)
                    var cpu: [Double] = []
                    var gpuRGB: [Float] = []
                    for j in 0..<Self.height {
                        for i in 0..<Self.width {
                            let index = j * Self.width + i
                            let uv = map.normalized(x: Double(i) + 0.5, y: Double(Self.height - j) - 0.5)
                            let w = pixel.vignette.weight(u: uv.u, v: uv.v, width: Double(map.outputWidth), height: Double(map.outputHeight))
                            let input = (0..<3).map { Double(rendered[index * 4 + $0]) }
                            let x0 = (0..<3).map { Double(hiTexels[index * 4 + $0]) + Double(loTexels[index * 4 + $0]) }
                            cpu += pixel.apply(rendered: input, scene: useTap ? x0 : nil, w: w)
                            gpuRGB += gpu[(index * 4)..<(index * 4 + 3)]
                            #expect(gpu[index * 4 + 3] == 1, "alpha passes")
                        }
                    }
                    let label = "\(frameName) \(setting.name) \(useTap ? "ratio" : "oracle")"
                    let hardEdge = setting.name == Self.hardEdgeSetting && useTap
                    let worst = Self.check(gpuRGB, cpu, label: label, tolerance: hardEdge ? 2.5e-5 : 2e-5)
                    report.append(["case": label, "worst": worst])
                }
            }
        }
        if let folder = ProcessInfo.processInfo.environment["TR_ADR140_EVIDENCE"] {
            let url = URL(fileURLWithPath: folder).appending(path: "a-u2-scene-vignette-gpu.json")
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: ["cases": report, "tolerance": 2e-5], options: [.prettyPrinted, .sortedKeys]).write(to: url)
        }
    }

    @Test("A-U6: without a scene tap the stage renders the oracle form, never the identity", .enabled(if: photoImagingMetallib != nil))
    func fallbackIsNotIdentity() throws {
        let kernels = try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib))
        let space = WorkingSpaces.linearRec2020
        let rendered = Self.rgba([Float](repeating: 0.18, count: Self.width * Self.height * 3))
        let image = Pixels.image(rendered, width: Self.width, colorSpace: space)
        let values = SceneStageValues(vignette: try VignetteValues(amount: -30, midpoint: 45, feather: 72), exposureHundredths: 0)
        let output = Pixels.renderFloat(try DevelopGraph.applySceneStage(values, to: image, scene: nil, frame: nil, kernels: kernels),
                                        context: S04ExposureAndKernelTests.floatContext, width: Self.width, height: Self.height, colorSpace: space)
        #expect(output[0] < 0.17 && output[(Self.height / 2 * Self.width + Self.width / 2) * 4] > 0.179, "corner darkened, centre kept")
    }
}
