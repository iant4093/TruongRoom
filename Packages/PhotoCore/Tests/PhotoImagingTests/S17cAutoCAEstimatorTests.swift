import Foundation
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging
import Testing

/// The project-made synthetic CA chart of S17c, generated here from the shared specification
/// (Tests/IndependentVerifier/s17c_ca_oracle.py `CHART`, `chart_pixel`): concentric logistic rings
/// (radial edges) plus logistic spokes (tangential edges, which the estimator must ignore), channel
/// gains (white balance) and synthetic lateral CA of known coefficients. Point-sampled at pixel centres.
struct S17cChart {
    var period = 22.0
    var sharpness = 0.09
    var spokes = 24.0
    var spokeSharpness = 0.25
    var base = 0.12
    var ringAmplitude = 0.5
    var spokeAmplitude = 0.25
    var gains: [Double] = [0.8, 1.0, 1.3]
    let width: Int
    let height: Int
    /// (c1R, c3R, c1B, c3B).
    let coefficients: [Double]

    static func logistic(_ z: Double) -> Double {
        if z >= 0 { return 1 / (1 + exp(-z)) }
        let e = exp(z)
        return e / (1 + e)
    }

    func scene(_ r: Double, _ theta: Double) -> Double {
        let ring = Self.logistic(cos(2 * Double.pi * r / period) / sharpness)
        let spoke = Self.logistic(cos(spokes * theta) / spokeSharpness)
        return base + ringAmplitude * ring + spokeAmplitude * spoke
    }

    var halfDiagonal: Double { (Double(width) * Double(width) + Double(height) * Double(height)).squareRoot() / 2 }

    /// r_x with r = r_x (1 + c1 + c3 r_x² / h²) (Newton, 12 steps, as the oracle).
    func sourceRadius(_ observed: Double, _ c1: Double, _ c3: Double) -> Double {
        let h2 = halfDiagonal * halfDiagonal
        var r = observed
        for _ in 0..<12 {
            let f = r * (1 + c1 + c3 * r * r / h2) - observed
            let d = 1 + c1 + 3 * c3 * r * r / h2
            r -= f / d
        }
        return r
    }

    /// Linear RGB of the point (x, y) in S (a pixel centre is (i + 0.5, j + 0.5)).
    func rgb(x: Double, y: Double) -> (Double, Double, Double) {
        let dx = x - Double(width) / 2, dy = y - Double(height) / 2
        let r = (dx * dx + dy * dy).squareRoot(), theta = atan2(dy, dx)
        return (gains[0] * scene(sourceRadius(r, coefficients[0], coefficients[1]), theta), gains[1] * scene(r, theta),
                gains[2] * scene(sourceRadius(r, coefficients[2], coefficients[3]), theta))
    }

    /// One arm-B tile (source pixels, scale 1).
    func tile(_ rect: AutoCATileRect) -> AutoCATile {
        var red = [Float](repeating: 0, count: rect.width * rect.height), green = red, blue = red
        for j in 0..<rect.height {
            for i in 0..<rect.width {
                let value = rgb(x: Double(rect.x + i) + 0.5, y: Double(rect.y + j) + 0.5)
                red[j * rect.width + i] = Float(value.0)
                green[j * rect.width + i] = Float(value.1)
                blue[j * rect.width + i] = Float(value.2)
            }
        }
        return AutoCATile(width: rect.width, height: rect.height, red: red, green: green, blue: blue, originX: Double(rect.x), originY: Double(rect.y),
                          margin: rect.margin)
    }

    /// The arm-A analysis image point-sampled at its pixel centres mapped to S (RGB interleaved).
    func analysisImage(width aw: Int, height ah: Int) -> [Float] {
        let sx = Double(width) / Double(aw), sy = Double(height) / Double(ah)
        var out = [Float](repeating: 0, count: aw * ah * 3)
        for j in 0..<ah {
            for i in 0..<aw {
                let value = rgb(x: (Double(i) + 0.5) * sx, y: (Double(j) + 0.5) * sy)
                out[(j * aw + i) * 3] = Float(value.0)
                out[(j * aw + i) * 3 + 1] = Float(value.1)
                out[(j * aw + i) * 3 + 2] = Float(value.2)
            }
        }
        return out
    }
}

