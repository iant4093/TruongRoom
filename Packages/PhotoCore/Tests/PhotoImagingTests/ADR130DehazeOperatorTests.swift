import CoreImage
import Foundation
import Testing
import PhotoContracts
import PhotoDomain
import PhotoParsers
@testable import PhotoImaging

// ADR-130 Dehaze (`dehaze` v1, card 5's H-c / N-b; approximate — not matching Lightroom): the golden check against the
// lab's frozen Float64 reference, tiling, the processor path and the identity.
//
// GOLDENS. Lab hand-off the private feasibility lab (manifest.json; made
// by run/golden5.py from the frozen card-5/4/3/2 code) — regenerated in graph-v3 slot order and found bit-identical
// (`e-dehaze-v3order-2026-11-08/RESULT.md`). Inputs are the public step-0 analysis images
// (`q06-e-db-step0-2026-10-02/analysis/{pb14,HI-51748,PR-46225}.rgb.f32`, 1024 × 683 Float32 linear Rec.2020), used as the
// render image and as the analysis image, detail units at long edge 1024. The inputs are not redistributable (the repo
// goes public), so they are read from the lab in place and never committed: without the lab (`TR_DEHAZE_LAB`, else the
// checkout's own lab folder) the golden tests are skipped and must be reported NOT RUN.
//
// INPUT AVAILABILITY (2026-11-14). The step-0 `*.rgb.f32` files were deleted by a disk clean-up; an input is accepted
// only when its sha256 equals the one its golden manifest records. pb14 is read from its byte-identical copy
// (`e-dehaze-v3order-2026-11-08/inputs/pb14.rgb.f32`) and checked against the ORIGINAL card-7 goldens. HI-51748 and
// PR-46225 have no exact copy (a re-decode gives other bytes), so they are checked against the REGENERATED goldens of
// `e-dehaze-v3order-2026-11-08/goldens-redecode/`: the same frozen lab code on re-decoded inputs (its README; not the
// card-7 bytes). The test and its evidence name each image's source ("card-7" or "redecode").
//
// WHEN THE LAB IS MISSING. The lab is outside the repository. Lab paths this suite needs (protect them from clean-ups):
//   e-dehaze-card7-2026-11-03/goldens/            manifest.json (θ, pb14's goldens) and the pb14 crops
//   e-dehaze-v3order-2026-11-08/inputs/           pb14.rgb.f32 (the exact original input)
//   e-dehaze-v3order-2026-11-08/goldens-redecode/ manifest.json, HI-51748 / PR-46225 inputs and crops
// - No lab at all (a clone of the public repository): every lab-bound test here is SKIPPED with the message
//   `DehazeLab.skipMessage` (Swift Testing reports it as skipped, never as passed); report it NOT RUN.
// - Lab present but an image has no input with its manifest's sha256: the golden test RECORDS AN ISSUE for that image
//   ("NOT RUN"), and the tiling and processor tests fail at their `#require`. Never a silent pass.
//
// TOLERANCES (IMPLEMENTATION-NOTES, "proposed tolerance for a Float32 port", adopted here unchanged for this Float64
// implementation): per pixel |ΔL_app − ΔL_ref| ≤ 1e-3 EV on the two 64 × 64 crops of every run; run statistics (mean |ΔL|,
// its 5th/50th/95th percentiles with numpy's linear interpolation, mean ΔL_c, ΔL_d, ΔL_h and the mean output RGB) within
// 1e-4. Scene statistics P, h, Qmed and B's mean are reported, and must agree within 1e-6.

enum DehazeLab {
    /// The lab root `…/the private feasibility lab, or nil.
    static let root: URL? = {
        let fm = FileManager.default
        if let path = ProcessInfo.processInfo.environment["TR_DEHAZE_LAB"], fm.fileExists(atPath: path) { return URL(fileURLWithPath: path) }
        // Tests/PhotoImagingTests/<file> → Packages/PhotoCore → checkout root; a worktree under TestWork/ sits two levels deeper.
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        for candidate in [url, url.deletingLastPathComponent().deletingLastPathComponent()] {
            let lab = candidate.appending(path: "Photo Editor Feasibility Tests/2026-09-27")
            if fm.fileExists(atPath: lab.appending(path: "e-dehaze-card7-2026-11-03/goldens/manifest.json").path) { return lab }
        }
        return nil
    }()