/// The oracle fixture as this target reads it.
struct S17cImagingOracle: Decodable {
    struct Chart: Decodable {
        struct Sample: Decodable {
            let i: Int
            let j: Int
            let rgb: [Double]
        }

        let width: Int
        let height: Int
        let coefficients: [Double]
        let samples: [Sample]
    }

    struct FitCase: Decodable {
        struct Expected: Decodable {
            let c1: Double
            let c3: Double
            let rms: Double
            let tiles: Int
            let status: String
        }

        let name: String
        let halfDiagonal: Double
        let shifts: [[Double]]
        let expected: Expected
    }

    struct Gate: Decodable {
        let c1: Double
        let c3: Double
        let maxErrorPx: Double
    }

    let chart: Chart
    let fit: [FitCase]
    let ringRects: [String: [[Int]]]
    let gate: Gate

    static func load() throws -> S17cImagingOracle {
        try JSONDecoder().decode(S17cImagingOracle.self, from: Data(contentsOf: repositoryRoot.appending(path: "Tests/Fixtures/s17c/ca-oracle.json")))
    }
}

/// ADR-131: the estimator tests here are the **frozen v1** estimator's (``AutoCAEstimatorV1``, kept for pending v1
/// recipes until Update to Current Process); they are unchanged except for the type names. v2 is tested in
/// `ADR131AutoCAV2Tests.swift`.
///
/// S17c imaging: OP-CA-AUTO-1's estimator (synthetic recovery, low-edge skip, determinism, white
/// balance), its fit and tile layout against the independent oracle, the float32 kernel statements
/// of mode 8 against the Float64 map, the analysis cache, and the preview/export rule (one value).
/// E-CA has not run: the recovery test is the brief's synthetic gate, run on the candidate constants.
@Suite("S17c automatic CA: estimator, oracle, kernel statements, cache")
struct S17cAutoCAEstimatorTests {
    static let r7 = (width: 6960, height: 4640)

    static func gateChart(_ oracle: S17cImagingOracle, gains: [Double] = [0.8, 1.0, 1.3]) -> S17cChart {
        var chart = S17cChart(width: r7.width, height: r7.height, coefficients: [oracle.gate.c1, oracle.gate.c3, -oracle.gate.c1, -oracle.gate.c3])
        chart.gains = gains
        return chart
    }

    /// max over ρ ∈ [0, 1] of |δ_estimated(ρ) − δ_true(ρ)| for one channel.
    static func worstShiftError(c1: Double, c3: Double, trueC1: Double, trueC3: Double, halfDiagonal h: Double) -> Double {
        (0...200).map { index in
            let rho = Double(index) / 200
            return abs(h * rho * (c1 - trueC1 + (c3 - trueC3) * rho * rho))
        }.max() ?? .infinity
    }

    // MARK: Against the independent oracle

    @Test("The chart generator equals the oracle's samples; the ring layout and the Huber fit equal the oracle's")
    func oracle() throws {
        let oracle = try S17cImagingOracle.load()
        let chart = S17cChart(width: oracle.chart.width, height: oracle.chart.height, coefficients: oracle.chart.coefficients)
        var worst = 0.0
        for sample in oracle.chart.samples {
            let value = chart.rgb(x: Double(sample.i) + 0.5, y: Double(sample.j) + 0.5)
            worst = max(worst, abs(value.0 - sample.rgb[0]), abs(value.1 - sample.rgb[1]), abs(value.2 - sample.rgb[2]))
        }
        #expect(worst <= 1e-9, "chart worst \(worst)")
        for (size, rects) in oracle.ringRects {
            let parts = size.split(separator: "x").compactMap { Int($0) }
            let mine = AutoCAEstimatorV1.ringTileRects(sourceWidth: parts[0], sourceHeight: parts[1]).map { [$0.x, $0.y, $0.width, $0.height] }
            #expect(mine == rects, "\(size)")
        }
        for item in oracle.fit {
            let shifts = item.shifts.map {
                AutoCATileShift(shift: $0[1], rho: $0[0], selectedPixels: 100, curvature: 1, alignedResidual: 0, confident: true)
            }
            let fit = AutoCAEstimatorV1.fit(shifts, halfDiagonal: item.halfDiagonal)
            #expect(fit.status.rawValue == item.expected.status && fit.confidentTiles == item.expected.tiles, "\(item.name)")
            #expect(abs(fit.c1 - item.expected.c1) <= 1e-12 && abs(fit.c3 - item.expected.c3) <= 1e-12, "\(item.name): \(fit.c1), \(fit.c3)")
            #expect(abs(fit.residualRMS - item.expected.rms) <= 1e-9, "\(item.name): rms \(fit.residualRMS)")
        }
    }