    static var available: Bool { root != nil }
    /// Shown by Swift Testing when the lab is absent (the tests are skipped, never passed).
    static let skipMessage: Comment = "NOT RUN: the Dehaze lab goldens are not on this machine (set TR_DEHAZE_LAB to …/Photo Editor Feasibility Tests/2026-09-27)"

    static func json(_ url: URL) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    /// The card-7 hand-off manifest (θ and the original goldens).
    static func manifest() throws -> [String: Any] {
        try json(try #require(root).appending(path: "e-dehaze-card7-2026-11-03/goldens/manifest.json"))
    }

    /// One image's golden set: its verified input, its manifest entry and the folder of its crops.
    struct Golden {
        let id: String
        /// "card-7" (original goldens, exact original input) or "redecode" (regenerated 2026-11-14).
        let source: String
        let reference: [String: Any]
        let folder: URL
        let rgb: [Double]
        let width: Int
        let height: Int

        func crop(_ name: String) throws -> [Double] {
            let data = try Data(contentsOf: folder.appending(path: name))
            #expect(data.count == 64 * 64 * 12)
            return DehazeLab.floats(data).map(Double.init)
        }
    }

    static func floats(_ data: Data) -> [Float] {
        data.withUnsafeBytes { raw in
            (0..<(data.count / 4)).map { Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self))) }
        }
    }

    static func sha256(_ data: Data) -> String {
        data.withUnsafeBytes { ParserSHA256.digest($0) }.map { String(format: "%02x", $0) }.joined()
    }

    /// The golden set of `id`: the first candidate whose input bytes have the sha256 its manifest records; nil when no
    /// verifiable input is on disk.
    static func golden(_ id: String) throws -> Golden? {
        let lab = try #require(root)
        let card7 = lab.appending(path: "e-dehaze-card7-2026-11-03/goldens")
        let redecode = lab.appending(path: "e-dehaze-v3order-2026-11-08/goldens-redecode")
        let candidates: [(source: String, folder: URL, inputs: [URL])] = [
            ("card-7", card7, [lab.appending(path: "e-dehaze-v3order-2026-11-08/inputs/\(id).rgb.f32"),
                               lab.appending(path: "q06-e-db-step0-2026-10-02/analysis/\(id).rgb.f32"),
                               lab.appending(path: "q06-e-t0-2026-10-02/analysis/\(id).rgb.f32")]),
            ("redecode", redecode, [redecode.appending(path: "\(id).rgb.f32")]),
        ]
        for candidate in candidates {
            guard let manifest = try? json(candidate.folder.appending(path: "manifest.json")),
                  let reference = (manifest["images"] as? [String: [String: Any]])?[id],
                  let stated = reference["input_sha256"] as? String, let size = reference["size"] as? [Int], size.count == 2 else { continue }
            for url in candidate.inputs {
                guard let data = try? Data(contentsOf: url), data.count == size[0] * size[1] * 12, sha256(data) == stated else { continue }
                return Golden(id: id, source: candidate.source, reference: reference, folder: candidate.folder, rgb: floats(data).map(Double.init),
                              width: size[0], height: size[1])
            }
        }
        return nil
    }

    /// A verified lab image as Float64 RGB (three per pixel, top-down) and its size, for the tiling and processor checks.
    static func input(_ id: String) throws -> (rgb: [Double], width: Int, height: Int) {
        let golden = try #require(try golden(id), "no verifiable input for \(id) is on disk")
        return (golden.rgb, golden.width, golden.height)
    }

    static func logL(_ r: Double, _ g: Double, _ b: Double) -> Double {
        log2(max(DehazeMath.luminance(r, g, b), DehazeConstants.floor) / 0.18)
    }

    /// numpy.percentile's default (linear interpolation between closest ranks).
    static func percentile(_ sorted: [Double], _ q: Double) -> Double {
        let rank = q / 100 * Double(sorted.count - 1)
        let low = Int(rank.rounded(.down)), high = min(low + 1, sorted.count - 1)
        return sorted[low] + (sorted[high] - sorted[low]) * (rank - Double(low))
    }
}