    // MARK: CA-1, CA-4, CA-5 (brief section 12)

    @Test("CA-1 (E-CA synthetic gate, arm B, candidate constants): c1 = 3e-4, c3 = 2e-4 (2.09 px corner shift) recovered within 0.1 px")
    func syntheticRecoveryRingTiles() throws {
        let oracle = try S17cImagingOracle.load()
        let chart = Self.gateChart(oracle)
        let rects = AutoCAEstimatorV1.ringTileRects(sourceWidth: Self.r7.width, sourceHeight: Self.r7.height)
        #expect(rects.count == 48)
        let tiles = rects.map(chart.tile)
        let result = try AutoCAEstimatorV1.estimate(tiles: tiles, sourceWidth: Self.r7.width, sourceHeight: Self.r7.height)
        let h = chart.halfDiagonal
        #expect(result.resolution.status == .estimated, "\(result.fits)")
        let red = Self.worstShiftError(c1: result.resolution.c1R, c3: result.resolution.c3R, trueC1: oracle.gate.c1, trueC3: oracle.gate.c3, halfDiagonal: h)
        let blue = Self.worstShiftError(c1: result.resolution.c1B, c3: result.resolution.c3B, trueC1: -oracle.gate.c1, trueC3: -oracle.gate.c3, halfDiagonal: h)
        #expect(red <= oracle.gate.maxErrorPx && blue <= oracle.gate.maxErrorPx, "worst shift error red \(red) px, blue \(blue) px; fits \(result.fits)")
        #expect(result.fits.allSatisfy { $0.confidentTiles >= AutoCAConstantsV1.current.minimumConfidentTiles })
    }

    @Test("Arm A (fit scale, ≤ 2048 px) on the same chart: an estimate is made; its error is reported for E-CA, not gated here")
    func syntheticRecoveryFitScale() throws {
        let oracle = try S17cImagingOracle.load()
        let chart = Self.gateChart(oracle)
        let size = AutoCAEstimatorV1.fitAnalysisSize(width: Self.r7.width, height: Self.r7.height)
        #expect(size.width == 2048 && size.height == 1365)
        let image = chart.analysisImage(width: size.width, height: size.height)
        let scaleX = Double(Self.r7.width) / Double(size.width), scaleY = Double(Self.r7.height) / Double(size.height)
        let tiles = image.withUnsafeBufferPointer { buffer in
            AutoCAEstimatorV1.fitTileRects(analysisWidth: size.width, analysisHeight: size.height).map {
                AutoCATile.cut($0, from: buffer, imageWidth: size.width, channels: 3, scaleX: scaleX, scaleY: scaleY)
            }
        }
        #expect(tiles.count >= 48)
        let result = try AutoCAEstimatorV1.estimate(tiles: tiles, sourceWidth: Self.r7.width, sourceHeight: Self.r7.height)
        let red = Self.worstShiftError(c1: result.resolution.c1R, c3: result.resolution.c3R, trueC1: oracle.gate.c1, trueC3: oracle.gate.c3,
                                       halfDiagonal: chart.halfDiagonal)
        // Recorded (E-CA decides whether arm A passes the 0.1 px gate); a sanity bound only.
        print("S17c arm A synthetic: status \(result.resolution.status.rawValue), worst red shift error \(red) px, fits \(result.fits)")
        #expect(result.resolution.status != .rejectedBounds)
    }