/// Evidence JSON for the run (`TR_DEHAZE_EVIDENCE`): what was compared and the largest differences.
private func writeDehazeEvidence(_ name: String, _ object: [String: Any]) {
    guard let folder = ProcessInfo.processInfo.environment["TR_DEHAZE_EVIDENCE"].map({ URL(fileURLWithPath: $0) }),
          JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return }
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try? data.write(to: folder.appending(path: name))
}

@Suite("ADR-130 Dehaze operator: lab goldens, tiling, the processor path, identity", .serialized)
struct ADR130DehazeOperatorTests {
    static let images = ["pb14", "HI-51748", "PR-46225"]
    static let runs: [(arm: String, amount: Int)] = [("H-c", 25), ("H-c", 50), ("H-c", 100), ("N-b", -25), ("N-b", -50), ("N-b", -100)]

    @Test("θ is the lab's frozen θ (manifest), at full precision", .enabled(if: DehazeLab.available, DehazeLab.skipMessage))
    func frozenTheta() throws {
        let theta = try #require(try DehazeLab.manifest()["theta"] as? [String: [String: Any]])
        for (name, arm) in [("H-c", DehazeConstants.positive), ("N-b", DehazeConstants.negative)] {
            let values = try #require(theta[name]?["theta"] as? [String: Double])
            // Foundation's JSON number parsing may land one or two ulps from Python's repr: compare within 1e-14 relative.
            let pairs: [(String, Double)] = [("g", arm.gamma), ("o", arm.offset), ("clo", arm.curveLow), ("chi", arm.curveHigh),
                                             ("s", arm.saturation), ("tq", arm.textureGain), ("cq", arm.clarityGain), ("beta", arm.beta),
                                             ("hq", arm.hazeGain), ("om", arm.omega)]
            for (key, constant) in pairs {
                let stated = values[key] ?? 0
                #expect(abs(stated - constant) <= 1e-14 * max(1, abs(constant)), "\(name) \(key): \(stated) vs \(constant)")
            }
        }
    }

    @Test("Goldens: pb14 against the original card-7 goldens, HI-51748 and PR-46225 against the regenerated ones (H-c +25/+50/+100, N-b −25/−50/−100), within the notes' tolerances",
          .enabled(if: DehazeLab.available, DehazeLab.skipMessage))
    func goldens() throws {
        var evidence: [String: Any] = [:]
        var sources: [String: String] = [:]
        var worstPixel = 0.0, worstStatistic = 0.0, worstScene = 0.0
        for id in Self.images {
            guard let golden = try DehazeLab.golden(id) else {
                Issue.record("\(id): NOT RUN — no input with the sha256 its golden manifest records is on disk")
                sources[id] = "NOT RUN"
                continue
            }
            sources[id] = golden.source
            // pb14's exact input survives, so it must be the original card-7 set; the other two are the regenerated set
            // unless their originals come back.
            #expect(id != "pb14" || golden.source == "card-7", "pb14 is checked against the original card-7 goldens")
            let reference = golden.reference
            let input = (rgb: golden.rgb, width: golden.width, height: golden.height)
            let analysis = DehazeAnalysis.make(rgb: input.rgb, width: input.width, height: input.height)
            let haze = try #require(reference["haze"] as? [String: [String: Any]])
            let refP = try #require(reference["P"] as? Double), refH = try #require(reference["h"] as? Double)
            let refQ = try #require(haze["H-c"]?["Qmed"] as? Double), refB = try #require(haze["H-c"]?["B_mean"] as? Double)
            let scene = [abs(analysis.pivot - refP), abs(analysis.hazeRatio - refH), abs(analysis.ratioMedian - refQ),
                         abs(analysis.base.reduce(0, +) / Double(analysis.base.count) - refB)]
            worstScene = max(worstScene, scene.max() ?? 0)
            #expect(scene.allSatisfy { $0 <= 1e-6 }, "\(id): P, h, Qmed, mean B differ by \(scene)")
            let inputL = (0..<(input.width * input.height)).map { DehazeLab.logL(input.rgb[3 * $0], input.rgb[3 * $0 + 1], input.rgb[3 * $0 + 2]) }
            // The LLF3 unit responses do not depend on the amount: three evaluations per image serve its six runs (the
            // operator computes exactly these when it is given none; `processorPath` and `tiling` exercise that path).
            let units = try DehazeOperator.detailUnits(logLuminance: inputL, width: input.width, height: input.height, frameWidth: input.width,
                                                       frameHeight: input.height, rows: 0..<input.height)
            let runs = try #require(reference["runs"] as? [String: [String: Any]])
            for run in Self.runs {
                let key = "\(run.arm)@\(run.amount > 0 ? "+" : "")\(run.amount)"
                let expected = try #require(runs[key], "\(id) \(key)")
                let operation = try DehazeOperator(try DehazeValues(amount: run.amount), analysis: analysis, frameWidth: input.width,
                                                   frameHeight: input.height)
                let output = try operation.apply(rgb: input.rgb, width: input.width, height: input.height, units: units)
                let count = input.width * input.height
                var deltas = [Double](repeating: 0, count: count)
                var meanRGB = [0.0, 0.0, 0.0]
                for pixel in 0..<count {
                    deltas[pixel] = DehazeLab.logL(output.rgb[3 * pixel], output.rgb[3 * pixel + 1], output.rgb[3 * pixel + 2]) - inputL[pixel]
                    for c in 0..<3 { meanRGB[c] += output.rgb[3 * pixel + c] }
                }
                let mean: ([Double]) -> Double = { $0.reduce(0, +) / Double($0.count) }
                let sorted = deltas.sorted()
                let refMean = try #require(expected["meanAbsDL"] as? Double)
                let refPercentiles = try #require(expected["dL_p5_p50_p95"] as? [Double])
                let refC = try #require(expected["mean_dLc"] as? Double), refD = try #require(expected["mean_dLd"] as? Double)
                let refHaze = try #require(expected["mean_dLh"] as? Double), refRGB = try #require(expected["out_mean_rgb"] as? [Double])
                let statistics: [(String, Double, Double)] = [
                    ("meanAbsDL", mean(deltas.map(abs)), refMean),
                    ("p5", DehazeLab.percentile(sorted, 5), refPercentiles[0]),
                    ("p50", DehazeLab.percentile(sorted, 50), refPercentiles[1]),
                    ("p95", DehazeLab.percentile(sorted, 95), refPercentiles[2]),
                    ("mean_dLc", mean(output.curve), refC),
                    ("mean_dLd", mean(output.detail), refD),
                    ("mean_dLh", mean(output.haze), refHaze),
                ] + (0..<3).map { c in ("meanRGB\(c)", meanRGB[c] / Double(count), refRGB[c]) }
                var runEvidence: [String: Any] = [:]
                for (name, observed, wanted) in statistics {
                    let difference = abs(observed - wanted)
                    worstStatistic = max(worstStatistic, difference)
                    #expect(difference <= 1e-4, "\(id) \(key) \(name): \(observed) vs \(wanted)")
                    runEvidence[name] = ["app": observed, "reference": wanted]
                }
                // The crops: centre (rows H/2 − 32…, cols W/2 − 32…) and the top-left corner (borders).
                for (crop, y0, x0) in [("centre", input.height / 2 - 32, input.width / 2 - 32), ("corner", 0, 0)] {
                    let stored = try golden.crop("\(id)_\(run.arm)_\(run.amount > 0 ? "+" : "")\(run.amount)_\(crop).f32")
                    var worst = 0.0
                    for y in 0..<64 {
                        for x in 0..<64 {
                            let pixel = (y0 + y) * input.width + x0 + x, g = (y * 64 + x) * 3
                            let app = DehazeLab.logL(output.rgb[3 * pixel], output.rgb[3 * pixel + 1], output.rgb[3 * pixel + 2])
                            let ref = DehazeLab.logL(stored[g], stored[g + 1], stored[g + 2])
                            worst = max(worst, abs(app - ref))
                        }
                    }
                    worstPixel = max(worstPixel, worst)
                    #expect(worst <= 1e-3, "\(id) \(key) \(crop): worst |ΔL_app − ΔL_ref| \(worst) EV")
                    runEvidence["crop_\(crop)_maxAbsDL"] = worst
                }
                evidence["\(id) \(key)"] = runEvidence
            }
        }
        evidence["worst"] = ["pixelEV": worstPixel, "statistic": worstStatistic, "scene": worstScene]
        evidence["goldenSource"] = sources
        evidence["tolerances"] = ["pixelEV": 1e-3, "statistic": 1e-4, "scene": 1e-6]
        writeDehazeEvidence("ADR130-goldens.json", evidence)
    }