    @Test("CA-4: an image without strong radial edges is skipped with its reason; an image without CA stores 0 (renders nothing)")
    func lowEdgesAndNoCA() throws {
        let rects = AutoCAEstimatorV1.ringTileRects(sourceWidth: Self.r7.width, sourceHeight: Self.r7.height)
        // A smooth gradient: no edges at all.
        let flat = rects.map { rect -> AutoCATile in
            let count = rect.width * rect.height
            let plane = (0..<count).map { Float(0.3 + 0.0001 * Double($0 % rect.width)) }
            return AutoCATile(width: rect.width, height: rect.height, red: plane, green: plane, blue: plane, originX: Double(rect.x),
                              originY: Double(rect.y), margin: rect.margin)
        }
        let skipped = try AutoCAEstimatorV1.estimate(tiles: flat, sourceWidth: Self.r7.width, sourceHeight: Self.r7.height)
        #expect(skipped.resolution.status == .skippedLowEdges, "\(skipped.fits)")
        #expect(!CAAutoValues(enabled: true, resolved: skipped.resolution).rendersCorrection)
        // The chart without CA (an already corrected file, Tier B): ≈ 0, stored as 0.
        let clean = S17cChart(width: Self.r7.width, height: Self.r7.height, coefficients: [0, 0, 0, 0])
        let none = try AutoCAEstimatorV1.estimate(tiles: rects.map(clean.tile), sourceWidth: Self.r7.width, sourceHeight: Self.r7.height)
        #expect(none.resolution.status == .estimated && !none.resolution.rendersCorrection, "\(none.resolution) \(none.fits)")
        // Spokes only (tangential edges): nothing radial to measure.
        var spokes = S17cChart(width: Self.r7.width, height: Self.r7.height, coefficients: [0.0003, 0.0002, -0.0003, -0.0002])
        spokes.ringAmplitude = 0
        let tangential = try AutoCAEstimatorV1.estimate(tiles: rects.map(spokes.tile), sourceWidth: Self.r7.width, sourceHeight: Self.r7.height)
        #expect(tangential.resolution.status == .skippedLowEdges, "tangential edges carry no radial shift: \(tangential.fits)")
    }