    /// A sub-rectangle of a lab image as Float64 RGB (its own small frame: Debug LLF3 is slow, so the tiling and processor
    /// checks use small frames; the goldens above cover the whole 1024 × 683 frames).
    static func crop(_ input: (rgb: [Double], width: Int, height: Int), x: Int, y: Int, width: Int, height: Int) -> [Double] {
        var out = [Double](repeating: 0, count: width * height * 3)
        for row in 0..<height {
            let source = ((y + row) * input.width + x) * 3
            for i in 0..<(width * 3) { out[row * width * 3 + i] = input.rgb[source + i] }
        }
        return out
    }

    @Test("T-TILE: 64-row bands with the detail term's dependency radius equal the whole frame bit for bit (a 1024 × 128 frame: texture and clarity levels both active)",
          .enabled(if: DehazeLab.available, DehazeLab.skipMessage))
    func tiling() throws {
        let input = try DehazeLab.input("pb14")
        let width = 1024, height = 128
        let rgb = Self.crop(input, x: 0, y: 256, width: width, height: height)
        let analysis = DehazeAnalysis.make(rgb: input.rgb, width: input.width, height: input.height)
        for amount in [100, -100] {
            let operation = try DehazeOperator(try DehazeValues(amount: amount), analysis: analysis, frameWidth: width, frameHeight: height)
            let radius = operation.dependencyRadius
            #expect(operation.textureAmount != 0 && operation.clarityAmount != 0, "both detail controls take part")
            #expect(radius == DetailBandPyramid.dependencyRadius(renderLongEdge: 1024) && radius > 0 && radius % DetailBandPyramid.alignment == 0)
            let whole = try operation.apply(rgb: rgb, width: width, height: height).rgb
            var differing = 0
            for start in stride(from: 0, to: height, by: 64) {
                let end = min(start + 64, height)
                let low = max(0, start - radius), high = min(height, end + radius)
                let window = Array(rgb[(low * width * 3)..<(high * width * 3)])
                let band = try operation.apply(rgb: window, width: width, height: high - low, originY: low, rows: (start - low)..<(end - low)).rgb
                let expected = whole[(start * width * 3)..<(end * width * 3)]
                differing += zip(band, expected).filter { $0.bitPattern != $1.bitPattern }.count
            }
            #expect(differing == 0, "amount \(amount): \(differing) values differ between bands and the whole frame")
            writeDehazeEvidence("ADR130-T-TILE-\(amount).json", ["frame": [width, height], "bandRows": 64, "radius": radius, "differingValues": differing])
        }
    }

    @Test("The one graph: the dehaze node through DehazeProcessor equals the reference (Float32 of the same Float64), over two processor bands and whatever regions Core Image asks for",
          .enabled(if: DehazeLab.available, DehazeLab.skipMessage))
    func processorPath() throws {
        let input = try DehazeLab.input("PR-46225")
        // 256 × 640: taller than one processor band (512 rows), so the band loop and its halo rows are exercised.
        let width = 256, height = 640
        #expect(height > DehazeProcessor.bandRows)
        let rgb = Self.crop(input, x: 384, y: 20, width: width, height: height)
        let analysis = DehazeAnalysis.make(rgb: input.rgb, width: input.width, height: input.height)
        var rgba = [Float](repeating: 1, count: width * height * 4)
        for pixel in 0..<(width * height) { for c in 0..<3 { rgba[4 * pixel + c] = Float(rgb[3 * pixel + c]) } }
        // The reference reads the same Float32 values the graph is given.
        let exact = (0..<(width * height * 3)).map { Double(Float(rgb[$0])) }
        let image = Pixels.image(rgba, width: width, colorSpace: nil)
        let context = CIContext(options: [.workingColorSpace: NSNull(), .workingFormat: CIFormat.RGBAf, .cacheIntermediates: false])
        for amount in [50, -50] {
            let values = DevelopValues(dehaze: try DehazeValues(amount: amount))
            #expect(DevelopGraph.nodes(values) == [.dehaze(values.dehaze)])
            let frame = LocalFilterFrame(scale: 1, extent: image.extent)
            // Without the analysis fields the node refuses (never another photo's or exposure's fields).
            #expect(caughtPhotoError { _ = try DevelopGraph.apply(values, to: image, local: LocalFilterContext(frame: frame)) }?.code == .invalidInput)
            let before = DehazeProcessor.regions.withLock { $0 }
            let rendered = Pixels.renderFloat(try DevelopGraph.apply(values, to: image, local: LocalFilterContext(frame: frame, dehaze: analysis)),
                                              context: context, width: width, height: height, colorSpace: nil)
            let after = DehazeProcessor.regions.withLock { $0 }
            #expect(after > before, "the processor ran")
            let reference = try DehazeOperator(values.dehaze, analysis: analysis, frameWidth: width, frameHeight: height)
                .apply(rgb: exact, width: width, height: height).rgb
            var differing = 0
            for pixel in 0..<(width * height) {
                for c in 0..<3 where rendered[4 * pixel + c].bitPattern != Float(reference[3 * pixel + c]).bitPattern { differing += 1 }
                if rendered[4 * pixel + 3] != 1 { differing += 1 }
            }
            #expect(differing == 0, "amount \(amount): \(differing) values differ from the reference")
            writeDehazeEvidence("ADR130-processor-\(amount).json", ["frame": [width, height], "differingValues": differing,
                                                                       "regions": after - before])
        }
    }

    @Test("Identity and versions: amount 0 has no node (the input object); only version 1 renders; the halo is declared for export")
    func identityAndVersions() throws {
        let image = Pixels.image([0.1, 0.2, 0.3, 1, 0.4, 0.4, 0.4, 1], width: 2, colorSpace: nil)
        #expect(DevelopGraph.nodes(DevelopValues(dehaze: .identity)).isEmpty)
        #expect(try DevelopGraph.apply(DevelopValues(dehaze: .identity), to: image) === image, "no node: the input object itself")
        let values = DevelopValues(exposure: .clamping(hundredths: 37), basicTone: try BasicToneValues(contrast: 12),
                                   detailBand: try DetailBandValues(texture: 10), dehaze: try DehazeValues(amount: 30))
        #expect(DevelopGraph.nodes(values) == [.exposure(hundredths: 37), .dehaze(values.dehaze), .detailBand(values.detailBand), .basicTone(values.basicTone)],
                "graph v3's slot: after exposure, before detailBand and basicTone (and it ends their fusion)")
        #expect(caughtPhotoError { _ = try DehazeValues(amount: 30, version: 2) }?.code == .invalidInput)
        #expect(DevelopRenderEngine.declaredExportHalo(DevelopValues(dehaze: try DehazeValues(amount: -10)), imageWidth: 6960, imageHeight: 4640)
            == DetailBandPyramid.dependencyRadius(renderLongEdge: 6960))
        // The analysis fields are not exposure-equivariant (E-DH-V3ORDER, report-only): the cache key carries the exposure.
        let flat = DehazeAnalysis.make(rgb: [0.18, 0.18, 0.18, 0.02, 0.03, 0.05], width: 2, height: 1)
        #expect(flat.width == 2 && flat.height == 1 && flat.base.count == 2)
    }

    /// Synthetic deterministic content for the measurements: a smooth gradient with structure and noise (not a photo).
    static func syntheticRGBA(width: Int, height: Int) -> [Float] {
        var rgba = [Float](repeating: 1, count: width * height * 4)
        var state: UInt64 = 0x0D3A_2E13
        for y in 0..<height {
            for x in 0..<width {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                let noise = Float(Int(state >> 40) % 2001 - 1000) * 2e-6
                let u = Float(x) / Float(width), v = Float(y) / Float(height)
                let structure: Float = (x / 97 + y / 61) % 2 == 0 ? 1.15 : 0.9
                let base = (0.04 + 0.5 * u * v) * structure
                let index = 4 * (y * width + x)
                rgba[index] = base * 0.95 + noise
                rgba[index + 1] = base + noise
                rgba[index + 2] = base * (1.1 - 0.4 * v) + noise
            }
        }
        return rgba
    }

    /// The Dehaze-only graph of `amount` over `image` (the analysis fields already computed, as after the first render).
    static func dehazeGraph(_ amount: Int, image: CIImage, analysis: DehazeAnalysis) throws -> CIImage {
        let values = DevelopValues(dehaze: try DehazeValues(amount: amount))
        let frame = LocalFilterFrame(scale: 1, extent: image.extent)
        return try DevelopGraph.apply(values, to: image, local: LocalFilterContext(frame: frame, dehaze: analysis))
    }

    static var measure: String? { ProcessInfo.processInfo.environment["TR_DEHAZE_MEASURE"] }
    static var buildConfiguration: String {
        #if DEBUG
        "debug"
        #else
        "release"
        #endif
    }

    /// Opt-in heavy measurement (`TR_DEHAZE_MEASURE=export` or `1`, one at a time under the heavy lease, in a process of
    /// its own): the footprint of a 32 MP export of Dehaze alone (6960 × 4640, synthetic deterministic content; the
    /// analysis fields from its own 1024-px area downsample), rendered through the one graph in the export's 512-row
    /// bands of a Float32 context. Reports the process's lifetime-maximum physical footprint against the ADR-106 export
    /// budget (12 GiB) and the wall clock (report-only, ADR-106). Not a real-photo measurement.
    @Test("M-DH: 32 MP export footprint of Dehaze within the 12 GiB export budget (report-only timing)",
          .enabled(if: ["1", "export"].contains(ADR130DehazeOperatorTests.measure ?? "")))
    func exportFootprint32MP() throws {
        let width = 6960, height = 4640
        let before = RusageFootprintReader().lifetimeMaximumFootprint()
        let rgba = Self.syntheticRGBA(width: width, height: height)
        let tone = rgba.withUnsafeBufferPointer { buffer in ToneAnalysis.make(width: width, height: height, channels: 4) { Double(buffer[$0]) } }
        let analysis = DehazeAnalysis.make(tone: tone, exposure: .zero)
        let image = Pixels.image(rgba, width: width, colorSpace: nil)
        let context = CIContext(options: [.workingColorSpace: NSNull(), .workingFormat: CIFormat.RGBAf, .cacheIntermediates: false])
        var results: [String: Any] = ["width": width, "height": height, "bandRows": 512, "footprintBeforeBytes": before,
                                      "configuration": Self.buildConfiguration,
                                      "dependencyRadius": DetailBandPyramid.dependencyRadius(renderLongEdge: width)]
        for amount in [50, -50] {
            let graph = try Self.dehazeGraph(amount, image: image, analysis: analysis)
            var band = [Float](repeating: 0, count: width * 512 * 4)
            let started = Date()
            var top = 0
            while top < height {
                let rows = min(512, height - top)
                band.withUnsafeMutableBytes { raw in
                    // Core Image's y axis runs up: the band of top-down rows top..<top+rows.
                    context.render(graph, toBitmap: raw.baseAddress!, rowBytes: width * 16,
                                   bounds: CGRect(x: 0, y: height - top - rows, width: width, height: rows), format: .RGBAf, colorSpace: nil)
                }
                let finite = band.prefix(rows * width * 4).allSatisfy { $0.isFinite }
                #expect(finite, "amount \(amount): band at row \(top) is finite")
                top += rows
            }
            let seconds = Date().timeIntervalSince(started)
            let peak = RusageFootprintReader().lifetimeMaximumFootprint()
            #expect(peak <= 12 << 30, "amount \(amount): peak footprint \(peak) bytes exceeds the 12 GiB export budget")
            results["amount\(amount)"] = ["seconds": seconds, "lifetimeMaxFootprintBytes": peak]
        }
        results["note"] = "synthetic content; timing report-only (ADR-106); one process for both amounts, so the second peak includes the first"
        writeDehazeEvidence("ADR130-M-DH-32MP.json", results)
    }

    /// Opt-in measurement (`TR_DEHAZE_MEASURE=preview`, under the heavy lease, in a process of its own): what one Dehaze
    /// slider change costs in the Develop preview, Dehaze alone, analysis fields already in the store (they do not
    /// depend on the amount). (a) Fit: the preview graph renders the whole fit surface (`fitLongEdge` 2560: 2560 × 1707
    /// for a 3:2 photo, 4.4 MP) and Core Image scales that to the canvas, so the processor is asked for all of it.
    /// (b) 1:1: one viewport region of a 6960 × 4640 frame (2048 × 1280 here; the app renders the visible region of the
    /// canvas, whose size follows the window), widened by the detail term's dependency radius. Each amount is a new
    /// graph, as a slider tick is; nothing is reused between ticks. Report-only (ADR-106); synthetic content.
    @Test("M-DH preview: seconds per Dehaze slider change at fit (2560 × 1707) and for one 1:1 viewport region (report-only)",
          .enabled(if: ADR130DehazeOperatorTests.measure == "preview"))
    func previewSecondsPerSliderChange() throws {
        let context = CIContext(options: [.workingColorSpace: NSNull(), .workingFormat: CIFormat.RGBAf, .cacheIntermediates: false])
        var results: [String: Any] = ["configuration": Self.buildConfiguration,
                                      "note": "synthetic content; Dehaze alone; analysis fields precomputed; report-only (ADR-106)"]
        func time(_ label: String, width: Int, height: Int, region: CGRect, amounts: [Int]) throws {
            let rgba = Self.syntheticRGBA(width: width, height: height)
            let tone = rgba.withUnsafeBufferPointer { buffer in ToneAnalysis.make(width: width, height: height, channels: 4) { Double(buffer[$0]) } }
            let analysis = DehazeAnalysis.make(tone: tone, exposure: .zero)
            let image = Pixels.image(rgba, width: width, colorSpace: nil)
            let outWidth = Int(region.width), outHeight = Int(region.height)
            var out = [Float](repeating: 0, count: outWidth * outHeight * 4)
            var rows: [[String: Any]] = []
            for amount in amounts {
                let graph = try Self.dehazeGraph(amount, image: image, analysis: analysis)
                let started = Date()
                out.withUnsafeMutableBytes { raw in
                    context.render(graph, toBitmap: raw.baseAddress!, rowBytes: outWidth * 16, bounds: region, format: .RGBAf, colorSpace: nil)
                }
                let seconds = Date().timeIntervalSince(started)
                let finite = out.allSatisfy { $0.isFinite }
                #expect(finite, "\(label) amount \(amount) is finite")
                rows.append(["amount": amount, "seconds": seconds])
            }
            results[label] = ["frame": [width, height], "region": [outWidth, outHeight],
                              "megapixels": Double(outWidth * outHeight) / 1e6,
                              "dependencyRadius": DetailBandPyramid.dependencyRadius(renderLongEdge: max(width, height)), "renders": rows]
        }
        try time("fit", width: 2560, height: 1707, region: CGRect(x: 0, y: 0, width: 2560, height: 1707), amounts: [50, 51, -50])
        try time("oneToOne", width: 6960, height: 4640, region: CGRect(x: 2456, y: 1680, width: 2048, height: 1280), amounts: [50, 51, -50])
        results["lifetimeMaxFootprintBytes"] = RusageFootprintReader().lifetimeMaximumFootprint()
        writeDehazeEvidence("ADR130-M-DH-preview.json", results)
    }

    @Test("The Oklab inverse matrices invert the pinned ones; the RF preserves a constant plane; nearest rank as the notes define it")
    func pieces() {
        for (m, inverse) in [(DehazeOklab.m1, DehazeOklab.m1Inverse), (DehazeOklab.m2, DehazeOklab.m2Inverse)] {
            for i in 0..<3 {
                for j in 0..<3 {
                    let product = (0..<3).reduce(0.0) { $0 + m[i][$1] * inverse[$1][j] }
                    #expect(abs(product - (i == j ? 1 : 0)) < 1e-12)
                }
            }
        }
        let constant = [Double](repeating: 0.7, count: 12)
        let guide = (0..<12).map { Double($0 % 3) }
        #expect(DehazeMath.recursiveFilter(constant, guide: guide, width: 4, height: 3, sigmaSpatial: 96).allSatisfy { abs($0 - 0.7) < 1e-15 })
        #expect(DehazeMath.nearestRank([5, 1, 4, 2, 3], percent: 50) == 3 && DehazeMath.nearestRank([1, 2, 3, 4], percent: 50) == 2)
        #expect(DehazeMath.nearestRank([], percent: 50).isNaN)
        // Saturation 1 is the identity of the chroma step (within Float64 rounding of the round trip).
        let back = DehazeOklab.scaleChroma(0.2, 0.3, 0.1, by: 1)
        #expect(abs(back.0 - 0.2) < 1e-12 && abs(back.1 - 0.3) < 1e-12 && abs(back.2 - 0.1) < 1e-12)
    }
}