    @Test("CA-5: the same tiles give the same numbers twice (bit for bit); white balance (channel gains) does not change them")
    func determinismAndWhiteBalance() throws {
        let oracle = try S17cImagingOracle.load()
        let rects = Array(AutoCAEstimatorV1.ringTileRects(sourceWidth: Self.r7.width, sourceHeight: Self.r7.height))
        let tiles = rects.map(Self.gateChart(oracle).tile)
        let first = try AutoCAEstimatorV1.estimate(tiles: tiles, sourceWidth: Self.r7.width, sourceHeight: Self.r7.height)
        let second = try AutoCAEstimatorV1.estimate(tiles: tiles, sourceWidth: Self.r7.width, sourceHeight: Self.r7.height)
        #expect(first.resolution == second.resolution && first.fits == second.fits)
        let warm = rects.map(Self.gateChart(oracle, gains: [1.6, 1.0, 0.55]).tile)
        let other = try AutoCAEstimatorV1.estimate(tiles: warm, sourceWidth: Self.r7.width, sourceHeight: Self.r7.height)
        let h = Self.gateChart(oracle).halfDiagonal
        let drift = Self.worstShiftError(c1: first.resolution.c1R, c3: first.resolution.c3R, trueC1: other.resolution.c1R, trueC3: other.resolution.c3R,
                                         halfDiagonal: h)
        #expect(drift <= 0.01, "tile normalization makes the estimate independent of white balance: \(drift) px")
        // Cancellation between tiles is typed.
        #expect(throws: PhotoError.self) {
            _ = try AutoCAEstimatorV1.estimate(tiles: tiles, sourceWidth: Self.r7.width, sourceHeight: Self.r7.height, isCancelled: { true })
        }
    }

    // MARK: The kernel statements (mode 8) against the Float64 map

    @Test("Hook 5 mode 8 in float32 stays within 2e-3 px of the Float64 map over an R7 frame (alone and with profile distortion)")
    func kernelPrecision() throws {
        let estimate = try CAAutoResolution(status: .estimated, c1R: 0.0019, c3R: -0.0012, c1B: -0.0016, c3B: 0.0018)
        let reference = try LensProfileReference(calibAspect: 1.5, calibCrop: 1.6, key: "Synthetic|Synthetic 17-40", mountRelation: .native,
                                                 name: "Synthetic 17-40", source: .lensfun, sourceVersion: String(repeating: "0", count: 40))
        let resolution = try LensProfileResolution(centerX: 0.08, centerY: -0.05, distortion: .ptlens(a: -0.00254, b: 0.02191, c: -0.00049),
                                                   tca: .linear(red: 1.0003, blue: 0.9997), vignetting: nil, flags: [], imageCrop: 1.613,
                                                   orientation: .up, realFocal: 40)
        let profile = try LensProfileValues(enabled: true, profile: reference, resolved: resolution)
        for lens in [LensCorrectionValues(caAuto: CAAutoValues(enabled: true, resolved: estimate)),
                     LensCorrectionValues(profile: profile, caAuto: CAAutoValues(enabled: true, resolved: estimate))] {
            let width = Self.r7.width, height = Self.r7.height
            let plan = GeometryPlan(crop: .identity, lens: lens, sourceWidth: width, sourceHeight: height)
            let affine = plan.affine(surfaceWidth: width, surfaceHeight: height)
            for anchor in [GeometryPoint(x: Double(width / 2), y: Double(height / 2)), GeometryPoint(x: 256, y: 256)] {
                let uniforms = GeometryKernelUniforms(
                    affine: affine, anchor: anchor, outputHeight: height, surfaceWidth: width, surfaceHeight: height, imageOriginX: 0, imageOriginY: 0,
                    imageHeight: height, opaque: false
                ).withLens(plan: plan, surfaceWidth: width, surfaceHeight: height)
                let mode = Int((uniforms.lens[7] + 0.5).rounded(.down))
                #expect(mode & 8 != 0 && mode & 4 == 0, "auto CA is mode 8, never with the profile's TCA (mode 4): \(mode)")
                var worst = 0.0
                for (qx, qy) in [(0.5, 0.5), (Double(width) - 0.5, 0.5), (anchor.x + 0.5, anchor.y + 0.5), (Double(width) / 3 + 0.5, Double(height) - 0.5),
                                 (anchor.x + 200.5, anchor.y - 150.5), (Double(width) - 0.5, Double(height) - 0.5)] {
                    let sample = uniforms.kernelSample(outputX: Float(qx), outputY: Float(qy))
                    let u = (x: Float(sample.tapX - uniforms.anchor[2]) + sample.fx, y: Float(sample.tapY - uniforms.anchor[3]) + sample.fy)
                    let offsets = uniforms.lensOffsets(u: u)
                    let green = plan.sourcePoint(output: GeometryPoint(x: qx, y: qy))
                    let channels = plan.hooks.channelPoints(green: green)
                    func position(_ o: (x: Float, y: Float)) -> GeometryPoint {
                        GeometryPoint(x: Double(uniforms.anchor[2]) + Double(o.x) + 0.5, y: Double(uniforms.anchor[3]) + Double(o.y) + 0.5)
                    }
                    for (mine, truth) in [(position(offsets.green), channels.green), (position(offsets.red), channels.red), (position(offsets.blue), channels.blue)] {
                        worst = max(worst, max(abs(mine.x - truth.x), abs(mine.y - truth.y)))
                    }
                }
                #expect(worst <= 2e-3, "anchor \(anchor): worst \(worst) px")
            }
        }
    }

    // MARK: Preview = export (one value, one map)

    @Test("Preview and export use one value: the same filled values, and one map at fit scale and at full resolution")
    func previewExportIdentity() throws {
        let estimate = try CAAutoResolution(status: .estimated, c1R: 0.0003, c3R: 0.0002, c1B: -0.0003, c3B: -0.0002)
        let pending = DevelopValues(caAuto: .defaultForNewPhotos)
        // Both paths fill a pending value with the same estimate (CAAutoValues.filling), so they render one recipe.
        var preview = pending
        preview.caAuto = pending.caAuto.filling(estimate)
        var export = pending
        export.caAuto = pending.caAuto.filling(estimate)
        #expect(preview == export && preview.lens.lateralCASource == .auto(estimate))
        // One map: the fit-scale surface evaluates the full-resolution map scaled (no separate fit-scale model).
        let plan = GeometryPlan(values: preview, sourceWidth: Self.r7.width, sourceHeight: Self.r7.height)
        #expect(plan.hooks.hasLens && plan.hooks.splitsChannels)
        let scale = 2560.0 / Double(Self.r7.width)
        for (x, y) in [(10.5, 12.5), (6900.5, 4600.5), (3480.0, 2320.0), (100.25, 4000.75)] {
            let full = plan.hooks.channelPoints(green: GeometryPoint(x: x, y: y))
            let fit = plan.hooks.channelPoints(green: GeometryPoint(x: x * scale, y: y * scale), scaleX: scale, scaleY: scale)
            #expect(abs(fit.red.x / scale - full.red.x) < 1e-9 && abs(fit.blue.y / scale - full.blue.y) < 1e-9)
        }
        // A stored estimate renders the same as the pending value filled with it.
        let stored = DevelopValues(caAuto: CAAutoValues(enabled: true, resolved: estimate))
        #expect(GeometryPlan(values: stored, sourceWidth: 6960, sourceHeight: 4640) == plan)
        // Pending without an estimate: no geometry node at all (labelled `autoCAPending` by the renderer).
        #expect(DevelopGraph.nodes(pending).isEmpty)
        #expect(!DevelopGraph.nodes(stored).isEmpty)
    }

    // MARK: The analysis cache

    @Test("The analysis cache: memory and Caches files round-trip; a damaged or foreign file is ignored and removed")
    func analysisCache() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "s17c-cache-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try SHA256Digest(bytes: [UInt8](repeating: 7, count: 32))
        let config = try SHA256Digest(bytes: [UInt8](repeating: 9, count: 32))
        let key = AutoCAEstimateKey(sourceHash: source, configHash: config, arm: .ringTiles)
        let estimate = AutoCAEstimate(resolution: try CAAutoResolution(status: .estimated, c1R: 0.0003, c3R: 0.0002, c1B: -0.0003, c3B: -0.0002),
                                      arm: .ringTiles, confidentTiles: [44, 41], residualRMS: [0.05, 0.07], milliseconds: 812)
        let store = AutoCAEstimateStore(directory: folder)
        #expect(store.lookup(key) == nil)
        store.insert(estimate, for: key)
        #expect(store.lookup(key) == estimate)
        #expect(store.latest(sourceHash: source, arm: .ringTiles) == estimate)
        // A new store (another launch) reads the Caches file.
        let relaunched = AutoCAEstimateStore(directory: folder)
        #expect(relaunched.lookup(key) == estimate && relaunched.counts.diskHits == 1)
        // Another arm or constants version is another key.
        #expect(relaunched.lookup(AutoCAEstimateKey(sourceHash: source, configHash: config, arm: .fitScale)) == nil)
        #expect(relaunched.lookup(AutoCAEstimateKey(sourceHash: source, configHash: config, arm: .ringTiles, constantsVersion: 99)) == nil)
        // A damaged file is removed, never trusted.
        let file = folder.appending(path: key.fileName)
        try Data("{\"not\":\"an estimate\"}".utf8).write(to: file)
        #expect(AutoCAEstimateStore(directory: folder).lookup(key) == nil && !FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
        // A file whose key fields disagree with its name is ignored.
        AutoCAEstimateStore.write(estimate, AutoCAEstimateKey(sourceHash: config, configHash: config, arm: .ringTiles), in: folder)
        let foreign = folder.appending(path: AutoCAEstimateKey(sourceHash: config, configHash: config, arm: .ringTiles).fileName)
        try FileManager.default.moveItem(at: foreign, to: file)
        #expect(AutoCAEstimateStore(directory: folder).lookup(key) == nil)
        // Memory only without a folder; memory pressure drops the memory copies.
        let memory = AutoCAEstimateStore(directory: nil)
        memory.insert(estimate, for: key)
        #expect(memory.lookup(key) == estimate)
        memory.removeMemory()
        #expect(memory.lookup(key) == nil)
    }
}
